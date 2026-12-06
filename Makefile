TARGET := iphone:clang:latest:15.0
ARCHS := arm64e arm64

include $(THEOS)/makefiles/common.mk

TWEAK_NAME := TRBootStrap

TRBootStrap_FILES := TRBootStrap.m
TRBootStrap_CFLAGS := -fobjc-arc -O2 -Wall
TRBootStrap_FRAMEWORKS := Foundation
TRBootStrap_PRIVATE_FRAMEWORKS := SpringBoardServices

include $(THEOS_MAKE_PATH)/tweak.mk
