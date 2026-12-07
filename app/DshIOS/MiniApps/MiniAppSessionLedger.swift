import Foundation

/// Native bookkeeping for future Mini App turns. An ID supplied by a page is
/// never proof of ownership; check both this ledger and the live workspace.
struct MiniAppSessionLedger: Codable {
    struct Owner: Codable, Equatable {
        let appID: String
        let workspaceID: String
        let installation: UUID
    }

    private var owners: [String: Owner] = [:]

    @discardableResult
    mutating func recordCreatedSession(_ id: String, appID: String, workspaceID: String, installation: UUID) -> Bool {
        guard !id.isEmpty, !workspaceID.isEmpty, MiniApp.validId(appID), owners[id] == nil else { return false }
        owners[id] = Owner(appID: appID, workspaceID: workspaceID, installation: installation)
        return true
    }

    func permits(_ id: String, appID: String, workspaceID: String, installation: UUID, liveSessions: Set<String>) -> Bool {
        liveSessions.contains(id) && owners[id] == Owner(appID: appID, workspaceID: workspaceID, installation: installation)
    }

    mutating func removeWorkspace(_ workspaceID: String) {
        owners = owners.filter { $0.value.workspaceID != workspaceID }
    }

    mutating func removeInstallation(_ id: UUID) {
        owners = owners.filter { $0.value.installation != id }
    }
}
