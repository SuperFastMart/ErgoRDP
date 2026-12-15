import Foundation

/// What a node should sign in as.
public enum LogonChoice: Equatable {
    /// Use whatever the parent uses.
    case inherit
    /// Use this account for this node and everything under it.
    case account(userName: String, domain: String)
}

public enum RDGEditError: Error, LocalizedError, Equatable {
    case notEditable
    case mixedContents(String)
    case emptyName

    public var errorDescription: String? {
        switch self {
        case .notEditable: return "This item cannot be changed."
        case .mixedContents(let message): return message
        case .emptyName: return "A name is needed."
        }
    }
}

/// Changes to the tree. Each one updates the node and the underlying XML together; call
/// `save()` on the file node to write them out. The result stays a valid RDCMan file.
public extension RDGNode {
    /// RDCMan allows a group to hold servers or groups, never both.
    var canAddServer: Bool {
        kind != .server && !children.contains { $0.kind == .group }
    }

    var canAddGroup: Bool {
        kind != .server && !children.contains { $0.kind == .server }
    }

    /// A new, empty connection file.
    static func newFile(name: String, at url: URL) throws -> RDGNode {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw RDGEditError.emptyName }
        let root = XMLElement(name: "RDCMan")
        root.addAttribute(XMLNode.attribute(withName: "programVersion", stringValue: "3.1") as! XMLNode)
        root.addAttribute(XMLNode.attribute(withName: "schemaVersion", stringValue: "3") as! XMLNode)
        let file = XMLElement(name: "file")
        file.addChild(XMLElement(name: "credentialsProfiles"))
        let properties = XMLElement(name: "properties")
        properties.addChild(XMLElement(name: "expanded", stringValue: "True"))
        properties.addChild(XMLElement(name: "name", stringValue: trimmed))
        file.addChild(properties)
        root.addChild(file)
        root.addChild(XMLElement(name: "connected"))
        root.addChild(XMLElement(name: "favorites"))
        root.addChild(XMLElement(name: "recentlyUsed"))
        let document = XMLDocument(rootElement: root)
        document.version = "1.0"
        document.characterEncoding = "utf-8"

