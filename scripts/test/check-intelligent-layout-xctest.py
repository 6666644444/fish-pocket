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
        "testEveryValidCardSurvivesInLongReplies",
        "testAdjacentCardsAtTheFragmentBoundaryKeepAllIndices",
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
        "testOpenCardRetainsOnlyMatchingEditsBeyondDiskHistory",
        "testTimelineOnlyCompletedTurnsEnableInlineControls",
        "testShareSummaryMasksDecodedCredential",
        "testBotMenuTextMasksOnlyDecodedCardFallback",
        "testSelectableLinksRespectScopeAndSameCountMapping",
        "testCanvasAndCardLayoutAtCompactWidthInBothAppearances",
    ),
    "OfficePreviewTests": (
        "testSheetRecalculatesMissingAndStaleValuesOrKeepsTheFormula",
        "testSlideUsesPresentationOrderAndOnlyEmbeddedMedia",
        "testOfficePreviewRejectsBrokenZipAndInvalidXML",
        "testOfficePreviewOnlyReadsTheOriginalFile",
    ),
    "RoomSearchTests": (
        "testRedactsNeighborsAndRechecksVisibleTerms",
        "testFilteredPageStillAdvancesRawCursorAndMasksDecodedToken",
    ),
    "LaunchAssetTests": ("testLaunchMarkUsesFishInBothAppearances",),
    "MigrationTests": (
        "testRoundTripIncludesWorkspaceWithoutCredentialsOrRecovery",
        "testWALIsSnapshottedInIsolatedLearningDirectory",
        "testDesktopRescueAndRejectedZipEntries",
        "testColdOnlyActivationAndRollbackAtBothMoves",
        "testAutomaticRetentionAndRetryDoNotTouchOtherArchives",
        "testBannerNeedsMatchingLiveBackgroundSuccessNoSystemOrIsland",
    ),
    "ReadAloudTests": (
        "testLiveCallHidesSplitFencesWithoutClosingOnEmbeddedMarkers",
        "testPlainRedactsMalformedAndUnfinishedLayoutFences",
        "testPlainRemovesWideAndTildeCodeFencesWithoutReadingNestedCards",
        "testPlainMasksSensitiveLayoutFallbacks",
        "testPlainRemovesBacktickAndUnclosedCodeFences",
    ),
    "MarkdownReadingStyleTests": (
        "testMarkersKeepExplicitNumbersAndIndentedWrappedTextAligned",
        "testHeadingHierarchyFollowsDynamicTypeWithoutFlatteningBody",
        "testSelectableBuilderMarksHeadingAndQuoteSemantics",
        "testSelectionSanitizesListTabAndMathAttachmentPlaceholders",
        "testKeyboardCopyRestoresAdjacentFormulasAndKeepsSelection",
    ),
    "ChatTextLayoutTests": (
        "testInlineQuestionEmphasisAndSafePlainQuizFallback",
        "testTableReservesTallestCellAtItsFinalColumnWidth",
        "testStreamingChineseTableGrowsPerRowAndKeepsItsHeightOnCompletion",
        "testWrappedTableDrawsAllRowsInChat",
        "testLongComposerRevealsTheCaretAndKeepsItsSelection",
        "testTimelineTapOnlyDismissesTheEditingSessionItStartedIn",
        "testPrependingHistoryPreservesTheVisibleOffset",
        "testPrependingUsesVisibleRowInsteadOfUnrelatedGrowthBelowIt",
        "testPlainTapDismissesAwayFromSelectionHandles",
        "testSelectionDismissalDoesNotObserveTheEditMenuOverlay",
        "testLargeShowViewLoadsThroughTheBotRendererWithoutTruncation",
        "testOversizeNoticeRequiresTheRealReceiptAndClearsOnSuccess",
        "testOnlyPublishedDisplayCardsCanAppearWhileBotKeepsWorking",
        "testCompactBotCopyDefersCleanupAndKeepsANewerSelection",
        "testExpandedBotMenuDeliversEachActionOnce",
        "testDismissalFromAnOldCellDoesNotStealTheCurrentSelection",
        "testCompletedChineseReplyLaysOutItsFirstLineAndReflowsAtNarrowWidth",
    ),
    "FishTurnTimingTests": (
        "testPrivateCardStreamOnlyPublishesIdentityChanges",
        "testCardClockSeparatesTurnsAndDropsStaleOrRevokedCallbacks",
        "testOnlyReportsADominantPhaseWhenSupported",
        "testReportOnlyContainsTypedCountersAndDropsUnreportedTotals",
    ),
    "IntelligentLayoutPlotTests": (
        "testSingleInlineCardCanPlotCountIntersectionsAndOfferPractice",
        "testPlotMarkersRequireADragHandleAndDoNotBridgeGapsOrOverlaps",
        "testFunctionPlotAndMortgageFormulaValidateInOneCard",
        "testPlotCannotStealAnInputNamedXOrUseUnknownNames",
        "testPlotBudgetAndFormulaFunctionsStayBounded",
        "testUndefinedSamplesBreakLinesAndKeepBothSeriesAtSelection",
        "testGraphReadoutUsesActualSampleAndKeepsSmallChangesVisible",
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
        "testHorizontalLineSharesOnlyItsOwnSliderAndKeepsYAxisStable",
        "testStreamUpdatesOnlyVerifiedAttributedTailsAndRebuildsChangedPrefixes",
        "testDisclosureAndTabRestoreIsolatedByMessageAndConversation",
        "testPendingAndRejectedLayoutsNeverBecomeActiveByCacheReuse",
        "testLongReplyMountsCardsNearViewportAndReusesMeasuredHeight",
        "testLiveTextCacheRechecksSourceStyleAndPreservesFormulaSelection",
        "testTimelineNeverFollowsDuringScrollOrHistoryRestoration",
    ),
    "IntelligentLayoutRenderingTests": (
        "testBottomFollowHandlesKeyboardWithoutPullingReadersBack",
        "testInlineCardsUsePreloadAndReleaseMargins",
        "testLegacyResourceBoundsAndNegativeChartBaselines",
        "testLegacyChartFallbackPreservesSourceAndPageBudget",
        "testLegacyLineAndAreaDomainsPreserveSmallChanges",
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
        "testReadableAndSpokenFencesConsumeOnlyOriginalSpans",
        "testTableDelimiterEscapesAndStreamingRowWidths",
        "testSparseTableHasBoundedStorageAndReachablePages",
        "testWideTableKeepsLiteralRowsAndLineEndingsAcrossStreamingAndHistory",
        "testFenceWidthsAndOrdinalsSurviveProjectionAndCopy",
    ),
})
if __name__ == "__main__":
    try:
        verify(json.load(sys.stdin))
    except (AttributeError, KeyError, TypeError, ValueError) as error:
        sys.exit(f"Intelligent Layout XCTest acceptance rejected: {error}")
    print(f"Verified {sum(map(len, required.values()))} required Intelligent Layout XCTest cases.")
