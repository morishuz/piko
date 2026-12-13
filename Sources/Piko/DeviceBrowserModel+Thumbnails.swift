import AppKit
import Foundation
import MTPWire

/// Photo thumbnails for the visible folder.
extension DeviceBrowserModel {
    func thumbnailKey(for file: MTPFile) -> PhotoThumbnailKey? {
        guard isConnected, let storageID = selectedStorageID else { return nil }
        return PhotoThumbnailKey(connection: sessionGeneration, storageID: storageID, file: file,
            previewFile: thumbnailSidecars.companion(for: file))
    }

    func updateVisibleThumbnails(_ files: [MTPFile], owner: UUID? = nil) {
        if files.isEmpty, let owner, owner != thumbnailVisibilityOwner { return }
        if !files.isEmpty { thumbnailVisibilityOwner = owner }
        thumbnails.scheduleVisible(files.compactMap { thumbnailKey(for: $0) },
            enabled: !isQuitting && isConnected && !isBusy)
    }

    func handleThumbnailFailure(_ key: PhotoThumbnailKey, error: any Error) async {
        guard let error = BackendSessionError.from(error) else { return }
        while key.connection == sessionGeneration && isBusy && !isQuitting {
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard key.connection == sessionGeneration, isConnected, !isQuitting else { return }
        requireReconnect(error)
    }

    static let maximumThumbnailOriginalBytes: Int64 = 256 * 1024 * 1024

    func missingThumbnailFiles(_ selection: [MTPFile]) -> [MTPFile] {
        guard isConnected, !isBusy, !isQuitting else { return [] }
        let current = Set(files)
        return selection.filter { file in
            guard current.contains(file), file.isPhotoThumbnailCandidate, file.size >= 0,
                file.size <= Self.maximumThumbnailOriginalBytes,
                let key = thumbnailKey(for: file) else { return false }
            return thumbnails.entry(for: key)?.image == nil
        }
    }

    func requestThumbnailGeneration(_ selection: [MTPFile]) {
        Task { await generateThumbnails(selection) }
    }

    func generateThumbnails(_ selection: [MTPFile]) async {
        let snapshot = missingThumbnailFiles(selection)
        guard !snapshot.isEmpty, let storageID = selectedStorageID else { return }
        let generation = sessionGeneration
        var directory: URL?
        isTransferring = true
        isGeneratingThumbnails = true
        operationError = nil
        defer {
            if let directory { TemporaryFolders.shared.remove(directory) }
            isGeneratingThumbnails = false
            isTransferring = false
        }
        do {
            let output = try TemporaryFolders.shared.make(.thumbnails)
            directory = output
            try await transfers.run(backend: client, storageID: storageID, files: snapshot,
                destination: output, consumeDownload: { [weak self] url, file in
                    defer { try? FileManager.default.removeItem(at: url) }
                    let image = await Task.detached(priority: .utility) { ThumbnailDecoder.decodeOriginal(url) }.value
                    guard let self, self.sessionGeneration == generation, !self.isQuitting else { throw CancellationError() }
                    guard let image else { throw ThumbnailGenerationError.unsupportedImage }
                    let key = PhotoThumbnailKey(connection: generation, storageID: storageID, file: file)
                    self.thumbnails.storeOriginal(image, for: key)
                })
            // Missing previews keep their file icons; no modal is needed.

        } catch is CancellationError {
            // Completed previews stay cached; remaining originals are never read.
        } catch let error as BackendSessionError {
            await recoverSession(after: error, preferredStorageID: storageID, preferredPath: currentPath)
        } catch { operationError = error.localizedDescription }
    }
}
