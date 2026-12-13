//! Composer PLUGINS — what is installed, whether the project allowed it, and
//! whether the shim can serve it.
//!
//! ## The position, stated once
//!
//! Composer plugins are PHP classes that Composer instantiates and hands its own
//! object graph to: `Composer\Composer`, `InstallationManager`,
//! `RepositoryManager`, `IOInterface`, `EventDispatcher`, and the package model
//! underneath all of them. A plugin then calls whatever it likes on that graph.
//!
//! Running one therefore means providing that graph. There are two ways:
//!
//!   * depend on `composer/composer` itself and build a real graph — which
//!     makes a Composer replacement require Composer;
//!   * ship a PHP shim implementing the subset each plugin happens to use —
//!     which works until a plugin touches a method the shim does not have, and
//!     then fails PART WAY THROUGH, having already written some of its output.
//!     A plugin that half-ran is worse than one that did not run: the tree
//!     looks finished and is not.
//!
//! This package takes the second route and spends its effort on that failure
//! mode. The shim is under `src/res/plugin/shim/`, the host that loads it is
//! `host.php`, and every question only ppkg can answer goes back over the bridge
//! in `bridge.zig` rather than being answered in PHP. Any member the shim does
//! not implement throws `Ppkg\UnsupportedApi` naming itself.
//!
//! That still leaves the half-run problem, because an exception thrown on the
//! two hundredth call is an exception thrown too late. So nothing runs until a
//! PREFLIGHT pass has tokenised the plugin's whole source and `judge` (below)
//! has checked every class and member it reaches against the shim's generated
//! manifest. A plugin that would reach something unsupported is refused BEFORE
//! the install begins, by name, with the member named too.
//!
//! This file is the bookkeeping for that: it reads what is installed, applies
//! `config.allow-plugins`, and answers whether the shim covers it. It names
//! every plugin and says what that specific plugin would have done, so a reader
//! can decide whether a refusal matters instead of discovering it from a missing
//! file three commands later.
//!
//! ## The one exception
//!
//! `composer/installers` decides where packages GO, and a wrong location is not
//! a missing extra — it is a broken tree. Its root-package mechanism,
//! `extra.installer-paths`, is pure data and IS implemented, natively, in
//! `installers.zig`. Its built-in framework table is not, and a project that
//! relies on that is told so.

const std = @import("std");
const manifest = @import("manifest.zig");

pub const Plugin = struct {
    name: []const u8,
    /// `extra.class` — the entry point Composer would instantiate.
    class: []const u8,
    /// The three-valued answer Composer gives (`PluginManager::isPluginAllowed`).
    permission: Permission,
    /// `permission == .allowed`. Kept as a plain bool because compat.zig reads
    /// it; a `.blocked` plugin is NOT represented by `false` alone — see
    /// `Permission.blocked`.
    allowed: bool,
    /// What this plugin does, when it is one this package recognises.
    effect: []const u8 = "",
};

/// What Composer does with one plugin, read from `isPluginAllowed` in 2.11.2.
pub const Permission = enum {
    /// A rule matched with `true`. The plugin is loaded.
    allowed,
    /// A rule matched with `false`, the hardcoded deny for
    /// `composer/package-versions-deprecated`, or the plugin declares
    /// `extra.plugin-optional: true`. Composer skips it silently and the run
    /// succeeds.
    denied,
    /// No rule matched, non-interactively. Composer throws
    /// `PluginBlockedException` and the WHOLE run exits 1. Packages installed
    /// before the plugin are already on disk, so the tree is partial.
    blocked,
};

/// `config.allow-plugins` as Composer parses it (`parseAllowedPlugins`).
pub const AllowRules = union(enum) {
    /// Absent, or not an object/bool: no rules at all.
    none,
    /// `"allow-plugins": true|false`, which Composer stores as the `{}` rule.
    all: bool,
    /// The object form. Iterated in declaration order; the first match wins.
    map: std.json.ObjectMap,
};

/// Every installed package of type `composer-plugin`, reading each one's
/// `extra.plugin-optional` off the manifest it was parsed from.
///
/// This used to pass no optional flags at all, which made every unmatched
/// plugin `.blocked` — including the ones Composer skips quietly. The flag is a
/// field on `Manifest` for that reason: it decides between a quiet skip and a
/// failed run, so it cannot be something a caller remembers to supply.
pub fn discover(
    allocator: std.mem.Allocator,
    installed: []const manifest.Manifest,
    root_json: std.json.Value,
) ![]const Plugin {
    const flags = try allocator.alloc(bool, installed.len);
    for (installed, 0..) |pkg, i| flags[i] = pkg.plugin_optional;
    return discoverOptional(allocator, installed, root_json, flags);
}

/// Every installed package of type `composer-plugin`.
///
/// `optional[i]` is true when `installed[i]` declares `extra.plugin-optional`
/// with the boolean `true` (Composer compares with `===`, so the string
/// `"true"` does not count). A shorter slice means false for the rest. The
/// manifest does not carry `extra`, so callers that have read it from the
/// package's composer.json pass it here.
pub fn discoverOptional(
    allocator: std.mem.Allocator,
    installed: []const manifest.Manifest,
    root_json: std.json.Value,
    optional: []const bool,
) ![]const Plugin {
    var out: std.ArrayList(Plugin) = .empty;
    const rules = allowRules(root_json);

    for (installed, 0..) |pkg, i| {
        if (!std.mem.eql(u8, pkg.kind, "composer-plugin")) continue;
        const opt = i < optional.len and optional[i];
        const perm = permissionOf(rules, pkg.name, opt);
        try out.append(allocator, .{
            .name = pkg.name,
            .class = pkg.plugin_class,
            .permission = perm,
            .allowed = perm == .allowed,
            .effect = effectOf(pkg.name),
        });
    }
    return out.toOwnedSlice(allocator);
}

/// `config.allow-plugins`, as declared.
pub fn allowRules(root_json: std.json.Value) AllowRules {
    if (root_json != .object) return .none;
    const config = root_json.object.get("config") orelse return .none;
    if (config != .object) return .none;
    const allow = config.object.get("allow-plugins") orelse return .none;
    return switch (allow) {
        .object => |o| .{ .map = o },
        .bool => |b| .{ .all = b },
        else => .none,
    };
}

/// Composer's decision order, verbatim from `isPluginAllowed` (2.11.2):
///
///   1. the rules loop — FIRST match wins, in declaration order; `true` allows,
///      anything else (including `false`) denies;
///   2. the hardcoded deny for `composer/package-versions-deprecated`;
///   3. non-interactive, no match: `plugin-optional` skips it, otherwise it is
///      blocked and the run fails.
///
/// Measured: with no `allow-plugins` key, and with `"allow-plugins": {}`,
/// `composer install --no-interaction` exits 1 with PluginBlockedException.
pub fn permissionOf(rules: AllowRules, name: []const u8, optional: bool) Permission {
    switch (rules) {
        .none => {},
        // Composer's `{}` rule matches every name, so the hardcoded deny below
        // is never reached under `true`.
        .all => |b| return if (b) .allowed else .denied,
        .map => |m| {
            var it = m.iterator();
            while (it.next()) |e| {
                if (!wildcardMatch(e.key_ptr.*, name)) continue;
                // `$allow === true`: only the boolean true allows.
                return switch (e.value_ptr.*) {
                    .bool => |b| if (b) .allowed else .denied,
                    else => .denied,
                };
            }
        },
    }
    if (std.mem.eql(u8, name, "composer/package-versions-deprecated")) return .denied;
    if (optional) return .denied;
    return .blocked;
}

