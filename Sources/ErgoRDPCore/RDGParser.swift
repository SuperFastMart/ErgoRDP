import Foundation

public enum RDGParseError: Error, LocalizedError, Equatable {
    case notXML(String)
    case notRDCMan
    case noFile
    case unsafe(String)

    public var errorDescription: String? {
        switch self {
        case .unsafe(let detail): return "This file was not opened: \(detail)."
        case .notXML(let detail): return "This file is not valid XML (\(detail))."
        case .notRDCMan: return "This is not a Remote Desktop Connection Manager (.rdg) file."
        case .noFile: return "This .rdg file does not contain a connection tree."
        }
    }
}

/// Reads Remote Desktop Connection Manager .rdg files (schema version 3).
/// The format is plain XML; this parser is written from the file format alone.
public enum RDGParser {
    public static func parse(contentsOf url: URL) throws -> RDGNode {
        try parse(data: Data(contentsOf: url), sourceURL: url)
    }

    /// Limits no real connection file comes near. They stop a hostile one from exhausting
    /// memory or the stack while it is being read.
    static let maximumBytes = 32 * 1024 * 1024
    static let maximumDepth = 64
    static let maximumElements = 200_000

    /// Refuses files that could be dangerous to read at all, before the XML is built.
    static func screen(_ data: Data) throws {
        guard data.count <= maximumBytes else { throw RDGParseError.unsafe("it is larger than any connection file should be") }

        // Read the text the way the XML reader will, so nothing can hide in another encoding.
        let text: String
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            guard let decoded = String(data: data, encoding: .utf16) else { throw RDGParseError.unsafe("its text encoding is not valid") }
            text = decoded
        } else {
            guard !data.contains(0), let decoded = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1252) else {
                throw RDGParseError.unsafe("its text encoding is not one ErgoRDP reads")
            }
            text = decoded
        }
        let declaration = text.prefix(300)
        if let match = declaration.range(of: #"encoding\s*=\s*["'][^"']*["']"#, options: .regularExpression) {
            let named = declaration[match].lowercased()
            let allowed = ["utf-8", "utf8", "utf-16", "us-ascii", "ascii", "iso-8859-1", "windows-1252"]
            guard allowed.contains(where: { named.contains("\"\($0)\"") || named.contains("'\($0)'") }) else {
                throw RDGParseError.unsafe("its text encoding is not one ErgoRDP reads")
            }
        }
        // Connection files never declare a document type. One that does can define text that
        // expands without limit as it is read.
        if text.contains("<!DOCTYPE") || text.contains("<!ENTITY") {
            throw RDGParseError.unsafe("it contains a document type declaration, which connection files never need")
        }

        // Count elements and nesting without building anything.
        let counter = ElementCounter()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = counter
        parser.parse()
        if counter.tooDeep { throw RDGParseError.unsafe("its groups are nested too deeply") }
        if counter.tooMany { throw RDGParseError.unsafe("it holds too many entries") }
    }

    private final class ElementCounter: NSObject, XMLParserDelegate {
        var depth = 0, count = 0, tooDeep = false, tooMany = false

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            depth += 1
            count += 1
            if depth > RDGParser.maximumDepth { tooDeep = true; parser.abortParsing() }
            if count > RDGParser.maximumElements { tooMany = true; parser.abortParsing() }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            depth -= 1
        }
    }

    public static func parse(data: Data, sourceURL: URL? = nil) throws -> RDGNode {
        try screen(data)
        let document: XMLDocument
        do {
            // Never fetch anything a file refers to: an .rdg is untrusted input.
            document = try XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever])
        } catch {
            throw RDGParseError.notXML(error.localizedDescription)
        }
        guard let rdcman = document.rootElement(), rdcman.name == "RDCMan" else {
            throw RDGParseError.notRDCMan
        }
        guard let file = rdcman.child("file") else {
            throw RDGParseError.noFile
        }

        let fallbackName = sourceURL?.deletingPathExtension().lastPathComponent ?? "Untitled"
        let node = makeNode(kind: .file, from: file, fallbackName: fallbackName)
        node.sourceURL = sourceURL
        node.document = document
        node.credentialsProfiles = (file.child("credentialsProfiles")?.children("credentialsProfile") ?? [])
            .compactMap(profile(from:))
        return node
    }

    private static func makeNode(kind: RDGNode.Kind, from element: XMLElement, fallbackName: String) -> RDGNode {
        let properties = element.child("properties")
        let node = RDGNode(
            kind: kind,
            name: properties?.text("name") ?? fallbackName,
            displayName: properties?.text("displayName"),
            comment: properties?.text("comment"),
            expanded: properties?.bool("expanded") ?? (kind == .file)
        )
        node.element = element

        if let logon = element.ownSettings("logonCredentials") {
            node.logon = logonSource(from: logon)
        }
        if let connection = element.ownSettings("connectionSettings") {
            node.connection = ConnectionSettings(
                port: connection.text("port").flatMap(Int.init),
                connectToConsole: connection.bool("connectToConsole") ?? false
            )
        }
        if let gateway = element.ownSettings("gatewaySettings") {
            node.gateway = GatewaySettings(
                enabled: gateway.bool("enabled") ?? false,
                hostName: gateway.text("hostName") ?? "",
                logon: logonSource(from: gateway),
                bypassLocal: gateway.bool("localBypass") ?? false
            )
        }
        if let desktop = element.ownSettings("remoteDesktop") {
            let size = desktop.text("size").flatMap(parseSize)
            node.remoteDesktop = RemoteDesktopSettings(
                fullScreen: desktop.bool("fullScreen") ?? false,
                sameSizeAsClientArea: desktop.bool("sameSizeAsClientArea") ?? (size == nil),
                width: size?.width,
                height: size?.height
            )
        }
        if let resources = element.ownSettings("localResources") {
            node.localResources = LocalResourcesSettings(
                redirectClipboard: resources.bool("redirectClipboard") ?? true
            )
        }

        // Keep groups and servers in the order the file lists them.
        for child in element.children ?? [] {
            guard let child = child as? XMLElement else { continue }
            switch child.name {
            case "group": node.append(makeNode(kind: .group, from: child, fallbackName: "Group"))
            case "server": node.append(makeNode(kind: .server, from: child, fallbackName: ""))
            default: break
            }
        }
        return node
    }

    private static func profile(from element: XMLElement) -> CredentialsProfile? {
        guard let name = element.text("profileName") else { return nil }
        return CredentialsProfile(
            name: name,
            scope: element.child("profileName")?.attribute(forName: "scope")?.stringValue ?? "File",
            userName: element.text("userName") ?? "",
            domain: element.text("domain") ?? ""
        )
    }

    private static func logonSource(from element: XMLElement) -> LogonSource? {
        let profileName = element.text("profileName")
        let scope = element.child("profileName")?.attribute(forName: "scope")?.stringValue ?? "Local"
        let userName = element.text("userName")

        if let profileName, !(profileName == "Custom" && scope == "Local") {
            return .profile(name: profileName, scope: scope)
        }
        if let userName {
            return .custom(userName: userName, domain: element.text("domain") ?? "")
        }
        return nil
    }

    /// Parses "1024 x 768".
    static func parseSize(_ text: String) -> (width: Int, height: Int)? {
        let parts = text.lowercased().split(separator: "x").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, let width = Int(parts[0]), let height = Int(parts[1]), width > 0, height > 0 else {
            return nil
        }
        return (width, height)
    }
}

private extension XMLElement {
    func child(_ name: String) -> XMLElement? {
        elements(forName: name).first
    }

    func children(_ name: String) -> [XMLElement] {
        elements(forName: name)
    }

    /// Trimmed text of a child element; `nil` when the child is missing or empty.
    func text(_ name: String) -> String? {
        guard let value = child(name)?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        return value
    }

    func bool(_ name: String) -> Bool? {
        switch text(name)?.lowercased() {
        case "true": return true
        case "false": return false
        default: return nil
        }
    }

    /// A settings block that this node defines itself, or `nil` when it inherits.
    func ownSettings(_ name: String) -> XMLElement? {
        guard let element = child(name) else { return nil }
        if element.attribute(forName: "inherit")?.stringValue == "FromParent" { return nil }
        return element
    }
}
