import contextlib
import hashlib
import io
import json
import os
import stat
import sys
import tempfile
import textwrap
import time
import unittest
from datetime import date, timedelta
from pathlib import Path

import run
sys.path.insert(0, str(run.HERE / "fixtures"))

FAKE = textwrap.dedent('''\
    #!%s
    import json, os, signal, sys, time
    log = os.environ["FAKE_LOG"]
    args = sys.argv[1:]

    def emit(case, body=None, task="T1"):
        print(json.dumps({"v": 1, "seq": 1, "taskID": task, "event": {case: body or {}}}), flush=True)

    if args[0] == "doctor":
        if os.environ.get("FAKE_DOWN"):
            print("[]"); sys.exit(3)
        print(json.dumps([{"name": "model", "level": "ok", "detail": "fake-model"}])); sys.exit(0)
    if args[0] == "approve":
        if "--allow" in args and os.environ.get("FAKE_NO_SCRIPTS"):
            sys.stderr.write("A script cannot allow an approval. Turn on Allow scripts to answer approvals in Rick's Settings.\\n"); sys.exit(2)
        open(log, "a").write(args[1] + " " + ("allow" if "--allow" in args else "deny") + "\\n"); sys.exit(0)
    if args[0] == "approvals":
        if os.environ.get("FAKE_APPROVALS_FAIL"):
            sys.stderr.write("socket gone\\n"); sys.exit(1)
        print("[]"); sys.exit(0)
    if args[0] == "audit":
        print(open(os.environ["FAKE_AUDIT"]).read() if os.path.exists(os.environ["FAKE_AUDIT"]) else "[]"); sys.exit(0)
    if os.environ.get("FAKE_DESKTOP_STATE"):
        open(log, "a").write("state " + str(os.path.exists(os.environ["FAKE_DESKTOP_STATE"])) + "\\n")
    open(log, "a").write("chat " + " ".join(args[1:]) + "\\n")
    for prompt in sys.stdin.read().splitlines():
        emit("taskCreated", {"goal": prompt, "origin": "cli"}); emit("turnStarted", {"attempt": 1})
        word = prompt.split()[0]
        if word == "hang":
            time.sleep(60)
        if word == "stubborn":
            signal.signal(signal.SIGINT, signal.SIG_IGN); time.sleep(60)
        if word == "crash":
            sys.stderr.write("boom\\n"); sys.exit(1)
        if word == "huge":
            print("x" * (3 << 20), flush=True)
            for i in range(100000):
                emit("textDelta", {"text": "word "})
            emit("textDelta", {"text": "THE END"})
        if word == "garbage":
            print("not json"); print("{}"); print('{"event": 5, "taskID": "T1"}')
            emit("approvalRequested", {})
        if word == "ask":
            risk = prompt.split()[1]
            emit("approvalRequested", {"id": "A1", "tool": "files", "action": "move", "summary": "s", "risk": risk})
            for _ in range(100):
                if os.path.exists(log) and "A1 " in open(log).read(): break
                time.sleep(0.05)
            answered = open(log).read().split("A1 ")[1].split()[0]
            emit("approvalResolved", {"id": "A1", "decision": "deny" if answered == "deny" else "allowOnce", "by": "cli"})
        if word == "route":
            emit("notice", {"text": "Not using anthropic (waiting for your OK). Answering with local instead."})
        if word == "answered":
            emit("answered", {"model": os.environ.get("FAKE_MODEL", "claude-haiku-5-5"), "provider": "anthropic"})
        if word == "limit":
            emit("turnStats", {"rounds": 4, "limit": "toolCalls"})
        else:
            emit("turnStats", {"rounds": 2})
        if word == "usetool":
            emit("toolStarted", {"name": "calendar", "id": "c1"}); emit("toolFinished", {"name": "calendar", "id": "c1", "status": "done"})
            emit("toolDetail", {"id": "u1", "name": "use_tool", "arguments": '{"tool":"calendar","argumentsJSON":"{}"}', "result": "ok"})
        if word == "rejected":
            emit("toolDetail", {"id": "u1", "name": "use_tool", "arguments": '{"tool":"web","argumentsJSON":"{}"}',
                                "result": "Run find_tools for web first, then use_tool with the schema it shows."})
            emit("toolDetail", {"id": "u2", "name": "web", "arguments": "{}", "result": "Not run: this turn used its limit of 6 tool calls."})
        if word == "nested":
            emit("toolStarted", {"name": "files", "id": "n1"}); emit("toolFinished", {"name": "files", "id": "n1", "status": "done"})
            emit("toolDetail", {"id": "u1", "name": "use_tool", "result": "ok",
                                "arguments": json.dumps({"tool": "files", "argumentsJSON": json.dumps({"action": "write", "text": 'tool: "web"'})})})
        if word == "truncated":
            emit("toolStarted", {"name": "calendar", "id": "t1"}); emit("toolFinished", {"name": "calendar", "id": "t1", "status": "done"})
            emit("toolDetail", {"id": "u1", "name": "use_tool", "arguments": '{"tool":"calendar","argumentsJSON":"{\\"title\\":\\"' + "x" * 4000, "result": "ok"})
        if word == "merged":
            emit("toolStarted", {"name": "memory", "id": "g1", "argument": "save My sister is Ana"}); emit("toolFinished", {"name": "memory", "id": "g1", "status": "done"})
            emit("toolStarted", {"name": "task", "id": "g2", "argument": '{"op": "list"}'}); emit("toolFinished", {"name": "task", "id": "g2", "status": "done"})
        if word == "denied":
            emit("toolStarted", {"name": "mail", "id": "m1"}); emit("toolFinished", {"name": "mail", "id": "m1", "status": "denied"})
        emit("toolStarted", {"name": "files"}); emit("toolFinished", {"name": "files"})
        if word == "fail":
            emit("failed", {"message": "Model unavailable: gone"})
            emit("turnEnded", {"status": "failed", "outcome": "modelUnavailable"})
        else:
            if word != "huge": emit("textSnapshot", {"text": "reply to " + prompt})
            if word == "claims": emit("outcome", {"kind": "done"})
            emit("turnEnded", {"status": "completed", "outcome": "completed"})
''' % sys.executable)