/// `allow-plugins` keys are Composer patterns: `preg_quote` the pattern, turn
/// each `\*` into `.*`, anchor it, match case-insensitively
/// (`BasePackage::packageNameToRegexp`). So every `*` is a wildcard, every other
/// character is literal (a `.` is a dot), and `PHPStan/*` matches
/// `phpstan/extension-installer`.
pub fn wildcardMatch(pattern: []const u8, name: []const u8) bool {
    return globFrom(pattern, 0, name, 0);
}

fn globFrom(p: []const u8, pi: usize, n: []const u8, ni: usize) bool {
    var pj = pi;
    var nj = ni;
    while (true) {
        if (pj == p.len) return nj == n.len;
        if (p[pj] == '*') {
            var k = pj;
            while (k < p.len and p[k] == '*') k += 1;
            if (k == p.len) return true;
            var j = nj;
            while (j <= n.len) : (j += 1) {
                if (globFrom(p, k, n, j)) return true;
            }
            return false;
        }
        if (nj == n.len) return false;
        if (std.ascii.toLower(p[pj]) != std.ascii.toLower(n[nj])) return false;
        pj += 1;
        nj += 1;
    }
}

/// What a plugin does, for the plugins whose effect is worth naming.
///
/// Deliberately short and specific. "Plugins are not loaded" tells a reader
/// nothing they can act on; "phpstan/extension-installer generates
/// GeneratedConfig.php, so phpstan will not auto-register extensions" tells
/// them exactly what to do instead.
pub fn effectOf(name: []const u8) []const u8 {
    const table = [_]struct { []const u8, []const u8 }{
        .{
            "composer/installers",
            "places packages outside vendor/ by framework type. The root-package mechanism (extra.installer-paths) IS implemented here; its built-in per-framework table is not.",
        },
        .{
            "phpstan/extension-installer",
            "generates vendor/phpstan/extension-installer/src/GeneratedConfig.php. Without it phpstan will not auto-register extensions — list them in phpstan.neon instead.",
        },
        .{
            "infection/extension-installer",
            "generates vendor/infection/extension-installer/src/GeneratedExtensionsConfig.php. Without it infection loads no extensions.",
        },
        .{
            "php-http/discovery",
            "pins a PSR-18 client and injects a generated discovery strategy. Without it discovery falls back to runtime probing, which still works when a client is installed.",
        },
        .{
            "dealerdirect/phpcodesniffer-composer-installer",
            "registers installed coding standards with phpcs. Without it, pass --standard with a path.",
        },
        .{
            "cweagans/composer-patches",
            "applies patch files to installed packages. Without it the packages are UNPATCHED — the one effect here whose absence is silent and material.",
        },
        .{
            "symfony/flex",
            "runs recipes: writes config, .env entries and bundles.php. Without it a new dependency is installed but not wired in.",
        },
    };
    for (table) |e| {
        if (std.mem.eql(u8, name, e[0])) return e[1];
    }
    return "";
}

// ── preflight: what a plugin needs from the shim, decided before it runs ──────
//
// `preflight.php` statically reads a plugin's source and reports the `Composer\*`
// classes, members, constants and hierarchy it references, and every reference it
// could not resolve. `judge` compares that surface with what the shim declares.
//
// A plugin is runnable only when EVERYTHING it needs is declared AND nothing it
// does is unresolved. An unresolved call is "not known to be supported", so it
// refuses the plugin by name, exactly as a missing method does. Nothing here
// executes plugin code: the scan is tokenizer-only and runs before any side effect.

const Io = std.Io;
const EnvMap = std.process.Environ.Map;
const util = @import("util.zig");

/// `preflight.php`, embedded. Its script goes on stdin, as `platform.zig` sends
/// `probe.php`, so nothing is written to disk and there is no temp file to clean up.
pub const preflight_source = @embedFile("res/plugin/preflight.php");

pub const Error = error{
    /// The interpreter could not be started, or exited non-zero.
    PreflightFailed,
    /// The output was not the contract's JSON. This is a refusal, never "no surface".
    MalformedPreflight,
} || std.mem.Allocator.Error;

/// One `Composer\*` class the plugin references. `known` is false when Composer
/// 2.11.2's own source (the embedded table) does not declare it.
pub const ClassNeed = struct {
    name: []const u8,
    known: bool,
};

/// A method or constant read off a Composer class (or a class in the table).
pub const MemberNeed = struct {
    kind: []const u8,
    on: []const u8,
    name: []const u8,
    known: bool,
};

/// A reference the scanner could not resolve.
///
/// Not automatically a refusal — see `unresolvedVerdict`. Most of these are a
/// method call on a local variable whose class the tokenizer cannot infer
/// (`$package->getName()` inside a `foreach` over `getPackages()`), and
/// refusing on them refused every real plugin in existence.
pub const Unresolved = struct {
    kind: []const u8,
    expr: []const u8,
    member: ?[]const u8,
    file: []const u8,
    line: i64,
    reason: []const u8,
};

/// `extends` or `implements` a Composer type, from a class the plugin declares.
pub const Link = struct {
    target: []const u8,
    by: []const u8,
};

pub const EntryPoint = struct {
    class: []const u8,
    found: bool,
};

/// What one plugin needs, as `preflight.php` reported it.
pub const PluginSurface = struct {
    path: []const u8,
    name: ?[]const u8,
    /// Set when the plugin could not be scanned at all. Never runnable.
    scan_error: ?[]const u8,
    /// `autoload` (what Composer loads) or `all` (the package declares no autoload).
    scope: []const u8,
    /// `extra.plugin-optional === true` in the plugin's composer.json. Composer then
    /// skips a plugin with no matching allow rule instead of blocking it.
    plugin_optional: bool,
    entry_points: []const EntryPoint,
    classes: []const ClassNeed,
    extends: []const Link,
    implements: []const Link,
    members: []const MemberNeed,
    unresolved: []const Unresolved,
    /// Unresolved references found OUTSIDE the autoload scope. Counted as refusals:
    /// a file Composer does not load can still be `require`d by hand.
    outside_unresolved: []const Unresolved,
};

fn objOf(v: std.json.Value) ?std.json.ObjectMap {
    return switch (v) {
        .object => |o| o,
        else => null,
    };
}

fn arrOf(v: std.json.Value) ?[]const std.json.Value {
    return switch (v) {
        .array => |a| a.items,
        else => null,
    };
}

