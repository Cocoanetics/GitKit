import Foundation
import CGitKit

extension Repository {

    // MARK: Clone

    /// Clone `url` into `directory` and return the new repository open.
    ///
    /// A `URL` can't always hold a scp-style remote exactly: Foundation
    /// percent-encodes `git@[::1]:repo.git`, and a space it encoded reads
    /// the same as a `%20` that was typed. ``URL/gitRemote`` undoes what
    /// Foundation adds; with the remote as typed, prefer
    /// ``clone(fromRemote:to:depth:singleBranch:branch:credentials:progress:)``.
    ///
    /// - Parameters:
    ///   - depth: Limit history to the last `depth` commits per tip — a
    ///     shallow clone (`git clone --depth N`). `nil` (the default) or a
    ///     non-positive value clones full history. Deepen later with
    ///     ``unshallow(remote:refspec:credentials:progress:)``.
    ///   - singleBranch: Fetch only one branch's refs rather than every
    ///     remote branch (`git clone --single-branch`). The branch is
    ///     `branch` when given, otherwise the remote's default branch.
    ///   - branch: The branch to check out (`git clone --branch`); `nil`
    ///     uses the remote's default. Combine with `singleBranch` to also
    ///     restrict which refs are transferred.
    ///   - credentials: invoked by the transport on auth challenges.
    ///   - progress: sink for real-git-style transfer progress lines
    ///     (defaults to the process's stderr).
    @discardableResult
    public static func clone(
        from url: URL,
        to directory: URL,
        depth: Int? = nil,
        singleBranch: Bool = false,
        branch: String? = nil,
        credentials: CredentialProvider? = nil,
        progress: @escaping @Sendable (String) -> Void = GitProgress.standardError
    ) throws -> Repository {
        try clone(
            fromRemote: url.gitRemote, to: directory, depth: depth,
            singleBranch: singleBranch, branch: branch,
            credentials: credentials, progress: progress)
    }

    /// Clone `remote` — a URL, a scp-style `[user@]host:path` or a path,
    /// exactly as git takes it — into `directory` and return the new
    /// repository open. The parameters are those of
    /// ``clone(from:to:depth:singleBranch:branch:credentials:progress:)``.
    @discardableResult
    public static func clone(
        fromRemote remote: String,
        to directory: URL,
        depth: Int? = nil,
        singleBranch: Bool = false,
        branch: String? = nil,
        credentials: CredentialProvider? = nil,
        progress: @escaping @Sendable (String) -> Void = GitProgress.standardError
    ) throws -> Repository {
        try clone(
            fromRemote: remote, to: directory, depth: depth,
            singleBranch: singleBranch, branch: branch, credentials: credentials,
            progress: progress, preparing: nil)
    }

    /// Clone `url` into `directory`, letting `preparation` prepare the new
    /// repository before the clone uses it. See
    /// ``clone(fromRemote:to:depth:singleBranch:branch:credentials:progress:preparation:)``.
    @discardableResult
    public static func clone(
        from url: URL,
        to directory: URL,
        depth: Int? = nil,
        singleBranch: Bool = false,
        branch: String? = nil,
        credentials: CredentialProvider? = nil,
        progress: @escaping @Sendable (String) -> Void = GitProgress.standardError,
        preparation: RepositoryPreparation
    ) throws -> Repository {
        try clone(
            fromRemote: url.gitRemote, to: directory, depth: depth,
            singleBranch: singleBranch, branch: branch, credentials: credentials,
            progress: progress, preparing: preparation)
    }

