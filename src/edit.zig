//! `require` and `remove` — changing what a project depends on.
//!
//! The two commands that made this a package manager rather than a very fast
//! installer. Everything before them could only act on requirements someone
//! else had written down.
//!
//! Both follow Composer's shape, and the ORDER is the part that matters:
//!
//!   1. edit `composer.json` (in place — see `jsonedit.zig`)
//!   2. re-resolve and write `composer.lock`
//!   3. install
//!
//! and if step 2 or 3 fails, step 1 is UNDONE. A failed `require` that leaves a
//! package in the manifest but not in the lock has moved the project into a
//! state neither `install` nor `update` can explain, and the person who ran it
//! has no reason to suspect the manifest was touched at all.

const std = @import("std");
const rootfile = @import("rootfile.zig");
const manifest = @import("manifest.zig");
const jsonedit = @import("jsonedit.zig");
const packagist = @import("packagist.zig");
const constraint = @import("constraint.zig");
const resolve = @import("resolve.zig");
const lockfile = @import("lock.zig");
const policy_mod = @import("policy.zig");
const install = @import("install.zig");
const fetch = @import("fetch.zig");
const platform = @import("platform.zig");
const util = @import("util.zig");
const settings = @import("settings.zig");
const scripts_mod = @import("scripts.zig");
const platform_mod = @import("platform.zig");
const prompt = @import("report.zig");

const Io = std.Io;
const Dir = std.Io.Dir;
const EnvMap = std.process.Environ.Map;

/// One `vendor/package` or `vendor/package:^1.2` from the command line.
pub const Spec = struct {
    name: []const u8,
    /// Absent means "work out the best available and write that down".
    constraint: ?[]const u8 = null,

    /// Split an argument on the LAST `:`, so a name is never mistaken for a
    /// constraint and a constraint containing a colon is still reachable.
    ///
    /// Composer also accepts `name=constraint` and a bare `name` followed by a
    /// separate constraint argument; both are handled by the caller, which is
    /// the only place that can see argument order.
    pub fn parse(arg: []const u8) Spec {
        if (std.mem.lastIndexOfScalar(u8, arg, ':')) |at| {
            // `php:^8.1` splits; `https://…` would not be a package name.
            if (at > 0 and at + 1 < arg.len) {
                return .{ .name = arg[0..at], .constraint = arg[at + 1 ..] };
            }
        }
        if (std.mem.lastIndexOfScalar(u8, arg, '=')) |at| {
            if (at > 0 and at + 1 < arg.len) {
                return .{ .name = arg[0..at], .constraint = arg[at + 1 ..] };
            }
        }
        return .{ .name = arg };
    }
};

pub const Options = struct {
    /// Write to `require-dev` rather than `require`.
    dev: bool = false,
    /// Edit the manifest and stop — no resolution, no install.
    no_update: bool = false,
    /// Resolve and lock, but do not place anything in the vendor tree.
    no_install: bool = false,
    /// `--no-plugins`, passed on to the install that follows.
    no_plugins: bool = false,
    /// Say what would happen and touch nothing, manifest included.
    dry_run: bool = false,
    /// `config.sort-packages`, or an explicit override.
    sort: ?bool = null,
    /// Passed straight through to the resolver.
    ignore_unsupported: bool = false,
    refresh: bool = false,
    optimize: bool = false,
    /// `--fixed` — write the exact version as the constraint (`1.2.3`) rather
    /// than a caret range.
    ///
    /// For a package a project pins deliberately: a `^` range invites the next
    /// update to move it, which is the opposite of what pinning means.
    fixed: bool = false,
    /// `-W` — let the resolution move the new package's dependencies too.
    with_all_dependencies: bool = false,
    /// `-w` — the same, except for packages the root requires directly.
    with_dependencies: bool = false,
    /// `remove --unused` — also remove every package the lock holds that no
    /// root requirement reaches. `remove` only.
    unused: bool = false,
    /// `--update-no-dev` — resolve and install without the dev requirements,
    /// even when adding to `require-dev`.
    update_no_dev: bool = false,
    /// `-m, --minimal-changes` — during a `-w`/`-W` update, keep the
    /// transitive packages the lock already holds where they are.
    minimal_changes: bool = false,
    prefer_lowest: bool = false,
    prefer_stable: bool = false,
    /// `--ignore-platform-req` — platform requirements not to enforce.
    ignore_platform: platform_mod.Ignore = .{},
    /// `-a, --classmap-authoritative` — a classmap that is the whole truth, so
    /// a class absent from it is not then searched for on disk.
    classmap_authoritative: bool = false,
    /// `--apcu-autoloader` and `--apcu-autoloader-prefix <p>`.
    apcu: bool = false,
    apcu_prefix: ?[]const u8 = null,
    /// `--no-progress` — drop the per-package lines, keep the summary.
    quiet_progress: bool = false,
    /// `--prefer-dist` / `--prefer-source` / `--prefer-install <which>`.
    prefer: ?settings.Preference = null,
    /// `--strict-psr-autoloader` — a PSR-4 namespace that does not resolve to
    /// its directory is an error rather than a warning.
    strict_psr: bool = false,
    /// The ROOT package's `scripts`, passed to the update and install this
    /// command runs on the user's behalf.
    scripts: scripts_mod.Options = .{},
    /// The `config.policy` flag family, passed straight to the resolver.
    /// Left at its default the gate is ON with Composer's defaults, which is
    /// the direction a security gate has to fail in.
    policy: policy_mod.Flags = .{},
};

