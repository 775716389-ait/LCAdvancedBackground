#!/bin/sh
# Build LCAdvancedBackground.dylib (arm64, iOS 16+)
set -e
SDK="${SDK:-$(xcrun --sdk iphoneos --show-sdk-path 2>/dev/null || echo /opt/iphoneos.sdk)}"
CC="${CC:-clang}"
"$CC" -dynamiclib -arch arm64 -isysroot "$SDK" \
  -miphoneos-version-min=16.0 \
  -framework UIKit -framework Foundation \
  -o LCAdvancedBackground.dylib LCAdvancedBackground.m
echo "Built LCAdvancedBackground.dylib"
