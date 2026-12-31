import ActivityKit
import BackgroundTasks
import OSLog
import UIKit

@MainActor
final class SessionActivityManager {
    static let shared = SessionActivityManager()
    static let refreshID = "com.ZackWilson.BetterBAC.sessionRefresh"

    private typealias SessionActivity = Activity<SessionAttributes>
    private let logger = Logger(subsystem: "com.ZackWilson.BetterBAC", category: "LiveActivity")
    private var pending: Task<Void, Never>?
    private let persistence = PersistenceManager.shared
    private var scheduledRefresh: Date?

    /// Serialize ActivityKit writes so a slow update cannot supersede a later edit or end.
    @discardableResult
    func sync(_ session: LiveSession?, allowStart: Bool = true) -> Task<Void, Never> {
        let previous = pending
        let task = Task {
            await previous?.value
            scheduleRefresh(at: session?.reading.nextRefresh)
            await reconcile(session, allowStart: allowStart)
        }
        pending = task
        return task
    }

    func backgroundRefresh() async {
        scheduledRefresh = nil
        let model = SessionViewModel()
        await sync(model.liveSession, allowStart: false).value
    }

    private func reconcile(_ session: LiveSession?, allowStart: Bool) async {
        let enabled = ActivityAuthorizationInfo().areActivitiesEnabled
        var match: SessionActivity?
        for activity in SessionActivity.activities {
            if enabled, activity.attributes.sessionID == session?.id, match == nil,
               activity.activityState == .active || activity.activityState == .stale {
                match = activity
            } else {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }
        guard enabled, let session else { return }

        let content = ActivityContent(state: session.reading, staleDate: session.reading.nextRefresh)
        if let match {
            if persistence.publishedActivitySessionID != session.id {
                persistence.publishedActivitySessionID = session.id
            }
            await match.update(content)
        } else if allowStart, UIApplication.shared.applicationState == .active {
            // A swipe while the app was terminated leaves no activity to observe on relaunch.
            guard persistence.publishedActivitySessionID != session.id else { return }
            do {
                _ = try SessionActivity.request(attributes: SessionAttributes(sessionID: session.id),
                                                content: content, pushType: nil)
                persistence.publishedActivitySessionID = session.id
            } catch {
                logger.error("Could not start the Live Activity. Will retry on the next refresh.")
            }
        }
    }

    private func scheduleRefresh(at date: Date?) {
        let scheduler = BGTaskScheduler.shared
        guard let date else {
            scheduler.cancel(taskRequestWithIdentifier: Self.refreshID)
            scheduledRefresh = nil
            return
        }
        guard date != scheduledRefresh else { return }
        // iOS chooses when to wake us. The widget's timer and stale date work even
        // if no background runtime is granted.
        let request = BGAppRefreshTaskRequest(identifier: Self.refreshID)
        request.earliestBeginDate = date
        do {
            try scheduler.submit(request)
            scheduledRefresh = date
        } catch {
            logger.debug("Background refresh unavailable. The next foreground refresh will reconcile the session.")
            scheduledRefresh = nil
        }
    }
}
