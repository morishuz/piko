import AppKit
import Foundation
import MTPWire

/// The implementation is split by area across DeviceBrowserModel+*.swift.
/// Published state is written only from those files; views read it and call
/// the model's methods. Members without `private` are shared between them.
@MainActor
final class DeviceBrowserModel: ObservableObject {
    enum ConnectionState: Equatable {
        case disconnected
        case connecting
        case recovering
        case disconnecting
        case connected
        case failed(String)
        case reconnectRequired(String)
    }

    @Published private(set) var deviceDetails: MTPDeviceDetails?
    @Published private(set) var isDeviceAvailable = true
    @Published var remoteTransfer: RemoteTransferCoordinator?
    @Published var storageWriteCapabilities: [UInt32: StorageWriteCapabilities] = [:]
    var connectionToken: Int { sessionGeneration }
    var diagnosticLog: DiagnosticLog? { diagnostics }
    @Published private(set) var isQuitting = false
    @Published var state: ConnectionState = .disconnected
    @Published var storages: [MTPStorage] = []
    @Published var selectedStorageID: UInt32?
    @Published var files: [MTPFile] = [] {
        didSet { thumbnailSidecars = ThumbnailSidecars(files) }
    }
    var thumbnailSidecars = ThumbnailSidecars([])
    @Published var currentPath = "/"
    @Published var isLoadingDirectory = false
    @Published var isTransferring = false {
        didSet { if isTransferring { thumbnails.scheduleVisible([], enabled: false) } }
    }
    @Published var selectedFileIDs: Set<UInt32> = []
    @Published var fileViewMode: FileViewMode = .list
    @Published private(set) var fileSort = FileSort()
    @Published var isGeneratingThumbnails = false
    @Published var browsingIssue: String?
    @Published var operationError: String? {
        didSet {
            if operationError != nil, operationError != oldValue { connectionRetryPending = false }
        }
    }
    @Published var connectionRetryPending = false
    // Connection problems are already explained beside the Connect button.
    var shouldPresentOperationError: Bool {
        operationError != nil && !connectionRetryPending
    }
    @Published var transferConfirmation: String?
    @Published var uploadNeedsReconnect = false
    @Published var uploadCapabilityAvailable = false

