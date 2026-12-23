import Foundation
import CGitKit

/// An open libgit2 repository — the handle every operation in this module
/// is a method on, mirroring libgit2's own `git_repository *` model.
///
/// `Repository` is the pure-SDK face: it performs **no** access gating and
/// reads **no** ambient environment. Open it, call operations, let ARC free
/// it. Hosts that gate file access (sandboxes, shell embedders) authorize
/// paths *before* opening and wrap calls in whatever isolation they need —
/// see SwiftPorts' `GitClient`, which layers exactly that on top.
///
/// Not thread-safe (libgit2 repositories aren't): confine an instance to
/// one task/thread at a time.
public final class Repository {

    /// The raw `git_repository *`. Internal: the SDK's typed surface is the
    /// API; code that genuinely needs raw libgit2 opens its own
    /// `git_repository` through the re-exported C API rather than borrowing
    /// this handle. `nil` once ``invalidate()`` ran: libgit2 freed the
    /// handle of a prepared clone that failed after its preparation. Read
    /// it through ``repo``, which refuses an invalidated handle.
    private(set) var pointer: OpaquePointer?

    /// The handle every operation uses — the conventional libgit2 parameter
    /// name. An invalidated repository stops the process here, in every
    /// build configuration, rather than hand libgit2 freed memory.
    var repo: OpaquePointer {
        guard let pointer else {
            fatalError("Repository used after the clone that created it failed; libgit2 freed its handle")
        }
        return pointer
    }

    /// Whether `deinit` frees ``pointer``: false only while libgit2 owns a
    /// clone's handle, between its preparation and `git_clone` returning.
    private var ownsPointer: Bool

    /// The include policy registered for this repository (C holds its
    /// payload); see ``setIncludePolicy(_:)``.
    var includePolicy: ConfigIncludePolicy?

    /// Per-repository signer; process defaults are consulted only when nil.
    var signer: (any GitSigner)?

    /// The levels ``addConfigFile(at:level:)`` / ``addConfigEntries(_:level:name:)``
    /// replaced, which an explicit config scope then names exactly.
    var addedConfigLevels: Set<ConfigLevel> = []

    init(pointer: OpaquePointer, ownsPointer: Bool = true) {
        self.pointer = pointer
        self.ownsPointer = ownsPointer
        // Opened in an operation configuration scope, the handle read its
        // levels, which an explicit config scope then names as added ones.
        for level in [ConfigLevel.system, .xdg, .global, .app]
        where gitkit_config_scope_has_level(level.libgit2) != 0 {
            addedConfigLevels.insert(level)
        }
    }

    deinit {
        guard let pointer, ownsPointer else { return }
        if includePolicy != nil {
            gitkit_config_set_include_callback(pointer, nil, nil)
        }
        git_repository_free(pointer)
    }

    /// Whether the handle is still usable; false after ``invalidate()``.
    var isValid: Bool { pointer != nil }

    /// Takes over a handle libgit2 gave back at the end of a clone.
    func adoptPointer() {
        ownsPointer = true
    }

    /// Forgets a handle someone else frees (or freed), dropping its include
    /// policy registration first, which is keyed by the handle's address.
    /// Every later use of ``repo`` stops the process.
    func invalidate() {
        dropIncludePolicyRegistration()
        pointer = nil
        ownsPointer = false
    }

    /// Removes the include policy registered for the handle's address and
    /// forgets it here.
    func dropIncludePolicyRegistration() {
        if let pointer, includePolicy != nil {
            gitkit_config_set_include_callback(pointer, nil, nil)
        }
        includePolicy = nil
    }

    /// The repository's working-directory URL, `nil` for bare repos.
    public var workdirURL: URL? {
        guard let cstr = git_repository_workdir(repo) else { return nil }
        return URL(fileURLWithPath: String(cString: cstr), isDirectory: true)
    }

    /// `workdirURL` or a thrown error — for worktree operations that make
    /// no sense on a bare repository.
    func requireWorkdir() throws -> URL {
        guard let url = workdirURL else {
            throw Libgit2Error(code: -1, klass: 0,
                message: "operation requires a working directory (bare repository)")
        }
        return url
    }

    // MARK: Lifecycle

