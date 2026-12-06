# Firefly V3 development record

This is a checkpoint. The V3 release gates have not passed, and no V3 IPA has been produced.

## Frozen inputs

| Input | Revision or check |
| --- | --- |
| V3 spec | 838 lines, `END OF V3 FINAL DOCUMENT`; SHA-256 `214d940d55cbfbcc1741a3c83739369c2139c0509044764f14b3cdbd29afbe92` |
| Firefly baseline | `f0bb03ebb218580c003a404b2f2753597fee43c3` (local and origin agreed) |
| Fish Pocket main | `3b29b4be72577396327a668aeaff9613e58bb77f`; merge base `5441a95af415b5d6c129493b9b656eea8c1acc24`; Firefly 178 / upstream 50 unique commits. No upstream merge in this checkpoint. |
| Existing IPA | Source `1e5c63881d07030ddea9714fc372c51e008e67d4`; local SHA-256 `7849e1eec6f6fa59d738d9363dfad161089844f7afc483d99526a5ab74d8d622` |
| Dependencies | DSH `0.2.2-rc.5`, DS Bot `0.4.6`, image-gen `0.11.4`; `npm ci --ignore-scripts` in the separate V3 worktree |
| User experiments | Six modified files in `Desktop/deepseek/fp`: chat-plugin policy, companion bridge, chat-plugin support, package compatibility and two test files. No copy, reset, or checkout of these files. |
| Recovery | Verified pre-FreeHand source bundle at `457cfe6`. The source baseline and old IPA remain available. Actual device data and re-signing are unverified. |

## Evidence and remaining work

| Area | Evidence and change | Open gate |
| --- | --- | --- |
| History | A same-sequence snapshot can replace the window without invalidating a pending page. SessionModel now scopes page commits, errors and single-flight cleanup to their snapshot epoch and uses the same child address as `session/follow`. | Xcode build, delayed-page integration, stable visible-row anchor, rapid flick frame comparison and baseline performance. The change addresses stale pages; it does not prove visual flicker is gone. |
| System continued processing | Pending callbacks are matched to the submitted identifier. Stable titles are no longer updated every tick; disabling and expiration no longer signal success. | Session-list idle still does not identify successful turns. Authoritative terminal outcomes, progress accuracy, user-stop semantics, ActivityKit coordination, and iOS A/B remain open. |
| Quiz | `REVIEW_DAYS = [1, 3, 7]`; the existing engine test verifies on-time mastery. Both READMEs now describe three correct review answers. | No grading change. |
| Mood / MemeWiki | Reproduced the old note crossing to another Bot in the pinned prompt refresh path. Recheck agent, scope, turn signal, suppression, cancellation and learning before restoring a note. Delegated agents retain manual dictionary lookup without the automatic chat prompt. | Real six-plugin iOS session behavior and model comparisons. |
| Fish binding | Reproduced corrupt configuration being accepted as empty. Rejected malformed files before any replacement; synthetic tests confirm the existing files survive. | Transactionality across writes, interruption recovery, standalone option restore, proactive event arbitration. |
| Personality / memory | Existing persona guidance now distinguishes voice, mood and task rigor, with no new model call. D58 removal commit `2bc0cfa` confirms retirement; its commit message supplies no reason. | Read-only memory router, source-backed growth, long conversation comparisons and blind evaluation. No naturalness improvement claimed from prompt text alone. |
| FreeHand | Existing synthetic provider wire and DS Bot contracts exercised. The optional settings and Bot/group meter-only policy are unchanged. | Route profiles, quality/cost/safety trials, settings and status, validated per-capability release gates. |
| Practical tools | Existing implementation remains in place. | GenUI/Mini Apps, search/research, vision, office outputs, queue, skill staging, candidate/license review, and complete regression matrix. |

Windows Node `26.13.0`: the checkpoint full run returned **562 pass / 35 fail / 6 skip**; the unmodified baseline returned **560 pass / 35 fail / 6 skip** on this host. The reported failure names were identical after deduplication (34 unique names each). This is still a failing suite. Two new regressions were observed failing on the old code and passing with the changes. No paid model calls, device access or public release were performed. The 30 V3 review rounds are an outstanding acceptance requirement, not historical report counts.

## Native contracts and companion checks

