//! The maintenance commands — `status`, `bump`, `reinstall`, `exec`,
//! `clear-cache`, `suggests`, `fund`, `prohibits`, `home`, `diagnose`.
//!
//! Small individually, and grouped here rather than scattered because they
//! share one shape: read the installed tree or the lock, and either report on
//! it or act on one narrow part of it. None of them resolves anything.
//!
//! Two are worth reading before use:
//!
//!   * `status` compares each installed package against the reference it was
//!     installed at. It reports a package whose directory has been EDITED,
//!     which is the thing that makes an install non-reproducible and is
//!     invisible in every other report.
//!   * `bump` rewrites `require` constraints to the versions actually locked.
//!     It is the one command here that changes `composer.json`, and it changes
//!     what the project will accept in future — so it says what it did, per
//!     package, rather than reporting a count.

const std = @import("std");
const rootfile = @import("rootfile.zig");
const manifest = @import("manifest.zig");
const lockfile = @import("lock.zig");
const layout = @import("layout.zig");
const jsonedit = @import("jsonedit.zig");
const constraint = @import("constraint.zig");
const bumper = @import("bumper.zig");
const contenthash = @import("contenthash.zig");
const fetch = @import("fetch.zig");
const stamps = @import("stamps.zig");
const localrepo = @import("localrepo.zig");
const util = @import("util.zig");
const prompt = @import("report.zig");
const scripts = @import("scripts.zig");

const Io = std.Io;
const Dir = std.Io.Dir;
const EnvMap = std.process.Environ.Map;

// ── status ────────────────────────────────────────────────────────────────────

/// `hkm ppkg status` — which installed packages are not what the lock asks for.
///
/// Two records are read, and a package is reported as matching only when
/// neither contradicts the lock:
///
///   * `vendor/composer/installed.json` — what the TREE declares it holds,
///     written by whichever tool installed last, so it is the only one of the
///     two that says anything about a package ppkg did not place;
///   * the cache-side stamp table (`stamps.zig`) — the reference ppkg's own
///     last install gave the directory.
///
/// It read the stamp table alone until 2026-12-30, and that made the headline
/// false in the ordinary case: a package with no stamp was counted as "not
/// checked" and then included in the `N package(s) match the lock` total, so a
/// tree a `composer install` had put back at an older version was reported
/// green. MEASURED on a tree holding acme/lib 1.0.0 under a lock naming 1.1.0
/// with no stamp for it: `✓ 1 package(s) match the lock`, exit 0.
///
/// This is NOT `composer status`, which asks a different question — whether a
/// source-installed package has local modifications — and answers `No local
/// changes` on exactly the tree above (measured, 2.11.4). The divergence is
/// declared in `docs/COMPOSER-PARITY.md`.
pub fn status(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
) !u8 {
    return statusWithScripts(allocator, io, env, root_dir, .{});
}

/// `status` with the script options the command line resolved (`--no-scripts`,
/// the PHP binary, `@composer`'s path). The script events bracket the comparison
/// as Composer's `StatusCommand` does: `pre-status-cmd` runs first and a failure
/// there ends the command with that exit code, and `post-status-cmd` runs after
/// the comparison whatever it found. Composer dispatches it unconditionally
/// (`StatusCommand.php` line 74, read from the 2.11.2 phar).
///
/// `status` itself passes default options, so a caller that has not switched to
/// this function gets the events with the defaults and no `--no-scripts`.
pub fn statusWithScripts(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    script_opts: scripts.Options,
) !u8 {
    const root = (try manifest.readRoot(allocator, io, env, root_dir)) orelse manifest.Manifest{};
    const lay = try layout.resolve(allocator, env, root_dir, root);

    const pre = try scripts.run(allocator, io, env, lay, .pre_status_cmd, script_opts);
    if (pre != 0) return pre;
    const code = try statusBody(allocator, io, env, root_dir, lay);
    _ = try scripts.run(allocator, io, env, lay, .post_status_cmd, script_opts);
    return code;
}

