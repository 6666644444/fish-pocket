# Mini App WebKit storage recheck

Baseline `dfc03c0903009e0da1f802a14861281e073fc1b0`; target is the commit introducing this file. V3 §17 areas 22 and 23.

The previous storage tests either called the disk store directly or mocked JavaScript messages. Neither could detect a mismatch between WebKit main-frame origin, the active view, and the native reply handler. The new hosted XCTest instantiates a real `WKWebView` using the shipped bridge and URL scheme handler. It writes a Chinese string, republishes while the initial page remains open, checks that the old page cannot overwrite the record, reopens and reads the original value, then detaches the new page and checks that it also cannot write. The test uses a temporary app directory and nonpersistent WebKit data.

The scheme handler previously resolved the app ID afresh while the bridge checked the folder from open time. If the catalog root changed, content could be served from a different folder while the bridge still checked the old one. For opened pages, the scheme handler now requires the resolved folder to match the one the native bridge uses. The source fixture supplies a second valid published folder for the same host lookup and expects 404. Preview keeps its existing lookup behavior.

Windows: all 10 Mini App checker and skill catalog tests passed. Swift grammar diagnostics were unchanged in the three edited sources. This host has neither Swift nor Xcode; the WebKit and routing XCTests still need to compile and run on the simulator. No claim of native acceptance, device permissions or Agent session isolation follows from the local results.
