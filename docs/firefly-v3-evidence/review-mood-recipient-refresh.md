# V3 mood continuity review

## An accepted mood stays bound to its live recipient

Baseline `e585cd6`. Traced the pinned Feiyu Mood provider's one-shot context, DSH's refresh after request preparation, and Firefly's fallback for the already-consumed provider. The fallback compared session, agent, scope and signal, but those objects can survive a DS Bot recipient change. Reassigning the same live session to another Bot reproduced an original-owner mood note in the refreshed assembly.

The fallback now binds the note to its resolved Bot, room participant or standalone session. A refresh for the original request that observes a recipient change, an abort or a learning pause discards the previous one-shot note for good. An unrelated refresh receives no note and cannot invalidate the original request. Reassembling with a new mood still works after normal chat resumes. Existing provider suppression continues to remove the optional slot.

The regression exercises reassignment, reassignment rollback, entering and leaving learning, and fresh mood admission. Windows Node 24.20.0 with staged chat plugins: 708 engine tests passed, 0 failed, 38 skipped. This is prompt admission evidence, not a real-model evaluation of empathy or continuity; changes that occur and revert without an intervening refresh, the plugin's independent slot changes, and native behavior were not verified.
