//! Running composer plugins: who may run, whether the shim covers them, the
//! state document they are given, and what came back.
//!
//! This is the piece that makes `bridge.zig` reachable from an install. The
//! bridge serves one host process; `plugins.zig` decides permission and reads
//! the preflight; this module sits between them and `install.zig`, and owns the
//! three things neither of those can answer alone:
//!
//!   1. **Which plugins run.** Permission first (`config.allow-plugins`), then
//!      the preflight. A plugin Composer BLOCKS fails the run, as Composer's
//!      `PluginBlockedException` does. A plugin the shim does not cover also
//!      fails the run — refusing is the only honest answer, because the
//!      alternative is a tree that looks finished and is missing whatever the
//!      plugin would have written.
//!   2. **What each plugin can load.** Its own autoload rules plus those of the
//!      packages it requires, and nothing else. Handing a plugin the whole
//!      project autoloader is how a plugin ends up running application code in
//!      the host process.
//!   3. **When the autoloader is dumped.** The host runs ONE process across the
//!      dump, pausing at `pre-autoload-dump` so that a plugin which changed the
//!      root package's `autoload` is honoured rather than merely recorded. Two
//!      host processes — one before the dump and one after — would call
//!      `activate()` twice and lose whatever the first set on itself.
//!
//! ## What this does NOT do, and why
//!
//! Composer installs and activates plugins in a SEPARATE, earlier transaction,
//! so a plugin is live before the other packages are placed. Here the whole
//! tree is placed first and plugins run afterwards. The consequence is exact
//! and worth stating: a plugin cannot influence WHERE packages land, because
//! they have already landed. `composer/installers` is the plugin this matters
//! to, and its root-package mechanism (`extra.installer-paths`) is implemented
//! natively for that reason. A plugin that subscribes to `pre-install-cmd` or
//! to any `PackageEvents` name is reported in `Outcome.unraised` rather than
//! quietly having no effect.

const std = @import("std");

const bridge = @import("bridge.zig");
const classmap = @import("classmap.zig");
const constraint = @import("constraint.zig");
const layout = @import("layout.zig");
const manifest = @import("manifest.zig");
const pluginfs = @import("pluginfs.zig");
const plugins = @import("plugins.zig");
const settings = @import("settings.zig");
const util = @import("util.zig");

const Io = std.Io;
const Dir = std.Io.Dir;
const EnvMap = std.process.Environ.Map;

pub const Error = error{
    /// No PHP interpreter could be started, and this project has plugins to run.
    NoInterpreter,
};

/// Why one plugin will not run, in words a report can print.
pub const Refusal = struct {
    name: []const u8,
    /// `blocked`, `shim` or `preflight`.
    kind: []const u8,
    detail: []const u8,
};

/// One plugin that passed permission and the preflight.
pub const Approved = struct {
    name: []const u8,
    classes: []const []const u8,
    /// PSR-4 prefix → absolute directories, for the plugin and its dependencies.
    psr4: []const manifest.NamespaceRule,
    /// Class → absolute file, from `classmap` and `psr-0` rules.
    classmap: []const classmap.Found,
    /// Absolute `autoload.files` paths.
    files: []const []const u8,
};

pub const Decision = struct {
    approved: []const Approved = &.{},
    refusals: []const Refusal = &.{},
    /// Plugins a rule denied, or that declare `plugin-optional`. Composer skips
    /// these silently and so does this; carried only so a verbose run can say so.
    denied: []const []const u8 = &.{},

    /// A refusal that must stop the run. Every refusal does — the field exists
    /// so a caller reads intent rather than `refusals.len > 0`.
    pub fn fatal(self: Decision) bool {
        return self.refusals.len > 0;
    }
};

// ── who runs ─────────────────────────────────────────────────────────────────