/// `hkm ppkg require <spec>…`
pub fn require(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    specs: []const Spec,
    opts: Options,
) !u8 {
    if (specs.len == 0) {
        prompt.err("Nothing to require. Give at least one package name.");
        return 2;
    }

    const mname = rootfile.manifestName(env);
    const path = try rootfile.manifestPath(allocator, env, root_dir);
    const before = Dir.cwd().readFileAlloc(io, path, allocator, .limited(8 * 1024 * 1024)) catch {
        prompt.err(try std.fmt.allocPrint(allocator, "No {s} here.", .{mname}));
        return 1;
    };

    const root = manifest.parse(allocator, before) catch {
        prompt.err(try std.fmt.allocPrint(allocator, "{s} is not valid JSON; refusing to edit it.", .{mname}));
        return 1;
    };

    const section: []const u8 = if (opts.dev) "require-dev" else "require";
    const sort = opts.sort orelse sortPackages(before);

    var doc = jsonedit.Document.init(allocator, before) catch {
        prompt.err(try std.fmt.allocPrint(allocator, "{s} is not a JSON object.", .{mname}));
        return 1;
    };

    const cache_dir = try fetch.cacheRoot(allocator, env, root_dir);

    for (specs) |spec| {
        const chosen = spec.constraint orelse blk: {
            const best = bestConstraint(allocator, io, cache_dir, spec.name, root, opts.fixed) catch |e| {
                prompt.err(try std.fmt.allocPrint(
                    allocator,
                    "Could not find a version of '{s}' to require ({s}). Give one explicitly: {s}:^1.0",
                    .{ spec.name, @errorName(e), spec.name },
                ));
                return 1;
            };
            break :blk best;
        };

        if (!try doc.addLink(section, spec.name, chosen, sort)) {
            prompt.err(try std.fmt.allocPrint(
                allocator,
                "Could not add '{s}' to {s} — the section is not an object.",
                .{ spec.name, section },
            ));
            return 1;
        }
        prompt.item(spec.name, try std.fmt.allocPrint(
            allocator,
            "{s}{s}",
            .{ chosen, if (spec.constraint == null) "  (chosen)" else "" },
        ));
    }

    const after = try doc.output();
    if (opts.dry_run) {
        prompt.note(try std.fmt.allocPrint(allocator, "--dry-run: {s} not written.", .{mname}));
        return 0;
    }

    try util.writeFileAtomic(io, path, after);
    var touched: std.ArrayList([]const u8) = .empty;
    for (specs) |spec| try touched.append(allocator, spec.name);
    return try settle(allocator, io, env, root_dir, path, before, touched.items, opts);
}

