import Foundation
import FreeRDPBridge
import IOSurface

/// A certificate the server presented that needs a decision.
public struct CertificateQuestion {
    public let host: String
    public let port: Int
    public let commonName: String
    public let subject: String
    public let issuer: String
    public let fingerprint: String
    /// True when this server was seen before with a different certificate.
    public let changed: Bool
    public let previousFingerprint: String
}

public enum CertificateAnswer {
    case reject
    /// Accept and remember.
    case trust
    /// Accept for this session only.
    case trustOnce
}

public struct Credentials {
    public var userName: String
    public var domain: String
    public var password: String

    public init(userName: String, domain: String, password: String) {
        self.userName = userName
        self.domain = domain
        self.password = password
    }
}

/// How the remote machine wants the mouse pointer to look.
public enum RemotePointer {
    case standard
    case hidden
    /// BGRA pixels, `width * height * 4` bytes.
    case image(pixels: Data, width: Int, height: Int, hotX: Int, hotY: Int)
}

/// How serious a line of the connection engine's log is.
public enum SessionLogLevel: Int32 {
    case info = 2, warning = 3, error = 4
}

/// One remote desktop connection running inside this process.
///
/// Create it, set the handlers, then call `start`. Use it from the main thread. The `on…`
/// handlers are called on the main thread. The two `…Handler` questions are called on the
/// session's own thread, which waits for the answer.
public final class RemoteSession {
    /// The remote screen is drawn into this surface (BGRA, opaque) at this pixel size.
    public var onScreen: ((IOSurfaceRef, Int, Int) -> Void)?
    public var onConnected: (() -> Void)?
    /// The surface's contents changed.
    public var onPaint: (() -> Void)?
    public var onPointer: ((RemotePointer) -> Void)?
    public var onRemoteClipboard: ((String) -> Void)?
    /// The remote clipboard now holds files. Call `takeRemoteFiles()` to make them pasteable here.
    public var onRemoteFiles: (() -> Void)?
    /// FreeRDP logged something about this session while connecting, signing in or ending:
    /// how serious it is, the part of FreeRDP that said it, and what it said.
    public var onLog: ((SessionLogLevel, String, String) -> Void)?
    /// Always the last call: whether the session had connected, and FreeRDP's error identifier
    /// (empty if none) and description.
    public var onEnded: ((Bool, String, String) -> Void)?

    public var certificateHandler: ((CertificateQuestion) -> CertificateAnswer)?
    /// Asked when the server wants credentials that were not supplied: (for the gateway, suggested
    /// user name, suggested domain). Return nil to give up.
    public var credentialsHandler: ((Bool, String, String) -> Credentials?)?

    private var handle: OpaquePointer?
    private let paintLock = NSLock()
    private var paintPending = false

    public init() {}

    public var isRunning: Bool { handle != nil }