    @Published var binCapabilityAvailable = false
    @Published var binDeletionAvailable = false
    @Published var browserDragID = UUID()
    @Published var binStatus: String?
    @Published var binListing: BinListing?
    @Published var binExists: Bool?
    struct BinReadiness {
        var roots: [String] = []
        var count: Int?
        var issue: String?
        /// The Bin was verified, or is absent and can be created on first use.
        var ready = false
        static var absent: Self { Self(count: 0, ready: true) }
    }
    @Published var binReadiness: [UInt32: BinReadiness] = [:]
    /// Changes whenever the Bin's contents may have changed, so a background
    /// count that started earlier never overwrites a newer number.
    var binContentsEpoch = 0
    var binCount: Int? { selectedStorageID.flatMap { binReadiness[$0]?.count } }
    /// Why the Bin cannot be used. Never limits browsing, uploads or moves.
    var binIssue: String? { selectedStorageID.flatMap { binReadiness[$0]?.issue } }
    func isBinPath(_ path: String, storageID: UInt32? = nil) -> Bool {
        if path == BinLayout.overview { return true }
        guard let id = storageID ?? selectedStorageID else { return false }
        return binReadiness[id]?.roots.contains { BinLayout.contains(path, in: $0) } == true
    }
    var isBrowsingBin: Bool { isBinPath(currentPath) }
    func isValidTransferSource(_ file: MTPFile, storageID: UInt32? = nil) -> Bool {
        let roots = (storageID ?? selectedStorageID).flatMap { binReadiness[$0]?.roots } ?? []
        return (try? BinLayout.validateSource(file, roots: roots)) != nil
    }
    var binFolderPath: String?
    let deviceBin: DeviceBin?
    var isViewingBin: Bool { currentPath == BinLayout.overview }
    var breadcrumbs: [RemoteBreadcrumb] {
        guard isBrowsingBin else { return RemoteBreadcrumb.items(for: currentPath) }
        var items = [RemoteBreadcrumb(path: "/", name: "/"), RemoteBreadcrumb(path: BinLayout.overview, name: "Bin")]
        if let binFolderPath, BinLayout.contains(currentPath, in: binFolderPath) {
            items += RemoteBreadcrumb.items(for: currentPath).filter { BinLayout.contains($0.path, in: binFolderPath) }
        }
        return items
    }
    var canEmptyBin: Bool { isViewingBin && canDeletePermanently && binListing?.entries.isEmpty == false }
    func originalLocation(for file: MTPFile) -> String? { binListing?.item(for: file)?.originalPath }
    /// Connected and not already doing something.
    private var isIdle: Bool { !isQuitting && isConnected && !isTransferring && !isLoadingDirectory }
    /// Idle, and no earlier write left an outcome that needs a reconnect first.
    private var canWrite: Bool { isIdle && !uploadNeedsReconnect }
    var canUseBin: Bool { canWrite && binCapabilityAvailable }
    var canOpenBin: Bool { canWrite && binExists == true && !isViewingBin }
    var canDropIntoBin: Bool { canUseBin && !isBrowsingBin }
    var binHelp: String {
        if isViewingBin { return "You are viewing the Bin" }
        if let binIssue { return binIssue }
        if selectedStorage.map({ $0.info.accessCapability != 0 }) == true { return "Bin unavailable on read-only storage" }
        if isConnected && !isLoadingDirectory && !binCapabilityAvailable { return "This device does not support the Bin" }
        if uploadNeedsReconnect { return "Reconnect the device before using the Bin" }
        if isTransferring || isLoadingDirectory || isQuitting { return "Wait for the current operation to finish" }
        if binExists != true { return "Drag device items here to move them to the Bin. The Bin folder is created the first time you use it" }
        return "Click to open the Bin; drag device items here to move them to the Bin"
    }
    var uploadHelp: String {
        if isBrowsingBin { return "Uploads are unavailable inside the Bin" }
        if selectedStorage?.info.accessCapability != 0 { return "This storage is read-only" }
        if !uploadCapabilityAvailable { return "This device doesn't accept uploads" }
        if uploadNeedsReconnect { return "Reconnect the device before uploading" }
        if isTransferring || isLoadingDirectory || isQuitting { return "Wait for the current operation to finish" }
        return "Upload files or folders to the current folder"
    }
    var canDeletePermanently: Bool { canWrite && binExists == true && binDeletionAvailable }
    func canDelete(_ items: [MTPFile]) -> Bool {
        guard !items.isEmpty, Set(files).isSuperset(of: items) else { return false }
        if isBrowsingBin {
            guard canDeletePermanently else { return false }
            let binned = Set(binListing?.items.map(\.file) ?? [])
            return items.allSatisfy { file in
                if isViewingBin { return binned.contains(file) }
                return isBinPath(file.path)
            }
        }
        return canUseBin && items.allSatisfy { isValidTransferSource($0) }
    }
    func canAcceptBinDrop(_ items: [RemoteDragItem]) -> Bool {
        guard canDropIntoBin, !items.isEmpty, items.allSatisfy({ $0.browserID == browserDragID }) else { return false }
        let ids = Set(items.map(\.handle))
        let dragged = files.filter { ids.contains($0.id) }
        return dragged.count == ids.count && dragged.allSatisfy { isValidTransferSource($0) }
    }
    func acceptBinDrop(_ items: [RemoteDragItem]) {
        guard canAcceptBinDrop(items) else { return }
        let ids = Set(items.map(\.handle))
        confirmBinAction(.trash, snapshot: files.filter { ids.contains($0.id) })
    }
    var canTrash: Bool {
        canUseBin && !selectedFiles.isEmpty
            && selectedFiles.allSatisfy { isValidTransferSource($0) }
    }
    var canRestore: Bool {
        canRestoreSelection(selectedFiles)
    }
    func canRestoreSelection(_ items: [MTPFile]) -> Bool {
        guard canUseBin, isViewingBin, !items.isEmpty, let binListing else { return false }
        let restorable = Set(binListing.items.lazy.filter { $0.originalPath != nil }.map(\.file))
        return Set(files).intersection(restorable).isSuperset(of: items)
    }

