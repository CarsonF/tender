import Foundation
import Observation

/// Decodes and discards any JSON value.
struct AnyJSON: Decodable {}

// MARK: - Config

struct FrigateConfig: Decodable {
    var cameras: [String: CameraConfig]
    var cameraGroups: [String: CameraGroupConfig]?
    /// A GenAI provider has the "chat" role, so /api/chat/completion works (Frigate 0.18+).
    var supportsChat = false
    /// License plate recognition is on, for the server or a camera (a camera can only turn it
    /// off when the server has it on).
    var recognizesPlates = false
    /// License plate recognition is on for the whole server (Frigate offers camera types then).
    var platesOnServer = false
    /// Frigate's ui.time_format: "browser", "12hour" or "24hour".
    var timeFormat: String?
    /// Semantic search is on: Explore can search by text and find similar objects.
    var semanticSearch = false
    /// Face recognition is on: the face library applies.
    var faceRecognition = false
    /// Seconds Birdseye keeps a camera after its activity ends (birdseye.inactivity_threshold);
    /// "Now active" in Live keeps cameras as long.
    var inactivityThreshold: Double = 30
    /// Face scores at or above this are a match (Frigate's face_recognition.recognition_threshold).
    var faceRecognitionThreshold = 0.9
    /// Face scores below this are unknown (face_recognition.unknown_score).
    var faceUnknownScore = 0.8
    /// go2rtc's stream sources by name (go2rtc.streams), to find where a restreamed camera lives.
    var go2rtcSources: [String: [String]] = [:]

    enum CodingKeys: String, CodingKey {
        case cameras, genai, lpr, ui, birdseye, go2rtc
        case cameraGroups = "camera_groups"
        case semanticSearch = "semantic_search"
        case faceRecognition = "face_recognition"
    }

    /// `genai` is a map of named providers, each with `roles`; older versions use one flat object.
    private struct GenAIProvider: Decodable { var roles: [String]? }
    private struct UISettings: Decodable { var time_format: String? }
    private struct BirdseyeSettings: Decodable { var inactivity_threshold: Double? }
    private struct FaceSettings: Decodable { var enabled: Bool?; var recognition_threshold: Double?; var unknown_score: Double? }
    private struct Go2rtcSettings: Decodable {
        var streams: [String: Sources]?
        /// One source or a list; other kinds of values (go2rtc allows a few) count as none.
        struct Sources: Decodable {
            var urls: [String]
            init(from decoder: Decoder) throws {
                let c = try decoder.singleValueContainer()
                if let one = try? c.decode(String.self) { urls = [one] }
                else { urls = ((try? c.decode([AnyString].self)) ?? []).compactMap(\.value) }
            }
        }
        struct AnyString: Decodable {
            var value: String?
            init(from decoder: Decoder) throws { value = try? decoder.singleValueContainer().decode(String.self) }
        }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cameras = try c.decode([String: CameraConfig].self, forKey: .cameras)
        cameraGroups = try c.decodeIfPresent([String: CameraGroupConfig].self, forKey: .cameraGroups)
        if let providers = try? c.decodeIfPresent([String: GenAIProvider].self, forKey: .genai) {
            supportsChat = providers.values.contains { $0.roles?.contains("chat") == true }
        }
        let global = (try? c.decodeIfPresent(CameraConfig.Toggle.self, forKey: .lpr))??.enabled == true
        platesOnServer = global
        timeFormat = (try? c.decodeIfPresent(UISettings.self, forKey: .ui))??.time_format
        inactivityThreshold = ((try? c.decodeIfPresent(BirdseyeSettings.self, forKey: .birdseye))??.inactivity_threshold) ?? 30
        semanticSearch = (try? c.decodeIfPresent(CameraConfig.Toggle.self, forKey: .semanticSearch))??.enabled == true
        if let face = (try? c.decodeIfPresent(FaceSettings.self, forKey: .faceRecognition)) ?? nil {
            faceRecognition = face.enabled == true
            faceRecognitionThreshold = face.recognition_threshold ?? 0.9
            faceUnknownScore = face.unknown_score ?? 0.8
        }
        if let g = (try? c.decodeIfPresent(Go2rtcSettings.self, forKey: .go2rtc)) ?? nil {
            go2rtcSources = (g.streams ?? [:]).mapValues(\.urls)
        }
        recognizesPlates = cameras.values.contains { $0.enabled != false && ($0.lpr?.enabled ?? global) }
    }

