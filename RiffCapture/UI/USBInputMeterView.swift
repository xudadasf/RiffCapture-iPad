import SwiftUI

struct USBInputMeterView: View {
    @ObservedObject var meter: USBInputMeter

    var body: some View {
        USBInputMeterDisplay(reading: meter.reading)
    }
}

struct USBInputMeterDisplay: View {
    let reading: USBInputMeterReading?
    @ScaledMetric(relativeTo: .caption2) private var labelWidth: CGFloat = 13
    @ScaledMetric(relativeTo: .caption2) private var scaleHeight: CGFloat = 13

    init(reading: USBInputMeterReading?) {
        self.reading = reading
    }

    private var isMono: Bool { reading != nil && reading?.rightDB == nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text("输入电平").font(.caption.weight(.semibold))
                Spacer(minLength: 0)
                Text(reading.map { "峰值 " + decibels(max($0.leftPeakDB, $0.rightPeakDB ?? $0.leftPeakDB)) + " dBFS" }
                     ?? "等待采样")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(CapturePalette.secondaryText)
            }
            lane(isMono ? "M" : "L", level: reading?.leftDB, peak: reading?.leftPeakDB)
            if !isMono { lane("R", level: reading?.rightDB, peak: reading?.rightPeakDB) }
            Canvas { context, size in
                let ticks = size.width < 17 * scaleHeight ? [-60, -24, 0] : [-60, -36, -18, -6, 0]
                for db in ticks {
                    let label = Text(db == 0 ? "0" : "−\(-db)")
                        .font(.system(size: scaleHeight * 0.8, design: .monospaced))
                        .foregroundColor(CapturePalette.secondaryText)
                    context.draw(label, at: CGPoint(x: position(Double(db), in: size.width), y: size.height / 2),
                                 anchor: db == -60 ? .leading : db == 0 ? .trailing : .center)
                }
            }
            .frame(height: scaleHeight)
            .padding(.leading, labelWidth + 5)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("USB 输入电平")
        .accessibilityValue(Text(spokenLevels))
        .accessibilityAddTraits(.updatesFrequently)
        .accessibilityIdentifier("capture.usbInputMeter")
    }

    private func lane(_ label: String, level: Double?, peak: Double?) -> some View {
        HStack(spacing: 5) {
            Text(label)
                .font(.system(.caption2, design: .monospaced).weight(.semibold))
                .foregroundStyle(CapturePalette.secondaryText)
                .frame(width: labelWidth, alignment: .leading)
            Canvas { context, size in
                let width = size.width / 30
                let end = position(level ?? -60, in: size.width)
                for segment in 0..<30 {
                    let start = CGFloat(segment) * width
                    let rect = CGRect(x: start, y: 0, width: max(0, width - 1), height: size.height)
                    context.fill(Path(rect), with: .color(CapturePalette.canvas))
                    let litWidth = min(rect.width, end - start)
                    guard litWidth > 0 else { continue }
                    let color: Color = segment < 21 ? CapturePalette.accent : segment < 27 ? .yellow : .orange
                    context.fill(Path(CGRect(x: start, y: 0, width: litWidth, height: size.height)), with: .color(color))
                }
                if let peak, peak > -60 {
                    let x = max(0, min(size.width - 2, position(peak, in: size.width) - 1))
                    context.fill(Path(CGRect(x: x, y: 0, width: 2, height: size.height)), with: .color(.white))
                }
            }
            .frame(height: 8)
        }
    }

    private func position(_ db: Double, in width: CGFloat) -> CGFloat {
        CGFloat(min(1, max(0, (db + 60) / 60))) * width
    }

    private func decibels(_ value: Double) -> String {
        if value <= -60 { return "≤−60" }
        if value > -0.1 && value < 0 { return ">−0.1" }
        return String(format: "%.1f", value).replacingOccurrences(of: "-", with: "−")
    }

    private var spokenLevels: String {
        guard let reading else { return "等待 USB 输入采样" }
        func channel(_ label: String, _ db: Double, _ peak: Double) -> String {
            "\(label)均方根 \(decibels(db)) dBFS，保持峰值 \(decibels(peak)) dBFS"
        }
        if let right = reading.rightDB, let rightPeak = reading.rightPeakDB {
            return channel("左声道", reading.leftDB, reading.leftPeakDB) + "。" + channel("右声道", right, rightPeak)
        }
        return channel("单声道", reading.leftDB, reading.leftPeakDB)
    }
}
