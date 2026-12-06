# Private index

`PrivateIndex` is a standalone index file — what `GIT_INDEX_FILE=<path> git …`
works on — that records what a caller last saw of a repository's working
tree. It answers one question cheaply and repeatedly: *which files changed
since I last looked?*

```swift
let repository = try Repository.open(at: checkout)
let index = try PrivateIndex(at: stateFolder.appendingPathComponent("index"),
                             repository: repository)
if index.count == 0 { try index.readTree() }   // seed from HEAD once
let changes = try index.refresh()              // [PrivateIndexChange]
```

It was written for an agent host that calls `refresh()` after every tool call
of an agent run, in the agent's (often linked) worktree, while the agent
itself runs `git add`, `git commit` or `git checkout` in the same checkout.
Neither side may disturb the other.

## Operations

| API | git equivalent |
|---|---|
| `init(at:repository:)` | open the file, or start empty; nothing is written yet |
| `readTree(_:)` | `git read-tree <treeish>` (entries without stat data) |
| `changes(paths:)` | `git diff-files` plus untracked files, skipping ignored ones; reads only |
| `record(_:)` | `git update-index --add --remove --info-only -- <paths>` |
| `write()` | write the file (creating its folder) |
| `refresh(paths:)` | `changes`, then `record` those paths, then `write` |

Each `refresh` reports exactly what changed since the previous one: an edit,
an edit to an already-dirty file, a revert, a deletion, an untracked file, a
type change (file ↔ symbolic link). A commit is not a change — only content
and mode count, not what HEAD or the real index say — and a checkout reports
the files it rewrote. A directory that replaces a recorded file removes that
entry and adds the directory's files; a file that replaces a recorded
directory adds the file and removes the directory's entries.

Path case, the executable bit and symbolic links follow `core.ignorecase`,
`core.filemode` and `core.symlinks`, as git's own index does.

## Guarantees

- **The repository's index is never locked or written.**
  The private index is opened with `git_index_open` on its own path, and
  only its own `<path>.lock` is taken, while `write()` runs.
- **No object is written.** `record` hashes a file the way the
  index-to-workdir diff does and stores only the id and stat data, like
  `update-index --info-only`. The object database, its packs and their
  timestamps are left alone.
- **A held `index.lock` does not matter.** When git holds the real index's
  lock (mid-`git add`, mid-commit), every operation proceeds without waiting
  and leaves that lock as it found it.
- **Linked worktrees.** Opened on a `git worktree add` checkout, the private
  index compares that worktree's files only. The main checkout's index, the
  worktree's index (`.git/worktrees/<name>/index`) and the shared object
  database are left unchanged.
- **Recorded ids are git's.** Each entry's mode and id equal what
  `git update-index --add --info-only` records for the same file, and a
  regular file's id equals `git hash-object <path>`: the repository's
  filters apply (`.gitattributes` `eol`, `text=auto` with `core.autocrlf`,
  clean filters registered with `GitFilters`), and a symbolic link hashes
  its target. A CRLF checkout of an LF blob, or a file whose clean filter
  rewrites it (LFS-style), is therefore not a change.
- **Files being written do not fail an operation.** A file or symbolic link
  another process truncates, deletes or replaces between libgit2's `lstat`
  and its read makes the hash fail ("error reading file for hashing", "could
  not read (expected …)", "could not find '…'", "failed to read symlink
  data", or not found). `changes`, `record` and `refresh` run again after a short pause
  (up to five times), and then see the file settled or report it as changed.

`PrivateIndexTests` covers each of these.

## Racy timestamps

A file written within the same timestamp tick as the moment it was recorded
can be written again without its stat changing. Git handles this "racy
clean" case by zeroing the recorded size of such an entry, so the next
comparison reads the content. libgit2 does that only for an index a
repository owns, so `record` applies the rule itself: an entry whose mtime
or ctime is no older than `PrivateIndex.racyInterval` (2 s, a margin for
coarse file system clocks) is recorded with size 0. A second edit to a file
in the same second is therefore still reported.

Such entries are hashed on every refresh until they are older than the
interval. Then `refresh` records their stat again (below), and from then on
an unchanged file costs one `lstat`.

## Why the diff includes unmodified files

`readTree` seeds entries without stat data, and the racy rule leaves some
entries with size 0. libgit2 hashes such files on every diff and finds them
unchanged, but never updates a standalone index's stat data. Left at that, a
tree-seeded index hashed every file on every call (about 100 ms instead of
about 15 ms on a 1,700-file checkout).

So `refresh` runs the diff with `GIT_DIFF_INCLUDE_UNMODIFIED`. An unmodified
delta carries a non-zero id only when libgit2 had to hash the file because
its stat moved; `refresh` records those paths again ("restamps" them)
together with the changes. The price is one delta per unchanged file in each
diff, which is small next to hashing. `changes(paths:)` reads only and never
restamps.

## Threads and the repository handle

`PrivateIndex` uses the `Repository` it was given for every diff and hash:
the repository's attributes, filters, config and, for `text=auto`, the
repository's own index (read, not locked), which libgit2 caches on the
handle. Like `Repository`, a `PrivateIndex` is **not thread-safe**, and it is
not safe to use the same `Repository` on another thread while a private-index
operation runs — a `status()` there re-reads the cached index the private
index may be reading.

To refresh concurrently with other work on the same checkout, give the
private index a handle of its own:

```swift
let index = try PrivateIndex(at: url, repository: try Repository.open(at: checkout))
```

Separate handles are independent in libgit2; a status or commit through one
while the other refreshes gives correct results on both sides
(`concurrentHandles` in the tests). Processes such as the `git` CLI need no
precaution: they share only files, and the private index never writes
theirs.

Two `PrivateIndex` instances on the same file are as unsafe as two git
commands with the same `GIT_INDEX_FILE`: `write()` fails while the other
holds the file's lock, and otherwise the last write wins.

## Benchmark

An opt-in benchmark times a private index on a real checkout. It keeps the
index in a temporary folder; for the last measurement it appends a line to
the first regular file at the root of HEAD's tree and then writes its
original bytes back, so point it at a clone rather than a checkout in use:

```sh
GITKIT_BENCH_REPO=/path/to/clone swift test --filter PrivateIndexBenchmark
```

It prints the seed (`readTree` plus the first `refresh`), the restamping
refresh after the racy interval, and the median, minimum and maximum of ten
no-change and ten one-file-changed refreshes.
