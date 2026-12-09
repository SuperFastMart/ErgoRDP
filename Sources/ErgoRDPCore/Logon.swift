import Foundation

/// The user a server will be signed in as, after following inheritance and profile references.
public struct ResolvedLogon: Equatable {
    public var userName: String
    public var domain: String
    /// Title of the node the logon is defined on.
    public var definedOn: String
    /// True when the logon comes from a parent rather than the node itself.
    public var inherited: Bool
    /// Name of the credentials profile, when one was used.
    public var profileName: String?

    public init(userName: String, domain: String, definedOn: String = "", inherited: Bool = false, profileName: String? = nil) {
        // RDCMan allows "DOMAIN\user" typed into the user name field.
        if domain.isEmpty, let slash = userName.firstIndex(of: "\\") {
            self.domain = String(userName[..<slash])
            self.userName = String(userName[userName.index(after: slash)...])
        } else {
            self.userName = userName
            self.domain = domain
        }
        self.definedOn = definedOn
        self.inherited = inherited
        self.profileName = profileName
    }

    /// How the account is written for people: `domain\user`, or just the user name.
    public var account: String {
        domain.isEmpty ? userName : "\(domain)\\\(userName)"
    }

    /// Stable key for storing this account's password. Windows account names are case-insensitive.
    public var accountKey: String {
        account.lowercased()
    }
}

public enum LogonResolution: Equatable {
    case resolved(ResolvedLogon)
    /// The tree points at a profile this file does not define (for example an RDCMan global profile).
    case missingProfile(name: String, definedOn: String)
    /// No logon is set anywhere above this node.
    case none

    public var logon: ResolvedLogon? {
        if case .resolved(let logon) = self { return logon }
        return nil
    }
}

public extension RDGNode {
    /// The logon this node will use.
    func resolveLogon() -> LogonResolution {
        guard let (source, owner) = effective(\.logon) else { return .none }
        return resolve(source, definedOn: owner)
    }

    /// The logon for this node's gateway, when the gateway names its own.
    func resolveGatewayLogon() -> ResolvedLogon? {
        guard let (gateway, owner) = effective(\.gateway), let source = gateway.logon else { return nil }
        return resolve(source, definedOn: owner).logon
    }

    private func resolve(_ source: LogonSource, definedOn owner: RDGNode) -> LogonResolution {
        let inherited = owner !== self
        switch source {
        case .custom(let userName, let domain):
            guard !userName.isEmpty else { return .none }
            return .resolved(ResolvedLogon(userName: userName, domain: domain, definedOn: owner.title, inherited: inherited))
        case .profile(let name, _):
            guard let profile = root.credentialsProfiles.first(where: { $0.name == name }), !profile.userName.isEmpty else {
                return .missingProfile(name: name, definedOn: owner.title)
            }
            return .resolved(ResolvedLogon(
                userName: profile.userName,
                domain: profile.domain,
                definedOn: owner.title,
                inherited: inherited,
                profileName: name
            ))
        }
    }
}