/// `hkm ppkg remove <name>…`
/// The locked packages no root requirement reaches — `remove --unused`.
///
/// `RemoveCommand` seeds `$required` from the root's `require` AND
/// `require-dev`, then runs a fixed point: any locked package whose NAMES meet
/// something already required contributes its own `require` targets and drops
/// out of the candidate set. Whatever is still a candidate when a pass finds
/// nothing is unused.
///
/// "NAMES" is `$package->getNames()`, not `getName()` — a package that
/// `provide`s or `replace`s something required counts as required. Reading
/// that as the package name alone would report a replacement package as
/// unused and remove something the tree depends on.
fn unusedNames(
    allocator: std.mem.Allocator,
    root: manifest.Manifest,
    packages: []const lockfile.Package,
) ![]const []const u8 {
    var required: std.StringHashMapUnmanaged(void) = .empty;
    for ([_][]const manifest.Dep{ root.require, root.require_dev }) |list| {
        for (list) |d| try required.put(allocator, d.name, {});
    }

    // The candidate set, which shrinks as packages are found to be reachable.
    var cand: std.ArrayList(lockfile.Package) = .empty;
    for (packages) |pkg| try cand.append(allocator, pkg);

    var found = true;
    while (found) {
        found = false;
        var i: usize = 0;
        while (i < cand.items.len) {
            const pkg = cand.items[i];
            if (!reaches(required, pkg)) {
                i += 1;
                continue;
            }
            // Reachable: its own requirements become required too, and it
            // leaves the candidate set.
            if (pkg.raw == .object) {
                if (pkg.raw.object.get("require")) |req| {
                    if (req == .object) {
                        for (req.object.keys()) |k| try required.put(allocator, k, {});
                    }
                }
            }
            _ = cand.orderedRemove(i);
            found = true;
        }
    }

    var out: std.ArrayList([]const u8) = .empty;
    for (cand.items) |pkg| try out.append(allocator, pkg.name);
    return out.toOwnedSlice(allocator);
}

/// Does any name this package answers to appear in `required`?
fn reaches(required: std.StringHashMapUnmanaged(void), pkg: lockfile.Package) bool {
    if (required.contains(pkg.name)) return true;
    if (pkg.raw != .object) return false;
    for ([_][]const u8{ "provide", "replace" }) |key| {
        if (pkg.raw.object.get(key)) |v| {
            if (v == .object) {
                for (v.object.keys()) |k| if (required.contains(k)) return true;
            }
        }
    }
    return false;
}

