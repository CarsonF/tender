import Foundation
import Observation
import SwiftUI

/// What a camera sees right now: motion, and labels of objects that are moving.
struct CameraActivity: Equatable {
    var motion = false
    var tracking: [String] = []
    /// Every object Frigate tracks on the camera now, parked ones too (its debug object list).
    var objects: [LiveObject] = []
}

/// An object Frigate tracks right now, from its camera_activity message.
struct LiveObject: Equatable, Identifiable {
    var id: String
    var label: String
    var subLabel: String?
    var score: Double?
    var ratio: Double?
    var area: Double?
    var stationary: Bool

    init?(_ d: [String: Any]) {
        guard let label = d["label"] as? String else { return nil }
        id = d["id"] as? String ?? UUID().uuidString
        // A sub label confirmed by a model shows as "<label>-verified".
        self.label = label.replacingOccurrences(of: "-verified", with: "")
        // camera_activity sends a name; the events feed sends [name, score].
        subLabel = d["sub_label"] as? String ?? (d["sub_label"] as? [Any])?.first as? String
        score = (d["score"] as? NSNumber)?.doubleValue
        ratio = (d["ratio"] as? NSNumber)?.doubleValue
        area = (d["area"] as? NSNumber)?.doubleValue
        stationary = d["stationary"] as? Bool ?? false
    }
}

/// Live state of one configured server.
@Observable @MainActor
final class ServerConnection: Identifiable {
    enum Status: Equatable {
        case connecting
        case online
        case needsSignIn
        case offline(String)
    }

    var server: ServerConfig
    var status: Status = .connecting
    /// The sign-in on the proxy's login page has expired (`ProxyLogin`): Live asks to sign in again.
    var loginExpired = false
    /// True while interactive SSO re-authentication is in progress for this server.
    var signingIn = false
    /// Last error from interactive SSO re-authentication, if any.
    var signInError: String?
    var client: FrigateClient?
    var usingRemote = false
    var version: String?
    /// The signed-in user's role; nil when Frigate runs without authentication.
    var role: String?
    /// Cameras the signed-in user may see; nil when unrestricted or unknown. Frigate's /api/config lists every camera.
    var allowedCameras: Set<String>?
    /// As Frigate's web UI: without authentication everyone is an admin. Viewers watch and
    /// mark reviewed, but switch, delete and change nothing.
    var isAdmin: Bool { (role ?? "admin") == "admin" }
    var config: FrigateConfig? {
        didSet { FrigateFormat.serverTimeFormats[server.id] = config?.timeFormat }
    }
    /// go2rtc stream names, to offer only streams that exist and skip straight to snapshots
    /// for cameras without a restream. Nil until loaded.
    var go2rtcStreams: Set<String>?
    var stats: FrigateStats?
    /// Detection on or off per camera, as the last stats said. Kept apart from `stats` and only set
    /// when it changes: an open tile menu reads it, and every stats refresh would redraw (flash) it.
    private(set) var statsDetect: [String: Bool] = [:]
    var summary: ReviewSummary?
    /// What Frigate noticed needs attention (Frigate 0.19, admins); nil on older servers.
    var notices: [FrigateNotice]?
    /// GenAI can describe review items on request (Frigate 0.19 with a descriptions provider).
    var describesReviewsOnRequest = false
    /// Labels of objects currently being tracked, per camera: from Frigate's websocket while it
    /// is connected (at once, as the web UI), else from the last poll of in-progress events.
    var activeObjects: [String: [String]] {
        guard feedLive else { return polledObjects }
        return activity.mapValues { act in
            var seen = Set<String>()
            return act.objects.map(\.label).filter { seen.insert($0).inserted }
        }
    }
    private var polledObjects: [String: [String]] = [:]
    /// The websocket has sent its first snapshot of tracked objects and is still open.
    private(set) var feedLive = false
    /// Start of the most recent review item, per camera.
    var lastActivity: [String: Date] = [:]
    /// When the config was last fetched; it is fetched again now and then to pick up new cameras.
    private var configLoaded = Date.distantPast
    /// Live motion and tracking per camera, pushed by Frigate over its websocket.
    var activity: [String: CameraActivity] = [:]
    /// Cameras switched on or off at runtime, as Frigate reports over its websocket (or as just
    /// asked); the config's `enabled` until then.
    var cameraEnabled: [String: Bool] = [:]
    /// Detection and recording switched on or off at runtime, the same way.
    var cameraDetect: [String: Bool] = [:]
    var cameraRecord: [String: Bool] = [:]
    /// Switches sent to Frigate and not yet confirmed by its websocket ("<camera>/detect", …).
    var pendingSwitches: Set<String> = []
    /// Classification models' state from Frigate's websocket: "training", "complete", "failed", …
    var modelStates: [String: String] = [:]

    /// Asks Frigate for every model's state; the answer comes as "model_state".
    func requestModelStates() { command("modelState", "") }

    /// Supports custom classification (Frigate 0.17 and later).
    var supportsClassification: Bool {
        isOnline && (version.map { $0.compare("0.17", options: .numeric) != .orderedAscending } ?? false)
    }
    /// Frigate 0.18's profiles on this server, and the active one; empty before 0.18.
    var profiles: [FrigateProfile] = []
    var activeProfile: String?
    /// Frigate's notifications for a camera are paused until this moment.
    var notificationsPausedUntil: [String: Date] = [:]
    private var activitySocket: URLSessionWebSocketTask?
    private var activitySocketTask: Task<Void, Never>?
    nonisolated(unsafe) private var reauthObserver: NSObjectProtocol?

    nonisolated var id: UUID { serverID }
    private let serverID: UUID

