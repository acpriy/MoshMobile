import AVFoundation
import CoreMedia
import Foundation
import VideoToolbox

enum MoshRenderError: LocalizedError {
    case emptyTimeline
    case decoderFailed(OSStatus)
    case writerFailed(String)
    case noMatchingMedia

    var errorDescription: String? {
        switch self {
        case .emptyTimeline:
            return "Add at least one clip to the timeline before rendering."
        case .decoderFailed(let status):
            return "VideoToolbox decoder failed (code \(status))."
        case .writerFailed(let message):
            return "Could not export MP4: \(message)"
        case .noMatchingMedia:
            return "One or more timeline clips have no encoded packets."
        }
    }
}

/// Renders a SuperMosh timeline into a playable H.264 MP4 by:
/// 1. Expanding copy/glide/stretch clips and stripping I-frames (except frame 0 or keepKeys clips)
/// 2. Feeding the raw moshed H.264 stream through a single VTDecompressionSession so P-frames smear across clip cuts
/// 3. Writing the decoded glitched CVPixelBuffers cleanly via AVAssetWriter for universal iOS playback
final class MoshRenderer {
    struct MoshedPacket {
        let packet: EncodedPacket
        let timestamp: CMTime
        let duration: CMTime
    }

    /// Builds the flat sequence of moshed H.264 packets using SuperMosh v3's exact rules.
    static func buildPacketSequence(
        timeline: [TimelineClip],
        medias: [MediaItem]
    ) throws -> [MoshedPacket] {
        guard !timeline.isEmpty else { throw MoshRenderError.emptyTimeline }

        var packetsByID: [UUID: [EncodedPacket]] = [:]
        for media in medias {
            packetsByID[media.id] = media.packets
        }

        // Expand repeatCount
        let expandedClips: [TimelineClip] = timeline.flatMap { clip in
            Array(repeating: clip, count: max(1, clip.repeatCount))
        }

        var rawPairs: [(packet: EncodedPacket, clip: TimelineClip)] = []

        for (clipIndex, clip) in expandedClips.enumerated() {
            guard let packets = packetsByID[clip.mediaID], !packets.isEmpty else {
                throw MoshRenderError.noMatchingMedia
            }

            var indices: [Int]
            let safeFrom = max(0, min(clip.from, packets.count - 1))
            let safeTo = max(safeFrom + 1, min(clip.to, packets.count))

            switch clip.effect {
            case .copy:
                indices = Array(safeFrom..<safeTo)
            case .glide:
                let p = (safeFrom..<packets.count).first { !packets[$0].isKeyframe } ?? safeFrom
                indices = Array(repeating: p, count: max(1, clip.duration))
            case .stretch:
                let rate = max(0.1, clip.rate)
                let length = max(1, Int(Double(safeTo - safeFrom) / rate))
                indices = (0..<length).map { i in
                    min(safeTo - 1, safeFrom + Int(Double(i) * rate))
                }
            }

            // SuperMosh rule #1: First clip always starts on a keyframe.
            if clipIndex == 0, let firstIndex = indices.first, !packets[firstIndex].isKeyframe {
                let keyframes = packets.enumerated().compactMap { $0.element.isKeyframe ? $0.offset : nil }
                let closest = keyframes.last(where: { $0 < firstIndex }) ?? 0
                indices.insert(closest, at: 0)
            }

            for idx in indices {
                rawPairs.append((packet: packets[idx], clip: clip))
            }
        }

        // SuperMosh rule #2: Strip all keyframes after index 0 unless clip.keepKeys is true.
        let filtered = rawPairs.enumerated().compactMap { (globalIndex, item) -> (packet: EncodedPacket, clip: TimelineClip)? in
            if globalIndex == 0 || !item.packet.isKeyframe || item.clip.keepKeys {
                return item
            }
            return nil
        }

        var nextTimestamp = CMTime.zero
        return filtered.map { item in
            let scaledSeconds = max(1.0 / 120.0, item.packet.duration.seconds)
            let duration = CMTime(seconds: scaledSeconds, preferredTimescale: 600)
            let ts = nextTimestamp
            nextTimestamp = CMTimeAdd(nextTimestamp, duration)
            return MoshedPacket(packet: item.packet, timestamp: ts, duration: duration)
        }
    }

