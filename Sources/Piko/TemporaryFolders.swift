import Darwin
import Foundation

/// Remembers the private folders holding unfinished transfers, so that files
/// left by Quit Now or a crash are removed rather than silently filling a disk.
/// Only folders Piko itself created and recorded are ever removed.
final class TemporaryFolders: @unchecked Sendable {
    static let shared = TemporaryFolders()
    /// Every kind of folder Piko makes. Only these names are ever cleaned up.
    enum Kind: String, CaseIterable {
        case staging = ".piko-staging-", promise = ".piko-promise-", upload = "piko-upload-"
        case deviceCopy = "piko-device-copy-", thumbnails = "piko-thumbnails-", bin = "piko-bin-"
    }
    private let lock = NSLock()
    private let defaults: UserDefaults
    private let key = "temporaryFolders.v1"
    private let process: Int
    private var current: Set<String> = []

    init(defaults: UserDefaults = .standard, process: Int = Int(getpid())) {
        self.defaults = defaults
        self.process = process
    }

    /// Creates a private, uniquely named folder and records it until `remove`.
    func make(_ kind: Kind, in parent: URL = FileManager.default.temporaryDirectory) throws -> URL {
        let folder = parent.appendingPathComponent(kind.rawValue + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        register(folder)
        return folder
    }

    func register(_ folder: URL) {
        lock.withLock {
            current.insert(folder.path)
            var records = stored
            records[folder.path] = process
            defaults.set(records, forKey: key)
        }
    }

    /// Deletes the folder and forgets it.
    func remove(_ folder: URL) {
        try? FileManager.default.removeItem(at: folder)
        lock.withLock {
            current.remove(folder.path)
            forget([folder.path])
        }
    }

    /// Everything this process still owns, for use immediately before exit.
    func removeAll() {
        for path in lock.withLock({ current }) { remove(URL(fileURLWithPath: path)) }
    }

    /// Folders recorded by a Piko process that is no longer running.
    func removeAbandoned() {
        let abandoned = lock.withLock {
            stored.filter { !current.contains($0.key) && ($0.value == process || !Self.isRunning($0.value)) }.keys
        }
        var finished: [String] = []
        for path in abandoned {
            let folder = URL(fileURLWithPath: path)
            guard Self.isOwnName(folder.lastPathComponent) else { finished.append(path); continue }
            // Keep the record while an external disk is unplugged.
            guard FileManager.default.fileExists(atPath: folder.deletingLastPathComponent().path) else { continue }
            // attributesOfItem does not follow a link put in the folder's place.
            guard let type = try? FileManager.default.attributesOfItem(atPath: path)[.type] as? FileAttributeType,
                type == .typeDirectory else { finished.append(path); continue }
            if (try? FileManager.default.removeItem(at: folder)) != nil { finished.append(path) }
        }
        lock.withLock { forget(finished) }
    }

    private var stored: [String: Int] { defaults.dictionary(forKey: key) as? [String: Int] ?? [:] }

    private func forget(_ paths: [String]) {
        var records = stored
        for path in paths { records[path] = nil }
        if records.isEmpty { defaults.removeObject(forKey: key) } else { defaults.set(records, forKey: key) }
    }

    private static func isOwnName(_ name: String) -> Bool {
        Kind.allCases.contains { kind in
            name.hasPrefix(kind.rawValue) && UUID(uuidString: String(name.dropFirst(kind.rawValue.count))) != nil
        }
    }

    private static func isRunning(_ process: Int) -> Bool {
        kill(pid_t(truncatingIfNeeded: process), 0) == 0 || errno == EPERM
    }
}