    /// Clone `remote` into `directory`, letting `preparation` prepare the
    /// new repository first: it runs once the repository is initialised,
    /// before `origin` is created, anything is fetched, or a working-tree
    /// file is written (see ``RepositoryPreparation``). The other parameters
    /// are those of ``clone(from:to:depth:singleBranch:branch:credentials:progress:)``.
    ///
    /// - Returns: The repository `preparation` was given.
    /// - Throws: What `preparation` threw, as is, after removing the
    ///   repository: `directory` itself, or only what is in it when it was
    ///   there (empty) before. A clone that fails later removes the same.
    @discardableResult
    public static func clone(
        fromRemote remote: String,
        to directory: URL,
        depth: Int? = nil,
        singleBranch: Bool = false,
        branch: String? = nil,
        credentials: CredentialProvider? = nil,
        progress: @escaping @Sendable (String) -> Void = GitProgress.standardError,
        preparation: RepositoryPreparation
    ) throws -> Repository {
        try clone(
            fromRemote: remote, to: directory, depth: depth,
            singleBranch: singleBranch, branch: branch, credentials: credentials,
            progress: progress, preparing: preparation)
    }

    private static func clone(
        fromRemote remote: String,
        to directory: URL,
        depth: Int?,
        singleBranch: Bool,
        branch: String?,
        credentials: CredentialProvider?,
        progress: @escaping @Sendable (String) -> Void,
        preparing preparation: RepositoryPreparation?
    ) throws -> Repository {
        Libgit2.ensureInitialized()
        let directoryExisted = FileManager.default.fileExists(atPath: directory.path)

        var opts = git_clone_options()
        try check(git_clone_options_init(&opts, UInt32(GIT_CLONE_OPTIONS_VERSION)))

        if let depth = normalizedDepth(depth) {
            opts.fetch_opts.depth = depth
        }

        var reporter = ProgressReporter(
            headerURL: remote, direction: .fetch, output: progress)
        // Real git's local clone (file:// or bare path) skips the
        // `remote: …` / `Receiving objects: …` lines — match it.
        reporter.suppressTransferProgress = ProgressReporter.isLocalURL(remote)

        // Single-branch installs a `remote_cb` whose payload must outlive
        // the `git_clone` call; retain it here and release on the way out.
        let singleBranchRaw: UnsafeMutableRawPointer? = singleBranch
            ? Unmanaged.passRetained(
                SingleBranchBox(branch: branch, credentials: credentials)).toOpaque()
            : nil
        defer {
            if let singleBranchRaw {
                Unmanaged<SingleBranchBox>.fromOpaque(singleBranchRaw).release()
            }
        }
        if let singleBranchRaw {
            opts.remote_cb = singleBranchRemoteTrampoline
            opts.remote_cb_payload = singleBranchRaw
        }

        // A preparation creates the repository itself (`repository_cb`),
        // its payload alive for the call like the single-branch one.
        let preparationBox = preparation.map(ClonePreparationBox.init)
        let preparationRaw = preparationBox.map { Unmanaged.passRetained($0).toOpaque() }
        defer {
            if let preparationRaw {
                Unmanaged<ClonePreparationBox>.fromOpaque(preparationRaw).release()
            }
        }
        if let preparationRaw {
            opts.repository_cb = clonePreparationTrampoline
            opts.repository_cb_payload = preparationRaw
        }

        var out: OpaquePointer?
        // libgit2 holds `checkout_branch` as a non-owning pointer for the
        // duration of the clone; keep the C string alive across the call.
        func runClone() throws {
            try withCallbacksPayload(
                credentials: credentials, reporter: reporter,
                { credCB, sidebandCB, transferCB, _, _, _, _, _, payload in
                    opts.fetch_opts.callbacks.credentials = credCB
                    opts.fetch_opts.callbacks.sideband_progress = sidebandCB
                    opts.fetch_opts.callbacks.transfer_progress = transferCB
                    opts.fetch_opts.callbacks.payload = payload

                    try check(git_clone(&out, remote, directory.path, &opts))
                },
                outReporter: { reporter = $0 })
        }
        do {
            if let branch {
                try branch.withCString { cstr in
                    opts.checkout_branch = cstr
                    try runClone()
                }
            } else {
                try runClone()
            }
        } catch {
            _ = try preparationBox?.finish(cloned: nil)
            throw preparationBox?.error ?? error
        }
        // No `From`/per-ref block on clone — real git just prints
        // `Cloning into '…'` (handled by the CLI subcommand) plus the
        // transfer progress lines we already emitted.
        let prepared = try preparationBox?.finish(cloned: out)
        guard let out else {
            throw Libgit2Error(code: -1, klass: 0, message: "git_clone returned no repository")
        }
        let cloned = prepared ?? Repository(pointer: out)
        do {
            try cloned.preserveEmptyCloneHead(credentials: credentials)
        } catch {
            cloned.invalidate()
            git_repository_free(out)
            if directoryExisted {
                for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [] {
                    try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
                }
            } else {
                try? FileManager.default.removeItem(at: directory)
            }
            throw error
        }
        return cloned
    }

