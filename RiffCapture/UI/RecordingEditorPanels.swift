import SwiftUI

enum RecordingEditorTool: String, CaseIterable {
    case clip, audio, score

    var title: String {
        switch self {
        case .clip: "剪辑"
        case .audio: "音轨"
        case .score: "谱面"
        }
    }

    var icon: String {
        switch self {
        case .clip: "scissors"
        case .audio: "waveform"
        case .score: "music.note.list"
        }
    }
}

struct RecordingScoreBarControl: View {
    let value: Int
    let setValue: (Int) -> Void

    var body: some View {
        HStack(spacing: 2) {
            Text("显示小节").font(.subheadline)
            Button { setValue(value - 1) } label: {
                Image(systemName: "minus").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("减少显示小节")
            .accessibilityIdentifier("scoreOverlay.bars.decrease")
            .disabled(value <= RecordingEdit.scoreVisibleBarsRange.lowerBound)
            Text("\(value)")
                .font(.body.monospacedDigit().weight(.semibold))
                .accessibilityIdentifier("scoreOverlay.bars.value")
            Button { setValue(value + 1) } label: {
                Image(systemName: "plus").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("增加显示小节")
            .accessibilityIdentifier("scoreOverlay.bars.increase")
            .disabled(value >= RecordingEdit.scoreVisibleBarsRange.upperBound)
        }
        .fixedSize()
        .buttonStyle(.plain)
    }
}

struct RecordingEditorScoreStyle: View {
    @Binding var edit: RecordingEdit
    let resetPosition: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            transparencyControl("白色背景透明度", opacity: $edit.scoreBackgroundOpacity)
            transparencyControl("音符与文字透明度", opacity: $edit.scoreOverlayOpacity)
            Toggle("柔化谱条两端", isOn: $edit.softensScoreEdges)
            Divider()
            Button("复位谱面位置", systemImage: "arrow.counterclockwise", action: resetPosition)
                .accessibilityIdentifier("scoreOverlay.reset")
        }
        .padding()
        .frame(idealWidth: 300)
        .presentationCompactAdaptation(.popover)
    }

    private func transparencyControl(_ title: String, opacity: Binding<Double>) -> some View {
        let transparency = Binding(get: { 1 - opacity.wrappedValue }, set: { opacity.wrappedValue = 1 - $0 })
        let percent = Int((transparency.wrappedValue * 100).rounded())
        return VStack(alignment: .leading, spacing: 4) {
            Text("\(title) \(percent)%").monospacedDigit()
            Slider(value: transparency, in: 0...1, step: 0.01)
                .accessibilityLabel(title).accessibilityValue("\(percent)%")
        }
    }
}

struct RecordingEditorAudioControls: View {
    let title: String
    var name: String? = nil
    @Binding var gain: Double
    @Binding var offset: Double
    @State private var showingOffset = false

    var body: some View {
        HStack(spacing: 10) {
            Text(title).font(.subheadline.weight(.medium))
            Image(systemName: "speaker.wave.2").foregroundStyle(CapturePalette.secondaryText)
                .accessibilityHidden(true)
            Slider(value: $gain, in: 0...1, step: 0.01)
                .frame(width: 115)
                .accessibilityLabel("\(title)音量")
            Text("\(Int((gain * 100).rounded()))%")
                .font(.caption.monospacedDigit()).foregroundStyle(CapturePalette.secondaryText)
            Button("时间微调", systemImage: "timer") { showingOffset = true }
                .accessibilityLabel("\(title)时间微调")
                .popover(isPresented: $showingOffset) {
                    VStack(alignment: .leading, spacing: 12) {
                        if let name { Text(name).font(.subheadline).lineLimit(2) }
                        Stepper(String(format: "%+.0f ms", offset * 1000),
                                value: $offset, in: RecordingEdit.offsetRange, step: 0.001)
                            .monospacedDigit()
                        Slider(value: $offset, in: RecordingEdit.offsetRange, step: 0.001)
                            .accessibilityLabel("\(title)时间微调")
                        HStack {
                            Text("负值提前，正值延后").font(.caption).foregroundStyle(CapturePalette.secondaryText)
                            Spacer()
                            Button("归零") { offset = 0 }.accessibilityLabel("\(title)微调归零")
                        }
                    }
                    .padding()
                    .frame(idealWidth: 280)
                    .presentationCompactAdaptation(.popover)
                }
        }
    }
}
