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
        let linked = try Repository.open(at: source, includePolicy: includePolicy)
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
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let canonicalTarget = target.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(target.lastPathComponent).standardizedFileURL
        guard !canonicalTarget.path.hasPrefix(source.path + "/") else {
            throw Libgit2Error(code: -1, klass: 0, message: "cannot move a worktree into itself")
        }
        try fm.moveItem(at: source, to: canonicalTarget)
        var gitFileUpdated = false
        do {
            try Data("gitdir: \(admin.path)\n".utf8)
                .write(to: canonicalTarget.appendingPathComponent(".git"), options: .atomic)
            gitFileUpdated = true
            try Data((canonicalTarget.appendingPathComponent(".git").path + "\n").utf8)
                .write(to: backlink, options: .atomic)
        } catch {
            // The backlink is written atomically, last: a failed write leaves
            // it unchanged. Attempt every remaining rollback step independently.
            var rollbackErrors: [String] = []
            if gitFileUpdated {
                do {
                    try originalGitFile.write(to: canonicalTarget.appendingPathComponent(".git"), options: .atomic)
                } catch { rollbackErrors.append("restore .git: \(error)") }
            }
            do { try fm.moveItem(at: canonicalTarget, to: source) }
            catch { rollbackErrors.append("restore checkout: \(error)") }
            if !rollbackErrors.isEmpty {
                let details = rollbackErrors.joined(separator: "; ")
                throw Libgit2Error(code: -1, klass: 0,
                    message: "worktree move failed: \(error); rollback failed: \(details)")
            }
            throw error
        }
    }
}
