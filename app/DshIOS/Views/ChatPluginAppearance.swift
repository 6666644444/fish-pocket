import SwiftUI

/// Colors scoped to one native chat. A nil value uses the chat's existing palette.
struct ChatPluginAppearance {
    let canvas: Color
    let field: Color
    let border: Color
    let accent: Color
    let userBubble: BubbleTint

    init(_ scheme: ColorScheme) {
        if scheme == .dark {
            canvas = Color(red: 0.12, green: 0.105, blue: 0.095)
            field = Color(red: 0.18, green: 0.155, blue: 0.145)
            border = Color(red: 0.34, green: 0.275, blue: 0.24)
            accent = Color(red: 0.95, green: 0.57, blue: 0.42)
            userBubble = BubbleTint(fill: Color(red: 0.25, green: 0.195, blue: 0.17),
                                    text: Color(red: 0.98, green: 0.91, blue: 0.86))
        } else {
            canvas = Color(red: 0.985, green: 0.96, blue: 0.925)
            field = Color(red: 1, green: 0.985, blue: 0.955)
            border = Color(red: 0.86, green: 0.77, blue: 0.70)
            accent = Color(red: 0.61, green: 0.31, blue: 0.22)
            userBubble = BubbleTint(fill: Color(red: 0.94, green: 0.865, blue: 0.80),
                                    text: Color(red: 0.24, green: 0.17, blue: 0.145))
        }
    }
}

extension EnvironmentValues {
    @Entry var chatPluginAppearance: ChatPluginAppearance?
}
