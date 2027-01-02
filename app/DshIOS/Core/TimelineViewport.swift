import Foundation

/// Geometry changes only need to cross one of these boundaries to update a card.
/// A wider eviction margin avoids churning views when scrolling reverses direction.
enum InlineCardProximity: Equatable, Sendable {
    case load, keep, release

    init(frame: CGRect, top: CGFloat, viewport: CGFloat) {
        guard viewport.isFinite, viewport > 0, top.isFinite, frame.minY.isFinite,
              frame.maxY.isFinite, frame.height > 0 else { self = .keep; return }
        let distance = max(top - frame.maxY, frame.minY - (top + viewport))
        if distance <= viewport * 0.75 { self = .load }
        else if distance > viewport * 1.5 { self = .release }
        else { self = .keep }
    }
}

/// Share the keyboard and content-growth decisions between UIKit (17) and SwiftUI (18+).
struct TimelineViewport: Equatable {
    enum Action: Equatable { case followContent, followViewport, trackPosition }
    let contentHeight: Int
    let viewportHeight: Int
    let bottomInset: Int
    let nearBottom: Bool

    func action(from old: Self, atBottom: Bool, canFollow: Bool) -> Action {
        guard atBottom, canFollow else { return .trackPosition }
        if contentHeight > old.contentHeight, old.nearBottom { return .followContent }
        if contentHeight == old.contentHeight, !nearBottom,
           viewportHeight < old.viewportHeight || bottomInset > old.bottomInset {
            return .followViewport
        }
        return .trackPosition
    }
}
