//! `ppkg zig` — the operations themselves: init, require, install, update,
//! remove and list.
//!
//! The split here is the one the rest of this tool keeps: this module decides
//! and writes, and says NOTHING. Every operation returns a `Report` describing
//! what it did, and `cli.zig` renders it. A library that printed would be
//! deciding the host's interface for it ([R12](../docs/COMPOSER-PARITY.md)).
//!
//! ## install
//!
//! ```
//! ppkg.json ──resolve──▶ ppkg.lock ──▶ build.zig.zon (.dependencies)
//!                 │                 └─▶ ppkg_deps.zig (the build hook)
//!                 └── skipped entirely when the lock already answers
//!                     the manifest, which `content-hash` decides
//! ```
//!
//! That skip is the whole value of the lock: a second machine, or CI, resolves
//! nothing, lists no refs, and gets the same bytes. It is `composer install`
//! versus `composer update`, and the same rule decides which you got.
//!
//! ## What install will not do
//!
//! `build.zig.zon`'s `.dependencies` is generated, so a dependency added with
//! `zig fetch --save` behind ppkg's back would be silently deleted by the next
//! install. It is not: install REFUSES and names it. Silently discarding
//! somebody's dependency is the failure this project treats as the worst kind —
//! it looks like success and the build breaks later, somewhere else. `--prune`
//! says to drop them on purpose.

const std = @import("std");
const util = @import("util.zig");
const constraint = @import("constraint.zig");
const zigfetch = @import("zigfetch.zig");
const zigpkg = @import("zigpkg.zig");
const zigproj = @import("zigproj.zig");

const Io = std.Io;
const Dir = std.Io.Dir;
const EnvMap = std.process.Environ.Map;

/// The generated build hook. One file, named for what wrote it.
pub const hook_basename = "ppkg_deps.zig";

pub const Error = error{
    /// No `ppkg.json`. `require` creates one; `install` will not, because
    /// installing from nothing is a question, not an answer.
    NoManifest,
    /// `--frozen-lockfile` and the lock does not answer the manifest.
    LockOutOfDate,
    /// A lock exists, and `install` — which resolves nothing — found a
    /// requirement it does not answer.
    LockMissingRequirement,
    /// `build.zig.zon` holds dependencies the manifest does not, and `--prune`
    /// was not given.
    UnmanagedDependencies,
    /// No `build.zig.zon` at all — this is not a Zig project.
    NotAZigProject,
    /// A requirement spelled in a way `require` cannot read.
    BadSpec,
    /// `ppkg.json` requires a `zig` this toolchain does not satisfy.
    ZigVersion,
};

pub const Options = struct {
    /// Resolve nothing: use the lock as it stands, and fail if it is stale.
    frozen: bool = false,
    /// Re-resolve every requirement even when the lock already answers.
    update: bool = false,
    /// Re-resolve ONLY these requirements, by `owner/repo`; every other one
    /// keeps the pin the lock holds. This is what a partial update is, and
    /// MEASURED 2026-12-26 it is what Composer 2.11.4 does for `composer
    /// update vendor/pkg` (`0 installs, 1 update, 0 removals`, the sibling
    /// package left at the version it was locked to) and for `composer require`
    /// (`1 install, 0 updates`, both existing packages left where they were).
    only: []const []const u8 = &.{},
    /// Requirements the caller has just taken OUT of the manifest, by
    /// `owner/repo`. Their `.dependencies` entries are dropped instead of being
    /// reported as unmanaged — a removal is the one case where a dependency in
    /// `build.zig.zon` and not in `ppkg.json` is exactly what was asked for.
    dropping: []const []const u8 = &.{},
    /// Install the lock and nothing else: a requirement the lock does not
    /// answer is a REFUSAL, not a reason to go to the network.
    ///
    /// MEASURED 2026-12-27 against Composer 2.11.4, which is where the rule
    /// comes from. On a project locked to `psr/log 1.0.0`:
    ///
    ///   - `psr/container` added to composer.json by hand → `- Required
    ///     package "psr/container" is not present in the lock file.`, exit 4.
    ///   - the `psr/log` constraint hand-edited to `^3.0` → `- Required package
    ///     "psr/log" is in the lock file as "1.0.0" but that does not satisfy
    ///     your constraint "^3.0".`, exit 4.
    ///   - the lock DELETED → no refusal at all: `No composer.lock file
    ///     present. Updating dependencies to latest instead`, exit 0.
    ///
    /// So this bites only once a lock exists, and it is deliberately weaker
    /// than `frozen`: a lock whose content hash has moved while every pin still
    /// answers passes here (MEASURED: Composer warns and installs; ppkg
    /// rewrites the hash), where `--frozen-lockfile` refuses that too.
    from_lock: bool = false,
    /// Drop `.dependencies` entries the manifest does not name.
    prune: bool = false,
    /// Decide and report, write nothing.
    dry_run: bool = false,
    /// Where `vcs.refs` caches its ref listings.
    cache_dir: []const u8 = "",
};

/// One line of what happened, for the caller to render.
pub const Change = enum {
    /// Resolved from the network and pinned.
    resolved,
    /// Taken from the lock, unchanged.
    locked,
    /// Read out of `build.zig.zon` by `init`, which resolves nothing: the pin
    /// was already in the file.
    adopted,
    /// In `build.zig.zon` but not in the manifest.
    unmanaged,
};

/// A `.dependencies` entry `init` could not take over, and why.
pub const Unadoptable = struct {
    key: []const u8,
    /// A sentence, because the key alone says only that something is wrong.
    why: []const u8,
};

/// A dependency key that will be spelled differently once ppkg writes the file.
pub const Rename = struct {
    from: []const u8,
    to: []const u8,
};

/// One line `remove` took out of `ppkg.json`.
pub const Removal = struct {
    name: []const u8,
    /// Which block it came out of: `require`, `modules` or `lazy`.
    from: []const u8,
};

pub const Entry = struct {
    change: Change,
    package: zigpkg.Locked,
};

/// What happened, in the caller's arena.
///
/// Deliberately owns NOTHING. An earlier shape carried a copy of an
/// `ArenaAllocator` and leaked: allocations made after the copy was taken
/// updated the original's bookkeeping, not the copy's, so the caller's `deinit`
/// freed a stale state. Every string below points into the arena the caller
/// passed in and dies with it.
pub const Report = struct {
    entries: []const Entry = &.{},
    /// Keys found in `build.zig.zon` that the manifest does not name, and that
    /// stopped the run. Non-empty means NOTHING was written.
    unmanaged: []const []const u8 = &.{},
    /// The same keys when `--prune` said to drop them. Reported separately
    /// because "I refused over these" and "I deleted these because you asked"
    /// are opposite outcomes, and one field would have the caller guessing
    /// which it was from a flag.
    pruned: []const []const u8 = &.{},
    /// `ppkg.json`, for `require`.
    manifest_written: bool = false,
    lock_written: bool = false,
    zon_written: bool = false,
    hook_written: bool = false,
    /// What `require` added or changed, if anything.
    required: []const zigpkg.Requirement = &.{},
    /// What `remove` took out of `ppkg.json`.
    removed: []const Removal = &.{},
    /// Names an operation was asked about that `ppkg.json` does not name. A
    /// NOTE and not a failure: MEASURED 2026-12-26, `composer remove acme/nope`
    /// prints `acme/nope is not required in your composer.json and has not been
    /// removed` and exits 0, and `composer update acme/nope` prints `Package
    /// "acme/nope" listed for update is not locked.` and exits 0.
    not_required: []const []const u8 = &.{},
    /// `init`: what it took out of `build.zig.zon` and into `ppkg.json`.
    adopted: []const zigpkg.Requirement = &.{},
    /// `init`: `.dependencies` entries it could not name. Non-empty means
    /// NOTHING was written.
    unadoptable: []const Unadoptable = &.{},
    /// `init`: keys whose spelling the next install will change, because ppkg
    /// always keys a dependency by the name inside its package hash.
    renamed: []const Rename = &.{},
    zig_version: []const u8 = "",

    /// Did anything at all change on disk?
    pub fn touchedAnything(self: Report) bool {
        return self.manifest_written or self.lock_written or self.zon_written or self.hook_written;
    }
};

/// `ppkg zig install`.
///
/// Installs the LOCK. Once `ppkg.lock` exists it is the answer, and a
/// requirement it does not hold — or holds at a version the manifest has since
/// ruled out — stops the command instead of sending it to the network. That is
/// `composer install`, measured, and the reason is reproducibility: `install`
/// is what CI runs, and an `install` that quietly resolves whatever the lock
/// was missing builds something no lock file describes.
///
/// `from_lock` is set HERE rather than read from the caller, because it is not
/// a preference. `ppkg zig update` is the command that resolves, and the
/// refusal names it.
pub fn install(
    a: std.mem.Allocator,
    io: Io,
    env: ?*const EnvMap,
    dir: Dir,
    opts: Options,
    diag: *zigfetch.Diagnostic,
) !Report {
    var manifest = zigpkg.readManifest(a, io, dir) catch |err| switch (err) {
        zigpkg.Error.NoManifest => return Error.NoManifest,
        else => return err,
    };
    defer manifest.deinit();

    var next = opts;
    next.from_lock = true;
    return try run(a, io, env, dir, manifest, next, diag);
}

