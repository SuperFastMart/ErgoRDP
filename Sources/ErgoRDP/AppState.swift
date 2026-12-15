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
    /// Identifies this attempt, so a late report from an earlier one is ignored.
    var pid: Int32
    var log: [String] = []
    /// What FreeRDP logged while connecting, kept to work out why a connection failed.
    var engineLines: [ConnectionDiagnosis.Line] = []
    /// The gateway this attempt may go through, so a failure to reach it can be named as such.
    var gatewayHost: String?
    /// Whether this attempt accepted older encryption, so a failure is not blamed on refusing it.
    var olderEncryptionAllowed = false
    var authFailure: String?
    var lastError: String?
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

/// One account, with where it is set and how much uses it.
struct AccountEntry: Identifiable {
    let logon: ResolvedLogon
    /// Groups and servers that name this account themselves.
    var setOn: [RDGNode] = []
    /// Servers that sign in with it, whether they name it or inherit it.
    var serverCount = 0

    var id: String { logon.accountKey }
}

/// What Windows App holds, offered for importing.
struct WindowsAppImport: Identifiable {
    let id = UUID()
    let library: WindowsAppLibrary
    /// Addresses already in ErgoRDP when the PCs were read, lower-cased.
    let known: Set<String>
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
    /// The PCs found in Windows App, while the sheet that chooses among them is showing.
    @Published var windowsAppImport: WindowsAppImport?
    /// The group or server being dragged in the sidebar.
    var draggedNodeID: UUID?
    /// Bumped when the tree's contents change, so views that show it redraw.
    @Published private(set) var treeRevision = 0
    /// Bumped whenever a saved password changes, so views re-check what is saved.
    @Published private(set) var credentialsRevision = 0

    private var nodesByID: [UUID: RDGNode] = [:]
    private var promptQueue: [PasswordPrompt] = []
    /// Sessions shown inside ErgoRDP's window, by server.
    private var embedded: [UUID: (remote: RemoteSession, view: SessionView)] = [:]
    private var nextEmbeddedToken: Int32 = -1
    /// Sessions being closed in order to open them again.
    private var reconnecting: Set<UUID> = []
    /// Size of the area sessions are shown in, in points, as last laid out.
    var sessionAreaSize = CGSize(width: 1000, height: 640)
    private var clipboardTimer: Timer?
    /// The pasteboard change each session last gave or was given, so nothing is offered twice.
    private var clipboardSeen: [UUID: Int] = [:]
    /// What a session copied while it was not in front, kept until it is, with the pasteboard
    /// change at the time.
    private var waitingRemoteClip: [UUID: (clip: RemoteClip, change: Int)] = [:]
    /// The pasteboard change that put a session's files on it, so they are not offered back.
    private var remoteFilesChangeCount = -1

