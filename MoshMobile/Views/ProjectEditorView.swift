import AVFoundation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Full-screen Instagram Edits-style datamosh editor with smooth 60fps synced timeline scrubbing.
struct ProjectEditorView: View {
    @Binding var project: MoshProject
    @Environment(\.dismiss) private var dismiss

    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var selectedClipID: UUID?
    @State private var editingClipID: UUID?
    @State private var pointEffectsMediaID: UUID?

    // Timeline scrubbing state (frame position under the fixed center white playhead)
    @State private var playheadFrame: Double = 0
    @State private var dragStartFrame: Double?
    @State private var isPlaying = false
    @State private var playTask: Task<Void, Never>?

    // Throttled, non-overlapping frame preview generator
    @State private var scrubberPreview: UIImage?
    @State private var imageGenerator: AVAssetImageGenerator?
    @State private var lastLoadedMediaID: UUID?
    @State private var lastPreviewFrame: Int = -1
    @State private var previewTask: Task<Void, Never>?
    @State private var isDecodingPreview = false

    // Edits-style bottom drawer
    @State private var showEffectsDrawer = false
    @State private var applyEffectToAll = false
    @State private var undoStack: [[TimelineClip]] = []
    @State private var redoStack: [[TimelineClip]] = []

    // Render & UI state
    @State private var isRendering = false
    @State private var renderProgress: Double = 0
    @State private var renderError: String?
    @State private var renderedURL: URL?
    @State private var showPreview = false
    @State private var isReprocessing = false
    @State private var showRenameAlert = false
    @State private var renameText = ""

    private let accent = Color(red: 1.0, green: 0.25, blue: 0.55)
    private let cyanAccent = Color(red: 0.2, green: 0.85, blue: 1.0)
    private let purpleAccent = Color(red: 0.72, green: 0.35, blue: 1.0)
    private let editsYellow = Color(red: 1.0, green: 0.84, blue: 0.12)
    private let surfaceBG = Color(red: 0.055, green: 0.058, blue: 0.070)
    private let drawerBG = Color(red: 0.10, green: 0.105, blue: 0.125)

    private let pixelsPerFrame: CGFloat = 2.0

    private var totalFrames: Int {
        max(1, project.totalFrames)
    }

    /// Maps the global playhead frame to the exact clip and source frame inside it.
    private var activeClipInfo: (clip: TimelineClip, index: Int, localOutputFrame: Int, sourceFrame: Int)? {
        guard !project.timeline.isEmpty else { return nil }
        let target = max(0, min(totalFrames - 1, Int(playheadFrame.rounded())))
        var cursor = 0
        for (i, clip) in project.timeline.enumerated() {
            let clipLen = max(1, clip.estimatedFrames)
            let totalClipLen = clipLen * max(1, clip.repeatCount)
            if target < cursor + totalClipLen || i == project.timeline.count - 1 {
                let offsetInClip = max(0, target - cursor)
                let localOut = offsetInClip % clipLen
                let sourceFrame: Int
                switch clip.effect {
                case .copy:
                    sourceFrame = clip.from + localOut
                case .glide:
                    sourceFrame = clip.from
                case .stretch:
                    sourceFrame = min(max(clip.from, clip.to - 1), clip.from + Int(Double(localOut) * max(0.1, clip.rate)))
                }
                return (clip, i, localOut, sourceFrame)
            }
            cursor += totalClipLen
        }
        return nil
    }

    private var selectedClip: TimelineClip? {
        if let id = selectedClipID, let found = project.timeline.first(where: { $0.id == id }) {
            return found
        }
        return activeClipInfo?.clip ?? project.timeline.first
    }

    private var selectedClipIndex: Int? {
        guard let clip = selectedClip else { return nil }
        return project.timeline.firstIndex(where: { $0.id == clip.id })
    }