/// `ppkg zig require <owner/repo>[:<constraint>]…`.
///
/// With no constraint, the newest tag is resolved and written as `^major.minor`
/// — what `composer require vendor/pkg` does, and for the same reason: the
/// version somebody got today is a floor, not a pin, and writing the pin into
/// the manifest would make the lock pointless.
///
/// Only the named packages are resolved. Every other requirement keeps the pin
/// the lock already holds, because MEASURED 2026-12-26 that is what Composer
/// 2.11.4 does: `composer require psr/simple-cache` on a project locked to
/// `psr/log 1.0.0` and `psr/container 1.0.0` reported `Lock file operations: 1
/// install, 0 updates, 0 removals` and left both at 1.0.0, though newer
/// releases of each satisfied the ranges. Adding one dependency is not a reason
/// to move the rest.
pub fn require(
    a: std.mem.Allocator,
    io: Io,
    env: ?*const EnvMap,
    dir: Dir,
    specs: []const []const u8,
    opts: Options,
    diag: *zigfetch.Diagnostic,
) !Report {
    if (specs.len == 0) return Error.BadSpec;

    // The cheap LOCAL check first. Resolving a tag means listing a remote's
    // refs, and doing that before noticing there is no `build.zig.zon` spends
    // a network round trip to fail on something a `stat` answers — and reports
    // the wrong problem, since "that repository could not be read" is what a
    // reader would see when the real fault is standing in the wrong directory.
    if (!isZigProject(io, dir)) return Error.NotAZigProject;

    // A missing manifest is created, as `composer require` and `npm install
    // <pkg>` both do: refusing would leave somebody with a Zig project and no
    // way to start managing it short of writing JSON by hand.
    var manifest = zigpkg.readManifest(a, io, dir) catch |err| switch (err) {
        zigpkg.Error.NoManifest => try zigpkg.parseManifest(a, "{}"),
        else => return err,
    };
    defer manifest.deinit();

    // Every spec is parsed BEFORE any of them is resolved: a typo in the third
    // of three should not leave the first two half-written.
    var asked: std.ArrayList(Spec) = .empty;
    for (specs) |spec| try asked.append(a, try parseSpec(a, spec));

    // The constraint, resolved now when it was not stated, so the manifest
    // records a range and the lock records the pin.
    var wanted: std.ArrayList(zigpkg.Requirement) = .empty;
    var names: std.ArrayList([]const u8) = .empty;
    for (asked.items) |one| {
        var requirement: zigpkg.Requirement = .{
            .name = try a.dupe(u8, one.name),
            .constraint = try a.dupe(u8, one.constraint),
        };
        if (one.constraint.len == 0) {
            const newest = try zigfetch.resolve(a, io, env, one.name, "*", opts.cache_dir, diag);
            requirement.constraint = try caretFor(a, newest.hash);
        }
        try wanted.append(a, requirement);
        try names.append(a, requirement.name);
    }

    // The manifest with the requirements merged in, in file order, replacing
    // any existing entry for the same name rather than adding a second.
    var merged: std.ArrayList(zigpkg.Requirement) = .empty;
    for (manifest.require) |r| {
        try merged.append(a, findRequirement(wanted.items, r.name) orelse r);
    }
    for (wanted.items) |r| {
        if (manifest.find(r.name) != null) continue;
        // `ppkg zig require a/b a/b` would otherwise append the name twice, and
        // the two would become two `.dependencies` entries under ONE key —
        // a `build.zig.zon` the toolchain refuses to parse. The second mention
        // adds nothing the first did not.
        if (findRequirement(merged.items, r.name) != null) continue;
        try merged.append(a, r);
    }

    var next = manifest;
    next.require = try merged.toOwnedSlice(a);

    var report = try run(a, io, env, dir, next, .{
        .frozen = false,
        // Exactly the named packages. A requirement whose constraint just
        // changed cannot be answered by the pin the lock holds, and one that is
        // new is not in the lock at all — but neither is a reason to re-resolve
        // a package nobody mentioned.
        .only = names.items,
        .prune = opts.prune,
        .dry_run = opts.dry_run,
        .cache_dir = opts.cache_dir,
    }, diag);
    report.required = wanted.items;

    // Written LAST, and only once every other write has succeeded: a manifest
    // naming a package whose lock entry was never written would send the next
    // `install` resolving, which is survivable — but a manifest written before
    // a failed resolve would record a requirement the project never had.
    if (!opts.dry_run and report.unmanaged.len == 0) {
        const text = try zigpkg.renderManifest(a, next);
        try writeAtomicIn(io, dir, zigpkg.manifest_basename, text);
        report.manifest_written = true;
    }
    return report;
}

/// `ppkg zig update [<owner/repo>…]`.
///
/// No names means every requirement. Names mean exactly those, with every other
/// requirement held at the pin the lock records — Composer's partial update.
///
/// A name `ppkg.json` does not require is REPORTED and otherwise ignored, with
/// a zero exit, which is what Composer does (see `Report.not_required`). It is
/// not promoted to a full update either: that would turn a typo into a bump of
/// every dependency in the project.
pub fn update(
    a: std.mem.Allocator,
    io: Io,
    env: ?*const EnvMap,
    dir: Dir,
    names: []const []const u8,
    opts: Options,
    diag: *zigfetch.Diagnostic,
) !Report {
    var manifest = zigpkg.readManifest(a, io, dir) catch |err| switch (err) {
        zigpkg.Error.NoManifest => return Error.NoManifest,
        else => return err,
    };
    defer manifest.deinit();

    var known: std.ArrayList([]const u8) = .empty;
    var unknown: std.ArrayList([]const u8) = .empty;
    for (names) |n| {
        if (manifest.find(n) != null) {
            try known.append(a, try a.dupe(u8, n));
        } else {
            try unknown.append(a, try a.dupe(u8, n));
        }
    }

    var next = opts;
    next.update = names.len == 0;
    next.only = known.items;

    var report = try run(a, io, env, dir, manifest, next, diag);
    report.not_required = try unknown.toOwnedSlice(a);
    return report;
}

/// `ppkg zig remove <owner/repo>…`.
///
/// Takes the name out of `require`, and out of `modules` and `lazy` with it.
/// Composer's `remove` touches only `require` because the other two have no
/// Composer counterpart; leaving them would leave `ppkg.json` saying how to
/// import a package the project no longer has, and `contentHash` covers both,
/// so the lock would stay stale against a manifest nobody could read as
/// current. Each line taken out is named.
///
/// Nothing else is re-resolved: removing one dependency is not a reason to move
/// the others, and MEASURED 2026-12-26 `composer remove` reports `0 installs, 0
/// updates, 1 removal` and leaves every remaining package where it was.
pub fn remove(
    a: std.mem.Allocator,
    io: Io,
    env: ?*const EnvMap,
    dir: Dir,
    names: []const []const u8,
    opts: Options,
    diag: *zigfetch.Diagnostic,
) !Report {
    if (names.len == 0) return Error.BadSpec;

    var manifest = zigpkg.readManifest(a, io, dir) catch |err| switch (err) {
        zigpkg.Error.NoManifest => return Error.NoManifest,
        else => return err,
    };
    defer manifest.deinit();

    var removed: std.ArrayList(Removal) = .empty;
    var unknown: std.ArrayList([]const u8) = .empty;
    var dropping: std.ArrayList([]const u8) = .empty;
    for (names) |n| {
        const name = try a.dupe(u8, n);
        var hit = false;
        if (manifest.find(name) != null) {
            try removed.append(a, .{ .name = name, .from = "require" });
            hit = true;
        }
        if (manifest.moduleOverride(name) != null) {
            try removed.append(a, .{ .name = name, .from = "modules" });
            hit = true;
        }
        if (manifest.isLazy(name)) {
            try removed.append(a, .{ .name = name, .from = "lazy" });
            hit = true;
        }
        // Only what was really in the manifest is dropped from
        // `.dependencies`. Passing every name given would mean that `ppkg zig
        // remove <a name only the LOCK holds>` — which happens when somebody
        // deletes a require line by hand — said "there is nothing to remove"
        // and deleted the dependency anyway. Left out of `dropping`, that
        // entry reaches the unmanaged check instead, which names it and
        // refuses: the project really is in that state, and the message says
        // what to do about it.
        if (hit) try dropping.append(a, name) else try unknown.append(a, name);
    }

    var require_left: std.ArrayList(zigpkg.Requirement) = .empty;
    for (manifest.require) |r| {
        if (!named(names, r.name)) try require_left.append(a, r);
    }
    var modules_left: std.ArrayList(zigpkg.Requirement) = .empty;
    for (manifest.modules) |m| {
        if (!named(names, m.name)) try modules_left.append(a, m);
    }
    var lazy_left: std.ArrayList([]const u8) = .empty;
    for (manifest.lazy) |n| {
        if (!named(names, n)) try lazy_left.append(a, n);
    }

    var next = manifest;
    next.require = try require_left.toOwnedSlice(a);
    next.modules = try modules_left.toOwnedSlice(a);
    next.lazy = try lazy_left.toOwnedSlice(a);

    var report = try run(a, io, env, dir, next, .{
        .frozen = false,
        // Nothing is resolved; the names just taken out are dropped from
        // `.dependencies` rather than refused as unmanaged.
        .dropping = dropping.items,
        .prune = opts.prune,
        .dry_run = opts.dry_run,
        .cache_dir = opts.cache_dir,
    }, diag);
    report.removed = try removed.toOwnedSlice(a);
    report.not_required = try unknown.toOwnedSlice(a);

    // Last, for the reason `require` gives.
    if (!opts.dry_run and report.unmanaged.len == 0 and report.removed.len > 0) {
        const text = try zigpkg.renderManifest(a, next);
        try writeAtomicIn(io, dir, zigpkg.manifest_basename, text);
        report.manifest_written = true;
    }
    return report;
}

