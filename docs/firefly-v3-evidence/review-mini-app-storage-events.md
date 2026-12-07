# Mini App storage change subscription

Baseline `c68b128`; target is the commit introducing this file. V3 §17 areas 22–24. Compared the subscriber API and no-echo behavior to `f137e47` (`MiniAppData.swift` and `miniapp-sdk.js`).

The shipped `storage.onChange` uses the same native route as the other storage calls, including frame, view and publication checks. Storage fingerprints use inode, nanosecond modification time and length. The listener emits no more than two values per poll, suppresses the current page's writes, and reports deletion as null. It pauses before sending any new polls from hidden pages and releases the timer and visibility listener when unsubscribed. It reports state changes rather than every intermediate write. It does not copy the user's data into preview or migrate upstream `.data` stores.

Windows: 11 Node checks passed, including execution of the original injected Swift JavaScript literal with a simulated bridge, visibility transition and unsubscribe. The native XCTest covers own-write suppression and bounded add/delete delivery. It remains unrun until the candidate is tested under Xcode. Native WebKit latency, cached permission reuse and filesystem change races still require platform verification.
