#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
(( $+commands[xcodegen] )) || { print -u2 'error: xcodegen is not installed (brew install xcodegen).'; exit 1 }
./scripts/configure-signing.sh >/dev/null
xcodegen generate
exec /Applications/Xcode.app/Contents/MacOS/Xcode "$PWD/Rick.xcodeproj"
