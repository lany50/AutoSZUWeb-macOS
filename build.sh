#!/bin/bash
# 构建 AutoSZUWeb（arm64, macOS 14+），并组装本地签名的 .app
# 用法: ./build.sh   →  产物: build/AutoSZUWeb.app
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
source "$ROOT/tools/macos-toolchain.sh"
SRC="$ROOT/src-tree"
APP="$ROOT/build/AutoSZUWeb.app"
VERSION="$(sed -n 's/.*String = "\([^"]*\)".*/\1/p' "$SRC/include/app_version.h")"

mkdir -p "$ROOT/build"
OBJECT_DIR="$(mktemp -d "$ROOT/build/.objects.XXXXXX")"
trap 'rm -rf "$OBJECT_DIR"' EXIT
# Compile each translation unit separately, so diagnostics identify the affected file.
sources=(
  AutoSZUWeb.cpp
  commands.cpp
  verified_auth.cpp
  web.cpp
  srun.cpp
  cli.cpp
  config.cpp
  internal/credential_crypto.cpp
  platform_support.cpp
  runtime.cpp
  sys.cpp
  uninstall.cpp
  user_data.cpp
  status.cpp
  network_observation.cpp
  campus_hint.cpp
  macos/environment.cpp
  macos/global_cli.cpp
  macos/resident.cpp
  macos/proxy_tunnel.cpp
  macos/proxy_pause.cpp
  json_store.cpp
  settings.cpp
  event_history.cpp
  wake_signal.cpp
  macos/network_events.mm
  macos/app_windows.mm
  macos/ui.mm
  macos/statusbar.mm
  macos/netstats.mm
  macos/notify.mm
  macos/sys.cpp
  macos/file_path.cpp
  macos/runtime_status.cpp
  macos/wifi_recovery.mm
  posix/network.cpp
  posix/single_instance.cpp
)
objects=()
for unit in "${sources[@]}"; do
  object="$OBJECT_DIR/${unit//\//_}.o"
  printf '==> 编译 %s\n' "$unit"
  "$CXX" "${COMMON[@]}" -O2 -c "$SRC/src/$unit" -o "$object"
  objects+=("$object")
done
echo "==> 链接"
"$CXX" "${COMMON[@]}" -O2 "${objects[@]}" \
  -framework CoreWLAN -framework Cocoa -framework Security -framework Foundation -framework UserNotifications -framework SystemConfiguration \
  "$FW_SRC/libcurl.4.dylib" "$FW_SRC/libssl.3.dylib" "$FW_SRC/libcrypto.3.dylib" \
  -o "$OBJECT_DIR/AutoSZUWeb"
mv "$OBJECT_DIR/AutoSZUWeb" "$ROOT/build/AutoSZUWeb"

echo "==> 组装 bundle"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Frameworks" "$APP/Contents/Resources"
cp "$ROOT/build/AutoSZUWeb" "$APP/Contents/MacOS/AutoSZUWeb"
cp "$FW_SRC"/*.dylib "$APP/Contents/Frameworks/"
cp "$SRC/res/szu/AppIcon.icns" "$SRC/res/szu/SZUEmblem.pdf" "$APP/Contents/Resources/"
cp "$SRC/res/szu/SOURCE.md" "$APP/Contents/Resources/BrandingSources.md"
cp "$ROOT/LICENSE" "$ROOT/THIRD_PARTY_NOTICES.md" "$APP/Contents/Resources/"
cp -R "$ROOT/licenses" "$APP/Contents/Resources/licenses"
sed -e "s/@PROJECT_VERSION@/$VERSION/g" "$SRC/Info.plist.in" > "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist" >/dev/null

echo "==> 签名"
SIGN_ID="${MACOS_SIGN_IDENTITY:-AutoSZUWeb Local Signing}"
if codesign --force --sign "$SIGN_ID" --entitlements "$SRC/packaging/entitlements.plist" "$APP" 2>/dev/null; then
    echo "    使用固定身份: $SIGN_ID"
else
    echo "    未找到签名身份，使用 ad-hoc 本地签名"
    codesign --force --sign - --entitlements "$SRC/packaging/entitlements.plist" "$APP"
fi
codesign --verify --deep --strict "$APP"

echo "==> 完成: $APP ($(plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist"))"
