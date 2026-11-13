import Foundation
import Testing
@testable import RHome

@Suite struct DictationTextTests {
    private func shortcuts(_ pairs: KeyValuePairs<String, String>) -> [DictationShortcut] { pairs.map { DictationShortcut(trigger: $0.key, expansion: $0.value) } }
    private func withShortcuts(_ list: [DictationShortcut]) -> DictationSettings { var s = DictationSettings(); s.shortcuts = list; return s }
    private func caret(_ before: String?, _ after: String = "") -> CaretContext { CaretContext(before: before, after: after) }

    // MARK: Settings

    @Test func oldSettingsJSONStillDecodesWithDefaults() throws {
        let s = try JSONDecoder().decode(DictationSettings.self, from: Data(#"{"enabled":true,"dictionary":["Rick"]}"#.utf8))
        #expect(s.shortcuts.isEmpty && s.spokenPunctuation && s.enabled)
    }

    @Test func shortcutsRoundTripAndAreCapped() throws {
        var s = DictationSettings()
        s.shortcuts = shortcuts(["my email": "a@b.c"])
        #expect(try JSONDecoder().decode(DictationSettings.self, from: JSONEncoder().encode(s)) == s)
        let many = (0..<150).map { #"{"trigger":"t\#($0)","expansion":"\#(String(repeating: "x", count: 2000))"}"# }.joined(separator: ",")
        let capped = try JSONDecoder().decode(DictationSettings.self, from: Data(#"{"shortcuts":[\#(many)]}"#.utf8))
        #expect(capped.shortcuts.count == DictationSettings.maxShortcuts)
        #expect(capped.shortcuts.allSatisfy { $0.expansion.count == DictationSettings.maxShortcutExpansion })
    }

    // MARK: Shortcuts

    @Test func shortcutMatchesWholeWordsCaseInsensitivelyAndLiterally() {
        let sc = shortcuts(["my email": "Me@Example.com $1 \\n"])
        #expect(DictationText.applyShortcuts("send to My EMAIL now", sc) == "send to Me@Example.com $1 \\n now")
        #expect(DictationText.applyShortcuts("my emails", sc) == "my emails")
        #expect(DictationText.applyShortcuts("amy email", sc) == "amy email")
        #expect(DictationText.applyShortcuts("my   email", sc) == "Me@Example.com $1 \\n")
        #expect(DictationText.applyShortcuts("my, email", sc) == "my, email")
    }

    @Test func longestTriggerWinsAndOverlapsResolveLeftToRight() {
        let sc = shortcuts(["my email": "A", "my email address": "B", "email address": "C"])
        #expect(DictationText.applyShortcuts("my email address", sc) == "B")
        #expect(DictationText.applyShortcuts("my email", sc) == "A")
        #expect(DictationText.applyShortcuts("email address", sc) == "C")
        #expect(DictationText.applyShortcuts("my my email address", sc) == "my B")
    }

    @Test func expansionIsNotExpandedAgain() {
        #expect(DictationText.applyShortcuts("a b", shortcuts(["a": "b", "b": "a"])) == "b a")
    }

    @Test func triggerAtStartAndEnd() {
        let sc = shortcuts(["brb": "be right back"])
        #expect(DictationText.applyShortcuts("brb", sc) == "be right back")
        #expect(DictationText.applyShortcuts("brb, ok brb", sc) == "be right back, ok be right back")
    }

    @Test func shortcutEdgeCases() {
        let sc = shortcuts(["brb": "x"])
        #expect(DictationText.applyShortcuts("", sc) == "")
        #expect(DictationText.applyShortcuts("hello", []) == "hello")
        #expect(DictationText.applyShortcuts("hi", shortcuts(["": "x", "  ": "y", "c++": "z"])) == "hi")
        #expect(DictationText.applyShortcuts("😀brb😀 BRB", sc) == "😀x😀 x")
        #expect(DictationText.applyShortcuts("Łódź ЗДРАВСТВУЙ", shortcuts(["łódź": "city", "здравствуй": "hi"])) == "city hi")
        #expect(DictationText.applyShortcuts("don't brb", shortcuts(["don't": "do not"])) == "do not brb")
        #expect(DictationText.applyShortcuts("'brb'", sc) == "'x'")
    }

    @Test func firstDuplicateTriggerWins() {
        #expect(DictationText.applyShortcuts("a", shortcuts(["a": "1", "A": "2"])) == "1")
    }

    /// Thread CPU time, so a loaded machine does not inflate it; 4x the input costs about 4x when linear and about 16x when quadratic.
    @Test func hugeInputIsLinearEnough() {
        let sc = (0..<100).map { DictationShortcut(trigger: "word \($0) here", expansion: "x") }
        func cpuNanos(repeating count: Int) -> (spent: UInt64, out: String) {
            let text = String(repeating: "word 7 here word ", count: count)
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            let out = DictationText.applyShortcuts(text, sc)
            return (clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start, out)
        }
        _ = cpuNanos(repeating: 1_000)
        let small = cpuNanos(repeating: 50_000), large = cpuNanos(repeating: 200_000)
        #expect(large.out.hasPrefix("word 7 here word ") == false)
        #expect(Double(large.spent) < 8 * Double(max(small.spent, 1)))
    }

    // MARK: Spoken punctuation

    @Test func symbolsAttachAndNewlinesReplaceSpaces() {
        #expect(DictationText.spokenPunctuation("hello comma world period") == "hello, world.")
        #expect(DictationText.spokenPunctuation("are you coming question mark") == "are you coming?")
        #expect(DictationText.spokenPunctuation("stop exclamation point go exclamation mark") == "stop! go!")
        #expect(DictationText.spokenPunctuation("note colon one semicolon two full stop") == "note: one; two.")
        #expect(DictationText.spokenPunctuation("one new line two new paragraph three") == "one\ntwo\n\nthree")
    }

    @Test func quotesAndDashesNeverProduceEmDash() {
        #expect(DictationText.spokenPunctuation("he said open quote hi there close quote") == "he said \"hi there\"")
        #expect(DictationText.spokenPunctuation("well hyphen known") == "well-known")
        #expect(DictationText.spokenPunctuation("wait dash really") == "wait - really")
        let all = DictationText.spokenPunctuation("a dash b hyphen c")
        #expect(!all.contains("\u{2014}") && !all.contains("\u{2013}"))
    }

    @Test func wordsUsedAsWordsAreKept() {
        #expect(DictationText.spokenPunctuation("the period of time was long") == "the period of time was long")
        #expect(DictationText.spokenPunctuation("a new line of code") == "a new line of code")
        #expect(DictationText.spokenPunctuation("that is the question mark on the key") == "that is the question mark on the key")
        #expect(DictationText.spokenPunctuation("what is a comma") == "what is a comma")
    }

    @Test func existingPunctuationIsRespected() {
        #expect(DictationText.spokenPunctuation("Hello, comma world") == "Hello, comma world")
        #expect(DictationText.spokenPunctuation("Done. period") == "Done. period")
        #expect(DictationText.spokenPunctuation("Are you coming question mark.") == "Are you coming?")
        #expect(DictationText.spokenPunctuation("hello comma. World") == "hello, World")
        #expect(DictationText.spokenPunctuation("Hello Period Of Course") == "Hello. Of Course")
    }

    @Test func casingAndEdges() {
        #expect(DictationText.spokenPunctuation("Hello COMMA world") == "Hello, world")
        #expect(DictationText.spokenPunctuation("") == "")
        #expect(DictationText.spokenPunctuation("comma") == ",")
        #expect(DictationText.spokenPunctuation("period period") == "..")
        #expect(DictationText.spokenPunctuation("plain words only") == "plain words only")
        #expect(DictationText.spokenPunctuation("日本語 comma 😀 period") == "日本語, 😀.")
        let huge = String(repeating: "word comma ", count: 200_000)
        #expect(DictationText.spokenPunctuation(huge).hasPrefix("word, word,"))
    }

    // MARK: Spacing

    @Test func nilContextOrUnreadableFieldLeavesTextUnchanged() {
        #expect(DictationText.spacing("  hello   world ", context: nil) == "  hello   world ")
        #expect(DictationText.spacing("  hello   world ", context: caret(nil, "x")) == "  hello   world ")
    }

    @Test func leadingSpaceRules() {
        #expect(DictationText.spacing("world", context: caret("hello")) == " world")
        #expect(DictationText.spacing("world", context: caret("hello ")) == "world")
        #expect(DictationText.spacing("world", context: caret("hello\n")) == "World")
        #expect(DictationText.spacing("world", context: caret("x (")) == "world")
        #expect(DictationText.spacing("hi", context: caret("said \"")) == "hi")
        #expect(DictationText.spacing("there", context: caret("said \"hi\"")) == " there")
        #expect(DictationText.spacing("hi", context: caret("\u{201C}")) == "Hi")
        #expect(DictationText.spacing(", and", context: caret("hello")) == ", and")
        #expect(DictationText.spacing("world", context: caret("")) == "World")
    }

    @Test func capitalizationFollowsTheCaret() {
        #expect(DictationText.spacing("hello", context: caret("")) == "Hello")
        #expect(DictationText.spacing("next", context: caret("Done.")) == " Next")
        #expect(DictationText.spacing("next", context: caret("Really? ")) == "Next")
        #expect(DictationText.spacing("next", context: caret("He said \"go.\" ")) == "Next")
        #expect(DictationText.spacing("Next", context: caret("and then")) == " next")
        #expect(DictationText.spacing("éclair", context: caret("")) == "Éclair")
        #expect(DictationText.spacing("123", context: caret("so")) == " 123")
    }

    @Test func properNounsAcronymsAndIKeepTheirCase() {
        #expect(DictationText.spacing("NASA says", context: caret("and ")) == "NASA says")
        #expect(DictationText.spacing("iPhone", context: caret("my ")) == "iPhone")
        #expect(DictationText.spacing("I think", context: caret("and ")) == "I think")
        #expect(DictationText.spacing("I'm here", context: caret("and ")) == "I'm here")
        #expect(DictationText.spacing("Kubernetes runs", context: caret("and "), dictionary: ["kubernetes"]) == "Kubernetes runs")
        #expect(DictationText.spacing("Paris Hilton", context: caret("in "), dictionary: ["Paris Hilton"]) == "Paris Hilton")
        #expect(DictationText.spacing("Hello", context: caret("and ")) == "hello")
    }

    @Test func spacesAreCollapsedAndPunctuationHugsTheWordBefore() {
        #expect(DictationText.spacing("hello   world", context: caret("so ")) == "hello world")
        #expect(DictationText.spacing("  leading and trailing  ", context: caret("so ")) == "leading and trailing")
        #expect(DictationText.spacing("wait , what ?", context: caret("so ")) == "wait, what?")
        #expect(DictationText.spacing("hello. world", context: caret("so ")) == "hello. World")
        #expect(DictationText.spacing("one\ntwo", context: caret("so ")) == "one\ntwo")
        #expect(DictationText.spacing("a \n b", context: caret("so ")) == "a\nb")
    }

    @Test func trailingSpaceOnlyBeforeALetter() {
        #expect(DictationText.spacing("hello", context: caret("", "world")) == "Hello ")
        #expect(DictationText.spacing("hello", context: caret("", "ωorld")) == "Hello ")
        #expect(DictationText.spacing("hello", context: caret("", ". World")) == "Hello")
        #expect(DictationText.spacing("hello", context: caret("", " world")) == "Hello")
        #expect(DictationText.spacing("hello", context: caret("", "42")) == "Hello")
        #expect(DictationText.spacing("hello", context: caret("", "😀")) == "Hello")
        #expect(DictationText.spacing("hello\n", context: caret("", "x")) == "Hello\n")
    }

    @Test func spacingEdgeCases() {
        #expect(DictationText.spacing("", context: caret("abc", "x")) == "")
        #expect(DictationText.spacing("   ", context: caret("abc")) == "   ")
        #expect(DictationText.spacing("😀", context: caret("hi")) == " 😀")
        #expect(DictationText.spacing("straße", context: caret("")) == "Straße")
        let huge = String(repeating: "word   ", count: 300_000)
        let out = DictationText.spacing(huge, context: caret("x. ", "y"))
        #expect(out.hasPrefix("Word word ") && out.hasSuffix("word "))
    }

    // MARK: Pipeline

    @Test func processRunsShortcutsThenPunctuationThenSpacing() {
        var s = DictationSettings()
        s.shortcuts = shortcuts(["my email": "rick@example.com"])
        #expect(DictationText.process("send it to my email period", context: caret("Hi. ", "thanks"), settings: s) == "Send it to rick@example.com. ")
        #expect(DictationText.process("", context: caret("a"), settings: s) == "")
        #expect(DictationText.process("my email", context: nil, settings: s) == "rick@example.com")
    }

    @Test func processHonoursSettingsAndDictionary() {
        var s = DictationSettings()
        s.spokenPunctuation = false
        #expect(DictationText.process("hello comma world", context: nil, settings: s) == "hello comma world")
        s.spokenPunctuation = true
        s.dictionary = ["Postgres"]
        #expect(DictationText.process("Postgres is up", context: caret("and "), settings: s) == "Postgres is up")
        #expect(DictationText.process("hello comma world", context: nil, settings: s) == "hello, world")
    }

    @Test func expansionsAreInsertedExactlyAsWritten() {
        let s = withShortcuts(shortcuts(["sig": "best  regards\nthe period of time,  yash", "lower": "hello   world"]))
        #expect(DictationText.process("sig", context: caret("Hi. "), settings: s) == "best  regards\nthe period of time,  yash")
        #expect(DictationText.process("lower", context: caret("and then "), settings: s) == "hello   world")
        #expect(DictationText.process("lower", context: caret("Hi. "), settings: s) == "hello   world")
        #expect(DictationText.process("say period lower comma ok", context: caret("a"), settings: s) == " say. hello   world, ok")
    }

    @Test func expansionsStillGetASeparatingSpace() {
        let s = withShortcuts(shortcuts(["brb": "be right back"]))
        #expect(DictationText.process("ok brb", context: caret("Hi."), settings: s) == " Ok be right back")
        #expect(DictationText.process("brb", context: caret("x"), settings: s) == " be right back")
        #expect(DictationText.process("brb", context: caret("x", "next"), settings: s) == " be right back ")
        #expect(DictationText.process("brb", context: nil, settings: s) == "be right back")
    }

    @Test func aMarkerInTheSpeechDoesNotShiftExpansions() {
        let s = withShortcuts(shortcuts(["brb": "back"]))
        #expect(DictationText.process("a\u{FFFC} brb \u{FFFC}b", context: nil, settings: s) == "a back b")
    }
}
