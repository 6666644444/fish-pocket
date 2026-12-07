# V3 IPA source integrity review

## Entire verbatim engine source set

Baseline `b2b4d38`. `scripts/build-engine.sh` copies the engine entry points, package metadata, iOS configuration and four local source directories before installing dependencies. The V3 verifier previously checked a hand-picked list. A synthetic IPA matching every listed file still passed with an old `boot.mjs`, an old `runtime/skill-candidate-auth.mjs`, or an extra bundled skill. This let a build diverge from the accepted engine source at bootstrap and runtime even when its receipt and local archive SHA-256 agreed.

The checker now reads all 142 tracked raw members at this revision from pinned Git blobs and compares them byte by byte, including the executable plugin entry points and bundled skill text. Unexpected files within copied source directories and symlink substitutes for source files are rejected. Verified locally on Windows: all three new corrupt scenarios passed the old check; the revised check rejects all three and the symlink case, accepts the matching synthetic package, and passes all eight acceptance tests. A separate Git tree enumeration and four independent blob reads matched the new inventory.

The test does not authorize a candidate for delivery. The final IPA must still be built, downloaded, and checked against its accepted commit. The comparison excludes the mutable staging lockfile, installed dependencies, separately generated chat plugin bundle and compiled native code. The same-commit workflow evidence remains necessary for those build products, and this check does not verify signing or installed behavior.
