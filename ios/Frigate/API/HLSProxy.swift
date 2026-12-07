import Foundation
import Network

/// AVPlayer only plays HEVC over HLS when the sample entry is tagged `hvc1`, while Frigate
/// passes through camera streams tagged `hev1`. This tiny localhost proxy forwards VOD
/// requests to the Frigate server and rewrites the tag in init segments.
///
/// Local URL layout: http://127.0.0.1:<port>/<token>/<hex encoded upstream origin>/vod/...
/// Segment URLs in the playlist are relative, so they resolve through the proxy too. The token
/// is random per launch, so other apps on the device (a Mac especially) cannot use the proxy to
/// reach the server with the app's login cookie or client certificate.
final class HLSProxy: @unchecked Sendable {
    static let shared = HLSProxy()

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "hls-proxy")
    private var port: UInt16 = 0
    /// When the listener last answered a test connection.
    private var lastAlive = Date.distantPast
    private let ready = DispatchSemaphore(value: 0)
    /// For playlists and segments; replaced by `renewSessions`.
    private var session = HLSProxy.makeSession(delegate: ClientCertificateDelegate.shared)
    /// For streamed files; its delegate is each MP4Stream.
    private var streamSession = HLSProxy.makeSession(delegate: MP4StreamRouter.shared)

    private static func makeSession(delegate: URLSessionDelegate) -> URLSession {
        let c = URLSessionConfiguration.default
        c.httpCookieStorage = .shared
        c.timeoutIntervalForRequest = 30
        return URLSession(configuration: c, delegate: delegate, delegateQueue: nil)
    }

    private init() {}

    /// After a client certificate is added, changed or removed: new sessions, so no request goes
    /// over a pooled connection made with the old choice. Requests under way finish on the old ones.
    func renewSessions() {
        queue.async { [self] in
            let old = (session, streamSession)
            session = Self.makeSession(delegate: ClientCertificateDelegate.shared)
            streamSession = Self.makeSession(delegate: MP4StreamRouter.shared)
            old.0.finishTasksAndInvalidate()
            old.1.finishTasksAndInvalidate()
        }
    }

    /// Random per launch; the first path segment of every proxy URL.
    private static let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()

    /// Query item on a proxy URL that becomes the playlist's EXT-X-START.
    private static let startKey = "tender_start"

    /// Returns a URL that plays `upstream` through the proxy, or `upstream` itself if the proxy failed.
    /// With `playlistStart`, the playlist tells the player to begin that many seconds in
    /// (EXT-X-START): it then loads only the video from there, where a seek after opening first
    /// loads the beginning too (2 to 4 times slower to start on a slow connection, measured).
    func url(for upstream: URL, playlistStart: Double? = nil) -> URL {
        guard startIfNeeded(), var comps = Self.local(upstream, port: port) else { return upstream }
        if let playlistStart, playlistStart > 0 {
            comps.queryItems = (comps.queryItems ?? []) + [URLQueryItem(name: Self.startKey, value: String(format: "%.3f", playlistStart))]
        }
        return comps.url ?? upstream
    }

    /// `upstream` as a URL on the proxy listening on `port`.
    private static func local(_ upstream: URL, port: UInt16) -> URLComponents? {
        guard let scheme = upstream.scheme, let host = upstream.host,
              var comps = URLComponents(url: upstream, resolvingAgainstBaseURL: false) else { return nil }
        let origin = "\(scheme)://\(host)\(upstream.port.map { ":\($0)" } ?? "")"
        let hex = origin.utf8.map { String(format: "%02x", $0) }.joined()
        comps.scheme = "http"
        comps.host = "127.0.0.1"
        comps.port = Int(port)
        comps.path = "/\(token)/\(hex)\(comps.path)"
        return comps
    }

    /// A proxy URL that works now. After the app slept, the proxy may listen again on another
    /// port (when the old one was taken); a URL the player still holds is moved to it.
    func refreshed(_ url: URL) -> URL {
        guard url.host == "127.0.0.1", startIfNeeded(),
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        let now = queue.sync { Int(port) }
        guard parts.port != now else { return url }
        parts.port = now
        return parts.url ?? url
    }

    /// Checks the listener after the app was in the background: iOS can take its socket away
    /// without telling it (it still says ready, but nothing connects), so the player got
    /// "Could not connect to the server" until the app was restarted.
    func wake() {
        queue.async { [self] in
            lastAlive = .distantPast
            _ = ensureListening()
        }
    }

    private func startIfNeeded() -> Bool {
        queue.sync { ensureListening() }
    }

    /// Runs on `queue`.
    private func ensureListening() -> Bool {
        do {
            if let l = listener {
                // Trusted for a few seconds after a check; otherwise try to connect to it.
                if Date().timeIntervalSince(lastAlive) < 5 || answers(port) {
                    lastAlive = Date()
                    return true
                }
                listener = nil
                l.cancel()
            }
            // The old port when possible, so URLs the player already holds keep working.
            if port != 0, let old = NWEndpoint.Port(rawValue: port), start(on: old) { lastAlive = Date(); return true }
            let ok = start(on: .any)
            if ok { lastAlive = Date() }
            return ok
        }
    }

    /// Whether something accepts a connection on 127.0.0.1:port within half a second.
    private func answers(_ port: UInt16) -> Bool {
        guard let p = NWEndpoint.Port(rawValue: port) else { return false }
        let conn = NWConnection(host: "127.0.0.1", port: p, using: .tcp)
        let sem = DispatchSemaphore(value: 0)
        var ok = false
        conn.stateUpdateHandler = { state in
            switch state {
            case .ready: ok = true; sem.signal()
            case .failed, .waiting, .cancelled: sem.signal()
            default: break
            }
        }
        conn.start(queue: DispatchQueue(label: "hls-proxy-probe"))
        _ = sem.wait(timeout: .now() + 0.5)
        conn.cancel()
        return ok
    }

    /// Runs on `queue`.
    private func start(on requested: NWEndpoint.Port) -> Bool {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: requested)
        guard let l = try? NWListener(using: params) else { return false }
        l.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
        let sem = DispatchSemaphore(value: 0)
        l.stateUpdateHandler = { [weak self, weak l] state in
            switch state {
            case .ready: sem.signal()
            case .failed, .cancelled:
                sem.signal()
                // iOS takes the socket away while the app is suspended: listen again.
                self?.queue.async {
                    guard let self, let l, self.listener === l else { return }
                    self.listener = nil
                    l.cancel()
                    if let old = NWEndpoint.Port(rawValue: self.port) { _ = self.start(on: old) }
                }
            default: break
            }
        }
        l.start(queue: DispatchQueue(label: "hls-proxy-listener"))
        _ = sem.wait(timeout: .now() + 2)
        guard case .ready = l.state, let p = l.port?.rawValue, p != 0 else { l.cancel(); return false }
        listener = l
        port = p
        return true
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        receiveRequest(conn, buffer: Data())
    }

    private func receiveRequest(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, done, error in
            guard let self else { return }
            var buf = buffer
            if let data { buf.append(data) }
            if let end = buf.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buf[..<end.lowerBound], as: UTF8.self)
                self.respond(conn, head: head)
            } else if done || error != nil || buf.count > 64 * 1024 {
                conn.cancel()
            } else {
                self.receiveRequest(conn, buffer: buf)
            }
        }
    }

    private func respond(_ conn: NWConnection, head: String) {
        let lines = head.components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ") ?? []
        guard parts.count >= 2, var upstream = upstreamURL(for: String(parts[1])) else {
            send(conn, status: "400 Bad Request", headers: [:], body: Data())
            return
        }
        // Our own start position is for the playlist, not for the server.
        var playlistStart: Double?
        if var c = URLComponents(url: upstream, resolvingAgainstBaseURL: false),
           let item = c.queryItems?.first(where: { $0.name == Self.startKey }) {
            playlistStart = item.value.flatMap(Double.init)
            c.queryItems = c.queryItems?.filter { $0.name != Self.startKey }
            if c.queryItems?.isEmpty == true { c.queryItems = nil }
            upstream = c.url ?? upstream
        }
        // A server that wants a client certificate: the player cannot present one, so its media
        // segments come through here too instead of straight from the server.
        let segmentPort: UInt16? = ClientCertificate.applies(to: upstream) ? port : nil
        var req = URLRequest(url: upstream)
        req.httpMethod = parts[0] == "HEAD" ? "HEAD" : "GET"
        for line in lines.dropFirst() {
            let kv = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if kv.count == 2, kv[0].caseInsensitiveCompare("Range") == .orderedSame { req.setValue(kv[1], forHTTPHeaderField: "Range") }
        }
        // Extra headers for a proxy in front of the server (`ProxyHeaders`).
        ProxyHeaders.apply(to: &req)
        let baseReq = req
        let activeSession = session
        let activeStreamSession = streamSession
        Task { [weak self] in
            guard let self else { return }
            var authedReq = baseReq
            let token = try? await OAuthAuth.validToken(for: upstream)
            if let token { authedReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
            // Whole MP4 files (Frigate's exports) can be hundreds of MB: stream them through.
            if upstream.path.hasSuffix(".mp4") && !upstream.path.contains("/init") {
                MP4Stream(conn: conn, request: authedReq, sentToken: token, session: activeStreamSession, queue: self.queue).start()
                return
            }
            await self.forwardData(conn: conn, request: authedReq, upstream: upstream, sentToken: token,
                                   playlistStart: playlistStart, segmentPort: segmentPort, session: activeSession)
        }
    }

    private func forwardData(conn: NWConnection, request: URLRequest, upstream: URL, sentToken: String?,
                             playlistStart: Double?, segmentPort: UInt16?, session: URLSession) async {
        var req = request
        var result = try? await session.data(for: req)
        if let http = result?.1 as? HTTPURLResponse,
           OAuthAuth.applies(to: upstream),
           OAuthAuth.isAuthChallenge(http, for: upstream, body: result?.0),
           let fresh = try? await OAuthAuth.refreshAfterUnauthorized(for: upstream, failedToken: sentToken) {
            req.setValue("Bearer \(fresh)", forHTTPHeaderField: "Authorization")
            result = try? await session.data(for: req)
        }
        guard let (data, response) = result, let http = response as? HTTPURLResponse else {
            send(conn, status: "502 Bad Gateway", headers: [:], body: Data())
            return
        }
        var body = data
        let path = upstream.path
        if (200..<300).contains(http.statusCode) {
            if path.hasSuffix(".mp4") && path.contains("/init") {
                body = MP4Patch.hev1ToHvc1(body)
            } else if path.hasSuffix(".m3u8"), let text = String(data: body, encoding: .utf8) {
                // Only the small init segment needs patching. Point media segments straight at the
                // server so the player streams them without the proxy buffering each one.
                let base = upstream.deletingLastPathComponent()
                var lines = text.components(separatedBy: "\n").map { line -> String in
                    let t = line.trimmingCharacters(in: .whitespaces)
                    guard !t.isEmpty, !t.hasPrefix("#"), !t.contains("://"),
                          let abs = URL(string: t, relativeTo: base)?.absoluteURL else { return line }
                    if let segmentPort { return Self.local(abs, port: segmentPort)?.url?.absoluteString ?? abs.absoluteString }
                    return abs.absoluteString
                }
                // Not PRECISE: from the start of the piece holding that moment, at most a few
                // seconds early. Exact took over 20 s to start on a slow connection.
                if let playlistStart, let first = lines.firstIndex(where: { $0.hasPrefix("#EXTM3U") }) {
                    lines.insert(String(format: "#EXT-X-START:TIME-OFFSET=%.3f", playlistStart), at: first + 1)
                }
                body = Data(lines.joined(separator: "\n").utf8)
            }
        }
        var headers: [String: String] = [:]
        for key in ["Content-Type", "Content-Range", "Accept-Ranges", "Cache-Control"] {
            if let v = http.value(forHTTPHeaderField: key) { headers[key] = v }
        }
        let reason = HTTPURLResponse.localizedString(forStatusCode: http.statusCode).capitalized
        send(conn, status: "\(http.statusCode) \(reason)", headers: headers, body: req.httpMethod == "HEAD" ? Data() : body,
             contentLength: req.httpMethod == "HEAD" ? (http.expectedContentLength > 0 ? Int(http.expectedContentLength) : 0) : body.count)
    }

    private func upstreamURL(for path: String) -> URL? {
        // "/<token>/<hex origin>/rest?query"
        let prefix = "/\(Self.token)/"
        guard path.hasPrefix(prefix) else { return nil }
        let trimmed = path.dropFirst(prefix.count)
        guard let slash = trimmed.firstIndex(of: "/") else { return nil }
        let hex = trimmed[..<slash]
        var bytes = [UInt8]()
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2, limitedBy: hex.endIndex) ?? hex.endIndex
            guard let b = UInt8(hex[i..<j], radix: 16) else { return nil }
            bytes.append(b)
            i = j
        }
        let origin = String(decoding: bytes, as: UTF8.self)
        return URL(string: origin + String(trimmed[slash...]))
    }

    private func send(_ conn: NWConnection, status: String, headers: [String: String], body: Data, contentLength: Int? = nil) {
        var head = "HTTP/1.1 \(status)\r\n"
        for (k, v) in headers { head += "\(k): \(v)\r\n" }
        head += "Content-Length: \(contentLength ?? body.count)\r\nConnection: close\r\n\r\n"
        var out = Data(head.utf8)
        out.append(body)
        conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
    }
}

