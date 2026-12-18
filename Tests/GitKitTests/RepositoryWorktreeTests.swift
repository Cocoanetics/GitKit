// Integration tests that fork the system `git` only for fixture setup.
// Windows has no `/usr/bin/env`, and the swift-android-action's MSVC
// clang doesn't see a stable `git.exe` path either, so gate the suite to
// non-Windows.
#if os(macOS) || os(Linux)
import Foundation
import Testing
import CGitKit
@testable import GitKit

@Suite("Repository worktrees")
struct RepositoryWorktreeTests {

    private let fixtures = TemporaryRepositories()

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

    private func makeRepo() throws -> URL {
        let dir = try fixtures.directory("WorktreeTests-\(UUID().uuidString)")
        try runGit(["init", "-b", "main"], in: dir)
        try runGit(["config", "user.email", "t@e.com"], in: dir)
        try runGit(["config", "user.name", "T"], in: dir)
        try Data("v\n".utf8).write(to: dir.appendingPathComponent("a.txt"))
        try runGit(["add", "."], in: dir)
        try runGit(["commit", "-m", "init"], in: dir)
        return dir
    }

    private func makeSubmoduleSource() throws -> URL {
        let dir = try fixtures.directory("WorktreeSubmodule-\(UUID().uuidString)")
        try runGit(["init", "-b", "main"], in: dir)
        try runGit(["config", "user.email", "t@e.com"], in: dir)
        try runGit(["config", "user.name", "T"], in: dir)
        try Data("sub\n".utf8).write(to: dir.appendingPathComponent("sub.txt"))
        try runGit(["add", "."], in: dir)
        try runGit(["commit", "-m", "submodule init"], in: dir)
        return dir
    }

    private func siblingWorktree(of repo: URL) -> URL {
        repo.deletingLastPathComponent()
            .appendingPathComponent("linked-\(UUID().uuidString)")
    }

    private func canonicalPath(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    @Test("add creates branch, list reports metadata, remove deletes directory")
    func addListRemoveRoundTrip() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        let worktree = siblingWorktree(of: dir)
        defer { try? FileManager.default.removeItem(at: worktree) }
        defer { try? FileManager.default.removeItem(at: dir) }

        let repo = try Repository.open(at: dir)
        let head = try repo.resolveOID("HEAD")
        try repo.worktreeAdd(path: worktree, branch: "feature/worktree")

        #expect(FileManager.default.fileExists(atPath: worktree.path))
        #expect(try Repository.open(at: worktree).currentBranch() == "feature/worktree")
        #expect(try repo.localBranches().contains("feature/worktree"))

        let allWorktrees = try repo.worktreeList()
        #expect(allWorktrees.count == 2)
        #expect(canonicalPath(allWorktrees[0].path) == canonicalPath(dir))
        #expect(allWorktrees[0].name == dir.lastPathComponent)
        #expect(allWorktrees[0].head == head)
        #expect(allWorktrees[0].isLocked == false)
        #expect(allWorktrees[0].isPrunable == false)

        let info = try #require(repo.linkedWorktreeList().first)
        #expect(info.name == worktree.lastPathComponent)
        #expect(canonicalPath(info.path) == canonicalPath(worktree))
        #expect(info.head == head)
        #expect(info.isLocked == false)
        #expect(info.isPrunable == false)

        try repo.worktreeRemove(name: info.name)
        #expect(!FileManager.default.fileExists(atPath: worktree.path))
        #expect(try repo.linkedWorktreeList().isEmpty)
        #expect(try repo.worktreeList().count == 1)
    }

