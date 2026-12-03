import Foundation
import KovletFFI

/// The Kovlet client: create it once, sign in once, open spaces, observe status.
///
///     let kovlet = try KovletClient(appName: "Todos")
///     if !kovlet.isSignedIn { try await kovlet.signIn(.webAuthentication(callbackScheme: "com.example.todos")) }
///     let spaceId = try await kovlet.spaces.findOrCreate(name: "Todos").id
///     let space = try kovlet.open(spaceId, tables: [.init("todos", ["title": .string, "done": .boolean])])
///
/// Every method is thread-safe. Streams deliver on core threads; hop to the
/// main actor for UI (a `Task { @MainActor in … }` or a `@MainActor` view model).
public final class KovletClient: @unchecked Sendable {
    let inner: KovletFFI.KovletClient
    private let hub = ListenerHub()

    /// Creates a client with the Apple defaults: tokens in the Keychain, a
    /// Secure Enclave device key (a Keychain software key in the Simulator), a
    /// `URLSession` transport, and its data in Application Support.
    ///
    /// - Parameters:
    ///   - appName: the name users see on the consent screen.
    ///   - baseURL: the Kovlet API; default `https://api.kovlet.com`. Use
    ///     `http://localhost:8080` for `kovletd --dev` in the Simulator.
    ///   - consoleURL: the console (consent, `/activate`); default `https://kovlet.com`.
    ///   - dataDirectory: SQLite bookkeeping, the built-in store and staged files;
    ///     default `Application Support/<bundle id>/kovlet/<appName>`.
    ///   - keychainService: default `<bundle id>.kovlet`.
    ///   - syncProtocol: pins the sync protocol (1 or 2); by default 2, falling
    ///     back to 1 for a day when a server refuses it.
    ///   - asEndUser: a machine session acts as this end user (protocol 2;
    ///     needs the grant's `impersonate` flag).
    public convenience init(
        appName: String,
        baseURL: URL? = nil,
        consoleURL: URL? = nil,
        dataDirectory: URL? = nil,
        keychainService: String? = nil,
        syncProtocol: Int? = nil,
        asEndUser: String? = nil
    ) throws {
        let service = keychainService ?? KeychainItems.defaultService(appName: appName)
        try self.init(
            appName: appName,
            baseURL: baseURL,
            consoleURL: consoleURL,
            dataDirectory: try dataDirectory ?? KovletClient.defaultDataDirectory(appName: appName),
            secrets: KeychainSecretStore(service: service),
            deviceKey: try SecureEnclaveKey(service: service),
            transport: URLSessionTransport(),
            syncProtocol: syncProtocol,
            asEndUser: asEndUser
        )
    }

    /// Creates a client with your own seams (tests, app groups, a custom URLSession configuration).
    public init(
        appName: String,
        baseURL: URL?,
        consoleURL: URL?,
        dataDirectory: URL,
        secrets: KeychainSecretStore,
        deviceKey: SecureEnclaveKey,
        transport: URLSessionTransport,
        syncProtocol: Int? = nil,
        asEndUser: String? = nil
    ) throws {
        let config = ClientConfig(
            appName: appName,
            baseUrl: baseURL?.absoluteString,
            consoleUrl: consoleURL?.absoluteString,
            dataDir: dataDirectory.path,
            memory: false,
            protocol: syncProtocol.map { UInt32($0) },
            asEndUser: asEndUser
        )
        inner = try ffiCall { try KovletFFI.KovletClient(config: config, secrets: secrets, deviceKey: deviceKey, transport: transport) }
        inner.setListener(listener: hub)
    }

    deinit {
        hub.finishAll()
    }

