// Integration tests that fork the system `git` via `Process` for parity
// checks. Windows has no `/usr/bin/env`, and the swift-android-action's
// MSVC clang doesn't see a stable `git.exe` path either, so gate the
// whole suite to non-Windows. Apple/Linux still cover the integration
// surface.
#if os(macOS) || os(Linux)
import Foundation
import Testing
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

    /// The checkout to stage in: the repository's own, or a worktree GitKit linked to it.
    enum Checkout: CaseIterable {
        case primary, linkedWorktree
    }

    // Behavior coverage for #151, which happened in a linked worktree: staging everything
    // includes the removals in either kind of checkout.
    @Test("add with empty paths commits moved, removed and modified files", arguments: Checkout.allCases)
    func addEverythingAfterMoveAndRemoval(in checkout: Checkout) throws {
        defer { fixtures.removeAll() }
        let primary = try makeRepo()
        try Data("---\nname: missioncontrol\n---\nCLI reference\n".utf8)
            .write(to: primary.appendingPathComponent("SKILL.md"))
        try Data("obsolete\n".utf8).write(to: primary.appendingPathComponent("obsolete.txt"))
        try Data("before\n".utf8).write(to: primary.appendingPathComponent("modified.txt"))
        try runGit(["add", "-A"], in: primary)
        try runGit(["-c", "commit.gpgsign=false", "commit", "-qm", "initial"], in: primary)
        let initial = try runGit(["rev-parse", "HEAD"], in: primary)

        let dir: URL
        switch checkout {
        case .primary:
            dir = primary
        case .linkedWorktree:
            dir = fixtures.url("linked")
            try Repository.open(at: primary).worktreeAdd(path: dir, branch: "feature")
        }
        let oldPath = dir.appendingPathComponent("SKILL.md")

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

        if checkout == .linkedWorktree {
            // Only the worktree's own index, branch and files changed.
            #expect(commit.branchName == "feature")
            #expect(try runGit(["rev-parse", "main"], in: primary) == initial)
            #expect(try runGit(["status", "--porcelain"], in: primary).isEmpty)
        }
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
