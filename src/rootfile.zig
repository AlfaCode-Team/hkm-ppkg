//! Which file is the root manifest, and which file is its lock.
//!
//! Composer's root manifest is not always `composer.json`: `$COMPOSER` names
//! it, and the lock file's name is then DERIVED from that name rather than
//! being configurable in its own right. Both rules are ports of
//! `Composer\Factory::getComposerFile` and `Composer\Factory::getLockFile`.
//!
//! This is its own file because the distinction it draws is the one that is
//! easy to lose: **`$COMPOSER` renames the ROOT manifest and nothing else.** A
//! dependency's own manifest is `composer.json` wherever it came from — a path
//! repository, an unpacked dist, a blob read out of a git tree — because that
//! is the name its author wrote, and the root project's environment has no say
//! in it. Honouring `$COMPOSER` there would send `ppkg` looking for
//! `composer-ci.json` inside every dependency and finding nothing.
//!
//! So readers of a manifest say which of the two they mean at the call site:
//! `manifest.readRoot` takes an environment, `manifest.read` does not.

const std = @import("std");
const util = @import("util.zig");

const Io = std.Io;
const Dir = std.Io.Dir;
const EnvMap = std.process.Environ.Map;

/// What the root manifest is called when `$COMPOSER` says nothing.
///
/// Composer's default is the string `'./composer.json'`; the `./` only ever
/// mattered to PHP's include path and is dropped here, as it is from a value
/// the variable supplies.
pub const default_manifest = "composer.json";

/// The lock that pairs with `default_manifest`.
pub const default_lock = "composer.lock";

/// The characters PHP's `trim()` removes by default. `getComposerFile` trims
/// the variable with exactly this set, so a `COMPOSER=$'composer.json\n'` from
/// a shell that kept the newline names the same file to Composer — and has to
/// name the same file here.
const php_space = " \t\n\r\x00\x0B";

/// The ROOT manifest's name, from `$COMPOSER`.
///
/// Returned as a borrowed slice of the environment, so it lives as long as the
/// map does. A value that trims to nothing is Composer's "left unset".
pub fn manifestName(env: ?*EnvMap) []const u8 {
    const e = env orelse return default_manifest;
    const raw = e.get("COMPOSER") orelse return default_manifest;
    const trimmed = std.mem.trim(u8, raw, php_space);
    if (trimmed.len == 0) return default_manifest;
    // `./composer.json` and `composer.json` are the same file; carrying the
    // prefix through would only show up in messages, misspelt.
    if (std.mem.startsWith(u8, trimmed, "./")) {
        const rest = trimmed[2..];
        return if (rest.len == 0) default_manifest else rest;
    }
    return trimmed;
}

/// The lock name that pairs with a manifest name.
///
/// `Factory::getLockFile`: a `.json` extension is replaced with `.lock`, and
/// anything else gets `.lock` appended — so `composer-ci.json` locks to
/// `composer-ci.lock`, while `manifest.yml` locks to `manifest.yml.lock`. The
/// extension test is case-sensitive in PHP (`"json" === pathinfo(...)`), which
/// is why `Project.JSON` takes the appending branch here too.
pub fn lockNameFor(allocator: std.mem.Allocator, manifest_name: []const u8) ![]const u8 {
    if (std.mem.endsWith(u8, manifest_name, ".json")) {
        return std.fmt.allocPrint(allocator, "{s}lock", .{manifest_name[0 .. manifest_name.len - 4]});
    }
    return std.fmt.allocPrint(allocator, "{s}.lock", .{manifest_name});
}

/// The ROOT lock's name, from `$COMPOSER`.
///
/// The result is NOT always owned: the common case returns the `default_lock`
/// literal. Callers in this package allocate from an arena, so none of them
/// free it; a caller that does not must not either.
pub fn lockName(allocator: std.mem.Allocator, env: ?*EnvMap) ![]const u8 {
    const name = manifestName(env);
    if (std.mem.eql(u8, name, default_manifest)) return default_lock;
    return lockNameFor(allocator, name);
}

/// The root manifest's path, for a project rooted at `root_dir`.
///
/// An absolute `$COMPOSER` is used as it stands, and `root_dir` is ignored.
/// That is not a shortcut: Composer resolves the value against the process's
/// working directory, `root_dir` is this package's equivalent of that
/// directory — `ppkg install ../other` is `composer --working-dir ../other`,
/// which chdirs before the variable is read — and an absolute path is
/// unaffected by a working directory either way. A value with a directory
/// component in it (`config/ci.json`) therefore joins, like Composer's own
/// `$dir.'/'.Factory::getComposerFile()`.
pub fn manifestPath(
    allocator: std.mem.Allocator,
    env: ?*EnvMap,
    root_dir: []const u8,
) ![]const u8 {
    const name = manifestName(env);
    if (std.fs.path.isAbsolute(name)) return name;
    return std.fs.path.join(allocator, &.{ root_dir, name });
}

/// The root lock's path, for a project rooted at `root_dir`.
pub fn lockPath(
    allocator: std.mem.Allocator,
    env: ?*EnvMap,
    root_dir: []const u8,
) ![]const u8 {
    const manifest_name = manifestName(env);
    if (std.mem.eql(u8, manifest_name, default_manifest)) {
        return std.fs.path.join(allocator, &.{ root_dir, default_lock });
    }
    const name = try lockNameFor(allocator, manifest_name);
    if (std.fs.path.isAbsolute(name)) return name;
    // Freed because it is always owned on this branch — `lockNameFor` only
    // ever allocates — and because the join below copies it.
    defer allocator.free(name);
    return std.fs.path.join(allocator, &.{ root_dir, name });
}

