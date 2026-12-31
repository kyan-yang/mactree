import Foundation

/// Number / size / date formatting matching WizTree's display conventions.
///   sizes   : binary units (1024) labelled Bytes/KB/MB/GB/TB, `decimalPlaces` decimals ("718.5 GB", "490.2 KB", "125 Bytes", "0")
///   counts  : thousands separators ("433,163")
///   percent : "32.9 %" in grids, "(75.4%)" in the header
///   dates   : "5/03/2024 1:47:20 am" — the user's locale date order, 4-digit year, seconds, no comma
enum Format {
    static var decimalPlaces: Int = 1 {
        didSet {
            decimalPlaces = max(0, min(3, decimalPlaces))
            sizeFormatter = makeSizeFormatter(decimals: decimalPlaces)
        }
    }

    private static let countFormatter: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.maximumFractionDigits = 0
        f.usesGroupingSeparator = true
        f.groupingSeparator = ","
        return f
    }()

    private static var sizeFormatter: NumberFormatter = makeSizeFormatter(decimals: 1)

    private static func makeSizeFormatter(decimals: Int) -> NumberFormatter {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.minimumFractionDigits = decimals
        f.maximumFractionDigits = decimals
        f.usesGroupingSeparator = true
        f.groupingSeparator = ","
        f.decimalSeparator = "."
        f.roundingMode = .halfUp
        return f
    }

    /// Date formatter: the locale's short date order (d/M/y for most of the world, M/d/y for the US),
    /// always a 4-digit year, time with seconds, lower-case am/pm like WizTree, no comma in between.
    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale.current
        var date = DateFormatter.dateFormat(fromTemplate: "yMd", options: 0, locale: Locale.current) ?? "d/MM/y"
        // force 4-digit year and numeric month; keep the locale's order and separators
        date = date.replacingOccurrences(of: "yyyy", with: "y").replacingOccurrences(of: "yy", with: "y").replacingOccurrences(of: "y", with: "yyyy")
        date = date.replacingOccurrences(of: "MMMM", with: "MM").replacingOccurrences(of: "MMM", with: "MM")
        // WizTree (Windows) shows the day without and the month with a leading zero in d/M/y locales
        if date.hasPrefix("d") { date = date.replacingOccurrences(of: "dd", with: "d").replacingOccurrences(of: "MM", with: "M").replacingOccurrences(of: "M", with: "MM") }
        var time = DateFormatter.dateFormat(fromTemplate: "jmmss", options: 0, locale: Locale.current) ?? "h:mm:ss a"
        time = time.replacingOccurrences(of: "hh", with: "h").replacingOccurrences(of: "HH", with: "H").replacingOccurrences(of: "KK", with: "K").replacingOccurrences(of: "kk", with: "k")
        f.dateFormat = date + " " + time
        f.amSymbol = "am"
        f.pmSymbol = "pm"
        return f
    }()

    static let units = ["Bytes", "KB", "MB", "GB", "TB", "PB"]

    /// "718.5 GB", "125 Bytes", "0"
    static func size(_ bytes: Int64) -> String {
        if bytes == 0 { return "0" }
        if bytes < 1024 { return "\(bytes) Bytes" }
        var value = Double(bytes)
        var unit = 0
        while value >= 1024 && unit < units.count - 1 {
            value /= 1024
            unit += 1
        }
        let s = sizeFormatter.string(from: NSNumber(value: value)) ?? String(format: "%.\(decimalPlaces)f", value)
        return "\(s) \(units[unit])"
    }

    /// Size using a fixed number of decimals regardless of the option (used in the header).
    static func size(_ bytes: Int64, decimals: Int) -> String {
        if bytes < 1024 { return size(bytes) }
        var value = Double(bytes)
        var unit = 0
        while value >= 1024 && unit < units.count - 1 { value /= 1024; unit += 1 }
        let f = makeSizeFormatter(decimals: max(0, min(3, decimals)))
        return "\(f.string(from: NSNumber(value: value)) ?? String(format: "%.\(decimals)f", value)) \(units[unit])"
    }

    /// "433,163"
    static func count(_ n: Int) -> String {
        countFormatter.string(from: NSNumber(value: n)) ?? "\(n)"
    }
    static func count(_ n: Int32) -> String { count(Int(n)) }
    static func count(_ n: Int64) -> String { count(Int(n)) }

    /// "32.9 %" (always at least one decimal so the grid columns line up like WizTree's)
    static func percent(_ p: Double) -> String {
        let v = p.isFinite ? max(0, p) : 0
        return String(format: "%.\(max(1, decimalPlaces))f %%", v)
    }

    /// "(75.4%)"
    static func percentParen(_ p: Double) -> String {
        let v = p.isFinite ? max(0, p) : 0
        return String(format: "(%.1f%%)", v)
    }

    /// "5/03/2024 1:47:20 am"
    static func date(_ unixTime: Int64) -> String {
        if unixTime <= 0 { return "" }
        return dateFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(unixTime)))
    }

    static func date(_ date: Date?) -> String {
        guard let d = date else { return "" }
        return dateFormatter.string(from: d)
    }

    /// "3.17 seconds"
    static func seconds(_ t: TimeInterval) -> String {
        String(format: "%.2f seconds", t)
    }
}
