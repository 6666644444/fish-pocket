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
