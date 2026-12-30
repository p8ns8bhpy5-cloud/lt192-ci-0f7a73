//
//  LockTimePB.m  (v202)
//  PosterBoard 侧原生锁屏编辑辅助模块（仅注入 com.apple.PosterBoard）。
//  职责边界（极精简、零自绘时钟、零自绘把手、零自绘外框）：
//   1) 在 PosterBoard 进程内找到真正的 PREditorRootViewController 与 titleReticleView，
//      只有「原生时间框真实存在且可见且全尺寸」时向 SB 报告 active=YES 与框坐标/PB windowLevel；
//      壁纸“照片”选择层/双卡预览层拿不到全尺寸可见原生框 -> active=NO，SB 不 lift、不出把手。
//   2) 仅隐藏编辑作用域（rootVC.view 内）的原生 CSProminentTimeView 并在退出/切字体卡时精确恢复；
//      绝不扫描全屏窗口隐藏卡片上的时间。
//   3) 采集 PosterBoard 原生编辑器真实的 wght 可变轴值与 textColor（绝不走 SF weight trait 折算 wght=111），
//      写状态文件给 SB 的 LTClockPreview 实时预览应用。
//   4) 读取 SB 状态文件中的当前 HGHT 拉伸后底部 Y，同步拉伸原生时间框 titleReticleView 高度（不自画外框），
//      退出时恢复原生框 frame 与子 CAShapeLayer path/frame。
//   5) 绑定原生「完成 / 取消」按钮，点击即刻写 actionSeq/lastAction 并 post Darwin，SB 无需等 4s 超时。
//
//  纯 runtime method_setImplementation / class_addMethod，不链接 CydiaSubstrate / libellekit。
//

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <CoreText/CoreText.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <sys/file.h>
#import <sys/stat.h>
#import <unistd.h>
#import <fcntl.h>
#import <dlfcn.h>
#import <math.h>

static NSString *const kPBVersionTag    = @"v202";
static NSString *const kPBStatePath     = @"/private/var/tmp/locktime.pbstate.plist";
static NSString *const kSBPBStatePath   = @"/private/var/tmp/locktime.sbstate.plist";
static NSString *const kPBLogPath       = @"/private/var/tmp/LockTimePB.log";
static NSString *const kPBCTorPath      = @"/private/var/tmp/locktime.pb.ctor";
static NSString *const kPBPrefsPath     = @"/var/mobile/Library/Preferences/com.xiaoyu.locktime.plist";
static CFStringRef const kPBStateDarwin = CFSTR("com.xiaoyu.locktime.pbstate");

static const void *kPBWeHidClockKey      = &kPBWeHidClockKey;
static const void *kPBRetOrigFrameKey    = &kPBRetOrigFrameKey;
static const void *kPBRetOrigLayersKey   = &kPBRetOrigLayersKey;
static const void *kPBEditorBtnBoundKey  = &kPBEditorBtnBoundKey;

static __weak UIViewController *gPBRootVC = nil;
static NSHashTable *gPBHiddenClocks = nil;
static UIView *gPBReticleView = nil;

static BOOL gPBEditorActive = NO;       // 原生时间框当前真实可见（且插件联动允许显示预览）
static BOOL gPBFontOther = NO;          // 用户在字体卡行切到了非第1字体
static CGFloat gPBWght = 400.0;
static NSString *gPBColorHex = @"FFFFFF";
static NSString *gPBEntryFontPS = nil;
static CGFloat gPBLastReticleBottomWin = -1.0;   // SB 下发的原生框目标底边（窗口坐标），<0 表示不拉伸

static NSInteger gPBActionSeq = 0;
static NSString *gPBLastAction = @"";
static NSTimeInterval gPBExitLatchUntil = 0.0;
static BOOL sPBPrevReportedActive = NO;

static NSTimeInterval gPBLastStateWriteAt = 0.0;
static NSTimeInterval gPBLastHeartbeatAt = 0.0;
static NSTimeInterval gPBLastSBStateReadAt = 0.0;
static NSDictionary *gPBCachedSBState = nil;
static NSTimeInterval gPBLastStyleLogAt = 0.0;
static NSTimeInterval gPBLastStateSigAt = 0.0;
static NSString *gPBLastStateSig = nil;

// ===================== 基础工具 =====================
// 202：跨 uid 共享目录 /private/var/tmp（1777，LiquidGlaze 实测 PosterBoard 可写）。
// 统一用 O_WRONLY|O_CREAT + ftruncate + write 直写并 chmod 0666，不用原子 rename
// （/var/tmp 带 sticky bit，跨 uid 替换非本人文件会被拒；0666 则双方都能覆盖写）。
static BOOL PBWriteBytesDirect(NSString *path, NSData *data) {
    if (!path || !data || data.length == 0) return NO;
    int fd = open(path.UTF8String, O_WRONLY | O_CREAT, 0666);
    if (fd < 0) return NO;
    ftruncate(fd, 0);
    const uint8_t *p = (const uint8_t *)data.bytes;
    NSUInteger off = 0, total = data.length;
    while (off < total) {
        ssize_t n = write(fd, p + off, total - off);
        if (n <= 0) { if (errno == EINTR) continue; close(fd); return NO; }
        off += (NSUInteger)n;
    }
    close(fd);
    chmod(path.UTF8String, 0666);
    return YES;
}

static BOOL PBWritePlistDirect(NSDictionary *d, NSString *path) {
    @try {
        NSData *data = [NSPropertyListSerialization dataWithPropertyList:d
                        format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
        if (!data) return NO;
        return PBWriteBytesDirect(path, data);
    } @catch (__unused NSException *e) { return NO; }
}

static NSDictionary *PBReadPlistDirect(NSString *path) {
    @try {
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (!data || data.length < 4) return nil;
        id obj = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:nil];
        return [obj isKindOfClass:[NSDictionary class]] ? (NSDictionary *)obj : nil;
    } @catch (__unused NSException *e) { return nil; }
}

static void PBLog(NSString *msg) {
    @try {
        NSString *line = [NSString stringWithFormat:@"%@ [PB202] %@\n", [NSDate date], msg ?: @""];
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        int fd = open(kPBLogPath.UTF8String, O_WRONLY | O_CREAT | O_APPEND, 0666);
        if (fd >= 0) {
            const uint8_t *p = (const uint8_t *)data.bytes;
            NSUInteger off = 0;
            while (off < data.length) {
                ssize_t n = write(fd, p + off, data.length - off);
                if (n <= 0) break;
                off += (NSUInteger)n;
            }
            close(fd);
            chmod(kPBLogPath.UTF8String, 0666);
        }
    } @catch (__unused NSException *e) {}
}

