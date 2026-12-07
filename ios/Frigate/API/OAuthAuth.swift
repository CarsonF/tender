import AuthenticationServices
import CryptoKit
import Foundation
import Security
import UIKit

/// Discovered or manually configured OIDC / OAuth 2.0 parameters for a server.
struct OAuthConfig: Codable, Equatable, Hashable, Sendable {
    var issuer: String
    var authorizationEndpoint: String
    var tokenEndpoint: String
    var endSessionEndpoint: String?
    var clientId: String
    var scopes: [String]

    /// Host of the issuer URL, for display in the UI.
    var issuerHost: String {
        URL(string: issuer)?.host ?? issuer
    }
}

/// Persisted OAuth 2.0 configuration and tokens for one server, stored in the Keychain.
/// When a refresh token is rejected (`invalid_grant`), the tokens are cleared while the
/// OIDC configuration stays so the user can sign in again with one tap.
struct OAuthSession: Codable, Equatable, Sendable {
    var issuer: String
    var authorizationEndpoint: String
    var tokenEndpoint: String
    var endSessionEndpoint: String?
    var clientId: String
    var scopes: [String]
    var accessToken: String
    var refreshToken: String?
    var expiresAt: Date?

    var config: OAuthConfig {
        OAuthConfig(
            issuer: issuer,
            authorizationEndpoint: authorizationEndpoint,
            tokenEndpoint: tokenEndpoint,
            endSessionEndpoint: endSessionEndpoint,
            clientId: clientId,
            scopes: scopes
        )
    }

    /// True when the session still has an access token or a refresh token to renew it.
    var hasCredentials: Bool {
        !accessToken.isEmpty || !(refreshToken ?? "").isEmpty
    }

    /// True when the access token is missing or expires within `leeway` seconds.
    func needsRefresh(leeway: TimeInterval = 60) -> Bool {
        if accessToken.isEmpty { return true }
        guard let expiresAt else { return false }
        return Date().addingTimeInterval(leeway) >= expiresAt
    }

    init(config: OAuthConfig, accessToken: String, refreshToken: String?, expiresAt: Date?) {
        self.issuer = config.issuer
        self.authorizationEndpoint = config.authorizationEndpoint
        self.tokenEndpoint = config.tokenEndpoint
        self.endSessionEndpoint = config.endSessionEndpoint
        self.clientId = config.clientId
        self.scopes = config.scopes
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
    }
}

enum OAuthError: LocalizedError, Equatable, Sendable {
    case cancelled
    case discoveryFailed(String?)
    case invalidConfiguration
    case authorizationFailed(String)
    case stateMismatch
    case missingCode
    case tokenExchangeFailed(String?)
    case signInRequired

    var errorDescription: String? {
        switch self {
        case .cancelled:
            return L("Sign-in was cancelled.")
        case .discoveryFailed(let detail):
            if let detail, !detail.isEmpty {
                return L("Could not discover SSO configuration: \(detail)")
            }
            return L("Could not discover SSO configuration for this server.")
        case .invalidConfiguration:
            return L("The OIDC issuer URL is not valid.")
        case .authorizationFailed(let detail):
            return L("SSO sign-in failed: \(detail)")
        case .stateMismatch:
            return L("SSO sign-in failed because the state did not match.")
        case .missingCode:
            return L("SSO sign-in did not return an authorization code.")
        case .tokenExchangeFailed(let detail):
            if let detail, !detail.isEmpty {
                return L("Could not complete SSO sign-in: \(detail)")
            }
            return L("Could not complete SSO sign-in.")
        case .signInRequired:
            return L("Sign-in expired. Sign in with SSO again.")
        }
    }
}

/// RFC 9728 protected-resource discovery, OIDC discovery, Authorization Code + PKCE (S256)
/// sign-in via `ASWebAuthenticationSession`, Keychain token persistence, host-to-server lookup,
/// and single-flight token refresh.
enum OAuthAuth {
    static let redirectURI = "frigate://oauth/callback"
    static let callbackScheme = "frigate"
    static let defaultClientId = "tender"
    static let defaultScopes = ["openid", "profile", "email", "offline_access"]

    /// Posted on the main queue with `object` set to the `UUID` of a server whose refresh failed
    /// and now requires interactive re-authentication.
    static let didRequireReauthNotification = Notification.Name("OAuthAuthDidRequireReauth")

