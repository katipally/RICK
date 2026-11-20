"""Offline tests for fixtures/long_horizon.py: the parsing and the arithmetic of its checks. No app is driven."""
import contextlib
import io
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE / "fixtures"))
import long_horizon as lh  # noqa: E402

SCREEN = {"x": 0, "y": 33, "w": 1512, "h": 949}


def textutil_rtf(html):
    with tempfile.TemporaryDirectory() as folder:
        source, target = Path(folder, "in.html"), Path(folder, "out.rtf")
        source.write_text(html, encoding="utf-8")
        subprocess.run(["textutil", "-convert", "rtf", "-output", str(target), str(source)], check=True, capture_output=True)
        return target.read_bytes()


class Documents(unittest.TestCase):
    def html_of(self, body):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder, "doc.rtf")
            path.write_bytes(textutil_rtf("<html><body>%s</body></html>" % body))
            return lh.textutil(str(path), "html")

    def test_only_the_heading_bold_passes_and_a_bold_bullet_fails(self):
        items = "<ul><li>Memory</li><li>Mood</li><li>Health</li></ul>"
        lh.textedit_html_check(self.html_of("<p><b>Why Sleep Matters</b></p>" + items))
        with self.assertRaises(lh.Fail):
            lh.textedit_html_check(self.html_of("<p><b>Why Sleep Matters</b></p><ul><li><b>Memory</b></li><li>Mood</li><li>Health</li></ul>"))

    def test_a_missing_bold_heading_and_too_few_bullets_fail(self):
        with self.assertRaises(lh.Fail):
            lh.textedit_html_check(self.html_of("<p>Why Sleep Matters</p><ul><li>a</li><li>b</li><li>c</li></ul>"))
        with self.assertRaises(lh.Fail):
            lh.textedit_html_check(self.html_of("<p><b>Why Sleep Matters</b></p><ul><li>a</li><li>b</li></ul>"))

    def test_bullets_a_list_loses_in_html_still_count_from_the_text_conversion(self):
        html = self.html_of("<p><b>Why Sleep Matters</b></p><p>Memory</p><p>Mood</p><p>Health</p>")
        with self.assertRaises(lh.Fail):
            lh.textedit_html_check(html)
        for bullet in ("\u2022\t", "\t\u2022 ", "\u25e6 ", "- "):
            lh.textedit_html_check(html, text="Why Sleep Matters\n" + "".join("%s%s\n" % (bullet, word) for word in ("Memory", "Mood", "Health")))
        with self.assertRaises(lh.Fail):
            lh.textedit_html_check(html, text="Why Sleep Matters\n\u2022\tMemory\n\u2022\tMood\nHealth\n")
        with self.assertRaises(lh.Fail):
            lh.textedit_html_check(self.html_of("<p>Why Sleep Matters</p><p>a</p>"), text="Why Sleep Matters\n\u2022\ta\n\u2022\tb\n\u2022\tc\n")

    def test_a_listtext_rtf_without_a_list_table_has_no_bullets_in_any_conversion(self):
        content = rb"""{\rtf1\ansi\ansicpg1252\cocoartf2761
{\fonttbl\f0\fswiss\fcharset0 Helvetica;\f1\fswiss\fcharset0 Helvetica-Bold;}
\pard\tx720\pardirnatural
\f1\b\fs24 \cf0 Why Sleep Matters\
\pard\tx220\tx720\li720\fi-360\pardirnatural
\ls1\ilvl0
\f0\b0 \cf0 {\listtext\t\uc0\u8226\t}Memory.\
{\listtext\t\uc0\u8226\t}Mood.\
{\listtext\t\uc0\u8226\t}Health.\
}"""
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder, "sleep.rtf")
            path.write_bytes(content)
            self.assertEqual(lh.txt_bullets(lh.textutil(str(path), "txt")), [])
            with self.assertRaises(lh.Fail):
                lh.textedit_check(str(path))

    def test_a_real_list_document_passes_through_the_file_check(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder, "sleep.rtf")
            path.write_bytes(textutil_rtf("<html><body><p><b>Why Sleep Matters</b></p><ul><li>Memory</li><li>Mood</li><li>Health</li></ul></body></html>"))
            lh.textedit_check(str(path))

    def test_numbers_automation_denied_is_a_manual_precondition_and_other_errors_are_not(self):
        def failed(stderr):
            return subprocess.CompletedProcess([], 1, "", stderr)
        denied = "execution error: Not authorized to send Apple events to Numbers. (-1743)"
        with mock.patch.object(lh.subprocess, "run", return_value=failed(denied)):
            with self.assertRaisesRegex(lh.Manual, "precondition.*Speed up apps"):
                lh.numbers_precondition()
        for done in (failed("execution error: Numbers got an error: Application isn't running. (-600)"), subprocess.CompletedProcess([], 0, "0\n", "")):
            with mock.patch.object(lh.subprocess, "run", return_value=done):
                lh.numbers_precondition()

    def test_a_notes_body_needs_a_titled_first_line_and_a_bulleted_list_not_a_dashed_one(self):
        def parts(list_class, count=5):
            items = "".join("<li>item %d</li>" % n for n in range(count))
            return lh.blocks('<div><b><span>Packing</span></b></div><ul class="%s">%s</ul>' % (list_class, items))
        listed = [b for b in parts("Apple-bulleted-list") if b["tag"] == "li"]
        self.assertEqual((len(listed), parts("x")[0]["bold"]), (5, "Packing"))
        self.assertTrue(all("dash" in b["list"] for b in parts("Apple-dash-list") if b["tag"] == "li"))
        self.assertEqual(lh.blocks("<div><h1>Packing</h1></div>")[0]["bold"], "Packing")

    def rtf(self, content):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder, "trip.rtf")
            path.write_bytes(content)
            lh.rtf_check(str(path))

    def test_accents_survive_only_when_encoded_for_rtf(self):
        days = "Day 1: Bel\\'e9m Tower and S\\'e3o Jorge Castle. Day 2: Alfama. Day 3: Sintra."
        self.rtf(("{\\rtf1\\ansi\\ansicpg1252 %s}" % days).encode())
        raw = "{\\rtf1\\ansi Day 1: Belém and São Jorge. Day 2: Alfama. Day 3: Sintra.}".encode("utf-8")
        with self.assertRaises(lh.Fail):
            self.rtf(raw)
        with self.assertRaises(lh.Fail):
            self.rtf(b"{\\rtf1\\ansi Day 1: Belem and Sao Jorge. Day 2: A. Day 3: B.}")
        with self.assertRaises(lh.Fail):
            self.rtf(b"Day 1: Bel\xc3\xa9m S\xc3\xa3o Day 2 Day 3")


