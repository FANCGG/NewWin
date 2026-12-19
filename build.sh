#!/bin/bash
# 构建 NewWin.app（通用二进制 arm64 + x86_64）、签名、打 zip 与 DMG 安装镜像
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="NewWin"
EXEC_NAME="NewWin"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ROOT/Resources/Info.plist")"
MIN_MACOS="13.0"
SDK="$(xcrun --show-sdk-path)"
# 自签名证书：同一身份 → 每次重编译/更新后「自动化」授权不失效
IDENTITY="Nod Self Signed"

APP="$ROOT/dist/$APP_NAME.app"
BUILD="$ROOT/build"
STAGE="$ROOT/dmg"

rm -rf "$APP" "$BUILD" "$STAGE"
mkdir -p "$BUILD" "$APP/Contents/MacOS" "$APP/Contents/Resources" "$STAGE"

echo "==> 编译 (arm64 / x86_64)…"
SOURCES=(
  "$ROOT/Sources/main.swift"
  "$ROOT/Sources/SettingsStore.swift"
  "$ROOT/Sources/SettingsWindowController.swift"
  "$ROOT/Sources/DockClickWatcher.swift"
  "$ROOT/Sources/LoginItem.swift"
  "$ROOT/Sources/UpdateChecker.swift"
  "$ROOT/Sources/UpdateInstaller.swift"
)
for ARCH in arm64 x86_64; do
  if swiftc -O -swift-version 5 \
      -target "${ARCH}-apple-macos${MIN_MACOS}" -sdk "$SDK" \
      "${SOURCES[@]}" \
      -o "$BUILD/${EXEC_NAME}-${ARCH}" 2>"$BUILD/err-${ARCH}.log"; then
    echo "    ${ARCH} OK"
  else
    echo "    ${ARCH} 编译失败："; cat "$BUILD/err-${ARCH}.log" | tail -20
    if [ "$ARCH" = "arm64" ]; then exit 1; fi
  fi
done

if [ -f "$BUILD/${EXEC_NAME}-arm64" ] && [ -f "$BUILD/${EXEC_NAME}-x86_64" ]; then
  lipo -create "$BUILD/${EXEC_NAME}-arm64" "$BUILD/${EXEC_NAME}-x86_64" -output "$APP/Contents/MacOS/${EXEC_NAME}"
else
  cp "$BUILD/${EXEC_NAME}-arm64" "$APP/Contents/MacOS/${EXEC_NAME}"
fi
chmod +x "$APP/Contents/MacOS/${EXEC_NAME}"

cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
printf 'APPL????' > "$APP/Contents/PkgInfo"

echo "==> 签名（${IDENTITY}）…"
if security find-identity -v -p codesigning 2>/dev/null | grep -q "$IDENTITY"; then
  codesign --force --sign "$IDENTITY" --timestamp=none "$APP" >/dev/null \
    || { echo "    签名失败，回退 ad-hoc（更新后需重新授权）"; codesign --force --sign - --timestamp=none "$APP" >/dev/null; }
else
  echo "    ⚠️ 找不到证书「${IDENTITY}」，回退 ad-hoc —— 这版更新后需要重新授权"
  codesign --force --sign - --timestamp=none "$APP" >/dev/null
fi
codesign --verify --strict --verbose=1 "$APP" 2>&1 | tail -2
codesign -d -r- "$APP" 2>&1 | grep designated || true

echo "==> 打包 zip…"
ZIP="$ROOT/dist/${APP_NAME}-${VERSION}.zip"
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"

echo "==> 制作 DMG 安装镜像…"
ditto "$APP" "$STAGE/$APP_NAME.app"
ln -s /Applications "$STAGE/Applications"
cp "$ROOT/Resources/安装说明（首次打开必看）.txt" "$STAGE/安装说明（首次打开必看）.txt"
cp "$APP/Contents/Resources/AppIcon.icns" "$STAGE/.VolumeIcon.icns"
xcrun SetFile -a C "$STAGE" 2>/dev/null || true
DMG="$ROOT/dist/${APP_NAME}-${VERSION}.dmg"
rm -f "$DMG"
hdiutil create -volname "$APP_NAME" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
hdiutil verify "$DMG" 2>&1 | tail -1
rm -rf "$STAGE"

echo "==> 完成（版本 ${VERSION}）"
lipo -info "$APP/Contents/MacOS/${EXEC_NAME}"
ls -la "$ROOT/dist"