    /// Starts connecting. `arguments` are FreeRDP options such as "/v:host" and "/u:user".
    /// Returns false if the options were not accepted; otherwise `onEnded` will be called.
    /// `fileClipboard` lets files be copied and pasted as well as text.
    public func start(arguments: [String], fileClipboard: Bool = false) -> Bool {
        guard handle == nil else { return false }
        // The session keeps this object alive until it has ended.
        let user = Unmanaged.passRetained(self).toOpaque()
        var callbacks = ErgoRDPCallbacks()
        callbacks.user = user
        callbacks.screen = { user, surface, width, height in
            guard let user, let surface else { return }
            let session = Unmanaged<RemoteSession>.fromOpaque(user).takeUnretainedValue()
            let retained = Unmanaged<IOSurfaceRef>.fromOpaque(surface).takeUnretainedValue()
            DispatchQueue.main.async { session.onScreen?(retained, Int(width), Int(height)) }
        }
        callbacks.connected = { user in
            guard let user else { return }
            let session = Unmanaged<RemoteSession>.fromOpaque(user).takeUnretainedValue()
            DispatchQueue.main.async { session.onConnected?() }
        }
        callbacks.painted = { user in
            guard let user else { return }
            Unmanaged<RemoteSession>.fromOpaque(user).takeUnretainedValue().painted()
        }
        callbacks.pointer = { user, kind, pixels, width, height, hotX, hotY in
            guard let user else { return }
            let session = Unmanaged<RemoteSession>.fromOpaque(user).takeUnretainedValue()
            let pointer: RemotePointer
            if kind == ErgoRDPPointerImage, let pixels, width > 0, height > 0 {
                let data = Data(bytes: pixels, count: Int(width) * Int(height) * 4)
                pointer = .image(pixels: data, width: Int(width), height: Int(height), hotX: Int(hotX), hotY: Int(hotY))
            } else if kind == ErgoRDPPointerHidden {
                pointer = .hidden
            } else {
                pointer = .standard
            }
            DispatchQueue.main.async { session.onPointer?(pointer) }
        }
        callbacks.certificate = { user, certificate in
            guard let user, let certificate = certificate?.pointee else { return ErgoRDPCertificateReject }
            let session = Unmanaged<RemoteSession>.fromOpaque(user).takeUnretainedValue()
            let question = CertificateQuestion(
                host: String(cString: certificate.host),
                port: Int(certificate.port),
                commonName: String(cString: certificate.commonName),
                subject: String(cString: certificate.subject),
                issuer: String(cString: certificate.issuer),
                fingerprint: String(cString: certificate.fingerprint),
                changed: certificate.changed,
                previousFingerprint: String(cString: certificate.previousFingerprint)
            )
            switch session.certificateHandler?(question) ?? .reject {
            case .reject: return ErgoRDPCertificateReject
            case .trust: return ErgoRDPCertificateTrust
            case .trustOnce: return ErgoRDPCertificateTrustOnce
            }
        }
        callbacks.credentials = { user, forGateway, userName, domain, password, capacity in
            guard let user, let userName, let domain, let password else { return false }
            let session = Unmanaged<RemoteSession>.fromOpaque(user).takeUnretainedValue()
            guard let answer = session.credentialsHandler?(forGateway, String(cString: userName), String(cString: domain)) else {
                return false
            }
            strlcpy(userName, answer.userName, Int(capacity))
            strlcpy(domain, answer.domain, Int(capacity))
            strlcpy(password, answer.password, Int(capacity))
            return true
        }
        callbacks.remoteClipboard = { user, text in
            guard let user, let text else { return }
            let session = Unmanaged<RemoteSession>.fromOpaque(user).takeUnretainedValue()
            let string = String(cString: text)
            DispatchQueue.main.async { session.onRemoteClipboard?(string) }
        }
        callbacks.remoteFiles = { user in
            guard let user else { return }
            let session = Unmanaged<RemoteSession>.fromOpaque(user).takeUnretainedValue()
            DispatchQueue.main.async { session.onRemoteFiles?() }
        }
        callbacks.log = { user, level, function, text in
            guard let user, let function, let text, let level = SessionLogLevel(rawValue: Int32(level.rawValue)) else { return }
            let session = Unmanaged<RemoteSession>.fromOpaque(user).takeUnretainedValue()
            let source = String(cString: function), message = String(cString: text)
            DispatchQueue.main.async { session.onLog?(level, source, message) }
        }
        callbacks.ended = { user, wasConnected, errorName, errorText in
            guard let user else { return }
            let session = Unmanaged<RemoteSession>.fromOpaque(user).takeUnretainedValue()
            let name = errorName.map { String(cString: $0) } ?? ""
            let text = errorText.map { String(cString: $0) } ?? ""
            DispatchQueue.main.async {
                if let handle = session.handle {
                    ergordp_session_release(handle)
                    session.handle = nil
                }
                session.onEnded?(wasConnected, name, text)
                Unmanaged<RemoteSession>.fromOpaque(user).release()
            }
        }

        let strings = arguments.map { strdup($0) }
        // The arguments can include a password: clear these copies before letting them go.
        defer {
            for string in strings {
                guard let string else { continue }
                let length = strlen(string)
                _ = memset_s(string, length, 0, length)
                free(string)
            }
        }
        let pointers = strings.map { UnsafePointer<CChar>($0) }
        handle = pointers.withUnsafeBufferPointer { buffer in
            ergordp_session_start(buffer.baseAddress, Int32(buffer.count), &callbacks, fileClipboard)
        }
        if handle == nil {
            Unmanaged<RemoteSession>.fromOpaque(user).release()
            return false
        }
        return true
    }