    /// libgit2 uses the local initial branch when an empty remote advertises
    /// no HEAD. Recover the remote's unborn branch when it is available, as
    /// git clone does. A normal clone never opens or connects to the source again.
    private func preserveEmptyCloneHead(credentials: CredentialProvider?) throws {
        let unborn = git_repository_head_unborn(repo)
        try check(unborn)
        guard unborn == 1 else { return }
        let restoreThreadPolicy = includePolicy.map { ConfigIncludePolicyBox($0).setForCurrentThread() }
        defer { restoreThreadPolicy?() }

        var remote: OpaquePointer?
        try check(git_remote_lookup(&remote, repo, "origin"))
        defer { git_remote_free(remote) }
        guard let remote, let url = git_remote_url(remote) else { return }
        let location = String(cString: url) // Includes the prepared config's insteadOf rewrite.
        let target: String?
        if ProgressReporter.isLocalURL(location) {
            target = Self.emptyLocalCloneHead(at: location)
        } else {
            target = Self.emptyAdvertisedCloneHead(remote: remote, credentials: credentials)
        }
        let prefix = "refs/heads/"
        guard let target, target.hasPrefix(prefix), target.count > prefix.count else { return }
        var valid: Int32 = 0
        guard git_reference_name_is_valid(&valid, target) == 0, valid != 0 else { return }

        // update_head_to_default wrote tracking for the local initial branch.
        // Remove only those generated entries, leaving other branch config alone.
        // git_clone requires HEAD to name init.defaultBranch, so both agree here.
        let configured = try configGet("init.defaultBranch") ?? ""
        let previousName = configured.isEmpty ? "master" : configured
        let previous = prefix + previousName
        if previous != target,
           try configGet("branch.\(previousName).remote", scope: .local) == "origin",
           try configGet("branch.\(previousName).merge", scope: .local) == previous {
            try configUnset("branch.\(previousName).remote")
            try configUnset("branch.\(previousName).merge")
        }
        try check(git_repository_set_head(repo, target))
        let name = String(target.dropFirst(prefix.count))
        try configSet("branch.\(name).remote", "origin")
        try configSet("branch.\(name).merge", target)
    }

    /// The local transport omits an unborn HEAD entirely. Read it from the
    /// source itself, but only when there are no refs (a broken HEAD in a
    /// non-empty remote must retain libgit2's existing behavior).
    private static func emptyLocalCloneHead(at location: String) -> String? {
        let path: String
        if location.hasPrefix("file://") {
            guard let url = URL(string: location), url.isFileURL else { return nil }
            path = url.path
        } else {
            path = location
        }
        var source: OpaquePointer?
        guard git_repository_open(&source, path) == 0 else { return nil }
        defer { git_repository_free(source) }
        var iterator: UnsafeMutablePointer<git_reference_iterator>?
        guard git_reference_iterator_new(&iterator, source) == 0 else { return nil }
        defer { git_reference_iterator_free(iterator) }
        var name: UnsafePointer<CChar>?
        guard git_reference_next_name(&name, iterator) == GIT_ITEROVER.rawValue else { return nil }
        var head: OpaquePointer?
        guard git_reference_lookup(&head, source, "HEAD") == 0 else { return nil }
        defer { git_reference_free(head) }
        return git_reference_symbolic_target(head).map { String(cString: $0) }
    }