/// Decide which installed plugins run, without starting any of them.
///
/// `php_bin` is used for the preflight only, which is a tokenizer-only scan: no
/// plugin code is executed by anything in this function.
pub fn decide(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    php_bin: []const u8,
    lay: layout.Layout,
    root_json: std.json.Value,
    installed: []const manifest.Manifest,
) !Decision {
    const found = try plugins.discover(allocator, installed, root_json);

    var candidates: std.ArrayList(plugins.Plugin) = .empty;
    var refusals: std.ArrayList(Refusal) = .empty;
    var denied: std.ArrayList([]const u8) = .empty;

    for (found) |p| switch (p.permission) {
        // `PluginBlockedException`: no rule matched and the run is not
        // interactive, so Composer exits 1 rather than guessing. This is the
        // case the audit used to skip with `continue`, which reported silence
        // for the one permission state that is itself a failure.
        .blocked => try refusals.append(allocator, .{
            .name = p.name,
            .kind = "blocked",
            .detail = try std.fmt.allocPrint(
                allocator,
                "is a composer plugin and no `config.allow-plugins` rule matches it. Composer refuses this outright (PluginBlockedException) rather than guessing, and so does this. Add \"{s}\": true to config.allow-plugins to run it, or false to skip it.",
                .{p.name},
            ),
        }),
        .denied => try denied.append(allocator, p.name),
        .allowed => try candidates.append(allocator, p),
    };

    if (candidates.items.len == 0) {
        return .{
            .refusals = try refusals.toOwnedSlice(allocator),
            .denied = try denied.toOwnedSlice(allocator),
        };
    }

    // The static scan, over the candidate directories only. A plugin whose
    // required surface the shim does not declare is refused BEFORE its code is
    // loaded, which is the whole point of scanning rather than catching.
    const dirs = try plugins.pluginDirs(allocator, lay.vendor, candidates.items);
    const surfaces = plugins.runPreflight(allocator, io, env, php_bin, dirs) catch |e| switch (e) {
        error.PreflightFailed => return Error.NoInterpreter,
        else => return e,
    };
    const shim = try plugins.shimManifest(allocator);

    var approved: std.ArrayList(Approved) = .empty;
    for (candidates.items) |p| {
        const surface = surfaceFor(surfaces, p.name) orelse {
            try refusals.append(allocator, .{
                .name = p.name,
                .kind = "preflight",
                .detail = "could not be scanned: the preflight returned no report for it. Its directory may be empty or unreadable.",
            });
            continue;
        };
        const verdict = try plugins.judge(allocator, surface, shim);
        if (!verdict.runnable) {
            try refusals.append(allocator, .{
                .name = p.name,
                .kind = "shim",
                .detail = try describe(allocator, verdict),
            });
            continue;
        }

        const classes = try entryClasses(allocator, surface);
        if (classes.len == 0) {
            try refusals.append(allocator, .{
                .name = p.name,
                .kind = "preflight",
                .detail = "declares no `extra.class`, so there is no entry point to instantiate. Composer throws for this too.",
            });
            continue;
        }

        const subtree = try subtreeOf(allocator, io, lay, installed, p.name);
        try approved.append(allocator, .{
            .name = p.name,
            .classes = classes,
            .psr4 = subtree.psr4,
            .classmap = subtree.classmap,
            .files = subtree.files,
        });
    }

    return .{
        .approved = try approved.toOwnedSlice(allocator),
        .refusals = try refusals.toOwnedSlice(allocator),
        .denied = try denied.toOwnedSlice(allocator),
    };
}

/// The report for one plugin, found by the package name the preflight read out
/// of the plugin's own composer.json.
///
/// Matched on `name` rather than on the directory, because the directory is
/// what ppkg passed IN: matching on it would make the lookup succeed whatever
/// the scan found, including for a directory holding a different package.
fn surfaceFor(surfaces: []const plugins.PluginSurface, name: []const u8) ?plugins.PluginSurface {
    for (surfaces) |s| {
        const got = s.name orelse continue;
        if (std.mem.eql(u8, got, name)) return s;
    }
    return null;
}

/// The entry classes to instantiate.
///
/// Taken from the preflight, which read `extra.class` out of the plugin's own
/// composer.json and already handles both spellings Composer accepts — a string
/// and a list. `installed.json` carries only the first, so reading it here
/// would silently drop the second class of a two-class plugin.
fn entryClasses(
    allocator: std.mem.Allocator,
    surface: plugins.PluginSurface,
) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (surface.entry_points) |e| try out.append(allocator, e.class);
    return out.toOwnedSlice(allocator);
}

/// The first few problems, as one sentence.
fn describe(allocator: std.mem.Allocator, verdict: plugins.Verdict) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(allocator, "needs part of composer's API that ppkg's shim does not implement, so it is refused rather than run half-way: ");
    const show = @min(verdict.problems.len, 3);
    for (verdict.problems[0..show], 0..) |p, i| {
        if (i > 0) try out.appendSlice(allocator, "; ");
        try out.appendSlice(allocator, p.subject);
    }
    if (verdict.problems.len > show) {
        try out.appendSlice(allocator, try std.fmt.allocPrint(
            allocator,
            " (+{d} more)",
            .{verdict.problems.len - show},
        ));
    }
    try out.append(allocator, '.');
    return out.toOwnedSlice(allocator);
}

// ── what one plugin may load ─────────────────────────────────────────────────

const Subtree = struct {
    psr4: []const manifest.NamespaceRule,
    classmap: []const classmap.Found,
    files: []const []const u8,
};

