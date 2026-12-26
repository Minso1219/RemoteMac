import Foundation
import os
import WebRTC

struct ViewerRTCStats: Equatable, Sendable {
    var fps: Int = 0
    var rttMs: Int?
    var codecName: String = ""
    var bitrateKbps: Int = 0
    var width: Int = 0
    var height: Int = 0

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
            decoderFactory: NativeVideoDecoderFactory(),
            audioDevice: sharedAudioDevice
        )
        let opts = RTCPeerConnectionFactoryOptions()
        opts.ignoreLoopbackNetworkAdapter = false
        opts.ignoreVPNNetworkAdapter = false
        factory.setOptions(opts)
        return factory
    }()

    var onConnectionStateChange: ((RTCPeerConnectionState) -> Void)?
    var onRemoteVideoTrack: ((RTCVideoTrack) -> Void)?
    var onDataChannelMessage: ((String) -> Void)?
    var onDataChannelOpen: (() -> Void)?
    var onStatsUpdate: ((ViewerRTCStats) -> Void)?

    private struct State {
        var peer: RTCPeerConnection?
        var inputChannel: RTCDataChannel?
        var mouseChannel: RTCDataChannel?
        var audioTransceiver: RTCRtpTransceiver?
        var remoteVideoTrack: RTCVideoTrack?
        var remoteAudioTrack: RTCAudioTrack?
        var audioMuted = true
        var gatheringComplete = false
        var gatherWaiters: [CheckedContinuation<Void, Never>] = []
        var statsTask: Task<Void, Never>?
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    func setAudioMuted(_ muted: Bool) {
        let audioTrack = state.withLockUnchecked { s -> RTCAudioTrack? in
            s.audioMuted = muted
            return s.remoteAudioTrack
        }
        audioTrack?.isEnabled = !muted
    }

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
        state.withLockUnchecked {
            $0.peer = pc
            $0.gatheringComplete = false
        }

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
            let transceiver = pc.addTransceiver(of: .audio, init: audioInit)
            state.withLockUnchecked {
                if $0.peer === pc { $0.audioTransceiver = transceiver }
            }
        }

        let inputConfig = RTCDataChannelConfiguration()
        inputConfig.isOrdered = true
        if let dc = pc.dataChannel(forLabel: "input", configuration: inputConfig) {
            dc.delegate = self
            state.withLockUnchecked {
                if $0.peer === pc { $0.inputChannel = dc }
            }
        }

        let mouseConfig = RTCDataChannelConfiguration()
        mouseConfig.isOrdered = false
        mouseConfig.maxRetransmits = 0
        if let dc = pc.dataChannel(forLabel: "mouse", configuration: mouseConfig) {
            dc.delegate = self
            state.withLockUnchecked {
                if $0.peer === pc { $0.mouseChannel = dc }
            }
        }

        let offer = try await pc.offer(for: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil))
        let upgradedSDP = Self.upgradeVideoLevels(in: offer.sdp)
        state.withLockUnchecked {
            if $0.peer === pc { $0.gatheringComplete = false }
        }
        do {
            try await pc.setLocalDescription(RTCSessionDescription(type: .offer, sdp: upgradedSDP))
        } catch {
            try await pc.setLocalDescription(offer)
        }
        await waitForGathering(for: pc, timeoutSeconds: 2.5)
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
        let (pc, existingTransceiver) = state.withLockUnchecked { ($0.peer, $0.audioTransceiver) }
        guard let pc else {
            throw NSError(domain: "NativeRTCClient", code: 4, userInfo: [NSLocalizedDescriptionKey: "Peer connection is closed."])
        }
        if existingTransceiver == nil {
            let audioInit = RTCRtpTransceiverInit()
            audioInit.direction = .recvOnly
            let transceiver = pc.addTransceiver(of: .audio, init: audioInit)
            state.withLockUnchecked {
                if $0.peer === pc { $0.audioTransceiver = transceiver }
            }
        }
        let offer = try await pc.offer(for: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil))
        try await pc.setLocalDescription(offer)
        guard let localSDP = pc.localDescription?.sdp else {
            throw NSError(domain: "NativeRTCClient", code: 5, userInfo: [NSLocalizedDescriptionKey: "Missing audio renegotiation SDP."])
        }
        return localSDP
    }

    func applyAnswer(_ sdp: String) async throws {
        guard let pc = state.withLockUnchecked({ $0.peer }) else {
            throw NSError(domain: "NativeRTCClient", code: 6, userInfo: [NSLocalizedDescriptionKey: "Peer connection is closed."])
        }
        try await pc.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: sdp))
        let isCurrent = state.withLockUnchecked { $0.peer === pc }
        if isCurrent {
            startStatsPolling(for: pc)
        }
    }

    @discardableResult
    func sendInput(_ data: Data) -> Bool {
        guard let dc = state.withLockUnchecked({ $0.inputChannel }), dc.readyState == .open else { return false }
        return dc.sendData(RTCDataBuffer(data: data, isBinary: true))
    }

    @discardableResult
    func sendInputText(_ data: Data) -> Bool {
        guard let dc = state.withLockUnchecked({ $0.inputChannel }), dc.readyState == .open else { return false }
        return dc.sendData(RTCDataBuffer(data: data, isBinary: false))
    }

    @discardableResult
    func sendMouseMove(_ data: Data) -> Bool {
        let (mouse, input) = state.withLockUnchecked { ($0.mouseChannel, $0.inputChannel) }
        if let mouse, mouse.readyState == .open {
            if mouse.bufferedAmount == 0 {
                return mouse.sendData(RTCDataBuffer(data: data, isBinary: true))
            }
            return false
        }
        guard let dc = input, dc.readyState == .open, dc.bufferedAmount == 0 else { return false }
        return dc.sendData(RTCDataBuffer(data: data, isBinary: true))
    }

    @discardableResult
    func sendReliableMove(_ data: Data) -> Bool {
        guard let dc = state.withLockUnchecked({ $0.inputChannel }), dc.readyState == .open else { return false }
        return dc.sendData(RTCDataBuffer(data: data, isBinary: true))
    }

    func close() {
        let snapshot = state.withLockUnchecked { s -> (Task<Void, Never>?, [CheckedContinuation<Void, Never>], RTCDataChannel?, RTCDataChannel?, RTCPeerConnection?) in
            let task = s.statsTask
            s.statsTask = nil
            s.gatheringComplete = true
            let waiters = s.gatherWaiters
            s.gatherWaiters.removeAll()
            let input = s.inputChannel
            let mouse = s.mouseChannel
            let pc = s.peer
            s.inputChannel = nil
            s.mouseChannel = nil
            s.audioTransceiver = nil
            s.remoteVideoTrack = nil
            s.remoteAudioTrack = nil
            s.peer = nil
            return (task, waiters, input, mouse, pc)
        }
        snapshot.0?.cancel()
        for w in snapshot.1 { w.resume() }
        snapshot.2?.delegate = nil
        snapshot.2?.close()
        snapshot.3?.delegate = nil
        snapshot.3?.close()
        snapshot.4?.close()
    }

    private func startStatsPolling(for pc: RTCPeerConnection) {
        let task = Task { [weak self, weak pc] in
            var lastStatsTime: TimeInterval = 0
            var lastBytesReceived: Int = 0
            var lastFramesDecoded: Int = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, let pc, self.state.withLockUnchecked({ $0.peer === pc }) else { break }
                let report = await pc.statistics()
                guard self.state.withLockUnchecked({ $0.peer === pc }) else { break }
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
                        } else if lastStatsTime > 0 && now > lastStatsTime {
                            stats.fps = max(0, Int((Double(frames - lastFramesDecoded) / (now - lastStatsTime)).rounded()))
                        }
                        if lastStatsTime > 0 && now > lastStatsTime && bytes >= lastBytesReceived {
                            let bits = Double(bytes - lastBytesReceived) * 8.0
                            stats.bitrateKbps = Int((bits / (now - lastStatsTime) / 1000.0).rounded())
                        }
                        lastBytesReceived = bytes
                        lastFramesDecoded = frames
                        lastStatsTime = now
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
        let oldTask = state.withLockUnchecked { s -> Task<Void, Never>? in
            let prev = s.statsTask
            if s.peer === pc {
                s.statsTask = task
                return prev
            }
            return task
        }
        oldTask?.cancel()
    }

    private func finishGathering(for peerConnection: RTCPeerConnection? = nil) {
        let waiters = state.withLockUnchecked { s -> [CheckedContinuation<Void, Never>] in
            if let peerConnection, s.peer !== peerConnection { return [] }
            if s.gatheringComplete { return [] }
            s.gatheringComplete = true
            let w = s.gatherWaiters
            s.gatherWaiters.removeAll()
            return w
        }
        for w in waiters { w.resume() }
    }

    private func waitForGathering(for pc: RTCPeerConnection, timeoutSeconds: Double) async {
        let alreadyDone = state.withLockUnchecked { $0.peer !== pc || $0.gatheringComplete }
        if alreadyDone || pc.iceGatheringState == .complete { return }
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await withCheckedContinuation { continuation in
                    let done = self.state.withLockUnchecked { s -> Bool in
                        if s.peer !== pc || s.gatheringComplete { return true }
                        s.gatherWaiters.append(continuation)
                        return false
                    }
                    if done { continuation.resume() }
                }
            }
            group.addTask {
                try? await Task.sleep(for: .milliseconds(Int(timeoutSeconds * 1000)))
                self.finishGathering(for: pc)
            }
            await group.next()
            group.cancelAll()
        }
    }

    // MARK: - RTCPeerConnectionDelegate

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCPeerConnectionState) {
        guard state.withLockUnchecked({ $0.peer === peerConnection }) else { return }
        DispatchQueue.main.async { [weak self, weak peerConnection] in
            guard let self, let peerConnection, self.state.withLockUnchecked({ $0.peer === peerConnection }) else { return }
            self.onConnectionStateChange?(newState)
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {
        if newState == .complete {
            finishGathering(for: peerConnection)
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd rtpReceiver: RTCRtpReceiver, streams mediaStreams: [RTCMediaStream]) {
        if let videoTrack = rtpReceiver.track as? RTCVideoTrack {
            let isCurrent = state.withLockUnchecked { s -> Bool in
                guard s.peer === peerConnection else { return false }
                s.remoteVideoTrack = videoTrack
                return true
            }
            guard isCurrent else { return }
            DispatchQueue.main.async { [weak self, weak peerConnection] in
                guard let self, let peerConnection, self.state.withLockUnchecked({ $0.peer === peerConnection }) else { return }
                self.onRemoteVideoTrack?(videoTrack)
            }
        } else if let audioTrack = rtpReceiver.track as? RTCAudioTrack {
            let muted = state.withLockUnchecked { s -> Bool? in
                guard s.peer === peerConnection else { return nil }
                s.remoteAudioTrack = audioTrack
                return s.audioMuted
            }
            if let muted {
                audioTrack.isEnabled = !muted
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
        guard state.withLockUnchecked({ $0.inputChannel === dataChannel }), dataChannel.readyState == .open else { return }
        DispatchQueue.main.async { [weak self, weak dataChannel] in
            guard let self, let dataChannel, self.state.withLockUnchecked({ $0.inputChannel === dataChannel }) else { return }
            self.onDataChannelOpen?()
        }
    }

    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        guard state.withLockUnchecked({ $0.inputChannel === dataChannel || $0.mouseChannel === dataChannel }),
              !buffer.isBinary,
              let text = String(data: buffer.data, encoding: .utf8) else { return }
        DispatchQueue.main.async { [weak self, weak dataChannel] in
            guard let self, let dataChannel,
                  self.state.withLockUnchecked({ $0.inputChannel === dataChannel || $0.mouseChannel === dataChannel }) else { return }
            self.onDataChannelMessage?(text)
        }
    }
}
