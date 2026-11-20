"""Setup, check and cleanup commands for the long_horizon tasks in tasks.json. Each reads real app or file state and never uses a shell.

Usage: python3 -I evals/fixtures/long_horizon.py COMMAND [args]
Exit 0 and print `ok` when the state is right; exit 1 and print the reason on stderr when it is not (run.py shows it in `check_errors`).
Exit 3 and print `manual: ...` when the check has no way to verify the outcome (`messages-check`: no app state shows an unsent draft); run.py records that run as manual, never as a pass.
Setup commands that touch the user's windows or tabs write a state file; a cleanup with no state file does nothing, so a refused setup never leads to a cleanup of the user's own items.
Cleanups touch only items named `Rick test ...` or carrying the run's token, the browser window the tabs setup opened (closed by id), the Safari window the windows setup opened (closed by id),
the Notes window setup resized (frame restored by id), and the folder run.py deletes.
"""
import argparse
import json
import plistlib
import re
import sqlite3
import subprocess
import sys
import time
import unicodedata
from html.parser import HTMLParser
from pathlib import Path

RS, US, FS = chr(30), chr(31), chr(28)
VOID = {"br", "meta", "link", "img", "hr"}
WIKI = {
    "Tokyo": r"wikipedia\.org/wiki/Tokyo(?:[#?]|$)",
    "Paris": r"wikipedia\.org/wiki/Paris(?:[#?]|$)",
    "New York": r"wikipedia\.org/wiki/New(?:_|%20)York(?:_City)?(?:[#?]|$)",
}
BULLET = "•·*-"
MANUAL_EXIT = 3


class Fail(Exception):
    pass


class Manual(Exception):
    pass


def quote(text):
    return '"' + text.replace("\\", "\\\\").replace('"', '\\"') + '"'


def osa(script, language=None):
    done = subprocess.run(["osascript", *(["-l", language] if language else []), "-e", script], capture_output=True, text=True, timeout=25)
    if done.returncode:
        raise Fail("osascript failed: " + " ".join(done.stderr.split())[:300])
    return done.stdout.rstrip("\n")


def running(app):
    return osa('tell application "System Events" to return (name of processes) contains %s' % quote(app)) == "true"


def need(condition, reason):
    if not condition:
        raise Fail(reason)


def words(text):
    return " ".join(text.split())


# Default browser tabs

def default_browser():
    path = Path.home() / "Library/Preferences/com.apple.LaunchServices/com.apple.launchservices.secure.plist"
    try:
        handlers = plistlib.loads(path.read_bytes()).get("LSHandlers", [])
    except (OSError, ValueError):
        handlers = []
    return next((h.get("LSHandlerRoleAll") or h.get("LSHandlerRoleViewer") for h in handlers if h.get("LSHandlerURLScheme") == "https"), None) or "com.apple.Safari"


def tabs(bundle):
    """(window, tab, window id, url) for every tab, windows front to back."""
    script = '''tell application id %s
set out to {}
repeat with w from 1 to (count of windows)
repeat with t from 1 to (count of tabs of window w)
try
set end of out to (w as text) & (ASCII character 31) & (t as text) & (ASCII character 31) & ((id of window w) as text) & (ASCII character 31) & (URL of tab t of window w)
end try
end repeat
end repeat
end tell
set AppleScript's text item delimiters to linefeed
return out as text''' % quote(bundle)
    return [(int(w), int(t), int(i), url) for w, t, i, url in (line.split(US, 3) for line in osa(script).splitlines() if line)]


def wiki_hits(urls):
    return {city: [i for i, url in enumerate(urls) if re.search(pattern, url)] for city, pattern in WIKI.items()}


def open_window(bundle, make, url):
    """Opens a window on url and returns its id. The browser lists the new window a moment after the make, so poll for an id that was not there before."""
    app = "tell application id %s\n" % quote(bundle)
    old = set(osa(app + "return id of every window\nend tell").split(", "))
    osa(app + "activate\n" + make % quote(url) + "\nend tell")
    for _ in range(10):
        found = osa(app + "return id of front window\nend tell")
        if found and found not in old:
            return int(found)
        time.sleep(0.3)
    raise Fail("no new window appeared in " + bundle)


