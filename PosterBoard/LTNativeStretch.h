#import <UIKit/UIKit.h>


// 192 原生拉伸共享模块（SpringBoard 与 PosterBoard 编译同一份实现）。
// 原则：不创建自绘时钟 label，不隐藏原生时间视图；直接给原生 CSProminentTimeView 内的原生 UILabel
// 设置 axs66 可变字体（HGHT/wdth/wght 轴），并通过原生 frame.origin 补偿让字形墨顶固定、向下拉长。
// 液态玻璃层仅做 CABackdropLayer 材质模糊，字形 mask 用 UILabel textRectForBounds 原生排版矩形生成。

typedef struct LTNProviderBlocks {
    BOOL (^enabled)(void);          // 当前是否启用 axs66 原生字体拉长（第1字体模式）
    CGFloat (^hght)(void);          // HGHT 100~500（实时值，支持回缩插值）
    CGFloat (^wdth)(void);          // wdth 60~100
    CGFloat (^pointSize)(void);     // 原生 label 使用的字号（<=0 时沿用原生 pointSize）
    CGFloat (^wght)(void);          // wght 1~1000
    BOOL (^glassEnabled)(void);     // 玻璃强度层开关
    CGFloat (^glassStrength)(void); // 玻璃强度 0~1
    void (^onNativeWeight)(CGFloat wght); // 195：原生字体下发权重变化时同步（用于原生粗细滑杆跟随）
} LTNProviderBlocks;

void LTNSetProviders(LTNProviderBlocks providers, void (^logBlock)(NSString *));
void LTNInstallHooks(void);
void LTNSetForcedWeight(CGFloat w);

// 对指定原生时间视图应用/恢复拉长字体与原生 label frame
void LTNApplyToTimeView(UIView *tv);
void LTNRestoreTimeView(UIView *tv);
void LTNRestoreTimeViewsInView(UIView *root);

// 原生 label 当前字形墨水框（window 坐标，供原生 reticle 拉伸与把手贴角使用）
CGRect LTNInkRectInWindowForTimeView(UIView *tv);

// 原生时间视图内 label 的玻璃层同步（强度>0 时显示玻璃材质层，0 时恢复原生文字颜色）
void LTNGlassSyncOnTimeView(UIView *tv);

// 纯 runtime hook 辅助（本类直接实现替换，继承实现 class_addMethod 到本类，绝不污染父类）
BOOL LTNRuntimeHook(Class cls, SEL sel, IMP newImp, IMP *outOrig);

