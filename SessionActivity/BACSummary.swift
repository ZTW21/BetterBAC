import Charts
import SwiftUI

struct BACValue: View {
    let reading: BACReading

    private var tint: Color {
        switch reading.band {
        case .low: .mint
        case .medium: .orange
        case .high: Color(red: 1, green: 0.44, blue: 0.44)
        }
    }

    var body: some View {
        Text("\(reading.displayPercent, specifier: "%.3f")%")
            .monospacedDigit()
            .foregroundStyle(tint)
            .contentTransition(.numericText(value: reading.displayPercent))
            .lineLimit(1)
            .minimumScaleFactor(0.5)
            .accessibilityLabel("Estimated BAC \(reading.displayPercent, specifier: "%.3f") percent")
    }
}

/// Shared by Home, the Lock Screen and the expanded Dynamic Island.
struct BACSummary: View {
    let reading: BACReading

    var body: some View {
        VStack(spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Estimated BAC").font(.caption)
                    BACValue(reading: reading).font(.system(.title2, design: .rounded, weight: .bold))
                }
                Spacer(minLength: 6)
                VStack(alignment: .trailing, spacing: 2) {
                    Text("Est. zero BAC at \(reading.soberTime, format: soberTimeFormat)")
                        .font(.subheadline.bold()).minimumScaleFactor(0.8)
                    Text(timerInterval: reading.asOf...reading.soberTime, countsDown: true)
                        .monospacedDigit().font(.caption)
                }
                .multilineTextAlignment(.trailing)
            }
            graph.frame(height: 42)
            HStack {
                Text("As of \(reading.asOf, style: .time)")
                Spacer()
                Text("Never use to decide to drive")
            }
            .font(.caption2)
            .foregroundStyle(.white.opacity(0.85))
        }
        .foregroundStyle(.white)
        .padding(12)
        .background(LinearGradient(colors: [Color(red: 0.02, green: 0.19, blue: 0.21), .black],
                                   startPoint: .topLeading, endPoint: .bottomTrailing))
    }

    private var soberTimeFormat: Date.FormatStyle {
        Calendar.current.isDate(reading.asOf, inSameDayAs: reading.soberTime)
            ? .dateTime.hour().minute()
            : .dateTime.month().day().hour().minute()
    }

    private var graph: some View {
        Chart {
            ForEach(Array(reading.history.enumerated()), id: \.offset) { _, point in
                AreaMark(x: .value("Time", point.time), y: .value("BAC", point.percent), stacking: .unstacked)
                    .foregroundStyle(.teal.opacity(0.2))
                LineMark(x: .value("Time", point.time), y: .value("BAC", point.percent), series: .value("Segment", "History"))
                    .foregroundStyle(.teal)
            }
            AreaMark(x: .value("Time", reading.asOf), y: .value("BAC", reading.percent), stacking: .unstacked)
                .foregroundStyle(.teal.opacity(0.2))
            LineMark(x: .value("Time", reading.asOf), y: .value("BAC", reading.percent), series: .value("Segment", "History"))
                .foregroundStyle(.teal)
            PointMark(x: .value("Time", reading.asOf), y: .value("BAC", reading.percent))
                .foregroundStyle(.white)
            ForEach([reading.asOf, reading.soberTime], id: \.self) { date in
                LineMark(x: .value("Time", date), y: .value("BAC", date == reading.asOf ? reading.percent : 0),
                         series: .value("Segment", "Projection"))
                    .foregroundStyle(.mint)
                    .lineStyle(StrokeStyle(lineWidth: 2, dash: [4, 3]))
            }
        }
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .accessibilityLabel("Recent estimated BAC and projection to zero")
    }
}