pub fn remove(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    names_in: []const []const u8,
    opts: Options,
) !u8 {
    // `--unused` adds the lock's unreachable packages to whatever was named,
    // and is the one case where naming nothing is allowed — Composer's own
    // guard is `packages === [] && !getOption('unused')`.
    var names = names_in;
    var unused_added: usize = 0;
    if (opts.unused) {
        const lock = lockfile.read(allocator, io, env, root_dir) catch null orelse {
            prompt.err("A valid composer.lock file is required to run this command with --unused");
            return 1;
        };
        const root = (try manifest.readRoot(allocator, io, env, root_dir)) orelse manifest.Manifest{};
        const extra = try unusedNames(allocator, root, lock.packages);
        if (names.len == 0 and extra.len == 0) {
            // Composer's wording, and its exit status: this is not a failure.
            prompt.note("No unused packages to remove");
            return 0;
        }
        var merged: std.ArrayList([]const u8) = .empty;
        for (names) |n| try merged.append(allocator, n);
        for (extra) |n| try merged.append(allocator, n);
        names = merged.items;
        unused_added = extra.len;
    }

    if (names.len == 0) {
        prompt.err("Nothing to remove. Give at least one package name.");
        return 2;
    }

    const mname = rootfile.manifestName(env);
    const path = try rootfile.manifestPath(allocator, env, root_dir);
    const before = Dir.cwd().readFileAlloc(io, path, allocator, .limited(8 * 1024 * 1024)) catch {
        prompt.err(try std.fmt.allocPrint(allocator, "No {s} here.", .{mname}));
        return 1;
    };

    var doc = jsonedit.Document.init(allocator, before) catch {
        prompt.err(try std.fmt.allocPrint(allocator, "{s} is not a JSON object.", .{mname}));
        return 1;
    };

    const section: []const u8 = if (opts.dev) "require-dev" else "require";
    const other: []const u8 = if (opts.dev) "require" else "require-dev";

    var removed: usize = 0;
    // The names this removal frees, which become the resolution's allow-list.
    var touched: std.ArrayList([]const u8) = .empty;
    for (names) |pattern| {
        // `symfony/*` removes everything matching, which Composer supports
        // through `BasePackage::packageNameToRegexp`.
        const here = try matching(allocator, doc, section, pattern);
        for (here) |name| {
            _ = try doc.removeLink(section, name);
            removed += 1;
            try touched.append(allocator, name);
            prompt.item(name, try std.fmt.allocPrint(allocator, "removed from {s}", .{section}));
        }
        if (here.len > 0) continue;

        // Present, but in the section the user did NOT name. Composer warns and
        // leaves it alone unless a human confirms; with no human to ask, saying
        // so and stopping is the only answer that cannot delete the wrong
        // thing. The message names the flag rather than describing it.
        const elsewhere = try matching(allocator, doc, other, pattern);
        if (elsewhere.len > 0) {
            for (elsewhere) |name| {
                prompt.warn(try std.fmt.allocPrint(
                    allocator,
                    "{s} is in {s}, not {s}. Re-run with {s} to remove it.",
                    .{ name, other, section, if (opts.dev) "no --dev" else "--dev" },
                ));
            }
            continue;
        }

        // An `--unused` name is EXPECTED not to be in the manifest — that is
        // what made it unused. Composer says so in these words and carries on
        // to the re-lock, which is where the package actually leaves.
        if (opts.unused) {
            prompt.item(pattern, "is not required in your composer.json and has not been removed");
            // It is not in the manifest, but it IS what this run is removing,
            // so it belongs in the allow-list or the re-resolve would pin it.
            try touched.append(allocator, pattern);
        } else {
            prompt.muted(try std.fmt.allocPrint(allocator, "  {s} is not required; nothing to do.", .{pattern}));
        }
    }

    // `--unused` re-locks even when the manifest did not change: the orphans it
    // found are in the LOCK, not in `require`, so removing nothing from the
    // manifest is the normal case and the re-resolve is the whole point.
    // MEASURED: `composer remove --unused` reports "Lock file operations: 0
    // installs, 0 updates, 1 removal" with an untouched `require`.
    if (removed == 0 and unused_added == 0) return 0;

    const after = try doc.output();
    if (opts.dry_run) {
        prompt.note(try std.fmt.allocPrint(allocator, "--dry-run: {s} not written.", .{mname}));
        return 0;
    }

    try util.writeFileAtomic(io, path, after);
    // The transitive modes are accepted on `remove` and cannot change its
    // outcome, in Composer as here. `setUpdateAllowList` gets the REMOVED
    // names, and by the time the update runs those packages are out of the
    // manifest, so the walk that `-w`/`-W` widens has nothing to start from.
    // MEASURED on a tree where psr/log is both a root requirement and a
    // dependency of the package being removed: `composer remove monolog/monolog`
    // leaves psr/log at 1.0.2 with no flag, with `-W`, and with
    // `--no-update-with-dependencies` alike. Expanding from the lock's record
    // of what the removed package USED to require moved it to 1.1.4 here, which
    // is a change Composer does not make.
    var settle_opts = opts;
    settle_opts.with_dependencies = false;
    settle_opts.with_all_dependencies = false;
    return try settle(allocator, io, env, root_dir, path, before, touched.items, settle_opts);
}

