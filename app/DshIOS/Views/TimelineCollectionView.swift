import Observation
import SwiftUI
import UIKit

/// Isolated scroll-position state so crossing the 25 pt bottom threshold only updates the
/// floating scroll buttons and never re-evaluates `ConversationView` or its timeline.
@MainActor
@Observable
final class TimelineScrollState {
    var atBottom = true
}

/// Imperative bridge from SwiftUI triggers (opening at bottom, sending a message, turn jumps)
/// to the UIKit `UICollectionView` backing the conversation timeline.
@MainActor
final class TimelineScrollController {
    fileprivate var scrollToBottomHandler: ((Bool) -> Void)?
    fileprivate var scrollToItemHandler: ((String, UICollectionView.ScrollPosition, Bool) -> Void)?

    func scrollToBottom(animated: Bool = true) {
        scrollToBottomHandler?(animated)
    }

    func scrollToItem(id: String, at position: UICollectionView.ScrollPosition = .top, animated: Bool = true) {
        scrollToItemHandler?(id, position, animated)
    }
}

/// Custom SwiftUI environment values forwarded into `UIHostingConfiguration` cells,
/// since UIKit collection-view cells only inherit system traits automatically.
struct TimelineEnvironmentBridge {
    let app: AppModel
    let sessionModel: SessionModel
    let conversationActions: ConversationActions
    let botTimeline: BotTimeline?
    let botComposer: BotComposer?
    let fileLinkScope: FileLinkScope?
    let browserLinks: BrowserLinks?
    let userBubbleTint: BubbleTint?
    let openURL: OpenURLAction
    let openSession: OpenSessionAction?

    func sameValues(as other: Self) -> Bool {
        app === other.app
            && sessionModel === other.sessionModel
            && conversationActions == other.conversationActions
            && botTimeline == other.botTimeline
            && botComposer == other.botComposer
            && fileLinkScope == other.fileLinkScope
            && browserLinks == other.browserLinks
            && userBubbleTint == other.userBubbleTint
    }
}

private struct TimelineCellEnvironmentModifier: ViewModifier {
    let env: TimelineEnvironmentBridge

    func body(content: Content) -> some View {
        content
            .environment(env.app)
            .environment(\.sessionModel, env.sessionModel)
            .environment(\.conversationActions, env.conversationActions)
            .environment(\.botTimeline, env.botTimeline)
            .environment(\.botComposer, env.botComposer)
            .environment(\.fileLinkScope, env.fileLinkScope)
            .environment(\.browserLinks, env.browserLinks)
            .environment(\.userBubbleTint, env.userBubbleTint)
            .environment(\.openURL, env.openURL)
            .environment(\.openSession, env.openSession)
            .inkTint()
    }
}

/// One row in the UIKit-backed chat timeline. `id` is stable across updates; `payload`
/// determines whether an existing visible cell needs an in-place `reconfigureItems` pass.
struct TimelineCollectionEntry<Payload: Equatable>: Equatable {
    let id: String
    let payload: Payload
    /// True for real conversation rows (used to detect upward history prepends vs normal appends).
    let isContentRow: Bool
}

