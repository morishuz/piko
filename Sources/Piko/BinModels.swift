import Foundation

/// Device-reported identity is a mismatch check, not a globally unique identifier.
/// Numeric MTP storage/object handles are deliberately not persisted.
struct BinStorageIdentity: Codable, Equatable, Sendable {
    let manufacturer: String
    let model: String
    let serialNumber: String
    let volumeLabel: String
    let storageDescription: String
    let capacity: UInt64

    /// A Bin must not be lost because the device was renamed, updated or its
    /// card relabelled. A serial number is decisive; without one, the model and
    /// at least one description of the storage must still agree.
    func isSameStorage(as other: Self) -> Bool {
        guard manufacturer == other.manufacturer, serialNumber == other.serialNumber else { return false }
        if !serialNumber.isEmpty, !serialNumber.allSatisfy({ $0 == "0" }) { return true }
        return model == other.model && (capacity == other.capacity
            || !volumeLabel.isEmpty && volumeLabel == other.volumeLabel
            || !storageDescription.isEmpty && storageDescription == other.storageDescription)
    }
}

protocol MTPBinBackend: MTPFolderUploadBackend, MTPMoveBackend {
    /// A complete hidden-inclusive listing. With `reuse`, entries this session
    /// read moments ago need not be read again.
    func binContents(storageID: UInt32, path: String, reuse: Bool) async throws -> [MTPFile]
    func supportsBinDeletion(storageID: UInt32) async -> Bool
    func deleteBinItem(storageID: UInt32, file: MTPFile, within root: String) async throws
    func supportsBin(storageID: UInt32) async -> Bool
    func binIdentity(storageID: UInt32) async throws -> BinStorageIdentity
}

enum BinError: LocalizedError, Equatable {
    case missing, unsupported, invalidEntry, emptyEntry, changed, uncertain, deletionUncertain
    case preparationSessionChanged
    case conflict(String)
    var errorDescription: String? {
        switch self {
        case .missing: "The Bin is no longer on this device. Refresh and try again."
        case .unsupported: "This device doesn't support the Bin."
        case .invalidEntry: "Piko doesn't recognise this Bin item, so it can't restore it. You can still find it in the Piko Bin folder on the device."
        case .emptyEntry: "This Bin entry is empty. The item may already have been restored or moved."
        case .changed: "This item has changed since it was listed. Refresh and select it again."
        case .preparationSessionChanged: "The connection was interrupted, so nothing was moved. Select the item and try again."
        case .deletionUncertain: "Piko couldn't confirm the deletion. Reconnect and check the Bin before continuing."
        case .uncertain: "Piko couldn't confirm the move. Reconnect and check the Bin before continuing."
        case .conflict(let path): "“\((path as NSString).lastPathComponent)” is already in \(Notice.folder((path as NSString).deletingLastPathComponent)), so it wasn't restored. Move or rename the existing item, then try again."
        }
    }
}

enum BinLayout {
    static let rootName = "Piko Bin"
    static let root = "/" + rootName
    // A navigation destination, never a path passed to an MTP operation.
    static let overview = "piko:bin"
    static let markerName = "Piko-Bin.json"
    /// Android's signal that galleries should not show this folder's media.
    static let noMediaName = ".nomedia"
    /// Files Piko keeps in the Bin's top folder that are not binned items.
    static func isHousekeeping(_ name: String) -> Bool { name == markerName || name == noMediaName }
    static let metadataName = "Restore.json"
    static let payloadName = "Files"
    static func isCandidateRoot(_ path: String) -> Bool {
        guard (path as NSString).deletingLastPathComponent == "/" else { return false }
        let name = (path as NSString).lastPathComponent
        let prefix = rootName + "-"
        return name == rootName || (name.hasPrefix(prefix) && UUID(uuidString: String(name.dropFirst(prefix.count))) != nil)
    }
    static func contains(_ path: String, in ancestor: String) -> Bool {
        let path = RemotePath.collisionKey(path)
        let ancestor = RemotePath.collisionKey(ancestor)
        return path == ancestor || path.hasPrefix(ancestor + "/")
    }
    static func validateSource(_ file: MTPFile, roots: [String] = []) throws {
        try RemotePath.validate(file.parentPath)
        try RemotePath.validateName(file.name)
        guard file.path == RemotePath.appending(file.name, to: file.parentPath),
            !roots.contains(where: { contains(file.path, in: $0) || (file.isFolder && contains($0, in: file.path)) })
        else { throw BinError.invalidEntry }
    }
}

/// This marker identifies our directory; a matching name alone grants no ownership.
struct BinMarker: Codable, Equatable, Sendable {
    let format: String
    let version: Int
    let id: UUID
    let storage: BinStorageIdentity
    init(storage: BinStorageIdentity, id: UUID = UUID()) {
        format = "org.piko.device-bin"
        version = 1
        self.id = id
        self.storage = storage
    }
    func matches(_ identity: BinStorageIdentity) -> Bool {
        format == "org.piko.device-bin" && version == 1 && storage.isSameStorage(as: identity)
    }
}

struct BinRecord: Codable, Equatable, Sendable {
    let version: Int
    let entryID: UUID
    let storage: BinStorageIdentity
    let originalParent: String
    let originalName: String
    let isFolder: Bool
    let size: Int64
    let originalDate: String
    let binnedAt: Date

    init(file: MTPFile, storage: BinStorageIdentity, entryID: UUID, roots: [String] = []) throws {
        try BinLayout.validateSource(file, roots: roots)
        version = 1
        self.entryID = entryID
        self.storage = storage
        originalParent = file.parentPath
        originalName = file.name
        isFolder = file.isFolder
        size = file.size
        originalDate = file.dateAdded
        binnedAt = Date()
    }

    var entryName: String {
        var label = String(originalName.prefix(60))
        while label.utf16.count > 100 { label.removeLast() }
        return "Piko-\(label)-\(entryID.uuidString)"
    }
    var originalPath: String { RemotePath.appending(originalName, to: originalParent) }

    func validate(entryName: String, storage: BinStorageIdentity, roots: [String]) throws {
        guard version == 1, self.entryName == entryName, self.storage.isSameStorage(as: storage) else {
            throw BinError.invalidEntry
        }
        do {
            try RemotePath.validate(originalParent)
            try RemotePath.validateName(originalName)
        } catch { throw BinError.invalidEntry }
        guard originalParent.split(separator: "/").count <= 128, originalName.utf16.count <= 254,
            !roots.contains(where: { BinLayout.contains(originalPath, in: $0) || (isFolder && BinLayout.contains($0, in: originalPath)) }) else {
            throw BinError.invalidEntry
        }
    }
}

/// Rows carry real payload handles; recovery folders stay separate from the
/// files used for browsing and downloading. No synthetic MTP metadata is sent.
struct BinListing: Sendable {
    struct Item: Sendable {
        let file: MTPFile
        let entry: MTPFile
        let originalPath: String?
    }
    let roots: [String]
    /// Only validated recovery entries are eligible for Empty Bin.
    let entries: [MTPFile]
    let items: [Item]
    var files: [MTPFile] {
        items.map(\.file).sorted {
            if $0.isFolder != $1.isFolder { return $0.isFolder }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }
    var retainedEntryCount: Int { entries.count - items.filter { $0.originalPath != nil }.count }
    func item(for file: MTPFile) -> Item? { items.first { $0.file == file } }
}
