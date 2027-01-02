#!/bin/bash
set -eu
mkdir -p Build
cd Build
cp ../Studio/Tests.txt main.swift
xcrun swiftc ../Studio/Session.swift main.swift -o check-session
./check-session
out=YCStudio.framework
mkdir -p "$out"
sdk=$(xcrun --sdk iphoneos --show-sdk-path)
xcrun --sdk iphoneos metal -target air64-apple-ios18.0 -c ../Studio/Grade.metal -o grade.air
xcrun --sdk iphoneos metallib grade.air -o "$out/Studio.metallib"
xcrun --sdk iphoneos clang -target arm64-apple-ios18.0 -isysroot "$sdk" -fobjc-arc -c ../Studio/Lifecycle.m -o Life.o
xcrun --sdk iphoneos swiftc -sdk "$sdk" -swift-version 5 -target arm64-apple-ios18.0 -O -whole-module-optimization -emit-library -module-name YCStudio ../Studio/*.swift Life.o -Xlinker -install_name -Xlinker @rpath/YCStudio.framework/YCStudio -o "$out/YCStudio"
python3 - <<'PY'
import plistlib
p=dict(CFBundleName='YCStudio',CFBundleIdentifier='com.roshf0rt.godoxstudio.YCStudio',
       CFBundlePackageType='FMWK',CFBundleExecutable='YCStudio',CFBundleShortVersionString='1.0',
       CFBundleVersion='1',MinimumOSVersion='18.0',CFBundleSupportedPlatforms=['iPhoneOS'],
       CFBundleInfoDictionaryVersion='6.0',CFBundleDevelopmentRegion='en')
open('YCStudio.framework/Info.plist','wb').write(plistlib.dumps(p,fmt=plistlib.FMT_BINARY))
PY
plutil -lint "$out"/Info.plist
file "$out"/YCStudio
otool -L "$out"/YCStudio
zip -qr YCStudio.zip "$out"
