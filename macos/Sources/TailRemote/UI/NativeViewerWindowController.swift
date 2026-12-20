import AppKit
import ApplicationServices
import WebRTC

@MainActor
final class NativeViewerManager: NSObject {
    static let shared = NativeViewerManager()
    private var viewers: [String: NativeViewerWindowController] = [:]

    private override init() {}

    @discardableResult
    func open(
        peerID: String,
        peerName: String,
        url: URL,
        onOpenExternalBrowser: @escaping (URL, String) -> Void
    ) -> Bool {
        let key = peerID.isEmpty ? (url.host ?? url.absoluteString) : peerID
        if let viewer = viewers[key] {
            viewer.update(peerName: peerName, url: url)
            viewer.focus()
            return true
        }
        let viewer = NativeViewerWindowController(
            peerID: key,
            peerName: peerName,
            url: url,
            onOpenExternalBrowser: onOpenExternalBrowser,
            onClose: { [weak self] in self?.viewers.removeValue(forKey: key) }
        )
        viewers[key] = viewer
        viewer.focus()
        return false
    }
}

private final class PassThroughHUDView: NSVisualEffectView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class DisplayModeMenuToken: NSObject {
    let displayId: String
    let width: Int
    let height: Int
    let hiDPI: Bool

    init(displayId: String, width: Int, height: Int, hiDPI: Bool) {
        self.displayId = displayId
        self.width = width
        self.height = height
        self.hiDPI = hiDPI
    }
}

@MainActor
final class NativeViewerWindowController: NSWindowController, NSWindowDelegate {
    private struct StreamPreset {
        let title: String
        let maxBitrateMbps: Int
        let fps: Int
    }

    private static let presets: [StreamPreset] = [
        StreamPreset(title: "Auto · 60 FPS (40M)", maxBitrateMbps: 40, fps: 60),
        StreamPreset(title: "流畅 · 30 FPS (12M)", maxBitrateMbps: 12, fps: 30),
        StreamPreset(title: "高清 · 60 FPS (25M)", maxBitrateMbps: 25, fps: 60),
        StreamPreset(title: "超清 · 60 FPS (45M)", maxBitrateMbps: 45, fps: 60),
        StreamPreset(title: "高刷 · 120 FPS (50M)", maxBitrateMbps: 50, fps: 120)
    ]

    private let peerID: String
    private var peerName: String
    private var currentURL: URL
    private let onOpenExternalBrowser: (URL, String) -> Void
    private let onClose: () -> Void

    private let containerView = NSView()
    private let canvasView = RemoteVideoCanvasView()

    // Bottom-left HUD (auto-hides on mouse hover, never blocks clicks)
    private let hudContainer = PassThroughHUDView()
    private let hudDot = NSView()
    private let hudLabel = NSTextField(labelWithString: "Connecting…")
    private var hudHovered = false

    // Top-center floating menu handle & expanded pill toolbar
    private let revealButton = NSButton()
    private let floatingToolbar = NSVisualEffectView()
    private let pinButton = NSButton()
    private let displayButton = NSButton()
    private let qualityButton = NSButton()
    private let muteButton = NSButton()
    private let captureButton = NSButton()
    private let hudToggleButton = NSButton()
    private let fullscreenButton = NSButton()
    private let reconnectButton = NSButton()
    private let collapseButton = NSButton()

    private let toastLabel = NSTextField(labelWithString: "")
    private let authOverlay = NSVisualEffectView()
    private let authTitleLabel = NSTextField(labelWithString: "需要连接口令")
    private let authHintLabel = NSTextField(labelWithString: "输入 6 位口令或粘贴完整分享链接")
    private let authField = NSSecureTextField()
    private let authErrorLabel = NSTextField(labelWithString: "")
    private let authButton = NSButton(title: "连接", target: nil, action: nil)

    private let inputEncoder = NativeInputEncoder()
    private let interceptor = ViewerShortcutInterceptor()
    private let rtcClient = NativeRTCClient()
    private var api: ViewerAPIClient
    private var clipboardBridge: NativeClipboardBridge!

    private var activityToken: NSObjectProtocol?
    private var hostStatus: ViewerHostStatus?
    private var displays: [ViewerDisplayInfo] = []
    private var currentSessionID: String?
    private var currentDisplayID: String?
    private var latestStats: ViewerRTCStats?
    private var selectedPresetIndex = 0
    private var audioEnabled = false
    private var isMuted = true
    private var showHUD = true
    private var toolbarExpanded = false
    private var toolbarPinned = false
    private var captureRequested = false
    private var windowFullscreen = false
    private var closing = false
    private var connectTask: Task<Void, Never>?
    private var toastHideTask: Task<Void, Never>?
    private let clientID = UUID().uuidString

    private var currentDisplay: ViewerDisplayInfo? {
        if let currentDisplayID, let match = displays.first(where: { $0.id == currentDisplayID }) {
            return match
        }
        return displays.first(where: { $0.primary == true }) ?? displays.first
    }

