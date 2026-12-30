//! `hkm ppkg install` — build `vendor/` from `composer.lock`.
//!
//! Installing from a lock needs no solver: every version is already chosen and
//! every package carries the URL and immutable reference to fetch. The work is
//! download, unpack, record — and the recording half matters as much as the
//! rest, because `vendor/composer/installed.json` and `installed.php` are what
//! `Composer\InstalledVersions` answers from at runtime.
//!
//! What it does NOT do is resolve. `hkm ppkg require` / `update` — choosing
//! versions against Packagist — is the next piece of work, and until it exists
//! the lock has to come from Composer. That is a real boundary, not a temporary
//! omission to gloss over: this command reproduces a decision, it does not make
//! one.

const std = @import("std");
const rootfile = @import("rootfile.zig");
const lockfile = @import("lock.zig");
const manifest = @import("manifest.zig");
const autoload = @import("autoload.zig");
const fetch = @import("fetch.zig");
const archive = @import("archive.zig");
const git = @import("git.zig");
const hg = @import("hg.zig");
const svn = @import("svn.zig");
const runtime = @import("runtime.zig");
const layout = @import("layout.zig");
const platformcheck = @import("platformcheck.zig");
const platform = @import("platform.zig");
const settings = @import("settings.zig");
const stamps = @import("stamps.zig");
const localrepo = @import("localrepo.zig");
const scripts_mod = @import("scripts.zig");
const lockwrite = @import("lockwrite.zig");
const resolve_mod = @import("resolve.zig");
const autoload_mod = @import("autoload.zig");
const phpjson = @import("phpjson.zig");
const binaries = @import("bin.zig");
const installers = @import("installers.zig");
const pack = @import("pack.zig");
const auth = @import("auth.zig");
const prompt = @import("report.zig");
const ambiguity = @import("ambiguity.zig");
const util = @import("util.zig");
const policy = @import("policy.zig");
const advisory = @import("advisory.zig");
const bridge = @import("bridge.zig");
const pluginrun = @import("pluginrun.zig");
const constraint = @import("constraint.zig");

const Io = std.Io;
const Dir = std.Io.Dir;
const EnvMap = std.process.Environ.Map;

pub const Options = struct {
    dev: bool = true,
    optimize: bool = false,
    /// Report what would happen and touch nothing.
    dry_run: bool = false,
    /// Reinstall packages already present at the right reference.
    force: bool = false,
    /// `--classmap-authoritative` — generate a loader that never falls back to
    /// the filesystem. Implies `optimize`.
    classmap_authoritative: bool = false,
    /// `--apcu-autoloader` — memoise class lookups in APCu.
    apcu: bool = false,
    /// `--apcu-autoloader-prefix` — the key prefix, when one was given.
    apcu_prefix: ?[]const u8 = null,
    /// `--prefer-source` / `--prefer-dist` — overrides `config.preferred-install`
    /// for every package in this run.
    prefer: ?settings.Preference = null,
    /// `--no-autoloader` — place packages, generate nothing.
    skip_autoloader: bool = false,
    /// This run is `install` or `update`, which are the two commands Composer
    /// enforces `config.strict-psr-autoloader` in. `require` and `remove` leave
    /// it false: Composer's RequireCommand and RemoveCommand never call
    /// `setStrictPsrAutoloader`, so the key has no effect on them.
    enforce_strict_psr: bool = false,
    /// `--download-only` — fill the cache and stop. For a build stage that
    /// warms a layer it will not run from.
    download_only: bool = false,
    /// `--no-progress` — drop the per-package lines, keep the summary.
    quiet_progress: bool = false,
    /// `--ignore-platform-reqs` / `--ignore-platform-req=…`.
    ///
    /// Also suppresses `platform_check.php`: a project that asked to install
    /// against a machine it does not satisfy does not want a generated file
    /// that refuses to boot on it.
    ignore_platform: platform.Ignore = .{},
    /// Proceed despite a blocking compatibility finding.
    ignore_unsupported: bool = false,
    /// This install is the second half of an UPDATE (or of `require`/`remove`,
    /// which Composer also runs as an update).
    ///
    /// Composer's `Installer::run` picks its script events off exactly this
    /// flag: `pre-update-cmd`/`post-update-cmd` when updating and
    /// `pre-install-cmd`/`post-install-cmd` when not — never both pairs. ppkg
    /// used to fire all four on an update, because `resolve` dispatched the
    /// update pair and then handed over to an install that dispatched the
    /// install pair. A project whose `post-install-cmd` clears a cache and
    /// whose `post-update-cmd` rebuilds one therefore ran both, in the wrong
    /// order, on every `ppkg update`.
    update: bool = false,
    /// `--no-plugins` — do not run composer plugins.
    ///
    /// This flag was accepted and INERT for as long as nothing here could load
    /// a plugin. It now does what it says, which also means it is now the way
    /// past a plugin this build refuses: `--no-plugins` skips every one of
    /// them, where `--ignore-unsupported` skips only the ones that were
    /// refused.
    no_plugins: bool = false,
    /// `-v` — name each plugin as it activates, and pass the flag to the host
    /// so a plugin's own `IOInterface::isVerbose()` agrees with ppkg's.
    verbose: bool = false,
    /// `-vvv` — trace every bridge request and the reason the loop ended.
    ///
    /// `bridge.zig` has documented this as what `ppkg -vvv` turns on since the
    /// trace was written, and nothing set it: the flag was documented and
    /// unreachable. A bridge deadlock is invisible from either side alone, so
    /// this is the only way to see one.
    trace: bool = false,
    /// How to handle the ROOT package's `scripts` — see `scripts.zig`.
    /// Composer runs them; `--no-scripts` sets `disabled`.
    scripts: scripts_mod.Options = .{},
    /// The `config.policy` flags for this run. `COMPOSER_NO_BLOCKING` and
    /// `COMPOSER_NO_SECURITY_BLOCKING` are read from the environment by
    /// `Flags.apply` whatever is set here.
    policy: policy.Flags = .{},

    /// `config.preferred-install`, resolved for this project.
    ///
    /// Set by `run` from the merged config, not by the caller. It is per
    /// PACKAGE, because the setting's object form is what makes it useful:
    /// a team pins the two libraries it patches to `source` and takes every
    /// other package as an archive.
    config_preference: ?settings.Settings = null,

    /// How this package should be obtained, config only.
    fn preference(self: Options, name: []const u8) settings.Preference {
        const cfg = self.config_preference orelse return .auto;
        return cfg.preferredInstall(name);
    }
};

pub const Summary = struct {
    installed: usize = 0,
    linked: usize = 0,
    reused: usize = 0,
    cached: usize = 0,
    downloaded_bytes: usize = 0,
    /// Dist archives this lock needs in the cache, as the prefetch counted
    /// them. Reported by `--download-only`, whose whole product is the cache.
    archives: usize = 0,
    /// Of those, the ones still not cached when the prefetch finished.
    missing: []const []const u8 = &.{},
    failed: usize = 0,
    binaries: usize = 0,
    /// Archives downloaded with no checksum in the lock to check them against.
    ///
    /// Reported rather than refused: GitHub publishes no digest for a generated
    /// zipball, so refusing would refuse every `vcs` package, and Composer does
    /// not refuse either. But it used to be SILENT, and an operator deploying
    /// a tree is entitled to know how much of it arrived unverified.
    unverified: usize = 0,
    runtime: runtime.Status = .generated,
    /// The compatibility audit stopped this run before anything was written.
    refused: bool = false,
    exit_code: u8 = 0,

    /// What to CALL the two directories in a message — project-relative where
    /// possible. A project with `config.vendor-dir` set does not have a
    /// `vendor/` for a summary line to report on.
    vendor_label: []const u8 = "vendor",
    bin_label: []const u8 = "vendor/bin",
};

/// One package's placement outcome.
const Placement = enum { installed, linked, reused, failed };

pub fn run(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    opts_in: Options,
) !Summary {
    // The merged `config` block — the machine's config.json, then this
    // project, then the environment. Read once, before anything is placed:
    // `preferred-install` decides HOW each package is obtained, so it has to
    // be known before the first one is.
    const cfg = settings.load(allocator, io, env, root_dir);
    var opts = opts_in;
    opts.config_preference = cfg;
    cfg.applyTransport();

    const declared = (try manifest.readRoot(allocator, io, env, root_dir)) orelse manifest.Manifest{};
    // Where this project actually keeps its tree. `config.vendor-dir` and
    // `config.bin-dir` move it, and the environment moves it again.
    const lay = try layout.resolve(allocator, env, root_dir, declared);
    const vendor_dir = lay.vendor;

    // Composer refuses install and update outright when the strict check is on
    // and no optimized autoloader is asked for (InstallCommand.php:125 and
    // UpdateCommand.php:268), before it places anything. Refused here for the
    // same reason: a tree written and only then judged is a half-installed one.
    if (opts.enforce_strict_psr and strictPsrNeedsOptimize(cfg, opts.optimize, opts.classmap_authoritative)) {
        prompt.err("--strict-psr-autoloader mode only works with optimized autoloader, use --optimize-autoloader or --classmap-authoritative if you want a strict return value.");
        return Summary{ .refused = true, .exit_code = 1 };
    }

    // A private dist needs its credential too, not only the resolve that
    // chose it.
    resolve_mod.useCredentials(allocator, io, env, root_dir);

    const lock = try lockfile.read(allocator, io, env, root_dir);
    // The same audit `resolve` runs. An install from an existing lock cannot
    // pick the wrong package — the lock already chose — but it still will not
    // run a script.
    if (try resolve_mod.reportCompat(allocator, io, env, root_dir, declared, opts.ignore_unsupported)) |code| {
        return Summary{ .refused = true, .exit_code = code };
    }

    const packages = try lock.selected(allocator, opts.dev);

    // `ValidatingArrayLoader::validatePackage`, run by Composer's Transaction on
    // every package it is about to install — the lock's packages included. A
    // `..` path segment in a bin is refused for the whole transaction, before
    // any file is written; `src/bin.zig` skipping the file is only the second line.
    for (packages) |pkg| {
        if (try manifest.binRefusal(allocator, pkg.name, pkg.raw)) |msg| {
            prompt.blank();
            prompt.err(msg);
            return Summary{ .refused = true, .exit_code = 1 };
        }
    }

    // `extra.installer-paths` moves individual packages out of `vendor/`. Read
    // once, before anything is placed: the same answer has to be used for the
    // directory, the `install-path` in installed.json and the bin launcher, or
    // the tree disagrees with its own metadata.
    const rules = try installerRules(allocator, io, env, root_dir);

    const cache_dir = try fetch.cacheRoot(allocator, env, root_dir);

    // `config.policy` in the install scope. Before anything is written: the
    // htaccess files, the pre-install hook and every package. A refusal leaves
    // the tree as it was, which is what Composer's filter pool does too.
    try enforcePolicy(allocator, io, env, cache_dir, declared, cfg, packages, opts);

    // `config.htaccess-protect`, which Composer applies in `Factory` — before
    // the command it was given runs, and to ITS own directories rather than to
    // `vendor/`. Done here because this is where both paths are already known;
    // see the report note for `cli.zig`, which is where it belongs so that
    // every command does it, as Composer's does.
    if (!opts.dry_run) {
        const home = auth.composerHome(allocator, env);
        cfg.writeHtaccessProtection(io, &.{
            home orelse "",
            cache_dir,
            if (home) |h| cfg.dataDir(h) else "",
        });
    }

    var summary: Summary = .{
        .vendor_label = lay.label(allocator, lay.vendor),
        .bin_label = lay.label(allocator, lay.bin),
    };

    // `pre-install-cmd` runs BEFORE anything is placed, which is the only thing
    // that makes it useful: a project uses it to check a precondition, and a
    // hook that fires after the work is a hook that cannot stop it.
    //
    // Not on an update: `resolve` has already dispatched `pre-update-cmd`, and
    // Composer fires one pair or the other, never both.
    if (!opts.dry_run and !opts.update) {
        const code = try scripts_mod.run(allocator, io, env, lay, .pre_install_cmd, opts.scripts);
        if (code != 0) {
            summary.exit_code = code;
            prompt.err("pre-install-cmd failed; nothing was installed.");
            return summary;
        }
    }
    var placed: std.ArrayList(lockfile.Package) = .empty;
    // The packages this run actually PUT somewhere, which is a different list
    // from `placed`: a package already at the locked reference is reused, and
    // `InstallationManager::markForNotification` is only reached from an
    // install or an update operation, never from a package left alone.
    var notifiable: std.ArrayList(lockfile.Package) = .empty;

    // What the previous install left in each directory. Read from the cache,
    // not from the vendor tree — see stamps.zig for why nothing is written
    // into a package directory to answer this.
    const table = stamps.read(allocator, io, cache_dir, vendor_dir);

    // And what the TREE's own record says it holds. Composer compares the lock
    // against this file and nothing else; read here, before the first package
    // is placed, because the run rewrites it at the end.
    const local = localrepo.read(allocator, io, vendor_dir);

    // Warm the cache concurrently before touching the filesystem. Placement
    // below then finds every archive already local and runs at disk speed.
    if (!opts.dry_run) {
        const got = try prefetchAll(allocator, io, env, cache_dir, packages);
        summary.downloaded_bytes = got.bytes;
        summary.archives = got.archives;
        summary.missing = got.missing;
        summary.unverified = fetch.last_unverified;
    }

    // `--download-only` stops HERE, with every archive in the cache and nothing
    // placed. It used to stop after the placement loop, which unpacked every
    // package into `vendor/` and then returned before the launchers, the
    // metadata and the autoloader — a tree with packages in it that no
    // `installed.json` described and no autoloader could load, and one the next
    // install had to redo because nothing had recorded it.
    //
    // Composer stops in the same place, and the code says so exactly:
    // `InstallationManager::downloadAndExecuteBatch` calls `$installer->download`
    // for every operation, waits on the promises, and then
    // `if ($downloadOnly) { $this->runCleanup(...); return; }` — before any
    // install or update is executed; `execute()` returns before `$repo->write()`
    // and `Installer::run` has already set `dumpAutoloader = false` (2.11.4).
    // MEASURED on a fresh tree: no package directory, no `vendor/autoload.php`,
    // no `installed.json`, one archive in the cache, exit 0.
    //
    // `post-install-cmd` still runs. `--download-only` does not clear
    // `runScripts` — only `--dry-run` does — so Composer dispatches both halves
    // of the pair, measured. This used to skip it, which made a build stage that
    // warms a layer fire its pre-hook and never its post-hook.
    //
    // `--dry-run` wins when both are given: it sets `executeOperations = false`
    // in Composer, so `InstallationManager::execute` is never reached and the
    // flag has nothing to act on — measured, `install --dry-run --download-only`
    // prints an ordinary dry run's `Package operations: 1 install` and
    // `- Installing …` (not `- Downloading …`), exit 0, nothing written. Without
    // this guard the stop below fires first and the run reports nothing to
    // install, which is a forecast of zero over a tree that needs everything.
    if (opts.download_only and !opts.dry_run) {
        if (summary.missing.len > 0) {
            prompt.blank();
            prompt.err(try std.fmt.allocPrint(
                allocator,
                "{d} of {d} archive(s) could not be downloaded, so the cache is not warm for this lock.",
                .{ summary.missing.len, summary.archives },
            ));
            for (summary.missing) |name| prompt.muted(try std.fmt.allocPrint(allocator, "    {s}", .{name}));
            summary.exit_code = 1;
            return summary;
        }
        const post = try scripts_mod.run(
            allocator,
            io,
            env,
            lay,
            if (opts.update) .post_update_cmd else .post_install_cmd,
            opts.scripts,
        );
        if (summary.exit_code == 0) summary.exit_code = post;
        return summary;
    }

    for (packages, 0..) |pkg, index| {
        const dest = try destinationOf(allocator, lay, rules, pkg);

        // Progress is printed BEFORE the work, not after: the slow step is the
        // download, and a line that appears only once a package is finished
        // leaves the longest package looking like a hang.
        if (!opts.quiet_progress) {
            prompt.muted(try std.fmt.allocPrint(
                allocator,
                "  [{d}/{d}] {s} ({s})",
                .{ index + 1, packages.len, pkg.name, pkg.version },
            ));
        }

        switch (place(allocator, io, env, root_dir, vendor_dir, cache_dir, pkg, dest, opts, table, local, &summary)) {
            .installed => {
                summary.installed += 1;
                try notifiable.append(allocator, pkg);
            },
            .linked => {
                summary.linked += 1;
                try notifiable.append(allocator, pkg);
            },
            .reused => summary.reused += 1,
            .failed => {
                summary.failed += 1;
                continue;
            },
        }
        try placed.append(allocator, pkg);
    }

    if (opts.dry_run) return summary;

    // Launchers come after placement, so every target script is on disk, and
    // before the autoloader is generated, because a launcher requires it.
    for (placed.items) |pkg| {
        for (pkg.bin) |rel| {
            const package_dir = try destinationOf(allocator, lay, rules, pkg);
            binaries.installWith(allocator, io, lay, package_dir, rel, .{
                .compat = cfg.binCompat(),
            }) catch |e| switch (e) {
                // These five are Composer's own skip paths, and `bin.zig` has
                // already named the bin and given Composer's reason for each.
                // A second, vaguer line here reads as a different failure.
                error.UnsafeBinPath,
                error.UnrepresentableInBatchProxy,
                error.BinNotFound,
                error.BinIsDirectory,
                error.BinOutsidePackage,
                => continue,
                else => {
                    prompt.warn(std.fmt.allocPrint(
                        allocator,
                        "{s}: could not create {s}/{s}",
                        .{ pkg.name, summary.bin_label, std.fs.path.basename(rel) },
                    ) catch pkg.name);
                    continue;
                },
            };
            summary.binaries += 1;
        }
    }

    // Record what each directory now holds, so the next run can skip it.
    {
        var recorded: std.ArrayList(stamps.Stamp) = .empty;
        for (placed.items) |pkg| {
            if (!stampable(pkg.dist.kind)) continue;
            const reference = effectiveReference(pkg);
            if (reference.len == 0) continue;
            try recorded.append(allocator, .{ .name = pkg.name, .reference = reference });
        }
        stamps.write(allocator, io, cache_dir, vendor_dir, recorded.items);
    }

    try writeInstalled(allocator, io, env, lay, rules, placed.items, opts.dev, opts);

    // `config.notify-on-install` — default TRUE. The repository that served a
    // package asked, in its own `packages.json`, to be told when one of its
    // packages is installed; that request rode into the lock as
    // `notification-url`, and until now it was recorded and never honoured.
    //
    // Before the autoloader, because `--no-autoloader` must not suppress it:
    // Composer notifies from `Installer::run`, after the install operations
    // and regardless of what the dump did.
    //
    // `flag()` rather than Composer's `(bool)` coercion is safe for this one
    // key: `Config::get` has no case for it and there is no
    // `COMPOSER_NOTIFY_ON_INSTALL`, so the value can only arrive as the JSON
    // boolean the schema requires.
    if (cfg.flag("notify-on-install", true)) {
        notifyInstalls(allocator, io, notifiable.items);
    }

    // `--ignore-platform-reqs` suppresses the GENERATED check as well as the
    // one this command runs. Composer does the same, and the reason is that
    // the file is not a report — it is code the application executes on every
    // request. Writing a check the operator has just said does not apply
    // produces a tree that installs and then refuses to boot.
    const check_platform = !opts.ignore_platform.all and
        checksPlatform(allocator, declared, placed.items);
    if (check_platform) {
        try writePlatformCheck(allocator, io, lay, declared, placed.items, opts.ignore_platform);
    } else {
        const stale = try std.fs.path.join(allocator, &.{ vendor_dir, "composer", "platform_check.php" });
        Dir.cwd().deleteFile(io, stale) catch {};
    }

    // Read once and used twice: the plugin host is handed the package set, and
    // the autoload planner is built from it. `target-dir` is reconciled by the
    // planner, not here — the installed.json this run just wrote carries the
    // key, and `autoload.plan` strips it once.
    const installed = manifest.readInstalled(allocator, io, vendor_dir) catch &.{};

    // The dump, as a value rather than as straight-line code.
    //
    // A plugin may rewrite the root package's `autoload` from `activate()` or
    // from a `pre-autoload-dump` handler, and the host must still see
    // `post-autoload-dump` afterwards with the same plugin objects. That needs
    // the dump to happen INSIDE the host's lifetime, so it is packaged here and
    // triggered by the host through the bridge. With no plugins to run, the
    // caller performs it directly a few lines down; either way it happens once.
    var dumper: Dumper = .{
        .allocator = allocator,
        .io = io,
        .env = env,
        .lay = lay,
        .cfg = cfg,
        .opts = opts,
        .declared = declared,
        .installed = installed,
        .vendor_dir = vendor_dir,
        .root_dir = root_dir,
        .content_hash = lock.content_hash,
        .check_platform = check_platform,
        .skip = opts.skip_autoloader,
    };

    // Composer plugins. After the tree is placed and installed.json is written,
    // because a plugin is loaded out of the tree; before the autoloader, because
    // what a plugin changes has to be what gets dumped.
    if (!opts.dry_run and !opts.no_plugins) {
        const verdict = try runPlugins(allocator, io, env, cache_dir, lay, cfg, declared, installed, root_dir, opts, &dumper);
        if (verdict != 0) {
            summary.exit_code = verdict;
            summary.refused = !dumper.done;
            return summary;
        }
    }

    // `--no-autoloader`: the tree is placed and recorded, and nothing is
    // generated. A caller that dumps for itself afterwards asks for this.
    // Checked AFTER the plugins, because composer runs them either way.
    if (opts.skip_autoloader) return summary;

    if (!dumper.done) try dumper.dump(null);
    if (dumper.refusal) |msg| {
        prompt.blank();
        prompt.err(msg);
        return Summary{ .refused = true, .exit_code = 1 };
    }
    summary.runtime = dumper.runtime;
    if (summary.runtime == .failed) runtime.reportFailure();

    // Composer returns ERROR_PSR_AUTOLOAD_VIOLATION straight after the dump
    // (Installer.php:402), so post-autoload-dump has already run and
    // post-install-cmd, which fires later in Installer::run, does not.
    if (opts.enforce_strict_psr and cfg.strictPsrAutoloader()) {
        const verdict = try strictPsrVerdict(allocator, io, lay, dumper.plan.?, vendor_dir);
        if (verdict != 0) {
            summary.exit_code = verdict;
            return summary;
        }
    }
    // A non-zero exit is reported through the summary rather than thrown away:
    // a failed hook means the project is not ready, even though every package
    // is in place.
    //
    // `post-update-cmd` on an update and `post-install-cmd` otherwise, and
    // HERE rather than in `resolve` — Composer dispatches it at the very end of
    // `Installer::run`, after the autoloader is written, so a hook that reads
    // the generated autoloader finds one.
    const post = try scripts_mod.run(
        allocator,
        io,
        env,
        lay,
        if (opts.update) .post_update_cmd else .post_install_cmd,
        opts.scripts,
    );
    if (summary.exit_code == 0) summary.exit_code = if (dumper.script_exit != 0) dumper.script_exit else post;

    // `install --audit`. Composer runs this AFTER `post-install-cmd`
    // (`Installer.php` dispatches the script at 463 and reads the audit config
    // at 471), so it goes here rather than beside the gate above, and a hook
    // that fixed something is reflected in what the audit sees.
    //
    // On `install` the flag is BOTH switches: without it Composer does not
    // audit at all, and with it a finding returns `ERROR_AUDIT_FAILED` — 5.
    // `update`/`require`/`remove` audit through the resolver instead and never
    // set that code, which is why this block is install-only.
    if (opts.policy.audit and summary.exit_code == 0 and !summary.refused) {
        const found = advisory.audit(allocator, io, env, root_dir, .{
            .dev = opts.dev,
            .format = switch (opts.policy.audit_format) {
                .table => .table,
                .plain => .plain,
                .json => .json,
                .summary => .summary,
            },
        }) catch |e| blk: {
            // Composer catches TransportException here and prints "Failed to
            // audit installed packages" WITHOUT failing the install: an audit
            // that could not reach its source has found nothing, and must not
            // be reported as a clean bill of health either.
            prompt.err(try std.fmt.allocPrint(
                allocator,
                "Failed to audit installed packages ({s}). The install itself completed.",
                .{@errorName(e)},
            ));
            break :blk 0;
        };
        if (found != 0) summary.exit_code = 5;
    }

    return summary;
}

