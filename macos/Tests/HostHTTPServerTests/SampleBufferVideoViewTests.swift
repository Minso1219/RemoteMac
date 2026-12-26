import CoreMedia
import CoreVideo
import VideoToolbox
import WebRTC
import XCTest
import os
@testable import TailRemote

final class SampleBufferVideoViewTests: XCTestCase {
    @MainActor
    func testSampleBufferPreservesVideoAndFullRangeColorMetadata() async throws {
        let view = SampleBufferVideoView(frame: .zero)
        for format in [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange] {
            let pixelBuffer = try makePixelBuffer(width: 16, height: 16, format: format)
            for (key, value) in colorAttachments(primaries: kCVImageBufferColorPrimaries_P3_D65) {
                CVBufferSetAttachment(pixelBuffer, key, value, .shouldPropagate)
            }
            let frame = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: pixelBuffer), rotation: ._0, timeStampNs: 123)
            let extracted = try XCTUnwrap(view.pixelBuffer(from: frame))
            XCTAssertTrue(extracted === pixelBuffer)

            let sample = try XCTUnwrap(SampleBufferVideoView.makeSampleBuffer(from: extracted, timestampNs: frame.timeStampNs))
            XCTAssertTrue(CMSampleBufferGetImageBuffer(sample) === pixelBuffer)
            let description = try XCTUnwrap(CMSampleBufferGetFormatDescription(sample))
            XCTAssertEqual(CMFormatDescriptionGetMediaSubType(description), format)
            XCTAssertEqual(CMSampleBufferGetPresentationTimeStamp(sample), CMTime(value: 123, timescale: 1_000_000_000))
            assertColor(pixelBuffer, primaries: kCVImageBufferColorPrimaries_P3_D65)
            assertSampleColor(sample, primaries: kCVImageBufferColorPrimaries_P3_D65)
            assertDisplayImmediately(sample)
        }
    }

    @MainActor
    func testI420FallbackCopiesStridedPlanesAndSetsColorMetadata() async throws {
        let view = SampleBufferVideoView(frame: .zero)
        let i420 = RTCMutableI420Buffer(width: 6, height: 4, strideY: 10, strideU: 7, strideV: 8)
        let planes = [
            (i420.mutableDataY, Int(i420.strideY), 6, 4, 20),
            (i420.mutableDataU, Int(i420.strideU), 3, 2, 80),
            (i420.mutableDataV, Int(i420.strideV), 3, 2, 160)
        ]
        for (data, stride, width, height, base) in planes {
            for row in 0..<height {
                for column in 0..<width {
                    data[row * stride + column] = UInt8(base + row * width + column)
                }
            }
        }
        let frame = RTCVideoFrame(buffer: i420, rotation: ._0, timeStampNs: -1)
        let pixelBuffer = try XCTUnwrap(view.pixelBuffer(from: frame))
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(pixelBuffer), kCVPixelFormatType_420YpCbCr8Planar)
        XCTAssertEqual(CVPixelBufferGetWidth(pixelBuffer), 6)
        XCTAssertEqual(CVPixelBufferGetHeight(pixelBuffer), 4)
        XCTAssertEqual(CVPixelBufferGetPlaneCount(pixelBuffer), 3)

        XCTAssertEqual(CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        for (plane, (_, _, width, height, base)) in planes.enumerated() {
            let address = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, plane))
                .assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, plane)
            for row in 0..<height {
                for column in 0..<width {
                    XCTAssertEqual(address[row * stride + column], UInt8(base + row * width + column))
                }
            }
        }

        assertColor(pixelBuffer, primaries: kCVImageBufferColorPrimaries_ITU_R_709_2)
        let sample = try XCTUnwrap(SampleBufferVideoView.makeSampleBuffer(from: pixelBuffer, timestampNs: frame.timeStampNs))
        let description = try XCTUnwrap(CMSampleBufferGetFormatDescription(sample))
        let dimensions = CMVideoFormatDescriptionGetDimensions(description)
        XCTAssertEqual(dimensions.width, 6)
        XCTAssertEqual(dimensions.height, 4)
        XCTAssertEqual(CMSampleBufferGetPresentationTimeStamp(sample), .zero)
        assertSampleColor(sample, primaries: kCVImageBufferColorPrimaries_ITU_R_709_2)
        assertDisplayImmediately(sample)
    }

    func testNativeHEVCDecoderPreservesColorMetadataInVideoRange() throws {
        let input = try makePixelBuffer(width: 128, height: 128, format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        for (key, value) in colorAttachments(primaries: kCVImageBufferColorPrimaries_P3_D65) {
            CVBufferSetAttachment(input, key, value, .shouldPropagate)
        }
        XCTAssertEqual(CVPixelBufferLockBaseAddress(input, []), kCVReturnSuccess)
        for plane in 0..<2 {
            let count = CVPixelBufferGetBytesPerRowOfPlane(input, plane) * CVPixelBufferGetHeightOfPlane(input, plane)
            CVPixelBufferGetBaseAddressOfPlane(input, plane)?.initializeMemory(as: UInt8.self, repeating: 128, count: count)
        }
        CVPixelBufferUnlockBaseAddress(input, [])

        let encoded = RTCEncodedImage()
        encoded.buffer = try annexB(from: encodeHEVCKeyframe(input))
        encoded.timeStamp = 90_000

        let decoder = NativeVideoToolboxHEVCDecoder()
        defer { _ = decoder.release() }
        XCTAssertEqual(decoder.startDecode(withNumberOfCores: 1), 0)
        let decoded = expectation(description: "Decoded HEVC keyframe")
        decoder.setCallback { frame in
            guard let buffer = frame.buffer as? RTCCVPixelBuffer else {
                XCTFail("Expected an RTCCVPixelBuffer from VideoToolbox")
                decoded.fulfill()
                return
            }
            XCTAssertEqual(CVPixelBufferGetPixelFormatType(buffer.pixelBuffer), kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
            self.assertColor(buffer.pixelBuffer, primaries: kCVImageBufferColorPrimaries_P3_D65)
            decoded.fulfill()
        }
        XCTAssertEqual(decoder.decode(encoded, missingFrames: false, codecSpecificInfo: nil, renderTimeMs: 0), 0)
        wait(for: [decoded], timeout: 5)
    }

    func testNativeHEVCDecoderRequestsKeyframeWithoutParameterSets() {
        let decoder = NativeVideoToolboxHEVCDecoder()
        defer { _ = decoder.release() }
        let encoded = RTCEncodedImage()
        // Annex-B start code + HEVC TRAIL_R (NAL type 1) payload without VPS/SPS/PPS
        encoded.buffer = Data([0x00, 0x00, 0x00, 0x01, 0x02, 0x01, 0xAA, 0xBB])
        encoded.timeStamp = 90_000
        XCTAssertEqual(decoder.decode(encoded, missingFrames: false, codecSpecificInfo: nil, renderTimeMs: 0), -1)
    }

    private func makePixelBuffer(width: Int, height: Int, format: OSType) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, width, height, format, nil, &buffer), kCVReturnSuccess)
        return try XCTUnwrap(buffer)
    }

    private func colorAttachments(primaries: CFString) -> [(CFString, CFString)] {
        [
            (kCVImageBufferColorPrimariesKey, primaries),
            (kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB),
            (kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        ]
    }

    private func assertColor(_ buffer: CVPixelBuffer, primaries: CFString, file: StaticString = #filePath, line: UInt = #line) {
        for (key, value) in colorAttachments(primaries: primaries) {
            XCTAssertEqual(CVBufferCopyAttachment(buffer, key, nil) as? String, value as String, key as String, file: file, line: line)
        }
    }

    private func assertSampleColor(_ sample: CMSampleBuffer, primaries: CFString, file: StaticString = #filePath, line: UInt = #line) {
        let format = CMSampleBufferGetFormatDescription(sample)
        for (key, value) in colorAttachments(primaries: primaries) {
            let actual = format.flatMap { CMFormatDescriptionGetExtension($0, extensionKey: key) } as? String
            XCTAssertEqual(actual, value as String, key as String, file: file, line: line)
        }
    }

    private func assertDisplayImmediately(_ sample: CMSampleBuffer, file: StaticString = #filePath, line: UInt = #line) {
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[String: Any]]
        XCTAssertEqual(attachments?.first?[kCMSampleAttachmentKey_DisplayImmediately as String] as? Bool, true, file: file, line: line)
    }

    private func encodeHEVCKeyframe(_ input: CVPixelBuffer) throws -> CMSampleBuffer {
        var session: VTCompressionSession?
        XCTAssertEqual(VTCompressionSessionCreate(
            allocator: nil, width: Int32(CVPixelBufferGetWidth(input)), height: Int32(CVPixelBufferGetHeight(input)),
            codecType: kCMVideoCodecType_HEVC, encoderSpecification: nil, imageBufferAttributes: nil,
            compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &session
        ), noErr)
        let encoder = try XCTUnwrap(session)
        defer { VTCompressionSessionInvalidate(encoder) }

        let properties: [(CFString, CFTypeRef)] = [
            (kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse),
            (kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_HEVC_Main_AutoLevel),
            (kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_P3_D65),
            (kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_sRGB),
            (kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        ]
        for (key, value) in properties {
            XCTAssertEqual(VTSessionSetProperty(encoder, key: key, value: value), noErr, key as String)
        }

        let output = OSAllocatedUnfairLock<CMSampleBuffer?>(uncheckedState: nil)
        let frameProperties = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
        XCTAssertEqual(VTCompressionSessionEncodeFrame(
            encoder, imageBuffer: input, presentationTimeStamp: .zero, duration: CMTime(value: 1, timescale: 30),
            frameProperties: frameProperties, infoFlagsOut: nil
        ) { status, _, sample in
            XCTAssertEqual(status, noErr)
            output.withLockUnchecked { $0 = sample }
        }, noErr)
        XCTAssertEqual(VTCompressionSessionCompleteFrames(encoder, untilPresentationTimeStamp: .invalid), noErr)
        return try output.withLockUnchecked { try XCTUnwrap($0) }
    }

    private func annexB(from sample: CMSampleBuffer) throws -> Data {
        let format = try XCTUnwrap(CMSampleBufferGetFormatDescription(sample))
        var parameterCount = 0
        var headerLength: Int32 = 0
        XCTAssertEqual(CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
            format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
            parameterSetCountOut: &parameterCount, nalUnitHeaderLengthOut: &headerLength
        ), noErr)
        let startCode: [UInt8] = [0, 0, 0, 1]
        var output = Data()
        for index in 0..<parameterCount {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            XCTAssertEqual(CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                format, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size,
                parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
            ), noErr)
            output.append(contentsOf: startCode)
            output.append(try XCTUnwrap(pointer), count: size)
        }

        let block = try XCTUnwrap(CMSampleBufferGetDataBuffer(sample))
        var bytes = Data(count: CMBlockBufferGetDataLength(block))
        let copyStatus = bytes.withUnsafeMutableBytes { storage in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: storage.count, destination: storage.baseAddress!)
        }
        XCTAssertEqual(copyStatus, noErr)
        let prefixSize = Int(headerLength)
        var offset = 0
        while prefixSize > 0 && offset + prefixSize <= bytes.count {
            let length = bytes[offset..<(offset + prefixSize)].reduce(0) { ($0 << 8) | Int($1) }
            offset += prefixSize
            let end = offset + length
            guard end <= bytes.count else { break }
            output.append(contentsOf: startCode)
            output.append(contentsOf: bytes[offset..<end])
            offset = end
        }
        XCTAssertEqual(offset, bytes.count)
        return output
    }
}
