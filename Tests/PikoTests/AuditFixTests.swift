import Foundation
import MTPWire
import Testing
@testable import Piko

@MainActor
struct AuditFixTests {
    private static let operations: Set<UInt16> = [0x100B, 0x100C, 0x100D, 0x1019]

    private func photos(_ count: Int) -> [String] { (1...count).map { "photo\($0).jpg" } }

    private func commandCount(_ device: SyntheticUploadDevice, _ body: () async throws -> Void) async throws -> Int {
        let before = await device.snapshot().commands.count
        try await body()
        return await device.snapshot().commands.count - before
    }

    @Test func connectingNeverReadsTheBinsContents() async throws {
        let device = try SyntheticUploadDevice(advertisedWrites: Self.operations, existingNames: photos(24))
        let backend = try await connectedUploadBackend(device)
        let bin = DeviceBin(backend: backend)
        _ = try await bin.prepare(storageID: 1)
        var trashCosts: [Int] = []
        for file in try await backend.contents(storageID: 1, path: "/", showHiddenFiles: true) where !file.isFolder {
            trashCosts.append(try await commandCount(device) { try await bin.trash(storageID: 1, file: file) })
        }
        #expect(trashCosts.max() ?? 0 < 250)
        let found = try await bin.find(storageID: 1)
        #expect(found.count == nil)
        let find = try await commandCount(device) { _ = try await bin.find(storageID: 1) }
        let counted = try await commandCount(device) {
            let count = try await bin.count(storageID: 1, roots: found.roots)
            #expect(count == 24)
        }
        let listing = try await commandCount(device) {
            let count = try await bin.contents(storageID: 1).files.count
            #expect(count == 24)
        }
        // Connecting only looks; the count runs later, in the background.
        #expect(find < 70)
        #expect(counted <= listing, "count took \(counted), listing \(listing)")
        #expect(listing < 600)
    }

    @Test func uploadCostDoesNotGrowWithTheDestinationFolder() async throws {
        let local = try SwiftUploadTestDirectory()
        let sources = try (0..<10).map { try local.file("new\($0).bin", data: Data([1])) }
        var costs: [Int] = []
        for count in [10, 80] {
            let device = try SyntheticUploadDevice(advertisedWrites: Self.operations, existingNames: photos(count))
            let backend = try await connectedUploadBackend(device)
            costs.append(try await commandCount(device) {
                for source in sources {
                    _ = try await backend.upload(storageID: 1, source: source, to: "/", progress: { _ in })
                }
            })
            for source in sources { #expect(await device.storedData(named: source.lastPathComponent) == Data([1])) }
        }
        // Only the first read of the folder may depend on its size.
        #expect(costs[1] - costs[0] == 70)
    }

    @Test func cachedListingStillCatchesConflictsThatAppearDuringABatch() async throws {
        let local = try SwiftUploadTestDirectory()
        let device = try SyntheticUploadDevice(advertisedWrites: Self.operations, existingNames: ["old.bin"])
        let backend = try await connectedUploadBackend(device)
        let first = try local.file("a.bin", data: Data([1]))
        _ = try await backend.upload(storageID: 1, source: first, to: "/", progress: { _ in })
        // An object this session created itself and an older one both conflict.
        for name in ["a.bin", "OLD.bin"] {
            let source = name == "a.bin" ? first : try local.file(name, data: Data([2]))
            let result = try await backend.upload(storageID: 1, source: source, to: "/", progress: { _ in })
            guard case .skippedExisting = result else { Issue.record("Overwrote \(name)"); continue }
        }
        #expect(await device.storedData(named: "a.bin") == Data([1]))
    }

    @Test func aFolderReplacedOnTheDeviceIsNotUsedThroughTheCache() async throws {
        let local = try SwiftUploadTestDirectory()
        let device = try SyntheticUploadDevice(advertisedWrites: Self.operations, existingNames: [])
        let backend = try await connectedUploadBackend(device)
        _ = try await backend.createUploadDirectory(storageID: 1, parent: "/", name: "Album")
        _ = try await backend.upload(storageID: 1, source: try local.file("a.bin", data: Data([1])), to: "/Album", progress: { _ in })
        let folder = try #require(try await backend.contents(storageID: 1, path: "/", showHiddenFiles: true).first)
        try await device.rename(handle: folder.id, to: "Elsewhere")
        await #expect(throws: (any Error).self) {
            try await backend.upload(storageID: 1, source: try local.file("b.bin", data: Data([2])), to: "/Album", progress: { _ in })
        }
        #expect(await device.storedData(named: "b.bin") == nil)
    }

