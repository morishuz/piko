import Foundation
import MTPUSB
import MTPWire

/// Uploading files and creating folders.
extension SwiftMTPBackend {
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
    struct WriteTarget {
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
    func rememberReadOnlyStorage(_ error: any Error, session: ReadSession?, storageID: UInt32) {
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
}