static BOOL PBClassNameHas(id obj, NSString *needle) {
    if (!obj || !needle) return NO;
    return [(NSStringFromClass([obj class]) ?: @"") containsString:needle];
}

static id PBCallObject(id obj, SEL sel) {
    if (!obj || !sel || ![obj respondsToSelector:sel]) return nil;
    Method m = class_getInstanceMethod([obj class], sel);
    if (!m) return nil;
    char rt[16] = {0};
    method_getReturnType(m, rt, sizeof(rt));
    if (rt[0] != '@' && rt[0] != '^') return nil;
    @try { return ((id (*)(id, SEL))objc_msgSend)(obj, sel); } @catch (__unused NSException *e) { return nil; }
}

static BOOL PBCallNumeric(id obj, SEL sel, double *outVal) {
    if (!obj || !sel || !outVal) return NO;
    Method m = class_getInstanceMethod([obj class], sel);
    if (!m) return NO;
    char rt[16] = {0};
    method_getReturnType(m, rt, sizeof(rt));
    @try {
        if (rt[0] == 'd' || rt[0] == 'f') {
            double v = ((double (*)(id, SEL))objc_msgSend)(obj, sel);
            if (isnan(v) || isinf(v)) return NO;
            *outVal = v;
            return YES;
        }
        if (rt[0] == '@') {
            id v = ((id (*)(id, SEL))objc_msgSend)(obj, sel);
            if ([v respondsToSelector:@selector(doubleValue)]) {
                *outVal = [v doubleValue];
                return YES;
            }
        }
    } @catch (__unused NSException *e) {}
    return NO;
}

static id PBKVC(id obj, NSString *key) {
    if (!obj || !key) return nil;
    @try { return [obj valueForKey:key]; } @catch (__unused NSException *e) { return nil; }
}

static NSString *PBHexFromColor(UIColor *c) {
    if (!c) return nil;
    CGFloat r = 1, g = 1, b = 1, a = 1;
    BOOL ok = NO;
    @try { ok = [c getRed:&r green:&g blue:&b alpha:&a]; } @catch (__unused NSException *e) { ok = NO; }
    if (!ok) return nil;
    return [NSString stringWithFormat:@"%02X%02X%02X", (int)round(r * 255.0), (int)round(g * 255.0), (int)round(b * 255.0)];
}

static UIColor *PBColorFromDeep(id obj, NSInteger depth) {
    if (!obj || depth > 3) return nil;
    @try {
        if ([obj isKindOfClass:[UIColor class]]) return (UIColor *)obj;
        SEL sels[3] = { @selector(color), NSSelectorFromString(@"uiColor"), @selector(textColor) };
        for (int i = 0; i < 3; i++) {
            id sub = PBCallObject(obj, sels[i]);
            if (sub && sub != obj) {
                UIColor *c = PBColorFromDeep(sub, depth + 1);
                if (c) return c;
            }
        }
    } @catch (__unused NSException *e) {}
    return nil;
}

static BOOL PBFeatureEnabled(void) {
    static NSTimeInterval sAt = 0.0;
    static BOOL sVal = YES;
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if (now - sAt < 0.8) return sVal;
    sAt = now;
    @try {
        NSDictionary *p = [NSDictionary dictionaryWithContentsOfFile:kPBPrefsPath];
        id v = p[@"NativeEditStretch"];
        sVal = v ? ([v intValue] != 0) : YES;
    } @catch (__unused NSException *e) { sVal = YES; }
    return sVal;
}

// 从字体「真实 wght 可变轴」读取字重（1~1000）。绝不使用 kCTFontWeightTrait 折算，避免 SF trait -0.36 -> 111。
static CGFloat PBExtractWghtAxis(UIFont *f) {
    if (!f) return 0.0;
    const uint32_t wghtTag = 0x77676874u;
    @try {
        NSDictionary *attrs = f.fontDescriptor.fontAttributes;
        NSDictionary *va = attrs[@"UIFontDescriptorVariationAttribute"];
        if ([va isKindOfClass:[NSDictionary class]]) {
            for (id k in va) {
                BOOL hit = NO;
                if ([k isKindOfClass:[NSNumber class]]) {
                    uint64_t raw = [k unsignedLongLongValue];
                    if ((uint32_t)(raw & 0xFFFFFFFFu) == wghtTag || (uint32_t)((raw >> 32) & 0xFFFFFFFFu) == wghtTag) hit = YES;
                } else if ([k isKindOfClass:[NSString class]]) {
                    NSString *s = (NSString *)k;
                    if ([s isEqualToString:@"wght"] || [s rangeOfString:@"wght"].location != NSNotFound) hit = YES;
                }
                if (hit) {
                    id val = [va objectForKey:k];
                    if ([val respondsToSelector:@selector(doubleValue)]) {
                        CGFloat w = [val doubleValue];
                        if (w >= 1.0 && w <= 1000.0) return w;
                    }
                }
            }
        }
        CTFontRef ct = (__bridge CTFontRef)f;
        CFDictionaryRef vr = CTFontCopyVariation(ct);
        if (vr) {
            NSDictionary *vd = (__bridge NSDictionary *)vr;
            for (id k in vd) {
                uint32_t tag = [k isKindOfClass:[NSNumber class]] ? [k unsignedIntValue] : 0;
                if (tag == wghtTag || tag == 0x74686777u) {
                    CGFloat w = [[vd objectForKey:k] doubleValue];
                    CFRelease(vr);
                    if (w >= 1.0 && w <= 1000.0) return w;
                    return 0.0;
                }
            }
            CFRelease(vr);
        }
    } @catch (__unused NSException *e) {}
    return 0.0;
}

// 纯 runtime hook：只覆盖指定类（父类方法用 class_addMethod 子类覆盖，不改父类实现，SB/PB 互不影响）
static void PBHook(Class cls, SEL sel, IMP newImp, IMP *outOrig) {
    if (!cls || !sel || !newImp) return;
    @try {
        unsigned int mc = 0;
        Method *list = class_copyMethodList(cls, &mc);
        Method found = NULL;
        for (unsigned int i = 0; i < mc; i++) {
            if (method_getName(list[i]) == sel) { found = list[i]; break; }
        }
        if (list) free(list);
        if (found) {
            IMP cur = method_getImplementation(found);
            if (cur == newImp) return;
            if (outOrig) *outOrig = cur;
            method_setImplementation(found, newImp);
        } else {
            Method inh = class_getInstanceMethod(cls, sel);
            if (!inh) return;
            IMP cur = method_getImplementation(inh);
            const char *types = method_getTypeEncoding(inh);
            if (outOrig) *outOrig = cur;
            if (!class_addMethod(cls, sel, newImp, types)) {
                // 极端情况下父类在扫描间隙被改，回退直接改
                method_setImplementation(inh, newImp);
            }
        }
    } @catch (__unused NSException *e) {}
}

