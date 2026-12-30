#import "LTNativeStretch.h"
#import <CoreText/CoreText.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>

static LTNProviderBlocks sP;
static void (^sLogBlock)(NSString *) = nil;
static BOOL sInAdjust = NO;
static Class sTVClass = nil;
static Class sSubLabelClasses[32] = {0};
static IMP sSubOrigFontIMP[32] = {0};
static IMP sSubOrigAttrIMP[32] = {0};
static int sSubLabelCount = 0;
static void LTNEnsureConcreteLabelHooks(Class cls);

static void LTNGlassRemoveLabelInternal(UILabel *label);
static void LTNGlassSyncLabelInternal(UILabel *label);
static void LTNGlassRemoveAllIn(UIView *root);

static void LTNLog(NSString *msg) {
    if (sLogBlock) sLogBlock([NSString stringWithFormat:@"[NATIVE-STRETCH] %@", msg]);
}

static inline BOOL LTNEnabledNow(void) {
    if (!sP.enabled) return NO;
    @try { return sP.enabled(); } @catch (__unused NSException *e) { return NO; }
}
static inline CGFloat LTNHGHTNow(void) {
    CGFloat v = 100.0;
    if (sP.hght) { @try { v = sP.hght(); } @catch (__unused NSException *e) {} }
    if (v < 100.0) v = 100.0;
    if (v > 500.0) v = 500.0;
    return v;
}
static inline CGFloat LTNWDTHNow(void) {
    CGFloat v = 100.0;
    if (sP.wdth) { @try { v = sP.wdth(); } @catch (__unused NSException *e) {} }
    return v;
}
static inline CGFloat LTNPointSizeNow(void) {
    if (sP.pointSize) { @try { return sP.pointSize(); } @catch (__unused NSException *e) {} }
    return 0.0;
}
static inline CGFloat LTNWGHTNow(void) {
    CGFloat v = 400.0;
    if (sP.wght) { @try { v = sP.wght(); } @catch (__unused NSException *e) {} }
    return v;
}
static inline CGFloat LTNGlassStrengthNow(void) {
    CGFloat v = 0.65;
    if (sP.glassStrength) { @try { v = sP.glassStrength(); } @catch (__unused NSException *e) {} }
    if (v < 0.0) v = 0.0;
    if (v > 1.0) v = 1.0;
    return v;
}
static inline BOOL LTNGlassOnNow(void) {
    CGFloat st = LTNGlassStrengthNow();
    if (sP.glassEnabled) { @try { if (!sP.glassEnabled()) return NO; } @catch (__unused NSException *e) {} }
    return st > 0.02;
}

// ===================== 关联键 =====================
static const void *kLTNOrigFontKey = &kLTNOrigFontKey;
static const void *kLTNAppliedFontKey = &kLTNAppliedFontKey;
static const void *kLTNOrigFrameKey = &kLTNOrigFrameKey;
static const void *kLTNAppliedFrameKey = &kLTNAppliedFrameKey;
static const void *kLTNGlassViewKey = &kLTNGlassViewKey;
static const void *kLTNGlassColorKey = &kLTNGlassColorKey;
static const void *kLTNGlassCacheKey = &kLTNGlassCacheKey;

// ===================== 字体构造（与真机已验收 BTMakeVariableFont 同参数） =====================
static NSURL *sFontURL = nil;
static NSDictionary *sAxes = nil;
static NSString *sAxs66PSName = nil;
static NSMutableDictionary *sFontCache = nil;

static NSString *LTNTagString(uint32_t tag) {
    char c[5] = { (char)((tag >> 24) & 0xFF), (char)((tag >> 16) & 0xFF), (char)((tag >> 8) & 0xFF), (char)(tag & 0xFF), 0 };
    for (int i = 0; i < 4; i++) if (c[i] < 32 || c[i] > 126) return nil;
    return [NSString stringWithUTF8String:c];
}

static BOOL LTNEnsureFont(void) {
    if (sFontURL && sAxes.count) return YES;
    NSMutableArray *cands = [NSMutableArray arrayWithArray:@[
        @"/var/mobile/LockTime/Fonts/axs66.otf",
        @"/var/jb/Library/MobileSubstrate/DynamicLibraries/axs66.otf",
        @"/var/jb/usr/lib/TweakInject/axs66.otf",
        @"/Library/MobileSubstrate/DynamicLibraries/axs66.otf"
    ]];
    Dl_info info;
    if (dladdr((void *)&LTNEnsureFont, &info) && info.dli_fname) {
        NSString *dir = [[NSString stringWithUTF8String:info.dli_fname] stringByDeletingLastPathComponent];
        if (dir.length) [cands addObject:[dir stringByAppendingPathComponent:@"axs66.otf"]];
    }
    NSURL *url = nil;
    for (NSString *p in cands) {
        if ([[NSFileManager defaultManager] fileExistsAtPath:p]) { url = [NSURL fileURLWithPath:p]; break; }
    }
    if (!url) { LTNLog(@"未找到 axs66.otf"); return NO; }
    CTFontManagerRegisterFontsForURL((__bridge CFURLRef)url, kCTFontManagerScopeProcess, NULL);

    CTFontDescriptorRef desc = CTFontDescriptorCreateWithAttributes(
        (__bridge CFDictionaryRef)@{ (__bridge NSString *)kCTFontURLAttribute: url });
    if (!desc) return NO;
    CTFontRef ct = CTFontCreateWithFontDescriptor(desc, 12.0, NULL);
    CFRelease(desc);
    if (!ct) return NO;
    NSString *psn = CFBridgingRelease(CTFontCopyPostScriptName(ct));
    sAxs66PSName = psn;
    CFArrayRef axes = CTFontCopyVariationAxes(ct);
    CFRelease(ct);
    if (!axes) return NO;
    NSMutableDictionary *map = [NSMutableDictionary dictionary];
    CFIndex n = CFArrayGetCount(axes);
    for (CFIndex i = 0; i < n; i++) {
        CFDictionaryRef ax = (CFDictionaryRef)CFArrayGetValueAtIndex(axes, i);
        NSNumber *ident = (__bridge NSNumber *)CFDictionaryGetValue(ax, kCTFontVariationAxisIdentifierKey);
        uint64_t raw = ident.unsignedLongLongValue;
        NSString *tagStr = LTNTagString((uint32_t)(raw & 0xFFFFFFFFULL));
        if (!tagStr.length) tagStr = LTNTagString((uint32_t)((raw >> 32) & 0xFFFFFFFFULL));
        if (ident && tagStr) map[ident] = @{ @"tag": tagStr };
    }
    CFRelease(axes);
    sAxes = map;
    sFontURL = url;
    LTNLog([NSString stringWithFormat:@"axs66 可变字体已就绪 url=%@ axes=%lu ps=%@", url.path, (unsigned long)map.count, sAxs66PSName ?: @"?"]);
    return YES;
}

