#!/bin/sh
# Build the distribution DMG, with an explicit local development mode.
set -eu
cd "$(dirname "$0")/.."
case "${1:-}" in
    '') mode=release ;;
    --local) mode=local ;;
    *) echo 'Usage: scripts/build-package.sh [--local]' >&2; exit 2 ;;
esac
[ "$#" -le 1 ] || exit 2
keychain=${OFFICE_RESUME_SIGNING_KEYCHAIN:-}
if [ "$mode" = release ]; then
    python3 scripts/publish-release.py --check-tests
    : "${OFFICE_RESUME_NOTARY_PROFILE:?Set OFFICE_RESUME_NOTARY_PROFILE to a notarytool Keychain profile.}"
    : "${OFFICE_RESUME_UPDATE_KEY_FILE:?Set OFFICE_RESUME_UPDATE_KEY_FILE to the private Sparkle signing key file.}"
    [ -r "$OFFICE_RESUME_UPDATE_KEY_FILE" ]
    xcrun notarytool history --keychain-profile "$OFFICE_RESUME_NOTARY_PROFILE" >/dev/null
    scripts/build-app.sh --release
    app=".build/release-bundle/Office Resume.app"
    destination=".build/distribution/release/Office Resume.dmg"
else
    scripts/build-app.sh
    app=".build/Office Resume.app"
    destination=".build/distribution/Office Resume Local.dmg"
    if [ -z "$keychain" ] && [ -f "$HOME/.OfficeResume/Signing/OfficeResume.keychain-db" ]; then
        keychain="$HOME/.OfficeResume/Signing/OfficeResume.keychain-db"
    fi
fi
mkdir -p "$(dirname "$destination")"
stage=$(mktemp -d .build/setup.XXXXXX)
trap 'rm -rf "$stage"' EXIT
volume="$stage/volume"
setup="$volume/Office Resume Setup.app"
mkdir -p "$setup/Contents/MacOS" "$setup/Contents/Helpers" "$setup/Contents/Resources"
payload="$setup/Contents/Helpers/Office Resume.app"
ditto "$app" "$payload"
if [ "$mode" = release ]; then
    ditto -c -k --keepParent "$payload" "$stage/app.zip"
    xcrun notarytool submit "$stage/app.zip" --keychain-profile "$OFFICE_RESUME_NOTARY_PROFILE" --wait
    xcrun stapler staple "$payload"
    xcrun stapler validate "$payload"
    sparkle="${OFFICE_RESUME_BUILD_DIR:-.build}/release-arm64/artifacts/sparkle/Sparkle/bin"
    version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$payload/Contents/Info.plist")
    build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$payload/Contents/Info.plist")
    update="OfficeResume-$version-$build.zip"
    mkdir "$stage/updates"
    ditto -c -k --sequesterRsrc --keepParent "$payload" "$stage/updates/$update"
    "$sparkle/generate_appcast" --ed-key-file "$OFFICE_RESUME_UPDATE_KEY_FILE" \
        --download-url-prefix 'https://officeresume.com/updates/' --link 'https://officeresume.com/' \
        --maximum-deltas 0 "$stage/updates"
    curl --fail --silent --show-error --location --retry 2 https://officeresume.com/updates/appcast.xml -o "$stage/published.xml"
    "$sparkle/sign_update" --ed-key-file "$OFFICE_RESUME_UPDATE_KEY_FILE" --verify "$stage/published.xml"
    python3 scripts/prepare-appcast.py "$stage/updates/appcast.xml" "$payload/Contents/Info.plist" "$stage/published.xml"
    "$sparkle/sign_update" --ed-key-file "$OFFICE_RESUME_UPDATE_KEY_FILE" "$stage/updates/appcast.xml"
    "$sparkle/sign_update" --ed-key-file "$OFFICE_RESUME_UPDATE_KEY_FILE" --verify "$stage/updates/appcast.xml"
fi
cp App/OfficeResume.icns "$setup/Contents/Resources/"
cp App/Info.plist "$setup/Contents/Info.plist"
plist=/usr/libexec/PlistBuddy
"$plist" -c 'Set :CFBundleIdentifier local.office-resume.setup' "$setup/Contents/Info.plist"
"$plist" -c 'Set :CFBundleName Office Resume Setup' "$setup/Contents/Info.plist"
"$plist" -c 'Set :CFBundleDisplayName Office Resume Setup' "$setup/Contents/Info.plist"
"$plist" -c 'Set :CFBundleExecutable OfficeResumeSetup' "$setup/Contents/Info.plist"
# Launch Setup as an agent so macOS never gives its dialogs a Dock tile.
"$plist" -c 'Set :LSUIElement true' "$setup/Contents/Info.plist"
"$plist" -c 'Delete :CFBundleURLTypes' "$setup/Contents/Info.plist"
"$plist" -c 'Delete :NSAppleEventsUsageDescription' "$setup/Contents/Info.plist"
if [ "$mode" = release ]; then
    for arch in arm64 x86_64; do
        swiftc -O -target "$arch-apple-macosx13.0" Sources/OfficeResume/DownloadAttribution.swift Setup/Lifecycle.swift Setup/main.swift -o "$stage/setup-$arch"
    done
    lipo -create "$stage/setup-arm64" "$stage/setup-x86_64" -output "$setup/Contents/MacOS/OfficeResumeSetup"
    for arch in arm64 x86_64; do
        lipo -verify_arch "$arch" "$setup/Contents/MacOS/OfficeResumeSetup"
    done
else
    MACOSX_DEPLOYMENT_TARGET=13.0 swiftc -O Sources/OfficeResume/DownloadAttribution.swift Setup/Lifecycle.swift Setup/main.swift -o "$setup/Contents/MacOS/OfficeResumeSetup"
fi
codesign -d --extract-certificates="$stage/signer" "$app"
identity=$(shasum -a 1 "$stage/signer0" | cut -d' ' -f1)
set -- --force --sign "$identity"
if [ -n "$keychain" ]; then
    set -- "$@" --keychain "$keychain"
fi
if [ "$mode" = release ]; then
    set -- "$@" --options runtime --timestamp
fi
codesign "$@" "$setup"
codesign --verify --deep --strict "$setup"
image="$stage/Office Resume.dmg"
hdiutil create -fs HFS+ -volname 'Office Resume' -srcfolder "$volume" -format UDZO "$image" >/dev/null
if [ "$mode" = release ]; then
    set -- --force --sign "$identity" --timestamp --identifier local.office-resume.dmg
    if [ -n "$keychain" ]; then
        set -- "$@" --keychain "$keychain"
    fi
    codesign "$@" "$image"
    xcrun notarytool submit "$image" --keychain-profile "$OFFICE_RESUME_NOTARY_PROFILE" --wait
    xcrun stapler staple "$image"
    xcrun stapler validate "$image"
    codesign --verify --strict "$image"
    spctl --assess --type open --context context:primary-signature "$image"
fi
hdiutil verify "$image" >/dev/null
if [ "$mode" = release ]; then
    update_destination="$(dirname "$destination")/updates"
    mkdir -p "$update_destination"
    mv -f "$stage/updates/$update" "$update_destination/$update"
    mv -f "$stage/updates/appcast.xml" "$update_destination/appcast.xml"
fi
mv -f "$image" "$destination"
printf '%s\n' "$destination"