| Check | Evidence | Still open |
| --- | --- | --- |
| History page cut | `6c5db2e` checks the response against the requested DSH cut and rejects unordered, overlapping, and nonadvancing pages. The pinned controller's `history` and `paginate` return chronological records and the requested cursor. | XCTest result, delayed request integration, visible row anchoring, and frame comparison. |
| Continued processing | `81c4d28` uses a projection of durable DSH start and end events. Matching success is required, stream loss makes the outcome uncertain without ending the available execution window, and the custom activity suppresses a matching system success. Seven engine host/projection tests passed locally. | iOS lifecycle, long single-turn progress, platform stop behavior, and notification timing. [CI run 47660942230](https://github.com/6666644444/fish-pocket/actions/runs/47660942230) is for this SHA only. |
| Proactive reply ownership | The former bridge failed when the same reply appeared in `message/end` and `assistant/message`. The replacement uses DSH's committed turn and step, suppresses mixed origins and ignores old ends. The pinned Heartbeat package defines the actual `heartbeat`/`expression` snapshot; `heartbeat-time` and DS Bot memory snapshots cannot claim a wake. | Live delivery, options for hiding lock-screen previews, durable wake arbitration and restart recovery. No claim of real-model or iOS notification verification. |
| Delayed page against a replacement | `c116cc8` exercises the actual SessionModel ingestion path with a late reply after a replacement of the same cursor and oldest sequence. [CI run 47661933259](https://github.com/6666644444/fish-pocket/actions/runs/47661933259) includes this test. | The test checks state and ordering; it cannot measure visual flashes while scrolling. |
| FreeHand metering ownership | `88a6938` rechecks the original Bot/group ownership before dispatch. The regression confirmed that the previous code still counted an attempt after the owner changed. The request is still sent unchanged. | Endpoint/protocol-bound profiles, paired model trials and cache/cost comparisons. |

The latest targeted engine run passed **46/46**; the pinned bundle verifier checked **6 plugins and 7 compatibility modules**. The Windows full suite on `88a6938` returned **569 pass / 34 fail / 6 skip**, with the same unique failure names as the preceding phase run. No V3 IPA was built.

## Prepared routes, memory observation and visible history

- [CI 47660942230](https://github.com/6666644444/fish-pocket/actions/runs/47660942230) completed successfully for `81c4d28`, including the native tests at that revision. [CI 47661933259](https://github.com/6666644444/fish-pocket/actions/runs/47661933259) lost the selected 27.2 simulator runtime before XCTest could execute; its Linux engine job passed. The latter did not validate the delayed history test. `eb56a25` now prefers the older available runtime and checks that Xcode still accepts the device after boot. The selection and fallback were exercised against simulated Xcode output; [CI 47664471099](https://github.com/6666644444/fish-pocket/actions/runs/47664471099) includes native smoke checks.
- `a48134b` pins experimental context edits to the actual prepared adapter snapshot and protocol. The route binding stays in memory. Unknown routes pass through untouched, and an endpoint or configuration change discards staged and accepted edits. Tests exercised the pinned DSH prepared-call handoff and loopback requests for Responses, Anthropic Messages and Gemini, including switching endpoints with the provider and model names unchanged. These tests do not establish real-model quality, timing or cost gains.
- `ec8ad88` adds optional, disabled-by-default recall observation. It consumes committed DS Bot recall events in the owning turn and exports aggregate counts only. Owner change permanently invalidates that turn even if ownership returns; no new database, writeback, prompt injection or model invocation. It measures existing recall, not a new shared retrieval path or personality improvement. The combined provider, plugin, memory and ownership run passed **61/61** locally.
- `d05f7bd` uses a visible existing row for prepend compensation so concurrent growth below it is excluded. The new native geometry test separates 270 points inserted above from 80 points added below. It does not establish that rapid-flick flicker has been eliminated. That requires simulator or device gestures and frame evidence; group/remote routes without markers currently keep the prior height-based fallback.

## Skill management and upstream recheck

- The Learning skill editor operates on the existing DSH user catalog; it is not a separate loader. Direct lookup previously followed linked directories and files even when listing would omit the link. A synthetic directory-link fixture failed against the previous implementation at `get`; the editor now checks the root and entry types before accessing a skill, and write/delete checks refuse the linked bundle. Learning skills, modes and routes: **41 passed, 1 skipped** on Windows; Windows did not allow creating the file symlink for the skipped check. CI must exercise that check on Linux. This protects the Learning entry point against existing links. It is not filesystem isolation against concurrent replacement, and `created-by` is a compatibility marker rather than proof of host approval. No task-generated skill is published automatically by this change.
- The live upstream `main` still resolves to `3b29b4b`. A three-way trial at `04b4ab1` found 136 paths changed upstream from the frozen common ancestor and 11 unresolved paths, including session state, chat rendering and `app/project.yml`. The trial did not alter the index, checkout, or signing settings. An automatic merge is not approved by this evidence.
- Release evidence that this Windows host cannot supply without external test access: paired real-model trials, on-device frame/energy/lifecycle evidence, and same-signing upgrade and extension checks. The user requested no iPhone connection. Simulator evidence remains separate; no final IPA will be labeled accepted using that evidence alone.

| Upstream item | Firefly decision and evidence | Remaining acceptance |
| --- | --- | --- |
| `a29746d` fixed-date alarms | Applied as `203944e`, with the original native date tests, engine contract and help. `git range-diff` found the same patch. | [CI 47666915820](https://github.com/6666644444/fish-pocket/actions/runs/47666915820) and AlarmKit on iOS; actual delivery is unverified. |
| `2bd8dd6` Maps search output | Applied as `c2e3403`, with the original search-result regression. Native already supplies numeric coordinates and optional phone/URL. Combined CLI/bridge tests: **70 passed**. | Live MapKit search and native permissions are unverified. |
| `c2a4f02` remote new-session keyboard; `438f4e1` modal top bar | Applied as `2364561` and `11e8adb`. The first changes the remote form; the second is guarded to iOS 27 and leaves earlier toolbar behavior in place. This is separate from Firefly's local composer focus fix. | [CI 47667260556](https://github.com/6666644444/fish-pocket/actions/runs/47667260556); use `-dshOpen remotenew` to inspect the remote form, and separately exercise focus, typing, rotation and dismissal. |
| `73f4f49` iPad narrow-window navigation | Withheld after conflict review: Firefly owns narrow navigation through `CompactChatHost` and routes user back through `compactChatPath`. The upstream handler would restore `botPath` even though Firefly deliberately clears it when changing views, and never restores the compact navigation path. | Reproduce on iPad first and coordinate both path owners before applying a fix. |
