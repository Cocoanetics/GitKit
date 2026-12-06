import Foundation
import CGitKit

/// A standalone index file — `GIT_INDEX_FILE=<path> git …` — that records what
/// a caller last saw of a repository's working tree, without touching the
/// repository's own index or writing objects.
///
/// ``refresh(paths:)`` compares the working tree with the recorded state, then
/// records what changed: each call answers exactly "changed since the last
/// refresh". Unchanged files are recognised by their stat data, as `git
/// status` does, so only files whose stat moved are hashed. Commits, merges
/// and checkouts need no special case: only content and mode count, so a
/// commit changes nothing here and a checkout reports the files it rewrote.
///
/// Like ``Repository``, not thread-safe: confine an instance (and the
/// repository it reads) to one task at a time. To refresh while another
/// task uses the checkout, give the private index a handle of its own
/// (`Repository.open(at:)`); see docs/private-index.md.
public final class PrivateIndex {

    /// One path whose working-tree state differs from the recorded one.
    public typealias Change = PrivateIndexChange

    /// A stamp this close to the time of recording could hide a second
    /// write in the same timestamp tick, so such an entry is recorded
    /// without its size and the next comparison reads its content (git's
    /// racy-clean rule, with a margin for coarse file system clocks).
    public static let racyInterval: TimeInterval = 2

    /// Where the index file lives.
    public let url: URL
    private let repository: Repository
    private let index: OpaquePointer

    /// Opens the index file at `url`, or an empty index when there is none
    /// yet; nothing is written before ``write()`` or ``refresh(paths:)``.
    /// Path case, the executable bit and symbolic links follow the
    /// repository's `core.ignorecase`, `core.filemode` and `core.symlinks`.
    public init(at url: URL, repository: Repository) throws {
        _ = try repository.requireWorkdir()
        var index: OpaquePointer?
        try check(git_index_open(&index, url.path))
        guard let index else { throw Libgit2Error(code: -1, klass: 0, message: "no index at \(url.path)") }
        self.index = index
        self.url = url
        self.repository = repository
        var caps: Int32 = 0
        if try repository.configBool("core.ignorecase", default: false) {
            caps |= GIT_INDEX_CAPABILITY_IGNORE_CASE.rawValue
        }
        if try !repository.configBool("core.filemode", default: true) {
            caps |= GIT_INDEX_CAPABILITY_NO_FILEMODE.rawValue
        }
        if try !repository.configBool("core.symlinks", default: true) {
            caps |= GIT_INDEX_CAPABILITY_NO_SYMLINKS.rawValue
        }
        try check(git_index_set_caps(index, caps))
    }

    deinit {
        git_index_free(index)
    }

    /// The number of recorded paths.
    public var count: Int { git_index_entrycount(index) }

    /// Replaces every entry with `treeish`'s tree — `git read-tree`. Entries
    /// carry no stat data, so the next ``refresh(paths:)`` hashes each file
    /// once and records the stat of those whose content matches.
    public func readTree(_ treeish: String = "HEAD") throws {
        var object: OpaquePointer?
        try check(git_revparse_single(&object, repository.repo, "\(treeish)^{tree}"))
        defer { git_object_free(object) }
        try check(git_index_read_tree(index, object))
    }

    /// The working tree's changes against the recorded state —
    /// `GIT_INDEX_FILE=… git diff-files` plus untracked files, skipping
    /// ignored ones. Reads only; records nothing.
    public func changes(paths: [String] = []) throws -> [Change] {
        try Self.retryingWhileFilesChange { try scan(paths: paths) }.changes
    }

    /// Records the working tree's current state of `paths` (repository-
    /// relative) without writing objects — `git update-index --add --remove
    /// --info-only`: the entry of a missing file, or of one a directory
    /// replaced, is removed. Call ``write()`` to keep it.
    public func record(_ paths: [String]) throws {
        let (seconds, nanoseconds) = Self.racyCutoff()
        for path in paths {
            try Self.retryingWhileFilesChange {
                try check(path.withCString {
                    gitkit_index_record_workdir_path(index, repository.repo, $0, seconds, nanoseconds)
                })
            }
        }
    }

