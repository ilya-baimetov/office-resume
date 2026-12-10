#!/bin/sh
# Package a Finder app. Installable builds keep the same signing identity across updates.
set -eu
cd "$(dirname "$0")/.."
case "${1:-}" in
    '') mode=install ;;
    --test-build) mode=test ;;
    --release) mode=release ;;
    *) echo "Usage: scripts/build-app.sh [--test-build | --release]" >&2; exit 2 ;;
esac
[ "$#" -le 1 ] || exit 2

if [ "$mode" = test ]; then
    identity=-
    name='Office Resume Test'
elif [ "$mode" = release ]; then
    build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' App/Info.plist)
    if [ "$build" -le 65 ]; then
        echo 'Build 65 is the final universal release. Increase CFBundleVersion to build a new Apple silicon release.' >&2
        exit 1
    fi
    name='Office Resume'
    keychain=${OFFICE_RESUME_SIGNING_KEYCHAIN:-}
    identity=${OFFICE_RESUME_SIGNING_IDENTITY:-}
    if [ -z "$identity" ]; then
        if [ -n "$keychain" ]; then
            candidates=$(security find-identity -v -p codesigning "$keychain")
        else
            candidates=$(security find-identity -v -p codesigning)
        fi
        identity=$(printf '%s\n' "$candidates" | awk '/"Developer ID Application:/ {print $2}')
        if [ "$(printf '%s\n' "$identity" | grep -c '^[[:xdigit:]]\{40\}$')" -ne 1 ]; then
            echo 'A release requires one Developer ID Application signing identity. Set OFFICE_RESUME_SIGNING_IDENTITY if there are multiple.' >&2
            exit 1
        fi
    fi
else
    name='Office Resume'
    signing_dir="$HOME/.OfficeResume/Signing"
    identity=${OFFICE_RESUME_SIGNING_IDENTITY:-}
    keychain=${OFFICE_RESUME_SIGNING_KEYCHAIN:-}
    if [ -z "$identity" ] && [ -e "$signing_dir/identity.sha1" ]; then
        identity=$(cat "$signing_dir/identity.sha1")
        if ! printf '%s\n' "$identity" | grep -Eq '^[[:xdigit:]]{40}$'; then
            echo 'Invalid Office Resume signing certificate fingerprint.' >&2
            exit 1
        fi
        if [ -z "$keychain" ] && [ -f "$signing_dir/OfficeResume.keychain-db" ]; then
            keychain="$signing_dir/OfficeResume.keychain-db"
        fi
    fi
    if [ -z "$identity" ]; then
        candidates=$(security find-identity -v -p codesigning |
            awk '/"(Apple Development|Developer ID Application):/ {print $2}')
        if [ -n "$candidates" ] && [ "$(printf '%s\n' "$candidates" | wc -l)" -eq 1 ]; then
            identity=$candidates
        fi
    fi
    if [ -z "$identity" ] || [ "$identity" = - ]; then
        echo 'Set OFFICE_RESUME_SIGNING_IDENTITY to a persistent code-signing identity, or use --test-build for an ad-hoc test app.' >&2
        exit 1
    fi
fi

scratch=${OFFICE_RESUME_BUILD_DIR:-.build}
mkdir -p .build
stage=$(mktemp -d .build/package.XXXXXX)
trap 'rm -rf "$stage"' EXIT
bundle="$stage/$name.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
cp App/OfficeResume.icns "$bundle/Contents/Resources/"
cp App/Info.plist "$bundle/Contents/Info.plist"
if [ "$mode" = test ]; then
    /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier local.office-resume.app.test' "$bundle/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleName $name" "$bundle/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName $name" "$bundle/Contents/Info.plist"
fi
if [ "$mode" != release ]; then
    /usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' "$bundle/Contents/Info.plist"
