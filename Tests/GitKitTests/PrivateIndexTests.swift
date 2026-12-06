// Integration tests that fork the system `git` via `Process` to build
// fixtures and read the real index — gated to Apple/Linux like the other
// parity suites.
#if os(macOS) || os(Linux)
import Foundation
import Testing
@testable import GitKit

@Suite("Private index")
struct PrivateIndexTests {

    private let fixtures = TemporaryRepositories()

    /// A repository with `a.txt` and `b.txt` committed on `main`, and a
    /// `side` branch that changes `a.txt`, deletes `b.txt` and adds `c.txt`.
    private func makeRepo() throws -> URL {
        let dir = try fixtures.directory("PrivateIndexTests-\(UUID().uuidString)")
        try git(["init", "-b", "main"], in: dir)
        try git(["config", "user.email", "t@e.com"], in: dir)
        try git(["config", "user.name", "T"], in: dir)
        try write("alpha\n", to: "a.txt", in: dir)
        try write("bravo\n", to: "b.txt", in: dir)
        try git(["add", "-A"], in: dir)
        try git(["commit", "-q", "-m", "initial"], in: dir)
        try git(["checkout", "-q", "-b", "side"], in: dir)
        try write("alpha on side\n", to: "a.txt", in: dir)
        try git(["rm", "-q", "b.txt"], in: dir)
        try write("charlie\n", to: "c.txt", in: dir)
        try git(["add", "-A"], in: dir)
        try git(["commit", "-q", "-m", "side"], in: dir)
        try git(["checkout", "-q", "main"], in: dir)
        return dir
    }

    private func write(_ text: String, to path: String, in dir: URL) throws {
        try Data(text.utf8).write(to: dir.appendingPathComponent(path))
    }

