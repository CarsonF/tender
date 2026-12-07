import AVFoundation
import SwiftUI

struct CameraView: View {
    let route: CameraRoute
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var overlayVisible = true
    @State private var overlayToken = 0
    /// The pointer rests on the controls over the video: keep them.
    @State private var pointerOnControls = false
    /// A menu in the overlay is open; the overlay must not hide underneath it.
    @State private var menuOpen = false
    @State private var player = LivePlayerState()
    /// The camera has a speaker go2rtc can send audio to.
    @State private var canTalk = false
    @State private var micDenied = false
    @State private var reviews: [ReviewItem] = []
    /// Long-press actions on today's events.
    @State private var reviewActions = ReviewActions()
    @State private var loadingReviews = true
    @State private var reviewsFailed = false
    @State private var share: ShareItem?
    @State private var fullscreen = false
    /// iPad and Mac: the video fills the window. The same player keeps playing (the stream
    /// is not opened again); only the things around it step aside.
    @State private var filling: Bool
    /// Swapped for the next camera with the arrow keys while filling the window: that one fills
    /// it too, so leaving does not take the window out of full screen.
    @State private var handingOverFill = false
    /// Swapped for another camera while the phone was turned to full screen: that one stays in
    /// full screen, so leaving does not turn the phone back upright.
    @State private var handingOverTurn = false
    /// iPhone Duo half folded on a table: video on the upper half, controls and events below.
    @State private var tabletop = false
    @State private var showPTZ = false
    @State private var showDebug = false
    /// PTZ pads drawn on the video in landscape (a sheet would cover the picture).
    @State private var landscapePTZ = false
    /// The part of a panoramic picture on screen, for the position bar.
    @State private var panoramaViewport = CGRect(x: 0, y: 0, width: 1, height: 1)
    /// The picture is zoomed in or being pinched: a sideways drag pans it instead of swiping to
    /// the next camera.
    @State private var pictureZoomed = false
    @State private var snapshotBusy = false
    /// The phone was turned to landscape by the full-screen button (not by hand).
    @State private var turnedForFullscreen: Bool
    /// Screens on the navigation stacks when this one appeared: more when it disappears means a
    /// screen was opened on top of it, fewer that this one was closed.
    @State private var depthOnAppear = 0
    private var navigationDepth: Int {
        model.livePath.count + model.reviewPath.count + model.explorePath.count + model.morePath.count + model.exportsPath.count
    }
    /// Manual ("on demand") recording, as in Frigate's live view: its event id while it runs.
    @State private var manualEventID: String?
    @State private var manualStart: Date?
    @State private var recordBusy = false
    /// Short message at the top ("Recording started"), in the same pill as saving clips.
    @State private var toast: ClipExporter.State = .idle
    /// nil until checked; true when a recording segment was written recently.
    @State private var recordingNow: Bool?
    @State private var errorMessage: String?

    init(route: CameraRoute) {
        self.route = route
        _filling = State(initialValue: route.fill)
        _turnedForFullscreen = State(initialValue: route.turned)
    }

    private var conn: ServerConnection? { model.connection(for: route.serverID) }
    private var camera: CameraConfig? { conn?.config?.cameras[route.camera] }
    /// Frigate runs the camera; one switched off has no picture, detection or recording.
    private var cameraOn: Bool {
        guard let conn, let camera else { return true }
        return conn.isCameraEnabled(camera)
    }
    /// Just switched on: Frigate takes a few seconds to start the camera; until the video
    /// plays the screen says so.
    @State private var switchingOn = false
    /// Streams to choose from; empty when the camera has no go2rtc restream.
    private var streams: [(title: String, name: String)] {
        guard let conn, let camera else { return [] }
        return conn.liveStreams(camera)
    }
    private var streamKey: String { "liveStream.\(route.serverID.uuidString).\(route.camera)" }
    /// The stream picked in a menu, remembered per camera.
    private var streamChoice: Binding<String> {
        Binding(get: { player.stream }, set: {
            player.stream = $0
            UserDefaults.standard.set($0, forKey: streamKey)
        })
    }

    /// iPhone held sideways: full-screen live video with an overlay that hides itself.
    /// The full-screen landscape layout is for phones; wide screens get `wideBody`.
    private var isLandscape: Bool { verticalSizeClass == .compact && horizontalSizeClass != .regular }
    /// iPad full screen and the Mac: video and today's events side by side.
    private var isWide: Bool { horizontalSizeClass == .regular }

