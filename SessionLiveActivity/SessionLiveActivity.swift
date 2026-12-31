import ActivityKit
import SwiftUI
import WidgetKit

@main
struct SessionLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: SessionActivityAttributes.self) { context in
            let display = SessionDisplay(context)
            VStack(spacing: 10) {
                HStack {
                    display.title
                    Spacer()
                    display.elapsed
                }
                display.metrics
            }
            .padding()
            .background(LinearGradient(colors: [.teal.opacity(0.25), .clear],
                                       startPoint: .topLeading, endPoint: .bottomTrailing))
            .activityBackgroundTint(Color(red: 0.051, green: 0.106, blue: 0.165))
            .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            let display = SessionDisplay(context)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { display.title }
                DynamicIslandExpandedRegion(.trailing) { display.elapsed }
                DynamicIslandExpandedRegion(.bottom) { display.metrics }
            } compactLeading: {
                Label("\(context.state.drinkCount)", systemImage: "drop.fill")
                    .labelStyle(.titleAndIcon)
                    .font(.caption.bold()).foregroundStyle(.teal)
                    .accessibilityLabel("\(context.state.drinkCount) drinks")
                    .privacySensitive()
            } compactTrailing: {
                display.compactPace
            } minimal: {
                Text(context.state.drinkCount, format: .number)
                    .font(.caption.bold()).foregroundStyle(.teal)
                    .accessibilityLabel("\(context.state.drinkCount) drinks")
                    .privacySensitive()
            }
            .keylineTint(.teal)
        }
    }
}

private struct SessionDisplay {
    let state: SessionActivity.State
    let isStale: Bool
    let renderedAt: Date

    init(_ context: ActivityViewContext<SessionActivityAttributes>) {
        state = context.state
        isStale = context.isStale
        renderedAt = max(context.state.updatedAt, Date())
    }

    private var pace: String {
        state.pace(at: renderedAt).formatted(.number.precision(.fractionLength(1)))
    }

    private var readingTime: String {
        renderedAt.formatted(date: .omitted, time: .shortened)
    }

    var title: some View {
        Label {
            Text("Pour Time").foregroundStyle(.white)
        } icon: {
            Image(systemName: "drop.fill").foregroundStyle(.teal)
        }
        .font(.headline).fontDesign(.rounded).lineLimit(1).minimumScaleFactor(0.7)
    }

    var elapsed: some View {
        HStack(spacing: 4) {
            Image(systemName: "timer").foregroundStyle(.teal)
                .accessibilityLabel("Session elapsed time")
            Text(state.firstDrinkTime, style: .timer)
                .multilineTextAlignment(.trailing)
                .frame(width: 96)
        }
        .font(.headline).fontDesign(.rounded).monospacedDigit().foregroundStyle(.white)
        .lineLimit(1).minimumScaleFactor(0.7)
        .accessibilityElement(children: .combine)
        .privacySensitive()
    }

    var metrics: some View {
        VStack(spacing: 4) {
            HStack {
                metric("Drinks", value: state.drinkCount.formatted())
                Spacer()
                metric("Avg pace", value: pace)
                if let target = state.paceTarget {
                    Spacer()
                    metric("Target", value: target.formatted(.number.precision(.fractionLength(1...3))))
                }
            }
            HStack {
                if isStale { Text("As of \(readingTime)") }
                Spacer()
                Text("US std drinks/hr")
            }
            .font(.caption).foregroundStyle(.white.opacity(0.85))
        }
        .lineLimit(1).minimumScaleFactor(0.7)
        .privacySensitive()
    }

    private func metric(_ name: LocalizedStringKey, value: String) -> some View {
        VStack(spacing: 2) {
            Text(name).font(.caption).foregroundStyle(.white.opacity(0.85))
            Text(value).font(.title2.bold()).fontDesign(.rounded).monospacedDigit().foregroundStyle(.white)
        }
        .accessibilityElement(children: .combine)
    }

    var compactPace: some View {
        HStack(spacing: 2) {
            if isStale { Image(systemName: "clock") }
            Text("\(pace)/h")
        }
        .font(.caption.bold()).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(pace) US standard drinks per hour at \(readingTime)")
        .privacySensitive()
    }
}
