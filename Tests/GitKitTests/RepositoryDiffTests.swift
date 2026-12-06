// Integration tests that fork the system `git` via `Process` for parity
// checks. Windows has no `/usr/bin/env`, and the swift-android-action's
// MSVC clang doesn't see a stable `git.exe` path either, so gate the
// whole suite to non-Windows. Apple/Linux still cover the integration
// surface.
#if os(macOS) || os(Linux)
import Foundation
import Testing
@testable import GitKit

@Suite("Repository.diff")
struct RepositoryDiffTests {

    private let fixtures = TemporaryRepositories()

    private func makeRepo() throws -> URL {
        let dir = try fixtures.directory("DiffTests-\(UUID().uuidString)")
        try runGit(["init", "-b", "main"], in: dir)
        try runGit(["config", "user.email", "t@e.com"], in: dir)
        try runGit(["config", "user.name", "T"], in: dir)
        try Data("line1\nline2\nline3\n".utf8)
            .write(to: dir.appendingPathComponent("a.txt"))
        try runGit(["add", "a.txt"], in: dir)
        try runGit(["commit", "-m", "init"], in: dir)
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

    @Test("workdir vs index includes unstaged change")
    func workdirVsIndex() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("line1\nLINE TWO\nline3\n".utf8)
            .write(to: dir.appendingPathComponent("a.txt"))

        let out = try Repository.open(at: dir)
            .diff(.workdirVsIndex)
        #expect(out.contains("diff --git a/a.txt b/a.txt"))
        #expect(out.contains("-line2"))
        #expect(out.contains("+LINE TWO"))
    }

    @Test("workdir vs index is empty when working tree is clean")
    func workdirVsIndexClean() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        defer { try? FileManager.default.removeItem(at: dir) }

