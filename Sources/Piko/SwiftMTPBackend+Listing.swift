import Foundation
import MTPUSB
import MTPWire

/// Reading folders: path resolution, listings and the metadata cache.
extension SwiftMTPBackend {
    /// Metadata already read from the current session. Folder handles are
    /// revalidated on every use. Entries are reused only for handles the device
    /// still lists, and only for a short time, so a rename made on the device
    /// during a long batch is noticed. Never survives a session replacement.
    struct DirectoryCache {
        struct FolderKey: Hashable { let storageID: UInt32; let path: Data }
        struct ListingKey: Hashable { let storageID: UInt32; let parent: UInt32 }
        struct Listing { let path: Data; let readAt: ContinuousClock.Instant; var entries: [UInt32: MTPFile] }
        static let lifetime = Duration.seconds(60)
        static let listingLimit = 8
        let generation: UUID
        var folders: [FolderKey: UInt32] = [:]
        var listings: [ListingKey: Listing] = [:]

        mutating func store(_ listing: Listing, for key: ListingKey) {
            listings[key] = listing
            while listings.count > Self.listingLimit,
                let oldest = listings.min(by: { $0.value.readAt < $1.value.readAt }) {
                listings[oldest.key] = nil
            }
        }
    }

    /// Writing into a folder can change that folder's own metadata.
    func forgetMetadata(of handles: UInt32...) {
        guard var cache = directoryCache else { return }
        directoryCache = nil
        for key in cache.listings.keys {
            for handle in handles { cache.listings[key]?.entries[handle] = nil }
        }
        directoryCache = cache
    }

    /// Who is reading a directory decides what one unusable item means.
    enum ListingMode {
        /// Display: hide it and say so.
        case browse
        /// A complete view is required: refuse, but keep the connection.
        case strict
        /// Locating or conflict-checking a name: an unusable name is irrelevant.
        case resolve
    }

    func contents(storageID: UInt32, path: String, showHiddenFiles: Bool) async throws -> [MTPFile] {
        try await gate.run {
            try await self.contentsImpl(storageID: storageID, path: path,
                showHiddenFiles: showHiddenFiles, mode: .strict).files
        }
    }

    func binContents(storageID: UInt32, path: String, reuse: Bool) async throws -> [MTPFile] {
        try await gate.run {
            try await self.contentsImpl(storageID: storageID, path: path,
                showHiddenFiles: true, mode: .strict, reuse: reuse).files
        }
    }

    func browseContents(storageID: UInt32, path: String, showHiddenFiles: Bool) async throws -> MTPDirectoryListing {
        try await gate.run {
            try await self.contentsImpl(storageID: storageID, path: path,
                showHiddenFiles: showHiddenFiles, mode: .browse)
        }
    }

    private func contentsImpl(storageID: UInt32, path: String, showHiddenFiles: Bool,
                              mode: ListingMode, reuse: Bool = false) async throws -> MTPDirectoryListing {
        try RemotePath.validate(path)
        guard let connection, connection.storageIDs.contains(storageID) else {
            throw BackendSessionError.reconnectRequired
        }
        let session = connection.session
        do {
            let directory = try await resolveDirectory(session: session, generation: connection.generation,
                storageID: storageID, path: path, mode: mode, reuse: reuse)
            let files = directory.entries.filter { showHiddenFiles || !$0.name.hasPrefix(".") }
                .sorted(by: MTPFile.browserOrder)
            return MTPDirectoryListing(files: files, unavailableCount: directory.unavailableCount)
        } catch {
            if await invalidateIfNeeded(error, session: session) {
                throw await sessionFailure(session)
            }
            throw error
        }
    }

    struct ResolvedDirectory: Sendable {
        let handle: UInt32
        let entries: [MTPFile]
        let unavailableCount: Int
    }

