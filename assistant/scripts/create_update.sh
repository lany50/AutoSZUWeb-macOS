#!/usr/bin/env bash
# Package a built, signed application for Sparkle and human download. Never exports signing keys.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="${1:-$ROOT/dist/SZUReservationAssistant.app}"
TOOLS_BASE="$ROOT/build/release-tools"
OWNER_REPO="lany50/AutoSZUWeb-macOS"
ACCOUNT="com.szu.reservation-assistant.updates"
SDK=2.10.1
SDK_SHA=1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27
PLIST="$APP/Contents/Info.plist"
read_plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$PLIST"; }
[[ "$(read_plist CFBundleIdentifier)" == com.szu.reservation-assistant ]]
[[ "$(read_plist SUFeedURL)" == "https://github.com/$OWNER_REPO/releases/latest/download/appcast.xml" ]]
[[ "$(read_plist SURequireSignedFeed)" == true && "$(read_plist SUVerifyUpdateBeforeExtraction)" == true ]]
VERSION="$(read_plist CFBundleShortVersionString)"
BUILD="$(read_plist CFBundleVersion)"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$BUILD" =~ ^[0-9]+$ ]]
TAG="v$VERSION"; NAME="SZUAssistant-$VERSION-macOS-arm64"
OUT="${SZU_UPDATE_OUT:-$ROOT/build/releases/$TAG}"
mkdir -p "$TOOLS_BASE" "$OUT"
[[ ! -e "$OUT/appcast.xml" ]] || { echo "输出目录已包含签名发布，请保留原件并指定新的 SZU_UPDATE_OUT。" >&2; exit 1; }
codesign --verify --deep --strict "$APP"
[[ "$(lipo -archs "$APP/Contents/MacOS/SZUReservationAssistant")" == arm64 ]]
[[ "$(lipo -archs "$APP/Contents/Resources/Helpers/AutoSZUWeb.bin")" == arm64 ]]
TARBALL="${SZU_SPARKLE_ARCHIVE:-$TOOLS_BASE/Sparkle-$SDK.tar.xz}"
if [[ ! -f "$TARBALL" ]]; then
  curl --fail --location --proto '=https' --retry 3 -o "$TARBALL.part" "https://github.com/sparkle-project/Sparkle/releases/download/$SDK/Sparkle-$SDK.tar.xz"
  mv "$TARBALL.part" "$TARBALL"
fi
printf '%s  %s\n' "$SDK_SHA" "$TARBALL" | shasum -a 256 -c -
TMP="$(mktemp -d "${TMPDIR:-/tmp}/szu-distribution.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/tools" "$TMP/feed" "$TMP/image" "$TMP/check"
tar -xJf "$TARBALL" -C "$TMP/tools"
BIN="$TMP/tools/bin"
[[ "$("$BIN/generate_keys" --account "$ACCOUNT" -p)" == "$(read_plist SUPublicEDKey)" ]] || {
  echo "本机钥匙串没有与客户端公钥对应的维护者签名密钥。" >&2; exit 1;
}
ditto --norsrc --noextattr -c -k --keepParent "$APP" "$TMP/feed/$NAME.zip"
ditto -x -k "$TMP/feed/$NAME.zip" "$TMP/check"
codesign --verify --deep --strict "$TMP/check/SZUReservationAssistant.app"
if [[ -n "${SZU_RELEASE_NOTES:-}" ]]; then
  cp "$SZU_RELEASE_NOTES" "$TMP/feed/$NAME.md"
fi
"$BIN/generate_appcast" --account "$ACCOUNT" --maximum-deltas 0 --embed-release-notes \
  --download-url-prefix "https://github.com/$OWNER_REPO/releases/download/$TAG/" \
  --link "https://github.com/$OWNER_REPO" "$TMP/feed"
FEED="$TMP/feed/appcast.xml"
sig="$(python3 - "$FEED" "$BUILD" "$VERSION" "$NAME" "$OWNER_REPO" <<'PY'
import os,sys,xml.etree.ElementTree as ET
feed,build,version,name,repo=sys.argv[1:]
ns='{http://www.andymatuschak.org/xml-namespaces/sparkle}'
items=ET.parse(feed).findall('./channel/item')
assert len(items)==1
item=items[0]; enc=item.find('enclosure').attrib
assert item.findtext(ns+'version')==build and item.findtext(ns+'shortVersionString')==version
assert item.findtext(ns+'minimumSystemVersion')=='14.0'
assert enc['url']==f'https://github.com/{repo}/releases/download/v{version}/{name}.zip'
assert int(enc['length'])==os.path.getsize(os.path.join(os.path.dirname(feed),name+'.zip'))
print(enc[ns+'edSignature'])
PY
)"
"$BIN/sign_update" --account "$ACCOUNT" --verify "$FEED"
"$BIN/sign_update" --account "$ACCOUNT" --verify "$TMP/feed/$NAME.zip" "$sig"
# Regression: the official verifier must also reject an altered feed and modified archive.
sed 's|<sparkle:shortVersionString>|<sparkle:shortVersionString>999.|' "$FEED" > "$TMP/changed.xml"
if cmp -s "$FEED" "$TMP/changed.xml"; then echo 'Feed regression fixture unchanged' >&2; exit 1; fi
if "$BIN/sign_update" --account "$ACCOUNT" --verify "$TMP/changed.xml" >/dev/null 2>&1; then echo 'Invalid feed accepted' >&2; exit 1; fi
cp "$TMP/feed/$NAME.zip" "$TMP/changed.zip"; printf x >> "$TMP/changed.zip"
if "$BIN/sign_update" --account "$ACCOUNT" --verify "$TMP/changed.zip" "$sig" >/dev/null 2>&1; then echo 'Invalid archive accepted' >&2; exit 1; fi
ditto --norsrc --noextattr "$APP" "$TMP/image/SZUReservationAssistant.app"
ln -s /Applications "$TMP/image/Applications"
hdiutil create -quiet -format UDZO -fs HFS+ -volname '深大助手' -srcfolder "$TMP/image" "$TMP/$NAME.dmg"
hdiutil verify -quiet "$TMP/$NAME.dmg"
cp "$FEED" "$TMP/feed/$NAME.zip" "$TMP/$NAME.dmg" "$OUT/"
(cd "$OUT" && shasum -a 256 appcast.xml "$NAME.zip" "$NAME.dmg" > SHA256SUMS)
printf '已生成并验证 %s（build %s）：%s\n' "$TAG" "$BUILD" "$OUT"
