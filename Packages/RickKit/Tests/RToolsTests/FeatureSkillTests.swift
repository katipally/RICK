import Foundation
import Testing
@testable import RComputer
@testable import RMCP
@testable import RTools

struct FeatureSkillTests {
    private var builtins: [RickSkill] { DesktopWorkflows.skills + FeatureSkills.all }

    @Test func everyBuiltinIsUniqueAndLoads() async throws {
        let names = builtins.map(\.name)
        #expect(Set(names).count == names.count)
        #expect(FeatureSkills.all.count == 8)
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

    @Test func noEmDashAnywhere() {
        for skill in builtins {
            #expect(![skill.name, skill.description, skill.instructions].contains { $0.contains("\u{2014}") }, "\(skill.name)")
        }
    }
}
