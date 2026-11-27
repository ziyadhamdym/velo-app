import AppKit
import CryptoKit
import Foundation
import Network
import Security
#if canImport(VeloDomain)
import VeloDomain
#endif

public struct OAuthTokenBundle: Sendable, Codable, Equatable {
    public var accessToken: String
    public var refreshToken: String?
    public var expiresAt: Date
    public var scope: String
    public var tokenType: String

    public init(
        accessToken: String,
        refreshToken: String?,
        expiresAt: Date,
        scope: String,
        tokenType: String = "Bearer"
    ) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.scope = scope
        self.tokenType = tokenType
    }

    public func isExpiredOrExpiringSoon(now: Date = Date(), leewaySeconds: TimeInterval = 60) -> Bool {
        now.addingTimeInterval(leewaySeconds) >= expiresAt
    }
}

public struct PKCEChallenge: Sendable, Equatable {
    public let codeVerifier: String
    public let codeChallenge: String
    public let state: String

    public static func generate() -> PKCEChallenge {
        let verifier = randomBase64URLString(byteLength: 48)
        let digest = SHA256.hash(data: Data(verifier.utf8))
        let challenge = Data(digest).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let state = randomBase64URLString(byteLength: 24)
        return PKCEChallenge(codeVerifier: verifier, codeChallenge: challenge, state: state)
    }