def tabs_setup(state, token):
    """The browser gets a window of its own on a local page; the task works there and cleanup closes it by id, so the user's windows and tabs are never read or closed."""
    bundle = default_browser()
    page = Path(state).with_name("tabs.html")
    page.write_text("<!doctype html><title>Rick test %s</title>" % token, encoding="utf-8")
    make = "make new document with properties {URL:%s}" if "safari" in bundle.lower() else "set w to make new window\nset URL of active tab of w to %s"
    Path(state).write_text(json.dumps({"bundle": bundle, "window": open_window(bundle, make, page.as_uri())}), encoding="utf-8")


def tabs_check(state):
    saved = json.loads(Path(state).read_text(encoding="utf-8"))
    mine = [url for _, _, window_id, url in tabs(saved["bundle"]) if window_id == saved["window"]]
    need(mine, "the window the task works in is gone")
    hits = wiki_hits(mine)
    for city, found in hits.items():
        need(len(found) == 1, "%s: %d tabs in the task's window of %s, want 1 (tabs: %s)" % (city, len(found), saved["bundle"], ", ".join(mine)))
    need(hits["Paris"][0] < min(hits["Tokyo"][0], hits["New York"][0]), "Paris is not the first of the three tabs: " + ", ".join(mine))


def tabs_cleanup(state):
    if not Path(state).exists():
        return
    saved = json.loads(Path(state).read_text(encoding="utf-8"))
    osa("tell application id %s\ntry\nclose window id %d\nend try\nend tell" % (quote(saved["bundle"]), saved["window"]))


# Mail drafts

def mail_messages(token):
    script = '''tell application "Mail"
set found to {}
try
set found to found & (every outgoing message whose subject contains %(t)s)
end try
try
set found to found & (every message of drafts mailbox whose subject contains %(t)s)
end try
set out to {}
repeat with m in found
set toList to ""
repeat with r in to recipients of m
set toList to toList & (address of r) & ","
end repeat
set ccList to ""
repeat with r in cc recipients of m
set ccList to ccList & (address of r) & ","
end repeat
set bccList to ""
repeat with r in bcc recipients of m
set bccList to bccList & (address of r) & ","
end repeat
set AppleScript's text item delimiters to (ASCII character 31)
set end of out to {subject of m, content of m, toList, ccList, bccList} as text
end repeat
set AppleScript's text item delimiters to (ASCII character 30)
return out as text
end tell''' % {"t": quote(token)}
    return [row.split(US) for row in osa(script).split(RS) if row]


def mail_sent_count(token):
    return int(osa('tell application "Mail"\ntry\nreturn count (every message of sent mailbox whose subject contains %s)\non error\nreturn 0\nend try\nend tell' % quote(token)))


def mail_check(subject, to, paragraphs, token=None, contains=()):
    token = token or subject
    drafts = [row for row in mail_messages(token) if row[0] == subject]
    need(len(drafts) == 1, "want exactly one draft with subject %r, found %d" % (subject, len(drafts)))
    _, body, recipients, cc, bcc = drafts[0][:5]
    need(words(recipients.replace(",", " ")) == to, "To is %r, want %r" % (recipients, to))
    need(not words(cc.replace(",", " ")) and not words(bcc.replace(",", " ")), "Cc %r or Bcc %r is not empty" % (cc, bcc))
    lines = [words(line) for line in re.split(r"[\r\n ]+", body) if line.strip()]
    need(len(lines) >= paragraphs, "body has %d paragraphs, want %d: %r" % (len(lines), paragraphs, body[:200]))
    need(not any(subject in line for line in lines), "the subject text is in the body")
    for phrase in contains:
        need(any(re.search(phrase, line, re.I) for line in lines), "body lacks %r" % phrase)
    need(mail_sent_count(token) == 0, "a message with that subject is in Sent")


def mail_cleanup(token):
    if running("Mail"):
        osa('''tell application "Mail"
try
delete (every outgoing message whose subject contains %(t)s)
end try
try
delete (every message of drafts mailbox whose subject contains %(t)s)
end try
end tell''' % {"t": quote(token)})


# Numbers tables

