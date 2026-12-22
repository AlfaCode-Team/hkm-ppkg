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
    /// `time` — when the release was made, as the file has it. Empty when absent.
    time: []const u8 = "",
    /// `abandoned` — Composer's `isAbandoned()` and `getReplacementPackage()`.
    abandoned: Abandoned = .{},
    dev: bool,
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
        .time = strField(obj, "time") orelse "",
        .abandoned = abandonedOf(obj),
        .dev = dev,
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
};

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
                try o.put(allocator, "source", nullOrString(p.source_url));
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
        if (opts.json) {
            prompt.err("`show <package> --format json` is not implemented: ppkg has no detail view to encode. List with `show --format json` instead.");
            return 2;
        }
        prompt.intro("ppkg show");
        prompt.item(
            try std.fmt.allocPrint(allocator, "{s} {s}", .{ p.name, p.version }),
            if (p.description.len > 72) p.description[0..72] else p.description,
        );
        prompt.warn("Composer prints this package's detail view (requires, licence, source, every version its repositories offer). ppkg prints the row only.");
        prompt.outro("1 shown");
        return 0;
    }

    prompt.err(try std.fmt.allocPrint(
        allocator,
        "Package \"{s}\" not found{s}.",
        .{ name, if (opts.scope.locked) " in lock file" else "" },
    ));
    return 1;
}

// ── why ───────────────────────────────────────────────────────────────────────

/// Which installed packages require `target`, and under what constraint.
pub fn why(allocator: std.mem.Allocator, io: Io, env: *EnvMap, root_dir: []const u8, target: []const u8, scope: Scope) !u8 {
    const packages = try packagesFor(allocator, io, env, root_dir, scope);

    prompt.intro("ppkg why");

    var present: ?Installed = null;
    for (packages) |p| {
        if (std.mem.eql(u8, p.name, target)) present = p;
    }

    if (present) |p| {
        prompt.item(target, try std.fmt.allocPrint(allocator, "installed at {s}", .{p.version}));
    } else {
        prompt.warn(try std.fmt.allocPrint(allocator, "{s} is not installed.", .{target}));
    }

    prompt.section("Required by");

    var found: usize = 0;
    for (packages) |p| {
        for (p.requires) |dep| {
            if (!std.mem.eql(u8, dep.name, target)) continue;
            found += 1;
            prompt.muted(try std.fmt.allocPrint(
                allocator,
                "    {s} {s}  requires  {s}{s}",
                .{ p.name, p.version, dep.constraint, if (p.dev) "   (dev)" else "" },
            ));
        }
    }

    if (found == 0) {
        // Not an error: this is exactly the answer for a package the ROOT
        // project requires directly, and saying so beats printing nothing.
        prompt.muted("    nothing — it is required by the root project, or not required at all");
    }

    prompt.outro(try std.fmt.allocPrint(allocator, "{d} dependent(s)", .{found}));
    return 0;
}

// ── licenses ──────────────────────────────────────────────────────────────────

