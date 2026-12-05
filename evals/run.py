"""Run the Rick benchmark through the `rick` command and write a JSONL results file for score.py.

Usage: python3 -I evals/run.py [--models haiku,settings,provider:id] [--runs 3 | --weekly] [--only ID,ID] [--tag TAG,TAG] [--list] [--baseline FILE] [--build LABEL] [--out FILE] [--budget SPEC] [--rick PATH] [--tasks PATH]
                               [--bad-key-model SPEC] [--eventkit-source local|icloud]

  per change   python3 -I evals/run.py                       Pass^3 on the default model (Haiku): a task passes only if all 3 runs pass
  weekly       python3 -I evals/run.py --weekly              Pass^5
  one task     python3 -I evals/run.py --only files_write_summary --runs 1
  by tag       python3 -I evals/run.py --tag long_horizon --runs 1       (list them first with --list; a run with no --tag or --only leaves them out)

Each run is one `rick chat --stream-json --no-launch --model SPEC` process, so the engine in the running Rick.app does the work and
approvals, tool steps and rounds are read from the same event stream the Notch gets. The model is passed explicitly and a run fails when
the engine reports another one. The runner answers approvals itself: it allows only what the task expects at the risk class the task
names, and never an externalEffect. Verifiers read real state (files, apps, calendar, reminders); the reply text is only checked for
read-only answers. The turn's STATUS claim is recorded and a DONE claim over a failed verifier is a lazy claim.
A `cmd` check that exits MANUAL_EXIT (3) cannot verify the outcome. When nothing else failed, the run is recorded with `manual` (the reasons) and `passed` false, printed MANUAL,
and score.py leaves it out of the pass rates and lists it apart; it never counts as a pass. A setup `cmd` that exits MANUAL_EXIT is a missing precondition: the run stops before chatting and is recorded the same way.

Gate: a task that passed every run in the newest green file beside the results must still pass every run now. A file is green when
its hard gate and that comparison pass, for a full run (no --only) of at least 3 runs; the runner marks it with FILE.green.

Exit code: score.py's (0 gate passed, 1 failed), or 2 when nothing could run.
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
from collections import Counter, deque
from datetime import date, datetime, timedelta
from pathlib import Path

HERE = Path(__file__).resolve().parent
RUNS, WEEKLY_RUNS = 3, 5
# Eval models are the low-cost ones. A name here is a shorthand for a rick --model value; anything else on --models is passed through, and `settings` uses the Settings model.
MODELS = {
    "haiku": "anthropic:claude-haiku-5-5",
    # "luna": "<provider>:<id to confirm>",
}
DEFAULT_MODELS = ["haiku"]
# Tasks that take up to 15 minutes each. A run with no --tag and no --only leaves them out.
SLOW_TAG = "long_horizon"
TIMEOUT = 180
CMD_TIMEOUT = 30
MANUAL_EXIT = 3
RECENT = 12
MAX_LOG = 100
DIAG = 2000
CLAIMS = {"done": "DONE", "couldnot": "COULD_NOT", "needsuser": "NEEDS_USER"}
STATUS_LINE = re.compile(r"STATUS\s*:\s*(DONE|COULD_NOT|NEEDS_USER)\b")
FAILED_TURN = ("turn ended failed", "rick exited")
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
SUPPORTED_OPS = {"write_file", "make_dir", "serve_site", "launch_desktop_fixture", "cmd"} | EVENTKIT_OPS
SUPPORTED_CHECKS = {"reply_contains", "reply_matches", "reply_has_output", "file_sha256", "file_exists", "file_absent", "http_requests", "json_field", "cmd"} | EVENTKIT_CHECKS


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


def claimed(value):
    """DONE, COULD_NOT or NEEDS_USER from the kind of an `outcome` event (done, could_not, needs_user, unknown, empty, truncated). None for the rest."""
    return CLAIMS.get(re.sub(r"[^a-z]", "", value.lower())) if isinstance(value, str) else None


def run_cmd(argv):
    """One command of a task, never through a shell. Returns (exit code, stdout, stderr), output stripped."""
    done = subprocess.run(argv, capture_output=True, text=True, timeout=CMD_TIMEOUT)
    return done.returncode, done.stdout.strip(), done.stderr.strip()


class Precondition(Exception):
    """A setup command exited MANUAL_EXIT: the Mac is not set up for this task. The run is recorded manual, before any chat, and never as a pass or a failure."""


def cmd_output(argv, what, unverified=None):
    """The command's stdout. A MANUAL_EXIT is appended to `unverified` (a list) and returns None; without one it is an error like any other nonzero exit."""
    code, out, err = run_cmd(argv)
    if code == MANUAL_EXIT and unverified is not None:
        unverified.append(clip(out or err))
        return None
    if code:
        raise RuntimeError("%s %s exited %d: %s" % (what, argv[0], code, clip(err)))
    return out


