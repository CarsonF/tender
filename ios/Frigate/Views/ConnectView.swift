import SwiftUI
import UniformTypeIdentifiers

struct ConnectView: View {
    var isOnboarding = false
    var existing: ServerConfig? = nil

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var url = ""
    @State private var username = ""
    @State private var password = ""
    @State private var showPassword = false
    /// Where the app signs in: at Frigate, at a proxy in front of it with Basic auth, or on the
    /// proxy's login page (`ProxyLogin`). Found by Test and save, from what the server answers.
    @State private var signIn: SignIn = .frigate
    /// The client certificate and headers, folded away until needed.
    @State private var showAdvanced = false
    private var basicAuth: Bool { signIn == .basic }
    /// The new server's ID, the same for every test: the login page keeps its own store per server.
    @State private var draftID = UUID()
    /// The proxy's login page, open for this address.
    @State private var loginPage: LoginPage?
    /// Bumped after signing in or out, to read the cookie store again.
    @State private var loginChanged = 0
    @State private var useRemote = false
    @State private var remoteURL = ""
    @State private var testing = false
    @State private var error: String?
    @State private var scanner = NetworkScanner()
    @State private var confirmDelete = false
    /// The client certificate as changed here; saved with the server.
    @State private var certificate: CertificateChange = .keep
    @State private var importingCertificate = false
    /// While a picked certificate file is read; one in a cloud folder may download first.
    @State private var readingCertificate = false
    @State private var certificateFile: Data?
    @State private var certificatePassword = ""
    @State private var askCertificatePassword = false
    @State private var confirmRemoveCertificate = false
    /// Extra headers for a proxy in front of Frigate (`ProxyHeaders`), as changed here; saved with the server.
    @State private var headers: [ProxyHeader] = []
    @State private var showHeaderValues = false
    @FocusState private var headerFocus: String?
    /// Fingerprints of the server certificates trusted here (`ServerTrust`); saved with the server.
    @State private var trusted: Set<String> = []
    /// A certificate the system does not trust, waiting for the user to trust it or not.
    @State private var askTrust: ServerTrust.Certificate?
    /// The last test's outcome per address, when there are two.
    @State private var results: [Field: AddressResult] = [:]
    /// One address worked and the other did not: the next press saves anyway.
    @State private var saveAnyway = false
    /// OAuth / SSO state as changed here; saved with the server.
    @State private var oauthChange: OAuthChange = .keep
    /// Discovered OIDC configuration from the server (RFC 9728), before or during sign-in.
    @State private var discoveredOAuth: OAuthConfig?
    /// Optional manual OIDC override fields, collapsed by default.
    @State private var showManualOIDC = false
    @State private var manualIssuer = ""
    @State private var manualClientId = ""
    @State private var signingIn = false
    @State private var confirmRemoveOAuth = false
    @FocusState private var focus: Field?

    enum Field { case name, url, user, password, remote, oidcIssuer, oidcClientId }

    enum SignIn: Hashable { case frigate, basic, page }

    struct LoginPage: Identifiable {
        let id = UUID()
        let address: URL
        let choice: ClientCertificate.Choice
        /// Test and save again once signed in.
        let thenSave: Bool
        /// The ways of signing in tried for this press of Test and save.
        var tried: Set<SignIn> = []
    }

    enum AddressResult: Equatable {
        case works
        case failed(String)
    }

    enum CertificateChange {
        case keep
        case set(file: Data, password: String, identity: SecIdentity)
        case remove
    }

    enum OAuthChange {
        case keep
        case set(OAuthSession)
        case remove
    }

    /// The OAuth session the server will have when saved.
    private var effectiveOAuth: OAuthSession? {
        switch oauthChange {
        case .keep: return existing.flatMap { OAuthAuth.stored(for: $0.id) }
        case .set(let session): return session
        case .remove: return nil
        }
    }

    private var hasValidOAuth: Bool {
        effectiveOAuth?.hasCredentials == true
    }

    private var hasOAuth: Bool { effectiveOAuth != nil || discoveredOAuth != nil }