    var body: some View {
        Group {
            if isLandscape, let conn, let client = conn.client, let camera {
                landscapeBody(conn: conn, client: client, camera: camera).onPicture()
            } else {
                portraitBody
            }
        }
        .background { keyCommands }
        .keepsScreenOn()
        .sheet(item: $share) { ShareSheet(items: $0.items) }
        .navigationDestination(isPresented: $showDebug) { CameraDebugView(serverID: route.serverID, camera: route.camera) }
        .overlay(alignment: .top) { ExportToast(state: toast) }
        .sheet(isPresented: $showPTZ) {
            if let client = conn?.client { PTZSheet(client: client, camera: route.camera)
                .presentationDetents([.height(320)])
                // Keep the video undimmed and usable while steering the camera.
                .presentationBackgroundInteraction(.enabled)
                .presentationDragIndicator(.visible) }
        }
        .alert("Something went wrong", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(errorMessage ?? "") }
        // Again once the server is connected: opened from a link at launch, it is not yet.
        .task(id: conn?.client == nil) { await loadReviews() }
        .task { await watchRecording() }
        // The window left full screen on the Mac (green button, Esc): the video stops filling it.
        .onChange(of: model.immersive) { _, on in if !on && filling { setFilling(false) } }
        // Closed (iPhone Duo) while the video filled the window: the phone's layout has no such state.
        .onChange(of: isWide) { _, wide in if !wide && filling { setFilling(false) } }
        .onDisappear {
            // Turned sideways by the full-screen button: turn back when this screen is left for
            // where it came from (Live), or the app stays in landscape with the phone held
            // upright. Opening playback from here keeps landscape; back from it, this screen is
            // still in full screen.
            if turnedForFullscreen && !handingOverTurn && navigationDepth <= depthOnAppear { setPhoneFullscreen(false) }
            player.suspended = true; player.talking = false
            // Like Frigate's web view: leaving the camera ends a manual recording.
            stopManualRecording()
            if filling {
                filling = false
                // Swapped for the next camera with the arrow keys: that one fills the window too.
                if !handingOverFill { model.immersive = false }
            }
        }
        .task(id: player.stream) {
            guard let client = conn?.client else { return }
            let stream = player.stream.isEmpty ? route.camera : player.stream
            // go2rtc reaches the camera to answer this, and while a slow camera answers, Frigate
            // can hold every other request too. Today's events first, at most 2 s, like Frigate's
            // web view defers it.
            let deadline = Date().addingTimeInterval(2)
            while loadingReviews && Date() < deadline { try? await Task.sleep(for: .milliseconds(100)) }
            if Task.isCancelled { return }
            canTalk = await client.supportsTwoWayAudio(stream: stream)
            if !canTalk { player.talking = false }
        }
        .alert("Microphone not available", isPresented: $micDenied) {
            Button("Settings") { if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) } }
            Button("OK", role: .cancel) {}
        } message: {
            Text("Allow Tender to use the microphone in Settings to talk through the camera.")
        }
        .alert("Picture in picture", isPresented: Binding(get: { player.pipError != nil }, set: { if !$0 { player.pipError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(player.pipError ?? "") }
        .task(id: player.playing) {
            connectingShown = false
            guard !player.playing else { return }
            try? await Task.sleep(for: .milliseconds(600))
            if !Task.isCancelled && !player.playing { connectingShown = true }
        }
        .onChange(of: player.micError) { _, err in
            if err != nil { player.talking = false; player.micError = nil; micDenied = true }
        }
        .onChange(of: cameraOn) { _, on in
            player.suspended = !on || !AppVisibility.shared.isVisible
            if on { switchingOn = true } else { switchingOn = false; stopManualRecording() }
        }
        .onChange(of: player.playing) { _, playing in if playing { switchingOn = false } }
        // Frigate starts the camera's stream a moment after it is switched on: try again
        // while it is not there yet, for half a minute.
        .task(id: switchingOn) {
            guard switchingOn else { return }
            for _ in 0..<10 {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled, switchingOn else { return }
                if player.status.hasPrefix("Stream unavailable") { player.reloadToken += 1 }
            }
            switchingOn = false
        }
        // Turned back to portrait by hand: no longer "full screen".
        .onChange(of: isLandscape) { _, landscape in if !landscape { turnedForFullscreen = false } }
        .onChange(of: AppVisibility.shared.isVisible) { _, visible in
            // Stop when it cannot be seen (in the background; on the Mac also a covered or
            // minimised window), start fresh when it can; picture in picture keeps it running.
            guard !player.pipActive else { return }
            player.suspended = !visible || !cameraOn
        }
        .onChange(of: scenePhase) { _, phase in
            // A manual recording ends with the app; picture in picture keeps it going.
            if phase == .background && !player.pipActive { stopManualRecording() }
        }
        .onAppear {
            depthOnAppear = navigationDepth
            player.suspended = !cameraOn
            // Sound as the user last left it on a camera (the overview always stays silent).
            if UserDefaults.standard.bool(forKey: LivePlayerState.soundKey) && player.muted { player.setMuted(false) }
            if player.stream.isEmpty {
                let streams = self.streams
                player.preferred = LivePlayerState.savedMode(server: route.serverID, camera: route.camera)
                if streams.isEmpty && conn?.go2rtcStreams != nil {
                    // No restream to play: go straight to snapshots instead of waiting for
                    // MSE and WebRTC to time out.
                    player.preferred = .mjpeg
                }
                // Opened from its overview tile: the tile's stream shows at once, until the stream
                // picked here has a frame of its own (the player switches without stopping).
                if let client = conn?.client {
                    player.bridgeStream = streams.first(where: { LiveConnection.isPlaying(client: client, stream: $0.name) })?.name
                }
                if let saved = UserDefaults.standard.string(forKey: streamKey), streams.contains(where: { $0.name == saved }) {
                    player.stream = saved
                } else {
                    // On mobile data start with the lighter sub stream when the camera has one.
                    let preferred = NetworkStatus.shared.isExpensive && streams.count > 1 ? streams.last : streams.first
                    player.stream = preferred?.name ?? route.camera
                }
            }
        }
    }

    private var portraitBody: some View {
        VStack(spacing: 0) {
            if !filling && !tabletop { header }
            if let conn, let client = conn.client, let camera {
                Group {
                    if isWide && tabletop && !filling {
                        TabletopLayout {
                            playerView(client: client, camera: camera)
                        } bottom: {
                            VStack(spacing: 0) {
                                header.padding(.top, 8)
                                controls(client: client, camera: camera) { setFilling(true) }
                                today(conn: conn, grid: true).frame(maxHeight: .infinity, alignment: .top)
                            }
                        }
                    } else if isWide {
                        // Video as large as the window allows with today's events in a row
                        // under it; the controls float over the video.
                        GeometryReader { geo in
                            VStack(spacing: 0) {
                                playerView(client: client, camera: camera)
                                    .clipShape(RoundedRectangle(cornerRadius: filling ? 0 : 12))
                                    .overlay(alignment: .bottom) {
                                        overlayControls(client: client, camera: camera)
                                            .fadingControls(showOverlayControls, pointerOver: $pointerOnControls)
                                    }
                                    // With a mouse the controls show while the pointer moves over the video.
                                    .onContinuousHover { phase in
                                        guard case .active = phase else { return }
                                        if !overlayVisible { withAnimation(.easeOut(duration: 0.25)) { overlayVisible = true } }
                                        keepOverlay()
                                    }
                                    .animation(.easeOut(duration: 0.2), value: showOverlayControls)
                                    // Exactly the picture's size: as wide as fits, never so tall
                                    // that today's row drops out of the window. Full screen: the
                                    // whole window, so a zoomed picture can fill it.
                                    .frame(width: filling ? geo.size.width : videoHeight(geo.size, camera) * videoAspect(camera),
                                           height: filling ? geo.size.height : videoHeight(geo.size, camera))
                                    .frame(maxWidth: .infinity)
                                if !filling {
                                    // A narrow window (iPhone Duo open and upright) has room under
                                    // the video for all of today's events instead of one row.
                                    let grid = Theme.stacksWide(geo.size.width)
                                    today(conn: conn, grid: grid)
                                        .frame(maxHeight: grid ? .infinity : nil, alignment: .top)
                                    if !grid { Spacer(minLength: 0) }
                                }
                            }
                            .padding(.top, filling ? 0 : 4)
                            .frame(maxHeight: .infinity, alignment: filling ? .center : .top)
                        }
                        .background(filling ? Color.black.ignoresSafeArea() : nil)
                        // The controls hide after 4 seconds without use, as in playback.
                        .task(id: overlayToken) {
                            try? await Task.sleep(for: .seconds(4))
                            guard !Task.isCancelled, !player.talking, !showPTZ else { return }
                            if MenuPresence.isShowing { overlayToken += 1; return }
                            if pointerOnControls { overlayToken += 1; return }
            withAnimation(.easeOut(duration: 0.25)) { overlayVisible = false }
                        }
                    } else {
                        // Video, controls and the Today header stay put; only the events
                        // scroll beneath them.
                        VStack(spacing: 0) {
                            playerView(client: client, camera: camera)
                            controls(client: client, camera: camera)
                            today(conn: conn)
                                .frame(maxHeight: .infinity, alignment: .top)
                        }
                    }
                }
                .fullScreenCover(isPresented: $fullscreen) {
                    FullscreenLiveView(client: client, camera: camera, stream: player.stream, muted: player.muted)
                        .onPicture()
                }
                // Sound changed in full screen: follow it here too.
                .onChange(of: fullscreen) { _, open in
                    guard !open else { return }
                    let sound = UserDefaults.standard.bool(forKey: LivePlayerState.soundKey)
                    if sound == player.muted { player.setMuted(!sound) }
                }
            } else {
                Spacer()
                EmptyStateView(systemImage: "video.slash", title: L("Camera unavailable"), message: L("The server is offline or the camera was removed."))
                Spacer()
            }
        }
        .onTabletop($tabletop)
        .screenBackground()
        .statusBarHidden(tabletop)
        .reviewActionsHost(reviewActions)
        .onChange(of: reviewActions.deletedIDs) { _, ids in reviews.removeAll { ids.contains($0.id) } }
        .toolbar(.hidden, for: .navigationBar)
        .toolbar(.hidden, for: .tabBar)
    }

    // MARK: Header

    private var header: some View {
        HStack {
            Button { dismiss() } label: {
                BackButtonLabel()
            }
            .accessibilityLabel("Back")
            Spacer()
            VStack(spacing: 2) {
                Text(camera?.displayName ?? FrigateFormat.prettyName(route.camera))
                    .font(.system(size: 17, weight: .semibold))
                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textSecondary)
            }
            Spacer()
            moreMenu
        }
        .headerBarPadding()
        .padding(.bottom, 8)
    }

    private var moreMenu: some View {
            Menu {
                // The stream is picked on the video itself (streamChip). The playback type is
                // remembered per camera, also for its tile in Live.
                // Plain buttons: a Picker in a Menu becomes a "Playback ›" submenu on the Mac.
                ForEach([(LivePlayerState.Mode.auto, L("Automatic")), (.mse, "MSE"), (.webrtc, "WebRTC"), (.mjpeg, "MJPEG")], id: \.0) { mode, title in
                    Button {
                        player.preferred = mode
                        LivePlayerState.saveMode(mode, server: route.serverID, camera: route.camera)
                    } label: {
                        if player.preferred == mode { Label(title, systemImage: "checkmark") } else { Text(title) }
                    }
                }
                Divider()
                Button { player.reloadToken += 1 } label: { Label("Reload stream", systemImage: "arrow.clockwise") }
                // Frigate's Debug view: what detection sees, with its boxes, zones and motion.
                if cameraOn {
                    Button { showDebug = true } label: { Label("Debug", systemImage: "ladybug") }
                }
                if let conn, let camera {
                    CameraSwitches(conn: conn, camera: camera)
                }
            } label: {
                HeaderIconLabel(systemName: "ellipsis")
            }
            .accessibilityLabel("More options")
    }

    private var subtitle: String {
        var parts = [conn?.server.name ?? ""]
        guard cameraOn else { return parts[0] }
        if player.videoSize.width > 0 {
            parts.append("\(Int(player.videoSize.width)) × \(Int(player.videoSize.height))")
        }
        if !player.activeMode.isEmpty { parts.append(player.activeMode == "webrtc" ? "WebRTC" : player.activeMode.uppercased()) }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    // MARK: Player

    private func playerView(client: FrigateClient, camera: CameraConfig) -> some View {
        ZStack {
            Color.black
            // The picture shown until the video plays zooms with it, so a filled panorama opens filled.
            ZStack {
                LivePlayerView(client: client, camera: camera.name, state: player, pip: true)
                if !player.playing { LivePoster(client: client, camera: camera.name).allowsHitTesting(false) }
            }
            .zoomable(contentAspect: videoAspect(camera),
                      fill: fillsPanorama(camera) ? Panorama.fill(server: route.serverID, camera: camera.name) : nil,
                      // Only for a panorama: it redraws the screen on every pinch frame.
                      onViewport: fillsPanorama(camera) ? { panoramaViewport = $0 } : nil,
                      zoomedIn: $pictureZoomed)
            // Wide screens: a tap shows or hides the controls over the video, as in playback.
            .onTapGesture { if isWide { toggleOverlay() } }
            streamStatus
            offCover(camera: camera)
        }
        .modifier(swipe(client: client))
        // Full screen on a wide screen: the whole window, the picture fitted inside it.
        .modifier(FitAspect(ratio: isWide && filling ? nil : (fillsPanorama(camera) ? Panorama.boxAspect : videoAspect(camera))))
        .overlay(alignment: .bottom) {
            if fillsPanorama(camera) && panoramaViewport.width < 0.98 {
                PanoramaPosition(viewport: panoramaViewport).padding(.bottom, 8)
            }
        }
        // Wide: the video fits the height too, so its overlays must hug the picture.
        .frame(maxWidth: isWide ? nil : .infinity)
        // Time top left, like the playback screens.
        .overlay(alignment: .topLeading) {
            if cameraOn {
            HStack(spacing: 6) {
                // A running manual recording always shows: it is the way to see it is on.
                if model.liveLabels {
                    clock(size: 12)
                    recBadge
                    if let conn { SwitchedOffChips(conn: conn, camera: camera) }
                }
                manualRecordingBadge
                // Objects being tracked, like the label beside the time in playback.
                if model.liveLabels {
                    ForEach(conn?.activeObjects[camera.name] ?? [], id: \.self) { LabelIcon(label: $0, size: VideoChip.height) }
                }
            }
            .padding(10)
            }
        }
        // Phone: picture in picture on the video itself (the row under it is full), bottom right:
        // the stream picker has the top right, like the quality picker in playback.
        .overlay(alignment: .bottomTrailing) {
            if !isWide && cameraOn && (player.pipSupported || player.pipActive) {
                Button { player.togglePiP?() } label: {
                    Image(systemName: "pip.enter").font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                        .frame(width: 32, height: VideoChip.height + 6)
                        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
                        .onPicture()
                        .padding(8)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Picture in picture")
            }
        }
        .overlay(alignment: .topTrailing) { if cameraOn { streamChip.padding(8) } }

    }

    /// Instead of the video while the camera is switched off in Frigate, or while it starts
    /// after being switched on.
    @ViewBuilder
    private func offCover(camera: CameraConfig) -> some View {
        if !cameraOn || (switchingOn && !player.playing) {
            VStack(spacing: 8) {
                if cameraOn {
                    ProgressView().tint(.white)
                } else {
                    Image(systemName: "video.slash").font(.system(size: 30)).foregroundStyle(Theme.textSecondary)
                }
                Text(cameraOn ? "Switching the camera on…" : "Camera is off")
                    .font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                Text(cameraOn ? "The picture appears once Frigate has the stream." : "Frigate does not fetch its picture, detect or record.")
                    .font(.system(size: 13)).foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center)
                if !cameraOn, let conn, conn.isAdmin, camera.canSwitchOff {
                    Button { conn.setCameraEnabled(camera, true) } label: {
                        Text("Switch on")
                            .font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.onColor)
                            .padding(.horizontal, 18).padding(.vertical, 8)
                            .background(Theme.accent, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 4)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(hex: 0x0D0E10))
        }
    }

    /// "Connecting…" shows only when the video takes a moment: a stream that already plays
    /// (opened from its tile) is there within a frame or two, and the label only flashed.
    @State private var connectingShown = false

    @ViewBuilder
    private var streamStatus: some View {
            if !player.playing && ScreenshotMode.liveTime == nil {
                if player.status.hasPrefix("Stream unavailable") {
                    VStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle").font(.title2)
                        Text(player.statusText).font(.system(size: 13)).multilineTextAlignment(.center)
                        Button("Retry") { player.reloadToken += 1 }.font(.system(size: 14, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16).padding(.vertical, 12)
                    .background(.black.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
                    .onPicture()
                    .padding()
                } else if connectingShown {
                    // Small, so the refreshing picture underneath stays in view: at the bottom on
                    // the phone; top centre on wide screens, where the controls take the bottom
                    // and the stream picker the top right.
                    HStack(spacing: 6) {
                        ProgressView().tint(.white).controlSize(.mini)
                        Text(player.statusText).font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8).frame(height: VideoChip.height)
                    .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
                    .onPicture()
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: isWide ? .top : .bottom)
                    .padding(isWide ? 10 : 0)
                    .padding(.bottom, isWide ? 0 : 10)
                    .allowsHitTesting(false)
                }
            }
    }

    /// Which stream plays, as a menu on the video; only when there is a choice.
    @ViewBuilder
    private var streamChip: some View {
        if streams.count > 1 {
            Menu {
                // Plain buttons: a Picker in a Menu becomes a "Stream ›" submenu on the Mac.
                ForEach(streams, id: \.name) { s in
                    Button { streamChoice.wrappedValue = s.name } label: {
                        if s.name == player.stream { Label(s.title, systemImage: "checkmark") } else { Text(s.title) }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "square.stack.3d.up").font(.system(size: 11, weight: .semibold))
                    Text(streams.first { $0.name == player.stream }?.title ?? player.stream)
                        .font(.system(size: 12, weight: .semibold)).lineLimit(1)
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .bold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 9).padding(.vertical, 5)
                .background(.black.opacity(0.6), in: Capsule())
                .onPicture()
            }
            .accessibilityLabel("Stream")
        }
    }

    @ViewBuilder
    private var recBadge: some View {
            // Recording shows as a red dot in the clock; only a stopped recording gets a badge.
            if recordingNow == false {
                HStack(spacing: 5) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 10))
                    Text("Not recording").lineLimit(1).minimumScaleFactor(0.8)
                }
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Theme.onLabel)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(Theme.warning, in: RoundedRectangle(cornerRadius: 6))
            }
    }

    /// The running clock, with a red dot while the camera is recording.
    private func clock(size: CGFloat) -> some View {
        HStack(spacing: 5) {
            // Not after recording was switched off, while the last segments are still fresh.
            if recordingNow == true, !(camera.map { conn?.isRecordSwitchedOff($0) == true } ?? false) {
                StatusDot(color: Theme.recording, size: size * 0.55).accessibilityLabel("Recording")
            }
            ClockLabel()
        }
        .font(.system(size: size, weight: .semibold).monospacedDigit())
        // Same look as the time label in playback.
        .padding(.horizontal, 8).frame(height: VideoChip.height)
        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
        .onPicture()
    }

    // MARK: Landscape

    private func landscapeBody(conn: ServerConnection, client: FrigateClient, camera: CameraConfig) -> some View {
        ZStack {
            Color.black.ignoresSafeArea()
            ZStack {
                Color.black
                LivePlayerView(client: client, camera: camera.name, state: player, pip: true)
                    .zoomable(contentAspect: videoAspect(camera), zoomedIn: $pictureZoomed)
                    .onTapGesture { toggleOverlay() }
                if !player.playing { LivePoster(client: client, camera: camera.name).allowsHitTesting(false) }
                offCover(camera: camera)
            }
            .modifier(swipe(client: client))
            .ignoresSafeArea()
            streamStatus
            if landscapePTZ {
                PTZControls(client: client, camera: camera.name, overlay: true)
                    .padding(.leading, 24)
                    .padding(.bottom, 64)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .transition(.opacity)
                    .simultaneousGesture(TapGesture().onEnded { keepOverlay() })
            }
                VStack(spacing: 0) {
                    HStack(spacing: 12) {
                        if turnedForFullscreen {
                            // Turned sideways by the full-screen button: this turns it back.
                            FullscreenButton(isOn: true, size: 40) { setPhoneFullscreen(false) }
                        } else {
                            Button { dismiss() } label: {
                                Image(systemName: "chevron.left").font(.system(size: 20, weight: .semibold)).frame(width: 44, height: 44)
                            }
                            .accessibilityLabel("Back")
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(camera.displayName).font(.system(size: 17, weight: .semibold))
                            Text(subtitle).font(.system(size: 12)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                        }
                        Spacer()
                        if model.liveLabels {
                            recBadge
                            SwitchedOffChips(conn: conn, camera: camera)
                        }
                        streamChip.simultaneousGesture(TapGesture().onEnded { menuOpen = true; keepOverlay() })
                        if model.liveLabels { clock(size: 13) }
                        moreMenu.simultaneousGesture(TapGesture().onEnded { menuOpen = true; keepOverlay() })
                    }
                    .foregroundStyle(Theme.text)
                    .padding(.horizontal, 8)
                    .background(Color.black.opacity(0.55).ignoresSafeArea(edges: [.top, .horizontal]))
                    .onPicture()

                    HStack {
                        Spacer()
                        VStack(spacing: 12) {
                            OverlayButton(systemImage: player.muted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                                          label: player.muted ? "Unmute" : "Mute") {
                                toggleSound(); keepOverlay()
                            }
                            OverlayButton(systemImage: "camera.fill", label: "Snapshot", busy: snapshotBusy) {
                                Task { await snapshot(client: client, camera: camera) }; keepOverlay()
                            }
                            OverlayButton(systemImage: manualEventID == nil ? "record.circle" : "stop.fill", label: "Record", busy: recordBusy) {
                                Task { await toggleManualRecording() }; keepOverlay()
                            }
                            .overlay(Circle().stroke(manualEventID != nil ? Theme.recording : .clear, lineWidth: 2))
                            if player.pipSupported || player.pipActive {
                                OverlayButton(systemImage: "pip.enter", label: "Picture in picture") {
                                    player.togglePiP?(); keepOverlay()
                                }
                            }
                            if canTalk {
                                OverlayButton(systemImage: player.talking ? "mic.fill" : "mic", label: "Talk") {
                                    Task { await toggleTalk() }; keepOverlay()
                                }
                                .overlay(Circle().stroke(player.talking ? Theme.accent : .clear, lineWidth: 2))
                            }
                            if camera.hasOnvif {
                                OverlayButton(systemImage: landscapePTZ ? "xmark" : "arrow.up.and.down.and.arrow.left.and.right",
                                              label: "PTZ") {
                                    withAnimation(.easeOut(duration: 0.2)) { landscapePTZ.toggle() }; keepOverlay()
                                }
                            }
                        }
                        .padding(.trailing, 12)
                        .disabled(!cameraOn)
                        .opacity(cameraOn ? 1 : 0.4)
                    }
                    .frame(maxHeight: .infinity)

                    HStack(spacing: 8) {
                        let objects = conn.activeObjects[camera.name] ?? []
                        ForEach(objects, id: \.self) { LabelIcon(label: $0, size: 22) }
                        Spacer()
                        // On this screen's own stack, as in portrait: back returns here, still in
                        // full screen. (It used to open in Explore, where back left the app in
                        // landscape on a screen made for portrait.)
                        NavigationLink(value: PlaybackRoute(serverID: route.serverID, camera: route.camera,
                                                            day: Calendar.current.startOfDay(for: Date()))) {
                            Label("Playback", systemImage: "clock.arrow.circlepath")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(Theme.accent)
                                .padding(.horizontal, 14).padding(.vertical, 8)
                                .background(.black.opacity(0.55), in: Capsule())
                                .onPicture()
                                .overlay(Capsule().stroke(Theme.accent, lineWidth: 1))
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 10)
                }
                .fadingControls(overlayVisible)
        }
        .toolbar(.hidden, for: .navigationBar)
        .toolbar(.hidden, for: .tabBar)
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .onChange(of: player.stream) { _, _ in menuOpen = false; keepOverlay() }
        .onChange(of: player.preferred) { _, _ in menuOpen = false; keepOverlay() }
        .onChange(of: player.reloadToken) { _, _ in menuOpen = false; keepOverlay() }
        .task(id: overlayToken) {
            // Hide the overlay after 4 seconds without touches.
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, !showPTZ, !landscapePTZ else { return }
            // Keep the overlay while one of its menus is open; check again later.
            if menuOpen || MenuPresence.isShowing { menuOpen = false; overlayToken += 1; return }
            if pointerOnControls { overlayToken += 1; return }
            withAnimation(.easeOut(duration: 0.25)) { overlayVisible = false }
        }
    }

    private func toggleOverlay() {
        menuOpen = false
        withAnimation(.easeOut(duration: 0.2)) { overlayVisible.toggle() }
        overlayToken += 1
    }

    private func keepOverlay() { overlayToken += 1 }

    // MARK: Controls

    /// `fullscreen`: what Fullscreen does; by default (phone) it turns the screen to landscape.
    private func controls(client: FrigateClient, camera: CameraConfig, fullscreen: (() -> Void)? = nil) -> some View {
        HStack(spacing: 0) {
            controlButton(player.muted ? "speaker.slash" : "speaker.wave.2", "Audio", active: !player.muted,
                          enabled: player.hasAudio || player.activeMode != "mjpeg") {
                toggleSound()
            }
            // Only what the camera can do, as over the video on wide screens: no speaker, no Talk.
            if canTalk {
                controlButton(player.talking ? "mic.fill" : "mic", "Talk", active: player.talking) {
                    Task { await toggleTalk() }
                }
            }
            controlButton("camera", "Snapshot", busy: snapshotBusy) {
                Task { await snapshot(client: client, camera: camera) }
            }
            controlButton(manualEventID == nil ? "record.circle" : "stop.circle.fill", "Record",
                          active: manualEventID != nil, activeColor: Theme.recording, busy: recordBusy) {
                Task { await toggleManualRecording() }
            }
            if camera.hasOnvif {
                controlButton("arrow.up.and.down.and.arrow.left.and.right", "PTZ") { showPTZ = true }
            }
            // Full screen on the phone is the landscape view, as in playback: turn the screen.
            controlButton("arrow.up.left.and.arrow.down.right", "Fullscreen") {
                if let fullscreen { fullscreen() } else { setPhoneFullscreen(true) }
            }
        }
        // Nothing to hear, capture or record while the camera is off.
        .disabled(!cameraOn)
        .opacity(cameraOn ? 1 : 0.35)
        .padding(.horizontal, 12)
        .padding(.top, 12)
        .padding(.bottom, 4)
    }

    private func videoAspect(_ camera: CameraConfig) -> CGFloat {
        player.videoSize.width > 0 ? player.videoSize.width / player.videoSize.height : camera.aspectRatio
    }

    /// A panoramic camera on a phone held upright: a 16:9 box, filled and panned. Wide screens
    /// (iPad, Mac, an open iPhone Duo) have room for the whole picture.
    private func fillsPanorama(_ camera: CameraConfig) -> Bool {
        !isWide && Panorama.isPanoramic(videoAspect(camera))
    }

    private func videoHeight(_ size: CGSize, _ camera: CameraConfig) -> CGFloat {
        if filling { return min(size.width / videoAspect(camera), size.height) }
        return max(160, min((size.width - 32) / videoAspect(camera), size.height - Self.wideStripHeight))
    }

    /// Keyboard (Mac, iPad): Esc leaves full screen, or else goes back to where the camera was
    /// opened from; the left and right arrows open the previous and next camera (`ScreenKeys`).
    private var keyCommands: some View {
        Color.clear
            .accessibilityHidden(true)
            .screenKeys(active: inFront) {
                ScreenKeys.Actions(back: { if filling { setFilling(false) } else { dismiss() } },
                                   stepCamera: { switchCamera(by: $0) })
            }
    }

    /// Nothing covers this screen: not Debug, an event opened from today's list or a sheet,
    /// which would otherwise close and take the camera with them.
    private var inFront: Bool { !(showDebug || showPTZ || share != nil || navigationDepth > depthOnAppear) }

    /// The previous or next camera in Live's order (around the end to the other end), in place of
    /// this one: Back still returns to where this screen was opened from, and a video that fills
    /// the window keeps filling it.
    private func switchCamera(by step: Int) {
        guard let conn, !model.livePath.isEmpty else { return }
        let order = LiveView.cameraOrder(of: conn, around: route.camera)
        guard order.count > 1, let i = order.firstIndex(of: route.camera) else { return }
        let next = CameraRoute(serverID: route.serverID, camera: order[(i + step + order.count) % order.count], fill: filling,
                               turned: turnedForFullscreen && isLandscape)
        handingOverFill = filling
        handingOverTurn = next.turned
        if model.openCamera != nil { model.openCamera = next }
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) {
            model.livePath.removeLast()
            model.livePath.append(next)
        }
    }

    /// Swiping sideways on the picture goes to the previous or next camera, as the arrow keys do;
    /// not while it is zoomed in (the drag pans it), PTZ is being steered or something covers it.
    private func swipe(client: FrigateClient) -> CameraSwipe {
        var previous: String?, next: String?
        if let conn, !model.livePath.isEmpty {
            let order = LiveView.cameraOrder(of: conn, around: route.camera)
            if order.count > 1, let i = order.firstIndex(of: route.camera) {
                previous = order[(i - 1 + order.count) % order.count]
                next = order[(i + 1) % order.count]
            }
        }
        return CameraSwipe(client: client, previous: previous, next: next,
                           enabled: !pictureZoomed && inFront && !landscapePTZ && !fullscreen) { switchCamera(by: $0) }
    }

    private func setFilling(_ on: Bool) {
        // Mac: the window animates into full screen itself; animating the layout as well made
        // the controls jump about.
        let animation: Animation? = ProcessInfo.processInfo.isMacCatalystApp ? nil : .easeInOut(duration: 0.3)
        withAnimation(animation) { filling = on; model.immersive = on }
        keepOverlay()
    }

    /// Height under the video on wide screens: today's row of events.
    static let wideStripHeight: CGFloat = 196

    /// Over the video on wide screens; shown and hidden like the playback controls.
    private var showOverlayControls: Bool { overlayVisible || player.talking }

    private func overlayControls(client: FrigateClient, camera: CameraConfig) -> some View {
        HStack(spacing: 16) {
            overlayButton(player.muted ? "speaker.slash" : "speaker.wave.2", "Audio", active: !player.muted,
                          enabled: player.hasAudio || player.activeMode != "mjpeg") { toggleSound() }
            if canTalk {
                overlayButton(player.talking ? "mic.fill" : "mic", "Talk", active: player.talking) { Task { await toggleTalk() } }
            }
            overlayButton("camera", "Snapshot", busy: snapshotBusy) { Task { await snapshot(client: client, camera: camera) } }
            overlayButton(manualEventID == nil ? "record.circle" : "stop.fill", "Record", active: manualEventID != nil,
                          activeColor: Theme.recording, busy: recordBusy) { Task { await toggleManualRecording() } }
            if camera.hasOnvif {
                overlayButton("arrow.up.and.down.and.arrow.left.and.right", "PTZ") { showPTZ = true }
            }
            if player.pipSupported || player.pipActive {
                overlayButton("pip.enter", "Picture in picture", active: player.pipActive) { player.togglePiP?() }
            }
            overlayButton(filling ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                          filling ? "Exit full screen" : "Fullscreen") { setFilling(!filling) }
        }
        .disabled(!cameraOn)
        .opacity(cameraOn ? 1 : 0.4)
        .padding(16)
    }

    private func overlayButton(_ icon: String, _ label: LocalizedStringKey, active: Bool = false, activeColor: Color = Theme.accent,
                               enabled: Bool = true, busy: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            // The same round buttons as OverlayButton in playback, with an on state.
            ZStack {
                Circle().fill(active ? activeColor : .black.opacity(0.6))
                if busy { ProgressView().tint(.white) } else {
                    Image(systemName: icon).font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(active ? Theme.onColor : .white)
                        // Swapped at once: animated, the old icon stayed put while the screen moved.
                        .transaction { $0.animation = nil }
                }
            }
            .frame(width: 56, height: 56)
            .opacity(enabled ? 1 : 0.4)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled || busy)
        .help(Text(label))
        .accessibilityLabel(label)
    }

    private func controlButton(_ icon: String, _ label: LocalizedStringKey, active: Bool = false, activeColor: Color = Theme.accent,
                               enabled: Bool = true, busy: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                ZStack {
                    Circle().fill(active ? activeColor : Theme.control)
                    Circle().stroke(Theme.controlBorder, lineWidth: 1)
                    if busy { ProgressView() } else {
                        Image(systemName: icon).font(.system(size: 19))
                            .foregroundStyle(active ? Theme.onColor : Theme.text)
                    }
                }
                .frame(width: 48, height: 48)
                Text(label).font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.textTertiary)
                    .lineLimit(1).minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity)
            .opacity(enabled ? 1 : 0.35)
        }
        .buttonStyle(.plain)
        .disabled(!enabled || busy)
        .accessibilityLabel(label)
    }

    // MARK: Manual recording

    /// "● REC 0:12" while a manual recording runs.
    @ViewBuilder
    private var manualRecordingBadge: some View {
        if let start = manualStart {
            TimelineView(.periodic(from: start, by: 1)) { ctx in
                HStack(spacing: 5) {
                    Circle().fill(.white).frame(width: 7, height: 7)
                    Text("REC \(FrigateFormat.duration(max(0, ctx.date.timeIntervalSince(start))))")
                        .font(.system(size: 11, weight: .bold).monospacedDigit())
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 8).frame(height: VideoChip.height)
                .background(Theme.recording, in: RoundedRectangle(cornerRadius: 6))
            }
            .accessibilityLabel("Recording")
        }
    }

    /// Starts or ends a manual recording, as the record button in Frigate's live view does: an
    /// event without an end that keeps the recording until it is stopped here.
    private func toggleManualRecording() async {
        guard let client = conn?.client, !recordBusy else { return }
        recordBusy = true
        defer { recordBusy = false }
        if let id = manualEventID {
            manualEventID = nil
            manualStart = nil
            do {
                try await client.endEvent(id)
                showToast(L("Recording stopped"))
            } catch {
                errorMessage = L("Could not stop the recording: \(error.localizedDescription)")
            }
        } else {
            do {
                manualEventID = try await client.startManualRecording(camera: route.camera)
                manualStart = Date()
                showToast(recordingNow == false ? L("Recording started. This camera does not keep recordings, so only a snapshot is saved.")
                                                : L("Recording started"))
            } catch FrigateError.unauthorized {
                errorMessage = L("Only admins can start a recording.")
            } catch {
                errorMessage = L("Could not start a recording: \(error.localizedDescription)")
            }
        }
    }

    private func showToast(_ text: String) {
        withAnimation { toast = .done(text) }
        Task {
            try? await Task.sleep(for: .seconds(text.count > 40 ? 5 : 2.5))
            if toast == .done(text) { withAnimation { toast = .idle } }
        }
    }

    /// Ends a running manual recording without waiting (leaving the screen, the app going away).
    private func stopManualRecording() {
        guard let id = manualEventID, let client = conn?.client else { return }
        manualEventID = nil
        manualStart = nil
        Task { try? await client.endEvent(id) }
    }

    private func setPhoneFullscreen(_ on: Bool) {
        turnedForFullscreen = on
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: on ? .landscapeRight : .portrait)) { _ in }
        }
        keepOverlay()
    }

    /// Turns the sound on or off and remembers it for the next camera opened.
    private func toggleSound() {
        player.setMuted(!player.muted)
        UserDefaults.standard.set(!player.muted, forKey: LivePlayerState.soundKey)
    }

    /// Starts or stops talking through the camera's speaker.
    private func toggleTalk() async {
        if player.talking {
            player.talking = false
            return
        }
        guard await AVAudioApplication.requestRecordPermission() else {
            micDenied = true
            return
        }
        player.talking = true
        // Hear the other side while talking.
        if player.muted { player.setMuted(false) }
    }

    private func snapshot(client: FrigateClient, camera: CameraConfig) async {
        snapshotBusy = true
        defer { snapshotBusy = false }
        do {
            let data = try await client.data("api/\(camera.name)/latest.jpg")
            guard let img = UIImage(data: data) else { throw FrigateError.notFrigate }
            share = ShareItem(items: [img])
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: Today

    /// `vertical`: a list beside the video (wide layout) instead of a row under it.
    /// `grid`: all of them under each other, as on the phone.
    private func today(conn: ServerConnection, vertical: Bool = false, grid: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Today").font(.system(size: 20, weight: .bold))
                Spacer()
                NavigationLink(value: PlaybackRoute(serverID: route.serverID, camera: route.camera, day: Calendar.current.startOfDay(for: Date()))) {
                    HStack(spacing: 6) {
                        Image(systemName: "clock.arrow.circlepath").font(.system(size: 14, weight: .semibold))
                        Text("Playback").font(.system(size: 15, weight: .semibold))
                    }
                    .foregroundStyle(Theme.onColor)
                    .padding(.horizontal, 14).frame(height: 36)
                    .background(Theme.accent, in: Capsule())
                    .frame(minHeight: 44)
                }
                .buttonStyle(.plain)
            }
            if loadingReviews && reviews.isEmpty {
                ProgressView().frame(maxWidth: .infinity, minHeight: 80)
            } else if reviewsFailed && reviews.isEmpty {
                VStack(spacing: 6) {
                    Text("Couldn't load today's activity").font(.system(size: 14)).foregroundStyle(Theme.textSecondary)
                    Button("Try again") { Task { await loadReviews() } }
                        .font(.system(size: 15, weight: .semibold))
                        .frame(minHeight: 44)
                }
                .frame(maxWidth: .infinity, minHeight: 80)
            } else if reviews.isEmpty {
                Text("No activity today").font(.system(size: 14)).foregroundStyle(Theme.textSecondary)
                    .frame(maxWidth: .infinity, minHeight: 60)
            } else if vertical {
                Stable(key: reviews.map(\.id)) {
                LazyVStack(spacing: 8) {
                    ForEach(reviews) { r in
                        NavigationLink(value: EventRoute(serverID: route.serverID, review: r)) {
                            HStack(spacing: 10) {
                                RemoteImage(url: conn.client?.thumbnailURL(for: r), session: conn.client?.session ?? .shared)
                                    .frame(width: 96, height: 58)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                VStack(alignment: .leading, spacing: 5) {
                                    HStack(spacing: 4) { ForEach(r.labels, id: \.self) { LabelIcon(label: $0, size: 18) } }
                                    Text(FrigateFormat.time(r.start, seconds: true)).font(.system(size: 14, weight: .semibold))
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(8)
                            .card(radius: 12)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .contextMenu { ReviewItemMenu(item: r, serverID: route.serverID, actions: reviewActions) }
                    }
                }
                }
                .stable()
            } else if !isWide || grid {
                // Phone: all of today's events in two columns, filling the screen under the
                // video instead of one row with empty space below.
                Stable(key: reviews.map(\.id) + [isWide ? "wide" : "phone"]) {
                ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: isWide ? 4 : 2), spacing: 12) {
                    ForEach(reviews) { r in
                        NavigationLink(value: EventRoute(serverID: route.serverID, review: r)) {
                            VStack(alignment: .leading, spacing: 5) {
                                Color.clear
                                    .aspectRatio(16 / 9, contentMode: .fit)
                                    .overlay {
                                        RemoteImage(url: conn.client?.thumbnailURL(for: r), session: conn.client?.session ?? .shared)
                                    }
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.cardBorder, lineWidth: 1))
                                    .overlay(alignment: .topLeading) {
                                        HStack(spacing: 3) { ForEach(r.labels.prefix(3), id: \.self) { LabelIcon(label: $0, size: 18) } }.padding(6)
                                    }
                                    .overlay(alignment: .bottomTrailing) {
                                        if let end = r.endTime {
                                            Text(FrigateFormat.duration(max(0, end - r.startTime)))
                                                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                                                .foregroundStyle(.white)
                                                .padding(.horizontal, 5).padding(.vertical, 2)
                                                .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 5))
                                                .onPicture()
                                                .padding(6)
                                        }
                                    }
                                Text(FrigateFormat.time(r.start)).font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .contextMenu { ReviewItemMenu(item: r, serverID: route.serverID, actions: reviewActions) }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
                }
                // Runs to the screen edges, so the scroll bar sits at the side.
                .padding(.horizontal, -16)
                }
                .stable()
            } else {
                // Kept apart from the live player, which redraws this screen often: a long-press
                // menu that is rebuilt while open closes again (or flickers).
                Stable(key: reviews.map(\.id) + [isWide ? "wide" : "phone"]) {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 10) {
                        ForEach(reviews) { r in
                            NavigationLink(value: EventRoute(serverID: route.serverID, review: r)) {
                                VStack(alignment: .leading, spacing: 6) {
                                    RemoteImage(url: conn.client?.thumbnailURL(for: r), session: conn.client?.session ?? .shared)
                                        .frame(width: isWide ? 168 : 132, height: isWide ? 95 : 80)
                                        .clipShape(RoundedRectangle(cornerRadius: 10))
                                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.cardBorder, lineWidth: 1))
                                        .overlay(alignment: .bottomLeading) {
                                            HStack(spacing: 3) { ForEach(r.labels.prefix(3), id: \.self) { LabelIcon(label: $0, size: 16) } }.padding(6)
                                        }
                                    Text(FrigateFormat.time(r.start)).font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                                }
                            }
                            .buttonStyle(.plain)
                            .contextMenu { ReviewItemMenu(item: r, serverID: route.serverID, actions: reviewActions) }
                        }
                    }
                    // The margin inside the scroll view, so the row runs to the screen edge.
                    .padding(.horizontal, 16)
                }
                // Only as tall as the thumbnails: under the big video on wide screens the
                // row would otherwise take all the height that is left.
                .fixedSize(horizontal: false, vertical: true)
                }
                .stable()
                // Undo the column's margin for the row only.
                .padding(.horizontal, -16)
            }
        }
        // Beside the video (vertical) the column already has its margins; its top lines up
        // with the video.
        .padding(.horizontal, vertical ? 0 : 16)
        .padding(.top, vertical ? 0 : 14)
    }

    /// Shows REC only while Frigate is actually writing recordings for this camera.
    /// Segments land 5 to 20 seconds after the fact, so allow 45 seconds before warning,
    /// and need two misses in a row so a single slow write does not flip the badge.
    private func watchRecording() async {
        var misses = 0
        while !Task.isCancelled {
            if let client = conn?.client {
                let now = Date()
                if let segs = try? await client.recordings(camera: route.camera, after: now.addingTimeInterval(-120), before: now) {
                    let latest = segs.map(\.endTime).max() ?? 0
                    let fresh = now.timeIntervalSince1970 - latest < 45
                    misses = fresh ? 0 : misses + 1
                    if fresh { recordingNow = true }
                    else if misses >= 2 || recordingNow == nil {
                        // Recording switched off in Frigate: no badge rather than a warning.
                        recordingNow = camera.map { conn?.isRecordEnabled($0) == true } == true ? false : nil
                    }
                }
            }
            try? await Task.sleep(for: .seconds(10))
        }
    }

    private func loadReviews() async {
        guard let client = conn?.client else { loadingReviews = false; return }
        loadingReviews = true
        reviewsFailed = false
        let start = Calendar.current.startOfDay(for: Date())
        // A connection that went quiet (another network, a dropped NAT entry) only fails at the
        // timeout, and the spinner seemed stuck; a new try mostly gets through at once. A failure
        // is not "No activity today".
        for attempt in 1...3 {
            do {
                reviews = try await client.reviews(cameras: [route.camera], after: start, before: ScreenshotMode.before,
                                                   limit: 50, timeout: 8)
                loadingReviews = false
                return
            } catch {
                if Task.isCancelled { return }
                if attempt < 3 { try? await Task.sleep(for: .seconds(1)) }
            }
        }
        reviewsFailed = true
        loadingReviews = false
    }
}

