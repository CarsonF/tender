import AudioToolbox
import CryptoKit
import SwiftUI
import UIKit
import UserNotifications

/// Native push notifications through the Tender relay (Settings, Push notifications).
///
/// For each server the app makes a key pair, registers a subscription at the relay and gives
/// Frigate the relay's address as a Web Push subscription. Frigate encrypts its notifications
/// for the key, the relay passes them to Apple, and the notification service extension
/// decrypts them. Which cameras notify, the cooldown and pausing stay Frigate's own settings.
@MainActor @Observable
final class PushManager {
    /// Filled in when Frigate has no notification email yet. Frigate only puts it in its push signature
    /// (the VAPID contact) and never mails it; example.com is reserved, so the address belongs to no one.
    static let defaultEmail = "tender@example.com"

    static let shared = PushManager()

    private(set) var subscriptions: [PushShared.Subscription] = PushShared.load()
    private(set) var deviceToken: String?
    private(set) var registrationError: String?
    /// Servers waiting for the relay or Frigate.
    private(set) var busy: Set<UUID> = []
    private(set) var errors: [UUID: String] = [:]
    /// Frigate reads its push subscriptions when it starts: a new one works after a restart.
    private(set) var needsRestart: Set<UUID> = []
    /// A notification's link, opened once the servers are connected.
    var pendingURL: URL?

    private var tokenWaiters: [CheckedContinuation<String?, Never>] = []
    /// Subscriptions the relay no longer knows (it answered a token update with 404).
    private var lost: Set<String> = []

    /// The Tender relay (relay/ in this repo), hosted for every user of the app.
    static let relayURL = URL(string: "https://tender.wiebenieuwenhuis.nl")!

    /// Debug builds get their token from Apple's sandbox, TestFlight and the App Store from production.
    static var environment: String {
        #if DEBUG
        "sandbox"
        #else
        "production"
        #endif
    }

    func subscription(for serverID: UUID) -> PushShared.Subscription? {
        subscriptions.first { $0.serverID == serverID }
    }

    // MARK: Device token

    func didRegister(token: Data) {
        let hex = token.map { String(format: "%02x", $0) }.joined()
        #if DEBUG
        NSLog("Tender push token: \(hex)")
        #endif
        deviceToken = hex
        registrationError = nil
        tokenWaiters.forEach { $0.resume(returning: hex) }
        tokenWaiters = []
        Task { await updateTokens() }
    }

    func didFailToRegister(_ error: Error) {
        registrationError = error.localizedDescription
        tokenWaiters.forEach { $0.resume(returning: nil) }
        tokenWaiters = []
    }

    /// Asks for permission and the device token.
    private func token() async throws -> String {
        let granted = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
        guard granted else { throw PushError.denied }
        if let deviceToken { return deviceToken }
        UIApplication.shared.registerForRemoteNotifications()
        let token = await withCheckedContinuation { continuation in
            tokenWaiters.append(continuation)
            Task {
                try? await Task.sleep(for: .seconds(20))
                if !tokenWaiters.isEmpty {
                    tokenWaiters.forEach { $0.resume(returning: nil) }
                    tokenWaiters = []
                }
            }
        }
        guard let token else { throw PushError.noToken(registrationError) }
        return token
    }

    /// At launch: a fresh device token for the relay, if notifications are on anywhere.
    func start() {
        guard !subscriptions.isEmpty else { return }
        UIApplication.shared.registerForRemoteNotifications()
    }

