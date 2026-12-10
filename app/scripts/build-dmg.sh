#!/bin/sh
# Build ezcap-mac.app and package it as a drag-to-install DMG in build/.
# Uses only built-in tools (hdiutil).
#
# The app is signed for development, so it runs on Macs registered in the
# Apple Developer account. Sharing it more widely needs a Developer ID
# certificate and notarization.
set -eu
cd "$(dirname "$0")/.."
VERSION=$(sed -n 's/^ *MARKETING_VERSION: *"\(.*\)"/\1/p' project.yml)
DMG="build/ezcap-mac-$VERSION.dmg"

sh scripts/build-app.sh

# The app next to an Applications link: the usual drag-to-install layout.
STAGING=$(mktemp -d)
trap 'rm -rf "$STAGING"' EXIT
cp -R build/ezcap-mac.app "$STAGING/"
ln -s /Applications "$STAGING/Applications"

rm -f "$DMG"
hdiutil create -volname "ezcap-mac $VERSION" -srcfolder "$STAGING" \
    -fs HFS+ -format UDZO -imagekey zlib-level=9 -quiet "$DMG"
hdiutil verify -quiet "$DMG"
echo "Built $DMG"
