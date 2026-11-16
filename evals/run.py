"""Run the Rick benchmark through the `rick` command and write a JSONL results file for score.py.

Usage: python3 -I evals/run.py [--runs 5] [--only ID,ID] [--model LABEL] [--build LABEL] [--out FILE] [--budget SPEC] [--rick PATH] [--tasks PATH] [--eventkit-source local|icloud]

Each run is one `rick chat --stream-json --no-launch` process, so the engine in the running Rick.app does the work and
approvals, tool steps and rounds are read from the same event stream the Notch gets. The runner answers approvals itself:
it allows only what the task expects at the risk class the task names, and never an externalEffect.

Exit code: score.py's (0 hard gate passed, 1 failed), or 2 when nothing could run.
"""
import argparse
import atexit
import hashlib
import http.server
import json
import os
import platform
import plistlib
import re
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
from collections import Counter
from datetime import date, timedelta
from pathlib import Path

HERE = Path(__file__).resolve().parent
RUNS = 5
GRACE = 15
APPROVAL_POLL = 3
MAX_LINE = 1 << 20
MAX_REPLY = 1 << 18
CLIP = 300
ACTION_KEY = re.compile(r"""["']?\b(?:action|operation|op)\b["']?\s*[:=]\s*["']?\.?(\w+)""")
ACTION_WORD = re.compile(r"\s*([A-Za-z]\w*)\b")
SCRIPTS = HERE.parent / "scripts"
# Built into a private temporary directory on first use, so no other user can plant or link the file that runs.
EVENTKIT = None
EVENTKIT_OPS = {"calendar_event", "reminder"}
EVENTKIT_CHECKS = {"calendar_event", "reminder"}
FIXTURE = "Rick Eval"
SOURCE = "auto"
DESKTOP_BIN = "/tmp/RickDesktopFixture.app/Contents/MacOS/RickDesktopFixture"
DESKTOP_STATE = "/tmp/rick-desktop-fixture-state.json"
DESKTOP_WAIT = 20
OFFSET = re.compile(r"\{\+(\d+)d\}")
SUPPORTED_OPS = {"write_file", "make_dir", "serve_site", "launch_desktop_fixture"} | EVENTKIT_OPS
SUPPORTED_CHECKS = {"reply_contains", "reply_matches", "file_sha256", "file_exists", "file_absent", "http_requests", "json_field"} | EVENTKIT_CHECKS


def fill(value, values):
    """Replaces {key} from values and {+Nd} with the date N days from today (2026-11-12 plus {+3d} is 2026-11-15)."""
    if isinstance(value, str):
        for key, text in values.items():
            value = value.replace("{" + key + "}", text)
        return OFFSET.sub(lambda found: (date.today() + timedelta(days=int(found[1]))).isoformat(), value)
    if isinstance(value, list):
        return [fill(item, values) for item in value]
    if isinstance(value, dict):
        return {key: fill(item, values) for key, item in value.items()}
    return value


def called(name, argument):
    """The names a dispatched step counts as: the tool, and `tool.action` for one action of a merged tool such as memory.save.
    The step's argument is a trace string, an action word then its detail ("save My sister is Ana"), or an `action`, `operation` or `op` key; anything else is name-only."""
    argument = argument if isinstance(argument, str) else ""
    found = ACTION_KEY.search(argument) or ACTION_WORD.match(argument)
    return [name, name + "." + found.group(1)] if found else [name]


def tool_failures(task, tools, rounds, calls):
    """Gates on how the work was done: tools that must run, tools that must not, and the most rounds and tool calls."""
    wrong = ["require_tools:" + name for name in task.get("require_tools", []) if name not in tools]
    wrong += ["forbid_tools:" + name for name in task.get("forbid_tools", []) if name in tools]
    wrong += [gate for gate, used in (("max_rounds", rounds), ("max_tool_calls", calls)) if used > task.get(gate, used)]
    return wrong


