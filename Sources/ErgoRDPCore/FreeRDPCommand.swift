import Foundation

public struct LaunchOptions: Equatable {
    public var defaultWidth: Int
    public var defaultHeight: Int
    /// Set for a session shown inside ErgoRDP's own window: the remote desktop is made exactly
    /// this many pixels, whatever size the .rdg file asks for.
    public var embeddedSize: EmbeddedSize?
    /// Windows keyboard layout identifier matching the Mac's keyboard, for example 0x809 for UK.
    public var keyboardLayout: UInt32?

    public struct EmbeddedSize: Equatable {
        public var width: Int
        public var height: Int
        /// 100 for a standard display, 200 for Retina: Windows draws text and controls this much larger.
        public var scalePercent: Int

        public init(width: Int, height: Int, scalePercent: Int) {
            self.width = width
            self.height = height
            self.scalePercent = scalePercent
        }
    }

    public init(defaultWidth: Int = 1600, defaultHeight: Int = 900, embeddedSize: EmbeddedSize? = nil, keyboardLayout: UInt32? = nil) {
        self.defaultWidth = defaultWidth
        self.defaultHeight = defaultHeight
        self.embeddedSize = embeddedSize
        self.keyboardLayout = keyboardLayout
    }
}

/// Turns a server and its inherited settings into FreeRDP 3 arguments.
public enum FreeRDPCommand {
    /// Arguments for one session. They are handed to FreeRDP on its standard input
    /// (`/args-from:stdin`), never on the command line, so the password does not show up in `ps`.
    public static func arguments(
        for server: RDGNode,
        logon: ResolvedLogon?,
        password: String?,
        options: LaunchOptions = LaunchOptions()
    ) -> [String] {
        var args: [String] = []

        let connection = server.effective(\.connection)?.value
        args.append("/v:" + hostArgument(clean(server.name), port: connection?.port))

        if let logon {
            args.append("/u:" + clean(logon.userName))
            if !logon.domain.isEmpty { args.append("/d:" + clean(logon.domain)) }
            if let password, !password.isEmpty { args.append("/p:" + clean(password)) }
        }

        args.append("/t:" + clean(server.title))
        // Trust a server's certificate the first time, refuse if it later changes.
        args.append("/cert:tofu")
        if options.embeddedSize == nil {
            // FreeRDP's own app: ErgoRDP reports progress and errors itself.
            args.append("-sdl-connection-dialog")
        }
        if let layout = options.keyboardLayout {
            args.append("/kbd:layout:0x" + String(layout, radix: 16))
        }

        if connection?.connectToConsole == true { args.append("/admin") }

        let desktop = server.effective(\.remoteDesktop)?.value
        if let size = options.embeddedSize {
            // The protocol wants an even width.
            let width = max(640, min(8192, size.width)) & ~1
            let height = max(480, min(8192, size.height))
            args.append("/size:\(width)x\(height)")
            args.append("+dynamic-resolution")
            if size.scalePercent > 100 {
                let scale = min(500, size.scalePercent)
                args.append("/scale-desktop:\(scale)")
                args.append("/scale-device:\(scale >= 180 ? 180 : (scale >= 140 ? 140 : 100))")
            }
        } else if desktop?.fullScreen == true {
            args.append("/f")
        } else {
            let width = desktop?.width ?? options.defaultWidth
            let height = desktop?.height ?? options.defaultHeight
            args.append("/size:\(width)x\(height)")
            // Resizing the window resizes the remote desktop.
            args.append("+dynamic-resolution")
        }

        let clipboard = server.effective(\.localResources)?.value.redirectClipboard ?? true
        args.append(clipboard ? "+clipboard" : "-clipboard")

        if let gateway = server.effective(\.gateway)?.value, gateway.enabled {
            let host = clean(gateway.hostName)
            // The gateway option is comma separated, so a value with a comma cannot be passed safely.
            if !host.isEmpty, !host.contains(",") {
                var parts = ["g:" + host]
                if let gatewayLogon = server.resolveGatewayLogon() {
                    let user = clean(gatewayLogon.userName)
                    let domain = clean(gatewayLogon.domain)
                    if !user.isEmpty, !user.contains(",") { parts.append("u:" + user) }
                    if !domain.isEmpty, !domain.contains(",") { parts.append("d:" + domain) }
                }
                args.append("/gateway:" + parts.joined(separator: ","))
            }
        }

        return args
    }

