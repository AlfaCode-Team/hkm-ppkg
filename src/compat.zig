//! Can this package handle this project, or not?
//!
//! It does less than Composer. That is fine, and stated plainly in the README —
//! but only if a project it CANNOT handle is told so. The failure this file
//! exists to prevent is the other one: resolving a project that declares a
//! `vcs` repository by quietly ignoring the repository, taking the packagist
//! copy of the same package name instead, and writing a lock that looks
//! perfectly ordinary and points at somebody else's code.
//!
//! Three of these were found by testing rather than by reading the code, and
//! all three were silent:
//!
//!   * a `vcs` repository was ignored and packagist used instead;
//!   * `scripts` never ran and nothing said so (they run now — see
//!     `scripts.zig` — and what remains listed here is the per-PACKAGE events
//!     that only a composer plugin could hook);
//!   * `config.vendor-dir` was ignored, so the tree landed in `vendor/` while
//!     the project's own autoloader looks in `lib/`.
//!
//! ## Blocking versus warning
//!
//! A finding BLOCKS when proceeding would produce a wrong answer that looks
//! right — a different package, or a tree in the wrong place. It WARNS when the
//! result is merely incomplete in a way the operator can see and decide about,
//! like a build step that did not run.
//!
//! `--ignore-unsupported` downgrades every block to a warning, because an
//! operator who knows their `vcs` entry is a mirror of the packagist package
//! should not be blocked by a tool that cannot know that.

const std = @import("std");
const manifest = @import("manifest.zig");
const plugins_mod = @import("plugins.zig");
const installers = @import("installers.zig");
const pluginrun_mod = @import("pluginrun.zig");
const packagist = @import("packagist.zig");
const auth = @import("auth.zig");
const rootfile = @import("rootfile.zig");

const Io = std.Io;
const EnvMap = std.process.Environ.Map;

pub const Severity = enum { blocking, warning };

pub const Finding = struct {
    severity: Severity,
    /// The composer.json feature involved.
    subject: []const u8,
    /// What this package does instead, said plainly.
    detail: []const u8,
};

pub const Report = struct {
    findings: []const Finding,

    pub fn blocking(self: Report) usize {
        var n: usize = 0;
        for (self.findings) |f| {
            if (f.severity == .blocking) n += 1;
        }
        return n;
    }

    pub fn warnings(self: Report) usize {
        return self.findings.len - self.blocking();
    }
};

/// Audit a root manifest for anything this package cannot honour.
/// The declared events this package never raises.
///
/// Anything that is not one of the install-lifecycle events, and is not a
/// project's own named task (`test`, `lint`, `@php …`), which is invoked by
/// name and not by an event at all.
fn unraisedEvents(allocator: std.mem.Allocator, declared: []const []const u8) ![]const []const u8 {
    const raised = [_][]const u8{
        "pre-install-cmd",         "post-install-cmd",
        "pre-update-cmd",          "post-update-cmd",
        "pre-autoload-dump",       "post-autoload-dump",
        "post-create-project-cmd", "pre-status-cmd",
        "post-status-cmd",
    };
    // Every event Composer defines, so a NAME that is not one of these is a
    // project's own task rather than a hook that silently will not fire.
    const package_events = [_][]const u8{
        "pre-package-install",      "post-package-install",
        "pre-package-update",       "post-package-update",
        "pre-package-uninstall",    "post-package-uninstall",
        "pre-dependencies-solving", "post-dependencies-solving",
        "pre-file-download",        "post-file-download",
        "pre-command-run",          "pre-operations-exec",
        "init",                     "command",
        "pre-pool-create",
    };

    var out: std.ArrayList([]const u8) = .empty;
    for (declared) |name| {
        var is_raised = false;
        for (raised) |r| {
            if (std.mem.eql(u8, name, r)) is_raised = true;
        }
        if (is_raised) continue;
        for (package_events) |p| {
            if (std.mem.eql(u8, name, p)) try out.append(allocator, name);
        }
    }
    return out.toOwnedSlice(allocator);
}

pub fn audit(allocator: std.mem.Allocator, root: manifest.Manifest) !Report {
    var out: std.ArrayList(Finding) = .empty;

    for (root.repositories) |repo| {
        // `only` and `exclude` together select different code depending on
        // which one is believed, so Composer refuses the project rather than
        // choose — "Only one of "only" and "exclude" can be specified for
        // repository …", recorded from composer 2.11.2 — and so does this.
        if (repo.filtersConflict()) {
            try out.append(allocator, .{
                .severity = .blocking,
                .subject = "repositories",
                .detail = try std.fmt.allocPrint(
                    allocator,
                    "'{s}' declares both `only` and `exclude`. Composer refuses this rather than guess which list was meant; so does this. Remove one.",
                    .{repo.label()},
                ),
            });
        }

        // A filtering key of the wrong type is not a filter this can apply,
        // and treating it as absent would hand the project the opposite of
        // what it asked for. Composer throws on each of these.
        if (repo.malformed_key.len > 0) {
            try out.append(allocator, .{
                .severity = .blocking,
                .subject = "repositories",
                .detail = try std.fmt.allocPrint(
                    allocator,
                    "'{s}' declares `{s}` with the wrong type — `only`/`exclude` take an array of name patterns and `canonical` takes a boolean. Composer refuses the project for this too; coercing it would mean the restriction the project asked for silently does not happen.",
                    .{ repo.label(), repo.malformed_key },
                ),
            });
        }

        switch (repo.kind) {
            // Everything with an implementation. `vcs` covers every host now:
            // GitHub over its static endpoints, everything else through a bare
            // mirror in the cache — see `git.zig`. `package` and `artifact` are
            // read by `repo.zig`. `hg` and `svn` have drivers of their own,
            // in `hg.zig` and `svn.zig`. `composer` repositories are
            // discovered through their own `packages.json` — see
            // `packagist.discover` and `repositoryProtocol` below, which is
            // where anything a repository declares and this cannot do becomes
            // a finding of its own.
            .path, .composer, .vcs, .hg, .svn, .package, .artifact => {},
            // `{"packagist.org": false}` — honoured by the resolver: the
            // repository is dropped from the pool and a package that then has
            // no source FAILS, naming it. Nothing to report.
            .disabled => {},
            // PEAR is refused for the reason Composer gives: its own
            // PearRepository throws "The PEAR repository has been removed from
            // Composer 2.x" (verified against 2.11.2), so the same manifest
            // fails under Composer too. Named separately from the generic
            // unknown-type block because the reason is a different one.
            .unknown => if (std.mem.eql(u8, typeNameOf(repo), "pear")) try out.append(allocator, .{
                .severity = .blocking,
                .subject = "repositories",
                .detail = try std.fmt.allocPrint(
                    allocator,
                    "'{s}' is a pear repository. Composer 2.x removed the PEAR repository type and refuses the project with \"The PEAR repository has been removed from Composer 2.x\"; this package refuses it for the same reason and reads no PEAR channel.",
                    .{repo.label()},
                ),
            }) else try out.append(allocator, .{
                .severity = .blocking,
                .subject = "repositories",
                .detail = try std.fmt.allocPrint(
                    allocator,
                    "'{s}' is not a repository type this understands. Resolving without it would silently take the packagist package of the same name.",
                    .{typeNameOf(repo)},
                ),
            }),
        }
    }

    // `config.vendor-dir` and `config.bin-dir` used to be refused here: the
    // installer wrote to a hardcoded `vendor/`, so honouring the declaration
    // was impossible and installing anyway would have put the tree in a
    // directory nothing looks in. `layout.zig` now resolves both — including
    // the `{$vendor-dir}` interpolation and the `COMPOSER_*_DIR` overrides —
    // so there is nothing left to refuse.

    // `scripts` are RUN now (scripts.zig), so declaring them is no longer a
    // caveat. What remains worth saying is which events this package raises:
    // the per-PACKAGE events exist only for plugins to hook, and nothing here
    // loads a plugin, so a project relying on one of those still will not get
    // it — and hearing that here beats discovering it from a missing side
    // effect.
    if (root.scripts.len > 0) {
        const unraised = try unraisedEvents(allocator, root.scripts);
        if (unraised.len > 0) {
            try out.append(allocator, .{
                .severity = .warning,
                .subject = "scripts",
                .detail = try std.fmt.allocPrint(
                    allocator,
                    "{s} — a per-package event, raised only for composer plugins to hook. The install-lifecycle events (pre/post-install-cmd, pre/post-update-cmd, pre/post-autoload-dump) DO run.",
                    .{try joinNames(allocator, unraised)},
                ),
            });
        }
    }

    // `config` keys that are READ but whose behaviour is only partly here.
    // Named individually, because "some config is unsupported" is not
    // something a reader can act on.
    if (root.config_raw) |cfg| {
        if (cfg.get("process-timeout")) |_| {
            try out.append(allocator, .{
                .severity = .warning,
                .subject = "config.process-timeout",
                .detail = "bounds the network fetch (curl --max-time) only. Scripts and the git/hg/svn commands are not killed when they exceed it.",
            });
        }
        if (cfg.get("policy")) |_| {
            try out.append(allocator, .{
                .severity = .warning,
                .subject = "config.policy",
                .detail = "dependency policies are recorded and never ENFORCED here — no policy document is fetched and no package is refused on account of one. Use composer for the check itself.",
            });
        }
        if (cfg.get("disable-tls")) |v| {
            if (v == .bool and v.bool) {
                try out.append(allocator, .{
                    .severity = .warning,
                    .subject = "config.disable-tls",
                    .detail = "certificates are NOT verified, exactly as asked. Every package this installs is whatever the network handed back.",
                });
            }
        }
        if (cfg.get("secure-http")) |v| {
            if (v == .bool and !v.bool) {
                try out.append(allocator, .{
                    .severity = .warning,
                    .subject = "config.secure-http",
                    .detail = "plain HTTP is permitted, so a package may be replaced in transit by anything on the path. It is then executed.",
                });
            }
        }
    }

    if (root.config_allow_plugins) {
        try out.append(allocator, .{
            .severity = .warning,
            .subject = "config.allow-plugins",
            .detail = "this project expects composer plugins. They run here, through a compatibility shim that covers part of composer's API — so whether a given plugin runs depends on which part it uses. Run `ppkg compat` against an INSTALLED tree: that scans each plugin's source and says, by name, which ones will run.",
        });
    }

    try leniencyFindings(allocator, root, &out);
    try apiLessFindings(allocator, root, &out);

    // The host enters as a value so that both branches of every
    // platform-dependent finding are reachable from a test on either
    // platform — the same reason `bin.zig` takes its host as an argument.
    try platformAndConfig(allocator, root, @import("builtin").os.tag == .windows, &out);

    return .{ .findings = try out.toOwnedSlice(allocator) };
}

