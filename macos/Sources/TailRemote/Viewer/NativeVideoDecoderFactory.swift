import CoreMedia
import CoreVideo
import Foundation
import os
import VideoToolbox
import WebRTC

/// Native Apple Silicon VideoToolbox HEVC (H.265) decoder that outputs IOSurface-backed CVPixelBuffers
/// for display with zero CPU copy.
final class NativeVideoToolboxHEVCDecoder: NSObject, RTCVideoDecoder {
    private var callback: RTCVideoDecoderCallback?
    private var formatDescription: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var vps: Data?
    private var sps: Data?
    private var pps: Data?
    private let needsSessionReset = OSAllocatedUnfairLock(initialState: false)

    deinit {
        invalidateSession(waitForAsyncFrames: false)
    }

    func setCallback(_ callback: @escaping RTCVideoDecoderCallback) {
        self.callback = callback
    }

    func startDecode(withNumberOfCores numberOfCores: Int32) -> Int {
        0
    }

    func release() -> Int {
        invalidateSession(waitForAsyncFrames: true)
        vps = nil
        sps = nil
        pps = nil
        callback = nil
        return 0
    }

    func implementationName() -> String {
        "VideoToolbox HEVC Decoder"
    }

    private func invalidateSession(waitForAsyncFrames: Bool) {
        if let session {
            if waitForAsyncFrames {
                VTDecompressionSessionWaitForAsynchronousFrames(session)
            }
            VTDecompressionSessionInvalidate(session)
        }
        session = nil
        formatDescription = nil
        needsSessionReset.withLock { $0 = false }
    }

    func decode(
        _ encodedImage: RTCEncodedImage,
        missingFrames: Bool,
        codecSpecificInfo info: RTCCodecSpecificInfo?,
        renderTimeMs: Int64
    ) -> Int {
        let buffer = encodedImage.buffer
        var paramSetsChanged = false
        var vclRanges: [Range<Int>] = []
        buffer.withUnsafeBytes { raw in
            let ranges = Self.splitAnnexBRanges(raw)
            guard !ranges.isEmpty else { return }
            vclRanges.reserveCapacity(ranges.count)
            for range in ranges {
                guard !range.isEmpty else { continue }
                let nalType = (raw[range.lowerBound] >> 1) & 0x3F
                switch nalType {
                case 32: // VPS
                    if !Self.bytesEqual(vps, raw, range: range) {
                        vps = Data(bytes: raw.baseAddress!.advanced(by: range.lowerBound), count: range.count)
                        paramSetsChanged = true
                    }
                case 33: // SPS
                    if !Self.bytesEqual(sps, raw, range: range) {
                        sps = Data(bytes: raw.baseAddress!.advanced(by: range.lowerBound), count: range.count)
                        paramSetsChanged = true
                    }
                case 34: // PPS
                    if !Self.bytesEqual(pps, raw, range: range) {
                        pps = Data(bytes: raw.baseAddress!.advanced(by: range.lowerBound), count: range.count)
                        paramSetsChanged = true
                    }
                case 39, 40: // SEI
                    continue
                default:
                    vclRanges.append(range)
                }
            }
        }

        if needsSessionReset.withLock({ let flag = $0; $0 = false; return flag }) {
            invalidateSession(waitForAsyncFrames: false)
        }

        if paramSetsChanged || session == nil {
            guard let vps, let sps, let pps else { return -1 }
            if !configureSession(vps: vps, sps: sps, pps: pps) {
                return -1
            }
        }

        guard !vclRanges.isEmpty else { return 0 }
        guard let sampleBuffer = makeSampleBuffer(from: buffer, vclRanges: vclRanges, timeStamp: encodedImage.timeStamp) else {
            return -1
        }

        let rtpTimestamp = Int32(bitPattern: encodedImage.timeStamp)
        let timestampNs = Int64(encodedImage.timeStamp) * 1_000_000 / 90
        let status = submitDecode(
            sampleBuffer: sampleBuffer,
            rtpTimestamp: rtpTimestamp,
            timestampNs: timestampNs,
            flags: [._EnableAsynchronousDecompression]
        )
        if status == kVTInvalidSessionErr || status == kVTVideoDecoderMalfunctionErr {
            invalidateSession(waitForAsyncFrames: false)
            guard let vps, let sps, let pps, configureSession(vps: vps, sps: sps, pps: pps) else {
                return -1
            }
            let retryStatus = submitDecode(
                sampleBuffer: sampleBuffer,
                rtpTimestamp: rtpTimestamp,
                timestampNs: timestampNs,
                flags: []
            )
            return retryStatus == noErr ? 0 : -1
        }
        return status == noErr ? 0 : -1
    }

