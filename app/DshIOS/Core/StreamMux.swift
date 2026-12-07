import Foundation

/// The engine's streaming endpoints (`session/follow`, `workspace/follow`, …)
/// share one WebSocket at `/api/remote.mux`. Each logical stream is opened
/// with `{type:"open", streamId, endpoint, payload:{args}}`; the engine
/// answers with `item` frames and finishes with `end` or `error`; the client
/// may `cancel`. One socket per connection, reopened on demand.
final class StreamMux: NSObject, @unchecked Sendable, URLSessionWebSocketDelegate {
    typealias FrameSender = @Sendable (JSON) async throws -> Void
    private let client: EngineClient?
    private let connectFrames: (@Sendable () async throws -> FrameSender)?
    private var task: URLSessionWebSocketTask?
    private var opened = false
    private typealias SocketWaiter = CheckedContinuation<URLSessionWebSocketTask, Error>
    private var waiters: [SocketWaiter] = []
    private var streams: [String: AsyncThrowingStream<JSON, Error>.Continuation] = [:]
    private let lock = NSLock()

    init(client: EngineClient) {
        self.client = client
        self.connectFrames = nil
    }

    /// Allows controlled transport timing in regression tests.
    init(connectFrames: @escaping @Sendable () async throws -> FrameSender) {
        self.client = nil
        self.connectFrames = connectFrames
    }

    /// Open one logical stream; the sequence ends with the engine's `end`, throws its `error`,
    /// and cancels on task cancellation. Use `openScoped` for early exits.
    func open(_ endpoint: String, _ args: JSON) -> AsyncThrowingStream<JSON, Error> {
        openDuplex(endpoint, args).items
    }

    /// For readers that stop after a matching item, rather than waiting for `end`.
    func openScoped(_ endpoint: String, _ args: JSON) -> (items: AsyncThrowingStream<JSON, Error>, cancel: @Sendable () -> Void) {
        let stream = startStream(endpoint, args)
        return (stream.items, stream.cancel)
    }

    /// A stream that also carries the client's items up (e.g. terminal input):
    /// `send` delivers one `item` frame on the same logical stream.
    func openDuplex(_ endpoint: String, _ args: JSON) -> (items: AsyncThrowingStream<JSON, Error>, send: FrameSender, cancel: @Sendable () -> Void) {
        startStream(endpoint, args)
    }

    private func startStream(_ endpoint: String, _ args: JSON) -> (items: AsyncThrowingStream<JSON, Error>, send: FrameSender, cancel: @Sendable () -> Void) {
        let streamId = UUID().uuidString.lowercased()
        let (items, continuation) = AsyncThrowingStream<JSON, Error>.makeStream()
        lock.withLock { streams[streamId] = continuation }
        let opening = Task<FrameSender?, Error> { [weak self] in
            do {
                guard let self, self.lock.withLock({ self.streams[streamId] != nil }) else { return nil }
                let send = try await self.frameSender()
                guard self.lock.withLock({ self.streams[streamId] != nil }) else { return nil }
                try await send(["type": "open", "streamId": .string(streamId), "endpoint": .string(endpoint), "payload": ["args": args]])
                return send
            } catch {
                self?.finish(streamId, error)
                throw error
            }
        }
        let close: @Sendable (Bool) -> Void = { [weak self] finishLocally in
            guard let self, let local = self.lock.withLock({ self.streams.removeValue(forKey: streamId) }) else { return }
            if finishLocally { local.finish() }
            Task {
                // A cancellation can race opening. Send it after open and on
                // that socket only; don't reconnect solely to close a stream.
                guard let send = try? await opening.value else { return }
                try? await send(["type": "cancel", "streamId": .string(streamId)])
            }
        }
        continuation.onTermination = { reason in
            if case .cancelled = reason { close(false) }
        }
        let send: @Sendable (JSON) async throws -> Void = { [weak self] value in
            guard let self, let send = try await opening.value,
                  self.lock.withLock({ self.streams[streamId] != nil }) else { throw CancellationError() }
            try await send(["type": "item", "streamId": .string(streamId), "value": value])
        }
        return (items, send, { close(true) })
    }

    private func finish(_ streamId: String, _ error: Error?) {
        let continuation = lock.withLock { streams.removeValue(forKey: streamId) }
        continuation?.finish(throwing: error)
    }

    private func frameSender() async throws -> FrameSender {
        if let connectFrames { return try await connectFrames() }
        guard let client else { throw URLError(.notConnectedToInternet) }
        let socket = try await socket(client: client)
        return { frame in
            let data = try JSONEncoder().encode(frame)
            try await socket.send(.string(String(decoding: data, as: UTF8.self)))
        }
    }

    private func socket(client: EngineClient) async throws -> URLSessionWebSocketTask {
        if let task = lock.withLock({ opened ? self.task : nil }) { return task }
        return try await withCheckedThrowingContinuation { continuation in
            let connecting = lock.withLock { () -> URLSessionWebSocketTask? in
                if opened, let task {
                    continuation.resume(returning: task)
                    return nil
                }
                waiters.append(continuation)
                guard task == nil else { return nil }
                var components = URLComponents(url: client.origin, resolvingAgainstBaseURL: false)!
                components.scheme = components.scheme == "https" ? "wss" : "ws"
                components.path = "/api/remote.mux"
                let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
                let socket = session.webSocketTask(with: client.request(components.url!))
                socket.maximumMessageSize = 64 * 1024 * 1024
                task = socket
                return socket
            }
            if let connecting {
                connecting.resume()
                receive(on: connecting)
            }
        }
    }

    private func receive(on task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let message):
                let data: Data
                switch message {
                case .string(let text): data = Data(text.utf8)
                case .data(let bytes): data = bytes
                @unknown default: data = Data()
                }
                if let frame = try? JSON.parse(data) { self.dispatch(frame) }
                self.receive(on: task)
            case .failure(let error):
                self.drop(task, error)
            }
        }
    }

    private func dispatch(_ frame: JSON) {
        guard let streamId = frame["streamId"].string else { return }
        switch frame["type"].string {
        case "item":
            _ = lock.withLock { streams[streamId] }?.yield(frame["value"])
        case "end":
            finish(streamId, nil)
        case "error":
            let error = frame["error"]
            finish(streamId, EngineError(code: error["code"].string, message: error["message"].string ?? "stream failed", detail: error))
        default:
            break
        }
    }

    /// The socket closed: every stream on it ends with the failure, and the next open reconnects.
    private func drop(_ task: URLSessionWebSocketTask, _ error: Error) {
        let (continuations, pending) = lock.withLock { () -> ([AsyncThrowingStream<JSON, Error>.Continuation], [SocketWaiter]) in
            guard self.task === task else { return ([], []) }
            self.task = nil
            opened = false
            let all = Array(streams.values)
            streams.removeAll()
            let waiting = waiters
            waiters.removeAll()
            return (all, waiting)
        }
        continuations.forEach { $0.finish(throwing: error) }
        pending.forEach { $0.resume(throwing: error) }
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        let pending = lock.withLock { () -> [SocketWaiter] in
            guard task === webSocketTask else { return [] }
            opened = true
            let waiting = waiters
            waiters.removeAll()
            return waiting
        }
        pending.forEach { $0.resume(returning: webSocketTask) }
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        drop(webSocketTask, EngineError(code: "WS_CLOSED", message: String(localized: "连接已断开"), detail: .null))
    }
}
