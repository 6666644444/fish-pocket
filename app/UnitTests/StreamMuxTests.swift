import Foundation
import Network

/// A real loopback WebSocket. Control exactly when the server answers an open or a ping.
@main
enum StreamMuxTests {
    static func receive(_ socket: NWConnection) async -> JSON {
        await withCheckedContinuation { reply in
            socket.receiveMessage { data, context, _, error in
                precondition(error == nil)
                let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
                if meta?.opcode == .ping {
                    send(socket, data ?? Data(), .pong)
                    reply.resume(returning: ["type": "ping"])
                } else {
                    reply.resume(returning: try! JSON.parse(data!))
                }
            }
        }
    }

    static func send(_ socket: NWConnection, _ frame: JSON, line: Int = #line) {
        send(socket, try! JSONEncoder().encode(frame), .text, line: line)
    }

    static func send(_ socket: NWConnection, _ data: Data?, _ opcode: NWProtocolWebSocket.Opcode, line: Int = #line) {
        let meta = NWProtocolWebSocket.Metadata(opcode: opcode)
        let context = NWConnection.ContentContext(identifier: "test", metadata: [meta])
        socket.send(content: data, contentContext: context,
                    isComplete: true, completion: .contentProcessed { error in
                        if let error { fatalError("loopback send at line \(line) failed: \(error)") }
                    })
    }

    static func expectTimeout(_ stream: AsyncThrowingStream<JSON, Error>) async throws {
        do {
            for try await _ in stream { fatalError("unexpected message") }
            fatalError("expected a timeout")
        } catch let error as URLError where error.code == .timedOut {}
    }

    /// The stream ends one way or another once its socket is gone.
    static func expectEnd(_ iterator: AsyncThrowingStream<JSON, Error>.Iterator) async throws {
        var iterator = iterator
        do { while try await iterator.next() != nil {} } catch {}
    }

