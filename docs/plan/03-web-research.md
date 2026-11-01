# Rick web research (as of 2026-11-01)

Legend: [V] = read on a primary or near-primary page this session. [S] = secondary/blog/aggregator only. [U] = could not verify. Search snippets were AI-summarized by the tool, so anything not marked [V] should be re-checked before it drives a decision. Nothing here is filled from memory.

Naming note from sources: macOS 27 ships as "macOS 27 Golden Gate" [S]. iOS 27, macOS 27 released 2026-09-14 per aiweekly [S]. Current shipping macOS is 27.0.1 (26A434, 2026-09-28), with 27.2 beta 2 around [S: mixed-news].

---------------------------------------------------------------------
## 1. COMPETITORS

### 1a. Meta Muse
- Launch: 2026-09-08, iOS, Android, web, WhatsApp. US adults first. [S] https://theneuron.ai/explainer-articles/how-to-get-started-with-meta-muse/
- Architecture: cloud agent in its own persistent VM with browser, runs after you close the app. [S] same URL. Meta admits prompt injection is unresolved; "Confidential VM" planned, not shipped.
- Mac app: announced 2026-09-17. Works with files and built-in apps (Messages, Calendar, Notes, Mail), form filling, opt-in permissions, optional Full Disk Access, confirmation for sensitive actions. Local tasks depend on the Mac being awake. Mechanism (AX vs screenshots) is NOT stated anywhere I read. [S] https://www.remio.ai/post/meta-muse-for-mac-can-act-across-your-desktop-but-permission-is-the-product , https://hypebeast.com/2026/9/meta-muse-ai-mac-app-turns-desktop-into-smart-agent
- Pricing (per TechCrunch via The Neuron): Free $0, Power $20/mo, Maximum $100/mo. Card required even on free. Up to 100M tokens/week on free per Alex Heath interview. [S, pricing sources conflict, no official page seen]
- Praise: speed (claimed 200+ tok/s), "OpenClaw for normies" (Alex Heath). [S]
- Complaints: privacy (ZDNET "worst AI agent for privacy"), training on data by default with opt-out, Reuters-reported internal staff posts on guardrail bypasses and silent stalls, credential-storage concern raised by Amazon, usage caps burn fast (one reviewer hit 81% of weekly cap in a day), expired-discount shopping error. [S] https://www.theweek.in/news/sci-tech/2026/09/09/meta-says-its-muse-personal-ai-assistant-which-can-spend-your-money-is-safe-and-secure-is-it.html , https://www.eesel.ai/blog/meta-muse-agent-review , https://www.implicator.ai/meta-muse-ai-agent-internal-security-flaws/ . I did not open every one; treat details as unverified individually.
- OpenMausBot: independent desktop app, "team of agents as chat contacts", local-first, data in ~/.openmausbot, ~4,015 GitHub stars, TypeScript. Positioned as a Grok Bot alternative that also targets Muse. License claims CONFLICT (MIT vs Apache-2.0 core vs PolyForm Noncommercial). I did not open the repo. [S/U] https://www.opensourcealternatives.to/item/openmausbot , https://baeseokjae.github.io/posts/openmausbot-grok-bot-alternative/
- Unrelated unverified: Digg item about an "OpenMuse" clone. [U] https://digg.com/tech/s9utiwhe

### 1b. "grockbot" = most likely xAI "Grok Bot"
Candidates:
1. xAI Grok Bot (most likely). Beta launched ~2026-08-11. Desktop app macOS + Windows, iPhone companion. Each account has a persistent cloud Linux VM with browser, filesystem, terminal, connectors (Gmail, Calendar, Drive, Outlook, Teams, SharePoint, Salesforce), MCP, schedules, Cursor triggers. $200/mo standalone after 14-day trial; included in SuperGrok Heavy, Cursor Ultra, Cursor Teams Premium. Cloud-only, locked to xAI models, memory not inspectable/exportable, no email/Slack/Telegram channels. Built with Cursor tech. [S, vendor-biased: Vellum, 2026-08-20] https://www.vellum.ai/blog/official-grok-bot-breakdown ; also https://interestingengineering.com/ai-robotics/xai-grok-bot-computer-agent , https://www.igeeksblog.com/grok-bot-macos-ios-launch/ . No xAI primary page seen. No independent user reviews found.
2. OpenMausBot is explicitly pitched as an open alternative to Grok Bot (see 1a). Matches the owner's "Muse, grockbot, Hermes" list well.
3. OpenClaw/Clawdbot: the open-source agent that both Hermes and Muse get compared to ("OpenClaw for normies"). It is the ecosystem reference but not named "grokbot". [S] https://docs.openclaw.ai/start/why-openclaw/openclaw-and-hermes-agent.md
Conclusion: Grok Bot (xAI). Confidence moderate-high from name similarity plus Aug 2026 launch timing.

