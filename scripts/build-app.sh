#!/bin/sh
# Package a Finder app. Installable builds keep the same signing identity across updates.
set -eu
cd "$(dirname "$0")/.."
case "${1:-}" in
    '') mode=install ;;
    --test-build) mode=test ;;
    *) echo "Usage: scripts/build-app.sh [--test-build]" >&2; exit 2 ;;
esac
[ "$#" -le 1 ] || exit 2

if [ "$mode" = test ]; then
    identity=-
    name='Office Resume Test'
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
swift build --scratch-path "$scratch" -c release --product office-resume
products=$(swift build --scratch-path "$scratch" -c release --show-bin-path)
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
cp "$products/office-resume" "$bundle/Contents/MacOS/OfficeResume"
ditto "$products/OfficeResume_OfficeResume.bundle" "$bundle/Contents/Resources/OfficeResume_OfficeResume.bundle"
if [ -n "${keychain:-}" ]; then
    codesign --force --keychain "$keychain" --sign "$identity" "$bundle"
else
    codesign --force --sign "$identity" "$bundle"
fi
codesign --verify --strict "$bundle"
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
if [ -e "$destination" ]; then mv "$destination" "$stage/previous.app"; fi
if ! mv "$bundle" "$destination"; then
    if [ -e "$stage/previous.app" ]; then mv "$stage/previous.app" "$destination"; fi
    exit 1
fi
