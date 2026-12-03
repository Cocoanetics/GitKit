import Foundation
import Testing
import CGitKit
@testable import GitKit

@Suite("Repository shallow inspection")
struct RepositoryShallowInspectionTests {

    private let fixtures = TemporaryRepositories()
    private let quiet: @Sendable (String) -> Void = { _ in }

    /// Native fixture: three commits on main, with the root tagged.
    private func makeSource() throws -> (dir: URL, shas: [String]) {
        let dir = fixtures.url("source")
        let repository = try Repository.initialize(at: dir, initialBranch: "main")
        try repository.configSet("user.name", "Test")
        try repository.configSet("user.email", "test@example.com")
        var shas: [String] = []
        for number in 1...3 {
            try Data("line \(number)\n".utf8).write(to: dir.appendingPathComponent("file.txt"))
            try repository.add(paths: ["file.txt"])
            let commit = try repository.commitDetailed(
                message: "commit \(number)", author: Signature(name: "Test", email: "test@example.com"),
                allowEmpty: false, env: [:], sign: .noSign)
            shas.append(commit.sha)
        }
        try repository.tagCreate(name: "v1", target: shas[0])
        return (dir, shas)
    }

    private func commonDirectory(of repository: Repository) throws -> URL {
        let path = try #require(git_repository_commondir(repository.repo))
        return URL(fileURLWithPath: String(cString: path), isDirectory: true)
    }

    /// Read the stored commit through the ODB, bypassing effective/grafted parents.
    private func storedParents(in repository: Repository, sha: String) throws -> [String] {
        var oid = git_oid()
        try check(git_oid_fromstr(&oid, sha))
        var odb: OpaquePointer?
        try check(git_repository_odb(&odb, repository.repo))
        defer { git_odb_free(odb) }
        var object: OpaquePointer?
        try check(git_odb_read(&object, odb, &oid))
        defer { git_odb_object_free(object) }
        #expect(git_odb_object_type(object) == GIT_OBJECT_COMMIT)
        let bytes = try #require(git_odb_object_data(object))
        let data = Data(bytes: bytes, count: git_odb_object_size(object))
        let headers = String(decoding: data, as: UTF8.self).components(separatedBy: "\n\n")[0]
        return headers.split(separator: "\n").compactMap { line in
            line.hasPrefix("parent ") ? String(line.dropFirst(7)) : nil
        }
    }

    @Test("unborn, full, and bare repositories without boundaries are not shallow")
    func fullRepositoriesAreNotShallow() throws {
        defer { fixtures.removeAll() }
        let unborn = try Repository.initialize(at: fixtures.url("unborn"), initialBranch: "main")
        #expect(try !unborn.isShallow())
        let bare = try Repository.initialize(at: fixtures.url("bare"), bare: true, initialBranch: "main")
        #expect(try !bare.isShallow())
        let source = try makeSource()
        let full = try Repository.open(at: source.dir)
        #expect(try !full.isShallow())
        #expect(try full.log().count == 3)
        try bare.addRemote(name: "origin", url: source.dir)
        try bare.fetch(remote: "origin", refspec: "+refs/heads/*:refs/heads/*", progress: quiet)
        #expect(try bare.log().count == 3)
        #expect(try !bare.isShallow())
    }

