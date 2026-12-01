// Native repository fixtures, with system git used only as a parity oracle.
// Process is unavailable on Windows, like the other git parity suites.
#if os(macOS) || os(Linux)
import Foundation
import Testing
import CGitKit
@testable import GitKit

@Suite("Repository.clone of an empty remote")
struct RepositoryEmptyCloneTests {

    private let fixtures = TemporaryRepositories()
    private static let localBranch = "local-default"

    private static func silent(_: String) {}

    private func makeOrigin(branch: String = "main") throws -> (URL, Repository) {
        // A space also exercises percent-decoding of file:// remote URLs.
        let url = fixtures.url("empty origin.git")
        let repository = try Repository.initialize(at: url, bare: true, initialBranch: branch)
        return (url, repository)
    }

    private static func symbolicHead(of repository: Repository) throws -> String {
        var head: OpaquePointer?
        try check(git_reference_lookup(&head, repository.repo, "HEAD"))
        defer { git_reference_free(head) }
        return String(cString: try #require(git_reference_symbolic_target(head)))
    }

    private static func prepareDifferentDefault(_ repository: Repository) throws {
        try repository.configSet("init.defaultBranch", localBranch)
        try check(git_repository_set_head(repository.repo, "refs/heads/\(localBranch)"))
    }

    private static func expectUnbornHead(_ branch: String, in repository: Repository) throws {
        #expect(git_repository_head_unborn(repository.repo) == 1)
        #expect(try symbolicHead(of: repository) == "refs/heads/\(branch)")
        #expect(try repository.configGet("branch.\(branch).remote") == "origin")
        #expect(try repository.configGet("branch.\(branch).merge") == "refs/heads/\(branch)")
    }

    private static func commitFile(in repository: Repository, at directory: URL) throws -> String {
        try repository.configSet("user.name", "Test")
        try repository.configSet("user.email", "test@example.com")
        try Data("first\n".utf8).write(to: directory.appendingPathComponent("file.txt"))
        try repository.add(paths: [])
        return try repository.commitDetailed(
            message: "first", author: Signature(name: "Test", email: "test@example.com"),
            allowEmpty: false, env: [:], sign: .noSign).sha
    }

    @Test("an ordinary empty clone keeps main or trunk", arguments: ["main", "trunk"], [false, true])
    func emptyCloneKeepsRemoteHead(branch: String, fileURL: Bool) throws {
        defer { fixtures.removeAll() }
        let (originURL, _) = try makeOrigin(branch: branch)
        let destination = fixtures.url("clone")

        let clone = try fileURL
            ? Repository.clone(from: originURL, to: destination, progress: Self.silent)
            : Repository.clone(fromRemote: originURL.path, to: destination, progress: Self.silent)

        try Self.expectUnbornHead(branch, in: clone)
        #expect(try clone.references().isEmpty)
    }

    @Test("an empty clone overrides a differing local initial branch before its first commit",
          arguments: ["main", "trunk"], [false, true])
    func emptyCloneWithDifferentLocalDefaultCanPush(branch: String, fileURL: Bool) throws {
        defer { fixtures.removeAll() }
        let (originURL, origin) = try makeOrigin(branch: branch)
        let destination = fixtures.url("clone")
        let remote = fileURL ? originURL.absoluteString : originURL.path
        var prepared: Repository?

        let clone = try Repository.clone(
            fromRemote: remote, to: destination, progress: Self.silent,
            preparation: RepositoryPreparation { repository in
                prepared = repository
                try Self.prepareDifferentDefault(repository)
            })

        #expect(clone === prepared)
        try Self.expectUnbornHead(branch, in: clone)
        #expect(try clone.configGet("branch.\(Self.localBranch).remote") == nil)
        #expect(try clone.configGet("branch.\(Self.localBranch).merge") == nil)
        let sha = try Self.commitFile(in: clone, at: destination)
        #expect(try clone.currentBranch() == branch)
        try clone.push(remote: "origin", refspec: branch, setUpstream: true, progress: Self.silent)
        #expect(try origin.resolveOID("refs/heads/\(branch)") == sha)
    }

    @Test("empty-clone HEAD and upstream config match git", arguments: ["main", "trunk"])
    func emptyCloneMatchesGit(branch: String) throws {
        defer { fixtures.removeAll() }
        let (originURL, _) = try makeOrigin(branch: branch)
        let referenceURL = fixtures.url("git-clone")
        try runGit([
            "-c", "init.defaultBranch=\(Self.localBranch)", "clone", "--origin", "origin",
            originURL.path, referenceURL.path
        ])
        let reference = try Repository.open(at: referenceURL)
        let clone = try Repository.clone(
            fromRemote: originURL.path, to: fixtures.url("clone"), progress: Self.silent,
            preparation: RepositoryPreparation(Self.prepareDifferentDefault))

        #expect(try Self.symbolicHead(of: clone) == Self.symbolicHead(of: reference))
        for key in ["branch.\(branch).remote", "branch.\(branch).merge"] {
            #expect(try clone.configGet(key) == reference.configGet(key))
        }
        #expect(try clone.configGet("branch.\(Self.localBranch).remote") == nil)
        #expect(try clone.configGet("branch.\(Self.localBranch).merge") == nil)
    }

    @Test("changing only init.defaultBranch leaves the prepared repository non-empty")
    func emptyCloneWithOnlyConfiguredDefault() throws {
        defer { fixtures.removeAll() }
        let (originURL, _) = try makeOrigin(branch: "trunk")
        let destination = fixtures.url("clone")

        // git_repository_is_empty requires HEAD to name init.defaultBranch, so
        // git_clone writes tracking only when both agree.
        #expect(throws: Libgit2Error.self) {
            try Repository.clone(
                fromRemote: originURL.path, to: destination, progress: Self.silent,
                preparation: RepositoryPreparation { repository in
                    try repository.configSet("init.defaultBranch", Self.localBranch)
                })
        }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    @Test("an explicit branch still rejects an empty remote", arguments: ["main", "missing"])
    func explicitBranchOnEmptyRemote(branch: String) throws {
        defer { fixtures.removeAll() }
        let (originURL, _) = try makeOrigin()
        let destination = fixtures.url("clone")

        #expect(throws: Libgit2Error.self) {
            try Repository.clone(
                from: originURL, to: destination, branch: branch, progress: Self.silent)
        }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    @Test("a non-empty clone still checks out the remote branch")
    func nonEmptyCloneIsUnchanged() throws {
        defer { fixtures.removeAll() }
        let source = fixtures.url("source")
        let origin = try Repository.initialize(at: source, initialBranch: "trunk")
        let sha = try Self.commitFile(in: origin, at: source)
        let destination = fixtures.url("clone")

        let clone = try Repository.clone(
            from: source, to: destination, progress: Self.silent,
            preparation: RepositoryPreparation(Self.prepareDifferentDefault))

        #expect(try clone.currentBranch() == "trunk")
        #expect(try clone.resolveOID("HEAD") == sha)
        #expect(try Data(contentsOf: destination.appendingPathComponent("file.txt")) == Data("first\n".utf8))
        #expect(try clone.configGet("branch.trunk.remote") == "origin")
        #expect(try clone.configGet("branch.trunk.merge") == "refs/heads/trunk")
    }

    @Test("an unborn remote HEAD with another advertised ref keeps the existing behavior")
    func nonEmptyRemoteWithUnbornHeadIsUnchanged() throws {
        defer { fixtures.removeAll() }
        let source = fixtures.url("source")
        let origin = try Repository.initialize(at: source, initialBranch: "other")
        let sha = try Self.commitFile(in: origin, at: source)
        try check(git_repository_set_head(origin.repo, "refs/heads/main"))

        let clone = try Repository.clone(
            fromRemote: source.path, to: fixtures.url("clone"), progress: Self.silent,
            preparation: RepositoryPreparation(Self.prepareDifferentDefault))

        try Self.expectUnbornHead(Self.localBranch, in: clone)
        #expect(try clone.resolveOID("refs/remotes/origin/other") == sha)
        #expect(try clone.configGet("branch.main.remote") == nil)
    }

    @Test("remote HEAD discovery honors the preparation's URL rewrite")
    func emptyCloneWithURLRewrite() throws {
        defer { fixtures.removeAll() }
        let (originURL, _) = try makeOrigin(branch: "trunk")
        let alias = "gitkit-empty-\(UUID().uuidString):"

        let clone = try Repository.clone(
            fromRemote: alias, to: fixtures.url("clone"), progress: Self.silent,
            preparation: RepositoryPreparation { repository in
                try Self.prepareDifferentDefault(repository)
                try repository.configSet("url.\(originURL.path).insteadOf", alias)
            })

        try Self.expectUnbornHead("trunk", in: clone)
        #expect(try clone.configGet("remote.origin.url") == alias)
    }

    @Test("empty source discovery keeps the preparation's include policy")
    func emptyCloneDiscoveryUsesPreparedIncludePolicy() throws {
        defer { fixtures.removeAll() }
        let (originURL, origin) = try makeOrigin(branch: "trunk")
        let included = fixtures.url("source-include.config")
        try Data("[test]\n\tfixture = true\n".utf8).write(to: included)
        try origin.configSet("include.path", included.path)
        let allowed = ConfigIncludePolicyTests.Recorder()
        let denied = ConfigIncludePolicyTests.Recorder()
        let outer = OperationConfiguration(levels: [], includePolicy: ConfigIncludePolicy { include in
            guard include.path == included.path else { return true }
            denied.record(include)
            return false
        })

        let clone = try Repository.withOperationConfiguration(outer) {
            try Repository.clone(
                fromRemote: originURL.path, to: fixtures.url("clone"), progress: Self.silent,
                preparation: RepositoryPreparation { repository in
                    try Self.prepareDifferentDefault(repository)
                    try repository.setIncludePolicy(ConfigIncludePolicy { include in
                        allowed.record(include)
                        return true
                    })
                })
        }

        try Self.expectUnbornHead("trunk", in: clone)
        #expect(allowed.includes.contains { $0.path == included.path })
        #expect(denied.includes.isEmpty)
        // The outer policy still rejects this source outside the prepared clone.
        #expect(throws: Libgit2Error.self) {
            try Repository.withOperationConfiguration(outer) { try Repository.open(at: originURL) }
        }
    }

    @Test("an empty remote without a branch HEAD retains the local default")
    func emptyCloneWithoutBranchHeadUsesLocalDefault() throws {
        defer { fixtures.removeAll() }
        let (originURL, origin) = try makeOrigin()
        var head: OpaquePointer?
        try check(git_reference_symbolic_create(
            &head, origin.repo, "HEAD", "refs/tags/unborn", 1, nil))
        git_reference_free(head)

        let clone = try Repository.clone(
            from: originURL, to: fixtures.url("clone"), progress: Self.silent,
            preparation: RepositoryPreparation(Self.prepareDifferentDefault))

        try Self.expectUnbornHead(Self.localBranch, in: clone)
        #expect(try clone.references().isEmpty)
    }

    private struct GitFailed: Error {
        let message: String
    }

    private func runGit(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git"] + arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = try output.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            throw GitFailed(message: String(decoding: data, as: UTF8.self))
        }
    }
}
#endif
