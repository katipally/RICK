import CoreGraphics
import Foundation
import Testing
@testable import RChat
@testable import RComputer

private func near(_ a: CGPoint, _ b: CGPoint, _ tolerance: CGFloat = 0.01) -> Bool { abs(a.x - b.x) <= tolerance && abs(a.y - b.y) <= tolerance }

// MARK: Shown pixel to screen point

@Test func aRetinaCaptureMapsAShownPixelOntoThePointsOfTheWindowNotThePixels() {
    // A 1512x982 point window captured at its native 3024x1964 and shown at 1568x1018.
    let window = CGRect(x: 100, y: 50, width: 1_512, height: 982)
    let view = ModelView(capture: CGSize(width: 3_024, height: 1_964), region: CGRect(x: 0, y: 0, width: 3_024, height: 1_964), size: CGSize(width: 1_568, height: 1_018))
    let point = view.screenRect(CGRect(x: 784, y: 509, width: 0, height: 0), window: window).origin
    #expect(near(point, CGPoint(x: 100 + 784 * 1_512 / 1_568, y: 50 + 509 * 982 / 1_018)), "\(point)")
    #expect(point.x < window.maxX && point.y < window.maxY, "a point of the shown image never lands outside the window's points")
}

@Test func aOneXCaptureNeedsNoScaleAndTheSameWindowMapsTheSameAtAnyDensity() {
    let window = CGRect(x: 40, y: 30, width: 1_000, height: 700)
    let oneX = ModelView.whole(CGSize(width: 1_000, height: 700))
    let twoX = ModelView.whole(CGSize(width: 2_000, height: 1_400))
    #expect(near(oneX.screenRect(CGRect(x: 250, y: 100, width: 0, height: 0), window: window).origin, CGPoint(x: 290, y: 130)))
    #expect(near(twoX.screenRect(CGRect(x: 500, y: 200, width: 0, height: 0), window: window).origin, CGPoint(x: 290, y: 130)), "the same spot at twice the pixels")
}

@Test func aWindowAcrossTwoDisplaysOfDifferentDensityMapsLinearlyAcrossTheSeam() {
    // The left display is 1x and ends at x = 1920, the right is 2x. The window spans 1500...2300 and is captured at the density of the display most of it is on: 2x.
    let window = CGRect(x: 1_500, y: 100, width: 800, height: 500)
    let view = ModelView.whole(CGSize(width: 1_600, height: 1_000))
    #expect(near(view.screenRect(CGRect(x: 400, y: 0, width: 0, height: 0), window: window).origin, CGPoint(x: 1_700, y: 100)), "left of the seam")
    #expect(near(view.screenRect(CGRect(x: 900, y: 0, width: 0, height: 0), window: window).origin, CGPoint(x: 1_950, y: 100)), "right of the seam, on the other display")
    let atOneX = ModelView.whole(CGSize(width: 800, height: 500))
    #expect(near(atOneX.screenRect(CGRect(x: 450, y: 0, width: 0, height: 0), window: window).origin, CGPoint(x: 1_950, y: 100)), "a capture at the other density lands on the same point")
}

@Test func aCroppedViewAddsItsOffsetBeforeScalingToPoints() {
    let window = CGRect(x: 10, y: 20, width: 1_512, height: 982)
    let view = ModelView(capture: CGSize(width: 3_024, height: 1_964), region: CGRect(x: 600, y: 400, width: 1_200, height: 800), size: CGSize(width: 600, height: 400))
    // Shown (300, 200) is the middle of the crop: capture (1200, 800), which is the middle of the window.
    #expect(near(view.screenRect(CGRect(x: 300, y: 200, width: 0, height: 0), window: window).origin, CGPoint(x: 10 + 600, y: 20 + 400)))
    let box = view.screenRect(CGRect(x: 0, y: 0, width: 600, height: 400), window: window)
    #expect(near(box.origin, CGPoint(x: 10 + 300, y: 20 + 200)) && abs(box.width - 600) < 0.01 && abs(box.height - 400) < 0.01, "\(box)")
}

@Test func theMapBackToTheShownImageIsTheInverseForEveryView() {
    let window = CGRect(x: 1_500, y: 100, width: 800, height: 500)
    for view in [ModelView.whole(CGSize(width: 1_600, height: 1_000)),
                 ModelView(capture: CGSize(width: 1_600, height: 1_000), region: CGRect(x: 200, y: 100, width: 800, height: 600), size: CGSize(width: 400, height: 300))] {
        let shown = CGRect(x: 37, y: 41, width: 120, height: 80)
        let back = view.shownRect(screen: view.screenRect(shown, window: window), window: window)
        #expect(abs(back.minX - shown.minX) < 0.001 && abs(back.minY - shown.minY) < 0.001 && abs(back.width - shown.width) < 0.001 && abs(back.height - shown.height) < 0.001)
    }
}

// MARK: Through the driver's own route

@Test func theDriversPixelFrameAndTheModelViewAgreeOnTheSamePoint() throws {
    let window = CGRect(x: 100, y: 50, width: 1_512, height: 982)
    let view = ModelView(capture: CGSize(width: 3_024, height: 1_964), region: CGRect(x: 0, y: 0, width: 3_024, height: 1_964), size: CGSize(width: 1_568, height: 1_018))
    let pixel = view.capturePixel(x: 1_200, y: 40)
    let driver = try PixelFrame(live: window, capture: view.capture, captured: window).screenPoint(x: Double(pixel.x), y: Double(pixel.y))
    #expect(near(driver, view.screenRect(CGRect(x: 1_200, y: 40, width: 0, height: 0), window: window).origin, 0.5), "the integer capture pixel costs at most half a pixel of a point")
}

