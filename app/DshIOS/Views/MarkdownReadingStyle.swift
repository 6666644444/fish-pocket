import SwiftUI
import UIKit

/// Geometry for a reply, shared by TextKit, non-text blocks and the image exporter.
/// Use the row's SwiftUI environment, which can differ from the application's global
/// content size. Keep native line boxes so emoji, CJK fallback fonts and math can grow.
struct MarkdownReadingStyle: Equatable {
    let category: UIContentSizeCategory
    let boldText: Bool

    init(dynamicTypeSize: DynamicTypeSize? = nil, boldText: Bool = false) {
        if let dynamicTypeSize {
            if dynamicTypeSize == .xSmall { category = .extraSmall }
            else if dynamicTypeSize == .small { category = .small }
            else if dynamicTypeSize == .medium { category = .medium }
            else if dynamicTypeSize == .large { category = .large }
            else if dynamicTypeSize == .xLarge { category = .extraLarge }
            else if dynamicTypeSize == .xxLarge { category = .extraExtraLarge }
            else if dynamicTypeSize == .xxxLarge { category = .extraExtraExtraLarge }
            else if dynamicTypeSize == .accessibility1 { category = .accessibilityMedium }
            else if dynamicTypeSize == .accessibility2 { category = .accessibilityLarge }
            else if dynamicTypeSize == .accessibility3 { category = .accessibilityExtraLarge }
            else if dynamicTypeSize == .accessibility4 { category = .accessibilityExtraExtraLarge }
            else if dynamicTypeSize == .accessibility5 { category = .accessibilityExtraExtraExtraLarge }
            else { category = .unspecified }
        } else {
            category = .unspecified
        }
        self.boldText = boldText
    }

    private var traits: UITraitCollection? {
        category == .unspecified ? nil : UITraitCollection(preferredContentSizeCategory: category)
    }

    func preferred(_ style: UIFont.TextStyle) -> UIFont {
        UIFont.preferredFont(forTextStyle: style, compatibleWith: traits)
    }

    var body: UIFont {
        let font = preferred(.body)
        return boldText ? .systemFont(ofSize: font.pointSize, weight: .medium) : font
    }

    /// Title styles grow more slowly than body text at accessibility sizes. Preserve
    /// the hierarchy there without reducing body text or limiting its maximum size.
    func heading(_ level: Int) -> UIFont {
        let base = body.pointSize
        let size: CGFloat
        switch level {
        case 1: size = max(base + 4, preferred(.title2).pointSize + 2)
        case 2: size = max(base + 3, preferred(.title3).pointSize + 1)
        case 3: size = max(base + 1, preferred(.headline).pointSize + 1)
        default: size = base
        }
        return .systemFont(ofSize: size, weight: boldText || level == 1 ? .bold : .semibold)
    }

    func inlineFont(_ base: UIFont, bold: Bool, italic: Bool, code: Bool) -> UIFont {
        let font: UIFont
        if code {
            font = .monospacedSystemFont(
                ofSize: max(preferred(.subheadline).pointSize, (base.pointSize * 0.89).rounded()),
                weight: bold || boldText ? .semibold : .regular
            )
        } else if bold {
            font = .systemFont(ofSize: base.pointSize, weight: boldText || base.fontDescriptor.symbolicTraits.contains(.traitBold) ? .bold : .semibold)
        } else {
            font = base
        }
        guard italic, let descriptor = font.fontDescriptor.withSymbolicTraits(
            font.fontDescriptor.symbolicTraits.union(.traitItalic)
        ) else { return font }
        return UIFont(descriptor: descriptor, size: font.pointSize)
    }

    /// Whitespace grows more slowly than glyphs at the largest sizes so it doesn't
    /// push the second line or an indented answer off a narrow phone.
    private var scale: CGFloat { min(1.55, max(0.85, body.pointSize / 17)) }
    func space(_ points: CGFloat) -> CGFloat { (points * scale * 2).rounded() / 2 }
    var lineSpacing: CGFloat { min(5 * 1.55, space(5)) }
    var headingLineSpacing: CGFloat { space(2) }
    var quoteInset: CGFloat { space(15) }
    var codeLineSpacing: CGFloat { space(3) }
    var tableLineSpacing: CGFloat { space(3) }
    var tableCellWidth: CGFloat { min(360, max(160, preferred(.callout).pointSize * 12)) }
    var tableCellPadding: CGFloat { space(9) }

    /// One boundary, one gap. A heading belongs to what follows it. A rule needs
    /// breathing room on both sides. Nothing adds a margin at the start or end.
    func gap(from previous: MarkdownBlock?, to block: MarkdownBlock) -> CGFloat {
        guard let previous else { return 0 }
        switch (previous, block) {
        case (.rule, _), (_, .rule): return space(19)
        case (.heading, .heading): return space(10)
        case (_, .heading(let level, _)): return space(level <= 2 ? 22 : 17)
        case (.heading(let level, _), _): return space(level <= 2 ? 9 : 7)
        case (.paragraph, .list): return space(8)
        case (.list, .paragraph): return space(13)
        case (.paragraph, .image), (.image, .paragraph): return space(9)
        case (.table, _), (_, .table), (.code, _), (_, .code): return space(15)
        default: return space(12)
        }
    }

    struct Marker {
        let text: String
        let leading: CGFloat
        let content: CGFloat
        let gapBefore: CGFloat
    }

    var markerFont: UIFont {
        .monospacedDigitSystemFont(ofSize: body.pointSize, weight: boldText ? .semibold : .regular)
    }

    /// A list can mix numbered, bulleted and task items. The number on each parsed
    /// item is authoritative. Tab stops line up wrapped text, including 9. -> 10.
    func markers(for items: [MarkdownBlock.Item]) -> [Marker] {
        let font = markerFont
        let depthLimit = category.isAccessibilityCategory ? 3 : 5
        let step = min(18, space(16))
        let spacing = space(6)
        var measured: [String: CGFloat] = [:]
        var widths = [CGFloat](repeating: space(10), count: depthLimit + 1)
        let entries = items.map { item -> (text: String, width: CGFloat, depth: Int) in
            let depth = min(depthLimit, max(0, item.indent))
            let text = item.checked.map { $0 ? "☑︎" : "☐" }
                ?? item.number.map { "\($0)." }
                ?? ["•", "◦", "▪︎"][depth % 3]
            let width = measured[text] ?? ceil((text as NSString).size(withAttributes: [.font: font]).width)
            measured[text] = width
            // Preserve room for text even with a malformed, very long sequence number.
            widths[depth] = max(widths[depth], min(width, 72))
            return (text, width, depth)
        }
        // A narrower child marker must not consume the indentation step
        // after a wide parent number. Share the widest ancestor column.
        for depth in 1...depthLimit {
            widths[depth] = max(widths[depth], widths[depth - 1])
        }
        return entries.enumerated().map { index, entry in
            let inset = CGFloat(entry.depth) * step
            let width = widths[entry.depth]
            let gap: CGFloat
            if index == 0 { gap = 0 }
            else if entries[index - 1].depth < entry.depth { gap = space(4) }
            else if entries[index - 1].depth > entry.depth { gap = space(8) }
            else { gap = space(entry.depth == 0 ? 6 : 4) }
            return Marker(text: entry.text, leading: inset + max(0, width - entry.width),
                          content: inset + width + spacing, gapBefore: gap)
        }
    }
}