    private func makeSampleBuffer(from buffer: Data, vclRanges: [Range<Int>], timeStamp: UInt32) -> CMSampleBuffer? {
        guard let formatDescription else { return nil }
        let totalLen = vclRanges.reduce(0) { $0 + 4 + $1.count }
        guard totalLen > 0 else { return nil }

        var blockBuffer: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: totalLen,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: totalLen,
            flags: 0,
            blockBufferOut: &blockBuffer
        ) == kCMBlockBufferNoErr, let blockBuffer else { return nil }

        let copyStatus: OSStatus = buffer.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return -1 }
            var destOffset = 0
            for range in vclRanges {
                var lenBE = UInt32(range.count).bigEndian
                let lenStatus = withUnsafeBytes(of: &lenBE) { lenBytes in
                    CMBlockBufferReplaceDataBytes(
                        with: lenBytes.baseAddress!,
                        blockBuffer: blockBuffer,
                        offsetIntoDestination: destOffset,
                        dataLength: 4
                    )
                }
                guard lenStatus == kCMBlockBufferNoErr else { return lenStatus }
                destOffset += 4
                let nalStatus = CMBlockBufferReplaceDataBytes(
                    with: base.advanced(by: range.lowerBound),
                    blockBuffer: blockBuffer,
                    offsetIntoDestination: destOffset,
                    dataLength: range.count
                )
                guard nalStatus == kCMBlockBufferNoErr else { return nalStatus }
                destOffset += range.count
            }
            return kCMBlockBufferNoErr
        }
        guard copyStatus == kCMBlockBufferNoErr else { return nil }

        var sampleBuffer: CMSampleBuffer?
        var sampleSize = totalLen
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: Int64(timeStamp), timescale: 90_000),
            decodeTimeStamp: .invalid
        )
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        ) == noErr else { return nil }
        return sampleBuffer
    }

    private func submitDecode(
        sampleBuffer: CMSampleBuffer,
        rtpTimestamp: Int32,
        timestampNs: Int64,
        flags: VTDecodeFrameFlags
    ) -> OSStatus {
        guard let session else { return kVTInvalidSessionErr }
        let cb = callback
        var flagsOut = VTDecodeInfoFlags()
        return VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            flags: flags,
            infoFlagsOut: &flagsOut
        ) { [weak self] status, _, imageBuffer, _, _ in
            if status == kVTInvalidSessionErr || status == kVTVideoDecoderMalfunctionErr {
                self?.needsSessionReset.withLock { $0 = true }
                return
            }
            guard status == noErr, let imageBuffer, let cb else { return }
            let frame = RTCVideoFrame(
                buffer: RTCCVPixelBuffer(pixelBuffer: imageBuffer),
                rotation: ._0,
                timeStampNs: timestampNs
            )
            frame.timeStamp = rtpTimestamp
            cb(frame)
        }
    }

    private func configureSession(vps: Data, sps: Data, pps: Data) -> Bool {
        if let old = session {
            VTDecompressionSessionInvalidate(old)
            session = nil
        }
        var formatDesc: CMVideoFormatDescription?
        let status: OSStatus = vps.withUnsafeBytes { vPtr in
            sps.withUnsafeBytes { sPtr in
                pps.withUnsafeBytes { pPtr in
                    let pointers: [UnsafePointer<UInt8>] = [
                        vPtr.baseAddress!.assumingMemoryBound(to: UInt8.self),
                        sPtr.baseAddress!.assumingMemoryBound(to: UInt8.self),
                        pPtr.baseAddress!.assumingMemoryBound(to: UInt8.self)
                    ]
                    let sizes: [Int] = [vps.count, sps.count, pps.count]
                    return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: 3,
                        parameterSetPointers: pointers,
                        parameterSetSizes: sizes,
                        nalUnitHeaderLength: 4,
                        extensions: nil,
                        formatDescriptionOut: &formatDesc
                    )
                }
            }
        }
        guard status == noErr, let formatDesc else { return false }
        // AVSampleBufferDisplayLayer renders 420v natively and uses the stream's VUI color
        // metadata for ColorSync conversion without expanding the range in the decoder.
        let destAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey: [:]
        ]
        var newSession: VTDecompressionSession?
        let createStatus = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: formatDesc,
            decoderSpecification: nil,
            imageBufferAttributes: destAttrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &newSession
        )
        guard createStatus == noErr, let newSession else { return false }
        _ = VTSessionSetProperty(newSession, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        self.formatDescription = formatDesc
        self.session = newSession
        return true
    }

    private static func bytesEqual(_ existing: Data?, _ raw: UnsafeRawBufferPointer, range: Range<Int>) -> Bool {
        guard let existing, existing.count == range.count, let base = raw.baseAddress else { return false }
        return existing.withUnsafeBytes { lhs in
            guard let lhsBase = lhs.baseAddress else { return false }
            return memcmp(lhsBase, base.advanced(by: range.lowerBound), range.count) == 0
        }
    }

    static func splitAnnexBRanges(_ bytes: UnsafeRawBufferPointer) -> [Range<Int>] {
        let n = bytes.count
        var starts: [(offset: Int, prefixLen: Int)] = []
        var i = 0
        while i + 2 < n {
            if bytes[i] == 0 && bytes[i + 1] == 0 {
                if bytes[i + 2] == 1 {
                    starts.append((i, 3))
                    i += 3
                    continue
                } else if i + 3 < n && bytes[i + 2] == 0 && bytes[i + 3] == 1 {
                    starts.append((i, 4))
                    i += 4
                    continue
                }
            }
            i += 1
        }
        guard !starts.isEmpty else { return [] }
        var ranges: [Range<Int>] = []
        ranges.reserveCapacity(starts.count)
        for idx in 0..<starts.count {
            let start = starts[idx].offset + starts[idx].prefixLen
            let end = idx + 1 < starts.count ? starts[idx + 1].offset : n
            if end > start {
                ranges.append(start..<end)
            }
        }
        return ranges
    }
}

