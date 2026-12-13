import AppKit
import Foundation
import MTPWire

/// Moving to, restoring from and emptying the Piko Bin, and keeping its badge current.
extension DeviceBrowserModel {
    func openBin() {
        guard canOpenBin else { return }
        Task { await load(path: BinLayout.overview) }
    }

    enum BinAction { case trash, restore, delete }

    func confirmRestoreFromBin() { requestRestore(selectedFiles) }

    func requestRestore(_ snapshot: [MTPFile]) {
        guard canRestoreSelection(snapshot) else { return }
        confirmBinAction(.restore, snapshot: snapshot)
    }

    func requestDelete(_ snapshot: [MTPFile]) {
        guard canDelete(snapshot) else { return }
        let permanent = isBrowsingBin
        confirmBinAction(permanent ? .delete : .trash, snapshot: snapshot)
    }

    func emptyBin() {
        guard canEmptyBin, let binListing else { return }
        confirmBinAction(.delete, snapshot: binListing.entries, emptying: true)
    }

    func confirmBinAction(_ action: BinAction, snapshot: [MTPFile], emptying: Bool = false) {
        guard !snapshot.isEmpty else { return }
        if emptying { guard canEmptyBin, snapshot == binListing?.entries else { return } }
        else if action == .restore { guard canRestoreSelection(snapshot) else { return } }
        else { guard canDelete(snapshot) else { return } }
        let storage = selectedStorageID
        let session = sessionGeneration
        let alert = NSAlert()
        let more = snapshot.count > 8 ? "\n…and \(snapshot.count - 8) more" : ""
        let verb: String
        switch action {
        case .trash:
            verb = "Move to Bin"
            alert.messageText = "Move \(Notice.count(snapshot.count, "item")) to the Bin?"
            alert.informativeText = "They go to the Piko Bin on this device and still take up space until you empty it. You can restore them later."
        case .restore:
            verb = "Restore"
            alert.messageText = "Restore \(Notice.count(snapshot.count, "item"))?"
            alert.informativeText = "They go back to where they were. If something with the same name is already there, that item isn't restored.\n\n"
                + snapshot.prefix(8).compactMap { originalLocation(for: $0) }.joined(separator: "\n") + more
        case .delete:
            verb = emptying ? "Empty Bin Permanently" : "Delete Permanently"
            alert.alertStyle = .warning
            alert.messageText = emptying ? "Empty the Bin?" : "Permanently delete \(Notice.count(snapshot.count, "item"))?"
            alert.informativeText = "This deletes them from the device, including everything inside folders. You can't undo this.\n\n"
                + snapshot.prefix(8).map { item in
                    emptying ? (binListing?.items.first { $0.entry == item }?.file.name ?? "Retained recovery notes") : item.name
                }.joined(separator: "\n") + more
        }
        alert.addButton(withTitle: verb)
        alert.addButton(withTitle: "Cancel")
        alert.buttons.last?.keyEquivalent = "\u{1b}"
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task {
            guard session == sessionGeneration, storage == selectedStorageID else { return }
            await performBinAction(files: snapshot, action: action, emptying: emptying)
        }
    }

    func performBinAction(files snapshot: [MTPFile], restoring: Bool) async {
        await performBinAction(files: snapshot, action: restoring ? .restore : .trash)
    }

