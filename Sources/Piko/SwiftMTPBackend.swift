import Foundation
import MTPUSB
import MTPWire

enum SwiftBackendError: LocalizedError, Equatable {
    case missingOperations([UInt16])
    case invalidMetadata, staleSelection, unsupportedSize
    case unusableItems(String)

    var errorDescription: String? {
        switch self {
        case .missingOperations(let codes):
            "This device doesn't support the features Piko needs to read it. (Missing: "
                + codes.map { String(format: "0x%04X", $0) }.joined(separator: ", ") + ")"
        case .invalidMetadata:
            "The device sent confusing information about its files. Disconnect and reconnect it, then try again."
        case .staleSelection:
            "This item has changed since it was listed. Refresh and select it again."
        case .unsupportedSize:
            "This device can't transfer files larger than 4 GB."
        case .unusableItems(let path):
            "“\(Notice.folder(path))” contains items with invalid or duplicate names. Rename them on the device, then try again."
        }
    }
}

struct MTPConnectionOutOfSync: LocalizedError, DiagnosticError {
    let underlying: any Error
    var errorDescription: String? {
        "The device is still busy with an earlier transfer. Unplug the USB cable and plug it back in, unlock the device and choose File Transfer, then click Connect."
    }
    var diagnosticFailure: DiagnosticFailure { .classify(underlying) }
}

/// Some Android devices acknowledge OpenSession before publishing their
/// storage. Retrying only a fully successful, empty GetStorageIDs response is
/// read-only and cannot replay a partial USB/MTP transaction.
struct StorageReadinessPolicy: Sendable {
    let retryDelays: [Duration]
    let wait: @Sendable (Duration) async throws -> Void

    static let standard = StorageReadinessPolicy(
        retryDelays: [
            .zero, .milliseconds(150), .milliseconds(350), .milliseconds(750),
            .milliseconds(1_500),
        ],
        wait: { try await Task.sleep(for: $0) })
}

/// Connection setup may race a device still releasing its USB interface.
/// Retry only transient setup failures, including when restoring a session;
/// the interrupted file operation is never replayed.
struct ConnectionRecoveryPolicy: Sendable {
    let replacementSettleDelay: Duration
    let retryDelays: [Duration]
    let wait: @Sendable (Duration) async throws -> Void

    init(
        replacementSettleDelay: Duration = .zero, retryDelays: [Duration],
        wait: @escaping @Sendable (Duration) async throws -> Void
    ) {
        self.replacementSettleDelay = replacementSettleDelay
        self.retryDelays = retryDelays
        self.wait = wait
    }

    static let standard = ConnectionRecoveryPolicy(
        replacementSettleDelay: .milliseconds(750),
        retryDelays: [
            .milliseconds(500), .milliseconds(1_500), .milliseconds(3_000),
        ],
        wait: { try await Task.sleep(for: $0) })
}