@Test func aPixelClickIsPostedAtTheWindowsPointsOnARetinaCapture() async throws {
    let bounds = CGRect(x: 100, y: 200, width: 400, height: 300)
    let host = FakeRealHost()
    let input = NativeComputerInput(windows: FakeWindows(frames: [42: ComputerWindowFrame(pid: 777, bounds: bounds, isOnScreen: true)]), real: host, realPointer: { true },
                                    layouts: FixedLayouts(), takeover: FakeMonitor(), menus: RecordingMenus(), pause: { _ in })
    let capture = ComputerCapture(id: "c1", pid: 777, windowID: 42, bounds: bounds, pixelSize: CGSize(width: 800, height: 600))
    let view = ModelView(capture: capture.pixelSize, region: CGRect(origin: .zero, size: capture.pixelSize), size: CGSize(width: 400, height: 300))
    let shown = CGPoint(x: 300, y: 20)
    let pixel = view.capturePixel(x: Int(shown.x), y: Int(shown.y))
    let request = ComputerInputRequest(tool: "click", arguments: ComputerArguments(["x": .number(Double(pixel.x)), "y": .number(Double(pixel.y)), "button": .string("right")]), session: "s",
                                       target: ComputerInputTarget(pid: 777, windowID: 42, resolved: nil, capture: capture))
    _ = try await input.click(request)
    let down = try #require(host.posted.first { $0.type == .rightMouseDown })
    #expect(near(down.location, view.screenRect(CGRect(origin: shown, size: .zero), window: bounds).origin), "\(down.location)")
    #expect(near(down.location, CGPoint(x: 400, y: 220)), "shown pixel (300, 20) of a 400 px view of a 400 pt window is 300 pt across and 20 pt down")
}

// MARK: Image limits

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

@Test func otherProvidersKeepTheirOwnLimitAndTheViewCarriesTheClaudeOne() {
    let capture = CGSize(width: 3_024, height: 1_964)
    let budget = ImageBudget.maxPixels(contextSize: 128_000)
    let claude = ModelView.choose(capture: capture, text: [], maxPixels: budget, limit: .claudeStandard)
    #expect(ImageBudget.Limit.claudeStandard.fits(width: Int(claude.size.width), height: Int(claude.size.height)))
    #expect(ModelView.choose(capture: capture, text: [], maxPixels: budget, limit: .general).size.width > claude.size.width)
}

// MARK: Captures that are not the window's frame

@Test func aCaptureThatAlsoHoldsTheWindowShadowIsNotTakenForItsFrame() {
    let frame = CGRect(x: 0, y: 0, width: 1_000, height: 700)
    #expect(WindowCapture.holdsFrame(width: 2_000, height: 1_400, frame: frame) && WindowCapture.holdsFrame(width: 1_000, height: 700, frame: frame))
    #expect(WindowCapture.holdsFrame(width: 2_000, height: 1_401, frame: frame), "a pixel of rounding")
    #expect(!WindowCapture.holdsFrame(width: 2_120, height: 1_520, frame: frame), "30 pt of shadow on every side of a 2x capture")
    #expect(!WindowCapture.holdsFrame(width: 100, height: 100, frame: .zero))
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

@Test func theViewsOwnMapsGiveTheRectsTheAppControlFormulasUsedToGive() {
    let window = CGRect(x: 120, y: 80, width: 900, height: 640)
    for view in [ModelView.whole(CGSize(width: 1_800, height: 1_280)), ModelView(capture: CGSize(width: 1_800, height: 1_280), region: CGRect(x: 300, y: 200, width: 900, height: 640), size: CGSize(width: 450, height: 320))] {
        let frame = CGRect(x: 200, y: 150, width: 140, height: 40)
        let toCapture = CGSize(width: view.capture.width / window.width, height: view.capture.height / window.height)
        let boxBefore = view.shownRect(CGRect(x: (frame.minX - window.minX) * toCapture.width, y: (frame.minY - window.minY) * toCapture.height, width: frame.width * toCapture.width, height: frame.height * toCapture.height))
        let box = view.shownRect(screen: frame, window: window)
        #expect(abs(box.minX - boxBefore.minX) < 1e-9 && abs(box.minY - boxBefore.minY) < 1e-9 && abs(box.width - boxBefore.width) < 1e-9 && abs(box.height - boxBefore.height) < 1e-9)
        let middleBefore = view.shownRect(CGRect(x: (frame.midX - window.minX) * view.capture.width / window.width, y: (frame.midY - window.minY) * view.capture.height / window.height, width: 0, height: 0)).origin
        #expect(near(view.shownRect(screen: CGRect(x: frame.midX, y: frame.midY, width: 0, height: 0), window: window).origin, middleBefore, 1e-9))
        let pixels = CGRect(x: 40, y: 30, width: 120, height: 60), rect = view.captureRect(pixels)
        let screenBefore = CGRect(x: window.minX + rect.minX * window.width / view.capture.width, y: window.minY + rect.minY * window.height / view.capture.height, width: rect.width * window.width / view.capture.width, height: rect.height * window.height / view.capture.height)
        let screen = view.screenRect(pixels, window: window)
        #expect(abs(screen.minX - screenBefore.minX) < 1e-9 && abs(screen.minY - screenBefore.minY) < 1e-9 && abs(screen.width - screenBefore.width) < 1e-9 && abs(screen.height - screenBefore.height) < 1e-9)
    }
}