    /// The camera's own web interface, as Frigate's Debug page links to it: its `webui_url`, or
    /// else http:// on the host of its stream (through go2rtc for restreams), without the login.
    /// Nil when Frigate does not tell (viewers on 0.19 get no stream addresses).
    func cameraWebURL(_ name: String) -> URL? {
        guard let cam = cameras[name] else { return nil }
        if let s = cam.webuiUrl, !s.isEmpty, let url = URL(string: s) { return url }
        var sources: [String] = []
        for path in (cam.ffmpeg?.inputs ?? []).compactMap(\.path) {
            if let c = URLComponents(string: path), ["127.0.0.1", "localhost"].contains(c.host ?? ""), c.port == 8554 {
                sources += go2rtcSources[String(c.path.dropFirst())] ?? []
            } else {
                sources.append(path)
            }
        }
        sources += go2rtcSources[name] ?? []
        // "rtsp://user:pass@192.168.1.10:554/…", also inside "ffmpeg:rtsp://…#video=copy". The
        // login can hold characters a URL parser rejects, so the host is cut out by hand.
        let pattern = try? NSRegularExpression(pattern: #"[a-z][a-z0-9+.-]*://(?:[^@\s]*@)?(\[[^\]]+\]|[^/:?#@\s]+)"#)
        for source in sources {
            let ns = source as NSString
            guard let m = pattern?.firstMatch(in: source, range: NSRange(location: 0, length: ns.length)),
                  m.range(at: 1).location != NSNotFound else { continue }
            let host = ns.substring(with: m.range(at: 1))
            guard !host.isEmpty, !["127.0.0.1", "localhost", "0.0.0.0"].contains(host) else { continue }
            return URL(string: "http://\(host)")
        }
        return nil
    }

    /// Cameras shown on the dashboard, in UI order. A camera switched off at runtime stays (it
    /// can be switched on again, and its recordings are there); one off in the config does not.
    var orderedCameras: [CameraConfig] {
        cameras.values
            .filter { ($0.enabledInConfig ?? $0.enabled) != false && $0.ui?.dashboard != false && ScreenshotMode.allows($0.name) }
            .sorted { ($0.ui?.order ?? 0, $0.name) < ($1.ui?.order ?? 0, $1.name) }
    }

    var orderedGroups: [(name: String, group: CameraGroupConfig)] {
        (cameraGroups ?? [:])
            .map { (name: $0.key, group: $0.value) }
            .sorted { ($0.group.order ?? 0, $0.name) < ($1.group.order ?? 0, $1.name) }
    }
}

struct CameraGroupConfig: Decodable {
    var cameras: [String]
    var icon: String?
    var order: Int?
}

struct CameraConfig: Decodable {
    var name: String
    var friendlyName: String?
    /// On right now; Frigate 0.16+ can switch a camera off and on while it runs.
    var enabled: Bool?
    /// On in the config file (Frigate 0.16+): only then can it be switched on at runtime.
    var enabledInConfig: Bool?
    var detect: Detect?
    var record: Record?
    var audio: Toggle?
    var live: Live?
    var ui: UI?
    var zones: [String: AnyJSON]?
    var onvif: Onvif?
    var ffmpeg: Ffmpeg?
    /// License plate recognition on this camera.
    var lpr: Toggle?
    /// Frigate's own push notifications for this camera.
    var notifications: Toggle?
    /// "generic", or "lpr" for a dedicated license plate camera (Frigate 0.16+).
    var type: String?
    /// The names in `live.streams` in Frigate's order: the first is the stream live view opens with.
    var liveOrder: [String]?
    var objects: Objects?
    var review: Review?
    /// The camera's own web interface (Frigate's `webui_url`), when set in the config.
    var webuiUrl: String?

    /// Recording, and (Frigate 0.19) whether a second, lower quality stream is recorded too.
    struct Record: Decodable {
        var enabled: Bool?
        var enabledInConfig: Bool?
        var sub: Toggle?
        enum CodingKeys: String, CodingKey {
            case enabled, sub
            case enabledInConfig = "enabled_in_config"
        }
    }
    /// Records the sub stream next to the main one (Frigate 0.19's `record.sub`): playback and
    /// exports then offer a quality choice, as in Frigate's History.
    var recordsSubStream: Bool { record?.sub?.enabled == true }

    /// Only what the app reads: whether GenAI describes this camera's review items.
    struct Review: Decodable { var genai: Toggle? }
    var describesReviews: Bool { review?.genai?.enabled == true }

    /// Only what the app reads: whether GenAI describes this camera's objects.
    struct Objects: Decodable {
        var genai: Toggle?
    }
    /// GenAI writes descriptions of this camera's tracked objects (Frigate's objects.genai).
    var describesObjects: Bool { objects?.genai?.enabled == true }

    struct Detect: Decodable {
        var enabled: Bool?; var width: Int?; var height: Int?
        /// Milliseconds between detection timestamps and the recording (Frigate's detect.annotation_offset).
        var annotationOffset: Double?
        enum CodingKeys: String, CodingKey {
            case enabled, width, height
            case annotationOffset = "annotation_offset"
        }
    }
    struct Toggle: Decodable {
        var enabled: Bool?
        /// On in the config file; Frigate only switches a feature on at runtime when it is.
        var enabledInConfig: Bool?
        enum CodingKeys: String, CodingKey {
            case enabled
            case enabledInConfig = "enabled_in_config"
        }
    }
    struct Live: Decodable { var streams: [String: String]? }
    struct UI: Decodable { var order: Int?; var dashboard: Bool? }
    struct Onvif: Decodable { var host: String? }
    struct Ffmpeg: Decodable {
        var inputs: [Input]?
        struct Input: Decodable { var path: String?; var roles: [String]? }
    }

