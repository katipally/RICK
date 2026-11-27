#!/bin/zsh
# Quits every running Rick (installed, dist, dev build) with whatever it spawned, then unloads its launchd jobs. Deletes nothing.
# Usage: stop-rick.sh [--dry-run]
# Shared by clean.sh and dev.sh. No -e: an already gone process or job is the normal case.
set -uo pipefail
cd "${0:A:h:h}"
dry=0
[[ ${1:-} != --dry-run ]] || dry=1
running='/Rick\.app/Contents/(MacOS/Rick|Helpers/rick)( |$)'

# The given pids and everything below them, from one process table read.
family() {
  ps -axo pid=,ppid= | awk -v roots="$*" '
    BEGIN { n = split(roots, r, " "); for (i = 1; i <= n; i++) keep[r[i]] = 1 }
    { parent[$1] = $2; order[NR] = $1 }
    END {
      do { grew = 0
        for (i = 1; i <= NR; i++) { id = order[i]; if (!(id in keep) && (parent[id] in keep)) { keep[id] = 1; grew = 1 } }
      } while (grew)
      for (id in keep) print id
    }'
}

alive() { local pid; for pid in "$@"; do kill -0 $pid 2>/dev/null && return 0; done; return 1 }
wait_gone() { local i; for (( i = 0; i < $1 * 5; i++ )); do alive "${@:2}" || return 0; sleep 0.2; done; return 1 }

# launchd labels Rick registered: loaded jobs plus agent plists left in ~/Library/LaunchAgents.
plists=(~/Library/LaunchAgents/com.katipally.rick.*.plist(N:t:r))
labels=(${(u)${(f)"$(launchctl list 2>/dev/null | awk '$3 ~ /^com\.katipally\.rick\./ { print $3 }')"}} $plists)
labels=(${(u)labels})

roots=(${(f)"$(pgrep -f "$running")"})
if (( ${#roots} )); then
  pids=(${(f)"$(family $roots)"})
  kids=(${pids:|roots})
  if (( dry )); then
    print "Would quit ${#roots} Rick process(es) and ${#kids} child process(es)."
  else
    bundle=$(ps -o command= -p $roots[1] | sed -nE 's#^(.*/Rick\.app)/Contents/.*#\1#p')
    if [[ -x $bundle/Contents/Helpers/rick ]]; then
      "$bundle/Contents/Helpers/rick" app stop >/dev/null 2>&1 &
      helper=$!
      wait_gone 12 $helper
      kill $helper 2>/dev/null
    fi
    wait_gone 10 $roots || kill -TERM $roots 2>/dev/null
    wait_gone 5 $roots || kill -KILL $roots 2>/dev/null
    # Children such as an agent CLI lead their own process group, so quitting the parent does not end them.
    alive $kids && { kill -TERM $kids 2>/dev/null; wait_gone 3 $kids || kill -KILL $kids 2>/dev/null }
    print "Quit Rick (${#roots} process(es), ${#kids} child process(es))."
  fi
else
  print 'Rick is not running.'
fi

for label in $labels; do
  if (( dry )); then print "Would unload launchd job $label."
  else launchctl bootout gui/$UID/$label >/dev/null 2>&1 && print "Unloaded launchd job $label." || true
  fi
done
exit 0
