#!/bin/sh
# Writes dist/appcast.xml, the signed file the app reads to find updates:
#   packaging/make_appcast.sh <dmg> <address of the folder the DMG is downloaded from, ending in />
# Needs the private update key in this Mac's keychain (account "rallycut").
set -e
cd "$(dirname "$0")/.."
TOOL=$(find .build/artifacts -type f -path "*/bin/generate_appcast" | head -1)
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
cp "$1" "$WORK/"
"$TOOL" --account rallycut --download-url-prefix "$2" "$WORK" >/dev/null
grep -q 'sparkle:edSignature=' "$WORK/appcast.xml" || { echo "Stopped: the update was not signed." >&2; exit 1; }
cp "$WORK/appcast.xml" dist/appcast.xml
echo "Made dist/appcast.xml"
