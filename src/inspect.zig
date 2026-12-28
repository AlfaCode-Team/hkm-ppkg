//! Reading an installed tree — `show`, `why`, `licenses`, `validate`.
//!
//! Every one of these answers from `vendor/composer/installed.json`, which is
//! the record of what is ACTUALLY on disk. That is the deliberate choice over
//! reading `composer.lock`: a lock says what should be installed, and the
//! interesting questions ("why is this here", "what am I actually shipping")
//! are about what is.

const std = @import("std");
const rootfile = @import("rootfile.zig");
const manifest = @import("manifest.zig");
const layout = @import("layout.zig");
const lockfile = @import("lock.zig");
const constraint = @import("constraint.zig");
const deptree = @import("deptree.zig");
const packagist = @import("packagist.zig");
const fetch = @import("fetch.zig");
const prompt = @import("report.zig");
const util = @import("util.zig");
const platform_mod = @import("platform.zig");
const resolve_mod = @import("resolve.zig");
const contenthash = @import("contenthash.zig");
const isPlatformName = manifest.isPlatformName;
const phpjson = @import("phpjson.zig");
const policy = @import("policy.zig");
const settings = @import("settings.zig");
const repo_mod = @import("repo.zig");
const pluginrun = @import("pluginrun.zig");
const manifestcheck = @import("manifestcheck.zig");

const Io = std.Io;
const Dir = std.Io.Dir;
const EnvMap = std.process.Environ.Map;

/// Composer's `JsonFile::encode` for a view: slashes and unicode unescaped, pretty.
const json_options: phpjson.Options = .{ .escape_slashes = false, .escape_unicode = false, .pretty = true };

/// A package as recorded in installed.json, with the few extra fields these
/// reports need beyond what `manifest.Manifest` models.
pub const Installed = struct {
    name: []const u8,
    version: []const u8,
    description: []const u8,
    licenses: []const []const u8,
    requires: []const manifest.Dep,
    /// Names this package answers to besides its own. `symfony/polyfill-ctype`
    /// provides `ext-ctype`, which is why a machine without that extension can
    /// still satisfy a tree that requires it.
    ///
    /// Defaulted because most callers construct an Installed to test one thing
    /// and every field they must spell out is a field the test is not about.
    provides: []const manifest.Dep = &.{},
    replaces: []const manifest.Dep = &.{},
    /// `conflict` — what this package refuses to sit beside. Read for
    /// `prohibits`, which is the only report that needs it.
    conflicts: []const manifest.Dep = &.{},
    /// `suggest` — optional companions, name → why.
    suggests: []const Suggestion = &.{},
    /// `funding` — how to pay for it, `type` → `url`.
    funding: []const Suggestion = &.{},
    homepage: []const u8 = "",
    source_url: []const u8 = "",
    /// `support.source` — a BROWSABLE url, where `source.url` is a clone url.
    /// `browse` prefers it: Composer's `$support['source'] ?? getSourceUrl()`.
    /// MEASURED: `composer browse --show psr/log` prints
    /// `https://github.com/php-fig/log/tree/3.0.2`, which is `support.source`;
    /// `source.url` is `https://github.com/php-fig/log.git`, which a browser
    /// does not open.
    support_source: []const u8 = "",
    /// `time` — when the release was made, as the file has it. Empty when absent.
    time: []const u8 = "",
    /// `abandoned` — Composer's `isAbandoned()` and `getReplacementPackage()`.
    abandoned: Abandoned = .{},
    dev: bool,

    // ── the detail view's own fields ─────────────────────────────────────────
    // Read only by `show <package>`. Defaulted, because every other report
    // reads none of them and a test that constructs an Installed should not
    // have to spell out the ones its subject never looks at.

    /// `keywords`.
    keywords: []const []const u8 = &.{},
    /// `type` — `library` when the package does not say.
    kind: []const u8 = "library",
    /// `source` and `dist`, each as the detail view prints them.
    source: Reference = .{},
    dist: Reference = .{},
    /// The WHOLE `support` block, in the order the file declares it. The
    /// `support_source` field above is one entry of this; both exist because
    /// `browse` wants that one key and the detail view wants every key.
    support: []const Suggestion = &.{},
    /// `require-dev`. Present in a lock's and in a package's own manifest; a
    /// dependency's require-dev is not installed, which is why no other report
    /// reads it.
    requires_dev: []const manifest.Dep = &.{},
    autoload: manifest.Autoload = .empty,
    include_path: []const []const u8 = &.{},
    /// This is a PLATFORM package — php, an extension, a `lib-*` version or one
    /// of the `composer*` pseudo-packages. Composer's
    /// `PlatformRepository::isPlatformPackage()` gates the `path` and
    /// `released` lines on it, because such a package has no install directory
    /// and no release date.
    is_platform: bool = false,
};

/// A `source` or `dist` block, as `show <package>` prints it:
/// `[<type>] <url> <reference>`.
pub const Reference = struct {
    kind: []const u8 = "",
    url: []const u8 = "",
    reference: []const u8 = "",
};

/// `abandoned`, as Composer reads it: `true`, or a non-empty replacement name.
/// `false`, absent, null and `""` are not abandoned (`(bool) $this->abandoned`).
pub const Abandoned = struct {
    flag: bool = false,
    /// The string form's value; empty when the package says `true`.
    replacement: []const u8 = "",
};

/// A `name → text` pair, the shape both `suggest` and `funding` take.
pub const Suggestion = struct {
    key: []const u8,
    value: []const u8,
};

fn load(allocator: std.mem.Allocator, io: Io, env: *EnvMap, root_dir: []const u8) ![]const Installed {
    // Read the project's own `config.vendor-dir` before looking for the tree:
    // asking `vendor/` in a project that moved it reports "nothing installed"
    // about a directory that is fully populated.
    const declared = (manifest.readRoot(allocator, io, env, root_dir) catch null) orelse manifest.Manifest{};
    // `env`, not null: `COMPOSER_VENDOR_DIR` moves the tree for `install` and
    // `autoload`, so a reader that ignores it answers about a DIFFERENT tree
    // than the one the same shell just built. `audit` is the one that matters
    // — it reported advisories for the packages in `vendor/` while the
    // operator was asking about the tree in `$COMPOSER_VENDOR_DIR`, and both
    // answers look equally plausible.
    const lay = try layout.resolve(allocator, env, root_dir, declared);
    const path = try std.fs.path.join(allocator, &.{ lay.vendor, "composer", "installed.json" });

    const source = Dir.cwd().readFileAlloc(io, path, allocator, .limited(32 * 1024 * 1024)) catch {
        return error.NoInstalledJson;
    };
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, source, .{}) catch {
        return error.MalformedInstalled;
    };
    if (parsed != .object) return error.MalformedInstalled;

    const list = parsed.object.get("packages") orelse return error.MalformedInstalled;
    if (list != .array) return error.MalformedInstalled;

    // dev-package-names is the authority on which packages are dev-only; the
    // package objects themselves carry no such flag.
    var dev_names: std.ArrayList([]const u8) = .empty;
    if (parsed.object.get("dev-package-names")) |d| {
        if (d == .array) for (d.array.items) |n| {
            if (n == .string) try dev_names.append(allocator, n.string);
        };
    }

    var out: std.ArrayList(Installed) = .empty;
    for (list.array.items) |item| {
        if (item != .object) continue;
        const m = try manifest.fromObject(allocator, item.object);
        if (m.name.len == 0) continue;
        try out.append(allocator, try fromObject(allocator, item.object, util.contains(dev_names.items, m.name)));
    }

    std.mem.sort(Installed, out.items, {}, byName);
    return out.toOwnedSlice(allocator);
}

/// One package object — from `installed.json` or from a lock — as the reports
/// read it. Lock package objects are package objects, so the same reader serves
/// both, which is what lets `--locked` share every report with the installed path.
fn fromObject(allocator: std.mem.Allocator, obj: std.json.ObjectMap, dev: bool) !Installed {
    const m = try manifest.fromObject(allocator, obj);
    return .{
        .name = m.name,
        .version = m.version,
        .description = strField(obj, "description") orelse "",
        .licenses = try strList(allocator, obj, "license"),
        .requires = m.require,
        .provides = m.provide,
        .replaces = m.replace,
        .conflicts = m.conflict,
        .suggests = try pairs(allocator, obj, "suggest"),
        .funding = try funding(allocator, obj),
        .homepage = strField(obj, "homepage") orelse "",
        .source_url = sourceUrl(obj),
        .support_source = supportSource(obj),
        .time = strField(obj, "time") orelse "",
        .abandoned = abandonedOf(obj),
        .dev = dev,
        .keywords = try strList(allocator, obj, "keywords"),
        .kind = m.kind,
        .source = referenceOf(obj, "source"),
        .dist = referenceOf(obj, "dist"),
        .support = try pairs(allocator, obj, "support"),
        .requires_dev = m.require_dev,
        .autoload = m.autoload,
        .include_path = m.include_path,
    };
}

/// A `source` or `dist` block. Composer prints the three keys whatever they
/// hold, so an absent one is an empty string rather than a missing line.
fn referenceOf(obj: std.json.ObjectMap, key: []const u8) Reference {
    const v = obj.get(key) orelse return .{};
    if (v != .object) return .{};
    return .{
        .kind = strField(v.object, "type") orelse "",
        .url = strField(v.object, "url") orelse "",
        .reference = strField(v.object, "reference") orelse "",
    };
}

/// `abandoned` as `ArrayLoader` stores it: a non-null value is kept, and
/// `isAbandoned()` is its truthiness — `true`, or a string that is not empty.
fn abandonedOf(obj: std.json.ObjectMap) Abandoned {
    const v = obj.get("abandoned") orelse return .{};
    return switch (v) {
        .bool => |b| .{ .flag = b },
        .string => |s| if (s.len > 0) .{ .flag = true, .replacement = s } else .{},
        else => .{},
    };
}

/// Which packages a report reads: what is on disk, or what the lock says should
/// be. `--locked` is Composer's switch for the second, and `--no-dev` drops the
/// `packages-dev` half of it. `--no-dev` without `--locked` is refused by the
/// caller, because the installed tree has no such split to honour.
pub const Scope = struct {
    locked: bool = false,
    no_dev: bool = false,
};

/// The packages `scope` names, sorted by name. Shared by every report and by
/// `audit`, so the set a `--no-dev` or `--locked` answer is about is one set.
pub fn packagesFor(allocator: std.mem.Allocator, io: Io, env: *EnvMap, root_dir: []const u8, scope: Scope) ![]const Installed {
    if (scope.locked) return loadLocked(allocator, io, env, root_dir, !scope.no_dev);
    const all = try load(allocator, io, env, root_dir);
    if (!scope.no_dev) return all;
    // Installed `--no-dev`: what the root's own `require` reaches, transitively.
    const root = (try manifest.readRoot(allocator, io, env, root_dir)) orelse manifest.Manifest{};
    return requiredClosure(allocator, all, root.require);
}

/// Composer's `RepositoryUtils::filterRequiredPackages` with `includeRequireDev`
/// false: a package is kept when a kept requirer requires one of its NAMES (its
/// name, or what it provides or replaces), and a kept package then contributes
/// its own `require`, never its `require-dev`.
fn requiredClosure(allocator: std.mem.Allocator, packages: []const Installed, root_requires: []const manifest.Dep) ![]const Installed {
    const seen = try allocator.alloc(bool, packages.len);
    @memset(seen, false);

    var out: std.ArrayList(Installed) = .empty;
    var pending: std.ArrayList([]const manifest.Dep) = .empty;
    try pending.append(allocator, root_requires);
    while (pending.items.len > 0) {
        const requires = pending.items[pending.items.len - 1];
        pending.items.len -= 1;
        for (requires) |dep| {
            for (packages, 0..) |p, i| {
                if (seen[i] or !answersTo(p, dep.name)) continue;
                seen[i] = true;
                try out.append(allocator, p);
                try pending.append(allocator, p.requires);
            }
        }
    }
    std.mem.sort(Installed, out.items, {}, byName);
    return out.toOwnedSlice(allocator);
}

/// Whether a package is known by `name`: its own, or one it provides or replaces.
fn answersTo(p: Installed, name: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(p.name, name)) return true;
    for (p.provides) |v| if (std.ascii.eqlIgnoreCase(v.name, name)) return true;
    for (p.replaces) |v| if (std.ascii.eqlIgnoreCase(v.name, name)) return true;
    return false;
}

/// The lock's package set, `packages` then (when asked) `packages-dev`, in the
/// order Composer's `Locker::getLockedRepository` gives them, then sorted by name.
///
/// A missing lock is `error.NoLockFile`; a lock without a `packages` key is
/// refused as not locked, which is Composer's test for it (`Locker::isLocked`).
fn loadLocked(allocator: std.mem.Allocator, io: Io, env: *EnvMap, root_dir: []const u8, include_dev: bool) ![]const Installed {
    const path = try rootfile.lockPath(allocator, env, root_dir);
    const source = Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024 * 1024)) catch {
        return error.NoLockFile;
    };
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, source, .{}) catch {
        return error.MalformedLock;
    };
    if (parsed != .object) return error.MalformedLock;
    const packages = parsed.object.get("packages") orelse return error.NoLockFile;
    if (packages != .array) return error.MalformedLock;

    var out: std.ArrayList(Installed) = .empty;
    for (packages.array.items) |item| {
        if (item != .object) continue;
        const m = try manifest.fromObject(allocator, item.object);
        if (m.name.len == 0) continue;
        try out.append(allocator, try fromObject(allocator, item.object, false));
    }
    if (include_dev) {
        if (parsed.object.get("packages-dev")) |dev_list| {
            if (dev_list == .array) for (dev_list.array.items) |item| {
                if (item != .object) continue;
                const m = try manifest.fromObject(allocator, item.object);
                if (m.name.len == 0) continue;
                try out.append(allocator, try fromObject(allocator, item.object, true));
            };
        }
    }

    std.mem.sort(Installed, out.items, {}, byName);
    return out.toOwnedSlice(allocator);
}

/// A `{"key": "value"}` object as a list, preserving the file's order.
fn pairs(allocator: std.mem.Allocator, obj: std.json.ObjectMap, key: []const u8) ![]const Suggestion {
    var out: std.ArrayList(Suggestion) = .empty;
    const v = obj.get(key) orelse return out.toOwnedSlice(allocator);
    if (v != .object) return out.toOwnedSlice(allocator);
    var it = v.object.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.* != .string) continue;
        try out.append(allocator, .{ .key = e.key_ptr.*, .value = e.value_ptr.string });
    }
    return out.toOwnedSlice(allocator);
}

/// `funding` is a LIST of `{type, url}` objects, not the `key → value` object
/// `suggest` is. Normalised to the same shape so one report can print both.
fn funding(allocator: std.mem.Allocator, obj: std.json.ObjectMap) ![]const Suggestion {
    var out: std.ArrayList(Suggestion) = .empty;
    const v = obj.get("funding") orelse return out.toOwnedSlice(allocator);
    if (v != .array) return out.toOwnedSlice(allocator);
    for (v.array.items) |item| {
        if (item != .object) continue;
        const url = strField(item.object, "url") orelse continue;
        try out.append(allocator, .{
            .key = strField(item.object, "type") orelse "other",
            .value = url,
        });
    }
    return out.toOwnedSlice(allocator);
}

fn sourceUrl(obj: std.json.ObjectMap) []const u8 {
    const source = obj.get("source") orelse return "";
    if (source != .object) return "";
    return strField(source.object, "url") orelse "";
}

/// The `source` key of `show`/`outdated`'s JSON: Composer's
/// `PackageInfo::getViewSourceUrl()`, which is `support['source']` when the
/// package declares one and the clone url otherwise.
///
/// MEASURED 2026-12-24: `composer show --format json` reports psr/container's
/// source as `https://github.com/php-fig/container/tree/2.0.2`; ppkg reported
/// `https://github.com/php-fig/container.git`, the clone url — which is not a
/// page, so anything following that link got a git handshake.
fn viewSourceUrl(p: Installed) []const u8 {
    return if (p.support_source.len > 0) p.support_source else p.source_url;
}

fn supportSource(obj: std.json.ObjectMap) []const u8 {
    const support = obj.get("support") orelse return "";
    if (support != .object) return "";
    return strField(support.object, "source") orelse "";
}

fn byName(_: void, a: Installed, b: Installed) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

// ── show ──────────────────────────────────────────────────────────────────────

/// The switches `show` acts on. Every one here changes the output; the ones
/// that would change WHICH VERSION is reported (`--latest`, `--outdated`, …)
/// are refused by cli.zig until they are implemented, never accepted.
pub const ShowOptions = struct {
    scope: Scope = .{},
    /// `-N`: names only. Wins over `-P` and `-f json`'s detail keys, as in Composer.
    name_only: bool = false,
    /// `-P`: each name followed by its install path.
    path: bool = false,
    /// `-D`: only packages the root project requires itself, dev included.
    direct: bool = false,
    /// `-f json`.
    json: bool = false,
    /// `-t`: the require graph under each root requirement.
    tree: bool = false,
    /// `-p`: the PLATFORM packages — php, its extensions, the `lib-*` versions
    /// and the three `composer*` pseudo-packages.
    platform: bool = false,
    /// `-a`: every package name the declared repositories offer. Composer
    /// enumerates the repositories here, which no other `show` mode does.
    available: bool = false,
    /// `--all`: platform, available and installed, each under its own heading.
    all: bool = false,
    /// `-l` / `--latest` on a SINGLE package: the detail view gains a `latest`
    /// line. The LIST form of `--latest` is `outdated`, and goes nowhere near
    /// this struct.
    latest: bool = false,
    /// What that one lookup is allowed to consider — the cooldown override, the
    /// `-M`/`-m`/`--patch-only` target, the platform ignores. Passed through
    /// whole, so the detail view and the list cannot be told different things
    /// about the same package.
    latest_opts: OutdatedOptions = .{},
    /// `-o --strict <package>`: exit 1 when the detail view's `latest` line
    /// names a release other than the installed one. Composer applies this in
    /// the detail branch too, not only to the table.
    strict_outdated: bool = false,
};

/// `show --platform` (`-p`) — every platform package, as Composer's
/// `PlatformRepository` reports it.
///
/// `Fact.provided` names are LEFT OUT: Composer models those as provide links
/// on another package rather than as packages, and `composer show --platform`
/// does not list them. The descriptions are `platform.describe`, which is a
/// transcription of Composer's own, `config.platform` overrides included.
pub fn showPlatform(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    filter: []const u8,
    opts: ShowOptions,
) !u8 {
    const all = try platformFacts(allocator, io, env, root_dir);
    const is_glob = std.mem.indexOfScalar(u8, filter, '*') != null;

    // `show -p <name>` is the platform package's DETAIL view, exactly as
    // `show <name>` is an installed package's: Composer's `-p` only swaps the
    // repository the lookup runs against. MEASURED 2026-12-24:
    // `composer show -p php` prints nine `key : value` lines, not the list.
    if (filter.len > 0 and !is_glob) {
        for (all) |f| {
            if (!std.ascii.eqlIgnoreCase(f.name, filter)) continue;
            const p = try platformAsPackage(allocator, io, env, f);
            return if (opts.json)
                showDetailJson(allocator, io, env, root_dir, p, null)
            else
                showDetail(allocator, io, env, root_dir, p, null, policy.nowSeconds(io));
        }
        prompt.err(try notFoundMessage(allocator, filter, opts));
        return 1;
    }

    var kept: std.ArrayList(platform_mod.Fact) = .empty;
    for (all) |f| {
        if (is_glob and !globMatches(filter, f.name)) continue;
        try kept.append(allocator, f);
    }
    const facts = kept.items;

    if (opts.json) {
        var rows: std.ArrayList(std.json.Value) = .empty;
        for (facts) |f| {
            var o: std.json.ObjectMap = .empty;
            try o.put(allocator, "name", .{ .string = f.name });
            if (!opts.name_only) {
                try o.put(allocator, "version", .{ .string = f.pretty });
                try o.put(allocator, "description", .{ .string = try platform_mod.describe(allocator, f) });
            }
            try rows.append(allocator, .{ .object = o });
        }
        var top: std.json.ObjectMap = .empty;
        try top.put(allocator, "platform", .{ .array = .fromOwnedSlice(allocator, try rows.toOwnedSlice(allocator)) });
        var out: std.ArrayList(u8) = .empty;
        try phpjson.encode(allocator, &out, .{ .object = top }, json_options);
        prompt.raw(out.items);
        return 0;
    }

    // `--name-only` is a MACHINE-readable list — Composer prints one bare name
    // per line, and so does `show -N` here. A frame around it would have to be
    // stripped by whatever reads it, which is the whole point of the flag.
    if (opts.name_only) {
        for (facts) |f| prompt.raw(f.name);
        return 0;
    }

    prompt.intro("ppkg show");
    for (facts) |f| {
        prompt.item(
            try std.fmt.allocPrint(allocator, "{s} {s}", .{ f.name, f.pretty }),
            try platform_mod.describe(allocator, f),
        );
    }
    prompt.outro(try std.fmt.allocPrint(allocator, "{d} platform package(s)", .{facts.len}));
    return 0;
}

/// One platform fact as the detail view reads it.
///
/// A platform package is NOT an installed package to Composer
/// (`PlatformRepository::isPlatformPackage()` gates `path` and `released`), so
/// `install_path` stays empty here and `showDetail` prints no `path` line. The
/// `type` is `php-ext` for an extension and `library` for everything else —
/// MEASURED across php, php-64bit, ext-json, lib-curl and the three
/// `composer*` pseudo-packages.
fn platformAsPackage(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    f: platform_mod.Fact,
) !Installed {
    _ = io;
    _ = env;
    return .{
        .name = f.name,
        .version = f.pretty,
        .description = try platform_mod.describe(allocator, f),
        .licenses = &.{},
        .requires = &.{},
        .dev = false,
        .kind = if (std.mem.startsWith(u8, f.name, "ext-")) "php-ext" else "library",
        .is_platform = true,
    };
}

/// The platform packages, sorted by name, with what the machine only PROVIDES
/// removed.
fn platformFacts(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
) ![]const platform_mod.Fact {
    const root = (try manifest.readRoot(allocator, io, env, root_dir)) orelse manifest.Manifest{};
    const detected = platform_mod.detect(
        allocator,
        io,
        env,
        pluginrun.phpBinary(env),
        root.config_platform,
    ) catch platform_mod.Platform.empty;

    var out: std.ArrayList(platform_mod.Fact) = .empty;
    for (detected.facts) |f| {
        if (f.provided) continue;
        try out.append(allocator, f);
    }
    const facts = try out.toOwnedSlice(allocator);
    std.mem.sort(platform_mod.Fact, facts, {}, factNameLess);
    return facts;
}

fn factNameLess(_: void, a: platform_mod.Fact, b: platform_mod.Fact) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

/// What one repository could be enumerated into, or why it could not be.
pub const Available = struct {
    names: []const []const u8 = &.{},
    /// Repositories whose contents cannot be listed without resolving them —
    /// a VCS repository is one package but only a clone says which. Reported
    /// by url rather than dropped, because a silent omission here reads as
    /// "that repository is empty".
    not_enumerated: []const []const u8 = &.{},
};

/// `show --available` (`-a`) — every package name the declared repositories
/// offer.
///
/// Composer builds a `CompositeRepository` of the repository manager's
/// repositories and calls `getPackages()`; for a `composer` repository that
/// reaches the `list` url its `packages.json` advertises
/// (`https://packagist.org/packages/list.json` for packagist), which answers
/// `{"packageNames":[…]}`. Nothing else in this package enumerates a
/// repository: resolution looks names up one at a time.
pub fn availableNames(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
) !Available {
    const root = (try manifest.readRoot(allocator, io, env, root_dir)) orelse manifest.Manifest{};
    const cache_dir = try fetch.cacheRoot(allocator, env, root_dir);

    var names: std.ArrayList([]const u8) = .empty;
    var skipped: std.ArrayList([]const u8) = .empty;
    var packagist_off = false;

    for (root.repositories) |r| {
        switch (r.kind) {
            .disabled => {
                if (std.mem.eql(u8, r.disabled_name, "packagist.org") or
                    std.mem.eql(u8, r.disabled_name, "packagist")) packagist_off = true;
            },
            .composer => try appendListed(allocator, io, cache_dir, r.url, &names, &skipped),
            .package => {
                const res = try repo_mod.inlinePackages(allocator, r);
                for (res.candidates) |c| try names.append(allocator, c.name);
            },
            .artifact => {
                const res = repo_mod.artifacts(allocator, io, root_dir, cache_dir, r) catch repo_mod.Result{};
                for (res.candidates) |c| try names.append(allocator, c.name);
            },
            .path => {
                // A path repository is a directory (or a glob of them) holding
                // manifests; the name is in each one.
                try appendPathNames(allocator, io, root_dir, r.url, &names, &skipped);
            },
            else => try skipped.append(allocator, if (r.url.len > 0) r.url else r.name),
        }
    }

    // The implicit packagist entry, unless the project switched it off — the
    // same rule `repository list` applies.
    if (!packagist_off) {
        try appendListed(allocator, io, cache_dir, packagist.default_repo, &names, &skipped);
    }

    const all = try names.toOwnedSlice(allocator);
    std.mem.sort([]const u8, all, {}, strLess);
    return .{ .names = try dedupeStrings(allocator, all), .not_enumerated = try skipped.toOwnedSlice(allocator) };
}

