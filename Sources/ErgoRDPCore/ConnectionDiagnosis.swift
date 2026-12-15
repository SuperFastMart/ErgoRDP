import Foundation

/// Works out, from what FreeRDP logged, why a connection could not be made.
///
/// FreeRDP ends a failed connection with a general error ("The connection failed."). Its log
/// says more: which address it could not reach, and what the network answered. This turns the
/// lines that matter into a sentence, and decides which lines are worth showing at all.
public enum ConnectionDiagnosis {
    /// One line of FreeRDP's log: the part of FreeRDP that wrote it, and what it said.
    public struct Line: Equatable {
        public var function: String
        public var text: String

        public init(function: String, text: String) {
            self.function = function
            self.text = text
        }
    }

    /// False for lines FreeRDP writes on every connection whatever happens, which explain nothing.
    public static func isWorthShowing(_ line: Line) -> Bool {
        !["log_build_warn", "nsc_init_neon_int", "warn_credential_args", "nego_enable_aad"].contains(line.function)
    }

    /// The line as it appears in a server's connection log.
    public static func logText(level: String, _ line: Line, hiding secret: String? = nil) -> String {
        var text = line.text
        // FreeRDP is not known to log a password, but nothing shown here may ever contain one.
        if let secret, !secret.isEmpty { text = text.replacingOccurrences(of: secret, with: "********") }
        return "\(level): [\(line.function)] \(text)"
    }

    /// A sentence saying which machine could not be reached and why, or `nil` when the session
    /// did not end that way or the log does not say.
    ///
    /// - Parameters:
    ///   - errorName: FreeRDP's identifier for how the session ended.
    ///   - lines: what FreeRDP logged while connecting, in order.
    ///   - gatewayHost: the server's gateway, so the sentence can say when that is what failed.
    ///   - olderEncryptionAllowed: whether the session was started accepting older encryption.
    public static func reason(errorName: String, lines: [Line], gatewayHost: String? = nil,
                              olderEncryptionAllowed: Bool = false) -> String? {
        if errorName == "ERRCONNECT_TLS_CONNECT_FAILED" {
            return encryptionReason(lines: lines, hasGateway: gatewayHost != nil, olderEncryptionAllowed: olderEncryptionAllowed)
        }
        guard errorName == "ERRCONNECT_CONNECT_FAILED" || errorName == "ERRCONNECT_DNS_NAME_NOT_FOUND" else { return nil }

        // FreeRDP reports each address it gave up on with a "ConnectLayer" line, after any line
        // saying what went wrong on the way to it.
        var failures: [(host: String, port: String, cause: Cause)] = []
        var cause: Cause?
        for line in lines {
            if line.function == "freerdp_tcp_resolve_host", line.text.hasPrefix("getaddrinfo(") {
                cause = .nameNotFound
            } else if line.function == "freerdp_tcp_connect_timeout",
                      let range = line.text.range(of: " failed with error: ") {
                // "connect to 10.0.0.1:443 failed with error: Connection refused [61]"
                var answer = String(line.text[range.upperBound...])
                if let code = answer.range(of: " [", options: .backwards) { answer = String(answer[..<code.lowerBound]) }
                cause = .refusedWith(answer)
            } else if line.function == "transport_connect_layer", line.text.hasPrefix("ConnectLayer "),
                      line.text.hasSuffix(" failed") {
                // "ConnectLayer gateway.example.com:443 [10000ms] failed"
                let parts = line.text.split(separator: " ")
                guard parts.count == 4, let colon = parts[1].lastIndex(of: ":") else { continue }
                let host = String(parts[1][..<colon]), port = String(parts[1][parts[1].index(after: colon)...])
                let seconds = Int(parts[2].dropFirst().dropLast(3)).map { max(1, $0 / 1000) }
                let failure = (host: host, port: port, cause: cause ?? .noAnswer(seconds: seconds))
                // FreeRDP can try the same address more than once.
                if !failures.contains(where: { $0.host == failure.host && $0.port == failure.port }) {
                    failures.append(failure)
                }
                cause = nil
            }
        }
        guard !failures.isEmpty else { return nil }

        let sentences = failures.map { failure -> String in
            let isGateway = gatewayHost.map { $0.caseInsensitiveCompare(failure.host) == .orderedSame } ?? false
            let machine = isGateway ? "The gateway \(failure.host)" : failure.host
            switch failure.cause {
            case .nameNotFound:
                return isGateway
                    ? "The gateway’s name, \(failure.host), could not be found. Check its spelling, and that this Mac is on the network (or VPN) that knows the name."
                    : "The name \(failure.host) could not be found. Check its spelling, and that this Mac is on the network (or VPN) that knows the name."
            case .noAnswer(let seconds):
                let waited = seconds.map { " within \($0) second\($0 == 1 ? "" : "s")" } ?? ""
                return "\(machine) did not answer on port \(failure.port)\(waited). It may be switched off, out of reach of this network (is a VPN needed?), or behind a firewall."
            case .refusedWith(let answer):
                return "\(machine) could not be reached on port \(failure.port): \(explain(answer))"
            }
        }
        return sentences.joined(separator: " ")
    }

