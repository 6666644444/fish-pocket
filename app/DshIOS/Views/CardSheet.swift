import SwiftUI
import UIKit

extension View {
    /// `.sheet(item:)` for a card (`PinnedActionsSheet`): as tall as its content on every device.
    /// An item `isCard` turns down (a detail sharing the one sheet with the cards) goes up as an
    /// ordinary sheet.
    ///
    /// iPadOS 17 shows a SwiftUI sheet in a regular-width window as a page sheet, which takes no
    /// notice of its detents: a card of a few lines stood as tall as the screen, empty under its
    /// words, and a page sheet cannot be resized once it is up. There the card goes up through
    /// UIKit as a form sheet, which keeps to the height the card asks for; iPadOS 18 sizes the
    /// SwiftUI sheet to its detent by itself.
    func cardSheet<Item: Identifiable, Content: View>(item: Binding<Item?>, isCard: @escaping (Item) -> Bool = { _ in true }, @ViewBuilder content: @escaping (Item) -> Content) -> some View {
        modifier(CardSheetModifier(item: item, isCard: isCard, card: content))
    }
}

/// How tall a card is, and whether what is behind it stays usable: what the form sheet of
/// `cardSheet` takes from the card's own presentation settings.
struct CardSheetSize: Equatable {
    var height: CGFloat = 320
    var behindUsable = true
}

/// Where a card that UIKit presents (`cardSheet` on iPadOS 17) reports its size. One for each
/// presentation: a closure of its own in the environment would change it with every update.
final class CardSheetSizing {
    let report: (CardSheetSize) -> Void
    init(_ report: @escaping (CardSheetSize) -> Void) { self.report = report }
}

extension EnvironmentValues {
    @Entry var cardSheetSizing: CardSheetSizing?
}

@MainActor
private enum CardSheet {
    static var throughUIKit: Bool {
        if #available(iOS 18, *) { return false }
        return UIDevice.current.userInterfaceIdiom == .pad
    }
}

private struct CardSheetModifier<Item: Identifiable, Card: View>: ViewModifier {
    @Binding var item: Item?
    let isCard: (Item) -> Bool
    let card: (Item) -> Card
    /// A card from UIKit is up or still on its way down: an ordinary sheet waits for it, as
    /// UIKit presents only one at a time.
    @State private var cardUp = false
    @Environment(AppModel.self) private var app: AppModel?

    func body(content: Content) -> some View {
        if CardSheet.throughUIKit {
            content
                .sheet(item: Binding(
                    get: { cardUp ? nil : item.flatMap { isCard($0) ? nil : $0 } },
                    // Only a detail pulled down clears the slot: one hidden for a card that took its place does not.
                    set: { if $0 == nil, let shown = item, !isCard(shown) { item = nil } }
                ), content: card)
                .background(CardPresenter(
                    item: item.flatMap { isCard($0) ? $0 : nil },
                    card: card,
                    app: app,
                    up: { cardUp = $0 },
                    dismissed: { id in if item?.id == id { item = nil } }
                ))
        } else {
            content.modifier(CardSlot(item: $item, card: card))
        }
    }
}

/// SwiftUI's own sheet, with the sheet of one item down before that of the next goes up.
///
/// Handed a new item while the last one's sheet is up, SwiftUI takes that sheet down and puts
/// the next one up itself. On iPadOS 26 a card that came back that way (a question that gave way
/// to an approval, the approval answered) came up without its presentation settings: it dimmed
/// the page and stood at a form sheet's height, empty under its words, until its content next
/// changed. A sheet going up from nothing has them.
private struct CardSlot<Item: Identifiable, Card: View>: ViewModifier {
    @Binding var item: Item?
    let card: (Item) -> Card
    /// The item the sheet is for: a new one waits for the sheet of the last to be down.
    @State private var slot: Item.ID?
    /// The sheet of `slot` has come up, and is not down yet.
    @State private var up = false

    func body(content: Content) -> some View {
        content
            .sheet(item: Binding(
                get: { item.flatMap { $0.id == slot ? $0 : nil } },
                // Pulled down by hand: one taken down for the next item does not clear it.
                set: { if $0 == nil, let shown = item, shown.id == slot { item = nil } }
            ), onDismiss: {
                up = false
                slot = item?.id
            }) { shown in
                card(shown).onAppear { up = true }
            }
            .onChange(of: item?.id, initial: true) { _, id in
                // Nothing up to take down first (or never got up): straight to the new one.
                if !up || id == nil { slot = id }
            }
    }
}

/// Presents the card as a form sheet from the layer of the app this view is on, as SwiftUI
/// would present its sheet, and takes it down when the item goes or the view does.
private struct CardPresenter<Item: Identifiable, Card: View>: UIViewControllerRepresentable {
    let item: Item?
    let card: (Item) -> Card
    let app: AppModel?
    /// The card is up, or on its way down.
    let up: (Bool) -> Void
    /// Pulled down, or closed with a tap beside it.
    let dismissed: (Item.ID) -> Void

    func makeCoordinator() -> CardPresentation<Item, Card> { CardPresentation() }

    func makeUIViewController(context: Context) -> UIViewController {
        let anchor = UIViewController()
        anchor.view.isUserInteractionEnabled = false
        return anchor
    }

    func updateUIViewController(_ anchor: UIViewController, context: Context) {
        context.coordinator.anchor = anchor
        context.coordinator.update(self, environment: context.environment)
    }

    static func dismantleUIViewController(_ anchor: UIViewController, coordinator: CardPresentation<Item, Card>) {
        coordinator.leave()
    }
}

private let cardDetent = UISheetPresentationController.Detent.Identifier("card")

