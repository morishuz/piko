import AppKit
import Foundation
import MTPWire

/// Downloads, Finder drag-outs and uploads.
extension DeviceBrowserModel {
    func downloadSelected() {
        guard
            isConnected, selectedStorageID != nil,
            !selectedFiles.isEmpty,
            !isTransferring
        else { return }

        let filesToDownload = selectedFiles
        let itemCount = filesToDownload.count

        let panel = NSOpenPanel()
        panel.title = "Choose Download Folder"
        if let file = filesToDownload.first, itemCount == 1 {
            panel.message = "Choose where to save “\(file.name)”."
        } else {
            panel.message = "Choose where to save \(itemCount) selected items."
        }
        panel.prompt = "Download Here"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.message =
            (panel.message ?? "") + " Existing files are kept; duplicates receive a numbered name."

        guard panel.runModal() == .OK, let destination = panel.url else { return }

        Task { await download(files: filesToDownload, to: destination) }
    }

    func download(files: [MTPFile], to destination: URL, conflicts: ConflictPolicy = .keepBoth) async {
        guard !isQuitting, isConnected, let storageID = selectedStorageID, !isTransferring, !files.isEmpty else {
            return
        }
        isTransferring = true
        // A directory response already in flight must not change the selection
        // or current path while a transfer is using this snapshot.
        loadGeneration += 1
        isLoadingDirectory = false
        operationError = nil
        transferConfirmation = nil
        defer { isTransferring = false }
        let started = DiagnosticLog.start()
        let transferID = diagnostics?.nextCorrelationID()
        do {
            try await transfers.run(
                backend: client, storageID: storageID, files: files,
                destination: destination, conflicts: conflicts,
                diagnosticTransferID: transferID)
            let summary = transfers.summary
            recordTransfer(.download, since: started, failure: summary.downloadFailure, transferID: transferID)
            transferConfirmation = summary.requiresAttention(wasCancelled: transfers.stopRequested)
                ? summary.downloadMessage(destination: destination) : nil
        } catch is CancellationError {
            recordTransfer(.download, since: started, failure: .cancelled, transferID: transferID)
            let summary = transfers.summary
            transferConfirmation = summary.requiresAttention(wasCancelled: true)
                ? summary.downloadMessage(destination: destination) : nil
        } catch let error as BackendSessionError {
            recordTransfer(.download, since: started, failure: .classify(error), transferID: transferID)
            let summary = transfers.summary
            transferConfirmation = transfers.cancellationRequested && !summary.requiresAttention(wasCancelled: true)
                ? nil : summary.downloadMessage(destination: destination, interrupted: true)
            await recoverSession(
                after: error, preferredStorageID: storageID, preferredPath: currentPath,
                relatedTransferID: transferID)
            return
        } catch {
            recordTransfer(.download, since: started, failure: .classify(error), transferID: transferID)
            operationError = error.localizedDescription
        }
    }

    /// Fulfills a Finder file promise without presenting a save panel or a
    /// completion alert. The complete file/tree is staged beside the promised
    /// destination and moved into place only after every child succeeds.
    func writeFilePromise(_ file: MTPFile, to promisedURL: URL) async throws {
        guard !isQuitting, isConnected, let storageID = selectedStorageID, !isTransferring,
            files.contains(where: { $0.id == file.id && $0.path == file.path })
        else { throw BackendError.busy }
        guard promisedURL.isFileURL else { throw TransferError.invalidDestination }

        let parent = promisedURL.deletingLastPathComponent()
        let destination = try DownloadDestination(parent)
        let finalURL = destination.root.appendingPathComponent(promisedURL.lastPathComponent)
        let staging = try TemporaryFolders.shared.make(.promise, in: destination.root)
        defer { TemporaryFolders.shared.remove(staging) }

        isTransferring = true
        loadGeneration += 1
        isLoadingDirectory = false
        operationError = nil
        transferConfirmation = nil
        defer { isTransferring = false }
        let started = DiagnosticLog.start()
        let transferID = diagnostics?.nextCorrelationID()

        do {
            try await transfers.run(
                backend: client, storageID: storageID, files: [file],
                destination: staging, conflicts: .skip,
                diagnosticTransferID: transferID)
            if let problem = transfers.results.first(where: {
                switch $0.outcome {
                case .failed, .skipped, .notAttempted: true
                default: false
                }
            }) {
                let message: String
                if case .failed(let failure) = problem.outcome { message = failure }
                else { message = "The item couldn't be downloaded." }
                throw TransferError.filePromiseFailed(message)
            }

            let produced = staging.appendingPathComponent(file.name, isDirectory: file.isFolder)
            guard FileManager.default.fileExists(atPath: produced.path) else {
                throw TransferError.invalidDownloadedFile
            }
            guard !FileManager.default.fileExists(atPath: finalURL.path) else {
                throw TransferError.filePromiseDestinationExists
            }
            try FileManager.default.moveItem(at: produced, to: finalURL)
            diagnostics?.record(
                .download, since: started, transferID: transferID,
                transferDirection: .download)
        } catch is CancellationError {
            recordTransfer(.download, since: started, failure: .cancelled, transferID: transferID)
            // An expected stop must not present a Piko error dialog or
            // block browsing. The Finder delegate translates this at its boundary.
            throw CancellationError()
        } catch let error as BackendSessionError {
            recordTransfer(.download, since: started, failure: .classify(error), transferID: transferID)
            await recoverSession(
                after: error, preferredStorageID: storageID,
                preferredPath: currentPath, presentError: false,
                relatedTransferID: transferID)
            throw error
        } catch {
            recordTransfer(.download, since: started, failure: .classify(error), transferID: transferID)
            operationError = "The dragged items couldn't be downloaded.\n\n\(error.localizedDescription)"
            throw error
        }
    }

