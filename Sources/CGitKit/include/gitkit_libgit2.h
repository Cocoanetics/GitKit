#ifndef GITKIT_LIBGIT2_H
#define GITKIT_LIBGIT2_H

/*
 * GitKit's curated entry point into libgit2's public headers.
 *
 * A custom umbrella header (rather than SwiftPM's auto-generated
 * umbrella-*directory* module map) lets us apply the two Windows (MSVC /
 * clang-cl) compatibility shims that libgit2's public headers assume but the
 * toolchain doesn't provide — here, before git2.h, so the libgit2 submodule
 * stays byte-for-byte pristine and consumers inherit the fix through this
 * module. (A cSetting `-D` doesn't reach the Swift importer's module build, so
 * it must live in a header.)
 *
 * The trade-off of a custom umbrella is that it only exposes headers it
 * explicitly #includes, so the public headers git2.h doesn't pull in are
 * listed by hand below: git2/cred_helpers.h and the git2/sys backend tree.
 * Without the explicit cred_helpers.h include Clang would flag it as an
 * uncovered umbrella header (-Wincomplete-umbrella).
 *
 * git2.h and the git2/ tree are vendored alongside this umbrella (see
 * Scripts/update-libgit2.sh); SwiftPM's C-module build only searches this
 * target's publicHeadersPath, never cSettings header paths. That script also
 * drops libgit2's git2/stdint.h from the vendored tree — an MSVC <stdint.h>
 * polyfill for VS2008-era builds, not real public API — so it isn't left
 * behind as an uncovered umbrella header either.
 */
#if defined(_WIN32)
#  include <stddef.h>
typedef ptrdiff_t ssize_t;       /* used by git2/sys/stream.h callback types */
#  define _MSC_STDINT_H_         /* skip libgit2's bundled <stdint.h> polyfill */
#endif

#include "git2.h"

/* The same compare-and-swap ref update and reflog as git_commit_create. */
GIT_EXTERN(int) gitkit_reference_update_for_commit(
    git_repository *repo, git_reference *ref, const char *ref_name,
    const git_oid *id, const char *operation);

/*
 * The text git_tag_annotation_create would write, returned instead of written
 * so it can be signed first. Mirrors upstream's proposed git_tag_create_buffer
 * (libgit2/libgit2#4969). Free `out` with git_buf_dispose.
 */
GIT_EXTERN(int) gitkit_tag_create_buffer(
    git_buf *out, git_repository *repo, const char *tag_name,
    const git_object *target, const git_signature *tagger, const char *message);

/*
 * git2/cred_helpers.h is a deprecated top-level forwarding header — its
 * git_credential_userpass helper now lives in git2/credential_helpers.h (which
 * git2.h already reaches via git2/deprecated.h). git2.h doesn't include the
 * shim itself, so pull it in here to keep it under the umbrella.
 */
#include "git2/cred_helpers.h"

/*
 * The "sys" (backend / plugin) API. git2.h does NOT include these, but
 * consumers use complete types from them (e.g. git_config_iterator); a custom
 * umbrella won't expose them unless they're listed. Regenerated from the
 * vendored git2/sys headers by Scripts/update-libgit2.sh.
 */
/* BEGIN sys */
#include "git2/sys/alloc.h"
#include "git2/sys/commit.h"
#include "git2/sys/commit_graph.h"
#include "git2/sys/config.h"
#include "git2/sys/cred.h"
#include "git2/sys/credential.h"
#include "git2/sys/diff.h"
#include "git2/sys/email.h"
#include "git2/sys/errors.h"
#include "git2/sys/filter.h"
#include "git2/sys/hashsig.h"
#include "git2/sys/index.h"
#include "git2/sys/mempack.h"
#include "git2/sys/merge.h"
#include "git2/sys/midx.h"
#include "git2/sys/odb_backend.h"
#include "git2/sys/openssl.h"
#include "git2/sys/path.h"
#include "git2/sys/refdb_backend.h"
#include "git2/sys/refs.h"
#include "git2/sys/remote.h"
#include "git2/sys/repository.h"
#include "git2/sys/stream.h"
#include "git2/sys/transport.h"
/* END sys */

