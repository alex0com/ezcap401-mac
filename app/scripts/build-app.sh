#!/bin/sh
# Build ezcap-mac.app (app, camera extension and capture helper) into build/.
#   sh scripts/build-app.sh            build
#   sh scripts/build-app.sh install    also copy it to /Applications (needed for the camera)
# Needs Xcode signed in to an Apple Developer account, XcodeGen
# (brew install xcodegen) and libusb (brew install libusb). The team ID comes
# from $DEVELOPMENT_TEAM or the file .team (not committed); it's the OU field
# of your "Apple Development" certificate, also shown in Xcode › Settings ›
# Accounts.
set -eu
cd "$(dirname "$0")/.."
TEAM=${DEVELOPMENT_TEAM:-$(cat .team 2>/dev/null || true)}
if [ -z "$TEAM" ]; then
    echo "Set DEVELOPMENT_TEAM or put your Apple Developer team ID in app/.team" >&2
    exit 1
fi
swift scripts/make-icon.swift >/dev/null
xcodegen generate --quiet
# Xcode doesn't delete parts of earlier builds from the bundle; start clean.
rm -rf build/Build/Products/Release/ezcap-mac.app
xcodebuild -project EzcapMac.xcodeproj -scheme EzcapMac -configuration Release -derivedDataPath build \
    -allowProvisioningUpdates -allowProvisioningDeviceRegistration DEVELOPMENT_TEAM="$TEAM" build \
    | grep -E 'error:|BUILD' || true
APP=build/Build/Products/Release/ezcap-mac.app
[ -d "$APP" ] && codesign --verify --deep --strict "$APP" || { echo "Build failed"; exit 1; }
rm -rf build/ezcap-mac.app
cp -R "$APP" build/
echo "Built build/ezcap-mac.app"
if [ "${1:-}" = install ]; then
    rm -rf /Applications/ezcap-mac.app
    cp -R build/ezcap-mac.app /Applications/
    echo "Installed /Applications/ezcap-mac.app"
fi
