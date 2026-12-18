#!/bin/sh
# Writes dist/appcast.xml, the signed file the app reads to find updates:
#   packaging/make_appcast.sh <dmg> <address of the folder the DMG is downloaded from, ending in />
# Needs the private update key in this Mac's keychain, under the account named by UPDATE_ACCOUNT
# in packaging/release.conf ("rallycut" when that is not set).
set -e
[ $# -eq 2 ] || { sed -n '2,5p' "$0"; exit 1; }
# The DMG may be given relative to where the script was called from.
case "$1" in /*) DMG=$1 ;; *) DMG="$PWD/$1" ;; esac
cd "$(dirname "$0")/.."
. packaging/release.conf
ACCOUNT=${UPDATE_ACCOUNT:-rallycut}
TOOL=$(find .build/artifacts -type f -path "*/bin/generate_appcast" | head -1)
KEYS=$(find .build/artifacts -type f -path "*/bin/generate_keys" | head -1)
[ -n "$TOOL" ] && [ -n "$KEYS" ] || { echo "Stopped: Sparkle's tools are not there yet. Run ./build.sh first." >&2; exit 1; }
[ -f "$DMG" ] || { echo "Stopped: there is no file $DMG" >&2; exit 1; }
# The apps people have only accept updates signed with the key whose public half is UPDATE_KEY.
# Signing with any other key would publish an update that every one of them refuses.
HAVE=$("$KEYS" --account "$ACCOUNT" -p 2>/dev/null) || { echo "Stopped: the update key for the account \"$ACCOUNT\" could not be read from this Mac's keychain (it is not there, or the keychain did not allow it)." >&2; exit 1; }
# The key is the last line the tool prints; spaces around it do not count.
HAVE=$(printf '%s\n' "$HAVE" | sed -n '/[^[:space:]]/h;${g;s/^[[:space:]]*//;s/[[:space:]]*$//;p;}')
[ "$HAVE" = "$UPDATE_KEY" ] || { echo "Stopped: the update key in this Mac's keychain (account \"$ACCOUNT\") is not the one in packaging/release.conf (UPDATE_KEY)." >&2; exit 1; }
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
cp "$DMG" "$WORK/"
"$TOOL" --account "$ACCOUNT" --download-url-prefix "$2" "$WORK" >/dev/null
grep -q 'sparkle:edSignature=' "$WORK/appcast.xml" || { echo "Stopped: the update was not signed." >&2; exit 1; }
mkdir -p dist
cp "$WORK/appcast.xml" dist/appcast.xml
echo "Made dist/appcast.xml"
