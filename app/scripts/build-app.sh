#!/bin/sh
# Build ezcap-mac.app (app, camera extension and capture helper) into build/.
#   sh scripts/build-app.sh            build
#   sh scripts/build-app.sh install    also copy it to /Applications (needed for the camera)
# Needs Xcode signed in to the Apple Developer team in project.yml, XcodeGen
# (brew install xcodegen) and libusb (brew install libusb).
set -eu
cd "$(dirname "$0")/.."
swift scripts/make-icon.swift >/dev/null
xcodegen generate --quiet
xcodebuild -project EzcapMac.xcodeproj -scheme EzcapMac -configuration Release -derivedDataPath build \
    -allowProvisioningUpdates -allowProvisioningDeviceRegistration build | grep -E 'error:|BUILD' || true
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