fn statusBody(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    lay: layout.Layout,
) !u8 {
    const lock = lockfile.read(allocator, io, env, root_dir) catch {
        prompt.err(try std.fmt.allocPrint(
            allocator,
            "No {s} here.",
            .{try rootfile.lockName(allocator, env)},
        ));
        return error.NoLockFile;
    };
    const packages = try lock.selected(allocator, true);

    var changed: usize = 0;
    var missing: usize = 0;
    var unchecked: usize = 0;
    var matched: usize = 0;

    // What the tree declares it holds, and what ppkg's own last install put
    // there. Both, because neither covers the other: the first is the only one
    // that speaks for a package this tool did not place, and the second the
    // only one that speaks for the FILES rather than the metadata.
    const cache_dir = try fetch.cacheRoot(allocator, env, root_dir);
    const table = stamps.read(allocator, io, cache_dir, lay.vendor);
    const tree = localrepo.read(allocator, io, lay.vendor);

    for (packages) |pkg| {
        const dir = try std.fs.path.join(allocator, &.{ lay.vendor, pkg.name });
        if (!util.dirExists(Dir.cwd(), io, dir)) {
            missing += 1;
            prompt.item(pkg.name, "not installed");
            continue;
        }

        // A path repository is a SYMLINK into the user's own source tree, which
        // they edit; it is permanently "modified" by design and its metadata
        // says nothing about its contents. Named as unchecked rather than
        // counted as matching, which is the difference this command owes the
        // reader.
        if (pkg.dist.kind == .path) {
            unchecked += 1;
            continue;
        }

        // The tree's own record first, because it is the one Composer compares
        // a lock against and the one every other tool reads.
        if (tree.get(pkg.name)) |present| {
            const locked = localrepo.Present.fromObject(allocator, pkg.raw);
            if (!present.same(locked)) {
                changed += 1;
                prompt.item(pkg.name, try driftLine(allocator, present, locked));
                continue;
            }
        }

        // Then ppkg's own, which can disagree with a metadata row that agrees:
        // it records what was PLACED. No entry is no evidence either way — a
        // cleared cache, or a package another tool installed — so the verdict
        // falls to installed.json, and when that had no row either the package
        // is unchecked and said to be.
        if (table.get(pkg.name)) |want| {
            if (!std.mem.eql(u8, want, pkg.dist.reference)) {
                changed += 1;
                prompt.item(pkg.name, try std.fmt.allocPrint(
                    allocator,
                    "placed at {s}, lock says {s}",
                    .{ shortRef(want), shortRef(pkg.dist.reference) },
                ));
                continue;
            }
            matched += 1;
            continue;
        }
        if (tree.get(pkg.name) != null) {
            matched += 1;
        } else {
            unchecked += 1;
            prompt.item(pkg.name, "installed, but neither installed.json nor this tool's cache says what is there");
        }
    }

    prompt.blank();
    if (changed == 0 and missing == 0) {
        // `matched` and not `packages.len`: a package nothing could speak for
        // was folded into that total before, so a tree holding the wrong
        // version was reported as matching the lock.
        prompt.ok(try std.fmt.allocPrint(
            allocator,
            "{d} package(s) match the lock{s}.",
            .{
                matched,
                if (unchecked > 0)
                    try std.fmt.allocPrint(allocator, ", {d} not checked", .{unchecked})
                else
                    "",
            },
        ));
        return 0;
    }
    // "at a different version" was wrong for the branch case, where the version
    // string is identical and the commit is not — see `driftLine`. The phrase
    // "match the lock" is deliberately absent: it belongs to the green headline
    // alone, and a suite row greps for it to prove this command does not claim
    // a stale tree is current.
    prompt.warn(try std.fmt.allocPrint(
        allocator,
        "{d} are not what the lock asks for, {d} not installed. Run `ppkg install`.",
        .{ changed, missing },
    ));
    return 1;
}

/// Which difference to NAME, for a package the tree and the lock disagree about.
///
/// The version where the versions differ, and the reference where they do not —
/// because a branch constraint keeps one version string across every commit on
/// it, and `installed as 8.1.x-dev, lock says 8.1.x-dev` tells the reader
/// nothing at all. MEASURED on this repository's own tree, where symfony/cache
/// sits at `8.1.x-dev` under a lock naming `8.1.x-dev` and a different commit:
/// a real drift Composer re-places too, reported by a line that repeated itself.
///
/// The versions printed are the PRETTY ones. `8.1.9999999.9999999-dev` is what
/// the comparison reads and is not a version any reader of this command has seen
/// written anywhere.
fn driftLine(
    allocator: std.mem.Allocator,
    present: localrepo.Present,
    locked: localrepo.Present,
) ![]const u8 {
    const have = if (present.pretty.len > 0) present.pretty else present.version;
    const want = if (locked.pretty.len > 0) locked.pretty else locked.version;
    if (!std.mem.eql(u8, have, want)) {
        return std.fmt.allocPrint(allocator, "installed as {s}, lock says {s}", .{ have, want });
    }
    return std.fmt.allocPrint(allocator, "{s} installed at {s}, lock says {s}", .{
        have,
        shortRef(refOf(present)),
        shortRef(refOf(locked)),
    });
}

/// The reference that identifies what a row holds: the dist's, or the source's
/// when there is no dist. The same precedence `install` records.
fn refOf(p: localrepo.Present) []const u8 {
    if (p.dist_reference.len > 0) return p.dist_reference;
    return p.source_reference;
}