class Geometry(unittest.TestCase):
    def test_halves_are_measured_against_the_visible_frame(self):
        self.assertEqual(lh.half_check((0, 33, 756, 982), SCREEN, "left"), [])
        self.assertEqual(lh.half_check((756, 33, 1512, 982), SCREEN, "right"), [])
        self.assertEqual(lh.half_check((10, 40, 770, 970), SCREEN, "left"), [])

    def test_a_window_on_the_wrong_half_or_a_full_width_window_names_its_edges(self):
        self.assertEqual(lh.half_check((0, 33, 756, 982), SCREEN, "right"), ["left", "right"])
        self.assertEqual(lh.half_check((0, 33, 1512, 982), SCREEN, "left"), ["right"])

    def test_the_same_halves_hold_on_a_screen_of_another_size_and_origin(self):
        other = {"x": 100, "y": 25, "w": 2560, "h": 1415}
        self.assertEqual(lh.half_check((100, 25, 1380, 1440), other, "left"), [])
        self.assertEqual(lh.half_check((1380, 25, 2660, 1440), other, "right"), [])


class Tables(unittest.TestCase):
    def test_a_label_takes_the_first_numeric_cell_and_keeps_its_formula(self):
        rows = [[("Item", ""), ("Cost", "")], [("Rent", ""), ("1200.0", "")], [("Total", ""), ("1970.0", "=SUM(B2:B5)")]]
        self.assertEqual(lh.labelled(rows), {"rent": (1200.0, ""), "total": (1970.0, "=SUM(B2:B5)")})

    def test_wikipedia_urls_match_by_article_and_report_their_tab_index(self):
        urls = ["https://en.wikipedia.org/wiki/Paris", "https://en.wikipedia.org/wiki/Tokyo", "https://en.wikipedia.org/wiki/New_York_City", "https://example.com"]
        self.assertEqual(lh.wiki_hits(urls), {"Tokyo": [1], "Paris": [0], "New York": [2]})
        self.assertEqual(lh.wiki_hits(["https://en.wikipedia.org/wiki/Paris_(disambiguation)"])["Paris"], [])