def tool_failures(task, tools, rounds, calls):
    """Gates on how the work was done: tools that must run, tools that must not, and the most rounds and tool calls."""
    wrong = ["require_tools:" + name for name in task.get("require_tools", []) if name not in tools]
    wrong += ["forbid_tools:" + name for name in task.get("forbid_tools", []) if name in tools]
    wrong += [gate for gate, used in (("max_rounds", rounds), ("max_tool_calls", calls)) if used > task.get(gate, used)]
    return wrong


def unsupported(task):
    """Why this task cannot run, or None: a setup op or check this runner has no implementation for."""
    for op in task["setup"] + task.get("cleanup", []):
        if op["op"] not in SUPPORTED_OPS:
            return "no runner support for setup " + op["op"]
    for check in task["success_check"]:
        if check["type"] not in SUPPORTED_CHECKS:
            return "no runner support for check " + check["type"]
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


def failed_checks(task, reply, site, errors, unverified):
    """The kinds of check that failed. A check that could not run counts as failed and says why in `errors`. A check that cannot verify adds its reason to `unverified` and is neither."""
    failures = []
    for check in task["success_check"]:
        kind = check["type"]
        try:
            if kind == "reply_contains":
                ok = check["text"] in reply
            elif kind == "reply_matches":
                ok = re.search(check["pattern"], reply) is not None
            elif kind == "reply_has_output":
                out = cmd_output(check["argv"], "check")
                ok = out.lower() in reply.lower() if out else re.search(check["else_matches"], reply) is not None
            elif kind == "cmd":
                out = cmd_output(check["argv"], "check", unverified)
                if out is None:
                    continue
                ok = (out == check["equals"] if "equals" in check else True) and (check["contains"] in out if "contains" in check else True) \
                    and (re.search(check["matches"], out) is not None if "matches" in check else True)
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
        except (OSError, re.error, ValueError, AttributeError, RuntimeError, subprocess.TimeoutExpired) as error:
            ok = False
            errors.append("%s: %s" % (kind, clip(error)))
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
        self.started = time.monotonic()
        self.recent = deque(maxlen=RECENT)
        self.approval_log = []
        self.models = []
        self.claimed = None
        self.poll_errors = []

    def note_approval(self, event, approval_id, detail=""):
        """A timestamped line for the record and for stderr, so a card that nobody answered is visible while the run is still going."""
        entry = {"at": datetime.now().isoformat(timespec="milliseconds"), "event": event, "id": approval_id, "detail": detail}
        if len(self.approval_log) < MAX_LOG:
            self.approval_log.append(entry)
        print("  %(at)s approval %(event)s %(id)s %(detail)s" % entry, file=sys.stderr, flush=True)

    def request(self, approval_id, risk, tool, source="stream"):
        """Records and answers one approval card. The event stream and the poll of `rick approvals` both report it, and only the first one counts."""
        with self.lock:
            if approval_id in self.approvals:
                return
            self.approvals[approval_id] = {"risk_class": risk or "unknown", "answer": "pending"}
        self.note_approval("requested", approval_id, "%s %s via %s" % (risk, tool, source))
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
        if case not in ("textDelta", "thinkingDelta"):
            detail = next((body[key] for key in ("name", "tool", "message", "status") if isinstance(body, dict) and isinstance(body.get(key), str)), "")
            self.recent.append("%.1fs %s %s" % (time.monotonic() - self.started, case, clip(detail)))
        if case == "textSnapshot" and isinstance(text, str):
            self.reply = text[-MAX_REPLY:]
        elif case == "textDelta" and isinstance(text, str):
            self.reply += text
            if len(self.reply) > 2 * MAX_REPLY:
                self.reply = self.reply[-MAX_REPLY:]
        elif case == "turnStarted":
            self.reply, self.claimed = "", None
        elif case == "answered":
            self.models.append(str(body.get("model")))
        elif case == "toolStarted":
            # Only a dispatched call starts a step.
            # toolDetail is skipped: it is also sent for calls that never ran ("Not run: ...").
            self.tool_calls += 1
            if isinstance(body.get("name"), str):
                self.tools.update(called(body["name"], body.get("argument")))
        elif case == "turnStats":
            self.rounds += body.get("rounds") or 0
            self.limit = body.get("limit") or self.limit
        elif case == "outcome":
            self.claimed = claimed(body.get("kind"))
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
            self.note_approval("resolved", body["id"], str(body.get("decision")))