    private enum RemoteClip {
        case text(String)
        case files
    }
    /// Holds sessions back until an account's password is known to work. See `SignInGate`.
    private var gate = SignInGate<UUID>()
    /// Passwords the user chose not to save; kept until the app quits.
    private let unsavedPasswords = MemoryPasswordStore()
    private let keychain = KeychainStore()
    /// Servers allowed older encryption for their next attempt only ("Connect Once").
    private var olderEncryptionOnce: Set<UUID> = []
    /// Servers waiting to be asked about, and whether one is being asked about now.
    private var encryptionQuestions: [UUID] = []
    private var askingAboutEncryption = false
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
        grandfatherSavedPasswords()
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in AppState.shared.syncClipboard() }
        }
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

    /// Offers the PCs saved in Windows App on this Mac. When there are none to read, asks for
    /// exported .rdp files instead.
    func importFromWindowsApp() {
        do {
            offer(try WindowsAppLibrary.read())
        } catch WindowsAppError.notFound {
            chooseRDPFilesToImport()
        } catch WindowsAppError.notAllowed {
            askToReadWindowsApp()
        } catch {
            offerRDPFilesInstead(because: error.localizedDescription)
        }
    }

    private func offer(_ library: WindowsAppLibrary) {
        if library.pcs.isEmpty && library.skipped.isEmpty {
            chooseRDPFilesToImport()
        } else {
            windowsAppImport = WindowsAppImport(library: library, known: knownAddresses)
        }
    }

    /// macOS keeps one app out of another's data unless the user picks that data themselves,
    /// so show the folder Windows App keeps its PCs in and let them confirm it.
    private func askToReadWindowsApp() {
        let question = NSAlert()
        question.messageText = "macOS needs your OK to read Windows App’s PCs"
        question.informativeText = "The next window shows the folder Windows App keeps them in. Click Allow there without choosing anything else.\n\nOr export PCs from Windows App as .rdp files and import those."
        question.addButton(withTitle: "Continue")
        question.addButton(withTitle: "Choose RDP Files…")
        question.addButton(withTitle: "Cancel")
        switch question.runModal() {
        case .alertFirstButtonReturn: break
        case .alertSecondButtonReturn: return chooseRDPFilesToImport()
        default: return
        }

        let database = WindowsAppLibrary.databaseURL
        let panel = NSOpenPanel()
        panel.title = "Allow ErgoRDP to Read Windows App’s PCs"
        panel.message = "Click Allow to let ErgoRDP read the PCs saved in Windows App. Nothing in this folder is changed."
        panel.prompt = "Allow"
        panel.directoryURL = database.deletingLastPathComponent()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        do {
            offer(try WindowsAppLibrary.read(databaseAt: folder.appendingPathComponent(database.lastPathComponent)))
        } catch WindowsAppError.notFound {
            offerRDPFilesInstead(because: "That folder does not hold Windows App’s PCs.")
        } catch {
            offerRDPFilesInstead(because: error.localizedDescription)
        }
    }

    private func offerRDPFilesInstead(because reason: String) {
        let question = NSAlert()
        question.messageText = "Windows App’s PCs could not be read"
        question.informativeText = reason + "\n\nYou can also export PCs from Windows App as .rdp files and import those."
        question.addButton(withTitle: "Choose RDP Files…")
        question.addButton(withTitle: "Cancel")
        if question.runModal() == .alertFirstButtonReturn { chooseRDPFilesToImport() }
    }

    func chooseRDPFilesToImport() {
        let panel = NSOpenPanel()
        panel.title = "Import RDP Files"
        panel.message = "Choose .rdp files exported from Windows App or saved by Remote Desktop on Windows, or a folder of them."
        panel.prompt = "Import"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.allowedContentTypes = [.rdp]
        if panel.runModal() == .OK { importRDPFiles(panel.urls) }
    }

    /// Addresses of every server already in ErgoRDP, lower-cased.
    var knownAddresses: Set<String> {
        Set(files.flatMap(\.servers).map { $0.name.lowercased() })
    }

    /// Groups and files a server can be added to, in tree order.
    var serverDestinations: [RDGNode] {
        files.flatMap(\.allNodes).filter { $0.kind != .server && $0.canAddServer }
    }

    /// Adds the chosen PCs from Windows App: to `destination`, or with their groups to a new
    /// connection file when there is none. Returns whether it worked.
    func importWindowsApp(_ pcs: [WindowsAppLibrary.PC], into destination: RDGNode?) -> Bool {
        guard !pcs.isEmpty else { return false }
        if let destination {
            do {
                let added = try destination.add(pcs, keepingGroups: false)
                try destination.save()
                added.forEach(register)
                expanded.insert(destination.id)
                selection = destination.id
                treeChanged()
                return true
            } catch {
                treeChanged()
                alert = AlertInfo(title: "Import failed", message: error.localizedDescription)
                return false
            }
        }
        var created: URL?
        do {
            try FileManager.default.createDirectory(at: libraryURL, withIntermediateDirectories: true)
            let url = unusedLibraryURL(forFileNamed: "Windows App")
            let file = try RDGNode.newFile(name: "Windows App", at: url)
            created = url
            try file.add(pcs, keepingGroups: true)
            try file.hoistSharedAccount()
            try file.save()
            add(file: file)
            selection = file.id
            return true
        } catch {
            if let created { try? FileManager.default.removeItem(at: created) }
            alert = AlertInfo(title: "Import failed", message: error.localizedDescription)
            return false
        }
    }

    /// Whether ErgoRDP can import this: an .rdg file, an .rdp file, or a folder of .rdp files.
    static func canImport(_ url: URL) -> Bool {
        ["rdg", "rdp"].contains(url.pathExtension.lowercased()) || isFolder(url)
    }

    private static func isFolder(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }

    /// Imports whatever was dropped or opened: .rdg files as they are, .rdp files and folders
    /// of them together as one new connection file.
    func importAny(_ urls: [URL]) {
        let connectionFiles = urls.filter { $0.pathExtension.lowercased() == "rdg" }
        let exported = urls.filter { $0.pathExtension.lowercased() == "rdp" || Self.isFolder($0) }
        if !connectionFiles.isEmpty { importFiles(connectionFiles) }
        if !exported.isEmpty { importRDPFiles(exported) }
    }

    /// Makes a new connection file holding one server for each .rdp file.
    func importRDPFiles(_ urls: [URL]) {
        let found = RDPImport.read(urls)
        guard !found.items.isEmpty else {
            let reasons = found.skipped.isEmpty ? "No .rdp files were found." : Self.summary(of: found.skipped)
            alert = AlertInfo(title: "Nothing was imported", message: reasons)
            return
        }
        // A single folder gives the file its name; otherwise say where the PCs came from.
        let name = urls.count == 1 && Self.isFolder(urls[0]) ? urls[0].lastPathComponent : "Windows App"
        var created: URL?
        do {
            try FileManager.default.createDirectory(at: libraryURL, withIntermediateDirectories: true)
            let url = unusedLibraryURL(forFileNamed: name)
            let file = try RDGNode.newFile(name: name, at: url)
            created = url
            for item in found.items {
                try file.addServer(from: item.file, named: item.name)
            }
            try file.hoistSharedAccount()
            try file.save()
            add(file: file)
            selection = file.id
        } catch {
            if let created { try? FileManager.default.removeItem(at: created) }
            alert = AlertInfo(title: "Import failed", message: error.localizedDescription)
            return
        }
        if !found.skipped.isEmpty {
            let count = found.items.count
            alert = AlertInfo(
                title: count == 1 ? "1 PC was imported, some files were not" : "\(count) PCs were imported, some files were not",
                message: Self.summary(of: found.skipped))
        }
    }

    /// The first few reasons, so a long list still fits in an alert.
    private static func summary(of lines: [String]) -> String {
        var shown = Array(lines.prefix(10))
        if lines.count > 10 { shown.append("…and \(lines.count - 10) more") }
        return shown.joined(separator: "\n")
    }

    /// A place in the library for a new connection file: safe on disk and not already taken.
    func unusedLibraryURL(forFileNamed name: String) -> URL {
        let base = name.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: CharacterSet(charactersIn: "/:\\")).joined(separator: "-")
        var url = libraryURL.appendingPathComponent("\(base).rdg")
        var counter = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = libraryURL.appendingPathComponent("\(base) \(counter).rdg")
            counter += 1
        }
        return url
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
                if files.contains(where: { $0.sourceURL?.lastPathComponent == name }) {
                    guard confirmReplacing(name) else { continue }
                    // The new contents are a different file as far as saved passwords go.
                    revokeSavedPasswords(inFileNamed: name)
                }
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

    /// The connection file an export saves: the one the selection is in, or the only one.
    var fileToExport: RDGNode? {
        selectedNode?.root ?? (files.count == 1 ? files.first : nil)
    }

    /// Saves a copy of a connection file wherever the user chooses.
    func exportFile(_ file: RDGNode? = nil) {
        guard let file = file ?? fileToExport, file.kind == .file else { return }
        let panel = NSSavePanel()
        panel.title = "Export Connection File"
        panel.message = "Saves “\(file.title)” as an .rdg file that ErgoRDP and RDCMan can open. Passwords are not included."
        panel.prompt = "Export"
        panel.allowedContentTypes = [.rdg]
        panel.nameFieldStringValue = file.sourceURL?.lastPathComponent ?? "\(file.title).rdg"
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        do {
            try file.exportData().write(to: destination, options: .atomic)
        } catch {
            alert = AlertInfo(title: "“\(file.title)” could not be exported", message: error.localizedDescription)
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
        revokeSavedPasswords(inFileNamed: url.lastPathComponent)
        if let selection, nodesByID[selection] == nil { self.selection = nil }
    }

    private func confirmReplacing(_ name: String) -> Bool {
        let confirm = NSAlert()
        confirm.alertStyle = .warning
        confirm.messageText = "Replace “\(name)”?"
        confirm.informativeText = "A connection file with this name is already in ErgoRDP. Importing this one replaces it. ErgoRDP will ask before using your saved passwords with the new file."
        confirm.addButton(withTitle: "Cancel")
        confirm.addButton(withTitle: "Replace")
        return confirm.runModal() == .alertSecondButtonReturn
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

    /// Accounts added by hand in the Accounts list, written `DOMAIN\user`. Not secret.
    private static let extraAccountsKey = "extraAccounts"

    private var extraAccounts: [String] {
        get { UserDefaults.standard.stringArray(forKey: Self.extraAccountsKey) ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: Self.extraAccountsKey) }
    }

    /// Every account ErgoRDP knows: the ones the files use, in tree order, then the ones added
    /// by hand or left with a saved password but no longer used.
    var accountEntries: [AccountEntry] {
        var order: [String] = []
        var entries: [String: AccountEntry] = [:]
        func entry(_ logon: ResolvedLogon) -> AccountEntry {
            if entries[logon.accountKey] == nil { order.append(logon.accountKey) }
            return entries[logon.accountKey] ?? AccountEntry(logon: logon)
        }
        for node in files.flatMap(\.allNodes) {
            if node.logon != nil, let logon = node.resolveLogon().logon {
                var found = entry(logon)
                found.setOn.append(node)
                entries[logon.accountKey] = found
            }
            if node.kind == .server, let logon = node.resolveLogon().logon {
                var found = entry(logon)
                found.serverCount += 1
                entries[logon.accountKey] = found
            }
        }
        let others = extraAccounts + keychain.savedAccountKeys()
        for account in others {
            let logon = ResolvedLogon(userName: account, domain: "")
            guard !logon.userName.isEmpty, entries[logon.accountKey] == nil else { continue }
            entries[logon.accountKey] = entry(logon)
        }
        return order.compactMap { entries[$0] }
    }

    /// Adds an account to the list before anything uses it, with its password if one was typed.
    func addAccount(userName: String, domain: String, password: String) {
        let logon = ResolvedLogon(
            userName: userName.trimmingCharacters(in: .whitespaces), domain: domain.trimmingCharacters(in: .whitespaces))
        guard !logon.userName.isEmpty else { return }
        if !extraAccounts.contains(where: { $0.lowercased() == logon.accountKey }) {
            extraAccounts.append(logon.account)
        }
        if !password.isEmpty { setPassword(password, for: logon, save: true) }
        credentialsRevision += 1
    }

    /// Takes an account nothing uses off the list, and forgets its password.
    func removeAccount(_ logon: ResolvedLogon) {
        if hasSavedPassword(logon) {
            let confirm = NSAlert()
            confirm.messageText = "Remove \(logon.account)?"
            confirm.informativeText = "Its saved password is forgotten too."
            confirm.addButton(withTitle: "Remove")
            confirm.addButton(withTitle: "Cancel")
            guard confirm.runModal() == .alertFirstButtonReturn else { return }
            forgetPassword(for: logon)
        }
        extraAccounts.removeAll { $0.lowercased() == logon.accountKey }
        credentialsRevision += 1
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

    // MARK: - Which files may use a saved password

    // A saved password is only used with a connection file that account's password was entered
    // for. Passwords are saved per account, not per file, so without this a file from someone
    // else could name one of your accounts and have ErgoRDP sign in to a server of its choosing
    // with your saved password. The record lives in the app's settings: it guards against
    // files, not against other software already running as you.

    private static let passwordUseKey = "passwordUse"

    private var passwordUse: [String: [String]] {
        get { UserDefaults.standard.dictionary(forKey: Self.passwordUseKey) as? [String: [String]] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: Self.passwordUseKey) }
    }

    private func mayUseSavedPassword(_ accountKey: String, in node: RDGNode) -> Bool {
        guard let name = node.root.sourceURL?.lastPathComponent else { return false }
        return passwordUse[name]?.contains(accountKey) == true
    }

    func allowSavedPassword(_ accountKey: String, in node: RDGNode) {
        guard let name = node.root.sourceURL?.lastPathComponent else { return }
        var use = passwordUse
        guard use[name]?.contains(accountKey) != true else { return }
        use[name, default: []].append(accountKey)
        passwordUse = use
    }

    private func revokeSavedPasswords(inFileNamed name: String) {
        var use = passwordUse
        use[name] = nil
        passwordUse = use
    }

    /// The first launch of a version that keeps this record: the files already here are the
    /// user's own, so they carry on working without questions.
    private func grandfatherSavedPasswords() {
        guard UserDefaults.standard.object(forKey: Self.passwordUseKey) == nil else { return }
        var use: [String: [String]] = [:]
        for file in files {
            guard let name = file.sourceURL?.lastPathComponent else { continue }
            use[name] = Array(Set(file.servers.compactMap { $0.resolveLogon().logon?.accountKey })).sorted()
        }
        passwordUse = use
    }

    /// Asks before a saved password is first used with a file, showing where it would be sent.
    private func confirmSavedPasswordUse(_ logon: ResolvedLogon, servers: [RDGNode]) -> Bool {
        guard let first = servers.first else { return false }
        let file = first.root
        var lines = servers.prefix(8).map { "•  " + $0.titleAndAddress }
        if servers.count > 8 { lines.append("…and \(servers.count - 8) more") }
        let confirm = NSAlert()
        confirm.alertStyle = .warning
        confirm.messageText = "Use your saved password for \(logon.account) with “\(file.title)”?"
        confirm.informativeText = """
            This connection file has not used that account in ErgoRDP before. Connecting signs in with it to:

            \(lines.joined(separator: "\n"))

            Continue only if this file is yours or from someone you trust, and you recognise these addresses.
            """
        confirm.addButton(withTitle: "Cancel")
        confirm.addButton(withTitle: "Use Saved Password")
        guard confirm.runModal() == .alertSecondButtonReturn else { return false }
        allowSavedPassword(logon.accountKey, in: file)
        return true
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
        // Typed for these servers, so their file may use it from now on.
        if let server = answered.servers.first { allowSavedPassword(answered.logon.accountKey, in: server) }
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
        let servers = node.servers
        if node.kind == .server, sessions[node.id]?.isLive == true {
            bringToFront(node)
            return
        }
        // A session appears where the server's details are, so show that server.
        if node.kind == .server { selection = node.id }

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
            } else if hasPassword(for: key) {
                guard mayUseSavedPassword(key, in: node) || confirmSavedPasswordUse(logon, servers: group) else { continue }
                if password(for: key) != nil {
                    start(group, account: key)
                } else {
                    // A password is saved but macOS did not hand it over (the Keychain request was
                    // denied or dismissed). Ask for it here rather than starting without one.
                    enqueue(PasswordPrompt(logon: logon, servers: group, reason: "macOS did not let ErgoRDP read the saved password for this account. Enter it again."))
                }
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
        // Without a password FreeRDP asks for one itself, naming the server.
        let known = logon.flatMap { mayUseSavedPassword($0.accountKey, in: server) ? password(for: $0.accountKey) : nil }
        launch(server, logon: logon, password: known)
    }

    // MARK: - Sessions

    func sessionView(for server: RDGNode) -> SessionView? {
        embedded[server.id]?.view
    }

    func sendCtrlAltDelete(to server: RDGNode) {
        embedded[server.id]?.remote.sendCtrlAltDelete()
    }

    private func launch(_ server: RDGNode, logon: ResolvedLogon?, password: String?) {
        guard sessions[server.id]?.isLive != true else { return }
        let id = server.id
        let token = nextEmbeddedToken
        nextEmbeddedToken -= 1

        guard FreeRDPCommand.isValidHost(server.name) else {
            var info = SessionInfo(title: server.title, accountKey: logon?.accountKey, state: .connecting, pid: token)
            info.lastError = "“\(server.name)” is not a server name or address ErgoRDP can connect to. Edit the server and check its address."
            sessions[id] = info
            finished(id, pid: token, exitCode: 255)
            return
        }

        // Ask for a remote desktop of exactly the pixels it will be shown in.
        let scale = SessionView.pixelScale(for: NSApp.mainWindow)
        let size = LaunchOptions.EmbeddedSize(
            width: Int(sessionAreaSize.width * scale),
            height: Int(sessionAreaSize.height * scale),
            scalePercent: Int(scale * 100)
        )
        let defaults = UserDefaults.standard
        let options = LaunchOptions(
            embeddedSize: size,
            keyboardLayout: KeyboardLayout.current,
            askAboutNewCertificates: defaults.bool(forKey: "askNewCertificates"),
            shareClipboard: defaults.object(forKey: "shareClipboard") == nil || defaults.bool(forKey: "shareClipboard"),
            // Only for a server the user has said may use it: see offerOlderEncryption.
            allowOlderEncryption: olderEncryptionOnce.remove(id) != nil
                || olderEncryptionServers.contains(Self.encryptionKey(for: server))
        )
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
            self?.syncClipboard()
        }
        remote.onRemoteClipboard = { [weak self] text in self?.received(.text(text), from: id) }
        remote.onRemoteFiles = { [weak self] in self?.received(.files, from: id) }
        remote.onLog = { [weak self] level, function, text in
            self?.engineLogged(id, token: token, level: level, line: .init(function: function, text: text), hiding: password)
        }
        remote.onEnded = { [weak self, weak view] _, errorName, errorText in
            view?.isConnected = false
            self?.embeddedEnded(id, token: token, errorName: errorName, errorText: errorText)
        }
        let title = server.titleAndAddress
        remote.certificateHandler = { question in
            // Called on the session's thread, which waits here for the answer.
            DispatchQueue.main.sync { AppState.askAboutCertificate(question, server: title) }
        }
        remote.credentialsHandler = { forGateway, userName, domain in
            DispatchQueue.main.sync { AppState.askForCredentials(server: title, forGateway: forGateway, userName: userName, domain: domain) }
        }

        var info = SessionInfo(title: server.title, accountKey: logon?.accountKey, state: .connecting, pid: token)
        info.log = ["embedded: " + FreeRDPCommand.redacted(arguments).joined(separator: " ")]
        if let gateway = server.effective(\.gateway)?.value, gateway.enabled { info.gatewayHost = gateway.hostName }
        info.olderEncryptionAllowed = options.allowOlderEncryption
        sessions[id] = info
        embedded[id] = (remote, view)
        trace(id)

        if !remote.start(arguments: arguments, fileClipboard: defaults.bool(forKey: "fileClipboard")) {
            embedded[id] = nil
            sessions[id]?.lastError = "The session could not be started. ErgoRDP may have too many sessions open, or FreeRDP did not accept the connection settings."
            finished(id, pid: token, exitCode: 255)
            return
        }
        startClipboardSharing()
    }

    /// Whether a server's connection log also shows what FreeRDP itself reported. On unless
    /// turned off in Settings.
    private var showsConnectionDetails: Bool {
        let defaults = UserDefaults.standard
        return defaults.object(forKey: "connectionDetails") == nil || defaults.bool(forKey: "connectionDetails")
    }

    /// FreeRDP logged something about a session.
    private func engineLogged(_ id: UUID, token: Int32, level: SessionLogLevel, line: ConnectionDiagnosis.Line, hiding password: String?) {
        guard var info = sessions[id], info.pid == token, ConnectionDiagnosis.isWorthShowing(line) else { return }
        var changed = false
        // Why a connection failed is in what was logged before it was made.
        if info.state == .connecting, info.engineLines.count < 200 {
            info.engineLines.append(line)
            changed = true
        }
        if showsConnectionDetails {
            let name: String
            switch level {
            case .info: name = "info"
            case .warning: name = "warning"
            case .error: name = "error"
            }
            info.log.append(ConnectionDiagnosis.logText(level: name, line, hiding: password))
            // A long session must not grow the log without end: keep its first line and the newest.
            if info.log.count > 400 { info.log.removeSubrange(1...100) }
            changed = true
        }
        if changed { sessions[id] = info }
    }

    private func embeddedEnded(_ id: UUID, token: Int32, errorName: String, errorText: String) {
        guard var info = sessions[id], info.pid == token else { return }
        embedded[id] = nil
        clipboardSeen[id] = nil
        waitingRemoteClip[id] = nil
        info.log.append("ended: \(errorName.isEmpty ? "no error" : errorName) \(errorText)")
        if let refusal = FreeRDPOutcome.authFailure(in: errorName) {
            info.authFailure = refusal
            if let key = info.accountKey { gate.refuse(account: key) }
        } else if errorName == "ERRCONNECT_SECURITY_NEGO_CONNECT_FAILED" {
            info.lastError = "This server did not offer Network Level Authentication (NLA). ErgoRDP only signs in with NLA: without it, the password would be handed to whatever answers at the server’s address."
        } else if let reason = ConnectionDiagnosis.reason(
            errorName: errorName, lines: info.engineLines, gatewayHost: info.gatewayHost,
            olderEncryptionAllowed: info.olderEncryptionAllowed) {
            // Which machine could not be reached and why, instead of FreeRDP's "The connection failed."
            info.lastError = reason
        } else if !errorText.isEmpty {
            info.lastError = errorText
        }
        let needsOlderEncryption = !info.olderEncryptionAllowed && !info.disconnectRequested
            && ConnectionDiagnosis.hungUpDuringEncryption(errorName: errorName, lines: info.engineLines)
        sessions[id] = info
        finished(id, pid: token, exitCode: errorName.isEmpty ? 0 : 255)
        if needsOlderEncryption {
            // After this session has been put away, and outside FreeRDP's callback.
            DispatchQueue.main.async { [weak self] in self?.offerOlderEncryption(id) }
        }
        if embedded.isEmpty {
            clipboardTimer?.invalidate()
            clipboardTimer = nil
        }
    }

    // MARK: - Older encryption

    /// Servers the user has said may always use older encryption, by address. Kept in the
    /// settings as one address per line.
    private var olderEncryptionServers: Set<String> {
        get { Set((UserDefaults.standard.string(forKey: "olderEncryptionServers") ?? "").split(separator: "\n").map(String.init)) }
        set { UserDefaults.standard.set(newValue.sorted().joined(separator: "\n"), forKey: "olderEncryptionServers") }
    }

    private static func encryptionKey(for server: RDGNode) -> String {
        let port = server.effective(\.connection)?.value.port ?? 3389
        return port == 3389 ? server.name.lowercased() : "\(server.name.lowercased()):\(port)"
    }

    /// A server hung up while the encrypted connection was being set up, which is what an older
    /// Windows server does when its certificate is signed with SHA-1. Asks whether to connect
    /// accepting that, the way a certificate is asked about, and connects again if so.
    private func offerOlderEncryption(_ id: UUID) {
        // Several servers can fail at once (Connect All): ask about one at a time.
        encryptionQuestions.append(id)
        guard !askingAboutEncryption else { return }
        askingAboutEncryption = true
        defer { askingAboutEncryption = false }
        while !encryptionQuestions.isEmpty {
            let next = encryptionQuestions.removeFirst()
            guard let server = nodesByID[next], sessions[next]?.isLive != true else { continue }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Connect to \(server.titleAndAddress) with older encryption?"
            alert.informativeText = """
                The server hung up while the encrypted connection was being set up. Older Windows servers do this \
                when their certificate is signed with SHA-1, an older method that ErgoRDP does not accept unless \
                you allow it.

                If you expect that of this server, you can connect anyway. The connection is still encrypted \
                (TLS 1.2 or later), and ErgoRDP still remembers the server’s certificate and asks if it changes.
                """
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Always Allow for This Server")
            alert.addButton(withTitle: "Connect Once")
            switch alert.runModal() {
            case .alertSecondButtonReturn:
                olderEncryptionServers.insert(Self.encryptionKey(for: server))
            case .alertThirdButtonReturn:
                olderEncryptionOnce.insert(next)
            default:
                continue
            }
            connect(server)
        }
    }

    private static func askAboutCertificate(_ question: CertificateQuestion, server: String) -> CertificateAnswer {
        let alert = NSAlert()
        alert.alertStyle = .warning
        if question.changed {
            alert.messageText = "The certificate for \(server) has changed"
            alert.informativeText = """
                Connecting to \(question.host), port \(question.port).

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
            alert.messageText = "Trust the certificate for \(server)?"
            alert.informativeText = "Connecting to \(question.host), port \(question.port).\n\nIssued to: \(question.commonName)\nIssued by: \(question.issuer)\n\nFingerprint:\n\(question.fingerprint)"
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
        alert.messageText = forGateway ? "Sign in to the gateway for \(server)" : "Sign in to \(server)"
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

    // While sessions are open, copied text is shared with the session in front, and copied files
    // too when that is switched on in Settings. "In front" means the session being shown while
    // ErgoRDP is the active app. Sessions in the background are told nothing new and cannot
    // change the Mac's clipboard: with many servers open, each would otherwise see everything
    // copied on the Mac and be able to replace it at any moment.

    private func startClipboardSharing() {
        guard clipboardTimer == nil else { return }
        clipboardTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
            Task { @MainActor in AppState.shared.syncClipboard() }
        }
    }

    private var frontSession: UUID? {
        guard NSApp.isActive, let id = selection, embedded[id] != nil, sessions[id]?.state == .connected else { return nil }
        return id
    }

    /// Brings the session in front and the Mac's clipboard into step.
    private func syncClipboard() {
        guard let id = frontSession, let remote = embedded[id]?.remote else { return }
        let change = NSPasteboard.general.changeCount
        if let waiting = waitingRemoteClip.removeValue(forKey: id), waiting.change == change {
            // It copied something while in the background and nothing has been copied since.
            apply(waiting.clip, from: id)
            return
        }
        guard clipboardSeen[id] != change else { return }
        clipboardSeen[id] = change
        // Files a session put there are stand-ins that only it can fill; never offer them on.
        guard change != remoteFilesChangeCount else { return }
        let (text, files) = localClipboard()
        remote.setLocalClipboard(text: text, files: files)
    }

    /// What the Mac's clipboard holds that a session may be offered.
    private func localClipboard() -> (text: String?, files: [URL]) {
        let pasteboard = NSPasteboard.general
        // Password managers mark what they copy so that clipboard tools leave it alone.
        let marks: Set<String> = ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType"]
        guard pasteboard.types?.contains(where: { marks.contains($0.rawValue) }) != true else { return (nil, []) }
        var files: [URL] = []
        if UserDefaults.standard.bool(forKey: "fileClipboard") {
            files = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        }
        return (pasteboard.string(forType: .string), files)
    }

    /// A session's clipboard changed: text arrives with the notice, files are fetched when pasted.
    private func received(_ clip: RemoteClip, from id: UUID) {
        if id == frontSession {
            apply(clip, from: id)
        } else {
            waitingRemoteClip[id] = (clip, NSPasteboard.general.changeCount)
        }
    }

    private func apply(_ clip: RemoteClip, from id: UUID) {
        let pasteboard = NSPasteboard.general
        switch clip {
        case .text(let text):
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
        case .files:
            guard embedded[id]?.remote.takeRemoteFiles() == true else { return }
            remoteFilesChangeCount = pasteboard.changeCount
        }
        // This change came from the session, so it is not offered back to it.
        clipboardSeen[id] = pasteboard.changeCount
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

        if reconnecting.remove(id) != nil, info.disconnectRequested {
            DispatchQueue.main.async {
                guard let server = self.nodesByID[id] else { return }
                // Connecting shows the server; keep the user where they were.
                let shown = self.selection
                self.connect(server)
                self.selection = shown
            }
        }
    }

    /// Some settings only take effect when a session starts. Offers to restart the open ones.
    func offerReconnectForNewSetting() {
        // Asked from a settings switch as it changes; wait until that has finished.
        DispatchQueue.main.async {
            let open = self.embedded.keys.filter { self.sessions[$0]?.isLive == true }
            guard !open.isEmpty else { return }
            let ask = NSAlert()
            ask.messageText = open.count == 1 ? "Reconnect the open session?" : "Reconnect the \(open.count) open sessions?"
            ask.informativeText = "This setting applies to sessions when they start. Programs on the remote machines keep running."
            ask.addButton(withTitle: "Reconnect Now")
            ask.addButton(withTitle: "Later")
            guard ask.runModal() == .alertFirstButtonReturn else { return }
            for id in open where self.embedded[id] != nil {
                self.reconnecting.insert(id)
                self.terminate(id)
            }
        }
    }

    func disconnect(_ node: RDGNode) {
        let servers = node.servers
        reconnecting.subtract(servers.map(\.id))
        // First make sure nothing in this group starts later, then close what is open.
        gate.cancelWaiting(Set(servers.map(\.id)))
        servers.forEach { terminate($0.id) }
        objectWillChange.send()
    }

    func disconnectAll() {
        reconnecting.removeAll()
        gate.cancelAllWaiting()
        Array(embedded.keys).forEach(terminate)
        objectWillChange.send()
    }

    private func terminate(_ id: UUID) {
        if let session = embedded[id] {
            sessions[id]?.disconnectRequested = true
            session.remote.stop()
        }
    }

    var liveSessionCount: Int {
        sessions.values.filter(\.isLive).count
    }

    func isWaiting(_ server: RDGNode) -> Bool {
        gate.isWaiting(server.id)
    }

    func bringToFront(_ server: RDGNode) {
        guard sessions[server.id]?.isLive == true else { return }
        selection = server.id
    }

    func clearEndedSession(_ server: RDGNode) {
        if sessions[server.id]?.isLive == false { sessions[server.id] = nil }
    }
}
