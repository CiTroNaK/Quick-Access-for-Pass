import SwiftUI

/// Fixed SSH key presentation text at the view's locale.
nonisolated enum SSHKeysLocalization {
    static func text(_ resource: LocalizedStringResource, locale: Locale) -> String {
        var resource = resource
        resource.locale = locale
        return String(localized: resource)
    }

    static func summary(total: Int, offline: Int, locale: Locale) -> String {
        text("\(total) keys, \(offline) available offline", locale: locale)
    }
}

/// Compact key count in SSH settings, with the full list in a bounded sheet.
struct SSHKeysSummaryView: View {
    private struct ReloadKey: Equatable {
        let lastSyncTime: Double
        let vaultFilterJSON: String
        /// Observed Offline Mode catalog, so selections and refreshed copies reload availability.
        let offlineItems: [OfflineItemSettingsGroup]
    }

    let isProxyEnabled: Bool
    @Environment(\.offlineModeCoordinator) private var offlineCoordinator
    @Environment(\.locale) private var locale
    @AppStorage(DefaultsKey.lastSyncTime) private var lastSyncTime: Double = 0
    @AppStorage(DefaultsKey.sshVaultFilter) private var vaultFilterJSON: String = "[]"
    @State private var model: SSHKeysListModel
    @State private var isManagerPresented = false

    init(database: DatabaseManager, resolver: (any CachedSecretItemResolving)?, isProxyEnabled: Bool) {
        self.isProxyEnabled = isProxyEnabled
        _model = State(initialValue: SSHKeysListModel(database: database, resolver: resolver))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("SSH keys")
                .font(.body)
            if let summary {
                Text(verbatim: summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("Loading SSH keys…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if !isProxyEnabled {
                Text("The SSH proxy is off. Turn it on to use these keys.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button("Show Keys…") {
                isManagerPresented = true
            }
            .font(.body)
        }
        .task(id: ReloadKey(
            lastSyncTime: lastSyncTime, vaultFilterJSON: vaultFilterJSON,
            offlineItems: offlineCoordinator?.itemGroups ?? []
        )) {
            let names = (try? JSONDecoder().decode([String].self, from: Data(vaultFilterJSON.utf8))) ?? []
            await model.load(vaultNames: Set(names))
        }
        .onChange(of: summary) { previous, current in
            // The first load is read with the view; only later changes need announcing.
            guard previous != nil, let current else { return }
            AccessibilityNotification.Announcement(current).post()
        }
        .sheet(isPresented: $isManagerPresented) {
            SSHKeysManagerView(model: model, isProxyEnabled: isProxyEnabled)
        }
    }

    private var summary: String? {
        switch model.state {
        case .loading: nil
        case .empty: SSHKeysLocalization.summary(total: 0, offline: 0, locale: locale)
        case .loaded(let rows):
            SSHKeysLocalization.summary(
                total: rows.count, offline: rows.filter { $0.availability == .offline }.count, locale: locale
            )
        }
    }
}