    /// Open the repository at (or above) `url`, exactly like
    /// `git_repository_open_ext` with default flags.
    ///
    /// - Parameter includePolicy: Authorises the `[include]` / `[includeIf]`
    ///   files this repository's config reads, starting with the ones read
    ///   by the open itself. A refused include fails the open. `nil` keeps
    ///   the process default (``ConfigIncludePolicy/setDefault(_:)``), if any.
    public static func open(
        at url: URL, includePolicy: ConfigIncludePolicy? = nil
    ) throws -> Repository {
        Libgit2.ensureInitialized()
        // The thread policy covers the reads of the open itself; a nested
        // open from a callback restores the outer one when it is done.
        let box = includePolicy.map(ConfigIncludePolicyBox.init)
        let restoreThreadPolicy = box?.setForCurrentThread()
        defer { restoreThreadPolicy?() }

        var repo: OpaquePointer?
        try check(git_repository_open_ext(&repo, url.path, 0, nil))
        guard let repo else {
            throw Libgit2Error(code: -1, klass: 0, message: "git_repository_open_ext returned no repository")
        }
        let opened = Repository(pointer: repo)
        if includePolicy != nil { try opened.setIncludePolicy(includePolicy) }
        return opened
    }

    /// Initialise a brand-new repository at `url` (creating the directory
    /// if needed) and return it open. Mirrors `git init` semantics.
    ///
    /// - Parameters:
    ///   - bare: Create a bare repo (`init --bare`) — no working tree.
    ///   - initialBranch: Override the default branch name (real git uses
    ///     `init.defaultBranch`, falling back to `master`).
    ///   - reinit: If `true`, succeed silently when the directory is
    ///     already a repo. If `false` (the default), libgit2 errors.
    @discardableResult
    public static func initialize(
        at url: URL,
        bare: Bool = false,
        initialBranch: String? = nil,
        reinit: Bool = false
    ) throws -> Repository {
        Libgit2.ensureInitialized()
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true)

        var opts = git_repository_init_options()
        try check(git_repository_init_init_options(
            &opts, UInt32(GIT_REPOSITORY_INIT_OPTIONS_VERSION)))

        var flags: UInt32 = UInt32(GIT_REPOSITORY_INIT_MKDIR.rawValue)
            | UInt32(GIT_REPOSITORY_INIT_MKPATH.rawValue)
        if bare { flags |= UInt32(GIT_REPOSITORY_INIT_BARE.rawValue) }
        if !reinit { flags |= UInt32(GIT_REPOSITORY_INIT_NO_REINIT.rawValue) }
        opts.flags = flags

