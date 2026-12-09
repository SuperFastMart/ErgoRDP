import AppKit
import SwiftUI
import ErgoRDPCore

/// Something the user has asked to create or change, shown as a sheet.
enum EditorRequest: Identifiable {
    case newFile
    case newServer(parent: RDGNode)
    case newGroup(parent: RDGNode)
    case edit(RDGNode)
    case credentials(RDGNode)

    var id: String {
        switch self {
        case .newFile: return "new-file"
        case .newServer(let parent): return "new-server-\(parent.id)"
        case .newGroup(let parent): return "new-group-\(parent.id)"
        case .edit(let node): return "edit-\(node.id)"
        case .credentials(let node): return "credentials-\(node.id)"
        }
    }
}

extension AppState {
    /// Where a new server or group goes: the selected group, or the group the selected server is in.
    private var selectedContainer: RDGNode? {
        guard let node = selectedNode else { return files.count == 1 ? files.first : nil }
        return node.kind == .server ? node.parent : node
    }

    func requestNewServer(in parent: RDGNode? = nil) {
        guard let parent = parent ?? selectedContainer else {
            alert = AlertInfo(title: "Choose where the server goes", message: "Select a group first, then add the server.")
            return
        }
        guard parent.canAddServer else {
            alert = AlertInfo(
                title: "A server cannot go directly in “\(parent.title)”",
                message: "It contains groups, and a group holds either groups or servers, not both (this keeps the file readable by RDCMan). Select one of its groups instead."
            )
            return
        }
        editor = .newServer(parent: parent)
    }

    func requestNewGroup(in parent: RDGNode? = nil) {
        guard let parent = parent ?? selectedContainer else {
            alert = AlertInfo(title: "Choose where the group goes", message: "Select a file or group first, then add the group.")
            return
        }
        guard parent.canAddGroup else {
            alert = AlertInfo(
                title: "A group cannot go in “\(parent.title)”",
                message: "It contains servers, and a group holds either groups or servers, not both (this keeps the file readable by RDCMan). Add the group one level up."
            )
            return
        }
        editor = .newGroup(parent: parent)
    }

    /// Applies an edit, saves the file, and reports any problem. Returns whether it worked.
    @discardableResult
    private func change(_ node: RDGNode, _ edit: () throws -> Void) -> Bool {
        do {
            try edit()
            try node.save()
            treeChanged()
            return true
        } catch {
            alert = AlertInfo(title: "The change could not be saved", message: error.localizedDescription)
            treeChanged()
            return false
        }
    }

    func createFile(named name: String) -> Bool {
        do {
            try FileManager.default.createDirectory(at: libraryURL, withIntermediateDirectories: true)
            // A file name that is safe on disk and not already taken.
            let base = name.trimmingCharacters(in: .whitespacesAndNewlines)
                .components(separatedBy: CharacterSet(charactersIn: "/:\\")).joined(separator: "-")
            var url = libraryURL.appendingPathComponent("\(base).rdg")
            var counter = 2
            while FileManager.default.fileExists(atPath: url.path) {
                url = libraryURL.appendingPathComponent("\(base) \(counter).rdg")
                counter += 1
            }
            let file = try RDGNode.newFile(name: name, at: url)
            add(file: file)
            selection = file.id
            return true
        } catch {
            alert = AlertInfo(title: "The file could not be created", message: error.localizedDescription)
            return false
        }
    }

    func createServer(in parent: RDGNode, address: String, displayName: String, comment: String) -> Bool {
        var created: RDGNode?
        let worked = change(parent) {
            created = try parent.addServer(address: address, displayName: displayName, comment: comment)
        }
        if let created {
            register(created)
            expanded.insert(parent.id)
            selection = created.id
        }
        return worked
    }

    func createGroup(in parent: RDGNode, name: String) -> Bool {
        var created: RDGNode?
        let worked = change(parent) { created = try parent.addGroup(name: name) }
        if let created {
            register(created)
            expanded.insert(parent.id)
            expanded.insert(created.id)
            selection = created.id
        }
        return worked
    }

    func update(_ node: RDGNode, name: String, displayName: String, comment: String) -> Bool {
        change(node) { try node.update(name: name, displayName: displayName, comment: comment) }
    }

