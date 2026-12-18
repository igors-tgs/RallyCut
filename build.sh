#!/bin/sh
# Builds RallyCut.app in this folder.
set -e
cd "$(dirname "$0")"
. packaging/release.conf
swift build -c release
APP=RallyCut.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
ditto .build/release/Sparkle.framework "$APP/Contents/Frameworks/Sparkle.framework"
# These helpers are only for sandboxed apps, and RallyCut is not one.
rm -rf "$APP/Contents/Frameworks/Sparkle.framework/XPCServices" "$APP/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices"
cp packaging/Sparkle-LICENSE.txt LICENSE "$APP/Contents/Resources/"
# FEED replaces the update address, for testing updates.
FEED="${FEED:-${REPO:+https://github.com/$REPO/releases/latest/download/appcast.xml}}"
UPDATES=""
[ -z "$FEED" ] || UPDATES="<key>SUFeedURL</key><string>$FEED</string>
  <key>SUPublicEDKey</key><string>$UPDATE_KEY</string>
  <key>SUEnableAutomaticChecks</key><true/>"
cp .build/release/RallyCut "$APP/Contents/MacOS/RallyCut"
# Compiles a model when there is no compiled copy yet, or when the package is newer than it.
# The work is done in a folder of its own and moved into place when finished, so a compile that
# was interrupted never passes for a finished one.
model() {
  if [ ! -d "models/$1.mlmodelc" ] || [ -n "$(find "models/$1.mlpackage" -newer "models/$1.mlmodelc" -print -quit)" ]; then
    rm -rf "models/$1.mlmodelc" "models/.$1.compile"
    mkdir "models/.$1.compile"
    xcrun coremlc compile "models/$1.mlpackage" "models/.$1.compile" >/dev/null
    mv "models/.$1.compile/$1.mlmodelc" "models/$1.mlmodelc"
    rmdir "models/.$1.compile"
  fi
  cp -R "models/$1.mlmodelc" "$APP/Contents/Resources/"
}
model VballNet
model PersonDet
cp models/RAVEL-LICENSE "$APP/Contents/Resources/VballNet-LICENSE.txt"
cp packaging/RF-DETR-LICENSE.txt "$APP/Contents/Resources/PersonDet-LICENSE.txt"
# The Apache license asks for a note that the model files were changed.
cat > "$APP/Contents/Resources/PersonDet-NOTICE.txt" <<NOTICE
PersonDet is the RF-DETR Medium model by Roboflow, Inc.
(https://github.com/roboflow/rf-detr), used under the Apache License 2.0.
See PersonDet-LICENSE.txt. Changed for RallyCut: converted to Core ML format
with 16-bit weights.
NOTICE
cp packaging/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# The oldest macOS the app runs on is set once, in Package.swift.
MINOS=$(sed -n 's/.*\.macOS(\.v\([0-9][0-9]*\)).*/\1/p' Package.swift | head -1)
[ -n "$MINOS" ] || { echo "Stopped: no macOS version found in Package.swift." >&2; exit 1; }
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>RallyCut</string>
  <key>CFBundleDisplayName</key><string>RallyCut</string>
  <key>CFBundleIdentifier</key><string>local.rallycut</string>
  <key>CFBundleExecutable</key><string>RallyCut</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD</string>
  <key>LSMinimumSystemVersion</key><string>$MINOS.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>LSApplicationCategoryType</key><string>public.app-category.sports</string>
  $UPDATES
</dict></plist>
PLIST
packaging/sign.sh "$APP"
echo "Built $PWD/$APP"
