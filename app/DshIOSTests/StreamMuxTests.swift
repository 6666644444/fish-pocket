import XCTest
@testable import DshIOS

final class StreamMuxTests: XCTestCase {
    func testListenerCheckOnlyAfterRepeatedRefusals() {
        let refused = URLError(.cannotConnectToHost)
        XCTAssertFalse(NodeEngine.needsListenerCheck(refused, failures: 2))
        XCTAssertTrue(NodeEngine.needsListenerCheck(refused, failures: 3))
        XCTAssertFalse(NodeEngine.needsListenerCheck(refused, failures: 4))
        XCTAssertTrue(NodeEngine.needsListenerCheck(NSError(domain: NSPOSIXErrorDomain, code: Int(ECONNREFUSED)), failures: 7))
        XCTAssertFalse(NodeEngine.needsListenerCheck(URLError(.timedOut), failures: 7))
        XCTAssertFalse(NodeEngine.needsListenerCheck(URLError(.cancelled), failures: 3))
    }

    private actor Wire {
        var frames: [JSON] = []
        var connections = 0
        private var hold = true
        private var opening: CheckedContinuation<Void, Never>?

        func connect() { connections += 1 }

        func send(_ frame: JSON, open: XCTestExpectation, next: XCTestExpectation) async {
            frames.append(frame)
            if frame["type"].string == "open" {
                open.fulfill()
                if hold { await withCheckedContinuation { opening = $0 } }
            } else {
                next.fulfill()
            }
        }

        func releaseOpen() {
            hold = false
            opening?.resume()
            opening = nil
        }
    }

    func testCancellationFinishesLocallyAndIsSentAfterOpenOnSameConnection() async throws {
        let wire = Wire()
        let open = expectation(description: "open started")
        let cancel = expectation(description: "cancel sent")
        let mux = StreamMux {
            await wire.connect()
            return { await wire.send($0, open: open, next: cancel) }
        }
        let stream = mux.openScoped("session/follow", [:])
        await fulfillment(of: [open], timeout: 2)
        stream.cancel()
        stream.cancel()
        let framesBeforeRelease = await wire.frames
        XCTAssertEqual(framesBeforeRelease.map { $0["type"].string }, ["open"])
        let waitForEnd = expectation(description: "reader finished before remote open completes")
        let reader = Task {
            var iterator = stream.items.makeAsyncIterator()
            let item = try await iterator.next()
            if item == nil { waitForEnd.fulfill() }
        }
        await fulfillment(of: [waitForEnd], timeout: 2)
        reader.cancel()
        await wire.releaseOpen()
        await fulfillment(of: [cancel], timeout: 2)
        let frames = await wire.frames
        let connections = await wire.connections
        XCTAssertEqual(connections, 1)
        XCTAssertEqual(frames.map { $0["type"].string }, ["open", "cancel"])
        XCTAssertEqual(frames.first?["streamId"], frames.last?["streamId"])
    }

    func testDuplexInputWaitsForOpenAndRejectsInputAfterCancellation() async throws {
        let wire = Wire()
        let open = expectation(description: "open started")
        let rest = expectation(description: "item and cancel sent")
        rest.expectedFulfillmentCount = 2
        let mux = StreamMux {
            await wire.connect()
            return { await wire.send($0, open: open, next: rest) }
        }
        let stream = mux.openDuplex("terminal/attach", [:])
        let input = Task { try await stream.send("first") }
        await fulfillment(of: [open], timeout: 2)
        let beforeRelease = await wire.frames
        XCTAssertEqual(beforeRelease.map { $0["type"].string }, ["open"])
        await wire.releaseOpen()
        try await input.value
        stream.cancel()
        await fulfillment(of: [rest], timeout: 2)
        do {
            try await stream.send("late")
            XCTFail("Input after local cancellation reached the transport")
        } catch is CancellationError {}
        let frames = await wire.frames
        let connections = await wire.connections
        XCTAssertEqual(connections, 1)
        XCTAssertEqual(frames.map { $0["type"].string }, ["open", "item", "cancel"])
        XCTAssertEqual(frames[1]["value"], "first")
        XCTAssertEqual(Set(frames.map { $0["streamId"] }).count, 1)
    }
}