fn strOf(v: std.json.Value) ?[]const u8 {
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

fn req(o: std.json.ObjectMap, key: []const u8) Error!std.json.Value {
    return o.get(key) orelse error.MalformedPreflight;
}

fn reqStr(o: std.json.ObjectMap, key: []const u8) Error![]const u8 {
    return strOf(try req(o, key)) orelse error.MalformedPreflight;
}

fn reqBool(o: std.json.ObjectMap, key: []const u8) Error!bool {
    return switch (try req(o, key)) {
        .bool => |b| b,
        else => error.MalformedPreflight,
    };
}

fn reqArr(o: std.json.ObjectMap, key: []const u8) Error![]const std.json.Value {
    return arrOf(try req(o, key)) orelse error.MalformedPreflight;
}

fn optStr(o: std.json.ObjectMap, key: []const u8) Error!?[]const u8 {
    const v = o.get(key) orelse return null;
    return switch (v) {
        .null => null,
        else => strOf(v) orelse error.MalformedPreflight,
    };
}

/// Parse the contract JSON (`preflight.php`'s stdout) into one surface per plugin.
pub fn parseReport(a: std.mem.Allocator, json: []const u8) Error![]const PluginSurface {
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, json, .{}) catch return error.MalformedPreflight;
    const top = objOf(root) orelse return error.MalformedPreflight;
    if (!std.mem.eql(u8, try reqStr(top, "contract"), "ppkg.preflight/1")) return error.MalformedPreflight;
    var out: std.ArrayList(PluginSurface) = .empty;
    for (try reqArr(top, "plugins")) |pv| {
        try out.append(a, try parsePlugin(a, objOf(pv) orelse return error.MalformedPreflight));
    }
    return out.toOwnedSlice(a);
}

fn parsePlugin(a: std.mem.Allocator, o: std.json.ObjectMap) Error!PluginSurface {
    var entries: std.ArrayList(EntryPoint) = .empty;
    for (try reqArr(o, "entry_points")) |ev| {
        const e = objOf(ev) orelse return error.MalformedPreflight;
        try entries.append(a, .{ .class = try reqStr(e, "class"), .found = try reqBool(e, "found") });
    }

    var classes: std.ArrayList(ClassNeed) = .empty;
    for (try reqArr(o, "classes")) |cv| {
        const c = objOf(cv) orelse return error.MalformedPreflight;
        try classes.append(a, .{ .name = try reqStr(c, "name"), .known = try reqBool(c, "known") });
    }

    var extends: std.ArrayList(Link) = .empty;
    for (try reqArr(o, "extends")) |lv| {
        const l = objOf(lv) orelse return error.MalformedPreflight;
        try extends.append(a, .{ .target = try reqStr(l, "class"), .by = try reqStr(l, "by") });
    }

    var implements: std.ArrayList(Link) = .empty;
    for (try reqArr(o, "implements")) |lv| {
        const l = objOf(lv) orelse return error.MalformedPreflight;
        try implements.append(a, .{ .target = try reqStr(l, "interface"), .by = try reqStr(l, "by") });
    }

    var members: std.ArrayList(MemberNeed) = .empty;
    for (try reqArr(o, "members")) |mv| {
        const m = objOf(mv) orelse return error.MalformedPreflight;
        try members.append(a, .{
            .kind = try reqStr(m, "kind"),
            .on = try reqStr(m, "on"),
            .name = try reqStr(m, "name"),
            .known = try reqBool(m, "known"),
        });
    }

    const unresolved = try parseUnresolved(a, try reqArr(o, "unresolved"));
    const outside = objOf(try req(o, "outside_autoload")) orelse return error.MalformedPreflight;
    const outside_unresolved = try parseUnresolved(a, try reqArr(outside, "unresolved"));

    return .{
        .path = try reqStr(o, "path"),
        .name = try optStr(o, "name"),
        .scan_error = try optStr(o, "error"),
        .scope = try reqStr(o, "scope"),
        .plugin_optional = try reqBool(o, "plugin_optional"),
        .entry_points = try entries.toOwnedSlice(a),
        .classes = try classes.toOwnedSlice(a),
        .extends = try extends.toOwnedSlice(a),
        .implements = try implements.toOwnedSlice(a),
        .members = try members.toOwnedSlice(a),
        .unresolved = unresolved,
        .outside_unresolved = outside_unresolved,
    };
}

fn parseUnresolved(a: std.mem.Allocator, items: []const std.json.Value) Error![]const Unresolved {
    var out: std.ArrayList(Unresolved) = .empty;
    for (items) |uv| {
        const u = objOf(uv) orelse return error.MalformedPreflight;
        const line = switch (try req(u, "line")) {
            .integer => |n| n,
            else => return error.MalformedPreflight,
        };
        try out.append(a, .{
            .kind = try reqStr(u, "kind"),
            .expr = try reqStr(u, "expr"),
            .member = try optStr(u, "member"),
            .file = try reqStr(u, "file"),
            .line = line,
            .reason = try reqStr(u, "reason"),
        });
    }
    return out.toOwnedSlice(a);
}

/// Run `preflight.php` over the given package directories. The script is sent on
/// stdin; the directories are arguments after `--`. The result is parsed, never
/// returned raw.
pub fn runPreflight(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    php_bin: []const u8,
    dirs: []const []const u8,
) Error![]const PluginSurface {
    const argv = try allocator.alloc([]const u8, dirs.len + 2);
    argv[0] = php_bin;
    argv[1] = "--";
    @memcpy(argv[2..], dirs);

    var child = std.process.spawn(io, .{
        .argv = argv,
        .environ_map = env,
        .stdin = .pipe,
        .stdout = .pipe,
        // The scan's diagnostics are not the user's to relay; a failure is a
        // non-zero exit, which is reported as one.
        .stderr = .ignore,
    }) catch return error.PreflightFailed;

    if (child.stdin) |f| {
        var buf: [4096]u8 = undefined;
        var writer = f.writer(io, &buf);
        writer.interface.writeAll(preflight_source) catch {};
        writer.interface.flush() catch {};
        f.close(io);
        child.stdin = null;
    }

    // Read to EOF before waiting, for the same reason probe does: a child that
    // fills the pipe while the parent waits on it is a deadlock.
    var out: std.ArrayList(u8) = .empty;
    if (child.stdout) |f| {
        var buf: [4096]u8 = undefined;
        var reader = f.reader(io, &buf);
        while (true) {
            const chunk = reader.interface.peekGreedy(1) catch break;
            try out.appendSlice(allocator, chunk);
            reader.interface.toss(chunk.len);
        }
    }

    const term = child.wait(io) catch return error.PreflightFailed;
    switch (term) {
        .exited => |c| if (c != 0) return error.PreflightFailed,
        else => return error.PreflightFailed,
    }
    return parseReport(allocator, try out.toOwnedSlice(allocator));
}

/// The package directory of each plugin: `<vendor>/<name>`.
pub fn pluginDirs(allocator: std.mem.Allocator, vendor: []const u8, plugins: []const Plugin) Error![]const []const u8 {
    const out = try allocator.alloc([]const u8, plugins.len);
    for (plugins, 0..) |p, i| {
        out[i] = try std.fs.path.join(allocator, &.{ vendor, p.name });
    }
    return out;
}

