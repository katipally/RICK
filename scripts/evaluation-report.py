"""Report reproducible test evidence without treating mock coverage as real task success."""
import hashlib
import json
import platform
from collections import Counter
from pathlib import Path
import os
import re
import sys
import time

root = Path(__file__).resolve().parent.parent
mode, code, started, *logs = sys.argv[1:]
code, started = int(code), int(started)
logs = logs or [str(root / "build/evaluation/tests.log")]
owner = {name: p.relative_to(root / "Packages/RickKit/Tests").parts[0] for p in (root / "Packages/RickKit/Tests").rglob("*.swift")
         for name in re.findall(r"func (\w+)\(", p.read_text())}

def summarize(log):
    """Swift Testing runs (one per test target, in no fixed order) plus XCTest executions and failed test names."""
    runs = []
    for part in log.split("Test run started.")[1:]:
        done = re.search(r"Test run with (\d+) tests.*?\b(passed|failed) after ([\d.]+) seconds", part)
        if not done: continue
        target = Counter(owner[n] for n in re.findall(r"Test (\w+)\(.*?\) started", part) if n in owner).most_common(1)
        runs.append(dict(tests=int(done[1]), status=done[2], seconds=float(done[3]), target=target[0][0] if target else "unknown",
                         skipped=re.findall(r"(?:Test|Suite) (\S.*?) skipped\.", part),
                         failed=sorted(set(re.findall(r"Test (?!run with )(\S.*?) failed after", part)))))
    xctest = sum(map(int, re.findall(r"Test Suite 'All tests' (?:passed|failed) at [^\n]*\n\s*Executed (\d+) tests", log)))
    failed = sorted({n for r in runs for n in r["failed"]} | set(re.findall(r"Test Case '(.+?)' failed", log)))
    return runs, xctest, failed

summaries = [summarize(Path(path).read_text(errors="replace")) for path in logs]
runs, xctest, failed = summaries[-1]
flaky = Counter(n for _, _, names in summaries for n in names)
benchmarks = {tag.lower(): json.loads(body) for tag, body in
              re.findall(r"^(PROMPT_CACHE_BENCHMARK|MODEL_BENCHMARK)\b[^{\n]*(\{.*\})$", Path(logs[-1]).read_text(errors="replace"), re.M)}
sources = sorted(p for folder in ["App", "AppTests", "Packages/RickKit/Sources", "Packages/RickKit/Tests", "scripts", "Config"]
                 for p in (root / folder).rglob("*") if p.is_file() and p.suffix in {".swift", ".sh", ".py", ".xcconfig"})
sources += [root / "Packages/RickKit/Package.swift", root / "project.yml",
            root / "Packages/RickKit/Package.resolved",
            root / "Rick.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"]
sources += [p for p in [root / "Vendor/CUADriver/source-lock.sha256", root / "Vendor/CUADriver/cua-driver"] if p.is_file()]
digest = hashlib.sha256()
for source in sources:
    digest.update(str(source.relative_to(root)).encode() + b"\0" + source.read_bytes() + b"\0")
report = {
    "schema": 1, "source_sha256": digest.hexdigest(), "platform": platform.platform(),
    "mode": mode.removeprefix("--"), "exit_code": code, "elapsed_seconds": int(time.time()) - started,
    "test_runs": runs, "xctest_tests": xctest, "tests_reported": sum(r["tests"] for r in runs) + xctest, "failed_tests": failed,
    "passed": code == 0 and bool(runs) and all(r["status"] == "passed" for r in runs),
    "repeat": {"iterations": len(logs), "passed": sum(bool(r) and not f and all(x["status"] == "passed" for x in r) for r, _, f in summaries),
               "failed_tests": dict(flaky), "tests_reported": [sum(x["tests"] for x in r) + c for r, c, _ in summaries]},
    "live_background_app_tasks": "not_run",
    "live_foreground_fixture": "requested; inspect test log for permission failures" if mode == "--desktop" else "not_run",
    "real_local_inference": ("ran" if benchmarks else "requested; inspect test log for availability") if os.environ.get("RICK_RUN_MLX_TESTS") == "1"
                            else "not_run: no installed MLX model" if mode == "--local-model" else "not_run",
    "local_model": benchmarks,
    "limitations": ["Regression counts are not a real-world task-completion rate.",
                    "The desktop mode exercises disposable foreground fixtures, not CUA background certification.",
                    "Skipped opt-in tests are not evidence that their capabilities work."],
}
target = root / "build/evaluation/report.json"
target.write_text(json.dumps(report, indent=2) + "\n")
print(json.dumps(report, indent=2))
