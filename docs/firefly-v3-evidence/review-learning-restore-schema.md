# V3 Learning backup restore review

## File integrity does not establish an openable library

Baseline `25a816e`. Followed the native backup route into `restoreLibrary`, then through SQLite and the live LearningStore read path. The backup header stores the app ID and schema number, and SQLite's `quick_check` examines structural integrity of the tables that actually exist. A real backup with its `memories` table removed passed both and reached the replacement callback in the pre-change regression. A current-looking SQLite file can therefore replace the live library and fail on subsequent reads.

Restore now opens and migrates the staged copy, compares ordinary tables and column names/types with a fresh schema produced by the current migrations, and checks stored foreign keys before replacement. It returns the staged copy to rollback journal mode before renaming the single file, so migrated pages are included without a WAL sidecar. The current library still has a separate before-restore backup. This check deliberately does not demand identical optional trigram shadow tables or indexes across different SQLite builds.

Windows Node 24.20.0: missing table, missing column and invalid legacy migration fixtures all returned an invalid-backup error before replacement, with the live database bytes unchanged. A genuine v1 backup migrated to the current version, preserved searchable Chinese notes with FTS disabled, and left the original backup byte for byte intact. Full engine regression: 703 passed, 0 failed, 38 skipped. Native iOS SQLite and power-loss behavior remain unverified. The structural check does not certify arbitrary SQL schema equivalence or prevent legitimate concurrent changes during the earlier asynchronous shutdown phase; review that boundary separately.
