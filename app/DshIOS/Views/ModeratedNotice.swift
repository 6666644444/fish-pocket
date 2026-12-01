import SwiftUI

/// In place of a message the Fish Pocket service refused under its content safety review: the
/// message is not shown, only that it was hidden. `name` is the Bot whose answer was a refusal,
/// in a group chat; nil for the user's own message.
struct ModeratedNotice: View {
    var name: String?

    var body: some View {
        Label {
            if let name {
                Text("\(name)没有回复：内容未通过安全审核")
            } else {
                Text("你的消息未通过内容安全审核，已隐藏")
            }
        } icon: {
            Image(systemName: "eye.slash")
        }
        .font(.footnote)
        .foregroundStyle(Palette.secondary)
        .frame(maxWidth: .infinity, alignment: name == nil ? .trailing : .leading)
        .accessibilityElement(children: .combine)
    }
}
