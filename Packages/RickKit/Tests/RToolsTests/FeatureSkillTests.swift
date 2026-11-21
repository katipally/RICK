import Foundation
import Testing
@testable import RComputer
@testable import RMCP
@testable import RTools

struct FeatureSkillTests {
    private var builtins: [RickSkill] { DesktopWorkflows.skills + FeatureSkills.all }
    /// The skills that teach how to use tools in general, which the prompt and the desktop turns point to.
    private var general: [RickSkill] { [DesktopWorkflows.usingTheComputer] + FeatureSkills.all.filter { ["choosing-the-right-tool", "multi-step-goals"].contains($0.name) } }

    @Test func everyBuiltinIsUniqueAndLoads() async throws {
        let names = builtins.map(\.name)
        #expect(Set(names).count == names.count)
        #expect(FeatureSkills.all.count == 10)
        let library = SkillLibrary(directory: URL(fileURLWithPath: "/tmp/rick-feature-\(UUID().uuidString)"), builtins: builtins)
        let catalog = try await library.list()
        #expect(catalog.count == builtins.count)
        for skill in catalog { #expect(try await library.read(name: skill.name) == skill.instructions) }
    }

    @Test func definitionsPassImportValidation() throws {
        for skill in FeatureSkills.all {
            let source = "---\nname: \(skill.name)\ndescription: \(skill.description)\n---\n\(skill.instructions)"
            let parsed = try RickSkill.parse(source)
            #expect(parsed.name == skill.name && parsed.instructions == skill.instructions)
        }
    }

    @Test func instructionsFitTheInjectionCapAndDescriptionsStayShort() {
        for skill in FeatureSkills.all {
            #expect(skill.instructions(maxTokens: 2_000) == skill.instructions, "\(skill.name) would be cut")
            let words = skill.instructions.split(whereSeparator: \.isWhitespace).count
            #expect((150...500).contains(words), "\(skill.name) has \(words) words")
            #expect(skill.description.hasPrefix("Use when") && skill.description.count <= 90, "\(skill.name) description")
            #expect(skill.instructions.contains("Do not"), "\(skill.name) has no Do not line")
        }
    }

    @Test func theGeneralSkillsFollowTheSameRulesAndNameNoApp() {
        #expect(general.map(\.name) == ["using-the-computer", "choosing-the-right-tool", "multi-step-goals"])
        for skill in general {
            let words = skill.instructions.split(whereSeparator: \.isWhitespace).count
            #expect((150...800).contains(words), "\(skill.name) has \(words) words")
            #expect(skill.description.hasPrefix("Use when") && skill.description.count <= 90, "\(skill.name) description")
            #expect(skill.instructions.contains("Do not"), "\(skill.name) has no Do not line")
            #expect(skill.instructions(maxTokens: 2_000) == skill.instructions, "\(skill.name) would be cut")
            for app in ["Numbers", "Pages", "Keynote", "spreadsheet", "Excel", "Slack", "Safari"] { #expect(!skill.instructions.contains(app), "\(skill.name) names \(app)") }
        }
    }

    @Test func theComputerSkillTeachesBatchingBulkTypingAndTheVerdicts() {
        let text = DesktopWorkflows.usingTheComputer.instructions
        for line in ["get_window_state", "element_token", "run_steps with observe", "one type_text call", "set_window_frame", "invoke_menu", "unverifiable", "suspected_noop", "never resend", "verify_state"] { #expect(text.contains(line), "\(line)") }
    }

    @Test func theSkillsAskForAReadBackBeforeAReportAndASubSecondTiebreakForNewest() {
        let multi = FeatureSkills.all.first { $0.name == "multi-step-goals" }?.instructions ?? ""
        #expect(multi.contains("read the result once and report what it actually shows") && multi.contains("did not read back"))
        #expect(DesktopWorkflows.usingTheComputer.instructions.contains("report what it actually shows"))
        let files = FeatureSkills.all.first { $0.name == "files-and-shell" }?.instructions ?? ""
        #expect(files.contains("tie to the second") && files.contains("stat -f %Fm") && files.contains("before asking"))
    }

    @Test func theRoutingSkillNamesEachDirectToolAndTheFallbacks() {
        let text = FeatureSkills.all.first { $0.name == "choosing-the-right-tool" }?.instructions ?? ""
        for name in ["brief", "calendar", "reminders", "schedule", "contacts", "mail", "messages", "files", "web", "browse", "driver tools", "automation_not_granted", "find"] { #expect(text.contains(name), "\(name)") }
        let plan = FeatureSkills.all.first { $0.name == "multi-step-goals" }?.instructions ?? ""
        for name in ["update_plan", "done_when", "ask_user", "STATUS"] { #expect(plan.contains(name), "\(name)") }
    }

    @Test func noEmDashAnywhere() {
        for skill in builtins {
            #expect(![skill.name, skill.description, skill.instructions].contains { $0.contains("\u{2014}") }, "\(skill.name)")
        }
    }
}