// ===================== 原生框/原生时间视图查找 =====================
static UIView *PBFindProminentTimeViewInView(UIView *root) {
    if (!root) return nil;
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:root];
    NSInteger budget = 0;
    while (stack.count && budget++ < 1500) {
        UIView *v = stack.lastObject; [stack removeLastObject];
        if (PBClassNameHas(v, @"ProminentTimeView")) return v;
        for (UIView *sub in v.subviews) [stack addObject:sub];
    }
    return nil;
}

static UIView *PBFindTitleReticle(UIViewController *rootVC) {
    if (!rootVC || !rootVC.isViewLoaded || !rootVC.view) return nil;
    id kv = PBKVC(rootVC, @"titleReticleView");
    if ([kv isKindOfClass:[UIView class]]) return (UIView *)kv;
    // 再试常见 ivar / 其它 reticle 属性名
    NSArray *keys = @[@"titleReticle", @"timeReticleView", @"dateAndTimeReticleView", @"reticleView"];
    for (NSString *k in keys) {
        id v = PBKVC(rootVC, k);
        if ([v isKindOfClass:[UIView class]]) {
            NSString *cn = NSStringFromClass([v class]) ?: @"";
            if ([cn containsString:@"Reticle"] || [cn containsString:@"reticle"]) return (UIView *)v;
        }
    }
    // 视图树兜底：排除小组件 reticle，找 y 位置靠上的 reticle
    CGRect refR = CGRectZero;
    UIView *tv = PBFindProminentTimeViewInView(rootVC.view);
    if (tv) refR = [tv convertRect:tv.bounds toView:nil];
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:rootVC.view];
    UIView *best = nil;
    CGFloat bestScore = 1e9;
    NSInteger budget = 0;
    while (stack.count && budget++ < 1500) {
        UIView *v = stack.lastObject; [stack removeLastObject];
        NSString *cn = NSStringFromClass([v class]) ?: @"";
        if ([cn rangeOfString:@"eticle" options:NSCaseInsensitiveSearch].location != NSNotFound &&
            ![cn containsString:@"Complication"] && ![cn containsString:@"complication"]) {
            CGRect r = [v convertRect:v.bounds toView:nil];
            CGFloat score = refR.size.height > 0 ? fabs(CGRectGetMidY(r) - CGRectGetMidY(refR)) : r.origin.y;
            if (score < bestScore) { bestScore = score; best = v; }
        }
        for (UIView *sub in v.subviews) [stack addObject:sub];
    }
    return best;
}

static UIView *PBFindEditorRootVCView(void) {
    UIViewController *vc = gPBRootVC;
    if (vc && vc.isViewLoaded && vc.view.window) return vc.view;
    // 兜底扫 PosterBoard 可见 window 的 VC 树找 PREditorRootViewController
    NSMutableArray<UIViewController *> *q = [NSMutableArray array];
    for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {
        if (![sc isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)sc).windows) {
            if (w.hidden || !w.rootViewController) continue;
            [q addObject:w.rootViewController];
        }
    }
    NSInteger budget = 0;
    while (q.count && budget++ < 250) {
        UIViewController *cur = q.firstObject;
        [q removeObjectAtIndex:0];
        if (PBClassNameHas(cur, @"PREditorRootViewController") && cur.isViewLoaded && cur.view.window) {
            gPBRootVC = cur;
            return cur.view;
        }
        @try {
            if (cur.presentedViewController) [q addObject:cur.presentedViewController];
            for (UIViewController *ch in cur.childViewControllers) [q addObject:ch];
        } @catch (__unused NSException *e) {}
    }
    return nil;
}

static BOOL PBViewChainVisibleInRoot(UIView *v, UIView *rootV) {
    for (UIView *cur = v; cur != nil; cur = cur.superview) {
        if (cur.hidden || cur.alpha < 0.05) return NO;
        if (cur == rootV) return YES;
    }
    return (rootV == nil) ? (v.superview != nil) : NO;
}

// ===================== 原生编辑时钟隐藏（严格限制在编辑层作用域内） =====================
static void PBHideNativeClocksInEditor(UIView *rootV) {
    if (!rootV) return;
    if (!gPBHiddenClocks) gPBHiddenClocks = [NSHashTable weakObjectsHashTable];
    @try {
        // 只处理 rootV 内的 ProminentTimeView 容器，绝不遍历 window 隐藏其它 HH:mm label（卡片日期/封面时间安全）
        NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:rootV];
        NSInteger budget = 0;
        NSUInteger hidNow = 0;
        while (stack.count && budget++ < 1500) {
            UIView *v = stack.lastObject; [stack removeLastObject];
            if (PBClassNameHas(v, @"ProminentTimeView")) {
                if (!v.hidden) {
                    objc_setAssociatedObject(v, kPBWeHidClockKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    [gPBHiddenClocks addObject:v];
                    v.hidden = YES;
                    hidNow++;
                }
            } else {
                for (UIView *sub in v.subviews) [stack addObject:sub];
            }
        }
        static NSTimeInterval sLastLog = 0.0;
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        if (hidNow > 0 && now - sLastLog > 0.5) {
            sLastLog = now;
            PBLog([NSString stringWithFormat:@"201 隐藏编辑层原生时钟（作用域内新增隐藏 %lu 个视图）", (unsigned long)hidNow]);
        }
    } @catch (__unused NSException *e) {}
}

