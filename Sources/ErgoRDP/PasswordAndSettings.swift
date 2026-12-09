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
    @ObservedObject private var updater = Updater.shared
    @AppStorage("fullResolution") private var fullResolution = true
    @AppStorage("shareClipboard") private var shareClipboard = true
    @AppStorage("fileClipboard") private var fileClipboard = false
    @AppStorage("askNewCertificates") private var askNewCertificates = false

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
                Text("What you copy on the Mac is offered to the session you are looking at, and what you copy there comes back to the Mac. That server can read it without you pasting, and can replace what the Mac’s clipboard holds. With files on, it can likewise read any file or folder you have copied. Sessions in the background get nothing, and passwords copied from a password manager are not shared. Applies to sessions you start from now on.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Section("Security") {
                Toggle("Ask before trusting a server’s certificate the first time", isOn: $askNewCertificates)
                Text("Off: ErgoRDP remembers each server’s certificate the first time it connects. Either way it stops and asks if a server later presents a different one, and it only ever signs in with Network Level Authentication, so a password is never handed to a server that has not proved it already knows it.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Section("Display") {
                Toggle("Use the full resolution of Retina displays", isOn: $fullResolution)
                Text("Sharper, with Windows enlarging text and controls to match. Turn off if a server shows everything very small (older Windows versions cannot enlarge to suit).")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}
