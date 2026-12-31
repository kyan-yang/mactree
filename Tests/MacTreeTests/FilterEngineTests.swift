import Foundation
import Testing
@testable import MacTree

/// Builds small in-memory trees for the filter tests.
private final class TreeBuilder {
    let root: FSNode
    init(rootPath: String = "/") {
        root = FSNode(name: rootPath, parent: nil, kind: .directory)
    }
    @discardableResult
    func dir(_ name: String, in parent: FSNode? = nil, modified: Int64 = 0) -> FSNode {
        let p = parent ?? root
        let n = FSNode(name: name, parent: p, kind: .directory)
        n.modified = modified
        p.children.append(n)
        return n
    }
    @discardableResult
    func file(_ name: String, in parent: FSNode? = nil, size: Int64 = 0, allocated: Int64? = nil, modified: Int64 = 0, flags: NodeFlags = []) -> FSNode {
        let p = parent ?? root
        let n = FSNode(name: name, parent: p, kind: .file)
        n.size = size
        n.allocated = allocated ?? ((size + 4095) / 4096 * 4096)
        n.modified = modified
        n.flags = flags
        p.children.append(n)
        return n
    }
    func finish() -> FSNode { root.aggregate(); return root }
}

private func engine(_ include: String, exclude: String = "", path: Bool = false) -> FilterEngine {
    FilterEngine(include: include, exclude: exclude, matchEntirePath: path)
}

private func unix(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 12) -> Int64 {
    var c = DateComponents(); c.year = y; c.month = m; c.day = d; c.hour = h
    return Int64(Calendar.current.date(from: c)!.timeIntervalSince1970)
}

struct GlobPatternTests {
    @Test func modes() {
        #expect(GlobPattern("*").mode == .all)
        #expect(GlobPattern("*abc*").mode == .contains)
        #expect(GlobPattern("*.txt").mode == .suffix)
        #expect(GlobPattern("lib*").mode == .prefix)
        #expect(GlobPattern("exact.txt").mode == .exact)
        #expect(GlobPattern("a?c*").mode == .general)
        #expect(GlobPattern("***.txt").mode == .suffix)
    }

    @Test func caseInsensitiveByteMatching() {
        #expect(GlobPattern("*.TXT").matches("Notes.txt"))
        #expect(GlobPattern("*notes*").matches("MyNOTES.txt"))
        #expect(GlobPattern("my*").matches("MyNotes.txt"))
        #expect(!GlobPattern("my*").matches("amy.txt"))
        #expect(GlobPattern("m?notes.txt").matches("MyNotes.txt"))
        #expect(!GlobPattern("m?notes.txt").matches("Mynotes.txt2"))
        #expect(GlobPattern("*a*b*c").matches("xxaxxbxxc"))
        #expect(!GlobPattern("*a*b*c").matches("xxaxxcxxb"))
        #expect(GlobPattern("notes.txt").matches("NOTES.TXT"))
        #expect(!GlobPattern("notes.txt").matches("notes.txt.bak"))
        #expect(GlobPattern("*").matches(""))
        #expect(!GlobPattern("*a*").matches(""))
    }

    @Test func unicodeFallback() {
        #expect(GlobPattern("*café*").matches("Mon CAFÉ.txt"))
        #expect(GlobPattern("caf?.txt").matches("CAFÉ.txt"))        // ? matches one character, not one byte
        #expect(!GlobPattern("caf?.txt").matches("CAFÉÉ.txt"))
        #expect(GlobPattern("*.txt").matches("Größe.TXT"))          // ASCII pattern, non-ASCII name: byte path
        #expect(GlobPattern("*日本*").matches("写真_日本_2024.jpg"))
    }
}

struct FilterEngineTests {
    private let root: FSNode
    private let docs: FSNode
    private let movie: FSNode
    private let notes: FSNode
    private let readme: FSNode
    private let big: FSNode
    private let empty: FSNode
    private let deep: FSNode
    private let old: FSNode
    private let spaced: FSNode