static void PBRestoreNativeClocks(void) {
    @try {
        NSUInteger cnt = 0;
        for (UIView *v in [gPBHiddenClocks allObjects]) {
            if (v && v != gPBReticleView) {
                NSNumber *weHid = objc_getAssociatedObject(v, kPBWeHidClockKey);
                if (weHid.boolValue) {
                    v.hidden = NO;
                    objc_setAssociatedObject(v, kPBWeHidClockKey, @NO, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    cnt++;
                }
            }
        }
        [gPBHiddenClocks removeAllObjects];
        if (cnt > 0) {
            PBLog([NSString stringWithFormat:@"201 恢复编辑层原生时钟（共恢复 %lu 个视图）", (unsigned long)cnt]);
        }
    } @catch (__unused NSException *e) {}
}

static BOOL PBShouldSuppressTimeView(UIView *tv) {
    if (!gPBEditorActive || gPBFontOther || !PBFeatureEnabled()) return NO;
    UIView *rootV = (gPBRootVC && gPBRootVC.isViewLoaded) ? gPBRootVC.view : nil;
    if (!rootV || !tv) return NO;
    return [tv isDescendantOfView:rootV];
}

// ===================== 原生 reticle 高度拉伸与精确还原 =====================
static void PBStoreReticleOriginal(UIView *ret) {
    if (!ret || objc_getAssociatedObject(ret, kPBRetOrigFrameKey)) return;
    objc_setAssociatedObject(ret, kPBRetOrigFrameKey, [NSValue valueWithCGRect:ret.frame], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    NSMutableArray *layerMeta = [NSMutableArray array];
    for (CALayer *sub in ret.layer.sublayers) {
        if ([sub isKindOfClass:[CAShapeLayer class]]) {
            CAShapeLayer *sh = (CAShapeLayer *)sub;
            NSMutableDictionary *meta = [NSMutableDictionary dictionary];
            meta[@"frame"] = [NSValue valueWithCGRect:sh.frame];
            if (sh.path) meta[@"path"] = (__bridge id)sh.path;
            [layerMeta addObject:meta];
        } else {
            [layerMeta addObject:@{ @"frame": [NSValue valueWithCGRect:sub.frame] }];
        }
    }
    objc_setAssociatedObject(ret, kPBRetOrigLayersKey, layerMeta, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    PBLog([NSString stringWithFormat:@"[RETICLE] 记录原生时间框原 frame=%@ super=%@", NSStringFromCGRect(ret.frame), NSStringFromClass([ret.superview class])]);
}

static void PBRestoreReticle(UIView *ret) {
    if (!ret) ret = gPBReticleView;
    if (!ret) return;
    NSValue *origVal = objc_getAssociatedObject(ret, kPBRetOrigFrameKey);
    if (!origVal) return;
    @try {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        ret.frame = origVal.CGRectValue;
        NSArray *metas = objc_getAssociatedObject(ret, kPBRetOrigLayersKey);
        NSUInteger idx = 0;
        for (CALayer *sub in ret.layer.sublayers) {
            if (idx >= metas.count) break;
            NSDictionary *m = metas[idx++];
            NSValue *fv = m[@"frame"];
            if (fv) sub.frame = fv.CGRectValue;
            if ([sub isKindOfClass:[CAShapeLayer class]] && m[@"path"]) {
                ((CAShapeLayer *)sub).path = (__bridge CGPathRef)m[@"path"];
            }
        }
        [ret setNeedsLayout];
        [CATransaction commit];
    } @catch (__unused NSException *e) {}
}

static void PBApplyReticleStretchBottom(CGFloat targetBottomWin, BOOL stretch) {
    UIView *ret = gPBReticleView;
    if (!ret || !ret.superview || !ret.window) {
        if (!stretch) PBRestoreReticle(nil);
        return;
    }
    PBStoreReticleOriginal(ret);
    NSValue *origVal = objc_getAssociatedObject(ret, kPBRetOrigFrameKey);
    CGRect origF = origVal ? origVal.CGRectValue : ret.frame;
    if (!stretch || targetBottomWin <= 0.0) { PBRestoreReticle(ret); return; }

    @try {
        CGPoint botLocal = [ret.superview convertPoint:CGPointMake(CGRectGetMidX([ret convertRect:ret.bounds toView:nil]), targetBottomWin) fromView:nil];
        CGFloat newH = botLocal.y - origF.origin.y;
        if (newH < origF.size.height) newH = origF.size.height;
        if (newH > 520.0) newH = 520.0;
        if (fabs(ret.frame.size.height - newH) < 0.5) return;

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
            if (!m || ![sub isKindOfClass:[CAShapeLayer class]]) continue;
            NSValue *fv = m[@"frame"];
            if (!fv) continue;
            CGRect of = fv.CGRectValue;
            if (of.size.height < 4.0) continue;
            CAShapeLayer *sh = (CAShapeLayer *)sub;
            if (sh.path) {
                CGFloat insetX = MAX(0.0, of.origin.x);
                CGFloat insetY = MAX(0.0, MIN(16.0, fabs(of.origin.y - origF.origin.y) < 20.0 ? of.origin.y : of.origin.y));
                CGFloat nh = MAX(8.0, ret.bounds.size.height - 2.0 * insetY);
                CGFloat nw = MAX(10.0, ret.bounds.size.width - 2.0 * insetX);
                sh.frame = CGRectMake(insetX, insetY, nw, nh);
                CGFloat rad = MIN(28.0, MIN(nw, nh) * 0.28);
                sh.path = [UIBezierPath bezierPathWithRoundedRect:sh.bounds cornerRadius:rad].CGPath;
            } else {
                sh.frame = CGRectMake(of.origin.x, of.origin.y, of.size.width, MAX(8.0, ret.bounds.size.height - of.origin.y * 2.0));
            }
        }
        [CATransaction commit];
    } @catch (__unused NSException *e) {}
}

// ===================== 原生字重 / 颜色采集 =====================
static UIColor *PBColorFromHexStr(NSString *hex) {
    if (!hex || hex.length != 6) return nil;
    unsigned int v = 0;
    if (![[NSScanner scannerWithString:hex] scanHexInt:&v]) return nil;
    return [UIColor colorWithRed:((v >> 16) & 0xFF) / 255.0 green:((v >> 8) & 0xFF) / 255.0 blue:(v & 0xFF) / 255.0 alpha:1.0];
}

static void PBUpdateStyleFromCfg(id cfg, NSString *tag) {
    if (!cfg) return;
    @try {
        double fw = 0.0;
        if (PBCallNumeric(cfg, NSSelectorFromString(@"fontWeight"), &fw) && fw >= 50.0 && fw <= 1000.0) {
            gPBWght = (CGFloat)fw;
        }
        id fObj = PBCallObject(cfg, @selector(font));
        if ([fObj isKindOfClass:[UIFont class]]) {
            CGFloat wa = PBExtractWghtAxis((UIFont *)fObj);
            if (wa >= 1.0) gPBWght = wa;
            NSString *ps = ((UIFont *)fObj).fontName;
            if (ps.length && !gPBEntryFontPS) gPBEntryFontPS = [ps copy];
        }
        SEL cSels[3] = { @selector(color), @selector(textColor), NSSelectorFromString(@"titleColor") };
        for (int i = 0; i < 3; i++) {
            UIColor *c = PBColorFromDeep(PBCallObject(cfg, cSels[i]), 0);
            NSString *hex = PBHexFromColor(c);
            if (hex) { gPBColorHex = hex; break; }
        }
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        if (now - gPBLastStyleLogAt > 0.4) {
            gPBLastStyleLogAt = now;
            PBLog([NSString stringWithFormat:@"[STYLE-CFG] %@ wght=%.1f color=%@ fontPS=%@", tag ?: @"cfg", gPBWght, gPBColorHex, PBCallObject(PBCallObject(cfg, @selector(font)), @selector(fontName))]);
        }
    } @catch (__unused NSException *e) {}
}

static void PBReadEditorLabelStyle(UIView *rootV) {
    if (!rootV) return;
    @try {
        UIView *tv = PBFindProminentTimeViewInView(rootV);
        if (!tv) return;
        UILabel *bestL = nil;
        NSMutableArray<UIView *> *st = [NSMutableArray arrayWithObject:tv];
        NSInteger budget = 0;
        while (st.count && budget++ < 120) {
            UIView *v = st.lastObject; [st removeLastObject];
            if ([v isKindOfClass:[UILabel class]] && ((UILabel *)v).font) {
                bestL = (UILabel *)v;
                if (((UILabel *)v).text.length > 0) break;
            }
            for (UIView *s in v.subviews) [st addObject:s];
        }
        UIFont *font = bestL.font ?: (UIFont *)PBCallObject(tv, NSSelectorFromString(@"baseFont"));
        if (font) {
            CGFloat w = PBExtractWghtAxis(font);
            if (w >= 1.0) {
                static NSTimeInterval sLastWLog = 0.0;
                NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
                if (fabs(w - gPBWght) >= 1.0) {
                    gPBWght = w;
                    if (now - sLastWLog > 0.25) {
                        sLastWLog = now;
                        PBLog([NSString stringWithFormat:@"[WEIGHT] 编辑层 label 真实 wght 轴=%.1f font=%@", w, font.fontName]);
                    }
                }
            }
            NSString *ps = font.fontName;
            // 202：去掉 _wdth_wght... 等可变轴变体后缀，只比字体族基础前缀，避免拖粗细滑杆改字体名被误判为切了字体卡
            NSString *psBase = ps ? [[ps componentsSeparatedByString:@"_"] firstObject] : @"";
            if (psBase.length && !gPBEntryFontPS) {
                gPBEntryFontPS = [psBase copy];
                PBLog([NSString stringWithFormat:@"[FONT] 记录会话初始字体族 fontBase=%@ (raw=%@)", psBase, ps]);
            }
            if (psBase.length && gPBEntryFontPS.length) {
                BOOL other = ![psBase isEqualToString:gPBEntryFontPS];
                if (other != gPBFontOther) {
                    gPBFontOther = other;
                    PBLog([NSString stringWithFormat:@"[FONT] 字体卡切换 fontOther=%d (当前=%@ 初始=%@)", other, psBase, gPBEntryFontPS]);
                }
            }
        }
        UIColor *col = bestL.textColor ?: (UIColor *)PBCallObject(tv, @selector(textColor));
        NSString *hex = PBHexFromColor(col);
        if (hex) gPBColorHex = hex;
    } @catch (__unused NSException *e) {}
}

// ===================== 原生「完成/取消」按钮绑定与状态写盘 =====================
@interface PB201ButtonTarget : NSObject
+ (instancetype)shared;
- (void)doneTapped:(id)sender;
- (void)cancelTapped:(id)sender;
@end

static void PBWriteStateNow(BOOL notify, NSString *reason);

@implementation PB201ButtonTarget
+ (instancetype)shared {
    static PB201ButtonTarget *t = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ t = [[PB201ButtonTarget alloc] init]; });
    return t;
}
- (void)doneTapped:(id)sender {
    (void)sender;
    gPBActionSeq++;
    gPBLastAction = @"done";
    gPBExitLatchUntil = [[NSDate date] timeIntervalSince1970] + 3.0;
    gPBEditorActive = NO;
    PBRestoreReticle(nil);
    PBRestoreNativeClocks();
    PBWriteStateNow(YES, @"button-done");
    PBLog(@"[BTN] 点击原生「完成」-> 立即退出编辑态并通知 SB");
}
- (void)cancelTapped:(id)sender {
    (void)sender;
    gPBActionSeq++;
    gPBLastAction = @"cancel";
    gPBExitLatchUntil = [[NSDate date] timeIntervalSince1970] + 3.0;
    gPBEditorActive = NO;
    PBRestoreReticle(nil);
    PBRestoreNativeClocks();
    PBWriteStateNow(YES, @"button-cancel");
    PBLog(@"[BTN] 点击原生「取消」-> 立即退出编辑态并通知 SB");
}
@end