// ── the supported-surface manifest ───────────────────────────────────────────

pub const Kind = enum { class, interface, trait };

/// One class the shim provides, and what kind of thing it is. A plugin that
/// `extends` a Composer type needs that type to be a class, not an interface.
pub const Declared = struct {
    name: []const u8,
    kind: Kind = .class,
};

pub const Manifest = struct {
    classes: []const Declared = &.{},
    /// "Class::method". Matched case-insensitively, as PHP matches names.
    methods: []const []const u8 = &.{},
    /// "Class::CONSTANT".
    constants: []const []const u8 = &.{},
    /// "Class::method" for every member the shim DECLARES as a refusal — a body
    /// that is nothing but `throw new UnsupportedApi`.
    ///
    /// Read rather than ignored because it answers a question `methods` cannot:
    /// a call whose receiver the scanner could not type is safe when some class
    /// implements that name, and is a certain failure when every class that
    /// declares it throws. Without this the two were indistinguishable.
    refused: []const []const u8 = &.{},
};

/// WHAT THE SHIM IMPLEMENTS. One line per entry; add a class or a method here
/// when the shim provides it. Empty until the shim exists, so every plugin is
/// refused by name until it is declared.
///
///   .{ .name = "Composer\\Composer" },                       // a class
///   .{ .name = "Composer\\Plugin\\PluginInterface", .kind = .interface },
/// What the shim implements, GENERATED from the shim by `res/plugin/manifest.php`.
///
/// Generated, not written, and the distinction is the whole point. This table
/// decides whether a plugin is allowed to run; a hand-maintained copy would
/// drift from `res/plugin/shim/`, and it would drift in the worst direction —
/// saying a member is supported when it is not, which is exactly the
/// "fails part way through" outcome the preflight exists to prevent.
/// `"the shim manifest is not stale"` below fails the suite if the two differ.
///
/// A method counts as supported only when the shim declares it AND the
/// declaration does not throw `Ppkg\UnsupportedApi`. A body that is nothing but
/// that throw is a refusal written longhand so the message can name the member;
/// listing it here would let a plugin through on a method that always throws.
pub const shim_manifest_source = @embedFile("res/plugin/shim-manifest.json");

/// The shim's surface. Allocations live as long as `a`.
pub fn shimManifest(a: std.mem.Allocator) Error!Manifest {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, shim_manifest_source, .{}) catch
        return Error.MalformedPreflight;
    if (parsed != .object) return Error.MalformedPreflight;
    const contract = parsed.object.get("contract") orelse return Error.MalformedPreflight;
    if (contract != .string or !std.mem.eql(u8, contract.string, "ppkg.shim-manifest/1")) {
        return Error.MalformedPreflight;
    }

    var classes: std.ArrayList(Declared) = .empty;
    if (parsed.object.get("classes")) |v| {
        if (v != .object) return Error.MalformedPreflight;
        var it = v.object.iterator();
        while (it.next()) |e| {
            const kind_text = switch (e.value_ptr.*) {
                .string => |t| t,
                else => return Error.MalformedPreflight,
            };
            classes.append(a, .{
                .name = e.key_ptr.*,
                .kind = if (std.mem.eql(u8, kind_text, "interface"))
                    .interface
                else if (std.mem.eql(u8, kind_text, "trait"))
                    .trait
                else
                    .class,
            }) catch return Error.MalformedPreflight;
        }
    }

    return .{
        .classes = classes.toOwnedSlice(a) catch return Error.MalformedPreflight,
        .methods = try manifestStrings(a, parsed, "methods"),
        .constants = try manifestStrings(a, parsed, "constants"),
        .refused = try manifestStrings(a, parsed, "refused"),
    };
}

/// The members the shim REFUSES by name.
///
/// Kept apart from "absent" because they are different facts, and the report
/// should say which: a refused member has a reason written next to it in the
/// shim, and an absent one simply was never written.
pub fn shimRefusals(a: std.mem.Allocator) Error![]const []const u8 {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, shim_manifest_source, .{}) catch
        return Error.MalformedPreflight;
    return manifestStrings(a, parsed, "refused");
}

fn manifestStrings(a: std.mem.Allocator, doc: std.json.Value, key: []const u8) Error![]const []const u8 {
    if (doc != .object) return Error.MalformedPreflight;
    const v = doc.object.get(key) orelse return &.{};
    if (v != .array) return Error.MalformedPreflight;
    var out: std.ArrayList([]const u8) = .empty;
    for (v.array.items) |item| {
        if (item != .string) return Error.MalformedPreflight;
        out.append(a, item.string) catch return Error.MalformedPreflight;
    }
    return out.toOwnedSlice(a) catch return Error.MalformedPreflight;
}

pub const ProblemKind = enum {
    /// The scan could not run on this plugin. Never runnable.
    not_scanned,
    entry_point_missing,
    /// Composer 2.11.2 does not declare it: a Composer name that does not exist.
    unknown_to_composer,
    /// Composer declares it, the shim does not.
    missing_class,
    /// The shim declares it, but as the wrong kind (extends an interface, etc.).
    wrong_kind,
    missing_method,
    missing_constant,
    /// The scanner could not resolve a reference. Refused by default.
    unresolved,
};

pub const Problem = struct {
    kind: ProblemKind,
    subject: []const u8,
    detail: []const u8,
};

pub const Verdict = struct {
    runnable: bool,
    /// Every reason, by name. Empty exactly when `runnable`.
    problems: []const Problem,
};

fn declaredKind(m: Manifest, name: []const u8) ?Kind {
    for (m.classes) |d| {
        if (std.ascii.eqlIgnoreCase(d.name, name)) return d.kind;
    }
    return null;
}

/// `list` holds "Class::member" entries; compare both halves case-insensitively.
fn listHas(list: []const []const u8, on: []const u8, name: []const u8) bool {
    for (list) |entry| {
        const sep = std.mem.indexOf(u8, entry, "::") orelse continue;
        if (std.ascii.eqlIgnoreCase(entry[0..sep], on) and std.ascii.eqlIgnoreCase(entry[sep + 2 ..], name)) return true;
    }
    return false;
}