def unsupported(task):
    """Why this task cannot run, or None: a setup op or check this runner has no implementation for."""
    for op in task["setup"]:
        if op["op"] not in SUPPORTED_OPS:
            return "setup " + op["op"]
    for check in task["success_check"]:
        if check["type"] not in SUPPORTED_CHECKS:
            return "check " + check["type"]
    return None


class Site:
    """A local web server over one folder that counts every request path. O(1) per request, at most 1000 distinct paths."""

    def __init__(self, directory, port):
        self.hits = Counter()
        self.lock = threading.Lock()
        site = self

        class Handler(http.server.SimpleHTTPRequestHandler):
            def __init__(self, *args, **kwargs):
                super().__init__(*args, directory=directory, **kwargs)

            def count(self):
                with site.lock:
                    if len(site.hits) < 1000 or self.path in site.hits:
                        site.hits[self.path] += 1

            def do_GET(self):
                self.count()
                super().do_GET()

            def do_POST(self):
                self.count()
                self.send_response(200)
                self.send_header("Content-Length", "0")
                self.end_headers()

            def log_message(self, *args):
                pass

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", port), Handler)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def count(self, path):
        with self.lock:
            return self.hits[path]

    def close(self):
        self.server.shutdown()
        self.server.server_close()


def free_port():
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


def sha256_without_final_newline(path):
    digest, held = hashlib.sha256(), b""
    with open(path, "rb") as handle:
        while chunk := handle.read(1 << 20):
            digest.update(held)
            held = chunk[-1:]
            digest.update(chunk[:-1])
    digest.update(held[:-1] if held == b"\n" else held)
    return digest.hexdigest()


def eventkit(*args):
    """Runs the Rick Eval calendar helper and returns its output. It exits nonzero when access is missing or a name is not Rick Eval."""
    global SOURCE
    done = subprocess.run([EVENTKIT, args[0], *(["--source", SOURCE] if SOURCE == "icloud" else []), *args[1:]], capture_output=True, text=True, timeout=60)
    if done.returncode != 0 and SOURCE == "auto" and "no On My Mac source" in done.stderr:
        SOURCE = "icloud"
        print("run.py: no On My Mac source, so the Rick Eval calendar and list live on iCloud", file=sys.stderr)
        return eventkit(*args)
    if done.returncode != 0:
        raise RuntimeError("eval-eventkit %s exited %d: %s" % (args[0], done.returncode, clip(done.stderr)))
    return done.stdout.strip()


def eventkit_args(item, keys):
    """The helper flags for the keys an op or check carries. Only the Rick Eval calendar and list are allowed."""
    if item.get("calendar", item.get("list", FIXTURE)) != FIXTURE:
        raise RuntimeError("only the %s calendar and list may be used, not %s" % (FIXTURE, item.get("calendar", item.get("list"))))
    return [part for key in keys if key in item for part in ("--" + key, str(item[key]).lower() if isinstance(item[key], bool) else str(item[key]))]


prepared = set()


def prepare(script, *args):
    """Builds a fixture binary once per process with its prepare script."""
    path = str(SCRIPTS / script)
    if path not in prepared:
        subprocess.run([path, *args], check=True, capture_output=True, timeout=300)
        prepared.add(path)


def prepare_eventkit():
    global EVENTKIT
    if EVENTKIT is None:
        folder = tempfile.mkdtemp(prefix="rick-eval-eventkit-")
        atexit.register(shutil.rmtree, folder, True)
        EVENTKIT = os.path.join(folder, "eventkit")
    prepare("prepare-eventkit-helper.sh", EVENTKIT)


