import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Android)
import Android
#elseif os(Windows)
import ucrt
#endif
import CGitKit

/// One worktree known to a repository.
public struct WorktreeInfo: Sendable, Equatable {
    /// The worktree's name. For linked worktrees, this is the administrative
    /// name; for the primary worktree, this is the directory's last path
    /// component.
    public let name: String
    /// Filesystem location of the working tree.
    public let path: URL
    /// Full 40-character SHA pointed at by the worktree's HEAD, or nil
    /// for an unborn/missing HEAD, or an unreadable/corrupt linked HEAD.
    public let head: String?
    /// True when the worktree is locked.
    public let isLocked: Bool
    /// True when libgit2 considers the worktree prunable without force
    /// options (typically because its working tree has disappeared).
    public let isPrunable: Bool
}

extension Repository {

    /// Add a linked worktree at `path`, checking out `branch`.
    ///
    /// If `branch` does not exist, it is created at `startPoint` (default:
    /// `HEAD`) first, like `git worktree add <path> -b <branch> [<start-point>]`.
    /// As with real git, a `startPoint` that resolves to a remote-tracking
    /// branch (e.g. `"origin/main"`) is set as the new branch's upstream.
    /// If `branch` already exists, that branch is used as-is and `startPoint`
    /// is ignored. The worktree name follows real git's default: the target
    /// directory's last path component, with a numeric suffix added when
    /// that administrative name is taken. Missing leading directories of
    /// `path` are created first, as `git worktree add` does; when the add
    /// fails, those this call created are removed again while empty. `.`
    /// and `..` components of `path` are resolved lexically first.
    public func worktreeAdd(
        path: URL,
        branch: String,
        startPoint: String = "HEAD",
        force: Bool = false
    ) throws {
        _ = try worktreeAdd(
            path: path, branch: branch, startPoint: startPoint, force: force, preparing: nil)
    }

    /// Add a linked worktree at `path`, checking out `branch`, and let
    /// `preparation` prepare the worktree's own repository before its first
    /// checkout. Branch and name selection, and the leading directories
    /// created for `path`, are those of
    /// ``worktreeAdd(path:branch:startPoint:force:)``.
    ///
    /// libgit2 creates the worktree's private git directory, its `.git` file
    /// and `HEAD` without an index or a file in it. The linked worktree is
    /// then opened — its git directory `.git/worktrees/<name>`, its common
    /// directory (objects, refs, config) the primary repository's — and
    /// handed to `preparation`; the worktree's initial checkout runs on that
    /// same repository afterwards, exactly once. It inherits this
    /// repository's include policy.
    ///
    /// - Returns: The linked worktree's repository `preparation` was given.
    /// - Throws: What `preparation` or the checkout threw, as is, after
    ///   pruning the worktree (its git directory and working directory, both
    ///   created by this call) and the leading directories this call created
    ///   for `path` while they are empty, and deleting `branch` if this call
    ///   created it and it still points there. When libgit2's own add fails after
    ///   making the worktree — its open of the new worktree refusing an
    ///   include, say — the worktree is removed only while both directories
    ///   hold exactly the files the add wrote, unchanged; otherwise it is
    ///   kept, and so is the branch.
    ///   Adds through GitKit take turns per repository for the whole call,
    ///   so another add on the same repository from inside `preparation` is
    ///   refused.
    @discardableResult
    public func worktreeAdd(
        path: URL,
        branch: String,
        startPoint: String = "HEAD",
        force: Bool = false,
        preparation: RepositoryPreparation
    ) throws -> Repository {
        guard let worktree = try worktreeAdd(
            path: path, branch: branch, startPoint: startPoint, force: force,
            preparing: preparation) else {
            throw Libgit2Error(code: -1, klass: 0, message: "worktree add returned no repository")
        }
        return worktree
    }