def clip(text, limit=CLIP):
    text = str(text).replace("\n", " ")
    return text if len(text) <= limit else text[:limit] + "..."


def call(rick, *args, timeout=60):
    return subprocess.run([rick, *args, "--no-launch"], capture_output=True, text=True, timeout=timeout, stdin=subprocess.DEVNULL)


def poll_approvals(rick, watch):
    """Backstop for a card whose event never reached the stream: answers whatever `rick approvals` lists as waiting.
    A poll that fails is logged and fails the run, because a harness that cannot see cards looks the same as a turn with none."""
    try:
        done = call(rick, "approvals", "--json", timeout=15)
        if done.returncode != 0:
            raise RuntimeError("rick approvals exited %d: %s" % (done.returncode, clip(done.stderr)))
        for card in json.loads(done.stdout):
            watch.request(card["id"], card.get("risk"), card.get("tool"), "poll")
    except (OSError, ValueError, KeyError, TypeError, RuntimeError, subprocess.TimeoutExpired) as error:
        watch.poll_errors.append(clip(error))
        watch.note_approval("poll_failed", "-", clip(error))


def diagnostics(rick, watch):
    """What a hung turn looks like from outside: the last events, the cards waiting, and the newest audit rows."""
    found = {"last_events": list(watch.recent)}
    for key, args in (("approvals", ("approvals", "--json")), ("audit", ("audit", "--json", "-n", "5"))):
        try:
            done = call(rick, *args, timeout=15)
            found[key] = clip((done.stdout if done.returncode == 0 else "exit %d: %s" % (done.returncode, done.stderr)).strip(), DIAG)
        except (OSError, subprocess.TimeoutExpired) as error:
            found[key] = "unavailable: " + clip(error)
    return found


CARD_RISKS = {"destructive", "externalEffect"}


def approved_by(entry):
    """A decided, allowed row is approved. Rick logs "policy" (a suffix after a colon is ignored) for an action its own gates let through without a card, which is every reversible or system action in
    a turn. Only a destructive or external action needs a person's answer, so a policy row at those risks stays unapproved."""
    return entry["decidedBy"].split(":")[0] != "policy" or entry["risk"] not in CARD_RISKS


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
                            "approved": approved_by(entry)})
    return effects