/// One `composer` repository's name list, via the `list` url its root file
/// advertises, with `available-packages` as the fallback for a repository that
/// declares no `list` endpoint (Satis does not).
fn appendListed(
    allocator: std.mem.Allocator,
    io: Io,
    cache_dir: []const u8,
    url: []const u8,
    names: *std.ArrayList([]const u8),
    skipped: *std.ArrayList([]const u8),
) !void {
    const p = packagist.discover(allocator, io, cache_dir, url, 0) catch {
        try skipped.append(allocator, url);
        return;
    };
    if (p.list_url.len == 0) {
        if (p.has_available_list and p.available.len > 0) {
            try names.appendSlice(allocator, p.available);
            return;
        }
        try skipped.append(allocator, url);
        return;
    }
    const body = fetch.download(allocator, io, p.list_url) catch {
        try skipped.append(allocator, p.list_url);
        return;
    };
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, body, .{}) catch {
        try skipped.append(allocator, p.list_url);
        return;
    };
    if (parsed != .object) {
        try skipped.append(allocator, p.list_url);
        return;
    }
    const list = parsed.object.get("packageNames") orelse {
        try skipped.append(allocator, p.list_url);
        return;
    };
    if (list != .array) {
        try skipped.append(allocator, p.list_url);
        return;
    }
    for (list.array.items) |v| if (v == .string) try names.append(allocator, v.string);
}

/// The names a `path` repository offers: one per `composer.json` under the
/// declared directory, which may itself be a `*` glob.
fn appendPathNames(
    allocator: std.mem.Allocator,
    io: Io,
    root_dir: []const u8,
    url: []const u8,
    names: *std.ArrayList([]const u8),
    skipped: *std.ArrayList([]const u8),
) !void {
    if (url.len == 0) return;
    const base = if (std.fs.path.isAbsolute(url)) url else try std.fs.path.join(allocator, &.{ root_dir, url });
    // A glob is expanded one level: `packages/*` is the only shape Composer's
    // own documentation shows, and the only one seen in the wild.
    if (std.mem.indexOfScalar(u8, base, '*')) |at| {
        const parent = std.fs.path.dirname(base[0..at]) orelse return;
        var dir = Dir.cwd().openDir(io, parent, .{ .iterate = true }) catch {
            try skipped.append(allocator, url);
            return;
        };
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |e| {
            if (e.kind != .directory) continue;
            try appendOneManifestName(allocator, io, try std.fs.path.join(allocator, &.{ parent, e.name }), names);
        }
        return;
    }
    try appendOneManifestName(allocator, io, base, names);
}

fn appendOneManifestName(
    allocator: std.mem.Allocator,
    io: Io,
    dir: []const u8,
    names: *std.ArrayList([]const u8),
) !void {
    const file = try std.fs.path.join(allocator, &.{ dir, "composer.json" });
    const source = Dir.cwd().readFileAlloc(io, file, allocator, .limited(4 * 1024 * 1024)) catch return;
    const m = manifest.parse(allocator, source) catch return;
    if (m.name.len > 0) try names.append(allocator, m.name);
}