    let client: any MTPBackend
    let transfers: TransferCoordinator
    let thumbnails: PhotoThumbnailStore
    var canDownload: Bool { isIdle && selectedStorageID != nil && !selectedFiles.isEmpty }
    var canUpload: Bool {
        canWrite && uploadCapabilityAvailable && !isBrowsingBin && selectedStorage?.info.accessCapability == 0
    }
    var loadGeneration = 0 {
        didSet { thumbnails.scheduleVisible([], enabled: false) }
    }
    var sessionGeneration = 0 {
        didSet { thumbnails.clear() }
    }
    var selectionAnchorID: UInt32?

    let diagnostics: DiagnosticLog?
    private let discoveredDevice: DiscoveredDevice?
    init(client: any MTPBackend, diagnostics: DiagnosticLog? = nil, discoveredDevice: DiscoveredDevice? = nil) {
        self.client = client
        deviceBin = (client as? any MTPBinBackend).map { DeviceBin(backend: $0) }
        self.diagnostics = diagnostics
        self.discoveredDevice = discoveredDevice
        transfers = TransferCoordinator(diagnostics: diagnostics)
        thumbnails = PhotoThumbnailStore(backend: client)
        thumbnails.onSessionFailure = { [weak self] key, error in
            Task { await self?.handleThumbnailFailure(key, error: error) }
        }
    }

    var thumbnailVisibilityOwner: UUID?

    var isConnected: Bool {
        isDeviceAvailable && state == .connected
    }

    var canNavigateUp: Bool {
        currentPath != "/"
    }

    var selectedStorage: MTPStorage? {
        storages.first { $0.id == selectedStorageID }
    }

    var selectedFile: MTPFile? {
        guard selectedFileIDs.count == 1 else { return nil }
        return files.first { selectedFileIDs.contains($0.id) }
    }

    var selectedFiles: [MTPFile] {
        files.filter { selectedFileIDs.contains($0.id) }
    }

    func connect() {
        Task { await connectAndLoad() }
    }

    /// A connection error is normally shown only beside Try Again. When asked
    /// for explicitly, present it as an alert too.
    func revealOperationError() {
        if operationError != nil { connectionRetryPending = false }
    }

    func dismissOperationError() {
        connectionRetryPending = false
        operationError = nil
    }

    func connectAndLoad() async {
        guard isDeviceAvailable, !isQuitting, state != .connecting, state != .recovering, state != .disconnecting,
            !isConnected, !isTransferring
        else {
            return
        }
        sessionGeneration += 1
        let session = sessionGeneration
        connectionRetryPending = false
        state = .connecting
        browsingIssue = nil
        clearListing()
        operationError = nil
        let started = DiagnosticLog.start()
        if let device = discoveredDevice {
            diagnostics?.record(.deviceDetails, usbVendor: device.vendor, usbProduct: device.product,
                details: .device(manufacturer: device.manufacturer, model: device.name,
                    firmware: "", usbRegistryID: device.target))
        }
        do {
            let availableStorages = try await client.connect()
            guard session == sessionGeneration else { return }
            guard let initialStorage = availableStorages.first else { throw BackendError.noStorage }
            deviceDetails = await client.deviceDetails()
            guard session == sessionGeneration else { return }
            try await findBins(availableStorages, session: session)
            guard session == sessionGeneration else { return }
            storages = availableStorages
            selectedStorageID = availableStorages.first?.id
            uploadNeedsReconnect = false
            uploadCapabilityAvailable = await supportsUpload(to: selectedStorageID)
            guard session == sessionGeneration else { return }
            loadGeneration += 1
            isLoadingDirectory = true
            let listingStarted = DiagnosticLog.start()
            try await readDirectory(storageID: initialStorage.id, path: "/", generation: loadGeneration)
            guard session == sessionGeneration else { return }
            isLoadingDirectory = false
            if !isDeviceAvailable { await disconnectAndReset(); return }
            diagnostics?.record(.connect, since: started)
            diagnostics?.record(.listing, since: listingStarted)
            recordBrowserCapabilities()
            countBinsInBackground(session: session)
        } catch {
            diagnostics?.record(.connect, since: started, failure: .classify(error))
            guard session == sessionGeneration else { return }
            // A storage ID alone is not a usable connection. Release even a
            // healthy session if its initial root cannot be read, so Retry opens fresh.
            _ = try? await client.disconnect()
            guard session == sessionGeneration else { return }
            forgetSession()
            let cancelled = error is CancellationError
            state = cancelled ? .disconnected : .failed(error.localizedDescription)
            operationError = cancelled ? nil : error.localizedDescription
            connectionRetryPending = !cancelled
        }
    }

