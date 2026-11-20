#!/bin/zsh
# Signs a built Rick.app inside out, without --deep, so every piece keeps its own identifier and entitlements.
# Usage: sign-bundle.sh APP IDENTITY [codesign flags for the app seal]
set -euo pipefail
cd "${0:A:h:h}"
app=$1 identity=$2
shift 2
framework=$app/Contents/Frameworks/Sparkle.framework
[[ -d $framework ]] || { print -u2 "error: $framework is missing. Run xcodegen generate and build again."; exit 1 }
nested=(--force --sign "$identity" --options runtime --timestamp)
for xpc in $framework/Versions/B/XPCServices/*.xpc(N); do codesign $nested --preserve-metadata=entitlements $xpc; done
codesign $nested $framework/Versions/B/Autoupdate
codesign $nested $framework/Versions/B/Updater.app
codesign $nested $framework
# The CLI needs the team identity for the engine's peer check.
codesign $nested --identifier com.rick.cli $app/Contents/Helpers/rick
[[ -f $app/Contents/Resources/cua-driver ]] || { print -u2 "error: $app/Contents/Resources/cua-driver is missing. Build with scripts/build-driver.sh in the build."; exit 1 }
codesign $nested --identifier com.rick.cua-driver $app/Contents/Resources/cua-driver
codesign --force --sign "$identity" --entitlements App/Rick.entitlements "$@" $app
