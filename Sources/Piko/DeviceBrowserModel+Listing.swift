import AppKit
import Foundation
import MTPWire

/// Loading and showing folders.
extension DeviceBrowserModel {
    typealias DirectoryContents = (files: [MTPFile], bin: BinListing?, warning: String?)

    func directoryContents(storageID: UInt32, path: String) async throws -> DirectoryContents {
        if path == BinLayout.overview, let deviceBin {
            guard binReadiness[storageID]?.ready == true else { throw BinError.missing }
            let listing = try await deviceBin.contents(storageID: storageID)
            return (listing.files, listing, nil)
        }
        let listing = try await client.browseContents(storageID: storageID, path: path,
            showHiddenFiles: isBinPath(path, storageID: storageID))
        let roots = binReadiness[storageID]?.roots ?? []
        return (listing.files.filter { !roots.contains($0.path) }, nil, listing.warning)
    }

    func load(path: String, refreshBin: Bool = false) async {
        guard isConnected, !isTransferring else { return }
        guard let storageID = selectedStorageID else {
            files = []
            binListing = nil
            return
        }

        loadGeneration += 1
        let generation = loadGeneration
        isLoadingDirectory = true
        selectedFileIDs.removeAll()
        selectionAnchorID = nil

        let started = DiagnosticLog.start()
        do {
            try await readDirectory(storageID: storageID, path: path, generation: generation, refreshBin: refreshBin)
            diagnostics?.record(.listing, since: started)
        } catch let error as BackendSessionError {
            diagnostics?.record(.listing, since: started, failure: .classify(error))
            guard generation == loadGeneration else { return }
            isLoadingDirectory = false
            await recoverSession(
                after: error, preferredStorageID: storageID,
                preferredPath: path)
            return
        } catch {
            diagnostics?.record(.listing, since: started, failure: .classify(error))
            guard generation == loadGeneration else { return }
            if isBinPath(path, storageID: storageID) {
                if error as? BinError == .missing { binReadiness[storageID] = .absent }
                else { blockBin(storageID, error: error) }
                await applyStorageCapabilities(storageID)
                guard generation == loadGeneration else { return }
            }
            if path == BinLayout.overview, error as? BinError == .missing {
                binExists = false
                isLoadingDirectory = false
                await load(path: "/")
                return
            } else {
                browsingIssue = "Couldn't open “\(Notice.folder(path))”. \(error.localizedDescription)"
                operationError = error.localizedDescription
            }
        }

        if generation == loadGeneration {
            isLoadingDirectory = false
            recordBrowserCapabilities()
        }
    }

    func readDirectory(storageID: UInt32, path: String, generation: Int, refreshBin: Bool = false) async throws {
        let contents = try await directoryContents(storageID: storageID, path: path)
        guard generation == loadGeneration else { return }
        // Opening the Bin reads every recovery record, so only that counts it
        // exactly. Elsewhere Refresh just checks that the Bin is still there.
        // Neither ever creates a Bin.
        if binReadiness[storageID]?.ready == true && (refreshBin || contents.bin != nil) {
            do {
                if let bin = contents.bin {
                    binReadiness[storageID] = BinReadiness(roots: bin.roots, count: bin.files.count, ready: true)
                } else if let deviceBin {
                    let found = try await deviceBin.find(storageID: storageID)
                    guard generation == loadGeneration else { return }
                    let known = binReadiness[storageID]
                    binReadiness[storageID] = BinReadiness(roots: found.roots,
                        count: found.count ?? (known?.roots == found.roots ? known?.count : nil), ready: true)
                    countBinsInBackground(session: sessionGeneration)
                }
            } catch let error as BackendSessionError { throw error }
            catch {
                guard generation == loadGeneration else { return }
                blockBin(storageID, error: error)
            }
        }
        await applyStorageCapabilities(storageID)
        guard generation == loadGeneration else { return }
        presentDirectory(contents, path: path)
    }

    // Publish only after the caller validates its generation following the last
    // suspension. Navigation and recovery must discard stale results alike.
    func presentDirectory(_ contents: DirectoryContents, path: String) {
        browserDragID = UUID()
        currentPath = path
        if let binFolderPath, !BinLayout.contains(path, in: binFolderPath) { self.binFolderPath = nil }
        files = contents.files.sorted(by: MTPFile.browserOrder)
        binListing = contents.bin
        browsingIssue = contents.warning
        state = .connected
    }

    func recordBrowserCapabilities() {
        guard let storage = selectedStorage,
            let index = storages.firstIndex(where: { $0.id == storage.id }) else { return }
        diagnostics?.record(.browserCapabilities, capabilities: DiagnosticCapabilities(
            storageIndex: index, storageAccess: storage.info.accessCapability,
            uploadEnabled: canUpload, binEnabled: canOpenBin,
            binExists: binExists, binDropEnabled: canDropIntoBin,
            binPrepared: selectedStorageID.flatMap { binReadiness[$0]?.ready }, binItemCount: binCount))
    }
}