    // MARK: - Keychain persistence

    private static func account(_ id: UUID) -> String { id.uuidString + ".oauth" }

    private static let sessionCache = Locked<[UUID: OAuthSession]>([:])

    static func stored(for id: UUID) -> OAuthSession? {
        if let hit = sessionCache.withLock({ $0[id] }) { return hit }
        guard let data = Keychain.readData(account: account(id)),
              let decoded = try? JSONDecoder().decode(OAuthSession.self, from: data) else { return nil }
        sessionCache.withLock { $0[id] = decoded }
        return decoded
    }

    static func save(_ session: OAuthSession, for id: UUID) {
        sessionCache.withLock { $0[id] = session }
        if let data = try? JSONEncoder().encode(session) {
            _ = Keychain.replace(data, account: account(id), accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly)
        }
        if rebuildHostMap() { HLSProxy.shared.renewSessions() }
    }

    static func remove(for id: UUID) {
        sessionCache.withLock { $0[id] = nil }
        Keychain.delete(account: account(id))
        Task { await coordinator.cancelInFlight(for: id) }
        if rebuildHostMap() { HLSProxy.shared.renewSessions() }
    }

    /// Clears access and refresh tokens immediately while keeping the OIDC config for one-tap re-sign-in.
    static func signOut(for id: UUID) {
        Task { await coordinator.cancelInFlight(for: id) }
        guard let existing = stored(for: id) else { return }
        markReauthRequired(for: id, session: existing)
    }

    fileprivate static func commitRefreshed(_ updated: OAuthSession, for id: UUID) -> String {
        sessionCache.withLock { $0[id] = updated }
        if let data = try? JSONEncoder().encode(updated) {
            _ = Keychain.replace(data, account: account(id), accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly)
        }
        return updated.accessToken
    }