        // libgit2 holds a non-owning pointer into `initial_head`; keep
        // the C string alive across the call by going through withCString.
        var repo: OpaquePointer?
        if let branch = initialBranch {
            try branch.withCString { ptr in
                opts.initial_head = ptr
                try check(git_repository_init_ext(&repo, url.path, &opts))
            }
        } else {
            try check(git_repository_init_ext(&repo, url.path, &opts))
        }
        guard let repo else {
            throw Libgit2Error(code: -1, klass: 0, message: "git_repository_init_ext returned no repository")
        }
        return Repository(pointer: repo)
    }

    // MARK: Read

    /// The URL configured for remote `name`, or `nil` when the remote
    /// doesn't exist or has an empty URL. Mirrors `git remote get-url`.
    public func remoteURL(named name: String) throws -> URL? {
        var remote: OpaquePointer?
        let rc = git_remote_lookup(&remote, repo, name)
        if rc == GIT_ENOTFOUND.rawValue { return nil }
        try check(rc)
        defer { git_remote_free(remote) }

        guard let cstr = git_remote_url(remote) else { return nil }
        let str = String(cString: cstr).trimmingCharacters(in: .whitespacesAndNewlines)
        return str.isEmpty ? nil : URL(string: str)
    }

    /// The short name of the currently checked-out branch (e.g. `"main"`),
    /// or `nil` on an unborn or detached HEAD. Mirrors
    /// `git branch --show-current`.
    public func currentBranch() throws -> String? {
        var head: OpaquePointer?
        let rc = git_repository_head(&head, repo)
        // Unborn (no commits yet) or detached HEAD → no current branch.
        if rc == GIT_EUNBORNBRANCH.rawValue || rc == GIT_ENOTFOUND.rawValue {
            return nil
        }
        try check(rc)
        defer { git_reference_free(head) }

        guard let cstr = git_reference_shorthand(head) else { return nil }
        let name = String(cString: cstr)
        // `git_reference_shorthand` returns "HEAD" when detached.
        return name == "HEAD" ? nil : name
    }

    /// The tracking branch configured for `localBranch`, in
    /// `"<remote>/<branch>"` form (e.g. `"origin/main"`), or `nil` when the
    /// branch doesn't exist or has no upstream. Mirrors
    /// `git rev-parse --abbrev-ref <branch>@{upstream}`.
    public func upstreamBranch(of localBranch: String) throws -> String? {
        // Resolve the local branch shorthand into its full refname.
        var branch: OpaquePointer?
        let lookupRC = git_branch_lookup(&branch, repo, localBranch, GIT_BRANCH_LOCAL)
        if lookupRC == GIT_ENOTFOUND.rawValue { return nil }
        try check(lookupRC)
        defer { git_reference_free(branch) }

        guard let refName = git_reference_name(branch) else { return nil }

        var buf = git_buf()
        let rc = git_branch_upstream_name(&buf, repo, refName)
        if rc == GIT_ENOTFOUND.rawValue { return nil }
        try check(rc)
        defer { git_buf_dispose(&buf) }

        guard let ptr = buf.ptr else { return nil }
        // Returns the full upstream refname, e.g. "refs/remotes/origin/main".
        // Strip the "refs/remotes/" prefix to mirror the
        // `git rev-parse --abbrev-ref --symbolic-full-name @{upstream}` output.
        let full = String(cString: ptr)
        let prefix = "refs/remotes/"
        return full.hasPrefix(prefix) ? String(full.dropFirst(prefix.count)) : full
    }

    // MARK: Write

    /// Check out `ref` — a branch name, tag, or commit SHA — updating the
    /// working tree (safe strategy) and pointing HEAD at it: attached for
    /// local branches, detached otherwise. Mirrors `git checkout <ref>`.
    public func checkout(ref: String) throws {
        var object: OpaquePointer?
        try check(git_revparse_single(&object, repo, ref))
        defer { git_object_free(object) }

        var opts = git_checkout_options()
        try check(git_checkout_options_init(&opts, UInt32(GIT_CHECKOUT_OPTIONS_VERSION)))
        opts.checkout_strategy = UInt32(GIT_CHECKOUT_SAFE.rawValue)

        try check(git_checkout_tree(repo, object, &opts))

        // After updating the working tree, point HEAD at the ref so
        // subsequent commits land on the right branch. For branch
        // names, use the full refname; for tags / SHAs, set head detached.
        var resolved: OpaquePointer?
        let lookupRC = git_branch_lookup(&resolved, repo, ref, GIT_BRANCH_LOCAL)
        if lookupRC == 0 {
            defer { git_reference_free(resolved) }
            if let name = git_reference_name(resolved) {
                try check(git_repository_set_head(repo, name))
                return
            }
        }
        // Not a local branch — detach HEAD onto the resolved object.
        let oid = git_object_id(object)
        try check(git_repository_set_head_detached(repo, oid))
    }

    /// Create remote `name` pointing at `url`, with the default fetch
    /// refspec. Mirrors `git remote add <name> <url>`. With the remote as
    /// typed, prefer ``addRemote(name:remote:)``: a `URL` can't always
    /// hold a scp-style remote exactly (see ``URL/gitRemote``).
    public func addRemote(name: String, url: URL) throws {
        try addRemote(name: name, remote: url.gitRemote)
    }

    /// Create remote `name` pointing at `remote` — a URL, a scp-style
    /// `[user@]host:path` or a path, stored exactly as given — with the
    /// default fetch refspec. Mirrors `git remote add <name> <url>`.
    public func addRemote(name: String, remote: String) throws {
        var handle: OpaquePointer?
        try check(git_remote_create(&handle, repo, name, remote))
        git_remote_free(handle)
    }

    /// Stage every tracked file that has working-tree changes —
    /// the libgit2 equivalent of `git add -u`. Untracked files are
    /// left alone.
    public func stageTrackedChanges() throws {
        var index: OpaquePointer?
        try check(git_repository_index(&index, repo))
        defer { git_index_free(index) }
        // `update_all` re-reads only paths that are already in
        // the index — exactly the `add -u` semantics we want.
        try check(git_index_update_all(index, nil, nil, nil))
        try check(git_index_write(index))
    }

    /// Stage `paths` into the index. An empty array stages everything
    /// (mirrors `git add -A`); otherwise each entry is staged exactly
    /// by path via `git_index_add_bypath`.
    public func add(paths: [String]) throws {
        var index: OpaquePointer?
        try check(git_repository_index(&index, repo))
        defer { git_index_free(index) }

        if paths.isEmpty {
            try Self.stageAll(index)
        } else {
            // Use `git_index_add_bypath` per path rather than
            // `git_index_add_all` with a pathspec — `add_all`
            // ignores the pathspec for new files and stages
            // every untracked entry, so `git add sub/file.txt`
            // ended up staging everything below the worktree
            // root. `add_bypath` stages exactly the named blob.
            for path in paths {
                _ = try path.withCString { cstr in
                    try check(git_index_add_bypath(index, cstr))
                }
            }
        }
        try check(git_index_write(index))
    }

    /// Reconcile tracked changes explicitly before discovering new files.
    /// The additive pass is injectable so deletion staging can be tested
    /// independently of whether libgit2's add-all also removes entries.
    static func stageAll(
        _ index: OpaquePointer?,
        addAll: (OpaquePointer?) -> Int32 = { git_index_add_all($0, nil, 0, nil, nil) }
    ) throws {
        try check(git_index_update_all(index, nil, nil, nil))
        try check(addAll(index))
    }

    /// Commit exactly what's staged in the index onto HEAD and return the
    /// `[branch sha]`-style details the CLI uses to mirror `git commit`'s
    /// summary line. Throws ``Libgit2Error`` with a `nothing to commit`
    /// flavour when the index matches HEAD and `allowEmpty == false`.
    ///
    /// `env` feeds the real-git identity precedence chain
    /// (`GIT_AUTHOR_*` / `GIT_COMMITTER_*`); see ``SignatureResolver``.
    /// `sign` follows `commit.gpgsign` by default. Explicit `.sign` and
    /// `.noSign` bypass all signing config; `.sign` passes its key verbatim
    /// and uses OpenPGP as a best-effort format hint for the installed signer.
    public func commitDetailed(
        message: String,
        author: Signature?,
        allowEmpty: Bool,
        env: [String: String] = ProcessInfo.processInfo.environment,
        sign: SignMode = .config
    ) throws -> Libgit2CommitDetails {
        // Commit exactly what's staged in the index — DO NOT
        // implicitly stage working-tree changes first. Callers that want
        // `commit -a` semantics should do their own explicit
        // `add(paths: [])` before calling this.
        var index: OpaquePointer?
        try check(git_repository_index(&index, repo))
        defer { git_index_free(index) }

        // Resolve parent commit (if any). Unborn HEAD = first commit.
        var parentOID = git_oid()
        var parent: OpaquePointer?
        var hasParent = false
        var head: OpaquePointer?
        let headRC = git_repository_head(&head, repo)
        if headRC == 0 {
            defer { git_reference_free(head) }
            if let target = git_reference_target(head) {
                parentOID = target.pointee
                try check(git_commit_lookup(&parent, repo, &parentOID))
                hasParent = true
            }
        } else if headRC != GIT_EUNBORNBRANCH.rawValue && headRC != GIT_ENOTFOUND.rawValue {
            try check(headRC)
        }
        defer { if hasParent { git_commit_free(parent) } }

        // Build a tree from the index.
        var treeOID = git_oid()
        try check(git_index_write_tree(&treeOID, index))

        // Refuse empty commits unless explicitly allowed. Compare
        // the new tree's OID to the parent's tree OID.
        if !allowEmpty, hasParent {
            let parentTreeOID = git_commit_tree_id(parent)
            let same = withUnsafePointer(to: treeOID) { lhs -> Bool in
                guard let parentTreeOID else { return false }
                return git_oid_cmp(lhs, parentTreeOID) == 0
            }
            if same {
                throw Libgit2Error(
                    code: -1, klass: 0,
                    message: "nothing to commit, working tree clean")
            }
        }

        var newTree: OpaquePointer?
        try check(git_tree_lookup(&newTree, repo, &treeOID))
        defer { git_tree_free(newTree) }

        // Diff stats against the parent's tree, or the empty tree (root).
        var parentTree: OpaquePointer?
        if hasParent, let parentTreeOID = git_commit_tree_id(parent) {
            try check(git_tree_lookup(&parentTree, repo, parentTreeOID))
        }
        defer { if parentTree != nil { git_tree_free(parentTree) } }
        let stats = try commitStats(from: parentTree, to: newTree)

        // Resolve author + committer signatures separately —
        // real git keeps them distinct so CI replay scenarios
        // (different GIT_AUTHOR_* and GIT_COMMITTER_*) work.
        // `SignatureResolver` honours the env-var precedence
        // chain real git documents in `git-commit-tree(1)`.
        let authorSig = try SignatureResolver.resolve(
            role: .author, override: author, repo: repo, env: env)
        defer { git_signature_free(authorSig) }
        let committerSig = try SignatureResolver.resolve(
            role: .committer, override: nil, repo: repo, env: env)
        defer { git_signature_free(committerSig) }

        var commitOID = try createCommit(
            updateRef: "HEAD", author: authorSig, committer: committerSig,
            message: message, tree: newTree, parents: hasParent ? [parent] : [], sign: sign)

        // Resolve current branch shorthand for the [branch sha] line.
        var branchName: String?
        var head2: OpaquePointer?
        if git_repository_head(&head2, repo) == 0 {
            defer { git_reference_free(head2) }
            if let cstr = git_reference_shorthand(head2) {
                let s = String(cString: cstr)
                if s != "HEAD" { branchName = s }
            }
        }

        let sha = formatOID(&commitOID)
        return Libgit2CommitDetails(
            sha: sha,
            shortSHA: String(sha.prefix(7)),
            branchName: branchName,
            isRoot: !hasParent,
            filesChanged: stats.filesChanged,
            insertions: stats.insertions,
            deletions: stats.deletions,
            addedFiles: stats.added,
            deletedFiles: stats.deleted,
            renamedFiles: stats.renamed,
            author: ResolvedSignature(authorSig),
            committer: ResolvedSignature(committerSig),
            showsAuthorDate: false)
    }

    /// Write a commit object from an existing tree and ordered parent commits,
    /// returning its SHA. An empty `parents` array creates a root commit;
    /// multiple parents create a merge in exactly the supplied order.
    ///
    /// `tree` and `parents` are full 40-character object IDs identifying a tree
    /// and commits respectively; invalid IDs, wrong types and missing objects
    /// throw ``Libgit2Error``. No implicit peeling is performed.
    /// Works in bare repositories and never reads the index, checks out files,
    /// or updates HEAD, references or reflogs. Reference updates belong to the
    /// caller, which can publish the returned SHA with a separate ref update.
    ///
    /// Author and committer resolve separately via ``SignatureResolver``;
    /// explicit identities still honor their role's date/timezone in `env`.
    /// `sign` follows `commit.gpgsign` by default. Explicit `.sign` and
    /// `.noSign` bypass signing config, with the same injected signer and
    /// error behavior as ``commitDetailed(message:author:allowEmpty:env:sign:)``.
    public func commitTree(
        _ tree: String,
        parents: [String],
        message: String,
        author: Signature? = nil,
        committer: Signature? = nil,
        env: [String: String] = ProcessInfo.processInfo.environment,
        sign: SignMode = .config
    ) throws -> String {
        func objectOID(_ sha: String) throws -> git_oid {
            guard sha.utf8.count == 40 else {
                throw Libgit2Error(code: GIT_EINVALIDSPEC.rawValue, klass: 0,
                                  message: "expected a full 40-character object ID")
            }
            var oid = git_oid()
            try check(git_oid_fromstr(&oid, sha))
            return oid
        }

        var treeOID = try objectOID(tree)
        var treeObject: OpaquePointer?
        try check(git_tree_lookup(&treeObject, repo, &treeOID))
        defer { git_tree_free(treeObject) }

        var parentObjects: [OpaquePointer?] = []
        defer { for parent in parentObjects { git_commit_free(parent) } }
        for parent in parents {
            var parentOID = try objectOID(parent)
            var parentObject: OpaquePointer?
            try check(git_commit_lookup(&parentObject, repo, &parentOID))
            parentObjects.append(parentObject)
        }

        let authorSig = try SignatureResolver.resolve(
            role: .author, override: author, repo: repo, env: env)
        defer { git_signature_free(authorSig) }
        let committerSig = try SignatureResolver.resolve(
            role: .committer, override: committer, repo: repo, env: env)
        defer { git_signature_free(committerSig) }
        var commitOID = try createCommit(
            updateRef: nil, author: authorSig, committer: committerSig,
            message: message, tree: treeObject, parents: parentObjects, sign: sign)
        return formatOID(&commitOID)
    }

    // MARK: Internals

    /// Run `body` with an array of heap-allocated C strings (one per
    /// input). The `strdup`'d copies are freed when `body` returns.
    /// Used to build `git_strarray` payloads — libgit2 keeps the
    /// pointers alive only for the duration of the call.
    func withCStringArray<T>(
        _ strings: [String],
        _ body: (inout [UnsafeMutablePointer<CChar>?]) throws -> T
    ) rethrows -> T {
        #if os(Windows)
        var copies: [UnsafeMutablePointer<CChar>?] = strings.map { _strdup($0) }
        #else
        var copies: [UnsafeMutablePointer<CChar>?] = strings.map { strdup($0) }
        #endif
        defer { for c in copies { free(c) } }
        return try body(&copies)
    }

    func formatOID(_ oid: UnsafePointer<git_oid>) -> String {
        // 40 hex chars + NUL terminator.
        let buf = UnsafeMutablePointer<CChar>.allocate(capacity: 41)
        defer { buf.deallocate() }
        buf.initialize(repeating: 0, count: 41)
        _ = git_oid_tostr(buf, 41, oid)
        return String(cString: buf)
    }
}
