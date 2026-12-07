# Firefly V3 local cross-checks

Windows, Node 24.20.0; retest target `bf7de4ba5c2e33568eff7717a725bf8c7ea66d8c`. These are bounded checks. They do not clear the platform or real-model gates.

## The request position survives deferred dispatch

Area 2. Rechecked baseline `9247e0e6a4aa5fc8e683e5f8f56a17ec28c80c3d`, where a delayed FreeHand generator could see a later meter if given the same abort signal. The pinned DSH loop normally changes this signal before the next queued turn, so injecting a shared signal challenges Firefly's dispatch seam without asserting that the pinned loop does this in production. The test first schedules the old stream, admits a later turn, stages its edit and then drains the old stream. It checks that the old request is untouched, that a stale turn position cannot consume the edit, and that the new turn still makes its own recorded dispatch. This is the red/green case traced in [the original record](review-request-boundary.md), rerun here against the full context, interrupted tools and provider wire suites: 44 passed. No further change was needed. This does not establish a full DS Bot turn under a live provider.

## Embedded geolocation cannot inherit a main document grant

Area 22. Rechecked [the browser geolocation implementation](review-mini-app-browser-geolocation.md) from baseline `a928bed6ff3381583fe4596cd28ec6d21209caa6`. Grant state in the coordinator is scoped to an opened publication; Device admission additionally requires a committed document, the same foreground WebView and a current publication. The wrapper fixture runs against an embedded frame and attempts a high-accuracy request with only the coarse path available. It checks no bridge call from the iframe and no silent accuracy upgrade. Mini App SDK: 14 passed, including the separate deferred storage case. No permissions were changed. Camera and microphone use a different delegate; its Firefly grants are publication-scoped, and capture permission still passes to a WebKit prompt. Actual capture state and permission reuse on same-publication navigation and revocation remain unverified; static inspection does not justify changing their grant scope.

## Desktop without the iOS addon must not report a successful native call

Area 21. Rechecked `plugins/ios-native/binding.mjs` alongside native tool definitions and the addon seam. A desktop Node process running the engine has no `dsh_ios_native` binding. The fixture asks for a native invocation anyway and asserts an explicit unavailable error; separate existing tests prevent global tool-name collisions with the pinned DSH registry and distinguish a denied write from success. `test/ios-native.test.mjs` and `test/freehand-provider-wire.test.mjs`: 68 passed, including 64 native-facing JavaScript checks. No code change: the absent-binding path failed closed. The simulator and installed NodeMobile loader, ICU and signed Python extensions are outside this result.

## Compare projection with meter-only and inject provider refusals

Area 29. The local control and projected run pass through the same dispatch entry, with alternating order and 12 serialization samples per arm. 120 tool pairs: meter-only 7,970,900 bytes at median 11.14 ms; projection 6,933,348 bytes at median 10.33 ms. All 16 retained excerpts were checked and other messages kept their identity. The loopback wire cases separately sent both arms through the pinned OpenAI Responses, Anthropic Messages and Google adapters: the servers returned HTTP 400; pair IDs and unrelated wire fields matched, and rejected output did not commit the edit. Both probes ran at the same target above. This is a local paired comparison and injected failure, not a measure of live model accuracy, provider tokens, latency or cost. Production paired trials remain open.

## A text-only route must stop before invoking screenshot capture

Area 18. Followed the browser screenshot action from the `ios-native` tool schema through model capability selection and the returned image reference. The counterexample requests a browser screenshot from a text-only route with a mocked native service that could return an image. The existing test rejects it before capture. Separate image-response and text-only cases passed locally; no change needed. This checks the visual boundary, not native long screenshots, OCR accuracy, or screen coordinates.

## Workspace review must leave a user's staged changes untouched

Area 20. Traced the pinned workspace change recorder and Firefly `freehand-workspace.mjs`. The test starts with both a staged and an unstaged change in a temporary Git workspace, performs a tool edit and asks for the diff preview. It asserts that the reported diff represents the tool edit, the Git index stays byte-identical, and the file remains available until the owning session disposes its preview. The dirty-index, no-Git and stale-version cases all passed. No change required; this does not cover scaled multi-agent execution, native terminal or remote editing.

## Compare Mini App storage visibility against the platform contract

Area 27. Checked [MDN's Page Visibility guidance](https://developer.mozilla.org/en-US/docs/Web/API/Document/visibilitychange_event), which treats the transition to hidden as the point to stop UI updates and background tasks. The previous storage fixture tested only timers that had not fired; the platform contract also applies after an asynchronous reply. The [dedicated red/green record](review-mini-app-storage-visibility.md) owns that regression. For this external contract check, separately re-ran the original timer cancellation and restart test: it passed, preserving behavior when no native request is in flight. The element-rendering guidance for CSS `content-visibility` addresses a different lifecycle and did not shape the implementation. iOS background suspension is stricter than ordinary visibility transitions and remains untested here.
