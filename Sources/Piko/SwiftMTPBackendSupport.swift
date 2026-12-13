import Foundation
import MTPUSB
import MTPWire

enum SwiftBackendError: LocalizedError, Equatable {
    case missingOperations([UInt16])
    case invalidMetadata, staleSelection, unsupportedSize
    case unusableItems(String)

    var errorDescription: String? {
        switch self {
        case .missingOperations(let codes):
            "This device doesn't support the features Piko needs to read it. (Missing: "
                + codes.map { String(format: "0x%04X", $0) }.joined(separator: ", ") + ")"
        case .invalidMetadata:
            "The device sent confusing information about its files. Disconnect and reconnect it, then try again."
        case .staleSelection:
            "This item has changed since it was listed. Refresh and select it again."
        case .unsupportedSize:
            "This device can't transfer files larger than 4 GB."
        case .unusableItems(let path):
            "“\(Notice.folder(path))” contains items with invalid or duplicate names. Rename them on the device, then try again."
        }
    }
}

struct MTPConnectionOutOfSync: LocalizedError, DiagnosticError {
    let underlying: any Error
    var errorDescription: String? {
        "The device is still busy with an earlier transfer. Unplug the USB cable and plug it back in, unlock the device and choose File Transfer, then click Connect."
    }
    var diagnosticFailure: DiagnosticFailure { .classify(underlying) }
}

/// Some Android devices acknowledge OpenSession before publishing their
/// storage. Retrying only a fully successful, empty GetStorageIDs response is
/// read-only and cannot replay a partial USB/MTP transaction.
struct StorageReadinessPolicy: Sendable {
    let retryDelays: [Duration]
    let wait: @Sendable (Duration) async throws -> Void

    static let standard = StorageReadinessPolicy(
        retryDelays: [
            .zero, .milliseconds(150), .milliseconds(350), .milliseconds(750),
            .milliseconds(1_500),
        ],
        wait: { try await Task.sleep(for: $0) })
}

/// Connection setup may race a device still releasing its USB interface.
/// Retry only transient setup failures, including when restoring a session;
/// the interrupted file operation is never replayed.
struct ConnectionRecoveryPolicy: Sendable {
    let replacementSettleDelay: Duration
    let retryDelays: [Duration]
    let wait: @Sendable (Duration) async throws -> Void

    init(
        replacementSettleDelay: Duration = .zero, retryDelays: [Duration],
        wait: @escaping @Sendable (Duration) async throws -> Void
    ) {
        self.replacementSettleDelay = replacementSettleDelay
        self.retryDelays = retryDelays
        self.wait = wait
    }

    static let standard = ConnectionRecoveryPolicy(
        replacementSettleDelay: .milliseconds(750),
        retryDelays: [
            .milliseconds(500), .milliseconds(1_500), .milliseconds(3_000),
        ],
        wait: { try await Task.sleep(for: $0) })
}
