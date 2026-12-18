#!/usr/bin/env python3
"""Require the protocol, state, typography, plot and hosted visual tests on the simulator."""
import json
import runpy
import sys
from pathlib import Path

# Reuse XCResult tree and exactly-once checks from the existing V3 acceptance gate.
checker = runpy.run_path(str(Path(__file__).resolve().parents[1] / "check-v3-native-tests.py"))
verify = checker["verify"]
required = verify.__globals__["REQUIRED"]
required.clear()
required.update({
    "IntelligentLayoutTests": (
        "testSplitInlineCardMatchesCompleteMessageAtEveryTextBoundary",
        "testSplitLayoutPreservesIdentityAndRejectsCrossingPhaseOrTool",
        "testSplitLayoutKeepsStrictFenceAndValidatorLimits",
        "testSplitCardCannotResetNativeBudget",
        "testMixedLayoutAdmitsBoundedLocalCalculator",
        "testInvalidOrUnknownPresentationFallsBackWithoutActions",
        "testPayloadDepthAndBytesBoundBeforeDecoding",
        "testFenceCompletesOnlyOnItsOwnLineAndKeepsAdjacentMarkdown",
        "testLegacySchemaFencesKeepTheirExistingRoute",
        "testChartAndDiagramOnlyAdmitUnderstoodBoundedData",
        "testChoiceIdentifiersCanDriveLocalFormula",
        "testSpeechIncludesLayoutSummaryButNotItsJSON",
        "testReadableCopyAndSpreadsheetLabels",
    ),
    "IntelligentLayoutStateTests": (
        "testRestoreIsBoundToConversationBlockAndRootAndDoesNotSerializeStrings",
        "testTransientBadInputsAndUnreadableStorageFailClosed",
        "testBoundedHistoryEvictsOldestSavedCard",
        "testTimelineSplitCardUsesOriginalIndicesOnlyWithinOneMessage",
        "testTimelineSplitCardCannotResetNativeBudget",
        "testTimelineOnlyCompletedTurnsEnableInlineControls",
        "testShareSummaryMasksDecodedCredential",
        "testBotMenuTextMasksOnlyDecodedCardFallback",
        "testSelectableLinksRespectScopeAndSameCountMapping",
        "testCanvasAndCardLayoutAtCompactWidthInBothAppearances",
    ),
    "MarkdownReadingStyleTests": (
        "testMarkersKeepExplicitNumbersAndIndentedWrappedTextAligned",
        "testHeadingHierarchyFollowsDynamicTypeWithoutFlatteningBody",
        "testSelectableBuilderMarksHeadingAndQuoteSemantics",
        "testSelectionSanitizesListTabAndMathAttachmentPlaceholders",
    ),
    "IntelligentLayoutPlotTests": (
        "testFunctionPlotAndMortgageFormulaValidateInOneCard",
        "testPlotCannotStealAnInputNamedXOrUseUnknownNames",
        "testPlotBudgetAndFormulaFunctionsStayBounded",
        "testUndefinedSamplesBreakLinesAndKeepBothSeriesAtSelection",
        "testTimelineDisclosureAndTabsAreBoundedAndReadOnly",
    ),
    "IntelligentLayoutVisualTests": (
        "testMarkdownReferenceMatrix",
        "testComponentReferenceMatrix",
        "testStreamingKeepsTextGeometryAndEnablesSelection",
        "testMortgageWaitsForClosingFenceBeforeShowingControls",
        "testInvalidCardsKeepFallbackAndHideRejectedInput",
        "testPlotReactsToBoundInputAndRestores",
    ),
    "IntelligentLayoutInteractionTests": (
        "testDisclosureAndTabRestoreIsolatedByMessageAndConversation",
        "testPendingAndRejectedLayoutsNeverBecomeActiveByCacheReuse",
        "testLiveTextCacheRechecksSourceStyleAndPreservesFormulaSelection",
        "testLegacyResourceBoundsAndNegativeChartBaselines",
        "testTimelineNeverFollowsDuringScrollOrHistoryRestoration",
    ),
    "MarkdownStreamParserTests": (
        "testLiveCrossIndexCardsStayPendingUntilDurableIdentityIsKnown",
        "testExternalImageLinksAreExplicitAndCodeStaysLiteral",
        "testPartialFenceRemainsInertAndCompletesAfterClosingLine",
        "testResetDropsOldSnapshotAndOversizedInputIsBounded",
        "testEveryStreamPrefixMatchesFinalParserAndRewrites",
        "testLongStreamOnlyParsesNewLinesAndMutableTail",
        "testWideFencesKeepExamplesLiteralAcrossDisplayParts",
        "testUnclosedLegacySchemaAndMalformedFencesStayInert",
        "testTableDelimiterEscapesAndStreamingRowWidths",
        "testSparseTableHasBoundedStorageAndReachablePages",
        "testFenceWidthsAndOrdinalsSurviveProjectionAndCopy",
    ),
})
try:
    verify(json.load(sys.stdin))
except (AttributeError, KeyError, TypeError, ValueError) as error:
    sys.exit(f"Intelligent Layout XCTest acceptance rejected: {error}")
print(f"Verified {sum(map(len, required.values()))} required Intelligent Layout XCTest cases.")