    static func main() async throws {
        Task.detached {
            try? await Task.sleep(for: .seconds(25))
            fatalError("StreamMuxTests: stuck waiting for a socket or frame")
        }
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        let options = NWProtocolWebSocket.Options()
        options.autoReplyPing = false
        params.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
        let listener = try NWListener(using: params)
        defer { listener.cancel() }
        let (connections, incoming) = AsyncStream<NWConnection>.makeStream()
        let queue = DispatchQueue(label: "StreamMuxTests")
        listener.newConnectionHandler = { socket in
            socket.start(queue: queue)
            incoming.yield(socket)
        }
        listener.start(queue: queue)
        while (listener.port?.rawValue ?? 0) == 0 { try await Task.sleep(for: .milliseconds(10)) }
        let url = URL(string: "http://127.0.0.1:\(listener.port!.rawValue)")!
        let mux = StreamMux(client: EngineClient(launchURL: url), quiet: .milliseconds(800), limit: .milliseconds(2500))
        var sockets = connections.makeAsyncIterator()

        // All followers share one connection. A socket gone quiet ends them all, the events
        // stream included, even after other subscriptions had received messages.
        let events = mux.open("$events", [:])
        let workspace = mux.open("workspace/follow", [:])
        let first = await sockets.next()!
        let opens = [await receive(first), await receive(first)]
        let other = opens.first { $0["endpoint"].string == "workspace/follow" }!
        send(first, ["type": "item", "streamId": other["streamId"], "value": ["type": "baseline"]])
        var work = workspace.makeAsyncIterator()
        let baseline = try await work.next()
        precondition(baseline?["type"].string == "baseline")
        try await expectTimeout(events)
        try await expectTimeout(workspace)
        first.cancel()

        // The absolute limit also applies when it is shorter than the idle window.
        let bounded = StreamMux(client: EngineClient(launchURL: url), quiet: .seconds(6), limit: .milliseconds(800))
        let started = ContinuousClock.now
        let blocked = bounded.open("$events", [:])
        let silent = await sockets.next()!
        _ = await receive(silent)
        try await expectTimeout(blocked)
        precondition(ContinuousClock.now - started < .seconds(4), "absolute deadline ignored")
        silent.cancel()

        // A busy engine: ready comes past the quiet limit, but the socket kept talking all along.
        // Nothing is dropped.
        let busyEvents = mux.open("$events", [:])
        let busyWork = mux.open("workspace/follow", [:])
        let busy = await sockets.next()!
        let busyOpens = [await receive(busy), await receive(busy)]
        let busyEventsId = busyOpens.first { $0["endpoint"].string == "$events" }!["streamId"]
        let busyWorkId = busyOpens.first { $0["endpoint"].string == "workspace/follow" }!["streamId"]
        var updates = busyWork.makeAsyncIterator()
        for _ in 0..<6 {
            try await Task.sleep(for: .milliseconds(200))
            send(busy, ["type": "item", "streamId": busyWorkId, "value": ["type": "update"]])
            let update = try await updates.next()
            precondition(update?["type"].string == "update")
        }
        send(busy, ["type": "item", "streamId": busyEventsId, "value": ["type": "ready"]])
        var busyIterator = busyEvents.makeAsyncIterator()
        let lateReady = try await busyIterator.next()
        precondition(lateReady?["type"].string == "ready")
        busy.cancel()
        try await expectEnd(busyIterator)
        try await expectEnd(updates)

        // Talking but never answering: the check still gives up at the limit.
        let began = ContinuousClock.now
        let mute = mux.open("$events", [:])
        let muteWork = mux.open("workspace/follow", [:])
        let chatty = await sockets.next()!
        let chattyOpens = [await receive(chatty), await receive(chatty)]
        let chattyWorkId = chattyOpens.first { $0["endpoint"].string == "workspace/follow" }!["streamId"]
        // Schedule against one clock. Never leave an unstructured writer asleep
        // when the absolute timeout closes the transport. Confirm every delivery.
        var noise = muteWork.makeAsyncIterator()
        for step in 1...9 {
            try await Task.sleep(until: began + .milliseconds(220 * step), clock: .continuous)
            send(chatty, ["type": "item", "streamId": chattyWorkId, "value": ["type": "update"]])
            let item = try await noise.next()
            precondition(item?["type"].string == "update")
        }
        try await expectTimeout(mute)
        precondition(ContinuousClock.now - began >= .milliseconds(2400), "gave up before the limit")
        try await expectTimeout(muteWork)
        chatty.cancel()

        // A healthy foreground ping and the old ready deadline both leave the new stream up.
        let next = mux.open("$events", [:])
        let second = await sockets.next()!
        let id = await receive(second)["streamId"]
        send(second, ["type": "item", "streamId": id, "value": ["type": "ready"]])
        var iterator = next.makeAsyncIterator()
        let ready = try await iterator.next()
        precondition(ready?["type"].string == "ready")
        mux.checkConnection()
        let ping = await receive(second)
        precondition(ping["type"].string == "ping")
        try await Task.sleep(for: .seconds(1))
        send(second, ["type": "item", "streamId": id, "value": ["type": "emit"]])
        let event = try await iterator.next()
        precondition(event?["type"].string == "emit")

        // A pong late past the quiet limit, from an engine that kept sending: still alive.
        mux.checkConnection()
        for _ in 0..<5 {
            try await Task.sleep(for: .milliseconds(200))
            send(second, ["type": "item", "streamId": id, "value": ["type": "emit"]])
            let emitted = try await iterator.next()
            precondition(emitted?["type"].string == "emit")
        }
        let latePing = await receive(second)
        precondition(latePing["type"].string == "ping")
        try await Task.sleep(for: .seconds(1))
        send(second, ["type": "item", "streamId": id, "value": ["type": "emit"]])
        let afterPong = try await iterator.next()
        precondition(afterPong?["type"].string == "emit")

        // A silent socket after suspension: the consumer gets to retry on a fresh socket.
        mux.checkConnection()
        try await expectTimeout(next)
        second.cancel()
        let last = mux.open("$events", [:])
        let third = await sockets.next()!
        let lastId = await receive(third)["streamId"]
        send(third, ["type": "end", "streamId": lastId])
        for try await _ in last { fatalError("unexpected event") }
        third.cancel()
        print("StreamMux: quiet socket, busy engine, limit, healthy and late ping, missed pong and reconnection passed")
    }
}