    init() {
        let tb = TreeBuilder(rootPath: "/")
        docs = tb.dir("Documents", modified: unix(2024, 5, 1))
        let pics = tb.dir("Pictures")
        movie = tb.file("Holiday Movie.MP4", in: docs, size: 3 * 1024 * 1024 * 1024, modified: unix(2024, 3, 15))
        notes = tb.file("notes.txt", in: docs, size: 1500, modified: unix(2023, 12, 31))
        readme = tb.file("README.md", size: 100, modified: unix(2024, 1, 1, 0))
        big = tb.file("archive.zip", in: pics, size: 600 * 1024 * 1024, modified: unix(2022, 6, 1))
        empty = tb.file("empty.dat", in: pics, size: 0, modified: unix(2024, 1, 1))
        let sub = tb.dir("a very long folder name for the pathlen test", in: pics)
        deep = tb.file("thisisanextremelylongfilename_thisisanextremelylongfilename_more_than_sixty.bin", in: sub, size: 10, modified: unix(2024, 1, 2))
        old = tb.file("old.log", size: 5000, modified: unix(2001, 1, 1))
        spaced = tb.file("my report (final).docx", in: docs, size: 42_000, modified: unix(2024, 4, 4))
        root = tb.finish()
    }

    private func names(_ e: FilterEngine) -> Set<String> {
        var out = Set<String>()
        root.forEachNode { n in if n !== root, e.matches(n) { out.insert(n.name) } }
        return out
    }

    @Test func plainWordMatchesAnywhere() {
        #expect(names(engine("note")) == ["notes.txt"])
        #expect(names(engine("NOTES.TXT")) == ["notes.txt"])
        #expect(names(engine("me")) == ["Documents", "README.md", "a very long folder name for the pathlen test", "thisisanextremelylongfilename_thisisanextremelylongfilename_more_than_sixty.bin"])
    }

    @Test func wildcards() {
        #expect(names(engine("*.mp4")) == ["Holiday Movie.MP4"])
        #expect(names(engine("*.txt|*.md")) == ["notes.txt", "README.md"])
        #expect(names(engine("?????.txt")) == ["notes.txt"])
        #expect(names(engine("read*")) == ["README.md"])
        #expect(names(engine("*.zip *.txt")) == [])                       // AND: nothing has both
        #expect(names(engine("Doc*")) == ["Documents"])                    // folders match too
    }

    @Test func orWithSurroundingSpaces() {
        let spaced = FilterEngine(include: "*.mp4 | *.mkv >100m", exclude: "", matchEntirePath: false)
        let tight = FilterEngine(include: "*.mp4|*.mkv >100m", exclude: "", matchEntirePath: false)
        #expect(spaced.includeTerms.count == 2)
        #expect(tight.includeTerms.count == 2)
        let root = FSNode(name: "/v", parent: nil, kind: .directory)
        let bigMp4 = FSNode(name: "a.mp4", parent: root, kind: .file); bigMp4.size = 200 * 1024 * 1024
        let bigMkv = FSNode(name: "b.mkv", parent: root, kind: .file); bigMkv.size = 200 * 1024 * 1024
        let smallMp4 = FSNode(name: "c.mp4", parent: root, kind: .file); smallMp4.size = 10 * 1024 * 1024
        let bigTxt = FSNode(name: "d.txt", parent: root, kind: .file); bigTxt.size = 200 * 1024 * 1024
        #expect(spaced.matches(bigMp4))
        #expect(spaced.matches(bigMkv))
        #expect(!spaced.matches(smallMp4))
        #expect(!spaced.matches(bigTxt))
    }

    @Test func andOrNot() {
        #expect(names(engine("*.txt|*.md !read*")) == ["notes.txt"])
        #expect(names(engine("!*.* =file")) == [])                          // every file here has an extension
        #expect(names(engine("!*.* =folder")) == ["Documents", "Pictures", "a very long folder name for the pathlen test"])
        #expect(names(engine("!!*.zip")) == ["archive.zip"])              // double negation
        #expect(names(engine("=file !*.zip !*.txt !*.md !*.mp4 !*.bin !*.log !*.docx")) == ["empty.dat"])
    }