// ── the autoloader dump, as a step the plugin host can trigger ───────────────

/// Everything `autoload.plan`, `autoload.write` and `runtime.generate` need,
/// plus the two results the caller reads back.
///
/// This is a struct and not a closure because Zig has none, and because the
/// dump has to be callable from two places: from `install.run` directly when
/// there are no plugins, and from inside `bridge.dispatch` when a plugin host
/// asks for it. The second is why `declared` is a FIELD — a plugin's
/// `setAutoload` lands on it before the plan is built.
const Dumper = struct {
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    lay: layout.Layout,
    cfg: settings.Settings,
    opts: Options,
    /// The ROOT manifest, which a plugin may change.
    declared: manifest.Manifest,
    installed: []const manifest.Manifest,
    vendor_dir: []const u8,
    root_dir: []const u8,
    content_hash: []const u8,
    check_platform: bool,
    /// `--no-autoloader`: answer the host and write nothing.
    skip: bool,

    done: bool = false,
    /// A shape Composer refuses. The caller turns this into exit 1.
    refusal: ?[]const u8 = null,
    runtime: runtime.Status = .generated,
    /// Kept so `--strict-psr-autoloader` can be judged against the plan that
    /// was actually written.
    plan: ?autoload.Plan = null,
    /// The exit status of `post-autoload-dump`.
    script_exit: u8 = 0,

    /// Dump the autoloader. Idempotent through `done`.
    ///
    /// `ctx` is the live bridge context when a plugin host asked for this, and
    /// null when `install.run` is doing it itself. The root package's autoload
    /// and extra are taken off it — recording them and dumping the old values
    /// is precisely the "parsed and not honoured" failure this project ranks
    /// worst, and it is the reason the dump happens here rather than earlier.
    fn dump(self: *Dumper, ctx: ?*bridge.Context) !void {
        if (self.done) return;
        self.done = true;
        if (self.skip) return;

        if (ctx) |c| try self.applyRootChanges(c);

        if (try autoload.psrRefusal(self.allocator, self.installed)) |msg| {
            self.refusal = msg;
            return;
        }
        const plan = try autoload.plan(self.allocator, self.io, self.lay, self.declared, self.installed, .{
            .dev = self.opts.dev,
            .optimize = self.opts.optimize or self.cfg.optimizeAutoloader(),
            .suffix = self.cfg.autoloaderSuffix(),
            .lock_name = try rootfile.lockName(self.allocator, self.env),
        });
        // The planner refuses a shape Composer refuses — a psr-4 root on a
        // target-dir package, a classmap entry naming a directory that is not
        // there. Refusing BEFORE `pre-autoload-dump` runs is the point:
        // Composer fails `dump-autoload` outright, so a hook must not see a
        // half-state.
        if (plan.refusal) |msg| {
            self.refusal = msg;
            return;
        }
        self.plan = plan;

        // Composer's AutoloadGenerator reports ambiguity from whichever command
        // called it, `install` included — always with the duplicates filter on,
        // because only `dump-autoload` declares `--strict-ambiguous`.
        const amb_classes = try ambiguity.filterClasses(self.allocator, plan.ambiguous, false);
        const amb_folders = try ambiguity.folders(self.allocator, plan.class_paths, false);
        for (try ambiguity.report(self.allocator, amb_classes, amb_folders)) |line| prompt.warn(line);

        _ = try scripts_mod.run(self.allocator, self.io, self.env, self.lay, .pre_autoload_dump, self.opts.scripts);
        try autoload.write(self.allocator, self.io, self.vendor_dir, plan);

        // The loader is written LAST, because only now is it known which
        // conditional blocks it needs: whether this project has
        // `autoload.files`, whether a platform check was written, whether any
        // package declared an include path. Copying a donor's loader and
        // editing it afterwards is what this replaces — see runtime.zig.
        self.runtime = runtime.generate(self.allocator, self.io, self.vendor_dir, .{
            .suffix = plan.hash,
            .check_platform = self.check_platform,
            .has_files = plan.files.len > 0,
            .has_include_paths = plan.include_paths.len > 0,
            .classmap_authoritative = self.opts.classmap_authoritative or self.cfg.classmapAuthoritative(),
            .apcu_prefix = apcuPrefixOf(self.allocator, self.opts, self.cfg, self.content_hash, self.root_dir),
            .use_include_path = self.cfg.useIncludePath(),
            .prepend = self.cfg.prependAutoloader(),
            .target_loader = plan.root_target,
        });

        self.script_exit = try scripts_mod.run(self.allocator, self.io, self.env, self.lay, .post_autoload_dump, self.opts.scripts);
    }

    /// `setAutoload`, `setDevAutoload` and `setExtra`, applied to the in-memory
    /// root before the plan is built.
    ///
    /// `extra` is applied and its LIMIT stated: `extra.installer-paths` decides
    /// where packages are placed, and by the time a plugin runs here they are
    /// already placed. So a plugin setting it changes what later readers of the
    /// root see and moves nothing. Composer does not have that limit, because
    /// it activates plugins in an earlier transaction; it is a declared
    /// divergence, not an oversight.
    fn applyRootChanges(self: *Dumper, ctx: *bridge.Context) !void {
        if (ctx.root_autoload) |v| {
            self.declared.autoload = manifest.autoloadOf(self.allocator, v) catch self.declared.autoload;
        }
        if (ctx.root_dev_autoload) |v| {
            self.declared.autoload_dev = manifest.autoloadOf(self.allocator, v) catch self.declared.autoload_dev;
        }
        if (ctx.root_extra) |v| {
            if (v == .object) self.declared.plugin_class = switch (v.object.get("class") orelse std.json.Value{ .null = {} }) {
                .string => |one| one,
                else => self.declared.plugin_class,
            };
        }
    }

    /// The bridge's erased entry point.
    fn fromBridge(state: *anyopaque, ctx: *bridge.Context) anyerror!void {
        const self: *Dumper = @ptrCast(@alignCast(state));
        self.dump(ctx) catch |e| {
            ctx.dump_refusal = try std.fmt.allocPrint(
                self.allocator,
                "ppkg could not dump the autoloader: {s}",
                .{@errorName(e)},
            );
            return e;
        };
        if (self.refusal) |msg| ctx.dump_refusal = msg;
    }

    fn asDump(self: *Dumper) bridge.Dump {
        return .{ .state = self, .call = &fromBridge };
    }
};

// ── composer plugins ─────────────────────────────────────────────────────────

/// Run every plugin this project allows. Returns the exit status: 0 to carry on.
///
/// The refusals are LOUD and they stop the run. A plugin that composer would
/// have run and this cannot is a tree missing whatever the plugin writes —
/// patched files, a generated config, a registered coding standard — and the
/// tree gives no sign of it. `--ignore-unsupported` is the way past, and it
/// says what is being accepted.
fn runPlugins(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    cache_dir: []const u8,
    lay: layout.Layout,
    cfg: settings.Settings,
    declared: manifest.Manifest,
    installed: []const manifest.Manifest,
    root_dir: []const u8,
    opts: Options,
    dumper: *Dumper,
) !u8 {
    if (installed.len == 0) return 0;

    // Cheap pre-check: no `composer-plugin` in the tree means no interpreter is
    // started and no preflight runs. Most projects take this branch.
    var any = false;
    for (installed) |pkg| {
        if (std.mem.eql(u8, pkg.kind, "composer-plugin")) any = true;
    }
    if (!any) return 0;

    const root_json = rootJsonOf(allocator, io, env, root_dir) orelse std.json.Value{ .null = {} };
    const php = pluginrun.phpBinary(env);

    const decision = pluginrun.decide(allocator, io, env, php, lay, root_json, installed) catch |e| switch (e) {
        pluginrun.Error.NoInterpreter => {
            prompt.blank();
            prompt.err("This project has composer plugins to run and no PHP interpreter could be started. Set $HKM_PHP to one, or install php.");
            return 1;
        },
        else => return e,
    };

    if (decision.refusals.len > 0) {
        prompt.blank();
        for (decision.refusals) |r| {
            prompt.err(try std.fmt.allocPrint(allocator, "{s} — {s}", .{ r.name, r.detail }));
        }
        if (!opts.ignore_unsupported) {
            prompt.note("Pass --ignore-unsupported to install anyway, knowing the tree will be missing what these plugins would have written.");
            return 1;
        }
        prompt.warn("--ignore-unsupported: continuing with the plugins above NOT run.");
    }

    if (decision.approved.len == 0) return 0;

    // Where every package ended up, which only this run knows. Composer answers
    // `getInstallPath` from its installation manager; a plugin that computes
    // `vendor/<name>` itself is wrong for anything `extra.installer-paths`
    // moved, so the map is the answer and there is no fallback.
    var paths: std.StringHashMap([]const u8) = .init(allocator);
    for (installed) |pkg| {
        if (pkg.install_path.len == 0) continue;
        try paths.put(pkg.name, try layout.shortestPath(
            allocator,
            lay.root,
            try std.fs.path.resolve(allocator, &.{ lay.vendor, "composer", pkg.install_path }),
            true,
        ));
    }

    var handles: constraint.Handles = .init(allocator);
    defer handles.deinit();

    const events = pluginrun.eventsFor(opts.update);
    const result = pluginrun.runHost(allocator, io, env, cache_dir, lay, cfg, &paths, &handles, .{
        .dev = opts.dev,
        .verbose = opts.verbose,
        .debug = opts.trace,
        .root_json = root_json,
        .installed_json = manifest.readInstalledJson(allocator, io, lay.vendor) catch std.json.Value{ .null = {} },
        .approved = decision.approved,
        .events = events,
        // With `--no-autoloader` the host still runs, and `host.dump` is
        // answered by a `Dumper` whose `skip` is set: the event sequence is the
        // same, and nothing is written.
        .dump_after = "pre-autoload-dump",
    }, dumper.asDump()) catch |e| switch (e) {
        pluginrun.Error.NoInterpreter => {
            prompt.blank();
            prompt.err("The composer plugin host could not be started. Set $HKM_PHP to a php interpreter.");
            return 1;
        },
        else => return e,
    };

    if (result.outcome.failure) |f| {
        prompt.blank();
        prompt.err(try std.fmt.allocPrint(
            allocator,
            "{s} failed at {s}: {s}",
            .{ f.plugin orelse "a composer plugin", f.stage, f.message },
        ));
        prompt.note("The tree is placed but plugin-incomplete: whatever this plugin writes is missing.");
        return 1;
    }

    for (result.outcome.activated) |p| {
        prompt.item(p.name, p.class);
    }
    if (result.outcome.unraised.len > 0) {
        // Not swallowed: a handler registered for an event nothing raises is a
        // plugin that loads cleanly and does nothing, which looks like success.
        prompt.warn(try std.fmt.allocPrint(
            allocator,
            "{d} subscribed event(s) are not raised here: {s}. Those handlers did not run.",
            .{ result.outcome.unraised.len, try util.joinList(allocator, result.outcome.unraised) },
        ));
    }
    _ = declared;
    return 0;
}