/// `ppkg zig init` — adopt a project that is already using `zig fetch --save`.
///
/// Writes `ppkg.json` and `ppkg.lock` describing what `build.zig.zon` ALREADY
/// holds, and touches no network at all: the pinned URL carries `owner/repo`
/// and the ref, and the package hash carries the version, so every field a lock
/// needs is in the file being read.
///
/// It is ADDITIVE. An existing `ppkg.json` keeps every line it has — a
/// requirement already there is left at the constraint its author wrote, and
/// only dependencies the manifest does not yet name are taken over. This is a
/// declared divergence from `composer init`, which MEASURED 2026-12-26
/// OVERWRITES an existing `composer.json` without asking (`composer init
/// --no-interaction --name=probe/a` on a manifest requiring two packages left
/// `"require": {}` behind and exited 0). The compatibility argument that makes
/// `ppkg init` copy that — a script written for `composer init` has to behave
/// the same — does not reach here, because `composer init` has no Zig
/// counterpart for a script to have been written against, and the whole point
/// of this command is to describe a project that already exists.
///
/// `build.zig.zon` itself is NOT written. Adoption changes nothing about what
/// the project builds, so there is no reason to hand anybody a diff of their
/// own manifest; the next `install` rewrites `.dependencies` from the lock.
///
/// The `zig` requirement is deliberately NOT checked here, where every other
/// write path checks it. Nothing is resolved: the pins being recorded were
/// computed by whatever toolchain ran `zig fetch --save`, so this one has no
/// say in whether they are right, and refusing would leave somebody unable to
/// so much as describe their own project. The next `install` checks, and names
/// both versions.
pub fn initProject(
    a: std.mem.Allocator,
    io: Io,
    env: ?*const EnvMap,
    dir: Dir,
    opts: Options,
) !Report {
    var project = zigproj.read(a, io, dir) catch |err| switch (err) {
        zigproj.Error.NoManifest => return Error.NotAZigProject,
        else => return err,
    };
    defer project.deinit();

    var manifest = zigpkg.readManifest(a, io, dir) catch |err| switch (err) {
        zigpkg.Error.NoManifest => try zigpkg.parseManifest(a, "{}"),
        else => return err,
    };
    defer manifest.deinit();

    var entries: std.ArrayList(Entry) = .empty;
    var adopted: std.ArrayList(zigpkg.Requirement) = .empty;
    var unadoptable: std.ArrayList(Unadoptable) = .empty;
    var renamed: std.ArrayList(Rename) = .empty;
    var lazy_names: std.ArrayList([]const u8) = .empty;

    for (project.deps) |d| {
        const key = try a.dupe(u8, d.key);
        const url = d.url orelse {
            try unadoptable.append(a, .{ .key = key, .why = if (d.path != null)
                "a path dependency, and ppkg has no model for one yet"
            else
                "no .url, so there is nothing to name it by" });
            continue;
        };
        const src = zigpkg.sourceOfUrl(url) orelse {
            try unadoptable.append(a, .{
                .key = key,
                .why = "not a github.com URL, and owner/repo is a GitHub spelling",
            });
            continue;
        };
        const hash = d.hash orelse {
            try unadoptable.append(a, .{ .key = key, .why = "no .hash, so there is no pin to record" });
            continue;
        };
        const parts = zigpkg.hashParts(hash) catch {
            try unadoptable.append(a, .{
                .key = key,
                .why = "a .hash that is not Zig's own $name-$version-$digest",
            });
            continue;
        };

        const name = try std.fmt.allocPrint(a, "{s}/{s}", .{ src.owner, src.repo });

        // Two `.dependencies` entries that name one repository — a git url and
        // a tarball of the same thing, say — cannot both be adopted: ppkg keys
        // a requirement by `owner/repo`, so the second would silently replace
        // the first, and both would land under one `.dependencies` key.
        var seen = false;
        for (entries.items) |e| {
            if (std.mem.eql(u8, e.package.name, name)) seen = true;
        }
        if (seen) {
            try unadoptable.append(a, .{
                .key = key,
                .why = "a second entry naming a repository another one already names",
            });
            continue;
        }

        // ppkg keys a dependency by the name in its package hash, which is what
        // `zig fetch --save` uses unless somebody passed `--save=<name>`. A key
        // that disagrees is NAMED: the next install rewrites `.dependencies`
        // with ppkg's spelling, and a key changing under a project without a
        // word said is the kind of quiet rewrite this surface exists to avoid.
        if (!std.mem.eql(u8, d.key, parts.name)) {
            try renamed.append(a, .{ .from = key, .to = try a.dupe(u8, parts.name) });
        }

        // A dependency `build.zig.zon` marks lazy stays lazy. Dropping the flag
        // here would turn an optional dependency into one every clean checkout
        // must fetch, and the only trace would be in generated code.
        const lazy = d.lazy or manifest.isLazy(name);
        if (lazy and !manifest.isLazy(name)) try lazy_names.append(a, name);

        try entries.append(a, .{
            .change = .adopted,
            .package = try own(a, .{
                .name = name,
                // The ref when the URL pins one, else the version the hash states:
                // a URL pinned to a bare commit has no ref, and a ref can name a
                // branch, which is not a version.
                .version = zigpkg.refOfUrl(url) orelse parts.version,
                .reference = referenceOfUrl(url),
                .url = url,
                .hash = hash,
                .key = parts.name,
                .module = manifest.moduleOverride(name) orelse parts.name,
                .lazy = lazy,
            }),
        });

        if (manifest.find(name) == null) {
            try adopted.append(a, .{ .name = name, .constraint = try caretForVersion(a, parts.version) });
        }
    }

    // A dependency that cannot be named stops the whole adoption. Taking over
    // half a project and leaving the rest for the next `install` to refuse
    // would be the failure this surface is arranged around: it reads as success
    // and breaks later, somewhere else.
    if (unadoptable.items.len > 0) {
        return .{
            .entries = try entries.toOwnedSlice(a),
            .unadoptable = try unadoptable.toOwnedSlice(a),
        };
    }

    var next = manifest;
    if (next.name.len == 0 and project.name.len > 0) next.name = try a.dupe(u8, project.name);
    if (next.version.len == 0) {
        if (project.version) |v| next.version = try a.dupe(u8, v);
    }

    var requires: std.ArrayList(zigpkg.Requirement) = .empty;
    // `.minimum_zig_version` says `>=`, so it is adopted as `>=` and not as a
    // caret: a floor that also ruled out the next minor would be a constraint
    // the project never stated.
    if (manifest.zigConstraint() == null) {
        if (project.minimum_zig_version) |v| try requires.append(a, .{
            .name = zigpkg.zig_platform,
            .constraint = try std.fmt.allocPrint(a, ">={s}", .{v}),
        });
    }
    for (manifest.require) |r| try requires.append(a, r);
    for (adopted.items) |r| try requires.append(a, r);
    next.require = try requires.toOwnedSlice(a);

    if (lazy_names.items.len > 0) {
        var all: std.ArrayList([]const u8) = .empty;
        for (manifest.lazy) |n| try all.append(a, n);
        for (lazy_names.items) |n| try all.append(a, n);
        next.lazy = try all.toOwnedSlice(a);
    }

    var report: Report = .{};
    report.entries = try entries.toOwnedSlice(a);
    report.adopted = try adopted.toOwnedSlice(a);
    report.renamed = try renamed.toOwnedSlice(a);
    report.zig_version = zigfetch.version(a, io, env) catch "";
    if (opts.dry_run) return report;

    const text = try zigpkg.renderManifest(a, next);
    try writeAtomicIn(io, dir, zigpkg.manifest_basename, text);
    report.manifest_written = true;

    const lock: zigpkg.Lock = .{
        .arena = .init(a),
        .content_hash = try zigpkg.contentHash(a, next),
        .zig_version = report.zig_version,
        .packages = try packagesOf(a, report.entries),
    };
    const lock_text = try zigpkg.renderLock(a, lock);
    try writeAtomicIn(io, dir, zigpkg.lock_basename, lock_text);
    report.lock_written = true;

    const hook = try renderHook(a, report.entries);
    try writeAtomicIn(io, dir, hook_basename, hook);
    report.hook_written = true;
    return report;
}

