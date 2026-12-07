"""Verify required Firefly XCTest cases in xcresulttool's test-results tree."""
import json
import sys
from collections import defaultdict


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
    "MiniAppFilesTests": (
        "testNativeAgentRequestRejectsUntrustedRoutingFields",
        "testAgentReplyRefusesBatchedInputsFailureAndTextBeforeTools",
        "testPublishedWebViewStorageRejectsStaleAndDetachedPages",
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


if __name__ == "__main__":
    try:
        verify(json.load(sys.stdin))
    except (AttributeError, KeyError, TypeError, ValueError) as error:
        sys.exit(f"Firefly native XCTest acceptance rejected: {error}")
    print(f"Verified {sum(map(len, REQUIRED.values()))} required Firefly XCTest cases.")