    @Test func quotedTerms() {
        #expect(names(engine("\"holiday movie\"")) == ["Holiday Movie.MP4"])
        #expect(names(engine("\"report (final)\"")) == ["my report (final).docx"])
        #expect(names(engine("\"my report\" *.docx")) == ["my report (final).docx"])
        #expect(names(engine("!\"my report\" *.docx")) == [])
        #expect(names(engine("\"a|b\"")) == [])                             // | inside quotes is literal
        #expect(names(engine("\"=folder\"")) == [])                          // quoted keywords are plain text
    }

    @Test func sizes() {
        #expect(names(engine(">100m")) == ["Holiday Movie.MP4", "archive.zip", "Documents", "Pictures"])
        #expect(names(engine(">100m =file")) == ["Holiday Movie.MP4", "archive.zip"])
        #expect(names(engine(">=1g <4g =file")) == ["Holiday Movie.MP4"])
        #expect(names(engine("<2k =file")) == ["notes.txt", "README.md", "empty.dat", "thisisanextremelylongfilename_thisisanextremelylongfilename_more_than_sixty.bin"])
        #expect(names(engine("=0")) == ["empty.dat"])
        #expect(names(engine("<>0 =file <200")) == ["README.md", "thisisanextremelylongfilename_thisisanextremelylongfilename_more_than_sixty.bin"])
        #expect(names(engine("=1500")) == ["notes.txt"])
        #expect(names(engine("size>0.5g =file")) == ["Holiday Movie.MP4", "archive.zip"])
        #expect(names(engine(">500mb <1gb =file")) == ["archive.zip"])
        #expect(names(engine(">1t")) == [])
        #expect(names(engine("=5,000")) == ["old.log"])
    }

    @Test func allocated() {
        // notes.txt: size 1500, allocated 4096
        #expect(names(engine("a=4096 =file")) == ["notes.txt", "README.md", "thisisanextremelylongfilename_thisisanextremelylongfilename_more_than_sixty.bin"])
        #expect(names(engine("a=4096 =folder")) == ["a very long folder name for the pathlen test"])
        #expect(names(engine("a>=4k <2k =file")) == ["notes.txt", "README.md", "thisisanextremelylongfilename_thisisanextremelylongfilename_more_than_sixty.bin"])
        #expect(names(engine("alloc>1g =file")) == ["Holiday Movie.MP4"])
        #expect(names(engine("allocated=0")) == ["empty.dat"])
    }

    @Test func dates() {
        #expect(names(engine(">2024/01/01 =file")) == ["Holiday Movie.MP4", "my report (final).docx", "thisisanextremelylongfilename_thisisanextremelylongfilename_more_than_sixty.bin"])
        #expect(names(engine(">=2024/01/01 =file")) == ["Holiday Movie.MP4", "my report (final).docx", "thisisanextremelylongfilename_thisisanextremelylongfilename_more_than_sixty.bin", "README.md", "empty.dat"])
        #expect(names(engine("=2024/01/01")) == ["README.md", "empty.dat"])
        #expect(names(engine("<2010/01/01")) == ["old.log"])
        #expect(names(engine("<2024-01-01 =file")) == ["notes.txt", "archive.zip", "old.log"])
        #expect(names(engine("=2024/03 =file")) == ["Holiday Movie.MP4"])
        #expect(names(engine("=2022")) == ["archive.zip"])
        #expect(names(engine("date>2024/04/01 =file")) == ["my report (final).docx"])
        #expect(names(engine(">today")) == [])
        #expect(names(engine("<today-7 =file")).intersection(["old.log", "archive.zip"]) == ["old.log", "archive.zip"])
        #expect(names(engine("<now-2h =file")).count == 8)
        #expect(names(engine(">now-2h")) == [])
        #expect(names(engine(">now+1d")) == [])
        #expect(names(engine("<now+1d =file")).count == 8)
    }

