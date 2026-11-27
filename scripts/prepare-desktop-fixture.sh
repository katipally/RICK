#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
fixture_dir=/tmp/RickDesktopFixture.app
mkdir -p "$fixture_dir/Contents/MacOS"
swiftc -parse-as-library scripts/desktop-fixture.swift -o "$fixture_dir/Contents/MacOS/RickDesktopFixture"
cat > "$fixture_dir/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>RickDesktopFixture</string>
<key>CFBundleIdentifier</key><string>com.katipally.rick.desktop-fixture</string>
<key>CFBundleName</key><string>Rick Desktop Fixture</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
print "Prepared $fixture_dir"
sentinel_dir=/tmp/RickFocusFixture.app
mkdir -p "$sentinel_dir/Contents/MacOS"
ditto "$fixture_dir/Contents/MacOS/RickDesktopFixture" "$sentinel_dir/Contents/MacOS/RickDesktopFixture"
cat > "$sentinel_dir/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>RickDesktopFixture</string>
<key>CFBundleIdentifier</key><string>com.katipally.rick.focus-fixture</string>
<key>CFBundleName</key><string>Rick Focus Fixture</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
print "Prepared $sentinel_dir"
