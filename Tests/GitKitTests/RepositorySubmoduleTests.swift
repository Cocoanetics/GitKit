// Integration tests that fork the system `git` only for fixture setup.
// Windows has no `/usr/bin/env`, and the swift-android-action's MSVC
// clang doesn't see a stable `git.exe` path either, so gate the suite to
// non-Windows.
#if os(macOS) || os(Linux)
import Foundation
import Testing
import CGitKit
@testable import GitKit

@Suite("Repository submodule sync", .serialized)
struct RepositorySubmoduleTests {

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

    private func makeRepo(name: String) throws -> URL {
        let dir = try fixtures.directory("\(name)-\(UUID().uuidString)")
        try runGit(["init", "-b", "main"], in: dir)
        try runGit(["config", "user.email", "t@e.com"], in: dir)
        try runGit(["config", "user.name", "T"], in: dir)
        try Data("v\n".utf8).write(to: dir.appendingPathComponent("a.txt"))
        try runGit(["add", "."], in: dir)
        try runGit(["commit", "-m", "init"], in: dir)
        return dir
    }

    /// Builds `outer/middle-sub/inner-sub` — a superproject with a
    /// submodule that itself has a submodule — and checks both levels
    /// out, matching the "nested test repositories" scenario the sync
    /// implementation has to resolve relative/local `file` URLs for.
    private func makeNestedFixture() throws -> (outer: URL, innermostSource: URL, cleanup: () -> Void) {
        let innermost = try makeRepo(name: "Innermost")
        let middle = try makeRepo(name: "Middle")
        let outer = try makeRepo(name: "Outer")

        try runGit([
            "-c", "protocol.file.allow=always",
            "submodule", "add", innermost.path, "inner-sub"
        ], in: middle)
        try runGit(["commit", "-m", "add inner-sub"], in: middle)

        try runGit([
            "-c", "protocol.file.allow=always",
            "submodule", "add", middle.path, "middle-sub"
        ], in: outer)
        try runGit(["commit", "-m", "add middle-sub"], in: outer)
        try runGit([
            "-c", "protocol.file.allow=always",
            "submodule", "update", "--init", "--recursive"
        ], in: outer)

        let cleanup = {
            try? FileManager.default.removeItem(at: innermost)
            try? FileManager.default.removeItem(at: middle)
            try? FileManager.default.removeItem(at: outer)
        }
        return (outer, innermost, cleanup)
    }