    enum CodingKeys: String, CodingKey {
        case name, enabled, detect, record, audio, live, ui, zones, onvif, ffmpeg, lpr, notifications, type, objects, review
        case friendlyName = "friendly_name"
        case webuiUrl = "webui_url"
        case enabledInConfig = "enabled_in_config"
    }

    /// The server can switch this camera off and on (Frigate 0.16+, and on in the config).
    var canSwitchOff: Bool { enabledInConfig == true }

    var displayName: String { friendlyName ?? FrigateFormat.prettyName(name) }
    var aspectRatio: Double {
        guard let w = detect?.width, let h = detect?.height, w > 0, h > 0 else { return 16.0 / 9.0 }
        return Double(w) / Double(h)
    }
    var hasOnvif: Bool { !(onvif?.host ?? "").isEmpty }
    /// Seconds to add to detection times to find them in the recording.
    var annotationOffset: Double { (detect?.annotationOffset ?? 0) / 1000 }

    /// Streams for live view, main stream first: Frigate's `live.streams`, or else the go2rtc
    /// restreams the camera itself reads (rtsp://127.0.0.1:8554/<name>), which Frigate's web UI
    /// would not offer. `available` is the server's go2rtc stream list when known; streams
    /// missing from it are left out, so an empty result means there is no restream to play.
    /// `inFrigateOrder`: the camera screen opens with the first, as Frigate does. Without it the
    /// main stream (the camera's own name) comes first and the lightest last, which live tiles use.
    func streams(available: Set<String>?, inFrigateOrder: Bool = true) -> [(title: String, name: String)] {
        var list: [(title: String, name: String)]
        if let s = live?.streams, !s.isEmpty {
            list = s.map { (title: $0.key, name: $0.value) }
        } else {
            var names = [name]
            for input in ffmpeg?.inputs ?? [] {
                guard let path = input.path, let url = URLComponents(string: path),
                      ["127.0.0.1", "localhost"].contains(url.host ?? ""), url.port == 8554 else { continue }
                let stream = String(url.path.dropFirst())
                if !stream.isEmpty && !names.contains(stream) { names.append(stream) }
            }
            list = names.map { (title: $0 == name ? "Main" : $0, name: $0) }
        }
        if let available { list = list.filter { available.contains($0.name) } }
        if inFrigateOrder, let order = liveOrder, live?.streams?.isEmpty == false {
            // As Frigate: in the order of the config, the first one opens.
            return list.sorted { (order.firstIndex(of: $0.title) ?? .max) < (order.firstIndex(of: $1.title) ?? .max) }
        }
        return list.sorted { lhs, rhs in
            if lhs.name == name { return true }
            if rhs.name == name { return false }
            return lhs.title < rhs.title
        }
    }
}

// MARK: - Stats

struct FrigateStats: Decodable {
    var cameras: [String: CameraStats]
    var service: Service?

    struct CameraStats: Decodable {
        var cameraFps: Double?
        var detectionFps: Double?
        var processFps: Double?
        var skippedFps: Double?
        /// Share of frames the detector had to skip (Frigate 0.18).
        var skippedPct: Double?
        var detectionEnabled: Bool?
        enum CodingKeys: String, CodingKey {
            case cameraFps = "camera_fps"
            case detectionFps = "detection_fps"
            case processFps = "process_fps"
            case skippedFps = "skipped_fps"
            case skippedPct = "skipped_pct"
            case detectionEnabled = "detection_enabled"
        }
    }
    struct GPU: Decodable { var gpu: String?; var mem: String? }
    /// GPU name → its load ("12.5%").
    var gpus: [String: GPU] = [:]
    struct Service: Decodable {
        var version: String?; var uptime: Double?
        var latestVersion: String?
        /// Recordings cannot be kept as long as configured: the disk is too small.
        var retentionUnmet: Bool?
        /// Mount point → sizes in MB.
        var storage: [String: Storage]?
        enum CodingKeys: String, CodingKey {
            case version, uptime, storage
            case latestVersion = "latest_version"
            case retentionUnmet = "retention_unmet"
        }
    }
    struct Storage: Decodable { var total: Double?; var used: Double? }
    struct Detector: Decodable {
        var inferenceSpeed: Double?
        enum CodingKeys: String, CodingKey { case inferenceSpeed = "inference_speed" }
    }
    /// Detector name → its speed.
    var detectors: [String: Detector] = [:]
    /// The whole machine's CPU use in percent, when Frigate reports it.
    var cpuPercent: Double?

    private var recordingStorageKey: String? {
        guard let storage = service?.storage else { return nil }
        if storage["/media/frigate/recordings"] != nil { return "/media/frigate/recordings" }
        return storage.keys.sorted().first { $0.hasSuffix("/recordings") }
    }

