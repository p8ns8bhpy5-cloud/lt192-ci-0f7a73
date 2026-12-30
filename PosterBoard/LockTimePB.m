//
// LockTimePB.m —— 漾时 LockTime v199 PosterBoard 原生锁屏编辑联动模块
// 仅注入 com.apple.PosterBoard（配套 LockTimePB.plist）。
// 纯 runtime method_setImplementation / class_addMethod，不强链 CydiaSubstrate / libellekit。
//
// 职责（聚焦原生编辑器三件套）：
//  1) 原生颜色：不隐藏原生时间、不压透明，原生 UILabel.textColor 由系统直通显示，并同步给锁屏时间2；
//  2) 原生字重：从原生样式配置 fontWeight / 原生字体 wght 轴实时读取，驱动 axs66 可变字体 wght 轴；
//  3) 时间拉长：右下弯钩把手上下拖动改 HGHT(100~500)，直接作用于原生时间 UILabel（LTNativeStretch），
//     原生时间圆角框（titleReticleView）同步拉长，不画自绘大外框。
//  4) 点「完成」保存本次 HGHT/字重/颜色并立即退出；点「取消」回滚进编辑前快照并立即退出。
//

#import <UIKit/UIKit.h>
#import <CoreText/CoreText.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <sys/file.h>
#import <sys/stat.h>
#import <fcntl.h>
#import <unistd.h>
#import <dlfcn.h>
#import <math.h>
#import "LTNativeStretch.h"

static NSString * const kPBPrefsPath  = @"/var/mobile/Library/Preferences/com.xiaoyu.locktime.plist";
static NSString * const kPBLogPath    = @"/var/mobile/LockTime.log";
static NSString * const kPBCtorPath   = @"/var/mobile/LockTimePB.ctor";
static CFStringRef const kPBPrefsDarwin = CFSTR("com.xiaoyu.locktime.prefschanged");

static const void *kPBRetOrigFrameKey = &kPBRetOrigFrameKey;
static const void *kPBRetOrigLayersKey = &kPBRetOrigLayersKey;
static const void *kPBHandleAssocKey = &kPBHandleAssocKey;
static const void *kPBStateKey = &kPBStateKey;

static __weak UIViewController *gPBRootVC = nil;
static __weak UIView *gPBLabelHost = nil;
static __weak UIView *gPBHandleView = nil;
static __weak UIView *gPBLastReticle = nil;

static BOOL gPBSessionActive = NO;
static NSTimeInterval gPBSessionBeginAt = 0.0;
static NSTimeInterval gPBRootGoneAt = 0.0;
static BOOL gPBDragging = NO;
static CGFloat gPBDragStartY = 0.0;
static CGFloat gPBDragStartHGHT = 100.0;
static CGFloat gPBHght = 100.0;
static CGFloat gPBWeight = 400.0;
static UIColor *gPBColor = nil;
static NSMutableDictionary *gPBSnapshot = nil;
static NSMutableArray<UIGestureRecognizer *> *gPBDisabledGestures = nil;
static NSTimeInterval gPBLastFeatureAt = 0.0;
static BOOL gPBFeatureCached = NO;
static NSTimeInterval gPBLastHandleLogAt = 0.0;

// 前置声明
static void PBSessionBeginOrTouch(UIViewController *vc, NSString *reason);
static void PBSessionEnd(NSString *reason, BOOL commit);
static void PBRefreshAll(NSString *why);
static void PBApplyReticleStretch(CGFloat targetBottomWin, BOOL stretch);

