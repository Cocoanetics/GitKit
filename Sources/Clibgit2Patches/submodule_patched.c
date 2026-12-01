/*
 * GitKit shim — resolve relative submodule URLs against local origins.
 *
 * submodule.c's get_url_base() copies the default remote URL verbatim. If
 * that origin is a relative local path, applying a relative .gitmodules URL
 * leaves a relative path in the parent's submodule config and the child's
 * remote. A subsequent local fetch opens that path from the process cwd,
 * which need not be either repository's workdir.
 *
 * Within submodule.c only, route its single git_fs_path_apply_relative()
 * call through a wrapper that first anchors a relative local base to the
 * owning repository's workdir. A separator before the first colon makes
 * the base a local path, as in Git. Use lexical path helpers so syncing
 * does not require the remote to exist.
 * For file:/// origins, protect the path's root slash as well as file://
 * from relative resolution. Other URLs retain libgit2's existing resolution.
 * The upstream source remains pristine.
 */
#include "submodule.h"
#include "repository.h"
#include "fs_path.h"

static int gitkit_submodule_base_is_local(const char *base)
{
	const char *p;

	for (p = base; *p; p++) {
		if (*p == ':')
			return 0;
		if (git_fs_path_is_dirsep(*p))
			return 1;
	}

	return 1;
}

static int gitkit_submodule_apply_relative(
	git_str *base, const char *relative, git_repository *repo)
{
	git_str anchored = GIT_STR_INIT;
	int error;

	if (base->size && git_fs_path_root(base->ptr) < 0 &&
	    gitkit_submodule_base_is_local(base->ptr)) {
		if ((error = git_repository__ensure_not_bare(
				repo, "resolve relative submodule URL")) < 0 ||
		    (error = git_str_joinpath(&anchored,
				git_repository_workdir(repo), base->ptr)) < 0)
			goto out;

		/* On Windows, resolve backslash-separated relative origins too. */
		git_fs_path_mkposix(anchored.ptr);
		git_str_swap(base, &anchored);
	}

	if (!git__prefixcmp(base->ptr, "file:///")) {
		/* The default URL ceiling protects only file://, dropping the
		 * leading slash of an empty-authority URL's absolute path. */
		if (!(error = git_str_joinpath(base, base->ptr, relative)))
			error = git_fs_path_resolve_relative(base, strlen("file:///"));
	} else {
		error = git_fs_path_apply_relative(base, relative);
	}

out:
	git_str_dispose(&anchored);
	return error;
}

#define git_fs_path_apply_relative(base, relative) \
	gitkit_submodule_apply_relative(base, relative, repo)
#include "submodule.c"
#undef git_fs_path_apply_relative
