import SwiftUI

struct SettingsView: View {
    @ObservedObject var viewModel: ProfileViewModel
    @ObservedObject var sessionViewModel: SessionViewModel
    var sync: JournalSyncController?
    @ObservedObject private var purchaseManager = PurchaseManager.shared
    @ObservedObject private var adConsent = AdConsentManager.shared
    @AppStorage(DrinkVolumeUnit.preferenceKey) private var volumeUnit = DrinkVolumeUnit.imperial
    @State private var name = ""
    @State private var targetText = ""
    @State private var loadedSettings = false
    @State private var showingSaveConfirmation = false
    @State private var showingPurchaseSuccess = false
    @State private var showingDeleteConfirmation = false
    @State private var showingMetricHelp = false

    var body: some View {
        Form {
            if let sync { CloudSettingsSection(sync: sync) }
            Section {
                Toggle("Use metric units", isOn: Binding(
                    get: { volumeUnit == .metric },
                    set: { volumeUnit = $0 ? .metric : .imperial }
                ))
            } header: {
                Text("Measurement units")
            } footer: {
                Text("Choose milliliters (mL) or US fluid ounces (fl oz) for drink amounts on this device. Pace uses US standard drinks in both modes.")
            }
            Section("Optional profile") {
                TextField("Name", text: $name).textContentType(.name)
                Button("Save Profile") { showingSaveConfirmation = viewModel.saveProfile(name: name) }
                if viewModel.profile != nil {
                    Button("Delete Profile", role: .destructive) { showingDeleteConfirmation = true }
                }
                if viewModel.profileImage != nil { Button("Remove Profile Photo", role: .destructive) { viewModel.removeProfilePicture() } }
            }
            if let error = viewModel.storageError { Section { Text(error).foregroundStyle(AppTheme.destructive) } }
            paceTargetSection
            Section("About your log") {
                Button("How pace works") { showingMetricHelp = true }
                Text("Pour Time keeps a copy of your journal on this device. It never sends your journal or profile to the advertising SDK.")
                Text("Advertising may collect device identifiers, approximate location derived from your IP address, ad interactions, and diagnostics. Tracking permission is optional.")
                Link("Privacy Policy", destination: URL(string: "https://pourtime-privacy.wilsocs.chatgpt.site")!)
            }
            if adConsent.privacyOptionsRequired {
                Section("Advertising privacy") {
                    Button("Manage Advertising Privacy") { Task { await adConsent.showPrivacyOptions() } }
                }
            }
            if let error = adConsent.errorMessage {
                Section { Text(error).font(.caption).foregroundStyle(.secondary) }
            }
            Section("Remove Ads") {
                if purchaseManager.hasRemoveAdsPurchase {
                    Label("Ads Removed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                } else {
                    Button {
                        Task {
                            await purchaseManager.purchase()
                            showingPurchaseSuccess = purchaseManager.hasRemoveAdsPurchase
                        }
                    } label: {
                        VStack(spacing: 2) {
                            Text("Remove Ads Forever").bold()
                            if let price = purchaseManager.displayPrice { Text(price).font(.caption).foregroundStyle(.secondary) }
                            else { Text("Loading price…").font(.caption) }
                        }
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .disabled(purchaseManager.isLoading || purchaseManager.displayPrice == nil)
                    Button("Redeem Offer Code") { Task { await purchaseManager.presentOfferCodeRedemption() } }
                        .disabled(purchaseManager.isLoading)
                }
                Button("Restore Purchases") { Task { await purchaseManager.restorePurchases() } }
                    .disabled(purchaseManager.isLoading)
                if let error = purchaseManager.purchaseError { Text(error).font(.caption).foregroundStyle(AppTheme.destructive) }
            }
        }
        .readableForm()
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("Settings").navigationBarTitleDisplayMode(.inline)
        .task {
            guard !loadedSettings else { return }
            loadedSettings = true
            name = viewModel.profile?.name ?? ""
            if let target = sessionViewModel.paceTarget { targetText = DrinkInputParser.text(target) }
        }
        .onChange(of: viewModel.profile?.name) { previous, current in
            if name == (previous ?? "") { name = current ?? "" }
        }
        .onChange(of: sessionViewModel.paceTarget) { previous, current in
            targetText = DrinkInputParser.refreshedPaceTarget(targetText, from: previous, to: current)
        }
        .sheet(isPresented: $showingMetricHelp) { MetricHelpView() }
        .alert("Profile Saved", isPresented: $showingSaveConfirmation) { }
        .alert("Ads Removed", isPresented: $showingPurchaseSuccess) { } message: { Text("Thank you for your support!") }
        .confirmationDialog("Delete Optional Profile?", isPresented: $showingDeleteConfirmation, titleVisibility: .visible) {
            Button("Delete Profile", role: .destructive) { viewModel.deleteProfile(); if viewModel.storageError == nil { name = "" } }
        } message: { Text("This removes your name and photo. Your drink logs and saved sessions remain available.") }
    }

    private var paceTargetSection: some View {
        let target = DrinkInputParser.number(targetText)
        let valid = target.map { $0 >= 0 } ?? false
        return Section {
            TextField("US standard drinks per hour", text: $targetText)
                .keyboardType(.decimalPad)
            if !targetText.isEmpty && !valid {
                Text("Enter zero or a positive number.").font(.caption).foregroundStyle(AppTheme.destructive)
            }
            Button("Save Pace Target") { sessionViewModel.setPaceTarget(target) }
                .disabled(!valid || target == sessionViewModel.paceTarget)
            if sessionViewModel.paceTarget != nil {
                Button("Remove Pace Target", role: .destructive) {
                    targetText = ""
                    sessionViewModel.setPaceTarget(nil)
                }
            }
        } header: {
            Text("Optional pace target")
        } footer: {
            if sessionViewModel.storageError != nil {
                Text("Your log has a storage error. Tap Retry Loading on Home before changing your pace target.")
            } else {
                Text("Your Live Activity shows your target alongside your average pace in US standard drinks per hour.")
            }
        }
        .disabled(sessionViewModel.storageError != nil)
    }
}

private struct CloudSettingsSection: View {
    @ObservedObject var sync: JournalSyncController
    @State private var confirmingRemoval: JournalIdentity?
    @State private var confirmingIdentity: JournalIdentity?
    @State private var confirmingRecovery: JournalIdentity?

    var body: some View {
        Section {
            Toggle("Sync with iCloud", isOn: Binding(get: { sync.enabled }, set: sync.setEnabled))
            Text(sync.status).foregroundStyle(.secondary)
            LabeledContent("Last sync", value: sync.diagnostics.lastSync?.formatted(date: .abbreviated, time: .shortened) ?? "Never")
            if sync.enabled, let identity = sync.identityToConfirm {
                Button("Confirm iCloud Account") { confirmingIdentity = identity }
                    .confirmationDialog("Sync this journal with the current iCloud account?",
                        isPresented: Binding(get: { confirmingIdentity != nil }, set: { if !$0 { confirmingIdentity = nil } }),
                        titleVisibility: .visible, presenting: confirmingIdentity) { observed in
                        Button("Sync with This Account") { sync.confirmIdentity(observed) }
                    } message: { _ in
                        Text("Sync can upload your local logs, history, pace target, name and photo to the iCloud account signed in on this device. Confirm only if this is your account.")
                    }
            } else if sync.enabled, let identity = sync.recoveryToConfirm {
                Button("Recover iCloud Journal") { confirmingRecovery = identity }
                    .confirmationDialog("Restore your journal to iCloud?",
                        isPresented: Binding(get: { confirmingRecovery != nil }, set: { if !$0 { confirmingRecovery = nil } }),
                        titleVisibility: .visible, presenting: confirmingRecovery) { observed in
                        Button("Recover and Sync") { sync.confirmRecovery(observed) }
                    } message: { _ in
                        Text("Pour Time will check for a restored copy, merge changes and deletions, and upload your local journal to this iCloud account. This can recreate data deleted outside Pour Time.")
                    }
            } else if sync.enabled && sync.needsAttention {
                Button("Retry Sync", action: sync.retryNow)
            }
            Button("Remove data from iCloud for this app", role: .destructive) {
                Task { confirmingRemoval = await sync.prepareRemoval() }
            }
            .disabled(sync.preparingRemoval)
            .confirmationDialog("Remove your Pour Time journal from iCloud?",
                isPresented: Binding(get: { confirmingRemoval != nil }, set: { if !$0 { confirmingRemoval = nil } }),
                titleVisibility: .visible, presenting: confirmingRemoval) { identity in
                Button("Remove from iCloud", role: .destructive) { sync.removeFromCloud(confirmedIdentity: identity) }
            } message: { _ in
                Text("This turns off sync and deletes your journal, settings and profile from iCloud. Local copies stay on your devices. Turning sync back on can upload them again.")
            }
        } header: {
            Text("iCloud")
        } footer: {
            Text("Sync keeps your logs, history, pace target, and optional name and photo in your private iCloud account. Turning it off leaves existing data in iCloud.")
        }
        .disabled(sync.removing)
    }
}