    /// `Application Support/<bundle id>/kovlet/<appName>`, created if needed.
    public static func defaultDataDirectory(appName: String) throws -> URL {
        let fm = FileManager.default
        let support = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let safe = appName.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" }
        let dir = support
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "Kovlet", isDirectory: true)
            .appendingPathComponent("kovlet", isDirectory: true)
            .appendingPathComponent(String(safe), isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// The core's version.
    public static var version: String { kovletVersion() }

    // MARK: Sign-in

    /// True once a session is stored; it persists and refreshes by itself.
    public var isSignedIn: Bool { inner.isSignedIn() }

    /// The stored session (no tokens), if signed in.
    public var session: Session? {
        inner.sessionJson().flatMap { try? JSONCoding.decode(Session.self, from: $0) }
    }

    /// Signs in. See `SignInMethod` for the flows.
    @discardableResult
    public func signIn(_ method: SignInMethod) async throws -> Session {
        let json: String
        switch method.kind {
        case let .webAuthentication(scheme, path, ephemeral):
            json = try await signInWithWebAuthentication(callbackScheme: scheme, path: path, ephemeral: ephemeral)
        case let .device(machineName, onCode):
            json = try await ffiAsync {
                try await inner.signInDevice(listener: DeviceCodeBridge(onCode), machineName: machineName, spaceName: nil)
            }
        case let .token(token):
            json = try await ffiAsync { try await inner.signInToken(accessToken: token) }
        case let .machineKey(key, clientId):
            json = try await ffiAsync { try await inner.signInMachineKey(machineKey: key, clientId: clientId) }
        }
        return try JSONCoding.decode(Session.self, from: json)
    }

    /// Ends the session family. The device key stays, so the next sign-in
    /// reuses this machine and its grants.
    public func signOut() async throws {
        try await ffiAsync { try await inner.signOut() }
    }

    // MARK: Spaces

    /// The app-scoped spaces API: list, create, findOrCreate, requestAccess.
    public var spaces: Spaces { Spaces(client: self) }

    /// Opens a space by ID and declares its tables. Without `store`, rows sync
    /// into the built-in store and `space.table(...)` reads and observes them;
    /// with one, changes go to your own database.
    public func open(_ spaceId: String, tables: [TableSchema], store: KovletDataStore? = nil) throws -> Space {
        let tablesJson = try TableSchema.tablesJSON(tables)
        let s = try ffiCall { try inner.open(spaceId: spaceId, tablesJson: tablesJson, store: store.map { DataStoreBridge($0) as ForeignDataStore }) }
        return Space(inner: s, client: self)
    }

    /// Opens a space as a partial replica (protocol 2): the store holds only
    /// the rows of the queries the app subscribes to with `space.subscribe(_:)`.
    /// A row no subscription holds any more reaches `store` as a `purge` change.
    public func openQuery(_ spaceId: String, tables: [TableSchema], store: KovletDataStore? = nil) throws -> Space {
        let tablesJson = try TableSchema.tablesJSON(tables)
        let s = try ffiCall { try inner.openQuery(spaceId: spaceId, tablesJson: tablesJson, store: store.map { DataStoreBridge($0) as ForeignDataStore }) }
        return Space(inner: s, client: self)
    }

    /// End-user sign-in for a public app (ADR 0021 §2). `appId` is the app's
    /// public id from the Kovlet console; the space's owner turns end-user
    /// sign-in on for it.
    public func endUsers(spaceId: String, appId: String) -> EndUsers {
        EndUsers(inner: inner.endUsers(spaceId: spaceId, appId: appId), client: self)
    }

    // MARK: Status and events

    /// The current status.
    public var currentStatus: Status {
        hub.lastStatus ?? (try? JSONCoding.decode(Status.self, from: inner.statusJson())) ?? Status()
    }

    /// Status updates, starting with the current status. Each access makes a new stream.
    public var status: AsyncStream<Status> { hub.statusStream() }

    /// `rejected`, `error`, `usage` and `quota` events. Each access makes a new stream.
    public var events: AsyncStream<Event> { hub.eventStream() }

    // MARK: Lifecycle

    /// The app moves to the background: flush the outbox for up to `grace`
    /// seconds, then close sockets. See `scenePhaseChanged(_:)`.
    public func pause(grace: TimeInterval = 5) async {
        await inner.pause(graceMs: KovletClient.milliseconds(grace))
    }

    /// The app is in the foreground again: reconnect at once.
    public func resume() {
        inner.resume()
    }

    /// For background slots (`BGAppRefreshTask`): connect, catch up, flush
    /// until `deadline` seconds have passed, then return to the previous state.
    @discardableResult
    public func syncOnce(deadline: TimeInterval) async -> SyncSummary? {
        let json = await inner.syncOnce(deadlineMs: KovletClient.milliseconds(deadline))
        return try? JSONCoding.decode(SyncSummary.self, from: json)
    }

    /// `syncOnce(deadline: .seconds(25))`.
    @available(iOS 16.0, macOS 13.0, *)
    @discardableResult
    public func syncOnce(deadline: Duration) async -> SyncSummary? {
        let (s, atto) = deadline.components
        return await syncOnce(deadline: Double(s) + Double(atto) / 1e18)
    }

    /// Sends writes the server held back (`quota_exceeded`) again.
    public func retryHeld() {
        inner.retryHeld()
    }

    static func milliseconds(_ seconds: TimeInterval) -> UInt64 {
        seconds <= 0 ? 0 : UInt64(min(seconds * 1000, Double(UInt64.max / 2)))
    }
}

/// `client.spaces`: the app-scoped spaces API.
public struct Spaces: Sendable {
    let client: KovletClient

    public func list() async throws -> SpaceList {
        let json = try await ffiAsync { try await client.inner.spacesList() }
        return try JSONCoding.decode(SpaceList.self, from: json)
    }

    public func create(name: String, slug: String? = nil) async throws -> SpaceInfo {
        let json = try await ffiAsync { try await client.inner.spacesCreate(name: name, slug: slug) }
        return try JSONCoding.decode(SpaceInfo.self, from: json)
    }

    /// The first granted space with this name, or a new one.
    public func findOrCreate(name: String) async throws -> SpaceInfo {
        let json = try await ffiAsync { try await client.inner.spacesFindOrCreate(name: name) }
        return try JSONCoding.decode(SpaceInfo.self, from: json)
    }

    /// Asks the user for more spaces on the same session. `onApproveURL` gets
    /// the URL to show (open it in Safari or an `ASWebAuthenticationSession`);
    /// the call returns once the user decides or the request expires.
    public func requestAccess(_ asks: [AccessAsk], onApproveURL: @escaping @Sendable (URL) -> Void) async throws -> GrantResult {
        let asksJson = try JSONCoding.encode(asks)
        let json = try await ffiAsync { try await client.inner.spacesRequestAccess(asksJson: asksJson, listener: UrlBridge(onApproveURL)) }
        return try JSONCoding.decode(GrantResult.self, from: json)
    }
}
