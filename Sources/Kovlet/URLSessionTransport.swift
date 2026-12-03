import Foundation
import KovletFFI

/// The core's HTTP and WebSocket I/O over `URLSession` (ADR 0017 §1). Apple
/// builds of the core have no Rust transport, so `KovletClient` always passes one.
///
/// - Never follows redirects: the core reads `Location` itself.
/// - Streams uploads from `body_file` and downloads to `save_to`.
/// - WebSockets use `URLSessionWebSocketTask`, which answers pings itself.
public final class URLSessionTransport: ForeignTransport, @unchecked Sendable {
    private let session: URLSession
    private let delegate: SessionDelegate

    public init(configuration: URLSessionConfiguration = URLSessionTransport.defaultConfiguration()) {
        delegate = SessionDelegate()
        let queue = OperationQueue()
        queue.name = "com.kovlet.transport"
        queue.maxConcurrentOperationCount = 1
        session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: queue)
    }

    deinit {
        session.invalidateAndCancel()
    }

    /// No cookies, no cache: the core sends its own credentials on every call.
    public static func defaultConfiguration() -> URLSessionConfiguration {
        let c = URLSessionConfiguration.default
        c.httpCookieStorage = nil
        c.httpShouldSetCookies = false
        c.httpCookieAcceptPolicy = .never
        c.urlCache = nil
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.timeoutIntervalForRequest = 60
        c.waitsForConnectivity = false
        return c
    }

    // MARK: HTTP

    public func http(request: FfiHttpRequest) async throws -> FfiHttpResponse {
        guard let url = URL(string: request.url) else {
            throw KovletClientError(code: "config", message: "invalid URL: \(request.url)").ffi
        }
        var req = URLRequest(url: url)
        req.httpMethod = request.method
        for h in request.headers where !URLSessionTransport.reservedHeaders.contains(h.name.lowercased()) {
            req.addValue(h.value, forHTTPHeaderField: h.name)
        }
        do {
            if let path = request.saveTo {
                return try await download(req, body: request, to: URL(fileURLWithPath: path))
            }
            let result: (Data, URLResponse)
            if let file = request.bodyFile {
                result = try await session.upload(for: req, fromFile: URL(fileURLWithPath: file))
            } else if let body = request.body {
                result = try await session.upload(for: req, from: body)
            } else {
                result = try await session.data(for: req)
            }
            return try URLSessionTransport.response(result.1, body: result.0)
        } catch let e as KovletError {
            throw e
        } catch {
            throw URLSessionTransport.networkError(error)
        }
    }

    /// Streams a 2xx body to `dest` (moved into place); any other status returns its body.
    private func download(_ req: URLRequest, body: FfiHttpRequest, to dest: URL) async throws -> FfiHttpResponse {
        var req = req
        if let file = body.bodyFile {
            req.httpBodyStream = InputStream(url: URL(fileURLWithPath: file))
        } else if let bytes = body.body {
            req.httpBody = bytes
        }
        let (tmp, response) = try await session.download(for: req)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if (200..<300).contains(status) {
            let fm = FileManager.default
            do {
                try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
                try fm.moveItem(at: tmp, to: dest)
            } catch {
                throw KovletClientError(code: "storage", message: "could not save the download: \(error)").ffi
            }
            return try URLSessionTransport.response(response, body: Data())
        }
        return try URLSessionTransport.response(response, body: (try? Data(contentsOf: tmp)) ?? Data())
    }

    private static let reservedHeaders: Set<String> = ["content-length", "host", "connection", "transfer-encoding"]

    private static func response(_ response: URLResponse, body: Data) throws -> FfiHttpResponse {
        guard let http = response as? HTTPURLResponse else {
            throw KovletClientError(code: "network", message: "not an HTTP response").ffi
        }
        var headers: [FfiHeader] = []
        for (k, v) in http.allHeaderFields {
            headers.append(FfiHeader(name: (k as? String) ?? "\(k)", value: (v as? String) ?? "\(v)"))
        }
        return FfiHttpResponse(status: UInt16(clamping: http.statusCode), headers: headers, body: body)
    }

    private static func networkError(_ error: Error) -> KovletError {
        KovletClientError(code: "network", message: error.localizedDescription).ffi
    }

    // MARK: WebSocket

    public func openSocket(url: String, events: SocketEvents) -> ForeignSocket {
        guard let u = URL(string: url) else {
            let dead = WebSocketConnection(task: nil, events: events)
            dead.fail("invalid WebSocket URL: \(url)")
            return dead
        }
        let task = session.webSocketTask(with: u)
        task.maximumMessageSize = 16 << 20
        let conn = WebSocketConnection(task: task, events: events)
        delegate.register(conn, for: task)
        conn.start()
        return conn
    }
}

