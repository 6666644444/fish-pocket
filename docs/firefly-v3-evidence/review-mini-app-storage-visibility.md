# Mini App storage visibility recheck

## An in-flight storage reply must wait for the page to become visible

Baseline `0bc8d180d401145a96bbd2d2fd2af48425e6bfd2`; target is the commit introducing this record. V3 §17 area 23 (asynchronous reply, cancellation and subscription lifetime).

`MiniAppServer.storageAPI` checked visibility before awaiting `changes`. `MiniAppStorageChanges.reply` advances its native observation cursor for results it returns, so discarding a reply received while hidden would silently lose that batch. The prior test hid the page before the timer fired and did not cover an in-flight request.

The new VM test runs the injected SDK from the Swift source. It delays the `changes` reply, hides the page and resolves two updates. Against the baseline it failed: the hidden page received both callbacks. With the patch, the SDK holds the single bounded native batch, delivers it once on return to visibility without another bridge request, and discards both late and already buffered responses when the subscription generation ends. It still schedules no poll while hidden.

Local Windows verification: Mini App suite 14 passed; full engine suite on Node 24.20.0 with staged chat plugins 715 passed, 0 failed, 38 skipped. The JavaScript test covers delivery and visibility transitions, not WebKit process suspension or capture permissions. Native storage ordering and permission revocation remain separate acceptance checks.