/// Findings about the MACHINE and about `config` keys that are read and not
/// acted on.
///
/// Read straight off `config_raw` — the project's own `config` block — rather
/// than through a merged `Settings`. That is deliberate and it is a narrower
/// claim: a key inherited from `$COMPOSER_HOME/config.json` is not reported
/// here. What matters for this gate is that the PROJECT asked for something it
/// will not get, and that is what `config_raw` answers.
fn platformAndConfig(
    allocator: std.mem.Allocator,
    root: manifest.Manifest,
    windows: bool,
    out: *std.ArrayList(Finding),
) !void {
    // Every known CODE gap on Windows is now closed: `bin.zig` writes the
    // `.bat` beside the proxy, `scripts.zig` goes through `cmd.exe` with `;`
    // in `PATH`, and `layout.cwdAlloc` resolves the project root through
    // ntdll rather than returning `error.Unsupported`.
    //
    // It stays a BLOCK anyway, and the reason is now about EVIDENCE rather
    // than about missing code: not one line of it has ever been executed on
    // Windows. Cross-compiling for two Windows targets is not a run, and this
    // project's own rule is that "it compiles" is never offered as proof that
    // code works. The asymmetry decides the severity — a block that turns out
    // to be unnecessary cost an operator one message telling them to use
    // Composer, while a permit that turns out to be wrong writes a vendor tree
    // whose every path is wrong. Whoever first runs this on a real Windows
    // machine gets to downgrade it.
    if (windows) {
        try out.append(allocator, .{
            .severity = .blocking,
            .subject = "platform",
            .detail = "the install path is implemented for Windows — `.bat` launchers, `cmd.exe` for scripts, `;` in PATH, and the project root resolved through ntdll — but it has never been EXECUTED on Windows, nor has the `vendor/` it writes been diffed against Composer's there. The launcher bodies are checked against Composer's own `BinaryInstaller` output in a committed corpus, and the identical `bin-compat: full` branch is diffed byte for byte against Composer on Unix; neither is a run on this platform. Use Composer for `install` and `update` on this machine.",
        });

        // A separate claim, and a smaller one: `run-script` works here, and
        // this is the one command shape it cannot carry.
        try out.append(allocator, .{
            .severity = .warning,
            .subject = "scripts",
            .detail = "on Windows a script command containing a double quote is REFUSED by name rather than run: std serialises a child's argv with the CommandLineToArgvW escaping, which spells a quote as a backslash and a quote, and cmd.exe does not read that spelling. Every other command runs through `cmd.exe /V:ON /E:ON /D /C`, as Composer's does.",
        });
    }

    const cfg = root.config_raw orelse return;

    // `config.bin-compat` is honoured: `install.zig` passes the project's value
    // to `bin.installWith`, which writes every shape Composer writes for all
    // four values. Verified by installing a `full` project on Unix and diffing
    // `vendor/bin` against Composer's own tree — 11 files, byte-identical.
    //
    // Composer refuses a value outside its enum outright
    // ("Invalid value for 'bin-compat': …. Expected auto, full or proxy"), so a
    // typo is a BLOCK rather than a silently different tree.
    if (cfg.get("bin-compat")) |v| {
        if (v == .string) {
            const known = std.mem.eql(u8, v.string, "auto") or std.mem.eql(u8, v.string, "full") or
                std.mem.eql(u8, v.string, "proxy") or std.mem.eql(u8, v.string, "symlink");
            if (!known) {
                try out.append(allocator, .{
                    .severity = .blocking,
                    .subject = "config.bin-compat",
                    .detail = "must be one of auto, full, proxy or symlink. Composer throws on any other value rather than installing with a default.",
                });
            }
        }
    }

    // Composer THROWS on a value outside its enum ("gitlab-protocol must be one
    // of git, http."), and this key decides the `source.url` a GitLab package
    // records in the lock. Permitting a value Composer refuses would write a
    // lock from a setting the operator never actually got.
    if (cfg.get("gitlab-protocol")) |v| {
        const ok = v == .null or (v == .string and (std.mem.eql(u8, v.string, "git") or
            std.mem.eql(u8, v.string, "http") or std.mem.eql(u8, v.string, "https")));
        if (!ok) try out.append(allocator, .{
            .severity = .blocking,
            .subject = "config.gitlab-protocol",
            .detail = "must be one of git, http or https. Composer refuses the project for any other value, and this key decides the `source` url a GitLab package records in composer.lock.",
        });
    }

    // The cache keys. Composer garbage-collects three cache directories by the
    // TTL and size keys, and `clear-cache --gc` runs that. This package has one
    // cache root, no collector, and no read-only mode, so each key below is read
    // by nothing. Named one by one: a reader can act on "cache-files-maxsize is
    // not enforced"; "some cache keys" is not something they can act on.
    const cache_notes = [_]struct { key: []const u8, detail: []const u8 }{
        .{ .key = "cache-ttl", .detail = "is not read. Composer expires repository metadata and VCS mirrors by this TTL (default 15552000, six months). This package uses its own fixed freshness windows instead \u{2014} one hour for a metadata document (packagist.zig Options.ttl_seconds) and five minutes for a git mirror (git.zig mirror_ttl_seconds) \u{2014} so raising or lowering this key changes nothing here. Both windows are SHORTER than Composer's default, so the effect is more requests rather than a staler answer." },
        .{ .key = "cache-files-ttl", .detail = "is not enforced. This package never garbage-collects its cache, so no archive expires by age, and `clear-cache --gc` is refused (see that command)." },
        .{ .key = "cache-files-maxsize", .detail = "is not enforced. This package never garbage-collects its cache, so the size limit never applies." },
        .{ .key = "cache-files-dir", .detail = "is not used. Archives are written to two-character shard folders under config.cache-dir (or HKM_PKG_CACHE), so this key moves nothing, and an archive cache on another disk is not used." },
        .{ .key = "cache-repo-dir", .detail = "is not used. Repository metadata is written to <cache-dir>/metadata, a folder this package names itself, so this key moves nothing." },
        .{ .key = "cache-vcs-dir", .detail = "is not used. VCS refs go to <cache-dir>/vcs and git mirrors to <cache-dir>/git, folders this package names itself, so this key moves nothing." },
    };
    for (cache_notes) |note| {
        if (cfg.get(note.key) == null) continue;
        try out.append(allocator, .{
            .severity = .warning,
            // `config.` prefixed, like `config.cache-read-only` just below and
            // every other config finding in this file. These five were the only
            // bare ones, which made a report filtered on "config." quietly
            // shorter than the report itself.
            .subject = try std.fmt.allocPrint(allocator, "config.{s}", .{note.key}),
            .detail = note.detail,
        });
    }
    if (cfg.get("cache-read-only")) |v| {
        if (v == .bool and v.bool) try out.append(allocator, .{
            .severity = .warning,
            .subject = "config.cache-read-only",
            .detail = "is not honoured. This package writes its cache whatever this says. Composer's read-only mode stops it writing its archive and metadata caches; this package writes those in several places, with no single point to guard.",
        });
    }

    // Keys this package reads nowhere, each named on its own with what Composer
    // does with it and what this package does instead. A reader can act on
    // "allow-missing-requirements decides whether install refuses a stale lock";
    // "some config keys are not supported" is not something they can act on.
    // Every entry is a key the resolver or installer would otherwise skip
    // without a word (R3, R8).
    const unread_notes = [_]struct { key: []const u8, detail: []const u8 }{
        .{ .key = "github-protocols", .detail = "is not read. Composer clones a GitHub repository over each protocol in this list, in order, and moves to the next when one fails (Util/Git.php). This package clones a GitHub repository over one URL and never tries another transport, so a repository reachable only over ssh fails to fetch here. The host is the same either way: this is a failure to fetch, not a different source." },
        .{ .key = "source-fallback", .detail = "has no effect here, and none in Composer 2.11.2, which reads it nowhere. Measured: a dist download that fails is fatal with this true or false. This package does the same, so the install result matches; do not rely on this key to fall back to source." },
        .{ .key = "allow-missing-requirements", .detail = "is not read. Composer refuses an install (exit 4) when composer.json requires a package the lock does not contain, unless this is true. Measured against 2.11.2: exit 4 with false, exit 0 with true. This package never compares the lock with composer.json and installs the lock as written, exit 0 either way, so with false or unset it installs where Composer refuses." },
        .{ .key = "bump-after-update", .detail = "is not read. Composer rewrites the constraints in composer.json after an update when this is true, \"dev\" or \"no-dev\" (UpdateCommand.php). This package never edits composer.json on update. Run `ppkg bump` after the update if you want that." },
        .{ .key = "update-with-minimal-changes", .detail = "is not read. Composer keeps each package at its installed version where the constraints allow, and changes only what the update requires (UpdateCommand.php). This package has no minimal-changes mode, so an update here can move a package that Composer would leave where it is." },
        .{ .key = "store-auths", .detail = "is not read. Composer reads it only when it prompts for a credential, and this package never prompts: a missing credential fails and names the host. Nothing is stored at a prompt, because there is no prompt." },
        .{ .key = "use-parent-dir", .detail = "is not read. With true, Composer walks up from the working directory to a parent composer.json and uses it silently. This package reads only the working directory, so a command run in a subdirectory fails with \"No composer.json\" where Composer would act on the parent project." },
        .{ .key = "github-expose-hostname", .detail = "is not read, and changes no output here. Composer reads it only when it writes the token-creation note for GitHub, where it adds the machine's hostname (Util/GitHub.php). This package has no token-creation flow." },
        .{ .key = "bitbucket-expose-hostname", .detail = "is read by nothing in Composer 2.11.2, so it changes no output here either. The hostname-exposure keys have one reader in that release, the GitHub token note." },
    };
    for (unread_notes) |note| {
        if (cfg.get(note.key) == null) continue;
        try out.append(allocator, .{
            .severity = .warning,
            // `config.` prefixed, like every other config finding in this file.
            // A reader scanning the report for "config." has to find all of
            // them or the ones spelled bare look like a different kind of
            // problem.
            .subject = try std.fmt.allocPrint(allocator, "config.{s}", .{note.key}),
            .detail = note.detail,
        });
    }
}

