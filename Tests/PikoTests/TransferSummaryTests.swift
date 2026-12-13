import Foundation
import Testing
@testable import Piko

@Test func transferSummaryDistinguishesFilesFoldersAndUncertainWrites() {
    let summary = TransferSummary([
        TransferResult(source: "/one", outcome: .uploaded("/Device/one")),
        TransferResult(source: "/folder", outcome: .uploadedDirectory("/Device/folder")),
        TransferResult(source: "/.DS_Store", outcome: .uploadExcluded("Finder metadata")),
        TransferResult(source: "/bad", outcome: .failed("Denied")),
        TransferResult(source: "/unknown", outcome: .uploadUncertain("Disconnected")),
        TransferResult(source: "/cancelled", outcome: .uploadCancelled("Stopped")),
        TransferResult(source: "/exists", outcome: .uploadConflict("A file with this name is already there.")),
        TransferResult(source: "/later", outcome: .notAttempted),
    ])
    let text = summary.uploadMessage(directory: "/Device")
    #expect(Notice.split(text).title == "Some files may not have uploaded completely")
    #expect(text.contains("1 file uploaded to Device, 1 folder created, 1 skipped because the name is already in use, 1 failed, 1 may be incomplete, 1 cancelled, 1 not started and 1 Mac system file left out."))
    #expect(text.contains("Disconnect and reconnect before uploading again."))
    #expect(summary.uploadFailure == .other)
    let cancelled = summary.uploadMessage(directory: "/Device", stop: .cancelled)
    #expect(cancelled.contains("may be incomplete"))
}

@Test func aSingleNameClashIsOneShortSentence() {
    let summary = TransferSummary([TransferResult(source: "/Users/me/AITK4673.JPG",
        outcome: .uploadConflict("A file with this name is already there."))])
    let text = summary.uploadMessage(directory: "/DCIM/Camera")
    #expect(text == "“AITK4673.JPG” wasn't uploaded\n\nA file with this name is already in Camera.")
    #expect(Notice.split(text).title == "“AITK4673.JPG” wasn't uploaded")
    #expect(!text.contains(" 0 "))
    let root = TransferSummary([TransferResult(source: "/a.jpg", outcome: .uploadConflict("A file with this name is already there."))])
    #expect(root.uploadMessage(directory: "/").contains("already in the top folder"))
}

@Test func transferSummaryKeepsIssuePriorityAndLimitsDetails() {
    // Original order intentionally puts a conflict first. Failures must remain
    // visible ahead of conflicts when the report truncates its detail list.
    let results = [TransferResult(source: "/source/existing", outcome: .uploadConflict("Exists"))]
        + (0..<9).map { TransferResult(source: "/source/failure-\($0)", outcome: .failed("Denied")) }
    let summary = TransferSummary(results)
    let upload = summary.uploadMessage(directory: "/Device")
    #expect(Notice.split(upload).title == "9 items couldn't be uploaded")
    #expect(upload.contains("9 failed"))
    #expect(upload.contains("failure-7: Denied"))
    #expect(!upload.contains("failure-8: Denied"))
    #expect(upload.contains("Already in Device: existing."))
    #expect(upload.contains("…and 1 more."))
    #expect(!upload.contains("/source/"))
    let download = summary.downloadMessage(destination: URL(fileURLWithPath: "/output"))
    #expect(download.contains("failure-0: Denied"))
    #expect(Notice.split(download).title == "9 items couldn't be downloaded")
}

@Test func cancelledFinalUploadIsNotLoggedAsSuccessful() {
    let summary = TransferSummary([
        TransferResult(source: "/cancelled", outcome: .uploadCancelled("Cancelled cleanly")),
    ])
    #expect(summary.pending == 0)
    #expect(summary.uploadFailure == .cancelled)
}

@Test func stoppedTransferSummariesPreserveCompletedItems() {
    let target = URL(fileURLWithPath: "/output/one")
    let download = TransferSummary([
        TransferResult(source: "/one", outcome: .downloaded(target)),
        TransferResult(source: "/folder", outcome: .createdDirectory(target)),
        TransferResult(source: "/later", outcome: .notAttempted),
    ])
    #expect(download.downloadFailure == .cancelled)
    let interrupted = download.downloadMessage(destination: URL(fileURLWithPath: "/output"), interrupted: true)
    #expect(Notice.split(interrupted).title == "Download interrupted")
    #expect(interrupted.contains("1 downloaded and 1 not started."))
    #expect(interrupted.contains("Files already downloaded were kept."))
    let upload = TransferSummary([TransferResult(source: "/folder", outcome: .uploadedDirectory("/folder"))])
    let stopped = upload.uploadMessage(directory: "/", stop: .cancelled)
    #expect(Notice.split(stopped).title == "Upload stopped")
    #expect(stopped.contains("Files already uploaded were kept."))
    #expect(upload.uploadFailure == nil)
    #expect(Notice.split(TransferSummary([]).uploadMessage(directory: "/", stop: .cancelled)).title == "Upload stopped")
}

@Test func cancellationSuppressesOnlyCleanOutcomes() {
    let pending = TransferResult(source: "/later", outcome: .notAttempted)
    let clean = TransferSummary([
        TransferResult(source: "/first", outcome: .uploaded("/first")),
        TransferResult(source: "/second", outcome: .uploadCancelled("Removed")), pending,
    ])
    #expect(!clean.requiresAttention(wasCancelled: true))
    #expect(clean.requiresAttention(wasCancelled: false))
    for outcome in [TransferResult.Outcome.failed("Read failed"), .uploadUncertain("Disconnected"),
        .uploadConflict("Exists"), .skipped, .uploadCancelled("Inspect destination", requiresInspection: true)] {
        let partial = TransferSummary([TransferResult(source: "/first", outcome: outcome), pending])
        #expect(partial.requiresAttention(wasCancelled: true))
    }
}