    private var mediaRootPrefix: String {
        if let key = recordingStorageKey { return String(key.dropLast("recordings".count)) }
        if let key = service?.storage?.keys.sorted().first(where: { $0.hasSuffix("/clips") }) {
            return String(key.dropLast("clips".count))
        }
        return "/media/frigate/"
    }

    /// The recordings disk.
    var recordingStorage: Storage? { recordingStorageKey.flatMap { service?.storage?[$0] } }

    /// Short display label for a `service.storage` key: strips Frigate's media root
    /// (`/media/frigate/`, `/var/lib/frigate/`, etc.) while keeping paths like `/dev/shm`.
    func storageLabel(for path: String) -> String {
        let prefix = mediaRootPrefix
        return prefix.count > 1 && path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
    }

    init(from decoder: Decoder) throws {
        // `cameras` sits next to detectors and other keys; decode leniently.
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cameras = (try? c.decode([String: CameraStats].self, forKey: .cameras)) ?? [:]
        service = try? c.decode(Service.self, forKey: .service)
        detectors = (try? c.decode([String: Detector].self, forKey: .detectors)) ?? [:]
        gpus = (try? c.decode([String: GPU].self, forKey: .gpuUsages)) ?? [:]
        if let cpu = try? c.decode([String: [String: String]].self, forKey: .cpuUsages) {
            cpuPercent = cpu["frigate.full_system"]?["cpu"].flatMap(Double.init)
        }
    }
    enum CodingKeys: String, CodingKey {
        case cameras, service, detectors
        case cpuUsages = "cpu_usages"
        case gpuUsages = "gpu_usages"
    }
}

// MARK: - Review

enum Severity: String, Codable, CaseIterable, Hashable {
    case alert, detection
}

struct ReviewItem: Decodable, Identifiable, Hashable {
    var id: String
    var camera: String
    var startTime: Double
    var endTime: Double?
    var severity: Severity
    var thumbPath: String?
    var data: ReviewData
    var hasBeenReviewed: Bool

    struct ReviewData: Decodable, Hashable {
        var detections: [String]?
        var objects: [String]?
        var subLabels: [String]?
        var zones: [String]?
        var audio: [String]?
        var thumbTime: Double?
        /// GenAI's review summary (Frigate 0.17+ with GenAI review on).
        var metadata: GenAISummary?
        enum CodingKeys: String, CodingKey {
            case detections, objects, zones, audio, metadata
            case subLabels = "sub_labels"
            case thumbTime = "thumb_time"
        }
    }

    /// What GenAI made of a review item, as Frigate's "AI Analysis" shows it.
    struct GenAISummary: Decodable, Hashable {
        var title: String?
        var scene: String?
        var confidence: Double?
        /// 0 normal, 1 needs review, 2 security concern.
        var threatLevel: Int?
        var otherConcerns: [String]?
        enum CodingKeys: String, CodingKey {
            case title, scene, confidence
            case threatLevel = "potential_threat_level"
            case otherConcerns = "other_concerns"
        }

        init(from decoder: Decoder) throws {
            // Lenient: a field of an unexpected type must not hide the whole review item.
            let c = try decoder.container(keyedBy: CodingKeys.self)
            title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? nil
            scene = (try? c.decodeIfPresent(String.self, forKey: .scene)) ?? nil
            confidence = (try? c.decodeIfPresent(Double.self, forKey: .confidence)) ?? nil
            threatLevel = (try? c.decodeIfPresent(Int.self, forKey: .threatLevel)) ?? nil
            otherConcerns = (try? c.decodeIfPresent([String].self, forKey: .otherConcerns)) ?? nil
        }

        var trimmedTitle: String? { title.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 } }
    }

    enum CodingKeys: String, CodingKey {
        case id, camera, severity, data
        case startTime = "start_time"
        case endTime = "end_time"
        case thumbPath = "thumb_path"
        case hasBeenReviewed = "has_been_reviewed"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        camera = try c.decode(String.self, forKey: .camera)
        startTime = try c.decode(Double.self, forKey: .startTime)
        endTime = try c.decodeIfPresent(Double.self, forKey: .endTime)
        severity = try c.decode(Severity.self, forKey: .severity)
        thumbPath = try c.decodeIfPresent(String.self, forKey: .thumbPath)
        data = try c.decode(ReviewData.self, forKey: .data)
        // /api/review/<id> leaves this out.
        hasBeenReviewed = try c.decodeIfPresent(Bool.self, forKey: .hasBeenReviewed) ?? false
    }

    var start: Date { Date(timeIntervalSince1970: startTime) }
    var end: Date? { endTime.map { Date(timeIntervalSince1970: $0) } }
    var duration: TimeInterval { max(0, (endTime ?? Date().timeIntervalSince1970) - startTime) }
    var inProgress: Bool { endTime == nil }