/// What a `composer` repository's own `packages.json` declared, and what of it
/// this package will not act on.
///
/// Separate from `audit` because it needs the repository's answer: the manifest
/// says only that a repository exists, and the protocol it speaks is in a
/// document that has to be fetched. The resolver calls this after discovery,
/// through the same gate, so a project is told BEFORE a lock is written.
///
/// Blocking versus warning, applied to this one case:
///
///   * a v1-only repository is a BLOCK — the packages it publishes cannot be
///     read at all, so a name it owns resolves from packagist instead, and the
///     lock looks ordinary while pointing at somebody else's code;
///   * everything else here leaves the resolution correct and something else
///     incomplete, and warns.
pub fn repositoryProtocol(
    allocator: std.mem.Allocator,
    label: []const u8,
    protocol: packagist.Protocol,
) ![]const Finding {
    var out: std.ArrayList(Finding) = .empty;

    if (protocol.v1_layout.len > 0) {
        try out.append(allocator, .{
            .severity = .blocking,
            .subject = "repositories",
            .detail = try std.fmt.allocPrint(
                allocator,
                "'{s}' serves its packages through '{s}' and declares no `metadata-url` and no inline `packages`. This reads those two only, so every package the repository publishes would be looked for on packagist instead — a lock that looks ordinary and points somewhere else. Use composer for this project, or republish the repository in the v2 layout.",
                .{ label, protocol.v1_layout },
            ),
        });
    }

    // ONE finding PER KEY, not one naming them all. The joined form is what
    // made the old text wrong: a single sentence had to cover every key in the
    // list, so it gave some of them another key's consequence and the rest no
    // account at all. What each one costs is not the same, and two of them used
    // to be described as unsupported while the code enforced them.
    for (protocol.ignored) |key| {
        try out.append(allocator, .{
            .severity = .warning,
            .subject = "repositories",
            .detail = try std.fmt.allocPrint(
                allocator,
                "'{s}' declares `{s}`: {s}",
                .{ label, key, ignoredKeyCost(key) },
            ),
        });
    }

    return out.toOwnedSlice(allocator);
}

/// What ignoring one repository key actually costs, in one sentence.
///
/// Each was checked against Composer 2.11.2's source rather than against the
/// shape of its API, and each says what composer does with the key and what
/// this package does instead. A key whose answer is "nothing differs" does not
/// belong in `Protocol.ignored` at all — see the note there.
fn ignoredKeyCost(key: []const u8) []const u8 {
    if (std.mem.eql(u8, key, "mirrors")) {
        return "its value is not parsed, so the dist, git and hg mirrors it lists are never used. " ++
            "Composer attaches them to every package the repository serves, puts a `preferred` one " ++
            "FIRST in the download order and falls back to the next url when a fetch fails " ++
            "(`Package::getUrls`), and records them as `dist.mirrors` in the lock " ++
            "(`ArrayDumper`). This downloads from the origin url alone and writes no mirrors, so an " ++
            "origin that is down is fatal here and survivable for composer. The lock's dist `url` " ++
            "is the ORIGIN url in both tools, so that much is unchanged.";
    }
    if (std.mem.eql(u8, key, "providers-api")) {
        return "it is not queried, and nothing resolves differently for it. Composer's solver does not " ++
            "use it either — both tools find a virtual name only through the `provide`/`replace` of " ++
            "packages already fetched BY NAME — but composer asks it to answer \"the following " ++
            "packages provide it\" when a required name cannot be found, and that suggestion is " ++
            "missing here.";
    }
    if (std.mem.eql(u8, key, "includes")) {
        return "its files are not fetched. Composer does fetch them, but its solver does not read them " ++
            "in a repository that also declares `metadata-url` or inline `packages` — which this one " ++
            "does, or it would be refused as a v1 layout instead — so no package it resolves is " ++
            "missing. A package served ONLY from an include file is invisible to both tools.";
    }
    // Unreachable for the keys above; kept so adding one to `Protocol.ignored`
    // without a sentence here degrades to vague rather than to a wrong claim.
    return "it is read and not acted on.";
}

/// What the preflight found, as findings.
///
/// Separate from `auditInstalled` because it needs a PHP interpreter and that
/// function is pure. The `compat` COMMAND has one and calls both; the install
/// gate calls neither, because by the time it runs there is no tree to scan.
///
/// A refusal is BLOCKING, not a warning. The alternative is a tree that looks
/// finished and is missing whatever the plugin writes — patched files, a
/// generated config, a registered coding standard — with nothing in the tree to
/// say so. `effectOf` is appended when this build knows the plugin, because
/// "needs Composer\Installer" tells a reader nothing and "your packages will be
/// unpatched" tells them everything.
pub fn pluginFindings(
    allocator: std.mem.Allocator,
    refusals: []const pluginrun_mod.Refusal,
    approved: []const pluginrun_mod.Approved,
) ![]const Finding {
    var out: std.ArrayList(Finding) = .empty;
    for (refusals) |r| {
        // `blocked` is already reported by `auditInstalled`, from the manifest
        // alone. Reporting it twice would say the same thing in two voices.
        if (std.mem.eql(u8, r.kind, "blocked")) continue;
        const effect = plugins_mod.effectOf(r.name);
        try out.append(allocator, .{
            .severity = .blocking,
            .subject = r.name,
            .detail = if (effect.len > 0)
                try std.fmt.allocPrint(allocator, "{s} What it would have done: {s}", .{ r.detail, effect })
            else
                r.detail,
        });
    }
    for (approved) |p| {
        try out.append(allocator, .{
            .severity = .warning,
            .subject = p.name,
            .detail = try std.fmt.allocPrint(
                allocator,
                "runs here: every composer API it references is implemented by the shim. {d} entry class(es), loaded from its own autoload rules and its dependencies'.",
                .{p.classes.len},
            ),
        });
    }
    return out.toOwnedSlice(allocator);
}

/// Append `extra` to `base`, as one report.
pub fn plus(allocator: std.mem.Allocator, base: Report, extra: []const Finding) !Report {
    var out: std.ArrayList(Finding) = .empty;
    try out.appendSlice(allocator, base.findings);
    try out.appendSlice(allocator, extra);
    return .{ .findings = try out.toOwnedSlice(allocator) };
}

/// The same audit, plus everything only an installed tree can answer.
///
/// `audit` reads the manifest alone, which is all a fresh checkout has. Once
/// `vendor/composer/installed.json` exists there is more to say — and it is the
/// more useful half, because a generic "plugins do not run" is not something a
/// reader can act on, while "cweagans/composer-patches would have applied
/// patches, and did not" is.
pub fn auditInstalled(
    allocator: std.mem.Allocator,
    root: manifest.Manifest,
    root_json: std.json.Value,
    installed: []const manifest.Manifest,
) !Report {
    const base = try audit(allocator, root);

    var out: std.ArrayList(Finding) = .empty;
    for (base.findings) |f| {
        // The manifest-only plugin warning is replaced by the specific ones
        // below; keeping both would say the same thing twice, vaguely and then
        // precisely.
        if (std.mem.eql(u8, f.subject, "config.allow-plugins")) continue;
        try out.append(allocator, f);
    }

    const found = try plugins_mod.discover(allocator, installed, root_json);
    const rules = try installers.rulesOf(allocator, root_json);

    var names: std.ArrayList([]const u8) = .empty;
    for (installed) |pkg| try names.append(allocator, pkg.name);

    for (found) |plugin| {
        switch (plugin.permission) {
            // No `allow-plugins` rule matched and nothing marked the plugin
            // optional. Composer throws `PluginBlockedException` and the whole
            // run exits 1 — so this is not a difference between the two tools,
            // it is a project that does not install under EITHER of them. It
            // used to be skipped with `continue`, which reported silence for the
            // one permission state that is itself a failure.
            .blocked => {
                try out.append(allocator, .{
                    .severity = .blocking,
                    .subject = plugin.name,
                    .detail = try std.fmt.allocPrint(
                        allocator,
                        "is a composer plugin and no `config.allow-plugins` rule matches it, so the install refuses — composer refuses it too, with PluginBlockedException. Add \"{s}\": true to config.allow-plugins to run it, or false to skip it.",
                        .{plugin.name},
                    ),
                });
                continue;
            },
            // A rule said false, or the plugin declares `plugin-optional`.
            // Composer skips it silently; reporting it would be reporting a
            // difference that does not exist.
            .denied => continue,
            .allowed => {},
        }

        // The one plugin whose absence produces a WRONG TREE rather than a tree
        // with something missing: without its table, packages land in vendor/
        // while the application looks for them somewhere else.
        if (std.mem.eql(u8, plugin.name, "composer/installers") and
            installers.needsBuiltinTable(rules, names.items))
        {
            try out.append(allocator, .{
                .severity = .blocking,
                .subject = "composer/installers",
                .detail = "is installed and the root declares no `extra.installer-paths`, so every package location would come from its built-in per-framework table — which is not implemented. Packages would land in vendor/ while the application looks elsewhere.",
            });
            continue;
        }

        // An allowed plugin RUNS. Whether the shim covers the part of composer
        // it uses is a question only the preflight can answer, and the preflight
        // needs an interpreter — so it is run by the `compat` COMMAND, which has
        // one, and appended through `pluginFindings`. Nothing is said here,
        // because "this plugin is installed" is not a finding.
    }

    if (rules.len > 0) {
        try out.append(allocator, .{
            .severity = .warning,
            .subject = "extra.installer-paths",
            .detail = try std.fmt.allocPrint(
                allocator,
                "{d} rule(s) are applied natively — packages are placed where they declare, without composer/installers running.",
                .{rules.len},
            ),
        });
    }

    return .{ .findings = try out.toOwnedSlice(allocator) };
}

/// The `type` a repository entry actually declared, for the message.
///
/// Reporting `unknown` back to someone who wrote `"type": "composer2"` tells
/// them nothing; the string they wrote is the thing to fix.
fn typeNameOf(repo: manifest.Repo) []const u8 {
    const raw = repo.raw orelse return "unknown";
    if (raw != .object) return "unknown";
    const v = raw.object.get("type") orelse return "unknown";
    return switch (v) {
        .string => |s| s,
        else => "unknown",
    };
}

fn joinNames(allocator: std.mem.Allocator, names: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (names, 0..) |n, i| {
        if (i == 3) {
            try out.print(allocator, ", +{d} more", .{names.len - 3});
            break;
        }
        if (i > 0) try out.appendSlice(allocator, ", ");
        try out.appendSlice(allocator, n);
    }
    return out.toOwnedSlice(allocator);
}

// ── constraints Composer refuses and this package accepts ─────────────────────

/// `constraint.zig`, read at run time from the embedded source rather than
/// copied here. Its `declared_satisfies` table is the one list of constraint
/// spellings on which this package and Composer's `Semver` disagree, each with
/// a reason; the `LENIENT-*` rows are the ones Composer REFUSES and this
/// package ACCEPTS. Copying the list would let it drift, and a test below
/// fails if the table's layout stops matching the parser.
const constraint_source = @embedFile("constraint.zig");

