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

@MainActor
final class NativeViewerWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate {
    private static let captureItemID = NSToolbarItem.Identifier("viewer.capture")
    private static let muteItemID = NSToolbarItem.Identifier("viewer.mute")
    private static let displayItemID = NSToolbarItem.Identifier("viewer.display")
    private static let qualityItemID = NSToolbarItem.Identifier("viewer.quality")
    private static let hudItemID = NSToolbarItem.Identifier("viewer.hud")
    private static let reconnectItemID = NSToolbarItem.Identifier("viewer.reconnect")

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
    private let hudLabel = NSTextField(labelWithString: "Connecting…")
    private let toastLabel = NSTextField(labelWithString: "")
    private let authOverlay = NSVisualEffectView()
    private let authTitleLabel = NSTextField(labelWithString: "需要连接口令")
    private let authHintLabel = NSTextField(labelWithString: "输入 6 位口令或粘贴完整分享链接")
    private let authField = NSSecureTextField()
    private let authErrorLabel = NSTextField(labelWithString: "")
    private let authButton = NSButton(title: "连接", target: nil, action: nil)

    private let captureButton = NSButton()
    private let muteButton = NSButton()
    private let displayPopUp = NSPopUpButton()
    private let qualityPopUp = NSPopUpButton()
    private let hudButton = NSButton()
    private let reconnectButton = NSButton()

    private let inputEncoder = NativeInputEncoder()
    private let interceptor = ViewerShortcutInterceptor()
    private let rtcClient = NativeRTCClient()
    private var api: ViewerAPIClient
    private var clipboardBridge: NativeClipboardBridge!

    private var activityToken: NSObjectProtocol?
    private var hostStatus: ViewerHostStatus?
    private var currentSessionID: String?
    private var currentDisplayID: String?
    private var selectedPresetIndex = 0
    private var audioEnabled = false
    private var isMuted = true
    private var showHUD = true
    private var captureRequested = false
    private var windowFullscreen = false
    private var closing = false
    private var connectTask: Task<Void, Never>?
    private var toastHideTask: Task<Void, Never>?
    private let clientID = UUID().uuidString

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
        configureToolbar(for: window)
        configureOverlays()
        wireCallbacks()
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

    private func configureToolbar(for window: NSWindow) {
        captureButton.setButtonType(.toggle)
        captureButton.bezelStyle = .texturedRounded
        captureButton.title = "捕获快捷键"
        captureButton.target = self
        captureButton.action = #selector(toggleCaptureAction)

        muteButton.setButtonType(.momentaryPushIn)
        muteButton.bezelStyle = .texturedRounded
        muteButton.image = NSImage(systemSymbolName: "speaker.slash.fill", accessibilityDescription: "静音")
        muteButton.toolTip = "开启/静音远端声音"
        muteButton.target = self
        muteButton.action = #selector(toggleMuteAction)

        displayPopUp.bezelStyle = .texturedRounded
        displayPopUp.target = self
        displayPopUp.action = #selector(displaySelectionChanged)
        displayPopUp.addItem(withTitle: "主显示器")
        displayPopUp.isEnabled = false

        qualityPopUp.bezelStyle = .texturedRounded
        qualityPopUp.target = self
        qualityPopUp.action = #selector(qualitySelectionChanged)
        for preset in Self.presets {
            qualityPopUp.addItem(withTitle: preset.title)
        }
        qualityPopUp.selectItem(at: selectedPresetIndex)

        hudButton.setButtonType(.toggle)
        hudButton.bezelStyle = .texturedRounded
        hudButton.state = showHUD ? .on : .off
        hudButton.image = NSImage(systemSymbolName: "gauge.with.dots.needle.bottom.50percent", accessibilityDescription: "HUD")
        hudButton.toolTip = "显示/隐藏延迟与帧率角标"
        hudButton.target = self
        hudButton.action = #selector(toggleHUDAction)

        reconnectButton.bezelStyle = .texturedRounded
        reconnectButton.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "重连")
        reconnectButton.toolTip = "重新连接"
        reconnectButton.target = self
        reconnectButton.action = #selector(reconnectAction)

        let toolbar = NSToolbar(identifier: "RemoteMacViewerToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
        window.toolbarStyle = .unifiedCompact
    }

