import CoreGraphics
import Testing
import RChat
@testable import RComputer

@Test func claudeIsGivenTheLimitOfItsTierFromTheModelId() {
    func limit(_ model: String, _ provider: String? = "Anthropic") -> ImageBudget.Limit { .of(provider: provider, model: model) }
    for id in ["claude-opus-4-7", "claude-opus-4-8", "claude-opus-5", "claude-opus-5-5", "claude-sonnet-5", "claude-sonnet-5-5 (Anthropic)", "claude-haiku-5-5", "claude-fable-5-2", "claude-mythos-5", "claude-mythos-preview"] {
        #expect(limit(id) == .claudeHighResolution, "\(id)")
    }
    for id in ["claude-opus-4-6", "claude-sonnet-4-6", "claude-sonnet-4-5-20250929", "claude-opus-4-5-20251101", "claude-haiku-4-5-20251001", "claude-opus-4", "claude-3-5-sonnet-20241022", "claude-sonnet-4-20250514", "claude-unknown"] {
        #expect(limit(id) == .claudeStandard, "\(id)")
    }
    #expect(limit("anthropic/claude-opus-4-7 (OpenRouter)", "OpenRouter") == .claudeHighResolution && limit("claude-sonnet-4-6", nil) == .claudeStandard, "a Claude model keeps its limit behind another provider")
    #expect(limit("gpt-5", "OpenAI") == .general && limit("gemini-3-pro", "Google") == .general && limit("MiniMax-M2", "MiniMax") == .general && ImageBudget.Limit.of(provider: nil, model: nil) == .general)
}

@Test func anImageForClaudeNeverNeedsTheApisOwnResize() {
    let capture = CGSize(width: 3_024, height: 1_964)
    let budget = ImageBudget.maxPixels(contextSize: 200_000)
    for limit in [ImageBudget.Limit.claudeStandard, .claudeHighResolution] {
        for size in [capture, CGSize(width: 1_920, height: 1_080), CGSize(width: 9_000, height: 1_200), CGSize(width: 600, height: 4_000), CGSize(width: 300, height: 200)] {
            let shown = ImageBudget.shown(size, maxPixels: budget, limit: limit)
            #expect(limit.fits(width: Int(shown.width), height: Int(shown.height)), "\(size) -> \(shown) for \(limit)")
            #expect(shown.width <= size.width && shown.height <= size.height, "never enlarged")
            #expect(abs(shown.width / shown.height - size.width / size.height) / (size.width / size.height) < 0.03, "aspect kept: \(size) -> \(shown)")
        }
    }
}

@Test func theOldBudgetLetClaudeStandardResizeAScreenshotItAimedOn() {
    let budget = ImageBudget.maxPixels(contextSize: 200_000)
    let old = ImageBudget.shown(CGSize(width: 3_024, height: 1_964), maxPixels: budget, limit: .general)
    #expect(!ImageBudget.Limit.claudeStandard.fits(width: Int(old.width), height: Int(old.height)), "\(old) is over the 1,568 patch cap, so the API shrinks it and every x and y is off")
    let capped = ImageBudget.shown(CGSize(width: 3_024, height: 1_964), maxPixels: budget, limit: .claudeStandard)
    #expect(ImageBudget.Limit.claudeStandard.fits(width: Int(capped.width), height: Int(capped.height)), "\(capped)")
    let high = ImageBudget.shown(CGSize(width: 3_024, height: 1_964), maxPixels: budget, limit: .claudeHighResolution)
    #expect(high.width > capped.width && high.width <= 2_576, "a high-resolution model keeps more detail: \(high)")
}

@Test func fitShrinksTheLongSideToTheEdgeKeepingTheAspectAndNeverUpscales() {
    #expect(WindowCapture.fit(CGSize(width: 2_000, height: 1_000), maxEdge: 500) == CGSize(width: 500, height: 250))
    #expect(WindowCapture.fit(CGSize(width: 400, height: 300), maxEdge: 500) == CGSize(width: 400, height: 300))
    #expect(WindowCapture.fit(CGSize(width: 2_000, height: 1_000), maxEdge: 0) == CGSize(width: 2_000, height: 1_000), "0 is native resolution")
    #expect(WindowCapture.fit(CGSize(width: 10_000, height: 1), maxEdge: 100) == CGSize(width: 100, height: 1), "never below one pixel")
}

@Test func everyClaudeIdInTheModelCatalogGetsTheHighResolutionTierAndAnotherProviderTheGeneralOne() {
    for id in ["claude-fable-5-1", "claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5"] {
        #expect(ImageBudget.Limit.of(provider: "anthropic", model: "\(id) (Anthropic)") == .claudeHighResolution && ImageBudget.Limit.of(provider: "anthropic", model: id) == .claudeHighResolution, "\(id)")
    }
    #expect(ImageBudget.Limit.claudeHighResolution == ImageBudget.Limit(longEdge: 2_576, patches: 4_784))
    for (provider, model) in [("openai", "gpt-5"), ("google", "gemini-3-pro"), ("minimax", "MiniMax-M2"), ("custom", "local-vlm")] {
        #expect(ImageBudget.Limit.of(provider: provider, model: model) == .general, "\(provider)")
    }
}
