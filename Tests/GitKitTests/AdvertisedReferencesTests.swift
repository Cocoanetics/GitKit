// Tests for `Repository.advertisedReferences(fromRemote:)`, git's
// `ls-remote --symref`. Fixtures are built with the system `git` CLI,
// which is also the oracle; the smart protocol runs over the fake SSH
// provider of GitSSHTransportTests, so nothing reaches the network.
#if os(macOS) || os(Linux)
import Foundation
import Testing
@testable import GitKit

@Suite("Repository.advertisedReferences")
struct AdvertisedReferencesTests {

    private let fixtures = TemporaryRepositories()

    private struct Failure: Error, CustomStringConvertible {
        let message: String
        init(_ m: String) { self.message = m }
        var description: String { message }
    }

    @discardableResult
    private func runGit(_ args: [String], in dir: URL) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["git", "-c", "user.name=Test", "-c", "user.email=test@example.com"] + args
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
        return outStr.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A remote and the objects its refs name.
    private struct Remote {
        let bare: URL, trunk: String, feature: String, v2: String
    }

    /// A bare repository whose `HEAD` is `trunk` (not the first branch by
    /// name), with a second branch `feature`, a lightweight tag `v1` and
    /// an annotated tag `v2`.
    private func makeRemote() throws -> Remote {
        let root = fixtures.url("AdvertisedReferences-\(UUID().uuidString)").resolvingSymlinksInPath()
        let work = root.appendingPathComponent("work")
        let bare = root.appendingPathComponent("remote.git")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try runGit(["init", "-q", "-b", "trunk", work.path], in: root)
        try runGit(["commit", "-q", "--allow-empty", "-m", "one"], in: work)
        try runGit(["tag", "v1"], in: work)
        try runGit(["tag", "-a", "v2", "-m", "two"], in: work)
        try runGit(["checkout", "-q", "-b", "feature"], in: work)
        try runGit(["commit", "-q", "--allow-empty", "-m", "two"], in: work)
        try runGit(["checkout", "-q", "trunk"], in: work)
        try runGit(["clone", "-q", "--bare", work.path, bare.path], in: root)
        return Remote(
            bare: bare,
            trunk: try runGit(["rev-parse", "trunk"], in: work),
            feature: try runGit(["rev-parse", "feature"], in: work),
            v2: try runGit(["rev-parse", "v2"], in: work))
    }

    private func expectAdvertisement(_ refs: [AdvertisedReference], of remote: Remote) {
        let (trunk, feature, v2) = (remote.trunk, remote.feature, remote.v2)
        #expect(refs.map(\.name) == [
            "HEAD", "refs/heads/feature", "refs/heads/trunk", "refs/tags/v1", "refs/tags/v2"
        ])
        let byName = Dictionary(uniqueKeysWithValues: refs.map { ($0.name, $0) })
        #expect(byName["HEAD"] == AdvertisedReference(
            name: "HEAD", targetSHA: trunk, peeledSHA: nil, symbolicTarget: "refs/heads/trunk"))
        #expect(byName["refs/heads/feature"] == AdvertisedReference(
            name: "refs/heads/feature", targetSHA: feature, peeledSHA: nil, symbolicTarget: nil))
        // A lightweight tag names the commit and has nothing to peel…
        #expect(byName["refs/tags/v1"] == AdvertisedReference(
            name: "refs/tags/v1", targetSHA: trunk, peeledSHA: nil, symbolicTarget: nil))
        // …an annotated one names the tag object and peels to the commit.
        #expect(byName["refs/tags/v2"] == AdvertisedReference(
            name: "refs/tags/v2", targetSHA: v2, peeledSHA: trunk, symbolicTarget: nil))
        #expect(v2 != trunk)
    }

    @Test("a local path advertises HEAD, branches and tags, peeled")
    func localPath() throws {
        defer { fixtures.removeAll() }
        let remote = try makeRemote()
        let refs = try Repository.advertisedReferences(fromRemote: remote.bare.path)
        expectAdvertisement(refs, of: remote)
    }

    @Test("a file URL advertises the same")
    func fileURL() throws {
        defer { fixtures.removeAll() }
        let remote = try makeRemote()
        let refs = try Repository.advertisedReferences(from: remote.bare)
        expectAdvertisement(refs, of: remote)
    }

    @Test("a scp-style remote over the smart protocol advertises the same")
    func smartProtocol() throws {
        defer { fixtures.removeAll() }
        let remote = try makeRemote()
        try SSHTransportTestLock.shared.withLock {
            let provider = FakeSSHProvider()
            try GitSSHTransport.register(provider)
            defer { GitSSHTransport.unregister() }

            let refs = try Repository.advertisedReferences(fromRemote: "git@localhost:\(remote.bare.path)")
            expectAdvertisement(refs, of: remote)
            // Only the advertisement was read: nothing was pushed.
            #expect(provider.openedCommands == [.uploadPack(path: remote.bare.path)])
        }
    }

    @Test("an empty remote advertises nothing", arguments: [false, true])
    func emptyRemote(overSSH: Bool) throws {
        defer { fixtures.removeAll() }
        let bare = fixtures.url("AdvertisedReferences-empty-\(UUID().uuidString)").resolvingSymlinksInPath()
        _ = try Repository.initialize(at: bare, bare: true, initialBranch: "trunk")
        let refs = try SSHTransportTestLock.shared.withLock {
            guard overSSH else { return try Repository.advertisedReferences(fromRemote: bare.path) }
            try GitSSHTransport.register(FakeSSHProvider())
            defer { GitSSHTransport.unregister() }
            return try Repository.advertisedReferences(fromRemote: "git@localhost:\(bare.path)")
        }
        #expect(refs.isEmpty)
    }

    @Test("a remote that isn't there throws")
    func connectionFailure() throws {
        defer { fixtures.removeAll() }
        let missing = fixtures.url("AdvertisedReferences-missing-\(UUID().uuidString)")
        #expect(throws: Libgit2Error.self) {
            try Repository.advertisedReferences(fromRemote: missing.path)
        }
    }

    @Test("a credential provider no transport asks is left alone")
    func unusedCredentialProvider() throws {
        defer { fixtures.removeAll() }
        let bare = try makeRemote().bare
        // The local transport never challenges: a provider given anyway
        // must not get in the way.
        let refs = try Repository.advertisedReferences(
            fromRemote: bare.path, credentials: { _, _, _ in nil })
        #expect(refs.contains { $0.name == "refs/heads/trunk" })
    }
}
#endif
