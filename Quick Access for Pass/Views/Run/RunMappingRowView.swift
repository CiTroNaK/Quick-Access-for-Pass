import SwiftUI

/// Fixed Run mapping text at the view's locale, and field names: standard fields are localized,
/// custom names are user data and stay verbatim.
nonisolated enum RunMappingText {
    static func text(_ resource: LocalizedStringResource, locale: Locale) -> String {
        var resource = resource
        resource.locale = locale
        return String(localized: resource)
    }

    static func fieldName(_ option: RunFieldOption, locale: Locale) -> String {
        switch option.display {
        case .standard(let field):
            text(field.label, locale: locale)
        case .custom(let name, let section?):
            "\(section) › \(name)"
        case .custom(let name, nil):
            name
        }
    }

    /// The field name, then "sensitive" for fields that hold secrets.
    static func fieldAccessibilityLabel(_ option: RunFieldOption, locale: Locale) -> String {
        let name = fieldName(option, locale: locale)
        return option.isSensitive ? text("\(name), sensitive", locale: locale) : name
    }
}

/// Small "Available offline" chip: icon plus text, never color alone.
struct RunOfflineChip: View {
    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "checkmark.circle")
                .accessibilityHidden(true)
            Text("Offline copy")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize()
    }
}

/// The Code / URI choice for a one-time code field.
struct RunTOTPOutputPicker: View {
    let selection: RunTOTPOutput
    let onChange: @MainActor @Sendable (RunTOTPOutput) -> Void

    var body: some View {
        Picker(
            selection: Binding(get: { selection }, set: onChange)
        ) {
            Text("Code").tag(RunTOTPOutput.code)
            Text("URI").tag(RunTOTPOutput.uri)
        } label: {
            Text("One-time code output")
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .help(Text("Pass the current code or the full otpauth:// URI"))
    }
}

/// One environment mapping in the Run profile editor.
struct RunMappingRowView: View {
    @Binding var envVariable: String
    let presentation: RunMappingRowPresentation
    let isDuplicate: Bool
    let onPick: () -> Void
    let onRemove: () -> Void
    let onSelectField: (RunFieldOption) -> Void
    let onSetTOTPOutput: @MainActor @Sendable (RunTOTPOutput) -> Void

    @Environment(\.locale) private var locale

    var body: some View {
        HStack(alignment: .center, spacing: 6) {
            TextField(text: $envVariable, prompt: Text(verbatim: "ENV_VAR")) {
                Text("Environment variable")
            }
            .textFieldStyle(.roundedBorder)
            .font(.system(.body, design: .monospaced))
            .frame(width: 140)
            .overlay(alignment: .trailing) {
                if isDuplicate {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .padding(.trailing, 4)
                        .help(Text("Variable names must be unique"))
                        .accessibilityLabel(Text("Duplicate variable name"))
                }
            }
            Text(verbatim: "=")
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            content
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: onRemove) {
                Image(systemName: "minus.circle.fill")
                    .foregroundStyle(.red)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Remove mapping"))
        }
    }

    @ViewBuilder
    private var content: some View {
        switch presentation {
        case .loading:
            ProgressView()
                .controlSize(.small)
                .accessibilityLabel(Text("Loading item"))
        case .bound(let bound):
            boundContent(bound)
        case .flagged(let flag, let reference):
            flaggedContent(flag.label, reference: reference)
        case .itemUnreadable:
            HStack(spacing: 6) {
                warning(Text("Item details could not be read"))
                Spacer(minLength: 4)
                Button("Pick…", action: onPick)
            }
        case .itemMissing:
            HStack(spacing: 6) {
                warning(Text("Item not found"))
                Spacer(minLength: 4)
                Button("Pick…", action: onPick)
            }
        case .literal(let value):
            HStack(spacing: 6) {
                Text(verbatim: value)
                    .font(.system(.body, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .accessibilityLabel(Text("Fixed value"))
                    .accessibilityValue(Text(verbatim: value))
                Spacer(minLength: 4)
                Button("Replace with Item…", action: onPick)
            }
        }
    }

    private func boundContent(_ bound: RunMappingRowPresentation.Bound) -> some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(verbatim: bound.title)
                        .lineLimit(1)
                        .help(Text(verbatim: bound.title))
                    if bound.isOffline {
                        RunOfflineChip()
                    }
                }
                Text(verbatim: bound.vaultName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 4)
            fieldMenu(bound)
            if let output = bound.totpOutput {
                RunTOTPOutputPicker(selection: output, onChange: onSetTOTPOutput)
            }
            Button("Pick…", action: onPick)
        }
    }

    private func fieldMenu(_ bound: RunMappingRowPresentation.Bound) -> some View {
        let current = bound.selectedField.map { RunMappingText.fieldName(bound.fields[$0], locale: locale) } ?? ""
        return Menu {
            ForEach(bound.fields.indices, id: \.self) { index in
                let option = bound.fields[index]
                Button {
                    onSelectField(option)
                } label: {
                    if index == bound.selectedField {
                        Label {
                            Text(verbatim: RunMappingText.fieldName(option, locale: locale))
                        } icon: {
                            Image(systemName: "checkmark")
                        }
                    } else {
                        Text(verbatim: RunMappingText.fieldName(option, locale: locale))
                    }
                }
                .accessibilityLabel(Text(verbatim: RunMappingText.fieldAccessibilityLabel(option, locale: locale)))
            }
        } label: {
            Text(verbatim: current)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .frame(maxWidth: 160)
        .help(Text(verbatim: current))
        .accessibilityLabel(Text("Field"))
        .accessibilityValue(Text(verbatim: current))
    }

    private func flaggedContent(_ label: LocalizedStringResource, reference: String) -> some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                warning(Text(label))
                Text(verbatim: reference)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(Text(verbatim: reference))
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 4)
            Button("Pick…", action: onPick)
        }
    }

    private func warning(_ text: Text) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            text
        }
    }
}
