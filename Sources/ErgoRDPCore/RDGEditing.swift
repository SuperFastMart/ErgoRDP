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
