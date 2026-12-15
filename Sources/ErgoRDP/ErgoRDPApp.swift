import AppKit
import SwiftUI
import ErgoRDPCore
import UniformTypeIdentifiers

extension UTType {
    /// Remote Desktop Connection Manager connection file. Declared in Info.plist.
    static let rdg = UTType(importedAs: "com.microsoft.rdcman.rdg", conformingTo: .xml)
    /// A group or server being dragged within ErgoRDP's own sidebar. Declared in Info.plist.
    static let ergoNode = UTType(exportedAs: "io.github.superfastmart.ergordp.node")
    /// Remote Desktop connection file, as exported by Windows App.
    static let rdp = UTType(filenameExtension: "rdp") ?? .data
}

@main
struct ErgoRDPApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var state = AppState.shared
    #if !APP_STORE
    @StateObject private var updater = Updater.shared
    #endif

    var body: some Scene {
        Window("ErgoRDP", id: "main") {
            ContentView()
                .environmentObject(state)
                .frame(minWidth: 760, minHeight: 460)
        }
        .defaultSize(width: 980, height: 640)
        .commands {
            #if !APP_STORE
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { updater.checkForUpdates() }
                    .disabled(!updater.canCheck)
            }
            #endif
            CommandGroup(replacing: .newItem) {
                Button("New Server…") { state.requestNewServer() }
                    .keyboardShortcut("n")
                Button("New Group…") { state.requestNewGroup() }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                Button("New Connection File…") { state.editor = .newFile }
                Divider()
                Button("Import RDCMan File…") { state.chooseFilesToImport() }
                    .keyboardShortcut("o")
                Button("Import from Windows App…") { state.importFromWindowsApp() }
                Divider()
                Button("Export Connection File…") { state.exportFile() }
                    .keyboardShortcut("e", modifiers: [.command, .shift])
                    .disabled(state.fileToExport == nil)
            }
            CommandGroup(after: .appSettings) {
                AccountsMenuItem()
            }
            CommandMenu("Arrange") {
                Button("Move Up") { state.selectedNode.map(state.moveUp) }
                    .keyboardShortcut(.upArrow, modifiers: [.command, .option])
                    .disabled(!(state.selectedNode.map(state.canMoveUp) ?? false))
                Button("Move Down") { state.selectedNode.map(state.moveDown) }
                    .keyboardShortcut(.downArrow, modifiers: [.command, .option])
                    .disabled(!(state.selectedNode.map(state.canMoveDown) ?? false))
                Divider()
                Button("Sort Group by Name") {
                    if let node = state.selectedNode { state.sortChildren(of: node.kind == .server ? (node.parent ?? node) : node) }
                }
                .disabled(state.selectedNode == nil)
                Divider()
                Button("Set Credentials…") {
                    if let node = state.selectedNode { state.editor = .credentials(node) }
                }
                .keyboardShortcut("k")
                .disabled(state.selectedNode == nil)
            }
            CommandMenu("Connection") {
                Button("Connect") {
                    if let node = state.selectedNode { state.connect(node) }
                }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(state.selectedNode == nil)

                Button("Disconnect") {
                    if let node = state.selectedNode { state.disconnect(node) }
                }
                .keyboardShortcut("d")
                .disabled(state.selectedNode.map { state.liveSessionCount(in: $0) == 0 } ?? true)

                Divider()

                Button("Disconnect All Sessions") { state.disconnectAll() }
                    .disabled(state.liveSessionCount == 0)
            }
        }

        Settings {
            SettingsView()
                .environmentObject(state)
        }
    }
}

/// Opens Settings on the Accounts pane.
struct AccountsMenuItem: View {
    @Environment(\.openSettings) private var openSettings
    @AppStorage("settingsTab") private var tab = "accounts"

    var body: some View {
        Button("Accounts…") {
            tab = "accounts"
            openSettings()
        }
        .keyboardShortcut("k", modifiers: [.command, .shift])
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        // A session that exits while ErgoRDP is still writing to it must not take the app down.
        signal(SIGPIPE, SIG_IGN)
        raiseOpenFileLimit()
    }

    /// macOS starts apps with room for 256 open files. Each embedded session holds around 60
    /// (FreeRDP's events are pipes), so without this a fifth session could not start.
    private func raiseOpenFileLimit() {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return }
        // The kernel refuses a soft limit above OPEN_MAX even when the hard limit says "unlimited".
        let wanted = min(limit.rlim_max, rlim_t(OPEN_MAX))
        guard limit.rlim_cur < wanted else { return }
        limit.rlim_cur = wanted
        setrlimit(RLIMIT_NOFILE, &limit)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // `ErgoRDP --connect "Server A,Group B"` opens those sessions at launch.
        let arguments = CommandLine.arguments
        if let index = arguments.firstIndex(of: "--connect"), index + 1 < arguments.count {
            let names = arguments[index + 1].components(separatedBy: ",")
            Task { @MainActor in AppState.shared.connect(named: names) }
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        Task { @MainActor in AppState.shared.importAny(urls.filter(AppState.canImport)) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    @MainActor
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let count = AppState.shared.liveSessionCount
        guard count > 0 else { return .terminateNow }

        let alert = NSAlert()
        alert.messageText = count == 1 ? "Disconnect 1 session and quit?" : "Disconnect \(count) sessions and quit?"
        alert.informativeText = "Quitting ErgoRDP closes its remote desktop windows. Programs on the remote machines keep running."
        alert.addButton(withTitle: "Disconnect and Quit")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        AppState.shared.disconnectAll()
        return .terminateNow
    }
}