    /// git_clone frees its connected remote before returning. Only for an
    /// unborn result, reconnect to inspect any HEAD symref the transport can
    /// already report. Discovery is best effort; missing information keeps
    /// the local default, without adding protocol v2 unborn negotiation.
    private static func emptyAdvertisedCloneHead(
        remote: OpaquePointer, credentials: CredentialProvider?
    ) -> String? {
        withCallbacksPayload(credentials: credentials, reporter: nil) {
            credCB, _, _, _, _, _, _, _, payload in
            var callbacks = git_remote_callbacks()
            guard git_remote_init_callbacks(&callbacks, UInt32(GIT_REMOTE_CALLBACKS_VERSION)) == 0 else {
                return nil
            }
            callbacks.credentials = credCB
            callbacks.payload = payload
            guard git_remote_connect(remote, GIT_DIRECTION_FETCH, &callbacks, nil, nil) == 0 else { return nil }
            defer { git_remote_disconnect(remote) }
            var heads: UnsafeMutablePointer<UnsafePointer<git_remote_head>?>?
            var count = 0
            guard git_remote_ls(&heads, &count, remote) == 0, count == 1,
                  let head = heads?.pointee, let name = head.pointee.name,
                  String(cString: name) == "HEAD" else { return nil }
            var oid = head.pointee.oid
            guard git_oid_is_zero(&oid) != 0 else { return nil }
            return head.pointee.symref_target.map { String(cString: $0) }
        }
    }

    // MARK: Fetch

    /// Fetch `refspec` from `remote`, updating remote-tracking refs.
    /// Mirrors `git fetch <remote> <refspec>` including its progress output.
    ///
    /// - Parameters:
    ///   - remote: The remote to fetch from: a configured remote's name
    ///     (e.g. `"origin"`), or, as in git, a URL or path.
    ///   - refspec: The refspec to fetch (e.g. `"main"` or
    ///     `"+refs/heads/*:refs/remotes/origin/*"`).
    ///   - depth: Limit the fetch to the last `depth` commits per tip — a
    ///     shallow fetch (`git fetch --depth N`). `nil` (the default) or a
    ///     non-positive value fetches full history.
    ///   - prune: Remove remote-tracking refs that no longer exist on the
    ///     remote (`git fetch --prune`). Defaults to `false`.
    ///   - credentials: Invoked by the transport on auth challenges.
    ///   - progress: Sink for real-git-style progress lines (defaults to
    ///     the process's stderr).
    public func fetch(
        remote: String,
        refspec: String,
        depth: Int? = nil,
        prune: Bool = false,
        credentials: CredentialProvider? = nil,
        progress: @escaping @Sendable (String) -> Void = GitProgress.standardError
    ) throws {
        try fetch(
            remote: remote, refspecs: [refspec], depth: depth, prune: prune,
            credentials: credentials, progress: progress)
    }