    func performBinAction(files snapshot: [MTPFile], action: BinAction, emptying: Bool = false) async {
        guard action == .delete ? canDeletePermanently : canUseBin,
            let storageID = selectedStorageID, let deviceBin, !snapshot.isEmpty else { return }
        if emptying {
            guard action == .delete, canEmptyBin, snapshot == binListing?.entries else { return }
        } else {
            guard Set(files).isSuperset(of: snapshot) else { return }
            if action == .restore { guard canRestoreSelection(snapshot) else { return } }
        }
        binContentsEpoch += 1
        let listing = binListing
        let directory = currentPath
        isTransferring = true
        loadGeneration += 1
        isLoadingDirectory = false
        operationError = nil
        transferConfirmation = nil
        var completed = 0
        var needsReconnect = false
        var reconnectError = BackendSessionError.reconnectRequired
        if action == .trash, binReadiness[storageID]?.roots.isEmpty != false {
            do {
                let created = try await deviceBin.prepare(storageID: storageID)
                binReadiness[storageID] = BinReadiness(roots: created.roots, count: created.files.count, ready: true)
            } catch {
                let message = "The Bin could not be created, so nothing was moved.\n\n\(error.localizedDescription)"
                if let sessionError = BackendSessionError.from(error) {
                    _ = try? await client.disconnect()
                    requireReconnect(sessionError, presentError: false)
                } else {
                    blockBin(storageID, error: error)
                    await applyStorageCapabilities(storageID)
                    isTransferring = false
                }
                operationError = message
                return
            }
        }
        let verb = action == .restore ? "Restoring" : action == .delete ? "Permanently deleting" : "Moving to bin"
        for file in snapshot {
            binStatus = "\(verb): \(file.name) (\(completed + 1)/\(snapshot.count))"
            do {
                let item = emptying ? nil : listing?.item(for: file)
                    ?? (action == .delete && isBrowsingBin ? BinListing.Item(file: file, entry: file, originalPath: nil) : nil)
                let entry = item?.entry ?? file
                switch action {
                case .restore: try await deviceBin.restore(storageID: storageID, entry: entry, expectedItem: item)
                case .trash: try await deviceBin.trash(storageID: storageID, file: file)
                case .delete: try await deviceBin.permanentlyDelete(storageID: storageID, file: entry, expectedItem: item)
                }
                completed += 1
            } catch {
                needsReconnect = error as? BinError == .uncertain || error as? BinError == .deletionUncertain
                    || BackendSessionError.from(error) != nil
                reconnectError = BackendSessionError.from(error) ?? .reconnectRequired
                let done = switch action { case .trash: "moved to the Bin"; case .restore: "restored"; case .delete: "deleted" }
                operationError = (snapshot.count == 1 ? "“\(file.name)” couldn't be \(done)."
                    : "Stopped at “\(file.name)”: \(completed) of \(snapshot.count) items \(done).")
                    + "\n\n\(error.localizedDescription)"
                break
            }
        }
        binStatus = nil
        if needsReconnect {
            let message = operationError
            _ = try? await client.disconnect()
            requireReconnect(reconnectError, presentError: false)
            operationError = message
            return
        }
        isTransferring = false
        if action == .trash, let count = binReadiness[storageID]?.count {
            binReadiness[storageID]?.count = count + completed
        }
        await load(path: directory, refreshBin: true)
    }

    /// Fills in Bin badges after the first folder is showing. Reads only;
    /// a failure just leaves the badge blank until the Bin is opened.
    func countBinsInBackground(session: Int) {
        guard let deviceBin else { return }
        let pending = binReadiness.filter { $0.value.ready && $0.value.count == nil && !$0.value.roots.isEmpty }
            .sorted { ($0.key == selectedStorageID ? 0 : 1, $0.key) < ($1.key == selectedStorageID ? 0 : 1, $1.key) }
        guard !pending.isEmpty else { return }
        let epoch = binContentsEpoch
        Task { [weak self] in
            for (storageID, readiness) in pending {
                let count = try? await deviceBin.count(storageID: storageID, roots: readiness.roots)
                guard let self, session == self.sessionGeneration, epoch == self.binContentsEpoch else { return }
                // One storage failing to count must not leave the others blank.
                guard let count, var current = self.binReadiness[storageID], current.roots == readiness.roots,
                    current.count == nil, current.ready else { continue }
                current.count = count
                self.binReadiness[storageID] = current
            }
        }
    }

    func blockBin(_ storageID: UInt32, error: any Error) {
        let roots = binReadiness[storageID]?.roots ?? []
        binReadiness[storageID] = BinReadiness(roots: roots,
            issue: "The Bin isn't available right now. " + error.localizedDescription
                + " Reconnect to try again.")
        diagnostics?.record(.binLookup, failure: .classify(error))
    }

    /// Looks for an existing Bin on each storage. Connecting never writes.
    func findBins(_ storages: [MTPStorage], session: Int) async throws {
        binReadiness = [:]
        storageWriteCapabilities = [:]
        for storage in storages {
            guard !isQuitting, isDeviceAvailable else { throw CancellationError() }
            if storage.info.accessCapability != 0 {
                // Read-only media needs no Bin preparation or failure warning.
                storageWriteCapabilities[storage.id] = StorageWriteCapabilities(upload: false, move: false)
                continue
            }
            do {
                if let deviceBin {
                    let found = try await deviceBin.find(storageID: storage.id)
                    guard session == sessionGeneration else { return }
                    binReadiness[storage.id] = BinReadiness(roots: found.roots, count: found.count, ready: true)
                }
            } catch {
                guard session == sessionGeneration else { return }
                if let sessionError = BackendSessionError.from(error) { throw sessionError }
                blockBin(storage.id, error: error)
            }
            await updateWriteCapabilities(storage.id)
            guard session == sessionGeneration else { return }
        }
    }
}