    var isBusy: Bool {
        isTransferring || isLoadingDirectory || state == .connecting
            || state == .recovering || state == .disconnecting
    }

    func markDeviceUnavailable() {
        isDeviceAvailable = false
        thumbnails.scheduleVisible([], enabled: false)
        remoteTransfer?.cancel()
        transfers.cancelTransfer()
    }

    func deviceWasRemoved() async {
        markDeviceUnavailable()
        while isBusy { try? await Task.sleep(for: .milliseconds(50)) }
        let error = operationError
        let retryConnection = connectionRetryPending
        let result = transferConfirmation
        await disconnectAndReset()
        operationError = error
        connectionRetryPending = retryConnection
        transferConfirmation = result
    }

    /// Quit is deferred until the current operation has returned and released
    /// its session gate. Do not cancel a non-interruptible USB file mid-stream.
    func prepareToQuit() async {
        isQuitting = true
        thumbnails.scheduleVisible([], enabled: false)
        remoteTransfer?.cancel()
        transfers.cancelTransfer()
        while isBusy { try? await Task.sleep(for: .milliseconds(50)) }
        await disconnectAndReset()
    }

    func disconnect() {
        Task { await disconnectAndReset() }
    }

    func disconnectAndReset() async {
        guard !isTransferring, state != .disconnecting else { return }
        sessionGeneration += 1
        loadGeneration += 1
        state = .disconnecting
        let started = DiagnosticLog.start()
        do {
            _ = try await client.disconnect()
            diagnostics?.record(.disconnect, since: started)
        } catch {
            diagnostics?.record(.disconnect, since: started, failure: .classify(error))
        }
        reset()
    }

    func selectStorage(_ id: UInt32?) {
        guard isConnected, !isTransferring else { return }
        if id == selectedStorageID {
            // Like a Finder sidebar item: always go to the top folder.
            if id != nil, currentPath != "/" { Task { await load(path: "/") } }
            return
        }
        guard id == nil || storages.contains(where: { $0.id == id }) else { return }
        // Invalidate the old storage's handles synchronously, before the new
        // listing task gets a turn or a user can request a download.
        loadGeneration += 1
        clearListing()
        clearCapabilities()
        currentPath = "/"
        isLoadingDirectory = false
        selectedStorageID = id
        let session = sessionGeneration
        Task {
            let available = await supportsUpload(to: id)
            guard session == sessionGeneration, id == selectedStorageID, isConnected else { return }
            uploadCapabilityAvailable = available
            await load(path: "/")
        }
    }

    func refresh() {
        guard isConnected, !isTransferring else { return }
        Task { await load(path: currentPath, refreshBin: true) }
    }

    func sortFiles(by sort: FileSort) {
        guard sort != fileSort else { return }
        fileSort = sort
        files.sort(by: sort.inOrder)
    }

    func selectAll() {
        guard !isTransferring else { return }
        selectedFileIDs = Set(files.map(\.id))
        selectionAnchorID = files.first?.id
    }

    func clearSelection() {
        guard !isTransferring else { return }
        selectedFileIDs.removeAll()
        selectionAnchorID = nil
    }