enum MP4Patch {
    /// Renames `hev1` sample entries to `hvc1` inside the `moov` box. Frigate stores the
    /// parameter sets in `hvcC`, so the rename is enough for Apple players.
    static func hev1ToHvc1(_ data: Data) -> Data {
        guard let moov = topLevelBox("moov", in: data) else { return data }
        var out = data
        let needle = Data("hev1".utf8)
        var search = moov
        while let r = out.range(of: needle, in: search) {
            out.replaceSubrange(r, with: Data("hvc1".utf8))
            search = r.upperBound..<moov.upperBound
        }
        return out
    }

    private static func topLevelBox(_ type: String, in data: Data) -> Range<Data.Index>? {
        var offset = data.startIndex
        while offset + 8 <= data.endIndex {
            var size = Int(data[offset]) << 24 | Int(data[offset + 1]) << 16 | Int(data[offset + 2]) << 8 | Int(data[offset + 3])
            let name = String(decoding: data[(offset + 4)..<(offset + 8)], as: UTF8.self)
            if size == 1, offset + 16 <= data.endIndex {
                size = (8..<16).reduce(0) { $0 << 8 | Int(data[offset + $1]) }
            } else if size == 0 {
                size = data.endIndex - offset
            }
            guard size >= 8 else { return nil }
            if name == type { return offset..<min(offset + size, data.endIndex) }
            offset += size
        }
        return nil
    }