fn strLess(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn dedupeStrings(allocator: std.mem.Allocator, sorted: []const []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (sorted) |x| {
        if (out.items.len > 0 and std.mem.eql(u8, out.items[out.items.len - 1], x)) continue;
        try out.append(allocator, x);
    }
    return out.toOwnedSlice(allocator);
}

/// `show --available` (`-a`) and `show --all`.
///
/// Composer prints the available list as NAMES ONLY — its `$showVersion` map
/// is `['platform' => true, 'locked' => true, 'available' => false,
/// 'installed' => true]`, so a repository's name list carries no version and
/// no description even without `-N`. With `--all` the three sections are
/// printed under `platform:`, `available:` and `installed:` headings, in that
/// order.
pub fn showAvailable(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    filter: []const u8,
    opts: ShowOptions,
) !u8 {
    const av = try availableNames(allocator, io, env, root_dir);

    var names: std.ArrayList([]const u8) = .empty;
    for (av.names) |n| {
        if (filter.len > 0 and !globMatches(filter, n)) continue;
        try names.append(allocator, n);
    }

    if (opts.json) {
        var rows: std.ArrayList(std.json.Value) = .empty;
        for (names.items) |n| {
            var o: std.json.ObjectMap = .empty;
            try o.put(allocator, "name", .{ .string = n });
            try rows.append(allocator, .{ .object = o });
        }
        var top: std.json.ObjectMap = .empty;
        try top.put(allocator, "available", .{ .array = .fromOwnedSlice(allocator, try rows.toOwnedSlice(allocator)) });
        var out: std.ArrayList(u8) = .empty;
        try phpjson.encode(allocator, &out, .{ .object = top }, json_options);
        prompt.raw(out.items);
        return 0;
    }

    // No frame: this is a name list a shell pipes, and it can be 480 000 lines
    // long — packagist's own `list.json` had 484 366 names on 2026-12-24.
    for (names.items) |n| prompt.raw(n);
    for (av.not_enumerated) |u| {
        prompt.warn(try std.fmt.allocPrint(
            allocator,
            "{s} could not be enumerated, so its packages are not in this list.",
            .{u},
        ));
    }
    return 0;
}

/// `show <pattern>` with a `*`: Composer's `{^…$}i` with `*` → `.*?`. The
/// whole name must match, ASCII case folded, and `*` may span `/`.
pub fn globMatches(pattern: []const u8, text: []const u8) bool {
    var p: usize = 0;
    var t: usize = 0;
    var star: ?usize = null;
    var mark: usize = 0;
    while (t < text.len) {
        if (p < pattern.len and pattern[p] == '*') {
            star = p + 1;
            mark = t;
            p += 1;
        } else if (p < pattern.len and std.ascii.toLower(pattern[p]) == std.ascii.toLower(text[t])) {
            p += 1;
            t += 1;
        } else if (star) |s| {
            p = s;
            mark += 1;
            t = mark;
        } else return false;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

/// Whether the ROOT project requires `name` itself, in `require` or `require-dev`.
fn isRootRequire(root: manifest.Manifest, name: []const u8) bool {
    for (root.require) |d| if (std.ascii.eqlIgnoreCase(d.name, name)) return true;
    for (root.require_dev) |d| if (std.ascii.eqlIgnoreCase(d.name, name)) return true;
    return false;
}

/// The root project's own name, for `show --self --name-only`. Empty when
/// there is no manifest, which is what Composer prints for a bare root too.
pub fn rootName(allocator: std.mem.Allocator, io: Io, env: *EnvMap, root_dir: []const u8) ![]const u8 {
    const root = (try manifest.readRoot(allocator, io, env, root_dir)) orelse manifest.Manifest{};
    return root.name;
}

/// Where a package is installed: `vendor/<name>`, as Composer's installer
/// reports it, resolved through symlinks the way `realpath()` does. Null when
/// the directory is not there.
fn installPath(allocator: std.mem.Allocator, io: Io, env: *EnvMap, root_dir: []const u8, name: []const u8) !?[]const u8 {
    const declared = (manifest.readRoot(allocator, io, env, root_dir) catch null) orelse manifest.Manifest{};
    const lay = try layout.resolve(allocator, env, root_dir, declared);
    const joined = try std.fs.path.join(allocator, &.{ lay.vendor, name });
    const real = Dir.cwd().realPathFileAlloc(io, joined, allocator) catch return null;
    return real;
}

/// Lists the packages a `show` reads, or details one. The caller has already
/// refused every flag this does not implement (see cli.zig `showCmd`).
///
/// A name with a `*` is a filter over the list; a name without one is a
/// lookup. Composer's lookup prints a detail view that ppkg does not build
/// (requires, licence, source, every version a repository offers), so for a
/// name this prints the one-line row and says that it is doing so.
pub fn show(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    filter: []const u8,
    version: []const u8,
    opts: ShowOptions,
) !u8 {
    const packages = try packagesFor(allocator, io, env, root_dir, opts.scope);
    const root = (try manifest.readRoot(allocator, io, env, root_dir)) orelse manifest.Manifest{};
    const is_glob = std.mem.indexOfScalar(u8, filter, '*') != null;

    if (opts.tree) return showTree(allocator, packages, root, if (is_glob) "" else filter, opts);

    if (filter.len > 0 and !is_glob) return showOne(allocator, io, env, root_dir, packages, root, filter, version, opts);

    var rows: std.ArrayList(Installed) = .empty;
    for (packages) |p| {
        if (filter.len > 0 and !globMatches(filter, p.name)) continue;
        if (opts.direct and !isRootRequire(root, p.name)) continue;
        try rows.append(allocator, p);
    }

    if (opts.json) {
        // Composer keys the list by the repository it came from, and writes
        // `[]` when no package reached that list at all.
        if (rows.items.len == 0) {
            prompt.raw("[]");
            return 0;
        }
        var items: std.ArrayList(std.json.Value) = .empty;
        for (rows.items) |p| {
            var o: std.json.ObjectMap = .empty;
            try o.put(allocator, "name", .{ .string = p.name });
            try o.put(allocator, "direct-dependency", .{ .bool = isRootRequire(root, p.name) });
            // Composer drops these four keys together for `-N`; `-P` swaps
            // the version pair for the path. The order is Composer's.
            if (!opts.name_only) {
                try o.put(allocator, "homepage", nullOrString(p.homepage));
                try o.put(allocator, "source", nullOrString(viewSourceUrl(p)));
                if (opts.path) {
                    const at = try installPath(allocator, io, env, root_dir, p.name);
                    try o.put(allocator, "path", if (at) |s| .{ .string = s } else .null);
                } else {
                    try o.put(allocator, "version", .{ .string = p.version });
                    try o.put(allocator, "description", nullOrString(p.description));
                }
            }
            try o.put(allocator, "abandoned", .{ .bool = false });
            try items.append(allocator, .{ .object = o });
        }
        var list: std.json.ObjectMap = .empty;
        const key: []const u8 = if (opts.scope.locked) "locked" else "installed";
        try list.put(allocator, key, .{ .array = .fromOwnedSlice(allocator, try items.toOwnedSlice(allocator)) });
        var out: std.ArrayList(u8) = .empty;
        try phpjson.encode(allocator, &out, .{ .object = list }, json_options);
        prompt.raw(out.items);
        return 0;
    }
    if (opts.name_only) {
        for (rows.items) |p| prompt.raw(p.name);
        return 0;
    }
    if (opts.path) {
        for (rows.items) |p| {
            const at = (try installPath(allocator, io, env, root_dir, p.name)) orelse "null";
            prompt.raw(try std.fmt.allocPrint(allocator, "{s} {s}", .{ p.name, at }));
        }
        return 0;
    }

    prompt.intro("ppkg show");
    var shown: usize = 0;
    for (rows.items) |p| {
        shown += 1;
        prompt.item(
            try std.fmt.allocPrint(allocator, "{s} {s}", .{ p.name, p.version }),
            if (p.description.len > 72) p.description[0..72] else p.description,
        );
    }
    if (shown == 0) prompt.muted("Nothing to show.");

    var dev_count: usize = 0;
    for (packages) |p| if (p.dev) {
        dev_count += 1;
    };
    prompt.outro(try std.fmt.allocPrint(
        allocator,
        "{d} shown  ·  {d} installed ({d} require-dev)",
        .{ shown, packages.len, dev_count },
    ));
    return 0;
}

/// The `homepage` and `source` of a package as Composer's view reads them:
/// an empty string is absent (ArrayLoader's `empty()` guard), so it is null.
fn nullOrString(s: []const u8) std.json.Value {
    return if (s.len == 0) .null else .{ .string = s };
}

/// The one-package path of `show`: a `-P` path, or the row with a warning.
/// `show --tree`.
///
/// With a package NAME, that package is the only tree. Without one, every
/// installed package the ROOT project requires by name is a tree, in the order
/// `usort(strcmp((string) $a, (string) $b))` puts them — `(string) $package` is
/// `name-<normalised version>`, and since every character a package name may
/// carry sorts at or above `-`, appending it cannot reorder two different
/// names: comparing the names alone gives the same order.
///
/// A `*` PATTERN is not a filter here. Composer's tree branch sits inside the
/// list path and never consults the pattern, so `show "acme/*" --tree` prints
/// every root requirement, the pattern counting for nothing. This does the
/// same, deliberately.
fn showTree(
    allocator: std.mem.Allocator,
    packages: []const Installed,
    root: manifest.Manifest,
    name: []const u8,
    opts: ShowOptions,
) !u8 {
    // `show` builds its repository as `[$rootRepo, $localRepo]`, and
    // `$rootRepo` is empty unless `--self`: no root package, and no platform
    // repo. So the walk sees the installed set and nothing else, which is why
    // a `php` or `ext-*` node carries no installed version.
    var parties: std.ArrayList(deptree.Party) = .empty;
    for (packages) |p| {
        try parties.append(allocator, .{
            .name = p.name,
            .version = p.version,
            .description = p.description,
            .requires = p.requires,
            .replaces = p.replaces,
            .provides = p.provides,
            .conflicts = p.conflicts,
        });
    }

    var trees: std.ArrayList(deptree.TreeNode) = .empty;
    if (name.len > 0) {
        for (parties.items) |p| {
            if (!std.ascii.eqlIgnoreCase(p.name, name)) continue;
            try trees.append(allocator, try deptree.packageTree(allocator, parties.items, p, describe(p.description)));
            break;
        }
        if (trees.items.len == 0) {
            // Composer raises this in the lookup BEFORE the tree branch, so a
            // tree for a package that is not installed fails exactly as the
            // ordinary single-package `show` does.
            prompt.err(try notFoundMessage(allocator, name, opts));
            return 1;
        }
    } else {
        const sorted = try allocator.dupe(deptree.Party, parties.items);
        std.mem.sort(deptree.Party, sorted, {}, lessPartyName);
        for (sorted) |p| {
            if (!isRootRequire(root, p.name)) continue;
            try trees.append(allocator, try deptree.packageTree(allocator, parties.items, p, describe(p.description)));
        }
    }

    if (opts.json) {
        const doc = try deptree.treeJson(allocator, trees.items);
        var out: std.ArrayList(u8) = .empty;
        try phpjson.encode(allocator, &out, doc, json_options);
        prompt.raw(out.items);
        return 0;
    }

    try deptree.printPackageTree(allocator, trees.items);
    return 0;
}

fn lessPartyName(_: void, a: deptree.Party, b: deptree.Party) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

/// A description as `getDescription()` returns it: null when the package has
/// none.
///
/// `Installed.description` cannot tell an ABSENT description from `""` — the
/// reader folds both to the empty string, and every other report here treats
/// them alike (`nullOrString` sends both to JSON `null`). `show --tree` is the
/// one place Composer distinguishes them, so this folds the other way and
/// reads `""` as absent. The cost is two bytes on a package that declares
/// `"description": ""` and means it: Composer ends its text line in a space
/// and writes `""`, ppkg writes neither. Declared in
/// `docs/COMPOSER-PARITY.md` Part 5.
fn describe(text: []const u8) ?[]const u8 {
    return if (text.len == 0) null else text;
}

fn showOne(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    packages: []const Installed,
    root: manifest.Manifest,
    name: []const u8,
    version: []const u8,
    opts: ShowOptions,
) !u8 {
    var found: ?Installed = null;
    for (packages) |p| {
        if (std.ascii.eqlIgnoreCase(p.name, name)) {
            found = p;
            break;
        }
    }

    if (found) |p| {
        if (version.len > 0) {
            const want = constraint.parse(allocator, version) catch {
                prompt.err(try std.fmt.allocPrint(allocator, "Invalid version constraint '{s}'.", .{version}));
                return 1;
            };
            const have = constraint.parseVersion(p.version);
            if (have == null or !want.matches(have.?)) found = null;
        }
    }

    if (found) |p| {
        if (opts.direct and !isRootRequire(root, p.name)) {
            prompt.err(try std.fmt.allocPrint(
                allocator,
                "Package \"{s}\" is installed but not a direct dependent of the root package.",
                .{p.name},
            ));
            return 1;
        }
        if (opts.path) {
            const at = (try installPath(allocator, io, env, root_dir, p.name)) orelse "null";
            prompt.raw(try std.fmt.allocPrint(allocator, "{s} {s}", .{ p.name, at }));
            return 0;
        }
        // `--latest` is the one line of this view that costs a lookup, and it
        // comes from the same engine as the `outdated` list rather than from a
        // second one standing beside it.
        var now = policy.nowSeconds(io);
        const verdict: ?Verdict = if (opts.latest)
            latestOne(allocator, io, env, root_dir, p.name, opts.latest_opts, &now) catch |e| switch (e) {
                error.RefusalReported => return 1,
                else => return e,
            }
        else
            null;
        // Composer's own test, in its order: outdated AND strict AND a latest
        // that differs AND is not abandoned. An abandoned replacement is not an
        // upgrade, so it does not make the run fail.
        const strict_fail = opts.strict_outdated and if (verdict) |x|
            x.has_installable and !(if (x.latest) |l| l.abandoned else false)
        else
            false;
        const code = if (opts.json)
            try showDetailJson(allocator, io, env, root_dir, p, verdict)
        else
            try showDetail(allocator, io, env, root_dir, p, verdict, now);
        return if (code == 0 and strict_fail) 1 else code;
    }

    prompt.err(try notFoundMessage(allocator, name, opts));
    return 1;
}

/// `show <package>` — Composer's `printPackageInfo`, which is the detail view.
///
/// Every line here is read off the installed package object, so the view needs
/// no network: the ONE exception is the `latest` line, which `--latest` asks
/// the repositories for and which arrives as a `Verdict` from the same lookup
/// `outdated` uses.
///
/// The `versions` line shows the installed release alone, marked `*`. That is
/// not a shortcut: without `--all` or `--available` Composer builds this view
/// from an installed-only repository set (`$repos = $installedRepo`), so it has
/// exactly one version to list. MEASURED 2026-12-24: `composer show psr/log` in
/// a project with packagist enabled prints `versions : * 3.0.2`, not the
/// package's whole release history.
fn showDetail(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    p: Installed,
    v: ?Verdict,
    now: i64,
) !u8 {
    const names = try packageNamesOf(allocator, p);

    prompt.raw(try std.fmt.allocPrint(allocator, "{s:<8} : {s}", .{ "name", p.name }));
    prompt.raw(try std.fmt.allocPrint(allocator, "{s:<8} : {s}", .{ "descrip.", p.description }));
    prompt.raw(try std.fmt.allocPrint(allocator, "{s:<8} : {s}", .{ "keywords", try joinWith(allocator, p.keywords, ", ") }));
    prompt.raw(try std.fmt.allocPrint(allocator, "{s:<8} : * {s}", .{ "versions", p.version }));
    if (!p.is_platform) {
        if (dateOf(p.time)) |d| {
            prompt.raw(try std.fmt.allocPrint(allocator, "{s:<8} : {s}, {s}", .{
                "released", d, try relativeTime(allocator, policy.parseTimeText(p.time).?, now),
            }));
        }
    }
    if (v) |verdict| try writeLatestLines(allocator, verdict, now);
    prompt.raw(try std.fmt.allocPrint(allocator, "{s:<8} : {s}", .{ "type", p.kind }));
    // Composer resolves the SPDX identifier to a full name, an OSI flag and a
    // url from composer/spdx-licenses. ppkg ships no copy of that table and
    // prints the identifier, which is what Composer itself prints for an
    // identifier the table does not know. DIVERGENCE, declared in the README.
    for (p.licenses) |l| prompt.raw(try std.fmt.allocPrint(allocator, "{s:<8} : {s}", .{ "license", l }));
    prompt.raw(try std.fmt.allocPrint(allocator, "{s:<8} : {s}", .{ "homepage", p.homepage }));
    prompt.raw(try std.fmt.allocPrint(allocator, "{s:<8} : [{s}] {s} {s}", .{ "source", p.source.kind, p.source.url, p.source.reference }));
    prompt.raw(try std.fmt.allocPrint(allocator, "{s:<8} : [{s}] {s} {s}", .{ "dist", p.dist.kind, p.dist.url, p.dist.reference }));
    if (!p.is_platform) {
        const at = (try installPath(allocator, io, env, root_dir, p.name)) orelse "null";
        prompt.raw(try std.fmt.allocPrint(allocator, "{s:<8} : {s}", .{ "path", at }));
    }
    prompt.raw(try std.fmt.allocPrint(allocator, "{s:<8} : {s}", .{ "names", try joinWith(allocator, names, ", ") }));

    // Composer's warning is about `$latestPackage`, which it has already
    // defaulted to `$package` when `--latest` found nothing — so with `-l` a
    // package whose NEWEST release is abandoned is warned about even though the
    // installed one carries no such flag, and a package that was abandoned and
    // has since been picked up again is not.
    const mark: Abandoned = if (v) |verdict|
        (if (verdict.latest) |l| Abandoned{ .flag = l.abandoned, .replacement = l.replacement } else p.abandoned)
    else
        p.abandoned;
    if (mark.flag) {
        prompt.err(if (mark.replacement.len > 0)
            try std.fmt.allocPrint(
                allocator,
                "Attention: This package is abandoned and no longer maintained. The author suggests using the {s} package instead.",
                .{mark.replacement},
            )
        else
            "Attention: This package is abandoned and no longer maintained.");
    }

    if (p.support.len > 0) {
        prompt.raw("");
        prompt.raw("support");
        for (p.support) |e| prompt.raw(try std.fmt.allocPrint(allocator, "{s} : {s}", .{ e.key, e.value }));
    }

    try writeAutoload(allocator, p);
    try writeLinks(allocator, "requires", p.requires);
    try writeLinks(allocator, "requires (dev)", p.requires_dev);
    if (p.suggests.len > 0) {
        prompt.raw("");
        prompt.raw("suggests");
        for (p.suggests) |e| prompt.raw(try std.fmt.allocPrint(allocator, "{s} {s}", .{ e.key, e.value }));
    }
    try writeLinks(allocator, "provides", p.provides);
    try writeLinks(allocator, "conflicts", p.conflicts);
    try writeLinks(allocator, "replaces", p.replaces);
    return 0;
}

/// The `latest` and `cooldown` lines, in Composer's own three-way shape: a
/// withheld release with nothing installable behind it takes the `latest` line
/// and says so; otherwise `latest` names the installable release and a withheld
/// one, if there is any, gets a line of its own.
fn writeLatestLines(allocator: std.mem.Allocator, v: Verdict, now: i64) !void {
    if (v.withheld != null and !v.has_installable) {
        prompt.raw(try std.fmt.allocPrint(allocator, "{s:<8} : {s} (still in the cooldown period, {s} left)", .{
            "latest", v.withheld.?.pretty, try untilText(allocator, v.withheld_available_in),
        }));
        return;
    }
    const l = v.latest orelse return;
    const released: []const u8 = if (dateOf(l.release_text)) |d|
        try std.fmt.allocPrint(allocator, " released {s}, {s}", .{ d, try relativeTime(allocator, policy.parseTimeText(l.release_text).?, now) })
    else
        "";
    prompt.raw(try std.fmt.allocPrint(allocator, "{s:<8} : {s}{s}", .{ "latest", l.pretty, released }));
    if (v.withheld) |w| {
        prompt.raw(try std.fmt.allocPrint(allocator, "{s:<8} : {s} (still in the cooldown period, {s} left)", .{
            "cooldown", w.pretty, try untilText(allocator, v.withheld_available_in),
        }));
    }
}

/// The `autoload` section.
///
/// Composer prints a heading for EVERY key the block declares and entries only
/// under `psr-0`, `psr-4` and `classmap` — so `exclude-from-classmap` and
/// `files` print a bare heading. MEASURED on symfony/console, which declares
/// `exclude-from-classmap` and shows it with nothing beneath it.
///
/// The headings follow the FILE's key order, which is what Composer walks;
/// `Autoload.order` carries it, because the parsed fields cannot.
fn writeAutoload(allocator: std.mem.Allocator, p: Installed) !void {
    const a = p.autoload;
    if (a.order.len == 0 and p.include_path.len == 0) return;

    prompt.raw("");
    prompt.raw("autoload");
    for (a.order) |key| {
        // Composer writes the heading for EVERY key, then entries for the
        // three it knows how to print.
        prompt.raw(key);
        if (std.mem.eql(u8, key, "psr-4") or std.mem.eql(u8, key, "psr-0")) {
            for (if (std.mem.eql(u8, key, "psr-4")) a.psr4 else a.psr0) |r| {
                // Composer's
                // `($name ?: '*') . ' => ' . (is_array($path) ? implode(', ', $path) : ($path ?: '.'))`:
                // the empty prefix prints as `*`, and an empty path as the
                // package root.
                const paths = try joinWith(allocator, r.paths, ", ");
                prompt.raw(try std.fmt.allocPrint(allocator, "{s} => {s}", .{
                    if (r.prefix.len == 0) "*" else r.prefix,
                    if (paths.len == 0) "." else paths,
                }));
            }
        } else if (std.mem.eql(u8, key, "classmap")) {
            prompt.raw(try joinWith(allocator, a.classmap, ", "));
        }
    }
    if (p.include_path.len > 0) {
        prompt.raw("include-path");
        prompt.raw(try joinWith(allocator, p.include_path, ", "));
    }
}

/// One `requires` / `provides` / `conflicts` / `replaces` section. Composer
/// prints nothing at all — not even the heading — when the list is empty.
fn writeLinks(allocator: std.mem.Allocator, title: []const u8, links: []const manifest.Dep) !void {
    if (links.len == 0) return;
    prompt.raw("");
    prompt.raw(title);
    for (links) |l| prompt.raw(try std.fmt.allocPrint(allocator, "{s} {s}", .{ l.name, l.constraint }));
}

/// `show <package> --format json` — Composer's `printPackageInfoAsJson`.
///
/// The key ORDER is Composer's and is MEASURED, not inferred from the source:
/// `composer show --format json symfony/console` on 2026-12-24 emits
/// name, description, keywords, type, homepage, names, versions, licenses,
/// source, dist, path, released, support, autoload, requires, devRequires,
/// provides, conflicts. A reader that parses JSON does not care, but a diff in
/// a parity run does, and so does anyone eyeballing two outputs side by side.
fn showDetailJson(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    p: Installed,
    v: ?Verdict,
) !u8 {
    var o: std.json.ObjectMap = .empty;
    try o.put(allocator, "name", .{ .string = p.name });
    // `getDescription()` and `getHomepage()` are both `?string`, so an absent
    // one is JSON null and not an empty string. The TEXT view casts to string
    // and prints an empty tail instead — the two views differ in Composer, not
    // only here.
    try o.put(allocator, "description", nullOrString(p.description));
    try o.put(allocator, "keywords", try jsonStrings(allocator, p.keywords));
    try o.put(allocator, "type", .{ .string = p.kind });
    try o.put(allocator, "homepage", nullOrString(p.homepage));
    try o.put(allocator, "names", try jsonStrings(allocator, try packageNamesOf(allocator, p)));
    try o.put(allocator, "versions", try jsonStrings(allocator, &.{p.version}));
    // Composer maps each identifier through composer/spdx-licenses to a
    // `{name, osi, url}` object and falls back to the bare string for an
    // identifier the table does not know. ppkg has no table, so every entry
    // takes that fallback. DIVERGENCE, declared in the README.
    if (p.licenses.len > 0) try o.put(allocator, "licenses", try jsonStrings(allocator, p.licenses));

    if (v) |verdict| {
        if (verdict.withheld != null and !verdict.has_installable) {
            try o.put(allocator, "latest", .{ .string = verdict.withheld.?.pretty });
            try o.put(allocator, "latest-status", .{ .string = "cooldown" });
            try o.put(allocator, "cooldown-available-in", .{ .string = try untilText(allocator, verdict.withheld_available_in) });
        } else if (verdict.latest) |l| {
            try o.put(allocator, "latest", .{ .string = l.pretty });
            if (verdict.withheld) |w| {
                try o.put(allocator, "cooldown-latest", .{ .string = w.pretty });
                try o.put(allocator, "cooldown-available-in", .{ .string = try untilText(allocator, verdict.withheld_available_in) });
            }
        }
    }

    // Composer writes the block only when the package declares the TYPE; a
    // declared block with an empty url still prints.
    if (p.source.kind.len > 0) try o.put(allocator, "source", try jsonReference(allocator, p.source));
    if (p.dist.kind.len > 0) try o.put(allocator, "dist", try jsonReference(allocator, p.dist));

    if (!p.is_platform) {
        const at = try installPath(allocator, io, env, root_dir, p.name);
        try o.put(allocator, "path", if (at) |a| .{ .string = a } else .null);
        if (p.time.len > 0) try o.put(allocator, "released", .{ .string = p.time });
    }
    // Same `$latestPackage` rule as the text view, and the key appears only
    // when there IS a replacement — `getReplacementPackage()` returning null
    // writes no key rather than a null one.
    const mark: Abandoned = if (v) |verdict|
        (if (verdict.latest) |l| Abandoned{ .flag = l.abandoned, .replacement = l.replacement } else p.abandoned)
    else
        p.abandoned;
    if (mark.flag and mark.replacement.len > 0) {
        try o.put(allocator, "replacement", .{ .string = mark.replacement });
    }
    if (p.suggests.len > 0) try o.put(allocator, "suggests", try jsonPairs(allocator, p.suggests));
    if (p.support.len > 0) try o.put(allocator, "support", try jsonPairs(allocator, p.support));

    const a = p.autoload;
    if (a.order.len > 0) {
        var al: std.json.ObjectMap = .empty;
        // Composer's `appendAutoload` walks the block and keeps only these
        // three keys — so a package whose autoload is `files` alone gets an
        // EMPTY `autoload` object, not none at all.
        for (a.order) |key| {
            if (std.mem.eql(u8, key, "psr-4")) {
                try al.put(allocator, key, try jsonNamespaces(allocator, a.psr4));
            } else if (std.mem.eql(u8, key, "psr-0")) {
                try al.put(allocator, key, try jsonNamespaces(allocator, a.psr0));
            } else if (std.mem.eql(u8, key, "classmap")) {
                try al.put(allocator, key, try jsonStrings(allocator, a.classmap));
            }
        }
        // PHP's `$autoload = []` stays an ARRAY when no key matched, and
        // `json_encode` writes an empty array as `[]`, never `{}`. MEASURED on
        // symfony/deprecation-contracts, whose autoload is `files` alone:
        // Composer emits `"autoload": []`.
        try o.put(allocator, "autoload", if (al.count() == 0)
            try jsonStrings(allocator, &.{})
        else
            .{ .object = al });
    }
    if (p.include_path.len > 0) try o.put(allocator, "include_path", try jsonStrings(allocator, p.include_path));

    // `Link::$TYPES`, in its declared order.
    try putLinks(allocator, &o, "requires", p.requires);
    try putLinks(allocator, &o, "devRequires", p.requires_dev);
    try putLinks(allocator, &o, "provides", p.provides);
    try putLinks(allocator, &o, "conflicts", p.conflicts);
    try putLinks(allocator, &o, "replaces", p.replaces);

    var out: std.ArrayList(u8) = .empty;
    try phpjson.encode(allocator, &out, .{ .object = o }, json_options);
    prompt.raw(out.items);
    return 0;
}

fn jsonStrings(allocator: std.mem.Allocator, parts: []const []const u8) !std.json.Value {
    var items: std.ArrayList(std.json.Value) = .empty;
    for (parts) |x| try items.append(allocator, .{ .string = x });
    return .{ .array = .fromOwnedSlice(allocator, try items.toOwnedSlice(allocator)) };
}

fn jsonPairs(allocator: std.mem.Allocator, entries: []const Suggestion) !std.json.Value {
    var o: std.json.ObjectMap = .empty;
    for (entries) |e| try o.put(allocator, e.key, .{ .string = e.value });
    return .{ .object = o };
}

fn jsonNamespaces(allocator: std.mem.Allocator, rules: []const manifest.NamespaceRule) !std.json.Value {
    var o: std.json.ObjectMap = .empty;
    for (rules) |r| {
        const key: []const u8 = if (r.prefix.len == 0) "*" else r.prefix;
        // The SHAPE the manifest used, not the count: Composer's
        // `appendAutoload` copies the raw value, so `"src"` comes back a string
        // and `["src"]` comes back a one-element list.
        if (r.paths.len == 0) {
            try o.put(allocator, key, .{ .string = "." });
        } else if (r.scalar) {
            try o.put(allocator, key, .{ .string = if (r.paths[0].len == 0) "." else r.paths[0] });
        } else {
            try o.put(allocator, key, try jsonStrings(allocator, r.paths));
        }
    }
    return .{ .object = o };
}

fn putLinks(allocator: std.mem.Allocator, o: *std.json.ObjectMap, key: []const u8, links: []const manifest.Dep) !void {
    if (links.len == 0) return;
    var m: std.json.ObjectMap = .empty;
    for (links) |l| try m.put(allocator, l.name, .{ .string = l.constraint });
    try o.put(allocator, key, .{ .object = m });
}

fn jsonReference(allocator: std.mem.Allocator, r: Reference) !std.json.Value {
    var o: std.json.ObjectMap = .empty;
    try o.put(allocator, "type", .{ .string = r.kind });
    try o.put(allocator, "url", .{ .string = r.url });
    try o.put(allocator, "reference", .{ .string = r.reference });
    return .{ .object = o };
}

/// Composer's `BasePackage::getNames()`: the package's own name, then what it
/// PROVIDES, then what it REPLACES, deduped with the first spelling winning.
fn packageNamesOf(allocator: std.mem.Allocator, p: Installed) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try out.append(allocator, p.name);
    for (p.provides) |d| if (!util.contains(out.items, d.name)) try out.append(allocator, d.name);
    for (p.replaces) |d| if (!util.contains(out.items, d.name)) try out.append(allocator, d.name);
    return out.toOwnedSlice(allocator);
}

/// The `Y-m-d` of a `time` string, or null when there is none.
///
/// The leading ten characters, NOT a reformat of the parsed instant: PHP
/// formats the date in the offset the string carries, so a release stamped
/// `+02:00` just after midnight is one date to PHP and the day before in UTC.
/// Packagist publishes `+00:00` and the two agree there, but the string is the
/// authority either way.
fn dateOf(text: []const u8) ?[]const u8 {
    if (text.len < 10) return null;
    if (policy.parseTimeText(text) == null) return null;
    for (text[0..10], 0..) |c, i| {
        const want_dash = i == 4 or i == 7;
        if (want_dash != (c == '-')) return null;
        if (!want_dash and !std.ascii.isDigit(c)) return null;
    }
    return text[0..10];
}

fn joinWith(allocator: std.mem.Allocator, parts: []const []const u8, sep: []const u8) ![]const u8 {
    return std.mem.join(allocator, sep, parts);
}

/// Composer's `Package "<name>" not found<hints>.`
///
/// The hints accumulate in `ShowCommand::execute` in a fixed order: the lock
/// file, the working directory, `--platform` for a platform name, then
/// `--available`. ppkg leaves the working-directory hint out — Composer adds it
/// whenever `--working-dir` was PASSED, and ppkg takes the directory as a
/// positional instead, so there is no option to test. The `--available` hint
/// always applies here, because the two flags that would suppress it are both
/// refused by this command.
fn notFoundMessage(allocator: std.mem.Allocator, name: []const u8, opts: ShowOptions) ![]const u8 {
    var hint: std.ArrayList(u8) = .empty;
    if (opts.scope.locked) try hint.appendSlice(allocator, " in lock file");
    // Composer adds this hint only when `--platform` was NOT given: with it,
    // the platform repository is exactly what was searched.
    if (isPlatformName(name) and !opts.platform) {
        try hint.appendSlice(allocator, ", try using --platform (-p) to show platform packages");
    }
    try hint.appendSlice(allocator, ", try using --available (-a) to show all available packages");
    return std.fmt.allocPrint(allocator, "Package \"{s}\" not found{s}.", .{ name, hint.items });
}

// ── why ───────────────────────────────────────────────────────────────────────

/// Which installed packages require `target`, and under what constraint.
/// `--recursive` and `--tree` on `why` / `prohibits`. `--tree` implies
/// `--recursive`: `BaseDependencyCommand` sets
/// `$recursive = $renderTree || $input->getOption('recursive')`, so the tree is
/// not a deeper walk than the table — it is the same walk drawn differently.
pub const DependencyOptions = struct {
    scope: Scope = .{},
    recursive: bool = false,
    tree: bool = false,
    /// The interpreter to ask about platform packages. `why` and `prohibits`
    /// build their repository WITH a `PlatformRepository` — unlike `show`,
    /// which does not — so `why php` is a question they answer.
    php_bin: []const u8 = "php",

    pub fn recurses(self: DependencyOptions) bool {
        return self.tree or self.recursive;
    }
};

/// The installed set plus the ROOT project, as one list the walk can read.
///
/// The root is a dependent like any other — Composer puts a
/// `RootPackageRepository` first in the list `InstalledRepository` is built
/// from. Without it `why <a package the project requires by name>` answers
/// "nothing", which is how this command read before 2026-12-24.
fn partiesOf(
    allocator: std.mem.Allocator,
    packages: []const Installed,
    root: manifest.Manifest,
    plat: platform_mod.Platform,
) ![]const deptree.Party {
    var out: std.ArrayList(deptree.Party) = .empty;
    try out.append(allocator, .{
        .name = if (root.name.len > 0) root.name else "__root__",
        // Empty, not "1.0.0": Composer compares against
        // `RootPackage::DEFAULT_PRETTY_VERSION` and renders `-` in the table
        // and nothing at all in the tree.
        .version = "",
        .is_root = true,
        .requires = root.require,
        .requires_dev = root.require_dev,
        .replaces = root.replace,
        .provides = root.provide,
        .conflicts = root.conflict,
    });
    for (packages) |p| {
        try out.append(allocator, .{
            .name = p.name,
            .version = p.version,
            .description = p.description,
            .requires = p.requires,
            .replaces = p.replaces,
            .provides = p.provides,
            .conflicts = p.conflicts,
        });
    }
    // `$repos[] = new PlatformRepository([], $platformOverrides);` — the third
    // repository these two commands build, and the reason `why php` answers
    // rather than refusing. It is NOT in `show`'s repository, which is why a
    // `php` node in `show --tree` carries no installed version.
    //
    // A `provided` fact is here under its own name, where Composer carries it
    // as a provide link on the library that answers for it. The edge set is
    // the same either way; a tree asked for the provided name heads itself
    // with that name rather than the provider's.
    for (plat.facts) |f| {
        try out.append(allocator, .{
            .name = f.name,
            .version = f.pretty,
            .description = try platform_mod.describe(allocator, f),
        });
    }
    return out.toOwnedSlice(allocator);
}

/// Composer's needle set: the name asked for, plus — for the inverted command —
/// everything the matching packages REPLACE, so `prohibits` finds a package
/// through the name it stands in for.
fn needlesOf(
    allocator: std.mem.Allocator,
    parties: []const deptree.Party,
    target: []const u8,
    inverted: bool,
) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try out.append(allocator, target);
    if (!inverted) return out.toOwnedSlice(allocator);
    for (parties) |p| {
        if (!std.ascii.eqlIgnoreCase(p.name, target)) continue;
        for (p.replaces) |dep| try out.append(allocator, dep.name);
    }
    return out.toOwnedSlice(allocator);
}

/// Whether any installed package answers to this name, through its own name,
/// its `provide` or its `replace` — Composer's
/// `findPackagesWithReplacersAndProviders`, which decides whether the command
/// runs at all.
fn anyoneAnswersTo(parties: []const deptree.Party, name: []const u8) ?deptree.Party {
    for (parties) |p| {
        if (std.ascii.eqlIgnoreCase(p.name, name)) return p;
        for (p.provides) |d| if (std.ascii.eqlIgnoreCase(d.name, name)) return p;
        for (p.replaces) |d| if (std.ascii.eqlIgnoreCase(d.name, name)) return p;
    }
    return null;
}

/// The platform repository `why` and `prohibits` build, `config.platform`
/// applied. Unlike `check-platform-reqs`, these two DO honour the overrides:
/// Composer passes `$composer->getConfig()->get('platform')` straight into the
/// `PlatformRepository` it adds to their repository list.
///
/// A machine with no usable interpreter yields an empty platform rather than an
/// error: the dependents of an installed package do not depend on it, and
/// refusing the whole command over it would answer a question nobody asked.
fn platformFor(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root: manifest.Manifest,
    opts: DependencyOptions,
) platform_mod.Platform {
    return platform_mod.detect(allocator, io, env, opts.php_bin, root.config_platform) catch
        platform_mod.Platform.empty;
}

/// Composer's notice for a platform needle, on stderr:
/// `Package "php *" found in version "8.6.1".`, with
/// ` (version provided by config.platform)` when the version it found is one
/// the project pinned. It replaces the `prohibits` "already installed" line —
/// the two are branches of one `elseif` chain, and the platform branch comes
/// first — so a platform needle never takes the early return.
fn notePlatformNeedle(
    allocator: std.mem.Allocator,
    plat: platform_mod.Platform,
    needle: []const u8,
    text_constraint: []const u8,
) !void {
    if (!isPlatformName(needle)) return;
    const fact = plat.versionOf(needle) orelse return;
    prompt.warn(try std.fmt.allocPrint(
        allocator,
        "Package \"{s} {s}\" found in version \"{s}\"{s}.",
        .{
            needle,
            text_constraint,
            fact.pretty,
            if (fact.overridden) " (version provided by config.platform)" else "",
        },
    ));
}

/// The line above a `why --tree` or `prohibits --tree`: `name version
/// description`, always three fields.
///
/// Composer writes it with one `sprintf('%s %s %s', …)` and `(string)
/// getDescription()`, so a package with no description still gets both
/// separating spaces and the line ends in one. The description is NOT cut at
/// its first line here — that is `show --tree`'s `strtok`, and this command
/// does not have it. MEASURED 2026-12-24 on a package described as
/// `"first line\nsecond line"`: `composer why` writes both lines and the tree
/// follows under the second.
fn treeHeading(allocator: std.mem.Allocator, pkg: deptree.Party) ![]const u8 {
    return std.fmt.allocPrint(allocator, "{s} {s} {s}", .{ pkg.name, pkg.version, pkg.description });
}

/// Composer's `elseif` chain, shared by `why` and `prohibits`.
///
/// What decides it is `$installedRepo->findPackage($needle, $textConstraint)` —
/// the needle AT the asked-for version, by its OWN name. A package found only
/// through a `replace` or a `provide` does not satisfy it, which is why
/// `why acme/legacy-c` warns even though the command runs:
///
///   not found      → look in the default repositories; for a platform needle
///                    with a lower bound, inject a stand-in and say NOTHING;
///                    otherwise warn that the answer below is incomplete
///   found, platform → the "found in version" notice, then WALK
///   found, inverted → "already installed", and STOP (`prohibits` only)
///
/// Returns an exit code when the walk must not happen, else null.
///
/// ppkg has no remote lookup in the first branch, so it cannot find a version
/// this project has never installed. Composer can, and when it does it adds
/// that package to the walk — which is how `prohibits psr/log 2.0` grows a node
/// for 2.0's own unmet requirements. Declared in `docs/COMPOSER-PARITY.md`.
fn dependencyPreamble(
    allocator: std.mem.Allocator,
    plat: platform_mod.Platform,
    parties: []const deptree.Party,
    target: []const u8,
    version: []const u8,
    want: ?constraint.Constraint,
    inverted: bool,
) !?u8 {
    // `findPackage`: the package's OWN name, and a version the constraint
    // accepts. Replacers and providers do not count here, though they did for
    // the "could not find package" check one step earlier.
    const matched: ?[]const u8 = blk: {
        for (parties) |p| {
            if (!std.ascii.eqlIgnoreCase(p.name, target)) continue;
            if (want) |c| {
                if (!c.accepts(p.version)) continue;
            }
            break :blk p.version;
        }
        break :blk null;
    };

    if (matched == null) {
        if (!isPlatformName(target)) {
            prompt.err(try std.fmt.allocPrint(
                allocator,
                "Package \"{s}\" could not be found with constraint \"{s}\", results below will most likely be incomplete.",
                .{ target, version },
            ));
        }
        return null;
    }
    if (isPlatformName(target)) {
        try notePlatformNeedle(allocator, plat, target, version);
        return null;
    }
    if (!inverted) return null;
    // `$this->getIO()->write(...)` — stdout, undecorated, so no gutter.
    prompt.plain(try std.fmt.allocPrint(
        allocator,
        "Package \"{s}\" {s} is already installed! To find out why, run `ppkg why {s}`",
        .{ target, matched.?, target },
    ));
    return 0;
}

pub fn why(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    target: []const u8,
    opts: DependencyOptions,
) !u8 {
    const packages = try packagesFor(allocator, io, env, root_dir, opts.scope);
    const root = (try manifest.readRoot(allocator, io, env, root_dir)) orelse manifest.Manifest{};
    const plat = platformFor(allocator, io, env, root, opts);
    const parties = try partiesOf(allocator, packages, root, plat);

    // Composer refuses outright rather than reporting an empty answer: a name
    // nothing answers to cannot have dependents, and "0 dependents" reads as a
    // fact about the project instead of a typo in the argument.
    const needle_pkg = anyoneAnswersTo(parties, target) orelse {
        prompt.err(try std.fmt.allocPrint(allocator, "Could not find package \"{s}\" in your project", .{target}));
        return 1;
    };
    // `why` declares no constraint argument, so Composer's `$textConstraint`
    // is the literal `*` and its `$constraint` is null.
    if (try dependencyPreamble(allocator, plat, parties, target, "*", null, false)) |code| return code;

    const results = try deptree.dependents(
        allocator,
        parties,
        &.{target},
        null,
        false,
        opts.recurses(),
        &.{target},
    );

    if (results.len == 0) {
        prompt.warn(try std.fmt.allocPrint(
            allocator,
            "There is no installed package depending on \"{s}\"",
            .{target},
        ));
        // Composer's `$return = $inverted ? 0 : 1` — for `why`, an empty answer
        // is a non-zero exit.
        return 1;
    }

    if (opts.tree) {
        prompt.raw(try treeHeading(allocator, needle_pkg));
        try deptree.printTree(allocator, results, "");
        return 0;
    }
    try deptree.printTable(allocator, results);
    return 0;
}

/// Composer truncates a description at its first newline (`strtok(.., "\r\n")`)
/// before putting it on a tree's header line.
fn firstLine(text: []const u8) []const u8 {
    const cut = std.mem.indexOfAny(u8, text, "\r\n") orelse return text;
    return text[0..cut];
}

// ── licenses ──────────────────────────────────────────────────────────────────

pub fn licenses(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    scope: Scope,
    /// `--format json` — Composer's own shape: the root's name, version and
    /// license, then every dependency keyed by name. MEASURED against
    /// `composer licenses --format=json` on 2026-12-23, including that the
    /// root's `license` and each dependency's are ARRAYS even when there is
    /// one, and that the root version is its resolved one.
    as_json: bool,
) !u8 {
    const packages = try packagesFor(allocator, io, env, root_dir, scope);

    if (as_json) return licensesJson(allocator, io, env, root_dir, packages);

    prompt.intro("ppkg licenses");

    var names: std.ArrayList([]const u8) = .empty;
    var counts: std.ArrayList(usize) = .empty;
    var unlicensed: std.ArrayList([]const u8) = .empty;

    for (packages) |p| {
        if (p.licenses.len == 0) {
            try unlicensed.append(allocator, p.name);
            continue;
        }
        for (p.licenses) |l| {
            var hit: ?usize = null;
            for (names.items, 0..) |n, i| if (std.mem.eql(u8, n, l)) {
                hit = i;
            };
            if (hit) |i| counts.items[i] += 1 else {
                try names.append(allocator, l);
                try counts.append(allocator, 1);
            }
        }
    }

    for (names.items, counts.items) |name, count| {
        prompt.item(name, try std.fmt.allocPrint(allocator, "{d} package(s)", .{count}));
    }

    // Worth calling out rather than folding into a count: a dependency with no
    // declared licence is the one a redistribution review has to look at.
    if (unlicensed.items.len > 0) {
        prompt.section("No declared licence");
        for (unlicensed.items) |n| prompt.muted(try std.fmt.allocPrint(allocator, "    {s}", .{n}));
    }

    prompt.outro(try std.fmt.allocPrint(allocator, "{d} package(s)", .{packages.len}));
    return 0;
}

// ── outdated ──────────────────────────────────────────────────────────────────

/// The switches `outdated` acts on. `constrained_only` and `with_dev` are ppkg's
/// own; the rest are Composer's `outdated`, which is `show --latest --outdated`
/// with the same meaning. cli.zig refuses the ones not listed here.
pub const OutdatedOptions = struct {
    /// Only report upgrades the project's own constraints already allow.
    /// The default reports everything, marking which is which.
    constrained_only: bool = false,
    /// Include dev branches as upgrade candidates.
    with_dev: bool = false,
    /// `--locked`: the lock's packages, not what is in vendor/.
    locked: bool = false,
    /// `--no-dev`: drop require-dev and what only it reaches.
    no_dev: bool = false,
    /// `-D`: only packages the root project requires itself.
    direct: bool = false,
    /// `-a` / `--all`: list the up-to-date packages as well.
    all: bool = false,
    /// `--strict`: exit 1 when anything is outdated.
    strict: bool = false,
    /// `-M`, `-m`, `--patch-only`: at most one. Each narrows the target
    /// constraint the candidate must satisfy, as Composer's `findLatestPackage` does.
    major_only: bool = false,
    minor_only: bool = false,
    patch_only: bool = false,
    /// `--ignore`: package-name patterns (`*` is a wildcard) left out of the list.
    ignore: []const []const u8 = &.{},
    /// `--cooldown-period` was given. `cooldown_seconds` is its value; 0 turns
    /// the cooldown off for this run, whatever the policy says.
    cooldown_override: bool = false,
    cooldown_seconds: i64 = 0,
    /// `--ignore-platform-req` / `--ignore-platform-reqs`: platform
    /// requirements not to hold a candidate back.
    ignore_platform: platform_mod.Ignore = .{},
    /// The interpreter to ask about the platform. Empty skips the probe, and
    /// then nothing is filtered on it — see `installableHere`.
    php_bin: []const u8 = "",
    /// `-A` / `--sort-by-age`: show the INSTALLED version's age and sort
    /// oldest first. Composer's `usort` is
    /// `$a->getReleaseDate() <=> $b->getReleaseDate()` — ascending, and on the
    /// installed package, not on the latest release.
    sort_by_age: bool = false,
    /// `-f json`.
    json: bool = false,
    /// Restrict the lookup to the packages this pattern names (`*` is a
    /// wildcard). `show --latest <package>` needs the same verdict this command
    /// computes for a row — not a second, nearly-identical lookup that would
    /// drift from it. Empty means every package, which is `outdated`.
    only: []const u8 = "",
};

/// One release a package could be moved to, read from the repository.
const Pick = struct {
    pretty: []const u8,
    version: constraint.Version,
    /// The release's `time`, verbatim, or "" when the repository gave none.
    release_text: []const u8 = "",
    release_at: ?i64 = null,
    abandoned: bool = false,
    replacement: []const u8 = "",
};

/// What `outdated` decided about one installed package.
const Verdict = struct {
    pkg: Installed,
    /// Composer's `$latestPackage`: the best release, or the installed one when
    /// a cooldown withholds everything newer than it.
    latest: ?Pick,
    /// The earliest release newer than the baseline that the cooldown withholds.
    withheld: ?Pick,
    withheld_available_in: i64,
    /// What the row SHOWS as its latest: the withheld release when nothing
    /// installable is newer, otherwise `latest`.
    shown: ?Pick,
    has_installable: bool,
    up_to_date: bool,
};

/// Compare what is installed against what the repositories offer.
///
/// Two distinct answers, and conflating them is the usual mistake: a release can
/// be newer AND already allowed by the constraint in composer.json (so an
/// `update` would take it), or newer and OUTSIDE it (so it needs the constraint
/// widened first). The second is not actionable by an update, and reporting them
/// the same way sends people to run a command that will do nothing.
/// `licenses --format json`.
fn licensesJson(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    packages: []const Installed,
) !u8 {
    const root = (try manifest.readRoot(allocator, io, env, root_dir)) orelse manifest.Manifest{};
    const root_licenses = try rootLicenses(allocator, io, env, root_dir);

    var deps: std.json.ObjectMap = .empty;
    for (packages) |p| {
        var o: std.json.ObjectMap = .empty;
        try o.put(allocator, "version", .{ .string = p.version });
        try o.put(allocator, "license", try stringArray(allocator, p.licenses));
        try deps.put(allocator, p.name, .{ .object = o });
    }

    var top: std.json.ObjectMap = .empty;
    try top.put(allocator, "name", .{ .string = root.name });
    // Composer prints the RESOLVED root version, which for a manifest with no
    // `version` is its `1.0.0+no-version-set` placeholder — the same string
    // `archive` and `install` already use here, so emitting null instead would
    // have made this one report disagree with the rest of ppkg as well as with
    // Composer. MEASURED: `composer licenses --format=json` on a versionless
    // manifest prints exactly that.
    const root_version = if (root.version.len > 0) root.version else "1.0.0+no-version-set";
    try top.put(allocator, "version", .{ .string = root_version });
    try top.put(allocator, "license", try stringArray(allocator, root_licenses));
    try top.put(allocator, "dependencies", .{ .object = deps });

    var out: std.ArrayList(u8) = .empty;
    try phpjson.encode(allocator, &out, .{ .object = top }, json_options);
    prompt.raw(out.items);
    return 0;
}

/// `fund --format json` — keyed by VENDOR, then by funding url, then the bare
/// package names under that vendor. MEASURED: Composer groups by the vendor
/// half of the name and strips it from the members.
fn fundJson(allocator: std.mem.Allocator, packages: []const Installed) !u8 {
    // (vendor, url) -> the bare package names under it. Built in a flat list
    // because the shape is grouped twice and a map of maps of lists in
    // std.json's managed Array is more bookkeeping than the data deserves.
    const Bucket = struct {
        vendor: []const u8,
        url: []const u8,
        members: std.ArrayList([]const u8),
    };
    var buckets: std.ArrayList(Bucket) = .empty;

    for (packages) |p| {
        if (p.funding.len == 0) continue;
        const slash = std.mem.indexOfScalar(u8, p.name, '/');
        const vendor = if (slash) |i| p.name[0..i] else p.name;
        const short = if (slash) |i| p.name[i + 1 ..] else p.name;
        for (p.funding) |f| {
            const url = try sponsorsUrl(allocator, f.key, f.value);
            var hit: ?*Bucket = null;
            for (buckets.items) |*b| {
                if (std.mem.eql(u8, b.vendor, vendor) and std.mem.eql(u8, b.url, url)) hit = b;
            }
            if (hit) |b| {
                try b.members.append(allocator, short);
            } else {
                var members: std.ArrayList([]const u8) = .empty;
                try members.append(allocator, short);
                try buckets.append(allocator, .{ .vendor = vendor, .url = url, .members = members });
            }
        }
    }

    var vendors: std.json.ObjectMap = .empty;
    for (buckets.items) |b| {
        var by_url: std.json.ObjectMap = if (vendors.get(b.vendor)) |v| v.object else .empty;
        try by_url.put(allocator, b.url, try stringArray(allocator, b.members.items));
        try vendors.put(allocator, b.vendor, .{ .object = by_url });
    }

    var out: std.ArrayList(u8) = .empty;
    try phpjson.encode(allocator, &out, .{ .object = vendors }, json_options);
    prompt.raw(out.items);
    return 0;
}

/// Composer rewrites a bare GitHub profile into its sponsors page, but ONLY
/// when the funding entry's `type` is `github` and the url is exactly
/// `https://github.com/<one-segment>`. From `FundCommand::insertFundingData`:
/// `{^https://github.com/([^/]+)$}`. A url with a second segment is left alone,
/// and so is a github.com url declared under any other type.
fn sponsorsUrl(allocator: std.mem.Allocator, kind: []const u8, url: []const u8) ![]const u8 {
    if (!std.mem.eql(u8, kind, "github")) return url;
    const prefix = "https://github.com/";
    if (!std.mem.startsWith(u8, url, prefix)) return url;
    const rest = url[prefix.len..];
    if (rest.len == 0) return url;
    if (std.mem.indexOfScalar(u8, rest, '/') != null) return url;
    return std.fmt.allocPrint(allocator, "https://github.com/sponsors/{s}", .{rest});
}

fn stringArray(allocator: std.mem.Allocator, items: []const []const u8) !std.json.Value {
    var arr: std.ArrayList(std.json.Value) = .empty;
    for (items) |x| try arr.append(allocator, .{ .string = x });
    return .{ .array = .fromOwnedSlice(allocator, try arr.toOwnedSlice(allocator)) };
}

/// The root manifest's `license`, which `manifest.Manifest` does not model.
fn rootLicenses(allocator: std.mem.Allocator, io: Io, env: *EnvMap, root_dir: []const u8) ![]const []const u8 {
    const path = try rootfile.manifestPath(allocator, env, root_dir);
    const source = Dir.cwd().readFileAlloc(io, path, allocator, .limited(16 * 1024 * 1024)) catch return &.{};
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, source, .{}) catch return &.{};
    if (parsed != .object) return &.{};
    return strList(allocator, parsed.object, "license");
}