    /// On the push screen: the device token, if notifications are already allowed.
    func refreshToken() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        if settings.authorizationStatus == .authorized { UIApplication.shared.registerForRemoteNotifications() }
    }

    // MARK: Turning it on and off

    /// What Frigate's own settings still lack before it sends notifications: an email address,
    /// and notifications switched on (for all cameras or at least one).
    struct FrigateSetup: Equatable {
        var email: Bool
        var enable: Bool
    }

    /// Turns notifications on for a server. When Frigate's settings are not ready and the user may
    /// change them (an admin), it stops and returns what is missing, for `setUpFrigate`.
    @discardableResult
    func enable(_ conn: ServerConnection) async -> FrigateSetup? {
        let serverID = conn.server.id
        busy.insert(serverID)
        errors[serverID] = nil
        defer { busy.remove(serverID) }
        do {
            guard let client = conn.client else { throw PushError.offline }
            let relayURL = Self.relayURL
            // Without an email address Frigate sends no notifications at all; without notifications
            // on somewhere it refuses its key.
            let config = try JSONSerialization.jsonObject(with: try await client.data("api/config")) as? [String: Any]
            let notifications = config?["notifications"] as? [String: Any]
            let email = notifications?["email"] as? String
            let cameraOn = ((config?["cameras"] as? [String: Any]) ?? [:]).values.contains { raw in
                let camera = raw as? [String: Any]
                return (camera?["enabled"] as? Bool ?? true) && ((camera?["notifications"] as? [String: Any])?["enabled"] as? Bool ?? false)
            }
            let setup = FrigateSetup(email: email?.isEmpty ?? true, enable: !(notifications?["enabled"] as? Bool ?? false) && !cameraOn)
            if (setup.email || setup.enable) && conn.isAdmin { return setup }
            guard let email, !email.isEmpty else { throw PushError.noEmail }
            let token = try await token()

            // Frigate answers 400 when its notifications are off.
            let vapid: String
            do {
                vapid = try JSONDecoder().decode(String.self, from: try await client.data("api/notifications/pubkey"))
            } catch FrigateError.http(400, _) { throw PushError.frigateOff }

            struct Created: Decodable { var id: String; var secret: String; var endpoint: String }
            guard let created: Created = try await relayRequest(relayURL, "v1/subscriptions", method: "POST", json: [
                "platform": "apns", "environment": Self.environment, "token": token, "vapid": vapid,
            ]) else { throw PushError.relay(201, nil) }

            let key = P256.KeyAgreement.PrivateKey()
            var auth = Data(count: 16)
            _ = auth.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
            var sub = PushShared.Subscription(
                id: created.id, secret: created.secret, relay: relayURL.absoluteString, endpoint: created.endpoint,
                serverID: serverID, serverName: conn.server.name, urls: Self.urls(conn.server),
                privateKey: key.rawRepresentation, auth: auth, token: token, environment: Self.environment,
                cameraNames: Dictionary(conn.cameras.map { ($0.name, $0.displayName) }) { a, _ in a },
                authToken: Self.authToken(conn.server),
                headers: Self.headers(conn.server),
                canPause: conn.isAdmin)
            Self.applyTLS(conn.server, to: &sub)
            do {
                try await client.post("api/notifications/register", json: ["sub": [
                    "endpoint": created.endpoint,
                    "keys": ["p256dh": key.publicKey.x963Representation.base64URL, "auth": auth.base64URL],
                ]])
            } catch {
                await delete(sub)
                throw error
            }
            // One subscription per server: an older one stops at the relay, and Frigate drops it.
            if let old = subscription(for: serverID) { await delete(old) }
            subscriptions.removeAll { $0.serverID == serverID }
            subscriptions.append(sub)
            PushShared.save(subscriptions)
            needsRestart.insert(serverID)
        } catch {
            errors[serverID] = error.localizedDescription
        }
        return nil
    }

    /// Fills in what `enable` found missing in Frigate's settings, as Frigate's own notification
    /// settings save it, then turns notifications on for the server.
    func setUpFrigate(_ conn: ServerConnection, _ setup: FrigateSetup, email: String) async {
        let serverID = conn.server.id
        errors[serverID] = nil
        var node: [String: Any] = [:]
        if setup.email {
            let email = email.trimmingCharacters(in: .whitespaces)
            let parts = email.split(separator: "@", omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[0].isEmpty, parts[1].contains("."), !email.contains(" ") else {
                errors[serverID] = L("Enter a valid email address.")
                return
            }
            node["email"] = email
        }
        if setup.enable { node["enabled"] = true }
        busy.insert(serverID)
        do {
            guard let client = conn.client else { throw PushError.offline }
            try await client.setConfig(["notifications": node], requiresRestart: false,
                                       updateTopic: ConfigTopics.topic(section: "notifications", camera: nil))
        } catch {
            busy.remove(serverID)
            errors[serverID] = error.localizedDescription
            return
        }
        busy.remove(serverID)
        await enable(conn)
    }

    func restartFrigate(_ conn: ServerConnection) async {
        let serverID = conn.server.id
        guard let client = conn.client else { return }
        busy.insert(serverID)
        defer { busy.remove(serverID) }
        do {
            try await client.restart()
            // Done once its API answers again; with many cameras that can take minutes.
            for _ in 0..<120 {
                try? await Task.sleep(for: .seconds(3))
                if (try? await client.version(timeout: 3)) != nil {
                    needsRestart.remove(serverID)
                    break
                }
            }
            await conn.refresh(reloadConfig: true)
        } catch {
            errors[serverID] = error.localizedDescription
        }
    }

    /// The relay forgets the subscription, so Frigate's next notification gets "gone" and
    /// Frigate removes it too.
    func disable(_ serverID: UUID) async {
        guard let sub = subscription(for: serverID) else { return }
        busy.insert(serverID)
        defer { busy.remove(serverID) }
        await delete(sub)
        subscriptions.removeAll { $0.id == sub.id }
        PushShared.save(subscriptions)
        errors[serverID] = nil
    }

    private func delete(_ sub: PushShared.Subscription) async {
        guard let url = URL(string: sub.relay) else { return }
        let _: Empty? = try? await relayRequest(url, "v1/subscriptions/\(sub.id)", method: "DELETE", secret: sub.secret)
    }

    /// Keeps what the extension needs current (names, addresses, camera names, the sign-in
    /// cookie, the certificates), and drops servers that were removed.
    func sync(_ model: AppModel) async {
        let servers = model.servers
        var changed = false
        for (i, sub) in subscriptions.enumerated() {
            guard let server = servers.first(where: { $0.id == sub.serverID }) else { continue }
            var updated = sub
            updated.serverName = server.name
            updated.urls = Self.urls(server)
            if let conn = model.connections[server.id] {
                let cameras = conn.cameras
                if !cameras.isEmpty { updated.cameraNames = Dictionary(cameras.map { ($0.name, $0.displayName) }) { a, _ in a } }
                if let token = Self.authToken(server) { updated.authToken = token }
                // The role is known once connected.
                if case .online = conn.status { updated.canPause = conn.isAdmin }
            }
            updated.headers = Self.headers(server)
            Self.applyTLS(server, to: &updated)
            if updated != sub {
                subscriptions[i] = updated
                changed = true
            }
        }
        for sub in subscriptions where !servers.contains(where: { $0.id == sub.serverID }) {
            await delete(sub)
            subscriptions.removeAll { $0.id == sub.id }
            changed = true
        }
        if changed { PushShared.save(subscriptions) }
        await renew(model)
    }

    /// A subscription at another relay than the app's (early test versions had their own) or one
    /// the relay lost is made again at the app's relay once its server is connected.
    private func renew(_ model: AppModel) async {
        let stale = subscriptions.filter { $0.relay != Self.relayURL.absoluteString || lost.contains($0.id) }
        for sub in stale {
            guard let conn = model.connections[sub.serverID], conn.client != nil, !busy.contains(sub.serverID) else { continue }
            lost.remove(sub.id)
            await enable(conn)
        }
    }

    /// The headers the notification extension sends: the server's extra headers and the cookies of
    /// its sign-in on a proxy's login page.
    private static func headers(_ server: ServerConfig) -> [String: String]? {
        var h = ProxyHeaders.all(for: server)
        if let cookie = ProxyLogin.header(for: server) { h["Cookie"] = cookie }
        return h.isEmpty ? nil : h
    }

    /// Frigate's sign-in cookie for the server, when it has auth on.
    private static func authToken(_ server: ServerConfig) -> String? {
        urls(server).compactMap(URL.init(string:))
            .flatMap { HTTPCookieStorage.shared.cookies(for: $0) ?? [] }
            .first { $0.name == "frigate_token" }?.value
    }

    private func updateTokens() async {
        guard let deviceToken else { return }
        for (i, sub) in subscriptions.enumerated() where sub.token != deviceToken {
            // One at another relay is made again at the app's own, with this token (`renew`).
            guard sub.relay == Self.relayURL.absoluteString, let url = URL(string: sub.relay) else { continue }
            do {
                let _: Empty? = try await relayRequest(url, "v1/subscriptions/\(sub.id)", method: "PUT", secret: sub.secret,
                                                       json: ["token": deviceToken, "environment": Self.environment])
                subscriptions[i].token = deviceToken
            } catch PushError.relay(404, _) {
                lost.insert(sub.id)
            } catch {
                errors[sub.serverID] = error.localizedDescription
            }
        }
        PushShared.save(subscriptions)
    }

    /// What the extension needs to connect where the app does: the server's client certificate
    /// and the server certificates trusted in the app. It runs in its own process, without the
    /// app's Keychain items or its session delegate.
    private static func applyTLS(_ server: ServerConfig, to sub: inout PushShared.Subscription) {
        let certificate = ClientCertificate.p12(for: server.id)
        sub.clientCertificate = certificate?.data
        sub.clientCertificatePassword = certificate?.password
        let trusted = server.trustedCertificates ?? []
        sub.trustedCertificates = trusted.isEmpty ? nil : trusted
    }

    private static func urls(_ server: ServerConfig) -> [String] {
        [server.url, server.remoteURL].compactMap { $0 }.filter { !$0.isEmpty }
    }

    // MARK: Relay requests

    private struct Empty: Decodable {}

    private func relayRequest<T: Decodable>(_ base: URL, _ path: String, method: String, secret: String? = nil,
                                            json: [String: Any]? = nil) async throws -> T? {
        var req = URLRequest(url: base.appending(path: path))
        req.httpMethod = method
        req.timeoutInterval = 15
        if let secret { req.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization") }
        if let json {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: json)
        }
        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let detail = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            throw PushError.relay(status, detail)
        }
        if data.isEmpty { return nil }
        return try JSONDecoder().decode(T.self, from: data)
    }
}