/// The root manifest as raw json — what a plugin is shown as the root package.
fn rootJsonOf(allocator: std.mem.Allocator, io: Io, env: *EnvMap, root_dir: []const u8) ?std.json.Value {
    const path = rootfile.manifestPath(allocator, env, root_dir) catch return null;
    const body = Dir.cwd().readFileAlloc(io, path, allocator, .limited(8 * 1024 * 1024)) catch return null;
    return std.json.parseFromSliceLeaky(std.json.Value, allocator, body, .{}) catch null;
}

/// Whether `config.strict-psr-autoloader` asks for a check that only an
/// optimized autoloader can answer, which Composer refuses. Composer's condition
/// term for term: `$strict && !$optimize && !$authoritative`, where `$optimize`
/// is the flag or config `optimize-autoloader`, and `$authoritative` the flag or
/// config `classmap-authoritative` (InstallCommand.php:120-125). The config side
/// of both is read through the accessors, which is the same two keys.
pub fn strictPsrNeedsOptimize(cfg: settings.Settings, optimize: bool, authoritative: bool) bool {
    if (!cfg.strictPsrAutoloader()) return false;
    return !(optimize or authoritative or cfg.optimizeAutoloader() or cfg.classmapAuthoritative());
}

/// The exit code `config.strict-psr-autoloader` makes of a finished dump: 6 when
/// a class sits where its psr-4 rule cannot load it (Composer's
/// ERROR_PSR_AUTOLOAD_VIOLATION), 1 when a rule's folder cannot be read, 0
/// otherwise. The lines are the ones `ppkg autoload --strict-psr` prints, so the
/// two commands answer the same question in the same words.
fn strictPsrVerdict(
    allocator: std.mem.Allocator,
    io: Io,
    lay: layout.Layout,
    plan: autoload.Plan,
    vendor_dir: []const u8,
) !u8 {
    const psr = try autoload.strictPsrScan(allocator, io, plan, lay.root, vendor_dir);
    if (psr.unreadable) |f| {
        prompt.err(try std.fmt.allocPrint(
            allocator,
            "Could not read {s} \"{s}\" for --strict-psr: {s}.",
            .{ if (f.is_file) "file" else "folder", f.path, @errorName(f.err) },
        ));
        return 1;
    }
    if (psr.violations.len == 0) return 0;
    for (psr.violations) |v| {
        prompt.err(try std.fmt.allocPrint(
            allocator,
            "Class {s} located in {s} does not comply with psr-4 autoloading standard (rule: {s} => {s}).",
            .{ v.fqcn, lay.label(allocator, v.path), v.prefix, lay.label(allocator, v.dir) },
        ));
    }
    prompt.warn(try std.fmt.allocPrint(
        allocator,
        "{d} class(es) cannot be loaded by the psr-4 rule that claims them.",
        .{psr.violations.len},
    ));
    return 6;
}

test "strict-psr-autoloader without an optimized autoloader is refused, by Composer's own condition" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const Case = struct { cfg: []const u8, optimize: bool, authoritative: bool, refused: bool };
    const rows = [_]Case{
        // The key alone: Composer exits 1 (measured, `strict-psr-autoloader` true, no -o).
        .{ .cfg = "{\"strict-psr-autoloader\": true}", .optimize = false, .authoritative = false, .refused = true },
        // The flag on the command line satisfies it.
        .{ .cfg = "{\"strict-psr-autoloader\": true}", .optimize = true, .authoritative = false, .refused = false },
        .{ .cfg = "{\"strict-psr-autoloader\": true}", .optimize = false, .authoritative = true, .refused = false },
        // Each of the other two config keys satisfies it on its own.
        .{ .cfg = "{\"strict-psr-autoloader\": true, \"optimize-autoloader\": true}", .optimize = false, .authoritative = false, .refused = false },
        .{ .cfg = "{\"strict-psr-autoloader\": true, \"classmap-authoritative\": true}", .optimize = false, .authoritative = false, .refused = false },
        // Off is never refused, whatever else is set.
        .{ .cfg = "{\"strict-psr-autoloader\": false}", .optimize = false, .authoritative = false, .refused = false },
        .{ .cfg = "{}", .optimize = false, .authoritative = false, .refused = false },
    };
    for (rows) |row| {
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, row.cfg, .{});
        const cfg = settings.fromManifest(a, .{ .config_raw = parsed.object });
        try std.testing.expectEqual(row.refused, strictPsrNeedsOptimize(cfg, row.optimize, row.authoritative));
    }
}

/// Put one package where it belongs.
/// `config.policy` in the install scope: the lists `composer install` blocks
/// on (`ListPolicyConfig::shouldBlock('install')`), checked against every
/// locked package before anything is written.
///
/// Advisories, abandonment and cooldown are update-time in Composer and are not
/// consulted here. Refuses by RETURNING AN ERROR rather than a refused Summary:
/// cli.zig's install command does not read `Summary.refused`, so a refused
/// Summary prints "vendor/ is up to date" and exits 0.
fn enforcePolicy(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    cache_dir: []const u8,
    declared: manifest.Manifest,
    cfg: settings.Settings,
    packages: []const lockfile.Package,
    opts: Options,
) !void {
    const base = policy.fromSettings(allocator, cfg, env) catch {
        prompt.blank();
        prompt.err(try std.fmt.allocPrint(
            allocator,
            "config.policy cannot be read: {s}. It is refused rather than skipped — a security policy that fails to parse must not become no policy at all.",
            .{policy.refusal},
        ));
        return error.PolicyRefused;
    };
    const gate = policy.Gate{
        .config = opts.policy.apply(base, env),
        .now = policy.nowSeconds(io),
        .scope = .install,
        .allocator = allocator,
    };
    if (!gate.blocksAnything()) return;

    if (gate.config.malware.blocksIn(.install)) {
        if (try policy.packageFilterRefusal(allocator, declared.repositories)) |why| {
            prompt.blank();
            prompt.err(why);
            return error.PolicyRefused;
        }
    }
    const repos = try policy.installRepos(allocator, declared.repositories);
    const locked = try allocator.alloc(policy.Pkg, packages.len);
    for (packages, locked) |pkg, *out| out.* = .{ .name = pkg.name, .version = pkg.version };
    const lists = try policy.loadInstall(allocator, io, cache_dir, gate, repos, locked);
    if (lists.refusal.len > 0) {
        prompt.blank();
        prompt.err(lists.refusal);
        return error.PolicyRefused;
    }

    // Composer's wording for a repository it tolerated, so both tools say the
    // same thing about a gap in the data.
    if (lists.unreachable_repos.len > 0) {
        prompt.warn("Filter list data could not be fetched from some sources (ignored per policy.ignore-unreachable); matches may be incomplete:");
        for (lists.unreachable_repos) |label| prompt.muted(try std.fmt.allocPrint(allocator, "  - {s}", .{label}));
    }

    // The same vocabulary as update's `policy` line.
    prompt.item("policy", try policy.scopeSummary(allocator, gate));

    var blocked: std.ArrayList(policy.Removal) = .empty;
    for (packages) |pkg| {
        if (policy.installBlock(lists, pkg.name, pkg.version)) |r| try blocked.append(allocator, r);
    }
    if (blocked.items.len == 0) return;

    const lname = try rootfile.lockName(allocator, env);
    prompt.blank();
    prompt.err(try std.fmt.allocPrint(
        allocator,
        "{d} locked package(s) are refused by config.policy. Nothing was installed and {s} was not changed.",
        .{ blocked.items.len, lname },
    ));
    for (blocked.items) |r| {
        // "is in the lock" and "was refused" are two claims, and only the second
        // is what this line says. The version is in the lock; it is not usable.
        prompt.muted(try std.fmt.allocPrint(
            allocator,
            "    {s} {s} is in the lock, but it {s}.",
            .{ r.name, r.version, try r.describe(allocator) },
        ));
        const remedy = r.remedy();
        if (remedy.len > 0) prompt.muted(try std.fmt.allocPrint(allocator, "      {s}", .{remedy}));
        prompt.muted(try std.fmt.allocPrint(
            allocator,
            "      To install it anyway, set {s} to false, or set COMPOSER_NO_BLOCKING=1 for one run.",
            .{try r.offSwitch(allocator)},
        ));
    }
    return error.PolicyRefused;
}

fn place(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    vendor_dir: []const u8,
    cache_dir: []const u8,
    pkg: lockfile.Package,
    dest: []const u8,
    opts: Options,
    table: stamps.Table,
    tree: localrepo.Tree,
    summary: *Summary,
) Placement {
    // A path repository is a link to a directory in this project, not a
    // download — see archive.linkTo for why it must stay a link. Unless the
    // operator asked for a copy, which changes the tree and so is decided here
    // rather than inside the linker.
    if (pkg.dist.kind == .path) {
        const target = util.resolveRepoPath(allocator, root_dir, pkg.dist.url) catch return .failed;
        switch (pathStrategy(env, pkg)) {
            .symlink => {
                if (opts.dry_run) return .linked;
                archive.linkTo(allocator, io, dest, target, vendor_dir, pathRelative(pkg)) catch return .failed;
                return .linked;
            },
            .mirror => {
                if (opts.dry_run) return .installed;
                mirrorPathRepo(allocator, io, target, dest) catch {
                    prompt.warn(std.fmt.allocPrint(
                        allocator,
                        "{s}: {s} could not be copied into place",
                        .{ pkg.name, pkg.dist.url },
                    ) catch pkg.name);
                    return .failed;
                };
                // Counted as an install, not a link, because that is what it
                // is: a copy that does not track the directory it came from.
                return .installed;
            },
        }
    }

    // Which of the two forms to take. A package usually publishes both, and
    // the choice is the operator's: `preferred-install` in config, or
    // `--prefer-source` / `--prefer-dist` for one run.
    //
    // What "source" means here is a tree built from the repository at the
    // locked reference rather than from a published archive. It is NOT a
    // working copy: no `.git` is left behind, because a vendor directory with
    // live VCS metadata in it is a tree that `git status` reports on and that
    // a deployment can silently carry uncommitted changes through. A caller
    // who wants a checkout to hack on wants `git clone`, not an install.
    const want_source = opts.prefer == .source or
        (opts.prefer == null and opts.preference(pkg.name) == .source);

    if (want_source and pkg.source.installable() and pkg.dist.kind != .path) {
        if (!opts.force and alreadyInstalled(allocator, io, table, tree, dest, pkg)) return .reused;
        if (opts.dry_run) return .installed;
        return placeFromSource(allocator, io, env, cache_dir, pkg, dest, true);
    }

    // No dist at all, but a git source: the package's repository publishes no
    // downloadable archive, which is what every non-GitHub `vcs` repository and
    // most `package` repositories look like. Composer installs these from a
    // clone; this builds the same tree with `git archive` off a bare mirror, so
    // no `.git` lands in vendor and the bytes go through the same extractor —
    // and the same traversal checks — as a downloaded one.
    if (pkg.dist.kind == .none and pkg.source.installable()) {
        if (!opts.force and alreadyInstalled(allocator, io, table, tree, dest, pkg)) return .reused;
        if (opts.dry_run) return .installed;
        return placeFromSource(allocator, io, env, cache_dir, pkg, dest, false);
    }

    if (pkg.dist.kind != .zip and pkg.dist.kind != .tar) {
        prompt.warn(std.fmt.allocPrint(
            allocator,
            "{s}: the lock records neither a zip/tar distribution nor a git source",
            .{pkg.name},
        ) catch pkg.name);
        return .failed;
    }

    if (!opts.force and alreadyInstalled(allocator, io, table, tree, dest, pkg)) return .reused;
    if (opts.dry_run) return .installed;

    // A local file — an `artifact` repository's zip, or one a `package`
    // repository points at by path. Nothing to download; unpack it where it is.
    if (localDist(pkg.dist.url)) |local| {
        const path = if (std.fs.path.isAbsolute(local))
            local
        else
            std.fs.path.join(allocator, &.{ root_dir, local }) catch return .failed;
        archive.unpackTo(allocator, io, path, dest) catch {
            prompt.warn(std.fmt.allocPrint(allocator, "{s}: could not be unpacked", .{pkg.name}) catch pkg.name);
            return .failed;
        };
        return .installed;
    }

    const key = distCacheKey(allocator, pkg) catch return .failed;
    const got = fetch.intoCache(allocator, io, cache_dir, pkg.dist.url, key, pkg.dist.shasum) catch |e| {
        // Each of these is a different problem with a different fix, and
        // "download failed" for all three sends the reader to check their
        // network when the answer is a policy flag or a corrupted mirror.
        prompt.warn(std.fmt.allocPrint(allocator, "{s}: {s}", .{
            pkg.name,
            switch (e) {
                error.NoChecksum => "the lock records no checksum for this dist, and --require-checksums was given",
                error.ChecksumMismatch => "the downloaded archive does not match the checksum in the lock",
                // Composer: "Failed to download <name> from dist: Network disabled,
                // request canceled: <url>". Named, because an operator who set the
                // variable needs to know the cache is short of this one dist, not
                // that their network is broken.
                fetch.Error.NetworkDisabled => "not in the cache, and COMPOSER_DISABLE_NETWORK is set so the dist was not downloaded",
                else => "download failed",
            },
        }) catch pkg.name);
        return .failed;
    };
    if (got.cached) summary.cached += 1;
    // Counted here as well as in the prefetch, for the packages that reach
    // placement without having gone through it — a single-package `reinstall`,
    // or anything the prefetch skipped.
    if (got.unverified) summary.unverified += 1;

    archive.unpackTo(allocator, io, got.path, dest) catch {
        prompt.warn(std.fmt.allocPrint(allocator, "{s}: could not be unpacked", .{pkg.name}) catch pkg.name);
        return .failed;
    };
    return .installed;
}

// ── path repositories: link or copy ───────────────────────────────────────────

/// The two things `PathDownloader` can do with a `path` repository.
const PathStrategy = enum { symlink, mirror };

/// Which of them, for this package.
///
/// `PathDownloader::computeAllowedStrategies`, in its order: symlink is the
/// default, `COMPOSER_MIRROR_PATH_REPOS` turns it into a copy for every path
/// repository in the project, and the repository's own `symlink` option — which
/// rides into the lock as `transport-options.symlink` — overrides both, in
/// either direction.
///
/// The environment variable is read with PHP's `(bool)` cast and NOT with this
/// package's `envIsTruthyIn`, because Composer applies the cast to the raw
/// string: `COMPOSER_MIRROR_PATH_REPOS=false` is a non-empty string that is not
/// `"0"`, so it MIRRORS. Recorded against composer 2.11.2 — `0` and the empty
/// value symlink; `false`, `1` and `yes` all mirror.
fn pathStrategy(env: *EnvMap, pkg: lockfile.Package) PathStrategy {
    var strategy: PathStrategy = .symlink;

    if (env.get("COMPOSER_MIRROR_PATH_REPOS")) |v| {
        if (v.len > 0 and !std.mem.eql(u8, v, "0")) strategy = .mirror;
    }

    if (transportOption(pkg, "symlink")) |symlink| {
        strategy = if (symlink) .symlink else .mirror;
    }
    return strategy;
}

