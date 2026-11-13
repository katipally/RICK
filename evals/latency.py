"""Latency report from rick.log: model first token, first spoken sentence, first audio, an end to end voice estimate, and Perf spans.

Usage: python3 evals/latency.py [LOG ...] [--since WHEN] [--until WHEN] [--json PATH|-] [--max-gap SECONDS] [--check]
LOG defaults to ~/.rick/logs/rick.log; pass rick.log.1 before rick.log to cover a rotation. WHEN is an ISO date or time (UTC when
it has no offset) or an age such as 90m, 24h, 7d. --since is inclusive, --until exclusive. --json PATH also writes the JSON report,
and --json - prints it instead of the Markdown. The log is read once, line by line. Exit code: 0, 2 when a log cannot be read, or 3 with
--check when a Perf span's p95 is over the budget its own log lines carry (the Swift side, RickLimits.Budget, owns every budget).

Lines the report reads (Packages/RickKit/Sources/RChat/TurnLoop.swift, VoiceApprovals.swift, App/Voice/*), each ending with
", turn <id>" when the turn has a task id, and the two model round lines also with ", round <n>":
  model round on <provider> <model>, tools N, mode M
  model round finished|failed|cancelled: ..., first token N ms|never
  Spoken reply: first sentence queued N ms after the first token
  Natural voice|System voice: first audio N ms after the first line was queued
  perf <span> <ms> ms [budget <ms>] [k=v ...]   (Packages/RickKit/Sources/RHome/Perf.swift; logged at 50 ms or more, over budget, or always with RICK_PERF=all)

Lines that carry a turn id are joined by it: a round end to its start by (turn, round), and a spoken reply and its first audio
to each other by turn. Lines without one (older logs, a resumed turn, progress phrases) fall back to order among themselves: the model round that
is open when "Spoken reply" is logged, that line, then the first voice line after it. A voice line more than --max-gap seconds
after its "Spoken reply" is not joined to it by order (log times are whole seconds), and voice lines logged for a progress phrase,
not a reply, stay unjoined. The estimate is first token + first sentence queued + first audio. It starts when the model round
starts, so it leaves out speech recognition and the wait after you stop talking.
"""
import argparse
import json
import math
import re
import sys
from array import array
from collections import OrderedDict, defaultdict
from datetime import datetime, timedelta, timezone
from pathlib import Path

DEFAULT_LOG = Path.home() / ".rick" / "logs" / "rick.log"
MAX_GAP = 30
RECENT_TURNS = 256
STAMP = "%Y-%m-%dT%H:%M:%SZ"
LINE = re.compile(r"^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ) [A-Z]+ (.*)$")
TAG = r"(?:, turn (?P<turn>[^\s,]+))?(?:, round (?P<round>\d+))?\s*$"
ROUND_START = re.compile(r"^model round on (.+?), tools \d+, mode .*?" + TAG)
ROUND_END = re.compile(r"^model round(?: (finished|failed|cancelled))?: .*first token (never|[\d.,\s\u00a0\u202f]+?\s*ms)" + TAG)
SENTENCE = re.compile(r"^Spoken reply: first sentence queued (\d+) ms after the first token(?:, turn (?P<turn>[^\s,]+))?\s*$")
AUDIO = re.compile(r"^(Natural|System) voice: first audio (\d+) ms after the first line was queued(?:, turn (?P<turn>[^\s,]+))?(?:, round \d+)?\s*$")
PERF = re.compile(r"^perf (\S+) (\d+(?:\.\d+)?) ms(?: budget (\d+(?:\.\d+)?))?(?: (.*))?$")
AGE = re.compile(r"^(\d+)([mhd])$")


def stamp_of(when, now=None):
    """The log's own timestamp format for an ISO date or time, or for an age back from now. Those strings sort in time order."""
    now = now or datetime.now(timezone.utc)
    age = AGE.match(when)
    if age:
        return (now - timedelta(**{{"m": "minutes", "h": "hours", "d": "days"}[age[2]]: int(age[1])})).strftime(STAMP)
    moment = datetime.fromisoformat(when.replace("Z", "+00:00"))
    return (moment if moment.tzinfo else moment.replace(tzinfo=timezone.utc)).astimezone(timezone.utc).strftime(STAMP)


def seconds_between(earlier, later):
    return (datetime.strptime(later, STAMP) - datetime.strptime(earlier, STAMP)).total_seconds()


def percentile(sorted_values, fraction):
    """Nearest rank: always a value that was measured. With few samples p95 equals the max."""
    return sorted_values[max(math.ceil(fraction * len(sorted_values)) - 1, 0)]


def summarize(values):
    ordered = sorted(values)
    if not ordered:
        return {"count": 0, "p50": None, "p95": None, "max": None}
    return {"count": len(ordered), "p50": percentile(ordered, 0.5), "p95": percentile(ordered, 0.95), "max": ordered[-1]}


