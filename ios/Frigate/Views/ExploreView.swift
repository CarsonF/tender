import SwiftUI

/// A tracked object on one of the servers.
struct ExploreEntry: Identifiable, Hashable {
    let serverID: UUID
    let event: FrigateEvent
    var id: String { "\(serverID.uuidString)/\(event.id)" }
}

/// Filters of the Explore tab, like Frigate's Explore page.
struct ExploreFilter: Equatable {
    var cameras: Set<String> = []
    var labels: Set<String> = []
    var zones: Set<String> = []
    var subLabels: Set<String> = []
    var day: Date? = nil
    var sort: FrigateClient.EventSort = .newest
    /// Part of a recognized license plate.
    var plate: String = ""
    /// Semantic search: text to look for, and where (the pictures, the descriptions or both).
    var query: String = ""
    var sources: Set<FrigateClient.SearchSource> = [.thumbnail, .description]
    /// Semantic search for objects that look like this one (Frigate's "Find similar").
    var similar: ExploreEntry? = nil

    var isActive: Bool { self != ExploreFilter() }
    /// A semantic search: results come best match first, from the servers that have it on.
    var isSearch: Bool { !query.isEmpty || similar != nil }
    /// Rows per label until a label is picked or the order changes; then one grid.
    var showsGrid: Bool { !labels.isEmpty || sort != .newest || !plate.isEmpty || isSearch }
    /// Only the label rows' shortcut endpoint can be used.
    var isPlain: Bool { plate.isEmpty && cameras.isEmpty && zones.isEmpty && subLabels.isEmpty && day == nil && ScreenshotMode.cameras == nil }
}

struct ExploreView: View {
    @Environment(AppModel.self) private var model
    @State private var filter = ExploreFilter()
    /// One grid of everything, newest first, instead of rows per label: Frigate's "Unfiltered grid" default view.
    @AppStorage("exploreGrid") private var gridByDefault = false
    private var showsGrid: Bool { gridByDefault || filter.showsGrid }
    /// Phones: two or three tiles per row in the grid. iPad and Mac fit as many as there is room for.
    @AppStorage("exploreGridColumns") private var phoneColumns = 2
    @State private var rows: [LabelRow] = []
    @State private var grid: [ExploreEntry] = []
    @State private var loading = false
    /// Counts loads, so only the latest one writes the results, the error and the spinner.
    @State private var loads = 0
    @State private var canLoadMore = false
    @State private var loadError: String?
    @State private var knownLabels: [String] = []
    @State private var knownSubLabels: [String] = []
    @State private var knownPlates: [String] = []
    @State private var searchText = ""
    @FocusState private var searchFocused: Bool
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var rowWidth: CGFloat = 0
    @State private var showDayPicker = false

    struct LabelRow: Identifiable {
        let label: String
        var count: Int?
        var entries: [ExploreEntry]
        var id: String { label }
    }

    private let pageSize = 50

    private var connections: [ServerConnection] { model.scopedConnections.filter(\.isOnline) }

    private var loadKey: String {
        "\(filter)|\(gridByDefault)|\(connections.map(\.id))"
    }

