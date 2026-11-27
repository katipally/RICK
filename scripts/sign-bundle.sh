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
codesign $nested --identifier com.katipally.rick.cli $app/Contents/Helpers/rick
# The keeper socket and the lid helper's XPC listener accept only these team-signed identifiers.
codesign $nested --identifier com.katipally.rick.keeper $app/Contents/Helpers/rick-keeper
codesign $nested --identifier com.katipally.rick.lidhelper $app/Contents/Helpers/rick-lidhelper
codesign --force --sign "$identity" --entitlements App/Rick.entitlements "$@" $app
