import AuthenticationServices
import Foundation
import KovletFFI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// How to sign in (ADR 0018). Every flow sends this device's key, so the
/// session is bound to the device and refreshes itself.
public struct SignInMethod: Sendable {
    enum Kind: Sendable {
        case webAuthentication(scheme: String, path: String, ephemeral: Bool)
        case device(machineName: String?, onCode: @Sendable (DeviceCode) -> Void)
        case token(String)
        case machineKey(String, clientId: String)
    }

    let kind: Kind

    /// PKCE in an `ASWebAuthenticationSession` (recommended on iOS and macOS).
    ///
    /// The redirect URI is `<callbackScheme>:<path>`, e.g.
    /// `com.example.todos:/kovlet/callback`. Kovlet only accepts reverse-DNS
    /// private-use schemes (they must contain a dot, ADR 0018 §5). Register
    /// nothing in Info.plist: `ASWebAuthenticationSession` catches the redirect.
    ///
    /// - Parameter prefersEphemeralSession: don't share cookies with Safari
    ///   (the user signs in to the console every time).
    public static func webAuthentication(callbackScheme: String, path: String = "/kovlet/callback",
                                         prefersEphemeralSession: Bool = false) -> SignInMethod {
        SignInMethod(kind: .webAuthentication(scheme: callbackScheme, path: path, ephemeral: prefersEphemeralSession))
    }

    /// The device flow: show `code.userCode` (or open `code.verificationURIComplete`);
    /// `signIn` returns once the user approves. `onCode` runs on a core thread.
    public static func device(machineName: String? = nil, onCode: @escaping @Sendable (DeviceCode) -> Void) -> SignInMethod {
        SignInMethod(kind: .device(machineName: machineName, onCode: onCode))
    }

    /// A token issued elsewhere (e.g. `kovletd dev seed`). Not refreshed.
    public static func token(_ accessToken: String) -> SignInMethod {
        SignInMethod(kind: .token(accessToken))
    }

    /// A Machine Auth Key (`kvm_…`) for unattended use.
    public static func machineKey(_ machineKey: String, clientId: String) -> SignInMethod {
        SignInMethod(kind: .machineKey(machineKey, clientId: clientId))
    }
}

extension KovletClient {
    /// PKCE: `pkce_begin`, the consent page in `ASWebAuthenticationSession`, then `pkce_finish`.
    func signInWithWebAuthentication(callbackScheme: String, path: String, ephemeral: Bool) async throws -> String {
        let redirect = "\(callbackScheme):\(path)"
        let requestJson = try ffiCall { try inner.pkceBegin(redirectUri: redirect) }
        let request = try JSONCoding.decode(PkceRequest.self, from: requestJson)
        guard let url = URL(string: request.url) else {
            throw KovletClientError(code: "config", message: "invalid consent URL: \(request.url)")
        }
        let callback = try await WebAuthenticator.authenticate(url: url, callbackScheme: callbackScheme, ephemeral: ephemeral)
        return try await ffiAsync { try await inner.pkceFinish(callbackUrl: callback.absoluteString, requestJson: requestJson) }
    }
}

/// Runs one `ASWebAuthenticationSession` and returns the callback URL.
final class WebAuthenticator: NSObject, ASWebAuthenticationPresentationContextProviding, @unchecked Sendable {
    private let anchor: ASPresentationAnchor
    private var session: ASWebAuthenticationSession? // only touched on the main actor

    private init(anchor: ASPresentationAnchor) {
        self.anchor = anchor
    }

    @MainActor
    static func authenticate(url: URL, callbackScheme: String, ephemeral: Bool) async throws -> URL {
        let auth = WebAuthenticator(anchor: keyWindow())
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URL, Error>) in
            let session = ASWebAuthenticationSession(url: url, callbackURLScheme: callbackScheme) { @Sendable callback, error in
                if let callback {
                    cont.resume(returning: callback)
                } else if let e = error as? ASWebAuthenticationSessionError, e.code == .canceledLogin {
                    cont.resume(throwing: KovletClientError(code: "cancelled", message: "Sign-in was cancelled."))
                } else {
                    cont.resume(throwing: KovletClientError(code: "authorization_failed",
                                                            message: error?.localizedDescription ?? "Sign-in failed."))
                }
                Task { @MainActor in auth.session = nil }
            }
            session.presentationContextProvider = auth
            session.prefersEphemeralWebBrowserSession = ephemeral
            auth.session = session // keep it alive until it completes
            if !session.start() {
                auth.session = nil
                cont.resume(throwing: KovletClientError(code: "authorization_failed",
                                                        message: "Could not start the web authentication session."))
            }
        }
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        anchor
    }

    @MainActor
    private static func keyWindow() -> ASPresentationAnchor {
        #if canImport(UIKit)
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let w = scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? scenes.first?.windows.first {
            return w
        }
        return ASPresentationAnchor()
        #else
        return NSApplication.shared.keyWindow ?? NSApplication.shared.windows.first ?? ASPresentationAnchor()
        #endif
    }
}
