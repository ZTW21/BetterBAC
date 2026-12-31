import CloudKit
import Combine
import SwiftUI

@main
@MainActor
struct BetterBACApp: App {
    // Versioned so upgrading users see the new meaning of the live metrics.
    @AppStorage("hasAcceptedPacingIntroduction") private var hasAcceptedIntroduction = false
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var sync = JournalSyncController(store: .shared, cloud: CloudKitJournal())

    var body: some Scene {
        WindowGroup {
            Group {
                #if DEBUG
                if let route = QAScreenHost.requestedRoute { QAScreenHost(route: route) }
                else { introductionOrMain }
                #else
                introductionOrMain
                #endif
            }
            .task(id: scenePhase) {
                if scenePhase == .active && hasAcceptedIntroduction { await AdConsentManager.shared.prepare() }
            }
            .task(id: hasAcceptedIntroduction) {
                if scenePhase == .active && hasAcceptedIntroduction { await AdConsentManager.shared.prepare() }
            }
        }
        .backgroundTask(.appRefresh(SessionActivityManager.refreshID)) {
            await refreshInBackground()
        }
    }

    @ViewBuilder
    private var introductionOrMain: some View {
        if hasAcceptedIntroduction {
            Group {
                if sync.checkingFirstLaunch {
                    VStack(spacing: 16) {
                        ProgressView("Checking for your iCloud journal…")
                        Button("Turn Off Sync and Continue") { sync.setEnabled(false) }
                    }
                } else {
                    MainTabView(sync: sync)
                }
            }
            .safeAreaInset(edge: .top) {
                if sync.migrating || (sync.enabled && sync.needsAttention) {
                    HStack {
                        if sync.migrating { ProgressView() }
                        else { Image(systemName: "icloud.slash") }
                        Text(sync.status).font(.caption)
                    }
                    .padding(8).frame(maxWidth: .infinity).background(.bar)
                }
            }
            .onChange(of: scenePhase, initial: true) { _, phase in
                if phase == .active {
                    SessionActivityManager.shared.scheduleJournalRefresh(enabled: false)
                    sync.setForeground(true)
                }
                if phase == .background {
                    sync.setForeground(false)
                    SessionActivityManager.shared.scheduleJournalRefresh(enabled: sync.enabled)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .CKAccountChanged)) { _ in sync.accountChanged() }
            .onReceive(NotificationCenter.default.publisher(for: .NSUbiquityIdentityDidChange)) { _ in sync.accountChanged() }
            .onChange(of: sync.enabled) { _, enabled in
                if !enabled { SessionActivityManager.shared.scheduleJournalRefresh(enabled: false) }
            }
        } else { DisclaimerView(hasAcceptedDisclaimer: $hasAcceptedIntroduction) }
    }

    private func refreshInBackground() async {
        let activity = SessionActivityManager.shared
        await activity.refreshInBackground()
        #if DEBUG
        guard QAScreenHost.requestedRoute == nil else { return }
        #endif
        guard hasAcceptedIntroduction, sync.enabled else { return }
        activity.scheduleJournalRefresh(enabled: true)
        let revision = sync.journalChanged
        await sync.refreshInBackground()
        if sync.journalChanged != revision { await activity.refreshInBackground() }
    }
}
