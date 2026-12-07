# Knowledge index queue

## An import during indexing earns a follow-up without repeated provider work

V3 §17 area 24, bounded scheduler and provider-call check, baseline `05fe3e2`. The import route asked for indexing, but the active worker returned its existing promise even though it had already captured the list of candidate documents. A blocked provider fixture imported a second document while the first awaited a result. Before the change the provider saw only the first document, leaving the second unindexed until another trigger.

The existing single worker now records requests arriving during a pass and performs a follow-up scan. An attempted-revision set survives only within that worker so a follow-up scan cannot repeatedly send a skipped symbol-only document. A later explicit run can still retry it. The worker still participates in cancellation and the library-replacement drain; the portable restore regression passed.

The fixture observed one provider input on the baseline, and exactly two with the fix: one for the original document and one for the concurrent import. The two inputs are correctness and duplicate-work evidence, not a throughput benchmark. Windows Node 24.20.0: embedding and portable tests 31 passed; full engine with staged chat plugins 711 passed, 0 failed, 38 skipped. iOS energy, latency and large-library behavior remain unmeasured.
