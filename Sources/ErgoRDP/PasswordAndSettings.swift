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
        case 1: return "To connect to \(prompt.servers[0].title)."
        default:
            return "To connect to \(prompt.servers.count) servers. ErgoRDP signs in to one first and opens the rest only once that works, so a mistyped password cannot lock the account."
        }
    }

    private func submit() {
        guard !password.isEmpty else { return }
        state.submitPrompt(prompt, password: password, save: save)
    }
}

struct SettingsView: View {
    var body: some View {
        TabView {
            CredentialsSettings()
                .tabItem { Label("Accounts", systemImage: "key") }
            GeneralSettings()
                .tabItem { Label("General", systemImage: "gearshape") }
        }
        .frame(width: 560, height: 560)
    }
}

struct CredentialsSettings: View {
    @EnvironmentObject private var state: AppState
    @State private var editing: EditedAccount?

    struct EditedAccount: Identifiable {
        let logon: ResolvedLogon
        var id: String { logon.accountKey }
    }

    var body: some View {
        let _ = state.credentialsRevision
        let accounts = state.accounts
        VStack(alignment: .leading, spacing: 10) {
            if accounts.isEmpty {
                Spacer()
                Text("Accounts used by your imported files appear here.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                Spacer()
            } else {
                List(accounts, id: \.logon.accountKey) { entry in
                    let saved = state.hasSavedPassword(entry.logon)
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.logon.account)
                                .font(.body.monospaced())
                            Text("\(entry.serverCount == 1 ? "1 server" : "\(entry.serverCount) servers") · \(saved ? "password saved" : "no password saved")")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(saved ? "Change…" : "Set Password…") { editing = EditedAccount(logon: entry.logon) }
                        Button("Forget") { state.forgetPassword(for: entry.logon) }
                            .disabled(!saved)
                    }
                    .padding(.vertical, 3)
                }
                Text("Passwords are kept in your Mac’s Keychain. Passwords saved inside an .rdg file are locked to the Windows account that saved them and cannot be imported.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }
        }
        .padding(16)
        .sheet(item: $editing) { account in
            SetPasswordSheet(logon: account.logon) { editing = nil }
        }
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
    @AppStorage("freerdpPath") private var freerdpPath = ""
    @AppStorage("defaultWidth") private var defaultWidth = 1600
    @AppStorage("defaultHeight") private var defaultHeight = 900
    @AppStorage("separateWindows") private var separateWindows = false
    @AppStorage("fullResolution") private var fullResolution = true
    @AppStorage("fileClipboard") private var fileClipboard = false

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
            Section("Sessions") {
                Toggle("Open each session in its own window", isOn: $separateWindows)
                Text("Off: sessions appear inside ErgoRDP, where the server’s details are. On: each session opens in a window of the FreeRDP app. Applies to sessions you start from now on.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Section("Clipboard") {
                Toggle("Copy and paste files as well as text", isOn: $fileClipboard)
                Text("Off: only text is shared with sessions. On: a file or folder copied on one side can be pasted on the other. A server you are connected to can read any file you have copied on the Mac, even if you never paste it there. Applies to sessions you start from now on.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Section("Display") {
                Toggle("Use the full resolution of Retina displays", isOn: $fullResolution)
                Text("Sharper, with Windows enlarging text and controls to match. Turn off if a server shows everything very small (older Windows versions cannot enlarge to suit).")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Section("Separate windows") {
                HStack {
                    TextField("Width", value: $defaultWidth, format: .number.grouping(.never))
                        .frame(width: 140)
                    Text("×")
                    TextField("Height", value: $defaultHeight, format: .number.grouping(.never))
                        .labelsHidden()
                        .frame(width: 70)
                }
                Text("Starting size of a separate window when the .rdg file does not set one. Sessions inside ErgoRDP always fit the space they have.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Section("FreeRDP app (separate windows only)") {
                TextField("Location", text: $freerdpPath, prompt: Text("Found automatically"))
                Text(state.freeRDPURL.map { "Using \($0.path)" } ?? "Not found. Install it with “brew install freerdp”.")
                    .font(.callout)
                    .foregroundStyle(state.freeRDPURL == nil ? Color.red : Color.secondary)
            }
        }
        .formStyle(.grouped)
    }
}
