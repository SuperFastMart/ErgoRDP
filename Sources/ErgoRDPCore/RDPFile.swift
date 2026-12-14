import Foundation

/// What ErgoRDP takes from a Remote Desktop connection (.rdp) file, the kind Windows App and
/// the Windows Remote Desktop client export: one PC per file.
///
/// Only the settings below are read. Everything else in the file is ignored, including any
/// saved password (it is locked to the Windows account that saved it), programs to start and
/// folders to share.
public struct RDPFile: Equatable {
    /// Host name or address, without the port.
    public var address: String
    public var port: Int?
    public var userName: String?
    public var domain: String?
    public var gateway: Gateway?
    public var connectToConsole: Bool
    public var redirectClipboard: Bool

    public struct Gateway: Equatable {
        public var hostName: String
        /// Connect directly to addresses on the local network.
        public var bypassLocal: Bool
        public var userName: String?
        public var domain: String?

        public init(hostName: String, bypassLocal: Bool = false, userName: String? = nil, domain: String? = nil) {
            self.hostName = hostName
            self.bypassLocal = bypassLocal
            self.userName = userName
            self.domain = domain
        }
    }

    public init(address: String, port: Int? = nil, userName: String? = nil, domain: String? = nil,
                gateway: Gateway? = nil, connectToConsole: Bool = false, redirectClipboard: Bool = true) {
        self.address = address
        self.port = port
        self.userName = userName
        self.domain = domain
        self.gateway = gateway
        self.connectToConsole = connectToConsole
        self.redirectClipboard = redirectClipboard
    }
}

public enum RDPFileError: Error, LocalizedError, Equatable {
    case tooLarge
    case unreadable
    case noAddress
    case badAddress(String)
    case badGateway(String)
    case remoteApp

    public var errorDescription: String? {
        switch self {
        case .tooLarge: return "it is larger than any .rdp file should be"
        case .unreadable: return "it is not a text file ErgoRDP can read"
        case .noAddress: return "it does not name a PC to connect to"
        case .badAddress(let address): return "“\(address)” is not a host name or address"
        case .badGateway(let address): return "its gateway “\(address)” is not a host name or address"
        case .remoteApp: return "it opens a single app, not a desktop"
        }
    }
}

/// Reads .rdp files. The format is lines of `name:type:value`, usually saved as UTF-16 by
/// Windows and UTF-8 by the Mac. An .rdp file is untrusted input, like any connection file.
public enum RDPFileParser {
    /// Real files are a few kilobytes.
    static let maximumBytes = 1024 * 1024

