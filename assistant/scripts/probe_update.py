#!/usr/bin/env python3
"""Run Sparkle's signed appcast check in an independent, temporary probe app."""
import argparse
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
from urllib.parse import urlsplit
import uuid

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("app", type=Path, help="Built .app containing the release's Info.plist and Sparkle.framework")
parser.add_argument("--sdk-framework", type=Path,
                    help="Sparkle.framework with SDK headers (release .app files normally strip headers)")
parser.add_argument("--as-build", type=int, help="Simulate this CFBundleVersion in the temporary probe")
parser.add_argument("--local-feed", help="For fixtures only: HTTP feed on 127.0.0.1")
parser.add_argument("--fixture-public-key", help="Use a disposable test public key with --local-feed")
args = parser.parse_args()
contents = args.app.resolve() / "Contents"
with (contents / "Info.plist").open("rb") as source:
    info = plistlib.load(source)
if info.get("SURequireSignedFeed") is not True or info.get("SUVerifyUpdateBeforeExtraction") is not True or not info.get("SUPublicEDKey"):
    parser.error("The app must require signed appcasts and signed archives")
if args.local_feed:
    local = urlsplit(args.local_feed)
    if local.scheme != "http" or local.hostname != "127.0.0.1" or local.username or local.password:
        parser.error("Fixture feed must be on http://127.0.0.1")
    info["SUFeedURL"] = args.local_feed
elif args.fixture_public_key:
    parser.error("--fixture-public-key requires --local-feed")
if args.fixture_public_key:
    info["SUPublicEDKey"] = args.fixture_public_key
if args.as_build is not None:
    if args.as_build <= 0:
        parser.error("--as-build must be positive")
    info["CFBundleVersion"] = str(args.as_build)

framework = contents / "Frameworks" / "Sparkle.framework"
candidates = [args.sdk_framework] if args.sdk_framework else [framework]
if not args.sdk_framework:
    candidates.append(Path(__file__).resolve().parents[1] / "build/github-release/tools/Sparkle.framework")
    for parent in contents.parents:
        xcframework = parent / "SourcePackages/artifacts/sparkle/Sparkle/Sparkle.xcframework"
        candidates.extend(xcframework.glob("macos-*/Sparkle.framework"))
sdk = next((path.resolve() for path in candidates if (path / "Headers/Sparkle.h").is_file()), None)
if not sdk:
    parser.error("Pass the 2.10.1 SDK's Sparkle.framework to --sdk-framework")
with (sdk / "Resources/Info.plist").open("rb") as f:
    sdk_version = plistlib.load(f)["CFBundleVersion"]
with (framework / "Resources/Info.plist").open("rb") as f:
    if plistlib.load(f)["CFBundleVersion"] != sdk_version:
        parser.error("SDK headers and embedded Sparkle.framework versions do not match")

with tempfile.TemporaryDirectory(prefix="szu-sparkle-probe-") as directory:
    root = Path(directory)
    probe = root / "FeedProbe.app" / "Contents"
    executable = probe / "MacOS" / "FeedProbe"
    frameworks = probe / "Frameworks"
    executable.parent.mkdir(parents=True)
    frameworks.mkdir()
    # The probe shares no identity, defaults, cookies, application data or executable
    # with the user app. Only its public signing policy and official SDK are copied.
    identifier = "local.szu.feedprobe." + uuid.uuid4().hex
    info.update(CFBundleIdentifier=identifier, CFBundleExecutable=executable.name,
                CFBundleName="FeedProbe", CFBundleDisplayName="FeedProbe", SUDefaultsDomain=identifier + ".settings",
                SUEnableAutomaticChecks=False, SUAutomaticallyUpdate=False, SUSendProfileInfo=False)
    with (probe / "Info.plist").open("wb") as target:
        plistlib.dump(info, target)
    subprocess.run(["ditto", str(framework),
                    str(frameworks / "Sparkle.framework")], check=True)
    subprocess.run(["xcrun", "clang", "-fobjc-arc", "-mmacosx-version-min=14.0", "-F", str(sdk.parent),
                    "-framework", "AppKit", "-framework", "Sparkle", "-Wl,-rpath,@executable_path/../Frameworks",
                    str(Path(__file__).with_suffix(".m")), "-o", str(executable)], check=True)
    subprocess.run(["codesign", "--sign", "-", "--force", "--timestamp=none", str(probe.parent)], check=True,
                   stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    home, temp = root / "home", root / "tmp"
    home.mkdir()
    temp.mkdir()
    env = dict(os.environ, HOME=str(home), CFFIXED_USER_HOME=str(home), TMPDIR=str(temp))
    result = subprocess.run([str(executable)], env=env, timeout=70)
    raise SystemExit(result.returncode)
