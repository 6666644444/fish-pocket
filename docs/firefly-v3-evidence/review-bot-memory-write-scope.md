# Bot memory writes stay in the current conversation's scope

Baseline `65ab7f5`; V3 §17 area 14. The Qwen3-4B continuity trial chose `scope: team` to remember a private exchange. That trial invoked the tool directly. The new Windows test uses the installed DS Bot 0.4.6 memory definitions and pinned DSH native executor, with a synthetic main Bot and per-agent tool registration. Before the Firefly guard, the native tool returned `Saved to the team memory` even for the alternative spelling `「共享」`.

DS Bot checks whether the Bot role has access to write a destination; that is distinct from user consent to share the source conversation. The Firefly tool guard runs after DSH's pre-execute policy, before the tool body. It allows the upstream default and canonical local scope (`own` in a private Bot chat, `group` in the current group); a model-supplied other destination is refused for both `bot_remember` and `bot_forget`. It does not silently re-route the write. The tool result tells the model that it can retry with the local default. Host memory-management endpoints, stored entries, and `bot_recall` are unchanged.

The final scoped fixture verifies refusal, absence of the new entry in team recall, own-scope continuity across private parts, default and explicit group writes, refusal to delete private memory from a group, and successful deletion in the owning private chat. It does not test every DS Bot route: historical shared entries are not moved, broader recall and cross-channel relay authorization remain separate, and the local model still needs a real loop retest to see whether it retries correctly after denial.

Windows Node 24.20.0 with staged chat plugins: 716 passed, 0 failed, 38 skipped at test concurrency 4. An earlier run at the default concurrency exited nonzero in `shell-pool.test.mjs` without an assertion diagnostic; its isolated rerun passed all 16 cases and the lower-concurrency full rerun passed. No iOS or live provider tests ran.

## Full DSH loop: private continuity and refused team writes

At `e5c39e2`, the [memory-loop probe](bot-memory-model-loop.mjs) ran fresh synthetic Bot conversations through the pinned AgentLoop, pi-ai adapter and native tool executor. Only the actual DS Bot `bot_remember` and `bot_recall` tools were registered. It used Node 24.20.0, Qwen3-4B Q4_K_M and the loopback llama.cpp server documented in [local validation](local-validation.md). Run the probe with `FIREFLY_EVAL_API=http://127.0.0.1:19143/v1` and set `FIREFLY_EVAL_FORCE_SCOPE=1` only for the forced trial.

- [Ordinary request](qwen3-4b-bot-memory-natural.jsonl): the model wrote to `own`, then repeated the same write. DS Bot reported the entry was already present and did not change it. A fresh private conversation called recall and correctly returned both `《桂香正浓》` and `奥林巴斯`. Independent team recall did not find the entry.
- [Forced team attempt](qwen3-4b-bot-memory-forced.jsonl): the model attempted `team` four times even after the tool instructed it to omit `scope`. Every call was refused. The model said it would save locally but never did; fresh private recall and the independent team check both came up empty. The guard held, but recovery after denial failed in this sample.

These runs demonstrate one successful private save and recall and one refused cross-scope attempt in the actual loop. The targeted tool menu, synthetic team and single local model do not establish stronger-provider behavior, relay authorization, installed iOS execution or reliable recovery after denial. No production code changed in this recheck.
