import Foundation

/// A named credential defined at the top of an .rdg file.
/// The password stored in the file is encrypted to a Windows user profile (DPAPI)
/// and is deliberately never read.
public struct CredentialsProfile: Equatable {
    public var name: String
    public var scope: String
    public var userName: String
    public var domain: String

    public init(name: String, scope: String, userName: String, domain: String) {
        self.name = name
        self.scope = scope
        self.userName = userName
        self.domain = domain
    }
}

/// Where a node's logon comes from.
public enum LogonSource: Equatable {
    /// A reference to a credentials profile (`scope` is "File" or "Global").
    case profile(name: String, scope: String)
    /// A user name and domain written directly on the node.
    case custom(userName: String, domain: String)
}

public struct ConnectionSettings: Equatable {
    public var port: Int?
    public var connectToConsole: Bool

    public init(port: Int? = nil, connectToConsole: Bool = false) {
        self.port = port
        self.connectToConsole = connectToConsole
    }
}

public struct GatewaySettings: Equatable {
    public var enabled: Bool
    public var hostName: String
    public var logon: LogonSource?
    /// "Bypass for local addresses": try the server directly first, and go through the gateway
    /// only when that fails. Off: always through the gateway.
    public var bypassLocal: Bool

    public init(enabled: Bool, hostName: String, logon: LogonSource? = nil, bypassLocal: Bool = false) {
        self.enabled = enabled
        self.hostName = hostName
        self.logon = logon
        self.bypassLocal = bypassLocal
    }
}

public struct RemoteDesktopSettings: Equatable {
    public var fullScreen: Bool
    public var sameSizeAsClientArea: Bool
    public var width: Int?
    public var height: Int?

    public init(fullScreen: Bool = false, sameSizeAsClientArea: Bool = true, width: Int? = nil, height: Int? = nil) {
        self.fullScreen = fullScreen
        self.sameSizeAsClientArea = sameSizeAsClientArea
        self.width = width
        self.height = height
    }
}

public struct LocalResourcesSettings: Equatable {
    public var redirectClipboard: Bool

    public init(redirectClipboard: Bool = true) {
        self.redirectClipboard = redirectClipboard
    }
}

/// One entry in the tree: an imported file, a group, or a server.
/// A settings property that is `nil` means "inherit from the parent".
public final class RDGNode: Identifiable {
    public enum Kind { case file, group, server }

    public let id = UUID()
    public let kind: Kind
    /// Group or file name; for a server, its address.
    public var name: String
    public var displayName: String?
    public var comment: String?
    public var expanded: Bool
    public private(set) var children: [RDGNode] = []
    public private(set) weak var parent: RDGNode?

    public var logon: LogonSource?
    public var connection: ConnectionSettings?
    public var gateway: GatewaySettings?
    public var remoteDesktop: RemoteDesktopSettings?
    public var localResources: LocalResourcesSettings?

    /// File nodes only.
    public var credentialsProfiles: [CredentialsProfile] = []
    /// File nodes only: where this file was loaded from.
    public var sourceURL: URL?

    /// The XML this node was read from. Edits are made to it as well as to the node, so saving
    /// keeps everything in the file that ErgoRDP does not itself understand.
    var element: XMLElement?
    /// File nodes only: the whole document.
    var document: XMLDocument?

    public init(kind: Kind, name: String, displayName: String? = nil, comment: String? = nil, expanded: Bool = true) {
        self.kind = kind
        self.name = name
        self.displayName = displayName
        self.comment = comment
        self.expanded = expanded
    }

    public func append(_ child: RDGNode) {
        child.parent = self
        children.append(child)
    }

    func detach(_ child: RDGNode) {
        children.removeAll { $0 === child }
        child.parent = nil
    }

    func insert(_ child: RDGNode, at index: Int) {
        child.parent = self
        children.insert(child, at: min(max(index, 0), children.count))
    }

    /// Puts the same children in a new order.
    func reorder(_ ordered: [RDGNode]) {
        guard ordered.count == children.count else { return }
        children = ordered
    }

    /// True when `other` is this node or somewhere beneath it.
    public func contains(_ other: RDGNode) -> Bool {
        var node: RDGNode? = other
        while let current = node {
            if current === self { return true }
            node = current.parent
        }
        return false
    }

    /// What to show in the tree.
    public var title: String {
        if let displayName, !displayName.isEmpty { return displayName }
        return name
    }

    /// The file node this node belongs to.
    /// For a server: its name with the address it really connects to, and any gateway, so a
    /// friendly display name cannot hide where a sign-in is going.
    public var titleAndAddress: String {
        var text = title == name ? "“\(name)”" : "“\(title)” (\(name))"
        if let gateway = effective(\.gateway)?.value, gateway.enabled, !gateway.hostName.isEmpty {
            text += " through gateway \(gateway.hostName)"
        }
        return text
    }

    public var root: RDGNode {
        var node = self
        while let parent = node.parent { node = parent }
        return node
    }

    /// Titles from the file down to this node.
    public var path: [String] {
        var parts: [String] = []
        var node: RDGNode? = self
        while let current = node {
            parts.append(current.title)
            node = current.parent
        }
        return parts.reversed()
    }

    /// Every server at or below this node, in tree order.
    public var servers: [RDGNode] {
        if kind == .server { return [self] }
        return children.flatMap(\.servers)
    }

    /// Every node at or below this node, in tree order.
    public var allNodes: [RDGNode] {
        [self] + children.flatMap(\.allNodes)
    }

    /// The nearest value of a setting, looking at this node and then up the tree.
    public func effective<T>(_ keyPath: KeyPath<RDGNode, T?>) -> (value: T, definedOn: RDGNode)? {
        var node: RDGNode? = self
        while let current = node {
            if let value = current[keyPath: keyPath] { return (value, current) }
            node = current.parent
        }
        return nil
    }
}