/// Every installed package's verdict, which `outdated` prints as rows and the
/// `show --latest <package>` detail view reads one of.
///
/// Split out so there is ONE answer to "what is the latest release of this
/// package": the detail view's `latest` line and the list's `Latest` column
/// come from the same lookup, the same cooldown, the same platform filter and
/// the same stability floor. Two implementations of that would disagree, and
/// the disagreement would show up as a detail view recommending an upgrade the
/// list does not offer.
///
/// `error.RefusalReported` means the refusal is already on the error stream
/// and the caller owes the operator nothing but an exit code.
fn computeVerdicts(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    opts: OutdatedOptions,
    out_root: *manifest.Manifest,
    out_unchecked: *usize,
    out_now: *i64,
) ![]Verdict {
    const scope: Scope = .{ .locked = opts.locked, .no_dev = opts.no_dev };
    const packages = try packagesFor(allocator, io, env, root_dir, scope);
    const root = (try manifest.readRoot(allocator, io, env, root_dir)) orelse manifest.Manifest{};
    const cache_dir = try fetch.cacheRoot(allocator, env, root_dir);
    // `config.platform` overrides ride along, which is what makes this
    // testable offline and is how Composer models a deploy target that is not
    // the machine running the command.
    const plat: platform_mod.Platform = if (opts.php_bin.len == 0)
        platform_mod.Platform.empty
    else
        platform_mod.detect(allocator, io, env, opts.php_bin, root.config_platform) catch
            platform_mod.Platform.empty;

    const base = policy.fromSettings(allocator, settings.load(allocator, io, env, root_dir), env) catch {
        prompt.err(try std.fmt.allocPrint(allocator, "config.policy cannot be read: {s}.", .{policy.refusal}));
        return error.RefusalReported;
    };
    // The cooldown this run applies: the override when one is given, else the
    // policy's own when it blocks for `update` (Composer's getBlockingCooldownPolicy).
    var cooldown: ?policy.Cooldown = null;
    var cooldown_period: i64 = 0;
    if (opts.cooldown_override) {
        cooldown_period = opts.cooldown_seconds;
    } else if (base.enabled and base.cooldown.active(.update)) {
        cooldown_period = base.cooldown.period orelse 0;
    }
    if (cooldown_period > 0) {
        var c = base.cooldown;
        c.list.block = true;
        c.period = cooldown_period;
        cooldown = c;
    }
    const now = policy.nowSeconds(io);
    const floor = constraint.stabilityFromName(root.minimum_stability);

    var verdicts: std.ArrayList(Verdict) = .empty;
    var unchecked: usize = 0;

    for (packages) |p| {
        // `only` is not a Composer switch: it is how `show --latest <name>`
        // asks this loop about the package it was given. It takes a glob,
        // because `show -l 'symfony/*'` is a list of the matches and not a
        // detail view. Filtering BEFORE the version parse keeps `unchecked`
        // about the packages asked for and nothing else.
        if (opts.only.len > 0 and !globMatches(opts.only, p.name)) continue;
        const current = constraint.parseVersion(p.version) orelse {
            unchecked += 1;
            continue;
        };
        const candidates = resolve_mod.declaredVersionsOf(allocator, io, root, cache_dir, p.name, .{
            .dev = opts.with_dev,
        }) catch {
            // A path repository, or a package no declared repository serves.
            // Expected, not a failure: counted, and reported as such.
            unchecked += 1;
            continue;
        };

        const target = try targetFor(allocator, p.version, opts);
        const preferred: constraint.Stability = if (root.prefer_stable) current.stability else floor;

        // Every candidate the repositories offer that the minimum stability and
        // the target constraint allow — Composer's RepositorySet + findPackages.
        var pool: std.ArrayList(Pick) = .empty;
        for (candidates) |c| {
            const v = constraint.parseVersion(c.version) orelse continue;
            if (@backingInt(v.stability) < @backingInt(floor)) continue;
            if (target) |t| if (!t.matches(v)) continue;
            if (!opts.with_dev and v.isBranch()) continue;
            // Composer passes a `$platformReqFilter` into `findLatestPackage`,
            // so a release whose `require` this machine cannot meet is not the
            // latest. MEASURED with `config.platform.php = 7.4.0`:
            // `composer outdated` reports psr/log 1.1.4, and only
            // `--ignore-platform-reqs` makes it report 3.0.2. Without this,
            // every answer here was the `--ignore-platform-reqs` one, which
            // names an upgrade the project cannot install.
            if (!installableHere(allocator, c, plat, opts.ignore_platform)) continue;
            try pool.append(allocator, pickOf(c, v));
        }
        std.mem.sort(Pick, pool.items, preferred, byComposerRank);

        // The cooldown filter, in Composer's order: a release inside the period
        // is withheld, not chosen; a dev branch and an exempt release never are.
        var accepted: std.ArrayList(Pick) = .empty;
        var withheld_all: std.ArrayList(Pick) = .empty;
        for (pool.items) |pk| {
            if (cooldown) |cd| {
                if (pk.version.isBranch() or pk.version.stability == .dev or cd.exempt(p.name, pk.pretty)) {
                    try accepted.append(allocator, pk);
                    continue;
                }
                if (pk.release_at == null) {
                    // Composer refuses here: the cooldown cannot tell new from old.
                    // ppkg does the same (policy.zig's Gate). Refusing is the safe answer.
                    prompt.err(try std.fmt.allocPrint(
                        allocator,
                        "{s} {s} has no published-time, so the cooldown policy cannot tell whether it is new or old. Make sure the repository provides publication times, or set \"require-published-time\": false on that repository, which this command does not read.",
                        .{ p.name, pk.pretty },
                    ));
                    return error.RefusalReported;
                }
                if (pk.release_at.? > now - cooldown_period) {
                    try withheld_all.append(allocator, pk);
                    continue;
                }
            }
            try accepted.append(allocator, pk);
        }

        var latest: ?Pick = if (accepted.items.len > 0) accepted.items[0] else null;
        var withheld: ?Pick = null;
        var withheld_at: i64 = 0;
        if (cooldown != null) {
            // Composer's findLatestPackage: the earliest withheld release newer
            // than the baseline is what the row offers "in N". When the installed
            // release itself is withheld, the installed one is the latest.
            const baseline_is_latest = latest != null and latest.?.version.order(current) == .gt;
            const baseline = if (baseline_is_latest) latest.?.version else current;
            var installed_withheld = false;
            for (withheld_all.items) |w| {
                if (std.mem.eql(u8, w.pretty, p.version)) installed_withheld = true;
                if (w.version.order(baseline) != .gt) continue;
                if (withheld == null or w.release_at.? < withheld.?.release_at.?) {
                    withheld = w;
                }
            }
            if (withheld) |w| withheld_at = w.release_at.? + cooldown_period - now;
            if (installed_withheld and (latest == null or latest.?.version.order(current) == .lt)) {
                latest = .{ .pretty = p.version, .version = current, .release_text = p.time, .release_at = parseTimeOf(p.time) };
            }
        }

        const has_installable = latest != null and !std.mem.eql(u8, latest.?.pretty, p.version);
        const shown: ?Pick = if (withheld != null and !has_installable) withheld else latest;
        const latest_abandoned = if (latest) |l| l.abandoned else false;
        const up_to_date = (latest != null and !has_installable and !latest_abandoned) or
            (latest == null and opts.major_only);
        try verdicts.append(allocator, .{
            .pkg = p,
            .latest = latest,
            .withheld = withheld,
            .withheld_available_in = withheld_at,
            .shown = shown,
            .has_installable = has_installable,
            .up_to_date = up_to_date,
        });
    }

    out_root.* = root;
    out_unchecked.* = unchecked;
    out_now.* = now;
    return verdicts.toOwnedSlice(allocator);
}

/// Compare what is installed against what the repositories offer.
pub fn outdated(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    opts: OutdatedOptions,
) !u8 {
    var root: manifest.Manifest = .{};
    var unchecked: usize = 0;
    var now: i64 = 0;
    const verdicts = computeVerdicts(allocator, io, env, root_dir, opts, &root, &unchecked, &now) catch |e| switch (e) {
        // The refusal is already on the error stream; the exit code is all
        // that is left to report.
        error.RefusalReported => return 1,
        else => return e,
    };

    // The rows the operator sees, with Composer's `--outdated` rule: a package
    // is left out when it is up to date AND nothing is withheld, or when an
    // `--ignore` pattern names it.
    var rows: std.ArrayList(Verdict) = .empty;
    for (verdicts) |v| {
        if (opts.direct and !isRootRequire(root, v.pkg.name)) continue;
        const ignored = ignoredByPattern(opts.ignore, v.pkg.name);
        if (!opts.all and (ignored or (v.up_to_date and v.withheld == null))) continue;
        if (opts.constrained_only and !constrainedOk(allocator, root, v)) continue;
        try rows.append(allocator, v);
    }

    if (opts.sort_by_age) {
        // Oldest first. A package with no `time` sorts before one that has a
        // date: PHP's `<=>` puts null below any DateTimeInterface, and this is
        // the order Composer's `usort` produces for the same input.
        std.mem.sort(Verdict, rows.items, AgeSort{ .root = root }, AgeSort.less);
    }

    // `--strict` reads the outdated set before `--ignore`'s rows are dropped,
    // exactly as Composer does: an ignored package is not a row, but it still
    // counts toward the exit code only when the `--outdated` filter skipped it.
    var any_outdated = false;
    for (verdicts) |v| {
        if (opts.direct and !isRootRequire(root, v.pkg.name)) continue;
        const ignored = ignoredByPattern(opts.ignore, v.pkg.name);
        if (!opts.all and ignored) continue;
        if (!v.up_to_date) any_outdated = true;
    }

    if (opts.json) {
        try printOutdatedJson(allocator, root, rows.items, opts.locked, now);
    } else {
        printOutdatedText(allocator, env, root, rows.items, unchecked, opts.sort_by_age, now);
    }

    return if (opts.strict and any_outdated) 1 else 0;
}

/// The latest release of ONE installed package, for `show --latest <package>`.
///
/// Null means the repositories offer nothing this machine could install — a
/// path repository, a package no declared repository serves, or a release whose
/// platform requirements do not hold here. Composer prints no `latest` line in
/// that case, so neither does the detail view.
pub fn latestOne(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    name: []const u8,
    opts: OutdatedOptions,
    out_now: *i64,
) !?Verdict {
    var one = opts;
    one.only = name;
    // The detail view answers about the package it was GIVEN, whether or not
    // that package is outdated and whether or not the root requires it itself.
    one.all = true;
    one.direct = false;
    var root: manifest.Manifest = .{};
    var unchecked: usize = 0;
    const found = try computeVerdicts(allocator, io, env, root_dir, one, &root, &unchecked, out_now);
    return if (found.len == 0) null else found[0];
}

/// The target constraint `-M`/`-m`/`--patch-only` impose, as Composer's
/// `findLatestPackage` builds it, or null when there is none. A version with no
/// numeric start cannot take a major target, so it has none (and is up to date).
fn targetFor(allocator: std.mem.Allocator, installed: []const u8, opts: OutdatedOptions) !?constraint.Constraint {
    if (!opts.major_only and !opts.minor_only and !opts.patch_only) return null;
    if (opts.minor_only) {
        const text = try std.fmt.allocPrint(allocator, "^{s}", .{installed});
        return try constraint.parse(allocator, text);
    }
    if (opts.patch_only) {
        // Trailing `.0` groups go, then the groups are padded back to the count
        // Composer wants: four for a 0.x line, three otherwise.
        var trimmed: []const u8 = installed;
        while (std.mem.endsWith(u8, trimmed, ".0")) trimmed = trimmed[0 .. trimmed.len - 2];
        const parts_needed: usize = if (installed.len > 0 and installed[0] == '0') 4 else 3;
        var text: std.ArrayList(u8) = .empty;
        try text.append(allocator, '~');
        try text.appendSlice(allocator, trimmed);
        var dots = std.mem.count(u8, trimmed, ".");
        while (dots + 1 < parts_needed) : (dots += 1) try text.appendSlice(allocator, ".0");
        return try constraint.parse(allocator, text.items);
    }
    // --major-only: `>=` the next major on the installed line. A 0.x line steps
    // its first meaningful part, as Composer's `zero_major` regex does.
    var zero: usize = 0;
    var rest = installed;
    while (std.mem.startsWith(u8, rest, "0.")) {
        zero += 2;
        rest = rest[2..];
    }
    const dot = std.mem.indexOfScalar(u8, rest, '.') orelse return null;
    const first = std.fmt.parseInt(u32, rest[0..dot], 10) catch return null;
    const text = try std.fmt.allocPrint(allocator, ">={s}{d}", .{ if (zero > 0) "0." else "", first + 1 });
    return try constraint.parse(allocator, text);
}

/// Composer's `BasePackage`/`VersionSelector` order for the best candidate: a
/// release at or above the preferred stability first, newest first; below it,
/// the more stable first, then newest.
fn byComposerRank(preferred: constraint.Stability, a: Pick, b: Pick) bool {
    // constraint.Stability ascends with stability (dev = 0 … stable = 4).
    const a_ok = @backingInt(a.version.stability) >= @backingInt(preferred);
    const b_ok = @backingInt(b.version.stability) >= @backingInt(preferred);
    if (a_ok != b_ok) return a_ok;
    if (!a_ok and a.version.stability != b.version.stability) {
        return @backingInt(a.version.stability) > @backingInt(b.version.stability);
    }
    return a.version.order(b.version) == .gt;
}

fn pickOf(c: packagist.Candidate, v: constraint.Version) Pick {
    var pk: Pick = .{ .pretty = c.version, .version = v };
    if (c.field("time")) |t| {
        if (t == .string) {
            pk.release_text = t.string;
            pk.release_at = policy.parseTimeText(t.string);
        }
    }
    if (c.field("abandoned")) |a| switch (a) {
        .bool => |b| pk.abandoned = b,
        .string => |s| if (s.len > 0) {
            pk.abandoned = true;
            pk.replacement = s;
        },
        else => {},
    };
    return pk;
}

fn parseTimeOf(text: []const u8) ?i64 {
    return policy.parseTimeText(text);
}

fn ignoredByPattern(patterns: []const []const u8, name: []const u8) bool {
    for (patterns) |pat| if (globMatches(pat, name)) return true;
    return false;
}

/// Whether a row's shown upgrade is one the root's own constraint already
/// allows. Transitive packages have no such constraint, so they are not.
/// Can this machine run this release, as far as its platform requirements go?
///
/// `.unmodelled` counts as installable: it means no interpreter answered, so
/// the machine was never inspected, and dropping every candidate because
/// nothing could be checked would report "no newer release" to a project whose
/// dependencies are all upgradable. `.ignored` counts too — that is what
/// `--ignore-platform-req` is for.
fn installableHere(
    allocator: std.mem.Allocator,
    c: packagist.Candidate,
    plat: platform_mod.Platform,
    ignore: platform_mod.Ignore,
) bool {
    const req = c.field("require") orelse return true;
    if (req != .object) return true;
    var it = req.object.iterator();
    while (it.next()) |e| {
        const name = e.key_ptr.*;
        if (!isPlatformName(name)) continue;
        if (e.value_ptr.* != .string) continue;
        const dep = manifest.Dep{ .name = name, .constraint = e.value_ptr.*.string };
        switch (plat.checkWith(allocator, dep, ignore)) {
            .satisfied, .ignored, .unmodelled => {},
            else => return false,
        }
    }
    return true;
}

/// `--sort-by-age`: the root's OWN requirements first, then the rest, each
/// group ascending by the installed version's release date (undated first).
///
/// The grouping is not decoration. Composer splits this view into "Direct
/// dependencies required in composer.json" and "Transitive dependencies not
/// required in composer.json", age-sorts inside each, and prints them in that
/// order. ppkg marks transitivity per row instead of with headings, but the
/// SEQUENCE is a parity claim — and a flat age sort only agrees with Composer
/// when every package happens to be direct.
///
/// MEASURED 2026-12-24 on a ten-package tree: a flat sort put
/// `symfony/console` (direct, 1 month) seventh, where Composer prints it
/// third, at the end of the direct group.
const AgeSort = struct {
    root: manifest.Manifest,

    fn less(self: AgeSort, a: Verdict, b: Verdict) bool {
        const a_direct = declaredConstraintFor(self.root, a.pkg.name) != null;
        const b_direct = declaredConstraintFor(self.root, b.pkg.name) != null;
        if (a_direct != b_direct) return a_direct;

        const at = parseTimeOf(a.pkg.time);
        const bt = parseTimeOf(b.pkg.time);
        if (at == null and bt == null) return false;
        if (at == null) return true;
        if (bt == null) return false;
        return at.? < bt.?;
    }
};

