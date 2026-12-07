import Foundation
import UserNotifications

/// The actions on a review's notification, done in the background without opening the app, as
/// in Frigate's own notifications and camera menu:
/// - "Mark reviewed": Frigate's `reviews/viewed` for the review, open to every user.
/// - "Pause for …": Frigate's pause for the camera, the command its camera menu sends
///   (`<camera>/notifications/suspend`) over the websocket. Frigate takes it only from admins,
///   so only their notifications offer it (`PushShared.Subscription.canPause`).
/// The app signs in to the server as it does when connecting. A pause, and anything that fails,
/// is told in a quiet notification.
enum NotificationActions {
    private static let pausePrefix = "pause-"
    private static let reviewedID = "reviewed"

    enum Action {
        case reviewed
        case pause(minutes: Int)

        init?(_ identifier: String) {
            if identifier == NotificationActions.reviewedID {
                self = .reviewed
            } else if identifier.hasPrefix(NotificationActions.pausePrefix),
                      let minutes = Int(identifier.dropFirst(NotificationActions.pausePrefix.count)) {
                self = .pause(minutes: minutes)
            } else {
                return nil
            }
        }
    }

    struct Target {
        var serverID: UUID
        var camera: String?
        var reviewID: String?

        /// From the notification the service extension made.
        init?(_ info: [AnyHashable: Any]) {
            guard let server = (info["server"] as? String).flatMap(UUID.init(uuidString:)) else { return nil }
            serverID = server
            camera = (info["camera"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            // "<server>/<review id>"
            let prefix = server.uuidString + "/"
            reviewID = (info["review"] as? String).flatMap { $0.hasPrefix(prefix) ? String($0.dropFirst(prefix.count)) : nil }
        }
    }

    enum Failure: LocalizedError {
        case noServer, noAnswer

        var errorDescription: String? {
            switch self {
            case .noServer: return L("The server is no longer in Tender.")
            case .noAnswer: return L("Frigate did not confirm the pause.")
            }
        }
    }

    /// The categories, once at launch: the extension only names one.
    static func registerCategories() {
        let reviewed = UNNotificationAction(identifier: reviewedID, title: L("Mark reviewed"), options: [],
                                            icon: UNNotificationActionIcon(systemImageName: "checkmark.circle"))
        let pauses = PushShared.pauseMinutes.map { minutes in
            UNNotificationAction(identifier: pausePrefix + String(minutes), title: title(minutes), options: [],
                                 icon: UNNotificationActionIcon(systemImageName: "bell.slash"))
        }
        UNUserNotificationCenter.current().setNotificationCategories([
            UNNotificationCategory(identifier: PushShared.reviewCategory, actions: [reviewed], intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: PushShared.pauseCategory, actions: [reviewed] + pauses, intentIdentifiers: [], options: []),
        ])
    }

    private static func title(_ minutes: Int) -> String {
        switch minutes {
        case 30: return L("Pause for 30 minutes")
        case 60: return L("Pause for 1 hour")
        default: return L("Pause for 8 hours")
        }
    }

    @MainActor
    static func perform(_ action: Action, _ target: Target) async {
        switch action {
        case .reviewed:
            guard let reviewID = target.reviewID else { return }
            do {
                try await withServer(target.serverID) { client, _ in try await client.markViewed([reviewID]) }
            } catch {
                await notice(target, L("Could not mark as reviewed: \(error.localizedDescription)"))
            }
        case .pause(let minutes):
            guard let camera = target.camera else { return }
            do {
                let until = try await withServer(target.serverID) { client, _ in
                    try await pause(camera, minutes: minutes, client: client)
                }
                await notice(target, L("Notifications paused until \(FrigateFormat.time(until))"))
            } catch {
                await notice(target, L("Notifications could not be paused: \(error.localizedDescription)"))
            }
        }
    }

    /// A quiet notification in the camera's group; one per camera, so the next replaces it.
    @MainActor
    private static func notice(_ target: Target, _ body: String) async {
        let subs = PushShared.load()
        let sub = subs.first { $0.serverID == target.serverID }
        let content = UNMutableNotificationContent()
        if let camera = target.camera {
            content.title = sub?.cameraNames?[camera] ?? FrigateNames.pretty(camera)
            if subs.count > 1, let sub { content.subtitle = sub.serverName }
        } else {
            content.title = sub?.serverName ?? "Tender"
        }
        content.body = body
        content.threadIdentifier = target.serverID.uuidString + (target.camera.map { "/" + $0 } ?? "")
        let id = "notice/" + target.serverID.uuidString + "/" + (target.camera ?? "")
        try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }

    /// Signed in through the first of the server's addresses where `body` works.
    private static func withServer<T>(_ serverID: UUID, _ body: (FrigateClient, ServerConfig) async throws -> T) async throws -> T {
        guard let data = UserDefaults.standard.data(forKey: "servers"),
              let servers = try? JSONDecoder().decode([ServerConfig].self, from: data),
              let server = servers.first(where: { $0.id == serverID }) else { throw Failure.noServer }
        // The client certificates and proxy headers, also when the app was only started for this.
        ClientCertificate.update(servers: servers)
        let urls = ([server.url] + [server.remoteURL].compactMap { $0 }).compactMap(ServerConfig.normalizedURL)
        var lastError: Error = FrigateError.invalidURL
        for url in urls {
            do {
                let client = FrigateClient(baseURL: url)
                _ = try await ServerConnection.authenticate(client: client, server: server, password: server.password)
                return try await body(client, server)
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    /// Sends the pause and returns until when Frigate pauses.
    private static func pause(_ camera: String, minutes: Int, client: FrigateClient) async throws -> Date {
        let socket = client.session.webSocketTask(with: await client.webSocketRequest(for: client.socketURL("ws")))
        socket.resume()
        defer { socket.cancel(with: .goingAway, reason: nil) }
        let command = try JSONSerialization.data(withJSONObject: ["topic": camera + "/notifications/suspend", "payload": String(minutes), "retain": false])
        try await socket.send(.string(String(decoding: command, as: UTF8.self)))

        // Frigate answers with the camera's new pause time. Without that answer (a viewer, or the
        // camera's notifications are off in Frigate) nothing was paused.
        let sent = Date()
        return try await withThrowingTaskGroup(of: Date.self) { group in
            group.addTask {
                while true {
                    guard case .string(let text) = try await socket.receive(),
                          let message = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                          message["topic"] as? String == camera + "/notifications/suspended",
                          let until = (message["payload"] as? String).flatMap(Double.init) ?? (message["payload"] as? Double),
                          until > sent.timeIntervalSince1970 else { continue }
                    return Date(timeIntervalSince1970: until)
                }
            }
            group.addTask {
                try await Task.sleep(for: .seconds(10))
                throw Failure.noAnswer
            }
            defer { group.cancelAll() }
            guard let until = try await group.next() else { throw Failure.noAnswer }
            return until
        }
    }
}