    /// Patches a downloaded MP4 file in place.
    static func patchFile(at url: URL) {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return }
        let patched = hev1ToHvc1(data)
        if patched != data { try? patched.write(to: url) }
    }
}


/// Hands each streamed task's callbacks to its MP4Stream.
final class MP4StreamRouter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = MP4StreamRouter()
    private let lock = NSLock()
    private var streams: [Int: MP4Stream] = [:]

    func add(_ s: MP4Stream, for task: URLSessionTask) { lock.lock(); streams[task.taskIdentifier] = s; lock.unlock() }
    private func stream(_ task: URLSessionTask) -> MP4Stream? { lock.lock(); defer { lock.unlock() }; return streams[task.taskIdentifier] }
    private func remove(_ task: URLSessionTask) { lock.lock(); streams[task.taskIdentifier] = nil; lock.unlock() }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let (disposition, credential) = ClientCertificate.answer(challenge)
        completionHandler(disposition, credential)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        let original = task.originalRequest?.url ?? task.currentRequest?.url
        if OAuthAuth.applies(to: original), OAuthAuth.isAuthRedirect(response, originalURL: original) {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if stream(dataTask)?.shouldRetryAfterAuthChallenge(response) == true {
            completionHandler(.cancel)
            return
        }
        stream(dataTask)?.received(response)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        stream(dataTask)?.received(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        stream(task)?.finished(task, error: error)
        remove(task)
    }
}

