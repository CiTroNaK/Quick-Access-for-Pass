import SwiftUI

struct RunProfilesSettingsView: View {
    let databaseManager: DatabaseManager
    @Environment(\.cachedSecretResolver) private var cachedSecretResolver
    @Environment(\.runResolvedSecretsClearer) private var runResolvedSecretsClearer
    @State private var profiles: [RunProfile] = []
    @State private var editingState: EditingState?
    @State private var mappingsReadFailed = false
    @Environment(\.locale) private var locale

    /// Wraps profile + mappings into a single Identifiable value for sheet(item:).
    struct EditingState: Identifiable {
        let id = UUID()
        let profile: RunProfile
        let mappings: [RunProfileEnvMapping]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Run Profiles")
                .foregroundStyle(.secondary)

            ForEach(profiles) { profile in
                HStack {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(profile.name)
                            .font(.callout)
                        Text(profile.slug)
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    Spacer()
                    Button {
                        openEditor(for: profile)
                    } label: {
                        Image(systemName: "pencil")
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(String(localized: "Edit profile"))
                    Button {
                        guard let profileId = profile.id else { return }
                        try? databaseManager.deleteRunProfile(id: profileId)
                        runResolvedSecretsClearer?.clearResolvedRunSecrets()
                        loadProfiles()
                    } label: {
                        Image(systemName: "minus.circle.fill")
                            .foregroundStyle(.red)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(String(localized: "Delete profile"))
                }
            }

            if mappingsReadFailed {
                Label("The profile's mappings could not be read. Try again.", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if profiles.isEmpty {
                Text("No profiles configured.")
                    .font(.caption)
                    .foregroundStyle(.quaternary)
            }

            Button("Add Profile") {
                editingState = EditingState(
                    profile: RunProfile(id: nil, name: "", slug: "", cacheDuration: RememberDuration.fiveMinutes.rawValue, createdAt: Date()),
                    mappings: []
                )
            }
        }
        .onAppear { loadProfiles() }
        .sheet(item: $editingState) { state in
            RunProfileEditorView(
                databaseManager: databaseManager,
                resolver: cachedSecretResolver,
                resolvedSecretsClearer: runResolvedSecretsClearer,
                profile: state.profile,
                mappings: state.mappings,
                onSaved: {
                    editingState = nil
                    loadProfiles()
                },
                onDismiss: { editingState = nil }
            )
        }
    }

    /// An unreadable profile never opens as empty: saving that would delete its stored mappings.
    private func openEditor(for profile: RunProfile) {
        guard let profileId = profile.id else { return }
        do {
            let mappings = try databaseManager.envMappings(forProfileId: profileId)
            mappingsReadFailed = false
            editingState = EditingState(profile: profile, mappings: mappings)
        } catch {
            mappingsReadFailed = true
            AccessibilityNotification.Announcement(
                RunMappingText.text("The profile's mappings could not be read. Try again.", locale: locale)
            ).post()
        }
    }

    private func loadProfiles() {
        profiles = (try? databaseManager.allRunProfiles()) ?? []
    }
}
