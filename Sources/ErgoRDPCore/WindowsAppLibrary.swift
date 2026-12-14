import Foundation
import SQLite3

/// The PCs saved in Windows App (and Microsoft Remote Desktop before it) on this Mac, read
/// straight from the app's own data so nothing has to be exported first.
///
/// Windows App does not document this data, so a future version may change it. When it cannot
/// be read, importing exported .rdp files still works. Passwords are not in it: Windows App
/// keeps those in its own part of the Keychain, which other apps cannot read.
public struct WindowsAppLibrary: Equatable {
    public struct PC: Equatable {
        /// What the PC is called in Windows App; `nil` when it only has an address.
        public var name: String?
        /// The group it is in, if any.
        public var group: String?
        public var file: RDPFile

        public init(name: String? = nil, group: String? = nil, file: RDPFile) {
            self.name = name
            self.group = group
            self.file = file
        }

        public var title: String { name ?? file.address }
    }

    /// Grouped PCs first, group by group, then the ones in no group.
    public var pcs: [PC] = []
    /// One line for each PC left out, saying why.
    public var skipped: [String] = []

    public init(pcs: [PC] = [], skipped: [String] = []) {
        self.pcs = pcs
        self.skipped = skipped
    }

    /// Where Windows App keeps its PCs.
    public static var databaseURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            "Library/Containers/com.microsoft.rdc.macos/Data/Library/Application Support/com.microsoft.rdc.macos/com.microsoft.rdc.application-data.sqlite")
    }

    static let maximumBytes = 512 * 1024 * 1024
    static let maximumPCs = 5000

    /// Reads the PCs. Works on a private copy, so Windows App's own data is only ever read.
    public static func read(databaseAt url: URL = databaseURL) throws -> WindowsAppLibrary {
        let manager = FileManager.default
        guard manager.fileExists(atPath: url.path) else {
            // macOS can report a file it will not let ErgoRDP see as missing. Asking what is in
            // the folder tells that apart from Windows App never having been used: only a
            // folder that is not there fails as "no such file".
            do {
                _ = try manager.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                throw WindowsAppError.notFound
            } catch {
                throw WindowsAppError.notAllowed
            }
            throw WindowsAppError.notFound
        }

        // The newest changes live in a second file beside the database; copy both.
        let folder = manager.temporaryDirectory.appendingPathComponent("ergordp-windows-app-\(UUID().uuidString)", isDirectory: true)
        defer { try? manager.removeItem(at: folder) }
        let copy = folder.appendingPathComponent("copy.sqlite")
        var contents: [(suffix: String, data: Data)] = []
        do {
            var total = 0
            for suffix in ["", "-wal"] {
                let source = URL(fileURLWithPath: url.path + suffix)
                guard manager.fileExists(atPath: source.path) else { continue }
                total += (try source.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                guard total <= maximumBytes else { throw WindowsAppError.notRecognised }
                contents.append((suffix, try Data(contentsOf: source, options: .mappedIfSafe)))
            }
        } catch let error as WindowsAppError {
            throw error
        } catch {
            // The file is there and cannot be read: macOS keeps one app out of another's data
            // until the user allows it.
            throw WindowsAppError.notAllowed
        }
        do {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            for (suffix, data) in contents {
                try data.write(to: URL(fileURLWithPath: copy.path + suffix))
            }
        } catch {
            throw WindowsAppError.notRecognised
        }
        return try read(copy: copy)
    }

    private static func read(copy: URL) throws -> WindowsAppLibrary {
        var handle: OpaquePointer?
        // Read-write so SQLite can fold in the changes file, which it does inside the copy.
        guard sqlite3_open_v2(copy.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let database = handle else {
            sqlite3_close(handle)
            throw WindowsAppError.notRecognised
        }
        defer { sqlite3_close(database) }
        // Only read, and run nothing the data itself defines.
        sqlite3_exec(database, "PRAGMA trusted_schema=OFF; PRAGMA query_only=ON", nil, nil, nil)

        // Everything Windows App records about a PC, and a fallback for a version that records less.
        let full = """
            SELECT b.ZFRIENDLYNAME, b.ZHOSTNAME, f.ZTITLE, b.ZRDPSTRING, b.ZADMINMODE,
                   b.ZPASTEBOARDREDIRECTIONENABLED, c.ZUSERNAME, g.ZHOSTNAME, gc.ZUSERNAME
            FROM ZBOOKMARKENTITY b
            LEFT JOIN ZBOOKMARKFOLDERENTITY f ON f.Z_PK = b.ZBOOKMARKFOLDER
            LEFT JOIN ZCREDENTIALENTITY c ON c.Z_PK = b.ZCREDENTIAL
            LEFT JOIN ZGATEWAYENTITY g ON g.Z_PK = b.ZGATEWAY
            LEFT JOIN ZCREDENTIALENTITY gc ON gc.Z_PK = g.ZCREDENTIAL
            ORDER BY f.ZTITLE IS NULL, f.ZTITLE COLLATE NOCASE, f.Z_PK, b.Z_FOK_BOOKMARKFOLDER, b.Z_PK
            LIMIT \(maximumPCs + 1)
            """
        let minimal = """
            SELECT ZFRIENDLYNAME, ZHOSTNAME, NULL, NULL, NULL, NULL, NULL, NULL, NULL
            FROM ZBOOKMARKENTITY ORDER BY Z_PK LIMIT \(maximumPCs + 1)
            """
        var statement: OpaquePointer?
        if sqlite3_prepare_v2(database, full, -1, &statement, nil) != SQLITE_OK {
            guard sqlite3_prepare_v2(database, minimal, -1, &statement, nil) == SQLITE_OK else {
                throw WindowsAppError.notRecognised
            }
        }
        defer { sqlite3_finalize(statement) }

        func text(_ column: Int32) -> String? {
            guard sqlite3_column_type(statement, column) == SQLITE_TEXT, let bytes = sqlite3_column_text(statement, column) else { return nil }
            return String(cString: bytes)
        }
        func number(_ column: Int32) -> Int? {
            sqlite3_column_type(statement, column) == SQLITE_INTEGER ? Int(sqlite3_column_int64(statement, column)) : nil
        }
        /// One value on one line: nothing from the database can start a line of its own.
        func line(_ name: String, _ value: String?) -> String {
            "\(name):s:\(FreeRDPCommand.clean(value ?? ""))"
        }

        var library = WindowsAppLibrary()
        var rows = 0
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw WindowsAppError.notRecognised }
            rows += 1
            if rows > maximumPCs {
                library.skipped.append("Only the first \(maximumPCs) PCs were read.")
                break
            }
            let name = text(0).map { FreeRDPCommand.clean($0) }.flatMap { $0.isEmpty ? nil : $0 }
            let host = text(1) ?? ""
            let group = text(2).map { FreeRDPCommand.clean($0) }.flatMap { $0.isEmpty ? nil : $0 }

            // Windows App keeps each PC's settings as .rdp text. What it shows in its own
            // window is in the columns, so those go last and win.
            var lines = (text(3) ?? "").split(whereSeparator: \.isNewline).map(String.init)
            lines.append(line("full address", host))
            lines.append(line("username", text(6)))
            lines.append(line("domain", nil))
            if let admin = number(4) {
                lines.append("administrative session:i:\(admin == 0 ? 0 : 1)")
                lines.append("connect to console:i:0")
            }
            if let clipboard = number(5) {
                lines.append("redirectclipboard:i:\(clipboard == 0 ? 0 : 1)")
            }
            if let gatewayHost = text(7), !FreeRDPCommand.clean(gatewayHost).isEmpty {
                lines.append(line("gatewayhostname", gatewayHost))
                lines.append(line("gatewayusername", text(8)))
                lines.append(line("gatewaydomain", nil))
                let usage = RDPFileParser.settings(in: lines.joined(separator: "\n"))["gatewayusagemethod"]
                    .flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
                if usage != 1 && usage != 2 { lines.append("gatewayusagemethod:i:1") }
            }

            do {
                let file = try RDPFileParser.parse(text: lines.joined(separator: "\n"))
                library.pcs.append(PC(name: name?.caseInsensitiveCompare(file.address) == .orderedSame ? nil : name, group: group, file: file))
            } catch {
                library.skipped.append("\(name ?? FreeRDPCommand.clean(host)): \(error.localizedDescription)")
            }
        }
        return library
    }
}

