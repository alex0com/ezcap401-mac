#!/bin/sh
# Builds ezcap-mac, and ezcap-uvc if libusb is installed (brew install libusb pkg-config).
# Needs Apple's command line tools (xcode-select --install).
set -e
cd "$(dirname "$0")"
clang -Wall -O2 -o ezcap-mac ezcap-mac.c -framework IOKit -framework CoreFoundation
echo "Built ./ezcap-mac"
if pkg-config --exists libusb-1.0 2>/dev/null; then
    clang -Wall -O2 -o ezcap-uvc ezcap-uvc.c $(pkg-config --cflags --libs libusb-1.0)
    echo "Built ./ezcap-uvc"
else
    echo "Skipped ezcap-uvc: it needs libusb (brew install libusb pkg-config)"
fi
echo "Next:  ./ezcap-mac status"
