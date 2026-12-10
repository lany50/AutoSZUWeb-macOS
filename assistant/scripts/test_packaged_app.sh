#!/bin/bash
# Offline macOS release regression. Pass the .app actually extracted from the release ZIP.
# The optional second app is the previous signed assistant. Without one, use a separate
# copy of the candidate as the baseline and distinguish both executables by inode.
set -euo pipefail
[[ $# -ge 1 && $# -le 2 && -d "$1/Contents" ]] || {
    printf 'Usage: %s /path/from-release-zip/SZUReservationAssistant.app [previous-signed.app]\n' "$0" >&2
    exit 2
}
CANDIDATE="$(cd "$1" && pwd -P)"
BASELINE="$(cd "${2:-$1}" && pwd -P)"
EXPECTED_ID="com.szu.reservation-assistant"
for app in "$CANDIDATE" "$BASELINE"; do
    case "$app" in /Applications|/Applications/*) echo "Pass a privately extracted archive, not an installed app." >&2; exit 2;; esac
    /usr/bin/codesign --verify --deep --strict "$app"
    [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist")" == "$EXPECTED_ID" ]]
    [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$app/Contents/Info.plist")" == "SZUReservationAssistant" ]]
    [[ -x "$app/Contents/MacOS/SZUReservationAssistant" ]]
done

# Ignore the caller's TMPDIR. Both swaps and the executable under test stay on one temporary volume.
WORK="$(/usr/bin/mktemp -d /private/tmp/szu-packaged-test.XXXXXX)"
CHILD=""
cleanup_packaged_test() {
    if [[ -n "$CHILD" ]]; then
        kill -KILL "$CHILD" 2>/dev/null || true
        wait "$CHILD" 2>/dev/null || true
    fi
    /bin/rm -rf "$WORK"
}
trap cleanup_packaged_test EXIT
trap 'exit 130' INT TERM HUP
/bin/mkdir -p "$WORK/installed" "$WORK/stage" "$WORK/backup" "$WORK/home" "$WORK/tmp"

# Direct execution avoids Launch Services reopening a different installed copy. Check the
# kernel-reported PID/path as well as AppKit's bundle and completed-launch flag. Graceful
# shutdown is addressed to this exact PID. No process-name lookup, Apple Events or global quit.
cat > "$WORK/probe.m" <<'OBJC'
#import <AppKit/AppKit.h>
#import <libproc.h>
#import <limits.h>
#import <unistd.h>
#import <stdlib.h>
#import <string.h>
int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc != 3) return 2;
        pid_t child = (pid_t)atoi(argv[1]);
        char expected[PATH_MAX], got[PROC_PIDPATHINFO_MAXSIZE], actual[PATH_MAX], bundle_path[PATH_MAX], expected_bundle[PATH_MAX];
        if (child <= 1 || !realpath(argv[2], expected)) return 2;
        NSString *bundle = [[[[NSString stringWithUTF8String:expected] stringByDeletingLastPathComponent]
                              stringByDeletingLastPathComponent] stringByDeletingLastPathComponent];
        if (!realpath(bundle.fileSystemRepresentation, expected_bundle)) return 2;
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:18];
        while (deadline.timeIntervalSinceNow > 0) {
            NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:child];
            if (app.finishedLaunching && !app.terminated && [app.bundleIdentifier isEqualToString:@"com.szu.reservation-assistant"]
                && app.bundleURL && realpath(app.bundleURL.fileSystemRepresentation, bundle_path) && !strcmp(bundle_path, expected_bundle)
                && proc_pidpath(child, got, sizeof(got)) > 0 && realpath(got, actual) && !strcmp(actual, expected)) {
                printf("AppKit ready, PID %d, executable %s\n", child, actual);
                return [app terminate] ? 0 : 1;
            }
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
        }
        NSRunningApplication *state = [NSRunningApplication runningApplicationWithProcessIdentifier:child];
        int pathrc = proc_pidpath(child, got, sizeof(got));
        fprintf(stderr, "Readiness failed: pid=%d finished=%d exited=%d id=%s bundle=%s proc_path=%s expected=%s\n",
                child, state.finishedLaunching, state.terminated, state.bundleIdentifier.UTF8String ?: "(unset)",
                state.bundleURL.path.UTF8String ?: "(unset)", pathrc > 0 ? got : "(gone)", expected);
        return 1;
    }
}
OBJC
/usr/bin/xcrun clang -fobjc-arc -framework AppKit "$WORK/probe.m" -o "$WORK/probe"
cat > "$WORK/offline.sb" <<'SEATBELT'
(version 1)
(allow default)
(deny network-outbound (remote ip "*:*"))
(deny network-inbound (local ip "*:*"))
(deny process-fork)
(deny file-write* (subpath "/Applications") (subpath (param "REAL_HOME")))
(deny file-read* (subpath (param "ASSISTANT_DATA")) (subpath (param "LEGACY_DATA")))
SEATBELT

INSTALLED="$WORK/installed/SZUReservationAssistant.app"
STAGED="$WORK/stage/SZUReservationAssistant.app"
BACKUP="$WORK/backup/SZUReservationAssistant.app"
BINARY="Contents/MacOS/SZUReservationAssistant"
/usr/bin/ditto "$BASELINE" "$INSTALLED"
/usr/bin/ditto "$CANDIDATE" "$STAGED"
baseline_inode="$(/usr/bin/stat -f '%d:%i' "$INSTALLED/$BINARY")"
candidate_inode="$(/usr/bin/stat -f '%d:%i' "$STAGED/$BINARY")"
[[ "$baseline_inode" != "$candidate_inode" ]]
/bin/mv "$INSTALLED" "$BACKUP"
/bin/mv "$STAGED" "$INSTALLED"
[[ "$(/usr/bin/stat -f '%d:%i' "$INSTALLED/$BINARY")" == "$candidate_inode" ]]
/usr/bin/codesign --verify --deep --strict "$INSTALLED"
/usr/bin/diff --no-dereference -qr "$CANDIDATE" "$INSTALLED" >/dev/null

REAL_HOME="$(cd ~ && pwd -P)"
/usr/bin/env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin HOME="$WORK/home" CFFIXED_USER_HOME="$WORK/home" \
    TMPDIR="$WORK/tmp" XCTestConfigurationFilePath="$WORK/mock.xctestconfiguration" \
    /usr/bin/sandbox-exec -D "REAL_HOME=$REAL_HOME" \
    -D "ASSISTANT_DATA=$REAL_HOME/Library/Application Support/SZUReservationAssistant" \
    -D "LEGACY_DATA=$REAL_HOME/Library/Application Support/AutoSZUWeb" \
    -f "$WORK/offline.sb" "$INSTALLED/$BINARY" >"$WORK/app.log" 2>&1 &
CHILD=$!
if ! "$WORK/probe" "$CHILD" "$INSTALLED/$BINARY"; then
    /usr/bin/tail -30 "$WORK/app.log" >&2
    exit 1
fi
for ((attempt=0; attempt<120; attempt++)); do
    kill -0 "$CHILD" 2>/dev/null || break
    /bin/sleep 0.1
done
if kill -0 "$CHILD" 2>/dev/null; then echo "The smoke-test process did not quit." >&2; exit 1; fi
wait "$CHILD"
CHILD=""

# Simulate a broken post-replacement verification. Corrupt only a sealed resource of the
# temporary installed copy; never re-sign it or run it. A backup merely copied from the
# bad candidate cannot pass the original inode, full-content and signature checks below.
sealed_resource="$INSTALLED/Contents/Resources/SZUEmblem.pdf"
[[ "$(cd "$INSTALLED/Contents/Resources" && pwd -P)" == "$INSTALLED/Contents/Resources" ]]
[[ -f "$sealed_resource" && ! -L "$sealed_resource" ]]
printf 'smoke-test changed resource\n' >> "$sealed_resource"
if /usr/bin/codesign --verify --deep --strict "$INSTALLED" >/dev/null 2>&1; then
    echo "Post-replacement check accepted a damaged bundle." >&2; exit 1
fi
/bin/mv "$INSTALLED" "$WORK/rejected.app"
/bin/mv "$BACKUP" "$INSTALLED"
[[ "$(/usr/bin/stat -f '%d:%i' "$INSTALLED/$BINARY")" == "$baseline_inode" ]]
/usr/bin/diff --no-dereference -qr "$BASELINE" "$INSTALLED" >/dev/null
/usr/bin/codesign --verify --deep --strict "$INSTALLED"
printf 'PASS: signed replacement launched; damaged replacement rejected; original signed backup restored.\n'
