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
