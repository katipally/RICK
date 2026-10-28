#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
xcodegen generate
xcodebuild -project Rick.xcodeproj -scheme Rick -configuration Release \
  -derivedDataPath build/DerivedData -clonedSourcePackagesDirPath build/SourcePackages \
  CODE_SIGNING_ALLOWED=NO build
mkdir -p dist
rm -rf dist/Rick.app
ditto build/DerivedData/Build/Products/Release/Rick.app dist/Rick.app
codesign --force --deep --sign - --entitlements App/Rick.entitlements dist/Rick.app
codesign --verify --deep --strict dist/Rick.app
print 'Built dist/Rick.app'
