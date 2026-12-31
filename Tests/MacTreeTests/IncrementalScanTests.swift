import Foundation
import Testing
@testable import MacTree

struct IncrementalScanTests {

    @Test(.enabled(if: geteuid() != 0), arguments: [false, true])
    func rescanRetriesUnreadableFoldersWithoutFileEvents(fromCache: Bool) throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let blocked = root.appendingPathComponent("parent/blocked")
        let file = blocked.appendingPathComponent("inside.txt")
        try fm.createDirectory(at: blocked, withIntermediateDirectories: true)
        defer {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blocked.path)
            try? fm.removeItem(at: root)
            if fromCache { ScanCache.remove(forRoot: root.path) }
        }
        try "hello".write(to: file, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: blocked.path)

        func rescan(_ previous: ScanResult, dirty: [String] = [], recursive: [String] = []) throws -> ScanResult {
            try DiskScanner(rootPath: root.path, extensions: previous.extensions)
                .runIncrementalSynchronously(previous: previous, dirty: dirty, recursive: recursive).get()
        }

        let initial = try DiskScanner(rootPath: root.path).runSynchronously().get()
        try #require(initial.errorCount == 1)
        try #require(initial.fileCount == 0)

        let previous: ScanResult
        if fromCache {
            let stale = ScanResult(root: initial.root, rootPath: root.path, volume: initial.volume, isVolumeScan: false,
                                   duration: 0, fileCount: 0, folderCount: initial.folderCount, errorCount: 0, cancelled: false,
                                   extensions: initial.extensions, nameStorage: initial.nameStorage, state: initial.state)
            _ = try ScanCache.write(stale, eventId: 1)
            (previous, _) = try ScanCache.load(rootPath: root.path)
            #expect(previous.errorCount == 1)
        } else {
            let dirty = try rescan(initial, dirty: [blocked.path])
            #expect(dirty.errorCount == 1)
            previous = try rescan(dirty, recursive: [blocked.deletingLastPathComponent().path])
            #expect(previous.errorCount == 1)
        }

        let denied = try rescan(previous)
        #expect(denied.errorCount == 1)
        #expect(denied.root.node(atPath: blocked.path)?.flags.contains(.accessDenied) == true)

        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blocked.path)
        let recovered = try rescan(denied)
        #expect(recovered.errorCount == 0)
        #expect(recovered.root.node(atPath: blocked.path)?.flags.contains(.accessDenied) == false)
        #expect(recovered.root.node(atPath: file.path)?.size == 5)
        #expect(recovered.fileCount == 1)
        #expect(recovered.rescannedFolders == 1)
        #expect(try rescan(recovered).rescannedFolders == 0)
    }

    @Test(.enabled(if: geteuid() != 0))
    func losingReadAccessRemovesOldFilesAndTotalsUntilRetry() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("private")
        let file = folder.appendingPathComponent("one/two.txt")
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            try? fm.removeItem(at: root)
        }
        try "hidden".write(to: file, atomically: true, encoding: .utf8)
        let first = try DiskScanner(rootPath: root.path).runSynchronously().get()
        try #require(first.root.size == 6)
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: folder.path)
        let denied = try DiskScanner(rootPath: root.path, extensions: first.extensions)
            .runIncrementalSynchronously(previous: first, dirty: [folder.path], recursive: []).get()
        #expect(denied.errorCount == 1)
        #expect(denied.root.node(atPath: folder.path)?.flags.contains(.accessDenied) == true)
        #expect(denied.root.node(atPath: file.path) == nil)
        #expect(denied.root.size == 0)
        #expect(denied.root.allocated == 0)
        #expect(denied.fileCount == 0)
        #expect(denied.folderCount == 1)

        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        let retry = try DiskScanner(rootPath: root.path, extensions: denied.extensions)
            .runIncrementalSynchronously(previous: denied, dirty: [], recursive: []).get()
        #expect(retry.errorCount == 0)
        #expect(retry.root.node(atPath: file.path)?.size == 6)
        #expect(retry.fileCount == 1)
        #expect(retry.folderCount == 2)
    }

    @Test(.enabled(if: geteuid() != 0))
    func rescanRejectsAnUnreadableRootEvenWithNoFileEvents() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
            try? fm.removeItem(at: root)
        }
        let first = try DiskScanner(rootPath: root.path).runSynchronously().get()
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: root.path)
        let next = DiskScanner(rootPath: root.path, extensions: first.extensions)
            .runIncrementalSynchronously(previous: first, dirty: [], recursive: [])
        guard case .failure(let error) = next,
              case .cannotOpen(let path, let code) = error as? ScanError else {
            Issue.record("The cached tree was returned as a current, readable scan.")
            return
        }
        #expect(path == root.path)
        #expect(code == EACCES || code == EPERM)
    }

    @Test(.enabled(if: geteuid() != 0))
    func removingOneUnreadableFolderKeepsTheOtherInTheCount() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let gone = root.appendingPathComponent("gone")
        let kept = root.appendingPathComponent("kept")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: gone.path)
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: kept.path)
            try? fm.removeItem(at: root)
        }
        for folder in [gone, kept] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0])
        }
        let initial = try DiskScanner(rootPath: root.path).runSynchronously().get()
        try #require(initial.errorCount == 2)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: gone.path)
        try fm.removeItem(at: gone)
        let updated = try DiskScanner(rootPath: root.path, extensions: initial.extensions)
            .runIncrementalSynchronously(previous: initial, dirty: [kept.path], recursive: [root.path]).get()
        #expect(updated.errorCount == 1)
        #expect(updated.root.node(atPath: gone.path) == nil)
        #expect(updated.root.node(atPath: kept.path)?.flags.contains(.accessDenied) == true)
    }

    @Test func normalizePathStripsTrailingSlashes() {
        #expect(DiskScanner.normalizePath("/Users/alice/") == "/Users/alice")
        #expect(DiskScanner.normalizePath("/Users/alice//") == "/Users/alice")
        #expect(DiskScanner.normalizePath("/") == "/")
        #expect(DiskScanner.normalizePath("") == "/")
    }

    @Test func pruneNestedKeepsOnlyOutermostPaths() {
        let pruned = DiskScanner.pruneNested(["/a/b", "/a", "/a/b/c", "/ab", "/x/y"])
        #expect(pruned == ["/a", "/ab", "/x/y"])
        #expect(DiskScanner.pruneNested(["/", "/a"]) == ["/"])
    }

    @Test func fsEventsPathsAreMappedOntoTheTreeSpelling() {
        #expect(ChangeTracker.normalize("/Users/alice/Documents/") == "/Users/alice/Documents")
        #expect(ChangeTracker.normalize("/System/Volumes/Data/Users/alice/x/") == "/Users/alice/x")
        #expect(ChangeTracker.normalize("/System/Volumes/Data/Users") == "/Users")
        #expect(ChangeTracker.normalize("/System/Volumes/Data/private/tmp/") == "/private/tmp")
        // not a firmlink target: stays where the tree keeps it
        #expect(ChangeTracker.normalize("/System/Volumes/Data/.Spotlight-V100/") == "/System/Volumes/Data/.Spotlight-V100")
    }

    @Test func cacheFileNameIsDerivedFromTheRoot() {
        #expect(ScanCache.url(forRoot: "/").lastPathComponent == "root.mtscan")
        let a = ScanCache.url(forRoot: "/Users/alice/").lastPathComponent
        let b = ScanCache.url(forRoot: "/Users/alice").lastPathComponent
        #expect(a == b)
        #expect(a.hasPrefix("Users-alice-"))
        #expect(a.hasSuffix(".mtscan"))
        // Distinct roots whose naive slash-to-dash names match must not collide
        #expect(ScanCache.url(forRoot: "/Users/a-b") != ScanCache.url(forRoot: "/Users/a/b"))
        // Long multi-byte UTF-8 paths stay well under macOS's 255-byte filename limit
        let longEmoji = "/" + String(repeating: "😀", count: 100)
        #expect(ScanCache.url(forRoot: longEmoji).lastPathComponent.utf8.count <= 100)
    }

    @Test func replaceChildReparentsChildrenWithoutDanglingParent() {
        let root = FSNode(name: "/r", parent: nil, kind: .directory)
        var oldFolder: FSNode? = FSNode(name: "old", parent: root, kind: .directory)
        let kid = FSNode(name: "kid.txt", parent: oldFolder, kind: .file)
        oldFolder!.children = [kid]
        root.children = [oldFolder!]
        let replacement = root.replaceChild(oldFolder!, withName: "new")
        oldFolder = nil   // deallocate the old folder; kid must still have a valid parent
        #expect(kid.parent === replacement)
        #expect(kid.path == "/r/new/kid.txt")
    }

    @Test func cacheRoundTripOfASyntheticTree() throws {
        // root/ ├─ big/ (f1 3000, f2 1000) ├─ small/ (f3 10) └─ top.txt 500
        let tmpRoot = NSTemporaryDirectory() + "mactree-cache-test-\(getpid())"
        let root = FSNode(name: tmpRoot, parent: nil, kind: .directory)
        func file(_ name: String, in d: FSNode, size: Int64, flags: NodeFlags = []) {
            let f = FSNode(name: name, parent: d, kind: .file)
            f.size = size; f.allocated = (size + 4095) / 4096 * 4096; f.modified = 1_700_000_000 + size; f.flags = flags; f.extIndex = 1
            d.children.append(f)
        }
        let big = FSNode(name: "big", parent: root, kind: .directory), small = FSNode(name: "small", parent: root, kind: .directory)
        root.children = [small, big]
        file("f1", in: big, size: 3000, flags: [.hardLink]); file("f2", in: big, size: 1000, flags: [.compressed])
        file("f3", in: small, size: 10, flags: [.hidden])
        file("top.txt", in: root, size: 500)
        root.aggregate()
        let ext = ExtensionTable(); _ = ext.index(for: ".txt")
        let state = ScanState(rootDev: 1, allowedDevices: [1], skipPaths: [], extraMountPoints: [],
                              hardLinks: [HardLinkKey(dev: 1, fileID: 42): ObjectIdentifier(big.children[0])])
        let result = ScanResult(root: root, rootPath: tmpRoot, volume: Volumes.info(forPath: "/"), isVolumeScan: false, duration: 0,
                                fileCount: Int(root.fileCount), folderCount: Int(root.folderCount), errorCount: 3, cancelled: false,
                                extensions: ext, nameStorage: [], state: state)
        // the root path must exist for the device UUID / state lookups
        try FileManager.default.createDirectory(atPath: tmpRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: tmpRoot); ScanCache.remove(forRoot: tmpRoot) }

        _ = try ScanCache.write(result, eventId: 12345)
        let header = try #require(ScanCache.peek(rootPath: tmpRoot))
        #expect(header.eventId == 12345)
        #expect(header.nodeCount == 7)
        #expect(header.errorCount == 3)
        #expect(header.extensions == ["", ".txt"])
        #expect(header.hardLinks.count == 1)

        let (loaded, _) = try ScanCache.load(rootPath: tmpRoot)
        #expect(loaded.fileCount == 4)
        #expect(loaded.folderCount == 2)
        #expect(loaded.root.allocated == root.allocated)
        #expect(loaded.root.children.map { $0.name } == root.children.map { $0.name })   // sorted order survives
        let lbig = try #require(loaded.root.child(named: "big"))
        #expect(lbig.fileCount == 2)
        #expect(lbig.children.map { $0.name } == ["f1", "f2"])
        #expect(lbig.children[0].flags == [.hardLink])
        #expect(lbig.children[0].modified == 1_700_003_000)
        #expect(lbig.children[1].flags == [.compressed])
        #expect(loaded.root.child(named: "top.txt")?.extIndex == 1)
        #expect(loaded.extensions.names == ["", ".txt"])
        // the hard link is attributed to the loaded f1 node
        let owner = try #require(loaded.state?.hardLinks[HardLinkKey(dev: 1, fileID: 42)])
        #expect(owner == ObjectIdentifier(lbig.children[0]))
    }

    @Test func csvDistinguishesUnreadableFoldersFromEmptyOnes() throws {
        let root = FSNode(name: "/Example", parent: nil, kind: .directory)
        let blocked = FSNode(name: "Blocked", parent: root, kind: .directory)
        let empty = FSNode(name: "Empty", parent: root, kind: .directory)
        blocked.flags.insert(.accessDenied)
        root.children = [blocked, empty]
        root.aggregate()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        defer { try? FileManager.default.removeItem(at: url) }
        _ = try CSVExporter.write(root: root, to: url, progress: { _ in }).get()
        let rows = try String(contentsOf: url, encoding: .utf8).split(whereSeparator: \.isNewline)
        let unknown = try #require(rows.first { $0.contains("/Blocked/") })
        let known = try #require(rows.first { $0.contains("/Empty/") })
        #expect(unknown.contains("\",,,,"))
        #expect(unknown.hasSuffix(",,"))
        #expect(known.contains("\",0,0,"))
        #expect(known.hasSuffix(",0,0"))

        let imported = try CSVImporter.parse(url: url, progress: { _, _ in }).get()
        #expect(imported.errorCount == 1)
        #expect(imported.root.child(named: "Blocked")?.isUnreadable == true)
        #expect(imported.root.child(named: "Empty")?.isUnreadable == false)
    }

    @Test func csvImporterRejectsGarbageAndSurvivesTrailingQuote() throws {
        let dir = FileManager.default.temporaryDirectory
        let bad = dir.appendingPathComponent("mactree-bad-\(getpid()).csv")
        let quote = dir.appendingPathComponent("mactree-quote-\(getpid()).csv")
        defer { try? FileManager.default.removeItem(at: bad); try? FileManager.default.removeItem(at: quote) }

        try "hello world\nnot a csv\n".write(to: bad, atomically: true, encoding: .utf8)
        if case .success = CSVImporter.parse(url: bad, progress: { _, _ in }) {
            Issue.record("Expected non-CSV input to fail")
        }

        // File ending in a lone quote must not crash with an inverted range
        try "File Name,Size,Allocated,Modified,Attributes,Files,Folders\n\"".write(to: quote, atomically: true, encoding: .utf8)
        _ = CSVImporter.parse(url: quote, progress: { _, _ in })
    }

    @Test func updateCheckerComparesSemanticVersions() {
        #expect(UpdateChecker.isNewer("v1.0.1", than: "1.0.0"))
        #expect(UpdateChecker.isNewer("v1.2.0", than: "1.1.9"))
        #expect(UpdateChecker.isNewer("2.0", than: "1.9.9"))
        #expect(!UpdateChecker.isNewer("v1.0.0", than: "1.0.0"))
        #expect(!UpdateChecker.isNewer("v0.9.9", than: "1.0.0"))
        #expect(!UpdateChecker.isNewer("not-a-version", than: "1.0.0"))
    }
}