    /// The worktree's repository when there is a preparation, else nil: the
    /// unprepared add checks out inside libgit2 as it always has.
    private func worktreeAdd(
        path: URL,
        branch: String,
        startPoint: String,
        force: Bool,
        preparing preparation: RepositoryPreparation?
    ) throws -> Repository? {
        // `.` and `..` resolved up front: libgit2's mkdir of `x/y/../slot`
        // fails while `y` is missing, and the leading directories made and
        // rolled back are those of this one path.
        let path = path.standardizedFileURL
        let preferredName = path.lastPathComponent
        guard !preferredName.isEmpty, preferredName != "/" else {
            throw Libgit2Error(code: -1, klass: 0,
                message: "worktree path must have a final path component")
        }
        // Adds through GitKit take turns per common directory for the whole
        // add, rollback included (`gitkit-worktree-add.lock`, exclusive like
        // git's own locks; `git worktree add` doesn't take part).
        let commonDir = try repositoryCommonDir()
        let adminDir = commonDir.appendingPathComponent("worktrees")
        var lock: OpaquePointer?
        try check(gitkit_lockfile_acquire(&lock, commonDir.appendingPathComponent("gitkit-worktree-add").path))
        defer { gitkit_lockfile_release(lock) }

        let name = try uniqueWorktreeName(preferred: preferredName)

        var branchRef: OpaquePointer?
        var createdBranch: CreatedBranch?
        let branchLookupRC = git_branch_lookup(&branchRef, repo, branch, GIT_BRANCH_LOCAL)
        if branchLookupRC == GIT_ENOTFOUND.rawValue {
            let created = try createWorktreeBranch(named: branch, startPoint: startPoint)
            branchRef = created.ref
            createdBranch = created
        } else {
            try check(branchLookupRC)
        }
        defer { git_reference_free(branchRef) }

        var opts = git_worktree_add_options()
        try check(git_worktree_add_options_init(
            &opts, UInt32(GIT_WORKTREE_ADD_OPTIONS_VERSION)))
        opts.ref = branchRef
        let checkoutStrategy = force
            ? UInt32(GIT_CHECKOUT_FORCE.rawValue)
            : UInt32(GIT_CHECKOUT_SAFE.rawValue)
        // Prepared, libgit2 writes neither files nor an index: without an
        // index file the deferred checkout is an initial one, as libgit2's
        // own would have been.
        opts.checkout_options.checkout_strategy = preparation == nil
            ? checkoutStrategy
            : UInt32(GIT_CHECKOUT_NONE.rawValue)
                | UInt32(GIT_CHECKOUT_DONT_UPDATE_INDEX.rawValue)
                | UInt32(GIT_CHECKOUT_DONT_WRITE_INDEX.rawValue)

        // libgit2 rolls nothing back when the add fails part way. GitKit's
        // add removes the worktree it made only while both directories hold
        // exactly the files it wrote, unchanged (`gitkit_worktree_add`).
        // What else it may have made, of what isn't there now, is removed
        // only while empty (see `CreatedWorktreePaths`).
        let gitDir = adminDir.appendingPathComponent(name)
        let created = CreatedWorktreePaths(
            adminDir: Self.exists(adminDir) ? nil : adminDir,
            gitDir: Self.exists(gitDir) ? nil : gitDir,
            workdir: Self.exists(path) ? nil : path,
            leadingDirs: Self.missingAncestors(of: path))

        var worktree: OpaquePointer?
        var made = Int32(GITKIT_WORKTREE_ADD_NOT_MADE)
        do {
            // libgit2 opens the new worktree's repository itself, reading
            // the shared config: this repository's include policy covers
            // that open, as `Repository.open(at:includePolicy:)` does.
            let restoreThreadPolicy = includePolicy.map(ConfigIncludePolicyBox.init)?
                .setForCurrentThread()
            defer { restoreThreadPolicy?() }
            // libgit2 makes only the worktree directory itself; git creates
            // its leading directories first (`safe_create_leading_directories`).
            // From the same standardized URLs the list holds, so that what
            // is made is exactly what a rollback removes.
            if let deepest = created.leadingDirs.first {
                try FileManager.default.createDirectory(at: deepest, withIntermediateDirectories: true)
            }
            try name.withCString { nameC in
                try path.path.withCString { pathC in
                    _ = try check(gitkit_worktree_add(
                        &worktree, repo, nameC, pathC, &opts, &made))
                }
            }
        } catch {
            // Once the add made the worktree, its two directories were
            // rolled back with it, or kept; either way not touched here
            // again: what now holds a kept one's name is someone else's.
            if made == GITKIT_WORKTREE_ADD_NOT_MADE {
                created.remove()
            } else {
                CreatedWorktreePaths(
                    adminDir: created.adminDir, gitDir: nil, workdir: nil,
                    leadingDirs: created.leadingDirs).remove()
            }
            // A worktree kept still has the branch checked out.
            if let createdBranch, made != GITKIT_WORKTREE_ADD_KEPT {
                deleteCreatedBranch(createdBranch)
            }
            throw error
        }
        git_worktree_free(worktree)
        guard let preparation else { return nil }

        do {
            return try checkoutPreparedWorktree(
                at: path, preparation: preparation, strategy: checkoutStrategy)
        } catch {
            // The add succeeded, so its exclusive mkdirs made both
            // directories: prune them as git does, then what is left empty.
            pruneCreatedWorktree(named: name)
            created.remove()
            if let createdBranch {
                deleteCreatedBranch(createdBranch)
            }
            throw error
        }
    }