/// One boolean from the lock's `transport-options` for a package.
///
/// Composer puts the repository entry's `options` object here, and for a `path`
/// repository that is where `symlink` and `relative` land — so the install can
/// honour a per-repository decision without re-reading `repositories`.
/// `$transportOptions['relative'] === true`, with Composer's default.
///
/// `getTransportOptions() + ['relative' => true]` fills the key only when it
/// is ABSENT, and the test that follows is identity against `true` — so a
/// present-but-not-boolean value (`"relative": "yes"`) takes the absolute
/// branch rather than the default. Collapsing the two into `orelse true`
/// would link relatively for a project whose lock says otherwise.
fn pathRelative(pkg: lockfile.Package) bool {
    if (pkg.raw != .object) return true;
    const opts = pkg.raw.object.get("transport-options") orelse return true;
    if (opts != .object) return true;
    const v = opts.object.get("relative") orelse return true;
    return v == .bool and v.bool;
}

fn transportOption(pkg: lockfile.Package, key: []const u8) ?bool {
    if (pkg.raw != .object) return null;
    const opts = pkg.raw.object.get("transport-options") orelse return null;
    if (opts != .object) return null;
    const v = opts.object.get(key) orelse return null;
    return switch (v) {
        .bool => |b| b,
        else => null,
    };
}

/// Composer's `ignoreVCS` list, from `Symfony\Component\Finder\Finder`.
///
/// Longer than the one `pack.zig` uses for archives, and verbatim on purpose:
/// a mirrored tree is compared against Composer's byte for byte, so a directory
/// it drops and this one keeps is a difference in the tree.
const finder_vcs_dirs = [_][]const u8{
    ".svn", "_svn", "CVS", "_darcs", ".arch-params", ".monotone", ".bzr", ".git", ".hg",
};

/// Copy a `path` repository into the vendor tree.
///
/// `ArchivableFilesFinder($realUrl, [])` + `SymfonyFilesystem::mirror`, which
/// is not a plain recursive copy:
///
///   * version-control directories are dropped (`Finder::ignoreVCS`);
///   * `.gitattributes` `export-ignore` rules are applied — and nothing else,
///     because `GitExcludeFilter` reads that file and only that file;
///   * an EMPTY directory is kept, because the finder yields it;
///   * a symlink is recreated with its own target verbatim, and one pointing
///     outside the source is dropped;
///   * file permissions come across, so a `bin/` script stays executable.
fn mirrorPathRepo(
    allocator: std.mem.Allocator,
    io: Io,
    source_abs: []const u8,
    dest: []const u8,
) !void {
    if (util.parentOf(dest)) |parent| try Dir.cwd().createDirPath(io, parent);
    // `$this->filesystem->removeDirectory($path)` — the previous contents go,
    // so a file deleted in the source does not survive in the copy.
    Dir.cwd().deleteTree(io, dest) catch {};

    var rules: std.ArrayList(pack.Rule) = .empty;
    if (std.fs.path.join(allocator, &.{ source_abs, ".gitattributes" }) catch null) |attrs| {
        if (Dir.cwd().readFileAlloc(io, attrs, allocator, .limited(1024 * 1024)) catch null) |body| {
            var lines = std.mem.splitScalar(u8, body, '\n');
            while (lines.next()) |raw| {
                if (exportIgnoreRule(raw)) |rule| {
                    // `pack.Rule` speaks the `!`-prefixed spelling that
                    // `BaseExcludeFilter` uses for a re-include, so the
                    // negative form is handed over as one.
                    const spec = if (rule.negate)
                        try std.fmt.allocPrint(allocator, "!{s}", .{rule.pattern})
                    else
                        rule.pattern;
                    if (pack.Rule.parse(allocator, spec) catch null) |r| try rules.append(allocator, r);
                }
            }
        }
    }

    try copyTree(allocator, io, source_abs, dest, "", rules.items);
}

/// What one `.gitattributes` line contributes, or null.
///
/// `GitExcludeFilter::parseGitAttributesLine`: a line is a rule only when it
/// splits into EXACTLY two whitespace-separated parts and the second is
/// `export-ignore` or `-export-ignore`. So `docs/ export-ignore linguist-docs`
/// is three parts and contributes NOTHING — not a guess at the first two.
fn exportIgnoreRule(line: []const u8) ?struct { pattern: []const u8, negate: bool } {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len == 0 or trimmed[0] == '#') return null;

    var parts = std.mem.tokenizeAny(u8, trimmed, " \t");
    const pattern = parts.next() orelse return null;
    const attribute = parts.next() orelse return null;
    if (parts.next() != null) return null;

    if (std.mem.eql(u8, attribute, "export-ignore")) return .{ .pattern = pattern, .negate = false };
    if (std.mem.eql(u8, attribute, "-export-ignore")) return .{ .pattern = pattern, .negate = true };
    return null;
}

fn copyTree(
    allocator: std.mem.Allocator,
    io: Io,
    source_root: []const u8,
    dest_root: []const u8,
    rel: []const u8,
    rules: []const pack.Rule,
) !void {
    const from = if (rel.len == 0) source_root else try std.fs.path.join(allocator, &.{ source_root, rel });
    const to = if (rel.len == 0) dest_root else try std.fs.path.join(allocator, &.{ dest_root, rel });
    try Dir.cwd().createDirPath(io, to);

    var dir = Dir.cwd().openDir(io, from, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var it = dir.iterate();
    while (it.next(io) catch null) |item| {
        if (item.kind == .directory and util.contains(&finder_vcs_dirs, item.name)) continue;

        const child_rel = if (rel.len == 0)
            try allocator.dupe(u8, item.name)
        else
            try std.fmt.allocPrint(allocator, "{s}/{s}", .{ rel, item.name });

        // The filters see a LEADING-SLASH path, which is what
        // `BaseExcludeFilter::filter` is given.
        const probe = try std.fmt.allocPrint(allocator, "/{s}", .{child_rel});
        if (excludedBy(rules, probe)) continue;

        const child_from = try std.fs.path.join(allocator, &.{ source_root, child_rel });
        const child_to = try std.fs.path.join(allocator, &.{ dest_root, child_rel });

        switch (item.kind) {
            .directory => try copyTree(allocator, io, source_root, dest_root, child_rel, rules),
            .sym_link => {
                var buf: [std.fs.max_path_bytes]u8 = undefined;
                const n = Dir.cwd().readLink(io, child_from, &buf) catch continue;
                const link_target = buf[0..n];
                // `$file->isLink() && strpos($realpath, $sources) !== 0` — a
                // link out of the package is skipped rather than followed,
                // so a mirror cannot drag in files from elsewhere.
                if (std.fs.path.isAbsolute(link_target) and
                    !std.mem.startsWith(u8, link_target, source_root)) continue;
                Dir.cwd().symLink(io, link_target, child_to, .{}) catch {};
            },
            .file => Dir.cwd().copyFile(child_from, Dir.cwd(), child_to, io, .{}) catch {},
            else => {},
        }
    }
}

fn excludedBy(rules: []const pack.Rule, path: []const u8) bool {
    var out = false;
    for (rules) |r| {
        if (r.matches(path)) out = !r.negate;
    }
    return out;
}

/// The Mercurial half of `placeFromSource`.
///
/// Same shape as git's — clone once into the cache, `hg archive` the changeset
/// into the same content-addressed store the downloads use, unpack — so a
/// re-install of the same reference costs no `hg` at all.
fn placeFromHg(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    cache_dir: []const u8,
    pkg: lockfile.Package,
    dest: []const u8,
) Placement {
    const clone = hg.mirror(allocator, io, env, cache_dir, pkg.source.url) catch {
        prompt.warn(std.fmt.allocPrint(
            allocator,
            "{s}: could not clone {s}",
            .{ pkg.name, pkg.source.url },
        ) catch pkg.name);
        return .failed;
    };

    const archive_path = cachedArchivePath(allocator, cache_dir, pkg) catch return .failed;
    if (!util.fileExists(io, archive_path)) {
        hg.archiveAt(allocator, io, env, clone, pkg.source.reference, archive_path) catch {
            prompt.warn(std.fmt.allocPrint(
                allocator,
                "{s}: {s} is not in the clone of {s}",
                .{ pkg.name, pkg.source.reference, pkg.source.url },
            ) catch pkg.name);
            return .failed;
        };
    }

    archive.unpackTo(allocator, io, archive_path, dest) catch {
        prompt.warn(std.fmt.allocPrint(allocator, "{s}: could not be unpacked", .{pkg.name}) catch pkg.name);
        return .failed;
    };

    // `hg archive` writes a `.hg_archival.txt` describing the archive itself.
    // It is Mercurial's metadata, not the package's — Composer's source install
    // has no such file — and leaving it would put a stray untracked file in
    // every vendor directory that came from a Mercurial repository.
    if (std.fs.path.join(allocator, &.{ dest, ".hg_archival.txt" }) catch null) |stray| {
        Dir.cwd().deleteFile(io, stray) catch {};
    }
    return .installed;
}

/// Where a source-built archive is cached.
fn cachedArchivePath(
    allocator: std.mem.Allocator,
    cache_dir: []const u8,
    pkg: lockfile.Package,
) ![]const u8 {
    return cachePathFor(allocator, cache_dir, try cacheKey(allocator, &.{
        pkg.name,
        pkg.source.url,
        pkg.source.reference,
    }));
}

/// The cache key for a package's DIST archive.
///
/// Keyed by the package NAME as well as by the reference and the URL, which is
/// the part that matters: `FileDownloader`'s key is
/// `$package->getName().'/'.sha1($url).'.'.$distType`, so two packages can
/// never read one another's entry. Keying on the reference alone — which this
/// did until the `test/parity/tree` fixture caught it — collides whenever two
/// packages declare the same reference string, and the collision installs ONE
/// package's archive under the OTHER's name. That is band 1 of R9 reached by a
/// cache hit, and `package` repositories (a hand-written reference), `svn`
/// (a revision number) and `artifact` repositories all produce short
/// references that repeat.
///
/// The URL is in the key for Composer's reason, and the reference as well as
/// the URL because this package's cache must also distinguish two commits of
/// one branch, whose zipball URL does not change.
fn distCacheKey(allocator: std.mem.Allocator, pkg: lockfile.Package) ![]const u8 {
    return cacheKey(allocator, &.{
        pkg.name,
        pkg.dist.url,
        if (pkg.dist.reference.len > 0) pkg.dist.reference else pkg.version,
    });
}

/// A stable hex digest of the parts, NUL-separated so that no concatenation of
/// one package's fields can spell another's.
fn cacheKey(allocator: std.mem.Allocator, parts: []const []const u8) ![]const u8 {
    var h = std.crypto.hash.Sha1.init(.{});
    for (parts) |part| {
        h.update(part);
        h.update(&.{0});
    }
    var digest: [20]u8 = undefined;
    h.final(&digest);
    return std.fmt.allocPrint(allocator, "{x}", .{&digest});
}

fn cachePathFor(
    allocator: std.mem.Allocator,
    cache_dir: []const u8,
    key: []const u8,
) ![]const u8 {
    // Two levels of fan-out, as `fetch.intoCache` does it, so a cache holding
    // both kinds of entry stays one shape.
    const shard = if (key.len >= 2) key[0..2] else "00";
    return std.fs.path.join(allocator, &.{
        cache_dir,
        shard,
        try std.fmt.allocPrint(allocator, "{s}.zip", .{key}),
    });
}

/// A dist URL that names a file on this machine rather than something to fetch.
fn localDist(url: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, url, "file://")) return url["file://".len..];
    if (std.mem.indexOf(u8, url, "://") != null) return null;
    if (url.len == 0) return null;
    return url;
}

fn placeFromSource(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    cache_dir: []const u8,
    pkg: lockfile.Package,
    dest: []const u8,
    /// Leave a working copy with its VCS metadata, rather than an export.
    ///
    /// True when the operator ASKED for a source install — that is what the
    /// request means. False when this is merely the only way to obtain the
    /// package (a `vcs` repository that publishes no archive), where an export
    /// is the smaller, cleaner tree and nothing was promised about `.git`.
    working_copy: bool,
) Placement {
    // Subversion has no archive verb and no local clone to make one from, so
    // it exports straight into place. `export` rather than `checkout` is what
    // keeps a `.svn` directory out of the vendor tree.
    if (pkg.source.isSvn()) {
        svn.exportTo(allocator, io, env, pkg.source.url, pkg.source.reference, dest) catch |e| {
            // Two different claims, and they send the reader to two different
            // places: one is the server or the path, the other is this
            // project's own `secure-http` / `secure-svn-domains` pair, which
            // no amount of retrying will get past.
            prompt.warn(switch (e) {
                svn.Error.InsecureUrl => std.fmt.allocPrint(
                    allocator,
                    "{s}: this project does not allow connections to {s} — add its host to config.secure-svn-domains, or turn off config.secure-http",
                    .{ pkg.name, pkg.source.url },
                ) catch pkg.name,
                else => std.fmt.allocPrint(
                    allocator,
                    "{s}: {s} could not be exported from {s}",
                    .{ pkg.name, pkg.source.reference, pkg.source.url },
                ) catch pkg.name,
            });
            return .failed;
        };
        return .installed;
    }

    if (pkg.source.isHg()) return placeFromHg(allocator, io, env, cache_dir, pkg, dest);

    const mirror = git.mirror(allocator, io, env, cache_dir, pkg.source.url) catch |err| {
        // Composer: "The required git reference for <name> is not in cache and
        // network is disabled, aborting". Said in its own words because "could
        // not mirror" would send the reader to look at git, the URL and their
        // credentials, none of which is the matter.
        prompt.warn(if (err == git.Error.NetworkDisabled)
            std.fmt.allocPrint(
                allocator,
                "{s}: the git reference this lock needs is not in the cache and COMPOSER_DISABLE_NETWORK is set, so {s} was not cloned",
                .{ pkg.name, pkg.source.url },
            ) catch pkg.name
        else
            std.fmt.allocPrint(
                allocator,
                "{s}: could not mirror {s}",
                .{ pkg.name, pkg.source.url },
            ) catch pkg.name);
        return .failed;
    };

    if (working_copy) {
        git.cloneWorkingCopy(allocator, io, env, mirror, pkg.source.url, pkg.source.reference, dest) catch {
            prompt.warn(std.fmt.allocPrint(
                allocator,
                "{s}: {s} could not be checked out from {s}",
                .{ pkg.name, pkg.source.reference, pkg.source.url },
            ) catch pkg.name);
            return .failed;
        };
        return .installed;
    }

    // Into the same content-addressed cache the downloads use, keyed by the
    // commit, so re-installing the same reference costs no git at all.
    const archive_path = cachedArchivePath(allocator, cache_dir, pkg) catch return .failed;

    if (!util.fileExists(io, archive_path)) {
        git.archiveAt(allocator, io, env, mirror, pkg.source.reference, archive_path) catch {
            prompt.warn(std.fmt.allocPrint(
                allocator,
                "{s}: {s} is not in the mirror of {s}",
                .{ pkg.name, pkg.source.reference, pkg.source.url },
            ) catch pkg.name);
            return .failed;
        };
    }

    archive.unpackTo(allocator, io, archive_path, dest) catch {
        prompt.warn(std.fmt.allocPrint(allocator, "{s}: could not be unpacked", .{pkg.name}) catch pkg.name);
        return .failed;
    };
    return .installed;
}

/// Download every archive this install still needs, in parallel.
///
/// Returns the number of bytes actually transferred. Packages already unpacked
/// at the locked reference are excluded, so a re-run of a current tree makes no
/// requests at all.
/// What a prefetch delivered: the bytes it moved, and how many archives this
/// lock needs cached. `--download-only` reports the second, because the cache is
/// the only thing that run produces.
const Prefetched = struct {
    bytes: usize = 0,
    archives: usize = 0,
    /// Packages whose dist is still not in the cache after the prefetch ran.
    ///
    /// `fetch.prefetch` swallows a failed download on purpose — the placement
    /// pass reports it, and that pass knows the package name. `--download-only`
    /// does not reach the placement pass, so without this a dead network would
    /// make it print its cache line and exit 0 having fetched nothing.
    missing: []const []const u8 = &.{},
};

