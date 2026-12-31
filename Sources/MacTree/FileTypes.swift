import Foundation
import AppKit
import UniformTypeIdentifiers

/// Thread-safe interning table for file extensions (lower-cased, with leading dot; "" = no extension).
final class ExtensionTable {
    private let lock = UnfairLock()
    private var map: [String: Int32] = [:]
    private var _names: [String] = []

    init() {
        _ = index(for: "")   // index 0 is always "(No Extension)"
    }

    /// Interns `ext` and returns its index. Safe to call from many scanner workers at once.
    func index(for ext: String) -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        if let i = map[ext] { return i }
        let i = Int32(_names.count)
        _names.append(ext)
        map[ext] = i
        return i
    }

    /// Snapshot of all interned names (index = position).
    var names: [String] { lock.withLock { _names } }

    func name(_ i: Int32) -> String {
        lock.lock()
        defer { lock.unlock() }
        guard i >= 0 && Int(i) < _names.count else { return "" }
        return _names[Int(i)]
    }

    var count: Int { lock.withLock { _names.count } }
}

/// Aggregated statistics for one extension (File Types view).
struct FileTypeStat {
    let extIndex: Int32
    let ext: String            // ".jpg" or "" for no extension
    var size: Int64 = 0
    var allocated: Int64 = 0
    var files: Int = 0
    /// Percent of total allocated size
    var percent: Double = 0
    /// Rank by allocated size (0 = largest) — drives the treemap colour
    var rank: Int = 0
    var description: String = ""

    var displayExtension: String { ext }
    var displayType: String { ext.isEmpty ? "(No Extension)" : description }
}

/// Treemap colour palette. The N largest extensions (by allocated size) get one of these colours in order,
/// every other extension is drawn grey — matching WizTree's default colour assignment.
enum TreemapPalette {
    struct RGB { let r: UInt8; let g: UInt8; let b: UInt8
        var nsColor: NSColor { NSColor(srgbRed: CGFloat(r)/255, green: CGFloat(g)/255, blue: CGFloat(b)/255, alpha: 1) }
        var packed: UInt32 { (UInt32(r) << 16) | (UInt32(g) << 8) | UInt32(b) }
    }

    /// Distinct treemap colours assigned to the largest extensions by allocated size.
    static let colors: [RGB] = [
        RGB(r: 0xE8, g: 0x7A, b: 0x1A),   // 0 orange
        RGB(r: 0xDC, g: 0xD2, b: 0x1E),   // 1 yellow
        RGB(r: 0x30, g: 0xA8, b: 0x30),   // 2 green
        RGB(r: 0x96, g: 0x3C, b: 0xE6),   // 3 purple
        RGB(r: 0xCC, g: 0x2E, b: 0x7A),   // 4 magenta / pink
        RGB(r: 0x1E, g: 0x90, b: 0xF0),   // 5 blue
        RGB(r: 0x6E, g: 0x6E, b: 0xF0),   // 6 violet
        RGB(r: 0xD8, g: 0x28, b: 0x28),   // 7 red
        RGB(r: 0x28, g: 0xB8, b: 0xB8),   // 8 cyan / teal
        RGB(r: 0x9C, g: 0xC8, b: 0x28),   // 9 lime
        RGB(r: 0xB0, g: 0x70, b: 0x30),   // 10 brown
        RGB(r: 0xE0, g: 0x50, b: 0xB0),   // 11 pink
        RGB(r: 0x40, g: 0x80, b: 0x60),   // 12 dark green
        RGB(r: 0x80, g: 0x50, b: 0xE0),   // 13 indigo
        RGB(r: 0xE0, g: 0xA0, b: 0x30),   // 14 amber
        RGB(r: 0x30, g: 0xC0, b: 0x80),   // 15 mint
    ]
    static let gray = RGB(r: 0x80, g: 0x80, b: 0x80)
    static let freeSpace = RGB(r: 0x3A, g: 0x3A, b: 0x3A)
    static let folderFrame = RGB(r: 0x50, g: 0x50, b: 0x50)

    static func color(forRank rank: Int) -> RGB {
        rank >= 0 && rank < colors.count ? colors[rank] : gray
    }
}

