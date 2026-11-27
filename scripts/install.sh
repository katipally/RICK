#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
target=/Applications/Rick.app
./scripts/build.sh
if pgrep -f 'Rick.app/Contents/MacOS/Rick' >/dev/null; then
  print 'Quitting the running Rick'
  dist/Rick.app/Contents/Helpers/rick app stop >/dev/null 2>&1 || osascript -e 'tell application id "com.katipally.rick" to quit' >/dev/null 2>&1 || true
  for _ in {1..50}; do pgrep -f 'Rick.app/Contents/MacOS/Rick' >/dev/null || break; sleep 0.3; done
  ! pgrep -f 'Rick.app/Contents/MacOS/Rick' >/dev/null || { print -u2 'error: Rick did not quit. Quit it from its menu bar icon and run this again.'; exit 1; }
fi
# Copy beside the target first so an interrupted install never leaves /Applications without a working Rick.
rm -rf "$target.new" "$target.old"
ditto dist/Rick.app "$target.new"
[[ ! -e $target ]] || mv "$target" "$target.old"
mv "$target.new" "$target"
rm -rf "$target.old"
codesign --verify --deep --strict "$target"
# The first launch from here registers start at login and the rick command against this path.
open "$target"
"$target/Contents/Helpers/rick" app start
print "Installed $target"