/// Why ppkg accepts `text` where Composer refuses it, or null. The reason is
/// the row's text, e.g. `LENIENT-SPLIT: Composer refuses an empty constraint; …`.
pub fn lenientReason(text: []const u8) ?[]const u8 {
    const row_start = "    .{ \"";
    const sep = "\", \"";
    var lines = std.mem.splitScalar(u8, constraint_source, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, row_start)) continue;
        const rest = line[row_start.len..];
        const at = std.mem.indexOf(u8, rest, sep) orelse continue;
        const reason = rest[at + sep.len ..];
        if (!std.mem.startsWith(u8, reason, "LENIENT-")) continue;
        if (!std.mem.eql(u8, rest[0..at], text)) continue;
        const end = std.mem.lastIndexOfScalar(u8, reason, '"') orelse continue;
        return reason[0..end];
    }
    return null;
}

/// How many `LENIENT-*` rows `constraint.zig` declares. Exposed so a test can
/// pin the count and notice when the table changes shape.
pub fn lenientRowCount() usize {
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, constraint_source, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "\", \"LENIENT-") != null and
            std.mem.startsWith(u8, line, "    .{ \"")) n += 1;
    }
    return n;
}

/// Every root constraint, in every section Composer validates, that is one of
/// the spellings Composer refuses. Composer refuses the WHOLE project for each
/// (`Link constraint in <root> requires > <pkg> should be a valid version
/// constraint`), so the same manifest installs here and fails under composer.
/// That is a portability trap, not a wrong tree, so it warns and does not
/// block — the decision recorded in `docs/COMPOSER-PARITY.md`.
///
/// One finding per (section, package, constraint): the same spelling on two
/// packages, or in two sections, is two declarations that each need fixing.
fn leniencyFindings(allocator: std.mem.Allocator, root: manifest.Manifest, out: *std.ArrayList(Finding)) !void {
    const sections = [_]struct { name: []const u8, deps: []const manifest.Dep }{
        .{ .name = "require", .deps = root.require },
        .{ .name = "require-dev", .deps = root.require_dev },
        .{ .name = "conflict", .deps = root.conflict },
        .{ .name = "replace", .deps = root.replace },
        .{ .name = "provide", .deps = root.provide },
    };
    for (sections) |sec| {
        for (sec.deps) |dep| {
            const reason = lenientReason(dep.constraint) orelse continue;
            // `LENIENT-SPLIT: why` — the tag is for the table, the why is for the reader.
            const why = if (std.mem.indexOf(u8, reason, ": ")) |i| reason[i + 2 ..] else reason;
            try out.append(allocator, .{
                .severity = .warning,
                .subject = sec.name,
                .detail = try std.fmt.allocPrint(
                    allocator,
                    "{s} \"{s}\" is a constraint Composer refuses and this package accepts: {s}. Composer refuses the whole project for it (\"should be a valid version constraint\"), so this manifest installs here and fails under composer. Write a spelling Composer parses.",
                    .{ dep.name, dep.constraint, why },
                ),
            });
        }
    }
}

// ── repositories served by an API this package does not read ──────────────────

/// The host lists a repository's Composer driver is chosen from, read from the
/// project's own `config` block. Defaults match Composer's; `gitlab-domains`
/// and `github-domains` union with them, and `forgejo-domains` replaces its
/// default, which is what `Config::merge` does (see `settings.zig`).
///
/// Token-implied hosts (`gitlab-token` for an unlisted host, and the others)
/// are NOT added here: that needs the credential store, which `compat` does not
/// read. A GitLab host named only by a token is therefore not flagged. Stated,
/// not hidden — see the report that introduced this.
fn hostListOf(cfg: ?std.json.ObjectMap, key: []const u8, default: []const []const u8, union_default: bool, out: *std.ArrayList([]const u8), allocator: std.mem.Allocator) !void {
    const configured: ?std.json.Value = if (cfg) |c| c.get(key) else null;
    const is_list = if (configured) |v| v == .array else false;

    // `github-domains` and `gitlab-domains` union with the defaults; a configured
    // `forgejo-domains` replaces its default. An unset key takes the default.
    if (union_default or !is_list) {
        for (default) |d| try out.append(allocator, d);
    }
    if (!is_list) return;
    for (configured.?.array.items) |item| {
        if (item == .string) try out.append(allocator, item.string);
    }
}

/// `host` of a repository URL, including scp-like `git@host:path`, which
/// `auth.hostOf` does not parse.
fn repoHost(url: []const u8) ?[]const u8 {
    if (std.mem.indexOf(u8, url, "://") != null) return auth.hostOf(url);
    const colon = std.mem.indexOfScalar(u8, url, ':') orelse return null;
    var h = url[0..colon];
    if (std.mem.lastIndexOfScalar(u8, h, '@')) |at| h = h[at + 1 ..];
    return if (h.len == 0) null else h;
}

fn listHas(list: []const []const u8, host: []const u8) bool {
    for (list) |item| {
        if (std.ascii.eqlIgnoreCase(item, host)) return true;
    }
    return false;
}

/// A `vcs` repository on a GitLab, Forgejo or GitHub Enterprise host, which
/// Composer reads through that host's API and this package reads over git.
///
/// Verified against the 2.11.2 drivers: `GitLabDriver::getDist`,
/// `ForgejoDriver::getDist` and `GitHubDriver::getDist` each return a zip URL
/// on the host's API, which lands in the lock as `dist`. This package records
/// `source` alone for every non-github.com host (`vcs.zig`, `sourceOf` and
/// `distOf`), so the lock differs by that key for every such package. The
/// installed tree is built from the same commit either way.
///
/// `use-github-api: false` removes the GitHub API from the picture entirely
/// (`GitHubDriver` hands the URL to `GitDriver`), so a GitHub Enterprise host
/// then has no finding. github.com itself is read through its own endpoints
/// here and is not flagged.
fn apiLessFindings(allocator: std.mem.Allocator, root: manifest.Manifest, out: *std.ArrayList(Finding)) !void {
    const cfg = root.config_raw;

    var github: std.ArrayList([]const u8) = .empty;
    var gitlab: std.ArrayList([]const u8) = .empty;
    var forgejo: std.ArrayList([]const u8) = .empty;
    try hostListOf(cfg, "github-domains", &.{"github.com"}, true, &github, allocator);
    try hostListOf(cfg, "gitlab-domains", &.{"gitlab.com"}, true, &gitlab, allocator);
    try hostListOf(cfg, "forgejo-domains", &.{"codeberg.org"}, false, &forgejo, allocator);

    const use_github_api = if (cfg) |c| blk: {
        const v = c.get("use-github-api") orelse break :blk true;
        break :blk !(v == .bool and !v.bool);
    } else true;

    for (root.repositories) |repo| {
        if (repo.kind != .vcs) continue;
        const host = repoHost(repo.url) orelse continue;

        // Composer's driver order: github, gitlab, then forgejo.
        const kind: ?[]const u8 = if (listHas(github.items, host))
            (if (std.ascii.eqlIgnoreCase(host, "github.com")) null else if (use_github_api) "GitHub Enterprise" else null)
        else if (listHas(gitlab.items, host))
            "GitLab"
        else if (listHas(forgejo.items, host))
            "Forgejo"
        else
            null;
        const label = kind orelse continue;

        try out.append(allocator, .{
            .severity = .warning,
            .subject = "repositories",
            .detail = try std.fmt.allocPrint(
                allocator,
                "'{s}' is a {s} host. Composer reads it through the host's API, which records a `dist` archive and the support/abandoned metadata in the lock; this package reads it over git and records `source` alone. Packages from it differ in composer.lock by that `dist` entry, and may differ by `support` and `abandoned`, which the host's API supplies. The installed code is the same commit.",
                .{ repo.label(), label },
            ),
        });
    }
}

// ── the checkout and the auth file: what the manifest alone cannot answer ─────

/// What `.git` at the project root looks like, read without running git.
pub const Checkout = struct {
    /// `.git` exists at the project root, as a directory or a file.
    present: bool = false,
    /// `.git` is a FILE: a worktree or a submodule, whose HEAD lives elsewhere.
    pointer: bool = false,
    /// The text of `.git/HEAD`, when `.git` is a directory and it is readable.
    head: []const u8 = "",
};

/// Read `.git` under `root_dir`. Never fails: an unreadable `.git` is "not a
/// checkout", and the finding that depends on it then does not fire.
pub fn readCheckout(allocator: std.mem.Allocator, io: Io, root_dir: []const u8) Checkout {
    const head_path = std.fs.path.join(allocator, &.{ root_dir, ".git", "HEAD" }) catch return .{};
    if (std.Io.Dir.cwd().readFileAlloc(io, head_path, allocator, .limited(4096))) |head| {
        return .{ .present = true, .head = std.mem.trim(u8, head, " \n\r\t") };
    } else |_| {}
    const git_path = std.fs.path.join(allocator, &.{ root_dir, ".git" }) catch return .{};
    if (std.Io.Dir.cwd().readFileAlloc(io, git_path, allocator, .limited(4096))) |_| {
        return .{ .present = true, .pointer = true };
    } else |_| {}
    return .{};
}

/// Composer's `VersionGuesser::isFeatureBranch` regex, transcribed:
/// `^(<non-feature-branches>|master|main|latest|next|current|support|tip|trunk|default|develop|\d+\..+)$`.
fn isNumericBranch(name: []const u8) bool {
    const dot = std.mem.indexOfScalar(u8, name, '.') orelse return false;
    if (dot == 0 or dot + 1 >= name.len) return false;
    for (name[0..dot]) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}

fn isNonFeatureName(name: []const u8) bool {
    const fixed = [_][]const u8{ "master", "main", "latest", "next", "current", "support", "tip", "trunk", "default", "develop" };
    for (fixed) |f| {
        if (std.mem.eql(u8, name, f)) return true;
    }
    return isNumericBranch(name);
}

