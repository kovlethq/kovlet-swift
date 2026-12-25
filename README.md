# Kovlet for Swift (iOS / macOS)

Sync an iOS or macOS app's data with every other app on the same Kovlet Data Space. People sign in once, rows decode into your own `Codable` types, changes arrive as `AsyncStream`s, and the app keeps working offline.

The package wraps the Kovlet Rust core (the [`kovlet`](https://crates.io/crates/kovlet) crate, exported to Swift with UniFFI) in a small Swift API.

Requirements: iOS 15+ or macOS 12+, Swift 5.9+ (Xcode 15+).

> **Status: compiles, not yet run.** The package builds cleanly for macOS, the iOS Simulator and iOS devices, but nothing has run against `kovletd` yet. See [Status](#status).

## Install

Add the `Kovlet` Swift package (`https://github.com/kovlethq/kovlet-swift`). In Xcode, use *File > Add Package Dependencies…*. Or add it in `Package.swift`:

```swift
.package(url: "https://github.com/kovlethq/kovlet-swift", from: "0.2.0")
```

Then add the `Kovlet` library to your target and `import Kovlet`. The [iOS quickstart](https://kovlet.com/docs/quickstart-ios) walks through a complete app.

## Quick start

```swift
import Kovlet

struct Todo: Codable, Identifiable { var id: String; var title: String; var done: Bool }

let kovlet = try KovletClient(appName: "Todos")                       // Keychain + Secure Enclave, URLSession
let todos = kovlet.table("todos", as: Todo.self)                       // in the person's default space
try todos.upsert(Todo(id: "first", title: "Buy milk", done: false))   // the first data call signs in
Task { for await rows in todos.observe() { self.todos = rows } }
Task { for await s in kovlet.status { self.sync = s } }
```

> **You should see**
>
> - On the first run, Kovlet's sign-in page in an `ASWebAuthenticationSession` sheet, opened by the first data call. After you approve, the sheet closes. You don't call a sign-in yourself.
> - The `Buy milk` todo in `self.todos` at once. The write doesn't wait for the network.
> - `self.sync.state` moving to `live`. The todo now shows in every other app of yours that uses the `todos` table.

A **Data Space** is a shared pool of one person's tables and files, which many apps use. `kovlet.table(...)` uses the person's default space; `kovlet.space("Work").table(...)` uses the space this app calls `Work`, created on first use and bound on the server, so every device finds the same one. Columns come from what apps write; declaring them is optional. A row's `id` is its row key: the same `id` from every device writes the same row.

## Creating the client

```swift
let kovlet = try KovletClient(
    appName: "Todos",                                 // shown on the consent screen
    purpose: "Keeps a shared todo list.",             // optional: one sentence, shown at sign-in and in the app catalog
    builtWith: "claude-code",                         // the tool that built the app: claude-code, cursor, lovable, v0, …
    baseURL: URL(string: "http://localhost:8080"),    // default https://api.kovlet.com
    consoleURL: URL(string: "http://localhost:5173"), // default https://kovlet.com (consent, /activate)
    dataDirectory: nil,                               // default Application Support/<bundle id>/kovlet/<appName>
    keychainService: nil,                             // default <bundle id>.kovlet, or kovlet.<appName> outside an app bundle; @<host:port> appended for a non-default baseURL
    asEndUser: nil                                    // a machine session acts as this end user (needs the grant's `impersonate` flag)
)
```

Every parameter except `appName` is optional. `purpose` (one plain sentence, at most 280 characters) and `builtWith` (at most 64 characters) are sent at sign-in as `app_purpose` and `built_with`: the consent screen and the app catalog show them as the app's own words. An invalid value is dropped and the sign-in still works. To talk to a local `kovletd --dev`, pass `baseURL: URL(string: "http://localhost:8080")` and allow local networking in `Info.plist` (`NSAppTransportSecurity` > `NSAllowsLocalNetworking`).

Sign-ins are kept per server. For the default `baseURL` the session tokens and the device key use the Keychain service `<bundle id>.kovlet`. For any other `baseURL`, `@<host:port>` is appended to it, e.g. `<bundle id>.kovlet@localhost:8080`, so signing in to a local kovletd never replaces the kovlet.com sign-in. The rule is the Rust core's: the host is lowercased, and a missing port becomes 80 for `http` and 443 for `https`. An explicit `keychainService` is used as is.

The designated initializer, `KovletClient(appName:purpose:builtWith:baseURL:consoleURL:dataDirectory:secrets:deviceKey:transport:asEndUser:signIn:autoSignIn:)`, takes those pieces explicitly: a `KeychainSecretStore`, a `SecureEnclaveKey` and a `URLSessionTransport` that you set up yourself. Use it for tests, app groups or a custom `URLSession` configuration.

Errors are `KovletClientError` (`code`, `message`, `hint`, `details`, `mutationId`, `status`).

## How it fits together

- **JSON over the FFI.** The core exchanges rows, batches, status and errors as JSON strings. The Swift layer decodes them with `Codable`, so apps use their own types. Row types are encoded with `JSONEncoder`; `Date` properties go out as ISO 8601 with milliseconds and come back from ISO 8601 or epoch milliseconds.
- **Writes are patches.** `upsert(row)` sends the row's encoded fields without `id`. A `nil` optional is left out by `JSONEncoder`, so it does not clear the stored value; use `update(id, fields: ["note": .null])` for that.
- **Streams.** `observe()`, `status` and `events` are `AsyncStream`s fed from core threads. Iterate them in a `@MainActor` task to update UI. Cancelling the task ends the observation.
- **One listener per client.** The core keeps a single status/event listener per client, so `KovletClient` installs one and fans it out to every stream. A new `status` stream starts with the current status.
- **Seams.** `KovletClient(appName:…)` always passes `KeychainSecretStore`, `SecureEnclaveKey` and `URLSessionTransport` to the core. The core's data (SQLite bookkeeping, the built-in store, staged uploads) goes to `Application Support/<bundle id>/kovlet/<appName>`.
- **Your own store.** Pass `store:` to `open` with a `KovletDataStore`. Its `apply(_:)` runs on a core thread, in order, and must be idempotent; throwing pauses that space and retries.
- **Lifecycle.** Call `scenePhaseChanged(_:)` (or `.kovletLifecycle(kovlet)`) so the client pauses in the background and reconnects in the foreground. For background refresh, register a `BGAppRefreshTask` and call `kovlet.handle(task)`, which runs `syncOnce(deadline: 25)`.
- **Sign-in.** The first call that needs the server (a table's reads and writes, `space(_:)`, `spaces`) starts the sign-in by itself (ADR 0045 §5). Nothing waits for it: tables read and write on the device, and sync starts once signed in. The method is `signIn:` from the initializer, by default `.webAuthentication(callbackScheme:)` with the bundle id, lowercased, as the scheme (without a bundle id, the core's default: the system browser on macOS). `.webAuthentication` uses the redirect URI `<scheme>:/kovlet/callback`. Kovlet only accepts reverse-DNS private-use schemes such as `com.example.todos`. `.device(onCode:)` is the device flow; with `kovletd --dev --dev-auto-approve` it is approved at once.
- **Sign-in button.** `signIn()` is optional: it joins the sign-in in progress, or starts one, and returns the session. `signIn(_:)` signs in now with another method, and `setSignIn(_:)` changes the client's method. A cancelled sign-in, or `signOut()`, turns the automatic sign-in off until `signIn()` is called. `autoSignIn: false` turns it off from the start.

## What's in the package

| File | What |
| --- | --- |
| `KovletClient.swift` | `KovletClient`: create, `signIn()` (optional), `table`, `space(_:)` → `DataSpace` (`table`, `resolve`, `open`), `open`, `status` / `events` AsyncStreams, `pause` / `resume` / `syncOnce`. |
| `SignIn.swift` | `SignInMethod`: `.webAuthentication(callbackScheme:)` (PKCE in `ASWebAuthenticationSession`), `.device(onCode:)`, `.token`, `.machineKey`. |
| `Space.swift` | `Space`, the typed `KovletTable<Row>` (`upsert`, `update`, `insert`, `delete`, `all`, `get`, `observe`) and `Files`. |
| `Queries.swift` | `space.subscribe(_:params:)` → `LiveQuery` (`results()` `AsyncStream<QueryResult>`, `result()`, `status`, `unsubscribe()`), `query(_:)`, `queryRemote(_:)`, `transact(_:)` → `Transaction.settled()`. |
| `EndUsers.swift` | `kovlet.endUsers(spaceId:appId:)`: email codes, guests, ID tokens, sign-in codes and OAuth in `ASWebAuthenticationSession` for end users of a public app. |
| `Schema.swift` | `TableSchema` and `ColumnType` for declaring tables; column order is kept. |
| `DataStore.swift` | `KovletDataStore`, `ChangeBatch` and `Change` for apps that keep their own database. |
| `Models.swift` | `Status`, `SpaceStatus`, `Event`, `SpaceInfo`, `SpaceList`, `DeviceCode`, `Session`, `SyncSummary`, `FileState`, … |
| `KovletClientError.swift` | `KovletClientError` (`code`, `message`, `hint`, `details`), mapped from the FFI's `KovletError.Failed(code:reason:json:)`. |
| `URLSessionTransport.swift` | The core's HTTP and WebSocket I/O over `URLSession` (Apple builds of the core have no Rust transport). |
| `SecureEnclaveKey.swift` | The P-256 device key: Secure Enclave, or a software key in the Keychain where there is none (Simulator). |
| `KeychainSecretStore.swift` | Session tokens as Keychain generic passwords (service `<bundle id>.kovlet`, or `kovlet.<appName>` outside an app bundle, plus `@<host:port>` for a `baseURL` other than the default; `AfterFirstUnlockThisDeviceOnly`). |
| `Lifecycle.swift` | `scenePhaseChanged(_:)`, the `.kovletLifecycle(_:)` view modifier and `handle(_: BGAppRefreshTask)`. |
| `Listeners.swift`, `JSONValue.swift` | FFI listener bridges, `JSONValue` and JSON helpers. |

## Status

The package compiles with no errors or warnings for macOS, the iOS Simulator and iOS devices. Not yet verified:

- **Runtime.** The `URLSession` transport (redirect refusal, file upload and download, WebSocket open/close/failure ordering), the Secure Enclave key (JWK, raw `r‖s` signatures, Keychain persistence and rotation) and `ASWebAuthenticationSession` PKCE have not run against `kovletd`.
- **Tests.** `swift test` (after `build-xcframework.sh`, on a Mac) runs `Tests/KovletTests`, which covers only the per-server Keychain service names so far.
- **App extensions.** App extensions can't use the package as is, because `SignIn.swift` and `Lifecycle.swift` touch `UIApplication.shared`.

## License

MIT
