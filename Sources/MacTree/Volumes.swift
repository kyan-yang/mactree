import Foundation

extension Notification.Name {
    /// Posted on the main thread when volume figures changed (mount/unmount, purgeable space refreshed).
    static let volumesDidChange = Notification.Name("mactree.volumesDidChange")
}

/// A mounted volume as shown in the "Select:" drop-down ("[/] Macintosh HD").
struct VolumeInfo: Equatable {
    var name: String          // "Macintosh HD"
    var path: String          // "/" or "/Volumes/Backup"
    var total: Int64          // bytes (Finder "Capacity")
    var free: Int64           // bytes (Finder "Available": includes purgeable space on APFS)
    /// Bytes of the `free` figure that are only purgeable (snapshots, caches), 0 when unknown.
    var purgeable: Int64 = 0
    var isRootVolume: Bool { path == "/" }

    var used: Int64 { max(0, total - free) }
    var usedPercent: Double { total > 0 ? Double(used) / Double(total) * 100 : 0 }
    var freePercent: Double { total > 0 ? Double(free) / Double(total) * 100 : 0 }

    /// "[/] Macintosh HD" (WizTree: "[D:] Local Disk")
    var displayName: String { "[\(path)] \(name)" }
    /// "[/]" (WizTree: "[D:]")
    var shortName: String { "[\(path)]" }
}

/// One entry of the mount table (getmntinfo).
struct MountEntry {
    let mountPoint: String    // "/System/Volumes/Data"
    let device: String        // "/dev/disk3s5" (f_mntfromname)
    let fsType: String        // "apfs", "autofs", "devfs", "smbfs" …
    let flags: UInt32         // MNT_* flags
    var isLocal: Bool { flags & UInt32(MNT_LOCAL) != 0 }
    var isBrowsable: Bool { flags & UInt32(MNT_DONTBROWSE) == 0 }
    var isReadOnly: Bool { flags & UInt32(MNT_RDONLY) != 0 }
}

enum Volumes {
    /// Browsable mounted volumes, root volume first — what Finder lists in its sidebar: the start-up disk
    /// ("Macintosh HD"), external disks, mounted disk images and network shares. The helper volumes of the
    /// APFS container (Data, Preboot, VM, Update, …) and other `nobrowse` mounts are left out.
    static func mounted() -> [VolumeInfo] {
        let keys: [URLResourceKey] = [.volumeNameKey, .volumeIsBrowsableKey, .volumeIsRootFileSystemKey]
        guard let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) else {
            return [info(forPath: "/")]
        }
        let table = mountEntries()
        var list: [VolumeInfo] = []
        var seen = Set<String>()
        for url in urls {
            let path = url.path
            if seen.contains(path) { continue }
            let v = (try? url.resourceValues(forKeys: Set(keys)))
            if v?.volumeIsBrowsable == false { continue }
            if path.hasPrefix("/System/Volumes/") || path.hasPrefix("/private/var/") || path.hasPrefix("/dev") { continue }
            if let m = table.first(where: { $0.mountPoint == path }) {
                if !m.isBrowsable { continue }
                if m.fsType == "autofs" || m.fsType == "devfs" { continue }
            } else if path != "/" {
                continue   // not in the mount table any more (unmounted meanwhile)
            }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { continue }
            seen.insert(path)
            list.append(info(forPath: path, name: v?.volumeName))
        }
        list.sort { a, b in
            if a.isRootVolume != b.isRootVolume { return a.isRootVolume }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
        if list.isEmpty { list.append(info(forPath: "/")) }
        return list
    }

    /// Capacity info for the volume containing `path`, using the same figures as Finder's Get Info window:
    /// Capacity = `volumeTotalCapacity`, Available = `volumeAvailableCapacityForImportantUsage` (which counts
    /// purgeable space as available, like Finder and "About This Mac ▸ Storage" do).
    ///
    /// The purgeable-space query is slow (0.03–0.8 s per call), so this fast variant uses statfs plus the last
    /// known purgeable amount (memory cache, persisted in UserDefaults) and refreshes it in the background;
    /// `.volumesDidChange` is posted on the main thread when a figure changed. `accurateInfo` queries synchronously.
    static func info(forPath path: String, name: String? = nil) -> VolumeInfo {
        var v = basicInfo(forPath: path, name: name)
        let mp = mountPoint(forPath: path)
        if let p = cachedPurgeable(mountPoint: mp) {
            v.purgeable = p.bytes
            v.free = min(v.total, v.free + p.bytes)
            if Date().timeIntervalSince(p.at) > 60 { refreshInBackground(paths: [path]) }
        } else {
            refreshInBackground(paths: [path])
        }
        return v
    }