/// High-performance UIKit `UICollectionView` + `UIHostingConfiguration` chat timeline:
/// - True cell recycling (only ~6–10 visible cells mounted in CoreAnimation instead of 160+)
/// - Zero non-lazy `VStack` tree overhead under iOS 26 Liquid Glass bars
/// - Native `UIScrollViewDelegate` scroll tracking with zero per-frame SwiftUI geometry observers
/// - Pixel-exact `contentOffset` preservation when prepending older messages (`loadOlder`)
/// - Synchronous sticky-bottom tracking during token streaming and keyboard/composer resizing
struct TimelineCollectionView<Payload: Equatable, CellContent: View>: UIViewControllerRepresentable {
    let entries: [TimelineCollectionEntry<Payload>]
    let loaded: Bool
    let hasMoreHistory: Bool
    let isLoadingOlder: Bool
    let isKeyboardUp: Bool
    let scrollState: TimelineScrollState
    let controller: TimelineScrollController
    let environment: TimelineEnvironmentBridge
    let onLoadOlder: () -> Void
    let onDismissKeyboard: () -> Void
    @ViewBuilder let cellContent: (TimelineCollectionEntry<Payload>) -> CellContent

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIViewController(context: Context) -> TimelineCollectionHostController {
        let layout = Self.makeLayout()
        let collectionView = TimelineUICollectionView(frame: .zero, collectionViewLayout: layout)
        collectionView.backgroundColor = .clear
        collectionView.alwaysBounceVertical = true
        collectionView.showsHorizontalScrollIndicator = false
        collectionView.keyboardDismissMode = .onDrag
        collectionView.contentInsetAdjustmentBehavior = .always
        collectionView.contentInset = UIEdgeInsets(top: 20, left: 0, bottom: 12, right: 0)
        collectionView.selfSizingInvalidation = .enabledIncludingConstraints
        collectionView.allowsSelection = false
        collectionView.delegate = context.coordinator

        let vc = TimelineCollectionHostController(collectionView: collectionView)
        vc.onFirstValidLayout = { [weak coordinator = context.coordinator] in
            coordinator?.handleFirstValidLayout()
        }
        context.coordinator.attach(collectionView: collectionView)

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap))
        tap.cancelsTouchesInView = false
        tap.delegate = context.coordinator
        collectionView.addGestureRecognizer(tap)

        context.coordinator.apply(entries: entries, loaded: loaded, environment: environment)
        return vc
    }

    func updateUIViewController(_ uiViewController: TimelineCollectionHostController, context: Context) {
        context.coordinator.parent = self
        context.coordinator.apply(entries: entries, loaded: loaded, environment: environment)
    }

    private static func makeLayout() -> UICollectionViewCompositionalLayout {
        let itemSize = NSCollectionLayoutSize(
            widthDimension: .fractionalWidth(1.0),
            heightDimension: .estimated(80)
        )
        let item = NSCollectionLayoutItem(layoutSize: itemSize)
        let group = NSCollectionLayoutGroup.vertical(layoutSize: itemSize, subitems: [item])
        let section = NSCollectionLayoutSection(group: group)
        section.interGroupSpacing = 20
        // Keep section insets zero to avoid UIHostingConfiguration self-sizing recursion;
        // outer top/bottom spacing lives on `collectionView.contentInset`, horizontal padding in cells.
        section.contentInsets = .zero
        return UICollectionViewCompositionalLayout(section: section)
    }

    @MainActor
    final class Coordinator: NSObject, UICollectionViewDelegate, UIGestureRecognizerDelegate {
        var parent: TimelineCollectionView
        private weak var collectionView: TimelineUICollectionView?
        private var dataSource: UICollectionViewDiffableDataSource<Int, String>?

        private var orderedEntries: [TimelineCollectionEntry<Payload>] = []
        private var entriesByID: [String: TimelineCollectionEntry<Payload>] = [:]
        private var lastEnvironment: TimelineEnvironmentBridge
        private var wasLoaded = false
        private var hasDoneInitialBottomPin = false
        private var needsInitialPinOnLayout = false
        private var initialPinDeadline: CFTimeInterval = 0
        private var readyForOlderLoad = false
        private var olderLoadPending = false

        private static var bottomThreshold: CGFloat { 25 }

        init(parent: TimelineCollectionView) {
            self.parent = parent
            self.lastEnvironment = parent.environment
        }

        func attach(collectionView: TimelineUICollectionView) {
            self.collectionView = collectionView

            let registration = UICollectionView.CellRegistration<UICollectionViewCell, String> { [weak self] cell, _, itemID in
                guard let self, let entry = self.entriesByID[itemID] else { return }
                let env = self.lastEnvironment
                let content = self.parent.cellContent(entry)
                cell.backgroundConfiguration = .clear()
                cell.contentConfiguration = UIHostingConfiguration {
                    content
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 20)
                        .readableWidth()
                        .modifier(TimelineCellEnvironmentModifier(env: env))
                }
                .margins(.all, 0)
                .background(Color.clear)
            }

            let ds = UICollectionViewDiffableDataSource<Int, String>(collectionView: collectionView) { cv, indexPath, itemID in
                cv.dequeueConfiguredReusableCell(using: registration, for: indexPath, item: itemID)
            }
            self.dataSource = ds

            collectionView.shouldStickToBottom = { [weak self] in
                guard let self else { return false }
                if CACurrentMediaTime() < self.initialPinDeadline { return true }
                return self.parent.scrollState.atBottom
            }

            parent.controller.scrollToBottomHandler = { [weak self] animated in
                self?.scrollToBottom(animated: animated)
            }
            parent.controller.scrollToItemHandler = { [weak self] id, position, animated in
                self?.scrollToItem(id: id, at: position, animated: animated)
            }
        }

        func apply(entries: [TimelineCollectionEntry<Payload>], loaded: Bool, environment: TimelineEnvironmentBridge) {
            guard let collectionView, let dataSource else { return }

            let sessionSwitched = lastEnvironment.sessionModel !== environment.sessionModel
            if sessionSwitched {
                hasDoneInitialBottomPin = false
                wasLoaded = false
                readyForOlderLoad = false
                olderLoadPending = false
                needsInitialPinOnLayout = false
                initialPinDeadline = 0
            }

            let envChanged = !lastEnvironment.sameValues(as: environment)
            lastEnvironment = environment

            let oldEntries = orderedEntries
            let oldByID = entriesByID
            let justLoaded = loaded && !wasLoaded
            wasLoaded = loaded

            if !parent.isLoadingOlder {
                olderLoadPending = false
            }

            let entriesUnchanged = oldEntries == entries
            if entriesUnchanged && !envChanged && !justLoaded && !sessionSwitched {
                return
            }

            // Detect an upward history prepend (`loadOlder`): existing content rows shifted downward.
            let oldContentIDs = oldEntries.filter(\.isContentRow).map(\.id)
            let newContentIDs = entries.filter(\.isContentRow).map(\.id)
            let isPrepend: Bool = !justLoaded
                && !sessionSwitched
                && !oldContentIDs.isEmpty
                && newContentIDs.count > oldContentIDs.count
                && Array(newContentIDs.suffix(oldContentIDs.count)) == oldContentIDs

            // Capture exact screen anchor of the first visible existing item before prepending.
            var prependAnchor: (id: String, visualTop: CGFloat)?
            if isPrepend {
                let newIDSet = Set(newContentIDs)
                let visible = collectionView.indexPathsForVisibleItems.sorted()
                for ip in visible {
                    guard let id = dataSource.itemIdentifier(for: ip),
                          newIDSet.contains(id),
                          let attrs = collectionView.layoutAttributesForItem(at: ip) else { continue }
                    prependAnchor = (id, attrs.frame.minY - collectionView.contentOffset.y)
                    break
                }
            }

            // Deduplicate IDs defensively so NSDiffableDataSourceSnapshot never asserts.
            var seen = Set<String>()
            var uniqueEntries: [TimelineCollectionEntry<Payload>] = []
            uniqueEntries.reserveCapacity(entries.count)
            for entry in entries where seen.insert(entry.id).inserted {
                uniqueEntries.append(entry)
            }

            let newByID = Dictionary(uniqueKeysWithValues: uniqueEntries.map { ($0.id, $0) })
            orderedEntries = uniqueEntries
            entriesByID = newByID

            var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
            snapshot.appendSections([0])
            snapshot.appendItems(uniqueEntries.map(\.id), toSection: 0)

            var toReconfigure: [String] = []
            for entry in uniqueEntries {
                if let prev = oldByID[entry.id] {
                    if envChanged || prev.payload != entry.payload {
                        toReconfigure.append(entry.id)
                    }
                }
            }
            if !toReconfigure.isEmpty {
                snapshot.reconfigureItems(toReconfigure)
            }

            let hadBottomFollow = parent.scrollState.atBottom
            let appendedAtEnd = !isPrepend && !oldContentIDs.isEmpty && newContentIDs.count > oldContentIDs.count
                && newContentIDs.last != oldContentIDs.last

            if isPrepend {
                collectionView.isPrepending = true
                defer {
                    collectionView.isPrepending = false
                    olderLoadPending = false
                }
                UIView.performWithoutAnimation {
                    dataSource.apply(snapshot, animatingDifferences: false)
                    collectionView.layoutIfNeeded()
                    if let anchor = prependAnchor, let newIP = dataSource.indexPath(for: anchor.id) {
                        collectionView.scrollToItem(at: newIP, at: .top, animated: false)
                        collectionView.layoutIfNeeded()
                        if let attrs = collectionView.layoutAttributesForItem(at: newIP) {
                            let targetY = max(collectionView.minTopOffsetY, attrs.frame.minY - anchor.visualTop)
                            collectionView.setContentOffset(CGPoint(x: 0, y: targetY), animated: false)
                        }
                    }
                }
                updateBottomFlag(collectionView)
                return
            }

            UIView.performWithoutAnimation {
                dataSource.apply(snapshot, animatingDifferences: false)
            }

            if (justLoaded || (!hasDoneInitialBottomPin && loaded)) && !uniqueEntries.isEmpty {
                hasDoneInitialBottomPin = true
                readyForOlderLoad = false
                initialPinDeadline = CACurrentMediaTime() + 0.45
                parent.scrollState.atBottom = true
                if collectionView.bounds.height > 0 {
                    pinToBottomImmediately(collectionView)
                } else {
                    needsInitialPinOnLayout = true
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    self?.readyForOlderLoad = true
                }
            } else if appendedAtEnd && hadBottomFollow {
                scrollToBottom(animated: false)
            }
        }

        func handleFirstValidLayout() {
            guard needsInitialPinOnLayout, let cv = collectionView, cv.bounds.height > 0 else { return }
            needsInitialPinOnLayout = false
            initialPinDeadline = CACurrentMediaTime() + 0.45
            pinToBottomImmediately(cv)
        }

        private func pinToBottomImmediately(_ cv: TimelineUICollectionView) {
            guard !orderedEntries.isEmpty else { return }
            cv.layoutIfNeeded()
            let lastIP = IndexPath(item: orderedEntries.count - 1, section: 0)
            if cv.numberOfSections > 0, lastIP.item < cv.numberOfItems(inSection: 0) {
                cv.scrollToItem(at: lastIP, at: .bottom, animated: false)
                cv.layoutIfNeeded()
            }
            let maxY = cv.maxBottomOffsetY
            if abs(cv.contentOffset.y - maxY) > 1 {
                cv.setContentOffset(CGPoint(x: 0, y: maxY), animated: false)
            }
        }

        func scrollToBottom(animated: Bool) {
            guard let cv = collectionView, !orderedEntries.isEmpty else { return }
            parent.scrollState.atBottom = true
            cv.layoutIfNeeded()
            let maxY = cv.maxBottomOffsetY
            if animated {
                cv.setContentOffset(CGPoint(x: 0, y: maxY), animated: true)
            } else {
                pinToBottomImmediately(cv)
            }
        }

        func scrollToItem(id: String, at position: UICollectionView.ScrollPosition, animated: Bool) {
            guard let cv = collectionView, let ds = dataSource, let ip = ds.indexPath(for: id) else { return }
            initialPinDeadline = 0
            cv.layoutIfNeeded()
            cv.scrollToItem(at: ip, at: position, animated: animated)
        }

        // MARK: - UIScrollViewDelegate

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            // The reader took control: stop initial bottom pinning immediately.
            initialPinDeadline = 0
            readyForOlderLoad = true
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard let cv = collectionView else { return }
            updateBottomFlag(cv)
            checkLoadOlder(cv)
        }

        private func updateBottomFlag(_ cv: TimelineUICollectionView) {
            guard !cv.isPrepending, CACurrentMediaTime() >= initialPinDeadline else { return }
            let distance = cv.maxBottomOffsetY - cv.contentOffset.y
            let nearBottom = distance <= Self.bottomThreshold
            if parent.scrollState.atBottom != nearBottom {
                parent.scrollState.atBottom = nearBottom
            }
        }

        private func checkLoadOlder(_ cv: TimelineUICollectionView) {
            guard readyForOlderLoad,
                  parent.hasMoreHistory,
                  !parent.isLoadingOlder,
                  !olderLoadPending,
                  !cv.isPrepending else { return }
            let offsetFromTop = cv.contentOffset.y - cv.minTopOffsetY
            if offsetFromTop < 220 {
                olderLoadPending = true
                parent.onLoadOlder()
            }
        }

        // MARK: - Keyboard dismiss tap

        @objc func handleTap() {
            guard parent.isKeyboardUp else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                self?.parent.onDismissKeyboard()
            }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            parent.isKeyboardUp
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            true
        }
    }
}

