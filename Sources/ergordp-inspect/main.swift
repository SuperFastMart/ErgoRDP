import CoreGraphics
import Foundation
import ImageIO
import IOSurface
import ErgoRDPCore
import ErgoRDPSession
import UniformTypeIdentifiers

// Prints how ErgoRDP reads an .rdg file: the tree, the account each server would use,
// and the FreeRDP arguments (passwords are never read from the file, so none are shown).

// `ergordp-inspect --frame <out.png> <FreeRDP options…>` connects with the in-process session,
// waits for the remote screen, and saves it as a picture. Used to test the session without the app.
if CommandLine.arguments.count >= 4, CommandLine.arguments[1] == "--frame" {
    captureFrame(to: CommandLine.arguments[2], arguments: Array(CommandLine.arguments.dropFirst(3)))
}

// `ergordp-inspect --edit-check <file.rdg>` adds a server with its own account to the first group
// that can take one and saves the file in place. Run it on a copy, to check saving keeps a file intact.
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--edit-check" {
    do {
        let file = try RDGParser.parse(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))
        guard let group = file.allNodes.first(where: { $0.kind == .group && $0.canAddServer }) else {
            print("no group can take a server")
            exit(1)
        }
        let server = try group.addServer(address: "edit-check.example", displayName: "Edit check")
        try server.setLogon(.account(userName: "checker", domain: "EXAMPLE"))
        try file.save()
        print("added a server to “\(group.title)” and saved")
        exit(0)
    } catch {
        print("error: \(error.localizedDescription)")
        exit(1)
    }
}

// `ergordp-inspect --file-list <path…>` reports how many files and folders copying those paths
// would offer to a remote machine. Checks the file copy and paste plumbing without a session.
if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "--file-list" {
    let files = CommandLine.arguments.dropFirst(2).map { URL(fileURLWithPath: $0) }
    if let count = RemoteSession.offeredFileCount(for: files) {
        print("would offer \(count) files and folders")
        exit(0)
    }
    print("these cannot be offered")
    exit(1)
}

// `ergordp-inspect --rdp <file.rdp or folder…>` prints what importing those Remote Desktop
// files (as exported by Windows App) would add, and which files would be left out.
if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "--rdp" {
    let found = RDPImport.read(CommandLine.arguments.dropFirst(2).map { URL(fileURLWithPath: $0) })
    for item in found.items {
        let file = item.file
        var line = "\(item.name): \(file.address)"
        if let port = file.port { line += " port \(port)" }
        if let userName = file.userName { line += ", signs in as \(ResolvedLogon(userName: userName, domain: file.domain ?? "").account)" }
        if let gateway = file.gateway { line += ", through gateway \(gateway.hostName)" }
        if file.connectToConsole { line += ", console session" }
        if !file.redirectClipboard { line += ", clipboard off" }
        print(line)
    }
    found.skipped.forEach { print("skipped \($0)") }
    exit(found.items.isEmpty ? 1 : 0)
}

// `ergordp-inspect --windows-app [database]` prints the PCs ErgoRDP finds in Windows App's own
// data on this Mac: what File ▸ Import from Windows App… would offer.
if CommandLine.arguments.count >= 2, CommandLine.arguments[1] == "--windows-app" {
    do {
        let library = CommandLine.arguments.count >= 3
            ? try WindowsAppLibrary.read(databaseAt: URL(fileURLWithPath: CommandLine.arguments[2]))
            : try WindowsAppLibrary.read()
        for pc in library.pcs {
            var line = "\(pc.group ?? "(no group)") / \(pc.title): \(pc.file.address)"
            if let port = pc.file.port { line += " port \(port)" }
            if let userName = pc.file.userName { line += ", signs in as \(ResolvedLogon(userName: userName, domain: pc.file.domain ?? "").account)" }
            if let gateway = pc.file.gateway { line += ", through gateway \(gateway.hostName)" }
            if pc.file.connectToConsole { line += ", console session" }
            if !pc.file.redirectClipboard { line += ", clipboard off" }
            print(line)
        }
        library.skipped.forEach { print("skipped \($0)") }
        exit(0)
    } catch {
        print("error: \(error.localizedDescription)")
        exit(1)
    }
}

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write(Data("usage: ergordp-inspect <file.rdg>\n       ergordp-inspect --rdp <file.rdp or folder…>\n       ergordp-inspect --windows-app\n       ergordp-inspect --frame <out.png> <FreeRDP options…>\n       ergordp-inspect --file-list <path…>\n".utf8))
    exit(64)
}

