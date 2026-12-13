import Foundation
import MTPUSB
import MTPWire

/// Native app adapter. A fresh transport factory is required for every
/// connection. Initial hardware access starts on Connect; recovery can replace
/// an already connected device's session after a failed operation.
/// The implementation is split by area across SwiftMTPBackend+*.swift. Members
/// without `private` are shared between those files only; nothing outside the
/// backend uses them, and everything else goes through the backend protocols.
actor SwiftMTPBackend: MTPFolderUploadBackend, MTPFreshSessionBackend, MTPBinBackend, MTPThumbnailBackend {
    nonisolated let capabilities: BackendCapabilities
    /// The largest file plain MTP can describe; bigger ones need 64-bit operations.
    static let ordinarySizeLimit = Int64(UInt32.max) - 13
    nonisolated let maximumUploadFileSize: Int64? = ordinarySizeLimit
    private let makeTransport: @Sendable () async throws -> any MTPBulkTransport
    let gate = OperationGate()
    let diagnostics: DiagnosticLog?
    let connectionRecovery: ConnectionRecoveryPolicy
    private let storageReadiness: StorageReadinessPolicy
    /// Installed atomically after connection succeeds; cleared as one unit.
    struct ConnectedSession {
        let session: ReadSession
        let details: MTPDeviceDetails
        let generation: UUID
        let storageIDs: Set<UInt32>
        var writableStorageIDs: Set<UInt32>
        let operations: Set<UInt16>
        let binIdentities: [UInt32: BinStorageIdentity]
        var sampleSupport: [UInt16: Bool] = [:]
    }
    var connection: ConnectedSession?
    static let listingLimit = 100_000

    var directoryCache: DirectoryCache?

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

    func connectImpl() async throws -> [MTPStorage] {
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

    func sessionFailure(_ session: ReadSession) async -> BackendSessionError {
        await session.cancellationNeedsPhysicalReconnect ? .physicalReconnectRequired : .reconnectRequired
    }

    /// Returns true when the caller's selection/session is no longer usable.
    func invalidateIfNeeded(_ error: any Error, session: ReadSession) async -> Bool {
        let usable = await session.isUsable
        if error as? SwiftBackendError == .invalidMetadata || !usable {
            await discard(session)
            return true
        }
        return false
    }

    /// Closes a session, and forgets it if it is still the current one.
    func discard(_ session: ReadSession) async {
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
