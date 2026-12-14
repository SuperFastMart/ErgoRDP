import SwiftUI
import ErgoRDPCore
import UniformTypeIdentifiers

struct ContentView: View {
    @EnvironmentObject private var state: AppState

    var body: some View {
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 220, ideal: 290, max: 480)
        } detail: {
            DetailView()
                .background {
                    // Remember how much room a session has, so a new one can ask for a remote
                    // desktop of exactly that size.
                    GeometryReader { geometry in
                        Color.clear
                            .onAppear { state.sessionAreaSize = sessionArea(in: geometry.size) }
                            .onChange(of: geometry.size) { _, size in state.sessionAreaSize = sessionArea(in: size) }
                    }
                }
        }
        .toolbar {
            ToolbarItemGroup {
                Menu {
                    Button("New Server…") { state.requestNewServer() }
                    Button("New Group…") { state.requestNewGroup() }
                    Divider()
                    Button("New Connection File…") { state.editor = .newFile }
                    Button("Import RDCMan File…") { state.chooseFilesToImport() }
                    Button("Import from Windows App…") { state.importFromWindowsApp() }
                } label: {
                    Label("Add", systemImage: "plus")
                }
                .help("Add a server, group or file")

                Button {
                    if let node = state.selectedNode { state.connect(node) }
                } label: {
                    Label("Connect", systemImage: "play.fill")
                }
                .help("Connect to the selected server, or to every server in the selected group")
                .disabled(state.selectedNode == nil)

                Button {
                    if let node = state.selectedNode { state.disconnect(node) }
                } label: {
                    Label("Disconnect", systemImage: "stop.fill")
                }
                .help("Disconnect the selected server or group")
                .disabled(state.selectedNode.map { state.liveSessionCount(in: $0) == 0 } ?? true)
            }
        }
        .sheet(item: $state.prompt) { prompt in
            PasswordSheet(prompt: prompt)
                .interactiveDismissDisabled()
        }
        .alert(
            state.alert?.title ?? "",
            isPresented: Binding(get: { state.alert != nil }, set: { if !$0 { state.alert = nil } }),
            presenting: state.alert
        ) { _ in
            Button("OK") { state.alert = nil }
        } message: { alert in
            Text(alert.message)
        }
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(AppState.canImport)
            guard !files.isEmpty else { return false }
            state.importAny(files)
            return true
        }
    }
}

private func sessionArea(in size: CGSize) -> CGSize {
    CGSize(width: size.width, height: max(0, size.height - SessionPane.barHeight))
}

// MARK: - Sidebar

struct SidebarView: View {
    @EnvironmentObject private var state: AppState

    var body: some View {
        List(selection: $state.selection) {
            if state.searchText.trimmingCharacters(in: .whitespaces).isEmpty {
                ForEach(state.files) { file in
                    NodeRow(node: file)
                }
            } else {
                ForEach(state.searchResults) { server in
                    NodeLabel(node: server, showPath: true)
                        .tag(server.id)
                }
            }
        }
        .listStyle(.sidebar)
        .searchable(text: $state.searchText, placement: .sidebar, prompt: "Find a server")
        .sheet(item: $state.editor) { request in
            EditorSheet(request: request)
        }
        .sheet(item: $state.windowsAppImport) { found in
            WindowsAppImportSheet(library: found.library, known: found.known)
        }
        .contextMenu(forSelectionType: UUID.self) { ids in
            if let node = state.node(ids.first) {
                NodeMenu(node: node)
            }
        } primaryAction: { ids in
            // Double-click or Return.
            guard let node = state.node(ids.first) else { return }
            if node.kind == .server {
                state.connect(node)
            } else {
                state.expansion(of: node).wrappedValue.toggle()
            }
        }
        .overlay {
            if state.files.isEmpty {
                Text("No files yet")
                    .foregroundStyle(.secondary)
            }
        }
    }
}

struct NodeRow: View {
    @EnvironmentObject private var state: AppState
    let node: RDGNode