    /// Resolves every path from fresh device metadata. Writes and transfer
    /// planning require a complete, hidden-inclusive view. Only UI browsing may
    /// skip a handle the device explicitly reports as no longer existing.
    func resolveDirectory(
        session: ReadSession, generation: UUID, storageID: UInt32, path: String,
        mode: ListingMode = .resolve, reuse: Bool = false
    ) async throws -> ResolvedDirectory {
        let components = path.split(separator: "/")
        guard components.count <= 128 else { throw BackendError.invalidPath(path) }
        var parent = UInt32.max
        var parentPath = "/"
        var ancestors: Set<UInt32> = []
        var unavailableCount = 0
        for component in components {
            let componentBytes = Data(component.utf8)
            let folderPath = RemotePath.appending(String(component), to: parentPath)
            // A folder found earlier needs one metadata read, not a fresh
            // listing of every sibling.
            if let known = try await knownFolder(session: session, generation: generation,
                storageID: storageID, parent: parent, path: folderPath, name: componentBytes) {
                guard ancestors.insert(known).inserted else { throw SwiftBackendError.invalidMetadata }
                parent = known
                parentPath = folderPath
                continue
            }
            let listing = try await list(session: session, generation: generation, storageID: storageID,
                parent: parent, path: parentPath, mode: mode == .browse ? .browse : .resolve, reuse: false)
            unavailableCount += listing.unavailableCount
            let matches = listing.files.filter { Data($0.name.utf8) == componentBytes && $0.isFolder }
            guard let folder = matches.first else { throw BackendError.invalidPath(path) }
            guard matches.count == 1 else { throw SwiftBackendError.unusableItems(parentPath) }
            guard ancestors.insert(folder.id).inserted else { throw SwiftBackendError.invalidMetadata }
            parent = folder.id
            parentPath = folder.path
        }
        let listing = try await list(session: session, generation: generation, storageID: storageID,
            parent: parent, path: path, mode: mode, reuse: reuse)
        return ResolvedDirectory(handle: parent, entries: listing.files,
            unavailableCount: unavailableCount + listing.unavailableCount)
    }

    private func knownFolder(
        session: ReadSession, generation: UUID, storageID: UInt32, parent: UInt32, path: String, name: Data
    ) async throws -> UInt32? {
        let key = DirectoryCache.FolderKey(storageID: storageID, path: Data(path.utf8))
        guard let cache = directoryCache, cache.generation == generation,
            let handle = cache.folders[key] else { return nil }
        do {
            let info = try await session.objectInfo(handle: handle)
            if info.isDirectory, info.storageID == storageID, parentMatches(info.parent, expected: parent),
                Data(info.filename.utf8) == name { return handle }
        } catch let error as WireError {
            guard case .response = error, await session.isUsable else { throw error }
        }
        directoryCache?.folders[key] = nil
        return nil
    }

