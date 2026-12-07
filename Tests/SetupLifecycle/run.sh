#!/bin/sh
set -eu
cd "$(dirname "$0")/../.."
mkdir -p "$HOME/.OfficeResume/Temp"
stage=$(mktemp -d "$HOME/.OfficeResume/Temp/setup-test.XXXXXX")
trap 'rm -rf "$stage"' EXIT
swiftc Sources/OfficeResume/OpenAtLogin.swift Tests/SetupLifecycle/Fixture.swift -o "$stage/OfficeResume"
swiftc Sources/OfficeResume/DownloadAttribution.swift Setup/Lifecycle.swift Tests/SetupLifecycle/Acceptance.swift -o "$stage/acceptance"
for version in 1 2; do
    app="$stage/$version/Office Resume.app"
    mkdir -p "$app/Contents/MacOS"
    cp "$stage/OfficeResume" "$app/Contents/MacOS"
    cp App/Info.plist "$app/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier local.office-resume.setup-fixture' "$app/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $version" "$app/Contents/Info.plist"
    codesign --force --sign - "$app"
done
"$stage/acceptance" "$stage" "$stage/1/Office Resume.app" "$stage/2/Office Resume.app" "$@"
