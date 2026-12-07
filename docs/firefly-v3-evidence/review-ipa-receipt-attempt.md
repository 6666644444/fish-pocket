# IPA receipt acceptance attempt recheck

Baseline `2d01b8f`; target is the commit containing this record. V3 §17 areas 25, 28 and 30.

The previous verifier paired the run snapshot with jobs from the same attempt, but the packaging receipt named only the run ID. A later successful rerun and its own jobs could therefore be supplied to accept an IPA even though the receipt did not identify that attempt. Four assertions reproduced false readiness for missing, mismatched, boolean and string attempt values in an otherwise valid synthetic delivery.

The packaging workflow now passes the exact verified attempt to the receipt generator. The offline check compares the receipt against the run snapshot before validating job records. All seven Python acceptance and archive tests passed locally, including the four initially failing assertions. No Actions run was polled, and these synthetic checks do not prove a real IPA was built or signed. Older receipts without an attempt remain usable as historical records but cannot validate final V3 delivery.