/* Swift callback containers: the C parent is guaranteed to be at offset zero. */
typedef struct { git_filter parent; void *context; } gitkit_filter;
typedef struct { git_writestream parent; void *context; } gitkit_filter_stream;


/*
 * GitKit addition, implemented in Sources/Clibgit2Patches/index_flags.c:
 * `git update-index` for one exact path's entry flags, holding index.lock
 * across the read-modify-write like git does. Sets then clears the given bits
 * of the entry's `flags` (GIT_INDEX_ENTRY_VALID = assume-unchanged) and
 * `flags_extended` (GIT_INDEX_ENTRY_SKIP_WORKTREE). Returns GIT_ELOCKED when
 * the index is locked and GIT_ENOTFOUND for a path without a stage-0 entry.
 */
GIT_EXTERN(int) gitkit_index_update_entry_flags(
	git_repository *repo,
	const char *path,
	uint16_t flags_set,
	uint16_t flags_clear,
	uint16_t extended_set,
	uint16_t extended_clear);

/*
 * GitKit addition, implemented in Sources/Clibgit2Patches/index_info_only.c:
 * `git update-index --add --remove --info-only <path>` on any index, also a
 * standalone one. Stats `path` (relative to the work tree) first, then hashes
 * it as the index-to-workdir diff does (filters, symbolic link targets)
 * without writing an object, and stores id and stat data. A stamp (mtime or
 * ctime) at or after the racy cut-off is stored with file size 0, so the next
 * diff compares content. Returns 1 when recorded, 0 when the file is gone (its
 * entry, if any, is removed) and GIT_EINVALID for a directory or other
 * non-file.
 */
GIT_EXTERN(int) gitkit_index_record_workdir_path(
	git_index *index,
	git_repository *repo,
	const char *path,
	int64_t racy_seconds,
	uint32_t racy_nanoseconds);

/*
 * GitKit addition, implemented in Sources/Clibgit2Patches/index_lock.c:
 * take `index.lock` for an operation that reads the index without writing it
 * (`git commit` holds it until HEAD has moved). Returns GIT_ELOCKED when
 * another process holds it. `gitkit_index_lock_release` removes the lock file
 * without writing the index; it accepts NULL.
 */
typedef struct gitkit_index_lock gitkit_index_lock;
GIT_EXTERN(int) gitkit_index_lock_acquire(gitkit_index_lock **out, git_repository *repo);
GIT_EXTERN(void) gitkit_index_lock_release(gitkit_index_lock *lock);

/*
 * GitKit addition, implemented in Sources/Clibgit2Patches/git_similarity.c:
 * git's rename similarity (diffcore-delta.c, estimate_similarity) as a
 * metric for git_diff_find_options, scoring 0-100 as git prints it.
 */
GIT_EXTERN(void) gitkit_git_similarity_metric(git_diff_similarity_metric *out);

/*
 * GitKit addition, implemented in Sources/Clibgit2Patches/lockfile.c: git's
 * `<path>.lock`, created exclusively (GIT_ELOCKED when it exists).
 * `gitkit_lockfile_commit` writes `data` to it and renames it over `path`;
 * `gitkit_lockfile_release` removes it unless committed, and frees `lock`
 * (it accepts NULL).
 */
typedef struct gitkit_lockfile gitkit_lockfile;
GIT_EXTERN(int) gitkit_lockfile_acquire(gitkit_lockfile **out, const char *path);
GIT_EXTERN(int) gitkit_lockfile_commit(gitkit_lockfile *lock, const void *data, size_t len);
GIT_EXTERN(void) gitkit_lockfile_release(gitkit_lockfile *lock);

/*
 * GitKit addition, implemented in Sources/Clibgit2Patches/reencode.c: git's
 * reencode_string_len(), converting `in_len` bytes from charset `from` to `to`
 * with iconv. On success returns 0 and a NUL-terminated `*out` (release with
 * free()) of `*out_len` bytes; -1 when the bytes don't convert, -2 when iconv
 * doesn't know the pair or the platform has no iconv (Windows, Android < 28).
 */
GIT_EXTERN(int) gitkit_reencode(
	char **out, size_t *out_len,
	const char *in, size_t in_len,
	const char *to, const char *from);

/*
 * GitKit addition, implemented in Sources/Clibgit2Patches/wildmatch_export.c:
 * git's wildmatch, as libgit2 carries it. `flags` takes GITKIT_WM_CASEFOLD
 * and GITKIT_WM_PATHNAME; returns 0 on a match.
 */
