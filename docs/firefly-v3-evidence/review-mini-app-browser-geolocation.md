# Mini App browser geolocation review

Baseline `a928bed`; target is the commit containing this record. V3 §17 areas 16 and 22–23. Compared Fish Pocket `f137e47` browser geolocation wrapper and subframe handling with Firefly's single-fix Core Location bridge.

The installed browser API uses the same grant checks as the custom SDK. Approximate requests remain coarse, with no altitude; high accuracy requires a separate grant. The all-frame script replaces the browser entry point in installed Mini Apps, with denial in embedded frames. The native bridge separately enforces the top-level document and app origin. As in upstream, `watchPosition` is one-shot. `clearWatch` suppresses a pending callback; it does not interrupt an already admitted native fix, whose lifetime is separately bounded. No page fix is cached.

Windows Node 24.20.0 full engine: 695 passed, 0 failed, 38 skipped (733 total). The browser fixture checks that denied frames and a zero timeout do not start a native request, high accuracy cannot bypass denial, clearing a watch suppresses a delayed result, and the approximate result retains null altitude. Added iOS coverage for the no-declaration browser path. Installed WebKit injection and actual Core Location outcomes require iOS verification. No GitHub Actions queried.
