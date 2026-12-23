// Integration tests that fork the system `git` via `Process` for parity
// checks. Windows has no `/usr/bin/env`, and the swift-android-action's
// MSVC clang doesn't see a stable `git.exe` path either, so gate the
// whole suite to non-Windows. Apple/Linux still cover the integration
// surface.
#if os(macOS) || os(Linux)
import Foundation
import Testing
import CGitKit
@testable import GitKit

@Suite("Repository.add")
struct RepositoryAddTests {

    private let fixtures = TemporaryRepositories()

    private func makeRepo() throws -> URL {
        let dir = try fixtures.directory("RepositoryAddTests-\(UUID().uuidString)")
        try runGit(["init", "-b", "main"], in: dir)
        try runGit(["config", "user.email", "t@e.com"], in: dir)
        try runGit(["config", "user.name", "T"], in: dir)
        return dir
    }

    @discardableResult
    private func runGit(_ args: [String], in dir: URL) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["git"] + args
        p.currentDirectoryURL = dir
        let out = Pipe(); let err = Pipe()
        p.standardOutput = out; p.standardError = err
        try p.run()
        p.waitUntilExit()
        let outStr = String(decoding: (try? out.fileHandleForReading.readToEnd()) ?? Data(),
                            as: UTF8.self)
        if p.terminationStatus != 0 {
            let errStr = String(decoding: (try? err.fileHandleForReading.readToEnd()) ?? Data(),
                                as: UTF8.self)
            throw Failure("git \(args.joined(separator: " ")) failed: \(errStr)")
        }
        return outStr
    }

    private struct Failure: Error, CustomStringConvertible {
        let message: String
        init(_ m: String) { self.message = m }
        var description: String { message }
    }

    @Test("add with empty paths stages everything")
    func addEverything() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("a\n".utf8).write(to: dir.appendingPathComponent("a.txt"))
        try Data("b\n".utf8).write(to: dir.appendingPathComponent("b.txt"))

        try Repository.open(at: dir).add(paths: [])

        let staged = try runGit(["diff", "--cached", "--name-only"], in: dir)
            .split(separator: "\n").map(String.init).sorted()
        #expect(staged == ["a.txt", "b.txt"])
    }

    @Test("add with empty paths commits moved, removed and modified files")
    func addEverythingAfterMoveAndRemoval() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        let oldPath = dir.appendingPathComponent("SKILL.md")
        try Data("---\nname: missioncontrol\n---\nCLI reference\n".utf8).write(to: oldPath)
        try Data("obsolete\n".utf8).write(to: dir.appendingPathComponent("obsolete.txt"))
        try Data("before\n".utf8).write(to: dir.appendingPathComponent("modified.txt"))
        try runGit(["add", "-A"], in: dir)
        try runGit(["-c", "commit.gpgsign=false", "commit", "-qm", "initial"], in: dir)

        let repo = try Repository.open(at: dir)
        let references = dir.appendingPathComponent("skills/missioncontrol/references")
        try FileManager.default.createDirectory(at: references, withIntermediateDirectories: true)
        let newPath = references.appendingPathComponent("mc-cli.md")
        try FileManager.default.moveItem(at: oldPath, to: newPath)
        try Data("CLI reference\n".utf8).write(to: newPath)
        try FileManager.default.removeItem(at: dir.appendingPathComponent("obsolete.txt"))
        try Data("after\n".utf8).write(to: dir.appendingPathComponent("modified.txt"))

        try repo.add(paths: [])
        #expect(try runGit(["diff", "--name-only"], in: dir).isEmpty)
        let commit = try repo.commitDetailed(
            message: "move reference and remove obsolete file", author: nil,
            allowEmpty: false, sign: .noSign)

        #expect(try runGit(["status", "--porcelain"], in: dir).isEmpty)
        let tracked = try runGit(["ls-tree", "-r", "--name-only", commit.sha], in: dir)
            .split(separator: "\n").map(String.init).sorted()
        #expect(tracked == ["modified.txt", "skills/missioncontrol/references/mc-cli.md"])
        #expect(try runGit(["show", "\(commit.sha):modified.txt"], in: dir) == "after\n")
        #expect(try runGit(["show", "\(commit.sha):skills/missioncontrol/references/mc-cli.md"],
                           in: dir) == "CLI reference\n")
    }

    @Test("stage-all reconciles deletions before the additive pass")
    func stageAllReconcilesDeletions() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        let oldPath = dir.appendingPathComponent("old.txt")
        try Data("old\n".utf8).write(to: oldPath)
        try runGit(["add", "old.txt"], in: dir)
        try runGit(["-c", "commit.gpgsign=false", "commit", "-qm", "initial"], in: dir)
        try FileManager.default.removeItem(at: oldPath)
        try Data("new\n".utf8).write(to: dir.appendingPathComponent("new.txt"))

        let repo = try Repository.open(at: dir)
        var index: OpaquePointer?
        try check(git_repository_index(&index, repo.repo))
        defer { git_index_free(index) }
        // Model an additive pass that only adds new files. The tracked
        // update must already have removed the missing entry at this point.
        try Repository.stageAll(index) { index in
            #expect(git_index_get_bypath(index, "old.txt", 0) == nil)
            return git_index_add_bypath(index, "new.txt")
        }
        try check(git_index_write(index))
        let commit = try repo.commitDetailed(
            message: "replace old file", author: nil, allowEmpty: false, sign: .noSign)

        #expect(try runGit(["status", "--porcelain"], in: dir).isEmpty)
        #expect(try runGit(["ls-tree", "-r", "--name-only", commit.sha], in: dir) == "new.txt\n")
    }

    @Test("add with explicit pathspec stages only that path")
    func addOnePath() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("a\n".utf8).write(to: dir.appendingPathComponent("a.txt"))
        try Data("b\n".utf8).write(to: dir.appendingPathComponent("b.txt"))

        try Repository.open(at: dir).add(paths: ["a.txt"])

        let staged = try runGit(["diff", "--cached", "--name-only"], in: dir)
            .split(separator: "\n").map(String.init)
        #expect(staged == ["a.txt"])
    }

    @Test("add with multiple pathspecs stages each")
    func addMultiplePaths() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("a\n".utf8).write(to: dir.appendingPathComponent("a.txt"))
        try Data("b\n".utf8).write(to: dir.appendingPathComponent("b.txt"))
        try Data("c\n".utf8).write(to: dir.appendingPathComponent("c.txt"))

        try Repository.open(at: dir).add(paths: ["a.txt", "c.txt"])

        let staged = try runGit(["diff", "--cached", "--name-only"], in: dir)
            .split(separator: "\n").map(String.init).sorted()
        #expect(staged == ["a.txt", "c.txt"])
    }

    @Test("add then commit produces a commit with only staged paths")
    func addThenCommit() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("a\n".utf8).write(to: dir.appendingPathComponent("a.txt"))
        try Data("b\n".utf8).write(to: dir.appendingPathComponent("b.txt"))

        let repo = try Repository.open(at: dir)
        try repo.add(paths: ["a.txt"])
        let sha = try repo.commitDetailed(
            message: "init", author: nil, allowEmpty: false).sha
        #expect(sha.count == 40)

        // Commit no longer auto-stages, so the tree contains exactly
        // what we asked for — `a.txt` only, `b.txt` left in the
        // worktree as an untracked file.
        let tracked = try runGit(["ls-tree", "-r", "--name-only", "HEAD"], in: dir)
            .split(separator: "\n").map(String.init).sorted()
        #expect(tracked == ["a.txt"])
    }
}
#endif