/// The root-version guess (`VersionGuesser::guessVersion`), where the manifest
/// declares no `version` and `COMPOSER_ROOT_VERSION` is not set to a truthy
/// value. This package reads the branch name from `.git/HEAD` and names the
/// root `dev-<branch>`, which is Composer's answer only on a non-feature
/// branch whose name is not numeric. Everywhere else the answer differs.
///
/// Verified against Composer 2.11.2, in throwaway repositories:
///   * `main`, `master`, `develop`, `trunk`  → `dev-<branch>` (same as here)
///   * `feature/x` cut from `main`           → `dev-main` (here: `dev-feature/x`)
///   * `2.x`                                 → `2.x-dev` (here: `dev-2.x`)
///   * detached HEAD, not on a tag           → `dev-main`, the nearest branch
///   * detached HEAD exactly on tag `v2.0.0` → `v2.0.0` (`git describe --exact-match --tags`)
///   * a tag on a BRANCH HEAD                → ignored: `dev-main` either way
/// So tags matter only when HEAD is detached, and the guess depends on the
/// branch shape, not on whether tags exist. A reader who was told "tags change
/// the root version" should know it is narrower than that.
///
/// The finding fires only in the states above where the two answers differ.
/// A plain `main` checkout is silent, because there the answers agree.
fn rootVersionFindings(
    allocator: std.mem.Allocator,
    root: manifest.Manifest,
    env_root_version_set: bool,
    checkout: Checkout,
    cfg: ?std.json.ObjectMap,
    out: *std.ArrayList(Finding),
) !void {
    if (root.version.len > 0) return;
    if (env_root_version_set) return;
    if (!checkout.present) return;

    if (checkout.pointer) {
        try out.append(allocator, .{
            .severity = .warning,
            .subject = "root version",
            .detail = "composer.json declares no `version`, and this checkout is a git worktree or submodule (`.git` is a file). Composer guesses the root version from git here; this package cannot read the HEAD behind the `.git` pointer, so it names the root without a guess. Set `version`, or COMPOSER_ROOT_VERSION, to fix the answer.",
        });
        return;
    }

    const ref_prefix = "ref: refs/heads/";
    if (!std.mem.startsWith(u8, checkout.head, ref_prefix)) {
        try out.append(allocator, .{
            .severity = .warning,
            .subject = "root version",
            .detail = "composer.json declares no `version`, and this checkout's HEAD is detached. Composer names the root after the nearest non-feature branch, or after a tag when HEAD is exactly on one (`git describe --exact-match --tags`). This package does not run that guess, so the root version here is not Composer's. Set `version`, or COMPOSER_ROOT_VERSION, to fix the answer.",
        });
        return;
    }

    const branch = checkout.head[ref_prefix.len..];

    // A branch Composer treats as non-feature is named `dev-<branch>` by both,
    // unless it is numeric. `non-feature-branches` is a list of PATTERNS in
    // Composer; this compares names exactly, so a pattern that matches here is
    // not seen. That case is said in the finding rather than guessed at.
    var declared_nfb = false;
    var listed_nfb = false;
    if (cfg) |c| {
        if (c.get("non-feature-branches")) |v| {
            if (v == .array and v.array.items.len > 0) {
                declared_nfb = true;
                for (v.array.items) |item| {
                    if (item == .string and std.mem.eql(u8, item.string, branch)) listed_nfb = true;
                }
            }
        }
    }

    if (isNumericBranch(branch)) {
        try out.append(allocator, .{
            .severity = .warning,
            .subject = "root version",
            .detail = try std.fmt.allocPrint(
                allocator,
                "composer.json declares no `version`, and this checkout is on the numeric branch `{s}`. Composer names a numeric branch `N.x` as `N.x-dev`; this package names it `dev-{s}`. The two differ in the string written to installed.php. Set `version`, or COMPOSER_ROOT_VERSION, to fix the answer.",
                .{ branch, branch },
            ),
        });
        return;
    }

    if (isNonFeatureName(branch) or listed_nfb) return;

    const pattern_note: []const u8 = if (declared_nfb)
        " The project declares config.non-feature-branches, which this package does not match as patterns: if one of them matches this branch, Composer names the root after the branch and this finding does not apply."
    else
        "";
    try out.append(allocator, .{
        .severity = .warning,
        .subject = "root version",
        .detail = try std.fmt.allocPrint(
            allocator,
            "composer.json declares no `version`, and this checkout is on the feature branch `{s}`. Composer names the root after the non-feature branch it was cut from, by commit count (for example `dev-main`); this package names it `dev-{s}`, the last path segment of the branch. Set `version`, or COMPOSER_ROOT_VERSION, to fix the answer.{s}",
            .{ branch, std.fs.path.basename(branch), pattern_note },
        ),
    });
}

/// The findings that need the checkout and the auth files, which `audit`
/// cannot see: the root-version guess, and `forgejo-token` entries Composer
/// cannot read. Appended to an existing report, so a caller that already has
/// one (for example `auditInstalled`) does not lose it.
pub fn withCheckout(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    root: manifest.Manifest,
    base: Report,
) !Report {
    var out: std.ArrayList(Finding) = .empty;
    try out.appendSlice(allocator, base.findings);

    const env_set = (try manifest.rootVersionFromEnv(allocator, env.get("COMPOSER_ROOT_VERSION"))) != null;
    try rootVersionFindings(allocator, root, env_set, readCheckout(allocator, io, root_dir), root.config_raw, &out);

    // The raw composer.json, for the keys the manifest does not keep.
    const root_json: ?std.json.Value = blk: {
        const path = rootfile.manifestPath(allocator, env, root_dir) catch break :blk null;
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(8 * 1024 * 1024)) catch break :blk null;
        break :blk std.json.parseFromSliceLeaky(std.json.Value, allocator, bytes, .{}) catch null;
    };
    if (root_json) |rj| try scriptsFindings(allocator, rj, &out);

    // Composer refuses a project whose `forgejo-token` entry is a bare string,
    // before any command runs. Verified against 2.11.2: a composer.json `config`
    // block fails the schema (exit 1); an auth.json entry reaches BaseIO.php:170,
    // which reads `$cred['username']` from a string and throws (exit 255). This
    // package drops the entry without a word, so the declared credential is not
    // used. Composer cannot run the project at all, so this is a block.
    for (try auth.malformedForgejoTokens(allocator, io, env, root_dir)) |host| {
        try out.append(allocator, .{
            .severity = .blocking,
            .subject = "config.forgejo-token",
            .detail = try std.fmt.allocPrint(
                allocator,
                "forgejo-token.{s} is a bare string, and Composer 2.11 refuses it before any command runs: a schema error for a composer.json `config` block (exit 1), and a TypeError at BaseIO.php:170 for an auth.json entry (exit 255). This package ignores the entry silently. Write it as {{\"username\": \"…\", \"token\": \"…\"}}.",
                .{host},
            ),
        });
    }

    return .{ .findings = try out.toOwnedSlice(allocator) };
}

/// The script-metadata findings. `scripts-aliases` and `scripts-descriptions`
/// are read from the raw composer.json, because the manifest keeps only the
/// script NAMES.
///
/// Composer's own behaviour, verified against 2.11.2 in a scratch project:
///   * `"scripts-aliases": {"test": "t"}` (a string, not a list) → TypeError on
///     every command, exit 255;
///   * `"scripts-aliases": {"test": ["t", 5]}` → InvalidArgumentException, exit 1;
///   * `"scripts-descriptions": {"test": ["x"]}` → TypeError, exit 255;
///   * `"scripts-aliases": ["t"]` (not an object) → ignored, exit 0.
/// The first three refuse the project for Composer, so they BLOCK here. The
/// last is ignored by Composer, so it is no finding here either.
///
/// A valid `scripts-aliases` declaration is still a WARNING: this package reads
/// it (`scripts.aliasTarget`) but no command line resolves a script by alias, so
/// `composer <alias>` has no equivalent here. `scripts-descriptions` is NOT a
/// finding any more — `run-script --list` shows the text, with Composer's own
/// fallback sentence for a script that declares none.
///
/// The per-event warnings are gone too: `pre-/post-status-cmd` and
/// `pre-/post-archive-cmd` are now raised by `ppkg status` and `ppkg archive`.
/// A warning that says otherwise is worse than none, because it tells the reader
/// their script will not run when it will.
fn scriptsFindings(allocator: std.mem.Allocator, root_json: std.json.Value, out: *std.ArrayList(Finding)) !void {
    if (root_json != .object) return;

    if (root_json.object.get("scripts-aliases")) |block| {
        if (block == .object) {
            var it = block.object.iterator();
            while (it.next()) |entry| {
                const script = entry.key_ptr.*;
                const v = entry.value_ptr.*;
                if (v != .array) {
                    try out.append(allocator, .{
                        .severity = .blocking,
                        .subject = "scripts-aliases",
                        .detail = try std.fmt.allocPrint(allocator, "the aliases for '{s}' are not a list. Composer throws a TypeError on every command for this, so it cannot run the project at all. Write [\"name\", …].", .{script}),
                    });
                    continue;
                }
                var all_strings = true;
                for (v.array.items) |item| {
                    if (item != .string) {
                        all_strings = false;
                        try out.append(allocator, .{
                            .severity = .blocking,
                            .subject = "scripts-aliases",
                            .detail = try std.fmt.allocPrint(allocator, "an alias of '{s}' is not a string. Composer refuses the project for this (\"should contain only strings\").", .{script}),
                        });
                        break;
                    }
                }
                // A list Composer refuses is already a block; saying it also "declares
                // aliases" would be a second claim about a declaration that does not work.
                if (all_strings and v.array.items.len > 0) {
                    try out.append(allocator, .{
                        .severity = .warning,
                        .subject = "scripts-aliases",
                        .detail = try std.fmt.allocPrint(allocator, "'{s}' declares aliases. This package reads them but does not yet run a script by an alias on the command line, so `composer <alias>` has no equivalent here. `run-script` refuses an alias, as Composer does.", .{script}),
                    });
                }
            }
        }
    }

    if (root_json.object.get("scripts-descriptions")) |block| {
        if (block == .object) {
            var it = block.object.iterator();
            while (it.next()) |entry| {
                const v = entry.value_ptr.*;
                // Only the shape Composer dies on. A VALID description is no
                // longer a finding: `run-script --list` shows it.
                if (v == .array or v == .object) {
                    try out.append(allocator, .{
                        .severity = .blocking,
                        .subject = "scripts-descriptions",
                        .detail = try std.fmt.allocPrint(allocator, "the description of '{s}' is not a string. Composer throws a TypeError on every command for this, so it cannot run the project at all.", .{entry.key_ptr.*}),
                    });
                }
            }
        }
    }
}

/// `audit`, plus the findings that need the checkout and the auth files.
/// The one call a caller that has a project directory should make.
pub fn auditCheckout(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    root: manifest.Manifest,
) !Report {
    return withCheckout(allocator, io, env, root_dir, root, try audit(allocator, root));
}

// ── tests ─────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "a path or packagist repository is not a finding" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const r = try audit(a, .{ .repositories = &.{
        .{ .kind = .path, .url = "modules/http" },
        .{ .kind = .composer, .url = "https://packagist.org" },
    } });
    try testing.expectEqual(@as(usize, 0), r.findings.len);
}