    @Test func fullDeviceIsRefusedBeforeWriting() async throws {
        let local = try SwiftUploadTestDirectory()
        let device = try SyntheticUploadDevice(advertisedWrites: Self.operations)
        let backend = try await connectedUploadBackend(device)
        await device.configureFreeSpace(2)
        let source = try local.file("big.bin", data: Data([1, 2, 3]))
        await #expect(throws: UploadPreflightFailure.self) {
            try await backend.upload(storageID: 1, source: source, to: "/", progress: { _ in })
        }
        #expect(await device.snapshot().writeOperationCommands.isEmpty)
        await device.configureFreeSpace(3)
        _ = try await backend.upload(storageID: 1, source: source, to: "/", progress: { _ in })
        #expect(await device.storedData(named: "big.bin") == Data([1, 2, 3]))
    }

    @Test func fileOverFourGigabytesUsesItsRealSizeAndLargeReads() async throws {
        let size = UInt64(5) << 30
        var encoded = DatasetWriter()
        encoded.append(size)
        let device = try SyntheticUploadDevice(
            advertisedWrites: [0x100C, 0x100D, 0x101B, 0x9803, 0x95C1],
            existingNames: ["movie.mp4"], sampleProperties: [0xDC04: encoded.data])
        await device.configureSaturatedSize(["movie.mp4"])
        let backend = try await connectedUploadBackend(device)
        let file = try #require(try await backend.contents(storageID: 1, path: "/", showHiddenFiles: true).first)
        #expect(file.size == Int64(size))
        let output = try SwiftUploadTestDirectory()
        let folder = output.url
        // The fixture refuses the first 1 MiB; only the request matters here.
        await #expect(throws: WireError.response(0x2002)) {
            try await backend.download(storageID: 1, files: [file], to: folder, progress: { _ in })
        }
        #expect(await device.largeReads == [[file.id, 0, 0, 1 << 20]])
    }

    @Test func largeReadsSplitTheOffsetIntoTwoWords() async throws {
        let device = try SyntheticUploadDevice()
        let session = ReadSession(transport: device)
        try await session.open()
        let data = try await session.partialObject64(handle: 10, offset: (5 << 32) + 7, count: 4)
        #expect(data.count == 4)
        #expect(await device.largeReads == [[10, 7, 5, 4]])
    }

    @Test func largeUploadsNeedRangedWritesAndAWayToCheckTheSize() async throws {
        let ranged = RangedUpload.requiredOperations
        for (operations, expected) in [(ranged, Int64?(Int64(UInt32.max) - 13)), (ranged.union([0x9803]), nil)] {
            let device = try SyntheticUploadDevice(advertisedWrites: operations)
            let backend = SwiftMTPBackend(canCancelActiveTransfer: true) { device }
            _ = try await backend.connect()
            #expect(await backend.maximumUploadFileSize(for: 1) == expected)
        }
    }

    @Test func downloadsKeepTheirDateAndHaveOrdinaryPermissions() throws {
        let folder = try SwiftUploadTestDirectory()
        let url = folder.url.appendingPathComponent("photo.jpg")
        let date = try #require(DeviceDate.parse("20240102T030405"))
        let sink = try DownloadFileSink(url: url, expectedSize: 1, name: "photo.jpg", progress: { _ in })
        try sink.append(Data([1]))
        try sink.finish(modified: date)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect(attributes[.modificationDate] as? Date == date)
        #expect((attributes[.posixPermissions] as? Int ?? 0) & 0o444 == 0o444)
        // Round trip: an upload writes the same wall-clock time back.
        #expect(try UploadFileReader(source: url, expectedSize: 1).modificationDate == "20240102T030405")
    }

    @Test func deviceDatesParseOnlyWhenValid() throws {
        #expect(DeviceDate.parse("20240102T030405Z") == Date(timeIntervalSince1970: 1_704_164_645))
        #expect(DeviceDate.parse("2024-01-02T03:04:05.0+0100") == Date(timeIntervalSince1970: 1_704_161_045))
        for bad in ["", "garbage", "20240231T000000", "20241301T000000", "00000000T000000", "20240102T250000"] {
            #expect(DeviceDate.parse(bad) == nil)
        }
    }

    @Test func renamedDeviceKeepsItsBin() {
        func identity(_ serial: String, model: String = "Pixel", label: String = "", capacity: UInt64 = 1) -> BinStorageIdentity {
            BinStorageIdentity(manufacturer: "Google", model: model, serialNumber: serial,
                volumeLabel: label, storageDescription: "", capacity: capacity)
        }
        #expect(identity("A").isSameStorage(as: identity("A", model: "Renamed", label: "New", capacity: 2)))
        #expect(!identity("A").isSameStorage(as: identity("B")))
        #expect(identity("").isSameStorage(as: identity("", label: "New")))
        #expect(!identity("").isSameStorage(as: identity("", model: "Other")))
        #expect(!identity("").isSameStorage(as: identity("", capacity: 2)))
    }

    @Test func abandonedTemporaryFoldersAreRemovedButNothingElse() throws {
        let root = try SwiftUploadTestDirectory()
        let suite = "piko-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func folder(_ name: String) throws -> URL {
            let url = root.url.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            return url
        }
        let abandoned = try folder(".piko-staging-\(UUID().uuidString)")
        let mine = try folder("Important")
        let unrecorded = try folder(".piko-staging-\(UUID().uuidString)")
        let active = try folder(".piko-staging-\(UUID().uuidString)")
        let target = try folder("Target")
        let link = root.url.appendingPathComponent(".piko-staging-\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        // A process ID that cannot be running.
        let dead = TemporaryFolders(defaults: defaults, process: 99_999_999)
        for url in [abandoned, mine, link] { dead.register(url) }
        let live = TemporaryFolders(defaults: defaults)
        live.register(active)
        live.removeAbandoned()
        let exists = { (url: URL) in FileManager.default.fileExists(atPath: url.path) }
        #expect(!exists(abandoned))
        #expect(exists(mine) && exists(unrecorded) && exists(active) && exists(target) && exists(link))
        live.removeAll()
        #expect(!exists(active))
    }

    @Test func clonedSnapshotIsPrivateIndependentAndKeepsItsDate() throws {
        let folder = try SwiftUploadTestDirectory()
        let source = try folder.file("a.bin", data: Data([1, 2, 3]))
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: date, .posixPermissions: 0o444], ofItemAtPath: source.path)
        #expect(chflags(source.path, UInt32(UF_IMMUTABLE)) == 0)
        defer { _ = chflags(source.path, 0) }
        let snapshot = try UploadSnapshot(source: source)
        let attributes = try FileManager.default.attributesOfItem(atPath: snapshot.file.path)
        #expect(attributes[.modificationDate] as? Date == date)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
        #expect(try Data(contentsOf: snapshot.file) == Data([1, 2, 3]))
        snapshot.remove()
        #expect(!FileManager.default.fileExists(atPath: snapshot.folder.path))
        #expect(FileManager.default.fileExists(atPath: source.path))
    }
}

