#!/bin/bash
set -euo pipefail

rm -rf build/
mkdir -p build

echo "Build Started!"
echo

# xcpretty 是可选的：CI 上没有就退回 cat，不能因为少装一个格式化工具就整条流水线失败
if command -v xcpretty >/dev/null 2>&1; then
  PRETTY="xcpretty"
else
  PRETTY="cat"
fi

xcodebuild \
  -project lara.xcodeproj \
  -scheme lara \
  -configuration Debug \
  -sdk iphoneos \
  -arch arm64e \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  CODE_SIGN_ENTITLEMENTS="Config/lara.entitlements" \
  archive \
  -archivePath "$PWD/build/lara.xcarchive" 2>&1 | tee build/xcodebuild.log | $PRETTY

APP_PATH="$PWD/build/lara.xcarchive/Products/Applications/lara.app"
if [ ! -d "$APP_PATH" ]; then
  echo "Missing app at $APP_PATH"
  tail -n 120 build/xcodebuild.log || true
  exit 1
fi
rm -rf "$PWD/build/Payload"
mkdir -p "$PWD/build/Payload"
cp -R "$APP_PATH" "$PWD/build/Payload/"

plutil -replace UIFileSharingEnabled -bool YES "$PWD/build/Payload/lara.app/Info.plist"

if ! command -v ldid >/dev/null 2>&1; then
  echo "ERROR: ldid not installed. Install with: brew install ldid" >&2
  exit 1
fi
ldid -SConfig/lara.entitlements "$PWD/build/Payload/lara.app/lara"
(cd "$PWD/build" && /usr/bin/zip -qry lara.ipa Payload)

echo
echo "=== 产物 ==="
ls -lh build/lara.ipa
echo "=== lara 可执行文件架构 ==="
file build/Payload/lara.app/lara || true
echo "=== ldid 后的 entitlements ==="
ldid -e build/Payload/lara.app/lara | head -5 || true

echo
echo "build successful!"
echo "ipa at: build/lara.ipa"
exit 0