enum PushError: LocalizedError {
    case denied, noToken(String?), offline, frigateOff, noEmail, relay(Int, String?)

    var errorDescription: String? {
        switch self {
        case .denied: return L("Notifications are turned off for Tender in the system settings.")
        case .noToken(let detail): return L("Apple did not give this device a push address.") + (detail.map { " \($0)" } ?? "")
        case .offline: return L("The server is offline.")
        case .frigateOff: return L("Turn on notifications in Frigate's settings first.")
        case .noEmail: return L("Frigate sends notifications only with an email address in its notification settings.")
        case .relay(let code, let detail): return L("The relay returned \(code)\(detail.map { ": \($0)" } ?? "").")
        }
    }
}

private extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

// MARK: App delegate

extension AppDelegate: UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        NotificationActions.registerCategories()
        PushManager.shared.start()
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        PushManager.shared.didRegister(token: deviceToken)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        PushManager.shared.didFailToRegister(error)
    }

    // The completion handler forms, called back on the main thread: with the async forms the system's
    // completion ran off the main thread, and UIKit aborted when a tapped notification opened the app.

    /// Shown while the app is open too.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        DispatchQueue.main.async { completionHandler([.banner, .list, .sound]) }
    }

    /// Tapping one opens its review item; "Mark reviewed" and "Pause for …" are done in the background.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        if let action = NotificationActions.Action(response.actionIdentifier) {
            let target = NotificationActions.Target(info)
            Task { @MainActor in
                if let target { await NotificationActions.perform(action, target) }
                completionHandler()
            }
            return
        }
        let link = info["url"] as? String
        DispatchQueue.main.async {
            if let link, let url = URL(string: link) { PushManager.shared.pendingURL = url }
            completionHandler()
        }
    }
}