    @Test("move preserves dirty files, index, branch and git registration")
    func moveRoundTrip() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        let source = dir.appendingPathComponent("../old-tree").standardizedFileURL
        let target = dir.appendingPathComponent("../new/tree-01").standardizedFileURL
        defer { try? FileManager.default.removeItem(at: source) }
        defer { try? FileManager.default.removeItem(at: target.deletingLastPathComponent()) }
        let repo = try Repository.open(at: dir)
        try repo.worktreeAdd(path: source, branch: "moving")
        try Data("staged".utf8).write(to: source.appendingPathComponent("a.txt"))
        try Repository.open(at: source).add(paths: ["a.txt"])
        try Data("untracked".utf8).write(to: source.appendingPathComponent("saved.txt"))
        let before = try runGit(["status", "--porcelain"], in: source)
        try repo.worktreeMove(name: source.lastPathComponent, to: target)
        #expect(!FileManager.default.fileExists(atPath: source.path))
        #expect(try runGit(["status", "--porcelain"], in: target) == before)
        #expect(try Repository.open(at: target).currentBranch() == "moving")
        let moved = try #require(repo.linkedWorktreeList().first)
        #expect(canonicalPath(moved.path) == canonicalPath(target))
        #expect(try runGit(["worktree", "list", "--porcelain"], in: dir).contains(canonicalPath(target)))
        try repo.worktreeMove(name: source.lastPathComponent, to: source)
        #expect(try runGit(["status", "--porcelain"], in: source) == before)
    }

    @Test("move refuses locked slots and existing destinations")
    func moveRefusesUnsafeTargets() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        let source = siblingWorktree(of: dir)
        let target = siblingWorktree(of: dir)
        defer { try? FileManager.default.removeItem(at: source) }
        defer { try? FileManager.default.removeItem(at: target) }
        let repo = try Repository.open(at: dir)
        try repo.worktreeAdd(path: source, branch: "moving")
        try runGit(["worktree", "lock", source.path], in: dir)
        #expect(throws: (any Error).self) { try repo.worktreeMove(name: source.lastPathComponent, to: target) }
        try runGit(["worktree", "unlock", source.path], in: dir)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        #expect(throws: (any Error).self) { try repo.worktreeMove(name: source.lastPathComponent, to: target) }
        #expect(FileManager.default.fileExists(atPath: source.path))
        #expect(try Repository.open(at: source).currentBranch() == "moving")
    }

    @Test("list reports primary first when opened from linked worktree")
    func listFromLinkedWorktreeReportsPrimaryFirst() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        let worktree = siblingWorktree(of: dir)
        defer { try? FileManager.default.removeItem(at: worktree) }
        defer { try? FileManager.default.removeItem(at: dir) }

        let repo = try Repository.open(at: dir)
        try repo.worktreeAdd(path: worktree, branch: "linked-list")
        try Data("linked\n".utf8).write(to: worktree.appendingPathComponent("linked.txt"))
        try runGit(["add", "."], in: worktree)
        try runGit(["commit", "-m", "linked commit"], in: worktree)

        let mainHead = try runGit(["rev-parse", "HEAD"], in: dir)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let linkedHead = try runGit(["rev-parse", "HEAD"], in: worktree)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let linkedRepo = try Repository.open(at: worktree)
        let infos = try linkedRepo.worktreeList()
        #expect(infos.count == 2)
        #expect(canonicalPath(infos[0].path) == canonicalPath(dir))
        #expect(infos[0].head == mainHead)

        let linkedInfo = try #require(infos.first {
            canonicalPath($0.path) == canonicalPath(worktree)
        })
        #expect(linkedInfo.head == linkedHead)
        #expect(Set(infos.map { canonicalPath($0.path) }).count == infos.count)
    }

    @Test("add can check out an existing branch")
    func addExistingBranch() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        let worktree = siblingWorktree(of: dir)
        defer { try? FileManager.default.removeItem(at: worktree) }
        defer { try? FileManager.default.removeItem(at: dir) }

        try runGit(["branch", "existing"], in: dir)
        let repo = try Repository.open(at: dir)
        try repo.worktreeAdd(path: worktree, branch: "existing")

        #expect(try Repository.open(at: worktree).currentBranch() == "existing")
        let info = try #require(repo.linkedWorktreeList().first)
        try repo.worktreeRemove(name: info.name)
    }

    @Test("remove refuses dirty worktree unless forced")
    func removeDirtyRequiresForce() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        let worktree = siblingWorktree(of: dir)
        defer { try? FileManager.default.removeItem(at: worktree) }
        defer { try? FileManager.default.removeItem(at: dir) }

        let repo = try Repository.open(at: dir)
        try repo.worktreeAdd(path: worktree, branch: "dirty-worktree")
        let info = try #require(repo.linkedWorktreeList().first)

        try Data("local\n".utf8).write(to: worktree.appendingPathComponent("local.txt"))
        #expect(throws: Libgit2Error.self) {
            try repo.worktreeRemove(name: info.name)
        }
        #expect(FileManager.default.fileExists(atPath: worktree.path))

        try repo.worktreeRemove(name: info.name, force: true)
        #expect(!FileManager.default.fileExists(atPath: worktree.path))
        #expect(try repo.linkedWorktreeList().isEmpty)
        #expect(try repo.worktreeList().count == 1)
    }

    @Test("add chooses unique names for duplicate path basenames")
    func addDuplicateBasenames() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        let parent = fixtures.url("WorktreeParents-\(UUID().uuidString)")
        let first = parent.appendingPathComponent("one/wt")
        let second = parent.appendingPathComponent("two/wt")
        try FileManager.default.createDirectory(
            at: first.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: second.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        defer { try? FileManager.default.removeItem(at: dir) }

        let repo = try Repository.open(at: dir)
        try repo.worktreeAdd(path: first, branch: "duplicate-one")
        try repo.worktreeAdd(path: second, branch: "duplicate-two")

        let infos = try repo.linkedWorktreeList()
        let firstInfo = try #require(infos.first { canonicalPath($0.path) == canonicalPath(first) })
        let secondInfo = try #require(infos.first { canonicalPath($0.path) == canonicalPath(second) })
        #expect(firstInfo.name == "wt")
        #expect(secondInfo.name == "wt1")

        try repo.worktreeRemove(name: firstInfo.name)
        try repo.worktreeRemove(name: secondInfo.name)
    }

    @Test("add creates missing leading directories, like git worktree add")
    func addCreatesLeadingDirectories() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        let parent = fixtures.url("WorktreeLeading-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let worktree = parent.appendingPathComponent("x/y/slot")
        defer { try? FileManager.default.removeItem(at: parent) }
        defer { try? FileManager.default.removeItem(at: dir) }

        let repo = try Repository.open(at: dir)
        try repo.worktreeAdd(path: worktree, branch: "leading")

        #expect(FileManager.default.fileExists(atPath: parent.appendingPathComponent("x/y").path))
        #expect(try Repository.open(at: worktree).currentBranch() == "leading")
        #expect(FileManager.default.fileExists(atPath: worktree.appendingPathComponent("a.txt").path))

        let info = try #require(repo.linkedWorktreeList().first)
        try repo.worktreeRemove(name: info.name)
    }

    @Test("a failed add removes the leading directories it created, keeps those that existed")
    func failedAddRemovesCreatedLeadingDirectories() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        let parent = fixtures.url("WorktreeLeading-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        defer { try? FileManager.default.removeItem(at: dir) }
        let repo = try Repository.open(at: dir)

        struct PreparationFailed: Error {}
        #expect(throws: PreparationFailed.self) {
            try repo.worktreeAdd(
                path: parent.appendingPathComponent("x/y/slot"), branch: "prepared",
                preparation: RepositoryPreparation { _ in throw PreparationFailed() })
        }
        #expect(!FileManager.default.fileExists(atPath: parent.appendingPathComponent("x").path))
        #expect(FileManager.default.fileExists(atPath: parent.path))

        // A `..` in the path doesn't make `x/y` beside the `x` it rolls back.
        #expect(throws: PreparationFailed.self) {
            try repo.worktreeAdd(
                path: URL(fileURLWithPath: parent.path + "/x/y/../slot"), branch: "dotted",
                preparation: RepositoryPreparation { _ in throw PreparationFailed() })
        }
        #expect(!FileManager.default.fileExists(atPath: parent.appendingPathComponent("x").path))

        // libgit2's own add failing: `main` is checked out in the primary.
        #expect(throws: Libgit2Error.self) {
            try repo.worktreeAdd(path: parent.appendingPathComponent("x/y/slot"), branch: "main")
        }
        #expect(!FileManager.default.fileExists(atPath: parent.appendingPathComponent("x").path))
        #expect(try repo.linkedWorktreeList().isEmpty)
    }

    @Test("add creates missing branch at an explicit start point")
    func addCreatesBranchAtStartPoint() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        let worktree = siblingWorktree(of: dir)
        defer { try? FileManager.default.removeItem(at: worktree) }
        defer { try? FileManager.default.removeItem(at: dir) }

        let firstCommit = try runGit(["rev-parse", "HEAD"], in: dir)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try Data("v2\n".utf8).write(to: dir.appendingPathComponent("a.txt"))
        try runGit(["commit", "-am", "second"], in: dir)

        let repo = try Repository.open(at: dir)
        try repo.worktreeAdd(
            path: worktree, branch: "from-start-point", startPoint: firstCommit)

        #expect(try Repository.open(at: worktree).currentBranch() == "from-start-point")
        #expect(try repo.resolveOID("from-start-point") == firstCommit)

        let info = try #require(repo.linkedWorktreeList().first)
        try repo.worktreeRemove(name: info.name)
    }

    @Test("add tracks a remote-tracking start point, like git worktree add")
    func addTracksRemoteTrackingStartPoint() throws {
        defer { fixtures.removeAll() }
        let origin = try makeRepo()
        defer { try? FileManager.default.removeItem(at: origin) }

        let clone = origin.deletingLastPathComponent()
            .appendingPathComponent("clone-\(UUID().uuidString)")
        try runGit(["clone", origin.path, clone.path], in: origin.deletingLastPathComponent())
        defer { try? FileManager.default.removeItem(at: clone) }

        let worktree = siblingWorktree(of: clone)
        defer { try? FileManager.default.removeItem(at: worktree) }

        let repo = try Repository.open(at: clone)
        try repo.worktreeAdd(
            path: worktree, branch: "feature-from-origin", startPoint: "origin/main")

        #expect(try Repository.open(at: worktree).currentBranch() == "feature-from-origin")
        #expect(try repo.upstreamBranch(of: "feature-from-origin") == "origin/main")

        let info = try #require(repo.linkedWorktreeList().first)
        try repo.worktreeRemove(name: info.name)
    }

    @Test("prune removes administrative data for worktrees whose directory is gone")
    func pruneRemovesMissingWorktree() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        let worktree = siblingWorktree(of: dir)
        defer { try? FileManager.default.removeItem(at: worktree) }
        defer { try? FileManager.default.removeItem(at: dir) }

        let repo = try Repository.open(at: dir)
        try repo.worktreeAdd(path: worktree, branch: "prune-me")
        let info = try #require(repo.linkedWorktreeList().first)

        try FileManager.default.removeItem(at: worktree)

        let pruned = try repo.worktreePrune()
        #expect(pruned == [info.name])
        #expect(try repo.linkedWorktreeList().isEmpty)
        #expect(try repo.worktreeList().count == 1)
    }

    @Test("prune leaves worktrees with a present directory untouched")
    func pruneLeavesPresentWorktreeAlone() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        let worktree = siblingWorktree(of: dir)
        defer { try? FileManager.default.removeItem(at: worktree) }
        defer { try? FileManager.default.removeItem(at: dir) }

        let repo = try Repository.open(at: dir)
        try repo.worktreeAdd(path: worktree, branch: "keep-me")
        let info = try #require(repo.linkedWorktreeList().first)

        let pruned = try repo.worktreePrune()
        #expect(pruned.isEmpty)
        #expect(try repo.linkedWorktreeList().map(\.name) == [info.name])

        try repo.worktreeRemove(name: info.name)
    }

    @Test("prune leaves a locked worktree's administrative data alone")
    func pruneLeavesLockedWorktreeAlone() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        let worktree = siblingWorktree(of: dir)
        defer { try? FileManager.default.removeItem(at: worktree) }
        defer { try? FileManager.default.removeItem(at: dir) }

        let repo = try Repository.open(at: dir)
        try repo.worktreeAdd(path: worktree, branch: "locked-prune")
        let info = try #require(repo.linkedWorktreeList().first)
        try runGit(["worktree", "lock", worktree.path], in: dir)
        try FileManager.default.removeItem(at: worktree)

        let pruned = try repo.worktreePrune()
        #expect(pruned.isEmpty)
        #expect(try repo.linkedWorktreeList().map(\.name) == [info.name])

        try runGit(["worktree", "unlock", info.name], in: dir)
        try repo.worktreeRemove(name: info.name, force: true)
    }

    @Test("remove refuses checked-out submodules unless forced")
    func removeSubmoduleRequiresForce() throws {
        defer { fixtures.removeAll() }
        let submoduleSource = try makeSubmoduleSource()
        let dir = try makeRepo()
        let worktree = siblingWorktree(of: dir)
        defer { try? FileManager.default.removeItem(at: worktree) }
        defer { try? FileManager.default.removeItem(at: dir) }
        defer { try? FileManager.default.removeItem(at: submoduleSource) }

        try runGit([
            "-c", "protocol.file.allow=always",
            "submodule", "add", submoduleSource.path, "deps/sub"
        ], in: dir)
        try runGit(["commit", "-m", "add submodule"], in: dir)

        let repo = try Repository.open(at: dir)
        try repo.worktreeAdd(path: worktree, branch: "submodule-worktree")
        try runGit([
            "-c", "protocol.file.allow=always",
            "submodule", "update", "--init"
        ], in: worktree)

        let info = try #require(repo.linkedWorktreeList().first)
        #expect(try Repository.open(at: worktree).status().isClean)
        #expect(throws: Libgit2Error.self) {
            try repo.worktreeRemove(name: info.name)
        }
        #expect(FileManager.default.fileExists(atPath: worktree.path))

        try repo.worktreeRemove(name: info.name, force: true)
        #expect(!FileManager.default.fileExists(atPath: worktree.path))
    }
}
extension RepositoryWorktreeTests {

