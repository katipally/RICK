#!/bin/zsh
# Builds a Developer ID signed, notarized Rick DMG and adds it to the Sparkle appcast. One-time setup is in README.md under Releasing.
# Needs RICK_NOTARY_PROFILE (a notarytool keychain profile) and the values in Config/Release.xcconfig.
# Optional: RICK_DOWNLOAD_URL_PREFIX, where the DMG will be served (default: the folder holding the appcast).
set -euo pipefail
cd "${0:A:h:h}"

step() { print "\n==> $*" }
die() { print -u2 "error: $*"; exit 1 }

out=build/release
updates=dist/updates
sparkle_bin=build/SourcePackages/artifacts/sparkle/Sparkle/bin

step 'Checking tools and credentials'
placeholder=FILL-BEFORE-RELEASE
unfilled=$(grep -rlFI -- "$placeholder" App Shared CLI Keeper LidHelper Packages/RickKit/Sources docs || true)
[[ -z $unfilled ]] || die "Unfilled $placeholder placeholders (the support address in App/Core/Diagnostics.swift, the EULA in docs/EULA.md, anything else listed) in: ${unfilled//$'\n'/, }"
(( $+commands[xcodegen] )) || die 'xcodegen is not installed (brew install xcodegen).'
[[ -n ${RICK_NOTARY_PROFILE:-} ]] || die 'RICK_NOTARY_PROFILE is not set. Store credentials once with: xcrun notarytool store-credentials <profile> --apple-id <id> --team-id <team>, then export RICK_NOTARY_PROFILE=<profile>.'
profile=$RICK_NOTARY_PROFILE
xcrun notarytool history --keychain-profile "$profile" >/dev/null 2>&1 || die "The notarytool keychain profile '$profile' does not work. Recreate it with xcrun notarytool store-credentials."

step 'Generating the project and resolving packages'
xcodegen generate
xcodebuild -resolvePackageDependencies -project Rick.xcodeproj -scheme Rick -clonedSourcePackagesDirPath build/SourcePackages >/dev/null
[[ -x $sparkle_bin/generate_appcast ]] || die "Sparkle's tools are missing from $sparkle_bin. Is Sparkle in project.yml?"