fn constrainedOk(allocator: std.mem.Allocator, root: manifest.Manifest, v: Verdict) bool {
    const text = declaredConstraintFor(root, v.pkg.name) orelse return false;
    const parsed = constraint.parse(allocator, text) catch return false;
    const shown = v.shown orelse return false;
    return parsed.matches(shown.version);
}

/// Composer's `formatTimeUntilAvailable` (not short): `N days N hours`, falling
/// back to minutes, then to "less than a minute".
fn untilText(allocator: std.mem.Allocator, seconds: i64) ![]const u8 {
    const days = @divFloor(seconds, 86400);
    const hours = @divFloor(@mod(seconds, 86400), 3600);
    const minutes = @divFloor(@mod(seconds, 3600), 60);
    var out: std.ArrayList(u8) = .empty;
    if (days > 0) {
        try out.print(allocator, "{d} day{s}", .{ days, if (days > 1) "s" else "" });
    }
    if (hours > 0) {
        if (out.items.len > 0) try out.append(allocator, ' ');
        try out.print(allocator, "{d} hour{s}", .{ hours, if (hours > 1) "s" else "" });
    }
    if (out.items.len == 0 and minutes > 0) {
        try out.print(allocator, "{d} minute{s}", .{ minutes, if (minutes > 1) "s" else "" });
    }
    if (out.items.len == 0) return "less than a minute";
    return out.toOwnedSlice(allocator);
}

/// `outdated` as text: ppkg's layout, with the three-way classification kept.
fn printOutdatedText(
    allocator: std.mem.Allocator,
    env: *EnvMap,
    root: manifest.Manifest,
    rows: []const Verdict,
    unchecked: usize,
    show_age: bool,
    now: i64,
) void {
    prompt.intro("ppkg outdated");
    prompt.section("Newer releases");
    var upgradable: usize = 0;
    var blocked: usize = 0;
    var transitive: usize = 0;
    for (rows) |v| {
        const declared = declaredConstraintFor(root, v.pkg.name);
        const shown_text = if (v.shown) |s| s.pretty else "[none matched]";
        var note: []const u8 = "";
        if (declared == null) {
            note = "   (transitive — gated by its dependents)";
            transitive += 1;
        } else if (v.shown) |s| {
            const parsed = constraint.parse(allocator, declared.?) catch null;
            if (parsed != null and parsed.?.matches(s.version)) {
                upgradable += 1;
            } else {
                note = "   (outside the declared constraint)";
                blocked += 1;
            }
        }
        // `-A` adds the installed version's age, which is the figure the sort
        // is on — printing the order without the key it sorted by would leave
        // the operator to take it on trust.
        const age: []const u8 = if (show_age and v.pkg.time.len > 0)
            std.fmt.allocPrint(allocator, "   [{s}]", .{releaseAge(allocator, v.pkg.time, now) catch ""}) catch ""
        else
            "";
        if (v.withheld) |w| {
            const until = untilText(allocator, v.withheld_available_in) catch "";
            prompt.muted(std.fmt.allocPrint(allocator, "    {s}  {s} → {s}{s}{s}   (cooldown: {s} in {s})", .{ v.pkg.name, v.pkg.version, shown_text, note, age, w.pretty, until }) catch "");
        } else {
            prompt.muted(std.fmt.allocPrint(allocator, "    {s}  {s} → {s}{s}{s}", .{ v.pkg.name, v.pkg.version, shown_text, note, age }) catch "");
        }
    }
    prompt.blank();
    prompt.item("upgradable now", std.fmt.allocPrint(allocator, "{d}  (declared in {s})", .{ upgradable, rootfile.manifestName(env) }) catch "");
    if (blocked > 0) prompt.item("needs a wider constraint", std.fmt.allocPrint(allocator, "{d}", .{blocked}) catch "");
    if (transitive > 0) prompt.item("transitive", std.fmt.allocPrint(allocator, "{d}  (moved only by their dependents)", .{transitive}) catch "");
    if (unchecked > 0) prompt.item("not on packagist", std.fmt.allocPrint(allocator, "{d}", .{unchecked}) catch "");
    prompt.outro("comparison only — nothing was changed");
}

/// `outdated -f json`: Composer's `show --latest` view, key for key. The
/// release-age text is time-relative and is produced from the same thresholds
/// Composer uses; see the note in the report on what is not checked.
fn printOutdatedJson(
    allocator: std.mem.Allocator,
    root: manifest.Manifest,
    rows: []const Verdict,
    locked: bool,
    now: i64,
) !void {
    var items: std.ArrayList(std.json.Value) = .empty;
    for (rows) |v| {
        var o: std.json.ObjectMap = .empty;
        const p = v.pkg;
        try o.put(allocator, "name", .{ .string = p.name });
        try o.put(allocator, "direct-dependency", .{ .bool = isRootRequire(root, p.name) });
        try o.put(allocator, "homepage", nullOrString(p.homepage));
        try o.put(allocator, "source", nullOrString(viewSourceUrl(p)));
        try o.put(allocator, "version", .{ .string = p.version });
        if (p.time.len > 0) {
            try o.put(allocator, "release-age", .{ .string = try releaseAge(allocator, p.time, now) });
            try o.put(allocator, "release-date", .{ .string = p.time });
        } else {
            try o.put(allocator, "release-age", .{ .string = "" });
            try o.put(allocator, "release-date", .{ .string = "" });
        }
        if (v.shown) |s| {
            try o.put(allocator, "latest", .{ .string = s.pretty });
            try o.put(allocator, "latest-release-date", .{ .string = s.release_text });
            if (v.withheld != null and !v.has_installable) {
                try o.put(allocator, "latest-status", .{ .string = "cooldown" });
                try o.put(allocator, "cooldown-available-in", .{ .string = try untilText(allocator, v.withheld_available_in) });
            } else {
                try o.put(allocator, "latest-status", .{ .string = try statusOf(allocator, s, p) });
                if (v.withheld) |w| {
                    try o.put(allocator, "cooldown-latest", .{ .string = w.pretty });
                    try o.put(allocator, "cooldown-available-in", .{ .string = try untilText(allocator, v.withheld_available_in) });
                }
            }
        } else {
            try o.put(allocator, "latest", .{ .string = "[none matched]" });
            try o.put(allocator, "latest-status", .{ .string = "up-to-date" });
        }
        try o.put(allocator, "description", nullOrString(p.description));
        try o.put(allocator, "abandoned", abandonedValue(v.latest));
        try items.append(allocator, .{ .object = o });
    }
    var list: std.json.ObjectMap = .empty;
    const key: []const u8 = if (locked) "locked" else "installed";
    try list.put(allocator, key, .{ .array = .fromOwnedSlice(allocator, try items.toOwnedSlice(allocator)) });
    var out: std.ArrayList(u8) = .empty;
    try phpjson.encode(allocator, &out, .{ .object = list }, json_options);
    prompt.raw(out.items);
}

/// Composer's `getUpdateStatus`: up-to-date when the pretty versions match; a
/// semver-safe update when the installed line's caret accepts the release; else
/// an update that needs the constraint widened.
fn statusOf(allocator: std.mem.Allocator, latest: Pick, p: Installed) ![]const u8 {
    if (std.mem.eql(u8, latest.pretty, p.version)) return "up-to-date";
    const cur = constraint.parseVersion(p.version) orelse return "update-possible";
    if (cur.isBranch()) return "update-possible";
    const caret = try std.fmt.allocPrint(allocator, "^{d}.{d}.{d}.{d}", .{ cur.parts[0], cur.parts[1], cur.parts[2], cur.parts[3] });
    const c = constraint.parse(allocator, caret) catch return "update-possible";
    return if (c.matches(latest.version)) "semver-safe-update" else "update-possible";
}

fn abandonedValue(latest: ?Pick) std.json.Value {
    const l = latest orelse return .{ .bool = false };
    if (!l.abandoned) return .{ .bool = false };
    if (l.replacement.len > 0) return .{ .string = l.replacement };
    return .{ .bool = true };
}

/// Composer's `getRelativeTime`, with its `… ago` → `… old` rewrite and a
/// leading `from` when there is no `old`. Months and years are counted in
/// 30- and 365-day units here, where Composer uses calendar differences; the
/// two agree except near a boundary, and the report says so.
/// A year/month/day calendar date, as `std.time.epoch` decomposes a timestamp.
const Civil = struct {
    year: i32,
    month: u8,
    day: u8,
    /// Seconds since midnight, which decides whether a month has fully elapsed.
    secs_of_day: u32,
};

fn civilOf(ts: i64) Civil {
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(ts, 0)) };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    return .{
        .year = @intCast(yd.year),
        .month = md.month.numeric(),
        .day = md.day_index + 1,
        .secs_of_day = es.getDaySeconds().secs,
    };
}

/// PHP's `DateTime::diff` reduced to what `getRelativeTime` reads: whole years,
/// the months left over, and the total number of whole days.
///
/// This is CALENDAR arithmetic, not seconds divided by an average month, and
/// the difference is not cosmetic. MEASURED 2026-12-24: a release dated
/// 2026-09-23T22:02Z is "2 months old" to Composer and was "3 months old" to
/// ppkg — `floor(days / 30)` reaches 3 after 90 days, while the third calendar
/// month does not close until 2026-12-23T22:02Z. Every month boundary has such
/// a window, so the two agreed only by luck.
const CalendarDiff = struct { years: i64, months: i64, days: i64 };

fn calendarDiff(from: i64, to: i64) CalendarDiff {
    const a = civilOf(from);
    const b = civilOf(to);

    var years: i64 = @as(i64, b.year) - @as(i64, a.year);
    var months: i64 = @as(i64, b.month) - @as(i64, a.month);
    var day_delta: i64 = @as(i64, b.day) - @as(i64, a.day);

    // A month that is a day short of closing has not closed; the same for a
    // day that is an hour short. PHP borrows in exactly this order.
    if (b.secs_of_day < a.secs_of_day) day_delta -= 1;
    if (day_delta < 0) months -= 1;
    if (months < 0) {
        years -= 1;
        months += 12;
    }
    return .{
        .years = years,
        .months = months,
        .days = @divFloor(if (to > from) to - from else 0, 86400),
    };
}

fn releaseAge(allocator: std.mem.Allocator, text: []const u8, now: i64) ![]const u8 {
    const at = policy.parseTimeText(text) orelse return "";
    const rel = try relativeTime(allocator, at, now);
    if (std.mem.indexOf(u8, rel, " ago") != null) {
        return std.mem.replaceOwned(u8, allocator, rel, " ago", " old");
    }
    return std.fmt.allocPrint(allocator, "from {s}", .{rel});
}

/// Composer's `getRelativeTime` verbatim — "today", "this week", "last week",
/// "N weeks ago", "N months ago", "N years ago".
///
/// The `… ago` → `… old` rewrite above belongs to the `-A` column, not to this
/// function: `show <package>`'s `released` and `latest` lines print the phrase
/// as Composer's own method returns it.
fn relativeTime(allocator: std.mem.Allocator, at: i64, now: i64) ![]const u8 {
    const diff = calendarDiff(at, now);
    const days = diff.days;

    // Composer's ladder, in its order. `today` is a same-DATE test, not
    // `days == 0`: a release at 23:50 is "today" at 00:10 the next morning to
    // `days == 0` and was never today at all.
    const same_date = blk: {
        const a = civilOf(at);
        const b = civilOf(now);
        break :blk a.year == b.year and a.month == b.month and a.day == b.day;
    };
    const rel: []const u8 = if (same_date)
        "today"
    else if (days < 7)
        "this week"
    else if (days < 14)
        "last week"
    else if (diff.years == 0 and diff.months < 1 and days < 31)
        try std.fmt.allocPrint(allocator, "{d} weeks ago", .{@divFloor(days, 7)})
    else if (diff.years < 1)
        try std.fmt.allocPrint(allocator, "{d} month{s} ago", .{ diff.months, if (diff.months > 1) "s" else "" })
    else
        try std.fmt.allocPrint(allocator, "{d} year{s} ago", .{ diff.years, if (diff.years > 1) "s" else "" });
    return rel;
}

/// The root project's own constraint on a package, if it declares one.
fn declaredConstraintFor(root: manifest.Manifest, name: []const u8) ?[]const u8 {
    for (root.require) |d| if (std.mem.eql(u8, d.name, name)) return d.constraint;
    for (root.require_dev) |d| if (std.mem.eql(u8, d.name, name)) return d.constraint;
    return null;
}

// ── validate ──────────────────────────────────────────────────────────────────

// ── suggests / fund / home / prohibits ───────────────────────────────────────

/// `hkm ppkg suggests` — the optional companions the installed set names.
///
/// Reported by the package that suggests them, and only for what is NOT already
/// installed: a suggestion already satisfied is noise, and a list where most
/// lines are noise is a list nobody reads.
/// `suggests` — which optional companions are not installed.
///
/// Composer's own shape, from `SuggestsCommand` and `SuggestedPackagesReporter`
/// rather than from its docs:
///
///   * the sources are every installed package PLUS the root package itself —
///     a project's own `suggest` block is part of the answer, and leaving it
///     out was this command's most visible defect;
///   * a suggestion whose target is already satisfied is dropped, and
///     "satisfied" includes `provide`/`replace` aliases AND the platform, so a
///     suggested `ext-intl` disappears on a machine that has intl loaded;
///   * without `--all` the sources are narrowed to the root's own
///     `require` + `require-dev` plus the root, and the count of what that hid
///     is reported, because a silent narrowing reads as "nothing to suggest".
pub const SuggestsOptions = struct {
    /// `--all` — include transitive dependencies as sources.
    all: bool = false,
    /// `--by-package` — group by suggester. The default, and additive: naming
    /// both it and `--by-suggestion` prints both sections, as Composer does.
    by_package: bool = false,
    /// `--by-suggestion` — group by suggested package.
    by_suggestion: bool = false,
    /// `--list` — target names only. Wins over both groupings, and suppresses
    /// the transitive-dependency count, matching Composer's early return.
    list: bool = false,
    /// `--no-dev` — drop dev packages from the sources.
    no_dev: bool = false,
    /// Positional package names. Any name given also lifts the non-`--all`
    /// narrowing, exactly as Composer does.
    filter: []const []const u8 = &.{},
    /// The interpreter to ask about the platform. Empty skips the probe, in
    /// which case a suggested `ext-*` cannot be judged and is kept rather than
    /// dropped — keeping it overstates the work, dropping it would hide a real
    /// requirement on a machine nobody asked.
    php_bin: []const u8 = "",
};

/// One `(source, target, reason)` row, which is what Composer groups.
const SuggestRow = struct {
    source: []const u8,
    target: []const u8,
    reason: []const u8,
};

fn rowOrder(_: void, a: SuggestRow, b: SuggestRow) bool {
    return switch (std.mem.order(u8, a.source, b.source)) {
        .lt => true,
        .gt => false,
        .eq => std.mem.order(u8, a.target, b.target) == .lt,
    };
}

fn rowOrderByTarget(_: void, a: SuggestRow, b: SuggestRow) bool {
    return switch (std.mem.order(u8, a.target, b.target)) {
        .lt => true,
        .gt => false,
        .eq => std.mem.order(u8, a.source, b.source) == .lt,
    };
}

/// Every name a package answers to — its own, plus `provide` and `replace`.
/// Composer's `getNames()`, which is why `symfony/polyfill-ctype` satisfies a
/// suggested `ext-ctype`.
fn answersToAny(packages: []const Installed, name: []const u8) bool {
    for (packages) |p| {
        if (std.ascii.eqlIgnoreCase(p.name, name)) return true;
        for (p.provides) |d| if (std.ascii.eqlIgnoreCase(d.name, name)) return true;
        for (p.replaces) |d| if (std.ascii.eqlIgnoreCase(d.name, name)) return true;
    }
    return false;
}

pub fn suggests(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    opts: SuggestsOptions,
) !u8 {
    const all_packages = try load(allocator, io, env, root_dir);
    const root = (try manifest.readRoot(allocator, io, env, root_dir)) orelse manifest.Manifest{};

    // The installed set `--no-dev` describes. Composer swaps the whole repo,
    // so a dev package stops being a SOURCE and stops counting as INSTALLED.
    var pkgs: std.ArrayList(Installed) = .empty;
    for (all_packages) |p| {
        if (opts.no_dev and p.dev) continue;
        try pkgs.append(allocator, p);
    }
    const packages = pkgs.items;

    // The root's own suggest block, read from the manifest rather than from
    // installed.json — the root is never a member of its own tree.
    const root_suggests = try rootSuggests(allocator, io, env, root_dir);
    const root_label = if (root.name.len > 0) root.name else "__root__";

    // The platform, so a satisfied `ext-*` drops out. Probed once.
    const plat: platform_mod.Platform = if (opts.php_bin.len == 0)
        platform_mod.Platform.empty
    else
        platform_mod.detect(allocator, io, env, opts.php_bin, root.config_platform) catch
            platform_mod.Platform.empty;

    // Validate any positional name before reporting, as Composer does: an
    // unknown one is an error with exit 1, not an empty report.
    for (opts.filter) |want| {
        if (std.ascii.eqlIgnoreCase(want, root_label)) continue;
        var found = false;
        for (all_packages) |p| {
            if (std.ascii.eqlIgnoreCase(p.name, want)) {
                found = true;
                // Present, but hidden by --no-dev: Composer says so by name.
                if (opts.no_dev and p.dev) {
                    prompt.err(try std.fmt.allocPrint(
                        allocator,
                        "Package \"{s}\" is excluded by --no-dev.",
                        .{want},
                    ));
                    return 1;
                }
                break;
            }
        }
        if (!found) {
            prompt.err(try std.fmt.allocPrint(allocator, "Package \"{s}\" is not installed.", .{want}));
            return 1;
        }
    }

    // `onlyDependentsOf`: the root's direct requires plus the root itself.
    // Applied unless --all, and lifted entirely by a positional filter.
    const narrowed = !opts.all and opts.filter.len == 0;

    var rows: std.ArrayList(SuggestRow) = .empty;
    var all_rows: std.ArrayList(SuggestRow) = .empty;
    for (packages) |p| {
        for (p.suggests) |s| {
            if (suggestionSatisfied(packages, plat, s.key)) continue;
            const row: SuggestRow = .{ .source = p.name, .target = s.key, .reason = s.value };
            try all_rows.append(allocator, row);
            if (opts.filter.len > 0) {
                if (!containsFold(opts.filter, p.name)) continue;
            } else if (narrowed and !isDirectOfRoot(root, p.name)) continue;
            try rows.append(allocator, row);
        }
    }
    for (root_suggests) |s| {
        if (suggestionSatisfied(packages, plat, s.key)) continue;
        const row: SuggestRow = .{ .source = root_label, .target = s.key, .reason = s.value };
        try all_rows.append(allocator, row);
        if (opts.filter.len > 0) {
            if (!containsFold(opts.filter, root_label)) continue;
        }
        try rows.append(allocator, row);
    }

    if (opts.list) {
        std.mem.sort(SuggestRow, rows.items, {}, rowOrderByTarget);
        var last: []const u8 = "";
        for (rows.items) |r| {
            if (last.len > 0 and std.mem.eql(u8, last, r.target)) continue;
            prompt.raw(r.target);
            last = r.target;
        }
        return 0;
    }

    prompt.intro("ppkg suggests");

    if (rows.items.len == 0) {
        prompt.blank();
        prompt.ok("Every suggested package is already installed.");
        return 0;
    }

    // `--by-package` is the default; naming both prints both.
    const want_by_suggestion = opts.by_suggestion;
    const want_by_package = opts.by_package or !opts.by_suggestion;

    if (want_by_package) {
        std.mem.sort(SuggestRow, rows.items, {}, rowOrder);
        var last: []const u8 = "";
        for (rows.items) |r| {
            if (!std.mem.eql(u8, last, r.source)) {
                prompt.section(try std.fmt.allocPrint(allocator, "{s} suggests", .{r.source}));
                last = r.source;
            }
            prompt.item(r.target, r.reason);
        }
    }

    if (want_by_suggestion) {
        if (want_by_package) prompt.blank();
        std.mem.sort(SuggestRow, rows.items, {}, rowOrderByTarget);
        var last: []const u8 = "";
        for (rows.items) |r| {
            if (!std.mem.eql(u8, last, r.target)) {
                prompt.section(try std.fmt.allocPrint(allocator, "{s} is suggested by", .{r.target}));
                last = r.target;
            }
            prompt.item(r.source, r.reason);
        }
    }

    prompt.blank();
    // What the narrowing hid. Composer prints this and so must ppkg: without
    // it, `suggests` and `suggests --all` differ with nothing to say why.
    if (narrowed and all_rows.items.len > rows.items.len) {
        prompt.note(try std.fmt.allocPrint(
            allocator,
            "{d} additional suggestion(s) by transitive dependencies can be shown with --all",
            .{all_rows.items.len - rows.items.len},
        ));
    }
    prompt.outro(try std.fmt.allocPrint(allocator, "{d} suggestion(s) not installed", .{rows.items.len}));
    return 0;
}

/// Is this suggested name already answered — by a package, an alias, or the
/// platform? An unprobed platform cannot answer, so `ext-*` stays listed.
fn suggestionSatisfied(packages: []const Installed, plat: platform_mod.Platform, name: []const u8) bool {
    if (answersToAny(packages, name)) return true;
    if (isPlatformName(name)) {
        if (!plat.probed) return false;
        return plat.versionOf(name) != null;
    }
    return false;
}

fn containsFold(list: []const []const u8, name: []const u8) bool {
    for (list) |x| if (std.ascii.eqlIgnoreCase(x, name)) return true;
    return false;
}

/// Is this package one the ROOT asked for by name — `require` or `require-dev`?
fn isDirectOfRoot(root: manifest.Manifest, name: []const u8) bool {
    for (root.require) |d| if (std.ascii.eqlIgnoreCase(d.name, name)) return true;
    for (root.require_dev) |d| if (std.ascii.eqlIgnoreCase(d.name, name)) return true;
    return std.ascii.eqlIgnoreCase(root.name, name);
}

/// The root manifest's `suggest` block. Read raw: `manifest.Manifest` does not
/// model `suggest`, and widening it would touch every reader of that type.
fn rootSuggests(allocator: std.mem.Allocator, io: Io, env: *EnvMap, root_dir: []const u8) ![]const Suggestion {
    const path = try rootfile.manifestPath(allocator, env, root_dir);
    const source = Dir.cwd().readFileAlloc(io, path, allocator, .limited(16 * 1024 * 1024)) catch return &.{};
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, source, .{}) catch return &.{};
    if (parsed != .object) return &.{};
    return pairs(allocator, parsed.object, "suggest");
}

/// `hkm ppkg fund` — who to pay, for the packages that say.
pub fn fund(allocator: std.mem.Allocator, io: Io, env: *EnvMap, root_dir: []const u8, as_json: bool) !u8 {
    const packages = try load(allocator, io, env, root_dir);

    if (as_json) return fundJson(allocator, packages);

    var shown: usize = 0;
    for (packages) |p| {
        if (p.funding.len == 0) continue;
        prompt.section(p.name);
        // The same sponsors rewrite the json path applies: Composer does it in
        // `insertFundingData`, before either format is chosen, so printing the
        // raw url here would have made the two formats disagree with each other.
        for (p.funding) |f| prompt.item(f.key, try sponsorsUrl(allocator, f.key, f.value));
        shown += 1;
    }

    prompt.blank();
    if (shown == 0) {
        prompt.note("None of the installed packages declare funding information.");
        return 0;
    }
    prompt.outro(try std.fmt.allocPrint(allocator, "{d} of {d} package(s) ask for support", .{ shown, packages.len }));
    return 0;
}

/// `browse` / `home`: what Composer's `HomeCommand` opens.
pub const HomeOptions = struct {
    /// `-H` — the homepage rather than the repository.
    homepage: bool = false,
    /// `-s` — print the url instead of opening it. The flag to reach for over
    /// ssh, where an opened url opens on the wrong machine, and in a script
    /// that captures the url: `url=$(ppkg browse -s psr/log)`.
    show: bool = false,
};

