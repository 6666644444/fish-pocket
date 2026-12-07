# IPA engine acceptance gates

## A green engine job cannot stand in for missing regression evidence

V3 §17 area 30, baseline `22ab9d7`. Traced the Linux steps in `ios-ci.yml` into the attempt-specific jobs response consumed by `ios-ipa.yml`, and through the same verifier used for offline delivery. Native smoke already required individual step conclusions; the Linux job only needed a successful aggregate. A synthetic successful job with an absent, skipped or duplicated dependency audit, plugin check or engine regression step was accepted in all nine baseline cases.

The verifier now requires each named Linux step exactly once, completed and successful, in the same attempt. The genuine fixture shape, other invalid acceptance snapshots, and independent archive inspection all still run through the same local tests. Windows Python 3.13: all 9 tests passed, including the nine individual counterexamples. No live run, packaging action, IPA or signature is claimed by this check.