test "status names the version when versions differ, and the reference when they do not" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const present: localrepo.Present = .{
        .version = "8.1.0.0",
        .pretty = "v8.1.10",
        .dist_reference = "77aaed12441eff519d7028cb851f893d7969f768",
    };
    const locked: localrepo.Present = .{
        .version = "8.1.0.0",
        .pretty = "v8.1.15",
        .dist_reference = "89ea0aace7cb0187ad0e1977a4f7ab0473a82063",
    };
    try std.testing.expectEqualStrings(
        "installed as v8.1.10, lock says v8.1.15",
        try driftLine(a, present, locked),
    );

    // The branch case: one version string, two commits. Naming the version here
    // prints it twice and says nothing.
    var branch_present = present;
    var branch_locked = locked;
    branch_present.pretty = "8.1.x-dev";
    branch_locked.pretty = "8.1.x-dev";
    try std.testing.expectEqualStrings(
        "8.1.x-dev installed at 77aaed12, lock says 89ea0aac",
        try driftLine(a, branch_present, branch_locked),
    );

    // No dist at all — a source-only package — falls back to the source
    // reference rather than printing two empty strings.
    const src_present: localrepo.Present = .{ .pretty = "dev-main", .source_reference = "1111111aaaa" };
    const src_locked: localrepo.Present = .{ .pretty = "dev-main", .source_reference = "2222222bbbb" };
    try std.testing.expectEqualStrings(
        "dev-main installed at 1111111a, lock says 2222222b",
        try driftLine(a, src_present, src_locked),
    );
}

fn shortRef(ref: []const u8) []const u8 {
    return if (ref.len > 8) ref[0..8] else ref;
}

// ── bump ──────────────────────────────────────────────────────────────────────

pub const BumpOptions = struct {
    /// Only report; write nothing. Composer exits 1 from a dry run that found
    /// something to change, so a CI job can fail on an un-bumped manifest.
    dry_run: bool = false,
    /// `--dev-only` (`-D`): only `require-dev`.
    dev_only: bool = false,
    /// `--no-dev-only` (`-R`): only `require`.
    no_dev_only: bool = false,
    /// The `packages` argument: name patterns restricting what is bumped.
    /// Empty means every requirement.
    only: []const []const u8 = &.{},
    /// The installed versions to bump TO, when the caller already knows them.
    ///
    /// `--bump-after-update --dry-run` writes no lock, so reading one back off
    /// disk would bump to the versions that were there BEFORE the update —
    /// which is to say, to nothing. Composer's own `doBump` reads the lock
    /// TRANSACTION rather than the file for exactly this reason.
    versions: []const Pinned = &.{},
    /// What the library warning offers as the way to bump dev requirements
    /// alone. Composer passes `--bump-after-update=dev` here when the updater
    /// calls this, because `--dev-only` is not a flag `update` has.
    dev_only_hint: []const u8 = "--dev-only",
};

