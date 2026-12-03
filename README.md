# Kovlet for Swift (iOS / macOS)

Sync an iOS or macOS app's data with every other app on the same Kovlet Data Space. People sign in once, rows decode into your own `Codable` types, changes arrive as `AsyncStream`s, and the app keeps working offline.

The package wraps the Kovlet Rust core (`crates/kovlet`, exported through `crates/kovlet-ffi` with UniFFI) in a small Swift API ([ADR 0017](../../docs/adr/0017-portable-client-core.md) §3).

Requirements: iOS 15+ or macOS 12+, Swift 5.9+ (Xcode 15+).

> **Status: compiles, not yet run.** `build-xcframework.sh` and the package build cleanly on macOS, the iOS Simulator and iOS devices (Xcode 27.2, 2026-12-03, BORG-126). Nothing has run against `kovletd` yet. See [What is unverified](#what-is-unverified).

## Install

1. Run `build-xcframework.sh` (again after every change to `crates/`).
2. In Xcode, *File > Add Package Dependencies… > Add Local…* and choose `bindings/swift`, or from another package: `.package(path: "../kovlet/bindings/swift")`.
3. Add the `Kovlet` library to your target and `import Kovlet`.

[`examples/ios-todos`](../../examples/ios-todos) is a complete app that uses the package this way.

## Quick start

```swift
import Kovlet

struct Todo: Codable, Identifiable { var id: String; var title: String; var done: Bool }

let kovlet = try KovletClient(appName: "Todos")                       // Keychain + Secure Enclave, URLSession
if !kovlet.isSignedIn { try await kovlet.signIn(.webAuthentication(callbackScheme: "com.example.todos")) }
let spaceId = try await kovlet.spaces.findOrCreate(name: "Todos").id
let space = try kovlet.open(spaceId, tables: [.init("todos", ["title": .string, "done": .boolean])])
let todos = space.table("todos", as: Todo.self)
Task { for await rows in todos.observe() { self.todos = rows } }
try todos.upsert(Todo(id: UUID().uuidString, title: "Buy milk", done: false))
Task { for await s in kovlet.status { self.sync = s } }
```

> **You should see**
>
> - On the first run, Kovlet's sign-in page in an `ASWebAuthenticationSession` sheet. After you approve, the sheet closes.
> - The `Buy milk` todo in `self.todos` at once. The write doesn't wait for the network.
> - `self.sync.state` moving to `live`. The todo now shows in every other app on the `Todos` Data Space.

A **Data Space** is a shared container of tables and files that several apps sync. `findOrCreate(name:)` finds the one named `Todos` that this app can reach, or creates it.

## Creating the client

```swift
let kovlet = try KovletClient(
    appName: "Todos",                                 // shown on the consent screen
    baseURL: URL(string: "http://localhost:8080"),    // default https://api.kovlet.com
    consoleURL: URL(string: "http://localhost:5173"), // default https://kovlet.com (consent, /activate)
    dataDirectory: nil,                               // default Application Support/<bundle id>/kovlet/<appName>
    keychainService: nil,                             // default <bundle id>.kovlet, or kovlet.<appName> outside an app bundle
    syncProtocol: nil,                                // pin 1 or 2; default 2, falling back to 1 for a day if the server refuses it
    asEndUser: nil                                    // a machine session acts as this end user (protocol 2; needs the grant's `impersonate` flag)
)
```

Every parameter except `appName` is optional. To talk to a local `kovletd --dev`, pass `baseURL: URL(string: "http://localhost:8080")` and allow local networking in `Info.plist` (`NSAppTransportSecurity` > `NSAllowsLocalNetworking`).

The designated initializer, `KovletClient(appName:baseURL:consoleURL:dataDirectory:secrets:deviceKey:transport:syncProtocol:asEndUser:)`, takes those pieces explicitly: a `KeychainSecretStore`, a `SecureEnclaveKey` and a `URLSessionTransport` that you set up yourself. Use it for tests, app groups or a custom `URLSession` configuration.

Errors are `KovletClientError` (`code`, `message`, `hint`, `details`, `mutationId`, `status`).

## How it fits together

- **JSON over the FFI.** The core exchanges rows, batches, status and errors as JSON strings (ADR 0017 §1). The Swift layer decodes them with `Codable`, so apps use their own types. Row types are encoded with `JSONEncoder`; `Date` properties go out as ISO 8601 with milliseconds and come back from ISO 8601 or epoch milliseconds.
- **Writes are patches.** `upsert(row)` sends the row's encoded fields without `id`. A `nil` optional is left out by `JSONEncoder`, so it does not clear the stored value; use `update(id, fields: ["note": .null])` for that.
- **Streams.** `observe()`, `status` and `events` are `AsyncStream`s fed from core threads. Iterate them in a `@MainActor` task to update UI. Cancelling the task ends the observation.
- **One listener per client.** The core keeps a single status/event listener per client, so `KovletClient` installs one and fans it out to every stream. A new `status` stream starts with the current status.
- **Seams.** `KovletClient(appName:…)` always passes `KeychainSecretStore`, `SecureEnclaveKey` and `URLSessionTransport` to the core. The core's data (SQLite bookkeeping, the built-in store, staged uploads) goes to `Application Support/<bundle id>/kovlet/<appName>`.
- **Your own store.** Pass `store:` to `open` with a `KovletDataStore`. Its `apply(_:)` runs on a core thread, in order, and must be idempotent; throwing pauses that space and retries (ADR 0017 §2).
- **Lifecycle.** Call `scenePhaseChanged(_:)` (or `.kovletLifecycle(kovlet)`) so the client pauses in the background and reconnects in the foreground. For background refresh, register a `BGAppRefreshTask` and call `kovlet.handle(task)`, which runs `syncOnce(deadline: 25)`.
- **Sign-in.** `.webAuthentication(callbackScheme:)` uses the redirect URI `<scheme>:/kovlet/callback`. Kovlet only accepts reverse-DNS private-use schemes such as `com.example.todos` (ADR 0018 §5). `.device(onCode:)` is the device flow; with `kovletd --dev --dev-auto-approve` it is approved at once.

## Contributing

The rest of this page is for people working on the package itself.

### Layout

| Path | What |
| --- | --- |
| `Package.swift` | Local development package. Targets: `KovletFFIC` (binary: the XCFramework), `KovletFFI` (generated bindings), `Kovlet` (the hand-written layer). |
| `Package.swift.template` | The `Package.swift` published to `kovlethq/kovlet-swift`, with `binaryTarget(url:checksum:)`. |
| `build-xcframework.sh` | Builds the XCFramework, the generated Swift file, the zip and its checksum (macOS only). |
| `Sources/Kovlet/` | The Swift layer (below). |
| `Sources/KovletFFI/`, `build/` | Build outputs: gitignored, never committed. |

`Sources/Kovlet/`:

| File | What |
| --- | --- |
| `KovletClient.swift` | `KovletClient`: create, sign in, `spaces`, `open`, `status` / `events` AsyncStreams, `pause` / `resume` / `syncOnce`. |
| `SignIn.swift` | `SignInMethod`: `.webAuthentication(callbackScheme:)` (PKCE in `ASWebAuthenticationSession`), `.device(onCode:)`, `.token`, `.machineKey`. |
| `Space.swift` | `Space`, the typed `KovletTable<Row>` (`upsert`, `update`, `delete`, `restore`, `all`, `get`, `observe`) and `Files`. |
| `Queries.swift` | `space.subscribe(_:params:)` → `LiveQuery` (`results()` `AsyncStream<QueryResult>`, `result()`, `status`, `unsubscribe()`), `query(_:)`, `queryRemote(_:)`, `transact(_:)` → `Transaction.settled()` (protocol 2). |
| `EndUsers.swift` | `kovlet.endUsers(spaceId:appId:)`: email codes, guests, ID tokens, sign-in codes and OAuth in `ASWebAuthenticationSession` for end users of a public app. |
| `Schema.swift` | `TableSchema` and `ColumnType` for declaring tables; column order is kept. |
| `DataStore.swift` | `KovletDataStore`, `ChangeBatch` and `Change` for apps that keep their own database. |
| `Models.swift` | `Status`, `SpaceStatus`, `Event`, `SpaceInfo`, `SpaceList`, `DeviceCode`, `Session`, `SyncSummary`, `FileState`, … |
| `KovletClientError.swift` | `KovletClientError` (`code`, `message`, `hint`, `details`), mapped from the FFI's `KovletError.Failed(code:reason:json:)`. |
| `URLSessionTransport.swift` | The core's HTTP and WebSocket I/O over `URLSession` (Apple builds of the core have no Rust transport). |
| `SecureEnclaveKey.swift` | The P-256 device key: Secure Enclave, or a software key in the Keychain where there is none (Simulator). |
| `KeychainSecretStore.swift` | Session tokens as Keychain generic passwords (service `<bundle id>.kovlet`, or `kovlet.<appName>` outside an app bundle; `AfterFirstUnlockThisDeviceOnly`). |
| `Lifecycle.swift` | `scenePhaseChanged(_:)`, the `.kovletLifecycle(_:)` view modifier and `handle(_: BGAppRefreshTask)`. |
| `Listeners.swift`, `JSONValue.swift` | FFI listener bridges, `JSONValue` and JSON helpers. |

### Building the XCFramework

On a Mac with Xcode 15+ and rustup:

```sh
bindings/swift/build-xcframework.sh
```

The script:

1. adds the Rust targets `aarch64-apple-ios`, `aarch64-apple-ios-sim`, `x86_64-apple-ios`, `aarch64-apple-darwin` and `x86_64-apple-darwin`;
2. builds `kovlet-ffi` as a release static library for each (`IPHONEOS_DEPLOYMENT_TARGET=15.0`, `MACOSX_DEPLOYMENT_TARGET=12.0`);
3. builds the host `uniffi-bindgen` and generates `KovletFFI.swift`, `KovletFFIC.h` and the modulemap in library mode;
4. merges the simulator and macOS slices with `lipo` and runs `xcodebuild -create-xcframework`;
5. zips it, prints the SwiftPM checksum and the size of the iOS arm64 static archive.

Outputs (all gitignored):

| Path | What |
| --- | --- |
| `build/KovletFFIC.xcframework` | `ios-arm64`, `ios-arm64_x86_64-simulator`, `macos-arm64_x86_64`; static `libkovlet_ffi.a` plus `Headers/KovletFFIC.h` and `Headers/module.modulemap` |
| `build/KovletFFIC.xcframework.zip` | The release asset |
| `Sources/KovletFFI/KovletFFI.swift` | The generated bindings |

The XCFramework is named after the C module it carries, `KovletFFIC`, because SwiftPM expects a binary target's name to match its XCFramework.

The iOS budget (≤ 3 MB for the arm64 slice, ADR 0017 §1) is enforced by the native release script, not here. The size this script prints is the static archive, an upper bound on what the library adds to an app.

On Linux the script stops with an error: it needs `xcodebuild` and `lipo`.

### Publishing to `kovlethq/kovlet-swift` (owner)

SwiftPM reads `Package.swift` at a repository root, so the published package lives in its own repository (ADR 0017 §5; one-time setup in [docs/NATIVE_PACKAGES.md](../../docs/NATIVE_PACKAGES.md)). `scripts/release-native.sh` builds and checks the XCFramework; publishing is by hand until the build is verified on a Mac. For version `X.Y.Z`:

1. Run `build-xcframework.sh` and note the checksum it prints.
2. Create the GitHub release `native-vX.Y.Z` in `kovlethq/kovlet-swift` and attach `build/KovletFFIC.xcframework.zip`:
   `gh release create native-vX.Y.Z build/KovletFFIC.xcframework.zip --repo kovlethq/kovlet-swift --title "Kovlet X.Y.Z"`
3. In a checkout of `kovlet-swift`, replace its contents with:
   - `Package.swift`: `Package.swift.template` with `@VERSION@` → `native-vX.Y.Z` and `@CHECKSUM@` → the checksum;
   - `Sources/Kovlet/`: copied from here;
   - `Sources/KovletFFI/KovletFFI.swift`: the generated file from this build (it must match the XCFramework's checksums);
   - `README.md` and `LICENSE` (MIT).
4. Commit, tag `X.Y.Z` (bare semver, which SwiftPM needs) and push the commit and the tag.
5. Check it from a scratch project: `.package(url: "https://github.com/kovlethq/kovlet-swift", from: "X.Y.Z")`.

### What is unverified

Verified on 2026-12-03 (BORG-126, Xcode 27.2, Rust stable): `build-xcframework.sh` runs end to end, and the package builds with no errors or warnings for macOS (`swift build`), the iOS Simulator and iOS devices (`xcodebuild -scheme Kovlet`). The iOS arm64 slice is 1,514,216 bytes (stripped cdylib), inside its 3 MB budget. Still open:

- **Runtime.** The `URLSession` transport (redirect refusal, file upload and download, WebSocket open/close/failure ordering), the Secure Enclave key (JWK, raw `r‖s` signatures, Keychain persistence and rotation) and `ASWebAuthenticationSession` PKCE have not run against `kovletd`.
- **Not covered yet.** No XCTest target. App extensions can't use the package as is, because `SignIn.swift` and `Lifecycle.swift` touch `UIApplication.shared`.

## License

MIT
