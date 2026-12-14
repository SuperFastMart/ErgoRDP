import SwiftUI
import ErgoRDPCore

struct DetailView: View {
    @EnvironmentObject private var state: AppState

    var body: some View {
        if let node = state.selectedNode, node.kind == .server, let sessionView = state.sessionView(for: node) {
            SessionPane(server: node, sessionView: sessionView)
                .id(node.id)
        } else if let node = state.selectedNode {
            ScrollView {
                Group {
                    if node.kind == .server {
                        ServerDetail(server: node)
                    } else {
                        GroupDetail(group: node)
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .id(node.id)
        } else if state.files.isEmpty {
            ContentUnavailableView {
                Label("Import your connections", systemImage: "square.and.arrow.down")
            } description: {
                Text("ErgoRDP reads Remote Desktop Connection Manager (.rdg) files and PCs exported from Windows App (.rdp).\nDrop them here, choose them, or start from scratch.")
            } actions: {
                Button("Import RDCMan File…") { state.chooseFilesToImport() }
                    .buttonStyle(.borderedProminent)
                Button("Import from Windows App…") { state.chooseWindowsAppFilesToImport() }
                Button("Start a New File…") { state.editor = .newFile }
            }
        } else {
            ContentUnavailableView(
                "Select a server",
                systemImage: "desktopcomputer",
                description: Text("Double-click a server to connect.")
            )
        }
    }
}

// MARK: - Session

/// A server's remote desktop, filling the detail area, under a slim bar of controls.
struct SessionPane: View {
    @EnvironmentObject private var state: AppState
    let server: RDGNode
    let sessionView: SessionView

    /// Height of the control bar plus its divider; the session gets the rest.
    static let barHeight: CGFloat = 41

    var body: some View {
        let status = SessionStatus(state: state, server: server)
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                StatusDot(status: status)
                Text(server.title)
                    .font(.headline)
                    .lineLimit(1)
                if let account = server.resolveLogon().logon?.account {
                    Text(account)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button("Ctrl+Alt+Del") { state.sendCtrlAltDelete(to: server) }
                    .disabled(status != .connected)
                    .help("Send Ctrl+Alt+Delete to the remote machine")
                Button("Disconnect") { state.disconnect(server) }
            }
            .padding(.horizontal, 12)
            .frame(height: Self.barHeight - 1)
            Divider()
            SessionContainer(sessionView: sessionView)
                .overlay {
                    if status == .connecting {
                        ProgressView("Connecting…")
                            .controlSize(.large)
                            .padding(24)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                    }
                }
        }
    }
}

// MARK: - Server

struct ServerDetail: View {
    @EnvironmentObject private var state: AppState
    let server: RDGNode
    @State private var showingLog = false

    var body: some View {
        let status = SessionStatus(state: state, server: server)
        let info = state.sessions[server.id]

        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Image(systemName: "desktopcomputer")
                    .font(.title)
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 4) {
                    Text(server.title)
                        .font(.title.weight(.semibold))
                        .textSelection(.enabled)
                    Text(server.path.dropLast().joined(separator: " › "))
                        .foregroundStyle(.secondary)
                }
            }

            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 10) {
                GridRow {
                    FieldName("Address")
                    Text(addressText)
                        .font(.body.monospaced())
                        .textSelection(.enabled)
                }
                if let comment = server.comment, !comment.isEmpty {
                    GridRow {
                        FieldName("Comment")
                        Text(comment).textSelection(.enabled)
                    }
                }
                GridRow {
                    FieldName("Signs in as")
                    LogonSummary(node: server)
                }
                if let gateway = server.effective(\.gateway)?.value, gateway.enabled, !gateway.hostName.isEmpty {
                    GridRow {
                        FieldName("Gateway")
                        Text(gateway.hostName).font(.body.monospaced())
                    }
                }
                if server.effective(\.connection)?.value.connectToConsole == true {
                    GridRow {
                        FieldName("Session")
                        Text("Console (admin) session")
                    }
                }
                GridRow {
                    FieldName("Status")
                    HStack(spacing: 8) {
                        if status != .idle, !isEnded(status) {
                            StatusDot(status: status)
                        }
                        Text(status.label)
                            .foregroundStyle(isFailed(status) ? Color.red : Color.primary)
                            .textSelection(.enabled)
                    }
                }
            }

            HStack(spacing: 10) {
                if info?.isLive == true {
                    Button("Bring to Front") { state.bringToFront(server) }
                        .buttonStyle(.borderedProminent)
                    Button("Disconnect") { state.disconnect(server) }
                } else {
                    Button("Connect") { state.connect(server) }
                        .buttonStyle(.borderedProminent)
                        .disabled(status == .waiting)
                    if info?.authFailure != nil {
                        Button("Enter Password Again…") { state.reenterPassword(for: server) }
                    }
                }
                Button("Edit…") { state.editor = .edit(server) }
                Button("Set Credentials…") { state.editor = .credentials(server) }
            }
            .controlSize(.large)