    /// Like `info` but performs the (slow) purgeable-space query synchronously. Call it from a background thread.
    static func accurateInfo(forPath path: String, name: String? = nil) -> VolumeInfo {
        var v = basicInfo(forPath: path, name: name)
        let url = URL(fileURLWithPath: path)
        if let important = (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage,
           important > 0 {
            let purgeable = max(0, important - v.free)
            v.purgeable = purgeable
            v.free = min(v.total, important)
            setCachedPurgeable(purgeable, mountPoint: mountPoint(forPath: path))
        } else {
            setCachedPurgeable(0, mountPoint: mountPoint(forPath: path))
        }
        return v
    }

    /// statfs figures + volume name (fast).
    private static func basicInfo(forPath path: String, name: String?) -> VolumeInfo {
        var st = statfs()
        var total: Int64 = 0, free: Int64 = 0
        if statfs(path, &st) == 0 {
            total = Int64(st.f_blocks) * Int64(st.f_bsize)
            free = Int64(st.f_bavail) * Int64(st.f_bsize)
        }
        let url = URL(fileURLWithPath: path)
        let keys: Set<URLResourceKey> = [.volumeNameKey, .volumeLocalizedNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey]
        let values = try? url.resourceValues(forKeys: keys)
        if let t = values?.volumeTotalCapacity, t > 0 { total = Int64(t) }
        if let f = values?.volumeAvailableCapacity, f >= 0 { free = Int64(f) }
        if total > 0 && free > total { free = total }
        let volName = name ?? values?.volumeLocalizedName ?? values?.volumeName ?? (path as NSString).lastPathComponent
        return VolumeInfo(name: volName.isEmpty ? path : volName, path: path, total: total, free: free, purgeable: 0)
    }

    // MARK: purgeable-space cache

    private static let cacheLock = UnfairLock()
    private static var purgeableCache: [String: (bytes: Int64, at: Date)] = [:]
    private static var refreshing: Set<String> = []
    private static let defaultsKey = "mactree.purgeableSpace"

    private static func cachedPurgeable(mountPoint: String) -> (bytes: Int64, at: Date)? {
        cacheLock.lock(); defer { cacheLock.unlock() }
        if let c = purgeableCache[mountPoint] { return c }
        if let dict = UserDefaults.standard.dictionary(forKey: defaultsKey), let n = dict[mountPoint] as? Double {
            let entry = (bytes: Int64(n), at: Date.distantPast)   // stale: use it, but refresh
            purgeableCache[mountPoint] = entry
            return entry
        }
        return nil
    }

    private static func setCachedPurgeable(_ bytes: Int64, mountPoint: String) {
        cacheLock.lock()
        purgeableCache[mountPoint] = (bytes, Date())
        cacheLock.unlock()
        var dict = UserDefaults.standard.dictionary(forKey: defaultsKey) ?? [:]
        dict[mountPoint] = Double(bytes)
        UserDefaults.standard.set(dict, forKey: defaultsKey)
    }

    /// Queries the purgeable space of the given paths' volumes on a background thread and posts
    /// `.volumesDidChange` (main thread) when a value changed.
    static func refreshInBackground(paths: [String]) {
        var todo: [String] = []
        cacheLock.lock()
        for p in paths {
            let mp = mountPoint(forPath: p)
            if !refreshing.contains(mp) { refreshing.insert(mp); todo.append(mp) }
        }
        cacheLock.unlock()
        if todo.isEmpty { return }
        DispatchQueue.global(qos: .utility).async {
            var changed = false
            for mp in todo {
                let before = cachedPurgeable(mountPoint: mp)?.bytes
                let v = accurateInfo(forPath: mp)
                if before != v.purgeable { changed = true }
                cacheLock.lock(); refreshing.remove(mp); cacheLock.unlock()
            }
            if changed {
                DispatchQueue.main.async { NotificationCenter.default.post(name: .volumesDidChange, object: nil) }
            }
        }
    }

    /// Mount point of the filesystem containing `path`.
    static func mountPoint(forPath path: String) -> String {
        var st = statfs()
        if statfs(path, &st) == 0 {
            return withUnsafePointer(to: &st.f_mntonname) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
        }
        return "/"
    }

    /// The whole mount table (via getmntinfo, no I/O).
    static func mountEntries() -> [MountEntry] {
        var mounts: UnsafeMutablePointer<statfs>? = nil
        let count = getmntinfo(&mounts, MNT_NOWAIT)
        guard count > 0, let list = mounts else { return [] }
        var result: [MountEntry] = []
        result.reserveCapacity(Int(count))
        for i in 0..<Int(count) {
            var entry = list[i]
            let on = withUnsafePointer(to: &entry.f_mntonname) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            let from = withUnsafePointer(to: &entry.f_mntfromname) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            let type = withUnsafePointer(to: &entry.f_fstypename) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MFSTYPENAMELEN)) { String(cString: $0) }
            }
            result.append(MountEntry(mountPoint: on, device: from, fsType: type, flags: entry.f_flags))
        }
        return result
    }

    /// All mount points currently mounted.
    static func allMountPoints() -> [String] { mountEntries().map { $0.mountPoint } }
}
