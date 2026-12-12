import SwiftUI

struct ReviewEntry: Identifiable, Hashable {
    let serverID: UUID
    var item: ReviewItem
    var id: String { "\(serverID.uuidString)/\(item.id)" }
}

struct ReviewView: View {
    enum Kind: Hashable { case alert, detection, motion }

    @Environment(AppModel.self) private var model
    @State private var kind: Kind = .alert
    /// "Mark all reviewed" is going through the pages on the server.
    @State private var markingAll = false
    /// Selected cameras, as `ServerConnection.cameraKey`s: two servers can each have a camera of the same name.
    @State private var cameraFilter: Set<String> = []
    @State private var labelFilter: Set<String> = []
    @State private var zoneFilter: Set<String> = []
    /// Remembered, like the last choice in Frigate's web UI would be per browser.
    @AppStorage("reviewUnreviewedOnly") private var unreviewedOnly = true
    /// Like Frigate: the last 24 hours, or one chosen day.
    @State private var range: ReviewRange = .last24Hours
    @State private var pickingDay = false
    @State private var entries: [ReviewEntry] = []
    @State private var loading = false
    @State private var canLoadMore = false
    @State private var loadError: String?
    /// Counts loads, so only the latest one writes the list, the error and the spinner.
    @State private var loads = 0
    @Environment(\.horizontalSizeClass) private var sizeClass
    /// Items on screen, for the timeline beside the grid.
    @State private var visibility = ReviewVisibility()
    /// Long-press actions: save, export, share, delete.
    @State private var reviewActions = ReviewActions()

    private let pageSize = 60

    private var connections: [ServerConnection] { model.reviewConnections.filter(\.isOnline) }

    private var filterKey: String {
        "\(kind)|\(cameraFilter.sorted())|\(labelFilter.sorted())|\(zoneFilter.sorted())|\(unreviewedOnly)|\(range)|\(model.reviewConnections.map { "\($0.id)\($0.isOnline)" })"
    }

