#!/bin/zsh
# Builds the latest code as Debug into .build-dev and runs it with live diagnostics: app stdout and stderr, os_log from Rick and its helpers, build warnings and errors.
# Ctrl-C, closing the terminal, or Rick quitting by itself stops the app, its helpers and the log stream, and reports any new crash report.
# Same bundle id, certificate and ~/.rick (or RICK_HOME) as the installed copy, so privacy grants and data carry over. The installed copy is stopped, never changed.
set -euo pipefail
setopt extendedglob nullglob
cd "${0:A:h:h}"
root=$PWD
dev=$root/.build-dev
app=$dev/DerivedData/Build/Products/Debug/Rick.app
reports=~/Library/Logs/DiagnosticReports

if [[ -t 1 ]]; then tag_app=$'\e[36m[app]\e[0m ' tag_err=$'\e[33m[err]\e[0m ' tag_log=$'\e[2m[log]\e[0m '
else tag_app='[app] ' tag_err='[err] ' tag_log='[log] '
fi
step() { print "\n==> $*" }
# If awk dies on a write error (full disk, closed output), keep draining so the writer never blocks on a full pipe.
tagged() { awk -v tag="$1" '{ print tag $0; fflush() }' || cat > /dev/null }
dev_pids() { pgrep -f "$app/Contents/MacOS/Rick" || true }
designated() { codesign -d -r- "$1" 2>&1 | sed -n 's/^designated => //p' }

(( $+commands[xcodegen] )) || { print -u2 'error: xcodegen is not installed (brew install xcodegen).'; exit 1 }

signing_identity=$(./scripts/configure-signing.sh)
step 'Generating the project'
xcodegen generate

step 'Building Debug into .build-dev'
mkdir -p $dev
build_log=$dev/build.log
pretty=(cat)
(( $+commands[xcbeautify] )) && pretty=(xcbeautify)
build_status=0
xcodebuild -project Rick.xcodeproj -scheme Rick -configuration Debug \
  -derivedDataPath $dev/DerivedData -clonedSourcePackagesDirPath $dev/SourcePackages \
  CODE_SIGNING_ALLOWED=NO build 2>&1 | tee $build_log | $pretty || build_status=$?
# The compiler repeats a diagnostic for every file and architecture that sees it.
diagnostics() { { grep -E "(^|: )$1: " $build_log || true; } | sort -u }
errors=$(diagnostics error | wc -l | tr -d ' ') warnings=$(diagnostics warning | wc -l | tr -d ' ')
print "\nBuild finished: $errors error(s), $warnings warning(s). Raw log: $build_log"
if (( build_status )); then
  print -u2 "error: the build failed (xcodebuild exit $build_status), so nothing was launched."
  (( errors )) && diagnostics error >&2
  exit 1
fi

# Same inside-out signing as install.sh, so the dev copy has the installed copy's code identity.
./scripts/sign-bundle.sh $app $signing_identity
codesign --verify --deep --strict $app
if [[ $signing_identity == - ]]; then
  print 'Signing: ad hoc. macOS will not match earlier privacy grants, so grant them again for this copy.'
elif [[ -d /Applications/Rick.app && $(designated $app) == $(designated /Applications/Rick.app) ]]; then
  print 'Signing: same certificate and designated requirement as /Applications/Rick.app, so existing privacy grants apply.'
else
  print 'Signing: the designated requirement differs from /Applications/Rick.app (or it is not installed), so macOS may ask for Screen Recording, Accessibility and Microphone again for this copy.'
fi
print 'While it runs, this copy points start at login and ~/.local/bin/rick at .build-dev. Opening /Applications/Rick.app once points them back.'

step 'Stopping any other Rick'
./scripts/stop-rick.sh

work=$(mktemp -d)
mkfifo $work/out $work/err $work/log
touch $work/stamp
helpers=()
finished=0 open_status=0 self_quit=0

crash_reports() {
  local f
  for f in $reports/(#i)rick[-_.]*(N) $reports/Retired/(#i)rick[-_.]*(N); do [[ $f -nt $work/stamp ]] && print -r -- $f; done
  return 0
}

cleanup() {
  (( finished++ )) && return
  trap '' INT TERM HUP
  print '\nStopping Rick'
  ./scripts/stop-rick.sh
  sleep 1
  kill $helpers 2>/dev/null || true
  # The crash report is written a moment after the process dies.
  (( self_quit )) && for (( i = 0; i < 6; i++ )); do [[ -n $(crash_reports) ]] && break; sleep 0.5; done
  found=(${(f)"$(crash_reports)"})
  if (( ${#found} )); then
    print -u2 "New crash report(s) from this session:"
    for f in $found; do print -u2 "  $f"; done
  else
    print "No new crash report. Reports land in $reports."
  fi
  rm -rf $work
  print "Rick exited (open status $open_status)."
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

tagged $tag_app < $work/out & helpers+=($!)
tagged $tag_err < $work/err & helpers+=($!)
tagged $tag_log < $work/log & helpers+=($!)
# Info level, not debug: debug floods the log at around 10 MB a minute. Subsystem covers Rick's own loggers. The process names catch what its helpers log, and the messages catch what macOS itself logs about Rick, such as privacy checks.
command log stream --level info --style compact \
  --predicate 'subsystem BEGINSWITH "com.katipally.rick" OR process == "Rick" OR process == "rick" OR eventMessage CONTAINS "com.katipally.rick" OR eventMessage CONTAINS "com.katipally.rick.cli"' \
  > $work/log 2>&1 &
helpers+=($!)

# open starts the app through Launch Services, so macOS attributes permissions to Rick, not to this terminal. NSUnbufferedIO and OS_ACTIVITY_DT_MODE send stdout and os_log to the pipes above.
launch_env=(--env NSUnbufferedIO=YES --env OS_ACTIVITY_DT_MODE=YES)
[[ -z ${RICK_HOME:-} ]] || launch_env+=(--env RICK_HOME=$RICK_HOME)
step 'Launching Rick (Ctrl-C to quit)'
open -W -n --stdout $work/out --stderr $work/err $launch_env $app &
open_job=$!
for (( i = 0; i < 75; i++ )); do
  [[ -n $(dev_pids) ]] && break
  kill -0 $open_job 2>/dev/null || break
  sleep 0.2
done
[[ -n $(dev_pids) ]] || { wait $open_job || open_status=$?; print -u2 "error: Rick did not start (open status $open_status)."; exit 1 }
print "Running pid $(dev_pids | head -1). Data: ${RICK_HOME:-~/.rick}  File log: ${RICK_HOME:-~/.rick}/logs/rick.log"

# open reports its own status, not Rick's. A crash shows up in the crash reports instead.
wait $open_job || open_status=$?
# A data erase quits Rick and opens it again a moment later.
sleep 2
while [[ -n $(dev_pids) ]]; do sleep 1; done
self_quit=1