    static func render(
        timeline: [TimelineClip],
        medias: [MediaItem],
        width: Int,
        height: Int,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        let sequence = try buildPacketSequence(timeline: timeline, medias: medias)
        guard let firstFormat = sequence.first?.packet.formatDescription else {
            throw MoshRenderError.noMatchingMedia
        }

        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("MoshMobile_\(Int(Date().timeIntervalSince1970)).mp4")
        try? FileManager.default.removeItem(at: outputURL)

        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: max(3_000_000, min(12_000_000, width * height * 5)),
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
            ]
        ]
        let writerInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        writerInput.expectsMediaDataInRealTime = false

        let pixelBufferAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: writerInput,
            sourcePixelBufferAttributes: pixelBufferAttrs
        )

        guard writer.canAdd(writerInput) else {
            throw MoshRenderError.writerFailed("Cannot add video writer input.")
        }
        writer.add(writerInput)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)

        // Single VTDecompressionSession shared across ALL clips so motion vectors bleed across cuts.
        final class DecodeState {
            var lastBuffer: CVPixelBuffer?
        }
        let decodeState = DecodeState()

        var callbackRecord = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: { refcon, _, status, _, imageBuffer, _, _ in
                guard status == noErr, let refcon, let imageBuffer else { return }
                let state = Unmanaged<DecodeState>.fromOpaque(refcon).takeUnretainedValue()
                state.lastBuffer = imageBuffer
            },
            decompressionOutputRefCon: Unmanaged.passUnretained(decodeState).toOpaque()
        )

        let destAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height
        ]

        func makeDecoder(for format: CMFormatDescription) throws -> VTDecompressionSession {
            var sessionOut: VTDecompressionSession?
            let status = VTDecompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                formatDescription: format,
                decoderSpecification: nil,
                imageBufferAttributes: destAttrs as CFDictionary,
                outputCallback: &callbackRecord,
                decompressionSessionOut: &sessionOut
            )
            guard status == noErr, let session = sessionOut else {
                throw MoshRenderError.decoderFailed(status)
            }
            return session
        }

        var decoder = try makeDecoder(for: firstFormat)
        defer { VTDecompressionSessionInvalidate(decoder) }

        let total = sequence.count
        for (i, item) in sequence.enumerated() {
            if !VTDecompressionSessionCanAcceptFormatDescription(decoder, formatDescription: item.packet.formatDescription) {
                VTDecompressionSessionInvalidate(decoder)
                decoder = try makeDecoder(for: item.packet.formatDescription)
            }

            var timing = CMSampleTimingInfo(
                duration: item.duration,
                presentationTimeStamp: item.timestamp,
                decodeTimeStamp: .invalid
            )
            var retimedBuffer: CMSampleBuffer?
            CMSampleBufferCreateCopyWithNewTiming(
                allocator: kCFAllocatorDefault,
                sampleBuffer: item.packet.sampleBuffer,
                sampleTimingEntryCount: 1,
                sampleTimingArray: &timing,
                sampleBufferOut: &retimedBuffer
            )

            if let bufferToDecode = retimedBuffer {
                var flagsOut = VTDecodeInfoFlags()
                VTDecompressionSessionDecodeFrame(
                    decoder,
                    sampleBuffer: bufferToDecode,
                    flags: [],
                    frameRefcon: nil,
                    infoFlagsOut: &flagsOut
                )
                VTDecompressionSessionWaitForAsynchronousFrames(decoder)
            }

            if let decoded = decodeState.lastBuffer {
                while !writerInput.isReadyForMoreMediaData {
                    if writer.status != .writing {
                        throw MoshRenderError.writerFailed(writer.error?.localizedDescription ?? "Writer stopped unexpectedly")
                    }
                    try await Task.sleep(nanoseconds: 5_000_000)
                }
                adaptor.append(decoded, withPresentationTime: item.timestamp)
            }

            if i % 4 == 0 || i == total - 1 {
                onProgress(Double(i + 1) / Double(total))
            }
        }

        writerInput.markAsFinished()
        await writer.finishWriting()

        if writer.status != .completed {
            throw MoshRenderError.writerFailed(writer.error?.localizedDescription ?? "Export failed")
        }

        return outputURL
    }
}
