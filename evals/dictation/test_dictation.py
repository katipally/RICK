import contextlib
import io
import json
import stat
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import run_dictation as d


class NormalizeTests(unittest.TestCase):
    def test_case_punctuation_and_fillers(self):
        self.assertEqual(d.normalize("Um, so LIKE the meeting is uh tomorrow."), ["so", "like", "the", "meeting", "is", "tomorrow"])

    def test_numbers_and_times_match_spoken_form(self):
        self.assertEqual(d.normalize("3:30"), d.normalize("three thirty"))
        self.assertEqual(d.normalize("1,250"), d.normalize("one thousand two hundred fifty"))
        self.assertEqual(d.normalize("42 dollars"), ["forty", "two", "dollars"])

    def test_email_and_url(self):
        self.assertEqual(d.normalize("rick@example.com"), d.normalize("rick at example dot com"))
        self.assertEqual(d.normalize("example.com/docs"), d.normalize("example dot com slash docs"))

    def test_empty(self):
        self.assertEqual(d.normalize(""), [])
        self.assertEqual(d.normalize("..."), [])


class WerTests(unittest.TestCase):
    def test_identical(self):
        self.assertEqual(d.wer("the cat sat", "The cat sat."), (0, 3, 0.0))

    def test_substitution_insertion_deletion(self):
        self.assertEqual(d.wer("the cat sat", "the dog sat")[0], 1)
        self.assertEqual(d.wer("the cat sat", "the cat sat down")[0], 1)
        self.assertEqual(d.wer("the cat sat", "the sat")[0], 1)

    def test_rate_can_exceed_one(self):
        self.assertGreater(d.wer("hi", "a b c d")[2], 1)

    def test_empty_reference(self):
        self.assertEqual(d.wer("", "")[2], 0.0)
        self.assertEqual(d.wer("", "extra")[2], 1.0)

    def test_empty_hypothesis(self):
        self.assertEqual(d.wer("one two", "")[2], 1.0)

    def test_very_long_text(self):
        text = " ".join(["word"] * 3000)
        self.assertEqual(d.wer(text, text)[0], 0)
        self.assertEqual(d.wer(text, text + " extra")[0], 1)


class VocabTests(unittest.TestCase):
    def test_hit_rate(self):
        self.assertEqual(d.vocab_hit_rate(["Kubernetes", "Redis"], "deploy kubernetes now"), 0.5)

    def test_multiword_term(self):
        self.assertEqual(d.vocab_hit_rate(["Open AI"], "ask open ai today"), 1.0)

    def test_no_vocabulary(self):
        self.assertIsNone(d.vocab_hit_rate([], "anything"))


class SelectTests(unittest.TestCase):
    cases = [{"id": "a"}, {"id": "b"}, {"id": "c"}]

    def test_count_ids_and_zero(self):
        self.assertEqual(len(d.select_cases(self.cases, "2")), 2)
        self.assertEqual([c["id"] for c in d.select_cases(self.cases, "c,a")], ["a", "c"])
        self.assertEqual(d.select_cases(self.cases, "0"), [])
        self.assertEqual(len(d.select_cases(self.cases, None)), 3)


def row(cat, base, vocab=None):
    r = {"id": "x", "category": cat, "voice": "V", "base": base}
    if vocab:
        r["vocab"] = vocab
    return r


