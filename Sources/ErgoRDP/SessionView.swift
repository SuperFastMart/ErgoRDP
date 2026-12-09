import AppKit
import Carbon.HIToolbox
import IOSurface
import SwiftUI
import ErgoRDPSession

/// Shows one remote desktop inside ErgoRDP's window and sends it the keyboard and mouse.
final class SessionView: NSView {
    let session: RemoteSession

    /// Whether the server has accepted the sign-in. Until then nothing is sent or resized.
    var isConnected = false {
        didSet { if isConnected { scheduleResize() } }
    }

    private var surface: IOSurfaceRef?
    /// Size of the remote screen in pixels.
    private var remoteSize = CGSize.zero
    private var remoteCursor: NSCursor = .arrow

    /// Shift, Control and Option keys currently held, by key code, so they can be released
    /// on the remote machine when this view loses the keyboard.
    private var heldModifiers: Set<UInt16> = []
    private var commandDown = false
    private var commandUsed = false
    private var wheelRemainder: CGFloat = 0
    private var horizontalWheelRemainder: CGFloat = 0
    private var resizeWork: DispatchWorkItem?
    private var resizeRetries = 0

    init(session: RemoteSession) {
        self.session = session
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        // Until the remote desktop has been resized to match, show it whole, scaled to fit.
        layer?.contentsGravity = .resizeAspect
        layer?.minificationFilter = .trilinear
        // At standard resolution on a Retina display each remote pixel covers four; keep them crisp.
        layer?.magnificationFilter = .nearest
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: - Screen

    func setSurface(_ surface: IOSurfaceRef, width: Int, height: Int) {
        self.surface = surface
        remoteSize = CGSize(width: width, height: height)
        refresh()
    }

    /// Shows the surface's current contents.
    func refresh() {
        guard let surface, window != nil else { return }
        IOSurfaceLock(surface, .readOnly, nil)
        let width = IOSurfaceGetWidth(surface), height = IOSurfaceGetHeight(surface)
        let rowBytes = IOSurfaceGetBytesPerRow(surface)
        let data = Data(bytes: IOSurfaceGetBaseAddress(surface), count: rowBytes * height)
        IOSurfaceUnlock(surface, .readOnly, nil)

        let info = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue)
        guard let provider = CGDataProvider(data: data as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: rowBytes,
                                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: true,
                                  intent: .defaultIntent) else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contents = image
        CATransaction.commit()
        #if DEBUG
        traceFirstFrame(image)
        #endif
    }

    #if DEBUG
    private var tracedFirstFrame = false

