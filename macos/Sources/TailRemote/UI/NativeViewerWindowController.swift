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
        initialToken: String? = nil
    ) -> Bool {
        let key = peerID.isEmpty ? (url.host ?? url.absoluteString) : peerID
        if let viewer = viewers[key] {
            viewer.update(peerName: peerName, url: url, initialToken: initialToken)
            viewer.focus()
            return true
        }
        let viewer = NativeViewerWindowController(
            peerID: key,
            peerName: peerName,
            url: url,
            initialToken: initialToken,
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

/// TailRemote-style 56x12 translucent pill handle with centered white bar (click to expand).
private final class TailRemoteRevealHandle: NSButton {
    private let barLayer = CALayer()
    private var hoverArea: NSTrackingArea?
    private var isHovered = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        title = ""
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.26).cgColor
        layer?.backgroundColor = NSColor(srgbRed: 18/255, green: 18/255, blue: 22/255, alpha: 0.56).cgColor
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.36
        layer?.shadowRadius = 4
        layer?.shadowOffset = CGSize(width: 0, height: -1)

        barLayer.backgroundColor = NSColor.white.withAlphaComponent(0.88).cgColor
        barLayer.cornerRadius = 1.25
        layer?.addSublayer(barLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        barLayer.frame = CGRect(
            x: (bounds.width - 32) * 0.5,
            y: (bounds.height - 2.5) * 0.5,
            width: 32,
            height: 2.5
        )
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateAppearance()
    }

    private func updateAppearance() {
        layer?.backgroundColor = NSColor(
            srgbRed: 18/255,
            green: 18/255,
            blue: 22/255,
            alpha: isHovered ? 0.78 : 0.56
        ).cgColor
        layer?.borderColor = NSColor.white.withAlphaComponent(isHovered ? 0.42 : 0.26).cgColor
    }
}

/// TailRemote-style 30px tall full-capsule toolbar button with subtle white hover highlight.
private final class TailRemotePillButton: NSButton {
    private var hoverArea: NSTrackingArea?
    private var isHovered = false
    var isActiveHighlight = false {
        didSet { updateHighlight() }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 15
        font = .systemFont(ofSize: 12.5, weight: .medium)
        contentTintColor = NSColor(srgbRed: 244/255, green: 244/255, blue: 245/255, alpha: 0.92)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        let padX: CGFloat = title.isEmpty ? 14 : 20
        return NSSize(width: max(30, base.width + padX), height: 30)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateHighlight()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateHighlight()
    }

    func updateHighlight() {
        if isHovered {
            layer?.backgroundColor = NSColor.white.withAlphaComponent(0.16).cgColor
        } else if isActiveHighlight {
            layer?.backgroundColor = NSColor.white.withAlphaComponent(0.11).cgColor
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
        }
    }
}

private final class ViewerWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@MainActor
final class NativeViewerWindowController: NSWindowController, NSWindowDelegate {
    private struct BitrateOption {
        let title: String
        let mbps: Int
    }

    private enum CodecOption: String {
        case hevc = "H265"
        case h264 = "H264"

        var menuTitle: String {
            switch self {
            case .hevc: return "H.265 (HEVC)"
            case .h264: return "H.264"
            }
        }
    }

    private static let bitrateOptions: [BitrateOption] = [
        BitrateOption(title: "原画 40M", mbps: 40),
        BitrateOption(title: "超清 20M", mbps: 20),
        BitrateOption(title: "高清 12M", mbps: 12),
        BitrateOption(title: "流畅 6M", mbps: 6)
    ]

    private static let fpsOptions: [Int] = [120, 90, 60, 30]

    private let peerID: String
    private var peerName: String
    private var currentURL: URL
    private var pendingAuthToken: String?
    private let onClose: () -> Void

    private let containerView = NSView()
    private let canvasView = RemoteVideoCanvasView()

    // Bottom-left HUD (auto-hides on mouse hover, never blocks clicks)
    private let hudContainer = PassThroughHUDView()
    private let hudDot = NSView()
    private let hudLabel = NSTextField(labelWithString: "Connecting…")
    private var hudHovered = false

    // Top-center TailRemote-style handle & floating pill toolbar
    private let revealHandle = TailRemoteRevealHandle()
    private let floatingToolbar = NSVisualEffectView()
    private let pinButton = TailRemotePillButton()
    private let displayButton = TailRemotePillButton()
    private let qualityButton = TailRemotePillButton()
    private let muteButton = TailRemotePillButton()
    private let captureButton = TailRemotePillButton()
    private let hudToggleButton = TailRemotePillButton()
    private let fullscreenButton = TailRemotePillButton()
    private let reconnectButton = TailRemotePillButton()
    private let disconnectButton = TailRemotePillButton()
    private let collapseButton = TailRemotePillButton()

    private let toastContainer = NSView()
    private let toastActionButton = NSButton(title: "", target: nil, action: nil)
    private var toastAction: (() -> Void)?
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

    private var selectedBitrateIndex = 0
    private var selectedFPS = 60
    private var selectedCodec: CodecOption = .hevc

    private var audioEnabled = false
    private var isMuted = true
    private var showHUD = true
    private var toolbarExpanded = false
    private var toolbarPinned = false
    private var captureState = ViewerCaptureState()
    private var closing = false
    private var connectTask: Task<Void, Never>?
    private var toastHideTask: Task<Void, Never>?
    private var sawFirstFrame = false
    private var sentVideoReady = false
    private var firstFrameWatchdogTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var disconnectDebounceTask: Task<Void, Never>?
    private var reconnectAttempt = 0
    private var reconnectWindowStart: TimeInterval?
    private var reconnectSuppressed = false
    private let clientID = UUID().uuidString

    private static let reconnectBackoffSeconds: [Double] = [0.3, 0.6, 1.2, 2.0, 3.5, 5.0]
    private static let reconnectWindowSeconds: TimeInterval = 60.0
    private static let disconnectDebounceSeconds: Double = 1.5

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
        initialToken: String? = nil,
        onClose: @escaping () -> Void
    ) {
        self.peerID = peerID
        self.peerName = peerName
        self.currentURL = url
        self.pendingAuthToken = initialToken
        self.onClose = onClose
        self.api = ViewerAPIClient(baseURL: url)

        let window = ViewerWindow(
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

        clipboardBridge = makeClipboardBridge(for: url)
        rtcClient.setAudioMuted(isMuted)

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
        hudContainer.layer?.cornerRadius = 11
        hudContainer.layer?.masksToBounds = true
        hudContainer.layer?.borderWidth = 1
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

    private func configureButton(_ button: TailRemotePillButton, title: String? = nil, symbol: String, tooltip: String, action: Selector) {
        let cfg = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)?.withSymbolConfiguration(cfg)
        button.imagePosition = title == nil ? .imageOnly : .imageLeading
        button.title = title ?? ""
        button.toolTip = tooltip
        button.target = self
        button.action = action
        button.translatesAutoresizingMaskIntoConstraints = false
    }

    private func configureTopFloatingMenu() {
        // Collapsed TailRemote-style top-center pill handle (click to expand)
        revealHandle.toolTip = "点击展开控制栏"
        revealHandle.target = self
        revealHandle.action = #selector(expandToolbarAction)
        revealHandle.translatesAutoresizingMaskIntoConstraints = false
        containerView.addSubview(revealHandle)

        // Expanded TailRemote-style full-capsule translucent toolbar
        floatingToolbar.material = .hudWindow
        floatingToolbar.blendingMode = .withinWindow
        floatingToolbar.state = .active
        floatingToolbar.appearance = NSAppearance(named: .darkAqua)
        floatingToolbar.wantsLayer = true
        floatingToolbar.layer?.backgroundColor = NSColor(srgbRed: 18/255, green: 18/255, blue: 22/255, alpha: 0.62).cgColor
        floatingToolbar.layer?.cornerRadius = 20
        floatingToolbar.layer?.masksToBounds = true
        floatingToolbar.layer?.borderWidth = 1
        floatingToolbar.layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
        floatingToolbar.translatesAutoresizingMaskIntoConstraints = false

        configureButton(pinButton, symbol: "pin", tooltip: "固定控制栏", action: #selector(togglePinAction))
        configureButton(displayButton, title: " 显示器", symbol: "display", tooltip: "显示器与分辨率", action: #selector(showDisplayMenuAction(_:)))
        configureButton(qualityButton, title: " 画质", symbol: "slider.horizontal.3", tooltip: "传输速率、帧率与编码", action: #selector(showQualityMenuAction(_:)))
        configureButton(muteButton, title: " 声音", symbol: "speaker.slash.fill", tooltip: "开启/静音远端声音", action: #selector(toggleMuteAction))
        configureButton(captureButton, title: " 快捷键", symbol: "keyboard", tooltip: "捕获 macOS 组合快捷键 (⌃⌥Esc 切换)", action: #selector(toggleCaptureAction))
        configureButton(hudToggleButton, symbol: "gauge.with.dots.needle.bottom.50percent", tooltip: "显示/隐藏左下角状态栏", action: #selector(toggleHUDAction))
        configureButton(fullscreenButton, symbol: "arrow.up.left.and.arrow.down.right", tooltip: "进入全屏", action: #selector(toggleFullscreenAction))
        configureButton(reconnectButton, symbol: "arrow.clockwise", tooltip: "重新连接", action: #selector(reconnectAction))
        configureButton(disconnectButton, symbol: "xmark.circle", tooltip: "退出远程", action: #selector(disconnectAction))
        configureButton(collapseButton, symbol: "chevron.up", tooltip: "收起控制栏", action: #selector(collapseToolbarAction))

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
            disconnectButton,
            collapseButton
        ])
        barStack.orientation = .horizontal
        barStack.alignment = .centerY
        barStack.spacing = 3
        barStack.translatesAutoresizingMaskIntoConstraints = false
        floatingToolbar.addSubview(barStack)
        containerView.addSubview(floatingToolbar)

        NSLayoutConstraint.activate([
            revealHandle.topAnchor.constraint(equalTo: containerView.topAnchor, constant: 6),
            revealHandle.centerXAnchor.constraint(equalTo: containerView.centerXAnchor),
            revealHandle.widthAnchor.constraint(equalToConstant: 56),
            revealHandle.heightAnchor.constraint(equalToConstant: 12),

            floatingToolbar.topAnchor.constraint(equalTo: containerView.topAnchor, constant: 12),
            floatingToolbar.centerXAnchor.constraint(equalTo: containerView.centerXAnchor),
            floatingToolbar.heightAnchor.constraint(equalToConstant: 40),
            barStack.leadingAnchor.constraint(equalTo: floatingToolbar.leadingAnchor, constant: 5),
            barStack.trailingAnchor.constraint(equalTo: floatingToolbar.trailingAnchor, constant: -5),
            barStack.centerYAnchor.constraint(equalTo: floatingToolbar.centerYAnchor)
        ])

        refreshToolbarButtonAppearances()
    }

    private func makeDivider() -> NSView {
        let v = NSView()
        v.wantsLayer = true
        v.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.16).cgColor
        v.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            v.widthAnchor.constraint(equalToConstant: 1),
            v.heightAnchor.constraint(equalToConstant: 16)
        ])
        return v
    }

    private func configureToastAndAuth() {
        toastLabel.font = .systemFont(ofSize: 12, weight: .medium)
        toastLabel.textColor = .white
        toastLabel.alignment = .center
        toastLabel.lineBreakMode = .byTruncatingTail
        toastActionButton.bezelStyle = .rounded
        toastActionButton.controlSize = .small
        toastActionButton.target = self
        toastActionButton.action = #selector(performToastAction)
        toastActionButton.isHidden = true
        toastActionButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        let toastStack = NSStackView(views: [toastLabel, toastActionButton])
        toastStack.orientation = .horizontal
        toastStack.alignment = .centerY
        toastStack.spacing = 10
        toastStack.detachesHiddenViews = true
        toastStack.edgeInsets = NSEdgeInsets(top: 6, left: 12, bottom: 6, right: 12)
        toastStack.translatesAutoresizingMaskIntoConstraints = false

        toastContainer.wantsLayer = true
        toastContainer.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.75).cgColor
        toastContainer.layer?.cornerRadius = 8
        toastContainer.translatesAutoresizingMaskIntoConstraints = false
        toastContainer.isHidden = true
        toastContainer.addSubview(toastStack)
        containerView.addSubview(toastContainer)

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
            toastContainer.bottomAnchor.constraint(equalTo: containerView.bottomAnchor, constant: -24),
            toastContainer.centerXAnchor.constraint(equalTo: containerView.centerXAnchor),
            toastContainer.leadingAnchor.constraint(greaterThanOrEqualTo: containerView.leadingAnchor, constant: 12),
            toastContainer.widthAnchor.constraint(lessThanOrEqualToConstant: 520),
            toastStack.topAnchor.constraint(equalTo: toastContainer.topAnchor),
            toastStack.bottomAnchor.constraint(equalTo: toastContainer.bottomAnchor),
            toastStack.leadingAnchor.constraint(equalTo: toastContainer.leadingAnchor),
            toastStack.trailingAnchor.constraint(equalTo: toastContainer.trailingAnchor),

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
            } else if !self.rtcClient.sendMouseMove(packet) {
                self.canvasView.scheduleHoverRetry(x: x, y: y, modifiers: mods)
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
        canvasView.onMagnify = { [weak self] phase, x, y, amount in
            guard let self,
                  let packet = self.inputEncoder.encodeMagnify(phase: phase, x: x, y: y, amount: amount) else { return }
            self.rtcClient.sendInputText(packet)
        }
        canvasView.onKey = { [weak self] down, code, mods, isRepeat in
            guard let self, let packet = self.inputEncoder.encodeKey(down: down, code: code, modifiers: mods, isRepeat: isRepeat) else { return }
            self.rtcClient.sendInput(packet)
        }
        canvasView.onPasteShortcut = { [weak self] in
            self?.clipboardBridge.handleLocalPasteShortcut()
        }
        canvasView.onFirstFrame = { [weak self] in
            guard let self else { return }
            self.sawFirstFrame = true
            self.firstFrameWatchdogTask?.cancel()
            self.firstFrameWatchdogTask = nil
            self.acknowledgeVideoReadyIfNeeded()
            self.window?.makeFirstResponder(self.canvasView)
        }
        canvasView.onDecodeRecoveryNeeded = { [weak self] in
            self?.requestRemoteKeyframe()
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
                self.cancelReconnectTimers()
                self.reconnectAttempt = 0
                self.reconnectWindowStart = nil
                self.authOverlay.isHidden = true
                self.hudDot.layer?.backgroundColor = NSColor.systemGreen.cgColor
                self.refreshHUDText()
                self.scheduleFirstFrameWatchdog()
            case .disconnected:
                self.hudDot.layer?.backgroundColor = NSColor.systemOrange.cgColor
                self.hudLabel.stringValue = "Reconnecting…"
                self.scheduleDisconnectDebounce()
            case .failed:
                self.hudDot.layer?.backgroundColor = NSColor.systemRed.cgColor
                self.hudLabel.stringValue = "Reconnecting…"
                self.disconnectDebounceTask?.cancel()
                self.disconnectDebounceTask = nil
                self.scheduleAutoReconnectIfAllowed(reason: "connection failed")
            default:
                break
            }
        }
        rtcClient.onStatsUpdate = { [weak self] stats in
            guard let self, !self.closing else { return }
            self.latestStats = stats
            self.refreshHUDText()
        }
        rtcClient.onDataChannelOpen = { [weak self] in
            guard let self, !self.closing else { return }
            self.acknowledgeVideoReadyIfNeeded()
            if !self.sawFirstFrame {
                self.scheduleFirstFrameWatchdog()
            }
        }
        rtcClient.onDataChannelMessage = { [weak self] raw in
            self?.handleDataChannelMessage(raw)
        }
    }

    private func refreshHUDText() {
        guard let stats = latestStats else { return }
        hudLabel.stringValue = stats.summaryText(
            logicalWidth: currentDisplay?.width,
            logicalHeight: currentDisplay?.height
        )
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
        floatingToolbar.isHidden = false
        revealHandle.isHidden = false
        if animated {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.18
                self.floatingToolbar.animator().alphaValue = showExpanded ? 1.0 : 0.0
                self.revealHandle.animator().alphaValue = showExpanded ? 0.0 : 1.0
            }, completionHandler: { [weak self] in
                Task { @MainActor in
                    guard let self else { return }
                    let expanded = self.toolbarExpanded || self.toolbarPinned
                    self.floatingToolbar.isHidden = !expanded
                    self.revealHandle.isHidden = expanded
                }
            })
        } else {
            floatingToolbar.alphaValue = showExpanded ? 1.0 : 0.0
            revealHandle.alphaValue = showExpanded ? 0.0 : 1.0
            floatingToolbar.isHidden = !showExpanded
            revealHandle.isHidden = showExpanded
        }
    }

    private func refreshToolbarButtonAppearances() {
        let cfg = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        pinButton.image = NSImage(systemSymbolName: toolbarPinned ? "pin.fill" : "pin", accessibilityDescription: "固定")?.withSymbolConfiguration(cfg)
        pinButton.contentTintColor = toolbarPinned ? .systemBlue : NSColor(srgbRed: 244/255, green: 244/255, blue: 245/255, alpha: 0.92)
        pinButton.isActiveHighlight = toolbarPinned

        muteButton.image = NSImage(
            systemSymbolName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
            accessibilityDescription: isMuted ? "静音" : "声音"
        )?.withSymbolConfiguration(cfg)
        muteButton.contentTintColor = isMuted ? NSColor.white.withAlphaComponent(0.72) : .systemGreen
        muteButton.isActiveHighlight = !isMuted

        let captureDesired = captureState.isCaptureDesired
        captureButton.contentTintColor = captureDesired ? .systemBlue : NSColor(srgbRed: 244/255, green: 244/255, blue: 245/255, alpha: 0.92)
        captureButton.isActiveHighlight = captureDesired

        hudToggleButton.contentTintColor = showHUD ? .systemBlue : NSColor.white.withAlphaComponent(0.55)
        hudToggleButton.isActiveHighlight = showHUD

        let fullscreenLabel = captureState.isFullscreen ? "退出全屏" : "进入全屏"
        fullscreenButton.toolTip = fullscreenLabel
        fullscreenButton.image = NSImage(
            systemSymbolName: captureState.isFullscreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
            accessibilityDescription: fullscreenLabel
        )?.withSymbolConfiguration(cfg)
    }

    private func handleDataChannelMessage(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "session-replaced" {
            handleSessionSuperseded(hudText: "Session Replaced", toast: "该连接已在其他窗口接管")
            return
        }
        if trimmed == "direction-switched" {
            handleSessionSuperseded(hudText: "Direction Switched", toast: "远端已切换连接方向，已停止自动重连")
            return
        }
        guard let data = raw.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else {
            return
        }
        if type == "direction-switched" {
            handleSessionSuperseded(hudText: "Direction Switched", toast: "远端已切换连接方向，已停止自动重连")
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

    private func handleSessionSuperseded(hudText: String, toast: String) {
        reconnectSuppressed = true
        cancelReconnectTimers()
        connectTask?.cancel()
        connectTask = nil
        firstFrameWatchdogTask?.cancel()
        firstFrameWatchdogTask = nil
        currentSessionID = nil
        canvasView.detachVideoTrack()
        rtcClient.close()
        hudDot.layer?.backgroundColor = NSColor.systemOrange.cgColor
        hudLabel.stringValue = hudText
        showToast(toast)
    }

    private func acknowledgeVideoReadyIfNeeded() {
        guard sawFirstFrame, !sentVideoReady else { return }
        if rtcClient.sendInputText(Data("video-ready".utf8)) {
            sentVideoReady = true
        }
    }

    private func requestRemoteKeyframe() {
        _ = rtcClient.sendInputText(Data("request-keyframe".utf8))
    }

    private func scheduleFirstFrameWatchdog() {
        firstFrameWatchdogTask?.cancel()
        guard !sawFirstFrame else { return }
        firstFrameWatchdogTask = Task { @MainActor [weak self] in
            for delay in [1.5, 2.5] {
                try? await Task.sleep(for: .milliseconds(Int(delay * 1000)))
                guard let self, !Task.isCancelled, !self.closing, !self.sawFirstFrame else { return }
                self.requestRemoteKeyframe()
            }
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

    private func makeClipboardBridge(for url: URL) -> NativeClipboardBridge {
        NativeClipboardBridge(
            api: api,
            isViewerActive: { [weak self] in self?.viewerHasFocus == true },
            isLoopbackHost: NativeClipboardBridge.isLoopbackHostURL(url),
            onToast: { [weak self] message in self?.showToast(message) },
            onActionToast: { [weak self] message, title, action in
                self?.showActionToast(message, actionTitle: title, onAction: action)
            },
            onSendPasteKey: { [weak self] in self?.sendSyntheticPasteKey() }
        )
    }

    // MARK: - Public API

    func update(peerName: String, url: URL, initialToken: String? = nil) {
        self.peerName = peerName
        window?.title = peerName
        let urlChanged = currentURL != url
        let tokenChanged = initialToken != nil && initialToken != pendingAuthToken
        if let initialToken {
            pendingAuthToken = initialToken
        }
        if urlChanged || tokenChanged {
            if urlChanged {
                let oldAPI = api
                retireCurrentSession(using: oldAPI)
                currentURL = url
                api = ViewerAPIClient(baseURL: url)
                clipboardBridge.cancel()
                hideToast()
                clipboardBridge = makeClipboardBridge(for: url)
            }
            startConnectionFlow(userInitiated: true)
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

    private func retireCurrentSession(using client: ViewerAPIClient) {
        guard let sessionID = currentSessionID else { return }
        currentSessionID = nil
        Task {
            await client.closeSession(sessionID: sessionID)
        }
    }

    private func cancelReconnectTimers() {
        disconnectDebounceTask?.cancel()
        disconnectDebounceTask = nil
        reconnectTask?.cancel()
        reconnectTask = nil
    }

    private func scheduleDisconnectDebounce() {
        disconnectDebounceTask?.cancel()
        disconnectDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(Self.disconnectDebounceSeconds * 1000)))
            guard let self, !Task.isCancelled, !self.closing else { return }
            self.scheduleAutoReconnectIfAllowed(reason: "disconnected")
        }
    }

    private func scheduleAutoReconnectIfAllowed(reason: String) {
        guard !closing, !reconnectSuppressed, reconnectTask == nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let windowStart = reconnectWindowStart ?? now
        reconnectWindowStart = windowStart
        let elapsed = now - windowStart
        guard elapsed < Self.reconnectWindowSeconds else {
            reconnectWindowStart = nil
            hudDot.layer?.backgroundColor = NSColor.systemRed.cgColor
            hudLabel.stringValue = "Disconnected"
            showToast("连接已断开（自动重连已超时）")
            return
        }
        let delayIndex = min(reconnectAttempt, Self.reconnectBackoffSeconds.count - 1)
        let delay = Self.reconnectBackoffSeconds[delayIndex]
        reconnectAttempt += 1
        hudDot.layer?.backgroundColor = NSColor.systemOrange.cgColor
        hudLabel.stringValue = "Reconnecting…"
        reconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(delay * 1000)))
            guard let self, !Task.isCancelled, !self.closing, !self.reconnectSuppressed else { return }
            self.reconnectTask = nil
            self.startConnectionFlow(userInitiated: false)
        }
    }

    private func shouldSuppressAutoReconnect(for error: Error) -> Bool {
        if let apiError = error as? ViewerAPIError {
            switch apiError {
            case .unauthorized, .rateLimited:
                return true
            case .httpError(let status, _):
                return (400..<500).contains(status)
            case .invalidURL, .network:
                return false
            }
        }
        return false
    }

    private func startConnectionFlow(withToken tokenOverride: String? = nil, userInitiated: Bool = true) {
        connectTask?.cancel()
        cancelReconnectTimers()
        firstFrameWatchdogTask?.cancel()
        firstFrameWatchdogTask = nil
        if userInitiated {
            reconnectSuppressed = false
            reconnectAttempt = 0
            reconnectWindowStart = nil
        }
        sawFirstFrame = false
        sentVideoReady = false
        retireCurrentSession(using: api)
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
                    self.pendingAuthToken = nil
                }

                let status: ViewerHostStatus
                do {
                    status = try await self.api.fetchStatus()
                } catch ViewerAPIError.unauthorized {
                    let candidate = self.pendingAuthToken ?? Self.extractURLToken(self.currentURL)
                    if let candidate, !candidate.isEmpty,
                       (try? await self.api.authenticate(rawInput: candidate)) != nil {
                        LANTokenStore.shared.setToken(candidate, for: self.peerID)
                        self.pendingAuthToken = nil
                        status = try await self.api.fetchStatus()
                    } else if let saved = LANTokenStore.shared.token(for: self.peerID), !saved.isEmpty {
                        try await self.api.authenticate(rawInput: saved)
                        self.pendingAuthToken = nil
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

                let displayID = self.currentDisplayID
                    ?? status.displays?.first(where: { $0.primary == true })?.id
                    ?? status.displays?.first?.id
                    ?? "main"
                self.currentDisplayID = displayID

                let wantHEVC = (self.selectedCodec == .hevc) && status.supportsHEVC
                let offerSDP = try await self.rtcClient.createOffer(
                    hostSupportsHEVC: status.supportsHEVC,
                    preferHEVC: wantHEVC,
                    includeAudio: self.audioEnabled
                )
                if Task.isCancelled { return }

                let bitrateMbps = Self.bitrateOptions[self.selectedBitrateIndex].mbps
                let answer = try await self.api.sendOffer(
                    ViewerOfferRequest(
                        sdp: offerSDP,
                        displayID: displayID,
                        fps: self.selectedFPS,
                        audio: self.audioEnabled,
                        maxBitrateMbps: bitrateMbps,
                        codec: wantHEVC ? "H265" : "H264",
                        preferredCodec: wantHEVC ? "H265" : "H264",
                        hevcLevel: wantHEVC ? 180 : nil,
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
                    self.reconnectSuppressed = true
                    self.cancelReconnectTimers()
                    self.authOverlay.isHidden = false
                    self.authErrorLabel.stringValue = tokenOverride == nil ? "" : "口令错误，请重试"
                    self.window?.makeFirstResponder(self.authField)
                    self.hudDot.layer?.backgroundColor = NSColor.systemOrange.cgColor
                    self.hudLabel.stringValue = "Auth Required"
                }
            } catch {
                if Task.isCancelled { return }
                await MainActor.run {
                    if self.shouldSuppressAutoReconnect(for: error) {
                        self.reconnectSuppressed = true
                        self.cancelReconnectTimers()
                        self.hudDot.layer?.backgroundColor = NSColor.systemRed.cgColor
                        self.hudLabel.stringValue = "Disconnected"
                        self.showToast("连接失败：\(error.localizedDescription)")
                    } else {
                        self.hudDot.layer?.backgroundColor = NSColor.systemRed.cgColor
                        self.hudLabel.stringValue = "Reconnecting…"
                        if userInitiated {
                            self.showToast("连接失败：\(error.localizedDescription)")
                        }
                        self.scheduleAutoReconnectIfAllowed(reason: error.localizedDescription)
                    }
                }
            }
        }
    }

    private static func extractURLToken(_ url: URL) -> String? {
        let extracted = ViewerPasscodeParser.extractPasscode(from: url.absoluteString)
        return extracted == url.absoluteString ? nil : extracted
    }

    private func showToast(_ message: String) {
        toastAction = nil
        toastActionButton.isHidden = true
        presentToast(message, duration: .seconds(4))
    }

    private func showActionToast(_ message: String, actionTitle: String, onAction: @escaping () -> Void) {
        toastAction = onAction
        toastActionButton.title = actionTitle
        toastActionButton.isHidden = false
        presentToast(message, duration: .seconds(10))
    }

    private func presentToast(_ message: String, duration: Duration) {
        toastHideTask?.cancel()
        toastLabel.stringValue = message
        toastContainer.isHidden = false
        toastHideTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            if !Task.isCancelled {
                self?.hideToast()
            }
        }
    }

    private func hideToast() {
        toastHideTask?.cancel()
        toastHideTask = nil
        toastAction = nil
        toastActionButton.isHidden = true
        toastContainer.isHidden = true
    }

    @objc private func performToastAction() {
        let action = toastAction
        hideToast()
        action?()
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
            let suffix = active.isHiDPI ? " HiDPI" : ""
            let resHeader = NSMenuItem(title: "分辨率 (\(active.width)×\(active.height)\(suffix))", action: nil, keyEquivalent: "")
            resHeader.isEnabled = false
            menu.addItem(resHeader)

            let matchItem = NSMenuItem(title: "匹配当前窗口分辨率", action: #selector(matchWindowResolutionAction), keyEquivalent: "")
            matchItem.target = self
            menu.addItem(matchItem)

            if let modes = active.modes, !modes.isEmpty {
                let valid = modes.filter { $0.count >= 3 }
                let sortBySize: ([Int], [Int]) -> Bool = { lhs, rhs in
                    if lhs[0] != rhs[0] { return lhs[0] > rhs[0] }
                    return lhs[1] > rhs[1]
                }
                let standardModes = valid.filter { $0[2] < 2 }.sorted(by: sortBySize)
                let hiDPIModes = valid.filter { $0[2] >= 2 }.sorted(by: sortBySize)

                if !standardModes.isEmpty {
                    menu.addItem(.separator())
                    for mode in standardModes {
                        let w = mode[0], h = mode[1]
                        let item = NSMenuItem(title: "\(w) × \(h)", action: #selector(selectResolutionMenuItem(_:)), keyEquivalent: "")
                        item.target = self
                        item.representedObject = DisplayModeMenuToken(displayId: active.id, width: w, height: h, hiDPI: false)
                        item.state = (w == active.width && h == active.height && !active.isHiDPI) ? .on : .off
                        menu.addItem(item)
                    }
                }

                if !hiDPIModes.isEmpty {
                    menu.addItem(.separator())
                    let hiHeader = NSMenuItem(title: "HiDPI", action: nil, keyEquivalent: "")
                    hiHeader.isEnabled = false
                    menu.addItem(hiHeader)
                    for mode in hiDPIModes {
                        let w = mode[0], h = mode[1]
                        let item = NSMenuItem(title: "\(w) × \(h) (HiDPI)", action: #selector(selectResolutionMenuItem(_:)), keyEquivalent: "")
                        item.target = self
                        item.representedObject = DisplayModeMenuToken(displayId: active.id, width: w, height: h, hiDPI: true)
                        item.state = (w == active.width && h == active.height && active.isHiDPI) ? .on : .off
                        menu.addItem(item)
                    }
                }
            }

            if active.canRestore == true {
                menu.addItem(.separator())
                let restoreItem = NSMenuItem(title: "恢复原分辨率", action: #selector(restoreResolutionAction), keyEquivalent: "")
                restoreItem.target = self
                menu.addItem(restoreItem)
            }

            if active.isVirtual == true {
                menu.addItem(.separator())
                for (title, mirror) in [("镜像物理屏", true), ("扩展桌面", false)] {
                    let item = NSMenuItem(title: title, action: #selector(selectVirtualDisplayLayout(_:)), keyEquivalent: "")
                    item.target = self
                    item.tag = mirror ? 1 : 0
                    item.state = (active.mirrored == true) == mirror ? .on : .off
                    menu.addItem(item)
                }
                let removeItem = NSMenuItem(title: "移除虚拟显示器", action: #selector(removeVirtualDisplayAction), keyEquivalent: "")
                removeItem.target = self
                menu.addItem(removeItem)
            } else if hostStatus?.virtualDisplays != false {
                menu.addItem(.separator())
                let virtualItem = NSMenuItem(
                    title: "使用虚拟显示器（匹配当前窗口）",
                    action: #selector(useVirtualDisplayAction),
                    keyEquivalent: ""
                )
                virtualItem.target = self
                menu.addItem(virtualItem)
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
        let bitrateMbps = Self.bitrateOptions[selectedBitrateIndex].mbps
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.api.switchDisplay(
                    sessionID: sessionID,
                    displayId: displayId,
                    maxBitrateMbps: bitrateMbps,
                    fps: self.selectedFPS
                )
                await MainActor.run {
                    self.requestRemoteKeyframe()
                }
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
        let isVirtual = active.isVirtual == true
        let mode = windowDisplayMode(minimumWidth: isVirtual ? 640 : 800)
        applyDisplayMode(
            displayId: active.id,
            width: mode.width,
            height: mode.height,
            hiDPI: mode.hiDPI,
            mirror: isVirtual ? (active.mirrored ?? true) : nil
        )
    }

    private func windowDisplayMode(minimumWidth: Int = 640) -> (width: Int, height: Int, hiDPI: Bool) {
        (
            max(minimumWidth, Int(canvasView.bounds.width.rounded())),
            max(600, Int(canvasView.bounds.height.rounded())),
            (window?.backingScaleFactor ?? 2.0) >= 2.0
        )
    }

    @objc private func selectVirtualDisplayLayout(_ sender: NSMenuItem) {
        guard let active = currentDisplay, active.isVirtual == true else { return }
        let mirror = sender.tag == 1
        applyDisplayMode(
            displayId: active.id,
            width: active.width,
            height: active.height,
            hiDPI: active.isHiDPI,
            mirror: mirror,
            layoutTitle: sender.title
        )
    }

    @objc private func useVirtualDisplayAction() {
        let mode = windowDisplayMode()
        let existing = displays.first(where: { $0.isVirtual == true })
        let api = self.api
        Task { @MainActor [weak self] in
            do {
                let virtualDisplay: ViewerDisplayInfo
                if let existing {
                    virtualDisplay = try await api.setDisplayMode(
                        displayId: existing.id,
                        width: mode.width,
                        height: mode.height,
                        hiDPI: mode.hiDPI,
                        mirror: existing.mirrored ?? true
                    )
                } else {
                    virtualDisplay = try await api.createVirtualDisplay(
                        width: mode.width, height: mode.height, hiDPI: mode.hiDPI, mirror: true
                    )
                }
                let status = try await api.fetchStatus()
                guard let self, !self.closing, self.api === api else { return }
                self.hostStatus = status
                self.displays = status.displays ?? (self.displays.filter { $0.id != virtualDisplay.id } + [virtualDisplay])
                try await self.activateDisplay(virtualDisplay.id)
                guard !self.closing, self.api === api else { return }
                self.showToast("已切换到虚拟显示器")
            } catch {
                guard let self, !self.closing, self.api === api else { return }
                self.showToast("使用虚拟显示器失败：\(error.localizedDescription)")
            }
        }
    }

    @objc private func removeVirtualDisplayAction() {
        guard let active = currentDisplay, active.isVirtual == true else { return }
        let api = self.api
        Task { @MainActor [weak self] in
            do {
                try await api.removeVirtualDisplay(displayId: active.id)
                let status = try await api.fetchStatus()
                guard let self, !self.closing, self.api === api else { return }
                self.hostStatus = status
                self.displays = status.displays ?? self.displays.filter { $0.id != active.id }
                let remaining = self.displays.first(where: { $0.primary == true }) ?? self.displays.first
                try await self.activateDisplay(remaining?.id)
                guard !self.closing, self.api === api else { return }
                self.showToast("已移除虚拟显示器")
            } catch {
                guard let self, !self.closing, self.api === api else { return }
                self.showToast("移除虚拟显示器失败：\(error.localizedDescription)")
            }
        }
    }

    private func activateDisplay(_ displayID: String?) async throws {
        currentDisplayID = displayID
        refreshHUDText()
        if let displayID, let currentSessionID {
            try await api.switchDisplay(
                sessionID: currentSessionID,
                displayId: displayID,
                maxBitrateMbps: Self.bitrateOptions[selectedBitrateIndex].mbps,
                fps: selectedFPS
            )
            requestRemoteKeyframe()
        }
    }

    @objc private func selectResolutionMenuItem(_ sender: NSMenuItem) {
        guard let token = sender.representedObject as? DisplayModeMenuToken else { return }
        applyDisplayMode(displayId: token.displayId, width: token.width, height: token.height, hiDPI: token.hiDPI)
    }

    private func applyDisplayMode(
        displayId: String, width: Int, height: Int, hiDPI: Bool, mirror: Bool? = nil, layoutTitle: String? = nil
    ) {
        let api = self.api
        Task { @MainActor [weak self] in
            do {
                let updated = try await api.setDisplayMode(
                    displayId: displayId, width: width, height: height, hiDPI: hiDPI, mirror: mirror
                )
                guard let self, !self.closing, self.api === api else { return }
                self.replaceDisplayInfo(updated)
                if let layoutTitle {
                    let status = try await api.fetchStatus()
                    guard !self.closing, self.api === api else { return }
                    self.hostStatus = status
                    self.displays = status.displays ?? self.displays
                    self.showToast("已切换为\(layoutTitle)")
                } else {
                    let tag = updated.isHiDPI ? " HiDPI" : ""
                    self.showToast("已切换分辨率为 \(updated.width)×\(updated.height)\(tag)")
                }
                self.refreshHUDText()
            } catch {
                guard let self, !self.closing, self.api === api else { return }
                let action = layoutTitle == nil ? "修改分辨率" : "切换显示布局"
                self.showToast("\(action)失败：\(error.localizedDescription)")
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

        // 1. Bitrate section
        for (idx, option) in Self.bitrateOptions.enumerated() {
            let item = NSMenuItem(title: option.title, action: #selector(selectBitrateMenuItem(_:)), keyEquivalent: "")
            item.target = self
            item.tag = idx
            item.state = (idx == selectedBitrateIndex) ? .on : .off
            menu.addItem(item)
        }

        // 2. FPS section
        menu.addItem(.separator())
        for fps in Self.fpsOptions {
            let item = NSMenuItem(title: "\(fps) 帧", action: #selector(selectFPSMenuItem(_:)), keyEquivalent: "")
            item.target = self
            item.tag = fps
            item.state = (fps == selectedFPS) ? .on : .off
            menu.addItem(item)
        }

        // 3. Codec section (H.265 default / H.264)
        menu.addItem(.separator())
        let hostSupportsHEVC = hostStatus?.supportsHEVC ?? true
        for codec in [CodecOption.hevc, CodecOption.h264] {
            let title = (codec == .hevc && !hostSupportsHEVC) ? "\(codec.menuTitle)（被控端不支持）" : codec.menuTitle
            let item = NSMenuItem(title: title, action: #selector(selectCodecMenuItem(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = codec.rawValue
            item.isEnabled = (codec == .h264) || hostSupportsHEVC
            item.state = (codec == selectedCodec) ? .on : .off
            menu.addItem(item)
        }

        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 6), in: sender)
    }

    @objc private func selectBitrateMenuItem(_ sender: NSMenuItem) {
        let idx = sender.tag
        guard idx >= 0 && idx < Self.bitrateOptions.count else { return }
        selectedBitrateIndex = idx
        applyCurrentStreamSettings(toast: "传输速率已切换：\(Self.bitrateOptions[idx].title)")
    }

    @objc private func selectFPSMenuItem(_ sender: NSMenuItem) {
        let fps = sender.tag
        guard Self.fpsOptions.contains(fps) else { return }
        selectedFPS = fps
        applyCurrentStreamSettings(toast: "帧率已切换：\(fps) 帧")
    }

    @objc private func selectCodecMenuItem(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let codec = CodecOption(rawValue: raw),
              codec != selectedCodec else { return }
        selectedCodec = codec
        showToast("正在切换编码为 \(codec.menuTitle)…")
        startConnectionFlow()
    }

    private func applyCurrentStreamSettings(toast: String) {
        guard let sessionID = currentSessionID else { return }
        let bitrateMbps = Self.bitrateOptions[selectedBitrateIndex].mbps
        let fps = selectedFPS
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.api.updateStream(
                    sessionID: sessionID,
                    maxBitrateMbps: bitrateMbps,
                    updateBitrate: true,
                    fps: fps
                )
                await MainActor.run {
                    self.showToast(toast)
                }
            } catch {
                await MainActor.run {
                    self.showToast("切换画质失败：\(error.localizedDescription)")
                }
            }
        }
    }

    @objc private func submitAuthAction() {
        startConnectionFlow(withToken: authField.stringValue, userInitiated: true)
    }

    @objc private func toggleCaptureAction() {
        toggleCapture()
    }

    private func toggleCapture() {
        captureState.toggleCapture()
        if captureState.isCaptureDesired && !ensureAccessibilityPermission() {
            captureState.toggleCapture()
        }
        refreshToolbarButtonAppearances()
        updateCaptureState()
    }

    @objc private func toggleMuteAction() {
        isMuted.toggle()
        rtcClient.setAudioMuted(isMuted)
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
                        self.rtcClient.setAudioMuted(true)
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

    @objc private func disconnectAction() {
        window?.close()
    }

    @objc private func reconnectAction() {
        startConnectionFlow(userInitiated: true)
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
        let trusted = AXIsProcessTrusted()
        let shouldRunTap = captureState.shouldRunEventTap(viewerHasFocus: viewerHasFocus, isAccessibilityTrusted: trusted)
        interceptor.isCaptureActive = captureState.shouldInterceptShortcuts(viewerHasFocus: viewerHasFocus, isAccessibilityTrusted: trusted)
        if shouldRunTap {
            _ = interceptor.start()
        } else {
            interceptor.stop()
        }
    }

    // MARK: - NSWindowDelegate

    func window(
        _ window: NSWindow,
        willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions
    ) -> NSApplication.PresentationOptions {
        return [.fullScreen, .hideMenuBar, .hideDock]
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        captureState.setFullscreen(true)
        window?.makeFirstResponder(canvasView)
        refreshToolbarButtonAppearances()
        updateCaptureState()
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        captureState.setFullscreen(false)
        window?.makeFirstResponder(canvasView)
        refreshToolbarButtonAppearances()
        updateCaptureState()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        updateCaptureState()
    }

    func windowDidResignKey(_ notification: Notification) {
        canvasView.cancelActiveMagnify()
        canvasView.releasePendingCommandKeys()
        releaseModifierKeys()
        updateCaptureState()
    }

    func windowWillClose(_ notification: Notification) {
        captureState.setFullscreen(false)
        closing = true
        reconnectSuppressed = true
        connectTask?.cancel()
        cancelReconnectTimers()
        firstFrameWatchdogTask?.cancel()
        firstFrameWatchdogTask = nil
        retireCurrentSession(using: api)
        hideToast()
        clipboardBridge.cancel()
        canvasView.cancelActiveMagnify()
        canvasView.releasePendingCommandKeys()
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