    /// Fetch `refspecs` from `remote` in one operation, as
    /// `git fetch <remote> [<refspec>…]` does.
    ///
    /// The refspecs apply together, so a negative refspec
    /// (`^refs/heads/wip`) excludes what the others would fetch, and
    /// `FETCH_HEAD` lists everything fetched. Empty `refspecs` fetches
    /// what the remote is configured to fetch (`remote.<name>.fetch`);
    /// with nothing configured, and for a URL or path, that is the
    /// remote's `HEAD`, into `FETCH_HEAD` only.
    ///
    /// - Parameters:
    ///   - remote: The remote to fetch from: a configured remote's name
    ///     (e.g. `"origin"`), or, as in git, a URL or path.
    ///   - refspecs: The refspecs to fetch, or none for the remote's own.
    ///   - location: Where to connect instead, when the caller has
    ///     resolved the remote itself: a URL or path, used exactly as
    ///     given (no `insteadOf` rewriting, a relative path read against
    ///     the process's directory). A configured remote keeps its name
    ///     for its refspecs and remote-tracking refs, and the output —
    ///     `From`, `FETCH_HEAD` — still shows its URL as configured, or
    ///     `remote` as given. `nil` (the default) connects where libgit2
    ///     reads `remote` to be.
    ///   - depth: Limit the fetch to the last `depth` commits per tip — a
    ///     shallow fetch (`git fetch --depth N`). `nil` (the default) or a
    ///     non-positive value fetches full history.
    ///   - prune: Remove remote-tracking refs that no longer exist on the
    ///     remote (`git fetch --prune`). Defaults to `false`.
    ///   - tags: Which tags come along: all of them (`.all`, `--tags`),
    ///     none (`.off`, `--no-tags`), or, by default (`nil`), what the remote's
    ///     `remote.<name>.tagOpt` says, else the tags pointing into what
    ///     the fetch brings, when it stores what it fetches.
    ///   - credentials: Invoked by the transport on auth challenges.
    ///   - progress: Sink for real-git-style progress lines (defaults to
    ///     the process's stderr).
    public func fetch(
        remote: String,
        refspecs: [String],
        connectingTo location: String? = nil,
        depth: Int? = nil,
        prune: Bool = false,
        tags: FetchTags? = nil,
        credentials: CredentialProvider? = nil,
        progress: @escaping @Sendable (String) -> Void = GitProgress.standardError
    ) throws {
        try fetch(
            remote: remote, refspecs: refspecs, location: location,
            rawDepth: Repository.normalizedDepth(depth) ?? Int32(GIT_FETCH_DEPTH_FULL.rawValue),
            prune: prune, tags: tags, credentials: credentials, progress: progress)
    }

    /// Deepen a shallow clone back to full history — the libgit2 equivalent
    /// of `git fetch --unshallow`. Fetches `refspec` from `remote` with
    /// `GIT_FETCH_DEPTH_UNSHALLOW`, dropping the shallow boundary so the
    /// node that started minimal can pull the rest on demand.
    ///
    /// - Parameters:
    ///   - remote: The remote name to fetch from (e.g. `"origin"`).
    ///   - refspec: The refspec to unshallow (e.g.
    ///     `"+refs/heads/*:refs/remotes/origin/*"`).
    ///   - credentials: Invoked by the transport on auth challenges.
    ///   - progress: Sink for real-git-style progress lines (defaults to
    ///     the process's stderr).
    public func unshallow(
        remote: String,
        refspec: String,
        credentials: CredentialProvider? = nil,
        progress: @escaping @Sendable (String) -> Void = GitProgress.standardError
    ) throws {
        try unshallow(
            remote: remote, refspecs: [refspec],
            credentials: credentials, progress: progress)
    }

    /// Deepen a shallow clone back to full history, fetching `refspecs`
    /// from `remote` in one operation — `git fetch --unshallow <remote>
    /// [<refspec>…]`. Empty `refspecs` means the remote's configured
    /// ones, as for ``fetch(remote:refspecs:connectingTo:depth:prune:tags:credentials:progress:)``.
    ///
    /// - Parameters:
    ///   - remote: The remote to fetch from: a configured remote's name
    ///     (e.g. `"origin"`), or, as in git, a URL or path.
    ///   - refspecs: The refspecs to unshallow, or none for the remote's own.
    ///   - location: Where to connect instead, when the caller has
    ///     resolved the remote itself: a URL or path, used exactly as
    ///     given (no `insteadOf` rewriting, a relative path read against
    ///     the process's directory). A configured remote keeps its name
    ///     for its refspecs and remote-tracking refs, and the output —
    ///     `From`, `FETCH_HEAD` — still shows its URL as configured, or
    ///     `remote` as given. `nil` (the default) connects where libgit2
    ///     reads `remote` to be.
    ///   - tags: Which tags come along, as for
    ///     ``fetch(remote:refspecs:connectingTo:depth:prune:tags:credentials:progress:)``.
    ///   - credentials: Invoked by the transport on auth challenges.
    ///   - progress: Sink for real-git-style progress lines (defaults to
    ///     the process's stderr).
    public func unshallow(
        remote: String,
        refspecs: [String],
        connectingTo location: String? = nil,
        tags: FetchTags? = nil,
        credentials: CredentialProvider? = nil,
        progress: @escaping @Sendable (String) -> Void = GitProgress.standardError
    ) throws {
        try fetch(
            remote: remote, refspecs: refspecs, location: location,
            rawDepth: Int32(GIT_FETCH_DEPTH_UNSHALLOW.rawValue),
            prune: false, tags: tags, credentials: credentials, progress: progress)
    }

