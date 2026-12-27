import SwiftUI

struct ClipEditorSheet: View {
    @Binding var clip: TimelineClip
    let maxFrameCount: Int
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Effect") {
                    Picker("Mosh Effect", selection: $clip.effect) {
                        ForEach(MoshEffect.allCases) { effect in
                            Label(effect.title, systemImage: effect.systemImage)
                                .tag(effect)
                        }
                    }
                    .pickerStyle(.segmented)

                    Text(clip.effect.summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Frame Range") {
                    Stepper(
                        "Start frame: \(clip.from)",
                        value: $clip.from,
                        in: 0...max(0, maxFrameCount - 1)
                    )
                    if clip.effect != .glide {
                        Stepper(
                            "End frame: \(clip.to)",
                            value: $clip.to,
                            in: min(maxFrameCount, clip.from + 1)...max(1, maxFrameCount)
                        )
                    } else {
                        Stepper(
                            "Glide length: \(clip.duration) frames",
                            value: $clip.duration,
                            in: 1...300,
                            step: 5
                        )
                    }

                    if clip.effect == .stretch {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("Speed rate")
                                Spacer()
                                Text(String(format: "%.2fx", clip.rate))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                            Slider(value: $clip.rate, in: 0.25...3.0, step: 0.25)
                        }
                    }
                }

                Section("Datamosh Options") {
                    Stepper("Repeat clip: \(clip.repeatCount)×", value: $clip.repeatCount, in: 1...20)
                    Toggle("Keep keyframes (I-frames)", isOn: $clip.keepKeys)
                    Text("When off, keyframes are stripped so this clip's motion vectors smear directly onto the previous clip.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle(clip.mediaName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .onChange(of: clip.from) { _, newValue in
                if clip.to <= newValue {
                    clip.to = min(max(1, maxFrameCount), newValue + 1)
                }
            }
        }
    }
}
