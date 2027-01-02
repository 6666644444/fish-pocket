"""Verify required Firefly XCTest cases in xcresulttool's test-results tree."""
import argparse
import json
import os
import re
import subprocess
import sys
from collections import defaultdict
from pathlib import Path


REQUIRED = {
    "LearningSkillCandidateTests": (
        "testEngineBootstrapKeyCanAuthenticateNativeReview",
        "testApprovalPublishesReviewedBytesWithoutReplacingExistingSkill",
        "testReviewRefusesLinkedCandidatesAndCaseEquivalentCatalogNames",
    ),
    "PDFPageExportTests": (
        "testSelectedPagesReopenInOrderAndOriginalRemainsUnchanged",
        "testWholeDocumentExportPreservesOriginalBytes",
    ),
    "ResearchPDFNativeTests": ("testNativePageImageRespectsPageDPIAndEncoding",),
    "FireflyStabilityTests": (
        "testReadinessRequiresMatchingSegmentIdentityAndToolScope",
        "testCardSliderUsesMinimumAndContinuousInputsRecompute",
        "testTimeoutCancellationLateCallbacksAndFreshRequest",
        "testWebKitParkedVisibleRemountedAndFailedNavigation",
    ),
    "MiniAppFilesTests": (
        "testNativeAgentRequestRejectsUntrustedRoutingFields",
        "testAgentReplyRefusesBatchedInputsFailureAndTextBeforeTools",
        "testPublishedWebViewStorageRejectsStaleAndDetachedPages",
        "testBundledMiniAppsRenderOnFirstOpenAndDiarySurvivesRepublishing",
        "testExampleRefreshProtectsEditsAndStorageAndCanResume",
        "testManifestOnlyPublicationRebuildsWithoutCopyingPrivateFiles",
        "testConcurrentFirstOpenAndBusyRefreshKeepAStablePublication",
        "testPublicationUsesRelativeNamesBelowAliasedContainer",
        "testEmptyAndUncompilableSourcesNeverPublishAndCanRetry",
        "testManifestOnlyCurrentCannotDisplacePreviousDuringRepair",
        "testMediaGrantRequiresEachCapabilityAndExpiresOnRevocationOrRepublish",
        "testPageMessageRequiresTheOpenedMiniAppsMainFrame",
    ),
}


def verify(results):
    cases = defaultdict(list)

    def walk(nodes, suite=None):
        for node in nodes:
            kind = node.get("nodeType")
            current = node.get("name") if kind == "Test Suite" else suite
            if kind == "Test Case" and current in REQUIRED:
                name = node.get("name", "").removesuffix("()")
                cases[current, name].append(node.get("result"))
            walk(node.get("children", []), current)

    walk(results["testNodes"])
    for suite, names in REQUIRED.items():
        for name in names:
            outcomes = cases[suite, name]
            if outcomes != ["Passed"]:
                raise ValueError(f"{suite}/{name}: expected one pass, found {outcomes}")


def verify_evidence(evidence, commit, run_id, attempt):
    if (evidence.get("commit") != commit or evidence.get("runId") != run_id
            or type(evidence.get("runAttempt")) is not int or evidence["runAttempt"] != attempt):
        raise ValueError("Native XCTest evidence must name the candidate commit, run and exact attempt")
    verify(evidence["results"])


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--evidence-out", type=Path)
    args = parser.parse_args()
    try:
        results = json.load(sys.stdin)
        verify(results)
        if args.evidence_out:
            commit = subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()
            run_id = os.environ["GITHUB_RUN_ID"]
            attempt = os.environ["GITHUB_RUN_ATTEMPT"]
            if not all(re.fullmatch(r"[1-9][0-9]*", value) for value in (run_id, attempt)):
                raise ValueError("Invalid workflow run or attempt")
            with args.evidence_out.open("x", encoding="utf-8") as stream:
                json.dump(dict(commit=commit, runId=run_id, runAttempt=int(attempt), results=results), stream)
    except (AttributeError, KeyError, OSError, TypeError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f"Firefly native XCTest acceptance rejected: {error}")
    print(f"Verified {sum(map(len, REQUIRED.values()))} required Firefly XCTest cases.")