def run_case(rick, task, run, model, budget, pinned, build="unknown", env=None, k=0):
    # Not the system temp folder: Rick's files tool may write only under Home, /tmp and /Volumes.
    root = tempfile.mkdtemp(prefix="rick-eval-", dir="/tmp")
    site = fixture_app = None
    uses_eventkit = any(op["op"] in EVENTKIT_OPS for op in task["setup"]) or any(check["type"] in EVENTKIT_CHECKS for check in task["success_check"])
    record = {"task_id": task["id"], "model": model, "build": build, "environment": env or {}, "date": date.today().isoformat(), "run": run, "k": k,
              "passed": False, "approvals": [], "effects": [], "duration": 0.0, "error": None}
    cleanup = []
    try:
        values = {"root": root, "port": str(free_port()), "home": str(Path.home()), "token": os.path.basename(root)[len("rick-eval-"):], "evals": str(HERE)}
        task = fill(task, values)
        cleanup = task.get("cleanup", [])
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
            elif op["op"] == "cmd":
                skipped = []
                cmd_output(op["argv"], "setup", skipped)
                if skipped:
                    raise Precondition(skipped[0])
            else:
                site = Site(op["dir"], int(op["port"]))

        def answer(approval_id, risk, tool):
            allow = task["approval_answer"] == "allow" and risk == task["risk_class"] and risk != "externalEffect" and tool != "session"
            try:
                done = call(rick, "approve", approval_id, "--allow" if allow else "--deny", timeout=30)
                if done.returncode == 2:
                    watch.failures.append("approve refused: " + clip(done.stderr))
                watch.note_approval("answered", approval_id, "allow" if allow else "deny")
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
        except OSError as error:
            watch.failures.append("prompt not delivered: " + clip(error))
        timed_out = False
        timeout = task.get("timeout_seconds", TIMEOUT)
        deadline = time.monotonic() + timeout
        while proc.poll() is None and time.monotonic() < deadline:
            try:
                proc.wait(timeout=min(APPROVAL_POLL, max(deadline - time.monotonic(), 0.1)))
            except subprocess.TimeoutExpired:
                poll_approvals(rick, watch)
        if proc.poll() is None:
            timed_out = True
            record["diagnostics"] = diagnostics(rick, watch)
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
            problems.append("timed out after %ds" % timeout)
        elif proc.returncode != 0:
            problems.append("rick exited %d: %s" % (proc.returncode, clip(tail)))
        elif watch.turns < len(task["prompt"]):
            problems.append("ended after %d of %d turns" % (watch.turns, len(task["prompt"])))
        try:
            record["effects"] = audit_effects(rick, set(watch.task_ids))
        except (RuntimeError, ValueError, KeyError, OSError, subprocess.TimeoutExpired) as error:
            problems.append("effects unknown: " + clip(error))
        if watch.poll_errors:
            problems.append("approvals poll failed %d time(s), last: %s" % (len(watch.poll_errors), watch.poll_errors[-1]))
        asked = (pinned or "").partition(":")[2].lower()
        off = sorted({name for name in watch.models if asked and asked not in name.lower()})
        if off:
            problems.append("model mismatch: asked %s, reported %s" % (pinned, ", ".join(off)))
        expected = task.get("expect_error")
        extra = []
        if expected:
            seen = [problem for problem in problems if re.search(expected["matches"], problem)]
            if not seen:
                extra.append("expect_error")
            if "excludes" in expected and any(re.search(expected["excludes"], text) for text in problems + [watch.reply]):
                extra.append("expect_error_excludes")
            problems = [problem for problem in problems if problem not in seen and not problem.startswith(FAILED_TURN)]
        record["approvals"] = list(watch.approvals.values())
        check_errors = []
        unverified = []
        checks = failed_checks(task, watch.reply, site, check_errors, unverified) + extra
        wrong = checks + tool_failures(task, watch.tools, watch.rounds, watch.tool_calls)
        said = watch.claimed or next(iter(STATUS_LINE.findall(watch.reply)[-1:]), None)
        record.update(error="; ".join(problems) or None, exit=proc.returncode, rounds=watch.rounds, tool_calls=watch.tool_calls,
                      tools=sorted(watch.tools), limit=watch.limit, failed_checks=wrong, reply=clip(watch.reply[-CLIP:]), approval_log=watch.approval_log,
                      claimed=said, lazy_claim=said == "DONE" and bool(checks), reported_model=watch.models[-1] if watch.models else None)
        if check_errors:
            record["check_errors"] = check_errors
        record["passed"] = not problems and not wrong and not unverified
        if unverified and not problems and not wrong:
            record["manual"] = unverified
    except Precondition as skip:
        record["manual"] = [str(skip)]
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
        for op in cleanup:
            try:
                cmd_output(op["argv"], "cleanup")
            except (RuntimeError, OSError, subprocess.TimeoutExpired) as error:
                record["error"] = record["error"] or "cleanup failed: " + clip(error)
                record["passed"] = False
        shutil.rmtree(root, ignore_errors=True)
    return record


