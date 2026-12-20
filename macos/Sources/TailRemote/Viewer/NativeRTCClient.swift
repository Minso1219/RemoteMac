import Foundation
import WebRTC

struct ViewerRTCStats: Equatable, Sendable {
    var fps: Int = 0
    var rttMs: Int?
    var codecName: String = ""
    var bitrateKbps: Int = 0
    var width: Int = 0
    var height: Int = 0

    var summaryText: String {
        summaryText(logicalWidth: nil, logicalHeight: nil)
    }

    func summaryText(logicalWidth: Int?, logicalHeight: Int?) -> String {
        var parts: [String] = []
        let displayW = (logicalWidth ?? 0) > 0 ? logicalWidth! : width
        let displayH = (logicalHeight ?? 0) > 0 ? logicalHeight! : height
        if displayW > 0 && displayH > 0 {
            parts.append("\(displayW)×\(displayH)")
        }
        parts.append("\(fps) fps")
        if let rttMs {
            parts.append("\(rttMs) ms")
        }
        if !codecName.isEmpty {
            parts.append(codecName)
        }
        if bitrateKbps > 0 {
            if bitrateKbps >= 1000 {
                parts.append(String(format: "%.1f Mbps", Double(bitrateKbps) / 1000.0))
            } else {
                parts.append("\(bitrateKbps) kbps")
            }
        }
        return parts.joined(separator: " · ")
    }
}

final class VideoFrameSizeObserver: NSObject, RTCVideoRenderer {
    var onSizeChange: ((CGSize) -> Void)?
    var onFirstFrame: (() -> Void)?

    private let lock = NSLock()
    private var lastSize: CGSize = .zero
    private var sawFirstFrame = false

    func reset() {
        lock.withLock {
            lastSize = .zero
            sawFirstFrame = false
        }
    }

    func setSize(_ size: CGSize) {
        notifySize(size)
    }

    func renderFrame(_ frame: RTCVideoFrame?) {
        guard let frame else { return }
        let width: CGFloat
        let height: CGFloat
        switch frame.rotation {
        case ._90, ._270:
            width = CGFloat(frame.height)
            height = CGFloat(frame.width)
        default:
            width = CGFloat(frame.width)
            height = CGFloat(frame.height)
        }
        notifySize(CGSize(width: width, height: height))
        let isFirst = lock.withLock { () -> Bool in
            if sawFirstFrame { return false }
            sawFirstFrame = true
            return true
        }
        if isFirst {
            DispatchQueue.main.async { [weak self] in
                self?.onFirstFrame?()
            }
        }
    }

    private func notifySize(_ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        let changed = lock.withLock { () -> Bool in
            if lastSize == size { return false }
            lastSize = size
            return true
        }
        if changed {
            DispatchQueue.main.async { [weak self] in
                self?.onSizeChange?(size)
            }
        }
    }
}

final class NativeRTCClient: NSObject, RTCPeerConnectionDelegate, RTCDataChannelDelegate {
    static let sharedAudioDevice = PlayoutOnlyAudioDevice()