/// `ppkg bump` — raise each constraint's floor to the version the lock pins.
///
/// `"^7.0"` with 7.9.2 locked becomes `"^7.9.2"`. What this buys is that a
/// FRESH install of the project cannot silently resolve to an older version
/// than the one that was tested; what it costs is that the manifest now
/// describes the tested set rather than the supported range, which is wrong for
/// a library and right for an application. Composer says the same in its own
/// help, warns when the root `type` is not `project`, and the command exists
/// for the application case.
///
/// The rewrite itself is `bumper.bumpRequirement` — NOT `"^" ++ version`, which
/// is what this used to do and which got the constraint wrong four different
/// ways. See that file.
pub fn bump(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    opts: BumpOptions,
) !u8 {
    const display = try std.fmt.allocPrint(allocator, "./{s}", .{rootfile.manifestName(env)});
    const path = try rootfile.manifestPath(allocator, env, root_dir);
    const source = Dir.cwd().readFileAlloc(io, path, allocator, .limited(8 * 1024 * 1024)) catch {
        prompt.err(try std.fmt.allocPrint(allocator, "{s} is not readable.", .{display}));
        return 1;
    };
    const root = try manifest.parse(allocator, source);

    // Composer reads the LOCK when there is one, and the installed tree when
    // there is not — and refuses outright when the lock no longer describes the
    // manifest, because bumping to versions nobody has resolved writes a
    // constraint the next install may not be able to satisfy.
    var installed: []const Pinned = opts.versions;
    if (lockfile.read(allocator, io, env, root_dir)) |lock| {
        // The freshness gate runs even when the caller supplied the versions.
        // MEASURED 2026-12-24: `composer update --bump-after-update --dry-run`
        // after a manifest edit prints the update it WOULD make, then refuses
        // to bump and exits 2 — because the dry run leaves the lock file
        // untouched and `doBump` checks the FILE. Arguably a wart; reproducing
        // it is the point.
        if (lock.content_hash.len > 0) {
            const want = contenthash.of(allocator, source) catch "";
            if (want.len > 0 and !std.mem.eql(u8, lock.content_hash, want)) {
                prompt.err("The lock file is not up to date with the latest changes in composer.json. Run the appropriate `update` to fix that before you use the `bump` command.");
                return lock_outdated;
            }
        }
        if (opts.versions.len == 0) {
            const packages = try lock.selected(allocator, true);
            var list: std.ArrayList(Pinned) = .empty;
            for (packages) |p| try list.append(allocator, .{ .name = p.name, .version = p.version });
            installed = try list.toOwnedSlice(allocator);
        }
    } else |_| {
        if (opts.versions.len == 0) {
            const lay = try layout.resolve(allocator, env, root_dir, root);
            const manifests = manifest.readInstalled(allocator, io, lay.vendor) catch &.{};
            var list: std.ArrayList(Pinned) = .empty;
            for (manifests) |m| try list.append(allocator, .{ .name = m.name, .version = m.version });
            installed = try list.toOwnedSlice(allocator);
        }
    }

    // The library warning. `kind` defaults to "library", so whether the key was
    // WRITTEN decides the two extra lines — Composer tests `isset($contents['type'])`
    // on the raw document, not the loaded package.
    if (!std.mem.eql(u8, root.kind, "project") and !opts.dev_only) {
        prompt.warn("Warning: Bumping dependency constraints is not recommended for libraries as it will narrow down your dependencies and may cause problems for your users.");
        if (!hasTopLevelKey(allocator, source, "type")) {
            prompt.warn("If your package is not a library, you can explicitly specify the \"type\" by using \"composer config type project\".");
            prompt.warn(try std.fmt.allocPrint(
                allocator,
                "Alternatively you can use {s} to only bump dependencies within \"require-dev\".",
                .{opts.dev_only_hint},
            ));
        }
    }

    var doc = try jsonedit.Document.init(allocator, source);
    var changes: usize = 0;
    var lines: std.ArrayList([]const u8) = .empty;

    const sections = [_]struct { name: []const u8, deps: []const manifest.Dep }{
        .{ .name = "require", .deps = if (opts.dev_only) &.{} else root.require },
        .{ .name = "require-dev", .deps = if (opts.no_dev_only) &.{} else root.require_dev },
    };

    for (sections) |section| {
        for (section.deps) |dep| {
            // A platform requirement has no installed version to bump to, and
            // pinning `php` to the exact patch the developer happens to run is
            // how a project stops installing on every other machine.
            if (dep.isPlatform()) continue;
            if (!selectedForBump(dep.name, opts.only)) continue;

            const version = versionOf(installed, dep.name) orelse continue;
            const want = try bumper.bumpRequirement(allocator, dep.constraint, version);
            if (std.mem.eql(u8, want, dep.constraint)) continue;

            _ = try doc.addLink(section.name, dep.name, want, false);
            changes += 1;
            try lines.append(allocator, try std.fmt.allocPrint(
                allocator,
                " - {s}.{s}: {s}",
                .{ section.name, dep.name, want },
            ));
        }
    }

    if (changes == 0) {
        prompt.plain(try std.fmt.allocPrint(allocator, "No requirements to update in {s}.", .{display}));
        return 0;
    }

    if (opts.dry_run) {
        prompt.plain(try std.fmt.allocPrint(allocator, "{s} would be updated with:", .{display}));
        for (lines.items) |line| prompt.plain(line);
        // A dry run with changes is a FAILURE exit, so `bump --dry-run` works
        // as a CI gate. Composer: `return self::ERROR_GENERIC`.
        return 1;
    }

    const updated = try doc.output();
    try util.writeFileAtomic(io, path, updated);

    // The manifest just changed, so the lock's content-hash no longer matches
    // it. Composer calls `$locker->updateHash()` here: without it, the very
    // next command refuses with "the lock file is not up to date".
    try refreshLockHash(allocator, io, env, root_dir, updated);

    prompt.plain(try std.fmt.allocPrint(
        allocator,
        "{s} has been updated ({d} changes).",
        .{ display, changes },
    ));
    return 0;
}

/// Composer's `BumpCommand::ERROR_LOCK_OUTDATED`. Distinct from the generic 1,
/// so a caller can tell "nothing to do" from "your lock is stale".
pub const lock_outdated: u8 = 2;

/// A name and the version installed for it — the lock's rows, or the installed
/// tree's when there is no lock.
pub const Pinned = struct { name: []const u8, version: []const u8 };

fn versionOf(packages: []const Pinned, name: []const u8) ?[]const u8 {
    for (packages) |p| {
        if (std.ascii.eqlIgnoreCase(p.name, name)) return p.version;
    }
    return null;
}