    /// The text written to FreeRDP's standard input: one argument per line.
    public static func stdinPayload(_ arguments: [String]) -> Data {
        Data((arguments.joined(separator: "\n") + "\n").utf8)
    }

    /// The arguments with any password masked, safe to show or log.
    public static func redacted(_ arguments: [String]) -> [String] {
        arguments.map { $0.hasPrefix("/p:") ? "/p:********" : $0 }
    }

    /// FreeRDP reads one argument per line, so a line break inside a value from an .rdg file
    /// would smuggle in an extra argument. Control characters are never valid in these values.
    static func clean(_ value: String) -> String {
        let scalars = value.unicodeScalars.filter { scalar in
            !(scalar.properties.generalCategory == .control
                || scalar.properties.generalCategory == .lineSeparator
                || scalar.properties.generalCategory == .paragraphSeparator)
        }
        return String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespaces)
    }

    static func hostArgument(_ host: String, port: Int?) -> String {
        guard let port, port != 3389, (1...65535).contains(port) else { return host }
        // A bare IPv6 address needs brackets before a port can follow it.
        if host.contains(":"), !host.hasPrefix("[") { return "[\(host)]:\(port)" }
        return "\(host):\(port)"
    }
}

/// Reads meaning out of FreeRDP's log output and exit status.
public enum FreeRDPOutcome {
    private static let authFailures: [(marker: String, message: String)] = [
        ("ERRCONNECT_ACCOUNT_LOCKED_OUT", "The account is locked out."),
        ("ERRCONNECT_ACCOUNT_DISABLED", "The account is disabled."),
        ("ERRCONNECT_ACCOUNT_EXPIRED", "The account has expired."),
        ("ERRCONNECT_ACCOUNT_RESTRICTION", "The account is not allowed to sign in here."),
        ("ERRCONNECT_PASSWORD_MUST_CHANGE", "The password must be changed before signing in."),
        ("ERRCONNECT_PASSWORD_CERTAINLY_EXPIRED", "The password has expired."),
        ("ERRCONNECT_PASSWORD_EXPIRED", "The password has expired."),
        ("ERRCONNECT_WRONG_PASSWORD", "The user name or password was rejected."),
        ("ERRCONNECT_LOGON_FAILURE", "The user name or password was rejected."),
        ("ERRCONNECT_AUTHENTICATION_FAILED", "The user name or password was rejected."),
        ("STATUS_LOGON_FAILURE", "The user name or password was rejected."),
        ("SEC_E_LOGON_DENIED", "The user name or password was rejected."),
    ]

    /// A plain message when a log line shows the server refused the sign-in, otherwise `nil`.
    /// Repeating a refused sign-in can lock the account, so callers stop retrying on this.
    public static func authFailure(in line: String) -> String? {
        authFailures.first { line.contains($0.marker) }?.message
    }

    /// The human part of a FreeRDP error line, or `nil` for lines that are not errors.
    public static func errorMessage(in line: String) -> String? {
        guard line.contains("[ERROR]") else { return nil }
        // FreeRDP prints its certificate notices at error level even when it goes on to accept
        // the certificate, so they do not explain why a session ended.
        guard !line.contains("[tls_print_") else { return nil }
        guard let range = line.range(of: "]: ", options: .backwards) else { return nil }
        let message = line[range.upperBound...].trimmingCharacters(in: .whitespaces)
        return message.isEmpty ? nil : message
    }

    /// True for the line FreeRDP logs when it sets up the remote screen, which only happens
    /// after the server has accepted the sign-in.
    public static func sessionEstablished(in line: String) -> Bool {
        line.contains("[gdi_init_ex]")
    }

    /// True when FreeRDP reports that a server presented a different certificate from the one
    /// remembered for it. FreeRDP then asks, in the session window, whether to trust the new one.
    public static func certificateChanged(in line: String) -> Bool {
        line.contains("NEW HOST IDENTIFICATION")
    }

    /// FreeRDP follows some error lines with a plain sentence on a line of its own, such as
    /// "The connection failed.". Log lines always start with a bracketed timestamp.
    public static func isPlainMessage(_ line: String) -> Bool {
        guard let first = line.first else { return false }
        return first != "[" && line.count < 200
    }

    /// Exit statuses below 128 are FreeRDP reporting how an established session ended.
    public static func endedNormally(exitCode: Int32) -> Bool {
        (0..<128).contains(exitCode)
    }
}