    /// What a dragged row carries: its own id, so a drop knows what was dragged. Declared on
    /// the row itself, not on its label, so the sidebar starts the drag; a drag started by
    /// the label stopped working after the first move. Connection files stay where they are.
    private var dragProvider: NSItemProvider? {
        guard node.kind != .file else { return nil }
        state.draggedNodeID = node.id
        let id = Data(node.id.uuidString.utf8)
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: UTType.ergoNode.identifier, visibility: .all) { finish in
            finish(id, nil)
            return nil
        }
        return provider
    }

    var body: some View {
        if node.kind == .server {
            NodeLabel(node: node)
                .tag(node.id)
                .itemProvider { dragProvider }
        } else {
            DisclosureGroup(isExpanded: state.expansion(of: node)) {
                ForEach(node.children) { child in
                    NodeRow(node: child)
                }
            } label: {
                NodeLabel(node: node)
            }
            .tag(node.id)
            .itemProvider { dragProvider }
        }
    }
}

struct NodeLabel: View {
    @EnvironmentObject private var state: AppState
    let node: RDGNode
    var showPath = false
    @State private var isDropTarget = false

    var body: some View {
        let _ = state.treeRevision
        row
            .padding(.vertical, 1)
            .background(isDropTarget ? Color.accentColor.opacity(0.25) : Color.clear, in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
            .onDrop(of: [.ergoNode], isTargeted: $isDropTarget) { providers in
                guard !showPath else { return false }
                let noted = state.draggedNodeID
                state.draggedNodeID = nil
                let target = node.id
                let type = UTType.ergoNode.identifier
                guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(type) }) else {
                    guard noted != nil else { return false }
                    state.finishDrop(of: noted, on: target)
                    return true
                }
                _ = provider.loadDataRepresentation(forTypeIdentifier: type) { data, _ in
                    let carried = data.flatMap { String(data: $0, encoding: .utf8) }.flatMap(UUID.init(uuidString:))
                    Task { @MainActor in AppState.shared.finishDrop(of: carried ?? noted, on: target) }
                }
                return true
            }
    }

    /// Shown on anything that names its own account instead of inheriting one.
    private var ownAccount: String? {
        guard node.logon != nil else { return nil }
        if let logon = node.resolveLogon().logon { return "Signs in as \(logon.account), set here" }
        return "Sets an account of its own"
    }

    private var row: some View {
        HStack(spacing: 6) {
            Label {
                VStack(alignment: .leading, spacing: 1) {
                    Text(node.title)
                        .lineLimit(1)
                    if showPath {
                        Text(node.path.dropLast().joined(separator: " › "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            } icon: {
                Image(systemName: icon)
            }
            Spacer(minLength: 4)
            if let ownAccount {
                Image(systemName: "key.fill")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .help(ownAccount)
            }
            if node.kind == .server {
                StatusDot(status: SessionStatus(state: state, server: node))
            } else {
                let live = state.liveSessionCount(in: node)
                if live > 0 {
                    Text("\(live)")
                        .font(.caption.monospacedDigit())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(.green.opacity(0.25), in: Capsule())
                        .help(live == 1 ? "1 session open" : "\(live) sessions open")
                }
            }
        }
    }

    private var icon: String {
        switch node.kind {
        case .file: return "tray.full"
        case .group: return "folder"
        case .server: return "desktopcomputer"
        }
    }
}

struct NodeMenu: View {
    @EnvironmentObject private var state: AppState
    let node: RDGNode

    var body: some View {
        let live = state.liveSessionCount(in: node)
        if node.kind == .server {
            if live > 0 {
                Button("Bring Session to Front") { state.bringToFront(node) }
                Button("Disconnect") { state.disconnect(node) }
            } else {
                Button("Connect") { state.connect(node) }
            }
            Divider()
            Button("Edit…") { state.editor = .edit(node) }
            SignInAsMenu(node: node)
            Button("Copy Address") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(node.name, forType: .string)
            }
            Divider()
            ArrangeItems(node: node)
            Divider()
            Button("Delete…") { state.delete(node) }
        } else {
            Button("Connect All (\(node.servers.count))") { state.connect(node) }
                .disabled(node.servers.isEmpty)
            Button("Disconnect All") { state.disconnect(node) }
                .disabled(live == 0)
            Divider()
            Button("New Server…") { state.requestNewServer(in: node) }
                .disabled(!node.canAddServer)
            Button("New Group…") { state.requestNewGroup(in: node) }
                .disabled(!node.canAddGroup)
            Divider()
            Button("Rename…") { state.editor = .edit(node) }
            SignInAsMenu(node: node)
            Divider()
            ArrangeItems(node: node)
            Divider()
            if node.kind == .file {
                Button("Export…") { state.exportFile(node) }
                Button("Remove “\(node.title)” from ErgoRDP") { state.remove(file: node) }
            } else {
                Button("Delete…") { state.delete(node) }
            }
        }
    }
}

/// Picks what a group or server signs in as without opening a sheet.
struct SignInAsMenu: View {
    @EnvironmentObject private var state: AppState
    let node: RDGNode

    var body: some View {
        let own = node.logon != nil ? node.resolveLogon().logon?.accountKey : nil
        Menu("Sign In As") {
            Toggle(inherited, isOn: Binding(
                get: { node.logon == nil },
                set: { _ in _ = state.setCredentials(for: node, choice: .inherit, password: "") }))
            Divider()
            ForEach(state.accountEntries) { entry in
                Toggle(entry.logon.account, isOn: Binding(
                    get: { own == entry.logon.accountKey },
                    set: { _ in
                        _ = state.setCredentials(
                            for: node, choice: .account(userName: entry.logon.userName, domain: entry.logon.domain), password: "")
                    }))
            }
            Divider()
            Button("Other…") { state.editor = .credentials(node) }
        }
    }

    private var inherited: String {
        guard let parent = node.parent else { return "No Account (Ask When Connecting)" }
        if let logon = parent.resolveLogon().logon { return "Same as “\(parent.title)” (\(logon.account))" }
        return "Same as “\(parent.title)” (None)"
    }
}

/// Move Up, Move Down, Move to, and for groups Sort by Name.
struct ArrangeItems: View {
    @EnvironmentObject private var state: AppState
    let node: RDGNode

    var body: some View {
        if node.kind != .file {
            Button("Move Up") { state.moveUp(node) }
                .disabled(!state.canMoveUp(node))
            Button("Move Down") { state.moveDown(node) }
                .disabled(!state.canMoveDown(node))
            let destinations = state.moveDestinations(for: node)
            Menu("Move to") {
                ForEach(destinations) { destination in
                    Button(destination.path.joined(separator: " › ")) { state.move(node, to: destination) }
                }
            }
            .disabled(destinations.isEmpty)
        }
        if node.kind != .server {
            Button("Sort by Name") { state.sortChildren(of: node) }
                .disabled(node.children.count < 2)
        }
    }
}

// MARK: - Session status

enum SessionStatus: Equatable {
    case idle
    case waiting
    case connecting
    case certificateQuestion
    case connected
    case ended(String)
    case failed(String)

    @MainActor
    init(state: AppState, server: RDGNode) {
        if let info = state.sessions[server.id] {
            switch info.state {
            case .connecting: self = info.certificateQuestion ? .certificateQuestion : .connecting
            case .connected: self = .connected
            case .ended(let message): self = state.isWaiting(server) ? .waiting : .ended(message)
            case .failed(let message): self = state.isWaiting(server) ? .waiting : .failed(message)
            }
        } else {
            self = state.isWaiting(server) ? .waiting : .idle
        }
    }

    var label: String {
        switch self {
        case .idle: return "Not connected"
        case .waiting: return "Waiting for the first sign-in with this account"
        case .connecting: return "Connecting…"
        case .certificateQuestion: return "This server’s certificate has changed. Answer the question in its session window."
        case .connected: return "Connected"
        case .ended(let message): return message
        case .failed(let message): return message
        }
    }

    var color: Color {
        switch self {
        case .idle, .ended: return .secondary.opacity(0.0)
        case .waiting: return .secondary
        case .connecting: return .yellow
        case .certificateQuestion: return .orange
        case .connected: return .green
        case .failed: return .red
        }
    }
}

struct StatusDot: View {
    let status: SessionStatus

    var body: some View {
        Circle()
            .fill(status.color)
            .frame(width: 8, height: 8)
            .help(status.label)
            .accessibilityLabel(status.label)
    }
}