    func chooseUploadFiles() {
        guard canUpload else { return }
        let directory = currentPath
        let panel = NSOpenPanel()
        panel.title = "Upload Files or Folders"
        panel.message =
            "Upload to \(Notice.folder(directory)). Items whose names are already in use there are skipped."
        panel.prompt = "Upload"
        panel.canChooseFiles = true
        panel.canChooseDirectories = client is any MTPFolderUploadBackend
        panel.treatsFilePackagesAsDirectories = true
        panel.resolvesAliases = false
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        enqueueUpload(panel.urls)
    }

    /// Accepts only concrete local files Finder can make available now. The
    /// full recursive safety pass still runs off the main actor before writing.
    /// Capturing the browser context prevents a delayed drop callback from
    /// uploading into a different session, storage or directory.
    @discardableResult
    func acceptUploadDrop(_ sources: [URL]) -> Bool {
        guard canUpload, !sources.isEmpty, sources.allSatisfy(\.isFileURL) else { return false }

        let supportsFolders = client is any MTPFolderUploadBackend
        do {
            for source in sources {
                let type = try FileManager.default.attributesOfItem(atPath: source.path)[.type]
                    as? FileAttributeType
                guard type == .typeRegular || type == .typeDirectory else {
                    operationError = UploadError.unsupportedSource.localizedDescription
                    return false
                }
                if type == .typeDirectory && !supportsFolders {
                    operationError = "This device can only receive files, not folders."
                    return false
                }
            }
        } catch {
            operationError = error.localizedDescription
            return false
        }

        enqueueUpload(sources)
        return true
    }

    private func enqueueUpload(_ sources: [URL]) {
        guard canUpload, !sources.isEmpty else { return }
        let session = sessionGeneration
        let storage = selectedStorageID
        let directory = currentPath
        Task {
            guard session == sessionGeneration, storage == selectedStorageID,
                directory == currentPath, canUpload
            else { return }
            await upload(sources: sources)
        }
    }

    func upload(sources: [URL]) async {
        guard canUpload, let storageID = selectedStorageID, !sources.isEmpty,
            let backend = client as? any MTPUploadBackend
        else { return }
        let directory = currentPath
        isTransferring = true
        loadGeneration += 1
        operationError = nil
        transferConfirmation = nil
        let started = DiagnosticLog.start()
        let transferID = diagnostics?.nextCorrelationID()
        var shouldReloadDirectory = true
        do {
            try await transfers.upload(
                backend: backend, storageID: storageID, sources: sources, directory: directory,
                diagnosticTransferID: transferID)
            let summary = transfers.summary
            shouldReloadDirectory = summary.cancelled.isEmpty
            uploadNeedsReconnect = !summary.uncertain.isEmpty
            recordTransfer(.upload, since: started, failure: summary.uploadFailure, transferID: transferID)
            transferConfirmation = summary.requiresAttention(wasCancelled: transfers.stopRequested)
                ? summary.uploadMessage(directory: directory) : nil
        } catch is CancellationError {
            shouldReloadDirectory = false
            recordTransfer(.upload, since: started, failure: .cancelled, transferID: transferID)
            let summary = transfers.summary
            uploadNeedsReconnect = !summary.uncertain.isEmpty
            transferConfirmation = summary.requiresAttention(wasCancelled: true)
                ? summary.uploadMessage(directory: directory, stop: .cancelled) : nil
        } catch let error as BackendSessionError {
            recordTransfer(.upload, since: started, failure: .classify(error), transferID: transferID)
            let summary = transfers.summary
            uploadNeedsReconnect = !summary.uncertain.isEmpty
            transferConfirmation = transfers.cancellationRequested && !summary.requiresAttention(wasCancelled: true)
                ? nil : summary.uploadMessage(directory: directory, stop: .interrupted)
            shouldReloadDirectory = false
            await recoverSession(
                after: error, preferredStorageID: storageID,
                preferredPath: directory, presentError: transferConfirmation == nil,
                relatedTransferID: transferID)
            return
        } catch {
            recordTransfer(.upload, since: started, failure: .classify(error), transferID: transferID)
            operationError = error.localizedDescription
        }
        isTransferring = false
        // Preserve the current listing after cancellation, and avoid another
        // device command after an ambiguous write. The user can refresh manually.
        if shouldReloadDirectory && transfers.summary.uncertain.isEmpty {
            await load(path: directory)
        }
    }

    func reserve(for transfer: RemoteTransferCoordinator) -> Bool {
        guard isConnected, !isQuitting, !isBusy, !uploadNeedsReconnect else { return false }
        remoteTransfer = transfer
        isTransferring = true
        operationError = nil
        transferConfirmation = nil
        return true
    }

    func release(_ transfer: RemoteTransferCoordinator, sessionError: BackendSessionError?) {
        guard remoteTransfer === transfer else { return }
        remoteTransfer = nil
        isTransferring = false
        if let sessionError { requireReconnect(sessionError, presentError: false) }
    }
}
