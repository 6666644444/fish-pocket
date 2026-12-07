# Knowledge vector writeback

## Old embedding work cannot attach to a replacement chunk

V3 §17 area 12. Baseline `bd5e3aa`. Traced local Natural Language and cloud vector queues, including Swift import scoping, the HTTP pending/write routes and the transaction that sets a model's dimensions. Both implementations crossed an asynchronous provider call with only a numeric chunk ID. In the baseline, retiring the document in the provider callback put Apple's old vector on the replacement and marked it indexed. The external writeback fixture also failed: an expired result set the batch's provisional dimensions to three, rejecting a current two-dimensional result.

Pending work now carries the immutable document revision. Revision-aware writeback skips retired results before setting dimensions, preserving current entries in a mixed batch. Scoped Swift imports keep the revision returned by import; general indexing accepts current results as it walks the library. The local Apple job also rechecks document identity when language detection or embedding returns, so it cannot change the replacement's processing status.

Windows Node 24.20.0: both added tests failed against baseline and passed after the fix. The Learning embedding, KB and portable run passed 52 tests; the full engine suite with staged plugins passed 710, failed 0, skipped 38. Changed Swift files passed grammar parsing. A later indexing pass can process a replacement that was skipped by the old job, as the fixture verifies.

Native Natural Language and cloud-provider execution, throughput and retry latency on iOS remain unverified. The engine retains compatibility with legacy numeric-only writes. This review does not address the job scheduler's handling of new imports that arrive while an Apple run is already active.