    private static func randomBase64URLString(byteLength: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteLength)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// Official Google OAuth 2.0 Installed Desktop App flow using System Browser + PKCE (S256) + State validation
/// + ephemeral `127.0.0.1` loopback listener + Keychain credential persistence.
///
/// Key guarantees:
/// - Requests ONLY `https://www.googleapis.com/auth/drive.file` (zero broad Drive or extra profile scopes)
/// - Resolves the platform-specific Desktop Client ID from `Info.plist` / `OAuthClientConfiguration` (never `.env`)
/// - Queries user displayName & emailAddress via `drive/v3/about?fields=user` using `drive.file`
/// - Handles 1-hour `access_token` expiry AND Google OAuth "Testing"-mode 7-day `refresh_token` expiry (`invalid_grant`)
public actor GoogleDriveAuthService {
    /// Strictly minimal Google Drive scope: access ONLY to files/folders created by Velo.
    public static let driveFileScope = "https://www.googleapis.com/auth/drive.file"
    public static let minimalScopes = [driveFileScope]

    private let credentialStore: CredentialStoreProtocol
    private let oauthConfig: OAuthClientConfiguration
    private let urlSession: URLSession
    private let tokenKeychainKey = "google.oauth.tokens.v1"
    private let profileKeychainKey = "google.oauth.profile.v1"
    private var activeAuthListener: NWListener?
    private var inFlightRefreshTask: Task<OAuthTokenBundle, Error>?

    public init(
        credentialStore: CredentialStoreProtocol,
        oauthConfig: OAuthClientConfiguration = .default,
        urlSession: URLSession = .shared
    ) {
        self.credentialStore = credentialStore
        self.oauthConfig = oauthConfig
        self.urlSession = urlSession
    }

    public init(
        credentialStore: CredentialStoreProtocol,
        clientID: String,
        optionalClientSecret: String? = nil,
        urlSession: URLSession = .shared
    ) {
        self.init(
            credentialStore: credentialStore,
            oauthConfig: OAuthClientConfiguration(
                macOSClientID: clientID,
                optionalInstalledAppClientSecret: optionalClientSecret
            ),
            urlSession: urlSession
        )
    }

    public func effectiveClientID() -> String {
        oauthConfig.activePlatformClient.clientID.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func currentAccountProfile() -> ConnectedAccountProfile? {
        try? credentialStore.loadCodable(ConnectedAccountProfile.self, forKey: profileKeychainKey)
    }

    public func hasStoredTokens() -> Bool {
        (try? credentialStore.loadCodable(OAuthTokenBundle.self, forKey: tokenKeychainKey)) != nil
    }

    public func saveUpdatedAccountProfile(_ profile: ConnectedAccountProfile) throws {
        try credentialStore.saveCodable(profile, forKey: profileKeychainKey)
    }

    /// Test helper / controlled injection for deterministic automated testing of expired access/refresh tokens.
    public func storeTokenBundle(_ bundle: OAuthTokenBundle) throws {
        try credentialStore.saveCodable(bundle, forKey: tokenKeychainKey)
    }

    public func cancelPendingInteractiveSignIn() {
        activeAuthListener?.cancel()
        activeAuthListener = nil
    }

    public func signInInteractively() async throws -> ConnectedAccountProfile {
        let clientID = effectiveClientID()
        guard !clientID.isEmpty else {
            throw VeloError.oauthClientNotConfigured
        }

        let pkce = PKCEChallenge.generate()
        let (port, callbackFuture, listener) = try await startLoopbackCallbackServer(expectedState: pkce.state)
        self.activeAuthListener = listener
        defer {
            listener.cancel()
            self.activeAuthListener = nil
        }

        // Standard Google Desktop loopback redirect URI (`http://127.0.0.1:<port>`)
        let redirectURI = "http://127.0.0.1:\(port)"
        let authURL = try Self.buildAuthorizationURL(
            clientID: clientID,
            redirectURI: redirectURI,
            pkce: pkce,
            scopes: Self.minimalScopes
        )

        let opened = await MainActor.run {
            NSWorkspace.shared.open(authURL)
        }
        guard opened else {
            throw VeloError.authenticationFailed(reason: "Could not open the default browser.")
        }

        let callbackQuery = try await callbackFuture.value
        if let oauthErr = callbackQuery["error"] {
            if oauthErr == "access_denied" {
                throw VeloError.authenticationCancelled
            }
            throw VeloError.authenticationFailed(reason: oauthErr)
        }

        guard let returnedState = callbackQuery["state"],
              Self.constantTimeEquals(returnedState, pkce.state) else {
            throw VeloError.invalidOAuthState
        }
        guard let code = callbackQuery["code"], !code.isEmpty else {
            throw VeloError.authenticationFailed(reason: "Authorization code missing from loopback callback.")
        }

        let tokens = try await exchangeCodeForTokens(
            code: code,
            clientID: clientID,
            redirectURI: redirectURI,
            codeVerifier: pkce.codeVerifier
        )
        try credentialStore.saveCodable(tokens, forKey: tokenKeychainKey)

        // Preserve previously discovered dedicated folder ID if re-authenticating the same account after Testing token expiry
        let previousProfile = currentAccountProfile()
        var profile = try await fetchDriveUserProfile(accessToken: tokens.accessToken)
        if let prev = previousProfile, prev.accountSubject == profile.accountSubject || prev.email == profile.email {
            profile.dedicatedFolderID = prev.dedicatedFolderID
            profile.dedicatedFolderName = prev.dedicatedFolderName
        }
        try credentialStore.saveCodable(profile, forKey: profileKeychainKey)
        return profile
    }

    public func validAccessToken() async throws -> String {
        guard let stored = try credentialStore.loadCodable(OAuthTokenBundle.self, forKey: tokenKeychainKey) else {
            throw VeloError.credentialsExpired
        }
        if !stored.isExpiredOrExpiringSoon() {
            return stored.accessToken
        }
        let refreshed = try await deduplicatedRefresh(using: stored)
        return refreshed.accessToken
    }

    public func forceRefreshAccessToken() async throws -> String {
        guard let stored = try credentialStore.loadCodable(OAuthTokenBundle.self, forKey: tokenKeychainKey) else {
            throw VeloError.credentialsExpired
        }
        let refreshed = try await deduplicatedRefresh(using: stored)
        return refreshed.accessToken
    }

    /// Coalesces concurrent refresh calls (e.g. quota check + upload chunk hitting 401 simultaneously)
    /// so we never race multiple refresh requests against Google's token endpoint.
    private func deduplicatedRefresh(using stored: OAuthTokenBundle) async throws -> OAuthTokenBundle {
        if let existingTask = inFlightRefreshTask {
            return try await existingTask.value
        }
        guard let refreshToken = stored.refreshToken, !refreshToken.isEmpty else {
            try? credentialStore.deleteSecret(forKey: tokenKeychainKey)
            throw VeloError.oauthTestingTokenExpired
        }
        let task = Task<OAuthTokenBundle, Error> {
            try await self.performRefreshRequest(refreshToken: refreshToken, previousBundle: stored)
        }
        self.inFlightRefreshTask = task
        defer { self.inFlightRefreshTask = nil }

        let refreshed = try await task.value
        try credentialStore.saveCodable(refreshed, forKey: tokenKeychainKey)
        return refreshed
    }

    /// Disconnects the Google account locally and revokes tokens without deleting any user Drive files.
    public func disconnect() async throws {
        if let stored = try? credentialStore.loadCodable(OAuthTokenBundle.self, forKey: tokenKeychainKey) {
            let tokenToRevoke = stored.refreshToken ?? stored.accessToken
            var req = URLRequest(url: URL(string: "https://oauth2.googleapis.com/revoke")!)
            req.httpMethod = "POST"
            req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            req.httpBody = Self.formEncode(["token": tokenToRevoke]).data(using: .utf8)
            _ = try? await urlSession.data(for: req)
        }
        try credentialStore.deleteSecret(forKey: tokenKeychainKey)
        try credentialStore.deleteSecret(forKey: profileKeychainKey)
    }

    public static func buildAuthorizationURL(
        clientID: String,
        redirectURI: String,
        pkce: PKCEChallenge,
        scopes: [String] = GoogleDriveAuthService.minimalScopes
    ) throws -> URL {
        var components = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        components.queryItems = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: scopes.joined(separator: " ")),
            URLQueryItem(name: "code_challenge", value: pkce.codeChallenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: pkce.state),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "consent")
        ]
        guard let url = components.url else {
            throw VeloError.authenticationFailed(reason: "Could not construct Google OAuth URL.")
        }
        return url
    }

    private struct OAuthErrorPayload: Decodable {
        let error: String?
        let error_description: String?
    }

    private func exchangeCodeForTokens(
        code: String,
        clientID: String,
        redirectURI: String,
        codeVerifier: String
    ) async throws -> OAuthTokenBundle {
        var formFields: [String: String] = [
            "client_id": clientID,
            "code": code,
            "code_verifier": codeVerifier,
            "grant_type": "authorization_code",
            "redirect_uri": redirectURI
        ]
        if let secret = oauthConfig.optionalInstalledAppClientSecret, !secret.isEmpty {
            formFields["client_secret"] = secret
        }

        var req = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = Self.formEncode(formFields).data(using: .utf8)

        let (data, response) = try await urlSession.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw VeloError.offline
        }
        guard (200..<300).contains(http.statusCode) else {
            let errObj = try? JSONDecoder().decode(OAuthErrorPayload.self, from: data)
            let detail = [errObj?.error, errObj?.error_description]
                .compactMap { $0 }
                .joined(separator: " — ")
            throw VeloError.authenticationFailed(
                reason: detail.isEmpty ? "Token exchange rejected (HTTP \(http.statusCode))." : detail
            )
        }

        struct TokenResponse: Decodable {
            let access_token: String
            let refresh_token: String?
            let expires_in: Int
            let scope: String?
            let token_type: String?
        }

        let decoded = try JSONDecoder().decode(TokenResponse.self, from: data)
        let existingRefresh = (try? credentialStore.loadCodable(OAuthTokenBundle.self, forKey: tokenKeychainKey))?.refreshToken
        return OAuthTokenBundle(
            accessToken: decoded.access_token,
            refreshToken: decoded.refresh_token ?? existingRefresh,
            expiresAt: Date().addingTimeInterval(TimeInterval(max(60, decoded.expires_in))),
            scope: decoded.scope ?? Self.driveFileScope,
            tokenType: decoded.token_type ?? "Bearer"
        )
    }

    private func performRefreshRequest(
        refreshToken: String,
        previousBundle: OAuthTokenBundle
    ) async throws -> OAuthTokenBundle {
        let clientID = effectiveClientID()
        guard !clientID.isEmpty else {
            throw VeloError.oauthClientNotConfigured
        }

        var formFields: [String: String] = [
            "client_id": clientID,
            "refresh_token": refreshToken,
            "grant_type": "refresh_token"
        ]
        if let secret = oauthConfig.optionalInstalledAppClientSecret, !secret.isEmpty {
            formFields["client_secret"] = secret
        }

        var req = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = Self.formEncode(formFields).data(using: .utf8)

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await urlSession.data(for: req)
        } catch {
            throw VeloError.offline
        }

        guard let http = response as? HTTPURLResponse else {
            throw VeloError.offline
        }

        if http.statusCode == 400 || http.statusCode == 401 {
            let errObj = try? JSONDecoder().decode(OAuthErrorPayload.self, from: data)
            // Clear stale tokens from Keychain so subsequent checks immediately trigger clean re-auth,
            // while keeping ConnectedAccountProfile & dedicatedFolderID intact.
            try? credentialStore.deleteSecret(forKey: tokenKeychainKey)
            if errObj?.error == "invalid_grant" {
                // Google Cloud OAuth "Testing" publishing mode expires refresh tokens after 7 days
                // (or when the user revokes consent / exceeds 100 refresh tokens per account).
                throw VeloError.oauthTestingTokenExpired
            }
            throw VeloError.credentialsRevoked
        }

        guard (200..<300).contains(http.statusCode) else {
            throw VeloError.authenticationFailed(reason: "Token refresh failed (HTTP \(http.statusCode)).")
        }

        struct RefreshResponse: Decodable {
            let access_token: String
            let refresh_token: String?
            let expires_in: Int
            let scope: String?
            let token_type: String?
        }

        let decoded = try JSONDecoder().decode(RefreshResponse.self, from: data)
        return OAuthTokenBundle(
            accessToken: decoded.access_token,
            refreshToken: decoded.refresh_token ?? refreshToken,
            expiresAt: Date().addingTimeInterval(TimeInterval(max(60, decoded.expires_in))),
            scope: decoded.scope ?? previousBundle.scope,
            tokenType: decoded.token_type ?? "Bearer"
        )
    }

    /// Queries user identity strictly through Google Drive v3 `about.get`, which works with ONLY `drive.file` scope!
    private func fetchDriveUserProfile(accessToken: String) async throws -> ConnectedAccountProfile {
        let url = URL(string: "https://www.googleapis.com/drive/v3/about?fields=user(displayName,emailAddress,permissionId)")!
        var req = URLRequest(url: url)
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await urlSession.data(for: req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw VeloError.authenticationFailed(reason: "Could not read Google Drive account details.")
        }

        struct DriveAboutResponse: Decodable {
            struct DriveUser: Decodable {
                let displayName: String?
                let emailAddress: String?
                let permissionId: String?
            }
            let user: DriveUser
        }

        let about = try JSONDecoder().decode(DriveAboutResponse.self, from: data)
        let email = about.user.emailAddress ?? "Google Drive User"
        let name = about.user.displayName ?? email
        let subject = about.user.permissionId ?? email

        return ConnectedAccountProfile(
            provider: .googleDrive,
            accountSubject: subject,
            email: email,
            displayName: name
        )
    }

    private func startLoopbackCallbackServer(expectedState: String) async throws -> (UInt16, Task<[String: String], Error>, NWListener) {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)

        let queue = DispatchQueue(label: "com.velo.oauth.loopback")
        let (callbacks, callback) = AsyncThrowingStream<[String: String], Error>.makeStream(
            bufferingPolicy: .bufferingOldest(1)
        )
        final class CallbackGate: @unchecked Sendable {
            var finished = false
        }
        let gate = CallbackGate()

        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
                let requestText = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let firstLine = requestText.split(separator: "\r\n").first.map(String.init) ?? ""
                let pathPart = firstLine.split(separator: " ").dropFirst().first.map(String.init) ?? "/"

                // Ignore automatic browser /favicon.ico or preconnect requests without OAuth parameters
                if pathPart.hasPrefix("/favicon.ico") {
                    let noContent = "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n"
                    connection.send(content: Data(noContent.utf8), completion: .contentProcessed { _ in
                        connection.cancel()
                    })
                    return
                }

                let comps = URLComponents(string: "http://127.0.0.1\(pathPart)")
                var parsedQuery: [String: String] = [:]
                for item in comps?.queryItems ?? [] {
                    parsedQuery[item.name] = item.value ?? ""
                }

                guard parsedQuery["code"] != nil || parsedQuery["error"] != nil else {
                    connection.cancel()
                    return
                }

                guard let returnedState = parsedQuery["state"],
                      Self.constantTimeEquals(returnedState, expectedState),
                      !gate.finished else {
                    connection.cancel()
                    return
                }
                gate.finished = true
                let finalQuery = parsedQuery

                let isError = finalQuery["error"] != nil
                let heading = isError ? "Sign-In Cancelled" : "Google Authorization Received"
                let bodyCopy = isError
                    ? "Authorization was not completed. Return to Velo to try again."
                    : "Return to Velo to finish connecting Google Drive."

                let html = """
                <!doctype html><html><head><meta charset="utf-8"><title>Velo</title>
                <style>body{font-family:-apple-system,sans-serif;background:#0f1115;color:#f5f7fa;display:grid;place-items:center;height:100vh;margin:0}
                .card{background:#181b22;padding:32px 40px;border-radius:16px;border:1px solid #2b303c;text-align:center;max-width:440px}</style></head>
                <body><div class="card"><h2>\(heading)</h2><p>\(bodyCopy)</p></div></body></html>
                """
                let responseHeader = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n\(html)"
                connection.send(content: Data(responseHeader.utf8), completion: .contentProcessed { _ in
                    connection.cancel()
                    callback.yield(finalQuery)
                    callback.finish()
                })
            }
        }

        let readyPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
            final class OnceGate: @unchecked Sendable {
                var resumed = false
            }
            let gate = OnceGate()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if !gate.resumed, let port = listener.port?.rawValue {
                        gate.resumed = true
                        continuation.resume(returning: port)
                    }
                case .failed(let err):
                    let failure = VeloError.authenticationFailed(reason: err.localizedDescription)
                    callback.finish(throwing: failure)
                    if !gate.resumed {
                        gate.resumed = true
                        continuation.resume(throwing: failure)
                    }
                case .cancelled:
                    callback.finish(throwing: VeloError.authenticationCancelled)
                    if !gate.resumed {
                        gate.resumed = true
                        continuation.resume(throwing: VeloError.authenticationCancelled)
                    }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }

        let callbackTask = Task<[String: String], Error> {
            var iterator = callbacks.makeAsyncIterator()
            guard let query = try await iterator.next() else {
                throw VeloError.authenticationCancelled
            }
            return query
        }

        return (readyPort, callbackTask, listener)
    }

    private static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let aBytes = Array(a.utf8)
        let bBytes = Array(b.utf8)
        guard aBytes.count == bBytes.count else { return false }
        var diff: UInt8 = 0
        for idx in aBytes.indices {
            diff |= (aBytes[idx] ^ bBytes[idx])
        }
        return diff == 0
    }

    private static func formEncode(_ params: [String: String]) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=")
        return params.map { key, val in
            let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let v = val.addingPercentEncoding(withAllowedCharacters: allowed) ?? val
            return "\(k)=\(v)"
        }.sorted().joined(separator: "&")
    }
}