/// `ppkg browse [-H] [-s] [<package>…]`.
///
/// Composer OPENS a browser unless `-s` is given, so this does too: the
/// command's one sentence of description is "Opens the package's repository
/// URL or homepage in your browser", and a version of it that only ever
/// printed would be a different command wearing the same name.
///
/// Each named package is handled independently and the exit code is 1 if ANY
/// of them failed, which is Composer's `$return` accumulating across the loop
/// rather than returning on the first failure.
pub fn home(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    targets: []const []const u8,
    opts: HomeOptions,
) !u8 {
    const packages = load(allocator, io, env, root_dir) catch &[_]Installed{};
    const root = (try manifest.readRoot(allocator, io, env, root_dir)) orelse manifest.Manifest{};

    // No package named: Composer falls back to the ROOT package, and says so.
    var names = targets;
    if (names.len == 0) {
        // stderr, like every other line this command prints. Composer uses
        // `writeError` for all of them so that stdout carries the URL and
        // nothing else — `url=$(composer browse -s psr/log)` is the usage that
        // depends on it, and a note on stdout silently breaks it.
        prompt.warn("No package specified, opening homepage for the root package");
        if (root.name.len == 0) {
            prompt.warn(try std.fmt.allocPrint(
                allocator,
                "{s} for the root package",
                .{if (opts.homepage) "Invalid or missing homepage" else "Invalid or missing repository URL"},
            ));
            return 1;
        }
        names = try allocator.dupe([]const u8, &.{root.name});
    }

    var code: u8 = 0;
    for (names) |target| {
        var found = false;
        var opened = false;
        for (packages) |p| {
            if (!std.ascii.eqlIgnoreCase(p.name, target)) continue;
            found = true;
            if (try openOne(allocator, io, env, p, opts)) {
                opened = true;
                break;
            }
        }
        // The ROOT package is one of the repositories Composer searches, so
        // `browse <this project>` answers from the manifest rather than from a
        // tree that never contains the project itself.
        if (!found and std.ascii.eqlIgnoreCase(root.name, target)) {
            found = true;
            opened = try openOne(allocator, io, env, .{
                .name = root.name,
                .version = root.version,
                .description = "",
                .licenses = &.{},
                .requires = root.require,
                .homepage = root.homepage,
                .support_source = root.support_source,
                .dev = false,
            }, opts);
        }
        // Not installed and not the root: Composer still answers, because
        // `initializeRepos()` includes every configured repository — `composer
        // browse symfony/console` works before the package is installed, which
        // is most of what the command is for. Asked LAST so an installed
        // package costs no request.
        if (!found) {
            if (remoteUrlOf(allocator, io, env, root_dir, root, target)) |remote| {
                found = true;
                opened = try openOne(allocator, io, env, remote, opts);
            } else |_| {}
        }
        if (!found) {
            code = 1;
            prompt.warn(try std.fmt.allocPrint(allocator, "Package {s} not found", .{target}));
        }
        if (!opened) {
            // Composer prints this SECOND warning even for a package it never
            // found, because `$handled` is false in both cases. Reproduced:
            // scripts that grep for one line or the other then behave the same.
            code = 1;
            prompt.warn(try std.fmt.allocPrint(
                allocator,
                "{s} for {s}",
                .{ if (opts.homepage) "Invalid or missing homepage" else "Invalid or missing repository URL", target },
            ));
        }
    }
    return code;
}

/// True when this package yielded a usable url. `support.source` first, then
/// the clone url, and the homepage only as a fallback or when `-H` asked for
/// it — Composer's `$support['source'] ?? getSourceUrl()`, then
/// `if (!$url || $showHomepage) $url = getHomepage()`.
fn openOne(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    p: Installed,
    opts: HomeOptions,
) !bool {
    const url = browseUrl(p, opts);

    // `filter_var(FILTER_VALIDATE_URL)` plus `{^https?://}i`. The scheme test
    // is the one that matters: a `git@github.com:…` source url passes nothing
    // to a browser, and `file://` would hand a local path to one.
    if (!isBrowsableUrl(url)) return false;

    if (opts.show) {
        prompt.raw(url);
        return true;
    }
    return openInBrowser(allocator, io, env, url);
}

/// The newest published version of `name`, reduced to the two urls `browse`
/// reads. Errors when no declared repository serves it, which the caller turns
/// into Composer's "not found".
fn remoteUrlOf(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    root: manifest.Manifest,
    name: []const u8,
) !Installed {
    const cache_dir = try fetch.cacheRoot(allocator, env, root_dir);
    const candidates = try resolve_mod.declaredVersionsOf(allocator, io, root, cache_dir, name, .{});
    if (candidates.len == 0) return error.NotInRepository;

    // Newest first, and the newest is what Composer's `findPackages` hands to
    // `handlePackage` first too.
    const newest = candidates[0];
    var out: Installed = .{
        .name = newest.name,
        .version = newest.version,
        .description = "",
        .licenses = &.{},
        .requires = &.{},
        .dev = false,
    };
    if (newest.raw == .object) {
        out.homepage = supportOrField(newest.raw.object, "homepage");
        out.support_source = supportSource(newest.raw.object);
        out.source_url = sourceUrl(newest.raw.object);
    }
    return out;
}

fn supportOrField(obj: std.json.ObjectMap, key: []const u8) []const u8 {
    return strField(obj, key) orelse "";
}

/// Which of a package's three urls `browse` is about, before it is validated.
/// Composer's two lines: `$support['source'] ?? $package->getSourceUrl()`, then
/// `if (!$url || $showHomepage) { $url = $package->getHomepage(); }`.
fn browseUrl(p: Installed, opts: HomeOptions) []const u8 {
    const url: []const u8 = if (p.support_source.len > 0) p.support_source else p.source_url;
    if (url.len == 0 or opts.homepage) return p.homepage;
    return url;
}

fn isBrowsableUrl(url: []const u8) bool {
    if (!std.ascii.startsWithIgnoreCase(url, "http://") and
        !std.ascii.startsWithIgnoreCase(url, "https://")) return false;
    // A scheme and nothing else is not a url.
    const rest = url[if (std.ascii.startsWithIgnoreCase(url, "https://")) 8 else 7..];
    if (rest.len == 0) return false;
    for (url) |c| if (c <= ' ') return false;
    return true;
}

/// Composer's `openBrowser()`: `start` on Windows, else `xdg-open` or `open`,
/// whichever the machine has. When it has neither, Composer does not fail — it
/// prints the url and tells you to open it, which is still an answer.
fn openInBrowser(allocator: std.mem.Allocator, io: Io, env: *EnvMap, url: []const u8) !bool {
    const openers: []const []const u8 = if (@import("builtin").os.tag == .windows)
        &.{"start"}
    else
        &.{ "xdg-open", "open" };

    for (openers) |cmd| {
        const argv: []const []const u8 = if (std.mem.eql(u8, cmd, "start"))
            &.{ "cmd", "/c", "start", "", url }
        else
            &.{ cmd, url };
        // `.ignore` on both streams: `xdg-open` chatters on stderr about the
        // desktop session, and that noise is not an answer to `browse`.
        var child = std.process.spawn(io, .{
            .argv = argv,
            .environ_map = env,
            .stdout = .ignore,
            .stderr = .ignore,
        }) catch continue;
        const term = child.wait(io) catch continue;
        if (term == .exited and term.exited == 0) return true;
    }
    // stderr too: this is Composer's `writeError`, and the url it names is a
    // fallback message rather than the answer a script would capture.
    prompt.warn(try std.fmt.allocPrint(
        allocator,
        "No suitable browser opening command found, open yourself: {s}",
        .{url},
    ));
    return true;
}

/// `hkm ppkg prohibits <pkg> <version>` — what stands in the way.
///
/// The inverse of `why`: it names each installed package whose `require` or
/// `conflict` would be violated by that version. Composer calls the same
/// command `why-not`, and the question it answers — "I asked for 3.0 and got
/// 2.4, what is holding it back" — has no other way to be answered from a
/// tree that is already installed.
pub fn prohibits(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    target: []const u8,
    version: []const u8,
    opts: DependencyOptions,
) !u8 {
    const packages = try packagesFor(allocator, io, env, root_dir, opts.scope);
    const root = (try manifest.readRoot(allocator, io, env, root_dir)) orelse manifest.Manifest{};
    const plat = platformFor(allocator, io, env, root, opts);
    const parties = try partiesOf(allocator, packages, root, plat);

    const needle_pkg = anyoneAnswersTo(parties, target) orelse {
        prompt.err(try std.fmt.allocPrint(allocator, "Could not find package \"{s}\" in your project", .{target}));
        return 1;
    };

    // `'*' !== $textConstraint` — Composer builds NO constraint for `*`, and
    // the difference is not cosmetic: every comparison in the walk is written
    // `$constraint === null || $link->getConstraint()->matches($constraint) === !$invert`,
    // so a null constraint reports every edge, where a match-all constraint
    // inverted reports none.
    const want: ?constraint.Constraint = if (std.mem.eql(u8, version, "*"))
        null
    else
        constraint.parse(allocator, version) catch null;

    const needle_is_platform = isPlatformName(target);
    if (try dependencyPreamble(allocator, plat, parties, target, version, want, true)) |code| return code;

    const needles = try needlesOf(allocator, parties, target, true);
    const results = try deptree.dependents(
        allocator,
        parties,
        needles,
        want,
        true,
        opts.recurses(),
        &.{target},
    );

    if (results.len == 0) {
        // `$extra` is empty unless a constraint was parsed, and `*` parses to
        // none: Composer passes `null` for it, which is why `why` never shows
        // the suffix and `prohibits <pkg> "*"` does not either.
        prompt.warn(try std.fmt.allocPrint(
            allocator,
            "There is no installed package depending on \"{s}\"{s}{s}",
            .{
                target,
                if (want == null) "" else " in versions not matching ",
                if (want == null) "" else version,
            },
        ));
        // `$return = $inverted ? 0 : 1`, then flipped on an empty result: for
        // the inverted command, nothing in the way is the GOOD answer.
        return 0;
    }

    if (opts.tree) {
        prompt.raw(try treeHeading(allocator, needle_pkg));
        try deptree.printTree(allocator, results, "");
    } else {
        try deptree.printTable(allocator, results);
    }

    // Composer's closing hint, on stderr, naming the command that would change
    // the answer: `require` when the root asks for this package itself,
    // `require --dev` when it is a dev requirement, `update` otherwise.
    //
    // `&& !PlatformRepository::isPlatformPackage($needle)` — there is no
    // `require "php:5.0"` that would get you PHP 5, so the hint is withheld
    // for a platform needle rather than pointing at a command that cannot work.
    if (needle_is_platform) return 1;
    var verb: []const u8 = "update";
    for (root.require) |d| if (std.ascii.eqlIgnoreCase(d.name, target)) {
        verb = "require";
    };
    for (root.require_dev) |d| if (std.ascii.eqlIgnoreCase(d.name, target)) {
        verb = "require --dev";
    };
    prompt.warn(try std.fmt.allocPrint(
        allocator,
        "Not finding what you were looking for? Try calling `ppkg {s} \"{s}:{s}\" --dry-run` to get another view on the problem.",
        .{ verb, target, version },
    ));
    return 1;
}

fn isInstalled(packages: []const Installed, name: []const u8) bool {
    for (packages) |p| {
        if (std.ascii.eqlIgnoreCase(p.name, name)) return true;
        for (p.provides) |v| if (std.ascii.eqlIgnoreCase(v.name, name)) return true;
        for (p.replaces) |v| if (std.ascii.eqlIgnoreCase(v.name, name)) return true;
    }
    return false;
}

/// The flags `validate` acts on, named as Composer names them.
pub const ValidateOptions = struct {
    /// `--check-lock`: a stale or incomplete lock is an error, whatever `config.lock` says.
    check_lock: bool = false,
    /// `--no-check-lock`: a stale or incomplete lock is reported, not failed.
    no_check_lock: bool = false,
    /// `--strict`: warnings fail the command as well as errors.
    strict: bool = false,
    /// `--no-check-publish`: the publish errors are neither printed nor
    /// counted. Composer drops them silently, which is why they vanish from the
    /// output rather than moving to the warnings.
    no_check_publish: bool = false,
    /// `--no-check-all`: passes 0 for the `ValidatingArrayLoader` flags, which
    /// drops the unbound- and exact-constraint warnings. The loader's ERRORS
    /// are not gated on it.
    no_check_all: bool = false,
    /// `--no-check-version`: drops the "version field is present" warning
    /// (`ConfigValidator::CHECK_VERSION`), and nothing else.
    no_check_version: bool = false,
    /// Composer's `[<file>]` argument: the manifest to check, in place of the
    /// project's. The project root is that file's directory, as
    /// `Factory::create` takes it.
    file: ?[]const u8 = null,
    /// `--with-dependencies` / `-A`: validate every INSTALLED package's own
    /// manifest after the root's, and take the worst exit code of the lot
    /// (ValidateCommand.php:97-113, `$exitCode = max($depCode, $exitCode)`).
    with_dependencies: bool = false,
};

/// Check the root manifest and, when there is one, the lock against it.
///
/// The manifest checks are `manifestcheck.check` — Composer's own, sentence for
/// sentence, in its three buckets. What is left here is the part that needs the
/// project around it: the lock, `--with-dependencies`, and the rendering.
///
/// Exit codes are `ValidateCommand`'s: 3 when the file is missing or
/// unreadable, 1 when Composer would THROW instead of reporting, 2 when there
/// are errors, 1 when `--strict` and there are warnings, 0 otherwise. A lock
/// that does not match the manifest is an ERROR by default, because
/// `config.lock` defaults to true — so a stale lock fails `validate` before it
/// fails `install`.
pub fn validate(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    opts: ValidateOptions,
) !u8 {
    prompt.intro("ppkg validate");
    const mname = rootfile.manifestName(env);

    // Composer prints the file as the argument or `$COMPOSER` spells it, and
    // two of its sentences carry that spelling, so it is kept verbatim.
    const label: []const u8 = opts.file orelse blk: {
        const raw = env.get("COMPOSER") orelse break :blk "./composer.json";
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        break :blk if (trimmed.len == 0) "./composer.json" else trimmed;
    };

    const json_path = if (opts.file) |f|
        try util.absPath(allocator, env, f)
    else
        try rootfile.manifestPath(allocator, env, root_dir);

    const source = Dir.cwd().readFileAlloc(io, json_path, allocator, .limited(8 * 1024 * 1024)) catch {
        prompt.err(try std.fmt.allocPrint(allocator, "{s} not found.", .{label}));
        return 3;
    };

    var notes: std.ArrayList([]const u8) = .empty;

    const now_seconds: i64 = @intCast(@divFloor(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_s));

    const outcome = try manifestcheck.check(allocator, source, label, .{
        .check_version = !opts.no_check_version,
        .check_all = !opts.no_check_all,
        .now_seconds = now_seconds,
    });
    const r = switch (outcome) {
        // Composer reaches no report at all: `Factory`, `RootPackageLoader` or
        // `ArrayLoader` throws, the lists it had already built are discarded,
        // and the command ends at 1.
        .refused => |refusal| {
            for (refusal) |line| prompt.err(line);
            return 1;
        },
        .report => |rep| rep,
    };

    const m = manifest.parse(allocator, source) catch {
        prompt.err(try std.fmt.allocPrint(allocator, "{s} is not valid JSON.", .{label}));
        return 1;
    };

    // The lock. Whether it is checked, and so whether its problems are errors
    // or warnings, is Composer's rule: `--check-lock` forces it, `--no-check-lock`
    // stops it, and otherwise `config.lock` decides (default true).
    try pathNotes(allocator, io, root_dir, m, &notes);

    const config_lock = configLockSetting(allocator, source);
    const check_lock = opts.check_lock or (!opts.no_check_lock and config_lock);

    const lock_path = if (opts.file) |f|
        try rootfile.lockNameFor(allocator, try util.absPath(allocator, env, f))
    else
        try rootfile.lockPath(allocator, env, root_dir);
    var lock_problems: std.ArrayList([]const u8) = .empty;
    const lock_name = try rootfile.lockName(allocator, env);
    if (Dir.cwd().readFileAlloc(io, lock_path, allocator, .limited(64 * 1024 * 1024))) |lock_src| {
        if (isLockedSource(allocator, lock_src)) {
            const lock = lockfile.parse(allocator, lock_src) catch {
                prompt.err(try std.fmt.allocPrint(allocator, "{s} could not be parsed.", .{lock_name}));
                return 1;
            };
            // Composer's `Locker::getLockedRepository(true)` throws when the lock has
            // no `packages-dev` key, and `validate` always asks for the dev set. That
            // is an exception (exit 1), not a list of missing requirements.
            if (!jsonHasKey(allocator, lock_src, "packages-dev")) {
                prompt.err(try std.fmt.allocPrint(
                    allocator,
                    "The lock file does not contain require-dev information, run `ppkg install --no-dev` or delete {s} and run `ppkg update` to generate a new lock file.",
                    .{lock_name},
                ));
                return 1;
            }
            const computed = contenthash.of(allocator, source) catch {
                prompt.err(try std.fmt.allocPrint(allocator, "{s} could not be parsed.", .{mname}));
                return 1;
            };
            // Composer's `Locker::isFresh`: an empty recorded hash is never fresh.
            if (lock.content_hash.len == 0 or !std.mem.eql(u8, lock.content_hash, computed)) {
                try lock_problems.append(allocator, try std.fmt.allocPrint(
                    allocator,
                    "- The lock file is not up to date with the latest changes in {s}, it is recommended that you run `ppkg update` or `ppkg update <package name>`.",
                    .{mname},
                ));
            }
            try missingRequirements(allocator, m, lock, true, &lock_problems);
        }
    } else |_| {
        // No lock. Said as a NOTE and not a warning: Composer says nothing here,
        // and a warning would fail `validate --strict` on a project that
        // Composer passes — which is exactly the divergence this closes.
        try notes.append(allocator, try std.fmt.allocPrint(
            allocator,
            "no {s} — installs will not be reproducible",
            .{lock_name},
        ));
    }

    // Last of the notes, so that what ppkg found comes before what it did not
    // look for.
    try notes.append(allocator, manifestcheck.unchecked_note);

    const errors = try outputResult(
        allocator,
        label,
        r,
        notes.items,
        !opts.no_check_publish,
        check_lock,
        lock_problems.items,
        lock_name,
        true,
    );

    var code: u8 = 0;
    if (errors > 0) {
        code = 2;
    } else if (opts.strict and r.warnings.len > 0) {
        // Composer counts ONLY the validator's warnings for `--strict`; lock
        // warnings are deliberately left out of the count so that
        // `--strict --no-check-lock` cannot fail on them.
        code = 1;
    }

    if (opts.with_dependencies) {
        code = @max(code, try validateDependencies(allocator, io, env, root_dir, opts));
    }
    return code;
}

/// `ValidateCommand::outputResult`. Returns the error count that decides exit 2
/// — publish and lock errors folded in on exactly Composer's conditions.
fn outputResult(
    allocator: std.mem.Allocator,
    name: []const u8,
    r: manifestcheck.Report,
    extra_notes: []const []const u8,
    check_publish: bool,
    check_lock: bool,
    lock_problems: []const []const u8,
    lock_name: []const u8,
    print_schema_url: bool,
) !usize {
    var print_url = false;
    if (r.errors.len > 0) {
        prompt.err(try std.fmt.allocPrint(allocator, "{s} is invalid, the following errors/warnings were found:", .{name}));
    } else if (r.publish_errors.len > 0 and check_publish) {
        prompt.warn(try std.fmt.allocPrint(allocator, "{s} is valid for simple usage with ppkg but has", .{name}));
        prompt.warn("strict errors that make it unable to be published as a package");
        print_url = print_schema_url;
    } else if (r.warnings.len > 0) {
        prompt.warn(try std.fmt.allocPrint(allocator, "{s} is valid, but with a few warnings", .{name}));
        print_url = print_schema_url;
    } else if (lock_problems.len > 0) {
        prompt.warn(try std.fmt.allocPrint(
            allocator,
            "{s} is valid but your {s} has some {s}",
            .{ name, lock_name, if (check_lock) "errors" else "warnings" },
        ));
    } else {
        prompt.ok(try std.fmt.allocPrint(allocator, "{s} is valid", .{name}));
    }

    if (print_url) prompt.warn("See https://getcomposer.org/doc/04-schema.md for details on the schema");

    if (r.errors.len > 0) {
        prompt.err("# General errors");
        for (r.errors) |line| prompt.err(try std.fmt.allocPrint(allocator, "- {s}", .{line}));
    }
    if (r.warnings.len > 0) {
        prompt.warn("# General warnings");
        for (r.warnings) |line| prompt.warn(try std.fmt.allocPrint(allocator, "- {s}", .{line}));
    }

    var errors = r.errors.len;
    if (r.publish_errors.len > 0 and check_publish) {
        prompt.err("# Publish errors");
        for (r.publish_errors) |line| prompt.err(try std.fmt.allocPrint(allocator, "- {s}", .{line}));
        errors += r.publish_errors.len;
    }
    if (lock_problems.len > 0) {
        if (check_lock) {
            prompt.err("# Lock file errors");
            for (lock_problems) |line| prompt.err(line);
            errors += lock_problems.len;
        } else {
            prompt.warn("# Lock file warnings");
            for (lock_problems) |line| prompt.warn(line);
        }
    }

    // ppkg's own findings, last and never counted. Stated on every run, not
    // only when a flag asks: the checks ppkg does not run are the ones that
    // could move Composer's exit code, and a silent pass here would read as
    // "Composer also passes".
    for (extra_notes) |line| prompt.note(line);
    for (r.notes) |line| prompt.note(line);

    return errors;
}

/// `validate --with-dependencies` — the same manifest checks over every
/// INSTALLED package, named by the package.
///
/// Composer walks `getLocalRepository()->getPackages()` (so installed.json,
/// dev included), skips a package with no install path or no composer.json
/// there, runs the SAME validator, prints the result under the package's
/// pretty name, and takes `max()` of the codes. The lock is not re-checked per
/// dependency and the schema URL is not reprinted — both are root-only.
fn validateDependencies(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    opts: ValidateOptions,
) !u8 {
    const packages = packagesFor(allocator, io, env, root_dir, .{}) catch {
        // Nothing installed: Composer's local repository is empty and the loop
        // simply does not run. Not an error, and not a reason to fail.
        return 0;
    };

    prompt.blank();
    prompt.section("Dependencies");

    const now_seconds: i64 = @intCast(@divFloor(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_s));

    var worst: u8 = 0;
    var checked: usize = 0;
    for (packages) |p| {
        const dir = (try installPath(allocator, io, env, root_dir, p.name)) orelse continue;
        const file = try std.fs.path.join(allocator, &.{ dir, "composer.json" });
        const source = Dir.cwd().readFileAlloc(io, file, allocator, .limited(8 * 1024 * 1024)) catch continue;
        checked += 1;

        const outcome = try manifestcheck.check(allocator, source, p.name, .{
            .check_version = !opts.no_check_version,
            .check_all = !opts.no_check_all,
            .now_seconds = now_seconds,
        });
        const r = switch (outcome) {
            .refused => |refusal| {
                for (refusal) |line| prompt.err(line);
                worst = @max(worst, @as(u8, 1));
                continue;
            },
            .report => |rep| rep,
        };

        const errors = try outputResult(
            allocator,
            p.name,
            r,
            &.{},
            !opts.no_check_publish,
            false,
            &.{},
            "composer.lock",
            false,
        );
        if (errors > 0) {
            worst = @max(worst, @as(u8, 2));
        } else if (opts.strict and r.warnings.len > 0) {
            worst = @max(worst, @as(u8, 1));
        }
    }

    if (worst == 0) {
        prompt.ok(try std.fmt.allocPrint(allocator, "{d} dependency manifest(s) checked, all valid.", .{checked}));
    }
    return worst;
}

/// ppkg's own autoload check: a declared path that is not there.
///
/// Composer says nothing about it — `ValidatingArrayLoader` never touches the
/// filesystem — so these are NOTES. They are worth printing because the fault
/// is silent until a class is not found at runtime, and worth keeping out of
/// the count because moving the exit code where Composer leaves it alone is
/// exactly the divergence that makes a parity claim false.
fn pathNotes(
    allocator: std.mem.Allocator,
    io: Io,
    dir: []const u8,
    m: manifest.Manifest,
    notes: *std.ArrayList([]const u8),
) !void {
    for ([_]manifest.Autoload{ m.autoload, m.autoload_dev }) |block| {
        for (block.psr4) |rule| {
            for (rule.paths) |p| {
                const abs = try std.fs.path.join(allocator, &.{ dir, p });
                if (util.dirExists(Dir.cwd(), io, abs) or util.fileExists(io, abs)) continue;
                try notes.append(allocator, try std.fmt.allocPrint(
                    allocator,
                    "psr-4 \"{s}\" points at {s}, which does not exist",
                    .{ rule.prefix, p },
                ));
            }
        }
        for (block.files) |f| {
            const abs = try std.fs.path.join(allocator, &.{ dir, f });
            if (util.fileExists(io, abs)) continue;
            try notes.append(allocator, try std.fmt.allocPrint(
                allocator,
                "autoload files entry {s} does not exist — it is required unconditionally at boot",
                .{f},
            ));
        }
    }
}

