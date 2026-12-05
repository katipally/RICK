import Foundation
import Testing
@testable import RTools

private let notes = ScriptTerms(sdefXML: """
<dictionary><suite name="Notes Suite">
<class name="note" plural="notes"><property name="body"/><property name="name"/><element type="attachment"/></class>
<class name="folder" plural="folders"/>
<command name="make" code="corecrel"><parameter name="new"/><parameter name="with properties"/></command>
<command name="delete" code="coredelo"/>
<command name="do shell script" code="sysoexec"/>
<enumeration name="saving options"><enumerator name="yes"/></enumeration>
</suite></dictionary>
""")

private func words(_ script: String) -> [String]? {
    AppleScriptLexer.tokens(script)?.compactMap { if case .word(let word) = $0 { word } else { nil } }
}

private let appID = "com.apple.Notes"

private func app(_ body: String) -> [String] {
    guard let tokens = AppleScriptLexer.tokens("on run argv\n tell application id \"\(appID)\"\n\(body)\n end tell\nend run") else { return ["unreadable"] }
    return notes.problems(tokens, bundleID: appID)
}

struct AppleScriptLexerTests {
    @Test func commentsAndStringsAreDecidedInOnePass() {
        #expect(words("return 1 -- say \"hi") == ["return"])
        #expect(words("return \"a -- b\" # c") == ["return"])
        #expect(words("(* outer (* inner *) still *)\nreturn 1") == ["return"])
        #expect(words("set x to \"a\\\"b\" -- c\nreturn x") == ["set", "x", "to", "return", "x"])
        #expect(words("get name \u{00AC}\n of note 1") == ["get", "name", "of", "note"])
    }

    @Test func unreadableSourceIsRefusedNotGuessed() {
        for source in ["return \"open", "(* never closed", "(* (* one *)", "return \u{AB}event sysoexec\u{BB} \"id\"", "return \u{AB}class docu\u{BB}", "return |do shell script|", "return <<event sysodsct>>",
                       "return caf\u{E9}", "return 1 @ 2", "(* has \" quote *)", "(* has -- dashes *)", "(* has # hash *)", "return 1 \u{00AC} x"] {
            #expect(AppleScriptLexer.tokens(source) == nil, "\(source)")
        }
    }

    @Test func quotePairingAcrossCommentsHidesNothing() {
        let hidden = "-- say \"hi\ndo shell script \"id\"\n-- end\""
        #expect(words(hidden) == ["do", "shell", "script"])
        #expect(ScriptFilter.violation(hidden, app: appID) != nil)
        let inString = "return \"(*\"\ndo shell script \"id\"\nreturn \"*)\""
        #expect(words(inString) == ["return", "do", "shell", "script", "return"])
        #expect(ScriptFilter.violation(inString, app: appID) != nil)
    }

    @Test func rawCodesAndEscapedNamesAreViolations() {
        for script in ["\u{AB}event sysoexec\u{BB} \"id\"", "\u{AB}event sysodsct\u{BB} \"x\"", "\u{AB}class docu\u{BB}", "|do shell script| \"id\"", "tell application \"X\" to \u{AB}event aevtodoc\u{BB}"] {
            #expect(ScriptFilter.violation(script, app: appID) != nil, "\(script)")
        }
    }

    @Test func fileAccessIsAViolation() {
        for script in ["read POSIX file \"/etc/passwd\"", "info for alias \"x\"", "list folder (path to desktop)", "path to home folder", "using terms from application \"Finder\"", "set eof of x to 0",
                       "open for access file \"x\" with write permission", "read file \"Macintosh HD:etc:hosts\"", "use framework \"Foundation\"", "get current application"] {
            #expect(ScriptFilter.violation(script, app: appID) != nil, "\(script)")
        }
        #expect(ScriptFilter.violation("get name of every note", app: appID) == nil)
    }

