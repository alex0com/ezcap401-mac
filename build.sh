#!/bin/sh
# Builds ezcap-mac. Needs Apple's command line tools (xcode-select --install).
set -e
cd "$(dirname "$0")"
clang -Wall -O2 -o ezcap-mac ezcap-mac.c -framework IOKit -framework CoreFoundation
echo "Built ./ezcap-mac"
echo "Next:  ./ezcap-mac status"