    init(server: ServerConfig) {
        self.server = server
        self.serverID = server.id
        let expectedID = server.id
        reauthObserver = NotificationCenter.default.addObserver(
            forName: OAuthAuth.didRequireReauthNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard (note.object as? UUID) == expectedID else { return }
            MainActor.assumeIsolated {
                guard let self else { return }
                self.status = .needsSignIn
                self.client = nil
                self.stopActivityFeed()
            }
        }
    }

    /// Clears stored OIDC tokens immediately and disconnects until the user signs in again.
    func signOutSSO() {
        OAuthAuth.signOut(for: server.id)
        stopActivityFeed()
        client = nil
        status = .needsSignIn
    }

    deinit {
        if let reauthObserver { NotificationCenter.default.removeObserver(reauthObserver) }
    }

    var isOnline: Bool { status == .online }
    var cameras: [CameraConfig] {
        let all = config?.orderedCameras ?? []
        // Admins and viewers see every camera; any other role is limited to its own list.
        guard let allowed = allowedCameras, let role = role, role != "admin", role != "viewer" else { return all }
        return all.filter { allowed.contains($0.name) }
    }

    /// A camera's key in a camera filter that spans servers, "server/camera": two servers can each
    /// have a camera of the same name.
    func cameraKey(_ name: String) -> String { "\(serverID)/\(name)" }

    /// Whether a `cameraKey` names one of this server's cameras.
    func owns(cameraKey key: String) -> Bool { key.hasPrefix("\(serverID)/") }

    /// This server's cameras in a filter of `cameraKey`s; all of them when the filter is empty.
    func cameras(in filter: Set<String>) -> [CameraConfig] {
        cameras.filter { filter.isEmpty || filter.contains(cameraKey($0.name)) }
    }

    /// Zones configured on this server's cameras (all, or only `only` when it names cameras).
    func zones(only: Set<String> = []) -> [String] {
        zones(of: cameras.filter { only.isEmpty || only.contains($0.name) })
    }

    /// Zones configured on this server's cameras in a filter of `cameraKey`s (all when it is empty).
    func zones(in filter: Set<String>) -> [String] { zones(of: cameras(in: filter)) }

    private func zones(of cams: [CameraConfig]) -> [String] {
        Set(cams.flatMap { $0.zones?.keys.map { $0 } ?? [] })
            .sorted { FrigateFormat.prettyName($0).localizedStandardCompare(FrigateFormat.prettyName($1)) == .orderedAscending }
    }

    var lastSeen: Date? {
        get { UserDefaults.standard.object(forKey: "lastSeen.\(server.id)") as? Date }
        set { UserDefaults.standard.set(newValue, forKey: "lastSeen.\(server.id)") }
    }

    func isCameraOnline(_ name: String) -> Bool {
        guard isOnline else { return false }
        guard let fps = stats?.cameras[name]?.cameraFps else { return true }
        return fps > 0
    }

    /// The camera runs: Frigate can switch one off (and on again) without changing its config.
    func isCameraEnabled(_ cam: CameraConfig) -> Bool {
        cameraEnabled[cam.name] ?? cam.enabled ?? true
    }

    /// Switches a camera on or off, as Frigate's own camera menu does (over the websocket).
    func setCameraEnabled(_ cam: CameraConfig, _ on: Bool) {
        guard send(cam, "enabled", on) else { return }
        cameraEnabled[cam.name] = on
    }

    func isDetectEnabled(_ cam: CameraConfig) -> Bool {
        cameraDetect[cam.name] ?? statsDetect[cam.name] ?? cam.detect?.enabled ?? true
    }

    /// Switches object detection on or off, as Frigate's camera toolbar does.
    func setDetectEnabled(_ cam: CameraConfig, _ on: Bool) {
        guard send(cam, "detect", on) else { return }
        cameraDetect[cam.name] = on
    }

    func isRecordEnabled(_ cam: CameraConfig) -> Bool {
        cameraRecord[cam.name] ?? cam.record?.enabled ?? false
    }

    /// Recording is on in the config but switched off now: worth a warning.
    func isRecordSwitchedOff(_ cam: CameraConfig) -> Bool { canSwitchRecording(cam) && !isRecordEnabled(cam) }

    /// Frigate's own push notifications are on for this camera (in the config), so they can be paused.
    func hasNotifications(_ cam: CameraConfig) -> Bool { cam.notifications?.enabled == true }

    /// Paused until then, or nil when notifications run.
    func notificationsPaused(_ cam: CameraConfig) -> Date? {
        notificationsPausedUntil[cam.name].flatMap { $0 > Date() ? $0 : nil }
    }

    /// Pauses Frigate's notifications for a camera for some minutes (0: resume), as its web
    /// interface does.
    func pauseNotifications(_ cam: CameraConfig, minutes: Int) {
        guard command("\(cam.name)/notifications/suspend", String(minutes)) else { return }
        notificationsPausedUntil[cam.name] = minutes > 0 ? Date().addingTimeInterval(Double(minutes) * 60) : nil
    }

    private var servesProfiles: Bool { version.map { $0.compare("0.18", options: .numeric) != .orderedAscending } ?? false }

    /// The active profile's name, for display.
    var activeProfileTitle: String? {
        activeProfile.map { name in profiles.first { $0.name == name }?.title ?? FrigateFormat.prettyName(name) }
    }

    /// Activates a profile (or none), shown at once; Frigate's websocket confirms it.
    func setProfile(_ name: String?) async throws {
        guard let client else { return }
        let before = activeProfile
        activeProfile = name
        do { try await client.setProfile(name) } catch { activeProfile = before; throw error }
    }

    /// Frigate switches recording on only when it is on in the config.
    func canSwitchRecording(_ cam: CameraConfig) -> Bool { cam.record?.enabledInConfig ?? cam.record?.enabled ?? false }

    func setRecordEnabled(_ cam: CameraConfig, _ on: Bool) {
        guard send(cam, "recordings", on) else { return }
        cameraRecord[cam.name] = on
    }