    /// The certificate the server will have when saved.
    private var certificateIdentity: SecIdentity? {
        switch certificate {
        case .keep: return existing.flatMap { ClientCertificate.stored(for: $0.id) }
        case .set(_, _, let identity): return identity
        case .remove: return nil
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(title).font(.system(size: 30, weight: .bold)).kerning(-0.4)
                    Text(intro).font(.system(size: 15)).foregroundStyle(Theme.textSecondary).lineSpacing(3)
                }
                .padding(.top, isOnboarding ? 24 : 0)

                if existing == nil { discovered }

                VStack(alignment: .leading, spacing: 14) {
                    field("Name", text: $name, placeholder: L("Home NVR"), field: .name)
                    field("Server URL", text: $url, placeholder: "192.168.1.20", field: .url, keyboard: .URL)
                    resultLine(.url)
                    if signIn == .page { loginRow }
                    // With a proxy's login page too, for Frigate's own login behind it.
                    field("Username", text: $username, placeholder: L("Optional"), field: .user)
                    field("Password", text: $password, placeholder: L("Optional"), field: .password, secure: true)
                    ToggleRow(title: L("Remote address"), subtitle: L("Fallback when not on home Wi-Fi"), isOn: useRemote) { on in
                        withAnimation { useRemote = on }
                    }
                    if useRemote {
                        field("Remote URL", text: $remoteURL, placeholder: "nvr.example.com", field: .remote, keyboard: .URL)
                        resultLine(.remote)
                    }
                    // Shown once found: Test and save discovers it (RFC 9728), or it is set under Advanced.
                    if hasOAuth { ssoSection }
                    advancedRow
                    if showAdvanced {
                        certificateRow
                        headersSection
                        if !hasOAuth { ssoSection }
                    }
                }

                if let error {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(Theme.destructive)
                }

                VStack(spacing: 12) {
                    Button { Task { await testAndSave() } } label: {
                        HStack(spacing: 8) {
                            if testing { ProgressView().tint(Theme.onColor) }
                            Text(testing ? L("Testing…") : saveAnyway ? L("Save anyway") : L("Test and save"))
                        }
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Theme.onColor)
                        .frame(maxWidth: .infinity).frame(height: 52)
                        .background(Theme.accent.opacity(canSave ? 1 : 0.4), in: RoundedRectangle(cornerRadius: 14))
                    }
                    .disabled(!canSave || testing || signingIn)
                    Text("Credentials are stored in the iOS Keychain")
                        .font(.system(size: 13)).foregroundStyle(Theme.textSecondary)
                    if existing != nil {
                        Button("Remove server", role: .destructive) { confirmDelete = true }
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Theme.destructive)
                            .frame(minHeight: 44)
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 34)
            .readableWidth(560)
        }
        .scrollDismissesKeyboard(.interactively)
        .screenBackground()
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !isOnboarding {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { closePresented(dismiss) }.plainBarButton() }
            }
        }
        .alert("Remove \(existing?.name ?? L("server"))?", isPresented: $confirmDelete) {
            Button("Cancel", role: .cancel) {}
            Button("Remove", role: .destructive) {
                if let existing { model.delete(existing) }
                closePresented(dismiss)
            }
        } message: {
            Text("Only from this app: nothing changes on the server.")
        }
        .alert("Remove the client certificate?", isPresented: $confirmRemoveCertificate) {
            Button("Cancel", role: .cancel) {}
            Button("Remove", role: .destructive) { certificate = .remove }
        } message: {
            Text("It is removed when you save. The file you added it from stays where it is.")
        }
        .alert("Sign out of SSO?", isPresented: $confirmRemoveOAuth) {
            Button("Cancel", role: .cancel) {}
            Button("Sign out", role: .destructive) {
                oauthChange = .remove
                resetResults()
                if let existing {
                    if let conn = model.connections[existing.id] {
                        conn.signOutSSO()
                    } else {
                        OAuthAuth.signOut(for: existing.id)
                    }
                }
            }
        } message: {
            Text("You'll need to sign in again to connect to this server.")
        }
        .fileImporter(isPresented: $importingCertificate, allowedContentTypes: [.pkcs12]) { result in
            guard case .success(let url) = result else { return }
            readingCertificate = true
            Task { @MainActor in
                defer { readingCertificate = false }
                do {
                    certificateFile = try await ClientCertificate.readPicked(url)
                    certificatePassword = ""
                    error = nil
                    askCertificatePassword = true
                } catch {
                    self.error = ClientCertificate.ImportError.unreadable.localizedDescription
                }
            }
        }
        .textPrompt(L("Certificate password"), isPresented: $askCertificatePassword, text: $certificatePassword,
                    placeholder: L("Password"), secure: true,
                    message: L("The password that protects the certificate file."), confirm: L("Add")) {
            guard let file = certificateFile else { return }
            do {
                let identity = try ClientCertificate.identity(p12: file, password: certificatePassword)
                certificate = .set(file: file, password: certificatePassword, identity: identity)
                error = nil
            } catch ClientCertificate.ImportError.wrongPassword {
                // Keep the file and ask again, so only the password has to be typed again.
                error = ClientCertificate.ImportError.wrongPassword.localizedDescription
                certificatePassword = ""
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(400))
                    askCertificatePassword = true
                }
                return
            } catch let failure {
                error = failure.localizedDescription
            }
            certificateFile = nil
            certificatePassword = ""
        }
        .alert("Trust this certificate?", isPresented: Binding(get: { askTrust != nil }, set: { if !$0 { askTrust = nil } })) {
            Button("Cancel", role: .cancel) { askTrust = nil }
            Button("Trust") {
                if let cert = askTrust { trusted.insert(cert.fingerprint) }
                askTrust = nil
                Task { await testAndSave() }
            }
        } message: {
            if let cert = askTrust {
                Text("\(cert.name) uses a certificate that this device does not trust. Frigate makes one itself for port 8971. Trust it only if this is your server.\n\nSHA-256: \(cert.displayFingerprint)")
            }
        }
        .onChange(of: [url, remoteURL, username, password, manualIssuer, manualClientId]) { resetResults() }
        .onChange(of: url) {
            if existing == nil, case .keep = oauthChange { discoveredOAuth = nil }
        }
        .onChange(of: headers) { resetResults() }
        .onChange(of: useRemote) { resetResults() }
        .sheet(item: $loginPage) { page in
            ProxyLoginView(serverID: existing?.id ?? draftID, address: page.address, choice: page.choice) { ok in
                loginChanged += 1
                if ok { signIn = .page }
                // Kept past a restart now, also when the edit is cancelled.
                if ok, var server = existing { server.webLogin = true; ProxyLogin.save(server) }
                if ok && page.thenSave { Task { await testAndSave(tried: page.tried) } }
            }
        }
        .onAppear(perform: populate)
        .task { if existing == nil { await scanner.scan() } }
    }

    /// The hosts typed here, for the sign-in they hold.
    private var typedHosts: [String] {
        _ = loginChanged
        return [url, useRemote ? remoteURL : nil].compactMap { $0.flatMap(ServerConfig.normalizedURL)?.host?.lowercased() }
    }

    /// Folds the client certificate and headers away; open when one is set.
    private var advancedRow: some View {
        Button {
            withAnimation { showAdvanced.toggle() }
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Advanced").font(.system(size: 15, weight: .medium)).foregroundStyle(Theme.text)
                    Text("Client certificate and headers").font(.system(size: 13)).foregroundStyle(Theme.textSecondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Theme.textSecondary)
                    .rotationEffect(.degrees(showAdvanced ? 90 : 0))
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// Signed in on the login page, and a button to sign out; the proxy's login page is found by
    /// Test and save, which opens it.
    @ViewBuilder
    private var loginRow: some View {
        let signedIn = !ProxyLogin.cookies(hosts: typedHosts).isEmpty
        HStack(spacing: 12) {
            if signedIn {
                Label("Signed in", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Theme.online)
            } else {
                Text("Not signed in").font(.system(size: 15, weight: .medium)).foregroundStyle(Theme.textSecondary)
            }
            Spacer()
            Button(signedIn ? L("Sign out") : L("Sign in")) {
                if signedIn {
                    Task {
                        for cookie in ProxyLogin.cookies(hosts: typedHosts) { HTTPCookieStorage.shared.deleteCookie(cookie) }
                        if let existing { await ProxyLogin.signOut(existing) }
                        await ProxyLogin.clearStore(draftID)
                        loginChanged += 1
                        // Test and save finds out again how to sign in.
                        signIn = .frigate
                    }
                } else if let address = loginAddress {
                    loginPage = LoginPage(address: address, choice: makeChoice(for: [address]), thenSave: false)
                }
            }
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(Theme.accent)
            .disabled(!signedIn && loginAddress == nil)
        }
        .frame(minHeight: 44)
    }

    /// The address whose login page opens: the remote one, which is the one behind a proxy as a rule.
    private var loginAddress: URL? {
        let remote = useRemote ? ServerConfig.normalizedURL(remoteURL) : nil
        return remote ?? ServerConfig.normalizedURL(url)
    }


    private var title: String {
        if isOnboarding { return L("Connect to Frigate") }
        return existing == nil ? L("Add server") : L("Edit server")
    }

    private var intro: String {
        if isOnboarding { return L("Enter the address of your Frigate NVR. Use the authenticated port (8971) when connecting from outside its network.") }
        if existing != nil { return L("Change how the app connects to this server. Use the authenticated port (8971) when connecting from outside its network.") }
        return L("Add another Frigate server. Use the authenticated port (8971) when connecting from outside its network.")
    }

    private var canSave: Bool { ServerConfig.normalizedURL(url) != nil }

    /// A certificate for a proxy in front of Frigate that asks for one (mutual TLS).
    private var certificateRow: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Client certificate").font(.system(size: 15, weight: .medium)).foregroundStyle(Theme.text)
                Text(certificateIdentity.map(ClientCertificate.name) ?? L("For a proxy that asks for one"))
                    .font(.system(size: 13)).foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
            }
            Spacer()
            if readingCertificate {
                ProgressView()
            } else if certificateIdentity == nil {
                Button("Add") { importingCertificate = true }
                    .font(.system(size: 15, weight: .semibold))
            } else {
                Button("Remove", role: .destructive) { confirmRemoveCertificate = true }
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Theme.destructive)
            }
        }
        .frame(minHeight: 44)
    }

    /// OIDC / OAuth 2.0 single sign-on: auto-discovered via RFC 9728 on Test and save, with an
    /// optional manual override tucked away behind the Manual button.
    private var ssoSection: some View {
        let session = effectiveOAuth
        let signedIn = session?.hasCredentials == true
        let expired = session != nil && !signedIn
        let host = session?.config.issuerHost ?? discoveredOAuth?.issuerHost
        let hasManualIssuer = !manualIssuer.trimmingCharacters(in: .whitespaces).isEmpty
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Single sign-on").font(.system(size: 15, weight: .medium)).foregroundStyle(Theme.text)
                    Group {
                        if signedIn, let host {
                            Text(L("Signed in via \(host)")).foregroundStyle(Theme.online)
                        } else if expired, let host {
                            Text(L("Sign-in expired · \(host)")).foregroundStyle(Theme.warning)
                        } else if let host {
                            Text(L("Found \(host)")).foregroundStyle(Theme.textSecondary)
                        } else {
                            Text("Auto-discovered from the server").foregroundStyle(Theme.textSecondary)
                        }
                    }
                    .font(.system(size: 13))
                    .lineLimit(1)
                }
                Spacer()
                if signingIn {
                    ProgressView()
                } else if signedIn {
                    Button("Sign out", role: .destructive) { confirmRemoveOAuth = true }
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Theme.destructive)
                        .lineLimit(1).fixedSize()
                } else if expired || discoveredOAuth != nil {
                    Button(expired ? L("Sign in again") : L("Sign in")) { Task { await signInWithSSO() } }
                        .font(.system(size: 15, weight: .semibold))
                        .disabled(testing)
                        .lineLimit(1).fixedSize()
                } else {
                    Button(showManualOIDC ? L("Hide") : L("Manual")) { withAnimation { showManualOIDC.toggle() } }
                        .font(.system(size: 15, weight: .semibold))
                        .lineLimit(1).fixedSize()
                }
            }
            .frame(minHeight: 44)
            if showManualOIDC && !signedIn {
                field("OIDC issuer URL", text: $manualIssuer, placeholder: "https://auth.example.com/application/o/frigate/", field: .oidcIssuer, keyboard: .URL)
                field("Client ID", text: $manualClientId, placeholder: OAuthAuth.defaultClientId, field: .oidcClientId)
                if hasManualIssuer {
                    Button { Task { await signInWithSSO() } } label: {
                        HStack(spacing: 8) {
                            if signingIn { ProgressView().controlSize(.small) }
                            Text(signingIn ? L("Signing in…") : L("Sign in with SSO")).lineLimit(1)
                        }
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                        .frame(maxWidth: .infinity).frame(height: 44)
                        .background(Theme.card, in: RoundedRectangle(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.accent.opacity(0.6), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .disabled(signingIn || testing)
                }
            }
        }
    }

    /// The certificate, trusted certificates, headers and OAuth token chosen here, for a test of `urls`.
    private func makeChoice(for urls: [URL]) -> ClientCertificate.Choice {
        let sent = ProxyHeaders.with(ProxyHeaders.dictionary(headers), basic: basicAuth, user: username, password: password)
        let token: String?, overrides: Bool
        switch oauthChange {
        case .set(let session): (token, overrides) = (session.accessToken, true)
        case .remove: (token, overrides) = (nil, true)
        // A new server has no saved token to fall back on.
        case .keep: (token, overrides) = (nil, existing == nil)
        }
        return ClientCertificate.Choice(certificateIdentity, trusted: trusted, headers: sent,
                                        oauthToken: token, overridesOAuth: overrides, for: urls)
    }

    private func signInWithSSO() async {
        focus = nil
        error = nil
        signingIn = true
        defer { signingIn = false }
        let guesses = ServerAddress.candidates(url)
        let remoteGuesses = (useRemote && !remoteURL.trimmingCharacters(in: .whitespaces).isEmpty) ? ServerAddress.candidates(remoteURL) : []
        let choice = makeChoice(for: guesses + remoteGuesses)
        do {
            let config: OAuthConfig
            let trimmedIssuer = manualIssuer.trimmingCharacters(in: .whitespacesAndNewlines)
            if showManualOIDC && !trimmedIssuer.isEmpty {
                config = try await OAuthAuth.discoverOIDC(issuer: trimmedIssuer, clientId: manualClientId, certificate: choice)
            } else if let known = discoveredOAuth ?? effectiveOAuth?.config {
                config = known
            } else if let candidate = guesses.first, let auto = await OAuthAuth.discover(for: candidate, certificate: choice) {
                config = auto
            } else {
                throw OAuthError.discoveryFailed(nil)
            }
            let session = try await OAuthAuth.authorize(config: config, certificate: choice)
            discoveredOAuth = config
            showManualOIDC = false
            resetResults()
            if let existing {
                OAuthAuth.save(session, for: existing.id)
                oauthChange = .keep
                if let conn = model.connections[existing.id] {
                    Task { await conn.connect() }
                }
            } else {
                oauthChange = .set(session)
            }
        } catch OAuthError.cancelled {
            // Dismissed by the user: leave the form ready to retry without showing an error.
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    /// Extra headers for a proxy or tunnel in front of Frigate that lets requests through only
    /// with them (Pangolin's header authentication, Cloudflare Access service tokens).
    private var headersSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Headers").font(.system(size: 15, weight: .medium)).foregroundStyle(Theme.text)
                    Text(headers.isEmpty ? L("For a proxy or tunnel that asks for them") : L("Sent with every request to this server"))
                        .font(.system(size: 13)).foregroundStyle(Theme.textSecondary)
                }
                Spacer()
                Button("Add") {
                    let header = ProxyHeader(name: "", value: "")
                    headers.append(header)
                    DispatchQueue.main.async { headerFocus = header.id.uuidString + ".name" }
                }
                .font(.system(size: 15, weight: .semibold))
            }
            .frame(minHeight: 44)
            ForEach($headers) { $header in
                HStack(alignment: .center, spacing: 8) {
                    VStack(spacing: 8) {
                        headerField(text: $header.name, placeholder: L("Name, e.g. Authorization"),
                                    key: header.id.uuidString + ".name", label: L("Header name"))
                        headerField(text: $header.value, placeholder: L("Value"),
                                    key: header.id.uuidString + ".value", label: L("Header value"), secret: true)
                    }
                    Button {
                        withAnimation { headers.removeAll { $0.id == header.id } }
                    } label: {
                        Image(systemName: "minus.circle.fill")
                            .font(.system(size: 22))
                            .foregroundStyle(Theme.destructive)
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Remove header")
                }
            }
        }
    }

    private func headerField(text: Binding<String>, placeholder: String, key: String, label: String, secret: Bool = false) -> some View {
        HStack(spacing: 8) {
            Group {
                if secret && !showHeaderValues {
                    SecureField("", text: text, prompt: Text(placeholder).foregroundStyle(Color(hex: 0x7C8591)))
                } else {
                    TextField("", text: text, prompt: Text(placeholder).foregroundStyle(Color(hex: 0x7C8591)))
                }
            }
            .focused($headerFocus, equals: key)
            if secret {
                Button {
                    showHeaderValues.toggle()
                    DispatchQueue.main.async { headerFocus = key }
                } label: {
                    Image(systemName: showHeaderValues ? "eye.slash" : "eye")
                        .font(.system(size: 16))
                        .foregroundStyle(Theme.textSecondary)
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(showHeaderValues ? "Hide values" : "Show values")
            }
        }
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .font(.system(size: 16))
        .padding(.horizontal, 14)
        .frame(height: 48)
        .contentShape(Rectangle())
        .onTapGesture { headerFocus = key }
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(headerFocus == key ? Theme.accent : Theme.controlBorder, lineWidth: 1))
        .accessibilityLabel(label)
    }

    /// What is wrong with the headers, if anything.
    private var headersProblem: String? {
        for header in headers {
            let name = header.name.trimmingCharacters(in: .whitespaces)
            if name.isEmpty {
                if !header.value.trimmingCharacters(in: .whitespaces).isEmpty { return L("Every header needs a name.") }
                continue
            }
            if !ProxyHeaders.isValidName(name) { return L("“\(name)” can't be used as a header name.") }
            if !ProxyHeaders.isValidValue(header.value) { return L("A header value can't contain a line break.") }
        }
        return nil
    }

    @ViewBuilder
    private var discovered: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("FOUND ON YOUR NETWORK").font(.system(size: 12, weight: .semibold)).kerning(0.4)
                    .foregroundStyle(Theme.textSecondary)
                if scanner.scanning { ProgressView().scaleEffect(0.7) }
                Spacer()
                if !scanner.scanning {
                    Button("Scan again") { Task { await scanner.scan() } }.font(.system(size: 13, weight: .medium))
                }
            }
            let known = Set(model.servers.compactMap { ServerConfig.normalizedURL($0.url)?.host })
            let found = scanner.found.filter { !known.contains($0.url.host ?? "") }
            if found.isEmpty {
                Text(scanner.scanning ? L("Looking for Frigate servers…") : L("No new servers found. Enter the address below."))
                    .font(.system(size: 13)).foregroundStyle(Theme.textSecondary)
                    .padding(.vertical, 6)
            }
            ForEach(found) { server in
                let selected = ServerConfig.normalizedURL(url) == server.url
                Button {
                    url = server.url.absoluteString
                    if name.isEmpty { name = "Frigate" }
                } label: {
                    HStack(spacing: 12) {
                        StatusDot(color: Theme.online, size: 8)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(server.url.host ?? "").font(.system(size: 15, weight: .semibold))
                            Text("\(ServerConfig.displayAddress(server.url.absoluteString)) · \(FrigateFormat.shortVersion(server.version))")
                                .font(.system(size: 13)).foregroundStyle(Theme.textSecondary)
                        }
                        Spacer()
                        if selected {
                            Image(systemName: "checkmark").font(.system(size: 17, weight: .bold)).foregroundStyle(Theme.accent)
                        }
                    }
                    .padding(14)
                    .card(border: selected ? Theme.accent : Theme.cardBorder, radius: 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func field(_ label: LocalizedStringKey, text: Binding<String>, placeholder: String, field: Field,
                       keyboard: UIKeyboardType = .default, secure: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.textTertiary)
            Group {
                if secure {
                    HStack(spacing: 8) {
                        Group {
                            if showPassword {
                                TextField("", text: text, prompt: Text(placeholder).foregroundStyle(Color(hex: 0x7C8591)))
                            } else {
                                SecureField("", text: text, prompt: Text(placeholder).foregroundStyle(Color(hex: 0x7C8591)))
                            }
                        }
                        .focused($focus, equals: field)
                        Button {
                            showPassword.toggle()
                            // The field is swapped for another view; focus it once that exists.
                            DispatchQueue.main.async { focus = field }
                        } label: {
                            Image(systemName: showPassword ? "eye.slash" : "eye")
                                .font(.system(size: 16))
                                .foregroundStyle(Theme.textSecondary)
                                .frame(width: 32, height: 32)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(showPassword ? "Hide password" : "Show password")
                    }
                } else {
                    TextField("", text: text, prompt: Text(placeholder).foregroundStyle(Color(hex: 0x7C8591)))
                        .keyboardType(keyboard)
                }
            }
            .textInputAutocapitalization(field == .name ? .words : .never)
            .autocorrectionDisabled()
            .focused($focus, equals: field)
            .font(.system(size: 16))
            .padding(.horizontal, 14)
            .frame(height: 48)
            .contentShape(Rectangle())
            .onTapGesture { focus = field }
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(focus == field ? Theme.accent : Theme.controlBorder, lineWidth: 1))
            .accessibilityLabel(label)
        }
    }

    /// Whether an address worked in the last test, under its field. Only with a remote address too.
    @ViewBuilder
    private func resultLine(_ field: Field) -> some View {
        switch results[field] {
        case .works:
            Label("Works", systemImage: "checkmark.circle.fill")
                .font(.system(size: 13)).foregroundStyle(Theme.online)
        case .failed(let message):
            Label(message, systemImage: "xmark.circle.fill")
                .font(.system(size: 13)).foregroundStyle(Theme.destructive)
        case nil:
            EmptyView()
        }
    }

    private func resetResults() {
        results = [:]
        saveAnyway = false
    }

    private func populate() {
        guard let s = existing, url.isEmpty else { return }
        trusted = Set(s.trustedCertificates ?? [])
        name = s.name
        url = s.url
        username = s.username ?? ""
        signIn = s.webLogin == true ? .page : s.basicAuth == true ? .basic : .frigate
        showAdvanced = certificateIdentity != nil || !ProxyHeaders.stored(for: s.id).isEmpty
        password = s.password ?? ""
        remoteURL = s.remoteURL ?? ""
        useRemote = !(s.remoteURL ?? "").isEmpty
        headers = ProxyHeaders.stored(for: s.id)
        if let savedOAuth = OAuthAuth.stored(for: s.id) {
            discoveredOAuth = savedOAuth.config
            manualIssuer = savedOAuth.issuer
            manualClientId = savedOAuth.clientId
        }
    }

    /// Tries the addresses (and the remote ones) at once.
    private func reach(_ guesses: [URL], _ remoteGuesses: [URL], timeout: TimeInterval,
                       certificate: ClientCertificate.Choice) async -> (ServerAddress.Reach, ServerAddress.Reach) {
        async let local = ServerAddress.firstReachable(guesses, timeout: timeout, certificate: certificate)
        async let remote = remoteGuesses.isEmpty ? ServerAddress.Reach()
            : ServerAddress.firstReachable(remoteGuesses, timeout: timeout, certificate: certificate)
        return await (local, remote)
    }

    private func testAndSave(tried: Set<SignIn> = []) async {
        // The login page counts as tried once it opened in this press, not because it was in use.
        var tried = tried
        if signIn != .page { tried.insert(signIn) }
        focus = nil
        error = nil
        let guesses = ServerAddress.candidates(url)
        guard !guesses.isEmpty else { error = FrigateError.invalidURL.localizedDescription; return }
        if let problem = headersProblem { error = problem; return }
        testing = true
        defer { testing = false }
        // Without http(s) or a port, try the usual ones (at most a few seconds, all at once) and
        // keep the first that answers like Frigate. A full address is used as typed.
        let wantsRemote = useRemote && !remoteURL.trimmingCharacters(in: .whitespaces).isEmpty
        let remoteGuesses = wantsRemote ? ServerAddress.candidates(remoteURL) : []
        if wantsRemote && remoteGuesses.isEmpty { error = FrigateError.invalidURL.localizedDescription; return }
        // The test uses the certificates, headers and OAuth token chosen here, before anything is saved.
        var choice = makeChoice(for: guesses + remoteGuesses)
        // If manual OIDC override was entered and we haven't signed in yet, sign in before probing.
        let trimmedManualIssuer = manualIssuer.trimmingCharacters(in: .whitespacesAndNewlines)
        if showManualOIDC && !trimmedManualIssuer.isEmpty && !hasValidOAuth {
            do {
                let manualConfig = try await OAuthAuth.discoverOIDC(issuer: trimmedManualIssuer, clientId: manualClientId, certificate: choice)
                discoveredOAuth = manualConfig
                let session = try await OAuthAuth.authorize(config: manualConfig, certificate: choice)
                oauthChange = .set(session)
                showManualOIDC = false
                choice = makeChoice(for: guesses + remoteGuesses)
            } catch OAuthError.cancelled {
                return
            } catch {
                self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                return
            }
        }
        var (localReach, remoteReach) = await reach(guesses, remoteGuesses, timeout: 4, certificate: choice)
        // Nothing replied at all (each try timed out): often a slow or new connection, such as the
        // first request on mobile data. Once more with longer to answer.
        if localReach.url == nil, remoteReach.url == nil, localReach.noReply, remoteGuesses.isEmpty || remoteReach.noReply,
           NetworkStatus.shared.isOnline {
            (localReach, remoteReach) = await reach(guesses, remoteGuesses, timeout: 12, certificate: choice)
        }
        // An address that answered with a certificate this device does not trust (Frigate's own on
        // port 8971): ask, and test again once it is trusted.
        for reach in [localReach, remoteReach] where reach.url == nil {
            if let untrusted = reach.untrusted, !trusted.contains(untrusted.certificate.fingerprint) {
                askTrust = untrusted.certificate
                return
            }
        }
        let found = localReach.url, remoteFound = remoteReach.url
        let base = found ?? guesses[0]
        let remoteBase = remoteFound ?? remoteGuesses.first
        // Nothing answered: say so now instead of waiting for a login to time out as well.
        if found == nil && remoteFound == nil {
            results = [:]
            if !NetworkStatus.shared.isOnline {
                error = L("No network connection. Connect to Wi-Fi or mobile data and try again.")
                return
            }
            if localReach.noReply && (remoteGuesses.isEmpty || remoteReach.noReply) {
                error = L("The server didn't answer in time. Check your connection, or the address and port, and try again.")
                return
            }
            let typed = ServerAddress.parse(url)
            let host = typed.map { p in p.host + (p.port.map { ":\($0)" } ?? "") } ?? url
            error = typed?.port == nil
                ? L("No Frigate server answered at \(host). Check the address, or add the port (for example :8971).")
                : L("No Frigate server answered at \(host). Check the address and port.")
            return
        }
        // RFC 9728 auto-discovered SSO (or expired manual OIDC): seamlessly sign in if needed.
        if let oauthConfig = localReach.oauth ?? remoteReach.oauth ?? (hasValidOAuth ? nil : effectiveOAuth?.config) {
            discoveredOAuth = oauthConfig
            if !hasValidOAuth {
                do {
                    let session = try await OAuthAuth.authorize(config: oauthConfig, certificate: choice)
                    oauthChange = .set(session)
                    choice = makeChoice(for: guesses + remoteGuesses)
                } catch OAuthError.cancelled {
                    return
                } catch {
                    self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    return
                }
            }
        }
        var server = existing ?? ServerConfig(id: draftID, name: "", url: "")
        server.name = name.trimmingCharacters(in: .whitespaces).isEmpty ? (base.host ?? "Frigate") : name.trimmingCharacters(in: .whitespaces)
        server.url = base.absoluteString
        server.username = username.isEmpty ? nil : username
        server.basicAuth = basicAuth ? true : nil
        server.webLogin = signIn == .page ? true : nil
        server.remoteURL = remoteBase?.absoluteString
        server.trustedCertificates = trusted.isEmpty ? nil : trusted.sorted()

        // Each address that answered logs in on its own, so a remote address that does not work is
        // found now and not when away from home.
        let tested = server
        async let localLogin = login(at: found, server: tested, choice: choice)
        async let remoteLogin = login(at: remoteFound, server: tested, choice: choice)
        let localFailure = await localLogin, remoteFailure = await remoteLogin
        // How to sign in follows from the answer: a proxy's login page opens here, and a proxy's
        // Basic sign-in or Frigate's own takes the username and password. Test again with that.
        let failures = [(remoteFailure, remoteFound), (localFailure, found)].compactMap { f, a in (f as? FrigateError).map { ($0, a) } }
        if let (_, address) = failures.first(where: { ServerConnection.isProxyLogin($0.0) }), let address, !tried.contains(.page) {
            loginPage = LoginPage(address: address, choice: choice, thenSave: true, tried: tried.union([.page]))
            return
        }
        let wants: SignIn? = failures.contains { if case .proxyBasic = $0.0 { true } else { false } } ? .basic
            : failures.contains { if case .unauthorized = $0.0 { true } else { false } } && signIn == .basic ? .frigate : nil
        if let wants, !tried.contains(wants), !username.isEmpty {
            signIn = wants
            return await testAndSave(tried: tried)
        }
        if failures.contains(where: { if case .proxyBasic = $0.0 { true } else { false } }) && username.isEmpty {
            results = [:]
            error = L("The proxy in front of Frigate asks for a username and password. Enter them and try again.")
            return
        }
        let localError = localFailure.map(Self.message), remoteError = remoteFailure.map(Self.message)
        let localWorks = found != nil && localError == nil
        let remoteWorks = remoteFound != nil && remoteError == nil
        guard localWorks || remoteWorks else {
            results = [:]
            error = localError ?? remoteError ?? L("Could not reach the server.")
            return
        }
        if wantsRemote {
            let unanswered = L("No Frigate server answered here.")
            results = [.url: localWorks ? .works : .failed(localError ?? (localReach.noReply ? L("Didn't answer in time.") : unanswered)),
                       .remote: remoteWorks ? .works : .failed(remoteError ?? (remoteReach.noReply ? L("Didn't answer in time.") : unanswered))]
            // One works and the other does not: say which, and save only when pressed again.
            if !(localWorks && remoteWorks) && !saveAnyway {
                saveAnyway = true
                return
            }
        }
        // Show what was found, for the onboarding screen that stays open.
        url = base.absoluteString
        if let remoteBase { remoteURL = remoteBase.absoluteString }
        // Before saving the server, which picks up its certificate.
        switch certificate {
        case .keep: break
        case .set(let file, let pass, let identity):
            do { try ClientCertificate.save(p12: file, password: pass, identity: identity, for: server.id) } catch {
                self.error = error.localizedDescription
                return
            }
        case .remove: ClientCertificate.remove(for: server.id)
        }
        certificate = .keep
        ProxyHeaders.save(headers, for: server.id)
        if signIn == .page { ProxyLogin.save(server) }
        else if existing?.webLogin == true, let existing { Task { await ProxyLogin.signOut(existing) } }
        switch oauthChange {
        case .keep: break
        case .set(let session): OAuthAuth.save(session, for: server.id)
        case .remove: OAuthAuth.remove(for: server.id)
        }
        oauthChange = .keep
        model.save(server, password: password.isEmpty ? nil : password)
        // The notification extension fetches thumbnails with the server's headers too.
        Task { await PushManager.shared.sync(model) }
        if !isOnboarding { closePresented(dismiss) }
    }

    /// Logs in at one address; nil when that worked, else what went wrong.
    private func login(at address: URL?, server: ServerConfig, choice: ClientCertificate.Choice) async -> Error? {
        guard let address else { return nil }
        let client = FrigateClient(baseURL: address, certificate: choice)
        defer { client.session.finishTasksAndInvalidate() }
        do {
            _ = try await ServerConnection.authenticate(client: client, server: server, password: password)
            return nil
        } catch {
            return error
        }
    }

    private static func message(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}