// MARK: Settings

/// The push screen: a switch per server.
struct PushSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var confirmRestart: UUID?
    /// The server whose Frigate settings still lack something, and what (see `PushManager.enable`).
    @State private var setupFor: UUID?
    @State private var setup: PushManager.FrigateSetup?
    @State private var askEmail = false
    @State private var askEnable = false
    @State private var email = ""
    @State private var sound = PushShared.sound
    private var push: PushManager { .shared }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                ScreenTitle(text: L("Push notifications"), showsBack: true).padding(.top, 8)
                Text("Frigate sends its notifications through the relay to Apple, encrypted for this device.")
                    .font(.system(size: 13)).foregroundStyle(Theme.textSecondary)

                soundRow.padding(.top, 10)

                SectionLabel(text: L("Servers")).padding(.top, 10)
                ForEach(model.orderedConnections) { conn in
                    serverRow(conn)
                }

                if push.deviceToken == nil, let error = push.registrationError {
                    Text(error)
                        .font(.system(size: 12)).foregroundStyle(Theme.textSecondary).textSelection(.enabled)
                        .padding(.top, 6)
                }
            }
            .padding(.horizontal, 16).readableWidth()
            .padding(.bottom, 24)
        }
        .screenBackground()
        .toolbar(.hidden, for: .navigationBar)
        .task { await push.refreshToken() }
        .alert(L("Restart Frigate?"), isPresented: Binding(get: { confirmRestart != nil }, set: { if !$0 { confirmRestart = nil } })) {
            Button(L("Restart"), role: .destructive) {
                if let id = confirmRestart, let conn = model.connections[id] { Task { await push.restartFrigate(conn) } }
            }
            Button(L("Cancel"), role: .cancel) {}
        } message: {
            Text("Live view, recording and detection stop for about half a minute.")
        }
        .textPrompt(L("Notification email"), isPresented: $askEmail, text: $email, placeholder: L("e.g. example@email.com"),
                    email: true, message: emailMessage, confirm: L("Save")) { finishSetup() }
        .alert(L("Turn on notifications in Frigate?"), isPresented: $askEnable) {
            Button(L("Turn on")) { finishSetup() }
            Button(L("Cancel"), role: .cancel) {}
        } message: {
            Text("Notifications are off in Frigate. Tender turns them on for all cameras; you can turn them off per camera in the server's settings.")
        }
    }

    /// The sound of every notification on this device; choosing one plays it.
    private var soundRow: some View {
        HStack(spacing: 10) {
            Text("Sound").font(.system(size: 16, weight: .semibold))
            Spacer()
            Menu {
                ForEach(PushShared.Sound.allCases, id: \.self) { choice in
                    Button {
                        sound = choice
                        PushShared.sound = choice
                        SoundPreview.play(choice)
                    } label: {
                        if choice == sound { Label(choice.title, systemImage: "checkmark") } else { Text(choice.title) }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(sound.title).font(.system(size: 15, weight: .medium))
                    Image(systemName: "chevron.up.chevron.down").font(.system(size: 11, weight: .semibold))
                }
                .foregroundStyle(Theme.accent)
                .fixedSize()
                .frame(minHeight: 32)
                .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .card()
    }

    private var emailMessage: String {
        // Frigate asks for it (its push sender's contact); the relay does not read it.
        let required = L("Frigate needs an email address before it sends notifications, but it never sends mail to it, so you can keep this one. Tender only saves it in Frigate's settings.")
        return setup?.enable == true ? required + " " + L("Tender also turns on notifications in Frigate, for all cameras.") : required
    }

    /// Frigate's settings were not ready: ask for what is missing, then save it and carry on.
    private func turnOn(_ conn: ServerConnection) async {
        guard let need = await push.enable(conn) else { return }
        setupFor = conn.server.id
        setup = need
        email = PushManager.defaultEmail
        if need.email { askEmail = true } else { askEnable = true }
    }

    private func finishSetup() {
        guard let id = setupFor, let setup, let conn = model.connections[id] else { return }
        Task { await push.setUpFrigate(conn, setup, email: email) }
    }

    private func serverRow(_ conn: ServerConnection) -> some View {
        let id = conn.server.id
        let on = push.subscription(for: id) != nil
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text(conn.server.name).font(.system(size: 16, weight: .semibold))
                Spacer()
                if push.busy.contains(id) {
                    ProgressView().controlSize(.small)
                }
                Toggle("", isOn: Binding(get: { on }, set: { value in
                    Task { value ? await turnOn(conn) : await push.disable(id) }
                }))
                .labelsHidden()
                .disabled(push.busy.contains(id) || (!on && conn.client == nil))
            }
            if let error = push.errors[id] {
                Text(error).font(.system(size: 13)).foregroundStyle(Theme.warning)
            } else if !on && conn.client == nil {
                // Turning on needs the server: the app asks Frigate for its key.
                Group {
                    switch conn.status {
                    case .connecting: Text(L("Connecting…"))
                    case .needsSignIn: Text(L("Sign-in required"))
                    default: Text(L("The server is offline."))
                    }
                }
                .font(.system(size: 13)).foregroundStyle(Theme.textSecondary)
            }
            if on && push.needsRestart.contains(id) {
                Text("Frigate sends notifications to this device after a restart.")
                    .font(.system(size: 13)).foregroundStyle(Theme.textSecondary)
                Button(L("Restart Frigate")) { confirmRestart = conn.server.id }
                    .font(.system(size: 14, weight: .semibold))
                    .disabled(push.busy.contains(id))
            } else if on {
                Button(L("Send test notification")) { _ = conn.command("notification_test", "notification_test") }
                    .font(.system(size: 14, weight: .semibold))
            }
        }
        .padding(14).card()
    }
}

extension PushShared.Sound {
    var title: String {
        switch self {
        case .standard: L("Default")
        case .soft: L("Soft")
        case .chime: L("Chime")
        case .doorbell: L("Doorbell")
        case .ping: L("Ping")
        case .pulse: L("Pulse")
        case .siren: L("Siren")
        case .none: L("No sound")
        }
    }
}

/// Plays a notification sound once, as a system sound: it leaves the audio session and any
/// music alone, and keeps to the silent switch like a notification.
@MainActor
enum SoundPreview {
    private static var ids: [String: SystemSoundID] = [:]

    static func play(_ sound: PushShared.Sound) {
        switch sound {
        case .none: return
        case .standard: AudioServicesPlaySystemSound(1007)
        default:
            guard let file = sound.file, let url = Bundle.main.url(forResource: file, withExtension: nil) else { return }
            var id = ids[file] ?? 0
            if id == 0 {
                AudioServicesCreateSystemSoundID(url as CFURL, &id)
                ids[file] = id
            }
            AudioServicesPlaySystemSound(id)
        }
    }
}
