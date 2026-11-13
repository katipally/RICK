import json
import os
import subprocess
import sys
import tempfile
import unittest
from datetime import datetime, timezone
from pathlib import Path

import latency

HERE = Path(__file__).resolve().parent

TURN = """\
2026-11-04T10:00:00Z INFO model round on anthropic claude-haiku-5-5, tools 12, mode default
2026-11-04T10:00:01Z INFO Spoken reply: first sentence queued 300 ms after the first token
2026-11-04T10:00:01Z INFO Natural voice: first audio 250 ms after the first line was queued
2026-11-04T10:00:02Z INFO model round finished: 1500 input tokens, 1400 cached, 0 reasoning tokens, first token 1,200 ms
"""
FIXTURE = TURN + """\
2026-11-04T10:05:00Z INFO model round on anthropic claude-haiku-5-5, tools 12, mode default
2026-11-04T10:05:01Z INFO Spoken reply: first sentence queued 500 ms after the first token
2026-11-04T10:05:01Z INFO System voice: first audio 100 ms after the first line was queued
2026-11-04T10:05:02Z INFO model round finished: usage not reported, first token 800 ms
2026-11-04T10:06:00Z INFO model round on google gemini-3-flash, tools 3, mode default
2026-11-04T10:06:09Z INFO model round failed: usage not reported, first token never
2026-11-04T10:07:00Z INFO model round on google gemini-3-flash, tools 3, mode default
2026-11-04T10:07:01Z INFO model round finished: 10 input tokens, 0 cached, 0 reasoning tokens, first token 400 ms
this line has no timestamp and is skipped
2026-11-04T10:08:00Z INFO Natural voice: first audio 900 ms after the first line was queued
"""


def report(text, **kwargs):
    r = latency.Report(**kwargs)
    r.read(text.splitlines())
    return r.result()


class ParseTests(unittest.TestCase):
    def test_first_token_is_grouped_by_provider_and_model(self):
        tokens = report(FIXTURE)["first_token"]
        haiku = tokens["anthropic claude-haiku-5-5"]
        self.assertEqual((haiku["count"], haiku["p50"], haiku["p95"], haiku["max"]), (2, 800, 1200, 1200))
        gemini = tokens["google gemini-3-flash"]
        self.assertEqual((gemini["rounds"], gemini["count"], gemini["no_first_token"], gemini["max"]), (2, 1, 1, 400))

    def test_sentence_and_audio_stats_are_per_voice(self):
        result = report(FIXTURE)
        self.assertEqual(result["first_token_to_sentence_queued"]["max"], 500)
        audio = result["sentence_queued_to_first_audio"]
        self.assertEqual((audio["Natural"]["count"], audio["Natural"]["max"]), (2, 900))
        self.assertEqual((audio["System"]["count"], audio["System"]["p50"]), (1, 100))

    def test_end_to_end_sums_the_three_parts_of_one_turn(self):
        e2e = report(FIXTURE)["end_to_end_voice"]
        self.assertEqual(e2e["Natural"]["p50"], 1200 + 300 + 250)
        self.assertEqual(e2e["System"]["p50"], 800 + 500 + 100)
        self.assertEqual(e2e["all"]["count"], 2)

    def test_a_voice_line_with_no_spoken_reply_is_not_joined(self):
        e2e = report(FIXTURE)["end_to_end_voice"]
        self.assertEqual((e2e["spoken_turns"], e2e["incomplete_turns"], e2e["unjoined_audio_lines"]), (2, 0, 1))

    def test_a_spoken_reply_without_audio_is_an_incomplete_turn(self):
        text = TURN.replace("Natural voice", "Other noise")
        e2e = report(text)["end_to_end_voice"]
        self.assertEqual((e2e["spoken_turns"], e2e["incomplete_turns"], e2e["all"]["count"]), (1, 1, 0))

    def test_audio_later_than_the_max_gap_is_not_joined_to_the_turn(self):
        late = TURN.replace("10:00:01Z INFO Natural", "10:05:01Z INFO Natural")
        self.assertEqual(report(late)["end_to_end_voice"]["all"]["count"], 0)
        self.assertEqual(report(late, max_gap=400)["end_to_end_voice"]["all"]["count"], 1)

    def test_the_older_round_line_without_a_result_word_still_counts(self):
        text = "2026-11-02T22:34:34Z INFO model round: 1554 input tokens, 0 cached, 0 reasoning tokens, first token 27,179 ms\n"
        self.assertEqual(report(text)["first_token"]["unknown"]["max"], 27179)

    def test_other_locales_group_digits_with_spaces_or_dots(self):
        text = "2026-11-04T10:00:00Z INFO model round finished: usage not reported, first token 1 204 ms\n" \
               "2026-11-04T10:00:00Z INFO model round finished: usage not reported, first token 2.500 ms\n"
        self.assertEqual(report(text)["first_token"]["unknown"]["max"], 2500)

    def test_unrelated_and_malformed_lines_are_ignored(self):
        result = report("garbage\n\x00\nmodel round on\n2026-11-04T10:00:00Z INFO Spoken reply: oops\n" + "x" * 100000 + "\n")
        self.assertEqual(result["first_token"], {})
        self.assertEqual(result["end_to_end_voice"]["spoken_turns"], 0)


