import Foundation
import Security

/// A client certificate (a .p12 file) for a server behind a proxy that asks for one (mutual TLS,
/// such as Cloudflare's mTLS or nginx with `ssl_verify_client`). One per server, in the Keychain
/// next to the password. It is offered to the hosts of that server (its address and its remote
/// address) only when they ask for a certificate; other servers never see it. With push
/// notifications on, the server's subscription holds a copy for the notification extension
/// (`PushShared.Subscription`), which `PushManager.sync` keeps up to date and removes.
enum ClientCertificate {
    enum ImportError: LocalizedError {
        case wrongPassword, invalid, unreadable, inKeychain, notSaved(OSStatus)

        var errorDescription: String? {
            switch self {
            case .wrongPassword: return L("Wrong password for this certificate.")
            case .invalid: return L("This file does not hold a certificate with its private key.")
            case .unreadable: return L("The file could not be read. If it is in iCloud Drive or another cloud folder, check that it can be downloaded.")
            case .inKeychain: return L("This certificate is already in the Mac's keychain. Remove it in Keychain Access, then add it again.")
            case .notSaved(let status): return L("The certificate could not be saved in the Keychain (error \(String(status))).")
            }
        }
    }

    /// Reads a .p12 file picked in Files. One in iCloud Drive or another cloud provider may not be
    /// on the device yet; a coordinated read has the provider download it first.
    static func readPicked(_ url: URL) async throws -> Data {
        try await Task.detached {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            var coordinatorError: NSError?
            var result: Result<Data, Error> = .failure(ImportError.unreadable)
            NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinatorError) { local in
                result = Result { try Data(contentsOf: local) }
            }
            guard coordinatorError == nil, let data = try? result.get() else { throw ImportError.unreadable }
            return data
        }.value
    }

    /// The identity in a .p12 file. `certificate` is the certificate it holds, when known from an
    /// earlier import: macOS 14 adds what it imports to the login keychain, and a later import of
    /// the same file then fails as a duplicate, so the copy there is used instead.
    static func identity(p12: Data, password: String, certificate: Data? = nil) throws -> SecIdentity {
        var result = importP12(p12, password: password)
        if case .failure(.duplicate) = result {
            if let certificate, let copy = keychainIdentity(certificate) { return copy }
            // Copies that this app's own imports left and no server uses: remove them and try again.
            if removeUnusedCopies() { result = importP12(p12, password: password) }
        }
        switch result {
        case .success(let identity): return identity
        case .failure(.duplicate): throw ImportError.inKeychain
        case .failure(.error(let error)): throw error
        }
    }

    private enum ImportFailure: Error { case duplicate, error(ImportError) }

    /// Imports into memory only where the system can (iOS 18, macOS 15). Before that the Mac also
    /// adds the identity to the login keychain; those copies are noted, so they can be found and
    /// removed again.
    private static func importP12(_ p12: Data, password: String) -> Result<SecIdentity, ImportFailure> {
        var items: CFArray?
        var options: [String: Any] = [kSecImportExportPassphrase as String: password]
        var memoryOnly = false
        if #available(iOS 18.0, macCatalyst 18.0, *) {
            options[kSecImportToMemoryOnly as String] = true
            memoryOnly = true
        }
        let status = SecPKCS12Import(p12 as CFData, options as CFDictionary, &items)
        if status == errSecDuplicateItem { return .failure(.duplicate) }
        // The Mac reports a wrong password as a failed integrity check.
        if status == errSecAuthFailed || status == errSecPkcs12VerifyFailure { return .failure(.error(.wrongPassword)) }
        guard status == errSecSuccess,
              let first = (items as? [[String: Any]])?.first,
              let ref = first[kSecImportItemIdentity as String] else { return .failure(.error(.invalid)) }
        let identity = ref as! SecIdentity
        if !memoryOnly, let der = certificateData(of: identity) {
            copies.withLock { list in if !list.contains(der) { list.append(der) } }
        }
        return .success(identity)
    }

    /// The certificate's name (its common name), for the settings row.
    static func name(of identity: SecIdentity) -> String {
        var cert: SecCertificate?
        SecIdentityCopyCertificate(identity, &cert)
        return cert.flatMap { SecCertificateCopySubjectSummary($0) as String? } ?? L("Client certificate")
    }

    private static func certificateData(of identity: SecIdentity) -> Data? {
        var cert: SecCertificate?
        SecIdentityCopyCertificate(identity, &cert)
        return cert.map { SecCertificateCopyData($0) as Data }
    }

    // MARK: Copies in the login keychain (macOS 14)

    /// Certificates (DER) whose identity an import added to the keychain. Certificates are public.
    private static let copies = StoredList(key: "clientCertificateKeychainCopies")

    /// Identities in the keychains this app sees: its own and, on the Mac, the login keychain,
    /// where imports before macOS 15 put them.
    private static func keychainIdentities() -> [SecIdentity] {
        var found: [SecIdentity] = []
        for dataProtection in [true, false] {
            var query: [String: Any] = [
                kSecClass as String: kSecClassIdentity,
                kSecReturnRef as String: true,
                kSecMatchLimit as String: kSecMatchLimitAll,
            ]
            #if targetEnvironment(macCatalyst)
            query[kSecUseDataProtectionKeychain as String] = dataProtection
            #else
            if !dataProtection { break }
            #endif
            var out: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess, let list = out as? [AnyObject] else { continue }
            found += list.map { $0 as! SecIdentity }
        }
        return found
    }

    private static func keychainIdentity(_ certificate: Data) -> SecIdentity? {
        keychainIdentities().first { certificateData(of: $0) == certificate }
    }

    /// Removes the keychain copy of `certificate` that an import added, unless a server other than
    /// `keeping` still uses that certificate. Only copies the app noted itself: never the user's own.
    private static func removeCopy(_ certificate: Data?, keeping: UUID? = nil) {
        guard let certificate, copies.withLock({ $0.contains(certificate) }) else { return }
        let inUse = servers.withLock { $0 }.contains { $0 != keeping && load($0)?.certificate == certificate }
        guard !inUse else { return }
        if let identity = keychainIdentity(certificate) {
            SecItemDelete([kSecClass as String: kSecClassIdentity, kSecValueRef as String: identity] as CFDictionary)
        }
        copies.withLock { $0.removeAll { $0 == certificate } }
    }

    /// Removes the noted copies that no server uses. True when there were any.
    private static func removeUnusedCopies() -> Bool {
        let used = Set(servers.withLock { $0 }.compactMap { load($0)?.certificate })
        let unused = copies.withLock { $0 }.filter { !used.contains($0) }
        for certificate in unused { removeCopy(certificate) }
        return !unused.isEmpty
    }

    // MARK: Stored per server

    /// The .p12, its password and the certificate it holds, in one Keychain item: a new one replaces
    /// the old in a single update, so a failed write leaves the old one as it was.
    private struct Stored: Codable {
        var p12: Data
        var password: String
        var certificate: Data?
    }

    private static func account(_ id: UUID) -> String { id.uuidString + ".client-certificate" }

    private static func load(_ id: UUID) -> Stored? {
        if let data = Keychain.readData(account: account(id)) { return try? PropertyListDecoder().decode(Stored.self, from: data) }
        // Builds of this change before it was reviewed kept the file and its password apart.
        guard let text = Keychain.read(account: id.uuidString + ".p12"), let p12 = Data(base64Encoded: text) else { return nil }
        let stored = Stored(p12: p12, password: Keychain.read(account: id.uuidString + ".p12-password") ?? "")
        if (try? write(stored, for: id)) != nil {
            Keychain.delete(account: id.uuidString + ".p12")
            Keychain.delete(account: id.uuidString + ".p12-password")
        }
        return stored
    }

    private static func write(_ stored: Stored, for id: UUID) throws {
        let data = try PropertyListEncoder().encode(stored)
        // This device only: a certificate is not carried over in a backup or to a new phone.
        let status = Keychain.replace(data, account: account(id), accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly)
        guard status == errSecSuccess else { throw ImportError.notSaved(status) }
        // A build without Keychain access can report success without keeping it.
        guard Keychain.readData(account: account(id)) == data else { throw ImportError.notSaved(errSecItemNotFound) }
    }

    /// Throws when the Keychain does not keep it (a build without Keychain access, for one), so the
    /// connect screen says so instead of saving a server whose certificate is not there. The old
    /// certificate stays until the new one is written.
    static func save(p12: Data, password: String, identity: SecIdentity, for id: UUID) throws {
        let old = load(id)?.certificate
        let new = certificateData(of: identity)
        try write(Stored(p12: p12, password: password, certificate: new), for: id)
        cache.withLock { $0[id] = nil }
        if old != new { removeCopy(old, keeping: id) }
    }

    /// The server's .p12 and its password, for the notification extension, which runs apart from
    /// the app and cannot read the app's Keychain items (`PushShared.Subscription`).
    static func p12(for id: UUID) -> (data: Data, password: String)? {
        load(id).map { ($0.p12, $0.password) }
    }

    static func remove(for id: UUID) {
        let old = load(id)?.certificate
        Keychain.delete(account: account(id))
        cache.withLock { $0[id] = nil }
        removeCopy(old, keeping: id)
    }

    /// The server's certificate, if it has one.
    static func stored(for id: UUID) -> SecIdentity? {
        if let hit = cache.withLock({ $0[id] }) { return hit }
        guard var stored = load(id),
              let identity = try? identity(p12: stored.p12, password: stored.password, certificate: stored.certificate) else { return nil }
        if stored.certificate == nil, let der = certificateData(of: identity) {
            stored.certificate = der
            try? write(stored, for: id)
        }
        cache.withLock { $0[id] = identity }
        return identity
    }

    private static let cache = Locked<[UUID: SecIdentity]>([:])
    /// The saved servers' ids, for the copies still in use.
    private static let servers = Locked<[UUID]>([])

    // MARK: Which host gets which certificate

    /// Host (lowercased) → identity, for the saved servers.
    private static let byHost = Locked<[String: SecIdentity]>([:])

    /// The connect screen's certificate (or none) for the addresses it tests, before anything is
    /// saved. Only the test's own sessions use it; the rest of the app keeps the saved choice.
    /// With no identity, the addresses being tested get no certificate, not the saved server's.
    struct Choice: @unchecked Sendable {
        let identity: SecIdentity?
        let hosts: Set<String>
        /// Fingerprints of the server certificates trusted on the connect screen (`ServerTrust`).
        let trusted: Set<String>
        /// The extra headers chosen on the connect screen (`ProxyHeaders`).
        let headers: [String: String]
        /// Transient OAuth access token obtained on the connect screen before saving.
        let oauthToken: String?
        /// When true, `hosts` use `oauthToken` (or none) instead of any saved OAuth session.
        let overridesOAuth: Bool

        init(_ identity: SecIdentity?, trusted: Set<String> = [], headers: [String: String] = [:],
             oauthToken: String? = nil, overridesOAuth: Bool = false, for urls: [URL]) {
            self.identity = identity
            self.trusted = trusted
            self.headers = headers
            self.oauthToken = oauthToken
            self.overridesOAuth = overridesOAuth
            hosts = Set(urls.compactMap { $0.host?.lowercased() })
        }
    }

    /// Call when the servers change.
    static func update(servers: [ServerConfig]) {
        self.servers.withLock { $0 = servers.map(\.id) }
        ProxyHeaders.update(servers: servers)
        ProxyLogin.update(servers: servers)
        var map: [String: SecIdentity] = [:]
        for server in servers {
            guard let identity = stored(for: server.id) else { continue }
            for host in hosts(of: server.url, server.remoteURL) { map[host] = identity }
        }
        var changed = byHost.withLock { old in
            defer { old = map }
            return old.count != map.count || map.contains { host, identity in old[host] !== identity }
        }
        if ServerTrust.update(servers: servers) { changed = true }
        if OAuthAuth.update(servers: servers) { changed = true }
        // A server's connections are new with its FrigateClient; the recordings proxy keeps its own.
        if changed { HLSProxy.shared.renewSessions() }
    }

    private static func hosts(of raws: String?...) -> [String] {
        raws.compactMap { $0.flatMap(ServerConfig.normalizedURL)?.host?.lowercased() }
    }

    static func identity(forHost host: String, choice: Choice? = nil) -> SecIdentity? {
        let host = host.lowercased()
        if let choice, choice.hosts.contains(host) { return choice.identity }
        return byHost.withLock { $0[host] }
    }

    /// True when requests to `url` carry a certificate, extra headers (`ProxyHeaders`), or OAuth
    /// Bearer token (`OAuthAuth`), or meet a server certificate trusted in the app (`ServerTrust`).
    static func applies(to url: URL) -> Bool {
        (url.host.map { identity(forHost: $0) != nil } ?? false)
            || ServerTrust.applies(to: url)
            || ProxyHeaders.applies(to: url)
            || OAuthAuth.applies(to: url)
    }

    /// The address to give AVFoundation, which cannot present a certificate, accept one trusted in
    /// the app, nor add headers to every request: through `HLSProxy` when the server needs that,
    /// else `url` as it is.
    static func playable(_ url: URL) -> URL {
        applies(to: url) ? HLSProxy.shared.url(for: url) : url
    }

    /// Hosts (lowercased) that asked for a client certificate in a TLS handshake, in this run.
    private static let asking = Locked<Set<String>>([])

    /// A proxy that asks for a client certificate turned the request away before it reached
    /// Frigate: Cloudflare's block page (an HTML 403 from its servers), or nginx's "No required SSL
    /// certificate was sent" (400). Only for a host that asked for a certificate in its handshake:
    /// Cloudflare's other blocks (WAF, country, bots) look the same. Frigate's own 403s (a viewer
    /// on an admin page) are JSON, also when they pass through Cloudflare.
    static func isRefusal(_ http: HTTPURLResponse, body: Data) -> Bool {
        guard let host = http.url?.host?.lowercased(), asking.withLock({ $0.contains(host) }) else { return false }
        let server = (http.value(forHTTPHeaderField: "Server") ?? "").lowercased()
        let html = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased().contains("text/html")
        if http.statusCode == 403 && server.contains("cloudflare") && html { return true }
        return http.statusCode == 400 && String(decoding: body.prefix(2048), as: UTF8.self).contains("SSL certificate")
    }

    /// The answer to an authentication challenge: the certificate when the host asks for one
    /// that we have, the system's handling for everything else.
    /// A server certificate the system does not trust is accepted when the user trusted it (`ServerTrust`).
    static func answer(_ challenge: URLAuthenticationChallenge, choice: Choice? = nil) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let host = challenge.protectionSpace.host
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            let testing = choice.flatMap { $0.hosts.contains(host.lowercased()) ? $0.trusted : nil }
            return ServerTrust.answer(challenge, trusted: testing)
        }
        // A proxy's Basic sign-in, asked by a web view's own requests: the server's user name and
        // password, once (a second ask means they are wrong).
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodHTTPBasic {
            guard challenge.previousFailureCount == 0,
                  let credential = ProxyHeaders.basicCredential(ProxyHeaders.forHost(host, choice: choice)) else { return (.performDefaultHandling, nil) }
            return (.useCredential, credential)
        }
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodClientCertificate else { return (.performDefaultHandling, nil) }
        asking.withLock { _ = $0.insert(host.lowercased()) }
        guard let identity = identity(forHost: host, choice: choice) else { return (.performDefaultHandling, nil) }
        return (.useCredential, URLCredential(identity: identity, certificates: nil, persistence: .forSession))
    }
}

