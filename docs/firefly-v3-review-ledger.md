# Firefly V3 review ledger

The [Bot memory follow-up](firefly-v3-evidence/review-bot-memory-write-scope.md#full-dsh-loop-private-continuity-and-refused-team-writes) adds full-loop local model evidence at `e5c39e2` and records the failed retry as a separate acceptance risk. The partial manifest now contains 38 bounded reviews; it is not final independent acceptance.

This is a map of available evidence to V3 §17. An entry records the part actually checked and the part still open. The 30 entries are requirements, not a claim that 30 complete reviews passed. See the [Windows follow-up evidence](firefly-v3-evidence/local-validation.md) for checked cases, negative model results and the limits of the test environment.

The [partial packet](firefly-v3-evidence/reviews-partial.json) records 37 bounded rechecks covering all 30 §17 area IDs. Its `candidate` identifies the latest source revision in that packet; each review names the baseline and target actually examined. The packet is historical input for a final manifest and does not meet the review gate.

The [storage visibility recheck](firefly-v3-evidence/review-mini-app-storage-visibility.md) reproduces a late hidden callback. The [local cross-checks](firefly-v3-evidence/review-v3-local-cross-checks.md) distinguish tested request, runtime, permission and fault cases from open platform and live-model risks.

The [baseline, turn and ownership recheck](firefly-v3-evidence/review-request-boundary.md) records two reproducible regressions, their failed assertions and the surrounding regression run for areas 1, 2, 11, 14 and 23. It supersedes the earlier assumption that checking only the cancellation signal or root JSON type is sufficient.

The [native admission and Office rechecks](firefly-v3-evidence/review-native-admission-and-office.md) cover areas 2, 5, 16, 17 and 20–23 at `edceffc`, including staged proposals, binding Mini App drafts to a publication and editable Office fixtures. The full Windows rerun at that target was 635 passed, 30 failed and 7 skipped; read the recheck for the distinct failures, platform limits and remaining evidence.

The [publication and acceptance-attempt recheck](firefly-v3-evidence/review-mini-app-and-ipa-attempt.md) revisits areas 22, 23, 28 and 30: it traces a Mini App draft through dismissal and reproduces the offline acceptance check consuming jobs from the wrong attempt.

The [Windows pin and catalog recheck](firefly-v3-evidence/review-windows-pins-and-skill-catalog.md) revisits areas 4 and 26. Four previously failing cases return to green; 26 engine tests still fail on Windows.

The [Mini App WebKit storage recheck](firefly-v3-evidence/review-mini-app-webkit-storage.md) revisits areas 22 and 23 and adds an iOS fixture that uses the shipped bridge; native execution remains outstanding.

The [Mini App calendar review](firefly-v3-evidence/review-mini-app-calendar.md) rechecks areas 16, 22 and 23 against an existing Agent grant, a forged direct-write request, concurrent editors and late callbacks. The Node SDK contract ran locally; WebKit and EventKit integration remain pending.

The [Mini App Photos review](firefly-v3-evidence/review-mini-app-photos.md) rechecks byte limits, write grants, cancellation and format validation. The URL size and overlapping save contracts ran locally; PhotoKit writes and peak iOS memory remain pending.

The [Mini App browser geolocation review](firefly-v3-evidence/review-mini-app-browser-geolocation.md) exercises the script against iframe calls, an expired watch, zero timeout and a refused accuracy upgrade. Installed WebKit injection remains pending.

The [skill turn and withdrawal recheck](firefly-v3-evidence/review-skill-turn-and-withdrawal.md) reproduced a mixed-input admission failure and exercised the installed DSH provider's publication and withdrawal watcher on Windows. Source authentication and native execution remain open.

The [delivery review gate counter-review](firefly-v3-evidence/review-delivery-review-gate.md) verifies that a nominal checklist flag no longer substitutes for 30 traceable evidence entries. It does not certify any real review as complete.

The [knowledge citation identity review](firefly-v3-evidence/review-knowledge-citation-identity.md) rechecks area 19 by deleting a source and opening the citation after the replacement reuses both SQLite IDs. It records the migration and the Windows engine results; the iOS PDF view remains pending.

The frozen source baseline is `f0bb03e`; the current local regression snapshot is `97e1869`. The Windows Node 26.13.0 targeted run at that snapshot has 297 passes, no failures, and one privilege-related skip. Use `node --test` with the named files under `engine/test/` to rerun the engine cases. The previous full Windows run and the named iOS runs are described in the [development record](firefly-v3-development.md).

| V3 review | Evidence and adversarial check | Open evidence |
| --- | --- | --- |
| 1. Baseline and licenses | Frozen source, common ancestor, spec hash and pinned DSH/plugin versions are recorded. The upstream rehearsal still returns `review` when both trees changed. | Candidate-by-candidate license and distribution review. |
| 2. Request boundaries | `38ccb2d` and `freehand-context.test.mjs`: observe a live owner change then restore the old owner. The accepted projection cannot return. | Live ownership change invisible to the hook; edits for Bot/group remain gated. |
| 3. Tool autonomy | `freehand-context.test.mjs`: ownership loss within a tool batch drops the experiment while native execution continues. Timeout fixture checks cleanup before cancellation. | Real tool-choice and task-quality comparisons. |
| 4. Cache and projection | `freehand-context.test.mjs`: stale revisions, compaction and alternate models preserve the original request. Local benchmark preserved 16 marked excerpts. | Actual cache hits, cost and behavior on long real conversations. |
| 5. Model and transport | `freehand-provider-wire.test.mjs`: pinned adapter, three provider wire formats and preserved tool pairing; a separate context fixture preserves nearby attachments. | Real provider and intermediary responses, latencies and charges. |
| 6. Existing voice | `dc11e27`, `chat-plugin-policy.test.mjs`: import the real pinned assembly and repeat stock wording inside user text. User wording survives. | Blind conversations across models. |
| 7. Work-mode changes | `chat-plugin-policy.test.mjs` and Learning team cases: work/learning overrides suppress stock tone; the Bot can close a mode and the stop is announced once. | Real style continuity and professional accuracy. |
| 8. Growth and reversal | `c5b4a80`, `companion-memory-contract.test.mjs`: pinned memory reveals a correction to an already-open session and removal after reopening. | Model behavior after correction, validated automatic character growth, longer history. |
| 9. Mood continuity | `chat-plugin-policy.test.mjs`: a refresh cannot restore another owner's mood context; manual settings can turn automatic functions off. | Natural mood transitions and judgment quality. |
| 10. Proactivity | `79fe3cf`, `companion-bridge.test.mjs`: expiry, owner change, replay and background scheduling. Counts represent scheduling, not delivery. | Real notification delivery, suspension, timing and cost. |
| 11. Data authority and migration | Learning schemas 1, 2, 3, 5, 6 and 8 fixtures reopen prior data; DS Bot remains the memory authority. | Full D55–D58 and real installed-data rehearsal. |
| 12. Retrieval | `2d36b7b` and Learning embedding cases: new imports are scoped to their document IDs and selected provider; disabled embedding leaves keywords. | Retrieval quality/latency benchmark across long multilingual conversations. |
| 13. Facts and provenance | Pinned memory contract tests edits and deletes; Learning citation fixtures retain document and chunk locations. | Broad forgetting and stale fact benchmarks across providers. |
| 14. Scope | `companion-memory-shadow.test.mjs` and the DS Bot contract check owner invalidation, recall replay, group departure and private memory refusal. | End-to-end coverage for all app/remote workflows. |
| 15. Backup and recovery | Learning portable/route tests inject backup failure and check original preservation, restore, filenames and database provenance. | Adversarial memory poisoning and real data recovery rehearsal. |
| 16. Structured UI | `fb31d64`, `00ae87b`, `9ad42e7`, `97e1869`: interrupted publish, literal JSON semantics, preview-only drafts, malformed JSX update. The scoped `window.fireflyMiniApp.requestAgentDraft(text)` bridge is installed for the native user view only when its published manifest declares a nonempty `permissions.agentDraft` reason. The opened main frame can request a bounded native confirmation; continuing opens a composer draft without a model call. The permission is checked again at message receipt and when the user confirms. | Execute the WebKit bridge and permission tests on iOS, upstream SDK storage and permissioned native capabilities, session ownership for automatic agent calls, and rendering performance. |
| 17. Office | `dff21b7`, `416bc3e`: valid ASCII PDF page range; exact scalar equality or removal on CJK transformation. DOCX reader now refuses inconsistent or oversized declared entry sizes, with a hosted regression pending. A separate Windows fixture exercises Word, Excel and PowerPoint write/edit/read-back, LibreOffice rendering and Excel recalculation. | CJK lossless PDF export, iOS Office integration, and broader compatibility and document fidelity. |
| 18. Vision | `c05f0f8`: iOS XCTest injects blank scanned pages and verifies separate page/OCR work budgets. | Real GUI, long screenshots, device timings and visual quality. |
| 19. Search and citation | `416bc3e`, `4cbf7c0`: missing/misleading size, stalled stream, missing/too-large GBK and cancellation. Legacy truncation reproduced as successful partial output before correction. | Live search provider parity and mobile memory. |
| 20. Code/automation | `98c5dda`: competing queue edits and steer/claim races leave newer messages alone. `2f7586c`: a deferred tool can stage a proposal in an admitted learner turn; only native UI can approve it through this path. Candidate dismissal can be reversed. | Run native XCTest and test live iOS discovery. Task-end proposal generation without a user request, native rollback and isolation from an unrestricted engine writer remain open. |
| 21. iOS runtime | `416bc3e` simulator executed SQLite and native Pillow/lxml. `2aac7a4` synthetic archive rejects missing/wrong-path and simulator dylibs. | Verify the actual acceptance IPA and device imports. |
| 22. Permissions and disclosure | `72e8507` refuses linked skill paths; `ea3a0b1` scopes external parsing credentials to the destination and rejects stale approval. | Authenticated skill promotion, Mini App SDK and signed installed permission review. |
| 23. Concurrency | `c116cc8` late history response, `98c5dda` queue comparison, `a87a8f2` interrupted share claim. They're separate races; XCTest passed delayed history and recovery on an ancestor. | Process death around composer mutation and real cross-device race interactions. |
| 24. Performance | `2aac7a4` local serialization comparison, `416bc3e` bounded PDF stream, `13acecf` share streaming with checked lengths. | On-device frame, energy and end-to-end memory traces. |
| 25. Signing and extensions | IPA verifier compares declared App Group and device platform in both retained extensions; hosted share fixture checks bytes and original route. | Installed signature, free-ID resigning, extension and upgrade tests. Watch is excluded from the free-ID variant. |
| 26. Candidate conflicts and licenses | Latest three-way plan against `49a7cee` identifies 50 merge conflicts requiring review. | Full candidate disposition, rights and preservation matrix. |
| 27. Standards and reference implementations | Pinned DS Bot assembly and DSH contracts checked against live source; native Python package pointers follow CPython's Xcode helper. | Broader verification of all specified candidate and standards comparisons. |
| 28. Independent counter-review | Source recheck found that successful iOS jobs could skip route smoke and approve packaging (`1e4df1b`). Archive recheck found Python stubs passed without native binaries (`2aac7a4`). | Full independent re-evaluation of earlier readiness decisions. |
| 29. A/B and failure injection | Room ownership tests and local paired serialization benchmark share the dispatch path. Fault tests for archive, publication and stream truncation retained. | A local Qwen3-0.6B paired opening did not meet conversational acceptance; cross-session recall failed. Actual provider trials, FreeHand task-quality A/B and multi-day conversational evidence remain open. |
| 30. Freeze and delivery | Source-pinned archive check and exact-commit CI test are in place. Current work remains pre-acceptance. | Accepted revision, verified IPA, independent SHA-256, download and final report. |