@MainActor
private final class CardPresentation<Item: Identifiable, Card: View>: NSObject, UIAdaptivePresentationControllerDelegate {
    weak var anchor: UIViewController?
    private var presenter: CardPresenter<Item, Card>?
    private var environment = EnvironmentValues()
    private var host: UIHostingController<CardRoot<Card>>?
    private var shown: Item.ID?
    private var size = CardSheetSize()
    /// Being taken down: the next card goes up once it is.
    private var closing = false
    private var retrying = false
    private var reportedUp = false
    private lazy var sizing = CardSheetSizing { [weak self] in self?.resize($0) }

    func update(_ presenter: CardPresenter<Item, Card>, environment: EnvironmentValues) {
        self.presenter = presenter
        self.environment = environment
        settle()
    }

    /// The view that presented it is gone: so is the card, as a SwiftUI sheet would be.
    func leave() {
        presenter = nil
        if let host, !closing { host.presentingViewController?.dismiss(animated: true) }
        host = nil
        shown = nil
    }

    private func settle() {
        defer { reportUp() }
        // Taken down along with the page under it.
        if let host, !closing, !host.isBeingPresented, host.presentingViewController == nil {
            self.host = nil
            shown = nil
        }
        if let host {
            guard !closing else { return }
            if let item = presenter?.item, item.id == shown {
                host.rootView = root(item)
            } else if host.isBeingPresented {
                retry()
            } else {
                close(host)
            }
        } else if let item = presenter?.item {
            present(item)
        }
    }

    private func present(_ item: Item) {
        // Not on screen yet, or another sheet is over this layer (a sheet on its way down, or one
        // opened from elsewhere): the card waits for it, as a second SwiftUI sheet would.
        guard let layer = layer(), layer.presentedViewController == nil else { return retry() }
        size = CardSheetSize()
        let host = UIHostingController(rootView: root(item))
        host.modalPresentationStyle = .formSheet
        // From the asset catalogue: `UIColor(Palette.background)` is resolved once on iOS 17 and
        // stays light (or dark) when the appearance changes under the card.
        host.view.backgroundColor = UIColor(named: "Background")
        host.preferredContentSize = CGSize(width: 0, height: size.height)
        host.presentationController?.delegate = self
        if let sheet = host.sheetPresentationController {
            // In a compact width (Split View, Slide Over) the form sheet is a bottom sheet as on iPhone.
            sheet.detents = [.custom(identifier: cardDetent) { [weak self] context in
                min(self?.size.height ?? 0, context.maximumDetentValue)
            }]
            sheet.prefersGrabberVisible = true
            sheet.preferredCornerRadius = 36
            undim(sheet)
        }
        self.host = host
        shown = item.id
        layer.present(host, animated: true)
    }

    private func close(_ host: UIHostingController<CardRoot<Card>>) {
        guard let presenting = host.presentingViewController else {
            self.host = nil
            shown = nil
            return settle()
        }
        closing = true
        presenting.dismiss(animated: true) { [weak self] in
            guard let self, self.host === host else { return }
            self.host = nil
            self.shown = nil
            self.closing = false
            self.settle()
        }
    }

    private func retry() {
        guard !retrying else { return }
        retrying = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self else { return }
            self.retrying = false
            self.settle()
        }
    }

    /// The top of the presentation layer the anchor is on: the window's root, or the sheet or
    /// full-screen page it sits in.
    private func layer() -> UIViewController? {
        guard let anchor, let window = anchor.viewIfLoaded?.window, var layer = window.rootViewController else { return nil }
        while let next = layer.presentedViewController, anchor.view.isDescendant(of: next.view) { layer = next }
        return layer
    }

    private func root(_ item: Item) -> CardRoot<Card> {
        CardRoot(card: presenter?.card(item), app: presenter?.app, environment: environment, sizing: sizing)
    }

    private func resize(_ size: CardSheetSize) {
        guard size != self.size, let host else { return }
        self.size = size
        host.preferredContentSize = CGSize(width: 0, height: size.height)
        if let sheet = host.sheetPresentationController {
            sheet.animateChanges {
                undim(sheet)
                sheet.invalidateDetents()
            }
        }
    }

    /// The page behind stays usable, as SwiftUI leaves it behind a card on other systems: the
    /// form sheet in the middle of a regular width as well as the bottom sheet of a compact one.
    private func undim(_ sheet: UISheetPresentationController) {
        sheet.largestUndimmedDetentIdentifier = size.behindUsable ? cardDetent : nil
    }

    private func reportUp() {
        let up = host != nil
        guard up != reportedUp, let report = presenter?.up else { return }
        reportedUp = up
        // Not during the update that called this.
        DispatchQueue.main.async { report(up) }
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        guard let host, presentationController.presentedViewController === host, let shown else { return }
        self.host = nil
        self.shown = nil
        presenter?.dismissed(shown)
        reportUp()
    }
}

/// The card UIKit presents, with what it reads from the page behind: a SwiftUI sheet inherits
/// that page's environment, a view UIKit presents starts from nothing. A card that comes to read
/// another value of its environment adds it here.
private struct CardRoot<Card: View>: View {
    let card: Card?
    let app: AppModel?
    let environment: EnvironmentValues
    let sizing: CardSheetSizing

    var body: some View {
        card
            .environment(\.cardSheetSizing, sizing)
            .environment(app)
            .environment(\.sessionModel, environment.sessionModel)
            .environment(\.fileLinkScope, environment.fileLinkScope)
            .environment(\.fileMentions, environment.fileMentions)
            .environment(\.browserLinks, environment.browserLinks)
            .environment(\.browserPreviewRoom, environment.browserPreviewRoom)
            .environment(\.systemLists, environment.systemLists)
            .environment(\.openURL, environment.openURL)
    }
}