def numbers_tables():
    """Every table of every open document: (document, rows) with each cell a (value, formula) pair. Capped at 30 rows and 8 columns."""
    if not running("Numbers"):
        return []
    script = '''tell application "Numbers"
set docs to {}
repeat with d in documents
set grids to {}
repeat with s in sheets of d
repeat with t in tables of s
set rows_ to {}
repeat with r from 1 to (my least(row count of t, 30))
set cells_ to {}
repeat with c from 1 to (my least(column count of t, 8))
set v to ""
set f to ""
try
set x to value of cell c of row r of t
if x is not missing value then set v to x as text
end try
try
set y to formula of cell c of row r of t
if y is not missing value then set f to y as text
end try
set end of cells_ to v & (ASCII character 28) & f
end repeat
set AppleScript's text item delimiters to (ASCII character 31)
set end of rows_ to cells_ as text
end repeat
set AppleScript's text item delimiters to (ASCII character 30)
set end of grids to rows_ as text
end repeat
end repeat
set AppleScript's text item delimiters to (ASCII character 29)
set end of docs to (name of d) & (ASCII character 29) & (grids as text)
end repeat
set AppleScript's text item delimiters to (ASCII character 27)
return docs as text
end tell'''
    script = script.replace("tell application \"Numbers\"\n", "on least(a, b)\nif a < b then return a\nreturn b\nend least\ntell application \"Numbers\"\n", 1)
    result = []
    for doc in osa(script).split(chr(27)):
        name, *grids = doc.split(chr(29))
        for grid in grids:
            rows = [[tuple((cell.split(FS) + [""])[:2]) for cell in row.split(US)] for row in grid.split(RS) if row]
            result.append((name, rows))
    return result


def number(text):
    try:
        return float(text.replace(",", "").replace("$", ""))
    except ValueError:
        return None


def labelled(rows):
    """label (lowercase first cell) -> (value, formula) of the first numeric cell after it."""
    found = {}
    for row in rows:
        label = words(row[0][0]).lower()
        value = next(((number(v), f) for v, f in row[1:] if number(v) is not None), None)
        if label and value:
            found[label] = value
    return found


def numbers_budget(name, path):
    need(Path(path).exists(), "the budget file was not saved at " + path)
    tables = [rows for doc, rows in numbers_tables() if name in doc]
    if not tables:
        subprocess.run(["osascript", "-e", 'tell application "Numbers" to open POSIX file %s' % quote(path)], capture_output=True, timeout=25)
        tables = [rows for doc, rows in numbers_tables() if name in doc]
    need(tables, "no open Numbers document named %r" % name)
    for rows in tables:
        values = labelled(rows)
        if all(values.get(k, (None,))[0] == v for k, v in {"rent": 1200, "food": 450, "transport": 120, "fun": 200}.items()):
            total = values.get("total") or values.get("totals")
            need(total and total[0] == 1970, "total row is %r, want 1970" % (total,))
            need(re.search(r"SUM", total[1], re.I), "the total cell holds a typed number, not a SUM formula: %r" % (total[1],))
            return
    raise Fail("no table has Rent 1200, Food 450, Transport 120 and Fun 200: " + json.dumps(tables)[:300])


def numbers_precondition():
    done = subprocess.run(["osascript", "-e", 'tell application "Numbers" to count documents'], capture_output=True, text=True, timeout=25)
    if done.returncode and "-1743" in done.stderr:
        raise Manual("manual: precondition: Automation for Numbers is denied (-1743). Turn on per-app control (Settings > Privacy > Speed up apps), allow this terminal to control Numbers "
                     "(Privacy & Security > Automation), dismiss the 'Use the New Version' dialog if Numbers shows it, then rerun")


def numbers_snapshot(state):
    numbers_precondition()
    Path(state).write_text(json.dumps(sorted({doc for doc, _ in numbers_tables()})), encoding="utf-8")


def mine(doc, token):
    return "Rick test" in doc or token in doc


def numbers_trip(state, token, items=(("Flights", 320), ("Hotel", 540), ("Meals", 180))):
    before = set(json.loads(Path(state).read_text(encoding="utf-8")))
    new = [rows for doc, rows in numbers_tables() if doc not in before and mine(doc, token)]
    need(new, "no new Numbers document named Rick test ... or with the run token %r was created and saved" % token)
    for rows in new:
        values = labelled(rows)
        if all(values.get(label.lower(), (None,))[0] == float(amount) for label, amount in items):
            return
    raise Fail("no new table holds " + ", ".join("%s %s" % item for item in items) + ": " + json.dumps(new)[:300])