    /// Unique labels: objects first, then audio, with "-verified" suffixes removed.
    var labels: [String] {
        var seen = Set<String>()
        var out: [String] = []
        for raw in (data.objects ?? []) + (data.audio ?? []) {
            let l = raw.replacingOccurrences(of: "-verified", with: "")
            if seen.insert(l).inserted { out.append(l) }
        }
        return out
    }

    /// Path for the thumbnail, relative to the server root.
    var thumbnailPath: String? {
        guard let p = thumbPath, !p.isEmpty else { return nil }
        return servedMediaPath(p)
    }
}

struct ReviewSummary: Decodable {
    var last24Hours: DayCounts?
    enum CodingKeys: String, CodingKey { case last24Hours }

    struct DayCounts: Decodable {
        var reviewedAlert: Int?
        var reviewedDetection: Int?
        var totalAlert: Int?
        var totalDetection: Int?
        enum CodingKeys: String, CodingKey {
            case reviewedAlert = "reviewed_alert"
            case reviewedDetection = "reviewed_detection"
            case totalAlert = "total_alert"
            case totalDetection = "total_detection"
        }
        var unreviewedAlerts: Int { max(0, (totalAlert ?? 0) - (reviewedAlert ?? 0)) }
        var unreviewedDetections: Int { max(0, (totalDetection ?? 0) - (reviewedDetection ?? 0)) }
    }
}

struct MotionActivity: Decodable, Hashable {
    var startTime: Double
    var motion: Double?
    var camera: String?
    enum CodingKeys: String, CodingKey {
        case motion, camera
        case startTime = "start_time"
    }
}

// MARK: - Events and timeline

struct FrigateEvent: Decodable, Identifiable, Hashable {
    var id: String
    var camera: String
    var label: String
    var subLabel: SubLabel?
    var zones: [String]?
    var startTime: Double
    var endTime: Double?
    var hasClip: Bool?
    var hasSnapshot: Bool?
    var topScore: Double?
    var data: EventData?
    /// From a semantic search: how close it came, and whether by its picture or its description.
    var searchDistance: Double?
    var searchSource: String?

    struct EventData: Decodable, Hashable {
        var score: Double?
        var topScore: Double?
        var box: [Double]?
        /// Plate read by Frigate's license plate recognition.
        var recognizedLicensePlate: String?
        /// Written by GenAI or by hand.
        var description: String?
        enum CodingKeys: String, CodingKey {
            case score, box, description
            case topScore = "top_score"
            case recognizedLicensePlate = "recognized_license_plate"
        }
    }

    /// `sub_label` is either a string or `[name, score]`.
    struct SubLabel: Decodable, Hashable {
        var name: String
        init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let s = try? c.decode(String.self) { name = s; return }
            var arr = try decoder.unkeyedContainer()
            name = (try? arr.decode(String.self)) ?? ""
        }
    }

    enum CodingKeys: String, CodingKey {
        case id, camera, label, zones, data
        case subLabel = "sub_label"
        case startTime = "start_time"
        case endTime = "end_time"
        case hasClip = "has_clip"
        case hasSnapshot = "has_snapshot"
        case topScore = "top_score"
        case searchDistance = "search_distance"
        case searchSource = "search_source"
    }

    var bestScore: Double? { data?.topScore ?? topScore ?? data?.score }
    var recognizedPlate: String? { data?.recognizedLicensePlate.flatMap { $0.isEmpty ? nil : $0 } }
}

/// An item of /api/events/explore: an event plus how many objects its label has in total.
struct ExploreEvent: Decodable {
    var event: FrigateEvent
    var eventCount: Int?
    private enum Keys: String, CodingKey { case eventCount = "event_count" }
    init(from decoder: Decoder) throws {
        event = try FrigateEvent(from: decoder)
        eventCount = try decoder.container(keyedBy: Keys.self).decodeIfPresent(Int.self, forKey: .eventCount)
    }
}

struct TimelineEntry: Decodable, Hashable {
    var timestamp: Double
    var camera: String
    var sourceId: String?
    var classType: String
    var data: EntryData?

    struct EntryData: Decodable, Hashable {
        var label: String?
        var subLabel: FrigateEvent.SubLabel?
        var zones: [String]?
        var attribute: String?
        enum CodingKeys: String, CodingKey {
            case label, zones, attribute
            case subLabel = "sub_label"
        }
    }

    enum CodingKeys: String, CodingKey {
        case timestamp, camera, data
        case sourceId = "source_id"
        case classType = "class_type"
    }

    var description: String {
        let label = FrigateFormat.labelName(data?.label ?? "object").capitalizedFirst
        switch classType {
        case "visible": return L("\(label) detected")
        case "entered_zone":
            let z = (data?.zones ?? []).map(FrigateFormat.prettyName).joined(separator: ", ")
            return z.isEmpty ? L("\(label) entered a zone") : L("\(label) entered \(z)")
        case "active": return L("\(label) became active")
        case "stationary": return L("\(label) became stationary")
        case "attribute":
            let a = data?.attribute.map(FrigateFormat.labelName) ?? "attribute"
            return L("\(label) recognized as \(a)")
        case "gone": return L("\(label) left the frame")
        case "heard": return L("\(label) heard")
        case "external": return L("\(label) (external)")
        default: return "\(label): \(classType.replacingOccurrences(of: "_", with: " "))"
        }
    }
}

