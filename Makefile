# The prebuilt Linux toolchain (sbingner/llvm-project) is LLVM 10 from 2020.
# Pin the SDK to the same vintage: iPhoneOS16.5 headers use annotations LLVM 10
# cannot parse (_Nullable_result, NS_SWIFT_SENDABLE), which fails with
# "could not build module 'Foundation'". 14.5 compiles cleanly.
TARGET := iphone:clang:14.5:14.0
ARCHS := arm64 arm64e

include $(THEOS)/makefiles/common.mk

TWEAK_NAME := TRBootStrap

TRBootStrap_FILES := TRBootStrap.m
TRBootStrap_CFLAGS := -fobjc-arc -O2 -Wall
TRBootStrap_FRAMEWORKS := Foundation
TRBootStrap_PRIVATE_FRAMEWORKS := SpringBoardServices
# dispatch_once blocks use function-local statics, which emit the C++ guard
# helpers __cxa_guard_acquire/__cxa_guard_release. Link libc++ for those.
TRBootStrap_LIBRARIES := c++

include $(THEOS_MAKE_PATH)/tweak.mk
