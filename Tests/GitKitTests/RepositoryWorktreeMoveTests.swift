#if os(macOS) || os(Linux)
import Foundation
import Testing
@testable import GitKit

@Suite("Worktree move failure safety")
struct RepositoryWorktreeMoveTests {
    private let fixtures = TemporaryRepositories()

    private func makeRepo() throws -> URL {
        let dir = try fixtures.directory("WorktreeMove-\(UUID().uuidString)")
        let repo = try Repository.initialize(at: dir)
        try repo.configSet("user.name", "Test")
        try repo.configSet("user.email", "test@example.com")
        try Data("initial\n".utf8).write(to: dir.appendingPathComponent("file.txt"))
        try repo.add(paths: ["file.txt"])
        _ = try repo.commitDetailed(message: "initial", author: Signature(name: "Test", email: "test@example.com"),
                                    allowEmpty: false, sign: .noSign)
        return dir
    }

    @Test("move enforces the repository's include policy", arguments: [false, true])
    func preservesIncludePolicy(installAfterOpening: Bool) throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        let source = dir.appendingPathComponent("old")
        let target = dir.appendingPathComponent("new")
        try Repository.open(at: dir).worktreeAdd(path: source, branch: "moving")
        let included = dir.appendingPathComponent("included.config")
        try "[test]\nvalue = yes\n".write(to: included, atomically: true, encoding: .utf8)
        let config = dir.appendingPathComponent(".git/config")
        try (String(contentsOf: config, encoding: .utf8)
             + "\n[includeIf \"gitdir:**/worktrees/old\"]\npath = \(included.path)\n")
            .write(to: config, atomically: true, encoding: .utf8)
        let policy = ConfigIncludePolicy { $0.path != included.path }
        let repo = try Repository.open(at: dir, includePolicy: installAfterOpening ? nil : policy)
        if installAfterOpening { try repo.setIncludePolicy(policy) }
        let error = #expect(throws: Libgit2Error.self) { try repo.worktreeMove(name: "old", to: target) }
        #expect(error?.message == "include of '\(included.path)' is not authorised")
        #expect(FileManager.default.fileExists(atPath: source.path))
        #expect(!FileManager.default.fileExists(atPath: target.path))
    }

    @Test("a failed backlink write restores the checkout and its git file",
          .enabled(if: getuid() != 0, "root bypasses directory write permissions"))
    func unwritableBacklinkRollsBack() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        let repo = try Repository.open(at: dir)
        let source = dir.appendingPathComponent("old")
        let target = dir.appendingPathComponent("new")
        try repo.worktreeAdd(path: source, branch: "moving")
        let gitFile = source.appendingPathComponent(".git")
        let before = try Data(contentsOf: gitFile)
        let admin = dir.appendingPathComponent(".git/worktrees/old")
        let backlink = admin.appendingPathComponent("gitdir")
        let originalBacklink = try Data(contentsOf: backlink)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: admin.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: admin.path) }
        #expect(throws: (any Error).self) { try repo.worktreeMove(name: "old", to: target) }
        #expect(!FileManager.default.fileExists(atPath: target.path))
        #expect(try Data(contentsOf: gitFile) == before)
        #expect(try Data(contentsOf: backlink) == originalBacklink)
        #expect(try Repository.open(at: source).currentBranch() == "moving")
        let restored = try #require(repo.linkedWorktreeList().first)
        #expect(restored.path.resolvingSymlinksInPath().path == source.resolvingSymlinksInPath().path)
    }
}
#endif
