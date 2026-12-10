#!/bin/sh
# Builds ezcap-mac.app (app, camera extension and capture helper).
#   sh app/build.sh            build into app/build
#   sh app/build.sh install    also copy it to /Applications (needed for the camera)
# Needs Xcode signed in to the Apple Developer team in project.yml, XcodeGen
# (brew install xcodegen) and libusb (brew install libusb).
set -e
cd "$(dirname "$0")"
xcodegen generate --quiet
xcodebuild -project EzcapMac.xcodeproj -scheme EzcapMac -configuration Release \
    -derivedDataPath build -allowProvisioningUpdates build | grep -E 'error:|warning:|BUILD' || true
APP=build/Build/Products/Release/ezcap-mac.app
[ -d "$APP" ] || { echo "Build failed"; exit 1; }
echo "Built $APP"
if [ "$1" = install ]; then
    rm -rf /Applications/ezcap-mac.app
    cp -R "$APP" /Applications/
    echo "Installed /Applications/ezcap-mac.app"
fi