    /// True when the other end hung up while the encrypted connection (TLS) was being set up,
    /// without OpenSSL finding anything wrong itself. That is what an older Windows server does
    /// when its certificate is signed with SHA-1 and the connection does not offer to accept it.
    public static func hungUpDuringEncryption(errorName: String, lines: [Line]) -> Bool {
        errorName == "ERRCONNECT_TLS_CONNECT_FAILED"
            && lines.contains { $0.function == "freerdp_tls_handshake" }
            && !lines.contains { $0.function == "bio_err_print" }
    }

    /// Why the encrypted connection (TLS) could not be set up.
    private static func encryptionReason(lines: [Line], hasGateway: Bool, olderEncryptionAllowed: Bool) -> String? {
        guard lines.contains(where: { $0.function == "freerdp_tls_handshake" }) else { return nil }
        // When OpenSSL itself objected, FreeRDP logs its words: "[BIO_do_handshake] error:… [n]".
        if let detail = lines.first(where: { $0.function == "bio_err_print" })?.text {
            var words = detail.replacingOccurrences(of: "[BIO_do_handshake] ", with: "")
            if let count = words.range(of: " [", options: .backwards) { words = String(words[..<count.lowerBound]) }
            return "The encrypted connection could not be set up. OpenSSL reported: \(words.trimmingCharacters(in: .whitespacesAndNewlines))"
        }
        // Otherwise the other end simply hung up, which is what an older Windows server does
        // when its certificate is signed with SHA-1 and the connection will not accept that.
        let who = hasGateway ? "The server, or its gateway," : "The server"
        if olderEncryptionAllowed {
            return "\(who) hung up while the encrypted connection was being set up, even with older encryption allowed. It may only offer encryption that is no longer safe to use at all."
        }
        return "\(who) hung up while the encrypted connection was being set up. Older Windows servers do this when their certificate is signed with SHA-1, which ErgoRDP does not accept unless you allow it for the server. Connect again to be asked."
    }

    private enum Cause {
        case nameNotFound
        case noAnswer(seconds: Int?)
        /// The network's own words, such as "Connection refused".
        case refusedWith(String)
    }

    /// The operating system's words for a failed connection, with what they usually mean.
    private static func explain(_ answer: String) -> String {
        switch answer.lowercased() {
        case "connection refused":
            return "the connection was refused, so nothing there is accepting connections on that port, or a firewall turned it away."
        case "no route to host", "network is unreachable", "host is down":
            return "this Mac has no way to get there (\(answer.lowercased())). Check the network or VPN."
        case "operation timed out":
            return "it did not answer. It may be switched off, out of reach of this network, or behind a firewall."
        default:
            return answer.prefix(1).lowercased() + answer.dropFirst() + "."
        }
    }
}
