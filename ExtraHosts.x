// Extra hosts for the iOS 12 port: lock screen passcode keypad, keyboard background, alerts.
// Built as its own dylib (LiquidAss12Extra, filter com.apple.UIKit) so it loads in SpringBoard and in apps.
//
// What the iOS 12 debug logs showed, and what this file does about it:
//  * UIKBBackdropView is a UIVisualEffectView on iOS 12. Those refuse added subviews (they throw), so any
//    UIVisualEffectView / backdrop-layer stock view gets the glass NEXT to it (sibling mode), never inside it.
//  * keypad buttons are 95x88 (not square) and hold a 75x75 round fill view with alpha 0.15
//  * UIKBBackdropView is also used for the small key-popup bubbles: only wide backdrops get glass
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

static void *kEHContainerKey = &kEHContainerKey;            // sibling container next to a stock view
static void *kEHHiddenByUsKey = &kEHHiddenByUsKey;
static void *kEHSuppressHiddenKey = &kEHSuppressHiddenKey;  // set while WE change stock.hidden
static void *kEHRequestedHiddenKey = &kEHRequestedHiddenKey; // what the stock code last asked for
static void *kEHPassStockKey = &kEHPassStockKey;
static void *kEHPassBgKey = &kEHPassBgKey;
static void *kEHPassTintKey = &kEHPassTintKey;
static void *kEHAlertContainerKey = &kEHAlertContainerKey;
static void *kEHAlertHiddenKey = &kEHAlertHiddenKey;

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

#pragma mark - install helpers

static BOOL EHLayerIsBackdrop(UIView *view) {
    Class backdrop = NSClassFromString(@"CABackdropLayer");
    return backdrop && [view.layer isKindOfClass:backdrop];
}

// views that cannot take subviews or have their own layer as the blur: glass goes beside them
static BOOL EHNeedsSibling(UIView *view) {
    return EHLayerIsBackdrop(view) || [view isKindOfClass:UIVisualEffectView.class];
}

