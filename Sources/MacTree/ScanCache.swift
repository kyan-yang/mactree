import Foundation
import CoreServices
import Compression

/// Persists a scanned tree so that the next launch can load it in seconds and only re-read the folders that
/// changed meanwhile (replayed from the FSEvents journal) instead of walking the whole disk again.
///
/// File layout (little endian, one file per scan root in ~/Library/Caches/com.kyanyang.mactree):
///
///     magic "MTSC", version u32
///     header block: root path, FSEvents device UUID, last event id, save date, counts, extension table,
///                   hard-link table (device, file id, node index)
///     chunks: the node stream (pre-order DFS) cut into 32 MB pieces, each LZ4-compressed
///     chunk table (raw size, compressed size, offset) + trailer (table offset u64, magic)
///
/// Per node: kind u8, flags u16, extIndex i32, size i64, allocated i64, modified i64,
/// directories add fileCount i32, folderCount i32, childCount u32; then name length u16 + UTF-8 bytes.
/// Aggregates are stored, so a loaded tree is ready to use without `aggregate()`.
enum ScanCache {
    static let magic: UInt32 = 0x4353544D   // "MTSC"
    static let version: UInt32 = 1
    static let chunkRawSize = 32 << 20

    struct Header {
        var rootPath: String
        var deviceUUID: String
        var eventId: UInt64
        var savedAt: Double
        var nodeCount: UInt64
        var isVolumeScan: Bool
        var errorCount: UInt32
        var extensions: [String]
        var hardLinks: [(dev: UInt32, fileID: UInt64, nodeIndex: UInt64)]
    }

    enum CacheError: Error, LocalizedError {
        case cancelled, corrupt(String), io(String), mismatch(String)
        var errorDescription: String? {
            switch self {
            case .cancelled: return "cancelled"
            case .corrupt(let s): return "corrupt cache: \(s)"
            case .io(let s): return "cache I/O error: \(s)"
            case .mismatch(let s): return "cache does not apply: \(s)"
            }
        }
    }

    // MARK: - Location

