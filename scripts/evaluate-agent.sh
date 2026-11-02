#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
usage='Usage: ./scripts/evaluate-agent.sh [--regression|--local-model|--behavior|--desktop] [--repeat N]'
mode=${1:---regression}
repeat=1
if (( $# > 1 )); then
  [[ $# == 3 && $2 == --repeat && $3 == <1-> ]] || { print -u2 $usage; exit 2 }
  repeat=$3
fi
case "$mode" in
  --regression) ;;
  --local-model|--behavior)
    # --behavior runs only the real-model behavior suite (RICK_BEHAVIOR_MODELS=apple,gemma, RICK_BEHAVIOR_RUNS=5): the production prompt and tools, stub tool results.
    if [[ $mode == --behavior ]]; then export RICK_RUN_BEHAVIOR_TESTS=1; else export RICK_RUN_LOCAL_MODEL_TESTS=1; fi
    # Real MLX suites run against a scratch RICK_HOME whose models folder links to the installed weights, so ~/.rick is never written.
    models=${RICK_HOME:-$HOME/.rick}/models
    if [[ -n ${RICK_TEST_MODEL-} || -f $models/mlx-community--gemma-4-e2b-it-4bit/config.json ]]; then
      scratch=$(mktemp -d)
      trap 'rm -r "$scratch"' EXIT
      ln -s "$models" "$scratch/models"
      export RICK_HOME=$scratch
      [[ $mode == --local-model ]] && export RICK_RUN_MLX_TESTS=1
    fi
    ;;
  --desktop)
    ./scripts/prepare-desktop-fixture.sh
    export RICK_RUN_COMPUTER_TESTS=1 RICK_RUN_DESKTOP_TESTS=1 RICK_RUN_AGENT_DESKTOP_TESTS=1
    ;;
  *) print -u2 $usage; exit 2 ;;
esac
mkdir -p build/evaluation
started=$(date +%s)
outcome=0
logs=()
test_flags=()
[[ $mode == --local-model ]] && test_flags=(--no-parallel)
if [[ $mode == --behavior ]]; then test_flags=(--no-parallel --filter BehaviorTests); rm -f build/evaluation/behavior-report.json; fi
for i in {1..$repeat}; do
  logs+=(build/evaluation/tests-$i.log)
  swift test --package-path Packages/RickKit $test_flags > $logs[-1] 2>&1 || outcome=$?
done
cp $logs[-1] build/evaluation/tests.log
python3 scripts/evaluation-report.py "$mode" "$outcome" "$started" $logs
if [[ $mode == --behavior ]]; then
  grep -E '^(BEHAVIOR [a-z]+ |SKIP)' $logs[-1] || true
  print "details: build/evaluation/behavior-report.json"
fi
exit "$outcome"
