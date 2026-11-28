// Extra hosts for the iOS 12 port: lock screen passcode keypad + keyboard background.
// Built as its own dylib (LiquidAss12Extra, filter com.apple.UIKit) so it loads in SpringBoard (keypad,
// and the keyboard used by Spotlight / alphanumeric passcodes) and in every app (keyboard).
//
// Nothing here depends on one guessed class name:
//  * keypad: a hook on the passcode lock view finds the number pad buttons by scanning its subviews
//    (class name containing "NumberPad", or any squarish control that has a round fill view), and the
//    known button classes are hooked as well if they exist (for the press animation)
//  * keyboard: UIKBBackdropView, UIInputWindowController, UIKeyboardImpl, and UIKeyboardLayoutStar inside UIKitCore
//  * hooks for classes that load late (TelephonyUI, SpringBoardUIServices) are added when those load
//  * the first time each host is seen its view tree + relevant class names go to
//    /var/mobile/liquidass12-debug.txt, so a miss can be retargeted from the log
// Blur renderer only (no Metal) in this dylib. Kill switch: /var/mobile/liquidass12.disabled.

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <mach-o/dyld.h>
#import "LGSupport.h"
#import "LGGlass.h"

static BOOL sEHBusy;
static BOOL sEHIsSpringBoard;
static NSHashTable<UIView *> *sEHKeyboardBackdrops;
static NSHashTable<UIView *> *sEHPassRoots;
static NSHashTable<UIView *> *sEHPassButtons;

static void *kEHContainerKey = &kEHContainerKey;      // sibling container next to a backdrop-layer stock view
static void *kEHHiddenByUsKey = &kEHHiddenByUsKey;
static void *kEHPassStockKey = &kEHPassStockKey;      // button -> the stock view that got glass
static void *kEHPassBgKey = &kEHPassBgKey;            // stock -> its original backgroundColor
static void *kEHPassTintKey = &kEHPassTintKey;        // stock -> press tint view

static void EHRun(UIView *view, void (*work)(UIView *)) {
    if (!view || sEHBusy) return;
    sEHBusy = YES;
    @try {
        work(view);
    } @catch (NSException *exception) {
        LGLog(@"extra: exception in %@: %@ %@", NSStringFromClass(view.class), exception.name, exception.reason);
    } @finally {
        sEHBusy = NO;
    }
}

#pragma mark - install helpers (child mode, or sibling mode if the stock view is itself a backdrop)

static BOOL EHLayerIsBackdrop(UIView *view) {
    Class backdrop = NSClassFromString(@"CABackdropLayer");
    return backdrop && [view.layer isKindOfClass:backdrop];
}

