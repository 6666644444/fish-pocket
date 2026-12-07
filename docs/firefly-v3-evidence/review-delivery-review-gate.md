# Delivery counter-review: nominal review completion

Baseline `2b2c661`; target is the commit adding this record. V3 §17 areas 28 and 30. The previous offline gate could accept a `passed` independent-review row with a one-word evidence string, as demonstrated by the existing synthetic successful delivery fixture. It did not read any individual review records.

The gate now requires a candidate-bound review packet. Synthetic counterexamples include 29 entries, a repeated trial, an anchor not found in its file, 30 entries omitting a required area, a path outside the packet, and a tested revision outside candidate history. The fixture also verifies that the 30-area packet can satisfy the structural gate when all its other synthetic inputs match. All 7 tests under `scripts/test/test_*.py` passed locally. No packaging job or GitHub Actions queried.

This validates the shape and traceability of the packet, not the truth, independence, completeness or adequacy of the human review. The synthetic content is intentionally not used as an acceptance manifest. Still required: the actual review packet, its evidence, rechecks of intervening changes on the final candidate, and real release evidence.
