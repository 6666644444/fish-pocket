# Engine recheck at `7c7aa225cde2cc228267bd416fa58f8f3c358912`

On Windows, from `engine/`, these unchanged fixtures ran under the lockstep Node version. The command exited 0: **74 passed, 0 failed, 0 skipped**. This is an evidence set for five distinct scenarios, not 74 separate reviews or a final acceptance packet. The baseline in each record is the parent of the commit introducing its main fixture; baselines were inspected in Git history and were not rerun during this recheck. Assertions below describe the tested revision.

```powershell
npx --offline -y node@24.20.0 --test test/freehand-interrupted-tools.test.mjs test/freehand-context.test.mjs test/freehand-provider-wire.test.mjs test/companion-memory-contract.test.mjs test/learning-embed.test.mjs test/learning-kb.test.mjs
```

## Interrupted tool batch

`freehand-interrupted-tools.test.mjs`: the writer process exited with code 73 after a real JSONL flush and without closing. A second process acquired the lease and recovered the batch while preserving one completed tool result and distinguishing unknown outcomes from tools that did not start. Reopening produced no more recovery records. The fixture does not provide an exactly-once guarantee for external tools.

## Prepared route rebinding

`freehand-context.test.mjs`: rebinding to a new configuration snapshot with the same provider, model and URL invalidated an already accepted projection. Dispatch with no verified route discarded the newly staged proposal and sent the original payload. `freehand-provider-wire.test.mjs` independently checked paired tool call/result serialization across OpenAI Responses, Anthropic Messages and Google Generative AI adapter fixtures, without requests to those providers.

## Stale context after content generation changes

`freehand-context.test.mjs`: a stale enumeration could not stage an edit after the DSH surface generation advanced. After staging against the current revision, dispatch for another model retained the full request. This uses a fixture for the compaction generation boundary, alongside other tests using the pinned DSH session.

## Memory correction and removal

`companion-memory-contract.test.mjs`: two mounts share the pinned memory implementation. The already-open session saw an explicit correction and a removal update; tool recall and the new session's prefix no longer surfaced the removed record. This does not erase the historical transcript or establish whether a model follows those notices in real conversation.

## Retrieval without the native addon

`learning-embed.test.mjs`: the route fixture imported Chinese text with native embeddings disabled. `kb.status` reported unavailable and `kb.search` reported `like`. `learning-kb.test.mjs` separately exercised matches and citations under short-query and no-trigram fallback conditions. The real iOS addon and live retrieval quality are outside these cases.

## Bounded FreeHand context edits at three history sizes

At `5e7b0ff`, [the benchmark](../../engine/test/freehand-benchmark.mjs) ran on Windows with Node 24.20.0 and exposed GC. From `engine`, run `npx --offline -y node@24.20.0 --expose-gc test/freehand-benchmark.mjs N` with `N=16`, `120` or `480`. Each row has 12 interleaved measurements per arm. The meter-only control and projected arm both use the same dispatch entry. Only 16 synthetic tool results are edited at each size; source messages and selected evidence markers are checked.

| Tool pairs | Control bytes | Projected bytes | Median dispatch + JSON (ms), control / projected | Median transient heap delta (bytes), control / projected |
|---:|---:|---:|---:|---:|
| 16 | 1,064,284 | 26,732 | 2.46 / 0.33 | 1,066,712 / 72,032 |
| 120 | 7,970,900 | 6,933,348 | 15.99 / 13.77 | 7,973,328 / 7,002,072 |
| 480 | 31,879,580 | 30,842,028 | 67.57 / 65.85 | 31,882,008 / 30,991,360 |

All sizes removed exactly 1,037,552 bytes in this fixture; the proportional reduction dropped from 97.49% to 3.25% as untouched history grew. This challenges extrapolating the small-history improvement to long conversations. It measures JSON size and local work only, with the model-server process resident. No provider tokens, cache hits, answer quality, peak app memory or iPhone power use were measured.

## Paired projection through a real local model and prepared adapter

At `23fd914`, the [runner](freehand-model-pair.mjs) used the actual FreeHand dispatch and pinned DSH OpenAI Completions adapter against Qwen3-8B Q4_K_M on loopback. Both requests used the same historical messages, question and output settings. The control ran first to bind the prepared route. The projected request retained the exact verified inventory rows from one older tool result, without changing its call ID or other messages. The fixture intentionally placed contradictory historical values around the verified rows. To reproduce after starting the [documented model server](review-bot-memory-write-scope.md#qwen3-8b-against-the-same-memory-calls), run `npx --offline -y node@24.20.0 docs/firefly-v3-evidence/freehand-model-pair.mjs` from the repository root.

The [two terminal responses](qwen3-8b-freehand-paired.jsonl) both returned `amber`, `cedar` and `45` and stopped normally. The tool result shrank from 5,106 to 1,219 bytes. Adapter usage fell from 1,914 to 632 input tokens with 30 output tokens in each arm. The first probe's 4,082-byte input was below the 4,096-character eligibility floor and could not be edited; it is excluded from the pair. This is one fixed-order, hand-selected excerpt, not an assessment of automatic excerpt selection, complete AgentLoop behavior, longer tasks, production billing, native performance or provider caching.
