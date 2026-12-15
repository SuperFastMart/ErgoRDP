import SwiftUI
import ErgoRDPCore

/// Asks for one account's password, then connects the servers that were waiting on it.
struct PasswordSheet: View {
    @EnvironmentObject private var state: AppState
    let prompt: PasswordPrompt
    @State private var password = ""
    @State private var save = true
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Password for \(prompt.logon.account)")
                .font(.headline)
            if let reason = prompt.reason {
                Label(reason, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(explanation)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            SecureField("Password", text: $password)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit(submit)

            Toggle("Save in my Mac’s Keychain", isOn: $save)

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { state.cancelPrompt() }
                    .keyboardShortcut(.cancelAction)
                Button(prompt.servers.isEmpty ? "Save" : "Connect", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(password.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 420)
        .onAppear { focused = true }
    }

    private var explanation: String {
        switch prompt.servers.count {
        case 0: return "Used for every server that signs in with this account."
        case 1: return "To connect to \(prompt.servers[0].titleAndAddress)."
        default:
            let shown = prompt.servers.prefix(4).map(\.titleAndAddress).joined(separator: ", ")
            let rest = prompt.servers.count > 4 ? " and \(prompt.servers.count - 4) more" : ""
            return "To connect to \(prompt.servers.count) servers: \(shown)\(rest). ErgoRDP signs in to one first and opens the rest only once that works, so a mistyped password cannot lock the account."
        }
    }

    private func submit() {
        guard !password.isEmpty else { return }
        state.submitPrompt(prompt, password: password, save: save)
    }
}

struct SettingsView: View {
    /// Which pane is showing; set before opening Settings to land on one.
    @AppStorage("settingsTab") private var tab = "accounts"

    var body: some View {
        TabView(selection: $tab) {
            AccountsSettings()
                .tabItem { Label("Accounts", systemImage: "key") }
                .tag("accounts")
            GeneralSettings()
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag("general")
        }
        .frame(width: 600, height: 560)
    }
}

/// Every account ErgoRDP knows: where it is set, how much uses it, and its password.
struct AccountsSettings: View {
    @EnvironmentObject private var state: AppState
    @State private var editing: EditedAccount?
    @State private var adding = false

    struct EditedAccount: Identifiable {
        let logon: ResolvedLogon
        var id: String { logon.accountKey }
    }

    var body: some View {
        let _ = state.credentialsRevision
        let _ = state.treeRevision
        let accounts = state.accountEntries
        VStack(alignment: .leading, spacing: 10) {
            if accounts.isEmpty {
                Spacer()
                Text("No accounts yet. Add one here, or set one on a group with Set Credentials….")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                Spacer()
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(Array(accounts.enumerated()), id: \.element.id) { index, entry in
                            if index > 0 { Divider() }
                            AccountRow(entry: entry) { editing = EditedAccount(logon: entry.logon) }
                        }
                    }
                    .padding(.horizontal, 12)
                }
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.separator))
            }
            HStack(alignment: .firstTextBaseline) {
                Button("Add Account…") { adding = true }
                Spacer()
                Text("Passwords are kept in your Mac’s Keychain, never in a connection file.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .sheet(item: $editing) { account in
            SetPasswordSheet(logon: account.logon) { editing = nil }
        }
        .sheet(isPresented: $adding) {
            AddAccountSheet { adding = false }
        }
    }
}

private struct AccountRow: View {
    @EnvironmentObject private var state: AppState
    let entry: AccountEntry
    let setPassword: () -> Void

    var body: some View {
        let saved = state.hasSavedPassword(entry.logon)
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: saved ? "key.fill" : "key")
                .foregroundStyle(saved ? Color.accentColor : Color.secondary)
                .frame(width: 18)
                .padding(.top, 2)
                .help(saved ? "Password saved" : "No password saved")
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.logon.account)
                    .font(.body.monospaced())
                    .textSelection(.enabled)
                Text(usage(saved: saved))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if !entry.setOn.isEmpty {
                    // Where the account is named; a click shows that place in the main window.
                    HStack(spacing: 4) {
                        Text("Set on")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        let shown = Array(entry.setOn.prefix(3))
                        ForEach(Array(shown.enumerated()), id: \.element.id) { index, node in
                            Button(node.title) { state.selection = node.id }
                                .buttonStyle(.link)
                                .font(.callout)
                                .help(node.path.joined(separator: " › "))
                            if index < shown.count - 1 {
                                Text("·").foregroundStyle(.secondary)
                            }
                        }
                        if entry.setOn.count > 3 {
                            Text("and \(entry.setOn.count - 3) more")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .lineLimit(1)
                }
            }
            Spacer()
            Button(saved ? "Change Password…" : "Set Password…", action: setPassword)
            if entry.serverCount == 0 && entry.setOn.isEmpty {
                Button("Remove") { state.removeAccount(entry.logon) }
                    .help("Take this account off the list and forget its password")
            } else {
                Button("Forget Password") { state.forgetPassword(for: entry.logon) }
                    .disabled(!saved)
            }
        }
        .controlSize(.small)
        .padding(.vertical, 9)
    }

    private func usage(saved: Bool) -> String {
        let servers: String
        switch entry.serverCount {
        case 0: servers = "Not used by any server"
        case 1: servers = "1 server"
        default: servers = "\(entry.serverCount) servers"
        }
        return "\(servers) · \(saved ? "password saved" : "no password saved")"
    }
}