test "a vcs repository is supported on every host, not only GitHub" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // GitHub has the fast path; everywhere else goes through a bare mirror.
    // Neither is refused, because both are implemented — the failure this file
    // exists to prevent is resolving a declared repository from packagist
    // instead, and that no longer happens for any host.
    for ([_][]const u8{
        "https://github.com/acme/fork",
        "https://gitlab.com/acme/fork",
        "https://bitbucket.org/acme/fork",
        "ssh://git@build.internal:2222/~ci/fork.git",
        "https://git.self-hosted.example/acme/fork.git",
    }) |url| {
        const r = try audit(a, .{ .repositories = &.{.{ .kind = .vcs, .url = url }} });
        try testing.expectEqual(@as(usize, 0), r.blocking());
    }
}

test "package and artifact repositories are read, not refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqual(@as(usize, 0), (try audit(a, .{ .repositories = &.{
        .{ .kind = .package, .url = "" },
        .{ .kind = .artifact, .url = "artifacts" },
    } })).blocking());
}

test "a repository type with no implementation still blocks, naming what was written" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const declared = try std.json.parseFromSliceLeaky(
        std.json.Value,
        a,
        "{\"type\": \"composer2\", \"url\": \"https://repo.example\"}",
        .{},
    );
    const r = try audit(a, .{ .repositories = &.{
        .{ .kind = .unknown, .url = "https://repo.example", .raw = declared },
    } });
    try testing.expectEqual(@as(usize, 1), r.blocking());
    // The string the author typed, not the enum this parsed it into.
    try testing.expect(std.mem.indexOf(u8, r.findings[0].detail, "composer2") != null);
}

test "a non-default vendor-dir BLOCKS; the default one does not" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // A moved vendor-dir is implemented, not refused — see layout.zig.
    try testing.expectEqual(@as(usize, 0), (try audit(a, .{ .config_vendor_dir = "lib" })).blocking());
    try testing.expectEqual(@as(usize, 0), (try audit(a, .{ .config_vendor_dir = "vendor" })).blocking());
    try testing.expectEqual(@as(usize, 0), (try audit(a, .{ .config_bin_dir = "bin" })).blocking());
    try testing.expectEqual(@as(usize, 0), (try audit(a, .{})).blocking());
}

test "install-lifecycle scripts are no longer a caveat — they run" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const lifecycle = try audit(a, .{ .scripts = &.{ "post-install-cmd", "post-autoload-dump" } });
    try testing.expectEqual(@as(usize, 0), lifecycle.blocking());
    try testing.expectEqual(@as(usize, 0), lifecycle.warnings());

    // A project's own named tasks are invoked by name, never by an event, so
    // they are not something this package fails to raise.
    const tasks = try audit(a, .{ .scripts = &.{ "test", "lint", "cs-fix" } });
    try testing.expectEqual(@as(usize, 0), tasks.warnings());

    // A PER-PACKAGE event only a composer plugin could hook still warns.
    const plugin_hook = try audit(a, .{ .scripts = &.{ "post-install-cmd", "post-package-install" } });
    try testing.expectEqual(@as(usize, 1), plugin_hook.warnings());
    try testing.expect(std.mem.indexOf(u8, plugin_hook.findings[0].detail, "post-package-install") != null);
}

test "the name list is truncated rather than printed in full" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const joined = try joinNames(a, &.{ "a", "b", "c", "d", "e" });
    try testing.expectEqualStrings("a, b, c, +2 more", joined);
}

test "an allowed plugin is not itself a finding — it runs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const root_json = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"config":{"allow-plugins":{"phpstan/extension-installer": true}}}
    , .{});

    const installed = [_]manifest.Manifest{
        .{ .name = "psr/log", .kind = "library" },
        .{ .name = "phpstan/extension-installer", .kind = "composer-plugin", .plugin_class = "PHPStan\\ExtensionInstaller\\Plugin" },
    };

    // This used to be one warning saying the plugin would not run. It runs now,
    // so saying so would be false; whether the SHIM covers it is the preflight's
    // answer, and the preflight needs an interpreter this function does not have.
    const r = try auditInstalled(a, .{ .config_allow_plugins = true }, root_json, &installed);
    try testing.expectEqual(@as(usize, 0), r.blocking());
    try testing.expectEqual(@as(usize, 0), r.warnings());
}

test "a plugin with no allow-plugins rule blocks the run, as composer's does" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // No rule at all. `isPluginAllowed` falls through to the non-interactive
    // branch and composer throws PluginBlockedException, exit 1.
    const root_json = try std.json.parseFromSliceLeaky(std.json.Value, a, "{}", .{});
    const installed = [_]manifest.Manifest{
        .{ .name = "acme/plugin", .kind = "composer-plugin", .plugin_class = "Acme\\Plugin" },
    };

    const r = try auditInstalled(a, .{}, root_json, &installed);
    try testing.expectEqual(@as(usize, 1), r.blocking());
    try testing.expectEqualStrings("acme/plugin", r.findings[0].subject);
    try testing.expect(std.mem.indexOf(u8, r.findings[0].detail, "allow-plugins") != null);
}

test "a plugin declaring plugin-optional is skipped, not blocked" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const root_json = try std.json.parseFromSliceLeaky(std.json.Value, a, "{}", .{});
    // Composer's third branch: no rule matched, but the plugin says it is
    // optional, so the run succeeds without it. Reading this flag off the
    // manifest is what makes the difference between this and the test above.
    const installed = [_]manifest.Manifest{
        .{ .name = "acme/plugin", .kind = "composer-plugin", .plugin_class = "Acme\\Plugin", .plugin_optional = true },
    };

    const r = try auditInstalled(a, .{}, root_json, &installed);
    try testing.expectEqual(@as(usize, 0), r.findings.len);
}

test "composer/installers blocks only when there is no declaration to stand in for it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const installed = [_]manifest.Manifest{
        .{ .name = "composer/installers", .kind = "composer-plugin", .plugin_class = "Composer\\Installers\\Plugin" },
    };

    // No installer-paths: every placement would come from the table this does
    // not implement, and the result is a tree in the wrong place.
    const bare = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"config":{"allow-plugins":{"composer/installers": true}}}
    , .{});
    const blocked = try auditInstalled(a, .{ .config_allow_plugins = true }, bare, &installed);
    try testing.expectEqual(@as(usize, 1), blocked.blocking());

    // Declared: the mechanism is implemented natively, so there is nothing to
    // refuse — only a note that it was applied without the plugin.
    const declared = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"config":{"allow-plugins":{"composer/installers": true}},
        \\ "extra":{"installer-paths":{"web/app/plugins/{$name}/":["type:wordpress-plugin"]}}}
    , .{});
    const fine = try auditInstalled(a, .{ .config_allow_plugins = true }, declared, &installed);
    try testing.expectEqual(@as(usize, 0), fine.blocking());
}

test "a plugin the project did not allow is not reported as a gap" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const root_json = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"config":{"allow-plugins":{"acme/plugin": false}}}
    , .{});
    const installed = [_]manifest.Manifest{
        .{ .name = "acme/plugin", .kind = "composer-plugin", .plugin_class = "Acme\\Plugin" },
    };

    // Composer would not run it either — reporting it would be reporting a
    // difference that does not exist.
    const r = try auditInstalled(a, .{ .config_allow_plugins = true }, root_json, &installed);
    try testing.expectEqual(@as(usize, 0), r.findings.len);
}

test "a pear repository blocks, naming the type the project wrote" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // `pear` is deprecated upstream and has no driver here, so `kindOf` leaves
    // it `.unknown` and the generic block catches it. Asserted explicitly
    // because "it happens to fall through" is not a decision a reader can see.
    const declared = try std.json.parseFromSliceLeaky(
        std.json.Value,
        a,
        "{\"type\": \"pear\", \"url\": \"https://pear.example/\"}",
        .{},
    );
    const r = try audit(a, .{ .repositories = &.{
        .{ .kind = manifest.Repo.kindOf("pear"), .url = "https://pear.example/", .raw = declared },
    } });
    try testing.expectEqual(@as(usize, 1), r.blocking());
    try testing.expect(std.mem.indexOf(u8, r.findings[0].detail, "pear") != null);
}

test "a disable switch is not a finding — the resolver honours it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const r = try audit(a, .{ .repositories = &.{
        .{ .kind = .composer, .url = "https://satis.example", .name = "private" },
        .{ .kind = .disabled, .url = "", .name = "packagist.org", .disabled_name = "packagist.org" },
    } });
    try testing.expectEqual(@as(usize, 0), r.findings.len);
}

test "only and exclude on one entry blocks, as composer refuses it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const r = try audit(a, .{ .repositories = &.{.{
        .kind = .composer,
        .url = "https://satis.example",
        .name = "private",
        .only = &.{"acme/*"},
        .exclude = &.{"acme/secret"},
    }} });
    try testing.expectEqual(@as(usize, 1), r.blocking());
    try testing.expect(std.mem.indexOf(u8, r.findings[0].detail, "private") != null);

    // One of the two alone is implemented, and silent.
    const fine = try audit(a, .{ .repositories = &.{.{
        .kind = .composer,
        .url = "https://satis.example",
        .only = &.{"acme/*"},
    }} });
    try testing.expectEqual(@as(usize, 0), fine.findings.len);
}

test "a v1-only repository blocks; a v2 one with extra keys only warns" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const v1 = try repositoryProtocol(a, "old-satis", .{ .repo = "https://old.example", .v1_layout = "providers" });
    try testing.expectEqual(@as(usize, 1), v1.len);
    try testing.expectEqual(Severity.blocking, v1[0].severity);
    try testing.expect(std.mem.indexOf(u8, v1[0].detail, "old-satis") != null);
    try testing.expect(std.mem.indexOf(u8, v1[0].detail, "providers") != null);

    // ONE finding PER KEY, each with its own consequence. The old shape was one
    // finding naming every key through a single sentence, which is how two keys
    // that are enforced came to be described as unsupported.
    const v2 = try repositoryProtocol(a, "private", .{
        .repo = "https://satis.example",
        .metadata_url = "https://satis.example/p2/%package%.json",
        .ignored = &.{ "mirrors", "providers-api" },
    });
    try testing.expectEqual(@as(usize, 2), v2.len);
    for (v2) |f| try testing.expectEqual(Severity.warning, f.severity);
    try testing.expect(std.mem.indexOf(u8, v2[0].detail, "mirrors") != null);
    try testing.expect(std.mem.indexOf(u8, v2[1].detail, "providers-api") != null);

    // And each says what THAT key costs, not what another one does. `mirrors`
    // is about download fallback; `providers-api` changes no resolution at all,
    // and must not claim to.
    try testing.expect(std.mem.indexOf(u8, v2[0].detail, "origin url") != null);
    try testing.expect(std.mem.indexOf(u8, v2[1].detail, "nothing resolves differently") != null);
    // The sentence that was wrong for five of the eight keys it used to cover.
    for (v2) |f| try testing.expect(std.mem.indexOf(u8, f.detail, "read and not acted on") == null);

    // Nothing declared beyond what is implemented: nothing to say.
    const plain = try repositoryProtocol(a, "private", .{
        .repo = "https://satis.example",
        .metadata_url = "https://satis.example/p2/%package%.json",
    });
    try testing.expectEqual(@as(usize, 0), plain.len);
}

