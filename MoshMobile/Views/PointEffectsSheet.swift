import AVFoundation
import SwiftUI

/// A single effect dropped at a specific frame inside a video.
struct PointEffectMarker: Identifiable, Equatable {
    let id: UUID = UUID()
    var frame: Int
    var effect: MoshEffect // .glide, .stretch, or .copy (cut/mosh point)
    var duration: Int      // frames for .glide or segment length for .stretch
    var rate: Double       // speed multiplier for .stretch
}

/// Visual frame scrubber that lets you scrub through a video and drop datamosh
/// effects (Glide, Stretch, Cut) at exact points along the video before rendering.
struct PointEffectsSheet: View {
    let media: MediaItem
    let onApply: ([TimelineClip]) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var currentFrame: Double = 0
    @State private var previewImage: UIImage?
    @State private var markers: [PointEffectMarker] = []

    // Default parameters for newly dropped effects
    @State private var glideDuration: Int = 45
    @State private var stretchLength: Int = 30
    @State private var stretchRate: Double = 0.5

    @State private var imageGenerator: AVAssetImageGenerator?
    @State private var loadTask: Task<Void, Never>?

    private let accent = Color(red: 1.0, green: 0.25, blue: 0.55)
    private let cyanAccent = Color(red: 0.2, green: 0.85, blue: 1.0)
    private let purpleAccent = Color(red: 0.72, green: 0.35, blue: 1.0)

    private var frameIndex: Int {
        max(0, min(max(0, media.frameCount - 1), Int(currentFrame.rounded())))
    }

    private var currentTimeString: String {
        let fps = max(1, media.fps)
        let seconds = Double(frameIndex) / Double(fps)
        let mins = Int(seconds) / 60
        let secs = Int(seconds) % 60
        let hundredths = Int((seconds - floor(seconds)) * 100)
        return String(format: "%d:%02d.%02d", mins, secs, hundredths)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    // Frame preview
                    ZStack {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color.black)

                        if let previewImage {
                            Image(uiImage: previewImage)
                                .resizable()
                                .scaledToFit()
                                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        } else if let poster = media.poster {
                            Image(uiImage: poster)
                                .resizable()
                                .scaledToFit()
                                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }

                        VStack {
                            Spacer()
                            HStack {
                                Text("\(currentTimeString)  •  frame \(frameIndex) / \(max(0, media.frameCount - 1))")
                                    .font(.caption.weight(.semibold).monospacedDigit())
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(.black.opacity(0.68))
                                    .clipShape(Capsule())
                                Spacer()
                            }
                            .padding(10)
                        }
                    }
                    .frame(height: 250)
                    .padding(.horizontal)

