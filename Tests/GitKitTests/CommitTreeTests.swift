#if os(macOS) || os(Linux)
import Foundation
import Testing
import GitKit

@Suite("Repository.commitTree")
struct CommitTreeTests {
    private let fixtures = TemporaryRepositories()
    private static let environment = [
        "GIT_AUTHOR_NAME": "Original Author", "GIT_AUTHOR_EMAIL": "author@example.com",
        "GIT_AUTHOR_DATE": "1700000000 +0530",
        "GIT_COMMITTER_NAME": "New Committer", "GIT_COMMITTER_EMAIL": "committer@example.com",
        "GIT_COMMITTER_DATE": "1767258000 -0700"
    ]

    private enum Failure: Error, Equatable {
        case git(String)
        case signer
    }

    // Confined to the synchronous operation in each test.
    private final class Signer: GitSigner, @unchecked Sendable {
        var requests: [SigningRequest] = []
        var payloads: [[UInt8]] = []
        var callback: (() throws -> Void)?

        func sign(_ payload: [UInt8], request: SigningRequest) throws -> String {
            requests.append(request)
            payloads.append(payload)
            try callback?()
            return "opaque signature\nsecond line\n"
        }
    }

    private func git(_ args: [String], in dir: URL, input: String = "",
                     env: [String: String] = Self.environment) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git"] + args
        process.currentDirectoryURL = dir
        process.environment = ProcessInfo.processInfo.environment.merging(env) { _, value in value }
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        try stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8))
        try stdin.fileHandleForWriting.close()
        let output = try stdout.fileHandleForReading.readToEnd() ?? Data()
        let error = try stderr.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Failure.git(String(decoding: error, as: UTF8.self))
        }
        return String(decoding: output, as: UTF8.self)
    }

    private func oid(_ args: [String], in dir: URL, input: String = "",
                     env: [String: String] = Self.environment) throws -> String {
        try git(args, in: dir, input: input, env: env).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func repository(bare: Bool = false) throws -> (URL, Repository, String) {
        let dir = try fixtures.directory("repo")
        _ = try git(["init", "-b", "main"] + (bare ? ["--bare"] : []), in: dir)
        _ = try git(["config", "user.name", "Config User"], in: dir)
        _ = try git(["config", "user.email", "config@example.com"], in: dir)
        _ = try git(["config", "commit.gpgsign", "false"], in: dir)
        _ = try git(["config", "core.logAllRefUpdates", "true"], in: dir)
        let tree = try oid(["hash-object", "-w", "-t", "tree", "--stdin"], in: dir)
        return (dir, try Repository.open(at: dir), tree)
    }

    // Snapshot every file except the object database: includes HEAD, all
    // refs/reflogs, index bytes, config, and dirty/untracked working files.
    private func snapshot(_ dir: URL, bare: Bool = false, includeObjects: Bool = false) throws -> [String: Data] {
        let enumerator = try #require(FileManager.default.enumerator(atPath: dir.path))
        var files: [String: Data] = [:]
        let objectPrefix = bare ? "objects/" : ".git/objects/"
        for case let path as String in enumerator {
            if !includeObjects, path.hasPrefix(objectPrefix) { continue }
            let file = dir.appendingPathComponent(path)
            if try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                files[path] = try Data(contentsOf: file)
            }
        }
        return files
    }

    private func expectUnchanged(_ before: [String: Data], in dir: URL,
                                 bare: Bool = false, includeObjects: Bool = false) throws {
        let after = try snapshot(dir, bare: bare, includeObjects: includeObjects)
        for path in Set(before.keys).union(after.keys).sorted() {
            #expect(before[path] == after[path], "Changed file: \(path)")
        }
    }

    @Test("unsigned objects match git commit-tree with ordered parents", arguments: [0, 1, 3], [false, true])
    func parity(parentCount: Int, bare: Bool) throws {
        defer { fixtures.removeAll() }
        let (dir, repo, tree) = try repository(bare: bare)
        let parents = try (0..<parentCount).map { index in
            try oid(["commit-tree", tree, "--no-gpg-sign"], in: dir, input: "parent \(index)\n")
        }.reversed().map { $0 }
        let message = "Subject\n\nBody with UTF-8: café\n"
        let expected = try oid(["commit-tree", tree, "--no-gpg-sign"]
            + parents.flatMap { ["-p", $0] }, in: dir, input: message)
        let before = try snapshot(dir, bare: bare)

        let actual = try repo.commitTree(tree, parents: parents, message: message,
                                         env: Self.environment, sign: .noSign)

        #expect(actual == expected)
        let raw = try git(["cat-file", "commit", actual], in: dir)
        #expect(raw == (try git(["cat-file", "commit", expected], in: dir)))
        #expect(raw.split(separator: "\n").filter { $0.hasPrefix("parent ") }.map(String.init)
            == parents.map { "parent \($0)" })
        try expectUnchanged(before, in: dir, bare: bare)
    }

    @Test("author and committer overrides retain their separate environment dates")
    func signatureOverrides() throws {
        defer { fixtures.removeAll() }
        let (dir, repo, tree) = try repository()
        let author = Signature(name: "Override Author", email: "override-author@example.com")
        let committer = Signature(name: "Override Committer", email: "override-committer@example.com")
        var env = Self.environment
        env["GIT_AUTHOR_NAME"] = author.name
        env["GIT_AUTHOR_EMAIL"] = author.email
        env["GIT_COMMITTER_NAME"] = committer.name
        env["GIT_COMMITTER_EMAIL"] = committer.email
        let expected = try oid(["commit-tree", tree, "--no-gpg-sign"], in: dir, input: "override\n", env: env)
        let actual = try repo.commitTree(tree, parents: [], message: "override\n", author: author,
                                         committer: committer, env: Self.environment, sign: .noSign)
        #expect(actual == expected)

        let dates = Self.environment.filter { $0.key.hasSuffix("_DATE") }
        let configured = try repo.commitTree(tree, parents: [], message: "config\n", env: dates)
        let raw = try git(["cat-file", "commit", configured], in: dir)
        #expect(raw.contains("author Config User <config@example.com> 1700000000 +0530\n"))
        #expect(raw.contains("committer Config User <config@example.com> 1767258000 -0700\n"))
    }

    @Test("injected signing preserves dirty state and ordered merge parents", arguments: [false, true])
    func signingPreservesState(bare: Bool) throws {
        defer { fixtures.removeAll() }
        let (dir, repo, emptyTree) = try repository(bare: bare)
        if !bare {
            try Data("committed\n".utf8).write(to: dir.appendingPathComponent("tracked"))
            _ = try git(["add", "tracked"], in: dir)
            _ = try git(["commit", "-m", "initial"], in: dir)
            try Data("staged\n".utf8).write(to: dir.appendingPathComponent("tracked"))
            _ = try git(["add", "tracked"], in: dir)
            try Data("dirty\n".utf8).write(to: dir.appendingPathComponent("tracked"))
            try Data("untracked\n".utf8).write(to: dir.appendingPathComponent("untracked"))
        } else {
            let initial = try oid(["commit-tree", emptyTree], in: dir, input: "initial\n")
            _ = try git(["update-ref", "refs/heads/main", initial], in: dir)
        }
        let head = try oid(["rev-parse", "HEAD"], in: dir)
        let tree = try oid(["rev-parse", "HEAD^{tree}"], in: dir)
        let other = try oid(["commit-tree", tree], in: dir, input: "other\n")
        let parents = [other, head]
        let message = "rewritten merge\n"
        let unsigned = try oid(["commit-tree", tree] + parents.flatMap { ["-p", $0] },
                               in: dir, input: message)
        let payload = try git(["cat-file", "commit", unsigned], in: dir)
        let signer = Signer()
        let caller = Thread.current
        signer.callback = {
            #expect(Thread.current === caller)
            let path = try repo.gitDir()
            let gitDir = URL(fileURLWithPath: try #require(path))
            for lock in ["index.lock", "HEAD.lock", "refs/heads/main.lock"] {
                #expect(!FileManager.default.fileExists(atPath: gitDir.appendingPathComponent(lock).path))
            }
        }
        repo.setSigner(signer)
        let before = try snapshot(dir, bare: bare)
        let actualUnsigned = try repo.commitTree(tree, parents: parents, message: message,
                                                 env: Self.environment, sign: .noSign)
        #expect(actualUnsigned == unsigned)
        let signed = try repo.commitTree(tree, parents: parents, message: message,
                                         env: Self.environment, sign: .sign(keyID: "literal-key"))
        let signature = try #require(repo.commitSignatures(signed).first)
        #expect(signature.signedPayload == Array(payload.utf8))
        #expect(signature.signature == "opaque signature\nsecond line")
        #expect(signer.payloads == [Array(payload.utf8)])
        #expect(signer.requests.first?.key == "literal-key")
        #expect(signer.requests.first?.identity == "New Committer <committer@example.com>")
        #expect(signer.requests.first?.workingDirectory == repo.workdirURL)
        try expectUnchanged(before, in: dir, bare: bare)

        signer.callback = { throw Failure.signer }
        let beforeFailure = try snapshot(dir, bare: bare, includeObjects: true)
        #expect(throws: Failure.signer) {
            try repo.commitTree(tree, parents: parents, message: "failed signing\n",
                                env: Self.environment, sign: .sign(keyID: nil))
        }
        try expectUnchanged(beforeFailure, in: dir, bare: bare, includeObjects: true)
    }

    @Test("sign modes share established config precedence")
    func signingModes() throws {
        defer { fixtures.removeAll() }
        let (_, repo, tree) = try repository()
        let signer = Signer()
        repo.setSigner(signer)
        try repo.configSet("commit.gpgsign", "true")
        try repo.configSet("gpg.format", "ssh")
        try repo.configSet("user.signingkey", "~/configured-key")
        _ = try repo.commitTree(tree, parents: [], message: "configured\n", env: Self.environment)
        #expect(signer.requests.last?.format == .ssh)
        #expect(signer.requests.last?.key == "~/configured-key")
        try repo.configSet("commit.gpgsign", "invalid")
        try repo.configSet("gpg.format", "invalid")
        let unsigned = try repo.commitTree(tree, parents: [], message: "unsigned\n",
                                           env: Self.environment, sign: .noSign)
        #expect(try repo.commitSignatures(unsigned).isEmpty)
        #expect(signer.requests.count == 1)
        _ = try repo.commitTree(tree, parents: [], message: "explicit\n",
                                env: Self.environment, sign: .sign(keyID: nil))
        #expect(signer.requests.last?.format == .openpgp)
        #expect(signer.requests.last?.key == nil)
        #expect(throws: Libgit2Error.self) {
            try repo.commitTree(tree, parents: [], message: "invalid config\n", env: Self.environment)
        }
    }

    @Test("invalid, missing and wrong-type objects fail before signing")
    func invalidObjects() throws {
        defer { fixtures.removeAll() }
        let (dir, repo, tree) = try repository()
        let commit = try oid(["commit-tree", tree], in: dir, input: "parent\n")
        let blob = try oid(["hash-object", "-w", "--stdin"], in: dir, input: "blob\n")
        let signer = Signer()
        repo.setSigner(signer)
        let before = try snapshot(dir, includeObjects: true)
        for invalid in ["not-an-oid", String(repeating: "0", count: 40), blob, commit, tree + "extra"] {
            #expect(throws: Libgit2Error.self) {
                try repo.commitTree(invalid, parents: [], message: "invalid\n",
                                    env: Self.environment, sign: .sign(keyID: nil))
            }
        }
        for invalid in ["not-an-oid", String(repeating: "0", count: 40), blob, tree, commit + "extra"] {
            #expect(throws: Libgit2Error.self) {
                try repo.commitTree(tree, parents: [commit, invalid], message: "invalid\n",
                                    env: Self.environment, sign: .sign(keyID: nil))
            }
        }
        #expect(signer.requests.isEmpty)
        try expectUnchanged(before, in: dir, includeObjects: true)
    }

    @Test("object creation does not read HEAD or the index", arguments: [SignMode.noSign, .sign(keyID: nil)])
    func ignoresCheckoutState(sign: SignMode) throws {
        defer { fixtures.removeAll() }
        let (dir, repo, tree) = try repository()
        repo.setSigner(Signer())
        for path in [".git/HEAD", ".git/index"] {
            try Data("invalid checkout state\n".utf8).write(to: dir.appendingPathComponent(path))
        }
        let before = try snapshot(dir)
        let sha = try repo.commitTree(tree, parents: [], message: "independent\n",
                                      env: Self.environment, sign: sign)
        #expect(sha.count == 40)
        try expectUnchanged(before, in: dir)
    }

    @Test("object storage errors throw instead of returning a nonexistent SHA",
          arguments: [SignMode.noSign, .config], [false, true])
    func storageWriteFailure(sign: SignMode, bare: Bool) throws {
        defer { fixtures.removeAll() }
        let (dir, repo, tree) = try repository(bare: bare)
        let parent = try oid(["commit-tree", tree], in: dir, input: "parent\n")
        var message = "storage failure\n"
        var expected = try oid(["commit-tree", tree, "-p", parent], in: dir, input: message)
        // Keep the valid inputs in separate fanout directories from the
        // commit whose write will fail. Git supplies the exact target SHA.
        while [tree, parent].contains(where: { $0.prefix(2) == expected.prefix(2) }) {
            message += "retry\n"
            expected = try oid(["commit-tree", tree, "-p", parent], in: dir, input: message)
        }
        let gitDirPath = try repo.gitDir()
        let gitDir = URL(fileURLWithPath: try #require(gitDirPath))
        let fanout = gitDir.appendingPathComponent("objects/\(expected.prefix(2))")
        try FileManager.default.moveItem(at: fanout, to: fixtures.url("saved-fanout"))
        // A regular file blocks this fanout even when the tests run as root;
        // tree and parent lookups still work, but the commit cannot be stored.
        try Data("blocked fanout\n".utf8).write(to: fanout)
        let before = try snapshot(dir, bare: bare, includeObjects: true)

        #expect(throws: Libgit2Error.self) {
            try repo.commitTree(tree, parents: [parent], message: message,
                                env: Self.environment, sign: sign)
        }
        #expect(throws: Libgit2Error.self) { try repo.objectMetadata(of: expected) }
        try expectUnchanged(before, in: dir, bare: bare, includeObjects: true)
    }
}
#endif