/// True when `$COMPOSER` names a directory rather than a file.
///
/// Composer refuses outright, from `getComposerFile` itself, so the refusal
/// reaches every command before any of them can act. It is worth refusing
/// rather than letting the read fail: `COMPOSER=config` against a project with
/// a `config/` directory would otherwise report "no manifest here" on a
/// project whose manifest is sitting next to it, and the variable is the one
/// thing a reader of that message would not think to check.
pub fn namesDirectory(
    allocator: std.mem.Allocator,
    io: Io,
    env: ?*EnvMap,
    root_dir: []const u8,
) bool {
    const e = env orelse return false;
    if (e.get("COMPOSER") == null) return false;
    const path = manifestPath(allocator, env, root_dir) catch return false;
    return util.dirExists(Dir.cwd(), io, path);
}

/// Composer's own wording for that refusal, with the value quoted back.
pub fn directoryRefusal(allocator: std.mem.Allocator, env: ?*EnvMap) []const u8 {
    const name = manifestName(env);
    return std.fmt.allocPrint(
        allocator,
        "The COMPOSER environment variable is set to {s}, which is a directory. " ++
            "It must name a manifest file, or be left unset.",
        .{name},
    ) catch "The COMPOSER environment variable names a directory, not a manifest file.";
}

// ── tests ─────────────────────────────────────────────────────────────────────

const testing = std.testing;

/// An `EnvMap` holding one key, for the tests below.
fn envWith(allocator: std.mem.Allocator, value: ?[]const u8) !EnvMap {
    var e: EnvMap = .init(allocator);
    if (value) |v| try e.put("COMPOSER", v);
    return e;
}

test "an unset COMPOSER leaves both names at composer.json / composer.lock" {
    const a = testing.allocator;
    var e = try envWith(a, null);
    defer e.deinit();

    try testing.expectEqualStrings("composer.json", manifestName(&e));
    try testing.expectEqualStrings("composer.lock", try lockName(a, &e));
    // And a null environment — the library is embeddable, and a host that has
    // no environment to offer must not get a different manifest name.
    try testing.expectEqualStrings("composer.json", manifestName(null));
}

test "COMPOSER names the root manifest, and the lock follows from it" {
    const a = testing.allocator;
    var e = try envWith(a, "composer-ci.json");
    defer e.deinit();

    try testing.expectEqualStrings("composer-ci.json", manifestName(&e));
    const lock = try lockName(a, &e);
    defer a.free(lock);
    try testing.expectEqualStrings("composer-ci.lock", lock);
}

test "a value that trims to nothing is the same as unset" {
    const a = testing.allocator;
    inline for (.{ "", "   ", "\n", " \t\r\n" }) |v| {
        var e = try envWith(a, v);
        defer e.deinit();
        try testing.expectEqualStrings("composer.json", manifestName(&e));
    }
}

test "surrounding whitespace is trimmed, as PHP's trim() does" {
    const a = testing.allocator;
    var e = try envWith(a, "  composer-ci.json\n");
    defer e.deinit();
    try testing.expectEqualStrings("composer-ci.json", manifestName(&e));
}

test "a ./ prefix is dropped — it names the same file" {
    const a = testing.allocator;
    var e = try envWith(a, "./composer-ci.json");
    defer e.deinit();
    try testing.expectEqualStrings("composer-ci.json", manifestName(&e));
}

test "getLockFile: .json is replaced, anything else is appended to" {
    const a = testing.allocator;
    const cases = .{
        .{ "composer.json", "composer.lock" },
        .{ "composer-ci.json", "composer-ci.lock" },
        .{ "config/ci.json", "config/ci.lock" },
        // Not a `.json` extension, so Composer appends. A reader who expects
        // `project.lock` here is reading the wrong rule.
        .{ "project.yml", "project.yml.lock" },
        .{ "manifest", "manifest.lock" },
        // PHP compares the extension case-sensitively against "json".
        .{ "Project.JSON", "Project.JSON.lock" },
        // pathinfo('.json') reports the extension as json, so this collapses.
        .{ ".json", ".lock" },
    };
    inline for (cases) |c| {
        const got = try lockNameFor(a, c[0]);
        defer a.free(got);
        try testing.expectEqualStrings(c[1], got);
    }
}

test "a relative value joins the project root; an absolute one does not" {
    const a = testing.allocator;
    {
        var e = try envWith(a, "composer-ci.json");
        defer e.deinit();
        const p = try manifestPath(a, &e, "/srv/app");
        defer a.free(p);
        try testing.expectEqualStrings("/srv/app/composer-ci.json", p);

        const l = try lockPath(a, &e, "/srv/app");
        defer a.free(l);
        try testing.expectEqualStrings("/srv/app/composer-ci.lock", l);
    }
    {
        var e = try envWith(a, "/etc/hkm/ci.json");
        defer e.deinit();
        const p = try manifestPath(a, &e, "/srv/app");
        try testing.expectEqualStrings("/etc/hkm/ci.json", p);

        const l = try lockPath(a, &e, "/srv/app");
        defer a.free(l);
        try testing.expectEqualStrings("/etc/hkm/ci.lock", l);
    }
}