// MARK: - Fullscreen

struct FullscreenLiveView: View {
    let client: FrigateClient
    let camera: CameraConfig
    @State private var state = LivePlayerState()
    @Environment(\.dismiss) private var dismiss

    init(client: FrigateClient, camera: CameraConfig, stream: String, muted: Bool) {
        self.client = client
        self.camera = camera
        let s = LivePlayerState()
        s.stream = stream
        s.muted = muted
        _state = State(initialValue: s)
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black.ignoresSafeArea()
            LivePlayerView(client: client, camera: camera.name, state: state)
                .zoomable(contentAspect: state.videoSize.width > 0 ? state.videoSize.width / state.videoSize.height : camera.aspectRatio)
                .ignoresSafeArea()
                .onChange(of: AppVisibility.shared.isVisible) { _, visible in state.suspended = !visible }
            if !state.playing {
                LivePoster(client: client, camera: camera.name).ignoresSafeArea().allowsHitTesting(false)
                VStack(spacing: 8) {
                    ProgressView().tint(.white)
                    Text(state.statusText).font(.system(size: 13)).foregroundStyle(.white)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack {
                OverlayButton(systemImage: "xmark", size: 40, label: "Close") { closePresented(dismiss) }
                Spacer()
                OverlayButton(systemImage: state.muted ? "speaker.slash.fill" : "speaker.wave.2.fill", size: 40,
                              label: state.muted ? "Unmute" : "Mute") {
                state.setMuted(!state.muted)
                UserDefaults.standard.set(!state.muted, forKey: LivePlayerState.soundKey)
            }
            }
            .padding(16)
        }
        .statusBarHidden()
        .keepsScreenOn()
    }
}

// MARK: - PTZ

struct PTZSheet: View {
    let client: FrigateClient
    let camera: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        PTZControls(client: client, camera: camera, overlay: false)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .overlay(alignment: .topTrailing) {
                Button { closePresented(dismiss) } label: {
                    Image(systemName: "xmark").font(.system(size: 12, weight: .bold)).foregroundStyle(Theme.textSecondary)
                        .frame(width: 30, height: 30).background(Theme.control, in: Circle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("Close")
                .padding(12)
            }
            // The Mac has no detents: a small window of its own size.
            .frame(width: ProcessInfo.processInfo.isMacCatalystApp ? 380 : nil, height: ProcessInfo.processInfo.isMacCatalystApp ? 320 : nil)
            .background(Theme.card)
            .presentationBackground(Theme.card)
            .fittedSheet()
    }
}

/// Pan, tilt and zoom pads for a camera. Shows only what the camera supports (from
/// /api/<camera>/ptz/info) plus its presets. `overlay` is the compact style drawn on top of
/// the video in landscape.
struct PTZControls: View {
    let client: FrigateClient
    let camera: String
    var overlay: Bool
    @State private var socket: URLSessionWebSocketTask?
    @State private var info: PTZInfo?