enum FileTypeStats {
    /// Human readable description of an extension, e.g. "JPEG image", falling back to "RPF File".
    static func typeDescription(forExtension ext: String) -> String {
        if ext.isEmpty { return "(No Extension)" }
        let bare = String(ext.dropFirst())
        if bare.isEmpty { return "File" }
        if let ut = UTType(filenameExtension: bare), let d = ut.localizedDescription, !d.isEmpty, ut != .data, ut != .item {
            return d.prefix(1).uppercased() + d.dropFirst()
        }
        return "\(bare.uppercased()) File"
    }

    /// Builds the per-extension statistics for a scanned tree, sorted by allocated size descending.
    static func compute(root: FSNode, table: ExtensionTable) -> [FileTypeStat] {
        let n = table.count
        var size = [Int64](repeating: 0, count: n)
        var alloc = [Int64](repeating: 0, count: n)
        var files = [Int](repeating: 0, count: n)
        root.forEachNode { node in
            if node.kind == .directory || node.isSynthetic { return }
            let i = Int(node.extIndex)
            guard i >= 0 && i < n else { return }
            size[i] &+= node.size
            alloc[i] &+= node.allocated
            files[i] += 1
        }
        let total = max(1, root.allocated)
        var stats: [FileTypeStat] = []
        stats.reserveCapacity(n)
        for i in 0..<n where files[i] > 0 {
            var s = FileTypeStat(extIndex: Int32(i), ext: table.name(Int32(i)))
            s.size = size[i]; s.allocated = alloc[i]; s.files = files[i]
            s.percent = Double(alloc[i]) / Double(total) * 100
            stats.append(s)
        }
        stats.sort { a, b in
            if a.allocated != b.allocated { return a.allocated > b.allocated }
            if a.size != b.size { return a.size > b.size }
            return a.ext < b.ext
        }
        for i in stats.indices {
            stats[i].rank = i
            stats[i].description = typeDescription(forExtension: stats[i].ext)
        }
        return stats
    }

    /// Colour lookup indexed by extension index (packed 0xRRGGBB).
    static func colorTable(stats: [FileTypeStat], table: ExtensionTable) -> [UInt32] {
        var colors = [UInt32](repeating: TreemapPalette.gray.packed, count: table.count)
        for s in stats where Int(s.extIndex) < colors.count {
            colors[Int(s.extIndex)] = TreemapPalette.color(forRank: s.rank).packed
        }
        return colors
    }
}

/// Icon cache (NSWorkspace icons by extension / special kinds), 16 pt.
enum IconCache {
    private static var byExt: [String: NSImage] = [:]
    static let folder: NSImage = {
        let img = NSWorkspace.shared.icon(for: .folder)
        img.size = NSSize(width: 16, height: 16)
        return img
    }()
    static let drive: NSImage = {
        let img = NSImage(named: NSImage.computerName) ?? NSWorkspace.shared.icon(for: .volume)
        img.size = NSSize(width: 16, height: 16)
        return img
    }()
    static let volume: NSImage = {
        let img = NSWorkspace.shared.icon(for: .volume)
        img.size = NSSize(width: 16, height: 16)
        return img
    }()
    static let genericFile: NSImage = {
        let img = NSWorkspace.shared.icon(for: .data)
        img.size = NSSize(width: 16, height: 16)
        return img
    }()

    static func icon(forExtension ext: String) -> NSImage {
        if ext.isEmpty { return genericFile }
        if let i = byExt[ext] { return i }
        let bare = String(ext.dropFirst())
        let img: NSImage
        if let ut = UTType(filenameExtension: bare) {
            img = NSWorkspace.shared.icon(for: ut)
        } else {
            img = genericFile
        }
        img.size = NSSize(width: 16, height: 16)
        byExt[ext] = img
        return img
    }

    static func icon(for node: FSNode) -> NSImage {
        switch node.kind {
        case .directory:
            if node.isRoot { return volume }
            if node.flags.contains(.package) {
                let i = NSWorkspace.shared.icon(forFile: node.path); i.size = NSSize(width: 16, height: 16); return i
            }
            return folder
        case .fileGroup: return folder
        case .freeSpace: return drive
        default: return icon(forExtension: node.fileExtension)
        }
    }
}