                    // Scrubber + marker ticks
                    VStack(spacing: 6) {
                        Slider(
                            value: $currentFrame,
                            in: 0...Double(max(1, media.frameCount - 1)),
                            step: 1
                        )
                        .tint(accent)

                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule()
                                    .fill(Color.white.opacity(0.1))
                                    .frame(height: 8)

                                ForEach(markers) { marker in
                                    let ratio = CGFloat(marker.frame) / CGFloat(max(1, media.frameCount - 1))
                                    let x = min(max(4, ratio * geo.size.width), geo.size.width - 4)
                                    Circle()
                                        .fill(color(for: marker.effect))
                                        .frame(width: 12, height: 12)
                                        .overlay(Circle().stroke(.white, lineWidth: 1))
                                        .position(x: x, y: 4)
                                        .onTapGesture {
                                            currentFrame = Double(marker.frame)
                                        }
                                }
                            }
                        }
                        .frame(height: 14)
                    }
                    .padding(.horizontal)

                    // Drop effect controls at current frame
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Add effect at frame \(frameIndex)")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)

                        HStack(spacing: 10) {
                            dropButton(title: "Glide Here", icon: "wind", color: cyanAccent) {
                                addMarker(effect: .glide, duration: glideDuration, rate: 1.0)
                            }
                            dropButton(title: "Stretch Here", icon: "waveform.path.ecg", color: purpleAccent) {
                                addMarker(effect: .stretch, duration: stretchLength, rate: stretchRate)
                            }
                            dropButton(title: "Cut Here", icon: "scissors", color: accent) {
                                addMarker(effect: .copy, duration: 1, rate: 1.0)
                            }
                        }

                        // Compact tuning defaults
                        VStack(spacing: 8) {
                            Stepper("Glide length: \(glideDuration) frames", value: $glideDuration, in: 5...240, step: 5)
                                .font(.caption)
                            Stepper("Stretch span: \(stretchLength) frames", value: $stretchLength, in: 5...240, step: 5)
                                .font(.caption)
                            HStack {
                                Text("Stretch speed")
                                    .font(.caption)
                                Spacer()
                                Text(String(format: "%.2fx", stretchRate))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Slider(value: $stretchRate, in: 0.25...3.0, step: 0.25)
                                .tint(purpleAccent)
                        }
                        .padding(12)
                        .background(Color.white.opacity(0.05))
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .padding(.horizontal)

                    // List of dropped points
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("Effect Points")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            if !markers.isEmpty {
                                Text("\(markers.count) placed")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        if markers.isEmpty {
                            Text("Scrub to any moment in the video and tap Glide Here, Stretch Here, or Cut Here to place an effect right at that frame.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(14)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.white.opacity(0.04))
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        } else {
                            ForEach($markers) { $marker in
                                markerRow($marker)
                            }
                        }
                    }
                    .padding(.horizontal)
                    .padding(.bottom, 16)
                }
                .padding(.top, 8)
            }
            .background(Color(white: 0.05).ignoresSafeArea())
            .navigationTitle("Add Effects at Points")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Add to Timeline") {
                        let clips = buildTimelineClips()
                        onApply(clips)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .tint(accent)
                }
            }
            .onAppear {
                setupImageGenerator()
                previewImage = media.poster
                loadFramePreview(at: 0)
            }
            .onChange(of: currentFrame) { _, newValue in
                loadFramePreview(at: Int(newValue.rounded()))
            }
        }
    }

    private func markerRow(_ marker: Binding<PointEffectMarker>) -> some View {
        let m = marker.wrappedValue
        let tint = color(for: m.effect)
        return HStack(spacing: 10) {
            Image(systemName: m.effect == .copy ? "scissors" : m.effect.systemImage)
                .font(.caption.weight(.bold))
                .foregroundStyle(tint)
                .frame(width: 28, height: 28)
                .background(tint.opacity(0.2))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(m.effect == .copy ? "Mosh Cut" : m.effect.title)
                        .font(.subheadline.weight(.semibold))
                    Text("frame \(m.frame)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if m.effect == .glide {
                    Text("Melts for \(m.duration) frames")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else if m.effect == .stretch {
                    Text("Spans \(m.duration) frames @ \(String(format: "%.2fx", m.rate))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Strips keyframe & splits clip here")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            Button {
                currentFrame = Double(m.frame)
            } label: {
                Image(systemName: "arrow.uturn.left.circle")
                    .foregroundStyle(.secondary)
            }

            Button(role: .destructive) {
                markers.removeAll { $0.id == m.id }
            } label: {
                Image(systemName: "trash")
                    .foregroundStyle(.red.opacity(0.85))
            }
        }
        .padding(10)
        .background(Color.white.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func dropButton(title: String, icon: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.headline)
                Text(title)
                    .font(.caption2.weight(.bold))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(color.opacity(0.2))
            .foregroundStyle(color)
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(color.opacity(0.5), lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }

    private func color(for effect: MoshEffect) -> Color {
        switch effect {
        case .glide: return cyanAccent
        case .stretch: return purpleAccent
        case .copy: return accent
        }
    }

    private func addMarker(effect: MoshEffect, duration: Int, rate: Double) {
        let marker = PointEffectMarker(frame: frameIndex, effect: effect, duration: duration, rate: rate)
        markers.append(marker)
        markers.sort { $0.frame < $1.frame }
    }

    /// Compiles the video + all dropped effect markers into ordered TimelineClips.
    private func buildTimelineClips() -> [TimelineClip] {
        let total = max(1, media.frameCount)
        let sorted = markers.sorted { $0.frame < $1.frame }
        guard !sorted.isEmpty else {
            return [
                TimelineClip(
                    mediaID: media.id,
                    mediaName: media.name,
                    effect: .copy,
                    from: 0,
                    to: total,
                    repeatCount: 1,
                    keepKeys: false
                )
            ]
        }

        var result: [TimelineClip] = []
        var cursor = 0

        for marker in sorted {
            let point = max(cursor, min(total - 1, marker.frame))

            // Play normally up to this marker point
            if point > cursor {
                result.append(
                    TimelineClip(
                        mediaID: media.id,
                        mediaName: media.name,
                        effect: .copy,
                        from: cursor,
                        to: point,
                        repeatCount: 1,
                        keepKeys: false
                    )
                )
            }

            switch marker.effect {
            case .glide:
                result.append(
                    TimelineClip(
                        mediaID: media.id,
                        mediaName: media.name,
                        effect: .glide,
                        from: point,
                        to: min(total, point + 1),
                        duration: marker.duration,
                        repeatCount: 1,
                        keepKeys: false
                    )
                )
                cursor = point
            case .stretch:
                let end = min(total, point + max(1, marker.duration))
                result.append(
                    TimelineClip(
                        mediaID: media.id,
                        mediaName: media.name,
                        effect: .stretch,
                        from: point,
                        to: max(point + 1, end),
                        duration: marker.duration,
                        rate: marker.rate,
                        repeatCount: 1,
                        keepKeys: false
                    )
                )
                cursor = min(total, end)
            case .copy:
                // Mosh cut: split point already created above, next segment continues with keepKeys = false
                cursor = point
            }
        }

        // Remaining tail of the video
        if cursor < total {
            result.append(
                TimelineClip(
                    mediaID: media.id,
                    mediaName: media.name,
                    effect: .copy,
                    from: cursor,
                    to: total,
                    repeatCount: 1,
                    keepKeys: false
                )
            )
        }

        return result
    }

    private func setupImageGenerator() {
        guard let url = media.sourceURL, !media.isImage else { return }
        let asset = AVURLAsset(url: url)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.requestedTimeToleranceBefore = CMTime(seconds: 0.05, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 0.05, preferredTimescale: 600)
        gen.maximumSize = CGSize(width: 720, height: 720)
        imageGenerator = gen
    }

    private func loadFramePreview(at frame: Int) {
        guard let imageGenerator else { return }
        let time = CMTime(seconds: Double(frame) / Double(max(1, media.fps)), preferredTimescale: 600)
        loadTask?.cancel()
        loadTask = Task {
            do {
                let (cgImage, _) = try await imageGenerator.image(at: time)
                if !Task.isCancelled {
                    await MainActor.run {
                        previewImage = UIImage(cgImage: cgImage)
                    }
                }
            } catch {
                // Ignore cancelled/failed scrubs
            }
        }
    }
}
