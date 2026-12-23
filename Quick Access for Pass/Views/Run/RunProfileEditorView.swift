import SwiftUI

/// Sheet for creating or editing a Run profile and its environment mappings.
struct RunProfileEditorView: View {
    let databaseManager: DatabaseManager
    let resolver: (any CachedSecretItemResolving)?
    /// Called after the save is committed and resolved Run values are cleared.
    let onSaved: () -> Void
    let onDismiss: () -> Void

    @State private var model: RunProfileEditorModel
    @State private var pickerTarget: RunProfileEditorModel.PickerTarget?
    @State private var saveError: String?
    @Environment(\.locale) private var locale

    init(
        databaseManager: DatabaseManager,
        resolver: (any CachedSecretItemResolving)?,
        resolvedSecretsClearer: (any RunResolvedSecretsClearing)?,
        profile: RunProfile,
        mappings: [RunProfileEnvMapping],
        onSaved: @escaping () -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.databaseManager = databaseManager
        self.resolver = resolver
        self.onSaved = onSaved
        self.onDismiss = onDismiss
        _model = State(initialValue: RunProfileEditorModel(
            profile: profile, mappings: mappings, database: databaseManager, resolver: resolver,
            resolvedSecretsClearer: resolvedSecretsClearer
        ))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(model.profileId == nil ? "New Profile" : "Edit Profile")
                .font(.headline)

            profileFields

            Divider()

            Text("Environment Mappings")
                .foregroundStyle(.secondary)

            mappingRows

            Button("Add from Pass…") { pickerTarget = .add }

            if !model.duplicateVariableNames.isEmpty {
                Label("Variable names must be unique", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if let saveError {
                Text(verbatim: saveError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            HStack {
                Button("Cancel") { onDismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canSave)
            }
        }
        .padding(20)
        .frame(width: 620)
        .task { await model.loadMetadata() }
        .sheet(item: $pickerTarget) { target in
            RunItemPickerView(database: databaseManager, resolver: resolver) { pick in
                model.apply(pick, to: target)
                Task { await model.loadMetadata() }
            }
        }
    }

    private var profileFields: some View {
        Group {
            HStack {
                Text("Name")
                    .foregroundStyle(.secondary)
                TextField("e.g., GitHub CLI", text: $model.name)
                    .textFieldStyle(.roundedBorder)
            }

            HStack {
                Text("Slug")
                    .foregroundStyle(.secondary)
                Text(verbatim: model.slug)
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }

            HStack {
                Text("Cache secrets for")
                    .foregroundStyle(.secondary)
                Spacer()
                Picker("", selection: $model.cacheDuration) {
                    ForEach(RememberDuration.allCases) { duration in
                        Text(duration.localizedLabel).tag(duration)
                    }
                }
                .frame(width: 180)
            }
        }
    }

    private var mappingRows: some View {
        ForEach($model.mappings) { $mapping in
            RunMappingRowView(
                envVariable: $mapping.envVariable,
                presentation: model.presentation(for: mapping),
                isDuplicate: model.isDuplicate(mapping),
                onPick: { pickerTarget = .repick(mapping.id) },
                onRemove: { model.remove(mapping.id) },
                onSelectField: { model.select($0, for: mapping.id) },
                onSetTOTPOutput: { model.setTOTPOutput($0, for: mapping.id) }
            )
        }
    }

    private func save() {
        do {
            try model.save()
            saveError = nil
            onSaved()
        } catch let error as RunProfileError {
            saveError = error.errorDescription
        } catch {
            saveError = RunMappingText.text("The profile could not be saved.", locale: locale)
        }
    }
}
