// The situations a private index meets in an agent's checkout: a linked
// worktree, a held index lock, a second handle at work, eol conversion and
// clean filters, symbolic links and type changes. Every recorded entry is
// checked against what git itself records for the same files.
#if os(macOS) || os(Linux)
import Foundation
import Testing
@testable import GitKit

extension PrivateIndexTests {

    /// Checks that the private index records each path as `GIT_INDEX_FILE=…
    /// git update-index --add --info-only` does, and that each regular
    /// file's id is `git hash-object`'s (filters applied).
    func expectMatchesGit(_ index: PrivateIndex, in dir: URL,
                          sourceLocation: SourceLocation = #_sourceLocation) throws {
        let recorded = try git(["ls-files", "-s"], in: dir, index: index.url)
        let paths = recorded.split(separator: "\n").map { String($0.split(separator: "\t")[1]) }
        let reference = fixtures.url("reference-\(UUID().uuidString)")
        try git(["update-index", "--add", "--info-only", "--"] + paths, in: dir, index: reference)
        #expect(recorded == (try git(["ls-files", "-s"], in: dir, index: reference)),
                sourceLocation: sourceLocation)
        for line in recorded.split(separator: "\n") {
            let fields = line.split(separator: "\t")[0].split(separator: " ")
            guard fields[0].hasPrefix("100") else { continue }
            let path = String(line.split(separator: "\t")[1])
            #expect(String(fields[1]) + "\n" == (try git(["hash-object", "--", path], in: dir)),
                    "\(path)", sourceLocation: sourceLocation)
        }
    }

    /// The bytes of the files that must not change, keyed by path.
    private func snapshot(_ files: [URL]) throws -> [String: Data] {
        try Dictionary(uniqueKeysWithValues: files.map { ($0.path, try Data(contentsOf: $0)) })
    }

    @Test("in a linked worktree, only that worktree's files count, and neither real index nor the objects change")
    func linkedWorktree() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        let worktree = fixtures.url("linked")
        try git(["worktree", "add", "-q", worktree.path, "side"], in: dir)
        let untouched = [dir.appendingPathComponent(".git/index"),
                         dir.appendingPathComponent(".git/worktrees/linked/index")]
        let before = try snapshot(untouched)
        let objects = try git(["count-objects", "-v"], in: dir)
        try write("main edit\n", to: "a.txt", in: dir)
        try write("main only\n", to: "main-new.txt", in: dir)
        try write("charlie edited\n", to: "c.txt", in: worktree)
        try write("linked only\n", to: "linked-new.txt", in: worktree)

        let index = try seeded(worktree)
        #expect(try git(["ls-files"], in: worktree, index: index.url) == "a.txt\nc.txt\nlinked-new.txt\n")
        try expectMatchesGit(index, in: worktree)
        try write("charlie again\n", to: "c.txt", in: worktree)
        try write("main again\n", to: "a.txt", in: dir)
        #expect(try index.refresh() == [.init(path: "c.txt", kind: .modified)])

        #expect(try snapshot(untouched) == before)
        #expect(try git(["count-objects", "-v"], in: dir) == objects)
    }

    @Test("a held index.lock neither fails nor blocks any operation, and stays as it was")
    func heldIndexLock() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        let lock = dir.appendingPathComponent(".git/index.lock")
        let realIndex = dir.appendingPathComponent(".git/index")
        let before = try snapshot([realIndex])
        try Data("held by git add\n".utf8).write(to: lock)

        let index = try PrivateIndex(at: fixtures.url("private/index"), repository: try Repository.open(at: dir))
        try index.readTree()
        try write("alpha edited\n", to: "a.txt", in: dir)
        #expect(try index.changes() == [.init(path: "a.txt", kind: .modified)])
        #expect(try index.refresh() == [.init(path: "a.txt", kind: .modified)])
        try write("new\n", to: "new.txt", in: dir)
        try index.record(["new.txt"])
        try index.write()
        #expect(try index.refresh().isEmpty)

        #expect(try Data(contentsOf: lock) == Data("held by git add\n".utf8))
        #expect(try snapshot([realIndex]) == before)
        #expect(!FileManager.default.fileExists(atPath: index.url.path + ".lock"))
    }

    /// Errors and failed checks of the threads in ``concurrentHandles()``.
    private final class Problems: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ item: String) {
            lock.lock(); defer { lock.unlock() }
            items.append(item)
        }
        var all: [String] {
            lock.lock(); defer { lock.unlock() }
            return items
        }
    }

    @Test("refreshes on one handle while another handle stages and commits leave both sides correct")
    func concurrentHandles() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        let url = fixtures.url("private/index")
        let problems = Problems()
        let commits = 8

        DispatchQueue.concurrentPerform(iterations: 2) { thread in
            do {
                // Each thread opens its own handle: libgit2 handles are not
                // safe to share between threads.
                let repository = try Repository.open(at: dir)
                if thread == 0 {
                    let index = try PrivateIndex(at: url, repository: repository)
                    try index.readTree()
                    for _ in 0..<40 { try index.refresh() }
                } else {
                    for number in 0..<commits {
                        try Data("file \(number)\n".utf8).write(to: dir.appendingPathComponent("n\(number).txt"))
                        try Data("alpha \(number)\n".utf8).write(to: dir.appendingPathComponent("a.txt"))
                        try repository.add(paths: ["n\(number).txt", "a.txt"])
                        _ = try repository.commitDetailed(
                            message: "commit \(number)", author: Signature(name: "T", email: "t@e.com"),
                            allowEmpty: false, sign: .noSign)
                        let status = try repository.status()
                        if !status.isClean { problems.add("status after commit \(number): \(status.entries)") }
                    }
                }
            } catch {
                problems.add("thread \(thread): \(error)")
            }
        }

        #expect(problems.all.isEmpty)
        #expect(try git(["rev-list", "--count", "HEAD"], in: dir) == "\(commits + 1)\n")
        #expect(try git(["status", "--porcelain"], in: dir).isEmpty)
        let index = try PrivateIndex(at: url, repository: try Repository.open(at: dir))
        try index.refresh()
        #expect(try index.changes().isEmpty)
        #expect(index.count == 2 + commits)
        try expectMatchesGit(index, in: dir)
    }

    @Test("a file or symbolic link that shrinks or vanishes while it is hashed is retried; other errors are not")
    func fileChangeRetries() throws {
        let shrank = Libgit2Error(code: -1, klass: Int32(GIT_ERROR_OS.rawValue),
                                  message: "error reading file for hashing")
        let shrankFiltered = Libgit2Error(code: -1, klass: Int32(GIT_ERROR_FILESYSTEM.rawValue),
                                          message: "could not read (expected 12 bytes, read 0)")
        let vanished = Libgit2Error(code: GIT_ENOTFOUND.rawValue, klass: Int32(GIT_ERROR_OS.rawValue),
                                    message: "could not find 'a.txt' to open")
        // git_odb__hashlink: a link removed or replaced before its own lstat,
        // readlink or open.
        let linkGone = Libgit2Error(code: -1, klass: Int32(GIT_ERROR_OS.rawValue),
                                    message: "could not find 'b.txt' to stat")
        let linkUnreadable = Libgit2Error(code: -1, klass: Int32(GIT_ERROR_OS.rawValue),
                                          message: "failed to read symlink data for 'b.txt'")
        let other = Libgit2Error(code: -1, klass: Int32(GIT_ERROR_INDEX.rawValue), message: "corrupt index")

        for error in [shrank, shrankFiltered, vanished, linkGone, linkUnreadable] {
            var calls = 0
            let result = try PrivateIndex.retryingWhileFilesChange {
                calls += 1
                if calls < 3 { throw error }
                return "settled"
            }
            #expect(result == "settled")
            #expect(calls == 3)
        }

        var calls = 0
        #expect(throws: Libgit2Error.self) {
            try PrivateIndex.retryingWhileFilesChange { calls += 1; throw other }
        }
        #expect(calls == 1)

        calls = 0
        #expect(throws: Libgit2Error.self) {
            try PrivateIndex.retryingWhileFilesChange { calls += 1; throw shrank }
        }
        #expect(calls == PrivateIndex.fileChangeRetries + 1)
    }

    @Test("CRLF checkouts (eol=crlf, text=auto with autocrlf) are unchanged and recorded with git's ids",
          arguments: [("*.txt text eol=crlf\n", "false"), ("* text=auto\n", "true")])
    func lineEndings(attributes: String, autocrlf: String) throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        try git(["config", "core.autocrlf", autocrlf], in: dir)
        try write(attributes, to: ".gitattributes", in: dir)
        try git(["add", ".gitattributes"], in: dir)
        try git(["commit", "-q", "-m", "attributes"], in: dir)
        try FileManager.default.removeItem(at: dir.appendingPathComponent("a.txt"))
        try git(["checkout", "--", "a.txt"], in: dir)
        #expect(try Data(contentsOf: dir.appendingPathComponent("a.txt")) == Data("alpha\r\n".utf8))

        let index = try seeded(dir)
        #expect(try index.refresh().isEmpty)
        try index.record(["a.txt", "b.txt"])
        #expect(try index.changes().isEmpty)
        try expectMatchesGit(index, in: dir)
        #expect(try git(["ls-files", "-s", "a.txt"], in: dir, index: index.url)
            .contains(try git(["rev-parse", "HEAD:a.txt"], in: dir).dropLast()))

        try write("alpha edited\r\n", to: "a.txt", in: dir)
        #expect(try index.refresh() == [.init(path: "a.txt", kind: .modified)])
        try expectMatchesGit(index, in: dir)
    }

    @Test("a file whose clean filter rewrites it (LFS-style) is unchanged, and recorded as the cleaned blob")
    func cleanFilter() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        let name = "pointer-\(UUID().uuidString)"
        // git's side of the same filter, for the commit and for hash-object.
        try git(["config", "filter.\(name).clean", "tr a-z A-Z"], in: dir)
        try git(["config", "filter.\(name).smudge", "tr A-Z a-z"], in: dir)
        try GitFilters.register(name: name, clean: { _, input in
            Data(String(decoding: input, as: UTF8.self).uppercased().utf8)
        }, smudge: { _, input in
            Data(String(decoding: input, as: UTF8.self).lowercased().utf8)
        })
        defer { try? GitFilters.unregister(name: name) }
        try write("*.bin filter=\(name)\n", to: ".gitattributes", in: dir)
        try write("large payload\n", to: "asset.bin", in: dir)
        try git(["add", ".gitattributes", "asset.bin"], in: dir)
        try git(["commit", "-q", "-m", "asset"], in: dir)
        #expect(try git(["cat-file", "-p", "HEAD:asset.bin"], in: dir) == "LARGE PAYLOAD\n")

        let index = try seeded(dir)
        #expect(try index.refresh().isEmpty)
        try index.record(["asset.bin"])
        #expect(try index.changes().isEmpty)
        try expectMatchesGit(index, in: dir)

        try write("other payload\n", to: "asset.bin", in: dir)
        #expect(try index.refresh() == [.init(path: "asset.bin", kind: .modified)])
        try expectMatchesGit(index, in: dir)
    }

    @Test("file to symbolic link and back are type changes, recorded as git records them")
    func symbolicLinks() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        let index = try seeded(dir)
        let file = dir.appendingPathComponent("b.txt")

        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(atPath: file.path, withDestinationPath: "a.txt")
        #expect(try index.refresh() == [.init(path: "b.txt", kind: .typeChange)])
        #expect(try index.refresh().isEmpty)
        #expect(try git(["ls-files", "-s", "b.txt"], in: dir, index: index.url).hasPrefix("120000 "))
        try expectMatchesGit(index, in: dir)

        // A link whose target changes is a modification.
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(atPath: file.path, withDestinationPath: "missing.txt")
        #expect(try index.refresh() == [.init(path: "b.txt", kind: .modified)])
        try expectMatchesGit(index, in: dir)

        try FileManager.default.removeItem(at: file)
        try write("bravo\n", to: "b.txt", in: dir)
        #expect(try index.refresh() == [.init(path: "b.txt", kind: .typeChange)])
        #expect(try index.refresh().isEmpty)
        try expectMatchesGit(index, in: dir)
    }

    @Test("a directory replaced by a file is recorded as the directory's files removed and the file added")
    func directoryBecomesFile() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("d"), withIntermediateDirectories: false)
        try write("one\n", to: "d/one.txt", in: dir)
        try write("two\n", to: "d/two.txt", in: dir)
        let index = try seeded(dir)
        #expect(index.count == 4)

        try FileManager.default.removeItem(at: dir.appendingPathComponent("d"))
        try write("now a file\n", to: "d", in: dir)
        #expect(try index.refresh() == [
            .init(path: "d", kind: .untracked),
            .init(path: "d/one.txt", kind: .deleted),
            .init(path: "d/two.txt", kind: .deleted)
        ])
        #expect(try index.refresh().isEmpty)
        #expect(try git(["ls-files"], in: dir, index: index.url) == "a.txt\nb.txt\nd\n")
        try expectMatchesGit(index, in: dir)
    }

    @Test("recorded entries match git's for nested, executable, empty and binary files")
    func hashObjectEquality() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent("deep/er"), withIntermediateDirectories: true)
        try write("nested\n", to: "deep/er/file.txt", in: dir)
        try write("#!/bin/sh\necho hi\n", to: "run.sh", in: dir)
        try FileManager.default.setAttributes([.posixPermissions: 0o755],
                                              ofItemAtPath: dir.appendingPathComponent("run.sh").path)
        try write("", to: "empty", in: dir)
        try Data([0, 1, 2, 255, 13, 10, 0]).write(to: dir.appendingPathComponent("blob.bin"))
        try write("alpha edited\n", to: "a.txt", in: dir)

        let index = try seeded(dir)
        #expect(try git(["ls-files", "-s", "run.sh"], in: dir, index: index.url).hasPrefix("100755 "))
        try expectMatchesGit(index, in: dir)
        try index.record(["a.txt", "b.txt", "blob.bin", "deep/er/file.txt", "empty", "run.sh"])
        try expectMatchesGit(index, in: dir)
    }
}
#endif
