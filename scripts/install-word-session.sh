#!/bin/sh
set -eu
umask 077
repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
scripts="$HOME/Library/Application Scripts/com.microsoft.Word"
startup="$HOME/Library/Group Containers/UBF8T346G9.Office/User Content.localized/Startup.localized/Word"
case "${1:-}" in
    --bridge-only|'') ;;
    *) echo "Usage: $0 [--bridge-only]" >&2; exit 1 ;;
esac
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
/usr/bin/osacompile -o "$stage/OfficeResumeWord.scpt" "$repo/AddIn/OfficeResumeWord.applescript"
mkdir -p "$scripts/OfficeResume"
for name in word_store.py word_body.py; do
    install -m 600 "$repo/Sources/OfficeResume/Resources/$name" "$scripts/OfficeResume/$name.new"
    mv -f "$scripts/OfficeResume/$name.new" "$scripts/OfficeResume/$name"
done
install -m 600 "$stage/OfficeResumeWord.scpt" "$scripts/OfficeResumeWord.scpt.new"
mv -f "$scripts/OfficeResumeWord.scpt.new" "$scripts/OfficeResumeWord.scpt"
if [ "${1:-}" = --bridge-only ]; then
    echo "Bridge installed. Load AddIn/OfficeResumeWord.dotm in Word’s Tools > Templates and Add-ins."
    exit 0
fi
if ! mkdir -p "$startup" || ! install -m 600 "$repo/AddIn/OfficeResumeWord.dotm" "$startup/OfficeResumeWord.dotm.new"; then
    echo "Bridge installed. Copy AddIn/OfficeResumeWord.dotm into Word’s configured Startup folder using Finder." >&2
    exit 1
fi
mv -f "$startup/OfficeResumeWord.dotm.new" "$startup/OfficeResumeWord.dotm"
echo "Installed Word template and bridge. Load the template at the next normal Word launch."