    var body: some View {
        @Bindable var model = model
        NavigationStack(path: $model.explorePath) {
            VStack(spacing: 0) {
                // Title, search and filters stay put; only the results scroll.
                header.padding(.bottom, 10)
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { rowWidth = $0 }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        content
                    }
                    .padding(.top, 2)
                    .padding(.bottom, 24)
                }
                // A new filter shows other (often shorter) content. A fresh scroll view starts at
                // the top; the old one stayed scrolled past the new content, a black screen.
                .id("\(filter)|\(gridByDefault)")
                // In a task of its own: the refresh's task is cancelled when the view redraws
                // (loading starts), which cancelled the requests and kept the old results.
                .refreshable { await Task { await reload() }.value }
                .scrollDismissesKeyboard(.immediately)
            }
            .screenBackground()
            .toolbar(.hidden, for: .navigationBar)
            .appDestinations()
            .task(id: loadKey) { await reload() }
            .task(id: connections.map(\.id)) { await loadOptions() }
            .sheet(isPresented: $showDayPicker) { DayPickerSheet(day: $filter.day) }
            // "Find similar" on an object's screen: back to Explore's grid with that search.
            .onChange(of: model.exploreSimilar, initial: true) { _, entry in
                guard let entry else { return }
                model.exploreSimilar = nil
                searchText = ""
                filter = ExploreFilter(similar: entry)
                model.explorePath = NavigationPath()
            }
        }
    }

    // MARK: Header and filters

    private var header: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                LargeTitle(text: L("Explore"))
                Spacer()
                if showsGrid && sizeClass != .regular {
                    Button {
                        withAnimation(.easeOut(duration: 0.2)) { phoneColumns = phoneColumns == 3 ? 2 : 3 }
                    } label: { HeaderIconLabel(systemName: phoneColumns == 3 ? "square.grid.2x2" : "square.grid.3x2") }
                    .buttonStyle(.plain)
                    .accessibilityLabel(phoneColumns == 3 ? "Two per row" : "Three per row")
                }
                Button { gridByDefault.toggle() } label: {
                    HeaderIconLabel(systemName: gridByDefault ? "rectangle.grid.1x2" : "square.grid.3x3")
                }
                .buttonStyle(.plain)
                .accessibilityLabel(gridByDefault ? "Per label" : "All in a grid")
            }
            .padding(.horizontal, 16)
            if showsSearchField { searchField }
            filters
        }
        .padding(.top, 8)
    }

    /// Servers with semantic search on: they can search by text and find similar objects.
    private var searchConnections: [ServerConnection] { connections.filter { $0.config?.semanticSearch == true } }

    /// Text search: a server has semantic search on.
    private var canSearchText: Bool { !searchConnections.isEmpty }
    /// Plate search: a server recognizes plates now (Frigate's license plate recognition) and has
    /// found some; plates left from before it was turned off do not count.
    private var canSearchPlates: Bool {
        !knownPlates.isEmpty && connections.contains { $0.config?.recognizesPlates == true }
    }
    private var showsSearchField: Bool { canSearchText || canSearchPlates }

    /// Frigate's one search box. With semantic search, Return searches the pictures and
    /// descriptions of tracked objects, and a license plate is picked from the suggestions under
    /// it: it becomes a filter chip, as in Frigate's search. Without semantic search the box
    /// searches license plates as you type.
    private var searchField: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.textSecondary)
                TextField("", text: $searchText,
                          prompt: Text(canSearchText ? "Search…" : "Search license plate").foregroundStyle(Theme.textSecondary))
                    .textInputAutocapitalization(canSearchText ? .sentences : .characters)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .focused($searchFocused)
                    .onSubmit { submitSearch() }
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                        if canSearchText { filter.query = "" } else { filter.plate = "" }
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.textSecondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                }
            }
            .font(.system(size: 16))
            .padding(.horizontal, 12)
            .frame(height: 40)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(searchFocused ? Theme.accent : Theme.controlBorder, lineWidth: 1))
            .padding(.horizontal, 16)
            if !plateSuggestions.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(plateSuggestions, id: \.self) { plate in
                            Button { pickPlate(plate) } label: {
                                Chip(title: plate, systemImage: "rectangle.and.text.magnifyingglass")
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 16)
                }
                .clipped() // Not under the status bar at the side of a closed iPhone Duo.
            }
        }
        // "Clear filters" also clears the search text.
        .onChange(of: filter.query) { _, q in if q.isEmpty && canSearchText && !searchFocused { searchText = "" } }
        .onChange(of: filter.plate) { _, p in if p.isEmpty && !canSearchText && !searchFocused { searchText = "" } }
        // Plates only: search a moment after typing stops, as before.
        .task(id: searchText) {
            guard !canSearchText else { return }
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            let q = searchText.trimmingCharacters(in: .whitespaces)
            if filter.plate != q { filter.plate = q }
        }
    }

    private func submitSearch() {
        let q = searchText.trimmingCharacters(in: .whitespaces)
        if canSearchText {
            // A new text search ends a similarity search, as in Frigate.
            if !q.isEmpty { filter.similar = nil }
            filter.query = q
        } else {
            filter.plate = q
        }
    }

    /// A suggested plate: the filter. With text search it becomes a chip and the box is free again.
    private func pickPlate(_ plate: String) {
        filter.plate = plate
        searchText = canSearchText ? "" : plate
        searchFocused = false
    }

    /// Plates that contain what is typed, loosely ("hk008" finds "HK-008-X").
    private var plateSuggestions: [String] {
        let q = PlateSearch.normalized(searchText)
        guard canSearchPlates, searchFocused, !q.isEmpty else { return [] }
        return knownPlates.filter { PlateSearch.normalized($0).contains(q) && $0 != searchText && $0 != filter.plate }
            .prefix(8).map { $0 }
    }

    private var sourcesTitle: String {
        if filter.sources.count == 1, let only = filter.sources.first {
            return only == .thumbnail ? L("Thumbnail") : L("Description")
        }
        return L("Thumbnail and description")
    }

    private var cameraOptions: [CameraConfig] {
        var seen = Set<String>()
        return connections.flatMap(\.cameras).filter { seen.insert($0.name).inserted }
    }

    private var zoneOptions: [String] {
        var zones = Set<String>()
        for cam in cameraOptions where filter.cameras.isEmpty || filter.cameras.contains(cam.name) {
            zones.formUnion(cam.zones?.keys ?? [:].keys)
        }
        zones.formUnion(filter.zones)
        return zones.sorted()
    }

    private var labelOptions: [String] {
        var set = Set(knownLabels)
        set.formUnion(rows.map(\.label))
        set.formUnion(filter.labels)
        return set.sorted { FrigateFormat.labelName($0) < FrigateFormat.labelName($1) }
    }

    private var subLabelOptions: [String] {
        Set(knownSubLabels).union(filter.subLabels).sorted()
    }

    private var filters: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                // First, so the way back to the default view needs no scrolling and stays put.
                if filter.isActive {
                    Button { filter = ExploreFilter() } label: {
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
                if let similar = filter.similar {
                    // Frigate's "Similarity search active", with a way out.
                    Button { filter.similar = nil } label: {
                        Chip(title: L("Similar to \(FrigateFormat.labelName(similar.event.label))"),
                             outlined: true, systemImage: "square.on.square", trailingXmark: true)
                    }
                    .accessibilityLabel("Clear similarity search")
                } else if !filter.query.isEmpty {
                    Menu {
                        option(L("Thumbnail"), filter.sources.contains(.thumbnail)) { toggleSource(.thumbnail) }
                        option(L("Description"), filter.sources.contains(.description)) { toggleSource(.description) }
                    } label: {
                        Chip(title: sourcesTitle, outlined: filter.sources.count == 1, trailingChevron: true)
                    }
                }
                // With text search the plate is a filter of its own, as a tag in Frigate's search box.
                if canSearchText && !filter.plate.isEmpty {
                    Button { filter.plate = "" } label: {
                        Chip(title: filter.plate, outlined: true, systemImage: "rectangle.and.text.magnifyingglass", trailingXmark: true)
                    }
                    .accessibilityLabel("Clear license plate")
                }
                Menu {
                    option(L("All cameras"), filter.cameras.isEmpty) { filter.cameras = [] }
                    // With several servers, cameras are grouped under their server's name.
                    ForEach(connections) { conn in
                        Section(connections.count > 1 ? conn.server.name : "") {
                            ForEach(conn.cameras, id: \.name) { cam in
                                option(cam.displayName, filter.cameras.contains(cam.name)) { toggle(&filter.cameras, cam.name) }
                            }
                        }
                    }
                } label: {
                    Chip(title: filter.cameras.isEmpty ? L("Cameras") : (filter.cameras.count == 1
                            ? cameraOptions.first { filter.cameras.contains($0.name) }?.displayName ?? L("\(filter.cameras.count) cameras")
                            : L("\(filter.cameras.count) cameras")),
                         outlined: !filter.cameras.isEmpty, trailingChevron: true)
                }
                Menu {
                    option(L("All labels"), filter.labels.isEmpty) { filter.labels = [] }
                    ForEach(labelOptions, id: \.self) { l in
                        option(FrigateFormat.labelName(l).capitalizedFirst, filter.labels.contains(l)) { toggle(&filter.labels, l) }
                    }
                } label: {
                    Chip(title: filter.labels.isEmpty ? L("Labels") : filter.labels.map { FrigateFormat.labelName($0).capitalizedFirst }.sorted().joined(separator: ", "),
                         outlined: !filter.labels.isEmpty, trailingChevron: true)
                }
                if !zoneOptions.isEmpty {
                    Menu {
                        option(L("All zones"), filter.zones.isEmpty) { filter.zones = [] }
                        // With several servers, zones are grouped under their server's name.
                        ForEach(connections) { conn in
                            let zones = conn.zones(only: filter.cameras)
                            if !zones.isEmpty {
                                Section(connections.count > 1 ? conn.server.name : "") {
                                    ForEach(zones, id: \.self) { z in
                                        option(FrigateFormat.prettyName(z), filter.zones.contains(z)) { toggle(&filter.zones, z) }
                                    }
                                }
                            }
                        }
                    } label: {
                        Chip(title: filter.zones.isEmpty ? L("Zones") : filter.zones.map(FrigateFormat.prettyName).sorted().joined(separator: ", "),
                             outlined: !filter.zones.isEmpty, trailingChevron: true)
                    }
                }
                if !subLabelOptions.isEmpty {
                    Menu {
                        option(L("All sub labels"), filter.subLabels.isEmpty) { filter.subLabels = [] }
                        ForEach(subLabelOptions, id: \.self) { s in
                            option(s, filter.subLabels.contains(s)) { toggle(&filter.subLabels, s) }
                        }
                    } label: {
                        Chip(title: filter.subLabels.isEmpty ? L("Sub labels") : filter.subLabels.sorted().joined(separator: ", "),
                             outlined: !filter.subLabels.isEmpty, trailingChevron: true)
                    }
                }
                Menu {
                    option(L("All dates"), filter.day == nil) { filter.day = nil }
                    let today = Calendar.current.startOfDay(for: Date())
                    option(L("Today"), filter.day == today) { filter.day = today }
                    let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: today)!
                    option(L("Yesterday"), filter.day == yesterday) { filter.day = yesterday }
                    Button { showDayPicker = true } label: { Label("Pick date…", systemImage: "calendar") }
                } label: {
                    Chip(title: filter.day.map(FrigateFormat.dayTitle) ?? L("All dates"), outlined: filter.day != nil, trailingChevron: true)
                }
            }
            .padding(.horizontal, 16)
        }
        .clipped() // Not under the status bar at the side of a closed iPhone Duo.
        .buttonStyle(.plain)
    }

    /// One of the two stays on: searching nowhere finds nothing.
    private func toggleSource(_ source: FrigateClient.SearchSource) {
        if filter.sources.contains(source) {
            if filter.sources.count > 1 { filter.sources.remove(source) }
        } else {
            filter.sources.insert(source)
        }
    }

    private func toggle(_ set: inout Set<String>, _ value: String) {
        if set.contains(value) { set.remove(value) } else { set.insert(value) }
    }

    private func option(_ title: String, _ on: Bool, action: @escaping () -> Void) -> some View {
        MenuCheck(title, isOn: on, action: action)
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        let empty = showsGrid ? grid.isEmpty : rows.isEmpty
        if connections.isEmpty {
            EmptyStateView(systemImage: "wifi.slash", title: L("No servers online"), message: L("Tracked objects appear when a server is reachable."))
        } else if loading && empty {
            ProgressView().frame(maxWidth: .infinity, minHeight: 200)
        } else if let loadError, empty {
            EmptyStateView(systemImage: "exclamationmark.triangle", title: L("Could not load objects"), message: loadError)
        } else if empty {
            EmptyStateView(systemImage: "magnifyingglass", title: L("Nothing found"), message: L("No tracked objects match these filters."))
        } else if showsGrid {
            gridView
        } else {
            ForEach(rows) { row in labelRow(row) }
        }
    }

    private func labelRow(_ row: LabelRow) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                filter.labels = [row.label]
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(FrigateFormat.labelName(row.label).capitalizedFirst)
                        .font(.system(size: 18, weight: .semibold)).foregroundStyle(Theme.text)
                    if let count = row.count {
                        Text(L("\(count) tracked objects")).font(.system(size: 13)).foregroundStyle(Theme.textSecondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right").font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.textSecondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 16)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 8) {
                    ForEach(row.entries) { entry in
                        NavigationLink(value: ObjectRoute(serverID: entry.serverID, event: entry.event)) {
                            ObjectTile(entry: entry, showLabel: false)
                                .frame(width: tileSide, height: tileSide)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }
            .clipped() // Not under the status bar at the side of a closed iPhone Duo.
        }
        .padding(.top, 6)
    }

    /// Tiles in a label row: 128 on phones; on iPad and Mac the row's ten tiles fill the width.
    private var tileSide: CGFloat {
        guard sizeClass == .regular, rowWidth > 0 else { return 128 }
        return max(128, (rowWidth - 32 - 9 * 8) / 10)
    }

    private var gridColumns: [GridItem] {
        if sizeClass == .regular { return [GridItem(.adaptive(minimum: 150), spacing: 8)] }
        return Array(repeating: GridItem(.flexible(), spacing: phoneColumns == 3 ? 6 : 8), count: phoneColumns == 3 ? 3 : 2)
    }

    private var gridView: some View {
        VStack(spacing: 8) {
            LazyVGrid(columns: gridColumns, spacing: 8) {
                ForEach(grid) { entry in
                    NavigationLink(value: ObjectRoute(serverID: entry.serverID, event: entry.event)) {
                        ObjectTile(entry: entry, showLabel: true, match: filter.isSearch ? match(entry.event) : nil,
                                   compact: sizeClass != .regular && phoneColumns == 3)
                            .aspectRatio(1, contentMode: .fit)
                    }
                    .buttonStyle(.plain)
                    .onAppear {
                        if entry.id == grid.last?.id, canLoadMore, !loading { Task { await loadMore() } }
                    }
                }
            }
            if loading && !grid.isEmpty { ProgressView().frame(height: 44) }
        }
        .padding(.horizontal, 16)
    }

    /// How well a search result matched, as Frigate shows it: a percentage, by picture or by description.
    private func match(_ e: FrigateEvent) -> ObjectTile.Match? {
        guard let d = e.searchDistance else { return nil }
        // Frigate: similarity distances are cosine distances; text distances are normalised z-scores.
        let confidence = filter.similar != nil ? 1 - d : 1 / (1 + exp(d))
        return ObjectTile.Match(byDescription: e.searchSource == "description",
                                percent: Int((max(0, min(1, confidence)) * 100).rounded()))
    }

    // MARK: Loading

    private var dayRange: (after: Date?, before: Date?) {
        guard let day = filter.day else { return (nil, nil) }
        return (day, Calendar.current.date(byAdding: .day, value: 1, to: day))
    }

    private func loadOptions() async {
        var labels = Set<String>(), subs = Set<String>(), plates = Set<String>()
        for conn in connections {
            guard let client = conn.client else { continue }
            labels.formUnion((try? await client.trackedLabels()) ?? [])
            subs.formUnion((try? await client.subLabels()) ?? [])
            plates.formUnion((try? await client.recognizedPlates()) ?? [])
        }
        knownLabels = Array(labels)
        knownSubLabels = Array(subs)
        knownPlates = plates.sorted()
    }

    /// Server and the cameras to ask it for, or nil when the camera filter excludes it.
    private func targets() -> [(conn: ServerConnection, client: FrigateClient, cameras: [String]?)] {
        connections.compactMap { conn in
            guard let client = conn.client else { return nil }
            if filter.cameras.isEmpty { return (conn, client, nil) }
            let cams = conn.cameras.map(\.name).filter { filter.cameras.contains($0) }
            return cams.isEmpty ? nil : (conn, client, cams)
        }
    }

    private func search(labels: [String]?, before: Date?, after: Date?, limit: Int) async throws -> [ExploreEntry] {
        let f = filter
        let zones = f.zones.isEmpty ? nil : Array(f.zones)
        let subs = f.subLabels.isEmpty ? nil : Array(f.subLabels)
        let plate = f.plate.isEmpty ? nil : PlateSearch.pattern(f.plate)
        return try await withThrowingTaskGroup(of: [ExploreEntry].self) { group in
            for t in targets() {
                let id = t.conn.server.id
                let client = t.client, cams = t.cameras
                group.addTask {
                    try await client.searchEvents(cameras: cams, labels: labels, zones: zones, subLabels: subs, plate: plate,
                                                  after: after, before: before, sort: f.sort, limit: limit)
                        .map { ExploreEntry(serverID: id, event: $0) }
                }
            }
            var all: [ExploreEntry] = []
            for try await part in group { all += part }
            return sorted(all)
        }
    }

    /// Semantic search on the servers that have it on (similar objects: on the object's own
    /// server), with the other filters, best match first.
    private func semanticResults() async throws -> [ExploreEntry] {
        let f = filter
        let range = dayRange
        let labels = f.labels.isEmpty ? nil : Array(f.labels)
        let zones = f.zones.isEmpty ? nil : Array(f.zones)
        let subs = f.subLabels.isEmpty ? nil : Array(f.subLabels)
        let plate = f.plate.isEmpty ? nil : PlateSearch.pattern(f.plate)
        let servers = targets().filter { t in
            if let similar = f.similar { return t.conn.server.id == similar.serverID }
            return t.conn.config?.semanticSearch == true
        }
        let all = try await withThrowingTaskGroup(of: [ExploreEntry].self) { group in
            for t in servers {
                let id = t.conn.server.id
                let client = t.client, cams = t.cameras
                group.addTask {
                    try await client.semanticSearch(query: f.similar == nil ? f.query : nil, similarTo: f.similar?.event.id,
                                                    sources: f.sources, cameras: cams, labels: labels, zones: zones, subLabels: subs,
                                                    plate: plate, after: range.after, before: range.before)
                        .map { ExploreEntry(serverID: id, event: $0) }
                }
            }
            var all: [ExploreEntry] = []
            for try await part in group { all += part }
            return all
        }
        return all.sorted { (match($0.event)?.percent ?? 0) > (match($1.event)?.percent ?? 0) }
    }

    private func sorted(_ list: [ExploreEntry]) -> [ExploreEntry] {
        switch filter.sort {
        case .newest: return list.sorted { $0.event.startTime > $1.event.startTime }
        case .oldest: return list.sorted { $0.event.startTime < $1.event.startTime }
        case .score: return list.sorted { ($0.event.bestScore ?? 0) > ($1.event.bestScore ?? 0) }
        }
    }

    private func reload() async {
        loads += 1
        let generation = loads
        loading = true
        loadError = nil
        do {
            if filter.isSearch {
                let result = try await semanticResults()
                guard generation == loads else { return }
                grid = result
                // Frigate's search returns its best matches at once; there are no further pages.
                canLoadMore = false
            } else if showsGrid {
                let range = dayRange
                let result = try await search(labels: filter.labels.isEmpty ? nil : Array(filter.labels),
                                              before: range.before, after: range.after, limit: pageSize)
                guard generation == loads else { return }
                grid = result
                // Frigate pages by time; sorting by score shows the best matches only.
                canLoadMore = filter.sort != .score && result.count >= pageSize
            } else {
                let result = try await loadRows()
                guard generation == loads else { return }
                rows = result
            }
        } catch {
            guard generation == loads else { return }
            if !Task.isCancelled && !error.isCancellation { loadError = error.localizedDescription }
        }
        loading = false
    }

    private func loadRows() async throws -> [LabelRow] {
        var byLabel: [String: LabelRow] = [:]
        if filter.isPlain {
            // One request per server: the latest objects of each label plus the totals.
            for t in targets() {
                let items = try await t.client.exploreEvents(limit: 10)
                for item in items {
                    var row = byLabel[item.event.label] ?? LabelRow(label: item.event.label, count: 0, entries: [])
                    row.entries.append(ExploreEntry(serverID: t.conn.server.id, event: item.event))
                    byLabel[item.event.label] = row
                }
                // event_count repeats on every item of a label; add it once per server.
                for (label, count) in Dictionary(items.map { ($0.event.label, $0.eventCount ?? 0) }, uniquingKeysWith: { a, _ in a }) {
                    let current = byLabel[label]?.count ?? 0
                    byLabel[label]?.count = current + count
                }
            }
        } else {
            let range = dayRange
            // Ask the servers which labels exist; the filter options may not have loaded yet.
            var found = Set(knownLabels)
            for t in targets() { found.formUnion((try? await t.client.trackedLabels()) ?? []) }
            let labels = Array(found)
            try await withThrowingTaskGroup(of: (String, [ExploreEntry]).self) { group in
                for label in labels {
                    group.addTask { (label, try await search(labels: [label], before: range.before, after: range.after, limit: 10)) }
                }
                for try await (label, entries) in group where !entries.isEmpty {
                    byLabel[label] = LabelRow(label: label, count: nil, entries: entries)
                }
            }
        }
        return byLabel.values
            .map { row in
                var r = row
                r.entries = Array(r.entries.sorted { $0.event.startTime > $1.event.startTime }.prefix(10))
                return r
            }
            .sorted {
                if let a = $0.count, let b = $1.count, a != b { return a > b }
                return ($0.entries.first?.event.startTime ?? 0) > ($1.entries.first?.event.startTime ?? 0)
            }
    }

    private func loadMore() async {
        guard let last = grid.last?.event.startTime else { return }
        loading = true
        let range = dayRange
        let labels = filter.labels.isEmpty ? nil : Array(filter.labels)
        let more: [ExploreEntry]?
        if filter.sort == .oldest {
            more = try? await search(labels: labels, before: range.before, after: Date(timeIntervalSince1970: last), limit: pageSize)
        } else {
            more = try? await search(labels: labels, before: Date(timeIntervalSince1970: last), after: range.after, limit: pageSize)
        }
        if let more {
            let known = Set(grid.map(\.id))
            let fresh = more.filter { !known.contains($0.id) }
            grid += fresh
            canLoadMore = !fresh.isEmpty
        }
        loading = false
    }
}