    @Test("main and linked worktrees inspect the shared common-directory boundary")
    func isShallowUsesCommonDirectory() throws {
        defer { fixtures.removeAll() }
        let source = try makeSource()
        let main = try Repository.open(at: source.dir)
        let linkedURL = fixtures.url("linked")
        try main.worktreeAdd(path: linkedURL, branch: "linked")
        let linked = try Repository.open(at: linkedURL)
        let common = try commonDirectory(of: linked)
        #expect(common == (try commonDirectory(of: main)))
        let privateDir = URL(fileURLWithPath: try #require(try linked.gitDir()), isDirectory: true)
        #expect(privateDir != common)
        #expect(!FileManager.default.fileExists(atPath: privateDir.appendingPathComponent("shallow").path))
        #expect(try !main.isShallow())
        #expect(try !linked.isShallow())

        let shallow = common.appendingPathComponent("shallow")
        try Data("\(source.shas[2])\n".utf8).write(to: shallow)
        // Inspection must pick up metadata changes even on already-open handles.
        #expect(try main.isShallow())
        #expect(try linked.isShallow())
        #expect(try Repository.open(at: linkedURL).isShallow())

        try Data().write(to: shallow)
        #expect(try !main.isShallow())
        #expect(try !linked.isShallow())
        try FileManager.default.removeItem(at: shallow)
        #expect(try !Repository.open(at: linkedURL).isShallow())
    }

    private func expectBoundary(at directory: URL, shas: [String]) throws {
        // Reopen after changing metadata/fetching to avoid cached commit data.
        let repository = try Repository.open(at: directory)
        #expect(try repository.isShallow())
        #expect(try repository.resolveOID("refs/tags/v1") == shas[0])
        #expect(try storedParents(in: repository, sha: shas[2]) == [shas[1]])
        let entries = try repository.log(LogQuery(starts: ["HEAD"]))
        #expect(entries.map(\.sha) == [shas[2]])
        #expect(try #require(entries.first).parentSHAs.isEmpty)
    }

    @Test("adopted shallow boundary hides stored parents before and after ordinary fetch")
    func shallowBoundaryHidesParentsAfterOrdinaryFetch() throws {
        defer { fixtures.removeAll() }
        let source = try makeSource()
        let cloneURL = fixtures.url("clone")
        let clone = try Repository.clone(from: source.dir, to: cloneURL, progress: quiet)
        #expect(try !clone.isShallow())
        #expect(try clone.log().map(\.sha) == source.shas.reversed())
        let shallow = try commonDirectory(of: clone).appendingPathComponent("shallow")
        let boundary = Data("\(source.shas[2])\n".utf8)
        try boundary.write(to: shallow)
        try expectBoundary(at: cloneURL, shas: source.shas)

        let adopted = try Repository.open(at: cloneURL)
        try adopted.fetch(remote: "origin", refspec: "+refs/heads/*:refs/remotes/origin/*", progress: quiet)
        #expect(try Data(contentsOf: shallow) == boundary)
        try expectBoundary(at: cloneURL, shas: source.shas)

        // This fixture already stores all objects. Removing its artificial metadata
        // restores full history; this does not exercise an unshallow transfer.
        try FileManager.default.removeItem(at: shallow)
        let restored = try Repository.open(at: cloneURL)
        #expect(try !restored.isShallow())
        let entries = try restored.log(LogQuery(starts: ["HEAD"]))
        #expect(entries.map(\.sha) == source.shas.reversed())
        #expect(entries.map(\.parentSHAs) == [[source.shas[1]], [source.shas[0]], []])
    }

    #if os(macOS) || os(Linux)
    @Test("common-directory inspection enforces the caller policy and restores the outer policy",
          arguments: [true, false])
    func commonDirectoryIncludePolicy(allow: Bool) throws {
        defer { fixtures.removeAll() }
        let source = try makeSource()
        let main = try Repository.open(at: source.dir)
        let linkedURL = fixtures.url("linked")
        try main.worktreeAdd(path: linkedURL, branch: "linked")
        let common = try commonDirectory(of: main)
        let included = fixtures.url("inspection-include")
        try Data("[test]\npolicy = included\n".utf8).write(to: included)
        let config = common.appendingPathComponent("config")
        // This include applies only when opening the common directory, not
        // when opening the linked worktree's own Git directory.
        try (String(contentsOf: config, encoding: .utf8)
            + "\n[includeIf \"gitdir:\(common.path)\"]\npath = \(included.path)\n")
            .write(to: config, atomically: true, encoding: .utf8)
        try Data("\(source.shas[2])\n".utf8).write(to: common.appendingPathComponent("shallow"))

        final class Recorder: @unchecked Sendable {
            private let lock = NSLock()
            private var calls = 0
            func record() {
                lock.lock(); defer { lock.unlock() }
                calls += 1
            }
            var count: Int {
                lock.lock(); defer { lock.unlock() }
                return calls
            }
        }
        let caller = Recorder(), outer = Recorder()
        let policy = ConfigIncludePolicy {
            guard $0.path == included.path else { return true }
            caller.record()
            return allow
        }
        let guarded = try Repository.open(at: linkedURL, includePolicy: policy)
        #expect(caller.count == 0)
        // An unrelated policy must not override this handle's
        // policy. Keep it thread-local so other tests' policies are unaffected.
        let restore = ConfigIncludePolicyBox(ConfigIncludePolicy {
            guard $0.path == included.path else { return true }
            outer.record()
            return !allow
        }).setForCurrentThread()
        defer { restore() }

        if allow {
            #expect(try guarded.isShallow())
        } else {
            let error = #expect(throws: Libgit2Error.self) { try guarded.isShallow() }
            #expect(error?.message.contains(included.path) == true)
            #expect(error?.message.contains("not authorised") == true)
        }
        #expect(caller.count == 1)
        #expect(outer.count == 0)
        // Both successful and failed inspection must restore the outer policy.
        if allow {
            #expect(throws: Libgit2Error.self) { try Repository.open(at: source.dir) }
        } else {
            #expect(try Repository.open(at: source.dir).configGet("test.policy") == "included")
        }
        #expect(outer.count == 1)
        #expect(caller.count == 1)
    }

    @Test("native inspection failures preserve the libgit2 error")
    func inspectionFailureThrows() throws {
        defer { fixtures.removeAll() }
        let directory = fixtures.url("broken")
        let repository = try Repository.initialize(at: directory)
        let gitDir = try commonDirectory(of: repository)
        let saved = fixtures.url("saved-git-dir")
        try FileManager.default.moveItem(at: gitDir, to: saved)
        // A symlink loop in an ancestor makes native lstat fail with ELOOP.
        try FileManager.default.createSymbolicLink(atPath: gitDir.path, withDestinationPath: gitDir.path)
        let rc = git_repository_is_shallow(repository.repo)
        #expect(rc < 0)
        let nativeError = Libgit2Error.last(code: rc)
        do {
            _ = try repository.isShallow()
            Issue.record("expected native inspection failure")
        } catch let error as Libgit2Error {
            #expect(error.code == nativeError.code)
            #expect(error.klass == nativeError.klass)
            #expect(error.message == nativeError.message)
        }
    }
    #endif
}
