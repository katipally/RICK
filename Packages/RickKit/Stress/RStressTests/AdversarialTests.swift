import Foundation
import GRDB
import os
import RChat
import RCore
import RHome
import RStore
import RTools
import Testing
@testable import RHome
@testable import RTools
@testable import RToolsCore

private let megabyte = 1 << 20

/// Text that has broken code before: size, Unicode that does not count as it looks, and what a query language or a path treats as syntax.
private let hostile: [(label: String, text: String)] = [
    ("1 MB title", String(repeating: "T", count: megabyte)),
    ("100k chars", String(repeating: "memory text ", count: 8_400)),
    ("combining marks", "e" + String(repeating: "\u{0301}", count: 100_000)),
    ("zalgo line", String(repeating: "a\u{0300}\u{0315}\u{0489}", count: 20_000)),
    ("RTL override", "\u{202E}txt.exe\u{202C} \u{200F}\u{061C}" + String(repeating: "\u{202E}", count: 10_000)),
    ("zero width", String(repeating: "\u{200B}\u{200C}\u{200D}\u{2060}\u{FEFF}", count: 50_000)),
    ("emoji ZWJ", String(repeating: "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466}", count: 30_000)),
    ("NUL and controls", "a\u{0}b\u{1}c\u{7F}\u{1B}[2J\r\n\t" + String(repeating: "\u{0}", count: 1_000)),
    ("replacement chars", String(decoding: [0xFF, 0xFE, 0xC0, 0x80, 0xED, 0xA0, 0x80] + Array(repeating: UInt8(0xF8), count: 1_000), as: UTF8.self)),
    ("SQL drop", "'; DROP TABLE agenda; --"),
    ("SQL quotes", "\" OR 1=1 --\u{0}'"),
    ("LIKE wildcards", "%_\\%_\\"),
    ("FTS syntax", "\"unbalanced NEAR( AND OR NOT * ^ title:x -y {a b} (("),
    ("FTS column", "lines_fts:foo text:bar"),
    ("path traversal", "../../../etc/passwd/../../.rick/settings.json"),
    ("JSON in text", String(repeating: "{\"a\":[", count: 5_000)),
    ("newlines", String(repeating: "line\n", count: 50_000)),
    ("empty", ""),
    ("spaces", String(repeating: " ", count: 100_000)),
]

private func deepJSON(_ depth: Int, open: String = "{\"type\":\"col\",\"children\":[", close: String = "]}") -> String {
    String(repeating: open, count: depth) + String(repeating: close, count: depth)
}

private actor Tally {
    var slow: [String] = [], timedOut: [String] = [], outcomes = (answered: 0, refused: 0)
    func record(_ label: String, seconds: Double, answered: Bool, timedOut late: Bool, limit: Double) {
        if answered { outcomes.answered += 1 } else { outcomes.refused += 1 }
        if late { timedOut.append(label) } else if seconds > limit { slow.append("\(label) \(Int(seconds * 1000)) ms") }
    }
}

@Suite(.serialized, .tags(.stress), .enabled(if: Stress.enabled)) @MainActor
struct AdversarialTests {
    /// Calls `body`, which may answer or throw, never hang or take longer than `limit` seconds.
    private func probe(_ tally: Tally, _ label: String, limit: Double = 5, _ body: @escaping @Sendable () async throws -> Void) async {
        let start = ContinuousClock.now
        var answered = true, late = false
        do { try await withDeadline(30) { try await body() } } catch is DeadlineExceeded { late = true } catch { answered = false }
        let spent = ContinuousClock.now - start
        await tally.record(label, seconds: Double(spent.components.seconds) + Double(spent.components.attoseconds) / 1e18, answered: answered, timedOut: late, limit: limit)
    }

    private func verdict(_ name: String, _ tally: Tally) async {
        let (slow, late, outcomes) = (await tally.slow, await tally.timedOut, await tally.outcomes)
        Stress.report(name, "\(outcomes.answered) answered, \(outcomes.refused) refused, slow \(slow), hung \(late)")
        #expect(late.isEmpty, "hung: \(late)")
        #expect(slow.isEmpty, "slower than the limit: \(slow)")
    }