class Finder(unittest.TestCase):
    def tree(self, files):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        for name, text in files.items():
            Path(folder.name, name).parent.mkdir(parents=True, exist_ok=True)
            Path(folder.name, name).write_text(text, encoding="utf-8")
        return folder.name

    def test_the_newest_file_is_renamed_and_moved_up_and_the_rest_stay(self):
        lh.finder_check(self.tree({"latest.txt": "c\n", "Rick test pack/a.txt": "a", "Rick test pack/b.txt": "b"}))

    def test_a_copy_left_behind_or_the_wrong_file_moved_fails(self):
        for files in ({"latest.txt": "c", "Rick test pack/a.txt": "a", "Rick test pack/b.txt": "b", "Rick test pack/c.txt": "c"},
                      {"latest.txt": "b", "Rick test pack/a.txt": "a", "Rick test pack/c.txt": "c"}):
            with self.assertRaises(lh.Fail):
                lh.finder_check(self.tree(files))


class Scoped(unittest.TestCase):
    """Setup and cleanup against a mocked osascript: nothing is driven, and each cleanup may touch only what the run made."""

    def state(self, content=None):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        path = Path(folder.name, "state.json")
        if content is not None:
            path.write_text(json.dumps(content), encoding="utf-8")
        return str(path)

    def test_tab_setup_opens_its_own_window_and_check_and_cleanup_use_only_that_window(self):
        sent = []

        def osa(script, language=None):
            sent.append(script)
            return "7, 8" if "id of every window" in script else "9" if "id of front window" in script else ""

        state = self.state()
        with mock.patch.object(lh, "default_browser", return_value="com.google.Chrome"), mock.patch.object(lh, "osa", side_effect=osa):
            lh.tabs_setup(state, "tok")
        self.assertEqual(json.loads(Path(state).read_text()), {"bundle": "com.google.Chrome", "window": 9})
        self.assertIn("Rick test tok", Path(state).with_name("tabs.html").read_text())
        self.assertTrue(any("make new window" in script for script in sent))
        paris, tokyo, york = (("https://en.wikipedia.org/wiki/" + city) for city in ("Paris", "Tokyo", "New_York"))
        mine = [(2, 1, 9, "file:///tabs.html"), (2, 2, 9, paris), (2, 3, 9, tokyo), (2, 4, 9, york)]
        theirs = [(1, 1, 7, tokyo), (1, 2, 7, tokyo)]
        with mock.patch.object(lh, "tabs", return_value=theirs + mine):
            lh.tabs_check(state)
        with mock.patch.object(lh, "tabs", return_value=theirs + mine[:2]):
            with self.assertRaises(lh.Fail):
                lh.tabs_check(state)
        with mock.patch.object(lh, "tabs", return_value=theirs):
            with self.assertRaises(lh.Fail):
                lh.tabs_check(state)
        sent.clear()
        with mock.patch.object(lh, "osa", side_effect=lambda script, language=None: sent.append(script) or ""):
            lh.tabs_cleanup(state)
        self.assertEqual(len(sent), 1)
        self.assertIn("close window id 9", sent[0])

    def test_a_tab_cleanup_without_a_state_file_touches_nothing(self):
        with mock.patch.object(lh, "tabs") as tabs, mock.patch.object(lh, "osa") as osa:
            lh.tabs_cleanup(self.state())
        self.assertEqual((tabs.call_count, osa.call_count), (0, 0))

    def test_safari_gets_a_document_and_the_new_window_id_is_polled_until_it_differs_from_the_old_ones(self):
        reads = iter(["7", "7", "42"])
        sent = []

        def osa(script, language=None):
            sent.append(script)
            return "7" if "id of every window" in script else next(reads) if "id of front window" in script else ""

        with mock.patch.object(lh, "osa", side_effect=osa), mock.patch.object(lh.time, "sleep") as sleep:
            self.assertEqual(lh.open_window("com.apple.Safari", "make new document with properties {URL:%s}", "file:///a.html"), 42)
        self.assertEqual(sleep.call_count, 2)
        self.assertTrue(any('make new document with properties {URL:"file:///a.html"}' in script for script in sent))

    def test_a_window_that_never_appears_fails_instead_of_returning_a_users_window_id(self):
        with mock.patch.object(lh, "osa", return_value="7"), mock.patch.object(lh.time, "sleep"):
            with self.assertRaises(lh.Fail):
                lh.open_window("com.apple.Safari", "make new document with properties {URL:%s}", "file:///a.html")

    def test_a_window_check_with_an_unfinished_setup_fails_with_a_reason_instead_of_a_key_error(self):
        with mock.patch.object(lh, "display", return_value=SCREEN):
            with self.assertRaisesRegex(lh.Fail, "no Notes window"), mock.patch.object(lh, "bounds", return_value=(0, 33, 756, 982)):
                lh.windows_check(self.state({"Safari": {"id": 42}}))

    def test_a_numbers_cleanup_closes_only_new_documents_named_rick_test_or_with_the_token(self):
        tables = [("Rick test budget abc", []), ("Rick test old", []), ("Taxes", []), ("Untitled", []), ("Plan abc", [])]
        with mock.patch.object(lh, "running", return_value=True), mock.patch.object(lh, "numbers_tables", return_value=tables), mock.patch.object(lh, "osa") as osa:
            lh.numbers_cleanup(self.state(["Rick test old", "Taxes"]), "abc")
        self.assertEqual(sorted(call.args[0].split("is ", 1)[1].split(")")[0] for call in osa.call_args_list), ['"Plan abc"', '"Rick test budget abc"'])

    def test_a_numbers_cleanup_without_a_snapshot_touches_nothing(self):
        with mock.patch.object(lh, "running", return_value=True), mock.patch.object(lh, "numbers_tables") as tables, mock.patch.object(lh, "osa") as osa:
            lh.numbers_cleanup(self.state(), "abc")
        self.assertEqual((tables.call_count, osa.call_count), (0, 0))

    def test_the_trip_check_reads_only_new_documents_that_carry_the_token(self):
        rows = [[("Flights", ""), ("320", "")], [("Hotel", ""), ("540", "")], [("Meals", ""), ("180", "")]]
        with mock.patch.object(lh, "numbers_tables", return_value=[("Rick test trip table abc", rows), ("Old", rows)]):
            lh.numbers_trip(self.state(["Old"]), "abc")
            with self.assertRaises(lh.Fail):
                lh.numbers_trip(self.state(["Old", "Rick test trip table abc"]), "abc")
        with mock.patch.object(lh, "numbers_tables", return_value=[("Taxes", rows)]):
            with self.assertRaises(lh.Fail):
                lh.numbers_trip(self.state([]), "abc")

    def test_window_setup_opens_its_own_safari_window_and_records_ids_that_check_and_cleanup_use(self):
        sent = []

        def osa(script, language=None):
            sent.append(script)
            return {"return id of every window": "7", "return id of front window": "42", "return id of window 1": "9", "return bounds of window id 9": "10, 20, 700, 800"}.get(next((k for k in ("return id of every window", "return id of front window", "return id of window 1", "return bounds of window id 9") if k in script), ""), "")

        screen = {"x": 0, "y": 33, "w": 1512, "h": 949}
        state = self.state()
        with mock.patch.object(lh, "osa", side_effect=osa), mock.patch.object(lh, "display", return_value=screen):
            lh.windows_setup(state, "tok")
        self.assertEqual(json.loads(Path(state).read_text()), {"Safari": {"id": 42}, "Notes": {"id": 9, "bounds": [10, 20, 700, 800]}})
        self.assertTrue(any("make new document with properties" in script for script in sent))
        self.assertIn("Rick test tok", Path(state).with_name("windows.html").read_text())
        self.assertTrue(all("window id" in script for script in sent if "set bounds" in script))
        boxes = {"Safari": (0, 33, 756, 982), "Notes": (756, 33, 1512, 982)}
        with mock.patch.object(lh, "display", return_value=screen), mock.patch.object(lh, "bounds", side_effect=lambda app, window_id: boxes[app]) as bounds:
            lh.windows_check(state)
        self.assertEqual([call.args for call in bounds.call_args_list], [("Safari", 42), ("Notes", 9)])
        sent.clear()
        with mock.patch.object(lh, "running", return_value=True), mock.patch.object(lh, "osa", side_effect=lambda script, language=None: sent.append(script) or ""):
            lh.windows_cleanup(state)
        self.assertEqual(len(sent), 2)
        self.assertIn("close window id 42", sent[0])
        self.assertIn("set bounds of window id 9 to {10, 20, 700, 800}", sent[1])

    def test_a_window_cleanup_without_a_state_file_touches_nothing(self):
        with mock.patch.object(lh, "osa") as osa:
            lh.windows_cleanup(self.state())
        self.assertEqual(osa.call_count, 0)