pub fn licenses(allocator: std.mem.Allocator, io: Io, env: *EnvMap, root_dir: []const u8, scope: Scope) !u8 {
    const packages = try packagesFor(allocator, io, env, root_dir, scope);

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
    /// `-f json`.
    json: bool = false,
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
pub fn outdated(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    opts: OutdatedOptions,
) !u8 {
    const scope: Scope = .{ .locked = opts.locked, .no_dev = opts.no_dev };
    const packages = try packagesFor(allocator, io, env, root_dir, scope);
    const root = (try manifest.readRoot(allocator, io, env, root_dir)) orelse manifest.Manifest{};
    const cache_dir = try fetch.cacheRoot(allocator, env, root_dir);

    const base = policy.fromSettings(allocator, settings.load(allocator, io, env, root_dir), env) catch {
        prompt.err(try std.fmt.allocPrint(allocator, "config.policy cannot be read: {s}.", .{policy.refusal}));
        return 1;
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
                    return 1;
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

    // The rows the operator sees, with Composer's `--outdated` rule: a package
    // is left out when it is up to date AND nothing is withheld, or when an
    // `--ignore` pattern names it.
    var rows: std.ArrayList(Verdict) = .empty;
    for (verdicts.items) |v| {
        if (opts.direct and !isRootRequire(root, v.pkg.name)) continue;
        const ignored = ignoredByPattern(opts.ignore, v.pkg.name);
        if (!opts.all and (ignored or (v.up_to_date and v.withheld == null))) continue;
        if (opts.constrained_only and !constrainedOk(allocator, root, v)) continue;
        try rows.append(allocator, v);
    }

    // `--strict` reads the outdated set before `--ignore`'s rows are dropped,
    // exactly as Composer does: an ignored package is not a row, but it still
    // counts toward the exit code only when the `--outdated` filter skipped it.
    var any_outdated = false;
    for (verdicts.items) |v| {
        if (opts.direct and !isRootRequire(root, v.pkg.name)) continue;
        const ignored = ignoredByPattern(opts.ignore, v.pkg.name);
        if (!opts.all and ignored) continue;
        if (!v.up_to_date) any_outdated = true;
    }

    if (opts.json) {
        try printOutdatedJson(allocator, root, rows.items, opts.locked, now);
    } else {
        printOutdatedText(allocator, env, root, rows.items, unchecked);
    }

    return if (opts.strict and any_outdated) 1 else 0;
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
        if (v.withheld) |w| {
            const until = untilText(allocator, v.withheld_available_in) catch "";
            prompt.muted(std.fmt.allocPrint(allocator, "    {s}  {s} → {s}{s}   (cooldown: {s} in {s})", .{ v.pkg.name, v.pkg.version, shown_text, note, w.pretty, until }) catch "");
        } else {
            prompt.muted(std.fmt.allocPrint(allocator, "    {s}  {s} → {s}{s}", .{ v.pkg.name, v.pkg.version, shown_text, note }) catch "");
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
        try o.put(allocator, "source", nullOrString(p.source_url));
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
fn releaseAge(allocator: std.mem.Allocator, text: []const u8, now: i64) ![]const u8 {
    const at = policy.parseTimeText(text) orelse return "";
    const secs = if (now > at) now - at else 0;
    const days = @divFloor(secs, 86400);
    const rel: []const u8 = if (days == 0)
        "today"
    else if (days < 7)
        "this week"
    else if (days < 14)
        "last week"
    else if (days < 31)
        try std.fmt.allocPrint(allocator, "{d} weeks ago", .{@divFloor(days, 7)})
    else if (days < 365)
        try std.fmt.allocPrint(allocator, "{d} month{s} ago", .{ @divFloor(days, 30), if (@divFloor(days, 30) > 1) "s" else "" })
    else
        try std.fmt.allocPrint(allocator, "{d} year{s} ago", .{ @divFloor(days, 365), if (@divFloor(days, 365) > 1) "s" else "" });
    if (std.mem.indexOf(u8, rel, " ago") != null) {
        return std.mem.replaceOwned(u8, allocator, rel, " ago", " old");
    }
    return std.fmt.allocPrint(allocator, "from {s}", .{rel});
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
pub fn suggests(allocator: std.mem.Allocator, io: Io, env: *EnvMap, root_dir: []const u8) !u8 {
    const packages = try load(allocator, io, env, root_dir);

    var shown: usize = 0;
    for (packages) |p| {
        var printed_header = false;
        for (p.suggests) |s| {
            if (isInstalled(packages, s.key)) continue;
            if (!printed_header) {
                prompt.section(p.name);
                printed_header = true;
            }
            prompt.item(s.key, if (s.value.len > 72) s.value[0..72] else s.value);
            shown += 1;
        }
    }

    prompt.blank();
    if (shown == 0) {
        prompt.ok("Every suggested package is already installed.");
        return 0;
    }
    prompt.outro(try std.fmt.allocPrint(allocator, "{d} suggestion(s) not installed", .{shown}));
    return 0;
}

/// `hkm ppkg fund` — who to pay, for the packages that say.
pub fn fund(allocator: std.mem.Allocator, io: Io, env: *EnvMap, root_dir: []const u8) !u8 {
    const packages = try load(allocator, io, env, root_dir);

    var shown: usize = 0;
    for (packages) |p| {
        if (p.funding.len == 0) continue;
        prompt.section(p.name);
        for (p.funding) |f| prompt.item(f.key, f.value);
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

/// `hkm ppkg home <pkg>` — the URL to open, printed rather than opened.
///
/// Printed because opening a browser is the host's decision, not a package
/// manager's, and because a printed URL works over ssh where an opened one
/// does not.
pub fn home(allocator: std.mem.Allocator, io: Io, env: *EnvMap, root_dir: []const u8, target: []const u8) !u8 {
    const packages = try load(allocator, io, env, root_dir);
    for (packages) |p| {
        if (!std.ascii.eqlIgnoreCase(p.name, target)) continue;
        const url = if (p.homepage.len > 0) p.homepage else p.source_url;
        if (url.len == 0) {
            prompt.err(try std.fmt.allocPrint(allocator, "{s} declares no homepage or source url.", .{p.name}));
            return 1;
        }
        prompt.raw(url);
        return 0;
    }
    prompt.err(try std.fmt.allocPrint(allocator, "{s} is not installed.", .{target}));
    return 1;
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
    scope: Scope,
) !u8 {
    const packages = try packagesFor(allocator, io, env, root_dir, scope);

    var blockers: usize = 0;
    for (packages) |p| {
        for (p.requires) |dep| {
            if (!std.ascii.eqlIgnoreCase(dep.name, target)) continue;
            const c = constraint.parse(allocator, dep.constraint) catch continue;
            if (c.accepts(version)) continue;
            blockers += 1;
            prompt.item(
                try std.fmt.allocPrint(allocator, "{s} {s}", .{ p.name, p.version }),
                try std.fmt.allocPrint(allocator, "requires {s} {s}", .{ target, dep.constraint }),
            );
        }
        for (p.conflicts) |dep| {
            if (!std.ascii.eqlIgnoreCase(dep.name, target)) continue;
            const c = constraint.parse(allocator, dep.constraint) catch continue;
            if (!c.accepts(version)) continue;
            blockers += 1;
            prompt.item(
                try std.fmt.allocPrint(allocator, "{s} {s}", .{ p.name, p.version }),
                try std.fmt.allocPrint(allocator, "conflicts with {s} {s}", .{ target, dep.constraint }),
            );
        }
    }

    prompt.blank();
    if (blockers == 0) {
        prompt.ok(try std.fmt.allocPrint(
            allocator,
            "Nothing installed prevents {s} {s}.",
            .{ target, version },
        ));
        return 0;
    }
    prompt.outro(try std.fmt.allocPrint(allocator, "{d} package(s) stand in the way", .{blockers}));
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
    /// `--no-check-publish`. ppkg runs no publish-level checks at all, so this
    /// switches off nothing it does; it is accepted so the flag is not refused.
    no_check_publish: bool = false,
};

/// Check the root manifest and, when there is one, the lock against it.
///
/// Exit codes follow Composer's `ValidateCommand`: 2 when there are errors, 1
/// when `--strict` and there are warnings, 0 otherwise, 3 when the manifest is
/// missing. A lock that does not match the manifest is an ERROR by default,
/// because `config.lock` defaults to true and Composer's default is to check it
/// — so a stale lock fails `validate` before it fails `install`.
///
/// What ppkg does not check is said in the output, not left out: the rest of
/// Composer's JSON schema, and its license, version and constraint checks, all of
/// which can change the exit code on their own. `name` and `description`
/// presence are checked, because Composer's strict schema requires them and a
/// missing one is a publish error that counts toward exit 2.
pub fn validate(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    opts: ValidateOptions,
) !u8 {
    prompt.intro("ppkg validate");
    const mname = rootfile.manifestName(env);

    const json_path = try rootfile.manifestPath(allocator, env, root_dir);
    const source = Dir.cwd().readFileAlloc(io, json_path, allocator, .limited(8 * 1024 * 1024)) catch {
        prompt.err(try std.fmt.allocPrint(allocator, "{s} not found.", .{mname}));
        return 3;
    };

    const m_opt = manifest.readRoot(allocator, io, env, root_dir) catch {
        prompt.err(try std.fmt.allocPrint(allocator, "{s} is not valid JSON.", .{mname}));
        return 1;
    };
    const m = m_opt orelse {
        prompt.err(try std.fmt.allocPrint(allocator, "{s} not found.", .{mname}));
        return 3;
    };

    var errors: usize = 0;
    var warnings: usize = 0;

    if (m.name.len > 0 and std.mem.indexOfScalar(u8, m.name, '/') == null) {
        // Composer rejects this while reading the manifest, before any command
        // runs: an exception, exit 1, not a validation error.
        prompt.err("\"name\" must be vendor/package");
        return 1;
    }

    // Composer's strict schema requires `name` and `description` to be PRESENT.
    // Absence is a publish error: valid for simple use, refused by Packagist, and
    // counted in the exit code (ValidateCommand merges publish errors into its
    // errors) unless `--no-check-publish` is given.
    var publish_errors: usize = 0;
    if (!opts.no_check_publish) {
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, source, .{}) catch null;
        const obj: ?std.json.ObjectMap = if (parsed) |p| (if (p == .object) p.object else null) else null;
        for ([_][]const u8{ "name", "description" }) |key| {
            const present = if (obj) |o| o.get(key) != null else false;
            if (present) continue;
            publish_errors += 1;
            prompt.err(try std.fmt.allocPrint(allocator, "{s} : The property {s} is required (publish error)", .{ key, key }));
        }
        errors += publish_errors;
    }

    // An autoload path that does not exist produces no error at install time and
    // a "class not found" much later, which is why it is checked here.
    for ([_]manifest.Autoload{ m.autoload, m.autoload_dev }) |block| {
        for (block.psr4) |rule| {
            if (!std.mem.endsWith(u8, rule.prefix, "\\")) {
                prompt.err(try std.fmt.allocPrint(
                    allocator,
                    "psr-4 prefix \"{s}\" must end with a backslash",
                    .{rule.prefix},
                ));
                errors += 1;
            }
            for (rule.paths) |p| {
                const abs = try std.fs.path.join(allocator, &.{ root_dir, p });
                if (!util.dirExists(Dir.cwd(), io, abs) and !util.fileExists(io, abs)) {
                    prompt.warn(try std.fmt.allocPrint(
                        allocator,
                        "psr-4 \"{s}\" points at {s}, which does not exist",
                        .{ rule.prefix, p },
                    ));
                    warnings += 1;
                }
            }
        }
        for (block.files) |f| {
            const abs = try std.fs.path.join(allocator, &.{ root_dir, f });
            if (!util.fileExists(io, abs)) {
                prompt.err(try std.fmt.allocPrint(
                    allocator,
                    "autoload files entry {s} does not exist — it is required unconditionally at boot",
                    .{f},
                ));
                errors += 1;
            }
        }
    }

    // The lock. Whether it is checked, and so whether its problems are errors
    // or warnings, is Composer's rule: `--check-lock` forces it, `--no-check-lock`
    // stops it, and otherwise `config.lock` decides (default true).
    const config_lock = configLockSetting(allocator, source);
    const check_lock = opts.check_lock or (!opts.no_check_lock and config_lock);

    const lock_path = try rootfile.lockPath(allocator, env, root_dir);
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
            try missingRequirements(allocator, m, lock, &lock_problems);
        }
    } else |_| {
        // No lock: nothing to check it against. Reported, as this package always has.
        warnings += 1;
        prompt.warn(try std.fmt.allocPrint(
            allocator,
            "no {s} — installs will not be reproducible",
            .{lock_name},
        ));
    }

    // Composer counts a lock problem as an error only when the lock is checked;
    // otherwise it is printed as a warning that `--strict` does not count.
    var lock_warnings: usize = 0;
    if (lock_problems.items.len > 0) {
        if (check_lock) {
            errors += lock_problems.items.len;
            prompt.err(try std.fmt.allocPrint(allocator, "{s} is valid but your {s} has some errors", .{ mname, lock_name }));
        } else {
            lock_warnings = lock_problems.items.len;
            prompt.warn(try std.fmt.allocPrint(allocator, "{s} is valid but your {s} has some warnings", .{ mname, lock_name }));
        }
        for (lock_problems.items) |line| {
            if (check_lock) prompt.err(line) else prompt.warn(line);
        }
    }

    // Stated on every run, not only when a flag asks: the checks ppkg does not
    // run are the ones that move Composer's exit code, and a silent pass here
    // would read as "Composer also passes".
    prompt.note("not checked by ppkg: the rest of Composer's JSON schema, its license, version and constraint checks. Any of them can change Composer's exit code.");

    prompt.blank();
    if (errors > 0) {
        prompt.err(try std.fmt.allocPrint(allocator, "{d} error(s), {d} warning(s)", .{ errors, warnings + lock_warnings }));
        return 2;
    }
    if (opts.strict and warnings > 0) {
        prompt.warn(try std.fmt.allocPrint(allocator, "{d} warning(s), failing because of --strict", .{warnings}));
        return 1;
    }
    if (warnings + lock_warnings > 0) {
        prompt.warn(try std.fmt.allocPrint(allocator, "{d} warning(s)", .{warnings + lock_warnings}));
        return 0;
    }
    prompt.ok(try std.fmt.allocPrint(allocator, "{s} is valid.", .{mname}));
    return 0;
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
fn missingRequirements(
    allocator: std.mem.Allocator,
    m: manifest.Manifest,
    lock: lockfile.Lock,
    out: *std.ArrayList([]const u8),
) !void {
    var any_missing = false;
    const sets = [_]struct { deps: []const manifest.Dep, dev: bool, label: []const u8 }{
        .{ .deps = m.require, .dev = false, .label = "Required" },
        .{ .deps = m.require_dev, .dev = true, .label = "Required (in require-dev)" },
    };
    for (sets) |set| {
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
) !u8 {
    prompt.intro("ppkg check-platform-reqs");

    const root = (try manifest.readRoot(allocator, io, env, root_dir)) orelse {
        prompt.err(try std.fmt.allocPrint(allocator, "No {s} here.", .{rootfile.manifestName(env)}));
        return 1;
    };

    const plat = platform_mod.detect(allocator, io, env, php_bin, root.config_platform) catch {
        prompt.err(try std.fmt.allocPrint(
            allocator,
            "Could not ask '{s}' about itself. Set config.platform in the manifest, or point at a real interpreter.",
            .{php_bin},
        ));
        return 1;
    };

    if (plat.versionOf("php")) |php| {
        prompt.item("php", try std.fmt.allocPrint(allocator, "{s}{s}", .{
            php.pretty,
            if (php.overridden) "  (from config.platform)" else "",
        }));
    }
    prompt.item("extensions", try std.fmt.allocPrint(allocator, "{d} loaded", .{countExt(plat)}));
    prompt.blank();

    // Root requirements first, then every installed package's — reported
    // together, because the machine either satisfies the tree or it does not.
    var sources: std.ArrayList(struct { who: []const u8, deps: []const manifest.Dep }) = .empty;
    try sources.append(allocator, .{ .who = "__root__", .deps = root.require });
    try sources.append(allocator, .{ .who = "__root__", .deps = root.require_dev });

    const installed = load(allocator, io, env, root_dir) catch &[_]Installed{};
    for (installed) |pkg| {
        try sources.append(allocator, .{ .who = pkg.name, .deps = pkg.requires });
    }

    var ok_count: usize = 0;
    var provided_count: usize = 0;
    var ignored_count: usize = 0;
    var failures: usize = 0;
    var unchecked: usize = 0;

    // Report each distinct platform package once, the way Composer does. The
    // same `ext-mbstring` required by nine packages is one fact about this
    // machine, and printing it nine times buries the one that fails.
    var seen: std.ArrayList([]const u8) = .empty;

    for (sources.items) |src| {
        for (src.deps) |dep| {
            // Composer's platform regex, not `Dep.isPlatform`: that is a prefix test,
            // and it reads `php-http/client-common` as the php platform package.
            if (!isPlatformName(dep.name)) continue;
            if (util.contains(seen.items, dep.name)) continue;

            // A polyfill's `provide` settles it before the runtime is asked.
            // Composer prints this as "success provided by <package>", and
            // without it a machine missing an extension it does not need would
            // be told to go and install it.
            if (providerOf(allocator, installed, dep)) |who| {
                try seen.append(allocator, dep.name);
                provided_count += 1;
                prompt.muted(try std.fmt.allocPrint(
                    allocator,
                    "{s} {s} — provided by {s}",
                    .{ dep.name, dep.constraint, who },
                ));
                continue;
            }

            try seen.append(allocator, dep.name);
            switch (plat.checkWith(allocator, dep, ignore)) {
                .satisfied => ok_count += 1,
                .ignored => {
                    ignored_count += 1;
                    prompt.muted(try std.fmt.allocPrint(
                        allocator,
                        "{s} {s} — ignored (--ignore-platform-req)",
                        .{ dep.name, dep.constraint },
                    ));
                },
                .unmodelled => {
                    unchecked += 1;
                    prompt.warn(try std.fmt.allocPrint(
                        allocator,
                        "{s} requires {s} {s} — not checked: no interpreter answered, so this machine was never inspected",
                        .{ src.who, dep.name, dep.constraint },
                    ));
                },
                .missing => {
                    failures += 1;
                    prompt.err(try std.fmt.allocPrint(
                        allocator,
                        "{s} requires {s} {s} — NOT PRESENT",
                        .{ src.who, dep.name, dep.constraint },
                    ));
                },
                .conflict => |c| {
                    failures += 1;
                    prompt.err(try std.fmt.allocPrint(
                        allocator,
                        "{s} requires {s} {s} — this machine has {s}",
                        .{ src.who, dep.name, dep.constraint, c.have },
                    ));
                },
            }
        }
    }

    prompt.blank();
    prompt.item("satisfied", try std.fmt.allocPrint(allocator, "{d}", .{ok_count}));
    if (provided_count > 0) {
        prompt.item("provided by a package", try std.fmt.allocPrint(allocator, "{d}", .{provided_count}));
    }
    if (unchecked > 0) {
        prompt.item("not checked", try std.fmt.allocPrint(allocator, "{d}  (no interpreter answered)", .{unchecked}));
    }
    if (ignored_count > 0) {
        prompt.item("ignored", try std.fmt.allocPrint(allocator, "{d}  (--ignore-platform-req)", .{ignored_count}));
    }
    if (failures > 0) {
        prompt.item("failing", try std.fmt.allocPrint(allocator, "{d}", .{failures}));
        prompt.outro("this machine does not satisfy every requirement");
        return 1;
    }

    // Said differently when some were waived: "every requirement is satisfied"
    // would be a claim about checks that were never made.
    prompt.outro(if (ignored_count > 0)
        "every requirement that was checked is satisfied"
    else
        "every platform requirement is satisfied");
    return 0;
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
    try missingRequirements(a, m, lock, &out);
    try testing.expectEqual(@as(usize, 0), out.items.len);

    // The same dev package, required by `require`, is not in the lock's
    // production set: Composer reports it as not present.
    const m2: manifest.Manifest = .{ .require = &.{.{ .name = "vendor/dev", .constraint = "^1.0" }} };
    var out2: std.ArrayList([]const u8) = .empty;
    try missingRequirements(a, m2, lock, &out2);
    // One line for the package, then the two-line "merged or edited" advice.
    try testing.expectEqual(@as(usize, 3), out2.items.len);
    try testing.expectEqualStrings("- Required package \"vendor/dev\" is not present in the lock file.", out2.items[0]);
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
    try missingRequirements(a, m, lock, &out);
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
    try missingRequirements(a, m, lock, &out);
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
    try missingRequirements(a, m, lock, &out);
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
