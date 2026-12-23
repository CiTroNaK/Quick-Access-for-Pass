import Foundation
import GRDB

/// Whether a Run mapping is bound to a Pass item. Raw values are persisted.
nonisolated enum RunMappingState: String, Codable, Sendable {
    /// Bound to a vault, item and field.
    case bound
    /// The stored text is the value itself.
    case literal
    /// No matching vault or item yet; retried after sync.
    case pending
    /// Ambiguous, unparseable or unknown field; never bound automatically.
    case needsRepick

    /// The state of a mapping nobody has bound yet. Mirrors the v20 migration,
    /// whose `LIKE '%pass://%'` ignores ASCII case.
    static func initial(forReference reference: String) -> Self {
        reference.range(of: "pass://", options: [.caseInsensitive, .literal]) == nil ? .literal : .pending
    }
}

nonisolated struct RunProfileEnvMapping: Sendable, FetchableRecord, PersistableRecord, Identifiable {
    var id: Int64?
    let profileId: Int64
    let envVariable: String
    /// The original reference text, or the literal value.
    let secretReference: String
    let state: RunMappingState
    let vaultId: String?
    let itemId: String?
    /// Stored as `fieldJSON`.
    let field: RunItemField?
    let totpOutput: RunTOTPOutput?

    static let databaseTableName = "runProfileEnvMappings"

    init(
        id: Int64?,
        profileId: Int64,
        envVariable: String,
        secretReference: String,
        state: RunMappingState? = nil,
        vaultId: String? = nil,
        itemId: String? = nil,
        field: RunItemField? = nil,
        totpOutput: RunTOTPOutput? = nil
    ) {
        self.id = id
        self.profileId = profileId
        self.envVariable = envVariable
        self.secretReference = secretReference
        self.state = state ?? .initial(forReference: secretReference)
        self.vaultId = vaultId
        self.itemId = itemId
        self.field = field
        self.totpOutput = totpOutput
    }

    /// Stored values this version can't read make the row need re-picking
    /// instead of failing the whole profile.
    init(row: Row) throws {
        let storedState = RunMappingState(rawValue: row["state"])
        let fieldJSON: String? = row["fieldJSON"]
        let field = fieldJSON.flatMap { try? JSONDecoder().decode(RunItemField.self, from: Data($0.utf8)) }
        let storedTOTP: String? = row["totpOutput"]
        let totpOutput = storedTOTP.flatMap(RunTOTPOutput.init(rawValue:))
        let isReadable = (fieldJSON == nil || field != nil) && (storedTOTP == nil || totpOutput != nil)

        self.init(
            id: row["id"],
            profileId: row["profileId"],
            envVariable: row["envVariable"],
            secretReference: row["secretReference"],
            state: isReadable ? storedState ?? .needsRepick : .needsRepick,
            vaultId: row["vaultId"],
            itemId: row["itemId"],
            field: field,
            totpOutput: totpOutput
        )
    }

    func encode(to container: inout PersistenceContainer) throws {
        container["id"] = id
        container["profileId"] = profileId
        container["envVariable"] = envVariable
        container["secretReference"] = secretReference
        container["state"] = state.rawValue
        container["vaultId"] = vaultId
        container["itemId"] = itemId
        container["fieldJSON"] = try field.map { try Self.fieldJSON($0) }
        container["totpOutput"] = totpOutput?.rawValue
    }

    static func fieldJSON(_ field: RunItemField) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(bytes: try encoder.encode(field), encoding: .utf8) ?? ""
    }

    mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }
}

/// The outcome of trying to bind a pending mapping.
nonisolated enum RunMappingBindingResult: Sendable {
    case bound(vaultId: String, itemId: String, field: RunItemField, totpOutput: RunTOTPOutput?)
    case needsRepick
}