            if let info, !info.log.isEmpty {
                DisclosureGroup("Connection log", isExpanded: $showingLog) {
                    ScrollView(.horizontal) {
                        Text(info.log.suffix(120).joined(separator: "\n"))
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
                    .padding(.top, 6)
                }
            }
        }
    }

    private var addressText: String {
        if let port = server.effective(\.connection)?.value.port, port != 3389 {
            return "\(server.name):\(port)"
        }
        return server.name
    }

    private func isFailed(_ status: SessionStatus) -> Bool {
        if case .failed = status { return true }
        return false
    }

    private func isEnded(_ status: SessionStatus) -> Bool {
        if case .ended = status { return true }
        return false
    }
}

struct FieldName: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .foregroundStyle(.secondary)
            .gridColumnAlignment(.trailing)
    }
}

/// "EXAMPLE\admin — set on group X · password saved"
struct LogonSummary: View {
    @EnvironmentObject private var state: AppState
    let node: RDGNode

    var body: some View {
        // Re-read the keychain state whenever a password changes.
        let _ = state.credentialsRevision
        switch node.resolveLogon() {
        case .resolved(let logon):
            VStack(alignment: .leading, spacing: 3) {
                Text(logon.account)
                    .font(.body.monospaced())
                    .textSelection(.enabled)
                Text(detail(for: logon))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        case .missingProfile(let name, let owner):
            VStack(alignment: .leading, spacing: 3) {
                Label("Credential profile “\(name)” is not in this file", systemImage: "exclamationmark.triangle")
                Text("It is referenced on “\(owner)”. You will be asked for a user name and password when connecting.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        case .none:
            Text(node.kind == .server ? "No account set. You will be asked when connecting." : "No account set for this group.")
                .foregroundStyle(.secondary)
        }
    }

    private func detail(for logon: ResolvedLogon) -> String {
        let origin = logon.inherited ? "Inherited from “\(logon.definedOn)”" : "Set here"
        let saved = state.hasSavedPassword(logon) ? "password saved in Keychain" : "password not saved yet"
        return "\(origin) · \(saved)"
    }
}

// MARK: - Group

struct GroupDetail: View {
    @EnvironmentObject private var state: AppState
    let group: RDGNode

    var body: some View {
        let servers = group.servers
        let live = state.liveSessionCount(in: group)

        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Image(systemName: group.kind == .file ? "tray.full" : "folder")
                    .font(.title)
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 4) {
                    Text(group.title)
                        .font(.title.weight(.semibold))
                    Text(summary(count: servers.count, live: live))
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 10) {
                Button("Connect All") { state.connect(group) }
                    .buttonStyle(.borderedProminent)
                    .disabled(servers.isEmpty || live == servers.count)
                Button("Disconnect All") { state.disconnect(group) }
                    .disabled(live == 0)
                Menu("Add") {
                    Button("New Server…") { state.requestNewServer(in: group) }
                        .disabled(!group.canAddServer)
                    Button("New Group…") { state.requestNewGroup(in: group) }
                        .disabled(!group.canAddGroup)
                }
                .fixedSize()
                Button("Set Credentials…") { state.editor = .credentials(group) }
            }
            .controlSize(.large)

            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 10) {
                GridRow {
                    FieldName("Signs in as")
                    LogonSummary(node: group)
                }
            }

            if servers.isEmpty {
                Text("This group has no servers.")
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(servers.enumerated()), id: \.element.id) { index, server in
                        if index > 0 { Divider() }
                        ServerRow(server: server, relativeTo: group)
                    }
                }
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private func summary(count: Int, live: Int) -> String {
        let servers = count == 1 ? "1 server" : "\(count) servers"
        return live > 0 ? "\(servers) · \(live) connected" : servers
    }
}

struct ServerRow: View {
    @EnvironmentObject private var state: AppState
    let server: RDGNode
    let relativeTo: RDGNode

    var body: some View {
        let status = SessionStatus(state: state, server: server)
        HStack(spacing: 12) {
            StatusDot(status: status)
            VStack(alignment: .leading, spacing: 2) {
                Text(server.title)
                Text(subtitle(status))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if state.sessions[server.id]?.isLive == true {
                Button("Disconnect") { state.disconnect(server) }
            } else {
                Button("Connect") { state.connect(server) }
                    .disabled(status == .waiting)
            }
            Button {
                state.selection = server.id
            } label: {
                Image(systemName: "chevron.right")
            }
            .buttonStyle(.borderless)
            .help("Show this server")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { state.connect(server) }
    }

    private func subtitle(_ status: SessionStatus) -> String {
        var parts: [String] = []
        if server.title != server.name { parts.append(server.name) }
        // Show which subgroup a server sits in when the list spans several.
        let subgroup = server.path.dropFirst(relativeTo.path.count).dropLast()
        if !subgroup.isEmpty { parts.append(subgroup.joined(separator: " › ")) }
        if let account = server.resolveLogon().logon?.account { parts.append(account) }
        if status != .idle { parts.append(status.label) }
        return parts.joined(separator: " · ")
    }
}
