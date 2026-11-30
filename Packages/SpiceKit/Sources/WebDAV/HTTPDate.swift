import Foundation

/// Localized-locale-independent HTTP date formatting.
///
/// `DateFormatter` carries locale/timezone state (and is not `Sendable`), so the
/// two formats WebDAV needs are assembled from `gmtime_r` with fixed English
/// names instead.
public enum HTTPDate {
    private static let weekdays = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
    private static let months = [
        "Jan", "Feb", "Mar", "Apr", "May", "Jun",
        "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    ]

    /// RFC 1123 / HTTP-date: `Sun, 06 Nov 1994 08:49:37 GMT`.
    public static func rfc1123(_ date: Date) -> String {
        guard let components = utcComponents(date) else { return "Thu, 01 Jan 1970 00:00:00 GMT" }
        return "\(weekdays[components.weekday]), \(pad(components.day, 2)) \(months[components.month]) "
            + "\(pad(components.year, 4)) \(pad(components.hour, 2)):\(pad(components.minute, 2)):"
            + "\(pad(components.second, 2)) GMT"
    }

    /// RFC 3339 / ISO 8601 for `DAV:creationdate`: `2026-11-30T12:34:56Z`.
    public static func rfc3339(_ date: Date) -> String {
        guard let components = utcComponents(date) else { return "1970-01-01T00:00:00Z" }
        return "\(pad(components.year, 4))-\(pad(components.month + 1, 2))-\(pad(components.day, 2))"
            + "T\(pad(components.hour, 2)):\(pad(components.minute, 2)):\(pad(components.second, 2))Z"
    }

    private struct Components {
        var year: Int
        var month: Int  // 0-based
        var day: Int
        var hour: Int
        var minute: Int
        var second: Int
        var weekday: Int  // 0 = Sunday
    }

    private static func utcComponents(_ date: Date) -> Components? {
        // Dates before the epoch are supported by gmtime_r on Darwin; clamp the
        // conversion to a finite range so a corrupt filesystem timestamp cannot
        // trap the Int conversion.
        let seconds = date.timeIntervalSince1970
        guard seconds.isFinite, seconds >= -62_167_219_200, seconds <= 253_402_300_799 else {
            return nil
        }
        var raw = time_t(seconds.rounded(.down))
        var tm = tm()
        guard gmtime_r(&raw, &tm) != nil else { return nil }
        return Components(
            year: Int(tm.tm_year) + 1900,
            month: Int(tm.tm_mon),
            day: Int(tm.tm_mday),
            hour: Int(tm.tm_hour),
            minute: Int(tm.tm_min),
            second: Int(tm.tm_sec),
            weekday: Int(tm.tm_wday)
        )
    }

    private static func pad(_ value: Int, _ width: Int) -> String {
        var text = String(value)
        if text.count < width {
            text = String(repeating: "0", count: width - text.count) + text
        }
        return text
    }
}