    @Test func termsReadFromSdefIncludePluralsAndKeepVerbsApart() {
        #expect(notes.nouns.isSuperset(of: ["note", "notes", "body", "folder", "folders", "attachment", "attachments", "saving options", "yes"]))
        #expect(notes.verbs.isSuperset(of: ["make", "delete", "new", "with properties"]) && !notes.verbs.contains("do shell script") && !notes.nouns.contains("do shell script"))
    }

    @Test func appScriptsMayUseGrammarTermsAndOwnVariables() {
        #expect(app(" set note_1 to first note whose name contains item 1 of argv\n return body of note_1") == [])
        #expect(app(" repeat with n_1 in every note\n delete n_1\n end repeat") == [])
        #expect(app(" return count of notes") == [])
    }

    @Test func appScriptsUseTheStandardVerbsAndNameTheirOwnVariablesFreely() {
        #expect(app(" set theNote to make new note with properties {name:item 1 of argv}\n return name of theNote") == [])
        #expect(app(" copy item 1 of argv to wanted\n repeat with each in every note\n if name of each is wanted then delete each\n end repeat") == [])
        #expect(app(" set text item delimiters to \",\"\n set parts to text items of (item 1 of argv)\n set text item delimiters to \"\"\n log (count of parts)\n return current date") == [])
        #expect(app(" try\n move note 1 to folder 1\n on error message number code\n return message & code\n end try") == [])
        #expect(app(" duplicate note 1\n considering case\n return exists note \"A\"\n end considering") == [])
        #expect(app(" return x") == ["words that are not in this app's scripting dictionary: x"], "a name the script never gives a value is still unknown")
        for body in [" set read to 1\n read file \"x\"", " set say to 1\n say \"hi\"", " set me to 1", " set application to 1"] { #expect(!app(body).isEmpty, "\(body)") }
        #expect(ScriptTerms.declared(AppleScriptLexer.tokens("on greet(who, times_1)\n return who\nend greet")!) == ["greet", "who", "times_1"])
    }

    @Test func appScriptsRejectWhatTheDictionaryDoesNotHave() {
        for body in [" do shell script \"id\"", " run script \"x\"", " read file \"x\"", " set read to 1\n read file \"x\"", " display dialog \"x\"", " set the clipboard to \"x\"", " tell me to quit",
                     " tell my x to y", " return current application", " return system attribute \"HOME\"", " return load script \"x\"", " script s\n end script",
                     " return a reference to \u{AB}class foo\u{BB}", " return \"a\" & ((do shell script \"id\"))"] {
            #expect(!app(body).isEmpty, "\(body)")
        }
    }

    @Test func onlyTheAppItselfMayBeTold() {
        for body in [" tell application \"Finder\" to get name", " tell app \"Finder\" to get name", " tell app id \"com.apple.finder\" to get name", " tell application id \"com.apple.finder\" to get name",
                     " tell application id (\"com.apple\" & \".finder\") to get name", " tell application id \"com.apple.\" & \"Notes\" to get name", " tell app id (x_1 & y_1) to get name",
                     " return name of application id \"com.apple.Notes\"", " tell application \"Notes\" to return 1"] {
            #expect(!app(body).isEmpty, "\(body)")
        }
        #expect(notes.problems(AppleScriptLexer.tokens("return 1")!, bundleID: appID).count == 1)
        #expect(app(" tell application id \"com.apple.Notes\" to return 1") == [])
    }

    @Test func readOnlyModeKnowsNounsOnly() {
        let reads = { (script: String) in ScriptFilter.readsOnly(script, app: appID, terms: notes) }
        #expect(reads("get name of every note\nreturn count of notes") && reads("return name of first note whose body contains \"a\""))
        for script in ["delete note 1", "get name\ndelete note 1", "get (delete note 1)", "return (make new note)", "get do shell script \"id\"", "get name of note 1 -- x\nset x to 1", "get \u{AB}event sysoexec\u{BB}",
                       "return path to desktop", "get name of application \"Finder\"", "tell note 1 to get name", "return unknownword"] {
            #expect(!reads(script), "\(script)")
        }
        #expect(!ScriptFilter.readsOnly("get name of every note", app: appID))
    }
}