/// The plugin package plus every installed package it requires, transitively.
///
/// Composer's `PluginManager::registerPackage` does the same walk and for the
/// same reason: a plugin's own `require` block is the only thing that may enter
/// the host process. The ROOT package is deliberately absent — its
/// `autoload.files` would run the application's bootstrap inside the host.
///
/// `psr-0` is translated into a classmap scan rather than registered as a
/// prefix. The two find the same classes for any package that follows the
/// standard, and a scan also finds the ones that do not, which is the
/// direction that fails safely: a class the host cannot load stops the plugin
/// with a named error, while a class it loads from the wrong file does not.
fn subtreeOf(
    allocator: std.mem.Allocator,
    io: Io,
    lay: layout.Layout,
    installed: []const manifest.Manifest,
    plugin_name: []const u8,
) !Subtree {
    var wanted: std.StringHashMap(void) = .init(allocator);
    try collect(allocator, installed, plugin_name, &wanted);

    var psr4: std.ArrayList(manifest.NamespaceRule) = .empty;
    var found: std.ArrayList(classmap.Found) = .empty;
    var files: std.ArrayList([]const u8) = .empty;

    for (installed) |pkg| {
        if (!wanted.contains(pkg.name)) continue;
        const dir = try packageDir(allocator, lay, pkg);

        for (pkg.autoload.psr4) |rule| {
            var dirs: std.ArrayList([]const u8) = .empty;
            for (rule.paths) |rel| try dirs.append(allocator, try join(allocator, dir, rel));
            try psr4.append(allocator, .{ .prefix = rule.prefix, .paths = try dirs.toOwnedSlice(allocator) });
        }

        var failure: ?classmap.Failure = null;
        for (pkg.autoload.psr0) |rule| {
            for (rule.paths) |rel| {
                try classmap.scanTree(allocator, io, try join(allocator, dir, rel), pkg.autoload.exclude, &found, &failure);
            }
        }
        for (pkg.autoload.classmap) |rel| {
            try classmap.scanTree(allocator, io, try join(allocator, dir, rel), pkg.autoload.exclude, &found, &failure);
        }
        // A scan failure is not fatal here and is not silent either: a class it
        // could not reach becomes a "could not be loaded" stop in the host,
        // naming the class, which is more use than a path named here.

        for (pkg.autoload.files) |rel| try files.append(allocator, try join(allocator, dir, rel));
    }

    return .{
        .psr4 = try psr4.toOwnedSlice(allocator),
        .classmap = try found.toOwnedSlice(allocator),
        .files = try files.toOwnedSlice(allocator),
    };
}

/// `name` and everything it requires that is installed, by name.
fn collect(
    allocator: std.mem.Allocator,
    installed: []const manifest.Manifest,
    name: []const u8,
    out: *std.StringHashMap(void),
) !void {
    if (out.contains(name)) return;
    try out.put(name, {});
    for (installed) |pkg| {
        if (!std.mem.eql(u8, pkg.name, name)) continue;
        for (pkg.require) |dep| {
            // `php`, `ext-*` and `lib-*` are not packages and have no directory.
            if (std.mem.indexOfScalar(u8, dep.name, '/') == null) continue;
            try collect(allocator, installed, dep.name, out);
        }
        return;
    }
}

/// The absolute directory a package's files are in.
///
/// `install-path` is recorded relative to `vendor/composer`, and it is the
/// authority rather than `vendor/<name>`: `extra.installer-paths` moves
/// packages out of the vendor tree entirely, so the conventional path is wrong
/// for exactly the packages a plugin is most likely to care about.
///
/// `std.fs.path.resolve` rather than a hand-rolled fold of `..`: the hand-rolled
/// one dropped a Windows drive prefix, because it rebuilt the path from
/// separator-delimited segments and `C:` is not one.
fn packageDir(
    allocator: std.mem.Allocator,
    lay: layout.Layout,
    pkg: manifest.Manifest,
) ![]const u8 {
    if (pkg.install_path.len > 0) {
        return std.fs.path.resolve(allocator, &.{ lay.vendor, "composer", pkg.install_path });
    }
    return std.fs.path.resolve(allocator, &.{ lay.vendor, pkg.name });
}

fn join(allocator: std.mem.Allocator, dir: []const u8, rel: []const u8) ![]const u8 {
    const trimmed = util.trimSlash(util.stripDotSlash(rel));
    if (trimmed.len == 0) return dir;
    return std.fs.path.join(allocator, &.{ dir, trimmed });
}

// ── the state document ───────────────────────────────────────────────────────

/// Everything the host needs that only ppkg knows.
pub const State = struct {
    dev: bool,
    verbose: bool = false,
    debug: bool = false,
    /// The raw root manifest, as written.
    root_json: std.json.Value,
    /// `vendor/composer/installed.json`, as written. Rows are translated into
    /// the shape the shim's `Package` reads — see `packageRow`.
    installed_json: std.json.Value,
    approved: []const Approved,
    /// Raised in order. An event a plugin subscribed to that is not here comes
    /// back in `Outcome.unraised`.
    events: []const []const u8,
    /// The event after which the host asks ppkg to dump the autoloader. Null
    /// leaves the dump to the caller, which is what `--no-autoloader` wants.
    dump_after: ?[]const u8 = null,
};

