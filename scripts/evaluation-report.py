"""Report reproducible test evidence without treating mock coverage as real task success."""
import hashlib
import json
import platform
from pathlib import Path
import re
import sys
import time

root = Path(__file__).resolve().parent.parent
mode, code, started = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
log = (root / "build/evaluation/tests.log").read_text(errors="replace")
runs = [dict(tests=int(n), status=status, seconds=float(seconds)) for n, status, seconds in
        re.findall(r"Test run with (\d+) tests.*?\b(passed|failed) after ([\d.]+) seconds", log)]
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
    "test_runs": runs, "tests_reported": sum(r["tests"] for r in runs),
    "passed": code == 0 and bool(runs) and all(r["status"] == "passed" for r in runs),
    "live_background_app_tasks": "not_run",
    "live_foreground_fixture": "requested; inspect test log for permission failures" if mode == "--desktop" else "not_run",
    "real_local_inference": "requested; inspect test log for availability" if mode == "--local-model" else "not_run",
    "limitations": ["Regression counts are not a real-world task-completion rate.",
                    "The desktop mode exercises disposable foreground fixtures, not CUA background certification.",
                    "Skipped opt-in tests are not evidence that their capabilities work."],
}
target = root / "build/evaluation/report.json"
target.write_text(json.dumps(report, indent=2) + "\n")
print(json.dumps(report, indent=2))
