import SwiftUI

struct ServersView: View {
    @Environment(AppModel.self) private var model
    @State private var reordering = false

    struct WebTarget: Identifiable {
        let url: URL
        let title: String
        var id: String { url.absoluteString }
    }

    /// Inside another navigation stack (the phone's More tab): no stack of its own, and a
    /// back button.
    var embedded = false

    var body: some View {
        if embedded {
            content
        } else {
            NavigationStack { content }
        }
    }

    @ViewBuilder
    private var content: some View {
        @Bindable var model = model
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        ScreenTitle(text: L("Servers"), showsBack: embedded)
                        Spacer()
                        Button { model.showAddServer = true } label: { HeaderIconLabel(systemName: "plus") }
                            .buttonStyle(.plain)
                        .accessibilityLabel("Add server")
                    }
                    .padding(.top, 8)
                    .padding(.bottom, 4)

                    SectionLabel(text: L("Show"))
                    Button {
                        model.scope = .all
                        model.tab = .live
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "server.rack").font(.system(size: 19))
                                .foregroundStyle(Theme.textTertiary)
                                .frame(width: 40, height: 40)
                                .background(Theme.control, in: RoundedRectangle(cornerRadius: 10))
                            VStack(alignment: .leading, spacing: 2) {
                                Text("All servers").font(.system(size: 16, weight: .semibold))
                                Text(allSummary).font(.system(size: 13)).foregroundStyle(Theme.textSecondary)
                            }
                            Spacer()
                            if model.scope == .all {
                                Image(systemName: "checkmark").font(.system(size: 17, weight: .bold)).foregroundStyle(Theme.accent)
                            }
                        }
                        .padding(14)
                        .card(border: model.scope == .all ? Theme.accent : Theme.cardBorder)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    HStack {
                        SectionLabel(text: L("Your servers"))
                        if model.servers.count > 1 {
                            Button { reordering = true } label: {
                                Image(systemName: "arrow.up.arrow.down")
                                    .font(.system(size: 14, weight: .semibold))
                                    .frame(width: 32, height: 28)
                                    .contentShape(Rectangle())
                            }
                            .accessibilityLabel("Reorder servers")
                        }
                    }
                    .padding(.top, 10)
                    ForEach(model.orderedConnections) { conn in
                        serverRow(conn)
                    }

                    SectionLabel(text: L("Settings")).padding(.top, 10)
                    NavigationLink {
                        LiveSettingsView()
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "square.grid.2x2")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(Theme.accent)
                                .frame(width: 32, height: 32)
                                .background(Theme.control, in: RoundedRectangle(cornerRadius: 8))
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Live view").font(.system(size: 16, weight: .semibold)).foregroundStyle(Theme.text)
                                Text("Live video, automatic live view, recent alerts")
                                    .font(.system(size: 13)).foregroundStyle(Theme.textSecondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.textTertiary)
                        }
                        .padding(.horizontal, 14).padding(.vertical, 12)
                        .card()
                    }
                    .buttonStyle(.plain)

                    HStack(spacing: 12) {
                        Image(systemName: "circle.lefthalf.filled")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(Theme.accent)
                            .frame(width: 32, height: 32)
                            .background(Theme.control, in: RoundedRectangle(cornerRadius: 8))
                        Text("Appearance").font(.system(size: 16, weight: .semibold)).foregroundStyle(Theme.text)
                        Spacer()
                        Menu {
                            ForEach(Appearance.allCases, id: \.self) { choice in
                                Button { model.appearance = choice } label: {
                                    if choice == model.appearance { Label(choice.title, systemImage: "checkmark") } else { Text(choice.title) }
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(model.appearance.title).font(.system(size: 15, weight: .medium))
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
                    .padding(.horizontal, 14).padding(.vertical, 12)
                    .card()

                    AppLockCard()

                    #if !targetEnvironment(macCatalyst)
                    NavigationLink {
                        PushSettingsView()
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "bell.badge")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(Theme.accent)
                                .frame(width: 32, height: 32)
                                .background(Theme.control, in: RoundedRectangle(cornerRadius: 8))
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Push notifications").font(.system(size: 16, weight: .semibold)).foregroundStyle(Theme.text)
                                Text("Frigate's notifications on this device").font(.system(size: 13)).foregroundStyle(Theme.textSecondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.textTertiary)
                        }
                        .padding(.horizontal, 14).padding(.vertical, 12)
                        .card()
                    }
                    .buttonStyle(.plain)
                    #endif

                    Text("Tender for Frigate · connects directly to your Frigate NVR servers. Not affiliated with the Frigate project.")
                        .font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 20)
                    versionLine
                }
                .padding(.horizontal, 16).readableWidth()
                .padding(.bottom, 24)
            }
            .refreshable { await Task { await model.refreshAll(reloadConfig: true) }.value }
            .screenBackground()
            .toolbar(.hidden, for: .navigationBar)
            .sheet(isPresented: $reordering) { ReorderServersSheet() }
    }

    /// "Version 1.0 (202611121554) · fe23b90"; the commit links to it on GitHub.
    private var versionLine: some View {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        let commit = (info["GitCommit"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return HStack(spacing: 4) {
            Text(L("Version \(version) (\(build))"))
            if let commit {
                Text("·")
                Link(commit, destination: URL(string: "https://github.com/sweebee/tender/commit/\(commit)")!)
                    .font(.system(size: 12).monospaced())
            }
        }
        .font(.system(size: 12))
        .foregroundStyle(Theme.textSecondary)
        .frame(maxWidth: .infinity)
        .textSelection(.enabled)
    }

    private var allSummary: String {
        let online = model.onlineConnections
        let cams = online.reduce(0) { $0 + $1.cameras.count }
        return L("\(cams) cameras") + " " + L("from \(online.count) online servers")
    }

    private func serverRow(_ conn: ServerConnection) -> some View {
        let active = model.scope == .server(conn.server.id)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 4) {
                Button {
                    model.scope = .server(conn.server.id)
                    model.tab = .live
                } label: {
                    HStack(spacing: 12) {
                        Text(conn.server.initial)
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(Theme.onTint)
                            .frame(width: 40, height: 40)
                            .background(conn.server.tint, in: RoundedRectangle(cornerRadius: 10))
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(conn.server.name).font(.system(size: 16, weight: .semibold)).lineLimit(1)
                                StatusDot(color: statusColor(conn))
                            }
                            Text(conn.metaLine).font(.system(size: 13)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                            Text(ServerConfig.displayAddress(conn.usingRemote ? (conn.server.remoteURL ?? conn.server.url) : conn.server.url))
                                .font(.system(size: 12)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        if active {
                            Image(systemName: "checkmark").font(.system(size: 17, weight: .bold)).foregroundStyle(Theme.accent)
                                .accessibilityLabel("Active server")
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                // The server's settings: its connection (address, sign-in) and Frigate's own settings.
                NavigationLink {
                    ServerSettingsView(serverID: conn.server.id)
                } label: {
                    // The same size as the sidebar's buttons.
                    Image(systemName: "gearshape").font(.system(size: 20, weight: .medium)).foregroundStyle(Theme.textSecondary)
                        .frame(width: 48, height: 48)
                        .background(Theme.control, in: RoundedRectangle(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.controlBorder, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L("Settings of \(conn.server.name)"))
            }
            if conn.status == .needsSignIn {
                HStack(spacing: 8) {
                    Text(conn.signInError ?? L("Your SSO session expired."))
                        .font(.system(size: 12))
                        .foregroundStyle(conn.signInError == nil ? Theme.warning : Theme.destructive)
                        .lineLimit(2)
                    Spacer(minLength: 6)
                    Button { Task { await conn.signInWithSSO() } } label: {
                        HStack(spacing: 6) {
                            if conn.signingIn { ProgressView().controlSize(.small) }
                            Text(conn.signingIn ? L("Signing in…") : L("Sign in again")).lineLimit(1).fixedSize()
                        }
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                    }
                    .buttonStyle(.plain)
                    .disabled(conn.signingIn)
                }
            }
        }
        .padding(14)
        .card(border: active ? Theme.accent : Theme.cardBorder)
    }

    private func statusColor(_ conn: ServerConnection) -> Color {
        switch conn.status {
        case .online: return Theme.online
        case .connecting, .needsSignIn: return Theme.warning
        case .offline: return Theme.offline
        }
    }
}

/// Settings for the Live tab, in their own screen.
struct LiveSettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    private func tileLiveName(_ t: AppModel.TileLive) -> String {
        switch t {
        case .always: return L("Always")
        case .onActivity: return L("On activity")
        case .off: return L("Off")
        }
    }

    private func tileStreamName(_ t: AppModel.TileStream) -> String {
        switch t {
        case .automatic: return L("Automatic")
        case .main: return L("Main stream")
        case .sub: return L("Sub stream")
        }
    }

    private var tileStreamExplanation: String {
        switch model.tileStream {
        case .automatic: return L("The main stream for large tiles on Wi-Fi, otherwise the lighter sub stream.")
        case .main: return L("Always the sharpest picture. Uses the most data and battery.")
        case .sub: return L("Always the lighter stream, a bit less sharp. Opening a camera still switches to its own stream.")
        }
    }

    private var tileLiveExplanation: String {
        switch model.tileLive {
        case .always: return L("Every tile plays live video. Uses more data and battery.")
        case .onActivity: return L("A tile plays live video while its camera sees motion or an object, and a picture otherwise.")
        case .off: return L("Tiles show a picture that refreshes every few seconds.")
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                ScreenTitle(text: L("Live view"), showsBack: true)
                .padding(.top, 8)
                .padding(.bottom, 4)

                SectionLabel(text: L("Camera tiles"))
                VStack(spacing: 0) {
                    row(PickerRow(title: L("Live video"), subtitle: tileLiveExplanation,
                                  options: AppModel.TileLive.allCases, selection: model.tileLive, label: tileLiveName) { choice in
                        withAnimation { model.tileLive = choice }
                    })
                    if model.tileLive != .off {
                        divider
                        row(PickerRow(title: L("Stream"), subtitle: tileStreamExplanation,
                                      options: AppModel.TileStream.allCases, selection: model.tileStream, label: tileStreamName) {
                            model.tileStream = $0
                        })
                    }
                    if model.tileLive == .always {
                        divider
                        row(ToggleRow(title: L("Also on mobile data"),
                                      subtitle: L("Otherwise tiles go live only on activity while on mobile data."),
                                      isOn: model.liveGridOnCellular) { model.liveGridOnCellular = $0 })
                    }
                    divider
                    row(ToggleRow(title: L("Whole picture"),
                                  subtitle: L("Tiles keep the camera's own shape instead of being cropped to the same size. Wide cameras take two columns and standing ones two rows, as in Frigate."),
                                  isOn: model.tileWholePicture) { on in withAnimation { model.tileWholePicture = on } })
                }
                .card()

                SectionLabel(text: L("Live video")).padding(.top, 14)
                VStack(spacing: 0) {
                    row(ToggleRow(title: L("Labels on live video"),
                                  subtitle: L("The clock, recording status, switched-off chips, object icons and motion dot over the live picture, on the tiles and in a camera's live view. A time in the picture itself comes from the camera."),
                                  isOn: model.liveLabels) { on in withAnimation { model.liveLabels = on } })
                    divider
                    row(ToggleRow(title: L("Keep screen on"),
                                  subtitle: L("The screen does not dim or lock while Live or a camera's live view is open."),
                                  isOn: model.keepScreenOn) { model.keepScreenOn = $0 })
                }
                .card()

                SectionLabel(text: L("Alerts")).padding(.top, 14)
                VStack(spacing: 0) {
                    row(ToggleRow(title: L("Show recent alerts"),
                                  subtitle: L("Shows unreviewed alerts of the last day at the top of Live."),
                                  isOn: model.showRecentAlerts) { on in withAnimation { model.showRecentAlerts = on } })
                    if model.showRecentAlerts {
                        divider
                        row(ToggleRow(title: L("Play alerts"),
                                      subtitle: L("Plays recent alerts as short looping clips. Turn off to show a still image."),
                                      isOn: model.playAlertPreviews) { model.playAlertPreviews = $0 })
                    }
                }
                .card()
            }
            .padding(.horizontal, 16).readableWidth()
            .padding(.bottom, 24)
        }
        .screenBackground()
        .toolbar(.hidden, for: .navigationBar)
    }

    private var divider: some View { Rectangle().fill(Theme.cardBorder).frame(height: 1) }

    private func row(_ content: some View) -> some View {
        content
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(minHeight: 56)
    }
}

/// Drag servers into the order the tabs show them in.
struct ReorderServersSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(model.servers) { server in
                    HStack(spacing: 12) {
                        ServerBadge(initial: server.initial, tint: server.tint, size: 28)
                        Text(server.name).font(.system(size: 16, weight: .semibold))
                    }
                    .listRowBackground(Theme.card)
                }
                .onMove { model.moveServers(from: $0, to: $1) }
            }
            .environment(\.editMode, .constant(.active))
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle(L("Reorder servers"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { closePresented(dismiss) }.confirmingBarButton() }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

/// App lock: a switch, and once on, how soon coming back asks again.
private struct AppLockCard: View {
    private var lock = AppLock.shared
    @State private var available = AppLock.shared.available

    var body: some View {
        VStack(spacing: 0) {
            Toggle(isOn: Binding(get: { lock.enabled }, set: { on in Task { await lock.setEnabled(on) } })) {
                HStack(spacing: 12) {
                    Image(systemName: "lock")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                        .frame(width: 32, height: 32)
                        .background(Theme.control, in: RoundedRectangle(cornerRadius: 8))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("App lock").font(.system(size: 16, weight: .semibold)).foregroundStyle(Theme.text)
                        Text(available ? L("\(lock.methodName) when opening Tender") : L("Set a passcode on this device to use the app lock."))
                            .font(.system(size: 13)).foregroundStyle(Theme.textSecondary)
                    }
                }
            }
            .disabled((!available && !lock.enabled) || lock.authenticating)
            .padding(.horizontal, 14).padding(.vertical, 12)

            if lock.enabled {
                Divider().overlay(Theme.cardBorder).padding(.leading, 58)
                HStack(spacing: 12) {
                    Text("Require").font(.system(size: 15)).foregroundStyle(Theme.text)
                        .padding(.leading, 44)
                    Spacer()
                    Menu {
                        ForEach(AppLock.Delay.allCases, id: \.self) { choice in
                            Button { lock.delay = choice } label: {
                                if choice == lock.delay { Label(choice.title, systemImage: "checkmark") } else { Text(choice.title) }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(lock.delay.title).font(.system(size: 15, weight: .medium))
                            Image(systemName: "chevron.up.chevron.down").font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundStyle(Theme.accent)
                        .lineLimit(1)
                        .fixedSize()
                        .frame(minHeight: 32)
                        .contentShape(Rectangle())
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
            }
        }
        .card()
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            available = AppLock.shared.available
        }
    }
}