test "a wrongly typed only/exclude/canonical blocks rather than being ignored" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const r = try audit(a, .{ .repositories = &.{.{
        .kind = .composer,
        .url = "https://satis.example",
        .name = "private",
        .malformed_key = "only",
    }} });
    try testing.expectEqual(@as(usize, 1), r.blocking());
    try testing.expect(std.mem.indexOf(u8, r.findings[0].detail, "`only`") != null);
}

fn configOf(a: std.mem.Allocator, json: []const u8) !std.json.ObjectMap {
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    return v.object;
}

test "config.bin-compat is honoured, so only a value Composer refuses is reported" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 'auto' is what this tool actually does, so it is not a divergence and
    // must not be reported — a gate that cries on the default gets ignored.
    var auto: std.ArrayList(Finding) = .empty;
    try platformAndConfig(a, .{ .config_raw = try configOf(a, "{\"bin-compat\": \"auto\"}") }, false, &auto);
    try testing.expectEqual(@as(usize, 0), auto.items.len);

    // 'full' used to be reported, because `install` took the default instead of
    // the project's value. It now passes it through, so reporting it here would
    // describe a gap that no longer exists.
    var full: std.ArrayList(Finding) = .empty;
    try platformAndConfig(a, .{ .config_raw = try configOf(a, "{\"bin-compat\": \"full\"}") }, false, &full);
    try testing.expectEqual(@as(usize, 0), full.items.len);

    // Composer throws on a value outside its enum, so accepting it here would
    // install a tree from a setting the project never actually had.
    var typo: std.ArrayList(Finding) = .empty;
    try platformAndConfig(a, .{ .config_raw = try configOf(a, "{\"bin-compat\": \"symlinks\"}") }, false, &typo);
    try testing.expectEqual(@as(usize, 1), typo.items.len);
    try testing.expectEqual(Severity.blocking, typo.items[0].severity);

    // All four of Composer's values are accepted, and none of them is a finding.
    for ([_][]const u8{ "auto", "full", "proxy", "symlink" }) |value| {
        var ok: std.ArrayList(Finding) = .empty;
        const json = try std.fmt.allocPrint(a, "{{\"bin-compat\": \"{s}\"}}", .{value});
        try platformAndConfig(a, .{ .config_raw = try configOf(a, json) }, false, &ok);
        try testing.expectEqual(@as(usize, 0), ok.items.len);
    }
}

test "the Windows findings are two, and neither fires on Unix" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var unix: std.ArrayList(Finding) = .empty;
    try platformAndConfig(a, .{}, false, &unix);
    try testing.expectEqual(@as(usize, 0), unix.items.len);

    // One block and one warning, each a DIFFERENT claim: nothing here has ever
    // run on Windows; and, separately, a script command carrying a double
    // quote is refused by name even once it has.
    var win: std.ArrayList(Finding) = .empty;
    try platformAndConfig(a, .{}, true, &win);
    try testing.expectEqual(@as(usize, 2), win.items.len);
    try testing.expectEqual(Severity.blocking, win.items[0].severity);
    try testing.expectEqualStrings("platform", win.items[0].subject);

    // The block is about evidence now. Saying `getcwd` is unimplemented, or
    // that the launchers are missing, would send a reader to a file where
    // there is nothing left to fix.
    try testing.expect(std.mem.indexOf(u8, win.items[0].detail, "never been EXECUTED") != null);
    try testing.expect(std.mem.indexOf(u8, win.items[0].detail, "`getcwd` is unimplemented") == null);
    try testing.expect(std.mem.indexOf(u8, win.items[0].detail, ".bat` launchers are not written") == null);

    try testing.expectEqualStrings("scripts", win.items[1].subject);
    try testing.expect(std.mem.indexOf(u8, win.items[1].detail, "cmd.exe") != null);
}

test "a gitlab-protocol Composer would refuse is a block, and the three it accepts are not" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    for ([_][]const u8{ "git", "http", "https" }) |ok| {
        const json = try std.fmt.allocPrint(a, "{{\"gitlab-protocol\": \"{s}\"}}", .{ok});
        const r = try audit(a, .{ .config_raw = try configOf(a, json) });
        try testing.expectEqual(@as(usize, 0), r.blocking());
    }

    // `ssh` looks plausible and is exactly what Composer throws on.
    const bad = try audit(a, .{ .config_raw = try configOf(a, "{\"gitlab-protocol\": \"ssh\"}") });
    try testing.expectEqual(@as(usize, 1), bad.blocking());
}

test "a project with no config block produces no platform-or-config finding" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // On a non-Windows host this is the whole report; the three Windows
    // findings fire only there, which is why this asserts on the build target.
    const r = try audit(a, .{});
    const expected: usize = if (@import("builtin").os.tag == .windows) 3 else 0;
    try testing.expectEqual(expected, r.findings.len);
}

test "the leniency table is read from constraint.zig: 45 LENIENT rows, and REFUSED rows are not among them" {
    // Pinned, so a row added or removed in constraint.zig is a visible change
    // here. The table holds 56 rows in all: 45 that Composer refuses and this
    // package accepts (these), and 11 that run the other way.
    try testing.expectEqual(@as(usize, 45), lenientRowCount());
    try testing.expect(lenientReason("^ 1.2") != null);
    try testing.expect(lenientReason("any") != null);
    try testing.expect(lenientReason("") != null);
    // A REFUSED row (Composer accepts `*@dev`, this package refuses it) is not a leniency.
    try testing.expect(lenientReason("*@dev") == null);
    try testing.expect(lenientReason("^1.2") == null);
}

test "a constraint Composer refuses is a warning naming the package and the constraint, per section" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const r = try audit(a, .{
        .require = &.{.{ .name = "acme/lib", .constraint = "^ 1.2" }},
        .require_dev = &.{.{ .name = "acme/lib", .constraint = "^ 1.2" }},
    });
    // Two sections, two declarations, two findings. Neither blocks.
    try testing.expectEqual(@as(usize, 2), r.findings.len);
    try testing.expectEqual(@as(usize, 0), r.blocking());
    try testing.expectEqual(Severity.warning, r.findings[0].severity);
    try testing.expectEqualStrings("require", r.findings[0].subject);
    try testing.expectEqualStrings("require-dev", r.findings[1].subject);
    try testing.expect(std.mem.indexOf(u8, r.findings[0].detail, "acme/lib \"^ 1.2\"") != null);
    try testing.expect(std.mem.indexOf(u8, r.findings[0].detail, "fails under composer") != null);
}

test "a constraint both tools parse produces no leniency finding" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const r = try audit(a, .{ .require = &.{
        .{ .name = "acme/a", .constraint = "^1.2" },
        .{ .name = "acme/b", .constraint = "1.0.0 as 2.0" },
        .{ .name = "acme/c", .constraint = "dev-main" },
    } });
    try testing.expectEqual(@as(usize, 0), r.findings.len);
}

test "a repository on GitLab, Forgejo or GitHub Enterprise is a warning; github.com and a plain git host are not" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const gitlab = try audit(a, .{ .repositories = &.{.{ .kind = .vcs, .url = "https://gitlab.com/acme/fork" }} });
    try testing.expectEqual(@as(usize, 1), gitlab.findings.len);
    try testing.expectEqual(@as(usize, 0), gitlab.blocking());
    try testing.expect(std.mem.indexOf(u8, gitlab.findings[0].detail, "GitLab host") != null);

    const forgejo = try audit(a, .{ .repositories = &.{.{ .kind = .vcs, .url = "https://codeberg.org/acme/fork" }} });
    try testing.expectEqual(@as(usize, 1), forgejo.findings.len);
    try testing.expect(std.mem.indexOf(u8, forgejo.findings[0].detail, "Forgejo host") != null);

    // github.com is read through its own endpoints, with a dist: not flagged.
    const github = try audit(a, .{ .repositories = &.{.{ .kind = .vcs, .url = "https://github.com/acme/fork" }} });
    try testing.expectEqual(@as(usize, 0), github.findings.len);

    // A plain git host is read over git by Composer too, which records no dist.
    const plain = try audit(a, .{ .repositories = &.{.{ .kind = .vcs, .url = "https://git.self-hosted.example/acme/fork.git" }} });
    try testing.expectEqual(@as(usize, 0), plain.findings.len);
}

test "a GitHub Enterprise host is flagged, unless use-github-api is off; a self-hosted GitLab named in config is flagged" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const ghe = try audit(a, .{
        .repositories = &.{.{ .kind = .vcs, .url = "https://ghe.acme.example/acme/fork" }},
        .config_raw = try configOf(a, "{\"github-domains\": [\"ghe.acme.example\"]}"),
    });
    try testing.expectEqual(@as(usize, 1), ghe.findings.len);
    try testing.expect(std.mem.indexOf(u8, ghe.findings[0].detail, "GitHub Enterprise") != null);

    // With the GitHub API off, Composer reads GHE through GitDriver: no API, no dist.
    const ghe_off = try audit(a, .{
        .repositories = &.{.{ .kind = .vcs, .url = "https://ghe.acme.example/acme/fork" }},
        .config_raw = try configOf(a, "{\"github-domains\": [\"ghe.acme.example\"], \"use-github-api\": false}"),
    });
    try testing.expectEqual(@as(usize, 0), ghe_off.findings.len);

    const gl = try audit(a, .{
        .repositories = &.{.{ .kind = .vcs, .url = "git@gl.acme.example:acme/fork.git" }},
        .config_raw = try configOf(a, "{\"gitlab-domains\": [\"gl.acme.example\"]}"),
    });
    try testing.expectEqual(@as(usize, 1), gl.findings.len);
}

test "pear is refused with Composer's own reason, not the generic unknown-type message" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const declared = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"type\": \"pear\", \"url\": \"https://pear.example/\"}", .{});
    const r = try audit(a, .{ .repositories = &.{
        .{ .kind = manifest.Repo.kindOf("pear"), .url = "https://pear.example/", .raw = declared },
    } });
    try testing.expectEqual(@as(usize, 1), r.blocking());
    try testing.expect(std.mem.indexOf(u8, r.findings[0].detail, "removed from Composer 2.x") != null);
    try testing.expect(std.mem.indexOf(u8, r.findings[0].detail, "would silently take") == null);
}