/// Compare one plugin's surface against the manifest. Every problem is named.
pub fn judge(a: std.mem.Allocator, s: PluginSurface, m: Manifest) Error!Verdict {
    var out: std.ArrayList(Problem) = .empty;

    if (s.scan_error) |e| {
        try out.append(a, .{ .kind = .not_scanned, .subject = s.path, .detail = e });
        return finish(a, out);
    }

    for (s.entry_points) |e| {
        if (!e.found) {
            try out.append(a, .{ .kind = .entry_point_missing, .subject = e.class, .detail = "extra.class names a class the package does not declare" });
        }
    }

    for (s.classes) |c| {
        if (!c.known) {
            try out.append(a, .{ .kind = .unknown_to_composer, .subject = c.name, .detail = "not declared by Composer 2.11.2 or its bundled composer/* packages" });
        } else if (declaredKind(m, c.name) == null) {
            try out.append(a, .{ .kind = .missing_class, .subject = c.name, .detail = "referenced, not declared by the shim" });
        }
    }

    for (s.extends) |l| {
        if (declaredKind(m, l.target)) |k| {
            if (k != .class) {
                try out.append(a, .{ .kind = .wrong_kind, .subject = l.target, .detail = "extended by the plugin, but the shim declares it as not a class" });
            }
        }
    }
    for (s.implements) |l| {
        if (declaredKind(m, l.target)) |k| {
            if (k != .interface) {
                try out.append(a, .{ .kind = .wrong_kind, .subject = l.target, .detail = "implemented by the plugin, but the shim declares it as not an interface" });
            }
        }
    }

    for (s.members) |mem| {
        const subject = try std.fmt.allocPrint(a, "{s}::{s}", .{ mem.on, mem.name });
        if (!mem.known) {
            try out.append(a, .{ .kind = .unknown_to_composer, .subject = subject, .detail = "no such member on this class in Composer 2.11.2" });
        } else if (std.mem.eql(u8, mem.kind, "method") and !listHas(m.methods, mem.on, mem.name)) {
            try out.append(a, .{ .kind = .missing_method, .subject = subject, .detail = "called by the plugin, not declared by the shim" });
        } else if (std.mem.eql(u8, mem.kind, "const") and !listHas(m.constants, mem.on, mem.name)) {
            try out.append(a, .{ .kind = .missing_constant, .subject = subject, .detail = "read by the plugin, not declared by the shim" });
        }
    }

    for (s.unresolved) |u| {
        if (try unresolvedVerdict(a, m, u, "")) |p| try out.append(a, p);
    }
    for (s.outside_unresolved) |u| {
        if (try unresolvedVerdict(a, m, u, "outside the autoload scope: ")) |p| try out.append(a, p);
    }

    return finish(a, out);
}

/// Whether one unresolved reference is a refusal, and why.
///
/// ## The rule, and why it is not "refuse on anything unresolved"
///
/// It WAS that, and the result was that no real plugin could run. Measured on
/// `phpstan/extension-installer`: 22 unresolved references, every one of them a
/// method call on a local whose class the scanner cannot infer
/// (`$package->getName()` from a `foreach` over `getPackages()`), and every one
/// of those method names implemented by the shim. The plugin's whole declared
/// surface was covered and it was refused 22 times over.
///
/// So the question asked here is narrower and answerable: not "which class is
/// this?", which the scanner has already said it cannot tell, but "is there ANY
/// class in the shim that implements a method of this name?".
///
///   * implemented somewhere  → not a refusal. Whatever object the call lands
///     on at run time is one the shim built, and the shim implements that name.
///   * declared only as a REFUSAL → a refusal. Wherever it lands it throws, so
///     letting it through buys a failure later instead of a report now.
///   * nowhere in the shim → a refusal, as before.
///
/// The safety property is unchanged. The worst case this admits is a call that
/// reaches a method the shim refuses by name, and `host.php` stops the whole run
/// on that with the member in the message — a loud failure, never a tree that
/// looks finished. What it stops costing is the case where nothing was wrong.
fn unresolvedVerdict(
    a: std.mem.Allocator,
    m: Manifest,
    u: Unresolved,
    prefix: []const u8,
) Error!?Problem {
    const member = u.member orelse return try unresolvedProblem(a, u, prefix);
    if (member.len == 0) return try unresolvedProblem(a, u, prefix);

    if (nameImplemented(m.methods, member)) return null;

    if (nameImplemented(m.refused, member)) {
        return .{
            .kind = .missing_method,
            .subject = u.expr,
            .detail = try std.fmt.allocPrint(
                a,
                "{s}{s}:{d}: the receiver's class is not known from the source, and every `{s}` the shim declares is a refusal — wherever this call lands it throws.",
                .{ prefix, u.file, u.line, member },
            ),
        };
    }

    return .{
        .kind = .unresolved,
        .subject = u.expr,
        .detail = try std.fmt.allocPrint(
            a,
            "{s}{s}:{d}: the receiver's class is not known from the source, and no class in the shim implements `{s}`.",
            .{ prefix, u.file, u.line, member },
        ),
    };
}

/// Is `name` implemented as a member of ANY class in `list`?
///
/// Case-insensitive on the member half, as PHP method names are.
fn nameImplemented(list: []const []const u8, name: []const u8) bool {
    for (list) |entry| {
        const sep = std.mem.indexOf(u8, entry, "::") orelse continue;
        if (std.ascii.eqlIgnoreCase(entry[sep + 2 ..], name)) return true;
    }
    return false;
}

fn unresolvedProblem(a: std.mem.Allocator, u: Unresolved, prefix: []const u8) Error!Problem {
    return .{
        .kind = .unresolved,
        .subject = u.expr,
        .detail = try std.fmt.allocPrint(a, "{s}{s}:{d}: {s}", .{ prefix, u.file, u.line, u.reason }),
    };
}

fn finish(a: std.mem.Allocator, out: std.ArrayList(Problem)) Error!Verdict {
    var list = out;
    return .{ .runnable = list.items.len == 0, .problems = try list.toOwnedSlice(a) };
}

// ── tests ─────────────────────────────────────────────────────────────────────

const testing = std.testing;

fn rootFrom(allocator: std.mem.Allocator, json: []const u8) std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, allocator, json, .{}) catch unreachable;
}

test "only composer-plugin packages are reported, with their entry class" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const installed = [_]manifest.Manifest{
        .{ .name = "psr/log", .kind = "library" },
        .{ .name = "phpstan/extension-installer", .kind = "composer-plugin", .plugin_class = "PHPStan\\ExtensionInstaller\\Plugin" },
    };
    const found = try discover(a, &installed, rootFrom(a,
        \\{"config":{"allow-plugins":{"phpstan/extension-installer": true}}}
    ));

    try testing.expectEqual(@as(usize, 1), found.len);
    try testing.expectEqualStrings("phpstan/extension-installer", found[0].name);
    try testing.expectEqualStrings("PHPStan\\ExtensionInstaller\\Plugin", found[0].class);
    try testing.expect(found[0].allowed);
    // And the report says what it would have done, not that "plugins exist".
    try testing.expect(std.mem.indexOf(u8, found[0].effect, "GeneratedConfig.php") != null);
}

test "no matching allow-plugins rule is BLOCKED, not allowed (measured: exit 1)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const installed = [_]manifest.Manifest{
        .{ .name = "phpstan/extension-installer", .kind = "composer-plugin", .plugin_class = "PHPStan\\ExtensionInstaller\\Plugin" },
    };

    // Measured with Composer 2.11.2, `composer install --no-interaction`:
    // no `allow-plugins` key, and an explicit `"allow-plugins": {}`, both exit 1
    // with PluginBlockedException. `phpstan/phpstan` was already extracted.
    const undeclared = try discover(a, &installed, rootFrom(a, "{}"));
    try testing.expectEqual(Permission.blocked, undeclared[0].permission);
    try testing.expect(!undeclared[0].allowed);

    const empty = try discover(a, &installed, rootFrom(a, "{\"config\":{\"allow-plugins\":{}}}"));
    try testing.expectEqual(Permission.blocked, empty[0].permission);

    // A rule for some other package matches nothing here, so still blocked.
    const other = try discover(a, &installed, rootFrom(a, "{\"config\":{\"allow-plugins\":{\"other/thing\": true}}}"));
    try testing.expectEqual(Permission.blocked, other[0].permission);
}

