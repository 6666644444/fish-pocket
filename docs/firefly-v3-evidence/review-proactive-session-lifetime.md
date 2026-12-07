# V3 proactive session lifetime review

## Disposing a session releases its wake without consuming a reopened session's reply

Baseline `8f135ec`. DSH sends `session/event` from the attached Session object and emits `session/disposed` with the same object on teardown. The companion bridge arbitrated Fish and Heartbeat by the string ID alone and had no teardown listener. Its active Heartbeat wake therefore still answered `busy` after disposal, until a later prune or replacement, blocking a Fish wake for a session that had already closed.

The regression now models the stable Session object used by the pinned host rather than constructing a new object for each event. It starts a real-shaped Heartbeat wake, disposes the attached object, reopens the same ID and delivers attempted reply/end events on the old object. The baseline repro stopped at its stale busy assertion. The patch clears the wake on exact-session disposal and lets only the instance that opened a wake update or complete it. In the revised fixture, disposal releases arbitration immediately, none of the old object's events schedule a notification, and the reopened object's own reply schedules exactly one.

Windows Node 24.20.0 with staged chat plugins: 708 engine tests passed, 0 failed, 38 skipped. The native notifier is simulated in the fixture. This demonstrates scheduling admission and lifecycle cleanup, not iOS delivery, quiet-hour behavior across both plugins, or model-call cost during background operation.
