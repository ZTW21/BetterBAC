import SwiftUI
import Combine

struct MainTabView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var profileViewModel: ProfileViewModel
    @StateObject private var sessionViewModel: SessionViewModel
    private let refreshTimer = Timer.publish(every: 60, on: .main, in: .common).autoconnect()
    private let managesActivity: Bool
    @State private var selectedTab = 0

    init(initialTab: Int = 0, profileViewModel: ProfileViewModel? = nil, sessionViewModel: SessionViewModel? = nil) {
        managesActivity = sessionViewModel == nil
        _selectedTab = State(initialValue: initialTab)
        _profileViewModel = StateObject(wrappedValue: profileViewModel ?? ProfileViewModel())
        _sessionViewModel = StateObject(wrappedValue: sessionViewModel ?? SessionViewModel())
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            HomeView(sessionViewModel: sessionViewModel)
                .tabItem { Label("Home", systemImage: "house") }
                .tag(0)
            ProfileView(viewModel: profileViewModel, sessionViewModel: sessionViewModel)
                .tabItem { Label("Profile", systemImage: "person") }
                .tag(1)
        }
        .tint(AppTheme.accent)
        .onReceive(refreshTimer) { time in
            if scenePhase == .active { sessionViewModel.refresh(at: time) }
        }
        .onChange(of: profileViewModel.profile?.bacSettings) { _, _ in
            sessionViewModel.reload()
        }
        .onChange(of: sessionViewModel.liveSession, initial: true) { _, session in
            if managesActivity { SessionActivityManager.shared.sync(session) }
        }
        .task(id: scenePhase == .active ? sessionViewModel.liveSession?.reading.nextRefresh : nil) {
            guard scenePhase == .active, let next = sessionViewModel.liveSession?.reading.nextRefresh else { return }
            do {
                try await Task.sleep(for: .seconds(max(0, next.timeIntervalSinceNow)))
                sessionViewModel.refresh()
            } catch { /* A session edit or phase change cancelled the previous deadline. */ }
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

#Preview { MainTabView() }