static UIFont *LTNMakeFont(CGFloat size, CGFloat hght, CGFloat wdth, CGFloat wght) {
    if (!LTNEnsureFont()) return nil;
    if (size <= 0.0) size = 100.0;
    if (!sFontCache) sFontCache = [NSMutableDictionary dictionary];
    NSString *key = [NSString stringWithFormat:@"%.2f_%.2f_%.2f_%.2f", size, hght, wdth, wght];
    UIFont *cached = sFontCache[key];
    if (cached) return cached;
    if (sFontCache.count > 96) [sFontCache removeAllObjects];

    struct { NSString *tag; CGFloat val; CGFloat mn, mx; } reqs[3] = {
        { @"HGHT", hght, 100.0, 500.0 },
        { @"wdth", wdth, 60.0, 100.0 },
        { @"wght", wght, 1.0, 1000.0 }
    };
    CTFontDescriptorRef desc = CTFontDescriptorCreateWithAttributes(
        (__bridge CFDictionaryRef)@{ (__bridge NSString *)kCTFontURLAttribute: sFontURL });
    if (!desc) return nil;
    for (int i = 0; i < 3; i++) {
        NSNumber *axisId = nil;
        CGFloat mn = reqs[i].mn, mx = reqs[i].mx;
        for (NSNumber *ident in sAxes) {
            if ([[sAxes[ident] objectForKey:@"tag"] isEqualToString:reqs[i].tag]) { axisId = ident; break; }
        }
        if (!axisId) continue;
        // 从真实轴上下限收紧（用 CTFontCopyVariationAxes 里最小最大值的轻量默认范围兜底）
        CGFloat v = reqs[i].val;
        if (v < mn) v = mn;
        if (v > mx) v = mx;
        CTFontDescriptorRef next = CTFontDescriptorCreateCopyWithVariation(desc, (__bridge CFNumberRef)axisId, v);
        CFRelease(desc);
        desc = next;
        if (!desc) break;
    }
    UIFont *font = nil;
    if (desc) {
        font = [UIFont fontWithDescriptor:(__bridge UIFontDescriptor *)desc size:size];
        CFRelease(desc);
    }
    if (font) sFontCache[key] = font;
    return font;
}

static BOOL LTNIsOurFont(UIFont *f) {
    if (!f || !sAxs66PSName.length) return NO;
    return [f.fontName isEqualToString:sAxs66PSName];
}

// 195：从原生字体的可变轴属性读取 wght 轴值（1~1000）。原生字体 weight 变化时原生会改这个轴值。
static CGFloat LTNExtractWghtAxis(UIFont *f) {
    if (!f) return 0.0;
    const uint32_t wghtTag = 0x77676874u; // 'wght'
    @try {
        if (f.fontDescriptor) {
            NSDictionary *va = [f.fontDescriptor.fontAttributes objectForKey:@"UIFontDescriptorVariationAttribute"];
            if ([va isKindOfClass:[NSDictionary class]]) {
                for (id k in va) {
                    BOOL hit = NO;
                    if ([k isKindOfClass:[NSNumber class]]) {
                        if (([k unsignedIntValue] == wghtTag) || (([k unsignedLongLongValue] & 0xFFFFFFFFULL) == wghtTag)) hit = YES;
                    } else if ([k isKindOfClass:[NSString class]]) {
                        if ([(NSString *)k isEqualToString:@"wght"] || [(NSString *)k rangeOfString:@"wght"].location != NSNotFound) hit = YES;
                    }
                    if (hit) {
                        id val = [va objectForKey:k];
                        if ([val respondsToSelector:@selector(doubleValue)]) {
                            CGFloat w = [(NSNumber *)val doubleValue];
                            if (w >= 1.0 && w <= 1000.0) return w;
                        }
                    }
                }
            }
        }
        CTFontRef ct = (__bridge CTFontRef)f;
        CFDictionaryRef vard = CTFontCopyAttribute(ct, kCTFontVariationAttribute);
        if (vard) {
            NSDictionary *nsd = (__bridge NSDictionary *)vard;
            for (id k in nsd) {
                BOOL hit = ([k respondsToSelector:@selector(unsignedIntValue)] && [k unsignedIntValue] == wghtTag);
                if (hit) {
                    id val = nsd[k];
                    if ([val respondsToSelector:@selector(doubleValue)]) {
                        CGFloat w = [val doubleValue];
                        CFRelease(vard);
                        if (w >= 1.0 && w <= 1000.0) return w;
                    }
                }
            }
            CFRelease(vard);
        }
    } @catch (__unused NSException *e) {}
    return 0.0;
}

static CGFloat sForcedWght = -1.0;
void LTNSetForcedWeight(CGFloat w) { sForcedWght = w; }
static UIFont *LTNMappedFont(UIFont *baseF, UIFont *refF) {
    if (!baseF && !refF) return nil;
    CGFloat sz = LTNPointSizeNow();
    if (sz <= 0.0) sz = (refF && refF.pointSize > 1.0) ? refF.pointSize : (baseF ? baseF.pointSize : 100.0);
    CGFloat wght = sForcedWght;
    if (wght < 1.0) wght = LTNExtractWghtAxis(baseF);
    if (wght < 1.0) wght = LTNExtractWghtAxis(refF);
    if (wght < 1.0) wght = LTNWGHTNow();
    if (wght >= 1.0 && wght <= 1000.0 && sP.onNativeWeight) {
        @try { sP.onNativeWeight(wght); } @catch (__unused NSException *e) {}
    }
    UIFont *nf = LTNMakeFont(sz, LTNHGHTNow(), LTNWDTHNow(), wght);
    return nf ?: refF ?: baseF;
}

