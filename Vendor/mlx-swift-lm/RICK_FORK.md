# Rick fork of mlx-swift-lm

Upstream: https://github.com/ml-explore/mlx-swift-lm, tag 3.32.3, revision 3b339ad6e3b3f44c8121ecff5131c7fd55e075e6. License (MIT) and acknowledgments are unchanged.

Purpose: keep the KV cache of the conversation prefix between `MLXLanguageModel` respond() calls, so a turn prefills only the new suffix. Off by default; Rick turns it on with `MLXLanguageModel.setPromptCacheAdmission`.

Two smaller additions: `MLXLanguageModel.setDefaultTopK` (top-k beside the top-p a request names, which Gemma 4's card recommends together) and `MLXLanguageModel.promptTokenCount` (the exact prefill length of a transcript and tools).

## Changed files (Libraries/MLXFoundationModels, Tests/MLXFoundationModelsTests, and one line in Libraries/MLXLMCommon)

- `PromptCacheReuse.swift` (new): `PromptCachePlan` (pure reuse decision), `PromptCacheStore` (one entry, epoch guard), `PromptCacheLease` (check-out, rewind, return), `PromptReuse` (Gemma 4 text-only gate), and the public `setPromptCacheAdmission`, `dropPromptCache`, `promptCacheFootprint`.
- `MLXLanguageModel.swift`: builds a `PromptReuse` on the allowed-tool and text paths, passes `lease.suffix` and `lease.caches` to generation, reports full prompt and cached counts, calls `lease.finish()` only after a successful generation. Schema or forced-tool requests invalidate the cache.
- `ModelCache.swift`: `evictAll()` and `remove(modelID:)` invalidate the store.
- `ToolCalling/FirstTokenBan.swift` (new): a `LogitProcessor` that bans a token set for the first sampled token. `MLXLanguageModel.swift` uses it on the allowed-tool path when the transcript ends in a tool output, banning stop tokens and whitespace-only tokens, because Gemma 4 E2B 4-bit often answers a tool result with `<eos>` alone.
- `MLXLanguageModel.swift`: `setDefaultTopK` and a global top-k that `Executor.makeParameters` applies when the request left `topK` at 0 and samples (temperature above 0). Off (`nil`) by default.
- `PromptTokenCount.swift` (new): `promptTokenCount(for:tools:)` runs the same `TranscriptConverter`, tool specs and `processor.prepare` as `respond()` and returns the token count, so Rick budgets context with the real chat template.
- `MLXLMCommon/Evaluate.swift`: `buildStopTokenIds` is `package` instead of `private` so the ban can use the same stop set as the generation loop.
- `Tests/MLXFoundationModelsTests/PromptCacheReuseTests.swift` (new): plan table and store invariants.

## Rebase

1. Diff `Libraries/MLXFoundationModels/{MLXLanguageModel,ModelCache}.swift` against the new upstream tag and reapply the hunks above.
2. Copy `PromptCacheReuse.swift` and its test over unchanged, then fix any renamed upstream API (`generate`, `generateProtocolTokensTask`, `newCache`, `GenerateCompletionInfo`).
3. Check that `makeParameters` still ends with the default top-k hunk and that `promptTokenCount` matches the first-round prompt of `respond()` (same additional context for the model's reasoning flag).
4. Run `RICK_RUN_MLX_TESTS=1 swift test --package-path Packages/RickKit --filter PromptCacheReuseTests` (greedy cached vs uncached equality must hold).
5. Update the tag and revision here and the pin in `Packages/RickKit/Package.resolved`.