    private func configureOverlays() {
        // HUD pill (top-right)
        hudLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        hudLabel.textColor = NSColor.white.withAlphaComponent(0.92)
        hudLabel.backgroundColor = NSColor.black.withAlphaComponent(0.55)
        hudLabel.drawsBackground = true
        hudLabel.isBezeled = false
        hudLabel.isEditable = false
        hudLabel.wantsLayer = true
        hudLabel.layer?.cornerRadius = 6
        hudLabel.layer?.masksToBounds = true
        hudLabel.translatesAutoresizingMaskIntoConstraints = false
        hudLabel.isHidden = !showHUD
        containerView.addSubview(hudLabel)

        // Toast pill (bottom-center)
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

        // Auth overlay (center)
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
            hudLabel.topAnchor.constraint(equalTo: containerView.topAnchor, constant: 12),
            hudLabel.trailingAnchor.constraint(equalTo: containerView.trailingAnchor, constant: -12),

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
        canvasView.onModifiersChanged = { [weak self] _ in
            guard self != nil else { return }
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
            case .failed, .disconnected:
                self.hudLabel.stringValue = "  Reconnecting…  "
            case .closed:
                break
            default:
                break
            }
        }
        rtcClient.onStatsUpdate = { [weak self] stats in
            guard let self, !self.closing else { return }
            self.hudLabel.stringValue = "  \(stats.summaryText)  "
        }
        rtcClient.onDataChannelMessage = { [weak self] raw in
            self?.handleDataChannelJSON(raw)
        }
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
        hudLabel.stringValue = "  Connecting…  "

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
                    self.populateDisplays(status.displays ?? [])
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
                    self.hudLabel.stringValue = "  Auth Required  "
                }
            } catch {
                if Task.isCancelled { return }
                await MainActor.run {
                    self.hudLabel.stringValue = "  Disconnected  "
                    self.showToast("连接失败：\(error.localizedDescription)")
                }
            }
        }
    }

    private static func extractURLToken(_ url: URL) -> String? {
        let extracted = ViewerPasscodeParser.extractPasscode(from: url.absoluteString)
        return extracted == url.absoluteString ? nil : extracted
    }

    private func populateDisplays(_ displays: [ViewerDisplayInfo]) {
        displayPopUp.removeAllItems()
        guard !displays.isEmpty else {
            displayPopUp.addItem(withTitle: "主显示器")
            displayPopUp.isEnabled = false
            return
        }
        for display in displays {
            let title = "\(display.displayName) (\(display.width)×\(display.height))"
            displayPopUp.addItem(withTitle: title)
            displayPopUp.lastItem?.representedObject = display.id
        }
        if let currentDisplayID,
           let idx = displays.firstIndex(where: { $0.id == currentDisplayID }) {
            displayPopUp.selectItem(at: idx)
        } else if let idx = displays.firstIndex(where: { $0.primary == true }) {
            displayPopUp.selectItem(at: idx)
            currentDisplayID = displays[idx].id
        }
        displayPopUp.isEnabled = displays.count > 1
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

    // MARK: - Actions

    @objc private func submitAuthAction() {
        let raw = authField.stringValue
        startConnectionFlow(withToken: raw)
    }

    @objc private func toggleCaptureAction() {
        captureRequested = captureButton.state == .on
        if captureRequested && !ensureAccessibilityPermission() {
            captureRequested = false
            captureButton.state = .off
        }
        updateCaptureState()
    }

    private func toggleCapture() {
        captureRequested.toggle()
        if captureRequested && !ensureAccessibilityPermission() {
            captureRequested = false
        }
        captureButton.state = captureRequested ? .on : .off
        updateCaptureState()
    }

    @objc private func toggleMuteAction() {
        isMuted.toggle()
        NativeRTCClient.sharedAudioDevice.isMuted = isMuted
        muteButton.image = NSImage(
            systemSymbolName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
            accessibilityDescription: isMuted ? "静音" : "声音已开启"
        )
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
                        self.showToast("音频开启失败：\(error.localizedDescription)")
                    }
                }
            }
        }
    }

    @objc private func displaySelectionChanged() {
        guard let sessionID = currentSessionID,
              let displayId = displayPopUp.selectedItem?.representedObject as? String else {
            return
        }
        currentDisplayID = displayId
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
            } catch {
                await MainActor.run {
                    self.showToast("切换显示器失败：\(error.localizedDescription)")
                }
            }
        }
    }

    @objc private func qualitySelectionChanged() {
        let idx = qualityPopUp.indexOfSelectedItem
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
            } catch {
                await MainActor.run {
                    self.showToast("切换画质失败：\(error.localizedDescription)")
                }
            }
        }
    }

    @objc private func toggleHUDAction() {
        showHUD = hudButton.state == .on
        hudLabel.isHidden = !showHUD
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
        window?.toolbar?.isVisible = false
        updateCaptureState()
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        windowFullscreen = false
        window?.toolbar?.isVisible = true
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

    // MARK: - NSToolbarDelegate

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [
            Self.captureItemID,
            Self.muteItemID,
            Self.displayItemID,
            Self.qualityItemID,
            .flexibleSpace,
            Self.hudItemID,
            Self.reconnectItemID
        ]
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarAllowedItemIdentifiers(toolbar)
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        switch itemIdentifier {
        case Self.captureItemID:
            item.label = "捕获"
            item.view = captureButton
        case Self.muteItemID:
            item.label = "静音"
            item.view = muteButton
        case Self.displayItemID:
            item.label = "显示器"
            item.view = displayPopUp
        case Self.qualityItemID:
            item.label = "画质"
            item.view = qualityPopUp
        case Self.hudItemID:
            item.label = "HUD"
            item.view = hudButton
        case Self.reconnectItemID:
            item.label = "重连"
            item.view = reconnectButton
        default:
            return nil
        }
        return item
    }
}
