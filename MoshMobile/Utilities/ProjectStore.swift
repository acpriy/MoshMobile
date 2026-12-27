import Foundation
import UIKit

/// Lightweight JSON persistence for MoshMobile Studio projects.
/// Stores project metadata + timeline clips in Documents/projects.json and media files in Documents/Media/.
enum ProjectStore {
    static let mediaDirectory: URL = {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("Media", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private static var storeURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("projects.json")
    }

    struct StoredClip: Codable {
        let id: UUID
        let mediaID: UUID
        let mediaName: String
        let effectRaw: String
        let from: Int
        let to: Int
        let duration: Int
        let rate: Double
        let repeatCount: Int
        let keepKeys: Bool
    }

    struct StoredMedia: Codable {
        let id: UUID
        let name: String
        let isImage: Bool
        let filename: String?
        let posterFilename: String?
        let width: Int
        let height: Int
        let fps: Int
    }

    struct StoredProject: Codable {
        let id: UUID
        let name: String
        let presetName: String
        let width: Int
        let height: Int
        let updatedAt: Date
        let medias: [StoredMedia]
        let timeline: [StoredClip]
    }

    static func persistVideo(from tempURL: URL) -> URL {
        let filename = "\(UUID().uuidString).mp4"
        let dest = mediaDirectory.appendingPathComponent(filename)
        try? FileManager.default.removeItem(at: dest)
        try? FileManager.default.copyItem(at: tempURL, to: dest)
        return dest
    }

    static func persistImage(_ image: UIImage, suffix: String = "img") -> URL? {
        guard let data = image.jpegData(compressionQuality: 0.88) else { return nil }
        let filename = "\(UUID().uuidString)_\(suffix).jpg"
        let dest = mediaDirectory.appendingPathComponent(filename)
        try? data.write(to: dest)
        return dest
    }

    static func save(_ projects: [MoshProject]) {
        let stored = projects.map { project in
            StoredProject(
                id: project.id,
                name: project.name,
                presetName: project.preset.name,
                width: project.preset.width,
                height: project.preset.height,
                updatedAt: project.updatedAt,
                medias: project.medias.map { media in
                    let fileName = media.sourceURL?.lastPathComponent
                    let posterName: String? = {
                        if let poster = media.poster,
                           let url = persistImage(poster, suffix: "poster") {
                            return url.lastPathComponent
                        }
                        return nil
                    }()
                    return StoredMedia(
                        id: media.id,
                        name: media.name,
                        isImage: media.isImage,
                        filename: fileName,
                        posterFilename: posterName,
                        width: media.width,
                        height: media.height,
                        fps: media.fps
                    )
                },
                timeline: project.timeline.map { clip in
                    StoredClip(
                        id: clip.id,
                        mediaID: clip.mediaID,
                        mediaName: clip.mediaName,
                        effectRaw: clip.effect.rawValue,
                        from: clip.from,
                        to: clip.to,
                        duration: clip.duration,
                        rate: clip.rate,
                        repeatCount: clip.repeatCount,
                        keepKeys: clip.keepKeys
                    )
                }
            )
        }

        if let data = try? JSONEncoder().encode(stored) {
            try? data.write(to: storeURL, options: .atomic)
        }
    }

    static func load() -> [MoshProject] {
        guard let data = try? Data(contentsOf: storeURL),
              let stored = try? JSONDecoder().decode([StoredProject].self, from: data) else {
            return []
        }

        return stored.map { sp in
            let preset = ResolutionPreset.presets.first(where: { $0.name == sp.presetName })
                ?? ResolutionPreset(name: sp.presetName, width: sp.width, height: sp.height)

            let medias: [MediaItem] = sp.medias.compactMap { sm in
                let sourceURL: URL? = sm.filename.map { mediaDirectory.appendingPathComponent($0) }
                let poster: UIImage? = sm.posterFilename.flatMap {
                    UIImage(contentsOfFile: mediaDirectory.appendingPathComponent($0).path)
                }
                let sourceImage: UIImage? = sm.isImage ? (sourceURL.flatMap { UIImage(contentsOfFile: $0.path) } ?? poster) : nil
                var item = MediaItem(
                    id: sm.id,
                    name: sm.name,
                    isImage: sm.isImage,
                    sourceURL: sm.isImage ? nil : sourceURL,
                    sourceImage: sourceImage,
                    poster: poster,
                    width: sm.width,
                    height: sm.height
                )
                item.fps = sm.fps
                return item
            }

            let timeline: [TimelineClip] = sp.timeline.map { sc in
                TimelineClip(
                    id: sc.id,
                    mediaID: sc.mediaID,
                    mediaName: sc.mediaName,
                    effect: MoshEffect(rawValue: sc.effectRaw) ?? .copy,
                    from: sc.from,
                    to: sc.to,
                    duration: sc.duration,
                    rate: sc.rate,
                    repeatCount: sc.repeatCount,
                    keepKeys: sc.keepKeys
                )
            }

            return MoshProject(
                id: sp.id,
                name: sp.name,
                preset: preset,
                medias: medias,
                timeline: timeline,
                updatedAt: sp.updatedAt
            )
        }
    }
}