static void PBBindEditorButtons(UIViewController *vc) {
    if (!vc || !vc.isViewLoaded || !vc.view) return;
    @try {
        UIView *acceptBtn = PBKVC(vc, @"acceptButton");
        UIView *cancelBtn = PBKVC(vc, @"cancelButton");
        if (!acceptBtn || !cancelBtn) {
            NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:vc.view];
            NSInteger budget = 0;
            while (stack.count && budget++ < 1000) {
                UIView *v = stack.lastObject; [stack removeLastObject];
                if ([v isKindOfClass:[UIButton class]]) {
                    NSString *t = [(UIButton *)v currentTitle] ?: [((UIButton *)v).titleLabel text] ?: @"";
                    if (!acceptBtn && ([t isEqualToString:@"完成"] || [t isEqualToString:@"Done"] || [t isEqualToString:@"OK"])) acceptBtn = v;
                    if (!cancelBtn && ([t isEqualToString:@"取消"] || [t isEqualToString:@"Cancel"])) cancelBtn = v;
                }
                for (UIView *sub in v.subviews) [stack addObject:sub];
            }
        }
        for (UIView *b in @[acceptBtn ?: [NSNull null], cancelBtn ?: [NSNull null]]) {
            if (![b isKindOfClass:[UIControl class]]) continue;
            if (objc_getAssociatedObject(b, kPBEditorBtnBoundKey)) continue;
            objc_setAssociatedObject(b, kPBEditorBtnBoundKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            BOOL isAccept = (b == acceptBtn);
            [(UIControl *)b addTarget:[PB201ButtonTarget shared]
                               action:isAccept ? @selector(doneTapped:) : @selector(cancelTapped:)
                     forControlEvents:UIControlEventTouchUpInside];
            PBLog([NSString stringWithFormat:@"[BTN] 已绑定原生 %@ 按钮 class=%@", isAccept ? @"完成" : @"取消", NSStringFromClass([b class])]);
        }
    } @catch (__unused NSException *e) {}
}

