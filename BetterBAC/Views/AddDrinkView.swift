import SwiftUI

struct AddDrinkView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var viewModel: SessionViewModel
    private let existingDrink: Drink?
    private let sessionID: UUID?
    @State private var selectedType: DrinkType
    @State private var servingInput: DrinkServingInput
    @State private var consumptionTime: Date
    @State private var timeWasEdited = false
    @State private var barcode: DrinkBarcode?
    @State private var showingScanner = false
    @State private var pendingScan: DrinkBarcode?
    @State private var showingDeleteConfirmation = false

    init(viewModel: SessionViewModel, drink: Drink? = nil, sessionID: UUID? = nil) {
        self.viewModel = viewModel
        existingDrink = drink
        self.sessionID = sessionID ?? viewModel.activeSessionID
        _selectedType = State(initialValue: drink?.type ?? .beer)
        _servingInput = State(initialValue: DrinkServingInput(
            amountText: Self.inputText(drink?.amountOz ?? DrinkType.beer.defaultAmount),
            abvText: Self.inputText(drink?.abvPercent ?? DrinkType.beer.defaultABV)
        ))
        _consumptionTime = State(initialValue: drink?.timestamp ?? Date())
        _barcode = State(initialValue: drink?.barcode)
    }

    var body: some View {
        let conflict = viewModel.editConflict(for: existingDrink, sessionID: sessionID)
        NavigationStack {
            Form {
                if let barcode {
                    Section {
                        Label(barcode.rawValue, systemImage: "barcode")
                        Button("Remove Barcode from Drink") { self.barcode = nil }
                    } footer: {
                        Text("Check the type, serving size and ABV. Future scans reuse the most recent serving saved for this barcode.")
                    }
                } else if existingDrink == nil {
                    Section {
                        Button("Scan Barcode", systemImage: "barcode.viewfinder") { showingScanner = true }
                            .disabled(viewModel.storageError != nil)
                    } footer: {
                        Text("Scan to log your last serving automatically. For a new barcode, enter the drink details once.")
                    }
                }
                Section("Drink Type") {
                    Picker("Type", selection: $selectedType) {
                        ForEach(DrinkType.allCases, id: \.self) { type in
                            Label(type.rawValue, systemImage: AppTheme.icon(for: type)).tag(type)
                        }
                    }
                    .onChange(of: selectedType) { _, type in
                        servingInput.typeChanged(to: type, barcode: barcode)
                    }
                }
                Section("Amount (US fl oz)") {
                    TextField("Amount in ounces", text: $servingInput.amountText)
                        .keyboardType(.decimalPad)
                        .accessibilityLabel("Amount, in US fluid ounces")
                    Text("Common: \(selectedType.defaultAmount, specifier: "%.1f") oz")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("ABV (%)") {
                    TextField("ABV percentage", text: $servingInput.abvText)
                        .keyboardType(.decimalPad)
                        .accessibilityLabel("Alcohol by volume, percent")
                    Text("Enter 0% for an alcohol-free drink.").font(.caption).foregroundStyle(.secondary)
                }
                Section("Time consumed") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Consumed at")
                        DatePicker("Consumed at", selection: timeSelection, in: ...Date(), displayedComponents: [.date, .hourAndMinute])
                            .labelsHidden()
                    }
                    Text("Use the actual time you had the drink, even if you log it later.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section { Button("Use Common Values", action: useDefaults) }
                if let error = viewModel.storageError {
                    Section { Text(error).foregroundStyle(AppTheme.destructive) }
                }
                Section {
                    if !isValidInput {
                        Text("Enter an amount greater than zero, an ABV from 0–100%, and a time that is not in the future.")
                            .font(.caption).foregroundStyle(AppTheme.destructive)
                    }
                    if existingDrink != nil && conflict == nil {
                        Button("Delete Drink", role: .destructive) { showingDeleteConfirmation = true }
                    }
                }
            }
            .readableForm()
            .safeAreaInset(edge: .top) {
                if let conflict {
                    Text(conflict).foregroundStyle(AppTheme.destructive).padding().frame(maxWidth: .infinity).background(.bar)
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(existingDrink == nil ? "Add Drink" : "Edit Drink")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showingScanner, onDismiss: handleScan) {
                DrinkBarcodeScanner { code in
                    pendingScan = code
                    showingScanner = false
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(existingDrink == nil ? "Add Drink" : "Save Changes", systemImage: "checkmark", action: saveDrink)
                        .disabled(conflict != nil || !isValidInput || viewModel.storageError != nil)
                }
            }
            .confirmationDialog("Delete This Drink?", isPresented: $showingDeleteConfirmation, titleVisibility: .visible) {
                Button("Delete Drink", role: .destructive) {
                    if let drink = existingDrink, let sessionID, viewModel.deleteDrink(drink, sessionID: sessionID) {
                        dismiss()
                    }
                }
            }
        }
    }

    private var timeSelection: Binding<Date> {
        Binding(get: { consumptionTime }, set: { time in
            consumptionTime = time
            timeWasEdited = true
        })
    }

    private func handleScan() {
        guard let code = pendingScan else { return }
        pendingScan = nil
        switch viewModel.logScannedDrink(code, consumedAt: timeWasEdited ? consumptionTime : nil) {
        case .logged:
            dismiss()
        case .needsDetails:
            barcode = code
            servingInput = DrinkServingInput(amountText: "", abvText: "")
            if !timeWasEdited { consumptionTime = Date() }
        case .failed:
            break // The form displays the storage or input error.
        }
    }

    private var draft: Drink? {
        guard let amount = Self.number(servingInput.amountText), let abv = Self.number(servingInput.abvText) else { return nil }
        return Drink(id: existingDrink?.id ?? UUID(), timestamp: consumptionTime,
                     type: selectedType, amountOz: amount, abvPercent: abv, barcode: barcode)
    }
    private var isValidInput: Bool { draft?.isValid == true && consumptionTime <= Date() }
    private func useDefaults() {
        servingInput.useDefaults(for: selectedType)
    }
    private func saveDrink() {
        guard isValidInput, let draft else { return }
        let saved = existingDrink == nil ? viewModel.addDrink(draft)
            : viewModel.updateDrink(draft, replacing: existingDrink, sessionID: sessionID)
        if saved { dismiss() }
    }
    private static func inputText(_ value: Double) -> String {
        DrinkInputParser.text(value)
    }
    private static func number(_ text: String) -> Double? {
        DrinkInputParser.number(text)
    }
}