    /// A branch this add created, and the upstream config it wrote for it.
    private struct CreatedBranch {
        var ref: OpaquePointer?
        var upstreamRemote: String?
        var upstreamMerge: String?
    }

    /// Deletes a branch this add created, only while it still points where
    /// the add created it: one moved meanwhile is someone else's work, and
    /// keeps its config too. Of its config, only the upstream the add wrote
    /// goes, and only while unchanged (`gitkit_branch_delete_created`).
    private func deleteCreatedBranch(_ branch: CreatedBranch) {
        _ = gitkit_branch_delete_created(branch.ref, branch.upstreamRemote, branch.upstreamMerge)
    }

    /// Opens the linked worktree at `path`, prepares it and checks it out.
    private func checkoutPreparedWorktree(
        at path: URL,
        preparation: RepositoryPreparation,
        strategy: UInt32
    ) throws -> Repository {
        let worktree = try Repository.open(at: path, includePolicy: includePolicy)
        try preparation.prepare(worktree)

        var checkoutOpts = git_checkout_options()
        try check(git_checkout_options_init(
            &checkoutOpts, UInt32(GIT_CHECKOUT_OPTIONS_VERSION)))
        checkoutOpts.checkout_strategy = strategy
        try check(git_checkout_head(worktree.repo, &checkoutOpts))
        return worktree
    }

    /// Removes a worktree this call created: its private git directory and
    /// its working directory, which libgit2 created exclusively. The
    /// operation's own error matters more than a failed cleanup.
    private func pruneCreatedWorktree(named name: String) {
        var worktree: OpaquePointer?
        guard git_worktree_lookup(&worktree, repo, name) == 0 else { return }
        defer { git_worktree_free(worktree) }

        var opts = git_worktree_prune_options()
        guard git_worktree_prune_options_init(
            &opts, UInt32(GIT_WORKTREE_PRUNE_OPTIONS_VERSION)) == 0 else { return }
        opts.flags =
            UInt32(GIT_WORKTREE_PRUNE_VALID.rawValue)
            | UInt32(GIT_WORKTREE_PRUNE_LOCKED.rawValue)
            | UInt32(GIT_WORKTREE_PRUNE_WORKING_TREE.rawValue)
        _ = git_worktree_prune(worktree, &opts)
    }

    /// List worktrees with `git worktree list` semantics.
    ///
    /// The primary worktree is returned first, followed by linked worktrees.
    /// When called from a linked worktree, the primary worktree is still
    /// returned first rather than treating the current linked worktree as
    /// primary.
    public func worktreeList() throws -> [WorktreeInfo] {
        var result = [try primaryWorktreeInfo()]
        result.append(contentsOf: try linkedWorktreeList())
        return result
    }