/// Something Frigate noticed that needs attention (Frigate 0.19's System › Health › Notices).
struct FrigateNotice: Decodable, Identifiable, Equatable {
    var id: String
    var kind: String
    var severity: String
    var category: String?
    /// The camera, for camera notices.
    var scope: String?
    var params: [String: Param]?
    var firstSeen: Double
    var lastSeen: Double
    var count: Int
    /// Can be hidden until it happens again; otherwise only muted for good.
    var acknowledgeable: Bool
    var acknowledgedAt: Double?
    var mutedAt: Double?

    enum CodingKeys: String, CodingKey {
        case id, kind, severity, category, scope, params, count, acknowledgeable
        case firstSeen = "first_seen"; case lastSeen = "last_seen"
        case acknowledgedAt = "acknowledged_at"; case mutedAt = "muted_at"
    }

    var isHidden: Bool { acknowledgedAt != nil || mutedAt != nil }

    enum Param: Decodable, Equatable {
        case string(String), number(Double), bool(Bool), other
        init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let b = try? c.decode(Bool.self) { self = .bool(b) }
            else if let n = try? c.decode(Double.self) { self = .number(n) }
            else if let s = try? c.decode(String.self) { self = .string(s) }
            else { self = .other }
        }
    }

    private func param(_ key: String) -> String {
        switch params?[key] {
        case .string(let s)?: return s
        case .number(let n)?: return n.truncatingRemainder(dividingBy: 1) == 0 ? String(Int(n)) : String(format: "%.1f", n)
        case .bool(let b)?: return b ? "true" : "false"
        default: return "?"
        }
    }

    /// Frigate's wording for the notice; nil for kinds this app does not know, which are left
    /// out as Frigate's web UI does.
    var text: String? {
        switch kind {
        case "detector_stuck": return L("Detector \(param("detector")) was restarted after it stopped responding")
        case "model_download_failed": return L("Downloading \(param("file")) for \(param("model")) failed: \(param("error"))")
        case "skipped_detections": return L("Detection could not keep up and skipped \(param("pct"))% of frames for over a minute")
        case "ffmpeg_high_cpu": return L("FFmpeg CPU usage is high (\(param("cpu"))% average)")
        case "detect_high_cpu": return L("Detection CPU usage is high (\(param("cpu"))% average)")
        case "shm_too_low": return L("/dev/shm allocation (\(param("total")) MB) should be increased to at least \(param("min")) MB")
        case "object_processing_behind":
            return L("Tracked object processing could not keep up, so camera frames were dropped. Check CPU utilization, and whether CPU limits or pinning on the container or VM are leaving Frigate too little CPU")
        case "failed_login": return count == 1 ? L("Failed login attempt for \(param("user"))") : L("Failed login attempts for \(param("user"))")
        case "update_available": return L("Frigate \(param("version")) is available")
        case "analytics_prompt": return L("Consider sharing anonymous usage statistics to help the developers improve Frigate")
        default: return nil
        }
    }
}

/// Which recordings exist in a time range, per stream (Frigate 0.19, `/recordings/coverage`).
struct RecordingCoverage: Decodable {
    struct Span: Decodable {
        var startTime: Double; var endTime: Double; var streams: [String]
        enum CodingKeys: String, CodingKey { case streams; case startTime = "start_time"; case endTime = "end_time" }
    }
    struct Stream: Decodable {
        var videoCodec: String?; var audioCodec: String?; var audioRate: Double?; var hasAudio: Bool?; var bitrate: Double?
        enum CodingKeys: String, CodingKey {
            case bitrate
            case videoCodec = "video_codec"; case audioCodec = "audio_codec"; case audioRate = "audio_rate"; case hasAudio = "has_audio"
        }
    }
    var spans: [Span] = []
    var streams: [String: Stream] = [:]
    /// The segments each way of playing plays, in order: "auto" (main, gaps filled with sub),
    /// "main" and "sub". The player's timeline must follow the one it plays.
    var timelines: [String: [RecordingSegment]]?

    /// Spans with only the low quality stream (the main recordings are gone, or were never made).
    var subOnly: [Span] { spans.filter { !$0.streams.contains("main") } }
    var hasSub: Bool { spans.contains { $0.streams.contains("sub") } }

