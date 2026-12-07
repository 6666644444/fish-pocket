# Firefly V3 local validation

Source: `feat/firefly-v3`, parent `d97e9ac` plus the changes in this evidence commit. The runs below were performed on Windows. No GitHub Actions status or device was queried for this validation.

| Check | Observed result | Limit |
| --- | --- | --- |
| Engine regression | 294 passed, 0 failed, 1 skipped across Learning, FreeHand, Companion, voice policy and Mini Apps. The skip requires Windows file symlink privileges. | Does not execute Swift or WebKit. |
| Full `engine/npm test` | 633 passed, 30 failed, 7 skipped. All 29 distinct failure names match the previous `2aac7a4` Windows run and are also present in the frozen baseline. | Matching failure names do not prove identical causes. Full suite exits nonzero. |
| Native source and translations | Tree-sitter diagnostics unchanged relative to `d97e9ac`; all five translations cover all 4,652 shared strings. | Not a Swift build or XCTest. The Mini App screen has four existing parser diagnostics with this grammar. |
| Packaging verifier | 5 synthetic IPA verifier tests passed. | No IPA was built or inspected. |
| Skill discovery | Real pinned DSH filesystem provider initially lists zero staged skills, then invalidates and loads the expected body after a native-style hard-link publication. | Does not test the Swift writer, AppStorage behavior, model invocation, native rollback or automatic candidate creation. |
| Mini App draft | The native confirmation path now rechecks the published permission before opening the composer, in addition to checks at installation and message receipt. The developer checker now catches malformed and oversized declarations. | Full SDK storage and other native permissions are not implemented here. No device or WebKit run. |

## Office desktop cross-check

The synthetic [fixture generator](office-fixture.py) used `python-docx==1.2.0`, `openpyxl==3.1.5`, `python-pptx==1.0.2`, `lxml==6.2.1` and `Pillow==13.0.0` in an isolated Windows Python 3.13 environment. It generated then edited three files, reopened their editable content, checked package CRCs, and confirmed there were no external relationships or VBA projects in these fixtures. It checked inline images and a table in Word, an Excel formula and sheet, and editable text, image and notes in PowerPoint.

The separate LibreOffice native backend from the engine lockfile (`@deepseek-ai/libreoffice-kit@0.2.3`) rendered all three to PNG, showing Chinese text and the expected elements. The Word render reported missing `Courier`, with fallback. The Excel sheet displayed `13`; after LibreOffice recomputed and saved the workbook, openpyxl read `13` from the formula cache. The native desktop converter refused oversized input, pre-cancelled work and an occupied output path. The fixture's original input bytes remained unchanged.

This checks the desktop libraries with controlled fixtures. Firefly's iOS overlay still disables `office-kit` and `skill-office`; the iOS bundle prunes LibreOffice's backend packages. It does not establish iOS Office authoring, native sharing, broad document fidelity, or external-link isolation in the installed app.

## Real local model run

Qwen3-0.6B Q8_0 (`9465e63a22add5354d9bb4b99e90117043c7124007664907259bd16d043bb031`), local llama.cpp build b13004, context 6144, temperature 0.2, seed 42, thinking disabled. Synthetic sessions used the actual installed DS Bot identity and memory hooks and Firefly assembly policy, with Fish Tone sections loaded from the locally audited copies. The first two records in [the transcript](qwen3-06b-bot-trials.jsonl) hold the opening prompt constant except for `firefly:chat-voice-priority`. An initial probe targeted an old section name and was discarded; the corrected run checked that the current section existed before evaluating it.

The paired opening did not demonstrate the desired conversational improvement. Both replies judged a photo the model had not seen and asked a follow-up; the comparison without the section also offered unsolicited advice. The model did not call the memory tools in this harness and later invented a photo title and camera. It gave the correct arithmetic as JSON and generated the expected reminder text; neither result measures iOS reminder delivery. This is one small model, one paired prompt, then follow-up scenarios. It does not establish provider parity, FreeHand model quality, blind preference, or long-term continuity.