public enum WindowsAppError: Error, LocalizedError, Equatable {
    case notFound
    case notAllowed
    case notRecognised

    public var errorDescription: String? {
        switch self {
        case .notFound: return "Windows App has no saved PCs on this Mac."
        case .notAllowed: return "macOS did not let ErgoRDP read Windows App’s PCs."
        case .notRecognised: return "This version of Windows App keeps its PCs in a form ErgoRDP does not recognise."
        }
    }
}

public extension RDGNode {
    /// Adds PCs from Windows App. With `keepingGroups`, each goes in a group named after its
    /// group there (made if needed) and the ones in no group go in “Saved PCs”; otherwise, or
    /// when none is in a group, they all go straight into this node. A group made here whose
    /// PCs all sign in with one account gets that account itself.
    /// Returns everything that was added, groups included.
    @discardableResult
    func add(_ pcs: [WindowsAppLibrary.PC], keepingGroups: Bool) throws -> [RDGNode] {
        let grouped = keepingGroups && canAddGroup && pcs.contains { $0.group != nil }
        var added: [RDGNode] = []
        var groups: [String: RDGNode] = [:]
        for pc in pcs {
            var parent = self
            if grouped {
                let title = pc.group ?? "Saved PCs"
                if let existing = groups[title] {
                    parent = existing
                } else {
                    parent = try children.first { $0.kind == .group && $0.name == title && $0.canAddServer } ?? {
                        let group = try addGroup(name: title)
                        added.append(group)
                        return group
                    }()
                    groups[title] = parent
                }
            }
            added.append(try parent.addServer(from: pc.file, named: pc.name))
        }
        // An account every PC in a new group shares is set once, on the group.
        for group in added where group.kind == .group { try group.hoistSharedAccount() }
        return added
    }
}