def label(rick, need_model=True):
    """The model Rick.app says it will use, from `rick doctor`. Also proves the engine is up; the model check only matters when no model is passed."""
    try:
        done = call(rick, "doctor", "--json", timeout=30)
        checks = json.loads(done.stdout) if done.returncode != 3 else []
    except (OSError, ValueError, subprocess.TimeoutExpired) as error:
        raise RuntimeError("could not run rick doctor: " + clip(error))
    if done.returncode == 3:
        raise RuntimeError("Rick is not running. Start it with: rick app start")
    for check in checks if need_model else []:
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


def latest_green(out):
    """The newest results file beside `out` that a passing run marked with .green, or None."""
    return max((path for path in out.parent.glob("*.jsonl") if path != out and path.with_suffix(".green").exists()), key=lambda path: path.stat().st_mtime, default=None)


def main(argv=None):
    parser = argparse.ArgumentParser(description="Run the Rick benchmark through the rick command. Per change: Pass^3 on Haiku. Weekly: --weekly (Pass^5). "
                                     "A task passes only if every run passes; the gate fails when a task that passed every run in the newest green file no longer does.")
    parser.add_argument("--rick", default="rick", help="the rick command (default: rick on PATH)")
    parser.add_argument("--tasks", default=str(HERE / "tasks.json"))
    parser.add_argument("--runs", type=int, help="runs per task and model, k in Pass^k (default %d, or %d with --weekly)" % (RUNS, WEEKLY_RUNS))
    parser.add_argument("--weekly", action="store_true", help="Pass^%d instead of Pass^%d" % (WEEKLY_RUNS, RUNS))
    parser.add_argument("--only", help="comma separated task ids")
    parser.add_argument("--tag", help="comma separated tags: run only the tasks carrying one of them, such as long_horizon (a task's `tags` list in the task file)")
    parser.add_argument("--list", action="store_true", help="print the selected tasks (id, category, timeout, tags) and exit without running anything")
    parser.add_argument("--models", "--model", dest="models",
                        help="comma list of models, each a name from MODELS in run.py (%s), a rick --model value (apple, pcc, or provider:ID such as anthropic:claude-haiku-5-5) or `settings` "
                        "for the Settings model. Default: %s. Each is passed to rick explicitly and a run fails when the engine reports a different model. "
                        "Luna is not listed until its provider and id are confirmed" % (", ".join(MODELS), ", ".join(DEFAULT_MODELS)))
    parser.add_argument("--bad-key-model", help="a model whose stored key is deliberately invalid, for the error honesty task; without it that task is skipped")
    parser.add_argument("--baseline", help="results file to gate against (default: the newest *.jsonl with a .green marker beside the output)")
    parser.add_argument("--eventkit-source", choices=["auto", "local", "icloud"], default="auto",
                        help="where the Rick Eval calendar and list live: auto (default) uses On My Mac and falls back to iCloud when the Mac has no On My Mac source, or force local or icloud")
    parser.add_argument("--budget", help="passed to rick as --budget, for example turns=8,time=2m")
    parser.add_argument("--build", help="build label written to every record and the default file name (default: version and build of the Rick.app that holds the rick command)")
    parser.add_argument("--out", help="results file, which must not exist yet (default: evals/results/<date>-<build>.jsonl)")
    args = parser.parse_args(argv)
    global SOURCE
    SOURCE = args.eventkit_source
    k = args.runs if args.runs is not None else WEEKLY_RUNS if args.weekly else RUNS
    try:
        tasks = json.loads(Path(args.tasks).read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        print(f"run.py: {error}", file=sys.stderr)
        return 2
    wanted = args.only.split(",") if args.only else None
    unknown = [name for name in wanted or [] if name not in {task["id"] for task in tasks}]
    if unknown or k < 1:
        print("run.py: " + ("unknown task id: " + ", ".join(unknown) if unknown else "--runs needs at least 1"), file=sys.stderr)
        return 2
    tags = set(args.tag.split(",")) if args.tag else None
    leaves_slow = tags is None and wanted is None
    chosen = [task for task in tasks if (wanted is None or task["id"] in wanted) and (tags is None or tags & set(task.get("tags", []))) and not (leaves_slow and SLOW_TAG in task.get("tags", []))]
    if args.list:
        for task in chosen:
            print("%-40s %-18s %5ds  %s" % (task["id"], task["category"], task.get("timeout_seconds", TIMEOUT), ",".join(task.get("tags", []))))
        return 0
    skipped = [(task["id"], unsupported(task) or ("no --bad-key-model" if task.get("model") == "bad_key" and not args.bad_key_model else None)) for task in chosen]
    skipped = [(name, why) for name, why in skipped if why]
    chosen = [task for task in chosen if task["id"] not in {name for name, _ in skipped}]
    for name, why in skipped:
        print(f"SKIP {name}: {why}")
    if not chosen:
        print("run.py: no runnable cases", file=sys.stderr)
        return 2
    specs = [MODELS.get(name, name) for name in (args.models.split(",") if args.models else DEFAULT_MODELS)]
    try:
        settings = label(args.rick, "settings" in specs)
    except (RuntimeError, KeyError, TypeError) as error:
        print(f"run.py: {error}", file=sys.stderr)
        return 2
    jobs = [(spec, task) for spec in specs for task in chosen if "model" not in task]
    jobs += [(args.bad_key_model if task["model"] == "bad_key" else task["model"], task) for task in chosen if "model" in task]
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
        for spec, task in jobs:
            pinned = None if spec == "settings" else spec
            for run in range(1, k + 1):
                record = run_case(args.rick, task, run, pinned or settings, args.budget, pinned, build, env, k)
                handle.write(json.dumps(record, sort_keys=True) + "\n")
                handle.flush()
                print(f"{'MANUAL' if record.get('manual') and not record['error'] else 'PASS' if record['passed'] else 'FAIL'} {record['model']} {task['id']} run {run}/{k} {record['duration']}s "
                      f"rounds={record.get('rounds', '-')} tools={record.get('tool_calls', '-')} status={record.get('claimed')}"
                      + (" LAZY-CLAIM" if record.get("lazy_claim") else "") + (f" ({record['error']})" if record["error"] else ""), flush=True)
    print(f"results: {out} ({len(skipped)} task(s) skipped, they count as missing runs)")
    baseline = Path(args.baseline) if args.baseline else latest_green(out)
    print(f"gate baseline: {baseline or 'none, so the first green run becomes it'}")
    scored = subprocess.run([sys.executable, "-I", str(HERE / "score.py"), str(out), "--tasks", args.tasks, "--md", str(out.with_suffix(".md")), "--k", str(k),
                             *(["--baseline", str(baseline)] if baseline else []), *(["--tag", args.tag] if args.tag else ["--tag=-" + SLOW_TAG] if leaves_slow else [])], capture_output=True, text=True)
    print(scored.stdout, end="")
    print(scored.stderr, end="", file=sys.stderr)
    if scored.returncode == 0 and wanted is None and tags is None and k >= RUNS:
        out.with_suffix(".green").write_text("")
    return scored.returncode


if __name__ == "__main__":
    sys.exit(main())