static IMP sOrigLabelSetFont = NULL;
static IMP sOrigLabelSetAttrText = NULL;
static IMP LTNOrigIMPForLabel(UILabel *l, BOOL attr) {
    if (!l) return NULL;
    Class c = [l class];
    for (int i = 0; i < sSubLabelCount; i++) {
        if (sSubLabelClasses[i] == c) return attr ? sSubOrigAttrIMP[i] : sSubOrigFontIMP[i];
    }
    return NULL;
}
static void LTNCallOrigSetFont(UILabel *l, UIFont *f) {
    IMP sub = LTNOrigIMPForLabel(l, NO);
    if (sub) { ((void (*)(id, SEL, UIFont *))sub)(l, @selector(setFont:), f); return; }
    if (sOrigLabelSetFont) ((void (*)(id, SEL, UIFont *))sOrigLabelSetFont)(l, @selector(setFont:), f);
}
static void LTNCallOrigSetAttr(UILabel *l, NSAttributedString *a) {
    IMP sub = LTNOrigIMPForLabel(l, YES);
    if (sub) { ((void (*)(id, SEL, NSAttributedString *))sub)(l, @selector(setAttributedText:), a); return; }
    if (sOrigLabelSetAttrText) ((void (*)(id, SEL, NSAttributedString *))sOrigLabelSetAttrText)(l, @selector(setAttributedText:), a);
}

static CGFloat LTNMeasureInk(UIFont *font, CGFloat *outMinY, CGFloat *outMaxY, NSString *sample) {
    if (outMinY) *outMinY = 0;
    if (outMaxY) *outMaxY = 0;
    if (!font) return 0;
    if (!sample.length) sample = @"10:88";
    CTFontRef ct = (__bridge CTFontRef)font;
    NSUInteger len = MIN((NSUInteger)16, sample.length);
    unichar chars[16]; CGGlyph glyphs[16];
    [sample getCharacters:chars range:NSMakeRange(0, len)];
    if (!CTFontGetGlyphsForCharacters(ct, chars, glyphs, len)) return 0;
    CGRect rects[16];
    CTFontGetBoundingRectsForGlyphs(ct, kCTFontOrientationHorizontal, glyphs, rects, len);
    CGFloat minY = CGFLOAT_MAX, maxY = -CGFLOAT_MAX;
    for (NSUInteger i = 0; i < len; i++) {
        if (rects[i].size.height <= 0) continue;
        minY = MIN(minY, CGRectGetMinY(rects[i]));
        maxY = MAX(maxY, CGRectGetMaxY(rects[i]));
    }
    if (minY == CGFLOAT_MAX) return 0;
    if (outMinY) *outMinY = minY;
    if (outMaxY) *outMaxY = maxY;
    return maxY - minY;
}

static NSString *LTNLabelText(UILabel *l) {
    if (l.text.length) return l.text;
    if (l.attributedText.string.length) return l.attributedText.string;
    return @"10:88";
}

// 判断 UIView 是否位于 CSProminentTimeView 内（最多向上走 8 层，命中已缓存的 Class 指针极快）
static BOOL LTNInTimeView(id obj, UIView **outTV) {
    if (![obj isKindOfClass:[UIView class]]) return NO;
    UIView *v = (UIView *)obj;
    if (!sTVClass) sTVClass = NSClassFromString(@"CSProminentTimeView");
    Class tvCls = sTVClass;
    for (int i = 0; v && i < 10; i++) {
        if ((tvCls && ([v class] == tvCls || [v isKindOfClass:tvCls])) ||
            ([NSStringFromClass([v class]) isEqualToString:@"CSProminentTimeView"])) {
            if (outTV) *outTV = v;
            return YES;
        }
        v = v.superview;
    }
    return NO;
}

// ===================== 原生 label 排版基线与墨顶补偿 =====================
static UILabel *sProto = nil;
static CGFloat LTNInkTopOffsetInLabel(CGSize boundsSize, UILabel *srcLabel, UIFont *font) {
    if (!sProto) {
        sProto = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 300, 600)];
        sProto.numberOfLines = 1;
    }
    sProto.textAlignment = srcLabel.textAlignment;
    sProto.attributedText = [[NSAttributedString alloc] initWithString:LTNLabelText(srcLabel)
        attributes:@{ NSFontAttributeName: font, NSForegroundColorAttributeName: UIColor.whiteColor }];
    CGRect r = [sProto textRectForBounds:CGRectMake(0, 0, boundsSize.width, boundsSize.height) limitedToNumberOfLines:1];
    CGFloat baseline = CGRectGetMinY(r) + CTFontGetAscent((__bridge CTFontRef)font);
    CGFloat mn = 0, mx = 0;
    LTNMeasureInk(font, &mn, &mx, LTNLabelText(srcLabel));
    if (mx <= 0.0) mx = font.ascender;
    return baseline - mx; // 字形墨顶相对 label 顶部的向下偏移
}

