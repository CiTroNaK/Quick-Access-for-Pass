import SwiftUI

/// Read-only list of SSH keys and their offline availability.
struct SSHKeysManagerView: View {
    let model: SSHKeysListModel
    let isProxyEnabled: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("SSH keys").font(.headline)
            if !isProxyEnabled {
                Text("The SSH proxy is off. Turn it on to use these keys.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            keyRegion
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 560, height: 420)
    }

    @ViewBuilder
    private var keyRegion: some View {
        switch model.state {
        case .loading:
            ProgressView {
                Text("Loading SSH keys…")
            }
        case .empty:
            Text("No SSH keys in the synced vaults.")
                .foregroundStyle(.secondary)
        case .loaded(let rows):
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(rows) { row in
                        SSHKeyRowView(row: row)
                    }
                }
                .padding(12)
            }
            .background(.background, in: RoundedRectangle(cornerRadius: 6))
        }
    }
}

private struct SSHKeyRowView: View {
    let row: SSHKeysListModel.Row

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: row.title)
                    .lineLimit(1)
                    .help(Text(verbatim: row.title))
                Text(verbatim: row.vaultName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            HStack(spacing: 4) {
                Image(systemName: symbol)
                    .accessibilityHidden(true)
                Text(row.availability.label)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize()
        }
        .accessibilityElement(children: .combine)
    }

    private var symbol: String {
        switch row.availability {
        case .offline: "checkmark.circle"
        case .online: "network"
        case .unsupported: "exclamationmark.triangle"
        }
    }
}