/// `BasePackage::packageNamesToRegexp` over the `packages` argument: a filter
/// entry may carry a constraint (`acme/lib:^2`), which Composer strips before
/// matching, so `ppkg bump acme/lib:^2` bumps `acme/lib` to whatever is
/// installed rather than to `^2`.
fn selectedForBump(name: []const u8, only: []const []const u8) bool {
    if (only.len == 0) return true;
    for (only) |raw| {
        const pattern = raw[0 .. std.mem.indexOfAny(u8, raw, ":= ") orelse raw.len];
        if (globMatch(pattern, name)) return true;
    }
    return false;
}

/// True when `key` is written at the top level of the document, however it is
/// spelled — `"type": "library"` and no `type` at all load to the same package
/// and print different warnings.
fn hasTopLevelKey(allocator: std.mem.Allocator, source: []const u8, key: []const u8) bool {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, source, .{}) catch return false;
    if (parsed != .object) return false;
    return parsed.object.get(key) != null;
}

/// Rewrite the lock's `content-hash` for a manifest that just changed.
///
/// Best effort: a project with no lock has nothing to refresh, and a lock this
/// cannot parse is left exactly as it was rather than half-written.
fn refreshLockHash(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    manifest_source: []const u8,
) !void {
    const name = try rootfile.lockName(allocator, env);
    const path = try std.fs.path.join(allocator, &.{ root_dir, name });
    const source = Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024 * 1024)) catch return;
    const hash = contenthash.of(allocator, manifest_source) catch return;

    var doc = jsonedit.Document.init(allocator, source) catch return;
    _ = doc.addMainKey("content-hash", .{ .string = hash }) catch return;
    const out = doc.output() catch return;
    try util.writeFileAtomic(io, path, out);
}

// ── reinstall ─────────────────────────────────────────────────────────────────

/// `hkm ppkg reinstall <pkg>…` — delete the named directories so the next
/// install replaces them.
///
/// Deliberately does NOT run the install itself. Deleting is the irreversible
/// half, and a command that deletes and then fails to re-fetch (offline, a
/// removed tag) has taken a working tree apart; leaving the install as a
/// separate step means the user sees the deletion succeed before anything
/// depends on the network.
/// Remove the packages a `reinstall` names, and report how many went.
///
/// Returns the COUNT rather than an exit code: Composer's `reinstall` removes
/// and then puts back in one command (MEASURED 2026-12-23: `composer reinstall
/// psr/log` prints "Removing" then "Installing" and leaves the tree whole), so
/// the caller runs the installer afterwards. This used to end with "Run `ppkg
/// install` to put them back", which left the operator with a deliberately
/// broken tree and no indication that Composer would not have done that.
pub fn reinstall(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    patterns: []const []const u8,
    /// `--type` — reinstall every package of these types. Repeatable, and
    /// usable instead of naming packages.
    types: []const []const u8,
) !usize {
    if (patterns.len == 0 and types.len == 0) {
        prompt.err("Nothing to reinstall. Give at least one package name, or --type.");
        return 0;
    }

    const root = (try manifest.readRoot(allocator, io, env, root_dir)) orelse manifest.Manifest{};
    const lay = try layout.resolve(allocator, env, root_dir, root);
    const cache_dir = try fetch.cacheRoot(allocator, env, root_dir);
    const table = stamps.read(allocator, io, cache_dir, lay.vendor);

    const lock = lockfile.read(allocator, io, env, root_dir) catch {
        prompt.err(try std.fmt.allocPrint(
            allocator,
            "No {s} here.",
            .{try rootfile.lockName(allocator, env)},
        ));
        return error.NoLockFile;
    };
    const packages = try lock.selected(allocator, true);

    var removed: usize = 0;
    for (packages) |pkg| {
        var wanted = false;
        for (patterns) |p| {
            if (globMatch(p, pkg.name)) wanted = true;
        }
        // `--type` selects on the lock's own `type`, which is what Composer
        // filters on. It is an OR with the names, so `reinstall --type library`
        // needs no package argument at all.
        for (types) |t| {
            if (std.mem.eql(u8, t, pkg.kind)) wanted = true;
        }
        if (!wanted) continue;

        const dir = try std.fs.path.join(allocator, &.{ lay.vendor, pkg.name });
        // Never delete a path repository: `dest` is a symlink into the user's
        // own source tree, and removing the TARGET would delete their work.
        // The record says which packages were FETCHED; anything absent from it
        // is either a link or something this tool did not place.
        if (table.get(pkg.name) == null) {
            prompt.muted(try std.fmt.allocPrint(allocator, "  {s} skipped (not a fetched package)", .{pkg.name}));
            continue;
        }

        Dir.cwd().deleteTree(io, dir) catch {
            prompt.warn(try std.fmt.allocPrint(allocator, "{s}: could not be removed.", .{pkg.name}));
            continue;
        };
        removed += 1;
        prompt.item(pkg.name, "removed");
    }

    if (removed == 0) {
        prompt.note("Nothing matched.");
        return 0;
    }
    return removed;
}