TAGGED = """\
2026-11-04T10:00:00Z INFO model round on anthropic claude-haiku-5-5, tools 12, mode default, turn A, round 1
2026-11-04T10:00:00Z INFO model round on google gemini-3-flash, tools 3, mode default, turn B, round 1
2026-11-04T10:00:01Z INFO Spoken reply: first sentence queued 300 ms after the first token, turn B
2026-11-04T10:00:01Z INFO Spoken reply: first sentence queued 400 ms after the first token, turn A
2026-11-04T10:00:02Z INFO System voice: first audio 100 ms after the first line was queued, turn A
2026-11-04T10:00:02Z INFO Natural voice: first audio 200 ms after the first line was queued, turn B
2026-11-04T10:00:03Z INFO model round finished: 10 input tokens, 0 cached, 0 reasoning tokens, first token 1,000 ms, turn A, round 1
2026-11-04T10:00:03Z INFO model round finished: usage not reported, first token 2,000 ms, turn B, round 1
"""


class TurnIdTests(unittest.TestCase):
    def test_overlapping_turns_are_joined_by_id_not_by_order(self):
        e2e = report(TAGGED)["end_to_end_voice"]
        self.assertEqual(e2e["System"]["p50"], 1000 + 400 + 100)
        self.assertEqual(e2e["Natural"]["p50"], 2000 + 300 + 200)
        self.assertEqual((e2e["spoken_turns"], e2e["incomplete_turns"], e2e["unjoined_audio_lines"]), (2, 0, 0))

    def test_the_first_token_comes_from_the_round_that_was_open_when_the_reply_was_queued(self):
        text = "\n".join([
            "2026-11-04T10:00:00Z INFO model round on anthropic claude-haiku-5-5, tools 12, mode default, turn A, round 1",
            "2026-11-04T10:00:01Z INFO model round finished: usage not reported, first token 500 ms, turn A, round 1",
            "2026-11-04T10:00:02Z INFO model round on anthropic claude-haiku-5-5, tools 12, mode default, turn A, round 2",
            "2026-11-04T10:00:03Z INFO Spoken reply: first sentence queued 200 ms after the first token, turn A",
            "2026-11-04T10:00:03Z INFO Natural voice: first audio 150 ms after the first line was queued, turn A",
            "2026-11-04T10:00:04Z INFO model round finished: usage not reported, first token 900 ms, turn A, round 2",
        ]) + "\n"
        result = report(text)
        self.assertEqual(result["end_to_end_voice"]["Natural"]["p50"], 900 + 200 + 150)
        self.assertEqual(result["first_token"]["anthropic claude-haiku-5-5"]["rounds"], 2)

    def test_an_id_joins_audio_that_trails_the_reply_by_more_than_the_max_gap(self):
        late = TAGGED.replace("10:00:02Z INFO System", "10:30:00Z INFO System")
        self.assertEqual(report(late)["end_to_end_voice"]["System"]["count"], 1)

    def test_audio_with_an_id_no_reply_carries_is_not_joined_to_another_turn(self):
        text = TURN.replace("first audio 250 ms after the first line was queued", "first audio 250 ms after the first line was queued, turn Z")
        e2e = report(text)["end_to_end_voice"]
        self.assertEqual((e2e["all"]["count"], e2e["incomplete_turns"], e2e["unjoined_audio_lines"]), (0, 1, 1))

    def test_audio_without_an_id_never_joins_a_reply_that_has_one(self):
        text = TAGGED.replace(", turn A\n2026-11-04T10:00:02Z INFO System", "\n2026-11-04T10:00:02Z INFO System")
        e2e = report(text)["end_to_end_voice"]
        self.assertEqual((e2e["System"]["count"], e2e["unjoined_audio_lines"]), (0, 1))

    def test_a_round_that_never_had_a_token_is_counted_under_its_own_start(self):
        text = "\n".join([
            "2026-11-04T10:00:00Z INFO model round on google gemini-3-flash, tools 3, mode .required, turn A, round 2",
            "2026-11-04T10:00:09Z INFO model round failed: usage not reported, first token never, turn A, round 2",
        ]) + "\n"
        gemini = report(text)["first_token"]["google gemini-3-flash"]
        self.assertEqual((gemini["rounds"], gemini["count"], gemini["no_first_token"]), (1, 0, 1))

    def test_old_and_new_lines_mix_in_one_log(self):
        e2e = report(FIXTURE + TAGGED)["end_to_end_voice"]
        self.assertEqual((e2e["spoken_turns"], e2e["all"]["count"]), (4, 4))

    def test_tables_keyed_by_turn_stay_bounded_on_a_long_log(self):
        def lines():
            for i in range(2000):
                yield f"2026-11-04T10:00:00Z INFO model round on a b, tools 1, mode default, turn T{i}, round 1"
                yield f"2026-11-04T10:00:00Z INFO Spoken reply: first sentence queued 10 ms after the first token, turn T{i}"
                yield f"2026-11-04T10:00:00Z INFO Natural voice: first audio 20 ms after the first line was queued, turn T{i}"
                yield f"2026-11-04T10:00:00Z INFO model round finished: usage not reported, first token 30 ms, turn T{i}, round 1"
        r = latency.Report()
        r.read(lines())
        e2e = r.result()["end_to_end_voice"]
        self.assertEqual((e2e["spoken_turns"], e2e["all"]["count"], e2e["all"]["p50"]), (2000, 2000, 60))
        self.assertLessEqual(max(len(r.open_rounds), len(r.latest_round), len(r.spoken)), latency.RECENT_TURNS)


