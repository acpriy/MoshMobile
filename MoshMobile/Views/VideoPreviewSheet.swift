import AVKit
import SwiftUI

struct VideoPreviewSheet: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?
    @State private var saveStatus: String?
    @State private var isSaving = false
    @State private var savedSuccessfully = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                if let player {
                    VideoPlayer(player: player)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .stroke(.white.opacity(0.12), lineWidth: 1)
                        )
                        .padding(.horizontal)
                }

                if let saveStatus {
                    Label(saveStatus, systemImage: savedSuccessfully ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(savedSuccessfully ? .green : .orange)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                }

                HStack(spacing: 12) {
                    Button {
                        Task { await saveToPhotos() }
                    } label: {
                        HStack {
                            if isSaving {
                                ProgressView()
                                    .tint(.white)
                            } else {
                                Image(systemName: savedSuccessfully ? "checkmark" : "square.and.arrow.down")
                            }
                            Text(savedSuccessfully ? "Saved" : "Save to Photos")
                        }
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(savedSuccessfully ? Color.green : Color(red: 1.0, green: 0.25, blue: 0.55))
                        .foregroundStyle(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .disabled(isSaving)

                    ShareLink(item: url) {
                        HStack {
                            Image(systemName: "square.and.arrow.up")
                            Text("Share")
                        }
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(Color.white.opacity(0.12))
                        .foregroundStyle(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                }
                .padding(.horizontal)
                .padding(.bottom, 12)
            }
            .padding(.top, 8)
            .background(Color(white: 0.06).ignoresSafeArea())
            .navigationTitle("Rendered Mosh")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                let item = AVPlayerItem(url: url)
                let avPlayer = AVPlayer(playerItem: item)
                NotificationCenter.default.addObserver(
                    forName: .AVPlayerItemDidPlayToEndTime,
                    object: item,
                    queue: .main
                ) { _ in
                    avPlayer.seek(to: .zero)
                    avPlayer.play()
                }
                player = avPlayer
                avPlayer.play()
            }
            .onDisappear {
                player?.pause()
                player = nil
            }
        }
    }

    private func saveToPhotos() async {
        isSaving = true
        saveStatus = nil
        do {
            try await PhotoLibrarySaver.saveVideo(at: url)
            savedSuccessfully = true
            saveStatus = "Saved to your Photos library."
        } catch {
            savedSuccessfully = false
            saveStatus = error.localizedDescription
        }
        isSaving = false
    }
}
