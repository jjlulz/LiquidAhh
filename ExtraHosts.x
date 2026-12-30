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
#import <objc/message.h>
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

// load LiquidGlassKit lazily, the first time a host that uses Metal is about to get glass
static void EHEnsureMetal(NSString *prefix) {
    static BOOL tried;
    if (tried) return;
    if (!LGPrefBool(@"Metal.Enabled", YES) || !LGPrefBool([prefix stringByAppendingString:@".Metal"], YES)) return;
    tried = YES;
    LGMetalPrepare();   // idempotent; falls back to the blur by itself if anything is off
}

static UIView *EHInstall(UIView *stock, NSString *prefix, CGFloat radius) {
    if (!stock) return nil;
    EHEnsureMetal(prefix);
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

// iOS 12 Cover Sheet / Notification Center host.
// The iOS 13+ SBCoverSheetPanelBackgroundContainerView and window-scene hooks from the
// modern implementation do not exist on iOS 12, so this version hooks the legacy
// SBNotificationCenterViewController and installs the glass behind its content.
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

static const void *kEHCoverSheetGlassKey = &kEHCoverSheetGlassKey;
static const void *kEHCoverSheetOriginalBackgroundKey = &kEHCoverSheetOriginalBackgroundKey;
static NSHashTable<UIView *> *sEHCoverSheetRoots;

static NSString * const kEHCoverSheetMetalResources = @"/Library/Application Support/LiquidAss/Metal";

static UIView *EHCoverSheetMetalInstall(UIView *root) {
    if (!root || !LGActive() || !LGHostEnabled(@"CoverSheet")) return nil;

    Class host = NSClassFromString(@"LGMetalGlassHost");
    SEL install = NSSelectorFromString(@"installInView:resourceDirectory:");
    if (host && [host respondsToSelector:install]) {
        UIView *(*invoke)(id, SEL, UIView *, NSString *) =
            (UIView *(*)(id, SEL, UIView *, NSString *))objc_msgSend;
        UIView *glass = invoke(host, install, root, kEHCoverSheetMetalResources);
        if (glass) {
            objc_setAssociatedObject(root, kEHCoverSheetGlassKey, glass, OBJC_ASSOCIATION_ASSIGN);
            return glass;
        }
    }
    return nil;
}

static UIView *EHCoverSheetFindBackground(UIView *root, NSUInteger depth) {
    if (!root || depth > 5) return nil;
    NSString *name = NSStringFromClass(root.class);
    BOOL notificationView = [name rangeOfString:@"NotificationCenter" options:NSCaseInsensitiveSearch].location != NSNotFound;
    BOOL backgroundName = [name rangeOfString:@"Background" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                          [name rangeOfString:@"Backdrop" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                          [name rangeOfString:@"Panel" options:NSCaseInsensitiveSearch].location != NSNotFound;
    if (notificationView && backgroundName && CGRectGetWidth(root.bounds) > 100.0 && CGRectGetHeight(root.bounds) > 60.0)
        return root;
    for (UIView *child in root.subviews) {
        UIView *found = EHCoverSheetFindBackground(child, depth + 1);
        if (found) return found;
    }
    return nil;
}

static void EHCoverSheetRemove(UIView *root) {
    if (!root) return;
    Class host = NSClassFromString(@"LGMetalGlassHost");
    SEL remove = NSSelectorFromString(@"removeFromView:");
    if (host && [host respondsToSelector:remove]) {
        ((void (*)(id, SEL, UIView *))objc_msgSend)(host, remove, root);
    }
    LGRemoveGlass(root);
    id original = objc_getAssociatedObject(root, kEHCoverSheetOriginalBackgroundKey);
    if (original) root.backgroundColor = original == NSNull.null ? nil : original;
    objc_setAssociatedObject(root, kEHCoverSheetOriginalBackgroundKey, nil, OBJC_ASSOCIATION_ASSIGN);
    objc_setAssociatedObject(root, kEHCoverSheetGlassKey, nil, OBJC_ASSOCIATION_ASSIGN);
    [sEHCoverSheetRoots removeObject:root];
}

static void EHCoverSheetSync(UIView *controllerRoot) {
    if (!controllerRoot) return;
    if (!sEHCoverSheetRoots) sEHCoverSheetRoots = [NSHashTable weakObjectsHashTable];
    UIView *target = EHCoverSheetFindBackground(controllerRoot, 0) ?: controllerRoot;
    [sEHCoverSheetRoots addObject:target];

    if (!LGActive() || !LGHostEnabled(@"CoverSheet") || !target.window) {
        EHCoverSheetRemove(target);
        return;
    }

    if (!objc_getAssociatedObject(target, kEHCoverSheetOriginalBackgroundKey)) {
        objc_setAssociatedObject(target, kEHCoverSheetOriginalBackgroundKey,
            target.backgroundColor ?: (id)NSNull.null, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    // Keep the stock opaque fill from hiding the glass while leaving all notification
    // subviews and their interaction untouched.
    target.backgroundColor = UIColor.clearColor;

    UIView *metal = EHCoverSheetMetalInstall(target);
    if (!metal) {
        // Safe fallback to the existing ExtraHosts glass implementation if Swift/Metal
        // runtime resources are unavailable. The host remains independently switchable.
        EHInstall(target, @"CoverSheet", 0.0);
    }
}

%group EHCoverSheet
%hook SBNotificationCenterViewController
- (void)viewDidLoad {
    %orig;
    EHCoverSheetSync(self.view);
}
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    EHCoverSheetSync(self.view);
}
- (void)viewDidLayoutSubviews {
    %orig;
    EHCoverSheetSync(self.view);
}
%end
%end

static void EHInitCoverSheet(void) {
    if (!sEHIsSpringBoard || !LGHostEnabled(@"CoverSheet")) return;
    if (NSClassFromString(@"SBNotificationCenterViewController")) {
        %init(EHCoverSheet);
        LGLog(@"extra: iOS 12 Cover Sheet host initialized (SBNotificationCenterViewController)");
    } else {
        LGLog(@"extra: iOS 12 Cover Sheet controller class not found; host not installed");
    }
}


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
// Port of the original Alerts host (dylv's Alerts.x) to iOS 12 on this project's glass layer:
// big continuous glass card, left-aligned header, pill action buttons with a press highlight,
// separators hidden, destructive actions in red. Left out on purpose: the global UILabel hooks (every
// label in every app would run through them) and the iPad hover gesture (iOS 13+).

static void *kEHAlertGlassKey = &kEHAlertGlassKey;                    // controller -> glass container
static void *kEHAlertSuppressedKey = &kEHAlertSuppressedKey;          // controller -> saved stock backdrop states
static void *kEHAlertActionBackgroundKey = &kEHAlertActionBackgroundKey;
static void *kEHAlertActionPressKey = &kEHAlertActionPressKey;
static void *kEHAlertActionHighlightedKey = &kEHAlertActionHighlightedKey;
static void *kEHAlertActionDestructiveKey = &kEHAlertActionDestructiveKey;
static void *kEHAlertActionBaseFontKey = &kEHAlertActionBaseFontKey;
static void *kEHAlertActionLabelWidthKey = &kEHAlertActionLabelWidthKey;
static void *kEHAlertHeaderPendingKey = &kEHAlertHeaderPendingKey;
static void *kEHAlertDescriptionBaseFontKey = &kEHAlertDescriptionBaseFontKey;

static const CGFloat kEHAlertRadius = 35.0;
static const CGFloat kEHAlertActionHeight = 48.0;

static BOOL EHAlertsEnabled(void) {
    return LGActive() && LGHostEnabled(@"Alerts");
}

static void EHAlertGuard(void (^block)(void)) {
    @try {
        block();
    } @catch (NSException *exception) {
        LGLog(@"extra: alert exception %@ %@", exception.name, exception.reason);
    }
}

static void EHContinuousCorners(CALayer *layer) {
    if ([layer respondsToSelector:NSSelectorFromString(@"setContinuousCorners:")])
        @try { [layer setValue:@YES forKey:@"continuousCorners"]; } @catch (__unused NSException *e) {}
}

static BOOL EHAlertViewUsesAlertStyle(UIView *view) {
    for (UIResponder *responder = view; responder; responder = responder.nextResponder) {
        if ([responder isKindOfClass:UIAlertController.class])
            return ((UIAlertController *)responder).preferredStyle == UIAlertControllerStyleAlert;
    }
    return NO;
}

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

// the alert box: the phone chrome view, else the action group view, else whatever holds the stock blur
static UIView *EHAlertChrome(UIView *root) {
    UIView *chrome = EHFindByPrefix(root, @"_UIAlertControllerPhoneTVMacView", 0);
    if (chrome) return chrome;
    chrome = EHFindByPrefix(root, @"_UIAlertControllerInterfaceActionGroupView", 0);
    if (chrome) return chrome;
    NSMutableArray<UIVisualEffectView *> *blurs = [NSMutableArray array];
    EHCollectBlurViews(root, nil, blurs);
    return blurs.firstObject.superview;
}

#pragma mark alerts: debug dump

static void EHDumpAlertTree(UIView *view, NSUInteger depth, NSMutableString *out) {
    NSString *indent = [@"" stringByPaddingToLength:depth * 2 withString:@" " startingAtIndex:0];
    NSString *extra = @"";
    if ([view isKindOfClass:UILabel.class]) {
        UILabel *label = (UILabel *)view;
        extra = [NSString stringWithFormat:@" text=\"%@\" font=%.1f align=%ld", label.text, label.font.pointSize, (long)label.textAlignment];
    }
    [out appendFormat:@"%@%@ frame=%@ hidden=%d alpha=%.2f layer=%@ r=%.1f%@\n", indent, NSStringFromClass(view.class),
        NSStringFromCGRect(view.frame), view.hidden, view.alpha, NSStringFromClass(view.layer.class),
        view.layer.cornerRadius, extra];
    if (depth >= 9) return;
    for (UIView *sub in view.subviews) EHDumpAlertTree(sub, depth + 1, out);
}

static void EHDumpAlertOnce(UIView *root, NSString *tag) {
    static NSMutableSet<NSString *> *done;
    if (!done) done = [NSMutableSet set];
    if ([done containsObject:tag]) return;
    [done addObject:tag];
    NSMutableString *out = [NSMutableString stringWithFormat:@"--- dump %@ ---\n", tag];
    EHDumpAlertTree(root, 0, out);
    LGLog(@"%@", out);
}

#pragma mark alerts: stock backdrop + glass

static BOOL EHAlertViewHasBackdropAncestor(UIView *view, UIView *chrome) {
    for (UIView *ancestor = view.superview; ancestor && ancestor != chrome; ancestor = ancestor.superview) {
        if ([NSStringFromClass(ancestor.class) containsString:@"Backdrop"]) return YES;
    }
    return NO;
}

static void EHAlertCollectStockBackdrops(UIView *root, UIView *chrome, UIView *skip, NSMutableArray<UIView *> *matches) {
    for (UIView *subview in root.subviews) {
        if (subview == skip) continue;
        NSString *className = NSStringFromClass(subview.class);
        BOOL stockEffect = [subview isKindOfClass:UIVisualEffectView.class] && EHAlertViewHasBackdropAncestor(subview, chrome);
        BOOL stockBackdrop = [className containsString:@"VisualEffectBackdrop"];
        if (stockEffect || stockBackdrop) { [matches addObject:subview]; continue; }
        EHAlertCollectStockBackdrops(subview, chrome, skip, matches);
    }
}

static void EHAlertSuppressStock(UIAlertController *controller, UIView *chrome, UIView *container) {
    NSMutableArray<UIView *> *matches = [NSMutableArray array];
    EHAlertCollectStockBackdrops(chrome, chrome, container, matches);
    // iOS 12: the alert box is usually a plain blur effect view: hide its backdrop + tint layers, keep its content
    NSMutableArray<UIVisualEffectView *> *blurs = [NSMutableArray array];
    EHCollectBlurViews(chrome, container, blurs);
    for (UIVisualEffectView *effectView in blurs)
        for (UIView *sub in effectView.subviews)
            if (sub != effectView.contentView) [matches addObject:sub];

    NSMutableArray<NSDictionary *> *states = objc_getAssociatedObject(controller, kEHAlertSuppressedKey);
    if (!states) {
        states = [NSMutableArray array];
        objc_setAssociatedObject(controller, kEHAlertSuppressedKey, states, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    for (UIView *view in matches) {
        BOOL remembered = NO;
        for (NSDictionary *state in states) if (state[@"view"] == view) { remembered = YES; break; }
        if (!remembered) [states addObject:@{ @"view": view, @"hidden": @(view.hidden), @"alpha": @(view.alpha) }];
        view.hidden = YES;
        view.alpha = 0.0;
    }
}

static void EHAlertRestoreStock(UIAlertController *controller) {
    NSArray<NSDictionary *> *states = objc_getAssociatedObject(controller, kEHAlertSuppressedKey);
    for (NSDictionary *state in states) {
        UIView *view = state[@"view"];
        if (!view) continue;
        view.hidden = [state[@"hidden"] boolValue];
        view.alpha = [state[@"alpha"] doubleValue];
    }
    objc_setAssociatedObject(controller, kEHAlertSuppressedKey, nil, OBJC_ASSOCIATION_ASSIGN);
}

#pragma mark alerts: action sheets (long-press menus, e.g. a link in Safari)

static void *kEHSheetContainersKey = &kEHSheetContainersKey;     // controller -> [glass containers]
static void *kEHSheetGroupContainerKey = &kEHSheetGroupContainerKey;   // group view -> its glass container

static BOOL EHSheetsEnabled(void) {
    return LGActive() && LGHostEnabled(@"ActionSheet");
}

static void EHSheetRemove(UIAlertController *controller) {
    NSArray<UIView *> *containers = objc_getAssociatedObject(controller, kEHSheetContainersKey);
    for (UIView *container in containers) {
        LGRemoveGlass(container);
        [container removeFromSuperview];
    }
    objc_setAssociatedObject(controller, kEHSheetContainersKey, nil, OBJC_ASSOCIATION_ASSIGN);
}

static void EHCollectGroupViews(UIView *root, NSMutableArray<UIView *> *out) {
    for (UIView *sub in root.subviews) {
        NSString *name = NSStringFromClass(sub.class);
        if ([name hasPrefix:@"_UIAlertControllerInterfaceActionGroupView"] || [name hasPrefix:@"_UIInterfaceActionGroupView"]) {
            [out addObject:sub];
            continue;
        }
        EHCollectGroupViews(sub, out);
    }
}

// the sheet is one or two rounded groups (the actions, and a separate Cancel group): glass behind each
static void EHSheetInstall(UIAlertController *controller) {
    UIView *root = controller.view;
    NSMutableArray<UIView *> *groups = [NSMutableArray array];
    EHCollectGroupViews(root, groups);
    if (!groups.count) {   // fallback: whatever holds a stock blur
        NSMutableArray<UIVisualEffectView *> *blurs = [NSMutableArray array];
        EHCollectBlurViews(root, nil, blurs);
        for (UIVisualEffectView *effectView in blurs)
            if (effectView.superview && ![groups containsObject:effectView.superview]) [groups addObject:effectView.superview];
    }
    if (!groups.count) { if (root.window) EHDumpAlertOnce(root, @"action sheet (no group found)"); return; }
    EHDumpAlertOnce(root, @"action sheet");

    NSMutableArray<UIView *> *containers = objc_getAssociatedObject(controller, kEHSheetContainersKey);
    if (!containers) {
        containers = [NSMutableArray array];
        objc_setAssociatedObject(controller, kEHSheetContainersKey, containers, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    for (UIView *group in groups) {
        if (!group.window || CGRectIsEmpty(group.bounds)) continue;
        group.layer.cornerRadius = 20.0;
        group.clipsToBounds = YES;
        EHContinuousCorners(group.layer);
        UIView *container = objc_getAssociatedObject(group, kEHSheetGroupContainerKey);
        if (!container) {
            container = [[UIView alloc] initWithFrame:group.bounds];
            container.userInteractionEnabled = NO;
            container.backgroundColor = UIColor.clearColor;
            container.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            objc_setAssociatedObject(group, kEHSheetGroupContainerKey, container, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [containers addObject:container];
        }
        if (container.superview != group) [group insertSubview:container atIndex:0];
        if (!CGRectEqualToRect(container.frame, group.bounds)) container.frame = group.bounds;
        EHEnsureMetal(@"ActionSheet");
        if (LGInstallGlass(container, @"ActionSheet", 20.0)) EHAlertSuppressStock(controller, group, container);
    }
}

static void EHAlertRemoveGlass(UIAlertController *controller) {
    EHSheetRemove(controller);
    UIView *container = objc_getAssociatedObject(controller, kEHAlertGlassKey);
    if (container) {
        LGRemoveGlass(container);
        [container removeFromSuperview];
        objc_setAssociatedObject(controller, kEHAlertGlassKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    EHAlertRestoreStock(controller);
}

static void EHAlertInstallGlass(UIAlertController *controller) {
    if (controller.preferredStyle == UIAlertControllerStyleActionSheet && controller.isViewLoaded && EHSheetsEnabled()) {
        EHSheetInstall(controller);
        return;
    }
    if (!EHAlertsEnabled() || controller.preferredStyle != UIAlertControllerStyleAlert || !controller.isViewLoaded) {
        EHAlertRemoveGlass(controller);
        return;
    }
    UIView *root = controller.view;
    UIView *chrome = EHAlertChrome(root);
    if (!chrome || !chrome.window || CGRectIsEmpty(chrome.bounds)) {
        if (root.window) EHDumpAlertOnce(root, @"alert (no chrome found)");
        return;
    }
    EHDumpAlertOnce(root, @"alert");

    chrome.layer.cornerRadius = kEHAlertRadius;      // iOS 12's box is ~13 pt: the card needs the bigger radius
    chrome.clipsToBounds = YES;
    EHContinuousCorners(chrome.layer);

    UIView *container = objc_getAssociatedObject(controller, kEHAlertGlassKey);
    if (!container) {
        container = [[UIView alloc] initWithFrame:chrome.bounds];
        container.userInteractionEnabled = NO;
        container.backgroundColor = UIColor.clearColor;
        container.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        objc_setAssociatedObject(controller, kEHAlertGlassKey, container, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (container.superview != chrome) [chrome insertSubview:container atIndex:0];
    if (!CGRectEqualToRect(container.frame, chrome.bounds)) container.frame = chrome.bounds;
    EHEnsureMetal(@"Alerts");
    if (!LGInstallGlass(container, @"Alerts", kEHAlertRadius)) { EHAlertRemoveGlass(controller); return; }
    EHAlertSuppressStock(controller, chrome, container);
}

#pragma mark alerts: action buttons

static UIColor *EHAlertLabelColor(void) {
    return [UIColor colorWithWhite:0.0 alpha:0.88];   // stand-in for labelColor (iOS 13+); iOS 12 has no dark mode
}

static BOOL EHAlertColorLooksRed(UIColor *color, UITraitCollection *traits) {
    if (!color) return NO;
    UIColor *resolved = color;
    SEL resolve = NSSelectorFromString(@"resolvedColorWithTraitCollection:");
    if ([color respondsToSelector:resolve])
        resolved = ((UIColor *(*)(id, SEL, id))objc_msgSend)(color, resolve, traits) ?: color;
    CGFloat hue = 0.0, saturation = 0.0, brightness = 0.0, alpha = 0.0;
    if ([resolved getHue:&hue saturation:&saturation brightness:&brightness alpha:&alpha])
        return saturation > 0.35 && brightness > 0.35 && (hue < 0.08 || hue > 0.92);
    CGFloat red = 0.0, green = 0.0, blue = 0.0;
    return [resolved getRed:&red green:&green blue:&blue alpha:&alpha] &&
           red > 0.5 && red > green * 1.25 && red > blue * 1.10;
}

static BOOL EHAlertActionLabelIsDestructive(UILabel *label, UIView *representation) {
    NSNumber *stored = objc_getAssociatedObject(label, kEHAlertActionDestructiveKey);
    if (stored) return stored.boolValue;
    BOOL destructive = EHAlertColorLooksRed(label.textColor, label.traitCollection) ||
                       EHAlertColorLooksRed(label.highlightedTextColor, label.traitCollection);
    for (UIView *view = label; !destructive && view; view = view.superview) {
        destructive = EHAlertColorLooksRed(view.tintColor, view.traitCollection);
        if (view == representation) break;
    }
    objc_setAssociatedObject(label, kEHAlertActionDestructiveKey, @(destructive), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return destructive;
}

static UIStackView *EHAlertHorizontalActionStack(UIView *view) {
    for (UIView *ancestor = view.superview; ancestor; ancestor = ancestor.superview) {
        if ([ancestor isKindOfClass:UIStackView.class]) {
            UIStackView *stack = (UIStackView *)ancestor;
            if (stack.axis == UILayoutConstraintAxisHorizontal) return stack;
        }
        if ([NSStringFromClass(ancestor.class) hasPrefix:@"_UIAlertControllerPhoneTVMacView"]) break;
    }
    return nil;
}

static BOOL EHAlertActionUsesHorizontalSlot(UIView *view) {
    CGFloat representationWidth = CGRectGetWidth(view.bounds);
    if (representationWidth > 0.0 && representationWidth < 200.0) return YES;
    if (EHAlertHorizontalActionStack(view)) return YES;

    UIView *actionView = nil;
    UIView *chrome = nil;
    for (UIView *ancestor = view; ancestor; ancestor = ancestor.superview) {
        NSString *className = NSStringFromClass(ancestor.class);
        if ([className isEqualToString:@"_UIAlertControllerActionView"]) actionView = ancestor;
        if ([className hasPrefix:@"_UIAlertControllerPhoneTVMacView"]) { chrome = ancestor; break; }
    }
    CGFloat actionWidth = CGRectGetWidth(actionView.bounds);
    CGFloat chromeWidth = CGRectGetWidth(chrome.bounds);
    return actionWidth > 0.0 && chromeWidth > 0.0 && actionWidth < chromeWidth * 0.75;
}

static void EHAlertStyleActionLabels(UIView *root, UIView *representation) {
    for (UIView *subview in root.subviews) {
        if ([subview isKindOfClass:UILabel.class]) {
            UILabel *label = (UILabel *)subview;
            UIView *background = objc_getAssociatedObject(representation, kEHAlertActionBackgroundKey);
            CGFloat centerOffset = background ? CGRectGetMidX(background.frame) - CGRectGetMidX(representation.bounds) : 0.0;
            label.transform = CGAffineTransformMakeTranslation(centerOffset, 0.0);
            UIColor *textColor = EHAlertActionLabelIsDestructive(label, representation)
                ? UIColor.systemRedColor : EHAlertLabelColor();
            label.alpha = 1.0;
            label.tintAdjustmentMode = UIViewTintAdjustmentModeNormal;
            label.tintColor = textColor;
            label.textColor = textColor;
            label.highlightedTextColor = textColor;
            UIFont *baseFont = objc_getAssociatedObject(label, kEHAlertActionBaseFontKey);
            if (!baseFont) {
                baseFont = label.font;
                objc_setAssociatedObject(label, kEHAlertActionBaseFontKey, baseFont, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            label.font = [UIFont systemFontOfSize:MAX(1.0, baseFont.pointSize - 1.5) weight:UIFontWeightSemibold];
            label.numberOfLines = 1;
            label.lineBreakMode = NSLineBreakByTruncatingTail;
            label.adjustsFontSizeToFitWidth = NO;
            label.layer.filters = nil;               // iOS 12 vibrancy filters would tint the text grey
            label.layer.compositingFilter = nil;
            if (!objc_getAssociatedObject(label, kEHAlertActionLabelWidthKey)) {
                CGFloat inset = EHAlertActionUsesHorizontalSlot(representation) ? 16.0 : 64.0;
                NSLayoutConstraint *width = [label.widthAnchor constraintLessThanOrEqualToAnchor:representation.widthAnchor
                                                                                       constant:-inset];
                width.priority = UILayoutPriorityRequired - 1.0;
                width.active = YES;
                objc_setAssociatedObject(label, kEHAlertActionLabelWidthKey, width, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
        }
        EHAlertStyleActionLabels(subview, representation);
    }
}

static void EHAlertHideActionSeparators(UIView *root) {
    for (UIView *subview in root.subviews) {
        if ([NSStringFromClass(subview.class) isEqualToString:@"_UIInterfaceActionVibrantSeparatorView"]) {
            subview.hidden = YES;
            subview.alpha = 0.0;
            continue;
        }
        EHAlertHideActionSeparators(subview);
    }
}

static BOOL EHAlertViewIsInsideControllerChrome(UIView *view) {
    for (UIView *ancestor = view; ancestor; ancestor = ancestor.superview) {
        NSString *className = NSStringFromClass(ancestor.class);
        if ([className hasPrefix:@"_UIAlertControllerPhoneTVMacView"] ||
            [className isEqualToString:@"_UIAlertControllerView"] ||
            [className isEqualToString:@"_UIAlertControllerInterfaceActionGroupView"]) return YES;
    }
    return NO;
}

static void EHAlertInvalidateActionHierarchy(UIView *representation) {
    for (UIView *ancestor = representation; ancestor; ancestor = ancestor.superview) {
        if ([ancestor isKindOfClass:UIStackView.class]) {
            UIStackView *stack = (UIStackView *)ancestor;
            BOOL horizontalPair = stack.axis == UILayoutConstraintAxisHorizontal && stack.arrangedSubviews.count == 2;
            stack.layoutMargins = horizontalPair ? UIEdgeInsetsMake(16.0, 16.0, 16.0, 16.0)
                                                 : UIEdgeInsetsMake(16.0, 0.0, 16.0, 0.0);
            stack.layoutMarginsRelativeArrangement = YES;
            stack.spacing = stack.arrangedSubviews.count > 1 ? 8.0 : 0.0;
        }
        [ancestor invalidateIntrinsicContentSize];
        [ancestor setNeedsUpdateConstraints];
        [ancestor setNeedsLayout];
        if ([NSStringFromClass(ancestor.class) hasPrefix:@"_UIAlertControllerPhoneTVMacView"]) {
            EHAlertHideActionSeparators(ancestor);
            break;
        }
    }
}

static UIColor *EHAlertActionBackgroundColor(UIView *view, BOOL highlighted) {
    BOOL dark = view.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark;
    CGFloat white = dark ? 1.0 : 0.0;
    CGFloat alpha = highlighted ? (dark ? 0.24 : 0.18) : (dark ? 0.14 : 0.10);
    return [UIColor colorWithWhite:white alpha:alpha];
}

static void EHAlertSuppressNativeActionHighlight(UIView *root) {
    root.backgroundColor = UIColor.clearColor;
    root.layer.backgroundColor = nil;
    UIView *customBackground = objc_getAssociatedObject(root, kEHAlertActionBackgroundKey);
    for (UIView *subview in root.subviews) {
        if (subview == customBackground) continue;
        NSString *className = NSStringFromClass(subview.class);
        if ([className localizedCaseInsensitiveContainsString:@"highlight"] ||
            [className localizedCaseInsensitiveContainsString:@"selection"] ||
            [className localizedCaseInsensitiveContainsString:@"pressed"]) {
            subview.hidden = YES;
            subview.alpha = 0.0;
            continue;
        }
        EHAlertSuppressNativeActionHighlight(subview);
    }
}

static void EHAlertStyleActionRepresentation(UIView *representation) {
    if (!EHAlertsEnabled() || !representation.window || !EHAlertViewUsesAlertStyle(representation)) return;
    UIView *background = objc_getAssociatedObject(representation, kEHAlertActionBackgroundKey);
    if (!background) {
        background = [[UIView alloc] initWithFrame:CGRectZero];
        background.userInteractionEnabled = NO;
        EHContinuousCorners(background.layer);
        [representation insertSubview:background atIndex:0];
        objc_setAssociatedObject(representation, kEHAlertActionBackgroundKey, background, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    BOOL horizontalPair = EHAlertActionUsesHorizontalSlot(representation);
    CGFloat leftInset = 16.0;
    CGFloat rightInset = 16.0;
    if (horizontalPair) {
        UIView *container = representation.superview;
        CGFloat slotMinX = CGRectGetMinX(representation.frame);
        CGFloat slotMaxX = CGRectGetMaxX(representation.frame);
        CGFloat containerWidth = CGRectGetWidth(container.bounds);
        leftInset = slotMinX <= 1.0 ? 16.0 : 0.0;
        rightInset = slotMaxX >= containerWidth - 1.0 ? 16.0 : 0.0;
    }
    background.frame = CGRectMake(leftInset, 0.0,
        MAX(0.0, CGRectGetWidth(representation.bounds) - leftInset - rightInset), kEHAlertActionHeight);
    background.layer.cornerRadius = CGRectGetHeight(background.bounds) * 0.5;
    background.layer.masksToBounds = YES;
    BOOL highlighted = [objc_getAssociatedObject(representation, kEHAlertActionHighlightedKey) boolValue];
    background.alpha = 1.0;
    background.backgroundColor = EHAlertActionBackgroundColor(representation, highlighted);
    representation.tintAdjustmentMode = UIViewTintAdjustmentModeNormal;
    EHAlertSuppressNativeActionHighlight(representation);
    EHAlertStyleActionLabels(representation, representation);
}

static void EHAlertAnimateActionOpacity(UIView *representation, CGFloat opacity, NSTimeInterval duration) {
    UIView *background = objc_getAssociatedObject(representation, kEHAlertActionBackgroundKey);
    if (!background) return;
    BOOL highlighted = opacity < 1.0;
    objc_setAssociatedObject(representation, kEHAlertActionHighlightedKey, @(highlighted), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    UIColor *color = EHAlertActionBackgroundColor(representation, highlighted);
    if (duration <= 0.0) {
        [background.layer removeAllAnimations];
        background.alpha = 1.0;
        background.backgroundColor = color;
        return;
    }
    [UIView animateWithDuration:duration delay:0.0
                        options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction |
                                UIViewAnimationOptionCurveEaseOut
                     animations:^{ background.alpha = 1.0; background.backgroundColor = color; }
                     completion:nil];
}

#pragma mark alerts: header (title + message)

static void EHAlertFindNearestActionBelowY(UIView *root, UIWindow *window, CGFloat lowerBound, CGFloat *nearestTop) {
    for (UIView *subview in root.subviews) {
        if ([NSStringFromClass(subview.class) isEqualToString:@"_UIInterfaceActionCustomViewRepresentationView"] &&
            !subview.hidden && subview.alpha > 0.0) {
            UIView *pill = objc_getAssociatedObject(subview, kEHAlertActionBackgroundKey);
            UIView *geometryView = pill ?: subview;
            CGFloat top = CGRectGetMinY([geometryView convertRect:geometryView.bounds toView:window]);
            if (top >= lowerBound && top < *nearestTop) *nearestTop = top;
        }
        EHAlertFindNearestActionBelowY(subview, window, lowerBound, nearestTop);
    }
}

static void EHAlertStyleHeaderLabels(UIView *headerScrollView);

static void EHAlertScheduleHeaderStyle(UIView *headerScrollView) {
    if (!EHAlertsEnabled()) return;
    if (!headerScrollView.window || [objc_getAssociatedObject(headerScrollView, kEHAlertHeaderPendingKey) boolValue]) return;
    objc_setAssociatedObject(headerScrollView, kEHAlertHeaderPendingKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.01 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        objc_setAssociatedObject(headerScrollView, kEHAlertHeaderPendingKey, nil, OBJC_ASSOCIATION_ASSIGN);
        if (headerScrollView.window) EHAlertGuard(^{ EHAlertStyleHeaderLabels(headerScrollView); });
    });
}

static void EHAlertCollectLabels(UIView *root, NSUInteger depth, NSMutableArray<UILabel *> *out) {
    if (depth > 3) return;
    for (UIView *sub in root.subviews) {
        if ([sub isKindOfClass:UILabel.class]) [out addObject:(UILabel *)sub];
        else EHAlertCollectLabels(sub, depth + 1, out);
    }
}

static void EHAlertStyleHeaderLabels(UIView *headerScrollView) {
    if (!EHAlertsEnabled() || !EHAlertViewUsesAlertStyle(headerScrollView)) return;
    NSMutableArray<UILabel *> *labels = [NSMutableArray array];
    EHAlertCollectLabels(headerScrollView, 0, labels);
    for (UILabel *label in labels) {
        label.transform = CGAffineTransformIdentity;
        label.textAlignment = NSTextAlignmentLeft;
    }
    [labels sortUsingComparator:^NSComparisonResult(UILabel *a, UILabel *b) {
        CGFloat ay = [a.superview convertPoint:a.frame.origin toView:headerScrollView].y;
        CGFloat by = [b.superview convertPoint:b.frame.origin toView:headerScrollView].y;
        return ay < by ? NSOrderedAscending : (ay > by ? NSOrderedDescending : NSOrderedSame);
    }];
    if (labels.count < 2) return;

    UILabel *title = labels.firstObject;
    UILabel *description = labels[1];
    UIFont *baseDescriptionFont = objc_getAssociatedObject(description, kEHAlertDescriptionBaseFontKey);
    if (!baseDescriptionFont) {
        baseDescriptionFont = description.font;
        objc_setAssociatedObject(description, kEHAlertDescriptionBaseFontKey, baseDescriptionFont, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    description.font = [baseDescriptionFont fontWithSize:baseDescriptionFont.pointSize + 2.0];
    if (CGRectIsEmpty(title.bounds) || CGRectIsEmpty(description.bounds)) {
        EHAlertScheduleHeaderStyle(headerScrollView);
        return;
    }
    UIWindow *window = headerScrollView.window;
    if (!window) return;

    // centre the message between the title and the first action button
    CGFloat titleBottom = CGRectGetMaxY([title convertRect:title.bounds toView:window]);
    CGFloat actionTop = CGFLOAT_MAX;
    EHAlertFindNearestActionBelowY(window, window, titleBottom, &actionTop);
    CGFloat shiftY = 0.0;
    if (actionTop < CGFLOAT_MAX) {
        CGRect titleInParent = [title convertRect:title.bounds toView:description.superview];
        CGPoint actionInParent = [description.superview convertPoint:CGPointMake(0.0, actionTop) fromView:window];
        CGFloat minimumTop = CGRectGetMaxY(titleInParent) + 4.0;
        CGFloat maximumBottom = actionInParent.y - 8.0;
        CGFloat height = CGRectGetHeight(description.bounds);
        CGFloat targetCenter = minimumTop + (maximumBottom - minimumTop) * 0.5;
        targetCenter = MAX(minimumTop + height * 0.5, MIN(targetCenter, maximumBottom - height * 0.5));
        shiftY = targetCenter - CGRectGetMidY(description.frame);
    }
    description.transform = CGAffineTransformMakeTranslation(0.0, shiftY);
}

#pragma mark alerts: hooks

%group EHAlertCore
%hook UIAlertController
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    EHAlertGuard(^{ EHAlertInstallGlass((UIAlertController *)self); });
}
- (void)viewDidLayoutSubviews {
    %orig;
    EHAlertGuard(^{ EHAlertInstallGlass((UIAlertController *)self); });
}
- (void)viewDidDisappear:(BOOL)animated {
    %orig;
    EHAlertGuard(^{ EHAlertRemoveGlass((UIAlertController *)self); });
}
%end
%end

%group EHAlertHeader
%hook _UIInterfaceActionGroupHeaderScrollView
- (void)didMoveToWindow {
    %orig;
    EHAlertGuard(^{ EHAlertStyleHeaderLabels((UIView *)self); });
}
- (void)layoutSubviews {
    %orig;
    EHAlertGuard(^{ EHAlertStyleHeaderLabels((UIView *)self); });
}
%end
%end

%group EHAlertAction
%hook _UIInterfaceActionCustomViewRepresentationView
- (CGSize)intrinsicContentSize {
    CGSize size = %orig;
    if (EHAlertsEnabled() && EHAlertViewUsesAlertStyle((UIView *)self)) size.height = kEHAlertActionHeight;
    return size;
}
- (CGSize)sizeThatFits:(CGSize)size {
    CGSize fitted = %orig;
    if (EHAlertsEnabled() && EHAlertViewUsesAlertStyle((UIView *)self)) fitted.height = kEHAlertActionHeight;
    return fitted;
}
%new
- (void)eh_alertActionPressChanged:(UILongPressGestureRecognizer *)gesture {
    if (!EHAlertsEnabled() || !EHAlertViewUsesAlertStyle((UIView *)self)) return;
    UIView *view = (UIView *)self;
    CGPoint point = [gesture locationInView:view];
    BOOL active = (gesture.state == UIGestureRecognizerStateBegan || gesture.state == UIGestureRecognizerStateChanged) &&
                  CGRectContainsPoint(view.bounds, point);
    EHAlertGuard(^{
        EHAlertSuppressNativeActionHighlight(view);
        EHAlertAnimateActionOpacity(view, active ? 0.25 : 1.0, active ? 0.0 : 0.10);
    });
}
%new
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gesture shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    return YES;
}
- (void)didMoveToWindow {
    %orig;
    UIView *view = (UIView *)self;
    if (!EHAlertsEnabled() || !EHAlertViewUsesAlertStyle(view)) return;
    EHAlertGuard(^{
        if (view.window) {
            EHAlertInvalidateActionHierarchy(view);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (view.window) EHAlertGuard(^{ EHAlertInvalidateActionHierarchy(view); });
            });
        }
        if (!objc_getAssociatedObject(view, kEHAlertActionPressKey)) {
            UILongPressGestureRecognizer *press = [[UILongPressGestureRecognizer alloc]
                initWithTarget:self action:@selector(eh_alertActionPressChanged:)];
            press.minimumPressDuration = 0.0;
            press.cancelsTouchesInView = NO;
            press.delaysTouchesBegan = NO;
            press.delaysTouchesEnded = NO;
            press.delegate = (id<UIGestureRecognizerDelegate>)self;
            [view addGestureRecognizer:press];
            objc_setAssociatedObject(view, kEHAlertActionPressKey, press, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        EHAlertStyleActionRepresentation(view);
    });
}
- (void)layoutSubviews {
    %orig;
    EHAlertGuard(^{ EHAlertStyleActionRepresentation((UIView *)self); });
}
%end
%end

%group EHAlertActionView
%hook _UIAlertControllerActionView
- (void)layoutSubviews {
    %orig;
    if (EHAlertsEnabled() && EHAlertViewUsesAlertStyle((UIView *)self))
        EHAlertGuard(^{ EHAlertSuppressNativeActionHighlight((UIView *)self); });
}
%end
%end

%group EHAlertSeparator
%hook _UIInterfaceActionVibrantSeparatorView
- (void)didMoveToWindow {
    %orig;
    if (EHAlertsEnabled() && EHAlertViewUsesAlertStyle((UIView *)self) && EHAlertViewIsInsideControllerChrome((UIView *)self)) {
        ((UIView *)self).hidden = YES;
        ((UIView *)self).alpha = 0.0;
    }
}
- (void)layoutSubviews {
    %orig;
    if (EHAlertsEnabled() && EHAlertViewUsesAlertStyle((UIView *)self) && EHAlertViewIsInsideControllerChrome((UIView *)self)) {
        ((UIView *)self).hidden = YES;
        ((UIView *)self).alpha = 0.0;
    }
}
- (void)setHidden:(BOOL)hidden {
    if (EHAlertsEnabled() && EHAlertViewUsesAlertStyle((UIView *)self) && EHAlertViewIsInsideControllerChrome((UIView *)self)) hidden = YES;
    %orig(hidden);
}
- (void)setAlpha:(CGFloat)alpha {
    if (EHAlertsEnabled() && EHAlertViewUsesAlertStyle((UIView *)self) && EHAlertViewIsInsideControllerChrome((UIView *)self)) alpha = 0.0;
    %orig(alpha);
}
%end
%end

#pragma mark - context menus: copy / paste callout bar (UICalloutBar)
// iOS 12 has no UIContextMenu (that is iOS 13+, which is what ContextMenu.x hooks). Its closest iOS 12 equivalents
// are the callout bar (Copy / Paste / Select All, above selected text) and long-press action sheets (above).
// The bar keeps its dark buttons, so its glass is a dark tint.

static NSHashTable<UIView *> *sEHCalloutBars;

static UIView *EHCalloutBackground(UIView *bar) {
    UIView *named = LGFindView(bar, @[@"backgroundView", @"background", @"calloutBackground", @"effectView", @"backdropView"]);
    if (named && named != bar) return named;
    UIView *best = nil;
    CGFloat bestArea = 0.0;
    for (UIView *sub in bar.subviews) {
        NSString *name = NSStringFromClass(sub.class);
        BOOL looksLikeBackground = [sub isKindOfClass:UIVisualEffectView.class] || [name containsString:@"Background"] ||
            [name containsString:@"Backdrop"] || [name containsString:@"Blur"] || [name containsString:@"Material"];
        CGFloat area = CGRectGetWidth(sub.bounds) * CGRectGetHeight(sub.bounds);
        if (looksLikeBackground && area > bestArea) { best = sub; bestArea = area; }
    }
    return best;
}

static void EHSyncCalloutBar(UIView *bar) {
    if (!sEHCalloutBars) sEHCalloutBars = [NSHashTable weakObjectsHashTable];
    [sEHCalloutBars addObject:bar];
    if (!LGActive()) return;
    UIView *background = EHCalloutBackground(bar);
    if (!bar.window || !LGHostEnabled(@"CalloutBar")) { EHRemove(background); return; }
    EHDumpAlertOnce(bar, @"UICalloutBar");
    if (!background) {
        static BOOL logged;
        if (!logged) { logged = YES; LGLog(@"callout bar: no background view found (see the dump above)"); }
        return;
    }
    CGFloat height = CGRectGetHeight(background.bounds);
    if (height < 10.0 || CGRectGetWidth(background.bounds) < 20.0) return;
    CGFloat radius = background.layer.cornerRadius > 0.5 ? background.layer.cornerRadius : MIN(height * 0.5, 22.0);
    EHInstall(background, @"CalloutBar", radius);
}

%group EHCalloutBar
%hook UICalloutBar
- (void)didMoveToWindow { %orig; EHRun((UIView *)self, EHSyncCalloutBar); }
- (void)layoutSubviews  { %orig; EHRun((UIView *)self, EHSyncCalloutBar); }
%end
%end

#pragma mark - navigation bar buttons (LiquidLensView on _UIButtonBarButton)
// LiquidLensView (LiquidGlassKit): a soft capsule behind a button that turns into the Metal glass lens while
// it is pressed. On iOS 12 nav bar / toolbar items, including the back button, are _UIButtonBarButton views.
// Needs the Metal glass: without it nothing is added and the buttons stay stock.

static void *kEHLensKey = &kEHLensKey;
static NSHashTable<UIView *> *sEHNavButtons;

static void EHRemoveLens(UIView *button) {
    UIView *lens = objc_getAssociatedObject(button, kEHLensKey);
    if (!lens) return;
    [lens removeFromSuperview];
    objc_setAssociatedObject(button, kEHLensKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void EHSyncNavButton(UIView *button) {
    if (!sEHNavButtons) sEHNavButtons = [NSHashTable weakObjectsHashTable];
    [sEHNavButtons addObject:button];
    if (!LGActive()) return;
    CGFloat width = CGRectGetWidth(button.bounds), height = CGRectGetHeight(button.bounds);
    if (!button.window || !LGHostEnabled(@"NavButtons") || width < 24.0 || height < 24.0) { EHRemoveLens(button); return; }

    UIView *lens = objc_getAssociatedObject(button, kEHLensKey);
    if (!lens) {
        if (!LGMetalPrepare()) return;                       // the lens needs the Metal glass
        Class lensClass = NSClassFromString(@"LGKLens");
        if (!lensClass) return;
        lens = [[lensClass alloc] init];
        if (![lens isKindOfClass:UIView.class]) return;
        lens.userInteractionEnabled = NO;                    // never steal the button's touches
        SEL setColor = NSSelectorFromString(@"setRestingBackgroundColor:");
        if ([lens respondsToSelector:setColor])
            ((void (*)(id, SEL, UIColor *))objc_msgSend)(lens, setColor, [UIColor colorWithWhite:0.5 alpha:0.22]);
        objc_setAssociatedObject(button, kEHLensKey, lens, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        LGDumpOnce(button, @"nav button");
    }
    if (lens.superview != button) [button insertSubview:lens atIndex:0];
    CGFloat pillHeight = MIN(height, 32.0);
    CGRect frame = CGRectMake(-4.0, (height - pillHeight) * 0.5, width + 8.0, pillHeight);
    if (!CGRectEqualToRect(lens.frame, frame)) lens.frame = frame;
}

static void EHSetNavLift(UIView *button, BOOL lifted) {
    UIView *lens = objc_getAssociatedObject(button, kEHLensKey);
    SEL lift = NSSelectorFromString(@"setLifted:animated:alongsideAnimations:completion:");
    if (!lens || ![lens respondsToSelector:lift]) return;
    @try {
        ((void (*)(id, SEL, BOOL, BOOL, id, id))objc_msgSend)(lens, lift, lifted, YES, nil, nil);
    } @catch (NSException *exception) {
        LGLog(@"extra: lens exception %@", exception.reason);
    }
}

%group EHNavButtons
%hook _UIButtonBarButton
- (void)didMoveToWindow { %orig; EHRun((UIView *)self, EHSyncNavButton); }
- (void)layoutSubviews  { %orig; EHRun((UIView *)self, EHSyncNavButton); }
- (void)setHighlighted:(BOOL)highlighted {
    %orig;
    EHRun((UIView *)self, EHSyncNavButton);
    EHSetNavLift((UIView *)self, highlighted);
}
%end
%end


#pragma mark - iOS 12 Cover Sheet / Notification Center (Metal glass)

static const void *kEHCoverSheetOriginalBackgroundKey = &kEHCoverSheetOriginalBackgroundKey;
static NSHashTable<UIView *> *sEHCoverSheetRoots;
static BOOL sInitCoverSheet;

static NSString * const kEHCoverSheetMetalResources =
    @"/Library/Application Support/LiquidAss/Metal";

static UIView *EHCoverSheetMetalInstall(UIView *root) {
    if (!root || !LGActive() || !LGHostEnabled(@"CoverSheet")) return nil;

    Class host = NSClassFromString(@"LGMetalGlassHost");
    SEL install = NSSelectorFromString(@"installInView:resourceDirectory:");
    if (!host || ![host respondsToSelector:install]) return nil;

    UIView *(*invoke)(id, SEL, UIView *, NSString *) =
        (UIView *(*)(id, SEL, UIView *, NSString *))objc_msgSend;
    @try {
        return invoke(host, install, root, kEHCoverSheetMetalResources);
    } @catch (NSException *exception) {
        LGLog(@"extra CoverSheet Metal install exception: %@", exception.reason);
        return nil;
    }
}

static UIView *EHCoverSheetFindBackground(UIView *root, NSUInteger depth) {
    if (!root || depth > 5) return nil;

    NSString *name = NSStringFromClass(root.class);
    BOOL notificationView =
        [name rangeOfString:@"NotificationCenter" options:NSCaseInsensitiveSearch].location != NSNotFound;
    BOOL backgroundName =
        [name rangeOfString:@"Background" options:NSCaseInsensitiveSearch].location != NSNotFound ||
        [name rangeOfString:@"Backdrop" options:NSCaseInsensitiveSearch].location != NSNotFound ||
        [name rangeOfString:@"Panel" options:NSCaseInsensitiveSearch].location != NSNotFound;

    if (notificationView && backgroundName &&
        CGRectGetWidth(root.bounds) > 100.0 &&
        CGRectGetHeight(root.bounds) > 60.0) {
        return root;
    }

    for (UIView *child in root.subviews) {
        UIView *found = EHCoverSheetFindBackground(child, depth + 1);
        if (found) return found;
    }
    return nil;
}

static void EHCoverSheetRemove(UIView *root) {
    if (!root) return;

    Class host = NSClassFromString(@"LGMetalGlassHost");
    SEL remove = NSSelectorFromString(@"removeFromView:");
    if (host && [host respondsToSelector:remove]) {
        @try {
            ((void (*)(id, SEL, UIView *))objc_msgSend)(host, remove, root);
        } @catch (NSException *exception) {
            LGLog(@"extra CoverSheet Metal remove exception: %@", exception.reason);
        }
    }

    EHRemove(root);
    id original = objc_getAssociatedObject(root, kEHCoverSheetOriginalBackgroundKey);
    if (original) root.backgroundColor = (original == NSNull.null) ? nil : original;
    objc_setAssociatedObject(root, kEHCoverSheetOriginalBackgroundKey, nil,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [sEHCoverSheetRoots removeObject:root];
}

static void EHCoverSheetSync(UIView *controllerRoot) {
    if (!controllerRoot) return;
    if (!sEHCoverSheetRoots) sEHCoverSheetRoots = [NSHashTable weakObjectsHashTable];

    UIView *target = EHCoverSheetFindBackground(controllerRoot, 0);
    if (!target) target = controllerRoot;
    [sEHCoverSheetRoots addObject:target];

    if (!LGActive() || !LGHostEnabled(@"CoverSheet") || !target.window) {
        EHCoverSheetRemove(target);
        return;
    }

    if (!objc_getAssociatedObject(target, kEHCoverSheetOriginalBackgroundKey)) {
        objc_setAssociatedObject(target, kEHCoverSheetOriginalBackgroundKey,
                                 target.backgroundColor ?: (id)NSNull.null,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    // Keep the stock fill from covering the renderer. The original color is restored
    // when the host is disabled or the view leaves the window.
    target.backgroundColor = UIColor.clearColor;

    UIView *metal = EHCoverSheetMetalInstall(target);
    if (!metal) {
        // Safe fallback to the existing ExtraHosts glass path if the Swift bridge or
        // runtime Metal resources are unavailable.
        EHInstall(target, @"CoverSheet", target.layer.cornerRadius);
    }
}

%group EHCoverSheet
%hook SBNotificationCenterViewController
- (void)viewDidLoad {
    %orig;
    EHCoverSheetSync(self.view);
}
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    EHCoverSheetSync(self.view);
}
- (void)viewDidLayoutSubviews {
    %orig;
    EHCoverSheetSync(self.view);
}
%end
%end

static void EHInitCoverSheet(void) {
    if (!sEHIsSpringBoard || !LGHostEnabled(@"CoverSheet") || sInitCoverSheet) return;
    if (NSClassFromString(@"SBNotificationCenterViewController")) {
        sInitCoverSheet = YES;
        %init(EHCoverSheet);
        LGLog(@"extra CoverSheet initialized (iOS 12 SBNotificationCenterViewController)");
    } else {
        LGLog(@"extra CoverSheet: SBNotificationCenterViewController not found on this iOS build");
    }
}

#pragma mark - init (idempotent, retried when frameworks load late)

static BOOL sInitRootA, sInitRootB, sInitBtnA, sInitBtnB, sInitBtnC, sInitBtnD, sImageHook, sInitKB, sInitAlerts;

// hook only the alert classes that exist on this iOS version
static void EHInitAlerts(void) {
    if (!NSClassFromString(@"UIAlertController")) return;
    %init(EHAlertCore);
    if (NSClassFromString(@"_UIInterfaceActionGroupHeaderScrollView"))          { %init(EHAlertHeader); }
    if (NSClassFromString(@"_UIInterfaceActionCustomViewRepresentationView"))   { %init(EHAlertAction); }
    if (NSClassFromString(@"_UIAlertControllerActionView"))                     { %init(EHAlertActionView); }
    if (NSClassFromString(@"_UIInterfaceActionVibrantSeparatorView"))           { %init(EHAlertSeparator); }
    sInitAlerts = YES;
    LGLog(@"extra alerts init: header=%d action=%d actionView=%d separator=%d",
          NSClassFromString(@"_UIInterfaceActionGroupHeaderScrollView") != Nil,
          NSClassFromString(@"_UIInterfaceActionCustomViewRepresentationView") != Nil,
          NSClassFromString(@"_UIAlertControllerActionView") != Nil,
          NSClassFromString(@"_UIInterfaceActionVibrantSeparatorView") != Nil);
}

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
    for (UIView *view in sEHCalloutBars.allObjects) if (view.window) [view setNeedsLayout];
    for (UIView *view in sEHNavButtons.allObjects) if (view.window) [view setNeedsLayout];
    for (UIView *view in sEHCoverSheetRoots.allObjects) {
        if (view.window) EHCoverSheetSync(view);
    }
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
        if (LGHostEnabled(@"Alerts")) EHInitAlerts();
        if (LGHostEnabled(@"CalloutBar") && NSClassFromString(@"UICalloutBar")) { %init(EHCalloutBar); }
        if (LGHostEnabled(@"NavButtons") && NSClassFromString(@"_UIButtonBarButton")) { %init(EHNavButtons); }
        if (sEHIsSpringBoard && LGHostEnabled(@"CoverSheet")) EHInitCoverSheet();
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