    struct PTZInfo: Decodable {
        var features: [String]?
        var presets: [String]?
    }

    // Unknown capabilities: show everything.
    private var canMove: Bool { info?.features.map { $0.contains("pt") } ?? true }
    private var canZoom: Bool { info?.features.map { $0.contains("zoom") } ?? true }
    private var presets: [String] { info?.presets ?? [] }
    private var size: CGFloat { overlay ? 46 : 56 }

    var body: some View {
        VStack(spacing: overlay ? 10 : 16) {
            if !overlay {
                Text(canMove ? "Pan, tilt and zoom" : "Zoom").font(.headline).padding(.top, 20)
            }
            HStack(alignment: .center, spacing: overlay ? 20 : 36) {
                if canMove {
                    VStack(spacing: overlay ? 4 : 8) {
                        pad("chevron.up", "MOVE_UP")
                        HStack(spacing: overlay ? 4 : 8) {
                            pad("chevron.left", "MOVE_LEFT")
                            Color.clear.frame(width: size, height: size)
                            pad("chevron.right", "MOVE_RIGHT")
                        }
                        pad("chevron.down", "MOVE_DOWN")
                    }
                }
                if canZoom {
                    VStack(spacing: 8) {
                        pad("plus.magnifyingglass", "ZOOM_IN")
                        pad("minus.magnifyingglass", "ZOOM_OUT")
                    }
                }
            }
            if !presets.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(presets, id: \.self) { preset in
                            Button { send("preset_\(preset)") } label: {
                                Chip(title: preset.capitalizedFirst, systemImage: "scope")
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, overlay ? 0 : 16)
                }
                .frame(maxWidth: overlay ? 320 : .infinity)
            }
        }
        .task {
            if let i = try? await client.get(PTZInfo.self, "api/\(camera)/ptz/info"), i.features != nil { info = i }
        }
        .task {
            let req = await client.webSocketRequest(for: client.socketURL("ws"))
            guard !Task.isCancelled else { return }
            let task = client.session.webSocketTask(with: req)
            task.resume()
            socket = task
        }
        .onDisappear { socket?.cancel(with: .goingAway, reason: nil); socket = nil }
    }