/// Native app adapter. A fresh transport factory is required for every
/// connection. Initial hardware access starts on Connect; recovery can replace
/// an already connected device's session after a failed operation.
actor SwiftMTPBackend: MTPFolderUploadBackend, MTPFreshSessionBackend, MTPBinBackend, MTPThumbnailBackend {
    nonisolated let capabilities: BackendCapabilities
    /// The largest file plain MTP can describe; bigger ones need 64-bit operations.
    private static let ordinarySizeLimit = Int64(UInt32.max) - 13
    nonisolated let maximumUploadFileSize: Int64? = ordinarySizeLimit
    private let makeTransport: @Sendable () async throws -> any MTPBulkTransport
    private let gate = OperationGate()
    private let diagnostics: DiagnosticLog?
    private let connectionRecovery: ConnectionRecoveryPolicy
    private let storageReadiness: StorageReadinessPolicy
    /// Installed atomically after connection succeeds; cleared as one unit.
    private struct ConnectedSession {
        let session: ReadSession
        let details: MTPDeviceDetails
        let generation: UUID
        let storageIDs: Set<UInt32>
        var writableStorageIDs: Set<UInt32>
        let operations: Set<UInt16>
        let binIdentities: [UInt32: BinStorageIdentity]
        var sampleSupport: [UInt16: Bool] = [:]
    }
    private var connection: ConnectedSession?
    private static let listingLimit = 100_000

    /// Metadata already read from the current session. Folder handles are
    /// revalidated on every use. Entries are reused only for handles the device
    /// still lists, and only for a short time, so a rename made on the device
    /// during a long batch is noticed. Never survives a session replacement.
    private struct DirectoryCache {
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
    private var directoryCache: DirectoryCache?

    /// Writing into a folder can change that folder's own metadata.
    private func forgetMetadata(of handles: UInt32...) {
        guard var cache = directoryCache else { return }
        directoryCache = nil
        for key in cache.listings.keys {
            for handle in handles { cache.listings[key]?.entries[handle] = nil }
        }
        directoryCache = cache
    }

    /// Who is reading a directory decides what one unusable item means.
    private enum ListingMode {
        /// Display: hide it and say so.
        case browse
        /// A complete view is required: refuse, but keep the connection.
        case strict
        /// Locating or conflict-checking a name: an unusable name is irrelevant.
        case resolve
    }

    init(
        canCancelActiveTransfer: Bool = false,
        diagnostics: DiagnosticLog? = nil,
        connectionRecovery: ConnectionRecoveryPolicy = .standard,
        storageReadiness: StorageReadinessPolicy = .standard,
        makeTransport: @escaping @Sendable () async throws -> any MTPBulkTransport
    ) {
        self.capabilities = BackendCapabilities(reportsProgress: true, canCancelActiveTransfer: canCancelActiveTransfer)
        self.diagnostics = diagnostics
        self.connectionRecovery = connectionRecovery
        self.storageReadiness = storageReadiness
        self.makeTransport = makeTransport
    }

    func deviceDetails() async -> MTPDeviceDetails? { connection?.details }

    func connect() async throws -> [MTPStorage] {
        try await gate.run { try await self.connectImpl() }
    }

    func replaceSession() async throws -> [MTPStorage] {
        try await gate.run { try await self.replaceSessionImpl() }
    }

    private func replaceSessionImpl() async throws -> [MTPStorage] {
        if let connection { await discard(connection.session) }
        let settle = connectionRecovery.replacementSettleDelay
        if settle > .zero {
            diagnostics?.record(
                .recoveryWait, recoveryAttempt: 1,
                delayMilliseconds: Self.milliseconds(settle))
            try await connectionRecovery.wait(settle)
        }
        return try await connectImpl()
    }

    private func connectImpl() async throws -> [MTPStorage] {
        guard connection == nil else { throw BackendError.busy }
        diagnostics?.resetCapabilities()
        var retryDelays = connectionRecovery.retryDelays.makeIterator()
        var attempt = 1
        while true {
            try Task.checkCancellation()
            let started = DiagnosticLog.start()
            do {
                let result = try await DiagnosticContext.$recoveryAttempt.withValue(
                    DiagnosticContext.recoveryID == nil ? nil : attempt
                ) {
                    try await connectOnce()
                }
                if DiagnosticContext.recoveryID != nil {
                    diagnostics?.record(
                        .recoveryAttempt, since: started, recoveryAttempt: attempt)
                }
                return result
            } catch {
                if DiagnosticContext.recoveryID != nil {
                    diagnostics?.record(
                        .recoveryAttempt, since: started, failure: .classify(error),
                        recoveryAttempt: attempt)
                }
                try Task.checkCancellation()
                guard Self.isTransientConnectionError(error), let delay = retryDelays.next()
                else { throw error }
                attempt += 1
                if DiagnosticContext.recoveryID != nil {
                    diagnostics?.record(
                        .recoveryWait, recoveryAttempt: attempt,
                        delayMilliseconds: Self.milliseconds(delay))
                }
                try await connectionRecovery.wait(delay)
            }
        }
    }

    private static func milliseconds(_ duration: Duration) -> UInt64 {
        let components = duration.components
        guard components.seconds >= 0, components.attoseconds >= 0 else { return 0 }
        let seconds = UInt64(components.seconds)
        let fractional = UInt64(components.attoseconds) / 1_000_000_000_000_000
        return seconds.multipliedReportingOverflow(by: 1_000).partialValue + fractional
    }

    private func connectOnce() async throws -> [MTPStorage] {
        let fresh = ReadSession(transport: try await makeTransport(), diagnostics: diagnostics)
        do {
            // Establish/recover the MTP session before querying device data.
            // This opens the session before querying device information and lets ReadSession
            // clean up an Android session retained from an earlier app process.
            do {
                try await fresh.open()
            } catch let error as WireError {
                switch error {
                case .invalidType, .invalidLength, .unexpectedContainer, .unexpectedTransaction, .truncated:
                    // A new USB handle does not reset an in-flight device stream.
                    // Do not send another OpenSession into leftover file payload.
                    throw MTPConnectionOutOfSync(underlying: error)
                default: throw error
                }
            }
            let device = try await fresh.deviceInfo()
            let missing = ReadOperation.allCases.filter { !device.supports($0) }.map(\.rawValue)
            guard missing.isEmpty else { throw SwiftBackendError.missingOperations(missing) }
            let ids = try await storageIDsWhenReady(session: fresh)
            guard ids.count <= 256, Set(ids).count == ids.count,
                ids.allSatisfy({ $0 != 0 && $0 != UInt32.max })
            else { throw SwiftBackendError.invalidMetadata }
            var result: [MTPStorage] = []
            var writable: Set<UInt32> = []
            var binIdentities: [UInt32: BinStorageIdentity] = [:]
            for id in ids {
                try Task.checkCancellation()
                let info = try await fresh.storageInfo(storageID: id)
                binIdentities[id] = BinStorageIdentity(
                    manufacturer: device.manufacturer, model: device.model,
                    serialNumber: device.serialNumber, volumeLabel: info.volumeLabel,
                    storageDescription: info.storageDescription, capacity: info.maxCapacity)
                if info.accessCapability == 0 { writable.insert(id) }
                result.append(
                    MTPStorage(
                        id: id,
                        info: MTPStorageInfo(
                            storageType: info.storageType, filesystemType: info.filesystemType,
                            accessCapability: info.accessCapability, maxCapacity: info.maxCapacity,
                            freeSpaceInBytes: info.freeSpaceInBytes,
                            freeSpaceInImages: info.freeSpaceInImages,
                            storageDescription: info.storageDescription, volumeLabel: info.volumeLabel)))
            }
            connection = ConnectedSession(
                session: fresh, details: MTPDeviceDetails(manufacturer: device.manufacturer, model: device.model,
                    firmware: device.deviceVersion, serialNumber: device.serialNumber), generation: UUID(), storageIDs: Set(ids),
                writableStorageIDs: writable, operations: Set(device.operations),
                binIdentities: binIdentities)
            diagnostics?.record(.deviceDetails, sessionID: fresh.diagnosticSessionID,
                details: .device(manufacturer: device.manufacturer, model: device.model, firmware: device.deviceVersion))
            let monitoredOperations = Set(ReadOperation.allCases.map(\.rawValue) + WriteOperation.allCases.map(\.rawValue))
                .union(RangedUpload.requiredOperations).union([ReadSession.getPartialObjectCode, ReadSession.getPartialObject64Code, ReadSession.getObjectPropertyValueCode])
            for (index, storage) in result.enumerated() {
                diagnostics?.record(.deviceCapabilities, capabilities: DiagnosticCapabilities(
                    storageIndex: index, storageAccess: storage.info.accessCapability,
                    supportedOperations: Set(device.operations).intersection(monitoredOperations).sorted(),
                    uploadEnabled: await supportsUpload(to: storage.id),
                    binEnabled: await supportsBin(storageID: storage.id)))
            }
            return result
        } catch {
            try? await fresh.close()
            throw error
        }
    }

    private static func isTransientConnectionError(_ error: any Error) -> Bool {
        if let usbError = error as? USBError {
            switch usbError {
            case .noCandidate:
                return false
            case .status(let code, _):
                // NO_DEVICE, NOT_FOUND, BUSY and TIMEOUT can all occur while a
                // cancelled responder or macOS is still releasing the interface.
                return code == -4 || code == -5 || code == -6 || code == -7
            default:
                return false
            }
        }
        // A responder may be visible and claimable before it has returned to
        // the command-ready state. Retrying a framed DeviceBusy response is
        // safe only here: each explicit Connect attempt closes the old session
        // and starts a fresh one, and no file operation is replayed.
        guard let wireError = error as? WireError else { return false }
        switch wireError {
        case .response(0x2019), .response(0x201E), .unexpectedTransaction,
            .unexpectedContainer, .truncated, .invalidLength, .invalidType:
            return true
        default:
            return false
        }
    }

    private func storageIDsWhenReady(session: ReadSession) async throws -> [UInt32] {
        var ids = try await session.storageIDs()
        for delay in storageReadiness.retryDelays where ids.isEmpty {
            try Task.checkCancellation()
            try await storageReadiness.wait(delay)
            ids = try await session.storageIDs()
        }
        guard !ids.isEmpty else { throw BackendError.noStorage }
        return ids
    }

    func supportsUpload(to storageID: UInt32) async -> Bool {
        guard let connection else { return false }
        return connection.storageIDs.contains(storageID) && connection.writableStorageIDs.contains(storageID)
            && connection.operations.contains(WriteOperation.sendObjectInfo.rawValue)
            && connection.operations.contains(WriteOperation.sendObject.rawValue)
    }

    func supportsDownloadCancellation() async -> Bool {
        capabilities.canCancelActiveTransfer
            && connection?.operations.contains(ReadSession.getPartialObjectCode) == true
    }

    func supportsUploadCancellation(to storageID: UInt32) async -> Bool {
        guard capabilities.canCancelActiveTransfer, let connection else { return false }
        return connection.writableStorageIDs.contains(storageID)
            && RangedUpload.requiredOperations.isSubset(of: connection.operations)
    }

    /// Files of 4 GiB or more need Android's ranged writes, plus a way to check
    /// the real size afterwards.
    func maximumUploadFileSize(for storageID: UInt32) async -> Int64? {
        let ranged = await supportsUploadCancellation(to: storageID)
        return ranged && connection?.operations.contains(ReadSession.getObjectPropertyValueCode) == true
            ? nil : maximumUploadFileSize
    }

    func supportsBinDeletion(storageID: UInt32) async -> Bool {
        guard let connection else { return false }
        return connection.writableStorageIDs.contains(storageID)
            && connection.operations.contains(ReadSession.deleteObjectCode)
    }

    func deleteBinItem(storageID: UInt32, file: MTPFile, within root: String) async throws {
        try await gate.run { try await self.deleteBinItemImpl(storageID: storageID, file: file, root: root) }
    }

    private func deleteBinItemImpl(storageID: UInt32, file: MTPFile, root: String) async throws {
        try RemotePath.validate(file.parentPath)
        try RemotePath.validateName(file.name)
        guard BinLayout.isCandidateRoot(root), file.path != root,
            file.path.utf8.starts(with: (root + "/").utf8),
            !BinLayout.isHousekeeping(file.name) || file.parentPath != root,
            file.path == RemotePath.appending(file.name, to: file.parentPath) else { throw BinError.invalidEntry }
        guard let connection, file.sessionID == connection.generation else { throw BinError.changed }
        guard await supportsBinDeletion(storageID: storageID) else { throw BinError.unsupported }
        let session = connection.session
        var invokedDelete = false
        var acceptedDelete = false
        do {
            let source = try await resolveDirectory(session: session, generation: connection.generation,
                storageID: storageID, path: file.parentPath, reuse: true)
            guard source.entries.contains(file) else { throw BinError.changed }
            let info = try await session.objectInfo(handle: file.id)
            guard info.protectionStatus == 0, try await remoteFile(info, session: session, handle: file.id,
                storageID: storageID, parent: source.handle, path: file.parentPath,
                generation: connection.generation) == file else { throw BinError.changed }
            if file.isFolder {
                let children = try await session.objectHandles(storageID: storageID, parent: file.id)
                guard children.isEmpty else { throw BinError.changed }
            }
            try Task.checkCancellation()
            invokedDelete = true
            try await session.deleteObject(handle: file.id)
            acceptedDelete = true
            forgetMetadata(of: source.handle)
            let after = try await resolveDirectory(session: session, generation: connection.generation,
                storageID: storageID, path: file.parentPath, reuse: true)
            guard !after.entries.contains(where: { $0.id == file.id || $0.path == file.path }) else {
                throw BinError.changed
            }
        } catch {
            if invokedDelete {
                // PartialDeletion explicitly permits side effects. Other
                // framed refusals leave the rejected item and session usable.
                if !acceptedDelete, case WireError.response(let code) = error,
                    code != 0x2012, await session.isUsable {
                    rememberReadOnlyStorage(error, session: session, storageID: storageID)
                    throw error
                }
                await discard(session)
                throw BinError.deletionUncertain
            }
            if await invalidateIfNeeded(error, session: session) { throw await sessionFailure(session) }
            throw error
        }
    }

    func binIdentity(storageID: UInt32) async throws -> BinStorageIdentity {
        guard let identity = connection?.binIdentities[storageID] else {
            throw BackendSessionError.reconnectRequired
        }
        return identity
    }

    func supportsMove(storageID: UInt32) async -> Bool {
        connection?.writableStorageIDs.contains(storageID) == true
            && connection?.operations.contains(WriteOperation.moveObject.rawValue) == true
    }

    func supportsBin(storageID: UInt32) async -> Bool {
        let move = await supportsMove(storageID: storageID)
        return await supportsUpload(to: storageID) && move
    }

    func move(storageID: UInt32, file: MTPFile, to directory: String) async throws -> MTPFile {
        try await gate.run {
            try await self.moveImpl(storageID: storageID, file: file, directory: directory)
        }
    }

    private func moveImpl(storageID: UInt32, file: MTPFile, directory: String) async throws -> MTPFile {
        try RemotePath.validate(directory)
        try RemotePath.validate(file.parentPath)
        try RemotePath.validateName(file.name)
        guard let connection, connection.storageIDs.contains(storageID) else {
            throw BackendSessionError.reconnectRequired
        }
        guard await supportsMove(storageID: storageID) else { throw BinError.unsupported }
        guard file.sessionID == connection.generation, file.id != 0, file.id != UInt32.max,
            file.path == RemotePath.appending(file.name, to: file.parentPath) else {
            throw SwiftBackendError.staleSelection
        }
        guard !file.isFolder || !BinLayout.contains(directory, in: file.path) else {
            throw BinError.invalidEntry
        }
        let session = connection.session
        var invokedMove = false
        var acceptedMove = false
        do {
            let source = try await resolveDirectory(
                session: session, generation: connection.generation,
                storageID: storageID, path: file.parentPath, reuse: true)
            guard source.entries.contains(file) else { throw SwiftBackendError.staleSelection }
            let target = try await resolveDirectory(
                session: session, generation: connection.generation,
                storageID: storageID, path: directory, reuse: true)
            guard !target.entries.contains(where: {
                RemotePath.collisionKey($0.name) == RemotePath.collisionKey(file.name)
            }) else { throw BinError.conflict(RemotePath.appending(file.name, to: directory)) }
            let info = try await session.objectInfo(handle: file.id)
            let fresh = try await remoteFile(info, session: session, handle: file.id, storageID: storageID,
                parent: source.handle, path: file.parentPath, generation: connection.generation)
            guard fresh == file, info.protectionStatus == 0 else {
                throw SwiftBackendError.staleSelection
            }
            try Task.checkCancellation()
            invokedMove = true
            diagnostics?.record(.moveDetails, operation: WriteOperation.moveObject.rawValue, phase: .command,
                sessionID: session.diagnosticSessionID,
                details: .move(sourcePath: file.path, destinationPath: directory,
                    storageID: storageID, objectHandle: file.id))
            try await session.moveObject(handle: file.id, storageID: storageID, parent: target.handle)
            acceptedMove = true
            forgetMetadata(of: source.handle, target.handle, file.id)
            let after = try await resolveDirectory(
                session: session, generation: connection.generation,
                storageID: storageID, path: directory, reuse: true)
            let matches = after.entries.filter { RemotePath.identical($0.name, file.name) }
            guard matches.count == 1, let moved = matches.first,
                moved.size == file.size, moved.isFolder == file.isFolder else {
                throw SwiftBackendError.invalidMetadata
            }
            let original = try await resolveDirectory(
                session: session, generation: connection.generation,
                storageID: storageID, path: file.parentPath, reuse: true)
            guard !original.entries.contains(where: {
                RemotePath.collisionKey($0.name) == RemotePath.collisionKey(file.name)
            }) else { throw SwiftBackendError.invalidMetadata }
            return moved
        } catch {
            if invokedMove {
                let usable = await session.isUsable
                if !acceptedMove, case WireError.response = error, usable {
                    rememberReadOnlyStorage(error, session: session, storageID: storageID)
                    throw error
                }
                // A clean metadata response after an accepted move does not
                // poison the command stream. Stop the batch without replaying.
                if acceptedMove && usable {
                    if case WireError.response(0x2009) = error,
                       let moved = try await recoverMoveListing(connection, file: file,
                            storageID: storageID, directory: directory) { return moved }
                    throw MoveError.unverified
                }
                await discard(session)
                throw BinError.uncertain
            }
            if await invalidateIfNeeded(error, session: session) {
                throw await sessionFailure(session)
            }
            throw error
        }
    }

    /// A successful MoveObject followed by an invalid listed handle is a
    /// responder inconsistency, not a rejected write or a broken bulk stream.
    /// Recheck after a delay, then try one interface reset if needed. Never
    /// replay the move, undo it, delete anything, or reuse an old object handle.
    private func recoverMoveListing(
        _ previous: ConnectedSession, file: MTPFile, storageID: UInt32, directory: String
    ) async throws -> MTPFile? {
        let started = DiagnosticLog.start()
        diagnostics?.record(.moveRecovery, phase: .command, sessionID: previous.session.diagnosticSessionID)
        // A responder may acknowledge the move before its catalogue settles.
        // Re-read once after a short delay before considering any reset.
        do {
            let settle = connectionRecovery.replacementSettleDelay
            if settle > .zero { try await connectionRecovery.wait(settle) }
            let moved = try await verifyMoveLocations(previous, file: file,
                storageID: storageID, directory: directory)
            diagnostics?.record(.moveRecovery, since: started, phase: .complete,
                sessionID: previous.session.diagnosticSessionID)
            return moved
        } catch let error as MoveError {
            diagnostics?.record(.moveRecovery, since: started,
                failure: error == .notApplied ? .deviceRejected : .other, phase: .complete,
                sessionID: previous.session.diagnosticSessionID)
            throw error
        } catch {
            guard await previous.session.isUsable else {
                await discard(previous.session)
                diagnostics?.record(.moveRecovery, since: started, failure: .classify(error), phase: .complete)
                throw BinError.uncertain
            }
            guard case WireError.response(0x2009) = error else {
                diagnostics?.record(.moveRecovery, since: started, failure: .classify(error), phase: .complete)
                throw MoveError.unverified
            }
        }
        let reset = await previous.session.resetResponder()
        if reset == .notAttempted {
            diagnostics?.record(.moveRecovery, since: started, failure: .other,
                phase: .complete, sessionID: previous.session.diagnosticSessionID)
            return nil
        }
        if reset == .rejected {
            // A control STALL does not establish a lost bulk session. Confirm
            // that this session still responds before retaining partial browsing.
            do {
                guard try await previous.session.storageIDs().contains(storageID) else {
                    throw SwiftBackendError.invalidMetadata
                }
            } catch {
                await discard(previous.session)
                diagnostics?.record(.moveRecovery, since: started, failure: .classify(error), phase: .complete)
                throw MoveError.recoveryFailed
            }
            diagnostics?.record(.moveRecovery, since: started, failure: .other,
                phase: .complete, sessionID: previous.session.diagnosticSessionID)
            throw MoveError.recoveryUnavailable
        }
        connection = nil
        do {
            guard reset == .acknowledged else { throw MoveError.recoveryFailed }
            let settle = connectionRecovery.replacementSettleDelay
            if settle > .zero { try await connectionRecovery.wait(settle) }
            _ = try await connectImpl()
            guard let fresh = connection, fresh.details == previous.details,
                let identity = previous.binIdentities[storageID],
                fresh.binIdentities[storageID] == identity else { throw SwiftBackendError.invalidMetadata }
            let moved = try await verifyMoveLocations(fresh, file: file,
                storageID: storageID, directory: directory)
            diagnostics?.record(.moveRecovery, since: started, phase: .complete,
                sessionID: fresh.session.diagnosticSessionID)
            return moved
        } catch let error as MoveError where error != .recoveryFailed {
            diagnostics?.record(.moveRecovery, since: started,
                failure: error == .notApplied ? .deviceRejected : .other,
                phase: .complete, sessionID: connection?.session.diagnosticSessionID)
            throw error
        } catch {
            diagnostics?.record(.moveRecovery, since: started, failure: .classify(error), phase: .complete)
            if let current = connection { await discard(current.session) }
            throw MoveError.recoveryFailed
        }
    }

    private func verifyMoveLocations(
        _ current: ConnectedSession, file: MTPFile, storageID: UInt32, directory: String
    ) async throws -> MTPFile {
        let destination = try await resolveDirectory(session: current.session,
            generation: current.generation, storageID: storageID, path: directory)
        let source = try await resolveDirectory(session: current.session,
            generation: current.generation, storageID: storageID, path: file.parentPath)
        let key = RemotePath.collisionKey(file.name)
        let atDestination = destination.entries.filter { RemotePath.collisionKey($0.name) == key }
        let atSource = source.entries.filter { RemotePath.collisionKey($0.name) == key }
        func matches(_ candidate: MTPFile) -> Bool {
            RemotePath.identical(candidate.name, file.name)
                && candidate.size == file.size && candidate.isFolder == file.isFolder
        }
        if atDestination.count == 1, let moved = atDestination.first, matches(moved), atSource.isEmpty {
            return moved
        }
        if atSource.count == 1, let original = atSource.first, matches(original), atDestination.isEmpty {
            throw MoveError.notApplied
        }
        throw MoveError.unverified
    }

    func thumbnail(storageID: UInt32, file: MTPFile) async throws -> Data? {
        try await gate.runIfIdle { try await self.thumbnailImpl(storageID: storageID, file: file) }
    }

    private func thumbnailImpl(storageID: UInt32, file: MTPFile) async throws -> Data? {
        try Task.checkCancellation()
        guard let connection else { throw BackendSessionError.reconnectRequired }
        guard file.sessionID == connection.generation, connection.storageIDs.contains(storageID) else {
            throw SwiftBackendError.staleSelection
        }
        let supportsThumb = connection.operations.contains(ReadSession.getThumbnailCode)
        let supportsSamples = file.isVideoThumbnailCandidate &&
            connection.operations.isSuperset(of: [ReadSession.getObjectPropertiesSupportedCode, ReadSession.getObjectPropertyValueCode])
        guard file.isThumbnailSidecar || (file.isDeviceThumbnailCandidate && (supportsThumb || supportsSamples)) else { return nil }
        if file.isThumbnailSidecar, file.size <= 0 || file.size > ReadSession.maximumThumbnailBytes { return nil }
        let session = connection.session
        do {
            // Revalidate only this selection. Do not resolve/list its ancestors
            // or change the identity checks used by actual file transfers.
            let info = try await finishTransaction { try await session.objectInfo(handle: file.id) }
            try Task.checkCancellation()
            let fresh = try await remoteFile(info, session: session, handle: file.id, storageID: storageID,
                parent: file.parentID, path: file.parentPath, generation: connection.generation)
            guard fresh == file else { throw SwiftBackendError.staleSelection }
            if file.isThumbnailSidecar {
                let data = try await finishTransaction { try await session.thumbnailFile(handle: file.id, expectedSize: UInt64(file.size)) }
                try Task.checkCancellation()
                return data
            }
            if supportsThumb, [UInt16(0x3801), 0x380B].contains(info.thumbnailFormat),
                info.thumbnailSize > 0, info.thumbnailSize <= ReadSession.maximumThumbnailBytes {
                do {
                    let data = try await finishTransaction { try await session.thumbnail(handle: file.id) }
                    try Task.checkCancellation()
                    if !data.isEmpty { return data }
                } catch let error as WireError {
                    // Only a complete refusal on a healthy session permits fallback.
                    guard case .response = error, await session.isUsable else { throw error }
                }
            }
            guard supportsSamples else { return nil }
            var sampleSupported = connection.sampleSupport[info.format]
            if sampleSupported == nil {
                do {
                    let properties = try await finishTransaction { try await session.objectPropertiesSupported(format: info.format) }
                    sampleSupported = properties.isSuperset(of: ReadSession.representativeSampleProperties)
                } catch let error as WireError {
                    guard case .response = error, await session.isUsable else { throw error }
                    sampleSupported = false
                }
                self.connection?.sampleSupport[info.format] = sampleSupported
            }
            try Task.checkCancellation()
            guard sampleSupported == true else { return nil }
            let data = try await session.representativeSample(handle: file.id)
            try Task.checkCancellation()
            return data
        } catch {
            if await invalidateIfNeeded(error, session: session) { throw await sessionFailure(session) }
            // Fully framed rejections, including NoThumbnailPresent, are an
            // optional-feature miss. Malformed/unfinished transactions still
            // follow the existing session disposal rules above.
            if case WireError.response = error { return nil }
            throw error
        }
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

    private struct ResolvedDirectory: Sendable {
        let handle: UInt32
        let entries: [MTPFile]
        let unavailableCount: Int
    }

    /// Resolves every path from fresh device metadata. Writes and transfer
    /// planning require a complete, hidden-inclusive view. Only UI browsing may
    /// skip a handle the device explicitly reports as no longer existing.
    private func resolveDirectory(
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
    private func remoteFile(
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

    func upload(
        storageID: UInt32, source: URL, to directory: String,
        progress: @escaping ProgressHandler
    ) async throws -> UploadDisposition {
        try await runUploadOperation {
            try await self.uploadImpl(
                storageID: storageID, source: source, directory: directory, progress: progress)
        }
    }

    private func uploadImpl(
        storageID: UInt32, source: URL, directory: String,
        progress: @escaping ProgressHandler
    ) async throws -> UploadDisposition {
        var activeSession: ReadSession?
        var invokedRemoteWrite = false
        var objectMayExist = false
        do {
            let sourceSize = try LocalFileIO.sourceSize(source)
            let name = source.lastPathComponent
            if let limit = await maximumUploadFileSize(for: storageID), sourceSize > limit {
                throw UploadError.tooLarge
            }
            guard let target = try await writeTarget(storageID: storageID, directory: directory, name: name,
                requires: [.sendObjectInfo, .sendObject], session: &activeSession) else { return .skippedExisting }
            let session = target.session
            try await requireFreeSpace(sourceSize, session: session, storageID: storageID)
            try Task.checkCancellation()
            let reader = try UploadFileReader(source: source, expectedSize: sourceSize)
            // A ranged upload creates an empty object, then fills it.
            let ranged = await supportsUploadCancellation(to: storageID)
            let info = try ObjectInfo.uploadFile(
                storageID: storageID, parent: target.folder.handle, size: ranged ? 0 : UInt64(sourceSize),
                filename: name, modificationDate: reader.modificationDate)
            progress(TransferProgress(fileName: name, bytesTransferred: 0, totalBytes: sourceSize))
            invokedRemoteWrite = true
            forgetMetadata(of: target.folder.handle)
            diagnostics?.record(.uploadStrategy,
                operation: ranged ? ReadSession.sendPartialObjectCode : WriteOperation.sendObject.rawValue,
                requestedBytes: ranged ? Int(ReadSession.maximumPartialObjectBytes) : nil)
            let created: ObjectCreationResult
            if ranged {
                // A framed creation rejection leaves the session usable. Track
                // the new object only once creation succeeds, before editing.
                created = try await finishTransaction {
                    try await session.uploadObject(info: info, read: { _ in Data() })
                }
                objectMayExist = true
                try await RangedUpload.send(session: session, created: created, info: info,
                    size: UInt64(sourceSize), reader: reader,
                    existingHandles: Set(target.folder.entries.map(\.id)), diagnostics: diagnostics, progress: progress)
            } else {
                created = try await session.uploadObject(
                    info: info,
                    read: { try reader.read(maxBytes: $0) },
                    progress: { count in
                        progress(TransferProgress(
                            fileName: name, bytesTransferred: Int64(count), totalBytes: sourceSize))
                    })
                try reader.finish()
            }
            objectMayExist = true
            let confirmed = try await confirmCreated(created.handle, in: target, storageID: storageID,
                name: name, isDirectory: false)
            let uploaded = try await remoteFile(
                confirmed, session: session, handle: created.handle, storageID: storageID,
                parent: target.folder.handle, path: directory, generation: target.generation)
            guard uploaded.size == sourceSize else { throw SwiftBackendError.invalidMetadata }
            return .uploadedVerified(uploaded)
        } catch {
            throw await writeFailure(error, session: activeSession, storageID: storageID,
                invokedWrite: invokedRemoteWrite, objectMayExist: objectMayExist)
        }
    }

    /// What every device write needs: a usable name, the current session and
    /// a fresh listing of the destination. Nil when the name is already in use.
    private struct WriteTarget {
        let session: ReadSession
        let generation: UUID
        let folder: ResolvedDirectory
    }

    private func writeTarget(
        storageID: UInt32, directory: String, name: String, requires operations: [WriteOperation],
        session activeSession: inout ReadSession?
    ) async throws -> WriteTarget? {
        try RemotePath.validate(directory)
        try RemotePath.validateName(name)
        guard name.utf16.count <= 254 else {
            throw UploadError.rejected("The name “\(name)” is too long for the device. Shorten it and try again.")
        }
        guard let connection, connection.storageIDs.contains(storageID) else {
            throw BackendSessionError.reconnectRequired
        }
        activeSession = connection.session
        guard connection.writableStorageIDs.contains(storageID) else { throw UploadError.readOnlyStorage }
        guard operations.allSatisfy({ connection.operations.contains($0.rawValue) }) else {
            throw UploadError.unsupportedBackend
        }
        let session = connection.session, generation = connection.generation
        let folder = try await finishTransaction {
            try await self.resolveDirectory(session: session, generation: generation,
                storageID: storageID, path: directory, reuse: true)
        }
        let key = RemotePath.collisionKey(name)
        guard !folder.entries.contains(where: { RemotePath.collisionKey($0.name) == key }) else { return nil }
        return WriteTarget(session: session, generation: generation, folder: folder)
    }

    /// Reads back a just-created object and checks it is exactly what was asked for.
    private func confirmCreated(
        _ handle: UInt32, in target: WriteTarget, storageID: UInt32, name: String, isDirectory: Bool
    ) async throws -> ObjectInfo {
        let session = target.session
        let info = try await finishTransaction { try await session.objectInfo(handle: handle) }
        guard info.storageID == storageID, parentMatches(info.parent, expected: target.folder.handle),
            RemotePath.identical(info.filename, name), info.isDirectory == isDirectory
        else { throw SwiftBackendError.invalidMetadata }
        return info
    }

    /// A failure before the first write cannot have left anything on the device.
    private func writeFailure(
        _ error: any Error, session: ReadSession?, storageID: UInt32, invokedWrite: Bool, objectMayExist: Bool
    ) async -> any Error {
        if invokedWrite { rememberReadOnlyStorage(error, session: session, storageID: storageID) }
        let failure = await normalizeUploadFailure(error, session: session, objectMayExist: objectMayExist)
        return invokedWrite ? failure : UploadPreflightFailure(failure)
    }

    func createUploadDirectory(storageID: UInt32, parent: String, name: String) async throws
        -> UploadDirectoryDisposition
    {
        try await runUploadOperation {
            try await self.createUploadDirectoryImpl(
                storageID: storageID, parentPath: parent, name: name)
        }
    }

    /// Distinguishes cancellation while waiting at the serialization gate from
    /// a failure returned after the upload implementation has started. The
    /// former cannot have issued SendObjectInfo and is therefore definite.
    private struct EnteredUploadOperationFailure: Error {
        let underlying: any Error
    }

    private func runUploadOperation<Value: Sendable>(
        _ operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        do {
            return try await gate.run {
                do { return try await operation() }
                catch { throw EnteredUploadOperationFailure(underlying: error) }
            }
        } catch let entered as EnteredUploadOperationFailure {
            throw entered.underlying
        } catch {
            throw UploadPreflightFailure(error)
        }
    }

    private func createUploadDirectoryImpl(
        storageID: UInt32, parentPath: String, name: String
    ) async throws -> UploadDirectoryDisposition {
        var activeSession: ReadSession?
        var invokedRemoteWrite = false
        var objectMayExist = false
        do {
            guard let target = try await writeTarget(storageID: storageID, directory: parentPath, name: name,
                requires: [.sendObjectInfo], session: &activeSession) else { return .skippedExisting }
            try Task.checkCancellation()
            let info = try ObjectInfo.uploadDirectory(storageID: storageID, parent: target.folder.handle, filename: name)
            invokedRemoteWrite = true
            forgetMetadata(of: target.folder.handle)
            let created = try await target.session.createDirectory(info: info)
            objectMayExist = true
            _ = try await confirmCreated(created.handle, in: target, storageID: storageID, name: name, isDirectory: true)
            return .created
        } catch {
            throw await writeFailure(error, session: activeSession, storageID: storageID,
                invokedWrite: invokedRemoteWrite, objectMayExist: objectMayExist)
        }
    }

    /// Filling a device mid-file would leave a partial upload behind. The value
    /// is advisory: an unknown size or a refused query never blocks an upload.
    private func requireFreeSpace(_ size: Int64, session: ReadSession, storageID: UInt32) async throws {
        guard size > 0 else { return }
        do {
            let info = try await finishTransaction { try await session.storageInfo(storageID: storageID) }
            guard info.maxCapacity > 0, info.maxCapacity != UInt64.max,
                info.freeSpaceInBytes <= info.maxCapacity,
                UInt64(size) > info.freeSpaceInBytes else { return }
            throw UploadError.notEnoughSpace(needed: size, available: Int64(clamping: info.freeSpaceInBytes))
        } catch let error as WireError {
            guard case .response = error, await session.isUsable else { throw error }
        }
    }

    /// Learn only from an actual attempted write, scoped to this connection.
    /// AccessDenied describes one request, not a persistent folder restriction.
    private func rememberReadOnlyStorage(_ error: any Error, session: ReadSession?, storageID: UInt32) {
        guard let session, connection?.session === session,
            case WireError.response(let code) = error else { return }
        if code == 0x200E { connection?.writableStorageIDs.remove(storageID) }
    }

    private func normalizeUploadFailure(
        _ error: any Error, session: ReadSession?, objectMayExist: Bool
    ) async -> any Error {
        guard let session else { return error }
        if error as? UploadError == .cancelledAndRemoved { return error }
        if error is CancellationError, await session.isUsable {
            return UploadError.cancelledSessionRecovered
        }
        if objectMayExist {
            await discard(session)
            return await sessionFailure(session)
        }
        if case WireError.response(let code) = error, await session.isUsable {
            return UploadError.rejected(uploadRejection(code))
        }
        if await invalidateIfNeeded(error, session: session) {
            return await sessionFailure(session)
        }
        return error
    }

    private func parentMatches(_ actual: UInt32, expected: UInt32) -> Bool {
        actual == expected || (expected == UInt32.max && actual == 0)
    }

    /// Upload-specific refusals; everything else uses the shared wording.
    private func uploadRejection(_ code: UInt16) -> String {
        let reason: String
        switch code {
        case 0x2007: reason = "The transfer didn't complete."
        case 0x2015, 0x2023: reason = "The device didn't accept the file's details."
        case 0x201A: reason = "The destination folder is no longer valid. Refresh and try again."
        case 0x201F: reason = "The device cancelled the transfer."
        case 0xA809: reason = "This file is too large for the device."
        default: return WireError.responseText(code)
        }
        return reason + " (" + String(format: "0x%04X", code) + ")"
    }

    func download(
        storageID: UInt32, files: [MTPFile], to destination: URL, progress: @escaping ProgressHandler
    ) async throws {
        try await gate.run {
            try await self.downloadImpl(
                storageID: storageID, files: files, to: destination, progress: progress)
        }
    }

    private func downloadImpl(
        storageID: UInt32, files: [MTPFile], to destination: URL, progress: @escaping ProgressHandler
    ) async throws {
        guard let connection, connection.storageIDs.contains(storageID) else {
            throw BackendSessionError.reconnectRequired
        }
        let session = connection.session
        let generation = connection.generation
        guard destination.isFileURL,
            try FileManager.default.attributesOfItem(atPath: destination.path)[.type]
                as? FileAttributeType
                == .typeDirectory
        else { throw TransferError.invalidDestination }
        do {
            // Validate every selection before opening any local output.
            for file in files {
                guard file.sessionID == generation, !file.isFolder, file.id != 0, file.id != UInt32.max
                else {
                    throw SwiftBackendError.staleSelection
                }
                try RemotePath.validateName(file.name)
                try RemotePath.validate(file.parentPath)
                guard file.size >= 0, file.size <= Self.ordinarySizeLimit
                    || connection.operations.contains(ReadSession.getPartialObject64Code) else {
                    throw SwiftBackendError.unsupportedSize
                }
            }
            for file in files {
                try Task.checkCancellation()
                let info = try await session.objectInfo(handle: file.id)
                let fresh = try await remoteFile(
                    info, session: session, handle: file.id, storageID: storageID,
                    parent: file.parentID, path: file.parentPath, generation: generation)
                guard fresh == file else { throw SwiftBackendError.staleSelection }
                let sink = try DownloadFileSink(
                    url: destination.appendingPathComponent(file.name), expectedSize: file.size,
                    name: file.name, progress: progress)
                do {
                    let large = file.size > Self.ordinarySizeLimit
                    let ranged = large || connection.operations.contains(ReadSession.getPartialObjectCode)
                    diagnostics?.record(.downloadStrategy,
                        operation: large ? ReadSession.getPartialObject64Code
                            : ranged ? ReadSession.getPartialObjectCode : ReadOperation.getObject.rawValue,
                        requestedBytes: ranged ? Int(ReadSession.maximumPartialObjectBytes) : nil)
                    if file.size == 0 {
                        // Nothing to read, and some devices mishandle a
                        // zero-length read. The metadata check above suffices.
                    } else if ranged {
                        try await downloadRanges(session: session, file: file, sink: sink)
                        // Recheck the source before publishing a file assembled
                        // across transactions. A changed object is discarded.
                        guard try await session.objectInfo(handle: file.id) == info else {
                            throw SwiftBackendError.staleSelection
                        }
                    } else {
                        try await session.download(handle: file.id, expectedSize: UInt64(file.size)) {
                            try sink.append($0)
                        }
                    }
                    try sink.finish(modified: DeviceDate.parse(file.dateAdded))
                } catch {
                    sink.discard()
                    throw error
                }
            }
        } catch {
            if await invalidateIfNeeded(error, session: session) {
                throw await sessionFailure(session)
            }
            throw error
        }
    }

    private func downloadRanges(session: ReadSession, file: MTPFile, sink: DownloadFileSink) async throws {
        let size = UInt64(file.size)
        let large = file.size > Self.ordinarySizeLimit
        var offset: UInt64 = 0
        repeat {
            try Task.checkCancellation()
            let start = offset
            let count = UInt32(min(UInt64(ReadSession.maximumPartialObjectBytes), size - start))
            // This unstructured task inherits diagnostic context but not parent
            // cancellation. Always await its complete data + response before
            // observing Cancel; at most this one 1 MiB range remains in flight.
            let range = Task {
                large ? try await session.partialObject64(handle: file.id, offset: start, count: count)
                    : try await session.partialObject(handle: file.id, offset: UInt32(start), count: count)
            }
            let data = try await range.value
            try Task.checkCancellation()
            try sink.append(data)
            offset += UInt64(count)
        } while offset < size
    }

    private func sessionFailure(_ session: ReadSession) async -> BackendSessionError {
        await session.cancellationNeedsPhysicalReconnect ? .physicalReconnectRequired : .reconnectRequired
    }

    /// Returns true when the caller's selection/session is no longer usable.
    private func invalidateIfNeeded(_ error: any Error, session: ReadSession) async -> Bool {
        let usable = await session.isUsable
        if error as? SwiftBackendError == .invalidMetadata || !usable {
            await discard(session)
            return true
        }
        return false
    }

    /// Closes a session, and forgets it if it is still the current one.
    private func discard(_ session: ReadSession) async {
        if connection?.session === session { connection = nil }
        try? await session.close()
    }

    @discardableResult func disconnect() async throws -> Bool {
        try await gate.run { try await self.disconnectImpl() }
    }

    private func disconnectImpl() async throws -> Bool {
        let previous = connection?.session
        connection = nil
        try await previous?.close()
        return true
    }
}
