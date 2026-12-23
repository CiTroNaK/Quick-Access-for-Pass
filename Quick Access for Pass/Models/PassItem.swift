import Foundation
import GRDB
import os

nonisolated struct PassItem: Codable, Sendable, FetchableRecord, PersistableRecord, Identifiable {
    let id: String
    let vaultId: String
    let title: String
    let itemType: ItemType
    let subtitle: String
    let url: String?
    let hasTOTP: Bool
    let state: String
    let createTime: Date
    let modifyTime: Date

    var useCount: Int
    /// Last use through Quick Access on this Mac.
    var lastUsedAt: Date?
    /// Account-wide last use reported by Pass CLI 2.7.1+. Usage, not source metadata:
    /// it never dirties offline snapshots.
    var passLastUsedAt: Date?
    /// SSH key items only: the public key in SSH wire format, which the built-in SSH agent lists.
    /// Public, so it is ordinary metadata; it never dirties offline snapshots.
    var sshPublicKey: Data?
    /// Whether the built-in SSH agent can sign with this item's key. Never dirties offline snapshots.
    var sshKeySupported: Bool

    /// Ordered list of bottom-group field identifiers (built-in type-specific +
    /// custom/extra) that were non-empty the last time the item was synced from
    /// `pass-cli`. Stored in the `fieldKeysJSON` TEXT column as a JSON
    /// array. Never contains secret *values* — only field *presence*.
    var fieldKeys: [FieldKey]

    static let databaseTableName = "items"

    // GRDB uses the Codable representation. Map `fieldKeys` to a TEXT
    // column holding its JSON-encoded form.
    enum CodingKeys: String, CodingKey {
        case id, vaultId, title, itemType, subtitle, url, hasTOTP, state
        case createTime, modifyTime, useCount, lastUsedAt, passLastUsedAt
        case sshPublicKey, sshKeySupported
        case fieldKeys = "fieldKeysJSON"
    }

    init(
        id: String, vaultId: String, title: String, itemType: ItemType,
        subtitle: String, url: String?, hasTOTP: Bool, state: String,
        createTime: Date, modifyTime: Date,
        useCount: Int, lastUsedAt: Date?,
        passLastUsedAt: Date? = nil,
        sshPublicKey: Data? = nil,
        sshKeySupported: Bool = false,
        fieldKeys: [FieldKey] = []
    ) {
        self.id = id
        self.vaultId = vaultId
        self.title = title
        self.itemType = itemType
        self.subtitle = subtitle
        self.url = url
        self.hasTOTP = hasTOTP
        self.state = state
        self.createTime = createTime
        self.modifyTime = modifyTime
        self.useCount = useCount
        self.lastUsedAt = lastUsedAt
        self.passLastUsedAt = passLastUsedAt
        self.sshPublicKey = sshPublicKey
        self.sshKeySupported = sshKeySupported
        self.fieldKeys = fieldKeys
    }

    // GRDB <-> JSON-string column for fieldKeys.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.vaultId = try container.decode(String.self, forKey: .vaultId)
        self.title = try container.decode(String.self, forKey: .title)
        self.itemType = try container.decode(ItemType.self, forKey: .itemType)
        self.subtitle = try container.decode(String.self, forKey: .subtitle)
        self.url = try container.decodeIfPresent(String.self, forKey: .url)
        self.hasTOTP = try container.decode(Bool.self, forKey: .hasTOTP)
        self.state = try container.decode(String.self, forKey: .state)
        self.createTime = try container.decode(Date.self, forKey: .createTime)
        self.modifyTime = try container.decode(Date.self, forKey: .modifyTime)
        self.useCount = try container.decode(Int.self, forKey: .useCount)
        self.lastUsedAt = try container.decodeIfPresent(Date.self, forKey: .lastUsedAt)
        // Projections that do not select the column decode as unknown.
        self.passLastUsedAt = try container.decodeIfPresent(Date.self, forKey: .passLastUsedAt)
        self.sshPublicKey = try container.decodeIfPresent(Data.self, forKey: .sshPublicKey)
        self.sshKeySupported = try container.decodeIfPresent(Bool.self, forKey: .sshKeySupported) ?? false

        let itemID = self.id
        let json = try container.decodeIfPresent(String.self, forKey: .fieldKeys) ?? "[]"
        do {
            self.fieldKeys = try JSONDecoder().decode([FieldKey].self, from: Data(json.utf8))
        } catch {
            AppLogger.database.error(
                "fieldKeysJSON decode failed for item \(itemID, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            self.fieldKeys = []
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(vaultId, forKey: .vaultId)
        try container.encode(title, forKey: .title)
        try container.encode(itemType, forKey: .itemType)
        try container.encode(subtitle, forKey: .subtitle)
        try container.encodeIfPresent(url, forKey: .url)
        try container.encode(hasTOTP, forKey: .hasTOTP)
        try container.encode(state, forKey: .state)
        try container.encode(createTime, forKey: .createTime)
        try container.encode(modifyTime, forKey: .modifyTime)
        try container.encode(useCount, forKey: .useCount)
        try container.encodeIfPresent(lastUsedAt, forKey: .lastUsedAt)
        try container.encode(passLastUsedAt, forKey: .passLastUsedAt)
        try container.encode(sshPublicKey, forKey: .sshPublicKey)
        try container.encode(sshKeySupported, forKey: .sshKeySupported)

        let data: Data
        do {
            data = try JSONEncoder().encode(fieldKeys)
        } catch {
            AppLogger.database.error(
                "fieldKeysJSON encode failed for item \(self.id, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            data = Data("[]".utf8)
        }
        let json = String(data: data, encoding: .utf8) ?? "[]"
        try container.encode(json, forKey: .fieldKeys)
    }
}

extension PassItem {
    /// Create from CLI response. Extracts only non-sensitive fields for caching,
    /// plus the bottom-group field *presence* list (computed via DetailRowBuilder
    /// — no secret values leave this initializer).
    init(from cliItem: CLIItem, vaultId: String) {
        let bottom = DetailRowBuilder.fieldKeys(for: cliItem)

        let content = cliItem.content.content
        let derivedSubtitle: String
        let derivedURL: String?
        let derivedHasTOTP: Bool
        var sshKey: (publicKey: Data?, isSupported: Bool) = (nil, false)
        switch content {
        case .login(let login):
            derivedSubtitle = login.username.isEmpty ? login.email : login.username
            derivedURL = login.websiteURLs.first
            derivedHasTOTP = !login.totpUri.isEmpty
        case .creditCard(let card):
            derivedSubtitle = card.cardholderName
            derivedURL = nil
            derivedHasTOTP = false
        case .identity(let identity):
            derivedSubtitle = identity.email
            derivedURL = nil
            derivedHasTOTP = false
        case .wifi(let wifi):
            derivedSubtitle = wifi.ssid
            derivedURL = nil
            derivedHasTOTP = false
        case .sshKey(let key):
            sshKey = SSHKeySupport.classify(key)
            derivedSubtitle = ""
            derivedURL = nil
            derivedHasTOTP = false
        case .alias, .note, .custom:
            derivedSubtitle = ""
            derivedURL = nil
            derivedHasTOTP = false
        }

        self.init(
            id: cliItem.id,
            vaultId: vaultId,
            title: cliItem.content.title,
            itemType: content.itemType,
            subtitle: derivedSubtitle,
            url: derivedURL,
            hasTOTP: derivedHasTOTP,
            state: cliItem.state,
            createTime: Self.parseDate(cliItem.createTime),
            modifyTime: Self.parseDate(cliItem.modifyTime),
            useCount: 0,
            lastUsedAt: nil,
            passLastUsedAt: cliItem.lastUseTime.flatMap(OfflineSourceModificationTime.parse),
            sshPublicKey: sshKey.publicKey,
            sshKeySupported: sshKey.isSupported,
            fieldKeys: bottom
        )
    }

    /// The newer of local and account-wide last use, for presentation and ranking.
    var mostRecentUseAt: Date? {
        switch (lastUsedAt, passLastUsedAt) {
        case let (local?, pass?): max(local, pass)
        case let (local?, nil): local
        case let (nil, pass?): pass
        case (nil, nil): nil
        }
    }

    /// Parses explicit-zone ISO 8601 or the CLI's UTC civil form.
    /// Ordinary metadata retains its existing fallback; snapshot freshness must use the optional parser directly.
    private static func parseDate(_ string: String) -> Date {
        OfflineSourceModificationTime.parse(string) ?? Date()
    }
}