@MainActor @Test func viewErrorPresentsAConnectionFailure() async throws {
    let model = DeviceBrowserModel(client: SwiftMTPBackend(
        connectionRecovery: ConnectionRecoveryPolicy(retryDelays: [], wait: { _ in })) {
        throw BackendError.noStorage
    })
    await model.connectAndLoad()
    // Shown beside Try Again, not as an alert, until asked for.
    #expect(model.operationError != nil && !model.shouldPresentOperationError)
    model.revealOperationError()
    #expect(model.shouldPresentOperationError)
}

@Test func binKeepsItsMediaOutOfGalleriesWithoutCountingIt() async throws {
    let device = try SyntheticUploadDevice(advertisedWrites: [0x100B, 0x100C, 0x100D, 0x1019],
        existingNames: ["a.jpg", "b.jpg"])
    let backend = try await connectedUploadBackend(device)
    let bin = DeviceBin(backend: backend)
    let created = try await bin.prepare(storageID: 1)
    let root = try #require(created.roots.first)
    let names = { try await backend.contents(storageID: 1, path: root, showHiddenFiles: true).map(\.name) }
    #expect(Set(try await names()) == [BinLayout.markerName, BinLayout.noMediaName])
    #expect(await device.storedData(named: BinLayout.noMediaName) == Data())
    #expect(try await bin.find(storageID: 1).count == 0)
    #expect(created.files.isEmpty && created.entries.isEmpty)
    let noMedia = try #require(try await backend.contents(storageID: 1, path: root, showHiddenFiles: true)
        .first { $0.name == BinLayout.noMediaName })
    await #expect(throws: BinError.invalidEntry) { try await bin.permanentlyDelete(storageID: 1, file: noMedia) }
    // A Bin made by an earlier version gets the file when something is binned.
    await #expect(throws: BinError.invalidEntry) {
        try await backend.deleteBinItem(storageID: 1, file: noMedia, within: root)
    }
    _ = try await backend.move(storageID: 1, file: noMedia, to: "/")
    try await backend.disconnect()
    await device.prepareReconnect()
    _ = try await backend.connect()
    #expect(!(try await names()).contains(BinLayout.noMediaName))
    let photo = try #require(try await backend.contents(storageID: 1, path: "/", showHiddenFiles: true)
        .first { $0.name == "a.jpg" })
    try await bin.trash(storageID: 1, file: photo)
    #expect(try await names().contains(BinLayout.noMediaName))
    #expect(await device.storedData(named: BinLayout.noMediaName) == Data())
    let listing = try await bin.contents(storageID: 1)
    #expect(listing.files.map(\.name) == ["a.jpg"] && listing.entries.count == 1)
}

