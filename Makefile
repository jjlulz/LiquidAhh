export TARGET := iphone:clang:latest:12.0
export ARCHS = arm64
# rootful on purpose: iOS 12 jailbreaks (checkra1n / Amethyst) are not rootless
export THEOS_PACKAGE_SCHEME =

INSTALL_TARGET_PROCESSES = SpringBoard

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = LiquidAss12 LiquidAss12UI LiquidAss12Extra

LiquidAss12_FILES = Tweak.x LGSupport.m LGGlass.m
LiquidAss12_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-unused-function
LiquidAss12_FRAMEWORKS = UIKit QuartzCore CoreGraphics

# system-wide LiquidGlassKit switches/sliders (runs inside apps + Settings, filter: com.apple.UIKit)
LiquidAss12UI_FILES = UISwitchSlider.x LGSupport.m
LiquidAss12UI_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-unused-function
LiquidAss12UI_FRAMEWORKS = UIKit

# lock screen keypad + keyboard background (SpringBoard and apps, filter: com.apple.UIKit)
LiquidAss12Extra_FILES = ExtraHosts.x LGSupport.m LGGlass.m
LiquidAss12Extra_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-unused-function
LiquidAss12Extra_FRAMEWORKS = UIKit QuartzCore CoreGraphics

include $(THEOS_MAKE_PATH)/tweak.mk

SUBPROJECTS += liquidass12prefs
include $(THEOS_MAKE_PATH)/aggregate.mk
