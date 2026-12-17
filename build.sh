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
[ -d models/VballNet.mlmodelc ] || xcrun coremlc compile models/VballNet.mlpackage models/
cp -R models/VballNet.mlmodelc "$APP/Contents/Resources/"
if [ ! -d models/PersonDet.mlmodelc ]; then
  xcrun coremlc compile models/PersonDet.mlpackage models/
fi
cp -R models/PersonDet.mlmodelc "$APP/Contents/Resources/"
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
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>LSApplicationCategoryType</key><string>public.app-category.sports</string>
  $UPDATES
</dict></plist>
PLIST
packaging/sign.sh "$APP"
echo "Built $PWD/$APP"
