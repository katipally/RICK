#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
./scripts/configure-signing.sh >/dev/null
exec /Applications/Xcode.app/Contents/MacOS/Xcode "$PWD/Rick.xcodeproj"