fn prefetchAll(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    cache_dir: []const u8,
    packages: []const lockfile.Package,
) !Prefetched {
    var wants: std.ArrayList(fetch.Want) = .empty;
    // The package each want belongs to, kept in step with it: `fetch.Want`
    // carries no name, and a report that cannot name the package is a report
    // nobody can act on.
    var named: std.ArrayList([]const u8) = .empty;
    for (packages) |pkg| {
        if (pkg.dist.kind != .zip and pkg.dist.kind != .tar) continue;
        if (pkg.dist.url.len == 0) continue;
        // A file already on this machine, and a source-only package, are both
        // placed without a request; queueing them would spend a worker slot on
        // a download that cannot happen.
        if (localDist(pkg.dist.url) != null) continue;
        try named.append(allocator, pkg.name);
        try wants.append(allocator, .{
            .url = pkg.dist.url,
            // The same key `place` will look for, or the prefetch fills an
            // entry nothing reads and every package is downloaded twice.
            .key = try distCacheKey(allocator, pkg),
            .sha1 = pkg.dist.shasum,
        });
    }
    if (wants.items.len == 0) return .{};

    const bytes = fetch.prefetch(allocator, io, cache_dir, wants.items, fetch.workerCount(env), reportFetch);

    // One stat per archive, against the layout `fetch.cachedPath` owns. Cheap,
    // and the only way a caller that stops here can tell a warm cache from a
    // silent failure.
    var missing: std.ArrayList([]const u8) = .empty;
    for (wants.items, named.items) |want, name| {
        const path = fetch.cachedPath(allocator, cache_dir, want.key) catch continue;
        if (!util.fileExists(io, path)) try missing.append(allocator, name);
    }

    return .{ .bytes = bytes, .archives = wants.items.len, .missing = missing.items };
}

/// Progress from a worker thread.
///
/// Deliberately terse and count-only: several threads call this at once, and a
/// line naming the package would interleave with the others mid-word.
fn reportFetch(done: usize, total: usize, url: []const u8) void {
    _ = url;
    if (done == total or done % 10 == 0) {
        var buf: [64]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "  fetched {d}/{d}", .{ done, total }) catch return;
        prompt.muted(line);
    }
}

/// Is the right version already in place?
///
/// Two records have to agree, and a package is reused only when BOTH do:
///
///   * `installed.json` — Composer's own answer, and the one every other tool
///     reads. A row that differs from the lock on version or reference is an
///     `UpdateOperation` for Composer, so it is a re-place here;
///   * the stamp table — what a PREVIOUS ppkg install of this tree actually put
///     in the directory (`stamps.zig`). The narrower of the two, so the AND can
///     only ever re-place MORE than installed.json alone would: no package that
///     was re-placed before this check gained its first clause stops being
///     re-placed by it. Narrower because `writeInstalled` records every locked
///     package the run kept, placed or merely reused, while this records only
///     the ones it put there.
///
/// Not on the directory merely existing: a package left over from a different
/// lock is present and wrong, which is the case a bare `dirExists` check gets
/// backwards.
fn alreadyInstalled(
    allocator: std.mem.Allocator,
    io: Io,
    table: stamps.Table,
    local: localrepo.Tree,
    dest: []const u8,
    pkg: lockfile.Package,
) bool {
    if (!util.dirExists(Dir.cwd(), io, dest)) return false;
    const present = local.get(pkg.name) orelse return false;
    if (!present.same(localrepo.Present.fromObject(allocator, pkg.raw))) return false;
    return table.holds(pkg.name, effectiveReference(pkg));
}

/// The commit this package's directory should be holding.
///
/// The reference `installed.php` records, or null when there is none.
///
/// Deliberately NOT `effectiveReference`: that one falls back to the artifact
/// shasum so a replaced file is noticed, and the shasum is this package's own
/// bookkeeping — writing it into `installed.php` would report a checksum where
/// every reader expects a commit.
fn recordedReference(pkg: lockfile.Package) ?[]const u8 {
    if (pkg.dist.reference.len > 0) return pkg.dist.reference;
    if (pkg.source.reference.len > 0) return pkg.source.reference;
    return null;
}

/// Which of the two ways a package reached the disk.
///
/// Reported from what this run actually DID, not from what the lock offers: an
/// install that took the source path and then recorded `dist` describes a tree
/// that is not there, and `installed.json` is the file every other tool reads
/// to find out what is.
fn installationSourceOf(pkg: lockfile.Package, prefer: ?settings.Preference, cfg: ?settings.Settings) []const u8 {
    if (prefer == .source) return "source";
    if (prefer == null) {
        if (cfg) |c| {
            if (c.preferredInstall(pkg.name) == .source and pkg.source.installable()) return "source";
        }
    }
    if (pkg.dist.kind == .none and pkg.source.installable()) return "source";
    return "dist";
}

/// The dist reference when there is a dist, the source reference when there is
/// not. Without the fallback a source-installed package has no stamp, so every
/// run re-runs `git archive` for a tree that is already correct.
fn effectiveReference(pkg: lockfile.Package) []const u8 {
    if (pkg.dist.reference.len > 0) return pkg.dist.reference;
    if (pkg.source.reference.len > 0) return pkg.source.reference;
    // An artifact has neither — Composer records no reference for one — but it
    // does record a sha1, and that is exactly the "has this file changed"
    // question the stamp asks. Without it every install re-extracts every
    // artifact.
    return pkg.dist.shasum;
}

/// Is this package's placement worth recording?
///
/// A path repository is not: its directory is a SYMLINK into the user's own
/// source tree, which they edit — there is no reference for it to hold, and
/// `alreadyInstalled` is never consulted for one.
fn stampable(kind: lockfile.DistType) bool {
    return kind != .path;
}

// ── notify-on-install ─────────────────────────────────────────────────────────

/// Tell each repository that served a package that the package was installed.
///
/// `InstallationManager::notifyInstalls`, which has two shapes and picks
/// between them on the URL:
///
///   * a URL containing `%package%` gets ONE POST PER PACKAGE, the name
///     substituted in, `application/x-www-form-urlencoded`, body
///     `version=<pretty>&version_normalized=<normalised>`;
///   * every other URL gets ONE POST FOR THE WHOLE BATCH, `application/json`,
///     body `{"downloads":[{"name":…,"version":…}]}` where `version` is the
///     NORMALISED one — the batch form does not carry the pretty version at
///     all, and `name` is slash-escaped because `json_encode` escapes slashes
///     by default.
///
/// Composer adds a `downloaded` field per package for a packagist.org URL, from
/// the byte count `FileDownloader` recorded. That is NOT reproduced: the field
/// is a download size this package tracks per archive and not per package, and
/// packagist reads it as telemetry. The omission is reported rather than
/// guessed at, because sending `false` would claim every package came from the
/// cache.
///
/// Failures are silent, as Composer's `catch (\Exception $e) {}` around the
/// whole loop is: a repository that cannot be told about an install has not
/// made the install wrong.
fn notifyInstalls(allocator: std.mem.Allocator, io: Io, packages: []const lockfile.Package) void {
    const requests = notifications(allocator, packages) catch return;
    for (requests) |r| postNotification(allocator, io, r.url, r.content_type, r.body);
}

/// One POST the notification step will make.
const Notification = struct {
    url: []const u8,
    content_type: []const u8,
    body: []const u8,
};

/// Everything `notifyInstalls` would send, built without sending it.
///
/// Separate from the POST so the batching and the bodies can be asserted
/// against what composer 2.11.2 actually put on the wire, which was captured
/// from a local `php -S` — see `test/parity/tree/`.
fn notifications(
    allocator: std.mem.Allocator,
    packages: []const lockfile.Package,
) ![]const Notification {
    // Grouped by URL, in the order the packages were installed — Composer
    // keys `notifiablePackages[$url][$name]`, so one package appears once and
    // the insertion order is the install order.
    var urls: std.ArrayList([]const u8) = .empty;
    var groups: std.ArrayList(std.ArrayList(lockfile.Package)) = .empty;

    for (packages) |pkg| {
        const url = notificationUrlOf(pkg) orelse continue;
        var at: ?usize = null;
        for (urls.items, 0..) |seen, i| {
            if (std.mem.eql(u8, seen, url)) at = i;
        }
        if (at == null) {
            try urls.append(allocator, url);
            try groups.append(allocator, .empty);
            at = urls.items.len - 1;
        }
        // One entry per NAME: Composer's map is keyed by it, so a package
        // listed twice is notified once.
        var known = false;
        for (groups.items[at.?].items) |had| {
            if (std.mem.eql(u8, had.name, pkg.name)) known = true;
        }
        if (!known) try groups.items[at.?].append(allocator, pkg);
    }

    var out: std.ArrayList(Notification) = .empty;
    for (urls.items, groups.items) |url, group| {
        if (std.mem.indexOf(u8, url, "%package%") != null) {
            for (group.items) |pkg| {
                const normalised = lockfile.normalizeVersion(allocator, pkg.version) catch pkg.version;
                try out.append(allocator, .{
                    .url = try replaceAll(allocator, url, "%package%", pkg.name),
                    .content_type = "application/x-www-form-urlencoded",
                    .body = try std.fmt.allocPrint(
                        allocator,
                        "version={s}&version_normalized={s}",
                        .{ try urlEncode(allocator, pkg.version), try urlEncode(allocator, normalised) },
                    ),
                });
            }
            continue;
        }

        var downloads: std.json.Array = .init(allocator);
        for (group.items) |pkg| {
            var entry: std.json.ObjectMap = .empty;
            try entry.put(allocator, "name", .{ .string = pkg.name });
            try entry.put(allocator, "version", .{
                .string = lockfile.normalizeVersion(allocator, pkg.version) catch pkg.version,
            });
            try downloads.append(.{ .object = entry });
        }
        var root: std.json.ObjectMap = .empty;
        try root.put(allocator, "downloads", .{ .array = downloads });

        var body: std.ArrayList(u8) = .empty;
        try phpjson.encode(allocator, &body, .{ .object = root }, .{});
        try out.append(allocator, .{
            .url = url,
            .content_type = "application/json",
            .body = body.items,
        });
    }
    return out.toOwnedSlice(allocator);
}

/// The `notification-url` the lock recorded for a package.
///
/// It belongs to the REPOSITORY that served the package, not to the package —
/// see `docs/COMPOSER-PARITY.md` R2, where reading it as the package's own was
/// a recorded defect — and the lock is where that fact ends up.
fn notificationUrlOf(pkg: lockfile.Package) ?[]const u8 {
    if (pkg.raw != .object) return null;
    const v = pkg.raw.object.get("notification-url") orelse return null;
    return switch (v) {
        .string => |s| if (s.len == 0) null else s,
        else => null,
    };
}

/// One notification POST. Never retried, never allowed to fail the install.
///
/// NOT bounded by a timeout, and Composer's is: it passes `'timeout' => 6` for
/// the batch form and 3 for the per-package one. `std.http.Client.fetch` takes
/// no deadline, so an endpoint that accepts the connection and never answers
/// stalls an install whose tree is already complete. Stated here rather than
/// left to be discovered; the fix belongs beside the other transport settings
/// in `fetch.zig`, which already bounds the `curl` path with
/// `process_timeout`.
fn postNotification(
    allocator: std.mem.Allocator,
    io: Io,
    url: []const u8,
    content_type: []const u8,
    body: []const u8,
) void {
    // `secure-http` applies: the notification carries the project's dependency
    // list, which is not something to put on the wire in plaintext because a
    // repository asked for it.
    if (!fetch.allowedUrl(url)) return;

    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();

    var headers: std.ArrayList(std.http.Header) = .empty;
    headers.append(allocator, .{ .name = "user-agent", .value = "hkm-pkg" }) catch return;
    // A private repository's notification endpoint needs the same credential
    // its metadata did; `fetch.credentials` is already loaded by the caller.
    for (fetch.credentials.headersFor(allocator, url)) |h| {
        headers.append(allocator, .{ .name = h.name, .value = h.value }) catch return;
    }

    _ = client.fetch(.{
        .location = .{ .url = url },
        .method = .POST,
        .payload = body,
        .headers = .{ .content_type = .{ .override = content_type } },
        .extra_headers = headers.items,
    }) catch return;
}

/// `http_build_query` for one value: everything but the unreserved set is
/// percent-encoded, and a space is `+`.
fn urlEncode(allocator: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.') {
            try out.append(allocator, c);
        } else if (c == ' ') {
            try out.append(allocator, '+');
        } else {
            try out.print(allocator, "%{X:0>2}", .{c});
        }
    }
    return out.toOwnedSlice(allocator);
}

fn replaceAll(
    allocator: std.mem.Allocator,
    haystack: []const u8,
    needle: []const u8,
    with: []const u8,
) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = haystack;
    while (std.mem.indexOf(u8, rest, needle)) |at| {
        try out.appendSlice(allocator, rest[0..at]);
        try out.appendSlice(allocator, with);
        rest = rest[at + needle.len ..];
    }
    try out.appendSlice(allocator, rest);
    return out.toOwnedSlice(allocator);
}

// ── installed metadata ────────────────────────────────────────────────────────

/// Write `vendor/composer/installed.json` and `installed.php`.
fn writeInstalled(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    lay: layout.Layout,
    rules: []const installers.Rule,
    packages: []const lockfile.Package,
    dev: bool,
    opts: Options,
) !void {
    const vendor_dir = lay.vendor;
    const composer_dir = try std.fs.path.join(allocator, &.{ vendor_dir, "composer" });
    try Dir.cwd().createDirPath(io, composer_dir);

    try util.writeFileAtomic(
        io,
        try std.fs.path.join(allocator, &.{ composer_dir, "installed.json" }),
        try renderInstalledJson(allocator, lay, rules, packages, dev, opts),
    );
    try util.writeFileAtomic(
        io,
        try std.fs.path.join(allocator, &.{ composer_dir, "installed.php" }),
        try renderInstalledPhp(allocator, io, env, lay, rules, packages, dev),
    );
}

/// Write `<vendor>/composer/platform_check.php` from what was actually placed.
///
/// Generated rather than copied — see `platformcheck.zig` and `runtime.zig`.
/// Written even when there is nothing to check, because `autoload_real.php`
/// comes from a donor tree with the `require` line already in it: an absent
/// file would be a fatal error on every request, and a file that checks nothing
/// is exactly what a project with no platform requirements asked for.
fn writePlatformCheck(
    allocator: std.mem.Allocator,
    io: Io,
    lay: layout.Layout,
    declared: manifest.Manifest,
    packages: []const lockfile.Package,
    /// `--ignore-platform-req[s]`. Composer hands the same filter to its
    /// AutoloadGenerator, so an ignored requirement is left OUT of the
    /// generated file rather than written and then waived at runtime.
    ///
    /// Only the full-ignore form can act here. The `name+` form waives an
    /// UPPER bound, and `platformcheck.render` reads only php's LOWER bound and
    /// the extension names — it never emits an upper-bound test — so there is
    /// nothing for `+` to lift, and it is a no-op by construction rather than
    /// by omission.
    ignore: platform.Ignore,
) !void {
    var list: std.ArrayList(platformcheck.Package) = .empty;
    // The ROOT package is part of the check too: its own `"php": "^8.2"` is
    // usually the highest floor in the tree and the one the operator wrote.
    try list.append(allocator, .{
        .name = declared.name,
        .requires = try keptRequires(allocator, declared.require, ignore),
        .provides = declared.provide,
        .replaces = declared.replace,
    });
    for (packages) |pkg| {
        if (pkg.raw != .object) continue;
        const m = manifest.fromObject(allocator, pkg.raw.object) catch continue;
        try list.append(allocator, .{
            .name = pkg.name,
            .requires = try keptRequires(allocator, m.require, ignore),
            .provides = m.provide,
            .replaces = m.replace,
            .dev = pkg.dev,
        });
    }

    try writePlatformCheckFrom(allocator, io, lay, declared, list.items);
}

/// Render and write `platform_check.php` from an already-built package list.
///
/// Split out so `dump-autoload` can regenerate the file from the INSTALLED
/// tree, which is the repository Composer's own `dump-autoload` hands to its
/// generator. The caller has already applied `--ignore-platform-req[s]` to the
/// requirements in `list`.
pub fn writePlatformCheckFrom(
    allocator: std.mem.Allocator,
    io: Io,
    lay: layout.Layout,
    declared: manifest.Manifest,
    list: []const platformcheck.Package,
) !void {
    const mode = platformcheck.Mode.fromConfig(declared.config_platform_check);
    const path = try std.fs.path.join(allocator, &.{ lay.vendor, "composer", "platform_check.php" });

    // Nothing to check: Composer unlinks the file and drops the `require` from
    // `autoload_real.php`. `runtime.alignAutoloadReal` does the second half —
    // the two have to move together, or the tree fatals on a missing file.
    const body = (try platformcheck.render(allocator, list, mode)) orelse {
        Dir.cwd().deleteFile(io, path) catch {};
        return;
    };

    try util.writeFileAtomic(io, path, body);
}