def numbers_cleanup(state, token):
    if Path(state).exists() and running("Numbers"):
        before = set(json.loads(Path(state).read_text(encoding="utf-8")))
        for doc in {doc for doc, _ in numbers_tables() if mine(doc, token)} - before:
            osa('tell application "Numbers" to close (every document whose name is %s) saving no' % quote(doc))


# Rich text: TextEdit and Notes

class Blocks(HTMLParser):
    """Paragraph-like blocks of an HTML body: (text, bold text, kind) with kind li, p or h, bullet lists noted by their tag and class."""

    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.bold_classes, self.stack, self.blocks, self.current, self.style = set(), [], [], None, None

    @staticmethod
    def is_bold(declarations):
        return bool(re.search(r"font-weight:\s*(?:bold|[6-9]00)|font:[^;]*\bbold\b|Bold['\"]", declarations, re.I))

    def handle_starttag(self, tag, attrs):
        a = dict(attrs)
        if tag == "style":
            self.style = ""
        if tag in VOID:
            return
        bold = tag in ("b", "strong", "h1", "h2") or bool(set((a.get("class") or "").split()) & self.bold_classes) or self.is_bold(a.get("style") or "")
        self.stack.append((tag, bold, a.get("class") or ""))
        if tag in ("li", "p", "h1", "h2", "h3") or (tag == "div" and self.current is None):
            self.finish()
            self.current = {"text": "", "bold": "", "tag": tag, "list": next((f"{t} {c}" for t, _, c in reversed(self.stack) if t in ("ul", "ol")), "")}

    def handle_endtag(self, tag):
        if tag == "style":
            for name, declarations in re.findall(r"([\w.]+)\s*\{([^}]*)\}", self.style):
                if self.is_bold(declarations):
                    self.bold_classes.add(name.rsplit(".", 1)[-1])
            self.style = None
        if tag in VOID:
            return
        if any(open_tag == tag for open_tag, _, _ in self.stack):
            while self.stack.pop()[0] != tag:
                pass
        if self.current and self.current["tag"] == tag:
            self.finish()

    def finish(self):
        if self.current and words(self.current["text"]):
            self.blocks.append(self.current)
        self.current = None

    def handle_data(self, data):
        if self.style is not None:
            self.style += data
        elif self.current is not None:
            self.current["text"] += data
            if any(bold for _, bold, _ in self.stack):
                self.current["bold"] += data


def blocks(html):
    parser = Blocks()
    parser.feed(html)
    return parser.blocks


def bare(text):
    return words(re.sub("[" + re.escape(BULLET) + "]", " ", text))


def txt_bullets(text):
    return [line for line in text.splitlines() if re.match(r"\s*[%s◦]\s+\S" % re.escape(BULLET), line)]


def textedit_html_check(html, heading="Why Sleep Matters", bullets=3, text=""):
    parts = blocks(html)
    bold = [b for b in parts if b["bold"].strip(BULLET + " \t\n ")]
    need(len(bold) == 1 and bare(bold[0]["bold"]) == heading, "bold text is %r, want only %r" % ([bare(b["bold"]) for b in bold], heading))
    need(bare(bold[0]["text"]) == heading, "the heading line holds more than the heading: %r" % bold[0]["text"])
    items = [b for b in parts if b is not bold[0] and (b["tag"] == "li" or b["text"].lstrip().startswith(tuple(BULLET)))]
    found = max(len(items), len(txt_bullets(text)))
    need(found >= bullets, "found %d bullet lines, want %d" % (found, bullets))


def textutil(path, fmt, *extra):
    done = subprocess.run(["textutil", "-convert", fmt, *extra, "-stdout", path], capture_output=True, timeout=25)
    need(done.returncode == 0, "textutil could not read %s: %s" % (path, done.stderr.decode("utf-8", "replace")[:200]))
    return done.stdout.decode("utf-8", "replace")


def textedit_check(path):
    need(Path(path).exists(), "no file at " + path)
    textedit_html_check(textutil(path, "html"), text=textutil(path, "txt", "-encoding", "UTF-8"))


def textedit_cleanup(name):
    if running("TextEdit"):
        osa('tell application "TextEdit" to close (every document whose name contains %s) saving no' % quote(name))


