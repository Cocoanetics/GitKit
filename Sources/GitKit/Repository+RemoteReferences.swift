import Foundation
import CGitKit

/// One reference a remote advertises, returned by
/// ``Repository/advertisedReferences(fromRemote:credentials:)``.
public struct AdvertisedReference: Sendable, Equatable {
    /// Full reference name as advertised, e.g. `HEAD`, `refs/heads/main`
    /// or `refs/tags/v1`.
    public let name: String
    /// Full SHA the remote advertises. An annotated tag names the tag
    /// object, as the first column of `git ls-remote` does.
    public let targetSHA: String
    /// Full SHA of the object an annotated tag peels to, from the remote's
    /// `<name>^{}` entry; nil for anything else.
    public let peeledSHA: String?
    /// The ref a symbolic ref points at when the remote says so, e.g.
    /// `refs/heads/main` for `HEAD` (`git ls-remote --symref`); nil
    /// otherwise.
    public let symbolicTarget: String?
}

extension Repository {

    // MARK: Advertised references

    /// The references `url` advertises. See
    /// ``advertisedReferences(fromRemote:credentials:)``; with the remote
    /// as typed, prefer that one.
    public static func advertisedReferences(
        from url: URL,
        credentials: CredentialProvider? = nil
    ) throws -> [AdvertisedReference] {
        try advertisedReferences(fromRemote: url.gitRemote, credentials: credentials)
    }

    /// The references `remote` — a URL, a scp-style `[user@]host:path` or
    /// a path, exactly as git takes it — advertises, in the order it
    /// advertises them (`git ls-remote --symref <remote>`). Only the
    /// advertisement is read: no repository is needed, and nothing is
    /// fetched or pushed.
    ///
    /// An annotated tag's peeled entry (`refs/tags/v1^{}`) is folded into
    /// its tag's ``AdvertisedReference/peeledSHA`` instead of being listed
    /// on its own. An empty remote advertises nothing, not even `HEAD`.
    ///
    /// - Parameters:
    ///   - credentials: invoked by the transport on auth challenges.
    /// - Throws: ``Libgit2Error`` when the remote can't be reached or
    ///   read.
    public static func advertisedReferences(
        fromRemote remote: String,
        credentials: CredentialProvider? = nil
    ) throws -> [AdvertisedReference] {
        Libgit2.ensureInitialized()
        var handle: OpaquePointer?
        try check(git_remote_create_detached(&handle, remote))
        defer { git_remote_free(handle) }

        return try withCallbacksPayload(
            credentials: credentials, reporter: nil,
            { credCB, _, _, _, _, _, _, _, payload in
                var callbacks = git_remote_callbacks()
                try check(git_remote_init_callbacks(&callbacks, UInt32(GIT_REMOTE_CALLBACKS_VERSION)))
                callbacks.credentials = credCB
                callbacks.payload = payload
                try check(git_remote_connect(handle, GIT_DIRECTION_FETCH, &callbacks, nil, nil))
                defer { git_remote_disconnect(handle) }
                return try listAdvertisedReferences(handle)
            })
    }

    /// The connected `remote`'s advertisement, each `^{}` entry folded into
    /// the tag before it.
    private static func listAdvertisedReferences(_ remote: OpaquePointer?) throws -> [AdvertisedReference] {
        var heads: UnsafeMutablePointer<UnsafePointer<git_remote_head>?>?
        var count = 0
        try check(git_remote_ls(&heads, &count, remote))
        var references: [AdvertisedReference] = []
        var indexByName: [String: Int] = [:]
        var peeled: [String: String] = [:]
        for index in 0..<count {
            guard let head = heads?[index]?.pointee, let name = head.name else { continue }
            let refname = String(cString: name)
            if refname.hasSuffix("^{}") {
                peeled[String(refname.dropLast(3))] = hex(head.oid)
                continue
            }
            indexByName[refname] = references.count
            references.append(AdvertisedReference(
                name: refname, targetSHA: hex(head.oid), peeledSHA: nil,
                symbolicTarget: head.symref_target.map { String(cString: $0) }))
        }
        for (name, sha) in peeled {
            guard let index = indexByName[name] else { continue }
            let tag = references[index]
            references[index] = AdvertisedReference(
                name: tag.name, targetSHA: tag.targetSHA, peeledSHA: sha,
                symbolicTarget: tag.symbolicTarget)
        }
        return references
    }
}