/// Finds Frigate servers on the local /24 network by probing /api/version.
@Observable @MainActor
final class NetworkScanner {
    struct Found: Identifiable, Hashable {
        let url: URL
        let version: String
        var id: String { url.absoluteString }
    }

    var found: [Found] = []
    var scanning = false

    func scan() async {
        guard !scanning else { return }
        scanning = true
        defer { scanning = false }
        // Port 8971 serves https by default, with a certificate Frigate makes itself.
        let ports = ["http://%@:8971", "https://%@:8971", "http://%@:5000"]
        var candidates: [URL] = ["frigate.local", "frigate"].flatMap { host in ports.compactMap { URL(string: String(format: $0, host)) } }
        for prefix in Self.localPrefixes() {
            for i in 1...254 {
                for p in ports { candidates.append(URL(string: String(format: p, "\(prefix).\(i)"))!) }
            }
        }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 1.5
        config.timeoutIntervalForResource = 2
        // Only to see that Frigate answers: whether to trust its certificate is asked on connecting.
        let session = URLSession(configuration: config, delegate: AnyCertificate(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var results: [Found] = []
        await withTaskGroup(of: Found?.self) { group in
            var iterator = candidates.makeIterator()
            func addNext() -> Bool {
                guard let url = iterator.next() else { return false }
                group.addTask { await Self.probe(url, session: session) }
                return true
            }
            for _ in 0..<64 { if !addNext() { break } }
            while let result = await group.next() {
                if let result, !results.contains(where: { $0.url.host == result.url.host && $0.url.port == result.url.port }) {
                    results.append(result)
                    found = Self.dedupe(results)
                }
                _ = addNext()
            }
        }
        found = Self.dedupe(results)
    }

    /// Prefer port 8971 when a host answers on both.
    private static func dedupe(_ list: [Found]) -> [Found] {
        var byHost: [String: Found] = [:]
        for f in list {
            let host = f.url.host ?? ""
            if let existing = byHost[host], existing.url.port == 8971 { continue }
            byHost[host] = f
        }
        return byHost.values.sorted { $0.url.absoluteString < $1.url.absoluteString }
    }

    nonisolated private static func probe(_ url: URL, session: URLSession) async -> Found? {
        guard let (data, response) = try? await session.data(from: url.appendingPathComponent("api/version")),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              text.first?.isNumber == true, text.count < 40, text.contains(".") else { return nil }
        return Found(url: url, version: text)
    }

    /// First three octets of each private IPv4 interface address.
    nonisolated static func localPrefixes() -> [String] {
        var prefixes: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let addr = ptr.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: ptr.pointee.ifa_name)
            guard !["lo", "utun", "bridge", "pdp", "awdl", "llw", "anpi"].contains(where: { name.hasPrefix($0) }) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            let ip = String(cString: host)
            let parts = ip.split(separator: ".")
            guard parts.count == 4, ip.hasPrefix("192.168.") || ip.hasPrefix("10.") || isPrivate172(parts) else { continue }
            let prefix = parts.prefix(3).joined(separator: ".")
            if !prefixes.contains(prefix) { prefixes.append(prefix) }
        }
        return prefixes
    }

    nonisolated private static func isPrivate172(_ parts: [Substring]) -> Bool {
        guard parts[0] == "172", let second = Int(parts[1]) else { return false }
        return (16...31).contains(second)
    }
}

/// Accepts any server certificate. Only for finding servers on the network (their version);
/// connecting asks before trusting a certificate (`ServerTrust`).
private final class AnyCertificate: NSObject, URLSessionDelegate {
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}
