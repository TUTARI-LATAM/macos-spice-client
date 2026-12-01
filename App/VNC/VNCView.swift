import AppKit
import Carbon.HIToolbox
import VNC

/// The VNC remote desktop surface: draws the RFB framebuffer with Core Graphics and
/// forwards keyboard/mouse input to ``VNCConsoleModel``.
///
/// The view keeps its own BGRA bitmap of exactly the guest framebuffer size. Only the
/// dirty rectangles of each ``VNCFrameUpdate`` are copied in, so a steady-state frame is
/// proportional to the changed pixels, not the whole screen; drawing then scales that
/// bitmap into the view with aspect-fit. Pixels are always treated as opaque
/// (`noneSkipFirst`): the RFB framebuffer has no meaningful alpha.
///
/// Retina: the view draws at the window backing scale (`bounds` are points; Quartz scales
/// the CGImage), and scales with nearest-neighbour interpolation so guest pixels stay
/// crisp when 1:1 and don't blur.
@MainActor
final class VNCView: NSView {
    /// RFB pointer button bits.
    private enum Button {
        static let left: UInt8 = 1
        static let middle: UInt8 = 2
        static let right: UInt8 = 4
        static let wheelUp: UInt8 = 8
        static let wheelDown: UInt8 = 16
        static let wheelLeft: UInt8 = 32
        static let wheelRight: UInt8 = 64
        static let back: UInt8 = 128
    }

    private weak var model: VNCConsoleModel?

    private var framebuffer: VNCFramebuffer?
    private var pixelStorage: VNCPixelBuffer?
    private var imageWidth = 0
    private var imageHeight = 0
    private var rowBytes = 0
    private var image: CGImage?

    private var pressedKeys: [UInt16: UInt32] = [:]
    private var pressedModifiers: Set<UInt32> = []
    private var buttonMask: UInt8 = 0
    private var lastGuestPoint: (x: Int, y: Int)?
    private var scrollAccumulator = CGPoint.zero
    private var trackingArea: NSTrackingArea?
    private var resignKeyObserver: (any NSObjectProtocol)?
    /// Command keysym held on the guest wire as Super (lazy: only after a forwarded chord).
    private var superKeysym: UInt32?
    /// Command held but not yet sent as Super, so ⌘C/⌘V/⌘X stay clean Ctrl chords.
    private var pendingCommandKeysym: UInt32?

