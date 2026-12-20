import Foundation

/// Byte sizes as Mitten shows them everywhere: "312 bytes", "812 KiB", "4.6 MiB", "38 MiB", "1.2 GiB".
/// Binary units, one decimal below 10 and whole numbers from 10. A value that rounds to 1024 of a unit is
/// shown as 1 of the next unit, so 1,048,575 bytes is "1 MiB", not "1024 KiB".
enum ByteSize {
    private static let units = ["KiB", "MiB", "GiB"]

    /// `compactBytes` writes sizes under 1 KiB as "312 B", for narrow columns.
    static func text(_ bytes: Int64, compactBytes: Bool = false) -> String {
        guard bytes >= 1024 else {
            if compactBytes { return "\(bytes) B" }
            return bytes == 1 ? "1 byte" : "\(bytes) bytes"
        }
        var value = Double(bytes) / 1024
        var unit = 0
        while true {
            let rounded = value < 10 ? (value * 10).rounded() / 10 : value.rounded()
            if rounded >= 1024, unit < units.count - 1 {
                value /= 1024
                unit += 1
                continue
            }
            let text = rounded == rounded.rounded() ? String(Int(rounded)) : String(format: "%.1f", rounded)
            return "\(text) \(units[unit])"
        }
    }

    static func text(_ bytes: Int) -> String {
        text(Int64(bytes))
    }
}