    @Test("a corrupt linked HEAD retains the primary, healthy siblings and broken entry",
          arguments: ["not a ref", "ref: refs/heads/bad name\n"])
    func listSurvivesCorruptLinkedHEAD(contents: String) throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        let repo = try Repository.open(at: dir)
        let head = try repo.resolveOID("HEAD")
        for name in ["a", "b"] {
            try repo.worktreeAdd(path: dir.appendingPathComponent(name), branch: name)
        }
        try contents.write(to: dir.appendingPathComponent(".git/worktrees/b/HEAD"),
                           atomically: true, encoding: .utf8)

        let all = try repo.worktreeList()
        #expect(all.count == 3)
        #expect(all.first?.head == head)
        for entries in [all, try repo.linkedWorktreeList()] {
            #expect(entries.first { $0.name == "a" }?.head == head)
            let broken = try #require(entries.first { $0.name == "b" })
            #expect(broken.head == nil)
            #expect(canonicalPath(broken.path) == canonicalPath(dir.appendingPathComponent("b")))
        }
    }

    @Test("listing and pruning skip only an entry that vanished after enumeration", arguments: [false, true])
    func listedWorktreeDisappears(prune: Bool) throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        let repo = try Repository.open(at: dir)
        for name in ["a", "b", "c"] {
            try repo.worktreeAdd(path: dir.appendingPathComponent(name), branch: name)
        }
        let names = try repo.linkedWorktreeList().map(\.name).sorted()
        #expect(names == ["a", "b", "c"])
        // The very snapshot the production loop consumes, with no scheduler race.
        try FileManager.default.removeItem(at: dir.appendingPathComponent(".git/worktrees/b"))
        if prune {
            try FileManager.default.removeItem(at: dir.appendingPathComponent("c"))
            #expect(try repo.worktreePrune(names: names) == ["c"])
            #expect(try repo.linkedWorktreeList().map(\.name) == ["a"])
        } else {
            #expect(try repo.linkedWorktreeList(names: names).map(\.name) == ["a", "c"])
        }
    }

    @Test("a lookup failure reports its own name, never a seeded sibling error", arguments: [false, true])
    func lookupErrorIsFresh(incomplete: Bool) throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        let repo = try Repository.open(at: dir)
        if incomplete {
            try FileManager.default.createDirectory(
                at: dir.appendingPathComponent(".git/worktrees/broken"), withIntermediateDirectories: true)
        }
        git_error_set_str(Int32(GIT_ERROR_OS.rawValue), "unrelated sibling shallow stat")
        defer { git_error_clear() }
        let error = #expect(throws: Libgit2Error.self) {
            try repo.worktreeRemove(name: "broken")
        }
        #expect(error?.code == (incomplete ? -1 : GIT_ENOTFOUND.rawValue))
        #expect(error?.message.contains("broken") == true)
        #expect(error?.message.contains("lookup") == true)
        #expect(error?.message.contains("unrelated") == false)
    }

    @Test("an unreadable linked HEAD leaves the entry's other metadata available",
          .enabled(if: getuid() != 0, "root bypasses file read permissions"))
    func listSurvivesUnreadableLinkedHEAD() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        let repo = try Repository.open(at: dir)
        try repo.worktreeAdd(path: dir.appendingPathComponent("b"), branch: "b")
        let head = dir.appendingPathComponent(".git/worktrees/b/HEAD")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: head.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: head.path) }
        let entries = try repo.worktreeList()
        #expect(entries.count == 2)
        #expect(entries.first?.head != nil)
        #expect(entries.last?.head == nil)
    }

    @Test("listing and pruning propagate lookup failures other than not-found", arguments: [false, true])
    func incompleteAdminDirectoryStillThrows(prune: Bool) throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        let repo = try Repository.open(at: dir)
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent(".git/worktrees/broken"), withIntermediateDirectories: true)
        let error = #expect(throws: Libgit2Error.self) {
            if prune { _ = try repo.worktreePrune(names: ["broken"]) }
            else { _ = try repo.linkedWorktreeList(names: ["broken"]) }
        }
        #expect(error?.code == -1)
        #expect(error?.message.contains("broken") == true)
    }

    @Test("listing preserves configuration and include-policy failures", arguments: [false, true])
    func linkedOpenFailureStillThrows(denyInclude: Bool) throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        let repo = try Repository.open(at: dir)
        try repo.worktreeAdd(path: dir.appendingPathComponent("b"), branch: "b")
        let config = dir.appendingPathComponent(".git/config")
        let included = dir.appendingPathComponent("included.config")
        try "[test]\nvalue = yes\n".write(to: included, atomically: true, encoding: .utf8)
        let extra = denyInclude
            ? "\n[includeIf \"gitdir:**/worktrees/b\"]\npath = \(included.path)\n"
            : "\n[broken config\n"
        try (String(contentsOf: config, encoding: .utf8) + extra)
            .write(to: config, atomically: true, encoding: .utf8)
        let configuration = OperationConfiguration(levels: [], includePolicy: ConfigIncludePolicy { _ in false })
        for list in [repo.worktreeList, repo.linkedWorktreeList] {
            let error = #expect(throws: Libgit2Error.self) {
                try Repository.withOperationConfiguration(configuration) { try list() }
            }
            #expect(error?.klass == Int32(GIT_ERROR_CONFIG.rawValue))
            if denyInclude { #expect(error?.message.contains("not authorised") == true) }
        }
    }

    @Test("listing and pruning preserve cancellation", arguments: [false, true])
    func enumerationCancellation(prune: Bool) async throws {
        try await Task {
            let temporary = TemporaryRepositories()
            defer { temporary.removeAll() }
            let repo = try Repository.initialize(at: temporary.directory("cancelled"))
            withUnsafeCurrentTask { $0?.cancel() }
            #expect(throws: CancellationError.self) {
                if prune { _ = try repo.worktreePrune(names: ["missing"]) }
                else { _ = try repo.linkedWorktreeList(names: ["missing"]) }
            }
        }.value
    }

    @Test("linked HEAD opens enforce the repository policy and restore it after failure", arguments: [false, true])
    func linkedHEADUsesRepositoryPolicy(installAfterOpening: Bool) throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        let unrestricted = try Repository.open(at: dir)
        try unrestricted.worktreeAdd(path: dir.appendingPathComponent("b"), branch: "b")
        let included = dir.appendingPathComponent("included.config")
        try "[test]\nvalue = yes\n".write(to: included, atomically: true, encoding: .utf8)
        let config = dir.appendingPathComponent(".git/config")
        try (String(contentsOf: config, encoding: .utf8)
             + "\n[includeIf \"gitdir:**/worktrees/b\"]\npath = \(included.path)\n")
            .write(to: config, atomically: true, encoding: .utf8)
        let policy = ConfigIncludePolicy { $0.path != included.path }
        let guarded = try Repository.open(at: dir, includePolicy: installAfterOpening ? nil : policy)
        if installAfterOpening { try guarded.setIncludePolicy(policy) }
        let verify = {
            for list in [guarded.worktreeList, guarded.linkedWorktreeList] {
                let error = #expect(throws: Libgit2Error.self) { try list() }
                #expect(error?.message == "include of '\(included.path)' is not authorised")
                // A failed open must not leave the repository's policy on the thread.
                let entries = try unrestricted.linkedWorktreeList()
                #expect(entries.first?.head != nil)
            }
        }
        try verify()
        let allowing = OperationConfiguration(levels: [], includePolicy: ConfigIncludePolicy { _ in true })
        try Repository.withOperationConfiguration(allowing) { try verify() }
    }

    @Test("linked HEAD opens restore the outer policy after success", arguments: [false, true])
    func linkedHEADRestoresOuterPolicy(installAfterOpening: Bool) throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        let unrestricted = try Repository.open(at: dir)
        try unrestricted.worktreeAdd(path: dir.appendingPathComponent("b"), branch: "b")
        let included = dir.appendingPathComponent("included.config")
        try "[test]\nvalue = yes\n".write(to: included, atomically: true, encoding: .utf8)
        let config = dir.appendingPathComponent(".git/config")
        try (String(contentsOf: config, encoding: .utf8)
             + "\n[includeIf \"gitdir:**/worktrees/b\"]\npath = \(included.path)\n")
            .write(to: config, atomically: true, encoding: .utf8)
        let policy = ConfigIncludePolicy { _ in true }
        let allowed = try Repository.open(at: dir, includePolicy: installAfterOpening ? nil : policy)
        if installAfterOpening { try allowed.setIncludePolicy(policy) }
        let refusing = OperationConfiguration(
            levels: [], includePolicy: ConfigIncludePolicy { $0.path != included.path })
        try Repository.withOperationConfiguration(refusing) {
            for list in [allowed.worktreeList, allowed.linkedWorktreeList] {
                let entries = try list()
                #expect(entries.last?.head != nil)
                let error = #expect(throws: Libgit2Error.self) { try unrestricted.linkedWorktreeList() }
                #expect(error?.message == "include of '\(included.path)' is not authorised")
            }
        }
        #expect(try unrestricted.linkedWorktreeList().first?.head != nil)
    }
}
#endif
