// swift-tools-version: 6.1
import PackageDescription

// =============================================================================
// GitKit — libgit2, packaged for SwiftPM.
//
//   • libgit2 is a git submodule (vendor/libgit2) pinned to an official upstream
//     release tag, and is compiled byte-for-byte pristine — no edits, ever.
//     GitKit versions independently; each release documents the libgit2 it
//     vendors (see the README's versioning table).
//   • `Clibgit2` compiles libgit2's C directly (no CMake) via
//     LIBGIT2_NO_FEATURES_H + the per-host `-D` matrix below. Its
//     publicHeadersPath points at a header-free dir, so SwiftPM builds NO
//     module over libgit2's raw include/ (whose auto umbrella-directory would
//     drag in the vestigial git2/stdint.h polyfill and break on Windows).
//   • `CGitKit` is the curated module consumers import. SwiftPM's C-module
//     build only searches a target's publicHeadersPath (never cSettings header
//     paths), so libgit2's public headers are *vendored* next to a custom
//     umbrella in Sources/CGitKit/include (re-synced per release by
//     Scripts/update-libgit2.sh — the submodule stays pristine). The umbrella
//     includes git2.h (not the stdint.h polyfill) and applies the two Windows
//     (MSVC/clang-cl) shims before it.
//   • indexer.c / xdiff/xpatience.c define a file-local `struct entry` that
//     collides with POSIX <search.h> under SwiftPM's module C build; they're
//     compiled via translation-unit-scoped `#include` shims (Clibgit2Patches).
//   • transports/ssh_exec.c and util/unix/process.c are shimmed the same
//     way so the ssh_exec transport reaps its `ssh` child on close instead
//     of leaking a zombie (issue #38; libgit2/libgit2#7437 upstream).
//   • remote.c is shimmed the same way so a negative fetch refspec keeps
//     the refs it excludes out of the ref updates and FETCH_HEAD, as git
//     does; upstream libgit2 only leaves them out of the negotiation.
//   • submodule.c is shimmed so relative local origins resolve against the
//     owning repository's workdir before resolving relative submodule URLs.
//     Relative resolution also preserves the root slash in file:/// origins.
//   • config_file.c is shimmed the same way so `git config set/unset` count
//     only the entries of the file being written, not those an `[include]`
//     file repeats, as git does, and a host can authorise the `[include]`
//     files libgit2 reads (ConfigIncludePolicy).
//   • config.c is shimmed so a repository's command-line config levels
//     (ConfigLayer) are replaced as one set, without disturbing the others.
//   • filter.c is shimmed so a failed filter-list load cleans the payloads
//     earlier filters returned from their check callbacks.
//   • streams/openssl_dynamic.c is shimmed to hide its OpenSSL function-pointer
//     globals, which otherwise interpose system OpenSSL functions on ELF hosts.
//   • refdb_fs.c is shimmed so compare-and-delete preserves reflogs on a
//     mismatch, uses the right linked-worktree path, and serializes packed-ref
//     read-modify-write cycles across repository handles.
//   • repository.c is shimmed so every repository a thread opens — the ones
//     libgit2 opens internally, like a submodule's during status, too —
//     reads the levels of the thread's operation configuration scope.
//   • worktree.c is shimmed so a worktree add that fails after making the
//     new worktree removes it, only while it holds exactly what the add
//     wrote (Clibgit2Patches/created_dir.c; on Windows, by handle and file
//     ID, created_dir_win32.c, which compiles to nothing elsewhere).
//   • Consumers only import `GitKit`.
// =============================================================================

let libgit2 = "vendor/libgit2"