/// Render the state document.
///
/// Built as text rather than as a `std.json.Value` tree because most of it is
/// already JSON: the root manifest and every installed package pass through
/// verbatim apart from the handful of keys the shim spells differently, and
/// re-parsing them into a tree only to stringify it again would be two
/// conversions where none is needed.
pub fn stateDocument(allocator: std.mem.Allocator, st: State) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const w = &out;

    try w.appendSlice(allocator, "{\"protocol\":1");
    try w.appendSlice(allocator, if (st.dev) ",\"dev\":true" else ",\"dev\":false");
    try w.appendSlice(allocator, if (st.verbose) ",\"verbose\":true" else ",\"verbose\":false");
    try w.appendSlice(allocator, if (st.debug) ",\"debug\":true" else ",\"debug\":false");
    if (st.dump_after) |e| {
        try w.appendSlice(allocator, ",\"dump-after\":");
        try w.appendSlice(allocator, try std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(e, .{})}));
    }

    try w.appendSlice(allocator, ",\"root\":");
    try w.appendSlice(allocator, try std.json.Stringify.valueAlloc(allocator, try rootRow(allocator, st.root_json), .{}));

    try w.appendSlice(allocator, ",\"packages\":[");
    var first = true;
    if (st.installed_json == .object) {
        if (st.installed_json.object.get("packages")) |list| {
            if (list == .array) {
                for (list.array.items) |row| {
                    if (row != .object) continue;
                    if (!first) try w.append(allocator, ',');
                    first = false;
                    try w.appendSlice(allocator, try std.json.Stringify.valueAlloc(
                        allocator,
                        try packageRow(allocator, row.object),
                        .{},
                    ));
                }
            }
        }
    }
    try w.appendSlice(allocator, "]");

    try w.appendSlice(allocator, ",\"plugins\":[");
    for (st.approved, 0..) |p, i| {
        if (i > 0) try w.append(allocator, ',');
        try w.appendSlice(allocator, try std.fmt.allocPrint(allocator, "{{\"name\":{f},\"classes\":[", .{std.json.fmt(p.name, .{})}));
        for (p.classes, 0..) |c, j| {
            if (j > 0) try w.append(allocator, ',');
            try w.appendSlice(allocator, try std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(c, .{})}));
        }
        try w.appendSlice(allocator, "],\"psr4\":{");
        for (p.psr4, 0..) |rule, j| {
            if (j > 0) try w.append(allocator, ',');
            try w.appendSlice(allocator, try std.fmt.allocPrint(allocator, "{f}:[", .{std.json.fmt(rule.prefix, .{})}));
            for (rule.paths, 0..) |d, k| {
                if (k > 0) try w.append(allocator, ',');
                try w.appendSlice(allocator, try std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(d, .{})}));
            }
            try w.appendSlice(allocator, "]");
        }
        try w.appendSlice(allocator, "},\"classmap\":{");
        for (p.classmap, 0..) |c, j| {
            if (j > 0) try w.append(allocator, ',');
            try w.appendSlice(allocator, try std.fmt.allocPrint(
                allocator,
                "{f}:{f}",
                .{ std.json.fmt(c.fqcn, .{}), std.json.fmt(c.path, .{}) },
            ));
        }
        try w.appendSlice(allocator, "},\"files\":[");
        for (p.files, 0..) |f, j| {
            if (j > 0) try w.append(allocator, ',');
            try w.appendSlice(allocator, try std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(f, .{})}));
        }
        try w.appendSlice(allocator, "]}");
    }
    try w.appendSlice(allocator, "]");

    try w.appendSlice(allocator, ",\"events\":[");
    for (st.events, 0..) |e, i| {
        if (i > 0) try w.append(allocator, ',');
        try w.appendSlice(allocator, try std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(e, .{})}));
    }
    try w.appendSlice(allocator, "]}");

    return out.toOwnedSlice(allocator);
}

/// The root package row.
///
/// The root manifest's own keys, plus `version`/`pretty-version`. A root
/// package has no version of its own unless it declares one, and Composer
/// substitutes `1.0.0+no-version-set`; the same string is used here so that a
/// plugin comparing it sees what Composer showed it.
fn rootRow(allocator: std.mem.Allocator, root_json: std.json.Value) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    if (root_json == .object) {
        var it = root_json.object.iterator();
        while (it.next()) |e| try obj.put(allocator, e.key_ptr.*, e.value_ptr.*);
    }
    const declared = switch (obj.get("version") orelse std.json.Value{ .null = {} }) {
        .string => |s| s,
        else => "",
    };
    const pretty = if (declared.len > 0) declared else "1.0.0+no-version-set";
    const normal = if (declared.len > 0) normalise(allocator, declared) else "1.0.0.0";
    try obj.put(allocator, "pretty-version", .{ .string = pretty });
    try obj.put(allocator, "version", .{ .string = normal });
    if (obj.get("type") == null) try obj.put(allocator, "type", .{ .string = "library" });
    return .{ .object = obj };
}