    /// Sets what a node signs in as and, if a password was typed, saves it for that account.
    func setCredentials(for node: RDGNode, choice: LogonChoice, password: String) -> Bool {
        let worked = change(node) { try node.setLogon(choice) }
        if worked, !password.isEmpty, case .account(let userName, let domain) = choice {
            let logon = ResolvedLogon(userName: userName, domain: domain)
            setPassword(password, for: logon, save: true)
            // Typed for this file, so it may use the saved password from now on.
            allowSavedPassword(logon.accountKey, in: node)
        }
        return worked
    }

    func delete(_ node: RDGNode) {
        guard node.kind != .file else { return }
        let servers = node.servers
        if servers.contains(where: { sessions[$0.id]?.isLive == true }) {
            alert = AlertInfo(title: "Sessions are still open", message: "Disconnect the sessions in “\(node.title)” before deleting it.")
            return
        }
        let confirm = NSAlert()
        confirm.alertStyle = .warning
        if node.kind == .server {
            confirm.messageText = "Delete “\(node.title)”?"
            confirm.informativeText = "The server is removed from the file. Saved passwords are kept."
        } else {
            confirm.messageText = "Delete the group “\(node.title)”?"
            confirm.informativeText = servers.isEmpty
                ? "The group is empty."
                : "This also deletes the \(servers.count == 1 ? "1 server" : "\(servers.count) servers") in it. Saved passwords are kept."
        }
        confirm.addButton(withTitle: "Delete")
        confirm.addButton(withTitle: "Cancel")
        guard confirm.runModal() == .alertFirstButtonReturn else { return }

        let removed = node.allNodes
        let parent = node.parent
        if change(node.root, { try node.remove() }) {
            removed.forEach(unregister)
            if let selection, self.node(selection) == nil { self.selection = parent?.id }
        }
    }
}

// MARK: - Sheets

struct EditorSheet: View {
    let request: EditorRequest

    var body: some View {
        switch request {
        case .newFile:
            NameSheet(title: "New Connection File", label: "Name", initial: "", action: "Create") { name, state in
                state.createFile(named: name)
            }
        case .newGroup(let parent):
            NameSheet(title: "New Group in “\(parent.title)”", label: "Name", initial: "", action: "Add") { name, state in
                state.createGroup(in: parent, name: name)
            }
        case .newServer(let parent):
            ServerSheet(title: "New Server in “\(parent.title)”", node: nil, action: "Add") { address, displayName, comment, state in
                state.createServer(in: parent, address: address, displayName: displayName, comment: comment)
            }
        case .edit(let node) where node.kind == .server:
            ServerSheet(title: "Edit Server", node: node, action: "Save") { address, displayName, comment, state in
                state.update(node, name: address, displayName: displayName, comment: comment)
            }
        case .edit(let node):
            NameSheet(title: node.kind == .file ? "Rename File" : "Rename Group", label: "Name", initial: node.name, action: "Save") { name, state in
                state.update(node, name: name, displayName: "", comment: "")
            }
        case .credentials(let node):
            CredentialsSheet(node: node)
        }
    }
}

private struct SheetButtons: View {
    @EnvironmentObject private var state: AppState
    let action: String
    let canSubmit: Bool
    let submit: () -> Void

    var body: some View {
        HStack {
            Spacer()
            Button("Cancel", role: .cancel) { state.editor = nil }
                .keyboardShortcut(.cancelAction)
            Button(action, action: submit)
                .keyboardShortcut(.defaultAction)
                .disabled(!canSubmit)
        }
    }
}

private struct NameSheet: View {
    @EnvironmentObject private var state: AppState
    let title: String
    let label: String
    let action: String
    let perform: (String, AppState) -> Bool
    @State private var name: String
    @FocusState private var focused: Bool

    init(title: String, label: String, initial: String, action: String, perform: @escaping (String, AppState) -> Bool) {
        self.title = title
        self.label = label
        self.action = action
        self.perform = perform
        _name = State(initialValue: initial)
    }

    private var canSubmit: Bool { !name.trimmingCharacters(in: .whitespaces).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.headline)
            TextField(label, text: $name)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit(submit)
            SheetButtons(action: action, canSubmit: canSubmit, submit: submit)
        }
        .padding(20)
        .frame(width: 380)
        .onAppear { focused = true }
    }

    private func submit() {
        guard canSubmit else { return }
        if perform(name, state) { state.editor = nil }
    }
}