    fileprivate static func markReauthRequired(for id: UUID, session: OAuthSession) {
        let cleared = OAuthSession(
            config: session.config,
            accessToken: "",
            refreshToken: nil,
            expiresAt: nil
        )
        sessionCache.withLock { $0[id] = cleared }
        if let data = try? JSONEncoder().encode(cleared) {
            _ = Keychain.replace(data, account: account(id), accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly)
        }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: didRequireReauthNotification, object: id)
        }
    }

    // MARK: - Host lookup

    /// Saved servers, kept so saving or removing an OAuth session updates the host map immediately.
    private static let savedServers = Locked<[ServerConfig]>([])
    /// Host (lowercased) → server ID, only for servers with a stored OAuth session.
    private static let byHost = Locked<[String: UUID]>([:])

    /// Call when the servers change (`ClientCertificate.update` does). Returns true when the set
    /// of hosts using OAuth changed.
    @discardableResult
    static func update(servers: [ServerConfig]) -> Bool {
        savedServers.withLock { $0 = servers }
        return rebuildHostMap()
    }

    @discardableResult
    private static func rebuildHostMap() -> Bool {
        let servers = savedServers.withLock { $0 }
        var map: [String: UUID] = [:]
        for server in servers {
            guard stored(for: server.id) != nil else { continue }
            for raw in [server.url, server.remoteURL] {
                guard let host = raw.flatMap(ServerConfig.normalizedURL)?.host?.lowercased() else { continue }
                map[host] = server.id
            }
        }
        return byHost.withLock { old in
            defer { old = map }
            return old != map
        }
    }

    static func serverID(forHost host: String?) -> UUID? {
        guard let host = host?.lowercased() else { return nil }
        return byHost.withLock { $0[host] }
    }

    /// True when requests to `url` belong to a server configured with OAuth.
    static func applies(to url: URL?, choice: ClientCertificate.Choice? = nil) -> Bool {
        guard let host = url?.host?.lowercased() else { return false }
        if let choice, choice.hosts.contains(host), choice.overridesOAuth {
            return choice.oauthToken != nil
        }
        return byHost.withLock { $0[host] != nil }
    }

    // MARK: - Token access & single-flight refresh

    private static let coordinator = OAuthTokenCoordinator()

    /// Returns a valid Bearer access token for `url`, proactively refreshing if within 60 seconds
    /// of expiry. Returns nil if the host does not use OAuth. Throws `OAuthError.signInRequired`
    /// when OAuth is configured for the host but re-authentication is required.
    static func validToken(for url: URL?, choice: ClientCertificate.Choice? = nil) async throws -> String? {
        guard let host = url?.host?.lowercased() else { return nil }
        if let choice, choice.hosts.contains(host), choice.overridesOAuth {
            return choice.oauthToken
        }
        guard let serverID = byHost.withLock({ $0[host] }) else { return nil }
        return try await coordinator.validToken(for: serverID, certificate: choice)
    }

    /// Returns a valid Bearer access token for a specific server ID, proactively refreshing if needed.
    static func validToken(forServer serverID: UUID, certificate: ClientCertificate.Choice? = nil) async throws -> String? {
        try await coordinator.validToken(for: serverID, certificate: certificate)
    }

    /// Reactively refreshes the token for `url` after an HTTP 401 or auth redirect. Concurrent
    /// calls for the same server coalesce into a single refresh request, and if another caller
    /// already refreshed past `failedToken`, the fresh token is returned without another network call.
    static func refreshAfterUnauthorized(for url: URL?, failedToken: String?, choice: ClientCertificate.Choice? = nil) async throws -> String? {
        guard let host = url?.host?.lowercased() else { return nil }
        if let choice, choice.hosts.contains(host), choice.overridesOAuth {
            return nil
        }
        guard let serverID = byHost.withLock({ $0[host] }) else { return nil }
        return try await coordinator.refreshAfterUnauthorized(for: serverID, failedToken: failedToken, certificate: choice)
    }

    /// Attaches a fresh `Authorization: Bearer <token>` header to `request` when OAuth applies to
    /// its host, returning the applied token (or nil if the host does not use OAuth).
    @discardableResult
    static func apply(to request: inout URLRequest, choice: ClientCertificate.Choice? = nil) async throws -> String? {
        guard let token = try await validToken(for: request.url, choice: choice) else { return nil }
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return token
    }

    // MARK: - Auth response detection

    /// True when an HTTP 3xx redirect points to a different host or an Authentik outpost path,
    /// indicating a reverse proxy auth gate rather than a Frigate endpoint.
    static func isAuthRedirect(_ http: HTTPURLResponse, originalURL: URL?) -> Bool {
        guard (300..<400).contains(http.statusCode),
              let location = http.value(forHTTPHeaderField: "Location"),
              !location.isEmpty else { return false }
        if location.lowercased().contains("/outpost.goauthentik.io/") { return true }
        let resolved = URL(string: location, relativeTo: originalURL)?.absoluteURL
        if let origHost = originalURL?.host?.lowercased(),
           let destHost = resolved?.host?.lowercased(),
           origHost != destHost {
            return true
        }
        return false
    }

    /// True when a response appears to be an HTML document (e.g. an SSO login page).
    static func isHTMLResponse(_ http: HTTPURLResponse, body: Data) -> Bool {
        if let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased(),
           contentType.contains("text/html") {
            return true
        }
        let prefix = String(decoding: body.prefix(512), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return prefix.hasPrefix("<!doctype html") || prefix.hasPrefix("<html")
    }

    /// True when a response to an OAuth-protected request indicates the access token was rejected
    /// or expired (HTTP 401, auth redirect, or an HTML login page).
    static func isAuthChallenge(_ http: HTTPURLResponse, for originalURL: URL?, body: Data? = nil, choice: ClientCertificate.Choice? = nil) -> Bool {
        if http.statusCode == 401 { return true }
        if isAuthRedirect(http, originalURL: originalURL) { return true }
        if let body, applies(to: originalURL, choice: choice), isHTMLResponse(http, body: body) {
            return true
        }
        return false
    }

    // MARK: - RFC 9728 & OIDC Discovery

    /// Parses `resource_metadata="<url>"` from a `WWW-Authenticate` header (RFC 9728 §5.1).
    static func parseResourceMetadataURL(from wwwAuthenticate: String?) -> URL? {
        guard let header = wwwAuthenticate, !header.isEmpty else { return nil }
        // Match quoted or unquoted resource_metadata parameter, case-insensitively.
        let pattern = #"resource_metadata\s*=\s*(?:"([^"]+)"|([^\s,;]+))"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: header, range: NSRange(header.startIndex..., in: header)) else {
            return nil
        }
        let range = match.range(at: 1).location != NSNotFound ? match.range(at: 1) : match.range(at: 2)
        guard let swiftRange = Range(range, in: header),
              let url = URL(string: String(header[swiftRange])),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return nil
        }
        return url
    }

    /// Discovers OIDC configuration for a Frigate server via RFC 9728 Protected Resource Metadata,
    /// followed by OIDC Discovery (`/.well-known/openid-configuration`).
    /// Never follows redirects to HTML login pages.
    static func discover(for serverURL: URL, wwwAuthenticate: String? = nil,
                         certificate: ClientCertificate.Choice? = nil) async -> OAuthConfig? {
        var metadataURLs: [URL] = []
        if let fromHeader = parseResourceMetadataURL(from: wwwAuthenticate) {
            metadataURLs.append(fromHeader)
        }
        if let origin = originURL(of: serverURL) {
            let wellKnown = origin.appendingPathComponent(".well-known/oauth-protected-resource")
            if !metadataURLs.contains(wellKnown) {
                metadataURLs.append(wellKnown)
            }
        }
        guard !metadataURLs.isEmpty else { return nil }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 12
        let headers = ProxyHeaders.forHost(serverURL.host, choice: certificate)
        if !headers.isEmpty { config.httpAdditionalHeaders = headers }
        let session = URLSession(configuration: config, delegate: NoRedirectDelegate(choice: certificate), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        struct ProtectedResourceMetadata: Decodable {
            var authorization_servers: [String]?
            var scopes_supported: [String]?
            var client_id: String?
        }

        for metadataURL in metadataURLs {
            var req = URLRequest(url: metadataURL)
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            guard let (data, response) = try? await session.data(for: req),
                  let http = response as? HTTPURLResponse,
                  http.statusCode == 200,
                  let meta = try? JSONDecoder().decode(ProtectedResourceMetadata.self, from: data),
                  let rawIssuer = meta.authorization_servers?.first?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawIssuer.isEmpty else {
                continue
            }
            let scopes = normalizedScopes(meta.scopes_supported)
            let clientId = normalizedClientId(meta.client_id)
            if let discovered = try? await discoverOIDC(issuer: rawIssuer, clientId: clientId, scopes: scopes, certificate: certificate) {
                return discovered
            }
        }
        return nil
    }

    /// Fetches `<issuer>/.well-known/openid-configuration` and returns a complete `OAuthConfig`.
    static func discoverOIDC(issuer: String, clientId: String? = nil, scopes: [String]? = nil,
                             certificate: ClientCertificate.Choice? = nil) async throws -> OAuthConfig {
        var trimmed = issuer.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard let issuerURL = URL(string: trimmed),
              let scheme = issuerURL.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let discoveryURL = URL(string: trimmed + "/.well-known/openid-configuration") else {
            throw OAuthError.invalidConfiguration
        }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        let delegate = certificate.map { ClientCertificateDelegate(choice: $0) } ?? .shared
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        var req = URLRequest(url: discoveryURL)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            throw OAuthError.discoveryFailed(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode
            throw OAuthError.discoveryFailed(code.map { "HTTP \($0)" })
        }

        struct OpenIDConfiguration: Decodable {
            var issuer: String?
            var authorization_endpoint: String
            var token_endpoint: String
            var end_session_endpoint: String?
        }

        guard let oidc = try? JSONDecoder().decode(OpenIDConfiguration.self, from: data),
              let authURL = URL(string: oidc.authorization_endpoint),
              let tokenURL = URL(string: oidc.token_endpoint),
              let authScheme = authURL.scheme?.lowercased(), (authScheme == "http" || authScheme == "https"),
              let tokenScheme = tokenURL.scheme?.lowercased(), (tokenScheme == "http" || tokenScheme == "https") else {
            throw OAuthError.discoveryFailed(nil)
        }

        return OAuthConfig(
            issuer: oidc.issuer?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? trimmed,
            authorizationEndpoint: oidc.authorization_endpoint,
            tokenEndpoint: oidc.token_endpoint,
            endSessionEndpoint: oidc.end_session_endpoint,
            clientId: normalizedClientId(clientId),
            scopes: normalizedScopes(scopes)
        )
    }

    // MARK: - Authorization Code + PKCE (S256)

    /// Runs the interactive system-browser OAuth 2.0 Authorization Code + PKCE (S256) sign-in flow
    /// and exchanges the returned code for tokens.
    static func authorize(config: OAuthConfig, certificate: ClientCertificate.Choice? = nil) async throws -> OAuthSession {
        let codeVerifier = randomBase64URL(byteCount: 48)
        let codeChallenge = Data(SHA256.hash(data: Data(codeVerifier.utf8))).base64URLEncodedString()
        let state = randomBase64URL(byteCount: 32)

        guard var comps = URLComponents(string: config.authorizationEndpoint) else {
            throw OAuthError.invalidConfiguration
        }
        var items = comps.queryItems ?? []
        items += [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: config.clientId),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "scope", value: config.scopes.joined(separator: " ")),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: codeChallenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
        ]
        comps.queryItems = items
        guard let authURL = comps.url else { throw OAuthError.invalidConfiguration }

        let callbackURL = try await runWebAuthSession(url: authURL)
        let callbackItems = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func param(_ name: String) -> String? { callbackItems.first { $0.name == name }?.value }

        if let errorCode = param("error"), !errorCode.isEmpty {
            let detail = param("error_description")?.nilIfEmpty ?? errorCode
            throw OAuthError.authorizationFailed(detail)
        }
        guard param("state") == state else { throw OAuthError.stateMismatch }
        guard let code = param("code"), !code.isEmpty else { throw OAuthError.missingCode }

        return try await exchangeAuthorizationCode(code, codeVerifier: codeVerifier, config: config, certificate: certificate)
    }

    @MainActor
    private static func runWebAuthSession(url: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            WebAuthSessionRunner.start(url: url, callbackScheme: callbackScheme, continuation: continuation)
        }
    }

    private static func exchangeAuthorizationCode(_ code: String, codeVerifier: String,
                                                  config: OAuthConfig, certificate: ClientCertificate.Choice?) async throws -> OAuthSession {
        guard let tokenURL = URL(string: config.tokenEndpoint) else { throw OAuthError.invalidConfiguration }
        let params: [(String, String)] = [
            ("grant_type", "authorization_code"),
            ("client_id", config.clientId),
            ("code", code),
            ("redirect_uri", redirectURI),
            ("code_verifier", codeVerifier),
        ]
        let response = try await postTokenRequest(url: tokenURL, params: params, certificate: certificate)
        let expiresAt = response.expires_in.map { Date().addingTimeInterval($0) } ?? jwtExpiration(response.access_token)
        return OAuthSession(
            config: config,
            accessToken: response.access_token,
            refreshToken: response.refresh_token?.nilIfEmpty,
            expiresAt: expiresAt
        )
    }

    fileprivate struct TokenResponse: Decodable {
        var access_token: String
        var refresh_token: String?
        var expires_in: Double?
        var token_type: String?
    }

    fileprivate struct TokenErrorResponse: Decodable {
        var error: String?
        var error_description: String?
    }

    fileprivate enum RefreshFailure: Error {
        case invalidGrant(String?)
        case transient(Error)
    }

    fileprivate static func postTokenRequest(url: URL, params: [(String, String)],
                                             certificate: ClientCertificate.Choice?) async throws -> TokenResponse {
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = 15
        sessionConfig.timeoutIntervalForResource = 20
        let delegate = certificate.map { ClientCertificateDelegate(choice: $0) } ?? .shared
        let session = URLSession(configuration: sessionConfig, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = formEncoded(params)

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw OAuthError.tokenExchangeFailed(nil)
        }
        guard (200..<300).contains(http.statusCode) else {
            let errObj = try? JSONDecoder().decode(TokenErrorResponse.self, from: data)
            let detail = errObj?.error_description?.nilIfEmpty ?? errObj?.error?.nilIfEmpty ?? "HTTP \(http.statusCode)"
            throw OAuthError.tokenExchangeFailed(detail)
        }
        guard let token = try? JSONDecoder().decode(TokenResponse.self, from: data),
              !token.access_token.isEmpty else {
            throw OAuthError.tokenExchangeFailed(nil)
        }
        return token
    }

    fileprivate static func postRefreshRequest(session oauth: OAuthSession, refreshToken: String,
                                               certificate: ClientCertificate.Choice?) async -> Result<TokenResponse, RefreshFailure> {
        guard let tokenURL = URL(string: oauth.tokenEndpoint) else {
            return .failure(.invalidGrant("invalid token endpoint"))
        }
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = 15
        sessionConfig.timeoutIntervalForResource = 20
        let delegate = certificate.map { ClientCertificateDelegate(choice: $0) } ?? .shared
        let urlSession = URLSession(configuration: sessionConfig, delegate: delegate, delegateQueue: nil)
        defer { urlSession.invalidateAndCancel() }

        var req = URLRequest(url: tokenURL)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = formEncoded([
            ("grant_type", "refresh_token"),
            ("client_id", oauth.clientId),
            ("refresh_token", refreshToken),
        ])

        do {
            let (data, response) = try await urlSession.data(for: req)
            guard let http = response as? HTTPURLResponse else {
                return .failure(.transient(OAuthError.tokenExchangeFailed(nil)))
            }
            if (200..<300).contains(http.statusCode) {
                guard let parsed = try? JSONDecoder().decode(TokenResponse.self, from: data),
                      !parsed.access_token.isEmpty else {
                    return .failure(.transient(OAuthError.tokenExchangeFailed(nil)))
                }
                return .success(parsed)
            }
            let errObj = try? JSONDecoder().decode(TokenErrorResponse.self, from: data)
            let code = errObj?.error?.lowercased() ?? ""
            let detail = errObj?.error_description?.nilIfEmpty ?? errObj?.error?.nilIfEmpty
            let fatalErrors: Set<String> = ["invalid_grant", "invalid_client", "unauthorized_client", "access_denied", "invalid_token"]
            if http.statusCode == 400 || http.statusCode == 401 || fatalErrors.contains(code) {
                return .failure(.invalidGrant(detail))
            }
            return .failure(.transient(OAuthError.tokenExchangeFailed(detail ?? "HTTP \(http.statusCode)")))
        } catch {
            return .failure(.transient(error))
        }
    }

    // MARK: - Helpers

    private static func originURL(of url: URL) -> URL? {
        guard let scheme = url.scheme, let host = url.host else { return nil }
        var comps = URLComponents()
        comps.scheme = scheme
        comps.host = host
        comps.port = url.port
        return comps.url
    }

    static func normalizedClientId(_ raw: String?) -> String {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? defaultClientId : trimmed
    }

    static func normalizedScopes(_ raw: [String]?) -> [String] {
        var list = (raw ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if list.isEmpty { return defaultScopes }
        if !list.contains("openid") { list.insert("openid", at: 0) }
        var seen = Set<String>()
        return list.filter { seen.insert($0).inserted }
    }

    /// Strict `application/x-www-form-urlencoded` encoding (encodes `+`, `&`, `=`, `/`, `:`, etc.).
    private static func formEncoded(_ params: [(String, String)]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let body = params.map { key, value in
            let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(k)=\(v)"
        }.joined(separator: "&")
        return Data(body.utf8)
    }

    private static func randomBase64URL(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        if status != errSecSuccess {
            for i in 0..<byteCount { bytes[i] = UInt8.random(in: 0...255) }
        }
        return Data(bytes).base64URLEncodedString()
    }

    /// Fallback expiration extraction from a JWT `exp` claim when `expires_in` is omitted.
    fileprivate static func jwtExpiration(_ token: String) -> Date? {
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var payload = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = payload.count % 4
        if remainder != 0 { payload += String(repeating: "=", count: 4 - remainder) }
        guard let data = Data(base64Encoded: payload),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let exp = (obj["exp"] as? NSNumber)?.doubleValue else { return nil }
        return Date(timeIntervalSince1970: exp)
    }
}