/// One requirement, as `list` reports it.
pub const Listed = struct {
    name: []const u8,
    /// The range `ppkg.json` states.
    constraint: []const u8,
    /// The version `ppkg.lock` pins. Empty when the lock does not name it.
    version: []const u8 = "",
    module: []const u8 = "",
    lazy: bool = false,
    in_lock: bool = false,
    /// Present in `build.zig.zon`'s `.dependencies`, so the toolchain can
    /// actually see it.
    in_zon: bool = false,
    /// The pin the lock holds no longer satisfies the range the manifest
    /// states, so the next install will re-resolve it.
    stale: bool = false,
};

/// What `ppkg zig list` found. Reads three files and spawns `zig version`;
/// touches no network and writes nothing.
pub const Listing = struct {
    name: []const u8 = "",
    version: []const u8 = "",
    packages: []const Listed = &.{},
    /// The `zig` requirement, and whether this toolchain meets it.
    zig_constraint: []const u8 = "",
    zig_version: []const u8 = "",
    zig_ok: bool = true,
    has_lock: bool = false,
    /// The lock's `content-hash` disagrees with the manifest.
    lock_stale: bool = false,
    has_zon: bool = false,
    /// `.dependencies` keys `ppkg.json` does not name.
    unmanaged: []const []const u8 = &.{},
    hook_present: bool = false,
};

/// `ppkg zig list`.
pub fn list(a: std.mem.Allocator, io: Io, env: ?*const EnvMap, dir: Dir) !Listing {
    var manifest = zigpkg.readManifest(a, io, dir) catch |err| switch (err) {
        zigpkg.Error.NoManifest => return Error.NoManifest,
        else => return err,
    };
    defer manifest.deinit();

    var lock: ?zigpkg.Lock = zigpkg.readLock(a, io, dir) catch |err| switch (err) {
        zigpkg.Error.NoLock => null,
        else => return err,
    };
    defer if (lock) |*l| l.deinit();

    // Best-effort: a project can be listed before it is a Zig project, and
    // saying so is more use than refusing to list what `ppkg.json` holds.
    var project: ?zigproj.Project = zigproj.read(a, io, dir) catch null;
    defer if (project) |*pr| pr.deinit();

    var out: Listing = .{
        .name = try a.dupe(u8, manifest.name),
        .version = try a.dupe(u8, manifest.version),
        .has_lock = lock != null,
        .has_zon = project != null,
        .hook_present = blk: {
            _ = dir.statFile(io, hook_basename, .{}) catch break :blk false;
            break :blk true;
        },
    };

    out.zig_version = zigfetch.version(a, io, env) catch "";
    if (manifest.zigConstraint()) |want| {
        out.zig_constraint = try a.dupe(u8, want);
        out.zig_ok = satisfiesZig(a, out.zig_version, want);
    }
    if (lock) |l| {
        const want_hash = try zigpkg.contentHash(a, manifest);
        out.lock_stale = !std.mem.eql(u8, want_hash, l.content_hash);
    }

    const wanted = try manifest.packages(a);
    var rows: std.ArrayList(Listed) = .empty;
    for (wanted) |r| {
        var row: Listed = .{
            .name = try a.dupe(u8, r.name),
            .constraint = try a.dupe(u8, r.constraint),
            .lazy = manifest.isLazy(r.name),
        };
        if (lock) |l| {
            if (l.find(r.name)) |pin| {
                row.in_lock = true;
                row.version = try a.dupe(u8, pin.version);
                row.module = try a.dupe(u8, pin.module);
                row.lazy = pin.lazy;
                row.stale = !pinSatisfies(a, pin, r.constraint);
                if (project) |pr| row.in_zon = pr.find(pin.key) != null;
            }
        }
        try rows.append(a, row);
    }
    out.packages = try rows.toOwnedSlice(a);

    if (project) |pr| {
        var strays: std.ArrayList([]const u8) = .empty;
        for (pr.deps) |d| {
            var claimed = false;
            if (lock) |l| {
                for (l.packages) |pin| {
                    if (std.mem.eql(u8, pin.key, d.key) and manifest.find(pin.name) != null) claimed = true;
                }
            }
            // Without a lock there is no key to match on, so the url answers
            // instead. Reporting every dependency of a project that simply has
            // not been installed yet as unmanaged would be a false alarm, and a
            // loud one: unmanaged is what `install` refuses over.
            if (!claimed) {
                if (d.url) |url| {
                    if (zigpkg.sourceOfUrl(url)) |src| {
                        const spelled = try std.fmt.allocPrint(a, "{s}/{s}", .{ src.owner, src.repo });
                        if (manifest.find(spelled) != null) claimed = true;
                    }
                }
            }
            if (!claimed) try strays.append(a, try a.dupe(u8, d.key));
        }
        out.unmanaged = try strays.toOwnedSlice(a);
    }
    return out;
}

/// The commit a pinned URL names, from its `#fragment`.
fn referenceOfUrl(url: []const u8) []const u8 {
    const at = std.mem.indexOfScalar(u8, url, '#') orelse return "";
    return url[at + 1 ..];
}

