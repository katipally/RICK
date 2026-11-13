"""Offline dictation eval: STT word error rate and text post-processing checks. See evals/README.md."""
import argparse
import json
import os
import re
import shlex
import shutil
import statistics
import subprocess
import sys
import tempfile
from datetime import date
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
DEFAULT_VOICES = ["Samantha", "Daniel", "Karen"]
SKIP_CODES = {3: "Speech permission missing", 4: "speech model not installed", 5: "locale unsupported"}
FILLERS = {"um", "uh", "erm", "hmm"}
ONES = "zero one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen".split()
TENS = "_ _ twenty thirty forty fifty sixty seventy eighty ninety".split()
TIMEOUT = 120


def number_words(n):
    if n < 20:
        return ONES[n]
    if n < 100:
        return TENS[n // 10] + (" " + ONES[n % 10] if n % 10 else "")
    if n < 1000:
        return ONES[n // 100] + " hundred" + (" " + number_words(n % 100) if n % 100 else "")
    if n < 1_000_000:
        return number_words(n // 1000) + " thousand" + (" " + number_words(n % 1000) if n % 1000 else "")
    return " ".join(ONES[int(d)] for d in str(n))


def normalize(text):
    """Lowercase words with punctuation, fillers and number formatting removed, so '3:30' and 'three thirty' compare equal."""
    text = text.lower().replace("@", " at ").replace("%", " percent ").replace("/", " slash ")
    text = re.sub(r"(?<=\d),(?=\d{3})", "", text)
    text = re.sub(r"(?<=\d):(?=\d)", " ", text)
    text = re.sub(r"(?<=\w)\.(?=\w)", " dot ", text)
    text = re.sub(r"\d+", lambda m: " " + number_words(int(m.group())) + " ", text)
    return [w for w in re.findall(r"[a-z]+(?:'[a-z]+)?", text.replace("’", "'")) if w not in FILLERS]


def edit_distance(ref, hyp):
    """Levenshtein distance over word lists, O(len(ref) * len(hyp)) time, O(len(hyp)) memory."""
    row = list(range(len(hyp) + 1))
    for i, r in enumerate(ref, 1):
        prev, row[0] = row[0], i
        for j, h in enumerate(hyp, 1):
            prev, row[j] = row[j], min(row[j] + 1, row[j - 1] + 1, prev + (r != h))
    return row[-1]


def wer(reference, hypothesis):
    """(errors, reference word count, rate). An empty reference scores 0 against empty text and 1 otherwise."""
    ref, hyp = normalize(reference), normalize(hypothesis)
    errors = edit_distance(ref, hyp)
    return errors, len(ref), (errors / len(ref) if ref else float(bool(hyp)))


def vocab_hit_rate(vocabulary, hypothesis):
    """Share of vocabulary terms that appear as a word sequence in the hypothesis, or None with no vocabulary."""
    hyp = normalize(hypothesis)
    terms = [t for t in (normalize(v) for v in vocabulary) if t]
    if not terms:
        return None
    found = sum(any(hyp[i:i + len(t)] == t for i in range(len(hyp) - len(t) + 1)) for t in terms)
    return found / len(terms)


def available_voices(requested):
    out = subprocess.run(["say", "-v", "?"], capture_output=True, text=True).stdout
    names = [m.group(1) for m in (re.match(r"^(.+?)\s+[a-z]{2}_[A-Z]{2}\s+#", line) for line in out.splitlines()) if m]
    names += [n.split(" (")[0] for n in names]
    return [v for v in requested if v in names], [v for v in requested if v not in names]


def select_cases(cases, spec):
    if not spec:
        return cases
    if spec.isdigit():
        return cases[:int(spec)]
    wanted = set(spec.split(","))
    return [c for c in cases if c["id"] in wanted]


def synthesize(text, voice, path):
    r = subprocess.run(["say", "-v", voice, "-o", str(path), "--data-format=LEI16@16000", text], capture_output=True, text=True)
    return r.returncode == 0 and path.exists()


def transcribe(helper, wav, vocabulary, locale):
    """Returns (text, None) or (None, reason). Exit codes 3, 4 and 5 are skips; anything else is an error."""
    cmd = [str(helper), "--file", str(wav), "--locale", locale]
    if vocabulary:
        cmd += ["--vocab", ",".join(vocabulary)]
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=TIMEOUT)
    except subprocess.TimeoutExpired:
        return None, "error: helper timed out"
    if r.returncode in (-6, 134):
        return None, "skip: Speech permission missing (helper aborted by TCC; run from an app that has the permission)"
    if r.returncode in SKIP_CODES:
        return None, "skip: " + SKIP_CODES[r.returncode]
    if r.returncode != 0:
        return None, "error: " + (r.stderr.strip() or f"exit {r.returncode}")[:200]
    try:
        return json.loads(r.stdout)["text"], None
    except (ValueError, KeyError):
        return None, "error: bad helper output"


def score_case(case, text, vocabulary):
    errors, words, rate = wer(case["reference"], text)
    return {"text": text, "errors": errors, "words": words, "wer": rate, "vocab_hit": vocab_hit_rate(vocabulary, text)}


def mean(values):
    values = [v for v in values if v is not None]
    return statistics.fmean(values) if values else None


def run_postprocess(command, case):
    env = {"RICK_EVAL_KIND": case["kind"], "RICK_EVAL_VOCAB": json.dumps(case.get("vocabulary", [])), "RICK_EVAL_SHORTCUTS": json.dumps(case.get("shortcuts", {})), "RICK_EVAL_CONTEXT": json.dumps(case.get("context"))}
    try:
        r = subprocess.run(shlex.split(command), input=case["input"], capture_output=True, text=True, timeout=TIMEOUT, env={**os.environ, **env})
    except (subprocess.TimeoutExpired, OSError) as e:
        return {"status": "error", "detail": str(e)}
    if r.returncode != 0:
        return {"status": "error", "detail": r.stderr.strip()[:200] or f"exit {r.returncode}"}
    return {"status": "pass" if r.stdout == case["expected"] else "fail", "got": r.stdout}


def build_report(stt_rows, post_rows, meta):
    """stt_rows: one per (case, voice) with `base` and optional `vocab` score dicts or {"skipped": reason}. post_rows: dicts with `kind` and `status`."""
    scored = [r for r in stt_rows if "wer" in r["base"]]
    vocab = [r for r in scored if "wer" in r.get("vocab", {})]
    by_category = {}
    for r in scored:
        by_category.setdefault(r["category"], []).append(r)
    total_words = sum(r["base"]["words"] for r in scored)
    report = {
        **meta,
        "stt": {
            "rows": stt_rows,
            "scored": len(scored),
            "skipped": sorted({r["base"]["skipped"] for r in stt_rows if "skipped" in r["base"]}),
            "wer_pooled": sum(r["base"]["errors"] for r in scored) / total_words if total_words else None,
            "wer_mean": mean(r["base"]["wer"] for r in scored),
            "by_category": {c: mean(r["base"]["wer"] for r in rs) for c, rs in sorted(by_category.items())},
            "vocab": {
                "cases": len(vocab),
                "wer_base": mean(r["base"]["wer"] for r in vocab),
                "wer_vocab": mean(r["vocab"]["wer"] for r in vocab),
                "wer_delta": mean(r["vocab"]["wer"] - r["base"]["wer"] for r in vocab),
                "hit_base": mean(r["base"]["vocab_hit"] for r in vocab),
                "hit_vocab": mean(r["vocab"]["vocab_hit"] for r in vocab),
            },
        },
        "postprocess": {
            "rows": post_rows,
            "pass": sum(r["status"] == "pass" for r in post_rows),
            "fail": sum(r["status"] == "fail" for r in post_rows),
            "pending": sum(r["status"] == "pending" for r in post_rows),
            "error": sum(r["status"] == "error" for r in post_rows),
        },
    }
    return report


def pct(value):
    return "n/a" if value is None else f"{value * 100:.1f}%"


def render_table(report):
    stt, post = report["stt"], report["postprocess"]
    lines = ["STT (floor: synthesized audio is cleaner than real speech)"]
    if not stt["scored"]:
        lines.append("  skipped: " + ("; ".join(stt["skipped"]) or "no cases"))
    else:
        lines.append(f"  scored {stt['scored']}  WER pooled {pct(stt['wer_pooled'])}  mean {pct(stt['wer_mean'])}")
        lines += [f"  {c:<10} {pct(w)}" for c, w in stt["by_category"].items()]
        v = stt["vocab"]
        if v["cases"]:
            lines.append(f"  vocabulary ({v['cases']} cases): WER {pct(v['wer_base'])} -> {pct(v['wer_vocab'])}  delta {pct(v['wer_delta'])}  hit {pct(v['hit_base'])} -> {pct(v['hit_vocab'])}")
    lines.append(f"Post-processing: {post['pass']} pass, {post['fail']} fail, {post['error']} error, {post['pending']} pending")
    lines += [f"  FAIL {r['id']}: expected {r['expected']!r} got {r.get('got')!r}" for r in post["rows"] if r["status"] == "fail"]
    return "\n".join(lines)


def unique_path(path):
    n, candidate = 1, path
    while candidate.exists():
        n += 1
        candidate = path.with_name(f"{path.stem}-{n}{path.suffix}")
    return candidate


def build_helper(tmp):
    helper = tmp / "eval-stt"
    r = subprocess.run([str(ROOT / "scripts" / "prepare-stt-helper.sh"), str(helper)], capture_output=True, text=True)
    return helper if r.returncode == 0 else None, r.stderr.strip()[-300:]


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--cases", help="N for the first N cases, or comma separated ids (applies to STT and post-processing)")
    p.add_argument("--voice", default=",".join(DEFAULT_VOICES), help="comma separated say voices; missing ones are skipped")
    p.add_argument("--runs", type=int, default=1, help="transcriptions per case and voice, averaged")
    p.add_argument("--locale", default="en-US")
    p.add_argument("--corpus", type=Path, default=HERE / "corpus.json")
    p.add_argument("--postprocess-cmd", help="command that maps stdin text to stdout text; see evals/README.md")
    p.add_argument("--helper", type=Path, help="prebuilt eval-stt binary; built into a temp dir when omitted")
    p.add_argument("--out", type=Path, help="JSON report path (default evals/results/dictation-DATE.json, never overwritten)")
    args = p.parse_args(argv)
    if args.runs < 1:
        p.error("--runs must be at least 1")

    corpus = json.loads(args.corpus.read_text())
    stt_cases = select_cases(corpus.get("stt", []), args.cases)
    post_cases = select_cases(corpus.get("postprocess", []), args.cases)
    voices, missing = available_voices([v.strip() for v in args.voice.split(",") if v.strip()])
    for v in missing:
        print(f"voice {v} not installed, skipped", file=sys.stderr)

    tmp = Path(tempfile.mkdtemp(prefix="rick-eval-dictation-"))
    stt_rows = []
    try:
        helper, build_error = (args.helper, "") if args.helper else (None, "")
        if stt_cases and voices and not helper:
            helper, build_error = build_helper(tmp)
        reason = None if helper else ("no voices available" if stt_cases and not voices else "helper build failed: " + build_error if stt_cases else "no cases")
        for case in stt_cases if helper else []:
            vocabulary = case.get("vocabulary", [])
            for voice in voices:
                wav = tmp / f"{case['id']}-{voice}.wav"
                if not synthesize(case.get("spoken", case["reference"]), voice, wav):
                    stt_rows.append({"id": case["id"], "category": case["category"], "voice": voice, "base": {"skipped": f"say failed for {voice}"}})
                    continue
                row = {"id": case["id"], "category": case["category"], "voice": voice}
                for key, vocab in (("base", []), ("vocab", vocabulary)):
                    if key == "vocab" and not vocabulary:
                        continue
                    outcomes = [transcribe(helper, wav, vocab, args.locale) for _ in range(args.runs)]
                    errors = [e for _, e in outcomes if e]
                    if errors:
                        row[key] = {"skipped": errors[0]}
                        break
                    scores = [score_case(case, t, vocabulary) for t, _ in outcomes]
                    row[key] = {**scores[-1], "errors": mean(s["errors"] for s in scores), "wer": mean(s["wer"] for s in scores), "vocab_hit": mean(s["vocab_hit"] for s in scores)}
                stt_rows.append(row)
                wav.unlink(missing_ok=True)
                if "skipped" in row["base"] and row["base"]["skipped"].startswith("skip:"):
                    break
            if stt_rows and "skipped" in stt_rows[-1]["base"] and stt_rows[-1]["base"]["skipped"].startswith("skip:"):
                break
        if not stt_rows and stt_cases:
            stt_rows = [{"id": "-", "category": "-", "voice": "-", "base": {"skipped": reason or "no cases"}}]
    finally:
        shutil.rmtree(tmp, ignore_errors=True)

    post_rows = []
    for case in post_cases:
        result = run_postprocess(args.postprocess_cmd, case) if args.postprocess_cmd else {"status": "pending"}
        post_rows.append({"id": case["id"], "kind": case["kind"], "expected": case["expected"], **result})

    meta = {"date": date.today().isoformat(), "voices": voices, "voices_missing": missing, "runs": args.runs, "locale": args.locale}
    report = build_report(stt_rows, post_rows, meta)
    out = unique_path(args.out or ROOT / "evals" / "results" / f"dictation-{meta['date']}.json")
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n")
    print(render_table(report))
    print(f"report: {out}")
    return 1 if report["postprocess"]["fail"] or report["postprocess"]["error"] else 0


if __name__ == "__main__":
    sys.exit(main())
