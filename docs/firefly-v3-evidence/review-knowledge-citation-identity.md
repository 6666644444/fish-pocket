# Knowledge citation identity

## A stale citation never substitutes a replacement document

V3 §17 area 19, baseline `40b5bca16d2803c52a06a141a35691efdd520157`. Traced the search result from SQLite through `citationOf`, Learning HTTP routes and Swift's cited chunk and source PDF views. A title, document ID, and chunk ID appeared to identify the source, but SQLite reused both IDs after deletion. Importing a different PDF under the same title made the old lookup read the replacement. The baseline regression failed because the old lookup did not throw the expected conflict.

New imports receive an immutable random revision. A schema migration backfills existing documents without changing their chunk IDs or saved PDF bytes. Native citations pass the revision to each read endpoint and also bind the chunk request to its document ID. A citation without a revision can still show its captured quote. A plain numeric lookup remains supported for current engine callers. Portable export reconstructs documents on import; SQLite backups carry the source revision in the database.

On Windows, Node 24.20.0 passed all 41 Learning KB and portable tests. The full engine run with staged chat plugins passed 708, failed 0, and skipped 38. Both Swift files passed Tree-sitter grammar checks. The replacement fixture verifies byte identity, and the migration fixture verifies that the revision survives reopening.

Pending: an installed iOS check of navigation, conflict presentation and PDFKit; numeric-only Bot reads and persisted research citations. External embedding writes were checked separately in [the vector writeback review](review-knowledge-vector-writeback.md).

## A citation follows its database snapshot across restore

V3 §17 area 11, follow-up from `a048e16`. Two independently created SQLite libraries deliberately have the same PDF title, document ID and chunk ID, and different retained text and PDF bytes. Restoring the other library must invalidate the saved source revision. Restoring the original copy must recover the original citation, including its PDF bytes. Both directions passed in the new fixture; the full Windows portable suite passed 20 tests. This is a real SQLite swap and synthetic PDF byte check, with no iOS rendering or legacy installed app upgrade tested.