static void EHRemoveSibling(UIView *stock) {
    UIView *container = objc_getAssociatedObject(stock, kEHContainerKey);
    if (container) {
        LGRemoveGlass(container);
        [container removeFromSuperview];
        objc_setAssociatedObject(stock, kEHContainerKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if ([objc_getAssociatedObject(stock, kEHHiddenByUsKey) boolValue]) {
        stock.hidden = NO;
        objc_setAssociatedObject(stock, kEHHiddenByUsKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static void EHRemove(UIView *stock) {
    if (!stock) return;
    LGRemoveGlass(stock);
    EHRemoveSibling(stock);
}

static UIView *EHInstall(UIView *stock, NSString *prefix, CGFloat radius) {
    if (!stock) return nil;
    if (!EHLayerIsBackdrop(stock)) {
        EHRemoveSibling(stock);
        return LGInstallGlass(stock, prefix, radius);
    }
    UIView *parent = stock.superview;
    if (!parent) return nil;
    UIView *container = objc_getAssociatedObject(stock, kEHContainerKey);
    if (!container) {
        container = [[UIView alloc] initWithFrame:stock.frame];
        container.userInteractionEnabled = NO;
        container.backgroundColor = UIColor.clearColor;
        objc_setAssociatedObject(stock, kEHContainerKey, container, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (container.superview != parent) [parent insertSubview:container aboveSubview:stock];
    if (!CGRectEqualToRect(container.frame, stock.frame)) container.frame = stock.frame;
    container.alpha = stock.alpha;
    UIView *glass = LGInstallGlass(container, prefix, radius);
    if (!glass) { EHRemoveSibling(stock); return nil; }
    if (!stock.hidden) {
        objc_setAssociatedObject(stock, kEHHiddenByUsKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        stock.hidden = YES;
    }
    return glass;
}

#pragma mark - lock screen passcode keypad

// the round fill view of a keypad button: known ivar names, then "plain UIView, squarish, round, no children"
static UIView *EHPassStock(UIView *button) {
    UIView *named = LGFindView(button, @[@"circleView", @"backgroundView", @"fillView"]);
    if (named && CGRectGetWidth(named.bounds) >= 40.0) return named;

    UIView *best = nil;
    CGFloat bestScore = CGFLOAT_MAX;
    for (UIView *sub in button.subviews) {
        CGFloat w = CGRectGetWidth(sub.bounds), h = CGRectGetHeight(sub.bounds);
        if (w < 40.0 || h < 40.0 || fabs(w - h) > 6.0) continue;
        NSString *name = NSStringFromClass(sub.class);
        BOOL plain = [name isEqualToString:@"UIView"];
        BOOL blurry = EHLayerIsBackdrop(sub) || [name rangeOfString:@"Backdrop"].location != NSNotFound ||
                      [name rangeOfString:@"Material"].location != NSNotFound ||
                      [name rangeOfString:@"VisualEffect"].location != NSNotFound;
        if (!plain && !blurry) continue;
        CGFloat score = fabs(sub.layer.cornerRadius - MIN(w, h) * 0.5) + sub.subviews.count * 50.0 + (blurry ? 30.0 : 0.0);
        if (score < bestScore) { best = sub; bestScore = score; }
    }
    return best;
}

static BOOL EHIsPadButton(UIView *view) {
    if (![view isKindOfClass:UIControl.class]) return NO;
    CGFloat w = CGRectGetWidth(view.bounds), h = CGRectGetHeight(view.bounds);
    if (w < 45.0 || w > 130.0 || fabs(w - h) > 6.0) return NO;
    BOOL named = [NSStringFromClass(view.class) rangeOfString:@"NumberPad"].location != NSNotFound;
    return named || EHPassStock(view) != nil;
}

static void EHCollectPadButtons(UIView *root, NSUInteger depth, NSMutableArray<UIView *> *out) {
    if (depth > 6) return;
    for (UIView *sub in root.subviews) {
        if (EHIsPadButton(sub)) { [out addObject:sub]; continue; }
        EHCollectPadButtons(sub, depth + 1, out);
    }
}

static UIView *EHPassVisual(UIView *stock) {   // what to scale on press: the sibling container if there is one
    return objc_getAssociatedObject(stock, kEHContainerKey) ?: stock;
}

static void EHResetPassButton(UIView *button) {
    UIView *stock = objc_getAssociatedObject(button, kEHPassStockKey);
    if (!stock) return;
    UIView *visual = EHPassVisual(stock);
    EHRemove(stock);
    visual.transform = CGAffineTransformIdentity;
    id color = objc_getAssociatedObject(stock, kEHPassBgKey);
    if (color) stock.backgroundColor = (color == NSNull.null) ? nil : color;
    objc_setAssociatedObject(stock, kEHPassBgKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(stock, kEHPassTintKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(button, kEHPassStockKey, nil, OBJC_ASSOCIATION_ASSIGN);
}

static void EHInjectPassButton(UIView *button) {
    if (!LGActive()) return;
    if (!button.window || !LGHostEnabled(@"Passcode")) { EHResetPassButton(button); return; }
    UIView *stock = EHPassStock(button);
    if (!stock) { LGDumpOnce(button, @"passcode button (no round fill view found)"); return; }
    LGDumpOnce(button, @"passcode button");

    UIView *previous = objc_getAssociatedObject(button, kEHPassStockKey);
    if (previous && previous != stock) EHResetPassButton(button);

    BOOL plainFill = [NSStringFromClass(stock.class) isEqualToString:@"UIView"];
    if (plainFill && !objc_getAssociatedObject(stock, kEHPassBgKey))
        objc_setAssociatedObject(stock, kEHPassBgKey, stock.backgroundColor ?: (id)NSNull.null, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    CGFloat radius = MIN(CGRectGetWidth(stock.bounds), CGRectGetHeight(stock.bounds)) * 0.5;
    if (plainFill) {
        stock.backgroundColor = UIColor.clearColor;   // the stock fill would sit under the glass
        stock.layer.cornerRadius = radius;
    }

    UIView *glass = EHInstall(stock, @"Passcode", radius);
    if (!glass) { EHResetPassButton(button); return; }
    objc_setAssociatedObject(button, kEHPassStockKey, stock, OBJC_ASSOCIATION_ASSIGN);

    UIView *tint = objc_getAssociatedObject(stock, kEHPassTintKey);
    if (!tint) {
        tint = [[UIView alloc] initWithFrame:glass.bounds];
        tint.userInteractionEnabled = NO;
        tint.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        tint.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.12];
        objc_setAssociatedObject(stock, kEHPassTintKey, tint, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (tint.superview != glass) [glass addSubview:tint];   // inside the glass: survives its "hide stock children" pass
    if (!sEHPassButtons) sEHPassButtons = [NSHashTable weakObjectsHashTable];
    [sEHPassButtons addObject:button];
}

static void EHSyncPassButton(UIView *button) { EHInjectPassButton(button); }

static void EHPassHighlight(UIView *button, BOOL highlighted) {
    if (!LGActive()) return;
    @try {
        UIView *stock = objc_getAssociatedObject(button, kEHPassStockKey);
        UIView *tint = stock ? objc_getAssociatedObject(stock, kEHPassTintKey) : nil;
        if (!stock || !tint) return;
        UIView *visual = EHPassVisual(stock);
        [UIView animateWithDuration:0.3 delay:0
             usingSpringWithDamping:0.65 initialSpringVelocity:0.5
                            options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                         animations:^{
            visual.transform = highlighted ? CGAffineTransformMakeScale(1.16, 1.16) : CGAffineTransformIdentity;
            tint.backgroundColor = highlighted ? [UIColor colorWithWhite:1.0 alpha:0.55]
                                               : [UIColor colorWithWhite:0.0 alpha:0.12];
        } completion:nil];
    } @catch (NSException *exception) {
        LGLog(@"extra: highlight exception %@", exception.reason);
    }
}

// the passcode lock view: scan it for keypad buttons whenever it lays out
static void EHSyncPassRoot(UIView *root) {
    if (!sEHPassRoots) sEHPassRoots = [NSHashTable weakObjectsHashTable];
    [sEHPassRoots addObject:root];
    if (!LGActive()) return;
    if (!root.window) {
        for (UIView *button in sEHPassButtons.allObjects)
            if ([button isDescendantOfView:root]) EHResetPassButton(button);
        return;
    }
    LGDumpOnce(root, [@"passcode root " stringByAppendingString:NSStringFromClass(root.class)]);
    NSMutableArray<UIView *> *buttons = [NSMutableArray array];
    EHCollectPadButtons(root, 0, buttons);
    static NSUInteger lastCount = NSNotFound;
    if (buttons.count != lastCount) { lastCount = buttons.count; LGLog(@"extra: passcode root found %lu buttons", (unsigned long)buttons.count); }
    for (UIView *button in buttons) EHInjectPassButton(button);
}

%group EHPassRootA
%hook SBUIPasscodeLockViewBase
- (void)didMoveToWindow { %orig; EHRun((UIView *)self, EHSyncPassRoot); }
- (void)layoutSubviews  { %orig; EHRun((UIView *)self, EHSyncPassRoot); }
%end
%end

%group EHPassRootB
%hook SBUIPasscodeLockViewWithKeypad
- (void)didMoveToWindow { %orig; EHRun((UIView *)self, EHSyncPassRoot); }
- (void)layoutSubviews  { %orig; EHRun((UIView *)self, EHSyncPassRoot); }
%end
%end

// known button classes (hooked only if they exist): same injection plus the press animation
%group EHPassBtnA
%hook SBPasscodeNumberPadButton
- (void)didMoveToWindow { %orig; EHRun((UIView *)self, EHSyncPassButton); }
- (void)layoutSubviews  { %orig; EHRun((UIView *)self, EHSyncPassButton); }
- (void)setHighlighted:(BOOL)highlighted { %orig; EHRun((UIView *)self, EHSyncPassButton); EHPassHighlight((UIView *)self, highlighted); }
%end
%end

%group EHPassBtnB
%hook TPNumberPadButton
- (void)didMoveToWindow { %orig; EHRun((UIView *)self, EHSyncPassButton); }
- (void)layoutSubviews  { %orig; EHRun((UIView *)self, EHSyncPassButton); }
- (void)setHighlighted:(BOOL)highlighted { %orig; EHRun((UIView *)self, EHSyncPassButton); EHPassHighlight((UIView *)self, highlighted); }
%end
%end

%group EHPassBtnC
%hook SBUIPasscodeLockNumberPadButton
- (void)didMoveToWindow { %orig; EHRun((UIView *)self, EHSyncPassButton); }
- (void)layoutSubviews  { %orig; EHRun((UIView *)self, EHSyncPassButton); }
- (void)setHighlighted:(BOOL)highlighted { %orig; EHRun((UIView *)self, EHSyncPassButton); EHPassHighlight((UIView *)self, highlighted); }
%end
%end

%group EHPassBtnD
%hook SBUIPasscodeNumberPadButton
- (void)didMoveToWindow { %orig; EHRun((UIView *)self, EHSyncPassButton); }
- (void)layoutSubviews  { %orig; EHRun((UIView *)self, EHSyncPassButton); }
- (void)setHighlighted:(BOOL)highlighted { %orig; EHRun((UIView *)self, EHSyncPassButton); EHPassHighlight((UIView *)self, highlighted); }
%end
%end

#pragma mark - iOS 12 keyboard background & process hooks

static BOOL EHIsKeyboardBackdrop(UIView *view) {
    return [NSStringFromClass(view.class) isEqualToString:@"UIKBBackdropView"] && view.window && view.superview;
}

static void EHSyncKeyboard(UIView *stock) {
    if (!sEHKeyboardBackdrops) sEHKeyboardBackdrops = [NSHashTable weakObjectsHashTable];
    [sEHKeyboardBackdrops addObject:stock];
    if (!LGActive()) return;
    if (!EHIsKeyboardBackdrop(stock) || !LGHostEnabled(@"Keyboard")) { EHRemove(stock); return; }
    LGDumpOnce(stock, @"UIKBBackdropView");
    EHInstall(stock, @"Keyboard", 0.0);
}

%group EHKB
%hook UIInputWindowController
- (void)viewDidLoad {
    %orig;
}
- (void)viewDidLayoutSubviews {
    %orig;
    UIView *inputView = [self inputView];
    if (inputView && LGActive() && LGHostEnabled(@"Keyboard")) {
        // Active process keyboard root container handling
    }
}
%end

%hook UIKeyboardImpl
+ (id)sharedInstance {
    return %orig;
}
- (void)setDelegate:(id)delegate {
    %orig;
}
%end

%hook UIKeyboardLayoutStar
- (void)layoutSubviews {
    %orig;
}
%end

%hook UIKBBackdropView
- (void)didMoveToWindow { %orig; EHRun((UIView *)self, EHSyncKeyboard); }
- (void)layoutSubviews  { %orig; EHRun((UIView *)self, EHSyncKeyboard); }
- (void)setFrame:(CGRect)frame { %orig; EHRun((UIView *)self, EHSyncKeyboard); }
- (void)setAlpha:(CGFloat)alpha {
    %orig;
    UIView *container = objc_getAssociatedObject(self, kEHContainerKey);
    if (container) container.alpha = alpha;   // sibling mode: follow the stock fade
}
%end
%end

#pragma mark - init (idempotent, retried when frameworks load late)

static BOOL sInitRootA, sInitRootB, sInitBtnA, sInitBtnB, sInitBtnC, sInitBtnD, sImageHook, sInitKB;

static void EHLogClasses(NSString *when) {
    unsigned int count = 0;
    Class *classes = objc_copyClassList(&count);
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (unsigned int i = 0; i < count && names.count < 100; i++) {
        NSString *name = NSStringFromClass(classes[i]);
        if ([name rangeOfString:@"NumberPad"].location != NSNotFound ||
            [name rangeOfString:@"PasscodeLock"].location != NSNotFound ||
            [name hasPrefix:@"UIKBInput"] || [name hasPrefix:@"UIKBBackdrop"])
            [names addObject:name];
    }
    free(classes);
    [names sortUsingSelector:@selector(compare:)];
    LGLog(@"extra classes (%@): %@", when, [names componentsJoinedByString:@", "]);
}

static void EHInitPasscode(void) {
    if (!sEHIsSpringBoard) return;
    if (!sInitRootA && NSClassFromString(@"SBUIPasscodeLockViewBase"))        { sInitRootA = YES; %init(EHPassRootA); }
    if (!sInitRootB && NSClassFromString(@"SBUIPasscodeLockViewWithKeypad"))  { sInitRootB = YES; %init(EHPassRootB); }
    if (!sInitBtnA && NSClassFromString(@"SBPasscodeNumberPadButton"))        { sInitBtnA = YES; %init(EHPassBtnA); }
    if (!sInitBtnB && NSClassFromString(@"TPNumberPadButton"))                { sInitBtnB = YES; %init(EHPassBtnB); }
    if (!sInitBtnC && NSClassFromString(@"SBUIPasscodeLockNumberPadButton"))  { sInitBtnC = YES; %init(EHPassBtnC); }
    if (!sInitBtnD && NSClassFromString(@"SBUIPasscodeNumberPadButton"))      { sInitBtnD = YES; %init(EHPassBtnD); }
    LGLog(@"extra passcode init: rootA=%d rootB=%d btnA=%d btnB=%d btnC=%d btnD=%d",
          sInitRootA, sInitRootB, sInitBtnA, sInitBtnB, sInitBtnC, sInitBtnD);
}

static void EHImageAdded(const struct mach_header *header, intptr_t slide) {
    Dl_info info;
    if (!dladdr(header, &info) || !info.dli_fname) return;
    if (strstr(info.dli_fname, "TelephonyUI") || strstr(info.dli_fname, "SpringBoardUIServices"))
        dispatch_async(dispatch_get_main_queue(), ^{ EHInitPasscode(); });
}

static void EHRelayoutTracked(void) {
    for (UIView *view in sEHKeyboardBackdrops.allObjects) if (view.window) [view setNeedsLayout];
    for (UIView *view in sEHPassRoots.allObjects) if (view.window) [view setNeedsLayout];
}

%ctor {
    @autoreleasepool {
        NSBundle *main = NSBundle.mainBundle;
        NSString *bundleID = main.bundleIdentifier;
        if (!bundleID || ![main.bundlePath hasSuffix:@".app"]) return;            // apps + SpringBoard, no daemons/extensions
        if (NSProcessInfo.processInfo.operatingSystemVersion.majorVersion != 12) return;
        if (LGKillSwitchPresent()) return;
        if (!LGPrefBool(@"Global.Enabled", YES)) return;
        if (!LGGlassSupported()) return;

        sEHIsSpringBoard = [bundleID isEqualToString:@"com.apple.springboard"];

        if (LGHostEnabled(@"Keyboard") && (NSClassFromString(@"UIKBBackdropView") || NSClassFromString(@"UIInputWindowController"))) { sInitKB = YES; %init(EHKB); }
        if (sEHIsSpringBoard && LGHostEnabled(@"Passcode")) {
            EHInitPasscode();
            if (!sImageHook) { sImageHook = YES; _dyld_register_func_for_add_image(EHImageAdded); }
        }
        LGLog(@"extra loaded in %@ (keyboard hooks=%d)", bundleID, sInitKB);

        BOOL springBoard = sEHIsSpringBoard;
        NSTimeInterval delay = springBoard ? 3.0 : 1.0;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            LGSetActive(YES);
            EHRelayoutTracked();
            if (springBoard) {
                EHLogClasses(@"at activation");
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                    EHInitPasscode();
                    EHLogClasses(@"20 s later");
                });
            }
        });
    }
}