// Preprocessor defines — libgit2's feature matrix. Shared by the libgit2 target
// and the struct-entry shim target (which compiles two libgit2 .c files).
var defines: [CSetting] = [
    // NB: define names must match what the PINNED RELEASE's source reads.
    // libgit2 main renamed much of the feature matrix post-1.9.x (upstream
    // PR #6994: GIT_USE_NSEC→GIT_NSEC, GIT_USE_ICONV→GIT_I18N_ICONV,
    // GIT_NTLM→GIT_AUTH_NTLM, GIT_SECURE_TRANSPORT→GIT_HTTPS_SECURETRANSPORT,
    // GIT_WINHTTP→GIT_HTTPS_WINHTTP, …). Using the new names against a 1.9.x
    // tag silently compiles those features OUT (e.g. nsec timestamps off ⇒
    // git_stash_apply misdetects same-second changes; TLS backend unselected).
    // This matrix uses the 1.9.4 spellings — re-audit on every libgit2 bump:
    //   for each -D: grep it in vendor/libgit2/{src,include,deps} (*.c,*.h).
    .define("LIBGIT2_NO_FEATURES_H"),
    .define("GIT_THREADS", to: "1"),
    .define("GIT_ARCH_64", to: "1"),

    // PCRE (builtin regex)
    .define("GIT_REGEX_BUILTIN", to: "1"),
    .define("SUPPORT_PCRE8", to: "1"),
    .define("HAVE_STDINT_H", to: "1"),
    .define("HAVE_INTTYPES_H", to: "1"),
    .define("HAVE_MEMMOVE", to: "1"),
    .define("HAVE_STRERROR", to: "1"),
    .define("LINK_SIZE", to: "2"),
    .define("PARENS_NEST_LIMIT", to: "250"),
    .define("MATCH_LIMIT", to: "10000000"),
    .define("MATCH_LIMIT_RECURSION", to: "10000000"),
    .define("NEWLINE", to: "10"),
    .define("NO_RECURSE", to: "1"),
    .define("POSIX_MALLOC_THRESHOLD", to: "10"),
    .define("BSR_ANYCRLF", to: "0"),
    .define("MAX_NAME_SIZE", to: "32"),
    .define("MAX_NAME_COUNT", to: "10000"),

    // SSH transport (exec-based; not on Windows/Android).
    .define("GIT_SSH", to: "1", .when(platforms: [.macOS, .iOS, .linux])),
    .define("GIT_SSH_EXEC", to: "1", .when(platforms: [.macOS, .iOS, .linux])),

    .define("GIT_HTTPPARSER_BUILTIN", to: "1"),
    .define("GIT_HTTPS", to: "1",
            .when(platforms: [.macOS, .iOS, .tvOS, .watchOS, .linux, .android, .windows])),
    .define("GIT_IO_POLL", to: "1",
            .when(platforms: [.macOS, .iOS, .tvOS, .watchOS, .linux, .android])),
    .define("GIT_IO_WSAPOLL", to: "1", .when(platforms: [.windows])),
    // Nanosecond stat granularity. Without it, files changed within the same
    // second as the index write are invisible to stat-based comparison — the
    // exact window git's racy-index protection (and stash apply) depends on.
    .define("GIT_USE_NSEC", to: "1"),
    .define("GIT_USE_FUTIMENS", to: "1",
            .when(platforms: [.macOS, .iOS, .tvOS, .watchOS, .linux, .android])),

    // NTLM via the bundled ntlmclient on POSIX. Windows gets NTLM through
    // SSPI automatically (auth_ntlm.h keys on GIT_WIN32); ntlmclient is
    // excluded from the Windows build, so GIT_NTLM must not be set there.
    .define("GIT_NTLM", to: "1",
            .when(platforms: [.macOS, .iOS, .tvOS, .watchOS, .linux, .android])),
    .define("NTLM_STATIC", to: "1",
            .when(platforms: [.macOS, .iOS, .tvOS, .watchOS, .linux, .android])),
    .define("UNICODE_BUILTIN", to: "1",
            .when(platforms: [.macOS, .iOS, .tvOS, .watchOS, .linux, .android])),

    .define("GIT_COMPRESSION_BUILTIN", to: "1"),
]