/// Re-lock and install, restoring the manifest if either step fails.
///
/// `touched` are the packages this edit named. They become the resolution's
/// allow-list, because `require` is a PARTIAL update in Composer and always
/// has been: adding one package must not silently bump the other forty.
///
/// A removal passes its own names, for the same reason. This used to pass none
/// — "taking a package out can only free constraints" — which made `remove` a
/// FULL resolve that could move anything. MEASURED: `RemoveCommand` starts from
/// `Request::UPDATE_LISTED_WITH_TRANSITIVE_DEPS_NO_ROOT_REQUIRE`, so Composer
/// keeps the other root requirements pinned, and `--no-update-with-dependencies`
/// narrows it to the listed packages alone. With an empty allow-list
/// `pinNames` returns before it ever reads `with_dependencies`, so all three of
/// remove's dependency flags were accepted and dropped.
fn settle(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    path: []const u8,
    before: []const u8,
    touched: []const []const u8,
    opts: Options,
) !u8 {
    if (opts.no_update) {
        prompt.note(try std.fmt.allocPrint(
            allocator,
            "--no-update: {s} written; {s} is now stale.",
            .{ rootfile.manifestName(env), try rootfile.lockName(allocator, env) },
        ));
        return 0;
    }

    const code = resolve.command(allocator, io, env, root_dir, .{
        .write = true,
        .refresh = opts.refresh,
        .ignore_unsupported = opts.ignore_unsupported,
        .scripts = opts.scripts,
        .dev = !opts.update_no_dev,
        .only = touched,
        .with_dependencies = opts.with_dependencies,
        .with_all_dependencies = opts.with_all_dependencies,
        .minimal_changes = opts.minimal_changes,
        .prefer_lowest = opts.prefer_lowest,
        .prefer_stable = opts.prefer_stable,
        .ignore_platform = opts.ignore_platform,
        .policy = opts.policy,
        // `require` and `remove` are updates in Composer too, so the pair that
        // fires is pre/post-update-cmd — and `post-update-cmd` fires at the end
        // of the install that follows, not here. With `--no-install` there is
        // no install to defer it to.
        .post_update_script = opts.no_install,
    }) catch |e| {
        try revert(io, path, before);
        return err(allocator, "resolution failed", e);
    };
    if (code != 0) {
        try revert(io, path, before);
        prompt.err(try std.fmt.allocPrint(
            allocator,
            "Resolution failed; {s} has been restored.",
            .{rootfile.manifestName(env)},
        ));
        return code;
    }

    if (opts.no_install) return 0;

    const summary = install.run(allocator, io, env, root_dir, .{
        .optimize = opts.optimize,
        .ignore_unsupported = opts.ignore_unsupported,
        .scripts = opts.scripts,
        .dev = !opts.update_no_dev,
        .ignore_platform = opts.ignore_platform,
        // Composer's require/remove carry install's autoloader options and hand
        // them to the same generator; without these the flags parsed above
        // would have been accepted and then dropped on the floor.
        .classmap_authoritative = opts.classmap_authoritative,
        .apcu = opts.apcu,
        .apcu_prefix = opts.apcu_prefix,
        .quiet_progress = opts.quiet_progress,
        .prefer = opts.prefer,
        .enforce_strict_psr = opts.strict_psr,
        // Composer's RequireCommand and RemoveCommand both drive `Installer`
        // with `update(true)`, so the script pair is the update one.
        .update = true,
        .no_plugins = opts.no_plugins,
    }) catch |e| {
        // The lock is already written and correct at this point, so the
        // manifest is NOT reverted: reverting it would put the two out of
        // agreement, which is worse than a vendor tree that is one `install`
        // behind.
        return err(allocator, "install failed", e);
    };
    return summary.exit_code;
}

fn revert(io: Io, path: []const u8, before: []const u8) !void {
    try util.writeFileAtomic(io, path, before);
}

fn err(allocator: std.mem.Allocator, what: []const u8, e: anyerror) u8 {
    prompt.err(std.fmt.allocPrint(allocator, "{s}: {s}", .{ what, @errorName(e) }) catch what);
    return 1;
}

/// The names in `section` that `pattern` selects — an exact match, or every
/// match when the pattern contains `*`.
fn matching(
    allocator: std.mem.Allocator,
    doc: jsonedit.Document,
    section: []const u8,
    pattern: []const u8,
) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;

    const value = doc.decode() catch return out.toOwnedSlice(allocator);
    if (value != .object) return out.toOwnedSlice(allocator);
    const s = value.object.get(section) orelse return out.toOwnedSlice(allocator);
    if (s != .object) return out.toOwnedSlice(allocator);

    var it = s.object.iterator();
    while (it.next()) |e| {
        if (globMatch(pattern, e.key_ptr.*)) try out.append(allocator, e.key_ptr.*);
    }
    return out.toOwnedSlice(allocator);
}

/// Case-insensitive glob where `*` matches any run of characters.
///
/// Iterative rather than recursive: the pattern comes from the command line,
/// and a recursive matcher on `*a*a*a*a*b` is a stack the user controls.
pub fn globMatch(pattern: []const u8, name: []const u8) bool {
    var p: usize = 0;
    var n: usize = 0;
    var star: ?usize = null;
    var mark: usize = 0;

    while (n < name.len) {
        if (p < pattern.len and pattern[p] == '*') {
            star = p;
            p += 1;
            mark = n;
        } else if (p < pattern.len and
            std.ascii.toLower(pattern[p]) == std.ascii.toLower(name[n]))
        {
            p += 1;
            n += 1;
        } else if (star) |at| {
            p = at + 1;
            mark += 1;
            n = mark;
        } else return false;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

/// `config.sort-packages`, read straight from the raw text so that reading it
/// cannot disagree with the manifest the edit is about to be applied to.
fn sortPackages(source: []const u8) bool {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), source, .{}) catch return false;
    if (parsed != .object) return false;
    const config = parsed.object.get("config") orelse return false;
    if (config != .object) return false;
    const v = config.object.get("sort-packages") orelse return false;
    return v == .bool and v.bool;
}