/// One installed package, in the shape `Composer\Package\Package` reads.
///
/// `installed.json` is a RECORD of an install and the shim is a view of a
/// composer object; the two disagree on three points, each of which would be
/// silent:
///
///   * `version` there is the pretty one and `version_normalized` the normal
///     one; the shim's `getVersion()` is the NORMAL one. Passed through
///     unchanged, every plugin comparing `getVersion()` against a constraint
///     would be comparing pretty text.
///   * `source` and `dist` are nested objects there and flat `source-url`,
///     `dist-reference`… here.
///   * there is no `stability` key at all, and the shim's default is `stable` —
///     so a dev package would report itself stable.
fn packageRow(allocator: std.mem.Allocator, row: std.json.ObjectMap) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    var it = row.iterator();
    while (it.next()) |e| try obj.put(allocator, e.key_ptr.*, e.value_ptr.*);

    const pretty = switch (row.get("version") orelse std.json.Value{ .null = {} }) {
        .string => |s| s,
        else => "",
    };
    const normal = switch (row.get("version_normalized") orelse std.json.Value{ .null = {} }) {
        .string => |s| s,
        else => normalise(allocator, pretty),
    };
    try obj.put(allocator, "pretty-version", .{ .string = pretty });
    try obj.put(allocator, "version", .{ .string = normal });
    try obj.put(allocator, "stability", .{ .string = stabilityName(normal) });

    try flatten(allocator, &obj, row, "source", &.{ "type", "url", "reference" });
    try flatten(allocator, &obj, row, "dist", &.{ "type", "url", "reference", "shasum" });

    return .{ .object = obj };
}

fn flatten(
    allocator: std.mem.Allocator,
    obj: *std.json.ObjectMap,
    row: std.json.ObjectMap,
    group: []const u8,
    keys: []const []const u8,
) !void {
    const v = row.get(group) orelse return;
    if (v != .object) return;
    for (keys) |k| {
        const got = v.object.get(k) orelse continue;
        try obj.put(allocator, try std.fmt.allocPrint(allocator, "{s}-{s}", .{ group, k }), got);
    }
}

fn normalise(allocator: std.mem.Allocator, pretty: []const u8) []const u8 {
    const lock = @import("lock.zig");
    var buf: [256]u8 = undefined;
    const n = lock.normalizeInto(&buf, pretty) catch return pretty;
    return allocator.dupe(u8, n) catch pretty;
}

/// `VersionParser::parseStability`, which is what `getStability()` returns.
///
/// Not `@tagName`: Composer spells the release-candidate stability `RC`, in
/// capitals, and has no `patch` stability at all — `1.0.0-pl1` parses as
/// `stable` there. A plugin comparing `getStability()` with `'RC'` is comparing
/// against the string Composer documents, so that is the string to send.
fn stabilityName(normal: []const u8) []const u8 {
    const v = constraint.parseVersion(normal) orelse return "stable";
    return switch (v.stability) {
        .dev => "dev",
        .alpha => "alpha",
        .beta => "beta",
        .rc => "RC",
        .stable, .patch => "stable",
    };
}

// ── running them ─────────────────────────────────────────────────────────────

pub const Result = struct {
    outcome: bridge.Outcome,
    /// What a plugin set on the root package. The caller MUST apply these
    /// before dumping the autoloader.
    root_autoload: ?std.json.Value = null,
    root_dev_autoload: ?std.json.Value = null,
    root_extra: ?std.json.Value = null,
    /// True when the host asked ppkg to dump and ppkg did.
    dumped: bool = false,
};

/// Start the host and serve it to completion.
///
/// The state document goes beside the extracted runtime, under the cache: it
/// names absolute paths inside the project and is read once by a child process,
/// so it does not belong in the project tree where a later `install` would have
/// to clean it up. Its name carries the process id and a timestamp because the
/// runtime directory is SHARED — one per build, not one per project — so a flat
/// `state.json` would have two concurrent installs reading each other's.
/// It is removed when the host exits.
/// `path`, with a `from` prefix replaced by `to`.
///
/// Only a path that really is under `from` is rewritten; anything else is
/// returned as it came, because a path outside the project — a `bin-dir`
/// pointed somewhere else entirely — is not the project's to re-spell.
fn rebase(
    allocator: std.mem.Allocator,
    from: []const u8,
    to: []const u8,
    path: []const u8,
) ![]const u8 {
    if (std.mem.eql(u8, path, from)) return to;
    if (path.len > from.len and
        std.mem.startsWith(u8, path, from) and
        path[from.len] == std.fs.path.sep)
    {
        return std.fmt.allocPrint(allocator, "{s}{s}", .{ to, path[from.len..] });
    }
    return path;
}