// Files NOT to compile in Clibgit2Patches, relative to its own path. Only
// process_patched.c needs this: it wraps src/util/unix/process.c, which
// isn't part of the Windows build (see the Windows branch's directory-level
// "src/util/unix" exclude above) — ssh_exec_patched.c is left unconditional
// since it degenerates to an empty TU on its own, the same as the upstream
// file it replaces (its content is entirely `#ifdef GIT_SSH_EXEC`, which is
// never defined on Windows).
var patchExcludes: [String] = []

// Files NOT to compile, relative to the submodule (Clibgit2's path).
var excludes: [String] = [
    "deps/llhttp/CMakeLists.txt", "deps/llhttp/LICENSE-MIT",
    "deps/pcre/CMakeLists.txt", "deps/pcre/COPYING", "deps/pcre/LICENCE",
    "deps/pcre/cmake", "deps/pcre/config.h.in",
    "deps/xdiff/CMakeLists.txt",
    "deps/zlib/CMakeLists.txt", "deps/zlib/LICENSE",
    "deps/ntlmclient/CMakeLists.txt",
    "src/libgit2/CMakeLists.txt", "src/libgit2/experimental.h.in",
    "src/libgit2/git2.rc", "src/libgit2/config.cmake.in",
    "src/util/CMakeLists.txt", "src/util/git2_features.h.in",
    "src/util/hash/mbedtls.c", "src/util/hash/mbedtls.h",
    "deps/ntlmclient/crypt_mbedtls.c", "deps/ntlmclient/crypt_mbedtls.h",
    "deps/ntlmclient/crypt_builtin_md4.c",
    "deps/ntlmclient/unicode_iconv.c", "deps/ntlmclient/unicode_iconv.h",

    // Compiled via Sources/Clibgit2Patches/*_patched.c (struct entry rename).
    "src/libgit2/indexer.c",
    "deps/xdiff/xpatience.c",

    // Compiled via Sources/Clibgit2Patches/ssh_exec_patched.c, whose close
    // path reaps the `ssh` child instead of leaking a zombie (issue #38).
    "src/libgit2/transports/ssh_exec.c",

    // Compiled via Sources/Clibgit2Patches/remote_patched.c, whose ref
    // updates honour negative fetch refspecs.
    "src/libgit2/remote.c",

    // Compiled via Sources/Clibgit2Patches/submodule_patched.c, which anchors
    // relative local origins to the owning repository's workdir.
    "src/libgit2/submodule.c",

    // Compiled via Sources/Clibgit2Patches/config_patched.c, which adds
    // the atomic replacement of a config's command-line levels.
    "src/libgit2/config.c",

    // Compiled via Sources/Clibgit2Patches/config_file_patched.c, whose
    // set/unset consider only the entries of the file being written and
    // every include file is offered to the host's policy before it is read.
    "src/libgit2/config_file.c",

    // Compiled via Sources/Clibgit2Patches/filter_patched.c, whose failed
    // list-load path cleans payloads already returned by filter callbacks.
    "src/libgit2/filter.c",

    // Internal OpenSSL function-pointer globals must not be dynamic exports.
    "src/libgit2/streams/openssl_dynamic.c",

    // Compiled via Sources/Clibgit2Patches/refdb_fs_patched.c, whose guarded
    // delete fixes reflog ordering, linked-worktree paths and packed locking.
    "src/libgit2/refdb_fs.c",

    // Compiled via Sources/Clibgit2Patches/repository_patched.c, whose config
    // load adds the calling thread's operation configuration levels.
    "src/libgit2/repository.c",

    // Compiled via Sources/Clibgit2Patches/worktree_patched.c, whose failed
    // add removes the worktree it provably made.
    "src/libgit2/worktree.c",
]

