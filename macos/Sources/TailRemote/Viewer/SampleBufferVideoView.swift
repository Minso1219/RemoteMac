import AppKit
import AVFoundation
import CoreMedia
import CoreVideo
import WebRTC

final class SampleBufferVideoView: NSView, RTCVideoRenderer {
    // Update layer geometry on the main actor and serialize media operations on renderQueue.
    nonisolated(unsafe) let displayLayer = AVSampleBufferDisplayLayer()

    private struct FormatDescriptionCache {
        let width: Int
        let height: Int
        let pixelFormat: OSType
        let primaries: String?
        let transfer: String?
        let matrix: String?
        let formatDescription: CMVideoFormatDescription
    }

    private let renderQueue = DispatchQueue(label: "TailRemote.videoDisplay", qos: .userInteractive)
    // The pool, format cache, and submitted rotation are confined to renderQueue.
    private nonisolated(unsafe) var pixelBufferPool: CVPixelBufferPool?
    private nonisolated(unsafe) var poolSize: CGSize = .zero
    private nonisolated(unsafe) var formatCache: FormatDescriptionCache?
    private nonisolated(unsafe) var submittedRotation: RTCVideoRotation = ._0
    private var rotation: RTCVideoRotation = ._0

    var onDecodeRecoveryNeeded: (() -> Void)?

    private let workspaceNotifications = NSWorkspace.shared.notificationCenter
    private var wakeObserver: NSObjectProtocol?
    private var decodeFailureObservers: [NSObjectProtocol] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = NSColor.black.cgColor
        layer?.addSublayer(displayLayer)

        wakeObserver = workspaceNotifications.addObserver(
            forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            self?.scheduleFlush()
            DispatchQueue.main.async { [weak self] in
                self?.onDecodeRecoveryNeeded?()
            }
        }
        observeDecodeFailure(.AVSampleBufferDisplayLayerFailedToDecode, object: displayLayer)
        if #available(macOS 14.0, *) {
            observeDecodeFailure(AVSampleBufferVideoRenderer.didFailToDecodeNotification, object: displayLayer.sampleBufferRenderer)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let wakeObserver {
            workspaceNotifications.removeObserver(wakeObserver)
        }
        for observer in decodeFailureObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    override func layout() {
        super.layout()
        layoutDisplayLayer()
    }

