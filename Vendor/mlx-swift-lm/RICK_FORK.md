# Rick fork of mlx-swift-lm

Upstream: https://github.com/ml-explore/mlx-swift-lm, tag 3.32.3, revision 3b339ad6e3b3f44c8121ecff5131c7fd55e075e6. License (MIT) and acknowledgments are unchanged.

Purpose: keep the KV cache of the conversation prefix between `MLXLanguageModel` respond() calls, so a turn prefills only the new suffix. Off by default; Rick turns it on with `MLXLanguageModel.setPromptCacheAdmission`.

## Changed files (all in Libraries/MLXFoundationModels and Tests/MLXFoundationModelsTests)

- `PromptCacheReuse.swift` (new): `PromptCachePlan` (pure reuse decision), `PromptCacheStore` (one entry, epoch guard), `PromptCacheLease` (check-out, rewind, return), `PromptReuse` (Gemma 4 text-only gate), and the public `setPromptCacheAdmission`, `dropPromptCache`, `promptCacheFootprint`.
- `MLXLanguageModel.swift`: builds a `PromptReuse` on the allowed-tool and text paths, passes `lease.suffix` and `lease.caches` to generation, reports full prompt and cached counts, calls `lease.finish()` only after a successful generation. Schema or forced-tool requests invalidate the cache.
- `ModelCache.swift`: `evictAll()` and `remove(modelID:)` invalidate the store.
- `Tests/MLXFoundationModelsTests/PromptCacheReuseTests.swift` (new): plan table and store invariants.

## Rebase

1. Diff `Libraries/MLXFoundationModels/{MLXLanguageModel,ModelCache}.swift` against the new upstream tag and reapply the hunks above.
2. Copy `PromptCacheReuse.swift` and its test over unchanged, then fix any renamed upstream API (`generate`, `generateProtocolTokensTask`, `newCache`, `GenerateCompletionInfo`).
3. Run `RICK_RUN_MLX_TESTS=1 swift test --package-path Packages/RickKit --filter PromptCacheReuseTests` (greedy cached vs uncached equality must hold).
4. Update the tag and revision here and the pin in `Packages/RickKit/Package.resolved`.
