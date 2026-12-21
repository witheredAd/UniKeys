ARCHS ?= arm64
SDK := $(shell xcrun --sdk macosx --show-sdk-path)
CXX := $(shell xcrun --sdk macosx --find clang++)
ARCH_FLAGS := $(foreach a,$(ARCHS),-arch $(a))

CXXFLAGS := -std=c++20 -O2 -Wall -Wextra -Wno-unused-parameter $(ARCH_FLAGS) -isysroot $(SDK) -fobjc-arc -x objective-c++
LDFLAGS := $(ARCH_FLAGS) -isysroot $(SDK) \
	-framework Cocoa \
	-framework QuartzCore \
	-framework Carbon \
	-framework IOKit \
	-framework CoreGraphics \
	-framework ApplicationServices

BUILD_DIR := build
APP := $(BUILD_DIR)/UniKeys.app
BIN := $(APP)/Contents/MacOS/UniKeys

SRCS := src/KeyLayout.mm src/KeyInjector.mm src/TouchHidEngine.mm src/FocusMonitor.mm src/CandidateMonitor.mm src/KeyboardView.mm src/main.mm
HDRS := src/KeyLayout.h src/KeyInjector.h src/TouchHidEngine.h src/FocusMonitor.h src/CandidateMonitor.h src/KeyboardView.h
OBJS := $(patsubst src/%.mm,$(BUILD_DIR)/%.o,$(SRCS))

.PHONY: all run install clean

all: $(APP)

$(BUILD_DIR):
	mkdir -p $(BUILD_DIR)

$(BUILD_DIR)/%.o: src/%.mm $(HDRS) | $(BUILD_DIR)
	$(CXX) $(CXXFLAGS) -c $< -o $@

$(APP): $(OBJS) resources/Info.plist resources/AppIcon.icns
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources
	cp resources/Info.plist $(APP)/Contents/Info.plist
	cp resources/AppIcon.icns $(APP)/Contents/Resources/AppIcon.icns
	$(CXX) $(LDFLAGS) $(OBJS) -o $(BIN)
	codesign -s - --pagesize 16384 --identifier org.unixnu.unikeys --force --deep $(APP)

run: $(APP)
	open $(APP)

install: $(APP)
	rm -rf /Applications/UniKeys.app
	cp -R $(APP) /Applications/UniKeys.app

clean:
	rm -rf $(BUILD_DIR)