/// Square thumbnail of a tracked object with its age, like the tiles on Frigate's Explore page.
struct ObjectTile: View {
    let entry: ExploreEntry
    var showLabel: Bool
    /// A search result: how well it matched, and whether by its picture or its description.
    var match: Match? = nil
    /// Small tiles (three per row on a phone): the camera above the date and time, without
    /// "5 min ago", so the camera's name still fits.
    var compact = false
    @Environment(AppModel.self) private var model

    struct Match { var byDescription: Bool; var percent: Int }

    /// "15 nov, 13:14" in the user's language.
    private static func when(_ date: Date) -> String {
        if formatter.twelveHour != FrigateFormat.uses12Hour {
            let f = DateFormatter()
            f.setLocalizedDateFormatFromTemplate("dMMM\(FrigateFormat.hourTemplate)mm")
            formatter = (f, FrigateFormat.uses12Hour)
        }
        return formatter.f.string(from: date)
    }
    private static var formatter: (f: DateFormatter, twelveHour: Bool?) = (DateFormatter(), nil)

    var body: some View {
        let conn = model.connection(for: entry.serverID)
        let event = entry.event
        Color.clear
            .overlay {
                RemoteImage(url: conn?.client?.thumbnailURL(for: event), session: conn?.client?.session ?? .shared)
            }
            .overlay(alignment: .topLeading) {
                if showLabel {
                    HStack(spacing: 4) {
                        LabelIcon(label: event.label)
                        if let score = event.bestScore {
                            Text("\(Int((score * 100).rounded()))%")
                                .font(.system(size: 10, weight: .bold).monospacedDigit())
                                .padding(.horizontal, 5).padding(.vertical, 2)
                                .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 5))
                                .onPicture()
                        }
                    }
                    .padding(6)
                }
            }
            .overlay(alignment: .topTrailing) {
                if let match {
                    HStack(spacing: 3) {
                        Image(systemName: match.byDescription ? "text.alignleft" : "photo")
                            .font(.system(size: 9, weight: .bold))
                        Text("\(match.percent)%").font(.system(size: 10, weight: .bold).monospacedDigit())
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 5))
                    .onPicture()
                    .padding(6)
                    .accessibilityLabel(match.byDescription ? L("Matched description at \(match.percent)%") : L("Matched thumbnail at \(match.percent)%"))
                }
            }
            .overlay(alignment: .bottom) {
                if compact {
                    VStack(alignment: .leading, spacing: 0) {
                        if showLabel {
                            Text(conn?.config?.cameras[event.camera]?.displayName ?? FrigateFormat.prettyName(event.camera))
                                .lineLimit(1)
                        }
                        Text(Self.when(Date(timeIntervalSince1970: event.startTime)))
                            .font(.system(size: 10, weight: .medium).monospacedDigit()).foregroundStyle(.white.opacity(0.8))
                            .lineLimit(1)
                    }
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 6).padding(.vertical, 4)
                    .background(LinearGradient(colors: [.clear, .black.opacity(0.7)], startPoint: .top, endPoint: .bottom))
                    .onPicture()
                } else {
                HStack(spacing: 4) {
                    if showLabel {
                        Text(conn?.config?.cameras[event.camera]?.displayName ?? FrigateFormat.prettyName(event.camera))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                    } else {
                        Spacer(minLength: 0)
                    }
                    // The time as well, as Frigate shows it: "5 min ago" alone is hard to find back.
                    VStack(alignment: .trailing, spacing: 0) {
                        RelativeTimeText(date: Date(timeIntervalSince1970: event.startTime))
                        Text(Self.when(Date(timeIntervalSince1970: event.startTime)))
                            .font(.system(size: 10, weight: .medium).monospacedDigit()).foregroundStyle(.white.opacity(0.8))
                    }
                }
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 7).padding(.vertical, 5)
                .background(LinearGradient(colors: [.clear, .black.opacity(0.7)], startPoint: .top, endPoint: .bottom))
                .onPicture()
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .contentShape(RoundedRectangle(cornerRadius: 10))
    }
}

