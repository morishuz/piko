import AppKit
import Foundation
import MTPWire

/// Reconnecting after a broken session and working out what each storage allows.
extension DeviceBrowserModel {
    func requireReconnect(_ error: BackendSessionError, presentError: Bool = true) {
        sessionGeneration += 1
        loadGeneration += 1
        state = .reconnectRequired(error.localizedDescription)
        forgetSession()
        isTransferring = false
        operationError = presentError ? error.localizedDescription : nil
    }

    /// Replaces an invalid Swift transport/session without replaying the failed
    /// operation. Object handles are discarded before the first reconnect
    /// attempt and the visible folder is rebuilt from fresh metadata.
    @discardableResult
    func recoverSession(
        after sessionError: BackendSessionError, preferredStorageID: UInt32?,
        preferredPath: String, presentError: Bool = true,
        relatedTransferID: UInt64? = nil
    ) async -> Bool {
        if isQuitting || !isDeviceAvailable || sessionError == .physicalReconnectRequired || sessionError == .listingRecoveryFailed {
            requireReconnect(sessionError, presentError: true)
            return false
        }
        guard let backend = client as? any MTPFreshSessionBackend else {
            requireReconnect(sessionError, presentError: presentError)
            return false
        }
        let recoveryID = diagnostics?.nextCorrelationID()
        return await DiagnosticContext.$transferID.withValue(relatedTransferID) {
            await DiagnosticContext.$recoveryID.withValue(recoveryID) {
                await self.recoverSessionImpl(
                    backend: backend, after: sessionError,
                    preferredStorageID: preferredStorageID, preferredPath: preferredPath,
                    presentError: presentError, recoveryID: recoveryID)
            }
        }
    }

    private func recoverSessionImpl(
        backend: any MTPFreshSessionBackend, after sessionError: BackendSessionError,
        preferredStorageID: UInt32?, preferredPath: String, presentError: Bool,
        recoveryID: UInt64?
    ) async -> Bool {
        diagnostics?.record(
            .recoveryDecision, failure: .classify(sessionError),
            recoveryID: recoveryID, recoveryAction: .reconnect)

        sessionGeneration += 1
        loadGeneration += 1
        let generation = sessionGeneration
        state = .recovering
        browsingIssue = nil
        isTransferring = false
        isLoadingDirectory = true
        clearListing()
        clearCapabilities()
        operationError = nil
        let started = DiagnosticLog.start()

        do {
            let available = try await backend.replaceSession()
            guard generation == sessionGeneration else { return false }
            guard !available.isEmpty else { throw BackendError.noStorage }
            try await findBins(available, session: generation)
            guard generation == sessionGeneration else { return false }
            storages = available
            let storageID = available.contains(where: { $0.id == preferredStorageID })
                ? preferredStorageID : available.first?.id
            selectedStorageID = storageID
            var path = storageID == preferredStorageID ? preferredPath : "/"
            guard let storageID else { throw BackendError.noStorage }
            let contents: DirectoryContents
            do {
                contents = try await directoryContents(storageID: storageID, path: path)
            } catch let error as BackendError where error == .invalidPath(path) && path != "/" {
                guard generation == sessionGeneration else { return false }
                contents = try await directoryContents(storageID: storageID, path: "/")
                path = "/"
            }
            guard generation == sessionGeneration else { return false }
            await applyStorageCapabilities(storageID)
            guard generation == sessionGeneration else { return false }
            uploadNeedsReconnect = false
            presentDirectory(contents, path: path)
            isLoadingDirectory = false
            diagnostics?.record(.recovery, since: started, recoveryID: recoveryID)
            countBinsInBackground(session: generation)
            if let result = transferConfirmation {
                transferConfirmation = result + "\n\nPiko has reconnected to the device."
            }
            return true
        } catch {
            diagnostics?.record(
                .recovery, since: started, failure: .classify(error),
                recoveryID: recoveryID)
            guard generation == sessionGeneration else { return false }
            _ = try? await client.disconnect()
            guard generation == sessionGeneration else { return false }
            isLoadingDirectory = false
            let failure = BackendSessionError.usbTransportFailure(error.localizedDescription)
            requireReconnect(failure, presentError: presentError)
            return false
        }
    }

    func supportsUpload(to storageID: UInt32?) async -> Bool {
        guard let storageID,
            let backend = client as? any MTPUploadBackend else { return false }
        return await backend.supportsUpload(to: storageID)
    }

    func updateWriteCapabilities(_ storageID: UInt32) async {
        let session = sessionGeneration
        let upload = await supportsUpload(to: storageID)
        let move = await (client as? any MTPMoveBackend)?.supportsMove(storageID: storageID) ?? false
        guard session == sessionGeneration else { return }
        storageWriteCapabilities[storageID] = StorageWriteCapabilities(upload: upload, move: move)
    }

    func applyStorageCapabilities(_ storageID: UInt32) async {
        let session = sessionGeneration
        await updateWriteCapabilities(storageID)
        let bin = await (client as? any MTPBinBackend)?.supportsBin(storageID: storageID) ?? false
        let deletion = await (client as? any MTPBinBackend)?.supportsBinDeletion(storageID: storageID) ?? false
        guard session == sessionGeneration, selectedStorageID == storageID else { return }
        let readiness = binReadiness[storageID]
        binExists = readiness?.ready == true && readiness?.roots.isEmpty == false
        binCapabilityAvailable = bin && readiness?.ready == true
        binDeletionAvailable = deletion && binExists == true
        uploadCapabilityAvailable = storageWriteCapabilities[storageID]?.upload == true
    }
}
