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
    private let store = PersistenceManager.shared
    private var current: LiveActivity?
    private var observation: Task<Void, Never>?
    private var pending: Task<Void, Never>?
    private var paceRefresh: Date?
    private var journalRefresh: Date?

    func sync(_ session: SessionActivity?) {
        // Finish any in-flight update or dismissal before reconciling a later edit.
        let previous = pending
        pending = Task {
            await previous?.value
            await reconcile(session)
        }
    }

    func refreshInBackground() async {
        paceRefresh = nil
        guard !Task.isCancelled, !LiveActivity.activities.isEmpty else { return }
        // Re-read the saved log so a delayed task cannot restore an old session.
        do {
            guard let data = try store.loadExistingData() else { return }
            let now = Date()
            let metrics = SessionMetricsCalculator.metrics(drinks: data.drinks, at: now)
            sync(SessionActivity(sessionID: data.activeSessionID, metrics: metrics, paceTarget: data.paceTarget, at: now))
            await pending?.value
        } catch {
            logger.error("Unable to load session for background refresh")
        }
    }

    private func scheduleRefresh(at date: Date?) {
        paceRefresh = UIApplication.shared.applicationState == .background ? date : nil
        scheduleNextRefresh()
    }

    func scheduleJournalRefresh(enabled: Bool) {
        if UIApplication.shared.applicationState == .active { paceRefresh = nil }
        journalRefresh = enabled ? Date().addingTimeInterval(15 * 60) : nil
        scheduleNextRefresh()
    }

    // iOS allows one pending app refresh request. Preserve the earlier deadline
    // when a Live Activity update and a journal sync both need background time.
    private func scheduleNextRefresh() {
        guard let date = [paceRefresh, journalRefresh].compactMap({ $0 }).min() else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.refreshID)
            return
        }
        // iOS chooses the actual delivery time. ActivityKit marks older readings stale.
        let request = BGAppRefreshTaskRequest(identifier: Self.refreshID)
        request.earliestBeginDate = date
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            logger.info("Background app refresh unavailable")
        }
    }

    private func track(_ activity: LiveActivity?) {
        guard current?.id != activity?.id else { return }
        observation?.cancel()
        current = activity
        guard let activity else { return }
        let id = activity.attributes.sessionID
        store.recordActivity(.presented, for: id)
        observation = Task { [weak self] in
            for await state in activity.activityStateUpdates {
                guard !Task.isCancelled, self?.current?.id == activity.id else { return }
                self?.recordTermination(state, for: id)
            }
        }
    }

    private func recordTermination(_ state: ActivityState, for id: UUID) {
        switch state {
        case .ended: store.recordActivity(.expired, for: id)
        case .dismissed: store.recordActivity(.dismissed, for: id)
        default: break
        }
    }

    private func reconcile(_ session: SessionActivity?) async {
        let enabled = ActivityAuthorizationInfo().areActivitiesEnabled
        let activities = LiveActivity.activities
        let live = activities.first {
            $0.attributes.sessionID == session?.sessionID &&
                ($0.activityState == .active || $0.activityState == .stale)
        }
        if !enabled, let live {
            store.recordActivity(.authorizationDisabled, for: live.attributes.sessionID)
        }
        // A foreground refresh can arrive before the state update stream catches up.
        if live == nil, let session {
            let previous = current?.attributes.sessionID == session.sessionID ? current :
                activities.first { $0.attributes.sessionID == session.sessionID }
            if let previous { recordTermination(previous.activityState, for: session.sessionID) }
        }
        let matching = enabled ? live : nil
        track(matching)
        for activity in activities where activity.id != matching?.id {
            await activity.end(nil, dismissalPolicy: .immediate)
        }

        guard enabled, let session else {
            scheduleRefresh(at: nil)
            return
        }
        let content = ActivityContent(state: session.state, staleDate: session.state.staleDate)
        if let matching {
            await matching.update(content)
            scheduleRefresh(at: content.staleDate)
            return
        }

        guard UIApplication.shared.applicationState == .active,
              store.canStartActivity(for: session) else { return }
        do {
            let activity = try LiveActivity.request(
                attributes: SessionActivityAttributes(sessionID: session.sessionID),
                content: content,
                pushType: nil
            )
            track(activity)
        } catch {
            logger.error("Unable to start session Live Activity: \(error.localizedDescription, privacy: .private)")
        }
    }
}