/// Is `name` one of `names`?
fn named(names: []const []const u8, name: []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

fn findRequirement(list_of: []const zigpkg.Requirement, name: []const u8) ?zigpkg.Requirement {
    for (list_of) |r| if (std.mem.eql(u8, r.name, name)) return r;
    return null;
}

/// Is there a `build.zig.zon` here at all?
fn isZigProject(io: Io, dir: Dir) bool {
    _ = dir.statFile(io, zigproj.basename, .{}) catch return false;
    return true;
}

/// The shared body: decide, then write.
fn run(
    a: std.mem.Allocator,
    io: Io,
    env: ?*const EnvMap,
    dir: Dir,
    manifest: zigpkg.Manifest,
    opts: Options,
    diag: *zigfetch.Diagnostic,
) !Report {
    // The project must BE a Zig project: the generated `.dependencies` has to
    // go somewhere, and a missing `build.zig.zon` is a different problem from a
    // missing requirement.
    var project = zigproj.read(a, io, dir) catch |err| switch (err) {
        zigproj.Error.NoManifest => return Error.NotAZigProject,
        else => return err,
    };
    defer project.deinit();

    var existing: ?zigpkg.Lock = zigpkg.readLock(a, io, dir) catch |err| switch (err) {
        zigpkg.Error.NoLock => null,
        else => return err,
    };
    defer if (existing) |*l| l.deinit();

    // `"require": { "zig": "^0.17" }` is a requirement, not a note. Checked
    // here, before the first `git ls-remote`, for the same reason the
    // `build.zig.zon` check is: an answer that cannot be used is not worth a
    // network round trip. `packages()` drops the platform entry, so nothing
    // below would ever have looked at it.
    const running = zigfetch.version(a, io, env) catch "";
    if (manifest.zigConstraint()) |want| {
        if (!satisfiesZig(a, running, want)) {
            diag.* = .{
                .allocator = a,
                .message = try std.fmt.allocPrint(a, "ppkg.json requires zig {s}; this is {s}", .{
                    want,
                    if (running.len > 0) running else "no zig on PATH",
                }),
            };
            return Error.ZigVersion;
        }
    }

    const wanted = try manifest.packages(a);

    // The lock's own claim: "I am the answer to that manifest". It decides
    // whether the lock gets REWRITTEN, and never on its own whether a package
    // gets re-resolved — a changed `modules` or `lazy` entry moves this hash
    // and no version with it.
    const want_hash = try zigpkg.contentHash(a, manifest);
    const lock_stale = existing == null or !std.mem.eql(u8, existing.?.content_hash, want_hash);

    // Resolution is decided per REQUIREMENT, not for the project at once, which
    // is what makes `require`, `update <pkg>` and `remove` partial the way
    // Composer's are. An earlier shape asked one question for the whole
    // manifest, so adding a dependency re-resolved every other one.
    var needs: std.ArrayList(bool) = .empty;
    var any_resolved = false;
    for (wanted) |r| {
        const yes = mustResolve(a, r, existing, opts);
        try needs.append(a, yes);
        if (yes) any_resolved = true;
    }
    // `install` installs the lock. Checked BEFORE `--frozen-lockfile` because
    // when both would refuse, this is the message that says WHICH requirement
    // and why, where frozen can only say that something did not line up.
    //
    // `existing != null` is the whole of Composer's own condition: with no lock
    // there is nothing to be faithful to, and refusing would leave a fresh
    // checkout of a project whose lock was never committed with no way forward
    // but a command nobody told them about.
    if (opts.from_lock and existing != null and any_resolved) {
        var unanswered: std.ArrayList(Unanswered) = .empty;
        for (wanted, needs.items) |r, resolve_it| {
            if (!resolve_it) continue;
            // Null only when some OTHER option asked for the resolve, which
            // `install` never sets. Skipped rather than asserted: an option
            // that says "resolve this" is not a lock that failed to answer.
            const bad = answerFromLock(a, r, existing.?) orelse continue;
            try unanswered.append(a, bad);
        }
        if (unanswered.items.len > 0) {
            diag.* = .{ .allocator = a, .message = try unansweredMessage(a, unanswered.items) };
            return Error.LockMissingRequirement;
        }
    }

    // `--frozen-lockfile` is CI's promise that the lock already answers. Both
    // halves of that are checked: nothing to resolve, and a lock that claims
    // this manifest.
    if (opts.frozen and (any_resolved or lock_stale)) return Error.LockOutOfDate;

    var entries: std.ArrayList(Entry) = .empty;
    for (wanted, needs.items) |r, resolve_it| {
        if (!resolve_it) {
            // Non-null because `mustResolve` answers yes for anything the lock
            // does not hold.
            const locked = existing.?.find(r.name).?;
            var taken = try own(a, locked);
            // The manifest still decides these two: both are facts about THIS
            // project's build rather than about the package, so an edit to
            // either must land without a re-resolve.
            taken.module = try a.dupe(u8, manifest.moduleOverride(r.name) orelse locked.module);
            taken.lazy = manifest.isLazy(r.name);
            try entries.append(a, .{ .change = .locked, .package = taken });
            continue;
        }
        const res = try zigfetch.resolve(a, io, env, r.name, r.constraint, opts.cache_dir, diag);
        const module = manifest.moduleOverride(r.name) orelse res.key;
        const lazy = manifest.isLazy(r.name);
        try entries.append(a, .{ .change = .resolved, .package = try own(a, res.locked(module, lazy)) });
    }

    // Keys the caller is dropping on purpose — `remove`'s whole job. Resolved
    // from `owner/repo` to a `.dependencies` key here, where the lock and the
    // project manifest are both already open. The lock answers first because it
    // records the key ppkg wrote; the URL is the fallback for a project whose
    // lock has not been written yet.
    var dropping: std.ArrayList([]const u8) = .empty;
    for (opts.dropping) |name| {
        if (existing) |l| {
            if (l.find(name)) |pin| {
                try dropping.append(a, pin.key);
                continue;
            }
        }
        for (project.deps) |d| {
            const url = d.url orelse continue;
            const src = zigpkg.sourceOfUrl(url) orelse continue;
            const spelled = try std.fmt.allocPrint(a, "{s}/{s}", .{ src.owner, src.repo });
            if (std.mem.eql(u8, spelled, name)) {
                try dropping.append(a, d.key);
                break;
            }
        }
    }

    // Dependencies in `build.zig.zon` that the manifest does not name. Found
    // before anything is written, because the answer decides whether anything
    // is written at all.
    var unmanaged: std.ArrayList([]const u8) = .empty;
    for (project.deps) |d| {
        var accounted = named(dropping.items, d.key);
        for (entries.items) |e| {
            if (std.mem.eql(u8, e.package.key, d.key)) accounted = true;
        }
        if (!accounted) try unmanaged.append(a, try a.dupe(u8, d.key));
    }
    if (unmanaged.items.len > 0 and !opts.prune) {
        // Returned, not thrown, so the caller can NAME them. An error alone
        // would tell somebody that something is wrong and not what.
        return .{
            .entries = try entries.toOwnedSlice(a),
            .unmanaged = try unmanaged.toOwnedSlice(a),
        };
    }

    var report: Report = .{};
    // Past the refusal above, so anything still here was pruned on purpose.
    report.pruned = try unmanaged.toOwnedSlice(a);
    // The toolchain that last computed a hash in this lock. When nothing was
    // resolved, that is whatever wrote it before: recording the running one
    // would have this toolchain claiming hashes it only read.
    report.zig_version = if (any_resolved or existing == null or existing.?.zig_version.len == 0)
        running
    else
        try a.dupe(u8, existing.?.zig_version);

    // Make sure every package taken from the lock is actually in the cache. A
    // resolve already fetched; a lock-driven entry has fetched nothing, and
    // `zig build` would be the thing to discover that, offline, later.
    if (!opts.dry_run) {
        for (entries.items) |e| {
            if (e.change != .locked) continue;
            const hash = try zigfetch.fetch(a, io, env, e.package.url, diag);
            // A hash that disagrees with the lock means the URL no longer
            // serves what was locked. Reported as the fetch failing rather
            // than written over the lock: the lock is the claim, and the claim
            // is what failed.
            if (!std.mem.eql(u8, hash, e.package.hash)) return zigfetch.Error.FetchFailed;
        }
    }

    report.entries = try entries.toOwnedSlice(a);

    if (opts.dry_run) return report;

    // Rewritten when a pin moved, when the manifest no longer agrees with the
    // recorded hash, or when the lock holds a package the manifest has stopped
    // naming — that last one being a `remove`, which moves no pin at all.
    const set_changed = existing == null or existing.?.packages.len != report.entries.len;
    if (any_resolved or lock_stale or set_changed) {
        const lock: zigpkg.Lock = .{
            .arena = .init(a),
            .content_hash = want_hash,
            .zig_version = report.zig_version,
            .packages = try packagesOf(a, report.entries),
        };
        const text = try zigpkg.renderLock(a, lock);
        try writeAtomicIn(io, dir, zigpkg.lock_basename, text);
        report.lock_written = true;
    }

    const zon = try zigproj.setDependencies(a, project, try zonEntriesOf(a, report.entries));
    try writeAtomicIn(io, dir, zigproj.basename, zon);
    report.zon_written = true;

    const hook = try renderHook(a, report.entries);
    try writeAtomicIn(io, dir, hook_basename, hook);
    report.hook_written = true;

    return report;
}

/// Must this requirement be resolved from the network, or can the lock answer?
///
/// The order is the order of the reasons: the caller said so, the caller named
/// it, the lock has never heard of it, or the lock's answer is no longer inside
/// the range the manifest states.
fn mustResolve(
    a: std.mem.Allocator,
    r: zigpkg.Requirement,
    existing: ?zigpkg.Lock,
    opts: Options,
) bool {
    if (opts.update) return true;
    if (named(opts.only, r.name)) return true;
    const lock = existing orelse return true;
    return answerFromLock(a, r, lock) != null;
}

/// A requirement the lock cannot answer, and the evidence for saying so.
///
/// The four reasons are kept apart rather than collapsed into a boolean because
/// `install` PRINTS them, and "the lock has no entry for it", "the entry is
/// outside the range", "the entry's hash says nothing" and "the range does not
/// parse" are four different things to go and fix.
const Unanswered = struct {
    name: []const u8,
    constraint: []const u8,
    /// The version the check compared, spelled as whatever it could read: the
    /// semver inside the package hash, or the tag when that hash will not
    /// parse. Empty when the lock has no entry for the name at all.
    locked: []const u8 = "",
    why: Why,

    const Why = enum { absent, out_of_range, unreadable_pin, unreadable_constraint };
};

/// Why the lock does not answer `r`, or null when it does.
fn answerFromLock(a: std.mem.Allocator, r: zigpkg.Requirement, lock: zigpkg.Lock) ?Unanswered {
    const pin = lock.find(r.name) orelse return .{
        .name = r.name,
        .constraint = r.constraint,
        .why = .absent,
    };
    const why = reasonAgainst(a, pin, r.constraint) orelse return null;
    // What the comparison actually used, not what reads best: a reader told
    // "0.1.0 does not satisfy ^0.2" can check that claim against the file.
    const shown = if (zigpkg.hashParts(pin.hash)) |parts| parts.version else |_| pin.version;
    return .{
        .name = r.name,
        .constraint = r.constraint,
        .locked = shown,
        .why = why,
    };
}

/// Composer's own wording, in ppkg's file names and with ppkg's way out.
fn unansweredMessage(a: std.mem.Allocator, items: []const Unanswered) ![]const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    for (items) |one| {
        try lines.append(a, switch (one.why) {
            .absent => try std.fmt.allocPrint(
                a,
                "- Required package \"{s}\" is not present in {s}.",
                .{ one.name, zigpkg.lock_basename },
            ),
            .out_of_range => try std.fmt.allocPrint(
                a,
                "- Required package \"{s}\" is in {s} as \"{s}\" but that does not satisfy your constraint \"{s}\".",
                .{ one.name, zigpkg.lock_basename, one.locked, one.constraint },
            ),
            .unreadable_pin => try std.fmt.allocPrint(
                a,
                "- Required package \"{s}\" is in {s} as \"{s}\", whose package hash cannot be read.",
                .{ one.name, zigpkg.lock_basename, one.locked },
            ),
            .unreadable_constraint => try std.fmt.allocPrint(
                a,
                "- Required package \"{s}\" states a constraint that does not parse: \"{s}\".",
                .{ one.name, one.constraint },
            ),
        });
    }
    // Composer closes with two lines about merges and about preferring the
    // command to the editor. The same two facts, said for this surface: the way
    // out is one command, and it takes the name so the rest of the lock holds
    // still.
    try lines.append(a, "");
    try lines.append(a, try std.fmt.allocPrint(
        a,
        "`ppkg zig install` installs {s} and resolves nothing. Run `ppkg zig update <owner/repo>` for the ones above,",
        .{zigpkg.lock_basename},
    ));
    try lines.append(a, "or `ppkg zig update` for every package, which moves the rest of them too.");
    return std.mem.join(a, "\n", lines.items);
}