// Header search paths for the .c compilation, relative to Clibgit2's path
// (the submodule). The .c compile against the pristine submodule headers.
var coreHeaderPaths: [CSetting] = [
    .headerSearchPath("include"),
    .headerSearchPath("deps/llhttp"),
    .headerSearchPath("deps/pcre"),
    .headerSearchPath("deps/xdiff"),
    .headerSearchPath("deps/zlib"),
    .headerSearchPath("deps/ntlmclient"),
    .headerSearchPath("src/libgit2"),
    .headerSearchPath("src/util"),
]
// The shims live in Sources/Clibgit2Patches and reach into the pristine submodule.
var shimHeaderPaths: [CSetting] = [
    .headerSearchPath("../../\(libgit2)/src/libgit2"),
    .headerSearchPath("../../\(libgit2)/src/util"),
    .headerSearchPath("../../\(libgit2)/deps/xdiff"),
    .headerSearchPath("../../\(libgit2)/deps/llhttp"),
    .headerSearchPath("../../\(libgit2)/deps/pcre"),
    .headerSearchPath("../../\(libgit2)/deps/ntlmclient"),
    .headerSearchPath("../../\(libgit2)/deps/zlib"),
    .headerSearchPath("../../\(libgit2)/include"),
]

var linkerSettings: [LinkerSetting] = []

// -----------------------------------------------------------------------------
// Host dispatch. `#if os(...)` selects the source-exclusion set for the build
// host; `.when(platforms:)` above refines defines per target platform.
//   macOS host → Apple targets · Linux host → Linux + Android · Windows host.
// -----------------------------------------------------------------------------
#if os(macOS)
    excludes += [
        "src/util/hash/win32.c", "src/util/hash/win32.h", "src/util/win32",
        "src/util/hash/builtin.c", "src/util/hash/builtin.h",
        "src/util/hash/collisiondetect.c", "src/util/hash/collisiondetect.h",
        "src/util/hash/rfc6234", "src/util/hash/sha1dc",
        "src/util/hash/openssl.c", "src/util/hash/openssl.h",
        "deps/ntlmclient/crypt_openssl.c", "deps/ntlmclient/crypt_openssl.h",
        // Compiled via Sources/Clibgit2Patches/process_patched.c, whose
        // git_process_free() backstops the ssh_exec reap (issue #38).
        "src/util/unix/process.c",
    ]
    defines += [
        .define("GIT_QSORT_BSD"),
        .define("GIT_SECURE_TRANSPORT", to: "1"),
        .define("GIT_SHA1_COMMON_CRYPTO", to: "1"),
        .define("GIT_SHA256_COMMON_CRYPTO", to: "1"),
        // Empty, exactly as transports/auth_ntlm.h re-defines it for
        // GIT_SECURE_TRANSPORT; a bare -D (value 1) differs ⇒ -Wmacro-redefined.
        .define("CRYPT_COMMONCRYPTO", to: ""),
        .define("GIT_USE_STAT_MTIMESPEC", to: "1"),
        .define("GIT_USE_ICONV", to: "1"),
    ]
    linkerSettings += [.linkedLibrary("iconv")]

#elseif os(Windows)
    excludes += [
        "src/util/unix", "deps/ntlmclient",
        "src/util/hash/common_crypto.c", "src/util/hash/common_crypto.h",
        "deps/ntlmclient/crypt_commoncrypto.c", "deps/ntlmclient/crypt_commoncrypto.h",
        "src/util/hash/builtin.c", "src/util/hash/builtin.h",
        "src/util/hash/collisiondetect.c", "src/util/hash/collisiondetect.h",
        "src/util/hash/rfc6234", "src/util/hash/sha1dc",
        "src/util/hash/openssl.c", "src/util/hash/openssl.h",
        "deps/winhttp",
    ]
    patchExcludes += ["process_patched.c"]
    defines += [
        .define("GIT_QSORT_MSC"),
        .define("GIT_WINHTTP", to: "1"),
        .define("GIT_SHA1_WIN32", to: "1"),
        .define("GIT_SHA256_WIN32", to: "1"),
        .define("WIN32"),
        .define("_WIN32_WINNT", to: "0x0600"),
        // libgit2's public headers assume two things MSVC/clang-cl doesn't
        // provide. The curated umbrella applies the same shims for the Swift
        // module; these defines cover libgit2's own .c compilation:
        //  • `ssize_t` → ptrdiff_t (same width); used by git2/sys/stream.h.
        .define("ssize_t", to: "ptrdiff_t"),
        //  • skip libgit2's bundled VS2008-era <stdint.h> polyfill so the real
        //    system <stdint.h> wins (no int16_t/etc. redefinition).
        .define("_MSC_STDINT_H_", to: "1"),
    ]
    linkerSettings += [
        .linkedLibrary("ws2_32"), .linkedLibrary("secur32"),
        .linkedLibrary("winhttp"), .linkedLibrary("rpcrt4"),
        .linkedLibrary("crypt32"), .linkedLibrary("ole32"), .linkedLibrary("bcrypt"),
    ]