    private static let sharedFactory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        let factory = RTCPeerConnectionFactory(
            encoderFactory: nil,
            decoderFactory: RTCDefaultVideoDecoderFactory(),
            audioDevice: sharedAudioDevice
        )
        let opts = RTCPeerConnectionFactoryOptions()
        opts.ignoreLoopbackNetworkAdapter = false
        opts.ignoreVPNNetworkAdapter = false
        factory.setOptions(opts)
        return factory
    }()

    static var supportedVideoCodecs: [String] {
        let caps = sharedFactory.rtpReceiverCapabilities(forKind: "video").codecs
        return Array(Set(caps.map { $0.name.uppercased() })).sorted()
    }

    var onConnectionStateChange: ((RTCPeerConnectionState) -> Void)?
    var onRemoteVideoTrack: ((RTCVideoTrack) -> Void)?
    var onDataChannelMessage: ((String) -> Void)?
    var onDataChannelOpen: (() -> Void)?
    var onStatsUpdate: ((ViewerRTCStats) -> Void)?

    private var peer: RTCPeerConnection?
    private var inputChannel: RTCDataChannel?
    private var mouseChannel: RTCDataChannel?
    private var audioTransceiver: RTCRtpTransceiver?
    private var remoteVideoTrack: RTCVideoTrack?
    private var statsTask: Task<Void, Never>?

    private let lock = NSLock()
    private var gatheringComplete = false
    private var gatherWaiters: [CheckedContinuation<Void, Never>] = []
    private var lastStatsTime: TimeInterval = 0
    private var lastBytesReceived: Int = 0
    private var lastFramesDecoded: Int = 0

    func createOffer(
        hostSupportsHEVC: Bool,
        preferHEVC: Bool,
        includeAudio: Bool
    ) async throws -> String {
        close()

        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        config.tcpCandidatePolicy = .disabled
        config.continualGatheringPolicy = .gatherOnce
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let pc = Self.sharedFactory.peerConnection(with: config, constraints: constraints, delegate: self) else {
            throw NSError(domain: "NativeRTCClient", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to create RTCPeerConnection."])
        }
        self.peer = pc

        let videoInit = RTCRtpTransceiverInit()
        videoInit.direction = .recvOnly
        guard let videoTransceiver = pc.addTransceiver(of: .video, init: videoInit) else {
            throw NSError(domain: "NativeRTCClient", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to add video transceiver."])
        }

        let caps = Self.sharedFactory.rtpReceiverCapabilities(forKind: "video").codecs
        let wantsHEVC = preferHEVC && hostSupportsHEVC && caps.contains {
            let n = $0.name.uppercased()
            return n == "H265" || n == "HEVC"
        }
        let targetCodec = wantsHEVC ? "H265" : "H264"
        let primary = caps.filter {
            let n = $0.name.uppercased()
            return targetCodec == "H265" ? (n == "H265" || n == "HEVC") : n == targetCodec
        }
        let fallback = caps.filter {
            let n = $0.name.uppercased()
            return n == "H264" && !primary.contains($0)
        }
        let aux = caps.filter { ["rtx", "red", "ulpfec", "flexfec-03"].contains($0.name.lowercased()) }
        let rest = caps.filter { !primary.contains($0) && !fallback.contains($0) && !aux.contains($0) }
        try? videoTransceiver.setCodecPreferences(primary + fallback + aux + rest, error: ())

        if includeAudio {
            let audioInit = RTCRtpTransceiverInit()
            audioInit.direction = .recvOnly
            audioTransceiver = pc.addTransceiver(of: .audio, init: audioInit)
        }

        let inputConfig = RTCDataChannelConfiguration()
        inputConfig.isOrdered = true
        if let dc = pc.dataChannel(forLabel: "input", configuration: inputConfig) {
            dc.delegate = self
            inputChannel = dc
        }

        let mouseConfig = RTCDataChannelConfiguration()
        mouseConfig.isOrdered = false
        mouseConfig.maxRetransmits = 0
        if let dc = pc.dataChannel(forLabel: "mouse", configuration: mouseConfig) {
            dc.delegate = self
            mouseChannel = dc
        }

        let offer = try await pc.offer(for: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil))
        let upgradedSDP = Self.upgradeVideoLevels(in: offer.sdp)
        lock.withLock { gatheringComplete = false }
        do {
            try await pc.setLocalDescription(RTCSessionDescription(type: .offer, sdp: upgradedSDP))
        } catch {
            try await pc.setLocalDescription(offer)
        }
        await waitForGathering(timeoutSeconds: 2.5)
        guard let localSDP = pc.localDescription?.sdp else {
            throw NSError(domain: "NativeRTCClient", code: 3, userInfo: [NSLocalizedDescriptionKey: "Missing local offer SDP."])
        }
        return Self.upgradeVideoLevels(in: localSDP)
    }

    /// Upgrades default WebRTC SDP H.264/H.265 codec levels (often 3.1 / 720p) to Level 5.2 / 6.0
    /// so the TailRemote host captures at full native resolution on Apple Silicon VideoToolbox.
    static func upgradeVideoLevels(in sdp: String) -> String {
        let separator = sdp.contains("\r\n") ? "\r\n" : "\n"
        let lines = sdp.components(separatedBy: separator)
        var hevcPTs = Set<String>()
        for line in lines where line.hasPrefix("a=rtpmap:") {
            let body = line.dropFirst("a=rtpmap:".count)
            let parts = body.split(separator: " ", maxSplits: 1)
            if parts.count == 2 {
                let codecPart = parts[1].uppercased()
                if codecPart.hasPrefix("H265/") || codecPart.hasPrefix("HEVC/") {
                    hevcPTs.insert(String(parts[0]))
                }
            }
        }

        let h264Regex = try? NSRegularExpression(pattern: #"profile-level-id=([0-9a-fA-F]{4})([0-9a-fA-F]{2})\b"#)
        let hevcLevelRegex = try? NSRegularExpression(pattern: #"\blevel-id=(\d+)\b"#, options: .caseInsensitive)

        let updated = lines.map { line -> String in
            guard line.hasPrefix("a=fmtp:") else { return line }
            let body = line.dropFirst("a=fmtp:".count)
            let parts = body.split(separator: " ", maxSplits: 1)
            let pt = parts.first.map(String.init) ?? ""

            if hevcPTs.contains(pt) {
                let nsLine = line as NSString
                let range = NSRange(location: 0, length: nsLine.length)
                if let match = hevcLevelRegex?.firstMatch(in: line, range: range),
                   let valRange = Range(match.range(at: 1), in: line),
                   let currentLevel = Int(line[valRange]) {
                    if currentLevel < 180 {
                        return hevcLevelRegex!.stringByReplacingMatches(in: line, range: range, withTemplate: "level-id=180")
                    }
                    return line
                }
                return "\(line);level-id=180"
            }

            if line.contains("packetization-mode=1"), let h264Regex {
                let nsLine = line as NSString
                let range = NSRange(location: 0, length: nsLine.length)
                if let match = h264Regex.firstMatch(in: line, range: range),
                   let prefixRange = Range(match.range(at: 1), in: line),
                   let levelRange = Range(match.range(at: 2), in: line),
                   let levelByte = UInt8(line[levelRange], radix: 16),
                   levelByte < 0x34 {
                    let prefix = String(line[prefixRange])
                    return h264Regex.stringByReplacingMatches(
                        in: line,
                        range: range,
                        withTemplate: "profile-level-id=\(prefix)34"
                    )
                }
            }
            return line
        }
        return updated.joined(separator: separator)
    }

    func createAudioRenegotiationOffer() async throws -> String {
        guard let pc = peer else {
            throw NSError(domain: "NativeRTCClient", code: 4, userInfo: [NSLocalizedDescriptionKey: "Peer connection is closed."])
        }
        if audioTransceiver == nil {
            let audioInit = RTCRtpTransceiverInit()
            audioInit.direction = .recvOnly
            audioTransceiver = pc.addTransceiver(of: .audio, init: audioInit)
        }
        let offer = try await pc.offer(for: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil))
        try await pc.setLocalDescription(offer)
        guard let localSDP = pc.localDescription?.sdp else {
            throw NSError(domain: "NativeRTCClient", code: 5, userInfo: [NSLocalizedDescriptionKey: "Missing audio renegotiation SDP."])
        }
        return localSDP
    }

    func applyAnswer(_ sdp: String) async throws {
        guard let pc = peer else {
            throw NSError(domain: "NativeRTCClient", code: 6, userInfo: [NSLocalizedDescriptionKey: "Peer connection is closed."])
        }
        try await pc.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: sdp))
        startStatsPolling()
    }

    var isInputChannelOpen: Bool {
        inputChannel?.readyState == .open
    }

    @discardableResult
    func sendInput(_ data: Data) -> Bool {
        guard let dc = inputChannel, dc.readyState == .open else { return false }
        return dc.sendData(RTCDataBuffer(data: data, isBinary: true))
    }

    @discardableResult
    func sendMouseMove(_ data: Data) -> Bool {
        if let mouse = mouseChannel, mouse.readyState == .open {
            if mouse.bufferedAmount == 0 && (inputChannel?.bufferedAmount ?? 0) == 0 {
                return mouse.sendData(RTCDataBuffer(data: data, isBinary: true))
            }
            return false
        }
        guard let dc = inputChannel, dc.readyState == .open, dc.bufferedAmount == 0 else { return false }
        return dc.sendData(RTCDataBuffer(data: data, isBinary: true))
    }

    @discardableResult
    func sendReliableMove(_ data: Data) -> Bool {
        guard let dc = inputChannel, dc.readyState == .open else { return false }
        return dc.sendData(RTCDataBuffer(data: data, isBinary: true))
    }

    func close() {
        statsTask?.cancel()
        statsTask = nil
        lastStatsTime = 0
        lastBytesReceived = 0
        lastFramesDecoded = 0

        let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            gatheringComplete = true
            let w = gatherWaiters
            gatherWaiters.removeAll()
            return w
        }
        for w in waiters { w.resume() }

        inputChannel?.delegate = nil
        inputChannel?.close()
        inputChannel = nil

        mouseChannel?.delegate = nil
        mouseChannel?.close()
        mouseChannel = nil

        audioTransceiver = nil
        remoteVideoTrack = nil

        peer?.close()
        peer = nil
    }

    private func startStatsPolling() {
        statsTask?.cancel()
        statsTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, let pc = self.peer else { break }
                let report = await pc.statistics()
                let now = ProcessInfo.processInfo.systemUptime
                var stats = ViewerRTCStats()
                var selectedPairId: String?

                for stat in report.statistics.values {
                    if stat.type == "transport", let pairId = stat.values["selectedCandidatePairId"] as? String {
                        selectedPairId = pairId
                    } else if stat.type == "inbound-rtp", (stat.values["kind"] as? String) == "video" {
                        let bytes = (stat.values["bytesReceived"] as? NSNumber)?.intValue ?? 0
                        let frames = (stat.values["framesDecoded"] as? NSNumber)?.intValue ?? 0
                        let width = (stat.values["frameWidth"] as? NSNumber)?.intValue ?? 0
                        let height = (stat.values["frameHeight"] as? NSNumber)?.intValue ?? 0
                        stats.width = width
                        stats.height = height
                        if let fpsNum = stat.values["framesPerSecond"] as? NSNumber {
                            stats.fps = Int(fpsNum.doubleValue.rounded())
                        } else if self.lastStatsTime > 0 && now > self.lastStatsTime {
                            stats.fps = max(0, Int((Double(frames - self.lastFramesDecoded) / (now - self.lastStatsTime)).rounded()))
                        }
                        if self.lastStatsTime > 0 && now > self.lastStatsTime && bytes >= self.lastBytesReceived {
                            let bits = Double(bytes - self.lastBytesReceived) * 8.0
                            stats.bitrateKbps = Int((bits / (now - self.lastStatsTime) / 1000.0).rounded())
                        }
                        self.lastBytesReceived = bytes
                        self.lastFramesDecoded = frames
                        self.lastStatsTime = now
                        if let codecId = stat.values["codecId"] as? String,
                           let mime = report.statistics[codecId]?.values["mimeType"] as? String {
                            stats.codecName = mime.replacingOccurrences(of: "video/", with: "").uppercased()
                        }
                    }
                }
                if let pairId = selectedPairId,
                   let pair = report.statistics[pairId],
                   let rttSeconds = (pair.values["currentRoundTripTime"] as? NSNumber)?.doubleValue {
                    stats.rttMs = Int((rttSeconds * 1000.0).rounded())
                }
                let snapshot = stats
                let callback = self.onStatsUpdate
                DispatchQueue.main.async {
                    callback?(snapshot)
                }
            }
        }
    }

    private func finishGathering() {
        let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            if gatheringComplete { return [] }
            gatheringComplete = true
            let w = gatherWaiters
            gatherWaiters.removeAll()
            return w
        }
        for w in waiters { w.resume() }
    }

    private func waitForGathering(timeoutSeconds: Double) async {
        if lock.withLock({ gatheringComplete }) || peer?.iceGatheringState == .complete { return }
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await withCheckedContinuation { continuation in
                    let done = self.lock.withLock { () -> Bool in
                        if self.gatheringComplete { return true }
                        self.gatherWaiters.append(continuation)
                        return false
                    }
                    if done { continuation.resume() }
                }
            }
            group.addTask {
                try? await Task.sleep(for: .milliseconds(Int(timeoutSeconds * 1000)))
                self.finishGathering()
            }
            await group.next()
            group.cancelAll()
        }
    }

    // MARK: - RTCPeerConnectionDelegate

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCPeerConnectionState) {
        DispatchQueue.main.async { [weak self] in
            self?.onConnectionStateChange?(newState)
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {
        if newState == .complete {
            finishGathering()
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd rtpReceiver: RTCRtpReceiver, streams mediaStreams: [RTCMediaStream]) {
        if let videoTrack = rtpReceiver.track as? RTCVideoTrack {
            remoteVideoTrack = videoTrack
            DispatchQueue.main.async { [weak self] in
                self?.onRemoteVideoTrack?(videoTrack)
            }
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}

    // MARK: - RTCDataChannelDelegate

    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        if dataChannel === inputChannel && dataChannel.readyState == .open {
            DispatchQueue.main.async { [weak self] in
                self?.onDataChannelOpen?()
            }
        }
    }

    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        guard !buffer.isBinary, let text = String(data: buffer.data, encoding: .utf8) else { return }
        DispatchQueue.main.async { [weak self] in
            self?.onDataChannelMessage?(text)
        }
    }
}