/// Does the pin the lock holds still fall inside `text`?
///
/// This is what the `content-hash` cannot answer. A matching hash says the
/// manifest has not changed since the lock was written; it says nothing about
/// whether the pin ever satisfied THAT requirement, and a hand-edited
/// constraint changes the hash and nothing else. Reading the hash alone would
/// leave one of two bad answers: re-resolve every package because one line was
/// edited, or keep serving a version the manifest has ruled out.
///
/// The version is read from the package HASH rather than from the tag. The hash
/// carries the dependency's own `.version` in semver; a tag is spelled however
/// its repository spells it (`v0.1.0`, `release-0.1.0`) and can name a branch.
/// Anything that will not parse — either side — is a NO, because a check that
/// cannot answer must not answer yes.
fn pinSatisfies(a: std.mem.Allocator, pin: zigpkg.Locked, text: []const u8) bool {
    return reasonAgainst(a, pin, text) == null;
}

/// The single decision: why this pin does not answer this constraint, or null.
fn reasonAgainst(a: std.mem.Allocator, pin: zigpkg.Locked, text: []const u8) ?Unanswered.Why {
    const parts = zigpkg.hashParts(pin.hash) catch return .unreadable_pin;
    const v = constraint.parseVersion(parts.version) orelse return .unreadable_pin;
    const c = constraint.parse(a, text) catch return .unreadable_constraint;
    return if (c.matches(v)) null else .out_of_range;
}

/// `zig version` as Composer's grammar can read it.
///
/// MEASURED: `constraint.parseVersion` refuses `0.18.0-dev.1234+abcdef12`, which
/// is what a Zig nightly calls itself, and refuses `0.18.0-dev.1234` too — a
/// `-dev` suffix in Composer's grammar carries no numeric component, because
/// there `dev-` is a BRANCH prefix and `-dev` is a stability marker. So the
/// counter is dropped and the result is the ordinary prerelease `0.18.0-dev`,
/// which Composer's caret and range forms all accept as a prerelease of 0.18.0
/// (MEASURED: `^0.18` and `>=0.17 <0.19` both match it, `^0.17` does not). The
/// counter orders one nightly against another and nothing else, and no
/// constraint anybody writes reaches for it. Build metadata goes the same way;
/// Composer parses `+abcdef12` happily, but it says nothing about ordering.
///
/// Returns a slice of `raw`: no allocation, and nothing to free.
fn zigSemver(raw: []const u8) []const u8 {
    var text = raw;
    if (std.mem.indexOfScalar(u8, text, '+')) |at| text = text[0..at];
    if (std.mem.indexOf(u8, text, "-dev.")) |at| text = text[0 .. at + "-dev".len];
    return text;
}

/// Does the running toolchain satisfy `want`?
///
/// `constraint.zig` is the same algebra Composer applies, in which `^0.17` on a
/// 0.x release pins the MINOR — which is what a Zig user means by it too, so the
/// two agree and there is no second implementation to keep in step.
///
/// A version this cannot parse, or no `zig` at all, satisfies nothing: reading
/// silence as a yes is how a check like this stops being one. `a` must be an
/// arena — `constraint.parse` allocates and `Constraint` has no `deinit`, which
/// is the convention everywhere else in this repository.
fn satisfiesZig(a: std.mem.Allocator, running: []const u8, want: []const u8) bool {
    if (running.len == 0) return false;
    const v = constraint.parseVersion(zigSemver(running)) orelse return false;
    const c = constraint.parse(a, want) catch return false;
    return c.matches(v);
}

/// Copy every string of a `Locked` into `a`.
///
/// Not a nicety: the three places a package comes from — the lock, the
/// `build.zig.zon` AST and the manifest — each own an arena that is freed when
/// this function's caller returns, while the `Report` is rendered AFTER that.
/// Borrowing from them printed a key as seven replacement characters, which is
/// what a dangling slice looks like when you are lucky. No unit test would have
/// shown it: inside a test the arenas are still alive.
fn own(a: std.mem.Allocator, p: zigpkg.Locked) !zigpkg.Locked {
    return .{
        .name = try a.dupe(u8, p.name),
        .version = try a.dupe(u8, p.version),
        .reference = try a.dupe(u8, p.reference),
        .url = try a.dupe(u8, p.url),
        .hash = try a.dupe(u8, p.hash),
        .key = try a.dupe(u8, p.key),
        .module = try a.dupe(u8, p.module),
        .lazy = p.lazy,
    };
}

fn packagesOf(a: std.mem.Allocator, entries: []const Entry) ![]const zigpkg.Locked {
    var out: std.ArrayList(zigpkg.Locked) = .empty;
    for (entries) |e| try out.append(a, e.package);
    return out.toOwnedSlice(a);
}

fn zonEntriesOf(a: std.mem.Allocator, entries: []const Entry) ![]const zigproj.Entry {
    var out: std.ArrayList(zigproj.Entry) = .empty;
    for (entries) |e| try out.append(a, .{
        .key = e.package.key,
        .url = e.package.url,
        .hash = e.package.hash,
        .lazy = e.package.lazy,
    });
    return out.toOwnedSlice(a);
}

/// Write `name` inside `dir`, atomically.
///
/// Not `util.writeFileAtomic`, which stages through `Dir.cwd()` and so can only
/// ever write to the current directory. `install` writes three files in a row
/// and a half-written lock is worse than none, so the stage-and-rename happens
/// in the directory actually being written to. The pid is in the staging name
/// for the reason the shared helper gives: two processes writing one target
/// must not land on each other's staging file.
fn writeAtomicIn(io: Io, dir: Dir, name: []const u8, data: []const u8) !void {
    const pid: u32 = switch (@import("builtin").os.tag) {
        .windows => std.os.windows.GetCurrentProcessId(),
        .linux => @bitCast(std.os.linux.getpid()),
        else => @bitCast(std.c.getpid()),
    };
    var buf: [256]u8 = undefined;
    const tmp = std.fmt.bufPrint(&buf, "{s}.ppkg-tmp.{d}", .{ name, pid }) catch {
        // A name too long to stage is written directly rather than not at all:
        // the atomicity is a guard, and losing it is better than refusing to
        // write a file whose only fault is a long name.
        return dir.writeFile(io, .{ .sub_path = name, .data = data });
    };
    try dir.writeFile(io, .{ .sub_path = tmp, .data = data });
    errdefer dir.deleteFile(io, tmp) catch {};
    try dir.rename(tmp, dir, name, io);
}

/// `^major.minor` from a package hash's version.
///
/// Composer writes `^1.2` for a resolved `1.2.3`, which keeps the patch digit
/// free and the minor pinned. For a `0.x` release the caret already treats the
/// MINOR as breaking, so the same spelling is right there too.
fn caretFor(a: std.mem.Allocator, hash: []const u8) ![]const u8 {
    const parts = try zigpkg.hashParts(hash);
    return caretForVersion(a, parts.version);
}