/// Coalesces concurrent OAuth token refreshes per server so parallel requests (e.g. camera tiles)
/// never race on a rotating refresh token.
private actor OAuthTokenCoordinator {
    private var inFlight: [UUID: Task<String, Error>] = [:]

    func cancelInFlight(for id: UUID) {
        inFlight[id]?.cancel()
        inFlight[id] = nil
    }

    func validToken(for serverID: UUID, certificate: ClientCertificate.Choice?) async throws -> String? {
        guard let session = OAuthAuth.stored(for: serverID) else { return nil }
        if !session.needsRefresh(leeway: 60) { return session.accessToken }
        return try await refresh(serverID: serverID, certificate: certificate)
    }

    func refreshAfterUnauthorized(for serverID: UUID, failedToken: String?, certificate: ClientCertificate.Choice?) async throws -> String? {
        guard let session = OAuthAuth.stored(for: serverID) else { return nil }
        // If another concurrent request already rotated to a newer valid token, reuse it directly.
        if let failedToken, !session.accessToken.isEmpty, session.accessToken != failedToken, !session.needsRefresh(leeway: 30) {
            return session.accessToken
        }
        return try await refresh(serverID: serverID, certificate: certificate)
    }

    private func refresh(serverID: UUID, certificate: ClientCertificate.Choice?) async throws -> String {
        if let existing = inFlight[serverID] {
            return try await existing.value
        }
        guard let current = OAuthAuth.stored(for: serverID) else {
            throw OAuthError.signInRequired
        }
        guard let refreshToken = current.refreshToken, !refreshToken.isEmpty else {
            OAuthAuth.markReauthRequired(for: serverID, session: current)
            throw OAuthError.signInRequired
        }

        let task = Task<String, Error> {
            let result = await OAuthAuth.postRefreshRequest(session: current, refreshToken: refreshToken, certificate: certificate)
            switch result {
            case .success(let response):
                let nextRefresh = response.refresh_token?.nilIfEmpty ?? refreshToken
                let expiresAt = response.expires_in.map { Date().addingTimeInterval($0) }
                    ?? OAuthAuth.jwtExpiration(response.access_token)
                let updated = OAuthSession(
                    config: current.config,
                    accessToken: response.access_token,
                    refreshToken: nextRefresh,
                    expiresAt: expiresAt
                )
                return OAuthAuth.commitRefreshed(updated, for: serverID)
            case .failure(.invalidGrant):
                OAuthAuth.markReauthRequired(for: serverID, session: current)
                throw OAuthError.signInRequired
            case .failure(.transient(let error)):
                throw error
            }
        }
        inFlight[serverID] = task
        defer { inFlight[serverID] = nil }
        return try await task.value
    }
}