    private func send(_ command: String) {
        let msg = #"{"topic":"\#(camera)/ptz","payload":"\#(command)","retain":false}"#
        socket?.send(.string(msg)) { _ in }
    }

    private func pad(_ icon: String, _ command: String) -> some View {
        Image(systemName: icon)
            .font(.system(size: overlay ? 18 : 20, weight: .semibold))
            .foregroundStyle(overlay ? .white : Theme.text)
            .frame(width: size, height: size)
            .background(overlay ? AnyShapeStyle(.black.opacity(0.55)) : AnyShapeStyle(Theme.control), in: Circle())
            .overlay(Circle().stroke(overlay ? Color.white.opacity(0.15) : Theme.controlBorder, lineWidth: 1))
            .onLongPressGesture(minimumDuration: 0, maximumDistance: 40, pressing: { down in
                send(down ? command : "STOP")
            }, perform: {})
            .accessibilityLabel(command.replacingOccurrences(of: "_", with: " ").lowercased())
    }
}

/// `aspectRatio(_:contentMode: .fit)` when there is a ratio; none at all otherwise. (A nil ratio
/// would not mean "none": SwiftUI then takes the content's own shape, square for a video view.)
private struct FitAspect: ViewModifier {
    let ratio: CGFloat?
    func body(content: Content) -> some View {
        if let ratio { content.aspectRatio(ratio, contentMode: .fit) } else { content }
    }
}