    private func fetch(
        remote: String,
        refspecs: [String],
        location: String?,
        rawDepth: Int32,
        prune: Bool,
        tags: FetchTags?,
        credentials: CredentialProvider?,
        progress: @escaping @Sendable (String) -> Void
    ) throws {
        let (remoteHandle, _) = try lookupRemote(remote)
        defer { git_remote_free(remoteHandle) }

        // Pull the remote URL out of the handle for the `From <url>`
        // header: as configured, or as given, before `location` replaces
        // it for the connection.
        let remoteURL = git_remote_url(remoteHandle).map { String(cString: $0) }
        let connectionURL = try connect(remoteHandle, to: location, for: GIT_DIRECTION_FETCH) ?? remoteURL
        var reporter = ProgressReporter(
            headerURL: remoteURL, direction: .fetch, output: progress)
        reporter.suppressTransferProgress =
            ProgressReporter.isLocalURL(connectionURL)
        reporter.repository = repo
        reporter.abbreviation = try summaryAbbreviation()
        reporter.showForcedUpdates = try configFlag("fetch.showForcedUpdates") ?? true
        if !reporter.showForcedUpdates, try configFlag("advice.fetchShowForcedUpdates") ?? true {
            reporter.write("""
                warning: fetch normally indicates which branches had a forced update,
                but that check has been disabled; to re-enable, use '--show-forced-updates'
                flag or run 'git config fetch.showForcedUpdates true'

                """)
        }
        let effectiveRefspecs = refspecs.isEmpty
            ? try configuredFetchRefspecs(remoteHandle) : refspecs
        // All tags, by `--tags` or the remote's `tagOpt`: one more
        // refspec, after the others (git's `tag_refspec`).
        let allTags = tags == .all
            || (tags == nil && git_remote_autotag(remoteHandle) == GIT_REMOTE_DOWNLOAD_TAGS_ALL)
        // A refspec that stores into refs/tags/ can't move a tag unless
        // forced: what the tags were tells which moved.
        // Whether git would follow tags itself, and the packs there are
        // before the fetch adds its own, to tell what was here already.
        let followsTags = tags == nil && !allTags
            && git_remote_autotag(remoteHandle) == GIT_REMOTE_DOWNLOAD_TAGS_AUTO
            && effectiveRefspecs.contains(where: Self.storesFetchedRef)
        let packsBefore = followsTags ? ObjectsBefore.packs(of: repo) : []
        let watchesTags = allTags || effectiveRefspecs.contains {
            !$0.hasPrefix("+") && !$0.hasPrefix("^") && Self.storesFetchedRef($0)
        }
        let tagsBefore = watchesTags ? try localTagObjects() : [:]
        let symbolicTagsBefore = watchesTags ? try localSymbolicTags() : [:]

        // One fetch for all of them, as git applies them; with none,
        // libgit2 takes the remote's configured refspecs, else `HEAD`.
        try withCStringArray(refspecs) { copies in
            try copies.withUnsafeMutableBufferPointer { buffer in
                var arr = git_strarray(strings: buffer.baseAddress, count: buffer.count)
                var opts = git_fetch_options()
                try check(git_fetch_options_init(&opts, UInt32(GIT_FETCH_OPTIONS_VERSION)))
                opts.depth = rawDepth
                opts.prune = prune ? GIT_FETCH_PRUNE : GIT_FETCH_NO_PRUNE
                // git follows tags only when a refspec stores what it
                // fetches (get_ref_map): `git fetch origin main`, or a
                // fetch of a URL's HEAD, brings no tags along. A remote
                // set to fetch all tags (`tagOpt = --tags`) still does.
                // (libgit2/libgit2#7436)
                switch tags {
                case .all?:
                    opts.download_tags = GIT_REMOTE_DOWNLOAD_TAGS_ALL
                case .off?:
                    opts.download_tags = GIT_REMOTE_DOWNLOAD_TAGS_NONE
                case nil:
                    if git_remote_autotag(remoteHandle) == GIT_REMOTE_DOWNLOAD_TAGS_AUTO,
                       !effectiveRefspecs.contains(where: Self.storesFetchedRef) {
                        opts.download_tags = GIT_REMOTE_DOWNLOAD_TAGS_NONE
                    }
                }
                try withCallbacksPayload(
                    credentials: credentials, reporter: reporter,
                    { credCB, sidebandCB, transferCB, updateCB, _, _, _, _, payload in
                        opts.callbacks.credentials = credCB
                        opts.callbacks.sideband_progress = sidebandCB
                        opts.callbacks.transfer_progress = transferCB
                        // `update_refs` is the modern slot; libgit2
                        // treats both update_refs and update_tips as
                        // valid but prefers update_refs.
                        opts.callbacks.update_refs = updateCB
                        opts.callbacks.payload = payload
                        try check(git_remote_fetch(remoteHandle, &arr, &opts, nil))
                    },
                    outReporter: { reporter = $0 })
            }
        }
        // libgit2 names the URL it connected to in FETCH_HEAD; git names
        // the one it shows in `From`.
        if location != nil, let remoteURL {
            try relabelFetchHead(as: ProgressReporter.fetchDisplayURL(remoteURL))
        }
        // git follows only the tags pointing into what it has once the
        // fetch is in; libgit2 fetched every tag's objects for that.
        if followsTags {
            _ = try dropUnfollowableTags(
                refspecs: effectiveRefspecs, packsBefore: packsBefore, lines: &reporter.fetchLines)
        }
        var refusedTags: [String] = []
        if !tagsBefore.isEmpty || !symbolicTagsBefore.isEmpty || allTags {
            let remoteRefs = try advertisedRefs(remoteHandle, includingHead: true)
            let settled = try settleFetchedTags(
                before: tagsBefore, symbolicBefore: symbolicTagsBefore,
                remoteRefs: remoteRefs, refspecs: effectiveRefspecs,
                allTags: allTags, lines: &reporter.fetchLines)
            refusedTags = settled.refused
            if allTags {
                try reorderFetchHeadForAllTags(
                    tags: remoteRefs.names.filter { $0.hasPrefix("refs/tags/") },
                    excluding: settled.excluded)
            }
            // A fetch git refused part of lines its summary up unpadded.
            reporter.fetchSummaryUnpadded = !refusedTags.isEmpty
        }
        // The tag refspec's updates come after the others'; with nothing
        // else to fetch by, libgit2 fetched HEAD.
        let shownRefspecs = allTags
            ? (effectiveRefspecs.isEmpty ? ["HEAD"] : effectiveRefspecs) + [Self.allTagsRefspec]
            : effectiveRefspecs
        reporter.fetchLines = orderedFetchLines(reporter.fetchLines, refspecs: shownRefspecs)
        reporter.flushRefLines()
        guard refusedTags.isEmpty else { throw FetchRejectedError(refs: refusedTags) }
    }

    // MARK: Depth

    /// Map the public `depth: Int?` knob to libgit2's `int` depth field:
    /// `nil` or a non-positive value ⇒ `nil` (leave the option at its
    /// full-history default); a positive value is clamped into `Int32`
    /// range. Kept in one place so `clone` and `fetch` agree.
    static func normalizedDepth(_ depth: Int?) -> Int32? {
        guard let depth, depth > 0 else { return nil }
        return Int32(clamping: depth)
    }
}

/// Which tags a fetch brings along besides what its refspecs fetch.
public enum FetchTags: Sendable, Equatable {
    /// Every tag the remote has, into `refs/tags/` (`git fetch --tags`):
    /// as if `refs/tags/*:refs/tags/*` were one more refspec.
    case all
    /// None, not even the ones pointing into what was fetched
    /// (`git fetch --no-tags`).
    case off
}