    private var selectedMedia: MediaItem? {
        guard let clip = selectedClip else { return project.medias.first }
        return project.medias.first(where: { $0.id == clip.mediaID })
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            surfaceBG.ignoresSafeArea()

            VStack(spacing: 0) {
                topBar

                previewStage
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                if showEffectsDrawer {
                    effectsDrawer
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                } else {
                    transportRow
                    timelineArea
                    bottomToolbar
                }
            }

            if isRendering {
                renderOverlay
            }
        }
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .toolbar(.hidden, for: .tabBar)
        .alert("Rename Project", isPresented: $showRenameAlert) {
            TextField("Project name", text: $renameText)
            Button("Save") {
                let trimmed = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    project.name = trimmed
                    project.updatedAt = Date()
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .onChange(of: pickerItems) { _, items in
            guard !items.isEmpty else { return }
            Task {
                await importPickerItems(items)
                pickerItems = []
            }
        }
        .onChange(of: playheadFrame) { _, _ in
            // Auto-select whichever clip rolls under the center playhead
            if let info = activeClipInfo, selectedClipID != info.clip.id {
                selectedClipID = info.clip.id
            }
            schedulePreviewUpdate()
        }
        .onChange(of: project.preset) { _, _ in
            if !project.medias.isEmpty && project.medias.contains(where: { $0.width != project.preset.width || $0.height != project.preset.height }) {
                Task { await reprocessAllMedia() }
            }
        }
        .onDisappear {
            stopPlayback()
            previewTask?.cancel()
        }
        .task {
            await hydrateMissingPacketsIfNeeded()
        }
        .sheet(isPresented: $showPreview) {
            if let url = renderedURL {
                VideoPreviewSheet(url: url)
            }
        }
        .sheet(isPresented: Binding(
            get: { editingClipID != nil },
            set: { if !$0 { editingClipID = nil } }
        )) {
            if let id = editingClipID,
               let idx = project.timeline.firstIndex(where: { $0.id == id }) {
                let media = project.medias.first(where: { $0.id == project.timeline[idx].mediaID })
                ClipEditorSheet(
                    clip: $project.timeline[idx],
                    maxFrameCount: max(1, media?.frameCount ?? 1)
                )
                .presentationDetents([.medium, .large])
            }
        }
        .sheet(isPresented: Binding(
            get: { pointEffectsMediaID != nil },
            set: { if !$0 { pointEffectsMediaID = nil } }
        )) {
            if let id = pointEffectsMediaID,
               let media = project.medias.first(where: { $0.id == id }) {
                PointEffectsSheet(media: media) { newClips in
                    pushUndo()
                    project.timeline.append(contentsOf: newClips)
                    project.updatedAt = Date()
                    selectedClipID = newClips.first?.id
                    schedulePreviewUpdate(force: true)
                }
            }
        }
    }

    // MARK: - Top Bar

    private var topBar: some View {
        HStack(spacing: 12) {
            Button {
                stopPlayback()
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
            }

            Menu {
                Button {
                    renameText = project.name
                    showRenameAlert = true
                } label: {
                    Label("Rename Project", systemImage: "pencil")
                }
                if renderedURL != nil {
                    Button {
                        showPreview = true
                    } label: {
                        Label("Latest Export", systemImage: "play.circle")
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Text(project.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white.opacity(0.75))
                }
            }

            Spacer(minLength: 8)

            Menu {
                ForEach(ResolutionPreset.presets) { preset in
                    Button {
                        project.preset = preset
                    } label: {
                        HStack {
                            Text("\(preset.name) (\(preset.width)×\(preset.height))")
                            if preset == project.preset {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    if isReprocessing {
                        ProgressView()
                            .scaleEffect(0.65)
                            .tint(.white)
                    } else {
                        Text(project.preset.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.white.opacity(0.10))
                .clipShape(Capsule())
            }

            Button {
                stopPlayback()
                Task { await renderTimeline() }
            } label: {
                HStack(spacing: 3) {
                    Text("Next")
                        .font(.subheadline.weight(.bold))
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.bold))
                }
                .foregroundStyle(.black)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(project.timeline.isEmpty ? Color.white.opacity(0.35) : Color.white)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .disabled(project.timeline.isEmpty || isRendering)
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 8)
    }

    // MARK: - Large Central Preview Stage

    private var previewStage: some View {
        ZStack {
            if let image = scrubberPreview ?? selectedMedia?.poster {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(selectedClip != nil ? editsYellow : Color.clear, lineWidth: 2)
                    )
                    .padding(.horizontal, 28)
                    .padding(.vertical, 10)
            } else {
                PhotosPicker(
                    selection: $pickerItems,
                    maxSelectionCount: 10,
                    matching: .any(of: [.videos, .images])
                ) {
                    VStack(spacing: 14) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 20, style: .continuous)
                                .fill(Color.white.opacity(0.06))
                                .frame(width: 72, height: 72)
                            Image(systemName: "plus")
                                .font(.title.weight(.semibold))
                                .foregroundStyle(accent)
                        }
                        Text("Tap to add videos or photos")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white.opacity(0.75))
                    }
                }
            }

            if let renderError {
                VStack {
                    Spacer()
                    Text(renderError)
                        .font(.caption)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color.red.opacity(0.85))
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .padding(.bottom, 12)
                }
            }
        }
    }