step 'Reading Config/Release.xcconfig'
settings=$(xcodebuild -project Rick.xcodeproj -target Rick -configuration Release -xcconfig Config/Release.xcconfig -showBuildSettings)
setting() { awk -v key="$1" '$1 == key && $2 == "=" { sub(/^[^=]*= ?/, ""); print; exit }' <<<"$settings" }
team=$(setting DEVELOPMENT_TEAM) identity=$(setting RICK_DISTRIBUTION_IDENTITY)
feed=$(setting RICK_APPCAST_URL) edkey=$(setting RICK_SPARKLE_PUBLIC_KEY)
version=$(setting MARKETING_VERSION) build=$(setting CURRENT_PROJECT_VERSION)
local_hint='Set it in Config/Release.local.xcconfig (see Config/Release.xcconfig).'
[[ $team =~ '^[A-Z0-9]{10}$' ]] || die "DEVELOPMENT_TEAM must be the 10-character team ID. $local_hint"
[[ -n $identity ]] || die "RICK_DISTRIBUTION_IDENTITY is empty. $local_hint"
[[ $feed == https://* ]] || die "RICK_APPCAST_URL must be an https URL. $local_hint"
[[ $edkey =~ '^[A-Za-z0-9+/]{43}=$' ]] || die "RICK_SPARKLE_PUBLIC_KEY must be the base64 public key printed by generate_keys. $local_hint"
cert=$(security find-identity -v -p codesigning | grep -F -- "$identity" | head -1 || true)
[[ $cert == *'Developer ID Application:'* ]] || die "'$identity' is not a valid Developer ID Application certificate in your keychain (security find-identity -v -p codesigning)."
[[ $cert == *"($team)"* ]] || die "'$identity' does not belong to team $team."
[[ $("$sparkle_bin/generate_keys" -p) == "$edkey" ]] || die 'The Sparkle private key in your keychain does not match RICK_SPARKLE_PUBLIC_KEY. Import it with generate_keys -f.'
dmg=$out/Rick-$version.dmg
[[ ! -e $updates/Rick-$version.dmg ]] || die "$updates/Rick-$version.dmg exists. Raise MARKETING_VERSION and CURRENT_PROJECT_VERSION in project.yml for a new release."

notarize() {
  local result verdict
  result=$(xcrun notarytool submit "$1" --keychain-profile "$profile" --wait --output-format json) || { print -u2 -r -- "$result"; die "notarytool could not submit $1." }
  verdict=$(plutil -extract status raw -o - - <<<"$result")
  if [[ $verdict != Accepted ]]; then
    xcrun notarytool log "$(plutil -extract id raw -o - - <<<"$result")" --keychain-profile "$profile" >&2 || true
    die "Apple's notary service returned $verdict for $1."
  fi
}

signed_by_team() {
  local found
  found=$(codesign -dv "$1" 2>&1 | sed -n 's/^TeamIdentifier=//p')
  [[ $found == "$team" ]] || die "$1 is signed by team '$found', not $team."
}

rm -rf $out/Rick.xcarchive $out/export $out/dmg
mkdir -p $out $updates

step "Archiving Rick $version ($build)"
xcodebuild archive -project Rick.xcodeproj -scheme Rick -configuration Release -xcconfig Config/Release.xcconfig \
  -archivePath $out/Rick.xcarchive -derivedDataPath build/ReleaseDerivedData -clonedSourcePackagesDirPath build/SourcePackages

step 'Exporting for Developer ID'
cat > $out/ExportOptions.plist <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>method</key>
	<string>developer-id</string>
	<key>destination</key>
	<string>export</string>
	<key>signingStyle</key>
	<string>manual</string>
	<key>signingCertificate</key>
	<string>$identity</string>
	<key>teamID</key>
	<string>$team</string>
</dict>
</plist>
PLIST
xcodebuild -exportArchive -archivePath $out/Rick.xcarchive -exportPath $out/export -exportOptionsPlist $out/ExportOptions.plist
app=$out/export/Rick.app

step 'Removing copyleft data Rick does not use'
# FluidAudio's TTS trait, which PocketTTS needs, also bundles the LuxTTS G2P lexicon (GPL-3.0-or-later and CC-BY-SA-4.0).
# Only LuxTtsManager.englishG2p() opens that bundle and Rick never creates a LuxTtsManager. Strip it before signing so the seal covers the result.
rm -rf $app/Contents/Resources/FluidAudio_LuxTtsG2pResources.bundle
copyleft=($app/**/*([Ll]ux[Tt]ts|[Ee]speak)*(N))
(( ! $#copyleft )) || die "GPL or CC-BY-SA data is still in the app: ${copyleft[*]}"

step 'Signing nested code, then the app'
# Export signs the bundle once; this pins the rick identifier and the order Sparkle's own components need.
./scripts/sign-bundle.sh $app "$identity" --options runtime --timestamp

step 'Verifying the signatures'
codesign --verify --deep --strict --verbose=2 $app
signed_by_team $app
signed_by_team $app/Contents/Helpers/rick
codesign -dv $app 2>&1 | grep -q 'flags=.*runtime' || die 'The app is not signed with the hardened runtime.'
# The same requirement the engine applies to its clients (PeerPolicy.sameTeam), so a Developer ID build still authenticates the rick command.
codesign --verify --strict -R "=anchor apple generic and certificate leaf[subject.OU] = \"$team\" and identifier \"com.katipally.rick.cli\"" $app/Contents/Helpers/rick \
  || die 'The rick command would be refused by the engine.'

step 'Notarizing the app'
ditto -c -k --keepParent $app $out/Rick.zip
notarize $out/Rick.zip
xcrun stapler staple $app
xcrun stapler validate $app
spctl -a -t exec -vv $app

step 'Building the DMG'
mkdir $out/dmg
ditto $app $out/dmg/Rick.app
ln -s /Applications $out/dmg/Applications
hdiutil create -volname Rick -srcfolder $out/dmg -fs APFS -format ULFO -ov $dmg
codesign --force --sign "$identity" --timestamp $dmg

step 'Notarizing the DMG'
notarize $dmg
xcrun stapler staple $dmg
xcrun stapler validate $dmg
spctl -a -t open --context context:primary-signature -vv $dmg

step 'Writing the Sparkle appcast'
cp $dmg $updates/
trap 'rm -f $updates/Rick-$version.dmg' EXIT
"$sparkle_bin/generate_appcast" --download-url-prefix "${RICK_DOWNLOAD_URL_PREFIX:-${feed:h}/}" $updates
grep -q "sparkle:edSignature" $updates/appcast.xml || die "$updates/appcast.xml has no EdDSA signature. Is the Sparkle key in your keychain?"
trap - EXIT

step 'Done'
print "DMG:     $updates/Rick-$version.dmg"
print "Appcast: $updates/appcast.xml"
print "Upload both so they are served at ${RICK_DOWNLOAD_URL_PREFIX:-${feed:h}/} and $feed."