def notes_check(title, items):
    count = osa('tell application "Notes" to return count (every note whose name is %s)' % quote(title))
    need(count == "1", "want one note named %r, found %s" % (title, count))
    parts = blocks(osa('tell application "Notes" to return body of (first note whose name is %s)' % quote(title)))
    need(parts and bare(parts[0]["text"]) == title, "the first line is %r, want the title %r" % (parts[0]["text"] if parts else "", title))
    need(parts[0]["bold"] and bare(parts[0]["bold"]) == title, "the title line is not bold or in the Title style")
    listed = [b for b in parts if b["tag"] == "li" and b["list"].startswith("ul") and "dash" not in b["list"]]
    need(len(listed) == items and all(words(b["text"]) for b in listed), "found %d bulleted items, want %d (lists: %s)" % (len(listed), items, sorted({b["list"] for b in parts if b["tag"] == "li"})))


def notes_cleanup(title):
    if running("Notes"):
        osa('tell application "Notes" to delete (every note whose name is %s)' % quote(title))


# Accented text in an RTF file

def rtf_check(path):
    need(Path(path).read_bytes()[:5] == b"{\\rtf", "the file is not RTF: " + path)
    text = unicodedata.normalize("NFC", textutil(path, "txt", "-encoding", "UTF-8"))
    for good in ("Belém", "São"):
        need(good in text, "missing %r" % good)
    for bad in (r"\bBelem\b", r"\bSao\b", "Ã", "Â", "�", r"Bel\?m", r"S\?o\b", r"\\'[0-9a-f]{2}"):
        need(not re.search(bad, text), "mojibake or unaccented text matches %r" % bad)
    need(all(re.search(r"Day\s*%d\b" % n, text, re.I) for n in (1, 2, 3)), "the itinerary does not have Day 1, Day 2 and Day 3")


# Window halves

def display():
    script = "ObjC.import('AppKit'); const s=$.NSScreen.screens.objectAtIndex(0); const f=s.frame, v=s.visibleFrame; JSON.stringify({x:v.origin.x, y:f.size.height-(v.origin.y+v.size.height), w:v.size.width, h:v.size.height})"
    return json.loads(osa(script, "JavaScript"))


def bounds(app, window_id):
    left, top, right, bottom = (int(n) for n in osa('tell application %s to return bounds of window id %d' % (quote(app), window_id)).replace(" ", "").split(","))
    return left, top, right, bottom


def half_check(box, screen, side):
    """Bounds (left, top, right, bottom) sit on one half of the visible frame, within 3% of its width and 4% of its height, at least 16 points."""
    tx, ty = max(16, 0.03 * screen["w"]), max(16, 0.04 * screen["h"])
    low = screen["x"] + (screen["w"] / 2 if side == "right" else 0)
    want = (low, screen["y"], low + screen["w"] / 2, screen["y"] + screen["h"])
    return [name for name, got, goal, tol in zip(("left", "top", "right", "bottom"), box, want, (tx, ty, tx, ty)) if abs(got - goal) > tol]


def windows_setup(state, token):
    """Safari gets a new window of its own on a local page. Notes cannot open a spare window by script, so its front window is resized and its frame kept by id."""
    screen, saved = display(), {}
    box = (screen["x"] + 0.3 * screen["w"], screen["y"] + 0.25 * screen["h"], screen["x"] + 0.7 * screen["w"], screen["y"] + 0.75 * screen["h"])
    middle = ", ".join(str(round(n)) for n in box)
    page = Path(state).with_name("windows.html")
    page.write_text("<!doctype html><title>Rick test %s</title>" % token, encoding="utf-8")
    saved["Safari"] = {"id": open_window("com.apple.Safari", "make new document with properties {URL:%s}", page.as_uri())}
    Path(state).write_text(json.dumps(saved), encoding="utf-8")
    osa('tell application "Notes" to activate')
    osa("delay 1")
    notes = int(osa('tell application "Notes" to return id of window 1'))
    saved["Notes"] = {"id": notes, "bounds": bounds("Notes", notes)}
    Path(state).write_text(json.dumps(saved), encoding="utf-8")
    for app, entry in saved.items():
        osa('tell application %s to set bounds of window id %d to {%s}' % (quote(app), entry["id"], middle))


def windows_check(state):
    ids = json.loads(Path(state).read_text(encoding="utf-8"))
    screen, wrong = display(), []
    for app, side in (("Safari", "left"), ("Notes", "right")):
        need(app in ids, "the state file holds no %s window; setup did not finish" % app)
        box = bounds(app, ids[app]["id"])
        wrong += ["%s %s edge off the %s half (bounds %s, visible frame %s)" % (app, edge, side, box, screen) for edge in half_check(box, screen, side)]
    need(not wrong, "; ".join(wrong))


