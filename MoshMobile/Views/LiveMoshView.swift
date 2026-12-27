import SwiftUI

struct LiveMoshView: View {
    @State private var engine = LiveMoshEngine()
    @State private var showPreview = false

    private let accent = Color(red: 1.0, green: 0.25, blue: 0.55)
    private let cyanAccent = Color(red: 0.2, green: 0.85, blue: 1.0)

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()

                if let image = engine.previewImage {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .ignoresSafeArea()
                } else {
                    VStack(spacing: 14) {
                        Image(systemName: "camera.metering.unknown")
                            .font(.system(size: 48))
                            .foregroundStyle(accent)
                        Text("Live Datamosh Camera")
                            .font(.title3.weight(.bold))
                        if let msg = engine.statusMessage {
                            Text(msg)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 32)
                        }
                    }
                }

                VStack {
                    Spacer()

                    // Live mosh controls (hold to mosh, release to stop without resetting)
                    HStack(spacing: 8) {
                        holdPad(
                            title: "Glide",
                            color: cyanAccent,
                            active: engine.isGliding,
                            onPress: { engine.isGliding = true },
                            onRelease: { engine.isGliding = false }
                        )

                        holdPad(
                            title: "Stretch",
                            color: .purple,
                            active: engine.isStretching,
                            onPress: { engine.isStretching = true },
                            onRelease: { engine.isStretching = false }
                        )

                        holdPad(
                            title: "Break",
                            color: .orange,
                            active: engine.isBreaking,
                            onPress: { engine.isBreaking = true },
                            onRelease: { engine.isBreaking = false }
                        )

                        moshPad(
                            title: "Reset",
                            color: .green,
                            active: false
                        ) {
                            engine.triggerKeyframe()
                        }
                    }
                    .padding(.horizontal, 16)

                    // Record bar (swap camera positioned on the right, compact)
                    HStack(spacing: 0) {
                        Color.clear
                            .frame(width: 40, height: 40)

                        Spacer()

                        Button {
                            engine.toggleRecording()
                        } label: {
                            ZStack {
                                Circle()
                                    .stroke(.white, lineWidth: 3.5)
                                    .frame(width: 68, height: 68)
                                if engine.isRecording {
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(accent)
                                        .frame(width: 26, height: 26)
                                } else {
                                    Circle()
                                        .fill(accent)
                                        .frame(width: 54, height: 54)
                                }
                            }
                        }
                        .disabled(!engine.isRunning)

                        Spacer()

                        Button {
                            engine.switchCamera()
                        } label: {
                            Image(systemName: "arrow.triangle.2.circlepath.camera")
                                .font(.body.weight(.medium))
                                .foregroundStyle(.white)
                                .frame(width: 40, height: 40)
                                .background(Color.black.opacity(0.55))
                                .clipShape(Circle())
                        }
                        .disabled(!engine.isRunning)
                    }
                    .padding(.horizontal, 28)
                    .padding(.top, 12)
                    .padding(.bottom, 20)
                }
            }
            .navigationTitle("Live Mosh")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .onAppear {
                engine.start()
            }
            .onDisappear {
                engine.stop()
            }
            .onChange(of: engine.recordedURL) { _, url in
                if url != nil {
                    showPreview = true
                }
            }
            .sheet(isPresented: $showPreview) {
                if let url = engine.recordedURL {
                    VideoPreviewSheet(url: url)
                }
            }
        }
    }

    private func holdPad(
        title: String,
        color: Color,
        active: Bool,
        onPress: @escaping () -> Void,
        onRelease: @escaping () -> Void
    ) -> some View {
        Text(title)
            .font(.caption.weight(.bold))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 9)
            .background(active ? color : Color.black.opacity(0.6))
            .foregroundStyle(active ? .black : .white)
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(color.opacity(active ? 1 : 0.45), lineWidth: 1.25)
            )
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        if !active { onPress() }
                    }
                    .onEnded { _ in
                        onRelease()
                    }
            )
    }

    private func moshPad(
        title: String,
        color: Color,
        active: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.bold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 9)
                .background(active ? color : Color.black.opacity(0.6))
                .foregroundStyle(active ? .black : .white)
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(color.opacity(active ? 1 : 0.45), lineWidth: 1.25)
                )
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }
}