/// The same, from a version that has already been read.
fn caretForVersion(a: std.mem.Allocator, version: []const u8) ![]const u8 {
    var it = std.mem.splitScalar(u8, version, '.');
    const major = it.next() orelse return Error.BadSpec;
    const minor = it.next() orelse "0";
    return std.fmt.allocPrint(a, "^{s}.{s}", .{ major, minor });
}

/// `owner/repo` or `owner/repo:constraint`.
pub const Spec = struct {
    name: []const u8,
    /// Empty when the spec did not state one.
    constraint: []const u8 = "",
};

pub fn parseSpec(a: std.mem.Allocator, spec: []const u8) !Spec {
    _ = a;
    const text = std.mem.trim(u8, spec, " \t");
    if (text.len == 0) return Error.BadSpec;

    // The separator is `:`, as Composer spells `vendor/pkg:^1.2`. A `/` cannot
    // serve: it is already inside the name.
    if (std.mem.indexOfScalar(u8, text, ':')) |at| {
        const name = text[0..at];
        const range = text[at + 1 ..];
        if (range.len == 0) return Error.BadSpec;
        if (zigpkg.sourceOf(name) == null) return Error.BadSpec;
        return .{ .name = name, .constraint = range };
    }
    if (zigpkg.sourceOf(text) == null) return Error.BadSpec;
    return .{ .name = text };
}

// ---------------------------------------------------------------------------
// The build hook
// ---------------------------------------------------------------------------

/// `ppkg_deps.zig` — the one line `build.zig` needs.
///
/// Composer's autoloader is one `require`; npm needs nothing because its
/// resolver is in the runtime. Zig has neither: a module has to be named on the
/// consuming module, in `build.zig`, or the import does not exist. So ppkg
/// generates the naming and asks `build.zig` for a single call:
///
/// ```zig
/// @import("ppkg_deps.zig").addAll(b, exe.root_module, .{
///     .target = target,
///     .optimize = optimize,
/// });
/// ```
///
/// Generating the CALL as well would mean editing `build.zig`, which is
/// hand-written code with a person's own structure in it — several modules,
/// conditional steps, a test runner wired differently. One line they place
/// themselves is the smaller promise, and it is the same promise Composer makes.
pub fn renderHook(a: std.mem.Allocator, entries: []const Entry) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);

    try out.appendSlice(a,
        \\//! Generated by `ppkg zig`. DO NOT EDIT.
        \\//!
        \\//! Rewritten by every `ppkg zig install`. Edit `ppkg.json` instead.
        \\//! Add one line to build.zig, after the module it should apply to:
        \\//!
        \\//!     @import("ppkg_deps.zig").addAll(b, exe.root_module, .{
        \\//!         .target = target,
        \\//!         .optimize = optimize,
        \\//!     });
        \\
        \\const std = @import("std");
        \\
        \\pub const Options = struct {
        \\    target: std.Build.ResolvedTarget,
        \\    optimize: std.builtin.OptimizeMode,
        \\};
        \\
        \\/// Add every dependency `ppkg.lock` names to `module`.
        \\pub fn addAll(b: *std.Build, module: *std.Build.Module, o: Options) void {
        \\
    );

    if (entries.len == 0) {
        try out.appendSlice(a,
            \\    // No dependencies. `ppkg zig require <owner/repo>` adds one.
            \\    _ = b;
            \\    _ = module;
            \\    _ = o;
            \\
        );
    }

    for (entries) |e| {
        const p = e.package;
        if (p.lazy) {
            // A lazy dependency is not fetched until something asks for it, so
            // `b.dependency` would fail where `b.lazyDependency` returns null
            // and queues the fetch. Using the wrong one turns a lazy
            // dependency into a build error on a clean checkout.
            const text = try std.fmt.allocPrint(a,
                \\    if (b.lazyDependency("{f}", .{{ .target = o.target, .optimize = o.optimize }})) |dep| {{
                \\        module.addImport("{f}", dep.module("{f}"));
                \\    }}
                \\
            , .{ std.zig.fmtString(p.key), std.zig.fmtString(p.module), std.zig.fmtString(p.module) });
            defer a.free(text);
            try out.appendSlice(a, text);
        } else {
            const text = try std.fmt.allocPrint(a,
                \\    module.addImport("{f}", b.dependency("{f}", .{{
                \\        .target = o.target,
                \\        .optimize = o.optimize,
                \\    }}).module("{f}"));
                \\
            , .{ std.zig.fmtString(p.module), std.zig.fmtString(p.key), std.zig.fmtString(p.module) });
            defer a.free(text);
            try out.appendSlice(a, text);
        }
    }

    try out.appendSlice(a, "}\n");
    return out.toOwnedSlice(a);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "a spec is a repository, with or without a constraint" {
    const bare = try parseSpec(testing.allocator, "AlfaCode-Team/hkm-string");
    try testing.expectEqualStrings("AlfaCode-Team/hkm-string", bare.name);
    try testing.expectEqualStrings("", bare.constraint);

    const pinned = try parseSpec(testing.allocator, "AlfaCode-Team/hkm-string:^0.1.0");
    try testing.expectEqualStrings("AlfaCode-Team/hkm-string", pinned.name);
    try testing.expectEqualStrings("^0.1.0", pinned.constraint);

    // A range with its own colon-free spaces still reads, and whitespace at the
    // ends is not part of either half.
    const spaced = try parseSpec(testing.allocator, "  a/b:>=1.0,<2.0  ");
    try testing.expectEqualStrings("a/b", spaced.name);
    try testing.expectEqualStrings(">=1.0,<2.0", spaced.constraint);

    try testing.expectError(Error.BadSpec, parseSpec(testing.allocator, ""));
    try testing.expectError(Error.BadSpec, parseSpec(testing.allocator, "no-slash"));
    try testing.expectError(Error.BadSpec, parseSpec(testing.allocator, "a/b:"));
    try testing.expectError(Error.BadSpec, parseSpec(testing.allocator, "a/b/c"));
}

test "an unstated constraint becomes a caret on the resolved version" {
    const v = try caretFor(testing.allocator, "hkm_string-0.1.0-P2P7bzNBCQAGAWLUb6WeEmAxj-J2ljbH5yKkaQkKOISL");
    defer testing.allocator.free(v);
    try testing.expectEqualStrings("^0.1", v);

    const major = try caretFor(testing.allocator, "pkg-2.11.4-P2P7bzNBCQAGAWLUb6WeEmAxj-J2ljbH5yKkaQkKOISL");
    defer testing.allocator.free(major);
    try testing.expectEqualStrings("^2.11", major);
}

test "the hook names each module on the consuming module" {
    const entries = [_]Entry{
        .{ .change = .resolved, .package = .{
            .name = "AlfaCode-Team/hkm-string",
            .version = "v0.1.0",
            .url = "git+https://x#v0.1.0",
            .hash = "hkm_string-0.1.0-AAAA",
            .key = "hkm_string",
            .module = "hkm_string",
        } },
    };
    const out = try renderHook(testing.allocator, &entries);
    defer testing.allocator.free(out);

    try testing.expect(std.mem.indexOf(u8, out, "DO NOT EDIT") != null);
    try testing.expect(std.mem.indexOf(u8, out, "pub fn addAll(b: *std.Build") != null);
    try testing.expect(std.mem.indexOf(u8, out,
        \\    module.addImport("hkm_string", b.dependency("hkm_string", .{
    ) != null);
    // The hook is Zig source, so the only check that means anything is that it
    // PARSES. A generator that emits a file the compiler rejects has produced
    // a build failure with ppkg's name on it.
    const src = try testing.allocator.dupeSentinel(u8, out, 0);
    defer testing.allocator.free(src);
    var ast = try std.zig.Ast.parse(testing.allocator, src, .{ .mode = .zig });
    defer ast.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), ast.errors.len);
}

test "the zig requirement is a requirement, not a note" {
    // An arena, because `constraint.parse` allocates and nothing frees it.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Composer's algebra, which is what `^` means to a Zig user too: on a 0.x
    // release the caret pins the MINOR.
    try testing.expect(satisfiesZig(a, "0.17.1", "^0.17"));
    try testing.expect(satisfiesZig(a, "0.17.2", "^0.17.1"));
    try testing.expect(!satisfiesZig(a, "0.16.0", "^0.17"));
    try testing.expect(!satisfiesZig(a, "0.18.0", "^0.17"));
    try testing.expect(satisfiesZig(a, "0.17.1", ">=0.16"));

    // A nightly prints a prerelease with a counter and build metadata, and
    // Composer's grammar reads neither. Trimmed to `0.18.0-dev`, which it reads
    // as a prerelease of 0.18.0 — so a nightly satisfies a range that spans it
    // and the next minor's caret, and not the previous minor's.
    try testing.expectEqualStrings("0.18.0-dev", zigSemver("0.18.0-dev.1234+abcdef12"));
    try testing.expectEqualStrings("0.17.1", zigSemver("0.17.1"));
    try testing.expect(satisfiesZig(a, "0.18.0-dev.1234+abcdef12", ">=0.17 <0.19"));
    try testing.expect(satisfiesZig(a, "0.18.0-dev.1234+abcdef12", "^0.18"));
    try testing.expect(!satisfiesZig(a, "0.18.0-dev.1234+abcdef12", "^0.17"));

    // No toolchain, and an unreadable one, satisfy nothing — the alternative is
    // reading silence as a yes.
    try testing.expect(!satisfiesZig(a, "", "^0.17"));
    try testing.expect(!satisfiesZig(a, "not a version", "^0.17"));
    try testing.expect(!satisfiesZig(a, "0.17.1", "<<nonsense>>"));
}

test "a lazy dependency is asked for lazily" {
    const entries = [_]Entry{
        .{ .change = .locked, .package = .{
            .name = "o/r",
            .version = "v1.0.0",
            .url = "git+https://x#v1.0.0",
            .hash = "r-1.0.0-AAAA",
            .key = "r",
            .module = "r",
            .lazy = true,
        } },
    };
    const out = try renderHook(testing.allocator, &entries);
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "b.lazyDependency(\"r\"") != null);
    try testing.expect(std.mem.indexOf(u8, out, "b.dependency(") == null);

    const src = try testing.allocator.dupeSentinel(u8, out, 0);
    defer testing.allocator.free(src);
    var ast = try std.zig.Ast.parse(testing.allocator, src, .{ .mode = .zig });
    defer ast.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), ast.errors.len);
}