### 1c. Hermes Agent (Nous Research)
- MIT, Python, "built-in learning loop" (auto-creates SKILL.md skills), memory, subagents. Stars: ~232,300 stars, 46,300 forks on 2026-08-18; ~214k on 2026-07-13 (TechCrunch via guide); 160k on 2026-05-25. Latest seen v0.20.4. [S, vendor guide] https://www.poster.ly/guides/hermes-guide
- Messaging gateway: 30+ platforms (Telegram, Discord, Slack, WhatsApp, Signal, Matrix, Teams). Gateway arrived v0.10 April 2026 per a stats page. Native desktop app in public preview since June 2026. Model-agnostic, needs native tool calling; local models want ~32GB RAM and large context, default Ollama context too small. [S]
- Computer use on macOS: bundled cua-driver over MCP. AX tree plus per-process event posting, no cursor/focus steal. Needs Accessibility + Screen Recording for identity com.trycua.driver. Relies on PRIVATE SkyLight SPIs, docs warn Apple can change them in any OS update. Background input ~5-20 ms/event. Text-only models degrade to AX-only mode. [V] https://hermes-agent.nousresearch.com/docs/user-guide/features/computer-use
- Praise: easy setup, memory, checkpoint/rollback of working dir, learning loop. Complaints: "structured note-taking" not intelligence, needs 50+ similar tasks to pay off, fewer releases (less battle tested), skill marketplace supply-chain risk, CSA note (2026-05-04) lists 3 vulns. [S: kilo.ai Reddit analysis (author is a vendor marketer), DEV.to reviews] https://kilo.ai/articles/openclaw-vs-hermes-what-reddit-says