private struct ServerSheet: View {
    @EnvironmentObject private var state: AppState
    let title: String
    let action: String
    let perform: (String, String, String, AppState) -> Bool
    @State private var address: String
    @State private var displayName: String
    @State private var comment: String
    @FocusState private var addressFocused: Bool

    init(title: String, node: RDGNode?, action: String, perform: @escaping (String, String, String, AppState) -> Bool) {
        self.title = title
        self.action = action
        self.perform = perform
        _address = State(initialValue: node?.name ?? "")
        _displayName = State(initialValue: node?.displayName ?? "")
        _comment = State(initialValue: node?.comment ?? "")
    }

    private var canSubmit: Bool { !address.trimmingCharacters(in: .whitespaces).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.headline)
            Form {
                TextField("Address", text: $address, prompt: Text("Host name or IP address"))
                    .focused($addressFocused)
                TextField("Display name", text: $displayName, prompt: Text("Optional"))
                TextField("Comment", text: $comment, prompt: Text("Optional"))
            }
            .onSubmit(submit)
            Text("The account comes from the group it is in. To use a different one, choose Set Credentials… on the server afterwards.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            SheetButtons(action: action, canSubmit: canSubmit, submit: submit)
        }
        .padding(20)
        .frame(width: 440)
        .onAppear { addressFocused = true }
    }

    private func submit() {
        guard canSubmit else { return }
        if perform(address, displayName, comment, state) { state.editor = nil }
    }
}

/// Chooses what a server or group signs in as: its parent's account, or one of its own.
private struct CredentialsSheet: View {
    @EnvironmentObject private var state: AppState
    let node: RDGNode
    @State private var usesOwnAccount: Bool
    @State private var userName: String
    @State private var domain: String
    @State private var password = ""

    init(node: RDGNode) {
        self.node = node
        let own = node.logon != nil ? node.resolveLogon().logon : nil
        _usesOwnAccount = State(initialValue: node.logon != nil)
        _userName = State(initialValue: own?.userName ?? "")
        _domain = State(initialValue: own?.domain ?? "")
    }

    private var inheritedDescription: String {
        guard let parent = node.parent else { return "No account: ask when connecting" }
        if let logon = parent.resolveLogon().logon {
            return "Same as “\(parent.title)”: \(logon.account)"
        }
        return "Same as “\(parent.title)”: none set, ask when connecting"
    }

    private var canSubmit: Bool {
        !usesOwnAccount || !userName.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private var scope: String {
        if node.kind == .server { return "Applies to this server only." }
        let count = node.servers.count
        return "Applies to the \(count == 1 ? "1 server" : "\(count) servers") in “\(node.title)”, except any that set their own."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Credentials for “\(node.title)”").font(.headline)

            Picker("", selection: $usesOwnAccount) {
                Text(inheritedDescription).tag(false)
                Text("Use this account:").tag(true)
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()

            Form {
                TextField("User name", text: $userName)
                TextField("Domain", text: $domain, prompt: Text("Optional"))
                SecureField("Password", text: $password, prompt: Text("Optional"))
            }
            .disabled(!usesOwnAccount)
            .padding(.leading, 18)
            .onSubmit(submit)

            if usesOwnAccount {
                let known = state.accounts.map(\.logon)
                if !known.isEmpty {
                    Menu("Use an Account Already in ErgoRDP") {
                        ForEach(known, id: \.accountKey) { logon in
                            Button(logon.account) {
                                userName = logon.userName
                                domain = logon.domain
                            }
                        }
                    }
                    .fixedSize()
                    .padding(.leading, 18)
                }
            }

            Text("\(scope) A password typed here is saved in your Mac’s Keychain; leave it empty to keep the saved one, or to be asked when you connect.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            SheetButtons(action: "Save", canSubmit: canSubmit, submit: submit)
        }
        .padding(20)
        .frame(width: 460)
    }

    private func submit() {
        guard canSubmit else { return }
        let choice: LogonChoice = usesOwnAccount ? .account(userName: userName, domain: domain) : .inherit
        if state.setCredentials(for: node, choice: choice, password: usesOwnAccount ? password : "") {
            state.editor = nil
        }
    }
}
