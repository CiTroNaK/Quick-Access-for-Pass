import SwiftUI

struct ItemDetailView: View {
    let item: PassItem
    var viewModel: QuickAccessViewModel
    let onBack: () -> Void
    let syncIssueTrailingItem: QuickAccessFooterItem?
    let performSyncIssueAction: @MainActor @Sendable (QuickAccessFooterActionIntent) -> Void

    init(
        item: PassItem,
        viewModel: QuickAccessViewModel,
        onBack: @escaping () -> Void,
        syncIssueTrailingItem: QuickAccessFooterItem? = nil,
        performSyncIssueAction: @escaping @MainActor @Sendable (QuickAccessFooterActionIntent) -> Void = { _ in }
    ) {
        self.item = item
        self.viewModel = viewModel
        self.onBack = onBack
        self.syncIssueTrailingItem = syncIssueTrailingItem
        self.performSyncIssueAction = performSyncIssueAction
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.locale) private var locale
    @AccessibilityFocusState var focusedRowID: DetailRow.ID?
    @State private var scrolledRowID: DetailRow.ID?

    var body: some View {
        VStack(spacing: 0) {
            itemHeader
            Divider().opacity(0.5)
            rowsList
            Spacer(minLength: 0)
            Divider().opacity(0.5)
            bottomBar
        }
    }

    // MARK: - Rows List

    private var rowsList: some View {
        let rows = viewModel.rows(for: item)
        return ScrollView {
            LazyVStack(spacing: 4) {
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                    rowView(row, indexInRows: index)
                }
            }
            .scrollTargetLayout()
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
        .scrollPosition(id: $scrolledRowID, anchor: .center)
        .onChange(of: viewModel.selectedDetailRowID) { _, _ in synchronizeSelection(in: rows) }
        .onChange(of: viewModel.detailRowSelectionEntries) { _, _ in synchronizeSelection(in: rows) }
        .onAppear { synchronizeSelection(in: rows) }
    }

    nonisolated static func selectionTarget(selectedID: DetailRow.ID?, rows: [DetailRow]) -> DetailRow.ID? {
        guard let selectedID, rows.contains(where: { $0.id == selectedID }) else { return nil }
        return selectedID
    }

    private func synchronizeSelection(in rows: [DetailRow]) {
        guard let selectedID = Self.selectionTarget(selectedID: viewModel.selectedDetailRowID, rows: rows) else {
            focusedRowID = nil
            scrolledRowID = nil
            return
        }
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
            scrolledRowID = selectedID
        }
        focusedRowID = selectedID
    }

    // MARK: - Item Header

    private var itemHeader: some View {
        HStack(spacing: 12) {
            Image(systemName: item.itemType.sfSymbol)
                .font(.title2)
                .foregroundStyle(item.itemType.tintColor)
                .frame(width: 40, height: 40)
                .appGlassEffect(cornerRadius: 10)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).font(.body).fontWeight(.medium).lineLimit(1)
                Text(itemSubtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if let location = viewModel.folderLocation(for: item.id), !location.path.isEmpty {
                    folderPathLine(location.path)
                }
                if let lastUsed = item.mostRecentUseAt {
                    lastUsedLine(lastUsed)
                }
            }
            Spacer()
            Button("Close", systemImage: "xmark", action: onBack)
                .labelStyle(.iconOnly)
                .font(.caption)
                .frame(width: 24, height: 24)
                .appClearGlassButtonStyle()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func folderPathLine(_ path: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: "folder").accessibilityHidden(true)
            Text(verbatim: path)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .font(.caption2)
        .foregroundStyle(.tertiary)
        .help(path)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: path))
    }

    private func lastUsedLine(_ date: Date) -> some View {
        let text = Self.lastUsedText(for: date, relativeTo: .now, locale: locale)
        return HStack(spacing: 3) {
            Image(systemName: "clock").accessibilityHidden(true)
            Text(verbatim: text).lineLimit(1)
        }
        .font(.caption2)
        .foregroundStyle(.tertiary)
        .help(date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(locale)))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: text))
    }

    /// Newer of local and account-wide use, e.g. "Last used yesterday", in the view's locale.
    nonisolated static func lastUsedText(for date: Date, relativeTo now: Date, locale: Locale) -> String {
        let relative = Date.RelativeFormatStyle(presentation: .named, unitsStyle: .wide, locale: locale)
            .format(min(date, now))
        var resource = LocalizedStringResource(
            "Last used \(relative)",
            comment: "Item detail header line. Placeholder is a localized relative time such as 'yesterday' or '3 days ago'."
        )
        resource.locale = locale
        return String(localized: resource)
    }

    private var itemSubtitle: String {
        var parts: [String] = []
        if !item.subtitle.isEmpty { parts.append(item.subtitle) }
        if let url = item.url { parts.append(url) }
        parts.append(QuickAccessFooterContent.detailVaultSubtitle(vaultName: viewModel.vaultName(for: item.vaultId)))
        return parts.joined(separator: " · ")
    }

    // MARK: - Bottom Bar

    private var bottomBar: some View {
        QuickAccessFooter(
            leadingItems: QuickAccessFooterContent.detailItems(),
            trailingItem: syncIssueTrailingItem,
            performAction: { intent in
                switch intent {
                case .login, .updatePAT, .showSyncIssues, .showSkippedItems:
                    performSyncIssueAction(intent)
                case .itemAction, .showDetail, .copyError, .dismissError:
                    return
                }
            }
        )
    }
}
