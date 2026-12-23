import Foundation

/// Items a successful `item list` left out of its JSON, recognised from Pass CLI's default
/// `error!` log lines on stderr. Pass CLI skips an item it cannot open (missing key, failed
/// decryption, or content its item model cannot parse, such as a newer item type) instead of
/// failing the list. Without this evidence such an item looks deleted.
///
/// Only fixed message prefixes are matched, directly in the stderr bytes, and only item IDs are
/// copied out: no other stderr text is decoded, logged, stored, or returned.
nonisolated struct CLIOmittedItemsReport: Sendable, Equatable {
    var itemIDs: Set<String> = []
    /// A skip message was logged but its item ID could not be read.
    var hasUnidentifiedItems = false

    static let none = CLIOmittedItemsReport()

    var isEmpty: Bool { itemIDs.isEmpty && !hasUnidentifiedItems }

    /// Messages logged by `pass/src/item/open.rs` (unchanged from 2.4.2 through 2.8.2) when a
    /// vault or folder listing skips an item, each formatted as `<prefix><item id>: <error>`.
    /// Every skip there names its item; the ID-less `Error decrypting item key`/`content` lines
    /// come from inner helpers and are followed by one of these. An item-share listing fails
    /// the whole command instead of skipping, so it never reaches this scan.
    private static let identifiedPrefixes: [[UInt8]] = [
        "Error getting item key for item ",
        "Error decoding item content for item ",
        "Error decrypting item content for item ",
        "Error parsing item data for item ",
        "Error parsing item state for item "
    ].map { Array($0.utf8) }

    private static func isIDByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
             UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "_"),
             UInt8(ascii: "="), UInt8(ascii: "+"), UInt8(ascii: "/"):
            true
        default:
            false
        }
    }

    private static func isIDTerminator(_ byte: UInt8) -> Bool {
        byte == UInt8(ascii: ":") || byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t")
            || byte == UInt8(ascii: "\r") || byte == UInt8(ascii: "\n")
    }

    static func scan(stderr: Data) -> CLIOmittedItemsReport {
        var report = CLIOmittedItemsReport()
        guard !stderr.isEmpty else { return report }
        stderr.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            let bytes = buffer.bindMemory(to: UInt8.self)
            for prefix in identifiedPrefixes {
                var searchStart = bytes.startIndex
                while let match = firstIndex(of: prefix, in: bytes, from: searchStart) {
                    let idStart = match + prefix.count
                    var idEnd = idStart
                    while idEnd < bytes.endIndex, !isIDTerminator(bytes[idEnd]) { idEnd += 1 }
                    let id = bytes[idStart..<idEnd]
                    if !id.isEmpty, id.allSatisfy(isIDByte), let itemID = String(bytes: id, encoding: .ascii) {
                        report.itemIDs.insert(itemID)
                    } else {
                        report.hasUnidentifiedItems = true
                    }
                    searchStart = idEnd
                }
            }
        }
        return report
    }

    private static func firstIndex(
        of needle: [UInt8], in haystack: UnsafeBufferPointer<UInt8>, from start: Int
    ) -> Int? {
        guard let first = needle.first, haystack.endIndex - start >= needle.count else { return nil }
        var index = start
        while index <= haystack.endIndex - needle.count {
            if haystack[index] == first, haystack[index..<(index + needle.count)].elementsEqual(needle) {
                return index
            }
            index += 1
        }
        return nil
    }
}
