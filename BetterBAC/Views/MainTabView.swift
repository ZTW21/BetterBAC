import SwiftUI
import Combine

struct MainTabView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var profileViewModel: ProfileViewModel
    @StateObject private var sessionViewModel: SessionViewModel
    private let sync: JournalSyncController?
    private let syncRevision: Int
    private let refreshTimer = Timer.publish(every: 60, on: .main, in: .common).autoconnect()
    @State private var selectedTab = 0

    init(initialTab: Int = 0, profileViewModel: ProfileViewModel? = nil, sessionViewModel: SessionViewModel? = nil,
         sync: JournalSyncController? = nil) {
        self.sync = sync
        syncRevision = sync?.journalChanged ?? 0
        _selectedTab = State(initialValue: initialTab)
        _profileViewModel = StateObject(wrappedValue: profileViewModel ?? ProfileViewModel())
        _sessionViewModel = StateObject(wrappedValue: sessionViewModel ?? SessionViewModel(
            onActivityChange: SessionActivityManager.shared.sync
        ))
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            HomeView(sessionViewModel: sessionViewModel)
                .tabItem { Label("Home", systemImage: "house") }
                .tag(0)
            ProfileView(viewModel: profileViewModel, sessionViewModel: sessionViewModel, sync: sync)
                .tabItem { Label("Profile", systemImage: "person") }
                .tag(1)
        }
        .tint(AppTheme.accent)
        .onReceive(refreshTimer) { time in
            if scenePhase == .active {
                sessionViewModel.refresh(at: time)
                sync?.requestSync()
            }
        }
        .onChange(of: syncRevision) {
            sessionViewModel.reload()
            profileViewModel.loadProfile()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                sessionViewModel.reload()
                profileViewModel.loadProfile()
            } else if phase == .background {
                sessionViewModel.refresh()
            }
        }
    }
}

#Preview { MainTabView(sessionViewModel: SessionViewModel()) }
