import UIKit

/// UIApplication has one idle timer. Independent features must not restore
/// their saved value while another feature still holds it awake.
@MainActor
enum ScreenAwake {
    private static var owners = Set<UUID>()
    private static var previous = false

    static func set(_ active: Bool, owner: UUID) {
        if active {
            if owners.isEmpty { previous = UIApplication.shared.isIdleTimerDisabled }
            owners.insert(owner)
            UIApplication.shared.isIdleTimerDisabled = true
        } else if owners.remove(owner) != nil, owners.isEmpty {
            UIApplication.shared.isIdleTimerDisabled = previous
        }
    }
}