/// Session delegate that presents the client certificate and prevents OAuth-protected requests
/// from silently following redirects to third-party login pages. `shared` for the app's URL
/// sessions; the connect screen's test sessions get one with its choice.
final class ClientCertificateDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    static let shared = ClientCertificateDelegate()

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
        let original = task.originalRequest?.url ?? task.currentRequest?.url
        if OAuthAuth.applies(to: original, choice: choice),
           OAuthAuth.isAuthRedirect(response, originalURL: original) {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

/// A list of values in UserDefaults, behind a lock.
final class StoredList: @unchecked Sendable {
    private let key: String
    private let lock = NSLock()
    init(key: String) { self.key = key }
    func withLock<R>(_ body: (inout [Data]) -> R) -> R {
        lock.lock(); defer { lock.unlock() }
        var list = UserDefaults.standard.array(forKey: key) as? [Data] ?? []
        let before = list
        let result = body(&list)
        if list != before { UserDefaults.standard.set(list, forKey: key) }
        return result
    }
}

/// A value behind a lock.
final class Locked<Value>: @unchecked Sendable {
    private var value: Value
    private let lock = NSLock()
    init(_ value: Value) { self.value = value }
    func withLock<R>(_ body: (inout Value) -> R) -> R {
        lock.lock(); defer { lock.unlock() }
        return body(&value)
    }
}