    /// Debug builds, with ERGORDP_TRACE set: reports the first picture put on screen, and saves it
    /// when ERGORDP_SNAPSHOT names a file. Lets an automated run confirm the view is drawing.
    private func traceFirstFrame(_ image: CGImage) {
        let environment = ProcessInfo.processInfo.environment
        guard !tracedFirstFrame, environment["ERGORDP_TRACE"] != nil else { return }
        tracedFirstFrame = true
        let scale = backingScale
        FileHandle.standardError.write(Data("view: showing \(image.width)x\(image.height) picture in a \(Int(bounds.width * scale))x\(Int(bounds.height * scale)) pixel view, in window: \(window != nil)\n".utf8))
        if let path = environment["ERGORDP_SNAPSHOT"],
           let destination = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, "public.png" as CFString, 1, nil) {
            CGImageDestinationAddImage(destination, image, nil)
            CGImageDestinationFinalize(destination)
        }
    }
    #endif

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else {
            releaseModifiers()
            return
        }
        refresh()
        scheduleResize()
    }

    // MARK: - Size

    private var backingScale: CGFloat {
        Self.pixelScale(for: window)
    }

    /// Remote pixels per point. On a Retina display this is 2, unless the user has chosen
    /// standard resolution (for older Windows versions that cannot enlarge their text to suit).
    static func pixelScale(for window: NSWindow?) -> CGFloat {
        let fullResolution = UserDefaults.standard.object(forKey: "fullResolution") as? Bool ?? true
        guard fullResolution else { return 1 }
        return window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        scheduleResize()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        scheduleResize()
    }

    /// Once the view has stopped changing size, asks the remote desktop to match it pixel for pixel.
    private func scheduleResize() {
        resizeWork?.cancel()
        guard isConnected, window != nil else { return }
        let work = DispatchWorkItem { [weak self] in self?.matchRemoteSizeToView() }
        resizeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    private func matchRemoteSizeToView() {
        guard isConnected, window != nil else { return }
        let scale = backingScale
        let width = Int(bounds.width * scale) & ~1
        let height = Int(bounds.height * scale)
        guard width >= 640, height >= 480 else { return }
        if width == Int(remoteSize.width), height == Int(remoteSize.height) {
            resizeRetries = 0
            return
        }
        if session.resize(width: width, height: height, scalePercent: Int(scale * 100)) {
            resizeRetries = 0
        } else if resizeRetries < 8 {
            // The server offers resizing a moment after sign-in; try again shortly.
            resizeRetries += 1
            let work = DispatchWorkItem { [weak self] in self?.matchRemoteSizeToView() }
            resizeWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.75, execute: work)
        }
    }

    /// Where the remote screen is drawn inside the view, in view points.
    private var screenRect: CGRect {
        guard remoteSize.width > 0, remoteSize.height > 0, bounds.width > 0, bounds.height > 0 else { return bounds }
        let scale = min(bounds.width / remoteSize.width, bounds.height / remoteSize.height)
        let size = CGSize(width: remoteSize.width * scale, height: remoteSize.height * scale)
        return CGRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2, width: size.width, height: size.height)
    }

    private func remotePoint(_ event: NSEvent) -> (x: Int, y: Int) {
        let point = convert(event.locationInWindow, from: nil)
        let rect = screenRect
        guard rect.width > 0, rect.height > 0 else { return (0, 0) }
        let x = (point.x - rect.minX) / rect.width * remoteSize.width
        let y = (point.y - rect.minY) / rect.height * remoteSize.height
        return (Int(max(0, min(remoteSize.width - 1, x))), Int(max(0, min(remoteSize.height - 1, y))))
    }

    // MARK: - Mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect, .cursorUpdate], owner: self))
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: remoteCursor)
    }

    override func cursorUpdate(with event: NSEvent) {
        remoteCursor.set()
    }

    func setPointer(_ pointer: RemotePointer) {
        switch pointer {
        case .standard:
            remoteCursor = .arrow
        case .hidden:
            remoteCursor = NSCursor(image: NSImage(size: NSSize(width: 1, height: 1)), hotSpot: .zero)
        case .image(let pixels, let width, let height, let hotX, let hotY):
            let info = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.first.rawValue)
            guard let provider = CGDataProvider(data: pixels as CFData),
                  let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info, provider: provider,
                                      decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return }
            // The remote pointer is in remote pixels; show it at the same scale as the screen.
            let rect = screenRect
            let pointsPerPixel = remoteSize.width > 0 ? rect.width / remoteSize.width : 1 / backingScale
            let size = NSSize(width: max(1, CGFloat(width) * pointsPerPixel), height: max(1, CGFloat(height) * pointsPerPixel))
            remoteCursor = NSCursor(image: NSImage(cgImage: image, size: size),
                                    hotSpot: NSPoint(x: CGFloat(hotX) * pointsPerPixel, y: CGFloat(hotY) * pointsPerPixel))
        }
        window?.invalidateCursorRects(for: self)
        if let window, window.isKeyWindow,
           bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)) {
            remoteCursor.set()
        }
    }

    private func sendMouse(_ event: NSEvent, button: RemoteSession.MouseButton = .none, down: Bool = false) {
        guard isConnected else { return }
        let point = remotePoint(event)
        session.mouse(x: point.x, y: point.y, button: button, down: down)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        sendMouse(event)
        sendMouse(event, button: .left, down: true)
    }

    override func mouseUp(with event: NSEvent) { sendMouse(event, button: .left, down: false) }
    override func mouseMoved(with event: NSEvent) { sendMouse(event) }
    override func mouseDragged(with event: NSEvent) { sendMouse(event) }

    override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        sendMouse(event)
        sendMouse(event, button: .right, down: true)
    }

    override func rightMouseUp(with event: NSEvent) { sendMouse(event, button: .right, down: false) }
    override func rightMouseDragged(with event: NSEvent) { sendMouse(event) }

    override func otherMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        sendMouse(event)
        sendMouse(event, button: .middle, down: true)
    }

    override func otherMouseUp(with event: NSEvent) { sendMouse(event, button: .middle, down: false) }
    override func otherMouseDragged(with event: NSEvent) { sendMouse(event) }

    override func scrollWheel(with event: NSEvent) {
        guard isConnected else { return }
        let point = remotePoint(event)
        // Windows counts 120 units per wheel notch. A trackpad reports points, a wheel reports lines.
        let unitsPerStep: CGFloat = event.hasPreciseScrollingDeltas ? 4 : 120
        wheelRemainder += event.scrollingDeltaY * unitsPerStep
        horizontalWheelRemainder -= event.scrollingDeltaX * unitsPerStep
        // Send in steps of at least 30 units so a slow trackpad scroll is not lost to rounding.
        if abs(wheelRemainder) >= 30 {
            let units = Int(max(-255, min(255, wheelRemainder)))
            session.wheel(x: point.x, y: point.y, delta: units)
            wheelRemainder -= CGFloat(units)
        }
        if abs(horizontalWheelRemainder) >= 30 {
            let units = Int(max(-255, min(255, horizontalWheelRemainder)))
            session.wheel(x: point.x, y: point.y, delta: units, horizontal: true)
            horizontalWheelRemainder -= CGFloat(units)
        }
    }

    // MARK: - Keyboard

    /// Shortcuts that stay with the Mac even while a session has the keyboard.
    private static let macShortcuts: Set<Int> = [kVK_ANSI_Q, kVK_ANSI_W, kVK_ANSI_H, kVK_ANSI_M, kVK_ANSI_Comma, kVK_Tab, kVK_ANSI_Grave]

    override func keyDown(with event: NSEvent) {
        guard isConnected else { return }
        session.key(event.keyCode, down: true, repeating: event.isARepeat)
    }

    override func keyUp(with event: NSEvent) {
        guard isConnected else { return }
        session.key(event.keyCode, down: false)
    }

    /// Command shortcuts are offered here before the menu bar sees them. So that Mac habits work
    /// on the remote machine, Command plus a key is sent as Control plus that key (Cmd+C copies).
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard isConnected, event.type == .keyDown, window?.firstResponder === self,
              event.modifierFlags.contains(.command),
              !Self.macShortcuts.contains(Int(event.keyCode)) else {
            return super.performKeyEquivalent(with: event)
        }
        commandUsed = true
        let control = UInt16(kVK_Control)
        let controlAlreadyHeld = heldModifiers.contains(control) || heldModifiers.contains(UInt16(kVK_RightControl))
        if !controlAlreadyHeld { session.key(control, down: true) }
        // macOS does not report the release of a key pressed with Command, so send both now.
        session.key(event.keyCode, down: true)
        session.key(event.keyCode, down: false)
        if !controlAlreadyHeld { session.key(control, down: false) }
        return true
    }

    override func flagsChanged(with event: NSEvent) {
        guard isConnected else { return }
        let code = event.keyCode
        let flags = event.modifierFlags
        switch Int(code) {
        case kVK_Command, kVK_RightCommand:
            if flags.contains(.command) {
                commandDown = true
                commandUsed = false
            } else {
                // Command pressed and released on its own is the Windows key (opens the Start menu).
                // Command used for a shortcut, or to switch away from ErgoRDP, is not.
                if commandDown, !commandUsed, window?.firstResponder === self, window?.isKeyWindow == true {
                    session.key(UInt16(kVK_Command), down: true)
                    session.key(UInt16(kVK_Command), down: false)
                }
                commandDown = false
            }
        case kVK_CapsLock:
            session.key(code, down: true)
            session.key(code, down: false)
        case kVK_Shift, kVK_RightShift:
            forwardModifier(code, isDown: flags.contains(.shift))
        case kVK_Control, kVK_RightControl:
            forwardModifier(code, isDown: flags.contains(.control))
        case kVK_Option, kVK_RightOption:
            forwardModifier(code, isDown: flags.contains(.option))
        default:
            break
        }
        // Any other key going down while Command is held means Command was not pressed alone.
        if commandDown, Int(code) != kVK_Command, Int(code) != kVK_RightCommand { commandUsed = true }
    }

    private func forwardModifier(_ code: UInt16, isDown: Bool) {
        if isDown, !heldModifiers.contains(code) {
            heldModifiers.insert(code)
            session.key(code, down: true)
        } else if heldModifiers.contains(code) {
            heldModifiers.remove(code)
            session.key(code, down: false)
        }
    }

    /// Lets go of every modifier on the remote machine, so none is left stuck down.
    private func releaseModifiers() {
        for code in heldModifiers { session.key(code, down: false) }
        heldModifiers.removeAll()
        commandDown = false
    }

    override func resignFirstResponder() -> Bool {
        releaseModifiers()
        return super.resignFirstResponder()
    }

    func windowLostKeyboard() {
        releaseModifiers()
    }
}

