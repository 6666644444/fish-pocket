import Foundation
import Observation

/// Grants are private to Firefly and to a single opened publication. A newly
/// published app must be reviewed again before using a protected capability.
@MainActor @Observable
final class MiniAppMediaGrants {
    enum Capability: String, CaseIterable, Identifiable {
        case camera, microphone, location, locationPrecise, calendar, photos
        var id: Self { self }
    }

    private let declarations: [Capability: MiniAppServer.PermissionDeclaration]
    private var allowed = Set<Capability>()
    var hasGrantedAccess: Bool { !allowed.isEmpty }

    init(app: MiniApp) {
        declarations = Dictionary(uniqueKeysWithValues: Capability.allCases.compactMap { capability in
            MiniAppServer.permissionDeclaration(capability.rawValue, in: app.folder).map { (capability, $0) }
        })
    }

    func declaration(_ capability: Capability) -> MiniAppServer.PermissionDeclaration? {
        guard let declaration = declarations[capability], declaration.isCurrent() else { return nil }
        return declaration
    }

    func isAllowed(_ capability: Capability) -> Bool {
        allowed.contains(capability) && declaration(capability) != nil
    }

    @discardableResult
    func allow(_ capability: Capability, reviewed: MiniAppServer.PermissionDeclaration) -> Bool {
        guard declaration(capability) == reviewed else { return false }
        allowed.insert(capability)
        return true
    }

    func revokeAll() { allowed.removeAll() }

    func permits(_ requested: Set<Capability>) -> Bool {
        !requested.isEmpty && requested.allSatisfy { isAllowed($0) }
    }
}