    /// "H.265 · AAC 16 kHz", "H.264 · No audio": what a stream holds, as Frigate's quality menu shows.
    func summary(_ stream: String) -> String? {
        guard let s = streams[stream] else { return nil }
        let video = s.videoCodec.map { c -> String in
            switch c.lowercased() { case "hevc", "h265": return "H.265"; case "h264": return "H.264"; default: return c.uppercased() }
        }
        var audio = L("No audio")
        if s.hasAudio == true {
            let codec = s.audioCodec?.uppercased()
            let rate = s.audioRate.map { $0 >= 1000 ? $0 / 1000 : $0 }.map { String(format: $0.truncatingRemainder(dividingBy: 1) == 0 ? "%.0f" : "%.1f", $0) }
            switch (codec, rate) {
            case let (c?, r?): audio = L("\(c) \(r) kHz")
            case let (nil, r?): audio = L("\(r) kHz audio")
            case let (c?, nil): audio = c
            default: audio = L("Audio")
            }
        }
        return [video, audio].compactMap { $0 }.joined(separator: " · ")
    }
}

/// How recordings play when a camera records its sub stream too, as in Frigate's History.
enum RecordingQuality: String, CaseIterable {
    /// The main stream, with the sub stream where main is gone; low quality when the
    /// connection cannot keep up.
    case auto
    /// Only the main stream.
    case main
    /// Only the sub stream.
    case sub

    var title: String {
        switch self { case .auto: return L("Auto"); case .main: return L("Original"); case .sub: return L("Low") }
    }
    /// The chosen quality, for every camera (Frigate keeps one choice too).
    static var current: RecordingQuality {
        get { RecordingQuality(rawValue: UserDefaults.standard.string(forKey: "recordingQuality") ?? "") ?? .auto }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "recordingQuality") }
    }
}

struct RecordingSegment: Decodable, Hashable {
    var startTime: Double
    var endTime: Double
    var duration: Double?
    var motion: Double?
    var objects: Double?
    enum CodingKeys: String, CodingKey {
        case duration, motion, objects
        case startTime = "start_time"
        case endTime = "end_time"
    }
}

// MARK: - Formatting

/// The clock the app shows times in; observable so a new setting redraws every time on screen.
@Observable final class ClockStyle {
    static let shared = ClockStyle()
    var twelveHour = FrigateFormat.wantsTwelveHour
    private init() {}
}

enum FrigateFormat {
    static func prettyName(_ raw: String) -> String { FrigateNames.pretty(raw) }

    /// Frigate object label in the user's language (table Labels.xcstrings), e.g. person -> persoon.
    static func labelName(_ raw: String) -> String { FrigateNames.label(raw) }

    /// Each server's ui.time_format. "12hour" or "24hour" wins, as in Frigate's web app; its
    /// default "browser" means the device's own choice.
    static var serverTimeFormats: [UUID: String] = [:] { didSet { if serverTimeFormats != oldValue { refreshClock() } } }
    /// The device's own choice (Settings > General > Date & Time), Frigate's "browser" format.
    static var deviceUses12Hour: Bool {
        DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: .current)?.contains("a") ?? false
    }
    /// 3:05 PM instead of 15:05. Observed: views that show a time redraw when it changes.
    static var uses12Hour: Bool { ClockStyle.shared.twelveHour }

    fileprivate static var wantsTwelveHour: Bool {
        let server = serverTimeFormats.values.sorted().first { $0 == "12hour" || $0 == "24hour" }
        return server.map { $0 == "12hour" } ?? deviceUses12Hour
    }

    /// Also called when the device's own 12/24-hour choice changes.
    static func refreshClock() {
        let wanted = wantsTwelveHour
        guard wanted != uses12Hour else { return }
        ClockStyle.shared.twelveHour = wanted
        hm = clock(seconds: false)
        hms = clock(seconds: true)
    }

    /// The hour in a date template: "h" for the 12-hour clock, "HH" otherwise.
    static var hourTemplate: String { uses12Hour ? "h" : "HH" }

    private static func clock(seconds: Bool) -> DateFormatter {
        let f = DateFormatter()
        f.dateFormat = uses12Hour ? (seconds ? "h:mm:ss a" : "h:mm a") : (seconds ? "HH:mm:ss" : "HH:mm")
        return f
    }

    /// Kept: timelines format labels on every frame, and a new formatter is slow.
    private static var hm: DateFormatter = clock(seconds: false)
    private static var hms: DateFormatter = clock(seconds: true)

    static func time(_ date: Date, seconds: Bool = false) -> String {
        _ = uses12Hour  // A view showing this time follows the setting.
        return (seconds ? hms : hm).string(from: date)
    }

    /// "1.9 s" under a minute, otherwise "m:ss".
    static func shortDuration(_ t: TimeInterval) -> String {
        if t < 60 {
            let f = NumberFormatter()
            f.maximumFractionDigits = t < 10 ? 1 : 0
            f.minimumFractionDigits = 0
            return "\(f.string(from: NSNumber(value: max(t, 0.1))) ?? "0") s"
        }
        return duration(t)
    }

    /// Review items are normally seconds to minutes long. Frigate sometimes closes one only
    /// after a restart, days later; show such lengths as "> 1 h" instead of e.g. 128:46:38.
    static func reviewDuration(_ item: ReviewItem) -> String {
        item.duration > 3600 ? L("> 1 h") : duration(item.duration)
    }

    static func duration(_ t: TimeInterval) -> String {
        let total = Int(t.rounded())
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    /// "13 nov": a day on a timeline axis.
    static func shortDay(_ date: Date) -> String { shortDayFormatter.string(from: date) }
    private static let shortDayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("d MMM")
        return f
    }()

    static func dayTitle(_ date: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(date) { return L("Today") }
        if cal.isDateInYesterday(date) { return L("Yesterday") }
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("EEEdMMM")
        return f.string(from: date)
    }

    static func relative(_ date: Date, now: Date = ScreenshotMode.liveTime.map { Date(timeIntervalSince1970: $0) } ?? Date()) -> String {
        let d = now.timeIntervalSince(date)
        if d < 60 { return L("Just now") }
        if d < 3600 { return L("\(Int(d / 60)) min ago") }
        if d < 86400 { return L("\(Int(d / 3600)) h ago") }
        let days = Int(d / 86400)
        return L("\(days) days ago")
    }

    /// "0.18.2-cfa08c5" -> "v0.18"
    static func shortVersion(_ v: String) -> String {
        let parts = v.split(separator: "-").first?.split(separator: ".") ?? []
        return "v" + parts.prefix(2).joined(separator: ".")
    }
}