final class NativeVideoDecoderFactory: NSObject, RTCVideoDecoderFactory {
    private let base = RTCDefaultVideoDecoderFactory()

    func createDecoder(_ info: RTCVideoCodecInfo) -> RTCVideoDecoder? {
        let name = info.name.uppercased()
        if name == "H265" || name == "HEVC" {
            return NativeVideoToolboxHEVCDecoder()
        }
        return base.createDecoder(info)
    }

    func supportedCodecs() -> [RTCVideoCodecInfo] {
        var codecs = base.supportedCodecs()
        let hevc = RTCVideoCodecInfo(name: "H265", parameters: [
            "profile-id": "1",
            "level-id": "180",
            "tier-flag": "0",
            "tx-mode": "SRST"
        ])
        if !codecs.contains(where: { $0.name.uppercased() == "H265" || $0.name.uppercased() == "HEVC" }) {
            codecs.insert(hevc, at: 0)
        }
        let highProfile = RTCVideoCodecInfo(name: "H264", parameters: [
            "profile-level-id": "640034",
            "packetization-mode": "1",
            "level-asymmetry-allowed": "1"
        ])
        if !codecs.contains(where: {
            $0.name.uppercased() == "H264" &&
            $0.parameters["profile-level-id"]?.lowercased() == "640034" &&
            $0.parameters["packetization-mode"] == "1"
        }) {
            codecs.insert(highProfile, at: min(1, codecs.count))
        }
        return codecs
    }
}