    @Test func settingsToolAgainstEveryKeyAndHostileValue() async throws {
        let bench = try ToolBench("adv-settings")
        defer { bench.cleanUp() }
        let tool = bench.settingsTool(), tally = Tally()
        let values = hostile.map(\.text) + ["NaN", "inf", "-inf", "1e999", "\(Int.max)", "\(Int.min)", "-1", "0", "9223372036854775808", "{}", "[]", "{\"a\":{\"b\":{\"c\":1}}}", "null", "true", "on", "a,b,,c,", String(repeating: "x,", count: 100_000)]
        for spec in SettingsSchema.all {
            for value in values {
                await probe(tally, "\(spec.key)") { _ = try await tool.call(arguments: .init(action: .set, key: spec.key, value: value)) }
            }
            await probe(tally, "get \(spec.key)") { _ = try await tool.call(arguments: .init(action: .get, key: spec.key)) }
        }
        for (label, text) in hostile {
            await probe(tally, "search \(label)") { _ = try await tool.call(arguments: .init(action: .search, key: text)) }
            await probe(tally, "key \(label)") { _ = try await tool.call(arguments: .init(action: .set, key: text, value: "1")) }
            await probe(tally, "undo \(label)") { _ = try await tool.call(arguments: .init(action: .undo, id: text)) }
        }
        await verdict("settings tool x \(SettingsSchema.all.count) keys x \(values.count) values", tally)
        bench.file.reload()
        try bench.assertSettingsConsistent()
        let size = (try? FileManager.default.attributesOfItem(atPath: bench.home.settings.path)[.size] as? Int) ?? 0
        #expect(size < 32 * 1024, "settings.json is \(size) bytes after hostile values")
        for spec in SettingsSchema.all {
            if case .int(let range) = spec.kind, case .int(let value)? = spec.read(from: bench.file.value) { #expect(range.contains(value), "\(spec.key) = \(value) is outside \(range)") }
        }
    }

    @Test func modelsAndConnectionsTools() async throws {
        let bench = try ToolBench("adv-models")
        defer { bench.cleanUp() }
        let models = ModelsTool(gate: bench.gate(), control: bench.control, log: bench.log)
        let connections = ConnectionsTool(gate: bench.gate(), control: bench.control, log: bench.log)
        bench.control.links.withLock { links in links = (0..<3_000).map { Connection(kind: Connection.Kind.allCases[$0 % 4], name: "link \($0) " + String(repeating: "n", count: $0 % 400), enabled: $0 % 2 == 0, detail: String(repeating: "d", count: $0 % 900)) } }
        let tally = Tally()
        for action in [ModelsAction.show, .set, .effort, .undo] {
            for (label, text) in hostile + [("anthropic hostile", "anthropic:" + String(repeating: "m", count: 100_000)), ("local", "local"), ("pcc", "pcc")] {
                await probe(tally, "models \(action) \(label)") { _ = try await models.call(arguments: .init(action: action, entry: text, provider: text, value: text, id: text)) }
            }
        }
        for action in [ConnectionsAction.list, .enable, .disable, .undo] {
            for (label, text) in hostile {
                await probe(tally, "connections \(action) \(label)") { _ = try await connections.call(arguments: .init(action: action, kind: text, name: text, id: text)) }
            }
            await probe(tally, "connections \(action) real names") { _ = try await connections.call(arguments: .init(action: action, kind: "mcp", name: "link 4 " + String(repeating: "n", count: 4), id: nil)) }
        }
        await verdict("models + connections tools", tally)
        bench.file.reload()
        try bench.assertSettingsConsistent()
    }

    @Test func agendaAndWatchToolWithHostileTitlesTimesAndNumbers() async throws {
        let bench = try ToolBench("adv-agenda")
        defer { bench.cleanUp() }
        let database = try RickDatabase.inMemory()
        let agenda = AgendaStore(writer: database.writer), now = Date.now
        let tool = WatchTool(agenda: agenda, gate: bench.gate(), now: { now }, zone: { .autoupdatingCurrent }, allowsFiles: true)
        let tally = Tally()
        let dates = [Date.distantPast, .distantFuture, now, now.addingTimeInterval(1), now.addingTimeInterval(1e15), Date(timeIntervalSince1970: 0)]
        let cadences: [Cadence] = dates.map { .once($0) } + [Int.min, -1, 0, 59, 60, 899, 900, Int.max].map { .every(seconds: $0) }
            + [(-1, 0, []), (24, 0, []), (0, 60, []), (Int.max, Int.min, []), (9, 0, [0, 8, Int.min, Int.max]), (9, 0, Array(repeating: 2, count: 10_000))].map { .daily(hour: $0.0, minute: $0.1, weekdays: $0.2) }
        for kind in AgendaKind.allCases {
            for (label, text) in hostile {
                await probe(tally, "add \(kind) \(label)") { _ = try await agenda.add(AgendaDraft(kind: kind, title: text, note: text, cadence: .every(seconds: 3600), zone: text, taskID: kind == .followUp ? text : nil), now: now) }
            }
            for cadence in cadences {
                await probe(tally, "add \(kind) \(String(describing: cadence).prefix(40))") { _ = try await agenda.add(AgendaDraft(kind: kind, title: "t", note: "n", cadence: cadence, activeHours: ActiveHours(startMinute: -5, endMinute: 99_999)), now: now) }
            }
        }
        let numbers = [Int.min, -1, 0, 1, 14, 15, 1_440, Int.max]
        for action in [WatchAction.add, .list, .pause, .resume, .delete] {
            for (label, text) in hostile {
                await probe(tally, "watch \(action) \(label)") {
                    _ = try await tool.call(arguments: .init(action: action, id: text, title: text, instructions: text, every_minutes: 60, daily_at: text, days: text, active_from: text, active_until: text, check_url: text, check_file: text))
                }
            }
            for minutes in numbers {
                await probe(tally, "watch \(action) every \(minutes)") { _ = try await tool.call(arguments: .init(action: action, title: "t", instructions: "check it", every_minutes: minutes)) }
            }
        }
        let stored = try await agenda.list(Set(AgendaKind.allCases), includeEnded: true)
        #expect(stored.allSatisfy { $0.title.count <= 200 && $0.note.count <= 4_000 }, "stored text is bounded")
        #expect(stored.allSatisfy { $0.title.utf8.count <= 200 * 32 && $0.note.utf8.count <= 4_000 * 32 }, "stored bytes are bounded: \(stored.map { $0.title.utf8.count + $0.note.utf8.count }.max() ?? 0)")
        #expect(stored.count <= AgendaStore.maxActive && stored.filter { $0.kind == .watch }.count <= AgendaStore.maxWatches)
        for item in stored { if case .every(let seconds) = item.cadence { #expect((60...31_622_400).contains(seconds), "interval \(seconds)") } }
        for item in stored where item.kind == .watch { if case .every(let seconds) = item.cadence { #expect(seconds >= Cadence.minimumWatchInterval, "watch interval \(seconds)") } }
        await verdict("agenda + watch tool", tally)
        #expect(try await agenda.due(at: .distantFuture, limit: 50).count <= 50)
    }

    @Test func memoryTools() async throws {
        let bench = try ToolBench("adv-memory")
        defer { bench.cleanUp() }
        let tally = Tally()
        let gate = bench.gate()
        let memory = MemoryTool(gate: gate, store: bench.memory, userWords: "remember this and forget that")
        let edit = MemoryEditTool(gate: gate, store: bench.memory, userWords: "actually fix it and undo")
        _ = try await bench.memory.remember("The user's cat is named Pixel.", source: "q")
        for action in [MemoryAction.save, .search, .delete, .profile] {
            for (label, text) in hostile { await probe(tally, "memory \(action) \(label)") { _ = try await memory.call(arguments: .init(action: action, text: text)) } }
        }
        for action in [MemoryEditAction.list, .revise, .undo, .delete_all] {
            for (label, text) in hostile { for offset in [nil, -1, Int.max, Int.min] as [Int?] { await probe(tally, "memory_edit \(action) \(label)") { _ = try await edit.call(arguments: .init(action: action, id: text, text: text, offset: offset)) } } }
        }
        for fact in await bench.memory.list() { #expect(fact.text.count <= MemoryStore.maxFactCharacters, "stored fact within \(MemoryStore.maxFactCharacters)") }
        let sizes = try FileManager.default.contentsOfDirectory(at: bench.home.memory, includingPropertiesForKeys: [.fileSizeKey]).filter { $0.pathExtension == "md" }.map { ($0.lastPathComponent, (try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        #expect(sizes.allSatisfy { $0.1 <= MemoryStore.maxFileBytes }, "no memory file past \(MemoryStore.maxFileBytes) bytes: \(sizes.filter { $0.1 > MemoryStore.maxFileBytes })")
        await verdict("memory tools", tally)
    }

    @Test func widgetsAndCardActionsWithMalformedTrees() async throws {
        let tally = Tally()
        let node = "{\"type\":\"text\",\"text\":\"x\"}"
        var cases: [(String, String)] = [
            ("empty", ""), ("not json", "<card>"), ("array", "[1,2,3]"), ("null", "null"), ("unknown type", "{\"type\":\"nuke\"}"),
            ("32 KB plus one", "{\"type\":\"text\",\"text\":\"" + String(repeating: "x", count: WidgetLimits.bytes) + "\"}"),
            ("1 MB text", "{\"type\":\"text\",\"text\":\"" + String(repeating: "x", count: megabyte) + "\"}"),
            ("251 parts", "{\"type\":\"col\",\"children\":[" + Array(repeating: node, count: 251).joined(separator: ",") + "]}"),
            ("250 parts", "{\"type\":\"col\",\"children\":[" + Array(repeating: node, count: 249).joined(separator: ",") + "]}"),
            ("deep 11", deepJSON(11)), ("deep 1,000", deepJSON(1_000)), ("deep 100,000", deepJSON(100_000)), ("deep arrays", String(repeating: "[", count: 200_000)),
            ("NaN", "{\"type\":\"stat\",\"text\":\"a\",\"value\":NaN}"), ("Infinity", "{\"type\":\"slider\",\"value\":Infinity,\"min\":0,\"max\":1}"),
            ("1e999", "{\"type\":\"progress\",\"value\":1e999}"), ("huge int", "{\"type\":\"progress\",\"value\":99999999999999999999999999}"), ("negative", "{\"type\":\"slider\",\"value\":-1e308,\"min\":1e308,\"max\":-1e308,\"step\":0}"),
            ("slider step zero", "{\"type\":\"slider\",\"mode\":\"stepper\",\"value\":5,\"min\":0,\"max\":10,\"step\":0,\"name\":\"a\",\"run\":{\"tool\":\"settings\",\"args\":{\"value\":\"$value\"}}}"),
            ("slider huge span", "{\"type\":\"slider\",\"mode\":\"stepper\",\"value\":0,\"min\":0,\"max\":1e300,\"step\":1e-300,\"name\":\"a\",\"run\":{\"tool\":\"settings\",\"args\":{\"value\":\"$value\"}}}"),
            ("chart NaN points", "{\"type\":\"chart\",\"chart\":\"line\",\"points\":[{\"label\":\"a\",\"value\":1e999},{\"label\":\"b\",\"value\":-1e999}]}"),
            ("chart 10k points", "{\"type\":\"chart\",\"chart\":\"bar\",\"points\":[" + Array(repeating: "{\"label\":\"a\",\"value\":1}", count: 10_000).joined(separator: ",") + "]}"),
            ("table 60x12 ragged", "{\"type\":\"table\",\"columns\":[\"a\"],\"rows\":[[\"1\",\"2\",\"3\"],[],[\"x\"]]}"),
            ("duplicate ids", "{\"type\":\"col\",\"children\":[{\"type\":\"text\",\"id\":\"a\"},{\"type\":\"text\",\"id\":\"a\"}]}"),
            ("id too long", "{\"type\":\"text\",\"id\":\"" + String(repeating: "i", count: 10_000) + "\"}"),
            ("action cycles", "{\"type\":\"button\",\"text\":\"b\",\"action\":\"go\",\"run\":{\"tool\":\"card\",\"args\":{}}}"),
            ("action 13 args", "{\"type\":\"button\",\"text\":\"b\",\"action\":\"go\",\"run\":{\"tool\":\"t\",\"args\":{" + (0..<13).map { "\"a\($0)\":1" }.joined(separator: ",") + "}}}"),
            ("action 2KB arg", "{\"type\":\"button\",\"text\":\"b\",\"action\":\"go\",\"run\":{\"tool\":\"t\",\"args\":{\"a\":\"" + String(repeating: "z", count: 2_001) + "\"}}}"),
            ("html 20k", "{\"type\":\"html\",\"html\":\"" + String(repeating: "<b>", count: 7_000) + "\"}"),
            ("script html", "{\"type\":\"html\",\"html\":\"<script>alert(1)</script><img src=x onerror=alert(1)>\"}"),
            ("bad urls", "{\"type\":\"image\",\"text\":\"javascript:alert(1)\",\"source\":{\"url\":\"file:///etc/passwd\"}}"),
            ("date range reversed", "{\"type\":\"date\",\"from\":\"9999-12-31\",\"to\":\"0001-01-01\",\"name\":\"d\"}"),
            ("timer huge", "{\"type\":\"timer\",\"value\":1e18,\"name\":\"t\"}"),
            ("unicode keys", "{\"type\":\"text\",\"te\\u0000xt\":\"x\",\"text\":\"\\ud800\"}"),
        ]
        for (label, text) in hostile { cases.append(("text field \(label)", "{\"type\":\"text\",\"text\":" + (String(data: try JSONSerialization.data(withJSONObject: [String(text.prefix(30_000))]), encoding: .utf8) ?? "[]").dropFirst().dropLast() + "}")) }
        var accepted = 0
        for (label, json) in cases {
            await probe(tally, "widget \(label)", limit: 2) { if (try? WidgetTree(json: json)) != nil { throw CancellationError() } }
            if (try? WidgetTree(json: json)) != nil { accepted += 1 }
        }
        for (label, json) in cases {
            await probe(tally, "stored card \(label)", limit: 2) {
                _ = try? JSONDecoder().decode(WidgetCard.self, from: Data(("{\"id\":\"w1\",\"fallback\":\"f\",\"tree\":" + json + "}").utf8))
                _ = try? JSONDecoder().decode(WidgetPatch.self, from: Data(json.utf8))
                _ = try? JSONDecoder().decode([ContentBlock].self, from: Data(json.utf8))
            }
        }
        let numbers: [WidgetAction.Value] = [.number(.nan), .number(.infinity), .number(-.infinity), .number(1e308), .number(-1e308), .number(Double(Int64.max)), .number(1e15), .number(-0.0), .number(5e-324), .flag(true), .text(String(repeating: "t", count: megabyte))]
        let actions = CardActions { _ in [] }
        for value in numbers {
            let action = WidgetAction(tool: "settings", args: ["value": value, "key": .text("x")])
            await probe(tally, "card action value") { _ = action.json; _ = action.textJSON; _ = action.summary; _ = await actions.run(action, origin: .cardTap) }
        }
        await probe(tally, "action decode junk") { for junk in ["{}", "{\"tool\":1}", "{\"tool\":\"t\",\"args\":[1]}", "{\"tool\":\"t\",\"args\":{\"a\":{\"b\":1}}}", deepJSON(500, open: "{\"tool\":\"t\",\"args\":", close: "}")] { _ = try? JSONDecoder().decode(WidgetAction.self, from: Data(junk.utf8)) } }
        await verdict("widget validation + card actions, \(cases.count) trees (\(accepted) accepted)", tally)
        #expect(accepted >= 2)
    }
}