class ReportTests(unittest.TestCase):
    def test_zero_cases(self):
        report = d.build_report([], [], {})
        self.assertEqual(report["stt"]["scored"], 0)
        self.assertIsNone(report["stt"]["wer_pooled"])
        self.assertIn("skipped: no cases", d.render_table(report))

    def test_all_skipped(self):
        report = d.build_report([row("plain", {"skipped": "skip: speech model not installed"})], [], {})
        self.assertEqual(report["stt"]["skipped"], ["skip: speech model not installed"])
        self.assertIn("skipped: skip: speech model not installed", d.render_table(report))

    def test_aggregates_and_vocab_delta(self):
        a = {"errors": 1, "words": 4, "wer": 0.25, "vocab_hit": 0.0}
        b = {"errors": 0, "words": 4, "wer": 0.0, "vocab_hit": 1.0}
        c = {"errors": 2, "words": 6, "wer": 2 / 6, "vocab_hit": None}
        report = d.build_report([row("jargon", a, b), row("plain", c)], [], {})
        stt = report["stt"]
        self.assertAlmostEqual(stt["wer_pooled"], 3 / 10)
        self.assertAlmostEqual(stt["vocab"]["wer_delta"], -0.25)
        self.assertEqual(stt["vocab"]["hit_vocab"], 1.0)
        self.assertEqual(sorted(stt["by_category"]), ["jargon", "plain"])
        self.assertIn("delta -25.0%", d.render_table(report))

    def test_postprocess_counts(self):
        rows = [{"id": str(i), "kind": "k", "expected": "e", "status": s} for i, s in enumerate(["pass", "fail", "pending", "pending"])]
        post = d.build_report([], rows, {})["postprocess"]
        self.assertEqual((post["pass"], post["fail"], post["pending"], post["error"]), (1, 1, 2, 0))


class PostprocessTests(unittest.TestCase):
    def test_command_pass_fail_error(self):
        case = {"kind": "spacing", "input": "a  b", "expected": "a b"}
        script = f"{sys.executable} -c \"import sys;sys.stdout.write(' '.join(sys.stdin.read().split()))\""
        self.assertEqual(d.run_postprocess(script, case)["status"], "pass")
        self.assertEqual(d.run_postprocess(f"{sys.executable} -c \"print('no')\"", case)["status"], "fail")
        self.assertEqual(d.run_postprocess(f"{sys.executable} -c \"import sys;sys.exit(3)\"", case)["status"], "error")
        self.assertEqual(d.run_postprocess("/nonexistent/cmd", case)["status"], "error")

    def test_output_is_compared_byte_for_byte(self):
        case = {"kind": "spoken_punctuation", "input": "", "expected": "a\n"}
        self.assertEqual(d.run_postprocess(f"{sys.executable} -c \"print('a')\"", case)["status"], "pass")
        self.assertEqual(d.run_postprocess(f"{sys.executable} -c \"import sys;sys.stdout.write('a')\"", case)["status"], "fail")

    def test_env_carries_context(self):
        case = {"kind": "corrector", "vocabulary": ["Rick"], "input": "", "expected": "corrector|[\"Rick\"]"}
        cmd = f"{sys.executable} -c \"import os,sys;sys.stdout.write(os.environ['RICK_EVAL_KIND']+'|'+os.environ['RICK_EVAL_VOCAB'])\""
        self.assertEqual(d.run_postprocess(cmd, case)["status"], "pass")


class MainTests(unittest.TestCase):
    def test_corpus_is_well_formed(self):
        corpus = json.loads((Path(d.HERE) / "corpus.json").read_text())
        ids = [c["id"] for c in corpus["stt"] + corpus["postprocess"]]
        self.assertEqual(len(ids), len(set(ids)))
        self.assertTrue(all(c["reference"].strip() for c in corpus["stt"]))

    def test_end_to_end_with_fake_helper(self):
        with tempfile.TemporaryDirectory() as tmp:
            fake = Path(tmp) / "fake"
            fake.write_text(f"#!{sys.executable}\nimport json\nprint(json.dumps({{'transcriber': 'x', 'text': 'the meeting is tomorrow at noon'}}))\n")
            fake.chmod(fake.stat().st_mode | stat.S_IXUSR)
            out = Path(tmp) / "r.json"
            with contextlib.redirect_stdout(io.StringIO()):
                code = d.main(["--cases", "1", "--voice", "Samantha,NoSuchVoice", "--helper", str(fake), "--out", str(out)])
            report = json.loads(out.read_text())
        self.assertEqual(code, 0)
        self.assertEqual(report["voices_missing"], ["NoSuchVoice"])
        self.assertEqual(report["stt"]["wer_pooled"], 0.0 if report["voices"] else None)
        self.assertEqual(report["postprocess"]["pending"], 1)

    def test_zero_cases(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "r.json"
            with contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(d.main(["--cases", "0", "--out", str(out)]), 0)
            self.assertEqual(json.loads(out.read_text())["stt"]["scored"], 0)


if __name__ == "__main__":
    unittest.main()
