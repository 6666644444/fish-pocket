import SwiftUI
import UIKit

/// Links can come from untrusted replies. A local symbol has stable geometry
/// and never announces to a site that a conversation was opened or restored.
@MainActor
final class LinkIcons {
    static let shared = LinkIcons()

    private let globe = UIImage(systemName: "globe")?.withTintColor(.link, renderingMode: .alwaysOriginal)

    func tile(for url: URL) -> UIImage? {
        guard url.scheme == "https" || url.scheme == "http" else { return nil }
        return globe
    }

    func mark(for url: URL, size: CGFloat) -> Text? {
        guard url.scheme == "https" || url.scheme == "http" else { return nil }
        return Text(Image(systemName: "globe")).font(.system(size: size * 0.85)).foregroundColor(Palette.link)
            + Text(verbatim: "\u{2009}")
    }
}
