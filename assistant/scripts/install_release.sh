#!/usr/bin/env bash
# Install a verified local release, retaining the previous application for rollback.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SOURCE="${1:-$ROOT_DIR/dist/SZUReservationAssistant.app}"
DEST="/Applications/SZUReservationAssistant.app"
BUNDLE_ID="com.szu.reservation-assistant"
read_info() { /usr/libexec/PlistBuddy -c "Print :$2" "$1/Contents/Info.plist"; }
test "$(read_info "$SOURCE" CFBundleIdentifier)" = "$BUNDLE_ID"
codesign --verify --deep --strict "$SOURCE"
if [[ -e "$DEST" && "$(read_info "$DEST" CFBundleIdentifier)" != "$BUNDLE_ID" ]]; then
    echo "安装目录包含不同的应用，保留原样。" >&2
    exit 1
fi
verify_running() {
  swift - "$BUNDLE_ID" "$DEST" <<'SWIFT'
import AppKit
import Darwin
let id = CommandLine.arguments[1]
let path = URL(fileURLWithPath: CommandLine.arguments[2]).standardizedFileURL.path
let timeout = Date().addingTimeInterval(15)
while Date() < timeout {
    let ready = NSRunningApplication.runningApplications(withBundleIdentifier: id).filter {
        $0.bundleURL?.standardizedFileURL.path == path && !$0.isTerminated && $0.isFinishedLaunching
    }
    if ready.count == 1 { print("应用已就绪（PID \(ready[0].processIdentifier)）"); exit(0) }
    RunLoop.current.run(until: Date().addingTimeInterval(0.2))
}
exit(1)
SWIFT
}
# Compare framework symlinks as links. macOS diff -r follows Sparkle's version aliases.
if [[ -d "$DEST" ]] && changes="$(/usr/bin/rsync -rlcpni --delete "$SOURCE/" "$DEST/")" && [[ -z "$changes" ]]; then
    codesign --verify --deep --strict "$DEST"
    open -g "$DEST"
    verify_running
    printf '已安装同一发布包，版本 %s。\n' "$(read_info "$DEST" CFBundleShortVersionString)"
    exit 0
fi
STAGE="$(mktemp -d '/Applications/.szu-assistant-update.XXXXXX')"
trap 'rmdir "$STAGE" 2>/dev/null || true' EXIT
ditto "$SOURCE" "$STAGE/SZUReservationAssistant.app"
codesign --verify --deep --strict "$STAGE/SZUReservationAssistant.app"
# Ask just the installed GUI app to quit via AppKit, allowing its owned helper to shut down.
# No Apple Events, shared process-name matching or termination of other utilities.
swift - "$BUNDLE_ID" "$DEST" <<'SWIFT'
import AppKit
import Darwin
let destination = URL(fileURLWithPath: CommandLine.arguments[2]).standardizedFileURL.path
func installedInstances() -> [NSRunningApplication] {
    NSRunningApplication.runningApplications(withBundleIdentifier: CommandLine.arguments[1]).filter {
        $0.bundleURL?.standardizedFileURL.path == destination && !$0.isTerminated
    }
}
for instance in installedInstances() {
    if !instance.terminate() {
        fputs("无法正常退出已安装的助手，保留当前版本。\n", stderr)
        exit(1)
    }
}
let timeout = Date().addingTimeInterval(15)
while !installedInstances().isEmpty && Date() < timeout { RunLoop.current.run(until: Date().addingTimeInterval(0.15)) }
if !installedInstances().isEmpty {
    fputs("助手仍在运行。没有替换正在使用的版本。\n", stderr)
    exit(1)
}
SWIFT
PREVIOUS=""
if [[ -e "$DEST" ]]; then
    BACKUPS="$ROOT_DIR/build/previous-installations"
    mkdir -p "$BACKUPS"
    BACKUP_DIR="$(mktemp -d "$BACKUPS/$(date +%Y%m%d-%H%M%S)-$(read_info "$DEST" CFBundleShortVersionString).XXXXXX")"
    PREVIOUS="$BACKUP_DIR/SZUReservationAssistant.app"
    mv "$DEST" "$PREVIOUS"
fi
restore_previous() {
    if [[ -e "$DEST" ]]; then mv "$DEST" "$STAGE/unverified.app"; fi
    if [[ -n "$PREVIOUS" && -e "$PREVIOUS" ]]; then mv "$PREVIOUS" "$DEST"; open -g "$DEST"; fi
}
if ! mv "$STAGE/SZUReservationAssistant.app" "$DEST" || ! codesign --verify --deep --strict "$DEST" || ! open -g "$DEST" || ! verify_running; then
    restore_previous
    exit 1
fi
printf '已打开 %s，版本 %s。\n' "$DEST" "$(read_info "$DEST" CFBundleShortVersionString)"
if [[ -n "$PREVIOUS" ]]; then echo "旧版保存在 $PREVIOUS"; fi
