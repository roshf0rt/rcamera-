#!/bin/bash
set -eu
mkdir -p Build
for name in YCPhotos YCAction; do
  out="Build/$name.appex"
  mkdir -p "$out"
  xcrun --sdk iphoneos swiftc -swift-version 5 -parse-as-library -application-extension -O -whole-module-optimization -target arm64-apple-ios18.0 -module-name "$name" -D "$name" -sdk "$(xcrun --sdk iphoneos --show-sdk-path)" -Xlinker -e -Xlinker _NSExtensionMain -emit-executable Sources/*.swift -o "$out/$name"
  file "$out/$name"
  otool -L "$out/$name"
  python3 metadata.py "$name"
  plutil -lint "$out/Info.plist"
done
(cd Build && zip -qr extensions.zip YCPhotos.appex YCAction.appex)
