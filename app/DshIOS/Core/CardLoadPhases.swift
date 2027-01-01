import Foundation

/// A single opted-in engine turn. This type deliberately cannot encode a
/// conversation, tool argument, model name, route or error string.
struct FishTurnTiming: Codable, Equatable {
    let turnMs, modelMs, toolMs, attempts, repeated, failed, batches, toolsRequested: Int
    let inputTokens, outputTokens: Int?
    var requestStartMs, firstOutputMs, firstTextMs, firstToolMs: Int?
    var viewStreamMs, viewCallMs, acceptedViewCallMs, viewReceiptMs, inlineMarkerMs: Int?
    var viewCalls, viewsAccepted, viewOverLimit: Int?
    var firstOutputWaitMs, acceptedViewStreamMs, acceptedViewLastDeltaMs: Int?
    var acceptedViewRequestMs, acceptedViewReasoningMs, limitedViewRequestMs, limitedViewReasoningMs: Int?
    var limitedViewStreamMs, limitedViewLastDeltaMs, limitedViewResultMs, callsAfterLimit: Int?

    enum Dominant { case model, tools, unknown }
    var dominant: Dominant {
        // Only attribute a clear majority. Tool batches can include waiting
        // for user input and model time includes provider/network latency.
        guard turnMs > 0, modelMs >= 0, toolMs >= 0, modelMs <= turnMs, toolMs <= turnMs else { return .unknown }
        let threshold = Double(turnMs) * 2 / 3
        if Double(modelMs) >= threshold && Double(toolMs) < threshold { return .model }
        if Double(toolMs) >= threshold && Double(modelMs) < threshold { return .tools }
        return .unknown
    }

    var phases: CardLoadPhases { CardLoadPhases(self) }
}

/// Offsets from the engine only. Native events have a different clock, and the
/// first attempted card and the first accepted card need not be the same one.
struct CardLoadPhases: Equatable {
    var outputWait, streaming, dispatchWait, receiptWait, remaining, inlineRecorded: Int?
    var beforeCardRequest, reasoning, limitAt, limitReasoning, limitStreaming, afterLimit, laterCalls: Int?

    init(_ timing: FishTurnTiming) {
        let total = timing.turnMs
        guard total >= 0, timing.attempts > 0 else { return }
        func span(_ start: Int?, _ end: Int?) -> Int? {
            guard let start, let end, start >= 0, end >= start, end <= total else { return nil }
            return end - start
        }
        if let wait = timing.firstOutputWaitMs {
            if span(wait, timing.firstOutputMs) != nil { outputWait = wait }
        } else if timing.attempts == 1 {
            outputWait = span(timing.requestStartMs, timing.firstOutputMs)
        }
        if timing.attempts == 1 {
            inlineRecorded = span(timing.firstTextMs, timing.inlineMarkerMs)
        }
        // A rejected card may be the only card of a long turn. Show its
        // wait even when the provider later produces a different, valid card.
        if let count = timing.viewOverLimit, count > 0, let result = span(0, timing.limitedViewResultMs) {
            limitAt = result
            afterLimit = span(result, total)
            if let calls = timing.callsAfterLimit, calls >= 0 { laterCalls = calls }
            if let generation = span(timing.limitedViewStreamMs, timing.limitedViewLastDeltaMs),
               span(timing.limitedViewLastDeltaMs, result) != nil {
                limitStreaming = generation
                if let lead = span(timing.limitedViewRequestMs, timing.limitedViewStreamMs),
                   let duration = timing.limitedViewReasoningMs, duration >= 0, duration <= lead {
                    limitReasoning = duration
                }
            }
        }
        guard let count = timing.viewsAccepted, count > 0,
              let receipt = span(timing.acceptedViewCallMs, timing.viewReceiptMs) else { return }
        receiptWait = receipt
        if count == 1 { remaining = span(timing.viewReceiptMs, total) }
        guard let generation = span(timing.acceptedViewStreamMs, timing.acceptedViewLastDeltaMs),
              let dispatch = span(timing.acceptedViewLastDeltaMs, timing.acceptedViewCallMs) else { return }
        streaming = generation
        dispatchWait = dispatch
        if let lead = span(timing.acceptedViewRequestMs, timing.acceptedViewStreamMs) {
            beforeCardRequest = timing.acceptedViewRequestMs
            if let duration = timing.acceptedViewReasoningMs, duration >= 0, duration <= lead {
                reasoning = duration
            }
        }
    }
}
