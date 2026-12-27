import AVFoundation
import CoreImage
import CoreMedia
import Foundation
import UIKit
import VideoToolbox

enum H264EncoderError: LocalizedError {
    case noVideoTrack
    case readerFailed(String)
    case sessionCreationFailed(OSStatus)
    case pixelBufferCreationFailed
    case noPacketsProduced

    var errorDescription: String? {
        switch self {
        case .noVideoTrack:
            return "No video track found in this file."
        case .readerFailed(let msg):
            return "Could not read video: \(msg)"
        case .sessionCreationFailed(let status):
            return "VideoToolbox encoder failed to start (code \(status))."
        case .pixelBufferCreationFailed:
            return "Failed to allocate video frame buffer."
        case .noPacketsProduced:
            return "Encoder produced no H.264 packets."
        }
    }
}

/// Encodes videos and still images into Constrained Baseline H.264 packets with ZERO B-frames
/// and a single leading keyframe — matching SuperMosh's preprocessing pipeline natively on iOS.
final class H264Encoder {
    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    struct EncodedResult {
        let packets: [EncodedPacket]
        let formatDescription: CMFormatDescription
        let poster: UIImage?
    }

    static func downscaled(_ image: UIImage, maxSide: CGFloat = 1920) -> UIImage {
        let largest = max(image.size.width, image.size.height)
        let s = min(1, maxSide / max(1, largest))
        let size = CGSize(width: max(1, image.size.width * s), height: max(1, image.size.height * s))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }

    static func encodeImage(
        _ image: UIImage,
        width: Int,
        height: Int,
        fps: Int = 30
    ) async throws -> EncodedResult {
        let oriented = downscaled(image, maxSide: CGFloat(max(width, height)))
        guard let cgImage = oriented.cgImage ?? renderCGImage(from: oriented) else {
            throw H264EncoderError.pixelBufferCreationFailed
        }
        let ciImage = CIImage(cgImage: cgImage)
        let buffer = try makeAspectFillPixelBuffer(from: ciImage, width: width, height: height)
        let collector = PacketCollector()
        let session = try makeSession(width: width, height: height, fps: fps, collector: collector)
        defer { VTCompressionSessionInvalidate(session) }

        let duration = CMTime(value: 1, timescale: CMTimeScale(fps))
        // Encode ~30 identical frames (1 I-frame + 29 P-frames) so Glide and Stretch work on photos too.
        for i in 0..<30 {
            let pts = CMTime(value: CMTimeValue(i), timescale: CMTimeScale(fps))
            let props: [CFString: Any]? = i == 0 ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] : nil
            VTCompressionSessionEncodeFrame(
                session,
                imageBuffer: buffer,
                presentationTimeStamp: pts,
                duration: duration,
                frameProperties: props as CFDictionary?,
                sourceFrameRefcon: nil,
                infoFlagsOut: nil
            )
        }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)

        guard let first = collector.packets.first else {
            throw H264EncoderError.noPacketsProduced
        }
        return EncodedResult(
            packets: collector.packets,
            formatDescription: first.formatDescription,
            poster: downscaled(oriented, maxSide: 480)
        )
    }

    static func encodeVideo(
        url: URL,
        width: Int,
        height: Int,
        fps: Int = 30,
        maxFrames: Int = 900,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> EncodedResult {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard let track = tracks.first else {
            throw H264EncoderError.noVideoTrack
        }

        let assetDuration = try await asset.load(.duration)
        let totalSeconds = max(0.033, CMTimeGetSeconds(assetDuration))
        let preferredTransform = try await track.load(.preferredTransform)
        let estimatedTotalFrames = max(1, min(maxFrames, Int(totalSeconds * Double(fps))))

        let reader = try AVAssetReader(asset: asset)
        let outputSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
        let trackOutput = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        trackOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(trackOutput) else {
            throw H264EncoderError.readerFailed("Cannot attach track output.")
        }
        reader.add(trackOutput)

        guard reader.startReading() else {
            throw H264EncoderError.readerFailed(reader.error?.localizedDescription ?? "Unknown reader error")
        }

        let collector = PacketCollector()
        let session = try makeSession(width: width, height: height, fps: fps, collector: collector)
        defer { VTCompressionSessionInvalidate(session) }

        let frameDuration = CMTime(value: 1, timescale: CMTimeScale(fps))
        var frameIndex = 0
        var posterImage: UIImage?

        // Resample source frames cleanly onto a fixed 30fps grid so all clips share the same timebase.
        var lastSampleTime: Double = -1.0
        let targetStep = 1.0 / Double(fps)

        while reader.status == .reading && frameIndex < maxFrames {
            let more = try autoreleasepool { () throws -> Bool in
                guard let sampleBuffer = trackOutput.copyNextSampleBuffer() else { return false }
                guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return true }

                let rawTime = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
                if lastSampleTime >= 0 && rawTime < lastSampleTime + targetStep * 0.7 {
                    return true
                }
                lastSampleTime = rawTime

                let sourceCI = CIImage(cvPixelBuffer: pixelBuffer).transformed(by: preferredTransform)
                let normalizedOrigin = sourceCI.transformed(by: CGAffineTransform(
                    translationX: -sourceCI.extent.origin.x,
                    y: -sourceCI.extent.origin.y
                ))

                if posterImage == nil {
                    if let cg = ciContext.createCGImage(normalizedOrigin, from: normalizedOrigin.extent) {
                        posterImage = downscaled(UIImage(cgImage: cg), maxSide: 480)
                    }
                }

                let targetBuffer = try makeAspectFillPixelBuffer(from: normalizedOrigin, width: width, height: height)
                let pts = CMTime(value: CMTimeValue(frameIndex), timescale: CMTimeScale(fps))
                let props: [CFString: Any]? = frameIndex == 0 ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] : nil

                VTCompressionSessionEncodeFrame(
                    session,
                    imageBuffer: targetBuffer,
                    presentationTimeStamp: pts,
                    duration: frameDuration,
                    frameProperties: props as CFDictionary?,
                    sourceFrameRefcon: nil,
                    infoFlagsOut: nil
                )

                frameIndex += 1
                if frameIndex % 30 == 0 {
                    VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
                }
                if frameIndex % 5 == 0 {
                    let progress = min(0.95, Double(frameIndex) / Double(estimatedTotalFrames))
                    onProgress(progress)
                }
                return true
            }
            if !more { break }
        }

        if reader.status == .failed {
            throw H264EncoderError.readerFailed(reader.error?.localizedDescription ?? "Read failed")
        }

        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        onProgress(1.0)

        guard let first = collector.packets.first else {
            throw H264EncoderError.noPacketsProduced
        }

        return EncodedResult(
            packets: collector.packets,
            formatDescription: first.formatDescription,
            poster: posterImage
        )
    }

    // MARK: - Helpers

    private final class PacketCollector {
        var packets: [EncodedPacket] = []
    }

    private static func makeSession(
        width: Int,
        height: Int,
        fps: Int,
        collector: PacketCollector
    ) throws -> VTCompressionSession {
        var sessionOut: VTCompressionSession?
        let refcon = Unmanaged.passUnretained(collector).toOpaque()

        let callback: VTCompressionOutputCallback = { refcon, _, status, _, sampleBuffer in
            guard status == noErr, let refcon, let sampleBuffer else { return }
            guard CMSampleBufferDataIsReady(sampleBuffer) else { return }
            guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer) else { return }

            let collector = Unmanaged<PacketCollector>.fromOpaque(refcon).takeUnretainedValue()
            let isKey = H264Encoder.isKeyframe(sampleBuffer: sampleBuffer)
            let duration = CMSampleBufferGetDuration(sampleBuffer)
            let resolvedDuration = duration.isValid && duration.seconds > 0
                ? duration
                : CMTime(value: 1, timescale: 30)

            collector.packets.append(
                EncodedPacket(
                    sampleBuffer: sampleBuffer,
                    isKeyframe: isKey,
                    duration: resolvedDuration,
                    formatDescription: formatDesc
                )
            )
        }

        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: callback,
            refcon: refcon,
            compressionSessionOut: &sessionOut
        )

        guard status == noErr, let session = sessionOut else {
            throw H264EncoderError.sessionCreationFailed(status)
        }

        // Key datamosh settings matching SuperMosh:
        // 1. Baseline H.264 profile
        // 2. Zero B-frames (AllowFrameReordering = false)
        // 3. Effectively infinite keyframe interval (only frame 0 is an I-frame)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Baseline_AutoLevel)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 999_999 as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: 999_999 as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: fps as CFNumber)

        let bitrate = max(2_500_000, min(10_000_000, width * height * 4))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: bitrate as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowTemporalCompression, value: kCFBooleanTrue)

        VTCompressionSessionPrepareToEncodeFrames(session)
        return session
    }

    static func isKeyframe(sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
              let first = attachments.first else {
            return true
        }
        if let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            return !notSync
        }
        return true
    }

    static func makeAspectFillPixelBuffer(from image: CIImage, width: Int, height: Int) throws -> CVPixelBuffer {
        var pixelBuffer: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:]
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pixelBuffer
        )
        guard status == kCVReturnSuccess, let buffer = pixelBuffer else {
            throw H264EncoderError.pixelBufferCreationFailed
        }

        let extent = image.extent
        let targetWidth = CGFloat(width)
        let targetHeight = CGFloat(height)
        let scale = max(targetWidth / max(1, extent.width), targetHeight / max(1, extent.height))
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let offsetX = (targetWidth - scaled.extent.width) / 2.0 - scaled.extent.origin.x
        let offsetY = (targetHeight - scaled.extent.height) / 2.0 - scaled.extent.origin.y
        let positioned = scaled.transformed(by: CGAffineTransform(translationX: offsetX, y: offsetY))

        ciContext.render(positioned, to: buffer, bounds: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight), colorSpace: CGColorSpaceCreateDeviceRGB())
        return buffer
    }

    private static func renderCGImage(from image: UIImage) -> CGImage? {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: image.size, format: format)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: image.size))
        }.cgImage
    }
}
