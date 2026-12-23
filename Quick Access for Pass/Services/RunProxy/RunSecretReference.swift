import Foundation

/// A typed `pass://VAULT/ITEM/FIELD[?totp=code|uri]` reference, read with the meaning Pass CLI
/// 2.8.2's `run` gives it. Used only to migrate existing mappings to bound fields.
///
/// Parsing is deliberately narrower than Pass CLI's: anything unusual (quoting, surrounding
/// whitespace, a fragment, an empty or trailing segment, characters a URI would reject, an
/// unknown `totp` value, …) yields nil, and the mapping needs re-picking.
nonisolated struct RunSecretReference: Equatable, Sendable {
    /// Vault name, or a share ID when both this and `item` look like IDs.
    let vault: String
    /// Item title, or an item ID when both this and `vault` look like IDs.
    let item: String
    /// Field name; further path segments are joined with "/".
    let field: String
    let totp: RunTOTPOutput

    /// Pass CLI treats a vault/item pair as IDs only when both have the shape of an ID.
    var usesIDs: Bool { Self.looksLikeID(vault) && Self.looksLikeID(item) }

    static func looksLikeID(_ value: String) -> Bool {
        value.utf8.count == 88 && value.hasSuffix("==")
    }

    static func parse(_ raw: String) -> RunSecretReference? {
        let prefix = "pass://"
        guard raw.hasPrefix(prefix),
              raw.trimmingCharacters(in: .whitespacesAndNewlines) == raw,
              !raw.contains("#"), !raw.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else { return nil }
        let rest = raw.dropFirst(prefix.count)
        let pathPart: Substring
        let query: Substring?
        if let mark = rest.firstIndex(of: "?") {
            pathPart = rest[..<mark]
            query = rest[rest.index(after: mark)...]
        } else {
            pathPart = rest
            query = nil
        }

        let segments = pathPart.split(separator: "/", omittingEmptySubsequences: false)
        guard segments.count >= 3, !segments.contains(where: \.isEmpty),
              isValid(segments[0], allowed: hostCharacters),
              segments.dropFirst().allSatisfy({ isValid($0, allowed: pathCharacters) }),
              let vault = segments[0].removingPercentEncoding,
              let item = segments[1].removingPercentEncoding
        else { return nil }
        var fieldParts: [String] = []
        for segment in segments.dropFirst(2) {
            guard let decoded = segment.removingPercentEncoding else { return nil }
            fieldParts.append(decoded)
        }
        guard !vault.isEmpty, !item.isEmpty, fieldParts.allSatisfy({ !$0.isEmpty }) else { return nil }

        guard let totp = totpOutput(query) else { return nil }
        return RunSecretReference(vault: vault, item: item, field: fieldParts.joined(separator: "/"), totp: totp)
    }

    /// The first `totp=` pair decides; an empty value means the default. Other values are
    /// errors in Pass CLI, so they stay with it.
    private static func totpOutput(_ query: Substring?) -> RunTOTPOutput? {
        guard let query else { return .code }
        guard isValid(query, allowed: queryCharacters) else { return nil }
        for pair in query.split(separator: "&", omittingEmptySubsequences: false) {
            guard let equals = pair.firstIndex(of: "=") else { continue }
            guard pair[..<equals] == "totp" else { continue }
            switch pair[pair.index(after: equals)...] {
            case "", "code": return .code
            case "uri": return .uri
            default: return nil
            }
        }
        return .code
    }

    // RFC 3986 characters, plus space and non-ASCII, which Pass CLI percent-encodes before parsing.
    private static let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
    private static let subDelimiters = CharacterSet(charactersIn: "!$&'()*+,;=")
    private static let hostCharacters = unreserved.union(subDelimiters).union(CharacterSet(charactersIn: "% "))
    private static let pathCharacters = hostCharacters.union(CharacterSet(charactersIn: ":@"))
    private static let queryCharacters = pathCharacters.union(CharacterSet(charactersIn: "/?"))

    private static func isValid(_ text: Substring, allowed: CharacterSet) -> Bool {
        let scalars = Array(text.unicodeScalars)
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            if scalar == "%" {
                guard index + 2 < scalars.count,
                      scalars[index + 1].properties.isASCIIHexDigit, scalars[index + 2].properties.isASCIIHexDigit
                else { return false }
                index += 3
                continue
            }
            guard !scalar.isASCII || allowed.contains(scalar) else { return false }
            index += 1
        }
        return true
    }
}
