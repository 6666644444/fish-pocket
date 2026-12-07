# Delivery counter-review: nominal review completion

Baseline `2b2c661`; target is the commit adding this record. V3 §17 areas 28 and 30. The previous offline gate could accept a `passed` independent-review row with a one-word evidence string, as demonstrated by the existing synthetic successful delivery fixture. It did not read any individual review records.

The gate now requires a candidate-bound review packet. Synthetic counterexamples include 29 entries, a repeated trial, an anchor not found in its file, 30 entries omitting a required area, a path outside the packet, and a tested revision outside candidate history. The fixture also verifies that the 30-area packet can satisfy the structural gate when all its other synthetic inputs match. All 7 tests under `scripts/test/test_*.py` passed locally. No packaging job or GitHub Actions queried.

This validates the shape and traceability of the packet, not the truth, independence, completeness or adequacy of the human review. The synthetic content is intentionally not used as an acceptance manifest. Still required: the actual review packet, its evidence, rechecks of intervening changes on the final candidate, and real release evidence.
# Follow-up: ambiguous evidence anchors

Tested against `7c7aa22`: a 30-entry synthetic packet passed anchor validation when its final heading appeared twice, and when all referenced strings occurred only inside longer lines. The check looked for a substring and tracked references across rounds without counting occurrences inside the file. The verifier now compares complete normalized lines and requires one occurrence, with a case-equivalent duplicate and a substring-only heading covered in the end-to-end test. Python 3.13: all seven acceptance tests passed. Synthetic evidence here checks the verifier only.

## Required native cases cannot be replaced by a green aggregate

Baseline `54fb53f`, tested change `5e7b0ff`. The Test summary only required a positive aggregate test count. The previous IPA receipt validator accepted a successful synthetic run with no separate proof that the native skill or Mini App cases ran. The workflow now archives the xcresult test-node JSON and verifies eight named cases under their respective suites. Omission, skip, failure, expected failure, wrong suite and duplicate results are refused. The IPA acceptance validator additionally requires the new workflow step to have passed on the exact candidate's acceptance attempt.

Windows Python 3.13: 11 offline tests passed. Workflow YAML parsed and all eight names matched the XCTest sources. The tree format was checked against the public [xcresulttool model](https://github.com/bitrise-io/go-xcode/blob/master/testresult/xcresult3/model3/testresults.go); actual Xcode output, native cases, and workflow execution at this revision remain unverified. A green result for these cases will still leave installed-app permission, model and Office-share acceptance separate.
