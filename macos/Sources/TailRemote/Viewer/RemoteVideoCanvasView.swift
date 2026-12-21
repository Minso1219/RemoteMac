import AppKit
import CoreGraphics
import WebRTC

@MainActor
final class RemoteVideoCanvasView: NSView {
    private let videoView = SampleBufferVideoView(frame: .zero)
    private let frameObserver = VideoFrameSizeObserver()
    private let dropHighlightLayer = CALayer()
    private var attachedTrack: RTCVideoTrack?
    private var videoSize: CGSize = .zero
    private var trackingArea: NSTrackingArea?
    private var currentCursorShape: String = "default"
    private var isDraggingFiles = false
    private var lastHoverSentAt: TimeInterval = 0
    private var lastModifierFlags: NSEvent.ModifierFlags = []

    var onMouseMove: ((Double, Double, Int, Bool) -> Void)?
    var onMouseButton: ((Bool, Int, Double, Double, Int) -> Void)?
    var onScrollWheel: ((Double, Double, Bool, Double?, Double?, Int) -> Void)?
    var onKey: ((Bool, String, Int, Bool) -> Void)?
    var onModifiersChanged: ((Int) -> Void)?
    var onPasteShortcut: (() -> Void)?
    var onFirstFrame: (() -> Void)?
    var onFilesDropped: (([URL], Double, Double) -> Void)?
    var onLocalMouseLocation: ((NSPoint?) -> Void)?
    var onCanvasClicked: (() -> Void)?

    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor

        videoView.translatesAutoresizingMaskIntoConstraints = true
        addSubview(videoView)