/// The requirements that survive `--ignore-platform-req[s]`.
///
/// Non-platform requirements are never touched: the flag names itself after
/// "php & ext- packages" and waiving `symfony/console` would be a different,
/// much larger promise.
pub fn keptRequires(
    allocator: std.mem.Allocator,
    deps: []const manifest.Dep,
    ignore: platform.Ignore,
) ![]const manifest.Dep {
    if (!ignore.any()) return deps;
    var kept: std.ArrayList(manifest.Dep) = .empty;
    for (deps) |d| {
        if (manifest.isPlatformName(d.name) and ignore.covers(d.name)) continue;
        try kept.append(allocator, d);
    }
    return kept.toOwnedSlice(allocator);
}

/// Does this project have anything for `platform_check.php` to check?
/// The APCu prefix to bake into `autoload_real.php`, or null for no APCu.
///
/// Composer invents `bin2hex(random_bytes(10))` when APCu is on and no prefix
/// is configured. That is a fresh value on every dump, so `autoload_real.php`
/// changes on every run of a command that changed nothing — which defeats
/// `filePutContentsIfModified`, busts opcache, and shows up as a dirty file in
/// any deployment that diffs the tree.
///
/// The lock's content-hash is used instead: unique per project, stable across
/// runs of the same project, and different for two projects sharing an APCu
/// instance, which is the property the prefix exists for.
fn apcuPrefixOf(
    allocator: std.mem.Allocator,
    opts: Options,
    cfg: settings.Settings,
    content_hash: []const u8,
    root_dir: []const u8,
) ?[]const u8 {
    if (!opts.apcu and !cfg.apcuAutoloader()) return null;
    if (opts.apcu_prefix) |p| return p;
    if (cfg.apcuPrefix()) |p| return p;
    if (content_hash.len > 0) return content_hash;

    // No lock to derive from. The project's own path is the fallback: a fixed
    // string would collide between two projects sharing an APCu instance,
    // which is the one thing the prefix must not do.
    var digest: [16]u8 = undefined;
    var h = std.crypto.hash.Md5.init(.{});
    h.update(root_dir);
    h.final(&digest);
    return std.fmt.allocPrint(allocator, "{x}", .{&digest}) catch null;
}

fn checksPlatform(
    allocator: std.mem.Allocator,
    declared: manifest.Manifest,
    packages: []const lockfile.Package,
) bool {
    var list: std.ArrayList(platformcheck.Package) = .empty;
    list.append(allocator, .{
        .name = declared.name,
        .requires = declared.require,
        .provides = declared.provide,
        .replaces = declared.replace,
    }) catch return true;
    for (packages) |pkg| {
        if (pkg.raw != .object) continue;
        const m = manifest.fromObject(allocator, pkg.raw.object) catch continue;
        list.append(allocator, .{
            .name = pkg.name,
            .requires = m.require,
            .provides = m.provide,
            .replaces = m.replace,
            .dev = pkg.dev,
        }) catch return true;
    }
    const mode = platformcheck.Mode.fromConfig(declared.config_platform_check);
    const rendered = platformcheck.render(allocator, list.items, mode) catch return true;
    return rendered != null;
}

/// `installed.json` is the lock's package objects with three keys added.
///
/// Re-emitted from the ORIGINAL json value rather than from a struct, so every
/// field this tool does not model — authors, funding, support, extra — survives
/// into the installed metadata instead of being quietly dropped.
fn renderInstalledJson(
    allocator: std.mem.Allocator,
    lay: layout.Layout,
    rules: []const installers.Rule,
    packages: []const lockfile.Package,
    dev: bool,
    opts: Options,
) ![]const u8 {
    var pkg_items: std.ArrayList(std.json.Value) = .empty;
    var dev_names: std.ArrayList(std.json.Value) = .empty;

    for (packages) |pkg| {
        // The three keys the INSTALLER knows and the metadata does not. They go
        // through canonicaliseInstalled rather than being appended, because
        // Composer places them in the dumper's own sequence — `install-path`
        // last, but `version_normalized` third and `installation-source` in the
        // middle.
        const extras = [_]lockwrite.Extra{
            .{ .key = "version_normalized", .value = try lockfile.normalizeVersion(allocator, pkg.version) },
            // `source` when the package came from a clone, `dist` otherwise —
            // Composer records which one it actually used, and `installed.json`
            // is read back by tooling that reinstalls from it.
            .{ .key = "installation-source", .value = installationSourceOf(pkg, opts.prefer, opts.config_preference) },
            .{ .key = "install-path", .value = try installPathFor(allocator, lay, rules, pkg) },
        };
        const obj = try lockwrite.canonicaliseInstalled(allocator, pkg.raw, &extras);
        try pkg_items.append(allocator, .{ .object = obj });

        if (pkg.dev) try dev_names.append(allocator, .{ .string = pkg.name });
    }

    var root: std.json.ObjectMap = .empty;
    try root.put(allocator, "packages", .{ .array = .fromOwnedSlice(allocator, try pkg_items.toOwnedSlice(allocator)) });
    try root.put(allocator, "dev", .{ .bool = dev });
    try root.put(allocator, "dev-package-names", .{ .array = .fromOwnedSlice(allocator, try dev_names.toOwnedSlice(allocator)) });

    var out: std.ArrayList(u8) = .empty;
    try phpjson.encode(allocator, &out, .{ .object = root }, .{
        .escape_slashes = false,
        .escape_unicode = false,
        .pretty = true,
    });
    try out.append(allocator, '\n');
    return out.toOwnedSlice(allocator);
}

/// Where a package sits relative to `vendor/composer/`, the way Composer spells
/// it: `../guzzlehttp/guzzle`.
///
/// A PATH repository is no exception, which is easy to get wrong: it is
/// installed as a SYMLINK at `vendor/<name>`, and Composer records the link —
/// not the directory it points at. Recording the real location instead
/// (`../../modules/php-io-cli`) makes every generated autoload path for that
/// package resolve from inside `vendor/`, and its `files` bootstraps then fail
/// to open on the very first require.
/// `extra.installer-paths`, read from the project's own root manifest.
///
/// Read from the RAW json rather than from the parsed manifest because
/// `extra` is an arbitrary object that belongs to whichever tool declared it —
/// there is nothing for the manifest parser to usefully model.
fn installerRules(
    allocator: std.mem.Allocator,
    io: Io,
    env: ?*EnvMap,
    root_dir: []const u8,
) ![]const installers.Rule {
    const path = try rootfile.manifestPath(allocator, env, root_dir);
    const body = Dir.cwd().readFileAlloc(io, path, allocator, .limited(8 * 1024 * 1024)) catch return &.{};
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, body, .{}) catch return &.{};
    return installers.rulesOf(allocator, parsed);
}

/// Where a package's directory is, absolute.
fn destinationOf(
    allocator: std.mem.Allocator,
    lay: layout.Layout,
    rules: []const installers.Rule,
    pkg: lockfile.Package,
) ![]const u8 {
    if (rules.len > 0) {
        if (try installers.pathFor(allocator, rules, pkg.name, pkg.kind)) |custom| {
            // Relative to the PROJECT root, not to vendor: that is what the
            // declaration means, and it is how a package lands in `web/app/`.
            //
            // `target-dir` is deliberately NOT appended here. It belongs to
            // `LibraryInstaller::getInstallPath`, and a package matched by an
            // `installer-paths` rule is placed by `composer/installers`' own
            // installer, which overrides that method and does not re-apply it.
            return std.fs.path.join(allocator, &.{ lay.root, custom });
        }
    }
    const base = try std.fs.path.join(allocator, &.{ lay.vendor, pkg.name });
    const target = targetDirOf(allocator, pkg) orelse return base;
    return std.fs.path.join(allocator, &.{ base, target });
}

// ── target-dir ────────────────────────────────────────────────────────────────

/// `target-dir` — the legacy key that moves a package's files into a
/// SUBDIRECTORY of the directory named after it.
///
/// `LibraryInstaller::getInstallPath` is `vendor/<name>` plus this, and every
/// path the tree records — `install-path` in installed.json, `install_path` in
/// installed.php, the directory a binary's launcher points into — is that
/// longer path. A package that declares it and is installed without it unpacks
/// one directory too high, and nothing in it can be loaded.
///
/// Read from the lock's raw package object: `lock.Package` does not model the
/// key, and `installed.json` re-emits the raw object anyway, so there is one
/// place it has to be understood rather than two.
fn targetDirOf(allocator: std.mem.Allocator, pkg: lockfile.Package) ?[]const u8 {
    if (pkg.raw != .object) return null;
    const v = pkg.raw.object.get("target-dir") orelse return null;
    const raw = switch (v) {
        .string => |s| s,
        else => return null,
    };
    const normalised = manifest.normalizeTargetDir(allocator, raw) catch return null;
    // `LibraryInstaller::getInstallPath` appends it only when it is TRUTHY, and
    // PHP reads the strings "" and "0" as false: such a package installs into
    // `vendor/<name>` exactly as if the key were absent.
    return if (normalised.len == 0 or std.mem.eql(u8, normalised, "0")) null else normalised;
}

/// The `install-path` recorded in installed.json: relative to `vendor/composer`.
fn installPathFor(
    allocator: std.mem.Allocator,
    lay: layout.Layout,
    rules: []const installers.Rule,
    pkg: lockfile.Package,
) ![]const u8 {
    // `findShortestPath`, not a hardcoded `../<name>`. They agree for almost
    // every package and disagree for the ones under `vendor/composer/` —
    // `composer/installers` is recorded by Composer as `./installers`, and
    // `../composer/installers` resolves to the same directory while not being
    // the same string.
    //
    // `target-dir` is part of what is recorded, because `FilesystemRepository`
    // writes `getInstallPath` — the path the files are AT. Recorded against
    // composer 2.11.2: `"install-path": "../acme/legacy/Acme/Legacy"`.
    return layout.shortestPath(
        allocator,
        try std.fs.path.join(allocator, &.{ lay.vendor, "composer" }),
        try destinationOf(allocator, lay, rules, pkg),
        true,
    );
}

const Extra = struct { key: []const u8, value: []const u8 };

/// Emit a json object, appending `extra` string keys that are not already in it.
fn writeObject(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    value: std.json.Value,
    extra: []const Extra,
    depth: usize,
) !void {
    if (value != .object) return writeValue(allocator, out, value, depth);

    try indent(allocator, out, depth);
    try out.appendSlice(allocator, "{\n");

    var it = value.object.iterator();
    var first = true;
    while (it.next()) |entry| {
        if (!first) try out.appendSlice(allocator, ",\n");
        first = false;
        try indent(allocator, out, depth + 1);
        try writeJsonString(allocator, out, entry.key_ptr.*);
        try out.appendSlice(allocator, ": ");
        try writeValueInline(allocator, out, entry.value_ptr.*, depth + 1);
    }

    for (extra) |e| {
        if (value.object.get(e.key) != null) continue;
        if (!first) try out.appendSlice(allocator, ",\n");
        first = false;
        try indent(allocator, out, depth + 1);
        try writeJsonString(allocator, out, e.key);
        try out.appendSlice(allocator, ": ");
        try writeJsonString(allocator, out, e.value);
    }

    try out.appendSlice(allocator, "\n");
    try indent(allocator, out, depth);
    try out.appendSlice(allocator, "}");
}

fn writeValue(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: std.json.Value, depth: usize) !void {
    try indent(allocator, out, depth);
    try writeValueInline(allocator, out, value, depth);
}

fn writeValueInline(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    value: std.json.Value,
    depth: usize,
) !void {
    switch (value) {
        .null => try out.appendSlice(allocator, "null"),
        .bool => |b| try out.appendSlice(allocator, if (b) "true" else "false"),
        .integer => |n| try out.print(allocator, "{d}", .{n}),
        .float => |f| try out.print(allocator, "{d}", .{f}),
        .number_string => |s| try out.appendSlice(allocator, s),
        .string => |s| try writeJsonString(allocator, out, s),
        .array => |a| {
            if (a.items.len == 0) return out.appendSlice(allocator, "[]");
            try out.appendSlice(allocator, "[\n");
            for (a.items, 0..) |item, i| {
                try indent(allocator, out, depth + 1);
                try writeValueInline(allocator, out, item, depth + 1);
                if (i + 1 < a.items.len) try out.appendSlice(allocator, ",");
                try out.appendSlice(allocator, "\n");
            }
            try indent(allocator, out, depth);
            try out.appendSlice(allocator, "]");
        },
        .object => |o| {
            if (o.count() == 0) return out.appendSlice(allocator, "{}");
            try out.appendSlice(allocator, "{\n");
            var it = o.iterator();
            var first = true;
            while (it.next()) |entry| {
                if (!first) try out.appendSlice(allocator, ",\n");
                first = false;
                try indent(allocator, out, depth + 1);
                try writeJsonString(allocator, out, entry.key_ptr.*);
                try out.appendSlice(allocator, ": ");
                try writeValueInline(allocator, out, entry.value_ptr.*, depth + 1);
            }
            try out.appendSlice(allocator, "\n");
            try indent(allocator, out, depth);
            try out.appendSlice(allocator, "}");
        },
    }
}

fn indent(allocator: std.mem.Allocator, out: *std.ArrayList(u8), depth: usize) !void {
    var i: usize = 0;
    while (i < depth) : (i += 1) try out.appendSlice(allocator, "    ");
}

fn writeJsonString(allocator: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(allocator, '"');
    for (s) |c| switch (c) {
        '"' => try out.appendSlice(allocator, "\\\""),
        '\\' => try out.appendSlice(allocator, "\\\\"),
        '\n' => try out.appendSlice(allocator, "\\n"),
        '\r' => try out.appendSlice(allocator, "\\r"),
        '\t' => try out.appendSlice(allocator, "\\t"),
        else => {
            if (c < 0x20) {
                try out.print(allocator, "\\u{x:0>4}", .{c});
            } else {
                try out.append(allocator, c);
            }
        },
    };
    try out.append(allocator, '"');
}

/// `installed.php` — the array `Composer\InstalledVersions` reads.
fn renderInstalledPhp(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    lay: layout.Layout,
    rules: []const installers.Rule,
    packages: []const lockfile.Package,
    dev: bool,
) ![]const u8 {
    const root = try rootPackageInfo(allocator, io, env, lay.root);
    // The root package's `install_path` reaches from `<vendor>/composer` back
    // to the project. `../../` only for the default layout — `lib/vendor` makes
    // it `../../../`, and FilesystemRepository computes it rather than
    // assuming, so this does too.
    const root_install = try layout.shortestPath(
        allocator,
        try std.fs.path.join(allocator, &.{ lay.vendor, "composer" }),
        lay.root,
        true,
    );

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(allocator, "<?php return array(\n    'root' => array(\n");
    try phpPair(allocator, &out, 2, "name", root.name);
    try phpPair(allocator, &out, 2, "pretty_version", root.pretty_version);
    try phpPair(allocator, &out, 2, "version", root.version);
    try phpNullablePair(allocator, &out, 2, "reference", root.reference);
    try phpPair(allocator, &out, 2, "type", root.kind);
    try out.print(allocator, "        'install_path' => __DIR__ . '/{s}',\n", .{root_install});
    try out.appendSlice(allocator, "        'aliases' => array(),\n");
    try out.print(allocator, "        'dev' => {s},\n", .{if (dev) "true" else "false"});
    try out.appendSlice(allocator, "    ),\n    'versions' => array(\n");

    // Virtual packages — every `provide` and `replace` target that is not itself
    // installed — get an entry of their own, so that
    // `InstalledVersions::isInstalled('psr/log-implementation')` is true when
    // something in the tree implements it. Composer builds these into the same
    // ksorted `versions` map, not a separate list.
    const virtuals = try virtualEntries(allocator, packages);

    // The ROOT package is listed in `versions` as well as in `root`, sorted in
    // among the dependencies by name. Without it `InstalledVersions::getVersion`
    // and `isInstalled` answer "not installed" for the application's own
    // package — which is what a project asking its own version at runtime does.
    var root_written = false;
    var next_virtual: usize = 0;
    for (packages) |pkg| {
        if (!root_written and std.mem.order(u8, root.name, pkg.name) == .lt) {
            try writeRootVersionEntry(allocator, &out, root, root_install);
            root_written = true;
        }
        while (next_virtual < virtuals.len and
            std.mem.order(u8, virtuals[next_virtual].name, pkg.name) == .lt) : (next_virtual += 1)
        {
            try writeVirtualEntry(allocator, &out, virtuals[next_virtual]);
        }
        try out.appendSlice(allocator, "        ");
        try phpString(allocator, &out, pkg.name);
        try out.appendSlice(allocator, " => array(\n");
        try phpPair(allocator, &out, 3, "pretty_version", pkg.version);
        try phpPair(allocator, &out, 3, "version", try lockfile.normalizeVersion(allocator, pkg.version));
        // The dist reference, or the source's when there is no dist, or PHP
        // `null` when the package has neither — an artifact repository records
        // no reference at all, and Composer writes `null` there. `''` is a
        // DIFFERENT value to code that tests `=== null` to mean "not from a
        // VCS", which is what `InstalledVersions::getReference()` is for.
        try phpNullablePair(allocator, &out, 3, "reference", recordedReference(pkg));
        try phpPair(allocator, &out, 3, "type", pkg.kind);
        try out.appendSlice(allocator, "            'install_path' => __DIR__ . '/");
        try out.appendSlice(allocator, try installPathFor(allocator, lay, rules, pkg));
        try out.appendSlice(allocator, "',\n");
        try writeAliases(allocator, &out, pkg);
        try out.print(allocator, "            'dev_requirement' => {s},\n", .{if (pkg.dev) "true" else "false"});
        try out.appendSlice(allocator, "        ),\n");
    }

    if (!root_written) try writeRootVersionEntry(allocator, &out, root, root_install);
    while (next_virtual < virtuals.len) : (next_virtual += 1) {
        try writeVirtualEntry(allocator, &out, virtuals[next_virtual]);
    }
    try out.appendSlice(allocator, "    ),\n);\n");
    return out.toOwnedSlice(allocator);
}

