import SwiftUI
import ActivityKit

struct SettingsView: View {
    @ObservedObject var viewModel: ProfileViewModel
    @ObservedObject private var purchaseManager = PurchaseManager.shared
    @ObservedObject private var adConsent = AdConsentManager.shared
    @State private var name = ""
    @State private var loadedName = false
    @State private var showingSaveConfirmation = false
    @State private var showingPurchaseSuccess = false
    @State private var showingDeleteConfirmation = false
    @State private var showingMetricHelp = false
    @State private var kilograms = ""
    @State private var distribution: BACSettings.Distribution?

    var body: some View {
        Form {
            Section("Optional profile") {
                TextField("Name", text: $name).textContentType(.name)
                Button("Save Profile") { showingSaveConfirmation = viewModel.saveProfile(name: name) }
                if viewModel.profile != nil {
                    Button("Delete Profile", role: .destructive) { showingDeleteConfirmation = true }
                }
                if viewModel.profileImage != nil { Button("Remove Profile Photo", role: .destructive) { viewModel.removeProfilePicture() } }
            }
            if let error = viewModel.storageError { Section { Text(error).foregroundStyle(AppTheme.destructive) } }
            estimateSettings
            Section("About your log") {
                Button("How pace works") { showingMetricHelp = true }
                Text("Drink logs, your optional name, and your profile photo are stored locally. Pourtime does not send these records to the advertising SDK.")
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
            guard !loadedName else { return }
            loadedName = true
            name = viewModel.profile?.name ?? ""
            loadEstimateSettings()
        }
        .onChange(of: viewModel.profile?.bacSettings) { _, _ in loadEstimateSettings() }
        .sheet(isPresented: $showingMetricHelp) { MetricHelpView() }
        .alert("Profile Saved", isPresented: $showingSaveConfirmation) { }
        .alert("Ads Removed", isPresented: $showingPurchaseSuccess) { } message: { Text("Thank you for your support!") }
        .confirmationDialog("Delete Optional Profile?", isPresented: $showingDeleteConfirmation, titleVisibility: .visible) {
            Button("Delete Profile", role: .destructive) { viewModel.deleteProfile(); if viewModel.storageError == nil { name = "" } }
        } message: { Text("This removes your name, photo and estimate settings. Your drink logs and saved sessions remain available.") }
    }

    private var estimateSettings: some View {
        Section("BAC estimates & Live Activity") {
            Text("Optional. Show estimates on Home, the Lock Screen and Dynamic Island. Others may see them while your phone is locked. Pour Time stores your inputs locally.")
            TextField("Body weight (kg)", text: $kilograms)
                .keyboardType(.decimalPad)
                .accessibilityLabel("Body weight in kilograms")
            if !kilograms.isEmpty, !BACSettings.weightRange.contains(DrinkInputParser.number(kilograms) ?? 0) {
                Text("Enter a weight between 20 and 500 kg.").foregroundStyle(AppTheme.destructive)
            }
            Picker("Widmark factor", selection: $distribution) {
                Text("Select").tag(BACSettings.Distribution?.none)
                Text("Female (0.55)").tag(Optional(BACSettings.Distribution.female))
                Text("Male (0.68)").tag(Optional(BACSettings.Distribution.male))
            }
            Text("This model assumes immediate absorption and a drop of 0.015 percentage points per hour. Actual BAC and sober time can differ significantly. Never use these estimates to decide whether to drive.")
            Text("Enabling estimates automatically saves the current and future logs with alcohol at estimated zero. Background updates can be delayed.")
            if !ActivityAuthorizationInfo().areActivitiesEnabled {
                Text("Live Activities are unavailable or disabled in iOS Settings. Estimates can still appear on Home.")
            }
            Button(viewModel.profile?.bacSettings == nil ? "Enable Estimates" : "Update Estimates") {
                if let draft { viewModel.saveBACSettings(draft) }
            }
            .disabled(draft == nil || draft == viewModel.profile?.bacSettings)
            if viewModel.profile?.bacSettings != nil {
                Button("Turn Off & Remove Estimate Inputs", role: .destructive) {
                    viewModel.saveBACSettings(nil)
                }
            }
        }
    }

    private var draft: BACSettings? {
        guard let weight = DrinkInputParser.number(kilograms), let distribution else { return nil }
        let settings = BACSettings(kilograms: weight, distribution: distribution)
        return settings.isValid ? settings : nil
    }

    private func loadEstimateSettings() {
        let settings = viewModel.profile?.bacSettings
        kilograms = settings.map { DrinkInputParser.text($0.kilograms) } ?? ""
        distribution = settings?.distribution
    }
}