do {
    let file = try RDGParser.parse(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
    print("File: \(file.title)  (\(file.servers.count) servers, \(file.credentialsProfiles.count) credential profiles)")

    func show(_ node: RDGNode, depth: Int) {
        let indent = String(repeating: "  ", count: depth)
        switch node.kind {
        case .file, .group:
            print("\(indent)[\(node.title)]")
        case .server:
            let account: String
            switch node.resolveLogon() {
            case .resolved(let logon): account = "\(logon.account) (from \(logon.definedOn))"
            case .missingProfile(let name, _): account = "MISSING PROFILE \(name)"
            case .none: account = "no logon set"
            }
            let args = FreeRDPCommand.arguments(for: node, logon: node.resolveLogon().logon, password: nil)
            print("\(indent)\(node.title)  ->  \(node.name)  as \(account)")
            print("\(indent)    \(FreeRDPCommand.redacted(args).joined(separator: " "))")
        }
        node.children.forEach { show($0, depth: depth + 1) }
    }
    show(file, depth: 0)
} catch {
    FileHandle.standardError.write(Data("error: \(error.localizedDescription)\n".utf8))
    exit(1)
}

func captureFrame(to path: String, arguments: [String]) -> Never {
    let session = RemoteSession()
    var surface: IOSurfaceRef?
    var paints = 0
    var result: Int32 = 1
    var finished = false

    session.onScreen = { newSurface, width, height in
        surface = newSurface
        print("screen: \(width)x\(height)")
    }
    session.onConnected = { print("connected") }
    session.onPaint = { paints += 1 }
    session.onPointer = { pointer in
        if case .image(_, let width, let height, _, _) = pointer { print("pointer image: \(width)x\(height)") }
    }
    session.onRemoteClipboard = { print("remote clipboard: \($0.count) characters") }
    // What the app would show for a connection that fails: the lines FreeRDP logged to the
    // session, and the reason worked out from them.
    var logged: [ConnectionDiagnosis.Line] = []
    let gateway = arguments.first { $0.hasPrefix("/gateway:g:") }
        .map { String($0.dropFirst("/gateway:g:".count).prefix { $0 != "," }) }
    session.onLog = { _, function, text in
        let line = ConnectionDiagnosis.Line(function: function, text: text)
        if ConnectionDiagnosis.isWorthShowing(line) { logged.append(line) }
    }
    session.onEnded = { wasConnected, name, text in
        print("ended: wasConnected=\(wasConnected) error=\(name.isEmpty ? "none" : name) \(text)")
        print("logged to the session: \(logged.count) lines")
        if let reason = ConnectionDiagnosis.reason(errorName: name, lines: logged, gatewayHost: gateway) {
            print("reason: \(reason)")
        }
        finished = true
    }
    // Test use only: accept whatever certificate the test server presents, for this session.
    session.certificateHandler = { question in
        print("certificate question: changed=\(question.changed) host=\(question.host)")
        return .trustOnce
    }
    session.credentialsHandler = { _, _, _ in nil }

    session.onRemoteFiles = { print("remote clipboard: files, taken: \(session.takeRemoteFiles())") }
    // ERGORDP_INSPECT_FILES starts the session with file copy and paste switched on.
    let fileClipboard = ProcessInfo.processInfo.environment["ERGORDP_INSPECT_FILES"] != nil
    guard session.start(arguments: arguments, fileClipboard: fileClipboard) else {
        print("the options were not accepted")
        exit(64)
    }

    let deadline = Date().addingTimeInterval(4)
    while !finished, Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }
    print("screen updates: \(paints)")

    // With ERGORDP_INSPECT_INPUT set, also press some keys and use the mouse, so a test server's
    // log can be checked for them. Never set this against a real machine.
    if !finished, ProcessInfo.processInfo.environment["ERGORDP_INSPECT_INPUT"] != nil {
        session.key(0, down: true)          // A
        session.key(0, down: false)
        session.key(123, down: true)        // Left arrow (an extended key)
        session.key(123, down: false)
        session.mouse(x: 321, y: 123)
        session.mouse(x: 321, y: 123, button: .left, down: true)
        session.mouse(x: 321, y: 123, button: .left, down: false)
        session.mouse(x: 321, y: 123, button: .right, down: true)
        session.mouse(x: 321, y: 123, button: .right, down: false)
        session.wheel(x: 321, y: 123, delta: 120)
        session.wheel(x: 321, y: 123, delta: -120)
        session.sendCtrlAltDelete()
        session.setLocalClipboard(text: "hello from the Mac")
        print("resize accepted: \(session.resize(width: 1024, height: 700, scalePercent: 100))")
        RunLoop.main.run(until: Date().addingTimeInterval(1))
    }

    if let surface, paints > 0 {
        IOSurfaceLock(surface, .readOnly, nil)
        let width = IOSurfaceGetWidth(surface), height = IOSurfaceGetHeight(surface)
        let rowBytes = IOSurfaceGetBytesPerRow(surface)
        let data = Data(bytes: IOSurfaceGetBaseAddress(surface), count: rowBytes * height)
        IOSurfaceUnlock(surface, .readOnly, nil)
        let info = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue)
        if let provider = CGDataProvider(data: data as CFData),
           let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: rowBytes,
                               space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info, provider: provider,
                               decode: nil, shouldInterpolate: false, intent: .defaultIntent),
           let destination = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil) {
            CGImageDestinationAddImage(destination, image, nil)
            if CGImageDestinationFinalize(destination) {
                print("saved \(width)x\(height) picture")
                result = 0
            }
        }
    }

    if !finished {
        session.stop()
        let stopDeadline = Date().addingTimeInterval(5)
        while !finished, Date() < stopDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        print(finished ? "stopped cleanly" : "did not stop in time")
    }
    exit(result)
}