class Report:
    """Millisecond samples kept as machine ints, 8 bytes each, so memory grows with matching lines, never with log size.
    The tables that join lines by turn id hold at most RECENT_TURNS entries each."""

    def __init__(self, max_gap=MAX_GAP):
        self.max_gap = max_gap
        self.first_token = defaultdict(lambda: array("q"))
        self.rounds = defaultdict(int)
        self.no_first_token = defaultdict(int)
        self.sentence = array("q")
        self.audio = defaultdict(lambda: array("q"))
        self.turns = defaultdict(lambda: array("q"))
        self.perf = defaultdict(lambda: array("d"))
        self.perf_budget = {}
        self.perf_over = defaultdict(int)
        self.turn_count = self.incomplete = self.unjoined_audio = 0
        self.lines = 0
        self.round = None
        self.turn = None
        self.open_rounds = OrderedDict()
        self.latest_round = OrderedDict()
        self.spoken = OrderedDict()

    def count_turn(self, turn):
        self.turn_count += 1
        parts = (turn["round"]["first_token"], turn["sentence"], turn["audio"])
        if None in parts:
            self.incomplete += 1
        else:
            self.turns[turn["voice"]].append(sum(parts))

    def finish_turn(self):
        """Counts the spoken turns still waiting, oldest first."""
        if self.turn and not self.turn["id"]:
            self.count_turn(self.turn)
        self.turn = None
        while self.spoken:
            self.count_turn(self.spoken.popitem(last=False)[1])

    @staticmethod
    def keep(table, key, value, on_evict=None):
        table[key] = value
        table.move_to_end(key)
        while len(table) > RECENT_TURNS:
            old = table.popitem(last=False)[1]
            if on_evict:
                on_evict(old)

    def feed(self, stamp, message):
        if message.startswith("model round on "):
            found = ROUND_START.match(message)
            if found:
                self.round = {"label": found[1], "first_token": None, "closed": False}
                if found["turn"]:
                    self.keep(self.open_rounds, (found["turn"], found["round"]), self.round)
                    self.keep(self.latest_round, found["turn"], self.round)
        elif message.startswith("model round"):
            self.end_round(message)
        elif message.startswith("Spoken reply:"):
            found = SENTENCE.match(message)
            if found:
                self.start_turn(stamp, int(found[1]), found["turn"])
        elif message.startswith("perf "):
            found = PERF.match(message)
            if found:
                self.add_perf(found[1], float(found[2]), found[3])
        elif "voice: first audio" in message:
            found = AUDIO.match(message)
            if found:
                self.join_audio(stamp, found[1], int(found[2]), found["turn"])

    def add_perf(self, name, ms, budget):
        self.perf[name].append(ms)
        if budget:
            self.perf_budget[name] = float(budget)
            if ms > float(budget):
                self.perf_over[name] += 1

    def start_turn(self, stamp, sentence, turn_id):
        if self.turn and not self.turn["id"]:
            self.count_turn(self.turn)
        self.sentence.append(sentence)
        round_ = (turn_id and self.latest_round.get(turn_id)) or self.round or {"label": "unknown", "first_token": None, "closed": True}
        self.turn = {"id": turn_id, "round": round_, "sentence": sentence, "audio": None, "voice": None, "at": stamp}
        if turn_id:
            if turn_id in self.spoken:
                self.count_turn(self.spoken.pop(turn_id))
            self.keep(self.spoken, turn_id, self.turn, self.count_turn)

    def join_audio(self, stamp, voice, ms, turn_id):
        self.audio[voice].append(ms)
        turn = self.spoken.get(turn_id) if turn_id else None
        exact = turn is not None
        if not turn_id and self.turn and not self.turn["id"]:
            turn = self.turn
        if turn and turn["audio"] is None and (exact or seconds_between(turn["at"], stamp) <= self.max_gap):
            turn["audio"], turn["voice"] = ms, voice
        else:
            self.unjoined_audio += 1

    def end_round(self, message):
        found = ROUND_END.match(message)
        if not found:
            return
        turn_id = found["turn"]
        if turn_id:
            round_ = self.open_rounds.pop((turn_id, found["round"]), None) or {"label": "unknown"}
        else:
            round_ = self.round or {"label": "unknown"}
        if round_ is self.round or not turn_id:
            self.round = None
        label = round_["label"]
        self.rounds[label] += 1
        if found[2] == "never":
            self.no_first_token[label] += 1
        else:
            round_["first_token"] = int(re.sub(r"\D", "", found[2]))
            self.first_token[label].append(round_["first_token"])

    def read(self, lines, since=None, until=None):
        for line in lines:
            found = LINE.match(line)
            if not found or (since and found[1] < since) or (until and found[1] >= until):
                continue
            self.lines += 1
            self.feed(found[1], found[2])

    def result(self):
        self.finish_turn()
        voices = sorted(set(self.audio) | set(self.turns))
        return {
            "schema": 1, "unit": "ms", "lines_read": self.lines,
            "first_token": {label: {**summarize(self.first_token[label]), "rounds": self.rounds[label],
                                    "no_first_token": self.no_first_token[label]}
                            for label in sorted(set(self.rounds))},
            "first_token_to_sentence_queued": summarize(self.sentence),
            "sentence_queued_to_first_audio": {voice: summarize(self.audio[voice]) for voice in voices},
            "end_to_end_voice": {
                "all": summarize([v for samples in self.turns.values() for v in samples]),
                **{voice: summarize(self.turns[voice]) for voice in voices},
                "spoken_turns": self.turn_count, "incomplete_turns": self.incomplete, "unjoined_audio_lines": self.unjoined_audio,
            },
            "perf": {name: {**summarize(self.perf[name]), "budget": self.perf_budget.get(name), "over_budget": self.perf_over[name]}
                     for name in sorted(self.perf)},
        }


