import Foundation

/// Decides which sessions may start now, so a wrong password is tried once rather than once per server.
///
/// Opening ten sessions with a mistyped or expired password is ten failed sign-ins, which is
/// enough to lock a Windows account. Until an account's password has produced a working session
/// in this run of the app, only one sign-in with it is in flight at a time and the rest wait.
/// A refusal drops everything that was waiting on that account.
public struct SignInGate<ID: Hashable> {
    /// Accounts with a working session since launch or since their password was last entered.
    public private(set) var proven: Set<String> = []
    /// Accounts the server refused since their password was last entered.
    public private(set) var refused: Set<String> = []
    private var waiting: [String: [ID]] = [:]
    private var trial: [String: ID] = [:]

    public init() {}

    /// Asks to start sessions for `ids`, which all sign in as `account`. Returns the ones to start now.
    public mutating func request(_ ids: [ID], account: String) -> [ID] {
        guard !refused.contains(account) else { return [] }
        if proven.contains(account) { return ids }

        var queue = waiting[account] ?? []
        for id in ids where !queue.contains(id) && trial[account] != id {
            queue.append(id)
        }
        var start: [ID] = []
        if trial[account] == nil, !queue.isEmpty {
            let first = queue.removeFirst()
            trial[account] = first
            start = [first]
        }
        waiting[account] = queue.isEmpty ? nil : queue
        return start
    }

    /// A session signed in. Returns the sessions that were waiting on this account, to start now.
    public mutating func established(_ id: ID, account: String) -> [ID] {
        proven.insert(account)
        if trial[account] == id { trial[account] = nil }
        return waiting.removeValue(forKey: account) ?? []
    }

    /// The server refused this account. Nothing more is tried until the password is entered again.
    /// Returns the sessions that were dropped.
    @discardableResult
    public mutating func refuse(account: String) -> [ID] {
        refused.insert(account)
        proven.remove(account)
        trial[account] = nil
        return waiting.removeValue(forKey: account) ?? []
    }

    /// A session ended without signing in and without being refused (host down, window closed).
    /// That says nothing about the password, so the next waiting session becomes the trial.
    public mutating func endedWithoutSigningIn(_ id: ID, account: String) -> [ID] {
        guard trial[account] == id else { return [] }
        trial[account] = nil
        guard !refused.contains(account), var queue = waiting[account], !queue.isEmpty else { return [] }
        let next = queue.removeFirst()
        waiting[account] = queue.isEmpty ? nil : queue
        trial[account] = next
        return [next]
    }

    /// A new password was entered: it is neither refused nor proven yet.
    public mutating func passwordChanged(account: String) {
        refused.remove(account)
        proven.remove(account)
    }

    /// Stops these sessions from starting later.
    public mutating func cancelWaiting(_ ids: Set<ID>) {
        for (account, queue) in waiting {
            let remaining = queue.filter { !ids.contains($0) }
            waiting[account] = remaining.isEmpty ? nil : remaining
        }
    }

    public mutating func cancelAllWaiting() {
        waiting.removeAll()
    }

    public func isWaiting(_ id: ID) -> Bool {
        waiting.values.contains { $0.contains(id) }
    }
}
