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

# iCloud, push and the shared Keychain group are restricted entitlements: macOS refuses to launch a signature that claims them unless the embedded profile grants them to this certificate.
# So the app claims them only with a certificate that has a matching profile installed. Ad hoc and unprofiled signing keeps the base entitlements and launches as before.
entitlements=App/Rick.entitlements
rm -f $app/Contents/embedded.provisionprofile
row=$(security find-identity -v -p codesigning | grep -F -- "$identity" | head -1 || true)
[[ $row =~ '([A-Fa-f0-9]{40}) "([^"]+)"' ]] && sha1=$match[1] name=$match[2] || name=
case $name in
  'Developer ID Application:'*) kind=developer-id aps=production cloudkit=Production ;;
  'Apple Development:'*|'Mac Developer:'*) kind=development aps=development cloudkit=Development ;;
  *) kind= ;;
esac
if [[ -z $kind ]]; then
  [[ $identity == - ]] || print -u2 "warning: no provisioned variant for '${name:-$identity}'. Signing $app without iCloud, push or the shared Keychain group."
else
  app_id=$(/usr/libexec/PlistBuddy -c 'Print :com.apple.application-identifier' App/Rick-Provisioned.entitlements)
  found=0
  profile=$(./scripts/app-profile.py find $app_id $kind $sha1) || found=$?
  if (( found == 4 )) && [[ $kind == developer-id ]]; then
    print -u2 "error: the installed Developer ID profile cannot sign this app (reason above). Regenerate it at developer.apple.com for the current certificate and install it."; exit 1
  elif (( found )); then
    print -u2 "warning: no usable provisioning profile for $app_id with '$name'. Signing $app without iCloud, push or the shared Keychain group."
  else
    entitlements=$(mktemp -t rick-entitlements)
    trap 'rm -f $entitlements' EXIT
    cp App/Rick.entitlements $entitlements
    /usr/libexec/PlistBuddy -c "Merge App/Rick-Provisioned.entitlements" -c "Add :com.apple.developer.aps-environment string $aps" -c "Add :com.apple.developer.icloud-container-environment string $cloudkit" $entitlements
    ./scripts/app-profile.py check $profile $entitlements
    cp $profile $app/Contents/embedded.provisionprofile
  fi
fi
codesign --force --sign "$identity" --entitlements $entitlements "$@" $app