// ── choosing a constraint ─────────────────────────────────────────────────────

pub const SelectError = error{ NoStableVersion, Unresolvable };

/// The constraint to write down when the user did not give one.
///
/// `Composer\Package\Version\VersionSelector::findRecommendedRequireVersion`:
/// take the best version the project's stability floor admits, then loosen it to
/// a caret range on major.minor — `7.9.3` becomes `^7.9`, and `0.9.3` becomes
/// `^0.9.3`, because in 0.x the MINOR is the breaking-change position.
pub fn bestConstraint(
    allocator: std.mem.Allocator,
    io: Io,
    cache_dir: []const u8,
    name: []const u8,
    root: manifest.Manifest,
    /// `--fixed` — write the exact version instead of loosening it.
    fixed: bool,
) ![]const u8 {
    // A platform requirement has no packagist metadata to consult. Composer
    // answers `*` for an extension already matching the running PHP; the honest
    // general answer here is `*`, and the user can be more specific.
    if ((manifest.Dep{ .name = name, .constraint = "" }).isPlatform()) return "*";

    const floor = constraint.stabilityFromName(root.minimum_stability);
    // Every repository the project declares, not just packagist — otherwise
    // `require` on a package served by a private repository writes a constraint
    // derived from whatever PUBLIC package shares its name. See
    // `resolve.declaredVersionsOf`.
    const candidates = try resolve.declaredVersionsOf(allocator, io, root, cache_dir, name, .{
        .dev = @backingInt(floor) < @backingInt(constraint.Stability.stable),
    });

    var best: ?constraint.Version = null;
    var best_pretty: []const u8 = "";
    for (candidates) |c| {
        const v = constraint.parseVersion(c.version_normalized) orelse continue;
        // A branch cannot be loosened into a caret range, and recommending
        // `dev-main` to someone who typed a package name is not what they meant.
        if (v.isBranch()) continue;
        if (@backingInt(v.stability) < @backingInt(floor)) continue;
        if (best == null or v.order(best.?) == .gt) {
            best = v;
            best_pretty = c.version;
        }
    }

    const chosen = best orelse return SelectError.NoStableVersion;
    // `--fixed` writes what was chosen, verbatim. Loosening it to a range is
    // the opposite of what pinning a package means.
    if (fixed) return allocator.dupe(u8, best_pretty);
    return transform(allocator, chosen, best_pretty);
}

/// `VersionSelector::transformVersion`, on an already-parsed version.
fn transform(allocator: std.mem.Allocator, v: constraint.Version, pretty: []const u8) ![]const u8 {
    const base = if (v.parts[0] == 0)
        // 0.x: keep the patch, because 0.9.3 → 0.10.0 is a breaking change and
        // `^0.9` would not admit it anyway — but `^0.9.3` says so explicitly.
        try std.fmt.allocPrint(allocator, "0.{d}.{d}", .{ v.parts[1], v.parts[2] })
    else
        try std.fmt.allocPrint(allocator, "{d}.{d}", .{ v.parts[0], v.parts[1] });

    if (v.stability == .stable) return std.fmt.allocPrint(allocator, "^{s}", .{base});
    _ = pretty;
    return std.fmt.allocPrint(allocator, "^{s}@{s}", .{ base, @tagName(v.stability) });
}

// ── tests ─────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "a spec splits on the last colon or equals" {
    try testing.expectEqualStrings("psr/log", Spec.parse("psr/log").name);
    try testing.expect(Spec.parse("psr/log").constraint == null);

    const pinned = Spec.parse("psr/log:^3.0");
    try testing.expectEqualStrings("psr/log", pinned.name);
    try testing.expectEqualStrings("^3.0", pinned.constraint.?);

    const equals = Spec.parse("psr/log=^3.0");
    try testing.expectEqualStrings("psr/log", equals.name);
    try testing.expectEqualStrings("^3.0", equals.constraint.?);

    // A constraint that itself contains a colon still parses, because the split
    // is on the LAST one.
    const odd = Spec.parse("acme/pkg:dev-main");
    try testing.expectEqualStrings("acme/pkg", odd.name);
    try testing.expectEqualStrings("dev-main", odd.constraint.?);
}

test "the recommended constraint keeps the patch in 0.x and drops it above" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqualStrings("^7.9", try transform(a, constraint.parseVersion("7.9.3.0").?, "7.9.3"));
    try testing.expectEqualStrings("^0.9.3", try transform(a, constraint.parseVersion("0.9.3.0").?, "0.9.3"));
    try testing.expectEqualStrings("^1.0", try transform(a, constraint.parseVersion("1.0.0.0").?, "1.0.0"));
}

