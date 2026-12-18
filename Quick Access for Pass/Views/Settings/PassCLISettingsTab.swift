import SwiftUI

struct PassCLISettingsTab: View {
    @Binding var syncInterval: Double
    @Binding var lastSyncTime: Double
    @Binding var cliPath: String
    @Binding var passCLISelection: String
    @Environment(PassCLIStatusStore.self) private var statusStore
    @Environment(\.passCLIPATSettingsModel) private var patSettingsModel
    @State private var patInput = ""
    @State private var isReplacingPAT = false
    @AppStorage(DefaultsKey.passCLIIdleSignOutEnabled) private var idleSignOutEnabled = false
    @AppStorage(DefaultsKey.sshProxyEnabled) private var sshProxyEnabled = false
    @AppStorage(DefaultsKey.runProxyEnabled) private var runProxyEnabled = false

    var body: some View {
        VStack(spacing: 0) {
            SettingsLayout.settingsPane {
                SettingsLayout.settingsRow(label: "Refresh every") {
                    HStack(spacing: 4) {
                        TextField("", value: $syncInterval, format: .number)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 48)
                            .multilineTextAlignment(.trailing)
                        Text("sec")
                            .foregroundStyle(.secondary)
                    }
                }
                SettingsLayout.settingsRow(label: "Last synced") {
                    TimelineView(.periodic(from: .now, by: 30)) { context in
                        Text(FormatHelpers.formatSyncTime(lastSyncTime, relativeTo: context.date))
                            .foregroundStyle(.secondary)
                    }
                }
                SettingsLayout.settingsRow(label: "Pass CLI source") {
                    Picker("Pass CLI source", selection: $passCLISelection) {
                        ForEach(statusStore.sourceOptions) { option in
                            Text(option.label).tag(option.preference.rawValue)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 260)
                    .accessibilityHint("Choose Auto, an installed pass-cli, a bundled pass-cli version, or Custom path…")
                }
                if selectedPreference == .custom {
                    SettingsLayout.settingsRow(label: "Custom path") {
                        TextField("/path/to/pass-cli", text: $cliPath)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 260)
                            .accessibilityHint("Custom paths are used exactly and do not fall back if missing")
                    }
                }
                SettingsLayout.settingsRow(label: "CLI source") {
                    Text(cliSourceText)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                SettingsLayout.settingsRow {
                    Text(cliSourceHelpText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                if statusStore.health.requiresAuthenticationRecovery, !statusStore.isSignedOutWhileIdle {
                    SettingsLayout.settingsRow {
                        Button(statusStore.health.loginActionTitle) {
                            NotificationCenter.default.post(name: .passCLILoginRequested, object: nil)
                        }
                        .accessibilityHint(statusStore.health == .localSessionUnreadable
                            ? Text("Asks to reset the local CLI session, then opens Proton authentication in your browser")
                            : Text("Starts Proton Pass CLI login and opens the Proton authentication page in your browser"))
                    }
                }
                SettingsLayout.settingsRow(label: "Personal access token") {
                    personalAccessTokenControls
                }
                if patSettingsModel?.hasSavedToken == true {
                    SettingsLayout.settingsRow(label: "Signed in only while in use") {
                        idleSignOutControls
                    }
                }
                SettingsLayout.settingsRow(label: "Version") {
                    Text(statusStore.version ?? "—")
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                SettingsLayout.settingsRow(label: "Features") {
                    PassCLIFeatureSupportView(
                        features: PassCLICapabilities(rawVersionString: statusStore.version).featureSupport
                    )
                }
                if let warning = statusStore.recommendedVersionWarning {
                    SettingsLayout.settingsRow {
                        let accessibilityLabel = String(
                            localized: "Recommended Pass CLI version warning. \(warning.message)"
                        )
                        Label(warning.message, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .multilineTextAlignment(.trailing)
                            .lineLimit(nil)
                            .frame(maxWidth: 320, alignment: .trailing)
                            .fixedSize(horizontal: false, vertical: true)
                            .help(String(
                                localized: "If the latest bundled CLI causes problems, select an older bundled version and open a GitHub issue."
                            ))
                            .accessibilityLabel(Text(accessibilityLabel))
                    }
                }
                if let tokenName = statusStore.identity?.personalAccessTokenName {
                    SettingsLayout.settingsRow(label: "Token name") {
                        Text(tokenName)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                            .help(tokenName)
                    }
                } else {
                    SettingsLayout.settingsRow(label: "Username") {
                        Text(statusStore.identity?.username ?? "—")
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    SettingsLayout.settingsRow(label: "Email") {
                        Text(statusStore.identity?.email ?? "—")
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
                SettingsLayout.settingsRow(label: "Release track") {
                    Text(statusStore.identity?.releaseTrack ?? "—")
                        .foregroundStyle(.secondary)
                }
                SettingsLayout.settingsRow {
                    Button("Reset Cache & Sync") {
                        let alert = NSAlert()
                        alert.messageText = String(localized: "Reset local cache?")
                        alert.informativeText = String(
                            localized: "All locally cached items will be deleted and re-fetched from Proton Pass. Usage counts will be reset."
                        )
                        alert.alertStyle = .warning
                        alert.addButton(withTitle: String(localized: "Reset & Sync"))
                        alert.addButton(withTitle: String(localized: "Cancel"))
                        if alert.runModal() == .alertFirstButtonReturn {
                            NotificationCenter.default.post(name: .resetDatabaseRequested, object: nil)
                        }
                    }
                    .foregroundStyle(.red)
                }
            }
            PassCLIStatusRow(
                health: statusStore.health,
                identity: statusStore.identity,
                isSignedOutWhileIdle: statusStore.isSignedOutWhileIdle
            )
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task {
            await statusStore.refreshSourceOptions()
            await patSettingsModel?.refreshSavedTokenState()
        }
        .onDisappear {
            patInput = ""
            isReplacingPAT = false
        }
    }

}

private extension PassCLISettingsTab {
    var selectedPreference: PassCLISelectionPreference {
        PassCLISelectionPreference.resolved(rawValue: passCLISelection, legacyCustomPath: cliPath)
    }

    var cliSourceText: String {
        switch statusStore.selection {
        case .custom(let path):
            return String(localized: "Custom: \(path)")
        case .installed(let path, let fallbackReason):
            if case .missingInstalled(let missingPath) = fallbackReason {
                return String(localized: "Selected installed path missing (\(missingPath)); using \(path)")
            }
            return String(localized: "Installed: \(path)")
        case .bundled(_, let version, let architecture, let requested, let fallbackReason):
            if let fallbackReason {
                switch fallbackReason {
                case .missingInstalled(let path):
                    return String(localized: "Selected installed path missing (\(path)); using bundled \(version)")
                case .missingBundled(let missingVersion):
                    return String(localized: "Selected bundled \(missingVersion) missing; using bundled \(version)")
                }
            }
            switch requested {
            case .latest:
                return String(localized: "Bundled: pass-cli \(version) (latest, \(architecture.rawValue))")
            case .version:
                return String(localized: "Bundled: pass-cli \(version) (\(architecture.rawValue))")
            }
        case .unresolved:
            return String(localized: "Not found")
        }
    }

    var cliSourceHelpText: String {
        switch statusStore.selection {
        case .custom:
            String(
                localized: "Clear this field to use auto-detection and bundled fallback. No fallback is attempted while a custom path is set."
            )
        case .installed:
            String(localized: "Using your installed Proton Pass CLI. Clear or change the path field to alter discovery.")
        case .bundled:
            String(
                localized: """
                Included with Quick Access for Pass. Updates with the app. \
                Choose Bundled latest for app-managed updates, or pin this version for rollback/debugging.
                """
            )
        case .unresolved:
            String(localized: "Install Proton Pass CLI or leave the path empty to use the bundled fallback in signed releases.")
        }
    }

    @ViewBuilder
    var idleSignOutControls: some View {
        VStack(alignment: .trailing, spacing: 6) {
            Toggle("Keep Pass CLI signed in only while in use", isOn: $idleSignOutEnabled)
                .labelsHidden()
                .toggleStyle(.switch)
                .disabled(sshProxyEnabled || runProxyEnabled)
                .accessibilityLabel(Text("Keep Pass CLI signed in only while in use"))
                .onChange(of: idleSignOutEnabled) {
                    NotificationCenter.default.post(name: .passCLIIdleSignOutSettingChanged, object: nil)
                }
            if sshProxyEnabled || runProxyEnabled {
                PATSettingsMessage(String(
                    localized: "Unavailable while the SSH Agent or Run proxy is on, because they need Pass CLI signed in."
                ))
            } else {
                PATSettingsMessage(String(
                    localized: """
                    Keeps Pass CLI signed out except while Quick Access syncs or fetches a secret, so other \
                    apps on this Mac can't reach your vault through it in between. Signs back in with your saved \
                    token when needed, and out again after 30 seconds. Offline items work without signing in. \
                    Has no effect while you're signed in through the browser.
                    """
                ))
            }
        }
    }

    @ViewBuilder
    var personalAccessTokenControls: some View {
        VStack(alignment: .trailing, spacing: 8) {
            if let patSettingsModel {
                if patSettingsModel.hasSavedToken && !isReplacingPAT {
                    Text("Saved in Keychain")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    HStack {
                        Button("Replace…") {
                            isReplacingPAT = true
                            patInput = ""
                        }
                        Button("Log In with Saved Token") {
                            Task { await patSettingsModel.loginUsingSavedToken() }
                        }
                        .disabled(patSettingsModel.isLoggingIn)
                        Button("Remove", role: .destructive) {
                            Task { await patSettingsModel.removeToken() }
                        }
                        .disabled(patSettingsModel.isLoggingIn)
                    }
                } else {
                    SecureField("Personal access token", text: $patInput)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 260)
                        .accessibilityHint("Paste a Proton Pass personal access token. The token is stored in Keychain.")
                    HStack {
                        if patSettingsModel.hasSavedToken {
                            Button("Cancel") {
                                isReplacingPAT = false
                                patInput = ""
                            }
                        }
                        Button(patSettingsModel.hasSavedToken ? "Replace & Log In" : "Save & Log In") {
                            let token = patInput
                            patInput = ""
                            isReplacingPAT = false
                            Task { await patSettingsModel.saveAndLogin(token: token) }
                        }
                        .disabled(patSettingsModel.isLoggingIn || patInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }

                PATSettingsMessage(
                    "Quick Access stores the token in Keychain and uses it to recreate lost pass-cli sessions. "
                        + "Token expiration is managed in Proton Pass and cannot be discovered or extended here."
                )

                if patSettingsModel.isLoggingIn {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Logging in with personal access token")
                }
                if let statusMessage = patSettingsModel.statusMessage {
                    PATSettingsMessage(statusMessage, color: .green)
                }
                if let errorMessage = patSettingsModel.errorMessage {
                    PATSettingsMessage(errorMessage, color: .red)
                }
            } else {
                PATSettingsMessage("Personal access token settings are loading.")
            }
        }
    }
}

private struct PATSettingsMessage: View {
    let text: String
    let color: Color

    init(_ text: String, color: Color = .secondary) {
        self.text = text
        self.color = color
    }

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(color)
            .multilineTextAlignment(.trailing)
            .lineLimit(nil)
            .frame(width: 300, alignment: .trailing)
            .fixedSize(horizontal: false, vertical: true)
    }
}