/// Puts a session's view into the SwiftUI layout. The view belongs to the session and outlives
/// this wrapper, so switching to another server and back keeps the same picture.
struct SessionContainer: NSViewRepresentable {
    let sessionView: SessionView

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        attach(to: container)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        if sessionView.superview !== container { attach(to: container) }
    }

    private func attach(to container: NSView) {
        container.subviews.forEach { $0.removeFromSuperview() }
        sessionView.removeFromSuperview()
        sessionView.frame = container.bounds
        sessionView.autoresizingMask = [.width, .height]
        container.addSubview(sessionView)
        // Give the session the keyboard as soon as it is on screen.
        DispatchQueue.main.async {
            sessionView.window?.makeFirstResponder(sessionView)
        }
    }
}

/// The Windows keyboard layout that matches the Mac's current keyboard, where known.
enum KeyboardLayout {
    static var current: UInt32? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let pointer = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return nil }
        let identifier = Unmanaged<CFString>.fromOpaque(pointer).takeUnretainedValue() as String
        let name = identifier.replacingOccurrences(of: "com.apple.keylayout.", with: "")
        return layouts[name]
    }

    private static let layouts: [String: UInt32] = [
        "British": 0x809, "British-PC": 0x809, "Irish": 0x1809,
        "US": 0x409, "ABC": 0x409, "USExtended": 0x409, "USInternational-PC": 0x20409,
        "Australian": 0xC09, "Canadian": 0x1009,
        "German": 0x407, "French": 0x40C, "French-PC": 0x40C, "Spanish": 0x40A, "Spanish-ISO": 0x40A,
        "Italian": 0x410, "Italian-Pro": 0x410, "Dutch": 0x413, "Swedish": 0x41D, "Swedish-Pro": 0x41D,
        "Norwegian": 0x414, "Danish": 0x406, "Finnish": 0x40B, "Portuguese": 0x816, "Brazilian": 0x416,
        "Swiss German": 0x807, "Swiss French": 0x100C, "Polish": 0x415, "PolishPro": 0x415,
    ]
}