    @Test func todayArithmeticParsing() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)   // 2023-11-14 22:13:20 UTC
        let cal = Calendar.current
        let today = Int64(cal.startOfDay(for: now).timeIntervalSince1970)
        #expect(FilterEngine.parseDate("today", now: now)?.0 == today)
        #expect(FilterEngine.parseDate("today", now: now)?.1 == today + 86400)
        #expect(FilterEngine.parseDate("today-7", now: now)?.0 == today - 7 * 86400)
        #expect(FilterEngine.parseDate("today-7d", now: now)?.0 == today - 7 * 86400)
        #expect(FilterEngine.parseDate("today+1w", now: now)?.0 == today + 7 * 86400)
        #expect(FilterEngine.parseDate("yesterday", now: now)?.0 == Int64(cal.date(byAdding: .day, value: -1, to: cal.startOfDay(for: now))!.timeIntervalSince1970))
        let base: Int64 = 1_700_000_000
        #expect(FilterEngine.parseDate("now", now: now)?.0 == base)
        #expect(FilterEngine.parseDate("now-2h", now: now)?.0 == base - 7200)
        #expect(FilterEngine.parseDate("now-30m", now: now)?.0 == base - 1800)
        #expect(FilterEngine.parseDate("now-10s", now: now)?.0 == base - 10)
        #expect(FilterEngine.parseDate("now-2x", now: now) == nil)
        #expect(FilterEngine.parseDate("2024/13/01", now: now) == nil)
        #expect(FilterEngine.parseDate("100m", now: now) == nil)
        #expect(FilterEngine.parseDate("1999", now: now) != nil)   // plain years are accepted
    }

    @Test func nameLenAndPathLen() {
        #expect(names(engine("namelen>60")) == ["thisisanextremelylongfilename_thisisanextremelylongfilename_more_than_sixty.bin"])
        #expect(names(engine("namelen<=6 =file")) == [])
        #expect(names(engine("namelen=7")) == ["old.log"])
        #expect(names(engine("pathlen>100")) == ["thisisanextremelylongfilename_thisisanextremelylongfilename_more_than_sixty.bin"])
        #expect(names(engine("pathlen<12 =file")) == ["README.md", "old.log"])   // "/README.md" = 10
    }

    @Test func folderAndFile() {
        #expect(names(engine("=folder")) == ["Documents", "Pictures", "a very long folder name for the pathlen test"])
        #expect(names(engine("=dir")) == ["Documents", "Pictures", "a very long folder name for the pathlen test"])
        #expect(names(engine("=file")).count == 8)
        #expect(names(engine("!=folder")).count == 8)
    }

    @Test func regex() {
        #expect(names(engine("/^notes\\.txt$")) == ["notes.txt"])
        #expect(names(engine("/\\.(txt|md)$")) == ["notes.txt", "README.md"])
        #expect(names(engine("/^[A-Z]+\\.md$")) == ["README.md"])                 // case-insensitive
        #expect(names(engine("/movie mp4")) == [])                               // whole text is the regex
        #expect(names(engine("/holiday.*mp4")) == ["Holiday Movie.MP4"])
        #expect(names(engine("!/\\.")) == ["Documents", "Pictures", "a very long folder name for the pathlen test"])
        #expect(names(engine("=file /^(old|empty)")) == ["old.log", "empty.dat"]) // a regex term inside a filter keeps its "|"
        #expect(names(engine("/^(old|empty) =file")) == [])                    // leading "/" makes the WHOLE text the regex
        #expect(names(engine("=file !/\\.(txt|md)$")).count == 6)
        #expect(names(engine("/[")) == names(engine("")))                      // invalid regex → ignored
        #expect(names(engine("/^/Pictures/", path: true)) == ["archive.zip", "empty.dat", "a very long folder name for the pathlen test", "thisisanextremelylongfilename_thisisanextremelylongfilename_more_than_sixty.bin"])
    }

    @Test func matchEntirePath() {
        #expect(names(engine("Documents", path: true)) == ["Documents", "Holiday Movie.MP4", "notes.txt", "my report (final).docx"])
        #expect(names(engine("*/pictures/*.zip", path: true)) == ["archive.zip"])
        #expect(names(engine("*/pictures/*.zip", path: false)) == [])
        #expect(names(engine("*/Documents/*", path: true)) == names(engine("Documents/", path: true)))
        #expect(names(engine("Documents/", path: true)) == ["Holiday Movie.MP4", "notes.txt", "my report (final).docx"])
        #expect(names(engine("Documents !*.txt", path: true)) == ["Documents", "Holiday Movie.MP4", "my report (final).docx"])
        #expect(engine("*.zip", path: true).needsPath)
        #expect(!engine("*.zip", path: false).needsPath)
        #expect(engine("pathlen>10").needsPath)
        #expect(!engine(">10m", path: true).needsPath)
    }

    @Test func excludeFilter() {
        #expect(names(engine("=file", exclude: "*.txt|*.md")) == ["Holiday Movie.MP4", "archive.zip", "empty.dat", "thisisanextremelylongfilename_thisisanextremelylongfilename_more_than_sixty.bin", "old.log", "my report (final).docx"])
        #expect(names(engine("", exclude: ">1k")) == ["README.md", "empty.dat", "thisisanextremelylongfilename_thisisanextremelylongfilename_more_than_sixty.bin", "a very long folder name for the pathlen test"])
        #expect(names(engine("", exclude: "*.txt >1k")) == names(engine("")).subtracting(["notes.txt"]))   // AND inside exclude
        #expect(engine("", exclude: "").isEmpty)
    }

    @Test func matchesSubtreeFallbackAndPrecompute() {
        let e = engine("*.zip")
        #expect(e.matchesSubtree(root))
        let pics = root.children.first { $0.name == "Pictures" }!
        let docs = root.children.first { $0.name == "Documents" }!
        #expect(e.matchesSubtree(pics))
        #expect(!e.matchesSubtree(docs))
        #expect(!e.matchesSubtree(notes))
        #expect(e.matchesSubtree(big))
        // precomputed bits
        e.computeBits(root: root)
        #expect(root.flags.contains(.filterSubtreeMatch))
        #expect(!root.flags.contains(.filterMatch))
        #expect(pics.flags.contains(.filterSubtreeMatch))
        #expect(!docs.flags.contains(.filterSubtreeMatch))
        #expect(big.flags.contains(.filterMatch))
        #expect(!notes.flags.contains(.filterMatch))
        let sub = pics.children.first { $0.isDirectory }!
        #expect(!sub.flags.contains(.filterSubtreeMatch))
        // the file group synthetic node follows its files
        let group = FileGroupCache.shared.group(for: pics, fileCount: 2)
        #expect(e.matchesSubtree(group))
        let free = FSNode.makeFreeSpaceNode(parent: root, bytes: 10)
        #expect(!e.matchesSubtree(free))
    }

    @Test func tokenizer() {
        let g = FilterEngine.tokenize("a|b  !c \"d e\"|f g!h")
        #expect(g.count == 4)
        #expect(g[0].map { $0.text } == ["a", "b"])
        #expect(g[1][0].negate == true)
        #expect(g[1][0].text == "c")
        #expect(g[2].map { $0.text } == ["d e", "f"])
        #expect(g[2][0].quoted)
        #expect(g[3][0].text == "g!h")
        #expect(!g[3][0].negate)
        #expect(FilterEngine.tokenize("   ").isEmpty)
        #expect(FilterEngine.tokenize("!").isEmpty)
        #expect(FilterEngine.tokenize("/a b")[0][0].regex == true)
        #expect(FilterEngine.tokenize("/a b")[0][0].text == "a b")
    }

    @Test func sizeParsing() {
        #expect(FilterEngine.parseSize("100") == 100)
        #expect(FilterEngine.parseSize("1k") == 1024)
        #expect(FilterEngine.parseSize("1.5m") == 1_572_864)
        #expect(FilterEngine.parseSize("2gb") == 2_147_483_648)
        #expect(FilterEngine.parseSize("1t") == 1_099_511_627_776)
        #expect(FilterEngine.parseSize("10b") == 10)
        #expect(FilterEngine.parseSize("abc") == nil)
        #expect(FilterEngine.parseSize("") == nil)
        #expect(FilterEngine.parseSize("m") == nil)
    }
}