// ── exec ──────────────────────────────────────────────────────────────────────

/// The extensions `cmd.exe` tries after a bare name, in the order it tries
/// them. `PATHEXT` is the variable's own definition; Windows' default applies
/// when it is unset.
pub const default_pathext = ".COM;.EXE;.BAT;.CMD";

/// The file names `exec` may run for `name`, most preferred first.
///
/// Composer does not probe at all. It hands the name to the shell, and
/// `cmd.exe` resolves a bare name through `PATHEXT`, in that variable's order
/// — so `.EXE` is tried before `.BAT` because `cmd.exe` tries it first, not
/// because this package prefers it. On Windows the extensionless file is not a
/// candidate: it is the Unix proxy, a shell script that Windows cannot run.
pub fn binaryCandidates(
    allocator: std.mem.Allocator,
    name: []const u8,
    pathext: []const u8,
    windows: bool,
) ![]const []const u8 {
    if (!windows) return allocator.dupe([]const u8, &.{name});

    var exts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, pathext, ';');
    while (it.next()) |raw| {
        const ext = std.mem.trim(u8, raw, " ");
        if (ext.len > 0) try exts.append(allocator, ext);
    }

    // A name that already carries an executable extension is run as given.
    for (exts.items) |ext| {
        if (std.ascii.endsWithIgnoreCase(name, ext)) return allocator.dupe([]const u8, &.{name});
    }

    var out: std.ArrayList([]const u8) = .empty;
    for (exts.items) |ext| {
        try out.append(allocator, try std.fmt.allocPrint(allocator, "{s}{s}", .{ name, ext }));
    }
    return out.toOwnedSlice(allocator);
}

/// The file in `bin_dir` that `name` runs as, or null when none exists.
fn resolveBinary(
    allocator: std.mem.Allocator,
    io: Io,
    bin_dir: []const u8,
    name: []const u8,
    pathext: []const u8,
    windows: bool,
) !?[]const u8 {
    for (try binaryCandidates(allocator, name, pathext, windows)) |candidate| {
        const path = try std.fs.path.join(allocator, &.{ bin_dir, candidate });
        if (util.fileExists(io, path)) return path;
    }
    return null;
}

/// What `exec --list` shows, as Composer's `ExecCommand::getBinaries` builds
/// it: the bin directory's entries, sorted the way `glob()` sorts them, with
/// dotfiles absent (`glob('*')` skips them) and directories present (it does
/// not exclude them). An entry `x.bat` is dropped when the entry immediately
/// before it is `x` — the Windows launcher of a binary already listed.
///
/// `entries` must be the raw directory listing; this sorts it.
pub fn visibleBinaries(allocator: std.mem.Allocator, entries: []const []const u8) ![]const []const u8 {
    var sorted: std.ArrayList([]const u8) = .empty;
    for (entries) |e| {
        if (e.len == 0 or e[0] == '.') continue;
        try sorted.append(allocator, e);
    }
    std.mem.sort([]const u8, sorted.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);

    var out: std.ArrayList([]const u8) = .empty;
    var previous: ?[]const u8 = null;
    for (sorted.items) |name| {
        // Composer compares against the last entry it KEPT, and only sets
        // `$previousBin` when it keeps one, so a skipped `.bat` never becomes
        // the reference for the next.
        if (previous) |p| {
            if (name.len == p.len + 4 and std.mem.startsWith(u8, name, p) and
                std.mem.eql(u8, name[p.len..], ".bat")) continue;
        }
        previous = name;
        try out.append(allocator, name);
    }
    return out.toOwnedSlice(allocator);
}

/// Whether `PATH` already names `dir` as one of its entries. Composer checks
/// this before prepending the bin directory, so a PATH that already carries it
/// is not made to carry it twice.
fn pathHas(path: []const u8, dir: []const u8, sep: u8) bool {
    var it = std.mem.tokenizeScalar(u8, path, sep);
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, dir)) return true;
    }
    return false;
}

