import ActivityKit
import BackgroundTasks
import OSLog
import UIKit

@MainActor
final class SessionActivityManager {
    static let shared = SessionActivityManager()
    nonisolated static let refreshID = "com.ZackWilson.BetterBAC.refreshSessionPace"
    private typealias LiveActivity = Activity<SessionActivityAttributes>
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "PourTime", category: "LiveActivity")
    private var current: LiveActivity?
    private var pending: Task<Void, Never>?

    func sync(_ session: SessionActivity?) {
        // Finish any in-flight update or dismissal before reconciling a later edit.
        let previous = pending
        pending = Task {
            await previous?.value
            await reconcile(session)
        }
    }

    func refreshInBackground() async {
        guard !Task.isCancelled, !LiveActivity.activities.isEmpty else { return }
        // Re-read the saved log so a delayed task cannot restore an old session.
        let store = PersistenceManager.shared
        do {
            guard let data = try store.loadExistingData() else { return }
            let now = Date()
            let metrics = SessionMetricsCalculator.metrics(drinks: data.drinks, at: now)
            sync(SessionActivity(sessionID: data.activeSessionID, metrics: metrics, paceTarget: store.paceTarget, at: now))
            await pending?.value
        } catch {
            logger.error("Unable to load session for background refresh")
        }
    }

    private func scheduleRefresh(at date: Date?) {
        guard let date, UIApplication.shared.applicationState == .background else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.refreshID)
            return
        }
        // iOS chooses the actual delivery time. ActivityKit marks older readings stale.
        let request = BGAppRefreshTaskRequest(identifier: Self.refreshID)
        request.earliestBeginDate = date
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            logger.info("Background pace refresh unavailable")
        }
    }

    private func reconcile(_ session: SessionActivity?) async {
        let enabled = ActivityAuthorizationInfo().areActivitiesEnabled
        var matching: LiveActivity?
        for activity in LiveActivity.activities {
            if enabled, activity.attributes.sessionID == session?.sessionID, matching == nil,
               activity.activityState == .active || activity.activityState == .stale {
                matching = activity
            } else {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }

        guard enabled, let session else {
            scheduleRefresh(at: nil)
            current = nil
            return
        }
        let content = ActivityContent(state: session.state, staleDate: session.state.staleDate)
        if let matching {
            current = matching
            await matching.update(content)
            scheduleRefresh(at: content.staleDate)
            return
        }

        // Respect a swipe to dismiss during this session, including on timer ticks.
        if current?.attributes.sessionID == session.sessionID, current?.activityState == .dismissed { return }
        guard UIApplication.shared.applicationState == .active else { return }
        do {
            current = try LiveActivity.request(
                attributes: SessionActivityAttributes(sessionID: session.sessionID),
                content: content,
                pushType: nil
            )
        } catch {
            logger.error("Unable to start session Live Activity: \(error.localizedDescription, privacy: .private)")
        }
    }
}
