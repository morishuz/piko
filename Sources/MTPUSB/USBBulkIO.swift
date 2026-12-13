import Foundation
import MTPWire

public enum USBError: LocalizedError, Equatable, DiagnosticError {
    case noCandidate
    case ambiguousCandidates([String])
    case targetNotFound
    case status(Int32, transferred: Int)
    case invalidTransfer, shortWrite, closed, busy
    public var diagnosticFailure: DiagnosticFailure {
        switch self {
        case .noCandidate: .noCandidate
        case .ambiguousCandidates: .ambiguousCandidates
        case .targetNotFound: .targetNotFound
        case .status: .usbStatus
        case .invalidTransfer: .invalidTransfer
        case .shortWrite: .shortWrite
        case .closed: .disconnected
        case .busy: .busy
        }
    }
    public var errorDescription: String? {
        switch self {
        case .noCandidate:
            return
                "Piko can't find the device's file transfer connection. Unlock it and choose File Transfer."
        case .ambiguousCandidates(let candidates):
            return
                "More than one device matches. Disconnect the others and try again. (\(candidates.joined(separator: ", ")))"
        case .targetNotFound:
            return
                "The device is no longer available. Reconnect it and try again."
        case .status(let code, _):
            let reason: String
            switch code {
            case -3: reason = "Another app is using the device. Quit Photos and Image Capture, then reconnect it."
            case -4: reason = "The device was disconnected. Reconnect it and try again."
            case -6: reason = "Another app is using the device. Quit other photo or file transfer apps, then reconnect it."
            case -7: reason = "The device stopped responding. Unplug it and plug it back in, then try again."
            default: reason = "The USB connection failed. Unplug the device and plug it back in, then try again."
            }
            return "\(reason) (USB error \(code))"
        case .invalidTransfer: return "The USB connection returned unexpected data. Reconnect and try again."
        case .shortWrite: return "The USB connection was interrupted. Reconnect and try again."
        case .closed: return "The USB connection is closed. Reconnect and try again."
        case .busy: return "The USB connection is busy. Try again in a moment."
        }
    }
}

struct USBTransfer: Sendable {
    let status: Int32
    let transferred: Int
    let data: Data
}

/// Injectable USB packet I/O; error cleanup only closes the selected interface.
protocol USBBulkIO: Sendable {
    var inputPacketSize: Int { get }
    var outputPacketSize: Int { get }
    var transferTimeoutMilliseconds: UInt64 { get }
    func receive(length: Int) async -> USBTransfer
    func send(_ data: Data) async -> USBTransfer
    func close() async
}

extension USBBulkIO {
    var transferTimeoutMilliseconds: UInt64 { 0 }
}

/// Optional, interface-scoped MTP control channel for cancellation and responder
/// recovery. It never resets the USB device or a neighbouring interface.
protocol USBMTPControlIO: USBBulkIO {
    func mtpControl(request: UInt8, data: Data, inputLength: Int) async -> USBTransfer
    func receiveForCancellation(length: Int) async -> USBTransfer
}
