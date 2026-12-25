import Foundation
import KovletFFI

/// The Kovlet client: create it once, use tables, observe status.
///
///     let kovlet = try KovletClient(appName: "Todos")
///     let todos = kovlet.table("todos", as: Todo.self)       // in the person's default space
///     try todos.upsert(Todo(id: "first", title: "Try Kovlet", done: false)) // the first data call signs in
///     Task { for await rows in todos.observe() { self.todos = rows } }
///
/// The first call that needs the server (a table's reads and writes, `space(_:)`,
/// `spaces`) starts the sign-in by itself (ADR 0045 §5): `ASWebAuthenticationSession`
/// with the bundle id as the callback scheme, unless `signIn:` names another
/// method. Nothing waits for it: tables read and write on the device, and
/// sync starts once signed in. `signIn()` is optional, for a "Sign in" button.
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
    ///   - purpose: what the app is for, one plain sentence (at most 280
    ///     characters), sent at sign-in (`app_purpose`). It's optional.
    ///   - builtWith: the tool that built the app (`claude-code`, `cursor`, …;
    ///     at most 64 characters), sent at sign-in (`built_with`).
    ///   - baseURL: the Kovlet API; default `https://api.kovlet.com`. Use
    ///     `http://localhost:8080` for `kovletd --dev` in the Simulator.
    ///   - consoleURL: the console (consent, `/activate`); default `https://kovlet.com`.
    ///   - dataDirectory: SQLite bookkeeping, the built-in store and staged files;
    ///     default `Application Support/<bundle id>/kovlet/<appName>`.
    ///   - keychainService: the Keychain service for the session tokens and the
    ///     device key; default `<bundle id>.kovlet` for the default `baseURL`,
    ///     `<bundle id>.kovlet@<host:port>` for any other, so sign-ins to
    ///     different servers stay apart. Setting it here wins.
    ///   - asEndUser: a machine session acts as this end user (needs the
    ///     grant's `impersonate` flag).
    ///   - signIn: how the client signs in, by itself on the first data call
    ///     and on `signIn()`. Default: `.webAuthentication` with the bundle id
    ///     (lowercased) as the callback scheme; without a bundle id, the
    ///     core's default (the system browser on macOS).
    ///   - autoSignIn: whether the first call that needs the server signs in
    ///     by itself (default true). With false, call `signIn()` yourself.
    public convenience init(
        appName: String,
        purpose: String? = nil,
        builtWith: String? = nil,
        baseURL: URL? = nil,
        consoleURL: URL? = nil,
        dataDirectory: URL? = nil,
        keychainService: String? = nil,
        asEndUser: String? = nil,
        signIn: SignInMethod? = nil,
        autoSignIn: Bool = true
    ) throws {
        let service = keychainService ?? KeychainItems.defaultService(appName: appName, baseURL: baseURL)
        try self.init(
            appName: appName,
            purpose: purpose,
            builtWith: builtWith,
            baseURL: baseURL,
            consoleURL: consoleURL,
            dataDirectory: try dataDirectory ?? KovletClient.defaultDataDirectory(appName: appName),
            secrets: KeychainSecretStore(service: service),
            deviceKey: try SecureEnclaveKey(service: service),
            transport: URLSessionTransport(),
            asEndUser: asEndUser,
            signIn: signIn,
            autoSignIn: autoSignIn
        )
    }

    /// Creates a client with your own seams (tests, app groups, a custom URLSession configuration).
    public init(
        appName: String,
        purpose: String? = nil,
        builtWith: String? = nil,
        baseURL: URL?,
        consoleURL: URL?,
        dataDirectory: URL,
        secrets: KeychainSecretStore,
        deviceKey: SecureEnclaveKey,
        transport: URLSessionTransport,
        asEndUser: String? = nil,
        signIn: SignInMethod? = nil,
        autoSignIn: Bool = true
    ) throws {
        let config = ClientConfig(
            appName: appName,
            baseUrl: baseURL?.absoluteString,
            consoleUrl: consoleURL?.absoluteString,
            dataDir: dataDirectory.path,
            memory: false,
            asEndUser: asEndUser,
            purpose: purpose,
            builtWith: builtWith,
            autoSignIn: autoSignIn
        )
        inner = try ffiCall { try KovletFFI.KovletClient(config: config, secrets: secrets, deviceKey: deviceKey, transport: transport) }
        inner.setListener(listener: hub)
        if let method = signIn ?? SignInMethod.default {
            setSignIn(method)
        }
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

    /// Signs in with the client's method (`signIn:` at init, or `setSignIn`),
    /// joining a sign-in already in progress, and returns once signed in.
    /// Optional: the first call that needs the server signs in by itself.
    /// Use it for a "Sign in" button, to wait for the sign-in, or after
    /// `signOut()` or a cancelled sign-in (which turn the automatic one off).
    @discardableResult
    public func signIn() async throws -> Session {
        let json = try await ffiAsync { try await inner.signIn() }
        return try JSONCoding.decode(Session.self, from: json)
    }

    /// Changes how the client signs in by itself and on `signIn()`.
    public func setSignIn(_ method: SignInMethod) {
        inner.setSignIn(flow: SignInBridge(client: self, method: method))
    }

    /// Signs in now with `method`. See `SignInMethod` for the flows.
    @discardableResult
    public func signIn(_ method: SignInMethod) async throws -> Session {
        let json: String
        switch method.kind {
        case let .webAuthentication(scheme, path, ephemeral):
            json = try await signInWithWebAuthentication(callbackScheme: scheme, path: path, ephemeral: ephemeral)
        case let .device(machineName, onCode):
            json = try await ffiAsync {
                try await inner.signInDevice(listener: DeviceCodeBridge(onCode), machineName: machineName)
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

    // MARK: Tables and spaces

    /// A table in the person's default space: the Data Space every app of
    /// theirs uses when it names none. Apps that use the same table name
    /// share the table. It works before sign-in: writes wait on the device
    /// and go to the default space once it is known.
    public func table<Row: Codable & Identifiable>(_ name: String, as type: Row.Type = Row.self) -> KovletTable<Row> where Row.ID == String {
        defaultSpace.table(name, as: type)
    }

    /// The person's default space.
    public var defaultSpace: DataSpace { DataSpace(inner: inner.defaultSpace(), client: self) }

    /// The person's Data Space this app means by `name`, created on first
    /// use. The binding lives on the server, so every device gets the same
    /// space, also after it is renamed.
    public func space(_ name: String) -> DataSpace { DataSpace(inner: inner.space(name: name), client: self) }

    /// The spaces this app can reach, and binding a name to a space.
    public var spaces: Spaces { Spaces(client: self) }

    /// Opens a space by ID (lower level than `space(_:).open(store:)`) and declares its tables. Without `store`, rows sync
    /// into the built-in store and `space.table(...)` reads and observes them;
    /// with one, changes go to your own database.
    public func open(_ spaceId: String, tables: [TableSchema], store: KovletDataStore? = nil) throws -> Space {
        let tablesJson = try TableSchema.tablesJSON(tables)
        let s = try ffiCall { try inner.open(spaceId: spaceId, tablesJson: tablesJson, store: store.map { DataStoreBridge($0) as ForeignDataStore }) }
        return Space(inner: s, client: self)
    }

    /// Opens a space as a partial replica: the store holds only
    /// the rows of the queries the app subscribes to with `space.subscribe(_:)`.
    /// A row no subscription holds any more reaches `store` as a `purge` change.
    public func openQuery(_ spaceId: String, tables: [TableSchema], store: KovletDataStore? = nil) throws -> Space {
        let tablesJson = try TableSchema.tablesJSON(tables)
        let s = try ffiCall { try inner.openQuery(spaceId: spaceId, tablesJson: tablesJson, store: store.map { DataStoreBridge($0) as ForeignDataStore }) }
        return Space(inner: s, client: self)
    }

    /// End-user sign-in for a public app. `appId` is the app's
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

/// `client.spaces`: the spaces this app can reach.
public struct Spaces: Sendable {
    let client: KovletClient

    public func list() async throws -> SpaceList {
        let json = try await ffiAsync { try await client.inner.spacesList() }
        return try JSONCoding.decode(SpaceList.self, from: json)
    }
}

/// A Data Space the app uses: the person's default space or one it names.
public final class DataSpace: @unchecked Sendable {
    let inner: KovletFFI.KovletDataSpace
    private let client: KovletClient

    init(inner: KovletFFI.KovletDataSpace, client: KovletClient) {
        self.inner = inner
        self.client = client
    }

    /// The name the app gave; nil for the default space.
    public var name: String? { inner.name() }

    /// The space's ID, once this device knows it.
    public var id: String? { inner.id() }

    /// A typed table in this space. `Row` is your `Codable & Identifiable`
    /// type with a `String` id (the row key); its other coding keys are the columns.
    public func table<Row: Codable & Identifiable>(_ name: String, as type: Row.Type = Row.self) -> KovletTable<Row> where Row.ID == String {
        KovletTable(backend: .bound(inner.table(name: name), client), name: name)
    }

    /// Asks the server which space this is (waiting for a sign-in). Offline,
    /// answers with the binding this device saw last (`offline == true`).
    @discardableResult
    public func resolve() async throws -> BoundSpace {
        let json = try await ffiAsync { try await inner.resolve() }
        return try JSONCoding.decode(BoundSpace.self, from: json)
    }

    /// Resolves the space, then opens its replica: in your own database with
    /// `store`, else in the built-in store (files, queries, transactions).
    public func open(store: KovletDataStore? = nil) async throws -> Space {
        let s = try await ffiAsync { try await inner.open(store: store.map { DataStoreBridge($0) as ForeignDataStore }) }
        return Space(inner: s, client: client)
    }
}