/// Composer's `Locker::isLocked`: a lock counts only when it carries a
/// `packages` key, however empty the list is.
fn isLockedSource(allocator: std.mem.Allocator, source: []const u8) bool {
    return jsonHasKey(allocator, source, "packages");
}

/// Whether a JSON object source has `key` at its top level.
fn jsonHasKey(allocator: std.mem.Allocator, source: []const u8, key: []const u8) bool {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, source, .{}) catch return false;
    if (parsed != .object) return false;
    return parsed.object.get(key) != null;
}

/// `config.lock` from the manifest source. Defaults to true, as Composer does.
/// Only the project manifest is read: a `lock` set in the global config.json is
/// not consulted here (see the report on this command).
fn configLockSetting(allocator: std.mem.Allocator, source: []const u8) bool {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, source, .{}) catch return true;
    if (parsed != .object) return true;
    const cfg = parsed.object.get("config") orelse return true;
    if (cfg != .object) return true;
    const v = cfg.object.get("lock") orelse return true;
    return switch (v) {
        .bool => |b| b,
        else => true,
    };
}

/// Composer's `Locker::getMissingRequirementInfo`, over `require` and
/// `require-dev`. `require` is checked against the locked `packages` only;
/// `require-dev` against `packages` and `packages-dev`. Platform requirements
/// and `self.version` are skipped, as Composer skips them.
///
/// A provider or replacer of the name is accepted as satisfying it. Composer
/// matches the provided constraint against the requirement by intersection;
/// this approximates that with `accepts`, so it is not claimed to be identical.
/// What `install` has to say about the lock before it installs it.
pub const LockVerdict = struct {
    /// The content hash no longer describes the manifest. A WARNING on both
    /// sides, and never on its own a refusal.
    stale: bool = false,
    /// Requirements the lock does not answer, already written as the lines to
    /// print. Non-empty is a REFUSAL.
    missing: []const []const u8 = &.{},
    /// The lock has no `packages-dev` key at all. A DIFFERENT fault from a
    /// missing requirement, and Composer diagnoses it differently — MEASURED
    /// 2026-12-27, `composer install` over a lock with that key deleted exits
    /// **1** with `The lock file does not contain require-dev information, run
    /// install with the --no-dev option or delete it and run composer update to
    /// generate a new lock file.`, thrown by `Locker::getLockedRepository`.
    ///
    /// Not gated on the dev set, and not on the manifest either: measured the
    /// same day, Composer refuses such a lock with `--no-dev`, and with no
    /// `require-dev` in `composer.json` at all, and on a fresh tree installs
    /// NOTHING — no package and no `vendor/autoload.php`. It is a fact about
    /// the lock's shape. (Under `--no-dev` Composer does the install work first
    /// and throws afterwards, and its advice is to pass the flag that was just
    /// passed; ppkg refuses up front, which is the same verdict reached before
    /// a tree is written.)
    ///
    /// Checked at all because the obvious reading of such a lock is wrong:
    /// every `require-dev` entry looks absent from it, so reporting them one by
    /// one would name the packages, miss the fault, and exit 4 where Composer
    /// exits 1.
    no_dev_info: bool = false,
};

/// Does the lock still answer the manifest, and if not, what does it fail to
/// answer? Null when there is nothing to check: no manifest, no lock, or a lock
/// with no `packages` key at all.
///
/// Composer runs BOTH of these before it installs anything, and runs them
/// independently — MEASURED 2026-12-27 on a `composer.lock` whose `content-hash`
/// was hand-corrected to the current `composer.json` while a requirement stayed
/// missing from it: the warning disappeared and the refusal stood, exit 4. So
/// the missing-requirement check must not be gated on the hash. It is the one
/// that matters, too: a stale hash says the manifest moved, which may be a
/// comment; a requirement the lock cannot answer says this install would build
/// something no lock file describes.
///
/// Read here rather than inside the installer because
/// [R12](docs/COMPOSER-PARITY.md) keeps printing in the CLI, and the answer is
/// two lines of text for the caller to render.
pub fn lockAnswers(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    dev: bool,
) !?LockVerdict {
    const lock_path = try rootfile.lockPath(allocator, env, root_dir);
    const lock_src = Dir.cwd().readFileAlloc(io, lock_path, allocator, .limited(64 * 1024 * 1024)) catch
        return null;
    // A file that is not a lock is not a lock that failed: `install` reports a
    // malformed lock itself, with the name of the file in it.
    if (!isLockedSource(allocator, lock_src)) return null;
    const lock = lockfile.parse(allocator, lock_src) catch return null;

    const json_path = try rootfile.manifestPath(allocator, env, root_dir);
    const source = Dir.cwd().readFileAlloc(io, json_path, allocator, .limited(8 * 1024 * 1024)) catch
        return null;
    const m = (manifest.readRoot(allocator, io, env, root_dir) catch return null) orelse return null;

    var out: LockVerdict = .{};
    // Before any requirement is read: a lock with no dev section is refused
    // whatever the manifest says and whatever mode this is.
    if (!jsonHasKey(allocator, lock_src, "packages-dev")) {
        out.no_dev_info = true;
        return out;
    }
    if (contenthash.of(allocator, source)) |computed| {
        // Composer's `Locker::isFresh`: an empty recorded hash is never fresh.
        out.stale = lock.content_hash.len == 0 or !std.mem.eql(u8, lock.content_hash, computed);
    } else |_| {}

    var missing: std.ArrayList([]const u8) = .empty;
    try missingRequirements(allocator, m, lock, dev, &missing);
    out.missing = try missing.toOwnedSlice(allocator);
    return out;
}

pub fn missingRequirements(
    allocator: std.mem.Allocator,
    m: manifest.Manifest,
    lock: lockfile.Lock,
    /// Check `require-dev` as well. `validate` always does; `install` does only
    /// when the dev set is being installed — MEASURED 2026-12-27, `composer
    /// install --no-dev` over a `require-dev` entry the lock has never heard of
    /// warns about the stale hash and exits 0, where the same install with the
    /// dev set exits 4 and names it `Required (in require-dev) package`.
    dev: bool,
    out: *std.ArrayList([]const u8),
) !void {
    var any_missing = false;
    const sets = [_]struct { deps: []const manifest.Dep, dev: bool, label: []const u8 }{
        .{ .deps = m.require, .dev = false, .label = "Required" },
        .{ .deps = m.require_dev, .dev = true, .label = "Required (in require-dev)" },
    };
    for (sets) |set| {
        if (set.dev and !dev) continue;
        for (set.deps) |dep| {
            if (isPlatformName(dep.name)) continue;
            if (std.mem.eql(u8, dep.constraint, "self.version")) continue;

            var name_seen: ?[]const u8 = null;
            var satisfied = false;
            for (lock.packages) |pkg| {
                if (pkg.dev and !set.dev) continue;
                if (std.ascii.eqlIgnoreCase(pkg.name, dep.name)) {
                    if (name_seen == null) name_seen = pkg.version;
                    if (acceptsVersion(allocator, dep.constraint, pkg.version)) satisfied = true;
                    // And the version `extra.branch-alias` says the branch IS.
                    //
                    // Composer loads every locked package through `ArrayLoader`,
                    // which makes an `AliasPackage` out of this field, so the
                    // alias is a version the package genuinely has as far as any
                    // constraint is concerned. Comparing only `pkg.version`
                    // contradicted Composer on a shape that is common in the
                    // wild: the kernel locks `psr/http-message` as `dev-master`
                    // with `{"dev-master": "2.0.x-dev"}` against a `2.0.x-dev`
                    // constraint, and `ppkg validate` called that an error while
                    // `composer validate` reported none. Measured on this
                    // repository's own superproject.
                    if (!satisfied) {
                        if (pkg.branchAlias()) |alias| {
                            if (acceptsVersion(allocator, dep.constraint, alias)) satisfied = true;
                        }
                    }
                }
                if (!satisfied and providesOrReplaces(pkg.raw, dep.name, allocator, dep.constraint)) satisfied = true;
            }
            if (satisfied) continue;

            any_missing = true;
            if (name_seen) |found| {
                try out.append(allocator, try std.fmt.allocPrint(
                    allocator,
                    "- {s} package \"{s}\" is in the lock file as \"{s}\" but that does not satisfy your constraint \"{s}\".",
                    .{ set.label, dep.name, found, dep.constraint },
                ));
            } else {
                try out.append(allocator, try std.fmt.allocPrint(
                    allocator,
                    "- {s} package \"{s}\" is not present in the lock file.",
                    .{ set.label, dep.name },
                ));
            }
        }
    }
    if (any_missing) {
        try out.append(allocator, "This usually happens when composer files are incorrectly merged or the composer.json file is manually edited.");
        try out.append(allocator, "Prefer `ppkg require` over editing the manifest by hand, and re-run `ppkg update --lock` after a merge.");
    }
}

/// Whether `version` satisfies the constraint written in `text`. An unparseable
/// constraint accepts nothing, so a requirement nobody can read is reported as
/// unsatisfied rather than silently treated as satisfied.
fn acceptsVersion(allocator: std.mem.Allocator, text: []const u8, version: []const u8) bool {
    const c = constraint.parse(allocator, text) catch return false;
    return c.accepts(version);
}

/// Whether a locked package's `provide` or `replace` names `target` at a version
/// the requirement accepts. The provided constraint is read as a version.
fn providesOrReplaces(raw: std.json.Value, target: []const u8, allocator: std.mem.Allocator, req: []const u8) bool {
    if (raw != .object) return false;
    for ([_][]const u8{ "provide", "replace" }) |key| {
        const links = raw.object.get(key) orelse continue;
        if (links != .object) continue;
        var it = links.object.iterator();
        while (it.next()) |e| {
            if (!std.ascii.eqlIgnoreCase(e.key_ptr.*, target)) continue;
            if (e.value_ptr.* != .string) continue;
            const offered = e.value_ptr.string;
            if (std.mem.eql(u8, offered, "*")) return true;
            if (acceptsVersion(allocator, req, offered)) return true;
        }
    }
    return false;
}

// ── helpers ───────────────────────────────────────────────────────────────────

fn strField(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

fn strList(allocator: std.mem.Allocator, obj: std.json.ObjectMap, key: []const u8) ![]const []const u8 {
    const raw = obj.get(key) orelse return &.{};
    // "license" is an array in practice but a bare string is legal.
    switch (raw) {
        .string => |s| {
            const one = try allocator.alloc([]const u8, 1);
            one[0] = s;
            return one;
        },
        .array => |a| {
            var out: std.ArrayList([]const u8) = .empty;
            for (a.items) |item| if (item == .string) try out.append(allocator, item.string);
            return out.toOwnedSlice(allocator);
        },
        else => return &.{},
    }
}

// ── tests ─────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "a show filter with a star is a whole-name glob, case folded, and a star spans the slash" {
    try testing.expect(globMatches("acme/*", "acme/a"));
    try testing.expect(globMatches("ACME/*", "acme/a"));
    try testing.expect(globMatches("*/b", "acme/b"));
    try testing.expect(globMatches("*", "anything/at-all"));
    try testing.expect(!globMatches("acme/*", "acme"));
    try testing.expect(!globMatches("acme/a", "acme/ab"));
    try testing.expect(!globMatches("acme/*x", "acme/a"));
    try testing.expect(globMatches("a*b*c", "axxbyyc"));
}

test "a licence given as a bare string is read like a one-element list" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const one = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"license":"MIT"}
    , .{});
    const got = try strList(a, one.object, "license");
    try testing.expectEqual(@as(usize, 1), got.len);
    try testing.expectEqualStrings("MIT", got[0]);

    const many = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"license":["MIT","Apache-2.0"]}
    , .{});
    const got2 = try strList(a, many.object, "license");
    try testing.expectEqual(@as(usize, 2), got2.len);
    try testing.expectEqualStrings("Apache-2.0", got2[1]);

    // Absent, and the wrong type, both mean "nothing declared" rather than an
    // error — these reports must not fail on one odd package.
    const none = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"license":42}
    , .{});
    try testing.expectEqual(@as(usize, 0), (try strList(a, none.object, "license")).len);
}

test "packages are reported in name order" {
    var list = [_]Installed{
        .{ .name = "z/last", .version = "1", .description = "", .licenses = &.{}, .requires = &.{}, .dev = false },
        .{ .name = "a/first", .version = "1", .description = "", .licenses = &.{}, .requires = &.{}, .dev = false },
    };
    std.mem.sort(Installed, &list, {}, byName);
    try testing.expectEqualStrings("a/first", list[0].name);
}

// ── check-platform-reqs ───────────────────────────────────────────────────────

/// Does this machine satisfy every platform requirement in the tree?
///
/// Every requirement, not just the root's. A dependency four levels down that
/// needs `ext-sodium` is the one that will fail, and it will fail at the moment
/// its code first runs rather than at install time — which is why Composer
/// checks the whole installed set here and so does this.
/// What `check-platform-reqs` is asked about. Composer's own three switches.
pub const PlatformReqOptions = struct {
    /// `--no-dev`: drop the root's `require-dev`, and the dev packages with it.
    no_dev: bool = false,
    /// `--lock`: read the requirements out of the lock instead of `vendor/`.
    lock: bool = false,
    /// `-f json`: Composer's row array instead of this command's own report.
    json: bool = false,
};

pub fn checkPlatformReqs(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    php_bin: []const u8,
    /// `--ignore-platform-req` — requirements the operator has waived. Waived
    /// ones are COUNTED and named rather than dropped: the point of running
    /// this command is to learn what the machine does and does not satisfy,
    /// and silently passing a requirement nobody checked answers a different
    /// question than the one asked.
    ignore: platform_mod.Ignore,
    opts: PlatformReqOptions,
) !u8 {
    if (!opts.json) prompt.intro("ppkg check-platform-reqs");

    const root = (try manifest.readRoot(allocator, io, env, root_dir)) orelse {
        prompt.err(try std.fmt.allocPrint(allocator, "No {s} here.", .{rootfile.manifestName(env)}));
        return 1;
    };

    // `config.platform` is DELIBERATELY not passed. Composer's help says so in
    // as many words — "Unlike update/install, this command will ignore
    // config.platform settings and check the real platform packages so you can
    // be certain you have the required platform dependencies" — and it is the
    // whole reason the command exists: every other command answers "would this
    // resolve?", and this one answers "can this machine run it?".
    //
    // MEASURED 2026-12-24 on a project pinning `config.platform.php = 7.4.0`
    // under PHP 8.6.1: Composer reports `php 8.6.1 success`; ppkg reported
    // `php 7.4.0 (from config.platform)` — the pin, not the machine. A project
    // that pins an older PHP to build portable locks would have been told its
    // production host was fine on the strength of the pin alone.
    const plat = platform_mod.detect(allocator, io, env, php_bin, &.{}) catch {
        prompt.err(try std.fmt.allocPrint(
            allocator,
            "Could not ask '{s}' about itself. Point at a real interpreter — this command reports on the MACHINE, so config.platform cannot stand in for it.",
            .{php_bin},
        ));
        return 1;
    };

    // Which tree the requirements are read from. Composer's three cases, and
    // it SAYS which one it took, because "no platform requirement fails" means
    // something different about `vendor/` than about the lock.
    const installed: []const Installed = blk: {
        if (opts.lock) {
            if (!opts.json) prompt.note(try std.fmt.allocPrint(
                allocator,
                "Checking {s}platform requirements using the lock file",
                .{if (opts.no_dev) "non-dev " else ""},
            ));
            break :blk loadLocked(allocator, io, env, root_dir, !opts.no_dev) catch |e| return e;
        }
        const on_disk = load(allocator, io, env, root_dir) catch &[_]Installed{};
        if (on_disk.len == 0) {
            // Composer falls back rather than reporting an empty tree as clean:
            // an uninstalled project still HAS platform requirements, and
            // answering "nothing fails" about nothing is the wrong answer.
            if (!opts.json) prompt.warn(try std.fmt.allocPrint(
                allocator,
                "No vendor dir present, checking {s}platform requirements from the lock file",
                .{if (opts.no_dev) "non-dev " else ""},
            ));
            break :blk loadLocked(allocator, io, env, root_dir, !opts.no_dev) catch &[_]Installed{};
        }
        if (!opts.json) prompt.note(try std.fmt.allocPrint(
            allocator,
            "Checking {s}platform requirements for packages in the vendor dir",
            .{if (opts.no_dev) "non-dev " else ""},
        ));
        break :blk on_disk;
    };

    // What the machine IS, after saying what is being read — the order the
    // report is read in: which tree, then this host, then the verdicts.
    if (!opts.json) {
        prompt.blank();
        if (plat.versionOf("php")) |php| {
            prompt.item("php", php.pretty);
        }
        prompt.item("extensions", try std.fmt.allocPrint(allocator, "{d} loaded", .{countExt(plat)}));
        prompt.blank();
    }

    // Root requirements first, then every package's. `--no-dev` drops the
    // root's `require-dev` and the dev packages with it — Composer's
    // `getDevPackageNames()`, which is the `dev` flag on each entry, NOT the
    // reachability closure `show --no-dev` uses. The two disagree whenever a
    // dev package is also reachable from a production requirement.
    const who_root = if (root.name.len > 0) root.name else "__root__";
    var sources: std.ArrayList(Source) = .empty;
    try sources.append(allocator, .{ .who = who_root, .dev = false, .deps = root.require });
    if (!opts.no_dev) {
        try sources.append(allocator, .{ .who = who_root, .dev = true, .deps = root.require_dev });
    }
    for (installed) |pkg| {
        if (opts.no_dev and pkg.dev) continue;
        try sources.append(allocator, .{ .who = pkg.name, .dev = false, .deps = pkg.requires });
    }

    // Each distinct platform package is ONE row, as Composer does it: the same
    // `ext-mbstring` required by nine packages is one fact about this machine,
    // and printing it nine times buries the one that fails. Rows are collected
    // before anything is printed so that the text view and `-f json` are two
    // renderings of one answer rather than two walks that could disagree.
    var rows: std.ArrayList(ReqRow) = .empty;

    for (sources.items) |src| {
        for (src.deps) |dep| {
            // Composer's platform regex, not `Dep.isPlatform`: that is a prefix test,
            // and it reads `php-http/client-common` as the php platform package.
            if (!isPlatformName(dep.name)) continue;
            if (seenRow(rows.items, dep.name)) continue;

            // A polyfill's `provide` settles it before the runtime is asked.
            // Composer prints this as "success provided by <package>", and
            // without it a machine missing an extension it does not need would
            // be told to go and install it.
            if (providerOf(allocator, installed, dep)) |provider| {
                try rows.append(allocator, .{
                    .name = dep.name,
                    .version = dep.constraint,
                    .status = .provided,
                    .src = src,
                    .dep = dep,
                    .provider = provider,
                });
                continue;
            }

            const verdict = plat.checkWith(allocator, dep, ignore);
            try rows.append(allocator, .{
                .name = dep.name,
                .version = switch (verdict) {
                    .missing => "n/a",
                    else => if (plat.versionOf(dep.name)) |v| v.pretty else dep.constraint,
                },
                .status = switch (verdict) {
                    .satisfied => .success,
                    .ignored => .ignored,
                    .unmodelled => .unchecked,
                    .missing => .missing,
                    .conflict => .failed,
                },
                .src = src,
                .dep = dep,
                .have = switch (verdict) {
                    .conflict => |c| c.have,
                    else => "",
                },
            });
        }
    }

    // `ksort($requires)`: Composer reports in name order, not in the order the
    // packages happened to be read. Both renderings share it.
    std.mem.sort(ReqRow, rows.items, {}, rowByName);

    // Composer's own exit convention, and the two codes mean different things:
    // 1 is "present, wrong version", 2 is "not present at all", and `max()`
    // means a missing requirement outranks a mismatched one. A script that
    // tests for 2 is asking "is anything absent?", and answering 1 to that is
    // a wrong answer, not a rounder one.
    var exit_code: u8 = 0;
    var counts = [_]usize{ 0, 0, 0, 0, 0, 0 };
    for (rows.items) |r| {
        counts[@backingInt(r.status)] += 1;
        switch (r.status) {
            .failed => exit_code = @max(exit_code, 1),
            .missing => exit_code = 2,
            else => {},
        }
    }

    if (opts.json) {
        try printReqJson(allocator, rows.items);
        return exit_code;
    }

    for (rows.items) |r| switch (r.status) {
        .provided => prompt.muted(try std.fmt.allocPrint(
            allocator,
            "{s} {s} — provided by {s}",
            .{ r.name, r.dep.constraint, r.provider },
        )),
        .ignored => prompt.muted(try std.fmt.allocPrint(
            allocator,
            "{s} {s} — ignored (--ignore-platform-req)",
            .{ r.name, r.dep.constraint },
        )),
        .unchecked => prompt.warn(try std.fmt.allocPrint(
            allocator,
            "{s} {s} {s} {s} — not checked: no interpreter answered, so this machine was never inspected",
            .{ r.src.who, r.src.verb(), r.name, r.dep.constraint },
        )),
        .missing => prompt.err(try std.fmt.allocPrint(
            allocator,
            "{s} {s} {s} {s} — NOT PRESENT",
            .{ r.src.who, r.src.verb(), r.name, r.dep.constraint },
        )),
        .failed => prompt.err(try std.fmt.allocPrint(
            allocator,
            "{s} {s} {s} {s} — this machine has {s}",
            .{ r.src.who, r.src.verb(), r.name, r.dep.constraint, r.have },
        )),
        .success => {},
    };

    prompt.blank();
    prompt.item("satisfied", try std.fmt.allocPrint(allocator, "{d}", .{counts[@backingInt(ReqStatus.success)]}));
    if (counts[@backingInt(ReqStatus.provided)] > 0) {
        prompt.item("provided by a package", try std.fmt.allocPrint(allocator, "{d}", .{counts[@backingInt(ReqStatus.provided)]}));
    }
    if (counts[@backingInt(ReqStatus.unchecked)] > 0) {
        prompt.item("not checked", try std.fmt.allocPrint(allocator, "{d}  (no interpreter answered)", .{counts[@backingInt(ReqStatus.unchecked)]}));
    }
    if (counts[@backingInt(ReqStatus.ignored)] > 0) {
        prompt.item("ignored", try std.fmt.allocPrint(allocator, "{d}  (--ignore-platform-req)", .{counts[@backingInt(ReqStatus.ignored)]}));
    }
    const bad = counts[@backingInt(ReqStatus.failed)] + counts[@backingInt(ReqStatus.missing)];
    if (bad > 0) {
        prompt.item("failing", try std.fmt.allocPrint(allocator, "{d}", .{bad}));
        prompt.outro("this machine does not satisfy every requirement");
        return exit_code;
    }

    // Said differently when some were waived: "every requirement is satisfied"
    // would be a claim about checks that were never made.
    prompt.outro(if (counts[@backingInt(ReqStatus.ignored)] > 0)
        "every requirement that was checked is satisfied"
    else
        "every platform requirement is satisfied");
    return 0;
}

/// Who required a platform package, and whether it was a dev requirement.
/// Composer prints the verb as part of the sentence, and the dev one differs.
const Source = struct {
    who: []const u8,
    dev: bool,
    deps: []const manifest.Dep,

    /// Composer's `Link::getDescription()`: `requires` or, for a dev link,
    /// `requires (for development)`. It is in the JSON as `type`, so it is not
    /// only decoration.
    fn verb(self: Source) []const u8 {
        return if (self.dev) "requires (for development)" else "requires";
    }
};

/// Composer's five statuses plus the two this command adds. `success`,
/// `failed` and `missing` are Composer's own strings and go out in the JSON
/// verbatim; `provided`, `ignored` and `unchecked` are reported as `success`
/// there, because that is what Composer calls a requirement a `provide`
/// answered and it has no concept of the other two.
const ReqStatus = enum(u8) { success, provided, ignored, unchecked, failed, missing };

const ReqRow = struct {
    name: []const u8,
    version: []const u8,
    status: ReqStatus,
    src: Source,
    dep: manifest.Dep,
    provider: []const u8 = "",
    have: []const u8 = "",
};

fn seenRow(rows: []const ReqRow, name: []const u8) bool {
    for (rows) |r| if (std.mem.eql(u8, r.name, name)) return true;
    return false;
}

fn rowByName(_: void, a: ReqRow, b: ReqRow) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