class WindowTests(unittest.TestCase):
    def test_since_is_inclusive_and_until_is_exclusive(self):
        r = latency.Report()
        r.read(FIXTURE.splitlines(), since=latency.stamp_of("2026-11-04T10:05:00Z"), until=latency.stamp_of("2026-11-04T10:06:00Z"))
        result = r.result()
        self.assertEqual(list(result["first_token"]), ["anthropic claude-haiku-5-5"])
        self.assertEqual(result["first_token"]["anthropic claude-haiku-5-5"]["count"], 1)

    def test_an_age_counts_back_from_now(self):
        now = datetime(2026, 11, 4, 12, 0, 0, tzinfo=timezone.utc)
        self.assertEqual(latency.stamp_of("90m", now), "2026-11-04T10:30:00Z")
        self.assertEqual(latency.stamp_of("1d", now), "2026-11-03T12:00:00Z")

    def test_a_date_and_an_offset_time_become_utc(self):
        self.assertEqual(latency.stamp_of("2026-11-04"), "2026-11-04T00:00:00Z")
        self.assertEqual(latency.stamp_of("2026-11-04T10:00:00+02:00"), "2026-11-04T08:00:00Z")


class ZeroAndHugeTests(unittest.TestCase):
    def test_zero_data_gives_empty_stats_and_a_table_that_says_so(self):
        result = report("")
        self.assertEqual(result["first_token_to_sentence_queued"], {"count": 0, "p50": None, "p95": None, "max": None})
        text = latency.render(result)
        self.assertIn("no model rounds", text)
        self.assertIn("| end to end voice estimate, all | 0 | n/a | n/a | n/a |", text)

    def test_nearest_rank_percentiles(self):
        stats = latency.summarize(range(1, 101))
        self.assertEqual((stats["p50"], stats["p95"], stats["max"]), (50, 95, 100))
        self.assertEqual(latency.summarize([7])["p95"], 7)

    def test_a_large_log_is_read_as_a_stream(self):
        def lines():
            for i in range(200000):
                yield f"2026-11-04T10:00:00Z INFO model round finished: usage not reported, first token {i % 1000 + 1} ms\n"
        r = latency.Report()
        r.read(lines())
        stats = r.result()["first_token"]["unknown"]
        self.assertEqual((stats["count"], stats["p50"], stats["max"]), (200000, 500, 1000))


