DEBUG = 0
FINALPACKAGE = 1

ARCHS = arm64 arm64e

include LockTime_Build.mk
include $(THEOS)/makefiles/common.mk

TWEAK_NAME = LockTime LockTimePB
LockTime_FILES = $(wildcard Hooks/*.xm Sources/*.m)
LockTime_CFLAGS = -fobjc-arc -I./Headers -I./Sources \
                  -Wno-unused-function -Wno-unused-variable -Wno-unused-but-set-variable \
                  -Wno-unused-parameter -Wno-unused-value
LockTime_FRAMEWORKS = UIKit Foundation CoreFoundation CoreText QuartzCore
# NathanLR + ElleKit 进程内只有 libellekit，没有独立 CydiaSubstrate.framework，
# 也不保证导出 MSHookMessageEx。改用 Logos internal generator：
#   - 50 个 %hook 全部由 Logos 生成的 register_hook() 走 method_setImplementation
#     纯 runtime 替换（沿继承链处理父类方法），不生成 MSHookMessageEx；
#   - 不注入 .linker_option "-framework","CydiaSubstrate"，不链接 substrate；
#   - -undefined dynamic_lookup 让其余未定义符号在运行时由注入环境解析。
LockTime_LOGOS_DEFAULT_GENERATOR = internal
LockTime_LDFLAGS = -undefined dynamic_lookup


# 201：PosterBoard 原生锁屏编辑辅助 dylib（原生时间框句柄/原生时钟隐藏/真实wght轴与颜色采集/原生框随动拉高/完成取消信号）。
# 源码独立在 PosterBoard/ 目录，绝不编进 SB dylib；纯 runtime method_setImplementation，零 Substrate/libellekit 依赖。
LockTimePB_FILES = PosterBoard/LockTimePB.m
LockTimePB_CFLAGS = -fobjc-arc -I./Sources \
                    -Wno-unused-function -Wno-unused-variable -Wno-unused-but-set-variable \
                    -Wno-unused-parameter -Wno-unused-value
LockTimePB_FRAMEWORKS = UIKit Foundation CoreFoundation CoreText QuartzCore
LockTimePB_LDFLAGS = -undefined dynamic_lookup

include $(THEOS_MAKE_PATH)/tweak.mk

SUBPROJECTS += LockTimePrefs
include $(THEOS_MAKE_PATH)/aggregate.mk
