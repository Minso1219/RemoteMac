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
    private var lastHoverSentAt: TimeInterval = 0
    private var pendingHover: (x: Double, y: Double, modifiers: Int)?
    private var hoverFlushWorkItem: DispatchWorkItem?
    private var lastModifierFlags: NSEvent.ModifierFlags = []
    private var activeMagnifyPoint: (x: Double, y: Double)?
    private var pendingCommandKeyUps: [String] = []

    var onMouseMove: ((Double, Double, Int, Bool) -> Void)?
    var onMouseButton: ((Bool, Int, Double, Double, Int) -> Void)?
    var onScrollWheel: ((Double, Double, Bool, Double?, Double?, Int) -> Void)?
    var onMagnify: ((NativeMagnifyPhase, Double, Double, Double) -> Void)?
    var onKey: ((Bool, String, Int, Bool) -> Void)?
    var onPasteShortcut: (() -> Void)?
    var onFirstFrame: (() -> Void)?
    var onDecodeRecoveryNeeded: (() -> Void)?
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
        videoView.onDecodeRecoveryNeeded = { [weak self] in
            self?.onDecodeRecoveryNeeded?()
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
        cancelPendingHover()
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

    func scheduleHoverRetry(x: Double, y: Double, modifiers: Int) {
        pendingHover = (x, y, modifiers)
        guard hoverFlushWorkItem == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.hoverFlushWorkItem = nil
            guard let hover = self.pendingHover else { return }
            self.pendingHover = nil
            self.lastHoverSentAt = ProcessInfo.processInfo.systemUptime
            self.onMouseMove?(hover.x, hover.y, hover.modifiers, false)
        }
        hoverFlushWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.006, execute: work)
    }

    private func cancelPendingHover() {
        hoverFlushWorkItem?.cancel()
        hoverFlushWorkItem = nil
        pendingHover = nil
    }

    override func mouseMoved(with event: NSEvent) {
        onLocalMouseLocation?(convert(event.locationInWindow, from: nil))
        guard let pt = normalizedPoint(for: event.locationInWindow) else { return }
        let mods = modifiers(from: event)
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastHoverSentAt >= 0.002 else {
            scheduleHoverRetry(x: pt.x, y: pt.y, modifiers: mods)
            return
        }
        cancelPendingHover()
        lastHoverSentAt = now
        onMouseMove?(pt.x, pt.y, mods, false)
    }

    override func mouseExited(with event: NSEvent) {
        cancelPendingHover()
        onLocalMouseLocation?(nil)
    }

    override func mouseDragged(with event: NSEvent) {
        cancelPendingHover()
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
        cancelPendingHover()
        cancelActiveMagnify()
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
        cancelPendingHover()
        cancelActiveMagnify()
        window?.makeFirstResponder(self)
        guard let pt = normalizedPoint(for: event.locationInWindow) else { return }
        onMouseButton?(true, 2, pt.x, pt.y, modifiers(from: event))
    }

    override func rightMouseUp(with event: NSEvent) {
        guard let pt = normalizedPoint(for: event.locationInWindow) else { return }
        onMouseButton?(false, 2, pt.x, pt.y, modifiers(from: event))
    }

    override func otherMouseDown(with event: NSEvent) {
        cancelPendingHover()
        cancelActiveMagnify()
        window?.makeFirstResponder(self)
        guard let pt = normalizedPoint(for: event.locationInWindow) else { return }
        onMouseButton?(true, NativeInputEncoder.remoteButton(forAppKitButton: event.buttonNumber), pt.x, pt.y, modifiers(from: event))
    }

    override func otherMouseUp(with event: NSEvent) {
        guard let pt = normalizedPoint(for: event.locationInWindow) else { return }
        onMouseButton?(false, NativeInputEncoder.remoteButton(forAppKitButton: event.buttonNumber), pt.x, pt.y, modifiers(from: event))
    }

    override func scrollWheel(with event: NSEvent) {
        cancelPendingHover()
        cancelActiveMagnify()
        let pt = normalizedPoint(for: event.locationInWindow)
        let isPixel = event.hasPreciseScrollingDeltas
        // Host expects browser-style wheel delta (negative deltaY = scroll up).
        let dx = -event.scrollingDeltaX
        let dy = -event.scrollingDeltaY
        onScrollWheel?(dx, dy, isPixel, pt?.x, pt?.y, modifiers(from: event))
    }

    override func magnify(with event: NSEvent) {
        guard let pt = normalizedPoint(for: event.locationInWindow) ?? activeMagnifyPoint else { return }
        let phase = event.phase
        switch phase {
        case .began, .changed, []:
            if phase == .began {
                cancelActiveMagnify()
            }
            let startsGesture = activeMagnifyPoint == nil
            activeMagnifyPoint = pt
            if startsGesture {
                onMagnify?(.begin, pt.x, pt.y, 0)
            }
            let amount = Double(event.magnification)
            if amount.isFinite && amount != 0 {
                onMagnify?(.change, pt.x, pt.y, amount)
            }
        case .ended, .cancelled:
            guard activeMagnifyPoint != nil else { return }
            activeMagnifyPoint = pt
            cancelActiveMagnify()
        default:
            return
        }
    }

    func cancelActiveMagnify() {
        guard let pt = activeMagnifyPoint else { return }
        activeMagnifyPoint = nil
        onMagnify?(.end, pt.x, pt.y, 0)
    }

    // MARK: - Keyboard Events

    private func recordPendingCommandKey(_ code: String) {
        if !pendingCommandKeyUps.contains(code) {
            pendingCommandKeyUps.append(code)
        }
    }

    func releasePendingCommandKeys(modifiers: Int = 0) {
        guard !pendingCommandKeyUps.isEmpty else { return }
        let keys = pendingCommandKeyUps
        pendingCommandKeyUps.removeAll()
        for code in keys {
            onKey?(false, code, modifiers, false)
        }
    }

    override func keyDown(with event: NSEvent) {
        cancelActiveMagnify()
        let mods = modifiers(from: event)
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.keyCode == 0x09 && flags == .command {
            onPasteShortcut?()
            return
        }
        guard let code = NativeInputEncoder.domCode(for: CGKeyCode(event.keyCode)) else { return }
        if flags.contains(.command) {
            recordPendingCommandKey(code)
        }
        onKey?(true, code, mods, event.isARepeat)
    }

    override func keyUp(with event: NSEvent) {
        guard let code = NativeInputEncoder.domCode(for: CGKeyCode(event.keyCode)) else { return }
        pendingCommandKeyUps.removeAll { $0 == code }
        onKey?(false, code, modifiers(from: event), false)
    }

    override func flagsChanged(with event: NSEvent) {
        let newFlags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let releasedCommand = lastModifierFlags.contains(.command) && !newFlags.contains(.command)
        defer { lastModifierFlags = newFlags }
        let mods = modifiers(from: event)
        if releasedCommand {
            // AppKit suppresses keyUp events for keys pressed while Command was held.
            releasePendingCommandKeys(modifiers: mods)
        }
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
                    recordPendingCommandKey(code)
                    onKey?(true, code, modifiers(from: event), event.isARepeat)
                    return true
                }
            }
            if event.keyCode == 0x00 && flags == .command ||
               event.keyCode == 0x07 && flags == .command ||
               event.keyCode == 0x06 && (flags == .command || flags == [.command, .shift]) {
                if let code = NativeInputEncoder.domCode(for: CGKeyCode(event.keyCode)) {
                    recordPendingCommandKey(code)
                    onKey?(true, code, modifiers(from: event), event.isARepeat)
                    return true
                }
            }
            if event.keyCode == 0x2F {
                // Cmd+. is mapped by AppKit to cancelOperation (exit fullscreen); forward it to the remote host.
                if let code = NativeInputEncoder.domCode(for: CGKeyCode(event.keyCode)) {
                    recordPendingCommandKey(code)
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
        dropHighlightLayer.isHidden = false
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        dropHighlightLayer.isHidden = true
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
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