pub fn runHost(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    cache_dir: []const u8,
    lay: layout.Layout,
    cfg: settings.Settings,
    install_paths: *const std.StringHashMap([]const u8),
    handles: *constraint.Handles,
    st: State,
    dump: ?bridge.Dump,
) !Result {
    const host = try pluginfs.extract(allocator, io, cache_dir);
    const dir = std.fs.path.dirname(host) orelse return Error.NoInterpreter;

    // Every absolute path a plugin is handed is rooted at the REAL project
    // directory, with symlinks resolved.
    //
    // Composer does not do this on purpose: `Factory::createConfig` passes
    // `Platform::getCwd()` as the config's base directory, and PHP's `getcwd()`
    // is already symlink-resolved. Every path it derives — `vendor-dir`,
    // `bin-dir`, `InstallationManager::getInstallPath` — therefore carries the
    // resolved spelling.
    //
    // ppkg carried the spelling the user typed, which is the same DIRECTORY and
    // a different STRING. That is observable, and two things in this package's
    // own fixtures tripped on it: a plugin that strips `getcwd()` off an install
    // path to make it relative kept the whole absolute path instead, and
    // `phpstan/extension-installer` writes install paths into a generated PHP
    // file, so the bytes it produced differed from Composer's. On macOS, where
    // `/tmp` and `/var` are symlinks, that is the common case rather than an
    // edge one.
    //
    // Resolved HERE and not in `layout.resolve`, because it is only the plugin
    // host's view that must match `getcwd()`: ppkg's own messages should keep
    // naming the directory the user named.
    var lay_real = lay;
    var rebased_paths: std.StringHashMap([]const u8) = undefined;
    var paths = install_paths;
    if (Dir.cwd().realPathFileAlloc(io, lay.root, allocator)) |real| {
        if (!std.mem.eql(u8, real, lay.root)) {
            lay_real.root = real;
            lay_real.vendor = rebase(allocator, lay.root, real, lay.vendor) catch lay.vendor;
            lay_real.bin = rebase(allocator, lay.root, real, lay.bin) catch lay.bin;
            rebased_paths = .init(allocator);
            var it = install_paths.iterator();
            while (it.next()) |e| {
                const v = rebase(allocator, lay.root, real, e.value_ptr.*) catch e.value_ptr.*;
                try rebased_paths.put(e.key_ptr.*, v);
            }
            paths = &rebased_paths;
        }
    } else |_| {
        // The root not resolving is not a reason to refuse to run plugins: it
        // means the directory was removed or is unreadable mid-run, and the
        // install itself will fail on its own terms a moment later.
    }
    // The project root AND the clock: the root keeps two projects apart and the
    // clock keeps two runs of the same project apart.
    var key = std.crypto.hash.Blake3.init(.{});
    key.update(lay.root);
    key.update(std.mem.asBytes(&std.Io.Timestamp.now(io, .real).nanoseconds));
    var tag: [8]u8 = undefined;
    key.final(&tag);
    const state_path = try std.fs.path.join(allocator, &.{ dir, try std.fmt.allocPrint(
        allocator,
        "state-{x}.json",
        .{&tag},
    ) });

    const body = try stateDocument(allocator, st);
    try util.writeFileAtomic(io, state_path, body);
    defer Dir.cwd().deleteFile(io, state_path) catch {};

    var ctx: bridge.Context = .{
        .allocator = allocator,
        .io = io,
        .env = env,
        .lay = lay_real,
        .cfg = cfg,
        .install_paths = paths,
        .handles = handles,
        .root_json = st.root_json,
        .dump = dump,
        .trace = st.debug,
    };

    const outcome = bridge.run(&ctx, host, state_path) catch |e| switch (e) {
        bridge.Error.HostFailed => return Error.NoInterpreter,
        else => return e,
    };

    return .{
        .outcome = outcome,
        .root_autoload = ctx.root_autoload,
        .root_dev_autoload = ctx.root_dev_autoload,
        .root_extra = ctx.root_extra,
        .dumped = ctx.dumped,
    };
}

/// The script events a plugin may see, in the order they are raised.
///
/// Composer dispatches `pre-install-cmd` before the install operations, which
/// is before the plugin's own package exists on a fresh checkout — see the
/// module note. So the sequence here starts at the dump.
pub fn eventsFor(update: bool) []const []const u8 {
    return if (update)
        &.{ "pre-autoload-dump", "post-autoload-dump", "post-update-cmd" }
    else
        &.{ "pre-autoload-dump", "post-autoload-dump", "post-install-cmd" };
}

/// The PHP interpreter to run, the way every other command in this package
/// chooses one.
pub fn phpBinary(env: *EnvMap) []const u8 {
    return env.get("HKM_PHP") orelse "php";
}

// ── tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;

fn parseJson(a: std.mem.Allocator, text: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
}