/// Hosts the `TimelineUICollectionView` in a `UIViewController` and registers it as the
/// controller's content scroll view so UIKit navigation bars and iOS 26 Liquid Glass scroll-edge
/// effects track scrolling natively.
final class TimelineCollectionHostController: UIViewController {
    let collectionView: TimelineUICollectionView
    var onFirstValidLayout: (() -> Void)?
    private var notifiedLayout = false

    init(collectionView: TimelineUICollectionView) {
        self.collectionView = collectionView
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used from a nib") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        collectionView.frame = view.bounds
        collectionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(collectionView)
        setContentScrollView(collectionView, for: .all)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if !notifiedLayout, view.bounds.height > 0 {
            notifiedLayout = true
            onFirstValidLayout?()
        }
    }
}

/// `UICollectionView` subclass that keeps the bottom edge locked synchronously during
/// streaming cell growth, composer expansion, and keyboard appearance when `shouldStickToBottom`
/// is true — zero async jitter and zero SwiftUI layout loops.
final class TimelineUICollectionView: UICollectionView {
    var shouldStickToBottom: () -> Bool = { false }
    var isPrepending = false

    private var lastContentHeight: CGFloat = 0
    private var lastBoundsHeight: CGFloat = 0
    private var lastAdjustedBottom: CGFloat = 0

