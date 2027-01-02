#!/bin/bash
set -eu
mkdir -p Build
cd Build
out=A2Roll.framework
mkdir -p "$out"
sdk=$(xcrun --sdk iphoneos --show-sdk-path)
xcrun --sdk iphoneos clang -target arm64-apple-ios17.0 -isysroot "$sdk" -fobjc-arc -c ../A2Roll/Lifecycle.m -o Life.o
xcrun --sdk iphoneos swiftc -sdk "$sdk" -swift-version 5 -target arm64-apple-ios17.0 -O -whole-module-optimization -emit-library -module-name A2Roll ../A2Roll/*.swift Life.o -Xlinker -install_name -Xlinker @rpath/A2Roll.framework/A2Roll -o "$out/A2Roll"
python3 - <<'PY'
import plistlib
p=dict(CFBundleName='A2Roll',CFBundleIdentifier='com.roshf0rt.ycama2.A2Roll',
       CFBundlePackageType='FMWK',CFBundleExecutable='A2Roll',CFBundleShortVersionString='1.0',
       CFBundleVersion='1',MinimumOSVersion='17.0',CFBundleSupportedPlatforms=['iPhoneOS'],
       CFBundleInfoDictionaryVersion='6.0',CFBundleDevelopmentRegion='en')
open('A2Roll.framework/Info.plist','wb').write(plistlib.dumps(p,fmt=plistlib.FMT_BINARY))
PY
plutil -lint "$out"/Info.plist
file "$out"/A2Roll
otool -L "$out"/A2Roll
zip -qr A2Roll.zip "$out"