fi
if [ "$mode" = release ]; then
    /usr/libexec/PlistBuddy -c 'Add :OfficeResumeRequiresSubscription bool true' "$bundle/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Merge App/Updates.plist' "$bundle/Contents/Info.plist"
    triple=arm64-apple-macosx13.0
    arch_scratch="$scratch/release-arm64"
    swift build --disable-keychain --disable-netrc --scratch-path "$arch_scratch" -c release --triple "$triple" --product office-resume
    products=$(swift build --disable-keychain --disable-netrc --scratch-path "$arch_scratch" -c release --triple "$triple" --show-bin-path)
    cp "$products/office-resume" "$bundle/Contents/MacOS/OfficeResume"
else
    arch_scratch="$scratch"
    swift build --disable-keychain --disable-netrc --scratch-path "$scratch" -c release --product office-resume
    products=$(swift build --disable-keychain --disable-netrc --scratch-path "$scratch" -c release --show-bin-path)
    cp "$products/office-resume" "$bundle/Contents/MacOS/OfficeResume"
fi
ditto "$products/OfficeResume_OfficeResume.bundle" "$bundle/Contents/Resources/OfficeResume_OfficeResume.bundle"
framework="$bundle/Contents/Frameworks/Sparkle.framework"
sparkle_artifact="$arch_scratch/artifacts/sparkle/Sparkle"
mkdir -p "$bundle/Contents/Frameworks"
ditto "$sparkle_artifact/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework" "$framework"
cp "$sparkle_artifact/LICENSE" "$bundle/Contents/Resources/Sparkle-LICENSE.txt"
# The app runs unsandboxed and only needs Sparkle's transient installer and updater.
rm -rf "$framework/XPCServices" "$framework/Versions/B/XPCServices"
if [ "$mode" = release ]; then
    # Thin the bundled Sparkle binaries before signing the nested bundles.
    for executable in "$framework/Versions/B/Sparkle" "$framework/Versions/B/Autoupdate" \
        "$framework/Versions/B/Updater.app/Contents/MacOS/Updater"; do
        lipo -thin arm64 "$executable" -output "$stage/sparkle-arm64"
        chmod 755 "$stage/sparkle-arm64"
        mv "$stage/sparkle-arm64" "$executable"
    done
fi
set -- --force --sign "$identity"
if [ -n "${keychain:-}" ]; then
    set -- "$@" --keychain "$keychain"
fi
if [ "$mode" = release ]; then
    set -- "$@" --options runtime --timestamp
fi
for component in "$framework/Versions/B/Autoupdate" "$framework/Versions/B/Updater.app" "$framework"; do
    codesign "$@" "$component"
done
if [ "$mode" = release ]; then
    codesign "$@" --entitlements App/Release.entitlements "$bundle"
    codesign --verify --strict --test-requirement '=anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists' "$bundle"
else
    codesign "$@" "$bundle"
fi
codesign --verify --deep --strict "$bundle"
for installed in "$HOME/Applications/Office Resume.app" "$HOME/.OfficeResume/Office Resume.app"; do
    [ "$mode" = install ] && [ -d "$installed" ] || continue
    # A signed-to-signed upgrade must retain the identity approved in System Settings.
    # The original ad-hoc alpha needs a one-time fresh approval when migrating.
    previous=$(codesign -d -r- "$installed" 2>&1)
    requirement=$(printf '%s\n' "$previous" | sed -n 's/^\(# \)\{0,1\}designated => //p')
    case "$requirement" in
        'cdhash '*) ;;
        '') echo 'Cannot identify the installed app’s signing requirement.' >&2; exit 1 ;;
        *) codesign --verify --strict --test-requirement "=$requirement" "$bundle" ;;
    esac
done
destination=".build/$name.app"
if [ "$mode" = release ]; then
    mkdir -p ".build/release-bundle"
    destination=".build/release-bundle/$name.app"
fi
if [ -e "$destination" ]; then mv "$destination" "$stage/previous.app"; fi
if ! mv "$bundle" "$destination"; then
    if [ -e "$stage/previous.app" ]; then mv "$stage/previous.app" "$destination"; fi
    exit 1
fi
