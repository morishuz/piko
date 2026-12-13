import Foundation

/// Display-only conversion. Keep the original metadata intact for selection
/// validation, transfer verification and Bin recovery records.
@MainActor
final class DeviceDateFormatter {
    private static let timestamp = try! NSRegularExpression(pattern:
        #"^([0-9]{8}T[0-9]{6}|[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})(?:\.[0-9]{1,9})?(Z|[+-][0-9]{2}:?[0-9]{2})?$"#)
    private let parser = DateFormatter()
    private let wallClock = DateFormatter()
    private let zoned = DateFormatter()

    init(locale: Locale = .autoupdatingCurrent, timeZone: TimeZone = .autoupdatingCurrent) {
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.calendar = Calendar(identifier: .gregorian)
        parser.timeZone = TimeZone(secondsFromGMT: 0)
        parser.dateFormat = "yyyyMMdd'T'HHmmss"
        parser.isLenient = false
        for formatter in [wallClock, zoned] {
            formatter.locale = locale
            formatter.dateStyle = .medium
            formatter.timeStyle = .short
        }
        // A camera timestamp without a zone is a wall-clock reading, not UTC.
        // Using the same neutral zone for parsing and display preserves it,
        // including times that fall in a daylight-saving gap on this Mac.
        wallClock.timeZone = TimeZone(secondsFromGMT: 0)
        zoned.timeZone = timeZone
    }

    func string(from raw: String) -> String {
        guard raw.utf8.count <= 64 else { return "—" }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = Self.timestamp.firstMatch(in: text, range: range),
              let baseRange = Range(match.range(at: 1), in: text) else { return "—" }
        let base = text[baseRange].replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: ":", with: "")
        guard !base.hasPrefix("0000"), let date = parser.date(from: base),
              parser.string(from: date) == base else { return "—" }
        guard let zoneRange = Range(match.range(at: 2), in: text) else {
            return wallClock.string(from: date)
        }
        let zone = text[zoneRange]
        var offset = 0
        if zone != "Z" {
            let digits = zone.dropFirst().replacingOccurrences(of: ":", with: "")
            guard let hours = Int(digits.prefix(2)), hours < 24,
                  let minutes = Int(digits.suffix(2)), minutes < 60 else { return "—" }
            offset = (hours * 60 + minutes) * 60 * (zone.first == "-" ? -1 : 1)
        }
        return zoned.string(from: date.addingTimeInterval(TimeInterval(-offset)))
    }
}

/// Parses an MTP timestamp for use as a local file date. A timestamp without a
/// zone is read as this Mac's local time, matching how uploads write it.
enum DeviceDate {
    static func parse(_ raw: String) -> Date? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= 64,
            let match = text.wholeMatch(of:
                /(\d{4})-?(\d{2})-?(\d{2})T(\d{2}):?(\d{2}):?(\d{2})(?:\.\d{1,9})?(?:(Z)|([+-])(\d{2}):?(\d{2}))?/)
        else { return nil }
        let values = match.output
        var parts = DateComponents()
        parts.year = Int(values.1); parts.month = Int(values.2); parts.day = Int(values.3)
        parts.hour = Int(values.4); parts.minute = Int(values.5); parts.second = Int(values.6)
        var calendar = Calendar(identifier: .gregorian)
        if values.7 != nil {
            calendar.timeZone = .gmt
        } else if let sign = values.8, let hours = values.9.flatMap({ Int($0) }),
            let minutes = values.10.flatMap({ Int($0) }) {
            guard hours < 24, minutes < 60, let zone = TimeZone(
                secondsFromGMT: (hours * 60 + minutes) * 60 * (sign == "-" ? -1 : 1)) else { return nil }
            calendar.timeZone = zone
        } else {
            calendar.timeZone = .current
        }
        guard let year = parts.year, year >= 1970, let month = parts.month, (1...12).contains(month),
            let hour = parts.hour, hour < 24, let minute = parts.minute, minute < 60,
            let second = parts.second, second < 60, let date = calendar.date(from: parts),
            calendar.component(.month, from: date) == month,
            calendar.component(.day, from: date) == parts.day else { return nil }
        return date
    }
}