    /// List linked worktrees registered for this repository.
    ///
    /// This wraps libgit2's linked-worktree list, so the primary worktree is
    /// not included. Entries that disappear after enumeration are skipped;
    /// an unreadable linked HEAD is reported as nil.
    public func linkedWorktreeList() throws -> [WorktreeInfo] {
        try linkedWorktreeList(names: linkedWorktreeNames())
    }

    // Consume a snapshot separately so disappearance after enumeration is testable.
    func linkedWorktreeList(names: [String]) throws -> [WorktreeInfo] {
        var result: [WorktreeInfo] = []
        result.reserveCapacity(names.count)
        for name in names {
            try Task.checkCancellation()

            guard let worktree = try lookupWorktree(name: name, allowMissing: true) else { continue }
            defer { git_worktree_free(worktree) }

            result.append(try worktreeInfo(name: name, worktree: worktree))
        }
        return result
    }

    /// Remove a linked worktree by name.
    ///
    /// With `force == false`, the linked worktree must be clean. With
    /// `force == true`, local changes and locked worktrees are removed.
    public func worktreeRemove(name: String, force: Bool = false) throws {
        let worktree = try lookupWorktree(name: name)
        defer { git_worktree_free(worktree) }

        if !force {
            try ensureWorktreeUnlocked(worktree, name: name)
            try ensureWorktreeClean(worktree, name: name)
        }

        var opts = git_worktree_prune_options()
        git_error_clear()
        try check(git_worktree_prune_options_init(
            &opts, UInt32(GIT_WORKTREE_PRUNE_OPTIONS_VERSION)))
        opts.flags =
            UInt32(GIT_WORKTREE_PRUNE_VALID.rawValue)
            | UInt32(GIT_WORKTREE_PRUNE_WORKING_TREE.rawValue)
        if force {
            opts.flags |= UInt32(GIT_WORKTREE_PRUNE_LOCKED.rawValue)
        }

        git_error_clear()
        try checkWorktree(git_worktree_prune(worktree, &opts), "worktree prune failed for '\(name)'")
    }

    /// Prune administrative data for worktrees that no longer have a
    /// working directory, like `git worktree prune`. Locked worktrees and
    /// ones whose working directory is still present are left alone.
    ///
    /// - Returns: the names of the worktrees that were pruned.
    @discardableResult
    public func worktreePrune() throws -> [String] {
        try worktreePrune(names: linkedWorktreeNames())
    }

    func worktreePrune(names: [String]) throws -> [String] {
        var pruned: [String] = []
        for name in names {
            try Task.checkCancellation()

            guard let worktree = try lookupWorktree(name: name, allowMissing: true) else { continue }
            defer { git_worktree_free(worktree) }

            var opts = git_worktree_prune_options()
            git_error_clear()
            try check(git_worktree_prune_options_init(
                &opts, UInt32(GIT_WORKTREE_PRUNE_OPTIONS_VERSION)))

            git_error_clear()
            let prunableRC = git_worktree_is_prunable(worktree, &opts)
            try checkWorktree(prunableRC, "worktree prune check failed for '\(name)'")
            guard prunableRC > 0 else { continue }

            git_error_clear()
            try checkWorktree(git_worktree_prune(worktree, &opts), "worktree prune failed for '\(name)'")
            pruned.append(name)
        }
        return pruned
    }

    private func createWorktreeBranch(
        named branch: String,
        startPoint: String
    ) throws -> CreatedBranch {
        var startObject: OpaquePointer?
        try check(git_revparse_single(&startObject, repo, startPoint))
        defer { git_object_free(startObject) }

        var startOID = git_object_id(startObject)?.pointee ?? git_oid()
        var startCommit: OpaquePointer?
        try check(git_commit_lookup(&startCommit, repo, &startOID))
        defer { git_commit_free(startCommit) }

        var branchRef: OpaquePointer?
        try check(git_branch_create(&branchRef, repo, branch, startCommit, 0))

        // Real git enables tracking by default when the start-point is a
        // remote-tracking branch (`branch.autoSetupMerge`'s default of
        // `true`); mirror that so `currentBranchUpstream()`/status/push
        // behave the same as `git worktree add -b <branch> <path> <ref>`.
        var created = CreatedBranch(ref: branchRef)
        if let upstream = remoteTrackingShorthand(ofStartPoint: startPoint) {
            try check(git_branch_set_upstream(branchRef, upstream))
            // What it wrote, for a rollback to remove exactly that.
            created.upstreamRemote = try configGet("branch.\(branch).remote")
            created.upstreamMerge = try configGet("branch.\(branch).merge")
        }

        return created
    }