/// One `URLSessionWebSocketTask`, reporting to the core's `SocketEvents`.
/// Exactly one terminal event (`onClose` or `onFailure`) is reported.
final class WebSocketConnection: ForeignSocket, @unchecked Sendable {
    private let task: URLSessionWebSocketTask?
    private let events: SocketEvents
    private let lock = NSLock()
    private var opened = false
    private var finished = false

    init(task: URLSessionWebSocketTask?, events: SocketEvents) {
        self.task = task
        self.events = events
    }

    func start() {
        task?.resume()
        receive()
    }

    private func receive() {
        task?.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(.string(let text)):
                self.events.onText(text: text)
                self.receive()
            case .success:
                // Binary frames are a protocol violation; the core ignores them.
                self.receive()
            case .failure(let error):
                self.ended(error)
            }
        }
    }

    // Delegate callbacks (on the session's serial delegate queue).

    func didOpen() {
        lock.lock()
        let first = !opened && !finished
        opened = true
        lock.unlock()
        if first { events.onOpen() }
    }

    func didClose(code: Int, reason: Data?) {
        reportClose(code: code, reason: reason.flatMap { String(data: $0, encoding: .utf8) } ?? "")
    }

    /// The task completed or a receive failed. If the peer sent a close frame,
    /// report that close (its code matters to the core); else a failure.
    func ended(_ error: Error?) {
        if let task, task.closeCode != .invalid {
            didClose(code: task.closeCode.rawValue, reason: task.closeReason)
        } else {
            fail(error?.localizedDescription ?? "connection lost")
        }
    }

    func fail(_ message: String) {
        guard finish() else { return }
        events.onFailure(message: message)
    }

    private func reportClose(code: Int, reason: String) {
        guard finish() else { return }
        events.onClose(code: UInt16(clamping: code), reason: reason)
    }

    private func finish() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if finished { return false }
        finished = true
        return true
    }

    // MARK: ForeignSocket

    func send(text: String) {
        task?.send(.string(text)) { [weak self] error in
            if let error { self?.task?.cancel(); self?.ended(error) }
        }
    }

    func close(code: UInt16, reason: String) {
        let closeCode = URLSessionWebSocketTask.CloseCode(rawValue: Int(code)) ?? .normalClosure
        task?.cancel(with: closeCode, reason: reason.data(using: .utf8))
        // The core stops reading after it closes; report the close so nothing waits.
        reportClose(code: Int(code), reason: reason)
    }
}

/// The session delegate: refuses redirects and routes WebSocket callbacks.
private final class SessionDelegate: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var sockets: [Int: WebSocketConnection] = [:]

    func register(_ conn: WebSocketConnection, for task: URLSessionTask) {
        lock.lock()
        sockets[task.taskIdentifier] = conn
        lock.unlock()
    }

    private func socket(_ task: URLSessionTask, remove: Bool = false) -> WebSocketConnection? {
        lock.lock()
        defer { lock.unlock() }
        return remove ? sockets.removeValue(forKey: task.taskIdentifier) : sockets[task.taskIdentifier]
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil) // the 3xx response is returned to the core as is
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        socket(webSocketTask)?.didOpen()
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        socket(webSocketTask, remove: true)?.didClose(code: closeCode.rawValue, reason: reason)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        socket(task, remove: true)?.ended(error)
    }
}