    /// Boundary for selection changes made by the AppKit table (keyboard and
    /// accessibility included). Keeping this model-owned prevents a later
    /// shift-click from extending an obsolete anchor.
    func replaceSelection(_ proposedIDs: Set<UInt32>) {
        guard !isTransferring else { return }
        let validIDs = proposedIDs.intersection(files.map(\.id))
        guard validIDs != selectedFileIDs else { return }
        let previousIDs = selectedFileIDs
        let addedIDs = validIDs.subtracting(selectedFileIDs)
        selectedFileIDs = validIDs
        if validIDs.isEmpty {
            selectionAnchorID = nil
        } else if validIDs.count == 1 {
            selectionAnchorID = validIDs.first
        } else if let anchor = selectionAnchorID,
            previousIDs.contains(anchor), validIDs.contains(anchor)
        {
            // Preserve the start while a native keyboard range grows/shrinks.
        } else if addedIDs.count == 1, let added = addedIDs.first {
            selectionAnchorID = added
        } else {
            selectionAnchorID = files.first { validIDs.contains($0.id) }?.id
        }
    }

    func select(_ file: MTPFile, modifiers: NSEvent.ModifierFlags) {
        guard !isTransferring, files.contains(where: { $0.id == file.id }) else { return }
        if modifiers.contains(.shift),
            let anchorID = selectionAnchorID,
            let anchorIndex = files.firstIndex(where: { $0.id == anchorID }),
            let clickedIndex = files.firstIndex(where: { $0.id == file.id })
        {
            let range = min(anchorIndex, clickedIndex)...max(anchorIndex, clickedIndex)
            let rangeIDs = Set(range.map { files[$0].id })
            if modifiers.contains(.command) {
                selectedFileIDs.formUnion(rangeIDs)
            } else {
                selectedFileIDs = rangeIDs
            }
            return
        }

        if modifiers.contains(.command) {
            var replacement = selectedFileIDs
            if replacement.contains(file.id) {
                replacement.remove(file.id)
                selectionAnchorID = nil
            } else {
                replacement.insert(file.id)
                selectionAnchorID = file.id
            }
            replaceSelection(replacement)
        } else {
            selectionAnchorID = file.id
            replaceSelection([file.id])
        }
    }

    func open(_ file: MTPFile) {
        guard isConnected, file.isFolder, !isTransferring, !isLoadingDirectory, files.contains(file) else { return }
        if isViewingBin { binFolderPath = originalLocation(for: file) != nil ? file.path : nil }
        Task { await load(path: file.path) }
    }

    func navigateUp() {
        guard canNavigateUp, !isTransferring else { return }
        let parent = isViewingBin ? "/" : currentPath == binFolderPath ? BinLayout.overview : (currentPath as NSString).deletingLastPathComponent
        Task { await load(path: parent.isEmpty ? "/" : parent) }
    }

    private func reset() {
        connectionRetryPending = false
        binFolderPath = nil
        uploadNeedsReconnect = false
        loadGeneration += 1
        state = .disconnected
        forgetSession()
        isTransferring = false
        operationError = nil
        transferConfirmation = nil
    }

    /// Forgets the visible folder and selection; their handles must not be reused.
    func clearListing() {
        files = []
        binListing = nil
        selectedFileIDs.removeAll()
        selectionAnchorID = nil
    }

    /// Per-storage abilities, worked out again whenever the storage changes.
    func clearCapabilities() {
        binDeletionAvailable = false
        binExists = nil
        binCapabilityAvailable = false
        uploadCapabilityAvailable = false
    }

    /// Everything learned from a device session. The caller sets the new state.
    func forgetSession() {
        browsingIssue = nil
        storages = []
        storageWriteCapabilities = [:]
        binReadiness = [:]
        selectedStorageID = nil
        currentPath = "/"
        isLoadingDirectory = false
        clearListing()
        clearCapabilities()
    }

    func recordTransfer(
        _ direction: DiagnosticTransferDirection, since started: UInt64,
        failure: DiagnosticFailure?, transferID: UInt64?
    ) {
        diagnostics?.record(direction == .download ? .download : .upload, since: started, failure: failure,
            transferID: transferID, transferDirection: direction)
    }
}