        let out = try Repository.open(at: dir)
            .diff(.workdirVsIndex)
        #expect(out.isEmpty)
    }

    @Test("index vs HEAD shows staged changes only")
    func indexVsHead() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("v2\n".utf8).write(to: dir.appendingPathComponent("a.txt"))
        try runGit(["add", "a.txt"], in: dir)

        let repo = try Repository.open(at: dir)
        let staged = try repo.diff(.indexVsHead)
        #expect(staged.contains("diff --git a/a.txt b/a.txt"))
        let unstaged = try repo.diff(.workdirVsIndex)
        #expect(unstaged.isEmpty)
    }

    @Test("--stat format produces summary line")
    func statFormat() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("line1\nLINE TWO\nline3\nline4\n".utf8)
            .write(to: dir.appendingPathComponent("a.txt"))

        let out = try Repository.open(at: dir)
            .diff(.workdirVsIndex, format: .stat)
        #expect(out.contains("a.txt"))
        #expect(out.contains("file changed"))
        #expect(out.contains("insertion"))
    }

    @Test("--name-only format prints just the path")
    func nameOnlyFormat() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("v2\n".utf8).write(to: dir.appendingPathComponent("a.txt"))

        let out = try Repository.open(at: dir)
            .diff(.workdirVsIndex, format: .nameOnly)
        #expect(out.trimmingCharacters(in: .whitespacesAndNewlines) == "a.txt")
    }

    @Test("--name-status format prefixes with M")
    func nameStatusFormat() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("v2\n".utf8).write(to: dir.appendingPathComponent("a.txt"))

        let out = try Repository.open(at: dir)
            .diff(.workdirVsIndex, format: .nameStatus)
        #expect(out.contains("M\ta.txt"))
    }

    @Test("commit-vs-commit diff between HEAD and a previous commit")
    func commitVsCommit() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("v2\nv3\n".utf8).write(to: dir.appendingPathComponent("a.txt"))
        try runGit(["add", "a.txt"], in: dir)
        try runGit(["commit", "-m", "second"], in: dir)

        let out = try Repository.open(at: dir)
            .diff(.commitVsCommit("HEAD~1", "HEAD"))
        #expect(out.contains("diff --git a/a.txt b/a.txt"))
        #expect(out.contains("-line1"))
        #expect(out.contains("+v2"))
    }

    @Test("empty-vs-commit renders the root commit as additions (patch)")
    func emptyVsCommitPatch() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        defer { try? FileManager.default.removeItem(at: dir) }

        let out = try Repository.open(at: dir)
            .diff(.emptyVsCommit("HEAD"))
        #expect(out.contains("diff --git a/a.txt b/a.txt"))
        #expect(out.contains("new file mode"))
        #expect(out.contains("+line1"))
        #expect(out.contains("+line2"))
        #expect(out.contains("+line3"))
    }

    @Test("empty-vs-commit --stat produces per-file bar plus summary (root commit)")
    func emptyVsCommitStat() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        defer { try? FileManager.default.removeItem(at: dir) }

        let out = try Repository.open(at: dir)
            .diff(.emptyVsCommit("HEAD"), format: .stat)
        #expect(out.contains("a.txt"))
        #expect(out.contains("file changed"))
        #expect(out.contains("insertion"))
    }

    @Test("contextLines = 0 produces zero-context unified diff")
    func contextLinesZero() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("line1\nLINE TWO\nline3\n".utf8)
            .write(to: dir.appendingPathComponent("a.txt"))

        let out = try Repository.open(at: dir)
            .diff(.workdirVsIndex, format: .patch, contextLines: 0)
        // -U0 means no surrounding context. Hunk header declares a
        // 1-line span. Body must contain only the changed lines —
        // unchanged context lines (rendered as " <text>") absent.
        #expect(out.contains("@@ -2 +2 @@"))
        #expect(out.contains("-line2"))
        #expect(out.contains("+LINE TWO"))
        let bodyLines = out.split(separator: "\n").filter {
            $0.first == " "      // context lines are exactly " <text>"
        }
        #expect(bodyLines.isEmpty)
    }

    @Test("--shortstat produces just the summary line")
    func shortStatFormat() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("line1\nLINE TWO\nline3\nline4\n".utf8)
            .write(to: dir.appendingPathComponent("a.txt"))

        let out = try Repository.open(at: dir)
            .diff(.workdirVsIndex, format: .shortStat)
        #expect(out.contains("file changed"))
        // shortstat must NOT include the per-file bar line.
        #expect(!out.contains("a.txt |"))
    }

    @Test("--numstat is tab-separated, real-git compatible")
    func numStatFormat() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("line1\nLINE TWO\nline3\nline4\n".utf8)
            .write(to: dir.appendingPathComponent("a.txt"))

        let out = try Repository.open(at: dir)
            .diff(.workdirVsIndex, format: .numStat)
        // adds=2 dels=1 path=a.txt with TAB separators.
        #expect(out.trimmingCharacters(in: .whitespacesAndNewlines) == "2\t1\ta.txt")
    }

    @Test("--raw matches real git format (no SHA ellipsis)")
    func rawFormat() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("v2\n".utf8).write(to: dir.appendingPathComponent("a.txt"))
        try runGit(["add", "a.txt"], in: dir)

        let out = try Repository.open(at: dir)
            .diff(.indexVsHead, format: .raw)
        // ":<oldmode> <newmode> <oldsha7> <newsha7> M\t<path>"
        let line = out.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(line.hasPrefix(":100644 100644 "))
        #expect(line.hasSuffix("M\ta.txt"))
        // Must not contain libgit2's `...` ellipsis marker.
        #expect(!line.contains("..."))
    }

    @Test("mergeBase resolves to the common ancestor")
    func mergeBaseLookup() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        defer { try? FileManager.default.removeItem(at: dir) }
        // Two commits already exist (init), need a divergent branch.
        let baseSHA = try runGit(["rev-parse", "HEAD"], in: dir)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try runGit(["checkout", "-b", "feature"], in: dir)
        try Data("feat\n".utf8).write(to: dir.appendingPathComponent("b.txt"))
        try runGit(["add", "b.txt"], in: dir)
        try runGit(["commit", "-m", "feat"], in: dir)
        try runGit(["checkout", "main"], in: dir)
        try Data("trunk\n".utf8).write(to: dir.appendingPathComponent("c.txt"))
        try runGit(["add", "c.txt"], in: dir)
        try runGit(["commit", "-m", "trunk"], in: dir)

        let mb = try Repository.open(at: dir)
            .mergeBase("main", "feature")
        #expect(mb == baseSHA)
    }

    @Test("canResolveRef returns true for HEAD, false for non-ref")
    func canResolveRefBasic() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        defer { try? FileManager.default.removeItem(at: dir) }
        let repo = try Repository.open(at: dir)
        #expect(try repo.canResolveRef("HEAD") == true)
        #expect(try repo.canResolveRef("main") == true)
        #expect(try repo.canResolveRef("not-a-ref-anywhere") == false)
    }

    @Test("pathspec filter restricts the diff to one file")
    func pathspecFilter() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("a-edit\n".utf8).write(to: dir.appendingPathComponent("a.txt"))
        try Data("new\n".utf8).write(to: dir.appendingPathComponent("b.txt"))
        try runGit(["add", "."], in: dir)

        let repo = try Repository.open(at: dir)
        let onlyA = try repo.diff(
            .indexVsHead, format: .nameOnly, paths: ["a.txt"])
        #expect(onlyA.trimmingCharacters(in: .whitespacesAndNewlines) == "a.txt")
    }

    // MARK: - treeChanges

    private func commitAll(_ message: String, in dir: URL) throws {
        try runGit(["add", "-A"], in: dir)
        try runGit(["commit", "-q", "-m", message], in: dir)
    }

    /// Parse `git diff-tree -r --raw --no-renames --no-abbrev` into the
    /// `TreeChange` values real git reports, so each case is checked
    /// against git itself.
    private func gitTreeChanges(_ args: [String], in dir: URL) throws -> [TreeChange] {
        let out = try runGit(
            ["diff-tree", "-r", "--raw", "--no-renames", "--no-abbrev"] + args, in: dir)
        let zeroOID = String(repeating: "0", count: 40)
        return try out.split(separator: "\n").map { line in
            let parts = line.split(separator: "\t", maxSplits: 1)
            let fields = parts[0].dropFirst().split(separator: " ")
            guard parts.count == 2, fields.count == 5 else {
                throw Failure("unexpected diff-tree line: \(line)")
            }
            let status: TreeChange.Status
            switch fields[4] {
            case "A": status = .added
            case "D": status = .deleted
            case "M": status = .modified
            case "T": status = .typeChange
            default: throw Failure("unexpected diff-tree status: \(line)")
            }
            func mode(_ s: Substring) -> UInt32? {
                s == "000000" ? nil : UInt32(s, radix: 8)
            }
            func oid(_ s: Substring) -> String? {
                s == zeroOID ? nil : String(s)
            }
            return TreeChange(
                path: String(parts[1]), status: status,
                oldOID: oid(fields[2]), newOID: oid(fields[3]),
                oldMode: mode(fields[0]), newMode: mode(fields[1]))
        }
    }

    private func revParse(_ spec: String, in dir: URL) throws -> String {
        try runGit(["rev-parse", spec], in: dir)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @Test("treeChanges reports an added file")
    func treeChangesAdded() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        try Data("new\n".utf8).write(to: dir.appendingPathComponent("b.txt"))
        try commitAll("add b", in: dir)

        let changes = try Repository.open(at: dir).treeChanges(from: "HEAD~1", to: "HEAD")
        #expect(changes == [TreeChange(
            path: "b.txt", status: .added,
            oldOID: nil, newOID: try revParse("HEAD:b.txt", in: dir),
            oldMode: nil, newMode: 0o100644)])
        #expect(changes == (try gitTreeChanges(["HEAD~1", "HEAD"], in: dir)))
    }

    @Test("treeChanges reports a deleted file")
    func treeChangesDeleted() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        try runGit(["rm", "-q", "a.txt"], in: dir)
        try runGit(["commit", "-q", "-m", "rm a"], in: dir)

        let changes = try Repository.open(at: dir).treeChanges(from: "HEAD~1", to: "HEAD")
        #expect(changes == [TreeChange(
            path: "a.txt", status: .deleted,
            oldOID: try revParse("HEAD~1:a.txt", in: dir), newOID: nil,
            oldMode: 0o100644, newMode: nil)])
        #expect(changes == (try gitTreeChanges(["HEAD~1", "HEAD"], in: dir)))
    }

    @Test("treeChanges reports a content modification")
    func treeChangesModified() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        try Data("changed\n".utf8).write(to: dir.appendingPathComponent("a.txt"))
        try commitAll("edit a", in: dir)

        let changes = try Repository.open(at: dir).treeChanges(from: "HEAD~1", to: "HEAD")
        #expect(changes == [TreeChange(
            path: "a.txt", status: .modified,
            oldOID: try revParse("HEAD~1:a.txt", in: dir),
            newOID: try revParse("HEAD:a.txt", in: dir),
            oldMode: 0o100644, newMode: 0o100644)])
        #expect(changes == (try gitTreeChanges(["HEAD~1", "HEAD"], in: dir)))
    }

    @Test("treeChanges reports a 100644 → 100755 mode change as modified")
    func treeChangesModeChange() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        try runGit(["update-index", "--chmod=+x", "a.txt"], in: dir)
        try runGit(["commit", "-q", "-m", "chmod a"], in: dir)

        let changes = try Repository.open(at: dir).treeChanges(from: "HEAD~1", to: "HEAD")
        let oid = try revParse("HEAD:a.txt", in: dir)
        #expect(changes == [TreeChange(
            path: "a.txt", status: .modified,
            oldOID: oid, newOID: oid,
            oldMode: 0o100644, newMode: 0o100755)])
        #expect(changes == (try gitTreeChanges(["HEAD~1", "HEAD"], in: dir)))
    }

    @Test("treeChanges reports file ↔ symlink as typeChange")
    func treeChangesTypeChange() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        let file = dir.appendingPathComponent("a.txt")
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(atPath: file.path, withDestinationPath: "target")
        try commitAll("a becomes a symlink", in: dir)

        let repo = try Repository.open(at: dir)
        let toLink = try repo.treeChanges(from: "HEAD~1", to: "HEAD")
        #expect(toLink == [TreeChange(
            path: "a.txt", status: .typeChange,
            oldOID: try revParse("HEAD~1:a.txt", in: dir),
            newOID: try revParse("HEAD:a.txt", in: dir),
            oldMode: 0o100644, newMode: 0o120000)])
        #expect(toLink == (try gitTreeChanges(["HEAD~1", "HEAD"], in: dir)))

        let toFile = try repo.treeChanges(from: "HEAD", to: "HEAD~1")
        #expect(toFile.map(\.status) == [.typeChange])
        #expect(toFile == (try gitTreeChanges(["HEAD", "HEAD~1"], in: dir)))
    }

    @Test("treeChanges reports a gitlink move as modified with commit OIDs")
    func treeChangesGitlink() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        let first = try revParse("HEAD", in: dir)
        try runGit(["update-index", "--add", "--cacheinfo", "160000,\(first),sub"], in: dir)
        try runGit(["commit", "-q", "-m", "add gitlink"], in: dir)
        try Data("more\n".utf8).write(to: dir.appendingPathComponent("a.txt"))
        // Stage a.txt alone: `commit -a` would drop the gitlink, whose
        // directory is absent from the working tree.
        try runGit(["add", "a.txt"], in: dir)
        try runGit(["commit", "-q", "-m", "bump"], in: dir)
        let second = try revParse("HEAD", in: dir)
        try runGit(["update-index", "--cacheinfo", "160000,\(second),sub"], in: dir)
        try runGit(["commit", "-q", "-m", "move gitlink"], in: dir)

        let changes = try Repository.open(at: dir)
            .treeChanges(from: "HEAD~1", to: "HEAD", paths: ["sub"])
        #expect(changes == [TreeChange(
            path: "sub", status: .modified,
            oldOID: first, newOID: second,
            oldMode: 0o160000, newMode: 0o160000)])
        #expect(changes == (try gitTreeChanges(["HEAD~1", "HEAD", "--", "sub"], in: dir)))
    }

    @Test("treeChanges honours the pathspec filter")
    func treeChangesPathspec() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()
        try Data("a-edit\n".utf8).write(to: dir.appendingPathComponent("a.txt"))
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent("dir"), withIntermediateDirectories: true)
        try Data("x\n".utf8).write(to: dir.appendingPathComponent("dir/x.txt"))
        try Data("y\n".utf8).write(to: dir.appendingPathComponent("dir/y.txt"))
        try commitAll("several", in: dir)

        let repo = try Repository.open(at: dir)
        let all = try repo.treeChanges(from: "HEAD~1", to: "HEAD")
        #expect(all.map(\.path) == ["a.txt", "dir/x.txt", "dir/y.txt"])
        #expect(all == (try gitTreeChanges(["HEAD~1", "HEAD"], in: dir)))

        let onlyDir = try repo.treeChanges(from: "HEAD~1", to: "HEAD", paths: ["dir"])
        #expect(onlyDir.map(\.path) == ["dir/x.txt", "dir/y.txt"])
        #expect(onlyDir == (try gitTreeChanges(["HEAD~1", "HEAD", "--", "dir"], in: dir)))

        let onlyA = try repo.treeChanges(from: "HEAD~1", to: "HEAD", paths: ["a.txt"])
        #expect(onlyA.map(\.path) == ["a.txt"])
        #expect(onlyA == (try gitTreeChanges(["HEAD~1", "HEAD", "--", "a.txt"], in: dir)))
    }

    @Test("treeChanges from nil treats the root commit as all additions")
    func treeChangesRootCommit() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepo()

        let changes = try Repository.open(at: dir).treeChanges(from: nil, to: "HEAD")
        #expect(changes == [TreeChange(
            path: "a.txt", status: .added,
            oldOID: nil, newOID: try revParse("HEAD:a.txt", in: dir),
            oldMode: nil, newMode: 0o100644)])
        #expect(changes == (try gitTreeChanges(["--root", "--no-commit-id", "HEAD"], in: dir)))
    }
}
#endif