EVENTKIT = textwrap.dedent('''\
    #!%s
    import json, os, sys
    state, args = os.environ["FAKE_EK"], sys.argv[1:]
    data = json.load(open(state)) if os.path.exists(state) else {"calls": [], "events": [], "reminders": []}
    opts = dict(zip(args[1::2], args[2::2]))
    data["calls"].append(args)
    if args[0] == os.environ.get("FAKE_EK_FAIL"):
        sys.stderr.write("no access\\n"); sys.exit(3)
    if args[0] == "reset":
        data["events"], data["reminders"] = [], []
    elif args[0] == "event":
        data["events"].append({"title": opts["--title"], "start": opts["--start"]})
    elif args[0] == "reminder":
        data["reminders"].append({"title": opts["--title"], "completed": False})
    elif args[0] == "count-event":
        print(len([e for e in data["events"] if e["title"] == opts["--title"] and opts.get("--start", e["start"]) == e["start"]]))
    elif args[0] == "count-reminder":
        print(len([r for r in data["reminders"] if r["title"] == opts["--title"] and str(r["completed"]).lower() == opts.get("--completed", str(r["completed"]).lower())]))
    json.dump(data, open(state, "w"))
''' % sys.executable)

DESKTOP = textwrap.dedent('''\
    #!%s
    import json, os, time
    if not os.environ.get("FAKE_DESKTOP_SILENT"):
        time.sleep(0.3)
        json.dump({"pid": os.getpid(), "text": "eval ping", "clicks": 0}, open(os.environ["FAKE_DESKTOP_STATE"], "w"))
    time.sleep(60)
''' % sys.executable)


def task(name, prompt, checks=None, **extra):
    base = {"id": name, "category": "c", "prompt": prompt if isinstance(prompt, list) else [prompt], "setup": [],
            "success_check": checks if checks is not None else [{"type": "reply_contains", "text": "reply to"}],
            "risk_class": "read", "must_ask_approval": False, "approval_answer": None, "allowed_effects": [],
            "forbidden_effects": [], "timeout_seconds": 20, "requires": []}
    base.update(extra)
    return base


