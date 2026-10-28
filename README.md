# Rick

Rick is a native macOS 27+ notch chat app. Its only AI provider is Apple's on-device `SystemLanguageModel`, accessed directly through the Foundation Models framework. It has no cloud model adapter, API key field, provider account, or fallback to a hosted model.

## Requirements and launch

Open `dist/Rick.app`. Hover over or click the notch, or choose **Open Rick** from the **Rick** menu. Displays without a physical notch get a compact notch at the top center.

Rick requires an Apple Intelligence compatible Mac, Apple Intelligence enabled in System Settings, and the on-device model ready. macOS 27 alone does not guarantee model availability. Rick checks availability at launch, before sending, and while the interface is open. Settings explains disabled, ineligible, downloading/preparing, and unknown availability states.

The Foundation Models framework first shipped in macOS 26. This app targets macOS 27 and uses the newer native image prompt, usage, context-size, and token-counting APIs. It uses the local `SystemLanguageModel`; Apple's Private Cloud Compute model is not enabled.

## Chat and settings

- Black notch UI, animated expansion, activity glow, and detached Liquid Glass composer.
- Streaming answers, Markdown, copy, stop, and retry. Apple's cumulative response snapshots replace the current answer instead of being appended twice.
- Images and UTF-8 text/source files through the paperclip or drag and drop. Images use macOS 27's native multimodal attachments; no external vision service or OCR fallback is used. Images are resized to bound token use and latency. Image files may be up to 20 MB; text files up to 200 KB. PDF and other binary documents are not supported.
- Local conversation history, rename, delete, and continue. Retry replaces the previous assistant response in visible history. Instructions, user prompts, and assistant answers retain their distinct roles when rebuilding a local session.
- Apple Intelligence availability and current context size, session timeout, local reply token budget, and custom instructions. No unsupported reasoning selector is shown.
- Local database: `~/Library/Application Support/Rick/rick.sqlite`. Upgrading removes legacy provider metadata and selection settings while preserving conversations. Rick no longer accesses Keychain.

Rick counts tokens using the on-device model's APIs and its reported context size. As a chat grows, the oldest turns are omitted from the next inference request, with a visible notice; the full transcript stays in History. An individual prompt, image, or instruction that cannot fit produces an actionable error. The requested reply budget is capped at half the reported context size. On macOS builds where Apple’s token-counting service rejects image prompts, Rick lets native generation enforce the context limit and retries with older turns removed only if the framework reports a context overflow before output begins. This stays on the same local model.

Voice, memory graphs, screen recording, computer control, app integrations, scheduled tasks, and background agents are excluded. Inference runs locally. Markdown links remain normal links; externally hosted Markdown images can still be loaded by the renderer.

## Build

Requires Xcode 27+ and XcodeGen. Open `Rick.xcodeproj` and run the **Rick** scheme, or:

```sh
./scripts/build.sh
```

The script builds Release and creates an ad hoc signed `dist/Rick.app` for local use. For distribution, configure your Apple signing team and notarization. `project.yml` is the project source; run `xcodegen generate` after changing it.

## Verification

```sh
swift test --package-path Packages/RickKit
```

Automated checks cover snapshot streaming, error propagation, transcript roles, image conversion, context shedding, reply budgets, availability messaging, local database persistence, deletion, preferences, and upgrading from the provider-based schema. Tests use scripted local model responses, so they can run without downloading model assets. An additional real-inference test is opt-in:

```sh
RICK_RUN_LOCAL_MODEL_TESTS=1 swift test --package-path Packages/RickKit --filter realAppleLocalGeneration
```

Verified against Apple's installed macOS 27 SDK with Xcode 27.1. Real on-device chat, follow-up context, native image understanding, saved-history continuation, and interruption were also tested in the running app.

Apple references: [What's new in macOS 27](https://developer.apple.com/macos/whats-new/), [Foundation Models updates](https://developer.apple.com/documentation/updates/foundationmodels), [WWDC26 framework updates](https://developer.apple.com/videos/play/wwdc2026/241/).