    private func list(
        session: ReadSession, generation: UUID, storageID: UInt32, parent: UInt32, path: String,
        mode: ListingMode, reuse: Bool
    ) async throws -> MTPDirectoryListing {
        let handles: [UInt32]
        do {
            handles = try await session.objectHandles(storageID: storageID, parent: parent)
            diagnostics?.record(.directoryDetails, operation: ReadOperation.objectHandles.rawValue, response: 0x2001,
                sessionID: session.diagnosticSessionID,
                details: .directory(path: path, storageID: storageID, parentHandle: parent,
                    handles: handles, totalHandles: handles.count))
        } catch {
            diagnostics?.record(.directoryDetails, operation: ReadOperation.objectHandles.rawValue,
                response: Self.responseCode(error), failure: .classify(error),
                sessionID: session.diagnosticSessionID,
                details: .directory(path: path, storageID: storageID, parentHandle: parent,
                    handles: [], totalHandles: nil))
            throw error
        }
        guard handles.count <= Self.listingLimit, Set(handles).count == handles.count,
            handles.allSatisfy({ $0 != 0 && $0 != UInt32.max && $0 != parent })
        else { throw SwiftBackendError.invalidMetadata }
        var result: [MTPFile] = []
        var unavailableCount = 0
        var nameCounts: [Data: Int] = [:]
        if directoryCache?.generation != generation { directoryCache = DirectoryCache(generation: generation) }
        let cacheKey = DirectoryCache.ListingKey(storageID: storageID, parent: parent)
        let pathBytes = Data(path.utf8)
        let previous = directoryCache?.listings[cacheKey].flatMap { cached in
            reuse && cached.path == pathBytes
                && ContinuousClock.now - cached.readAt < DirectoryCache.lifetime ? cached : nil
        }
        // Age counts from the start of the oldest reused read.
        let readAt = previous?.readAt ?? ContinuousClock.now
        for handle in handles {
            try Task.checkCancellation()
            if let known = previous?.entries[handle] {
                nameCounts[Data(known.name.utf8), default: 0] += 1
                result.append(known)
                continue
            }
            let info: ObjectInfo
            do {
                info = try await session.objectInfo(handle: handle)
                if diagnostics?.recordsDetails == true {
                    diagnostics?.record(.objectDetails, operation: ReadOperation.objectInfo.rawValue, response: 0x2001,
                        sessionID: session.diagnosticSessionID,
                        details: .object(directory: path, storageID: storageID, parentHandle: parent,
                            objectHandle: handle, metadata: DiagnosticFileMetadata(info)))
                }
            } catch {
                diagnostics?.record(.objectDetails, operation: ReadOperation.objectInfo.rawValue,
                    response: Self.responseCode(error), failure: .classify(error),
                    sessionID: session.diagnosticSessionID,
                    details: .object(directory: path, storageID: storageID, parentHandle: parent,
                        objectHandle: handle, metadata: nil))
                if case WireError.response(0x2009) = error, mode == .browse {
                    unavailableCount += 1
                    continue
                }
                throw error
            }
            do { try RemotePath.validateName(info.filename) } catch {
                // Such an item cannot be addressed by a safe path.
                if mode == .strict { throw SwiftBackendError.unusableItems(path) }
                unavailableCount += 1
                continue
            }
            let file = try await remoteFile(info, session: session, handle: handle, storageID: storageID,
                parent: parent, path: path, generation: generation)
            nameCounts[Data(file.name.utf8), default: 0] += 1
            result.append(file)
        }
        // Literally indistinguishable siblings share one path. Never guess
        // which was meant: hide or refuse them, except in conflict checks.
        let ambiguous = Set(nameCounts.filter { $0.value > 1 }.keys)
        if mode != .resolve, !ambiguous.isEmpty {
            guard mode == .browse else { throw SwiftBackendError.unusableItems(path) }
            let total = result.count
            result.removeAll { ambiguous.contains(Data($0.name.utf8)) }
            unavailableCount += total - result.count
        }
        if directoryCache?.generation == generation {
            directoryCache?.store(.init(path: pathBytes, readAt: readAt,
                entries: Dictionary(uniqueKeysWithValues: result.map { ($0.id, $0) })), for: cacheKey)
            for file in result where file.isFolder && !ambiguous.contains(Data(file.name.utf8)) {
                directoryCache?.folders[.init(storageID: storageID, path: Data(file.path.utf8))] = file.id
            }
        }
        return MTPDirectoryListing(files: result, unavailableCount: unavailableCount)
    }

    private static func responseCode(_ error: any Error) -> UInt16? {
        if case WireError.response(let code) = error { return code }
        return nil
    }

    /// Files of 4 GiB or more need a second read for their real size. A device
    /// that cannot provide it reports an unknown size.
    func remoteFile(
        _ info: ObjectInfo, session: ReadSession, handle: UInt32, storageID: UInt32, parent: UInt32,
        path: String, generation: UUID
    ) async throws -> MTPFile {
        var size: Int64?
        if !info.isDirectory, info.byteCount == nil,
            connection?.operations.contains(ReadSession.getObjectPropertyValueCode) == true {
            do { size = Int64(exactly: try await session.objectSize(handle: handle)) }
            catch let error as WireError {
                guard case .response = error, await session.isUsable else { throw error }
            }
        }
        return try makeFile(info, size: size, handle: handle, storageID: storageID,
            parent: parent, path: path, generation: generation)
    }

    private func makeFile(
        _ info: ObjectInfo, size: Int64? = nil, handle: UInt32, storageID: UInt32, parent: UInt32,
        path: String, generation: UUID
    ) throws -> MTPFile {
        guard info.storageID == storageID,
            parentMatches(info.parent, expected: parent)
        else { throw SwiftBackendError.invalidMetadata }
        do { try RemotePath.validateName(info.filename) } catch { throw SwiftBackendError.invalidMetadata }
        return MTPFile(
            sessionID: generation,
            size: info.isDirectory ? 0 : info.byteCount.map { Int64($0) } ?? size ?? -1,
            isFolder: info.isDirectory,
            dateAdded: info.modificationDate.isEmpty ? info.captureDate : info.modificationDate,
            name: info.filename, path: RemotePath.appending(info.filename, to: path),
            parentPath: path, fileExtension: (info.filename as NSString).pathExtension,
            parentID: info.parent, id: handle)
    }

    func parentMatches(_ actual: UInt32, expected: UInt32) -> Bool {
        actual == expected || (expected == UInt32.max && actual == 0)
    }
}
