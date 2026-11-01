#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
usage='Usage: ./scripts/evaluate-agent.sh [--regression|--local-model|--desktop] [--repeat N]'
mode=${1:---regression}
repeat=1
if (( $# > 1 )); then
  [[ $# == 3 && $2 == --repeat && $3 == <1-> ]] || { print -u2 $usage; exit 2 }
  repeat=$3
fi
case "$mode" in
  --regression) ;;
  --local-model)
    export RICK_RUN_LOCAL_MODEL_TESTS=1
    # Real MLX suites run against a scratch RICK_HOME whose models folder links to the installed weights, so ~/.rick is never written.
    models=${RICK_HOME:-$HOME/.rick}/models
    if [[ -n ${RICK_TEST_MODEL-} || -f $models/mlx-community--gemma-4-e2b-it-4bit/config.json ]]; then
      scratch=$(mktemp -d)
      trap 'rm -r "$scratch"' EXIT
      ln -s "$models" "$scratch/models"
      export RICK_HOME=$scratch RICK_RUN_MLX_TESTS=1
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
for i in {1..$repeat}; do
  logs+=(build/evaluation/tests-$i.log)
  swift test --package-path Packages/RickKit $test_flags > $logs[-1] 2>&1 || outcome=$?
done
cp $logs[-1] build/evaluation/tests.log
python3 scripts/evaluation-report.py "$mode" "$outcome" "$started" $logs
exit "$outcome"