/// A `provide` / `replace` target that no installed package claims as its own.
const Virtual = struct {
    name: []const u8,
    /// Constraints, de-duplicated and naturally sorted.
    constraints: []const []const u8,
    /// The key Composer writes them under.
    key: []const u8,
    /// False as soon as ONE non-dev package provides it.
    dev_requirement: bool,
};

/// Collect the virtual packages an installed set implies.
///
/// Platform targets are skipped: `symfony/polyfill-ctype` provides `ext-ctype`,
/// and Composer does not record extensions in `versions` — the platform
/// repository answers for those.
fn virtualEntries(
    allocator: std.mem.Allocator,
    packages: []const lockfile.Package,
) ![]const Virtual {
    var out: std.ArrayList(Virtual) = .empty;

    for ([_][]const u8{ "replace", "provide" }) |relation| {
        const key = if (std.mem.eql(u8, relation, "replace")) "replaced" else "provided";

        for (packages) |pkg| {
            const section = objectField(pkg.raw, relation) orelse continue;
            var it = section.iterator();
            while (it.next()) |e| {
                const target = e.key_ptr.*;
                if (isPlatformName(target)) continue;
                // A real installed package of that name owns the entry.
                if (installedNamed(packages, target)) continue;

                const raw = switch (e.value_ptr.*) {
                    .string => |v| v,
                    else => continue,
                };
                const value = if (std.mem.eql(u8, raw, "self.version")) pkg.version else raw;

                var found = false;
                for (out.items) |*v| {
                    if (!std.mem.eql(u8, v.name, target)) continue;
                    found = true;
                    if (!pkg.dev) v.dev_requirement = false;
                    if (!util.contains(v.constraints, value)) {
                        const grown = try allocator.alloc([]const u8, v.constraints.len + 1);
                        @memcpy(grown[0..v.constraints.len], v.constraints);
                        grown[v.constraints.len] = value;
                        v.constraints = grown;
                    }
                    break;
                }
                if (!found) {
                    const one = try allocator.alloc([]const u8, 1);
                    one[0] = value;
                    try out.append(allocator, .{
                        .name = target,
                        .constraints = one,
                        .key = key,
                        .dev_requirement = pkg.dev,
                    });
                }
            }
        }
    }

    for (out.items) |*v| {
        const items = @constCast(v.constraints);
        std.mem.sort([]const u8, items, {}, naturalLess);
    }
    const items = try out.toOwnedSlice(allocator);
    std.mem.sort(Virtual, items, {}, virtualByName);
    return items;
}

fn naturalLess(_: void, a: []const u8, b: []const u8) bool {
    return autoload_mod.natCaseLess(a, b);
}

fn virtualByName(_: void, a: Virtual, b: Virtual) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

fn installedNamed(packages: []const lockfile.Package, name: []const u8) bool {
    for (packages) |p| {
        if (std.mem.eql(u8, p.name, name)) return true;
    }
    return false;
}

fn isPlatformName(name: []const u8) bool {
    return std.mem.eql(u8, name, "php") or
        std.mem.startsWith(u8, name, "php-") or
        std.mem.startsWith(u8, name, "ext-") or
        std.mem.startsWith(u8, name, "lib-") or
        std.mem.eql(u8, name, "hhvm") or
        std.mem.startsWith(u8, name, "composer");
}

fn objectField(raw: std.json.Value, key: []const u8) ?std.json.ObjectMap {
    if (raw != .object) return null;
    const v = raw.object.get(key) orelse return null;
    return if (v == .object) v.object else null;
}

fn writeVirtualEntry(allocator: std.mem.Allocator, out: *std.ArrayList(u8), v: Virtual) !void {
    try out.appendSlice(allocator, "        ");
    try phpString(allocator, out, v.name);
    try out.appendSlice(allocator, " => array(\n");
    try out.print(allocator, "            'dev_requirement' => {s},\n", .{if (v.dev_requirement) "true" else "false"});
    try out.appendSlice(allocator, "            '");
    try out.appendSlice(allocator, v.key);
    try out.appendSlice(allocator, "' => array(\n");
    for (v.constraints, 0..) |c, i| {
        try out.print(allocator, "                {d} => ", .{i});
        try phpString(allocator, out, c);
        try out.appendSlice(allocator, ",\n");
    }
    try out.appendSlice(allocator, "            ),\n        ),\n");
}

/// The root package's own entry in the `versions` map.
///
/// Identical in shape to a dependency's, with `dev_requirement => false` and
/// the install path pointing back at the project root. It is not a duplicate of
/// the `root` block: `InstalledVersions::getVersion($name)` reads `versions`
/// and nothing else, so without this the application cannot ask its own
/// version at runtime.
fn writeRootVersionEntry(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    root: RootInfo,
    install_path: []const u8,
) !void {
    try out.appendSlice(allocator, "        ");
    try phpString(allocator, out, root.name);
    try out.appendSlice(allocator, " => array(\n");
    try phpPair(allocator, out, 3, "pretty_version", root.pretty_version);
    try phpPair(allocator, out, 3, "version", root.version);
    try phpNullablePair(allocator, out, 3, "reference", root.reference);
    try phpPair(allocator, out, 3, "type", root.kind);
    try out.print(allocator, "            'install_path' => __DIR__ . '/{s}',\n", .{install_path});
    try out.appendSlice(allocator, "            'aliases' => array(),\n");
    try out.appendSlice(allocator, "            'dev_requirement' => false,\n");
    try out.appendSlice(allocator, "        ),\n");
}

/// A dev branch that `extra.branch-alias` maps to a version gets that alias
/// recorded, so `InstalledVersions::satisfies('^1.0')` is true for `dev-master`
/// when the package says the branch IS 1.0.
fn writeAliases(allocator: std.mem.Allocator, out: *std.ArrayList(u8), pkg: lockfile.Package) !void {
    const alias = pkg.branchAlias() orelse {
        try out.appendSlice(allocator, "            'aliases' => array(),\n");
        return;
    };
    try out.appendSlice(allocator, "            'aliases' => array(\n                0 => ");
    try phpString(allocator, out, alias);
    try out.appendSlice(allocator, ",\n            ),\n");
}

const RootInfo = struct {
    name: []const u8 = "__root__",
    /// `RootPackage::DEFAULT_PRETTY_VERSION`.
    ///
    /// What Composer records when nothing can tell it a version: no `version`
    /// in composer.json and no VCS to guess from. The previous default here was
    /// `dev-main`, which claims a branch that may not exist — and a deployed
    /// tree has no `.git`, so that was the value most installs got.
    pretty_version: []const u8 = "1.0.0+no-version-set",
    version: []const u8 = "1.0.0.0",
    /// Composer writes `null`, not `""`, when there is no commit to record.
    reference: ?[]const u8 = null,
    kind: []const u8 = "library",
};

/// Describe the root package.
///
/// The branch and commit come from `.git`, read directly rather than by running
/// git: this is called during an install that is otherwise entirely offline and
/// process-free, and a missing `.git` is normal in a deployed tree.
fn rootPackageInfo(allocator: std.mem.Allocator, io: Io, env: *EnvMap, root_dir: []const u8) !RootInfo {
    var info: RootInfo = .{};

    if (try manifest.readRoot(allocator, io, env, root_dir)) |m| {
        if (m.name.len > 0) info.name = m.name;
        if (m.kind.len > 0) info.kind = m.kind;

        // An explicit `version` in composer.json wins over anything the VCS
        // could say — it is the author stating the answer outright.
        if (m.version.len > 0) {
            info.pretty_version = m.version;
            info.version = lockfile.normalizeVersion(allocator, m.version) catch m.version;
            return info;
        }
    }

    // `RootPackageLoader::load`: `COMPOSER_ROOT_VERSION` beats the VCS guess
    // whenever the root declares no version of its own. A value of "" or "0"
    // is falsy to PHP and falls through to the guess — `rootVersionFromEnv`
    // returns null for both.
    if (try manifest.rootVersionFromEnv(allocator, env.get("COMPOSER_ROOT_VERSION"))) |pretty| {
        info.pretty_version = pretty;
        info.version = lockfile.normalizeVersion(allocator, pretty) catch pretty;
        return info;
    }

    const head_path = try std.fs.path.join(allocator, &.{ root_dir, ".git", "HEAD" });
    const head = Dir.cwd().readFileAlloc(io, head_path, allocator, .limited(4096)) catch return info;
    const trimmed = std.mem.trim(u8, head, " \n\r\t");

    if (std.mem.startsWith(u8, trimmed, "ref: ")) {
        const ref = trimmed[5..];
        const branch = std.fs.path.basename(ref);
        info.pretty_version = try std.fmt.allocPrint(allocator, "dev-{s}", .{branch});
        info.version = info.pretty_version;

        const ref_path = try std.fs.path.join(allocator, &.{ root_dir, ".git", ref });
        if (Dir.cwd().readFileAlloc(io, ref_path, allocator, .limited(256)) catch null) |sha| {
            info.reference = try allocator.dupe(u8, std.mem.trim(u8, sha, " \n\r\t"));
        }
    } else {
        // Detached HEAD: the file holds the commit itself.
        info.reference = try allocator.dupe(u8, trimmed);
    }

    return info;
}

/// A pair whose value may be PHP `null` rather than a string.
///
/// `installed.php` records `'reference' => NULL` for a root package with no
/// commit — an empty string there is a different value, and code that checks
/// `=== null` to mean "not from a VCS" reads it as a reference of "".
fn phpNullablePair(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    depth: usize,
    key: []const u8,
    value: ?[]const u8,
) !void {
    if (value) |v| return phpPair(allocator, out, depth, key, v);

    var i: usize = 0;
    while (i < depth) : (i += 1) try out.appendSlice(allocator, "    ");
    try phpString(allocator, out, key);
    try out.appendSlice(allocator, " => null,\n");
}

fn phpPair(allocator: std.mem.Allocator, out: *std.ArrayList(u8), depth: usize, key: []const u8, value: []const u8) !void {
    var i: usize = 0;
    while (i < depth) : (i += 1) try out.appendSlice(allocator, "    ");
    try phpString(allocator, out, key);
    try out.appendSlice(allocator, " => ");
    try phpString(allocator, out, value);
    try out.appendSlice(allocator, ",\n");
}

fn phpString(allocator: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(allocator, '\'');
    for (s) |c| {
        if (c == '\\' or c == '\'') try out.append(allocator, '\\');
        try out.append(allocator, c);
    }
    try out.append(allocator, '\'');
}

// ── tests ─────────────────────────────────────────────────────────────────────

const testing = std.testing;

fn parseValue(a: std.mem.Allocator, src: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, a, src, .{});
}

test "install paths are spelled relative to vendor/composer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const zip = lockfile.Package{
        .name = "guzzlehttp/guzzle",
        .version = "7.9.2",
        .dist = .{ .kind = .zip },
        .raw = .null,
    };
    const lay: layout.Layout = .{ .root = "/p", .vendor = "/p/vendor", .bin = "/p/vendor/bin" };
    try testing.expectEqualStrings("../guzzlehttp/guzzle", try installPathFor(a, lay, &.{}, zip));

    // With an `extra.installer-paths` rule the path leaves vendor/ entirely,
    // and is spelled relative to vendor/composer all the same — this is the
    // value the generated autoloader resolves every psr-4 root against.
    const rules = [_]installers.Rule{.{ .path = "web/app/plugins/{$name}/", .criteria = &.{"type:wordpress-plugin"} }};
    const wp = lockfile.Package{
        .name = "wpackagist-plugin/akismet",
        .version = "5.3",
        .kind = "wordpress-plugin",
        .dist = .{ .kind = .zip },
        .raw = .null,
    };
    try testing.expectEqualStrings(
        "../../web/app/plugins/akismet",
        try installPathFor(a, lay, &rules, wp),
    );

    // A path repository is recorded at its SYMLINK inside vendor/, not at the
    // directory the link points to — matching what Composer writes, and what the
    // generated autoload paths must agree with.
    const path_pkg = lockfile.Package{
        .name = "alfacode-team/http",
        .version = "dev-master",
        .dist = .{ .kind = .path, .url = "modules/http" },
        .raw = .null,
    };
    try testing.expectEqualStrings("../alfacode-team/http", try installPathFor(a, lay, &.{}, path_pkg));
}

test "installed.json keeps fields the tool does not model" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const raw = try parseValue(a,
        \\{"name":"acme/lib","version":"1.2.3","funding":[{"type":"github","url":"https://x"}],
        \\ "authors":[{"name":"Someone"}]}
    );
    const pkgs = [_]lockfile.Package{.{
        .name = "acme/lib",
        .version = "1.2.3",
        .dist = .{ .kind = .zip },
        .raw = raw,
    }};

    const json = try renderInstalledJson(a, .{ .root = "/p", .vendor = "/p/vendor", .bin = "/p/vendor/bin" }, &.{}, &pkgs, true, .{});

    // Untouched passthrough of what the lock said.
    try testing.expect(std.mem.indexOf(u8, json, "\"funding\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"Someone\"") != null);
    // Added by the installer.
    try testing.expect(std.mem.indexOf(u8, json, "\"version_normalized\": \"1.2.3.0\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"install-path\": \"../acme/lib\"") != null);

    // And it must still be valid JSON.
    _ = try parseValue(a, json);
}

test "dev packages are listed in dev-package-names" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const pkgs = [_]lockfile.Package{
        .{ .name = "acme/runtime", .version = "1.0.0", .dist = .{ .kind = .zip }, .raw = .null },
        .{ .name = "acme/tests", .version = "2.0.0", .dev = true, .dist = .{ .kind = .zip }, .raw = .null },
    };
    const json = try renderInstalledJson(a, .{ .root = "/p", .vendor = "/p/vendor", .bin = "/p/vendor/bin" }, &.{}, &pkgs, true, .{});
    const at = std.mem.indexOf(u8, json, "dev-package-names").?;
    const tail = json[at..];

    try testing.expect(std.mem.indexOf(u8, tail, "\"acme/tests\"") != null);
    try testing.expect(std.mem.indexOf(u8, tail, "\"acme/runtime\"") == null);
    _ = try parseValue(a, json);
}

test "a branch alias is recorded so version constraints can match a dev branch" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const raw = try parseValue(a,
        \\{"name":"acme/lib","extra":{"branch-alias":{"dev-master":"1.0.x-dev"}}}
    );
    const pkg = lockfile.Package{ .name = "acme/lib", .version = "dev-master", .raw = raw };
    try testing.expectEqualStrings("1.0.x-dev", pkg.branchAlias().?);

    var out: std.ArrayList(u8) = .empty;
    try writeAliases(a, &out, pkg);
    try testing.expect(std.mem.indexOf(u8, out.items, "0 => '1.0.x-dev'") != null);
}

test "a package with no branch alias gets an empty alias array" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const pkg = lockfile.Package{ .name = "acme/lib", .version = "1.0.0", .raw = .null };
    try testing.expect(pkg.branchAlias() == null);

    var out: std.ArrayList(u8) = .empty;
    try writeAliases(arena.allocator(), &out, pkg);
    try testing.expectEqualStrings("            'aliases' => array(),\n", out.items);
}