    public static func parse(contentsOf url: URL) throws -> RDPFile {
        // Stop reading at the limit, so a huge file is never loaded just to be refused.
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maximumBytes + 1) ?? Data()
        return try parse(data: data)
    }

    public static func parse(data: Data) throws -> RDPFile {
        guard data.count <= maximumBytes else { throw RDPFileError.tooLarge }
        guard let text = text(from: data) else { throw RDPFileError.unreadable }
        return try parse(text: text)
    }

    /// Reads the settings from text that is already decoded.
    static func parse(text: String) throws -> RDPFile {
        let settings = settings(in: text)

        if number("remoteapplicationmode", in: settings) == 1 { throw RDPFileError.remoteApp }

        guard let fullAddress = value("full address", in: settings) else { throw RDPFileError.noAddress }
        guard let (host, addressPort) = splitAddress(fullAddress), FreeRDPCommand.isValidHost(host) else {
            throw RDPFileError.badAddress(fullAddress)
        }
        var port = addressPort ?? number("server port", in: settings)
        if let found = port, found == 3389 || !(1...65535).contains(found) { port = nil }

        let (userName, domain) = account(value("username", in: settings), domain: value("domain", in: settings))

        var gateway: RDPFile.Gateway?
        // 1: always use the gateway. 2: use it except for local addresses. Anything else: not used.
        let usage = number("gatewayusagemethod", in: settings)
        if let gatewayHost = value("gatewayhostname", in: settings), usage == nil || usage == 1 || usage == 2 {
            guard FreeRDPCommand.isValidHost(gatewayHost), !gatewayHost.contains(",") else {
                throw RDPFileError.badGateway(gatewayHost)
            }
            let (gatewayUser, gatewayDomain) = account(
                value("gatewayusername", in: settings), domain: value("gatewaydomain", in: settings))
            gateway = RDPFile.Gateway(
                hostName: gatewayHost, bypassLocal: usage == 2, userName: gatewayUser, domain: gatewayDomain)
        }

        return RDPFile(
            address: host,
            port: port,
            userName: userName,
            domain: domain,
            gateway: gateway,
            connectToConsole: number("administrative session", in: settings) == 1
                || number("connect to console", in: settings) == 1,
            redirectClipboard: number("redirectclipboard", in: settings) != 0
        )
    }

    static func text(from data: Data) -> String? {
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            return String(data: data, encoding: .utf16)
        }
        if data.starts(with: [0xEF, 0xBB, 0xBF]) {
            return String(data: data.dropFirst(3), encoding: .utf8)
        }
        // UTF-16 saved without its marker: plain text never holds a zero byte.
        if data.contains(0) {
            return String(data: data, encoding: .utf16LittleEndian)
        }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1252)
    }

    /// Every `name:type:value` line, by lower-cased name. A name given twice keeps its last value.
    static func settings(in text: String) -> [String: String] {
        var settings: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            // The value is everything after the second colon, and may hold colons itself.
            let parts = line.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3 else { continue }
            let name = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
            let type = parts[1].trimmingCharacters(in: .whitespaces).lowercased()
            guard !name.isEmpty, ["s", "i", "b"].contains(type) else { continue }
            settings[name] = String(parts[2])
        }
        return settings
    }

    /// A setting's text without control characters or surrounding spaces; `nil` when empty.
    private static func value(_ name: String, in settings: [String: String]) -> String? {
        guard let raw = settings[name] else { return nil }
        let cleaned = FreeRDPCommand.clean(raw)
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func number(_ name: String, in settings: [String: String]) -> Int? {
        value(name, in: settings).flatMap { Int($0) }
    }

    /// Splits `host`, `host:port`, `[v6]`, `[v6]:port` or a bare IPv6 address. `nil` when the
    /// part after the host is not a port.
    static func splitAddress(_ text: String) -> (host: String, port: Int?)? {
        let text = text.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("[") {
            guard let close = text.firstIndex(of: "]") else { return nil }
            let host = String(text[...close])
            let rest = text[text.index(after: close)...]
            if rest.isEmpty { return (host, nil) }
            guard rest.hasPrefix(":"), let port = Int(rest.dropFirst()) else { return nil }
            return (host, port)
        }
        let colons = text.filter { $0 == ":" }.count
        // More than one colon and no brackets: an IPv6 address, which cannot carry a port.
        guard colons == 1 else { return (text, nil) }
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard let port = Int(parts[1]) else { return nil }
        return (String(parts[0]), port)
    }

    /// Separates `DOMAIN\user` when the domain is not given on its own line.
    private static func account(_ userName: String?, domain: String?) -> (userName: String?, domain: String?) {
        guard let userName else { return (nil, nil) }
        if let slash = userName.firstIndex(of: "\\") {
            let user = String(userName[userName.index(after: slash)...])
            let prefix = String(userName[..<slash])
            guard !user.isEmpty else { return (nil, nil) }
            return (user, prefix.isEmpty ? domain : prefix)
        }
        // `user@domain` already says where the account lives.
        if userName.contains("@") { return (userName, nil) }
        return (userName, domain)
    }
}

/// A batch of .rdp files read for importing.
public struct RDPImport {
    public struct Item: Equatable {
        /// The file's name without `.rdp`: what the PC was called where it was exported.
        public var name: String
        public var file: RDPFile
    }

    public var items: [Item] = []
    /// One line for each file left out, saying why.
    public var skipped: [String] = []

    /// More than anyone keeps in a Remote Desktop client; stops a mistaken folder choice
    /// (a whole disk, say) from being walked to the end.
    static let maximumFiles = 2000
    static let maximumFolderEntries = 50_000

    /// Reads the given .rdp files, and every .rdp file inside the given folders.
    public static func read(_ urls: [URL]) -> RDPImport {
        var result = RDPImport()
        var files: [URL] = []
        var tooMany = false

        func add(_ url: URL) {
            if files.count >= maximumFiles { tooMany = true } else { files.append(url) }
        }

        for url in urls {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
                result.skipped.append("\(url.lastPathComponent): it could not be found")
                continue
            }
            guard isDirectory.boolValue else {
                add(url)
                continue
            }
            let contents = FileManager.default.enumerator(
                at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles, .skipsPackageDescendants])
            var found: [URL] = []
            var visited = 0
            while !tooMany, let entry = contents?.nextObject() as? URL {
                visited += 1
                if visited > maximumFolderEntries { tooMany = true }
                guard !tooMany, entry.pathExtension.lowercased() == "rdp" else { continue }
                if files.count + found.count >= maximumFiles { tooMany = true } else { found.append(entry) }
            }
            files += found.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        }

        for url in files {
            do {
                let file = try RDPFileParser.parse(contentsOf: url)
                result.items.append(Item(name: url.deletingPathExtension().lastPathComponent, file: file))
            } catch {
                result.skipped.append("\(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        if tooMany {
            result.skipped.append("There was too much to look through, so some files may have been left out.")
        }
        return result
    }
}