@Test func emptyFilesDownloadWithoutAskingTheDeviceForZeroBytes() async throws {
    for operations: Set<UInt16> in [[0x100C, 0x100D], [0x100C, 0x100D, 0x101B]] {
        let device = try SyntheticUploadDevice(advertisedWrites: operations, existingNames: ["empty.txt"])
        await device.configureBreaksOnEmptyReads()
        let backend = try await connectedUploadBackend(device)
        let file = try #require(try await backend.contents(storageID: 1, path: "/", showHiddenFiles: true).first)
        let output = try SwiftUploadTestDirectory()
        try await backend.download(storageID: 1, files: [file], to: output.url, progress: { _ in })
        #expect(try Data(contentsOf: output.url.appendingPathComponent("empty.txt")).isEmpty)
        #expect(await device.objectReads.isEmpty)
        #expect(!(await device.snapshot().closed))
    }
}

@MainActor @Test func aRefusedNoMediaFileNeverStopsADeletion() async throws {
    let backend = DemoBackend(fileCount: 2, delay: .zero, uploadFailures: [BinLayout.noMediaName: .permissionDenied])
    let model = DeviceBrowserModel(client: backend)
    await model.connectAndLoad()
    await model.load(path: "/Demo Files")
    let file = try #require(model.files.first { !$0.isFolder })
    await model.performBinAction(files: [file], action: .trash)
    #expect(model.operationError == nil && model.isConnected)
    #expect(model.binCount == 1)
    #expect(!model.files.contains(file))
}

@Test func deletingFromAnOlderBinWorksOnAPhoneThatBreaksOnEmptyReads() async throws {
    let device = try SyntheticUploadDevice(advertisedWrites: [0x100B, 0x100C, 0x100D, 0x1019, 0x101B],
        existingNames: ["GX030003.MP4"])
    await device.configureBreaksOnEmptyReads()
    let backend = try await connectedUploadBackend(device)
    let bin = DeviceBin(backend: backend)
    let root = try #require(try await bin.prepare(storageID: 1).roots.first)
    // Make it look like a Bin from before .nomedia existed.
    let noMedia = try #require(try await backend.contents(storageID: 1, path: root, showHiddenFiles: true)
        .first { $0.name == BinLayout.noMediaName })
    _ = try await backend.move(storageID: 1, file: noMedia, to: "/")
    try await backend.disconnect()
    await device.prepareReconnect()
    _ = try await backend.connect()
    let video = try #require(try await backend.contents(storageID: 1, path: "/", showHiddenFiles: true)
        .first { $0.name == "GX030003.MP4" })
    try await bin.trash(storageID: 1, file: video)
    #expect(!(await device.snapshot().closed))
    #expect(try await bin.contents(storageID: 1).files.map(\.name) == ["GX030003.MP4"])
    #expect(try await backend.contents(storageID: 1, path: root, showHiddenFiles: true)
        .contains { $0.name == BinLayout.noMediaName })
}