test "an unstable best version carries its stability flag" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const beta = constraint.parseVersion("2.1.0.0-beta2").?;
    try testing.expectEqualStrings("^2.1@beta", try transform(a, beta, "2.1.0-beta2"));
}

test "a glob selects several packages, an exact name selects one" {
    try testing.expect(globMatch("symfony/*", "symfony/console"));
    try testing.expect(!globMatch("symfony/*", "psr/log"));
    try testing.expect(globMatch("psr/log", "psr/log"));
    try testing.expect(globMatch("PSR/LOG", "psr/log"));
    try testing.expect(!globMatch("psr/log", "psr/log-implementation"));
    try testing.expect(globMatch("*", "anything/at-all"));
    try testing.expect(globMatch("*/*fill*", "symfony/polyfill-mbstring"));
    // The pathological pattern a recursive matcher would blow the stack on.
    // Built with @splat rather than `"a" ** 64`: array repetition with `**` does
    // not parse on the Zig 0.17 dev build hkm-kernel compiles this package with.
    const long_name: [64]u8 = @splat('a');
    try testing.expect(!globMatch("*a*a*a*a*a*a*a*a*b", &long_name));
}

test "sort-packages is read from the manifest text" {
    try testing.expect(sortPackages(
        \\{"config": {"sort-packages": true}}
    ));
    try testing.expect(!sortPackages(
        \\{"config": {"sort-packages": false}}
    ));
    try testing.expect(!sortPackages(
        \\{"name": "acme/app"}
    ));
    try testing.expect(!sortPackages("not json at all"));
}

/// Build a locked package whose `raw` carries the given JSON object.
fn lockedFrom(allocator: std.mem.Allocator, json_text: []const u8) !lockfile.Package {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json_text, .{});
    const obj = parsed.value;
    return .{
        .name = obj.object.get("name").?.string,
        .version = "1.0.0",
        .raw = obj,
    };
}

test "unused walks to a fixed point and keeps what the root reaches" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const al = arena.allocator();

    // root requires A. A requires B. C is reachable from nothing.
    const pkgs = [_]lockfile.Package{
        try lockedFrom(al, "{\"name\":\"v/a\",\"require\":{\"v/b\":\"^1.0\"}}"),
        try lockedFrom(al, "{\"name\":\"v/b\"}"),
        try lockedFrom(al, "{\"name\":\"v/c\"}"),
    };
    const root = manifest.Manifest{ .require = &.{.{ .name = "v/a", .constraint = "^1.0" }} };
    const unused = try unusedNames(al, root, &pkgs);
    try testing.expectEqual(@as(usize, 1), unused.len);
    try testing.expectEqualStrings("v/c", unused[0]);
}

test "unused counts a package that provides or replaces a required name" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const al = arena.allocator();

    // Nothing is named `psr/log-implementation` directly; v/impl PROVIDES it.
    // Reading `getNames()` as the package name alone would call v/impl unused
    // and remove something the tree depends on.
    for ([_][]const u8{ "provide", "replace" }) |key| {
        const text = try std.fmt.allocPrint(
            al,
            "{{\"name\":\"v/impl\",\"{s}\":{{\"psr/log-implementation\":\"1.0\"}}}}",
            .{key},
        );
        const pkgs = [_]lockfile.Package{try lockedFrom(al, text)};
        const root = manifest.Manifest{
            .require = &.{.{ .name = "psr/log-implementation", .constraint = "1.0" }},
        };
        const unused = try unusedNames(al, root, &pkgs);
        try testing.expectEqual(@as(usize, 0), unused.len);
    }
}

test "unused seeds from require-dev as well as require" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const al = arena.allocator();

    const pkgs = [_]lockfile.Package{
        try lockedFrom(al, "{\"name\":\"v/tool\"}"),
        try lockedFrom(al, "{\"name\":\"v/stray\"}"),
    };
    const root = manifest.Manifest{
        .require_dev = &.{.{ .name = "v/tool", .constraint = "^1.0" }},
    };
    const unused = try unusedNames(al, root, &pkgs);
    try testing.expectEqual(@as(usize, 1), unused.len);
    try testing.expectEqualStrings("v/stray", unused[0]);
}
