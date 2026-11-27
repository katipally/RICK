#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
helper=${1:?usage: prepare-eventkit-helper.sh OUTPUT_PATH}
plist=$(mktemp /tmp/rick-eval-eventkit.XXXXXX)
trap 'rm -f "$plist"' EXIT
cat > "$plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.katipally.rick.eval-eventkit</string>
<key>NSCalendarsFullAccessUsageDescription</key><string>The Rick benchmark seeds and checks the Rick Eval calendar.</string>
<key>NSRemindersFullAccessUsageDescription</key><string>The Rick benchmark seeds and checks the Rick Eval reminders list.</string>
</dict></plist>
PLIST
swiftc scripts/eval-eventkit.swift -o "$helper" -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$plist"
print "Prepared $helper"
