//
//  BigTime.xm
//  锁屏自定义时间 / 日期 / 星期
//  - hook 类 + 视图树遍历双保险隐藏系统时间、日期、星期
//  - 三个独立标签，独立位置 / 字号 / 颜色，跟随锁屏动作显隐与刷新
//  - 设置改动经 Darwin 通知主线程实时生效，无需 respring
//
//  目标环境：iOS 17.0，nathanlr（Serotonin rootless，ElleKit 注入），仅注入 SpringBoard。
//
//  强制使用 Logos internal generator：全部 %hook 走 method_setImplementation 纯
//  runtime 替换，不生成 MSHookMessageEx、不链接 CydiaSubstrate.framework，保证
//  NathanLR + ElleKit（进程内无独立 CydiaSubstrate）可直接加载。
%config(generator=internal);

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <CoreText/CoreText.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <math.h>
#import <fcntl.h>
#import <unistd.h>
#import <sys/file.h>
#import <sys/stat.h>
#import <errno.h>
// 不依赖 CydiaSubstrate：Makefile 设置 LOGOS_DEFAULT_GENERATOR=internal，
// Logos 用 method_setImplementation 纯 runtime 生成 hook（自带 register_hook），
// 不生成 MSHookMessageEx、不链接 CydiaSubstrate.framework。
#import <objc/message.h>
#import "clockformat.h"
#import "lunar.h"

// ===================== 常量 =====================
static NSString *const kPrefsPath = @"/var/mobile/Library/Preferences/com.xiaoyu.locktime.plist";
static NSString *const kLogPath   = @"/var/mobile/LockTime.log";
static NSString *const kArtworkLogPath = @"/var/mobile/LockTime.artwork.log";
static NSString *const kFontsDir  = @"/var/mobile/LockTime/Fonts";
static NSString *const kPrefsChangedNotification = @"com.xiaoyu.locktime.prefschanged";

// 数字字形液态玻璃：关联对象 key。颜色 key 保存玻璃开启前的真实时间色，
// 玻璃只把源字形绘制透明，避免在字形内部再叠一层不透明文字。
static const void *kLTGlassViewKey = &kLTGlassViewKey;
static const void *kLTGlassTextColorKey = &kLTGlassTextColorKey;
static const void *kLTGlassBTColorKey = &kLTGlassBTColorKey;
static const void *kLTGlassMaskCacheKey = &kLTGlassMaskCacheKey;

// ===================== 日志 =====================
static void writeLog(NSString *msg) {
    NSString *line = [NSString stringWithFormat:@"%@ %@\n", [NSDate date], msg];
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:kLogPath];
    if (fh) { [fh seekToEndOfFile]; [fh writeData:data]; [fh closeFile]; }
    else    { [data writeToFile:kLogPath atomically:YES]; }
}

// 封面放大诊断独立日志：不受面板“主日志末尾 40000 字节”限制，专门记录锁屏音乐/封面结构。
// 带简单轮转（超过 256KB 保留后 128KB），避免长期运行无限增长。
static void writeArtworkLog(NSString *msg) {
    @try {
        NSString *line = [NSString stringWithFormat:@"%@ %@\n", [NSDate date], msg];
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        NSFileManager *fm = [NSFileManager defaultManager];
        unsigned long long sz = 0;
        if ([fm fileExistsAtPath:kArtworkLogPath]) {
            NSDictionary *attr = [fm attributesOfItemAtPath:kArtworkLogPath error:nil];
            sz = [attr fileSize];
        }
        if (sz > 512 * 1024) {
            NSData *all = [NSData dataWithContentsOfFile:kArtworkLogPath];
            NSUInteger keep = 256 * 1024;
            if (all.length > keep) {
                NSData *tail = [all subdataWithRange:NSMakeRange(all.length - keep, keep)];
                [tail writeToFile:kArtworkLogPath atomically:YES];
            }
        }
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:kArtworkLogPath];
        if (fh) { [fh seekToEndOfFile]; [fh writeData:data]; [fh closeFile]; }
        else    { [data writeToFile:kArtworkLogPath atomically:YES]; }
    } @catch (__unused NSException *e) {}
}

// ===================== 偏好读取 =====================
static NSDictionary *loadPrefs(void) {
    NSDictionary *p = [NSDictionary dictionaryWithContentsOfFile:kPrefsPath];
    return p ?: @{};
}

// 总开关：填 1 开启，0（或留空以外的非 1 值）关闭；缺省视为开启（兼容旧布尔 YES）
static BOOL prefEnabled(void) {
    id v = loadPrefs()[@"Enable"];
    if (v == nil) return YES;
    if ([v isKindOfClass:[NSNumber class]]) return [v boolValue];
    return [v integerValue] == 1;
}

static CGFloat readFloat(NSDictionary *prefs, NSString *key, CGFloat def) {
    id v = prefs[key];
    if (v == nil || [v isKindOfClass:[NSNull class]]) return def;
    return [v doubleValue];
}

static NSInteger readInt(NSDictionary *prefs, NSString *key, NSInteger def) {
    id v = prefs[key];
    if (v == nil || [v isKindOfClass:[NSNull class]]) return def;
    return [v integerValue];
}

// 原生时间恢复与日期/星期布局（refreshTexts 在定义之前调用，前置声明）
static void restoreNativeTime(void);          // 只恢复原生时间（时间1 关闭 / 总开关关闭）
static void restoreDateWeekNative(void);       // 只恢复原生日期与星期（日期星期关闭 / 总开关关闭）
static void layoutDateWeekViews(CGFloat containerW);
// 153：compact 态下 refreshTexts 重置日期布局后，按当前进度重放日期/星期滑动位置（定义在 BTAlt 区）
static void BTAltReapplyDateWeek(void);
// 175：时间1 compact 横排同理（独立 LTAlt 引擎，定义在 BTShrinkTick 之前）
static void LTAltReapplyDateWeek(void);

// 解析一段 “FFFFFF,100” 颜色文本（逗号前六位十六进制，# 可省略；逗号后透明度 0-100，可省略默认 100）。
// 兼容旧版独立 <Prefix>Alpha 键：文本内未带透明度时回退旧键，再回退 100。
static UIColor *parseHexColor(NSString *raw, NSDictionary *prefs, NSString *prefix) {
    if (![raw isKindOfClass:[NSString class]] || !raw.length) raw = @"FFFFFF";
    raw = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];

    CGFloat alphaPct = readFloat(prefs, [NSString stringWithFormat:@"%@Alpha", prefix], 100);
    NSString *hex = raw;
    NSRange comma = [raw rangeOfString:@","];
    if (comma.location != NSNotFound) {
        hex = [raw substringToIndex:comma.location];
        NSString *alphaPart = [raw substringFromIndex:comma.location + 1];
        alphaPart = [alphaPart stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (alphaPart.length) alphaPct = alphaPart.doubleValue;
    }
    hex = [[hex stringByReplacingOccurrencesOfString:@"#" withString:@""]
           stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]].uppercaseString;
    unsigned int v = 0;
    if (hex.length == 6 && [[NSScanner scannerWithString:hex] scanHexInt:&v]) {
        CGFloat r = ((v >> 16) & 0xFF) / 255.0;
        CGFloat g = ((v >> 8) & 0xFF) / 255.0;
        CGFloat b = (v & 0xFF) / 255.0;
        CGFloat a = MAX(0, MIN(1, alphaPct / 100.0));
        return [UIColor colorWithRed:r green:g blue:b alpha:a];
    }
    return [UIColor whiteColor];
}

static UIColor *readHexColor(NSDictionary *prefs, NSString *prefix) {
    NSString *raw = prefs[[NSString stringWithFormat:@"%@ColorHex", prefix]];
    return parseHexColor(raw, prefs, prefix);
}

// 解析一段 “X,Y” 位置文本（逗号分隔；X 为文本水平中心点，Y 为文本顶部；逗号后部分可省略）。
static void parseXY(NSString *raw, CGFloat defX, CGFloat defY, CGFloat *outX, CGFloat *outY) {
    *outX = defX;
    *outY = defY;
    if (![raw isKindOfClass:[NSString class]] || !raw.length) return;
    raw = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSRange comma = [raw rangeOfString:@","];
    NSString *xPart = comma.location == NSNotFound ? raw : [raw substringToIndex:comma.location];
    NSString *yPart = comma.location == NSNotFound ? @"" : [raw substringFromIndex:comma.location + 1];
    xPart = [xPart stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    yPart = [yPart stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (xPart.length) *outX = xPart.doubleValue;
    if (yPart.length) *outY = yPart.doubleValue;
}

// 合并项 <Prefix>XY：格式 “X,Y”。兼容旧版独立 <Prefix>X / <Prefix>Y 键：合并项缺失/为空时逐键回退。
static void readXY(NSDictionary *prefs, NSString *prefix, CGFloat defX, CGFloat defY,
                   CGFloat *outX, CGFloat *outY) {
    NSString *raw = prefs[[NSString stringWithFormat:@"%@XY", prefix]];
    if ([raw isKindOfClass:[NSString class]] && raw.length) {
        parseXY(raw, defX, defY, outX, outY);
        return;
    }
    *outX = readFloat(prefs, [NSString stringWithFormat:@"%@X", prefix], defX);
    *outY = readFloat(prefs, [NSString stringWithFormat:@"%@Y", prefix], defY);
}

// 解析一段 “大小,粗细” 文本；maxWeight 为档位上限，越界回退 defWeight。
static void parseSizeWeight(NSString *raw, CGFloat defSize, NSInteger defWeight, NSInteger maxWeight,
                            CGFloat *outSize, NSInteger *outWeight) {
    *outSize = defSize;
    *outWeight = defWeight;
    if (![raw isKindOfClass:[NSString class]] || !raw.length) return;
    raw = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSRange comma = [raw rangeOfString:@","];
    NSString *sPart = comma.location == NSNotFound ? raw : [raw substringToIndex:comma.location];
    NSString *wPart = comma.location == NSNotFound ? @"" : [raw substringFromIndex:comma.location + 1];
    sPart = [sPart stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    wPart = [wPart stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (sPart.length) *outSize = sPart.doubleValue;
    if (wPart.length) *outWeight = wPart.integerValue;
    if (*outWeight < 1 || *outWeight > maxWeight) *outWeight = defWeight;
}

// 合并项 <Prefix>SizeWeight：格式 “大小,粗细”（日期/星期/自定义 4 档）。
// 兼容旧版独立 <Prefix>Size / <Prefix>Weight 键；字重越界回退默认 4。
static void readSizeWeight(NSDictionary *prefs, NSString *prefix, CGFloat defSize, NSInteger defWeight,
                           CGFloat *outSize, NSInteger *outWeight) {
    NSString *raw = prefs[[NSString stringWithFormat:@"%@SizeWeight", prefix]];
    if ([raw isKindOfClass:[NSString class]] && raw.length) {
        parseSizeWeight(raw, defSize, defWeight, 4, outSize, outWeight);
        return;
    }
    *outSize = readFloat(prefs, [NSString stringWithFormat:@"%@Size", prefix], defSize);
    *outWeight = readInt(prefs, [NSString stringWithFormat:@"%@Weight", prefix], defWeight);
    if (*outWeight < 1 || *outWeight > 4) *outWeight = defWeight;
}

// ===================== 时间双段（时钟 / 分钟）读取 =====================
// 时间拆成时钟、分钟两个独立标签；面板同一键内用 “/” 分隔两段：前段时钟、后段分钟。
// 不含 “/” 的旧单段配置两段共用同一值，保证旧配置不丢。
static NSArray<NSString *> *splitPair(NSString *raw) {
    if (![raw isKindOfClass:[NSString class]] || !raw.length) return @[@"", @""];
    raw = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSRange slash = [raw rangeOfString:@"/"];
    if (slash.location == NSNotFound) return @[raw, @""];   // 无斜杠：第二段留空（分钟段用默认值）
    NSString *a = [[raw substringToIndex:slash.location]
                   stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *b = [[raw substringFromIndex:slash.location + 1]
                   stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return @[a, b];
}

// ===================== 自定义字体注册与解析 =====================
// 日期 / 星期 / 自定义标签字重档位（数字输入 1-4，默认 4）：1 细体 2 常规 3 中等 4 粗体
static CGFloat weightValue(NSInteger n) {
    switch (n) {
        case 1: return UIFontWeightThin;
        case 2: return UIFontWeightRegular;
        case 3: return UIFontWeightMedium;
        case 4:
        default: return UIFontWeightBold;
    }
}

// 文件名（含扩展名）→ PostScript 名，供 UIFont fontWithName: 查找
static NSDictionary<NSString *, NSString *> *gFontMap = nil;
// 本进程已成功注册过的字体文件绝对路径：Darwin 通知会多次触发 registerCustomFonts，
// CTFontManager 对同一 URL 重复注册会返回 false 并刷“注册失败”日志，故去重。
static NSMutableSet<NSString *> *gRegisteredFontPaths = nil;

static void registerCustomFonts(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:kFontsDir withIntermediateDirectories:YES attributes:nil error:nil];
    if (!gRegisteredFontPaths) gRegisteredFontPaths = [NSMutableSet set];

    NSMutableDictionary<NSString *, NSString *> *map = [NSMutableDictionary dictionary];
    NSArray<NSString *> *files = [fm contentsOfDirectoryAtPath:kFontsDir error:nil] ?: @[];
    for (NSString *name in files) {
        NSString *lower = name.lowercaseString;
        // 支持 ttf / otf / ttc（ttc 为字体集合，CTFontManager 可直接注册，取首个字体的 PostScript 名）
        if (![lower hasSuffix:@".ttf"] && ![lower hasSuffix:@".otf"] && ![lower hasSuffix:@".ttc"]) continue;
        NSString *path = [kFontsDir stringByAppendingPathComponent:name];
        NSURL *url = [NSURL fileURLWithPath:path];
        if (![gRegisteredFontPaths containsObject:path]) {
            CFErrorRef err = NULL;
            Boolean ok = CTFontManagerRegisterFontsForURL((__bridge CFURLRef)url, kCTFontManagerScopeProcess, &err);
            if (!ok) {
                // 重复注册（进程内已注册）在部分系统版本也会返回 false，仅在确有 error 时记录
                if (err) {
                    writeLog([NSString stringWithFormat:@"[FONT] 注册失败 %@: %@", name, err]);
                    CFRelease(err);
                }
            } else {
                [gRegisteredFontPaths addObject:path];
            }
        }
        // 用公开 URL 属性构造字体描述符，读取 PostScript 名供 UIFont fontWithName: 查找
        NSDictionary<NSString *, NSURL *> *attrs = @{ (__bridge NSString *)kCTFontURLAttribute: url };
        CTFontDescriptorRef desc = CTFontDescriptorCreateWithAttributes((__bridge CFDictionaryRef)attrs);
        if (desc) {
            CTFontRef ct = CTFontCreateWithFontDescriptor(desc, 12.0, NULL);
            if (ct) {
                CFStringRef psRef = CTFontCopyPostScriptName(ct);
                if (psRef) {
                    NSString *ps = (__bridge_transfer NSString *)psRef;
                    if (ps.length) map[name] = ps;
                }
                CFRelease(ct);
            }
            CFRelease(desc);
        }
    }
    gFontMap = [map copy];
    if (gFontMap.count)
        writeLog([NSString stringWithFormat:@"[FONT] 已注册 %lu 个自定义字体", (unsigned long)gFontMap.count]);
}

// 底层：指定字体文件名 + 系统字重；自定义字体加载成功则忽略字重档位，失败回退系统字重字体
static UIFont *fontForFileWeight(NSString *fontFile, CGFloat size, CGFloat weight) {
    if ([fontFile isKindOfClass:[NSString class]] && fontFile.length && gFontMap[fontFile]) {
        UIFont *custom = [UIFont fontWithName:gFontMap[fontFile] size:size];
        if (custom) return custom;
        writeLog([NSString stringWithFormat:@"[FONT] %@ 加载失败，回退系统字体", fontFile]);
    }
    return [UIFont systemFontOfSize:size weight:weight];
}

// 解析标签字体（日期 / 星期 / 自定义，4 档字重）：选了自定义字体则字体优先（忽略字重档位）；未选回退系统字重字体
static UIFont *resolveLabelFont(NSDictionary *prefs, NSString *prefix, CGFloat size, NSInteger weightIdx) {
    NSString *fontFile = prefs[[NSString stringWithFormat:@"%@Font", prefix]];
    if (weightIdx < 1 || weightIdx > 4) weightIdx = 4;
    return fontForFileWeight(fontFile, size, weightValue(weightIdx));
}

// ===================== 时间1（普通自定义时间）双段解析（合并自 LockTime v1.1.0-6） =====================
// 时间标签 6 档字重（1 细体 2 常规 3 中等 4 半粗 5 粗体[默认] 6 特粗），越界回退 5
static CGFloat weightValueTime6(NSInteger n) {
    switch (n) {
        case 1: return UIFontWeightThin;
        case 2: return UIFontWeightRegular;
        case 3: return UIFontWeightMedium;
        case 4: return UIFontWeightSemibold;
        case 6: return UIFontWeightHeavy;
        case 5:
        default: return UIFontWeightBold;
    }
}

// 时间双段字体：分别传入时钟 / 分钟字体文件名，6 档字重
static UIFont *resolveTimeLabelFontFile(NSString *fontFile, CGFloat size, NSInteger weightIdx) {
    if (weightIdx < 1 || weightIdx > 6) weightIdx = 5;
    return fontForFileWeight(fontFile, size, weightValueTime6(weightIdx));
}

// 字号粗细双段（时间 6 档）：<Prefix>SizeWeight = “时钟大小,时钟粗细/分钟大小,分钟粗细”
static void readSizeWeightPair(NSDictionary *prefs, NSString *prefix,
                                CGFloat defSize1, NSInteger defW1, CGFloat defSize2, NSInteger defW2,
                                CGFloat *outSize1, NSInteger *outW1, CGFloat *outSize2, NSInteger *outW2) {
    NSArray<NSString *> *parts = splitPair(prefs[[NSString stringWithFormat:@"%@SizeWeight", prefix]]);
    parseSizeWeight(parts[0], defSize1, defW1, 6, outSize1, outW1);
    parseSizeWeight(parts[1], defSize2, defW2, 6, outSize2, outW2);
}

// 颜色双段：<Prefix>ColorHex = “时钟hex,时钟alpha/分钟hex,分钟alpha”
static void readHexColorPair(NSDictionary *prefs, NSString *prefix,
                             UIColor **out1, UIColor **out2) {
    NSArray<NSString *> *parts = splitPair(prefs[[NSString stringWithFormat:@"%@ColorHex", prefix]]);
    *out1 = parseHexColor(parts[0], prefs, prefix);
    *out2 = parseHexColor(parts[1], prefs, prefix);
}

// 字体双段：<Prefix>Font = “时钟字体文件/分钟字体文件”，留空系统字体
static void readFontPair(NSDictionary *prefs, NSString *prefix,
                         NSString **out1, NSString **out2) {
    NSArray<NSString *> *parts = splitPair(prefs[[NSString stringWithFormat:@"%@Font", prefix]]);
    *out1 = parts[0].length ? parts[0] : @"";
    *out2 = parts[1].length ? parts[1] : @"";
}

// 时间模式三态（时间1 / 时间2 互锁）：
//   0 = 都关闭（恢复原生时间）；1 = 时间1（LockTime 普通自定义时间）；2 = 时间2（axs66 可变字体大时间）。
// 面板开关已保证互斥；此处兜底归一化：若 plist 异常导致两者都开，优先时间2（新功能），
// 升级老用户（Time2Enabled 键缺失，默认 0）会稳定落在时间1，不会突然跳样式。
static NSInteger resolveTimeMode(NSDictionary *prefs) {
    BOOL t1 = readInt(prefs, @"Time1Enabled", 1) != 0;
    BOOL t2 = readInt(prefs, @"Time2Enabled", 0) != 0;
    if (t2) return 2;
    if (t1) return 1;
    return 0;
}

// ===================== BigTime 可变字体拉长引擎（axs66.otf HGHT/wdth/wght） =====================
// 设计原则（真机验证过的坑）：
//  1) 不硬编码轴 ID，运行时用 axis tag（HGHT/wdth/wght）在 CTFontCopyVariationAxes 里匹配；
//  2) 每个轴的用户值先按该轴 min/default/max 夹紧，避免越界导致字体回退；
//  3) 用 CTFontDescriptorCreateCopyWithVariation 生成变体描述符，再 UIFont fontWithDescriptor:size:；
//  4) 任何一步失败都回退到系统字体，绝不让 hook 崩溃；
//  5) 内置 axs66.otf 由 postinst 从 DynamicLibraries 复制到 /var/mobile/LockTime/Fonts，
//     这里同时兼容直接从 dylib 同目录 / 资源目录加载，避免复制时序问题。

static NSString *const kBTBuiltinFontName = @"axs66.otf";
static NSString *const kBTFontPostScriptName = @"SFAdaptiveSoftNumeric-hg100wd";

// 缓存：已注册的内置字体 URL / 轴信息
static NSURL *gBTFontURL = nil;
static NSMutableDictionary<NSNumber *, NSDictionary *> *gBTAxes = nil; // axisIdentifier -> axis dict
static BOOL gBTFontRegistered = NO;

static NSString *BTTagToString(uint32_t tag) {
    char s[5] = {0};
    s[0] = (tag >> 24) & 0xFF; s[1] = (tag >> 16) & 0xFF;
    s[2] = (tag >> 8) & 0xFF;  s[3] = tag & 0xFF;
    return [NSString stringWithUTF8String:s];
}

// 在多个候选位置寻找 axs66.otf（字体库目录、dylib 同目录、bundle 资源）
static NSURL *BTFindBuiltinFont(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    [candidates addObject:[kFontsDir stringByAppendingPathComponent:kBTBuiltinFontName]];
    // dylib 自身所在目录（DynamicLibraries / TweakInject）
    Dl_info info;
    if (dladdr((void *)&BTFindBuiltinFont, &info) && info.dli_fname) {
        NSString *dylibPath = [NSString stringWithUTF8String:info.dli_fname];
        NSString *dir = [dylibPath stringByDeletingLastPathComponent];
        [candidates addObject:[dir stringByAppendingPathComponent:kBTBuiltinFontName]];
        [candidates addObject:[dir stringByAppendingPathComponent:@"LockTime.bundle/axs66.otf"]];
    }
    // 主 bundle / 插件 bundle 资源
    NSString *res = [[NSBundle mainBundle] pathForResource:@"axs66" ofType:@"otf"];
    if (res) [candidates addObject:res];
    for (NSString *p in candidates) {
        if ([fm fileExistsAtPath:p]) return [NSURL fileURLWithPath:p];
    }
    return nil;
}

// 注册内置字体并读取 fvar 轴；返回 YES 表示可用
static BOOL BTRegisterBuiltinFont(void) {
    if (gBTFontRegistered) return gBTFontURL != nil;
    gBTFontRegistered = YES;
    NSURL *url = BTFindBuiltinFont();
    if (!url) { writeLog(@"[BT-FONT] 未找到内置 axs66.otf"); return NO; }
    gBTFontURL = url;

    CFErrorRef err = NULL;
    Boolean ok = CTFontManagerRegisterFontsForURL((__bridge CFURLRef)url, kCTFontManagerScopeProcess, &err);
    if (!ok && err) {
        // 重复注册返回 false 且无 error 属正常；有 error 才记录
        writeLog([NSString stringWithFormat:@"[BT-FONT] 注册返回 false: %@", err]);
        CFRelease(err);
    }

    // 用默认实例读取轴信息
    CTFontDescriptorRef desc = CTFontDescriptorCreateWithAttributes(
        (__bridge CFDictionaryRef)@{ (__bridge NSString *)kCTFontURLAttribute: url });
    if (!desc) return NO;
    CTFontRef ct = CTFontCreateWithFontDescriptor(desc, 12.0, NULL);
    if (ct) {
        CFArrayRef axes = CTFontCopyVariationAxes(ct);
        if (axes) {
            gBTAxes = [NSMutableDictionary dictionary];
            CFIndex n = CFArrayGetCount(axes);
            for (CFIndex i = 0; i < n; i++) {
                CFDictionaryRef ax = (CFDictionaryRef)CFArrayGetValueAtIndex(axes, i);
                NSNumber *ident = (__bridge NSNumber *)CFDictionaryGetValue(ax, kCTFontVariationAxisIdentifierKey);
                // CoreText 轴 identifier 的低 32 位即 FourCC tag（HGHT/wdth/wght）。
                // 兼容个别实现把 tag 放在高 32 位的情况，两个位置都尝试转成字符串匹配。
                uint64_t raw = ident.unsignedLongLongValue;
                uint32_t lo = (uint32_t)(raw & 0xFFFFFFFFULL);
                uint32_t hi = (uint32_t)((raw >> 32) & 0xFFFFFFFFULL);
                NSString *tagStr = BTTagToString(lo);
                if (![tagStr length] || [tagStr isEqualToString:@"\0\0\0\0"]) tagStr = BTTagToString(hi);
                NSMutableDictionary *rec = [NSMutableDictionary dictionaryWithDictionary:(__bridge NSDictionary *)ax];
                rec[@"__tag"] = tagStr;
                if (ident) gBTAxes[ident] = rec;
                writeLog([NSString stringWithFormat:@"[BT-FONT] 轴 tag=%@ id=%@ min=%@ def=%@ max=%@",
                          tagStr, ident,
                          CFDictionaryGetValue(ax, kCTFontVariationAxisMinimumValueKey),
                          CFDictionaryGetValue(ax, kCTFontVariationAxisDefaultValueKey),
                          CFDictionaryGetValue(ax, kCTFontVariationAxisMaximumValueKey)]);
            }
            CFRelease(axes);
        }
        CFRelease(ct);
    }
    CFRelease(desc);
    writeLog([NSString stringWithFormat:@"[BT-FONT] 内置字体就绪 url=%@ axes=%lu", url.path, (unsigned long)gBTAxes.count]);
    return gBTFontURL != nil;
}

// 按 tag（HGHT/wdth/wght）找轴的 identifier
static NSNumber *BTFindAxisId(NSString *tag) {
    for (NSNumber *ident in gBTAxes) {
        NSDictionary *rec = gBTAxes[ident];
        if ([rec[@"__tag"] isEqualToString:tag]) return ident;
    }
    return nil;
}

// 夹紧到轴范围；轴缺失时用传入的 fallback 范围（default 仅用于语义完整，夹紧只看 min/max）
static CGFloat BTClampAxis(NSString *tag, CGFloat value, CGFloat fallbackMin, CGFloat fallbackDef, CGFloat fallbackMax) {
    (void)fallbackDef;
    NSNumber *ident = BTFindAxisId(tag);
    NSDictionary *rec = ident ? gBTAxes[ident] : nil;
    CGFloat mn = fallbackMin, mx = fallbackMax;
    if (rec) {
        NSNumber *a = rec[(__bridge NSString *)kCTFontVariationAxisMinimumValueKey];
        NSNumber *c = rec[(__bridge NSString *)kCTFontVariationAxisMaximumValueKey];
        if (a) mn = a.doubleValue;
        if (c) mx = c.doubleValue;
    }
    if (value < mn) value = mn;
    if (value > mx) value = mx;
    return value;
}

// 构造 axs66 可变字体：height=HGHT 高度轴(100~500)，width=wdth(60~100)，weight=wght(1~1000)
// size 为字号；返回 nil 表示不可用（调用方回退）。
static UIFont *BTMakeVariableFont(CGFloat size, CGFloat height, CGFloat width, CGFloat weight) {
    if (!BTRegisterBuiltinFont()) return nil;
    if (size <= 0) size = 84;

    // 先取默认描述符（URL 方式），再逐轴叠加 variation。
    // 注意：iPhoneOS16.5 SDK 的 CTFontDescriptorCreateCopyWithVariation 是“逐轴”签名
    //   (original, CFNumberRef axisIdentifier, CGFloat value)，一次设一个轴，需链式调用。
    CTFontDescriptorRef desc = CTFontDescriptorCreateWithAttributes(
        (__bridge CFDictionaryRef)@{ (__bridge NSString *)kCTFontURLAttribute: gBTFontURL });
    if (!desc) return nil;

    // 依次对 HGHT / wdth / wght 三个轴做 copy-with-variation；任一轴缺失则跳过该轴。
    struct BTAxisReq { NSString *tag; CGFloat value; CGFloat mn, def, mx; };
    struct BTAxisReq reqs[3] = {
        { @"HGHT", height, 100, 100, 500 },   // 高度轴（拉长核心）
        { @"wdth", width,  60,  100, 100 },   // 宽度轴（物理只能收窄 60~100）
        { @"wght", weight, 1,   400, 1000 },  // 粗细轴
    };
    for (int i = 0; i < 3; i++) {
        NSNumber *axisId = BTFindAxisId(reqs[i].tag);
        if (!axisId) continue;
        CGFloat v = BTClampAxis(reqs[i].tag, reqs[i].value, reqs[i].mn, reqs[i].def, reqs[i].mx);
        CTFontDescriptorRef next = CTFontDescriptorCreateCopyWithVariation(
            desc, (__bridge CFNumberRef)axisId, v);
        CFRelease(desc);
        if (!next) { desc = NULL; break; }
        desc = next;
    }
    if (!desc) return nil;

    UIFont *font = [UIFont fontWithDescriptor:(__bridge UIFontDescriptor *)desc size:size];
    CFRelease(desc);
    if (!font) {
        // 描述符变体失败，回退 PostScript 名默认实例
        font = [UIFont fontWithName:kBTFontPostScriptName size:size];
    }
    return font;
}

// 用 CoreText 实测变体字体在代表性字符串（覆盖全部数字+冒号）下的实际字形边界。
// 关键：HGHT 轴拉高时字形主要向基线下方延伸，UIFont.lineHeight 在个别 iOS 版本上
// 不随 variation 刷新，直接用 CTFontGetBoundingRectsForGlyphs 量真实 bbox 最可靠。
// outMinY/outMaxY 为相对基线的上下边界（pt，基线 y=0）；返回字形总高。
static CGFloat BTMeasureGlyphBounds(UIFont *font, CGFloat *outMinY, CGFloat *outMaxY) {
    if (outMinY) *outMinY = 0;
    if (outMaxY) *outMaxY = 0;
    if (!font) return 0;
    CTFontRef ct = (__bridge CTFontRef)font;
    NSString *sample = @"00:00";
    NSUInteger len = sample.length;
    unichar chars[16];
    CGGlyph glyphs[16];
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

static CGFloat BTMeasureGlyphHeight(UIFont *font) {
    return BTMeasureGlyphBounds(font, NULL, NULL);
}

// 按轴上限 HGHT=500 实测最大字形高度（只与字号有关，按字号缓存）。
// 用途：label 容器高度固定按“字体最大值”预留，用户把 HGHT 拉到任意值（含 500）都绝不裁切。
static CGFloat BTMaxGlyphHeight(CGFloat size) {
    static CGFloat cachedSize = -1.0;
    static CGFloat cachedH = 0.0;
    if (cachedH > 0.0 && fabs(cachedSize - size) < 0.5) return cachedH;
    UIFont *mf = BTMakeVariableFont(size, 500.0, 100.0, 400.0);
    CGFloat h = BTMeasureGlyphHeight(mf);
    if (h <= 0.0) h = size * 3.7;   // 实测 axs66 HGHT=500 ≈ 3.57em，兜底留余量
    cachedSize = size;
    cachedH = h;
    return h;
}

// 时间专用视图：CoreText 自绘，彻底绕开 UILabel 行盒垂直居中。
//  背景：axs66 的 HGHT 轴围绕 baseline（≈字形顶）向下拉长，字形顶在 100~500 间几乎不动，
//  但 font.lineHeight 随 HGHT 暴涨（120pt 下约 143→478pt）。若用 UILabel，文字会在巨大行盒里
//  被垂直居中，baseline 随 HGHT 漂移，视觉上变成“上下一起缩、往中间收”。
//  做法：每次渲染把 baseline 锚定到固定的“字形顶”（btTopInBounds + 实测字形顶相对 baseline），
//  于是任意 HGHT 下字形视觉顶部都钉在同一 y，只有底部随 HGHT 收放；水平按 CTLine 宽度居中，
//  wdth 变化时以顶部中点为中心向左右对称扩散。
@interface BTTimeLabel : UILabel
@property (nonatomic, copy) NSString *btText;
@property (nonatomic, strong) UIFont *btFont;
@property (nonatomic, strong) UIColor *btColor;
@property (nonatomic, assign) CGFloat btTopInBounds;   // 字形视觉顶相对 bounds 顶的固定偏移
@property (nonatomic, assign) CGFloat btTopRelBaseline; // 当前字体字形顶相对 baseline（CT 坐标，正）
@end
@implementation BTTimeLabel
@synthesize btText = _btText, btFont = _btFont, btColor = _btColor,
            btTopInBounds = _btTopInBounds, btTopRelBaseline = _btTopRelBaseline;
- (void)setBtText:(NSString *)btText {
    _btText = [btText copy];
    [self setNeedsDisplay];
}
- (void)setBtFont:(UIFont *)btFont {
    _btFont = btFont;
    [self setNeedsDisplay];
}
- (void)setBtColor:(UIColor *)btColor {
    // 玻璃开启时同步逻辑会把 btColor 临时改成 clearColor；clear 不能覆盖用户原色缓存。
    if (btColor && ![btColor isEqual:UIColor.clearColor]) {
        objc_setAssociatedObject(self, kLTGlassBTColorKey, btColor,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    BOOL glassAttached = (objc_getAssociatedObject(self, kLTGlassViewKey) != nil);
    _btColor = glassAttached ? UIColor.clearColor : btColor;
    [self setNeedsDisplay];
}
- (void)setBtTopInBounds:(CGFloat)btTopInBounds {
    _btTopInBounds = btTopInBounds;
    [self setNeedsDisplay];
}
- (void)setBtTopRelBaseline:(CGFloat)btTopRelBaseline {
    _btTopRelBaseline = btTopRelBaseline;
    [self setNeedsDisplay];
}
// 让 UILabel 传给 drawTextInRect: 的 rect 始终是整个 bounds（默认会按 lineHeight 缩成行盒，
// 导致 baseline 计算用错高度）。
- (CGRect)textRectForBounds:(CGRect)bounds limitedToNumberOfLines:(NSInteger)numberOfLines {
    // 时间1（普通自定义时间）未走可变字体自绘时，完全交回 UILabel 原生布局，保证与 v1.1.0-6 一致
    if (self.btText.length == 0 || !self.btFont)
        return [super textRectForBounds:bounds limitedToNumberOfLines:numberOfLines];
    (void)numberOfLines;
    return bounds;
}
// UILabel 官方自定义文字绘制入口（比重写 drawRect: 可靠，UILabel 专用 layer 也会调用）。
// 时间2（axs66 可变字体）：不调用 super，避免 UILabel 用 .text 再画一遍造成重影，文字由 CoreText 按固定 baseline 绘制。
// 时间1（普通自定义时间）：btText/btFont 为空，回退 super 走原生 .text/.font 绘制。
- (void)drawTextInRect:(CGRect)rect {
    if (self.btText.length == 0 || !self.btFont) {
        [super drawTextInRect:rect];
        return;
    }
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;

    // UIKit 坐标（左上原点）转 CoreText 坐标（左下原点）
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, 0, rect.size.height);
    CGContextScaleCTM(ctx, 1.0, -1.0);

    NSDictionary *attrs = @{
        (id)kCTFontAttributeName: self.btFont,   // UIFont 与 CTFont toll-free bridged，直接传
        (id)kCTForegroundColorAttributeName: (__bridge id)(self.btColor ?: [UIColor whiteColor]).CGColor
    };
    NSAttributedString *as = [[NSAttributedString alloc] initWithString:self.btText attributes:attrs];
    CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)as);
    if (!line) { CGContextRestoreGState(ctx); return; }

    CGFloat lineW = (CGFloat)CTLineGetTypographicBounds(line, NULL, NULL, NULL);
    CGFloat x = (rect.size.width - lineW) * 0.5;   // 水平居中（wdth 变化时向左右对称扩散）
    // baseline 锚定：字形视觉顶 = btTopInBounds（UIKit 坐标，距 bounds 顶）。
    // CT 坐标下 baseline.y = boundsHeight - topInBounds - topRelBaseline。
    CGFloat topRel = self.btTopRelBaseline > 0.0 ? self.btTopRelBaseline : self.btFont.ascender;
    CGFloat baselineY = rect.size.height - self.btTopInBounds - topRel;
    // CTLineDraw 只接收 line/context，绘制起点由 text position 决定
    CGContextSetTextPosition(ctx, x, baselineY);
    CTLineDraw(line, ctx);
    CFRelease(line);
    CGContextRestoreGState(ctx);
}
@end

// ===================== 全局视图状态 =====================
static UIView   *gContainer   = nil;
static UILabel  *gHourLabel   = nil;   // 时钟（时间拆分前段）
static UILabel  *gMinuteLabel = nil;   // 分钟（时间拆分后段）
static UILabel  *gColonLabel = nil;    // 177：拆分 compact 横排时 HH/mm 之间淡入的冒号（平时隐藏）
static UILabel  *gDateLabel   = nil;
static UILabel  *gWeekLabel   = nil;
// 日期 / 星期布局参数缓存（applyStyles 设置，refreshTexts 文字更新后按右缘重算，修复切换语言错位）
static CGFloat   gDateX = 375, gDateY = 168, gDateS = 24;
static NSInteger gDateW = 4;
static CGFloat   gWeekX = 300, gWeekY = 168, gWeekS = 24;
static NSInteger gWeekW = 4;
static UIFont   *gDateFont = nil;
static UIColor  *gDateColor = nil;
static UIFont   *gWeekFont = nil;
static UIColor  *gWeekColor = nil;
static UILabel  *gCustomLabel = nil;
static UIView   *gAnchorView   = nil;
static BOOL      gLockVisible = NO;
static dispatch_source_t gTimer = nil;
static NSInteger gLastMinute  = -1;
static NSInteger gDiagRound    = 0;
static NSInteger gAnchorTick   = 0;
static NSString *gWeekPrefix  = @"周";
static NSString *gCustomText  = @"";
// 日期 / 星期共用：总开关（关闭恢复原生日期和星期）+ 共用英文开关 + 去月日开关
static BOOL      gDateWeekEnabled = YES;
static BOOL      gDateWeekEnglish = NO;
static BOOL      gDateCompact = NO;   // 中文去月日（11/1）；英文开关开启时自动失效（互斥）
// 时间拆分开关（打开=时钟/分钟双标签，关闭=合并完整时间；仅时间1）
static BOOL      gTimeSplit = NO;
// 时间1 激活状态：1=显示自定义时间，0=不显示（时间2 已独立成插件）
static NSInteger gTimeActive = 1;
// 农历（并入日期日历组，独立标签 gLunarLabel，与日期/星期同样可设位置/字号/粗细/颜色/字体）
static BOOL      gLunarEnabled = NO;
static CGFloat   gLunarX = 220, gLunarY = 90, gLunarS = 18;
static NSInteger gLunarW = 4;
static UIFont   *gLunarFont = nil;
static UIColor  *gLunarColor = nil;
static UILabel  *gLunarLabel = nil;
// 农历文本缓存（每分钟刷新，避免重复换算）
static NSString *gCachedLunarText = @"";
static NSInteger gCachedLunarDay = -1;

// ===================== BigTime 时间渲染缓存 + 通知/音乐回缩状态机 =====================
// applyStyles 读取偏好后写入 gBT* 缓存；回缩动画每帧只改 HGHT/topY 并复用缓存，避免动画中读 plist。
static CGFloat   gBTWidth = 100.0;     // wdth 宽度轴（回缩时不变）
static CGFloat   gBTWeight = 400.0;    // wght 粗细轴（回缩时不变）
static CGFloat   gBTSize = 84.0;       // 字号（回缩时不变——“只收长度”）
static CGFloat   gBTCenterX = 0.5;     // 水平中心比例（回缩时不变）
static CGFloat   gBTContainerW = 320.0;
static UIColor  *gBTColor = nil;
static CGFloat   gBTBaseAxis = 160.0;  // 用户偏好的基础 HGHT（未回缩）
static CGFloat   gBTBaseTopY = 118.0;  // 用户偏好的基础顶部 Y（未回缩）

// 回缩功能参数（面板可调）
static BOOL      gShrinkEnabled = YES;
static BOOL      gLTNativeEditActive = NO;   // 原生锁屏编辑会话进行中（189：回缩状态机在此期间停手）
static CGFloat   gShrinkHeight = 100.0;  // 回缩到的最短 HGHT 轴值（默认 100=收回拉长长度）
// 碰撞式连续回缩（仿参考插件“吸铁石排斥”手感）：
//  卡片顶部碰到时间自然底部后才开始挤压；卡片上滑多少，时间底部就连续上收多少，
//  下滑则连续回弹；顶部始终锚定 gBTBaseTopY 不动，只收 HGHT 垂直长度。
static const CGFloat   kBTContactGap = 2.0;    // 164：时间底部与卡片顶部保留的间隙(pt)，卡片一出现即避让到其上方（2pt 贴近，避免回缩过多）
static const double    kBTFollowLerp = 0.55;   // 有卡片时每帧逼近目标轴的比例（大=跟手，约2~3帧到位）
static const double    kBTRelaxLerp = 0.12;    // 卡片消失后回弹到基础态的平滑比例
static const NSTimeInterval kBTFindThrottle = 0.08; // 视图树全量扫描节流（秒），拖动时靠每帧读缓存卡片
static const NSTimeInterval kBTRelaxDelay = 0.35;    // 卡片消失后延迟恢复（秒），防短暂消失抖动
// 碰撞几何缓存（applyStyles 时按当前字号/轴实测）
static CGFloat   gBTBaseGlyphH = 0.0;     // 基础 HGHT 下“00:00”实测字形高度（自然底部基准）
static CGFloat   gBTMinGlyphH = 0.0;      // 最短 HGHT 下实测字形高度（挤压下限）
static CGFloat   gBTLastGlyphH = 0.0;     // 最近一次 BTApplyTimeLayout 实测的当帧字形 ink 高（形变动画精确对齐用）
static CGFloat   gBTLastAppliedAxis = -1.0; // 最近一次 BTApplyTimeLayout 实际应用的 HGHT 轴（进入动画无缝起点用）
// 回缩运行时状态
static CGFloat   gShrinkAxis = 160.0;    // 动画当前 HGHT
static CGFloat   gShrinkTargetAxis = 160.0; // 由卡片位置连续算出的目标 HGHT
static CGFloat   gShrinkLastAppliedAxis = -1.0; // 上次实际渲染的轴（静止时不重复构建字体）
static CADisplayLink *gShrinkLink = nil;
static BOOL      gShrinkAnimating = NO;
static NSTimeInterval gShrinkLastPoll = 0;
static NSTimeInterval gShrinkLastFound = 0;
static NSTimeInterval gShrinkLastScanLog = 0;
static NSTimeInterval gShrinkLastTickLog = 0;
static NSTimeInterval gShrinkTickHeartbeat = 0;  // v38：tick 最近一次实际执行时间（检测 CADisplayLink 被系统暂停）
// 最近一次扫描命中的最靠上卡片（弱引用，卡片被系统释放后自动置 nil，避免野指针）
static __weak UIView  *gShrinkCardView = nil;
static __weak UIWindow *gShrinkCardWin = nil;
static NSString      *gShrinkCardClass = nil;
static CGFloat        gShrinkCardTop = CGFLOAT_MAX;

// 音乐封面“点击放大”态（iOS17 锁屏点封面后封面变成大方形/全屏，时间直接缩到最短轴）。
// 与卡片碰撞连续回缩是两个独立触发：大封面态优先级最高，目标固定为 gShrinkHeight（默认100）。
static __weak UIView  *gArtworkView = nil;     // 锁定的封面视图（紧凑态即锁定，弱引用，每帧读实时尺寸）
static __weak UIWindow *gArtworkWin = nil;
static __weak UIView  *gMusicCardView = nil;   // 封面所在的音乐卡片（诊断/上下文，弱引用）
static NSString      *gArtworkClass = nil;
static BOOL           gArtworkBig = NO;       // 当前是否处于“大封面”态
static CGFloat        gArtworkW = 0.0;        // 最近一次封面宽度（诊断）
static CGFloat        gArtworkH = 0.0;        // 最近一次封面高度（诊断）
static CGFloat        gArtworkBaseW = 0.0;    // 卡片内封面紧凑态基准宽（首次锁定/回落到小尺寸时记录）
static CGFloat        gArtworkBaseH = 0.0;    // 卡片内封面紧凑态基准高
static NSTimeInterval gArtworkLastLog = 0;    // 封面候选诊断日志节流
static NSTimeInterval gArtworkLastDump = 0;   // 放大态视图树 dump 节流（每次进入放大态 dump 一次）
static BOOL           gArtworkWasBig = NO;    // 上一轮是否处于大封面态（用于 EXPAND/COLLAPSE 边沿事件）
static NSString      *gArtworkLastMediaSig = nil; // 上次锁屏媒体视图摘要（变化时写独立诊断文件）
static NSString      *gArtworkLastStructSig = nil; // 上次锁屏顶层结构粗签名（兜底：类名不匹配也能触发 dump）
static NSTimeInterval gArtworkLastSnap = 0;   // 媒体结构快照节流（0.5s）

// ===================== 数字字形液态玻璃（SpringBoard 单进程近似实现） =====================
// 只作用于时间1/时间2的数字笔画：CABackdropLayer 捕获锁屏背景，再用与真实时间一致的
// CoreText/UILabel 字形 alpha 作为 mask。玻璃层作为时间 label 的子视图，自动跟随 compact
// 横排、缩放、平移和 alpha，不逐帧重建 mask，也不改动已验收的时间几何状态机。
static BOOL      gLTGlassEnabled = NO;
static CGFloat   gLTGlassStrength = 0.65;   // 0~1，面板映射到模糊、染色和高光

static UIImage *LTGlyphMaskImageForLabel(UILabel *label);

@interface LTGlyphMaskCache : NSObject
@property (nonatomic, copy) NSString *text;
@property (nonatomic, strong) UIFont *font;
@property (nonatomic, copy) NSAttributedString *attributedText;
@property (nonatomic, assign) CGSize size;
@property (nonatomic, assign) NSTextAlignment alignment;
@property (nonatomic, assign) CGFloat topInset;
@property (nonatomic, assign) CGFloat topRelBaseline;
@property (nonatomic, strong) UIImage *image;
@end

@implementation LTGlyphMaskCache
@end

@interface LTTimeGlyphGlassView : UIView
@property (nonatomic, weak) UILabel *sourceLabel;
@property (nonatomic, strong) CALayer *blurLayer;
@property (nonatomic, strong) CALayer *glyphMaskLayer;
@property (nonatomic, strong) CAGradientLayer *tintLayer;
@property (nonatomic, strong) CAGradientLayer *sheenLayer;
@property (nonatomic, assign) CGFloat strength;
@property (nonatomic, assign) CGFloat lastBlurRadius;
- (void)refreshForLabel:(UILabel *)label;
- (void)applyGlassStyle;
@end

@implementation LTTimeGlyphGlassView

+ (Class)layerClass {
    return NSClassFromString(@"CABackdropLayer") ?: [CALayer class];
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;

    self.userInteractionEnabled = NO;
    self.backgroundColor = UIColor.clearColor;
    self.opaque = NO;
    self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _lastBlurRadius = -1.0;

    _glyphMaskLayer = [CALayer layer];
    _glyphMaskLayer.backgroundColor = UIColor.clearColor.CGColor;
    _glyphMaskLayer.contentsGravity = kCAGravityCenter;
    self.layer.mask = _glyphMaskLayer;

    _tintLayer = [CAGradientLayer layer];
    _tintLayer.startPoint = CGPointMake(0.0, 0.0);
    _tintLayer.endPoint = CGPointMake(0.0, 1.0);
    [self.layer addSublayer:_tintLayer];

    _sheenLayer = [CAGradientLayer layer];
    _sheenLayer.startPoint = CGPointMake(0.0, 0.0);
    _sheenLayer.endPoint = CGPointMake(1.0, 1.0);
    [self.layer addSublayer:_sheenLayer];

    [self configureBackdrop];
    return self;
}

- (void)configureBackdrop {
    Class backdropClass = NSClassFromString(@"CABackdropLayer");
    if (!backdropClass) return;

    _blurLayer = [backdropClass layer];
    _blurLayer.backgroundColor = UIColor.clearColor.CGColor;
    _blurLayer.masksToBounds = YES;
    @try {
        [_blurLayer setValue:@NO forKey:@"layerUsesCoreImageFilters"];
        [_blurLayer setValue:@YES forKey:@"windowServerAware"];
        [_blurLayer setValue:[NSString stringWithFormat:
            @"com.xiaoyu.locktime.glass.%p.blur", self] forKey:@"groupName"];
        [_blurLayer setValue:@"com.xiaoyu.locktime" forKey:@"groupNamespace"];
        [_blurLayer setValue:@YES forKey:@"ignoresScreenClip"];
        [_blurLayer setValue:@0.5 forKey:@"scale"];
    } @catch (__unused NSException *exception) {
        _blurLayer = nil;
        return;
    }
    [self.layer insertSublayer:_blurLayer atIndex:0];
}

static id LTCreateGaussianFilter(CGFloat radius) {
    if (radius <= 0.0) return nil;
    Class filterClass = NSClassFromString(@"CAFilter");
    if (!filterClass) return nil;

    id filter = nil;
    SEL typeSelector = NSSelectorFromString(@"filterWithType:");
    if ([filterClass respondsToSelector:typeSelector]) {
        filter = ((id (*)(Class, SEL, NSString *))objc_msgSend)(
            filterClass, typeSelector, @"gaussianBlur");
    }
    if (!filter) return nil;

    @try {
        [filter setValue:@(radius) forKey:@"inputRadius"];
        [filter setValue:@YES forKey:@"inputNormalizeEdges"];
    } @catch (__unused NSException *exception) {
        return nil;
    }
    return filter;
}

- (void)setStrength:(CGFloat)strength {
    _strength = MAX(0.0, MIN(1.0, strength));
    [self applyGlassStyle];
}

- (void)applyGlassStyle {
    CGFloat s = _strength;
    if (s <= 0.02) {
        self.hidden = YES;
        return;
    }
    self.hidden = NO;

    UIColor *source = nil;
    if (self.sourceLabel) {
        source = objc_getAssociatedObject(self.sourceLabel, kLTGlassTextColorKey);
        if (!source) source = objc_getAssociatedObject(self.sourceLabel, kLTGlassBTColorKey);
    }
    if (![source isKindOfClass:[UIColor class]]) source = UIColor.whiteColor;

    [CATransaction begin];
    [CATransaction setDisableActions:YES];

    CGFloat tintTop = 0.10 + 0.16 * s;
    CGFloat tintBottom = 0.035 + 0.055 * s;
    _tintLayer.colors = @[
        (id)[source colorWithAlphaComponent:tintTop].CGColor,
        (id)[source colorWithAlphaComponent:tintBottom].CGColor
    ];
    _tintLayer.locations = @[@0.0, @1.0];

    _sheenLayer.colors = @[
        (id)[UIColor colorWithWhite:1.0 alpha:0.10 + 0.20 * s].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:0.04 + 0.08 * s].CGColor
    ];
    _sheenLayer.locations = @[@0.0, @0.48, @1.0];

    CGFloat radius = 3.0 + 15.0 * s;
    if (_blurLayer && fabs(radius - _lastBlurRadius) > 0.4) {
        id blur = LTCreateGaussianFilter(radius);
        if (blur) {
            _blurLayer.filters = @[blur];
            _lastBlurRadius = radius;
        }
    }

    [CATransaction commit];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _blurLayer.frame = self.bounds;
    _tintLayer.frame = self.bounds;
    _sheenLayer.frame = self.bounds;
    _glyphMaskLayer.frame = self.bounds;
    [CATransaction commit];
}

- (void)refreshForLabel:(UILabel *)label {
    if (!label) return;
    UIImage *maskImage = LTGlyphMaskImageForLabel(label);
    if (!maskImage) {
        self.hidden = YES;
        return;
    }

    self.hidden = NO;
    self.sourceLabel = label;
    _glyphMaskLayer.frame = self.bounds;
    _glyphMaskLayer.contentsScale = maskImage.scale;
    _glyphMaskLayer.contents = (__bridge id)maskImage.CGImage;
    [self applyGlassStyle];
}

@end

static BOOL LTGlyphFontEqual(UIFont *left, UIFont *right) {
    if (left == right) return YES;
    if (!left || !right) return NO;
    return CFEqual((__bridge CFTypeRef)left, (__bridge CFTypeRef)right);
}

static UIImage *LTGlyphMaskImageForLabel(UILabel *label) {
    if (!label || CGRectIsEmpty(label.bounds)) return nil;

    BOOL customBT = [label isKindOfClass:[BTTimeLabel class]];
    BTTimeLabel *btLabel = customBT ? (BTTimeLabel *)label : nil;
    NSString *text = (customBT && btLabel.btText.length) ? btLabel.btText : label.text;
    UIFont *font = (customBT && btLabel.btFont) ? btLabel.btFont : label.font;
    NSAttributedString *attributed = (!customBT && label.attributedText.length)
        ? label.attributedText : nil;
    if (!text.length && !attributed.length) return nil;
    if (!font) font = [UIFont systemFontOfSize:18.0 weight:UIFontWeightSemibold];

    CGFloat topInset = customBT ? btLabel.btTopInBounds : 0.0;
    CGFloat topRelBaseline = customBT ? btLabel.btTopRelBaseline : 0.0;
    CGSize size = label.bounds.size;
    NSTextAlignment alignment = label.textAlignment;

    LTGlyphMaskCache *cache = objc_getAssociatedObject(label, kLTGlassMaskCacheKey);
    if (!cache) {
        cache = [[LTGlyphMaskCache alloc] init];
        objc_setAssociatedObject(label, kLTGlassMaskCacheKey, cache,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    BOOL sameAttributed = (!attributed && !cache.attributedText) ||
        [cache.attributedText isEqualToAttributedString:attributed];
    if (cache.image &&
        [cache.text isEqualToString:text ?: @""] &&
        LTGlyphFontEqual(cache.font, font) &&
        sameAttributed &&
        CGSizeEqualToSize(cache.size, size) &&
        cache.alignment == alignment &&
        fabs(cache.topInset - topInset) < 0.01 &&
        fabs(cache.topRelBaseline - topRelBaseline) < 0.01) {
        return cache.image;
    }

    CGFloat scale = [UIScreen mainScreen].scale ?: 1.0;
    UIGraphicsBeginImageContextWithOptions(size, NO, scale);
    CGContextRef context = UIGraphicsGetCurrentContext();
    if (!context) {
        UIGraphicsEndImageContext();
        return nil;
    }

    CGContextSetFillColorWithColor(context, UIColor.whiteColor.CGColor);

    if (customBT && btLabel.btText.length && btLabel.btFont) {
        CGContextSaveGState(context);
        CGContextTranslateCTM(context, 0.0, size.height);
        CGContextScaleCTM(context, 1.0, -1.0);

        NSDictionary *attributes = @{
            (id)kCTFontAttributeName: btLabel.btFont,
            (id)kCTForegroundColorAttributeName: (__bridge id)UIColor.whiteColor.CGColor
        };
        NSAttributedString *drawn = [[NSAttributedString alloc]
            initWithString:btLabel.btText attributes:attributes];
        CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)drawn);
        if (line) {
            CGFloat ascent = 0.0, descent = 0.0, leading = 0.0;
            CGFloat lineWidth = (CGFloat)CTLineGetTypographicBounds(
                line, &ascent, &descent, &leading);

            CGFloat x = 0.0;
            if (alignment == NSTextAlignmentCenter) {
                x = floor((size.width - lineWidth) * 0.5);
            } else if (alignment == NSTextAlignmentRight) {
                x = floor(size.width - lineWidth);
            }

            CGFloat topRel = topRelBaseline > 0.0 ? topRelBaseline : font.ascender;
            CGFloat baseline = floor(size.height - topInset - topRel);
            CGContextSetTextPosition(context, x, baseline);
            CTLineDraw(line, context);
            CFRelease(line);
        }
        CGContextRestoreGState(context);
    } else {
        CGRect textRect = [label textRectForBounds:label.bounds
                          limitedToNumberOfLines:1];
        if (!CGRectIsEmpty(textRect)) {
            NSMutableParagraphStyle *paragraph = [[NSMutableParagraphStyle alloc] init];
            paragraph.alignment = alignment;

            if (attributed.length) {
                NSMutableAttributedString *drawn = [attributed mutableCopy];
                NSRange fullRange = NSMakeRange(0, drawn.length);
                [drawn addAttribute:NSForegroundColorAttributeName
                             value:UIColor.whiteColor
                             range:fullRange];
                [drawn addAttribute:NSParagraphStyleAttributeName
                             value:paragraph
                             range:fullRange];
                [drawn drawInRect:textRect];
            } else {
                NSDictionary *attributes = @{
                    NSFontAttributeName: font,
                    NSForegroundColorAttributeName: UIColor.whiteColor,
                    NSParagraphStyleAttributeName: paragraph
                };
                [text drawInRect:textRect withAttributes:attributes];
            }
        }
    }

    UIImage *image = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();

    cache.text = text ?: @"";
    cache.font = font;
    cache.attributedText = attributed;
    cache.size = size;
    cache.alignment = alignment;
    cache.topInset = topInset;
    cache.topRelBaseline = topRelBaseline;
    cache.image = image;
    return image;
}

static UIColor *LTGlassOriginalColor(UILabel *label) {
    if (!label) return nil;
    UIColor *color = objc_getAssociatedObject(label, kLTGlassTextColorKey);
    if (!color) color = objc_getAssociatedObject(label, kLTGlassBTColorKey);
    return [color isKindOfClass:[UIColor class]] ? color : nil;
}

static void LTGlassStoreTextColor(UILabel *label, UIColor *color) {
    if (!label || !color || [color isEqual:UIColor.clearColor]) return;
    objc_setAssociatedObject(label, kLTGlassTextColorKey, color,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void LTGlassRemoveLabel(UILabel *label) {
    if (!label) return;

    LTTimeGlyphGlassView *glass = objc_getAssociatedObject(label, kLTGlassViewKey);
    if (glass) {
        [glass removeFromSuperview];
        objc_setAssociatedObject(label, kLTGlassViewKey, nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    UIColor *textColor = objc_getAssociatedObject(label, kLTGlassTextColorKey);
    if ([textColor isKindOfClass:[UIColor class]] &&
        ![label.textColor isEqual:textColor]) {
        label.textColor = textColor;
    }

    if ([label isKindOfClass:[BTTimeLabel class]]) {
        BTTimeLabel *btLabel = (BTTimeLabel *)label;
        UIColor *btColor = objc_getAssociatedObject(label, kLTGlassBTColorKey);
        if ([btColor isKindOfClass:[UIColor class]] &&
            ![btLabel.btColor isEqual:btColor]) {
            btLabel.btColor = btColor;
        }
    }
}

static void LTGlassSyncLabel(UILabel *label) {
    if (!label) return;

    if (!gLTGlassEnabled || gLTGlassStrength <= 0.02 || label.hidden) {
        LTGlassRemoveLabel(label);
        return;
    }
    if (label.bounds.size.width <= 1.0 || label.bounds.size.height <= 1.0) return;

    BOOL customBT = [label isKindOfClass:[BTTimeLabel class]];
    BTTimeLabel *btLabel = customBT ? (BTTimeLabel *)label : nil;
    NSString *text = (customBT && btLabel.btText.length) ? btLabel.btText : label.text;
    if (!text.length && !label.attributedText.length) {
        LTGlassRemoveLabel(label);
        return;
    }

    UIColor *original = LTGlassOriginalColor(label);
    if (original) {
        if (customBT) {
            objc_setAssociatedObject(label, kLTGlassBTColorKey, original,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        } else {
            LTGlassStoreTextColor(label, original);
        }
    }

    // 源文字透明，只保留字形玻璃层；mask 仍由同一文本/字体/几何生成。
    if (customBT) {
        btLabel.btColor = UIColor.clearColor;
    } else {
        label.textColor = UIColor.clearColor;
    }

    LTTimeGlyphGlassView *glass = objc_getAssociatedObject(label, kLTGlassViewKey);
    if (!glass) {
        glass = [[LTTimeGlyphGlassView alloc] initWithFrame:label.bounds];
        objc_setAssociatedObject(label, kLTGlassViewKey, glass,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [label addSubview:glass];
    }
    glass.frame = label.bounds;
    glass.strength = gLTGlassStrength;
    [glass refreshForLabel:label];
}

static void LTGlassSyncAll(void) {
    LTGlassSyncLabel(gHourLabel);
    LTGlassSyncLabel(gMinuteLabel);
    LTGlassSyncLabel(gColonLabel);
}

static void LTGlassRemoveAll(void) {
    LTGlassRemoveLabel(gHourLabel);
    LTGlassRemoveLabel(gMinuteLabel);
    LTGlassRemoveLabel(gColonLabel);
}

static UIColor *LTGlassDisplayColor(UILabel *label) {
    if (!label) return nil;
    UIColor *color = LTGlassOriginalColor(label);
    return color ?: label.textColor;
}

static void LTGlassSetTimeTextColor(UILabel *label, UIColor *color) {
    if (!label || !color) return;
    LTGlassStoreTextColor(label, color);
    BOOL glassAttached = (objc_getAssociatedObject(label, kLTGlassViewKey) != nil);
    label.textColor = glassAttached ? UIColor.clearColor : color;
}

// ===== v36：iOS17 全屏专辑封面/全屏通知模态的确定性状态（三重证据：真机日志+私有头+Designer 逆向）=====
// 真机 BigTime(7).log 铁证：点音乐封面进入全屏时，锁屏出现 CSFullscreenNotificationView top=0、
// 高=屏高，碰撞回缩曾把时间连续压到 100 并保持，退出后恢复（23:00:00~23:00:15）。
// 该类属于 CoverSheet.framework，是 CSModalView 子类（通用全屏模态，音乐 item 也走它）。
// 为避免“必须恰好进入某模态”的运气成分，这里同时保留：
//  ① 视图层：全 window 扫描到的全屏模态视图（强类名 + top≈0 + 近全屏高）；
//  ② 数据层：CSListItemManager 对 com.apple.MediaRemoteUI 音乐 item 发起的模态展示回调（点封面的系统入口）；
//  ③ 状态层：CSCombinedListViewController.isShowingMediaControls / setNowPlayingItem。
static __weak UIView  *gFullscreenModalView = nil;   // 当前全屏模态视图（CSFullscreenNotificationView/CSModalView）
static __weak UIWindow *gFullscreenModalWin = nil;
static NSString      *gFullscreenModalClass = nil;
static NSTimeInterval gFullscreenModalLastSeen = 0;  // 最近一次在视图树见到全屏模态的时间（短暂动画/转场容忍）
static BOOL           gMusicItemPresent = NO;        // CSListItemManager 中存在 com.apple.MediaRemoteUI 音乐 item
static NSTimeInterval gMusicModalRequestAt = 0;      // 音乐 item 发起模态展示的时间（点封面瞬间，用于边沿触发）
static BOOL           gMusicModalArmed = NO;         // 已请求音乐全屏模态：在全屏模态视图消失前持续保持回缩
static NSTimeInterval gMusicNowPlayingAt = 0;       // setNowPlayingItem 最近时间
static BOOL           gMediaControlsShowing = NO;    // isShowingMediaControls 最近值
static NSTimeInterval gMediaControlsAt = 0;
static NSTimeInterval gFullscreenLastLog = 0;
static NSTimeInterval gFullscreenLostAt = 0;         // 全屏模态视图最近一次扫不到的时间（用于退出延迟判定）

// ===== 大封面 → 时间2连续回缩缩小到内置 iOS27 compact「时间+日期」横排的形变动画（v1.2.0-151）=====
// 时间2开启时，点音乐封面展开大封面：gHourLabel 同一个时间连续完成三件事——
//   ① HGHT 轴从基础轴(默认450)回缩到最小100（拉长字形恢复正常比例，真实字体形变）；
//   ② 整体等比缩小（按时间1字宽 / axis100 字宽实测缩放比）；
//   ③ 平移到时间1设置的位置，终点字形与时间1几何重合，观感即“时间1是由时间2缩成的”。
// 封面收起（小封面/无封面）后同一套公式反向恢复时间2。不做双 label 交叉淡入淡出（用户明确不要切换感）。
// 实现：每帧先 BTApplyTimeLayout(axis,topY) 重建该轴标准布局（其内部会把 transform 复位 identity），
//       再用“围绕标准 label center 缩放 + 动态 translation”把当前轴下的字形中心精确送到插值目标点；
//       center 始终保持标准值不动，所有位移都在 transform 里，数学可预测、无跳变。
// 153 起：compact 横排不再自带日期，直接驱动“设置项里的日期/星期” gDateLabel/gWeekLabel——
// 读它们的真实位置(Y)与字号(pointSize)，时间缩到日期左侧，整排水平居中，日期/星期用 center 平滑右移让位，
// 退出时滑回用户设置的原始位置（不再淡入淡出，避免切换不丝滑）。
// gAltTimeLabel 仅作隐藏的时间标尺（日期总开关关闭、时间单独居中时用于测宽），始终不显示。
// 仅音乐大封面(bigArt/musicExpanded)触发；全屏通知模态/上滑碰撞仍走原 HGHT 轴回缩。
static UILabel       *gAltTimeLabel = nil;  // 隐藏标尺：测时间目标宽度/缩放，不显示
static NSInteger      gAltTarget = 0;       // 目标态：0=时间2正常 1=缩到 compact 横排
static BOOL           gAltAnimating = NO;   // 是否有进行中的形变动画（可中断）
static NSTimeInterval gAltAnimStart = 0;
static const NSTimeInterval kAltDur = 0.45;  // 单次形变动画时长（秒）
// 本次动画起止状态：每次方向切换都 capture 当前真实视觉态作为 from，任意时刻反向都无缝、无跳变
static CGFloat        gAltFromAxis = 0.0, gAltToAxis = 0.0;
static CGPoint        gAltFromG, gAltToG;
static CGFloat        gAltFromS = 1.0, gAltToS = 1.0;
// 静态几何（每次启动动画时按当前文本/配置重算一次）
static CGPoint        gAltG1;               // compact 横排“时间部分”目标 ink 中心
static CGPoint        gAltGBase;            // 完整 baseAxis 拉长态字形中心（退出动画终点）
static CGFloat        gAltSEnd = 0.2;       // 终点等比缩放（=日期字号 / 时间2绘制字号）
static CGFloat        gAltW100 = 0.0;       // axis=100 时时间2字形宽度（HGHT 不影响宽度，≈baseAxis 宽）
// 当前呈现状态缓存（供动画中途反向时 capture 视觉起点）
static CGFloat        gAltCurAxis = 0.0, gAltCurS = 1.0;
static CGPoint        gAltCurVisualG;
// 153：设置项日期/星期滑动让位几何
static BOOL           gAltUseRealDate = NO;  // YES=用 gDateLabel/gWeekLabel 真实 label；NO=日期开关关闭，compact 仅居中时间
static CGPoint        gAltDateOrig, gAltWeekOrig;   // 用户设置的原始 center（按配置复刻，退出终点）
static CGPoint        gAltDateTo, gAltWeekTo;       // compact 横排目标 center
static CGPoint        gAltDateFrom, gAltWeekFrom;   // 本次动画起点 center（中途反向 capture 当前视觉）
// 171：农历不参与 compact 滑动，无 gAltLunar* 动画变量；它始终由 layoutDateWeekViews 固定在用户设置位置。
static CGFloat        gAltCurE = 0.0;              // 当前动画 ease 进度（供 refreshTexts 重放日期位置）
static CGFloat        gAltDateDeltaY = 0.0, gAltWeekDeltaY = 0.0; // 日期/星期 ink 中心相对 center 的 δ
static CGFloat        gAltDateSize = 18.0;         // 日期实际 pointSize（时间缩放对齐用）
// 日期总开关关闭时：compact 只显示居中时间，垂直位置用内置常量（无日期可跟随）
static const CGFloat  kBTCompactCenterY = 72.0;  // 纯时间横排字形 ink 中心 y
static const CGFloat  kBTCompactTimeSize = 17.0; // 时间标尺字号（测宽/缩放用）
// 153 正常路径：时间与日期的间距（iOS27 风格，不挨着），按日期字号比例并 clamp。
// 170：真机反馈 0.72（18pt→13pt）略近，加到 0.90（18pt→16.2pt）、下限 12。
static const CGFloat  kBTCompactGapTDRatio = 0.90; // 时间-日期 gap = 日期字号 × 0.90（18pt→16.2pt）
static const CGFloat  kBTCompactGapTDMin = 12.0;   // 时间-日期 gap 下限
// 170：compact 横排里日期与星期是同一组（iOS27 “Dec 16 Wed.”），固定紧凑间距，
// 不沿用用户在正常锁屏设置的远距离——无论星期被调多远，切大封面都拉回日期后面。
// 169 先用 6.5pt（字号×0.36），170 压到 2pt，真机仍觉远，172 按用户要求压到 0.5pt。
static const CGFloat  kBTCompactGapDW = 0.5;       // 日期-星期紧凑间距（pt，文本排版边缘间距）

// ===== v37：音乐大封面/长看展开的多信号确定性检测（真机 BigTime(8).log 驱动）=====
// v36 教训：点音乐封面在 iOS17 走“锁屏内联长看/远程场景宿主”，并不出现 CSFullscreenNotificationView；
// 旧连续碰撞映射在 overlap=97 时只把轴压到 312.6，用户要的是大封面态直接 100。
// 这里把 CoverSheet 进程内所有能反映“音乐展开”的系统状态全部观测起来（只读，不改系统返回值），
// 并加严格门控的几何兜底；每个信号命中都写 [MUSIC-STATE]/[MUSIC-EXPAND]，真机一次即可校准。
static BOOL           gMusicLongLookShowing = NO;     // CSCombinedListViewController.isPresentingNotificationInLongLook
static NSTimeInterval gMusicLongLookAt = 0;
static BOOL           gMusicSupplementaryShowing = NO; // CSListItemManager.isPresentingSupplementaryContent
static NSTimeInterval gMusicSupplementaryAt = 0;
static BOOL           gMusicAdjunctVisible = NO;      // adjunctListViewController:updatedNowPlayingVisbility:
static NSTimeInterval gMusicAdjunctAt = 0;
static NSInteger      gMusicActivityMode = -1;        // CSActivityItemViewController setPresentationMode: 枚举原值
static NSTimeInterval gMusicActivityModeAt = 0;
static long long      gMusicMediaLayout = -1;         // CSMediaControlsViewController willChangeToLayout 枚举原值
static NSTimeInterval gMusicMediaLayoutAt = 0;
static NSTimeInterval gMusicInteractionAt = 0;       // significantUserInteractionBeganForItem（点按音乐 item）
static NSTimeInterval  gLastKickAt = 0;              // 158：KickLink 同一物理触摸多入口(UIWindow/PLPlatter/interactionBegan)去重
static NSTimeInterval gMusicExpandLastLog = 0;
static NSTimeInterval gMusicStructDumpAt = 0;
static __weak UIView  *gMusicBigContentView = nil;    // 音乐大内容宿主（远程场景/展开 platter/LongLook）
static CGFloat        gMusicBigContentW = 0.0;
static CGFloat        gMusicBigContentH = 0.0;
static NSTimeInterval gMusicBigContentAt = 0;
// 通知+音乐共存检测（真机 LockTime.log 07:04 铁证）：共存时音乐卡被系统整体上移到 top≈315/345，
// v39 绝对 top 锚点失效，需改用卡片高度二态；由 Poll 低频扫描更新，tick 读取。
static BOOL           gNotifCoexist = NO;             // 最近 Poll：音乐卡与其他通知共存
static NSInteger      gNotifCellTotal = 0;            // 诊断：可见 NCNotificationListCell 数
static NSInteger      gNotifNormalCount = 0;          // 诊断：普通通知内容视图数（ShortLook/LongLook）
static NSTimeInterval gNotifCoexistAt = 0;
static NSTimeInterval gAltDecideLastLog = 0;          // [ALT-DECIDE] 限频诊断日志时间戳

// ===== 162：封面触摸零延迟预判 + compact 字重匹配 =====
// 远程场景黑盒下 SpringBoard 看不到封面图视图，系统动画顺序是“封面图先放大显示 → 外层 PLPlatterView
// 卡片高度后移动（跨进程布局同步，真机滞后约 455ms）→ 几何状态机确认 → 时间才缩小”。纯等 cardH 必然滞后。
// 162 用触摸坐标在手指落下瞬间判定是否点在“封面图区域”（唯一可区分封面/按钮的信号），命中即预判启动
// 时间动画（0ms），随后由真实 cardH 几何权威确认/接管；点暂停/切歌/进度/空白坐标不在封面区，绝不预判。
static CGRect        gLastCardRect = CGRectZero;       // tick 每帧缓存的主卡 window 坐标矩形（触摸瞬间读）
static __weak UIWindow *gLastCardWin = nil;            // 主卡所在 window（坐标系统一校验，防多 window 错位）
static NSTimeInterval gLastCardRectAt = 0;
static BOOL           gTapCoverIntent = NO;             // 本次触摸命中封面区域、已武装预判
static NSInteger      gTapCoverDir = 0;                 // 预判方向：+1=预期展开(ENTER) / -1=预期收起(EXIT)
static NSTimeInterval gTapCoverAt = 0;                   // 预判武装时刻
static CGFloat        gTapCoverX = -1, gTapCoverY = -1; // 最近一次封面区触摸坐标（诊断）
static CGFloat        gTapBaseH = 0.0;                  // 触摸瞬间锁定的卡片高度（撤销判定基准，不受慢启动刷新影响）
// compact 横排小时间字重：axs66 wght 轴在 ENTER 时从 gBTWeight 插值到与设置项日期一致的目标值，EXIT 插值回。
static CGFloat        gAltCompactWeight = 0.0;         // compact 终态目标 wght（0=尚未计算，用 gBTWeight）
static CGFloat        gAltWeightCur = 0.0;              // 当前帧实际应用的 wght（0=用 gBTWeight）
static CGFloat        gAltFromWeight = 0.0;             // 本次动画起点 wght（中途反向 capture）

// ===== 175：时间1（普通自定义时间）音乐大封面 / 通知遮挡 → compact 横排（独立于时间2 BTAlt，互不影响）=====
// 时间1 是普通 UILabel（非 axs66 拉长字体），没有 HGHT 轴形变：compact 时只做“平移 + 等比缩放对齐日期字号”，
// 日期/星期滑动到同一行。拆分时钟/分钟时保留 HH/mm 双 label：分钟滑到时钟后、冒号淡入、两者各自等比缩小（177）。
static BOOL           gTime1Compact = YES;              // 面板开关 Time1Compact（默认开）
static BOOL           gLTAltTarget = NO;               // 目标态：NO=时间1用户布局，YES=compact 横排
static BOOL           gLTAltAnimating = NO;
static NSTimeInterval gLTAltAnimStart = 0;
static CGFloat        gLTAltCurE = 0.0;
static CGFloat        gLTTimeSize = 18.0;               // 时间1 时钟字号（applyStyles 缓存，缩放对齐日期用）
static CGPoint        gLTTimeStdCenter;                 // 时间 label 标准 center（transform=identity，placeCentered 后缓存）
static CGPoint        gLTTimeFromG, gLTTimeToG;         // 时间 ink 中心 from/to
static CGPoint        gLTTimeOrigG;                    // 时间标准 ink 中心（EXIT 终点，=标准 center+inkδ）
static CGPoint        gLTTimeCompactG;                 // compact 横排时间 ink 中心（ENTER 终点）
static CGFloat        gLTTimeFromS, gLTTimeToS;          // 时间等比缩放 from/to
static CGFloat        gLTTimeCompactS = 1.0;            // compact 横排时间缩放（ENTER 终点）
static CGFloat        gLTTimeCurS = 1.0;
static CGPoint        gLTTimeCurVisualG;               // 每帧记录的当前视觉 ink 中心（sEnd=1 时 transform=identity 无法反解，必须靠它 capture 反向，防 EXIT 跳变）
static NSTimeInterval gLTAltDecideLastLog = 0;         // [LT-DECIDE] 限频诊断
static NSTimeInterval gLTIdleSince = 0;                 // 无卡片/非compact/无动画的起始时间（延迟停 link 省电）
static BOOL           gLTUseRealDate = NO;              // 日期总开关开且有文本：日期/星期参与横排
static CGPoint        gLTDateOrig, gLTWeekOrig;         // 用户设置的原始 center（退出终点）
static CGPoint        gLTDateTo, gLTWeekTo;             // compact 横排目标 center
static CGPoint        gLTDateFrom, gLTWeekFrom;         // 本次动画起点 center（中途反向 capture）
static CGFloat        gLTDateDeltaY, gLTWeekDeltaY;     // 日期/星期 ink 中心相对 frame center 的 y 补偿
static CGFloat        gLTDateSize = 18.0;
static NSInteger      gLTCandidateFrames = 0;           // 遮挡/大封面候选连续帧（3 帧防抖，防卡片滑入瞬间误触发）
static BOOL           gLTCandidate = NO;
// 177：拆分模式 compact 双 label 协同（分钟滑到时钟后 + 冒号淡入 + 各自等比缩小）。
// 时钟复用上面的 gLTTime* 变量；分钟用下面一组同构变量；冒号无用户位，只在横排目标位淡入淡出。
static CGFloat        gLTMinSize = 18.0;                // 分钟字号（applyStyles 缓存）
static CGPoint        gLTMinStdCenter;                  // 分钟标准 center（placeCentered 后缓存）
static CGPoint        gLTMinOrigG;                      // 分钟标准 ink 中心（EXIT 终点）
static CGPoint        gLTMinCompactG;                   // 分钟 compact 目标 ink 中心
static CGPoint        gLTMinFromG, gLTMinToG;
static CGFloat        gLTMinFromS, gLTMinToS, gLTMinCompactS = 1.0, gLTMinCurS = 1.0;
static CGPoint        gLTMinCurVisualG;                 // 分钟每帧视觉 ink 中心（反向 capture）
static CGPoint        gLTColonCenter;                  // 冒号 compact 目标 center（y 已按 inkδ 补偿）
static CGFloat        gLTColonSize = 18.0;              // 冒号字号（=compact 视觉字号）
static CGFloat        gLTColonFromAlpha = 0.0;          // 冒号本次动画起点 alpha（反向无缝）

// ===== v39：MRU 媒体框架进程内确定性状态（根治 v37/v38 几何误判）=====
// 真机截图（21:56）证实：大封面是悬浮在控制条上方的远程场景图层，控制条 PLPlatterView 在
// 大/小封面两种态下都是 ~300x137@bottom587，几何完全相同——所以 bottom/top/高度都无法区分。
// 唯一可靠的是媒体框架自身的布局/展开状态。MRUNowPlayingViewController / MRUCoverSheetViewController
// 作为子 VC 存在于 SpringBoard 进程（CSMediaControlsViewController 持有 _mediaRemoteViewController），
// 其 layout(long long) / showArtworkView(BOOL) / didSelectArtworkView: 是进程内真实对象状态。
static long long      gMRUNowPlayingLayout = LLONG_MIN; // MRUNowPlayingViewController.layout 最近值
static NSTimeInterval gMRUNowPlayingLayoutAt = 0;
static BOOL           gMRUShowArtwork = NO;             // MRUNowPlayingViewController.showArtworkView
static NSTimeInterval gMRUShowArtworkAt = 0;
static long long      gMRUCoverLayout = LLONG_MIN;      // MRUCoverSheetViewController.layout 最近值
static NSTimeInterval gMRUCoverLayoutAt = 0;
static NSTimeInterval gMRUArtworkTapAt = 0;            // didSelectArtworkView: 点封面瞬间
static BOOL           gMRUExpandedContent = NO;         // didTransitionToExpandedContentMode:
static NSTimeInterval gMRUExpandedContentAt = 0;
static BOOL           gInlineRemoteVisible = NO;       // CSRemoteContentInlineManager.isInlineRemoteContentVisible
static NSTimeInterval gInlineRemoteAt = 0;
static BOOL           gModalRemoteContent = NO;        // CSCoverSheetViewController._isPresentingModalRemoteContent
static NSTimeInterval gModalRemoteAt = 0;
static BOOL           gMainPageLongLook = NO;          // CSMainPageContentViewController.isPresentingNotificationInLongLook
static NSTimeInterval gMainPageLongLookAt = 0;
static BOOL           gMainPageMediaShowing = NO;       // CSMainPageContentViewController.isShowingMediaControls
static NSTimeInterval gMainPageMediaAt = 0;
// v39 展开态维持：任一权威展开信号命中即置位，由“收起信号/超时”解除，避免动画中途抖动。
static BOOL           gMusicCoverExpanded = NO;
static NSTimeInterval gMusicCoverExpandedAt = 0;
static NSTimeInterval gMusicCoverCollapsedAt = 0;
static NSTimeInterval gMRUEnumDumpAt = 0;              // 运行时枚举 MRU 实例的节流
static long long      gMRUCompactLayout = LLONG_MIN;   // 首次见到的 MRU layout（紧凑基线）
static long long      gMRUCoverCompactLayout = LLONG_MIN;

// ===== v39 几何二态稳定状态机（真机 BigTime.log 03:26:57-03:27:10 点按因果铁证）=====
// 每次点按封面，音乐主卡宿主 CSActivityItemContentView/PLPlatterView 在两态间精确切换：
//   · 小封面紧凑态：300x167 @ y420（卡片含小封面+歌名+进度+按钮，整体上移）→ 时间应恢复拉长 450；
//   · 大封面展开态：300x137 @ y450（大封面独立悬浮到时间区域，底部只剩控制条，贴底）→ 时间应缩到 100。
// 两态 bottom 都≈587（故 v38 bottom 锚点恒真、一开音乐就 100，错误）；top/height 差 30pt。
// 动画中间态会出现 y326/y360/y376、h144/160 等，故用“候选态连续稳定 0.25s 才翻转”的迟滞状态机。
static BOOL           gMusicGeomExpanded = NO;          // 几何判定的当前稳定态（YES=大封面→缩100）
static BOOL           gMusicGeomCandidate = NO;        // 候选态值
static NSInteger      gMusicGeomCandidateFrames = 0;    // 候选态连续帧数（3帧防抖）
static CGFloat        gMusicGeomLastTop = -1.0;
static CGFloat        gMusicGeomLastH = 0.0;
static BOOL           gTickFromPoll = NO;        // 154：本次 tick 是否由 Poll 兜底(nil)驱动，否则为 displayLink 60fps

// 157：presentation 实时几何趋势基准。系统封面大小切换走 CA 动画，动画期间 model layer 的 frame
// 保持旧值、仅 presentationLayer 渐变，旧代码读 model 要等动画结束(~400ms)才翻转。tick 改读
// presentation 实时矩形后，用“相对动画前稳定高度的偏离”在动画早期就判定方向，且翻转后不会反向抖动。
static CGFloat        gMusicGeomBaseH = 0.0;          // 最近稳定态卡片高度（动画前基准）
static CGFloat        gMusicGeomBaseTop = 0.0;        // 最近稳定态 top
static CGFloat        gMusicGeomPrevH = 0.0;          // 上一帧高度（稳定检测/帧间趋势）
static NSInteger      gMusicGeomStableFrames = 0;     // 高度连续稳定帧计数（~4 帧刷新基准）
static NSInteger      gMusicGeomTrend = 0;            // 157：帧间高度趋势，>0 连续上升帧数，<0 连续下降帧数
// 157：主卡持续消失宽限。音乐被系统杀后台/手动划掉时 removeItem 可能不触发或被刷新覆盖，
// 用“主卡几何连续消失 0.6s”兜底清身份并退出 compact，修复时间永久停在小时间。
static NSTimeInterval gMusicMainCardLostAt = 0.0;     // 主卡首次消失时刻；0=当前在
static BOOL           gMusicMainCardGone = NO;        // 持续消失超过宽限，强制退出 compact
static NSTimeInterval gMusicTouchDiagAt = 0.0;       // 157：未命中音乐卡判定的锁屏触摸诊断限频

// 154：距最近一次点按音乐卡(interactionBegan)的毫秒数；未点按返回 -1。用于量化“点击→时间动画启动”延迟。
static CGFloat BTMSinceInteraction(void) {
    if (gMusicInteractionAt <= 0.0) return -1.0;
    return ([NSDate timeIntervalSinceReferenceDate] - gMusicInteractionAt) * 1000.0;
}

// 按指定 HGHT 轴实测“00:00”字形高度（碰撞几何用）；失败时用与 BTApplyTimeLayout 一致的经验公式兜底。
// 必须放在 gBTSize/gBTWidth/gBTWeight 全局声明之后。
static CGFloat BTMeasureAxisGlyphH(CGFloat axis) {
    if (gBTSize <= 0.0) return 0.0;
    UIFont *f = BTMakeVariableFont(gBTSize, axis, gBTWidth, gBTWeight);
    CGFloat h = f ? BTMeasureGlyphBounds(f, NULL, NULL) : 0.0;
    if (h <= 0.0) {
        CGFloat factor = 0.73 + MAX(0.0, axis - 100.0) * 0.0052;
        h = gBTSize * factor;
    }
    return h;
}

// ===================== 系统锁屏小组件（widget）移动状态 =====================
// 只移动系统原生锁屏小组件/封面卡片；本插件自定义的时间/日期/星期/文本标签始终不受影响。
// 小组件垂直偏移（数值模式）：正下移 / 负上移 / 0 原位
static CGFloat gWidgetOffset = 0;
static NSInteger gWidgetDiagCount = 0;
// 防闪回：CSProminentEmptyElementView setFrame: 拦截改写中的重入标志（见 hook 区）
static BOOL ltApplyingWidgetFrame = NO;
// 缓存每个被移动视图的系统原始 frame（associatedObject），始终基于原始 frame 叠加，避免反复累加漂移
static void *kWidgetOriginalFrameKey = &kWidgetOriginalFrameKey;
// 首次命中后缓存的已跟踪视图指针：布局/解锁动画期间先对缓存指针重放，不依赖每次重新按类名发现，
// 防止系统切换层级后类名匹配失败导致一帧空隙闪回原生位置。
static NSHashTable<UIView *> *gTrackedWidgets = nil;

// ===================== 原生锁头图标（LOCKGlyph）位置 / 缩放状态 =====================
// 面板合并项 LockXY = “X,Y”，语义为“相对系统原生 center 的偏移量(pt)”：0,0 沿用原位，
// 如 0,18 表示整体下移 18pt；LockScale=1 不缩放（<1 缩小，>1 放大）。
// 位移写 center（superview 坐标系内固定偏移，不做 window 坐标转换），缩放只走 transform；
// 解锁时不 restore，锁头作为子视图在 superview 内保持偏移并跟随父容器上滑/淡出一起飞走。
// 注意：不要把平移塞进 transform——系统 layout 设 frame 时会反算 center 把平移抵消（167 教训）。
static CGFloat gLockX = 0;
static CGFloat gLockY = 0;
static CGFloat gLockScale = 1.0;
// 解锁信号诊断：记录最近一次解锁时间戳，供解锁瞬间坐标日志关联（不参与任何还原逻辑）。
static NSTimeInterval gLockUnlockSignalAt = 0;
static NSInteger gLockDiagCount = 0;
static NSInteger gLockUnlockDiagCount = 0;
static NSHashTable<UIView *> *gTrackedLocks = nil;

// ===================== 文本特征识别 =====================
static BOOL matchesTimeText(NSString *s) {
    if (!s.length) return NO;
    NSPredicate *p = [NSPredicate predicateWithFormat:@"SELF MATCHES %@", @"^\\d{1,2}:\\d{2}$"];
    return [p evaluateWithObject:s];
}

static BOOL matchesDateText(NSString *s) {
    if (!s.length) return NO;
    NSPredicate *p = [NSPredicate predicateWithFormat:@"SELF MATCHES %@", @"^\\d{1,2}月\\d{1,2}日.*"];
    return [p evaluateWithObject:s];
}

static BOOL matchesWeekText(NSString *s) {
    if (!s.length) return NO;
    static NSSet *weeks = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        weeks = [NSSet setWithArray:@[@"周日", @"周一", @"周二", @"周三", @"周四", @"周五", @"周六"]];
    });
    return [weeks containsObject:s];
}

// 原生解锁提示文字特征（中文 / 英文 Face ID、Touch ID、密码键盘、widget 编辑模式各状态文案）。
// 本轮放弃自定义解锁文字：命中即隐藏系统原生提示；短词（“编辑”）由调用处再用底部区域位置二次限定，避免误伤通知列表。
static BOOL matchesUnlockHintText(NSString *s) {
    if (!s.length) return NO;
    NSArray *keywords = @[@"轻扫以解锁", @"向上轻扫", @"向下看", @"轻扫", @"上滑", @"看一眼",
                          @"Face ID", @"FaceID", @"Touch ID", @"密码", @"解锁", @"打开",
                          @"输入密码", @"轻点", @"编辑",
                          @"swipe up", @"Swipe up", @"swipe", @"Swipe", @"Unlock", @"unlock",
                          @"to open", @"to unlock", @"Authenticate", @"authenticate", @"Unlock with"];
    for (NSString *k in keywords) if ([s containsString:k]) return YES;
    return NO;
}

// 仅短词“编辑”单独出现时，需要额外位置判定，避免把通知/桌面里的同名按钮一并隐藏。
static BOOL isShortUnlockKeyword(NSString *s) {
    return [s isEqualToString:@"编辑"];
}

// 锁屏电量 / 充电文字特征：覆盖纯百分比（82%）、“目前电量 68%”整句、“充电中/已充满”及英文文案；
// 状态栏电量由调用处 inStatusBar 排除。
static BOOL matchesBatteryPercentText(NSString *s) {
    if (!s.length) return NO;
    NSString *trimmed = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    // 纯百分比数字
    NSPredicate *p = [NSPredicate predicateWithFormat:@"SELF MATCHES %@",
                      @"^\\s*(电量\\s*)?\\d{1,3}\\s*%\\s*$"];
    if ([p evaluateWithObject:trimmed]) return YES;
    // 整句含数字与 %（如“目前电量 68%”“电量剩余 82%”）
    if ([trimmed containsString:@"%"] && [trimmed rangeOfCharacterFromSet:[NSCharacterSet decimalDigitCharacterSet]].location != NSNotFound) return YES;
    // 充电 / 电量 / 剩余关键词（不含“电池”：系统低电量弹窗“电池电量低”会命中，v72 实测误隐藏弹窗文字）
    NSArray *kw = @[@"电量", @"充电", @"剩余", @"battery", @"Battery", @"charging", @"Charging", @"percent", @"Percent"];
    for (NSString *k in kw) if ([trimmed containsString:k]) return YES;
    static NSSet *chargeWords = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        chargeWords = [NSSet setWithArray:@[@"已充满", @"已充满电", @"充电中", @"Charging", @"Charged", @"Fully charged"]];
    });
    return [chargeWords containsObject:trimmed];
}

// 真机日志（BigTime(9).log，v1.0.0-28 段）实证的两个原生提示词容器：
//  - CSProminentTextElementView > _UIAnimatingLabel（顶部主提示，旧父链，已能藏）
//  - CSTeachableMomentsContainerView > UIView > SBUILegibilityLabel > UILabel（教学提示，
//    frame 0,0 被状态栏坐标判定误排除，是“一闪而过没藏住”的主体）
static BOOL isHintContainerClass(NSString *cls) {
    return [cls isEqualToString:@"CSTeachableMomentsContainerView"] ||
           [cls isEqualToString:@"CSProminentTextElementView"];
}

// 沿父链判断视图是否位于某个原生提示词容器内（绕过局部 frame 0,0 / 状态栏坐标误判）
static BOOL insideHintContainer(UIView *v) {
    UIView *node = v;
    while (node) {
        if (isHintContainerClass(NSStringFromClass([node class]))) return YES;
        node = node.superview;
    }
    return NO;
}

// 前向声明：沿父链判断视图是否位于系统原生锁屏小组件卡片内部（定义见 widget 模块，用于
// 充电大图标隐藏时排除 widget 内部图片，避免误隐藏小组件预览内容）。
static BOOL insideWidgetContainer(UIView *v);

// 真机日志实证：锁屏底部状态条 CSFixedFooterView > CSStatusTextView 承载电量文字与电池图标
// （其内 SBUILegibilityShadowView > UIImageView 27×36 即电池图标）。只识别这条底部状态链，
// 不沿链回溯隐藏上层大容器，避免连带整棵子树。
static BOOL insideBatteryStatusChain(UIView *v) {
    UIView *node = v;
    while (node) {
        NSString *cls = NSStringFromClass([node class]);
        if ([cls isEqualToString:@"CSStatusTextView"] ||
            [cls isEqualToString:@"CSFixedFooterView"]) return YES;
        node = node.superview;
    }
    return NO;
}

// 通知列表 / 通知卡片祖先判定：提示词与电量文字规则都不得命中通知内短信 / 卡片文本（口径：不碰通知列表）
static BOOL insideNotificationChain(UIView *v) {
    UIView *node = v;
    while (node) {
        NSString *cls = NSStringFromClass([node class]);
        if ([cls hasPrefix:@"NCNotification"] || [cls hasPrefix:@"CSCombinedList"]) return YES;
        node = node.superview;
    }
    return NO;
}

// 系统密码输入界面祖先判定：真机日志（LockTime(6/7).log，v180 修复）实证 iOS17 密码界面整棵子树都在
// SBUIPasscodeLockViewSimpleFixedDigitKeypad 内——含顶部“输入密码”标题（…>SBUIPasscodeLockView…>UIView>UILabel，
// frame y=101）、SBUIPasscodeBiometricAuthenticationView>SBUIPasscodePillButton 内“使用密码”按钮、
// SBUIPasscodeLockNumberPad 数字键盘。密码界面是系统安全界面，插件绝不隐藏其中任何元素，也不参与提示词/电量规则，
// 避免 matchesUnlockHintText 命中“密码/输入密码”把密码界面顶部提示误藏。
static BOOL insidePasscodeChain(UIView *v) {
    UIView *node = v;
    while (node) {
        if ([NSStringFromClass([node class]) hasPrefix:@"SBUIPasscode"]) return YES;
        node = node.superview;
    }
    return NO;
}

// 锁屏底部快捷操作区（手电筒 / 相机）祖先判定：真机日志实证该区按钮内 UIImageView(30×30) 位于
// CSQuickActionsView > CSQuickActionsButton，不得被充电大图标规则误隐藏。
static BOOL insideQuickActions(UIView *v) {
    UIView *node = v;
    while (node) {
        NSString *cls = NSStringFromClass([node class]);
        if ([cls hasPrefix:@"CSQuickActions"]) return YES;
        node = node.superview;
    }
    return NO;
}

static NSString *viewPath(UIView *v) {
    NSMutableArray *parts = [NSMutableArray array];
    UIView *cur = v;
    while (cur) {
        [parts insertObject:NSStringFromClass([cur class]) atIndex:0];
        cur = cur.superview;
    }
    return [parts componentsJoinedByString:@" > "];
}

// 诊断：逐层输出类名 / frame / transform 平移与缩放 / alpha / hidden，定位真正参与锁屏位移动画的容器
static NSString *describeViewChain(UIView *v) {
    NSMutableArray *parts = [NSMutableArray array];
    UIView *cur = v;
    NSInteger depth = 0;
    while (cur && depth < 12) {
        CGAffineTransform t = cur.transform;
        [parts addObject:[NSString stringWithFormat:
            @"%@{frame=%@,tx=%.1f,ty=%.1f,sx=%.2f,sy=%.2f,alpha=%.2f,hidden=%d}",
            NSStringFromClass([cur class]),
            NSStringFromCGRect(cur.frame),
            t.tx, t.ty, t.a, t.d, cur.alpha, cur.isHidden]];
        cur = cur.superview;
        depth++;
    }
    return [parts componentsJoinedByString:@"  >>  "];
}

// 统一取标签文本：普通 text 优先，缺失时回退富文本 string（iOS17 锁屏可能用 attributedText）
static NSString *labelText(UILabel *lab) {
    if (lab.text.length) return lab.text;
    return lab.attributedText.string;
}

// 通用取视图文本：兼容非 UILabel 容器/按钮上的 text / attributedText（原生解锁提示可能挂在按钮或私有控件内）
static NSString *viewText(id v) {
    if ([v respondsToSelector:@selector(text)]) {
        NSString *t = [v performSelector:@selector(text)];
        if (t.length) return t;
    }
    if ([v respondsToSelector:@selector(attributedText)]) {
        NSAttributedString *at = [v performSelector:@selector(attributedText)];
        if (at.length) return at.string;
    }
    return nil;
}

static BOOL isStatusBarOrSwitcher(UIView *v) {
    NSString *cls = NSStringFromClass([v class]);
    if ([cls containsString:@"StatusBar"]) return YES;
    if ([viewPath(v) containsString:@"StatusBar"]) return YES;
    UIWindow *win = v.window;
    if (win && [NSStringFromClass([win class]) containsString:@"Switcher"]) return YES;
    return NO;
}

// ===================== 农历（并入日期日历组） =====================
// 农历字符串由 Sources/lunar.m 的 ltLunarCarrierDateString() 提供（公历→农历月日，不含生肖年）。
// 这里只保留“取当天农历文本”的轻量缓存，供日期组的独立农历标签使用；不再替换状态栏运营商。

// ===================== 全屏容器/锚点辅助 =====================
// 沿标签父链选择全屏容器作为兜底：从标签往上，第一个高度 ≥75% 屏高的节点即停（低层优先），
// 避免一路爬到静态 window 而脱离锁屏动画层级。
static UIView *fullscreenAncestor(UIView *label) {
    CGFloat screenH = [UIScreen mainScreen].bounds.size.height;
    UIView *node = label;
    while (node.superview) {
        node = node.superview;
        if (node.bounds.size.height >= screenH * 0.75) return node;
    }
    return label.superview;
}

// 校正锚点：若所选视图（或其某层祖先）被隐藏，向上移动到第一个自身可见的全屏层，
// 避免容器挂进 hidden=YES 的子树导致整组标签不渲染。
static UIView *visibleAnchor(UIView *anchor) {
    CGFloat screenH = [UIScreen mainScreen].bounds.size.height;
    UIView *node = anchor;
    while (node) {
        if (!node.isHidden && node.bounds.size.height >= screenH * 0.50) return node;
        node = node.superview;
    }
    return anchor;
}

// 返回标签父链：索引 0 = 直接 superview，末尾 = window
static NSArray<UIView *> *superviewChain(UIView *label) {
    NSMutableArray<UIView *> *chain = [NSMutableArray array];
    UIView *node = label.superview;
    while (node) { [chain addObject:node]; node = node.superview; }
    return chain;
}

// 多条父链的最近共同祖先（共同父容器，与原生标签同层级，随该容器一起上滑/视差动画）
static UIView *commonAncestorOfChains(NSArray<NSArray<UIView *> *> *chains) {
    if (chains.count == 0) return nil;
    if (chains.count == 1) return chains[0].firstObject;
    NSUInteger minLen = NSNotFound;
    for (NSArray *c in chains) minLen = MIN(minLen, c.count);
    UIView *common = nil;
    for (NSUInteger i = 0; i < minLen; i++) {
        UIView *ref = chains[0][i];
        BOOL same = YES;
        for (NSArray *c in chains) { if (c[i] != ref) { same = NO; break; } }
        if (!same) break;
        common = ref;
    }
    return common;
}

// ===================== 窗口收集 =====================
static NSMutableSet *collectWindows(void) {
    UIApplication *app = [UIApplication sharedApplication];
    NSMutableSet *windows = [NSMutableSet set];
    // iOS 15+ 弃用 app.windows，统一从 connectedScenes 取窗口
    for (UIScene *sc in app.connectedScenes)
        if ([sc respondsToSelector:@selector(windows)])
            for (UIWindow *w in [(id)sc windows]) [windows addObject:w];
    return windows;
}

static UIWindow *bestDisplayWindow(void) {
    UIWindow *best = nil;
    for (UIWindow *w in collectWindows()) {
        if (w.isHidden) continue;
        if (!best || w.bounds.size.height > best.bounds.size.height) best = w;
    }
    return best;
}

// ===================== 文本刷新 =====================
// 178 省电：文本未变化时跳过 UILabel setText，避免静止锁屏每 0.12s 触发无谓的布局/重绘。
// 样式（字体/颜色/字号）变化走 applyStyles 主动 setNeedsDisplay，不依赖这里的文本赋值。
static inline BOOL LTSetTextIfChanged(UILabel *label, NSString *newText) {
    if (!label) return NO;
    NSString *cur = label.text;
    if ((cur.length == 0 && newText.length == 0) || [cur isEqualToString:newText]) return NO;
    label.text = newText;
    return YES;
}

// 180：拆分标准态严格锚定——时钟 HH / 分钟 mm 各自锁定独立中心（用户权威意图：两个都单独以中间点
// 为基准，数字变化时各自围绕自己的中心向左右对称扩展，中心永不漂移）。refreshTexts 文本变化后调用，
// 兜底任何运行时路径（系统布局 / 复用 / 残留 transform）对 center 的改动。
// compact 横排期间（gLTAltTarget/gLTAltAnimating 或 transform 非 identity）由 LTAlt 引擎接管，这里绝不覆盖。
static void LTAnchorSplitStandard(void) {
    if (gTimeActive != 1 || !gTimeSplit || !gHourLabel || !gMinuteLabel) return;
    if (gLTAltTarget || gLTAltAnimating) return;
    if (!CGAffineTransformIsIdentity(gHourLabel.transform) ||
        !CGAffineTransformIsIdentity(gMinuteLabel.transform)) return;
    if (gLTTimeStdCenter.x <= 0.0 || gLTTimeStdCenter.y <= 0.0 ||
        gLTMinStdCenter.x <= 0.0 || gLTMinStdCenter.y <= 0.0) return;
    // 标准态 frame 在 applyStyles 已按整屏宽 + 正确高度布好且无约束，这里只需把 center 钉回缓存的独立中心。
    gHourLabel.center = gLTTimeStdCenter;
    gMinuteLabel.center = gLTMinStdCenter;
}

// 180：拆分几何诊断（仅在 HH/mm 文本变化时写，每分钟至多一条，不刷屏）。
// 真机定位“改变时间时偏”：对比 label 实际 center 与缓存标准中心、label 宽度、transform、compact 状态。
static void LTLogSplitAnchor(BOOL hChanged, BOOL mChanged) {
    if (!gHourLabel || !gMinuteLabel) return;
    writeLog([NSString stringWithFormat:
        @"[LT-SPLIT] hChg=%d mChg=%d HH='%@' w=%.1f c=(%.1f,%.1f) tf=(%.2f,%.2f) | mm='%@' w=%.1f c=(%.1f,%.1f) tf=(%.2f,%.2f) | stdH=(%.1f,%.1f) stdM=(%.1f,%.1f) target=%d anim=%d",
        hChanged ? 1 : 0, mChanged ? 1 : 0,
        gHourLabel.text ?: @"", gHourLabel.bounds.size.width,
        gHourLabel.center.x, gHourLabel.center.y, gHourLabel.transform.a, gHourLabel.transform.d,
        gMinuteLabel.text ?: @"", gMinuteLabel.bounds.size.width,
        gMinuteLabel.center.x, gMinuteLabel.center.y, gMinuteLabel.transform.a, gMinuteLabel.transform.d,
        gLTTimeStdCenter.x, gLTTimeStdCenter.y, gLTMinStdCenter.x, gLTMinStdCenter.y,
        gLTAltTarget ? 1 : 0, gLTAltAnimating ? 1 : 0]);
}

static void refreshTexts(void) {
    if (gTimeActive == 0) restoreNativeTime();   // 时间1 关闭：每次刷新兜底恢复原生时间
    if (gHourLabel) {
        if (gTimeActive == 0) {
            // 时间1 关闭：不显示时间
            gHourLabel.hidden = YES;
            if (gMinuteLabel) gMinuteLabel.hidden = YES;
        } else if (gTimeActive == 1 && gTimeSplit) {
            // 时间1 拆分：时钟 / 分钟两个独立标签，中间平时不显示冒号。
            // 177：compact 横排期间也不合并文本——由 LTAlt 引擎驱动分钟 label 滑到时钟后、
            // 冒号 label 淡入、两个 label 各自等比缩小；这里始终保持 HH / mm 双文本。
            gHourLabel.hidden = NO;
            BOOL hChanged = LTSetTextIfChanged(gHourLabel, ltHourString());
            BOOL mChanged = NO;
            if (gMinuteLabel) {
                gMinuteLabel.hidden = NO;
                mChanged = LTSetTextIfChanged(gMinuteLabel, ltMinuteString());
            }
            // 180：文本变化后严格锚定两个独立中心并记录几何（compact 动画期间锚定函数内部自动跳过）
            if (hChanged || mChanged) {
                LTAnchorSplitStandard();
                LTLogSplitAnchor(hChanged, mChanged);
            }
        } else {
            // 时间1 合并（普通字体）或 时间2（axs66 可变字体）：完整时间（带冒号），分钟标签隐藏
            gHourLabel.hidden = NO;
            LTSetTextIfChanged(gHourLabel, ltTimeString());
            // 仅时间2走 CoreText 自绘通道；时间1清空 btText 以回退 UILabel 原生绘制。
            // 178：btText 相同不重复 setNeedsDisplay（静止锁屏避免每秒 8 次 CoreText 重排重绘，省电）。
            if ([gHourLabel isKindOfClass:[BTTimeLabel class]]) {
                BTTimeLabel *btl = (BTTimeLabel *)gHourLabel;
                if (gTimeActive == 2) {
                    if (![btl.btText isEqualToString:gHourLabel.text]) btl.btText = gHourLabel.text;
                } else if (btl.btText.length) {
                    btl.btText = nil;
                }
            }
            if (gMinuteLabel) gMinuteLabel.hidden = YES;
        }
    }
    if (!gDateWeekEnabled) {
        // 日期星期关闭兜底：强制隐藏自定义日期/星期/农历（防 applyStyles 之外的重显示路径）
        if (gDateLabel) gDateLabel.hidden = YES;
        if (gWeekLabel) gWeekLabel.hidden = YES;
        if (gLunarLabel) gLunarLabel.hidden = YES;
    }
    if (gDateLabel) LTSetTextIfChanged(gDateLabel, ltDateString(gDateWeekEnglish, gDateCompact));
    if (gWeekLabel) LTSetTextIfChanged(gWeekLabel, ltWeekdayString(gWeekPrefix, gDateWeekEnglish));
    // 农历：仅在日期组总开关 + 农历子开关都开启时显示；按“天”缓存，跨天自动重算
    if (gLunarLabel) {
        if (gDateWeekEnabled && gLunarEnabled) {
            NSDateComponents *dc = [[NSCalendar currentCalendar]
                components:NSCalendarUnitDay fromDate:[NSDate date]];
            if (dc.day != gCachedLunarDay) {
                gCachedLunarDay = dc.day;
                gCachedLunarText = ltLunarCarrierDateString() ?: @"";
            }
            LTSetTextIfChanged(gLunarLabel, gCachedLunarText);
            gLunarLabel.hidden = (gCachedLunarText.length == 0);
        } else {
            gLunarLabel.hidden = YES;
        }
    }
    layoutDateWeekViews(0);   // 文字更新后按右缘重新布局（修复英文/中文切换错位）
    // 153：compact 横排态下上面会把日期/星期重置回用户原位，立即按当前进度/终点重放滑动位置，避免分钟刷新闪回
    BTAltReapplyDateWeek();
    // 175：时间1 compact 横排同理（独立引擎，时间2 未激活时内部直接 return）
    LTAltReapplyDateWeek();
    if (gCustomLabel) {
        LTSetTextIfChanged(gCustomLabel, gCustomText);
        gCustomLabel.hidden = (gCustomText.length == 0);
    }
    // 大封面避让到 compact 横排时，隐藏时间标尺跟随当前时间（跨分钟不脱节）
    if (gAltTimeLabel && (gAltTarget == 1 || gAltAnimating) && gHourLabel) {
        LTSetTextIfChanged(gAltTimeLabel, gHourLabel.text);
    }

    // 每分钟文本变化、拆分切换和配置刷新后重建数字字形 mask；静止时缓存命中不重绘。
    LTGlassSyncAll();
}

// ===================== 原生视图隐藏（遍历兜底） =====================
// 隐藏标记：精确记录被本插件隐藏的原生 label，恢复时按标记 + 文本双保险（text 变化/格式不匹配也能恢复）
static void *kLTTimeHiddenKey    = &kLTTimeHiddenKey;
static void *kLTDateHiddenKey    = &kLTDateHiddenKey;
static void *kLTWeekHiddenKey    = &kLTWeekHiddenKey;
static void *kLTCompactDateHiddenKey = &kLTCompactDateHiddenKey; // compact 横排临时隐藏系统日期容器

static void dumpAndHideNative(void) {
    if (!prefEnabled()) return;
    BOOL diag = (gDiagRound < 10);
    int hidden = 0;

    for (UIWindow *win in collectWindows()) {
        // 只处理锁屏封面窗口：避免把桌面 / 系统弹窗（如低电量弹窗“电池电量低”）/ 通知
        // 窗口里的文字误当原生时间/日期隐藏（v72 实测桌面时间与弹窗文字被误隐藏）
        if (![NSStringFromClass([win class]) containsString:@"CoverSheet"]) continue;
        NSMutableArray *stack = [NSMutableArray arrayWithObject:win];
        while (stack.count) {
            UIView *v = stack.lastObject; [stack removeLastObject];

            // 跳过自定义视图（含 compact 横排的隐藏时间标尺，避免被当成原生时间隐藏）
            if (v == gContainer || v == gHourLabel || v == gMinuteLabel || v == gColonLabel ||
                v == gDateLabel || v == gWeekLabel || v == gLunarLabel || v == gCustomLabel ||
                v == gAltTimeLabel) continue;
            // 状态栏与切换器窗口不处理（状态栏时间归其它插件）
            if (isStatusBarOrSwitcher(v)) {
                for (UIView *sub in v.subviews) [stack addObject:sub];
                continue;
            }
            if (![v isKindOfClass:[UILabel class]]) {
                for (UIView *sub in v.subviews) [stack addObject:sub];
                continue;
            }

            UILabel *lab = (UILabel *)v;
            NSString *text = labelText(lab);
            // 排除状态栏时间：换算到所属窗口的全局坐标再判断局部 y
            UIWindow *labWin = lab.window;
            CGPoint originInWindow = labWin ? [lab convertPoint:CGPointZero toView:labWin] : lab.frame.origin;
            BOOL inStatusBar = (originInWindow.y < 50);
            // 时间仅在时间1 开关开启时隐藏（关闭则保留原生时间，v78 修复）；日期 / 星期仅在日期星期总开关开启时隐藏
            BOOL hitTime = !inStatusBar && gTimeActive != 0 && matchesTimeText(text);
            BOOL hitDateWeek = !inStatusBar && gDateWeekEnabled &&
                               (matchesDateText(text) || matchesWeekText(text));
            BOOL hit = hitTime || hitDateWeek;

            if (diag && hit) {
                writeLog([NSString stringWithFormat:
                    @"[DIAG] text=%@ frame=%@ font=%@ path=%@",
                    text, NSStringFromCGRect(lab.frame),
                    lab.font.description, viewPath(lab)]);
            }
            if (hit && !lab.isHidden) {
                if (hitTime) objc_setAssociatedObject(lab, kLTTimeHiddenKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                if (matchesDateText(text)) objc_setAssociatedObject(lab, kLTDateHiddenKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                if (matchesWeekText(text)) objc_setAssociatedObject(lab, kLTWeekHiddenKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                lab.hidden = YES;
                hidden++;
                writeLog([NSString stringWithFormat:
                    @"[HIDE] %@ text=%@", NSStringFromClass([lab class]), text]);
            }

            for (UIView *sub in v.subviews) [stack addObject:sub];
        }
    }
    if (hidden > 0) writeLog([NSString stringWithFormat:@"[SWEEP] hidden=%d", hidden]);
    if (diag) gDiagRound++;
}

// 恢复原生时间：按隐藏标记（kLTTimeHiddenKey）精确恢复，另以文本匹配兜底（兼容无标记的旧隐藏）
static void restoreNativeTime(void) {
    for (UIWindow *win in collectWindows()) {
        if (![NSStringFromClass([win class]) containsString:@"CoverSheet"]) continue;
        NSMutableArray *stack = [NSMutableArray arrayWithObject:win];
        while (stack.count) {
            UIView *v = stack.lastObject; [stack removeLastObject];
            // 跳过插件自建 overlay（含 compact 隐藏时间标尺），否则隐藏的标尺会被当成原生时间恢复显示
            if (v == gContainer || v == gHourLabel || v == gMinuteLabel || v == gColonLabel ||
                v == gDateLabel || v == gWeekLabel || v == gLunarLabel || v == gCustomLabel ||
                v == gAltTimeLabel) continue;
            if (isStatusBarOrSwitcher(v)) {
                for (UIView *sub in v.subviews) [stack addObject:sub];
                continue;
            }
            if ([v isKindOfClass:[UILabel class]]) {
                UILabel *lab = (UILabel *)v;
                NSString *text = labelText(lab);
                UIWindow *labWin = lab.window;
                CGPoint originInWindow = labWin ? [lab convertPoint:CGPointZero toView:labWin] : lab.frame.origin;
                BOOL inStatusBar = (originInWindow.y < 50);
                BOOL marked = (objc_getAssociatedObject(lab, kLTTimeHiddenKey) != nil);
                if (!inStatusBar && lab.isHidden && (marked || matchesTimeText(text))) {
                    lab.hidden = NO;
                    if (marked) objc_setAssociatedObject(lab, kLTTimeHiddenKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    writeLog([NSString stringWithFormat:@"[RESTORE-TIME] %@ text=%@",
                              NSStringFromClass([lab class]), text]);
                }
            }
            for (UIView *sub in v.subviews) [stack addObject:sub];
        }
    }
}

// 日期 / 星期总开关关闭时，仅恢复被隐藏的原生日期与星期标签（时间标签仍由本插件接管）
// 中文（!DateWeekEnglish）时独立星期 label（"周日"）不恢复：原生整行日期已含星期，避免重复显示；
// 英文（日期不含星期）时才恢复独立星期。
static void restoreDateWeekNative(void) {
    BOOL restoreWeek = (gDateWeekEnglish == 1);
    for (UIWindow *win in collectWindows()) {
        if (![NSStringFromClass([win class]) containsString:@"CoverSheet"]) continue;
        NSMutableArray *stack = [NSMutableArray arrayWithObject:win];
        while (stack.count) {
            UIView *v = stack.lastObject; [stack removeLastObject];
            // 跳过插件自建 overlay（含 compact 隐藏时间标尺），否则隐藏标尺会被当成原生时间恢复显示
            if (v == gContainer || v == gHourLabel || v == gMinuteLabel || v == gColonLabel ||
                v == gDateLabel || v == gWeekLabel || v == gLunarLabel || v == gCustomLabel ||
                v == gAltTimeLabel) continue;
            if (isStatusBarOrSwitcher(v)) {
                for (UIView *sub in v.subviews) [stack addObject:sub];
                continue;
            }
            // v58：恢复日期容器本身（v57 只恢复 label，容器 hidden=1 时仍不可见 → 关闭开关后原生日期不显示的漏网链）
            NSString *cls = NSStringFromClass([v class]);
            if ([cls rangeOfString:@"CSProminentSubtitleDateView"].location != NSNotFound && v.isHidden) {
                v.hidden = NO;
                writeLog(@"[RESTORE-DATE-VIEW] 已恢复日期容器");
            }
            if ([v isKindOfClass:[UILabel class]]) {
                UILabel *lab = (UILabel *)v;
                NSString *text = labelText(lab);
                UIWindow *labWin = lab.window;
                CGPoint originInWindow = labWin ? [lab convertPoint:CGPointZero toView:labWin] : lab.frame.origin;
                BOOL inStatusBar = (originInWindow.y < 50);
                BOOL markedDate = (objc_getAssociatedObject(lab, kLTDateHiddenKey) != nil);
                BOOL markedWeek = (objc_getAssociatedObject(lab, kLTWeekHiddenKey) != nil);
                if (!inStatusBar && lab.isHidden) {
                    BOOL hitDate = markedDate || matchesDateText(text);
                    BOOL hitWeek = (markedWeek || matchesWeekText(text)) && restoreWeek;
                    if (hitDate || hitWeek) {
                        lab.hidden = NO;
                        if (markedDate) objc_setAssociatedObject(lab, kLTDateHiddenKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                        if (markedWeek) objc_setAssociatedObject(lab, kLTWeekHiddenKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                        writeLog([NSString stringWithFormat:@"[RESTORE-DATE] %@ text=%@ restoreWeek=%d",
                                  NSStringFromClass([lab class]), text, restoreWeek]);
                    }
                }
            }
            for (UIView *sub in v.subviews) [stack addObject:sub];
        }
    }
}

// ===================== 锁屏附加元素隐藏：原生解锁提示容器 / 底部电量文字与电池图标 =====================
static NSInteger gExtraDiagRound = 0;

// 电量文字、原生解锁提示按总开关无条件隐藏；提示词按真机实证的两个专用容器整体隐藏，
// 底部 CSStatusTextView 状态条内的电量文字与电池图标一并隐藏；其余非文本视图仍只诊断。
// 通知列表 / 通知卡片内文本一律不参与提示词与电量规则（口径：不碰通知列表）。
static void hideLockScreenExtras(void) {
    if (!prefEnabled()) return;
    BOOL diag = (gExtraDiagRound < 10);

    for (UIWindow *win in collectWindows()) {
        NSString *winCls = NSStringFromClass([win class]);
        // 只处理锁屏封面窗口：桌面 / 系统弹窗（低电量弹窗等）/ 通知窗口一律不碰，
        // 否则“电池电量低”“取消/好”等弹窗文字会被电量/提示词规则误隐藏（v72 实测弹窗文字消失）
        if (![winCls containsString:@"CoverSheet"]) continue;
        // 锁屏封面窗口即使在 hidden 态也遍历并隐藏（插电/亮屏瞬间充电图标可能在窗口 hidden 翻转时
        // 透出；若按 old 逻辑跳过 hidden 窗口，重新可见时内容未被覆盖隐藏，用户可见充电图标）。
        // 其余窗口（桌面 / 通知 / 切换器）已在上方跳过，不存在跳过 hidden 的窗口。
        BOOL coverSheetWin = YES;
        // 充电图标诊断只看锁屏封面窗口，排除桌面 SBHomeScreenWindow 与通知/切换器窗口，避免桌面图标刷屏误藏
        BOOL lockWindow = coverSheetWin;
        NSMutableArray *stack = [NSMutableArray arrayWithObject:win];
        while (stack.count) {
            UIView *v = stack.lastObject; [stack removeLastObject];
            if (v == gContainer || v == gHourLabel || v == gMinuteLabel || v == gColonLabel ||
                v == gDateLabel || v == gWeekLabel || v == gLunarLabel || v == gCustomLabel ||
                v == gAltTimeLabel) {
                for (UIView *sub in v.subviews) [stack addObject:sub];
                continue;
            }
            if (isStatusBarOrSwitcher(v)) {
                for (UIView *sub in v.subviews) [stack addObject:sub];
                continue;
            }

            NSString *cls = NSStringFromClass([v class]);

            // 密码输入界面（SBUIPasscode* 子树）是系统安全界面：绝不隐藏其中任何元素；
            // 同时把旧版本曾误藏的“输入密码/使用密码”等提示文本自愈恢复（升级后进入密码界面半秒内生效）。
            // 只恢复“插件历史上会藏的提示/电量文本 label”，不碰系统自身本来就 hidden 的其它视图。
            if (insidePasscodeChain(v)) {
                if (v.isHidden && [v isKindOfClass:[UILabel class]]) {
                    NSString *pcText = labelText((UILabel *)v);
                    if (pcText.length &&
                        (matchesUnlockHintText(pcText) || matchesBatteryPercentText(pcText))) {
                        v.hidden = NO;
                        if (diag) writeLog([NSString stringWithFormat:
                            @"[HIDE-PASSCODE-RESTORE] %@ text=%@", cls, pcText]);
                    }
                }
                for (UIView *sub in v.subviews) [stack addObject:sub];
                continue;
            }

            // 容器级：原生提示词专用容器整体隐藏。系统重建实例 / 重设文本 / 重排后会再次把
            // 容器置回可见，这里每轮都强制 hidden=YES（不再因已隐藏而跳过），压住挂载到
            // 布局回调之间可能透出的一帧。
            if (isHintContainerClass(cls)) {
                if (!v.isHidden) {
                    v.hidden = YES;
                    if (diag) writeLog([NSString stringWithFormat:@"[HIDE-HINT-CONTAINER] %@", cls]);
                } else {
                    // 已被 hook 置隐，仍持续兜底，避免系统在别处复位
                    v.hidden = YES;
                }
                for (UIView *sub in v.subviews) [stack addObject:sub];
                continue;
            }

            UIWindow *vWin = v.window;
            CGPoint originInWindow = vWin ? [v convertPoint:CGPointZero toView:vWin] : v.frame.origin;
            BOOL inStatusBar = (originInWindow.y < 50);
            CGFloat winH = win.bounds.size.height;
            // 屏幕底部区域（“编辑”等短词提示只在底部出现，避免误伤通知/桌面同名按钮）
            BOOL inBottomArea = !inStatusBar && originInWindow.y > winH * 0.62;
            // 屏幕中下部（充电大图标 / 电量文字通常出现在中部偏下）
            BOOL inChargeArea = !inStatusBar && originInWindow.y > winH * 0.25;

            NSString *text = [v isKindOfClass:[UILabel class]] ? labelText((UILabel *)v) : viewText(v);
            BOOL hasText = text.length > 0;
            BOOL inHint = insideHintContainer(v);
            BOOL inBatteryChain = insideBatteryStatusChain(v);
            BOOL inNotification = insideNotificationChain(v);

            if (hasText && !inNotification) {
                // 提示词：位于实证提示容器内的标签绕过状态栏/底部坐标限制；容器外仍按原规则位置限定
                BOOL hitHint = matchesUnlockHintText(text) &&
                               (inHint || (!inStatusBar && (!isShortUnlockKeyword(text) || inBottomArea)));
                // 电量文字：底部状态条内无条件隐藏；其余位置排除状态栏
                BOOL hitBattery = matchesBatteryPercentText(text) &&
                                   (inBatteryChain || !inStatusBar);
                if (diag && (hitHint || hitBattery)) {
                    writeLog([NSString stringWithFormat:
                        @"[EXTRA-DIAG] label=%@ text=%@ frame=%@ inHint=%d inBattery=%d path=%@",
                        cls, text, NSStringFromCGRect(v.frame), inHint, inBatteryChain, viewPath(v)]);
                }
                if (hitHint || hitBattery) {
                    // 容器内提示词即使自身已置隐也持续兜底；其余标签仅在未隐藏时写入，避免重复日志刷屏
                    if (inHint || !v.isHidden) {
                        v.hidden = YES;
                        if (diag) writeLog([NSString stringWithFormat:@"[HIDE-EXTRA] %@ text=%@", cls, text]);
                    }
                }
            } else if (inBatteryChain && [v isKindOfClass:[UIImageView class]] &&
                       v.bounds.size.width >= 8 && v.bounds.size.height >= 8) {
                // 真机实证：CSStatusTextView 内 27×36 UIImageView 即底部电池图标，直接隐藏叶子视图
                if (!v.isHidden) {
                    v.hidden = YES;
                    writeLog([NSString stringWithFormat:
                        @"[HIDE-BATTERY-ICON] %@ frame=%@ path=%@",
                        cls, NSStringFromCGRect(v.frame), viewPath(v)]);
                }
            } else if (lockWindow &&
                       [v isKindOfClass:[UIImageView class]] &&
                       v.bounds.size.width >= 16 && v.bounds.size.height >= 16) {
                // 充电大图标仅诊断，不再隐藏：v43 起取消充电隐藏专项（此前反复失败且引发布局死机），
                // 提示容器整体隐藏仍会盖住绝大多数情况；此处保留前 10 轮诊断供真机确认容器恢复节奏。
                UIImageView *iv = (UIImageView *)v;
                CGSize imgSize = iv.image.size;
                BOOL inWidget = insideWidgetContainer(v);
                BOOL inQuick = insideQuickActions(v);
                BOOL inNotif = insideNotificationChain(v);
                if (diag) {
                    writeLog([NSString stringWithFormat:
                        @"[CHARGE-DIAG] view=%@ frame=%@ hidden=%d alpha=%.2f img=(%.0f,%.0f) inHint=%d inCharge=%d inWidget=%d inQuick=%d inNotif=%d path=%@",
                        cls, NSStringFromCGRect(v.frame), v.isHidden, v.alpha,
                        imgSize.width, imgSize.height,
                        inHint ? 1 : 0, inChargeArea ? 1 : 0,
                        inWidget ? 1 : 0, inQuick ? 1 : 0, inNotif ? 1 : 0, viewPath(v)]);
                }
            }
            for (UIView *sub in v.subviews) [stack addObject:sub];
        }
    }

    // 已移除锁头样式（序列帧 / 完全隐藏）与失败抖动逻辑；锁头只保留系统原样 + 位置 / 缩放。

    if (diag) gExtraDiagRound++;
}

// 关闭插件时恢复被隐藏的提示词容器、提示/电量文字与底部电池图标
static void restoreLockScreenExtras(void) {
    for (UIWindow *win in collectWindows()) {
        NSMutableArray *stack = [NSMutableArray arrayWithObject:win];
        while (stack.count) {
            UIView *v = stack.lastObject; [stack removeLastObject];
            // 跳过插件自建 overlay（含 compact 隐藏时间标尺），关闭插件恢复时也不碰它们
            if (v == gContainer || v == gHourLabel || v == gMinuteLabel || v == gColonLabel ||
                v == gDateLabel || v == gWeekLabel || v == gLunarLabel || v == gCustomLabel ||
                v == gAltTimeLabel) continue;
            if (isStatusBarOrSwitcher(v)) {
                for (UIView *sub in v.subviews) [stack addObject:sub];
                continue;
            }
            NSString *cls = NSStringFromClass([v class]);
            if (isHintContainerClass(cls)) {
                v.hidden = NO;
            } else if (v.isHidden) {
                BOOL inBatteryChain = insideBatteryStatusChain(v);
                BOOL inHint = insideHintContainer(v);
                // 恢复被隐藏的底部电池图标 / 充电大图标叶子（UIImageView），以及提示词 / 电量文字；
                // 提示容器内被整体隐藏的 SBUILegibilityLabel（充电文字+电池图标复合视图）一并恢复
                if ((inBatteryChain || inHint) && [v isKindOfClass:[UIImageView class]]) {
                    v.hidden = NO;
                } else if (inHint && [cls isEqualToString:@"SBUILegibilityLabel"]) {
                    v.hidden = NO;
                } else {
                    NSString *text = viewText(v);
                    if (text.length && (matchesUnlockHintText(text) || matchesBatteryPercentText(text))) {
                        v.hidden = NO;
                    }
                }
            }
            for (UIView *sub in v.subviews) [stack addObject:sub];
        }
    }
}

// ===================== 读取原生控件相关偏好 =====================
static void readWidgetOffsets(void) {
    NSDictionary *prefs = loadPrefs();
    gWidgetOffset = readFloat(prefs, @"WidgetOffset", 0);
    // 锁头位置合并项 LockXY = “X,Y”；兼容旧独立 LockX / LockY 单键；0 表示该轴沿用系统原位
    readXY(prefs, @"Lock", 0, 0, &gLockX, &gLockY);
    gLockScale = readFloat(prefs, @"LockScale", 1.0);
    if (gLockScale <= 0) gLockScale = 1.0;
}

// 锁屏小组件承载视图识别：真机日志实证 CSProminentEmptyElementView；同类名前缀兜底；
// 明确排除通知列表 / 通知计数指示器（只移动小组件卡片，不碰通知）。
static BOOL isWidgetContainerClass(UIView *v) {
    NSString *cls = NSStringFromClass([v class]);
    if ([cls containsString:@"Notification"] || [cls containsString:@"CountIndicator"]) return NO;
    if ([cls isEqualToString:@"CSProminentEmptyElementView"]) return YES;
    if ([cls hasPrefix:@"CSProminentEmpty"]) return YES;
    return NO;
}

// 是否位于系统原生锁屏小组件卡片内部（沿父链查找）：用于充电大图标隐藏时排除 widget 内部图片，
// 避免把小组件预览图当充电图标误隐藏。
static BOOL insideWidgetContainer(UIView *v) {
    UIView *p = v.superview;
    while (p) {
        NSString *cls = NSStringFromClass([p class]);
        if ([cls hasPrefix:@"CSProminentEmpty"]) return YES;
        if ([cls containsString:@"Notification"] || [cls containsString:@"CountIndicator"]) return NO;
        p = p.superview;
    }
    return NO;
}

// 首次记录并返回系统原始 frame；之后一直以它为基准叠加偏移，不在已移动 frame 上重复累加。
// 新实例 didMoveToWindow 可能早于首次布局、frame 仍为零尺寸，此时不缓存，避免污染基准。
static CGRect widgetOriginalFrame(UIView *v) {
    NSValue *cached = objc_getAssociatedObject(v, kWidgetOriginalFrameKey);
    if ([cached isKindOfClass:[NSValue class]]) return cached.CGRectValue;
    CGRect orig = v.frame;
    if (orig.size.width > 1 && orig.size.height > 1) {
        objc_setAssociatedObject(v, kWidgetOriginalFrameKey,
                                 [NSValue valueWithCGRect:orig], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return orig;
}

// 把视图恢复到缓存的系统原始 frame（偏移为 0 或插件关闭时调用）
static void restoreWidgetFrame(UIView *v) {
    NSValue *cached = objc_getAssociatedObject(v, kWidgetOriginalFrameKey);
    if ([cached isKindOfClass:[NSValue class]]) {
        CGRect orig = cached.CGRectValue;
        if (!CGRectEqualToRect(v.frame, orig)) v.frame = orig;
    }
}

// 对单个小组件视图套用偏移：y = 系统原始 y + WidgetOffset（叠加，兼容旧行为）。
// X / 宽 / 高始终跟随系统当前布局，避免与系统约束打架两帧来回抖动。
static void applyWidgetOffset(UIView *v) {
    if (!prefEnabled()) { restoreWidgetFrame(v); return; }
    if (!isWidgetContainerClass(v)) return;

    if (!gTrackedWidgets) gTrackedWidgets = [NSHashTable weakObjectsHashTable];
    [gTrackedWidgets addObject:v];

    if (gWidgetOffset == 0) { restoreWidgetFrame(v); return; }

    CGRect orig = widgetOriginalFrame(v);
    if (orig.size.width < 1 || orig.size.height < 1) {
        NSValue *cached = objc_getAssociatedObject(v, kWidgetOriginalFrameKey);
        if (![cached isKindOfClass:[NSValue class]]) return;
        orig = cached.CGRectValue;
    }
    CGRect nf = v.frame;
    nf.origin.y = orig.origin.y + gWidgetOffset;
    if (!CGRectEqualToRect(v.frame, nf)) v.frame = nf;

    if (gWidgetDiagCount < 10) {
        gWidgetDiagCount++;
        writeLog([NSString stringWithFormat:
            @"[WIDGET] %@ off=%.1f orig=%@ frame=%@",
            NSStringFromClass([v class]), gWidgetOffset,
            NSStringFromCGRect(orig), NSStringFromCGRect(v.frame)]);
    }
}

// ===================== 原生锁头图标（LOCKGlyph）位置 / 缩放 =====================
static void *kLockOriginalCenterKey = &kLockOriginalCenterKey;
static void *kLockOriginalTransformKey = &kLockOriginalTransformKey;

// 锁头视图识别：真机日志（BigTime(5).log）实证 iOS17 真实类为 SBUIProudLockIconView；
// 其余为候选兜底。排除锁屏大容器 / 控制器。
static BOOL isLockGlyphClass(UIView *v) {
    NSString *cls = NSStringFromClass([v class]);
    if ([cls containsString:@"LockScreen"] && ![cls containsString:@"LockGlyph"]) return NO;
    NSArray *tags = @[@"SBUIProudLockIconView", @"LockGlyph", @"LockScreenLock",
                      @"CSLockGlyph", @"SBFLockScreenLock", @"LockIconView"];
    for (NSString *t in tags) if ([cls containsString:t]) return YES;
    return NO;
}

// 仅在视图已挂载、尺寸合法时缓存原始 center / transform；动画早期零尺寸不缓存，避免污染基准。
static void lockOriginalState(UIView *v) {
    if (!v.window || v.bounds.size.width < 1 || v.bounds.size.height < 1) return;
    if (!objc_getAssociatedObject(v, kLockOriginalCenterKey)) {
        objc_setAssociatedObject(v, kLockOriginalCenterKey,
                                 [NSValue valueWithCGPoint:v.center], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(v, kLockOriginalTransformKey,
                                 [NSValue valueWithCGAffineTransform:v.transform], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static void restoreLockGlyph(UIView *v) {
    NSValue *c = objc_getAssociatedObject(v, kLockOriginalCenterKey);
    NSValue *t = objc_getAssociatedObject(v, kLockOriginalTransformKey);
    if ([c isKindOfClass:[NSValue class]]) v.center = c.CGPointValue;
    if ([t isKindOfClass:[NSValue class]]) v.transform = t.CGAffineTransformValue;
    v.hidden = NO;
}

// 套用锁头位置 / 缩放（168 修正：167 纯 transform 平移会被系统 layout 设 frame 时反算 center 抵消——
// 真机日志实证 center 被补偿成 origCenter-平移量、视觉纹丝不动）。
// 回归真机验证可移动的 center 方案，并修掉旧版解锁跳动的两个根因：
//  1) 位移直接写 center = 缓存原生 center + (gLockX,gLockY)，坐标始终在锁头 superview 坐标系内，
//     不做 window→superview 的 convertPoint：解锁时父容器上滑，锁头作为子视图在 superview 内保持
//     固定偏移并跟随一起飞走，不会因父容器位移算出错误 center 而跳动 / 钉在屏幕上；
//  2) transform 只负责缩放（不含平移），避免平移被系统设 frame 时的几何反算抵消；
//  3) 仅当用户设置了非 0 偏移或非 1 缩放时才干预，默认 0,0 / 1.0 完全交给系统，不干扰解锁动画；
//  4) 解锁信号只做诊断 + 首帧 reapply，绝不 restore 回原生位置（那正是“解锁跳回”的来源）。
static void applyLockGlyph(UIView *v) {
    if (!prefEnabled()) { restoreLockGlyph(v); return; }
    if (!isLockGlyphClass(v)) return;
    lockOriginalState(v);

    if (!gTrackedLocks) gTrackedLocks = [NSHashTable weakObjectsHashTable];
    [gTrackedLocks addObject:v];

    NSValue *cc = objc_getAssociatedObject(v, kLockOriginalCenterKey);
    NSValue *tc = objc_getAssociatedObject(v, kLockOriginalTransformKey);
    if (![cc isKindOfClass:[NSValue class]]) return; // 基准尚未就绪
    CGPoint origCenter = cc.CGPointValue;
    CGAffineTransform origTransform = tc ? tc.CGAffineTransformValue : CGAffineTransformIdentity;

    CGFloat s = gLockScale;
    if (s <= 0) s = 1.0;
    CGFloat dx = gLockX, dy = gLockY;
    BOOL moved = (dx != 0.0 || dy != 0.0);
    BOOL scaled = (fabs(s - 1.0) > 0.001);

    // 目标 center 始终是 superview 坐标系内相对原生 center 的固定偏移（不随父容器移动而变）。
    CGPoint targetCenter = CGPointMake(origCenter.x + dx, origCenter.y + dy);
    // transform 仅缩放；平移交给 center，避免系统设 frame 时的几何反算抵消。
    CGAffineTransform targetTf = CGAffineTransformScale(origTransform, s, s);

    CGPoint beforeCenter = v.center;
    CGAffineTransform beforeTf = v.transform;

    v.hidden = NO;
    // 先缩放、后定位（与真机验证过的旧版顺序一致）；幂等写入，值相同不重复赋值。
    if (scaled && !CGAffineTransformEqualToTransform(beforeTf, targetTf)) {
        v.transform = targetTf;
    }
    if (moved && !CGPointEqualToPoint(beforeCenter, targetCenter)) {
        v.center = targetCenter;
    }

    // 解锁后 2.5s 内的 layout 序列也记录（每次解锁最多 40 条），用于确认系统是否在动画中改写 center/transform。
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    BOOL nearUnlock = (gLockUnlockSignalAt > 0 && (now - gLockUnlockSignalAt) < 2.5);
    BOOL logThis = (gLockDiagCount < 12) || (nearUnlock && gLockUnlockDiagCount < 40);

    // 记录写入前 / 目标 / 写入后读回值，便于区分“没写进去”与“写对后被系统下一帧覆盖”。
    if (logThis) {
        if (gLockDiagCount < 12) gLockDiagCount++;
        else gLockUnlockDiagCount++;
        NSMutableString *subs = [NSMutableString string];
        for (UIView *sv in v.subviews) {
            [subs appendFormat:@" %@(%@)", NSStringFromClass([sv class]), NSStringFromCGRect(sv.frame)];
        }
        writeLog([NSString stringWithFormat:
            @"[LOCK-DIAG] %@ scale=%.2f off=(%.1f,%.1f) orig=%@ sysC=%@ tgtC=%@ rbC=%@ sysTf=%@ tgtTf=%@ frame=%@ sub=%lu subs=%@ path=%@",
            NSStringFromClass([v class]), s, dx, dy,
            NSStringFromCGPoint(origCenter),
            NSStringFromCGPoint(beforeCenter),
            NSStringFromCGPoint(targetCenter),
            NSStringFromCGPoint(v.center),
            NSStringFromCGAffineTransform(beforeTf),
            NSStringFromCGAffineTransform(targetTf),
            NSStringFromCGRect(v.frame), (unsigned long)v.subviews.count, subs, viewPath(v)]);
    }
}

// 先对已缓存的命中视图重放（视图脱离窗口树则从缓存剔除），再全树发现补充新实例
static void replayCachedTracks(void) {
    NSMutableArray *dead = [NSMutableArray array];
    for (UIView *v in gTrackedWidgets) {
        if (!v.window || !v.superview) { [dead addObject:v]; continue; }
        applyWidgetOffset(v);
    }
    for (UIView *v in dead) [gTrackedWidgets removeObject:v];
    [dead removeAllObjects];
    for (UIView *v in gTrackedLocks) {
        if (!v.window || !v.superview) { [dead addObject:v]; continue; }
        applyLockGlyph(v);
    }
    for (UIView *v in dead) [gTrackedLocks removeObject:v];
}

static void sweepWidgetViews(void) {
    if (!prefEnabled()) return;
    replayCachedTracks();
    for (UIWindow *win in collectWindows()) {
        NSMutableArray *stack = [NSMutableArray arrayWithObject:win];
        while (stack.count) {
            UIView *v = stack.lastObject; [stack removeLastObject];
            if (isWidgetContainerClass(v)) applyWidgetOffset(v);
            else if (isLockGlyphClass(v)) applyLockGlyph(v);
            for (UIView *sub in v.subviews) [stack addObject:sub];
        }
    }
}

// 轻量重放：真实容器布局回调 / 定时器即时把既有 widget 与锁头位置套回；
// 先重放缓存指针（不依赖重新类名发现），再全树补充，避免系统切换层级后一帧空隙闪回原生位置。
static void reapplyTrackedWidgets(void) {
    if (!prefEnabled()) return;
    replayCachedTracks();
    for (UIWindow *win in collectWindows()) {
        NSMutableArray *stack = [NSMutableArray arrayWithObject:win];
        while (stack.count) {
            UIView *v = stack.lastObject; [stack removeLastObject];
            if (isWidgetContainerClass(v)) applyWidgetOffset(v);
            else if (isLockGlyphClass(v)) applyLockGlyph(v);
            for (UIView *sub in v.subviews) [stack addObject:sub];
        }
    }
}

// 插件关闭：把此前被移动过的小组件与锁头全部恢复系统原始 frame / center / transform，并清空缓存
static void restoreAllWidgetFrames(void) {
    for (UIView *v in gTrackedWidgets) restoreWidgetFrame(v);
    for (UIView *v in gTrackedLocks) restoreLockGlyph(v);
    [gTrackedWidgets removeAllObjects];
    [gTrackedLocks removeAllObjects];
    for (UIWindow *win in collectWindows()) {
        NSMutableArray *stack = [NSMutableArray arrayWithObject:win];
        while (stack.count) {
            UIView *v = stack.lastObject; [stack removeLastObject];
            if (isWidgetContainerClass(v)) restoreWidgetFrame(v);
            else if (isLockGlyphClass(v)) restoreLockGlyph(v);
            for (UIView *sub in v.subviews) [stack addObject:sub];
        }
    }
}

// ===================== 挂载锚点 =====================
// 技能 §4：优先挂时间/日期/星期的共同父容器，与原生同层级，继承锁屏抬起/上滑/视差 transform 动画；
// 真机日志（v1.0.0-5）确认 iOS17 共同父容器为 CSProminentDisplayView（全屏、原点对齐屏幕）。
// 共同父容器不是全屏级时，回退到靠近标签的第一个全屏祖先；最后才由调用方回退窗口。
static UIView *findNativeAnchor(void) {
    NSMutableArray<NSArray<UIView *> *> *chains = [NSMutableArray array];
    UIView *timeLabel = nil;
    UIView *firstLabel = nil;
    BOOL diag = (gDiagRound < 10);
    CGFloat screenH = [UIScreen mainScreen].bounds.size.height;

    for (UIWindow *win in collectWindows()) {
        NSMutableArray *stack = [NSMutableArray arrayWithObject:win];
        while (stack.count) {
            UIView *v = stack.lastObject; [stack removeLastObject];
            if ([v isKindOfClass:[UILabel class]]) {
                NSString *text = labelText((UILabel *)v);
                if (matchesTimeText(text) || matchesDateText(text) || matchesWeekText(text)) {
                    [chains addObject:superviewChain(v)];
                    if (!firstLabel) firstLabel = v;
                    if (!timeLabel && matchesTimeText(text)) timeLabel = v;
                    if (diag) {
                        writeLog([NSString stringWithFormat:
                            @"[ANCHOR-DIAG] text=%@ label=%@ directParent=%@\n  chain=%@",
                            text, NSStringFromClass([v class]),
                            NSStringFromClass([v.superview class]),
                            describeViewChain(v)]);
                    }
                }
            }
            for (UIView *sub in v.subviews) [stack addObject:sub];
        }
    }

    UIView *common = commonAncestorOfChains(chains);
    if (common && diag) {
        writeLog([NSString stringWithFormat:
            @"[COMMON-ANCESTOR] %@ frame=%@ bounds=%@ transform=(tx=%.1f,ty=%.1f)\n  chain=%@",
            NSStringFromClass([common class]),
            NSStringFromCGRect(common.frame), NSStringFromCGRect(common.bounds),
            common.transform.tx, common.transform.ty, describeViewChain(common)]);
    }

    UIView *anchor = nil;
    NSString *source = nil;
    // 共同父容器达到全屏级（动画承载层）：直接挂它，同层级继承 transform
    if (common && common.bounds.size.height >= screenH * 0.50) {
        anchor = common;
        source = @"common-ancestor";
    } else if (timeLabel ?: firstLabel) {
        anchor = fullscreenAncestor(timeLabel ?: firstLabel);
        source = @"low-fullscreen";
    }
    // 避开 hidden=YES 的祖先子树，必要时上移到第一个可见全屏层
    if (anchor) anchor = visibleAnchor(anchor);

    if (anchor) {
        writeLog([NSString stringWithFormat:
            @"[ANCHOR-CHOICE] source=%@ anchor=%@ window=%@ bounds=%@",
            source, NSStringFromClass([anchor class]),
            NSStringFromClass([anchor.window class]),
            NSStringFromCGRect(anchor.bounds)]);
    }
    return anchor;
}

static UILabel *makeLabel(void) {
    UILabel *l = [[UILabel alloc] init];
    l.backgroundColor = [UIColor clearColor];
    l.textColor = [UIColor whiteColor];
    l.adjustsFontSizeToFitWidth = NO;
    l.textAlignment = NSTextAlignmentCenter;
    return l;
}

// 以 centerX 为文本水平中心点、topY 为顶部，整行宽铺满容器，文字向两侧展开居中
static void placeCentered(UILabel *lab, CGFloat centerX, CGFloat topY, CGFloat height, CGFloat containerW) {
    if (containerW <= 0) containerW = [UIScreen mainScreen].bounds.size.width;
    lab.frame = CGRectMake(0, topY, containerW, height);
    lab.textAlignment = NSTextAlignmentCenter;
    lab.center = CGPointMake(centerX, topY + height / 2.0);
}

// 右对齐放置：rightX 为文本右边缘（右为基准，向左延伸），宽度自适应文字内容
static void placeRightAligned(UILabel *lab, CGFloat rightX, CGFloat topY, CGFloat height, CGFloat containerW) {
    if (containerW <= 0) containerW = [UIScreen mainScreen].bounds.size.width;
    lab.textAlignment = NSTextAlignmentRight;
    [lab sizeToFit];
    CGRect f = lab.frame;
    f.size.height = height;
    f.origin.y = topY;
    f.origin.x = rightX - f.size.width;
    if (f.origin.x < 0) f.origin.x = 0;
    lab.frame = f;
}

// 日期 / 星期 / 农历布局应用：用缓存参数重算位置与字体颜色（文字更新后调用，保证右缘/尺寸与当前文字一致）
static void layoutDateWeekViews(CGFloat containerW) {
    if (containerW <= 0) containerW = [UIScreen mainScreen].bounds.size.width;
    if (gDateLabel) {
        placeRightAligned(gDateLabel, gDateX, gDateY, gDateS + 10, containerW);
        gDateLabel.font = gDateFont;
        gDateLabel.textColor = gDateColor;
    }
    if (gWeekLabel) {
        placeCentered(gWeekLabel, gWeekX, gWeekY, gWeekS + 10, containerW);
        gWeekLabel.font = gWeekFont;
        gWeekLabel.textColor = gWeekColor;
    }
    if (gLunarLabel) {
        // 农历默认与日期同样右对齐（X 为右边缘），用户可在面板用独立 X/Y 调整；
        // 也可把 LunarAlign 设为 center 走居中。这里统一右对齐，和日期成组。
        placeRightAligned(gLunarLabel, gLunarX, gLunarY, gLunarS + 10, containerW);
        gLunarLabel.font = gLunarFont;
        gLunarLabel.textColor = gLunarColor;
    }
}

// 沿锚点到 window 的祖先链，关闭所有 clipsToBounds=YES 的视图，避免高 HGHT 字形被系统视图裁掉。
// 返回被关闭裁剪的视图类名列表（用于诊断）。只改裁剪标志、不改 frame/布局，锁屏视图重建后会重新创建。
static NSString *BTUnclipAnchorChain(UIView *anchor) {
    NSMutableArray<NSString *> *changed = [NSMutableArray array];
    UIView *cur = anchor;
    NSInteger depth = 0;
    while (cur && depth < 14) {
        if (cur.clipsToBounds) {
            [changed addObject:[NSString stringWithFormat:@"%@(d%ld)", NSStringFromClass([cur class]), (long)depth]];
            cur.clipsToBounds = NO;
        }
        cur = cur.superview;
        depth++;
    }
    return changed.count ? [changed componentsJoinedByString:@","] : @"none";
}

static void ensureContainer(void) {
    if (gContainer) return;

    UIView *anchor = findNativeAnchor();
    BOOL fellBackToWindow = NO;
    if (!anchor) { anchor = bestDisplayWindow(); fellBackToWindow = YES; }
    if (!anchor) { writeLog(@"[ERR] 找不到挂载锚点"); return; }

    gAnchorView = anchor;
    // 锚点（CSProminentDisplayView）bounds 只有约 693 高，而自定义文本标签 Y 可能落在屏幕底部；
    // 容器取屏幕全屏尺寸、关闭裁剪，子视图超出锚点 bounds 仍可渲染，同时继续挂在动画锚点内跟随 transform。
    gContainer = [[UIView alloc] initWithFrame:[UIScreen mainScreen].bounds];
    gContainer.backgroundColor = [UIColor clearColor];
    gContainer.userInteractionEnabled = NO;
    gContainer.clipsToBounds = NO;
    gContainer.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [anchor addSubview:gContainer];

    // 关闭锚点到 window 链上的裁剪，防止高 HGHT 字形被系统视图边界切掉
    NSString *unclipped = BTUnclipAnchorChain(anchor);

    gHourLabel = [[BTTimeLabel alloc] init];   // 时间专用：顶部对齐 + 实测高度防裁切
    gHourLabel.backgroundColor = [UIColor clearColor];
    gHourLabel.textColor = [UIColor whiteColor];
    gHourLabel.adjustsFontSizeToFitWidth = NO;
    gHourLabel.textAlignment = NSTextAlignmentCenter;
    gMinuteLabel = makeLabel();
    gColonLabel = makeLabel();   // 177：拆分 compact 横排冒号（默认隐藏，ENTER 淡入）
    gDateLabel = makeLabel();
    gWeekLabel = makeLabel();
    gLunarLabel = makeLabel();
    gCustomLabel = makeLabel();
    [gContainer addSubview:gHourLabel];
    [gContainer addSubview:gMinuteLabel];
    [gContainer addSubview:gColonLabel];
    [gContainer addSubview:gDateLabel];
    [gContainer addSubview:gWeekLabel];
    [gContainer addSubview:gLunarLabel];
    [gContainer addSubview:gCustomLabel];

    writeLog([NSString stringWithFormat:
        @"[OK]%s anchor=%@ window=%@ bounds=%@ unclipped=%@\n  anchor chain=%@",
        fellBackToWindow ? " [FALLBACK-WINDOW]" : "",
        NSStringFromClass([anchor class]),
        NSStringFromClass([anchor.window class]),
        NSStringFromCGRect(anchor.bounds),
        unclipped,
        describeViewChain(anchor)]);
}

// 锁屏视图重建后，容器脱离窗口树时重新挂回当前动画锚点
static void relinkIfNeeded(void) {
    if (!gContainer) return;
    if (gContainer.window) return;

    UIView *anchor = findNativeAnchor();
    BOOL fellBackToWindow = NO;
    if (!anchor) { anchor = bestDisplayWindow(); fellBackToWindow = YES; }
    if (!anchor) return;

    gAnchorView = anchor;
    gContainer.frame = [UIScreen mainScreen].bounds;
    gContainer.clipsToBounds = NO;
    [anchor addSubview:gContainer];
    NSString *unclipped = BTUnclipAnchorChain(anchor);
    writeLog([NSString stringWithFormat:
        @"[RELINK]%s anchor=%@ window=%@ unclipped=%@",
        fellBackToWindow ? " [FALLBACK-WINDOW]" : "",
        NSStringFromClass([anchor class]), NSStringFromClass([anchor.window class]), unclipped]);
}

// ===================== BigTime 时间渲染（applyStyles 与回缩动画共用） =====================
// 用指定 HGHT 轴与顶部 Y 渲染时间 label；宽度/粗细/字号/水平中心/颜色/容器宽用 gBT* 缓存。
// 回缩动画每帧只改 axis/topY，其余参数保持不变——即“只收缩垂直长度，宽度/粗细/字号不动”。
// ===================== v199 LTClockPreview：编辑期时钟提升预览层坐标补偿 =====================
static BOOL gLTClockPreviewLifted = NO;
static CGFloat gLTClockLiftDX = 0.0;
static CGFloat gLTClockLiftDY = 0.0;

static void BTApplyTimeLayout(CGFloat axis, CGFloat topY) {
    if (!gHourLabel || !gContainer) return;
    CGFloat containerW = gBTContainerW > 0.0 ? gBTContainerW : gContainer.bounds.size.width;
    if (containerW <= 0.0) containerW = [UIScreen mainScreen].bounds.size.width;

    // 162：compact 形变动画期间用 gAltWeightCur 插值字重（匹配日期），其余时刻用用户设置的 gBTWeight。
    CGFloat applyWeight = (gAltWeightCur > 0.0) ? gAltWeightCur : gBTWeight;
    UIFont *vf = BTMakeVariableFont(gBTSize, axis, gBTWidth, applyWeight);
    if (!vf) vf = [UIFont systemFontOfSize:gBTSize weight:UIFontWeightSemibold];
    gBTLastAppliedAxis = axis;   // 记录当前真实渲染轴，供大封面形变动画取无缝起点
    gHourLabel.font = vf;   // 保留，供诊断日志读取 fontName/lineHeight
    gHourLabel.layer.affineTransform = CGAffineTransformIdentity;
    LTGlassSetTimeTextColor(gHourLabel, gBTColor ?: [UIColor whiteColor]);
    gHourLabel.textAlignment = NSTextAlignmentCenter;
    gHourLabel.clipsToBounds = NO;
    gHourLabel.backgroundColor = [UIColor clearColor];

    // 关键：label 顶部 y 与高度都固定（高度按 HGHT=500 最大字形预留，防裁切），
    // 回缩时只改 axis，绝不改 frame.y / frame.height —— 顶部位置恒定。
    CGFloat cx = gBTCenterX * containerW;
    CGFloat maxGlyphH = BTMaxGlyphHeight(gBTSize);
    CGFloat labelH = ceil(maxGlyphH * 1.10 + gBTSize * 0.20);
    CGFloat labelX = cx - containerW / 2.0;
    CGFloat frameX = labelX, frameY = topY;
    if (gLTClockPreviewLifted) {
        // 编辑悬浮态：gHourLabel 在 overlay window 顶层，按「容器→宿主」平移补偿还原屏幕原位，
        // 拉长时只改 axis 使字形向下增长，frame.y（顶部位置）保持固定不动。
        frameX += gLTClockLiftDX;
        frameY += gLTClockLiftDY;
    }
    gHourLabel.frame = CGRectMake(frameX, frameY, containerW, labelH);

    // CoreText 自绘：baseline 锚定固定字形顶。
    // 字形顶相对 baseline 在各 HGHT 下几乎不变（axs66 围绕 baseline 向下拉长），
    // 故 btTopInBounds 取一个固定小内边距，配合当前 axis 的 topRelBaseline 反算 baselineY，
    // 使任意 HGHT 下字形视觉顶都钉在 label 顶部同一位置，只有底部随 HGHT 上收/下放。
    if ([gHourLabel isKindOfClass:[BTTimeLabel class]]) {
        BTTimeLabel *tl = (BTTimeLabel *)gHourLabel;
        // 复用上面已构建的 vf 实测字形顶相对 baseline（maxY），避免重复建字体
        CGFloat mn = 0.0, mx = 0.0;
        CGFloat measured = BTMeasureGlyphBounds(vf, &mn, &mx);
        if (measured > 0.0) gBTLastGlyphH = measured;   // 缓存当帧 ink 高，供形变动画精确算字形中心
        CGFloat topRel = (measured > 0.0 && mx > 0.0) ? mx : gBTSize * 0.715;
        tl.btFont = vf;
        tl.btColor = gBTColor ?: [UIColor whiteColor];
        tl.btTopInBounds = gBTSize * 0.04;   // 字形顶距 label 顶的固定视觉内边距
        tl.btTopRelBaseline = topRel;
        if (tl.btText.length == 0) tl.btText = gHourLabel.text ?: @"";
        [tl setNeedsDisplay];
    }

    // HGHT/wdth/wght/字号变化会改变字形 mask；transform 动画由玻璃子视图自动跟随。
    LTGlassSyncLabel(gHourLabel);
}

// ===================== 通知 / 音乐播放器出现时：时间高度回缩状态机 =====================
// 检测：锁屏 window 视图树递归找“通知卡片”或“音乐媒体控件”（不依赖私有数据模型，只看视图几何/类名）。
// 动画：CADisplayLink 指数插值 HGHT 轴与顶部 Y，平滑收缩/恢复；到达目标后暂停省电。
// 触发：gTimer 0.12s tick 内 0.2s 节流轮询 + 现有通知布局 hook 回调（BTShrinkSchedulePoll）。

// CADisplayLink 的 target 必须是 ObjC 对象，用一个轻量驱动类转发到 C 函数。
static void BTShrinkTick(CADisplayLink *link);

@interface BTShrinkDriver : NSObject
+ (instancetype)shared;
- (void)tick:(CADisplayLink *)link;
@end
@implementation BTShrinkDriver
+ (instancetype)shared {
    static BTShrinkDriver *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [[BTShrinkDriver alloc] init]; });
    return inst;
}
- (void)tick:(CADisplayLink *)link { BTShrinkTick(link); }
@end

static UIWindow *BTFindKeyWindow(void) {
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                if (w.isKeyWindow) return w;
            }
        }
    }
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                if (w) return w;
            }
        }
    }
    return nil;
}

// 枚举当前所有 scene 的所有 window（封面放大态理论上在锁屏 window，但兜底扫全部，防止独立 window 漏检）
static NSArray<UIWindow *> *BTAllWindows(void) {
    NSMutableArray *arr = [NSMutableArray array];
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                if (w && ![arr containsObject:w]) [arr addObject:w];
            }
        }
    }
    return arr;
}

// 所有 window 概览（类名/frame/key/hidden），放大事件时写入日志，确认封面到底在哪个 window。
static NSString *BTAllWindowsOverview(void) {
    NSMutableArray *parts = [NSMutableArray array];
    for (UIWindow *w in BTAllWindows()) {
        [parts addObject:[NSString stringWithFormat:@"%@ %.0fx%.0f@(%.0f,%.0f)%@%@",
            NSStringFromClass(w.class), w.bounds.size.width, w.bounds.size.height,
            w.bounds.origin.x, w.bounds.origin.y,
            w.isKeyWindow ? @"/key" : @"", w.hidden ? @"/HID" : @""]];
    }
    return [parts componentsJoinedByString:@" || "];
}

// 递归扫描：命中通知卡片/音乐控件返回 YES；outTop 输出最靠上命中视图相对 window 的顶部 y，
// outClass 输出其类名，outView 输出该视图引用（供每帧直接读实时 frame，实现拖动跟手）。
static BOOL BTShrinkScanView(UIView *view, UIWindow *win, CGFloat *outTop, NSString **outClass, UIView **outView) {
    if (!view) return NO;
    NSString *cn = NSStringFromClass(view.class) ?: @"";
    BOOL isNotif = [cn containsString:@"Notification"] || [cn containsString:@"Platter"] ||
                   [cn containsString:@"LongLook"] || [cn containsString:@"ShortLook"] ||
                   [cn containsString:@"NotificationBanner"];
    BOOL isMedia = [cn containsString:@"MediaControls"] || [cn containsString:@"NowPlaying"] ||
                   [cn containsString:@"PlayingView"] || [cn containsString:@"MediaPlayer"];
    // 排除列表/控制器/封面容器本身（它们类名也含 Notification，但不是卡片）
    BOOL isContainer = [cn containsString:@"ListView"] || [cn containsString:@"ListViewController"] ||
                       [cn containsString:@"CoverSheet"] || [cn containsString:@"NotificationList"];
    BOOL hit = NO;
    if ((isNotif || isMedia) && !isContainer &&
        view.bounds.size.width > 120.0 && view.bounds.size.height > 40.0 &&
        !view.hidden && view.alpha > 0.05 && view.window) {
        CGRect r = [view convertRect:view.bounds toView:win];
        if (CGRectGetMaxY(r) > 0.0 && CGRectGetMinY(r) < win.bounds.size.height) {
            CGFloat top = CGRectGetMinY(r);
            if (outTop && top < *outTop) {
                *outTop = top;
                if (outClass) *outClass = cn;
                if (outView) *outView = view;
            }
            hit = YES;
        }
    }
    for (UIView *sub in view.subviews) {
        if (BTShrinkScanView(sub, win, outTop, outClass, outView)) hit = YES;
    }
    return hit;
}

// 统计锁屏 window 内可见的通知 cell 总数与“普通通知内容视图”数（NCNotificationShortLookView/
// LongLookView）。音乐播放器 cell 走 NCNotificationListSupplementaryHostingView+PLPlatterView+
// CSActivityItemContentView，不含 ShortLook/LongLook（真机 LockTime.log 07:04 视图树铁证），
// 故在已确认音乐 item 存在时，normal>=1（或 cell 总数>=2）即“通知+音乐共存”。
// 共存时系统把音乐卡整体上移（真机 top 315/345，与用户上滑区重叠），v39 绝对 top 锚点失效，
// 需改用卡片自身高度二态；纯音乐仍走 top 锚点，用户上滑不投票，零回归。
static void BTCountNotificationCoexist(UIWindow *win, NSInteger *outTotal, NSInteger *outNormal) {
    if (outTotal) *outTotal = 0;
    if (outNormal) *outNormal = 0;
    if (!win) return;
    NSInteger total = 0, normal = 0;
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:win];
    while (stack.count) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];
        if (!v) continue;
        @autoreleasepool {
            NSString *cn = NSStringFromClass(v.class) ?: @"";
            if (!v.hidden && v.alpha > 0.05 && v.window) {
                CGRect r = [v convertRect:v.bounds toView:win];
                BOOL onScreen = (r.size.width > 120.0 && r.size.height > 40.0 &&
                                 CGRectGetMaxY(r) > 0.0 && CGRectGetMinY(r) < win.bounds.size.height);
                if (onScreen && [cn containsString:@"NCNotificationListCell"]) total++;
                if (onScreen && ([cn containsString:@"NCNotificationShortLookView"] ||
                                  [cn containsString:@"NCNotificationLongLookView"])) normal++;
            }
            [stack addObjectsFromArray:v.subviews];
        }
    }
    if (outTotal) *outTotal = total;
    if (outNormal) *outNormal = normal;
}

// v36：全屏模态扫描（CSFullscreenNotificationView / CSModalView 体系）。
// 真机证据：点锁屏音乐封面进入全屏专辑封面时，CoverSheet 呈现 CSFullscreenNotificationView（CSModalView 子类），
// 其 frame 相对 SBCoverSheetWindow 为 top=0、高≈屏高；旧版碰撞扫描曾据此把时间压到 100。
// 严格门控（防 v28 壁纸误判）：
//   ① 强类名：CSFullscreenNotificationView / CSModalView / CSModalPresentationViewController 的 view；
//   ② 几何：相对所在 window 的 minY ≤ 8pt（顶部钉死）、高度 ≥ 屏高 80%、宽度 ≥ 屏宽 70%；
//   ③ 可见：!hidden、alpha>0.05、有 window；
//   ④ window 必须是锁屏窗口（SBCoverSheetWindow / 含 CoverSheet 的 window），壁纸/主屏/控制中心等噪声 window 直接排除。
// 返回 YES 时 outView/outWin/outClass 输出最符合条件的一个（取面积最大）。
static BOOL BTShrinkScanFullscreenModal(UIWindow *win, UIView **outView, UIWindow **outWin, NSString **outClass) {
    if (!win || win.hidden || win.alpha <= 0.05 || !win.rootViewController.view) return NO;
    NSString *wcn = NSStringFromClass(win.class) ?: @"";
    // 只在锁屏/封面窗口找全屏模态；壁纸安全窗、主屏、控制中心、状态栏、键盘、切换器等一律不扫
    BOOL isCoverWin = [wcn containsString:@"CoverSheet"] || [wcn containsString:@"LockScreen"] ||
                      [wcn containsString:@"SBDashBoard"];
    if (!isCoverWin) return NO;

    UIView *best = nil;
    CGFloat bestArea = 0.0;
    NSString *bestClass = nil;
    CGFloat screenW = win.bounds.size.width > 0 ? win.bounds.size.width : [UIScreen mainScreen].bounds.size.width;
    CGFloat screenH = win.bounds.size.height > 0 ? win.bounds.size.height : [UIScreen mainScreen].bounds.size.height;

    // 迭代栈遍历（避免递归 block 自捕获在 CI -Werror,-Wuninitialized 下失败）
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:win.rootViewController.view];
    while (stack.count) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];
        if (!v) continue;
        @autoreleasepool {
            NSString *cn = NSStringFromClass(v.class) ?: @"";
            BOOL strong = [cn isEqualToString:@"CSFullscreenNotificationView"] ||
                          [cn isEqualToString:@"CSModalView"] ||
                          [cn containsString:@"CSFullscreenNotification"];
            if (strong && !v.hidden && v.alpha > 0.05 && v.window) {
                CGRect r = [v convertRect:v.bounds toView:win];
                BOOL topPinned = CGRectGetMinY(r) <= 8.0;
                BOOL tallEnough = CGRectGetHeight(r) >= screenH * 0.80;
                BOOL wideEnough = CGRectGetWidth(r) >= screenW * 0.70;
                BOOL onScreen = CGRectGetMaxY(r) > 0.0 && CGRectGetMinY(r) < screenH;
                if (topPinned && tallEnough && wideEnough && onScreen) {
                    CGFloat area = CGRectGetWidth(r) * CGRectGetHeight(r);
                    if (area > bestArea) {
                        bestArea = area; best = v; bestClass = cn;
                    }
                }
            }
            [stack addObjectsFromArray:v.subviews];
        }
    }
    if (best) {
        if (outView) *outView = best;
        if (outWin) *outWin = win;
        if (outClass) *outClass = bestClass;
        return YES;
    }
    return NO;
}

// v36：安全读取 CSListItem.groupingIdentifier（私有头未导入，用 performSelector 动态调用，
// 避免 “no known instance method” 编译错误；respondsToSelector + @try 双保险，绝不崩溃）。
static NSString *BTSafeGroupingIdentifier(id item) {
    if (!item || ![item respondsToSelector:@selector(groupingIdentifier)]) return nil;
    @try {
        id gid = [item performSelector:@selector(groupingIdentifier)];
        if ([gid isKindOfClass:[NSString class]]) return gid;
    } @catch (__unused NSException *e) {}
    return nil;
}

// 判断类名是否为“音乐/媒体容器”（用于把容器内的大图片视图识别为封面）
static BOOL BTIsMediaContainerClass(NSString *cn) {
    return [cn containsString:@"Platter"] || [cn containsString:@"MediaControls"] ||
           [cn containsString:@"NowPlaying"] || [cn containsString:@"PlayingView"] ||
           [cn containsString:@"MediaPlayer"] || [cn containsString:@"MediaItem"] ||
           [cn containsString:@"Artwork"] || [cn containsString:@"AlbumArt"] ||
           [cn containsString:@"Music"];
}

// 干扰类：控制中心/键盘/系统输入/我们自建的时间标签/桌面图标，绝不能当成锁屏大封面。
static BOOL BTIsArtworkNoiseClass(NSString *cn) {
    return [cn hasPrefix:@"CCUI"] || [cn hasPrefix:@"BSUI"] ||
           [cn hasPrefix:@"UIInputSet"] || [cn hasPrefix:@"UIKeyboard"] ||
           [cn hasPrefix:@"UIRemoteKeyboard"] || [cn hasPrefix:@"BTTimeLabel"] ||
           [cn hasPrefix:@"SBHomeScreen"] || [cn hasPrefix:@"SBIcon"] ||
           [cn hasPrefix:@"SBFolder"] || [cn hasPrefix:@"SBAppStatusBar"] ||
           [cn containsString:@"Wallpaper"];
}

// 沿 superview 链判断是否处于媒体容器内（tick 每帧复核单个缓存封面时用；递归扫描用 inMedia 标志）。
static BOOL BTViewHasMediaAncestor(UIView *v) {
    UIView *p = v.superview;
    int depth = 0;
    while (p && depth < 24) {
        if (BTIsMediaContainerClass(NSStringFromClass(p.class) ?: @"")) return YES;
        p = p.superview;
        depth++;
    }
    return NO;
}

// 沿 superview 链判断是否处于“锁屏卡片”内（通知卡与音乐卡共用 PLPlatterView / NCNotificationListCell）。
// 比 BTViewHasMediaAncestor 更宽：连通知列表 cell / LongLook / ShortLook 也算，用于紧凑态锁定封面时的容器门控。
static BOOL BTViewHasCardAncestor(UIView *v) {
    UIView *p = v.superview;
    int depth = 0;
    while (p && depth < 28) {
        NSString *cn = NSStringFromClass(p.class) ?: @"";
        if ([cn containsString:@"Platter"] || [cn containsString:@"NotificationListCell"] ||
            [cn containsString:@"LongLook"] || [cn containsString:@"ShortLook"] ||
            [cn containsString:@"MediaControls"] || [cn containsString:@"NowPlaying"] ||
            [cn containsString:@"PlayingView"] || [cn containsString:@"MediaPlayer"] ||
            [cn containsString:@"MediaItem"] || [cn containsString:@"MRU"]) return YES;
        p = p.superview;
        depth++;
    }
    return NO;
}

// 沿 superview 链判断是否处于壁纸/模糊/快照/背景等噪声层（锁屏内几何兜底排除用，防壁纸快照误判）。
static BOOL BTViewHasNoiseAncestor(UIView *v) {
    UIView *p = v.superview;
    int depth = 0;
    while (p && depth < 24) {
        NSString *cn = NSStringFromClass(p.class) ?: @"";
        if ([cn containsString:@"Wallpaper"] || [cn containsString:@"Background"] ||
            [cn containsString:@"Backdrop"] || [cn containsString:@"Blur"] ||
            [cn containsString:@"EffectView"] || [cn containsString:@"Snapshot"] ||
            [cn containsString:@"Portal"] || [cn containsString:@"Poster"] ||
            [cn containsString:@"Replica"]) return YES;
        p = p.superview;
        depth++;
    }
    return NO;
}

// 非锁屏 window 黑名单：封面命中扫描只在锁屏 window 内进行；壁纸窗口是 v28 事故根源，永久排除。
static BOOL BTIsNoiseWindowClass(NSString *cn) {
    if (!cn || cn.length == 0) return YES;
    return [cn containsString:@"Wallpaper"] || [cn containsString:@"HomeScreen"] ||
           [cn containsString:@"ControlCenter"] || [cn containsString:@"StatusBar"] ||
           [cn containsString:@"Keyboard"] || [cn containsString:@"InputSet"] ||
           [cn containsString:@"Switcher"] || [cn containsString:@"AlertItem"] ||
           [cn containsString:@"Recording"] || [cn containsString:@"Screenshot"] ||
           [cn containsString:@"Medusa"] || [cn containsString:@"TextEffects"] ||
           [cn containsString:@"ReusePool"] || [cn containsString:@"Snapper"];
}

// 大封面几何判据（用视图自身 bounds，不受 transform/坐标转换影响）。
// 全屏专辑封面在 320 坐标系约 240x243（近方形），放宽比例到 0.5~2.2 以兼容不同机型/裁剪。
static BOOL BTArtworkLooksBig(CGFloat w, CGFloat h, CGFloat screenW, CGFloat screenH) {
    if (w <= 0.0 || h <= 0.0 || screenW <= 0.0 || screenH <= 0.0) return NO;
    if (w >= screenW * 0.50 && h >= screenH * 0.22) return YES;
    if (w >= 150.0 && h >= 120.0 && w >= screenW * 0.45) return YES;
    return NO;
}

// 视图在 window 坐标系中的“实际显示尺寸”：兼容“直接改 bounds”和“transform 缩放”两种放大实现。
// 系统点封面放大时可能只对封面做 transform scale（bounds 仍停在 60），只看 bounds 会漏检；
// convertRect:toView: 会累积整棵层级的 transform，取它与 bounds 的较大者即视觉尺寸。
static void BTVisualSizeInWindow(UIView *v, UIWindow *win, CGFloat *outW, CGFloat *outH) {
    CGFloat bw = v.bounds.size.width, bh = v.bounds.size.height;
    CGFloat vw = bw, vh = bh;
    if (win && v.window) {
        CGRect r = [v convertRect:v.bounds toView:win];
        if (r.size.width > 0.0 && r.size.height > 0.0) {
            vw = r.size.width;
            vh = r.size.height;
        }
    }
    if (outW) *outW = MAX(bw, vw);
    if (outH) *outH = MAX(bh, vh);
}

// 157：读视图在 window 坐标中的“实时视觉矩形”。系统封面大小切换用 CA 动画时，model layer 的
// frame 在动画期间保持旧值、仅 presentationLayer 每帧渐变，动画结束才提交；旧代码 convertRect:
// toView: 读 model，几何判定必然等 ~400ms 动画结束。这里优先读 presentationLayer（动画中为当前视觉值），
// 并在同一 presentation 树内转换到 window 根 layer；无 presentation（静止/未上屏）时回退 model。
static CGRect BTVisualRectInWindow(UIView *v, UIWindow *win) {
    if (!v || !win) return CGRectNull;
    CALayer *pres = v.layer.presentationLayer;
    if (pres && pres.bounds.size.width > 0.0 && pres.bounds.size.height > 0.0) {
        CALayer *winRoot = win.layer.presentationLayer ?: win.layer;
        CGRect r = [pres convertRect:pres.bounds toLayer:winRoot];
        if (r.size.width > 0.0 && r.size.height > 0.0 &&
            !CGRectIsInfinite(r) && !CGRectIsNull(r)) {
            return r;
        }
    }
    return [v convertRect:v.bounds toView:win];
}

// 163：与 BTVisualRectInWindow 同一视觉时基（presentationLayer）的“视图内点 → window 坐标”转换。
// 碰撞函数取时间顶部时必须与卡片 cardTop（presentationLayer）同时基：旧实现用 model convertPoint:，
// 上滑手势中锚点 model 与 presentation 不同步，曾出现 cardT=418 而 labelTop=-668 的垃圾帧，
// 导致 overlap 误判、musicCompact/碰撞分支在阈值附近横跳、时间底部在卡片顶部抖动。
static CGPoint BTVisualPointInWindow(UIView *v, CGPoint p, UIWindow *win) {
    if (!v || !win) return CGPointMake(0.0, CGFLOAT_MAX);
    CALayer *pres = v.layer.presentationLayer;
    CALayer *winRoot = win.layer.presentationLayer ?: win.layer;
    if (pres && pres.bounds.size.width > 0.0 && pres.bounds.size.height > 0.0) {
        CGPoint q = [pres convertPoint:p toLayer:winRoot];
        if (isfinite(q.x) && isfinite(q.y)) return q;
    }
    return [v convertPoint:p toView:win];
}

// v37：在锁屏 window 内扫描“音乐大封面/长看”对应的大内容宿主视图。
// iOS17 封面本身是 _UIScenePresentationView 远程图层（SpringBoard 看不到封面 UIImageView/MRUArtworkView），
// 但承载它的宿主（CSActivityItemViewController.view / 展开 PLPlatterView / NCNotificationLongLookView）在视图树内，
// 展开时进入“大封面区”。严格门控防 v28 壁纸误判：
//   ① 自身或祖先类名含音乐/媒体/远程/长看/通知关键词；② w≥180 h≥140、顶部 y∈[110,470]、不铺满整屏；
//   ③ 排除时间/日期容器与壁纸/背景/模糊/快照/Portal 噪声层；④ 可见且在 window 上。
// 命中时缓存到 gMusicBigContentView（弱引用），返回 YES。
static BOOL BTScanMusicBigContent(UIWindow *win, NSTimeInterval now) {
    if (!win || win.hidden || win.alpha <= 0.05 || !win.rootViewController.view) return NO;
    CGFloat screenW = win.bounds.size.width > 0 ? win.bounds.size.width : [UIScreen mainScreen].bounds.size.width;
    CGFloat screenH = win.bounds.size.height > 0 ? win.bounds.size.height : [UIScreen mainScreen].bounds.size.height;
    UIView *best = nil;
    CGFloat bestArea = 0.0, bestW = 0.0, bestH = 0.0;

    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:win.rootViewController.view];
    while (stack.count) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];
        if (!v) continue;
        @autoreleasepool {
            if (!v.hidden && v.alpha > 0.05 && v.window) {
                NSString *cn = NSStringFromClass(v.class) ?: @"";
                BOOL musicRelated = NO;
                UIView *p = v;
                int depth = 0;
                while (p && depth < 20) {
                    NSString *pcn = NSStringFromClass(p.class) ?: @"";
                    if ([pcn containsString:@"Platter"] || [pcn containsString:@"LongLook"] ||
                        [pcn containsString:@"ExpandedPlatter"] || [pcn containsString:@"Artwork"] ||
                        [pcn containsString:@"MRU"] || [pcn containsString:@"MediaControls"] ||
                        [pcn containsString:@"NowPlaying"] || [pcn containsString:@"ActivityItem"] ||
                        [pcn containsString:@"RemoteContent"] || [pcn containsString:@"ScenePresentation"] ||
                        [pcn containsString:@"_UIRemoteView"] || [pcn containsString:@"ShortLook"] ||
                        [pcn containsString:@"Notification"]) {
                        musicRelated = YES;
                        break;
                    }
                    p = p.superview;
                    depth++;
                }
                BOOL isTime = [cn containsString:@"ProminentTime"] || [cn containsString:@"ProminentDisplay"] ||
                              [cn containsString:@"LockScreenDate"] || [cn containsString:@"DateView"];
                BOOL isNoise = BTViewHasNoiseAncestor(v) ||
                               [cn containsString:@"Wallpaper"] || [cn containsString:@"Backdrop"] ||
                               [cn containsString:@"Background"] || [cn containsString:@"Portal"] ||
                               [cn containsString:@"Replica"] || [cn containsString:@"Snapshot"];
                if (musicRelated && !isTime && !isNoise) {
                    CGRect r = [v convertRect:v.bounds toView:win];
                    CGFloat w = r.size.width, h = r.size.height;
                    CGFloat top = CGRectGetMinY(r);
                    BOOL sizeOK = (w >= 180.0 && h >= 140.0);
                    BOOL posOK = (top >= 110.0 && top <= 470.0 && CGRectGetMaxY(r) <= screenH - 30.0);
                    BOOL notFull = !(w >= screenW * 0.98 && h >= screenH * 0.98);
                    if (sizeOK && posOK && notFull) {
                        CGFloat area = w * h;
                        if (area > bestArea) {
                            bestArea = area; best = v; bestW = w; bestH = h;
                        }
                    }
                }
            }
            [stack addObjectsFromArray:v.subviews];
        }
    }
    if (best) {
        gMusicBigContentView = best;
        gMusicBigContentW = bestW;
        gMusicBigContentH = bestH;
        gMusicBigContentAt = now;
        return YES;
    }
    return NO;
}

// v37：音乐结构精简 dump（仅 gMusicItemPresent 时由 poll 限频调用）。
// 输出所有音乐/媒体相关类名视图 + 所有 ≥120x120 非背景视图的 window 坐标，
// 一次真机日志即可看清“大封面态”的真实宿主类名与几何，弥补远程场景看不到封面的盲区。
static NSString *BTDumpMusicStructure(UIWindow *win) {
    NSMutableArray<NSString *> *media = [NSMutableArray array];
    NSMutableArray<NSString *> *big = [NSMutableArray array];
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:win.rootViewController.view];
    NSUInteger n = 0;
    while (stack.count && n < 500) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];
        if (!v) continue;
        n++;
        @autoreleasepool {
            NSString *cn = NSStringFromClass(v.class) ?: @"";
            CGRect r = v.window ? [v convertRect:v.bounds toView:win] : v.frame;
            NSString *vis = [NSString stringWithFormat:@"%@ %.0fx%.0f@(%.0f,%.0f)%@%@",
                cn, r.size.width, r.size.height, r.origin.x, r.origin.y,
                v.hidden ? @" HID" : @"", (v.alpha < 0.05) ? @" INV" : @""];
            BOOL mediaCls = [cn containsString:@"Platter"] || [cn containsString:@"LongLook"] ||
                [cn containsString:@"Expanded"] || [cn containsString:@"Artwork"] ||
                [cn containsString:@"MRU"] || [cn containsString:@"Media"] ||
                [cn containsString:@"NowPlaying"] || [cn containsString:@"Activity"] ||
                [cn containsString:@"Remote"] || [cn containsString:@"Scene"] ||
                [cn containsString:@"Modal"] || [cn containsString:@"ShortLook"] ||
                [cn containsString:@"Notification"] || [cn containsString:@"CoverSheet"];
            if (mediaCls && media.count < 60) [media addObject:vis];
            BOOL isNoise = BTViewHasNoiseAncestor(v) || [cn containsString:@"Wallpaper"] ||
                           [cn containsString:@"Backdrop"] || [cn containsString:@"Background"];
            if (!isNoise && r.size.width >= 120.0 && r.size.height >= 120.0 && big.count < 30)
                [big addObject:vis];
            [stack addObjectsFromArray:v.subviews];
        }
    }
    return [NSString stringWithFormat:@"MEDIA[%@] BIG[%@]",
            [media componentsJoinedByString:@" | "], [big componentsJoinedByString:@" | "]];
}

// v39：综合“进程内真实状态信号”判断音乐大封面/长看展开。
// 设计原则（根治 v37/v38 几何误判）：
//  · 不再用卡片 top/bottom/高度/bigView 几何——真机截图证明大小封面时控制条几何完全相同；
//  · 只采用系统在“封面展开/收起”时主动维护的布尔/枚举状态，且全部要求音乐身份门控；
//  · 信号分两类：
//      展开信号（命中即进入大封面态）：MRU showArtworkView=YES / expandedContent=YES /
//        MRU layout 处于展开枚举（真机校准前先把“非紧凑”的已知值纳入，见下）/
//        上层 longLook=YES / inlineRemoteVisible=YES / modalRemoteContent=YES / supp=YES；
//      收起信号（明确回到小封面）：上述布尔全部为 NO 且持续 0.6s，或 MRU layout 回到紧凑值。
//  · 用 gMusicCoverExpanded 做状态维持，跨过动画/轮询空窗，避免中途抖动。
//
// 关于 MRU layout 枚举：头文件未导出数值。iOS17 MediaControls 内部常见布局为
//  0=compact(小封面紧凑)、1=expanded(展开大封面)、2=fullscreen(全屏)，但不同版本可能不同。
//  因此 v39 不硬编码单一枚举，而是：①记录原始值到日志；②把“明确的展开布尔”(showArtworkView/
//  expandedContent/longLook/inline)作为主判定；③layout 仅在其值相对“紧凑基线”变化且伴随点按/
//  展开布尔时辅助。真机一次日志即可锁定枚举，下版精确收口。
static BOOL BTMusicStateExpanded(NSTimeInterval now, NSString **outSrc) {
    if (!gMusicItemPresent) {
        // 音乐 item 已移除：复位展开态
        gMusicCoverExpanded = NO;
        return NO;
    }
    NSMutableArray<NSString *> *expand = [NSMutableArray array];

    // —— 展开信号（新鲜度窗口 2.0s，覆盖动画与轮询间隔）——
    if (gMRUShowArtwork && now - gMRUShowArtworkAt < 2.0) [expand addObject:@"mruArtwork"];
    if (gMRUExpandedContent && now - gMRUExpandedContentAt < 2.0) [expand addObject:@"mruExpanded"];
    if (gMusicLongLookShowing && now - gMusicLongLookAt < 2.0) [expand addObject:@"longLook"];
    if (gMainPageLongLook && now - gMainPageLongLookAt < 2.0) [expand addObject:@"mainLongLook"];
    if (gInlineRemoteVisible && now - gInlineRemoteAt < 2.0) [expand addObject:@"inlineRemote"];
    if (gModalRemoteContent && now - gModalRemoteAt < 2.0) [expand addObject:@"modalRemote"];
    if (gMusicSupplementaryShowing && now - gMusicSupplementaryAt < 2.0) [expand addObject:@"supp"];
    // 注意：MRU layout(long long) 枚举值在 iOS17 头文件未导出、真机尚未校准，且紧凑基线可能在
    // 大封面态首次记录而错位，故 v39 不把 layout 数值作为触发信号（仅在 MUSIC-EXPAND 日志里诊断），
    // 避免未知枚举误判重演 v38“一开音乐就恒 100”。主判定由已用真机点按因果验证的几何状态机负责。

    // —— 收起信号（明确为 NO 且持续）——
    BOOL mruArtworkOff = (!gMRUShowArtwork || now - gMRUShowArtworkAt > 2.0);
    BOOL mruExpandedOff = (!gMRUExpandedContent || now - gMRUExpandedContentAt > 2.0);
    BOOL longLookOff = (!gMusicLongLookShowing || now - gMusicLongLookAt > 2.0) &&
                       (!gMainPageLongLook || now - gMainPageLongLookAt > 2.0);
    BOOL inlineOff = (!gInlineRemoteVisible || now - gInlineRemoteAt > 2.0) &&
                     (!gModalRemoteContent || now - gModalRemoteAt > 2.0);
    BOOL suppOff = (!gMusicSupplementaryShowing || now - gMusicSupplementaryAt > 2.0);
    BOOL allCollapsed = mruArtworkOff && mruExpandedOff && longLookOff && inlineOff && suppOff;

    if (expand.count > 0) {
        gMusicCoverExpanded = YES;
        gMusicCoverExpandedAt = now;
        gMusicCoverCollapsedAt = 0;
    } else if (gMusicCoverExpanded) {
        // 已处于展开态：若所有展开信号都消失并持续 0.6s，才判定收起（跨过动画空窗）
        if (allCollapsed) {
            if (gMusicCoverCollapsedAt == 0) gMusicCoverCollapsedAt = now;
            if (now - gMusicCoverCollapsedAt >= 0.6) {
                gMusicCoverExpanded = NO;
                gMusicCoverCollapsedAt = 0;
            }
        } else {
            gMusicCoverCollapsedAt = 0;
        }
    }

    if (outSrc) {
        if (gMusicCoverExpanded && expand.count) *outSrc = [expand componentsJoinedByString:@"+"];
        else if (gMusicCoverExpanded) *outSrc = @"held";
        else *outSrc = @"";
    }
    return gMusicCoverExpanded;
}

// v39：基于音乐主卡宿主实时 frame 的二态判定（真机点按因果铁证，见全局变量注释）。
// 输入：主卡 window 坐标 top/height/width、屏高、是否音乐身份、当前时间。
// 输出：YES=大封面展开（应缩到最短轴）；NO=小封面紧凑/非音乐（应恢复拉长/走碰撞）。
// 设计要点（真机 BigTime.log 03:26:57-03:27:10 点按因果 + 全量 frame 统计）：
//  · 只在“宽度≥0.78屏宽、高度 110~185”的主卡上投票，排除 304x64 通知堆叠小卡与全屏容器；
//  · 大封面锚点 300x137@y450：h≤150 且 top≥0.60屏高（416）；
//  · 小封面锚点 300x167@y420：h≥154 且 top≤0.64屏高（443）；
//  · 动画中间态 144@448 / 160@416 会自然落入对应方向（向大/小封面过渡），跟随动画；
//  · 上滑态 y326/360/376 不满足任一锚点 → 不投票，保持上一稳定态（由碰撞分支处理上滑挤压）；
//  · 连续 3 帧（约 50ms）同向才翻转，仅防单帧抖动，不引入明显滞后；
//  · 音乐身份丢失（卡片消失/切走）时复位。
// 158：锁屏是否在前台（锁定/锁屏界面可见）。优先用 lockScreenDidAppear/Disappear 维护的
// gLockVisible 快速路径；再用 CoverSheet window 可见性兜底（防止个别路径漏发生命周期）。
// 解锁到桌面时返回 NO——此时锁屏 window 隐藏、卡片随锁屏一起读不到属正常，绝不能据此判“音乐卡消失”。
static BOOL BTLockScreenActive(void) {
    if (gLockVisible) return YES;
    @try {
        // 用 BTAllWindows（UIWindowScene.windows 兼容封装），避免直接用已弃用的 UIApplication.windows 触发 -Werror
        for (UIWindow *w in BTAllWindows()) {
            NSString *cn = NSStringFromClass(w.class) ?: @"";
            if ([cn containsString:@"CoverSheet"] && !w.hidden && w.alpha > 0.01 &&
                w.bounds.size.height > 100.0) {
                return YES;
            }
        }
    } @catch (__unused NSException *e) {}
    return NO;
}

static BOOL BTMusicGeomExpanded(CGFloat top, CGFloat h, CGFloat w, CGFloat screenH, CGFloat screenW,
                                BOOL musicPresent, NSTimeInterval now, NSString **outSrc,
                                BOOL notifCoexist, BOOL modalActive) {
    BOOL isMainCard = (w >= screenW * 0.78 && h >= 110.0 && h <= 185.0 && screenH > 0.0);
    if (!musicPresent || !isMainCard) {
        if (!musicPresent) {
            // 音乐身份移除（removeItem / setNowPlayingItem:nil）：立即复位几何候选/基准。
            // 注意 gMusicMainCardGone 必须锁存到“主卡几何真正恢复”或 addItem 才清，不能在这里清——
            // 否则下一帧残留的 bigArt/state 信号会把 wantAlt 重新拉起、打断 compact 退出动画。
            gMusicGeomExpanded = NO;
            gMusicGeomCandidate = NO;
            gMusicGeomCandidateFrames = 0;
            gMusicGeomBaseH = 0.0;
            gMusicGeomBaseTop = 0.0;
            gMusicGeomPrevH = 0.0;
            gMusicGeomStableFrames = 0;
            gMusicGeomTrend = 0;
            gMusicMainCardLostAt = 0.0;
            if (gMusicMainCardGone && outSrc) *outSrc = @"gone";
        } else {
            // 身份仍在但主卡几何不满足。区分两种情况：
            //  (a) cardH/cardW=0：卡片视图彻底消失（hasCard=NO，被隐藏/移出 window/释放），可能是系统
            //      转场空窗（日志中瞬时 cardH=0 很常见），也可能是音乐被系统杀后台/手动划掉且 removeItem
            //      未触发；宽限 0.6s 后判定真消失，复位 compact，修复“时间永久停在小时间”。
            //  (b) h/w>0 但尺寸不符（如 64pt 通知堆叠小卡/折叠态）：卡片仍在，不判消失、保持上一稳定态，零回归。
            BOOL cardAbsent = (h <= 0.0 || w <= 0.0);
            if (!cardAbsent) {
                gMusicMainCardLostAt = 0.0;
            } else if (!BTLockScreenActive()) {
                // 158：解锁到桌面/锁屏 window 隐藏期间，卡片随锁屏一起不可见、读不到属正常。
                // 不启动消失计时、不锁存 gone、保持当前几何态；再锁屏卡片恢复后由恢复块清 lostAt，
                // 避免“暂停→解锁桌面→再锁屏”时误判 gone，导致时间已回大时间但封面仍是大封面。
                gMusicMainCardLostAt = 0.0;
            } else if (modalActive) {
                // 全屏专辑/音乐模态转场期间主卡会被隐藏或移到别的 window（cardH=0），属正常转场而非
                // 音乐消失：暂停消失计时，避免误退出 compact（模态回缩由旧链 fsActive 接管）。
                gMusicMainCardLostAt = 0.0;
            } else if (gMusicMainCardLostAt <= 0.0) {
                gMusicMainCardLostAt = now;
            } else if (!gMusicMainCardGone && now - gMusicMainCardLostAt >= 0.6) {
                gMusicMainCardGone = YES;
                gMusicGeomExpanded = NO;
                gMusicGeomCandidate = NO;
                gMusicGeomCandidateFrames = 0;
                gMusicGeomBaseH = 0.0;
                gMusicGeomPrevH = 0.0;
                gMusicGeomStableFrames = 0;
                gMusicGeomTrend = 0;
                if (outSrc) *outSrc = @"gone";
                writeLog([NSString stringWithFormat:
                    @"[MUSIC-GONE] 主卡几何持续消失%.1fs（musicPresent=%d）→ 复位 compact 退出小时间",
                    now - gMusicMainCardLostAt, musicPresent]);
            }
        }
        if (outSrc && !gMusicMainCardGone) *outSrc = @"";
        return gMusicGeomExpanded;
    }
    // 主卡几何恢复：仅在“刚从消失态恢复”的那一帧重置趋势（避免旧 h 造成假趋势）。
    // 绝不能每帧清零 prevH，否则下面的帧间趋势永远无法累积。
    BOOL justRecovered = (gMusicMainCardGone || gMusicMainCardLostAt > 0.0);
    gMusicMainCardLostAt = 0.0;
    gMusicMainCardGone = NO;
    if (justRecovered) {
        gMusicGeomTrend = 0;
        gMusicGeomPrevH = 0.0;
    }

    // 157：presentation 实时值。输入 h/top 已由 tick 改用 BTVisualRectInWindow 读 presentationLayer，
    // CA 切换动画期间每帧都在变（旧 model 读法要等动画结束 ~400ms 才读到最终值）。
    CGFloat dh = (gMusicGeomPrevH > 0.0) ? (h - gMusicGeomPrevH) : 0.0;
    // 帧间高度趋势：连续同向变化 ≥0.5pt/帧 累计（负=高度减小=展开，正=高度增大=收起）。
    // 用帧间趋势而非“相对固定基准偏离”，翻转后立刻反向也能在 2 帧内响应，不依赖基准刷新时机。
    if (dh <= -0.5) {
        gMusicGeomTrend = (gMusicGeomTrend < 0) ? gMusicGeomTrend - 1 : -1;
    } else if (dh >= 0.5) {
        gMusicGeomTrend = (gMusicGeomTrend > 0) ? gMusicGeomTrend + 1 : 1;
    } else {
        gMusicGeomTrend = 0;
    }
    gMusicGeomPrevH = h;
    // 稳定基准（仅日志诊断）：连续 ~4 帧高度几乎不变则刷新到当前值
    if (fabs(dh) < 0.6) {
        gMusicGeomStableFrames++;
        if (gMusicGeomStableFrames >= 4) {
            gMusicGeomBaseH = h;
            gMusicGeomBaseTop = top;
        }
    } else {
        gMusicGeomStableFrames = 0;
    }
    if (gMusicGeomBaseH <= 0.0) {
        gMusicGeomBaseH = h;
        gMusicGeomBaseTop = top;
    }

    // 终态严格锚点（v39 真机验收，稳定确认/诊断用）：纯音乐“高度+绝对 top 锚点”（大封面 h≤150 且
    // top≥416；小封面 h≥154 且 top≤443），用户上滑 y326/360/376 不满足锚点→不投票走碰撞，零回归。
    // 通知+音乐共存时音乐卡被整体上移（真机 top 315/345），绝对 top 锚点失效；但高度二态稳定
    // （大封面 h≈137/144、小封面 h≈160/167），故共存时只用高度判定。
    BOOL finalExpand, finalCompact;
    if (notifCoexist) {
        finalExpand = (h <= 150.0);
        finalCompact = (h >= 154.0);
    } else {
        finalExpand = (h <= 150.0 && top >= screenH * 0.60);
        finalCompact = (h >= 154.0 && top <= screenH * 0.64);
    }
    // 157 早期趋势投票：连续 2 帧同向变化且已离开当前稳定高度区（展开 h≤160 / 收起 h≥144，约为二态
    // 差 30pt 的 23%，动画早期即越过），让时间形变与封面 CA 动画同步启动；旧逻辑等 model 提交 ~400ms。
    // 上滑只改 top 不改 h（dh≈0，趋势清零）、静止 dh≈0，均不会触发。
    BOOL trendExpand = NO, trendCompact = NO;
    if (notifCoexist) {
        trendExpand = (gMusicGeomTrend <= -2) && (h <= 160.0);
        trendCompact = (gMusicGeomTrend >= 2) && (h >= 144.0);
    } else {
        trendExpand = (gMusicGeomTrend <= -2) && (h <= 160.0) && (top >= screenH * 0.56);
        trendCompact = (gMusicGeomTrend >= 2) && (h >= 144.0) && (top <= screenH * 0.68);
    }
    BOOL voteExpand = finalExpand || trendExpand;
    BOOL voteCompact = finalCompact || trendCompact;
    BOOL trendVote = trendExpand || trendCompact;

    // 162：触摸交互窗口内的“累计位移”快速确认（适配系统 CA 慢启动 + 跨进程布局延迟）。
    // 旧 trend 要求单帧 dh≥0.5 且累计离开稳定区 7pt（h≤160/h≥144），真机 dt≈455ms 才翻转；
    // 慢启动早期单帧 dh 很小、trend 反复清零。这里在触摸后 1.2s 窗口内，改用相对稳定基准 gMusicGeomBaseH
    // 的累计位移：高度持续单向移动 ≥3.5pt 且最近帧不反向即投票，cardH 刚动就确认（约 100~180ms）。
    // 点暂停/切歌/进度/空白时 cardH 恒定（真机稳定段波动 ≤2pt），累计位移到不了 3.5pt，绝不误触。
    BOOL inTapWindow162 = (gMusicInteractionAt > 0.0 && now - gMusicInteractionAt < 1.2);
    BOOL fastExpand = NO, fastCompact = NO;
    if (inTapWindow162 && gMusicGeomBaseH > 0.0) {
        CGFloat accumH = h - gMusicGeomBaseH;   // 负=高度减小=展开；正=高度增大=收起
        if (accumH <= -3.5 && gMusicGeomTrend <= 0) fastExpand = YES;
        else if (accumH >= 3.5 && gMusicGeomTrend >= 0) fastCompact = YES;
    }
    if (fastExpand) { voteExpand = YES; trendVote = YES; }
    if (fastCompact) { voteCompact = YES; trendVote = YES; }

    if (voteExpand || voteCompact) {
        BOOL candidate = voteExpand;
        // 154：用户主动点按切换后的 1.2s 窗口内，几何二态是确定性的，防抖 3→2 帧（60fps 下约 32ms）；
        // 157：趋势投票本身已由“连续偏离基准 7pt”确认方向，同样 2 帧即可；其余非交互窗口保持 3 帧防噪声。
        BOOL inTapWindow = (gMusicInteractionAt > 0.0 && now - gMusicInteractionAt < 1.2);
        NSInteger needFrames = (inTapWindow || trendVote) ? 2 : 3;
        if (candidate == gMusicGeomExpanded) {
            gMusicGeomCandidateFrames = 0;
        } else {
            if (gMusicGeomCandidate != candidate) {
                gMusicGeomCandidate = candidate;
                gMusicGeomCandidateFrames = 1;
            } else {
                gMusicGeomCandidateFrames++;
            }
            if (inTapWindow || trendVote) {
                writeLog([NSString stringWithFormat:
                    @"[MUSIC-GEOM] 候选 f=%ld/%ld %@ %@ top=%.0f h=%.0f trend=%ld baseH=%.0f dt=%.0fms src=%@",
                    (long)gMusicGeomCandidateFrames, (long)needFrames,
                    candidate ? @"大封面" : @"小封面",
                    trendVote ? @"趋势" : @"终态",
                    top, h, (long)gMusicGeomTrend, gMusicGeomBaseH,
                    BTMSinceInteraction(), gTickFromPoll ? @"poll" : @"link"]);
            }
            if (gMusicGeomCandidateFrames >= needFrames) {
                gMusicGeomExpanded = candidate;
                gMusicGeomCandidateFrames = 0;
                writeLog([NSString stringWithFormat:
                    @"[MUSIC-GEOM] 翻转 → %@ (%@ top=%.0f h=%.0f w=%.0f screenH=%.0f dt=%.0fms src=%@ tapWin=%d",
                    candidate ? @"大封面展开→缩100" : @"小封面紧凑→恢复拉长",
                    trendVote ? @"趋势提前" : @"终态",
                    top, h, w, screenH,
                    BTMSinceInteraction(), gTickFromPoll ? @"poll" : @"link", inTapWindow]);
            }
        }
    }

    gMusicGeomLastTop = top;
    gMusicGeomLastH = h;
    if (outSrc) {
        if (gMusicGeomExpanded) {
            *outSrc = voteExpand ? (trendExpand ? @"geomBigTrend" : @"geomBig") : @"geomBigHold";
        } else {
            *outSrc = voteCompact ? (trendCompact ? @"geomSmallTrend" : @"geomSmall") : @"";
        }
    }
    return gMusicGeomExpanded;
}

// 递归扫描“放大的音乐封面”（只在锁屏 window 内调用，绝不遍历壁纸等其它 window）。
// 不依赖单一私有类名（iOS17 各版本类名可能变化），用多信号：
//   ① 类名含 Artwork/AlbumArt/ArtView/CoverView（强信号，近方形且不铺满）；
//   ② 位于音乐容器内的 UIImageView 子类（封面通常是图片视图，近方形且不铺满）；
//   ③ 仅锁屏 window 内的严格几何兜底：普通 UIImageView、近方形、150~0.96屏宽 / 120~0.65屏高、
//      不铺满、且祖先链不含壁纸/模糊/快照/背景类（防 v28 壁纸全屏快照误判）。
// 紧凑态小封面约 56~92pt，远低于阈值，不会误判；大封面约 240pt、全屏封面更宽，均命中。
// outBigView/outBigClass/outW/outH 输出最大的命中封面；
// outCandidates 记录所有封面候选；outBigShapes 记录所有“大尺寸视图”的真实类名（兜底校准）。
static BOOL BTShrinkScanArtwork(UIView *view, UIWindow *win, BOOL inMedia,
                                UIView **outBigView, NSString **outBigClass,
                                CGFloat *outW, CGFloat *outH,
                                NSMutableArray *outCandidates, NSMutableArray *outBigShapes) {
    if (!view) return NO;
    NSString *cn = NSStringFromClass(view.class) ?: @"";
    BOOL selfMedia = inMedia || BTIsMediaContainerClass(cn);

    BOOL nameArt = [cn containsString:@"Artwork"] || [cn containsString:@"AlbumArt"] ||
                   [cn containsString:@"ArtView"] || [cn containsString:@"CoverView"] ||
                   [cn containsString:@"ArtworkView"];
    BOOL isImageView = [view isKindOfClass:[UIImageView class]];
    BOOL noise = BTIsArtworkNoiseClass(cn);
    BOOL candidate = !noise && (nameArt || (selfMedia && isImageView));

    BOOL big = NO;
    if (!view.hidden && view.alpha > 0.05 && view.window) {
        // 判定尺寸用“视觉尺寸”（bounds 与 transform/层级变换后的 window 坐标矩形取大），
        // 兼容系统用 transform scale 放大封面（bounds 不变）的情况；r 仍用于记录坐标。
        CGFloat w = view.bounds.size.width, h = view.bounds.size.height;
        CGRect r = [view convertRect:view.bounds toView:win];
        if (r.size.width > 0.0 && r.size.height > 0.0) {
            w = MAX(w, r.size.width);
            h = MAX(h, r.size.height);
        }
        CGFloat screenW = win.bounds.size.width > 0 ? win.bounds.size.width : [UIScreen mainScreen].bounds.size.width;
        CGFloat screenH = win.bounds.size.height > 0 ? win.bounds.size.height : [UIScreen mainScreen].bounds.size.height;
        BOOL looksBig = BTArtworkLooksBig(w, h, screenW, screenH);

        // 诊断：所有大尺寸可见视图（不要求是封面候选），用于在漏检时定位真实类名
        if (outBigShapes && looksBig && outBigShapes.count < 18) {
            CGFloat ratio = w / MAX(h, 1.0);
            if (ratio >= 0.45 && ratio <= 2.4) {
                [outBigShapes addObject:[NSString stringWithFormat:@"%@ %.0fx%.0f@(%.0f,%.0f)%@",
                    cn, w, h, CGRectGetMinX(r), CGRectGetMinY(r),
                    (nameArt ? @"/ART" : (isImageView ? @"/IMG" : @""))]];
            }
        }
        if (candidate && w > 20.0 && h > 20.0 && outCandidates) {
            [outCandidates addObject:[NSString stringWithFormat:@"%@ %.0fx%.0f@(%.0f,%.0f)%@",
                cn, w, h, CGRectGetMinX(r), CGRectGetMinY(r), nameArt ? @"/name" : @"/img"]];
        }
        // 命中层（高置信，杜绝壁纸误判）：
        //  ① 强封面类名（MRUArtworkView 等）且近方形；
        //  ② 媒体容器内的 UIImageView 且近方形、不铺满整个 window。
        //  绝不能用“脱离容器的超大 UIImageView”兜底：壁纸窗口 _SBWallpaperSecureWindow 里的
        //  壁纸就是 320x693 全屏 UIImageView，v28 曾因此把时间永久压到 100（拉长失效事故）。
        BOOL hit = NO;
        if (looksBig && !noise) {
            CGFloat ratio = w / MAX(h, 1.0);
            BOOL squareish = (ratio >= 0.50 && ratio <= 2.0);
            BOOL fillsWindow = (w >= screenW * 0.98 && h >= screenH * 0.98);
            BOOL isLockWin = (win == gContainer.window);
            if (nameArt && squareish && !fillsWindow) {
                // 强封面类名（MRUArtworkView/AlbumArt/CoverView），近方形且不铺满
                hit = YES;
            } else if (selfMedia && isImageView && squareish && !fillsWindow) {
                // 媒体容器内的图片视图（封面通常是 UIImageView）
                hit = YES;
            } else if (isLockWin && isImageView && squareish && !fillsWindow &&
                       w >= 150.0 && h >= 120.0 &&
                       w <= screenW * 0.96 && h <= screenH * 0.65 &&
                       !BTViewHasNoiseAncestor(view)) {
                // 锁屏内几何兜底：全屏展开时封面可能被移到媒体容器外、类名是普通 UIImageView。
                // 严格尺寸（排除 320x693 全屏竖图/壁纸）+ 排除壁纸/模糊/快照祖先，杜绝 v28 壁纸误判。
                hit = YES;
            }
        }
        if (hit) {
            big = YES;
            if (outBigView && (!*outBigView || w > *outW)) {
                *outBigView = view;
                if (outBigClass) *outBigClass = cn;
                if (outW) *outW = w;
                if (outH) *outH = h;
            }
        }
    }
    for (UIView *sub in view.subviews) {
        if (BTShrinkScanArtwork(sub, win, selfMedia, outBigView, outBigClass, outW, outH,
                                outCandidates, outBigShapes)) big = YES;
    }
    return big;
}

// 音乐卡片容器类（比 BTIsMediaContainerClass 更严格：不含 Artwork 自身，用于定位“卡片”而非封面）。
static BOOL BTIsMusicCardClass(NSString *cn) {
    return [cn containsString:@"Platter"] || [cn containsString:@"MediaControls"] ||
           [cn containsString:@"NowPlaying"] || [cn containsString:@"PlayingView"] ||
           [cn containsString:@"MediaPlayer"] || [cn containsString:@"MediaItem"] ||
           [cn containsString:@"MRU"] || [cn containsString:@"Music"];
}

// 严格“音乐播放上下文”：祖先链含音乐播放器专属类（MRU=MediaRemoteUI / MediaControls / NowPlaying 等）。
// 注意不能只认 Platter——iOS17 通知卡也用 PLPlatterView，否则通知里的应用图标会被误当成封面。
static BOOL BTViewHasMusicContext(UIView *v) {
    UIView *p = v.superview;
    int depth = 0;
    while (p && depth < 28) {
        NSString *cn = NSStringFromClass(p.class) ?: @"";
        if ([cn containsString:@"MRU"] || [cn containsString:@"MediaControls"] ||
            [cn containsString:@"NowPlaying"] || [cn containsString:@"PlayingView"] ||
            [cn containsString:@"MediaPlayer"] || [cn containsString:@"MediaItem"]) return YES;
        p = p.superview;
        depth++;
    }
    return NO;
}

// 155：触摸点是否落在“锁屏音乐卡”上（双向点击唤醒用）。
// 真机视图树铁证（LockTime(3).log 2106 棵树）：音乐卡 = NCNotificationListCell 内的
// PLPlatterView → CSActivityItemContentView（远程场景宿主）；普通通知卡走 ShortLookView/LongLookView，
// 不含 CSActivityItemContentView。故用“音乐专属祖先 + 排除通知 LongLook/ShortLook”双保险，
// 避免点通知卡时误唤醒时间2动画。
static BOOL BTViewIsMusicCardTouch(UIView *v) {
    if (!v) return NO;
    UIView *p = v;
    int depth = 0;
    BOOL musicStrong = NO;
    while (p && depth < 30) {
        NSString *cn = NSStringFromClass(p.class) ?: @"";
        if ([cn containsString:@"ShortLook"] || [cn containsString:@"LongLook"]) return NO; // 通知卡，排除
        if ([cn containsString:@"CSActivityItemContentView"] ||
            [cn containsString:@"CSActivityItemViewController"] ||
            [cn containsString:@"MRU"] || [cn containsString:@"MediaControls"] ||
            [cn containsString:@"NowPlaying"] || [cn containsString:@"PlayingView"] ||
            [cn containsString:@"MediaPlayer"] || [cn containsString:@"MediaItem"]) {
            musicStrong = YES;
        }
        p = p.superview;
        depth++;
    }
    return musicStrong;
}

// 找封面最近的音乐卡片容器（诊断用）。
static UIView *BTFindMusicCardAncestor(UIView *v) {
    UIView *p = v.superview;
    int depth = 0;
    while (p && depth < 28) {
        if (BTIsMusicCardClass(NSStringFromClass(p.class) ?: @"")) return p;
        p = p.superview;
        depth++;
    }
    return nil;
}

// 递归：在锁屏 window 内定位音乐卡片并锁定其封面（紧凑小封面也锁定，供 tick 持续跟踪放大）。
// 与 BTShrinkScanArtwork 的区别：后者只在封面“已变大”时命中；本函数在紧凑态就锁定卡片内封面，
// 这样点封面放大（同一 view 改 frame，或被系统移到全屏容器）时，tick 都能凭弱引用/基准尺寸识别。
// 识别双保险：① 强封面类名（MRUArtworkView/AlbumArt/CoverView，通知图标不会叫这些）；
//             ② 媒体容器内近方形 UIImageView 且祖先有严格音乐上下文（排除通知应用图标）。
static BOOL BTShrinkLockArtworkRec(UIView *view,
                                   UIView **outArt, NSString **outClass,
                                   CGFloat *outW, CGFloat *outH, UIView **outCard) {
    if (!view) return NO;
    NSString *cn = NSStringFromClass(view.class) ?: @"";
    BOOL found = NO;
    if (!BTIsArtworkNoiseClass(cn) && view.window && !view.hidden && view.alpha > 0.05) {
        CGFloat w = view.bounds.size.width, h = view.bounds.size.height;
        if (w >= 28.0 && h >= 28.0 && w <= 360.0 && h <= 360.0) {
            BOOL nameArt = [cn containsString:@"Artwork"] || [cn containsString:@"AlbumArt"] ||
                           [cn containsString:@"CoverView"] || [cn containsString:@"ArtView"];
            BOOL isImg = [view isKindOfClass:[UIImageView class]];
            CGFloat ratio = w / MAX(h, 1.0);
            BOOL squareish = (ratio >= 0.58 && ratio <= 1.75);
            BOOL musicCtx = BTViewHasMusicContext(view);
            // v35：iOS17 真机音乐卡包在 NCNotificationListCell -> PLPlatterView 内，祖先链未必有
            // MRU/MediaControls 强类名（v34 日志 lock=- 即因此锁不到）。新增“卡片容器内封面尺寸图片”路径：
            // 必须在 Platter/通知 cell 等卡片容器内、尺寸落在紧凑封面区间(54~180)、且无壁纸/模糊/快照噪声祖先。
            // 注意：这里只负责“紧凑态锁定跟踪”，真正触发缩到 100 仍由 tick 的放大几何(absBig/relBig+shapeOK)
            // 严格门控，通知小图标(通常<54pt)不会被锁，即使误锁也不会在未放大时压时间，杜绝 v28 式永久误压。
            BOOL cardCtx = BTViewHasCardAncestor(view);
            BOOL noNoiseAnc = !BTViewHasNoiseAncestor(view);
            BOOL coverSize = (w >= 54.0 && w <= 180.0 && h >= 54.0 && h <= 180.0);
            BOOL isCover = (nameArt && squareish) ||
                           (isImg && squareish && w >= 44.0 && musicCtx) ||
                           (isImg && squareish && coverSize && cardCtx && noNoiseAnc);
            if (isCover) {
                CGFloat area = w * h;
                BOOL curName = *outClass && ([*outClass containsString:@"Artwork"] ||
                                             [*outClass containsString:@"AlbumArt"] ||
                                             [*outClass containsString:@"CoverView"]);
                BOOL replace = NO;
                if (!*outArt) replace = YES;
                else if (nameArt && !curName) replace = YES;
                else if (nameArt == curName && area > (*outW * *outH)) replace = YES;
                if (replace) {
                    *outArt = view;
                    if (outClass) *outClass = cn;
                    if (outW) *outW = w;
                    if (outH) *outH = h;
                    if (outCard) *outCard = BTFindMusicCardAncestor(view);
                    found = YES;
                }
            }
        }
    }
    for (UIView *sub in view.subviews) {
        if (BTShrinkLockArtworkRec(sub, outArt, outClass, outW, outH, outCard)) found = YES;
    }
    return found;
}

static BOOL BTShrinkLockArtworkInCard(UIView *root,
                                      UIView **outArt, NSString **outClass,
                                      CGFloat *outW, CGFloat *outH, UIView **outCard) {
    if (outArt) *outArt = nil;
    if (outClass) *outClass = nil;
    if (outW) *outW = 0;
    if (outH) *outH = 0;
    if (outCard) *outCard = nil;
    return BTShrinkLockArtworkRec(root, outArt, outClass, outW, outH, outCard);
}

// dump 整个 window 视图树（限节点数/长度），放大瞬间写入日志，供漏检时一次定位真实类名与层级。
// 用迭代栈而非递归 block：避免 block 自捕获在 -Werror 下报 “variable is null when captured”。
static NSString *BTDumpViewTree(UIView *root, NSUInteger maxNodes, NSUInteger maxLen) {
    NSMutableString *s = [NSMutableString string];
    if (!root) return s;
    if (maxLen == 0) maxLen = 2400;
    NSMutableArray<NSArray *> *stack = [NSMutableArray arrayWithObject:@[root, @(0)]];
    NSUInteger n = 0;
    while (stack.count > 0 && n < maxNodes && s.length <= maxLen) {
        NSArray *top = stack.lastObject;
        [stack removeLastObject];
        UIView *v = top[0];
        NSUInteger depth = [top[1] unsignedIntegerValue];
        n++;
        CGRect wr = v.window ? [v convertRect:v.bounds toView:v.window] : v.frame;
        NSString *pad = [@"" stringByPaddingToLength:depth * 2 withString:@" " startingAtIndex:0];
        [s appendFormat:@"\n%@%@ %.0fx%.0f@(%.0f,%.0f)%@%@",
            pad, NSStringFromClass(v.class), wr.size.width, wr.size.height,
            wr.origin.x, wr.origin.y,
            v.hidden ? @" HID" : @"", (v.alpha < 0.05) ? @" INVIS" : @""];
        // 子视图逆序入栈，保证按原顺序深度优先输出
        NSArray<UIView *> *subs = v.subviews;
        for (NSInteger i = (NSInteger)subs.count - 1; i >= 0; i--) {
            [stack addObject:@[subs[i], @(depth + 1)]];
        }
    }
    return s;
}

// 递归收集锁屏 window 内所有“媒体/封面相关”视图摘要（类名+量化尺寸/位置+可见性）。
// 用于独立诊断文件：即使封面没被命中，也能看到真实音乐卡/封面类名、尺寸与所在层级。
// 尺寸/位置量化到 16pt，使静止态签名稳定、放大动画中只在跨网格时变化。
static NSString *BTDumpMediaViews(UIView *root) {
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    NSMutableArray<NSArray *> *stack = [NSMutableArray arrayWithObject:@[root, @(0)]];
    NSUInteger n = 0;
    while (stack.count > 0 && n < 400 && out.count < 80) {
        NSArray *top = stack.lastObject;
        [stack removeLastObject];
        UIView *v = top[0];
        n++;
        NSString *cn = NSStringFromClass(v.class) ?: @"";
        BOOL media = [cn containsString:@"MRU"] || [cn containsString:@"Artwork"] ||
                      [cn containsString:@"AlbumArt"] || [cn containsString:@"NowPlaying"] ||
                      [cn containsString:@"MediaControls"] || [cn containsString:@"Platter"] ||
                      [cn containsString:@"MediaPlayer"] || [cn containsString:@"PlayingView"] ||
                      [cn containsString:@"CoverView"] || [cn containsString:@"Music"];
        if (media) {
            CGRect r = v.window ? [v convertRect:v.bounds toView:v.window] : v.frame;
            CGFloat qw = round(v.bounds.size.width / 16.0) * 16.0;
            CGFloat qh = round(v.bounds.size.height / 16.0) * 16.0;
            CGFloat qx = round(r.origin.x / 16.0) * 16.0;
            CGFloat qy = round(r.origin.y / 16.0) * 16.0;
            [out addObject:[NSString stringWithFormat:@"%@ %.0fx%.0f@(%.0f,%.0f)%@%@",
                cn, qw, qh, qx, qy,
                v.hidden ? @" HID" : @"", (v.alpha < 0.05) ? @" INVIS" : @""]];
        }
        NSArray<UIView *> *subs = v.subviews;
        for (NSInteger i = (NSInteger)subs.count - 1; i >= 0; i--) {
            [stack addObject:@[subs[i], @(0)]];
        }
    }
    return [out componentsJoinedByString:@" | "];
}

// 锁屏顶层结构粗签名（前 3 层：类名 + 子视图数 + 量化到 32pt 的尺寸，不含 origin）。
// 作用：即使音乐卡/封面类名不在 BTDumpMediaViews 关键词表里，只要它作为新视图出现或尺寸变化，
// 签名就会变，从而触发一次完整视图树 dump，保证真机一定能留下真实结构。
static NSString *BTLockStructureSig(UIView *root) {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    NSMutableArray<NSArray *> *stack = [NSMutableArray arrayWithObject:@[root, @(0)]];
    NSUInteger n = 0;
    while (stack.count > 0 && n < 140) {
        NSArray *top = stack.lastObject;
        [stack removeLastObject];
        UIView *v = top[0];
        NSInteger depth = [top[1] integerValue];
        n++;
        if (depth <= 3) {
            CGFloat qw = round(v.bounds.size.width / 32.0) * 32.0;
            CGFloat qh = round(v.bounds.size.height / 32.0) * 32.0;
            [parts addObject:[NSString stringWithFormat:@"%@(d%ld,n%lu,%.0fx%.0f)",
                NSStringFromClass(v.class) ?: @"?", (long)depth,
                (unsigned long)v.subviews.count, qw, qh]];
        }
        if (depth < 3) {
            for (UIView *sub in v.subviews) [stack addObject:@[sub, @(depth + 1)]];
        }
    }
    return [parts componentsJoinedByString:@","];
}

// v35 诊断：安全 KVC 探测音乐卡片身份/模型关联 key。
// Designer 逆向证实 groupingIdentifier==com.apple.MediaRemoteUI 是 iOS17 真机有效的音乐卡强身份信号，
// 但它挂在 CSListItemManager 的 item 模型上；本函数沿“视图自身 + 祖先链”尝试读取常见身份/模型 key，
// 仅用于诊断（respondsToSelector 预检 + @try 全包裹，绝不崩溃），一次真机日志即可确认该信号在视图层挂在哪。
static NSString *BTProbeIdentity(UIView *v) {
    NSMutableArray<NSString *> *hits = [NSMutableArray array];
    NSArray<NSString *> *keys = @[
        @"groupingIdentifier", @"_groupingIdentifier", @"groupingID",
        @"identifier", @"_identifier", @"notification", @"request",
        @"_notificationRequest", @"item", @"_item", @"mediaItem", @"nowPlayingInfo"
    ];
    UIView *cur = v;
    int depth = 0;
    while (cur && depth < 14 && hits.count < 8) {
        for (NSString *key in keys) {
            @try {
                SEL sel = NSSelectorFromString(key);
                if (![cur respondsToSelector:sel]) continue;
                id val = [cur valueForKey:key];
                if (!val) continue;
                NSString *desc = @"";
                if ([val isKindOfClass:[NSString class]]) {
                    desc = val;
                } else {
                    // 模型对象：再尝试读一层 groupingIdentifier/identifier，便于看到真实分组 ID
                    NSString *sub = nil;
                    for (NSString *sk in @[@"groupingIdentifier", @"_groupingIdentifier",
                                           @"identifier", @"_identifier", @"sectionIdentifier"]) {
                        @try {
                            SEL ssel = NSSelectorFromString(sk);
                            if ([val respondsToSelector:ssel]) {
                                id sv = [val valueForKey:sk];
                                if ([sv isKindOfClass:[NSString class]] && [(NSString *)sv length]) {
                                    sub = sv;
                                    break;
                                }
                            }
                        } @catch (__unused NSException *e) {}
                    }
                    desc = [NSString stringWithFormat:@"%@%@",
                            NSStringFromClass([val class]) ?: @"?",
                            sub ? [NSString stringWithFormat:@":%@", sub] : @""];
                }
                if (desc.length) {
                    if (desc.length > 90) desc = [[desc substringToIndex:90] stringByAppendingString:@"…"];
                    [hits addObject:[NSString stringWithFormat:@"d%d.%@=%@", depth, key, desc]];
                }
            } @catch (__unused NSException *e) {}
        }
        cur = cur.superview;
        depth++;
    }
    return [hits componentsJoinedByString:@" | "];
}

// v35 诊断：专项 dump 锁屏内所有“卡片/媒体容器”的子树。
// 解决 v34 痛点：MEDIA-SNAP 整窗树被 320 节点/6000 字符截断在 NCNotificationListCell 层，
// 卡片内部的封面类名/层级完全看不到。这里对每个卡片容器单独 dump（带祖先链 + 每个 UIImageView
// 视觉尺寸 + 身份 KVC 探测），并在末尾汇总该卡片内全部图片视图。
static NSString *BTDumpCardSubtrees(UIWindow *win, NSUInteger maxCards) {
    NSMutableArray<UIView *> *cards = [NSMutableArray array];
    NSMutableSet<UIView *> *seen = [NSMutableSet set];
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:win];
    while (stack.count > 0 && cards.count < maxCards) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];
        NSString *cn = NSStringFromClass(v.class) ?: @"";
        BOOL isCard = [cn containsString:@"Platter"] || [cn containsString:@"NotificationListCell"] ||
                      [cn containsString:@"LongLook"] || [cn containsString:@"ShortLook"] ||
                      [cn containsString:@"MediaControls"] || [cn containsString:@"NowPlaying"] ||
                      [cn containsString:@"PlayingView"] || [cn containsString:@"MediaPlayer"] ||
                      [cn containsString:@"MRUArtwork"] || [cn containsString:@"ArtworkView"];
        if (isCard && v.window && !v.hidden && v.alpha > 0.05 && ![seen containsObject:v]) {
            [cards addObject:v];
            [seen addObject:v];
            continue;   // 找到卡片后不深入其内部找内层卡片（内部由 BTDumpViewTree 完整展开）
        }
        for (UIView *s in v.subviews) [stack addObject:s];
    }

    NSMutableString *out = [NSMutableString string];
    for (UIView *card in cards) {
        NSString *cn = NSStringFromClass(card.class) ?: @"?";
        CGRect r = [card convertRect:card.bounds toView:win];
        NSMutableArray<NSString *> *anc = [NSMutableArray array];
        UIView *p = card.superview;
        int d = 0;
        while (p && d < 16) {
            [anc addObject:NSStringFromClass(p.class) ?: @"?"];
            p = p.superview;
            d++;
        }
        [out appendFormat:@"\n── CARD %@ %.0fx%.0f@(%.0f,%.0f) win=%@ anc=[%@]",
            cn, r.size.width, r.size.height, r.origin.x, r.origin.y,
            NSStringFromClass(win.class) ?: @"?",
            [anc componentsJoinedByString:@" < "]];
        NSString *idn = BTProbeIdentity(card);
        if (idn.length) [out appendFormat:@"\n   ID: %@", idn];

        NSString *tree = BTDumpViewTree(card, 220, 5200);
        [out appendString:tree];

        NSMutableArray<NSString *> *imgs = [NSMutableArray array];
        NSMutableArray<UIView *> *st = [NSMutableArray arrayWithObject:card];
        NSUInteger n = 0;
        while (st.count > 0 && n < 260 && imgs.count < 16) {
            UIView *v = st.lastObject;
            [st removeLastObject];
            n++;
            if ([v isKindOfClass:[UIImageView class]] && !v.hidden && v.alpha > 0.05) {
                UIImageView *iv = (UIImageView *)v;
                CGRect ir = [iv convertRect:iv.bounds toView:win];
                NSString *idn2 = BTProbeIdentity(iv);
                [imgs addObject:[NSString stringWithFormat:@"%@ %.0fx%.0f@(%.0f,%.0f)%@%@",
                    NSStringFromClass(iv.class) ?: @"?", ir.size.width, ir.size.height,
                    ir.origin.x, ir.origin.y,
                    idn2.length ? [NSString stringWithFormat:@" ID{%@}", idn2] : @"",
                    iv.image ? @"" : @" noImg"]];
            }
            for (UIView *s in v.subviews) [st addObject:s];
        }
        if (imgs.count) [out appendFormat:@"\n   IMGS: %@", [imgs componentsJoinedByString:@" || "]];
    }
    return out;
}

// v35 诊断：收集一个 window 内所有“近方形、28~360pt、可见、非噪声类名”的 UIImageView 摘要，
// 不要求它已被认定为封面候选——即使封面类名不含 Artwork、不在媒体容器内，也能在 ARTWORK-SCAN 里看到
// 真实类名/尺寸/window/祖先链，用于定位“点封面放大”时封面到底是什么视图、在哪个 window。
static NSString *BTCollectImageShapes(UIWindow *win) {
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:win];
    NSUInteger n = 0;
    while (stack.count > 0 && n < 600 && out.count < 12) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];
        n++;
        NSString *cn = NSStringFromClass(v.class) ?: @"";
        if ([v isKindOfClass:[UIImageView class]] && !BTIsArtworkNoiseClass(cn) &&
            !v.hidden && v.alpha > 0.05 && v.window) {
            CGFloat w = v.bounds.size.width, h = v.bounds.size.height;
            CGRect r = [v convertRect:v.bounds toView:win];
            if (r.size.width > 0.0 && r.size.height > 0.0) {
                w = MAX(w, r.size.width);
                h = MAX(h, r.size.height);
            }
            CGFloat ratio = w / MAX(h, 1.0);
            if (w >= 28.0 && h >= 28.0 && w <= 360.0 && h <= 360.0 &&
                ratio >= 0.5 && ratio <= 2.0) {
                NSMutableArray<NSString *> *anc = [NSMutableArray array];
                UIView *p = v.superview;
                int d = 0;
                while (p && d < 6) {
                    [anc addObject:NSStringFromClass(p.class) ?: @"?"];
                    p = p.superview;
                    d++;
                }
                [out addObject:[NSString stringWithFormat:@"%@ %.0fx%.0f@(%.0f,%.0f)[%@]<%@",
                    cn, w, h, CGRectGetMinX(r), CGRectGetMinY(r),
                    NSStringFromClass(win.class) ?: @"?",
                    [anc componentsJoinedByString:@"<"]]];
            }
        }
        for (UIView *s in v.subviews) [stack addObject:s];
    }
    return [out componentsJoinedByString:@" | "];
}

static void BTShrinkStopLink(void) {
    if (gShrinkLink) {
        [gShrinkLink invalidate];
        gShrinkLink = nil;
    }
    gShrinkAnimating = NO;
}

// 碰撞式连续映射（核心）：
//  以“基础拉长态的时间自然底部”为碰撞基准。卡片顶部 cardTop 还在自然底部下方时不干预（保持 baseAxis）；
//  一旦卡片顶部越过自然底部向上，就让时间底部跟随卡片顶部（保留 kBTContactGap 间隙），
//  卡片上滑多少时间就连续收多少，下滑则连续回弹；时间顶部始终固定在 gBTBaseTopY，只改 HGHT。
//  返回目标 HGHT 轴；outOverlap/outNaturalBottom/outLabelTop 可选输出用于诊断日志。
static CGFloat BTShrinkComputeTargetAxis(CGFloat cardTop, UIWindow *win,
                                          CGFloat *outOverlap, CGFloat *outNaturalBottom, CGFloat *outLabelTop) {
    if (!gHourLabel || !win) return gBTBaseAxis;

    // label 顶部在 window 坐标系。绝不能用 [gHourLabel convertRect:bounds]：alt 稳定避让态/动画中
    // gHourLabel.transform 非 identity，convertRect 会返回变换后外接矩形，minY 偏离标准顶部
    // （真机曾误得 238 vs 标准 118），导致 overlap 误算、旧链错误回缩。标准布局顶部恒为
    // gBTBaseTopY（相对全屏 gContainer），改用 gContainer 固定点转换，既兼容系统位移又不受自身 transform 影响。
    // 163：必须走 BTVisualPointInWindow（presentationLayer），与卡片 cardTop 同一视觉时基；旧 model
    // convertPoint: 在上滑手势锚点 model/presentation 不同步时会吐出 -668 垃圾值，造成碰撞误判与横跳。
    CGFloat labelTopWin = gBTBaseTopY;
    if (gContainer && win) {
        CGPoint topInWin = BTVisualPointInWindow(gContainer, CGPointMake(0.0, gBTBaseTopY), win);
        // 异常帧保护：正常上滑时间随锚点上移，顶部可能为负但不会远超一屏；超出 [−screenH, 2screenH]
        // 视为转换异常（锚点重建/转场），回退标准顶部，避免垃圾 overlap 把轴压到最短。
        if (topInWin.y > -win.bounds.size.height && topInWin.y < win.bounds.size.height * 2.0) {
            labelTopWin = topInWin.y;
        }
    }
    // 与 BTApplyTimeLayout 完全一致的固定字形顶内边距
    CGFloat topPad = gBTSize * 0.04;

    // 基础态 / 最短态的字形 ink 高度（applyStyles 时按当前字号/轴实测并缓存，避免每帧建字体）
    CGFloat baseInkH = gBTBaseGlyphH > 0.0 ? gBTBaseGlyphH : BTMeasureAxisGlyphH(gBTBaseAxis);
    CGFloat minInkH  = gBTMinGlyphH  > 0.0 ? gBTMinGlyphH  : BTMeasureAxisGlyphH(gShrinkHeight);
    if (baseInkH <= 0.0) baseInkH = gBTSize * 2.0;
    if (minInkH <= 0.0 || minInkH > baseInkH) minInkH = baseInkH * 0.5;

    // 顶部固定：字形视觉顶 = label 顶 + 固定内边距；自然底部 = 字形顶 + 基础 ink 高
    CGFloat inkTopWin = labelTopWin + topPad;
    CGFloat naturalBottom = inkTopWin + baseInkH;
    CGFloat overlap = naturalBottom - cardTop;   // >0：卡片顶部已进入时间自然底部之上
    if (outOverlap) *outOverlap = overlap;
    if (outNaturalBottom) *outNaturalBottom = naturalBottom;
    if (outLabelTop) *outLabelTop = labelTopWin;

    // 时间底部目标 = 卡片顶部上方留 gap（顶部固定，底部跟随卡片）。
    // 把“目标底部”换算成相对固定字形顶的目标字形高度，再在 [最短, 基础] 间反算 HGHT。
    CGFloat desiredBottom = cardTop - kBTContactGap;
    CGFloat desiredInkH = desiredBottom - inkTopWin;
    if (desiredInkH > baseInkH) desiredInkH = baseInkH;  // 未接触 / 卡片在下方：保持自然拉长
    if (desiredInkH < minInkH) desiredInkH = minInkH;    // 卡片顶到很上面：钳到最短

    // 字形高度 -> HGHT 轴：在 [最短轴, 基础轴] 之间按两端实测高度线性反算（该字体高度随轴近似线性）
    CGFloat axis = gBTBaseAxis;
    if (baseInkH - minInkH > 0.5) {
        CGFloat t = (desiredInkH - minInkH) / (baseInkH - minInkH);
        t = MAX(0.0, MIN(1.0, t));
        axis = gShrinkHeight + (gBTBaseAxis - gShrinkHeight) * t;
    }
    if (axis < 100.0) axis = 100.0;
    if (axis > 500.0) axis = 500.0;
    return axis;
}

// ===================== 大封面 → 切换到时间1样式的缩小动画（v1.2.0-148） =====================
// 前置声明：BTShrinkStartAnim 定义在本函数之后（与 BTShrinkTick 同款前置声明模式）
static void BTShrinkStartAnim(void);

static CGFloat BTAltEaseOut(CGFloat t) {
    // easeOutCubic（避免依赖 pow）：前快后慢，让“轴回缩+等比缩小+平移”前段快速到位、末段平滑落位
    CGFloat u = 1.0 - t;
    return 1.0 - u * u * u;
}
static CGFloat BTAltTextWidth(UIFont *font, NSString *text) {
    // 用与 BTTimeLabel 绘制完全一致的 CTLine 排版宽度，保证缩放比与实际字形宽度自洽
    if (!font || text.length == 0) return 0.0;
    NSAttributedString *as = [[NSAttributedString alloc] initWithString:text
                                                            attributes:@{NSFontAttributeName: font}];
    CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)as);
    if (!line) return 0.0;
    CGFloat w = (CGFloat)CTLineGetTypographicBounds(line, NULL, NULL, NULL);
    CFRelease(line);
    return w;
}

// 计算普通 UILabel（时间1标尺：单行、居中、固定 font/frame）文字 ink 中心相对其 frame center
// 的垂直偏移 δ（UIKit 坐标，y 向下为正）。UILabel 按 font.lineHeight 行盒垂直居中：
// baseline≈(H-lh)/2+ascender；glyph ink 中心相对 baseline=-(maxY+minY)/2（CT 坐标 y 向上）。
// 默认系统字体 δ≈0，自定义字体可能达数 pt；用 CTFont 实测 glyph bbox 精确补偿，保证终点与时间1重合。
static CGFloat BTAltInkCenterDeltaY(UILabel *lab) {
    if (!lab || !lab.font || lab.text.length == 0) return 0.0;
    UIFont *font = lab.font;
    CTFontRef ct = (__bridge CTFontRef)font;
    NSUInteger len = lab.text.length;
    if (len == 0 || len > 32) return 0.0;
    unichar chars[32];
    CGGlyph glyphs[32];
    [lab.text getCharacters:chars range:NSMakeRange(0, len)];
    if (!CTFontGetGlyphsForCharacters(ct, chars, glyphs, len)) return 0.0;
    CGRect rects[32];
    CTFontGetBoundingRectsForGlyphs(ct, kCTFontOrientationHorizontal, glyphs, rects, len);
    CGFloat minY = CGFLOAT_MAX, maxY = -CGFLOAT_MAX;
    for (NSUInteger i = 0; i < len; i++) {
        if (rects[i].size.height <= 0.0) continue;
        minY = MIN(minY, CGRectGetMinY(rects[i]));
        maxY = MAX(maxY, CGRectGetMaxY(rects[i]));
    }
    if (minY == CGFLOAT_MAX) return 0.0;
    CGFloat lh = font.lineHeight;
    CGFloat asc = font.ascender;
    return (-lh / 2.0 + asc) - (maxY + minY) / 2.0;
}

// 153：按配置变量复刻 placeRightAligned/placeCentered 算出的原始 center（不读 label 当前位置，
// 这样 compact 态下 MeasureGeometry 也能算出退出终点与原始间距，不受已滑动 center 影响）。
static CGPoint BTAltDateOrigCenter(CGFloat textW) {
    // placeRightAligned(gDateLabel, gDateX, gDateY, gDateS+10)：右缘=gDateX，top=gDateY
    return CGPointMake(gDateX - textW / 2.0, gDateY + (gDateS + 10.0) / 2.0);
}
static CGPoint BTAltWeekOrigCenter(CGFloat textW) {
    // placeCentered(gWeekLabel, gWeekX, gWeekY, gWeekS+10)：center=(gWeekX, gWeekY+(gWeekS+10)/2)
    return CGPointMake(gWeekX, gWeekY + (gWeekS + 10.0) / 2.0);
}

// 按 ease 进度 e 平滑移动日期/星期；真实 label 滑动，不做 alpha 交叉。
// 终点随当前动画方向选择：ENTER(target=1)滑向 compact 横排位 gAltDateTo；
// EXIT(target=0)滑回用户原始位 gAltDateOrig。绝不能固定用 gAltDateTo——EXIT 时 MeasureGeometry
// 会把它重算成 compact 位，那样日期退出全程不动、末帧才被 layoutDateWeekViews 硬拉回（跳变）。
// 起点 gAltDateFrom 由 StartAnim 从“当前真实 center”capture，故动画中途反向也从当前位置平滑继续。
// 171：农历不参与本动画，始终由 layoutDateWeekViews 固定在用户设置位置（refreshTexts/EXIT-DONE 都会重建）。
static void BTAltApplyDateWeek(CGFloat e) {
    if (!gAltUseRealDate) return;   // 日期总开关关闭：compact 仅居中时间，无日期可滑动
    BOOL toCompact = (gAltTarget == 1);
    CGPoint dTo = toCompact ? gAltDateTo : gAltDateOrig;
    CGPoint wTo = toCompact ? gAltWeekTo : gAltWeekOrig;
    if (gDateLabel) {
        gDateLabel.center = CGPointMake(
            gAltDateFrom.x + (dTo.x - gAltDateFrom.x) * e,
            gAltDateFrom.y + (dTo.y - gAltDateFrom.y) * e);
        gDateLabel.alpha = 1.0;
    }
    if (gWeekLabel) {
        gWeekLabel.center = CGPointMake(
            gAltWeekFrom.x + (wTo.x - gAltWeekFrom.x) * e,
            gAltWeekFrom.y + (wTo.y - gAltWeekFrom.y) * e);
        gWeekLabel.alpha = 1.0;
    }
}

// refreshTexts 调 layoutDateWeekViews 后，compact 态会把日期/星期重置回用户原位，
// 这里按当前动画进度/稳定终点立即重放，避免每分钟刷新时闪回。
static void BTAltReapplyDateWeek(void) {
    if (!gAltUseRealDate) return;
    if (gAltAnimating) {
        BTAltApplyDateWeek(gAltCurE);
    } else if (gAltTarget == 1) {
        if (gDateLabel) gDateLabel.center = gAltDateTo;
        if (gWeekLabel) gWeekLabel.center = gAltWeekTo;
        // 171：农历不重放，保持 layoutDateWeekViews 设定的用户原位（不随日期/星期滑动）。
    }
}

// compact 横排激活时，若日期/星期总开关关闭（系统原生日期仍可见），临时隐藏系统锁屏日期容器
// CSProminentSubtitleDateView（真机日志确认的原生日期专用容器），避免与居中的 compact 时间重叠；
// 用独立关联 key 标记，退出时只恢复自己隐藏的容器，绝不碰插件自定义 label 与既有 kLTDateHiddenKey。
static void BTCompactSetNativeDateHidden(BOOL hidden) {
    for (UIWindow *win in collectWindows()) {
        if (![NSStringFromClass([win class]) containsString:@"CoverSheet"]) continue;
        NSMutableArray *stack = [NSMutableArray arrayWithObject:win];
        while (stack.count) {
            UIView *v = stack.lastObject; [stack removeLastObject];
            if (v == gContainer || v == gHourLabel || v == gMinuteLabel || v == gColonLabel ||
                v == gDateLabel || v == gWeekLabel || v == gLunarLabel || v == gCustomLabel ||
                v == gAltTimeLabel) continue;
            NSString *cls = NSStringFromClass([v class]);
            if ([cls rangeOfString:@"CSProminentSubtitleDateView"].location != NSNotFound) {
                if (hidden) {
                    if (!v.isHidden) {
                        objc_setAssociatedObject(v, kLTCompactDateHiddenKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                        v.hidden = YES;
                    }
                } else if (objc_getAssociatedObject(v, kLTCompactDateHiddenKey) != nil) {
                    v.hidden = NO;
                    objc_setAssociatedObject(v, kLTCompactDateHiddenKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }
            }
            for (UIView *sub in v.subviews) [stack addObject:sub];
        }
    }
}

// 懒创建 compact 横排所需的隐藏时间标尺 gAltTimeLabel：
// 用内置 iOS27 系统 semibold 字体测时间部分的目标字宽/缩放，本身始终 hidden，不显示。
static void BTAltConfigure(void) {
    if (!gContainer) return;
    if (!gAltTimeLabel) {
        gAltTimeLabel = makeLabel();
        gAltTimeLabel.hidden = YES;
        [gContainer addSubview:gAltTimeLabel];
    }
    gAltTimeLabel.font = [UIFont systemFontOfSize:kBTCompactTimeSize weight:UIFontWeightSemibold];
    gAltTimeLabel.textAlignment = NSTextAlignmentCenter;
    gAltTimeLabel.backgroundColor = [UIColor clearColor];
    gAltTimeLabel.text = gHourLabel.text ?: @"";
    gAltTimeLabel.hidden = YES;
}

// 完全复位（切到时间1/关闭、锁屏消失、applyStyles 配置刷新时调用）
static void BTAltReset(void) {
    gAltTarget = 0;
    gAltAnimating = NO;
    gAltAnimStart = 0;
    gAltCurE = 0.0;
    gAltUseRealDate = NO;
    gAltCurAxis = 0.0;
    gAltCurS = 1.0;
    gAltWeightCur = 0.0;          // 162：复位字重覆盖，回归 gBTWeight
    gAltCompactWeight = 0.0;
    gTapCoverIntent = NO;         // 162：清掉未完成的封面预判
    gTapCoverDir = 0;
    gTapCoverAt = 0.0;
    gTapBaseH = 0.0;
    if (gAltTimeLabel) {
        gAltTimeLabel.hidden = YES;
        gAltTimeLabel.alpha = 0.0;
        gAltTimeLabel.transform = CGAffineTransformIdentity;
    }
    if (gHourLabel) {
        // 重建标准布局：同时复位 transform 与被 center 平移方案移动过的 center/frame（152）
        BTApplyTimeLayout(gBTBaseAxis, gBTBaseTopY);
        gHourLabel.alpha = 1.0;
        gHourLabel.hidden = NO;
    }
    // 复位被 compact 滑动/淡化的自定义日期/星期/农历：alpha 恢复 + 按用户配置重建原始 frame/center
    // （153 真实日期路径会把 center 滑到横排位，必须在这里归位，否则切时间1/关闭后日期停在中间）
    if (gDateLabel) gDateLabel.alpha = 1.0;
    if (gWeekLabel) gWeekLabel.alpha = 1.0;
    if (gLunarLabel) gLunarLabel.alpha = 1.0;
    layoutDateWeekViews(0);
    // 恢复 compact 临时隐藏的系统原生日期容器（若有）
    BTCompactSetNativeDateHidden(NO);
}

// 计算静态目标几何（不改变 gHourLabel 渲染）：
//  正常路径(日期开关开)：横排=[时间][gap][日期][gapDW][星期]，整体水平居中；垂直基准=用户日期 ink 中心；
//    时间缩放比 sEnd=日期 pointSize / 时间2绘制字号 gBTSize（字号对齐，不再比日期大）；日期/星期滑到目标 center。
//  日期关闭路径：不显示任何日期，时间单独水平居中于 kBTCompactCenterY。
//  G1=时间 ink 中心终点；GBase=完整 baseAxis 拉长态字形中心（退出终点）。
static void BTAltMeasureGeometry(void) {
    if (!gHourLabel || !gAltTimeLabel) return;
    gAltTimeLabel.text = gHourLabel.text ?: @"";

    CGFloat containerW = gContainer.bounds.size.width > 0.0 ? gContainer.bounds.size.width
                                                             : [UIScreen mainScreen].bounds.size.width;
    CGFloat centerX = containerW / 2.0;

    // axis=100 时时间2字形宽度（HGHT 轴不影响宽度，实测稳定）
    CGFloat w100 = BTAltTextWidth(gHourLabel.font, gHourLabel.text);
    gAltW100 = w100;

    // 是否能用设置项真实日期/星期（日期总开关开启且 label 有文本）
    BOOL useReal = (gDateWeekEnabled && gDateLabel && gWeekLabel &&
                    gDateLabel.text.length > 0 && gWeekLabel.text.length > 0);
    gAltUseRealDate = useReal;

    CGFloat cy = kBTCompactCenterY;
    CGFloat timeCX = centerX;

    if (useReal) {
        // ===== 正常路径：设置项日期/星期（用户可移动位置、可调字号）=====
        UIFont *df = gDateLabel.font ?: gDateFont;
        UIFont *wf = gWeekLabel.font ?: gWeekFont;
        CGFloat dateSize = (df && df.pointSize > 0.0) ? df.pointSize : gDateS;
        CGFloat weekSize = (wf && wf.pointSize > 0.0) ? wf.pointSize : gWeekS;
        gAltDateSize = dateSize;

        // 162：compact 小时间字重匹配设置项日期。读日期字体的 UIFontWeightTrait（-1~1，SF 标准：
        // Regular=0 / Medium=0.23 / Semibold=0.3 / Bold=0.4），线性映射到 axs66 wght 轴（400=Regular，
        // 500=Medium，600=Semibold，700=Bold）。compact 时间经 transform 等比缩到与日期同视觉字号，
        // 缩放不改变字重相对比例，故同档位 wght 视觉粗细一致。自定义字体 trait 异常时回退 600(Semibold)。
        CGFloat sfW = 0.0;
        if (df) {
            UIFontDescriptor *dd = df.fontDescriptor;
            NSDictionary *traits = [dd objectForKey:UIFontDescriptorTraitsAttribute];
            NSNumber *wt = traits[UIFontWeightTrait];
            if (wt) sfW = wt.doubleValue;
        }
        CGFloat axsW = 400.0 + sfW * 750.0;
        if (axsW < 400.0) axsW = 400.0;
        if (axsW > 760.0) axsW = 760.0;
        if (sfW == 0.0 && !df) axsW = 600.0;   // 读不到字体时的保守默认（Semibold，贴近 iOS27 小时间）
        gAltCompactWeight = axsW;

        // 文本宽度：日期右对齐 label 的 frame 宽即文本宽（sizeToFit 后准确，center 平移不改 width）；
        // 星期 placeCentered 的 frame 宽=整行，必须用字体测量文本宽。
        CGFloat wD = gDateLabel.frame.size.width;
        if (wD <= 1.0) wD = BTAltTextWidth(df, gDateLabel.text);
        CGFloat wW = BTAltTextWidth(wf, gWeekLabel.text);
        if (wW <= 1.0) wW = weekSize * 2.2;

        // ink 中心相对 frame center 的垂直补偿（自定义字体可能数 pt）
        gAltDateDeltaY = BTAltInkCenterDeltaY(gDateLabel);
        gAltWeekDeltaY = BTAltInkCenterDeltaY(gWeekLabel);

        // 用户原始 center（按配置复刻，compact 态下也稳定，不受已滑动 center 影响）
        gAltDateOrig = BTAltDateOrigCenter(wD);
        gAltWeekOrig = BTAltWeekOrigCenter(wW);

        // 垂直基准：日期 ink 中心（跟随用户设置的日期 Y，而非固定 72）
        cy = gAltDateOrig.y + gAltDateDeltaY;

        // 时间缩放：gHourLabel 以 gBTSize 绘制，缩放 s 后等效 pointSize=gBTSize*s，令其=日期 pointSize
        CGFloat btSize = gBTSize > 0.0 ? gBTSize : 100.0;
        gAltSEnd = MAX(0.05, MIN(1.0, dateSize / btSize));
        CGFloat wT = w100 * gAltSEnd;
        if (wT <= 1.0) wT = dateSize * 2.6;

        // 时间-日期 gap：iOS27 风格“不挨着”，按日期字号比例并 clamp（170 加大到 0.90）。
        CGFloat gapTD = MAX(kBTCompactGapTDMin, dateSize * kBTCompactGapTDRatio);
        // 170：日期-星期 gap 固定 2pt（真机调参），不沿用用户原始远距离；
        // 原始边缘间距仅用于诊断：星期左缘(gWeekX-wW/2) - 日期右缘(gDateX)。
        CGFloat origGapDW = (gWeekX - wW / 2.0) - gDateX;
        CGFloat gapDW = kBTCompactGapDW;
        writeLog([NSString stringWithFormat:
            @"[ALT-LAYOUT] compact gapTD=%.1f(时间-日期) gapDW 原始=%.1f → 紧凑=%.1f(日期-星期) (dateSize=%.1f weekSize=%.1f wD=%.1f wW=%.1f gDateX=%.1f gWeekX=%.1f)",
            gapTD, origGapDW, gapDW, dateSize, weekSize, wD, wW, gDateX, gWeekX]);

        // 整排水平居中：[时间][gapTD][日期][gapDW][星期]
        CGFloat totalW = wT + gapTD + wD + gapDW + wW;
        CGFloat left = centerX - totalW / 2.0;
        timeCX = left + wT / 2.0;
        CGFloat dateCX = left + wT + gapTD + wD / 2.0;
        CGFloat weekCX = left + wT + gapTD + wD + gapDW + wW / 2.0;

        // 时间 ink 中心终点；日期/星期 center 终点（令其 ink 中心落在同一 cy）
        gAltG1 = CGPointMake(timeCX, cy);
        gAltDateTo = CGPointMake(dateCX, cy - gAltDateDeltaY);
        gAltWeekTo = CGPointMake(weekCX, cy - gAltWeekDeltaY);
        // 171：农历不参与 compact 横排，不计算 gAltLunarTo，保持 layoutDateWeekViews 的用户原位。
    } else {
        // ===== 日期总开关关闭：不显示任何内置日期，compact 只保留居中时间 =====
        // 时间水平居中（timeCX 已初始化为 centerX），垂直用固定 kBTCompactCenterY；
        // 缩放比用隐藏标尺（17pt semibold）测宽 / axis=100 时间2字形宽，使缩小后视觉字号≈17pt。
        gAltCompactWeight = 600.0;   // 无日期可匹配，保守用 Semibold（贴近 iOS27 小时间）
        CGFloat wT0 = BTAltTextWidth(gAltTimeLabel.font, gAltTimeLabel.text);
        if (wT0 <= 1.0) wT0 = kBTCompactTimeSize * 2.6;
        if (w100 > 1.0) gAltSEnd = MAX(0.05, MIN(1.0, wT0 / w100));
        else gAltSEnd = 0.2;
        gAltG1 = CGPointMake(centerX, cy);
    }

    // 完整 baseAxis 拉长态字形中心 GBase（退出动画恢复终点）。
    // 标准布局顶部恒定 gBTBaseTopY，绝不能读带 transform 的 frame.minY（150 教训：会偏约 118pt）。
    CGFloat pad = gBTSize * 0.04;
    CGFloat labelTop = gBTBaseTopY;
    CGFloat baseH = gBTBaseGlyphH > 0.0 ? gBTBaseGlyphH : BTMeasureAxisGlyphH(gBTBaseAxis);
    if (baseH <= 0.0) baseH = gBTSize * 3.0;
    // x 用固定水平中心 centerX：形变态 gHourLabel.center 已被平移到时间位置，不能再读（152）
    gAltGBase = CGPointMake(centerX, labelTop + pad + baseH / 2.0);
}

// 计算指定轴下 gHourLabel 标准布局（transform=identity）的字形中心
static CGPoint BTAltStandardG(CGFloat axis) {
    CGFloat pad = gBTSize * 0.04;
    // 固定标准顶部与水平中心，不读可能带 transform/被平移的 gHourLabel.frame/center（152）
    CGFloat labelTop = gBTBaseTopY;
    CGFloat containerW = gBTContainerW > 0.0 ? gBTContainerW
                                            : (gContainer ? gContainer.bounds.size.width : [UIScreen mainScreen].bounds.size.width);
    CGFloat cx = gBTCenterX * containerW;
    CGFloat h = gBTLastGlyphH > 0.0 ? gBTLastGlyphH : BTMeasureAxisGlyphH(axis);
    if (h <= 0.0) h = gBTSize * 3.0;
    return CGPointMake(cx, labelTop + pad + h / 2.0);
}

// 启动一次朝向 toTarget(0=恢复时间2 / 1=缩到 compact 横排) 的可中断动画。
// 关键：每次方向切换都 capture 当前“真实视觉呈现态”作为 from——
//  · 动画中途反向：用上一帧插值结果 gAltCur*（视觉中心/缩放/轴），首帧 e≈0 精确复现当前画面；
//  · 从稳定态启动：gHourLabel 是标准布局(transform=identity)，按当前真实渲染轴实时计算。
// 因此任意时刻点按封面、动画中途来回切换都不会跳变。
static void BTAltStartAnim(NSTimeInterval now, NSInteger toTarget) {
    if (!gHourLabel || !gAltTimeLabel) return;
    BTAltMeasureGeometry();

    // capture 时间当前真实视觉态。不能只看 gAltAnimating：进入动画完成后的“稳定避让态”
    // animating=NO 但 transform 仍是终点形变（非 identity），此时收起封面也必须从该视觉态
    // 无缝起步。故以 layer.transform 是否 identity 为准：非 identity 说明当前正处于 alt 形变
    // （动画中或稳定避让），用上一帧/终点缓存；identity 说明是标准时间2布局，实时计算。
    CGFloat fromAxis, fromS;
    CGPoint fromG;
    BOOL transformed = !CGAffineTransformIsIdentity(gHourLabel.transform);
    if (transformed) {
        fromAxis = gAltCurAxis > 0.0 ? gAltCurAxis : gBTLastAppliedAxis;
        fromS = gAltCurS;
        fromG = gAltCurVisualG;
    } else {
        fromAxis = gBTLastAppliedAxis > 0.0 ? gBTLastAppliedAxis : gBTBaseAxis;
        fromS = 1.0;
        fromG = BTAltStandardG(fromAxis);
    }
    gAltFromAxis = fromAxis;
    gAltFromS = fromS;
    gAltFromG = fromG;
    // 162：capture 当前字重（动画中途反向时从当前插值字重平滑继续）；稳定态 gAltWeightCur=0 即 gBTWeight
    gAltFromWeight = (gAltWeightCur > 0.0) ? gAltWeightCur : gBTWeight;

    // 153：capture 日期/星期当前视觉 center（动画中途反向时从当前位置平滑继续，不跳变）。
    // 日期开关关闭时无日期 label 滑动，无需 capture。
    if (gAltUseRealDate) {
        gAltDateFrom = gDateLabel ? gDateLabel.center : gAltDateTo;
        gAltWeekFrom = gWeekLabel ? gWeekLabel.center : gAltWeekTo;
        // 171：农历不参与动画，无需 capture 起点。
    }

    if (toTarget == 1) {
        gAltToAxis = gShrinkHeight;
        gAltToG = gAltG1;
        gAltToS = gAltSEnd;
        // 日期总开关关闭时系统原生日期仍可见，compact 横排会与之重叠：进入时临时隐藏其容器
        if (!gDateWeekEnabled) BTCompactSetNativeDateHidden(YES);
        if (gAltUseRealDate) {
            writeLog([NSString stringWithFormat:
                @"[ALT-SWITCH] ENTER 时间2缩到compact横排(设置项日期) fromAxis=%.0f fromG=%@ toTimeG=%@ dateTo=%@ weekTo=%@ dateSize=%.1f sEnd=%.3f w100=%.1f cy=%.1f dt=%.0fms src=%@",
                fromAxis, NSStringFromCGPoint(fromG), NSStringFromCGPoint(gAltG1),
                NSStringFromCGPoint(gAltDateTo), NSStringFromCGPoint(gAltWeekTo),
                gAltDateSize, gAltSEnd, gAltW100, gAltG1.y,
                BTMSinceInteraction(), gTickFromPoll ? @"poll" : @"link"]);
        } else {
            writeLog([NSString stringWithFormat:
                @"[ALT-SWITCH] ENTER 时间2缩到compact横排(无日期·居中) fromAxis=%.0f fromG=%@ toTimeG=%@ sEnd=%.3f w100=%.1f dt=%.0fms src=%@",
                fromAxis, NSStringFromCGPoint(fromG), NSStringFromCGPoint(gAltG1),
                gAltSEnd, gAltW100,
                BTMSinceInteraction(), gTickFromPoll ? @"poll" : @"link"]);
        }
    } else {
        gAltToAxis = gBTBaseAxis;
        gAltToG = gAltGBase;
        gAltToS = 1.0;
        if (gAltUseRealDate) {
            writeLog([NSString stringWithFormat:
                @"[ALT-SWITCH] EXIT compact横排→时间2(设置项日期) fromAxis=%.0f fromG=%@ toG=%@ dateFrom=%@ weekFrom=%@ dt=%.0fms src=%@",
                fromAxis, NSStringFromCGPoint(fromG), NSStringFromCGPoint(gAltGBase),
                NSStringFromCGPoint(gAltDateFrom), NSStringFromCGPoint(gAltWeekFrom),
                BTMSinceInteraction(), gTickFromPoll ? @"poll" : @"link"]);
        } else {
            writeLog([NSString stringWithFormat:
                @"[ALT-SWITCH] EXIT compact横排→时间2(无日期·居中) fromAxis=%.0f fromG=%@ toG=%@ dt=%.0fms src=%@",
                fromAxis, NSStringFromCGPoint(fromG), NSStringFromCGPoint(gAltGBase),
                BTMSinceInteraction(), gTickFromPoll ? @"poll" : @"link"]);
        }
    }

    gAltTarget = toTarget;
    gAltAnimStart = now;
    gAltAnimating = YES;
    BTShrinkStartAnim();
}

// 按本次动画进度 t(0=from,1=to) 驱动 gHourLabel 单 label 连续形变：
// ① HGHT 轴回缩/恢复（真实字体形变）② 等比缩放 ③ 平移到目标位置，终点字形与时间1重合。
static void BTAltApply(CGFloat t) {
    if (!gHourLabel || !gAltTimeLabel) return;
    CGFloat e = BTAltEaseOut(t);
    gAltCurE = e;

    // ① 轴插值并重建该轴标准布局（内部先把 layer.affineTransform 复位 identity，再设标准 frame）
    CGFloat axis = gAltFromAxis + (gAltToAxis - gAltFromAxis) * e;
    if (axis < 100.0) axis = 100.0;
    if (axis > 500.0) axis = 500.0;
    // 162：字重随动画进度插值——ENTER 时从 gBTWeight 加粗到 gAltCompactWeight（匹配日期），
    // EXIT 时从 compact 粗体回到 gBTWeight。BTApplyTimeLayout 内部读取 gAltWeightCur 重建字体。
    CGFloat toWeight = (gAltTarget == 1) ? (gAltCompactWeight > 0.0 ? gAltCompactWeight : 600.0) : gBTWeight;
    gAltWeightCur = gAltFromWeight + (toWeight - gAltFromWeight) * e;
    BTApplyTimeLayout(axis, gBTBaseTopY);
    gAltCurAxis = axis;

    // ② 当前 axis 下字形 ink 高度：优先用 BTApplyTimeLayout 当帧实测缓存（精确），
    //    异常时退回两端缓存线性插值。
    CGFloat baseH = gBTBaseGlyphH > 0.0 ? gBTBaseGlyphH : gBTSize * 3.0;
    CGFloat minH  = gBTMinGlyphH > 0.0 ? gBTMinGlyphH : baseH * 0.22;
    CGFloat hA = gBTLastGlyphH > 0.0 ? gBTLastGlyphH : 0.0;
    if (hA <= 0.0) {
        CGFloat span = gBTBaseAxis - gShrinkHeight;
        hA = (span > 1.0) ? (minH + (baseH - minH) * ((axis - gShrinkHeight) / span)) : baseH;
    }
    hA = MAX(minH * 0.5, MIN(baseH * 1.2, hA));

    // ③ 标准 label 中心 C2（BTApplyTimeLayout 后、transform=identity）；center 全程保持不动
    CGPoint C2 = gHourLabel.center;
    CGFloat pad = gBTSize * 0.04;
    CGFloat labelTop = CGRectGetMinY(gHourLabel.frame);
    CGPoint Gcur = CGPointMake(C2.x, labelTop + pad + hA / 2.0);

    // ④ 缩放因子 + 目标字形中心轨迹（fromG -> toG）
    CGFloat s = gAltFromS + (gAltToS - gAltFromS) * e;
    CGPoint Gtarget = CGPointMake(gAltFromG.x + (gAltToG.x - gAltFromG.x) * e,
                                  gAltFromG.y + (gAltToG.y - gAltFromG.y) * e);

    // ⑤ 定位（152 修复）：平移交给 view.center（layer.position，语义确定），transform 只做纯等比缩放，
    //    彻底避开 CGAffineTransformConcat(平移,缩放) 在真机上“平移被缩放因子二次缩放”的顺序坑
    //    （151 真机截图反推：实际平移≈期望平移×s，时间停在封面中央 y≈252 而非顶部 y=72）。
    //    默认 anchorPoint=(0.5,0.5)，缩放围绕 center；缩放后字形中心 = Cnew + s*(Gcur-C2)，
    //    令其等于 Gtarget => Cnew = Gtarget - s*(Gcur-C2)。
    CGFloat cxNew = Gtarget.x - s * (Gcur.x - C2.x);
    CGFloat cyNew = Gtarget.y - s * (Gcur.y - C2.y);
    gHourLabel.transform = CGAffineTransformMakeScale(s, s);
    gHourLabel.center = CGPointMake(cxNew, cyNew);
    gHourLabel.alpha = 1.0;
    gHourLabel.hidden = NO;
    // 记录当前视觉呈现态，供中途反向 capture
    gAltCurS = s;
    gAltCurVisualG = Gtarget;
    // 隐藏标尺始终不显示
    gAltTimeLabel.hidden = YES;

    // 日期/星期：仅在日期总开关开启时滑动真实 label 让位（不淡入淡出，更丝滑）；
    // 日期关闭时 compact 只有居中时间，无任何日期 label 需要驱动（自定义日期本就 hidden）。
    if (gAltUseRealDate) {
        BTAltApplyDateWeek(e);
    }
}

// 每帧推进；wantAlt=当前是否处于音乐大封面态（bigArt || musicExpanded）
static void BTAltStep(NSTimeInterval now, BOOL wantAlt) {
    // 防御：overlay 尚未创建时先尝试懒创建；若仍失败（gContainer 异常），不进入 alt 状态机，
    // 复位任何残留并返回，由调用方走旧的 HGHT 轴回缩链兜底，绝不能因 overlay 缺失而永久跳过回缩。
    if (wantAlt && !gAltTimeLabel) BTAltConfigure();
    if (wantAlt && !gAltTimeLabel) {
        if (gAltTarget != 0 || gAltAnimating) BTAltReset();
        return;
    }

    NSInteger newTarget = wantAlt ? 1 : 0;
    if (newTarget != gAltTarget) {
        // 方向切换（含动画中途反向）：capture 当前视觉态并启动新动画
        BTAltStartAnim(now, newTarget);
    }

    // 仅在运动中推进并应用；稳定态(target 已到达、!animating)不重复重建字体/重绘，省电防发热。
    if (gAltAnimating) {
        CGFloat t = (now - gAltAnimStart) / kAltDur;
        if (t < 0.0) t = 0.0;
        if (t > 1.0) t = 1.0;
        BTAltApply(t);
        if (t >= 1.0) {
            gAltAnimating = NO;
            if (gAltTarget == 1) {
                // 162：ENTER 终态保持 compact 目标字重（稳定态不重建字体，这里显式落到终值防末帧插值误差）
                gAltWeightCur = (gAltCompactWeight > 0.0) ? gAltCompactWeight : 600.0;
                if (gAltUseRealDate) {
                    // 双保险：日期/星期精确落到横排目标位（末帧 BTAltApply 已设，这里防 refreshTexts 等重置）
                    if (gDateLabel) gDateLabel.center = gAltDateTo;
                    if (gWeekLabel) gWeekLabel.center = gAltWeekTo;
                    // 171：农历不落点、不滑动，保持用户设置位置。
                    CGAffineTransform etf = gHourLabel.transform;
                    writeLog([NSString stringWithFormat:
                        @"[ALT-SWITCH] ENTER-DONE 已缩到compact横排(设置项日期) timeG=%@ dateTo=%@ weekTo=%@ "
                         "dateSize=%.1f sEnd=%.3f hourCenter=%@ tf=(a=%.3f,d=%.3f) wght=%.0f",
                        NSStringFromCGPoint(gAltG1), NSStringFromCGPoint(gAltDateTo),
                        NSStringFromCGPoint(gAltWeekTo), gAltDateSize, gAltSEnd,
                        NSStringFromCGPoint(gHourLabel.center), etf.a, etf.d, gAltWeightCur]);
                } else {
                    // 日期关闭：compact 仅居中时间，无内置日期
                    CGAffineTransform etf = gHourLabel.transform;
                    writeLog([NSString stringWithFormat:
                        @"[ALT-SWITCH] ENTER-DONE 已缩到compact横排(无日期·居中) timeG=%@ sEnd=%.3f "
                         "hourCenter=%@ tf=(a=%.3f,d=%.3f) wght=%.0f",
                        NSStringFromCGPoint(gAltG1), gAltSEnd,
                        NSStringFromCGPoint(gHourLabel.center), etf.a, etf.d, gAltWeightCur]);
                }
            } else {
                // 退出终点严格落到标准 baseAxis 布局：重建干净 frame 并把 transform 归零，
                // 杜绝末帧残留 translation（GBase 已修正为标准中心，此处双保险），旧链接管零跳变。
                gAltWeightCur = 0.0;   // 162：退出 compact，字重回归用户设置 gBTWeight
                BTApplyTimeLayout(gBTBaseAxis, gBTBaseTopY);
                gHourLabel.transform = CGAffineTransformIdentity;
                gHourLabel.alpha = 1.0;
                gAltCurAxis = gBTBaseAxis;
                gAltCurS = 1.0;
                gAltCurVisualG = gAltGBase;
                if (gAltUseRealDate) {
                    // 日期/星期滑回用户设置的原始布局：用 layoutDateWeekViews 精确重建 frame/center（双保险）
                    layoutDateWeekViews(gContainer.bounds.size.width);
                }
                // 恢复自定义日期/星期/农历不透明（日期开关关闭时它们本就 hidden，alpha 复位仅防跨开关残留）
                if (gDateLabel) gDateLabel.alpha = 1.0;
                if (gWeekLabel) gWeekLabel.alpha = 1.0;
                if (gLunarLabel) gLunarLabel.alpha = 1.0;
                // 恢复 compact 临时隐藏的系统原生日期容器
                BTCompactSetNativeDateHidden(NO);
                writeLog([NSString stringWithFormat:
                    @"[ALT-SWITCH] EXIT-DONE 已恢复时间2 GBase=%@ realDate=%d",
                    NSStringFromCGPoint(gAltGBase), gAltUseRealDate]);
                // 同步旧回缩链轴状态，避免接管瞬间回跳。
                gShrinkAxis = gBTBaseAxis;
                gShrinkLastAppliedAxis = gBTBaseAxis;
            }
        }
    }
}

// ===================== 175：时间1 compact 横排引擎（独立于时间2 BTAlt，互不影响） =====================
// 时间1 是普通 UILabel（非 axs66 拉长字体），没有 HGHT 轴形变：ENTER 时把完整 HH:mm 平移+等比缩放到顶部
// 横排位，日期/星期滑到同一行；EXIT 恢复用户设置的时间1 布局（拆分双 label）。状态机/可中断 capture/防抖
// 与时间2 同思路，但变量与时间 label 渲染完全独立，绝不改动已验收的 BTAlt 链。

static void LTAltReset(void) {
    gLTAltTarget = NO;
    gLTAltAnimating = NO;
    gLTAltAnimStart = 0.0;
    gLTAltCurE = 0.0;
    gLTTimeCurS = 1.0;
    gLTTimeCurVisualG = CGPointZero;
    gLTUseRealDate = NO;
    gLTCandidate = NO;
    gLTCandidateFrames = 0;
    gLTIdleSince = 0.0;
    if (gHourLabel) {
        gHourLabel.transform = CGAffineTransformIdentity;
        gHourLabel.alpha = 1.0;
        if (gLTTimeStdCenter.x > 0.0 || gLTTimeStdCenter.y > 0.0) {
            gHourLabel.center = gLTTimeStdCenter;
        }
        gHourLabel.hidden = NO;
    }
    if (gMinuteLabel) {
        gMinuteLabel.transform = CGAffineTransformIdentity;
        gMinuteLabel.alpha = 1.0;
        if (gLTMinStdCenter.x > 0.0 || gLTMinStdCenter.y > 0.0) {
            gMinuteLabel.center = gLTMinStdCenter;
        }
        gMinuteLabel.hidden = !gTimeSplit;
    }
    if (gColonLabel) {
        gColonLabel.transform = CGAffineTransformIdentity;
        gColonLabel.alpha = 0.0;
        gColonLabel.hidden = YES;
    }
    if (gDateLabel) gDateLabel.alpha = 1.0;
    if (gWeekLabel) gWeekLabel.alpha = 1.0;
    if (gLunarLabel) gLunarLabel.alpha = 1.0;
    if (gContainer) layoutDateWeekViews(gContainer.bounds.size.width);
    BTCompactSetNativeDateHidden(NO);
}

static void LTAltMeasureGeometry(void) {
    if (!gHourLabel || !gContainer) return;
    CGFloat containerW = gContainer.bounds.size.width > 0.0
        ? gContainer.bounds.size.width : [UIScreen mainScreen].bounds.size.width;
    CGFloat centerX = containerW / 2.0;

    BOOL split = (gTimeSplit && gMinuteLabel);

    // 先确保时间 label 文本正确（BTAltInkCenterDeltaY 依赖当前文本字形），再算标准 ink 中心
    if (split) {
        gHourLabel.text = ltHourString();
        gMinuteLabel.text = ltMinuteString();
    } else {
        gHourLabel.text = ltTimeString();
    }

    // 时钟标准 ink 中心（transform=identity 的用户布局）
    CGPoint C2h = gLTTimeStdCenter;
    if (C2h.x <= 0.0 && C2h.y <= 0.0) C2h = gHourLabel.center;
    CGFloat timeDy = BTAltInkCenterDeltaY(gHourLabel);
    gLTTimeOrigG = CGPointMake(C2h.x, C2h.y + timeDy);

    // 分钟标准 ink 中心（拆分模式）
    if (split) {
        CGPoint C2m = gLTMinStdCenter;
        if (C2m.x <= 0.0 && C2m.y <= 0.0) C2m = gMinuteLabel.center;
        CGFloat minDy = BTAltInkCenterDeltaY(gMinuteLabel);
        gLTMinOrigG = CGPointMake(C2m.x, C2m.y + minDy);
    }

    BOOL useReal = (gDateWeekEnabled && gDateLabel && gWeekLabel &&
                    gDateLabel.text.length > 0 && gWeekLabel.text.length > 0);
    gLTUseRealDate = useReal;

    CGFloat cy = kBTCompactCenterY;
    // 缩放基准优先用 label 实际字体字号（避免缓存异常），gLTTimeSize 仅兜底
    CGFloat baseSize = (gHourLabel.font.pointSize > 0.0) ? gHourLabel.font.pointSize
                                                         : (gLTTimeSize > 0.0 ? gLTTimeSize : 18.0);

    // 日期/星期度量（有日期时）
    CGFloat dateSize = 18.0, wD = 0.0, wW = 0.0;
    UIFont *df = nil, *wf = nil;
    if (useReal) {
        df = gDateLabel.font ?: gDateFont;
        wf = gWeekLabel.font ?: gWeekFont;
        dateSize = (df && df.pointSize > 0.0) ? df.pointSize : gDateS;
        CGFloat weekSize = (wf && wf.pointSize > 0.0) ? wf.pointSize : gWeekS;
        gLTDateSize = dateSize;

        wD = gDateLabel.frame.size.width;
        if (wD <= 1.0) wD = BTAltTextWidth(df, gDateLabel.text);
        wW = BTAltTextWidth(wf, gWeekLabel.text);
        if (wW <= 1.0) wW = weekSize * 2.2;

        gLTDateDeltaY = BTAltInkCenterDeltaY(gDateLabel);
        gLTWeekDeltaY = BTAltInkCenterDeltaY(gWeekLabel);
        gLTDateOrig = BTAltDateOrigCenter(wD);
        gLTWeekOrig = BTAltWeekOrigCenter(wW);

        cy = gLTDateOrig.y + gLTDateDeltaY;
    } else {
        // 日期总开关关闭：compact 只保留居中时间，缩到内置 17pt（同样只缩不放）
        gLTDateSize = kBTCompactTimeSize;
    }

    // compact 目标视觉字号：有日期对齐日期字号，无日期用内置 17
    CGFloat cs = useReal ? dateSize : kBTCompactTimeSize;

    // ===== 时间组度量：wTs=compact 态时间组总视觉宽；拆分时另得 HH/冒号/mm 三片段宽 =====
    CGFloat wTs = 0.0, wHH = 0.0, wColon = 0.0, wMM = 0.0;
    if (!split) {
        // 非拆分：gHourLabel 单 label 显示完整 HH:mm（保持 175/176 已验证路径；文本已在函数开头设置）
        NSString *full = gHourLabel.text;
        UIFont *tf = gHourLabel.font;
        CGFloat wT = BTAltTextWidth(tf, full);
        if (wT <= 1.0) wT = baseSize * 2.6;
        // 下限 0.05：用户可能把时间字号调得很大，必须能真正缩到日期字号；正常字号(18)时 s=1 不触发下限
        CGFloat sEnd = MAX(0.05, MIN(1.0, cs / baseSize));
        gLTTimeCompactS = sEnd;
        wTs = wT * sEnd;
    } else {
        // 拆分：HH / 冒号 / mm 三片段，时钟、分钟各自等比缩放到统一视觉字号 cs（只缩不放，不放大发虚）
        CGFloat hS = (gHourLabel.font.pointSize > 0.0) ? gHourLabel.font.pointSize
                                                       : (gLTTimeSize > 0.0 ? gLTTimeSize : 18.0);
        CGFloat mS = (gMinuteLabel.font.pointSize > 0.0) ? gMinuteLabel.font.pointSize
                                                         : (gLTMinSize > 0.0 ? gLTMinSize : hS);
        // 下限放到 0.05：大字号（如 180pt）也要能缩到 ~18pt 横排，否则 0.55 下限会让 compact 后仍巨大（真机“不变小”）
        CGFloat sH = MAX(0.05, MIN(1.0, cs / hS));
        CGFloat sM = MAX(0.05, MIN(1.0, cs / mS));
        gLTTimeCompactS = sH;
        gLTMinCompactS = sM;

        UIFont *hf = gHourLabel.font;
        UIFont *mf = gMinuteLabel.font;
        wHH = BTAltTextWidth(hf, gHourLabel.text) * sH;
        wMM = BTAltTextWidth(mf, gMinuteLabel.text) * sM;

        // 冒号与时钟同字体同字重、字号 cs（不缩放）；按 advance 宽首尾相接，最接近原生 HH:mm 排版
        UIFont *cf = hf ? [hf fontWithSize:cs] : nil;
        if (!cf) cf = [UIFont systemFontOfSize:cs weight:UIFontWeightSemibold];
        if (gColonLabel) {
            gColonLabel.text = @":";
            gColonLabel.font = cf;
            gColonLabel.textColor = LTGlassDisplayColor(gHourLabel) ?: [UIColor whiteColor];
        }
        wColon = BTAltTextWidth(cf, @":");
        if (wColon <= 1.0) wColon = cs * 0.35;
        gLTColonSize = cs;
        wTs = wHH + wColon + wMM;
    }

    // ===== 横排布局：时间组 + 间距 + 日期 + 间距 + 星期，整体居中 =====
    if (useReal) {
        CGFloat gapTD = MAX(kBTCompactGapTDMin, dateSize * kBTCompactGapTDRatio);
        CGFloat gapDW = kBTCompactGapDW;
        CGFloat totalW = wTs + gapTD + wD + gapDW + wW;
        CGFloat left = centerX - totalW / 2.0;

        if (!split) {
            CGFloat timeCX = left + wTs / 2.0;
            gLTTimeCompactG = CGPointMake(timeCX, cy);
        } else {
            // 三片段 advance 首尾相接：HH | 冒号 | mm
            CGFloat hhCX = left + wHH / 2.0;
            CGFloat colCX = left + wHH + wColon / 2.0;
            CGFloat mmCX = left + wHH + wColon + wMM / 2.0;
            gLTTimeCompactG = CGPointMake(hhCX, cy);
            gLTMinCompactG = CGPointMake(mmCX, cy);
            if (gColonLabel) {
                placeCentered(gColonLabel, colCX, cy - (cs + 10.0) / 2.0, cs + 10.0, containerW);
                CGFloat colDy = BTAltInkCenterDeltaY(gColonLabel);
                gLTColonCenter = CGPointMake(colCX, cy - colDy);
            }
        }

        CGFloat dateCX = left + wTs + gapTD + wD / 2.0;
        CGFloat weekCX = left + wTs + gapTD + wD + gapDW + wW / 2.0;
        gLTDateTo = CGPointMake(dateCX, cy - gLTDateDeltaY);
        gLTWeekTo = CGPointMake(weekCX, cy - gLTWeekDeltaY);
    } else {
        // 日期总开关关闭：时间组整体居中
        CGFloat left = centerX - wTs / 2.0;
        if (!split) {
            gLTTimeCompactG = CGPointMake(centerX, cy);
        } else {
            CGFloat hhCX = left + wHH / 2.0;
            CGFloat colCX = left + wHH + wColon / 2.0;
            CGFloat mmCX = left + wHH + wColon + wMM / 2.0;
            gLTTimeCompactG = CGPointMake(hhCX, cy);
            gLTMinCompactG = CGPointMake(mmCX, cy);
            if (gColonLabel) {
                placeCentered(gColonLabel, colCX, cy - (cs + 10.0) / 2.0, cs + 10.0, containerW);
                CGFloat colDy = BTAltInkCenterDeltaY(gColonLabel);
                gLTColonCenter = CGPointMake(colCX, cy - colDy);
            }
        }
    }
}

static void LTAltApplyDateWeek(CGFloat e) {
    if (!gLTUseRealDate) return;
    CGPoint dTo = gLTAltTarget ? gLTDateTo : gLTDateOrig;
    CGPoint wTo = gLTAltTarget ? gLTWeekTo : gLTWeekOrig;
    if (gDateLabel) {
        gDateLabel.center = CGPointMake(
            gLTDateFrom.x + (dTo.x - gLTDateFrom.x) * e,
            gLTDateFrom.y + (dTo.y - gLTDateFrom.y) * e);
        gDateLabel.alpha = 1.0;
    }
    if (gWeekLabel) {
        gWeekLabel.center = CGPointMake(
            gLTWeekFrom.x + (wTo.x - gLTWeekFrom.x) * e,
            gLTWeekFrom.y + (wTo.y - gLTWeekFrom.y) * e);
        gWeekLabel.alpha = 1.0;
    }
}

// refreshTexts 调 layoutDateWeekViews 后，compact 态会把日期/星期重置回用户原位，按当前进度/终点重放。
static void LTAltReapplyDateWeek(void) {
    if (!gLTUseRealDate) return;
    if (gLTAltAnimating) {
        LTAltApplyDateWeek(gLTAltCurE);
    } else if (gLTAltTarget) {
        if (gDateLabel) gDateLabel.center = gLTDateTo;
        if (gWeekLabel) gWeekLabel.center = gLTWeekTo;
    }
}

static void LTAltStartAnim(NSTimeInterval now, NSInteger toTarget) {
    if (!gHourLabel || !gContainer) return;
    LTAltMeasureGeometry();

    BOOL split = (gTimeSplit && gMinuteLabel);

    // capture 时间 label 当前真实视觉态（动画中途反向也从当前画面无缝继续）。
    // 不能用 transform 是否 identity 判据：时间1 默认字号 18≈日期 18，compact 终态 sEnd=1.0，
    // CGAffineTransformMakeScale(1,1) 等于 identity，稳定 compact 态会被误判成“原始布局”，
    // 导致 EXIT 起点取成 OrigG、动画首帧直接跳回（无平滑缩回）。故以状态机 + 每帧视觉缓存为准。
    BOOL inCompactVisual = (gLTAltAnimating || gLTAltTarget == 1);
    CGFloat fromS;
    CGPoint fromG;
    if (inCompactVisual) {
        // 当前处于 compact 方向（ENTER 动画中 / 稳定 compact / EXIT 动画中反向）：从真实视觉态起步
        fromS = gLTTimeCurS > 0.0 ? gLTTimeCurS : gLTTimeCompactS;
        if (gLTTimeCurVisualG.x != 0.0 || gLTTimeCurVisualG.y != 0.0) {
            fromG = gLTTimeCurVisualG;
        } else {
            fromG = gLTTimeCompactG;   // 兜底：理论上 ENTER 首帧后即有缓存
        }
    } else {
        // 当前在时间1 用户布局（首次 ENTER / EXIT-DONE 后）：标准 ink 中心、缩放 1
        fromS = 1.0;
        fromG = gLTTimeOrigG;
    }
    gLTTimeFromS = fromS;
    gLTTimeFromG = fromG;

    // 拆分模式：分钟 label 同构 capture（它保留独立字体/字号，不与时钟合并）
    if (split) {
        CGFloat fromSM;
        CGPoint fromGM;
        if (inCompactVisual) {
            fromSM = gLTMinCurS > 0.0 ? gLTMinCurS : gLTMinCompactS;
            if (gLTMinCurVisualG.x != 0.0 || gLTMinCurVisualG.y != 0.0) {
                fromGM = gLTMinCurVisualG;
            } else {
                fromGM = gLTMinCompactG;
            }
        } else {
            fromSM = 1.0;
            fromGM = gLTMinOrigG;
        }
        gLTMinFromS = fromSM;
        gLTMinFromG = fromGM;
        gLTColonFromAlpha = gColonLabel ? gColonLabel.alpha : 0.0;
    }

    if (gLTUseRealDate) {
        gLTDateFrom = gDateLabel ? gDateLabel.center : gLTDateTo;
        gLTWeekFrom = gWeekLabel ? gWeekLabel.center : gLTWeekTo;
    }

    if (toTarget == 1) {
        gLTTimeToG = gLTTimeCompactG;
        gLTTimeToS = gLTTimeCompactS;
        if (split) {
            // 拆分：分钟滑到时钟后拼成 HH:mm，冒号淡入；两个 label 都保持可见
            gLTMinToG = gLTMinCompactG;
            gLTMinToS = gLTMinCompactS;
            if (gColonLabel) {
                gColonLabel.hidden = NO;
                gColonLabel.alpha = gLTColonFromAlpha;
            }
        } else {
            // 非拆分：MeasureGeometry 已把 gHourLabel 切到完整 HH:mm，立即隐藏分钟 label，
            // 不能等下一次 refreshTexts（否则最长 0.12s 内“完整时间 + 分钟 label”重叠）。
            if (gMinuteLabel) gMinuteLabel.hidden = YES;
        }
        if (!gDateWeekEnabled) BTCompactSetNativeDateHidden(YES);
        writeLog([NSString stringWithFormat:
            @"[LT-SWITCH] ENTER 时间1→compact横排 realDate=%d split=%d timeG=%@ sEnd=%.3f minS=%.3f hS=%.1f mS=%.1f dateTo=%@ weekTo=%@ dateSize=%.1f dt=%.0fms src=%@",
            gLTUseRealDate, split, NSStringFromCGPoint(gLTTimeCompactG), gLTTimeCompactS,
            split ? gLTMinCompactS : 0.0,
            gHourLabel.font.pointSize, (split && gMinuteLabel) ? gMinuteLabel.font.pointSize : 0.0,
            NSStringFromCGPoint(gLTDateTo), NSStringFromCGPoint(gLTWeekTo), gLTDateSize,
            BTMSinceInteraction(), gTickFromPoll ? @"poll" : @"link"]);
    } else {
        gLTTimeToG = gLTTimeOrigG;
        gLTTimeToS = 1.0;
        if (split) {
            gLTMinToG = gLTMinOrigG;
            gLTMinToS = 1.0;
            // 冒号留在横排目标位淡出（Apply 按 toAlpha=0 驱动），不立即 hidden
        }
        writeLog([NSString stringWithFormat:
            @"[LT-SWITCH] EXIT compact横排→时间1 split=%d fromG=%@ origG=%@ dt=%.0fms src=%@",
            split, NSStringFromCGPoint(gLTTimeFromG), NSStringFromCGPoint(gLTTimeOrigG),
            BTMSinceInteraction(), gTickFromPoll ? @"poll" : @"link"]);
    }

    gLTAltTarget = (toTarget == 1);
    gLTAltAnimStart = now;
    gLTAltAnimating = YES;
    BTShrinkStartAnim();
}

static void LTAltApply(CGFloat t) {
    if (!gHourLabel) return;
    CGFloat e = BTAltEaseOut(t);
    gLTAltCurE = e;
    BOOL split = (gTimeSplit && gMinuteLabel);

    CGFloat s = gLTTimeFromS + (gLTTimeToS - gLTTimeFromS) * e;
    CGPoint Gtarget = CGPointMake(
        gLTTimeFromG.x + (gLTTimeToG.x - gLTTimeFromG.x) * e,
        gLTTimeFromG.y + (gLTTimeToG.y - gLTTimeFromG.y) * e);
    CGPoint C2 = gLTTimeStdCenter;
    if (C2.x <= 0.0 && C2.y <= 0.0) C2 = gHourLabel.center;
    // 定位补偿（同时间2 成熟公式）：Cnew = Gtarget - s*(GOrig - C2)，transform 只做纯等比缩放
    CGPoint Cnew = CGPointMake(Gtarget.x - s * (gLTTimeOrigG.x - C2.x),
                                Gtarget.y - s * (gLTTimeOrigG.y - C2.y));
    gHourLabel.transform = CGAffineTransformMakeScale(s, s);
    gHourLabel.center = Cnew;
    gHourLabel.alpha = 1.0;
    gHourLabel.hidden = NO;
    gLTTimeCurS = s;
    gLTTimeCurVisualG = Gtarget;   // 记录当前视觉 ink 中心，供下次反向 StartAnim 无缝 capture（sEnd=1 时 transform 为 identity 也能正确取到 compact 位）

    // 拆分模式：分钟 label 用同一套 ink 中心补偿公式，从用户位丝滑滑到时钟后并等比缩小
    if (split) {
        CGFloat sm = gLTMinFromS + (gLTMinToS - gLTMinFromS) * e;
        CGPoint Gm = CGPointMake(
            gLTMinFromG.x + (gLTMinToG.x - gLTMinFromG.x) * e,
            gLTMinFromG.y + (gLTMinToG.y - gLTMinFromG.y) * e);
        CGPoint C2m = gLTMinStdCenter;
        if (C2m.x <= 0.0 && C2m.y <= 0.0) C2m = gMinuteLabel.center;
        CGPoint CnewM = CGPointMake(Gm.x - sm * (gLTMinOrigG.x - C2m.x),
                                    Gm.y - sm * (gLTMinOrigG.y - C2m.y));
        gMinuteLabel.transform = CGAffineTransformMakeScale(sm, sm);
        gMinuteLabel.center = CnewM;
        gMinuteLabel.alpha = 1.0;
        gMinuteLabel.hidden = NO;
        gLTMinCurS = sm;
        gLTMinCurVisualG = Gm;

        // 冒号始终停在横排目标位，alpha 从 capture 起点插值到目标（ENTER→1 淡入 / EXIT→0 淡出），反向无缝
        if (gColonLabel) {
            CGFloat toAlpha = gLTAltTarget ? 1.0 : 0.0;
            CGFloat a = gLTColonFromAlpha + (toAlpha - gLTColonFromAlpha) * e;
            gColonLabel.alpha = a;
            gColonLabel.hidden = (a <= 0.01);
            gColonLabel.center = gLTColonCenter;
        }
    }

    if (gLTUseRealDate) LTAltApplyDateWeek(e);
}

static void LTAltStep(NSTimeInterval now, BOOL want) {
    NSInteger newTarget = want ? 1 : 0;
    if (newTarget != (gLTAltTarget ? 1 : 0)) {
        LTAltStartAnim(now, newTarget);
    }
    if (gLTAltAnimating) {
        CGFloat t = (now - gLTAltAnimStart) / kAltDur;
        if (t < 0.0) t = 0.0;
        if (t > 1.0) t = 1.0;
        LTAltApply(t);
        if (t >= 1.0) {
            gLTAltAnimating = NO;
            BOOL split = (gTimeSplit && gMinuteLabel);
            if (gLTAltTarget) {
                // ENTER-DONE：日期/星期精确落点（时间 label 末帧已由 LTAltApply(1) 落位）
                if (gLTUseRealDate) {
                    if (gDateLabel) gDateLabel.center = gLTDateTo;
                    if (gWeekLabel) gWeekLabel.center = gLTWeekTo;
                }
                gLTTimeCurVisualG = gLTTimeCompactG;   // 稳定 compact 态视觉中心（供 EXIT capture）
                gLTTimeCurS = gLTTimeCompactS;
                if (split) {
                    // 分钟精确落到 compact 位（与 Apply(1) 同公式，消除末帧浮点误差）
                    gMinuteLabel.transform = CGAffineTransformMakeScale(gLTMinCompactS, gLTMinCompactS);
                    CGPoint C2m = gLTMinStdCenter;
                    if (C2m.x <= 0.0 && C2m.y <= 0.0) C2m = gMinuteLabel.center;
                    gMinuteLabel.center = CGPointMake(
                        gLTMinCompactG.x - gLTMinCompactS * (gLTMinOrigG.x - C2m.x),
                        gLTMinCompactG.y - gLTMinCompactS * (gLTMinOrigG.y - C2m.y));
                    gMinuteLabel.alpha = 1.0;
                    gMinuteLabel.hidden = NO;
                    gLTMinCurVisualG = gLTMinCompactG;
                    gLTMinCurS = gLTMinCompactS;
                    if (gColonLabel) {
                        gColonLabel.alpha = 1.0;
                        gColonLabel.hidden = NO;
                        gColonLabel.center = gLTColonCenter;
                    }
                }
                writeLog([NSString stringWithFormat:
                    @"[LT-SWITCH] ENTER-DONE timeG=%@ s=%.3f hourCenter=%@ split=%d minS=%.3f realDate=%d",
                    NSStringFromCGPoint(gLTTimeCompactG), gLTTimeCompactS,
                    NSStringFromCGPoint(gHourLabel.center), split,
                    split ? gLTMinCompactS : 0.0, gLTUseRealDate]);
            } else {
                // EXIT-DONE：恢复时间1 用户布局
                gHourLabel.transform = CGAffineTransformIdentity;
                gHourLabel.center = gLTTimeStdCenter;
                gHourLabel.alpha = 1.0;
                gLTTimeCurS = 1.0;
                gLTTimeCurVisualG = gLTTimeOrigG;       // 回到标准视觉中心（供下次 ENTER capture）
                if (split) {
                    // 分钟归位到用户拆分位置
                    gMinuteLabel.transform = CGAffineTransformIdentity;
                    gMinuteLabel.center = gLTMinStdCenter;
                    gMinuteLabel.alpha = 1.0;
                    gMinuteLabel.hidden = NO;
                    gLTMinCurS = 1.0;
                    gLTMinCurVisualG = gLTMinOrigG;
                    if (gColonLabel) {
                        gColonLabel.transform = CGAffineTransformIdentity;
                        gColonLabel.alpha = 0.0;
                        gColonLabel.hidden = YES;
                    }
                } else {
                    if (gMinuteLabel) gMinuteLabel.hidden = YES;
                }
                if (gDateLabel) gDateLabel.alpha = 1.0;
                if (gWeekLabel) gWeekLabel.alpha = 1.0;
                if (gLunarLabel) gLunarLabel.alpha = 1.0;
                if (gContainer) layoutDateWeekViews(gContainer.bounds.size.width);
                BTCompactSetNativeDateHidden(NO);
                // 立即恢复拆分/合并文本（EXIT 期间 gHourLabel 一直是完整 HH:mm、分钟 label 保持隐藏），
                // 不等下一次 0.12s refreshTexts，避免“完整时间 + 分钟 label”短暂重叠。
                // 此时 target=0/animating=NO，refreshTexts 走正常分支，LTAltReapplyDateWeek 直接 return。
                refreshTexts();
                writeLog(@"[LT-SWITCH] EXIT-DONE 已恢复时间1布局");
            }
        }
    }
}

// 每帧决策：大封面直接触发；否则通知/音乐卡顶部侵入时间 label 底部即遮挡触发（连续 3 帧防抖，退出立即）。
static void LTAltTick(NSTimeInterval now, UIWindow *win, BOOL hasCard,
                       CGFloat cardTop, CGFloat cardH, CGFloat cardW,
                       BOOL bigArt, BOOL musicExpanded, BOOL notifCoexist) {
    if (!gTime1Compact) { LTAltReset(); return; }
    if (!gContainer || !gHourLabel) return;

    // 时间1 时间 label 标准底部（gContainer 坐标 → win 坐标，与 cardTop 同一视觉时基）
    // 177：拆分模式时钟/分钟字号、y 可能不同，取两者 label 底部最大值，避免分钟更靠下时漏判遮挡
    CGFloat timeBottomWin = CGFLOAT_MAX;
    CGFloat timeBottomContainer = CGFLOAT_MAX;
    if (gLTTimeStdCenter.y > 0.0) {
        CGFloat h = gLTTimeSize + 10.0;
        timeBottomContainer = gLTTimeStdCenter.y + h / 2.0;
    }
    if (gTimeSplit && gLTMinStdCenter.y > 0.0) {
        CGFloat hm = gLTMinSize + 10.0;
        CGFloat minBottom = gLTMinStdCenter.y + hm / 2.0;
        if (timeBottomContainer == CGFLOAT_MAX || minBottom > timeBottomContainer) {
            timeBottomContainer = minBottom;
        }
    }
    if (timeBottomContainer < CGFLOAT_MAX) {
        CGPoint bottomInContainer = CGPointMake(gLTTimeStdCenter.x, timeBottomContainer);
        if (win) {
            CGPoint p = BTVisualPointInWindow(gContainer, bottomInContainer, win);
            timeBottomWin = p.y;
        } else {
            timeBottomWin = bottomInContainer.y;
        }
    }

    // 大封面（音乐）直接触发（主卡 gone 锁存时压制，与时间2 wantAlt 同门控，防缓存封面残留误触发）；
    // 否则看卡片是否侵入时间 label 底部即遮挡触发（通知/音乐卡几何侵入，不受音乐主卡 gone 影响）。
    BOOL coverBig = (bigArt || musicExpanded) && !gMusicMainCardGone;
    BOOL blocked = NO;
    if (hasCard && timeBottomWin < CGFLOAT_MAX) {
        blocked = (cardTop < timeBottomWin - 6.0);   // 卡片顶部越过时间底部上方 6pt 即视为遮挡
    }
    BOOL wantRaw = coverBig || blocked;

    if (wantRaw) {
        gLTCandidateFrames++;
        if (gLTCandidateFrames >= 3) gLTCandidate = YES;
    } else {
        gLTCandidateFrames = 0;
        gLTCandidate = NO;
    }
    BOOL want = gLTCandidate;

    if (now - gLTAltDecideLastLog > 0.5) {
        gLTAltDecideLastLog = now;
        writeLog([NSString stringWithFormat:
            @"[LT-DECIDE] big=%d musicExp=%d notif=%d card=%d top=%.0f h=%.0f w=%.0f timeBottom=%.0f blocked=%d want=%d target=%d anim=%d frames=%ld",
            bigArt, musicExpanded, notifCoexist, hasCard, cardTop, cardH, cardW,
            timeBottomWin, blocked, want, gLTAltTarget, gLTAltAnimating,
            (long)gLTCandidateFrames]);
    }

    LTAltStep(now, want);

    // link 省电生命周期：有卡片（需实时跟踪 cardTop）/ compact 态 / 动画中 / 防抖累计中时保持 60fps；
    // 全部静止并持续 kBTRelaxDelay 后停 link，下次 Poll 扫到卡片会重新 StartAnim（Poll 0.08s 节流，延迟可接受）。
    // 这样卡片被系统杀掉/划掉后，compact 会自动 EXIT 回时间1 布局，且不会 60fps 空转耗电。
    BOOL ltActive = hasCard || gLTAltTarget || gLTAltAnimating || gLTCandidateFrames > 0;
    if (ltActive) {
        gLTIdleSince = 0.0;
        if (!gShrinkLink) {
            BTShrinkStartAnim();   // Poll 兜底驱动（link 被系统挂起/已停）时重建
        } else if (gShrinkLink.paused) {
            gShrinkLink.paused = NO;
        }
    } else {
        if (gLTIdleSince == 0.0) {
            gLTIdleSince = now;
        } else if (now - gLTIdleSince > kBTRelaxDelay) {
            BTShrinkStopLink();
            gLTIdleSince = 0.0;
        }
    }
}

static void BTShrinkTick(CADisplayLink *link) {
    @try {
        gTickFromPoll = (link == nil);   // 154：nil=Poll 兜底驱动(受0.5s心跳阈值限制,约2fps)，非 nil=displayLink 60fps
        // 仅时间2驱动回缩；175：时间1 且开启 Time1Compact 时也跑检测（信号算完后分发到独立 LTAlt 引擎并 return）；
        // 切到时间1关开关/关闭时立即停帧（Poll 入口也有同样门控，双保险）
        if (gTimeActive != 2 && !(gTimeActive == 1 && gTime1Compact)) { BTShrinkStopLink(); return; }
        NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
        gShrinkTickHeartbeat = now;   // v38：心跳，供 Poll 判断 display link 是否被系统暂停
        UIWindow *win = gShrinkCardWin;
        UIView *card = gShrinkCardView;

        // 每帧直接读缓存卡片的实时 frame（拖动时系统每帧更新，无需重新遍历视图树），保证跟手
        BOOL hasCard = NO;
        CGFloat cardTop = 0.0;
        CGFloat cardBottom = 0.0;   // v38：卡片在 window 坐标的底边（大封面锚定判定用）
        CGFloat cardW = 0.0;
        CGFloat cardH = 0.0;         // v39：卡片高度（大小封面二态的关键区分量）
        if (card && win && !card.hidden && card.alpha > 0.05 && card.window == win) {
            // 157：读 presentationLayer 实时视觉矩形，CA 封面切换动画期间也能逐帧跟手（旧 model 读法要等动画结束）
            CGRect r = BTVisualRectInWindow(card, win);
            if (CGRectGetMaxY(r) > 0.0 && CGRectGetMinY(r) < win.bounds.size.height) {
                cardTop = CGRectGetMinY(r);
                cardBottom = CGRectGetMaxY(r);
                cardW = r.size.width;
                cardH = r.size.height;
                hasCard = YES;
                // 162：缓存主卡 window 坐标矩形，供触摸瞬间做封面区域坐标判定（60fps 持续刷新，误差≤16ms）
                gLastCardRect = r;
                gLastCardWin = win;
                gLastCardRectAt = now;
            }
        }
        // v38：屏幕高（window 坐标），用于把“底部锚定”阈值做成比例，适配不同机型
        CGFloat screenH = win.bounds.size.height > 0.0 ? win.bounds.size.height
                                                        : [UIScreen mainScreen].bounds.size.height;
        CGFloat screenW = win.bounds.size.width > 0.0 ? win.bounds.size.width
                                                      : [UIScreen mainScreen].bounds.size.width;

        // —— 最高优先级：音乐封面被点击放大 → 时间直接缩到最短轴（默认100）——
        // 每帧读缓存封面的实时 bounds（放大/缩回动画过程中连续判定），不重新遍历视图树。
        BOOL bigArt = NO;
        CGFloat artW = 0, artH = 0;
        UIWindow *artWin = gArtworkWin;
        if (gArtworkView && !gArtworkView.hidden && gArtworkView.alpha > 0.05 && gArtworkView.window) {
            artWin = gArtworkView.window;   // 以封面实际所在 window 为准，避免缓存 window 偏差
            // 双保险：缓存视图若落在壁纸/主屏/控制中心/状态栏/键盘等非锁屏 window，一律不触发
            BOOL awNoise = BTIsNoiseWindowClass(NSStringFromClass(artWin.class) ?: @"");
            if (!awNoise) {
                // 用视觉尺寸（兼容 transform 缩放放大），而非只看 bounds
                BTVisualSizeInWindow(gArtworkView, artWin, &artW, &artH);
                // v38：用独立变量名，避免遮蔽 tick 顶部按卡片 window 计算的 screenW/screenH；
                // 封面可能位于与卡片不同的 window（远程场景），这里以封面实际 window 为准。
                CGFloat artScreenW = artWin.bounds.size.width > 0 ? artWin.bounds.size.width : [UIScreen mainScreen].bounds.size.width;
                CGFloat artScreenH = artWin.bounds.size.height > 0 ? artWin.bounds.size.height : [UIScreen mainScreen].bounds.size.height;
                CGFloat ratio = artW / MAX(artH, 1.0);
                BOOL squareish = (ratio >= 0.50 && ratio <= 2.0);
                BOOL fillsWindow = (artW >= artScreenW * 0.98 && artH >= artScreenH * 0.98);
                // 与 Poll 扫描层完全一致的三分支命中（强类名 / 媒体容器图片 / 锁屏内几何兜底）
                BOOL strongArt = [gArtworkClass containsString:@"Artwork"] ||
                                 [gArtworkClass containsString:@"AlbumArt"] ||
                                 [gArtworkClass containsString:@"CoverView"];
                BOOL isImageView = [gArtworkView isKindOfClass:[UIImageView class]];
                BOOL mediaAnc = BTViewHasMediaAncestor(gArtworkView);
                BOOL isLockWin = (artWin == gContainer.window);
                BOOL shapeOK = NO;
                if (strongArt && squareish && !fillsWindow) {
                    shapeOK = YES;
                } else if (mediaAnc && isImageView && squareish && !fillsWindow) {
                    shapeOK = YES;
                } else if (isLockWin && isImageView && squareish && !fillsWindow &&
                           artW >= 150.0 && artH >= 120.0 &&
                           artW <= artScreenW * 0.96 && artH <= artScreenH * 0.65 &&
                           !BTViewHasNoiseAncestor(gArtworkView)) {
                    shapeOK = YES;
                }
                // 放大判定（满足其一）：
                //  ① 绝对大：达到大封面几何阈值（w≥150 且 ≥0.45 屏宽等）；
                //  ② 相对基准放大：卡片内紧凑封面被放大到 ≥2 倍且至少 120pt（动画中途即可跟手触发）。
                BOOL absBig = BTArtworkLooksBig(artW, artH, artScreenW, artScreenH);
                BOOL relBig = (gArtworkBaseW > 0.0 &&
                               artW >= gArtworkBaseW * 2.0 && artW >= 120.0 && artH >= 100.0);
                if (shapeOK && (absBig || relBig)) bigArt = YES;
            }
        }
        if (bigArt) gArtworkBig = YES;
        else if (!gArtworkView) gArtworkBig = NO;   // 封面视图被释放/消失

        // v36 层①：全屏模态视图仍在（最近 0.8s 内见过，或刚丢失但在 0.8s 宽限内）→ 缩到最短轴。
        // 宽限窗口用于跨过系统转场/远程场景重建的短暂空窗，避免动画中途抖动。
        BOOL fsSeenFresh = (gFullscreenModalView != nil &&
                            now - gFullscreenModalLastSeen < 0.8 &&
                            !gFullscreenModalView.hidden && gFullscreenModalView.alpha > 0.05);
        BOOL fsLostGrace = (gFullscreenLostAt > 0 && now - gFullscreenLostAt < 0.8);
        BOOL fsActive = fsSeenFresh || fsLostGrace;
        // v36 层②：音乐 item 发起模态展示（点封面的系统回调）即 arm；
        // 之后只要全屏模态视图还在/在宽限内就保持；视图连续消失超过 0.8s 才解除 arm（退出全屏）。
        // 兜底：arm 超过 15s 强制解除，防止任何异常导致时间永久缩在 100（v28 壁纸误判教训）。
        if (gMusicModalArmed && gMusicModalRequestAt > 0 && now - gMusicModalRequestAt > 15.0) {
            gMusicModalArmed = NO;
            gMusicModalRequestAt = 0;
            gFullscreenLostAt = 0;
            writeLog(@"[FULLSCREEN-MODAL] arm 超过15s兜底解除（防永久回缩）");
        } else if (gMusicModalArmed && !fsActive && gFullscreenLostAt > 0 && now - gFullscreenLostAt >= 0.8) {
            gMusicModalArmed = NO;
            gMusicModalRequestAt = 0;
        }
        BOOL musicModalActive = gMusicModalArmed ||
                                (gMusicModalRequestAt > 0 && now - gMusicModalRequestAt < 1.2);
        // v36 层③：isShowingMediaControls=YES 且近期有 nowPlaying item（仅诊断，不单独强触发，避免普通音乐卡误缩）
        BOOL mediaCtrlActive = (gMediaControlsShowing && gMusicItemPresent &&
                                now - gMediaControlsAt < 2.0);

        // v39 层④（根治 v37 方向反 / v38 一开音乐就恒 100 两次事故）：
        //  真机 BigTime.log 03:26:57-03:27:10 点按因果铁证——每次点封面，主卡 PLPlatterView 宿主在
        //  小封面 300x167@y420 ↔ 大封面 300x137@y450 间精确切换（bottom 都≈587，故 v38 bottom 锚点恒真）。
        //  方向真值来自 v37 用户反馈：v37 仅在 cardTop=420/bigView167 时缩100，用户称该视觉态为“小封面”，
        //  而 cardTop=450/137 走碰撞 axis=450 拉长，用户称“大封面”。故 137@450=大封面→缩100，167@420=小封面→回450。
        //  主判定用“高度+top 双条件 + 连续3帧防抖”的几何状态机 BTMusicGeomExpanded；
        //  MRU/上层系统状态（BTMusicStateExpanded）作为权威辅助，任一命中即视为大封面。
        //  小封面静止态（overlap≤30）走 musicCompact 分支明确回 baseAxis=450；上滑侵入时间区(overlap>30)仍走碰撞连续回缩。
        // 通知+音乐共存门控（Poll 低频扫描更新，1s 新鲜度；musicPresent 双保险，防残留）
        BOOL notifCoexist = (gMusicItemPresent && gNotifCoexist && now - gNotifCoexistAt < 1.0);
        NSString *musicExpandSrc = nil;
        BOOL musicStateExpanded = BTMusicStateExpanded(now, &musicExpandSrc);
        NSString *geomSrc = nil;
        BOOL musicGeomExpanded = BTMusicGeomExpanded(cardTop, cardH, cardW, screenH, screenW,
                                                      gMusicItemPresent, now, &geomSrc, notifCoexist,
                                                      (fsActive || musicModalActive));
        BOOL musicExpanded = musicStateExpanded || musicGeomExpanded;
        // 158：视图层 gone 只用于压制 compact（下方 wantAlt 门控）并复位展开态，绝不清 gMusicItemPresent。
        // 数据身份只由 addItem/removeItem/setNowPlayingItem 权威维护——否则解锁到桌面（锁屏 window 隐藏、
        // 卡片暂时读不到）一旦误判 gone 清掉身份，再锁屏时音乐项仍在却无法重新 ENTER compact，表现为
        // “时间已恢复大时间、音乐封面却仍是大封面”的状态不一致。真划掉音乐由 removeItem 权威清身份。
        if (gMusicMainCardGone) {
            gMusicCoverExpanded = NO;
            gMusicCoverCollapsedAt = 0;
        }
        // 预计算碰撞几何（仅读取，不应用），用于区分“小封面静止在底部”与“用户上滑卡片侵入时间区”。
        CGFloat preOverlap = 0.0, preNaturalBottom = 0.0, preLabelTop = 0.0;
        if (hasCard) {
            (void)BTShrinkComputeTargetAxis(cardTop, win, &preOverlap, &preNaturalBottom, &preLabelTop);
        }
        // 小封面紧凑态：音乐身份在、主卡几何（宽≥0.78屏宽、高110~185，排除64pt通知堆叠小卡）、
        // 几何稳定为小封面、无系统展开信号，且卡片未显著侵入时间自然底部（overlap≤30，
        // 真机小封面 y420 时 overlap≈23；上滑到 y360/376 时 overlap≈67/83，不满足，改走碰撞连续回缩）。
        BOOL musicMainCardShape = (cardW >= screenW * 0.78 && cardH >= 110.0 && cardH <= 185.0);
        BOOL musicCompact = (gMusicItemPresent && hasCard && musicMainCardShape &&
                             !musicExpanded && preOverlap <= 30.0);

        // —— 大封面 → 切换到时间1样式的缩小动画（优先于旧的 HGHT 轴压缩链）——
        // 仅音乐大封面(bigArt/musicExpanded)触发；全屏模态 fsActive/musicModalActive 仍走下面旧链。
        // 动画中/稳定避让态由 BTAltApply 用 transform+center+alpha 驱动，必须跳过旧链，避免
        // BTApplyTimeLayout 重设 frame 与 transform 冲突；退出动画刚结束(进度归0)则继续走旧链复位。
        BOOL wantAlt = (bigArt || musicExpanded) && !gMusicMainCardGone;
        // 175：时间1 compact 横排独立分发（复用上面已算好的音乐/通知/封面信号），不进入时间2 触摸预判/BTAlt/HGHT 链
        if (gTimeActive == 1 && gTime1Compact) {
            LTAltTick(now, win, hasCard, cardTop, cardH, cardW,
                      bigArt, musicExpanded, notifCoexist);
            return;
        }
        // 162：封面区域触摸预判（零延迟）。与 158 无条件预判的本质区别：只有坐标落在精确校准的封面图区域
        // （BTTouchInCoverArea）才武装 gTapCoverIntent，点暂停/切歌/进度/空白坐标不在封面区，绝不预判。
        // 预判方向由当前 gAltTarget 反推（target=0 点小封面→预期展开 wantAlt=1；target=1 点大封面→预期收起=0）。
        // 几何状态机随后用真实 cardH 形变权威确认（上方 fastExpand/fastCompact 已把确认提前到累计 3.5pt）；
        // 若 0.5s 内卡片高度相对触摸基准无任何 ≥2pt 形变（坐标误判/系统未切换），撤销预判，wantAlt 回归几何权威，
        // 此时动画尚在 ease-out 最早期、位移极小，回退近乎无感，杜绝 159“缩一点又回弹”。
        if (gTapCoverIntent) {
            // 几何确认只看真实卡片高度状态是否已朝预期方向翻转（不能带 gAltTarget 条件：预判启动动画后
            // gAltTarget 会立刻被 BTAltStep 改成预期值，反而使收起方向的确认条件恒假）。
            BOOL geomConfirmed = (gTapCoverDir > 0) ? musicGeomExpanded : (!musicGeomExpanded);
            // 用触摸瞬间锁定的 gTapBaseH 判定卡片是否真的开始形变（不能用 gMusicGeomBaseH：慢启动早期
            // dh<0.6 连续 4 帧会把它刷新成动画中的值，导致“无位移”误判）。
            BOOL noGeomMove = (gTapBaseH > 0.0 && fabs(cardH - gTapBaseH) < 2.0);
            if (geomConfirmed) {
                gTapCoverIntent = NO;   // 真实几何已确认，预判完成使命
            } else {
                // 几何已朝“相反方向”翻转（坐标区域判错但系统确实切换了）：立即放弃预判，交几何权威接管，
                // 避免预判强制 wantAlt 与真实方向对抗造成抖动。
                BOOL geomOpposite = (gTapCoverDir > 0) ? (!musicGeomExpanded && cardH > 150.0)
                                                        : (musicGeomExpanded && cardH <= 150.0);
                if (geomOpposite) {
                    gTapCoverIntent = NO;
                    gTapCoverDir = 0;
                    writeLog(@"[ALT-TAP] 封面预判方向与真实几何相反→放弃预判，几何接管");
                } else if (now - gTapCoverAt > 0.5) {
                    // 超时仍未确认：若卡片确实没动（误触），撤销；若卡片在动但阈值未到，再给 0.3s 宽限
                    if (noGeomMove) {
                        gTapCoverIntent = NO;
                        gTapCoverDir = 0;
                        writeLog(@"[ALT-TAP] 封面预判超时且卡片无位移→撤销（坐标误判，平滑回退）");
                    } else if (now - gTapCoverAt > 0.8) {
                        gTapCoverIntent = NO;
                        gTapCoverDir = 0;
                    }
                }
            }
            if (gTapCoverIntent) {
                if (gTapCoverDir > 0) wantAlt = YES;
                else if (gTapCoverDir < 0) wantAlt = NO;
            }
        }
        // 161 历史注释（保留）：触摸只唤醒 link/刷新交互窗口，wantAlt 由真实卡片几何权威决定；
        // 162 在“精确封面坐标门控”下重新引入预判以消除跨进程布局延迟，几何仍是最终权威与撤销兜底。

        // [ALT-DECIDE] 限频 0.5s 打印全信号，供真机日志一次定位“通知共存不切换/动画偏差”
        if (now - gAltDecideLastLog > 0.5) {
            gAltDecideLastLog = now;
            NSString *artCls = gArtworkView ? NSStringFromClass(gArtworkView.class) : @"-";
            NSString *artSize = gArtworkView ? [NSString stringWithFormat:@"%.0fx%.0f",
                                                gArtworkView.bounds.size.width, gArtworkView.bounds.size.height] : @"-";
            NSString *bcCls = gMusicBigContentView ? NSStringFromClass(gMusicBigContentView.class) : @"-";
            NSString *bcSize = gMusicBigContentView ? [NSString stringWithFormat:@"%.0fx%.0f@%.1fs",
                                                       gMusicBigContentW, gMusicBigContentH,
                                                       gMusicBigContentAt > 0 ? now - gMusicBigContentAt : -1.0] : @"-";
            writeLog([NSString stringWithFormat:
                @"[ALT-DECIDE] bigArt=%d state=%d(%@) geom=%d(%@) coexist=%d(cells=%ld normal=%ld) "
                 "cardT=%.0f cardH=%.0f cardW=%.0f preOv=%.0f wantAlt=%d target=%ld anim=%d "
                 "tapIntent=%d(dir=%ld,%.0fms) wght=%.0f gArt=%@/%@ bigContent=%@/%@",
                bigArt, musicStateExpanded, musicExpandSrc.length ? musicExpandSrc : @"-",
                musicGeomExpanded, geomSrc.length ? geomSrc : @"-",
                notifCoexist, (long)gNotifCellTotal, (long)gNotifNormalCount,
                cardTop, cardH, cardW, preOverlap, wantAlt, (long)gAltTarget, gAltAnimating,
                gTapCoverIntent, (long)gTapCoverDir,
                gTapCoverIntent ? (now - gTapCoverAt) * 1000.0 : 0.0,
                (gAltWeightCur > 0.0 ? gAltWeightCur : gBTWeight),
                artCls, artSize, bcCls, bcSize]);
        }
        // compact 稳定态兜底：日期总开关关闭时系统日期容器可能被系统重建，每 0.5s 幂等补隐藏一次
        if (gAltTarget == 1 && !gDateWeekEnabled) BTCompactSetNativeDateHidden(YES);
        // 目标为时间1（含稳定避让态）或任一方向动画进行中，都由 BTAlt 单 label 形变驱动并跳过旧链；
        // 退出动画完成(target=0 且 !animating)后才放行旧链复位。
        if (wantAlt || gAltTarget == 1 || gAltAnimating) {
            BTAltStep(now, wantAlt);
            if (gAltTarget == 1 || gAltAnimating) {
                return;
            }
        }

        CGFloat targetAxis;
        if (fsActive || musicModalActive) {
            gShrinkLastFound = now;
            targetAxis = gShrinkHeight;   // 全屏专辑封面/全屏通知模态：固定缩到最短轴（默认100）
            gShrinkTargetAxis = targetAxis;
            double diff = targetAxis - gShrinkAxis;
            if (fabs(diff) < 0.25) gShrinkAxis = targetAxis;
            else gShrinkAxis += diff * kBTFollowLerp;
            if (fabs(gShrinkAxis - gShrinkLastAppliedAxis) > 0.15) {
                BTApplyTimeLayout(gShrinkAxis, gBTBaseTopY);
                gShrinkLastAppliedAxis = gShrinkAxis;
            }
            if (now - gShrinkLastTickLog > 1.0) {
                gShrinkLastTickLog = now;
                writeLog([NSString stringWithFormat:
                    @"[SHRINK] FULLSCREEN cls=%@ fs=%d musicModal=%d mediaCtrl=%d targetAxis=%.1f axis=%.1f minAxis=%.0f",
                    gFullscreenModalClass ?: @"-", fsActive, musicModalActive, mediaCtrlActive,
                    targetAxis, gShrinkAxis, gShrinkHeight]);
            }
        } else if (bigArt) {
            gShrinkLastFound = now;
            targetAxis = gShrinkHeight;   // 大封面态固定缩到最短（面板“最短回缩高度”，默认100）
            gShrinkTargetAxis = targetAxis;
            double diff = targetAxis - gShrinkAxis;
            if (fabs(diff) < 0.25) gShrinkAxis = targetAxis;
            else gShrinkAxis += diff * kBTFollowLerp;
            if (fabs(gShrinkAxis - gShrinkLastAppliedAxis) > 0.15) {
                BTApplyTimeLayout(gShrinkAxis, gBTBaseTopY);
                gShrinkLastAppliedAxis = gShrinkAxis;
            }
            if (now - gShrinkLastTickLog > 1.0) {
                gShrinkLastTickLog = now;
                writeLog([NSString stringWithFormat:
                    @"[SHRINK] BIG-ARTWORK cls=%@ %.0fx%.0f base=%.0fx%.0f card=%@ targetAxis=%.1f axis=%.1f minAxis=%.0f",
                    gArtworkClass ?: @"?", artW, artH, gArtworkBaseW, gArtworkBaseH,
                    NSStringFromClass(gMusicCardView.class) ?: @"-",
                    targetAxis, gShrinkAxis, gShrinkHeight]);
            }
        } else if (musicExpanded) {
            // v38：音乐大封面展开（控制条 bottom 锚定屏底 / 长看状态信号）→ 固定缩到最短轴
            gShrinkLastFound = now;
            targetAxis = gShrinkHeight;
            gShrinkTargetAxis = targetAxis;
            double diff = targetAxis - gShrinkAxis;
            if (fabs(diff) < 0.25) gShrinkAxis = targetAxis;
            else gShrinkAxis += diff * kBTFollowLerp;
            if (fabs(gShrinkAxis - gShrinkLastAppliedAxis) > 0.15) {
                BTApplyTimeLayout(gShrinkAxis, gBTBaseTopY);
                gShrinkLastAppliedAxis = gShrinkAxis;
            }
            if (now - gMusicExpandLastLog > 0.8) {
                gMusicExpandLastLog = now;
                writeLog([NSString stringWithFormat:
                    @"[SHRINK] MUSIC-EXPAND src=%@ geom=%@ cardTop=%.0f cardH=%.0f cardBottom=%.0f cardW=%.0f screenH=%.0f longLook=%d mainLL=%d supp=%d inline=%d modal=%d mruArt=%d mruExp=%d mruLayout=%lld/%lld coverLayout=%lld/%lld actMode=%ld mediaLayout=%lld tap=%.1f targetAxis=%.1f axis=%.1f minAxis=%.0f",
                    musicExpandSrc.length ? musicExpandSrc : @"-",
                    geomSrc.length ? geomSrc : @"-",
                    cardTop, cardH, cardBottom, cardW, screenH,
                    gMusicLongLookShowing, gMainPageLongLook, gMusicSupplementaryShowing,
                    gInlineRemoteVisible, gModalRemoteContent,
                    gMRUShowArtwork, gMRUExpandedContent,
                    gMRUNowPlayingLayout, gMRUCompactLayout, gMRUCoverLayout, gMRUCoverCompactLayout,
                    (long)gMusicActivityMode, gMusicMediaLayout,
                    (gMRUArtworkTapAt > 0 ? now - gMRUArtworkTapAt : -1.0),
                    targetAxis, gShrinkAxis, gShrinkHeight]);
            }
        } else if (musicCompact) {
            // 163：小封面音乐卡“出现即避让”。旧逻辑无条件 targetAxis=gBTBaseAxis 恢复拉长，当用户把时间
            // 拉长到 baseAxis=450（自然底部 y≈443）而小封面卡 top=420 时，卡片直接盖住时间底部 23pt。
            // 现统一走碰撞连续映射：卡片顶部在时间自然底部下方（不重叠）时函数自然返回 baseAxis=450
            // （保持拉长，兼容 v39）；卡片顶部一进入时间底部上方，targetAxis 连续回缩到“时间底部=卡片
            // 顶部-kBTContactGap”，卡片出现/上滑时时间始终在卡片顶部上方，不再被盖、不在阈值处横跳。
            gShrinkLastFound = now;
            CGFloat mcOverlap = 0.0, mcNaturalBottom = 0.0, mcLabelTop = 0.0;
            targetAxis = BTShrinkComputeTargetAxis(cardTop, win, &mcOverlap, &mcNaturalBottom, &mcLabelTop);
            gShrinkTargetAxis = targetAxis;
            double diff = targetAxis - gShrinkAxis;
            if (fabs(diff) < 0.25) gShrinkAxis = targetAxis;
            else gShrinkAxis += diff * kBTFollowLerp;
            if (fabs(gShrinkAxis - gShrinkLastAppliedAxis) > 0.15) {
                BTApplyTimeLayout(gShrinkAxis, gBTBaseTopY);
                gShrinkLastAppliedAxis = gShrinkAxis;
            }
            if (now - gMusicExpandLastLog > 0.8) {
                gMusicExpandLastLog = now;
                writeLog([NSString stringWithFormat:
                    @"[SHRINK] MUSIC-COMPACT geom=%@ cardTop=%.0f cardH=%.0f overlap=%.0f natBottom=%.0f → 碰撞避让 targetAxis=%.1f axis=%.1f baseAxis=%.0f",
                    geomSrc.length ? geomSrc : @"-",
                    cardTop, cardH, mcOverlap, mcNaturalBottom,
                    targetAxis, gShrinkAxis, gBTBaseAxis]);
            }
        } else if (hasCard) {
            gShrinkLastFound = now;
            CGFloat overlap = 0, naturalBottom = 0, labelTop = 0;
            targetAxis = BTShrinkComputeTargetAxis(cardTop, win, &overlap, &naturalBottom, &labelTop);
            gShrinkTargetAxis = targetAxis;

            // 跟手逼近：系数大、滞后极小；target 本身随卡片连续变化，故手感是连续排斥而非跳变
            double diff = targetAxis - gShrinkAxis;
            if (fabs(diff) < 0.25) {
                gShrinkAxis = targetAxis;
            } else {
                gShrinkAxis += diff * kBTFollowLerp;
            }

            // 仅在轴实际变化时重建字体/布局，静止时不空转渲染
            if (fabs(gShrinkAxis - gShrinkLastAppliedAxis) > 0.15) {
                BTApplyTimeLayout(gShrinkAxis, gBTBaseTopY);  // 顶部固定，只改 HGHT
                gShrinkLastAppliedAxis = gShrinkAxis;
            }

            // 诊断日志（0.5s 一条，且轴/卡片顶明显变化才写）：避免每帧刷屏把封面事件冲出日志缓冲
            static CGFloat sLastLogAxis = -999.0;
            static CGFloat sLastLogTop = -999.0;
            if (now - gShrinkLastTickLog > 0.5 &&
                (fabs(gShrinkAxis - sLastLogAxis) > 1.0 || fabs(cardTop - sLastLogTop) > 2.0)) {
                gShrinkLastTickLog = now;
                sLastLogAxis = gShrinkAxis;
                sLastLogTop = cardTop;
                writeLog([NSString stringWithFormat:
                    @"[SHRINK] card=%@ top=%.0f labelTop=%.0f naturalBottom=%.0f overlap=%.0f targetAxis=%.1f axis=%.1f baseAxis=%.0f minAxis=%.0f",
                    gShrinkCardClass ?: @"?", cardTop, labelTop, naturalBottom, overlap,
                    targetAxis, gShrinkAxis, gBTBaseAxis, gShrinkHeight]);
            }
        } else {
            // 卡片失效/消失：延迟 kBTRelaxDelay 后平滑回弹到基础拉长态，避免短暂消失抖动
            if (now - gShrinkLastFound > kBTRelaxDelay) {
                gShrinkTargetAxis = gBTBaseAxis;
                double diff = gBTBaseAxis - gShrinkAxis;
                if (fabs(diff) < 0.25) {
                    gShrinkAxis = gBTBaseAxis;
                    BTApplyTimeLayout(gShrinkAxis, gBTBaseTopY);
                    gShrinkLastAppliedAxis = gShrinkAxis;
                    BTShrinkStopLink();   // 已恢复，暂停省电；下次扫描到卡片再唤醒
                    return;
                }
                gShrinkAxis += diff * kBTRelaxLerp;
                if (fabs(gShrinkAxis - gShrinkLastAppliedAxis) > 0.15) {
                    BTApplyTimeLayout(gShrinkAxis, gBTBaseTopY);
                    gShrinkLastAppliedAxis = gShrinkAxis;
                }
            }
        }
    } @catch (NSException *e) {
        // 动画帧异常绝不能拖垮 SpringBoard：停掉动画并复位到基础态
        writeLog([NSString stringWithFormat:@"[SHRINK-ERR] tick: %@", e]);
        BTShrinkStopLink();
        gShrinkCardView = nil;
        gArtworkView = nil;
        gMusicCardView = nil;
        gArtworkBig = NO;
        gArtworkBaseW = 0.0;
        gArtworkBaseH = 0.0;
        gShrinkAxis = gBTBaseAxis;
        gShrinkTargetAxis = gBTBaseAxis;
        gShrinkLastAppliedAxis = -1.0;
        gAltWeightCur = 0.0;
        gTapCoverIntent = NO;
        BTApplyTimeLayout(gBTBaseAxis, gBTBaseTopY);
    }
}

static void BTShrinkStartAnim(void) {
    // 154：不能用 gShrinkAnimating 守卫直接 return。锁屏静置时系统会挂起 CADisplayLink
    // （link 对象仍在、gShrinkAnimating 仍为 YES），旧逻辑会跳过 paused=NO，导致只能靠 Poll
    // 兜底（受 0.5s 心跳阈值限制，实际约 2fps）驱动，几何 3 帧防抖累计可达 0.5s 以上，
    // 时间动画明显晚于封面展开（真机反馈“封面打开完时间才变小，有停顿”）。
    if (gShrinkLink) {
        gShrinkAnimating = YES;
        gShrinkLink.paused = NO;   // 已存在：无条件确保恢复（覆盖系统挂起/自身 paused 两种情况）
        return;
    }
    gShrinkAnimating = YES;
    gShrinkLink = [CADisplayLink displayLinkWithTarget:[BTShrinkDriver shared]
                                              selector:@selector(tick:)];
    [gShrinkLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    gShrinkLink.paused = NO;
}

// 154：用户点按音乐卡的最前置瞬间（significantUserInteractionBeganForItem）强制唤醒每帧驱动。
// 锁屏静置后 displayLink 可能被系统挂起，而 Poll 兜底受“心跳超 0.5s 才驱动一次”的反馈环限制实际
// 仅约 2fps，无法跟手；点击是低频事件，故无条件重建一个全新 link，触摸活跃期立即恢复 60fps，让几何
// 检测/时间形变与系统封面展开动画同步启动。重建只重置旧 HGHT 链的 gShrinkAnimating，不碰独立的
// gAltAnimating 形变状态机，动画中途连点反向也不会跳变。
static void BTShrinkKickLink(void) {
    // 175：时间1 开 Time1Compact 时也允许点击瞬间唤醒 60fps 几何驱动（Tick 仍分发到独立 LTAlt 引擎，不跑时间2 链）
    if (gTimeActive != 2 && !(gTimeActive == 1 && gTime1Compact)) return;
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    // 158：同一物理触摸会经 UIWindow/PLPlatter/interactionBegan 多个入口，50ms 内的重复 Kick 直接忽略，
    // 避免无谓 Stop/Start 重建 link 与重复日志；人手连点间隔通常 >100ms，不受影响。
    if (gLastKickAt > 0.0 && now - gLastKickAt < 0.05) return;
    gLastKickAt = now;
    // 点击是低频主动事件：无条件重建一个全新 displayLink，确保触摸活跃期以 60fps 回调。
    // 不能只看 gShrinkTickHeartbeat——Poll 兜底 BTShrinkTick(nil) 也会刷新它，会掩盖 link 被系统挂起；
    // 且 Poll 兜底因“刷新心跳→需再等 0.5s 才触发”的反馈环实际仅约 2fps，无法跟手。
    BOOL hadLink = (gShrinkLink != nil);
    CGFloat staleMs = (gShrinkTickHeartbeat > 0.0) ? (now - gShrinkTickHeartbeat) * 1000.0 : -1.0;
    BTShrinkStopLink();
    BTShrinkStartAnim();
    gShrinkTickHeartbeat = now;
    writeLog([NSString stringWithFormat:
        @"[ALT-KICK] 点击重建60fps驱动（旧link=%d，距上次tick %.0fms）", hadLink, staleMs]);
}

// 158：命中视图（或其祖先链）是否为 UIControl（播放/暂停/上一首/下一首/进度条/AirPlay 等）。
// 点这些控件只改变播放状态、不切换封面大小，不应触发“点击预判”，否则会误缩/误放时间。
// 注意沿 superview 祖先链向上：按钮是卡片子视图，点按钮时最深 hit 即按钮自身，可准确识别。
// 155/156：音乐卡触摸唤醒统一入口（PLPlatterView 精准路径 + UIWindow.sendEvent 底层兜底共用）。
// 同一物理触摸会先后经过 UIWindow.sendEvent 与 PLPlatterView.touchesBegan，用 100ms 去重，
// 避免重复重建 displayLink / 刷重复日志。
// 161：严格恢复 156 真机验证“无误触”的语义——本函数只唤醒 60fps link、刷新 gMusicInteractionAt
// （让几何状态机进入 1.2s 交互窗口、防抖 3→2 帧），绝不设置任何切换意图、绝不直接驱动时间动画。
// 时间切换只由 BTMusicGeomExpanded 读到的真实卡片高度形变权威决定（见 tick wantAlt 注释）。
static void BTShrinkSchedulePoll(void);   // 前向声明（定义在后面的 Poll 区）
static NSTimeInterval gMusicTouchKickAt = 0;

// 162：判断触摸点（window 坐标）是否落在“封面图可点区域”。
// 真机校准（iPhone13 逻辑 320×693，截图 960×2079@3x）：
//  · 小封面态 PLPlatterView 300×167@(10,420)，左侧缩略图实测 57×57@(25,445)（相对卡片 (15,25)）；
//    判定区取相对卡片 x[+10,+90]、y[+12,+94]（覆盖缩略图并留触摸容差），严格排除右侧歌名/艺术家
//    （x>+90）与底部进度条/播放按钮（y>+94）。
//  · 大封面态 PLPlatterView 300×137@(10,450)，封面大图在控制条上方溢出，实测 240×240@(40,192)，
//    即相对卡片 x[+30,+270]、y[-258,-18]；判定区取 x[+24,+276]、y[-266,-10]，控制条卡片本体不判。
// 形态由当前 gAltTarget 决定（0=大时间=小封面卡；1=compact=大封面卡），并用缓存 cardH 双保险。
// 返回 YES 时 outDir=+1 表示预期展开(ENTER 缩时间)，-1 表示预期收起(EXIT 恢复大时间)。
static BOOL BTTouchInCoverArea(CGFloat x, CGFloat y, NSInteger *outDir, NSString **outKind) {
    if (outDir) *outDir = 0;
    if (outKind) *outKind = @"-";
    CGRect r = gLastCardRect;
    if (r.size.width < 100.0 || r.size.height < 80.0) return NO;   // 卡片 rect 尚未缓存/异常
    CGFloat cl = CGRectGetMinX(r), ct = CGRectGetMinY(r);
    CGFloat cw = r.size.width, ch = r.size.height;
    BOOL bigShape = (ch <= 150.0);   // 大封面卡 h≈137/144；小封面卡 h≈160/167
    // 以 gAltTarget 为主、cardH 为辅：target=1 一定是大封面态；target=0 一定是小封面态。
    BOOL big = (gAltTarget == 1) || (bigShape && gAltTarget == 0 && ch < 150.0);
    if (big) {
        // 大封面：上方溢出的正方形大图（控制条卡片本体 y>=ct 不判，避开按钮/进度/歌词）
        CGFloat x0 = cl + cw * 0.08, x1 = cl + cw * 0.92;
        CGFloat y0 = ct - 266.0, y1 = ct - 10.0;
        if (x >= x0 && x <= x1 && y >= y0 && y <= y1) {
            if (outDir) *outDir = -1;   // 点大图 → 收起 → 时间恢复
            if (outKind) *outKind = @"bigArt";
            return YES;
        }
    } else {
        // 小封面：左侧缩略图方块（相对卡片左上的固定比例区，适配通知共存上移）
        CGFloat x0 = cl + 10.0, x1 = cl + 92.0;
        CGFloat y0 = ct + 12.0, y1 = ct + 96.0;
        if (x >= x0 && x <= x1 && y >= y0 && y <= y1) {
            if (outDir) *outDir = +1;   // 点缩略图 → 展开 → 时间缩小
            if (outKind) *outKind = @"smallArt";
            return YES;
        }
    }
    return NO;
}

static void BTMusicTouchNotify(NSString *src, UIView *hit, UITouch *touch) {
    if (gTimeActive != 2) {
        // 175：时间1 开 Time1Compact 时，触摸只用于零延迟唤醒 60fps 驱动（KickLink 内部 50ms 去重），
        // 绝不跑时间2 专属的封面坐标预判（BTTouchInCoverArea/gTapCoverIntent 依赖 gAltTarget，时间1 不可用）；
        // 时间1 的 compact 切换只由 LTAltTick 读真实卡片几何权威决定，故无 158/160/161 误触回弹风险。
        if (gTimeActive == 1 && gTime1Compact) BTShrinkKickLink();
        return;
    }
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (gMusicTouchKickAt > 0.0 && now - gMusicTouchKickAt < 0.10) return;
    gMusicTouchKickAt = now;
    gMusicInteractionAt = now;   // 与 interactionBegan 共用点击窗口/诊断时钟

    // 162：封面区域坐标判定（零延迟预判）。坐标统一换算到“主卡缓存 window”坐标系（与 gLastCardRect 一致）；
    // 若触摸 hit 所在 window 与主卡 window 不同（远程场景可能落在独立 window），用 convertPoint 跨 window 转换。
    CGPoint loc = CGPointZero;
    UIWindow *touchWin = hit.window;
    if (touch && touchWin) {
        loc = [touch locationInView:touchWin];
        if (gLastCardWin && gLastCardWin != touchWin) {
            loc = [touchWin convertPoint:loc toView:gLastCardWin];
        }
    }
    NSString *coverKind = @"-";
    NSInteger coverDir = 0;
    BOOL inCover = (loc.x >= 0.0 && loc.y >= 0.0) && BTTouchInCoverArea(loc.x, loc.y, &coverDir, &coverKind);

    // 诊断：每次音乐卡触摸都记录坐标/卡片矩形/是否命中封面区（162 校准用，限频 0.1s 已由去重保证）
    CGRect cr = gLastCardRect;
    writeLog([NSString stringWithFormat:
        @"[MUSIC-TOUCH] %@ hit=%@ target=%ld loc=(%.0f,%.0f) card={%.0f,%.0f,%.0f,%.0f} cover=%d(%@ dir=%ld)",
        src, NSStringFromClass(hit.class) ?: @"-", (long)gAltTarget,
        loc.x, loc.y, cr.origin.x, cr.origin.y, cr.size.width, cr.size.height,
        inCover, coverKind, (long)coverDir]);

    // 命中封面区域：武装预判，下一帧 tick 立即按方向启动时间动画（0ms，不等 cardH）。
    // 几何状态机随后用真实 cardH 形变权威确认；若 0.5s 内卡片无任何形变（坐标误判/系统未切换），
    // tick 会平滑撤销预判。点按钮/进度/空白坐标不在封面区，inCover=NO，绝不武装（根治 158 误触）。
    if (inCover) {
        gTapCoverIntent = YES;
        gTapCoverDir = coverDir;
        gTapCoverAt = now;
        gTapCoverX = loc.x;
        gTapCoverY = loc.y;
        gTapBaseH = (gLastCardRect.size.height > 0.0) ? gLastCardRect.size.height : 0.0;
    } else {
        // 非封面区触摸：清掉可能残留的预判（点按钮不应继续之前的预判）
        gTapCoverIntent = NO;
        gTapCoverDir = 0;
    }

    BTShrinkKickLink();
    BTShrinkSchedulePoll();
}

// v39：主动枚举进程内 MRU 媒体控制器实例，读取 layout/showArtworkView。
// 这些 VC 作为子 VC 存在于 SpringBoard（CSMediaControlsViewController 持有 _mediaRemoteViewController），
// 即使其视图是远程场景黑盒，VC 对象本身仍在本进程，KVC/方法调用可直接读到真实布局状态。
// 用递归遍历所有 window 的 rootViewController.childViewControllers，避免依赖固定类名/层级。
static void BTEnumMRUControllers(UIViewController *vc, NSMutableArray *out) {
    if (!vc) return;
    @try {
        NSString *cn = NSStringFromClass(vc.class) ?: @"";
        if ([cn containsString:@"MRUNowPlayingViewController"] ||
            [cn containsString:@"MRUCoverSheetViewController"] ||
            [cn containsString:@"MRUActivityNowPlayingViewController"]) {
            [out addObject:vc];
        }
    } @catch (__unused NSException *e) {}
    for (UIViewController *child in vc.childViewControllers) {
        BTEnumMRUControllers(child, out);
    }
}

static void BTPollMRUState(NSTimeInterval now) {
    @try {
        // 一次性枚举相关类的全部方法（真机校准用，30s 节流）。不依赖实例存在——远程渲染场景下
        // MRU 控制器可能不在 SpringBoard 进程，但类方法清单仍可从运行时拿到，用于下次校准。
        if (now - gMRUEnumDumpAt > 30.0) {
            gMRUEnumDumpAt = now;
            for (NSString *clsName in @[@"MRUNowPlayingViewController",
                                       @"MRUCoverSheetViewController",
                                       @"CSRemoteContentInlineManager",
                                       @"CSMainPageContentViewController",
                                       @"CSCoverSheetViewController"]) {
                Class cls = NSClassFromString(clsName);
                if (!cls) continue;
                unsigned int mcount = 0;
                Method *methods = class_copyMethodList(cls, &mcount);
                NSMutableArray *names = [NSMutableArray array];
                for (unsigned int i = 0; i < mcount; i++) {
                    SEL sel = method_getName(methods[i]);
                    NSString *n = NSStringFromSelector(sel);
                    if ([n.lowercaseString containsString:@"layout"] ||
                        [n.lowercaseString containsString:@"artwork"] ||
                        [n.lowercaseString containsString:@"expand"] ||
                        [n.lowercaseString containsString:@"inline"] ||
                        [n.lowercaseString containsString:@"modalremote"] ||
                        [n.lowercaseString containsString:@"longlook"] ||
                        [n.lowercaseString containsString:@"media"]) {
                        [names addObject:n];
                    }
                }
                free(methods);
                if (names.count) {
                    writeLog([NSString stringWithFormat:@"[MRU-ENUM] %@: %@",
                              clsName, [names sortedArrayUsingSelector:@selector(compare:)]]);
                }
            }
        }

        NSMutableArray *found = [NSMutableArray array];
        for (UIWindow *w in BTAllWindows()) {
            if (!w || w.hidden || w.alpha <= 0.05) continue;
            BTEnumMRUControllers(w.rootViewController, found);
        }
        if (found.count == 0) return;
        for (UIViewController *vc in found) {
            NSString *cn = NSStringFromClass(vc.class) ?: @"";
            // MRUNowPlayingViewController：layout(long long) + showArtworkView(BOOL)
            if ([cn containsString:@"MRUNowPlayingViewController"] ||
                [cn containsString:@"MRUActivityNowPlayingViewController"]) {
                if ([vc respondsToSelector:@selector(layout)]) {
                    long long lay = 0;
                    NSMethodSignature *sig = [vc methodSignatureForSelector:@selector(layout)];
                    if (sig && strcmp(sig.methodReturnType, @encode(long long)) == 0) {
                        NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
                        [inv setTarget:vc]; [inv setSelector:@selector(layout)];
                        [inv invoke]; [inv getReturnValue:&lay];
                    } else {
                        // 兜底 KVC
                        id v = [vc valueForKey:@"layout"];
                        if ([v respondsToSelector:@selector(longLongValue)]) lay = [v longLongValue];
                    }
                    if (lay != gMRUNowPlayingLayout) {
                        if (gMRUCompactLayout == LLONG_MIN) gMRUCompactLayout = lay;  // 首个值作为紧凑基线
                        gMRUNowPlayingLayout = lay;
                        gMRUNowPlayingLayoutAt = now;
                        writeLog([NSString stringWithFormat:@"[MRU-STATE] NowPlaying layout=%lld (compactBase=%lld) cls=%@",
                                 lay, gMRUCompactLayout, cn]);
                    } else if (gMRUNowPlayingLayoutAt == 0) {
                        gMRUNowPlayingLayoutAt = now;
                    }
                }
                if ([vc respondsToSelector:@selector(showArtworkView)]) {
                    BOOL show = NO;
                    NSMethodSignature *sig = [vc methodSignatureForSelector:@selector(showArtworkView)];
                    if (sig && strcmp(sig.methodReturnType, @encode(BOOL)) == 0) {
                        NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
                        [inv setTarget:vc]; [inv setSelector:@selector(showArtworkView)];
                        [inv invoke]; [inv getReturnValue:&show];
                    } else {
                        id v = [vc valueForKey:@"showArtworkView"];
                        if ([v respondsToSelector:@selector(boolValue)]) show = [v boolValue];
                    }
                    if (show != gMRUShowArtwork) {
                        gMRUShowArtwork = show;
                        gMRUShowArtworkAt = now;
                        writeLog([NSString stringWithFormat:@"[MRU-STATE] showArtworkView=%d cls=%@", show, cn]);
                    }
                }
            }
            // MRUCoverSheetViewController：layout(long long)
            if ([cn containsString:@"MRUCoverSheetViewController"]) {
                if ([vc respondsToSelector:@selector(layout)]) {
                    long long lay = 0;
                    NSMethodSignature *sig = [vc methodSignatureForSelector:@selector(layout)];
                    if (sig && strcmp(sig.methodReturnType, @encode(long long)) == 0) {
                        NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
                        [inv setTarget:vc]; [inv setSelector:@selector(layout)];
                        [inv invoke]; [inv getReturnValue:&lay];
                    } else {
                        id v = [vc valueForKey:@"layout"];
                        if ([v respondsToSelector:@selector(longLongValue)]) lay = [v longLongValue];
                    }
                    if (lay != gMRUCoverLayout) {
                        if (gMRUCoverCompactLayout == LLONG_MIN) gMRUCoverCompactLayout = lay;
                        gMRUCoverLayout = lay;
                        gMRUCoverLayoutAt = now;
                        writeLog([NSString stringWithFormat:@"[MRU-STATE] CoverSheet layout=%lld (compactBase=%lld) cls=%@",
                                 lay, gMRUCoverCompactLayout, cn]);
                    }
                }
            }
        }
    } @catch (NSException *e) {
        writeLog([NSString stringWithFormat:@"[MRU-ERR] poll: %@", e]);
    }
}

// 轮询入口（gTimer 每 0.12s tick 调用 + 通知布局 hook 回调；内部 0.08s 节流）。
// 职责：低频全树扫描，更新“最靠上卡片”的弱引用缓存并唤醒 displayLink；
// 真正的连续映射与每帧跟手渲染在 BTShrinkTick 里读缓存卡片的实时 frame 完成。
static void BTShrinkPoll(void) {
    // 碰撞回缩（通知/音乐挤压）只属于时间2（axs66 可变字体大时间）；175：时间1 开 Time1Compact 时也扫描卡片
    // 供 LTAlt 遮挡判定；时间1关开关/关闭时立即停掉每帧动画
    if (gTimeActive != 2 && !(gTimeActive == 1 && gTime1Compact)) { BTShrinkStopLink(); return; }
    if (!gShrinkEnabled || gLTNativeEditActive || !gLockVisible || !gContainer) return;
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (now - gShrinkLastPoll < kBTFindThrottle) return;
    gShrinkLastPoll = now;

    @try {
        // 优先扫时间容器所在的锁屏窗口（通知/音乐卡片与大时间同窗口），兜底 keyWindow
        UIWindow *win = gContainer.window ?: BTFindKeyWindow();
        if (!win) return;
        CGFloat top = CGFLOAT_MAX;
        NSString *foundClass = nil;
        UIView *foundCard = nil;
        BOOL found = BTShrinkScanView(win, win, &top, &foundClass, &foundCard);

        // 扫描“放大的音乐封面” + 紧凑态卡片封面锁定：遍历所有 scene window，
        // 但严格跳过隐藏 window 与噪声 window（壁纸/主屏/控制中心/状态栏/键盘/切换器等）。
        // 为什么不再只扫 gContainer.window：真机锁屏音乐封面 MRUArtworkView 通常在 SBCoverSheetWindow，
        // 但不排除系统把音乐控件放在独立媒体 window；全 window 遍历 + 多重过滤可同时覆盖两种归属。
        // v28 事故根因是“无差别超大 UIImageView 兜底 + 无 window 黑名单”，并非遍历本身；
        // 现有防护：window 黑名单、视图噪声类、噪声祖先、fillsWindow 铺满排除、近方形、强类名/媒体容器，
        // 壁纸窗口 _SBWallpaperSecureWindow 会被黑名单直接跳过，绝不可能再被误判成封面。
        UIView *bigArt = nil;
        UIWindow *bigArtWin = nil;
        NSString *bigArtClass = nil;
        CGFloat artW = 0, artH = 0;
        NSMutableArray *cands = [NSMutableArray array];
        NSMutableArray *bigShapes = [NSMutableArray array];
        NSMutableArray *scanWins = [NSMutableArray array];
        BOOL artBig = NO;

        // v36 层①：全 window 扫描全屏模态（CSFullscreenNotificationView/CSModalView）。
        // 不依赖 gContainer.window 单窗口，也不依赖远程场景内不可见的封面 UIImageView。
        UIView *fsView = nil; UIWindow *fsWin = nil; NSString *fsClass = nil;
        for (UIWindow *fw in BTAllWindows()) {
            if (BTShrinkScanFullscreenModal(fw, &fsView, &fsWin, &fsClass)) break;
        }
        if (fsView) {
            gFullscreenModalView = fsView;
            gFullscreenModalWin = fsWin;
            gFullscreenModalClass = fsClass;
            gFullscreenModalLastSeen = now;
            gFullscreenLostAt = 0;
            gShrinkLastFound = now;
            BTShrinkStartAnim();
            if (now - gFullscreenLastLog > 1.0) {
                gFullscreenLastLog = now;
                CGRect fr = [fsView convertRect:fsView.bounds toView:fsWin];
                writeLog([NSString stringWithFormat:@"[FULLSCREEN-MODAL] hit=%@ %.0fx%.0f@(%.0f,%.0f) win=%@",
                          fsClass, fr.size.width, fr.size.height, fr.origin.x, fr.origin.y,
                          NSStringFromClass(fsWin.class) ?: @"?"]);
            }
        } else if (gFullscreenModalView) {
            // 本轮没扫到：可能是转场/远程场景重建的短暂空窗，也可能是真退出。
            // 不立即清，记录首次丢失时间，由 tick 用宽限窗口判定；视图已脱离窗口则直接标记。
            if (gFullscreenModalView.window == nil) {
                gFullscreenModalView = nil;
                gFullscreenModalWin = nil;
                gFullscreenModalClass = nil;
                gFullscreenLostAt = now;
            } else if (gFullscreenLostAt == 0) {
                gFullscreenLostAt = now;
            }
        }

        // 主路径：先在“音乐卡片”内锁定封面（紧凑小封面也锁），供 tick 持续跟踪放大。
        // 这样不依赖封面“已经变大”才被发现：紧凑态记住它的引用与基准尺寸，点放大后同一 view 变大即可识别。
        UIView *lockArt = nil; NSString *lockClass = nil;
        CGFloat lockW = 0, lockH = 0; UIView *lockCard = nil; UIWindow *lockWin = nil;

        for (UIWindow *w in BTAllWindows()) {
            if (!w || w.hidden || w.alpha <= 0.05 || !w.rootViewController.view) continue;
            NSString *wcn = NSStringFromClass(w.class) ?: @"";
            if (BTIsNoiseWindowClass(wcn)) continue;
            [scanWins addObject:wcn];
            BOOL isLockWin = (w == gContainer.window);

            // ① 已放大的封面（大几何 + 强类名/媒体容器/锁屏几何兜底）
            UIView *candView = nil; NSString *candClass = nil; CGFloat cw = 0, ch = 0;
            NSMutableArray *c = [NSMutableArray array];
            NSMutableArray *sh = [NSMutableArray array];
            BOOL hit = BTShrinkScanArtwork(w, w, NO, &candView, &candClass, &cw, &ch, c, sh);
            [cands addObjectsFromArray:c];
            [bigShapes addObjectsFromArray:sh];
            if (hit && candView) {
                // 优先锁屏 window 的命中；同优先级取面积最大；非锁屏 window 仅在锁屏无命中时兜底
                NSInteger oldPri = (bigArtWin == gContainer.window) ? 2 : 1;
                NSInteger newPri = isLockWin ? 2 : 1;
                if (!artBig || newPri > oldPri ||
                    (newPri == oldPri && cw * ch > artW * artH)) {
                    artBig = YES; bigArt = candView; bigArtWin = w;
                    bigArtClass = candClass; artW = cw; artH = ch;
                }
            }

            // ② 紧凑态卡片内小封面锁定（真机 MRUArtworkView 约 60pt 也锁），供 tick 跟踪放大
            UIView *la = nil; NSString *lc = nil; CGFloat lw = 0, lh = 0; UIView *lcard = nil;
            BTShrinkLockArtworkInCard(w, &la, &lc, &lw, &lh, &lcard);
            if (la) {
                NSInteger oldPri = (lockWin == gContainer.window) ? 2 : 1;
                NSInteger newPri = isLockWin ? 2 : 1;
                if (!lockArt || newPri > oldPri ||
                    (newPri == oldPri && lw * lh > lockW * lockH)) {
                    lockArt = la; lockClass = lc; lockW = lw; lockH = lh;
                    lockCard = lcard; lockWin = w;
                }
            }
        }

        if (found && foundCard) {
            gShrinkCardView = foundCard;
            gShrinkCardWin = win;
            gShrinkCardClass = foundClass;
            gShrinkCardTop = top;
            gShrinkLastFound = now;
            BTShrinkStartAnim();   // 唤醒每帧驱动（已在跑则无操作）
            // 扫描详情节流日志（每 2s 最多一条），便于真机确认检测到的卡片类型/顶部
            if (now - gShrinkLastScanLog > 2.0) {
                gShrinkLastScanLog = now;
                writeLog([NSString stringWithFormat:@"[SHRINK-SCAN] hit=%@ top=%.0f", foundClass ?: @"?", top]);
            }
        } else {
            // 当前视图树无卡片：清缓存，tick 会在延迟后平滑恢复（不清 gShrinkLastFound，由 tick 计时）
            gShrinkCardView = nil;
            gShrinkCardWin = nil;
        }

        // 封面缓存 + 诊断：① 全窗口大封面兜底命中优先；② 否则用音乐卡片内锁定的封面（紧凑态也跟踪）
        if (artBig && bigArt) {
            gArtworkView = bigArt;
            gArtworkWin = bigArtWin;   // 修复：必须用封面实际所在 window，而非外层锁屏 win
            gArtworkClass = bigArtClass;
            gArtworkW = artW; gArtworkH = artH;
            gArtworkBig = YES;
            gShrinkLastFound = now;
            BTShrinkStartAnim();
            // 进入放大态边沿：立即 dump 该 window 完整视图树（限频），主日志 + 独立诊断文件各一份
            if (!gArtworkWasBig) {
                gArtworkWasBig = YES;
                if (now - gArtworkLastDump > 1.0) {
                    gArtworkLastDump = now;
                    NSString *tree = BTDumpViewTree(bigArtWin, 500, 8000);
                    NSString *ev = [NSString stringWithFormat:
                        @"[ARTWORK-EVENT] EXPAND cls=%@ %.0fx%.0f win=%@%@ card=%@ base=%.0fx%.0f wins=[%@] tree=%@",
                        bigArtClass ?: @"?", artW, artH,
                        NSStringFromClass(bigArtWin.class),
                        bigArtWin.isKeyWindow ? @"(key)" : @"",
                        NSStringFromClass(gMusicCardView.class) ?: @"-",
                        gArtworkBaseW, gArtworkBaseH,
                        BTAllWindowsOverview(), tree];
                    writeLog(ev);
                    writeArtworkLog(ev);
                }
            }
        } else {
            // 本轮没扫到“已变大”的封面：优先保留正在跟踪的封面引用（放大动画中/短暂隐藏也不丢）
            BOOL keepTrack = (gArtworkView && gArtworkView.window);
            if (!keepTrack && lockArt) {
                // 缓存失效但音乐卡片内有封面：锁定它（紧凑态），记录基准尺寸，交给 tick 持续跟踪
                gArtworkView = lockArt;
                gArtworkWin = lockWin ?: win;   // 封面实际所在 window（可能是独立媒体 window）
                gArtworkClass = lockClass;
                gMusicCardView = lockCard;
                gArtworkW = lockW; gArtworkH = lockH;
                // 基准只接受紧凑封面（v35 放宽到 ≤180pt，与卡片容器内锁定区间一致；真机 MRUArtworkView 约 60pt），
                // 避免把放大中途误当基准
                if (gArtworkBaseW <= 0.0 || (lockW >= 30.0 && lockW <= 180.0)) {
                    gArtworkBaseW = lockW; gArtworkBaseH = lockH;
                }
                gArtworkBig = NO;
                BTShrinkStartAnim();
            } else if (keepTrack) {
                // 同一封面持续跟踪：刷新视觉尺寸；仅当回落到紧凑范围(≤180)才更新基准（自适应不同封面/机型）
                BTVisualSizeInWindow(gArtworkView, gArtworkWin, &gArtworkW, &gArtworkH);
                if (gArtworkW >= 30.0 && gArtworkW <= 180.0 &&
                    gArtworkH >= 30.0 && gArtworkH <= 180.0) {
                    gArtworkBaseW = gArtworkW;
                    gArtworkBaseH = gArtworkH;
                }
            } else if (gArtworkView) {
                // 既无有效跟踪封面、卡片内也没有：彻底清理
                gArtworkView = nil;
                gArtworkWin = nil;
                gArtworkClass = nil;
                gMusicCardView = nil;
                gArtworkBig = NO;
                gArtworkBaseW = 0.0;
                gArtworkBaseH = 0.0;
            }
            if (gArtworkWasBig) {
                gArtworkWasBig = NO;
                writeLog(@"[ARTWORK-EVENT] COLLAPSE（封面缩回/消失，时间恢复连续映射）");
                writeArtworkLog(@"[ARTWORK-EVENT] COLLAPSE（封面缩回/消失）");
            }
        }

        // 锁屏媒体结构快照（0.5s 节流）：媒体摘要或顶层结构签名变化时写独立诊断文件。
        // 即使封面没被命中、甚至类名不在关键词表，只要锁屏出现音乐卡/封面（紧凑或放大），
        // artwork.log 就能留下真实类名/层级/完整视图树。
        if (win && now - gArtworkLastSnap > 0.5) {
            gArtworkLastSnap = now;
            NSString *mediaSig = BTDumpMediaViews(win);
            NSString *structSig = BTLockStructureSig(win);
            if (![mediaSig isEqualToString:gArtworkLastMediaSig] ||
                ![structSig isEqualToString:gArtworkLastStructSig]) {
                gArtworkLastMediaSig = mediaSig;
                gArtworkLastStructSig = structSig;
                // v35：整窗树缩短到 2200 字符（只保留顶层上下文），卡片内部结构改由 CARD-TREE 专项 dump，
                // 避免 6000 字符被背景/时间/通知列表占满、恰好截断在 NCNotificationListCell 层看不到封面。
                NSString *snap = [NSString stringWithFormat:
                    @"[MEDIA-SNAP] win=%@ key=%d media=[%@] struct=[%@] tree=%@",
                    NSStringFromClass(win.class), win.isKeyWindow,
                    mediaSig.length ? mediaSig : @"（无媒体视图）",
                    structSig,
                    BTDumpViewTree(win, 200, 2200)];
                writeArtworkLog(snap);
                // 卡片子树专项 dump（含封面类名/尺寸/祖先链/身份 KVC），仅在结构变化时写，避免刷屏
                NSString *cardTree = BTDumpCardSubtrees(win, 4);
                if (cardTree.length) {
                    writeArtworkLog([NSString stringWithFormat:@"[CARD-TREE] win=%@%@",
                                     NSStringFromClass(win.class), cardTree]);
                }
            }
        }

        // 封面诊断日志（每 2s 一条，无条件）：大封面命中 + 卡片锁定封面/基准 + 候选 + 媒体摘要 + 大形状 + 全图片视图
        if (now - gArtworkLastLog > 2.0) {
            gArtworkLastLog = now;
            NSString *scanWinDesc = scanWins.count ? [scanWins componentsJoinedByString:@","] : @"(无)";
            // v35：汇总所有非噪声 window 内的近方形 UIImageView（不要求已认定为封面），定位真实封面类名/window
            NSMutableArray<NSString *> *imgAll = [NSMutableArray array];
            for (UIWindow *iw in BTAllWindows()) {
                if (!iw || iw.hidden || iw.alpha <= 0.05 || !iw.rootViewController.view) continue;
                if (BTIsNoiseWindowClass(NSStringFromClass(iw.class) ?: @"")) continue;
                NSString *isig = BTCollectImageShapes(iw);
                if (isig.length) [imgAll addObject:isig];
            }
            NSString *imgDesc = imgAll.count ? [imgAll componentsJoinedByString:@" || "] : @"";
            NSString *scanLine = [NSString stringWithFormat:
                @"[ARTWORK-SCAN] big=%d hit=%@ %.0fx%.0f hitWin=%@ rootWin=%@ scan=[%@] | lock=%@ %.0fx%.0f lockWin=%@ base=%.0fx%.0f card=%@ | candidates=[%@] | media=[%@] | bigShapes=[%@] | imgs=[%@]",
                artBig, bigArtClass ?: @"-", artW, artH,
                bigArtWin ? NSStringFromClass(bigArtWin.class) : @"-",
                win ? NSStringFromClass(win.class) : @"-",
                scanWinDesc,
                lockClass ?: @"-(无卡片封面)", lockW, lockH,
                lockWin ? NSStringFromClass(lockWin.class) : @"-",
                gArtworkBaseW, gArtworkBaseH,
                lockCard ? NSStringFromClass(lockCard.class) : @"-",
                cands.count ? [cands componentsJoinedByString:@" | "] : @"",
                gArtworkLastMediaSig.length ? gArtworkLastMediaSig : @"",
                bigShapes.count ? [bigShapes componentsJoinedByString:@" | "] : @"",
                imgDesc];
            // 周期扫描只写主日志（面板“运行日志”区取末尾 40000 字节，含 imgs）；
            // 不写 artwork.log——该文件有 512K 轮转，高频长行只会把 CARD-TREE/EXPAND 等关键事件冲掉。
            writeLog(scanLine);
        }

        // v37：音乐大内容宿主扫描 + 音乐结构专项 dump（仅在已确认音乐 item 存在时，避免无谓遍历）。
        // 大内容宿主供 tick 几何触发；结构 dump 限频 1s，专门补“远程封面宿主看不到”的诊断盲区。
        if (gMusicItemPresent && win) {
            NSInteger nTotal = 0, nNormal = 0;
            BTCountNotificationCoexist(win, &nTotal, &nNormal);
            gNotifCellTotal = nTotal;
            gNotifNormalCount = nNormal;
            gNotifCoexist = (nNormal >= 1 || nTotal >= 2);
            gNotifCoexistAt = now;
            BTScanMusicBigContent(win, now);
            if (now - gMusicStructDumpAt > 1.0) {
                gMusicStructDumpAt = now;
                NSString *tree = BTDumpMusicStructure(win);
                writeLog([NSString stringWithFormat:@"[MUSIC-TREE] win=%@ %@",
                          NSStringFromClass(win.class) ?: @"?", tree]);
            }
        }

        // v39：无论是否已确认 music item，都主动枚举 MRU 控制器（音乐可能刚出现、addItem 尚未触发）
        BTPollMRUState(now);

        // v38 兜底：锁屏静置/息屏时系统会暂停 CADisplayLink（真机 BigTime(9).log：02:35:57 后
        // tick 静默 106s、axis 冻结在 100，而 Poll 的 NSTimer 仍每 0.08s 扫描）。
        // 若 tick 心跳超过 0.5s 未更新，说明 display link 被暂停/停止，由 Poll 直接驱动一次
        // 决策+应用（Poll 约 8~12fps，kBTFollowLerp=0.55 下 3~4 次即收敛），保证大封面/小封面切换不冻结。
        // 条件用 gShrinkLastFound 宽限窗口（而非 gShrinkCardView 非空）：卡片刚消失的 kBTRelaxDelay
        // 内缓存会被 Poll 清空，但 tick 的 else 分支仍需驱动平滑回弹，故在“最近见过卡片”的 1.0s 内都兜底；
        // 完全无卡片（从未出现/已回弹停止）时不兜底，避免空转重建字体。
        if (gShrinkLastFound > 0 && now - gShrinkTickHeartbeat > 0.5 &&
            now - gShrinkLastFound < 1.0) {
            BTShrinkTick(nil);
        }
    } @catch (NSException *e) {
        // 视图树遍历异常绝不影响锁屏主流程：记录并保持当前状态，下轮再试
        writeLog([NSString stringWithFormat:@"[SHRINK-ERR] poll: %@", e]);
    }
}

// 通知布局 hook 回调：只做轻量调度（节流由 Poll 内部保证）
static void BTShrinkSchedulePoll(void) {
    dispatch_async(dispatch_get_main_queue(), ^{ BTShrinkPoll(); });
}

// 锁屏消失/解锁：停止动画并复位，下次出现重新检测
static void BTShrinkReset(void) {
    BTShrinkStopLink();
    gShrinkCardView = nil;
    gShrinkCardWin = nil;
    gShrinkCardClass = nil;
    gShrinkCardTop = CGFLOAT_MAX;
    gArtworkView = nil;
    gArtworkWin = nil;
    gMusicCardView = nil;
    gArtworkClass = nil;
    gArtworkBig = NO;
    gArtworkWasBig = NO;
    gArtworkW = 0; gArtworkH = 0;
    gArtworkBaseW = 0; gArtworkBaseH = 0;
    gArtworkLastMediaSig = nil;
    gArtworkLastStructSig = nil;
    gArtworkLastSnap = 0;
    // v36 全屏模态/音乐 item 状态一并复位（解锁/锁屏消失时）
    gFullscreenModalView = nil;
    gFullscreenModalWin = nil;
    gFullscreenModalClass = nil;
    gFullscreenModalLastSeen = 0;
    gFullscreenLostAt = 0;
    gMusicModalRequestAt = 0;
    gMusicModalArmed = NO;
    gMusicNowPlayingAt = 0;
    gMediaControlsShowing = NO;
    gMediaControlsAt = 0;
    // v37 音乐展开多信号状态一并复位
    gMusicLongLookShowing = NO; gMusicLongLookAt = 0;
    gMusicSupplementaryShowing = NO; gMusicSupplementaryAt = 0;
    gMusicAdjunctVisible = NO; gMusicAdjunctAt = 0;
    gMusicActivityMode = -1; gMusicActivityModeAt = 0;
    gMusicMediaLayout = -1; gMusicMediaLayoutAt = 0;
    gMusicInteractionAt = 0;
    gMusicExpandLastLog = 0; gMusicStructDumpAt = 0;
    gMusicBigContentView = nil; gMusicBigContentW = 0; gMusicBigContentH = 0; gMusicBigContentAt = 0;
    // v39 MRU/上层状态复位（保留 compact 基线，避免下次重新把首个值误判为展开）
    gMRUNowPlayingLayout = LLONG_MIN; gMRUNowPlayingLayoutAt = 0;
    gMRUShowArtwork = NO; gMRUShowArtworkAt = 0;
    gMRUCoverLayout = LLONG_MIN; gMRUCoverLayoutAt = 0;
    gMRUArtworkTapAt = 0;
    gMRUExpandedContent = NO; gMRUExpandedContentAt = 0;
    gInlineRemoteVisible = NO; gInlineRemoteAt = 0;
    gModalRemoteContent = NO; gModalRemoteAt = 0;
    gMainPageLongLook = NO; gMainPageLongLookAt = 0;
    gMainPageMediaShowing = NO; gMainPageMediaAt = 0;
    gMusicCoverExpanded = NO; gMusicCoverExpandedAt = 0; gMusicCoverCollapsedAt = 0;
    // v39 几何二态状态机复位（锁屏消失/解锁时）
    gMusicGeomExpanded = NO; gMusicGeomCandidate = NO; gMusicGeomCandidateFrames = 0;
    gMusicGeomLastTop = -1.0; gMusicGeomLastH = 0.0;
    gShrinkAxis = gBTBaseAxis;
    gShrinkTargetAxis = gBTBaseAxis;
    gShrinkLastAppliedAxis = -1.0;
    gShrinkLastFound = 0;
    // 大封面→时间1 缩小动画一并复位（锁屏消失/解锁、切到时间1/关闭时）
    BTAltReset();
}

// ===================== 样式应用（必须主线程） =====================

// ===================== 189：原生锁屏编辑联动（iOS 26 式时间外框把手直拖拉长 + 原生字重/颜色） =====================
// 参考 LiquidGlazeClock.dylib 逐指令逆向实证：
// - LG 的“时间外框”是 reticle（CAShapeLayer）：字形外接框向外扩 9pt（CGRectInset(box,-9,-9)）、圆角 18、线宽 2、白色半透明描边、透明填充。
// - LG 的“把手”是 handle（32x32 子视图），放在外框右下角附近，内部画四分之一圆弧 CAShapeLayer：
//   bezierPath moveTo(7,25) addCurveToPoint(25,7) cp1(19,25) cp2(25,19)、lineWidth=9、kCALineCapRound、白色描边 + 阴影。
// - LG 的拖长手势 windowPan（maximumNumberOfTouches=1）只在 handle 外扩区域命中时触发，
//   resize: 公式为 newHeight = initialHeight + dy（向下拉长、向上缩短）。
// 与 LG 的差异（按用户要求）：去掉双击 toggleEditing: 与自制面板，原生锁屏编辑界面一出现就自动显示外框与把手。
// 实现：用独立高层 overlay UIWindow，重写 hitTest:withEvent: 使【只有把手命中区返回非 nil，其余一律返回 nil 穿透】。
// 因此把手拖动 100% 被我们的 pan 捕获（不再受 SBCoverSheetWindow/ControlCenter/跨 window convert 错位影响），
// 而原生字重滑杆、颜色面板、完成按钮的全部触摸照常穿透给下层原生编辑器；且不调 makeKeyAndVisible，绝不抢 key window。
static CGFloat    gLTNativeWeightOverride = -1.0;
static UIColor   *gLTNativeColorOverride  = nil;
static NSTimeInterval gLTNativeEditUntil  = 0.0;
static NSTimeInterval gLTLastStyleSignalAt = 0.0;
static NSTimeInterval gLTLastEditorSeenAt = 0.0;
static NSTimeInterval gLTPanUntil         = 0.0;
static BOOL       gLTPanActive            = NO;
static CGFloat    gLTPanStartAxis         = 450.0;
static BOOL       gLTNativeFeatureEnabled = YES;
static NSTimeInterval gLTLastFeaturePrefsAt = 0.0;
static BOOL       gLTNativeHooksInstalled  = NO;
static NSInteger  gLTNativeTickCounter     = 0;
static NSTimeInterval gLTLastTickAt        = 0.0;
static NSTimeInterval gLTLastWeightPollAt  = 0.0;
static NSTimeInterval gLTLastOverlayLevelAt = 0.0;
static dispatch_source_t gLTNativeTimer    = NULL;
static __weak id  gLTLastProminentDC       = nil;
static __weak id  gLTNativeTimeViewCache   = nil;
static SEL sSelFontWeight = NULL;
static SEL sSelFont = NULL;
static SEL sSelColor = NULL;
static SEL sSelTextColor = NULL;
static SEL sSelTitleStyleCfg = NULL;

static void startTimerIfNeeded(void);
static void LTEnterNativeEditSession(NSString *reason);
static void LTExitNativeEditSession(NSString *reason);
static void LTNativeEditTick(void);
static void LTRectOverlayHide(void);
static void LTRectOverlaySync(BOOL updateLevel);
static void applyStyles(void);
static BOOL LTTimeBoxEditStateActive(BOOL includePanels);
static void LTUpdateCardPreviews(void);
static void LTRestoreCardPreviews(void);
static void LTRestoreCardFadedViews(void);
static CGFloat gLTEditEntryAxis = -1.0;
static BOOL gLTExitIsCancel = NO;
static NSTimeInterval gLTManualExitUntil = 0.0;

static BOOL LTNativeFeatureOn(void) {
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if (now - gLTLastFeaturePrefsAt < 0.5) return gLTNativeFeatureEnabled;
    gLTLastFeaturePrefsAt = now;
    @try {
        gLTNativeFeatureEnabled = (readInt(loadPrefs(), @"NativeEditStretch", 1) != 0);
    } @catch (__unused NSException *e) { gLTNativeFeatureEnabled = YES; }
    return gLTNativeFeatureEnabled;
}

static BOOL LTClassObjMatches(Class cls, BOOL isEditorPicker, BOOL isStrictFontPanel) {
    Class c = cls;
    int depth = 0;
    while (c && depth++ < 12) {
        const char *cn = class_getName(c);
        if (cn) {
            if (isStrictFontPanel) {
                if (strstr(cn, "FontAndColorPicker") || strstr(cn, "FontAndContentStylePicker") ||
                    strstr(cn, "ContentStylePicker") || strstr(cn, "ColorPickerComponent")) return YES;
            }
            if (isEditorPicker) {
                // v199：只把字体/颜色/样式面板视为编辑面板；PREditor/CSPosterSwitcher 属于壁纸图库与预览页，绝不命中
                if (strstr(cn, "FontAndColorPicker") || strstr(cn, "FontAndContentStylePicker") ||
                    strstr(cn, "ContentStylePicker") || strstr(cn, "ColorPickerComponent")) {
                    return YES;
                }
            }
        }
        c = class_getSuperclass(c);
    }
    return NO;
}

static BOOL LTIsNativeEditorVC(id vc) {
    if (!vc || ![vc isKindOfClass:[UIViewController class]]) return NO;
    UIViewController *v = (UIViewController *)vc;
    @try {
        if (!v.isViewLoaded || !v.view || !v.view.window || v.view.hidden || v.view.alpha < 0.05) return NO;
        if (v.view.bounds.size.width < 60.0) return NO;
        CGRect sr = [v.view convertRect:v.view.bounds toView:nil];
        CGSize scr = [UIScreen mainScreen].bounds.size;
        if (sr.size.width < scr.width * 0.55) return NO;
        CGPoint vcen = CGPointMake(CGRectGetMidX(sr), CGRectGetMidY(sr));
        if (!CGRectContainsPoint(CGRectMake(-20.0, -20.0, scr.width + 40.0, scr.height + 40.0), vcen)) return NO;
    } @catch (__unused NSException *e) { return NO; }
    return LTClassObjMatches([v class], YES, NO);
}

static NSArray<UIWindow *> *LTVisibleSceneWindows(void) {
    NSMutableArray<UIWindow *> *arr = [NSMutableArray array];
    @try {
        for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {
            if (![sc isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *w in ((UIWindowScene *)sc).windows) {
                if (!w || w.hidden || w.alpha < 0.05) continue;
                if (![arr containsObject:w]) [arr addObject:w];
            }
        }
    } @catch (__unused NSException *e) {}
    return arr;
}

static void LTLogCandidateEditorClass(Class cls) {
    if (!cls) return;
    const char *cn = class_getName(cls);
    if (!cn) return;
    if (!strstr(cn, "Picker") && !strstr(cn, "Editor") && !strstr(cn, "Font") && !strstr(cn, "TitleStyle")) return;
    static NSMutableSet *sLoggedCand = nil;
    if (!sLoggedCand) sLoggedCand = [NSMutableSet set];
    NSString *name = [NSString stringWithUTF8String:cn];
    if ([sLoggedCand containsObject:name]) return;
    [sLoggedCand addObject:name];
    writeLog([NSString stringWithFormat:@"[NATIVE-EDIT] 未命中过滤的候选类（诊断用，未纳入判定）: %@", name]);
}

static BOOL LTScanVCTreeForEditor(UIViewController *vc, NSMutableSet *visited, NSInteger depth, NSString **outCls) {
    if (!vc || depth > 16) return NO;
    NSValue *pv = [NSValue valueWithPointer:(__bridge const void *)vc];
    if ([visited containsObject:pv]) return NO;
    [visited addObject:pv];
    @try {
        if (LTIsNativeEditorVC(vc)) {
            if (outCls) *outCls = NSStringFromClass([vc class]);
            return YES;
        }
        LTLogCandidateEditorClass([vc class]);
        UIViewController *presented = nil;
        @try { presented = vc.presentedViewController; } @catch (__unused NSException *e) {}
        if (presented && LTScanVCTreeForEditor(presented, visited, depth + 1, outCls)) return YES;
        NSArray *children = nil;
        @try { children = vc.childViewControllers; } @catch (__unused NSException *e) {}
        for (UIViewController *ch in children) {
            if (LTScanVCTreeForEditor(ch, visited, depth + 1, outCls)) return YES;
        }
    } @catch (__unused NSException *e) {}
    return NO;
}

static BOOL LTScanVisibleNativeEditor(BOOL updateLastSeen) {
    static NSTimeInterval sScanCacheAt = 0;
    static BOOL sScanCacheVal = NO;
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if (now - sScanCacheAt < 0.25) {
        if (sScanCacheVal && updateLastSeen) gLTLastEditorSeenAt = now;
        return sScanCacheVal;
    }
    sScanCacheAt = now;
    BOOL found = NO;
    NSString *clsName = nil;
    @try {
        for (UIWindow *w in LTVisibleSceneWindows()) {
            if (!w.rootViewController) continue;
            NSMutableSet *visited = [NSMutableSet set];
            if (LTScanVCTreeForEditor(w.rootViewController, visited, 0, &clsName)) {
                found = YES;
                break;
            }
        }
        if (!found) {
            for (UIWindow *w in LTVisibleSceneWindows()) {
                NSMutableArray *vstack = [NSMutableArray arrayWithObject:w];
                NSInteger budget = 0;
                while (vstack.count && budget++ < 900) {
                    UIView *vv = [vstack lastObject];
                    [vstack removeLastObject];
                    if (!vv || vv.hidden || vv.alpha < 0.05) continue;
                    if (gContainer && vv == gContainer) continue;
                    if (LTClassObjMatches([vv class], NO, YES)) {
                        CGRect vr = [vv convertRect:vv.bounds toView:nil];
                        CGSize scr = [UIScreen mainScreen].bounds.size;
                        CGPoint vcc = CGPointMake(CGRectGetMidX(vr), CGRectGetMidY(vr));
                        if (vr.size.width < scr.width * 0.55 || !CGRectContainsPoint(CGRectMake(-20.0, -20.0, scr.width + 40.0, scr.height + 40.0), vcc)) {
                            [vstack addObjectsFromArray:vv.subviews];
                            continue;
                        }
                        found = YES;
                        clsName = NSStringFromClass([vv class]);
                        break;
                    }
                    [vstack addObjectsFromArray:vv.subviews];
                }
                if (found) break;
            }
        }
    } @catch (__unused NSException *e) {}
    sScanCacheVal = found;
    if (found) {
        if (updateLastSeen) gLTLastEditorSeenAt = now;
        static NSString *sLastLoggedCls = nil;
        if (clsName && ![sLastLoggedCls isEqualToString:clsName]) {
            sLastLoggedCls = [clsName copy];
            writeLog([NSString stringWithFormat:@"[NATIVE-EDIT] 检测到可见原生编辑/面板: %@", clsName]);
        }
    }
    return found;
}

static BOOL LTNativeEditorCurrentlyVisible(void) {
    return LTTimeBoxEditStateActive(YES);
}

static BOOL LTIsNativeEditSessionActive(void) {
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    return (gLTNativeEditActive || now < gLTNativeEditUntil || now - gLTLastEditorSeenAt < 2.5);
}

static NSString *LTHexStringFromColor(UIColor *c) {
    if (!c) return nil;
    CGFloat r = 1, g = 1, b = 1, a = 1;
    BOOL ok = NO;
    @try { ok = [c getRed:&r green:&g blue:&b alpha:&a]; } @catch (__unused NSException *e) { ok = NO; }
    if (!ok) return nil;
    return [NSString stringWithFormat:@"%02X%02X%02X", (int)round(r * 255.0), (int)round(g * 255.0), (int)round(b * 255.0)];
}

static BOOL LTCallNumericGetter(id obj, SEL sel, double *outVal) {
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
        } else if (rt[0] == '@') {
            id val = ((id (*)(id, SEL))objc_msgSend)(obj, sel);
            if (!val || ![val respondsToSelector:@selector(doubleValue)]) return NO;
            double v = [val doubleValue];
            if (isnan(v) || isinf(v)) return NO;
            *outVal = v;
            return YES;
        }
    } @catch (__unused NSException *e) {}
    return NO;
}

static id LTCallObjectGetter(id obj, SEL sel) {
    if (!obj || !sel) return nil;
    Method m = class_getInstanceMethod([obj class], sel);
    if (!m) return nil;
    char rt[16] = {0};
    method_getReturnType(m, rt, sizeof(rt));
    if (rt[0] != '@' && rt[0] != '^') return nil;
    @try {
        id v = ((id (*)(id, SEL))objc_msgSend)(obj, sel);
        return v;
    } @catch (__unused NSException *e) { return nil; }
}

static uint32_t LTTagFromAxisKey(id key) {
    if ([key isKindOfClass:[NSNumber class]]) return (uint32_t)[key unsignedIntValue];
    if ([key isKindOfClass:[NSString class]]) {
        NSString *s = (NSString *)key;
        if (s.length == 4) {
            const char *u = [s UTF8String];
            if (u) return ((uint32_t)(unsigned char)u[0] << 24) | ((uint32_t)(unsigned char)u[1] << 16) |
                          ((uint32_t)(unsigned char)u[2] << 8) | (uint32_t)(unsigned char)u[3];
        }
        long iv = [s integerValue];
        if (iv > 0) return (uint32_t)iv;
    }
    return 0;
}

static BOOL LTIsWghtTag(uint32_t t) {
    return (t == 0x77676874U || t == 0x74686777U);
}

static CGFloat LTExtractWghtFromUIFont(UIFont *font) {
    if (!font) return -1.0;
    @try {
        CTFontRef ct = (__bridge CTFontRef)font;
        CFDictionaryRef vr = CTFontCopyVariation(ct);
        if (vr) {
            NSDictionary *vd = (__bridge NSDictionary *)vr;
            for (id k in vd) {
                if (LTIsWghtTag(LTTagFromAxisKey(k))) {
                    CGFloat v = [[vd objectForKey:k] doubleValue];
                    CFRelease(vr);
                    if (v >= 10.0 && v <= 1000.0) return v;
                    if (v > 0.01 && v < 10.0) {
                        CGFloat m = v * 1000.0;
                        return m > 1000.0 ? 1000.0 : m;
                    }
                    return -1.0;
                }
            }
            CFRelease(vr);
        }
        CFTypeRef va = CTFontCopyAttribute(ct, kCTFontVariationAttribute);
        if (va) {
            if (CFGetTypeID(va) == CFDictionaryGetTypeID()) {
                NSDictionary *vd = (__bridge NSDictionary *)va;
                for (id k in vd) {
                    if (LTIsWghtTag(LTTagFromAxisKey(k))) {
                        CGFloat v = [[vd objectForKey:k] doubleValue];
                        CFRelease(va);
                        if (v >= 10.0 && v <= 1000.0) return v;
                        return -1.0;
                    }
                }
            }
            CFRelease(va);
        }
        CFDictionaryRef tr = CTFontCopyTraits(ct);
        if (tr) {
            NSDictionary *td = (__bridge NSDictionary *)tr;
            NSNumber *w = td[(__bridge NSString *)kCTFontWeightTrait];
            CFRelease(tr);
            if (w) {
                CGFloat trait = [w floatValue];
                CGFloat mapped = 400.0 + trait * 800.0;
                if (mapped < 100.0) mapped = 100.0;
                if (mapped > 1000.0) mapped = 1000.0;
                return mapped;
            }
        }
    } @catch (__unused NSException *e) {}
    return -1.0;
}

static CGFloat LTWeightFromConfig(id cfg) {
    if (!cfg) return -1.0;
    @try {
        if (!sSelFont) {
            sSelFont = NSSelectorFromString(@"font");
            sSelFontWeight = NSSelectorFromString(@"fontWeight");
        }
        double wnum = 0;
        if (sSelFontWeight && LTCallNumericGetter(cfg, sSelFontWeight, &wnum) && wnum > 0.0) {
            if (wnum >= 10.0 && wnum <= 1000.0) return (CGFloat)wnum;
        }
        id fontObj = sSelFont ? LTCallObjectGetter(cfg, sSelFont) : nil;
        if ([fontObj isKindOfClass:[UIFont class]]) {
            return LTExtractWghtFromUIFont((UIFont *)fontObj);
        }
    } @catch (__unused NSException *e) {}
    return -1.0;
}

static UIFont *LTFontFromNativeTimeView(id tv, NSString **outSrc) {
    if (!tv) return nil;
    SEL sels[3] = { NSSelectorFromString(@"baseFont"), NSSelectorFromString(@"primaryFont"), sSelFont ? sSelFont : @selector(font) };
    NSString *names[3] = { @"baseFont", @"primaryFont", @"font" };
    for (int i = 0; i < 3; i++) {
        id f = LTCallObjectGetter(tv, sels[i]);
        if ([f isKindOfClass:[UIFont class]]) {
            if (outSrc) *outSrc = names[i];
            return (UIFont *)f;
        }
    }
    @try {
        if ([tv isKindOfClass:[UIView class]]) {
            NSMutableArray *stack = [NSMutableArray arrayWithArray:((UIView *)tv).subviews];
            NSInteger budget = 0;
            while (stack.count && budget++ < 40) {
                UIView *v = [stack lastObject];
                [stack removeLastObject];
                if ([v isKindOfClass:[UILabel class]] && ((UILabel *)v).font) {
                    if (outSrc) *outSrc = @"subLabel.font";
                    return ((UILabel *)v).font;
                }
                [stack addObjectsFromArray:v.subviews];
            }
        }
    } @catch (__unused NSException *e) {}
    return nil;
}

static BOOL LTViewHasNativeTimeFont(id v) {
    if (!v || ![v isKindOfClass:[UIView class]]) return NO;
    @try {
        UIView *view = (UIView *)v;
        if (gContainer && (view == gContainer || [view isDescendantOfView:gContainer] || [gContainer isDescendantOfView:view])) return NO;
        if (gHourLabel && view == gHourLabel) return NO;
        if (!view.window) return NO;
        if (class_getInstanceMethod([view class], NSSelectorFromString(@"baseFont"))) return YES;
        if (class_getInstanceMethod([view class], NSSelectorFromString(@"primaryFont"))) return YES;
        NSString *cn = NSStringFromClass([view class]) ?: @"";
        if ([cn containsString:@"ProminentTimeView"]) return YES;
    } @catch (__unused NSException *e) {}
    return NO;
}

static id LTFindNativeTimeView(void) {
    id cached = gLTNativeTimeViewCache;
    if (cached && LTViewHasNativeTimeFont(cached)) return cached;
    for (UIWindow *w in LTVisibleSceneWindows()) {
        @try {
            NSMutableArray *stack = [NSMutableArray arrayWithObject:w];
            NSInteger budget = 0;
            while (stack.count && budget++ < 1500) {
                UIView *v = [stack lastObject];
                [stack removeLastObject];
                if (!v) continue;
                if (gContainer && v == gContainer) continue;
                if (LTViewHasNativeTimeFont(v)) {
                    gLTNativeTimeViewCache = v;
                    return v;
                }
                [stack addObjectsFromArray:v.subviews];
            }
        } @catch (__unused NSException *e) {}
    }
    return nil;
}

static UIColor *LTColorFromObjectDeep(id obj, NSInteger depth) {
    if (!obj || depth > 3) return nil;
    @try {
        if ([obj isKindOfClass:[UIColor class]]) return (UIColor *)obj;
        SEL sels[3] = { NSSelectorFromString(@"color"), NSSelectorFromString(@"uiColor"), sSelColor };
        for (int i = 0; i < 3; i++) {
            if (!sels[i]) continue;
            id sub = LTCallObjectGetter(obj, sels[i]);
            if (sub && sub != obj) {
                UIColor *c = LTColorFromObjectDeep(sub, depth + 1);
                if (c) return c;
            }
        }
    } @catch (__unused NSException *e) {}
    return nil;
}

static UIColor *LTColorFromConfig(id cfg) {
    if (!cfg) return nil;
    @try {
        if (!sSelColor) sSelColor = NSSelectorFromString(@"color");
        if (!sSelTextColor) sSelTextColor = NSSelectorFromString(@"textColor");
        SEL sels[3] = { sSelColor, sSelTextColor, NSSelectorFromString(@"titleColor") };
        for (int i = 0; i < 3; i++) {
            id v = LTCallObjectGetter(cfg, sels[i]);
            UIColor *c = LTColorFromObjectDeep(v, 0);
            if (c) return c;
        }
    } @catch (__unused NSException *e) {}
    return nil;
}

static __weak UIView *gLTNativeTitleBox = nil;
static BOOL gLTNativeTitleBoxHasOrig = NO;
static CGRect gLTNativeTitleBoxOrigFrame = CGRectZero;
static __weak id gLTPreEditorRootVC = nil;
static BOOL gLTPersistOnExitDirty = NO;
static BOOL gLTStyleChangedThisSession = NO;
static NSTimeInterval gLTBoxSearchAt = 0.0;
static BOOL gLTBoxPropsLogged = NO;
static BOOL gLTBoxLockLogged = NO;
static void LTDiscoverNativeTitleBox(id preEditorVC, UIWindow *overlayWindow);
static void LTRestoreNativeTitleBox(void);

static void LTReapplyBTVisualNow(void) {
    if (!prefEnabled() || gTimeActive != 2 || !gHourLabel || !gContainer) return;
    @try {
        gAltWeightCur = 0.0;
        gShrinkAnimating = NO;
        CGFloat axis = gBTBaseAxis;
        if (axis < 100.0) axis = 100.0;
        if (axis > 500.0) axis = 500.0;
        gBTBaseAxis = axis;
        gShrinkAxis = axis;
        gShrinkTargetAxis = axis;
        BTApplyTimeLayout(axis, gBTBaseTopY);
        gShrinkLastAppliedAxis = axis;
    } @catch (__unused NSException *e) {}
}

static void LTApplyNativeWeightAndColor(id cfg, UIColor *directColor, NSString *sourceTag) {
    @try {
        BOOL changed = NO;
        CGFloat w = -1.0;
        NSString *fontSrc = nil;
        id tv = LTFindNativeTimeView();
        if (tv) {
            UIFont *f = LTFontFromNativeTimeView(tv, &fontSrc);
            w = LTExtractWghtFromUIFont(f);
        }
        if (w <= 0.0 && cfg) w = LTWeightFromConfig(cfg);
        if (w >= 50.0 && w <= 1000.0 && (gLTNativeWeightOverride < 0.0 || fabs(w - gBTWeight) >= 1.0)) {
            gBTWeight = w;
            gLTNativeWeightOverride = w;
            changed = YES;
        }
        UIColor *col = directColor ?: LTColorFromConfig(cfg);
        if (col) {
            gLTNativeColorOverride = col;
            NSString *c1 = LTHexStringFromColor(col);
            NSString *c2 = LTHexStringFromColor(gBTColor);
            if (!c1 || ![c1 isEqualToString:c2]) {
                gBTColor = col;
                changed = YES;
            }
        }
        if (changed) {
            gLTStyleChangedThisSession = YES;
            LTReapplyBTVisualNow();
            LTRectOverlaySync(NO);
            static NSTimeInterval sLastLogAt = 0;
            NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
            if (now - sLastLogAt > 0.35) {
                sLastLogAt = now;
                writeLog([NSString stringWithFormat:@"[NATIVE-EDIT] %@ 同步原生参数 wght=%.1f(src=%@) color=%@",
                          sourceTag ?: @"", gBTWeight, fontSrc ?: @"cfg/trait", LTHexStringFromColor(gBTColor)]);
            }
        }
    } @catch (__unused NSException *e) {}
}

static void LTPersistNativeParams(NSString *reason) {
    @try {
        CGFloat h = gBTBaseAxis;
        if (h < 100.0) h = 100.0;
        if (h > 500.0) h = 500.0;
        CGFloat w = (gLTNativeWeightOverride > 0.0) ? gLTNativeWeightOverride : (gBTWeight > 0 ? gBTWeight : 400.0);
        if (w < 1.0) w = 1.0;
        if (w > 1000.0) w = 1000.0;
        UIColor *col = gLTNativeColorOverride ?: gBTColor;
        NSMutableDictionary *prefs = [NSMutableDictionary dictionaryWithContentsOfFile:kPrefsPath] ?: [NSMutableDictionary dictionary];
        [prefs setObject:[NSString stringWithFormat:@"%.0f", round(h)] forKey:@"BTHeight"];
        [prefs setObject:[NSString stringWithFormat:@"%.0f", round(w)] forKey:@"BTWeight"];
        NSString *hex = LTHexStringFromColor(col);
        if (hex) [prefs setObject:hex forKey:@"BTColorHex"];
        [prefs writeToFile:kPrefsPath atomically:YES];
        writeLog([NSString stringWithFormat:@"[NATIVE-EDIT] 保存原生编辑结果(%@): HGHT=%.0f wght=%.0f color=%@",
                  reason ?: @"", h, w, hex ?: @""]);
    } @catch (__unused NSException *e) {}
}

// ===================== 189：外框 reticle + 圆弧把手 handle（穿透 overlay window） =====================
@class LTRectPassThroughWindow;
static LTRectPassThroughWindow *gLTOverlayWindow = nil;
static BOOL LTClockPreviewGateActive(void);

@interface LTRectPanTarget : NSObject <UIGestureRecognizerDelegate>
- (void)handlePan:(UIPanGestureRecognizer *)gr;
@end

@interface LTRectPassThroughWindow : UIWindow
@property (nonatomic, strong) UIView *ltHandleView;
@property (nonatomic, strong) CAShapeLayer *ltHandleArcLayer;
@property (nonatomic, strong) UIPanGestureRecognizer *ltPan;
@property (nonatomic, strong) LTRectPanTarget *ltPanTarget;
@end

@implementation LTRectPassThroughWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.hidden || self.alpha < 0.01) return nil;
    if (!LTClockPreviewGateActive()) return nil;
    @try {
        UIView *hv = self.ltHandleView;
        if (!hv || hv.hidden || !hv.superview) return nil;
        CGRect hr = [hv.superview convertRect:hv.frame toView:self];
        hr = CGRectInset(hr, -22.0, -22.0);   // 把手可视外扩 22pt（76x76pt 易抓取区域），其余位置完全穿透给原生面板
        if (!CGRectContainsPoint(hr, point)) return nil;
        UIView *r = [super hitTest:point withEvent:event];
        return r ? r : hv;
    } @catch (__unused NSException *e) { return nil; }
}
@end

@implementation LTRectPanTarget
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gr shouldReceiveTouch:(UITouch *)touch {
    (void)touch;
    return (gLTNativeEditActive && gTimeActive == 2 && prefEnabled());
}
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gr {
    (void)gr;
    return (gLTNativeEditActive && gTimeActive == 2 && prefEnabled());
}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gr shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    (void)other;
    return (gLTNativeEditActive && gr == ((LTRectPassThroughWindow *)gLTOverlayWindow).ltPan);
}
- (void)handlePan:(UIPanGestureRecognizer *)gr {
    @try {
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        if (gr.state == UIGestureRecognizerStateBegan) {
            if (!LTClockPreviewGateActive()) return;
            if (!gLTNativeEditActive) LTEnterNativeEditSession(@"handle-pan-began");
            gLTNativeEditActive = YES;
            gShrinkEnabled = NO;
            gShrinkAnimating = NO;
            BTShrinkStopLink();
            gAltWeightCur = 0.0;
            gLTPanStartAxis = gBTBaseAxis;
            if (gLTPanStartAxis < 100.0) gLTPanStartAxis = 100.0;
            if (gLTPanStartAxis > 500.0) gLTPanStartAxis = 500.0;
            gLTPanActive = YES;
            gLTPanUntil = now + 8.0;
            gLTLastStyleSignalAt = now;
            gLTLastEditorSeenAt = now;
            writeLog([NSString stringWithFormat:@"[NATIVE-EDIT] 把手拖动拉长开始 startHGHT=%.1f nativeBox=%d", gLTPanStartAxis, gLTNativeTitleBoxHasOrig ? 1 : 0]);
        } else if (gr.state == UIGestureRecognizerStateChanged) {
            if (!gLTPanActive) return;
            CGFloat dy = [gr translationInView:gr.view].y;
            CGFloat newAxis = gLTPanStartAxis + dy * 1.6;   // 向下拖把手拉长、向上缩短（对齐 LG 的 initialHeight + dy 方向）
            if (newAxis < 100.0) newAxis = 100.0;
            if (newAxis > 500.0) newAxis = 500.0;
            gBTBaseAxis = newAxis;
            gShrinkAxis = newAxis;
            gShrinkTargetAxis = newAxis;
            gShrinkAnimating = NO;
            gLTPanUntil = now + 8.0;
            gLTLastStyleSignalAt = now;
            gLTLastEditorSeenAt = now;
            LTReapplyBTVisualNow();
            LTRectOverlaySync(NO);
            static NSTimeInterval sLastMoveLog = 0;
            if (now - sLastMoveLog > 0.25) {
                sLastMoveLog = now;
                writeLog([NSString stringWithFormat:@"[NATIVE-EDIT] 把手拖动拉长中 HGHT=%.1f dy=%.1f", newAxis, dy]);
            }
        } else if (gr.state == UIGestureRecognizerStateEnded || gr.state == UIGestureRecognizerStateCancelled || gr.state == UIGestureRecognizerStateFailed) {
            if (!gLTPanActive) return;
            gLTPanActive = NO;
            gLTPanUntil = now + 4.0;
            // v199：取消可回滚，所以拖动结束只暂存内存 HGHT 并标 dirty，统一在「完成」/正常退出时写盘
            gLTPersistOnExitDirty = YES;
            gBTBaseAxis = gShrinkTargetAxis;
            LTRectOverlaySync(NO);
        }
    } @catch (__unused NSException *e) {
        writeLog([NSString stringWithFormat:@"[NATIVE-EDIT] 把手 pan 异常：%@", e]);
    }
}
@end

static UIWindowScene *LTRectBestWindowScene(void) {
    UIWindow *srcW = gHourLabel.window;
    if (srcW.windowScene) return srcW.windowScene;
    @try {
        for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {
            if (![sc isKindOfClass:[UIWindowScene class]]) continue;
            if (sc.activationState == UISceneActivationStateForegroundActive) return (UIWindowScene *)sc;
        }
        for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {
            if ([sc isKindOfClass:[UIWindowScene class]]) return (UIWindowScene *)sc;
        }
    } @catch (__unused NSException *e) {}
    return nil;
}

static BOOL LTRectEnsureOverlay(void) {
    @try {
        if (gLTOverlayWindow) {
            UIWindowScene *ws = LTRectBestWindowScene();
            if (ws && gLTOverlayWindow.windowScene != ws && gLTPanActive == NO) {
                // 场景切换时重建 overlay，避免跨 scene 坐标错位
                gLTOverlayWindow.hidden = YES;
                gLTOverlayWindow = nil;
            } else {
                return YES;
            }
        }
        UIWindowScene *scene = LTRectBestWindowScene();
        if (!scene) return NO;
        LTRectPassThroughWindow *w = [[LTRectPassThroughWindow alloc] initWithWindowScene:scene];
        CGRect b = scene.coordinateSpace.bounds;
        if (b.size.width < 100 || b.size.height < 100) b = [UIScreen mainScreen].bounds;
        w.frame = b;
        w.backgroundColor = [UIColor clearColor];
        w.opaque = NO;
        w.userInteractionEnabled = YES;
        w.accessibilityViewIsModal = NO;
        w.accessibilityElementsHidden = YES;

        UIViewController *rvc = [[UIViewController alloc] init];
        rvc.view.backgroundColor = [UIColor clearColor];
        rvc.view.userInteractionEnabled = YES;
        rvc.view.frame = CGRectMake(0, 0, b.size.width, b.size.height);
        w.rootViewController = rvc;

        // v196：彻底移除自绘大白外框，只保留贴合原生框右下角的细弯钩把手
        UIView *hv = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 44.0, 44.0)];
        hv.backgroundColor = [UIColor clearColor];
        hv.userInteractionEnabled = YES;
        CAShapeLayer *arc = [CAShapeLayer layer];
        UIBezierPath *bp = [UIBezierPath bezierPath];
        [bp moveToPoint:CGPointMake(9.0, 36.0)];
        [bp addCurveToPoint:CGPointMake(36.0, 9.0) controlPoint1:CGPointMake(26.0, 36.0) controlPoint2:CGPointMake(36.0, 26.0)];
        arc.path = bp.CGPath;
        arc.fillColor = [UIColor clearColor].CGColor;
        arc.strokeColor = [UIColor colorWithWhite:1.0 alpha:0.95].CGColor;
        arc.lineWidth = 5.0;
        arc.lineCap = kCALineCapRound;
        arc.shadowColor = [UIColor colorWithWhite:0.0 alpha:0.4].CGColor;
        arc.shadowOpacity = 0.32;
        arc.shadowRadius = 1.5;
        arc.shadowOffset = CGSizeZero;
        arc.frame = hv.bounds;
        [hv.layer addSublayer:arc];
        [rvc.view addSubview:hv];

        LTRectPanTarget *pt = [[LTRectPanTarget alloc] init];
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:pt action:@selector(handlePan:)];
        pan.cancelsTouchesInView = NO;
        pan.delaysTouchesBegan = NO;
        pan.delaysTouchesEnded = NO;
        pan.minimumNumberOfTouches = 1;
        pan.maximumNumberOfTouches = 1;
        pan.delegate = pt;
        [rvc.view addGestureRecognizer:pan];

        w.ltHandleView = hv;
        w.ltHandleArcLayer = arc;
        w.ltPan = pan;
        w.ltPanTarget = pt;
        w.windowLevel = 1000.0;
        w.hidden = NO;   // 绝不调用 makeKeyAndVisible / makeKeyWindow
        gLTOverlayWindow = w;
        writeLog([NSString stringWithFormat:@"[NATIVE-EDIT] v196 把手 overlay window 已创建（无自绘外框） frame=%@", NSStringFromCGRect(w.frame)]);
        return YES;
    } @catch (__unused NSException *e) {
        writeLog([NSString stringWithFormat:@"[NATIVE-EDIT] 创建外框 window 异常：%@", e]);
        return NO;
    }
}

// ===================== v196：原生时间框句柄查找 / 原生框高度同步（绝不自绘外框） =====================
static void LTApplyNativeBoxHeightToView(UIView *nb, CGFloat newH) {
    if (!nb || !nb.superview || !gLTNativeTitleBoxHasOrig) return;
    @try {
        if (newH < 34.0) newH = 34.0;
        if (newH > 540.0) newH = 540.0;
        CGRect f = gLTNativeTitleBoxOrigFrame;
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        nb.frame = CGRectMake(f.origin.x, f.origin.y, f.size.width, newH);
        nb.layer.needsDisplayOnBoundsChange = YES;
        [nb setNeedsLayout];
        [CATransaction commit];
    } @catch (__unused NSException *e) {}
}

static void LTRestoreNativeTitleBox(void) {
    @try {
        UIView *nb = gLTNativeTitleBox;
        if (nb && gLTNativeTitleBoxHasOrig && nb.superview) {
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            nb.frame = gLTNativeTitleBoxOrigFrame;
            [nb setNeedsLayout];
            [CATransaction commit];
        }
    } @catch (__unused NSException *e) {}
    gLTNativeTitleBoxHasOrig = NO;
    gLTNativeTitleBox = nil;
}

static void LTCollectClassReticleViews(UIView *root, NSMutableArray *out, NSInteger *budget) {
    if (!root || *budget <= 0) return;
    (*budget)--;
    @try {
        NSString *cn = NSStringFromClass([root class]) ?: @"";
        if ([cn rangeOfString:@"eticle"].location != NSNotFound && ![out containsObject:root]) {
            [out addObject:root];
        }
        for (UIView *sub in root.subviews) LTCollectClassReticleViews(sub, out, budget);
    } @catch (__unused NSException *e) {}
}

static void LTDiscoverNativeTitleBox(id preEditorVC, UIWindow *overlayWindow) {
    if (preEditorVC) gLTPreEditorRootVC = preEditorVC;
    UIView *cur = gLTNativeTitleBox;
    if (cur && cur.window && cur.superview && !cur.hidden && cur.alpha > 0.05 && gLTNativeTitleBoxHasOrig) {
        return;
    }
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if (now - gLTBoxSearchAt < 0.45) return;
    gLTBoxSearchAt = now;

    NSMutableArray *cands = [NSMutableArray array];
    NSMutableArray *titles = [NSMutableArray array];
    id vc = preEditorVC ?: gLTPreEditorRootVC;

    @try {
        if (vc && [vc isKindOfClass:[UIViewController class]]) {
            UIViewController *pvc = (UIViewController *)vc;
            Class c = [vc class];
            int depth = 0;
            NSMutableArray *propNames = [NSMutableArray array];
            while (c && depth++ < 8) {
                unsigned int pc = 0;
                objc_property_t *plist = class_copyPropertyList(c, &pc);
                for (unsigned int i = 0; i < pc; i++) {
                    const char *pnC = property_getName(plist[i]);
                    const char *attrC = property_getAttributes(plist[i]);
                    if (!pnC) continue;
                    NSString *pn = [NSString stringWithUTF8String:pnC];
                    NSString *lower = pn.lowercaseString;
                    if ([lower containsString:@"reticle"]) {
                        if (propNames.count < 16) [propNames addObject:pn];
                        if (!attrC || !strstr(attrC, "T@")) continue;
                        @try {
                            id val = [vc valueForKey:pn];
                            if ([val isKindOfClass:[UIView class]] && ![cands containsObject:val]) {
                                [cands addObject:val];
                                if ([lower containsString:@"title"]) [titles addObject:val];
                            }
                        } @catch (__unused NSException *e) {}
                    }
                }
                if (plist) free(plist);
                unsigned int ic = 0;
                Ivar *ilist = class_copyIvarList(c, &ic);
                for (unsigned int i = 0; i < ic; i++) {
                    const char *inC = ivar_getName(ilist[i]);
                    const char *tcC = ivar_getTypeEncoding(ilist[i]);
                    if (!inC || !tcC || tcC[0] != '@') continue;
                    NSString *in = [NSString stringWithUTF8String:inC];
                    NSString *lower = in.lowercaseString;
                    if ([lower containsString:@"reticle"]) {
                        @try {
                            id val = object_getIvar(vc, ilist[i]);
                            if ([val isKindOfClass:[UIView class]] && ![cands containsObject:val]) {
                                [cands addObject:val];
                                if ([lower containsString:@"title"]) [titles addObject:val];
                            }
                        } @catch (__unused NSException *e) {}
                    }
                }
                if (ilist) free(ilist);
                c = class_getSuperclass(c);
            }
            if (!gLTBoxPropsLogged) {
                gLTBoxPropsLogged = YES;
                writeLog([NSString stringWithFormat:@"[NATIVE-BOX] v196 PREditor=%@ reticle属性/ivar=%@ 属性候选view=%lu",
                          NSStringFromClass([vc class]), [propNames componentsJoinedByString:@","], (unsigned long)cands.count]);
            }
            if (pvc.isViewLoaded && pvc.view) {
                NSInteger budget = 500;
                LTCollectClassReticleViews(pvc.view, cands, &budget);
            }
        }
    } @catch (__unused NSException *e) {}

    for (UIWindow *w in LTVisibleSceneWindows()) {
        if (w == overlayWindow || !w) continue;
        NSInteger budget = 600;
        LTCollectClassReticleViews(w, cands, &budget);
    }

    UIView *best = nil;
    CGFloat bestScore = -1e9;
    NSMutableArray *nearInfo = [NSMutableArray array];
    for (id obj in cands) {
        if (![obj isKindOfClass:[UIView class]]) continue;
        UIView *v = (UIView *)obj;
        @try {
            if (!v.superview || !v.window || v.hidden || v.alpha < 0.05) continue;
            if (gHourLabel && (v == gHourLabel || [v isDescendantOfView:gHourLabel] || [gHourLabel isDescendantOfView:v])) continue;
            CGRect r = [v convertRect:v.bounds toView:overlayWindow ?: nil];
            if (r.size.width < 235.0 || r.size.width > 312.0) continue;
            CGFloat maxH = gLTNativeEditActive ? 520.0 : 105.0;
            if (r.size.height < 55.0 || r.size.height > maxH) continue;   // 排除日期框(h~29)和整片毛玻璃底板(h~188)
            if (r.origin.y < 80.0 || r.origin.y > 165.0) continue;
            if (r.origin.x < 0.0 || r.origin.x > 45.0) continue;
            if (nearInfo.count < 10) [nearInfo addObject:[NSString stringWithFormat:@"%@:%@", NSStringFromClass([v class]), NSStringFromCGRect(r)]];

            CGFloat sc = 0.0;
            if ([titles containsObject:v]) sc += 120.0;
            NSString *cn = NSStringFromClass([v class]) ?: @"";
            NSString *lcn = cn.lowercaseString;
            if ([lcn containsString:@"title"]) sc += 80.0;
            if ([lcn containsString:@"reticle"]) sc += 25.0;
            if (v.layer.borderWidth > 0.5) sc += 15.0;
            if (v.layer.cornerRadius > 6.0) sc += 10.0;
            sc -= fabs(r.origin.x - 15.0) * 0.6;
            sc -= fabs(r.origin.y - 102.0) * 0.8;
            if (!gLTNativeEditActive) sc -= fabs(r.size.height - 75.0) * 1.5;
            if (sc > bestScore) { bestScore = sc; best = v; }
        } @catch (__unused NSException *e) {}
    }

    if (best && best != gLTNativeTitleBox) {
        LTRestoreNativeTitleBox();
        gLTNativeTitleBox = best;
        gLTNativeTitleBoxOrigFrame = best.frame;
        gLTNativeTitleBoxHasOrig = YES;
        if (!gLTBoxLockLogged) {
            gLTBoxLockLogged = YES;
            writeLog([NSString stringWithFormat:@"[NATIVE-BOX] v196 锁定原生时间框: %@ frame=%@",
                      NSStringFromClass([best class]), NSStringFromCGRect(best.frame)]);
        }
    } else if (!best && !gLTBoxLockLogged) {
        writeLog([NSString stringWithFormat:@"[NATIVE-BOX] v196 暂未拿到原生框UIView句柄，把手按字形底+10pt贴原生右下角 | 候选附近视图=%@",
                  [nearInfo componentsJoinedByString:@", "]]);
    }
}

static BOOL LTComputeBoxCornerAndStretch(UIWindow *overlayWindow, CGFloat *outMaxX, CGFloat *outMaxY) {
    CGFloat inkBotY = 166.0;
    @try {
        if (gHourLabel) {
            BTTimeLabel *tl = [gHourLabel isKindOfClass:[BTTimeLabel class]] ? (BTTimeLabel *)gHourLabel : nil;
            CGFloat yLocal = (tl && tl.btTopInBounds > 0.0) ? tl.btTopInBounds : (gBTSize * 0.04);
            CGFloat gh = (gBTLastGlyphH > 10.0) ? gBTLastGlyphH : (tl.btFont ? BTMeasureGlyphHeight(tl.btFont) : 70.0);
            CGPoint pTop = [gHourLabel convertPoint:CGPointMake(0.0, yLocal) toView:overlayWindow];
            CGPoint pBot = [gHourLabel convertPoint:CGPointMake(0.0, yLocal + gh) toView:overlayWindow];
            if (pBot.y - pTop.y >= 20.0 && pBot.y - pTop.y <= 520.0 && pTop.y >= 0.0 && pTop.y <= 400.0) {
                inkBotY = pBot.y;
            }
        }
    } @catch (__unused NSException *e) {}

    UIView *nb = gLTNativeTitleBox;
    if (nb && gLTNativeTitleBoxHasOrig && nb.superview && nb.window && !nb.hidden) {
        CGFloat targetBotWinY = inkBotY + 7.0;
        CGPoint botInSuper = [nb.superview convertPoint:CGPointMake(0.0, targetBotWinY) fromView:overlayWindow];
        CGFloat newH = botInSuper.y - gLTNativeTitleBoxOrigFrame.origin.y;
        LTApplyNativeBoxHeightToView(nb, newH);
        CGPoint brWin = [nb convertPoint:CGPointMake(nb.bounds.size.width, nb.bounds.size.height) toView:overlayWindow];
        *outMaxX = brWin.x;
        *outMaxY = brWin.y;
        return YES;
    }
    CGFloat scrW = overlayWindow.bounds.size.width;
    if (scrW < 100.0) scrW = 320.0;
    *outMaxX = scrW - 17.0;
    *outMaxY = inkBotY + 7.0;
    return NO;
}

// ===================== v199 LTClockPreview*：编辑期提升时钟到 overlay 顶层 + 隐藏原生短时钟 =====================
static __weak UIView *gLTClockPreviewOrigSuper = nil;
static NSUInteger gLTClockPreviewOrigIndex = 0;
static NSHashTable *gLTClockPreviewHiddenViews = nil;   // weakObjectsHashTable：只收“原本未隐藏、被我们临时 hidden”的原生视图
static NSTimeInterval gLTClockPreviewGoneSince = 0.0;
static UIWindow *gLTCardPreviewWindow = nil;
static NSMutableArray<BTTimeLabel *> *gLTCardLabels = nil;
static NSMutableArray<UIView *> *gLTCardFadedViews = nil;
static __weak UIView *gLTEditNativeTimeAnchor = nil;
static const char kLTCardOrigOpacityKey = 0;

static BOOL LTClockPreviewIsOwnView(UIView *v) {
    if (!v) return YES;
    if (gLTOverlayWindow && (v == gLTOverlayWindow || [v isDescendantOfView:gLTOverlayWindow])) return YES;
    if (gLTCardPreviewWindow && (v == gLTCardPreviewWindow || [v isDescendantOfView:gLTCardPreviewWindow])) return YES;
    if (gContainer && (v == gContainer || [v isDescendantOfView:gContainer] || [gContainer isDescendantOfView:v])) return YES;
    UIView *ownLabels[7] = { gHourLabel, gMinuteLabel, gColonLabel, gDateLabel, gWeekLabel, gLunarLabel, gCustomLabel };
    for (int i = 0; i < 7; i++) {
        if (ownLabels[i] && v == ownLabels[i]) return YES;
    }
    return NO;
}

static BOOL LTClockPreviewTextMatchesHHmm(NSString *txt) {
    if (txt.length == 0 || txt.length > 12) return NO;
    NSString *norm = [txt stringByReplacingOccurrencesOfString:@" " withString:@""];
    norm = [norm stringByReplacingOccurrencesOfString:@"\u00A0" withString:@""];
    norm = [norm stringByReplacingOccurrencesOfString:@"\u202F" withString:@""];
    static NSRegularExpression *re = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        re = [NSRegularExpression regularExpressionWithPattern:@"^([01]?[0-9]|2[0-3])[:：][0-5][0-9]$" options:0 error:nil];
    });
    NSRange r = NSMakeRange(0, norm.length);
    return ([re firstMatchInString:norm options:0 range:r] != nil);
}

static NSString *LTClockPreviewLabelTextSafe(UIView *v) {
    if (!v) return nil;
    @try {
        if ([v isKindOfClass:[UILabel class]]) return ((UILabel *)v).text;
        if ([v respondsToSelector:NSSelectorFromString(@"text")]) {
            Method tm = class_getInstanceMethod([v class], NSSelectorFromString(@"text"));
            char rt[8] = {0};
            if (tm) method_getReturnType(tm, rt, sizeof(rt));
            if (tm && rt[0] == '@') {
                id tv = ((id (*)(id, SEL))objc_msgSend)(v, NSSelectorFromString(@"text"));
                if ([tv isKindOfClass:[NSString class]]) return (NSString *)tv;
            }
        }
    } @catch (__unused NSException *e) {}
    return nil;
}

// 条件1：类名包含 clock / timeview / timelabel；条件2：时间文本正则（两道兜底，满足其一且非插件自有视图即命中）
static BOOL LTClockPreviewMatchesNativeClock(UIView *v) {
    if (!v || LTClockPreviewIsOwnView(v)) return NO;
    @try {
        NSString *cn = [[NSString stringWithUTF8String:class_getName([v class])] lowercaseString] ?: @"";
        BOOL clsHit = ([cn containsString:@"clock"] || [cn containsString:@"timeview"] || [cn containsString:@"timelabel"]);
        if (clsHit) return YES;
        NSString *txt = LTClockPreviewLabelTextSafe(v);
        if (LTClockPreviewTextMatchesHHmm(txt)) return YES;
    } @catch (__unused NSException *e) {}
    return NO;
}

// ===================== v199：严格原生时间编辑态判定 + 预览卡片拉长时间渲染 =====================
static BOOL LTViewChainVisibleForClock(UIView *v) {
    while (v) {
        if (v.hidden || v.alpha < 0.05 || v.layer.opacity < 0.05) return NO;
        v = v.superview;
    }
    return YES;
}

// 收集屏幕上「链条可见」的原生时间视图（CSProminentTimeView 容器优先，HH:mm label 兜底，按屏幕中心去重）
static void LTCollectVisibleNativeTimeViews(NSMutableArray *outViews, NSMutableArray *outRects) {
    if (!outViews || !outRects) return;
    NSMutableArray *allV = [NSMutableArray array];
    NSMutableArray *allR = [NSMutableArray array];
    NSInteger totalBudget = 0;
    for (UIWindow *w in LTVisibleSceneWindows()) {
        if (totalBudget > 12000) break;
        if (!w || w == gLTOverlayWindow || w == gLTCardPreviewWindow) continue;
        const char *wcn = class_getName([w class]);
        if (wcn && strstr(wcn, "Keyboard")) continue;
        NSMutableArray *stack = [NSMutableArray arrayWithObject:w];
        NSInteger budget = 0;
        while (stack.count && budget++ < 3000 && totalBudget++ < 12000) {
            UIView *v = [stack lastObject]; [stack removeLastObject];
            if (!v) continue;
            if (v == gContainer || (gContainer && [v isDescendantOfView:gContainer])) continue; // 自有容器整棵跳过
            if (v != w && ((gLTCardPreviewWindow && [v isDescendantOfView:gLTCardPreviewWindow]) || (gLTOverlayWindow && [v isDescendantOfView:gLTOverlayWindow]))) continue;
            NSString *cn = [[NSString stringWithUTF8String:class_getName([v class])] lowercaseString] ?: @"";
            BOOL isPTV = ([cn containsString:@"prominenttimeview"]);
            BOOL isTimeLbl = (!isPTV && LTClockPreviewTextMatchesHHmm(LTClockPreviewLabelTextSafe(v)));
            if (isPTV || isTimeLbl) {
                if (LTViewChainVisibleForClock(v)) {
                    CGRect r = [v convertRect:v.bounds toView:nil];
                    if (r.size.width >= 40.0 && r.size.height >= 18.0 && isfinite(r.origin.x) && isfinite(r.origin.y)) {
                        CGPoint c = CGPointMake(CGRectGetMidX(r), CGRectGetMidY(r));
                        CGSize scr = [UIScreen mainScreen].bounds.size;
                        if (c.x > -30.0 && c.x < scr.width + 30.0 && c.y > 30.0 && c.y < scr.height - 20.0) {
                            BOOL covered = NO;
                            for (NSUInteger i = 0; i < allV.count; i++) {
                                UIView *ov = allV[i];
                                if (ov == v || [v isDescendantOfView:ov] || [ov isDescendantOfView:v]) { covered = YES; break; }
                            }
                            if (!covered) { [allV addObject:v]; [allR addObject:[NSValue valueWithCGRect:r]]; }
                        }
                    }
                }
            }
            [stack addObjectsFromArray:v.subviews];
        }
    }
    for (NSUInteger i = 0; i < allV.count; i++) {
        CGRect r = [allR[i] CGRectValue];
        CGPoint c = CGPointMake(CGRectGetMidX(r), CGRectGetMidY(r));
        BOOL dup = NO;
        for (NSUInteger j = 0; j < outViews.count; j++) {
            CGRect r2 = [outRects[j] CGRectValue];
            CGPoint c2 = CGPointMake(CGRectGetMidX(r2), CGRectGetMidY(r2));
            if (fabs(c.x - c2.x) < 12.0 && fabs(c.y - c2.y) < 12.0) { dup = YES; break; }
        }
        if (!dup) { [outViews addObject:allV[i]]; [outRects addObject:[NSValue valueWithCGRect:r]]; }
    }
}

// 唯一编辑预览门控：原生时间框句柄存在且可见（不用 PREditor 类名或 gLTNativeEditActive 单独当开关）
static BOOL LTClockPreviewGateActive(void) {
    UIView *nb = gLTNativeTitleBox;
    return (nb != nil && gLTNativeTitleBoxHasOrig && nb.window != nil && !nb.hidden && nb.alpha > 0.05);
}

// 第5张图原生时间框编辑态判定：只认原生时间框句柄可见门控
static BOOL LTTimeBoxEditStateActive(BOOL includePanels) {
    (void)includePanels;
    return LTClockPreviewGateActive();
}

static void LTRestoreCardFadedViews(void) {
    @try {
        if (!gLTCardFadedViews) return;
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        for (UIView *v in gLTCardFadedViews) {
            if (!v) continue;
            NSNumber *orig = objc_getAssociatedObject(v, &kLTCardOrigOpacityKey);
            if (orig) {
                v.layer.opacity = orig.floatValue;
                objc_setAssociatedObject(v, &kLTCardOrigOpacityKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
        }
        [CATransaction commit];
        [gLTCardFadedViews removeAllObjects];
    } @catch (__unused NSException *e) {}
}

static void LTFadeNativeViewForCard(UIView *v) {
    if (!v) return;
    @try {
        if (!objc_getAssociatedObject(v, &kLTCardOrigOpacityKey)) {
            objc_setAssociatedObject(v, &kLTCardOrigOpacityKey, @(v.layer.opacity), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            if (!gLTCardFadedViews) gLTCardFadedViews = [NSMutableArray array];
            if (![gLTCardFadedViews containsObject:v]) [gLTCardFadedViews addObject:v];
        }
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        v.layer.opacity = 0.0;
        [CATransaction commit];
    } @catch (__unused NSException *e) {}
}

static void LTRestoreCardPreviews(void) {
    LTRestoreCardFadedViews();
    @try {
        for (BTTimeLabel *lbl in gLTCardLabels) lbl.hidden = YES;
        if (gLTCardPreviewWindow) gLTCardPreviewWindow.hidden = YES;
    } @catch (__unused NSException *e) {}
}

static UILabel *LTFindInnerNativeTimeLabel(UIView *anchor) {
    if (!anchor) return nil;
    if ([anchor isKindOfClass:[UILabel class]]) return (UILabel *)anchor;
    @try {
        NSMutableArray *stack = [NSMutableArray arrayWithArray:anchor.subviews];
        NSInteger b = 0;
        while (stack.count && b++ < 60) {
            UIView *v = [stack lastObject]; [stack removeLastObject];
            if ([v isKindOfClass:[UILabel class]] && LTClockPreviewTextMatchesHHmm(((UILabel *)v).text)) {
                return (UILabel *)v;
            }
            [stack addObjectsFromArray:v.subviews];
        }
    } @catch (__unused NSException *e) {}
    return nil;
}

// 非编辑态下：把可见锁定屏幕预览卡片上的原生短时钟原位替换为按卡片比例缩放的拉长时间（无把手、不挡触摸）
static void LTUpdateCardPreviews(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ LTUpdateCardPreviews(); });
        return;
    }
    @try {
        if (gLTNativeEditActive || !prefEnabled() || gTimeActive != 2 || !LTNativeFeatureOn()) {
            LTRestoreCardPreviews();
            return;
        }
        LTRestoreCardFadedViews();

        NSMutableArray *tvs = [NSMutableArray array];
        NSMutableArray *rects = [NSMutableArray array];
        LTCollectVisibleNativeTimeViews(tvs, rects);

        NSMutableArray *cardViews = [NSMutableArray array];
        for (NSUInteger i = 0; i < rects.count; i++) {
            CGRect r = [rects[i] CGRectValue];
            CGFloat s = r.size.height / 100.0;
            if (s >= 0.30 && s <= 0.86 && r.size.width >= 40.0) {
                [cardViews addObject:tvs[i]];
            }
        }
        if (cardViews.count == 0) {
            LTRestoreCardPreviews();
            static NSTimeInterval sLastEmptyDiag = 0.0;
            NSTimeInterval nowD = [[NSDate date] timeIntervalSince1970];
            if (nowD - sLastEmptyDiag > 25.0 && gLTPreEditorRootVC != nil) {
                sLastEmptyDiag = nowD;
                writeLog([NSString stringWithFormat:@"[LTCardPreview] v199 当前预览页未找到活的原生时间锚点（卡片时间可能由快照图层渲染）：收集锚点总数=%lu", (unsigned long)rects.count]);
            }
            return;
        }

        UIWindowScene *scene = LTRectBestWindowScene();
        if (!scene) { LTRestoreCardPreviews(); return; }
        if (!gLTCardPreviewWindow || gLTCardPreviewWindow.windowScene != scene) {
            if (gLTCardPreviewWindow) gLTCardPreviewWindow.hidden = YES;
            UIWindow *w = [[UIWindow alloc] initWithWindowScene:scene];
            CGRect b = scene.coordinateSpace.bounds;
            if (b.size.width < 100 || b.size.height < 100) b = [UIScreen mainScreen].bounds;
            w.frame = b;
            w.backgroundColor = [UIColor clearColor];
            w.opaque = NO;
            w.userInteractionEnabled = NO;   // 卡片预览绝不拦截任何触摸
            w.accessibilityViewIsModal = NO;
            w.accessibilityElementsHidden = YES;
            UIViewController *rvc = [[UIViewController alloc] init];
            rvc.view.backgroundColor = [UIColor clearColor];
            rvc.view.userInteractionEnabled = NO;
            rvc.view.frame = CGRectMake(0, 0, b.size.width, b.size.height);
            w.rootViewController = rvc;
            gLTCardPreviewWindow = w;
            gLTCardLabels = [NSMutableArray array];
        }
        UIWindow *w = gLTCardPreviewWindow;
        UIView *host = w.rootViewController.view;
        if (!host) return;

        CGFloat topLevel = 900.0;
        for (UIWindow *ow in LTVisibleSceneWindows()) {
            if (!ow || ow == w || ow == gLTOverlayWindow) continue;
            const char *cn = class_getName([ow class]);
            if (cn && strstr(cn, "Keyboard")) continue;
            if (ow.windowLevel > topLevel) topLevel = ow.windowLevel;
        }
        w.windowLevel = MIN(topLevel + 1.0, 1999.0);

        if (!gLTCardLabels) gLTCardLabels = [NSMutableArray array];
        NSUInteger used = 0;
        for (UIView *anchor in cardViews) {
            if (used >= 6) break;
            if (!anchor || !anchor.superview) continue;
            CGRect hr = [anchor convertRect:anchor.bounds toView:host];
            CGFloat s = hr.size.height / 100.0;
            if (s < 0.25 || s > 0.9) continue;
            CGFloat glyphTopY = hr.origin.y + hr.size.height * 0.20;
            CGFloat centerX = hr.origin.x + hr.size.width * 0.5;
            if (!isfinite(glyphTopY) || !isfinite(centerX)) continue;

            BTTimeLabel *lbl = nil;
            if (used < gLTCardLabels.count) {
                lbl = gLTCardLabels[used];
            } else {
                lbl = [[BTTimeLabel alloc] initWithFrame:CGRectZero];
                lbl.backgroundColor = [UIColor clearColor];
                lbl.textAlignment = NSTextAlignmentCenter;
                lbl.clipsToBounds = NO;
                lbl.userInteractionEnabled = NO;
                [host addSubview:lbl];
                [gLTCardLabels addObject:lbl];
            }

            UILabel *nl = LTFindInnerNativeTimeLabel(anchor);
            CGFloat wght = gBTWeight;
            UIColor *col = gBTColor ?: [UIColor whiteColor];
            if (nl) {
                UIFont *nf = nl.font;
                CGFloat nw = nf ? LTExtractWghtFromUIFont(nf) : -1.0;
                if (nw >= 50.0 && nw <= 1000.0) wght = nw;
                if (nl.textColor) col = nl.textColor;
            }

            CGFloat fsize = gBTSize * s;
            CGFloat axis = gBTBaseAxis;
            if (axis < 100.0) axis = 100.0;
            if (axis > 500.0) axis = 500.0;
            UIFont *vf = BTMakeVariableFont(fsize, axis, gBTWidth, wght);
            if (!vf) vf = [UIFont systemFontOfSize:fsize weight:UIFontWeightLight];
            CGFloat mn = 0.0, mx = 0.0;
            CGFloat measured = BTMeasureGlyphBounds(vf, &mn, &mx);
            CGFloat topRel = (measured > 0.0 && mx > 0.0) ? mx : fsize * 0.715;
            CGFloat labelH = ceil(BTMaxGlyphHeight(fsize) * 1.10 + fsize * 0.20);
            CGFloat labelW = 272.0 * s;
            CGFloat topPad = fsize * 0.04;

            lbl.btFont = vf;
            lbl.btTopInBounds = topPad;
            lbl.btTopRelBaseline = topRel;
            lbl.btColor = col;
            NSString *t = ltTimeString();
            lbl.text = t;
            lbl.btText = t;
            lbl.frame = CGRectMake(centerX - labelW * 0.5, glyphTopY - topPad, labelW, labelH);
            lbl.hidden = NO;
            lbl.alpha = 1.0;

            LTFadeNativeViewForCard(anchor);
            used++;
        }
        for (NSUInteger k = used; k < gLTCardLabels.count; k++) gLTCardLabels[k].hidden = YES;
        w.hidden = (used == 0);

        static NSUInteger sLastCardCount = 999;
        static NSTimeInterval sLastCardLog = 0.0;
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        if (used != sLastCardCount || now - sLastCardLog > 15.0) {
            sLastCardCount = used;
            sLastCardLog = now;
            writeLog([NSString stringWithFormat:@"[LTCardPreview] v199 预览卡片拉长时间渲染中：卡片数=%lu HGHT=%.0f", (unsigned long)used, gBTBaseAxis]);
        }
    } @catch (__unused NSException *e) {}
}

// 提升态坐标补偿：以原生时间框 gLTNativeTitleBox 为唯一锚点（水平中心对齐框中心、顶部对齐框顶部）
static void LTClockPreviewComputeOffsets(UIView *host) {
    if (!host) return;
    UIView *nb = gLTNativeTitleBox;
    if (nb && gLTNativeTitleBoxHasOrig && nb.window && !nb.hidden && nb.alpha > 0.05) {
        CGRect box = [nb convertRect:nb.bounds toView:host];
        if (isfinite(box.origin.x) && isfinite(box.origin.y) && box.size.width > 10.0) {
            CGFloat screenCX = [UIScreen mainScreen].bounds.size.width * 0.5;
            gLTClockLiftDX = CGRectGetMidX(box) - screenCX;
            gLTClockLiftDY = box.origin.y - gBTBaseTopY;
            return;
        }
    }
    gLTClockLiftDX = 0.0;
    gLTClockLiftDY = 0.0;
}


// 只收集“编辑层作用域内”的原生短时钟视图（scoped 数组），不遍历全窗口、不做全窗口文本兜底
static void LTClockPreviewCollectScopedClocks(NSMutableArray *scoped) {
    if (!scoped) return;
    UIView *nb = gLTNativeTitleBox;
    if (!LTClockPreviewGateActive() || !nb) return;
    @try {
        // 作用域根：优先 PREditor 根控制器 view（且包含原生时间框），否则取原生框上层局部容器
        UIView *scopeRoot = nil;
        id preVC = gLTPreEditorRootVC;
        if (preVC && [preVC isKindOfClass:[UIViewController class]]) {
            UIViewController *vc = (UIViewController *)preVC;
            if (vc.isViewLoaded && vc.view && (vc.view == nb || [nb isDescendantOfView:vc.view])) {
                scopeRoot = vc.view;
            }
        }
        if (!scopeRoot) {
            // 向上找能同时包含原生时间框与原生时钟的最近容器（限制在 5 层内，不取整棵 window 根）
            UIView *anc = nb.superview;
            int up = 0;
            UIView *fallbackRoot = nb.superview ?: nb;
            while (anc && up++ < 5 && anc != nb.window && anc != gContainer) {
                if (!gLTOverlayWindow || ![anc isDescendantOfView:gLTOverlayWindow]) {
                    NSMutableArray *probe = [NSMutableArray array];
                    NSMutableArray *stk = [NSMutableArray arrayWithObject:anc];
                    NSInteger pb = 0;
                    while (stk.count && pb++ < 400) {
                        UIView *v = [stk lastObject]; [stk removeLastObject];
                        if (v != nb && v != scopeRoot && !LTClockPreviewIsOwnView(v) && LTClockPreviewMatchesNativeClock(v)) {
                            CGRect vr = [v convertRect:v.bounds toView:nil];
                            if (vr.size.height > 10.0 && vr.size.height < 230.0) { [probe addObject:v]; break; }
                        }
                        [stk addObjectsFromArray:v.subviews];
                    }
                    if (probe.count > 0) scopeRoot = anc;
                }
                anc = anc.superview;
            }
            if (!scopeRoot) scopeRoot = fallbackRoot;
        }
        if (!scopeRoot) return;
        // 作用域内时钟还需位于原生时间框附近，双保险防止误伤卡片/其它区域时间文本
        CGRect boxInWin = [nb convertRect:nb.bounds toView:nil];
        CGRect boxNear = CGRectInset(boxInWin, -60.0, -90.0);
        NSMutableArray *stk = [NSMutableArray arrayWithObject:scopeRoot];
        NSInteger budget = 0;
        while (stk.count && budget++ < 1500) {
            UIView *v = [stk lastObject]; [stk removeLastObject];
            if (!v || LTClockPreviewIsOwnView(v)) continue;
            // 绝不隐藏原生时间框自身或它的祖先容器
            if (v != nb && ![nb isDescendantOfView:v] && LTClockPreviewMatchesNativeClock(v)) {
                CGRect vr = [v convertRect:v.bounds toView:nil];
                if (vr.size.width >= 30.0 && vr.size.height >= 14.0 && vr.size.height < 230.0 &&
                    CGRectIntersectsRect(vr, boxNear)) {
                    [scoped addObject:v];
                    continue;   // 命中叶子时钟后不再深入其内部子标签，避免重复处理父子视图
                }
            }
            [stk addObjectsFromArray:v.subviews];
        }
    } @catch (__unused NSException *e) {}
}

static void LTClockPreviewHideNativeClocks(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ LTClockPreviewHideNativeClocks(); });
        return;
    }
    @try {
        if (!LTClockPreviewGateActive()) return;
        if (!gLTClockPreviewHiddenViews) gLTClockPreviewHiddenViews = [NSHashTable weakObjectsHashTable];
        NSMutableArray *scoped = [NSMutableArray array];
        LTClockPreviewCollectScopedClocks(scoped);
        NSUInteger newly = 0;
        for (UIView *v in scoped) {
            if (!v || LTClockPreviewIsOwnView(v)) continue;
            if (!v.hidden) {
                v.hidden = YES;
                if (![gLTClockPreviewHiddenViews containsObject:v]) {
                    [gLTClockPreviewHiddenViews addObject:v];
                    newly++;
                }
            } else if ([gLTClockPreviewHiddenViews containsObject:v]) {
                v.hidden = YES;   // 已记录在本会话隐藏表中的保持隐藏
            }
        }
        if (newly > 0) {
            writeLog([NSString stringWithFormat:@"[LTClockPreview] 197 隐藏编辑层原生时钟 scoped=%lu 新增隐藏=%lu 累计=%lu",
                      (unsigned long)scoped.count, (unsigned long)newly, (unsigned long)gLTClockPreviewHiddenViews.allObjects.count]);
        }
    } @catch (__unused NSException *e) {}
}

static void LTClockPreviewRestoreNativeClocks(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ LTClockPreviewRestoreNativeClocks(); });
        return;
    }
    @try {
        NSUInteger cnt = 0;
        for (UIView *v in [gLTClockPreviewHiddenViews allObjects]) {
            if (v && !LTClockPreviewIsOwnView(v) && v.hidden) {
                v.hidden = NO;
                cnt++;
            }
        }
        [gLTClockPreviewHiddenViews removeAllObjects];
        writeLog([NSString stringWithFormat:@"[LTClockPreview] 197 恢复编辑层原生时钟：恢复 %lu 个视图", (unsigned long)cnt]);
    } @catch (__unused NSException *e) {}
}

// 将 gHourLabel 从原容器（CSProminentDisplayView 链下的 gContainer）临时提升到 overlay window 顶层，
// 并记录「容器→宿主」平移补偿 gLTClockLiftDX/DY。
static void LTClockPreviewLiftToOverlay(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ LTClockPreviewLiftToOverlay(); });
        return;
    }
    @try {
        if (!LTClockPreviewGateActive() || !gHourLabel || !gContainer || !gLTOverlayWindow) return;
        UIView *host = gLTOverlayWindow.rootViewController.view;
        if (!host) return;
        UIView *origSuper = gLTClockPreviewOrigSuper ?: gContainer;
        BOOL wasLifted = gLTClockPreviewLifted;

        if (!gLTClockPreviewLifted) {
            UIView *curSuper = gHourLabel.superview;
            gLTClockPreviewOrigSuper = curSuper ?: gContainer;
            if (curSuper) {
                NSUInteger idx = [curSuper.subviews indexOfObject:gHourLabel];
                gLTClockPreviewOrigIndex = (idx == NSNotFound) ? curSuper.subviews.count : idx;
            } else {
                gLTClockPreviewOrigIndex = 0;
            }
            origSuper = gLTClockPreviewOrigSuper ?: gContainer;
        }

        BOOL moved = (gHourLabel.superview != host);
        if (moved) {
            [host addSubview:gHourLabel];   // 跨父视图迁移到 overlay 顶层
            if (gLTOverlayWindow.ltHandleView) [host bringSubviewToFront:gLTOverlayWindow.ltHandleView];
        }
        gLTClockPreviewLifted = YES;
        gHourLabel.hidden = NO;
        if (gHourLabel.alpha < 0.99) gHourLabel.alpha = 1.0;
        gHourLabel.layer.affineTransform = CGAffineTransformIdentity;

        // 直接用原生时间框 rect 计算补偿，BTApplyTimeLayout 按“顶部固定、只改高度”重排
        LTClockPreviewComputeOffsets(host);
        BTApplyTimeLayout(gBTBaseAxis, gBTBaseTopY);

        static NSTimeInterval sLastLiftLog = 0.0;
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        if (!wasLifted || moved || now - sLastLiftLog > 1.5) {
            sLastLiftLog = now;
            writeLog([NSString stringWithFormat:@"[LTClockPreview] 197 时钟预览已提升到 overlay：home=%@ 补偿 =(%.2f,%.2f)",
                      NSStringFromClass([origSuper class]) ?: @"?", gLTClockLiftDX, gLTClockLiftDY]);
        }
    } @catch (__unused NSException *e) {
        writeLog([NSString stringWithFormat:@"[LTClockPreview] 提升时钟异常：%@", e]);
    }
}

static void LTClockPreviewRestoreToContainer(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ LTClockPreviewRestoreToContainer(); });
        return;
    }
    if (!gLTClockPreviewLifted) return;
    @try {
        UIView *origSuper = gLTClockPreviewOrigSuper;
        gLTClockPreviewLifted = NO;
        gLTClockLiftDX = 0.0;
        gLTClockLiftDY = 0.0;

        if (!origSuper || !origSuper.superview) origSuper = gContainer;
        if (origSuper && gHourLabel) {
            if (gHourLabel.superview != origSuper) {
                NSUInteger idx = gLTClockPreviewOrigIndex;
                if (idx > origSuper.subviews.count) idx = origSuper.subviews.count;
                [origSuper insertSubview:gHourLabel atIndex:idx];
            }
            gHourLabel.layer.affineTransform = CGAffineTransformIdentity;
            if (gHourLabel.hidden) gHourLabel.hidden = NO;
            BTApplyTimeLayout(gBTBaseAxis, gBTBaseTopY);
        }
    } @catch (__unused NSException *e) {
        writeLog([NSString stringWithFormat:@"[LTClockPreview] 放回原容器异常：%@", e]);
    }
}

// 统一收预览：插件时钟放回锁屏容器 + 恢复编辑层原生短时钟（不改 HGHT，定格当前长度）
static void LTClockPreviewTeardown(void) {
    LTClockPreviewRestoreToContainer();
    writeLog(@"[LTClockPreview] 197 时钟预览已归位（回容器）");
    LTClockPreviewRestoreNativeClocks();
}

static void LTRectOverlayHide(void) {
    @try {
        if (gLTOverlayWindow) {
            if (gLTOverlayWindow.ltHandleView) gLTOverlayWindow.ltHandleView.hidden = YES;
            gLTOverlayWindow.hidden = YES;
        }
    } @catch (__unused NSException *e) {}
}

static void LTRectOverlaySync(BOOL updateLevel) {
    if (!LTClockPreviewGateActive() || !gHourLabel || gTimeActive != 2) {
        LTRectOverlayHide();
        return;
    }
    @try {
        if (!LTRectEnsureOverlay()) return;
        LTRectPassThroughWindow *w = gLTOverlayWindow;
        if (!w) return;
        UIView *host = w.rootViewController.view;
        if (!host) { LTRectOverlayHide(); return; }

        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        if (updateLevel || now - gLTLastOverlayLevelAt > 0.6) {
            gLTLastOverlayLevelAt = now;
            CGFloat topLevel = w.windowLevel;
            UIWindowScene *ws = w.windowScene;
            for (UIWindow *ow in LTVisibleSceneWindows()) {
                if (!ow || ow == w) continue;
                const char *cn = class_getName([ow class]);
                if (cn && strstr(cn, "Keyboard")) continue;
                if (ow.windowScene != ws && ws != nil) continue;
                if (ow.bounds.size.height < 200.0) continue;
                if (ow.windowLevel > topLevel) topLevel = ow.windowLevel;
            }
            if (w.windowLevel < topLevel + 1.0 || w.windowLevel > topLevel + 50.0) {
                w.windowLevel = topLevel + 1.0;
            }
        }

        // 每拍严格顺序：先隐藏编辑层作用域内的原生时钟，再 lift 插件时钟到原生时间框位置
        LTClockPreviewHideNativeClocks();
        LTClockPreviewLiftToOverlay();

        LTDiscoverNativeTitleBox(nil, w);
        CGFloat maxX = 303.0, maxY = 176.0;
        BOOL hasNative = LTComputeBoxCornerAndStretch(w, &maxX, &maxY);

        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        w.ltHandleView.frame = CGRectMake(maxX - 36.0, maxY - 36.0, 44.0, 44.0);
        w.ltHandleView.hidden = NO;
        [CATransaction commit];
        w.hidden = NO;

        static NSTimeInterval sLastGeomLog = 0;
        if (now - sLastGeomLog > 2.5) {
            sLastGeomLog = now;
            writeLog([NSString stringWithFormat:@"[NATIVE-EDIT] v200 把手贴合原生框: nativeBox=%d corner=(%.1f,%.1f) HGHT=%.0f",
                      hasNative ? 1 : 0, maxX, maxY, gBTBaseAxis]);
        }
    } @catch (__unused NSException *e) {}
}

static void LTExitNativeEditSession(NSString *reason) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ LTExitNativeEditSession(reason); });
        return;
    }
    BOOL hasHidden = (gLTClockPreviewHiddenViews && gLTClockPreviewHiddenViews.allObjects.count > 0);
    if (!gLTNativeEditActive && !gLTClockPreviewLifted && !hasHidden) {
        LTRectOverlayHide();
        return;
    }
    BOOL wasCancel = gLTExitIsCancel;
    gLTExitIsCancel = NO;
    // 完成与取消都以当前 HGHT 定格退出预览（不回滚当前长度）
    gShrinkAxis = gBTBaseAxis;
    gShrinkTargetAxis = gBTBaseAxis;
    gShrinkAnimating = NO;
    gLTPersistOnExitDirty = NO;

    // 顺序严格：先 LTClockPreviewTeardown 收预览（回容器+恢复原生时钟），再 LTRestoreNativeTitleBox 还原外框
    LTClockPreviewTeardown();
    gLTClockPreviewGoneSince = 0.0;
    LTRestoreNativeTitleBox();
    if (!wasCancel) {
        LTPersistNativeParams(reason);
    } else {
        writeLog([NSString stringWithFormat:@"[NATIVE-EDIT] 退出原生编辑(%@)(取消)：当前HGHT=%.1f 定格不落盘", reason ?: @"", gBTBaseAxis]);
    }
    gLTNativeEditActive = NO;
    gLTNativeEditUntil = 0.0;
    gLTPanUntil = 0.0;
    gLTPanActive = NO;
    gLTNativeWeightOverride = -1.0;
    gLTNativeColorOverride = nil;
    gShrinkEnabled = YES;
    gLTEditEntryAxis = -1.0;
    gLTManualExitUntil = 0.0;
    // 最后隐藏 overlay（连把手一起隐藏）
    LTRectOverlayHide();
    LTRestoreCardPreviews();
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gLockVisible) {
            applyStyles();
            refreshTexts();
            startTimerIfNeeded();
        }
    });
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge CFStringRef)kPrefsChangedNotification, NULL, NULL, YES);
}

static void LTEnterNativeEditSession(NSString *reason) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ LTEnterNativeEditSession(reason); });
        return;
    }
    if (!LTNativeFeatureOn() || !prefEnabled() || gTimeActive != 2) return;
    if (!LTClockPreviewGateActive()) return;
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    gLTLastEditorSeenAt = now;
    gLTNativeEditUntil = now + 8.0;
    BOOL wasActive = gLTNativeEditActive;
    gLTNativeEditActive = YES;
    gShrinkEnabled = NO;
    if (!wasActive) {
        gLTEditEntryAxis = gBTBaseAxis;
        gLTExitIsCancel = NO;
        LTRestoreCardPreviews();         // 进入编辑时收起卡片静态预览层，避免重影
        gShrinkAnimating = NO;
        BTShrinkStopLink();
        gAltWeightCur = 0.0;
        gLTPersistOnExitDirty = NO;
        gLTStyleChangedThisSession = NO;
        writeLog([NSString stringWithFormat:@"[NATIVE-EDIT] 进入原生编辑联动（来源=%@，原生时间框门控通过 v200）", reason ?: @""]);
        LTApplyNativeWeightAndColor(nil, nil, @"enter-poll");
    }
    gLTClockPreviewGoneSince = 0.0;
    // 每拍先 hide 原生时钟、再 lift 插件时钟（统一在 LTRectOverlaySync 内按序执行）
    LTRectOverlaySync(YES);
}

static id LTCurrentTitleStyleConfig(void) {
    id dc = gLTLastProminentDC;
    if (!dc || !sSelTitleStyleCfg) return nil;
    return LTCallObjectGetter(dc, sSelTitleStyleCfg);
}

static void LTNativeEditTick(void) {
    if ([NSThread isMainThread]) {
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        if (now - gLTLastTickAt < 0.18) return;
        gLTLastTickAt = now;
        @try {
            if (!LTNativeFeatureOn() || !prefEnabled() || gTimeActive != 2) {
                if (gLTNativeEditActive || gLTClockPreviewLifted) LTExitNativeEditSession(@"feature-or-mode-off");
                else LTRectOverlayHide();
                LTRestoreCardPreviews();
                return;
            }
            // 先刷新原生时间框句柄，再用唯一门控判定
            LTDiscoverNativeTitleBox(nil, gLTOverlayWindow);
            if (LTClockPreviewGateActive()) {
                if (!gLTNativeEditActive) {
                    LTEnterNativeEditSession(@"native-box-gate-on");
                }
                gLTLastEditorSeenAt = now;
                gLTClockPreviewGoneSince = 0.0;
                if (!gLockVisible) { gLockVisible = YES; startTimerIfNeeded(); }
                if (gContainer && gContainer.hidden && gHourLabel && gHourLabel.superview != gContainer) {
                    gContainer.hidden = NO;
                }
                if (!gLTPanActive) {
                    gShrinkEnabled = NO;
                    if (gShrinkAnimating) { gShrinkAnimating = NO; BTShrinkStopLink(); }
                }
                if (now - gLTLastWeightPollAt >= 0.28) {
                    gLTLastWeightPollAt = now;
                    LTApplyNativeWeightAndColor(nil, nil, @"poll-timeview");
                }
                // 每拍顺序：先隐藏编辑层原生时钟，再 lift 插件时钟并同步把手
                LTClockPreviewHideNativeClocks();
                LTRectOverlaySync(NO);
            } else {
                // 原生时间框门控不成立：立即 teardown，预览与把手一律不显示
                if (gLTNativeEditActive || gLTClockPreviewLifted ||
                    (gLTClockPreviewHiddenViews && gLTClockPreviewHiddenViews.allObjects.count > 0)) {
                    LTExitNativeEditSession(@"native-box-gate-off");
                } else {
                    LTRectOverlayHide();
                }
                // 壁纸「照片」选择层 / 双卡预览层：只保留卡片封面上用户已设拉长时间的静态渲染
                LTUpdateCardPreviews();
            }
        } @catch (__unused NSException *e) {}
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{ LTNativeEditTick(); });
    }
}

// 点「完成」持久化 HGHT 并立即退出、点「取消」按当前长度定格并立即退出：按顶部按钮文案精确识别
static IMP sOrigAppSendAction = NULL;
static void LTHookAppSendAction(id self, SEL _cmd, SEL action, id target, id sender, UIEvent *event) {
    if (sOrigAppSendAction) ((void (*)(id, SEL, SEL, id, id, UIEvent *))sOrigAppSendAction)(self, _cmd, action, target, sender, event);
    @try {
        if (!gLTNativeEditActive || !prefEnabled() || gTimeActive != 2) return;
        if (!sender || ![sender isKindOfClass:[UIControl class]] || ![sender isKindOfClass:[UIView class]]) return;
        NSString *title = nil;
        SEL ctSel = NSSelectorFromString(@"currentTitle");
        if ([sender respondsToSelector:ctSel]) {
            Method m = class_getInstanceMethod([sender class], ctSel);
            char rt[8] = {0};
            if (m) method_getReturnType(m, rt, sizeof(rt));
            if (m && rt[0] == '@') {
                id v = ((id (*)(id, SEL))objc_msgSend)(sender, ctSel);
                if ([v isKindOfClass:[NSString class]]) title = (NSString *)v;
            }
        }
        if (title.length == 0 && [sender isKindOfClass:[UILabel class]]) title = nil;
        if (title.length == 0) {
            id al = LTCallObjectGetter(sender, @selector(accessibilityLabel));
            if ([al isKindOfClass:[NSString class]]) title = (NSString *)al;
        }
        title = [title stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        BOOL isDone = ([title isEqualToString:@"完成"] || [title isEqualToString:@"Done"]);
        BOOL isCancel = ([title isEqualToString:@"取消"] || [title isEqualToString:@"Cancel"]);
        if (!isDone && !isCancel) return;
        UIView *sv = (UIView *)sender;
        CGRect sr = [sv convertRect:sv.bounds toView:nil];
        if (sr.origin.y > 170.0 || sr.size.height > 110.0 || sr.size.height < 10.0) return;

        writeLog([NSString stringWithFormat:@"[LTClockPreview] v199 捕获编辑页按钮点击：%@ sel=%@ frame=%@",
                  title, NSStringFromSelector(action), NSStringFromCGRect(sr)]);
        gLTExitIsCancel = isCancel;
        dispatch_async(dispatch_get_main_queue(), ^{
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (gLTNativeEditActive) LTExitNativeEditSession(isCancel ? @"tap-cancel" : @"tap-done");
            });
        });
    } @catch (__unused NSException *e) {}
}

// —— Hook IMP（纯 runtime method_setImplementation） ——
static IMP sOrigVCViewWillAppear = NULL;
static IMP sOrigVCViewDidDisappear = NULL;
static IMP sOrigStylingFromConfig = NULL;
static IMP sOrigProminentSetTextColor = NULL;
static IMP sOrigTimeUpdateTimeString = NULL;
static IMP sOrigPreEditorReticle = NULL;
static IMP sOrigPreEditorViewDidLoad = NULL;

static void LTSwizzleMethodWithIMP(Class cls, SEL sel, IMP newImp, IMP *outOrig) {
    if (!cls || !sel || !newImp || !outOrig) return;
    unsigned int mc = 0;
    Method *list = class_copyMethodList(cls, &mc);
    Method found = NULL;
    for (unsigned int i = 0; i < mc; i++) {
        if (method_getName(list[i]) == sel) { found = list[i]; break; }
    }
    if (list) free(list);
    if (!found) return;
    IMP cur = method_getImplementation(found);
    if (cur == newImp) return;
    *outOrig = cur;
    method_setImplementation(found, newImp);
}

static void LTHookVCViewWillAppear(id self, SEL _cmd, BOOL animated) {
    if (sOrigVCViewWillAppear) ((void (*)(id, SEL, BOOL))sOrigVCViewWillAppear)(self, _cmd, animated);
    @try {
        // v199：不再凭 VC 类名直接进入会话，统一交给 0.3s tick 用原生时间框状态判定
        if (LTClassObjMatches([self class], NO, YES)) {
            gLTLastEditorSeenAt = [[NSDate date] timeIntervalSince1970];
        }
    } @catch (__unused NSException *e) {}
}

static void LTHookVCViewDidDisappear(id self, SEL _cmd, BOOL animated) {
    if (sOrigVCViewDidDisappear) ((void (*)(id, SEL, BOOL))sOrigVCViewDidDisappear)(self, _cmd, animated);
}

static void LTHookStylingFromConfig(id self, SEL _cmd, id cfg, id bundleURL, id role) {
    if (sOrigStylingFromConfig) ((void (*)(id, SEL, id, id, id))sOrigStylingFromConfig)(self, _cmd, cfg, bundleURL, role);
    @try {
        if (!prefEnabled() || gTimeActive != 2 || !LTNativeFeatureOn()) return;
        gLTLastProminentDC = self;
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        BOOL alreadyEditing = gLTNativeEditActive || LTTimeBoxEditStateActive(YES);
        if (!alreadyEditing || now < gLTManualExitUntil) return;
        gLTLastStyleSignalAt = now;
        gLTLastEditorSeenAt = now;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!prefEnabled() || gTimeActive != 2 || !LTNativeFeatureOn()) return;
            if (!gLTNativeEditActive && !LTTimeBoxEditStateActive(YES)) return;
            if (!gLTNativeEditActive) LTEnterNativeEditSession(@"styling-callback");
            LTApplyNativeWeightAndColor(cfg, nil, @"styling-hook");
        });
    } @catch (__unused NSException *e) {}
}

static void LTHookProminentSetTextColor(id self, SEL _cmd, UIColor *color) {
    if (sOrigProminentSetTextColor) ((void (*)(id, SEL, UIColor *))sOrigProminentSetTextColor)(self, _cmd, color);
    @try {
        if (!prefEnabled() || gTimeActive != 2 || !LTNativeFeatureOn() || !color) return;
        gLTLastProminentDC = self;
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        BOOL alreadyEditing = gLTNativeEditActive || LTTimeBoxEditStateActive(YES);
        if (!alreadyEditing || now < gLTManualExitUntil) return;
        gLTLastStyleSignalAt = now;
        gLTLastEditorSeenAt = now;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!prefEnabled() || gTimeActive != 2 || !LTNativeFeatureOn()) return;
            if (!gLTNativeEditActive && !LTTimeBoxEditStateActive(YES)) return;
            if (!gLTNativeEditActive) LTEnterNativeEditSession(@"setTextColor");
            LTApplyNativeWeightAndColor(nil, color, @"setTextColor");
        });
    } @catch (__unused NSException *e) {}
}

static void LTHookTimeUpdateTimeString(id self, SEL _cmd) {
    if (sOrigTimeUpdateTimeString) ((void (*)(id, SEL))sOrigTimeUpdateTimeString)(self, _cmd);
    @try {
        gLTNativeTimeViewCache = self;
        if (!gLTNativeEditActive || !prefEnabled() || gTimeActive != 2 || !LTNativeFeatureOn()) return;
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        if (now - gLTLastWeightPollAt < 0.05) return;
        gLTLastWeightPollAt = now;
        __weak id weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!gLTNativeEditActive || !prefEnabled() || gTimeActive != 2) return;
            id tv = weakSelf ?: LTFindNativeTimeView();
            NSString *src = nil;
            UIFont *f = LTFontFromNativeTimeView(tv, &src);
            CGFloat w = LTExtractWghtFromUIFont(f);
            if (w >= 50.0 && w <= 1000.0 && (gLTNativeWeightOverride < 0.0 || fabs(w - gBTWeight) >= 1.0)) {
                gBTWeight = w;
                gLTNativeWeightOverride = w;
                gLTLastStyleSignalAt = [[NSDate date] timeIntervalSince1970];
                LTReapplyBTVisualNow();
                LTRectOverlaySync(NO);
                writeLog([NSString stringWithFormat:@"[NATIVE-EDIT] _updateTimeString 同步字重 wght=%.1f (src=%@ font=%@)",
                          w, src ?: @"", f.fontName ?: @""]);
            }
        });
    } @catch (__unused NSException *e) {}
}

static void LTHookPreEditorReticle(id self, SEL _cmd) {
    if (sOrigPreEditorReticle) ((void (*)(id, SEL))sOrigPreEditorReticle)(self, _cmd);
    @try {
        gLTPreEditorRootVC = self;
        if ([NSThread isMainThread]) {
            LTDiscoverNativeTitleBox(self, gLTOverlayWindow);
            if (gLTNativeEditActive) LTRectOverlaySync(NO);
        }
        UIViewController *vc = (UIViewController *)self;
        if (!vc.isViewLoaded || !vc.view || !vc.view.window) return;
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        gLTLastEditorSeenAt = now;
        if (now - gLTLastWeightPollAt > 0.25 && gLTNativeEditActive) {
            gLTLastWeightPollAt = now;
            LTApplyNativeWeightAndColor(nil, nil, @"reticle-poll");
        }
        if (!gLTNativeEditActive) {
            static NSTimeInterval sLastEnterReq = 0;
            if (now - sLastEnterReq > 0.8) {
                sLastEnterReq = now;
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (prefEnabled() && gTimeActive == 2 && LTNativeFeatureOn() && LTTimeBoxEditStateActive(YES)) {
                        LTEnterNativeEditSession(@"reticle-edit-check");
                    }
                });
            }
        }
    } @catch (__unused NSException *e) {}
}

static void LTHookPreEditorViewDidLoad(id self, SEL _cmd) {
    if (sOrigPreEditorViewDidLoad) ((void (*)(id, SEL))sOrigPreEditorViewDidLoad)(self, _cmd);
    @try {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (prefEnabled() && gTimeActive == 2 && LTNativeFeatureOn() && LTTimeBoxEditStateActive(YES)) {
                LTEnterNativeEditSession(@"preeditor-didload-edit-check");
            }
        });
    } @catch (__unused NSException *e) {}
}

static void LTNativeLockStateCb(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *info, CFDictionaryRef userInfo) {
    (void)center; (void)observer; (void)name; (void)info; (void)userInfo;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!gLTPanActive && !LTNativeEditorCurrentlyVisible()) {
            if (gLTNativeEditActive || gLTClockPreviewLifted) {
                LTExitNativeEditSession(@"darwin-lockstate");
            }
        } else if (gLTNativeEditActive && !gLTPanActive) {
            // 锁屏过渡动画中编辑视图可能短暂仍报可见：标记消失起点，交给 4s 计时兜底结束会话
            gLTClockPreviewGoneSince = [[NSDate date] timeIntervalSince1970];
        }
    });
}

static void LTStartNativeTimer(void) {
    if (gLTNativeTimer) return;
    gLTNativeTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(gLTNativeTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                              (int64_t)(0.3 * NSEC_PER_SEC), (int64_t)(0.05 * NSEC_PER_SEC));
    dispatch_source_set_event_handler(gLTNativeTimer, ^{ LTNativeEditTick(); });
    dispatch_resume(gLTNativeTimer);
}

static void LTAttachNativeEditIntegration(void) {
    if ([NSThread isMainThread]) {
        @try {
            LTStartNativeTimer();
            if (gLTNativeHooksInstalled) return;
            gLTNativeHooksInstalled = YES;

            sSelTitleStyleCfg = NSSelectorFromString(@"titleStyleConfiguration");
            sSelFont = NSSelectorFromString(@"font");
            sSelFontWeight = NSSelectorFromString(@"fontWeight");
            sSelColor = NSSelectorFromString(@"color");
            sSelTextColor = NSSelectorFromString(@"textColor");

            LTSwizzleMethodWithIMP([UIApplication class], @selector(sendAction:to:from:forEvent:), (IMP)LTHookAppSendAction, &sOrigAppSendAction);
            writeLog([NSString stringWithFormat:@"[LTClockPreview] v199 UIApplication sendAction hook=%d", sOrigAppSendAction != NULL]);

            Class vcCls = [UIViewController class];
            LTSwizzleMethodWithIMP(vcCls, @selector(viewWillAppear:), (IMP)LTHookVCViewWillAppear, &sOrigVCViewWillAppear);
            LTSwizzleMethodWithIMP(vcCls, @selector(viewDidDisappear:), (IMP)LTHookVCViewDidDisappear, &sOrigVCViewDidDisappear);
            writeLog([NSString stringWithFormat:@"[NATIVE-EDIT] VC 基类 hook 装配: willAppear=%d didDisappear=%d",
                      sOrigVCViewWillAppear != NULL, sOrigVCViewDidDisappear != NULL]);

            Class dcCls = NSClassFromString(@"CSProminentDisplayViewController");
            if (dcCls) {
                SEL stylingSel = NSSelectorFromString(@"pr_setStylingFromTitleStyleConfiguration:withExtensionBundleURL:forRole:");
                LTSwizzleMethodWithIMP(dcCls, stylingSel, (IMP)LTHookStylingFromConfig, &sOrigStylingFromConfig);
                if (sOrigStylingFromConfig) {
                    writeLog(@"[NATIVE-EDIT] 已 hook 样式下发方法 pr_setStylingFromTitleStyleConfiguration:...");
                } else {
                    writeLog(@"[NATIVE-EDIT] StylingFromTitleStyleConfiguration 非本类直接实现，跳过（字重走 timeView 通道）");
                }
                LTSwizzleMethodWithIMP(dcCls, @selector(setTextColor:), (IMP)LTHookProminentSetTextColor, &sOrigProminentSetTextColor);
                writeLog([NSString stringWithFormat:@"[NATIVE-EDIT] setTextColor hook=%d", sOrigProminentSetTextColor != NULL]);
            } else {
                writeLog(@"[NATIVE-EDIT] CSProminentDisplayViewController 类未找到");
            }

            Class tvCls = NSClassFromString(@"CSProminentTimeView");
            if (tvCls) {
                LTSwizzleMethodWithIMP(tvCls, NSSelectorFromString(@"_updateTimeString"), (IMP)LTHookTimeUpdateTimeString, &sOrigTimeUpdateTimeString);
                writeLog([NSString stringWithFormat:@"[NATIVE-EDIT] CSProminentTimeView _updateTimeString hook=%d baseFont=%d primaryFont=%d",
                          sOrigTimeUpdateTimeString != NULL,
                          class_getInstanceMethod(tvCls, NSSelectorFromString(@"baseFont")) != NULL,
                          class_getInstanceMethod(tvCls, NSSelectorFromString(@"primaryFont")) != NULL]);
            } else {
                writeLog(@"[NATIVE-EDIT] CSProminentTimeView 类未找到");
            }

            Class preCls = NSClassFromString(@"PREditorRootViewController");
            if (preCls) {
                LTSwizzleMethodWithIMP(preCls, NSSelectorFromString(@"updateReticleViewFrames"), (IMP)LTHookPreEditorReticle, &sOrigPreEditorReticle);
                LTSwizzleMethodWithIMP(preCls, @selector(viewDidLoad), (IMP)LTHookPreEditorViewDidLoad, &sOrigPreEditorViewDidLoad);
                writeLog([NSString stringWithFormat:@"[NATIVE-EDIT] PREditorRootViewController reticle=%d didLoad=%d",
                          sOrigPreEditorReticle != NULL, sOrigPreEditorViewDidLoad != NULL]);
            } else {
                writeLog(@"[NATIVE-EDIT] PREditorRootViewController 类未找到");
            }

            CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL,
                &LTNativeLockStateCb, CFSTR("com.apple.springboard.lockstate"), NULL,
                CFNotificationSuspensionBehaviorDeliverImmediately);
            writeLog(@"[NATIVE-EDIT] v196 原生编辑联动 hook 装配完成（原生框高度同步+右下弯钩把手穿透window，无自绘外框 + timeView字重/颜色 + 独立定时器）");
        } @catch (__unused NSException *e) {
            writeLog([NSString stringWithFormat:@"[NATIVE-EDIT] hook 装配异常：%@", e]);
        }
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{ LTAttachNativeEditIntegration(); });
    }
}

static void applyStyles(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ applyStyles(); });
        return;
    }

    NSDictionary *prefs = loadPrefs();
    BOOL masterOn = prefEnabled();
    if (!masterOn) {
        // 关闭总开关：隐藏自定义容器，恢复系统原生时间/日期/星期、小组件、锁头与附加元素
        BTShrinkStopLink();   // 停掉时间2的通知/音乐回缩每帧动画，避免隐藏后空转
        LTGlassRemoveAll();
        gContainer.hidden = YES;
        restoreNativeTime();
        restoreDateWeekNative();
        restoreAllWidgetFrames();
        restoreLockScreenExtras();
        return;
    }

    if (!gFontMap) registerCustomFonts();
    ensureContainer();
    relinkIfNeeded();
    if (!gContainer) return;

    gContainer.hidden = NO;
    [gContainer.superview bringSubviewToFront:gContainer];

    CGFloat containerW = gContainer.bounds.size.width;

    // 日期 / 星期总开关（默认开启）：关闭仅恢复原生日期和星期，时间标签 / 自定义文本 / widget / 锁头照常
    gDateWeekEnabled = (readInt(prefs, @"DateWeekEnabled", 1) != 0);
    // 日期 / 星期共用英文开关；兼容旧独立 DateEnglish / WeekEnglish（任一为 1 视为开启）
    int de = readInt(prefs, @"DateWeekEnglish", readInt(prefs, @"DateEnglish", 0));
    int we = readInt(prefs, @"WeekEnglish", 0);
    gDateWeekEnglish = (de == 1 || we == 1);
    // 去月日开关（中文模式）：与英文开关互斥——英文开启时本开关自动失效（强制按英文显示）
    gDateCompact = (readInt(prefs, @"DateCompact", 0) != 0) && !gDateWeekEnglish;

    // ===================== 时间1 / 时间2 互锁三态（合并自 LockTime v1.1.0-6 + BigTime v39） =====================
    // mode：0=都关（恢复原生）；1=时间1 普通自定义时间（LockTime 原能力，可拆分/双段样式/自定义字体）；
    //       2=时间2 axs66 可变字体大时间（高度/宽度/粗细/字号/顶部/颜色，通知音乐碰撞回缩默认开启且不暴露开关）。
    gTimeActive = resolveTimeMode(prefs);
    gTimeSplit = (gTimeActive == 1 && (readInt(prefs, @"TimeSplit", 0) == 1));
    // 175：时间1 音乐大封面/通知遮挡时切换 compact 横排（默认开启，独立于时间2）
    gTime1Compact = (readInt(prefs, @"Time1Compact", 1) == 1);

    // 数字字形液态玻璃默认关闭；强度 0~100，缺省 65。
    gLTGlassEnabled = (readInt(prefs, @"GlassEnabled", 0) == 1);
    CGFloat glassStrengthPct = readFloat(prefs, @"GlassStrength", 65.0);
    if (glassStrengthPct < 0.0) glassStrengthPct = 0.0;
    if (glassStrengthPct > 100.0) glassStrengthPct = 100.0;
    gLTGlassStrength = glassStrengthPct / 100.0;

    // 系统原生小组件垂直偏移与锁头位置缩放（不影响自定义标签）
    readWidgetOffsets();
    sweepWidgetViews();
    hideLockScreenExtras();

    // 时间1 双段样式缓存（仅 mode=1 使用）
    CGFloat hX = 100, hY = 60, mX = 125, mY = 60, hS = 18, mS = 18;
    NSInteger hW = 4, mW = 4;
    UIColor *hColor = nil, *mColor = nil;
    NSString *hFont = @"", *mFont = @"";
    BOOL activeSplit = NO;

    if (gTimeActive == 2) {
        // ===================== 时间2：axs66 可变字体大时间（BigTime v39 已验收） =====================
        // 175：先清掉时间1 compact 引擎可能残留的 transform/center/分钟隐藏/日期滑动，避免污染时间2 布局
        LTAltReset();
        // 出厂默认对齐真机 v39 验收值：HGHT=450 / wdth=100 / wght=400 / 字号=100 / 居中0.5 / 顶部118 / 白。
        CGFloat btHeight = (CGFloat)readFloat(prefs, @"BTHeight", 450.0);   // HGHT 高度轴 100~500
        if (btHeight < 100.0) btHeight = 100.0;
        if (btHeight > 500.0) btHeight = 500.0;
        CGFloat btWidth  = (CGFloat)readFloat(prefs, @"BTWidth", 100.0);    // wdth 宽度轴 60~100
        if (btWidth < 60.0) btWidth = 60.0;
        if (btWidth > 100.0) btWidth = 100.0;
        CGFloat btWeight = (CGFloat)readFloat(prefs, @"BTWeight", 400.0);   // wght 粗细轴 1~1000
        if (btWeight < 1.0) btWeight = 1.0;
        if (btWeight > 1000.0) btWeight = 1000.0;
        if (gLTNativeEditActive && gLTNativeWeightOverride > 0.0) btWeight = gLTNativeWeightOverride;
        CGFloat btSize   = (CGFloat)readFloat(prefs, @"BTFontSize", 100.0); // 字号（真机验收 100）
        CGFloat btCenterX = (CGFloat)readFloat(prefs, @"BTCenterX", 0.5);   // 水平中心比例（面板不暴露，固定默认居中）
        CGFloat btTopY   = (CGFloat)readFloat(prefs, @"BTTopY", 118.0);     // 顶部 Y（pt）
        UIColor *btColor = parseHexColor(prefs[@"BTColorHex"] ?: @"FFFFFF", prefs, @"BTColorHex");
        if (!btColor) btColor = [UIColor whiteColor];
        if (gLTNativeEditActive && gLTNativeColorOverride) btColor = gLTNativeColorOverride;

        // 通知/音乐碰撞回缩：面板不显示开关，默认开启；最短轴固定 100（“其他保持默认”）。
        // 189：原生编辑会话期间强制关闭回缩，避免把手拉出的 HGHT 被碰撞回缩覆盖
        gShrinkEnabled = gLTNativeEditActive ? NO : YES;
        gShrinkHeight = 100.0;

        // 写入渲染缓存（回缩动画每帧复用，不读 plist）
        gBTWidth = btWidth;
        gBTWeight = btWeight;
        gBTSize = btSize;
        gBTCenterX = btCenterX;
        gBTContainerW = containerW;
        gBTColor = btColor;
        gBTBaseAxis = btHeight;
        gBTBaseTopY = btTopY;

        // 碰撞几何：实测基础轴与最短轴下的字形高度（供连续映射反算 HGHT）
        gBTBaseGlyphH = BTMeasureAxisGlyphH(gBTBaseAxis);
        gBTMinGlyphH = BTMeasureAxisGlyphH(gShrinkHeight);
        if (gBTMinGlyphH > gBTBaseGlyphH) gBTMinGlyphH = gBTBaseGlyphH;

        gHourLabel.hidden = NO;
        gMinuteLabel.hidden = YES;

        // 配置变化/锁屏出现时的权威刷新：动画未在跑就直接对齐基础轴（顶部恒为 btTopY，不上移）；
        // 若 displayLink 正在跟手动画，则保留当前 gShrinkAxis，避免打断拖动中的连续回缩。
        if (!gShrinkAnimating) {
            gShrinkAxis = btHeight;
            gShrinkTargetAxis = btHeight;
            gShrinkLastAppliedAxis = -1.0;
        }
        CGFloat renderAxis = gShrinkAnimating ? gShrinkAxis : btHeight;
        BTApplyTimeLayout(renderAxis, btTopY);
        gShrinkLastAppliedAxis = renderAxis;

        // 大封面避让目标：内置 iOS27 compact 横排（不读时间1样式）；每次应用样式先复位 alt 动画
        // （清掉残留 transform/alpha/日期），再重建内置 overlay（默认隐藏，仅大封面动画时淡入）。
        BTAltReset();
        BTAltConfigure();

        static NSString *lastBTKey = nil;
        NSString *curKey = [NSString stringWithFormat:@"%.1f|%.1f|%.1f|%.1f|%.3f|%.1f|%@|shrink%d:%.0f",
                            btHeight, btWidth, btWeight, btSize, btCenterX, btTopY,
                            prefs[@"BTColorHex"] ?: @"",
                            gShrinkEnabled, gShrinkHeight];
        if (![curKey isEqualToString:lastBTKey]) {
            lastBTKey = curKey;
            UIFont *cf = gHourLabel.font;
            writeLog([NSString stringWithFormat:
                @"[BT-STYLE] 时间2 HGHT=%.0f wdth=%.0f wght=%.0f size=%.0f cx=%.3f topY=%.0f color=%@ font=%@ lh=%.1f labelFrame=%@ containerW=%.0f shrink=%d minAxis=%.0f baseGlyphH=%.1f minGlyphH=%.1f renderAxis=%.0f anchor=%@",
                btHeight, btWidth, btWeight, btSize, btCenterX, btTopY,
                prefs[@"BTColorHex"] ?: @"FFFFFF",
                cf.fontName ?: @"SYSTEM-FALLBACK",
                cf.lineHeight, NSStringFromCGRect(gHourLabel.frame), containerW,
                gShrinkEnabled, gShrinkHeight, gBTBaseGlyphH, gBTMinGlyphH, renderAxis,
                gAnchorView ? NSStringFromCGRect(gAnchorView.bounds) : @"nil"]);
        }
        // 锁屏出现/配置刷新后立即轮询一次（内部有节流，首次 gShrinkLastPoll=0 会执行）
        BTShrinkPoll();
    } else if (gTimeActive == 1) {
        // ===================== 时间1：LockTime 普通自定义时间（v1.1.0-6 原逻辑，零回归） =====================
        // 先停掉时间2的回缩动画并清空 BT 自绘通道，让 gHourLabel 回到 UILabel 原生绘制
        BTShrinkStopLink();
        BTShrinkReset();
        // 175：先复位时间1 compact 引擎（清残留 transform/center/日期滑动），再按用户配置重新布局
        LTAltReset();
        if (gTime1Compact && !gLTNativeEditActive) gShrinkEnabled = YES;   // Poll/Tick 检测链需要（门控已按 gTime1Compact 放宽）
        if ([gHourLabel isKindOfClass:[BTTimeLabel class]]) {
            ((BTTimeLabel *)gHourLabel).btText = nil;
            ((BTTimeLabel *)gHourLabel).btFont = nil;
        }

        // 位置 TimeXY：不拆分填 “X,Y”；拆分填 “时钟X,时钟Y/分钟X,分钟Y”（斜杠前时钟后分钟）
        NSArray<NSString *> *xyParts = splitPair(prefs[@"TimeXY"]);
        parseXY(xyParts[0], 100, 60, &hX, &hY);   // 默认与面板一致：100,60
        if (gTimeSplit) {
            parseXY(xyParts[1], hX + 25, hY, &mX, &mY);
        } else {
            mX = hX; mY = hY;
        }
        // 时钟/分钟各自的字号、粗细、颜色、字体（TimeSizeWeight/TimeColorHex/TimeFont 均为双段，前时钟后分钟）。
        // 173：字体独立；174：字号/粗细/颜色也独立。旧配置双段相同，升级后默认与时钟一致，可在面板分别调整。
        readSizeWeightPair(prefs, @"Time", 18, 4, 18, 4, &hS, &hW, &mS, &mW);
        readHexColorPair(prefs, @"Time", &hColor, &mColor);
        readFontPair(prefs, @"Time", &hFont, &mFont);
        activeSplit = gTimeSplit;

        gHourLabel.hidden = NO;
        placeCentered(gHourLabel, hX, hY, hS + 10, containerW);
        gHourLabel.font = resolveTimeLabelFontFile(hFont, hS, hW);
        gHourLabel.layer.affineTransform = CGAffineTransformIdentity;
        LTGlassSetTimeTextColor(gHourLabel, hColor);
        // 175：缓存时间1 标准布局几何（transform 已归位），供 LTAlt 横排测量与 EXIT 精确恢复
        gLTTimeStdCenter = gHourLabel.center;
        gLTTimeSize = hS;

        if (activeSplit) {
            placeCentered(gMinuteLabel, mX, mY, mS + 10, containerW);
            gMinuteLabel.font = resolveTimeLabelFontFile(mFont, mS, mW);
            LTGlassSetTimeTextColor(gMinuteLabel, mColor);
            gMinuteLabel.layer.affineTransform = CGAffineTransformIdentity;
            gMinuteLabel.hidden = NO;
            // 177：缓存分钟标准布局几何，供 LTAlt 拆分双 label 横排测量与 EXIT 精确恢复
            gLTMinStdCenter = gMinuteLabel.center;
            gLTMinSize = mS;
        } else {
            gMinuteLabel.hidden = YES;
        }
        // 177：冒号平时隐藏（compact ENTER 时由 LTAlt 引擎配置字体并淡入）
        if (gColonLabel) {
            gColonLabel.transform = CGAffineTransformIdentity;
            gColonLabel.alpha = 0.0;
            gColonLabel.hidden = YES;
        }
        // 175：时间1 compact 开启时，应用样式后立即扫描一次卡片并唤醒检测（与时间2 末尾 BTShrinkPoll 对齐）
        if (gTime1Compact) BTShrinkPoll();
    } else {
        // ===================== 时间1/时间2 都关闭：隐藏自定义时间，恢复系统原生时间 =====================
        BTShrinkStopLink();
        BTShrinkReset();
        LTAltReset();   // 175：清掉时间1 compact 残留，避免关闭后仍有 transform/日期滑动
        LTGlassRemoveAll();
        if ([gHourLabel isKindOfClass:[BTTimeLabel class]]) {
            ((BTTimeLabel *)gHourLabel).btText = nil;
            ((BTTimeLabel *)gHourLabel).btFont = nil;
        }
        gHourLabel.hidden = YES;
        gMinuteLabel.hidden = YES;
        restoreNativeTime();
    }

    // —— 日期 / 星期 / 农历（同一设置组，共用总开关与英文开关） ——
    if (!gDateWeekEnabled) {
        // 子开关关闭：隐藏自定义日期 / 星期 / 农历标签，恢复原生日期星期；时间等其它功能不受影响
        gDateLabel.hidden = YES;
        gWeekLabel.hidden = YES;
        gLunarLabel.hidden = YES;
        restoreDateWeekNative();
    } else {
        gDateLabel.hidden = NO;
        gWeekLabel.hidden = NO;

        // 日期 / 星期双段：DateXY=“日期X,日期Y/星期X,星期Y”，DateSizeWeight/DateColorHex/DateFont
        // 同理斜杠双值（前日期 / 后星期）；星期段留空 = 用默认（日期右缘 +20、同 Y）
        NSArray<NSString *> *dwp = splitPair(prefs[@"DateXY"]);
        parseXY(dwp[0], 220, 60, &gDateX, &gDateY);   // 默认 220,60（与面板一致）；日期 X 为文本右边缘，右对齐向左延伸
        if (dwp[1].length) {
            parseXY(dwp[1], gDateX + 20, gDateY, &gWeekX, &gWeekY);   // 星期段填写则用填写值
        } else {
            gWeekX = gDateX + 20; gWeekY = gDateY;                    // 留空 = 星期 X 比日期多 20、Y 相同
        }
        NSArray<NSString *> *dws = splitPair(prefs[@"DateSizeWeight"]);
        parseSizeWeight(dws[0], 18, 4, 4, &gDateS, &gDateW);   // 默认 18,4（与面板一致）
        parseSizeWeight(dws[1], 18, 4, 4, &gWeekS, &gWeekW);
        NSArray<NSString *> *dwf = splitPair(prefs[@"DateFont"]);
        gDateFont = fontForFileWeight(dwf[0].length ? dwf[0] : @"", gDateS, weightValue(gDateW));
        gWeekFont = fontForFileWeight(dwf[1].length ? dwf[1] : @"", gWeekS, weightValue(gWeekW));
        NSArray<NSString *> *dwc = splitPair(prefs[@"DateColorHex"]);
        gDateColor = parseHexColor(dwc[0], prefs, @"Date");
        gWeekColor = parseHexColor(dwc[1], prefs, @"Date");

        // 农历（并入日期日历组，独立样式 key，与日期/星期同口径）：
        // LunarEnabled 开关；LunarXY=X,Y（X 为右边缘，右对齐）；LunarSizeWeight=大小,粗细；
        // LunarColorHex=色号,透明度；LunarFont=字体文件名（由面板“选择字体”写入）。
        gLunarEnabled = (readInt(prefs, @"LunarEnabled", 0) == 1);
        readXY(prefs, @"Lunar", gDateX, gDateY + 26, &gLunarX, &gLunarY);
        readSizeWeight(prefs, @"Lunar", 16, 4, &gLunarS, &gLunarW);
        gLunarFont = resolveLabelFont(prefs, @"Lunar", gLunarS, gLunarW);
        gLunarColor = readHexColor(prefs, @"Lunar");

        // 星期前缀（可自定义，默认“周”；英文时忽略前缀）
        id wp = prefs[@"WeekPrefix"];
        gWeekPrefix = ([wp isKindOfClass:[NSString class]] && [(NSString *)wp length]) ? wp : @"周";

        layoutDateWeekViews(containerW);
    }

    // —— 自定义文本（内容可在面板填写；留空则不显示；XY 合并项 “X,Y”）；时间1/时间2 下均保留 ——
    id ct = prefs[@"CustomText"];
    gCustomText = ([ct isKindOfClass:[NSString class]]) ? ct : @"";
    CGFloat cX, cY, cS;
    NSInteger cW;
    readXY(prefs, @"Custom", 40, 220, &cX, &cY);
    readSizeWeight(prefs, @"Custom", 24, 4, &cS, &cW);
    placeCentered(gCustomLabel, cX, cY, cS + 10, containerW);
    gCustomLabel.font = resolveLabelFont(prefs, @"Custom", cS, cW);
    gCustomLabel.textColor = readHexColor(prefs, @"Custom");

    LTAttachNativeEditIntegration();
    refreshTexts();
    writeLog([NSString stringWithFormat:
        @"[STYLE] 时间模式=%ld(0关/1时间1/2时间2) 拆分=%d 日期星期=%d 农历=%d 日期星期EN=%d 锁头(x=%.0f,y=%.0f,scale=%.2f)",
        (long)gTimeActive, gTimeSplit, gDateWeekEnabled, gLunarEnabled,
        gDateWeekEnglish, gLockX, gLockY, gLockScale]);
}

// ===================== 定时器（GCD，仅锁屏可见时运行，主线程队列） =====================
static NSInteger gExtraTick = 0;
static void startTimerIfNeeded(void) {
    if (gTimer || !gLockVisible) return;
    gTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    // 0.12s 高频：每 tick 只重放已缓存 widget / 锁头指针（轻量、不读盘、不全树遍历），
    // 压住解锁失败状态切换时系统重置 frame 造成的一帧闪回；全树发现新实例与附加元素隐藏降频。
    dispatch_source_set_timer(gTimer,
                             dispatch_time(DISPATCH_TIME_NOW, 120 * NSEC_PER_MSEC),
                             120 * NSEC_PER_MSEC, NSEC_PER_SEC / 10);
    dispatch_source_set_event_handler(gTimer, ^{
        if (!gLockVisible) return;
        if (++gLTNativeTickCounter >= 4) { gLTNativeTickCounter = 0; LTNativeEditTick(); }
        refreshTexts();
        NSCalendar *cal = [NSCalendar currentCalendar];
        NSInteger minute = [cal component:NSCalendarUnitMinute fromDate:[NSDate date]];
        if (minute != gLastMinute) {
            gLastMinute = minute;
            refreshTexts();
            dumpAndHideNative();
        }
        // 高频：仅重放缓存指针，把 widget / 锁头位置即时钉回
        replayCachedTracks();
        // 通知/音乐卡片出现/消失检测（内部 0.2s 节流，命中后驱动回缩动画）
        BTShrinkPoll();
        gExtraTick++;
        if (gExtraTick % 4 == 0) {
            // 每 ~0.5s 全树发现新实例并补套偏移
            sweepWidgetViews();
        }
        if (gExtraTick % 4 == 0) {
            // 约每秒兜底隐藏解锁提示 / 电量文字 / 充电大图标（插电时动态出现）
            // （v1.0.0-36：由 %8 提到 %4，缩短充电图标出现后到被覆盖的窗口期）
            hideLockScreenExtras();
        }
        // 诊断：锚点父链仅在“发生变化”时记录（静止不刷屏，避免超长 chain 冲掉封面 EXPAND 事件）；
        // 另每 ~30s 一条轻量心跳，证明定时器存活。
        if (gAnchorView && (++gAnchorTick % 40 == 0)) {
            NSString *chain = describeViewChain(gAnchorView);
            static NSString *lastAnchorChain = nil;
            static NSInteger anchorHeartbeat = 0;
            if (![chain isEqualToString:lastAnchorChain]) {
                lastAnchorChain = chain;
                writeLog([NSString stringWithFormat:@"[ANCHOR-CHG] chain=%@", chain]);
            } else if ((++anchorHeartbeat % 6) == 0) {
                writeLog(@"[ANCHOR-OK] 锚点父链无变化");
            }
        }
    });
    dispatch_resume(gTimer);
}

static void stopTimer(void) {
    if (gTimer) {
        dispatch_source_cancel(gTimer);
        gTimer = nil;
    }
}

// ===================== 锁屏状态 =====================
// 158：再锁屏（解锁到桌面后重新锁定）时，lockScreenDidDisappear 已 BTShrinkReset 把时间复位成大时间、
// 清空卡片缓存并停 link；而音乐卡可能仍是大封面（暂停后未划掉）。这里等锁屏卡片布局稳定后，重置瞬时
// 几何投票计数、强制立即 Poll 重新发现卡片并重建 60fps link，让几何重新判定并 ENTER compact，
// 修复“时间已回大时间、封面却仍是大封面”的不一致。不清 gMusicItemPresent / gMusicMainCardGone（身份与
// 锁存由 addItem/removeItem 与几何恢复块权威维护）。
static BOOL gReappearKickScheduled = NO;
static void BTOnLockScreenReappear(void) {
    if (gReappearKickScheduled) return;
    gReappearKickScheduled = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        gReappearKickScheduled = NO;
        // 175：时间1 开 compact 同样需要再锁屏稳定重评估（复用同一套几何候选重置+强制Poll+KickLink），
        // 规避“compact 大封面态暂停→解锁桌面→再锁屏”时间/封面状态不一致（时间2 158 同类问题）。
        if ((gTimeActive != 2 && !(gTimeActive == 1 && gTime1Compact)) || !gLockVisible) return;
        gMusicGeomCandidate = NO;
        gMusicGeomCandidateFrames = 0;
        gMusicGeomTrend = 0;
        gMusicGeomPrevH = 0.0;
        gMusicGeomStableFrames = 0;
        gMusicMainCardLostAt = 0.0;
        gShrinkLastPoll = 0.0;   // 绕过 80ms Poll 节流，下一次 Poll 立即全量扫描
        BTShrinkKickLink();
        BTShrinkSchedulePoll();
        writeLog([NSString stringWithFormat:
            @"[LOCK-REAPPEAR] 再锁屏重评估：重置几何候选+强制Poll+KickLink（present=%d gone=%d）",
            gMusicItemPresent, gMusicMainCardGone]);
    });
}

static void lockScreenDidAppear(NSString *source) {
    BOOL wasHidden = !gLockVisible;
    gLockVisible = YES;
    writeLog([NSString stringWithFormat:@"[APPEAR] source=%@%s", source, wasHidden ? " (was hidden)" : ""]);
    dispatch_async(dispatch_get_main_queue(), ^{
        // 点亮 / 抬起锁屏重新出现：刷新样式并隐藏原生附加元素
        applyStyles();
        dumpAndHideNative();
        hideLockScreenExtras();
        refreshTexts();
        startTimerIfNeeded();
        // 158：锁屏重新出现（尤其解锁后再锁定）时安排一次延迟重评估，恢复时间与封面的一致状态
        BTOnLockScreenReappear();
    });
}

static void lockScreenDidDisappear(NSString *source) {
    if (gLTNativeEditActive && LTNativeEditorCurrentlyVisible()) {
        writeLog([NSString stringWithFormat:@"[DISAPPEAR] source=%@ (原生编辑器可见，忽略隐藏/退出)", source]);
        dispatch_async(dispatch_get_main_queue(), ^{
            gLockVisible = YES;
            if (gContainer) gContainer.hidden = NO;
            startTimerIfNeeded();
        });
        return;
    }
    gLockVisible = NO;
    writeLog([NSString stringWithFormat:@"[DISAPPEAR] source=%@", source]);
    dispatch_async(dispatch_get_main_queue(), ^{
        LTExitNativeEditSession(@"lockScreenDidDisappear");
        stopTimer();
        BTShrinkReset();
        LTAltReset();   // 175：解锁/锁屏消失时复位时间1 compact，下次锁屏从用户布局重新判定
        gContainer.hidden = YES;
    });
}

// ===================== 偏好变更（Darwin 通知，主线程实时生效） =====================
static void prefsChanged(CFNotificationCenterRef center, void *observer, CFStringRef name,
                         const void *object, CFDictionaryRef userInfo) {
    writeLog(@"[NOTIFY] 设置变更，实时刷新");
    dispatch_async(dispatch_get_main_queue(), ^{
        if (prefEnabled()) {
            registerCustomFonts();
            readWidgetOffsets();
            applyStyles();
            dumpAndHideNative();
            hideLockScreenExtras();
            sweepWidgetViews();
        } else {
            // 总开关关闭：停掉时间2回缩动画，恢复系统原生时间/日期/小组件/锁头/附加元素
            BTShrinkStopLink();
            LTAltReset();   // 175：清掉时间1 compact 残留的 transform/center/日期滑动
            restoreNativeTime();
            restoreDateWeekNative();
            restoreAllWidgetFrames();
            restoreLockScreenExtras();
        }
    });
}

// ===================== hook：原生时间/日期内部子视图隐藏 =====================
// 真机日志（v1.0.0-6）确认 iOS17 真实内部容器。只隐藏这两个子视图；
// 不要对 SBFLockScreenDateView 等整层大容器强制 hidden——挂载点在其子树内，
// 父视图 hidden=YES 会连带整棵子树（含自定义容器）不渲染，导致标签完全不显示。

%hook CSProminentTimeView
static BOOL gTimeRestoring = NO;
- (void)setHidden:(BOOL)hidden {
    // 时间1 开启时才强制隐藏原生时间视图；时间1 关闭 / 总开关关闭：
    // 先主动把容器恢复显示（此前可能被本插件强设 hidden=YES 后系统状态不同步），再放行系统控制
    if (prefEnabled() && gTimeActive != 0) {
        hidden = YES;
        %orig;
    } else {
        if (!gTimeRestoring) {
            gTimeRestoring = YES;
            if ([(UIView *)self isHidden]) [(UIView *)self setHidden:NO];
            gTimeRestoring = NO;
        }
        %orig;
    }
}
- (void)layoutSubviews {
    %orig;
    if (prefEnabled() && gTimeActive != 0) {
        [(UIView *)self setHidden:YES];
    } else if (prefEnabled() && !gTimeRestoring) {
        if ([(UIView *)self isHidden]) { gTimeRestoring = YES; [(UIView *)self setHidden:NO]; gTimeRestoring = NO; }
    }
}
%end

%hook CSProminentSubtitleDateView
static BOOL gDateRestoring = NO;
- (void)setHidden:(BOOL)hidden {
    // 日期星期总开关开启时才强制隐藏日期容器；关闭 / 总开关关闭：先恢复容器再放行
    if (prefEnabled() && gDateWeekEnabled) {
        hidden = YES;
        %orig;
    } else {
        if (!gDateRestoring) {
            gDateRestoring = YES;
            if ([(UIView *)self isHidden]) [(UIView *)self setHidden:NO];
            gDateRestoring = NO;
        }
        %orig;
    }
}
- (void)layoutSubviews {
    %orig;
    if (prefEnabled() && gDateWeekEnabled) {
        [(UIView *)self setHidden:YES];
    } else if (prefEnabled() && !gDateRestoring) {
        if ([(UIView *)self isHidden]) { gDateRestoring = YES; [(UIView *)self setHidden:NO]; gDateRestoring = NO; }
    }
}
%end

// ===================== hook：原生解锁提示词专用容器（BigTime(9).log 实证两条父链） =====================
// CSTeachableMomentsContainerView：教学提示容器（“向上轻扫以解锁/打开”），frame 0,0 时会被
//   坐标判定误排除，系统重设文本 / 重排后标签会再次显示；在容器自身布局回调内持续强制隐藏。
// CSProminentTextElementView：顶部主提示容器（旧父链 _UIAnimatingLabel），同口径持续隐藏。
// 只隐藏这两个提示专用容器，不碰通知列表、计数指示器与自定义标签。
%hook CSTeachableMomentsContainerView
- (void)setHidden:(BOOL)hidden {
    // 先把参数存入局部变量再 %orig，兼容各版本 logos 对 %orig(字面量) 的解析
    if (prefEnabled()) { hidden = YES; }
    %orig;
}
- (void)willMoveToWindow:(UIWindow *)newWindow {
    %orig;
    if (prefEnabled()) [(UIView *)self setHidden:YES];
}
- (void)willMoveToSuperview:(UIView *)newSuperview {
    %orig;
    if (prefEnabled()) [(UIView *)self setHidden:YES];
}
- (void)didMoveToWindow {
    %orig;
    if (prefEnabled()) [(UIView *)self setHidden:YES];
}
- (void)layoutSubviews {
    %orig;
    if (prefEnabled()) [(UIView *)self setHidden:YES];
}
- (void)didAddSubview:(UIView *)subview {
    %orig;
    if (prefEnabled()) [(UIView *)self setHidden:YES];
}
%end

// CSProminentTextElementView：iOS17 真机日志实证（BigTime(4).log）该容器只承载
// “向上轻扫以解锁”提示词与“目前电量xx%”充电文字（_UIAnimatingLabel 直接挂在它下面），
// 不含时间（CSProminentTimeView）也不含日期星期（CSProminentSubtitleDateView）。
// 因此恢复 v48 的容器级无条件隐藏：若按文本条件放行，首帧容器 text 尚未挂载时
// 会显示 0.1s 再被轮询隐藏（v61 闪显根因）；日期星期的恢复由 CSProminentSubtitleDateView
// hook（gDateWeekEnabled 条件）独立负责，不受此处影响。
%hook CSProminentTextElementView
- (void)setHidden:(BOOL)hidden {
    if (prefEnabled()) { hidden = YES; }
    %orig;
}
- (void)willMoveToWindow:(UIWindow *)newWindow {
    %orig;
    if (prefEnabled()) [(UIView *)self setHidden:YES];
}
- (void)willMoveToSuperview:(UIView *)newSuperview {
    %orig;
    if (prefEnabled()) [(UIView *)self setHidden:YES];
}
- (void)didMoveToWindow {
    %orig;
    if (prefEnabled()) [(UIView *)self setHidden:YES];
}
- (void)layoutSubviews {
    %orig;
    if (prefEnabled()) [(UIView *)self setHidden:YES];
}
- (void)didAddSubview:(UIView *)subview {
    %orig;
    if (prefEnabled()) [(UIView *)self setHidden:YES];
}
%end

// ===================== hook：充电大图标（参考 lynxtwo CSBatteryChargingView 隐藏电池视图） =====================
// 插电/充电时锁屏中部出现的充电电池大图标：视图级全回调强制隐藏（与提示词容器同模式），
// 电量文字另由 hideLockScreenExtras 的 matchesBatteryPercentText 兜底隐藏。
%hook CSBatteryChargingView
- (void)setHidden:(BOOL)hidden {
    if (prefEnabled()) { hidden = YES; }
    %orig;
}
- (void)willMoveToWindow:(UIWindow *)newWindow {
    %orig;
    if (prefEnabled()) [(UIView *)self setHidden:YES];
}
- (void)didMoveToWindow {
    %orig;
    if (prefEnabled()) [(UIView *)self setHidden:YES];
}
- (void)layoutSubviews {
    %orig;
    if (prefEnabled()) [(UIView *)self setHidden:YES];
}
- (void)didAddSubview:(UIView *)subview {
    %orig;
    if (prefEnabled()) [(UIView *)self setHidden:YES];
}
%end

%hook CSBatteryChargingRingView
- (void)setHidden:(BOOL)hidden {
    if (prefEnabled()) { hidden = YES; }
    %orig;
}
- (void)layoutSubviews {
    %orig;
    if (prefEnabled()) [(UIView *)self setHidden:YES];
}
- (void)didMoveToWindow {
    %orig;
    if (prefEnabled()) [(UIView *)self setHidden:YES];
}
%end

// ===================== hook：系统原生锁屏小组件承载视图 =====================
// 参考插件实证：锁屏 widget/封面卡片承载于 CSProminentEmptyElementView；
// 先 %orig 让系统完成原始布局，再基于系统原始 frame 叠加当前垂直偏移。
// 本插件自定义的时间/日期/星期/文本标签不在此视图内，保持不动。
%hook CSProminentEmptyElementView
// 防闪回核心（参考 AXS Widget）：系统/动画会把 widget 自身 frame 的 y 复位到“无偏移基准”，
// 若我们不做处理，那一帧会先按原生位置渲染、下一轮布局/定时器再拉回修改位置，肉眼可见闪一下。
// 这里在 setFrame: 入口拦截：当系统把 y 设回基准 y 而我们要求偏移时，立即改为 基准 y + offset
// 再交给原实现；只改 y、不碰 x/w/h（X 与宽高始终跟随系统布局），带重入标志防递归。
- (void)setFrame:(CGRect)frame {
    if (ltApplyingWidgetFrame || !prefEnabled() || gWidgetOffset == 0) {
        %orig;
        return;
    }
    NSValue *cached = objc_getAssociatedObject(self, kWidgetOriginalFrameKey);
    if ([cached isKindOfClass:[NSValue class]]) {
        CGRect orig = cached.CGRectValue;
        if (orig.size.width >= 1 && orig.size.height >= 1 &&
            fabs(frame.origin.y - orig.origin.y) < 0.5) {
            CGRect nf = frame;
            nf.origin.y = orig.origin.y + gWidgetOffset;
            ltApplyingWidgetFrame = YES;
            %orig;
            ltApplyingWidgetFrame = NO;
            return;
        }
    }
    %orig;
}
- (void)willMoveToWindow:(UIWindow *)newWindow {
    %orig;
    if (!prefEnabled()) return;
    applyWidgetOffset((UIView *)self);
}
- (void)willMoveToSuperview:(UIView *)newSuperview {
    %orig;
    if (!prefEnabled()) return;
    applyWidgetOffset((UIView *)self);
}
- (void)layoutSubviews {
    %orig;
    if (!prefEnabled()) return;
    applyWidgetOffset((UIView *)self);
}
// 视图挂载到窗口（亮屏/重建新实例）时立即套用偏移，避免先按系统原位渲染一帧再被 sweep 拉回
- (void)didMoveToWindow {
    %orig;
    if (!prefEnabled()) return;
    applyWidgetOffset((UIView *)self);
}
- (void)didAddSubview:(UIView *)subview {
    %orig;
    if (!prefEnabled()) return;
    applyWidgetOffset((UIView *)self);
}
%end

// ===================== hook：原生锁头 SBUIProudLockIconView（BigTime(5).log 实证） =====================
// 该视图自身就是锁头宽条容器（内部图形自绘、无子视图），系统每次 layoutSubviews 会按原始约束
// 重置 center/transform；在其自身布局回调内立即重放位置与缩放，避免解锁动画期间闪回原位。
// 高频布局回调内不重读磁盘偏好（参数已由 applyStyles / prefsChanged / 定时器刷新到全局）。
%hook SBUIProudLockIconView
- (void)layoutSubviews {
    %orig;
    if (!prefEnabled()) return;
    applyLockGlyph((UIView *)self);
}
- (void)didMoveToWindow {
    %orig;
    if (!prefEnabled()) return;
    applyLockGlyph((UIView *)self);
}
%end

// ===================== hook：锁屏解锁信号（仅诊断 + 首帧 reapply，不还原锁头） =====================
// 历史方案在 setLocked:NO 时立即 restoreLockGlyph 回原生 center/transform 并 lockout 1.2s，
// 这正是“解锁瞬间锁头跳回原生位置”的直接来源；且 iOS17 私有头 SBLockScreenManager 已无
// setLocked:（Theos 自带头同样没有，167 真机日志 0 次命中），该 hook 是旧 iOS 遗留。
// 168 起锁头位移走 superview 内固定 center 偏移 + transform 仅缩放，解锁时保持偏移跟随父容器
// 动画飞走，绝不 restore。这里保留 setLocked: 纯诊断（兼容旧系统/其它路径），并 hook iOS17
// 确定存在的 setUIUnlocking:（167 真机日志确认命中），在解锁首帧前 reapply 一次偏移。
%hook SBLockScreenManager
- (void)setLocked:(BOOL)locked {
    %orig;
    gLockUnlockSignalAt = [NSDate timeIntervalSinceReferenceDate];
    gLockUnlockDiagCount = 0;
    writeLog([NSString stringWithFormat:@"[LOCK-UNLOCK] SBLockScreenManager setLocked=%d tracked=%lu",
             locked, (unsigned long)gTrackedLocks.count]);
    if (!locked) {
        for (UIView *v in gTrackedLocks) {
            CALayer *pl = v.layer.presentationLayer;
            writeLog([NSString stringWithFormat:
                @"[LOCK-UNLOCK]   glyph %@ center=%@ tf=%@ presPos=%@ presTf=%@ super=%@ superFrame=%@",
                NSStringFromClass([v class]), NSStringFromCGPoint(v.center),
                NSStringFromCGAffineTransform(v.transform),
                NSStringFromCGPoint(pl ? pl.position : v.layer.position),
                NSStringFromCGAffineTransform(pl ? pl.affineTransform : v.transform),
                NSStringFromClass([v.superview class]), NSStringFromCGRect(v.superview.frame)]);
        }
        // 解锁动画第一帧前立即把偏移 transform 就位，避免首帧闪回原生位置
        for (UIView *v in gTrackedLocks) applyLockGlyph(v);
    }
}
- (void)setUIUnlocking:(BOOL)unlocking {
    %orig;
    if (unlocking) {
        gLockUnlockSignalAt = [NSDate timeIntervalSinceReferenceDate];
        gLockUnlockDiagCount = 0;
        writeLog([NSString stringWithFormat:@"[LOCK-UNLOCK] SBLockScreenManager setUIUnlocking=YES tracked=%lu",
                 (unsigned long)gTrackedLocks.count]);
        for (UIView *v in gTrackedLocks) {
            CALayer *pl = v.layer.presentationLayer;
            writeLog([NSString stringWithFormat:
                @"[LOCK-UNLOCK]   glyph %@ center=%@ tf=%@ presPos=%@ presTf=%@ super=%@ superFrame=%@",
                NSStringFromClass([v class]), NSStringFromCGPoint(v.center),
                NSStringFromCGAffineTransform(v.transform),
                NSStringFromCGPoint(pl ? pl.position : v.layer.position),
                NSStringFromCGAffineTransform(pl ? pl.affineTransform : v.transform),
                NSStringFromClass([v.superview class]), NSStringFromCGRect(v.superview.frame)]);
        }
        for (UIView *v in gTrackedLocks) applyLockGlyph(v);
    }
}
%end

// ===================== hook：锁屏真实层级容器布局回调 =====================
// 旧四个控制器类在 iOS17 未触发（日志 APPEAR 全是启动兜底）；改用真实视图自身 layoutSubviews
// 作为高频重放时机。回调内只重放已缓存指针（轻量），全树新实例发现交给 0.25s 定时器 sweep，
// 避免每帧遍历整棵窗口树造成掉帧。
%hook CSCoverSheetView
- (void)layoutSubviews {
    %orig;
    if (prefEnabled()) replayCachedTracks();
}
%end

%hook SBCoverSheetPositionView
- (void)layoutSubviews {
    %orig;
    if (prefEnabled()) replayCachedTracks();
}
%end

%hook CSCoverSheetViewBase
- (void)layoutSubviews {
    %orig;
    if (prefEnabled()) replayCachedTracks();
}
%end

// ===================== hook：锁屏控制器布局回调 =====================
// 系统每次布局（亮屏、解锁失败状态切换、通知出现/消失）前后都即时重放已移动视图的位置，
// 避免系统重排把 widget / 锁头先复位到原生位置再被定时器拉回而闪一下。
%hook SBDashBoardViewController
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    lockScreenDidAppear(@"hook:SBDashBoardViewController.viewDidAppear");
}
- (void)viewDidDisappear:(BOOL)animated {
    %orig;
    lockScreenDidDisappear(@"hook:SBDashBoardViewController.viewDidDisappear");
}
- (void)viewWillLayoutSubviews {
    %orig;
    if (prefEnabled()) reapplyTrackedWidgets();
}
- (void)viewDidLayoutSubviews {
    %orig;
    if (prefEnabled()) reapplyTrackedWidgets();
}
%end

%hook SBFLockScreenController
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    lockScreenDidAppear(@"hook:SBFLockScreenController.viewDidAppear");
}
- (void)viewDidDisappear:(BOOL)animated {
    %orig;
    lockScreenDidDisappear(@"hook:SBFLockScreenController.viewDidDisappear");
}
- (void)viewWillLayoutSubviews {
    %orig;
    if (prefEnabled()) reapplyTrackedWidgets();
}
- (void)viewDidLayoutSubviews {
    %orig;
    if (prefEnabled()) reapplyTrackedWidgets();
}
%end

// 参考插件实证的锁屏组合列表 / 通知结构列表控制器，借用其布局回调时机扩大重放覆盖面
// （只触发全局重放，不移动通知列表与计数指示器）
%hook CSCombinedListViewController
- (void)viewWillLayoutSubviews {
    %orig;
    if (prefEnabled()) reapplyTrackedWidgets();
}
- (void)viewDidLayoutSubviews {
    %orig;
    if (prefEnabled()) reapplyTrackedWidgets();
}
// v36：记录“正在显示媒体控件”状态（只读 getter，不改返回值），作为全屏专辑封面的辅助信号
- (BOOL)isShowingMediaControls {
    BOOL r = %orig;
    @try {
        if (prefEnabled()) {
            if (r != gMediaControlsShowing) {
                writeLog([NSString stringWithFormat:@"[MUSIC-STATE] isShowingMediaControls=%d", r]);
            }
            gMediaControlsShowing = r;
            gMediaControlsAt = [NSDate timeIntervalSinceReferenceDate];
            if (r) BTShrinkSchedulePoll();
        }
    } @catch (__unused NSException *e) {}
    return r;
}
// v37：通知/音乐卡“长看（LongLook）展开”状态——iOS17 锁屏内联大封面最权威的进程内 BOOL 信号。
// 只读 getter，不改返回值；变化时写日志并触发扫描。
- (BOOL)isPresentingNotificationInLongLook {
    BOOL r = %orig;
    @try {
        if (prefEnabled()) {
            if (r != gMusicLongLookShowing) {
                writeLog([NSString stringWithFormat:@"[MUSIC-STATE] isPresentingNotificationInLongLook=%d", r]);
            }
            gMusicLongLookShowing = r;
            gMusicLongLookAt = [NSDate timeIntervalSinceReferenceDate];
            if (r) BTShrinkSchedulePoll();
        }
    } @catch (__unused NSException *e) {}
    return r;
}
// 长看即将呈现的代理回调（可拿到被展开的 VC 类名，区分音乐/普通通知）
- (void)notificationStructuredListViewController:(id)listVC isPresentingLongLookForViewController:(id)longLookVC {
    %orig;
    @try {
        if (prefEnabled()) {
            NSString *vcCls = longLookVC ? NSStringFromClass([longLookVC class]) : @"-";
            writeLog([NSString stringWithFormat:@"[MUSIC-STATE] willPresentLongLook vc=%@", vcCls]);
            gMusicLongLookShowing = YES;
            gMusicLongLookAt = [NSDate timeIntervalSinceReferenceDate];
            BTShrinkSchedulePoll();
        }
    } @catch (__unused NSException *e) {}
}
// 媒体控制 adjunct 区可见性变化（注意系统方法名拼写是 Visbility，少一个 i，必须严格匹配）
- (void)adjunctListViewController:(id)adjunctVC updatedNowPlayingVisbility:(BOOL)visible {
    %orig;
    @try {
        if (prefEnabled()) {
            if (visible != gMusicAdjunctVisible) {
                writeLog([NSString stringWithFormat:@"[MUSIC-STATE] updatedNowPlayingVisbility=%d", visible]);
            }
            gMusicAdjunctVisible = visible;
            gMusicAdjunctAt = [NSDate timeIntervalSinceReferenceDate];
            if (visible) BTShrinkSchedulePoll();
        }
    } @catch (__unused NSException *e) {}
}
%end

%hook NCNotificationStructuredListViewController
- (void)viewWillLayoutSubviews {
    %orig;
    if (prefEnabled()) { reapplyTrackedWidgets(); BTShrinkSchedulePoll(); }
}
- (void)viewDidLayoutSubviews {
    %orig;
    if (prefEnabled()) { reapplyTrackedWidgets(); BTShrinkSchedulePoll(); }
}
%end

// 拖动通知时通知列表自身布局重排（真机日志父链实证 NCNotificationListView 存在）；
// 仅轻量重放已缓存 widget / 锁头指针，不在此移动通知列表与计数指示器。
%hook NCNotificationListView
- (void)layoutSubviews {
    %orig;
    if (prefEnabled()) { replayCachedTracks(); BTShrinkSchedulePoll(); }
}
- (void)didMoveToWindow {
    %orig;
    if (prefEnabled()) { replayCachedTracks(); BTShrinkSchedulePoll(); }
}
%end

// ===================== v36：音乐 item 数据层确定性信号（借鉴 Designer 逆向） =====================
// Designer(com.Axs.designer) 真机验证：CSListItemManager addItem: 对 groupingIdentifier==
// com.apple.MediaRemoteUI 的 item 判定为锁屏音乐卡（其 hidemusicbg 即据此隐藏整个音乐 item）。
// 这里不隐藏任何东西，只做“音乐身份 + 全屏模态请求”的状态记录，供回缩状态机使用。
%hook CSListItemManager
- (void)addItem:(id)item {
    %orig;
    @try {
        if (!prefEnabled() || !item) return;
        NSString *gid = BTSafeGroupingIdentifier(item);
        if ([gid isEqualToString:@"com.apple.MediaRemoteUI"]) {
            gMusicItemPresent = YES;
            // 157：item 重新出现（remove→add 刷新或重新播放），清除消失兜底标记，允许重新进入 compact
            gMusicMainCardLostAt = 0.0;
            gMusicMainCardGone = NO;
            writeLog(@"[MUSIC-ITEM] addItem grouping=com.apple.MediaRemoteUI（锁屏音乐卡已出现）");
            BTShrinkSchedulePoll();
        }
    } @catch (__unused NSException *e) {}
}
- (void)removeItem:(id)item {
    %orig;
    @try {
        if (!prefEnabled() || !item) return;
        NSString *gid = BTSafeGroupingIdentifier(item);
        if ([gid isEqualToString:@"com.apple.MediaRemoteUI"]) {
            // 157：音乐 item 真正移除（系统杀后台 / 手动划掉 / 清空播放队列）。必须清身份并复位几何状态机，
            // 否则 gMusicItemPresent 恒 YES + 主卡 cardH=0 会让 BTMusicGeomExpanded 卡在大封面态，
            // wantAlt 恒 YES，时间永久停在 compact 小时间（真机 LockTime(4).log 13:24:49 铁证）。
            // 罕见的 remove→add 列表刷新会由 addItem/setNowPlayingItem 重新置 YES，几何状态机自动恢复。
            gMusicItemPresent = NO;
            gMusicCoverExpanded = NO;
            gMusicCoverCollapsedAt = 0;
            gMusicGeomExpanded = NO;
            gMusicGeomCandidate = NO;
            gMusicGeomCandidateFrames = 0;
            gMusicGeomBaseH = 0.0;
            gMusicGeomBaseTop = 0.0;
            gMusicGeomPrevH = 0.0;
            gMusicGeomStableFrames = 0;
            gMusicGeomTrend = 0;
            gMusicMainCardLostAt = 0.0;
            gMusicMainCardGone = YES;   // 锁存“已消失”，压制残留 bigArt/state，直到 addItem/几何恢复
            writeLog(@"[MUSIC-ITEM] removeItem grouping=com.apple.MediaRemoteUI → 清身份并复位 compact");
            BTShrinkKickLink();   // 唤醒 60fps 驱动，下一帧即执行 compact→大时间退出动画
            BTShrinkSchedulePoll();
        }
    } @catch (__unused NSException *e) {}
}
// 点音乐封面 → 系统请求把对应 viewController 以模态（全屏）方式展示。
// 这是“封面放大进入全屏专辑封面”最精确的系统回调，比视图几何/远程场景扫描可靠。
- (void)item:(id)item requestsModalPresentationOfViewController:(id)vc animated:(BOOL)animated completion:(id)completion {
    %orig;
    @try {
        if (!prefEnabled()) return;
        NSString *gid = BTSafeGroupingIdentifier(item);
        BOOL isMusic = [gid isEqualToString:@"com.apple.MediaRemoteUI"];
        // 即使 gid 取不到，也记录模态 VC 类名供诊断（CSFullscreenNotificationViewController 等）
        NSString *vcCls = vc ? NSStringFromClass([vc class]) : @"-";
        if (isMusic || [vcCls containsString:@"FullscreenNotification"] ||
            [vcCls containsString:@"MediaControls"] || [vcCls containsString:@"NowPlaying"]) {
            gMusicModalRequestAt = [NSDate timeIntervalSinceReferenceDate];
            gMusicModalArmed = YES;
            gFullscreenLostAt = 0;
            gMusicItemPresent = YES;
            writeLog([NSString stringWithFormat:
                @"[MUSIC-MODAL] requestsModal vc=%@ gid=%@ animated=%d → 全屏回缩", vcCls, gid ?: @"-", animated]);
            BTShrinkSchedulePoll();
        }
    } @catch (__unused NSException *e) {}
}
- (void)setNowPlayingItem:(id)item {
    %orig;
    @try {
        if (!prefEnabled()) return;
        gMusicNowPlayingAt = [NSDate timeIntervalSinceReferenceDate];
        if (item) {
            gMusicItemPresent = YES;
            gMusicMainCardLostAt = 0.0;   // 157：重新有 nowPlaying item，清除消失兜底
            gMusicMainCardGone = NO;
            NSString *gid = BTSafeGroupingIdentifier(item);
            writeLog([NSString stringWithFormat:@"[MUSIC-ITEM] setNowPlayingItem gid=%@", gid ?: @"-"]);
        }
    } @catch (__unused NSException *e) {}
}
// v37：音乐 item 是否正在呈现“补充内容”（展开的大封面/长看）。只读 getter，变化写日志。
- (BOOL)isPresentingSupplementaryContent {
    BOOL r = %orig;
    @try {
        if (prefEnabled()) {
            if (r != gMusicSupplementaryShowing) {
                writeLog([NSString stringWithFormat:@"[MUSIC-STATE] isPresentingSupplementaryContent=%d", r]);
            }
            gMusicSupplementaryShowing = r;
            gMusicSupplementaryAt = [NSDate timeIntervalSinceReferenceDate];
            if (r) BTShrinkSchedulePoll();
        }
    } @catch (__unused NSException *e) {}
    return r;
}
// v37：用户开始点按/长按音乐 item（点封面展开的最前置交互信号）。仅音乐 item 记录并触发扫描。
- (void)significantUserInteractionBeganForItem:(id)item {
    %orig;
    @try {
        if (!prefEnabled() || !item) return;
        NSString *gid = BTSafeGroupingIdentifier(item);
        if ([gid isEqualToString:@"com.apple.MediaRemoteUI"]) {
            gMusicInteractionAt = [NSDate timeIntervalSinceReferenceDate];
            writeLog(@"[MUSIC-STATE] interactionBegan=music t0（用户点按音乐卡，立即唤醒60fps驱动）");
            BTShrinkKickLink();   // 154：点击瞬间强制恢复/重建 displayLink，时间动画与封面展开同步启动
            BTShrinkSchedulePoll();
        }
    } @catch (__unused NSException *e) {}
}
- (void)significantUserInteractionEndedForItem:(id)item {
    %orig;
    @try {
        if (!prefEnabled() || !item) return;
        NSString *gid = BTSafeGroupingIdentifier(item);
        if ([gid isEqualToString:@"com.apple.MediaRemoteUI"]) {
            writeLog(@"[MUSIC-STATE] interactionEnded=music");
        }
    } @catch (__unused NSException *e) {}
}
%end

// ===================== 155：音乐卡触摸双向唤醒（修复收起方向无 interactionBegan）=====================
// 真机 LockTime(3).log 铁证：点“大封面→小封面”收起时，significantUserInteractionBeganForItem:
// 根本不触发（12:57:44 收起翻转前 2s 无任何 interactionBegan，连 setPresentationMode 都没有），
// 仅靠系统交互回调会漏掉收起方向的即时唤醒。这里做双保险：
//   ① PLPlatterView.touchesBegan：卡片宿主精准路径（通知卡也用 PLPlatterView，故用祖先链严格排除）；
//   ② UIWindow.sendEvent：所有触摸事件总入口，不依赖 responder chain / 远程场景图层是否冒泡，
//      在 %orig 后读取已完成 hit-test 的 touch.view，兜底点远程封面收起的场景。
// 只做“记录点击时刻 + 重建 60fps 驱动 + 安排 Poll 兜底”，全部 %orig 透传，绝不拦截触摸。
%hook PLPlatterView
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    %orig;
    @try {
        if (!prefEnabled()) return;
        // 175：时间1 开 compact 也进入（BTMusicTouchNotify 内只做 KickLink 唤醒，不做时间2 预判）
        if (gTimeActive != 2 && !(gTimeActive == 1 && gTime1Compact)) return;
        UITouch *t = touches.anyObject;
        UIView *hit = t.view ?: (UIView *)self;
        if (!BTViewIsMusicCardTouch(hit) && !BTViewIsMusicCardTouch((UIView *)self)) return;
        BTMusicTouchNotify(@"PLPlatter", hit, t);
    } @catch (__unused NSException *e) {}
}
%end

// 底层兜底：UIWindow.sendEvent 是触摸事件分发总入口。必须在 %orig 之后读 touch.view——
// UIKit 在 sendEvent: 内部才完成 hit-test 并设置每个 touch.view，%orig 之前读到的可能为 nil。
%hook UIWindow
- (void)sendEvent:(UIEvent *)event {
    %orig;
    @try {
        if (!prefEnabled()) return;
        // 175：时间1 开 compact 也进入（BTMusicTouchNotify 内只做 KickLink 唤醒，不做时间2 预判）
        if (gTimeActive != 2 && !(gTimeActive == 1 && gTime1Compact)) return;
        if (event.type != UIEventTypeTouches) return;
        for (UITouch *t in event.allTouches) {
            if (t.phase != UITouchPhaseBegan) continue;   // 只在手指落下瞬间判定，移动事件零负担
            UIView *hit = t.view;
            if (!hit || !hit.window) continue;
            NSString *wn = NSStringFromClass(hit.window.class) ?: @"";
            BOOL lockWin = ([wn containsString:@"CoverSheet"] || [wn containsString:@"LockScreen"] ||
                            [wn containsString:@"StatusBar"] || [wn containsString:@"Notification"]);
            // 157：强音乐祖先链命中即唤醒，不再用“window 类名必须含 CoverSheet”硬门控——大封面远程场景
            // 可能落在独立命名 window/图层，旧门控会把收起点击直接过滤掉（LockTime(4).log 收起零触摸）。
            if (BTViewIsMusicCardTouch(hit)) {
                BTMusicTouchNotify(lockWin ? @"UIWindow" : @"UIWindow*", hit, t);
                break;
            }
            // 157 诊断：锁屏 window 上疑似音乐/远程封面的触摸但祖先链未命中（远程场景黑盒），限频记录，
            // 供下次日志一次性定位“收起点击漏捕获”到底是 window 门控还是祖先链失效。
            if (lockWin) {
                NSString *hc = NSStringFromClass(hit.class) ?: @"";
                if ([hc containsString:@"Platter"] || [hc containsString:@"Artwork"] ||
                    [hc containsString:@"MRU"] || [hc containsString:@"Media"] ||
                    [hc containsString:@"Remote"] || [hc containsString:@"Scene"] ||
                    [hc containsString:@"Activity"] || [hc containsString:@"NowPlaying"] ||
                    [hc containsString:@"Cover"] || [hc containsString:@"HostContainer"] ||
                    [hc containsString:@"LayerHost"]) {
                    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
                    if (now - gMusicTouchDiagAt > 0.3) {
                        gMusicTouchDiagAt = now;
                        writeLog([NSString stringWithFormat:
                            @"[MUSIC-TOUCH-DIAG] 锁屏疑似音乐触摸但未命中祖先链 win=%@ hit=%@", wn, hc]);
                    }
                }
            }
            // 未命中则继续检查事件内后续 began touch；命中时已在上方 break
        }
    } @catch (__unused NSException *e) {}
}
%end

// ===================== v37：远程音乐内容宿主 / 媒体控件布局 观测 hook =====================
// CSActivityItemViewController 是音乐“远程场景内容”的宿主（内部持有 ACUISActivityHostViewController，
// 即 _UIScenePresentationView 远程图层来源）。presentationMode/contentVisible 反映大封面展开状态。
// 全部只读观测，绝不改系统返回值/参数。
%hook CSActivityItemViewController
- (void)setPresentationMode:(NSUInteger)mode {
    %orig;
    @try {
        if (prefEnabled()) {
            if ((NSInteger)mode != gMusicActivityMode) {
                writeLog([NSString stringWithFormat:@"[MUSIC-STATE] CSActivityItem presentationMode=%lu", (unsigned long)mode]);
            }
            gMusicActivityMode = (NSInteger)mode;
            gMusicActivityModeAt = [NSDate timeIntervalSinceReferenceDate];
            BTShrinkSchedulePoll();
        }
    } @catch (__unused NSException *e) {}
}
- (void)setContentVisible:(BOOL)visible {
    %orig;
    @try {
        if (prefEnabled()) {
            writeLog([NSString stringWithFormat:@"[MUSIC-STATE] CSActivityItem contentVisible=%d", visible]);
            if (visible) BTShrinkSchedulePoll();
        }
    } @catch (__unused NSException *e) {}
}
%end

// CSMediaControlsViewController 持有 MRUCoverSheetViewController，布局切换回调与首选高度
// 能反映“紧凑控件 ↔ 大封面”的布局变化。仅记录枚举/高度，供真机校准，不直接触发回缩。
%hook CSMediaControlsViewController
- (void)coverSheetViewController:(id)coverSheetVC willChangeToLayout:(long long)layout animations:(id)animations completion:(id)completion {
    %orig;
    @try {
        if (prefEnabled()) {
            if (layout != gMusicMediaLayout) {
                writeLog([NSString stringWithFormat:@"[MUSIC-STATE] CSMediaControls willChangeToLayout=%lld", layout]);
            }
            gMusicMediaLayout = layout;
            gMusicMediaLayoutAt = [NSDate timeIntervalSinceReferenceDate];
            BTShrinkSchedulePoll();
        }
    } @catch (__unused NSException *e) {}
}
- (double)_preferredMediaRemoteHeight {
    double r = %orig;
    @try {
        if (prefEnabled()) {
            static double sLastPrefH = -1.0;
            if (fabs(r - sLastPrefH) > 4.0) {
                sLastPrefH = r;
                writeLog([NSString stringWithFormat:@"[MUSIC-STATE] _preferredMediaRemoteHeight=%.1f", r]);
                BTShrinkSchedulePoll();
            }
        }
    } @catch (__unused NSException *e) {}
    return r;
}
%end

// ===================== v39：MRU 媒体框架 + 上层 CoverSheet 确定性状态 hook =====================
// 全部只读观测 / %orig 透传，绝不改系统返回值与参数。这些 hook 即使类在当前 iOS 版本不存在，
// Logos %hook 也只会在运行时找不到类而不注册（配合下方运行时类存在性保护），不会崩溃。
// 为稳妥，统一用“类存在才 hook”的运行时 method_setImplementation 方式注册，避免 Logos 对缺失类的行为差异。

// 说明：这些类在 iOS17.0 真机均存在（私有头已核对）；Logos %hook 对运行时缺失的类会安全跳过。
// 全部用 %orig 透传，不改变系统行为。

// —— MRUNowPlayingViewController：layout / showArtworkView / 点封面回调 ——
%hook MRUNowPlayingViewController
- (void)setLayout:(long long)layout {
    %orig;
    @try {
        if (prefEnabled()) {
            if (gMRUCompactLayout == LLONG_MIN) gMRUCompactLayout = layout;
            if (layout != gMRUNowPlayingLayout) {
                writeLog([NSString stringWithFormat:@"[MRU-EVENT] NowPlaying.setLayout=%lld (compactBase=%lld)",
                          layout, gMRUCompactLayout]);
            }
            gMRUNowPlayingLayout = layout;
            gMRUNowPlayingLayoutAt = [NSDate timeIntervalSinceReferenceDate];
            BTShrinkSchedulePoll();
        }
    } @catch (__unused NSException *e) {}
}
- (void)setShowArtworkView:(BOOL)show {
    %orig;
    @try {
        if (prefEnabled()) {
            if (show != gMRUShowArtwork) {
                writeLog([NSString stringWithFormat:@"[MRU-EVENT] setShowArtworkView=%d", show]);
            }
            gMRUShowArtwork = show;
            gMRUShowArtworkAt = [NSDate timeIntervalSinceReferenceDate];
            BTShrinkSchedulePoll();
        }
    } @catch (__unused NSException *e) {}
}
// 点封面缩略图：系统进入/退出大封面的最直接用户动作
- (void)didSelectArtworkView:(id)artworkView {
    %orig;
    @try {
        if (prefEnabled()) {
            gMRUArtworkTapAt = [NSDate timeIntervalSinceReferenceDate];
            writeLog(@"[MRU-EVENT] didSelectArtworkView（点按封面，等待 layout/showArtwork 变化）");
            BTShrinkSchedulePoll();
        }
    } @catch (__unused NSException *e) {}
}
%end

// —— MRUCoverSheetViewController：锁屏媒体容器 layout ——
%hook MRUCoverSheetViewController
- (void)setLayout:(long long)layout {
    %orig;
    @try {
        if (prefEnabled()) {
            if (gMRUCoverCompactLayout == LLONG_MIN) gMRUCoverCompactLayout = layout;
            if (layout != gMRUCoverLayout) {
                writeLog([NSString stringWithFormat:@"[MRU-EVENT] CoverSheet.setLayout=%lld (compactBase=%lld)",
                          layout, gMRUCoverCompactLayout]);
            }
            gMRUCoverLayout = layout;
            gMRUCoverLayoutAt = [NSDate timeIntervalSinceReferenceDate];
            BTShrinkSchedulePoll();
        }
    } @catch (__unused NSException *e) {}
}
%end

// —— MRUNowPlayingViewControllerDelegate：展开内容模式切换 / applyLayout ——
// 该协议由 CSMediaControlsViewController 等实现，hook 其实现类的对应方法更稳；
// 这里直接 hook CSMediaControlsViewController 上的代理方法（若存在）。
%hook CSMediaControlsViewController
- (void)nowPlayingViewController:(id)vc applyLayout:(long long)layout {
    %orig;
    @try {
        if (prefEnabled()) {
            writeLog([NSString stringWithFormat:@"[MRU-EVENT] applyLayout=%lld", layout]);
            gMRUNowPlayingLayout = layout;
            gMRUNowPlayingLayoutAt = [NSDate timeIntervalSinceReferenceDate];
            BTShrinkSchedulePoll();
        }
    } @catch (__unused NSException *e) {}
}
- (void)didTransitionToExpandedContentMode:(BOOL)expanded {
    %orig;
    @try {
        if (prefEnabled()) {
            writeLog([NSString stringWithFormat:@"[MRU-EVENT] didTransitionToExpandedContentMode=%d", expanded]);
            gMRUExpandedContent = expanded;
            gMRUExpandedContentAt = [NSDate timeIntervalSinceReferenceDate];
            BTShrinkSchedulePoll();
        }
    } @catch (__unused NSException *e) {}
}
%end

// —— CSMainPageContentViewController：上层实际媒体宿主（v37 只 hook 了 CombinedList，可能 hook 错类）——
%hook CSMainPageContentViewController
- (BOOL)isPresentingNotificationInLongLook {
    BOOL r = %orig;
    @try {
        if (prefEnabled()) {
            if (r != gMainPageLongLook) {
                writeLog([NSString stringWithFormat:@"[MUSIC-STATE] MainPage.isPresentingNotificationInLongLook=%d", r]);
            }
            gMainPageLongLook = r;
            gMainPageLongLookAt = [NSDate timeIntervalSinceReferenceDate];
            if (r) BTShrinkSchedulePoll();
        }
    } @catch (__unused NSException *e) {}
    return r;
}
- (BOOL)isShowingMediaControls {
    BOOL r = %orig;
    @try {
        if (prefEnabled()) {
            if (r != gMainPageMediaShowing) {
                writeLog([NSString stringWithFormat:@"[MUSIC-STATE] MainPage.isShowingMediaControls=%d", r]);
            }
            gMainPageMediaShowing = r;
            gMainPageMediaAt = [NSDate timeIntervalSinceReferenceDate];
            if (r) BTShrinkSchedulePoll();
        }
    } @catch (__unused NSException *e) {}
    return r;
}
%end

// —— CSCoverSheetViewController：模态/内联远程内容（大封面远程场景）——
%hook CSCoverSheetViewController
- (BOOL)_isPresentingModalRemoteContent {
    BOOL r = %orig;
    @try {
        if (prefEnabled()) {
            if (r != gModalRemoteContent) {
                writeLog([NSString stringWithFormat:@"[MUSIC-STATE] _isPresentingModalRemoteContent=%d", r]);
            }
            gModalRemoteContent = r;
            gModalRemoteAt = [NSDate timeIntervalSinceReferenceDate];
            if (r) BTShrinkSchedulePoll();
        }
    } @catch (__unused NSException *e) {}
    return r;
}
- (BOOL)isInlineRemoteContentVisible {
    BOOL r = %orig;
    @try {
        if (prefEnabled()) {
            if (r != gInlineRemoteVisible) {
                writeLog([NSString stringWithFormat:@"[MUSIC-STATE] isInlineRemoteContentVisible=%d", r]);
            }
            gInlineRemoteVisible = r;
            gInlineRemoteAt = [NSDate timeIntervalSinceReferenceDate];
            if (r) BTShrinkSchedulePoll();
        }
    } @catch (__unused NSException *e) {}
    return r;
}
%end

// —— CSRemoteContentInlineManager：内联远程内容 present/remove（最直接的展开/收起回调）——
%hook CSRemoteContentInlineManager
- (void)presentInlineRemoteContent:(id)content animatePresentation:(BOOL)animate {
    %orig;
    @try {
        if (prefEnabled()) {
            NSString *cls = content ? NSStringFromClass([content class]) : @"-";
            writeLog([NSString stringWithFormat:@"[MUSIC-STATE] presentInlineRemoteContent cls=%@ animate=%d", cls, animate]);
            gInlineRemoteVisible = YES;
            gInlineRemoteAt = [NSDate timeIntervalSinceReferenceDate];
            BTShrinkSchedulePoll();
        }
    } @catch (__unused NSException *e) {}
}
- (void)removeInlineRemoteContentWithAnimatedDismissal:(BOOL)animated {
    %orig;
    @try {
        if (prefEnabled()) {
            writeLog([NSString stringWithFormat:@"[MUSIC-STATE] removeInlineRemoteContent animated=%d", animated]);
            gInlineRemoteVisible = NO;
            gInlineRemoteAt = [NSDate timeIntervalSinceReferenceDate];
            BTShrinkSchedulePoll();
        }
    } @catch (__unused NSException *e) {}
}
%end

// ===================== 加载入口 =====================
// ===================== 进程级单例锁（双目录防重复注入） =====================
// deb 实体放 /var/jb/Library/MobileSubstrate/DynamicLibraries（dpkg 登记），
// postinst 再复制一份到 NathanLR/ElleKit 实际扫描的 /var/jb/usr/lib/TweakInject。
// 若注入器两个目录都扫描，同一 dylib 会在 SpringBoard 被加载两次，产生两套标签/重复 hook。
// 用 flock 排他锁保证只有第一个实例装配：
//   >=0 已持锁（fd 故意不 close，进程存活期间一直持有，退出时内核自动释放）；
//   -1  锁机制不可用（fail-open，绝不因此阻止加载）；
//   -2  已有另一镜像实例持锁（本实例为重复加载，应直接退出）。
static int ltAcquireSingletonLock(void) {
    const char *lockPath = "/var/mobile/Library/LockTime.singleton.lock";
    int fd = open(lockPath, O_CREAT | O_RDWR, 0666);
    if (fd < 0) return -1;
    chmod(lockPath, 0666);
    if (flock(fd, LOCK_EX | LOCK_NB) == 0) return fd;
    int savedErrno = errno;
    close(fd);
    if (savedErrno == EWOULDBLOCK) return -2;
    return -1;
}

#include <stdio.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/stat.h>

__attribute__((constructor(101)))
static void ltPosixEarlyMarker(void) {
    char buf[256];
    int n = snprintf(buf, sizeof(buf), "version=v200\nstage=posix-early-constructor\npid=%d\n", (int)getpid());
    if (n > 0) {
        int fd = open("/var/mobile/LockTime.ctor", O_WRONLY | O_CREAT | O_TRUNC, 0666);
        if (fd >= 0) {
            ssize_t r = write(fd, buf, (size_t)n);
            (void)r;
            close(fd);
            chmod("/var/mobile/LockTime.ctor", 0666);
        }
        char lbuf[256];
        int ln = snprintf(lbuf, sizeof(lbuf), "v199 posix-early-constructor pid=%d uid=%d dylib dlopen OK\n", (int)getpid(), (int)getuid());
        if (ln > 0) {
            int lfd = open("/var/mobile/LockTime.log", O_WRONLY | O_CREAT | O_APPEND, 0666);
            if (lfd >= 0) {
                ssize_t r2 = write(lfd, lbuf, (size_t)ln);
                (void)r2;
                close(lfd);
                chmod("/var/mobile/LockTime.log", 0666);
            }
        }
    }
}

%ctor {
    // 注入铁证：ctor 一进来就用 Foundation 独立写标记文件（不依赖日志句柄/单例锁）。
    // 面板“查看诊断日志”读它判断 dylib 是否真的被 SpringBoard 加载。
    @try {
        NSString *ctorPath = @"/var/mobile/LockTime.ctor";
        NSString *selfPath = @"(unknown)";
        Dl_info info;
        // 取本 dylib 内一个静态函数的地址，dladdr 即可返回该镜像的实际加载路径
        // （不能用 &ctor：%ctor 是 Logos 关键字，源码层无此 C 符号）。
        if (dladdr((void *)&BTFindBuiltinFont, &info) && info.dli_fname) {
            selfPath = [NSString stringWithUTF8String:info.dli_fname];
        }
        NSString *mark = [NSString stringWithFormat:
            @"version=v200\ntime=%@\nproc=%@\npid=%d\nselfPath=%@\n",
            [NSDate date], [[NSProcessInfo processInfo] processName], getpid(), selfPath];
        [mark writeToFile:ctorPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
        chmod("/var/mobile/LockTime.ctor", 0666);
    } @catch (__unused NSException *e) {}

    int ltLockState = ltAcquireSingletonLock();
    if (ltLockState == -2) {
        // 双目录重复加载：不写启动头、不装配，避免双标签/重复 hook。
        return;
    }
    writeLog(@"LockTime v200 已加载（时间1/时间2 合并版，iOS17 nathanlr rootless，原生时间框门控三层预览）");
    @autoreleasepool {
        dispatch_async(dispatch_get_main_queue(), ^{ registerCustomFonts(); LTAttachNativeEditIntegration(); });
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                         NULL, &prefsChanged,
                                         (__bridge CFStringRef)kPrefsChangedNotification,
                                         NULL, CFNotificationSuspensionBehaviorDeliverImmediately);

        // 候选锁屏通知（真机诊断后按实际可用名称裁剪）
        NSArray *appearNames = @[
            @"SBLockScreenViewDidAppearNotification",
            @"SBDashBoardViewPresentedNotification",
            @"SBFLockScreenPresentedNotification",
            @"SBLockScreenDidAppearNotification"
        ];
        NSArray *disappearNames = @[
            @"SBLockScreenViewDidDisappearNotification",
            @"SBDashBoardViewDismissedNotification",
            @"SBFLockScreenDismissedNotification",
            @"SBLockScreenDidDisappearNotification"
        ];
        for (NSString *n in appearNames)
            [[NSNotificationCenter defaultCenter] addObserverForName:n object:nil
                                                                queue:[NSOperationQueue mainQueue]
                                                           usingBlock:^(NSNotification *note) { lockScreenDidAppear([NSString stringWithFormat:@"notify:%@", n]); }];
        for (NSString *n in disappearNames)
            [[NSNotificationCenter defaultCenter] addObserverForName:n object:nil
                                                                queue:[NSOperationQueue mainQueue]
                                                           usingBlock:^(NSNotification *note) { lockScreenDidDisappear([NSString stringWithFormat:@"notify:%@", n]); }];

        // 启动兜底：SpringBoard 视图树就绪后多次尝试挂载
        for (NSNumber *d in @[@1.0, @2.5, @5.0, @9.0]) {
            NSString *src = [NSString stringWithFormat:@"boot-%.1fs", d.doubleValue];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(d.doubleValue * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ lockScreenDidAppear(src); });
        }
    }
}