#define GITKIT_WM_CASEFOLD 1
#define GITKIT_WM_PATHNAME 2
GIT_EXTERN(int) gitkit_wildmatch(const char *pattern, const char *text, unsigned int flags);

/*
 * GitKit addition, implemented in Sources/Clibgit2Patches/config_file_patched.c:
 * authorise the `[include]` / `[includeIf]` files libgit2 reads. The callback
 * is called, before the file is stat'd or read, for every include file —
 * including one named by an included file — with its path, the path of the
 * file that named it (NULL if unknown) and its depth (1 for a file the main
 * config includes). Return 0 to allow it; any other value refuses it and the
 * config load fails with GIT_ERROR_CONFIG. It runs each time the include is
 * read, so again when a config is reloaded.
 *
 * The policy in force is the one set for the repository the config belongs
 * to, else the one set for the calling thread, else the process default. With
 * none, includes are read as before. `repo` NULL sets the process default; a
 * NULL `cb` removes the policy. A repository's policy must be removed before
 * the repository is freed. The thread policy covers a config read while the
 * repository is being opened, before there is a `git_repository *` to set it
 * for.
 */
typedef int (*gitkit_config_include_cb)(
	const char *path, const char *including_path, int depth, void *payload);
GIT_EXTERN(int) gitkit_config_set_include_callback(
	git_repository *repo, gitkit_config_include_cb cb, void *payload);

/*
 * The same, with the registration owning its payload: `retain` is called
 * for each callback in flight and `release` after it, and `release` once
 * more for the registration's own reference when the policy is replaced or
 * removed, so replacing it on another thread can't free a payload a
 * callback is using. (The payload arrives with that reference already
 * taken.)
 */
typedef void (*gitkit_config_payload_fn)(void *payload);
GIT_EXTERN(int) gitkit_config_set_include_policy(
	git_repository *repo, gitkit_config_include_cb cb, void *payload,
	gitkit_config_payload_fn retain, gitkit_config_payload_fn release);

/*
 * Sets the calling thread's policy (not retained: the caller keeps the
 * payload alive while it is set) and hands back the one it replaces, so a
 * nested scope can restore it. Either out pointer may be NULL.
 */
GIT_EXTERN(void) gitkit_config_set_thread_include_callback(
	gitkit_config_include_cb cb, void *payload,
	gitkit_config_include_cb *previous_cb, void **previous_payload);

/*
 * GitKit addition, implemented in Sources/Clibgit2Patches/config_cache_export.c:
 * after a backend was added to `repo`'s live config, forget the `core.*`
 * values libgit2 caches and its diff drivers, and re-read a loaded index's
 * capabilities, so the next use sees the new level. libgit2 forgets the
 * values itself when one is set or the config replaced, but not when a
 * backend is added.
 */
GIT_EXTERN(int) gitkit_repository_config_changed(git_repository *repo);

/*
 * GitKit addition, implemented in Sources/Clibgit2Patches/config_patched.c:
 * removes every level of `live` at or above `from` and moves every level of
 * `staged` (each at or above `from`, already opened) into it, leaving
 * `staged` empty. Fails, changing neither, only when it cannot make room or
 * a staged level is below `from`. The write order of the moved levels is
 * their level: the caller sets the order it wants afterwards.
 */
GIT_EXTERN(int) gitkit_config_replace_levels_from(
	git_config *live, git_config *staged, git_config_level_t from);

/*
 * GitKit addition, implemented in Sources/Clibgit2Patches/config_patched.c:
 * as gitkit_config_replace_levels_from, but the moved levels are never write
 * targets (write order -1), and the write order of every other level of
 * `live` is unchanged — for a config whose order the caller cannot restore,
 * such as one from git_config_open_default.
 */
GIT_EXTERN(int) gitkit_config_replace_levels_readonly_from(
	git_config *live, git_config *staged, git_config_level_t from);

