#!/usr/bin/env bash
# 构建「深大助手」：测试 → Release 构建 → 合入校徽 / App 图标 / 校园网认证内核 → 签名 → 打包（可选安装）
# 用法：
#   ./scripts/build_release.sh            只构建与打包 dist/
#   ./scripts/build_release.sh --install  构建后安装到 /Applications 并启动
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PROJECT="$ROOT_DIR/SZUReservationAssistant.xcodeproj"
SCHEME="SZUReservationAssistant"
DERIVED="${SZU_DERIVED_DATA:-$ROOT_DIR/build/DerivedData}"
DIST_DIR="${SZU_DIST_DIR:-$ROOT_DIR/dist}"
RELEASE_APP="$DERIVED/Build/Products/Release/SZUReservationAssistant.app"
DIST_APP="$DIST_DIR/SZUReservationAssistant.app"
RESOURCES="$ROOT_DIR/Resources"

INSTALL_FLAG="${1:-}"
MONOREPO="$(dirname "$ROOT_DIR")"
ENGINE_VERSION=""
if [[ -f "$MONOREPO/src-tree/include/app_version.h" && -f "$MONOREPO/tools/macos-toolchain.sh" ]]; then
  ENGINE_VERSION="$(sed -nE 's/.*String[[:space:]]*=[[:space:]]*"([0-9]+\.[0-9]+\.[0-9]+(-szu)?)".*/\1/p' "$MONOREPO/src-tree/include/app_version.h")"
  [[ -n "$ENGINE_VERSION" ]] || { echo "Cannot identify the embedded network engine version" >&2; exit 1; }
  # Capture provenance for releases built from a clean Git checkout.
  SOURCE_COMMIT=""
  if git -C "$MONOREPO" rev-parse --verify HEAD >/dev/null 2>&1 && [[ -z "$(git -C "$MONOREPO" status --porcelain)" ]]; then
    SOURCE_COMMIT="$(git -C "$MONOREPO" rev-parse HEAD)"
  fi
  # Build the embedded executable from this checkout. Never package a helper from another release.
  MACOS_SIGN_IDENTITY=- "$MONOREPO/build.sh"
  ENGINE="$MONOREPO/build/AutoSZUWeb"
  RUNTIMES="$MONOREPO/deps/runtime-macos-arm64"
  BRANDING="$MONOREPO/src-tree/res/szu"
  ENGINE_LICENSES="$MONOREPO"
else
  ENGINE="$RESOURCES/Helpers/AutoSZUWeb.bin"
  RUNTIMES="$RESOURCES/Helpers/Frameworks"
  BRANDING="$RESOURCES"
  ENGINE_LICENSES="$RESOURCES/Distribution/engine"
fi

echo "==> [1/5] Running XCTest suite..."
xcodebuild -project "$PROJECT" \
  -scheme "$SCHEME" \
  -configuration Debug -destination "platform=macOS,arch=$(uname -m)" -parallel-testing-enabled NO \
  -derivedDataPath "$DERIVED" \
  -onlyUsePackageVersionsFromResolvedFile test -quiet

echo "==> [2/5] Building Release .app..."
xcodebuild -project "$PROJECT" \
  -scheme "$SCHEME" \
  -configuration Release -destination "platform=macOS,arch=$(uname -m)" \
  -derivedDataPath "$DERIVED" \
  -onlyUsePackageVersionsFromResolvedFile ARCHS=arm64 ONLY_ACTIVE_ARCH=YES build -quiet

echo "==> [3/5] Embedding emblem, icon and campus-network engine..."
APP_RES="$RELEASE_APP/Contents/Resources"
mkdir -p "$APP_RES"
cp "$BRANDING/SZUEmblem.pdf" "$APP_RES/SZUEmblem.pdf"
cp "$BRANDING/AppIcon.icns" "$APP_RES/AppIcon.icns"
if [[ -f "$BRANDING/SOURCE.md" ]]; then
  cp "$BRANDING/SOURCE.md" "$APP_RES/BrandingSources.md"
else
  cp "$BRANDING/校徽素材来源.md" "$APP_RES/BrandingSources.md"