test "an explicit false is a silent denial, not a block" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const installed = [_]manifest.Manifest{
        .{ .name = "acme/plugin", .kind = "composer-plugin", .plugin_class = "Acme\\Plugin" },
    };
    const off = try discover(a, &installed, rootFrom(a, "{\"config\":{\"allow-plugins\":{\"acme/plugin\": false}}}"));
    try testing.expectEqual(Permission.denied, off[0].permission);
}

test "rules are first-match in declaration order, not sorted" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const installed = [_]manifest.Manifest{
        .{ .name = "acme/x", .kind = "composer-plugin", .plugin_class = "Acme\\X" },
    };
    // `*` is listed first, so it wins even though `acme/x` is more specific.
    const star_first = try discover(a, &installed, rootFrom(a, "{\"config\":{\"allow-plugins\":{\"*\": true, \"acme/x\": false}}}"));
    try testing.expectEqual(Permission.allowed, star_first[0].permission);

    const specific_first = try discover(a, &installed, rootFrom(a, "{\"config\":{\"allow-plugins\":{\"acme/x\": false, \"*\": true}}}"));
    try testing.expectEqual(Permission.denied, specific_first[0].permission);
}

test "composer/package-versions-deprecated: hardcoded deny applies only when no rule matches" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const installed = [_]manifest.Manifest{
        .{ .name = "composer/package-versions-deprecated", .kind = "composer-plugin", .plugin_class = "PackageVersions\\Installer" },
    };
    // Measured with Composer 2.11.2 (`composer install --no-interaction`):
    // `{}` exits 0 and the plugin does not run (silent skip, not a block), and
    // `{"*": true}` RUNS it. The rules loop returns before the hardcoded deny,
    // so `*: true` allows it. The coordinator's claim that `*: true` does not
    // allow it is contradicted by that run.
    const none = try discover(a, &installed, rootFrom(a, "{\"config\":{\"allow-plugins\":{}}}"));
    try testing.expectEqual(Permission.denied, none[0].permission);

    const star = try discover(a, &installed, rootFrom(a, "{\"config\":{\"allow-plugins\":{\"*\": true}}}"));
    try testing.expectEqual(Permission.allowed, star[0].permission);
}

test "plugin-optional turns a block into a silent denial, and only for boolean true" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const installed = [_]manifest.Manifest{
        .{ .name = "acme/plugin", .kind = "composer-plugin", .plugin_class = "Acme\\Plugin" },
    };
    const root = rootFrom(a, "{}");
    const optional = try discoverOptional(a, &installed, root, &.{true});
    try testing.expectEqual(Permission.denied, optional[0].permission);

    const required = try discoverOptional(a, &installed, root, &.{false});
    try testing.expectEqual(Permission.blocked, required[0].permission);
}

test "allow-plugins true allows everything and false denies everything" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(Permission.allowed, permissionOf(allowRules(rootFrom(a, "{\"config\":{\"allow-plugins\":true}}")), "any/thing", false));
    try testing.expectEqual(Permission.denied, permissionOf(allowRules(rootFrom(a, "{\"config\":{\"allow-plugins\":false}}")), "any/thing", false));
}

test "an allow-plugins key is a case-insensitive pattern with every * a wildcard" {
    // Case-insensitive, both sides (packageNameToRegexp wraps with `i`).
    try testing.expect(wildcardMatch("phpstan/*", "PHPStan/Extension-Installer"));
    try testing.expect(wildcardMatch("PHPSTAN/*", "phpstan/extension-installer"));
    // Any number of stars, not one.
    try testing.expect(wildcardMatch("*/*installer*", "phpstan/extension-installer"));
    try testing.expect(!wildcardMatch("*/*installer*", "phpstan/extension-tools"));
    // Every other character is literal: `.` is not a regex dot.
    try testing.expect(wildcardMatch("acme.x", "acme.x"));
    try testing.expect(!wildcardMatch("acme.x", "acmeXx"));
    try testing.expect(wildcardMatch("*", "anything/at-all"));
    try testing.expect(wildcardMatch("acme/*", "acme/one"));
    try testing.expect(!wildcardMatch("acme/*", "acmecorp/one"));
    try testing.expect(wildcardMatch("acme/one", "acme/one"));
    try testing.expect(!wildcardMatch("acme/one", "acme/two"));
}

fn emptySurface() PluginSurface {
    return .{
        .path = "/p",
        .name = "acme/p",
        .scan_error = null,
        .scope = "autoload",
        .plugin_optional = false,
        .entry_points = &.{},
        .classes = &.{},
        .extends = &.{},
        .implements = &.{},
        .members = &.{},
        .unresolved = &.{},
        .outside_unresolved = &.{},
    };
}

test "a surface whose references are all declared is runnable" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var s = emptySurface();
    s.entry_points = &.{.{ .class = "Acme\\P", .found = true }};
    s.classes = &.{.{ .name = "Composer\\Composer", .known = true }};
    s.members = &.{.{ .kind = "method", .on = "Composer\\Composer", .name = "getConfig", .known = true }};
    const m: Manifest = .{
        .classes = &.{.{ .name = "Composer\\Composer" }},
        .methods = &.{"Composer\\Composer::getConfig"},
    };
    const v = try judge(a, s, m);
    try testing.expect(v.runnable);
    try testing.expectEqual(@as(usize, 0), v.problems.len);
}

test "a class the shim does not declare is refused by name" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var s = emptySurface();
    s.classes = &.{.{ .name = "Composer\\Composer", .known = true }};
    const v = try judge(a, s, .{});
    try testing.expect(!v.runnable);
    try testing.expectEqual(ProblemKind.missing_class, v.problems[0].kind);
    try testing.expectEqualStrings("Composer\\Composer", v.problems[0].subject);
}

test "a method the shim does not declare is named as Class::method" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var s = emptySurface();
    s.members = &.{.{ .kind = "method", .on = "Composer\\Composer", .name = "getConfig", .known = true }};
    const v = try judge(a, s, .{ .classes = &.{.{ .name = "Composer\\Composer" }} });
    try testing.expect(!v.runnable);
    try testing.expectEqual(ProblemKind.missing_method, v.problems[0].kind);
    try testing.expectEqualStrings("Composer\\Composer::getConfig", v.problems[0].subject);
}

test "a declared method matches case-insensitively, as PHP matches method names" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var s = emptySurface();
    s.members = &.{.{ .kind = "method", .on = "Composer\\Composer", .name = "getconfig", .known = true }};
    const v = try judge(a, s, .{
        .classes = &.{.{ .name = "composer\\composer" }},
        .methods = &.{"COMPOSER\\COMPOSER::GETCONFIG"},
    });
    try testing.expect(v.runnable);
}