    init(
        peerID: String,
        peerName: String,
        url: URL,
        onOpenExternalBrowser: @escaping (URL, String) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.peerID = peerID
        self.peerName = peerName
        self.currentURL = url
        self.onOpenExternalBrowser = onOpenExternalBrowser
        self.onClose = onClose
        self.api = ViewerAPIClient(baseURL: url)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 820),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        super.init(window: window)

        activityToken = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .latencyCritical],
            reason: "Active RemoteMac native VideoToolbox+Metal viewer session"
        )

        clipboardBridge = NativeClipboardBridge(
            api: api,
            onToast: { [weak self] message in self?.showToast(message) },
            onSendPasteKey: { [weak self] in self?.sendSyntheticPasteKey() }
        )

        configureWindow(window)
        configureBottomLeftHUD()
        configureTopFloatingMenu()
        configureToastAndAuth()
        wireCallbacks()
        updateFloatingToolbarVisibility(animated: false)
        startConnectionFlow()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func configureWindow(_ window: NSWindow) {
        window.delegate = self
        window.title = peerName
        window.contentMinSize = NSSize(width: 640, height: 420)
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.isReleasedWhenClosed = false
        window.backgroundColor = .black
        window.center()

        containerView.wantsLayer = true
        containerView.layer?.backgroundColor = NSColor.black.cgColor
        window.contentView = containerView

        canvasView.translatesAutoresizingMaskIntoConstraints = false
        containerView.addSubview(canvasView)
        NSLayoutConstraint.activate([
            canvasView.leadingAnchor.constraint(equalTo: containerView.leadingAnchor),
            canvasView.trailingAnchor.constraint(equalTo: containerView.trailingAnchor),
            canvasView.topAnchor.constraint(equalTo: containerView.topAnchor),
            canvasView.bottomAnchor.constraint(equalTo: containerView.bottomAnchor)
        ])
        window.initialFirstResponder = canvasView
    }

    private func configureBottomLeftHUD() {
        hudContainer.material = .hudWindow
        hudContainer.blendingMode = .withinWindow
        hudContainer.state = .active
        hudContainer.appearance = NSAppearance(named: .darkAqua)
        hudContainer.wantsLayer = true
        hudContainer.layer?.cornerRadius = 8
        hudContainer.layer?.masksToBounds = true
        hudContainer.layer?.borderWidth = 0.5
        hudContainer.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
        hudContainer.translatesAutoresizingMaskIntoConstraints = false
        hudContainer.isHidden = !showHUD

        hudDot.wantsLayer = true
        hudDot.layer?.cornerRadius = 3.5
        hudDot.layer?.backgroundColor = NSColor.systemOrange.cgColor
        hudDot.translatesAutoresizingMaskIntoConstraints = false

        hudLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        hudLabel.textColor = NSColor.white.withAlphaComponent(0.92)
        hudLabel.drawsBackground = false
        hudLabel.isBezeled = false
        hudLabel.isEditable = false
        hudLabel.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [hudDot, hudLabel])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        hudContainer.addSubview(stack)
        containerView.addSubview(hudContainer)

        NSLayoutConstraint.activate([
            hudDot.widthAnchor.constraint(equalToConstant: 7),
            hudDot.heightAnchor.constraint(equalToConstant: 7),
            stack.leadingAnchor.constraint(equalTo: hudContainer.leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: hudContainer.trailingAnchor, constant: -10),
            stack.topAnchor.constraint(equalTo: hudContainer.topAnchor, constant: 5),
            stack.bottomAnchor.constraint(equalTo: hudContainer.bottomAnchor, constant: -5),
            hudContainer.leadingAnchor.constraint(equalTo: containerView.leadingAnchor, constant: 14),
            hudContainer.bottomAnchor.constraint(equalTo: containerView.bottomAnchor, constant: -14)
        ])
    }

    private func stylePillButton(_ button: NSButton, title: String? = nil, symbol: String, tooltip: String) {
        button.bezelStyle = .recessed
        button.isBordered = false
        button.contentTintColor = NSColor.white.withAlphaComponent(0.92)
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)
        button.imagePosition = title == nil ? .imageOnly : .imageLeading
        button.title = title ?? ""
        button.font = .systemFont(ofSize: 12, weight: .medium)
        button.toolTip = tooltip
        button.target = self
        button.wantsLayer = true
        button.layer?.cornerRadius = 6
        button.translatesAutoresizingMaskIntoConstraints = false
    }

    private func configureTopFloatingMenu() {
        // Collapsed top-center handle button (click to expand)
        revealButton.bezelStyle = .recessed
        revealButton.isBordered = false
        revealButton.wantsLayer = true
        revealButton.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.62).cgColor
        revealButton.layer?.cornerRadius = 11
        revealButton.layer?.borderWidth = 0.5
        revealButton.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        revealButton.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: "展开菜单")
        revealButton.contentTintColor = NSColor.white.withAlphaComponent(0.9)
        revealButton.title = " 菜单"
        revealButton.imagePosition = .imageTrailing
        revealButton.font = .systemFont(ofSize: 11, weight: .medium)
        revealButton.toolTip = "点击展开控制菜单"
        revealButton.target = self
        revealButton.action = #selector(expandToolbarAction)
        revealButton.translatesAutoresizingMaskIntoConstraints = false
        containerView.addSubview(revealButton)

        // Expanded floating pill toolbar
        floatingToolbar.material = .hudWindow
        floatingToolbar.blendingMode = .withinWindow
        floatingToolbar.state = .active
        floatingToolbar.appearance = NSAppearance(named: .darkAqua)
        floatingToolbar.wantsLayer = true
        floatingToolbar.layer?.cornerRadius = 12
        floatingToolbar.layer?.masksToBounds = true
        floatingToolbar.layer?.borderWidth = 0.5
        floatingToolbar.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        floatingToolbar.translatesAutoresizingMaskIntoConstraints = false

        stylePillButton(pinButton, symbol: "pin", tooltip: "固定菜单栏")
        pinButton.action = #selector(togglePinAction)

        stylePillButton(displayButton, title: " 显示器", symbol: "display", tooltip: "切换显示器与分辨率")
        displayButton.action = #selector(showDisplayMenuAction(_:))

        stylePillButton(qualityButton, title: " 画质", symbol: "slider.horizontal.3", tooltip: "切换清晰度与帧率")
        qualityButton.action = #selector(showQualityMenuAction(_:))

        stylePillButton(muteButton, title: " 声音", symbol: "speaker.slash.fill", tooltip: "开启/静音远端声音")
        muteButton.action = #selector(toggleMuteAction)

        stylePillButton(captureButton, title: " 快捷键", symbol: "keyboard", tooltip: "捕获 macOS 组合快捷键 (⌃⌥Esc 切换)")
        captureButton.action = #selector(toggleCaptureAction)

        stylePillButton(hudToggleButton, symbol: "gauge.with.dots.needle.bottom.50percent", tooltip: "显示/隐藏左下角状态栏")
        hudToggleButton.action = #selector(toggleHUDAction)

        stylePillButton(fullscreenButton, symbol: "arrow.up.left.and.arrow.down.right", tooltip: "切换全屏")
        fullscreenButton.action = #selector(toggleFullscreenAction)

        stylePillButton(reconnectButton, symbol: "arrow.clockwise", tooltip: "重新连接")
        reconnectButton.action = #selector(reconnectAction)

        stylePillButton(collapseButton, symbol: "chevron.up", tooltip: "收起菜单栏")
        collapseButton.action = #selector(collapseToolbarAction)

        let div1 = makeDivider()
        let div2 = makeDivider()
        let barStack = NSStackView(views: [
            pinButton,
            div1,
            displayButton,
            qualityButton,
            muteButton,
            captureButton,
            div2,
            hudToggleButton,
            fullscreenButton,
            reconnectButton,
            collapseButton
        ])
        barStack.orientation = .horizontal
        barStack.alignment = .centerY
        barStack.spacing = 10
        barStack.translatesAutoresizingMaskIntoConstraints = false
        floatingToolbar.addSubview(barStack)
        containerView.addSubview(floatingToolbar)

        NSLayoutConstraint.activate([
            revealButton.topAnchor.constraint(equalTo: containerView.topAnchor, constant: 8),
            revealButton.centerXAnchor.constraint(equalTo: containerView.centerXAnchor),
            revealButton.heightAnchor.constraint(equalToConstant: 22),
            revealButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 66),

            floatingToolbar.topAnchor.constraint(equalTo: containerView.topAnchor, constant: 10),
            floatingToolbar.centerXAnchor.constraint(equalTo: containerView.centerXAnchor),
            barStack.leadingAnchor.constraint(equalTo: floatingToolbar.leadingAnchor, constant: 12),
            barStack.trailingAnchor.constraint(equalTo: floatingToolbar.trailingAnchor, constant: -12),
            barStack.topAnchor.constraint(equalTo: floatingToolbar.topAnchor, constant: 7),
            barStack.bottomAnchor.constraint(equalTo: floatingToolbar.bottomAnchor, constant: -7)
        ])

        refreshToolbarButtonAppearances()
    }

    private func makeDivider() -> NSView {
        let v = NSView()
        v.wantsLayer = true
        v.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.18).cgColor
        v.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            v.widthAnchor.constraint(equalToConstant: 1),
            v.heightAnchor.constraint(equalToConstant: 14)
        ])
        return v
    }

    private func configureToastAndAuth() {
        toastLabel.font = .systemFont(ofSize: 12, weight: .medium)
        toastLabel.textColor = .white
        toastLabel.backgroundColor = NSColor.black.withAlphaComponent(0.75)
        toastLabel.drawsBackground = true
        toastLabel.isBezeled = false
        toastLabel.isEditable = false
        toastLabel.alignment = .center
        toastLabel.wantsLayer = true
        toastLabel.layer?.cornerRadius = 8
        toastLabel.layer?.masksToBounds = true
        toastLabel.translatesAutoresizingMaskIntoConstraints = false
        toastLabel.isHidden = true
        containerView.addSubview(toastLabel)

        authOverlay.material = .hudWindow
        authOverlay.blendingMode = .withinWindow
        authOverlay.state = .active
        authOverlay.wantsLayer = true
        authOverlay.layer?.cornerRadius = 14
        authOverlay.layer?.masksToBounds = true
        authOverlay.translatesAutoresizingMaskIntoConstraints = false
        authOverlay.isHidden = true

        authTitleLabel.font = .systemFont(ofSize: 16, weight: .semibold)
        authTitleLabel.alignment = .center
        authHintLabel.font = .systemFont(ofSize: 12)
        authHintLabel.textColor = .secondaryLabelColor
        authHintLabel.alignment = .center
        authField.placeholderString = "6 位口令或分享链接"
        authField.target = self
        authField.action = #selector(submitAuthAction)
        authErrorLabel.font = .systemFont(ofSize: 11)
        authErrorLabel.textColor = .systemRed
        authErrorLabel.alignment = .center
        authErrorLabel.stringValue = ""
        authButton.bezelStyle = .rounded
        authButton.keyEquivalent = "\r"
        authButton.target = self
        authButton.action = #selector(submitAuthAction)

        let stack = NSStackView(views: [authTitleLabel, authHintLabel, authField, authErrorLabel, authButton])
        stack.orientation = .vertical
        stack.spacing = 10
        stack.alignment = .centerX
        stack.translatesAutoresizingMaskIntoConstraints = false
        authOverlay.addSubview(stack)
        containerView.addSubview(authOverlay)

        NSLayoutConstraint.activate([
            toastLabel.bottomAnchor.constraint(equalTo: containerView.bottomAnchor, constant: -24),
            toastLabel.centerXAnchor.constraint(equalTo: containerView.centerXAnchor),
            toastLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 520),

            authOverlay.centerXAnchor.constraint(equalTo: containerView.centerXAnchor),
            authOverlay.centerYAnchor.constraint(equalTo: containerView.centerYAnchor),
            authOverlay.widthAnchor.constraint(equalToConstant: 320),

            stack.topAnchor.constraint(equalTo: authOverlay.topAnchor, constant: 22),
            stack.bottomAnchor.constraint(equalTo: authOverlay.bottomAnchor, constant: -22),
            stack.leadingAnchor.constraint(equalTo: authOverlay.leadingAnchor, constant: 22),
            stack.trailingAnchor.constraint(equalTo: authOverlay.trailingAnchor, constant: -22),
            authField.widthAnchor.constraint(equalToConstant: 240)
        ])
    }

    private func wireCallbacks() {
        canvasView.onMouseMove = { [weak self] x, y, mods, isDrag in
            guard let self else { return }
            let packet = self.inputEncoder.encodeMouseMove(x: x, y: y, modifiers: mods)
            if isDrag {
                self.rtcClient.sendReliableMove(packet)
            } else {
                self.rtcClient.sendMouseMove(packet)
            }
        }
        canvasView.onMouseButton = { [weak self] down, button, x, y, mods in
            guard let self else { return }
            let packet = self.inputEncoder.encodeMouseButton(down: down, button: button, x: x, y: y, modifiers: mods)
            self.rtcClient.sendInput(packet)
        }
        canvasView.onScrollWheel = { [weak self] dx, dy, isPixel, x, y, mods in
            guard let self else { return }
            let packet = self.inputEncoder.encodeWheel(dx: dx, dy: dy, isPixel: isPixel, x: x, y: y, modifiers: mods)
            self.rtcClient.sendInput(packet)
        }
        canvasView.onKey = { [weak self] down, code, mods, isRepeat in
            guard let self, let packet = self.inputEncoder.encodeKey(down: down, code: code, modifiers: mods, isRepeat: isRepeat) else { return }
            self.rtcClient.sendInput(packet)
        }
        canvasView.onPasteShortcut = { [weak self] in
            self?.clipboardBridge.handleLocalPasteShortcut()
        }
        canvasView.onFirstFrame = { [weak self] in
            self?.window?.makeFirstResponder(self?.canvasView)
        }
        canvasView.onFilesDropped = { [weak self] urls, x, y in
            guard let self else { return }
            self.clipboardBridge.uploadAndDropFiles(urls, normX: x, normY: y, displayId: self.currentDisplayID)
        }
        canvasView.onLocalMouseLocation = { [weak self] point in
            self?.updateHUDHoverAvoidance(mousePointInCanvas: point)
        }
        canvasView.onCanvasClicked = { [weak self] in
            guard let self else { return }
            if self.toolbarExpanded && !self.toolbarPinned {
                self.toolbarExpanded = false
                self.updateFloatingToolbarVisibility(animated: true)
            }
        }

        interceptor.shouldIntercept = { [weak self] in self?.viewerHasFocus == true }
        interceptor.onToggleCapture = { [weak self] in self?.toggleCapture() }
        interceptor.onKey = { [weak self] down, code, mods, isRepeat in
            guard let self, let packet = self.inputEncoder.encodeKey(down: down, code: code, modifiers: mods, isRepeat: isRepeat) else { return }
            self.rtcClient.sendInput(packet)
        }
        interceptor.onTapDisabled = { [weak self] in
            self?.releaseModifierKeys()
        }

        rtcClient.onRemoteVideoTrack = { [weak self] track in
            self?.canvasView.attach(videoTrack: track)
        }
        rtcClient.onConnectionStateChange = { [weak self] state in
            guard let self, !self.closing else { return }
            switch state {
            case .connected:
                self.authOverlay.isHidden = true
                self.hudDot.layer?.backgroundColor = NSColor.systemGreen.cgColor
            case .failed, .disconnected:
                self.hudDot.layer?.backgroundColor = NSColor.systemRed.cgColor
                self.hudLabel.stringValue = "Reconnecting…"
            default:
                break
            }
        }
        rtcClient.onStatsUpdate = { [weak self] stats in
            guard let self, !self.closing else { return }
            self.latestStats = stats
            self.refreshHUDText()
        }
        rtcClient.onDataChannelMessage = { [weak self] raw in
            self?.handleDataChannelJSON(raw)
        }
    }

    private func refreshHUDText() {
        guard let stats = latestStats else { return }
        let logicalW = currentDisplay?.width
        let logicalH = currentDisplay?.height
        hudLabel.stringValue = stats.summaryText(logicalWidth: logicalW, logicalHeight: logicalH)
    }

    private func updateHUDHoverAvoidance(mousePointInCanvas: NSPoint?) {
        guard showHUD else { return }
        let isHovering: Bool
        if let pt = mousePointInCanvas {
            let expandedRect = hudContainer.frame.insetBy(dx: -16, dy: -16)
            isHovering = expandedRect.contains(pt)
        } else {
            isHovering = false
        }
        guard isHovering != hudHovered else { return }
        hudHovered = isHovering
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            hudContainer.animator().alphaValue = isHovering ? 0.0 : 1.0
        }
    }

    private func updateFloatingToolbarVisibility(animated: Bool) {
        let showExpanded = toolbarExpanded || toolbarPinned
        let apply = {
            self.floatingToolbar.alphaValue = showExpanded ? 1.0 : 0.0
            self.revealButton.alphaValue = showExpanded ? 0.0 : 1.0
        }
        floatingToolbar.isHidden = false
        revealButton.isHidden = false
        if animated {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.16
                self.floatingToolbar.animator().alphaValue = showExpanded ? 1.0 : 0.0
                self.revealButton.animator().alphaValue = showExpanded ? 0.0 : 1.0
            }, completionHandler: { [weak self] in
                Task { @MainActor in
                    guard let self else { return }
                    self.floatingToolbar.isHidden = !(self.toolbarExpanded || self.toolbarPinned)
                    self.revealButton.isHidden = (self.toolbarExpanded || self.toolbarPinned)
                }
            })
        } else {
            apply()
            floatingToolbar.isHidden = !showExpanded
            revealButton.isHidden = showExpanded
        }
    }

    private func refreshToolbarButtonAppearances() {
        pinButton.image = NSImage(systemSymbolName: toolbarPinned ? "pin.fill" : "pin", accessibilityDescription: "固定")
        pinButton.contentTintColor = toolbarPinned ? .controlAccentColor : NSColor.white.withAlphaComponent(0.92)

        muteButton.image = NSImage(
            systemSymbolName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
            accessibilityDescription: isMuted ? "静音" : "声音"
        )
        muteButton.contentTintColor = isMuted ? NSColor.white.withAlphaComponent(0.75) : .systemGreen

        captureButton.contentTintColor = captureRequested ? .controlAccentColor : NSColor.white.withAlphaComponent(0.92)
        hudToggleButton.contentTintColor = showHUD ? .controlAccentColor : NSColor.white.withAlphaComponent(0.6)
        fullscreenButton.image = NSImage(
            systemSymbolName: windowFullscreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
            accessibilityDescription: "全屏"
        )
    }

    private func handleDataChannelJSON(_ raw: String) {
        guard let data = raw.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else {
            return
        }
        if type == "cursor-shape", let shape = json["cursor"] as? String {
            canvasView.setCursorShape(shape)
            return
        }
        if type.hasPrefix("clipboard-") {
            clipboardBridge.handleRemoteMessage(json)
        }
    }

    private func sendSyntheticPasteKey() {
        let cmdBit = 8
        if let down = inputEncoder.encodeKey(down: true, code: "KeyV", modifiers: cmdBit, isRepeat: false) {
            rtcClient.sendInput(down)
        }
        if let up = inputEncoder.encodeKey(down: false, code: "KeyV", modifiers: cmdBit, isRepeat: false) {
            rtcClient.sendInput(up)
        }
    }

    private func releaseModifierKeys() {
        for code in ["MetaLeft", "MetaRight", "ControlLeft", "ControlRight", "AltLeft", "AltRight", "ShiftLeft", "ShiftRight"] {
            if let up = inputEncoder.encodeKey(down: false, code: code, modifiers: 0, isRepeat: false) {
                rtcClient.sendInput(up)
            }
        }
    }

    // MARK: - Public API

    func update(peerName: String, url: URL) {
        self.peerName = peerName
        window?.title = peerName
        if currentURL != url {
            currentURL = url
            api = ViewerAPIClient(baseURL: url)
            clipboardBridge = NativeClipboardBridge(
                api: api,
                onToast: { [weak self] message in self?.showToast(message) },
                onSendPasteKey: { [weak self] in self?.sendSyntheticPasteKey() }
            )
            startConnectionFlow()
        }
    }

    func focus() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeFirstResponder(canvasView)
        updateCaptureState()
    }

    // MARK: - Connection & Auth

    private func startConnectionFlow(withToken tokenOverride: String? = nil) {
        connectTask?.cancel()
        authOverlay.isHidden = true
        authErrorLabel.stringValue = ""
        hudDot.layer?.backgroundColor = NSColor.systemOrange.cgColor
        hudLabel.stringValue = "Connecting…"

        connectTask = Task { [weak self] in
            guard let self else { return }
            do {
                if let tokenOverride, !tokenOverride.isEmpty {
                    let parsed = ViewerPasscodeParser.extractPasscode(from: tokenOverride)
                    try await self.api.authenticate(rawInput: parsed)
                    LANTokenStore.shared.setToken(parsed, for: self.peerID)
                } else if let urlToken = Self.extractURLToken(self.currentURL) {
                    try? await self.api.authenticate(rawInput: urlToken)
                    LANTokenStore.shared.setToken(urlToken, for: self.peerID)
                }

                let status: ViewerHostStatus
                do {
                    status = try await self.api.fetchStatus()
                } catch ViewerAPIError.unauthorized {
                    if let saved = LANTokenStore.shared.token(for: self.peerID), !saved.isEmpty {
                        try await self.api.authenticate(rawInput: saved)
                        status = try await self.api.fetchStatus()
                    } else {
                        throw ViewerAPIError.unauthorized
                    }
                }

                if Task.isCancelled { return }
                await MainActor.run {
                    self.hostStatus = status
                    self.displays = status.displays ?? []
                }

                let preset = Self.presets[self.selectedPresetIndex]
                let displayID = self.currentDisplayID
                    ?? status.displays?.first(where: { $0.primary == true })?.id
                    ?? status.displays?.first?.id
                    ?? "main"
                self.currentDisplayID = displayID

                let offerSDP = try await self.rtcClient.createOffer(
                    hostSupportsHEVC: status.supportsHEVC,
                    preferHEVC: status.supportsHEVC,
                    includeAudio: self.audioEnabled
                )
                if Task.isCancelled { return }

                let answer = try await self.api.sendOffer(
                    ViewerOfferRequest(
                        sdp: offerSDP,
                        displayID: displayID,
                        fps: preset.fps,
                        audio: self.audioEnabled,
                        maxBitrateMbps: preset.maxBitrateMbps,
                        codec: nil,
                        preferredCodec: status.supportsHEVC ? "H265" : "H264",
                        hevcLevel: status.supportsHEVC ? 180 : nil,
                        clientId: self.clientID,
                        showCursor: false
                    )
                )
                if Task.isCancelled { return }
                self.currentSessionID = answer.sessionID
                try await self.rtcClient.applyAnswer(answer.sdp)
            } catch ViewerAPIError.unauthorized {
                if Task.isCancelled { return }
                await MainActor.run {
                    self.authOverlay.isHidden = false
                    self.authErrorLabel.stringValue = tokenOverride == nil ? "" : "口令错误，请重试"
                    self.window?.makeFirstResponder(self.authField)
                    self.hudDot.layer?.backgroundColor = NSColor.systemOrange.cgColor
                    self.hudLabel.stringValue = "Auth Required"
                }
            } catch {
                if Task.isCancelled { return }
                await MainActor.run {
                    self.hudDot.layer?.backgroundColor = NSColor.systemRed.cgColor
                    self.hudLabel.stringValue = "Disconnected"
                    self.showToast("连接失败：\(error.localizedDescription)")
                }
            }
        }
    }

    private static func extractURLToken(_ url: URL) -> String? {
        let extracted = ViewerPasscodeParser.extractPasscode(from: url.absoluteString)
        return extracted == url.absoluteString ? nil : extracted
    }

    private func showToast(_ message: String) {
        toastHideTask?.cancel()
        toastLabel.stringValue = "  \(message)  "
        toastLabel.isHidden = false
        toastHideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled {
                self?.toastLabel.isHidden = true
            }
        }
    }

    // MARK: - Floating Menu Actions

    @objc private func expandToolbarAction() {
        toolbarExpanded = true
        updateFloatingToolbarVisibility(animated: true)
    }

    @objc private func collapseToolbarAction() {
        toolbarPinned = false
        toolbarExpanded = false
        refreshToolbarButtonAppearances()
        updateFloatingToolbarVisibility(animated: true)
    }

    @objc private func togglePinAction() {
        toolbarPinned.toggle()
        if toolbarPinned { toolbarExpanded = true }
        refreshToolbarButtonAppearances()
        updateFloatingToolbarVisibility(animated: false)
    }

    @objc private func showDisplayMenuAction(_ sender: NSButton) {
        let menu = NSMenu()
        if displays.count > 1 {
            let header = NSMenuItem(title: "切换显示器", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            for display in displays {
                let item = NSMenuItem(
                    title: "\(display.displayName) (\(display.width)×\(display.height))",
                    action: #selector(selectDisplayMenuItem(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = display.id
                item.state = (display.id == currentDisplay?.id) ? .on : .off
                menu.addItem(item)
            }
            menu.addItem(.separator())
        }

        if let active = currentDisplay {
            let resHeader = NSMenuItem(title: "分辨率 (\(active.width)×\(active.height))", action: nil, keyEquivalent: "")
            resHeader.isEnabled = false
            menu.addItem(resHeader)

            let matchItem = NSMenuItem(title: "匹配当前窗口分辨率", action: #selector(matchWindowResolutionAction), keyEquivalent: "")
            matchItem.target = self
            menu.addItem(matchItem)

            if let modes = active.modes, !modes.isEmpty {
                menu.addItem(.separator())
                let sortedModes = modes
                    .filter { $0.count >= 3 }
                    .sorted { lhs, rhs in
                        if lhs[0] != rhs[0] { return lhs[0] > rhs[0] }
                        if lhs[1] != rhs[1] { return lhs[1] > rhs[1] }
                        return lhs[2] > rhs[2]
                    }
                for mode in sortedModes.prefix(16) {
                    let w = mode[0], h = mode[1], scale = mode[2]
                    let label = scale >= 2 ? "\(w) × \(h) (HiDPI)" : "\(w) × \(h)"
                    let item = NSMenuItem(title: label, action: #selector(selectResolutionMenuItem(_:)), keyEquivalent: "")
                    item.target = self
                    item.representedObject = DisplayModeMenuToken(displayId: active.id, width: w, height: h, hiDPI: scale >= 2)
                    if w == active.width && h == active.height {
                        item.state = .on
                    }
                    menu.addItem(item)
                }
            }

            if active.canRestore == true {
                menu.addItem(.separator())
                let restoreItem = NSMenuItem(title: "恢复原分辨率", action: #selector(restoreResolutionAction), keyEquivalent: "")
                restoreItem.target = self
                menu.addItem(restoreItem)
            }
        } else {
            let empty = NSMenuItem(title: "暂无显示器信息", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        }

        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 6), in: sender)
    }

    @objc private func selectDisplayMenuItem(_ sender: NSMenuItem) {
        guard let sessionID = currentSessionID,
              let displayId = sender.representedObject as? String else { return }
        currentDisplayID = displayId
        refreshHUDText()
        let preset = Self.presets[selectedPresetIndex]
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.api.switchDisplay(
                    sessionID: sessionID,
                    displayId: displayId,
                    maxBitrateMbps: preset.maxBitrateMbps,
                    fps: preset.fps
                )
                if let refreshed = try? await self.api.fetchStatus() {
                    await MainActor.run {
                        self.hostStatus = refreshed
                        self.displays = refreshed.displays ?? self.displays
                        self.refreshHUDText()
                    }
                }
            } catch {
                await MainActor.run {
                    self.showToast("切换显示器失败：\(error.localizedDescription)")
                }
            }
        }
    }

    @objc private func matchWindowResolutionAction() {
        guard let active = currentDisplay else { return }
        let targetW = max(800, Int(canvasView.bounds.width.rounded()))
        let targetH = max(600, Int(canvasView.bounds.height.rounded()))
        let isRetina = (window?.backingScaleFactor ?? 2.0) >= 2.0
        applyDisplayMode(displayId: active.id, width: targetW, height: targetH, hiDPI: isRetina)
    }

    @objc private func selectResolutionMenuItem(_ sender: NSMenuItem) {
        guard let token = sender.representedObject as? DisplayModeMenuToken else { return }
        applyDisplayMode(displayId: token.displayId, width: token.width, height: token.height, hiDPI: token.hiDPI)
    }

    private func applyDisplayMode(displayId: String, width: Int, height: Int, hiDPI: Bool) {
        Task { [weak self] in
            guard let self else { return }
            do {
                let updated = try await self.api.setDisplayMode(displayId: displayId, width: width, height: height, hiDPI: hiDPI)
                await MainActor.run {
                    self.replaceDisplayInfo(updated)
                    self.refreshHUDText()
                    self.showToast("已切换分辨率为 \(updated.width)×\(updated.height)")
                }
            } catch {
                await MainActor.run {
                    self.showToast("修改分辨率失败：\(error.localizedDescription)")
                }
            }
        }
    }

    @objc private func restoreResolutionAction() {
        guard let active = currentDisplay else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                let updated = try await self.api.restoreDisplayMode(displayId: active.id)
                await MainActor.run {
                    self.replaceDisplayInfo(updated)
                    self.refreshHUDText()
                    self.showToast("已恢复原分辨率 \(updated.width)×\(updated.height)")
                }
            } catch {
                await MainActor.run {
                    self.showToast("恢复分辨率失败：\(error.localizedDescription)")
                }
            }
        }
    }

    private func replaceDisplayInfo(_ updated: ViewerDisplayInfo) {
        if let idx = displays.firstIndex(where: { $0.id == updated.id }) {
            displays[idx] = updated
        }
    }

    @objc private func showQualityMenuAction(_ sender: NSButton) {
        let menu = NSMenu()
        for (idx, preset) in Self.presets.enumerated() {
            let item = NSMenuItem(title: preset.title, action: #selector(selectQualityMenuItem(_:)), keyEquivalent: "")
            item.target = self
            item.tag = idx
            item.state = (idx == selectedPresetIndex) ? .on : .off
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 6), in: sender)
    }

    @objc private func selectQualityMenuItem(_ sender: NSMenuItem) {
        let idx = sender.tag
        guard idx >= 0 && idx < Self.presets.count else { return }
        selectedPresetIndex = idx
        guard let sessionID = currentSessionID else { return }
        let preset = Self.presets[idx]
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.api.updateStream(
                    sessionID: sessionID,
                    maxBitrateMbps: preset.maxBitrateMbps,
                    updateBitrate: true,
                    fps: preset.fps
                )
                await MainActor.run {
                    self.showToast("画质已切换：\(preset.title)")
                }
            } catch {
                await MainActor.run {
                    self.showToast("切换画质失败：\(error.localizedDescription)")
                }
            }
        }
    }

    @objc private func submitAuthAction() {
        startConnectionFlow(withToken: authField.stringValue)
    }

    @objc private func toggleCaptureAction() {
        toggleCapture()
    }

    private func toggleCapture() {
        captureRequested.toggle()
        if captureRequested && !ensureAccessibilityPermission() {
            captureRequested = false
        }
        refreshToolbarButtonAppearances()
        updateCaptureState()
    }

    @objc private func toggleMuteAction() {
        isMuted.toggle()
        NativeRTCClient.sharedAudioDevice.isMuted = isMuted
        refreshToolbarButtonAppearances()
        if !isMuted && !audioEnabled, let sessionID = currentSessionID {
            audioEnabled = true
            Task { [weak self] in
                guard let self else { return }
                do {
                    let sdp = try await self.rtcClient.createAudioRenegotiationOffer()
                    let answer = try await self.api.enableAudio(sessionID: sessionID, sdp: sdp)
                    try await self.rtcClient.applyAnswer(answer.sdp)
                } catch {
                    await MainActor.run {
                        self.audioEnabled = false
                        self.isMuted = true
                        NativeRTCClient.sharedAudioDevice.isMuted = true
                        self.refreshToolbarButtonAppearances()
                        self.showToast("音频开启失败：\(error.localizedDescription)")
                    }
                }
            }
        }
    }

    @objc private func toggleHUDAction() {
        showHUD.toggle()
        hudContainer.isHidden = !showHUD
        if showHUD {
            hudHovered = false
            hudContainer.alphaValue = 1.0
        }
        refreshToolbarButtonAppearances()
    }

    @objc private func toggleFullscreenAction() {
        window?.toggleFullScreen(nil)
    }

    @objc private func reconnectAction() {
        startConnectionFlow()
    }

    // MARK: - Shortcut Capture & Focus

    private var viewerHasFocus: Bool {
        !closing && NSApp.isActive && window?.isKeyWindow == true
    }

    private func ensureAccessibilityPermission() -> Bool {
        if AXIsProcessTrusted() { return true }
        let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([promptKey: true] as CFDictionary)
        return false
    }

    private func updateCaptureState() {
        let active = (captureRequested || windowFullscreen) && viewerHasFocus && AXIsProcessTrusted()
        interceptor.isCaptureActive = active
        if active {
            _ = interceptor.start()
        } else {
            interceptor.stop()
        }
    }

    // MARK: - NSWindowDelegate

    func windowDidBecomeKey(_ notification: Notification) {
        updateCaptureState()
    }

    func windowDidResignKey(_ notification: Notification) {
        releaseModifierKeys()
        updateCaptureState()
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        windowFullscreen = true
        refreshToolbarButtonAppearances()
        updateCaptureState()
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        windowFullscreen = false
        refreshToolbarButtonAppearances()
        updateCaptureState()
    }

    func windowWillClose(_ notification: Notification) {
        closing = true
        connectTask?.cancel()
        toastHideTask?.cancel()
        clipboardBridge.cancel()
        interceptor.stop()
        canvasView.detachVideoTrack()
        rtcClient.close()
        if let token = activityToken {
            ProcessInfo.processInfo.endActivity(token)
            activityToken = nil
        }
        onClose()
    }
}
