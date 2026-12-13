import Foundation
import MTPWire

enum ConflictPolicy: String, CaseIterable, Sendable { case keepBoth, skip, replace }

/// Shared write-failure classification for local uploads and device copies.
/// A preflight failure cannot leave a remote object, even when the underlying
/// error is unfamiliar. Session recovery remains the caller's responsibility.
struct UploadFailure {
    let underlying: any Error
    let beforeWrite: Bool

    init(_ error: any Error, writeAttempted: Bool) {
        let preflight = error as? UploadPreflightFailure
        underlying = preflight?.underlying ?? error
        beforeWrite = !writeAttempted || preflight != nil
    }

    var isUncertain: Bool {
        guard !beforeWrite else { return false }
        switch underlying {
        case UploadError.rejected, UploadError.readOnlyStorage, UploadError.unsupportedSource,
            UploadError.sourceChanged, UploadError.unsupportedBackend:
            return false
        default: return true
        }
    }
}

struct TransferResult: Identifiable, Equatable, Sendable {
    enum Outcome: Equatable, Sendable {
        case downloaded(URL)
        case uploaded(String)
        case uploadedDirectory(String)
        case uploadExcluded(String)
        case uploadUncertain(String)
        case uploadCancelled(String, requiresInspection: Bool = false)
        case uploadConflict(String)
        /// Left out because its parent folder was skipped or failed; the
        /// folder's own result explains why.
        case insideSkippedFolder
        case createdDirectory(URL)
        case skipped
        case failed(String)
        case notAttempted
    }
    let id = UUID()
    let source: String
    let outcome: Outcome
}

enum TransferError: LocalizedError, Equatable {
    case invalidDestination, invalidDownloadedFile
    case sizeMismatch(expected: Int64, actual: Int64)
    case treeLimit, ambiguousLocalFolderNames
    case filePromiseDestinationExists
    case filePromiseFailed(String)
    var errorDescription: String? {
        switch self {
        case .invalidDestination: "Piko can't save to that folder. Choose an ordinary folder."
        case .invalidDownloadedFile: "The download didn't produce the expected file. Try again."
        case .sizeMismatch(let expected, let actual):
            "The download was incomplete: \(ByteCountFormatter.string(fromByteCount: actual, countStyle: .file)) of \(ByteCountFormatter.string(fromByteCount: expected, countStyle: .file)). Try again."
        case .treeLimit: "This folder contains too many items to copy."
        case .ambiguousLocalFolderNames:
            "Some folder names would clash on this Mac, for example names that differ only in capital letters."
        case .filePromiseDestinationExists:
            "An item with that name is already there."
        case .filePromiseFailed(let message): message
        }
    }
}

/// A single classification pass for UI summaries and diagnostic outcomes.
/// Keeps presentation independent of browser state and transfer execution.
struct TransferSummary {
    private(set) var downloaded = 0
    private(set) var uploaded = 0
    private(set) var folders = 0
    private(set) var excluded = 0
    private(set) var skipped = 0
    private(set) var pending = 0
    private(set) var failed: [TransferResult] = []
    private(set) var uncertain: [TransferResult] = []
    private(set) var cancelled: [TransferResult] = []
    private(set) var conflicts: [TransferResult] = []

    init(_ results: [TransferResult]) {
        for result in results {
            switch result.outcome {
            case .downloaded: downloaded += 1
            case .uploaded: uploaded += 1
            case .uploadedDirectory: folders += 1
            case .uploadExcluded: excluded += 1
            case .skipped: skipped += 1
            case .notAttempted: pending += 1
            case .failed: failed.append(result)
            case .uploadUncertain: uncertain.append(result)
            case .uploadCancelled: cancelled.append(result)
            case .uploadConflict: conflicts.append(result)
            case .createdDirectory, .insideSkippedFolder: break
            }
        }
    }

    var downloadFailure: DiagnosticFailure? {
        !failed.isEmpty ? .other : pending > 0 ? .cancelled : nil
    }

    var uploadFailure: DiagnosticFailure? {
        (!failed.isEmpty || !uncertain.isEmpty) ? .other
            : !conflicts.isEmpty ? .conflict : !cancelled.isEmpty || pending > 0 ? .cancelled : nil
    }

    var cancellationNeedsInspection: Bool {
        cancelled.contains {
            if case .uploadCancelled(_, requiresInspection: true) = $0.outcome { true } else { false }
        }
    }

    func requiresAttention(wasCancelled: Bool) -> Bool {
        !failed.isEmpty || !uncertain.isEmpty || !conflicts.isEmpty || skipped > 0
            || cancellationNeedsInspection || (pending > 0 && !wasCancelled)
    }

    func downloadMessage(destination: URL, interrupted: Bool = false) -> String {
        let issues = failed.count + skipped
        let headline: String
        if interrupted { headline = "Download interrupted" }
        else if !failed.isEmpty {
            headline = issues == 1 && failed.count == 1 ? "\(Notice.quoted(failed[0].source)) couldn't be downloaded"
                : "\(Notice.count(failed.count, "item")) couldn't be downloaded"
        } else if skipped > 0 { headline = "\(Notice.count(skipped, "item")) weren't downloaded" }
        else if pending > 0 { headline = "Download stopped" }
        else { headline = "Download finished" }
        var body: [String] = []
        if interrupted { body.append("The connection to the device was lost.") }
        body.append(Notice.list([
            downloaded > 0 ? "\(downloaded) downloaded" : nil,
            skipped > 0 ? "\(skipped) skipped because \(skipped == 1 ? "a file with that name is" : "files with those names are") already in \(Notice.folder(destination.path))" : nil,
            failed.count > 0 ? "\(failed.count) failed" : nil,
            pending > 0 ? "\(pending) not started" : nil,
        ]))
        body.append(contentsOf: Notice.details(failed))
        if interrupted || pending > 0 { body.append("Files already downloaded were kept.") }
        return Notice.make(headline, body)
    }