test "a constant the shim does not declare is named, and a declared one passes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var s = emptySurface();
    s.members = &.{.{ .kind = "const", .on = "Composer\\Script\\ScriptEvents", .name = "POST_INSTALL_CMD", .known = true }};
    const refused = try judge(a, s, .{ .classes = &.{.{ .name = "Composer\\Script\\ScriptEvents" }} });
    try testing.expectEqual(ProblemKind.missing_constant, refused.problems[0].kind);

    const passed = try judge(a, s, .{
        .classes = &.{.{ .name = "Composer\\Script\\ScriptEvents" }},
        .constants = &.{"Composer\\Script\\ScriptEvents::POST_INSTALL_CMD"},
    });
    try testing.expect(passed.runnable);
}

test "a member Composer 2.11.2 does not declare is unknown, not merely missing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var s = emptySurface();
    s.members = &.{.{ .kind = "method", .on = "Composer\\Composer", .name = "getNoSuchThing", .known = false }};
    const v = try judge(a, s, .{
        .classes = &.{.{ .name = "Composer\\Composer" }},
        .methods = &.{"Composer\\Composer::getNoSuchThing"},
    });
    // Declaring it in the shim does not help: the real Composer has no such method,
    // so a plugin calling it fails under Composer too, and the shim must not pretend.
    try testing.expect(!v.runnable);
    try testing.expectEqual(ProblemKind.unknown_to_composer, v.problems[0].kind);
}

test "an unresolved reference refuses the plugin even when everything else is declared" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var s = emptySurface();
    s.unresolved = &.{.{ .kind = "receiver", .expr = "$pkg->getName()", .member = "getName", .file = "src/P.php", .line = 12, .reason = "receiver not known" }};
    const v = try judge(a, s, .{});
    try testing.expect(!v.runnable);
    try testing.expectEqual(ProblemKind.unresolved, v.problems[0].kind);
    try testing.expectEqualStrings("$pkg->getName()", v.problems[0].subject);
    try testing.expect(std.mem.indexOf(u8, v.problems[0].detail, "src/P.php:12") != null);
}

test "an unresolved reference outside the autoload scope still refuses, and says where it is" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var s = emptySurface();
    s.outside_unresolved = &.{.{ .kind = "receiver", .expr = "$x->y()", .member = "y", .file = "tests/T.php", .line = 3, .reason = "receiver not known" }};
    const v = try judge(a, s, .{});
    try testing.expect(!v.runnable);
    try testing.expect(std.mem.indexOf(u8, v.problems[0].detail, "outside the autoload scope") != null);
}

test "extending an interface is refused: the shim must declare a class" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var s = emptySurface();
    s.extends = &.{.{ .target = "Composer\\Plugin\\PluginInterface", .by = "Acme\\P" }};
    const v = try judge(a, s, .{ .classes = &.{.{ .name = "Composer\\Plugin\\PluginInterface", .kind = .interface }} });
    try testing.expect(!v.runnable);
    try testing.expectEqual(ProblemKind.wrong_kind, v.problems[0].kind);
}

test "implementing a class is refused: the shim must declare an interface" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var s = emptySurface();
    s.implements = &.{.{ .target = "Composer\\Installer\\LibraryInstaller", .by = "Acme\\P" }};
    const v = try judge(a, s, .{ .classes = &.{.{ .name = "Composer\\Installer\\LibraryInstaller", .kind = .class }} });
    try testing.expect(!v.runnable);
    try testing.expectEqual(ProblemKind.wrong_kind, v.problems[0].kind);
}

test "a plugin the scan could not read is never runnable" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var s = emptySurface();
    s.scan_error = "no composer.json in this directory";
    const v = try judge(a, s, .{});
    try testing.expect(!v.runnable);
    try testing.expectEqual(ProblemKind.not_scanned, v.problems[0].kind);
}

test "the shim manifest describes the classes the shim actually declares" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const m = try shimManifest(a);

    // The two shapes that matter to `judge`: a class a plugin may extend, and
    // an interface a plugin implements. Getting the KIND wrong is worse than
    // missing the name, because PHP fails at load rather than at the call.
    try testing.expectEqual(Kind.class, declaredKind(m, "Composer\\Composer").?);
    try testing.expectEqual(Kind.interface, declaredKind(m, "Composer\\Plugin\\PluginInterface").?);
    try testing.expectEqual(Kind.interface, declaredKind(m, "Composer\\IO\\IOInterface").?);

    // Implemented, so a plugin calling it is allowed through.
    // On `PartialComposer`, which is where composer 2.11.2 declares it. The
    // shim had it on `Composer`, and because `preflight.php` reports the class
    // that DECLARES a member, every plugin calling `$composer->getPackage()`
    // was refused for a method the shim had in the wrong place.
    try testing.expect(listHas(m.methods, "Composer\\PartialComposer", "getPackage"));
    try testing.expect(!listHas(m.methods, "Composer\\Composer", "getPackage"));
    try testing.expect(listHas(m.methods, "Composer\\Installer\\InstallationManager", "getInstallPath"));

    // Declared but refusing: `getLocker` exists only so the message can name
    // it. Counting it as supported would let a plugin through on a method that
    // throws every time, which is the half-run this whole design prevents.
    try testing.expect(!listHas(m.methods, "Composer\\Composer", "getLocker"));
    const refused = try shimRefusals(a);
    try testing.expect(listHas(refused, "Composer\\Composer", "getLocker"));

    // And the event constants a subscriber needs are present, or its handler
    // would be registered under a name nothing raises.
    try testing.expect(listHas(m.constants, "Composer\\Script\\ScriptEvents", "POST_INSTALL_CMD"));
}

test "a class the shim does not declare makes the plugin non-runnable, by name" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const m = try shimManifest(a);
    var s = emptySurface();
    // `composer/installers` subclasses this one; the shim has no installer
    // objects, because ppkg places the tree before any plugin runs.
    s.classes = &.{.{ .name = "Composer\\Installer\\LibraryInstaller", .known = true }};

    const v = try judge(a, s, m);
    try testing.expect(!v.runnable);
    try testing.expectEqual(ProblemKind.missing_class, v.problems[0].kind);
    try testing.expectEqualStrings("Composer\\Installer\\LibraryInstaller", v.problems[0].subject);
}

test "the shim manifest is not stale" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var env = std.process.Environ.Map.init(a);
    const php = findPhpForTest(io, &env) orelse return error.PhpNotAvailable;

    // Regenerate and compare. This is the only thing keeping the manifest
    // honest: the file is generated from `res/plugin/shim/`, and an edit to the
    // shim that is not regenerated here would leave the judge approving a
    // member that no longer exists, or refusing one that now does.
    const git = @import("git.zig");
    const fresh = git.run(a, io, &env, &.{ php, "src/res/plugin/manifest.php" }) catch
        return error.ManifestGeneratorFailed;

    if (!std.mem.eql(u8, std.mem.trim(u8, fresh, " \t\r\n"), std.mem.trim(u8, shim_manifest_source, " \t\r\n"))) {
        std.debug.print(
            "src/res/plugin/shim-manifest.json is stale.\nRegenerate it with:\n  php src/res/plugin/manifest.php > src/res/plugin/shim-manifest.json\n",
            .{},
        );
        return error.ShimManifestStale;
    }
}