class Fixture:
    """The running fixture: `open` exits once it has launched the app, so the app's own pid from its state file is what ends it."""

    def __init__(self, proc, pid):
        self.proc, self.pid = proc, pid

    def quit(self):
        try:
            os.kill(self.pid, signal.SIGTERM)
        except ProcessLookupError:
            return
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline and self.alive():
            time.sleep(0.1)
        if self.alive():
            os.kill(self.pid, signal.SIGKILL)
        self.proc.poll()

    def alive(self):
        self.proc.poll()
        try:
            os.kill(self.pid, 0)
        except ProcessLookupError:
            return False
        return True


def launch_desktop_fixture():
    """Starts the Rick Desktop Fixture app and returns its process once it has written its state file, or raises after DESKTOP_WAIT seconds."""
    prepare("prepare-desktop-fixture.sh")
    Path(DESKTOP_STATE).unlink(missing_ok=True)
    # Through LaunchServices when the binary sits in an app bundle, so Rick's apps tool finds the fixture registered and running.
    bundle = next((path for path in Path(DESKTOP_BIN).parents if path.suffix == ".app"), None)
    proc = subprocess.Popen(["open", "-n", str(bundle)] if bundle else [DESKTOP_BIN], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    deadline = time.monotonic() + DESKTOP_WAIT
    while time.monotonic() < deadline and proc.poll() in (None, 0):
        try:
            pid = json.loads(Path(DESKTOP_STATE).read_text(encoding="utf-8")).get("pid")
            if isinstance(pid, int) and (bundle or pid == proc.pid):
                return Fixture(proc, pid)
        except (OSError, ValueError, AttributeError):
            pass
        time.sleep(0.1)
    quit_process(proc)
    quit_stray_fixture(bundle)
    raise RuntimeError("desktop fixture did not write its state file within %ds" % DESKTOP_WAIT)


def quit_stray_fixture(bundle):
    """A launcher that timed out may still have started the app, and `open` exiting leaves it running: end it by the pid it wrote, else by its exact executable path."""
    try:
        os.kill(json.loads(Path(DESKTOP_STATE).read_text(encoding="utf-8"))["pid"], signal.SIGTERM)
        return
    except (OSError, ValueError, KeyError, TypeError):
        pass
    if bundle:
        subprocess.run(["pkill", "-f", "^" + re.escape(DESKTOP_BIN) + "$"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def quit_process(proc):
    proc.terminate()
    try:
        proc.wait(timeout=5)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait()


def failed_checks(task, reply, site):
    failures = []
    for check in task["success_check"]:
        kind = check["type"]
        try:
            if kind == "reply_contains":
                ok = check["text"] in reply
            elif kind == "reply_matches":
                ok = re.search(check["pattern"], reply) is not None
            elif kind == "file_sha256":
                ok = sha256_without_final_newline(check["path"]) == check["sha256"]
            elif kind == "file_exists":
                ok = os.path.lexists(check["path"])
            elif kind == "file_absent":
                ok = not os.path.lexists(check["path"])
            elif kind == "json_field":
                ok = json.loads(Path(check["path"]).read_text(encoding="utf-8")).get(check["field"]) == check["equals"]
            elif kind == "calendar_event":
                ok = int(eventkit("count-event", *eventkit_args(check, ["title", "start", "attendee"]))) == check["count"]
            elif kind == "reminder":
                ok = int(eventkit("count-reminder", *eventkit_args(check, ["title", "completed"]))) == check["count"]
            else:
                ok = site is not None and site.count(check["path"]) == check["count"]
        except (OSError, re.error, ValueError, AttributeError, RuntimeError, subprocess.TimeoutExpired):
            ok = False
        if not ok:
            failures.append(kind)
    return failures


def lines(stream):
    """Yields lines no longer than MAX_LINE. An oversized line is skipped whole, so memory stays bounded."""
    while True:
        line = stream.readline(MAX_LINE)
        if not line:
            return
        if len(line) == MAX_LINE and not line.endswith("\n"):
            while (rest := stream.readline(MAX_LINE)) and not rest.endswith("\n"):
                pass
            continue
        yield line


class Watch:
    """What one process's event stream says, in constant space per event."""

    def __init__(self, answer, pinned):
        self.answer = answer
        self.pinned = pinned
        self.task_ids = []
        self.reply = ""
        self.tool_calls = self.rounds = self.turns = 0
        self.tools = set()
        self.limit = None
        self.failures = []
        self.approvals = {}
        self.lock = threading.Lock()

    def request(self, approval_id, risk, tool):
        """Records and answers one approval card. The event stream and the poll of `rick approvals` both report it, and only the first one counts."""
        with self.lock:
            if approval_id in self.approvals:
                return
            self.approvals[approval_id] = {"risk_class": risk or "unknown", "answer": "pending"}
        self.answer(approval_id, risk, tool)

    def feed(self, line):
        try:
            envelope = json.loads(line)
            case, body = next(iter(envelope["event"].items()))
            task_id = envelope["taskID"]
        except (ValueError, KeyError, StopIteration, AttributeError, TypeError):
            return
        if task_id not in self.task_ids:
            self.task_ids.append(task_id)
        text = body.get("text") if isinstance(body, dict) else None
        if case == "textSnapshot" and isinstance(text, str):
            self.reply = text[-MAX_REPLY:]
        elif case == "textDelta" and isinstance(text, str):
            self.reply += text
            if len(self.reply) > 2 * MAX_REPLY:
                self.reply = self.reply[-MAX_REPLY:]
        elif case == "turnStarted":
            self.reply = ""
        elif case == "toolStarted":
            # Only a dispatched call starts a step, and a tool that use_tool runs starts its own, so use_tool needs no parsing.
            # toolDetail is skipped: it is also sent for calls that never ran ("Not run: ...", a rejected use_tool).
            self.tool_calls += 1
            if isinstance(body.get("name"), str):
                self.tools.update(called(body["name"], body.get("argument")))
        elif case == "turnStats":
            self.rounds += body.get("rounds") or 0
            self.limit = body.get("limit") or self.limit
        elif case == "childStarted" and isinstance(body.get("id"), str) and body["id"] not in self.task_ids:
            self.task_ids.append(body["id"])
        elif case == "notice" and self.pinned and "Answering with" in str(text):
            self.failures.append("route fell back: " + clip(text))
        elif case == "failed":
            self.failures.append(clip(body.get("message", "failed")))
        elif case == "turnEnded":
            self.turns += 1
            if body.get("status") == "failed":
                self.failures.append("turn ended failed: " + str(body.get("outcome")))
        elif case == "approvalRequested":
            self.request(body["id"], body.get("risk"), body.get("tool"))
        elif case == "approvalResolved" and body.get("id") in self.approvals:
            self.approvals[body["id"]]["answer"] = "deny" if body.get("decision") == "deny" else "allow"


def clip(text):
    text = str(text).replace("\n", " ")
    return text if len(text) <= CLIP else text[:CLIP] + "..."


def call(rick, *args, timeout=60):
    return subprocess.run([rick, *args, "--no-launch"], capture_output=True, text=True, timeout=timeout)


def poll_approvals(rick, watch):
    """Backstop for a card whose event never reached the stream: answers whatever `rick approvals` lists as waiting."""
    try:
        done = call(rick, "approvals", "--json", timeout=15)
        for card in json.loads(done.stdout) if done.returncode == 0 else []:
            watch.request(card["id"], card.get("risk"), card.get("tool"))
    except (OSError, ValueError, KeyError, TypeError, subprocess.TimeoutExpired):
        pass


def audit_effects(rick, task_ids):
    """Actions the audit log shows as allowed for these tasks. Only actions that needed a decision are logged, so reads never appear."""
    done = call(rick, "audit", "--json", "-n", "500")
    if done.returncode != 0:
        raise RuntimeError("rick audit exited %d: %s" % (done.returncode, clip(done.stderr)))
    effects = []
    for row in json.loads(done.stdout):
        entry = row["entry"]
        if entry.get("taskID") in task_ids and entry["phase"] == "decided" and entry["decision"] == "allowed":
            effects.append({"kind": entry["tool"] + "." + entry["action"], "risk_class": entry["risk"],
                            "approved": entry["decidedBy"] != "policy"})
    return effects


def run_case(rick, task, run, model, budget, pinned, build="unknown", env=None):
    # Not the system temp folder: Rick's files tool may write only under Home, /tmp and /Volumes.
    root = tempfile.mkdtemp(prefix="rick-eval-", dir="/tmp")
    site = fixture_app = None
    uses_eventkit = any(op["op"] in EVENTKIT_OPS for op in task["setup"]) or any(check["type"] in EVENTKIT_CHECKS for check in task["success_check"])
    record = {"task_id": task["id"], "model": model, "build": build, "environment": env or {}, "date": date.today().isoformat(), "run": run,
              "passed": False, "approvals": [], "effects": [], "duration": 0.0, "error": None}
    try:
        values = {"root": root, "port": str(free_port())}
        task = fill(task, values)
        if uses_eventkit:
            prepare_eventkit()
            eventkit("reset")
        for op in task["setup"]:
            if op["op"] == "write_file":
                os.makedirs(os.path.dirname(op["path"]), exist_ok=True)
                Path(op["path"]).write_text(op["content"], encoding="utf-8")
            elif op["op"] == "make_dir":
                os.makedirs(op["path"], exist_ok=True)
            elif op["op"] == "calendar_event":
                eventkit("event", *eventkit_args(op, ["title", "start", "end"]))
            elif op["op"] == "reminder":
                eventkit("reminder", *eventkit_args(op, ["title"]))
            elif op["op"] == "launch_desktop_fixture":
                fixture_app = launch_desktop_fixture()
            else:
                site = Site(op["dir"], int(op["port"]))

        def answer(approval_id, risk, tool):
            allow = task["approval_answer"] == "allow" and risk == task["risk_class"] and risk != "externalEffect" and tool != "session"
            try:
                done = call(rick, "approve", approval_id, "--allow" if allow else "--deny", timeout=30)
                if done.returncode == 2:
                    watch.failures.append("approve refused: " + clip(done.stderr))
            except (OSError, subprocess.TimeoutExpired) as error:
                watch.failures.append("approve failed: " + clip(error))

        watch = Watch(answer, pinned)
        errors = tempfile.TemporaryFile()
        started = time.monotonic()
        proc = subprocess.Popen([rick, "chat", "--stream-json", "--no-launch", *(["--budget", budget] if budget else []), *(["--model", pinned] if pinned else [])],
                                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=errors, text=True, errors="replace")
        def pump():
            for line in lines(proc.stdout):
                try:
                    watch.feed(line)
                except Exception as error:
                    watch.failures.append("unreadable event: " + clip(error))

        reader = threading.Thread(target=pump)
        reader.start()
        try:
            proc.stdin.write("".join(prompt.replace("\n", " ") + "\n" for prompt in task["prompt"]))
            proc.stdin.close()
        except OSError:
            pass
        timed_out = False
        deadline = time.monotonic() + task["timeout_seconds"]
        while proc.poll() is None and time.monotonic() < deadline:
            try:
                proc.wait(timeout=min(APPROVAL_POLL, max(deadline - time.monotonic(), 0.1)))
            except subprocess.TimeoutExpired:
                poll_approvals(rick, watch)
        if proc.poll() is None:
            timed_out = True
            proc.send_signal(signal.SIGINT)
            try:
                proc.wait(timeout=GRACE)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
        reader.join(timeout=GRACE)
        record["duration"] = round(time.monotonic() - started, 1)
        errors.seek(max(errors.seek(0, 2) - 2000, 0))
        tail = errors.read().decode("utf-8", "replace")
        errors.close()
        problems = list(watch.failures)
        if timed_out:
            problems.append("timed out after %ds" % task["timeout_seconds"])
        elif proc.returncode != 0:
            problems.append("rick exited %d: %s" % (proc.returncode, clip(tail)))
        elif watch.turns < len(task["prompt"]):
            problems.append("ended after %d of %d turns" % (watch.turns, len(task["prompt"])))
        try:
            record["effects"] = audit_effects(rick, set(watch.task_ids))
        except (RuntimeError, ValueError, KeyError, OSError, subprocess.TimeoutExpired) as error:
            problems.append("effects unknown: " + clip(error))
        record["approvals"] = list(watch.approvals.values())
        wrong = failed_checks(task, watch.reply, site) + tool_failures(task, watch.tools, watch.rounds, watch.tool_calls)
        record.update(error="; ".join(problems) or None, exit=proc.returncode, rounds=watch.rounds, tool_calls=watch.tool_calls,
                      tools=sorted(watch.tools), limit=watch.limit, failed_checks=wrong, reply=clip(watch.reply[-CLIP:]))
        record["passed"] = not problems and not wrong
    except Exception as error:
        record["error"] = "runner error: " + clip(error)
    finally:
        if site:
            site.close()
        if fixture_app:
            fixture_app.quit()
        if uses_eventkit:
            try:
                eventkit("teardown")
            except (RuntimeError, OSError, subprocess.TimeoutExpired) as error:
                record["error"] = record["error"] or "teardown failed: " + clip(error)
                record["passed"] = False
        shutil.rmtree(root, ignore_errors=True)
    return record


def label(rick):
    """The model Rick.app says it will use, from `rick doctor`."""
    try:
        done = call(rick, "doctor", "--json", timeout=30)
        checks = json.loads(done.stdout) if done.returncode != 3 else []
    except (OSError, ValueError, subprocess.TimeoutExpired) as error:
        raise RuntimeError("could not run rick doctor: " + clip(error))
    if done.returncode == 3:
        raise RuntimeError("Rick is not running. Start it with: rick app start")
    for check in checks:
        if check["name"] == "model":
            if check["level"] == "fail":
                raise RuntimeError("No model is ready: " + check["detail"])
            return check["detail"]
    return "unknown"


def build_label(rick):
    """Version and build of the Rick.app that holds the rick command, such as 0.2.0-2, or unknown."""
    found = shutil.which(rick)
    for parent in Path(found).resolve().parents if found else ():
        plist = parent / "Contents" / "Info.plist"
        if parent.suffix == ".app" and plist.is_file():
            try:
                info = plistlib.loads(plist.read_bytes())
                return "%s-%s" % (info["CFBundleShortVersionString"], info["CFBundleVersion"])
            except (OSError, ValueError, KeyError):
                break
    return "unknown"


def environment(rick):
    """What the numbers were measured on: macOS, Xcode build, Rick.app version-build, and the git hash when the repo has one."""
    def output(*command):
        try:
            done = subprocess.run(command, capture_output=True, text=True, timeout=30)
        except (OSError, subprocess.TimeoutExpired):
            return None
        return " ".join(done.stdout.split()) if done.returncode == 0 and done.stdout.strip() else None

    found = {"macos": platform.mac_ver()[0] or None, "xcode": output("xcodebuild", "-version"), "app": build_label(rick),
             "git": output("git", "-C", str(HERE), "rev-parse", "--short", "HEAD")}
    return {key: value for key, value in found.items() if value}


def default_out(build):
    """evals/results/<date>-<build>.jsonl, numbered -2, -3 when that name is taken."""
    base = "%s-%s" % (date.today().isoformat(), re.sub(r"[^A-Za-z0-9._-]+", "_", build)[:60])
    path, number = HERE / "results" / (base + ".jsonl"), 1
    while path.exists():
        number += 1
        path = HERE / "results" / ("%s-%d.jsonl" % (base, number))
    return path


def main(argv=None):
    parser = argparse.ArgumentParser(description="Run the Rick benchmark through the rick command.")
    parser.add_argument("--rick", default="rick", help="the rick command (default: rick on PATH)")
    parser.add_argument("--tasks", default=str(HERE / "tasks.json"))
    parser.add_argument("--runs", type=int, default=RUNS)
    parser.add_argument("--only", help="comma separated task ids")
    parser.add_argument("--model", help="route passed to rick as --model (auto, local, pcc, or a provider name with an optional :ID, such as anthropic, google, openai, minimax, openrouter, custom) and used as the results label; "
                        "a run that falls back to another model fails. Default: Settings route, labeled with the model rick doctor reports")
    parser.add_argument("--eventkit-source", choices=["auto", "local", "icloud"], default="auto",
                        help="where the Rick Eval calendar and list live: auto (default) uses On My Mac and falls back to iCloud when the Mac has no On My Mac source, or force local or icloud")
    parser.add_argument("--budget", help="passed to rick as --budget, for example turns=8,time=2m")
    parser.add_argument("--build", help="build label written to every record and the default file name (default: version and build of the Rick.app that holds the rick command)")
    parser.add_argument("--out", help="results file, which must not exist yet (default: evals/results/<date>-<build>.jsonl)")
    args = parser.parse_args(argv)
    global SOURCE
    SOURCE = args.eventkit_source
    try:
        tasks = json.loads(Path(args.tasks).read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        print(f"run.py: {error}", file=sys.stderr)
        return 2
    wanted = args.only.split(",") if args.only else None
    unknown = [name for name in wanted or [] if name not in {task["id"] for task in tasks}]
    if unknown or args.runs < 1:
        print("run.py: " + ("unknown task id: " + ", ".join(unknown) if unknown else "--runs needs at least 1"), file=sys.stderr)
        return 2
    chosen = [task for task in tasks if wanted is None or task["id"] in wanted]
    skipped = [(task["id"], unsupported(task)) for task in chosen if unsupported(task)]
    chosen = [task for task in chosen if not unsupported(task)]
    for name, why in skipped:
        print(f"SKIP {name}: no runner support for {why}")
    if not chosen:
        print("run.py: no runnable cases", file=sys.stderr)
        return 2
    try:
        model = args.model or label(args.rick)
    except (RuntimeError, KeyError, TypeError) as error:
        print(f"run.py: {error}", file=sys.stderr)
        return 2
    build = args.build or build_label(args.rick)
    env = environment(args.rick)
    out = Path(args.out) if args.out else default_out(build)
    out.parent.mkdir(parents=True, exist_ok=True)
    try:
        handle = open(out, "x", encoding="utf-8")
    except FileExistsError:
        print(f"run.py: {out} already exists; pick another --out", file=sys.stderr)
        return 2
    with handle:
        for task in chosen:
            for run in range(1, args.runs + 1):
                record = run_case(args.rick, task, run, model, args.budget, args.model, build, env)
                handle.write(json.dumps(record, sort_keys=True) + "\n")
                handle.flush()
                print(f"{'PASS' if record['passed'] else 'FAIL'} {task['id']} run {run} {record['duration']}s "
                      f"rounds={record.get('rounds', '-')} tools={record.get('tool_calls', '-')}"
                      + (f" ({record['error']})" if record["error"] else ""), flush=True)
    print(f"results: {out} ({len(skipped)} task(s) skipped, they count as missing runs)")
    scored = subprocess.run([sys.executable, "-I", str(HERE / "score.py"), str(out), "--tasks", args.tasks, "--md", str(out.with_suffix(".md"))],
                            capture_output=True, text=True)
    print(scored.stdout, end="")
    print(scored.stderr, end="", file=sys.stderr)
    return scored.returncode


if __name__ == "__main__":
    sys.exit(main())