fi
rm -f "$APP_RES/校徽素材来源.md"
rm -rf "$APP_RES/Helpers"
mkdir -p "$APP_RES/Helpers/Frameworks"
cp "$ENGINE" "$APP_RES/Helpers/AutoSZUWeb.bin"
chmod 755 "$APP_RES/Helpers/AutoSZUWeb.bin"
cp "$RUNTIMES/"*.dylib "$APP_RES/Helpers/Frameworks/"
cp "$RESOURCES/Distribution/CAMPUS-NETWORK.md" "$APP_RES/Helpers/README.md"
mkdir -p "$APP_RES/Licenses"
ditto "$ENGINE_LICENSES/licenses" "$APP_RES/Licenses/engine-dependencies"
cp "$ENGINE_LICENSES/LICENSE" "$APP_RES/Licenses/LICENSE-AutoSZUWeb.txt"
cp "$ENGINE_LICENSES/THIRD_PARTY_NOTICES.md" "$APP_RES/Licenses/"
cp "$RESOURCES/Distribution/LICENSE-Sparkle.txt" "$APP_RES/Licenses/"
test -x "$RELEASE_APP/Contents/Frameworks/Sparkle.framework/Sparkle"

# 资源是在 Xcode 签名之后加进去的，必须重签，否则 CodeResources 与内容不一致。
echo "==> [4/5] Re-signing and verifying..."
# Xcode may reuse the built property list across invocations.
if /usr/bin/plutil -extract SZUEngineVersion raw "$RELEASE_APP/Contents/Info.plist" >/dev/null 2>&1; then
  /usr/bin/plutil -remove SZUEngineVersion "$RELEASE_APP/Contents/Info.plist"
fi
if [[ -n "$ENGINE_VERSION" ]]; then
  /usr/bin/plutil -insert SZUEngineVersion -string "$ENGINE_VERSION" "$RELEASE_APP/Contents/Info.plist"
fi
if /usr/bin/plutil -extract SZUSourceRevision raw "$RELEASE_APP/Contents/Info.plist" >/dev/null 2>&1; then
  /usr/bin/plutil -remove SZUSourceRevision "$RELEASE_APP/Contents/Info.plist"
fi
if [[ -n "${SOURCE_COMMIT:-}" ]]; then
  /usr/bin/plutil -insert SZUSourceRevision -string "$SOURCE_COMMIT" "$RELEASE_APP/Contents/Info.plist"
fi
# Remove Xcode's debug map, including absolute source paths, before signing the host.
xcrun strip -S -x "$RELEASE_APP/Contents/MacOS/SZUReservationAssistant"
codesign --force --sign - --timestamp=none "$RELEASE_APP"
codesign --verify --deep --strict "$RELEASE_APP"

LSUI="$(/usr/libexec/PlistBuddy -c 'Print :LSUIElement' "$RELEASE_APP/Contents/Info.plist")"
ATS="$(/usr/libexec/PlistBuddy -c 'Print :NSAppTransportSecurity:NSAllowsArbitraryLoads' "$RELEASE_APP/Contents/Info.plist")"
ICON="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIconFile' "$RELEASE_APP/Contents/Info.plist")"
if [[ "$LSUI" != "true" ]]; then
  echo "ERROR: Expected LSUIElement=true, got $LSUI" >&2
  exit 1
fi
if [[ "$ATS" != "false" ]]; then
  echo "ERROR: Expected NSAllowsArbitraryLoads=false, got $ATS" >&2
  exit 1
fi
if [[ "$ICON" != "AppIcon" ]]; then
  echo "ERROR: Expected CFBundleIconFile=AppIcon, got $ICON" >&2
  exit 1
fi

echo "==> [5/5] Packaging dist/SZUReservationAssistant.app..."
mkdir -p "$DIST_DIR"
STAGING="$(mktemp -d "$DIST_DIR/.release.XXXXXX")"
trap 'rmdir "$STAGING" 2>/dev/null || true' EXIT
ditto "$RELEASE_APP" "$STAGING/SZUReservationAssistant.app"
codesign --verify --deep --strict "$STAGING/SZUReservationAssistant.app"
if [[ -e "$DIST_APP" ]]; then
  mkdir -p "$ROOT_DIR/build/previous-packages"
  older="$(mktemp -d "$ROOT_DIR/build/previous-packages/$(date +%Y%m%d-%H%M%S).XXXXXX")"
  mv "$DIST_APP" "$older/SZUReservationAssistant.app"
fi
mv "$STAGING/SZUReservationAssistant.app" "$DIST_APP"
echo "Built: $DIST_APP"

if [[ "$INSTALL_FLAG" == "--install" ]]; then
  "$ROOT_DIR/scripts/install_release.sh" "$DIST_APP"
fi
