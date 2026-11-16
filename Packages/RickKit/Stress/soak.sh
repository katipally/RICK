#!/bin/zsh
# Headless CLI soak: RickSoak (the rick command line over a stand-in engine) against a scratch home, never the real ~/.rick and never the GUI.
#   Stress/soak.sh [iterations]      default 1000; RICK_STRESS_HOME picks the scratch folder
setopt pipefail
cd "${0:A:h}/.." || exit 1
ITER=${1:-1000}
BASE=${RICK_STRESS_HOME:-/private/tmp/claude-501/rick-stress-home}
export RICK_HOME="$BASE/soak-$$"
[[ "$RICK_HOME" == *"/.rick"* ]] && { echo "refusing the real home"; exit 1; }
mkdir -p "$RICK_HOME"
swift build --scratch-path "${RICK_STRESS_BUILD:-/private/tmp/claude-501/rick-stress-build}" --product RickSoak 2>&1 | grep -E "error|Compiling|Build" | tail -1
BIN=$(find "${RICK_STRESS_BUILD:-/private/tmp/claude-501/rick-stress-build}" -name RickSoak -type f -perm +111 | head -1)
tail -f /dev/null | "$BIN" serve > "$RICK_HOME/serve.out" 2>&1 &
SERVER=$!
for _ in {1..100}; do grep -q ready "$RICK_HOME/serve.out" 2>/dev/null && break; sleep 0.1; done
PID=$(pgrep -f "RickSoak serve" | head -1)
rss() { ps -o rss= -p "$PID" 2>/dev/null | tr -d ' ' }
fails=0; typeset -A codes; start_rss=$(rss); lat_first=0; lat_last=0
now_ms() { python3 -c 'import time; print(int(time.time()*1000))' }
run() { "$BIN" "$@" >"$RICK_HOME/last.out" 2>"$RICK_HOME/last.err"; local code=$?; codes[$code]=$(( ${codes[$code]:-0} + 1 )); (( code != 0 )) && { fails=$((fails+1)); (( fails <= 5 )) && echo "exit $code: $* :: $(head -c 200 $RICK_HOME/last.err)" }; return 0 }
t0=$(now_ms)
for i in $(seq 1 "$ITER"); do
  s=$(now_ms)
  run routines list
  run routines add "soak $i" "note $i" --remind --once 2030-01-01T09:00
  id=$(grep -o 'r_[0-9a-f]*' "$RICK_HOME/last.out" | head -1)
  run routines list --json
  run mcp list
  run skills list
  run audit -n 5
  run tools list
  run waits list
  [[ -n "$id" ]] && run routines rm "$id" || { fails=$((fails+1)); echo "no id from add at $i" }
  e=$(( $(now_ms) - s ))
  (( i <= 100 )) && lat_first=$(( lat_first + e ))
  (( i > ITER - 100 )) && lat_last=$(( lat_last + e ))
  (( i % 250 == 0 )) && echo "iteration $i: server rss $(rss) KB, last loop ${e} ms"
done
t1=$(now_ms)
echo "SOAK iterations=$ITER commands=$((ITER*9)) failures=$fails exitcodes=$(print -r -- ${(kv)codes}) total=$(( (t1-t0)/1000 )) s"
echo "SOAK loop latency first 100 avg $((lat_first/ (ITER<100?ITER:100) )) ms, last 100 avg $((lat_last/ (ITER<100?ITER:100) )) ms; server rss start ${start_rss} KB end $(rss) KB"
echo "SOAK leftover routines: $("$BIN" routines list | tail -n +2 | wc -l | tr -d ' ')"
kill $(pgrep -P $$ tail) 2>/dev/null
wait $SERVER 2>/dev/null
rm -rf "$RICK_HOME"
