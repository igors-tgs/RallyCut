#!/bin/sh
# Builds RallyCut.app and packs it into dist/RallyCut-<version>.dmg for sharing.
# The version comes from CFBundleShortVersionString in packaging/release.conf.
# Uses only tools that come with macOS and Xcode.
set -e
cd "$(dirname "$0")"
./build.sh

APP=RallyCut.app
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist")
DMG="dist/RallyCut-$VERSION.dmg"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
STAGE="$WORK/stage"
mkdir -p "$STAGE" dist

# Work on a copy, so the app in this folder stays as build.sh made it.
ditto --norsrc --noextattr "$APP" "$STAGE/$APP"
BIN="$STAGE/$APP/Contents/MacOS/RallyCut"

# Debug symbols hold the folder names of this Mac. Remove them before sharing.
strip -S -x "$BIN" 2>/dev/null || { echo "Stopped: strip failed." >&2; exit 1; }
if grep -rqaF "$HOME" "$STAGE/$APP"; then
  echo "Stopped: the app still contains the path of your home folder." >&2
  exit 1
fi

# Ad-hoc signature: valid, but not from a registered Apple developer.
packaging/sign.sh "$STAGE/$APP"

ln -s /Applications "$STAGE/Applications"
cp "packaging/Read me first.txt" "$STAGE/"

hdiutil create -quiet -volname "RallyCut $VERSION" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$WORK/out.dmg"
hdiutil verify -quiet "$WORK/out.dmg"
mv -f "$WORK/out.dmg" "$DMG"
echo "Made $PWD/$DMG ($(du -h "$DMG" | cut -f1 | tr -d ' '), $(lipo -archs "$BIN"))"
