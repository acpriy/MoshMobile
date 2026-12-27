import AVFoundation
import CoreMedia
import Foundation
import UIKit

/// A single H.264 encoded video frame (I-frame or P-frame) produced by VideoToolbox.
final class EncodedPacket: @unchecked Sendable {
    let sampleBuffer: CMSampleBuffer
    let isKeyframe: Bool
    let duration: CMTime
    let formatDescription: CMFormatDescription

    init(sampleBuffer: CMSampleBuffer, isKeyframe: Bool, duration: CMTime, formatDescription: CMFormatDescription) {
        self.sampleBuffer = sampleBuffer
        self.isKeyframe = isKeyframe
        self.duration = duration
        self.formatDescription = formatDescription
    }
}

/// Imported video or image normalized into Baseline H.264 packets with no B-frames.
struct MediaItem: Identifiable {
    let id: UUID
    var name: String
    let isImage: Bool
    let sourceURL: URL?
    let sourceImage: UIImage?
    var poster: UIImage?
    var packets: [EncodedPacket] = []
    var formatDescription: CMFormatDescription?
    var width: Int
    var height: Int
    var fps: Int = 30
    var isConverting: Bool = false
    var conversionProgress: Double = 0
    var conversionError: String?

    var frameCount: Int { packets.count }

    var keyframeIndices: [Int] {
        packets.enumerated().compactMap { $0.element.isKeyframe ? $0.offset : nil }
    }

    init(
        id: UUID = UUID(),
        name: String,
        isImage: Bool,
        sourceURL: URL? = nil,
        sourceImage: UIImage? = nil,
        poster: UIImage? = nil,
        width: Int,
        height: Int
    ) {
        self.id = id
        self.name = name
        self.isImage = isImage
        self.sourceURL = sourceURL
        self.sourceImage = sourceImage
        self.poster = poster
        self.width = width
        self.height = height
    }
}

/// Matches SuperMosh v3 effects: copy, glide (repeat delta frame), stretch (rate).
enum MoshEffect: String, CaseIterable, Identifiable {
    case copy = "copy"
    case glide = "glide"
    case stretch = "stretch"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .copy: return "Copy"
        case .glide: return "Glide"
        case .stretch: return "Stretch"
        }
    }

    var systemImage: String {
        switch self {
        case .copy: return "film"
        case .glide: return "wind"
        case .stretch: return "waveform.path.ecg"
        }
    }

    var summary: String {
        switch self {
        case .copy: return "Plays selected frames in order"
        case .glide: return "Repeats one P-frame to melt pixels"
        case .stretch: return "Changes speed by stretching P-frame timing"
        }
    }
}

/// One clip on the datamosh timeline.
struct TimelineClip: Identifiable, Equatable {
    let id: UUID
    let mediaID: UUID
    var mediaName: String
    var effect: MoshEffect
    var from: Int
    var to: Int
    var duration: Int // Used by .glide
    var rate: Double  // Used by .stretch (e.g. 0.5 = slower, 2.0 = faster)
    var repeatCount: Int
    var keepKeys: Bool

    init(
        id: UUID = UUID(),
        mediaID: UUID,
        mediaName: String,
        effect: MoshEffect = .copy,
        from: Int = 0,
        to: Int = 30,
        duration: Int = 45,
        rate: Double = 0.5,
        repeatCount: Int = 1,
        keepKeys: Bool = false
    ) {
        self.id = id
        self.mediaID = mediaID
        self.mediaName = mediaName
        self.effect = effect
        self.from = from
        self.to = to
        self.duration = duration
        self.rate = rate
        self.repeatCount = repeatCount
        self.keepKeys = keepKeys
    }

    /// Approximate number of output frames this clip produces (before repeatCount).
    var estimatedFrames: Int {
        switch effect {
        case .copy:
            return max(1, to - from)
        case .glide:
            return max(1, duration)
        case .stretch:
            return max(1, Int(Double(max(1, to - from)) / max(0.1, rate)))
        }
    }
}

struct ResolutionPreset: Identifiable, Equatable, Hashable {
    let name: String
    let width: Int
    let height: Int

    var id: String { "\(name)-\(width)x\(height)" }

    static let presets: [ResolutionPreset] = [
        ResolutionPreset(name: "480p", width: 480, height: 854),
        ResolutionPreset(name: "720p", width: 720, height: 1280),
        ResolutionPreset(name: "Square", width: 720, height: 720),
        ResolutionPreset(name: "720p Wide", width: 1280, height: 720),
        ResolutionPreset(name: "1080p", width: 1080, height: 1920),
    ]
}

/// A Studio project holding imported media and a multi-clip datamosh timeline.
struct MoshProject: Identifiable {
    let id: UUID
    var name: String
    var preset: ResolutionPreset
    var medias: [MediaItem]
    var timeline: [TimelineClip]
    var updatedAt: Date

    init(
        id: UUID = UUID(),
        name: String,
        preset: ResolutionPreset = ResolutionPreset.presets[1],
        medias: [MediaItem] = [],
        timeline: [TimelineClip] = [],
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.preset = preset
        self.medias = medias
        self.timeline = timeline
        self.updatedAt = updatedAt
    }

    var poster: UIImage? {
        if let firstClip = timeline.first,
           let media = medias.first(where: { $0.id == firstClip.mediaID }),
           let img = media.poster {
            return img
        }
        return medias.first(where: { $0.poster != nil })?.poster
    }

    var totalFrames: Int {
        timeline.reduce(0) { $0 + ($1.estimatedFrames * max(1, $1.repeatCount)) }
    }

    var totalDurationString: String {
        let seconds = Double(totalFrames) / 30.0
        let mins = Int(seconds) / 60
        let secs = Int(seconds) % 60
        return String(format: "%d:%02d", mins, secs)
    }
}