PERF_LOG = """\
2026-11-04T10:00:00Z INFO perf turn.prep 120.5 ms budget 150.0 tool=x
2026-11-04T10:00:01Z NOTICE perf turn.prep 300.0 ms budget 150.0
2026-11-04T10:00:02Z NOTICE perf turn.prep 400.0 ms budget 150.0 k=v w=1
2026-11-04T10:00:03Z INFO perf tool.call 60 ms tool=read_file
2026-11-04T10:00:04Z INFO perf bogus line
"""


class PerfTests(unittest.TestCase):
    def test_spans_get_percentiles_a_budget_and_an_over_budget_count(self):
        perf = report(PERF_LOG)["perf"]
        prep = perf["turn.prep"]
        self.assertEqual((prep["count"], prep["p50"], prep["p95"], prep["max"], prep["budget"], prep["over_budget"]), (3, 300.0, 400.0, 400.0, 150.0, 2))
        call = perf["tool.call"]
        self.assertEqual((call["count"], call["max"], call["budget"], call["over_budget"]), (1, 60.0, None, 0))
        self.assertNotIn("bogus", perf)

    def test_markdown_lists_the_spans_and_an_empty_log_has_no_perf_section(self):
        text = latency.render(report(PERF_LOG))
        self.assertIn("| turn.prep | 3 | 300.0 | 400.0 | 400.0 | 150.0 | 2 |", text)
        self.assertIn("| tool.call | 1 | 60.0 | 60.0 | 60.0 | n/a | 0 |", text)
        self.assertNotIn("Perf spans", latency.render(report("")))
        self.assertEqual(report("")["perf"], {})

    def test_the_check_names_only_spans_whose_p95_is_over_budget(self):
        self.assertEqual(latency.over_budget_spans(report(PERF_LOG)), ["turn.prep"])
        fine = "2026-11-04T10:00:00Z INFO perf turn.prep 100.0 ms budget 150.0\n"
        self.assertEqual(latency.over_budget_spans(report(fine)), [])


class CliTests(unittest.TestCase):
    def run_cli(self, *args):
        env = dict(os.environ, PYTHONDONTWRITEBYTECODE="1")
        return subprocess.run([sys.executable, "-I", str(HERE / "latency.py"), *args], capture_output=True, text=True, env=env)

    def test_markdown_to_stdout_and_json_to_a_file(self):
        with tempfile.TemporaryDirectory() as folder:
            log, out = Path(folder) / "rick.log", Path(folder) / "out.json"
            log.write_text(FIXTURE)
            done = self.run_cli(str(log), "--json", str(out))
            self.assertEqual(done.returncode, 0, done.stderr)
            self.assertIn("| anthropic claude-haiku-5-5 | 2 | 800 | 1200 | 1200 | 2 | 0 |", done.stdout)
            self.assertEqual(json.loads(out.read_text())["end_to_end_voice"]["all"]["count"], 2)

    def test_json_dash_prints_json_and_two_logs_are_read_in_order(self):
        with tempfile.TemporaryDirectory() as folder:
            first, second = Path(folder) / "rick.log.1", Path(folder) / "rick.log"
            first.write_text(TURN.splitlines()[0] + "\n")
            second.write_text("\n".join(TURN.splitlines()[1:]) + "\n")
            done = self.run_cli(str(first), str(second), "--json", "-")
            self.assertEqual(json.loads(done.stdout)["end_to_end_voice"]["all"]["p50"], 1750)

    def test_a_missing_log_exits_two_and_an_empty_one_exits_zero(self):
        with tempfile.TemporaryDirectory() as folder:
            self.assertEqual(self.run_cli(str(Path(folder) / "missing.log")).returncode, 2)
            empty = Path(folder) / "empty.log"
            empty.write_text("")
            done = self.run_cli(str(empty))
            self.assertEqual(done.returncode, 0)
            self.assertIn("0 log line(s)", done.stdout)

    def test_check_exits_three_on_a_p95_over_budget_and_zero_otherwise(self):
        with tempfile.TemporaryDirectory() as folder:
            log = Path(folder) / "rick.log"
            log.write_text(PERF_LOG)
            done = self.run_cli(str(log), "--check")
            self.assertEqual(done.returncode, 3)
            self.assertIn("turn.prep", done.stderr)
            self.assertEqual(self.run_cli(str(log)).returncode, 0)
            log.write_text(FIXTURE)
            self.assertEqual(self.run_cli(str(log), "--check").returncode, 0)

    def test_a_bad_window_exits_two(self):
        self.assertEqual(self.run_cli("--since", "yesterday-ish").returncode, 2)


if __name__ == "__main__":
    unittest.main()
