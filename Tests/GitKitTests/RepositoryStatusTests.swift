// Integration tests that fork the system `git` via `Process` for parity
// checks. Windows has no `/usr/bin/env`, and the swift-android-action's
// MSVC clang doesn't see a stable `git.exe` path either, so gate the
// whole suite to non-Windows. Apple/Linux still cover the integration
// surface.
#if os(macOS) || os(Linux)
import Foundation
import Testing
@testable import GitKit

@Suite("Repository.status")
struct RepositoryStatusTests {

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
        let message: String; init(_ m: String) { self.message = m }
        var description: String { message }
    }

    /// What the system git prints in the long format.
    private func gitLongStatus(in dir: URL) throws -> String {
        // Force the system git to print the `(use "git restore …")`
        // hint lines we emit. CI runners with newer git (or with
        // `advice.statusHints` disabled in /etc/gitconfig) suppress
        // them by default, which would diverge from our output.
        try runGit(["-c", "advice.statusHints=true", "status"], in: dir)
    }

    private func makeRepoMixedState() throws -> URL {
        let dir = try fixtures.directory("StatusTests-\(UUID().uuidString)")
        try runGit(["init", "-b", "main"], in: dir)
        try runGit(["config", "user.email", "t@e.com"], in: dir)
        try runGit(["config", "user.name", "T"], in: dir)
        try Data("1\n".utf8).write(to: dir.appendingPathComponent("tracked.txt"))
        try runGit(["add", "."], in: dir)
        try runGit(["commit", "-m", "init"], in: dir)
        // Workdir: tracked.txt modified but not staged.
        try Data("modified\n".utf8).write(to: dir.appendingPathComponent("tracked.txt"))
        // Index: staged.txt is a brand-new staged file.
        try Data("staged\n".utf8).write(to: dir.appendingPathComponent("staged.txt"))
        try runGit(["add", "staged.txt"], in: dir)
        // Workdir: untracked.txt is a brand-new untracked file.
        try Data("untracked\n".utf8).write(to: dir.appendingPathComponent("untracked.txt"))
        return dir
    }

    @Test("status splits entries into staged / unstaged / untracked")
    func threeWaySplit() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepoMixedState()
        defer { try? FileManager.default.removeItem(at: dir) }

        let report = try Repository.open(at: dir).status()
        #expect(report.branchName == "main")
        #expect(report.isUnborn == false)
        #expect(report.stagedEntries.map(\.path) == ["staged.txt"])
        #expect(report.stagedEntries.first?.indexState == .newFile)
        #expect(report.unstagedEntries.map(\.path) == ["tracked.txt"])
        #expect(report.unstagedEntries.first?.workdirState == .modified)
        #expect(report.untrackedEntries.map(\.path) == ["untracked.txt"])
        #expect(report.isClean == false)
    }

    @Test("clean tree: no entries, isClean true")
    func cleanTree() throws {
        defer { fixtures.removeAll() }
        let dir = try fixtures.directory("StatusTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try runGit(["init", "-b", "main"], in: dir)
        try runGit(["config", "user.email", "t@e.com"], in: dir)
        try runGit(["config", "user.name", "T"], in: dir)
        try Data("x\n".utf8).write(to: dir.appendingPathComponent("a.txt"))
        try runGit(["add", "."], in: dir)
        try runGit(["commit", "-m", "init"], in: dir)

        let report = try Repository.open(at: dir).status()
        #expect(report.isClean)
        #expect(report.branchName == "main")
    }

    @Test("unborn HEAD: isUnborn=true, branchName still resolved")
    func unbornHead() throws {
        defer { fixtures.removeAll() }
        let dir = try fixtures.directory("StatusTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try runGit(["init", "-b", "main"], in: dir)
        try Data("x\n".utf8).write(to: dir.appendingPathComponent("a.txt"))

        let report = try Repository.open(at: dir).status()
        #expect(report.isUnborn)
        #expect(report.branchName == "main")
        #expect(report.untrackedEntries.map(\.path) == ["a.txt"])
    }

    @Test("short format matches `git status --porcelain` byte-for-byte")
    func shortFormatParity() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepoMixedState()
        defer { try? FileManager.default.removeItem(at: dir) }
        let ours = try Repository.open(at: dir)
            .status().shortFormat()
        let theirs = try runGit(["status", "--porcelain"], in: dir)
        #expect(ours == theirs)
    }

    @Test("verbose format matches `git status` byte-for-byte")
    func verboseFormatParity() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepoMixedState()
        defer { try? FileManager.default.removeItem(at: dir) }
        let ours = try Repository.open(at: dir)
            .status().verboseFormat()
        let theirs = try gitLongStatus(in: dir)
        #expect(ours == theirs)
    }

    @Test("short -b prints `## <branch>` header")
    func shortBranchHeader() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepoMixedState()
        defer { try? FileManager.default.removeItem(at: dir) }
        let ours = try Repository.open(at: dir)
            .status().shortFormat(branchHeader: true)
        let theirs = try runGit(["status", "-sb"], in: dir)
        #expect(ours == theirs)
    }

    // MARK: Closing line

    /// Leaves the work tree changes asked for, none of them staged.
    private func change(modified: Bool, untracked: Bool, in dir: URL) throws {
        if modified {
            try Change.edited.apply(in: dir)
        }
        if untracked {
            try Data("untracked\n".utf8).write(to: dir.appendingPathComponent("untracked.txt"))
        }
    }

    @Test("with nothing staged, the long format is git's up to its closing line",
          arguments: [false, true], [false, true])
    func closingLineParity(modified: Bool, untracked: Bool) throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepoWithDraft()
        try change(modified: modified, untracked: untracked, in: dir)
        let ours = try Repository.open(at: dir).status().verboseFormat()
        let theirs = try gitLongStatus(in: dir)
        #expect(ours == theirs)
    }

    @Test("the long format of an empty repository without commits is git's")
    func emptyRepositoryParity() throws {
        defer { fixtures.removeAll() }
        let dir = try fixtures.directory("StatusTests-\(UUID().uuidString)")
        try runGit(["init", "-b", "main"], in: dir)
        let ours = try Repository.open(at: dir).status().verboseFormat()
        let theirs = try gitLongStatus(in: dir)
        #expect(ours == theirs)
    }

    @Test("with only a conflict, the long format closes with git's line")
    func conflictClosingLine() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepoWithDraft()
        try makeConflict(in: "draft.txt", of: dir)
        let ours = try Repository.open(at: dir).status().verboseFormat()
        let theirs = try gitLongStatus(in: dir)
        // The last line only: further up git describes the merge, which GitKit doesn't.
        #expect(ours.split(separator: "\n").last == theirs.split(separator: "\n").last)
    }

    @Test("a merge with its conflicts resolved can be committed, so git prints no closing line",
          arguments: [false, true], [false, true])
    func resolvedMergeParity(modified: Bool, untracked: Bool) throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepoWithDraft()
        try makeConflict(in: "draft.txt", of: dir)
        // Resolved to what HEAD has, which leaves nothing staged.
        try runGit(["checkout", "HEAD", "--", "draft.txt"], in: dir)
        try change(modified: modified, untracked: untracked, in: dir)
        let ours = try Repository.open(at: dir).status().verboseFormat()
        let theirs = try gitLongStatus(in: dir)
        // Git also describes the merge, which GitKit doesn't.
        let merge = "All conflicts fixed but you are still merging.\n  (use \"git commit\" to conclude merge)\n\n"
        #expect(theirs.contains(merge))
        #expect(ours == theirs.replacingOccurrences(of: merge, with: ""))
    }

    // MARK: Moves

    /// What can happen to the tracked file `draft.txt`.
    enum Change: CaseIterable {
        case moved, movedAndEdited, edited, movedAsLink

        func apply(in dir: URL) throws {
            let draft = dir.appendingPathComponent("draft.txt")
            let final = dir.appendingPathComponent("final.txt")
            switch self {
            case .moved:
                try FileManager.default.moveItem(at: draft, to: final)
            case .movedAndEdited:
                try FileManager.default.moveItem(at: draft, to: final)
                try Data((RepositoryStatusTests.draft + "edited\n").utf8).write(to: final)
            case .edited:
                try Data((RepositoryStatusTests.draft + "edited\n").utf8).write(to: draft)
            case .movedAsLink:
                // The type changes with the move, so git doesn't take it for a rename either.
                try FileManager.default.removeItem(at: draft)
                try FileManager.default.createSymbolicLink(atPath: final.path, withDestinationPath: "keep.txt")
            }
        }

        /// What `git status --porcelain=v1` prints for the change once it is staged.
        var stagedLines: String {
            switch self {
            case .moved, .movedAndEdited: return "R  draft.txt -> final.txt\n"
            case .edited: return "M  draft.txt\n"
            case .movedAsLink: return "D  draft.txt\nA  final.txt\n"
            }
        }

        /// What it prints for the change in the work tree. A move is a rename there once the
        /// new file is added with `--intent-to-add`; as git doesn't look for renames among
        /// untracked files, it prints ` D draft.txt` and `?? final.txt` before that.
        var unstagedLines: String {
            switch self {
            case .moved, .movedAndEdited: return " R draft.txt -> final.txt\n"
            case .edited: return " M draft.txt\n"
            case .movedAsLink: return " D draft.txt\n?? final.txt\n"
            }
        }
    }

    private static let draft = (1...40).map { "line \($0)\n" }.joined()

    private func makeRepoWithDraft() throws -> URL {
        let dir = try fixtures.directory("StatusTests-\(UUID().uuidString)")
        try runGit(["init", "-b", "main"], in: dir)
        try runGit(["config", "user.email", "t@e.com"], in: dir)
        try runGit(["config", "user.name", "T"], in: dir)
        try Data(Self.draft.utf8).write(to: dir.appendingPathComponent("draft.txt"))
        try Data("keep\n".utf8).write(to: dir.appendingPathComponent("keep.txt"))
        try runGit(["add", "."], in: dir)
        try runGit(["commit", "-m", "init"], in: dir)
        return dir
    }

    /// Changes the tracked file `name` on `main` and on a branch, and merges the branch, which
    /// leaves a conflict in the file.
    private func makeConflict(in name: String, of dir: URL) throws {
        let file = dir.appendingPathComponent(name)
        try runGit(["checkout", "-b", "feat"], in: dir)
        try Data("feat\n".utf8).write(to: file)
        try runGit(["commit", "-am", "feat"], in: dir)
        try runGit(["checkout", "main"], in: dir)
        try Data("main\n".utf8).write(to: file)
        try runGit(["commit", "-am", "main"], in: dir)
        #expect(throws: Failure.self) { try runGit(["merge", "feat"], in: dir) }
    }

    @Test("moves, edits and type changes print as git prints them", arguments: Change.allCases)
    func changesPrintAsInGit(change: Change) throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepoWithDraft()
        try change.apply(in: dir)
        #expect(try Repository.open(at: dir).status().shortFormat() == change.unstagedLines)
        try runGit(["add", "-A"], in: dir)
        #expect(try Repository.open(at: dir).status().shortFormat() == change.stagedLines)
    }

    @Test("a file that was moved and edited is renamed, on the side where that happened (#151)")
    func movedAndEditedIsRenamed() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepoWithDraft()
        try Change.movedAndEdited.apply(in: dir)

        let unstaged = try Repository.open(at: dir).status().entries
        #expect(unstaged.map(\.path) == ["final.txt"])
        #expect(unstaged.map(\.oldPath) == ["draft.txt"])
        #expect(unstaged.map(\.indexState) == [.unchanged])
        #expect(unstaged.map(\.workdirState) == [.renamed])

        try runGit(["add", "-A"], in: dir)
        let staged = try Repository.open(at: dir).status().entries
        #expect(staged.map(\.path) == ["final.txt"])
        #expect(staged.map(\.oldPath) == ["draft.txt"])
        #expect(staged.map(\.indexState) == [.renamed])
        #expect(staged.map(\.workdirState) == [.unchanged])
    }

    @Test("a staged rename keeps its old path when the file changes again in the work tree")
    func stagedRenameThenChanged() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepoWithDraft()
        try runGit(["mv", "draft.txt", "final.txt"], in: dir)
        let final = dir.appendingPathComponent("final.txt")

        try Data((Self.draft + "edited\n").utf8).write(to: final)
        let edited = try Repository.open(at: dir).status()
        #expect(edited.entries.map(\.oldPath) == ["draft.txt"])
        #expect(edited.shortFormat() == "RM draft.txt -> final.txt\n")

        try FileManager.default.removeItem(at: final)
        #expect(try Repository.open(at: dir).status().shortFormat() == "RD draft.txt -> final.txt\n")
    }

    @Test("a symlink left at the old path doesn't hide the move")
    func linkLeftAtTheOldPath() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepoWithDraft()
        try Change.movedAndEdited.apply(in: dir)
        try FileManager.default.createSymbolicLink(
            atPath: dir.appendingPathComponent("draft.txt").path, withDestinationPath: "final.txt")

        // A difference from git, which prints `T  draft.txt` and `A  final.txt` once this is
        // staged: libgit2 also takes a file whose type changed for the source of a rename.
        #expect(try Repository.open(at: dir).status().shortFormat()
            == "?? draft.txt\n R draft.txt -> final.txt\n")
        try runGit(["add", "-A"], in: dir)
        #expect(try Repository.open(at: dir).status().shortFormat()
            == "A  draft.txt\nR  draft.txt -> final.txt\n")
    }

    @Test("the long format names both paths of a rename, in git's columns")
    func longFormatOfRenames() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepoWithDraft()
        try Change.movedAndEdited.apply(in: dir)
        #expect(try Repository.open(at: dir).status().verboseFormat()
            .contains("\trenamed:    draft.txt -> final.txt\n"))

        // Staged, then edited again: what git 2.54 prints.
        try runGit(["add", "-A"], in: dir)
        try Data((Self.draft + "edited twice\n").utf8).write(to: dir.appendingPathComponent("final.txt"))
        #expect(try Repository.open(at: dir).status().verboseFormat() == """
            On branch main
            Changes to be committed:
              (use "git restore --staged <file>..." to unstage)
            \trenamed:    draft.txt -> final.txt

            Changes not staged for commit:
              (use "git add <file>..." to update what will be committed)
              (use "git restore <file>..." to discard changes in working directory)
            \tmodified:   final.txt


            """)
    }

    // MARK: Quoted paths

    @Test("a rename's old path is quoted when only that one needs it", arguments: [
        ("draft\nextra.txt", #""draft\nextra.txt""#),
        ("draft\textra.txt", #""draft\textra.txt""#),
        ("draft\"extra.txt", #""draft\"extra.txt""#),
        ("draft\\extra.txt", #""draft\\extra.txt""#)
    ])
    func quotedOldPath(name: String, quoted: String) throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepoWithDraft()
        try runGit(["mv", "draft.txt", name], in: dir)
        try runGit(["commit", "-m", "rename"], in: dir)
        try FileManager.default.moveItem(
            at: dir.appendingPathComponent(name), to: dir.appendingPathComponent("final.txt"))

        // The expected lines are what git 2.54 prints, as for the moves above.
        let unstaged = try Repository.open(at: dir).status()
        #expect(unstaged.entries.map(\.oldPath) == [name])
        #expect(unstaged.shortFormat() == " R \(quoted) -> final.txt\n")
        #expect(unstaged.verboseFormat().contains("\trenamed:    \(quoted) -> final.txt\n"))

        try runGit(["add", "-A"], in: dir)
        let staged = try Repository.open(at: dir).status()
        #expect(staged.shortFormat() == "R  \(quoted) -> final.txt\n")
        #expect(staged.verboseFormat().contains("\trenamed:    \(quoted) -> final.txt\n"))
    }

    @Test("both formats quote every path as git does, following core.quotePath", arguments: [true, false])
    func quotedPathsParity(quotePath: Bool) throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepoWithDraft()
        try runGit(["config", "core.quotePath", "\(quotePath)"], in: dir)
        // Contents that differ, so that each file is the source of its own rename only.
        for name in ["a -> b.txt", "c\u{fc}.txt", "d\te.txt", "g.txt", "h.txt"] {
            try Data((1...40).map { "\(name) \($0)\n" }.joined().utf8).write(to: dir.appendingPathComponent(name))
        }
        try runGit(["add", "."], in: dir)
        try runGit(["commit", "-m", "names"], in: dir)

        // A space alone is quoted in the short format only, where it keeps ` -> ` unambiguous.
        try runGit(["mv", "a -> b.txt", "a.txt"], in: dir)
        try runGit(["mv", "c\u{fc}.txt", "c \u{fc}\\.txt"], in: dir)
        try runGit(["mv", "g.txt", "g\"2\".txt"], in: dir)
        try runGit(["mv", "h.txt", "h\n2.txt"], in: dir)
        try Data("edited\n".utf8).write(to: dir.appendingPathComponent("d\te.txt"))
        try Data("new\n".utf8).write(to: dir.appendingPathComponent("e\"f\".txt"))
        try runGit(["add", "e\"f\".txt"], in: dir)
        try Data("untracked\n".utf8).write(to: dir.appendingPathComponent("x y.txt"))
        try Data("untracked\n".utf8).write(to: dir.appendingPathComponent("z\n.txt"))

        let report = try Repository.open(at: dir).status()
        #expect(report.entries.count == 8)
        let short = try runGit(["status", "--porcelain"], in: dir)
        #expect(report.shortFormat() == short)
        let long = try gitLongStatus(in: dir)
        #expect(report.verboseFormat() == long)
    }

    @Test("both formats quote a conflicted path")
    func quotedConflict() throws {
        defer { fixtures.removeAll() }
        let dir = try makeRepoWithDraft()
        try runGit(["mv", "draft.txt", "draft\textra.txt"], in: dir)
        try runGit(["commit", "-m", "rename"], in: dir)
        try makeConflict(in: "draft\textra.txt", of: dir)

        let report = try Repository.open(at: dir).status()
        #expect(report.conflictedEntries.map(\.path) == ["draft\textra.txt"])
        #expect(report.shortFormat() == "UU \"draft\\textra.txt\"\n")
        #expect(report.verboseFormat().contains("\tboth modified:   \"draft\\textra.txt\"\n"))
    }

    @Test("conflicted entries surface as isConflicted")
    func conflictedEntry() throws {
        defer { fixtures.removeAll() }
        // Build a real merge conflict via the CLI, then read status.
        let dir = try fixtures.directory("StatusTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try runGit(["init", "-b", "main"], in: dir)
        try runGit(["config", "user.email", "t@e.com"], in: dir)
        try runGit(["config", "user.name", "T"], in: dir)
        try Data("1\n2\n3\n".utf8).write(to: dir.appendingPathComponent("a.txt"))
        try runGit(["add", "."], in: dir)
        try runGit(["commit", "-m", "init"], in: dir)
        try runGit(["checkout", "-b", "feat"], in: dir)
        try Data("1\n2\nFEAT\n".utf8).write(to: dir.appendingPathComponent("a.txt"))
        try runGit(["commit", "-am", "feat"], in: dir)
        try runGit(["checkout", "main"], in: dir)
        try Data("1\n2\nMAIN\n".utf8).write(to: dir.appendingPathComponent("a.txt"))
        try runGit(["commit", "-am", "main"], in: dir)
        // Force the conflict via real git's merge so we don't depend on our own.
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["git", "merge", "feat"]
        p.currentDirectoryURL = dir
        p.standardOutput = Pipe(); p.standardError = Pipe()
        try p.run(); p.waitUntilExit()  // exits 1, that's fine

        let report = try Repository.open(at: dir).status()
        #expect(report.conflictedEntries.map(\.path) == ["a.txt"])
    }
}
#endif