static void PBWriteStateNow(BOOL notify, NSString *reason) {
    @try {
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        NSMutableDictionary *st = [NSMutableDictionary dictionary];
        st[@"version"] = kPBVersionTag;
        st[@"active"] = @(gPBEditorActive);
        st[@"fontOther"] = @(gPBFontOther);
        st[@"wght"] = @(gPBWght);
        st[@"colorHex"] = gPBColorHex ?: @"FFFFFF";
        st[@"ping"] = @(now);
        st[@"actionSeq"] = @(gPBActionSeq);
        st[@"lastAction"] = gPBLastAction ?: @"";
        st[@"reason"] = reason ?: @"";

        UIView *ret = gPBReticleView;
        CGFloat winLevel = 0.0;
        if (ret && ret.window) {
            CGRect winR = [ret convertRect:ret.bounds toView:nil];
            st[@"boxX"] = @(winR.origin.x);
            st[@"boxY"] = @(winR.origin.y);
            st[@"boxW"] = @(winR.size.width);
            st[@"boxH"] = @(winR.size.height);
            winLevel = ret.window.windowLevel;
            st[@"pbWindowFrame"] = NSStringFromCGRect(ret.window.frame);
        } else {
            st[@"boxX"] = @0; st[@"boxY"] = @0; st[@"boxW"] = @0; st[@"boxH"] = @0;
        }
        st[@"winLevel"] = @(winLevel);

        BOOL okWrite = PBWritePlistDirect(st, kPBStatePath);
        if (!okWrite) {
            static NSTimeInterval sLastErrLog = 0.0;
            if (now - sLastErrLog > 3.0) {
                sLastErrLog = now;
                PBLog([NSString stringWithFormat:@"[STATE] 写 %@ 失败 errno=%d，尝试 chmod 重试", kPBStatePath, errno]);
            }
            int fd2 = open(kPBStatePath.UTF8String, O_WRONLY | O_CREAT, 0666);
            if (fd2 >= 0) { close(fd2); PBWritePlistDirect(st, kPBStatePath); }
        }
        gPBLastStateWriteAt = now;
        gPBLastHeartbeatAt = now;
        if (notify) CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), kPBStateDarwin, NULL, NULL, YES);

        NSString *sig = [NSString stringWithFormat:@"%d|%d|%d|%.1f|%.1f|%.1f|%.1f|%@|%ld",
                         gPBEditorActive, gPBFontOther, (int)round(gPBWght),
                         [st[@"boxX"] doubleValue], [st[@"boxY"] doubleValue],
                         [st[@"boxW"] doubleValue], [st[@"boxH"] doubleValue],
                         gPBColorHex, (long)gPBActionSeq];
        gPBLastStateSig = sig;
        (void)notify;
    } @catch (__unused NSException *e) {}
}

// 读取 SB 下发的状态（HGHT 与原生框目标底边）
static void PBReadSBState(void) {
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if (now - gPBLastSBStateReadAt < 0.12) return;
    gPBLastSBStateReadAt = now;
    @try {
        NSDictionary *st = PBReadPlistDirect(kSBPBStatePath);
        gPBCachedSBState = st;
    } @catch (__unused NSException *e) { gPBCachedSBState = nil; }
}

