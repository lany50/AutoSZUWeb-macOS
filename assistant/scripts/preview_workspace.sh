#!/usr/bin/env bash
# Render the fixture screens without accessing the signed-in account, network or payment gateway.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DERIVED="${SZU_DERIVED_DATA:-$ROOT_DIR/build/WorkspaceValidation}"
OUTPUT="${1:-$ROOT_DIR/build/workspace-previews}"
mkdir -p "$OUTPUT"
OUTPUT="$(cd "$OUTPUT" && pwd)"
xcodebuild -quiet -project "$ROOT_DIR/SZUReservationAssistant.xcodeproj" -scheme SZUReservationAssistant \
  -configuration Debug -destination "platform=macOS,arch=$(uname -m)" -derivedDataPath "$DERIVED" build
APP_BINARY="$DERIVED/Build/Products/Debug/SZUReservationAssistant.app/Contents/MacOS/SZUReservationAssistant"

capture_screen() {
  local name="$1" surface="$2" tab="$3" width="$4" appearance="$5" detail="$6"
  SZU_PANEL_PREVIEW="$surface" SZU_PANEL_PREVIEW_TAB="$tab" SZU_PANEL_PREVIEW_WIDTH="$width" \
    SZU_PANEL_PREVIEW_APPEARANCE="$appearance" SZU_PANEL_PREVIEW_DETAIL="$detail" \
    SZU_PANEL_PREVIEW_CAPTURE="$OUTPUT/$name.png" "$APP_BINARY"
  test -s "$OUTPUT/$name.png"
  echo "$OUTPUT/$name.png"
}
capture_screen shuttle 1 荔园小巴 980 light 0
capture_screen shuttle-compact 1 荔园小巴 515 dark 0
capture_screen shuttle-quick quick 荔园小巴 980 light 0
capture_screen desktop desktop 日程 980 light 0
capture_screen finder 1 找空位 1020 light 0
capture_screen finder-compact 1 找空位 515 dark 0
capture_screen agenda 1 日程 980 light 0
capture_screen agenda-compact 1 日程 515 dark 0
capture_screen quick quick 图书馆 980 light 0
capture_screen library 1 图书馆 980 light 1
capture_screen library-compact 1 图书馆 515 dark 1
capture_screen sports 1 体育场馆 980 light 1
capture_screen sports-compact 1 体育场馆 635 dark 1
capture_screen community 1 学生社区空间 980 light 1
capture_screen community-compact 1 学生社区空间 515 dark 1
capture_screen orders 1 我的预约 980 light 0
capture_screen orders-compact 1 我的预约 515 dark 0
capture_screen campus 1 校园网 980 dark 0
capture_screen campus-password 1 校园网 980 dark 1
capture_screen campus-password-compact 1 校园网 515 light 1
capture_screen settings settings 图书馆 980 light 0
