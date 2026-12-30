# Makefile — FFVN Kernel Instrumentation (iOS ARM64)
SDK      := $(shell xcrun --sdk iphoneos --show-sdk-path 2>/dev/null)
CC       := clang
CXX      := clang++

ARCH     := -arch arm64 -miphoneos-version-min=14.0
SYSROOT  := $(if $(SDK),-isysroot $(SDK),)
CFLAGS   := $(ARCH) $(SYSROOT) -O2 -Wall -Wextra -Iinclude -fobjc-arc
LDFLAGS  := $(ARCH) $(SYSROOT) -lsqlite3 -framework Foundation -framework UIKit -framework QuartzCore -framework CoreGraphics -framework Metal -framework AVFoundation -framework Security

SRCS_C   := src/kernel_mem.c src/math_w2s.c src/entity_loop.c src/aim_ctrl.c src/integrity_guard.c
SRCS_MM  := src/esp_overlay.mm src/hud_panel.mm src/main.mm
OBJS     := $(SRCS_C:.c=.o) $(SRCS_MM:.mm=.o)

TARGET   := build/dmetrics

all: $(TARGET)

build:
	mkdir -p build

$(TARGET): build $(OBJS)
	$(CXX) $(OBJS) $(LDFLAGS) -o $@

%.o: %.c
	$(CC) $(CFLAGS) -std=c11 -c $< -o $@

%.o: %.mm
	$(CXX) $(CFLAGS) -std=c++17 -c $< -o $@

clean:
	rm -rf build $(OBJS)

.PHONY: all clean
