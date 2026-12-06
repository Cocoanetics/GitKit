/*
 * GitKit shim — `git update-index --add --remove --info-only <path>` on any
 * index, including a standalone one opened with `git_index_open`.
 *
 * libgit2's public API records a working-tree file only through
 * `git_index_add_bypath`, which writes the blob to the object database and
 * needs the repository's own index. This records the object id the file
 * would have — hashed exactly as the index-to-workdir diff hashes it (the
 * repository's filters, a symbolic link's target) — together with the stat
 * data that diff's work-tree iterator compares, and writes no object. It uses
 * libgit2's internal stat and hashing helpers (src/libgit2/index.h, odb.h),
 * which is why it lives here. Declared for Swift in CGitKit's gitkit_libgit2.h.
 */
#include "common.h"
#include "index.h"
#include "odb.h"
#include "filter.h"
#include "futils.h"
#include "repository.h"

int gitkit_index_record_workdir_path(
	git_index *index,
	git_repository *repo,
	const char *path,
	int64_t racy_seconds,
	uint32_t racy_nanoseconds)
{
	git_str full_path = GIT_STR_INIT;
	git_filter_list *fl = NULL;
	git_index_entry entry;
	const git_index_entry *existing;
	struct stat st;
	int error, fd;

	if ((error = git_repository_workdir_path(&full_path, repo, path)) < 0)
		return error;

	/* Stat before hashing: a write in between leaves a newer stamp than
	 * the one recorded, so the next diff hashes the file again. */
	if ((error = p_lstat(full_path.ptr, &st)) < 0 && errno != ENOENT && errno != ENOTDIR) {
		git_str_dispose(&full_path);
		return git_fs_path_set_error(errno, path, "stat");
	}
	/* Gone, or replaced by a directory (whose files are recorded by their
	 * own paths): remove the entry, as update-index --remove does. */
	if (error < 0 || S_ISDIR(st.st_mode)) {
		git_str_dispose(&full_path);
		git_error_clear();
		if ((error = git_index_remove(index, path, 0)) == GIT_ENOTFOUND) {
			git_error_clear();
			error = 0;
		}
		return error < 0 ? error : 0;
	}
	if (!S_ISREG(st.st_mode) && !S_ISLNK(st.st_mode)) {
		git_str_dispose(&full_path);
		git_error_set(GIT_ERROR_INDEX, "'%s' is neither a file nor a symbolic link", path);
		return GIT_EINVALID;
	}

	memset(&entry, 0, sizeof(entry));
	git_index_entry__init_from_stat(&entry, &st, true);
	entry.path = path;

	/* Mode as git_index_add_bypath would store it under the index's caps. */
	existing = git_index_get_bypath(index, path, 0);
	if (index->no_symlinks && S_ISREG(entry.mode) && existing && S_ISLNK(existing->mode))
		entry.mode = existing->mode;
	else if (index->distrust_filemode && S_ISREG(entry.mode))
		entry.mode = (existing && S_ISREG(existing->mode)) ?
			existing->mode : git_index__create_mode(0666);

	if (S_ISLNK(st.st_mode)) {
		error = git_odb__hashlink(&entry.id, full_path.ptr, index->oid_type);
	} else if (!git__is_sizet(st.st_size)) {
		git_error_set(GIT_ERROR_NOMEMORY, "file size overflow (for 32-bits) on '%s'", path);
		error = -1;
	} else if (!(error = git_filter_list_load(&fl, repo, NULL, path,
			GIT_FILTER_TO_ODB, GIT_FILTER_ALLOW_UNSAFE))) {
		if ((fd = git_futils_open_ro(full_path.ptr)) < 0) {
			error = fd;
		} else {
			error = git_odb__hashfd_filtered(&entry.id, fd, (size_t)st.st_size,
				GIT_OBJECT_BLOB, index->oid_type, fl);
			p_close(fd);
		}
		git_filter_list_free(fl);
	}
	git_str_dispose(&full_path);
	if (error < 0)
		return error;

	/* Git's racy-clean smudge: a stamp no older than the cut-off could
	 * hide a write in the same tick, so a zero size makes the next diff
	 * compare the content. */
	if ((int64_t)entry.mtime.seconds > racy_seconds ||
	    ((int64_t)entry.mtime.seconds == racy_seconds && entry.mtime.nanoseconds >= racy_nanoseconds) ||
	    (int64_t)entry.ctime.seconds > racy_seconds ||
	    ((int64_t)entry.ctime.seconds == racy_seconds && entry.ctime.nanoseconds >= racy_nanoseconds))
		entry.file_size = 0;

	if ((error = git_index_add(index, &entry)) < 0)
		return error;
	return 1;
}