### 1d. OpenAI Codex computer use (Mac)
- Shipped ~2026-04-16, macOS only, EU/UK excluded at launch. [S] https://the-decoder.com/openai-turns-codex-into-an-always-on-coding-agent-that-watches-your-screen/
- How it works: reads the app AX tree as main context (not screenshots); screenshots, coordinate clicks, AppleScript are fallbacks. Parallel virtual cursors, apps not brought to front, cursor tinted from wallpaper. Lineage: Sky (acquired). Permission onboarding flow praised. [V] https://www.macstories.net/?p=196899 (MacStories, ~2026-04-17)
- Praise: "best computer use feature I've tested", more precise than Anthropic and Perplexity (author's view). Limits: slower than a skilled human, AX output verbose/nested, speed depends on model. Main ChatGPT Mac app still uses old "Work with Apps", not this. Note: this is the same architectural family as Rick (AX first).

### 1e. Claude (Cowork / Claude Code) computer use
- Computer use research preview 2026-03-23, Mac only, Pro/Max. Dispatch (phone to Mac session) 2026-03-17, QR pairing, Mac must be awake with app open. [S] https://www.gend.co/blog/claude-computer-use-dispatch , https://claude.com/blog/dispatch-and-computer-use
- MacStories hands-on of Dispatch: 6 of 13 tasks worked, 6 failed, slow, "coin flip", but pairing simple and it fills the no-iPad gap. [V] https://www.macstories.net/?p=196500
- Background computer use (keep working while Claude drives apps), ~2026-09-02, macOS 15+, Pro/Max beta, Mac must stay awake. Cowork now just called "Claude" in help center. [S] https://www.igeeksblog.com/claude-code-computer-use-background-mac/ , https://support.claude.com/en/articles/14128542-let-claude-use-your-computer-in-cowork
- I did not find an October 2026 update.

### 1f. Perplexity Personal Computer
- Announced March 2026 (Mac mini always-on host, cloud models), Mac app 2026-04-16, Max subscribers. Conflicting local vs cloud framing. [S] https://9to5mac.com/2026/03/11/perplexitys-personal-computer-is-a-cloud-based-ai-agent-running-on-mac-mini/ . MacStories reported Codex could press Play in Music where Perplexity could not (one anecdote). No long-term reviews found.

### What users praise / complain about (synthesis, mostly [S])
Praise: runs while you work (no cursor steal), AX-first precision, simple pairing, persistent memory/skills, messaging-app reach (Hermes), speed (Muse).
Complaints: reliability (Dispatch coin flip), slowness of AX-driven UI, privacy and training-on-data (Muse), cost/caps ($200 Grok Bot, Muse caps), Mac must stay awake, cloud lock-in with no export (Grok Bot), supply-chain/security of skills (Hermes), prompt injection unresolved (Meta admits).
Gap for Rick: all big players are cloud-model. A fully on-device, private, Siri-integrated agent is an unclaimed position. Whether users value that enough is [U].

---------------------------------------------------------------------
## 2. APPLE PLATFORM FACTS (macOS 27 / iOS 27)

### 2a. Foundation Models framework (WWDC26 session, primary) [V]
Source: https://developer.apple.com/videos/play/wwdc2026/241 (What's new in Foundation Models, 2026) and recap https://developer.apple.com/videos/play/wwdc2026/122/
- On-device model rebuilt, better logic and tool calling. `SystemLanguageModel().contextSize` printed 8192 in Apple's sample. Token counting APIs since iOS 26.4.
- Image input (Attachment of NSImage, CGImage, etc.).
- `PrivateCloudComputeLanguageModel`: 32,000-token context, `reasoningLevel`, no API keys or accounts. Needs entitlement. Free for apps with fewer than 2 million first-time downloads (Small Business Program); users get daily access, higher for iCloud+. Also on watchOS 27.
- New `LanguageModel` protocol: any local or server model can back a `LanguageModelSession`. Open-source `CoreAILanguageModel` and `MLXLanguageModel`. Anthropic and Google publish Swift packages. A Chat Completions-compatible model exists in utilities package. This directly fits Rick's Gemma-via-MLX path as a first-class provider.
- `usage` property (tokens, cached, reasoning). System tools: OCRTool, BarcodeReaderTool, Spotlight search tool (local RAG over Spotlight index). Dynamic profiles (swap tools/instructions/model mid-session). Evaluations framework. `fm` CLI and Python SDK. Core framework open source.
- New "Core AI" framework for running your own models (stateful, zero-copy). https://developer.apple.com/wwdc26/guides/macos/
- Unverified: exact Foundation Models context for the macOS on-device model beyond the 8192 sample (it was an iOS-style sample); whether tool-call schema limits changed.

### 2b. Siri AI / Gemini and third-party replacement
- Siri AI is Gemini-based, shipped with iOS 27 / macOS 27 on 2026-09-14. [S] https://aiweekly.co/alerts/apples-siri-ai-ships-sept-14-on-ios-27-trained-on-gemini . Apple recap says new Apple Foundation Models "created with Google". [V: wwdc2026/122]
- Siri AI NOT launching in the EU on iOS/iPadOS 27 (DMA talks unresolved); stays available on macOS 27 and visionOS 27 per one report. Apple's proposed "Trusted System Agent" was rejected by the EU. [S] https://thenextweb.com/news/apple-siri-extensions-third-party-ai-missing-wwdc (2026-06-14), https://feedbagel.com/post/michael-tsai-blog-no-siri-ai-in-eu
- Siri Extensions (Claude/Gemini/ChatGPT inside Siri): present in iOS 27 beta code, switched off server-side, never shown at WWDC, Apple has discussed entitlements with OpenAI, Anthropic, Google. As of my last source (Sept) it is NOT confirmed shipped; ChatGPT is the only integration live. A researcher's post claims it needs private entitlement `com.apple.developer.model-delegation` (single social post, [U]). [S] https://felloai.com/how-to-replace-siri/ , https://x.com/itspdfu/status/2099122424209916015
- Side button replacement: confirmed only for Japan (iOS 26.2, Mobile Software Competition Act), set via App Intents, Apple Account region Japan and physical location Japan. [S, Apple docs cited by 9to5Mac] https://9to5mac.com/2025/11/17/iphone-replace-siri-side-button-japan-ios-26-2/ ; shipping with 26.2 inferred from MacRumors Dec 17 2025 [S]. No source found for an EU side-button option in iOS 27. A vendor post (beam.ai) claims any agent can become side-button default; contradicted by others, ignore.
- Net: a third party cannot replace Siri on iPhone outside Japan today. On Mac, Rick is a separate app with its own hotkey/notch UI, which needs no Apple permission. Action Button assignment to launch an app/Shortcut: not researched, [U].

### 2c. App Intents / on-screen awareness (third-party API) [V]
Source: https://developer.apple.com/wwdc26/guides/macos/
- Entity schemas (feed Spotlight semantic index), Intent schemas (natural-language actions in Siri), new View Annotations API (map views to entities so people can act on on-screen content), App Intents Testing framework (explicitly no UI automation). These are for apps exposing THEIR content to Siri. They do not let a third-party agent read OTHER apps' screens. Rick still needs AX/ScreenCaptureKit for that. Inference, not stated by Apple.

### 2d. Background computer use API, private APIs, TCC
- No public background computer-use/agent API on macOS 27 found. Apple's macOS 27 developer guide has nothing on computer use or Accessibility. [V]
- cua-driver (the engine Rick vendors) states: keyboard via CGEvent.postToPid; mouse via private SkyLight channel to bypass IOHIDPostEvent (Chromium ignores plain postToPid mouse clicks); macOS needs Accessibility + Screen Recording; off-Space SwiftUI windows lose AX tree. [V] https://cua.ai/docs/explanation/the-no-foreground-contract , [S] https://cua.ai/blog/inside-macos-window-internals
- Does SkyLight path still work on macOS 27? NOT VERIFIED. No cua or Hermes statement on macOS 27 found; Hermes docs only warn it can break in any OS update. Rick should run its own test on 27.0.x and pin driver version.
- TCC change (important): macOS 27 removed silent MDM/PPPC grant of Accessibility; replacement is consent-based `AppSettings` Privacy key, prompt shows "Allow" preselected. Apple DTS (Quinn) says deliberate. Betas had bugs: AXIsProcessTrusted() true but AX calls failing after the user toggles off/on; calling CGEventTapCreate triggers a new consent prompt labelled "Device Control and Data Access" in beta 6; community workaround is adding PostEvent to the PPPC payload. Thread timeline Jul to Oct 2026. [V] https://developer.apple.com/forums/thread/836770 . The "Device Control and Data Access" rename appears only in a third-party release note [U].
- Full Disk Access: Apple notice 2026-10-02 says it will add "additional controls" requiring "very explicit user action", citing AI agents. No version/date. Not about Accessibility. [S] https://mixed-news.com/en/apple-macos-full-disk-access-additional-controls-ai-agents/
- Implication for Rick: expect a re-consent flow, event taps may prompt separately, and test AXIsProcessTrusted plus a real AX read on every launch (the beta bug shows trust can report true while calls fail).

### 2e. Distribution rules
- Mac App Store: must be sandboxed (2.4.5(i)), public APIs only (2.5.1), no downloading code that changes features (2.4.5(iv), 2.5.2). Apple DTS: sandboxed apps cannot use the Accessibility API even if user grants it. So an AX + SkyLight agent = Developer ID + notarization, direct distribution. [V guidelines, last updated 2026-10-16] https://developer.apple.com/app-store/review/guidelines/ ; [S] https://developer.apple.com/forums/thread/780626
- Guidelines page has no dedicated AI-agent guideline (checked all text; 5.1.2(i) requires disclosure and explicit permission when sharing personal data with third-party AI, relevant to BYO-cloud keys). [V]
- iOS: 2.5.2 forbids downloading/executing code that changes features. Apple blocked vibe-coding apps (Replit, Vibecode updates March-April 2026, Anything removed). Not a ban on remote control. [S] https://stora.sh/blog/2026-04-30-apple-2-5-2-vibe-coding-crackdown ; one May 2026 single-source report says Apple weighs a path for agent apps [U].
- iOS remote-control client: guideline 4.2.7 (remote desktop clients) [V quoted]. If the iOS app mirrors/controls software on a host: host must be user-owned PC, and both client and host on a LOCAL LAN-based network (4.2.7(a)), software executes and renders on the host, no store-like UI. Caveat: 4.2.7 text is about "mirror of specific software" clients. Whether a chat-style remote for an agent counts, and whether the LAN rule would bite an over-internet Tailscale design, is a question for App Review [U]. Safest framing: iOS app is a messaging client to the user's own agent (like Claude Dispatch, which is in the App Store) and executes no downloaded code on-device. Dispatch precedent is [S].

---------------------------------------------------------------------
## 3. MOBILE REMOTE ARCHITECTURE

Key verified constraint (primary: Apple DTS, June 2026): APNs cannot reliably wake a sleeping Mac. Wake for Network Access is Wake-on-LAN (magic packet, local network only, Ethernet). Power Nap is periodic with significant latency. During Dark Wake AppKit apps get no normal event delivery; Catalyst/SwiftUI apps were suspended and never woke; a Notification Service Extension ran only when the Mac fully woke. [V] https://developer.apple.com/forums/thread/829104 . Corroboration: Apple silicon WoL reportedly unreliable (vendor support quote), WoL kept Mac awake only ~30-60 s in one user report [S] https://talk.tidbits.com/t/wake-on-lan-with-apple-silicon/33183

Implication: every design needs the Mac to be awake (caffeinate/`pmset`/power assertion while plugged in, or an always-on Mac mini). Claude Dispatch and Perplexity (Mac mini) made the same choice. Wake-from-sleep as a feature is [U]/not achievable by Apple-sanctioned means from remote.

| Option | Wake sleeping Mac | Push when iOS app closed | Live Activities | E2E encryption | Notes |
|---|---|---|---|---|---|
| CloudKit (CKSubscription) | No (see DTS) | Yes, silent/visible push via APNs to iPhone; Mac side reported flaky (CKQuerySubscription silent pushes missing on macOS 26.3, Apple DevRel said likely bug) | Via APNs ActivityKit tokens, separate from CloudKit | Encrypted fields/ADP but Apple holds keys unless Advanced Data Protection; app-level crypto needed for true E2E [U, not researched] | No server to run, no NAT issue, high latency, silent push not guaranteed, coalesced. [S] https://developer.apple.com/forums/thread/816350 |
| APNs direct (own relay) | No | Yes (needs a server holding APNs key) | Yes: push-to-start and update via ActivityKit push; hourly budget, throttling; push-to-start token was nil on iOS 26.5 for one dev [S] https://developer.apple.com/forums/thread/835188 | Payload visible to Apple/relay unless you encrypt, use Notification Service Extension to decrypt [U] | Needs a relay server, which breaks pure-local story |
| Tailscale embedded (TailscaleKit/tsnet) | No (needs awake host; WoL via subnet router [U]) | No (embedded tsnet cannot receive while app suspended; not confirmed officially, [U]) | N/A | Yes, WireGuard, relays cannot read | TailscaleKit lives in tailscale/libtailscale, no prebuilt binary, build from source. Official iOS app uses NetworkExtension; "Tunnelless" project runs tsnet in-process with local SOCKS5 and no VPN profile (third-party). Free Personal plan 6 users (Apr 2026) [S] https://github.com/indiagrams/tunnelless |
| Cloudflare Tunnel (+Access) | No | No | No | Cloudflare terminates TLS, can see traffic (stated) | HTTP-first, needs a domain, Access free up to 50 users, good for web UI link, weaker for big files [S] https://techfuelhq.com/networking/tailscale-vs-cloudflare-tunnel-2026/ |
| WebRTC | No | No | No | Yes, DTLS-SRTP | Needs a signaling server and TURN fallback; no 2026 source found [U] |
| iroh | No | No (needs a live process) | No | Yes, always TLS/QUIC E2E; dial by public key, relay fallback | iroh 1.0 reported 2026-06-15; official Swift/Kotlin/Python/JS bindings, iOS supported. Hole-punch ~90% claim is unverified. iOS background and Local Network permission behavior not covered by any source I found [S/U] https://www.iroh.computer/blog/iroh-language-support , https://pinggy.io/blog/iroh_1_0_dial_keys_not_ips/ |

Practical read (my inference, flagged): CloudKit private DB as the control/message channel plus APNs-driven notifications/Live Activity gives push-when-closed with no server for Rick; iroh or Tailscale as an optional low-latency live channel when the app is open. True wake of a sleeping Mac is not available. Live Activity updates for a Mac-originated event need an APNs push, which needs either a server with the APNs key or CloudKit-triggered local logic on the phone (the latter [U]).

---------------------------------------------------------------------
## 4. LOCAL MODEL REALITY

- Apple on-device model: 8,192-token context, multimodal in 27, improved tool calling. PCC model: 32K, reasoning, free under 2M downloads. [V] (see 2a). So Rick's "8K/16K" matches Apple's own limit; PCC is the Apple-sanctioned bigger step, without API keys.
- MLX is now officially wired in: `MLXLanguageModel` is an open-source `LanguageModel` implementation in Foundation Models. [V wwdc2026/241] ; Medium piece "MLX first-class citizen" [S].
- Gemma 4 E2B/E4B: model cards say 128K context (E4B), native function calling; MLX 4-bit builds ~2.5 GB (E2B) and ~3.9 GB (E4B). No BFCL numbers found for them. [S/U] https://huggingface.co/jorch/gemma-4-e4b-it-lm-4bit
- Tool-calling benchmark (best real numbers found): Artificial Analysis, 2026-08-24, iPhone 17 Pro, llama.cpp 4-bit, BFCL 640-task subset: Qwen3.5 9B non-reasoning 77%, Nanbeige4.2-3B 76%. Qwen3.5 9B peak memory 6.9 GB at 4K ctx; Gemma 4 E4B (reasoning) within ~2 points of Qwen3.5 9B reasoning in average score and uses far fewer output tokens (5.2M vs 74.5M per pass). No BFCL for Gemma 4. Caveat: runtime parsers/chat templates can distort tool-call scores. [V] https://artificialanalysis.ai/articles/mobile-phone-intelligence-inference
- Speeds: a Qwen3.5-35B-A3B showed 58 to 112 tok/s on M5 Max after Ollama moved to MLX (vendor-ish blog, huge machine, not representative of 16 GB Macs). Rapid-MLX "100% tool calling" is a self-claim. MLX agentic tool-calling reportedly trails llama.cpp in one guide. [S] https://pub.towardsai.net/i-tested-ollama-vs-lm-studio-on-the-same-mac-one-quietly-doubled-its-speed-ad8dcb6a89f7 , https://bestllmfor.com/guides/mlx-local-llm-apple-silicon/ . No credible tok/s or RAM numbers for 8/16 GB Macs found: [U].
- Embeddings for file search: community Core ML EmbeddingGemma 2 port: 518 MB fp16, ~28 ms per 512-token chunk (unofficial redistribution, [S]) https://huggingface.co/FilBona/embeddinggemma-2-coreml-ane ; Qwen3-Embedding-0.6B 4-bit via MLX in a Swift package [S] https://swiftpackageregistry.com/drewster99/swift-semantic-search . Apple's own route: Spotlight search tool in Foundation Models gives local RAG over a Spotlight index, plus entity schemas feeding the Spotlight semantic index [V wwdc2026/241, macOS guide]. Whether NLContextualEmbedding changed in 27: [U]. Chunk files; whole-file embedding truncates silently.
- Do you need cloud/BYO to compete on agent tasks? Evidence:
  - OSWorld-Verified (October 2026 snapshots, aggregators): top ~86% (Claude Fable 5; another aggregator says Qwen3.8 Max 86.1% Sept); official board leader an agent framework at 90.19%; open-weight general models MiniMax M3 75.2%, Qwen 3.7 Plus 73.3%, Kimi K2.6 73.1%. No credible score for any sub-10B or on-device model found. Numbers are provider-reported mostly, aggregator quality varies. [S] https://presenc.ai/research/osworld-computer-use-leaderboard-2026 , https://www.developersdigest.tech/benchmarks/osworld
  - AA argues long multi-step agentic evals give near-zero scores for small models, so small models are essentially unmeasured on desktop tasks.
  - Hermes docs: text-only/weak models fall to AX-only degraded mode; local models need ~32 GB RAM and bigger context. [V/S]
  - Conclusion (inference): an 8K-context on-device model can do single-tool dispatch and AX-tree-based simple actions; multi-step GUI tasks competitive with Codex/Claude need a frontier model. Apple now makes the escape hatch cheap: PCC (32K, free, private) and `LanguageModel` providers for Anthropic/Google or BYO key through the same session API. Strong recommendation to plan hybrid routing (on-device for routing/intent/fast actions, PCC or BYO for hard multi-step), with 5.1.2(i) disclosure for third-party AI.

---------------------------------------------------------------------
## OPEN ITEMS (not verified, would change the plan)
1. Does cua-driver's SkyLight pid-routed mouse path work on macOS 27.0.x? Test locally.
2. Did Siri Extensions ship in iOS 27.x / macOS 27.x, and what entitlement? Check Apple release notes.
3. Does AXIsProcessTrusted plus real AX read stay consistent for Developer ID apps on 27.0.1 (beta bug history)?
4. Whether iOS Rick-as-remote-client trips 4.2.7(a) LAN rule: ask App Review.
5. Official Grok Bot docs and Muse Mac mechanism: not seen.
6. Real tok/s and RAM for Gemma 4 on 8/16/24 GB Macs with MLX: not found.
7. TailscaleKit/iroh iOS background-execution behavior: not found.
8. Action Button launch of third-party assistant on iPhone: not researched.
