#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
./scripts/configure-signing.sh >/dev/null
./scripts/prepare-desktop-fixture.sh
xcodegen generate
mkdir -p build/evaluation
result_file=$(mktemp /tmp/rick-background-result.XXXXXX)
trap 'rm -f "$result_file"' EXIT
outcome=0
xcodebuild -project Rick.xcodeproj -scheme Rick -configuration Debug \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath build/DerivedData -clonedSourcePackagesDirPath build/SourcePackages \
  CODE_SIGNING_ALLOWED=YES RICK_RUN_BACKGROUND_FIXTURE_TESTS=1 \
  RICK_BACKGROUND_EVALUATION_OUT="$result_file" \
  -test-timeouts-enabled YES -default-test-execution-time-allowance 45 \
  -maximum-test-execution-time-allowance 60 test \
  > build/evaluation/background-tests.log 2>&1 || outcome=$?
python3 - "$result_file" "$outcome" <<'PY'
import json,re,sys
from pathlib import Path
source=Path(sys.argv[1]); code=int(sys.argv[2])
log=Path('build/evaluation/background-tests.log').read_text(errors='replace')
try: result=json.loads(source.read_text())
except (ValueError,OSError): result={}
if code!=0:
    result['status']='failed'
elif not result:
    reasons=re.findall(r'Test skipped - (.*)',log)
    result={'status':'skipped' if 'Test skipped -' in log else 'unverified',
            'reason':reasons[0][:1000] if reasons else 'No completed background task evidence was produced. Inspect background-tests.log.'}
elif result.get('status')=='passed' and not (
    all(result.get(k) is True for k in ['text_matches','foreground_preserved','pointer_preserved'])
    and result.get('clicks')==1 and result.get('host_bundle_id')=='com.rick.app'
    and result.get('foreground_before_pid')==result.get('focus_sentinel_pid')
    and result.get('foreground_before_pid')!=result.get('target_pid')
    and result.get('state_pid')==result.get('target_pid')
    and isinstance(result.get('foreground_before_pid'),int) and result['foreground_before_pid']>0):
    result['status']='failed'
result['xcodebuild_exit_code']=code
result['test_log']='build/evaluation/background-tests.log'
Path('build/evaluation/background-fixture.json').write_text(json.dumps(result,indent=2)+'\n')
print(json.dumps(result,indent=2))
sys.exit(0 if result.get('status')=='passed' and code==0 else 1)
PY
