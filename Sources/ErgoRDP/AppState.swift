import AppKit
import SwiftUI
import ErgoRDPCore
import ErgoRDPSession

/// One remote desktop session, shown against its server in the tree.
struct SessionInfo {
    enum State: Equatable {
        case connecting
        case connected
        case ended(String)
        case failed(String)
    }

    var title: String
    var accountKey: String?
    var state: State
    /// Identifies this attempt, so a late report from an earlier one is ignored. For a session in
    /// a separate window it is FreeRDP's process ID; for an embedded session, a negative counter.
    var pid: Int32
    /// Shown inside ErgoRDP's window rather than in FreeRDP's own.
    var isEmbedded = false
    var log: [String] = []
    var partialLine = ""
    var authFailure: String?
    var lastError: String?
    var lastLineWasError = false
    /// Set when the user asked for the disconnect, so it is not reported as a failure.
    var disconnectRequested = false
    /// FreeRDP is asking, in its own window, whether to trust a server's new certificate.
    var certificateQuestion = false

    var isLive: Bool { state == .connecting || state == .connected }
}

/// A request for the password of one account, optionally followed by connecting to servers.
struct PasswordPrompt: Identifiable {
    let id = UUID()
    let logon: ResolvedLogon
    let servers: [RDGNode]
    let reason: String?
}

struct AlertInfo: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

@MainActor
final class AppState: ObservableObject {
    static let shared = AppState()

    @Published private(set) var files: [RDGNode] = []
    @Published var selection: UUID?
    @Published var expanded: Set<UUID> = []
    @Published var searchText = ""
    @Published private(set) var sessions: [UUID: SessionInfo] = [:]
    @Published var prompt: PasswordPrompt?
    @Published var alert: AlertInfo?
    /// The create or edit sheet currently showing.
    @Published var editor: EditorRequest?
    /// Bumped when the tree's contents change, so views that show it redraw.
    @Published private(set) var treeRevision = 0
    /// Bumped whenever a saved password changes, so views re-check what is saved.
    @Published private(set) var credentialsRevision = 0

    private var nodesByID: [UUID: RDGNode] = [:]
    private var promptQueue: [PasswordPrompt] = []
    private var processes: [UUID: Process] = [:]
    /// Sessions shown inside ErgoRDP's window, by server.
    private var embedded: [UUID: (remote: RemoteSession, view: SessionView)] = [:]
    private var nextEmbeddedToken: Int32 = -1
    /// Size of the area sessions are shown in, in points, as last laid out.
    var sessionAreaSize = CGSize(width: 1000, height: 640)
    private var clipboardTimer: Timer?
    private var clipboardChangeCount = NSPasteboard.general.changeCount
    /// The pasteboard change that put a session's files on it, so they are not offered back.
    private var remoteFilesChangeCount = -1
    /// Holds sessions back until an account's password is known to work. See `SignInGate`.
    private var gate = SignInGate<UUID>()
    /// Passwords the user chose not to save; kept until the app quits.
    private let unsavedPasswords = MemoryPasswordStore()
    private let keychain = KeychainStore()
    /// Passwords already read from the Keychain since launch, so macOS is asked at most once per account.
    private let readPasswords = MemoryPasswordStore()

    /// How long FreeRDP may spend opening the network connection, in milliseconds.
    private static let connectTimeout = 10_000
    /// FreeRDP logs a line when a session is established. Should a future version stop doing so,
    /// a session still running this long with no refusal logged counts as established. A refused
    /// sign-in ends within seconds, well inside this.
    private static let establishedFallback: TimeInterval = 45

