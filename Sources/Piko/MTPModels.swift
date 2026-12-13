import Foundation

struct MTPStorage: Identifiable, Hashable, Sendable {
    let id: UInt32
    let info: MTPStorageInfo


    var displayName: String {
        if !info.storageDescription.isEmpty {
            return info.storageDescription
        }
        if !info.volumeLabel.isEmpty {
            return info.volumeLabel
        }
        return "Storage \(id)"
    }
}

struct MTPStorageInfo: Hashable, Sendable {
    let storageType: UInt16
    let filesystemType: UInt16
    let accessCapability: UInt16
    let maxCapacity: UInt64
    let freeSpaceInBytes: UInt64
    let freeSpaceInImages: UInt32
    let storageDescription: String
    let volumeLabel: String

}

struct MTPFile: Identifiable, Hashable, Sendable {
    // Device selections may not be reused after reconnect. Demo entries
    // do not belong to a hardware session.
    var sessionID: UUID? = nil
    let size: Int64
    let isFolder: Bool
    let dateAdded: String
    let name: String
    let path: String
    let parentPath: String
    let fileExtension: String
    let parentID: UInt32
    let id: UInt32

}

extension MTPFile {
    /// Finder-like order: folders first, then names as people sort them.
    static func browserOrder(_ a: MTPFile, _ b: MTPFile) -> Bool { FileSort().inOrder(a, b) }
}

/// The column the file list is sorted by. Folders always stay first, and
/// equal values fall back to the name so the order never jumps around.
struct FileSort: Equatable, Sendable {
    enum Key: String, Sendable { case name, date, size }
    var key: Key = .name
    var ascending = true

    func inOrder(_ a: MTPFile, _ b: MTPFile) -> Bool {
        if a.isFolder != b.isFolder { return a.isFolder }
        let byName = a.name.localizedStandardCompare(b.name)
        let result: ComparisonResult
        switch key {
        case .name: result = byName
        case .size: result = a.size == b.size ? byName : (a.size < b.size ? .orderedAscending : .orderedDescending)
        case .date:
            let (x, y) = (Self.dateKey(a.dateAdded), Self.dateKey(b.dateAdded))
            result = x == y ? byName : (x < y ? .orderedAscending : .orderedDescending)
        }
        return ascending ? result == .orderedAscending : result == .orderedDescending
    }

    /// Device dates come as "20240131T235900" or "2024-01-31T23:59:00"; their
    /// first 14 digits order correctly as text. Missing dates sort as oldest.
    static func dateKey(_ raw: String) -> String { String(raw.filter(\.isASCIIDigit).prefix(14)) }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}
