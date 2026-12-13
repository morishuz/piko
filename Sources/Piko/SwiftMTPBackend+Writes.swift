import Foundation
import MTPUSB
import MTPWire

/// Device-side moves and Bin deletion, each verified afterwards and never replayed.
extension SwiftMTPBackend {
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
}