/// `hkm ppkg exec <binary> [args…]` — run something from the bin directory.
///
/// The point is the PATH: a project's own `phpunit` runs, not whichever one is
/// installed globally. With no arguments, or `--list`, it LISTS what is
/// available, which is what `composer exec --list` does and what someone typing
/// the command blind actually wants.
pub fn exec(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    argv_in: []const []const u8,
) !u8 {
    const root = (try manifest.readRoot(allocator, io, env, root_dir)) orelse manifest.Manifest{};
    const lay = try layout.resolve(allocator, env, root_dir, root);
    const windows = scripts.Shell.native == .cmd;

    // `--` ends the options, as Composer's `[--] [<binary>]` usage does.
    var argv = argv_in;
    if (argv.len > 0 and std.mem.eql(u8, argv[0], "--")) argv = argv[1..];

    if (argv.len == 0 or std.mem.eql(u8, argv[0], "--list") or std.mem.eql(u8, argv[0], "-l")) {
        var dir = Dir.cwd().openDir(io, lay.bin, .{ .iterate = true }) catch {
            // Composer throws here, and exits 1: an empty bin-dir is not a
            // success to report.
            prompt.err(try std.fmt.allocPrint(
                allocator,
                "No binaries found in {s} or in bin-dir ({s})",
                .{ rootfile.manifestName(env), lay.bin },
            ));
            return 1;
        };
        defer dir.close(io);

        var names: std.ArrayList([]const u8) = .empty;
        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            try names.append(allocator, try allocator.dupe(u8, entry.name));
        }
        const shown = try visibleBinaries(allocator, names.items);
        if (shown.len == 0) {
            prompt.err(try std.fmt.allocPrint(
                allocator,
                "No binaries found in {s} or in bin-dir ({s})",
                .{ rootfile.manifestName(env), lay.bin },
            ));
            return 1;
        }

        prompt.section("Available binaries");
        for (shown) |name| prompt.item(name, "");
        prompt.blank();
        return 0;
    }

    const pathext = env.get("PATHEXT") orelse default_pathext;
    const binary = (try resolveBinary(allocator, io, lay.bin, argv[0], pathext, windows)) orelse {
        prompt.err(try std.fmt.allocPrint(
            allocator,
            "'{s}' is not in {s}. Run `ppkg exec` with no arguments to see what is.",
            .{ argv[0], lay.label(allocator, lay.bin) },
        ));
        return 1;
    };

    // A Windows batch file runs only through the command interpreter; CreateProcess
    // would not run it as the program. `cmd /d /c` is what the shell does for
    // Composer's `exec`, with the binary and its arguments passed after it.
    var full: std.ArrayList([]const u8) = .empty;
    if (windows and (std.ascii.endsWithIgnoreCase(binary, ".bat") or std.ascii.endsWithIgnoreCase(binary, ".cmd"))) {
        try full.append(allocator, env.get("COMSPEC") orelse "cmd.exe");
        try full.appendSlice(allocator, &.{ "/d", "/c", binary });
    } else {
        try full.append(allocator, binary);
    }
    try full.appendSlice(allocator, argv[1..]);

    // The bin directory goes on PATH for the same reason it does for scripts:
    // a tool that shells out to a sibling tool must find the project's copy.
    // Windows names the variable `Path` when the environment came that way.
    const sep = scripts.Shell.native.pathSeparator();
    const path_key: []const u8 = if (env.get("PATH") == null and env.get("Path") != null) "Path" else "PATH";
    const old_path = env.get(path_key) orelse "";

    var child_env: EnvMap = .init(allocator);
    var envs = env.iterator();
    while (envs.next()) |e| try child_env.put(e.key_ptr.*, e.value_ptr.*);
    if (!pathHas(old_path, lay.bin, sep)) {
        try child_env.put(path_key, try std.fmt.allocPrint(allocator, "{s}{c}{s}", .{ lay.bin, sep, old_path }));
    }

    var child = std.process.spawn(io, .{
        .argv = full.items,
        .environ_map = &child_env,
        .cwd = .{ .path = lay.root },
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    }) catch {
        prompt.err(try std.fmt.allocPrint(allocator, "Could not run '{s}'.", .{argv[0]}));
        return 1;
    };

    return switch (child.wait(io) catch return 1) {
        .exited => |code| code,
        else => 1,
    };
}

// ── clear-cache ───────────────────────────────────────────────────────────────

/// `hkm ppkg clear-cache` — empty the download and metadata cache.
pub fn clearCache(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
) !u8 {
    const dir = try fetch.cacheRoot(allocator, env, root_dir);
    if (!util.dirExists(Dir.cwd(), io, dir)) {
        prompt.note(try std.fmt.allocPrint(allocator, "Nothing cached in {s}.", .{dir}));
        return 0;
    }

    Dir.cwd().deleteTree(io, dir) catch {
        prompt.err(try std.fmt.allocPrint(allocator, "Could not clear {s}.", .{dir}));
        return 1;
    };
    prompt.ok(try std.fmt.allocPrint(allocator, "Cleared {s}", .{dir}));
    return 0;
}

// ── shared ────────────────────────────────────────────────────────────────────

