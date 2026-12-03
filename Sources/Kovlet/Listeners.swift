import Foundation
import KovletFFI
import os

let kovletLog = Logger(subsystem: "com.kovlet", category: "Kovlet")

/// The client's one `ClientListener` (the core keeps a single listener per
/// client), fanned out to every `status` / `events` AsyncStream.
final class ListenerHub: ClientListener, @unchecked Sendable {
    private let lock = NSLock()
    private var last: Status?
    private var statusSinks: [UUID: AsyncStream<Status>.Continuation] = [:]
    private var eventSinks: [UUID: AsyncStream<Event>.Continuation] = [:]

    var lastStatus: Status? {
        lock.lock()
        defer { lock.unlock() }
        return last
    }

    func onStatus(statusJson: String) {
        guard let s = try? JSONCoding.decode(Status.self, from: statusJson) else {
            kovletLog.error("Kovlet: undecodable status \(statusJson, privacy: .public)")
            return
        }
        lock.lock()
        last = s
        let sinks = Array(statusSinks.values)
        lock.unlock()
        for c in sinks { c.yield(s) }
    }

    func onEvent(eventJson: String) {
        guard let e = try? JSONCoding.decode(Event.self, from: eventJson) else {
            kovletLog.error("Kovlet: undecodable event \(eventJson, privacy: .public)")
            return
        }
        lock.lock()
        let sinks = Array(eventSinks.values)
        lock.unlock()
        for c in sinks { c.yield(e) }
    }

    /// A stream that starts with the current status.
    func statusStream() -> AsyncStream<Status> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { c in
            let id = UUID()
            lock.lock()
            statusSinks[id] = c
            if let last { c.yield(last) }
            lock.unlock()
            c.onTermination = { [weak self] _ in self?.removeStatus(id) }
        }
    }

    func eventStream() -> AsyncStream<Event> {
        AsyncStream(bufferingPolicy: .bufferingNewest(256)) { c in
            let id = UUID()
            lock.lock()
            eventSinks[id] = c
            lock.unlock()
            c.onTermination = { [weak self] _ in self?.removeEvent(id) }
        }
    }

    private func removeStatus(_ id: UUID) {
        lock.lock()
        statusSinks.removeValue(forKey: id)
        lock.unlock()
    }

    private func removeEvent(_ id: UUID) {
        lock.lock()
        eventSinks.removeValue(forKey: id)
        lock.unlock()
    }

    /// Ends every stream (the client went away).
    func finishAll() {
        lock.lock()
        let s = Array(statusSinks.values)
        let e = Array(eventSinks.values)
        statusSinks.removeAll()
        eventSinks.removeAll()
        lock.unlock()
        s.forEach { $0.finish() }
        e.forEach { $0.finish() }
    }
}

final class RowsBridge: RowsListener, @unchecked Sendable {
    private let handler: @Sendable (String) -> Void
    init(_ handler: @escaping @Sendable (String) -> Void) { self.handler = handler }
    func onRows(rowsJson: String) { handler(rowsJson) }
}

final class DeviceCodeBridge: DeviceCodeListener, @unchecked Sendable {
    private let handler: @Sendable (DeviceCode) -> Void
    init(_ handler: @escaping @Sendable (DeviceCode) -> Void) { self.handler = handler }
    func onCode(codeJson: String) {
        guard let code = try? JSONCoding.decode(DeviceCode.self, from: codeJson) else {
            kovletLog.error("Kovlet: undecodable device code")
            return
        }
        handler(code)
    }
}

final class UrlBridge: UrlListener, @unchecked Sendable {
    private let handler: @Sendable (URL) -> Void
    init(_ handler: @escaping @Sendable (URL) -> Void) { self.handler = handler }
    func onUrl(url: String) {
        if let u = URL(string: url) { handler(u) }
    }
}