#else // Linux / Android
    excludes += [
        "src/util/hash/win32.c", "src/util/hash/win32.h", "src/util/win32",
        "src/util/hash/common_crypto.c", "src/util/hash/common_crypto.h",
        "deps/ntlmclient/crypt_commoncrypto.c", "deps/ntlmclient/crypt_commoncrypto.h",
        // We hash via collisiondetect (SHA1) + builtin/rfc6234 (SHA256), not the
        // OpenSSL hash backend. In 1.9.4 the rfc6234 `SHA1` enum collides with
        // <openssl/sha.h>'s `SHA1()` if this TU is compiled, so drop it.
        "src/util/hash/openssl.c", "src/util/hash/openssl.h",
        // Compiled via Sources/Clibgit2Patches/process_patched.c, whose
        // git_process_free() backstops the ssh_exec reap (issue #38).
        "src/util/unix/process.c",
    ]
    defines += [
        .define("_GNU_SOURCE"),
        .define("GIT_QSORT_GNU", .when(platforms: [.linux])),
        .define("GIT_OPENSSL", to: "1", .when(platforms: [.linux, .android])),
        .define("GIT_OPENSSL_DYNAMIC", to: "1", .when(platforms: [.linux, .android])),
        // libgit2 1.9.4 selects the collision-detecting builtin SHA1 via
        // GIT_SHA1_COLLISIONDETECT (older releases used GIT_SHA1_BUILTIN).
        .define("GIT_SHA1_COLLISIONDETECT", to: "1"),
        .define("GIT_SHA256_BUILTIN", to: "1"),
        .define("SHA1DC_NO_STANDARD_INCLUDES", to: "1"),
        .define("SHA1DC_CUSTOM_INCLUDE_SHA1_C", to: "\"git2_util.h\""),
        .define("SHA1DC_CUSTOM_INCLUDE_UBC_CHECK_C", to: "\"git2_util.h\""),
        // Empty, matching auth_ntlm.h's own GIT_OPENSSL definition (see the
        // CRYPT_COMMONCRYPTO note above).
        .define("CRYPT_OPENSSL", to: "", .when(platforms: [.linux, .android])),
        .define("CRYPT_OPENSSL_DYNAMIC", .when(platforms: [.linux, .android])),
        .define("OPENSSL_API_COMPAT", to: "0x10100000L", .when(platforms: [.linux, .android])),
        .define("GIT_USE_STAT_MTIM", to: "1"),
        .define("GIT_RAND_GETENTROPY", to: "1", .when(platforms: [.linux, .android])),
        .define("GIT_RAND_GETLOADAVG", to: "1", .when(platforms: [.linux])),
    ]
    coreHeaderPaths += [
        .headerSearchPath("src/util/hash/sha1dc"),
        .headerSearchPath("src/util/hash/rfc6234"),
    ]
    shimHeaderPaths += [
        .headerSearchPath("../../\(libgit2)/src/util/hash/sha1dc"),
        .headerSearchPath("../../\(libgit2)/src/util/hash/rfc6234"),
    ]
    linkerSettings += [
        .linkedLibrary("z"),
        .linkedLibrary("dl"),
        .linkedLibrary("pthread", .when(platforms: [.linux])),
    ]
#endif