test "a project with no dependencies still gets a hook that compiles" {
    const out = try renderHook(testing.allocator, &.{});
    defer testing.allocator.free(out);

    // The unused parameters are discarded, or the generated file would not
    // compile — and it is generated into a project whose build then fails for
    // a reason that looks nothing like "ppkg wrote this".
    try testing.expect(std.mem.indexOf(u8, out, "_ = b;") != null);

    const src = try testing.allocator.dupeSentinel(u8, out, 0);
    defer testing.allocator.free(src);
    var ast = try std.zig.Ast.parse(testing.allocator, src, .{ .mode = .zig });
    defer ast.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), ast.errors.len);
}

test "resolution is decided per requirement, not for the project at once" {
    // An arena, because `constraint.parse` allocates and nothing frees it.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const pin: zigpkg.Locked = .{
        .name = "o/r",
        .version = "v0.1.0",
        .url = "git+https://github.com/o/r?ref=v0.1.0#abc",
        .hash = "r-0.1.0-P2P7bzNBCQAGAWLUb6WeEmAxj-J2ljbH5yKkaQkKOISL",
        .key = "r",
        .module = "r",
    };
    var lock: zigpkg.Lock = .{ .arena = .init(testing.allocator), .packages = &.{pin} };
    defer lock.deinit();

    const inside: zigpkg.Requirement = .{ .name = "o/r", .constraint = "^0.1" };
    const outside: zigpkg.Requirement = .{ .name = "o/r", .constraint = "^0.2" };
    const absent: zigpkg.Requirement = .{ .name = "o/other", .constraint = "^1.0" };

    // The lock answers, so nothing is fetched. This is the case that makes
    // `require` and `remove` partial: every package nobody mentioned lands here.
    try testing.expect(!mustResolve(a, inside, lock, .{}));

    // The pin is outside the range the manifest now states — which a matching
    // content-hash would never have revealed, because a hand-edited constraint
    // moves the hash and nothing else.
    try testing.expect(mustResolve(a, outside, lock, .{}));

    // The lock has never heard of it.
    try testing.expect(mustResolve(a, absent, lock, .{}));
    try testing.expect(mustResolve(a, inside, null, .{}));

    // Named by a partial update, so re-resolved even though the pin satisfies.
    try testing.expect(mustResolve(a, inside, lock, .{ .only = &.{"o/r"} }));
    try testing.expect(!mustResolve(a, inside, lock, .{ .only = &.{"someone/else"} }));

    // The whole project.
    try testing.expect(mustResolve(a, inside, lock, .{ .update = true }));

    // A pin whose hash explains nothing, and a range that does not parse, are
    // both answered with a resolve. Neither may be read as "the lock is fine".
    const bad: zigpkg.Locked = .{
        .name = "o/r",
        .version = "v1",
        .url = "",
        .hash = "nonsense",
        .key = "r",
        .module = "r",
    };
    var broken: zigpkg.Lock = .{ .arena = .init(testing.allocator), .packages = &.{bad} };
    defer broken.deinit();
    try testing.expect(mustResolve(a, inside, broken, .{}));
    try testing.expect(mustResolve(a, .{ .name = "o/r", .constraint = "<<nope>>" }, lock, .{}));
}

test "install installs the lock, and says which requirement the lock cannot answer" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const pin: zigpkg.Locked = .{
        .name = "o/r",
        .version = "v0.1.0",
        .url = "git+https://github.com/o/r?ref=v0.1.0#abc",
        .hash = "r-0.1.0-P2P7bzNBCQAGAWLUb6WeEmAxj-J2ljbH5yKkaQkKOISL",
        .key = "r",
        .module = "r",
    };
    var lock: zigpkg.Lock = .{ .arena = .init(testing.allocator), .packages = &.{pin} };
    defer lock.deinit();

    // The lock answers: this is every requirement of a project somebody has
    // just cloned, and it is the case `install` exists to serve.
    try testing.expect(answerFromLock(a, .{ .name = "o/r", .constraint = "^0.1" }, lock) == null);

    // MEASURED against Composer 2.11.4 on 2026-12-27: both of these exit 4
    // there, with the two wordings reproduced below.
    const absent = answerFromLock(a, .{ .name = "o/other", .constraint = "^1.0" }, lock).?;
    try testing.expectEqual(Unanswered.Why.absent, absent.why);
    const outside = answerFromLock(a, .{ .name = "o/r", .constraint = "^0.2" }, lock).?;
    try testing.expectEqual(Unanswered.Why.out_of_range, outside.why);
    // The version the COMPARISON used — the semver out of the package hash,
    // not the tag — so a reader can check the claim against the file.
    try testing.expectEqualStrings("0.1.0", outside.locked);

    // A range nobody can read is its own answer, and must never be reported as
    // a version that failed to match.
    const unreadable_range = answerFromLock(a, .{ .name = "o/r", .constraint = "<<nope>>" }, lock).?;
    try testing.expectEqual(Unanswered.Why.unreadable_constraint, unreadable_range.why);

    // A pin whose hash explains nothing falls back to the tag, which is the
    // only version left that the file genuinely holds.
    const bad: zigpkg.Locked = .{
        .name = "o/r",
        .version = "v9",
        .url = "",
        .hash = "nonsense",
        .key = "r",
        .module = "r",
    };
    var broken: zigpkg.Lock = .{ .arena = .init(testing.allocator), .packages = &.{bad} };
    defer broken.deinit();
    const unreadable_pin = answerFromLock(a, .{ .name = "o/r", .constraint = "^0.1" }, broken).?;
    try testing.expectEqual(Unanswered.Why.unreadable_pin, unreadable_pin.why);
    try testing.expectEqualStrings("v9", unreadable_pin.locked);

    // The refusal has to name the package, the file and the way out. A reader
    // who is only told "the lock is out of date" has to go and find which one.
    const said = try unansweredMessage(a, &.{ absent, outside });
    try testing.expect(std.mem.indexOf(u8, said, "\"o/other\" is not present in ppkg.lock.") != null);
    try testing.expect(std.mem.indexOf(u8, said, "\"o/r\" is in ppkg.lock as \"0.1.0\" but that does not satisfy your constraint \"^0.2\".") != null);
    try testing.expect(std.mem.indexOf(u8, said, "ppkg zig update <owner/repo>") != null);
}

test "a pinned URL gives up its commit, and a version gives up its caret" {
    try testing.expectEqualStrings("ac9e3fd", referenceOfUrl("git+https://github.com/o/r?ref=v1.0.0#ac9e3fd"));
    // No fragment is no commit, not an empty-string commit by accident.
    try testing.expectEqualStrings("", referenceOfUrl("https://github.com/o/r"));

    const caret = try caretForVersion(testing.allocator, "0.1.0");
    defer testing.allocator.free(caret);
    try testing.expectEqualStrings("^0.1", caret);

    // A prerelease keeps only major and minor, as Composer's own `require`
    // writes it.
    const pre = try caretForVersion(testing.allocator, "1.2.3-rc.1");
    defer testing.allocator.free(pre);
    try testing.expectEqualStrings("^1.2", pre);
}