        let node = try RDGParser.parse(data: document.xmlData(options: .nodePrettyPrint), sourceURL: url)
        try node.save()
        return node
    }

    @discardableResult
    func addServer(address: String, displayName: String? = nil, comment: String? = nil) throws -> RDGNode {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty else { throw RDGEditError.emptyName }
        guard let element else { throw RDGEditError.notEditable }
        guard canAddServer else {
            throw RDGEditError.mixedContents("“\(title)” contains groups, so a server cannot be added directly to it. Add the server to one of its groups.")
        }
        let serverElement = XMLElement(name: "server")
        serverElement.addChild(XMLElement(name: "properties"))
        element.addChild(serverElement)
        let server = RDGNode(kind: .server, name: address)
        server.element = serverElement
        append(server)
        try server.update(name: address, displayName: displayName, comment: comment)
        return server
    }

    @discardableResult
    func addGroup(name: String) throws -> RDGNode {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw RDGEditError.emptyName }
        guard let element else { throw RDGEditError.notEditable }
        guard canAddGroup else {
            throw RDGEditError.mixedContents("“\(title)” contains servers, so a group cannot be added to it. Add the group one level up.")
        }
        let groupElement = XMLElement(name: "group")
        let properties = XMLElement(name: "properties")
        properties.addChild(XMLElement(name: "expanded", stringValue: "True"))
        properties.addChild(XMLElement(name: "name", stringValue: name))
        groupElement.addChild(properties)
        element.addChild(groupElement)
        let group = RDGNode(kind: .group, name: name, expanded: true)
        group.element = groupElement
        append(group)
        return group
    }

    /// Changes a group's name, or a server's address, display name and comment.
    func update(name newName: String, displayName newDisplayName: String? = nil, comment newComment: String? = nil) throws {
        let trimmedName = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { throw RDGEditError.emptyName }
        guard let element else { throw RDGEditError.notEditable }
        let properties = element.elements(forName: "properties").first ?? {
            let created = XMLElement(name: "properties")
            element.insertChild(created, at: 0)
            return created
        }()

        name = trimmedName
        setText(trimmedName, of: "name", in: properties)
        if kind == .server {
            let cleanDisplayName = newDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanComment = newComment?.trimmingCharacters(in: .whitespacesAndNewlines)
            displayName = (cleanDisplayName?.isEmpty ?? true) ? nil : cleanDisplayName
            comment = (cleanComment?.isEmpty ?? true) ? nil : cleanComment
            setText(displayName, of: "displayName", in: properties)
            setText(comment, of: "comment", in: properties)
        }
    }

    /// Sets what this node, and everything under it that does not say otherwise, signs in as.
    func setLogon(_ choice: LogonChoice) throws {
        guard let element else { throw RDGEditError.notEditable }
        for existing in element.elements(forName: "logonCredentials") {
            element.removeChild(at: existing.index)
        }
        switch choice {
        case .inherit:
            logon = nil
        case .account(let userName, let domain):
            let user = userName.trimmingCharacters(in: .whitespacesAndNewlines)
            let domain = domain.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !user.isEmpty else { throw RDGEditError.emptyName }
            let credentials = XMLElement(name: "logonCredentials")
            credentials.addAttribute(XMLNode.attribute(withName: "inherit", stringValue: "None") as! XMLNode)
            let profile = XMLElement(name: "profileName", stringValue: "Custom")
            profile.addAttribute(XMLNode.attribute(withName: "scope", stringValue: "Local") as! XMLNode)
            credentials.addChild(profile)
            credentials.addChild(XMLElement(name: "userName", stringValue: user))
            // The password is never written to the file; it lives in the Keychain.
            credentials.addChild(XMLElement(name: "password"))
            credentials.addChild(XMLElement(name: "domain", stringValue: domain))
            // RDCMan writes settings straight after the properties.
            let position = (element.elements(forName: "properties").first?.index).map { $0 + 1 } ?? 0
            element.insertChild(credentials, at: position)
            logon = .custom(userName: user, domain: domain)
        }
    }

    /// Adds a server from a Remote Desktop (.rdp) file: its address and port, the account it
    /// signs in with, its gateway, and whether it uses the console session and the clipboard.
    /// `name` is what the PC was called; it becomes the display name unless it is the address.
    @discardableResult
    func addServer(from rdp: RDPFile, named name: String? = nil) throws -> RDGNode {
        // The name usually comes from a file name, which can hold characters XML cannot.
        let name = name.map { FreeRDPCommand.clean($0) }
        let displayName = name?.caseInsensitiveCompare(rdp.address) == .orderedSame ? nil : name
        let server = try addServer(address: rdp.address, displayName: displayName)
        if let userName = rdp.userName {
            try server.setLogon(.account(userName: userName, domain: rdp.domain ?? ""))
        }
        if rdp.port != nil || rdp.connectToConsole {
            var children = [XMLElement(name: "connectToConsole", stringValue: rdp.connectToConsole ? "True" : "False")]
            if let port = rdp.port { children.append(XMLElement(name: "port", stringValue: String(port))) }
            server.addSettings("connectionSettings", children)
            server.connection = ConnectionSettings(port: rdp.port, connectToConsole: rdp.connectToConsole)
        }
        if let gateway = rdp.gateway {
            var children = [
                XMLElement(name: "enabled", stringValue: "True"),
                XMLElement(name: "hostName", stringValue: gateway.hostName),
                XMLElement(name: "logonMethod", stringValue: "Any"),
                XMLElement(name: "localBypass", stringValue: gateway.bypassLocal ? "True" : "False"),
                XMLElement(name: "credSharing", stringValue: "True"),
            ]
            var logon: LogonSource?
            if let userName = gateway.userName {
                let profile = XMLElement(name: "profileName", stringValue: "Custom")
                profile.addAttribute(XMLNode.attribute(withName: "scope", stringValue: "Local") as! XMLNode)
                children += [
                    profile,
                    XMLElement(name: "userName", stringValue: userName),
                    // As with the server's own account, the password lives in the Keychain.
                    XMLElement(name: "password"),
                    XMLElement(name: "domain", stringValue: gateway.domain ?? ""),
                ]
                logon = .custom(userName: userName, domain: gateway.domain ?? "")
            }
            server.addSettings("gatewaySettings", children)
            server.gateway = GatewaySettings(
                enabled: true, hostName: gateway.hostName, logon: logon, bypassLocal: gateway.bypassLocal)
        }
        if !rdp.redirectClipboard {
            server.addSettings("localResources", [XMLElement(name: "redirectClipboard", stringValue: "False")])
            server.localResources = LocalResourcesSettings(redirectClipboard: false)
        }
        return server
    }

    /// Appends a settings block that this node defines itself instead of inheriting.
    private func addSettings(_ name: String, _ children: [XMLElement]) {
        let settings = XMLElement(name: name)
        settings.addAttribute(XMLNode.attribute(withName: "inherit", stringValue: "None") as! XMLNode)
        children.forEach { settings.addChild($0) }
        element?.addChild(settings)
    }

    // MARK: Moving

    /// Why this node cannot be moved into `newParent`, or `nil` when it can.
    func moveProblem(to newParent: RDGNode) -> String? {
        if kind == .file { return "A connection file cannot be moved into another." }
        if newParent.kind == .server { return "A server cannot hold anything." }
        if contains(newParent) { return "“\(title)” cannot be moved into itself." }
        guard element != nil, newParent.element != nil else { return RDGEditError.notEditable.errorDescription }
        if newParent === parent { return nil }
        if kind == .server, !newParent.canAddServer {
            return "“\(newParent.title)” contains groups, and a group holds either groups or servers, not both. Choose one of its groups instead."
        }
        if kind == .group, !newParent.canAddGroup {
            return "“\(newParent.title)” contains servers, and a group holds either groups or servers, not both."
        }
        return nil
    }

    func canMove(to newParent: RDGNode) -> Bool {
        moveProblem(to: newParent) == nil
    }

    /// Moves this group or server, with everything in it, under `newParent`: in front of the
    /// child now at `index` there, or to the end when `index` is `nil`. Moving within the same
    /// parent reorders. Save the file it left as well as the one it joined.
    ///
    /// What the node inherits (its account, its gateway) now comes from its new parent. An
    /// account that referred to a profile of the file it left is written out in full, so it
    /// still means the same account in another file.
    func move(to newParent: RDGNode, at index: Int? = nil) throws {
        if let problem = moveProblem(to: newParent) { throw RDGEditError.mixedContents(problem) }
        guard let element, let newParentElement = newParent.element, let oldParent = parent else {
            throw RDGEditError.notEditable
        }
        // The child it should end up in front of, if any.
        let before = index.flatMap { $0 < newParent.children.count ? newParent.children[max($0, 0)] : nil }
        if before === self { return }

        var profileLogons: [(node: RDGNode, logon: ResolvedLogon)] = []
        var profileGateways: [(node: RDGNode, logon: ResolvedLogon)] = []
        if newParent.root !== root {
            for node in allNodes {
                if case .profile = node.logon, let logon = node.resolveLogon().logon {
                    profileLogons.append((node, logon))
                }
                if case .profile = node.gateway?.logon, let logon = node.resolveGatewayLogon() {
                    profileGateways.append((node, logon))
                }
            }
        }

        element.detach()
        oldParent.detach(self)
        if let before, let beforeElement = before.element, let position = newParent.children.firstIndex(where: { $0 === before }) {
            newParentElement.insertChild(element, at: beforeElement.index)
            newParent.insert(self, at: position)
        } else {
            newParentElement.addChild(element)
            newParent.append(self)
        }

        for (node, logon) in profileLogons {
            try node.setLogon(.account(userName: logon.userName, domain: logon.domain))
        }
        for (node, logon) in profileGateways {
            node.writeGatewayAccount(logon)
        }
    }

    /// Rewrites a gateway's account in full instead of as a reference to a profile.
    private func writeGatewayAccount(_ logon: ResolvedLogon) {
        guard let settings = element?.elements(forName: "gatewaySettings").first else { return }
        for name in ["profileName", "userName", "domain"] {
            settings.elements(forName: name).forEach { settings.removeChild(at: $0.index) }
        }
        let profile = XMLElement(name: "profileName", stringValue: "Custom")
        profile.addAttribute(XMLNode.attribute(withName: "scope", stringValue: "Local") as! XMLNode)
        settings.addChild(profile)
        settings.addChild(XMLElement(name: "userName", stringValue: logon.userName))
        settings.addChild(XMLElement(name: "domain", stringValue: logon.domain))
        gateway?.logon = .custom(userName: logon.userName, domain: logon.domain)
    }

    /// Puts this node's groups or servers in name order.
    func sortChildren() {
        guard kind != .server, let element else { return }
        let sorted = children.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        for child in sorted {
            guard let childElement = child.element else { return }
            childElement.detach()
            element.addChild(childElement)
        }
        reorder(sorted)
    }

    // MARK: Accounts set further down

    /// Groups and servers beneath this node that set an account of their own.
    var logonOverrides: [RDGNode] {
        allNodes.dropFirst().filter { $0.logon != nil }
    }

    /// Makes everything beneath this node use the account it inherits. Returns how many changed.
    @discardableResult
    func clearLogonOverrides() throws -> Int {
        let overrides = logonOverrides
        for node in overrides { try node.setLogon(.inherit) }
        return overrides.count
    }

    /// Lets a server that names its own account follow the group it sits in instead, when that
    /// group supplies one. With no account to inherit it keeps its own. Returns whether it changed.
    @discardableResult
    func adoptInheritedAccount() throws -> Bool {
        guard kind == .server, logon != nil, parent?.resolveLogon().logon != nil else { return false }
        try setLogon(.inherit)
        return true
    }

    /// When every server directly in this node sets the same account, sets it once here
    /// instead and lets the servers inherit it. Returns whether anything changed.
    @discardableResult
    func hoistSharedAccount() throws -> Bool {
        let servers = children.filter { $0.kind == .server }
        guard logon == nil, !servers.isEmpty, servers.count == children.count else { return false }
        var shared: ResolvedLogon?
        for server in servers {
            guard case .custom = server.logon, let logon = server.resolveLogon().logon else { return false }
            if let shared, shared.accountKey != logon.accountKey { return false }
            shared = shared ?? logon
        }
        guard let shared else { return false }
        try setLogon(.account(userName: shared.userName, domain: shared.domain))
        for server in servers { try server.setLogon(.inherit) }
        return true
    }

    /// Removes this group or server (and everything in it) from its parent.
    func remove() throws {
        guard kind != .file, let parent, let element, let parentElement = parent.element else {
            throw RDGEditError.notEditable
        }
        parentElement.removeChild(at: element.index)
        parent.detach(self)
    }

    /// Remembers whether a group is open in the tree.
    func setExpanded(_ isExpanded: Bool) {
        expanded = isExpanded
        guard kind != .server, let properties = element?.elements(forName: "properties").first else { return }
        setText(isExpanded ? "True" : "False", of: "expanded", in: properties)
    }

    /// Writes the file this node belongs to back to where it was loaded from.
    func save() throws {
        let file = root
        guard let document = file.document, let url = file.sourceURL else { throw RDGEditError.notEditable }
        try document.xmlData(options: .nodePrettyPrint).write(to: url, options: .atomic)
    }

    /// The whole file, for saving a copy somewhere else. Passwords are never in it: ErgoRDP
    /// keeps its own in the Keychain, and any Windows-encrypted ones the file arrived with
    /// are left out of the copy.
    func exportData() throws -> Data {
        guard let document = root.document, let copy = document.copy() as? XMLDocument else {
            throw RDGEditError.notEditable
        }
        for password in try copy.nodes(forXPath: "//password") {
            (password as? XMLElement)?.setChildren(nil)
        }
        return copy.xmlData(options: .nodePrettyPrint)
    }

    private func setText(_ value: String?, of name: String, in parent: XMLElement) {
        let existing = parent.elements(forName: name).first
        guard let value, !value.isEmpty else {
            if let existing { parent.removeChild(at: existing.index) }
            return
        }
        if let existing {
            existing.stringValue = value
        } else {
            parent.addChild(XMLElement(name: name, stringValue: value))
        }
    }
}