    /// Writes the index file, creating its folder when needed.
    public func write() throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try check(git_index_write(index))
    }

    /// The changes since the last refresh (see ``changes(paths:)``), which
    /// are then recorded and written, so the next call reports only later
    /// ones. Files whose stat moved without a content change are recorded
    /// again silently, so they are not hashed on every call.
    @discardableResult
    public func refresh(paths: [String] = []) throws -> [Change] {
        let scan = try Self.retryingWhileFilesChange { try scan(paths: paths) }
        // Unchanged since the last write: keep the file and its stamp.
        guard !scan.changes.isEmpty || !scan.restamp.isEmpty || !FileManager.default.fileExists(atPath: url.path)
        else { return [] }
        try record(scan.changes.map(\.path) + scan.restamp)
        try write()
        return scan.changes
    }

    /// The index-to-workdir diff: its changes, and the unchanged paths
    /// libgit2 had to hash because their stat data moved.
    private func scan(paths: [String]) throws -> (changes: [Change], restamp: [String]) {
        let copies: [UnsafeMutablePointer<CChar>?] = paths.map { strdup($0) }
        defer { for copy in copies { free(copy) } }
        var mutableCopies = copies
        return try mutableCopies.withUnsafeMutableBufferPointer { buffer in
            var opts = git_diff_options()
            try check(git_diff_options_init(&opts, UInt32(GIT_DIFF_OPTIONS_VERSION)))
            // UInt32(…): the enum's raw type is Int32 on Windows.
            opts.flags = UInt32(GIT_DIFF_INCLUDE_UNTRACKED.rawValue)
                | UInt32(GIT_DIFF_RECURSE_UNTRACKED_DIRS.rawValue)
                // Lists the unchanged files libgit2 hashed, to record their stat.
                | UInt32(GIT_DIFF_INCLUDE_UNMODIFIED.rawValue)
                | UInt32(GIT_DIFF_INCLUDE_TYPECHANGE.rawValue)
                | UInt32(GIT_DIFF_IGNORE_SUBMODULES.rawValue)
            if !paths.isEmpty {
                opts.pathspec = git_strarray(strings: buffer.baseAddress, count: buffer.count)
            }
            var diff: OpaquePointer?
            try check(git_diff_index_to_workdir(&diff, repository.repo, index, &opts))
            defer { git_diff_free(diff) }
            var changes: [Change] = []
            var restamp: [String] = []
            for position in 0..<git_diff_num_deltas(diff) {
                try Task.checkCancellation()
                guard let delta = git_diff_get_delta(diff, position)?.pointee else { continue }
                let path = String(cString: (delta.new_file.path ?? delta.old_file.path)!)
                // A nested repository arrives as one untracked folder; it is
                // not a file to record.
                guard !path.hasSuffix("/") else { continue }
                switch delta.status {
                case GIT_DELTA_MODIFIED: changes.append(Change(path: path, kind: .modified))
                case GIT_DELTA_DELETED: changes.append(Change(path: path, kind: .deleted))
                case GIT_DELTA_UNTRACKED: changes.append(Change(path: path, kind: .untracked))
                case GIT_DELTA_TYPECHANGE: changes.append(Change(path: path, kind: .typeChange))
                case GIT_DELTA_UNMODIFIED:
                    // An id only when libgit2 hashed the file: its stat moved.
                    var id = delta.new_file.id
                    if git_oid_is_zero(&id) == 0 { restamp.append(path) }
                default: continue
                }
            }
            return (changes, restamp)
        }
    }

    /// How often an operation runs again when a file changed under it.
    static let fileChangeRetries = 5

    /// Runs `body` again, after a short pause, while it fails because a
    /// file changed between its stat and its read: one that shrank (libgit2
    /// read fewer bytes than the stat promised) or vanished. Such a file is
    /// being written by someone else — the agent, an editor, a checkout —
    /// and the next attempt sees it settled or reports it as changed.
    @discardableResult
    static func retryingWhileFilesChange<T>(_ body: () throws -> T) throws -> T {
        var attempt = 0
        while true {
            do {
                return try body()
            } catch let error as Libgit2Error where attempt < fileChangeRetries && isFileChange(error) {
                attempt += 1
                Thread.sleep(forTimeInterval: 0.01 * Double(attempt))
            }
        }
    }

    /// The errors libgit2's hashing reports for a file that changed under
    /// it (odb.c `git_odb__hashfd`, futils.c `git_futils_readbuffer_fd`,
    /// and an open that no longer finds the file). `git_odb__hashlink`,
    /// which hashes symbolic links, stats and opens again and returns -1
    /// rather than `GIT_ENOTFOUND`, so its messages count too.
    static func isFileChange(_ error: Libgit2Error) -> Bool {
        switch error.klass {
        case Int32(GIT_ERROR_OS.rawValue):
            return error.code == GIT_ENOTFOUND.rawValue
                || error.message.hasPrefix("error reading file for hashing")
                || error.message.hasPrefix("could not find '")
                || error.message.hasPrefix("failed to read symlink data")
        case Int32(GIT_ERROR_FILESYSTEM.rawValue):
            return error.message.hasPrefix("could not read (expected")
        default:
            return false
        }
    }

    /// Now minus ``racyInterval``, as seconds and nanoseconds.
    private static func racyCutoff() -> (Int64, UInt32) {
        let cutoff = Date().timeIntervalSince1970 - racyInterval
        let seconds = cutoff.rounded(.down)
        return (Int64(seconds), UInt32((cutoff - seconds) * 1_000_000_000))
    }
}

/// One path whose working-tree state differs from the recorded one.
public struct PrivateIndexChange: Sendable, Equatable {
    /// Repository-relative path.
    public let path: String
    public let kind: Kind

    public enum Kind: Sendable, Equatable {
        /// Content (or the executable bit) changed.
        case modified
        /// The recorded file is gone.
        case deleted
        /// A file the index does not record yet: new, or never recorded.
        case untracked
        /// File type flipped, e.g. regular file ↔ symbolic link.
        case typeChange
    }

    public init(path: String, kind: Kind) {
        self.path = path
        self.kind = kind
    }
}
