import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox
import WebRTC

/// Native Apple Silicon VideoToolbox HEVC (H.265) decoder that outputs Metal-compatible CVPixelBuffers
/// directly into RTCMTLNSVideoView with zero CPU copy.
final class NativeVideoToolboxHEVCDecoder: NSObject, RTCVideoDecoder {
    private var callback: RTCVideoDecoderCallback?
    private var formatDescription: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var vps: Data?
    private var sps: Data?
    private var pps: Data?

    func setCallback(_ callback: @escaping RTCVideoDecoderCallback) {
        self.callback = callback
    }

    func startDecode(withNumberOfCores numberOfCores: Int32) -> Int {
        0
    }

    func release() -> Int {
        if let session {
            VTDecompressionSessionWaitForAsynchronousFrames(session)
            VTDecompressionSessionInvalidate(session)
        }
        session = nil
        formatDescription = nil
        vps = nil
        sps = nil
        pps = nil
        return 0
    }

    func implementationName() -> String {
        "VideoToolbox HEVC Decoder"
    }

    func decode(
        _ encodedImage: RTCEncodedImage,
        missingFrames: Bool,
        codecSpecificInfo info: RTCCodecSpecificInfo?,
        renderTimeMs: Int64
    ) -> Int {
        let nalUnits = Self.splitAnnexB(encodedImage.buffer)
        guard !nalUnits.isEmpty else { return 0 }

        var paramSetsChanged = false
        var vclUnits: [Data] = []
        for nal in nalUnits {
            guard !nal.isEmpty else { continue }
            let nalType = (nal[0] >> 1) & 0x3F
            switch nalType {
            case 32: // VPS
                if vps != nal { vps = nal; paramSetsChanged = true }
            case 33: // SPS
                if sps != nal { sps = nal; paramSetsChanged = true }
            case 34: // PPS
                if pps != nal { pps = nal; paramSetsChanged = true }
            case 39, 40: // SEI
                continue
            default:
                vclUnits.append(nal)
            }
        }

        if paramSetsChanged || session == nil {
            guard let vps, let sps, let pps else { return 0 }
            if !configureSession(vps: vps, sps: sps, pps: pps) {
                return -1
            }
        }

        guard let session, let formatDescription, !vclUnits.isEmpty else { return 0 }

        var hvcc = Data()
        for nal in vclUnits {
            var lenBE = UInt32(nal.count).bigEndian
            withUnsafeBytes(of: &lenBE) { hvcc.append(contentsOf: $0) }
            hvcc.append(nal)
        }

        var blockBuffer: CMBlockBuffer?
        let totalLen = hvcc.count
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
        ) == kCMBlockBufferNoErr, let blockBuffer else { return -1 }

        let copyStatus = hvcc.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(
                with: raw.baseAddress!,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: totalLen
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return -1 }

        var sampleBuffer: CMSampleBuffer?
        var sampleSize = totalLen
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: Int64(encodedImage.timeStamp), timescale: 90_000),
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
        ) == noErr, let sampleBuffer else { return -1 }

        let rtpTimestamp = Int32(bitPattern: encodedImage.timeStamp)
        let timestampNs = Int64(encodedImage.timeStamp) * 1_000_000 / 90
        let cb = callback
        var flagsOut = VTDecodeInfoFlags()
        let status = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            flags: [],
            infoFlagsOut: &flagsOut
        ) { status, _, imageBuffer, _, _ in
            guard status == noErr, let imageBuffer, let cb else { return }
            let frame = RTCVideoFrame(
                buffer: RTCCVPixelBuffer(pixelBuffer: imageBuffer),
                rotation: ._0,
                timeStampNs: timestampNs
            )
            frame.timeStamp = rtpTimestamp
            cb(frame)
        }
        return status == noErr ? 0 : -1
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
        // WebRTC's RTCMTLNV12Renderer expects full-range NV12 (420f), matching RTCVideoDecoderH264.
        // Requesting FullRange here lets VideoToolbox expand video-range (16..235) to 0..255 in hardware.
        let destAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            kCVPixelBufferMetalCompatibilityKey: true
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

    private static func splitAnnexB(_ data: Data) -> [Data] {
        let bytes = [UInt8](data)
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
        var units: [Data] = []
        for idx in 0..<starts.count {
            let start = starts[idx].offset + starts[idx].prefixLen
            let end = idx + 1 < starts.count ? starts[idx + 1].offset : n
            if end > start {
                units.append(Data(bytes[start..<end]))
            }
        }
        return units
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