    var minTopOffsetY: CGFloat {
        -adjustedContentInset.top
    }

    var maxBottomOffsetY: CGFloat {
        let visibleHeight = bounds.height - adjustedContentInset.top - adjustedContentInset.bottom
        let scrollable = contentSize.height - visibleHeight
        return max(minTopOffsetY, -adjustedContentInset.top + scrollable)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let contentH = contentSize.height
        let boundsH = bounds.height
        let bottomInset = adjustedContentInset.bottom
        let grew = contentH > lastContentHeight + 0.5
        let viewportShrank = (boundsH < lastBoundsHeight - 0.5) || (bottomInset > lastAdjustedBottom + 0.5)
        lastContentHeight = contentH
        lastBoundsHeight = boundsH
        lastAdjustedBottom = bottomInset

        guard !isPrepending, !isTracking, !isDragging, !isDecelerating, boundsH > 0 else { return }
        if (grew || viewportShrank) && shouldStickToBottom() {
            let target = maxBottomOffsetY
            if target > contentOffset.y + 0.5 {
                contentOffset = CGPoint(x: contentOffset.x, y: target)
            }
        }
    }

    override func adjustedContentInsetDidChange() {
        super.adjustedContentInsetDidChange()
        let bottomInset = adjustedContentInset.bottom
        let grewInset = bottomInset > lastAdjustedBottom + 0.5
        lastAdjustedBottom = bottomInset
        guard grewInset, !isPrepending, !isTracking, !isDragging, !isDecelerating, bounds.height > 0 else { return }
        if shouldStickToBottom() {
            let target = maxBottomOffsetY
            if target > contentOffset.y + 0.5 {
                contentOffset = CGPoint(x: contentOffset.x, y: target)
            }
        }
    }
}
