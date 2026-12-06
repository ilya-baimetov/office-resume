#!/bin/sh
# Build a private, per-user Finder installer. Sign both bundles with the same key.
set -eu
cd "$(dirname "$0")/.."
scripts/build-app.sh
mkdir -p .build/distribution
stage=$(mktemp -d .build/setup.XXXXXX)
trap 'rm -rf "$stage"' EXIT
volume="$stage/volume"
setup="$volume/Office Resume Setup.app"
mkdir -p "$setup/Contents/MacOS" "$setup/Contents/Helpers" "$setup/Contents/Resources"
ditto ".build/Office Resume.app" "$setup/Contents/Helpers/Office Resume.app"
cp App/OfficeResume.icns "$setup/Contents/Resources/"
cp App/Info.plist "$setup/Contents/Info.plist"
plist=/usr/libexec/PlistBuddy
"$plist" -c 'Set :CFBundleIdentifier local.office-resume.setup' "$setup/Contents/Info.plist"
"$plist" -c 'Set :CFBundleName Office Resume Setup' "$setup/Contents/Info.plist"
"$plist" -c 'Set :CFBundleDisplayName Office Resume Setup' "$setup/Contents/Info.plist"
"$plist" -c 'Set :CFBundleExecutable OfficeResumeSetup' "$setup/Contents/Info.plist"
"$plist" -c 'Delete :LSUIElement' "$setup/Contents/Info.plist"
"$plist" -c 'Delete :NSAppleEventsUsageDescription' "$setup/Contents/Info.plist"
MACOSX_DEPLOYMENT_TARGET=13.0 swiftc -O Setup/Lifecycle.swift Setup/main.swift -o "$setup/Contents/MacOS/OfficeResumeSetup"
codesign -d --extract-certificates="$stage/signer" ".build/Office Resume.app"
identity=$(shasum -a 1 "$stage/signer0" | cut -d' ' -f1)
keychain=${OFFICE_RESUME_SIGNING_KEYCHAIN:-}
if [ -z "$keychain" ] && [ -f "$HOME/.OfficeResume/Signing/OfficeResume.keychain-db" ]; then
    keychain="$HOME/.OfficeResume/Signing/OfficeResume.keychain-db"
fi
if [ -n "$keychain" ]; then
    codesign --force --sign "$identity" --keychain "$keychain" "$setup"
else
    codesign --force --sign "$identity" "$setup"
fi
codesign --verify --deep --strict "$setup"
hdiutil create -fs HFS+ -volname 'Office Resume' -srcfolder "$volume" -format UDZO "$stage/Office Resume.dmg" >/dev/null
hdiutil verify "$stage/Office Resume.dmg" >/dev/null
mv -f "$stage/Office Resume.dmg" ".build/distribution/Office Resume.dmg"