        dropHighlightLayer.borderColor = NSColor.controlAccentColor.cgColor
        dropHighlightLayer.borderWidth = 3
        dropHighlightLayer.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.08).cgColor
        dropHighlightLayer.isHidden = true
        layer?.addSublayer(dropHighlightLayer)

        frameObserver.onSizeChange = { [weak self] size in
            self?.videoSize = size
            self?.layoutVideoView()
        }
        frameObserver.onFirstFrame = { [weak self] in
            self?.onFirstFrame?()
        }

        registerForDraggedTypes([.fileURL])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func attach(videoTrack: RTCVideoTrack) {
        detachVideoTrack()
        frameObserver.reset()
        attachedTrack = videoTrack
        videoTrack.add(videoView)
        videoTrack.add(frameObserver)
        layoutVideoView()
    }

    func detachVideoTrack() {
        if let track = attachedTrack {
            track.remove(videoView)
            track.remove(frameObserver)
        }
        attachedTrack = nil
        videoView.clear()
    }

    func setCursorShape(_ shape: String) {
        currentCursorShape = shape
        window?.invalidateCursorRects(for: self)
    }

    func normalizedPoint(for windowPoint: NSPoint) -> (x: Double, y: Double)? {
        let local = convert(windowPoint, from: nil)
        let targetRect = videoView.frame.isEmpty ? bounds : videoView.frame
        guard targetRect.width > 0, targetRect.height > 0 else { return nil }
        let nx = (local.x - targetRect.minX) / targetRect.width
        let ny = 1.0 - (local.y - targetRect.minY) / targetRect.height
        return (max(0.0, min(1.0, nx)), max(0.0, min(1.0, ny)))
    }

    override func layout() {
        super.layout()
        layoutVideoView()
        dropHighlightLayer.frame = bounds
        syncBackingScale()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        syncBackingScale()
    }

    private func syncBackingScale() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        layer?.contentsScale = scale
        videoView.layer?.contentsScale = scale
        videoView.displayLayer.contentsScale = scale
        for subview in videoView.subviews {
            subview.layer?.contentsScale = scale
        }
    }

    private func layoutVideoView() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        if videoSize.width <= 0 || videoSize.height <= 0 {
            videoView.frame = bounds
            return
        }
        let videoAspect = videoSize.width / videoSize.height
        let viewAspect = bounds.width / bounds.height
        let rect: NSRect
        if viewAspect > videoAspect {
            let h = bounds.height
            let w = h * videoAspect
            rect = NSRect(x: (bounds.width - w) * 0.5, y: 0, width: w, height: h)
        } else {
            let w = bounds.width
            let h = w / videoAspect
            rect = NSRect(x: 0, y: (bounds.height - h) * 0.5, width: w, height: h)
        }
        videoView.frame = rect
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect, .cursorUpdate],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: Self.cursor(for: currentCursorShape))
    }

    override func cursorUpdate(with event: NSEvent) {
        Self.cursor(for: currentCursorShape).set()
    }

    private static let invisibleCursor: NSCursor = {
        let img = NSImage(size: NSSize(width: 1, height: 1))
        return NSCursor(image: img, hotSpot: .zero)
    }()

    static func cursor(for shape: String) -> NSCursor {
        switch shape {
        case "none": return invisibleCursor
        case "text": return .iBeam
        case "pointer": return .pointingHand
        case "crosshair": return .crosshair
        case "grab": return .openHand
        case "grabbing": return .closedHand
        case "ew-resize": return .resizeLeftRight
        case "ns-resize": return .resizeUpDown
        case "not-allowed": return .operationNotAllowed
        default: return .arrow
        }
    }

    // MARK: - Mouse Events

    private func modifiers(from event: NSEvent) -> Int {
        NativeInputEncoder.modifierBits(from: event.cgEvent?.flags ?? [])
    }

    override func mouseMoved(with event: NSEvent) {
        onLocalMouseLocation?(convert(event.locationInWindow, from: nil))
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastHoverSentAt >= 0.002 else { return }
        lastHoverSentAt = now
        guard let pt = normalizedPoint(for: event.locationInWindow) else { return }
        onMouseMove?(pt.x, pt.y, modifiers(from: event), false)
    }

    override func mouseExited(with event: NSEvent) {
        onLocalMouseLocation?(nil)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let pt = normalizedPoint(for: event.locationInWindow) else { return }
        onMouseMove?(pt.x, pt.y, modifiers(from: event), true)
    }

    override func rightMouseDragged(with event: NSEvent) {
        mouseDragged(with: event)
    }

    override func otherMouseDragged(with event: NSEvent) {
        mouseDragged(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        onCanvasClicked?()
        guard let pt = normalizedPoint(for: event.locationInWindow) else { return }
        onMouseButton?(true, 0, pt.x, pt.y, modifiers(from: event))
    }

    override func mouseUp(with event: NSEvent) {
        guard let pt = normalizedPoint(for: event.locationInWindow) else { return }
        onMouseButton?(false, 0, pt.x, pt.y, modifiers(from: event))
    }

    override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let pt = normalizedPoint(for: event.locationInWindow) else { return }
        onMouseButton?(true, 2, pt.x, pt.y, modifiers(from: event))
    }

    override func rightMouseUp(with event: NSEvent) {
        guard let pt = normalizedPoint(for: event.locationInWindow) else { return }
        onMouseButton?(false, 2, pt.x, pt.y, modifiers(from: event))
    }

    override func otherMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let pt = normalizedPoint(for: event.locationInWindow) else { return }
        onMouseButton?(true, NativeInputEncoder.remoteButton(forAppKitButton: event.buttonNumber), pt.x, pt.y, modifiers(from: event))
    }

    override func otherMouseUp(with event: NSEvent) {
        guard let pt = normalizedPoint(for: event.locationInWindow) else { return }
        onMouseButton?(false, NativeInputEncoder.remoteButton(forAppKitButton: event.buttonNumber), pt.x, pt.y, modifiers(from: event))
    }

    override func scrollWheel(with event: NSEvent) {
        let pt = normalizedPoint(for: event.locationInWindow)
        let isPixel = event.hasPreciseScrollingDeltas
        // Host expects browser-style wheel delta (negative deltaY = scroll up).
        let dx = -event.scrollingDeltaX
        let dy = -event.scrollingDeltaY
        onScrollWheel?(dx, dy, isPixel, pt?.x, pt?.y, modifiers(from: event))
    }

    // MARK: - Keyboard Events

    override func keyDown(with event: NSEvent) {
        let mods = modifiers(from: event)
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.keyCode == 0x09 && flags == .command {
            onPasteShortcut?()
            return
        }
        guard let code = NativeInputEncoder.domCode(for: CGKeyCode(event.keyCode)) else { return }
        onKey?(true, code, mods, event.isARepeat)
    }

    override func keyUp(with event: NSEvent) {
        guard let code = NativeInputEncoder.domCode(for: CGKeyCode(event.keyCode)) else { return }
        onKey?(false, code, modifiers(from: event), false)
    }

    override func flagsChanged(with event: NSEvent) {
        let newFlags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        defer { lastModifierFlags = newFlags }
        let mods = modifiers(from: event)
        if let code = NativeInputEncoder.domCode(for: CGKeyCode(event.keyCode)) {
            let isDown: Bool
            switch CGKeyCode(event.keyCode) {
            case 0x38, 0x3C: isDown = newFlags.contains(.shift) && !lastModifierFlags.contains(.shift)
            case 0x3B, 0x3E: isDown = newFlags.contains(.control) && !lastModifierFlags.contains(.control)
            case 0x3A, 0x3D: isDown = newFlags.contains(.option) && !lastModifierFlags.contains(.option)
            case 0x37, 0x36: isDown = newFlags.contains(.command) && !lastModifierFlags.contains(.command)
            case 0x39: isDown = newFlags.contains(.capsLock) != lastModifierFlags.contains(.capsLock)
            default: isDown = false
            }
            if CGKeyCode(event.keyCode) == 0x39 {
                onKey?(true, code, mods, false)
                onKey?(false, code, mods, false)
            } else {
                onKey?(isDown, code, mods, false)
            }
        }
        onModifiersChanged?(mods)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command) {
            if event.keyCode == 0x09 && flags == .command {
                onPasteShortcut?()
                return true
            }
            if event.keyCode == 0x08 && flags == .command {
                // Cmd+C should go to the remote host immediately.
                if let code = NativeInputEncoder.domCode(for: CGKeyCode(event.keyCode)) {
                    onKey?(true, code, modifiers(from: event), event.isARepeat)
                    return true
                }
            }
            if event.keyCode == 0x00 && flags == .command ||
               event.keyCode == 0x07 && flags == .command ||
               event.keyCode == 0x06 && (flags == .command || flags == [.command, .shift]) {
                if let code = NativeInputEncoder.domCode(for: CGKeyCode(event.keyCode)) {
                    onKey?(true, code, modifiers(from: event), event.isARepeat)
                    return true
                }
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    // MARK: - NSDraggingDestination

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard !droppedFileURLs(from: sender).isEmpty else { return [] }
        isDraggingFiles = true
        dropHighlightLayer.isHidden = false
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        isDraggingFiles = false
        dropHighlightLayer.isHidden = true
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        isDraggingFiles = false
        dropHighlightLayer.isHidden = true
        let urls = droppedFileURLs(from: sender)
        guard !urls.isEmpty else { return false }
        let pt = normalizedPoint(for: sender.draggingLocation) ?? (0.5, 0.5)
        onFilesDropped?(urls, pt.x, pt.y)
        return true
    }

    private func droppedFileURLs(from info: NSDraggingInfo) -> [URL] {
        guard let objects = info.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] else {
            return []
        }
        return objects
    }
}