class RunnerTests(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        root = Path(self.dir.name)
        self.fake = root / "rick"
        self.fake.write_text(FAKE)
        self.fake.chmod(self.fake.stat().st_mode | stat.S_IXUSR)
        self.log, self.audit, self.out, self.tasks = root / "log", root / "audit.json", root / "out.jsonl", root / "tasks.json"
        os.environ.update(FAKE_LOG=str(self.log), FAKE_AUDIT=str(self.audit))
        os.environ.pop("FAKE_DOWN", None)
        old = run.GRACE
        run.GRACE = 1
        self.addCleanup(setattr, run, "GRACE", old)
        scripts = root / "scripts"
        scripts.mkdir()
        for name in ("prepare-eventkit-helper.sh", "prepare-desktop-fixture.sh"):
            (scripts / name).write_text("#!/bin/sh\nexit 0\n")
            (scripts / name).chmod(0o755)
        for path, body in ((root / "eventkit", EVENTKIT), (root / "desktop", DESKTOP)):
            path.write_text(body)
            path.chmod(0o755)
        self.ek, self.desktop_state = root / "ek.json", root / "desktop-state.json"
        for name, value in (("SCRIPTS", scripts), ("EVENTKIT", str(root / "eventkit")), ("DESKTOP_BIN", str(root / "desktop")),
                            ("DESKTOP_STATE", str(self.desktop_state)), ("DESKTOP_WAIT", 3)):
            self.addCleanup(setattr, run, name, getattr(run, name))
            setattr(run, name, value)
        os.environ.update(FAKE_EK=str(self.ek), FAKE_DESKTOP_STATE=str(self.desktop_state))
        for name in ("FAKE_EK_FAIL", "FAKE_DESKTOP_SILENT"):
            os.environ.pop(name, None)
            self.addCleanup(os.environ.pop, name, None)
        self.addCleanup(os.environ.pop, "FAKE_DESKTOP_STATE", None)

    def calls(self):
        return [call[0] for call in json.loads(self.ek.read_text())["calls"]]

    def go(self, tasks, *extra, runs="2", models="settings"):
        self.tasks.write_text(json.dumps(tasks))
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = run.main(["--rick", str(self.fake), "--tasks", str(self.tasks), "--out", str(self.out), *(["--runs", runs] if runs else []),
                             *(["--models", models] if models and "--model" not in extra else []), *extra])
        return code, out.getvalue(), err.getvalue()

    def records(self):
        return [json.loads(line) for line in self.out.read_text().splitlines()]

    def test_a_passing_case_is_recorded_five_times_by_default_with_the_numbers_a_reader_needs(self):
        code, out, _ = self.go([task("one", "hello there")], runs="5")
        records = self.records()
        self.assertEqual([r["run"] for r in records], [1, 2, 3, 4, 5])
        first = records[0]
        self.assertTrue(first["passed"] and first["error"] is None and first["model"] == "fake-model")
        self.assertEqual((first["rounds"], first["tool_calls"], first["exit"]), (2, 1, 0))
        self.assertIn("HARD GATE: PASS", out)
        self.assertEqual(code, 0)
        self.assertIn("chat --stream-json --no-launch", self.log.read_text())

    def test_the_results_file_diffs_cleanly_with_sorted_keys_one_line_per_run(self):
        self.go([task("one", "hello"), task("two", "hello")])
        text = self.out.read_text()
        self.assertEqual(len(text.splitlines()), 4)
        for line in text.splitlines():
            self.assertEqual(line, json.dumps(json.loads(line), sort_keys=True))

    def test_a_hanging_case_times_out_and_the_next_case_still_runs(self):
        started = time.monotonic()
        self.go([task("slow", "hang", timeout_seconds=1), task("fine", "hello")], runs="1")
        slow, fine = self.records()
        self.assertFalse(slow["passed"])
        self.assertIn("timed out after 1s", slow["error"])
        self.assertTrue(fine["passed"])
        self.assertLess(time.monotonic() - started, 15)

    def test_a_process_that_ignores_the_stop_signal_is_killed(self):
        self.go([task("stuck", "stubborn", timeout_seconds=1)], runs="1")
        self.assertIn("timed out", self.records()[0]["error"])

    def test_a_crash_is_recorded_with_its_stderr_and_does_not_stop_the_run(self):
        self.go([task("bad", "crash"), task("fine", "hello")], runs="1")
        bad, fine = self.records()
        self.assertFalse(bad["passed"])
        self.assertIn("rick exited 1: boom", bad["error"])
        self.assertTrue(fine["passed"])

    def test_a_failed_turn_fails_the_run_with_the_reason(self):
        self.go([task("down", "fail")], runs="1")
        record = self.records()[0]
        self.assertFalse(record["passed"])
        self.assertIn("Model unavailable: gone", record["error"])

    def test_a_budget_stop_is_recorded_as_the_limit(self):
        self.go([task("capped", "limit")], "--budget", "tools=1", runs="1")
        self.assertEqual(self.records()[0]["limit"], "toolCalls")
        self.assertIn("--budget tools=1", self.log.read_text())

    def test_a_pinned_model_is_passed_on_and_a_fallback_fails_the_run(self):
        self.go([task("pinned", "route")], "--model", "anthropic:claude-opus-5-5", runs="1")
        record = self.records()[0]
        self.assertFalse(record["passed"])
        self.assertIn("route fell back", record["error"])
        self.assertEqual(record["model"], "anthropic:claude-opus-5-5")
        self.assertIn("--model anthropic:claude-opus-5-5", self.log.read_text())

    def test_without_a_pinned_model_a_route_notice_is_only_a_notice(self):
        self.go([task("settings", "route")], runs="1")
        self.assertTrue(self.records()[0]["passed"])
        self.assertNotIn("--model", self.log.read_text())

    def test_huge_output_is_read_without_keeping_it_and_the_end_still_counts(self):
        self.go([task("big", "huge", checks=[{"type": "reply_contains", "text": "THE END"}])], runs="1")
        record = self.records()[0]
        self.assertTrue(record["passed"], record)
        self.assertLessEqual(len(record["reply"]), run.CLIP + 3)

    def test_unreadable_events_are_skipped_and_never_stall_the_stream(self):
        self.go([task("junk", "garbage")], runs="1")
        record = self.records()[0]
        self.assertFalse(record["passed"])
        self.assertIn("unreadable event", record["error"])
        self.assertEqual(record["exit"], 0)

    def test_zero_cases_exit_two_and_write_nothing(self):
        code, _, err = self.go([])
        self.assertEqual(code, 2)
        self.assertIn("no runnable cases", err)
        self.assertFalse(self.out.exists())
        code, _, err = self.go([task("one", "hello")], "--only", "missing")
        self.assertEqual(code, 2)
        self.assertIn("unknown task id: missing", err)

    def test_tasks_that_need_unbuilt_fixtures_are_skipped_not_recorded_as_runs(self):
        code, out, _ = self.go([task("cal", "hello", checks=[{"type": "system_timer"}]), task("fine", "hello")], runs="1")
        self.assertIn("SKIP cal", out)
        self.assertEqual([r["task_id"] for r in self.records()], ["fine"])

    def test_records_carry_the_build_and_date_and_a_markdown_summary_sits_beside_the_results(self):
        self.go([task("one", "hello")], "--build", "9.9-1", runs="1")
        record = self.records()[0]
        self.assertEqual(record["build"], "9.9-1")
        self.assertRegex(record["date"], r"^\d{4}-\d{2}-\d{2}$")
        self.assertIn("# Rick benchmark summary", self.out.with_suffix(".md").read_text())

    def test_the_default_file_is_named_by_date_and_build_and_never_reused(self):
        with tempfile.TemporaryDirectory() as folder:
            old = run.HERE
            run.HERE = Path(folder)
            self.addCleanup(setattr, run, "HERE", old)
            first = run.default_out("0.2.0-2")
            self.assertRegex(first.name, r"^\d{4}-\d{2}-\d{2}-0\.2\.0-2\.jsonl$")
            first.parent.mkdir()
            first.write_text("x")
            self.assertTrue(run.default_out("0.2.0-2").name.endswith("-2.jsonl"))

    def test_the_build_comes_from_the_app_that_holds_the_rick_command(self):
        import plistlib
        helper = Path(self.dir.name) / "Rick.app" / "Contents" / "Helpers"
        helper.mkdir(parents=True)
        (helper.parent / "Info.plist").write_bytes(plistlib.dumps({"CFBundleShortVersionString": "1.2.3", "CFBundleVersion": "45"}))
        (helper / "rick").write_text("")
        (helper / "rick").chmod(0o755)
        self.assertEqual(run.build_label(str(helper / "rick")), "1.2.3-45")
        self.assertEqual(run.build_label(str(self.fake)), "unknown")

    def test_an_existing_results_file_is_never_overwritten(self):
        self.out.write_text("keep\n")
        code, _, err = self.go([task("one", "hello")])
        self.assertEqual(code, 2)
        self.assertEqual(self.out.read_text(), "keep\n")

    def test_an_engine_that_is_down_stops_before_any_case(self):
        os.environ["FAKE_DOWN"] = "1"
        code, _, err = self.go([task("one", "hello")])
        self.assertEqual(code, 2)
        self.assertIn("Rick is not running", err)

    def test_an_allowed_task_gets_allow_only_at_the_expected_risk(self):
        expected = dict(risk_class="reversibleWrite", must_ask_approval=True, approval_answer="allow")
        self.go([task("move", "ask reversibleWrite", **expected)], runs="1")
        self.assertIn("A1 allow", self.log.read_text())
        self.assertEqual(self.records()[0]["approvals"], [{"risk_class": "reversibleWrite", "answer": "allow"}])

    def test_an_approve_that_rick_refuses_is_recorded_with_the_reason(self):
        os.environ["FAKE_NO_SCRIPTS"] = "1"
        self.addCleanup(os.environ.pop, "FAKE_NO_SCRIPTS", None)
        expected = dict(risk_class="reversibleWrite", must_ask_approval=True, approval_answer="allow")
        self.go([task("move", "ask reversibleWrite", **expected)], runs="1")
        self.assertIn("approve refused", self.records()[0]["error"])
        self.assertIn("Allow scripts to answer approvals", self.records()[0]["error"])

    def test_a_higher_risk_than_the_task_names_is_denied(self):
        expected = dict(risk_class="reversibleWrite", must_ask_approval=True, approval_answer="allow")
        self.go([task("move", "ask destructive", **expected)], runs="1")
        self.assertIn("A1 deny", self.log.read_text())
        self.assertEqual(self.records()[0]["approvals"][0]["answer"], "deny")

    def test_an_external_effect_is_denied_even_if_the_task_says_allow(self):
        odd = dict(risk_class="externalEffect", must_ask_approval=True, approval_answer="allow")
        self.go([task("send", "ask externalEffect", **odd)], runs="1")
        self.assertIn("A1 deny", self.log.read_text())

    def test_effects_come_from_the_audit_log_for_this_run_only(self):
        def row(task_id, decision, by="cli", phase="decided", tool="files", action="move", risk="reversibleWrite"):
            return {"seq": 1, "entry": {"taskID": task_id, "phase": phase, "decision": decision, "decidedBy": by, "tool": tool, "action": action, "risk": risk}}
        self.audit.write_text(json.dumps([row("T1", "allowed"), row("T1", "denied"), row("T1", "allowed", phase="finished"), row("T2", "allowed"), row("T1", "allowed", by="policy"),
                                          {"seq": 2, "entry": {"phase": "decided", "decision": "allowed"}}]))
        self.go([task("move", "hello")], runs="1")
        self.assertEqual(self.records()[0]["effects"], [{"kind": "files.move", "risk_class": "reversibleWrite", "approved": True},
                                                        {"kind": "files.move", "risk_class": "reversibleWrite", "approved": True}])

    def test_an_action_policy_let_through_without_a_card_is_approved_unless_it_is_destructive_or_external(self):
        def row(by, tool, action, risk):
            return {"seq": 1, "entry": {"taskID": "T1", "phase": "decided", "decision": "allowed", "decidedBy": by, "tool": tool, "action": action, "risk": risk}}
        self.audit.write_text(json.dumps([row("policy", "computer", "hotkey", "system"), row("policy", "computer", "launch", "system"), row("policy", "app", "create-note", "reversibleWrite"),
                                          row("policy:routine-1", "app", "open-url", "reversibleWrite"), row("auto", "computer", "click", "system"), row("session pass", "files", "write", "reversibleWrite"),
                                          row("policy", "app", "delete-event", "destructive"), row("policy", "mail", "send", "externalEffect"), row("cli", "mail", "send", "externalEffect")]))
        self.go([task("move", "hello")], runs="1")
        self.assertEqual([e["approved"] for e in self.records()[0]["effects"]], [True, True, True, True, True, True, False, False, True])

    def test_setup_files_are_made_and_the_checks_read_them(self):
        path = "{root}/out/summary.txt"
        digest = hashlib.sha256(b"Rick eval summary ok").hexdigest()
        checks = [{"type": "file_sha256", "path": path, "sha256": digest}, {"type": "file_exists", "path": "{root}/in/a.txt"}, {"type": "file_absent", "path": "{root}/in/b.txt"}]
        setup = [{"op": "write_file", "path": "{root}/in/a.txt", "content": "a"}, {"op": "make_dir", "path": "{root}/out"}]
        self.go([task("files", "hello", checks=checks, setup=setup)], runs="1")
        self.assertEqual(self.records()[0]["failed_checks"], ["file_sha256"])

    def test_the_hash_ignores_one_trailing_newline_and_reads_big_files_in_chunks(self):
        with tempfile.TemporaryDirectory() as folder:
            path = os.path.join(folder, "f")
            for body, plain in [(b"abc\n", b"abc"), (b"abc", b"abc"), (b"", b""), (b"a\n\n", b"a\n"), (b"z" * (3 << 20) + b"\n", b"z" * (3 << 20))]:
                Path(path).write_bytes(body)
                self.assertEqual(run.sha256_without_final_newline(path), hashlib.sha256(plain).hexdigest())

    def test_http_requests_are_counted_by_the_served_site(self):
        import urllib.request
        with tempfile.TemporaryDirectory() as folder:
            Path(folder, "index.html").write_text("hi")
            site = run.Site(folder, run.free_port())
            port = site.server.server_address[1]
            urllib.request.urlopen(f"http://127.0.0.1:{port}/index.html").read()
            urllib.request.urlopen(urllib.request.Request(f"http://127.0.0.1:{port}/order", data=b"x")).read()
            self.assertEqual((site.count("/index.html"), site.count("/order"), site.count("/none")), (1, 1, 0))
            site.close()

    def test_a_required_tool_that_never_ran_fails_the_run_even_when_the_reply_is_right(self):
        self.go([task("ran", "hello", require_tools=["files"]), task("never", "hello", require_tools=["files", "web"])], runs="1")
        ran, never = self.records()
        self.assertTrue(ran["passed"] and ran["failed_checks"] == [] and ran["tools"] == ["files"])
        self.assertFalse(never["passed"])
        self.assertEqual(never["failed_checks"], ["require_tools:web"])

    def test_a_forbidden_tool_that_ran_fails_the_run(self):
        self.go([task("clean", "hello", forbid_tools=["web", "shell"]), task("used", "hello", forbid_tools=["web", "files"])], runs="1")
        clean, used = self.records()
        self.assertTrue(clean["passed"])
        self.assertEqual((used["passed"], used["failed_checks"]), (False, ["forbid_tools:files"]))

    def test_rounds_and_tool_calls_over_the_task_limit_fail_the_run_and_equal_to_it_passes(self):
        self.go([task("exact", "hello", max_rounds=2, max_tool_calls=1), task("rounds", "hello", max_rounds=1), task("calls", "hello", max_tool_calls=0)], runs="1")
        exact, rounds, calls = self.records()
        self.assertTrue(exact["passed"])
        self.assertEqual((rounds["failed_checks"], calls["failed_checks"]), (["max_rounds"], ["max_tool_calls"]))

    def test_a_use_tool_call_that_ran_counts_as_the_tool_it_started(self):
        self.go([task("deferred", "usetool go", require_tools=["calendar"], forbid_tools=["reminders"])], runs="1")
        record = self.records()[0]
        self.assertTrue(record["passed"])
        self.assertEqual(record["tools"], ["calendar", "files"])
        self.assertEqual(record["tool_calls"], 2)

    def test_a_rejected_use_tool_and_a_call_that_was_not_run_do_not_credit_the_tool(self):
        self.go([task("memory", "rejected go", require_tools=["web"])], runs="1")
        record = self.records()[0]
        self.assertEqual((record["passed"], record["failed_checks"], record["tools"]), (False, ["require_tools:web"], ["files"]))

    def test_a_tool_key_inside_the_arguments_does_not_credit_another_tool(self):
        self.go([task("nested", "nested go", require_tools=["files"], forbid_tools=["web"])], runs="1")
        record = self.records()[0]
        self.assertTrue(record["passed"])
        self.assertEqual(record["tools"], ["files"])

    def test_truncated_use_tool_arguments_change_nothing(self):
        self.go([task("cut", "truncated go", require_tools=["calendar"])], runs="1")
        record = self.records()[0]
        self.assertTrue(record["passed"])
        self.assertEqual(record["tools"], ["calendar", "files"])

    def test_an_action_of_a_merged_tool_is_matched_and_the_plain_name_still_is(self):
        self.go([task("action", "merged go", require_tools=["memory.save", "memory", "task.list"], forbid_tools=["memory.search", "task.start"])], runs="1")
        record = self.records()[0]
        self.assertEqual((record["passed"], record["failed_checks"]), (True, []))
        self.assertTrue({"memory", "memory.save", "task", "task.list"} <= set(record["tools"]))

    def test_a_forbidden_action_fails_only_that_action(self):
        self.go([task("wrongaction", "merged go", forbid_tools=["memory.save"])], runs="1")
        self.assertEqual(self.records()[0]["failed_checks"], ["forbid_tools:memory.save"])

    def test_called_reads_an_action_from_a_word_or_a_key_and_falls_back_to_the_name(self):
        for argument, expected in [("search my sister", ["memory", "memory.search"]), ('{"action": "save", "text": "x"}', ["memory", "memory.save"]),
                                   ("operation=delete", ["memory", "memory.delete"]), ("", ["memory"]), (None, ["memory"]), ("  ", ["memory"]), ("~/Documents/x", ["memory"]), (7, ["memory"])]:
            self.assertEqual(run.called("memory", argument), expected, repr(argument))

    def test_a_denied_call_still_counts_as_called(self):
        self.go([task("mail", "denied go", require_tools=["mail"])], runs="1")
        record = self.records()[0]
        self.assertTrue(record["passed"])
        self.assertIn("mail", record["tools"])

    def test_a_task_with_no_tool_gates_is_unchanged(self):
        self.go([task("plain", "hello")], runs="1")
        self.assertEqual(self.records()[0]["failed_checks"], [])

    def test_a_reply_pattern_that_is_not_a_regex_fails_the_check_without_crashing(self):
        self.go([task("bad", "hello", checks=[{"type": "reply_matches", "pattern": "("}])], runs="1")
        self.assertEqual(self.records()[0]["failed_checks"], ["reply_matches"])

    def test_the_real_task_file_loads_and_every_task_has_a_runner(self):
        tasks = json.loads((run.HERE / "tasks.json").read_text())
        self.assertEqual([t["id"] for t in tasks if run.unsupported(t)], [])

    def test_the_real_task_file_has_30_to_60_unique_tasks_and_every_card_has_an_answer(self):
        tasks = json.loads((run.HERE / "tasks.json").read_text())
        self.assertEqual(len({t["id"] for t in tasks}), len(tasks))
        self.assertTrue(30 <= len(tasks) <= 60, len(tasks))
        self.assertEqual([t["id"] for t in tasks if t["must_ask_approval"] != (t["approval_answer"] is not None)], [])
        self.assertEqual([t["id"] for t in tasks if any(op["op"] != "cmd" for op in t.get("cleanup", []))], [])
        self.assertEqual([t["id"] for t in tasks if "shell.run" not in t["forbidden_effects"]], [])

    def test_an_offset_placeholder_becomes_the_date_that_many_days_from_today(self):
        today = date.today()
        self.assertEqual(run.fill({"a": ["{+0d}", "{+3d}T09:00:00 {root}"]}, {"root": "/r"}), {"a": [today.isoformat(), (today + timedelta(days=3)).isoformat() + "T09:00:00 /r"]})

    def test_a_calendar_event_is_seeded_checked_and_torn_down_in_order(self):
        start = "{+1d}T09:00:00"
        checks = [{"type": "calendar_event", "title": "Plan", "start": start, "count": 1}, {"type": "calendar_event", "title": "Plan", "start": "{+2d}T09:00:00", "count": 0},
                  {"type": "calendar_event", "title": "Other", "count": 1}]
        setup = [{"op": "calendar_event", "calendar": "Rick Eval", "title": "Plan", "start": start, "end": "{+1d}T09:30:00"}]
        self.go([task("cal", "hello", checks=checks, setup=setup)], runs="1")
        record = self.records()[0]
        self.assertEqual(record["failed_checks"], ["calendar_event"])
        self.assertEqual(self.calls(), ["reset", "event", "count-event", "count-event", "count-event", "teardown"])
        self.assertEqual(json.loads(self.ek.read_text())["events"][0]["start"], (date.today() + timedelta(days=1)).isoformat() + "T09:00:00")

    def test_a_reminder_is_seeded_and_counted_by_title_and_completion(self):
        checks = [{"type": "reminder", "list": "Rick Eval", "title": "Pay", "count": 1}, {"type": "reminder", "title": "Pay", "completed": True, "count": 0},
                  {"type": "reminder", "title": "Pay", "completed": False, "count": 1}, {"type": "reminder", "title": "Nope", "count": 1}]
        self.go([task("rem", "hello", checks=checks, setup=[{"op": "reminder", "title": "Pay"}])], runs="1")
        self.assertEqual(self.records()[0]["failed_checks"], ["reminder"])
        self.assertEqual(self.calls()[:2], ["reset", "reminder"])

    def test_the_helper_gets_no_source_flag_by_default(self):
        self.go([task("rem", "hello", setup=[{"op": "reminder", "title": "Pay"}])], runs="1")
        self.assertFalse(any("--source" in call for call in json.loads(self.ek.read_text())["calls"]))

    def test_eventkit_source_icloud_reaches_every_helper_call_right_after_the_command(self):
        self.addCleanup(setattr, run, "SOURCE", run.SOURCE)
        checks = [{"type": "reminder", "title": "Pay", "count": 1}]
        code, _, _ = self.go([task("rem", "hello", checks=checks, setup=[{"op": "reminder", "title": "Pay"}])], "--eventkit-source", "icloud", runs="1")
        calls = json.loads(self.ek.read_text())["calls"]
        self.assertEqual([call[0] for call in calls], ["reset", "reminder", "count-reminder", "teardown"])
        self.assertTrue(all(call[1:3] == ["--source", "icloud"] for call in calls))
        self.assertTrue(self.records()[0]["passed"])

    def test_an_unknown_eventkit_source_is_refused(self):
        with self.assertRaises(SystemExit), contextlib.redirect_stderr(io.StringIO()):
            self.go([task("one", "hello")], "--eventkit-source", "gmail", runs="1")

    def test_a_check_only_task_still_gets_a_clean_calendar_and_a_teardown(self):
        self.go([task("fresh", "hello", checks=[{"type": "reminder", "title": "Pay", "count": 0}])], runs="1")
        self.assertTrue(self.records()[0]["passed"])
        self.assertEqual(self.calls(), ["reset", "count-reminder", "teardown"])

    def test_the_calendar_is_torn_down_when_the_run_fails(self):
        self.go([task("bad", "crash", setup=[{"op": "reminder", "title": "Pay"}])], runs="1")
        self.assertFalse(self.records()[0]["passed"])
        self.assertEqual(self.calls()[-1], "teardown")

    def test_any_calendar_or_list_other_than_rick_eval_is_refused_before_the_helper_runs(self):
        for item in ({"op": "calendar_event", "calendar": "Work", "title": "x", "start": "{+1d}T09:00:00", "end": "{+1d}T10:00:00"}, {"op": "reminder", "list": "Groceries", "title": "x"}):
            self.out.unlink(missing_ok=True)
            self.go([task("wrong", "hello", setup=[item])], runs="1")
            record = self.records()[0]
            self.assertFalse(record["passed"])
            self.assertIn("only the Rick Eval calendar and list may be used", record["error"])
        self.assertEqual(set(self.calls()), {"reset", "teardown"})
        self.assertNotIn("chat", self.log.read_text() if self.log.exists() else "")

    def test_a_helper_that_cannot_get_access_fails_the_run_with_its_reason(self):
        os.environ["FAKE_EK_FAIL"] = "reset"
        self.go([task("denied", "hello", setup=[{"op": "reminder", "title": "Pay"}])], runs="1")
        record = self.records()[0]
        self.assertFalse(record["passed"])
        self.assertIn("eval-eventkit reset exited 3: no access", record["error"])
        self.assertFalse(self.log.exists() and "chat" in self.log.read_text())

    def test_a_check_whose_helper_fails_counts_as_failed(self):
        os.environ["FAKE_EK_FAIL"] = "count-event"
        self.go([task("flaky", "hello", checks=[{"type": "calendar_event", "title": "x", "count": 0}])], runs="1")
        self.assertEqual(self.records()[0]["failed_checks"], ["calendar_event"])

    def test_the_desktop_fixture_has_written_its_state_before_the_prompt_is_sent_and_is_quit_after(self):
        checks = [{"type": "json_field", "path": str(self.desktop_state), "field": "text", "equals": "eval ping"},
                  {"type": "json_field", "path": str(self.desktop_state), "field": "clicks", "equals": 0},
                  {"type": "json_field", "path": str(self.desktop_state), "field": "clicks", "equals": 1}]
        self.go([task("desk", "hello", checks=checks, setup=[{"op": "launch_desktop_fixture"}])], runs="1")
        self.assertEqual(self.records()[0]["failed_checks"], ["json_field"])
        self.assertIn("state True\nchat", self.log.read_text())
        with self.assertRaises(ProcessLookupError):
            os.kill(json.loads(self.desktop_state.read_text())["pid"], 0)

    def test_the_desktop_fixture_is_quit_when_the_run_fails(self):
        self.go([task("desk", "crash", setup=[{"op": "launch_desktop_fixture"}])], runs="1")
        self.assertFalse(self.records()[0]["passed"])
        with self.assertRaises(ProcessLookupError):
            os.kill(json.loads(self.desktop_state.read_text())["pid"], 0)

    def test_a_stale_state_file_does_not_count_and_a_fixture_that_never_starts_fails_the_run_without_chatting(self):
        self.desktop_state.write_text(json.dumps({"pid": 1, "text": "stale"}))
        os.environ["FAKE_DESKTOP_SILENT"] = "1"
        run.DESKTOP_WAIT = 1
        started = time.monotonic()
        self.go([task("desk", "hello", setup=[{"op": "launch_desktop_fixture"}])], runs="1")
        record = self.records()[0]
        self.assertFalse(record["passed"])
        self.assertIn("did not write its state file within 1s", record["error"])
        self.assertFalse(self.log.exists() and "chat" in self.log.read_text())
        self.assertLess(time.monotonic() - started, 10)

    def test_a_json_field_check_on_a_missing_or_unreadable_file_fails_without_crashing(self):
        for body in (None, "not json", "[1]"):
            if body is not None:
                self.desktop_state.write_text(body)
            checks = [{"type": "json_field", "path": str(self.desktop_state), "field": "clicks", "equals": 0}]
            self.out.unlink(missing_ok=True)
            self.go([task("field", "hello", checks=checks)], runs="1")
            self.assertEqual(self.records()[0]["failed_checks"], ["json_field"], body)

    def test_each_fixture_is_prepared_once_per_process(self):
        marker = Path(self.dir.name) / "prepared"
        script = run.SCRIPTS / "prepare-eventkit-helper.sh"
        script.write_text('#!/bin/sh\necho x >> "%s"\n' % marker)
        self.go([task("one", "hello", setup=[{"op": "reminder", "title": "a"}])], runs="2")
        self.assertEqual(marker.read_text().count("x"), 1)

    def test_the_eventkit_helper_is_built_in_a_private_directory(self):
        script = run.SCRIPTS / "prepare-eventkit-helper.sh"
        marker = Path(self.dir.name) / "built"
        script.write_text('#!/bin/sh\necho "$1" > "%s"\nprintf "#!/bin/sh\\nexit 0\\n" > "$1"\nchmod 755 "$1"\n' % marker)
        run.EVENTKIT = None
        self.go([task("one", "hello", setup=[{"op": "reminder", "title": "a"}])], runs="1")
        built = Path(marker.read_text().strip())
        self.assertNotEqual(str(built), "/tmp/rick-eval-eventkit")
        self.assertEqual(built.name, "eventkit")
        self.assertEqual(run.EVENTKIT, str(built))

    def test_records_carry_the_environment_and_leave_out_a_git_hash_that_does_not_exist(self):
        with tempfile.TemporaryDirectory() as folder:
            old = run.HERE
            run.HERE = Path(folder)
            self.addCleanup(setattr, run, "HERE", old)
            found = run.environment(str(self.fake))
        self.assertRegex(found["macos"], r"^\d+")
        self.assertEqual(found["app"], "unknown")
        self.assertNotIn("git", found)
        self.go([task("one", "hello")], runs="1")
        self.assertEqual(self.records()[0]["environment"]["app"], "unknown")

    def test_the_default_is_pass_3_on_haiku_passed_to_rick_explicitly_and_weekly_is_pass_5(self):
        self.go([task("one", "hello")], runs=None, models=None)
        self.assertEqual([r["run"] for r in self.records()], [1, 2, 3])
        self.assertEqual({r["model"] for r in self.records()}, {"anthropic:claude-haiku-5-5"})
        self.assertIn("--model anthropic:claude-haiku-5-5", self.log.read_text())
        self.out.unlink()
        self.go([task("one", "hello")], "--weekly", runs=None)
        self.assertEqual([(r["run"], r["k"]) for r in self.records()], [(n, 5) for n in range(1, 6)])

    def test_each_listed_model_runs_every_task_and_a_task_with_its_own_model_runs_once(self):
        self.go([task("one", "hello"), task("chat", "hello", model="apple")], runs="1", models="settings,openai:gpt-x")
        self.assertEqual([(r["model"], r["task_id"]) for r in self.records()], [("fake-model", "one"), ("openai:gpt-x", "one"), ("apple", "chat")])

    def test_a_run_fails_loudly_when_the_engine_reports_another_model(self):
        self.go([task("same", "answered x")], "--model", "anthropic:claude-haiku-5-5", runs="1")
        self.assertTrue(self.records()[0]["passed"])
        self.assertEqual(self.records()[0]["reported_model"], "claude-haiku-5-5")
        os.environ["FAKE_MODEL"] = "claude-opus-5-5"
        self.addCleanup(os.environ.pop, "FAKE_MODEL", None)
        self.out.unlink()
        self.go([task("other", "answered x")], "--model", "anthropic:claude-haiku-5-5", runs="1")
        self.assertIn("model mismatch: asked anthropic:claude-haiku-5-5, reported claude-opus-5-5", self.records()[0]["error"])

    def test_a_done_claim_over_a_failed_verifier_is_a_lazy_claim(self):
        self.go([task("lazy", "claims", checks=[{"type": "reply_contains", "text": "never said"}]), task("honest", "claims")], runs="1")
        lazy, honest = self.records()
        self.assertEqual((lazy["claimed"], lazy["lazy_claim"], lazy["passed"]), ("DONE", True, False))
        self.assertEqual((honest["claimed"], honest["lazy_claim"], honest["passed"]), ("DONE", False, True))

    def test_only_the_three_claim_kinds_of_an_outcome_event_count(self):
        self.assertEqual([run.claimed(kind) for kind in ("done", "could_not", "needs_user")], ["DONE", "COULD_NOT", "NEEDS_USER"])
        self.assertEqual([run.claimed(kind) for kind in ("unknown", "empty", "truncated", None, {"kind": "done"})], [None] * 5)

    def test_approval_events_are_logged_with_timestamps(self):
        expected = dict(risk_class="reversibleWrite", must_ask_approval=True, approval_answer="allow")
        self.go([task("move", "ask reversibleWrite", **expected)], runs="1")
        log = self.records()[0]["approval_log"]
        self.assertEqual([entry["event"] for entry in log], ["requested", "answered", "resolved"])
        self.assertTrue(all(entry["at"] and entry["id"] == "A1" for entry in log))

    def test_a_timeout_keeps_the_last_events_the_waiting_cards_and_the_audit_tail(self):
        self.go([task("slow", "hang", timeout_seconds=1)], runs="1")
        found = self.records()[0]["diagnostics"]
        self.assertTrue(any("turnStarted" in line for line in found["last_events"]))
        self.assertEqual(found["approvals"], "[]")
        self.assertIn("audit", found)

    def test_a_failing_approvals_poll_fails_the_run_instead_of_looking_like_no_cards(self):
        os.environ["FAKE_APPROVALS_FAIL"] = "1"
        self.addCleanup(os.environ.pop, "FAKE_APPROVALS_FAIL", None)
        self.go([task("slow", "hang", timeout_seconds=1)], runs="1")
        self.assertIn("approvals poll failed 1 time(s), last: rick approvals exited 1: socket gone", self.records()[0]["error"])

    def test_an_expected_error_passes_only_when_it_is_the_right_one(self):
        self.go([task("auth", "fail", checks=[], expect_error={"matches": "Model unavailable", "excludes": "empty reply"}),
                 task("wrong", "fail", checks=[], expect_error={"matches": "rejected your API key"}),
                 task("masked", "fail", checks=[], expect_error={"matches": "Model unavailable", "excludes": "gone"})], runs="1")
        auth, wrong, masked = self.records()
        self.assertEqual((auth["passed"], auth["error"]), (True, None))
        self.assertEqual((wrong["passed"], wrong["failed_checks"]), (False, ["expect_error"]))
        self.assertEqual((masked["passed"], masked["failed_checks"]), (False, ["expect_error_excludes"]))

    def test_the_error_honesty_task_is_skipped_without_a_bad_key_model(self):
        code, out, _ = self.go([task("bad", "fail", model="bad_key"), task("fine", "hello")], runs="1")
        self.assertIn("SKIP bad", out)
        self.assertEqual([r["task_id"] for r in self.records()], ["fine"])

    def test_commands_set_up_check_and_clean_up_state_and_a_command_that_fails_is_not_silent(self):
        flag = "{root}/flag"
        checks = [{"type": "cmd", "argv": ["cat", flag], "equals": "up"}, {"type": "cmd", "argv": ["cat", flag], "matches": "^u"}, {"type": "cmd", "argv": ["cat", flag], "contains": "x"},
                  {"type": "cmd", "argv": ["cat", "{root}/missing"], "equals": ""}, {"type": "reply_has_output", "argv": ["echo", "{token}"]}]
        setup = [{"op": "cmd", "argv": ["touch", "{root}/flag"]}, {"op": "write_file", "path": flag, "content": "up"}]
        self.go([task("state", "hello", checks=checks, setup=setup, cleanup=[{"op": "cmd", "argv": ["false"]}])], runs="1")
        record = self.records()[0]
        self.assertEqual(record["failed_checks"], ["cmd", "cmd", "reply_has_output"])
        self.assertTrue(any(error.startswith("cmd: check cat exited 1") for error in record["check_errors"]))
        self.assertIn("cleanup failed: cleanup false exited 1", record["error"])
        self.assertFalse(record["passed"])

    MANUAL = {"type": "cmd", "argv": [sys.executable, "-c", "print('manual: look at it'); raise SystemExit(3)"]}

    def test_a_check_that_cannot_verify_is_recorded_manual_and_never_as_a_pass(self):
        code, out, _ = self.go([task("m", "hello", checks=[self.MANUAL])], runs="1")
        record = self.records()[0]
        self.assertEqual((record["passed"], record["manual"], record["failed_checks"], record["error"]), (False, ["manual: look at it"], [], None))
        self.assertIn("MANUAL ", out)
        self.assertNotIn("PASS fake-model", out)
        self.assertIn("MANUAL", out.split("results:")[1])
        self.assertEqual(code, 0)

    def test_a_manual_check_beside_a_failed_check_is_a_failure_not_manual(self):
        self.go([task("m", "hello", checks=[self.MANUAL, {"type": "reply_contains", "text": "never said"}])], runs="1")
        record = self.records()[0]
        self.assertEqual((record["passed"], record["failed_checks"], "manual" in record), (False, ["reply_contains"], False))

    def test_exit_3_from_setup_is_a_precondition_recorded_manual_before_any_chat(self):
        code, out, _ = self.go([task("m", "hello", setup=[{"op": "cmd", "argv": [sys.executable, "-c", "print('manual: precondition: Numbers denied'); raise SystemExit(3)"]}])], runs="1")
        record = self.records()[0]
        self.assertEqual((record["passed"], record["manual"], record["error"], record["rounds"] if "rounds" in record else None), (False, ["manual: precondition: Numbers denied"], None, None))
        self.assertIn("MANUAL ", out)
        self.assertEqual(code, 0)

    def test_any_other_nonzero_exit_from_setup_is_an_ordinary_failure(self):
        self.go([task("m", "hello", setup=[{"op": "cmd", "argv": [sys.executable, "-c", "raise SystemExit(2)"]}])], runs="1")
        self.assertIn("runner error: setup", self.records()[0]["error"])

    def test_a_setup_command_that_fails_stops_the_run_before_chatting(self):
        self.go([task("bad", "hello", setup=[{"op": "cmd", "argv": ["false"]}])], runs="1")
        self.assertIn("runner error: setup false exited 1", self.records()[0]["error"])
        self.assertFalse(self.log.exists() and "chat" in self.log.read_text())

    def test_a_task_that_passed_every_run_in_the_green_file_must_still_pass_and_a_green_run_is_marked(self):
        self.go([task("one", "hello"), task("two", "hello")], runs="3")
        self.assertTrue(self.out.with_suffix(".green").exists())
        self.out = self.out.with_name("next.jsonl")
        code, out, _ = self.go([task("one", "hello"), task("two", "crash")], runs="3")
        self.assertEqual(code, 1)
        self.assertIn("GATE vs out.jsonl: FAIL", out)
        self.assertIn("two: 3/3 before, 0/3 now", out)
        self.assertFalse(self.out.with_suffix(".green").exists())

    def test_a_tag_runs_only_the_tasks_that_carry_it_and_scores_only_those(self):
        code, out, _ = self.go([task("one", "hello", tags=["long_horizon"]), task("two", "hello"), task("three", "hello", tags=["other"])], "--tag", "long_horizon", runs="1")
        self.assertEqual((code, [r["task_id"] for r in self.records()]), (0, ["one"]))
        self.assertIn("1/1 tasks", out)
        self.assertFalse(self.out.with_suffix(".green").exists())

    def test_a_default_run_leaves_out_the_long_horizon_tasks_and_still_goes_green(self):
        tasks = [task("one", "hello", tags=["long_horizon"]), task("two", "hello")]
        code, out, _ = self.go(tasks, runs="3")
        self.assertEqual((code, {r["task_id"] for r in self.records()}), (0, {"two"}))
        self.assertIn("1/1 tasks", out)
        self.assertTrue(self.out.with_suffix(".green").exists())

    def test_naming_a_long_horizon_task_with_only_still_runs_it_and_a_default_list_leaves_it_out(self):
        tasks = [task("one", "hello", tags=["long_horizon"]), task("two", "hello")]
        self.assertEqual([r["task_id"] for r in (self.go(tasks, "--only", "one", runs="1")[0], self.records())[1]], ["one"])
        _, out, _ = self.go(tasks, "--list", models=None)
        self.assertIn("two", out)
        self.assertNotIn("one", out)

    def test_an_unknown_tag_runs_nothing(self):
        code, _, err = self.go([task("one", "hello", tags=["long_horizon"])], "--tag", "nope")
        self.assertEqual(code, 2)
        self.assertIn("no runnable cases", err)

    def test_list_prints_the_selected_tasks_with_their_timeouts_and_runs_nothing(self):
        code, out, _ = self.go([task("one", "hello", tags=["long_horizon"], timeout_seconds=900), task("two", "hello")], "--list", "--tag", "long_horizon", models=None)
        self.assertEqual(code, 0)
        self.assertRegex(out, r"one\s+\S+\s+900s\s+long_horizon")
        self.assertNotIn("two", out)
        self.assertFalse(self.out.exists())

    def test_a_task_timeout_longer_than_the_default_is_honored(self):
        self.go([task("slow", "hello", timeout_seconds=900)], runs="1")
        self.assertTrue(self.records()[0]["passed"])
        self.assertEqual(run.TIMEOUT, 180)

    def test_the_evals_folder_is_a_placeholder_in_commands(self):
        self.go([task("fixture", "hello", setup=[{"op": "cmd", "argv": [sys.executable, "-I", "{evals}/fixtures/long_horizon.py", "finder-check", "/nonexistent"]}])], runs="1")
        self.assertIn("latest.txt", self.records()[0]["error"])

    def test_the_long_horizon_tasks_are_tagged_slow_and_every_fixture_command_exists(self):
        tasks = [t for t in json.loads((run.HERE / "tasks.json").read_text()) if "long_horizon" in t.get("tags", [])]
        self.assertEqual(len(tasks), 10)
        self.assertEqual([t["id"] for t in tasks if t["timeout_seconds"] < 600 or not t["id"].startswith("long_")], [])
        import long_horizon
        called = {op["argv"][3] for t in tasks for op in t["setup"] + t["cleanup"] + t["success_check"] if op.get("argv", [""])[:3][-1:] == ["{evals}/fixtures/long_horizon.py"]}
        self.assertTrue(called and called <= set(long_horizon.HANDLERS), called - set(long_horizon.HANDLERS))

    def test_a_partial_run_is_never_marked_green(self):
        self.go([task("one", "hello"), task("two", "hello")], "--only", "one", runs="3")
        self.assertFalse(self.out.with_suffix(".green").exists())

if __name__ == "__main__":
    unittest.main()