    /// Sends `<camera>/<topic>/set` ON or OFF over Frigate's websocket.
    private func send(_ cam: CameraConfig, _ topic: String, _ on: Bool) -> Bool {
        // Frigate ignores a viewer's switch; showing it as switched would play a camera that is off.
        guard isAdmin, command("\(cam.name)/\(topic)/set", on ? "ON" : "OFF") else { return false }
        let key = "\(cam.name)/\(topic)"
        pendingSwitches.insert(key)
        // Frigate answers within a second; stop waiting after a while so the switch is usable again.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(6))
            self?.pendingSwitches.remove(key)
        }
        return true
    }

    func isSwitchPending(_ cam: CameraConfig, _ topic: String) -> Bool { pendingSwitches.contains("\(cam.name)/\(topic)") }

    /// Sends a command over Frigate's websocket, as its web interface does ("profile/set",
    /// "<camera>/zone/<name>/set", …). False when there is no connection.
    @discardableResult
    func command(_ topic: String, _ payload: String) -> Bool {
        startActivityFeed()
        guard let task = activitySocket,
              let data = try? JSONSerialization.data(withJSONObject: ["topic": topic, "payload": payload, "retain": false]),
              let text = String(data: data, encoding: .utf8) else { return false }
        task.send(.string(text)) { _ in }
        return true
    }

    /// What is wrong with the server, as Frigate's status bar lists it: errors first; empty when all is well.
    struct Problem: Identifiable, Hashable {
        enum Severity: Int { case error, warning }
        let severity: Severity
        let text: String
        var id: String { text }
    }

    var problems: [Problem] {
        guard isOnline, let stats, let config else { return [] }
        // Just started: cameras and the detector are still warming up.
        if let uptime = stats.service?.uptime, uptime < 120 { return [] }
        var out: [Problem] = []
        if stats.service?.retentionUnmet == true {
            out.append(Problem(severity: .error, text: L("The disk is too small to keep recordings as long as set")))
        }
        for (name, det) in stats.detectors.sorted(by: { $0.key < $1.key }) {
            guard let speed = det.inferenceSpeed else { continue }
            if speed > 100 {
                out.append(Problem(severity: .error, text: L("Detector \(name) is very slow (\(Int(speed.rounded())) ms)")))
            } else if speed > 50 {
                out.append(Problem(severity: .warning, text: L("Detector \(name) is slow (\(Int(speed.rounded())) ms)")))
            }
        }
        for cam in config.orderedCameras where isCameraEnabled(cam) {
            guard let s = stats.cameras[cam.name] else { continue }
            if s.cameraFps == 0 {
                out.append(Problem(severity: .error, text: L("\(cam.displayName) is offline")))
            } else if let pct = s.skippedPct, pct >= 5 {
                out.append(Problem(severity: .warning, text: L("\(cam.displayName) skips \(Int(pct.rounded()))% of detections")))
            }
        }
        return out.sorted { $0.severity.rawValue < $1.severity.rawValue }
    }

    /// "6 cameras · v0.18 · Local" or "Offline · last seen 2 days ago".
    var metaLine: String {
        switch status {
        case .connecting: return L("Connecting…")
        case .needsSignIn: return L("Sign-in required")
        case .offline:
            if let lastSeen { return L("Offline · last seen \(FrigateFormat.relative(lastSeen).lowercased())") }
            return L("Offline")
        case .online:
            var parts = [L("\(cameras.count) cameras")]
            if let version { parts.append(FrigateFormat.shortVersion(version)) }
            parts.append(usingRemote ? L("Remote") : L("Local"))
            return parts.joined(separator: " · ")
        }
    }

    var unreviewedAlerts: Int {
        let server = summary?.last24Hours?.unreviewedAlerts ?? 0
        guard let lowered, lowered.until > Date() else { return server }
        return min(server, lowered.alerts)
    }
    var unreviewedDetections: Int {
        let server = summary?.last24Hours?.unreviewedDetections ?? 0
        guard let lowered, lowered.until > Date() else { return server }
        return min(server, lowered.detections)
    }

    /// Counts lowered here as items were marked reviewed, for a little while: the badge drops at
    /// once instead of after the next summary, and a summary loaded meanwhile that does not show
    /// the change yet does not raise it again.
    private var lowered: (alerts: Int, detections: Int, until: Date)?

    /// Lowers the unreviewed counts by these items (those of the last 24 hours not yet reviewed).
    func noteReviewed(_ items: [ReviewItem]) {
        let cutoff = Date().addingTimeInterval(-86400)
        let fresh = items.filter { !$0.hasBeenReviewed && $0.start >= cutoff }
        guard !fresh.isEmpty else { return }
        let alerts = fresh.filter { $0.severity == .alert }.count
        lowered = (max(0, unreviewedAlerts - alerts), max(0, unreviewedDetections - (fresh.count - alerts)),
                   Date().addingTimeInterval(15))
    }

    // MARK: Connecting

    /// A server address that answered and accepted the login.
    private struct Attempt {
        let client: FrigateClient
        let remote: Bool
        let version: String
        let config: FrigateConfig
    }

    private enum Outcome {
        case answered(Attempt)
        case failed(Bool, Error)
        case graceOver
    }

    /// Connects through the home address or the remote one. Both are tried at once: the home
    /// address wins when it answers, and the remote one is taken as soon as the home address
    /// fails, or has not answered within a moment after the remote one did. Away from home a
    /// LAN address often just times out, which used to delay the switch by 20 seconds or more.
    func connect() async {
        if client == nil { status = .connecting }
        var candidates: [(URL, Bool)] = []
        if let u = ServerConfig.normalizedURL(server.url) { candidates.append((u, false)) }
        if let r = server.remoteURL, let u = ServerConfig.normalizedURL(r) { candidates.append((u, true)) }
        guard !candidates.isEmpty else { status = .offline(FrigateError.invalidURL.localizedDescription); return }

        let server = self.server
        var homeError: Error?, remoteError: Error?
        var requiresSignIn = false
        let picked: Attempt? = await withTaskGroup(of: Outcome.self) { group in
            for (url, remote) in candidates {
                group.addTask {
                    do { return .answered(try await Self.attempt(url, remote: remote, server: server)) }
                    catch { return .failed(remote, error) }
                }
            }
            var pending = candidates.count
            var remoteHit: Attempt?
            var homeFailed = !candidates.contains { !$0.1 }
            while let outcome = await group.next() {
                switch outcome {
                case .answered(let a) where !a.remote:
                    group.cancelAll()
                    return a
                case .answered(let a):
                    pending -= 1
                    if homeFailed { group.cancelAll(); return a }
                    remoteHit = a
                    group.addTask {
                        try? await Task.sleep(for: .milliseconds(1500))
                        return .graceOver
                    }
                case .failed(let remote, let error):
                    pending -= 1
                    if remote { remoteError = error } else { homeError = error }
                    if case FrigateError.signInRequired = error { requiresSignIn = true }
                    if case OAuthError.signInRequired = error { requiresSignIn = true }
                    if !remote {
                        homeFailed = true
                        if let remoteHit { group.cancelAll(); return remoteHit }
                    }
                    if pending == 0 && remoteHit == nil { group.cancelAll(); return nil }
                case .graceOver:
                    if let remoteHit { group.cancelAll(); return remoteHit }
                }
            }
            return remoteHit
        }
        if Task.isCancelled { return }
        guard let a = picked else {
            loginExpired = server.webLogin == true && [homeError, remoteError].contains { ($0 as? FrigateError).map(Self.isProxyLogin) == true }
            status = requiresSignIn ? .needsSignIn : .offline(Self.shownError(home: homeError, remote: remoteError).localizedDescription)
            return
        }
        loginExpired = false
        // Another address than before: the event feed must follow it.
        if let old = client, old.baseURL != a.client.baseURL { stopActivityFeed() }
        client = a.client
        usingRemote = a.remote
        version = a.version
        config = a.config
        configLoaded = Date()
        async let streams = try? a.client.go2rtcStreams()
        async let profileReq = a.client.profile()
        go2rtcStreams = await streams
        let profile = await profileReq
        role = profile?.role
        allowedCameras = profile?.allowedCameras
        status = .online
        lastSeen = Date()
        await refresh()
    }

    nonisolated static func isProxyLogin(_ e: FrigateError) -> Bool {
        if case .proxyLogin = e { return true }
        return false
    }

    /// Which error to show when neither address worked. An answer from a server (a refusal, a
    /// sign-in page, a wrong password) says more than one that never came; between two of the
    /// same kind the remote one, since away from home the home address only times out.
    nonisolated static func shownError(home: Error?, remote: Error?) -> Error {
        guard let remote else { return home ?? FrigateError.notFrigate }
        guard let home else { return remote }
        if home is FrigateError && !(remote is FrigateError) { return home }
        return remote
    }

    private nonisolated static func attempt(_ url: URL, remote: Bool, server: ServerConfig) async throws -> Attempt {
        let c = FrigateClient(baseURL: url)
        let v = try await authenticate(client: c, server: server, password: server.password)
        c.version = v
        let config = try await c.config()
        return Attempt(client: c, remote: remote, version: v, config: config)
    }

    /// Checks the server responds, logging in first when credentials are set. Returns the version.
    nonisolated static func authenticate(client: FrigateClient, server: ServerConfig, password: String?) async throws -> String {
        // With Basic auth or a login page the proxy signs in, on every request (`ProxyHeaders`,
        // `ProxyLogin`), and Frigate trusts it.
        if server.signsInAtFrigate, let user = server.username, !user.isEmpty {
            // Probe first: an unauthenticated port, or an OAuth Bearer token, answers without a login.
            do {
                return try await client.version(timeout: 5)
            } catch FrigateError.signInRequired {
                throw FrigateError.signInRequired
            } catch {}
            try await client.login(user: user, password: password ?? "")
        }
        return try await client.version()
    }

    /// One-tap SSO re-authentication when a server's refresh token expired or was revoked,
    /// without losing any saved server settings.
    func signInWithSSO() async {
        guard !signingIn else { return }
        signingIn = true
        signInError = nil
        defer { signingIn = false }
        do {
            var oauthConfig = OAuthAuth.stored(for: server.id)?.config
            if oauthConfig == nil {
                for raw in [server.url, server.remoteURL].compactMap({ $0 }) {
                    guard let url = ServerConfig.normalizedURL(raw) else { continue }
                    if let discovered = await OAuthAuth.discover(for: url) {
                        oauthConfig = discovered
                        break
                    }
                }
            }
            guard let oauthConfig else {
                signInError = OAuthError.discoveryFailed(nil).localizedDescription
                return
            }
            let session = try await OAuthAuth.authorize(config: oauthConfig)
            OAuthAuth.save(session, for: server.id)
            await connect()
        } catch OAuthError.cancelled {
            // Dismissed by user: keep `.needsSignIn` without showing an error.
        } catch {
            signInError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    // MARK: Activity feed

    /// Opens Frigate's websocket for motion and tracked objects, unless it is already open.
    /// The web UI uses the same feed for its red outline and motion dot.
    func startActivityFeed() {
        guard let client, status != .needsSignIn else { return }
        if let task = activitySocket, task.state == .running { return }
        if activitySocketTask != nil { return }
        activitySocketTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let wsURL = client.socketURL("ws")
            let (req, token) = await client.webSocketRequestWithToken(for: wsURL)
            guard !Task.isCancelled, self.client === client, self.status != .needsSignIn else {
                self.activitySocketTask = nil
                return
            }
            let task = client.session.webSocketTask(with: req)
            self.activitySocket = task
            task.resume()
            try? await task.send(.string(#"{"topic":"onConnect","message":""}"#))
            while !Task.isCancelled {
                do {
                    let message = try await task.receive()
                    if case .string(let text) = message { self.handleActivity(text) }
                } catch {
                    if let http = task.response as? HTTPURLResponse,
                       OAuthAuth.applies(to: wsURL), OAuthAuth.isAuthChallenge(http, for: wsURL) {
                        _ = try? await OAuthAuth.refreshAfterUnauthorized(for: wsURL, failedToken: token)
                    }
                    break
                }
            }
            if self.activitySocket === task {
                self.activitySocket = nil
                self.activity = [:]
                self.feedLive = false
            }
            self.activitySocketTask = nil
        }
    }

    func stopActivityFeed() {
        activitySocketTask?.cancel()
        activitySocketTask = nil
        activitySocket?.cancel(with: .goingAway, reason: nil)
        activitySocket = nil
        activity = [:]
        feedLive = false
    }

    /// Frigate sends the tracked objects once on connecting (camera_activity) and then each
    /// change as an "events" message: new, update (e.g. it stopped or started moving) or end.
    /// Kept up to date the same way as Frigate's web UI keeps its red outline.
    private func applyTrackedObjectEvent(_ event: [String: Any]) {
        guard let type = event["type"] as? String, let after = event["after"] as? [String: Any],
              let cam = after["camera"] as? String, let id = after["id"] as? String else { return }
        var act = activity[cam] ?? CameraActivity()
        let index = act.objects.firstIndex { $0.id == id }
        if type == "end" {
            if let index { act.objects.remove(at: index) }
        } else if after["false_positive"] as? Bool == true {
            return
        } else if var obj = LiveObject(after) {
            if let index {
                // camera_activity names an object by its attribute ("dhl" for a car); keep that name.
                obj.label = act.objects[index].label
                act.objects[index] = obj
            } else if !obj.stationary {
                // As the web UI: a new object counts once it moves.
                act.objects.append(obj)
            }
        }
        act.tracking = act.objects.filter { !$0.stationary }.map(\.label)
        if activity[cam] != act { activity[cam] = act }
    }

    /// "<camera>/enabled/state", "<camera>/detect/state" or "<camera>/recordings/state".
    private static func switchState(_ topic: String) -> (String, String)? {
        let parts = topic.split(separator: "/")
        guard parts.count == 3, parts[2] == "state", ["enabled", "detect", "recordings"].contains(parts[1]) else { return nil }
        return (String(parts[0]), String(parts[1]))
    }

    private func handleActivity(_ text: String) {
        guard let data = text.data(using: .utf8),
              let msg = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let topic = msg["topic"] as? String else { return }
        if topic == "camera_activity" {
            guard let payload = (msg["payload"] as? String)?.data(using: .utf8),
                  let cams = try? JSONSerialization.jsonObject(with: payload) as? [String: [String: Any]] else { return }
            var next: [String: CameraActivity] = [:]
            for (cam, info) in cams {
                // The first message after connecting carries each camera's switches.
                // Set only on a change: the camera menus read these, and a write of the same value
                // would still redraw an open menu (it flashes on every activity message).
                if let config = info["config"] as? [String: Any] {
                    if let on = config["enabled"] as? Bool, cameraEnabled[cam] != on { cameraEnabled[cam] = on }
                    if let on = config["detect"] as? Bool, cameraDetect[cam] != on { cameraDetect[cam] = on }
                    if let on = config["record"] as? Bool, cameraRecord[cam] != on { cameraRecord[cam] = on }
                    if let until = (config["notifications_suspended"] as? NSNumber)?.doubleValue {
                        let paused = until > 0 ? Date(timeIntervalSince1970: until) : nil
                        if notificationsPausedUntil[cam] != paused { notificationsPausedUntil[cam] = paused }
                    }
                }
                let objects = info["objects"] as? [[String: Any]] ?? []
                // Moving objects only: a parked car is tracked but not "active".
                let moving = objects.filter { ($0["stationary"] as? Bool) != true }.compactMap { $0["label"] as? String }
                next[cam] = CameraActivity(motion: info["motion"] as? Bool ?? false, tracking: moving,
                                           objects: objects.compactMap(LiveObject.init))
            }
            activity = next
            feedLive = true
        } else if topic == "events", let payload = (msg["payload"] as? String)?.data(using: .utf8),
                  let event = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] {
            applyTrackedObjectEvent(event)
        } else if topic == "model_state", let payload = (msg["payload"] as? String)?.data(using: .utf8),
                  let states = try? JSONSerialization.jsonObject(with: payload) as? [String: String] {
            modelStates.merge(states) { $1 }
        } else if topic == "notices", isAdmin, let payload = (msg["payload"] as? String)?.data(using: .utf8),
                  let list = try? JSONDecoder().decode([FrigateNotice].self, from: payload) {
            // Frigate sends the whole active list after every change.
            if list != notices { notices = list }
        } else if topic == "profile/state", let payload = msg["payload"] as? String {
            activeProfile = payload == "none" || payload.isEmpty ? nil : payload
        } else if topic.hasSuffix("/notifications/suspended"), let payload = msg["payload"] as? String {
            let cam = String(topic.dropLast("/notifications/suspended".count))
            let until = Double(payload) ?? 0
            notificationsPausedUntil[cam] = until > 0 ? Date(timeIntervalSince1970: until) : nil
        } else if let state = msg["payload"] as? String, let (cam, feature) = Self.switchState(topic) {
            pendingSwitches.remove("\(cam)/\(feature)")
            switch feature {
            case "enabled": cameraEnabled[cam] = state == "ON"
            case "detect": cameraDetect[cam] = state == "ON"
            default: cameraRecord[cam] = state == "ON"
            }
        } else if topic.hasSuffix("/motion"), let state = msg["payload"] as? String {
            let cam = String(topic.dropLast("/motion".count))
            guard !cam.contains("/") else { return }
            activity[cam, default: CameraActivity()].motion = state == "ON"
        }
    }

    /// Refreshes the frequently changing state. `reloadConfig` also fetches the config again
    /// (new or renamed cameras); it is fetched anyway when older than five minutes.
    /// Live streams of a camera that go2rtc can play; see `CameraConfig.streams(available:)`.
    func liveStreams(_ camera: CameraConfig, inFrigateOrder: Bool = true) -> [(title: String, name: String)] {
        camera.streams(available: go2rtcStreams, inFrigateOrder: inFrigateOrder)
    }

    func refresh(reloadConfig: Bool = false) async {
        guard let client, status != .needsSignIn else { return }
        // Profiles are a small list: ask every refresh, so one made in the web interface or in
        // the settings shows in Live's switcher at once.
        if servesProfiles, let p = try? await client.profiles() {
            profiles = p.profiles.map { FrigateProfile(name: $0.name, title: $0.title) }
            activeProfile = p.active
        }
        if reloadConfig || Date().timeIntervalSince(configLoaded) > 300 {
            if let fresh = try? await client.config() {
                config = fresh
                configLoaded = Date()
                if let streams = try? await client.go2rtcStreams() { go2rtcStreams = streams }
                if isAdmin && client.serves019 { describesReviewsOnRequest = await client.describesReviewsOnRequest() }
            }
        }
        async let statsReq = try? client.stats()
        async let summaryReq = try? client.reviewSummary()
        let wantsNotices = isAdmin && client.serves019
        async let noticesReq = wantsNotices ? try? client.notices() : nil
        // Tracked objects come over the websocket; poll them only while it is not connected.
        let pollObjects = !feedLive
        async let activeReq = pollObjects ? try? client.activeEvents() : nil
        async let recentReq = try? client.reviews(after: Date().addingTimeInterval(-86400), limit: 200)
        let (s, sum, active, recent, ntc) = await (statsReq, summaryReq, activeReq, recentReq, noticesReq)
        // A cancelled refresh (view went away) says nothing about the server.
        if Task.isCancelled { return }

        if s == nil && sum == nil {
            // Lost the server; try to reconnect next time (or flag an expired SSO sign-in).
            do {
                _ = try await client.version(timeout: 4)
            } catch FrigateError.signInRequired {
                if Task.isCancelled { return }
                status = .needsSignIn
                stopActivityFeed()
                return
            } catch {
                if Task.isCancelled { return }
                if server.webLogin == true, let e = error as? FrigateError, Self.isProxyLogin(e) {
                    loginExpired = true
                    status = .offline(e.localizedDescription)
                } else {
                    status = .offline(L("Not reachable"))
                }
                return
            }
        }
        if status == .needsSignIn { return }
        status = .online
        lastSeen = Date()
        startActivityFeed()
        if let s {
            stats = s
            let detect = s.cameras.compactMapValues(\.detectionEnabled)
            if detect != statsDetect { statsDetect = detect }
        }
        if let sum { summary = sum }
        if let ntc, ntc != notices { notices = ntc }
        if let active {
            var map: [String: [String]] = [:]
            for e in active where map[e.camera]?.contains(e.label) != true {
                map[e.camera, default: []].append(e.label)
            }
            polledObjects = map
        }
        if let recent {
            var map: [String: Date] = [:]
            for r in recent where (map[r.camera] ?? .distantPast) < r.start { map[r.camera] = r.start }
            lastActivity = map
        }
    }
}

@Observable @MainActor
final class AppModel {
    /// "Find similar" on an object's screen: Explore picks it up and shows that search.
    var exploreSimilar: ExploreEntry?

    /// `exports` is a section of its own only on iPad and Mac; on the phone it is a row in Explore.
    enum Tab: Hashable { case live, review, explore, exports, classification, faces, chat, settings, more }
    enum Scope: Hashable, Codable {
        case all
        case server(UUID)
    }

    var servers: [ServerConfig] = [] { didSet { saveServers(); ClientCertificate.update(servers: servers) } }
    var connections: [UUID: ServerConnection] = [:]
    var scope: Scope = .all { didSet { saveScope() } }
    var tab: Tab = .live
    var livePath = NavigationPath() { didSet { if livePath.isEmpty { openCamera = nil } } }
    /// The camera picked in the sidebar (wide layout), so the sidebar can mark it.
    var openCamera: CameraRoute?
    /// A video fills the window (iPad and Mac): the section rail steps aside.
    var immersive = false
    var reviewPath = NavigationPath()
    var explorePath = NavigationPath()
    var exportsPath = NavigationPath()
    var classificationPath = NavigationPath()
    var facesPath = NavigationPath()
    /// Exports deleted in this session (`ExportEntry.id`); lists leave them out, even when a
    /// load that was already under way still returns them.
    var deletedExports: Set<String> = []
    /// Exports being renamed or deleted on the server right now: their tiles show a spinner.
    var busyExports: Set<String> = []
    /// Exports moved to another case in this session (`ExportEntry.id` → case id, "" for none),
    /// until a load from the server shows them there; every exports screen uses them.
    var movedExports: [String: String] = [:]
    /// Export cases made, deleted or renamed here (keyed by ExportCaseEntry.id), until a load
    /// from the server shows the change; every exports screen shows them at once.
    var addedCases: [ExportCaseEntry] = []
    var deletedCases: Set<String> = []
    var renamedCases: [String: String] = [:]
    /// The phone's More tab (exports, chat, settings).
    var morePath = NavigationPath()
    /// Screens pushed on all stacks together: more than when a screen appeared means one was
    /// opened on top of it.
    var navigationDepth: Int {
        livePath.count + reviewPath.count + explorePath.count + exportsPath.count + classificationPath.count
            + facesPath.count + morePath.count
    }
    /// Set by deep links to switch the Review segment (alert, detection, motion).
    var reviewKindRequest: String?
    /// Play the low-resolution live stream in the camera overview instead of snapshots.
    var liveGrid: Bool = UserDefaults.standard.bool(forKey: "liveGrid") {
        didSet { UserDefaults.standard.set(liveGrid, forKey: "liveGrid") }
    }
    /// Also play live tiles on mobile data.
    var liveGridOnCellular: Bool = UserDefaults.standard.bool(forKey: "liveGridOnCellular") {
        didSet { UserDefaults.standard.set(liveGridOnCellular, forKey: "liveGridOnCellular") }
    }
    /// Switch a tile to live video while its camera sees motion or a moving object, like
    /// Frigate's "Automatic live view". On by default.
    var autoLive: Bool = UserDefaults.standard.object(forKey: "autoLive") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoLive, forKey: "autoLive") }
    }
    /// Play recent alerts on Live as short looping clips instead of still images.
    var playAlertPreviews: Bool = UserDefaults.standard.object(forKey: "playAlertPreviews") as? Bool ?? true {
        didSet { UserDefaults.standard.set(playAlertPreviews, forKey: "playAlertPreviews") }
    }
    /// Show the row of recent alerts at the top of Live.
    var showRecentAlerts: Bool = UserDefaults.standard.object(forKey: "showRecentAlerts") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showRecentAlerts, forKey: "showRecentAlerts") }
    }
    /// Keep the screen from dimming and locking while Live is shown (`ScreenAwake`). Off by
    /// default: the screen then times out as the device is set.
    static let keepScreenOnKey = "keepScreenOn"
    var keepScreenOn: Bool = UserDefaults.standard.bool(forKey: AppModel.keepScreenOnKey) {
        didSet {
            UserDefaults.standard.set(keepScreenOn, forKey: AppModel.keepScreenOnKey)
            ScreenAwake.update()
        }
    }
    /// Live tiles show the camera's whole picture in its own shape instead of a 16:10 crop;
    /// wide cameras take two columns and standing ones two rows, as in Frigate's dashboard.
    /// Light, dark or the system's look; dark unless chosen otherwise.
    var appearance: Appearance = Appearance(rawValue: UserDefaults.standard.string(forKey: "appearance") ?? "") ?? .dark {
        didSet {
            UserDefaults.standard.set(appearance.rawValue, forKey: "appearance")
            appearance.apply()
        }
    }
    var tileWholePicture: Bool = UserDefaults.standard.bool(forKey: "tileWholePicture") {
        didSet { UserDefaults.standard.set(tileWholePicture, forKey: "tileWholePicture") }
    }
    /// Tile sizes chosen per camera in a camera group, as Frigate's dashboard keeps its layout
    /// per group in the browser: "<server id>|<group, empty for all>|<camera>" → `TileSize`.
    var tileSizes: [String: String] = UserDefaults.standard.dictionary(forKey: "tileSizes") as? [String: String] ?? [:] {
        didSet { UserDefaults.standard.set(tileSizes, forKey: "tileSizes") }
    }
    func tileSize(server: UUID, group: String?, camera: String) -> TileSize? {
        tileSizes["\(server.uuidString)|\(group ?? "")|\(camera)"].flatMap(TileSize.init(rawValue:))
    }
    func setTileSize(_ size: TileSize?, server: UUID, group: String?, camera: String) {
        tileSizes["\(server.uuidString)|\(group ?? "")|\(camera)"] = size?.rawValue
    }
    /// Live tiles that play with sound, as on Frigate's dashboard (its tile menu and "Unmute
    /// all cameras"): per camera, kept on this device. All tiles are muted by default.
    var tileSound: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "tileSound") ?? []) {
        didSet { UserDefaults.standard.set(Array(tileSound).sorted(), forKey: "tileSound") }
    }
    func hasTileSound(server: UUID, camera: String) -> Bool {
        tileSound.contains("\(server.uuidString)|\(camera)")
    }
    func setTileSound(_ on: Bool, server: UUID, cameras: [String]) {
        var sound = tileSound
        for camera in cameras {
            let key = "\(server.uuidString)|\(camera)"
            if on { sound.insert(key) } else { sound.remove(key) }
        }
        tileSound = sound
    }
    /// What the app draws over live video: on the tiles object icons, the motion dot and
    /// switched-off icons; in a camera's live view the clock, recording status, switched-off chips
    /// and object icons. On by default.
    var liveLabels: Bool = UserDefaults.standard.object(forKey: "liveLabels") as? Bool ?? true {
        didSet { UserDefaults.standard.set(liveLabels, forKey: "liveLabels") }
    }
    /// Whether the overview should show live video right now.
    var showsLiveGrid: Bool { liveGrid && (liveGridOnCellular || !NetworkStatus.shared.isExpensive) }

    /// Which stream live tiles play.
    enum TileStream: String, CaseIterable { case automatic, main, sub }
    var tileStream: TileStream = TileStream(rawValue: UserDefaults.standard.string(forKey: "tileStream") ?? "") ?? .automatic {
        didSet { UserDefaults.standard.set(tileStream.rawValue, forKey: "tileStream") }
    }

    /// Live video in the overview tiles, as one choice (stored in `liveGrid` and `autoLive`).
    enum TileLive: Hashable, CaseIterable { case always, onActivity, off }
    var tileLive: TileLive {
        get { liveGrid ? .always : (autoLive ? .onActivity : .off) }
        set {
            liveGrid = newValue == .always
            autoLive = newValue != .off
        }
    }
    /// Set to open the add-server sheet.
    var showAddServer = false
    /// Review items marked reviewed in this session. Frigate can take a moment before its
    /// review list reflects a change, so screens check this too.
    var reviewedIDs: Set<String> = []

    init() {
        if let data = UserDefaults.standard.data(forKey: "servers"),
           let saved = try? JSONDecoder().decode([ServerConfig].self, from: data) {
            servers = saved
        }
        ClientCertificate.update(servers: servers)  // didSet does not run in init
        if let data = UserDefaults.standard.data(forKey: "scope"),
           let s = try? JSONDecoder().decode(Scope.self, from: data) {
            scope = s
        }
        for s in servers { connections[s.id] = ServerConnection(server: s) }
        if case .server(let id) = scope, !servers.contains(where: { $0.id == id }) { scope = .all }
        // Switching the device between 12- and 24-hour time redraws every time shown.
        NotificationCenter.default.addObserver(forName: NSLocale.currentLocaleDidChangeNotification, object: nil, queue: .main) { _ in
            FrigateFormat.refreshClock()
        }
    }

    private func saveServers() {
        if let data = try? JSONEncoder().encode(servers) { UserDefaults.standard.set(data, forKey: "servers") }
    }
    private func saveScope() {
        if let data = try? JSONEncoder().encode(scope) { UserDefaults.standard.set(data, forKey: "scope") }
    }

    var orderedConnections: [ServerConnection] {
        servers.filter { ScreenshotMode.allowsServer($0.name) }.compactMap { connections[$0.id] }
    }
    var onlineConnections: [ServerConnection] { orderedConnections.filter(\.isOnline) }

    /// Connections in the current Live/History scope.
    var scopedConnections: [ServerConnection] {
        let list: [ServerConnection]
        switch scope {
        case .all: list = orderedConnections
        case .server(let id): list = connections[id].map { [$0] } ?? []
        }
        // Screenshots: only servers with one of the chosen cameras.
        guard ScreenshotMode.cameras != nil else { return list }
        return list.filter { c in c.config.map { $0.cameras.keys.contains(where: ScreenshotMode.allows) } ?? true }
    }

    /// Connections used for Review, which may combine all servers.
    var reviewConnections: [ServerConnection] {
        scopedConnections
    }

    var scopeTitle: String {
        switch scope {
        case .all: return L("All servers")
        case .server(let id): return connections[id]?.server.name ?? L("Server")
        }
    }

    var unreviewedAlerts: Int { reviewConnections.reduce(0) { $0 + $1.unreviewedAlerts } }

    func connection(for id: UUID) -> ServerConnection? { connections[id] }

    /// Online servers with Frigate's GenAI chat.
    /// Servers whose Classification page the app shows (Frigate 0.17+).
    var classificationConnections: [ServerConnection] { scopedConnections.filter(\.supportsClassification) }

    /// Servers with face recognition on: the Face Library applies to them.
    var faceConnections: [ServerConnection] {
        scopedConnections.filter { $0.isOnline && $0.config?.faceRecognition == true }
    }
    var chatConnections: [ServerConnection] {
        scopedConnections.filter { $0.isOnline && $0.config?.supportsChat == true }
    }

    private var chatSessions: [UUID: ChatSession] = [:]
    /// Server picked in the Chat tab while showing all servers.
    var chatServerID: UUID?

    /// The conversation for a server, kept while switching tabs.
    func chatSession(for id: UUID) -> ChatSession {
        if let s = chatSessions[id] { return s }
        let s = ChatSession()
        chatSessions[id] = s
        return s
    }

    func connectAll() async {
        await withTaskGroup(of: Void.self) { group in
            for c in orderedConnections { group.addTask { await c.connect() } }
        }
    }

    private var networkTask: Task<Void, Never>?

    /// The network changed (Wi-Fi to mobile data, another Wi-Fi network): servers with a
    /// remote address pick the home or the remote one again, offline servers retry.
    func networkChanged() {
        networkTask?.cancel()
        networkTask = Task {
            // A change arrives in several steps; act once it has settled.
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            await withTaskGroup(of: Void.self) { group in
                for c in orderedConnections where c.status != .needsSignIn && (!(c.server.remoteURL ?? "").isEmpty || !c.isOnline) {
                    group.addTask { @MainActor in await c.connect() }
                }
            }
        }
    }

    /// `reloadConfig` for user-started refreshes (pull to refresh, returning to the app).
    func refreshAll(reloadConfig: Bool = false) async {
        await withTaskGroup(of: Void.self) { group in
            for c in orderedConnections {
                group.addTask { @MainActor in
                    if c.status == .needsSignIn { return }
                    if c.client == nil || !c.isOnline { await c.connect() } else { await c.refresh(reloadConfig: reloadConfig) }
                }
            }
        }
    }

    // MARK: Editing servers

    func save(_ server: ServerConfig, password: String?) {
        var server = server
        // Before the list changes, which builds the server's Basic header from it (`ProxyHeaders`).
        server.password = password
        if let i = servers.firstIndex(where: { $0.id == server.id }) {
            servers[i] = server
        } else {
            let used = Set(servers.map(\.tintIndex))
            server.tintIndex = (0..<Theme.serverTints.count).first { !used.contains($0) } ?? servers.count
            servers.append(server)
        }
        let conn = ServerConnection(server: server)
        connections[server.id] = conn
        if servers.count == 1 { scope = .server(server.id) }
        Task { await conn.connect() }
    }

    /// Reorders servers; the order is used in every tab.
    func moveServers(from source: IndexSet, to destination: Int) {
        servers.move(fromOffsets: source, toOffset: destination)
    }

    func delete(_ server: ServerConfig) {
        server.password = nil
        ClientCertificate.remove(for: server.id)
        ProxyHeaders.remove(for: server.id)
        if server.webLogin == true { Task { await ProxyLogin.signOut(server) } }
        OAuthAuth.remove(for: server.id)
        servers.removeAll { $0.id == server.id }
        connections[server.id] = nil
        if scope == .server(server.id) { scope = .all }
    }
}