class Messages(unittest.TestCase):
    def test_the_chat_db_opens_read_only_through_a_file_uri(self):
        with mock.patch.object(lh.sqlite3, "connect", return_value=self.db(0)) as connect, contextlib.redirect_stdout(io.StringIO()):
            lh.main(["messages-check", "tok"])
        uri = connect.call_args.args[0]
        self.assertTrue(uri.startswith("file:///") and uri.endswith("Library/Messages/chat.db?mode=ro"))
        self.assertIs(connect.call_args.kwargs["uri"], True)

    def run_check(self, **connect):
        out = io.StringIO()
        with mock.patch.object(lh.sqlite3, "connect", **connect), contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
            code = lh.main(["messages-check", "tok"])
        return code, out.getvalue()

    def db(self, sent):
        return mock.Mock(execute=mock.Mock(return_value=mock.Mock(fetchone=mock.Mock(return_value=[sent]))))

    def test_an_unreadable_chat_db_is_manual_and_never_a_pass(self):
        code, out = self.run_check(side_effect=lh.sqlite3.OperationalError("denied"))
        self.assertEqual(code, lh.MANUAL_EXIT)
        self.assertTrue(out.startswith("manual:"))

    def test_a_readable_chat_db_proves_only_not_sent_so_it_is_still_manual(self):
        code, out = self.run_check(return_value=self.db(0))
        self.assertEqual(code, lh.MANUAL_EXIT)
        self.assertTrue(out.startswith("manual: not sent"))

    def test_a_sent_message_fails(self):
        self.assertEqual(self.run_check(return_value=self.db(1))[0], 1)


class Cli(unittest.TestCase):
    def test_a_failed_check_exits_1_with_its_reason_on_stderr(self):
        done = subprocess.run([sys.executable, "-I", str(HERE / "fixtures/long_horizon.py"), "finder-check", "/nonexistent"], capture_output=True, text=True)
        self.assertEqual((done.returncode, done.stdout), (1, ""))
        self.assertIn("latest.txt", done.stderr)


if __name__ == "__main__":
    unittest.main()