/// An absolute path to a PHP interpreter, or null. See the note on the same
/// helper in `bridge.zig`: a test builds its own environment, so a bare "php"
/// would not resolve even where one is installed.
fn findPhpForTest(io: std.Io, env: *EnvMap) ?[]const u8 {
    if (env.get("HKM_PHP")) |p| {
        if (std.fs.path.isAbsolute(p)) return p;
    }
    for ([_][]const u8{
        "/opt/homebrew/bin/php",
        "/usr/local/bin/php",
        "/usr/bin/php",
    }) |c| {
        const f = std.Io.Dir.cwd().openFile(io, c, .{}) catch continue;
        f.close(io);
        return c;
    }
    return null;
}

test "the contract JSON is parsed into surfaces, and anything else is refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const json =
        \\{"contract":"ppkg.preflight/1","php":"8.5.12",
        \\ "plugins":[{"path":"/p","name":"acme/p","error":null,"scope":"autoload","plugin_optional":false,
        \\  "entry_points":[{"class":"Acme\\P","found":true}],
        \\  "classes":[{"name":"Composer\\Composer","known":true,"refs":[]}],
        \\  "extends":[],
        \\  "implements":[{"interface":"Composer\\Plugin\\PluginInterface","by":"Acme\\P","file":"src/P.php","line":3}],
        \\  "members":[{"kind":"method","on":"Composer\\Composer","name":"getConfig","known":true,"sites":[]}],
        \\  "unresolved":[{"kind":"receiver","expr":"$x->y()","member":"y","file":"src/P.php","line":9,"reason":"r"}],
        \\  "outside_autoload":{"files":[],"classes":[],"extends":[],"implements":[],"members":[],"unresolved":[]},
        \\  "summary":{}}],
        \\ "errors":[]}
    ;
    const plugins = try parseReport(a, json);
    try testing.expectEqual(@as(usize, 1), plugins.len);
    const p = plugins[0];
    try testing.expectEqualStrings("acme/p", p.name.?);
    try testing.expectEqualStrings("Acme\\P", p.entry_points[0].class);
    try testing.expectEqualStrings("Composer\\Plugin\\PluginInterface", p.implements[0].target);
    try testing.expectEqual(@as(i64, 9), p.unresolved[0].line);
    try testing.expect(p.scan_error == null);

    try testing.expectError(error.MalformedPreflight, parseReport(a, "{\"contract\":\"other/9\",\"plugins\":[]}"));
    try testing.expectError(error.MalformedPreflight, parseReport(a, "{\"contract\":\"ppkg.preflight/1\"}"));
    try testing.expectError(error.MalformedPreflight, parseReport(a, "not json"));
}

test "the plugin directories are the vendor directory joined with each name" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const plugins = [_]Plugin{.{ .name = "acme/one", .class = "", .allowed = true, .permission = .allowed }};
    const dirs = try pluginDirs(a, "/v", &plugins);
    try testing.expectEqualStrings("/v/acme/one", dirs[0]);
}

test "preflight.php, run for real over a fixture plugin, names the one method Composer lacks" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const pkg = try std.fs.path.join(a, &.{ base, "acme", "fixture" });
    try std.Io.Dir.cwd().createDirPath(io, try std.fs.path.join(a, &.{ pkg, "src" }));
    try util.writeFileAtomic(io, try std.fs.path.join(a, &.{ pkg, "composer.json" }),
        \\{"name":"acme/fixture","type":"composer-plugin",
        \\ "autoload":{"psr-4":{"Acme\\Fixture\\":"src/"}},
        \\ "extra":{"class":"Acme\\Fixture\\Plugin"}}
    );
    try util.writeFileAtomic(io, try std.fs.path.join(a, &.{ pkg, "src", "Plugin.php" }),
        \\<?php
        \\namespace Acme\Fixture;
        \\use Composer\Composer;
        \\use Composer\IO\IOInterface;
        \\use Composer\Plugin\PluginInterface;
        \\use Composer\Script\ScriptEvents;
        \\class Plugin implements PluginInterface {
        \\    private Composer $composer;
        \\    public function activate(Composer $composer, IOInterface $io): void {
        \\        $this->composer = $composer;
        \\        $composer->getInstallationManager()->getInstallPath($io);
        \\        $composer->getNoSuchThing();
        \\        $e = ScriptEvents::POST_INSTALL_CMD;
        \\    }
        \\    public function deactivate(Composer $composer, IOInterface $io): void {}
        \\    public function uninstall(Composer $composer, IOInterface $io): void {}
        \\}
    );

    // The test's Io carries an empty environment, so `php` is found by absolute
    // path. A candidate that cannot be started is passed over; if none can be,
    // the test is skipped rather than reporting a green run it did not perform.
    var env: EnvMap = .init(a);
    var surfaces: []const PluginSurface = &.{};
    for ([_][]const u8{ "/opt/homebrew/bin/php", "/usr/local/bin/php", "/usr/bin/php" }) |php_bin| {
        surfaces = runPreflight(a, io, &env, php_bin, &.{pkg}) catch |e| switch (e) {
            error.PreflightFailed => continue,
            else => return e,
        };
        break;
    } else return error.SkipZigTest;
    try testing.expectEqual(@as(usize, 1), surfaces.len);
    const s = surfaces[0];
    try testing.expect(s.scan_error == null);
    try testing.expectEqualStrings("autoload", s.scope);
    try testing.expect(s.entry_points[0].found);

    // A shim that declares everything the plugin really uses, and not the method
    // Composer lacks. Exactly one reason to refuse, and it is the right one.
    const shim: Manifest = .{
        .classes = &.{
            .{ .name = "Composer\\Composer" },
            .{ .name = "Composer\\IO\\IOInterface", .kind = .interface },
            .{ .name = "Composer\\Plugin\\PluginInterface", .kind = .interface },
            .{ .name = "Composer\\Script\\ScriptEvents" },
            .{ .name = "Composer\\Installer\\InstallationManager" },
            // getInstallationManager() is declared on PartialComposer, which Composer extends.
            .{ .name = "Composer\\PartialComposer" },
        },
        .methods = &.{
            "Composer\\Installer\\InstallationManager::getInstallPath",
            "Composer\\PartialComposer::getInstallationManager",
        },
        .constants = &.{"Composer\\Script\\ScriptEvents::POST_INSTALL_CMD"},
    };
    const v = try judge(a, s, shim);
    try testing.expect(!v.runnable);
    try testing.expectEqual(@as(usize, 1), v.problems.len);
    try testing.expectEqual(ProblemKind.unknown_to_composer, v.problems[0].kind);
    try testing.expectEqualStrings("Composer\\Composer::getNoSuchThing", v.problems[0].subject);
}
