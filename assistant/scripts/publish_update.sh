#!/usr/bin/env bash
# Publish a prepared release of the merged repository as an atomic draft -> latest transition.
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
REPO=lany50/AutoSZUWeb-macOS
VERSION="${1:?用法：publish_update.sh 2.0.0 更新说明.md}"
NOTES="${2:?请提供更新说明文件}"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && -s "$NOTES" ]]
TAG="v$VERSION"; NAME="SZUAssistant-$VERSION-macOS-arm64"; OUT="${SZU_UPDATE_OUT:-$HERE/build/releases/$TAG}"
SOURCE="$(git -C "$HERE" rev-parse HEAD)"
[[ "$SOURCE" == "$(gh api "repos/$REPO/git/ref/heads/main" --jq '.object.sha')" ]] || {
  echo '远端 main 与构建的提交不同。请先同步并从目标提交构建。' >&2; exit 1;
}
[[ -z "$(git -C "$HERE" status --porcelain)" ]] || { echo '有未提交的源码修改。' >&2; exit 1; }
(cd "$OUT" && shasum -a 256 -c SHA256SUMS)
# Tie the signed payload, version, and appcast to the Git revision being tagged.
python3 - "$OUT" "$NAME" "$VERSION" "$SOURCE" <<'CHECK_RELEASE'
import pathlib, plistlib, sys, xml.etree.ElementTree as ET, zipfile
out, name, version, revision = sys.argv[1:]
out = pathlib.Path(out)
with zipfile.ZipFile(out / (name + '.zip')) as archive:
    info = plistlib.loads(archive.read('SZUReservationAssistant.app/Contents/Info.plist'))
if info.get('SZUSourceRevision') != revision or info['CFBundleShortVersionString'] != version:
    sys.exit('发布包与拟发布的源码提交或版本不一致。请从干净的目标提交重新构建。')
ns = '{http://www.andymatuschak.org/xml-namespaces/sparkle}'
item = ET.parse(out / 'appcast.xml').find('./channel/item')
if item is None or item.findtext(ns + 'version') != info['CFBundleVersion'] or item.findtext(ns + 'shortVersionString') != version:
    sys.exit('更新清单与安装包版本不一致。')
CHECK_RELEASE
gh release create "$TAG" --repo "$REPO" --draft --target "$SOURCE" --title "深大助手 $VERSION · macOS Apple Silicon" \
  --notes-file "$NOTES" "$OUT/appcast.xml" "$OUT/$NAME.zip" "$OUT/$NAME.dmg" "$OUT/SHA256SUMS"
gh release view "$TAG" --repo "$REPO" --json assets --jq '.assets[] | [.name,.digest]|@tsv' > "$OUT/.uploaded-digests"
python3 - "$OUT" <<'PY'
import hashlib,pathlib,sys
out=pathlib.Path(sys.argv[1]); assets=dict(line.split('\t') for line in (out/'.uploaded-digests').read_text().splitlines())
expected={p.name for p in out.iterdir() if p.suffix in ('.dmg','.zip','.xml') or p.name=='SHA256SUMS'}
assert len(expected)==4 and assets.keys()==expected
for name in expected: assert assets[name]=='sha256:'+hashlib.sha256((out/name).read_bytes()).hexdigest(),name
PY
gh release edit "$TAG" --repo "$REPO" --draft=false --latest
