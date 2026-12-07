# Mini App media grants

Baseline `26ebd9a`; target is the commit introducing this evidence. V3 §17 areas 22 and 23. Upstream reference: `f137e47`, `MiniAppPermissions.swift` and `MiniAppScreen.swift`.

Firefly now checks separate camera and microphone declarations and grants for the foreground, active WebView's own main frame. A combined request needs both grants. The user reviews each declared reason through native controls; WebKit still decides whether to offer capture. The native menu revokes both grants and requests that WebKit stop capturing, as do page teardown and entering the background. A changed publication makes an old grant unusable for another native permission dispatch. Immediate teardown of an already active capture on background republish has not been demonstrated; verify WebKit's permission reuse and capture-state behavior before acceptance.

A hosted XCTest checks capability substitution, combined grants, manual revocation and stale consent after republish. Windows ran 10 existing Node checks, verified the six localized descriptions and found no new Swift grammar diagnostics. The new XCTest, UIKit flow, native WebKit origin on the custom scheme, system prompts and real capture remain unrun. This record does not validate location, calendar, photos, storage events or Agent session access.
