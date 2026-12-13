import Foundation
import MTPUSB
import MTPWire

/// Downloading files and reading thumbnails.
extension SwiftMTPBackend {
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
}
