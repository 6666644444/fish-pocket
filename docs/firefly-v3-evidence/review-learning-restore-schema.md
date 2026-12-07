# V3 Learning backup restore review

## File integrity does not establish an openable library

Baseline `25a816e`. Followed the native backup route into `restoreLibrary`, then through SQLite and the live LearningStore read path. The backup header stores the app ID and schema number, and SQLite's `quick_check` examines structural integrity of the tables that actually exist. A real backup with its `memories` table removed passed both and reached the replacement callback in the pre-change regression. A current-looking SQLite file can therefore replace the live library and fail on subsequent reads.

Restore now opens and migrates the staged copy, compares ordinary tables and column names/types with a fresh schema produced by the current migrations, and checks stored foreign keys before replacement. It returns the staged copy to rollback journal mode before renaming the single file, so migrated pages are included without a WAL sidecar. The current library still has a separate before-restore backup. This check deliberately does not demand identical optional trigram shadow tables or indexes across different SQLite builds.

Windows Node 24.20.0: missing table, missing column and invalid legacy migration fixtures all returned an invalid-backup error before replacement, with the live database bytes unchanged. A genuine v1 backup migrated to the current version, preserved searchable Chinese notes with FTS disabled, and left the original backup byte for byte intact. Full engine regression: 703 passed, 0 failed, 38 skipped. Native iOS SQLite and power-loss behavior remain unverified. The structural check does not certify arbitrary SQL schema equivalence or prevent legitimate concurrent changes during the earlier asynchronous shutdown phase; review that boundary separately.

## Concurrent mutation during indexer shutdown

Baseline `ee36114`. A deterministic route test paused the embedder during shutdown. The old route took its safety backup, awaited the indexer, and meanwhile returned HTTP 200 for a new notebook that would be absent from both the restored archive and safety copy. Restore and full library deletion now hold a shared exclusion guard before draining the indexer; database callers and backup deletion receive a retryable conflict while replacement is in progress. The validated restore prepares its safety snapshot after the indexer finishes and immediately before closing and replacing the live file.

The regression confirms that notebook creation, full library deletion and deleting the source backup now return 409 under the same pause. Normal writes resume afterward, and restoring the safety archive brings back an acknowledged pre-restore edit. Windows Node 24.20.0 full engine: 704 passed, 0 failed, 38 skipped. This is an in-process guard; concurrent external writers, native timing, and other long-running operations holding a previous store reference are not proven by this test.
