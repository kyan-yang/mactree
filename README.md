# MacTree

Fast, open-source macOS disk-space analyzer inspired by [WizTree](https://www.diskanalyzer.com). Built in Swift and AppKit with zero dependencies.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/mactree-dark.png">
  <source media="(prefers-color-scheme: light)" srcset="assets/mactree-light.png">
  <img alt="MacTree" src="assets/mactree-dark.png">
</picture>

## Install

Requires macOS 13+ and Xcode Command Line Tools (`xcode-select --install`). Building from source takes about 30 seconds the first time and about 10 after that, and skips Gatekeeper warnings:

```bash
git clone https://github.com/kyan-yang/mactree.git
cd mactree && ./build.sh --install
```

To update later, run `git pull && ./build.sh --install` (or check **MacTree ▸ Check for Updates…**). An ad-hoc signed Apple Silicon zip is also on [Releases](https://github.com/kyan-yang/mactree/releases) if you prefer not to build (`xattr -cr /Applications/MacTree.app`).

On first launch, click **Open System Settings…** and drag MacTree into the **Full Disk Access** list. On macOS 27.3 and later, enable Full Disk Access for MacTree in Settings instead. Choose **Quit & Reopen** if macOS asks. MacTree isn't signed with an Apple Developer ID, so macOS asks for access again after each update.

## How it works

MacTree reads directories in bulk via `getattrlistbulk(2)` across parallel workers into 96-byte nodes with names in a bump arena—scanning `/Applications` (318k files, 30k folders, 27.5 GB allocated) in ~1.4 s on an Apple M5 with a 0-byte diff against `du -sk`. MacTree caches finished scans on disk (LZ4) and uses FSEvents to mark deleted or modified files. APFS clones are counted in full, as `du` does, so a whole-disk total can exceed the space macOS reports as used. Press `F5` to rescan changed folders and retry any that MacTree couldn’t read. It also supports query filters (`*.mp4 | *.mkv >100m`, `/regex`, size/date predicates) and imports/exports WizTree CSVs.

## License

MIT — see [LICENSE](LICENSE). MacTree is independent; WizTree is a trademark of Antibody Software.
