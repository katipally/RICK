#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
signing_identity=$(./scripts/configure-signing.sh)
xcodegen generate
xcodebuild -project Rick.xcodeproj -scheme Rick -configuration Release \
  -derivedDataPath build/DerivedData -clonedSourcePackagesDirPath build/SourcePackages \
  CODE_SIGNING_ALLOWED=NO build
mkdir -p dist
rm -rf dist/Rick.app
ditto build/DerivedData/Build/Products/Release/Rick.app dist/Rick.app
codesign --force --sign "$signing_identity" --entitlements App/Rick.entitlements dist/Rick.app
codesign --verify --deep --strict dist/Rick.app
print 'Built dist/Rick.app'
codesign -d -r- dist/Rick.app