// ===================== 基础工具 =====================
static void PBLog(NSString *msg) {
    @try {
        if (!msg) return;
        NSString *line = [NSString stringWithFormat:@"%@ %@\n", [NSDate date], msg];
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:kPBLogPath];
        if (!fh) {
            [line writeToFile:kPBLogPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
        } else {
            [fh seekToEndOfFile];
            [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
            [fh closeFile];
        }
    } @catch (__unused NSException *e) {}
}

static BOOL PBFeatureEnabledNow(void) {
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if (now - gPBLastFeatureAt < 1.0) return gPBFeatureCached;
    gPBLastFeatureAt = now;
    NSDictionary *p = [NSDictionary dictionaryWithContentsOfFile:kPBPrefsPath];
    BOOL en = YES, t2 = NO, stretch = YES;
    if ([p isKindOfClass:[NSDictionary class]]) {
        id v = p[@"Enable"]; if (v != nil) en = [v respondsToSelector:@selector(boolValue)] ? [v boolValue] : ([v integerValue] != 0);
        id v2 = p[@"Time2Enabled"]; if (v2 != nil) t2 = [v2 respondsToSelector:@selector(boolValue)] ? [v2 boolValue] : ([v2 integerValue] != 0);
        id vs = p[@"NativeEditStretch"]; if (vs != nil) stretch = [vs respondsToSelector:@selector(boolValue)] ? [vs boolValue] : ([vs integerValue] != 0);
    }
    gPBFeatureCached = en && t2 && stretch;
    return gPBFeatureCached;
}

static CGFloat PBNum(NSDictionary *d, NSString *k, CGFloat def) {
    id v = d[k];
    if (!v || v == [NSNull null]) return def;
    if ([v respondsToSelector:@selector(doubleValue)]) {
        CGFloat x = [v doubleValue];
        return isnan(x) ? def : x;
    }
    return def;
}

static UIColor *PBColorFromHex(NSString *raw, CGFloat alpha) {
    if (![raw isKindOfClass:[NSString class]] || !raw.length) return nil;
    raw = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([raw hasPrefix:@"#"]) raw = [raw substringFromIndex:1];
    unsigned long long v = 0;
    if (![[NSScanner scannerWithString:raw] scanHexLongLong:&v] || raw.length < 6) return nil;
    return [UIColor colorWithRed:((v >> 16) & 0xFF) / 255.0 green:((v >> 8) & 0xFF) / 255.0 blue:(v & 0xFF) / 255.0 alpha:alpha];
}

static NSString *PBHexFromColor(UIColor *c) {
    if (!c) return nil;
    CGFloat r = 0, g = 0, b = 0, a = 0;
    if ([c getRed:&r green:&g blue:&b alpha:&a]) {
        return [NSString stringWithFormat:@"%02lX%02lX%02lX", (long)round(r * 255), (long)round(g * 255), (long)round(b * 255)];
    }
    return nil;
}

static UIColor *PBColorFromObjectDeep(id obj, NSInteger depth) {
    if (!obj || depth > 3 || ![obj isKindOfClass:[NSObject class]]) return nil;
    @try {
        if ([obj isKindOfClass:[UIColor class]]) return (UIColor *)obj;
        SEL sels[2] = { @selector(color), NSSelectorFromString(@"uiColor") };
        for (int i = 0; i < 2; i++) {
            SEL s = sels[i];
            Method m = class_getInstanceMethod([obj class], s);
            if (!m) continue;
            id sub = ((id (*)(id, SEL))objc_msgSend)(obj, s);
            if (sub && sub != obj) {
                UIColor *c = PBColorFromObjectDeep(sub, depth + 1);
                if (c) return c;
            }
        }
    } @catch (__unused NSException *e) {}
    return nil;
}

static CGFloat PBWghtFromFont(UIFont *f) {
    if (!f) return 0.0;
    const uint32_t wghtTag = 0x77676874u;
    @try {
        NSDictionary *va = [f.fontDescriptor.fontAttributes objectForKey:@"UIFontDescriptorVariationAttribute"];
        if ([va isKindOfClass:[NSDictionary class]]) {
            for (id k in va) {
                BOOL hit = NO;
                if ([k isKindOfClass:[NSNumber class]]) {
                    if (([k unsignedIntValue] == wghtTag) || (([k unsignedLongLongValue] & 0xFFFFFFFFULL) == wghtTag)) hit = YES;
                } else if ([k isKindOfClass:[NSString class]]) {
                    if ([(NSString *)k rangeOfString:@"wght"].location != NSNotFound) hit = YES;
                }
                if (hit && [va[k] respondsToSelector:@selector(doubleValue)]) {
                    CGFloat w = [va[k] doubleValue];
                    if (w >= 1.0 && w <= 1000.0) return w;
                }
            }
        }
    } @catch (__unused NSException *e) {}
    return 0.0;
}

static id PBCallObject(id obj, SEL sel) {
    if (!obj || !sel || ![obj respondsToSelector:sel]) return nil;
    @try { return ((id (*)(id, SEL))objc_msgSend)(obj, sel); }
    @catch (__unused NSException *e) { return nil; }
}

static void PBCallVoid(id obj, SEL sel) {
    if (!obj || !sel || ![obj respondsToSelector:sel]) return;
    @try { ((void (*)(id, SEL))objc_msgSend)(obj, sel); }
    @catch (__unused NSException *e) {}
}

static id PBKVC(id obj, NSString *key) {
    if (!obj || !key) return nil;
    @try { return [obj valueForKey:key]; }
    @catch (__unused NSException *e) { return nil; }
}

static BOOL PBCallCGFloatVal(id obj, SEL sel, CGFloat *outVal) {
    if (!obj || !sel || ![obj respondsToSelector:sel]) return NO;
    @try {
        NSMethodSignature *sig = [obj methodSignatureForSelector:sel];
        if (!sig || [sig methodReturnLength] < sizeof(float)) return NO;
        NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
        inv.target = obj; inv.selector = sel;
        [inv invoke];
        CGFloat v = 0;
        [inv getReturnValue:&v];
        if (outVal) *outVal = v;
        return YES;
    } @catch (__unused NSException *e) { return NO; }
}

static BOOL PBStringHasAny(NSString *s, NSArray<NSString *> *words) {
    if (!s.length) return NO;
    for (NSString *w in words) if ([s rangeOfString:w options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
    return NO;
}

static void PBHook(Class cls, SEL sel, IMP newImp, IMP *outOrig) {
    if (!cls || !sel || !newImp) return;
    unsigned int count = 0;
    Method *ms = class_copyMethodList(cls, &count);
    Method found = NULL;
    for (unsigned int i = 0; i < count; i++) {
        if (method_getName(ms[i]) == sel) { found = ms[i]; break; }
    }
    if (found) {
        IMP cur = method_getImplementation(found);
        if (cur != newImp) {
            if (outOrig) *outOrig = cur;
            method_setImplementation(found, newImp);
        }
    } else {
        Method sup = class_getInstanceMethod(cls, sel);
        if (sup) {
            IMP origImp = method_getImplementation(sup);
            const char *types = method_getTypeEncoding(sup);
            if (class_addMethod(cls, sel, newImp, types)) {
                if (outOrig) *outOrig = origImp;
            }
        }
    }
    if (ms) free(ms);
}

static void PBMergePrefs(NSDictionary *patch, BOOL notify) {
    @try {
        NSDictionary *cur = [NSDictionary dictionaryWithContentsOfFile:kPBPrefsPath];
        NSMutableDictionary *m = [cur isKindOfClass:[NSDictionary class]] ? [cur mutableCopy] : [NSMutableDictionary dictionary];
        if (patch.count) [m addEntriesFromDictionary:patch];
        [m writeToFile:kPBPrefsPath atomically:YES];
        chmod(kPBPrefsPath.UTF8String, 0666);
        if (notify) CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), kPBPrefsDarwin, NULL, NULL, YES);
    } @catch (__unused NSException *e) { PBLog([NSString stringWithFormat:@"[PB199] PBMergePrefs ex: %@", e.reason]); }
}

// ===================== 原生时间视图 / 原生时间框查找 =====================
static void PBCollectTimeViews(UIView *v, NSMutableArray *out, NSInteger *budget, NSInteger depth) {
    if (!v || *budget <= 0 || depth > 80) return;
    (*budget)--;
    NSString *cn = NSStringFromClass([v class]) ?: @"";
    if ([cn containsString:@"ProminentTimeView"] && [v isKindOfClass:[UIView class]]) {
        if (![out containsObject:v]) [out addObject:v];
        return;
    }
    if ([v isKindOfClass:[UIWindow class]] || v.bounds.size.width > 0) {
        for (UIView *sub in v.subviews) PBCollectTimeViews(sub, out, budget, depth + 1);
    }
}

static UIView *PBFindProminentTimeViewInHost(UIView *host) {
    if (!host) return nil;
    NSMutableArray *out = [NSMutableArray array];
    NSInteger budget = 900;
    PBCollectTimeViews(host, out, &budget, 0);
    for (UIView *v in out) {
        if (v.superview && v.bounds.size.width > 1.0) return v;
    }
    return out.firstObject;
}

static NSArray<UIWindow *> *PBAllWindows(void) {
    NSMutableArray<UIWindow *> *out = [NSMutableArray array];
    if (@available(iOS 13.0, *)) {
        for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {
            if ([sc isKindOfClass:[UIWindowScene class]]) {
                for (UIWindow *w in ((UIWindowScene *)sc).windows) [out addObject:w];
            }
        }
    }
    if (out.count == 0) {
        #pragma clang diagnostic push
        #pragma clang diagnostic ignored "-Wdeprecated-declarations"
        [out addObjectsFromArray:[UIApplication sharedApplication].windows];
        #pragma clang diagnostic pop
    }
    return out;
}

static void PBFindHostInWindows(UIView **outHost, UIViewController **outVC) {
    for (UIWindow *win in PBAllWindows()) {
        if (!win) continue;
        UIView *tv = PBFindProminentTimeViewInHost(win);
        if (!tv) continue;
        for (id r = (id)tv; r; r = [r nextResponder]) {
            if ([r isKindOfClass:[UIViewController class]] && PBStringHasAny(NSStringFromClass([r class]), @[@"PREditorRootViewController"])) {
                if (outHost) *outHost = tv;
                if (outVC) *outVC = (UIViewController *)r;
                return;
            }
        }
    }
}

static UIView *PBFindTitleReticle(UIViewController *rootVC, UIView *host) {
    if (!rootVC) return nil;
    id r = PBKVC(rootVC, @"titleReticleView");
    if ([r isKindOfClass:[UIView class]] && [r superview]) {
        gPBLastReticle = (UIView *)r;
        return (UIView *)r;
    }
    if (gPBLastReticle && gPBLastReticle.superview) return gPBLastReticle;
    UIView *rootV = rootVC.view;
    if (!rootV) return nil;
    CGFloat timeCY = host && host.window ? CGRectGetMidY([host convertRect:host.bounds toView:nil]) : 0.0;
    __block UIView *best = nil;
    __block CGFloat bestD = 1e9;
    NSMutableArray *stack = [NSMutableArray arrayWithObject:rootV];
    NSInteger budget = 1200;
    while (stack.count && budget-- > 0) {
        UIView *v = stack.lastObject; [stack removeLastObject];
        NSString *cn = NSStringFromClass([v class]) ?: @"";
        if ([cn rangeOfString:@"Reticle" options:NSCaseInsensitiveSearch].location != NSNotFound &&
            [cn rangeOfString:@"Complication" options:NSCaseInsensitiveSearch].location == NSNotFound &&
            !v.hidden && v.bounds.size.width > 40.0 && v.bounds.size.height > 20.0) {
            CGRect wr = [v convertRect:v.bounds toView:nil];
            CGFloat d = timeCY > 0 ? fabs(CGRectGetMidY(wr) - timeCY) : CGRectGetMinY(wr);
            if (d < bestD) { bestD = d; best = v; }
        }
        for (UIView *sub in v.subviews) [stack addObject:sub];
    }
    if (best) gPBLastReticle = best;
    return best;
}

// ===================== 原生时间圆角框拉长 / 还原（记录原始 frame 与 shapeLayer path） =====================
static void PBStoreReticleOriginal(UIView *ret) {
    if (!ret) return;
    if (!objc_getAssociatedObject(ret, kPBRetOrigFrameKey)) {
        objc_setAssociatedObject(ret, kPBRetOrigFrameKey, [NSValue valueWithCGRect:ret.frame], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    NSMutableArray *layersMeta = objc_getAssociatedObject(ret, kPBRetOrigLayersKey);
    if (!layersMeta) {
        layersMeta = [NSMutableArray array];
        for (CALayer *sub in ret.layer.sublayers) {
            if (!sub) continue;
            NSMutableDictionary *m = [NSMutableDictionary dictionary];
            m[@"frame"] = [NSValue valueWithCGRect:sub.frame];
            if ([sub isKindOfClass:[CAShapeLayer class]]) {
                CAShapeLayer *sh = (CAShapeLayer *)sub;
                if (sh.path) m[@"path"] = (__bridge id)CGPathCreateCopy(sh.path);
                if (sh.strokeColor) m[@"stroke"] = (__bridge id)CGColorCreateCopy(sh.strokeColor);
            }
            [layersMeta addObject:m];
        }
        objc_setAssociatedObject(ret, kPBRetOrigLayersKey, layersMeta, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static void PBRestoreReticle(UIView *ret) {
    if (!ret) return;
    NSValue *origVal = objc_getAssociatedObject(ret, kPBRetOrigFrameKey);
    NSArray *metas = objc_getAssociatedObject(ret, kPBRetOrigLayersKey);
    if (!origVal && !metas) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (origVal) ret.frame = origVal.CGRectValue;
    NSUInteger idx = 0;
    for (CALayer *sub in ret.layer.sublayers) {
        NSDictionary *m = idx < metas.count ? metas[idx] : nil;
        idx++;
        if (!m) continue;
        NSValue *fv = m[@"frame"];
        if (fv) sub.frame = fv.CGRectValue;
        if ([sub isKindOfClass:[CAShapeLayer class]]) {
            id p = m[@"path"];
            if (p) ((CAShapeLayer *)sub).path = (__bridge CGPathRef)p;
        }
    }
    [ret setNeedsLayout];
    [ret layoutIfNeeded];
    [CATransaction commit];
    objc_setAssociatedObject(ret, kPBRetOrigFrameKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(ret, kPBRetOrigLayersKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void PBApplyReticleStretch(CGFloat targetBottomWin, BOOL stretch) {
    UIView *ret = PBFindTitleReticle(gPBRootVC, gPBLabelHost);
    if (!ret || !ret.superview) {
        if (ret && !stretch) PBRestoreReticle(ret);
        return;
    }
    if (!stretch) { PBRestoreReticle(ret); return; }
    PBStoreReticleOriginal(ret);
    NSValue *origVal = objc_getAssociatedObject(ret, kPBRetOrigFrameKey);
    CGRect origF = origVal ? origVal.CGRectValue : ret.frame;
    if (origF.size.height < 10.0 || targetBottomWin <= 0) return;

    CGPoint botLocal = [ret.superview convertPoint:CGPointMake(CGRectGetMidX([ret convertRect:ret.bounds toView:nil]), targetBottomWin) fromView:nil];
    CGFloat newH = botLocal.y - origF.origin.y;
    if (newH < origF.size.height) newH = origF.size.height;

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    ret.frame = CGRectMake(origF.origin.x, origF.origin.y, origF.size.width, newH);
    [ret setNeedsLayout];
    [ret layoutIfNeeded];

    NSArray *metas = objc_getAssociatedObject(ret, kPBRetOrigLayersKey);
    NSUInteger idx = 0;
    for (CALayer *sub in ret.layer.sublayers) {
        NSDictionary *m = idx < metas.count ? metas[idx] : nil;
        idx++;
        if (!m) continue;
        NSValue *fv = m[@"frame"];
        if (!fv) continue;
        CGRect of = fv.CGRectValue;
        if ([sub isKindOfClass:[CAShapeLayer class]] && ((CAShapeLayer *)sub).path && of.size.height >= 4.0) {
            CAShapeLayer *sh = (CAShapeLayer *)sub;
            CGFloat insetX = MAX(0.0, MIN(40.0, of.origin.x));
            CGFloat dyOff = of.origin.y - origF.origin.y;
            CGFloat insetY = (fabs(dyOff) < 20.0) ? MAX(0.0, MIN(16.0, dyOff)) : MAX(0.0, MIN(16.0, of.origin.y));
            CGFloat nh = MAX(8.0, ret.bounds.size.height - 2.0 * insetY);
            CGFloat nw = MAX(10.0, ret.bounds.size.width - 2.0 * insetX);
            sh.frame = CGRectMake(insetX, insetY, nw, nh);
            CGFloat rad = MIN(28.0, MIN(nw, nh) * 0.28);
            sh.path = [UIBezierPath bezierPathWithRoundedRect:sh.bounds cornerRadius:rad].CGPath;
        } else if (![sub isKindOfClass:[CAShapeLayer class]]) {
            // 背景模糊/容器子层同步拉高原生框 bounds（不改动其位置内缩）
            CGFloat dyOff = of.origin.y - origF.origin.y;
            CGFloat baseY = (fabs(dyOff) < 20.0) ? MAX(0.0, dyOff) : of.origin.y;
            CGFloat nh = MAX(8.0, ret.bounds.size.height - 2.0 * baseY);
            if (of.size.height >= ret.bounds.size.height * 0.5 || fabs(baseY) < 2.0) {
                sub.frame = CGRectMake(of.origin.x, baseY, of.size.width, nh);
            }
        }
    }
    [CATransaction commit];
}

// ===================== 弯钩把手（原生框右下角，无自绘外框） =====================
@interface PBHandleButton : UIButton
@end
@implementation PBHandleButton
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    return CGRectContainsPoint(CGRectInset(self.bounds, -18.0, -18.0), point); // 32 视觉 + 36 触控热区
}
@end

@interface PBHandleController : NSObject <UIGestureRecognizerDelegate>
+ (instancetype)shared;
- (void)handlePan:(UIPanGestureRecognizer *)pan;
- (void)ensureHandleInRootView:(UIView *)rootView;
- (void)hideHandle;
- (void)restoreEditorGestures;
@end
static PBHandleController *gPBHandleCtrl = nil;

@implementation PBHandleController
+ (instancetype)shared {
    if (!gPBHandleCtrl) gPBHandleCtrl = [[PBHandleController alloc] init];
    return gPBHandleCtrl;
}

- (void)ensureHandleInRootView:(UIView *)rootView {
    if (!rootView) return;
    PBHandleButton *btn = objc_getAssociatedObject(rootView, kPBHandleAssocKey);
    if (!btn) {
        btn = [PBHandleButton buttonWithType:UIButtonTypeCustom];
        btn.frame = CGRectMake(0, 0, 32.0, 32.0);
        btn.backgroundColor = UIColor.clearColor;
        btn.opaque = NO;
        btn.userInteractionEnabled = YES;
        btn.accessibilityLabel = @"LockTime 时间拉长把手";
        btn.layer.shadowColor = UIColor.blackColor.CGColor;
        btn.layer.shadowOpacity = 0.28;
        btn.layer.shadowRadius = 3.0;
        btn.layer.shadowOffset = CGSizeMake(0, 1);
        [btn addTarget:self action:@selector(onHandleTouch:) forControlEvents:UIControlEventTouchUpInside];
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
        pan.cancelsTouchesInView = YES;
        pan.minimumNumberOfTouches = 1;
        pan.maximumNumberOfTouches = 1;
        pan.delegate = self;
        [btn addGestureRecognizer:pan];
        objc_setAssociatedObject(rootView, kPBHandleAssocKey, btn, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [self drawCurveOn:btn];
    }
    if (btn.superview != rootView) {
        [btn removeFromSuperview];
        [rootView addSubview:btn];
    }
    gPBHandleView = btn;
}

- (void)onHandleTouch:(UIButton *)sender { (void)sender; }

- (void)drawCurveOn:(UIButton *)btn {
    [btn setNeedsLayout];
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(32, 32), NO, 0);
    UIBezierPath *p = [UIBezierPath bezierPath];
    [p moveToPoint:CGPointMake(7.0, 25.0)];
    [p addCurveToPoint:CGPointMake(25.0, 7.0) controlPoint1:CGPointMake(19.0, 25.0) controlPoint2:CGPointMake(25.0, 19.0)];
    [[UIColor colorWithWhite:1.0 alpha:0.92] setStroke];
    p.lineWidth = 6.5; p.lineCapStyle = kCGLineCapRound;
    [p stroke];
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    [btn setImage:img forState:UIControlStateNormal];
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    return gPBSessionActive && PBFeatureEnabledNow();
}

- (void)disableEditorGesturesForRoot:(UIViewController *)vc {
    id editor = PBKVC(vc, @"editor");
    NSArray *gs = PBKVC(editor, @"prioritizedGestures");
    if ([gs isKindOfClass:[NSArray class]]) {
        if (!gPBDisabledGestures) gPBDisabledGestures = [NSMutableArray array];
        for (id g in (NSArray *)gs) {
            if ([g isKindOfClass:[UIGestureRecognizer class]]) {
                UIGestureRecognizer *gr = (UIGestureRecognizer *)g;
                if (gr.enabled) {
                    gr.enabled = NO;
                    if (![gPBDisabledGestures containsObject:gr]) [gPBDisabledGestures addObject:gr];
                }
            }
        }
    }
}

- (void)restoreEditorGestures {
    for (UIGestureRecognizer *gr in gPBDisabledGestures) gr.enabled = YES;
    [gPBDisabledGestures removeAllObjects];
}

- (void)handlePan:(UIPanGestureRecognizer *)pan {
    if (!gPBSessionActive) return;
    UIView *btn = pan.view;
    CGPoint loc = [pan locationInView:btn.superview];
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if (pan.state == UIGestureRecognizerStateBegan) {
        gPBDragging = YES;
        gPBDragStartY = loc.y;
        gPBDragStartHGHT = gPBHght;
        [self disableEditorGesturesForRoot:gPBRootVC];
        PBLog([NSString stringWithFormat:@"[PB199] handle drag BEGIN hght=%.1f y=%.1f", gPBHght, loc.y]);
    } else if (pan.state == UIGestureRecognizerStateChanged || pan.state == UIGestureRecognizerStateEnded || pan.state == UIGestureRecognizerStateCancelled || pan.state == UIGestureRecognizerStateFailed) {
        CGFloat scale = btn.window.screen.scale > 0 ? btn.window.screen.scale : 3.0;
        (void)scale;
        CGFloat dy = loc.y - gPBDragStartY;
        // axs66 HGHT 100→500 对 100pt 字号字面高度近似线性放大，使用实测基准墨高换算
        // 100pt 字号 HGHT 100→500 字面高约增 ~288pt，按原生字号比例折算每 pt 位移的 HGHT 增量
        CGFloat nativePt = 100.0;
        UIView *tv = PBFindProminentTimeViewInHost(gPBRootVC.view);
        for (UIView *sub in tv.subviews) {
            if ([sub isKindOfClass:[UILabel class]]) { nativePt = ((UILabel *)sub).font.pointSize; break; }
        }
        CGFloat inkDelta400 = 288.0 * MAX(0.5, MIN(2.5, nativePt / 100.0));
        CGFloat perPt = inkDelta400 > 10.0 ? (400.0 * dy / inkDelta400) : dy * 1.8;
        CGFloat nh = round(MAX(100.0, MIN(500.0, gPBDragStartHGHT + perPt)));
        if (fabs(nh - gPBHght) >= 0.5) {
            gPBHght = nh;
            PBRefreshAll(@"pan");
        }
        if (now - gPBLastHandleLogAt > 0.35) {
            gPBLastHandleLogAt = now;
            PBLog([NSString stringWithFormat:@"[PB199] handle drag hght=%.0f dy=%.1f", gPBHght, dy]);
        }
        if (pan.state != UIGestureRecognizerStateChanged) {
            gPBDragging = NO;
            [self restoreEditorGestures];
            PBLog([NSString stringWithFormat:@"[PB199] handle drag END hght=%.0f state=%ld", gPBHght, (long)pan.state]);
        }
    }
}


- (void)hideHandle {
    UIView *v = gPBHandleView;
    if (v) v.hidden = YES;
}
@end


// ===================== 时间2字体/拉长 + 原生框 + 把手统一刷新 =====================
static void PBApplyPBTime2FontAndLayout(void) {
    if (!gPBSessionActive || !gPBRootVC || !gPBRootVC.isViewLoaded) return;
    @try {
        UIView *rootV = gPBRootVC.view;
        UIView *tv = PBFindProminentTimeViewInHost(rootV);
        if (!tv) {
            UIView *winHost = nil;
            PBFindHostInWindows(&winHost, NULL);
            tv = winHost;
        }
        if (!tv) return;
        gPBLabelHost = tv;
        // 确保原生时间可见（本进程没有 SB 的隐藏 hook；兜底解锁原生容器透明度与裁剪）
        UIView *cur = tv;
        for (int i = 0; i < 5 && cur; i++, cur = cur.superview) {
            if (cur.alpha < 0.99 && cur.alpha > 0.0) cur.alpha = 1.0;
            if (cur.clipsToBounds) cur.clipsToBounds = NO;
        }
        tv.hidden = NO;
        tv.userInteractionEnabled = NO; // 不挡原生框手势
        LTNApplyToTimeView(tv);
    } @catch (__unused NSException *e) {}
}

static void PBPositionHandleAndStretchReticle(void) {
    if (!gPBSessionActive || !gPBRootVC || !gPBRootVC.isViewLoaded || !gPBRootVC.view.window) return;
    @try {
        UIView *rootV = gPBRootVC.view;
        [[PBHandleController shared] ensureHandleInRootView:rootV];
        PBHandleButton *btn = (PBHandleButton *)gPBHandleView;
        if (!btn) return;

        UIView *tv = gPBLabelHost ? gPBLabelHost : PBFindProminentTimeViewInHost(rootV);
        CGRect inkWin = tv ? LTNInkRectInWindowForTimeView(tv) : CGRectZero;
        if (inkWin.size.height < 2.0 && tv) inkWin = [tv convertRect:tv.bounds toView:nil];
        if (inkWin.size.height < 2.0) { btn.hidden = YES; return; }

        // 原生时间框底边 = 拉长时间墨底 + 10pt（原生时间框在 HGHT=100 时底边也在墨底下 ~10pt）
        CGFloat targetBoxBot = CGRectGetMaxY(inkWin) + 10.0;
        PBApplyReticleStretch(targetBoxBot, YES);

        UIView *ret = PBFindTitleReticle(gPBRootVC, tv);
        CGFloat boxRight = 0.0, boxBot = 0.0;
        if (ret && ret.superview) {
            CGRect retWin = [ret convertRect:ret.bounds toView:nil];
            boxRight = CGRectGetMaxX(retWin);
            boxBot = CGRectGetMaxY(retWin);
            static NSString *sLastRetSig = nil;
            NSString *sig = [NSString stringWithFormat:@"%@ %@", NSStringFromClass([ret class]), NSStringFromCGRect(retWin)];
            if (![sig isEqualToString:sLastRetSig]) {
                sLastRetSig = sig;
                PBLog([NSString stringWithFormat:@"[PB199] nativeReticle %@ frameWin=%@ hght=%.0f", NSStringFromClass([ret class]), NSStringFromCGRect(retWin), gPBHght]);
            }
        } else {
            boxRight = CGRectGetMaxX(inkWin) + 6.0;
            boxBot = targetBoxBot;
        }

        CGPoint anchorWin = CGPointMake(boxRight, boxBot);
        CGPoint localO = [rootV convertPoint:anchorWin fromView:nil];
        CGFloat ox = localO.x, oy = localO.y;
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        btn.bounds = CGRectMake(0, 0, 32, 32);
        btn.center = CGPointMake(ox + (16.0 - 19.7), oy + (16.0 - 19.7));
        btn.hidden = NO;
        btn.alpha = 1.0;
        [rootV bringSubviewToFront:btn];
        [CATransaction commit];
    } @catch (__unused NSException *e) {}
}

static void PBRefreshAll(NSString *why) {
    if (!gPBSessionActive) return;
    PBApplyPBTime2FontAndLayout();
    PBPositionHandleAndStretchReticle();
}


// ===================== 原生样式配置跟随（字重 + 颜色） =====================
static void PBHandleStyleConfig(id self, id cfg, NSString *tag) {
    (void)self;
    if (!gPBSessionActive || !cfg) return;
    @try {
        CGFloat w = 0.0;
        BOOL gotW = PBCallCGFloatVal(cfg, NSSelectorFromString(@"fontWeight"), &w);
        if (gotW && w < 1.0) {
            // fontWeight 若是 UIFontWeight（约 -0.8~0.6）则换算；若本来就是 1~1000 直接保留
            if (w > -1.0 && w < 1.0) w = 400.0 + w * 400.0;
        }
        if (!gotW || w < 1.0 || w > 1000.0) {
            id fObj = PBCallObject(cfg, @selector(font));
            if ([fObj isKindOfClass:[UIFont class]]) {
                CGFloat fw = PBWghtFromFont((UIFont *)fObj);
                if (fw >= 1.0 && fw <= 1000.0) { w = fw; gotW = YES; }
            }
        }
        BOOL weightChanged = NO;
        if (gotW && w >= 1.0 && w <= 1000.0) {
            if (fabs(w - gPBWeight) >= 1.0) weightChanged = YES;
            gPBWeight = w;
            LTNSetForcedWeight(w);
        }
        UIColor *col = PBColorFromObjectDeep(PBCallObject(cfg, @selector(color)), 0);
        if (!col) col = PBColorFromObjectDeep(PBCallObject(cfg, NSSelectorFromString(@"textColor")), 0);
        if (col) gPBColor = col;
        if (weightChanged || col) {
            PBRefreshAll(tag ?: @"style-cfg");
            PBLog([NSString stringWithFormat:@"[PB199] [STYLE-CFG] %@ 同步 wght=%.0f color=%@", tag, gPBWeight, PBHexFromColor(gPBColor) ?: @"-"]);
        }
    } @catch (__unused NSException *e) {}
}

// ===================== 会话生命周期 =====================
static UIViewController *PBFindEditorRootVCFromAny(UIViewController *vc) {
    if (!vc) return nil;
    NSString *cn = NSStringFromClass([vc class]) ?: @"";
    if (PBStringHasAny(cn, @[@"PREditorRootViewController"])) return vc;
    UIViewController *p = vc.parentViewController;
    int guard = 0;
    while (p && guard++ < 8) {
        if (PBStringHasAny(NSStringFromClass([p class]), @[@"PREditorRootViewController"])) return p;
        p = ((UIViewController *)p).parentViewController;
    }
    return nil;
}

static BOOL PBEditorHasNativeReticleOrButtons(UIViewController *root) {
    if (!root || !root.isViewLoaded) return NO;
    id acc = PBKVC(root, @"acceptButton");
    id ret = PBKVC(root, @"titleReticleView");
    if (ret && [ret isKindOfClass:[UIView class]]) return YES;
    if (acc) return YES;
    // 顶部「完成」按钮兜底：遍历 root.view 顶层按钮
    for (UIView *sub in root.view.subviews) {
        if ([sub isKindOfClass:[UIButton class]] || [sub isKindOfClass:[UIControl class]]) {
            CGRect wr = [sub convertRect:sub.bounds toView:nil];
            if (wr.origin.y < 120.0) return YES;
        }
    }
    return NO;
}

static void PBSessionBeginOrTouch(UIViewController *vc, NSString *reason) {
    if (!PBFeatureEnabledNow()) {
        if (gPBSessionActive) PBSessionEnd(@"feature-off", NO);
        return;
    }
    UIViewController *root = PBFindEditorRootVCFromAny(vc);
    if (!root || !root.isViewLoaded || !root.view) return;
    // 只在原生样式编辑页（含原生时间圆角框/完成按钮，且画面里能看到原生时间）激活
    if (!PBEditorHasNativeReticleOrButtons(root)) return;
    if (!gPBSessionActive && !PBFindProminentTimeViewInHost(root.view)) return;

    if (!gPBSessionActive) {
        gPBSessionActive = YES;
        gPBSessionBeginAt = [[NSDate date] timeIntervalSince1970];
        gPBRootVC = root;
        gPBRootGoneAt = 0.0;
        gPBDragging = NO;
        NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:kPBPrefsPath];
        gPBHght = MAX(100.0, MIN(500.0, PBNum(prefs, @"BTHeight", 100.0)));
        gPBWeight = MAX(1.0, MIN(1000.0, PBNum(prefs, @"BTWeight", 400.0)));
        gPBColor = PBColorFromHex(prefs[@"BTColorHex"], 1.0) ?: UIColor.whiteColor;
        LTNSetForcedWeight(-1.0); // 初始跟随原生字体自身 wght 轴
        gPBSnapshot = [NSMutableDictionary dictionary];
        for (NSString *k in @[@"BTHeight", @"BTWeight", @"BTColorHex"]) {
            id v = prefs[k];
            if (v) gPBSnapshot[k] = v;
        }
        PBLog([NSString stringWithFormat:@"[PB199] session BEGIN reason=%@ root=%@ hght=%.0f wght=%.0f", reason, NSStringFromClass([root class]), gPBHght, gPBWeight]);
    } else if (gPBRootVC != root) {
        gPBRootVC = root;
    }
    gPBRootGoneAt = 0.0;
    PBRefreshAll(reason ?: @"begin");
}

static void PBSessionEnd(NSString *reason, BOOL commit) {
    if (!gPBSessionActive) return;
    gPBSessionActive = NO;
    gPBDragging = NO;
    LTNSetForcedWeight(-1.0);

    // 恢复原生时间 label 字体与 frame + 原生时间框
    @try {
        UIView *rootV = gPBRootVC && gPBRootVC.isViewLoaded ? gPBRootVC.view : nil;
        if (gPBLabelHost) {
            LTNRestoreTimeView(gPBLabelHost);
            UIView *ret = PBFindTitleReticle(gPBRootVC, gPBLabelHost);
            if (ret) PBRestoreReticle(ret);
        }
        if (gPBLastReticle) PBRestoreReticle(gPBLastReticle);
        if (rootV) {
            LTNRestoreTimeViewsInView(rootV);
        }
        [[PBHandleController shared] hideHandle];
        [[PBHandleController shared] restoreEditorGestures];
    } @catch (__unused NSException *e) {}

    // 完成：写本次 HGHT / 字重 / 颜色；取消：回滚进编辑前快照
    if (commit) {
        NSDictionary *patch = @{
            @"BTHeight": [NSString stringWithFormat:@"%.0f", round(gPBHght)],
            @"BTWeight": [NSString stringWithFormat:@"%.0f", round(gPBWeight)],
            @"BTColorHex": PBHexFromColor(gPBColor) ?: @"FFFFFF"
        };
        PBMergePrefs(patch, YES);
        PBLog([NSString stringWithFormat:@"[PB199] session COMMIT reason=%@ BTHeight=%.0f BTWeight=%.0f color=%@", reason, round(gPBHght), round(gPBWeight), PBHexFromColor(gPBColor) ?: @"-"]);
    } else {
        if (gPBSnapshot) {
            NSMutableDictionary *restore = [gPBSnapshot mutableCopy];
            // 若进编辑前没有某项键，则保持原样；快照里存在的一律还原
            PBMergePrefs(restore, YES);
        }
        gPBHght = PBNum(gPBSnapshot, @"BTHeight", gPBHght);
        PBLog([NSString stringWithFormat:@"[PB199] session ROLLBACK reason=%@ -> BTHeight=%.0f", reason, gPBHght]);
    }
    gPBSnapshot = nil;
    gPBLabelHost = nil;
    gPBRootVC = nil;
    gPBLastReticle = nil;
}

// ===================== 完成 / 取消按钮与原生 VC 回调 =====================
static void PBInspectButtonForExit(id sender, BOOL *outCancel, BOOL *outDone) {
    if (![sender isKindOfClass:[UIView class]]) return;
    UIView *v = (UIView *)sender;
    CGRect wr = [v convertRect:v.bounds toView:nil];
    NSString *title = nil;
    if ([v isKindOfClass:[UIButton class]]) title = [(UIButton *)v currentTitle] ?: [(UIButton *)v titleLabel].text;
    NSString *acc = v.accessibilityLabel ?: @"";
    BOOL isDone = PBStringHasAny(title, @[@"完成", @"Done", @"OK", @"存储", @"Save"]) || PBStringHasAny(acc, @[@"完成", @"Done"]);
    BOOL isCancel = PBStringHasAny(title, @[@"取消", @"Cancel"]) || PBStringHasAny(acc, @[@"取消", @"Cancel"]);
    id root = gPBRootVC;
    if (root) {
        if (sender == PBKVC(root, @"cancelButton")) isCancel = YES;
        if (sender == PBKVC(root, @"acceptButton")) isDone = YES;
    }
    if ((isDone || isCancel) && wr.origin.y < 120.0) {
        if (isCancel && outCancel) *outCancel = YES;
        if (isDone && outDone) *outDone = YES;
    }
}

static IMP sPBAppSendAction = NULL;
static BOOL PBH_AppSendAction(id self, SEL _cmd, SEL action, id target, id sender, UIEvent *event) {
    BOOL ok = sPBAppSendAction ? ((BOOL (*)(id, SEL, SEL, id, id, id))sPBAppSendAction)(self, _cmd, action, target, sender, event) : NO;
    if (gPBSessionActive && sender) {
        BOOL isCancel = NO, isDone = NO;
        PBInspectButtonForExit(sender, &isCancel, &isDone);
        if (isCancel || isDone) {
            PBSessionEnd(isCancel ? @"tap-cancel" : @"tap-done", isDone && !isCancel);
        }
    }
    return ok;
}

static IMP sPBPREditorViewDidLoad = NULL;
static IMP sPBPREditorWillAppear = NULL;
static IMP sPBPREditorDidAppear = NULL;
static IMP sPBPREditorDidLayout = NULL;
static IMP sPBPREditorDidDisappear = NULL;
static IMP sPBPREditorUpdateReticle = NULL;

static void PBH_PREditorViewDidLoad(id self, SEL _cmd) {
    if (sPBPREditorViewDidLoad) ((void (*)(id, SEL))sPBPREditorViewDidLoad)(self, _cmd);
    dispatch_async(dispatch_get_main_queue(), ^{
        PBSessionBeginOrTouch(self, @"pre-viewDidLoad");
    });
}
static void PBH_PREditorWillAppear(id self, SEL _cmd, BOOL animated) {
    if (sPBPREditorWillAppear) ((void (*)(id, SEL, BOOL))sPBPREditorWillAppear)(self, _cmd, animated);
    dispatch_async(dispatch_get_main_queue(), ^{
        PBSessionBeginOrTouch(self, @"pre-viewWillAppear");
    });
}
static void PBH_PREditorDidAppear(id self, SEL _cmd, BOOL animated) {
    if (sPBPREditorDidAppear) ((void (*)(id, SEL, BOOL))sPBPREditorDidAppear)(self, _cmd, animated);
    PBSessionBeginOrTouch(self, @"pre-viewDidAppear");
}
static void PBH_PREditorDidLayout(id self, SEL _cmd) {
    if (sPBPREditorDidLayout) ((void (*)(id, SEL))sPBPREditorDidLayout)(self, _cmd);
    if (gPBSessionActive) {
        static NSTimeInterval sLastLayoutSync = 0.0;
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        if (now - sLastLayoutSync >= 0.08) {
            sLastLayoutSync = now;
            PBRefreshAll(@"pre-layout");
        }
    }
}
static void PBH_PREditorDidDisappear(id self, SEL _cmd, BOOL animated) {
    if (sPBPREditorDidDisappear) ((void (*)(id, SEL, BOOL))sPBPREditorDidDisappear)(self, _cmd, animated);
    if (gPBSessionActive && self == gPBRootVC) {
        // 用户侧滑返回等未点完成就离开编辑页：按取消回滚
        dispatch_async(dispatch_get_main_queue(), ^{
            if (gPBSessionActive && self == gPBRootVC && !gPBRootVC.view.window) {
                PBSessionEnd(@"root-disappear-no-window", NO);
            }
        });
    }
}
static void PBH_PREditorUpdateReticle(id self, SEL _cmd) {
    if (sPBPREditorUpdateReticle) ((void (*)(id, SEL))sPBPREditorUpdateReticle)(self, _cmd);
    if (gPBSessionActive && self == gPBRootVC) PBPositionHandleAndStretchReticle();
}

static IMP sPBPromStylingFromCfg = NULL;
static IMP sPBPromSetTextColor = NULL;
static IMP sPBPromDisplayLayout = NULL;

static void PBH_StylingFromCfg(id self, SEL _cmd, id cfg, id bundleURL, id role) {
    if (sPBPromStylingFromCfg) ((void (*)(id, SEL, id, id, id))sPBPromStylingFromCfg)(self, _cmd, cfg, bundleURL, role);
    if (gPBSessionActive) PBHandleStyleConfig(self, cfg, @"pr_setStyling");
}
static void PBH_SetTextColor(id self, SEL _cmd, UIColor *color) {
    if (sPBPromSetTextColor) ((void (*)(id, SEL, UIColor *))sPBPromSetTextColor)(self, _cmd, color);
    if (!gPBSessionActive || !color) return;
    @try {
        gPBColor = color;
        PBRefreshAll(@"setTextColor");
        PBLog([NSString stringWithFormat:@"[PB199] native setTextColor %@ -> session color", PBHexFromColor(color) ?: @"-"]);
    } @catch (__unused NSException *e) {}
}
static void PBH_PromDisplayLayout(id self, SEL _cmd) {
    if (sPBPromDisplayLayout) ((void (*)(id, SEL))sPBPromDisplayLayout)(self, _cmd);
    if (gPBSessionActive) PBRefreshAll(@"display-layout");
}

static void PBPollTick(void) {
    @try {
        if (!gPBSessionActive) {
            if (PBFeatureEnabledNow()) {
                UIView *host = nil;
                UIViewController *vc = nil;
                PBFindHostInWindows(&host, &vc);
                if (vc && PBEditorHasNativeReticleOrButtons(vc)) PBSessionBeginOrTouch(vc, @"poll-editor-vc");
            }
            return;
        }
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        if (!PBFeatureEnabledNow()) { PBSessionEnd(@"pref-turned-off", NO); return; }
        if (!gPBRootVC || !gPBRootVC.isViewLoaded || !gPBRootVC.view.window) {
            if (gPBRootGoneAt <= 0.0) gPBRootGoneAt = now;
            // PosterBoard 弹底部“字体与颜色”面板时 root view 仍在 window 上；只有真正离开编辑页才结束
            if (now - gPBRootGoneAt > 1.2) { PBSessionEnd(@"poll-root-window-gone", NO); return; }
            return;
        }
        gPBRootGoneAt = 0.0;
        if (!gPBDragging) {
            // 轮询原生 label 当前颜色与字重，保证即使系统走内部 setter 也能被会话捕获并随「完成」持久
            UIView *tv = gPBLabelHost ? gPBLabelHost : PBFindProminentTimeViewInHost(gPBRootVC.view);
            if (tv) {
                for (UIView *sub in tv.subviews) {
                    if ([sub isKindOfClass:[UILabel class]]) {
                        UILabel *l = (UILabel *)sub;
                        if (l.textColor) gPBColor = l.textColor;
                        CGFloat fw = PBWghtFromFont(l.font);
                        if (fw >= 1.0) {
                            // 若当前没有用户强制滑杆字重，则以原生字体 wght 轴更新 gPBWeight
                            gPBWeight = fw;
                        }
                        break;
                    }
                }
            }
            PBRefreshAll(@"poll");
        }
    } @catch (__unused NSException *e) {}
}

static void PBInstallHooks(void) {
    Class rootCls = NSClassFromString(@"PREditorRootViewController");
    if (rootCls) {
        PBHook(rootCls, @selector(viewDidLoad), (IMP)PBH_PREditorViewDidLoad, &sPBPREditorViewDidLoad);
        PBHook(rootCls, @selector(viewWillAppear:), (IMP)PBH_PREditorWillAppear, &sPBPREditorWillAppear);
        PBHook(rootCls, @selector(viewDidAppear:), (IMP)PBH_PREditorDidAppear, &sPBPREditorDidAppear);
        PBHook(rootCls, @selector(viewDidLayoutSubviews), (IMP)PBH_PREditorDidLayout, &sPBPREditorDidLayout);
        PBHook(rootCls, @selector(viewDidDisappear:), (IMP)PBH_PREditorDidDisappear, &sPBPREditorDidDisappear);
        PBHook(rootCls, NSSelectorFromString(@"updateReticleViewFrames"), (IMP)PBH_PREditorUpdateReticle, &sPBPREditorUpdateReticle);
        PBLog([NSString stringWithFormat:@"[PB199] PREditorRootViewController hooks ok=%d", 1]);
    } else {
        PBLog(@"[PB199] WARN PREditorRootViewController class NOT found at hook install");
    }
    Class promVC = NSClassFromString(@"CSProminentDisplayViewController");
    if (promVC) {
        PBHook(promVC, NSSelectorFromString(@"pr_setStylingFromTitleStyleConfiguration:withExtensionBundleURL:forRole:"), (IMP)PBH_StylingFromCfg, &sPBPromStylingFromCfg);
        PBHook(promVC, @selector(setTextColor:), (IMP)PBH_SetTextColor, &sPBPromSetTextColor);
        PBLog(@"[PB199] CSProminentDisplayViewController styling/color hooks ok");
    }
    Class promView = NSClassFromString(@"CSProminentDisplayView");
    if (promView) {
        PBHook(promView, @selector(layoutSubviews), (IMP)PBH_PromDisplayLayout, &sPBPromDisplayLayout);
    }
    Class appCls = NSClassFromString(@"UIApplication");
    if (appCls) {
        PBHook(appCls, @selector(sendAction:to:from:forEvent:), (IMP)PBH_AppSendAction, &sPBAppSendAction);
    }
    // 原生 UILabel / CSProminentTimeView 可变字体拉长 hook（仅在 PB 会话内启用）
    LTNProviderBlocks prov = {
        .enabled = ^BOOL{ return gPBSessionActive && PBFeatureEnabledNow(); },
        .hght = ^CGFloat{ return gPBHght; },
        .wdth = ^CGFloat{ return 100.0; },
        .pointSize = ^CGFloat{ return 0.0; },
        .wght = ^CGFloat{ return gPBWeight; },
        .glassEnabled = ^BOOL{ return NO; },
        .glassStrength = ^CGFloat{ return 0.0; },
        .onNativeWeight = ^(CGFloat w) {
            if (!gPBDragging && w >= 1.0 && w <= 1000.0 && (gPBWeight != w)) {
                gPBWeight = w;
            }
        }
    };
    LTNSetProviders(prov, ^(NSString *m) { PBLog([NSString stringWithFormat:@"[LTN] %@", m]); });
    LTNInstallHooks();

    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 0.4 * NSEC_PER_SEC), 0.25 * NSEC_PER_SEC, 0.05 * NSEC_PER_SEC);
    dispatch_source_set_event_handler(timer, ^{ PBPollTick(); });
    dispatch_resume(timer);
    // 防止 timer 被 ARC 释放
    objc_setAssociatedObject([UIApplication sharedApplication], kPBStateKey, timer, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

__attribute__((constructor))
static void LockTimePBInit(void) {
    @autoreleasepool {
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier] ?: @"";
        NSString *proc = [[NSProcessInfo processInfo] processName] ?: @"";
        if (![bid isEqualToString:@"com.apple.PosterBoard"] && ![proc containsString:@"PosterBoard"]) return;
        @try {
            NSDictionary *ctor = @{
                @"version": @"v199",
                @"pid": @([[NSProcessInfo processInfo] processIdentifier]),
                @"date": [NSDate date].description ?: @"",
                @"bid": bid
            };
            [ctor writeToFile:kPBCtorPath atomically:YES];
            chmod(kPBCtorPath.UTF8String, 0644);
        } @catch (__unused NSException *e) {}
        PBLog([NSString stringWithFormat:@"[PB199] ctor ENTER pid=%d bid=%@ proc=%@", getpid(), bid, proc]);
        dispatch_async(dispatch_get_main_queue(), ^{
            PBInstallHooks();
            PBLog(@"[PB199] PosterBoard 原生编辑联动 v199 装配完成");
        });
    }
}