    // MARK: - Transport Row

    private var transportRow: some View {
        HStack {
            HStack(spacing: 18) {
                Button {
                    togglePlayback()
                } label: {
                    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        .font(.title3)
                        .foregroundStyle(.white)
                        .frame(width: 30, height: 30)
                }
                .disabled(project.timeline.isEmpty)

                PhotosPicker(
                    selection: $pickerItems,
                    maxSelectionCount: 10,
                    matching: .any(of: [.videos, .images])
                ) {
                    Image(systemName: "plus.rectangle.on.rectangle")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.85))
                }
            }

            Spacer()

            VStack(spacing: 1) {
                Text(formatTime(frames: Int(playheadFrame.rounded())))
                    .font(.caption.weight(.bold).monospacedDigit())
                    .foregroundStyle(.white)
                Text(formatTime(frames: project.totalFrames))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.45))
            }

            Spacer()

            HStack(spacing: 18) {
                Button {
                    performUndo()
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(undoStack.isEmpty ? .white.opacity(0.25) : .white)
                }
                .disabled(undoStack.isEmpty)

                Button {
                    performRedo()
                } label: {
                    Image(systemName: "arrow.uturn.forward")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(redoStack.isEmpty ? .white.opacity(0.25) : .white)
                }
                .disabled(redoStack.isEmpty)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
    }

    // MARK: - Synced Timeline Track (Moves smoothly under fixed center white playhead!)

    private var timelineArea: some View {
        GeometryReader { geo in
            let centerX = geo.size.width / 2
            let trackOffsetX = centerX - (CGFloat(playheadFrame) * pixelsPerFrame)

            ZStack(alignment: .leading) {
                Color.clear
                    .contentShape(Rectangle())

                // Synchronized ruler + clip strip translated directly by playheadFrame
                VStack(alignment: .leading, spacing: 10) {
                    timeRuler

                    HStack(spacing: 0) {
                        if project.timeline.isEmpty {
                            Text("Add a clip to begin")
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.4))
                                .frame(width: 180, height: 60)
                                .background(Color.white.opacity(0.05))
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        } else {
                            ForEach(Array(project.timeline.enumerated()), id: \.element.id) { index, clip in
                                clipStripBlock(clip, index: index)
                            }
                        }

                        PhotosPicker(
                            selection: $pickerItems,
                            maxSelectionCount: 10,
                            matching: .any(of: [.videos, .images])
                        ) {
                            Image(systemName: "plus")
                                .font(.headline.weight(.bold))
                                .foregroundStyle(.white)
                                .frame(width: 44, height: 60)
                                .background(Color.white.opacity(0.12))
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .padding(.leading, 8)
                        }
                    }
                }
                .offset(x: trackOffsetX)

                // Fixed vertical white playhead centered like Instagram Edits
                Rectangle()
                    .fill(Color.white)
                    .frame(width: 2.5, height: 104)
                    .position(x: centerX, y: geo.size.height / 2)
                    .allowsHitTesting(false)
            }
            .clipped()
            .gesture(
                DragGesture(minimumDistance: 2)
                    .onChanged { value in
                        if isPlaying { stopPlayback() }
                        if dragStartFrame == nil {
                            dragStartFrame = playheadFrame
                        }
                        let deltaFrames = -Double(value.translation.width / pixelsPerFrame)
                        let clamped = max(0, min(Double(max(0, totalFrames - 1)), (dragStartFrame ?? 0) + deltaFrames))
                        playheadFrame = clamped
                    }
                    .onEnded { _ in
                        dragStartFrame = nil
                        schedulePreviewUpdate(force: true)
                    }
            )
        }
        .frame(height: 112)
        .padding(.bottom, 6)
    }

    private var timeRuler: some View {
        let totalSeconds = max(6, Int(ceil(Double(totalFrames) / 30.0)) + 2)
        return HStack(alignment: .bottom, spacing: 0) {
            ForEach(0..<totalSeconds, id: \.self) { sec in
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(sec)s")
                        .font(.system(size: 10, weight: .medium).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.45))
                    Rectangle()
                        .fill(Color.white.opacity(0.28))
                        .frame(width: 1, height: 8)
                }
                .frame(width: 30 * pixelsPerFrame, alignment: .leading)
            }
        }
    }

    private func clipStripBlock(_ clip: TimelineClip, index: Int) -> some View {
        let isSelected = (selectedClipID ?? project.timeline.first?.id) == clip.id
        let media = project.medias.first(where: { $0.id == clip.mediaID })
        let frames = max(1, clip.estimatedFrames * max(1, clip.repeatCount))
        let width = max(16, min(400, CGFloat(frames) * pixelsPerFrame))
        let seconds = Double(frames) / 30.0
        let effectColor: Color = clip.effect == .glide ? cyanAccent : (clip.effect == .stretch ? purpleAccent : editsYellow)

        return Button {
            selectedClipID = clip.id
        } label: {
            ZStack(alignment: .topLeading) {
                if let poster = media?.poster {
                    Image(uiImage: poster)
                        .resizable()
                        .scaledToFill()
                        .frame(width: width, height: 60)
                        .clipped()
                } else {
                    Color.white.opacity(0.10)
                        .frame(width: width, height: 60)
                }

                LinearGradient(
                    colors: [.black.opacity(0.5), .clear],
                    startPoint: .top,
                    endPoint: .bottom
                )

                VStack(alignment: .leading, spacing: 2) {
                    Text(String(format: "%.1fs", seconds))
                        .font(.system(size: 10, weight: .bold).monospacedDigit())
                        .foregroundStyle(.white)
                    if clip.effect != .copy {
                        Text(clip.effect.title.uppercased())
                            .font(.system(size: 8, weight: .black))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(effectColor)
                            .foregroundStyle(.black)
                            .clipShape(Capsule())
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 5)

                if index > 0 {
                    VStack {
                        Spacer()
                        HStack {
                            Image(systemName: clip.keepKeys ? "key.fill" : "bolt.fill")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(clip.keepKeys ? .yellow : accent)
                                .padding(3)
                                .background(.black.opacity(0.75))
                                .clipShape(Circle())
                            Spacer()
                        }
                        .padding(4)
                    }
                }
            }
            .frame(width: width, height: 60)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(isSelected ? editsYellow : Color.white.opacity(0.15), lineWidth: isSelected ? 2.5 : 0.75)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Bottom Toolbar

    private var bottomToolbar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 24) {
                editsToolButton(title: "Split", icon: "scissors") {
                    splitAtPlayhead()
                }
                .disabled(activeClipInfo == nil)

                editsToolButton(title: "Effects", icon: "sparkles") {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                        showEffectsDrawer = true
                    }
                }
                .disabled(selectedClip == nil)

                editsToolButton(title: "Speed", icon: "gauge.with.dots.needle.33percent") {
                    if let clip = selectedClip {
                        editingClipID = clip.id
                    }
                }
                .disabled(selectedClip == nil)

                if let media = selectedMedia, !media.isImage {
                    editsToolButton(title: "Points", icon: "pin") {
                        pointEffectsMediaID = media.id
                    }
                }

                editsToolButton(title: "Duplicate", icon: "plus.square.on.square") {
                    duplicateSelectedClip()
                }
                .disabled(selectedClip == nil)

                editsToolButton(title: "Delete", icon: "trash") {
                    deleteSelectedClip()
                }
                .disabled(selectedClip == nil)

                PhotosPicker(
                    selection: $pickerItems,
                    maxSelectionCount: 10,
                    matching: .any(of: [.videos, .images])
                ) {
                    VStack(spacing: 5) {
                        Image(systemName: "plus.circle")
                            .font(.system(size: 20, weight: .regular))
                        Text("Add")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .foregroundStyle(.white)
                    .frame(minWidth: 44)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 16)
        }
        .background(Color(white: 0.04).ignoresSafeArea(edges: .bottom))
    }

    private func editsToolButton(title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 20, weight: .regular))
                Text(title)
                    .font(.system(size: 10, weight: .medium))
            }
            .foregroundStyle(.white)
            .frame(minWidth: 44)
        }
    }

    // MARK: - Slide-Up Effects Drawer (with inline tuning sliders so effects actually work!)

    private var effectsDrawer: some View {
        VStack(spacing: 14) {
            Capsule()
                .fill(Color.white.opacity(0.25))
                .frame(width: 38, height: 4)
                .padding(.top, 10)

            HStack {
                Button {
                    applyEffectToAll.toggle()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: applyEffectToAll ? "checkmark.circle.fill" : "circle")
                            .font(.body)
                            .foregroundStyle(applyEffectToAll ? accent : .white.opacity(0.55))
                        Text("Apply effect to all clips")
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.85))
                    }
                }
                Spacer()
                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                        showEffectsDrawer = false
                    }
                } label: {
                    Image(systemName: "checkmark")
                        .font(.body.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                }
            }
            .padding(.horizontal, 18)

            // Inline effect tuning when Glide or Stretch is active
            if let idx = selectedClipIndex {
                if project.timeline[idx].effect == .glide {
                    VStack(spacing: 4) {
                        HStack {
                            Text("Glide melt length")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.75))
                            Spacer()
                            Text("\(project.timeline[idx].duration) frames (\(String(format: "%.1fs", Double(project.timeline[idx].duration) / 30.0)))")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(cyanAccent)
                        }
                        Slider(
                            value: Binding(
                                get: { Double(project.timeline[idx].duration) },
                                set: { project.timeline[idx].duration = Int($0.rounded()) }
                            ),
                            in: 5...240,
                            step: 5
                        )
                        .tint(cyanAccent)
                    }
                    .padding(.horizontal, 18)
                } else if project.timeline[idx].effect == .stretch {
                    VStack(spacing: 4) {
                        HStack {
                            Text("Stretch speed")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.75))
                            Spacer()
                            Text(String(format: "%.2fx", project.timeline[idx].rate))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(purpleAccent)
                        }
                        Slider(value: $project.timeline[idx].rate, in: 0.25...3.0, step: 0.25)
                            .tint(purpleAccent)
                    }
                    .padding(.horizontal, 18)
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    effectCard(
                        title: "Normal",
                        subtitle: "Copy frames",
                        icon: "film",
                        color: .white,
                        isSelected: selectedClip?.effect == .copy
                    ) {
                        applyEffect(.copy)
                    }

                    effectCard(
                        title: "Glide",
                        subtitle: "Pixel melt",
                        icon: "wind",
                        color: cyanAccent,
                        isSelected: selectedClip?.effect == .glide
                    ) {
                        applyEffect(.glide)
                    }

                    effectCard(
                        title: "Stretch",
                        subtitle: "Time smear",
                        icon: "waveform.path.ecg",
                        color: purpleAccent,
                        isSelected: selectedClip?.effect == .stretch
                    ) {
                        applyEffect(.stretch)
                    }

                    effectCard(
                        title: "Mosh Cut",
                        subtitle: "Strip I-frames",
                        icon: "bolt.fill",
                        color: accent,
                        isSelected: selectedClip?.keepKeys == false
                    ) {
                        setKeepKeys(false)
                    }

                    effectCard(
                        title: "Keep Keys",
                        subtitle: "Clean reset",
                        icon: "key.fill",
                        color: editsYellow,
                        isSelected: selectedClip?.keepKeys == true
                    ) {
                        setKeepKeys(true)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 20)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(drawerBG)
                .ignoresSafeArea(edges: .bottom)
        )
    }

    private func effectCard(
        title: String,
        subtitle: String,
        icon: String,
        color: Color,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 8) {
                ZStack {
                    if let poster = selectedMedia?.poster {
                        Image(uiImage: poster)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 92, height: 104)
                            .clipped()
                            .overlay(color.opacity(0.28))
                    } else {
                        color.opacity(0.22)
                            .frame(width: 92, height: 104)
                    }
                    Image(systemName: icon)
                        .font(.title2.weight(.bold))
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.7), radius: 4)
                }
                .frame(width: 92, height: 104)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(isSelected ? editsYellow : Color.white.opacity(0.1), lineWidth: isSelected ? 2.5 : 1)
                )

                VStack(spacing: 1) {
                    Text(title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                    Text(subtitle)
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.5))
                }
            }
        }
        .buttonStyle(.plain)
    }

    // MARK: - Render Overlay

    private var renderOverlay: some View {
        ZStack {
            Color.black.opacity(0.72).ignoresSafeArea()
            VStack(spacing: 16) {
                ProgressView(value: renderProgress)
                    .tint(accent)
                    .frame(width: 200)
                Text("Exporting Mosh… \(Int(renderProgress * 100))%")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.white)
            }
            .padding(28)
            .background(drawerBG)
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
    }

    // MARK: - Actions

    private func pushUndo() {
        undoStack.append(project.timeline)
        redoStack.removeAll()
        if undoStack.count > 30 { undoStack.removeFirst() }
    }

    private func performUndo() {
        guard let previous = undoStack.popLast() else { return }
        redoStack.append(project.timeline)
        project.timeline = previous
        selectedClipID = project.timeline.first?.id
        playheadFrame = min(playheadFrame, Double(max(0, totalFrames - 1)))
        schedulePreviewUpdate(force: true)
    }

    private func performRedo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(project.timeline)
        project.timeline = next
        selectedClipID = project.timeline.first?.id
        playheadFrame = min(playheadFrame, Double(max(0, totalFrames - 1)))
        schedulePreviewUpdate(force: true)
    }

    private func splitAtPlayhead() {
        guard let info = activeClipInfo else { return }
        let idx = info.index
        let clip = info.clip
        guard clip.effect == .copy || clip.effect == .stretch else { return }
        let splitPoint = info.sourceFrame
        guard splitPoint > clip.from && splitPoint < clip.to else { return }

        pushUndo()
        let firstHalf = TimelineClip(
            mediaID: clip.mediaID,
            mediaName: clip.mediaName,
            effect: clip.effect,
            from: clip.from,
            to: splitPoint,
            duration: clip.duration,
            rate: clip.rate,
            repeatCount: 1,
            keepKeys: clip.keepKeys
        )
        let secondHalf = TimelineClip(
            mediaID: clip.mediaID,
            mediaName: clip.mediaName,
            effect: clip.effect,
            from: splitPoint,
            to: clip.to,
            duration: clip.duration,
            rate: clip.rate,
            repeatCount: 1,
            keepKeys: false
        )
        project.timeline.replaceSubrange(idx...idx, with: [firstHalf, secondHalf])
        selectedClipID = secondHalf.id
        project.updatedAt = Date()
    }

    private func applyEffect(_ effect: MoshEffect) {
        pushUndo()
        let indices = applyEffectToAll
            ? Array(project.timeline.indices)
            : (selectedClipIndex.map { [$0] } ?? [])

        for idx in indices {
            let mediaMax = max(1, project.medias.first(where: { $0.id == project.timeline[idx].mediaID })?.frameCount ?? project.timeline[idx].to)
            project.timeline[idx].effect = effect
            switch effect {
            case .copy:
                if project.timeline[idx].to <= project.timeline[idx].from + 1 {
                    project.timeline[idx].to = mediaMax
                }
            case .glide:
                project.timeline[idx].duration = max(15, min(240, project.timeline[idx].duration))
            case .stretch:
                if project.timeline[idx].to <= project.timeline[idx].from + 1 {
                    project.timeline[idx].to = mediaMax
                }
                if project.timeline[idx].rate == 1.0 {
                    project.timeline[idx].rate = 0.5
                }
            }
        }
        playheadFrame = min(playheadFrame, Double(max(0, totalFrames - 1)))
        project.updatedAt = Date()
        schedulePreviewUpdate(force: true)
    }

    private func setKeepKeys(_ keep: Bool) {
        pushUndo()
        if applyEffectToAll {
            for i in project.timeline.indices {
                project.timeline[i].keepKeys = keep
            }
        } else if let idx = selectedClipIndex {
            project.timeline[idx].keepKeys = keep
        }
        project.updatedAt = Date()
    }

    private func duplicateSelectedClip() {
        guard let idx = selectedClipIndex else { return }
        let clip = project.timeline[idx]
        pushUndo()
        let copy = TimelineClip(
            mediaID: clip.mediaID,
            mediaName: clip.mediaName,
            effect: clip.effect,
            from: clip.from,
            to: clip.to,
            duration: clip.duration,
            rate: clip.rate,
            repeatCount: clip.repeatCount,
            keepKeys: false
        )
        project.timeline.insert(copy, at: idx + 1)
        selectedClipID = copy.id
        project.updatedAt = Date()
    }

    private func deleteSelectedClip() {
        guard let clip = selectedClip else { return }
        pushUndo()
        project.timeline.removeAll { $0.id == clip.id }
        selectedClipID = project.timeline.first?.id
        playheadFrame = min(playheadFrame, Double(max(0, totalFrames - 1)))
        project.updatedAt = Date()
        schedulePreviewUpdate(force: true)
    }

    // MARK: - Smooth Playback (wall-clock synced, zero frame drift)

    private func togglePlayback() {
        if isPlaying {
            stopPlayback()
            return
        }
        isPlaying = true
        let startDate = Date()
        let startFrame = playheadFrame >= Double(max(0, totalFrames - 1)) ? 0 : playheadFrame

        playTask = Task {
            while isPlaying && !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 16_666_666) // ~60fps smooth timeline scroll
                let elapsed = Date().timeIntervalSince(startDate)
                let nextFrame = startFrame + elapsed * 30.0
                await MainActor.run {
                    if nextFrame >= Double(max(0, totalFrames - 1)) {
                        playheadFrame = Double(max(0, totalFrames - 1))
                        stopPlayback()
                    } else {
                        playheadFrame = nextFrame
                    }
                }
            }
        }
    }

    private func stopPlayback() {
        isPlaying = false
        playTask?.cancel()
        playTask = nil
    }

    // MARK: - Throttled, Non-Overlapping Preview Decoding (fixes lag!)

    private func schedulePreviewUpdate(force: Bool = false) {
        guard let info = activeClipInfo,
              let media = project.medias.first(where: { $0.id == info.clip.mediaID }) else { return }

        if media.isImage {
            scrubberPreview = media.poster
            return
        }

        let targetFrame = info.sourceFrame
        if !force && targetFrame == lastPreviewFrame && lastLoadedMediaID == media.id {
            return
        }
        if !force && isDecodingPreview {
            return
        }

        if lastLoadedMediaID != media.id, let url = media.sourceURL {
            let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            gen.appliesPreferredTrackTransform = true
            gen.requestedTimeToleranceBefore = CMTime(seconds: 0.12, preferredTimescale: 600)
            gen.requestedTimeToleranceAfter = CMTime(seconds: 0.12, preferredTimescale: 600)
            gen.maximumSize = CGSize(width: 480, height: 854)
            imageGenerator = gen
            lastLoadedMediaID = media.id
            scrubberPreview = media.poster
        }

        guard let gen = imageGenerator else { return }
        lastPreviewFrame = targetFrame
        isDecodingPreview = true
        let time = CMTime(seconds: Double(targetFrame) / Double(max(1, media.fps)), preferredTimescale: 600)

        previewTask?.cancel()
        previewTask = Task {
            defer {
                Task { @MainActor in
                    isDecodingPreview = false
                }
            }
            if let (cg, _) = try? await gen.image(at: time), !Task.isCancelled {
                await MainActor.run {
                    scrubberPreview = UIImage(cgImage: cg)
                }
            }
        }
    }

    private func formatTime(frames: Int) -> String {
        let secs = frames / 30
        let mins = secs / 60
        let rem = secs % 60
        return String(format: "%02d:%02d", mins, rem)
    }

    // MARK: - Import & Render

    private func importPickerItems(_ items: [PhotosPickerItem]) async {
        for item in items {
            let name = "Clip \(project.medias.count + 1)"
            if let movie = try? await item.loadTransferable(type: EditorPickedMovie.self) {
                var media = MediaItem(
                    name: name,
                    isImage: false,
                    sourceURL: movie.url,
                    width: project.preset.width,
                    height: project.preset.height
                )
                media.isConverting = true
                project.medias.append(media)
                await encodeVideoMedia(id: media.id, url: movie.url)
                if let encoded = project.medias.first(where: { $0.id == media.id }), encoded.frameCount > 0 {
                    let clip = TimelineClip(
                        mediaID: encoded.id,
                        mediaName: encoded.name,
                        effect: .copy,
                        from: 0,
                        to: encoded.frameCount,
                        repeatCount: 1,
                        keepKeys: false
                    )
                    project.timeline.append(clip)
                    selectedClipID = clip.id
                }
            } else if let data = try? await item.loadTransferable(type: Data.self),
                      let rawImage = UIImage(data: data) {
                let downscaledImage = H264Encoder.downscaled(rawImage, maxSide: 1920)
                let posterImage = H264Encoder.downscaled(downscaledImage, maxSide: 480)
                let persistedImgURL = ProjectStore.persistImage(downscaledImage)
                var media = MediaItem(
                    name: "Img \(project.medias.count + 1)",
                    isImage: true,
                    sourceURL: persistedImgURL,
                    sourceImage: downscaledImage,
                    poster: posterImage,
                    width: project.preset.width,
                    height: project.preset.height
                )
                media.isConverting = true
                project.medias.append(media)
                await encodeImageMedia(id: media.id, image: downscaledImage)
                if let encoded = project.medias.first(where: { $0.id == media.id }), encoded.frameCount > 0 {
                    let clip = TimelineClip(
                        mediaID: encoded.id,
                        mediaName: encoded.name,
                        effect: .copy,
                        from: 0,
                        to: encoded.frameCount,
                        repeatCount: 1,
                        keepKeys: false
                    )
                    project.timeline.append(clip)
                    selectedClipID = clip.id
                }
            }
        }
        project.updatedAt = Date()
        schedulePreviewUpdate(force: true)
    }

    private func encodeVideoMedia(id: UUID, url: URL) async {
        let targetW = project.preset.width
        let targetH = project.preset.height
        do {
            let result = try await H264Encoder.encodeVideo(
                url: url,
                width: targetW,
                height: targetH,
                onProgress: { progress in
                    Task { @MainActor in
                        if let i = project.medias.firstIndex(where: { $0.id == id }) {
                            project.medias[i].conversionProgress = progress
                        }
                    }
                }
            )
            if let i = project.medias.firstIndex(where: { $0.id == id }) {
                project.medias[i].packets = result.packets
                project.medias[i].formatDescription = result.formatDescription
                project.medias[i].poster = result.poster
                project.medias[i].width = targetW
                project.medias[i].height = targetH
                project.medias[i].isConverting = false
                project.medias[i].conversionProgress = 1
                project.medias[i].conversionError = nil
            }
        } catch {
            if let i = project.medias.firstIndex(where: { $0.id == id }) {
                project.medias[i].isConverting = false
                project.medias[i].conversionError = error.localizedDescription
            }
        }
    }

    private func encodeImageMedia(id: UUID, image: UIImage) async {
        let targetW = project.preset.width
        let targetH = project.preset.height
        do {
            let result = try await H264Encoder.encodeImage(image, width: targetW, height: targetH)
            if let i = project.medias.firstIndex(where: { $0.id == id }) {
                project.medias[i].packets = result.packets
                project.medias[i].formatDescription = result.formatDescription
                project.medias[i].poster = result.poster
                project.medias[i].width = targetW
                project.medias[i].height = targetH
                project.medias[i].isConverting = false
                project.medias[i].conversionProgress = 1
                project.medias[i].conversionError = nil
            }
        } catch {
            if let i = project.medias.firstIndex(where: { $0.id == id }) {
                project.medias[i].isConverting = false
                project.medias[i].conversionError = error.localizedDescription
            }
        }
    }

    private func reprocessAllMedia() async {
        isReprocessing = true
        for media in project.medias {
            if media.width == project.preset.width && media.height == project.preset.height && !media.packets.isEmpty {
                continue
            }
            if let i = project.medias.firstIndex(where: { $0.id == media.id }) {
                project.medias[i].isConverting = true
                project.medias[i].conversionProgress = 0
            }
            if let url = media.sourceURL {
                await encodeVideoMedia(id: media.id, url: url)
            } else if let img = media.sourceImage {
                await encodeImageMedia(id: media.id, image: img)
            }
        }
        isReprocessing = false
        project.updatedAt = Date()
    }

    private func hydrateMissingPacketsIfNeeded() async {
        let needsHydration = project.medias.contains(where: { $0.packets.isEmpty })
        guard needsHydration else { return }
        isReprocessing = true
        for media in project.medias where media.packets.isEmpty {
            if let url = media.sourceURL, FileManager.default.fileExists(atPath: url.path) {
                await encodeVideoMedia(id: media.id, url: url)
            } else if let img = media.sourceImage {
                await encodeImageMedia(id: media.id, image: img)
            }
        }
        isReprocessing = false
        schedulePreviewUpdate(force: true)
    }

    private func renderTimeline() async {
        isRendering = true
        renderProgress = 0
        renderError = nil

        do {
            let url = try await MoshRenderer.render(
                timeline: project.timeline,
                medias: project.medias,
                width: project.preset.width,
                height: project.preset.height,
                onProgress: { progress in
                    Task { @MainActor in
                        renderProgress = progress
                    }
                }
            )
            renderedURL = url
            showPreview = true
        } catch {
            renderError = error.localizedDescription
        }
        isRendering = false
    }
}

private struct EditorPickedMovie: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let copy = ProjectStore.persistVideo(from: received.file)
            return Self(url: copy)
        }
    }
}