    /// If `startPoint` resolves (via the same DWIM rules git itself uses:
    /// `refs/<p>`, `refs/tags/<p>`, `refs/heads/<p>`, `refs/remotes/<p>`,
    /// `refs/remotes/<p>/HEAD`, in that order) to a remote-tracking branch,
    /// its shorthand (e.g. `"origin/main"`) for use with
    /// `git_branch_set_upstream`. `nil` for local branches, tags, and
    /// detached commit-ishes.
    private func remoteTrackingShorthand(ofStartPoint startPoint: String) -> String? {
        var startRef: OpaquePointer?
        guard git_reference_dwim(&startRef, repo, startPoint) == 0 else { return nil }
        defer { git_reference_free(startRef) }

        guard let nameC = git_reference_name(startRef) else { return nil }
        let name = String(cString: nameC)
        let prefix = "refs/remotes/"
        guard name.hasPrefix(prefix) else { return nil }
        return String(name.dropFirst(prefix.count))
    }

    /// The first of `preferred`, `preferred1`, … that is neither a listed
    /// worktree nor an administrative directory left over from one that
    /// never completed (libgit2 lists only complete ones).
    private func uniqueWorktreeName(preferred: String) throws -> String {
        let names = Set(try linkedWorktreeNames())
        let adminDir = try repositoryCommonDir().appendingPathComponent("worktrees")
        func taken(_ name: String) -> Bool {
            names.contains(name) || Self.exists(adminDir.appendingPathComponent(name))
        }
        guard taken(preferred) else { return preferred }

        var suffix = 1
        while taken("\(preferred)\(suffix)") {
            suffix += 1
        }
        return "\(preferred)\(suffix)"
    }

    private static func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    /// The ancestors of `path` that don't exist yet, deepest first.
    private static func missingAncestors(of path: URL) -> [URL] {
        var missing: [URL] = []
        var dir = path.standardizedFileURL
        // At a root, `deletingLastPathComponent()` appends `..` rather than
        // stopping: walk only while the parent is a strictly shorter path.
        while dir.pathComponents.count > 1 {
            let parent = dir.deletingLastPathComponent().standardizedFileURL
            guard parent.pathComponents.count < dir.pathComponents.count,
                  !exists(parent) else { break }
            missing.append(parent)
            dir = parent
        }
        return missing
    }

    private func checkWorktree(_ rc: Int32, _ fallback: String) throws {
        // libgit2 can fail without setting an error (missing/incomplete admin directory).
        if rc < 0 && (git_error_last()?.pointee.klass ?? 0) == 0 {
            git_error_set_str(Int32(GIT_ERROR_WORKTREE.rawValue), fallback)
        }
        try check(rc)
    }

    private func lookupWorktree(name: String, allowMissing: Bool = false) throws -> OpaquePointer? {
        var worktree: OpaquePointer?
        git_error_clear()
        let rc = git_worktree_lookup(&worktree, repo, name)
        if allowMissing && rc == GIT_ENOTFOUND.rawValue { return nil }
        try checkWorktree(rc, "worktree lookup failed for '\(name)'")
        return worktree
    }

    private func linkedWorktreeNames() throws -> [String] {
        var names = git_strarray()
        git_error_clear()
        try checkWorktree(git_worktree_list(&names, repo), "worktree list failed")
        defer { git_strarray_dispose(&names) }

        var result: [String] = []
        result.reserveCapacity(names.count)
        for i in 0..<names.count {
            if let nameC = names.strings?[i] {
                result.append(String(cString: nameC))
            }
        }
        return result
    }