    @Test("relative local origins resolve against the owning workdir; other origins keep their URL form", arguments: [
        ("../remotes/super.git", "../remotes/sub.git", true),
        ("./remotes/super.git", "remotes/sub.git", true),
        ("remotes/super.git", "remotes/sub.git", true),
        ("./mirrors/team:archive/super.git", "mirrors/team:archive/sub.git", true),
        ("mirrors/team:archive/super.git", "mirrors/team:archive/sub.git", true),
        ("../mirrors/team:archive/super.git", "../mirrors/team:archive/sub.git", true),
        ("ssh://git@example.com/remotes/super.git", "ssh://git@example.com/remotes/sub.git", false),
        ("https://example.com/remotes/super.git", "https://example.com/remotes/sub.git", false),
        ("git@example.com:remotes/super.git", "git@example.com:remotes/sub.git", false),
        ("git@example.com:mirrors/team:archive/super.git", "git@example.com:mirrors/team:archive/sub.git", false),
        ("file://localhost/remotes/super.git", "file://localhost/remotes/sub.git", false),
        ("file:///remotes/super.git", "file:///remotes/sub.git", false),
        ("file:///remotes/super.git/", "file:///remotes/sub.git", false),
        ("file:///remote%20dir/super.git", "file:///remote%20dir/sub.git", false),
        ("file:///super.git", "file:///sub.git", false),
        ("file:///C:/remotes/super.git", "file:///C:/remotes/sub.git", false),
        ("/remotes/super.git", "/remotes/sub.git", false),
        ("C:/remotes/super.git", "C:/remotes/sub.git", false),
        ("C:remotes/super.git", "C:remotes/sub.git", false)
    ])
    func resolveURLAgainstOwningWorkdir(origin: String, expected: String, relativeToWorkdir: Bool) throws {
        defer { fixtures.removeAll() }
        let work = try makeRepo(name: "ResolveSubmoduleURL").resolvingSymlinksInPath()
        try runGit(["remote", "add", "origin", origin], in: work)
        let repo = try Repository.open(at: work)
        var result = git_buf()
        defer { git_buf_dispose(&result) }
        try check(git_submodule_resolve_url(&result, repo.repo, "../sub.git"))
        let resolved = String(cString: try #require(result.ptr))
        if relativeToWorkdir {
            try #require(resolved.hasPrefix("/"))
            let destination = URL(fileURLWithPath: resolved).standardizedFileURL
            let owningWorkdir = try #require(repo.workdirURL)
            #expect(destination.path == owningWorkdir.appendingPathComponent(expected).standardizedFileURL.path)
        } else {
            #expect(resolved == expected)
        }
    }

    @Test("sync after a branch switch fetches a new pin from a changed relative URL", arguments: [false, true])
    func syncChangedRelativeURLBeforeFetch(fileURLOrigin: Bool) throws {
        defer { fixtures.removeAll() }
        let project = try fixtures.directory("RelativeSubmoduleURL").resolvingSymlinksInPath()
        let origin = project.appendingPathComponent("origin.git", isDirectory: true)
        let oldRemote = project.appendingPathComponent("sub.git")
        let newRemote = project.appendingPathComponent("sub-new.git")
        let subSource = try makeRepo(name: "MovedSubmoduleSource")
        try runGit(["clone", "--bare", subSource.path, oldRemote.path], in: project)
        try runGit(["clone", "--bare", oldRemote.path, newRemote.path], in: project)
        try runGit(["commit", "--allow-empty", "-m", "pin only at new location"], in: subSource)
        try runGit(["push", newRemote.path, "main"], in: subSource)
        let newPin = try Repository.open(at: subSource).resolveOID("HEAD")
        #expect(throws: Libgit2Error.self) { try Repository.open(at: oldRemote).resolveOID(newPin) }

        let superSource = try makeRepo(name: "MovedSuperprojectSource")
        try runGit(["-c", "protocol.file.allow=always", "submodule", "add",
                    oldRemote.path, "middle-sub"], in: superSource)
        try runGit(["config", "--file", ".gitmodules", "submodule.middle-sub.url", "../sub.git"], in: superSource)
        try runGit(["add", ".gitmodules"], in: superSource)
        try runGit(["commit", "-m", "add submodule"], in: superSource)
        try runGit(["checkout", "-b", "moved"], in: superSource)
        try runGit(["config", "--file", ".gitmodules", "submodule.middle-sub.url", "../sub-new.git"], in: superSource)
        try runGit(["add", ".gitmodules"], in: superSource)
        try runGit(["update-index", "--cacheinfo", "160000", newPin, "middle-sub"], in: superSource)
        try runGit(["commit", "-m", "move submodule and update pin"], in: superSource)
        try runGit(["clone", "--bare", superSource.path, origin.path], in: project)

        let checkout = project.appendingPathComponent("checkout")
        try runGit(["clone", "--branch", "main", origin.path, checkout.path], in: project)
        try runGit(["remote", "remove", "origin"], in: checkout)
        let repo = try Repository.open(at: checkout)
        if fileURLOrigin {
            try repo.addRemote(name: "origin", url: origin)
        } else {
            try repo.addRemote(name: "origin", remote: origin.path)
        }
        try repo.fetch(remote: "origin", refspec: "refs/heads/*:refs/remotes/origin/*", progress: { _ in })
        let worktree = project.appendingPathComponent("worktree")
        try repo.worktreeAdd(path: worktree, branch: "agent", startPoint: "main")
        try runGit(["-c", "protocol.file.allow=always", "submodule", "update", "--init"], in: worktree)
        let worktreeRepo = try Repository.open(at: worktree)
        let subRepo = try Repository.open(at: worktree.appendingPathComponent("middle-sub"))

        func expectedRemote(_ remote: URL) -> String {
            fileURLOrigin ? remote.absoluteString : remote.path
        }

        #expect(try subRepo.configGet("remote.origin.url") == expectedRemote(oldRemote))
        #expect(throws: Libgit2Error.self) { try subRepo.resolveOID(newPin) }
        try worktreeRepo.submoduleSync()
        #expect(try worktreeRepo.configGet("submodule.middle-sub.url") == expectedRemote(oldRemote))
        #expect(try subRepo.configGet("remote.origin.url") == expectedRemote(oldRemote))

        try worktreeRepo.checkout(ref: "origin/moved")
        #expect(try worktreeRepo.configGet("submodule.middle-sub.url") == expectedRemote(oldRemote))
        try worktreeRepo.submoduleSync()
        #expect(try worktreeRepo.configGet("submodule.middle-sub.url") == expectedRemote(newRemote))
        #expect(try subRepo.configGet("remote.origin.url") == expectedRemote(newRemote))
        try subRepo.fetch(remote: "origin", refspec: "refs/heads/main:refs/remotes/origin/main", progress: { _ in })
        #expect(try subRepo.resolveOID(newPin) == newPin)
        #expect(try subRepo.resolveOID("refs/remotes/origin/main") == newPin)
        try subRepo.checkout(ref: newPin)
        #expect(try subRepo.resolveOID("HEAD") == newPin)
    }

    @Test("initial and repeated recursive sync fetch new pins with a relative local origin and unrelated process cwd",
          arguments: ["super.git", "super:mirror.git"])
    func recursiveSyncResolvesRelativeLocalOriginsBeforeFetch(superRemoteName: String) throws {
        defer { fixtures.removeAll() }
        let project = try fixtures.directory("project").resolvingSymlinksInPath()
        let remotes = project.appendingPathComponent("remotes")
        try FileManager.default.createDirectory(at: remotes, withIntermediateDirectories: true)
        let superRemote = remotes.appendingPathComponent(superRemoteName)
        let subRemote = remotes.appendingPathComponent("sub.git")
        let nestedRemote = remotes.appendingPathComponent("nested.git")
        let nestedSource = try makeRepo(name: "NestedSource")
        try runGit(["clone", "--bare", nestedSource.path, nestedRemote.path], in: project)

        let subSource = try makeRepo(name: "SubSource")
        try runGit(["-c", "protocol.file.allow=always", "submodule", "add",
                    nestedRemote.path, "inner-sub"], in: subSource)
        try runGit(["config", "--file", ".gitmodules", "submodule.inner-sub.url", "../nested.git"], in: subSource)
        try runGit(["add", ".gitmodules"], in: subSource)
        try runGit(["commit", "-m", "add nested submodule"], in: subSource)
        try runGit(["clone", "--bare", subSource.path, subRemote.path], in: project)

        let superSource = try makeRepo(name: "SuperSource")
        try runGit(["-c", "protocol.file.allow=always", "submodule", "add",
                    subRemote.path, "middle-sub"], in: superSource)
        try runGit(["config", "--file", ".gitmodules", "submodule.middle-sub.url", "../sub.git"], in: superSource)
        try runGit(["add", ".gitmodules"], in: superSource)
        try runGit(["commit", "-m", "add submodule"], in: superSource)
        try runGit(["clone", "--bare", superSource.path, superRemote.path], in: project)

        let checkout = project.appendingPathComponent("checkout")
        try runGit(["clone", superRemote.path, checkout.path], in: project)
        try runGit(["-c", "protocol.file.allow=always", "submodule", "update", "--init", "--recursive"],
                   in: checkout)
        // ../sub.git removes the colon-containing final component, so fetch
        // exercises origin resolution without expanding transport classification.
        let relativeOrigin = "../remotes/\(superRemoteName)"
        try runGit(["remote", "set-url", "origin", relativeOrigin], in: checkout)
        let middle = checkout.appendingPathComponent("middle-sub")
        let inner = middle.appendingPathComponent("inner-sub")
        let repo = try Repository.open(at: checkout)

        func config(_ key: String, in dir: URL) throws -> String {
            try runGit(["config", "--get", key], in: dir).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        func localConfig(_ key: String, in dir: URL) throws -> String {
            let value = try config(key, in: dir)
            try #require(value.hasPrefix("/"))
            // libgit2 uses /private/var on macOS, where Foundation presents /var.
            return URL(fileURLWithPath: value).resolvingSymlinksInPath().path
        }

        func publishAndFetch(source: URL, remote: URL, checkout: URL, message: String) throws {
            try runGit(["commit", "--allow-empty", "-m", message], in: source)
            try runGit(["push", remote.path, "main"], in: source)
            let pin = try runGit(["rev-parse", "HEAD"], in: source).trimmingCharacters(in: .whitespacesAndNewlines)
            let child = try Repository.open(at: checkout)
            #expect(throws: Libgit2Error.self) { try child.resolveOID(pin) }
            try child.fetch(remote: "origin", refspec: "refs/heads/main:refs/remotes/origin/main", progress: { _ in })
            #expect(try child.resolveOID(pin) == pin)
            #expect(try child.resolveOID("refs/remotes/origin/main") == pin)
        }

        let unrelated = try fixtures.directory("unrelated").resolvingSymlinksInPath()
        let originalDirectory = FileManager.default.currentDirectoryPath
        try #require(FileManager.default.changeCurrentDirectoryPath(unrelated.path))
        defer { #expect(FileManager.default.changeCurrentDirectoryPath(originalDirectory)) }
        #expect(FileManager.default.currentDirectoryPath != checkout.path)

        for phase in ["initial", "repeated"] {
            try repo.submoduleSync(recursive: true)
            #expect(try config("remote.origin.url", in: checkout) == relativeOrigin)
            #expect(try localConfig("submodule.middle-sub.url", in: checkout) == subRemote.path)
            #expect(try localConfig("remote.origin.url", in: middle) == subRemote.path)
            #expect(try localConfig("submodule.inner-sub.url", in: middle) == nestedRemote.path)
            #expect(try localConfig("remote.origin.url", in: inner) == nestedRemote.path)
            try publishAndFetch(source: subSource, remote: subRemote, checkout: middle, message: "\(phase) sub pin")
            try publishAndFetch(source: nestedSource, remote: nestedRemote, checkout: inner,
                                message: "\(phase) nested pin")

            // Root sync gives middle an absolute origin. Exercise a relative
            // origin owned by that nested workdir separately as well.
            try runGit(["remote", "set-url", "origin", "../../remotes/sub.git"], in: middle)
            try Repository.open(at: middle).submoduleSync(recursive: true)
            #expect(try localConfig("submodule.inner-sub.url", in: middle) == nestedRemote.path)
            #expect(try localConfig("remote.origin.url", in: inner) == nestedRemote.path)
            try publishAndFetch(source: nestedSource, remote: nestedRemote, checkout: inner,
                                message: "\(phase) owning-workdir pin")
        }
    }

    @Test("non-recursive sync updates only the direct submodule's URL")
    func nonRecursiveSyncUpdatesDirectSubmoduleOnly() throws {
        defer { fixtures.removeAll() }
        let (outer, _, cleanup) = try makeNestedFixture()
        defer { cleanup() }

        // Simulate the URL having moved, the way real `git submodule sync`
        // reconciles a changed `.gitmodules` entry into local config.
        let newURL = outer.appendingPathComponent("middle-sub").path
        try runGit(["config", "--file", ".gitmodules",
                    "submodule.middle-sub.url", newURL], in: outer)

        let innerConfiguredBefore = try runGit(
            ["config", "--get", "remote.origin.url"],
            in: outer.appendingPathComponent("middle-sub/inner-sub")
        ).trimmingCharacters(in: .whitespacesAndNewlines)

        let repo = try Repository.open(at: outer)
        try repo.submoduleSync()

        let syncedTopLevelURL = try runGit(
            ["config", "--get", "submodule.middle-sub.url"], in: outer
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(syncedTopLevelURL == newURL)

        let middleRemoteURL = try runGit(
            ["config", "--get", "remote.origin.url"],
            in: outer.appendingPathComponent("middle-sub")
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(middleRemoteURL == newURL)

        // Non-recursive: the nested inner-sub's own remote is untouched.
        let innerConfiguredAfter = try runGit(
            ["config", "--get", "remote.origin.url"],
            in: outer.appendingPathComponent("middle-sub/inner-sub")
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(innerConfiguredAfter == innerConfiguredBefore)
    }

    @Test("recursive sync propagates into nested checked-out submodules")
    func recursiveSyncPropagatesIntoNestedSubmodules() throws {
        defer { fixtures.removeAll() }
        let (outer, innermostSource, cleanup) = try makeNestedFixture()
        defer { cleanup() }

        // Move the leaf submodule's recorded URL — a relative/local `file`
        // URL resolved against the middle submodule's own on-disk location.
        let movedInnermost = innermostSource.deletingLastPathComponent()
            .appendingPathComponent("Innermost-moved-\(UUID().uuidString)")
        try FileManager.default.moveItem(at: innermostSource, to: movedInnermost)
        defer { try? FileManager.default.removeItem(at: movedInnermost) }

        let middleDir = outer.appendingPathComponent("middle-sub")
        try runGit(["config", "--file", ".gitmodules",
                    "submodule.inner-sub.url", movedInnermost.path], in: middleDir)

        let repo = try Repository.open(at: outer)
        try repo.submoduleSync(recursive: true)

        let innerDir = middleDir.appendingPathComponent("inner-sub")
        let syncedMiddleConfigURL = try runGit(
            ["config", "--get", "submodule.inner-sub.url"], in: middleDir
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(syncedMiddleConfigURL == movedInnermost.path)

        let innerRemoteURL = try runGit(
            ["config", "--get", "remote.origin.url"], in: innerDir
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(innerRemoteURL == movedInnermost.path)
    }

    @Test("recursive sync skips submodules that aren't checked out")
    func recursiveSyncSkipsUncheckedOutSubmodules() throws {
        defer { fixtures.removeAll() }
        let (outer, _, cleanup) = try makeNestedFixture()
        defer { cleanup() }

        try runGit(["submodule", "deinit", "-f", "middle-sub"], in: outer)

        let repo = try Repository.open(at: outer)
        // Should not throw even though middle-sub (and its nested
        // inner-sub) are no longer present in the working tree.
        try repo.submoduleSync(recursive: true)
    }

    @Test("recursive sync propagates errors opening a corrupt checked-out submodule")
    func recursiveSyncPropagatesCorruptSubmoduleErrors() throws {
        defer { fixtures.removeAll() }
        let (outer, _, cleanup) = try makeNestedFixture()
        defer { cleanup() }

        // `middle-sub/.git` is a gitlink file ("gitdir: ../.git/modules/…").
        // Corrupting its content (not the "not checked out" case — the path
        // still exists) makes libgit2 fail to open it with a generic error
        // rather than GIT_ENOTFOUND, simulating a corrupt `.git` link.
        let gitlinkPath = outer.appendingPathComponent("middle-sub/.git")
        try Data("not a gitdir pointer\n".utf8).write(to: gitlinkPath)

        let repo = try Repository.open(at: outer)
        #expect(throws: Libgit2Error.self) {
            try repo.submoduleSync(recursive: true)
        }
    }
}
#endif
