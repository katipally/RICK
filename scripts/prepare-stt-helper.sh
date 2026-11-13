#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
helper=${1:?usage: prepare-stt-helper.sh OUTPUT_PATH}
plist=$(mktemp /tmp/rick-eval-stt.XXXXXX)
trap 'rm -f "$plist"' EXIT
cat > "$plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.rick.eval-stt</string>
<key>NSSpeechRecognitionUsageDescription</key><string>The Rick dictation eval transcribes synthesized test audio.</string>
</dict></plist>
PLIST
swiftc scripts/eval-stt.swift -o "$helper" -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$plist"
codesign -s - --force "$helper" 2>/dev/null
print "Prepared $helper"