    /// Several screen updates can arrive between two display refreshes; pass on one notice for them all.
    private func painted() {
        paintLock.lock()
        let alreadyPending = paintPending
        paintPending = true
        paintLock.unlock()
        guard !alreadyPending else { return }
        DispatchQueue.main.async {
            self.paintLock.lock()
            self.paintPending = false
            self.paintLock.unlock()
            self.onPaint?()
        }
    }

    /// Asks the session to disconnect. `onEnded` follows.
    public func stop() {
        if let handle { ergordp_session_stop(handle) }
    }

    public enum MouseButton: Int32 {
        case none = 0, left = 1, right = 2, middle = 3
    }

    /// `x` and `y` are in remote screen pixels.
    public func mouse(x: Int, y: Int, button: MouseButton = .none, down: Bool = false) {
        if let handle { ergordp_session_mouse(handle, Int32(x), Int32(y), button.rawValue, down) }
    }

    /// `delta` is 120 per wheel notch, positive away from the user (or to the right).
    public func wheel(x: Int, y: Int, delta: Int, horizontal: Bool = false) {
        if let handle { ergordp_session_wheel(handle, Int32(x), Int32(y), Int32(delta), horizontal) }
    }

    /// `keyCode` is the hardware key code from the key event.
    public func key(_ keyCode: UInt16, down: Bool, repeating: Bool = false) {
        if let handle { ergordp_session_key(handle, keyCode, down, repeating) }
    }

    public func sendCtrlAltDelete() {
        if let handle { ergordp_session_ctrl_alt_del(handle) }
    }

    /// Asks the remote desktop to change to this pixel size. False if the server cannot (yet).
    @discardableResult
    public func resize(width: Int, height: Int, scalePercent: Int) -> Bool {
        guard let handle else { return false }
        return ergordp_session_resize(handle, Int32(width), Int32(height), Int32(scalePercent))
    }

    /// Tells the remote machine what the local clipboard holds. Files are only offered by a
    /// session started with `fileClipboard`. Nothing is sent until the remote machine pastes.
    public func setLocalClipboard(text: String?, files: [URL] = []) {
        if let handle { ergordp_session_set_local_clipboard(handle, text, Self.uriList(for: files)) }
    }

    /// Puts the files the remote clipboard holds on the Mac's pasteboard; each is fetched when
    /// it is pasted. Main thread only. Returns whether the pasteboard now holds them.
    public func takeRemoteFiles() -> Bool {
        guard let handle else { return false }
        return ergordp_session_take_remote_files(handle)
    }

    /// The form FreeRDP wants a list of local files in: one "file:///path" per line, with no
    /// trailing slash on folders (it rejects those) and no blank lines.
    static func uriList(for files: [URL]) -> String? {
        let lines = files.filter(\.isFileURL).map {
            URL(fileURLWithPath: $0.standardizedFileURL.path, isDirectory: false).absoluteString
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\r\n")
    }

    /// How many files and folders would be offered to a remote machine for these (folders are
    /// walked), or `nil` if they cannot be offered, for example because a name has a character
    /// Windows does not allow.
    public static func offeredFileCount(for files: [URL]) -> Int? {
        guard let list = uriList(for: files) else { return nil }
        let count = ergordp_file_list_count(list)
        return count < 0 ? nil : Int(count)
    }
}