test "php string literals escape quotes and backslashes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var out: std.ArrayList(u8) = .empty;
    try phpString(arena.allocator(), &out, "it's\\fine");
    try testing.expectEqualStrings("'it\\'s\\\\fine'", out.items);
}

test "a target-dir package installs into the subdirectory, and records it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const lay: layout.Layout = .{ .root = "/p", .vendor = "/p/vendor", .bin = "/p/vendor/bin" };
    const pkg = lockfile.Package{
        .name = "acme/legacy",
        .version = "1.0.0",
        .dist = .{ .kind = .zip },
        .raw = try parseValue(a,
            \\{"name":"acme/legacy","target-dir":"Acme/Legacy"}
        ),
    };

    // The files land one level deeper than the directory named after the
    // package, and the metadata says so — both checked against composer
    // 2.11.2, which writes `"install-path": "../acme/legacy/Acme/Legacy"`.
    try testing.expectEqualStrings("/p/vendor/acme/legacy/Acme/Legacy", try destinationOf(a, lay, &.{}, pkg));
    try testing.expectEqualStrings("../acme/legacy/Acme/Legacy", try installPathFor(a, lay, &.{}, pkg));

    // A traversing value cannot reach out of the package directory.
    const escaping = lockfile.Package{
        .name = "acme/legacy",
        .version = "1.0.0",
        .raw = try parseValue(a,
            \\{"target-dir":"../../../etc"}
        ),
    };
    try testing.expectEqualStrings("/p/vendor/acme/legacy/etc", try destinationOf(a, lay, &.{}, escaping));
}

test "COMPOSER_ROOT_VERSION names the root version only when the root declares none" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try util.writeFileAtomic(io, try std.fs.path.join(a, &.{ root, "composer.json" }), "{\"name\":\"acme/rv\"}");
    try util.writeFileAtomic(io, try std.fs.path.join(a, &.{ root, "pinned.json" }), "{\"name\":\"acme/rv\",\"version\":\"3.0.0\"}");

    var env: EnvMap = .init(a);
    defer env.deinit();

    // Unset, and no VCS either: the default that `RootInfo` carries.
    try testing.expectEqualStrings("1.0.0+no-version-set", (try rootPackageInfo(a, io, &env, root)).pretty_version);

    // `N-dev` becomes `N.x-dev`, and the env value beats the VCS guess.
    try env.put("COMPOSER_ROOT_VERSION", "1.2-dev");
    try testing.expectEqualStrings("1.2.x-dev", (try rootPackageInfo(a, io, &env, root)).pretty_version);

    // "0" is false in PHP, so Composer falls through to the guess. With no
    // .git the guess is nothing, and the answer is the same default Composer
    // gives: `composer show --self` reports 1.0.0+no-version-set for "0".
    try env.put("COMPOSER_ROOT_VERSION", "0");
    try testing.expectEqualStrings("1.0.0+no-version-set", (try rootPackageInfo(a, io, &env, root)).pretty_version);

    // A `version` in composer.json is the author's answer and outranks the env.
    try env.put("COMPOSER_ROOT_VERSION", "1.2.3");
    const pinned = try std.fs.path.join(a, &.{ root, "pinned" });
    try Dir.cwd().createDirPath(io, pinned);
    try util.writeFileAtomic(io, try std.fs.path.join(a, &.{ pinned, "composer.json" }), "{\"name\":\"acme/rv\",\"version\":\"3.0.0\"}");
    try testing.expectEqualStrings("3.0.0", (try rootPackageInfo(a, io, &env, pinned)).pretty_version);
}

test "COMPOSER_MIRROR_PATH_REPOS and transport-options decide link or copy" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env: EnvMap = .init(a);
    defer env.deinit();

    const plain = lockfile.Package{
        .name = "acme/pathlib",
        .version = "2.0.0",
        .dist = .{ .kind = .path, .url = "../pathlib" },
        .raw = .null,
    };
    try testing.expectEqual(PathStrategy.symlink, pathStrategy(&env, plain));

    // PHP's `(bool)` on the raw string, which is the trap: only the empty
    // value and "0" are false, so the literal word `false` MIRRORS. Each row
    // recorded by running composer 2.11.2 over a path repository.
    const rows = [_]struct { []const u8, PathStrategy }{
        .{ "0", .symlink },
        .{ "", .symlink },
        .{ "false", .mirror },
        .{ "1", .mirror },
        .{ "yes", .mirror },
    };
    for (rows) |row| {
        try env.put("COMPOSER_MIRROR_PATH_REPOS", row[0]);
        try testing.expectEqual(row[1], pathStrategy(&env, plain));
    }

    // The repository's own option wins over the variable, both ways.
    try env.put("COMPOSER_MIRROR_PATH_REPOS", "1");
    const linked = lockfile.Package{
        .name = "acme/pathlib",
        .dist = .{ .kind = .path },
        .version = "2.0.0",
        .raw = try parseValue(a, "{\"transport-options\":{\"symlink\":true,\"relative\":true}}"),
    };
    try testing.expectEqual(PathStrategy.symlink, pathStrategy(&env, linked));

    // `EnvMap` has no remove; an empty value is the same thing to the reader.
    try env.put("COMPOSER_MIRROR_PATH_REPOS", "");
    const copied = lockfile.Package{
        .name = "acme/pathlib",
        .dist = .{ .kind = .path },
        .version = "2.0.0",
        .raw = try parseValue(a, "{\"transport-options\":{\"symlink\":false,\"relative\":true}}"),
    };
    try testing.expectEqual(PathStrategy.mirror, pathStrategy(&env, copied));
}

test "an install notifies each serving repository, once, in Composer's shape" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const batched = try parseValue(a,
        \\{"notification-url":"http://127.0.0.1:8095/downloads/"}
    );
    const pkgs = [_]lockfile.Package{
        .{ .name = "acme/legacy", .version = "1.0.0", .raw = batched },
        .{ .name = "acme/plain", .version = "1.0.0", .raw = batched },
        // No notification-url: this repository did not ask, and is not told.
        .{ .name = "acme/quiet", .version = "3.1.0", .raw = .null },
    };

    const sent = try notifications(a, &pkgs);
    try testing.expectEqual(@as(usize, 1), sent.len);
    try testing.expectEqualStrings("http://127.0.0.1:8095/downloads/", sent[0].url);
    try testing.expectEqualStrings("application/json", sent[0].content_type);
    // Byte for byte what composer 2.11.2 POSTed to a local `php -S` on the
    // same two packages: the NORMALISED version, no pretty version, and the
    // slash in the name escaped because `json_encode` escapes slashes.
    try testing.expectEqualStrings(
        "{\"downloads\":[{\"name\":\"acme\\/legacy\",\"version\":\"1.0.0.0\"},{\"name\":\"acme\\/plain\",\"version\":\"1.0.0.0\"}]}",
        sent[0].body,
    );

    // The `%package%` form is the other shape entirely: one request each, form
    // encoded, and it is the only one that carries the pretty version.
    const per_package = [_]lockfile.Package{.{
        .name = "acme/legacy",
        .version = "2.0.0-RC1",
        .raw = try parseValue(a,
            \\{"notification-url":"http://repo.test/notify/%package%"}
        ),
    }};
    const one = try notifications(a, &per_package);
    try testing.expectEqual(@as(usize, 1), one.len);
    try testing.expectEqualStrings("http://repo.test/notify/acme/legacy", one[0].url);
    try testing.expectEqualStrings("application/x-www-form-urlencoded", one[0].content_type);
    try testing.expectEqualStrings(
        "version=2.0.0-RC1&version_normalized=2.0.0.0-RC1",
        one[0].body,
    );

    // Nothing installed, nothing sent — the empty POST a naive implementation
    // makes would tell a repository an install happened that did not.
    try testing.expectEqual(@as(usize, 0), (try notifications(a, &.{})).len);
}

test "only a two-part export-ignore line is a mirror exclusion" {
    try testing.expectEqualStrings("docs/", exportIgnoreRule("docs/ export-ignore").?.pattern);
    try testing.expect(!exportIgnoreRule("docs/ export-ignore").?.negate);
    try testing.expect(exportIgnoreRule("docs/ -export-ignore").?.negate);

    // Three parts is not a rule — `parseGitAttributesLine` returns null rather
    // than reading the first two and ignoring the rest.
    try testing.expect(exportIgnoreRule("docs/ export-ignore linguist-docs") == null);
    try testing.expect(exportIgnoreRule("*.php text eol=lf") == null);
    try testing.expect(exportIgnoreRule("# a comment") == null);
    try testing.expect(exportIgnoreRule("") == null);
    try testing.expect(exportIgnoreRule("docs/") == null);
}

test "a mirrored path repository drops .git and export-ignored paths" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });

    const src = try std.fs.path.join(a, &.{ base, "pathlib" });
    for ([_][]const u8{ "src", "docs", ".git" }) |sub| {
        try Dir.cwd().createDirPath(io, try std.fs.path.join(a, &.{ src, sub }));
    }
    try util.writeFileAtomic(io, try std.fs.path.join(a, &.{ src, "composer.json" }), "{}");
    try util.writeFileAtomic(io, try std.fs.path.join(a, &.{ src, "src", "Lib.php" }), "<?php\n");
    try util.writeFileAtomic(io, try std.fs.path.join(a, &.{ src, "docs", "notes.md" }), "notes\n");
    try util.writeFileAtomic(io, try std.fs.path.join(a, &.{ src, ".git", "config" }), "[core]\n");
    try util.writeFileAtomic(io, try std.fs.path.join(a, &.{ src, ".gitattributes" }), "docs/ export-ignore\n");
    // An empty directory survives the copy, because Composer's finder yields
    // one — `ArchivableFilesFinder::accept` admits a directory only when it
    // holds nothing.
    try Dir.cwd().createDirPath(io, try std.fs.path.join(a, &.{ src, "empty" }));

    const dest = try std.fs.path.join(a, &.{ base, "vendor", "acme", "pathlib" });
    try mirrorPathRepo(a, io, src, dest);

    try testing.expect(util.fileExists(io, try std.fs.path.join(a, &.{ dest, "src", "Lib.php" })));
    try testing.expect(util.fileExists(io, try std.fs.path.join(a, &.{ dest, ".gitattributes" })));
    try testing.expect(util.dirExists(Dir.cwd(), io, try std.fs.path.join(a, &.{ dest, "empty" })));
    // The two exclusions, which are the whole reason this is not a plain `cp -r`.
    try testing.expect(!util.dirExists(Dir.cwd(), io, try std.fs.path.join(a, &.{ dest, ".git" })));
    try testing.expect(!util.fileExists(io, try std.fs.path.join(a, &.{ dest, "docs", "notes.md" })));
}

test "a path repository is never stamped" {
    // `vendor/<name>` for a path repo is a SYMLINK into the user's own project,
    // and its contents are the user's to change — there is no reference for it
    // to hold, so recording one would only ever be wrong.
    try testing.expect(!stampable(.path));

    // Everything that was actually downloaded still gets one, or every install
    // re-extracts every package.
    try testing.expect(stampable(.zip));
    try testing.expect(stampable(.tar));
    try testing.expect(stampable(.none));
}

test "two packages with the same dist reference do not share a cache entry" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The shape a `package` repository, an `artifact` repository or an svn
    // revision produces: a short reference that repeats. Keyed on the
    // reference alone, the second package reads the FIRST one's archive out of
    // the cache and installs it under its own name — which is what
    // `test/parity/tree` caught, as `Only in ppkg/vendor/acme/plain:
    // Thing.php`.
    const one = lockfile.Package{
        .name = "acme/legacy",
        .version = "1.0.0",
        .dist = .{ .kind = .zip, .url = "http://repo.test/dist/acme/legacy-1.0.0.zip", .reference = "100" },
        .raw = .null,
    };
    const two = lockfile.Package{
        .name = "acme/plain",
        .version = "1.0.0",
        .dist = .{ .kind = .zip, .url = "http://repo.test/dist/acme/plain-1.0.0.zip", .reference = "100" },
        .raw = .null,
    };
    try testing.expect(!std.mem.eql(u8, try distCacheKey(a, one), try distCacheKey(a, two)));

    // Same package, same URL, two commits of one branch — the zipball URL of a
    // branch does not change, so the reference has to be in the key too.
    var moved = one;
    moved.dist.reference = "200";
    try testing.expect(!std.mem.eql(u8, try distCacheKey(a, one), try distCacheKey(a, moved)));

    // And it is stable: the same package keys the same entry on every run, or
    // the cache never hits.
    try testing.expectEqualStrings(try distCacheKey(a, one), try distCacheKey(a, one));

    // A source-built archive is keyed the same way, and the two kinds of entry
    // never collide with each other either.
    const src = lockfile.Package{
        .name = "acme/legacy",
        .version = "1.0.0",
        .source = .{ .kind = "git", .url = "http://repo.test/acme/legacy.git", .reference = "100" },
        .raw = .null,
    };
    try testing.expect(!std.mem.eql(
        u8,
        try cachedArchivePath(a, "/c", src),
        try cachePathFor(a, "/c", try distCacheKey(a, one)),
    ));
}

test "the strict verdict is 6 for a class its psr-4 rule cannot load, and 0 for a clean tree" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const vendor = try std.fs.path.join(a, &.{ base, "vendor" });
    const src = try std.fs.path.join(a, &.{ base, "src" });
    try Dir.cwd().createDirPath(io, src);

    const lay = layout.Layout{
        .root = base,
        .vendor = vendor,
        .bin = try std.fs.path.join(a, &.{ vendor, "bin" }),
    };

    // One psr-4 rule, Acme\ => src/. A class named Right in Wrong.php is in the
    // right folder for the rule and the wrong file for its name: a violation.
    const plan = autoload.Plan{
        .psr4 = &.{.{ .prefix = "Acme\\", .paths = &.{.{ .anchor = .base, .rel = "/src" }} }},
        .psr0 = &.{},
        .classes = &.{},
        .files = &.{},
        .anchors = try autoload.Anchors.of(a, lay),
        .hash = "t",
    };

    const file = try std.fs.path.join(a, &.{ src, "Wrong.php" });
    try util.writeFileAtomic(io, file, "<?php\nnamespace Acme;\nclass Right {}\n");
    try std.testing.expectEqual(@as(u8, 6), try strictPsrVerdict(a, io, lay, plan, vendor));

    // The same folder with the class in its own file is clean: no violation.
    try util.writeFileAtomic(io, file, "<?php\nnamespace Acme;\nclass Wrong {}\n");
    try std.testing.expectEqual(@as(u8, 0), try strictPsrVerdict(a, io, lay, plan, vendor));
}

test "--ignore-platform-req drops only the platform requirements it names" {
    const a = testing.allocator;
    const deps = [_]manifest.Dep{
        .{ .name = "php", .constraint = "^8.2" },
        .{ .name = "ext-intl", .constraint = "*" },
        .{ .name = "ext-mbstring", .constraint = "*" },
        .{ .name = "symfony/console", .constraint = "^6.0" },
    };

    // Nothing ignored: the slice is handed back untouched.
    const none = try keptRequires(a, &deps, .{});
    try testing.expectEqual(@as(usize, 4), none.len);

    // MEASURED 2026-12-23 against `composer install --ignore-platform-req=ext-mbstring`
    // with `config.platform-check: true`: the generated platform_check.php keeps
    // `extension_loaded('intl')` and drops `extension_loaded('mbstring')`.
    const one = try keptRequires(a, &deps, .{ .names = &.{"ext-mbstring"} });
    defer a.free(one);
    try testing.expectEqual(@as(usize, 3), one.len);
    for (one) |d| try testing.expect(!std.mem.eql(u8, d.name, "ext-mbstring"));

    // A non-platform requirement is never waived by this flag, whatever is named.
    const pkg = try keptRequires(a, &deps, .{ .names = &.{"symfony/console"} });
    defer a.free(pkg);
    try testing.expectEqual(@as(usize, 4), pkg.len);

    // `*` covers every platform name and no package name.
    const all = try keptRequires(a, &deps, .{ .all = true });
    defer a.free(all);
    try testing.expectEqual(@as(usize, 1), all.len);
    try testing.expectEqualStrings("symfony/console", all[0].name);

    // The `+` form waives an UPPER bound. platform_check emits no upper-bound
    // test, so the requirement stays — a no-op by construction, not by omission.
    const upper = try keptRequires(a, &deps, .{ .names = &.{"php+"} });
    defer a.free(upper);
    try testing.expectEqual(@as(usize, 4), upper.len);
}
