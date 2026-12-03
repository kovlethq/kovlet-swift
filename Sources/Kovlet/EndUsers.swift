import Foundation
import KovletFFI

/// End-user sign-in for a public app (ADR 0021 §2): people without a Kovlet
/// account, in one Data Space's directory. Get it with `kovlet.endUsers(spaceId:appId:)`.
///
///     let auth = kovlet.endUsers(spaceId: spaceId, appId: "app_…")
///     try await auth.sendMagicCode(to: "ada@example.com")
///     let signedIn = try await auth.signIn(email: "ada@example.com", code: code)
///     let space = try kovlet.openQuery(spaceId, tables: tables)
///     let mine = try space.subscribe(["todos": [:]])
///
/// The session is bound to the device key, refreshes by itself and is valid
/// for that one space. While an end user is signed in, the client syncs over
/// protocol 2 with query subscriptions: the space's rules decide which rows
/// arrive and which writes are accepted. `signOut()` forgets every open
/// space's synced rows and queued writes, so the next person starts clean.
public struct EndUsers: Sendable {
    let inner: KovletFFI.KovletEndUsers
    let client: KovletClient

    /// Whether sign-in is on for this app, and the methods the owner configured.
    public func config() async throws -> EndUserConfig {
        try JSONCoding.decode(EndUserConfig.self, from: try await call(["op": "config"]))
    }

    /// Emails a 6-digit code; returns how long it is valid, in seconds.
    @discardableResult
    public func sendMagicCode(to email: String) async throws -> Int {
        let r = try JSONCoding.decode([String: JSONValue].self, from: try await call(["op": "send_magic_code", "email": .string(email)]))
        if case let .number(n)? = r["expires_in"] { return Int(n) }
        return 600
    }

    /// Redeems the emailed code. A guest session is upgraded in place.
    @discardableResult
    public func signIn(email: String, code: String) async throws -> EndUserSignIn {
        try await signIn(["method": "magic_code", "email": .string(email), "code": .string(code)])
    }

    /// Signs in as a new guest; any later sign-in upgrades the guest.
    @discardableResult
    public func signInAsGuest() async throws -> EndUserSignIn {
        try await signIn(["method": "guest"])
    }

    /// An ID token from an issuer the owner configured (Clerk, Firebase, Auth0, any OIDC issuer).
    @discardableResult
    public func signIn(idToken: String, provider: String) async throws -> EndUserSignIn {
        try await signIn(["method": "id_token", "provider": .string(provider), "id_token": .string(idToken)])
    }

    /// A one-time sign-in code your server minted for this end user.
    @discardableResult
    public func signIn(signInCode: String) async throws -> EndUserSignIn {
        try await signIn(["method": "sign_in_code", "code": .string(signInCode)])
    }

    /// OAuth (`google`, `apple`, `github`, `linkedin`) in an
    /// `ASWebAuthenticationSession`, with the space owner's provider client.
    /// `redirectURI` must be registered for the app and use `callbackScheme`
    /// (reverse DNS, e.g. `com.example.todos:/oauth`).
    @discardableResult
    public func signInWithOAuth(provider: String, redirectURI: String, callbackScheme: String, ephemeral: Bool = false) async throws -> EndUserSignIn {
        let requestJson = try ffiCall { try inner.oauthBegin(provider: provider, redirectUri: redirectURI) }
        let request = try JSONCoding.decode(EndUserOAuthRequest.self, from: requestJson)
        guard let url = URL(string: request.url) else {
            throw KovletClientError(code: "config", message: "invalid OAuth URL: \(request.url)")
        }
        let callback = try await WebAuthenticator.authenticate(url: url, callbackScheme: callbackScheme, ephemeral: ephemeral)
        let req = try JSONCoding.decode(JSONValue.self, from: requestJson)
        return try await signIn(["method": "oauth", "callback_url": .string(callback.absoluteString), "request": req])
    }

    /// The signed-in end user of this space, or nil (stored; no network).
    public var user: EndUser? {
        inner.userJson().flatMap { try? JSONCoding.decode(EndUser.self, from: $0) }
    }

    /// Re-reads the end user from the server.
    public func me() async throws -> EndUser {
        try JSONCoding.decode(EndUser.self, from: try await call(["op": "me"]))
    }

    /// Signs out and forgets the end user's synced rows.
    public func signOut() async throws {
        _ = try await call(["op": "sign_out"])
    }

    private func signIn(_ method: [String: JSONValue]) async throws -> EndUserSignIn {
        let json = try JSONCoding.encode(method)
        return try JSONCoding.decode(EndUserSignIn.self, from: try await ffiAsync { try await inner.signIn(methodJson: json) })
    }

    private func call(_ op: [String: JSONValue]) async throws -> String {
        let json = try JSONCoding.encode(op)
        return try await ffiAsync { try await inner.call(opJson: json) }
    }
}