def cell(value):
    return "n/a" if value is None else str(value)


def row(name, stats, *extra):
    return f"| {name} | {stats['count']} | {cell(stats['p50'])} | {cell(stats['p95'])} | {cell(stats['max'])} |" + "".join(f" {e} |" for e in extra)


def over_budget_spans(result):
    """Names of Perf spans whose p95 is over the budget their lines carry."""
    return [name for name, stats in result["perf"].items() if stats["budget"] is not None and stats["p95"] > stats["budget"]]


def render(result):
    head = "| Measure | n | p50 ms | p95 ms | max ms |"
    rule = "| --- | ---: | ---: | ---: | ---: |"
    lines = ["# Rick latency", "", f"{result['lines_read']} log line(s) in the window. Percentiles are nearest rank over measured samples.", "",
             "## Time to first token, per provider and model", "", head[:-1] + "| rounds | no token |", rule[:-1] + "| ---: | ---: |"]
    lines += [row(label, stats, stats["rounds"], stats["no_first_token"]) for label, stats in result["first_token"].items()]
    if not result["first_token"]:
        lines.append("| no model rounds | 0 | n/a | n/a | n/a | 0 | 0 |")
    voices = result["sentence_queued_to_first_audio"]
    e2e = result["end_to_end_voice"]
    lines += ["", "## Voice", "", head, rule, row("first token to first sentence queued", result["first_token_to_sentence_queued"])]
    lines += [row(f"first sentence queued to first audio, {voice} voice", stats) for voice, stats in voices.items()]
    lines += [row("end to end voice estimate, all", e2e["all"])]
    lines += [row(f"end to end voice estimate, {voice} voice", e2e[voice]) for voice in voices]
    lines += ["", f"Spoken turns {e2e['spoken_turns']}, without every part {e2e['incomplete_turns']}, audio lines not joined to a turn "
              f"{e2e['unjoined_audio_lines']}. The estimate is first token + first sentence queued + first audio, counted from the "
              "start of the model round, so it excludes speech recognition and end-of-speech detection.", ""]
    if result["perf"]:
        lines += ["## Perf spans", "", "Only spans that ran 50 ms or more, went over budget, or were logged with RICK_PERF=all are counted.", "",
                  "| Span | n | p50 ms | p95 ms | max ms | budget ms | over budget |", "| --- | ---: | ---: | ---: | ---: | ---: | ---: |"]
        for name, stats in result["perf"].items():
            budget = "n/a" if stats["budget"] is None else f"{stats['budget']:.1f}"
            lines.append(f"| {name} | {stats['count']} | {stats['p50']:.1f} | {stats['p95']:.1f} | {stats['max']:.1f} | {budget} | {stats['over_budget']} |")
        lines.append("")
    return "\n".join(lines)


def main(argv=None):
    parser = argparse.ArgumentParser(description="Latency report from rick.log.")
    parser.add_argument("logs", nargs="*", type=Path, help=f"log files, oldest first (default: {DEFAULT_LOG})")
    parser.add_argument("--since", help="start of the window, inclusive: ISO date or time, or an age such as 24h")
    parser.add_argument("--until", help="end of the window, exclusive")
    parser.add_argument("--json", dest="json_out", help="also write the JSON report to this path; - prints JSON instead of Markdown")
    parser.add_argument("--max-gap", type=int, default=MAX_GAP, help="seconds a voice line may trail its spoken reply line and still join it")
    parser.add_argument("--check", action="store_true", help="exit 3 when a Perf span's p95 is over its budget")
    args = parser.parse_args(argv)
    try:
        since = stamp_of(args.since) if args.since else None
        until = stamp_of(args.until) if args.until else None
    except ValueError as error:
        print(f"latency.py: bad time window: {error}", file=sys.stderr)
        return 2
    report = Report(args.max_gap)
    for path in args.logs or [DEFAULT_LOG]:
        try:
            with open(path, encoding="utf-8", errors="replace") as handle:
                report.read(handle, since, until)
        except OSError as error:
            print(f"latency.py: {error}", file=sys.stderr)
            return 2
    result = report.result()
    if args.json_out and args.json_out != "-":
        Path(args.json_out).write_text(json.dumps(result, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(result, indent=2) if args.json_out == "-" else render(result))
    over = over_budget_spans(result) if args.check else []
    if over:
        print(f"latency.py: p95 over budget: {', '.join(over)}", file=sys.stderr)
    return 3 if over else 0


if __name__ == "__main__":
    sys.exit(main())
