import SwiftUI

/// Sheet for binding a Run mapping: search an item, then choose one of its fields.
/// Shows names and metadata only, never field values.
struct RunItemPickerView: View {
    let onPick: (RunPick) -> Void

    @State private var model: RunItemPickerModel
    @State private var selectedResultID: String?
    @State private var selectedFieldIndex: Int?
    @State private var totpOutput = RunTOTPOutput.code
    @FocusState private var isSearchFocused: Bool
    @FocusState private var isFieldListFocused: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale

    init(
        database: DatabaseManager,
        resolver: (any CachedSecretItemResolving)?,
        onPick: @escaping (RunPick) -> Void
    ) {
        _model = State(initialValue: RunItemPickerModel(database: database, resolver: resolver))
        self.onPick = onPick
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let item = model.selected {
                fieldStep(item)
            } else {
                itemStep
            }
            Divider()
            footer
        }
        .padding(20)
        .frame(width: 460, height: 420)
    }

    // MARK: - Item step

    private var itemStep: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Choose an Item").font(.headline)
            TextField(text: Bindable(model).query, prompt: Text("Search items")) {
                Text("Search items")
            }
            .textFieldStyle(.roundedBorder)
            .focused($isSearchFocused)
            .onSubmit(chooseItem)
            // Arrow keys move through the results while typing.
            .onKeyPress(.downArrow) { moveResultSelection(by: 1) }
            .onKeyPress(.upArrow) { moveResultSelection(by: -1) }
            .task(id: model.query) {
                do {
                    try await Task.sleep(for: .milliseconds(200))
                } catch {
                    return
                }
                await model.search()
                if selectedResultID.map({ id in !model.results.contains { $0.id == id } }) ?? true {
                    selectedResultID = model.results.first?.id
                }
            }
            .onAppear { isSearchFocused = true }

            List(selection: $selectedResultID) {
                ForEach(model.results) { result in
                    resultRow(result)
                        .tag(result.id)
                }
            }
            .listStyle(.bordered)
            .onKeyPress(.return) {
                chooseItem()
                return .handled
            }
            .contextMenu(forSelectionType: String.self) { _ in
                EmptyView()
            } primaryAction: { _ in
                chooseItem()
            }
            .overlay {
                switch model.searchStatus {
                case .completed where model.results.isEmpty:
                    Text("No matching items")
                        .foregroundStyle(.secondary)
                case .failed:
                    Text("Items could not be searched.")
                        .foregroundStyle(.secondary)
                default:
                    EmptyView()
                }
            }
        }
    }

    private func resultRow(_ result: RunItemPickerModel.Result) -> some View {
        let isOffline = model.isOffline(result)
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: result.item.title)
                    .lineLimit(1)
                Text(verbatim: result.vaultName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if isOffline {
                RunOfflineChip()
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: resultAccessibilityLabel(result, isOffline: isOffline)))
    }

    private func resultAccessibilityLabel(_ result: RunItemPickerModel.Result, isOffline: Bool) -> String {
        let title = result.item.title
        let vault = result.vaultName
        return isOffline
            ? RunMappingText.text("\(title), \(vault), available offline", locale: locale)
            // Punctuation only: both parts are user data.
            : "\(title), \(vault)"
    }

    private func moveResultSelection(by offset: Int) -> KeyPress.Result {
        guard !model.results.isEmpty else { return .ignored }
        let current = selectedResultID.flatMap { id in model.results.firstIndex { $0.id == id } }
        let next = min(max((current ?? -1) + offset, 0), model.results.count - 1)
        selectedResultID = model.results[next].id
        return .handled
    }

    private func chooseItem() {
        guard let id = selectedResultID ?? model.results.first?.id,
              let result = model.results.first(where: { $0.id == id }) else { return }
        model.select(result.item)
        selectedFieldIndex = model.fields.indices.first
        totpOutput = .code
    }

    // MARK: - Field step

    private func fieldStep(_ item: PassItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    model.back()
                    selectedFieldIndex = nil
                    isSearchFocused = true
                } label: {
                    Label("Back", systemImage: "chevron.left")
                }
                Text(verbatim: item.title)
                    .font(.headline)
                    .lineLimit(1)
            }
            Text("Choose a Field")
                .foregroundStyle(.secondary)

            List(selection: $selectedFieldIndex) {
                ForEach(model.fields.indices, id: \.self) { index in
                    fieldRow(model.fields[index])
                        .tag(index)
                }
            }
            .listStyle(.bordered)
            .focused($isFieldListFocused)
            // The list exists only from here on, so focus is requested once it appears.
            .onAppear { isFieldListFocused = true }
            .onKeyPress(.return) {
                chooseField()
                return .handled
            }
            .contextMenu(forSelectionType: Int.self) { _ in
                EmptyView()
            } primaryAction: { _ in
                chooseField()
            }

            if let option = selectedField, option.isTOTP {
                HStack {
                    Text("One-time code output")
                    RunTOTPOutputPicker(selection: totpOutput) { totpOutput = $0 }
                }
            }
        }
    }

    private func fieldRow(_ option: RunFieldOption) -> some View {
        HStack(spacing: 6) {
            Text(verbatim: RunMappingText.fieldName(option, locale: locale))
            if option.isSensitive {
                Image(systemName: "lock.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: RunMappingText.fieldAccessibilityLabel(option, locale: locale)))
    }

    private var selectedField: RunFieldOption? {
        selectedFieldIndex.flatMap { model.fields.indices.contains($0) ? model.fields[$0] : nil }
    }

    private func chooseField() {
        guard let option = selectedField, let item = model.selected,
              let pick = model.binding(for: option, totp: totpOutput) else { return }
        let fieldName = RunMappingText.fieldName(option, locale: locale)
        AccessibilityNotification.Announcement(
            RunMappingText.text("Picked \(fieldName) from \(item.title)", locale: locale)
        ).post()
        onPick(pick)
        dismiss()
    }

    // MARK: - Footer

    private var footer: some View {
        HStack {
            Button("Cancel") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Spacer()
            if model.selected == nil {
                Button("Next", action: chooseItem)
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.results.isEmpty)
            } else {
                Button("Choose", action: chooseField)
                    .keyboardShortcut(.defaultAction)
                    .disabled(selectedField == nil)
            }
        }
    }
}