/// Streams one MP4 response to the player, renaming the `hev1` sample entry to `hvc1` on the
/// way (Apple players only play HEVC tagged `hvc1`). Frigate writes exports with the `moov`
/// box first, and the sample entry sits in its first few hundred bytes, so only the start of
/// the file is looked at.
final class MP4Stream: @unchecked Sendable {
    private let conn: NWConnection
    private var request: URLRequest
    private var sentToken: String?
    private let session: URLSession
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    /// File offset of the next byte that arrives.
    private var offset = 0
    private var headerSent = false
    private var retried = false
    private var retrying = false
    private var cancelledByClient = false
    private static let patchLimit = 64 * 1024

    init(conn: NWConnection, request: URLRequest, sentToken: String?, session: URLSession, queue: DispatchQueue) {
        self.conn = conn
        self.request = request
        self.sentToken = sentToken
        self.session = session
        self.queue = queue
    }

    func start() {
        // The player hung up (seek, done): stop downloading.
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                guard let self else { return }
                self.lock.lock()
                self.cancelledByClient = true
                let currentTask = self.task
                self.lock.unlock()
                currentTask?.cancel()
            default: break
            }
        }
        startTask()
    }

    private func startTask() {
        let req = lock.withLock { request }
        let task = session.dataTask(with: req)
        lock.withLock { self.task = task }
        MP4StreamRouter.shared.add(self, for: task)
        task.resume()
    }

    func shouldRetryAfterAuthChallenge(_ response: URLResponse) -> Bool {
        guard let http = response as? HTTPURLResponse else { return false }
        let (url, token, canRetry) = lock.withLock { () -> (URL?, String?, Bool) in
            guard !retried, !cancelledByClient, OAuthAuth.applies(to: request.url),
                  OAuthAuth.isAuthChallenge(http, for: request.url) else {
                return (nil, nil, false)
            }
            retried = true
            retrying = true
            return (request.url, sentToken, true)
        }
        guard canRetry, let url else { return false }
        Task { [self] in
            let fresh = try? await OAuthAuth.refreshAfterUnauthorized(for: url, failedToken: token)
            let shouldStart = lock.withLock { () -> Bool in
                retrying = false
                guard !cancelledByClient, let fresh else { return false }
                request.setValue("Bearer \(fresh)", forHTTPHeaderField: "Authorization")
                sentToken = fresh
                return true
            }
            if shouldStart {
                startTask()
            } else {
                lock.withLock { self.task = nil }
                conn.send(content: Data("HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8),
                          completion: .contentProcessed { [conn] _ in conn.cancel() })
            }
        }
        return true
    }

    func received(_ response: URLResponse) {
        guard let http = response as? HTTPURLResponse else { return }
        if let range = http.value(forHTTPHeaderField: "Content-Range"),
           let start = range.split(separator: " ").last?.split(separator: "-").first, let n = Int(start) {
            offset = n
        }
        var head = "HTTP/1.1 \(http.statusCode) \(HTTPURLResponse.localizedString(forStatusCode: http.statusCode).capitalized)\r\n"
        for key in ["Content-Type", "Content-Range", "Accept-Ranges", "Content-Length", "Last-Modified", "ETag"] {
            if let v = http.value(forHTTPHeaderField: key) { head += "\(key): \(v)\r\n" }
        }
        head += "Connection: close\r\n\r\n"
        headerSent = true
        conn.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
    }

    func received(_ data: Data) {
        var chunk = data
        if offset < Self.patchLimit {
            let needle = Data("hev1".utf8)
            var search = chunk.startIndex..<min(chunk.endIndex, chunk.startIndex + (Self.patchLimit - offset))
            while let r = chunk.range(of: needle, in: search) {
                chunk.replaceSubrange(r, with: Data("hvc1".utf8))
                search = r.upperBound..<search.upperBound
            }
        }
        offset += data.count
        if request.httpMethod != "HEAD" { conn.send(content: chunk, completion: .contentProcessed { _ in }) }
    }

    func finished(_ completedTask: URLSessionTask, error: Error?) {
        let ignore = lock.withLock { retrying || task !== completedTask }
        if ignore { return }
        if !headerSent {
            conn.send(content: Data("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8),
                      completion: .contentProcessed { [conn] _ in conn.cancel() })
            return
        }
        conn.send(content: nil, isComplete: true, completion: .contentProcessed { [conn] _ in conn.cancel() })
    }
}