    var body: some View {
        @Bindable var model = model
        NavigationStack(path: $model.reviewPath) {
            ScrollViewReader { proxy in
                // Title, kinds and filters stay put, as in Explore and Motion; only the items scroll.
                VStack(spacing: 0) {
                    header.padding(.horizontal, 16)
                    if kind == .motion {
                        // Motion fills the screen below the header: previews and a timeline.
                        MotionReviewView(connections: connections, cameraFilter: cameraFilter,
                                         start: range.bounds.after.timeIntervalSince1970,
                                         end: range.bounds.before.timeIntervalSince1970)
                    } else {
                        HStack(spacing: 0) {
                            ScrollView {
                                LazyVStack(alignment: .leading, spacing: 8) {
                                    list
                                }
                                .padding(.horizontal, 16)
                                .padding(.top, 4)
                                .padding(.bottom, 24)
                            }
                            // Other filters show other items: start at the top again.
                            .id(filterKey)
                            .refreshable { await Task { await reload() }.value }
                            if showsTimeline {
                                // Beside the grid, like Frigate's review page; tap or drag to jump.
                                ReviewTimeline(entries: entries, visibility: visibility) { entry in
                                    withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(entry.id, anchor: .top) }
                                }
                                .frame(width: 76)
                                .padding(.top, 8)
                                .padding(.bottom, 16)
                                .padding(.trailing, 12)
                            }
                        }
                    }
                }
            }
            .screenBackground()
            .reviewActionsHost(reviewActions)
            .onChange(of: reviewActions.deletedIDs) { _, ids in entries.removeAll { ids.contains($0.item.id) } }
            .toolbar(.hidden, for: .navigationBar)
            .appDestinations()
            .sheet(isPresented: $pickingDay) {
                DayPickerSheet(day: Binding(get: { range.day }, set: { if let d = $0 { range = .day(d) } }))
            }
            // A server that leaves the scope takes its cameras out of the filter, so the chip counts what the list shows.
            .onChange(of: model.reviewConnections.map(\.id), initial: true) { _, _ in
                let kept = cameraFilter.filter { key in model.reviewConnections.contains { $0.owns(cameraKey: key) } }
                if kept != cameraFilter { cameraFilter = kept }
            }
            .task(id: filterKey) { await reload() }
            .onChange(of: model.reviewKindRequest, initial: true) { _, v in
                guard let v else { return }
                kind = v == "motion" ? .motion : (v == "detection" ? .detection : .alert)
                model.reviewKindRequest = nil
            }
            .onAppear {
                // Pick up items marked or deleted in the detail view.
                if !entries.isEmpty { Task { await reload(silent: true) } }
            }
            // Keep up with reviews done elsewhere while this tab is open.
            .task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(30))
                    if !Task.isCancelled && model.tab == .review { await reload(silent: true) }
                }
            }
        }
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                LargeTitle(text: L("Review"))
                Spacer()
                if kind != .motion {
                    Button { Task { await markAllReviewed() } } label: {
                        HeaderTextLabel(title: "Mark all reviewed", loading: markingAll)
                    }
                    .buttonStyle(.plain)
                    .disabled(markingAll || !entries.contains { !$0.item.hasBeenReviewed })
                    .opacity(entries.contains { !$0.item.hasBeenReviewed } || markingAll ? 1 : 0.4)
                }
            }
            if isWide {
                // Wide screens: the kinds on the left and the filters on the right, on one line
                // where that fits (not on an open iPhone Duo).
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 16) {
                        kindBar.frame(minWidth: 200, maxWidth: 560)
                        Spacer(minLength: 0)
                        filterChips.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        kindBar
                        filters
                    }
                }
            } else {
                kindBar
                filters
            }
        }
        .padding(.top, 8)
        .padding(.bottom, 4)
    }

    private var kindBar: some View {
        SegmentedBar(options: [Kind.alert, .detection, .motion], selection: $kind) { k in
            switch k {
            case .alert: return countTitle(L("Alerts"), max(connections.reduce(0) { $0 + $1.unreviewedAlerts }, listedUnreviewed(.alert)))
            case .detection: return countTitle(L("Detections"), max(connections.reduce(0) { $0 + $1.unreviewedDetections }, listedUnreviewed(.detection)))
            case .motion: return L("Motion")
            }
        }
    }

    /// Unreviewed items of the last day in the loaded list. The summary behind the counts is
    /// refreshed less often, so a brand new item would otherwise be missing from the count.
    private func listedUnreviewed(_ k: Kind) -> Int {
        guard k == kind else { return 0 }
        let dayAgo = Date().addingTimeInterval(-86400)
        return entries.filter { !$0.item.hasBeenReviewed && $0.item.start > dayAgo }.count
    }

    private func countTitle(_ title: String, _ n: Int) -> String { n > 0 ? "\(title) · \(n)" : title }

    private var availableCameras: [(server: ServerConnection, camera: CameraConfig)] {
        connections.flatMap { c in c.cameras.map { (server: c, camera: $0) } }
    }

    private var availableLabels: [String] {
        var labels = Set<String>()
        for e in entries { labels.formUnion(e.item.labels) }
        labels.formUnion(labelFilter)
        return labels.sorted()
    }

    /// Zones configured on the cameras in view, plus any seen in the loaded items.
    private var availableZones: [String] {
        var zones = Set<String>()
        for (conn, cam) in availableCameras where cameraFilter.isEmpty || cameraFilter.contains(conn.cameraKey(cam.name)) {
            zones.formUnion(cam.zones?.keys ?? [:].keys)
        }
        for e in entries { zones.formUnion(e.item.data.zones ?? []) }
        zones.formUnion(zoneFilter)
        return zones.sorted()
    }

    private var filters: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            filterChips
            .padding(.horizontal, 16)
        }
        // Scroll edge to edge instead of being cut off at the page margin.
        .padding(.horizontal, -16)
        .clipped() // Not under the status bar at the side of a closed iPhone Duo.
    }

    /// Cameras, labels, zones or a day other than the default. "Unreviewed" is a remembered
    /// choice rather than a filter, so clearing leaves it as it is.
    private var filtersActive: Bool {
        !cameraFilter.isEmpty || !labelFilter.isEmpty || !zoneFilter.isEmpty || range != .last24Hours
    }

    private var filterChips: some View {
            HStack(spacing: 8) {
                // First, so the way back to the default view needs no scrolling and stays put.
                if filtersActive {
                    Button {
                        cameraFilter = []; labelFilter = []; zoneFilter = []; range = .last24Hours
                    } label: {
                        LucideIcon(name: "LuFilterX", size: 17)
                            .foregroundStyle(Theme.text)
                            .frame(width: 36, height: 34)
                            .background(Theme.card, in: Capsule())
                            .overlay(Capsule().stroke(Theme.controlBorder, lineWidth: 1))
                            .padding(1)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear filters")
                }
                Menu {
                    MenuCheck(L("All cameras"), isOn: cameraFilter.isEmpty) { cameraFilter = [] }
                    // With several servers, cameras are grouped under their server's name.
                    ForEach(connections) { conn in
                        Section(connections.count > 1 ? conn.server.name : "") {
                            ForEach(conn.cameras, id: \.name) { cam in
                                let key = conn.cameraKey(cam.name)
                                MenuCheck(cam.displayName, isOn: cameraFilter.contains(key)) {
                                    if cameraFilter.contains(key) { cameraFilter.remove(key) } else { cameraFilter.insert(key) }
                                }
                            }
                        }
                    }
                } label: {
                    Chip(title: cameraFilter.isEmpty ? L("Cameras") : L("\(cameraFilter.count) cameras"),
                         outlined: !cameraFilter.isEmpty, trailingChevron: true)
                }
                if kind != .motion {
                    Menu {
                        MenuCheck(L("All labels"), isOn: labelFilter.isEmpty) { labelFilter = [] }
                        ForEach(availableLabels, id: \.self) { l in
                            MenuCheck(FrigateFormat.labelName(l).capitalizedFirst, isOn: labelFilter.contains(l)) {
                                if labelFilter.contains(l) { labelFilter.remove(l) } else { labelFilter.insert(l) }
                            }
                        }
                    } label: {
                        Chip(title: labelFilter.isEmpty ? L("Labels") : labelFilter.map(FrigateFormat.labelName).sorted().joined(separator: ", "),
                             outlined: !labelFilter.isEmpty, trailingChevron: true)
                    }
                    if !availableZones.isEmpty {
                        Menu {
                            MenuCheck(L("All zones"), isOn: zoneFilter.isEmpty) { zoneFilter = [] }
                            // With several servers, zones are grouped under their server's name.
                            ForEach(connections) { conn in
                                let zones = conn.zones(in: cameraFilter)
                                if !zones.isEmpty {
                                    Section(connections.count > 1 ? conn.server.name : "") {
                                        ForEach(zones, id: \.self) { z in
                                            MenuCheck(FrigateFormat.prettyName(z), isOn: zoneFilter.contains(z)) {
                                                if zoneFilter.contains(z) { zoneFilter.remove(z) } else { zoneFilter.insert(z) }
                                            }
                                        }
                                    }
                                }
                            }
                        } label: {
                            Chip(title: zoneFilter.isEmpty ? L("Zones") : zoneFilter.map(FrigateFormat.prettyName).sorted().joined(separator: ", "),
                                 outlined: !zoneFilter.isEmpty, trailingChevron: true)
                        }
                    }
                    Button { unreviewedOnly.toggle() } label: {
                        Chip(title: L("Unreviewed"), outlined: unreviewedOnly)
                    }
                    .buttonStyle(.plain)
                }
                Menu {
                    let today = Calendar.current.startOfDay(for: Date())
                    let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: today) ?? today
                    MenuCheck(L("Last 24 hours"), isOn: range == .last24Hours) { range = .last24Hours }
                    MenuCheck(L("Today"), isOn: range == .day(today)) { range = .day(today) }
                    MenuCheck(L("Yesterday"), isOn: range == .day(yesterday)) { range = .day(yesterday) }
                    Button { pickingDay = true } label: { Label("Pick date…", systemImage: "calendar") }
                } label: {
                    Chip(title: range.title, outlined: range != .last24Hours, trailingChevron: true)
                }
            }
    }


    // MARK: List

    @ViewBuilder
    private var list: some View {
        if model.reviewConnections.allSatisfy({ !$0.isOnline }) && !model.reviewConnections.isEmpty {
            EmptyStateView(systemImage: "wifi.slash", title: L("No servers online"), message: L("Review items appear when a server is reachable."))
        } else if loading && entries.isEmpty {
            ProgressView().frame(maxWidth: .infinity, minHeight: 200)
        } else if let loadError, entries.isEmpty {
            EmptyStateView(systemImage: "exclamationmark.triangle", title: L("Could not load review"), message: loadError)
        } else if entries.isEmpty {
            EmptyStateView(systemImage: "checkmark.circle", title: unreviewedOnly ? L("All caught up") : L("Nothing here"),
                           message: unreviewedOnly ? (kind == .alert ? L("There are no unreviewed alerts.") : L("There are no unreviewed detections.")) : nil)
        } else {
            ForEach(groupedByDay, id: \.day) { group in
                SectionLabel(text: FrigateFormat.dayTitle(group.day)).padding(.top, 6)
                if isWide {
                    // iPad and Mac: large pictures in a grid, like Frigate's review page.
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 280), spacing: 12)], spacing: 12) {
                        ForEach(group.entries) { entry in
                            if let conn = model.connection(for: entry.serverID) {
                                Button { open(entry) } label: {
                                    ReviewTile(entry: entry, conn: conn, showServer: model.orderedConnections.count > 1)
                                }
                                .buttonStyle(.plain)
                                .id(entry.id)
                                .contextMenu { reviewMenu(entry) }
                                .onGeometryChange(for: Bool.self) { proxy in
                                    // On screen: its middle within the scroll view.
                                    guard let bounds = proxy.bounds(of: .scrollView) else { return false }
                                    let frame = proxy.frame(in: .scrollView)
                                    return frame.midY >= 0 && frame.midY <= bounds.height
                                } action: { on in
                                    visibility.set(entry.id, on)
                                }
                                .onDisappear { visibility.set(entry.id, false) }
                            }
                        }
                    }
                } else {
                ForEach(group.entries) { entry in
                    if let conn = model.connection(for: entry.serverID) {
                        Button { open(entry) } label: {
                            ReviewRow(entry: entry, conn: conn, showServer: model.orderedConnections.count > 1)
                        }
                        .buttonStyle(.plain)
                        .contextMenu { reviewMenu(entry) }
                    }
                }
                }
            }
            if canLoadMore {
                Button {
                    Task { await loadMore() }
                } label: {
                    HStack { Spacer(); if loading { ProgressView() } else { Text("Load more") }; Spacer() }
                        .frame(height: 44)
                }
                .padding(.top, 4)
            }
            if entries.contains(where: { !$0.item.hasBeenReviewed }) {
                // Again below the last item, as in Frigate's web app: after scrolling through the
                // list it is right there.
                Button { Task { await markAllReviewed() } } label: {
                    HeaderTextLabel(title: "Mark all reviewed", loading: markingAll)
                }
                .buttonStyle(.plain)
                .disabled(markingAll)
                .frame(maxWidth: .infinity)
                .padding(.top, 8)
            }
        }
    }

    /// As in Frigate's web app: the camera's recordings from just before the item, which then
    /// counts as reviewed. The item's own screen is in the long-press menu.
    private func open(_ entry: ReviewEntry) {
        let item = entry.item
        model.reviewPath.append(PlaybackRoute(serverID: entry.serverID, camera: item.camera,
                                              day: Calendar.current.startOfDay(for: item.start), reviewID: item.id))
        if !item.hasBeenReviewed { Task { await markReviewed([entry]) } }
    }

    @ViewBuilder
    private func reviewMenu(_ entry: ReviewEntry) -> some View {
        Button { model.reviewPath.append(EventRoute(serverID: entry.serverID, review: entry.item)) } label: {
            Label("Event details", systemImage: "info.circle")
        }
        if !entry.item.hasBeenReviewed {
            Button { Task { await markReviewed([entry]) } } label: { Label("Mark reviewed", systemImage: "checkmark") }
        }
        ReviewItemMenu(item: entry.item, serverID: entry.serverID, actions: reviewActions)
    }

    private var isWide: Bool { sizeClass == .regular }
    private var showsTimeline: Bool { isWide && kind != .motion && !entries.isEmpty }

    private var groupedByDay: [(day: Date, entries: [ReviewEntry])] {
        let cal = Calendar.current
        let groups = Dictionary(grouping: entries) { cal.startOfDay(for: $0.item.start) }
        return groups.keys.sorted(by: >).map { (day: $0, entries: groups[$0]!) }
    }

    // MARK: Loading

    private func fetch(before: Date?) async throws -> [ReviewEntry] {
        guard kind != .motion else { return [] }
        let severity: Severity = kind == .alert ? .alert : .detection
        let cams = cameraFilter
        let labels = labelFilter.isEmpty ? nil : Array(labelFilter)
        let zones = zoneFilter.isEmpty ? nil : Array(zoneFilter)
        let reviewed: Bool? = unreviewedOnly ? false : nil
        let bounds = range.bounds
        return try await withThrowingTaskGroup(of: [ReviewEntry].self) { group in
            for conn in connections {
                guard let client = conn.client else { continue }
                let id = conn.server.id
                let serverCams = cams.isEmpty ? nil : conn.cameras(in: cams).map(\.name)
                if let serverCams, serverCams.isEmpty { continue }
                group.addTask {
                    let items = try await client.reviews(cameras: serverCams, labels: labels, zones: zones, severity: severity,
                                                         reviewed: reviewed, after: bounds.after, before: before ?? ScreenshotMode.before ?? bounds.before, limit: pageSize)
                    return items.map { ReviewEntry(serverID: id, item: $0) }
                }
            }
            var all: [ReviewEntry] = []
            for try await part in group { all += part }
            return all.sorted { $0.item.startTime > $1.item.startTime }
        }
    }

    private func reload(silent: Bool = false) async {
        // Only the latest load writes the list: a slow or cancelled one (filters or connections
        // changed meanwhile) must not overwrite newer items or leave a "cancelled" error behind.
        loads += 1
        let generation = loads
        if !silent { loading = true }
        loadError = nil
        // The counts on the segments and the tab badge come from each server's summary;
        // refresh it too, so items reviewed elsewhere (e.g. in Frigate's web UI) drop out.
        let counts = Task { await model.refreshAll() }
        defer { _ = counts }
        do {
            var result = try await fetch(before: nil)
            guard generation == loads else { return }
            // Frigate's list can lag a moment behind items just marked reviewed.
            for i in result.indices where model.reviewedIDs.contains(result[i].item.id) { result[i].item.hasBeenReviewed = true }
            if unreviewedOnly { result.removeAll { $0.item.hasBeenReviewed } }
            entries = result
            canLoadMore = result.count >= pageSize
        } catch {
            guard generation == loads else { return }
            if !Task.isCancelled && !error.isCancellation { loadError = error.localizedDescription }
        }
        loading = false
    }

    private func loadMore() async {
        guard let oldest = entries.last?.item.start else { return }
        loading = true
        if let more = try? await fetch(before: oldest) {
            let known = Set(entries.map(\.id))
            let fresh = more.filter { !known.contains($0.id) }
            entries += fresh
            canLoadMore = !fresh.isEmpty
        }
        loading = false
    }

    private func markReviewed(_ list: [ReviewEntry]) async {
        let byServer = Dictionary(grouping: list.filter { !$0.item.hasBeenReviewed }, by: \.serverID)
        for (serverID, items) in byServer {
            guard let conn = model.connection(for: serverID), let client = conn.client else { continue }
            do {
                try await client.markViewed(items.map(\.item.id))
                conn.noteReviewed(items.map(\.item))
                let ids = Set(items.map(\.id))
                for i in entries.indices where ids.contains(entries[i].id) { entries[i].item.hasBeenReviewed = true }
                model.reviewedIDs.formUnion(items.map(\.item.id))
                await conn.refresh()
            } catch {
                loadError = error.localizedDescription
            }
        }
        if unreviewedOnly {
            withAnimation { entries.removeAll { $0.item.hasBeenReviewed } }
        }
    }

    /// Marks every unreviewed item that matches the current filters, not only the loaded page,
    /// and refreshes the counts (again a moment later: Frigate's summary can lag behind).
    private func markAllReviewed() async {
        guard kind != .motion, !markingAll else { return }
        markingAll = true
        defer { markingAll = false }
        let severity: Severity = kind == .alert ? .alert : .detection
        let cams = cameraFilter
        let labels = labelFilter.isEmpty ? nil : Array(labelFilter)
        let zones = zoneFilter.isEmpty ? nil : Array(zoneFilter)
        for conn in connections {
            guard let client = conn.client else { continue }
            let serverCams = cams.isEmpty ? nil : conn.cameras(in: cams).map(\.name)
            if let serverCams, serverCams.isEmpty { continue }
            do {
                // Pages of unreviewed items until none are left (bounded, to be safe).
                for _ in 0..<20 {
                    let items = try await client.reviews(cameras: serverCams, labels: labels, zones: zones, severity: severity,
                                                         reviewed: false, limit: 500)
                    let ids = items.map(\.id).filter { !model.reviewedIDs.contains($0) }
                    if ids.isEmpty { break }
                    for chunk in stride(from: 0, to: ids.count, by: 100) {
                        try await client.markViewed(Array(ids[chunk..<min(chunk + 100, ids.count)]))
                    }
                    conn.noteReviewed(items.filter { ids.contains($0.id) })
                    model.reviewedIDs.formUnion(ids)
                }
            } catch {
                loadError = error.localizedDescription
            }
        }
        for i in entries.indices { entries[i].item.hasBeenReviewed = true }
        if unreviewedOnly { withAnimation { entries.removeAll() } }
        await model.refreshAll()
        try? await Task.sleep(for: .seconds(2))
        await model.refreshAll()
    }
}

