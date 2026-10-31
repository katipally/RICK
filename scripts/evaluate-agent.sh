#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
mode=${1:---regression}
case "$mode" in
  --regression) ;;
  --local-model) export RICK_RUN_LOCAL_MODEL_TESTS=1 ;;
  --desktop)
    ./scripts/prepare-desktop-fixture.sh
    export RICK_RUN_COMPUTER_TESTS=1 RICK_RUN_DESKTOP_TESTS=1 RICK_RUN_AGENT_DESKTOP_TESTS=1
    ;;
  *) print -u2 'Usage: ./scripts/evaluate-agent.sh [--regression|--local-model|--desktop]'; exit 2 ;;
esac
mkdir -p build/evaluation
started=$(date +%s)
outcome=0
swift test --package-path Packages/RickKit > build/evaluation/tests.log 2>&1 || outcome=$?
python3 scripts/evaluation-report.py "$mode" "$outcome" "$started"
exit "$outcome"