test "the state document translates installed.json into the shape the shim reads" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // installed.json as ppkg writes it: `version` pretty, `version_normalized`
    // normal, `source`/`dist` nested, no `stability` key at all.
    const installed = try parseJson(a,
        \\{"packages":[{
        \\  "name":"acme/lib","version":"2.0.0-beta3","version_normalized":"2.0.0.0-beta3",
        \\  "type":"library","require":{"php":"^8.1"},
        \\  "source":{"type":"git","url":"https://example.test/lib.git","reference":"abc123"},
        \\  "dist":{"type":"zip","url":"https://example.test/lib.zip","reference":"abc123","shasum":"deadbeef"},
        \\  "funding":[{"type":"other","url":"https://example.test/fund"}]
        \\}]}
    );
    const root = try parseJson(a, "{\"name\":\"acme/app\",\"type\":\"project\"}");

    const doc = try stateDocument(a, .{
        .dev = true,
        .root_json = root,
        .installed_json = installed,
        .approved = &.{},
        .events = &.{"post-install-cmd"},
        .dump_after = "pre-autoload-dump",
    });

    const got = try parseJson(a, doc);
    const pkg = got.object.get("packages").?.array.items[0].object;

    // `getVersion()` is the NORMAL one and `getPrettyVersion()` the pretty one.
    // Passing installed.json through unchanged inverts them, and every plugin
    // comparing getVersion() against a constraint compares pretty text.
    try testing.expectEqualStrings("2.0.0.0-beta3", pkg.get("version").?.string);
    try testing.expectEqualStrings("2.0.0-beta3", pkg.get("pretty-version").?.string);
    // There is no `stability` key in installed.json and the shim's default is
    // `stable`, so a beta would have reported itself stable.
    try testing.expectEqualStrings("beta", pkg.get("stability").?.string);
    // Nested there, flat here.
    try testing.expectEqualStrings("git", pkg.get("source-type").?.string);
    try testing.expectEqualStrings("abc123", pkg.get("source-reference").?.string);
    try testing.expectEqualStrings("deadbeef", pkg.get("dist-shasum").?.string);
    // Everything else passes through, including keys `Manifest` does not model.
    try testing.expect(pkg.get("funding") != null);
    try testing.expectEqualStrings("^8.1", pkg.get("require").?.object.get("php").?.string);

    // A root with no `version` gets composer's substitute rather than "".
    const r = got.object.get("root").?.object;
    try testing.expectEqualStrings("1.0.0+no-version-set", r.get("pretty-version").?.string);
    try testing.expectEqualStrings("1.0.0.0", r.get("version").?.string);

    try testing.expectEqualStrings("pre-autoload-dump", got.object.get("dump-after").?.string);
    try testing.expectEqual(@as(usize, 1), got.object.get("events").?.array.items.len);
    try testing.expectEqual(@as(i64, 1), got.object.get("protocol").?.integer);
}

test "a root version that IS declared is normalised rather than substituted" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const doc = try stateDocument(a, .{
        .dev = false,
        .root_json = try parseJson(a, "{\"name\":\"acme/app\",\"version\":\"v3.2\"}"),
        .installed_json = .null,
        .approved = &.{},
        .events = &.{},
    });
    const got = try parseJson(a, doc);
    const r = got.object.get("root").?.object;
    try testing.expectEqualStrings("v3.2", r.get("pretty-version").?.string);
    try testing.expectEqualStrings("3.2.0.0", r.get("version").?.string);
    // Absent `dump-after` means the caller dumps for itself; the key must not
    // be present at all, because the host fails a `dump-after` it never sees.
    try testing.expect(got.object.get("dump-after") == null);
}

test "an approved plugin carries its classes, psr-4 subtree and classmap" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const doc = try stateDocument(a, .{
        .dev = true,
        .root_json = .null,
        .installed_json = .null,
        .approved = &.{.{
            .name = "acme/p",
            .classes = &.{ "Acme\\One", "Acme\\Two" },
            .psr4 = &.{.{ .prefix = "Acme\\", .paths = &.{ "/abs/one", "/abs/two" } }},
            .classmap = &.{.{ .fqcn = "Acme\\Legacy", .path = "/abs/legacy.php" }},
            .files = &.{"/abs/bootstrap.php"},
        }},
        .events = &.{},
    });
    const got = try parseJson(a, doc);
    const p = got.object.get("plugins").?.array.items[0].object;
    try testing.expectEqualStrings("acme/p", p.get("name").?.string);
    // BOTH classes: composer accepts `extra.class` as a list, and reading only
    // the first drops the second plugin of a two-class package.
    try testing.expectEqual(@as(usize, 2), p.get("classes").?.array.items.len);
    try testing.expectEqual(@as(usize, 2), p.get("psr4").?.object.get("Acme\\").?.array.items.len);
    try testing.expectEqualStrings("/abs/legacy.php", p.get("classmap").?.object.get("Acme\\Legacy").?.string);
    try testing.expectEqual(@as(usize, 1), p.get("files").?.array.items.len);
}

