# Mini App storage change subscription

Baseline `c68b128`; target is the commit introducing this file. V3 §17 areas 22–24. Compared the subscriber API and no-echo behavior to `f137e47` (`MiniAppData.swift` and `miniapp-sdk.js`).

The shipped `storage.onChange` uses the same native route as the other storage calls, including frame, view and publication checks. Storage fingerprints use inode, nanosecond modification time and length. The listener emits no more than two values per poll, suppresses the current page's writes, and reports deletion as null. It pauses before sending any new polls from hidden pages and releases the timer and visibility listener when unsubscribed. It reports state changes rather than every intermediate write. It does not copy the user's data into preview or migrate upstream `.data` stores.

Windows: 11 Node checks passed, including execution of the original injected Swift JavaScript literal with a simulated bridge, visibility transition and unsubscribe. The native XCTest covers own-write suppression and bounded add/delete delivery. It remains unrun until the candidate is tested under Xcode. Native WebKit latency, cached permission reuse and filesystem change races still require platform verification.

Follow-up from `7dbcddd`: always starting at the first sorted key could leave a later change undelivered when the first two keys were rewritten before each poll. The observer now rotates from the previous inspected key and attempts at most two value reads, including when the files are invalid or racing. A new XCTest rewrites `a` and `b` between polls and requires `z` to be delivered first on the next poll. The 11 local checks still passed, and the two changed Swift files had no grammar errors; the native test has not been executed on Windows.
