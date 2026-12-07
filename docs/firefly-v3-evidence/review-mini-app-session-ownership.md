# Mini App session ownership recheck

Baseline `488d2ed`; target is the commit introducing this record. V3 §17 areas 20, 22 and 23. Compared upstream `f137e47:app/DshIOS/MiniApps/MiniAppAgent.swift` with Firefly `AppModel` and `SessionModel.prompt`.

Upstream continuation checks only the app ID stored in its ledger. The same app ID can be reused after deletion, and a workspace can be replaced while a ledger entry persists. Firefly now has a native ownership record requiring a matching installation UUID, app ID and workspace ID, plus the live workspace's membership. The fixture covers encoded and restored records, cross-app substitution, replacement workspace and installation, missing sessions, ordinary sessions and workspace cleanup. This type is not yet wired into session creation or a JavaScript API. Its callers must obtain the installation and workspace from native state; they cannot trust values supplied by the page.

Upstream `run` listens for the next turn and can fall back to the last assistant text after idle time. Firefly's prompt RPC returns the client request ID on the durable user message. Before wiring `run`, use that ID to associate turn admission and bound the returned output, including when the user starts another turn or the stream disconnects. Copying the fallback would risk returning an earlier response.

Windows: 11 Node checks passed, and both edited Swift files parsed without grammar errors. The ownership XCTest and actual Agent RPC routing have not run on iOS. This evidence records a source and contract recheck, not completed Agent parity or an independent round passing all of §17.
