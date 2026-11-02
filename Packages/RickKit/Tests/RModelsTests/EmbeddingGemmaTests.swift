import Foundation
import RHome
import RTools
import Testing
import Tokenizers
@testable import RModels

private func dot(_ a: [Float], _ b: [Float]) -> Float { zip(a, b).reduce(0) { $0 + $1.0 * $1.1 } }

@Suite struct EmbeddingGemmaOfflineTests {
    @Test func missingModelIsNotInstalledAndNeverLoads() async throws {
        let empty = FileManager.default.temporaryDirectory.appending(path: "rick-embed-\(UUID().uuidString)")
        let model = EmbeddingGemma(directory: empty)
        await #expect(throws: EmbedderError.notInstalled) { try await model.embed(["a"], as: .document) }
        #expect(!EmbeddingGemmaInstall.isInstalled(empty))
    }

    @Test func shortMemoryIsReportedNotThrownAsACrash() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "rick-embed-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in EmbeddingGemmaInstall.files.map(\.name) + [EmbeddingGemmaInstall.weightsName] { FileManager.default.createFile(atPath: folder.appending(path: name).path, contents: Data()) }
        let model = EmbeddingGemma(directory: folder, availableMemory: { 0 })
        await #expect(throws: EmbedderError.self) { try await model.embed(["a"], as: .document) }
    }
}

/// Downloads the model into the real models folder when it is missing (about 190 MB), then checks the vectors against mlx-vlm's reference.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["RICK_RUN_EMBED_TESTS"] == "1"))
struct EmbeddingGemmaRealTests {
    @Test func vectorsMatchTheReferenceAndRankByMeaning() async throws {
        try configureTestMetalLibrary()
        let model = EmbeddingGemma.standard()
        try await model.install()
        let query = try await model.embed(["tax forms"], as: .query)[0]
        let document = try await model.embed(["1099-INT_2024.pdf"], as: .document)[0]
        #expect(query.count == 256)
        let reference: [Float] = [0.0238, -0.0334, 0.0312, -0.0639, -0.0361, 0.0631]
        for (got, want) in zip(query, reference) { #expect(abs(got - want) < 0.01) }
        let plumber = try await model.embed(["invoice for the plumber"], as: .document)[0]
        let asked = try await model.embed(["money paid to the plumber"], as: .query)[0]
        #expect(abs(dot(plumber, asked) - 0.8777) < 0.02)
        #expect(dot(plumber, asked) > dot(document, asked))
        #expect(abs(dot(query, query) - 1) < 1e-3)
        await model.unload()
    }

    @Test func promptsStartWithBosAndEndWithEosEvenWhenCut() async throws {
        let directory = RickHome.resolved().models.appendingPathComponent("embeddinggemma-2-text-4bit", isDirectory: true)
        let tokenizer = try await AutoTokenizer.from(modelFolder: directory)
        for text in ["tax forms", String(repeating: "a long file name with many words ", count: 40)] {
            for role in [EmbeddingRole.query, .document] {
                let tokens = EmbeddingGemma.tokens(for: text, as: role, tokenizer: tokenizer)
                #expect(tokens.first == 2 && tokens.last == 1 && tokens.count <= EmbeddingGemma.maxTokens)
                #expect(!tokens.dropFirst().dropLast().contains(2) && !tokens.dropFirst().dropLast().contains(1))
            }
        }
        #expect(EmbeddingGemma.tokens(for: String(repeating: "word ", count: 400), as: .document, tokenizer: tokenizer).count == EmbeddingGemma.maxTokens)
    }

    @Test func fileNameQueriesFindTheirFileInTheTopThree() async throws {
        try configureTestMetalLibrary()
        let model = EmbeddingGemma.standard()
        try await model.install()
        let names = fileNames.map(\.0)
        let documents = try await model.embed(names, as: .document)
        let queries = try await model.embed(fileNames.compactMap(\.1), as: .query)
        var ranks: [String] = []
        for (query, (want, asked)) in zip(queries, fileNames.filter { $0.1 != nil }) {
            let order = documents.indices.sorted { dot(query, documents[$0]) > dot(query, documents[$1]) }
            let rank = order.firstIndex { names[$0] == want }! + 1
            ranks.append("\(asked!) -> \(rank)")
            #expect(rank <= 3, "\(asked!) ranked \(want) \(rank)th")
        }
        print("EMBED_RANKS \(ranks.joined(separator: "; "))")
        let again = try await model.embed([names[0], names[0]], as: .document)
        #expect(abs(dot(again[0], again[1]) - 1) < 1e-3)
        #expect(abs(dot(again[0], documents[0]) - 1) < 1e-2, "batching and padding must not move a vector")
        await model.unload()
    }
}

/// 50 file names; the ten with a second value are searched for in plain words.
private let fileNames: [(String, String?)] = [
    ("1099-INT_2024.pdf", nil), ("invoice_plumber_march.pdf", "money paid to the plumber"), ("resume_yashwanth_2026.docx", "my cv"),
    ("lease_agreement_apartment_signed.pdf", "rental contract for my flat"), ("passport_scan.jpg", nil), ("IMG_4821_beach_sunset.heic", nil),
    ("team_offsite_budget.xlsx", nil), ("thesis_chapter3_methods.docx", nil), ("flight_confirmation_tokyo.pdf", "tickets to Japan"),
    ("car_insurance_policy_renewal.pdf", nil), ("meeting_notes_product_roadmap.md", nil), ("wedding_photos_album_cover.png", nil),
    ("electricity_bill_october.pdf", "how much power did we use"), ("recipe_banana_bread.txt", nil), ("python_flask_api_tutorial.ipynb", nil),
    ("health_insurance_card_front.png", nil), ("kubernetes_cluster_diagram.svg", nil), ("grocery_list.txt", nil), ("W2_2025_employer.pdf", nil),
    ("birthday_party_invite.pages", nil), ("quarterly_sales_report_Q3.pptx", nil), ("dog_vaccination_records.pdf", "my dog's shots"),
    ("mortgage_statement_september.pdf", "what I owe on the house loan"), ("conference_talk_slides_swiftui.key", "slides for the SwiftUI talk"),
    ("bank_statement_checking_august.pdf", nil), ("screenshot_error_dialog.png", nil), ("holiday_card_list.numbers", nil),
    ("spotify_playlist_export.csv", nil), ("tax_return_2023_final.pdf", nil), ("gym_membership_contract.pdf", nil),
    ("podcast_episode_42_interview.mp3", nil), ("apartment_floor_plan.pdf", nil), ("job_offer_letter_acme.pdf", "letter offering me the job at Acme"),
    ("laptop_warranty_receipt.pdf", nil), ("travel_itinerary_italy_summer.docx", nil), ("blood_test_results_june.pdf", nil),
    ("logo_final_v3.ai", nil), ("user_research_interview_transcripts.docx", nil), ("budget_2026_household.xlsx", nil),
    ("dentist_appointment_reminder.eml", nil), ("kids_school_report_card.pdf", nil), ("wifi_router_setup_guide.pdf", nil),
    ("new_york_trip_photos.zip", nil), ("book_notes_atomic_habits.md", "notes from reading Atomic Habits"),
    ("security_camera_footage_front_door.mp4", nil), ("credit_card_statement_visa.pdf", nil), ("moving_checklist.md", nil),
    ("old_backup_archive_2019.tar.gz", nil), ("cover_letter_google.docx", nil), ("drivers_license_renewal_form.pdf", nil),
]
