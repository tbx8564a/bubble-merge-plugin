# 纯 clang 编 arm64 dylib（学纯情の助手方式，不用 Theos）
# 在 GitHub Actions macOS runner 上运行；本地 Linux 无 iOS SDK 不能编。

SDK := $(shell xcrun --sdk iphoneos --show-sdk-path)
CC := xcrun -sdk iphoneos clang
TARGET := arm64-apple-ios15.0

CFLAGS := -target $(TARGET) -isysroot $(SDK) -fobjc-arc -O2 -Wall
LDFLAGS := -target $(TARGET) -isysroot $(SDK) -dynamiclib \
           -framework Foundation -framework UIKit -framework QuartzCore

SOURCES := Sources/BubbleMergeProbe.m
OUTPUT := build/BubbleMergeProbe.dylib

all: $(OUTPUT)

$(OUTPUT): $(SOURCES)
	mkdir -p build
	$(CC) $(CFLAGS) $(LDFLAGS) -o $@ $(SOURCES)
	# ad-hoc 签名，LCSign 注入时会重签
	codesign -f -s - $@ || true
	file $@

clean:
	rm -rf build