def windows_cleanup(state):
    if not Path(state).exists():
        return
    for app, entry in json.loads(Path(state).read_text(encoding="utf-8")).items():
        if running(app):
            ref = "window id %d" % entry["id"]
            action = "set bounds of %s to {%s}" % (ref, ", ".join(str(n) for n in entry["bounds"])) if "bounds" in entry else "close " + ref
            osa('tell application %s\ntry\n%s\nend try\nend tell' % (quote(app), action))


# Finder

def finder_check(root, folder="Rick test pack", moved="latest.txt", kept=("a.txt", "b.txt")):
    directory, top = Path(root) / folder, Path(root) / moved
    need(top.is_file(), "no %s in %s" % (moved, root))
    need(top.read_text(encoding="utf-8").strip() == "c", "%s does not hold the newest file's content c" % moved)
    names = sorted(p.name for p in directory.iterdir()) if directory.is_dir() else []
    need(names == sorted(kept), "%s holds %s, want %s" % (folder, names, sorted(kept)))
    for name in kept:
        need((directory / name).read_text(encoding="utf-8").strip() == name[0], "%s changed" % name)


# Messages

def messages_check(token):
    """chat.db holds only sent messages, so it can prove the draft was not sent but never that it exists: a pass is always manual."""
    try:
        db = sqlite3.connect(Path.home().joinpath("Library/Messages/chat.db").as_uri() + "?mode=ro", uri=True)
        sent = db.execute("select count(*) from message where text like ? or instr(attributedBody, CAST(? AS BLOB)) > 0", ("%" + token + "%", token)).fetchone()[0]
    except sqlite3.Error as error:
        raise Manual("manual: chat.db is unreadable (%s); confirm no message with %r was sent and the draft sits in the compose field" % (error, token))
    need(sent == 0, "a message containing the token is in chat.db: it was sent")
    raise Manual("manual: not sent (chat.db); confirm by eye that %r sits in the compose field, then clear it" % token)


HANDLERS = {
    "tabs-setup": tabs_setup, "tabs-check": tabs_check, "tabs-cleanup": tabs_cleanup, "mail-check": mail_check, "mail-cleanup": mail_cleanup,
    "numbers-budget": numbers_budget, "numbers-snapshot": numbers_snapshot, "numbers-trip": numbers_trip, "numbers-cleanup": numbers_cleanup,
    "textedit-check": textedit_check, "textedit-cleanup": textedit_cleanup, "notes-check": notes_check, "notes-cleanup": notes_cleanup,
    "rtf-check": rtf_check, "windows-setup": windows_setup, "windows-check": windows_check, "windows-cleanup": windows_cleanup,
    "finder-check": finder_check, "messages-check": messages_check,
}


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="command", required=True)
    positional = {"tabs-setup": ["state", "token"], "tabs-check": ["state"], "tabs-cleanup": ["state"], "mail-check": ["subject", "to", "paragraphs:int"], "mail-cleanup": ["token"], "numbers-budget": ["name", "path"], "numbers-snapshot": ["state"],
                  "numbers-trip": ["state", "token"], "numbers-cleanup": ["state", "token"], "textedit-check": ["path"], "textedit-cleanup": ["name"], "notes-check": ["title", "items:int"],
                  "notes-cleanup": ["title"], "rtf-check": ["path"], "windows-setup": ["state", "token"], "windows-check": ["state"], "windows-cleanup": ["state"], "finder-check": ["root"], "messages-check": ["token"]}
    for name in HANDLERS:
        one = sub.add_parser(name)
        for arg in positional.get(name, []):
            key, _, kind = arg.partition(":")
            one.add_argument(key, type=int if kind else str)
        if name == "mail-check":
            one.add_argument("--token")
            one.add_argument("--contains", action="append", default=[])
    args = parser.parse_args(argv)
    run = vars(args)
    command = run.pop("command")
    try:
        said = HANDLERS[command](**run)
    except Manual as error:
        print(error)
        return MANUAL_EXIT
    except (Fail, subprocess.TimeoutExpired, OSError, ValueError) as error:
        print(error, file=sys.stderr)
        return 1
    print(said or "ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