    private func primaryWorktreeInfo() throws -> WorktreeInfo {
        let path = try primaryWorktreeURL()
        return WorktreeInfo(
            name: path.lastPathComponent,
            path: path,
            head: try primaryWorktreeHeadOID(),
            isLocked: false,
            isPrunable: false)
    }

    private func primaryWorktreeURL() throws -> URL {
        if git_repository_is_worktree(repo) != 0 {
            let commonDir = try repositoryCommonDir()
            if commonDir.lastPathComponent == ".git" {
                return commonDir.deletingLastPathComponent()
            }
            return commonDir
        }

        if let workdirC = git_repository_workdir(repo) {
            return URL(fileURLWithPath: String(cString: workdirC), isDirectory: true)
        }

        guard let pathC = git_repository_path(repo) else {
            throw Libgit2Error(code: -1, klass: 0,
                message: "repository has no path")
        }
        return URL(fileURLWithPath: String(cString: pathC), isDirectory: true)
    }

    private func primaryWorktreeHeadOID() throws -> String? {
        guard git_repository_is_worktree(repo) != 0 else {
            return try repositoryHeadOID(in: repo)
        }

        let commonDir = try repositoryCommonDir()
        var primaryRepo: OpaquePointer?
        git_error_clear()
        try check(git_repository_open_bare(&primaryRepo, commonDir.path))
        defer { git_repository_free(primaryRepo) }
        return try repositoryHeadOID(in: primaryRepo)
    }

    private func repositoryCommonDir() throws -> URL {
        guard let commonDirC = git_repository_commondir(repo) else {
            throw Libgit2Error(code: -1, klass: 0,
                message: "repository has no common directory")
        }
        return URL(fileURLWithPath: String(cString: commonDirC), isDirectory: true)
    }

    private func worktreeInfo(
        name: String,
        worktree: OpaquePointer?
    ) throws -> WorktreeInfo {
        guard let pathC = git_worktree_path(worktree) else {
            throw Libgit2Error(code: -1, klass: 0,
                message: "worktree '\(name)' has no path")
        }
        let path = URL(fileURLWithPath: String(cString: pathC), isDirectory: true)
        let locked = try worktreeIsLocked(worktree)
        var pruneOpts = git_worktree_prune_options()
        git_error_clear()
        try check(git_worktree_prune_options_init(
            &pruneOpts, UInt32(GIT_WORKTREE_PRUNE_OPTIONS_VERSION)))
        git_error_clear()
        let prunableRC = git_worktree_is_prunable(worktree, &pruneOpts)
        try checkWorktree(prunableRC, "worktree prune check failed for '\(name)'")

        return WorktreeInfo(
            name: name,
            path: path,
            head: try worktreeHeadOID(name: name, worktree: worktree),
            isLocked: locked,
            isPrunable: prunableRC > 0)
    }

    private func worktreeHeadOID(name: String, worktree: OpaquePointer?) throws -> String? {
        let restoreThreadPolicy = includePolicy.map { ConfigIncludePolicyBox($0).setForCurrentThread() }
        defer { restoreThreadPolicy?() }
        var linkedRepo: OpaquePointer?
        git_error_clear()
        let rc = git_repository_open_from_worktree(&linkedRepo, worktree)
        if rc == GIT_ENOTFOUND.rawValue { return nil }
        try checkWorktree(rc, "could not open worktree '\(name)' for HEAD")
        defer { git_repository_free(linkedRepo) }
        return try repositoryHeadOID(in: linkedRepo, tolerateUnreadable: true)
    }