/// URLSession delegate that blocks all HTTP redirects while still answering TLS/mTLS challenges.
/// Used for RFC 9728 protected-resource probing so proxies cannot silently redirect to HTML login pages.
final class NoRedirectDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    private let choice: ClientCertificate.Choice?
    init(choice: ClientCertificate.Choice? = nil) { self.choice = choice }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let (disposition, credential) = ClientCertificate.answer(challenge, choice: choice)
        completionHandler(disposition, credential)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// Runs one `ASWebAuthenticationSession` on the main actor while retaining the session and
/// presentation context provider until completion.
@MainActor
private final class WebAuthSessionRunner: NSObject, ASWebAuthenticationPresentationContextProviding {
    private static var active: [ObjectIdentifier: WebAuthSessionRunner] = [:]

    private var session: ASWebAuthenticationSession?
    private var continuation: CheckedContinuation<URL, Error>?

    static func start(url: URL, callbackScheme: String, continuation: CheckedContinuation<URL, Error>) {
        let runner = WebAuthSessionRunner()
        let id = ObjectIdentifier(runner)
        runner.continuation = continuation
        active[id] = runner

        let session = ASWebAuthenticationSession(url: url, callbackURLScheme: callbackScheme) { callbackURL, error in
            Task { @MainActor in
                runner.finish(id: id, callbackURL: callbackURL, error: error)
            }
        }
        session.presentationContextProvider = runner
        // Share Safari sessions and allow native passkeys (WebAuthn).
        session.prefersEphemeralWebBrowserSession = false
        runner.session = session

        if !session.start() {
            runner.finish(id: id, callbackURL: nil, error: OAuthError.authorizationFailed(L("Could not open the sign-in window.")))
        }
    }

    private func finish(id: ObjectIdentifier, callbackURL: URL?, error: Error?) {
        guard let continuation else { return }
        self.continuation = nil
        self.session = nil
        Self.active[id] = nil

        if let callbackURL {
            continuation.resume(returning: callbackURL)
        } else if let oauthError = error as? OAuthError {
            continuation.resume(throwing: oauthError)
        } else if let authError = error as? ASWebAuthenticationSessionError, authError.code == .canceledLogin {
            continuation.resume(throwing: OAuthError.cancelled)
        } else if let error {
            continuation.resume(throwing: OAuthError.authorizationFailed(error.localizedDescription))
        } else {
            continuation.resume(throwing: OAuthError.cancelled)
        }
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        return activeScene?.keyWindow ?? activeScene?.windows.first { $0.isKeyWindow } ?? activeScene?.windows.first ?? ASPresentationAnchor()
    }
}

private extension Data {
    func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