let package = Package(
    name: "GitKit",
    // tvOS/watchOS are intentionally omitted: libgit2's process layer
    // (src/util/unix/process.c) calls fork/execve, which Apple marks
    // unavailable there.
    platforms: [.macOS(.v13), .iOS(.v16)],
    products: [
        .library(name: "GitKit", targets: ["GitKit"]),
        // The curated libgit2 C module (git2.h API, Windows-safe), for C/Swift
        // consumers that want the raw API directly — e.g. SwiftPorts' SwiftGit.
        .library(name: "CGitKit", targets: ["CGitKit"]),
    ],
    // Opt-in, build-time feature toggles. Off by default.
    //   • depending on this package:    .package(url: …, traits: ["Archive"])
    //   • building this package direct: swift build --traits Archive
    traits: [
        .trait(
            name: "Archive",
            description: "git archive support (Repository.archive) via libarchive (swift-archive)."),
    ],
    dependencies: [
        // libarchive-backed archive writer, used only by the trait-gated
        // `Repository.archive` (tar / tar.gz / tar.bz2 / tar.xz / tar.zstd /
        // zip). 3.8.9 is the first upstream tag that carries the
        // platform-narrowed filter gating (marcprux/swift-archive#2), which
        // is what lets iOS / Android consumers build with the trait on.
        //
        // Keep this a *version* requirement. SwiftPM refuses to let a
        // version-referenced package activate a branch- or revision-pinned
        // dependency, so a revision pin here would force every consumer who
        // enables `Archive` back onto `branch: "main"` for GitKit itself.
        .package(
            url: "https://github.com/marcprux/swift-archive",
            from: "3.8.9",
            traits: [.defaults,
                     "GzipSupport",
                     "Bzip2Support",
                     "LZMASupport",
                     "ZstdSupport"]),
    ],
    targets: [
        // Public Swift face — the only module consumers import. The Archive
        // product joins the build only when the `Archive` trait is enabled;
        // Repository+Archive.swift is gated `#if Archive` (the trait doubles
        // as a compilation condition) so it compiles to nothing otherwise.
        .target(
            name: "GitKit",
            dependencies: [
                "CGitKit",
                .product(name: "Archive", package: "swift-archive",
                         condition: .when(traits: ["Archive"])),
            ]),

        // The curated, Windows-safe libgit2 module: a custom umbrella over the
        // vendored public headers (Sources/CGitKit/include). Links the compiled
        // libgit2 via its dependency on Clibgit2.
        .target(
            name: "CGitKit",
            dependencies: ["Clibgit2"],
            path: "Sources/CGitKit",
            publicHeadersPath: "include",
            cSettings: defines
        ),

        // libgit2 itself, compiled from the pristine submodule. publicHeadersPath
        // is a header-free dir so no module is generated over its raw include/.
        .target(
            name: "Clibgit2",
            dependencies: ["Clibgit2Patches"],
            path: libgit2,
            exclude: excludes,
            sources: [
                "deps/llhttp", "deps/pcre", "deps/xdiff", "deps/zlib",
                "deps/ntlmclient", "src/libgit2", "src/util",
            ],
            publicHeadersPath: "ci",
            cSettings: coreHeaderPaths + defines,
            linkerSettings: linkerSettings
        ),

        // The two `struct entry` files, compiled through TU-scoped #include
        // shims so the submodule needs no edits.
        .target(
            name: "Clibgit2Patches",
            path: "Sources/Clibgit2Patches",
            exclude: patchExcludes,
            publicHeadersPath: ".",
            cSettings: shimHeaderPaths + defines
        ),

        .testTarget(
            name: "GitKitTests",
            dependencies: [
                "GitKit",
                // Lets the archive tests link Archive when the trait is on; the
                // suite itself is gated `#if Archive`, so with the trait off it
                // compiles to nothing.
                .product(name: "Archive", package: "swift-archive",
                         condition: .when(traits: ["Archive"])),
            ]),

        // What a consumer outside the package sees: `import GitKit` only — no
        // `@testable`, no CGitKit.
        .testTarget(
            name: "GitKitPublicAPITests",
            dependencies: ["GitKit"]),
    ]
)