extension String {
    /// A noun inside a sentence ("New zone"): lowercase, except in German, where nouns keep
    /// their capital ("Neue Zone").
    var inSentence: String {
        Bundle.main.preferredLocalizations.first == "de" ? self : lowercased()
    }

    var capitalizedFirst: String {
        guard let f = first else { return self }
        return f.uppercased() + dropFirst()
    }
}


// MARK: - Exports

/// A case in Frigate's Exports (0.18 and later): a named folder that exports are filed in.
struct FrigateExportCase: Decodable, Identifiable, Hashable {
    var id: String
    var name: String
    var description: String?
    var createdAt: Double

    enum CodingKeys: String, CodingKey {
        case id, name, description
        case createdAt = "created_at"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        description = try? c.decodeIfPresent(String.self, forKey: .description)
        createdAt = (try? c.decode(Double.self, forKey: .createdAt)) ?? 0
    }
}

/// A clip Frigate exported and keeps on the server (its Exports page).
struct FrigateExport: Decodable, Identifiable, Hashable {
    var id: String
    var camera: String
    var name: String
    /// Start of the exported recording (unix seconds).
    var date: Double
    var videoPath: String
    var thumbPath: String
    var inProgress: Bool
    /// The case (a folder in Frigate's Exports, 0.18 and later) it is filed under.
    var caseID: String?

    enum CodingKeys: String, CodingKey {
        case id, camera, name, date
        case videoPath = "video_path"
        case thumbPath = "thumb_path"
        case inProgress = "in_progress"
        case caseID = "export_case"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        camera = try c.decode(String.self, forKey: .camera)
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        date = (try? c.decode(Double.self, forKey: .date)) ?? 0
        videoPath = (try? c.decode(String.self, forKey: .videoPath)) ?? ""
        thumbPath = (try? c.decode(String.self, forKey: .thumbPath)) ?? ""
        inProgress = (try? c.decode(Bool.self, forKey: .inProgress)) ?? false
        caseID = (try? c.decodeIfPresent(String.self, forKey: .caseID)).flatMap { $0 }
    }

    var created: Date { Date(timeIntervalSince1970: date) }

    /// Paths on the server ("/media/frigate/exports/x.mp4", "/var/lib/frigate/exports/x.mp4")
    /// as served over HTTP ("exports/x.mp4").
    static func servedPath(_ path: String) -> String { servedMediaPath(path) }
}

/// Strips Frigate's on-disk media root (Docker's `/media/frigate`, NixOS's `/var/lib/frigate`,
/// etc.) from an API file path, leaving the path served over HTTP (`clips/...`, `exports/...`).
func servedMediaPath(_ path: String) -> String {
    if let range = ["/clips/", "/exports/"]
        .compactMap({ path.range(of: $0, options: .backwards) })
        .max(by: { $0.lowerBound < $1.lowerBound }) {
        return String(path[range.lowerBound...].dropFirst())
    }
    var p = path.replacingOccurrences(of: "/media/frigate/", with: "")
    p = p.replacingOccurrences(of: "/media/frigate", with: "")
    while p.hasPrefix("/") { p.removeFirst() }
    return p
}


/// One of Frigate 0.18's profiles ("Home", "Away").
struct FrigateProfile: Hashable, Identifiable {
    var name: String
    var title: String
    var id: String { name }
}

/// One camera's recordings on disk, from /api/recordings/storage. Sizes in MB.
struct CameraStorage: Identifiable {
    var camera: String
    var usage: Double
    var bandwidth: Double
    var id: String { camera }
}