struct TreeWalkAndListTests {
    private func makeTree(files: Int) -> FSNode {
        let tb = TreeBuilder(rootPath: "/Users/test")
        var dirs: [FSNode] = [tb.root]
        for i in 0..<max(1, files / 50) { dirs.append(tb.dir("dir\(i)", in: dirs[i / 16])) }   // 16 subfolders per folder
        for i in 0..<files {
            tb.file("file\(i % 1000).dat", in: dirs[i % dirs.count], size: Int64((i * 7919) % 100_000), modified: Int64(1_600_000_000 + i))
        }
        return tb.finish()
    }

    @Test func partitionCoversEveryIndexExactlyOnce() {
        let root = makeTree(files: 5000)
        let part = TreePartition(root: root, targetItems: 12)
        #expect(part.consistent)
        #expect(part.items.count > 1)
        var seen = [Int](repeating: 0, count: part.total)
        var paths: [Int: String] = [:]
        for item in part.items {
            TreeWalk.walk(item, needPath: true) { node, index, path in
                seen[index] += 1
                paths[index] = String(decoding: path, as: UTF8.self)
                #expect(paths[index] == node.path)
                return true
            }
        }
        #expect(seen.allSatisfy { $0 == 1 })
        // serial indices agree with the partition indices
        var serial: [ObjectIdentifier: Int] = [:]
        TreeWalk.walkAll(root: root, needPath: false) { node, index, _ in serial[ObjectIdentifier(node)] = index; return true }
        for item in part.items {
            TreeWalk.walk(item, needPath: false) { node, index, _ in #expect(serial[ObjectIdentifier(node)] == index); return true }
        }
    }

    @Test func topNSelectionMatchesFullSort() {
        let root = makeTree(files: 20_000)
        let part = TreePartition(root: root)
        var params = FileListParams()
        params.maxFiles = 100
        let r = FileListBuilder.build(root: root, partition: part, params: params, search: nil, global: nil, dups: nil, selected: nil, cancel: CancelFlag())!
        #expect(r.rows.count == 100)
        var all: [FSNode] = []
        root.forEachNode { if $0.kind == .file { all.append($0) } }
        all.sort { $0.allocated != $1.allocated ? $0.allocated > $1.allocated : $0.size > $1.size }
        #expect(r.rows.map { $0.allocated } == all.prefix(100).map { $0.allocated })
        #expect(r.candidateCount == 20_000)
        #expect(r.totalAllocated == all.prefix(100).reduce(0) { $0 + $1.allocated })
        // ALL
        params.maxFiles = Int.max
        let rAll = FileListBuilder.build(root: root, partition: part, params: params, search: nil, global: nil, dups: nil, selected: ObjectIdentifier(all[5]), cancel: CancelFlag())!
        #expect(rAll.rows.count == 20_000)
        #expect(rAll.rows.map { $0.allocated } == all.map { $0.allocated })
        #expect(rAll.rows[rAll.selectedRow!] === all[5] || rAll.rows[rAll.selectedRow!].allocated == all[5].allocated)
        // folders included and sorted by name ascending
        params.includeFolders = true
        params.sortKey = "name"; params.sortAscending = true
        let rDirs = FileListBuilder.build(root: root, partition: part, params: params, search: FilterEngine(include: "=folder", exclude: "", matchEntirePath: false), global: nil, dups: nil, selected: nil, cancel: CancelFlag())!
        #expect(rDirs.rows.count == 400)
        #expect(rDirs.rows.first?.name == "dir0")
        #expect(rDirs.rows[1].name == "dir1")
        #expect(rDirs.rows[2].name == "dir2")
        // cancellation
        let c = CancelFlag(); c.cancel()
        #expect(FileListBuilder.build(root: root, partition: part, params: params, search: nil, global: nil, dups: nil, selected: nil, cancel: c) == nil)
    }

    @Test func searchWithinList() {
        let root = makeTree(files: 3000)
        let part = TreePartition(root: root)
        var params = FileListParams()
        params.searchText = "file1?.dat"
        let e = FilterEngine(include: params.searchText, exclude: "", matchEntirePath: false)
        let r = FileListBuilder.build(root: root, partition: part, params: params, search: e, global: nil, dups: nil, selected: nil, cancel: CancelFlag())!
        #expect(r.rows.count == 30)   // file10…file19, 3 copies each
        #expect(r.rows.allSatisfy { $0.name.hasPrefix("file1") && $0.name.count == 10 })
    }

    @Test func duplicateIndex() {
        let tb = TreeBuilder()
        let a = tb.dir("a"), b = tb.dir("b")
        let f1 = tb.file("Photo.JPG", in: a, size: 1000, modified: 10)
        let f2 = tb.file("photo.jpg", in: b, size: 1000, modified: 20)
        let f3 = tb.file("photo.jpg", in: b, size: 1001, modified: 10)
        let f4 = tb.file("other.jpg", in: a, size: 1000, modified: 30)
        let f5 = tb.file("unique.txt", in: a, size: 77)
        let root = tb.finish()
        let part = TreePartition(root: root)
        func counts(_ mode: DuplicateIndex.Mode) -> [ObjectIdentifier: Int] {
            let d = DuplicateIndex.build(root: root, partition: part, mode: mode, cancel: CancelFlag())!
            var out: [ObjectIdentifier: Int] = [:]
            TreeWalk.walkAll(root: root, needPath: false) { n, i, _ in if n.kind == .file { out[ObjectIdentifier(n)] = d.count(at: i) }; return true }
            return out
        }
        let c1 = counts(.nameSize)
        #expect(c1[ObjectIdentifier(f1)] == 2); #expect(c1[ObjectIdentifier(f2)] == 2); #expect(c1[ObjectIdentifier(f3)] == 0); #expect(c1[ObjectIdentifier(f4)] == 0); #expect(c1[ObjectIdentifier(f5)] == 0)
        let c2 = counts(.nameSizeDate)
        #expect(c2[ObjectIdentifier(f1)] == 0); #expect(c2[ObjectIdentifier(f2)] == 0)
        let c3 = counts(.size)
        #expect(c3[ObjectIdentifier(f1)] == 3); #expect(c3[ObjectIdentifier(f2)] == 3); #expect(c3[ObjectIdentifier(f4)] == 3); #expect(c3[ObjectIdentifier(f3)] == 0)
        #expect(DuplicateIndex.build(root: root, partition: part, mode: .off, cancel: CancelFlag()) == nil)
        // duplicates-only list
        var params = FileListParams(); params.dupOnly = true
        let d = DuplicateIndex.build(root: root, partition: part, mode: .nameSize, cancel: CancelFlag())
        let r = FileListBuilder.build(root: root, partition: part, params: params, search: nil, global: nil, dups: d, selected: nil, cancel: CancelFlag())!
        #expect(Set(r.rows.map { ObjectIdentifier($0) }) == [ObjectIdentifier(f1), ObjectIdentifier(f2)])
    }

    /// Set MACTREE_BENCH_NODES (e.g. 5000000) to time a filter pass over a synthetic tree.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MACTREE_BENCH_NODES"] != nil))
    func benchmarkFilterPass() {
        guard let n = ProcessInfo.processInfo.environment["MACTREE_BENCH_NODES"].flatMap(Int.init) else { return }
        let root = makeTree(files: n)
        let part = TreePartition(root: root)
        for text in ["", "*.dat", "file12*", "*.dylib >10m", "file1?3.dat|*.zip !file9*", "=file namelen>5 <today"] {
            let e = text.isEmpty ? nil : FilterEngine(include: text, exclude: "", matchEntirePath: false)
            var params = FileListParams(); params.maxFiles = 1000
            let t0 = Date()
            let r = FileListBuilder.build(root: root, partition: part, params: params, search: e, global: nil, dups: nil, selected: nil, cancel: CancelFlag())!
            print(String(format: "bench %@ nodes=%d rows=%d candidates=%d  %.3fs", "\"\(text)\"", part.total, r.rows.count, r.candidateCount, Date().timeIntervalSince(t0)))
        }
        let t1 = Date()
        _ = DuplicateIndex.build(root: root, partition: part, mode: .nameSize, cancel: CancelFlag())
        print(String(format: "bench dups nameSize %.3fs", Date().timeIntervalSince(t1)))
        let t2 = Date()
        FilterEngine(include: "*.dat >50k", exclude: "", matchEntirePath: true).computeBits(root: root)
        print(String(format: "bench precompute bits (path mode) %.3fs", Date().timeIntervalSince(t2)))
        let t3 = Date()
        var params = FileListParams(); params.maxFiles = Int.max
        let r = FileListBuilder.build(root: root, partition: part, params: params, search: nil, global: nil, dups: nil, selected: nil, cancel: CancelFlag())!
        print(String(format: "bench ALL rows=%d %.3fs", r.rows.count, Date().timeIntervalSince(t3)))
    }
}