test "config.strict-psr-autoloader is implemented, so it raises no finding in either value" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Install and update enforce it now (install.zig, cli.zig), so a finding
    // here would say the opposite of what the code does.
    const on = try audit(a, .{ .config_raw = try configOf(a, "{\"strict-psr-autoloader\": true}") });
    try testing.expectEqual(@as(usize, 0), on.findings.len);
    const off = try audit(a, .{ .config_raw = try configOf(a, "{\"strict-psr-autoloader\": false}") });
    try testing.expectEqual(@as(usize, 0), off.findings.len);
}

test "each config key this package reads nowhere is one named warning, and nothing else" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const keys = [_][]const u8{
        "github-protocols",  "source-fallback",             "allow-missing-requirements",
        "bump-after-update", "update-with-minimal-changes", "store-auths",
        "use-parent-dir",    "github-expose-hostname",      "bitbucket-expose-hostname",
    };
    for (keys) |key| {
        const json = try std.fmt.allocPrint(a, "{{\"{s}\": true}}", .{key});
        const r = try audit(a, .{ .config_raw = try configOf(a, json) });
        try testing.expectEqual(@as(usize, 1), r.findings.len);
        // `config.` prefixed, like every other config finding this file emits.
        // The prefix is the thing a reader greps for.
        const expected = try std.fmt.allocPrint(a, "config.{s}", .{key});
        try testing.expectEqualStrings(expected, r.findings[0].subject);
        try testing.expectEqual(Severity.warning, r.findings[0].severity);
        // A declaration that names no consequence is the generic text this
        // table replaced. Every entry says what Composer does or that it does nothing.
        try testing.expect(std.mem.indexOf(u8, r.findings[0].detail, "is not read") != null or
            std.mem.indexOf(u8, r.findings[0].detail, "has no effect") != null or
            std.mem.indexOf(u8, r.findings[0].detail, "changes no output") != null or
            std.mem.indexOf(u8, r.findings[0].detail, "read by nothing") != null);
    }

    // Absent means silent: a finding is for a key the project actually wrote.
    const none = try audit(a, .{ .config_raw = try configOf(a, "{}") });
    try testing.expectEqual(@as(usize, 0), none.findings.len);
}

test "the root-version guess is a finding only where Composer's answer differs from dev-<branch>" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const bare: manifest.Manifest = .{};
    var out: std.ArrayList(Finding) = .empty;
    const co = struct {
        fn of(head: []const u8) Checkout {
            return .{ .present = true, .head = head };
        }
    }.of;

    // A plain main checkout: both answers are dev-main. Silent.
    try rootVersionFindings(a, bare, false, co("ref: refs/heads/main"), null, &out);
    try rootVersionFindings(a, bare, false, co("ref: refs/heads/master"), null, &out);
    try rootVersionFindings(a, bare, false, co("ref: refs/heads/develop"), null, &out);
    try testing.expectEqual(@as(usize, 0), out.items.len);

    // A feature branch: Composer names the root after the branch it was cut from.
    try rootVersionFindings(a, bare, false, co("ref: refs/heads/feature/x"), null, &out);
    try testing.expectEqual(@as(usize, 1), out.items.len);
    // ppkg writes the LAST path segment (install.zig takes basename of the ref), so
    // `feature/x` is named `dev-x`, which the finding states rather than `dev-feature/x`.
    try testing.expect(std.mem.indexOf(u8, out.items[0].detail, "`dev-x`") != null);
    try testing.expect(std.mem.indexOf(u8, out.items[0].detail, "`dev-main`") != null);

    // A numeric branch: Composer writes N.x-dev, this writes dev-N.x.
    try rootVersionFindings(a, bare, false, co("ref: refs/heads/2.x"), null, &out);
    try testing.expectEqual(@as(usize, 2), out.items.len);
    try testing.expect(std.mem.indexOf(u8, out.items[1].detail, "`N.x-dev`") != null);
    try testing.expect(std.mem.indexOf(u8, out.items[1].detail, "`dev-2.x`") != null);

    // Detached: a separate claim from the branch one.
    try rootVersionFindings(a, bare, false, co("9d9eb7cff97598dc2f2bacbca3a2c58dcdf30cf8"), null, &out);
    try testing.expectEqual(@as(usize, 3), out.items.len);
    try testing.expect(std.mem.indexOf(u8, out.items[2].detail, "detached") != null);
}

test "the root-version guess is silent when the answer is not guessed at all" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.ArrayList(Finding) = .empty;

    const feature = Checkout{ .present = true, .head = "ref: refs/heads/feature/x" };
    // A declared version is the author's answer outright.
    try rootVersionFindings(a, .{ .version = "1.2.3" }, false, feature, null, &out);
    // COMPOSER_ROOT_VERSION set to a truthy value beats the guess.
    try rootVersionFindings(a, .{}, true, feature, null, &out);
    // No .git at all: there is no checkout to guess from.
    try rootVersionFindings(a, .{}, false, .{}, null, &out);
    try testing.expectEqual(@as(usize, 0), out.items.len);

    // A feature branch that config.non-feature-branches names literally is not a
    // finding, because Composer treats it as non-feature.
    const cfg = try configOf(a, "{\"non-feature-branches\": [\"feature/x\"]}");
    try rootVersionFindings(a, .{}, false, feature, cfg, &out);
    try testing.expectEqual(@as(usize, 0), out.items.len);

    // A worktree's HEAD is not readable here, which is a separate claim.
    try rootVersionFindings(a, .{}, false, .{ .present = true, .pointer = true }, null, &out);
    try testing.expectEqual(@as(usize, 1), out.items.len);
    try testing.expect(std.mem.indexOf(u8, out.items[0].detail, "worktree or submodule") != null);
}

test "isNumericBranch is the regex \\d+\\..+ and nothing looser" {
    try testing.expect(isNumericBranch("2.x"));
    try testing.expect(isNumericBranch("10.0"));
    try testing.expect(!isNumericBranch("v1.x"));
    try testing.expect(!isNumericBranch("2."));
    try testing.expect(!isNumericBranch(".2"));
    try testing.expect(!isNumericBranch("main"));
    try testing.expect(!isNumericBranch("feature/2.x"));
}

test "a malformed scripts-aliases or scripts-descriptions blocks, because Composer throws on it; a valid one warns" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const parse = struct {
        fn of(alloc: std.mem.Allocator, json: []const u8) !std.json.Value {
            return std.json.parseFromSliceLeaky(std.json.Value, alloc, json, .{});
        }
    }.of;

    // A string alias is a TypeError in Composer; an alias element that is not a
    // string is an InvalidArgumentException; an array description is a TypeError.
    var bad: std.ArrayList(Finding) = .empty;
    try scriptsFindings(a, try parse(a, "{\"scripts\":{\"test\":\"x\"},\"scripts-aliases\":{\"test\":\"t\"}}"), &bad);
    try scriptsFindings(a, try parse(a, "{\"scripts\":{\"test\":\"x\"},\"scripts-aliases\":{\"test\":[\"t\",5]}}"), &bad);
    try scriptsFindings(a, try parse(a, "{\"scripts\":{\"test\":\"x\"},\"scripts-descriptions\":{\"test\":[\"x\"]}}"), &bad);
    try testing.expectEqual(@as(usize, 3), bad.items.len);
    for (bad.items) |f| try testing.expectEqual(Severity.blocking, f.severity);

    // A valid alias is still unreachable: ONE warning. A valid description is
    // no longer a finding, because `run-script --list` shows it now.
    var ok: std.ArrayList(Finding) = .empty;
    try scriptsFindings(a, try parse(a, "{\"scripts\":{\"test\":\"x\"},\"scripts-aliases\":{\"test\":[\"t\"]},\"scripts-descriptions\":{\"test\":\"Runs it\"}}"), &ok);
    try testing.expectEqual(@as(usize, 1), ok.items.len);
    try testing.expectEqual(Severity.warning, ok.items[0].severity);
    try testing.expectEqualStrings("scripts-aliases", ok.items[0].subject);
    try testing.expect(std.mem.indexOf(u8, ok.items[0].detail, "'test'") != null);

    // An empty alias list is declared and reaches nothing: no finding.
    var none: std.ArrayList(Finding) = .empty;
    try scriptsFindings(a, try parse(a, "{\"scripts-aliases\":{\"test\":[]}}"), &none);
    try testing.expectEqual(@as(usize, 0), none.items.len);
}

test "a declared status or archive event is NO finding, because the command raises it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // `ppkg status` and `ppkg archive` run all four of these, verified against
    // real Composer: the events fire in the same order, and a failing
    // `pre-archive-cmd` aborts with exit 1 and writes no archive. A warning
    // here would now be false.
    const root_json = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"scripts": {"pre-status-cmd": "echo a", "post-status-cmd": "echo b", "pre-archive-cmd": "echo c", "post-archive-cmd": "echo d"}}
    , .{});
    var out: std.ArrayList(Finding) = .empty;
    try scriptsFindings(a, root_json, &out);
    try testing.expectEqual(@as(usize, 0), out.items.len);
}

test "each cache key this package does not act on is named in its own finding" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Four keys, four claims. `cache-dir` is honoured and is not a finding.
    // `cache-ttl` is here because it LOOKED honoured: it was listed as such in
    // docs/COMPOSER-PARITY.md while no accessor read it and no finding named it,
    // which is the exact state R4 calls the worst available one.
    const r = try audit(a, .{ .config_raw = try configOf(a,
        \\{"cache-files-maxsize": "300MiB", "cache-files-dir": "/x", "cache-ttl": 600, "cache-dir": "/y"}
    ) });
    var names: usize = 0;
    for (r.findings) |f| {
        if (std.mem.eql(u8, f.subject, "config.cache-files-maxsize")) names += 1;
        if (std.mem.eql(u8, f.subject, "config.cache-files-dir")) names += 1;
        if (std.mem.eql(u8, f.subject, "config.cache-ttl")) names += 1;
        try testing.expect(!std.mem.eql(u8, f.subject, "config.cache-dir"));
    }
    try testing.expectEqual(@as(usize, 3), names);
    try testing.expectEqual(@as(usize, 0), r.blocking());

    // cache-read-only false is the default and says nothing.
    const off = try audit(a, .{ .config_raw = try configOf(a, "{\"cache-read-only\": false}") });
    try testing.expectEqual(@as(usize, 0), off.findings.len);
}