/*
 * GitKit addition, implemented in Sources/Clibgit2Patches/repository_patched.c:
 * config levels for an operation, which every repository the calling thread
 * opens while the scope is pushed reads as part of its config from the open
 * on — the ones libgit2 opens internally (a submodule's, during status) too.
 * A level replaces the search-path file of the same level, which is then not
 * read; the open's write target stays the repository's own config file. A
 * level never yields core.repositoryformatversion, core.bare, core.worktree
 * or extensions.* (git reads them from the repository's own config only),
 * nor do the files it includes. A level's file reads as empty when missing;
 * _add_file refuses one that exists but cannot be read, and an open that
 * finds it unreadable later fails (it does not open with no config).
 *
 * Build a scope with _new and _add_* (each copies its arguments; adding a
 * level again replaces it), push it on the thread that runs the operation,
 * pop it on that thread (innermost first; popping restores the scope the push
 * found), then free it. While nested, a level is the innermost scope's that
 * has it; the outer scopes' other levels stay in force. A failure to read a level or a refused include while
 * the scope is pushed is recorded: _first_failure returns the first one not
 * marked as handed back (its message lives as long as the scope), and
 * _mark_reported marks the calling thread's newest record when it is the
 * error a call is returning. Only the SYSTEM, XDG, GLOBAL and APP levels can
 * be replaced. APP is the whole command-line set, which may be layered:
 * _reset_layers makes it an empty set, _add_layer_* append a layer, and an
 * open adds layer i at APP + i, so a later layer wins a single read.
 * _check_readable is the readability check a level's file gets: 0 when it
 * is readable or missing. Used by GitKit's Swift layer; not a stable API.
 */
typedef struct gitkit_config_scope gitkit_config_scope;
GIT_EXTERN(int) gitkit_config_scope_new(gitkit_config_scope **out);
GIT_EXTERN(int) gitkit_config_scope_add_file(
	gitkit_config_scope *scope, git_config_level_t level, const char *path);
GIT_EXTERN(int) gitkit_config_scope_add_entries(
	gitkit_config_scope *scope, git_config_level_t level,
	const char *text, size_t len, const char *backend_type);
GIT_EXTERN(int) gitkit_config_scope_reset_layers(gitkit_config_scope *scope);
GIT_EXTERN(int) gitkit_config_scope_add_layer_file(gitkit_config_scope *scope, const char *path);
GIT_EXTERN(int) gitkit_config_scope_add_layer_entries(
	gitkit_config_scope *scope, const char *text, size_t len, const char *backend_type);
/* Conditional command elements, copied and evaluated per opened handle.
 * _install stages the complete prospective config and swaps it atomically,
 * preserving lower-level write order; it borrows cfg/repo for the call. */
GIT_EXTERN(int) gitkit_config_scope_add_layer_command(gitkit_config_scope *scope, const char *text, size_t len);
GIT_EXTERN(int) gitkit_config_scope_install(gitkit_config_scope *scope, git_config *cfg, git_repository *repo);
GIT_EXTERN(size_t) gitkit_config_scope_diagnostic_count(const gitkit_config_scope *scope);
GIT_EXTERN(void) gitkit_config_scope_diagnostic(const gitkit_config_scope *scope, size_t index,
	const char **condition, const char **gitdir);
GIT_EXTERN(int) gitkit_config_file_check_readable(const char *path);
GIT_EXTERN(int) gitkit_config_scope_push(gitkit_config_scope *scope);
GIT_EXTERN(int) gitkit_config_scope_pop(gitkit_config_scope *scope);
GIT_EXTERN(void) gitkit_config_scope_free(gitkit_config_scope *scope);
GIT_EXTERN(int) gitkit_config_scope_has_level(git_config_level_t level);
GIT_EXTERN(int) gitkit_config_scope_first_failure(
	const gitkit_config_scope *scope, int *code, int *klass, const char **message);
/* For the failure _first_failure returns: 1 and its paths when it is an
 * include-depth failure (see gitkit_config_include_depth_last), else 0. */
GIT_EXTERN(int) gitkit_config_scope_first_failure_include_depth(
	const gitkit_config_scope *scope, int *limit, const char **included, const char **including);
GIT_EXTERN(void) gitkit_config_scope_mark_reported(int klass, const char *message);