/// Sheet with a calendar for picking one day.
struct DayPickerSheet: View {
    @Binding var day: Date?
    @Environment(\.dismiss) private var dismiss
    @State private var picked = Date()

    var body: some View {
        NavigationStack {
            DatePicker("Date", selection: $picked, in: ...Date(), displayedComponents: .date)
                .datePickerStyle(.graphical)
                .padding(.horizontal)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { closePresented(dismiss) }.plainBarButton() }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { day = Calendar.current.startOfDay(for: picked); closePresented(dismiss) }
                            .confirmingBarButton()
                    }
                }
                .frame(maxHeight: .infinity, alignment: .top)
        }
        .presentationDetents([.medium, .large])
        .onAppear { picked = day ?? Date() }
    }
}

/// Matching license plates loosely: "hk008" finds "HK-008-X".
enum PlateSearch {
    /// Letters and digits only, upper case.
    static func normalized(_ text: String) -> String {
        String(text.uppercased().filter { $0.isLetter || $0.isNumber })
    }

    /// Regex for Frigate's recognized_license_plate filter: case-insensitive, contains the
    /// characters in order with optional dashes or spaces between them.
    static func pattern(_ text: String) -> String {
        let chars = normalized(text).map { String($0) }
        return "(?i).*" + chars.joined(separator: "[- ]?") + ".*"
    }
}
