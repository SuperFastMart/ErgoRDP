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
            let file = try RDGNode.newFile(name: name, at: unusedLibraryURL(forFileNamed: name))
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

    // MARK: Arranging

    /// Moves a group or server under `newParent`, in front of the child now at `index` there
    /// or at the end. Says why when it cannot.
    @discardableResult
    func move(_ node: RDGNode, to newParent: RDGNode, at index: Int? = nil) -> Bool {
        if let problem = node.moveProblem(to: newParent) {
            alert = AlertInfo(title: "“\(node.title)” cannot go there", message: problem)
            return false
        }
        let left = node.root
        let joinsAnotherGroup = node.parent !== newParent
        do {
            try node.move(to: newParent, at: index)
            // A server moved into a group signs in as that group does.
            if joinsAnotherGroup { try node.adoptInheritedAccount() }
            try newParent.save()
            if left !== newParent.root { try left.save() }
        } catch {
            alert = AlertInfo(title: "The change could not be saved", message: error.localizedDescription)
            treeChanged()
            return false
        }
        expanded.insert(newParent.id)
        selection = node.id
        treeChanged()
        return true
    }

    func canMoveUp(_ node: RDGNode) -> Bool {
        guard node.kind != .file, let siblings = node.parent?.children else { return false }
        return siblings.first !== node
    }

    func canMoveDown(_ node: RDGNode) -> Bool {
        guard node.kind != .file, let siblings = node.parent?.children else { return false }
        return siblings.last !== node
    }

    func moveUp(_ node: RDGNode) {
        guard canMoveUp(node), let parent = node.parent, let index = parent.children.firstIndex(where: { $0 === node }) else { return }
        move(node, to: parent, at: index - 1)
    }

    func moveDown(_ node: RDGNode) {
        guard canMoveDown(node), let parent = node.parent, let index = parent.children.firstIndex(where: { $0 === node }) else { return }
        move(node, to: parent, at: index + 2)
    }

    /// Everywhere else a group or server could go, in tree order.
    func moveDestinations(for node: RDGNode) -> [RDGNode] {
        guard node.kind != .file else { return [] }
        return files.flatMap(\.allNodes).filter { $0 !== node.parent && node.canMove(to: $0) }
    }

    func sortChildren(of node: RDGNode) {
        change(node) { node.sortChildren() }
    }

    /// Carries out a drop a moment after it lands, so the sidebar is not rebuilt while macOS
    /// is still finishing the drag.
    func finishDrop(of draggedID: UUID?, on targetID: UUID) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [self] in
            guard let dragged = node(draggedID), let target = node(targetID) else { return }
            drop(dragged, on: target)
        }
    }

    /// A group or server dragged onto another row. Onto a group or file: into it. Onto a
    /// server: in front of that server. A group dropped on a group that can only hold servers
    /// goes in front of it instead.
    @discardableResult
    func drop(_ dragged: RDGNode, on target: RDGNode) -> Bool {
        guard dragged !== target, dragged.kind != .file else { return false }
        if target.kind == .server || (dragged.kind == .group && !dragged.canMove(to: target) && !dragged.contains(target)) {
            guard let parent = target.parent, let index = parent.children.firstIndex(where: { $0 === target }),
                  dragged.kind == target.kind || target.kind == .group else {
                alert = AlertInfo(title: "“\(dragged.title)” cannot go there", message: "Drop a group onto a group or a connection file.")
                return false
            }
            return move(dragged, to: parent, at: index)
        }
        return move(dragged, to: target)
    }

    // MARK: Accounts

    /// Sets what a node signs in as and, if a password was typed, saves it for that account.
    /// With `clearingOverrides`, everything inside it that set an account of its own goes
    /// back to inheriting.
    func setCredentials(for node: RDGNode, choice: LogonChoice, password: String, clearingOverrides: Bool = false) -> Bool {
        let worked = change(node) {
            try node.setLogon(choice)
            if clearingOverrides { try node.clearLogonOverrides() }
        }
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
    @EnvironmentObject private var state: AppState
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
            CredentialsSheet(node: node, accounts: state.accountEntries.map(\.logon))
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

/// Chooses what a server or group signs in as: its parent's account, or one picked from the
/// accounts ErgoRDP knows, or a new one.
struct CredentialsSheet: View {
    @EnvironmentObject private var state: AppState
    let node: RDGNode
    /// Accounts to choose from, as they were when the sheet opened.
    private let accounts: [ResolvedLogon]
    private let overrides: [RDGNode]

    private static let newAccount = "\u{0}new"

    @State private var usesOwnAccount: Bool
    /// An account key, or `newAccount`.
    @State private var picked: String
    @State private var userName = ""
    @State private var domain = ""
    @State private var password = ""
    @State private var clearOverrides = false

    init(node: RDGNode, accounts: [ResolvedLogon]) {
        self.node = node
        self.overrides = node.logonOverrides
        let own = node.logon != nil ? node.resolveLogon().logon : nil
        var known = accounts
        if let own, !known.contains(where: { $0.accountKey == own.accountKey }) { known.insert(own, at: 0) }
        self.accounts = known
        _usesOwnAccount = State(initialValue: node.logon != nil)
        _picked = State(initialValue: own?.accountKey ?? known.first?.accountKey ?? Self.newAccount)
    }

    private var inheritedDescription: String {
        guard let parent = node.parent else { return "No account: ask when connecting" }
        if let logon = parent.resolveLogon().logon {
            return "Same as “\(parent.title)”: \(logon.account)"
        }
        return "Same as “\(parent.title)”: none set, ask when connecting"
    }

    /// The account the sheet would set.
    private var chosen: ResolvedLogon? {
        if picked == Self.newAccount {
            let name = userName.trimmingCharacters(in: .whitespaces)
            return name.isEmpty ? nil : ResolvedLogon(userName: name, domain: domain.trimmingCharacters(in: .whitespaces))
        }
        return accounts.first { $0.accountKey == picked }
    }

    private var canSubmit: Bool { !usesOwnAccount || chosen != nil }

    private var scope: String {
        if node.kind == .server { return "Applies to this server only." }
        let count = node.servers.count
        return "Applies to the \(count == 1 ? "1 server" : "\(count) servers") in “\(node.title)”, except any that set their own."
    }

    private var overridesLabel: String {
        let names = overrides.prefix(3).map(\.title).joined(separator: ", ")
        let rest = overrides.count > 3 ? " and \(overrides.count - 3) more" : ""
        return overrides.count == 1
            ? "Also remove the account set on \(names)"
            : "Also remove the accounts set on \(overrides.count) items inside: \(names)\(rest)"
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

            VStack(alignment: .leading, spacing: 10) {
                Picker("Account", selection: $picked) {
                    ForEach(accounts, id: \.accountKey) { logon in
                        Text(logon.account).tag(logon.accountKey)
                    }
                    if !accounts.isEmpty { Divider() }
                    Text("New account…").tag(Self.newAccount)
                }
                .labelsHidden()
                .fixedSize()

                if picked == Self.newAccount {
                    Form {
                        TextField("User name", text: $userName)
                        TextField("Domain", text: $domain, prompt: Text("Optional"))
                    }
                    .onSubmit(submit)
                }

                HStack(spacing: 8) {
                    Text("Password")
                    SecureField("Password", text: $password, prompt: Text(passwordPrompt))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 230)
                        .onSubmit(submit)
                    if let chosen, state.hasSavedPassword(chosen) {
                        Label("Saved in Keychain", systemImage: "checkmark.circle.fill")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .disabled(!usesOwnAccount)
            .padding(.leading, 20)

            if !overrides.isEmpty {
                Toggle(overridesLabel, isOn: $clearOverrides)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text("\(scope) Passwords are kept in your Mac’s Keychain.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            SheetButtons(action: "Save", canSubmit: canSubmit, submit: submit)
        }
        .padding(20)
        .frame(width: 480)
    }

    private var passwordPrompt: String {
        if let chosen, state.hasSavedPassword(chosen) { return "Leave empty to keep" }
        return "Optional: asked when you connect"
    }

    private func submit() {
        guard canSubmit else { return }
        var choice = LogonChoice.inherit
        if usesOwnAccount, let chosen { choice = .account(userName: chosen.userName, domain: chosen.domain) }
        if state.setCredentials(for: node, choice: choice, password: usesOwnAccount ? password : "", clearingOverrides: clearOverrides) {
            state.editor = nil
        }
    }
}