/// `check-platform-reqs -f json`, in Composer's exact row shape: `name`,
/// `version`, `status`, `failed_requirement` (null on success) and `provider`.
/// Built as JSON values and encoded by `phpjson` so the escaping and the
/// four-space indent are PHP's, not this file's idea of them.
fn printReqJson(allocator: std.mem.Allocator, rows: []const ReqRow) !void {
    var arr: std.ArrayList(std.json.Value) = .empty;
    for (rows) |r| {
        var o: std.json.ObjectMap = .empty;
        try o.put(allocator, "name", .{ .string = r.name });
        try o.put(allocator, "version", .{ .string = r.version });
        try o.put(allocator, "status", .{ .string = switch (r.status) {
            .success, .provided, .ignored, .unchecked => "success",
            .failed => "failed",
            .missing => "missing",
        } });
        if (r.status == .failed or r.status == .missing) {
            var f: std.json.ObjectMap = .empty;
            try f.put(allocator, "source", .{ .string = r.src.who });
            try f.put(allocator, "type", .{ .string = r.src.verb() });
            try f.put(allocator, "target", .{ .string = r.dep.name });
            try f.put(allocator, "constraint", .{ .string = r.dep.constraint });
            try o.put(allocator, "failed_requirement", .{ .object = f });
        } else {
            try o.put(allocator, "failed_requirement", .null);
        }
        try o.put(allocator, "provider", if (r.provider.len > 0)
            .{ .string = try std.fmt.allocPrint(allocator, "provided by {s}", .{r.provider}) }
        else
            .null);
        try arr.append(allocator, .{ .object = o });
    }
    var out: std.ArrayList(u8) = .empty;
    try phpjson.encode(allocator, &out, .{
        .array = .fromOwnedSlice(allocator, try arr.toOwnedSlice(allocator)),
    }, .{ .escape_slashes = false, .escape_unicode = false, .pretty = true });
    prompt.raw(out.items);
}

fn countExt(p: platform_mod.Platform) usize {
    var n: usize = 0;
    for (p.facts) |f| {
        if (std.mem.startsWith(u8, f.name, "ext-")) n += 1;
    }
    return n;
}

/// Which installed package answers for this platform requirement, if any.
///
/// `provide` and `replace` both count. A version of `*` — the form a polyfill
/// almost always uses — answers anything; a specific one is matched properly,
/// because a polyfill that provides `ext-mbstring` at 7.3 does not satisfy a
/// requirement for ^8.0, and saying otherwise would be worse than not checking.
fn providerOf(
    allocator: std.mem.Allocator,
    installed: []const Installed,
    dep: manifest.Dep,
) ?[]const u8 {
    for (installed) |pkg| {
        for ([_][]const manifest.Dep{ pkg.provides, pkg.replaces }) |list| {
            for (list) |p| {
                if (!std.ascii.eqlIgnoreCase(p.name, dep.name)) continue;
                if (std.mem.eql(u8, p.constraint, "*") or dep.constraint.len == 0 or
                    std.mem.eql(u8, dep.constraint, "*")) return pkg.name;
                const c = constraint.parse(allocator, dep.constraint) catch continue;
                if (c.accepts(p.constraint)) return pkg.name;
            }
        }
    }
    return null;
}

test "platform names are matched as Composer's regex matches them, not by prefix" {
    try testing.expect(isPlatformName("php"));
    try testing.expect(isPlatformName("ext-json"));
    try testing.expect(isPlatformName("lib-icu"));
    try testing.expect(isPlatformName("composer-runtime-api"));
    // A vendor package whose name begins with "php-" is not a platform package.
    try testing.expect(!isPlatformName("php-http/guzzle-adapter"));
    try testing.expect(!isPlatformName("ext-"));
}

test "a manifest with no config.lock key locks by default; false turns it off" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect(configLockSetting(a, "{\"name\":\"a/b\"}"));
    try testing.expect(configLockSetting(a, "{\"config\":{}}"));
    try testing.expect(!configLockSetting(a, "{\"config\":{\"lock\":false}}"));
}

test "a lock counts as locked only when it has a packages key" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect(isLockedSource(a, "{\"packages\":[]}"));
    try testing.expect(!isLockedSource(a, "{\"content-hash\":\"x\"}"));
}

test "require-dev is checked against the dev packages too, require is not" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m: manifest.Manifest = .{
        .require = &.{.{ .name = "vendor/prod", .constraint = "^1.0" }},
        .require_dev = &.{.{ .name = "vendor/dev", .constraint = "^1.0" }},
    };
    const dev_pkg = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"name\":\"vendor/dev\",\"version\":\"1.2.0\"}", .{});
    const prod_pkg = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"name\":\"vendor/prod\",\"version\":\"1.2.0\"}", .{});
    const lock: lockfile.Lock = .{
        .packages = &.{
            .{ .name = "vendor/prod", .version = "1.2.0", .dev = false, .raw = prod_pkg },
            .{ .name = "vendor/dev", .version = "1.2.0", .dev = true, .raw = dev_pkg },
        },
        .content_hash = "x",
    };
    var out: std.ArrayList([]const u8) = .empty;
    try missingRequirements(a, m, lock, true, &out);
    try testing.expectEqual(@as(usize, 0), out.items.len);

    // The same dev package, required by `require`, is not in the lock's
    // production set: Composer reports it as not present.
    const m2: manifest.Manifest = .{ .require = &.{.{ .name = "vendor/dev", .constraint = "^1.0" }} };
    var out2: std.ArrayList([]const u8) = .empty;
    try missingRequirements(a, m2, lock, true, &out2);
    // One line for the package, then the two-line "merged or edited" advice.
    try testing.expectEqual(@as(usize, 3), out2.items.len);
    try testing.expectEqualStrings("- Required package \"vendor/dev\" is not present in the lock file.", out2.items[0]);
}

test "--no-dev does not ask about require-dev, and install is where that matters" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m: manifest.Manifest = .{
        .require = &.{.{ .name = "vendor/prod", .constraint = "^1.0" }},
        .require_dev = &.{.{ .name = "vendor/dev", .constraint = "^1.0" }},
    };
    const prod_pkg = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"name\":\"vendor/prod\",\"version\":\"1.2.0\"}", .{});
    // The lock answers `require` and has never heard of the dev requirement,
    // which is the tree `composer install --no-dev` installs and
    // `composer install` refuses.
    const lock: lockfile.Lock = .{
        .packages = &.{.{ .name = "vendor/prod", .version = "1.2.0", .dev = false, .raw = prod_pkg }},
        .content_hash = "x",
    };

    // MEASURED 2026-12-27 against Composer 2.11.4: `--no-dev` over exactly this
    // tree warned about the stale hash and exited 0.
    var without: std.ArrayList([]const u8) = .empty;
    try missingRequirements(a, m, lock, false, &without);
    try testing.expectEqual(@as(usize, 0), without.items.len);

    // And the same tree with the dev set exited 4, naming it this way.
    var with: std.ArrayList([]const u8) = .empty;
    try missingRequirements(a, m, lock, true, &with);
    try testing.expectEqual(@as(usize, 3), with.items.len);
    try testing.expectEqualStrings(
        "- Required (in require-dev) package \"vendor/dev\" is not present in the lock file.",
        with.items[0],
    );
}

test "a locked version outside the constraint is named with its version" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m: manifest.Manifest = .{ .require = &.{.{ .name = "vendor/x", .constraint = "^2.0" }} };
    const pkg = try std.json.parseFromSliceLeaky(std.json.Value, a, "{}", .{});
    const lock: lockfile.Lock = .{
        .packages = &.{.{ .name = "vendor/x", .version = "1.9.0", .raw = pkg }},
        .content_hash = "x",
    };
    var out: std.ArrayList([]const u8) = .empty;
    try missingRequirements(a, m, lock, true, &out);
    try testing.expectEqualStrings(
        "- Required package \"vendor/x\" is in the lock file as \"1.9.0\" but that does not satisfy your constraint \"^2.0\".",
        out.items[0],
    );
}

test "a dev branch satisfies the constraint its branch-alias names" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The shape this repository's own superproject locks `psr/http-message` in,
    // and the one that made `validate` disagree with `composer validate`.
    const m: manifest.Manifest = .{ .require = &.{.{ .name = "psr/http-message", .constraint = "2.0.x-dev" }} };
    const spec = "{\"name\":\"psr/http-message\",\"version\":\"dev-master\"," ++
        "\"extra\":{\"branch-alias\":{\"dev-master\":\"2.0.x-dev\"}}}";
    const pkg = try std.json.parseFromSliceLeaky(std.json.Value, a, spec, .{});
    const lock: lockfile.Lock = .{
        .packages = &.{.{ .name = "psr/http-message", .version = "dev-master", .raw = pkg }},
        .content_hash = "x",
    };
    var out: std.ArrayList([]const u8) = .empty;
    try missingRequirements(a, m, lock, true, &out);
    try testing.expectEqual(@as(usize, 0), out.items.len);
}

test "a branch-alias that does not cover the constraint is still an error" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The alias must be CHECKED, not merely present: an alias naming 1.0.x-dev
    // does nothing for a `2.0.x-dev` requirement, and reporting it as satisfied
    // would trade a false positive for a false negative — the worse of the two,
    // because it hides a lock that really is wrong.
    const m: manifest.Manifest = .{ .require = &.{.{ .name = "acme/lib", .constraint = "2.0.x-dev" }} };
    const spec = "{\"name\":\"acme/lib\",\"version\":\"dev-master\"," ++
        "\"extra\":{\"branch-alias\":{\"dev-master\":\"1.0.x-dev\"}}}";
    const pkg = try std.json.parseFromSliceLeaky(std.json.Value, a, spec, .{});
    const lock: lockfile.Lock = .{
        .packages = &.{.{ .name = "acme/lib", .version = "dev-master", .raw = pkg }},
        .content_hash = "x",
    };
    var out: std.ArrayList([]const u8) = .empty;
    try missingRequirements(a, m, lock, true, &out);
    try testing.expectEqualStrings(
        "- Required package \"acme/lib\" is in the lock file as \"dev-master\" but that does not satisfy your constraint \"2.0.x-dev\".",
        out.items[0],
    );
}

test "--no-dev keeps what the root reaches through require, and never require-dev" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // root -> app -> lib (via require); tool is only a require-dev of the root
    // and is reached by nothing that is kept.
    const pkgs = [_]Installed{
        .{ .name = "vendor/tool", .version = "1", .description = "", .licenses = &.{}, .requires = &.{}, .dev = true },
        .{ .name = "vendor/lib", .version = "1", .description = "", .licenses = &.{}, .requires = &.{}, .dev = false, .provides = &.{.{ .name = "vendor/lib-api", .constraint = "1.0" }} },
        .{ .name = "vendor/app", .version = "1", .description = "", .licenses = &.{}, .requires = &.{.{ .name = "vendor/lib-api", .constraint = "^1.0" }}, .dev = false },
    };
    const kept = try requiredClosure(a, &pkgs, &.{.{ .name = "vendor/app", .constraint = "*" }});
    try testing.expectEqual(@as(usize, 2), kept.len);
    try testing.expectEqualStrings("vendor/app", kept[0].name);
    try testing.expectEqualStrings("vendor/lib", kept[1].name);
}

// ── suggests ─────────────────────────────────────────────────────────────────
//
// Each of these pins a MEASURED Composer behaviour, recorded against
// Composer 2.11.4 over a path-repository fixture on 2026-12-23. The command
// was wrong on all three counts before: it dropped the root's own `suggest`
// block, reported a loaded extension as a missing suggestion, and listed
// transitive suggestions that Composer hides behind `--all`.

test "a suggestion already provided by another package is satisfied" {
    const pkgs = [_]Installed{
        .{
            .name = "symfony/polyfill-ctype",
            .version = "1.0.0",
            .description = "",
            .licenses = &.{},
            .requires = &.{},
            .provides = &.{.{ .name = "ext-ctype", .constraint = "*" }},
            .dev = false,
        },
    };
    // Provided, so it drops out even though no package is NAMED ext-ctype.
    try testing.expect(suggestionSatisfied(&pkgs, platform_mod.Platform.empty, "ext-ctype"));
    try testing.expect(!suggestionSatisfied(&pkgs, platform_mod.Platform.empty, "ext-intl"));
}

test "a replaced name satisfies a suggestion" {
    const pkgs = [_]Installed{
        .{
            .name = "vendor/fork",
            .version = "1.0.0",
            .description = "",
            .licenses = &.{},
            .requires = &.{},
            .replaces = &.{.{ .name = "vendor/original", .constraint = "*" }},
            .dev = false,
        },
    };
    try testing.expect(suggestionSatisfied(&pkgs, platform_mod.Platform.empty, "vendor/original"));
}

test "an unprobed platform keeps ext-* listed rather than guessing" {
    // No interpreter answered. Composer would have had a PlatformRepository;
    // ppkg has nothing to compare against, so the suggestion stays visible.
    // Dropping it would hide a real requirement on a machine nobody asked.
    try testing.expect(!suggestionSatisfied(&.{}, platform_mod.Platform.empty, "ext-intl"));

    const probed: platform_mod.Platform = .{
        .facts = &.{.{ .name = "ext-intl", .pretty = "8.4.0", .normalized = "8.4.0.0" }},
        .probed = true,
    };
    try testing.expect(suggestionSatisfied(&.{}, probed, "ext-intl"));
    try testing.expect(!suggestionSatisfied(&.{}, probed, "ext-gd"));
}

test "without --all the sources are the root's own requires, plus the root" {
    const root: manifest.Manifest = .{
        .name = "fx/root",
        .require = &.{.{ .name = "fx/alpha", .constraint = "^1.0" }},
        .require_dev = &.{.{ .name = "fx/dev", .constraint = "^1.0" }},
    };
    try testing.expect(isDirectOfRoot(root, "fx/alpha"));
    try testing.expect(isDirectOfRoot(root, "fx/dev"));
    try testing.expect(isDirectOfRoot(root, "fx/root"));
    // Transitive: reachable, but not asked for by name. Composer hides it and
    // says "N additional suggestions … --all" rather than listing it.
    try testing.expect(!isDirectOfRoot(root, "fx/beta"));
}

test "suggest rows sort by source then target, and by target then source" {
    var rows = [_]SuggestRow{
        .{ .source = "b/one", .target = "z/zed", .reason = "" },
        .{ .source = "b/one", .target = "a/ay", .reason = "" },
        .{ .source = "a/two", .target = "m/em", .reason = "" },
    };
    std.mem.sort(SuggestRow, &rows, {}, rowOrder);
    try testing.expectEqualStrings("a/two", rows[0].source);
    try testing.expectEqualStrings("a/ay", rows[1].target);
    try testing.expectEqualStrings("z/zed", rows[2].target);

    std.mem.sort(SuggestRow, &rows, {}, rowOrderByTarget);
    try testing.expectEqualStrings("a/ay", rows[0].target);
    try testing.expectEqualStrings("m/em", rows[1].target);
    try testing.expectEqualStrings("z/zed", rows[2].target);
}

test "a bare github profile becomes its sponsors page, under type github only" {
    const a = testing.allocator;
    // MEASURED against `FundCommand::insertFundingData`, Composer 2.11.4:
    // `{^https://github.com/([^/]+)$}` and `type === 'github'`.
    const one = try sponsorsUrl(a, "github", "https://github.com/fabpot");
    defer a.free(one);
    try testing.expectEqualStrings("https://github.com/sponsors/fabpot", one);

    // Already a sponsors url: two segments, so left alone.
    try testing.expectEqualStrings(
        "https://github.com/sponsors/fabpot",
        try sponsorsUrl(a, "github", "https://github.com/sponsors/fabpot"),
    );
    // Same url, different type: untouched.
    try testing.expectEqualStrings(
        "https://github.com/fabpot",
        try sponsorsUrl(a, "custom", "https://github.com/fabpot"),
    );
    // Not github.com at all.
    try testing.expectEqualStrings(
        "https://symfony.com/sponsor",
        try sponsorsUrl(a, "github", "https://symfony.com/sponsor"),
    );
    // Trailing slash leaves an empty segment, which is not one segment.
    try testing.expectEqualStrings(
        "https://github.com/",
        try sponsorsUrl(a, "github", "https://github.com/"),
    );
}

test "browse takes a url a browser can open, and refuses one it cannot" {
    // `filter_var(FILTER_VALIDATE_URL)` plus `{^https?://}i`. The scheme test
    // is what keeps a clone url out: `git@github.com:php-fig/log.git` is a
    // perfectly good source url and opens nothing.
    for ([_][]const u8{
        "https://github.com/php-fig/log",
        "http://example.test/x",
        "HTTPS://EXAMPLE.TEST",
    }) |url| try testing.expect(isBrowsableUrl(url));

    for ([_][]const u8{
        "",
        "git@github.com:php-fig/log.git",
        "ssh://git@github.com/x.git",
        "file:///etc/passwd",
        "https://",
        "http://",
        "https://has space/x",
    }) |url| try testing.expect(!isBrowsableUrl(url));
}

test "browse prefers support.source, then source.url, and homepage only as a fallback" {
    // MEASURED against Composer 2.11.4 on psr/log 3.0.2: `--show` prints
    // `support.source` (…/tree/3.0.2), `-H --show` prints the homepage. The
    // clone url is never shown while a support url exists.
    const full: Installed = .{
        .name = "psr/log",
        .version = "3.0.2",
        .description = "",
        .licenses = &.{},
        .requires = &.{},
        .homepage = "https://github.com/php-fig/log",
        .source_url = "https://github.com/php-fig/log.git",
        .support_source = "https://github.com/php-fig/log/tree/3.0.2",
        .dev = false,
    };
    try testing.expectEqualStrings("https://github.com/php-fig/log/tree/3.0.2", browseUrl(full, .{}));
    try testing.expectEqualStrings("https://github.com/php-fig/log", browseUrl(full, .{ .homepage = true }));

    // No support block: the clone url is next, and it is only USED when it is
    // browsable — `openOne` rejects a `git@` one, leaving the homepage unread,
    // which is Composer's behaviour too (`$url` is set but fails the filter).
    var no_support = full;
    no_support.support_source = "";
    try testing.expectEqualStrings("https://github.com/php-fig/log.git", browseUrl(no_support, .{}));

    // Nothing but a homepage: that is what both modes answer.
    var only_home = full;
    only_home.support_source = "";
    only_home.source_url = "";
    try testing.expectEqualStrings("https://github.com/php-fig/log", browseUrl(only_home, .{}));
    try testing.expectEqualStrings("https://github.com/php-fig/log", browseUrl(only_home, .{ .homepage = true }));
}

test "check-platform-reqs reports one row per requirement, name-ordered, with Composer's statuses" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const src: Source = .{ .who = "fx/x", .dev = false, .deps = &.{} };
    const dev_src: Source = .{ .who = "fx/x", .dev = true, .deps = &.{} };
    try testing.expectEqualStrings("requires", src.verb());
    try testing.expectEqualStrings("requires (for development)", dev_src.verb());

    var rows: std.ArrayList(ReqRow) = .empty;
    try rows.append(a, .{ .name = "php", .version = "8.6.1", .status = .failed, .src = src, .dep = .{ .name = "php", .constraint = ">=99.0" } });
    try rows.append(a, .{ .name = "ext-a", .version = "n/a", .status = .missing, .src = dev_src, .dep = .{ .name = "ext-a", .constraint = "^2.0" } });

    // `seenRow` is what makes nine packages requiring ext-mbstring one row.
    try testing.expect(seenRow(rows.items, "php"));
    try testing.expect(!seenRow(rows.items, "ext-zip"));

    // `ksort($requires)`: Composer reports in name order whatever order the
    // packages were read in.
    std.mem.sort(ReqRow, rows.items, {}, rowByName);
    try testing.expectEqualStrings("ext-a", rows.items[0].name);
    try testing.expectEqualStrings("php", rows.items[1].name);
}

test "release ages are calendar months, not days divided by thirty" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The case that exposed it. 2026-09-23T22:02:09Z measured from
    // 2026-12-23T21:00:00Z is 90 whole days — `floor(90/30)` says three months
    // — but the third calendar month does not close until 22:02 that day, so
    // PHP's `DateTime::diff` reports two, and so does Composer.
    const sep23 = "2026-09-23T22:02:09+00:00";
    const dec23_2100: i64 = 1798059600; // 2026-12-23T21:00:00Z
    try testing.expectEqualStrings("2 months old", try releaseAge(a, sep23, dec23_2100));

    // One hour later the month HAS closed.
    try testing.expectEqualStrings("3 months old", try releaseAge(a, sep23, dec23_2100 + 3 * 3600));

    // The rest of Composer's ladder, in its order. `today` is a same-DATE test:
    // a release at 23:50 is not "today" ten minutes after midnight, though it
    // is zero whole days old.
    const noon: i64 = 1798027200; // 2026-12-23T12:00:00Z
    try testing.expectEqualStrings("from today", try releaseAge(a, "2026-12-23T01:00:00+00:00", noon));
    try testing.expectEqualStrings("from this week", try releaseAge(a, "2026-12-20T01:00:00+00:00", noon));
    try testing.expectEqualStrings("from last week", try releaseAge(a, "2026-12-14T01:00:00+00:00", noon));
    try testing.expectEqualStrings("2 weeks old", try releaseAge(a, "2026-12-05T01:00:00+00:00", noon));
    try testing.expectEqualStrings("1 month old", try releaseAge(a, "2026-11-06T01:00:00+00:00", noon));
    try testing.expectEqualStrings("5 years old", try releaseAge(a, "2021-11-05T16:47:00+00:00", noon));

    // A year boundary is a year, not thirteen months: `$diff->y < 1` is the
    // gate, so twelve full calendar months reads as "1 year old".
    try testing.expectEqualStrings("1 year old", try releaseAge(a, "2025-12-22T01:00:00+00:00", noon));
}

test "the calendar diff borrows a day before it borrows a month" {
    // 2026-03-01 minus 2026-02-28: one day, no month, whatever the leap year.
    const feb28: i64 = 1772236800; // 2026-02-28T00:00:00Z
    const mar01: i64 = feb28 + 86400;
    const d = calendarDiff(feb28, mar01);
    try testing.expectEqual(@as(i64, 0), d.years);
    try testing.expectEqual(@as(i64, 0), d.months);
    try testing.expectEqual(@as(i64, 1), d.days);

    // Exactly one calendar year, to the second.
    const y = calendarDiff(feb28, 1803772800);
    try testing.expectEqual(@as(i64, 1), y.years);
    try testing.expectEqual(@as(i64, 0), y.months);
}

test "the detail view's released date is the string's own, not a reformat of the instant" {
    // The leading ten characters. A release stamped `+02:00` just after
    // midnight is one date to PHP's `format('Y-m-d')` and the day before in
    // UTC; the string is what Composer formats, so it is what is read.
    try testing.expectEqualStrings("2024-09-11", dateOf("2024-09-11T07:18:45+00:00").?);
    try testing.expectEqualStrings("2026-01-02", dateOf("2026-01-02T00:30:00+02:00").?);
    // Not a date, or not long enough to hold one.
    try testing.expectEqual(@as(?[]const u8, null), dateOf(""));
    try testing.expectEqual(@as(?[]const u8, null), dateOf("2024-09"));
    try testing.expectEqual(@as(?[]const u8, null), dateOf("not-a-date-at-all"));
    try testing.expectEqual(@as(?[]const u8, null), dateOf("20240911T071845Z"));
}

test "the names line is the package, then what it provides, then what it replaces" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Composer's `BasePackage::getNames()` builds a keyed array — own name,
    // provides, replaces — so a name claimed twice appears once, in the place
    // it was FIRST claimed.
    const p: Installed = .{
        .name = "symfony/polyfill-mbstring",
        .version = "1.44.1",
        .description = "",
        .licenses = &.{},
        .requires = &.{},
        .provides = &.{ .{ .name = "ext-mbstring", .constraint = "*" }, .{ .name = "shared/name", .constraint = "*" } },
        .replaces = &.{ .{ .name = "shared/name", .constraint = "*" }, .{ .name = "old/mbstring", .constraint = "*" } },
        .dev = false,
    };
    const names = try packageNamesOf(a, p);
    try testing.expectEqual(@as(usize, 4), names.len);
    try testing.expectEqualStrings("symfony/polyfill-mbstring", names[0]);
    try testing.expectEqualStrings("ext-mbstring", names[1]);
    try testing.expectEqualStrings("shared/name", names[2]);
    try testing.expectEqualStrings("old/mbstring", names[3]);
}

test "the relative time the detail view prints keeps Composer's `ago`" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // `releaseAge` rewrites `ago` to `old` for the `-A` column. The `released`
    // and `latest` lines print what Composer's own method returns, which is
    // `ago` — the two readings of one timestamp must not be the same string.
    const noon: i64 = 1798588800; // 2026-12-30T00:00:00Z
    const two_years: i64 = 1726038000; // 2024-09-11T07:00:00Z
    try testing.expectEqualStrings("2 years ago", try relativeTime(a, two_years, noon));
    try testing.expectEqualStrings("2 years old", try releaseAge(a, "2024-09-11T07:00:00+00:00", noon));
    try testing.expectEqualStrings("today", try relativeTime(a, noon, noon));
    try testing.expectEqualStrings("from today", try releaseAge(a, "2026-12-30T00:00:00+00:00", noon));
}
