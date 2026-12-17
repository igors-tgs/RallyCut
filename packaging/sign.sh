#!/bin/sh
# Signs an app bundle from the inside out: sign.sh <RallyCut.app>
# The signature is ad-hoc: valid, but not from a registered Apple developer.
set -e
F="$1/Contents/Frameworks/Sparkle.framework"
for part in "$F/Versions/B/Autoupdate" "$F/Versions/B/Updater.app" "$F" "$1"; do
  codesign --force --sign - "$part" 2>/dev/null || { echo "Could not sign $part" >&2; exit 1; }
done
codesign --verify --deep --strict "$1"