// ===================== 主巡检逻辑 =====================
static void PBEditorEvaluate(NSString *why) {
    @try {
        PBReadSBState();
        UIView *rootV = PBFindEditorRootVCView();
        UIViewController *vc = gPBRootVC;
        UIView *ret = rootV ? PBFindTitleReticle(vc) : nil;

        BOOL chainOK = (ret != nil && ret.window != nil && rootV != nil && PBViewChainVisibleInRoot(ret, rootV));
        CGRect winR = chainOK ? [ret convertRect:ret.bounds toView:nil] : CGRectZero;
        CGFloat pw = ret.window ? ret.window.bounds.size.width : 0.0;
        BOOL centerXOK = (winR.origin.x > -30.0 && winR.origin.x < 60.0 &&
                          fabs(CGRectGetMidX(winR) - (pw > 0 ? pw * 0.5 : 160.0)) < 45.0);
        BOOL fullSize = (centerXOK && winR.size.width >= 170.0 && winR.size.width <= 312.0 &&
                         winR.size.height >= 34.0 && winR.size.height <= 560.0 &&
                         winR.origin.y > -20.0 && winR.origin.y < 430.0);
        BOOL winFull = (pw >= 300.0 || pw <= 0.0);
        BOOL rawBoxOK = (chainOK && fullSize && winFull);

        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        BOOL latchedExit = (now < gPBExitLatchUntil);
        BOOL reportActive = (rawBoxOK && !latchedExit);

        if (reportActive) {
            if (!sPBPrevReportedActive) {
                // 新一轮原生时间框编辑进入：清掉上一轮退出动作，重捕字体卡基准
                gPBLastAction = @"";
                gPBEntryFontPS = nil;
                gPBExitLatchUntil = 0.0;
            }
            gPBEditorActive = YES;
            gPBReticleView = ret;
            PBBindEditorButtons(vc);
            PBReadEditorLabelStyle(rootV);
            if (!gPBEntryFontPS) {
                UIFont *f = (UIFont *)PBCallObject(PBFindProminentTimeViewInView(rootV), NSSelectorFromString(@"baseFont"));
                if (f.fontName) gPBEntryFontPS = [[f.fontName componentsSeparatedByString:@"_"] firstObject];
            }

            if (PBFeatureEnabled() && !gPBFontOther) {
                PBHideNativeClocksInEditor(rootV);
                double rb = -1.0;
                if (gPBCachedSBState) {
                    NSNumber *rbo = gPBCachedSBState[@"reticleBottom"];
                    if (rbo && [gPBCachedSBState[@"previewOn"] boolValue]) rb = rbo.doubleValue;
                }
                if (rb > 0.0) {
                    gPBLastReticleBottomWin = rb;
                    PBApplyReticleStretchBottom(rb, YES);
                } else {
                    PBApplyReticleStretchBottom(0.0, NO);
                }
            } else {
                PBRestoreNativeClocks();
                PBApplyReticleStretchBottom(0.0, NO);
            }
        } else {
            static NSTimeInterval sLastDiagLog = 0.0;
            if ((rootV || ret) && now - sLastDiagLog > 1.5) {
                sLastDiagLog = now;
                PBLog([NSString stringWithFormat:@"[DIAG-BOX] 未满足可见时间框条件: rootV=%d ret=%@ win=%@ chainOK=%d winR=%@ pw=%.1f centerOK=%d fullOK=%d latched=%d",
                      rootV != nil, ret ? NSStringFromClass([ret class]) : @"nil", ret.window ? NSStringFromCGRect(ret.window.bounds) : @"nil",
                      chainOK, NSStringFromCGRect(winR), pw, centerXOK, fullSize, latchedExit]);
            }
            if (sPBPrevReportedActive && !latchedExit) {
                // 未经按钮而原生框消失（手势退出/系统切走）：标记 gone，SB 收到 active=NO 即定格当前 HGHT
                gPBLastAction = @"gone";
            }
            gPBEditorActive = NO;
            if (gPBReticleView) {
                PBRestoreReticle(gPBReticleView);
                gPBReticleView = nil;
            }
            PBRestoreNativeClocks();
            gPBLastReticleBottomWin = -1.0;
        }
        sPBPrevReportedActive = reportActive;

        NSString *sig = [NSString stringWithFormat:@"%d|%d|%d|%.1f|%.1f|%.1f|%.1f|%@|%ld",
                         reportActive, gPBFontOther, (int)round(gPBWght),
                         reportActive ? winR.origin.x : 0.0, reportActive ? winR.origin.y : 0.0,
                         reportActive ? winR.size.width : 0.0, reportActive ? winR.size.height : 0.0,
                         gPBColorHex, (long)gPBActionSeq];
        BOOL sigChanged = (gPBLastStateSig.length == 0 || ![sig isEqualToString:gPBLastStateSig]);
        BOOL needHeartbeat = (now - gPBLastHeartbeatAt >= 0.35);

        if (sigChanged || needHeartbeat) {
            PBWriteStateNow(sigChanged, why ?: @"tick");
            gPBLastStateSig = sig;
            static NSTimeInterval sLastInfoLog = 0.0;
            if (reportActive && now - sLastInfoLog > 1.5) {
                sLastInfoLog = now;
                PBLog([NSString stringWithFormat:@"[EDIT] 原生时间框可见 boxWin=%@ winLevel=%.1f wght=%.1f color=%@ fontOther=%d",
                      NSStringFromCGRect(winR), ret.window ? ret.window.windowLevel : 0.0, gPBWght, gPBColorHex, gPBFontOther]);
            }
        }
    } @catch (__unused NSException *e) {
        PBLog([NSString stringWithFormat:@"[EVAL] 异常: %@", e]);
    }
}

// ===================== Hook IMP =====================
static IMP sPBRootDidLoad = NULL, sPBRootWillAppear = NULL, sPBRootDidAppear = NULL;
static IMP sPBRootLayout = NULL, sPBRootDisappear = NULL, sPBRootReticleFrames = NULL;
static IMP sPBStylingCfg = NULL, sPBSetTextColor = NULL;
static IMP sPBTimeViewSetHidden = NULL, sPBTimeViewLayout = NULL;

static void PBScheduleEvalAsync(NSString *why) {
    dispatch_async(dispatch_get_main_queue(), ^{ PBEditorEvaluate(why); });
}

static void PBH_RootDidLoad(id self, SEL _cmd) {
    if (sPBRootDidLoad) ((void (*)(id, SEL))sPBRootDidLoad)(self, _cmd);
    gPBRootVC = (UIViewController *)self;
    PBScheduleEvalAsync(@"root-didload");
}
static void PBH_RootWillAppear(id self, SEL _cmd, BOOL animated) {
    if (sPBRootWillAppear) ((void (*)(id, SEL, BOOL))sPBRootWillAppear)(self, _cmd, animated);
    gPBRootVC = (UIViewController *)self;
    PBScheduleEvalAsync(@"root-willappear");
}
static void PBH_RootDidAppear(id self, SEL _cmd, BOOL animated) {
    if (sPBRootDidAppear) ((void (*)(id, SEL, BOOL))sPBRootDidAppear)(self, _cmd, animated);
    gPBRootVC = (UIViewController *)self;
    PBScheduleEvalAsync(@"root-didappear");
}
static void PBH_RootLayout(id self, SEL _cmd) {
    if (sPBRootLayout) ((void (*)(id, SEL))sPBRootLayout)(self, _cmd);
    if (!gPBRootVC || self == gPBRootVC) {
        gPBRootVC = (UIViewController *)self;
        static NSTimeInterval sLastL = 0.0;
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        if (now - sLastL > 0.15) { sLastL = now; PBEditorEvaluate(@"root-layout"); }
    }
}
static void PBH_RootDisappear(id self, SEL _cmd, BOOL animated) {
    if (sPBRootDisappear) ((void (*)(id, SEL, BOOL))sPBRootDisappear)(self, _cmd, animated);
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *vc = (UIViewController *)self;
        if (vc == gPBRootVC && (!vc.isViewLoaded || !vc.view.window)) PBEditorEvaluate(@"root-disappear");
    });
}
static void PBH_RootReticleFrames(id self, SEL _cmd) {
    if (sPBRootReticleFrames) ((void (*)(id, SEL))sPBRootReticleFrames)(self, _cmd);
    // 系统重排 reticle 后重贴原生框拉伸高度
    if (gPBEditorActive && gPBLastReticleBottomWin > 0.0 && !gPBFontOther) {
        PBApplyReticleStretchBottom(gPBLastReticleBottomWin, YES);
    }
}

static void PBH_StylingFromCfg(id self, SEL _cmd, id cfg, id bundleURL, id role) {
    if (sPBStylingCfg) ((void (*)(id, SEL, id, id, id))sPBStylingCfg)(self, _cmd, cfg, bundleURL, role);
    @try {
        // 只在编辑层时间框上下文时同步样式，避免卡片静态渲染把 SB 预览字重/颜色改乱
        if (gPBEditorActive) {
            PBUpdateStyleFromCfg(cfg, @"pr_setStyling");
            PBWriteStateNow(YES, @"styling-cfg");
        }
    } @catch (__unused NSException *e) {}
}