    private init() {
        loadLibrary()
        // When ErgoRDP's window stops being the one receiving keys, let go of any modifier keys
        // held down in a session, so none is left stuck on the remote machine.
        for name in [NSWindow.didResignKeyNotification, NSApplication.didResignActiveNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                Task { @MainActor in AppState.shared.embedded.values.forEach { $0.view.windowLostKeyboard() } }
            }
        }
    }

    // MARK: - Library

    /// Imported files are copied here, so the app never depends on where the original lives.
    var libraryURL: URL {
        // Development and tests can point the app at a different folder.
        if let override = ProcessInfo.processInfo.environment["ERGORDP_LIBRARY"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ErgoRDP/Files", isDirectory: true)
    }

    private func loadLibrary() {
        let urls = (try? FileManager.default.contentsOfDirectory(at: libraryURL, includingPropertiesForKeys: nil)) ?? []
        var failures: [String] = []
        for url in urls.filter({ $0.pathExtension.lowercased() == "rdg" }).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            do {
                install(try RDGParser.parse(contentsOf: url))
            } catch {
                failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        if !failures.isEmpty {
            alert = AlertInfo(title: "Some files could not be read", message: failures.joined(separator: "\n"))
        }
    }

    /// Adds a parsed file to the tree, replacing an earlier copy of the same file.
    private func install(_ file: RDGNode) {
        if let index = files.firstIndex(where: { $0.sourceURL?.lastPathComponent == file.sourceURL?.lastPathComponent }) {
            for node in files[index].allNodes {
                nodesByID[node.id] = nil
                expanded.remove(node.id)
            }
            files[index] = file
        } else {
            files.append(file)
        }
        for node in file.allNodes {
            nodesByID[node.id] = node
            if node.kind != .server, node.expanded { expanded.insert(node.id) }
        }
    }

    // Used by the editing code in Editing.swift.

    func treeChanged() {
        treeRevision += 1
    }

    func add(file: RDGNode) {
        install(file)
    }

    func register(_ node: RDGNode) {
        nodesByID[node.id] = node
    }

    func unregister(_ node: RDGNode) {
        nodesByID[node.id] = nil
        expanded.remove(node.id)
        sessions[node.id] = nil
    }

    func chooseFilesToImport() {
        let panel = NSOpenPanel()
        panel.title = "Import RDCMan File"
        panel.prompt = "Import"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.rdg]
        if panel.runModal() == .OK { importFiles(panel.urls) }
    }

    func importFiles(_ urls: [URL]) {
        var failures: [String] = []
        for url in urls {
            let name = url.lastPathComponent
            do {
                if let existing = files.first(where: { $0.sourceURL?.lastPathComponent == name }),
                   existing.servers.contains(where: { sessions[$0.id]?.isLive == true }) {
                    failures.append("\(name): disconnect its sessions before importing it again.")
                    continue
                }
                // Check the file is readable as .rdg before keeping a copy.
                let data = try Data(contentsOf: url)
                _ = try RDGParser.parse(data: data)
                try FileManager.default.createDirectory(at: libraryURL, withIntermediateDirectories: true)
                let destination = libraryURL.appendingPathComponent(name)
                try data.write(to: destination, options: .atomic)
                let file = try RDGParser.parse(contentsOf: destination)
                install(file)
                selection = file.id
            } catch {
                failures.append("\(name): \(error.localizedDescription)")
            }
        }
        if !failures.isEmpty {
            alert = AlertInfo(title: "Import failed", message: failures.joined(separator: "\n"))
        }
    }

    func remove(file: RDGNode) {
        guard file.kind == .file, let url = file.sourceURL else { return }
        if file.servers.contains(where: { sessions[$0.id]?.isLive == true }) {
            alert = AlertInfo(title: "Sessions are still open", message: "Disconnect the sessions in “\(file.title)” before removing it.")
            return
        }
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        } catch {
            alert = AlertInfo(title: "Could not remove “\(file.title)”", message: error.localizedDescription)
            return
        }
        for node in file.allNodes {
            nodesByID[node.id] = nil
            expanded.remove(node.id)
            sessions[node.id] = nil
        }
        files.removeAll { $0 === file }
        if let selection, nodesByID[selection] == nil { self.selection = nil }
    }

    // MARK: - Tree

    func node(_ id: UUID?) -> RDGNode? {
        id.flatMap { nodesByID[$0] }
    }

    var selectedNode: RDGNode? { node(selection) }

    func expansion(of node: RDGNode) -> Binding<Bool> {
        Binding(
            get: { self.expanded.contains(node.id) },
            set: { isExpanded in
                if isExpanded { self.expanded.insert(node.id) } else { self.expanded.remove(node.id) }
            }
        )
    }

    var searchResults: [RDGNode] {
        let query = searchText.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return [] }
        return files.flatMap(\.servers).filter { server in
            server.title.localizedCaseInsensitiveContains(query)
                || server.name.localizedCaseInsensitiveContains(query)
                || (server.comment?.localizedCaseInsensitiveContains(query) ?? false)
        }
    }

    func liveSessionCount(in node: RDGNode) -> Int {
        node.servers.filter { sessions[$0.id]?.isLive == true }.count
    }

    // MARK: - Credentials

    /// Every distinct account the imported files use, with how many servers use it.
    var accounts: [(logon: ResolvedLogon, serverCount: Int)] {
        var order: [String] = []
        var logons: [String: ResolvedLogon] = [:]
        var counts: [String: Int] = [:]
        for server in files.flatMap(\.servers) {
            guard let logon = server.resolveLogon().logon else { continue }
            if logons[logon.accountKey] == nil {
                logons[logon.accountKey] = logon
                order.append(logon.accountKey)
            }
            counts[logon.accountKey, default: 0] += 1
        }
        return order.map { (logons[$0]!, counts[$0] ?? 0) }
    }

    func hasSavedPassword(_ logon: ResolvedLogon) -> Bool {
        keychain.contains(logon.accountKey)
    }

    private func password(for accountKey: String) -> String? {
        #if DEBUG
        // Debug builds only: lets automated runs sign in without touching the keychain.
        if let test = ProcessInfo.processInfo.environment["ERGORDP_TEST_PASSWORD"] { return test }
        #endif
        if let known = unsavedPasswords.password(for: accountKey) ?? readPasswords.password(for: accountKey) {
            return known
        }
        guard let saved = keychain.password(for: accountKey) else { return nil }
        readPasswords.setPassword(saved, for: accountKey)
        return saved
    }

    private func hasPassword(for accountKey: String) -> Bool {
        #if DEBUG
        if ProcessInfo.processInfo.environment["ERGORDP_TEST_PASSWORD"] != nil { return true }
        #endif
        return unsavedPasswords.password(for: accountKey) != nil || keychain.contains(accountKey)
    }

    /// Stores a newly entered password. A new password is unproven until a session works with it.
    func setPassword(_ password: String, for logon: ResolvedLogon, save: Bool) {
        let key = logon.accountKey
        readPasswords.deletePassword(for: key)
        if save {
            do {
                try keychain.setPassword(password, for: key)
                unsavedPasswords.deletePassword(for: key)
            } catch {
                unsavedPasswords.setPassword(password, for: key)
                alert = AlertInfo(title: "The password could not be saved", message: "\(error.localizedDescription)\nIt will be used until you quit ErgoRDP.")
            }
        } else {
            unsavedPasswords.setPassword(password, for: key)
        }
        gate.passwordChanged(account: key)
        credentialsRevision += 1
    }

    func forgetPassword(for logon: ResolvedLogon) {
        let key = logon.accountKey
        readPasswords.deletePassword(for: key)
        unsavedPasswords.deletePassword(for: key)
        do {
            try keychain.deletePassword(for: key)
        } catch {
            alert = AlertInfo(title: "The password could not be removed", message: error.localizedDescription)
        }
        gate.passwordChanged(account: key)
        credentialsRevision += 1
    }

    // MARK: - Password prompts

    private func enqueue(_ newPrompt: PasswordPrompt) {
        if prompt == nil { prompt = newPrompt } else { promptQueue.append(newPrompt) }
    }

    private func showNextPrompt() {
        prompt = promptQueue.isEmpty ? nil : promptQueue.removeFirst()
    }

    func submitPrompt(_ answered: PasswordPrompt, password: String, save: Bool) {
        setPassword(password, for: answered.logon, save: save)
        showNextPrompt()
        start(answered.servers, account: answered.logon.accountKey)
    }

    func cancelPrompt() {
        showNextPrompt()
    }

    /// Asks for an account's password again, for example after the server refused it.
    func reenterPassword(for server: RDGNode) {
        guard let logon = server.resolveLogon().logon else { return }
        enqueue(PasswordPrompt(logon: logon, servers: [server], reason: nil))
    }

    // MARK: - Connecting

    var freeRDPURL: URL? {
        var candidates: [String] = []
        if let custom = UserDefaults.standard.string(forKey: "freerdpPath"), !custom.isEmpty { candidates.append(custom) }
        candidates += ["/opt/homebrew/bin/sdl-freerdp", "/usr/local/bin/sdl-freerdp"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }

    /// Connects to servers or groups by title or address, as given to `--connect` on the command line.
    func connect(named names: [String]) {
        let all = files.flatMap(\.allNodes)
        for name in names.map({ $0.trimmingCharacters(in: .whitespaces) }) where !name.isEmpty {
            let matches = all.filter {
                $0.title.caseInsensitiveCompare(name) == .orderedSame || $0.name.caseInsensitiveCompare(name) == .orderedSame
            }
            // Prefer a single group over the servers inside it that happen to share the name.
            if let group = matches.first(where: { $0.kind != .server }) {
                connect(group)
            } else {
                matches.forEach(connect)
            }
        }
    }

    /// With ERGORDP_TRACE set, session changes are written to standard error (never passwords).
    private func trace(_ id: UUID) {
        guard ProcessInfo.processInfo.environment["ERGORDP_TRACE"] != nil, let info = sessions[id] else { return }
        FileHandle.standardError.write(Data("session \(info.title): \(info.state)\n".utf8))
    }

    /// Connects to a server, or to every server under a group or file.
    func connect(_ node: RDGNode) {
        guard !usesSeparateWindows || freeRDPURL != nil else {
            alert = AlertInfo(
                title: "FreeRDP is not installed",
                message: "Separate session windows are opened by FreeRDP's own app. Install it with:\n\nbrew install freerdp\n\nor set its location in Settings."
            )
            return
        }
        let servers = node.servers
        if node.kind == .server, sessions[node.id]?.isLive == true {
            bringToFront(node)
            return
        }
        // An embedded session appears where the server's details are, so show that server.
        if node.kind == .server, !usesSeparateWindows { selection = node.id }

        var order: [String] = []
        var groups: [String: (logon: ResolvedLogon, servers: [RDGNode])] = [:]
        for server in servers where sessions[server.id]?.isLive != true {
            guard let logon = server.resolveLogon().logon else {
                // No account set in the file: FreeRDP asks for one itself.
                launch(server, logon: nil, password: nil)
                continue
            }
            if groups[logon.accountKey] == nil {
                groups[logon.accountKey] = (logon, [])
                order.append(logon.accountKey)
            }
            groups[logon.accountKey]?.servers.append(server)
        }

        for key in order {
            guard let (logon, group) = groups[key] else { continue }
            if gate.refused.contains(key) {
                enqueue(PasswordPrompt(logon: logon, servers: group, reason: "The last sign-in with this account was refused. Enter the password again."))
            } else if password(for: key) != nil {
                start(group, account: key)
            } else if hasPassword(for: key) {
                // A password is saved but macOS did not hand it over (the Keychain request was
                // denied or dismissed). Ask for it here rather than starting without one.
                enqueue(PasswordPrompt(logon: logon, servers: group, reason: "macOS did not let ErgoRDP read the saved password for this account. Enter it again."))
            } else {
                enqueue(PasswordPrompt(logon: logon, servers: group, reason: nil))
            }
        }
    }

    /// Starts sessions for servers that share one account, as far as the sign-in gate allows.
    private func start(_ servers: [RDGNode], account: String) {
        gate.request(servers.map(\.id), account: account).forEach(launch)
    }

    private func launch(_ id: UUID) {
        guard let server = nodesByID[id] else { return }
        let logon = server.resolveLogon().logon
        launch(server, logon: logon, password: logon.flatMap { password(for: $0.accountKey) })
    }

    /// The older way of showing a session: in a window of FreeRDP's own app.
    var usesSeparateWindows: Bool {
        UserDefaults.standard.bool(forKey: "separateWindows")
    }

    private func launch(_ server: RDGNode, logon: ResolvedLogon?, password: String?) {
        if usesSeparateWindows {
            launchInSeparateWindow(server, logon: logon, password: password)
        } else {
            launchEmbedded(server, logon: logon, password: password)
        }
    }

    // MARK: - Embedded sessions

    func sessionView(for server: RDGNode) -> SessionView? {
        embedded[server.id]?.view
    }

    func sendCtrlAltDelete(to server: RDGNode) {
        embedded[server.id]?.remote.sendCtrlAltDelete()
    }

    private func launchEmbedded(_ server: RDGNode, logon: ResolvedLogon?, password: String?) {
        guard sessions[server.id]?.isLive != true else { return }
        let id = server.id
        let token = nextEmbeddedToken
        nextEmbeddedToken -= 1

        // Ask for a remote desktop of exactly the pixels it will be shown in.
        let scale = SessionView.pixelScale(for: NSApp.mainWindow)
        let size = LaunchOptions.EmbeddedSize(
            width: Int(sessionAreaSize.width * scale),
            height: Int(sessionAreaSize.height * scale),
            scalePercent: Int(scale * 100)
        )
        let options = LaunchOptions(embeddedSize: size, keyboardLayout: KeyboardLayout.current)
        var arguments = FreeRDPCommand.arguments(for: server, logon: logon, password: password, options: options)
        arguments.append("/timeout:\(Self.connectTimeout)")

        let remote = RemoteSession()
        let view = SessionView(session: remote)
        remote.onScreen = { [weak view] surface, width, height in
            view?.setSurface(surface, width: width, height: height)
        }
        remote.onPaint = { [weak view] in view?.refresh() }
        remote.onPointer = { [weak view] pointer in view?.setPointer(pointer) }
        remote.onConnected = { [weak self, weak view] in
            view?.isConnected = true
            self?.markEstablished(id, pid: token, seenInLog: true)
            self?.offerClipboard(to: id)
        }
        remote.onRemoteClipboard = { [weak self] text in self?.remoteClipboardChanged(text) }
        remote.onRemoteFiles = { [weak self] in self?.remoteFilesOffered(by: id) }
        remote.onEnded = { [weak self, weak view] _, errorName, errorText in
            view?.isConnected = false
            self?.embeddedEnded(id, token: token, errorName: errorName, errorText: errorText)
        }
        let title = server.title
        remote.certificateHandler = { question in
            // Called on the session's thread, which waits here for the answer.
            DispatchQueue.main.sync { AppState.askAboutCertificate(question, server: title) }
        }
        remote.credentialsHandler = { forGateway, userName, domain in
            DispatchQueue.main.sync { AppState.askForCredentials(server: title, forGateway: forGateway, userName: userName, domain: domain) }
        }

        var info = SessionInfo(title: server.title, accountKey: logon?.accountKey, state: .connecting, pid: token)
        info.isEmbedded = true
        info.log = ["embedded: " + FreeRDPCommand.redacted(arguments).joined(separator: " ")]
        sessions[id] = info
        embedded[id] = (remote, view)
        trace(id)

        if !remote.start(arguments: arguments, fileClipboard: UserDefaults.standard.bool(forKey: "fileClipboard")) {
            embedded[id] = nil
            sessions[id]?.lastError = "The session could not be started. ErgoRDP may have too many sessions open, or FreeRDP did not accept the connection settings."
            finished(id, pid: token, exitCode: 255)
            return
        }
        startClipboardSharing()
    }

    private func embeddedEnded(_ id: UUID, token: Int32, errorName: String, errorText: String) {
        guard var info = sessions[id], info.pid == token else { return }
        embedded[id] = nil
        info.log.append("ended: \(errorName.isEmpty ? "no error" : errorName) \(errorText)")
        if let refusal = FreeRDPOutcome.authFailure(in: errorName) {
            info.authFailure = refusal
            if let key = info.accountKey { gate.refuse(account: key) }
        } else if !errorText.isEmpty {
            info.lastError = errorText
        }
        sessions[id] = info
        finished(id, pid: token, exitCode: errorName.isEmpty ? 0 : 255)
        if embedded.isEmpty {
            clipboardTimer?.invalidate()
            clipboardTimer = nil
        }
    }

    private static func askAboutCertificate(_ question: CertificateQuestion, server: String) -> CertificateAnswer {
        let alert = NSAlert()
        alert.alertStyle = .warning
        if question.changed {
            alert.messageText = "The certificate for “\(server)” has changed"
            alert.informativeText = """
                The server is presenting a different certificate from the one ErgoRDP remembered. Servers renew \
                their certificates from time to time, but this can also mean something is intercepting the connection.

                New fingerprint:
                \(question.fingerprint)

                Remembered fingerprint:
                \(question.previousFingerprint)
                """
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Trust New Certificate")
            alert.addButton(withTitle: "Connect Once")
        } else {
            alert.messageText = "Trust the certificate for “\(server)”?"
            alert.informativeText = "Issued to: \(question.commonName)\nIssued by: \(question.issuer)\n\nFingerprint:\n\(question.fingerprint)"
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Trust")
            alert.addButton(withTitle: "Connect Once")
        }
        switch alert.runModal() {
        case .alertSecondButtonReturn: return .trust
        case .alertThirdButtonReturn: return .trustOnce
        default: return .reject
        }
    }

    private static func askForCredentials(server: String, forGateway: Bool, userName: String, domain: String) -> Credentials? {
        let alert = NSAlert()
        alert.messageText = forGateway ? "Sign in to the gateway for “\(server)”" : "Sign in to “\(server)”"
        alert.informativeText = userName.isEmpty
            ? "No account is set for this server. Enter one as DOMAIN\\user, or just a user name."
            : "The server asked for the password for this account."
        let userField = NSTextField(string: domain.isEmpty ? userName : "\(domain)\\\(userName)")
        userField.placeholderString = "DOMAIN\\user"
        let passwordField = NSSecureTextField(string: "")
        passwordField.placeholderString = "Password"
        let stack = NSStackView(views: [userField, passwordField])
        stack.orientation = .vertical
        stack.spacing = 8
        stack.frame = NSRect(x: 0, y: 0, width: 280, height: 56)
        userField.widthAnchor.constraint(equalToConstant: 280).isActive = true
        passwordField.widthAnchor.constraint(equalToConstant: 280).isActive = true
        alert.accessoryView = stack
        alert.addButton(withTitle: "Connect")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = userName.isEmpty ? userField : passwordField
        guard alert.runModal() == .alertFirstButtonReturn, !userField.stringValue.isEmpty else { return nil }
        let entered = ResolvedLogon(userName: userField.stringValue, domain: "")
        return Credentials(userName: entered.userName, domain: entered.domain, password: passwordField.stringValue)
    }

    // MARK: - Clipboard

    /// While sessions are open, copied text is shared both ways, and copied files too when that
    /// is switched on in Settings. The remote machine only reads the Mac's clipboard when
    /// something is pasted there.
    private func startClipboardSharing() {
        guard clipboardTimer == nil else { return }
        clipboardChangeCount = NSPasteboard.general.changeCount
        clipboardTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { _ in
            Task { @MainActor in AppState.shared.checkLocalClipboard() }
        }
    }

    private func checkLocalClipboard() {
        let count = NSPasteboard.general.changeCount
        guard count != clipboardChangeCount else { return }
        clipboardChangeCount = count
        let (text, files) = localClipboard()
        for (id, session) in embedded where sessions[id]?.state == .connected {
            session.remote.setLocalClipboard(text: text, files: files)
        }
    }

    private func offerClipboard(to id: UUID) {
        let (text, files) = localClipboard()
        embedded[id]?.remote.setLocalClipboard(text: text, files: files)
    }

    /// What the Mac's clipboard holds that a session may be offered.
    private func localClipboard() -> (text: String?, files: [URL]) {
        let pasteboard = NSPasteboard.general
        // Files a session put there are stand-ins that only it can fill; never offer them on.
        guard pasteboard.changeCount != remoteFilesChangeCount else { return (nil, []) }
        var files: [URL] = []
        if UserDefaults.standard.bool(forKey: "fileClipboard") {
            files = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        }
        return (pasteboard.string(forType: .string), files)
    }

    private func remoteClipboardChanged(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        // This change came from a session, so do not announce it back.
        clipboardChangeCount = NSPasteboard.general.changeCount
    }

    /// A session's clipboard holds files: put them on the Mac's pasteboard. Each is fetched from
    /// the remote machine only when it is pasted here.
    private func remoteFilesOffered(by id: UUID) {
        guard let remote = embedded[id]?.remote, remote.takeRemoteFiles() else { return }
        clipboardChangeCount = NSPasteboard.general.changeCount
        remoteFilesChangeCount = clipboardChangeCount
    }

    // MARK: - Sessions in a separate window

    private func launchInSeparateWindow(_ server: RDGNode, logon: ResolvedLogon?, password: String?) {
        guard let executable = freeRDPURL, sessions[server.id]?.isLive != true else { return }

        let defaults = UserDefaults.standard
        let width = defaults.integer(forKey: "defaultWidth")
        let height = defaults.integer(forKey: "defaultHeight")
        let options = LaunchOptions(defaultWidth: width > 0 ? width : 1600, defaultHeight: height > 0 ? height : 900)
        var arguments = FreeRDPCommand.arguments(for: server, logon: logon, password: password, options: options)
        arguments.append("/timeout:\(Self.connectTimeout)")

        let id = server.id
        func failToStart(_ reason: String) {
            sessions[id] = SessionInfo(title: server.title, accountKey: logon?.accountKey, state: .failed("FreeRDP could not be started: \(reason)"), pid: 0)
            trace(id)
            if let key = logon?.accountKey {
                gate.endedWithoutSigningIn(id, account: key).forEach(launch)
            }
        }

        // FreeRDP's output goes to a pseudo-terminal rather than a pipe. Into a pipe it buffers
        // its log, and the line that says a session is established would only arrive at exit.
        var terminal: Int32 = -1
        var terminalForChild: Int32 = -1
        guard openpty(&terminal, &terminalForChild, nil, nil, nil) == 0 else {
            failToStart(String(cString: strerror(errno)))
            return
        }
        let childOutput = FileHandle(fileDescriptor: terminalForChild, closeOnDealloc: false)

        let process = Process()
        process.executableURL = executable
        // The real arguments, including the password, go through standard input so they never appear in the process list.
        process.arguments = ["/args-from:stdin"]
        let input = Pipe()
        process.standardInput = input
        process.standardOutput = childOutput
        process.standardError = childOutput

        do {
            try process.run()
            close(terminalForChild)
            try input.fileHandleForWriting.write(contentsOf: FreeRDPCommand.stdinPayload(arguments))
            try input.fileHandleForWriting.close()
        } catch {
            if process.isRunning {
                process.terminate()
            } else {
                close(terminalForChild)
            }
            close(terminal)
            failToStart(error.localizedDescription)
            return
        }

        let pid = process.processIdentifier
        processes[id] = process
        var info = SessionInfo(title: server.title, accountKey: logon?.accountKey, state: .connecting, pid: pid)
        info.log = ["sdl-freerdp " + FreeRDPCommand.redacted(arguments).joined(separator: " ")]
        sessions[id] = info
        trace(id)

        // Read until FreeRDP exits, then report the exit. Doing both on one thread guarantees every
        // line (including a refusal logged at the very end) is handled before the session is closed out.
        Thread.detachNewThread {
            var buffer = [UInt8](repeating: 0, count: 8192)
            while true {
                let count = read(terminal, &buffer, buffer.count)
                if count > 0 {
                    let text = String(decoding: buffer[0..<count], as: UTF8.self)
                    DispatchQueue.main.async { AppState.shared.received(text, from: id, pid: pid) }
                } else if count < 0, errno == EINTR {
                    continue
                } else {
                    break
                }
            }
            close(terminal)
            process.waitUntilExit()
            let status = process.terminationStatus
            DispatchQueue.main.async {
                AppState.shared.received("\n", from: id, pid: pid)
                AppState.shared.finished(id, pid: pid, exitCode: status)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.establishedFallback) {
            AppState.shared.markEstablished(id, pid: pid, seenInLog: false)
        }
    }

    private func received(_ text: String, from id: UUID, pid: Int32) {
        guard var info = sessions[id], info.pid == pid else { return }
        var lines = (info.partialLine + text).components(separatedBy: "\n")
        info.partialLine = lines.removeLast()
        var refused = false
        var established = false
        for line in lines.map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }) where !line.isEmpty {
            info.log.append(line)
            if let message = FreeRDPOutcome.authFailure(in: line) {
                if info.authFailure == nil { refused = true }
                info.authFailure = message
                info.lastLineWasError = true
            } else if let message = FreeRDPOutcome.errorMessage(in: line) {
                info.lastError = message
                info.lastLineWasError = true
            } else if info.lastLineWasError, FreeRDPOutcome.isPlainMessage(line) {
                // FreeRDP's own plain-language summary of the error above it.
                info.lastError = line
                info.lastLineWasError = false
            } else {
                info.lastLineWasError = false
                if FreeRDPOutcome.sessionEstablished(in: line) { established = true }
                if FreeRDPOutcome.certificateChanged(in: line) { info.certificateQuestion = true }
            }
        }
        if info.log.count > 400 { info.log.removeFirst(info.log.count - 400) }
        sessions[id] = info

        if refused, let key = info.accountKey {
            // Drop everything queued behind this account: each further try counts towards a lockout.
            gate.refuse(account: key)
        } else if established {
            markEstablished(id, pid: pid, seenInLog: true)
        }
    }

    private func markEstablished(_ id: UUID, pid: Int32, seenInLog: Bool) {
        guard var info = sessions[id], info.pid == pid, info.state == .connecting, info.authFailure == nil else { return }
        // A session parked on the certificate question has not signed in, however long it has been open.
        if !seenInLog, info.certificateQuestion { return }
        info.certificateQuestion = false
        info.state = .connected
        sessions[id] = info
        trace(id)
        if let key = info.accountKey {
            gate.established(id, account: key).forEach(launch)
        }
    }

    private func finished(_ id: UUID, pid: Int32, exitCode: Int32) {
        guard var info = sessions[id], info.pid == pid else { return }
        processes[id] = nil
        let wasConnecting = info.state == .connecting
        if let refusal = info.authFailure {
            info.state = .failed(refusal)
        } else if info.disconnectRequested || FreeRDPOutcome.endedNormally(exitCode: exitCode) {
            info.state = .ended("Disconnected")
        } else if wasConnecting {
            info.state = .failed(info.lastError ?? "Could not connect (FreeRDP exit code \(exitCode)).")
        } else {
            info.state = .ended(info.lastError ?? "The session ended unexpectedly (FreeRDP exit code \(exitCode)).")
        }
        sessions[id] = info
        trace(id)

        // A trial that ended for an unrelated reason (say, the host is down) proves nothing about
        // the password, so the next waiting server gets its turn.
        if wasConnecting, info.authFailure == nil, let key = info.accountKey {
            gate.endedWithoutSigningIn(id, account: key).forEach(launch)
        }
    }

    // MARK: - Sessions

    func disconnect(_ node: RDGNode) {
        let servers = node.servers
        // First make sure nothing in this group starts later, then close what is open.
        gate.cancelWaiting(Set(servers.map(\.id)))
        servers.forEach { terminate($0.id) }
        objectWillChange.send()
    }

    func disconnectAll() {
        gate.cancelAllWaiting()
        (Array(processes.keys) + Array(embedded.keys)).forEach(terminate)
        objectWillChange.send()
    }

    private func terminate(_ id: UUID) {
        if let session = embedded[id] {
            sessions[id]?.disconnectRequested = true
            session.remote.stop()
        } else if let process = processes[id] {
            sessions[id]?.disconnectRequested = true
            process.terminate()
        }
    }

    var liveSessionCount: Int {
        sessions.values.filter(\.isLive).count
    }

    func isWaiting(_ server: RDGNode) -> Bool {
        gate.isWaiting(server.id)
    }

    func bringToFront(_ server: RDGNode) {
        guard let info = sessions[server.id], info.isLive else { return }
        if info.isEmbedded {
            selection = server.id
        } else {
            NSRunningApplication(processIdentifier: info.pid)?.activate()
        }
    }

    func clearEndedSession(_ server: RDGNode) {
        if sessions[server.id]?.isLive == false { sessions[server.id] = nil }
    }
}