static CGRect LTNNativeFrameOfLabel(UILabel *lbl) {
    CGRect cur = lbl.frame;
    NSValue *appliedVal = objc_getAssociatedObject(lbl, kLTNAppliedFrameKey);
    NSValue *origVal = objc_getAssociatedObject(lbl, kLTNOrigFrameKey);
    if (appliedVal && origVal && CGRectEqualToRect(cur, appliedVal.CGRectValue)) {
        return origVal.CGRectValue; // 当前值是我们上次改过的 frame，读回缓存原生 frame 防漂移
    }
    if (origVal) {
        CGRect o = origVal.CGRectValue;
        // 若当前只是 origin.y 被我们平移过但尺寸/x 相同，也沿用缓存原生 frame 防叠加
        if (fabs(cur.origin.x - o.origin.x) < 0.01 && fabs(cur.size.width - o.size.width) < 0.01 && fabs(cur.size.height - o.size.height) < 0.01) {
            return o;
        }
    }
    objc_setAssociatedObject(lbl, kLTNOrigFrameKey, [NSValue valueWithCGRect:cur], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return cur;
}

static BOOL LTNClassHasDirectMethod(Class cls, SEL sel) {
    if (!cls) return NO;
    unsigned int cnt = 0;
    Method *ms = class_copyMethodList(cls, &cnt);
    BOOL found = NO;
    for (unsigned int i = 0; i < cnt; i++) {
        if (method_getName(ms[i]) == sel) { found = YES; break; }
    }
    if (ms) free(ms);
    return found;
}

static void LTNApplyLabelGeometry(UILabel *lbl, UIFont *origF, UIFont *newF) {
    CGRect origR = LTNNativeFrameOfLabel(lbl);
    if (origR.size.width <= 1.0 || origR.size.height <= 1.0) return;
    CGFloat off0 = LTNInkTopOffsetInLabel(origR.size, lbl, origF);
    CGFloat off1 = LTNInkTopOffsetInLabel(origR.size, lbl, newF);
    CGRect nf = origR;
    nf.origin.y = round((origR.origin.y + off0 - off1) * 100.0) / 100.0;
    sInAdjust = YES;
    lbl.frame = nf;
    sInAdjust = NO;
    lbl.clipsToBounds = NO;
    objc_setAssociatedObject(lbl, kLTNAppliedFrameKey, [NSValue valueWithCGRect:nf], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// ===================== 液态玻璃材质层（CABackdropLayer 模糊 + 原生 label 字形 mask） =====================
@interface LTNGlassView : UIView
@property (nonatomic, weak) UILabel *sourceLabel;
@property (nonatomic, strong) CALayer *blurLayer;
@property (nonatomic, strong) CALayer *glyphMaskLayer;
@property (nonatomic, strong) CAGradientLayer *tintLayer;
@property (nonatomic, strong) CAGradientLayer *sheenLayer;
@property (nonatomic, assign) CGFloat strength;
@property (nonatomic, assign) CGFloat lastBlurRadius;
- (void)refreshForLabel:(UILabel *)label;
- (void)applyStyle;
@end

@interface LTNGlassMaskCache : NSObject
@property (nonatomic, copy) NSString *text;
@property (nonatomic, strong) UIFont *font;
@property (nonatomic, assign) CGSize size;
@property (nonatomic, assign) CGRect textRect;
@property (nonatomic, strong) UIImage *image;
@end
@implementation LTNGlassMaskCache @end

static UIImage *LTNGlassMaskImage(UILabel *label, CGRect glassRect) {
    if (!label || CGRectIsEmpty(glassRect)) return nil;
    NSString *text = LTNLabelText(label);
    UIFont *font = label.font ?: [UIFont systemFontOfSize:100 weight:UIFontWeightSemibold];
    CGRect trLocal = [label textRectForBounds:label.bounds limitedToNumberOfLines:1];
    if (CGRectIsEmpty(trLocal)) return nil;
    CGSize size = glassRect.size;
    CGRect textRect = CGRectMake(trLocal.origin.x - glassRect.origin.x, trLocal.origin.y - glassRect.origin.y, trLocal.size.width, trLocal.size.height);

    LTNGlassMaskCache *cache = objc_getAssociatedObject(label, kLTNGlassCacheKey);
    if (!cache) { cache = [[LTNGlassMaskCache alloc] init]; objc_setAssociatedObject(label, kLTNGlassCacheKey, cache, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
    if (cache.image && [cache.text isEqualToString:text] && cache.font == font &&
        CGSizeEqualToSize(cache.size, size) && CGRectEqualToRect(cache.textRect, textRect)) {
        return cache.image;
    }

    CGFloat scale = [UIScreen mainScreen].scale ?: 1.0;
    UIGraphicsBeginImageContextWithOptions(size, NO, scale);
    NSMutableParagraphStyle *ps = [[NSMutableParagraphStyle alloc] init];
    ps.alignment = label.textAlignment;
    [text drawInRect:textRect withAttributes:@{
        NSFontAttributeName: font,
        NSForegroundColorAttributeName: UIColor.whiteColor,
        NSParagraphStyleAttributeName: ps
    }];
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    if (img) {
        cache.text = text; cache.font = font; cache.size = size; cache.textRect = textRect; cache.image = img;
    }
    return img;
}

static id LTNGaussianFilter(CGFloat radius) {
    if (radius <= 0.0) return nil;
    Class fc = NSClassFromString(@"CAFilter");
    if (!fc || ![fc respondsToSelector:NSSelectorFromString(@"filterWithType:")]) return nil;
    id filter = ((id (*)(Class, SEL, NSString *))objc_msgSend)(fc, NSSelectorFromString(@"filterWithType:"), @"gaussianBlur");
    if (!filter) return nil;
    @try { [filter setValue:@(radius) forKey:@"inputRadius"]; [filter setValue:@YES forKey:@"inputNormalizeEdges"]; }
    @catch (__unused NSException *e) { return nil; }
    return filter;
}

@implementation LTNGlassView
+ (Class)layerClass { return NSClassFromString(@"CABackdropLayer") ?: [CALayer class]; }
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.userInteractionEnabled = NO;
    self.backgroundColor = UIColor.clearColor;
    self.opaque = NO;
    self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _lastBlurRadius = -1.0;
    _glyphMaskLayer = [CALayer layer];
    _glyphMaskLayer.contentsGravity = kCAGravityCenter;
    self.layer.mask = _glyphMaskLayer;
    _tintLayer = [CAGradientLayer layer];
    _tintLayer.startPoint = CGPointMake(0, 0); _tintLayer.endPoint = CGPointMake(0, 1);
    [self.layer addSublayer:_tintLayer];
    _sheenLayer = [CAGradientLayer layer];
    _sheenLayer.startPoint = CGPointMake(0, 0); _sheenLayer.endPoint = CGPointMake(1, 1);
    [self.layer addSublayer:_sheenLayer];

    Class bc = NSClassFromString(@"CABackdropLayer");
    if (bc) {
        _blurLayer = [bc layer];
        _blurLayer.backgroundColor = UIColor.clearColor.CGColor;
        _blurLayer.masksToBounds = YES;
        @try {
            [_blurLayer setValue:@NO forKey:@"layerUsesCoreImageFilters"];
            [_blurLayer setValue:@YES forKey:@"windowServerAware"];
            [_blurLayer setValue:[NSString stringWithFormat:@"com.xiaoyu.locktime.glass.%p.blur", self] forKey:@"groupName"];
            [_blurLayer setValue:@"com.xiaoyu.locktime" forKey:@"groupNamespace"];
            [_blurLayer setValue:@YES forKey:@"ignoresScreenClip"];
            [_blurLayer setValue:@0.5 forKey:@"scale"];
        } @catch (__unused NSException *e) { _blurLayer = nil; }
        if (_blurLayer) [self.layer insertSublayer:_blurLayer atIndex:0];
    }
    return self;
}
- (void)setStrength:(CGFloat)strength { _strength = MAX(0.0, MIN(1.0, strength)); [self applyStyle]; }
- (void)applyStyle {
    CGFloat s = _strength;
    if (s <= 0.02) { self.hidden = YES; return; }
    self.hidden = NO;
    UIColor *source = objc_getAssociatedObject(self.sourceLabel, kLTNGlassColorKey);
    if (![source isKindOfClass:[UIColor class]]) source = UIColor.whiteColor;
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    _tintLayer.colors = @[
        (id)[source colorWithAlphaComponent:(0.10 + 0.16 * s)].CGColor,
        (id)[source colorWithAlphaComponent:(0.035 + 0.055 * s)].CGColor
    ];
    _tintLayer.locations = @[@0.0, @1.0];
    _sheenLayer.colors = @[
        (id)[UIColor colorWithWhite:1 alpha:(0.10 + 0.20 * s)].CGColor,
        (id)[UIColor colorWithWhite:1 alpha:0.0].CGColor,
        (id)[UIColor colorWithWhite:1 alpha:(0.04 + 0.08 * s)].CGColor
    ];
    _sheenLayer.locations = @[@0.0, @0.48, @1.0];
    CGFloat radius = 3.0 + 15.0 * s;
    if (_blurLayer && fabs(radius - _lastBlurRadius) > 0.3) {
        id blur = LTNGaussianFilter(radius);
        if (blur) { _blurLayer.filters = @[blur]; _lastBlurRadius = radius; }
    }
    [CATransaction commit];
}
- (void)layoutSubviews {
    [super layoutSubviews];
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    _blurLayer.frame = self.bounds; _tintLayer.frame = self.bounds; _sheenLayer.frame = self.bounds; _glyphMaskLayer.frame = self.bounds;
    [CATransaction commit];
}
- (void)refreshForLabel:(UILabel *)label {
    if (!label) return;
    UIImage *img = LTNGlassMaskImage(label, self.frame);
    if (!img) { self.hidden = YES; return; }
    self.hidden = NO;
    self.sourceLabel = label;
    self.backgroundColor = UIColor.clearColor;
    _glyphMaskLayer.contentsGravity = kCAGravityResize;
    _glyphMaskLayer.frame = self.bounds;
    _glyphMaskLayer.contentsScale = img.scale;
    _glyphMaskLayer.contents = (__bridge id)img.CGImage;
    [self applyStyle];
}
@end

static CGRect LTNGlassRectInLabel(UILabel *label) {
    CGRect tr = [label textRectForBounds:label.bounds limitedToNumberOfLines:1];
    if (tr.size.width < 2.0 || tr.size.height < 2.0) tr = label.bounds;
    return CGRectInset(CGRectUnion(tr, label.bounds), -6.0, -6.0);
}

static void __attribute__((unused)) LTNGlassSyncLabelInternal(UILabel *label) {
    if (!label) return;
    if (!LTNGlassOnNow()) {
        LTNGlassRemoveLabelInternal(label);
        return;
    }
    if (label.hidden || label.bounds.size.width <= 1.0 || label.bounds.size.height <= 1.0) return;

    CGRect gRect = LTNGlassRectInLabel(label);
    // 先备好玻璃层与字形 mask，确认 mask 有效后再把原生文字设透明，杜绝“玻璃未出字先消失”
    LTNGlassView *glass = objc_getAssociatedObject(label, kLTNGlassViewKey);
    if (!glass) {
        glass = [[LTNGlassView alloc] initWithFrame:gRect];
        objc_setAssociatedObject(label, kLTNGlassViewKey, glass, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [label addSubview:glass];
    }
    glass.frame = gRect;
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    glass.layer.mask.frame = glass.bounds;
    [CATransaction commit];
    [glass refreshForLabel:label];
    if (glass.hidden) return;

    UIColor *cur = label.textColor;
    if (cur && ![cur isEqual:UIColor.clearColor]) {
        objc_setAssociatedObject(label, kLTNGlassColorKey, cur, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    sInAdjust = YES;
    label.textColor = UIColor.clearColor;
    sInAdjust = NO;
}

static void LTNGlassRemoveLabelInternal(UILabel *label) {
    if (!label) return;
    LTNGlassView *glass = objc_getAssociatedObject(label, kLTNGlassViewKey);
    if (glass) { [glass removeFromSuperview]; objc_setAssociatedObject(label, kLTNGlassViewKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
    UIColor *orig = objc_getAssociatedObject(label, kLTNGlassColorKey);
    if ([orig isKindOfClass:[UIColor class]] && (!label.textColor || [label.textColor isEqual:UIColor.clearColor])) {
        sInAdjust = YES;
        label.textColor = orig;
        sInAdjust = NO;
    }
}

void LTNGlassSyncOnTimeView(UIView *tv) {
    // 195：按用户要求“用原生颜色修改”，不再隐藏原生文字叠玻璃层，原生 textColor 直接绘制
    if (!tv) return;
    LTNGlassRemoveAllIn(tv);
}

// ===================== 应用到原生时间视图 / 恢复 =====================
static UIFont *LTNOrigFontForLabel(UILabel *lbl) {
    UIFont *origF = objc_getAssociatedObject(lbl, kLTNOrigFontKey);
    if ([origF isKindOfClass:[UIFont class]] && !LTNIsOurFont(origF)) return origF;
    UIFont *cf = lbl.font;
    if ([cf isKindOfClass:[UIFont class]] && !LTNIsOurFont(cf)) return cf;
    return [UIFont systemFontOfSize:100.0 weight:UIFontWeightSemibold];
}

void LTNApplyToTimeView(UIView *tv) {
    if (!tv || !LTNEnabledNow()) return;
    @try {
        tv.clipsToBounds = NO;
        // 原生容器链上打开裁剪，避免长字形超出原生行盒时被系统容器裁切
        int clipDepth = 0;
        for (UIView *v = tv.superview; v && clipDepth < 4; v = v.superview, clipDepth++) {
            NSString *cn = NSStringFromClass([v class]) ?: @"";
            if ([cn containsString:@"Prominent"] || [cn containsString:@"CoverSheet"] || [cn containsString:@"LockScreenDate"]) {
                v.clipsToBounds = NO;
            } else break;
        }
        CGFloat hght = LTNHGHTNow(), wdth = LTNWDTHNow();
        NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:tv];
        NSMutableArray<UILabel *> *labels = [NSMutableArray array];
        while (stack.count) {
            UIView *v = stack.lastObject; [stack removeLastObject];
            if ([v isKindOfClass:[UILabel class]]) {
                UILabel *l = (UILabel *)v;
                if (l.bounds.size.width > 1.0) [labels addObject:l];
            }
            for (UIView *sub in v.subviews) [stack addObject:sub];
        }
        BOOL prevAdjAll = sInAdjust; sInAdjust = YES;
        for (UILabel *l in labels) {
            LTNEnsureConcreteLabelHooks([l class]);
            UIFont *origF = LTNOrigFontForLabel(l);
            objc_setAssociatedObject(l, kLTNOrigFontKey, origF, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            CGFloat sz = LTNPointSizeNow();
            if (sz <= 0.0) sz = origF.pointSize;
            UIFont *newF = LTNMappedFont(origF, origF);
            if (!newF) continue;
            if (![l.font isEqual:newF]) {
                objc_setAssociatedObject(l, kLTNAppliedFontKey, newF, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                LTNCallOrigSetFont(l, newF);
            }
            LTNApplyLabelGeometry(l, origF, newF);
        }
        sInAdjust = prevAdjAll;
        LTNGlassSyncOnTimeView(tv);
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        static NSTimeInterval sLastLTNApplyLog = 0.0;
        if (labels.count > 0 && (now - sLastLTNApplyLog > 3.0 || !objc_getAssociatedObject(tv, kLTNGlassCacheKey))) {
            sLastLTNApplyLog = now;
            UILabel *l0 = labels[0];
            UIFont *of = LTNOrigFontForLabel(l0);
            UIFont *af = l0.font;
            CGFloat mn0 = 0, mx0 = 0, mn1 = 0, mx1 = 0;
            LTNMeasureInk(of, &mn0, &mx0, LTNLabelText(l0));
            LTNMeasureInk(af, &mn1, &mx1, LTNLabelText(l0));
            NSString *txt = LTNLabelText(l0);
            if (txt.length > 16) txt = [txt substringToIndex:16];
            LTNLog([NSString stringWithFormat:@"apply tv=%@ labels=%lu l0=%@ text=%@ origF=%@/%.1f inkH=%.1f -> newF=%@/%.1f inkH=%.1f HGHT=%.0f frame=%@",
                    NSStringFromClass([tv class]), (unsigned long)labels.count, NSStringFromClass([l0 class]), txt,
                    of.fontName ?: @"?", of.pointSize, mx0 - mn0,
                    af.fontName ?: @"?", af.pointSize, mx1 - mn1, hght, NSStringFromCGRect(l0.frame)]);
        }
    } @catch (__unused NSException *e) { sInAdjust = NO; }
}

void LTNRestoreTimeView(UIView *tv) {
    if (!tv) return;
    @try {
        NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:tv];
        sInAdjust = YES;
        while (stack.count) {
            UIView *v = stack.lastObject; [stack removeLastObject];
            if ([v isKindOfClass:[UILabel class]]) {
                UILabel *l = (UILabel *)v;
                UIFont *origF = objc_getAssociatedObject(l, kLTNOrigFontKey);
                if ([origF isKindOfClass:[UIFont class]] && !LTNIsOurFont(origF)) LTNCallOrigSetFont(l, origF);
                NSValue *origRV = objc_getAssociatedObject(l, kLTNOrigFrameKey);
                if ([origRV isKindOfClass:[NSValue class]]) l.frame = origRV.CGRectValue;
                objc_setAssociatedObject(l, kLTNAppliedFontKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                objc_setAssociatedObject(l, kLTNAppliedFrameKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                objc_setAssociatedObject(l, kLTNOrigFrameKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            for (UIView *sub in v.subviews) [stack addObject:sub];
        }
        sInAdjust = NO;
        LTNGlassRemoveAllIn(tv);
    } @catch (__unused NSException *e) { sInAdjust = NO; }
}

static void LTNGlassRemoveAllIn(UIView *root) {
    if (!root) return;
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:root];
    while (stack.count) {
        UIView *v = stack.lastObject; [stack removeLastObject];
        if ([v isKindOfClass:[UILabel class]]) LTNGlassRemoveLabelInternal((UILabel *)v);
        for (UIView *sub in v.subviews) [stack addObject:sub];
    }
}

void LTNRestoreTimeViewsInView(UIView *root) {
    if (!root) return;
    if (LTNInTimeView(root, NULL) || NSStringFromClass([root class]).length) {
        if (sTVClass && ([root class] == sTVClass || [root isKindOfClass:sTVClass])) { LTNRestoreTimeView(root); return; }
    }
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:root];
    while (stack.count) {
        UIView *v = stack.lastObject; [stack removeLastObject];
        if ((sTVClass && ([v class] == sTVClass || [v isKindOfClass:sTVClass])) || [NSStringFromClass([v class]) isEqualToString:@"CSProminentTimeView"]) {
            LTNRestoreTimeView(v);
            continue;
        }
        for (UIView *sub in v.subviews) [stack addObject:sub];
    }
}

CGRect LTNInkRectInWindowForTimeView(UIView *tv) {
    if (!tv) return CGRectZero;
    CGRect uni = CGRectZero;
    BOOL have = NO;
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:tv];
    while (stack.count) {
        UIView *v = stack.lastObject; [stack removeLastObject];
        if ([v isKindOfClass:[UILabel class]]) {
            UILabel *l = (UILabel *)v;
            if (l.hidden || l.bounds.size.width <= 1.0) continue;
            NSString *str = LTNLabelText(l);
            UIFont *f = l.font;
            if (!f) continue;
            CGRect tr = [l textRectForBounds:l.bounds limitedToNumberOfLines:1];
            CGFloat baseline = CGRectGetMinY(tr) + CTFontGetAscent((__bridge CTFontRef)f);
            CGFloat mn = 0, mx = 0;
            LTNMeasureInk(f, &mn, &mx, str);
            if (mx <= 0) mx = f.capHeight;
            NSDictionary *attrs = @{ NSFontAttributeName: f };
            CGSize tsize = [str sizeWithAttributes:attrs];
            CGFloat tw = MIN(l.bounds.size.width, tsize.width > 1.0 ? tsize.width : l.bounds.size.width * 0.8);
            CGFloat tx = (l.bounds.size.width - tw) * 0.5;
            if (l.textAlignment == NSTextAlignmentLeft) tx = 0;
            else if (l.textAlignment == NSTextAlignmentRight) tx = l.bounds.size.width - tw;
            CGRect localInk = CGRectMake(tx, baseline - mx, tw, MAX(4.0, mx - mn));
            CGRect winR = [l convertRect:localInk toView:nil];
            if (winR.size.height > 2.0) {
                uni = have ? CGRectUnion(uni, winR) : winR;
                have = YES;
            }
        }
        for (UIView *sub in v.subviews) [stack addObject:sub];
    }
    return uni;
}

// ===================== UILabel / CSProminentTimeView 原生 hook =====================
static IMP sOrigLabelSetFrame = NULL;
static IMP sOrigLabelSetTextColor = NULL;
static IMP sOrigTVLayout = NULL;
static IMP sOrigTVUpdateStr = NULL;

static void LTH_UILabelSetFont(id self, SEL _cmd, UIFont *font) {
    if (sInAdjust) {
        // 已被本模块/子类 setFont: 包裹后的直接放行：必须走 UILabel 基类原始 IMP（子类内部 [super setFont:] 落到这里）
        if (sOrigLabelSetFont) ((void (*)(id, SEL, UIFont *))sOrigLabelSetFont)(self, _cmd, font);
        return;
    }
    if (!font || !LTNInTimeView(self, NULL) || !LTNEnabledNow()) {
        if (objc_getAssociatedObject(self, kLTNAppliedFontKey) && !LTNInTimeView(self, NULL)) {
            // 不在时间视图内不恢复，仅原样放行
        }
        sInAdjust = YES;
        LTNCallOrigSetFont((UILabel *)self, font);
        sInAdjust = NO;
        return;
    }
    LTNEnsureConcreteLabelHooks([self class]);
    UILabel *lbl = (UILabel *)self;
    UIFont *origF = font;
    if (LTNIsOurFont(font)) origF = LTNOrigFontForLabel(lbl);
    else objc_setAssociatedObject(lbl, kLTNOrigFontKey, font, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    UIFont *newF = LTNMappedFont(origF, origF) ?: origF;
    objc_setAssociatedObject(lbl, kLTNAppliedFontKey, newF, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    BOOL prevAdj = sInAdjust; sInAdjust = YES;
    LTNCallOrigSetFont(lbl, newF);
    sInAdjust = prevAdj;
    LTNApplyLabelGeometry(lbl, origF, newF);
}

static void LTH_UILabelSetAttrText(id self, SEL _cmd, NSAttributedString *attr) {
    if (sInAdjust) {
        if (sOrigLabelSetAttrText) ((void (*)(id, SEL, NSAttributedString *))sOrigLabelSetAttrText)(self, _cmd, attr);
        return;
    }
    if (!attr || !LTNInTimeView(self, NULL) || !LTNEnabledNow()) {
        sInAdjust = YES;
        LTNCallOrigSetAttr((UILabel *)self, attr);
        sInAdjust = NO;
        return;
    }
    LTNEnsureConcreteLabelHooks([self class]);
    UILabel *lbl = (UILabel *)self;
    __block UIFont *origF = nil;
    [attr enumerateAttribute:NSFontAttributeName inRange:NSMakeRange(0, attr.length) options:0 usingBlock:^(id val, NSRange r, BOOL *stop) {
        if ([val isKindOfClass:[UIFont class]]) {
            UIFont *f = (UIFont *)val;
            if (!LTNIsOurFont(f)) { origF = f; *stop = YES; }
        }
    }];
    if (!origF) origF = LTNOrigFontForLabel(lbl);
    objc_setAssociatedObject(lbl, kLTNOrigFontKey, origF, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    UIFont *newF = LTNMappedFont(origF, origF) ?: origF;
    objc_setAssociatedObject(lbl, kLTNAppliedFontKey, newF, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    NSMutableAttributedString *m = [attr mutableCopy];
    [m addAttribute:NSFontAttributeName value:newF range:NSMakeRange(0, m.length)];
    BOOL prevAdj = sInAdjust; sInAdjust = YES;
    LTNCallOrigSetAttr(lbl, m);
    sInAdjust = prevAdj;
    LTNApplyLabelGeometry(lbl, origF, newF);
}

static void LTNEnsureConcreteLabelHooks(Class cls) {
    if (!cls || cls == [UILabel class]) return;
    for (int i = 0; i < sSubLabelCount; i++) if (sSubLabelClasses[i] == cls) return;
    if (sSubLabelCount >= 32) return;
    int idx = sSubLabelCount++;
    sSubLabelClasses[idx] = cls;
    sSubOrigFontIMP[idx] = NULL;
    sSubOrigAttrIMP[idx] = NULL;
    // 195：保存子类自己的原始 IMP（_UIAnimatingLabel 的 setFont:/setAttributedText:），调用时链式调用原实现
    if (LTNClassHasDirectMethod(cls, @selector(setFont:))) {
        Method m = class_getInstanceMethod(cls, @selector(setFont:));
        IMP cur = m ? method_getImplementation(m) : NULL;
        if (cur && cur != (IMP)LTH_UILabelSetFont) {
            sSubOrigFontIMP[idx] = cur;
            method_setImplementation(m, (IMP)LTH_UILabelSetFont);
        }
    }
    if (LTNClassHasDirectMethod(cls, @selector(setAttributedText:))) {
        Method m = class_getInstanceMethod(cls, @selector(setAttributedText:));
        IMP cur = m ? method_getImplementation(m) : NULL;
        if (cur && cur != (IMP)LTH_UILabelSetAttrText) {
            sSubOrigAttrIMP[idx] = cur;
            method_setImplementation(m, (IMP)LTH_UILabelSetAttrText);
        }
    }
}

static void LTH_UILabelSetFrame(id self, SEL _cmd, CGRect rect) {
    if (sInAdjust || !LTNEnabledNow() || rect.size.width <= 1.0 || rect.size.height <= 1.0 || !LTNInTimeView(self, NULL)) {
        if (sOrigLabelSetFrame) ((void (*)(id, SEL, CGRect))sOrigLabelSetFrame)(self, _cmd, rect);
        return;
    }
    UILabel *lbl = (UILabel *)self;
    NSValue *appliedV = objc_getAssociatedObject(lbl, kLTNAppliedFrameKey);
    if (appliedV && CGRectEqualToRect(rect, appliedV.CGRectValue)) {
        if (sOrigLabelSetFrame) ((void (*)(id, SEL, CGRect))sOrigLabelSetFrame)(self, _cmd, rect);
        return;
    }
    objc_setAssociatedObject(lbl, kLTNOrigFrameKey, [NSValue valueWithCGRect:rect], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    UIFont *origF = LTNOrigFontForLabel(lbl);
    CGFloat fSz2 = LTNPointSizeNow(); if (fSz2 <= 0.0) fSz2 = origF.pointSize;
    (void)fSz2;
    UIFont *newF = LTNMappedFont(origF, origF) ?: origF;
    CGFloat off0 = LTNInkTopOffsetInLabel(rect.size, lbl, origF);
    CGFloat off1 = LTNInkTopOffsetInLabel(rect.size, lbl, newF);
    CGRect nf = rect;
    nf.origin.y = round((rect.origin.y + off0 - off1) * 100.0) / 100.0;
    if (sOrigLabelSetFrame) ((void (*)(id, SEL, CGRect))sOrigLabelSetFrame)(self, _cmd, nf);
    objc_setAssociatedObject(lbl, kLTNAppliedFrameKey, [NSValue valueWithCGRect:nf], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void LTH_UILabelSetTextColor(id self, SEL _cmd, UIColor *color) {
    // 195：原生颜色完全走系统原生 textColor，不拦截、不改透明
    if (color && ![color isEqual:UIColor.clearColor]) objc_setAssociatedObject(self, kLTNGlassColorKey, color, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (sOrigLabelSetTextColor) ((void (*)(id, SEL, UIColor *))sOrigLabelSetTextColor)(self, _cmd, color);
}

static void LTH_TVLayoutSubviews(id self, SEL _cmd) {
    if (sOrigTVLayout) ((void (*)(id, SEL))sOrigTVLayout)(self, _cmd);
    if (LTNEnabledNow()) LTNApplyToTimeView((UIView *)self);
}

static void LTH_TVUpdateTimeString(id self, SEL _cmd) {
    if (sOrigTVUpdateStr) ((void (*)(id, SEL))sOrigTVUpdateStr)(self, _cmd);
    if (LTNEnabledNow()) LTNApplyToTimeView((UIView *)self);
}
static IMP sOrigTVSetPrimaryFont = NULL;
static void LTH_TVSetPrimaryFont(id self, SEL _cmd, UIFont *font) {
    if (font && !LTNIsOurFont(font) && LTNEnabledNow()) {
        UIFont *nf = LTNMappedFont(font, font);
        if (nf) font = nf;
    }
    if (sOrigTVSetPrimaryFont) ((void (*)(id, SEL, UIFont *))sOrigTVSetPrimaryFont)(self, _cmd, font);
}
static IMP sOrigTVProminentFont = NULL;
static id LTH_TVProminentFontFromBase(id self, SEL _cmd, id baseFont, BOOL light, BOOL land) {
    id origF = sOrigTVProminentFont ? ((id (*)(id, SEL, id, BOOL, BOOL))sOrigTVProminentFont)(self, _cmd, baseFont, light, land) : nil;
    if (LTNEnabledNow() && [baseFont isKindOfClass:[UIFont class]]) {
        if (LTNIsOurFont(origF)) return origF;
        UIFont *nf = LTNMappedFont((UIFont *)baseFont, [origF isKindOfClass:[UIFont class]] ? (UIFont *)origF : nil);
        if (nf) return nf;
    }
    return origF;
}

void LTNSetProviders(LTNProviderBlocks providers, void (^logBlock)(NSString *)) {
    sP = providers;
    sLogBlock = [logBlock copy];
}

void LTNInstallHooks(void) {
    Class lblCls = [UILabel class];
    if (lblCls) {
        LTNRuntimeHook(lblCls, @selector(setFont:), (IMP)LTH_UILabelSetFont, &sOrigLabelSetFont);
        LTNRuntimeHook(lblCls, @selector(setAttributedText:), (IMP)LTH_UILabelSetAttrText, &sOrigLabelSetAttrText);
        LTNRuntimeHook(lblCls, @selector(setFrame:), (IMP)LTH_UILabelSetFrame, &sOrigLabelSetFrame);
        LTNRuntimeHook(lblCls, @selector(setTextColor:), (IMP)LTH_UILabelSetTextColor, &sOrigLabelSetTextColor);
    }
    sTVClass = NSClassFromString(@"CSProminentTimeView");
    if (sTVClass) {
        LTNRuntimeHook(sTVClass, @selector(layoutSubviews), (IMP)LTH_TVLayoutSubviews, &sOrigTVLayout);
        LTNRuntimeHook(sTVClass, NSSelectorFromString(@"_updateTimeString"), (IMP)LTH_TVUpdateTimeString, &sOrigTVUpdateStr);
        LTNRuntimeHook(sTVClass, NSSelectorFromString(@"setPrimaryFont:"), (IMP)LTH_TVSetPrimaryFont, &sOrigTVSetPrimaryFont);
        SEL selPF = NSSelectorFromString(@"_prominentFontFromBaseFont:usingLightVariant:usingLandscapeVariant:");
        Method mPF = class_getClassMethod(sTVClass, selPF);
        if (mPF) {
            sOrigTVProminentFont = method_getImplementation(mPF);
            method_setImplementation(mPF, (IMP)LTH_TVProminentFontFromBase);
        }
        LTNLog([NSString stringWithFormat:@"原生字体源头映射 hook: setPrimaryFont=%d prominentFontClassMethod=%d", sOrigTVSetPrimaryFont != NULL, mPF != NULL]);
    }
    LTNEnsureFont();
    LTNLog([NSString stringWithFormat:@"原生拉长 hook 已安装 tvCls=%d", sTVClass != nil]);
}

BOOL LTNRuntimeHook(Class cls, SEL sel, IMP newImp, IMP *outOrig) {
    if (!cls || !sel || !newImp) return NO;
    unsigned int count = 0;
    Method *ms = class_copyMethodList(cls, &count);
    Method found = NULL;
    for (unsigned int i = 0; i < count; i++) {
        if (method_getName(ms[i]) == sel) { found = ms[i]; break; }
    }
    BOOL ok = NO;
    if (found) {
        IMP cur = method_getImplementation(found);
        if (cur != newImp) {
            if (outOrig) *outOrig = cur;
            method_setImplementation(found, newImp);
        }
        ok = YES;
    } else {
        Method sup = class_getInstanceMethod(cls, sel);
        if (sup) {
            IMP origImp = method_getImplementation(sup);
            const char *types = method_getTypeEncoding(sup);
            if (class_addMethod(cls, sel, newImp, types)) {
                if (outOrig) *outOrig = origImp;
                ok = YES;
            }
        }
    }
    if (ms) free(ms);
    return ok;
}