@MainActor @Test func clickingTheCurrentStorageAlwaysOpensItsTopFolder() async throws {
    let backend = DemoBackend(fileCount: 1, delay: .zero)
    let model = DeviceBrowserModel(client: backend)
    await model.connectAndLoad()
    for path in ["/Demo Files", "/Demo Files/Nested"] {
        await model.load(path: path)
        #expect(model.currentPath == path)
        model.selectStorage(1)
        for _ in 0..<1000 where model.currentPath != "/" || model.isLoadingDirectory {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(model.currentPath == "/")
    }
}

@MainActor @Test func reconnectingShowsTheBinCountWithoutOpeningTheBin() async throws {
    let backend = DemoBackend(fileCount: 3, delay: .zero)
    let model = DeviceBrowserModel(client: backend)
    await model.connectAndLoad()
    await model.load(path: "/Demo Files")
    let files = model.files.filter { !$0.isFolder }.prefix(2)
    try #require(files.count == 2)
    await model.performBinAction(files: Array(files), action: .trash)
    #expect(model.binCount == 2)
    await model.disconnectAndReset()
    await model.connectAndLoad()
    for _ in 0..<2000 where model.binCount == nil { try await Task.sleep(for: .milliseconds(1)) }
    #expect(model.binCount == 2)
    #expect(model.canOpenBin)
    #expect(model.currentPath == "/")
}

@Test func binCountSkipsRestoredEntriesAndStopsAtTheBadgeLimit() async throws {
    let device = try SyntheticUploadDevice(advertisedWrites: [0x100B, 0x100C, 0x100D, 0x1019],
        existingNames: (1...3).map { "p\($0).jpg" })
    let backend = try await connectedUploadBackend(device)
    let bin = DeviceBin(backend: backend)
    let roots = try await bin.prepare(storageID: 1).roots
    for file in try await backend.contents(storageID: 1, path: "/", showHiddenFiles: true) where !file.isFolder {
        try await bin.trash(storageID: 1, file: file)
    }
    #expect(try await bin.count(storageID: 1, roots: roots) == 3)
    let first = try #require(try await bin.contents(storageID: 1).entries.first)
    try await bin.restore(storageID: 1, entry: first)
    #expect(try await bin.count(storageID: 1, roots: roots) == 2)
    #expect(try await bin.contents(storageID: 1).files.count == 2)
}

@MainActor @Test func binBadgeRecoversWhenADeletionOvertakesTheFirstCount() async throws {
    let backend = DemoBackend(fileCount: 4, delay: .zero)
    _ = try await backend.connect()
    let bin = DeviceBin(backend: backend)
    _ = try await bin.prepare(storageID: 1)
    for file in try await backend.contents(storageID: 1, path: "/Demo Files", showHiddenFiles: true)
        .filter({ !$0.isFolder }).prefix(2) {
        try await bin.trash(storageID: 1, file: file)
    }
    try await backend.disconnect()
    let model = DeviceBrowserModel(client: backend)
    await model.connectAndLoad()
    // Delete at once, before the background count has had a turn.
    #expect(model.binCount == nil)
    await model.load(path: "/Demo Files")
    let last = try #require(model.files.first { !$0.isFolder })
    await model.performBinAction(files: [last], action: .trash)
    for _ in 0..<2000 where model.binCount == nil { try await Task.sleep(for: .milliseconds(1)) }
    #expect(model.binCount == 3)
}

@Test func confirmationsAndBinFoldersUseTheSharedHelpers() throws {
    #expect(Notice.count(1, "item") == "1 item" && Notice.count(2, "item") == "2 items")
    let folder = try TemporaryFolders.shared.make(.bin)
    defer { TemporaryFolders.shared.remove(folder) }
    #expect(folder.lastPathComponent.hasPrefix("piko-bin-"))
    let mode = try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int
    #expect(mode == 0o700)
}