    @discardableResult
    private func git(_ args: [String], in dir: URL, index: URL? = nil) throws -> String {
        let process = Process()
        if let index {
            process.environment = ProcessInfo.processInfo.environment.merging(["GIT_INDEX_FILE": index.path]) { $1 }
        }
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git"] + args
        process.currentDirectoryURL = dir
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        let output = String(decoding: (try? out.fileHandleForReading.readToEnd()) ?? Data(), as: UTF8.self)
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            let message = String(decoding: (try? err.fileHandleForReading.readToEnd()) ?? Data(), as: UTF8.self)
            throw Failure("git \(args.joined(separator: " ")) failed: \(message)")
        }
        return output
    }

    private struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    /// A private index seeded from HEAD and refreshed once, so it holds the
    /// working tree as it is now.
    private func seeded(_ dir: URL) throws -> PrivateIndex {
        let index = try PrivateIndex(at: fixtures.url("private-\(UUID().uuidString)/index"),
                                     repository: try Repository.open(at: dir))
        try index.readTree()
        try index.refresh()
        return index
    }

    @Test("the first refresh reports the working tree's changes against the tree, the next one nothing")
    func firstRefresh() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        try write("alpha edited\n", to: "a.txt", in: dir)
        try FileManager.default.removeItem(at: dir.appendingPathComponent("b.txt"))
        try write("new\n", to: "new.txt", in: dir)
        let index = try PrivateIndex(at: fixtures.url("private/index"), repository: try Repository.open(at: dir))
        try index.readTree()

        #expect(try index.refresh() == [
            .init(path: "a.txt", kind: .modified),
            .init(path: "b.txt", kind: .deleted),
            .init(path: "new.txt", kind: .untracked)
        ])
        #expect(try index.refresh().isEmpty)
        #expect(index.count == 2)
    }

    @Test("a file edited again while already dirty is reported again, also within the same second")
    func editAgain() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        try write("alpha 1\n", to: "a.txt", in: dir)
        let index = try seeded(dir)

        // Same size, immediately: only the racy rule can tell.
        try write("alpha 2\n", to: "a.txt", in: dir)
        #expect(try index.refresh() == [.init(path: "a.txt", kind: .modified)])
        try write("alpha 3\n", to: "a.txt", in: dir)
        #expect(try index.refresh() == [.init(path: "a.txt", kind: .modified)])
        #expect(try index.refresh().isEmpty)
    }

    @Test("reverting a dirty file is a change; committing it is not")
    func revertAndCommit() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        try write("alpha edited\n", to: "a.txt", in: dir)
        let index = try seeded(dir)

        try git(["checkout", "--", "a.txt"], in: dir)
        #expect(try index.refresh() == [.init(path: "a.txt", kind: .modified)])

        try write("bravo edited\n", to: "b.txt", in: dir)
        #expect(try index.refresh() == [.init(path: "b.txt", kind: .modified)])
        try git(["commit", "-q", "-am", "edit b"], in: dir)
        #expect(try index.refresh().isEmpty)
    }

    @Test("a checkout reports the files it rewrote, removed and added")
    func headMoves() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        let index = try seeded(dir)

        try git(["checkout", "-q", "side"], in: dir)
        #expect(try index.refresh() == [
            .init(path: "a.txt", kind: .modified),
            .init(path: "b.txt", kind: .deleted),
            .init(path: "c.txt", kind: .untracked)
        ])
        try git(["checkout", "-q", "main"], in: dir)
        #expect(try index.refresh() == [
            .init(path: "a.txt", kind: .modified),
            .init(path: "b.txt", kind: .untracked),
            .init(path: "c.txt", kind: .deleted)
        ])
    }

    @Test("a touched file is not a change, and its new stat is recorded")
    func touch() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        let index = try seeded(dir)
        let file = dir.appendingPathComponent("a.txt").path
        let later = Date().addingTimeInterval(60)
        try FileManager.default.setAttributes([.modificationDate: later], ofItemAtPath: file)

        #expect(try index.changes().isEmpty)
        #expect(try index.refresh().isEmpty)
        #expect(try index.refresh().isEmpty)
    }

    @Test("neither the repository's index nor its object database changes")
    func leavesRepositoryAlone() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        try write("staged\n", to: "a.txt", in: dir)
        try git(["add", "a.txt"], in: dir)
        try write("unstaged\n", to: "a.txt", in: dir)
        try write("brand new content\n", to: "new.txt", in: dir)
        let realIndex = try Data(contentsOf: dir.appendingPathComponent(".git/index"))
        let objects = try git(["count-objects", "-v"], in: dir)

        let index = try seeded(dir)
        try write("edited again\n", to: "new.txt", in: dir)
        #expect(try index.refresh() == [.init(path: "new.txt", kind: .modified)])

        #expect(try Data(contentsOf: dir.appendingPathComponent(".git/index")) == realIndex)
        #expect(try git(["count-objects", "-v"], in: dir) == objects)
        #expect(try git(["diff", "--cached", "--name-only"], in: dir) == "a.txt\n")
    }

    @Test("a reopened index continues where the written one stopped")
    func reopen() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        let url = fixtures.url("private/index")
        let repository = try Repository.open(at: dir)
        do {
            let index = try PrivateIndex(at: url, repository: repository)
            try index.readTree()
            try index.refresh()
        }
        try write("alpha edited\n", to: "a.txt", in: dir)

        let reopened = try PrivateIndex(at: url, repository: repository)
        #expect(reopened.count == 2)
        #expect(try reopened.refresh() == [.init(path: "a.txt", kind: .modified)])
    }

    @Test("paths limit both the comparison and what is recorded")
    func pathspec() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        let index = try seeded(dir)
        try write("alpha edited\n", to: "a.txt", in: dir)
        try write("bravo edited\n", to: "b.txt", in: dir)

        #expect(try index.refresh(paths: ["a.txt"]) == [.init(path: "a.txt", kind: .modified)])
        #expect(try index.refresh() == [.init(path: "b.txt", kind: .modified)])
    }

    @Test("entries seeded from the tree get their stat once outside the racy interval, so they are not hashed again")
    func restamp() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        let url = fixtures.url("private/index")
        let index = try PrivateIndex(at: url, repository: try Repository.open(at: dir))
        try index.readTree()
        try index.refresh()
        // Just written: racy, so recorded without a size.
        #expect(try git(["ls-files", "--debug"], in: dir, index: url).contains("size: 0\t"))

        Thread.sleep(forTimeInterval: PrivateIndex.racyInterval + 0.2)
        #expect(try index.refresh().isEmpty)
        let debug = try git(["ls-files", "--debug"], in: dir, index: url)
        #expect(!debug.contains("size: 0\t"))
        #expect(debug.contains("size: 6\t"))
    }

    @Test("record removes the entry of a deleted file and adds a new one")
    func recordPaths() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        let index = try seeded(dir)
        try FileManager.default.removeItem(at: dir.appendingPathComponent("a.txt"))
        try write("new\n", to: "new.txt", in: dir)

        try index.record(["a.txt", "new.txt", "never-existed.txt"])
        #expect(try index.changes().isEmpty)
        #expect(index.count == 2)
    }

    @Test("a file replaced by a directory is recorded as removed, and the directory's files as added")
    func fileBecomesDirectory() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        let index = try seeded(dir)
        try FileManager.default.removeItem(at: dir.appendingPathComponent("a.txt"))
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent("a.txt"), withIntermediateDirectories: false)
        try write("nested\n", to: "a.txt/inner.txt", in: dir)

        #expect(try index.refresh() == [
            .init(path: "a.txt", kind: .deleted),
            .init(path: "a.txt/inner.txt", kind: .untracked)
        ])
        #expect(try index.refresh().isEmpty)
        #expect(try git(["ls-files"], in: dir, index: index.url) == "a.txt/inner.txt\nb.txt\n")

        try index.record(["a.txt"])
        #expect(try index.changes().isEmpty)
    }
}
#endif