static void PBH_SetTextColor(id self, SEL _cmd, UIColor *color) {
    if (sPBSetTextColor) ((void (*)(id, SEL, UIColor *))sPBSetTextColor)(self, _cmd, color);
    @try {
        if (gPBEditorActive && color) {
            NSString *hex = PBHexFromColor(color);
            if (hex) {
                gPBColorHex = hex;
                PBWriteStateNow(YES, @"setTextColor");
            }
        }
    } @catch (__unused NSException *e) {}
}

static void PBH_TimeViewSetHidden(id self, SEL _cmd, BOOL hidden) {
    if (sPBTimeViewSetHidden) ((void (*)(id, SEL, BOOL))sPBTimeViewSetHidden)(self, _cmd, hidden);
    if (!hidden && PBShouldSuppressTimeView((UIView *)self)) {
        if (sPBTimeViewSetHidden) ((void (*)(id, SEL, BOOL))sPBTimeViewSetHidden)(self, _cmd, YES);
        else [self setHidden:YES];
        objc_setAssociatedObject(self, kPBWeHidClockKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (!gPBHiddenClocks) gPBHiddenClocks = [NSHashTable weakObjectsHashTable];
        [gPBHiddenClocks addObject:(UIView *)self];
    }
}
static void PBH_TimeViewLayout(id self, SEL _cmd) {
    if (sPBTimeViewLayout) ((void (*)(id, SEL))sPBTimeViewLayout)(self, _cmd);
    if (PBShouldSuppressTimeView((UIView *)self) && ![self isHidden]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(self, @selector(setHidden:), YES);
    }
}

static void PBInstallHooks(void) {
    Class rootCls = NSClassFromString(@"PREditorRootViewController");
    if (rootCls) {
        PBHook(rootCls, @selector(viewDidLoad), (IMP)PBH_RootDidLoad, &sPBRootDidLoad);
        PBHook(rootCls, @selector(viewWillAppear:), (IMP)PBH_RootWillAppear, &sPBRootWillAppear);
        PBHook(rootCls, @selector(viewDidAppear:), (IMP)PBH_RootDidAppear, &sPBRootDidAppear);
        PBHook(rootCls, @selector(viewDidLayoutSubviews), (IMP)PBH_RootLayout, &sPBRootLayout);
        PBHook(rootCls, @selector(viewDidDisappear:), (IMP)PBH_RootDisappear, &sPBRootDisappear);
        PBHook(rootCls, NSSelectorFromString(@"updateReticleViewFrames"), (IMP)PBH_RootReticleFrames, &sPBRootReticleFrames);
    }
    Class pdcCls = NSClassFromString(@"CSProminentDisplayViewController");
    if (pdcCls) {
        PBHook(pdcCls, NSSelectorFromString(@"pr_setStylingFromTitleStyleConfiguration:withExtensionBundleURL:forRole:"), (IMP)PBH_StylingFromCfg, &sPBStylingCfg);
        PBHook(pdcCls, @selector(setTextColor:), (IMP)PBH_SetTextColor, &sPBSetTextColor);
    }
    Class tvCls = NSClassFromString(@"CSProminentTimeView");
    if (tvCls) {
        PBHook(tvCls, @selector(setHidden:), (IMP)PBH_TimeViewSetHidden, &sPBTimeViewSetHidden);
        PBHook(tvCls, @selector(layoutSubviews), (IMP)PBH_TimeViewLayout, &sPBTimeViewLayout);
    }

    gPBHiddenClocks = [NSHashTable weakObjectsHashTable];
    // 初始写一份 active=NO 心跳，让 SB 立即知道 PB 已就位
    PBWriteStateNow(YES, @"init");

    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), (uint64_t)(0.15 * NSEC_PER_SEC), (uint64_t)(0.04 * NSEC_PER_SEC));
    dispatch_source_set_event_handler(timer, ^{ PBEditorEvaluate(@"tick"); });
    dispatch_resume(timer);

    PBLog([NSString stringWithFormat:@"LockTimePB v202 已启动：rootCls=%d retFramesHook=%d pdcCls=%d stylingHook=%d colorHook=%d timeViewCls=%d",
          rootCls != nil, sPBRootReticleFrames != NULL, pdcCls != nil, sPBStylingCfg != NULL, sPBSetTextColor != NULL, tvCls != nil]);
}

__attribute__((constructor))
static void LockTimePB202Constructor(void) {
    @autoreleasepool {
        // 202：bundle id / processName / getprogname 三路任一命中即识别 PosterBoard，避免早期 mainBundle 未就绪误判
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier] ?: @"";
        NSString *pn = [[NSProcessInfo processInfo] processName] ?: @"";
        const char *gp = getprogname();
        NSString *prog = gp ? [NSString stringWithUTF8String:gp] : @"";
        BOOL isPB = ([bid isEqualToString:@"com.apple.PosterBoard"] || [pn isEqualToString:@"PosterBoard"] || [prog isEqualToString:@"PosterBoard"]);
        if (!isPB) return;

        int fd = open("/private/var/tmp/locktime.pb.singleton.lock", O_WRONLY | O_CREAT, 0666);
        if (fd >= 0) {
            fchmod(fd, 0666);
            // 锁文件异常绝不阻断 dylib 初始化（PosterBoard 同一时刻只有一个实例）
            (void)flock(fd, LOCK_EX | LOCK_NB);
        }

        @try {
            Dl_info info;
            NSString *selfPath = @"(unknown)";
            if (dladdr((void *)&LockTimePB202Constructor, &info) && info.dli_fname) selfPath = [NSString stringWithUTF8String:info.dli_fname];
            NSString *mark = [NSString stringWithFormat:@"version=v202\ntime=%@\nproc=%@ bid=%@ prog=%@\npid=%d\nselfPath=%@\n",
                              [NSDate date], pn, bid, prog, getpid(), selfPath];
            PBWriteBytesDirect(kPBCTorPath, [mark dataUsingEncoding:NSUTF8StringEncoding]);
            PBLog([NSString stringWithFormat:@"LockTimePB v202 ctor 执行成功 pid=%d selfPath=%@", getpid(), selfPath]);
        } @catch (__unused NSException *e) {}

        dispatch_async(dispatch_get_main_queue(), ^{
            PBInstallHooks();
        });
    }
}
