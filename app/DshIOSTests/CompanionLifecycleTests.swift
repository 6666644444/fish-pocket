import XCTest
@testable import DshIOS

final class CompanionLifecycleTests: XCTestCase {
    @MainActor
    func testSendsPreconnectionStateAndResendsItToReplacementEngine() async {
        let sync = CompanionLifecycleSync()
        var first: [String] = []
        var replacement: [String] = []
        sync.scenePhaseChanged(to: .background)
        sync.engineConnected { first.append($0) }
        await sync.synchronization?.value
        sync.scenePhaseChanged(to: .background)
        XCTAssertNil(sync.synchronization)
        sync.engineConnected { replacement.append($0) }
        await sync.synchronization?.value
        XCTAssertEqual(first, ["background"])
        XCTAssertEqual(replacement, ["background"])
    }

    @MainActor
    func testCoalescesUpdatesWhileARequestIsInFlight() async {
        let sync = CompanionLifecycleSync()
        var sent: [String] = []
        sync.engineConnected { state in
            sent.append(state)
            if state == "foreground" {
                await Task.yield()
                sync.scenePhaseChanged(to: .background)
                sync.scenePhaseChanged(to: .inactive)
            }
        }
        await sync.synchronization?.value
        XCTAssertEqual(sent, ["foreground", "background"])
    }

    @MainActor
    func testAnUnacknowledgedStateIsNotRememberedAsDelivered() async {
        struct Disconnected: Error {}
        let sync = CompanionLifecycleSync()
        var attempts = 0
        sync.engineConnected { _ in
            attempts += 1
            if attempts == 1 { throw Disconnected() }
        }
        await sync.synchronization?.value
        sync.scenePhaseChanged(to: .active)
        await sync.synchronization?.value
        sync.scenePhaseChanged(to: .active)
        XCTAssertNil(sync.synchronization)
        XCTAssertEqual(attempts, 2)
    }
}