    enum UploadStop { case none, cancelled, interrupted }

    /// Says only what happened. Zero counts are left out, and a single
    /// problem is described in the title and one sentence.
    func uploadMessage(directory: String, stop: UploadStop = .none) -> String {
        let folder = Notice.folder(directory)
        let problems = failed + uncertain + conflicts
        let total = uploaded + folders + problems.count + cancelled.count + pending
        let single = problems.count == 1 && total == 1
        var headline: String
        if !uncertain.isEmpty {
            headline = single ? "\(Notice.quoted(uncertain[0].source)) may not have uploaded completely"
                : "Some files may not have uploaded completely"
        }
        else if !failed.isEmpty {
            headline = single ? "\(Notice.quoted(failed[0].source)) couldn't be uploaded"
                : "\(Notice.count(failed.count, "item")) couldn't be uploaded"
        } else if stop == .cancelled || !cancelled.isEmpty || pending > 0 { headline = "Upload stopped" }
        else if !conflicts.isEmpty {
            headline = single ? "\(Notice.quoted(conflicts[0].source)) wasn't uploaded"
                : "\(Notice.count(conflicts.count, "item")) weren't uploaded"
        } else { headline = "Upload finished" }
        var body: [String] = []
        if stop == .interrupted {
            // The lost connection is the headline; what it affected follows.
            body.append("The connection to the device was lost."
                + (single || !uncertain.isEmpty ? " " + headline + "." : ""))
            headline = "Upload interrupted"
        }
        if single {
            body.append(Notice.reason(problems[0]).replacingOccurrences(of: "already there", with: "already in \(folder)"))
        } else {
            body.append(Notice.list([
                uploaded > 0 ? "\(Notice.count(uploaded, "file")) uploaded to \(folder)" : nil,
                folders > 0 ? "\(Notice.count(folders, "folder")) created" : nil,
                conflicts.count > 0 ? "\(conflicts.count) skipped because the name is already in use" : nil,
                failed.count > 0 ? "\(failed.count) failed" : nil,
                uncertain.count > 0 ? "\(uncertain.count) may be incomplete" : nil,
                cancelled.count > 0 ? "\(cancelled.count) cancelled" : nil,
                pending > 0 ? "\(pending) not started" : nil,
                excluded > 0 ? "\(Notice.count(excluded, "Mac system file")) left out" : nil,
            ]))
            body.append(contentsOf: Notice.details(failed + uncertain))
            if !conflicts.isEmpty {
                let names = conflicts.prefix(8).map { ($0.source as NSString).lastPathComponent }
                body.append("Already in \(folder): " + names.joined(separator: ", ")
                    + (conflicts.count > 8 ? " and \(conflicts.count - 8) more." : "."))
            }
        }
        if !uncertain.isEmpty {
            body.append("Check these files on the device. Disconnect and reconnect before uploading again.")
        } else if cancellationNeedsInspection {
            body.append("A partly uploaded file may be left in \(folder). Check it before trying again.")
        } else if stop != .none || pending > 0, uploaded + folders > 0 {
            body.append("Files already uploaded were kept.")
        }
        return Notice.make(headline, body)
    }
}

/// Builds alert text: the first line becomes the alert's title.
enum Notice {
    static func make(_ title: String, _ body: [String]) -> String {
        ([title] + body.filter { !$0.isEmpty }).joined(separator: "\n\n")
    }
    /// The alert title and the remaining text.
    static func split(_ text: String) -> (title: String, body: String) {
        guard let range = text.range(of: "\n\n") else { return (text, "") }
        return (String(text[..<range.lowerBound]), String(text[range.upperBound...]))
    }
    static func count(_ n: Int, _ noun: String) -> String { "\(n) \(noun)\(n == 1 ? "" : "s")" }
    static func quoted(_ path: String) -> String { "“\((path as NSString).lastPathComponent)”" }
    /// "Camera", or "the top folder" for the storage root.
    static func folder(_ path: String) -> String {
        let name = (path as NSString).lastPathComponent
        return path == "/" || name.isEmpty || name == "/" ? "the top folder" : name
    }
    /// "3 uploaded, 1 failed and 2 not started."
    static func list(_ parts: [String?]) -> String {
        let items = parts.compactMap { $0 }
        guard let last = items.last else { return "" }
        let text = items.count == 1 ? last : items.dropLast().joined(separator: ", ") + " and " + last
        return text.prefix(1).uppercased() + text.dropFirst() + "."
    }
    static func reason(_ result: TransferResult) -> String {
        switch result.outcome {
        case .failed(let message), .uploadUncertain(let message),
             .uploadCancelled(let message, _), .uploadConflict(let message):
            return message
        default: return ""
        }
    }
    /// One line per problem, at most eight, with names rather than full paths.
    static func details(_ issues: [TransferResult]) -> [String] {
        guard !issues.isEmpty else { return [] }
        var lines = issues.prefix(8).map { result in
            let reason = Notice.reason(result)
            let name = (result.source as NSString).lastPathComponent
            return reason.isEmpty ? name : "\(name): \(reason)"
        }
        if issues.count > 8 { lines.append("…and \(issues.count - 8) more.") }
        return [lines.joined(separator: "\n")]
    }
}
