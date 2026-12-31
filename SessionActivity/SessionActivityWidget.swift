import ActivityKit
import SwiftUI
import WidgetKit

@main
struct SessionActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: SessionAttributes.self) { context in
            summary(context)
                .activityBackgroundTint(.black)
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.bottom) {
                    summary(context)
                }
            } compactLeading: {
                compact(context)
            } compactTrailing: {
                EmptyView()
            } minimal: {
                compact(context)
            }
            .keylineTint(.teal)
        }
    }

    @ViewBuilder
    private func summary(_ context: ActivityViewContext<SessionAttributes>) -> some View {
        if context.isStale {
            Label("BAC update pending", systemImage: "clock.arrow.circlepath")
                .foregroundStyle(.white).padding()
        } else {
            BACSummary(reading: context.state)
                .dynamicTypeSize(...DynamicTypeSize.large)
        }
    }

    @ViewBuilder
    private func compact(_ context: ActivityViewContext<SessionAttributes>) -> some View {
        if context.isStale {
            Image(systemName: "clock.arrow.circlepath").accessibilityLabel("BAC update pending")
        } else {
            BACValue(reading: context.state).font(.caption.bold())
        }
    }
}
