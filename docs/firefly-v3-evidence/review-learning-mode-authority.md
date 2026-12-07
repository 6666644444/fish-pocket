# V3 Learning mode authority review

## Mode permission ends with the admitted learner turn

Baseline `4141208`. Followed the pinned agent loop from its inbox claim through `agent/pre-step` and `session.append("turn/end", ...)` to the registered Firefly `learning_mode` tool. The prior implementation treated the proposed input and the final admitted input as interchangeable and recorded permission as a boolean on a reusable agent object. A test supplied a learner request to the hook and returned a reminder instead from the downstream step decision. The baseline executed the mode change: the expected rejection was missing.

The plugin now records the live session, turn, agent, owner and cancellation signal using only input present in both the claim and the admitted messages. The grant survives a normal empty continuation, but a rejected step, a replaced input, a different turn, or the matching `turn/end` clears it. The tool rechecks its current owner and cancellation, and heartbeat engines cannot acquire the tool through this path. This does not change the persisted mode independently of a successful tool invocation.

The adversarial fixture verified that replacing the claim does not write the mode, a legitimate admitted request can switch it from a subsequent empty step, and both turn-end replay and a reminder steering the turn are rejected. Existing tests still cover same-turn closing guidance and group-admin changes. Windows full regression with the staged plugin bundle, Node 24.20.0: 707 passed, 0 failed, 38 skipped. This review verifies authority and mode timing; it does not establish that a real model recognizes when to change modes or produces the expected closing phrasing on iOS.