/// Case-insensitive glob, `*` matching any run. The same matcher `remove` uses.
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

// ── tests ─────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "a bump reads the version a lock pins, verbatim" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const packages = [_]Pinned{
        .{ .name = "a/stable", .version = "v7.9.2" },
        .{ .name = "b/branch", .version = "dev-main" },
        .{ .name = "c/branch", .version = "2.0.x-dev" },
    };

    // Verbatim, leading `v` and all: normalising it is the bumper's job, and
    // doing it twice is how `v7.9.2` became `^v7.9.2` once.
    try testing.expectEqualStrings("v7.9.2", versionOf(&packages, "a/stable").?);
    try testing.expect(versionOf(&packages, "nobody/here") == null);
    // Package names are matched case-insensitively, as everywhere else.
    try testing.expectEqualStrings("v7.9.2", versionOf(&packages, "A/Stable").?);

    // And a branch lock leaves the constraint alone.
    try testing.expectEqualStrings("^1.0", try bumper.bumpRequirement(a, "^1.0", "dev-main"));
}

test "the packages argument filters by pattern, constraint and all" {
    try testing.expect(selectedForBump("acme/lib", &.{}));
    try testing.expect(selectedForBump("acme/lib", &.{"acme/*"}));
    try testing.expect(!selectedForBump("psr/log", &.{"acme/*"}));

    // Composer strips `{[:= ].+}` from each filter before matching, so a
    // constraint written there restricts WHICH package is bumped and never
    // what it is bumped to.
    try testing.expect(selectedForBump("acme/lib", &.{"acme/lib:^2.0"}));
    try testing.expect(selectedForBump("acme/lib", &.{"acme/lib=^2.0"}));
    try testing.expect(!selectedForBump("acme/other", &.{"acme/lib:^2.0"}));
}

test "a short reference is short, and a short one is left alone" {
    try testing.expectEqualStrings("abc12345", shortRef("abc1234567890"));
    try testing.expectEqualStrings("abc", shortRef("abc"));
}

test "the glob matcher is the one remove uses" {
    try testing.expect(globMatch("symfony/*", "symfony/console"));
    try testing.expect(!globMatch("symfony/*", "psr/log"));
    try testing.expect(globMatch("psr/log", "PSR/LOG"));
}

test "on Unix the bare name is the only candidate" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const got = try binaryCandidates(arena.allocator(), "phpunit", default_pathext, false);
    try testing.expectEqual(@as(usize, 1), got.len);
    try testing.expectEqualStrings("phpunit", got[0]);
}

test "on Windows the candidates follow PATHEXT order, never the extensionless proxy" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const got = try binaryCandidates(arena.allocator(), "phpunit", default_pathext, true);
    try testing.expectEqual(@as(usize, 4), got.len);
    try testing.expectEqualStrings("phpunit.COM", got[0]);
    try testing.expectEqualStrings("phpunit.EXE", got[1]);
    try testing.expectEqualStrings("phpunit.BAT", got[2]);
    try testing.expectEqualStrings("phpunit.CMD", got[3]);
}

test "a name that already carries a PATHEXT extension is run as given" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const got = try binaryCandidates(arena.allocator(), "phpunit.bat", default_pathext, true);
    try testing.expectEqual(@as(usize, 1), got.len);
    try testing.expectEqualStrings("phpunit.bat", got[0]);
}

test "PATHEXT from the environment replaces the default order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const got = try binaryCandidates(arena.allocator(), "tool", ".CMD;.BAT", true);
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expectEqualStrings("tool.CMD", got[0]);
}

test "exec --list hides a .bat whose bare launcher is listed just before it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Given in directory order, which is not sorted order.
    const got = try visibleBinaries(a, &.{ "phpunit.bat", "phpunit", ".hidden", "console", "console.bat" });
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expectEqualStrings("console", got[0]);
    try testing.expectEqualStrings("phpunit", got[1]);
}

test "exec --list keeps a .bat whose bare name is not adjacent" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // "x-foo" sorts between "x" and "x.bat", so "x.bat" is not the launcher
    // of the entry before it — Composer compares with the previous entry only.
    const got = try visibleBinaries(arena.allocator(), &.{ "x", "x-foo", "x.bat" });
    try testing.expectEqual(@as(usize, 3), got.len);
}

test "PATH already naming the bin directory is not prepended twice" {
    try testing.expect(pathHas("/usr/bin:/work/vendor/bin:/bin", "/work/vendor/bin", ':'));
    try testing.expect(!pathHas("/usr/bin:/work/vendor/bin/extra", "/work/vendor/bin", ':'));
    try testing.expect(pathHas("C:\\a;C:\\proj\\vendor\\bin", "C:\\proj\\vendor\\bin", ';'));
}