    static var directory: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.kyanyang.mactree", isDirectory: true)
    }

    /// Deterministic 64-bit FNV-1a hash (unlike Swift's `String.hashValue`, stable across process launches).
    private static func fnv1a64(_ s: String) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for b in s.utf8 {
            h ^= UInt64(b)
            h = h &* 0x100000001b3
        }
        return String(format: "%016llx", h)
    }

    /// Cache file for a scan root ("/" → root.mtscan, others → readable ASCII prefix + deterministic 64-bit hash).
    static func url(forRoot rootPath: String) -> URL {
        let normalized = DiskScanner.normalizePath(rootPath)
        if normalized == "/" { return directory.appendingPathComponent("root.mtscan") }
        var prefix = ""
        prefix.reserveCapacity(64)
        for b in normalized.dropFirst().utf8 {
            let mapped: UInt8
            if (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b == 46 || b == 95 {
                mapped = b
            } else {
                mapped = 45 // '-'
            }
            if prefix.utf8.count >= 64 { break }
            prefix.append(Character(UnicodeScalar(mapped)))
        }
        let stem = prefix.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let head = stem.isEmpty ? "scan" : stem
        return directory.appendingPathComponent("\(head)-\(fnv1a64(normalized)).mtscan")
    }

    /// The FSEvents journal UUID of the volume containing `path` (changes when the journal is reset or the
    /// volume replaced → cached event ids mean nothing any more).
    static func deviceUUID(forPath path: String) -> String {
        var st = stat()
        guard stat(path, &st) == 0, let u = FSEventsCopyUUIDForDevice(st.st_dev) else { return "" }
        return CFUUIDCreateString(nil, u) as String
    }

    static func remove(forRoot rootPath: String) {
        try? FileManager.default.removeItem(at: url(forRoot: rootPath))
    }

    // MARK: - Byte helpers

    private struct Writer {
        var data = Data()
        init(capacity: Int = 0) { data.reserveCapacity(capacity) }
        mutating func u8(_ v: UInt8) { data.append(v) }
        mutating func u16(_ v: UInt16) { var x = v.littleEndian; withUnsafeBytes(of: &x) { data.append(contentsOf: $0) } }
        mutating func u32(_ v: UInt32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { data.append(contentsOf: $0) } }
        mutating func u64(_ v: UInt64) { var x = v.littleEndian; withUnsafeBytes(of: &x) { data.append(contentsOf: $0) } }
        mutating func i32(_ v: Int32) { u32(UInt32(bitPattern: v)) }
        mutating func i64(_ v: Int64) { u64(UInt64(bitPattern: v)) }
        mutating func f64(_ v: Double) { u64(v.bitPattern) }
        mutating func string(_ s: String) { let b = Array(s.utf8); u16(UInt16(min(b.count, 65535))); data.append(contentsOf: b.prefix(65535)) }
    }

    private struct Reader {
        let base: UnsafeRawPointer
        let count: Int
        var pos = 0
        init(_ base: UnsafeRawPointer, count: Int) { self.base = base; self.count = count }
        var remaining: Int { count - pos }
        mutating func need(_ n: Int) throws { if pos + n > count { throw CacheError.corrupt("truncated") } }
        mutating func u8() throws -> UInt8 { try need(1); let v = base.load(fromByteOffset: pos, as: UInt8.self); pos += 1; return v }
        mutating func u16() throws -> UInt16 { try need(2); let v = base.loadUnaligned(fromByteOffset: pos, as: UInt16.self); pos += 2; return UInt16(littleEndian: v) }
        mutating func u32() throws -> UInt32 { try need(4); let v = base.loadUnaligned(fromByteOffset: pos, as: UInt32.self); pos += 4; return UInt32(littleEndian: v) }
        mutating func u64() throws -> UInt64 { try need(8); let v = base.loadUnaligned(fromByteOffset: pos, as: UInt64.self); pos += 8; return UInt64(littleEndian: v) }
        mutating func i32() throws -> Int32 { Int32(bitPattern: try u32()) }
        mutating func i64() throws -> Int64 { Int64(bitPattern: try u64()) }
        mutating func f64() throws -> Double { Double(bitPattern: try u64()) }
        mutating func bytes(_ n: Int) throws -> UnsafePointer<UInt8> { try need(n); let p = (base + pos).assumingMemoryBound(to: UInt8.self); pos += n; return p }
        mutating func string() throws -> String { let n = Int(try u16()); let p = try bytes(n); return String(decoding: UnsafeBufferPointer(start: p, count: n), as: UTF8.self) }
    }

    // MARK: - Writing

    /// Cancellable background writer. `cancel()` returns once the writer no longer touches the tree, so callers
    /// may mutate the tree right after it.
    final class WriteJob {
        private let lock = UnfairLock()
        private var cancelled = false
        private var finished = false
        private let done = DispatchSemaphore(value: 0)
        fileprivate var isCancelled: Bool { lock.withLock { cancelled } }

        /// Asks the writer to stop and waits until it has (a few milliseconds at most).
        func cancel() {
            let wasFinished = lock.withLock { () -> Bool in cancelled = true; return finished }
            if !wasFinished { done.wait(); lock.withLock { finished = true } }
        }
        fileprivate func markFinished() { lock.withLock { finished = true }; done.signal() }
        /// Waits for the job to end (tests).
        func wait() { let f = lock.withLock { finished }; if !f { done.wait(); lock.withLock { finished = true } } }
    }

    /// Writes `result` to its cache file on a background thread. The tree must not change until the job
    /// finished or was cancelled.
    @discardableResult
    static func save(_ result: ScanResult, eventId: UInt64, completion: ((Result<Int, Error>) -> Void)? = nil) -> WriteJob {
        let job = WriteJob()
        let thread = Thread {
            let r = Result { try write(result, eventId: eventId, job: job) }
            job.markFinished()
            if let c = completion { DispatchQueue.main.async { c(r) } }
        }
        thread.name = "MacTree.CacheWrite"
        thread.qualityOfService = .utility
        thread.stackSize = 4 << 20
        thread.start()
        return job
    }

    /// Synchronous write; returns the file size. Throws `CacheError.cancelled` when the job was cancelled.
    static func write(_ result: ScanResult, eventId: UInt64, job: WriteJob? = nil) throws -> Int {
        let dest = url(forRoot: result.rootPath)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let tmp = dest.appendingPathExtension("tmp\(getpid())")
        guard let file = FileHandle(forWritingAtPath: tmp.path) ?? {
            FileManager.default.createFile(atPath: tmp.path, contents: nil, attributes: [.posixPermissions: 0o600]); return FileHandle(forWritingAtPath: tmp.path) }() else {
            throw CacheError.io("cannot create \(tmp.path)")
        }
        var ok = false
        defer { try? file.close(); if !ok { try? FileManager.default.removeItem(at: tmp) } }

        // Which nodes count a hard link (for the hard-link table).
        var countedLinks: [ObjectIdentifier: HardLinkKey] = [:]
        if let state = result.state { for (k, v) in state.hardLinks { countedLinks[v] = k } }
        var linkRows: [(UInt32, UInt64, UInt64)] = []

        // Node stream in 32 MB chunks, each compressed with LZ4.
        var chunks: [(raw: UInt32, comp: UInt32, offset: UInt64)] = []
        var offset: UInt64 = 0
        var w = Writer(capacity: chunkRawSize + 1024)
        let scratchSize = compression_encode_scratch_buffer_size(COMPRESSION_LZ4)
        let scratch = UnsafeMutableRawPointer.allocate(byteCount: max(scratchSize, 1), alignment: 16)
        let compBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkRawSize + chunkRawSize / 16 + 4096)
        defer { scratch.deallocate(); compBuf.deallocate() }
        func flush() throws {
            if w.data.isEmpty { return }
            let raw = w.data
            let n = raw.withUnsafeBytes { src -> Int in
                compression_encode_buffer(compBuf, chunkRawSize + chunkRawSize / 16 + 4096, src.baseAddress!.assumingMemoryBound(to: UInt8.self), src.count, scratch, COMPRESSION_LZ4)
            }
            guard n > 0 else { throw CacheError.io("compression failed") }
            file.write(Data(bytesNoCopy: compBuf, count: n, deallocator: .none))
            chunks.append((UInt32(raw.count), UInt32(n), offset))
            offset += UInt64(n)
            w = Writer(capacity: chunkRawSize + 1024)
        }

        // Placeholder for the header: it needs the node count, so it is written at the end into a separate
        // block that the trailer points to.
        var nodeCount: UInt64 = 0
        var stack: [FSNode] = [result.root]
        while let n = stack.popLast() {
            if nodeCount & 0xFFFF == 0, let j = job, j.isCancelled { throw CacheError.cancelled }
            if let key = countedLinks[ObjectIdentifier(n)] { linkRows.append((key.dev, key.fileID, nodeCount)) }
            w.u8(n.kind.rawValue)
            w.u16(n.flags.rawValue & ~(NodeFlags.filterMatch.rawValue | NodeFlags.filterSubtreeMatch.rawValue))
            w.i32(n.extIndex)
            w.i64(n.size); w.i64(n.allocated); w.i64(n.modified)
            if n.kind == .directory {
                w.i32(n.fileCount); w.i32(n.folderCount); w.u32(UInt32(n.children.count))
                // pre-order: children follow their parent in array order
                for c in n.children.reversed() { stack.append(c) }
            }
            let name = n.nameBytes
            w.u16(UInt16(min(name.count, 65535)))
            w.data.append(name.baseAddress!, count: min(name.count, 65535))
            nodeCount += 1
            if w.data.count >= chunkRawSize { try flush() }
        }
        try flush()

        // Header block.
        var h = Writer(capacity: 4096 + result.extensions.count * 16 + linkRows.count * 20)
        h.string(result.rootPath)
        h.string(deviceUUID(forPath: result.rootPath))
        h.u64(eventId)
        h.f64(Date().timeIntervalSince1970)
        h.u64(nodeCount)
        h.u8(result.isVolumeScan ? 1 : 0)
        h.u32(UInt32(min(result.errorCount, Int(UInt32.max))))
        let names = result.extensions.names
        h.u32(UInt32(names.count))
        for e in names { h.string(e) }
        h.u32(UInt32(linkRows.count))
        for r in linkRows { h.u32(r.0); h.u64(r.1); h.u64(r.2) }
        let headerOffset = offset
        file.write(h.data)
        offset += UInt64(h.data.count)

        // Chunk table + trailer.
        var t = Writer(capacity: chunks.count * 16 + 64)
        t.u32(UInt32(chunks.count))
        for c in chunks { t.u32(c.raw); t.u32(c.comp); t.u64(c.offset) }
        let tableOffset = offset
        file.write(t.data)
        var tr = Writer(capacity: 32)
        tr.u64(headerOffset); tr.u64(UInt64(h.data.count)); tr.u64(tableOffset); tr.u32(version); tr.u32(magic)
        file.write(tr.data)
        try file.close()
        _ = try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: tmp, to: dest)
        ok = true
        let size = (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? Int) ?? 0
        return size
    }

    // MARK: - Reading

    /// Reads only the header of the cache file for `rootPath` (nil when there is none or it is unusable).
    static func peek(rootPath: String) -> Header? {
        let u = url(forRoot: rootPath)
        guard let data = try? Data(contentsOf: u, options: .alwaysMapped) else { return nil }
        return try? data.withUnsafeBytes { raw -> Header in
            guard let base = raw.baseAddress else { throw CacheError.corrupt("empty") }
            return try readHeader(base, count: raw.count).header
        }
    }

    private static func readHeader(_ base: UnsafeRawPointer, count: Int) throws -> (header: Header, chunks: [(raw: Int, comp: Int, offset: Int)]) {
        guard count >= 32 else { throw CacheError.corrupt("too small") }
        var tr = Reader(base + count - 32, count: 32)
        let headerOffset = Int(try tr.u64()), headerSize = Int(try tr.u64()), tableOffset = Int(try tr.u64())
        let ver = try tr.u32(), mg = try tr.u32()
        guard mg == magic else { throw CacheError.corrupt("bad magic") }
        guard ver == version else { throw CacheError.mismatch("cache version \(ver)") }
        guard headerOffset >= 0, headerSize > 0, headerOffset + headerSize <= count, tableOffset >= headerOffset + headerSize, tableOffset <= count - 32 else {
            throw CacheError.corrupt("bad offsets")
        }
        var h = Reader(base + headerOffset, count: headerSize)
        var header = Header(rootPath: try h.string(), deviceUUID: try h.string(), eventId: try h.u64(), savedAt: try h.f64(),
                            nodeCount: try h.u64(), isVolumeScan: try h.u8() != 0, errorCount: try h.u32(), extensions: [], hardLinks: [])
        let extCount = Int(try h.u32())
        guard extCount <= 10_000_000 else { throw CacheError.corrupt("extension count") }
        header.extensions.reserveCapacity(extCount)
        for _ in 0..<extCount { header.extensions.append(try h.string()) }
        let linkCount = Int(try h.u32())
        guard linkCount <= 100_000_000 else { throw CacheError.corrupt("link count") }
        header.hardLinks.reserveCapacity(linkCount)
        for _ in 0..<linkCount { header.hardLinks.append((try h.u32(), try h.u64(), try h.u64())) }
        var t = Reader(base + tableOffset, count: count - 32 - tableOffset)
        let chunkCount = Int(try t.u32())
        guard chunkCount <= 1_000_000 else { throw CacheError.corrupt("chunk count") }
        var chunks: [(raw: Int, comp: Int, offset: Int)] = []
        for _ in 0..<chunkCount {
            let raw = Int(try t.u32()), comp = Int(try t.u32()), off = Int(try t.u64())
            guard raw <= chunkRawSize * 2, off >= 0, off + comp <= headerOffset else { throw CacheError.corrupt("chunk bounds") }
            chunks.append((raw, comp, off))
        }
        return (header, chunks)
    }

    /// Loads the cached tree for `rootPath`. `progress` receives the number of nodes read so far.
    /// The returned result's `volume` is refreshed, its `state` is rebuilt for the current mounts.
    static func load(rootPath: String, progress: ((UInt64, UInt64) -> Void)? = nil, isCancelled: (() -> Bool)? = nil) throws -> (ScanResult, Header) {
        let u = url(forRoot: rootPath)
        let data = try Data(contentsOf: u, options: .alwaysMapped)
        return try data.withUnsafeBytes { raw -> (ScanResult, Header) in
            guard let base = raw.baseAddress else { throw CacheError.corrupt("empty") }
            let (header, chunks) = try readHeader(base, count: raw.count)
            guard header.rootPath == DiskScanner.normalizePath(rootPath) else { throw CacheError.mismatch("different root") }

            let extensions = ExtensionTable()
            for e in header.extensions { _ = extensions.index(for: e) }
            let arena = NameArena()

            // Decompress chunk i+1 on a helper thread while chunk i is parsed.
            final class Slot { var buf: UnsafeMutablePointer<UInt8>; var size = 0; var error: Error? = nil
                init(_ n: Int) { buf = .allocate(capacity: n) } ; deinit { buf.deallocate() } }
            let slots = [Slot(chunkRawSize * 2), Slot(chunkRawSize * 2)]
            let ready = [DispatchSemaphore(value: 0), DispatchSemaphore(value: 0)]
            let free = [DispatchSemaphore(value: 1), DispatchSemaphore(value: 1)]
            let decoder = Thread {
                for (i, c) in chunks.enumerated() {
                    let s = i & 1
                    free[s].wait()
                    if Thread.current.isCancelled { return }
                    let n = compression_decode_buffer(slots[s].buf, chunkRawSize * 2, (base + c.offset).assumingMemoryBound(to: UInt8.self), c.comp, nil, COMPRESSION_LZ4)
                    slots[s].size = n
                    if n != c.raw { slots[s].error = CacheError.corrupt("chunk \(i) decodes to \(n) bytes, expected \(c.raw)") }
                    ready[s].signal()
                }
            }
            decoder.name = "MacTree.CacheDecode"
            decoder.stackSize = 1 << 20
            decoder.start()

            let root = FSNode(name: header.rootPath, parent: nil, kind: .directory)
            var nodes: [FSNode] = []              // pre-order index → node, only when hard links need it
            let needIndex = !header.hardLinks.isEmpty
            if needIndex { nodes.reserveCapacity(Int(min(header.nodeCount, 200_000_000))) }
            // DFS stack: (directory, children still to read)
            var stack: [(FSNode, UInt32)] = []
            stack.reserveCapacity(256)
            var unreadablePaths = Set<String>()
            var pendingRootChildren: UInt32 = 0
            var index: UInt64 = 0
            var childBuffers: [[FSNode]] = []      // parallel to `stack`: children collected so far

            func attach(_ node: FSNode) {
                // Adds `node` to the directory on top of the stack.
                childBuffers[childBuffers.count - 1].append(node)
                stack[stack.count - 1].1 -= 1
            }
            func closeFinishedDirs() {
                while let top = stack.last, top.1 == 0 {
                    let kids = childBuffers.removeLast()
                    top.0.children = kids
                    stack.removeLast()
                    if !stack.isEmpty { stack[stack.count - 1].1 -= 1 }
                }
            }

            var chunkIndex = 0
            var readerError: Error? = nil
            while chunkIndex < chunks.count {
                let s = chunkIndex & 1
                ready[s].wait()
                if let e = slots[s].error { readerError = e; free[s].signal(); break }
                var r = Reader(UnsafeRawPointer(slots[s].buf), count: slots[s].size)   // records never straddle chunks
                do {
                    while r.remaining > 0 {
                        let kindRaw = try r.u8()
                        guard let kind = NodeKind(rawValue: kindRaw) else { throw CacheError.corrupt("node kind \(kindRaw)") }
                        let flags = NodeFlags(rawValue: try r.u16()).subtracting([.filterMatch, .filterSubtreeMatch, .deleted, .changed])
                        let extIndex = try r.i32()
                        let size = try r.i64(), alloc = try r.i64(), modified = try r.i64()
                        var fileCount: Int32 = 0, folderCount: Int32 = 0, childCount: UInt32 = 0
                        if kind == .directory { fileCount = try r.i32(); folderCount = try r.i32(); childCount = try r.u32() }
                        let nameLen = Int(try r.u16())
                        let nameSrc = try r.bytes(nameLen)

                        let node: FSNode
                        if index == 0 {
                            node = root
                            pendingRootChildren = childCount
                        } else {
                            guard let parent = stack.last?.0 else { throw CacheError.corrupt("orphan node") }
                            let stored = arena.store(nameSrc, count: nameLen)
                            node = FSNode(namePtr: stored, nameLen: nameLen, parent: parent, kind: kind)
                        }
                        node.flags = flags; node.extIndex = extIndex
                        node.size = size; node.allocated = alloc; node.modified = modified
                        if kind == .directory {
                            node.fileCount = fileCount
                            node.folderCount = folderCount
                            if flags.contains(.accessDenied) { unreadablePaths.insert(DiskScanner.normalizePath(node.path)) }
                        }
                        if needIndex { nodes.append(node) }
                        if index > 0 { childBuffers[childBuffers.count - 1].append(node) }
                        if kind == .directory && childCount > 0 {
                            stack.append((node, childCount))
                            var kids: [FSNode] = []; kids.reserveCapacity(Int(min(childCount, 1 << 20)))
                            childBuffers.append(kids)
                        } else if index > 0 {
                            stack[stack.count - 1].1 -= 1
                            closeFinishedDirs()
                        }
                        index += 1
                        if index & 0x3FFFF == 0 {
                            progress?(index, header.nodeCount)
                            if let c = isCancelled, c() { throw CacheError.cancelled }
                        }
                    }
                } catch {
                    readerError = error
                    free[s].signal()
                    break
                }
                free[s].signal()
                chunkIndex += 1
            }
            // Let the decoder finish (it may be blocked on a free slot).
            if readerError != nil {
                decoder.cancel()
                for slot in free { slot.signal() }
            }
            while decoder.isExecuting { Thread.sleep(forTimeInterval: 0.001) }
            if let e = readerError { throw e }
            guard index == header.nodeCount, stack.isEmpty, pendingRootChildren == UInt32(root.children.count) else {
                throw CacheError.corrupt("node count \(index) of \(header.nodeCount), open dirs \(stack.count)")
            }

            // Scanner bookkeeping for incremental rescans (devices/skips for the current mounts).
            var hardLinks: [HardLinkKey: ObjectIdentifier] = [:]
            hardLinks.reserveCapacity(header.hardLinks.count)
            for l in header.hardLinks where l.nodeIndex < UInt64(nodes.count) {
                hardLinks[HardLinkKey(dev: l.dev, fileID: l.fileID)] = ObjectIdentifier(nodes[Int(l.nodeIndex)])
            }
            let state = DiskScanner.makeState(rootPath: header.rootPath, hardLinks: hardLinks)
            state.unreadablePaths = unreadablePaths
            let volume = Volumes.info(forPath: header.rootPath)
            let result = ScanResult(root: root, rootPath: header.rootPath, volume: volume, isVolumeScan: header.isVolumeScan,
                                    duration: 0, fileCount: Int(root.fileCount), folderCount: Int(root.folderCount),
                                    errorCount: unreadablePaths.count, cancelled: false, extensions: extensions,
                                    nameStorage: [arena], state: state)
            return (result, header)
        }
    }
}
