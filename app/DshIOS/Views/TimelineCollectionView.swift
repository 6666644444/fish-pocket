import Observation

/// Isolated scroll-position state so crossing the 25 pt bottom threshold only updates the
/// floating scroll buttons and never re-evaluates `ConversationView` or its timeline.
@MainActor
@Observable
final class TimelineScrollState {
    var atBottom = true
}