test "the raised events differ between an install and an update" {
    // Composer's `Installer::run` picks one pair off `$this->update`, never
    // both. The plugin host is raised the same pair for the same reason.
    try testing.expectEqualStrings("post-install-cmd", eventsFor(false)[2]);
    try testing.expectEqualStrings("post-update-cmd", eventsFor(true)[2]);
    for ([_]bool{ false, true }) |update| {
        const e = eventsFor(update);
        try testing.expectEqualStrings("pre-autoload-dump", e[0]);
        try testing.expectEqualStrings("post-autoload-dump", e[1]);
    }
}

test "a package's install-path decides its autoload root, not vendor/<name>" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const lay: layout.Layout = .{ .root = "/p", .vendor = "/p/vendor", .bin = "/p/vendor/bin" };

    // The ordinary case.
    try testing.expectEqualStrings(
        "/p/vendor/acme/lib",
        try packageDir(a, lay, .{ .name = "acme/lib", .install_path = "../acme/lib" }),
    );
    // Beside, under vendor/composer — composer records its own packages so.
    try testing.expectEqualStrings(
        "/p/vendor/composer/installers",
        try packageDir(a, lay, .{ .name = "composer/installers", .install_path = "./installers" }),
    );
    // And OUT of the vendor tree entirely, which is what installer-paths does.
    // `vendor/<name>` is wrong for exactly these.
    try testing.expectEqualStrings(
        "/p/web/app/plugins/one",
        try packageDir(a, lay, .{ .name = "acme/one", .install_path = "../../web/app/plugins/one" }),
    );
    // No recorded path: composer's default layout.
    try testing.expectEqualStrings(
        "/p/vendor/acme/plain",
        try packageDir(a, lay, .{ .name = "acme/plain" }),
    );
}

test "a plugin's subtree is itself and what it requires, never the whole tree" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const installed = [_]manifest.Manifest{
        .{
            .name = "acme/plug",
            .kind = "composer-plugin",
            .install_path = "../acme/plug",
            .require = &.{
                .{ .name = "acme/dep", .constraint = "^1.0" },
                // Not a package: no directory to add.
                .{ .name = "php", .constraint = "^8.1" },
                .{ .name = "ext-json", .constraint = "*" },
            },
        },
        .{ .name = "acme/dep", .install_path = "../acme/dep" },
        // Present in the tree and NOT required by the plugin. Handing it over
        // would mean the plugin can load application code in the host process.
        .{ .name = "acme/other", .install_path = "../acme/other" },
    };

    var set: std.StringHashMap(void) = .init(a);
    try collect(a, &installed, "acme/plug", &set);
    try testing.expect(set.contains("acme/plug"));
    try testing.expect(set.contains("acme/dep"));
    try testing.expect(!set.contains("acme/other"));
    try testing.expect(!set.contains("php"));
    try testing.expectEqual(@as(u32, 2), set.count());
}

test "a require cycle between two packages terminates" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // `replace`d packages and dev trees produce these. The walk is recursive,
    // so the visited set is what stops it rather than a depth limit.
    const installed = [_]manifest.Manifest{
        .{ .name = "a/one", .require = &.{.{ .name = "a/two", .constraint = "*" }} },
        .{ .name = "a/two", .require = &.{.{ .name = "a/one", .constraint = "*" }} },
    };
    var set: std.StringHashMap(void) = .init(a);
    try collect(a, &installed, "a/one", &set);
    try testing.expectEqual(@as(u32, 2), set.count());
}

test "rebase rewrites only what is really under the old root" {
    const a = testing.allocator;

    // The case the fix exists for: macOS resolves /var to /private/var, so a
    // project in a temp directory has two spellings of one path.
    const from = "/var/folders/x/proj";
    const to = "/private/var/folders/x/proj";

    const root = try rebase(a, from, to, from);
    try testing.expectEqualStrings(to, root);

    const vendor = try rebase(a, from, to, "/var/folders/x/proj/vendor");
    defer a.free(vendor);
    try testing.expectEqualStrings("/private/var/folders/x/proj/vendor", vendor);

    const deep = try rebase(a, from, to, "/var/folders/x/proj/vendor/acme/hello");
    defer a.free(deep);
    try testing.expectEqualStrings("/private/var/folders/x/proj/vendor/acme/hello", deep);

    // A sibling whose name merely STARTS with the root is not under it. Without
    // the separator check this would become `/private/var/folders/x/proj-other`,
    // silently relocating a bin-dir.
    const sibling = try rebase(a, from, to, "/var/folders/x/proj-other/vendor");
    try testing.expectEqualStrings("/var/folders/x/proj-other/vendor", sibling);

    // A bin-dir pointed somewhere else entirely is left alone.
    const elsewhere = try rebase(a, from, to, "/opt/bin");
    try testing.expectEqualStrings("/opt/bin", elsewhere);
}
