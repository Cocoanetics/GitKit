import CGitKit
import Foundation

extension Repository {
    /// Move a linked worktree, preserving its files, index and branch, and
    /// update both sides of git's worktree registration. Like `git worktree
    /// move`, refuses locked worktrees, existing destinations and checked-out
    /// submodules. Open repository handles for the old path must be reopened.
    public func worktreeMove(name: String, to destination: URL) throws {
        let commonDir = try repositoryCommonDir()
        var lock: OpaquePointer?
        try check(gitkit_lockfile_acquire(&lock, commonDir.appendingPathComponent("gitkit-worktree-add").path))
        defer { gitkit_lockfile_release(lock) }
        let worktree = try lookupWorktree(name: name)
        defer { git_worktree_free(worktree) }
        try ensureWorktreeUnlocked(worktree, name: name)
        guard let pathC = git_worktree_path(worktree) else {
            throw Libgit2Error(code: -1, klass: 0, message: "worktree '\(name)' has no path")
        }
        let source = URL(fileURLWithPath: String(cString: pathC)).resolvingSymlinksInPath().standardizedFileURL
        let target = destination.standardizedFileURL
        let fm = FileManager.default
        guard target.isFileURL, target.path != "/",
              (try? fm.attributesOfItem(atPath: target.path)) == nil,
              !target.path.hasPrefix(source.path + "/") else {
            throw Libgit2Error(code: -1, klass: 0,
                message: "worktree destination already exists or is invalid: '\(target.path)'")
        }
        let linked = try Repository.open(at: source)
        if let submodule = try checkedOutSubmodule(in: linked) {
            throw Libgit2Error(code: -1, klass: 0, message: "worktree '\(name)' contains submodule '\(submodule)'")
        }
        let admin = commonDir.appendingPathComponent("worktrees").appendingPathComponent(name)
            .resolvingSymlinksInPath().standardizedFileURL
        guard let gitDir = try linked.gitDir(),
              URL(fileURLWithPath: gitDir).resolvingSymlinksInPath().standardizedFileURL == admin else {
            throw Libgit2Error(code: -1, klass: 0, message: "worktree '\(name)' has inconsistent registration")
        }
        let gitFile = source.appendingPathComponent(".git")
        let originalGitFile = try Data(contentsOf: gitFile)
        let backlink = admin.appendingPathComponent("gitdir")
        let originalBacklink = try Data(contentsOf: backlink)
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let canonicalTarget = target.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(target.lastPathComponent).standardizedFileURL
        guard !canonicalTarget.path.hasPrefix(source.path + "/") else {
            throw Libgit2Error(code: -1, klass: 0, message: "cannot move a worktree into itself")
        }
        try fm.moveItem(at: source, to: canonicalTarget)
        do {
            try Data("gitdir: \(admin.path)\n".utf8)
                .write(to: canonicalTarget.appendingPathComponent(".git"), options: .atomic)
            try Data((canonicalTarget.appendingPathComponent(".git").path + "\n").utf8)
                .write(to: backlink, options: .atomic)
        } catch {
            // Restore registration before putting the unchanged checkout back.
            // A failed rollback is surfaced; its surviving files are retained.
            try originalBacklink.write(to: backlink, options: .atomic)
            try originalGitFile.write(to: canonicalTarget.appendingPathComponent(".git"), options: .atomic)
            try fm.moveItem(at: canonicalTarget, to: source)
            throw error
        }
    }
}