/// Adds an account before anything uses it, so it can be picked for a group later.
private struct AddAccountSheet: View {
    @EnvironmentObject private var state: AppState
    let done: () -> Void
    @State private var userName = ""
    @State private var domain = ""
    @State private var password = ""
    @FocusState private var focused: Bool

    private var canSubmit: Bool { !userName.trimmingCharacters(in: .whitespaces).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Add Account").font(.headline)
            Form {
                TextField("User name", text: $userName)
                    .focused($focused)
                TextField("Domain", text: $domain, prompt: Text("Optional"))
                SecureField("Password", text: $password, prompt: Text("Optional"))
            }
            .onSubmit(submit)
            Text("Pick it for a group or server with Set Credentials….")
                .font(.callout)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: done)
                    .keyboardShortcut(.cancelAction)
                Button("Add", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSubmit)
            }
        }
        .padding(20)
        .frame(width: 400)
        .onAppear { focused = true }
    }

    private func submit() {
        guard canSubmit else { return }
        state.addAccount(userName: userName, domain: domain, password: password)
        done()
    }
}

struct SetPasswordSheet: View {
    @EnvironmentObject private var state: AppState
    let logon: ResolvedLogon
    let done: () -> Void
    @State private var password = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Password for \(logon.account)")
                .font(.headline)
            SecureField("Password", text: $password)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit(save)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: done)
                    .keyboardShortcut(.cancelAction)
                Button("Save", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(password.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 380)
        .onAppear { focused = true }
    }

    private func save() {
        guard !password.isEmpty else { return }
        state.setPassword(password, for: logon, save: true)
        done()
    }
}

struct GeneralSettings: View {
    @EnvironmentObject private var state: AppState
    @ObservedObject private var updater = Updater.shared
    @AppStorage("fullResolution") private var fullResolution = true
    @AppStorage("shareClipboard") private var shareClipboard = true
    @AppStorage("fileClipboard") private var fileClipboard = false
    @AppStorage("askNewCertificates") private var askNewCertificates = false
    @AppStorage("connectionDetails") private var connectionDetails = true
    /// Servers allowed older encryption, one address per line (see AppState.offerOlderEncryption).
    @AppStorage("olderEncryptionServers") private var olderEncryptionServers = ""

    var body: some View {
        Form {
            Section("Updates") {
                if updater.isAvailable {
                    Toggle("Check for updates automatically", isOn: Binding(
                        get: { updater.checksAutomatically }, set: { updater.checksAutomatically = $0 }))
                    Toggle("Download and install updates automatically", isOn: Binding(
                        get: { updater.installsAutomatically }, set: { updater.installsAutomatically = $0 }))
                        .disabled(!updater.checksAutomatically)
                    HStack {
                        Text("ErgoRDP \(updater.version)")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Check Now") { updater.checkForUpdates() }
                            .disabled(!updater.canCheck)
                    }
                } else {
                    Text("This copy was built from source, so it does not update itself.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            Section("Clipboard") {
                Toggle("Share the clipboard with sessions", isOn: $shareClipboard)
                Toggle("Copy and paste files as well as text", isOn: $fileClipboard)
                    .disabled(!shareClipboard)
                Text("Shared only with the session in front. A server can read what it is offered without you pasting.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Section("Security") {
                Toggle("Ask before trusting a server’s certificate the first time", isOn: $askNewCertificates)
                Text("ErgoRDP always asks if a server’s certificate changes.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Older encryption")
                        Text(olderEncryptionServers.isEmpty
                            ? "ErgoRDP asks before connecting to a server that needs it. None is allowed yet."
                            : "Always allowed for: " + olderEncryptionServers.split(separator: "\n").joined(separator: ", "))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Forget") { olderEncryptionServers = "" }
                        .disabled(olderEncryptionServers.isEmpty)
                }
            }
            Section("Display") {
                Toggle("Use the full resolution of Retina displays", isOn: $fullResolution)
                Text("Turn off if a server shows everything very small.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Section("Troubleshooting") {
                Toggle("Show FreeRDP’s messages in the connection log", isOn: $connectionDetails)
                Text("A server’s connection log then lists each thing FreeRDP reported while connecting, such as the address it could not reach. Useful when a connection fails and the reason is not clear.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        // These take effect when a session starts, so offer to restart the open ones.
        .onChange(of: shareClipboard) { _, _ in state.offerReconnectForNewSetting() }
        .onChange(of: fileClipboard) { _, _ in state.offerReconnectForNewSetting() }
    }
}