    init(model: VNCConsoleModel) {
        self.model = model
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel(String(localized: "VNC remote desktop"))
        setAccessibilityHelp(String(localized: "Screen of the virtual machine. Keys you type and clicks go to the virtual machine."))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: - Lifecycle

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let resignKeyObserver {
            NotificationCenter.default.removeObserver(resignKeyObserver)
            self.resignKeyObserver = nil
        }
        guard let window else {
            releaseAllInput()
            return
        }
        window.makeFirstResponder(self)
        resignKeyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.releaseAllInput() }
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect, .cursorUpdate],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    // MARK: - Framebuffer

    /// Applies an update from the session. Called only from the main actor, so the
    /// framebuffer's lock is held only for the duration of the copy.
    func apply(framebuffer: VNCFramebuffer, dirtyRects: [VNCRect], isResize: Bool) {
        if isResize || self.framebuffer !== framebuffer || pixelStorage == nil {
            rebuild(framebuffer)
        } else {
            self.framebuffer = framebuffer
        }
        guard let pixelStorage, let framebuffer = self.framebuffer else { return }
        let storage = pixelStorage.pointer
        let byteCount = VNCFramebuffer.bytesPerPixel
        let targetRowBytes = framebuffer.rowBytes
        framebuffer.withUnsafeBytes { source in
            guard let sourceBase = source.baseAddress else { return }
            for rect in dirtyRects where !rect.isEmpty {
                guard rect.isContained(in: framebuffer.size) else { continue }
                let sourceOffset = rect.y * framebuffer.rowBytes + rect.x * byteCount
                let targetOffset = rect.y * targetRowBytes + rect.x * byteCount
                let copyBytes = rect.width * byteCount
                for row in 0..<rect.height {
                    let destination = storage.advanced(by: targetOffset + row * targetRowBytes)
                    let origin = sourceBase.advanced(by: sourceOffset + row * framebuffer.rowBytes)
                    destination.copyMemory(from: origin, byteCount: copyBytes)
                }
            }
        }
        invalidate(dirtyRects: isResize ? nil : dirtyRects)
    }

    private func rebuild(_ framebuffer: VNCFramebuffer) {
        let newStorage = VNCPixelBuffer(byteCount: framebuffer.byteCount)
        let provider = CGDataProvider(dataInfo: nil, data: newStorage.pointer,
                                      size: framebuffer.byteCount,
                                      releaseData: { _, _, _ in })
        let newImage = provider.flatMap { provider in
            CGImage(width: framebuffer.width,
                    height: framebuffer.height,
                    bitsPerComponent: 8,
                    bitsPerPixel: 32,
                    bytesPerRow: framebuffer.rowBytes,
                    space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue
                        | CGBitmapInfo.byteOrder32Little.rawValue),
                    provider: provider,
                    decode: nil,
                    shouldInterpolate: false,
                    intent: .defaultIntent)
        }

        // Replacing the image drops the old provider first; the old pixel buffer is then
        // released (and deallocated by VNCPixelBuffer) when the property is overwritten.
        self.framebuffer = framebuffer
        imageWidth = framebuffer.width
        imageHeight = framebuffer.height
        rowBytes = framebuffer.rowBytes
        image = newImage
        pixelStorage = newStorage
        needsDisplay = true
    }

    private func invalidate(dirtyRects: [VNCRect]?) {
        guard !bounds.isEmpty else { return }
        guard let dirtyRects, !dirtyRects.isEmpty else {
            needsDisplay = true
            return
        }
        for rect in dirtyRects {
            let viewRect = viewRect(forGuestRect: rect)
            guard !viewRect.isEmpty else { continue }
            setNeedsDisplay(viewRect.insetBy(dx: -1, dy: -1))
        }
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.setFillColor(NSColor.black.cgColor)
        context.fill(bounds)
        guard let image, imageWidth > 0, imageHeight > 0 else { return }
        let destination = Self.aspectFitRect(
            imageSize: CGSize(width: imageWidth, height: imageHeight),
            in: bounds
        )
        guard destination.width > 0, destination.height > 0 else { return }
        // The view is flipped for input geometry; flip back for the CGImage so its rows
        // are not drawn upside down.
        context.saveGState()
        context.translateBy(x: 0, y: bounds.height)
        context.scaleBy(x: 1, y: -1)
        let drawRect = CGRect(x: destination.minX,
                              y: bounds.height - destination.maxY,
                              width: destination.width,
                              height: destination.height)
        context.interpolationQuality = .none
        context.draw(image, in: drawRect)
        context.restoreGState()
    }

    // MARK: - Geometry (pure, unit-tested)

    /// Aspect-fit rectangle for an image inside `bounds` (both in the same coordinate
    /// space). Returns `.zero` for empty input.
    static func aspectFitRect(imageSize: CGSize, in bounds: CGRect) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0,
              bounds.width > 0, bounds.height > 0 else { return .zero }
        let scale = min(bounds.width / imageSize.width, bounds.height / imageSize.height)
        let size = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        return CGRect(x: bounds.midX - size.width / 2,
                      y: bounds.midY - size.height / 2,
                      width: size.width,
                      height: size.height)
    }

    /// Maps a view point (flipped, points) to guest pixels, clamped to the surface.
    func guestPoint(for viewPoint: NSPoint) -> (x: Int, y: Int)? {
        Self.guestPoint(for: viewPoint,
                        imageSize: CGSize(width: imageWidth, height: imageHeight),
                        viewBounds: bounds)
    }

    /// Pure aspect-fit hit test used by ``guestPoint(for:)`` and hosted tests.
    static func guestPoint(for viewPoint: CGPoint, imageSize: CGSize,
                           viewBounds: CGRect) -> (x: Int, y: Int)? {
        guard imageSize.width > 0, imageSize.height > 0 else { return nil }
        let frame = aspectFitRect(imageSize: imageSize, in: viewBounds)
        guard frame.width > 0, frame.height > 0 else { return nil }
        let gx = (viewPoint.x - frame.minX) * imageSize.width / frame.width
        let gy = (viewPoint.y - frame.minY) * imageSize.height / frame.height
        guard gx.isFinite, gy.isFinite else { return nil }
        let width = Int(imageSize.width)
        let height = Int(imageSize.height)
        return (min(max(0, Int(gx.rounded(.down))), width - 1),
                min(max(0, Int(gy.rounded(.down))), height - 1))
    }

    /// The view rectangle covered by a guest-pixel rectangle.
    func viewRect(forGuestRect rect: VNCRect) -> CGRect {
        guard imageWidth > 0, imageHeight > 0 else { return .zero }
        let frame = Self.aspectFitRect(
            imageSize: CGSize(width: imageWidth, height: imageHeight), in: bounds)
        guard frame.width > 0, frame.height > 0 else { return .zero }
        let scaleX = frame.width / CGFloat(imageWidth)
        let scaleY = frame.height / CGFloat(imageHeight)
        return CGRect(x: frame.minX + CGFloat(rect.x) * scaleX,
                      y: frame.minY + CGFloat(rect.y) * scaleY,
                      width: CGFloat(rect.width) * scaleX,
                      height: CGFloat(rect.height) * scaleY)
    }

    // MARK: - Mouse

    override func mouseMoved(with event: NSEvent) { sendPointer(event) }
    override func mouseDragged(with event: NSEvent) { sendPointer(event) }
    override func rightMouseDragged(with event: NSEvent) { sendPointer(event) }
    override func otherMouseDragged(with event: NSEvent) { sendPointer(event) }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        setButton(Button.left, down: true, event: event)
    }
    override func mouseUp(with event: NSEvent) { setButton(Button.left, down: false, event: event) }
    override func rightMouseDown(with event: NSEvent) { setButton(Button.right, down: true, event: event) }
    override func rightMouseUp(with event: NSEvent) { setButton(Button.right, down: false, event: event) }
    override func otherMouseDown(with event: NSEvent) { setButton(Self.button(for: event), down: true, event: event) }
    override func otherMouseUp(with event: NSEvent) { setButton(Self.button(for: event), down: false, event: event) }

    private static func button(for event: NSEvent) -> UInt8 {
        switch event.buttonNumber {
        case 2: Button.middle
        case 3: Button.back
        default: Button.middle
        }
    }

    private func setButton(_ bit: UInt8, down: Bool, event: NSEvent) {
        sendPointer(event)
        let updated = down ? buttonMask | bit : buttonMask & ~bit
        guard updated != buttonMask else { return }
        buttonMask = updated
        if let point = lastGuestPoint {
            model?.sendPointer(x: point.x, y: point.y, buttonMask: buttonMask)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        sendPointer(event)
        guard let point = lastGuestPoint else { return }
        let threshold: CGFloat = event.hasPreciseScrollingDeltas ? 16 : 1
        scrollAccumulator.y += event.scrollingDeltaY
        func emit(_ bit: UInt8) {
            model?.sendPointer(x: point.x, y: point.y, buttonMask: buttonMask | bit)
            model?.sendPointer(x: point.x, y: point.y, buttonMask: buttonMask)
        }
        while abs(scrollAccumulator.y) >= threshold {
            emit(scrollAccumulator.y > 0 ? Button.wheelUp : Button.wheelDown)
            scrollAccumulator.y -= scrollAccumulator.y > 0 ? threshold : -threshold
        }
        // Horizontal wheel is not sent: RFB buttons 6/7 are Back/Forward in QEMU VNC.
        if event.phase == .ended || event.momentumPhase == .ended { scrollAccumulator = .zero }
    }

    private func sendPointer(_ event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let guest = guestPoint(for: point) else { return }
        lastGuestPoint = guest
        model?.sendPointer(x: guest.x, y: guest.y, buttonMask: buttonMask)
    }

    // MARK: - Keyboard

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self, event.type == .keyDown else {
            return super.performKeyEquivalent(with: event)
        }
        let command = event.modifierFlags.contains(.command)
        guard command else { return super.performKeyEquivalent(with: event) }

        if VNCInputMapping.isCommandEditingChord(keyCode: event.keyCode,
                                                 modifierFlags: event.modifierFlags),
           model?.mapsCommandEditingToControl ?? true {
            // ⌘C/⌘V/⌘X are the guest's Ctrl+C/V/X: never send the Command chord.
            for step in VNCInputMapping.editingChordSteps(
                keyCode: event.keyCode,
                characters: event.characters,
                shift: event.modifierFlags.contains(.shift),
                isRepeat: event.isARepeat
            ) {
                model?.sendKey(keysym: step.keysym, down: step.isDown)
            }
            return true
        }
        if VNCInputMapping.isReservedCommandChord(keyCode: event.keyCode,
                                                  charactersIgnoringModifiers: event.charactersIgnoringModifiers) {
            return super.performKeyEquivalent(with: event)
        }
        guard model?.sendsCommandKeyToGuest ?? true else {
            return super.performKeyEquivalent(with: event)
        }
        guard let keysym = VNCInputMapping.forwardedCommandKeysym(
            keyCode: event.keyCode, characters: event.characters) else {
            return false
        }
        ensureSuperDown()
        if !event.isARepeat {
            pressedKeys[event.keyCode] = keysym
        }
        model?.sendKey(keysym: keysym, down: true)
        return true
    }

    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command) {
            guard model?.sendsCommandKeyToGuest ?? true else { return }
            ensureSuperDown()
        }
        guard let keysym = VNCKeyMapping.keysym(forMacKeyCode: event.keyCode,
                                                characters: event.characters) else { return }
        if event.isARepeat {
            // RFB models key repeat as repeated down events without releases.
            model?.sendKey(keysym: keysym, down: true)
            return
        }
        guard pressedKeys[event.keyCode] != keysym else { return }
        pressedKeys[event.keyCode] = keysym
        model?.sendKey(keysym: keysym, down: true)
    }

    override func keyUp(with event: NSEvent) {
        guard let keysym = pressedKeys.removeValue(forKey: event.keyCode) else { return }
        model?.sendKey(keysym: keysym, down: false)
    }

    override func flagsChanged(with event: NSEvent) {
        guard let keysym = VNCKeyMapping.keysym(forMacKeyCode: event.keyCode,
                                                characters: event.characters) else { return }
        if event.keyCode == UInt16(kVK_CapsLock) {
            model?.sendKey(keysym: keysym, down: true)
            model?.sendKey(keysym: keysym, down: false)
            return
        }
        let isCommand = event.keyCode == UInt16(kVK_Command) || event.keyCode == UInt16(kVK_RightCommand)
        let isDown = event.modifierFlags.contains(Self.modifierFlag(for: event.keyCode) ?? .command)
        if isCommand {
            updateCommandModifier(keysym: keysym, isDown: isDown)
            return
        }
        if isDown, !pressedModifiers.contains(keysym) {
            pressedModifiers.insert(keysym)
            model?.sendKey(keysym: keysym, down: true)
        } else if !isDown, pressedModifiers.contains(keysym) {
            pressedModifiers.remove(keysym)
            model?.sendKey(keysym: keysym, down: false)
        }
    }

    private static func modifierFlag(for keyCode: UInt16) -> NSEvent.ModifierFlags? {
        switch Int(keyCode) {
        case Int(kVK_Shift), Int(kVK_RightShift): .shift
        case Int(kVK_Control), Int(kVK_RightControl): .control
        case Int(kVK_Option), Int(kVK_RightOption): .option
        case Int(kVK_Command), Int(kVK_RightCommand): .command
        case Int(kVK_CapsLock): .capsLock
        default: nil
        }
    }

    /// Tracks Command lazily: a forwarded Command chord presses Super on demand, while
    /// a plain ⌘C/⌘V/⌘X never puts Super on the wire.
    private func updateCommandModifier(keysym: UInt32, isDown: Bool) {
        if isDown {
            let forwardsCommand = model?.sendsCommandKeyToGuest ?? true
            let lazy = model?.mapsCommandEditingToControl ?? true
            if forwardsCommand && !lazy {
                if superKeysym == nil {
                    superKeysym = keysym
                    model?.sendKey(keysym: keysym, down: true)
                }
            } else if lazy && forwardsCommand {
                pendingCommandKeysym = keysym
            }
            return
        }
        if let superKeysym {
            self.superKeysym = nil
            model?.sendKey(keysym: superKeysym, down: false)
        }
        pendingCommandKeysym = nil
    }

    private func ensureSuperDown() {
        guard let pending = pendingCommandKeysym else { return }
        pendingCommandKeysym = nil
        superKeysym = pending
        model?.sendKey(keysym: pending, down: true)
    }

    // MARK: - Focus / release

    override func becomeFirstResponder() -> Bool {
        super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        releaseAllInput()
        return super.resignFirstResponder()
    }

    /// Releases every key/button the guest believes is held (avoids stuck input when the
    /// window loses focus, is closed or reconnects).
    func releaseAllInput() {
        for keysym in pressedKeys.values {
            model?.sendKey(keysym: keysym, down: false)
        }
        pressedKeys.removeAll()
        for keysym in pressedModifiers {
            model?.sendKey(keysym: keysym, down: false)
        }
        pressedModifiers.removeAll()
        if let superKeysym {
            self.superKeysym = nil
            model?.sendKey(keysym: superKeysym, down: false)
        }
        pendingCommandKeysym = nil
        if buttonMask != 0, let point = lastGuestPoint {
            buttonMask = 0
            model?.sendPointer(x: point.x, y: point.y, buttonMask: 0)
        }
        buttonMask = 0
    }
}

/// Owns the renderer's BGRA bitmap. A class (not a raw pointer property) so the view's
/// nonisolated `deinit` never has to touch MainActor state: releasing this value frees the
/// memory, and the CGImage's provider release callback does not own it.
private final class VNCPixelBuffer: @unchecked Sendable {
    let pointer: UnsafeMutableRawPointer

    init(byteCount: Int) {
        pointer = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 16)
        pointer.initializeMemory(as: UInt8.self, repeating: 0, count: byteCount)
    }

    deinit {
        pointer.deallocate()
    }
}