struct ReviewRow: View {
    let entry: ReviewEntry
    let conn: ServerConnection
    var showServer: Bool = true

    var body: some View {
        let item = entry.item
        let camName = conn.config?.cameras[item.camera]?.displayName ?? FrigateFormat.prettyName(item.camera)
        HStack(spacing: 12) {
            RemoteImage(url: conn.client?.thumbnailURL(for: item), session: conn.client?.session ?? .shared)
                .frame(width: 112, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(alignment: .bottomTrailing) {
                    Text(item.inProgress ? "LIVE" : FrigateFormat.reviewDuration(item))
                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(item.inProgress ? Theme.recording : .black.opacity(0.7), in: RoundedRectangle(cornerRadius: 4))
                        .onPicture()
                        .padding(4)
                }
            if let title = item.data.metadata?.trimmedTitle {
                // GenAI's summary first, as on Frigate's review cards; the camera and time under it.
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.system(size: 14, weight: .semibold)).lineLimit(2)
                    if !item.hasBeenReviewed, let level = item.data.metadata?.threatLevel { ThreatChip(level: level) }
                    HStack(spacing: 5) {
                        ForEach(item.labels.prefix(3), id: \.self) { LabelIcon(label: $0) }
                        if showServer { ServerBadge(initial: conn.server.initial, tint: conn.server.tint) }
                        Text("\(camName) · \(meta(item))").font(.system(size: 12)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 5) {
                        ForEach(item.labels.prefix(4), id: \.self) { LabelIcon(label: $0) }
                    }
                    HStack(spacing: 6) {
                        if showServer { ServerBadge(initial: conn.server.initial, tint: conn.server.tint) }
                        Text(camName).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                    }
                    Text(meta(item)).font(.system(size: 12)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            if !item.hasBeenReviewed {
                Circle().fill(Theme.accent).frame(width: 10, height: 10).padding(.trailing, 4)
                    .accessibilityLabel("Unreviewed")
            }
        }
        .padding(8)
        .card(radius: 12)
        .contentShape(Rectangle())
    }

    private func meta(_ item: ReviewItem) -> String {
        var parts: [String] = []
        if showServer && item.data.metadata?.trimmedTitle == nil { parts.append(conn.server.name) }
        parts.append(FrigateFormat.time(item.start))
        let zones = (item.data.zones ?? []).map(FrigateFormat.prettyName)
        if !zones.isEmpty { parts.append(zones.joined(separator: ", ").lowercased()) }
        let subs = item.data.subLabels ?? []
        if !subs.isEmpty { parts.append(subs.joined(separator: ", ")) }
        return parts.joined(separator: " · ")
    }
}

/// The period Review shows: like Frigate, the last 24 hours by default, or one day.
enum ReviewRange: Hashable, CustomStringConvertible {
    case last24Hours
    case day(Date)

    var description: String {
        switch self {
        case .last24Hours: return "24h"
        case .day(let d): return "\(Int(d.timeIntervalSince1970))"
        }
    }

    var day: Date? { if case .day(let d) = self { return d } else { return nil } }

    var bounds: (after: Date, before: Date) {
        let now = Date()
        switch self {
        case .last24Hours: return (now.addingTimeInterval(-86400), now)
        case .day(let d):
            let end = Calendar.current.date(byAdding: .day, value: 1, to: d) ?? d.addingTimeInterval(86400)
            return (d, min(end, now))
        }
    }

    var title: String {
        switch self {
        case .last24Hours: return L("Last 24 hours")
        case .day(let d): return FrigateFormat.dayTitle(d)
        }
    }
}

/// GenAI's verdict on a review item, as Frigate marks it: "Needs review" or "Security concern".
/// Level 0 (normal) shows nothing.
struct ThreatChip: View {
    let level: Int
    var body: some View {
        if level > 0 {
            let concern = level >= 2
            Label(concern ? L("Security concern") : L("Needs review"),
                  systemImage: concern ? "exclamationmark.triangle.fill" : "person.fill.questionmark")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(concern ? Theme.destructive : Theme.warning)
                .lineLimit(1).fixedSize()
                .padding(.horizontal, 7).padding(.vertical, 2)
                .background((concern ? Theme.destructive : Theme.warning).opacity(0.16), in: Capsule())
        }
    }
}

extension Error {
    /// A cancelled task: Swift's CancellationError, or URLSession's own "cancelled".
    var isCancellation: Bool {
        self is CancellationError || (self as? URLError)?.code == .cancelled
    }
}