/*
 * GitKit addition, implemented in Sources/Clibgit2Patches/config_condition.c:
 * the calling thread's newest "exceeded maximum include depth" failure (a
 * GIT_ERROR_CONFIG error). Returns 1 and the depth limit, the resolved path
 * of the file being included, the path of the file including it ("the
 * command line" for a command-line include) and the libgit2 message it set,
 * or 0 when there is none. The strings live until the next such failure on
 * the thread or _clear. Used by GitKit's Swift layer; not a stable API.
 */
GIT_EXTERN(int) gitkit_config_include_depth_last(int *limit, const char **included,
	const char **including, const char **message);
GIT_EXTERN(void) gitkit_config_include_depth_clear(void);

/*
 * GitKit addition, implemented in Sources/Clibgit2Patches/worktree_patched.c:
 * git_worktree_add(), which, when it fails after making the worktree's git
 * and working directories, removes them if they still hold exactly the
 * files it wrote there, unchanged, and keeps both otherwise. `*made` (when
 * non-NULL) tells which: GITKIT_WORKTREE_ADD_NOT_MADE when the add made
 * neither directory, _REMOVED when it made and removed them, _KEPT when
 * they stay (the add succeeded, or they couldn't be proven its own).
 */
#define GITKIT_WORKTREE_ADD_NOT_MADE 0
#define GITKIT_WORKTREE_ADD_REMOVED 1
#define GITKIT_WORKTREE_ADD_KEPT 2
GIT_EXTERN(int) gitkit_worktree_add(
	git_worktree **out, git_repository *repo,
	const char *name, const char *worktree,
	const git_worktree_add_options *opts, int *made);

/*
 * GitKit addition, implemented in Sources/Clibgit2Patches/created_dir.c:
 * git_repository_init(), refusing to reinitialise a repository, that makes
 * the directory at `path` (when there is none) and its `.git` exclusively
 * itself. When the init then fails — its open's config load refusing an
 * include, say — what it made is removed if it holds nothing but what an
 * init writes, and kept otherwise; libgit2's error is left as it was.
 * Where identity can't be proven (Windows on FAT, a network share), it is
 * kept.
 */
GIT_EXTERN(int) gitkit_repository_init_created(
	git_repository **out, const char *path, unsigned bare);

/*
 * GitKit testing seam, implemented in Sources/Clibgit2Patches/created_dir.c:
 * on the calling thread, `hook` (NULL clears it) runs with a rolled-back
 * directory's path just before a kept one is renamed back there. Not a
 * stable API.
 */
typedef void (*gitkit_created_restore_hook)(const char *path);
GIT_EXTERN(void) gitkit_created_set_restore_hook(gitkit_created_restore_hook hook);

/*
 * GitKit testing seam, implemented in Sources/Clibgit2Patches/created_dir.c:
 * on the calling thread, `hook` (NULL clears it) runs with a rolled-back
 * directory's private path once it has been checked, just before what it
 * holds is deleted. Windows only; not a stable API.
 */
GIT_EXTERN(void) gitkit_created_set_delete_hook(gitkit_created_restore_hook hook);

/*
 * GitKit testing seam, implemented in Sources/Clibgit2Patches/created_dir.c:
 * on the calling thread, `hook` (NULL clears it) runs with a GitKit init's
 * git directory just before each config read of the init records or checks
 * what it wrote. Not a stable API.
 */
GIT_EXTERN(void) gitkit_created_set_notify_hook(gitkit_created_restore_hook hook);

/*
 * GitKit testing seam, implemented in Sources/Clibgit2Patches/created_dir.c
 * and created_dir_win32.c: why the identity and rollback checks on the
 * calling thread failed since the last call (Windows: source line and
 * Win32 error of each; elsewhere empty), copied to `out` and cleared. Not
 * a stable API.
 */
GIT_EXTERN(void) gitkit_created_trace(char *out, size_t len);

/*
 * GitKit addition, implemented in Sources/Clibgit2Patches/created_dir.c:
 * git_branch_delete() for a branch the caller created, deleting the ref
 * only while it still points where `branch` does (compare-and-delete).
 * Once the ref is gone, of its `branch.<name>` config only the upstream the
 * caller wrote — `remote` and `merge`, NULL for none — is removed, and only
 * while it still holds those values; the rest is someone else's and stays.
 */
GIT_EXTERN(int) gitkit_branch_delete_created(
	git_reference *branch, const char *remote, const char *merge);

#endif /* GITKIT_LIBGIT2_H */