static void EHSetStockHidden(UIView *stock, BOOL hidden) {
    objc_setAssociatedObject(stock, kEHSuppressHiddenKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    stock.hidden = hidden;
    objc_setAssociatedObject(stock, kEHSuppressHiddenKey, nil, OBJC_ASSOCIATION_ASSIGN);
}

static void EHRemoveSibling(UIView *stock) {
    UIView *container = objc_getAssociatedObject(stock, kEHContainerKey);
    if (container) {
        LGRemoveGlass(container);
        [container removeFromSuperview];
        objc_setAssociatedObject(stock, kEHContainerKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if ([objc_getAssociatedObject(stock, kEHHiddenByUsKey) boolValue]) {
        objc_setAssociatedObject(stock, kEHHiddenByUsKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        EHSetStockHidden(stock, [objc_getAssociatedObject(stock, kEHRequestedHiddenKey) boolValue]);
    }
}

static void EHRemove(UIView *stock) {
    if (!stock) return;
    LGRemoveGlass(stock);
    EHRemoveSibling(stock);
}

static UIView *EHInstall(UIView *stock, NSString *prefix, CGFloat radius) {
    if (!stock) return nil;
    if (!EHNeedsSibling(stock)) {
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
        EHSetStockHidden(stock, YES);
    }
    return glass;
}

#pragma mark - lock screen passcode keypad

// the round fill view of a keypad button (iOS 12 log: 75x75 plain UIView, alpha 0.15, radius 37.5)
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
        CGFloat score = fabs(sub.layer.cornerRadius - MIN(w, h) * 0.5) + sub.subviews.count * 50.0 +
                        fabs(sub.alpha - 0.15) * 20.0 + (blurry ? 30.0 : 0.0);
        if (score < bestScore) { best = sub; bestScore = score; }
    }
    return best;
}

static BOOL EHIsPadButton(UIView *view) {
    if (![view isKindOfClass:UIControl.class]) return NO;
    CGFloat w = CGRectGetWidth(view.bounds), h = CGRectGetHeight(view.bounds);
    if (w < 45.0 || w > 130.0 || h < 45.0 || h > 130.0 || fabs(w - h) > 20.0) return NO;   // iOS 12: 95 x 88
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

static UIView *EHPassVisual(UIView *stock) {
    return objc_getAssociatedObject(stock, kEHContainerKey) ?: stock;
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
        stock.backgroundColor = UIColor.clearColor;
        stock.alpha = 1.0;   // iOS 12 stock fill has alpha 0.15; set to 1.0 so glass shows
        stock.layer.cornerRadius = radius;
        stock.layer.masksToBounds = YES;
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
    if (tint.superview != glass) [glass addSubview:tint];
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
        if ([NSStringFromClass(stock.class) isEqualToString:@"UIView"]) {
            stock.backgroundColor = UIColor.clearColor;
            stock.alpha = 1.0;   // prevent iOS from resetting alpha back to 0.15 on tap
        }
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

#pragma mark - keyboard background

// iOS 12 log: UIKBBackdropView (a UIVisualEffectView) inside UIKBInputBackdropView, 320 wide.
// The same class is used for the small key-popup bubbles (102x114), which are left alone.
static BOOL EHIsKeyboardBackdrop(UIView *view) {
    return [NSStringFromClass(view.class) isEqualToString:@"UIKBBackdropView"] && view.window && view.superview &&
           CGRectGetWidth(view.bounds) >= 200.0 && CGRectGetHeight(view.bounds) >= 20.0;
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
%hook UIKBBackdropView
- (void)didMoveToWindow { %orig; EHRun((UIView *)self, EHSyncKeyboard); }
- (void)layoutSubviews  { %orig; EHRun((UIView *)self, EHSyncKeyboard); }
- (void)setFrame:(CGRect)frame { %orig; EHRun((UIView *)self, EHSyncKeyboard); }
- (void)setAlpha:(CGFloat)alpha {
    %orig;
    UIView *container = objc_getAssociatedObject(self, kEHContainerKey);
    if (container) container.alpha = alpha;   // follow the stock fade
}
- (void)setHidden:(BOOL)hidden {
    if ([objc_getAssociatedObject(self, kEHSuppressHiddenKey) boolValue]) { %orig; return; }
    objc_setAssociatedObject(self, kEHRequestedHiddenKey, @(hidden), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    UIView *container = objc_getAssociatedObject(self, kEHContainerKey);
    if (container) { container.hidden = hidden; %orig(YES); return; }   // we own the visible part
    %orig;
}
%end
%end

#pragma mark - alerts (UIAlertController, alert style)

static UIView *EHFindByPrefix(UIView *view, NSString *prefix, NSUInteger depth) {
    if (!view || depth > 10) return nil;
    if ([NSStringFromClass(view.class) hasPrefix:prefix]) return view;
    for (UIView *sub in view.subviews) {
        UIView *match = EHFindByPrefix(sub, prefix, depth + 1);
        if (match) return match;
    }
    return nil;
}

// stock blur effect views inside the alert (not our own container)
static void EHCollectBlurViews(UIView *root, UIView *skip, NSMutableArray<UIVisualEffectView *> *out) {
    for (UIView *sub in root.subviews) {
        if (sub == skip) continue;
        if ([sub isKindOfClass:UIVisualEffectView.class]) {
            UIVisualEffectView *effectView = (UIVisualEffectView *)sub;
            if ([effectView.effect isKindOfClass:UIBlurEffect.class] && CGRectGetWidth(effectView.bounds) >= 100.0)
                [out addObject:effectView];
        }
        EHCollectBlurViews(sub, skip, out);
    }
}

static void EHAlertRemove(UIAlertController *controller) {
    UIView *container = objc_getAssociatedObject(controller, kEHAlertContainerKey);
    if (container) {
        LGRemoveGlass(container);
        [container removeFromSuperview];
        objc_setAssociatedObject(controller, kEHAlertContainerKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    NSHashTable<UIView *> *hidden = objc_getAssociatedObject(controller, kEHAlertHiddenKey);
    for (UIView *view in hidden.allObjects) view.hidden = NO;
    objc_setAssociatedObject(controller, kEHAlertHiddenKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void EHAlertInstall(UIAlertController *controller) {
    if (!LGActive()) return;
    if (controller.preferredStyle != UIAlertControllerStyleAlert || !controller.isViewLoaded ||
        !LGHostEnabled(@"Alerts")) { EHAlertRemove(controller); return; }
    UIView *root = controller.view;
    if (!root.window) return;

    UIView *container = objc_getAssociatedObject(controller, kEHAlertContainerKey);
    NSMutableArray<UIVisualEffectView *> *blurs = [NSMutableArray array];
    EHCollectBlurViews(root, container, blurs);

    // the alert box: the phone chrome view, else the action group view, else whatever holds the stock blur
    UIView *chrome = EHFindByPrefix(root, @"_UIAlertControllerPhoneTVMacView", 0)
                  ?: EHFindByPrefix(root, @"_UIAlertControllerInterfaceActionGroupView", 0)
                  ?: blurs.firstObject.superview;
    if (!chrome || !chrome.window || CGRectIsEmpty(chrome.bounds)) { LGDumpOnce(root, @"alert (no chrome found)"); return; }
    LGDumpOnce(root, @"alert");

    if (!container) {
        container = [[UIView alloc] initWithFrame:chrome.bounds];
        container.userInteractionEnabled = NO;
        container.backgroundColor = UIColor.clearColor;
        container.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        objc_setAssociatedObject(controller, kEHAlertContainerKey, container, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (container.superview != chrome) [chrome insertSubview:container atIndex:0];
    if (!CGRectEqualToRect(container.frame, chrome.bounds)) container.frame = chrome.bounds;
    CGFloat radius = chrome.layer.cornerRadius > 0.5 ? chrome.layer.cornerRadius : 13.0;
    if (!LGInstallGlass(container, @"Alerts", radius)) { EHAlertRemove(controller); return; }

    // hide the stock blur's backdrop + tint layers, keep its content view (labels may live there)
    NSHashTable<UIView *> *hidden = objc_getAssociatedObject(controller, kEHAlertHiddenKey);
    if (!hidden) {
        hidden = [NSHashTable weakObjectsHashTable];
        objc_setAssociatedObject(controller, kEHAlertHiddenKey, hidden, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    for (UIVisualEffectView *effectView in blurs) {
        for (UIView *sub in effectView.subviews) {
            if (sub == effectView.contentView || sub.hidden) continue;
            sub.hidden = YES;
            [hidden addObject:sub];
        }
    }
}

static void EHAlertRun(UIAlertController *controller, BOOL install) {
    if (!controller || sEHBusy) return;
    sEHBusy = YES;
    @try {
        if (install) EHAlertInstall(controller); else EHAlertRemove(controller);
    } @catch (NSException *exception) {
        LGLog(@"extra: alert exception %@ %@", exception.name, exception.reason);
    } @finally {
        sEHBusy = NO;
    }
}

%group EHAlerts
%hook UIAlertController
- (void)viewDidAppear:(BOOL)animated { %orig; EHAlertRun((UIAlertController *)self, YES); }
- (void)viewDidLayoutSubviews        { %orig; EHAlertRun((UIAlertController *)self, YES); }
- (void)viewDidDisappear:(BOOL)animated { %orig; EHAlertRun((UIAlertController *)self, NO); }
%end
%end

#pragma mark - init (idempotent, retried when frameworks load late)

static BOOL sInitRootA, sInitRootB, sInitBtnA, sInitBtnB, sInitBtnC, sInitBtnD, sImageHook, sInitKB, sInitAlerts;

static void EHLogClasses(NSString *when) {
    unsigned int count = 0;
    Class *classes = objc_copyClassList(&count);
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (unsigned int i = 0; i < count && names.count < 100; i++) {
        NSString *name = NSStringFromClass(classes[i]);
        if ([name rangeOfString:@"NumberPad"].location != NSNotFound ||
            [name rangeOfString:@"PasscodeLock"].location != NSNotFound ||
            [name hasPrefix:@"UIKBInput"] || [name hasPrefix:@"UIKBBackdrop"] ||
            [name hasPrefix:@"_UIAlertController"] || [name hasPrefix:@"_UIInterfaceActionGroup"])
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

        if (LGHostEnabled(@"Keyboard") && NSClassFromString(@"UIKBBackdropView")) { sInitKB = YES; %init(EHKB); }
        if (LGHostEnabled(@"Alerts") && NSClassFromString(@"UIAlertController"))  { sInitAlerts = YES; %init(EHAlerts); }
        if (sEHIsSpringBoard && LGHostEnabled(@"Passcode")) {
            EHInitPasscode();
            if (!sImageHook) { sImageHook = YES; _dyld_register_func_for_add_image(EHImageAdded); }
        }
        LGLog(@"extra loaded in %@ (keyboard=%d alerts=%d)", bundleID, sInitKB, sInitAlerts);

        BOOL springBoard = sEHIsSpringBoard;
        NSTimeInterval delay = springBoard ? 3.0 : 1.0;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            LGSetActive(YES);
            EHRelayoutTracked();
            if (springBoard) {
                EHLogClasses(@"at activation");
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                    EHInitPasscode();
                });
            }
        });
    }
}