    private func repositoryHeadOID(in repository: OpaquePointer?, tolerateUnreadable: Bool = false) throws -> String? {
        var head: OpaquePointer?
        git_error_clear()
        let rc = git_repository_head(&head, repository)
        defer { git_reference_free(head) }
        if rc == GIT_EUNBORNBRANCH.rawValue || rc == GIT_ENOTFOUND.rawValue {
            return nil
        }
        // Only reference reads are optional: repository opens and config policy failures still throw.
        if tolerateUnreadable && rc < 0 && rc != GIT_EUSER.rawValue,
           let klass = git_error_last()?.pointee.klass,
           klass == GIT_ERROR_REFERENCE.rawValue || klass == GIT_ERROR_OS.rawValue {
            return nil
        }
        try checkWorktree(rc, "worktree HEAD read failed")
        guard let oid = git_reference_target(head) else { return nil }
        return formatOID(oid)
    }

    private func ensureWorktreeUnlocked(
        _ worktree: OpaquePointer?,
        name: String
    ) throws {
        if try worktreeIsLocked(worktree) {
            throw Libgit2Error(code: -1, klass: 0,
                message: "worktree '\(name)' is locked")
        }
    }

    private func worktreeIsLocked(_ worktree: OpaquePointer?) throws -> Bool {
        var reason = git_buf()
        git_error_clear()
        let rc = git_worktree_is_locked(&reason, worktree)
        defer { git_buf_dispose(&reason) }
        try checkWorktree(rc, "worktree lock check failed")
        return rc > 0
    }

    private func ensureWorktreeClean(
        _ worktree: OpaquePointer?,
        name: String
    ) throws {
        guard let pathC = git_worktree_path(worktree) else { return }
        let path = String(cString: pathC)
        guard FileManager.default.fileExists(atPath: path) else { return }

        let linkedRepo = try Repository.open(at: URL(fileURLWithPath: path, isDirectory: true))
        if let submodule = try checkedOutSubmodule(in: linkedRepo) {
            throw Libgit2Error(code: -1, klass: 0,
                message: "worktree '\(name)' contains submodule '\(submodule)'; use force to remove it")
        }
        if try !linkedRepo.status().isClean {
            throw Libgit2Error(code: -1, klass: 0,
                message: "worktree '\(name)' contains local changes; use force to remove it")
        }
    }

    private func checkedOutSubmodule(in repository: Repository) throws -> String? {
        let payload = WorktreeSubmoduleScanPayload()
        let rc = git_submodule_foreach(
            repository.repo,
            { submodule, nameC, rawPayload in
                guard let submodule, let rawPayload else { return -1 }
                guard git_submodule_wd_id(submodule) != nil else { return 0 }

                let payload = Unmanaged<WorktreeSubmoduleScanPayload>
                    .fromOpaque(rawPayload)
                    .takeUnretainedValue()
                payload.name = nameC.map { String(cString: $0) } ?? "<unknown>"
                return 1
            },
            Unmanaged.passUnretained(payload).toOpaque())

        if rc < 0 { try check(rc) }
        return payload.name
    }
}

/// Directories a failed `git_worktree_add` may have made: each was absent
/// before the add. Nothing proves libgit2 made one rather than another
/// writer in the meantime (`git worktree add` and raw libgit2 don't take
/// GitKit's lock, and write the same files), so each is removed only while
/// empty, by one call that checks and removes together (`rmdir`); one with
/// anything in it is kept.
struct CreatedWorktreePaths {
    let adminDir: URL?
    let gitDir: URL?
    let workdir: URL?
    /// The working directory's leading directories made for the add,
    /// deepest first.
    var leadingDirs: [URL] = []

    func remove() {
        // Children first: the administrative directory holds the git one,
        // the leading directories the working one.
        for dir in [gitDir, workdir, adminDir].compactMap({ $0 }) + leadingDirs {
            _ = Self.removeIfEmpty(dir)
        }
    }

    /// Removes `dir` only if it is empty, atomically.
    static func removeIfEmpty(_ dir: URL) -> Bool {
        dir.withUnsafeFileSystemRepresentation { path -> Bool in
            guard let path else { return false }
            #if os(Windows)
            return String(cString: path).withCString(encodedAs: UTF16.self) { _wrmdir($0) } == 0
            #else
            return rmdir(path) == 0
            #endif
        }
    }
}

private final class WorktreeSubmoduleScanPayload {
    var name: String?
}