    private func layoutDisplayLayer() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let swapsAxes = rotation == ._90 || rotation == ._270
        displayLayer.bounds = CGRect(
            origin: .zero,
            size: swapsAxes ? CGSize(width: bounds.height, height: bounds.width) : bounds.size
        )
        displayLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        CATransaction.commit()
    }

    private func applyRotation(_ rotation: RTCVideoRotation) {
        self.rotation = rotation
        let angle: CGFloat
        switch rotation {
        case ._0: angle = 0
        case ._90: angle = -.pi / 2
        case ._180: angle = -.pi
        case ._270: angle = .pi / 2
        @unknown default: angle = 0
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.setAffineTransform(CGAffineTransform(rotationAngle: angle))
        layoutDisplayLayer()
        CATransaction.commit()
    }

    func clear() {
        scheduleFlush(removeImage: true)
    }

    nonisolated func setSize(_ size: CGSize) {}

    nonisolated func renderFrame(_ frame: RTCVideoFrame?) {
        guard let frame else { return }
        // Keep frame preparation synchronous so the render queue cannot accumulate stale frames.
        renderQueue.sync {
            guard let pixelBuffer = makePixelBuffer(from: frame),
                  let sampleBuffer = Self.makeSampleBuffer(from: pixelBuffer, timestampNs: frame.timeStampNs, cache: &formatCache) else { return }

            let rotation = frame.rotation
            if submittedRotation != rotation {
                submittedRotation = rotation
                DispatchQueue.main.async { [weak self] in
                    self?.applyRotation(rotation)
                }
            }

            if #available(macOS 14.0, *) {
                let renderer = displayLayer.sampleBufferRenderer
                if renderer.status == .failed || !renderer.isReadyForMoreMediaData {
                    renderer.flush()
                }
                renderer.enqueue(sampleBuffer)
            } else {
                if displayLayer.status == .failed || !displayLayer.isReadyForMoreMediaData {
                    displayLayer.flush()
                }
                displayLayer.enqueue(sampleBuffer)
            }
        }
    }

    private func observeDecodeFailure(_ name: Notification.Name, object: AnyObject) {
        let observer = NotificationCenter.default.addObserver(forName: name, object: object, queue: nil) { [weak self] _ in
            self?.scheduleFlush()
            DispatchQueue.main.async { [weak self] in
                self?.onDecodeRecoveryNeeded?()
            }
        }
        decodeFailureObservers.append(observer)
    }

    private nonisolated func scheduleFlush(removeImage: Bool = false) {
        renderQueue.async { [weak self] in
            guard let self else { return }
            if removeImage {
                formatCache = nil
            }
            if #available(macOS 14.0, *) {
                let renderer = displayLayer.sampleBufferRenderer
                if removeImage {
                    renderer.flush(removingDisplayedImage: true, completionHandler: nil)
                } else {
                    renderer.flush()
                }
            } else if removeImage {
                displayLayer.flushAndRemoveImage()
            } else {
                displayLayer.flush()
            }
        }
    }

    nonisolated func pixelBuffer(from frame: RTCVideoFrame) -> CVPixelBuffer? {
        renderQueue.sync { makePixelBuffer(from: frame) }
    }

    private nonisolated func makePixelBuffer(from frame: RTCVideoFrame) -> CVPixelBuffer? {
        if let buffer = frame.buffer as? RTCCVPixelBuffer {
            return buffer.pixelBuffer
        }

        let i420 = frame.buffer.toI420()
        let size = CGSize(width: Int(i420.width), height: Int(i420.height))
        if pixelBufferPool == nil || poolSize != size {
            let attributes: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8Planar,
                kCVPixelBufferWidthKey: Int(size.width),
                kCVPixelBufferHeightKey: Int(size.height),
                kCVPixelBufferIOSurfacePropertiesKey: [:]
            ]
            var pool: CVPixelBufferPool?
            guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool) == kCVReturnSuccess else {
                return nil
            }
            pixelBufferPool = pool
            poolSize = size
        }

        var output: CVPixelBuffer?
        guard let pixelBufferPool,
              CVPixelBufferPoolCreatePixelBuffer(nil, pixelBufferPool, &output) == kCVReturnSuccess,
              let output,
              CVPixelBufferLockBaseAddress(output, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(output, []) }

        let planes = [(i420.dataY, i420.strideY), (i420.dataU, i420.strideU), (i420.dataV, i420.strideV)]
        for (plane, (source, sourceStride)) in planes.enumerated() {
            guard let destination = CVPixelBufferGetBaseAddressOfPlane(output, plane) else { return nil }
            let destinationStride = CVPixelBufferGetBytesPerRowOfPlane(output, plane)
            let width = CVPixelBufferGetWidthOfPlane(output, plane)
            let height = CVPixelBufferGetHeightOfPlane(output, plane)
            for row in 0..<height {
                destination.advanced(by: row * destinationStride)
                    .copyMemory(from: source.advanced(by: row * Int(sourceStride)), byteCount: width)
            }
        }

        CVBufferSetAttachment(output, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(output, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
        CVBufferSetAttachment(output, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        return output
    }

    nonisolated static func makeSampleBuffer(from pixelBuffer: CVPixelBuffer, timestampNs: Int64) -> CMSampleBuffer? {
        var cache: FormatDescriptionCache?
        return makeSampleBuffer(from: pixelBuffer, timestampNs: timestampNs, cache: &cache)
    }

    private nonisolated static func makeSampleBuffer(
        from pixelBuffer: CVPixelBuffer,
        timestampNs: Int64,
        cache: inout FormatDescriptionCache?
    ) -> CMSampleBuffer? {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let primaries = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferColorPrimariesKey, nil) as? String
        let transfer = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey, nil) as? String
        let matrix = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, nil) as? String

        let format: CMVideoFormatDescription
        if let existing = cache,
           existing.width == width,
           existing.height == height,
           existing.pixelFormat == pixelFormat,
           existing.primaries == primaries,
           existing.transfer == transfer,
           existing.matrix == matrix {
            format = existing.formatDescription
        } else {
            var created: CMVideoFormatDescription?
            guard CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: nil, imageBuffer: pixelBuffer, formatDescriptionOut: &created
            ) == noErr, let created else { return nil }
            format = created
            cache = FormatDescriptionCache(
                width: width,
                height: height,
                pixelFormat: pixelFormat,
                primaries: primaries,
                transfer: transfer,
                matrix: matrix,
                formatDescription: created
            )
        }

        let pts = timestampNs > 0 ? CMTime(value: timestampNs, timescale: 1_000_000_000) : .zero
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: nil, imageBuffer: pixelBuffer, formatDescription: format,
            sampleTiming: &timing, sampleBufferOut: &sampleBuffer
        ) == noErr, let sampleBuffer,
            let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true),
            let entry = CFArrayGetValueAtIndex(attachments, 0) else { return nil }

        let dictionary = Unmanaged<CFMutableDictionary>.fromOpaque(entry).takeUnretainedValue()
        CFDictionarySetValue(
            dictionary,
            Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
            Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
        )
        return sampleBuffer
    }
}
