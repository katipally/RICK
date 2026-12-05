import Foundation
import Testing
@testable import RTools

/// "Use my Safari": offered only while the setting is on, and a secret field's value never reaches the model.
@MainActor
struct SafariToolTests {
    private func lines(_ json: String) throws -> [String] {
        SafariTool.lines(try JSONDecoder().decode([SafariTool.Item].self, from: Data(json.utf8)))
    }

    @Test func safariIsOfferedOnlyWhileTheSettingIsOn() {
        let h = Harness()
        defer { h.cleanUp() }
        var system = h.system
        #expect(!RickTools.make(system, approver: h.approver, trace: h.trace).map(\.name).contains("safari"), "no connector")
        let connector = SafariConnector()
        system.safari = connector
        #expect(!RickTools.make(system, approver: h.approver, trace: h.trace).map(\.name).contains("safari"), "connector off, as the setting is by default")
        connector.enabled = true
        #expect(RickTools.make(system, approver: h.approver, trace: h.trace).map(\.name).contains("safari"))
        connector.enabled = false
        #expect(!RickTools.make(system, approver: h.approver, trace: h.trace).map(\.name).contains("safari"), "switching it off takes the tool away on the next turn")
    }

    @Test func passwordCodeAndCardValuesAreMaskedEvenWhenThePageSentThemWhole() throws {
        let shown = try lines("""
        [{"r":"e1","k":"textbox","n":"Password","v":"hunter2","t":"password"},
         {"r":"e2","k":"textbox","n":"Card number","v":"4111111111111111","t":"text","a":"cc-number"},
         {"r":"e3","k":"textbox","n":"Code","v":"123456","t":"text","a":"one-time-code"},
         {"r":"e4","k":"textbox","n":"New password","v":"s3cret!","t":"text","a":"username new-password"},
         {"r":"e5","k":"textbox","n":"PIN","v":"[redacted 4 chars]","s":true},
         {"r":"e6","k":"textbox","n":"Email","v":"a@example.com","t":"email","a":"email"},
         {"x":"Sign in to continue"}]
        """)
        let text = shown.joined(separator: "\n")
        for secret in ["hunter2", "4111111111111111", "123456", "s3cret!"] { #expect(!text.contains(secret), "\(secret) leaked") }
        #expect(shown[0] == #"[e1] textbox "Password" value="[redacted 7 chars]" (private: the person fills this in Safari)"#)
        #expect(shown[1].contains("[redacted 16 chars]") && shown[2].contains("[redacted 6 chars]") && shown[3].contains("[redacted 7 chars]"))
        #expect(shown[4].contains(#"value="[redacted 4 chars]""#), "a value the page already masked is kept, not masked again")
        #expect(shown[5] == #"[e6] textbox "Email" value="a@example.com""#)
        #expect(shown[6] == "Sign in to continue")
    }

    @Test func aFieldIsSecretByTypeAutocompleteOrName() {
        #expect(SafariMask.isSensitive(type: "PASSWORD", autocomplete: nil, name: nil))
        #expect(SafariMask.isSensitive(type: "text", autocomplete: "billing cc-exp", name: nil))
        #expect(SafariMask.isSensitive(type: "text", autocomplete: nil, name: "otp_code"))
        #expect(SafariMask.isSensitive(type: "tel", autocomplete: nil, name: "card-number"))
        #expect(SafariMask.isSensitive(type: "text", autocomplete: nil, name: "cvc"))
        #expect(!SafariMask.isSensitive(type: "text", autocomplete: "email", name: "footprint"), "otp inside another word is not a code")
        #expect(!SafariMask.isSensitive(type: "search", autocomplete: nil, name: "q"))
        #expect(SafariMask.masked("abc") == "[redacted 3 chars]" && SafariMask.masked("[redacted 9 chars]") == "[redacted 9 chars]")
    }

    @Test func thePageScriptsUseTheSameSecretRuleAndRefuseSecretFields() {
        for token in SafariMask.autocomplete { #expect(SafariTool.helpers.contains("\"\(token)\"")) }
        #expect(SafariTool.helpers.contains(SafariTool.literal(SafariMask.namePattern)) && SafariTool.helpers.contains(SafariTool.literal(SafariMask.cardPrefix)))
        #expect(SafariTool.snapshotScript.contains("o.v=s?'[redacted '+v.length+' chars]'"), "the page masks before anything leaves it")
        #expect(SafariTool.typing("e3", text: "hi", submit: false).contains("if(sensitive(el))return 'secret';"))
        #expect(SafariTool.typing("e3", text: "it's \"quoted\"", submit: false).contains(#"var v="it's \"quoted\"";"#), "typed text is a JavaScript literal, never spliced")
    }

    @Test func everyScriptChecksTheMarkerInTheSameCallThatActs() {
        let guarded = SafariConnector.guarded("return 1;", marker: "RICK_ab_1")
        #expect(guarded.hasPrefix("(function(){if(window.name!=='RICK_ab_1'&&window.__rickTab!=='RICK_ab_1')return 'RICK_LOST';"))
        #expect(SafariConnector.stamp("RICK_ab_1").contains("n.indexOf('RICK_')===0)return 'RICK_LOST'"), "another session's tab is never claimed")
        #expect(SafariConnector.Template.run.source.contains("tell application id \"com.apple.Safari\"") && SafariConnector.Template.run.source.hasSuffix("end act"))
    }

    @Test func appleScriptErrorsMapToWhatThePersonCanFix() {
        #expect(SafariConnector.Failure([NSAppleScript.errorNumber: -1743, NSAppleScript.errorMessage: "Not authorized"]) == .notGranted)
        #expect(SafariConnector.Failure([NSAppleScript.errorNumber: 8, NSAppleScript.errorMessage: "You must enable the 'Allow JavaScript from Apple Events' option to use 'do JavaScript'."]) == .javaScriptOff)
        #expect(SafariConnector.Failure([NSAppleScript.errorNumber: -1728, NSAppleScript.errorMessage: "Can't get window id 4."]) == .lost)
        #expect(SafariConnector.Failure([NSAppleScript.errorNumber: -1712]) == .notAnswering)
        #expect(SafariConnector.page("s2", "complete\nhttps://example.com/a\nTitle\nwith a line") == SafariConnector.Page(tab: "s2", title: "Title\nwith a line", url: "https://example.com/a"))
    }
}
