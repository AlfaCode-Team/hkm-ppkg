//! Autoloader generation — a native `composer dump-autoload`.
//!
//! Emits the five data files Composer's `ClassLoader` consumes:
//!
//!     autoload_psr4.php        prefix        → directories
//!     autoload_namespaces.php  psr-0 prefix  → directories
//!     autoload_classmap.php    class         → file
//!     autoload_files.php       identifier    → file, included eagerly
//!     autoload_static.php      all of the above, pre-baked for opcache
//!
//! plus `include_paths.php` when any package declares an `include-path`.
//!
//! It does not emit `autoload.php`, `autoload_real.php` or `ClassLoader.php` —
//! `runtime.zig` does, because those three depend on WHICH of the files above
//! were written (a project with no `files` entries gets an `autoload_real.php`
//! with no `$filesToLoad` block) and so must be generated after this decides.
//! Splitting them that way is also what keeps this file free of Composer's own
//! source: everything here is generated data, and the embedded MIT loader lives
//! next door with its licence.
//!
//! The output is byte-comparable with Composer's, which is the point: it makes
//! the claim "this generator is correct" testable by diff against the tool it
//! replaces, rather than by assertion. Composer's own ordering rules are
//! therefore reproduced exactly —
//!
//!     psr-4 / psr-0   prefix DESCENDING   (Composer krsorts, so that a longer,
//!                                          more specific prefix is written
//!                                          before the shorter one it extends)
//!     classmap        class ASCENDING     (ksort)
//!     files           DEPENDENCY order    (a package's bootstrap runs after the
//!                                          bootstraps it relies on; the root
//!                                          package is last)

const std = @import("std");
const rootfile = @import("rootfile.zig");
const layout = @import("layout.zig");
const manifest = @import("manifest.zig");
const ambiguity = @import("ambiguity.zig");
const classmap = @import("classmap.zig");
const runtime = @import("runtime.zig");

const Io = std.Io;
const Dir = std.Io.Dir;
const Manifest = manifest.Manifest;

/// Which of the two anchors a generated path hangs off.
///
/// Composer writes `$vendorDir . '/x'` for an installed package and
/// `$baseDir . '/x'` for the root project, and the static file spells the same
/// two as `__DIR__ . '/..'` and `__DIR__ . '/../..'`. Keeping the anchor
/// symbolic until emission is what lets one path be written both ways.
pub const Anchor = enum { vendor, base };

pub const Path = struct {
    anchor: Anchor,
    /// Always begins with '/'.
    rel: []const u8,
};

pub const Psr = struct {
    prefix: []const u8,
    paths: []const Path,
};

pub const FileEntry = struct {
    id: []const u8,
    path: Path,
};

pub const ClassEntry = struct {
    fqcn: []const u8,
    path: Path,
    /// The file as the SCAN found it — an absolute path. Not written anywhere:
    /// it is what the ambiguity report quotes, and Composer quotes the same
    /// absolute form. Empty for the one entry that is injected rather than
    /// scanned (`Composer\InstalledVersions`).
    abs: []const u8 = "",
};

/// Everything the five files are rendered from.
pub const Plan = struct {
    psr4: []const Psr,
    psr0: []const Psr,
    classes: []const ClassEntry,
    /// Classes the scan found in more than one FILE, UNFILTERED — the caller
    /// applies Composer's duplicates filter, because `--strict-ambiguous` is
    /// exactly the choice to skip it.
    ambiguous: []const ambiguity.ClassAmbiguity = &.{},
    /// Every path in the class map, then every losing path above: the list
    /// `ClassMap::findAmbiguousFolders` is given.
    class_paths: []const []const u8 = &.{},
    files: []const FileEntry,
    /// `include-path` directories, in package-map order — root first, then the
    /// installed packages. Composer writes these to `include_paths.php` and
    /// `autoload_real.php` pushes them onto PHP's include_path.
    include_paths: []const Path = &.{},

    /// Composer's `$targetDirLoader`, present when the ROOT has a truthy
    /// target-dir and a non-empty psr-0. `runtime.generate` writes it into
    /// `autoload_real.php`, and the caller must pass it through.
    root_target: ?runtime.TargetLoader = null,

    /// The first reason this project cannot be dumped the way Composer dumps it,
    /// or null. Set where Composer would throw, or where it would write something
    /// this planner does not reproduce. A caller prints it and exits non-zero
    /// BEFORE writing the tree — the same contract as `psrRefusal`.
    refusal: ?[]const u8 = null,

    /// The suffix on `ComposerStaticInit…`. Composer derives it from the root
    /// package name plus the vendor path; any stable value works, and stability
    /// is what matters — a changing class name leaves the previous static file
    /// resident in opcache under a name nothing loads.
    hash: []const u8,

    /// The PHP that reaches from the generated files to the two anchors. Not
    /// constants, because `config.vendor-dir` moves the vendor tree and every
    /// one of these grows or loses a `/..` when it does.
    anchors: Anchors,
};

/// The four path expressions the generated files are written in terms of.
///
/// Composer computes each with `findShortestPathCode` rather than assuming a
/// layout, and so does this: with `vendor-dir` set to `lib/vendor` the base
/// anchor is `dirname(dirname($vendorDir))`, and a hardcoded `dirname($vendorDir)`
/// would emit an autoloader whose every root-package rule points one directory
/// above the project.
pub const Anchors = struct {
    /// `$vendorDir = …` — from `<vendor>/composer` to `<vendor>`.
    vendor_code: []const u8 = "dirname(__DIR__)",
    /// `$baseDir = …` — from `<vendor>` to the project root, with `__DIR__`
    /// rewritten to `$vendorDir` exactly as AutoloadGenerator rewrites it.
    base_code: []const u8 = "dirname($vendorDir)",
    /// The `autoload_static.php` prefix for a vendor-anchored path.
    vendor_static: []const u8 = "__DIR__ . '/..' . '",
    /// The `autoload_static.php` prefix for a root-anchored path.
    base_static: []const u8 = "__DIR__ . '/../..' . '",

    /// Derive all four from a resolved layout.
    pub fn of(allocator: std.mem.Allocator, lay: layout.Layout) !Anchors {
        const composer_dir = try std.fs.path.join(allocator, &.{ lay.vendor, "composer" });

        var base_code = try layout.shortestPathCode(allocator, lay.vendor, lay.root, true, false);
        // AutoloadGenerator: str_replace('__DIR__', '$vendorDir', $appBaseDirCode).
        // The expression is evaluated in a file that is NOT in $vendorDir, so
        // the anchor has to be the variable it just assigned.
        base_code = try replaceAll(allocator, base_code, "__DIR__", "$vendorDir");

        return .{
            .vendor_code = try layout.shortestPathCode(allocator, composer_dir, lay.vendor, true, false),
            .base_code = base_code,
            .vendor_static = try staticPrefix(allocator, composer_dir, lay.vendor),
            .base_static = try staticPrefix(allocator, composer_dir, lay.root),
        };
    }

    /// `$vendorPathCode . " . '/"` — the static file writes the anchor, then a
    /// separate literal that always opens with a slash.
    fn staticPrefix(allocator: std.mem.Allocator, from: []const u8, to: []const u8) ![]const u8 {
        const code = try layout.shortestPathCode(allocator, from, to, true, true);
        return std.fmt.allocPrint(allocator, "{s} . '", .{code});
    }

    fn replaceAll(allocator: std.mem.Allocator, in: []const u8, needle: []const u8, with: []const u8) ![]const u8 {
        if (std.mem.indexOf(u8, in, needle) == null) return in;
        const size = std.mem.replacementSize(u8, in, needle, with);
        const out = try allocator.alloc(u8, size);
        _ = std.mem.replace(u8, in, needle, with, out);
        return out;
    }
};

pub const Options = struct {
    /// Include `autoload-dev` rules (Composer's default; `--no-dev` drops them).
    dev: bool = true,
    /// Scan psr-4/psr-0 directories into the classmap as well (`-o`).
    optimize: bool = false,
    /// `config.autoloader-suffix`, when the project pinned one.
    ///
    /// Highest precedence, above even the suffix already on disk — which is
    /// Composer's order, and the point of the setting: a project pins it so
    /// that two builds of the same source produce the same class names.
    suffix: ?[]const u8 = null,
    /// The ROOT lock's filename, for the one thing the generator reads it for:
    /// the `content-hash` it falls back to for the static class's suffix.
    ///
    /// Carried on the options rather than read from the environment here
    /// because this file takes no environment at all — the generator is a pure
    /// function of a layout, a manifest and an installed set, which is what
    /// makes the byte-identity tests possible. A caller that has an
    /// environment passes `rootfile.lockName`; one that has none gets
    /// Composer's default, which is the right answer for every project that
    /// does not set `$COMPOSER`.
    lock_name: []const u8 = rootfile.default_lock,
};

/// Build the plan for the project described by `lay`.
pub fn plan(
    allocator: std.mem.Allocator,
    io: Io,
    lay: layout.Layout,
    root: Manifest,
    installed: []const Manifest,
    opts: Options,
) !Plan {
    const base_dir = lay.root;
    const vendor_dir = lay.vendor;
    var psr4: std.ArrayList(Psr) = .empty;
    var psr0: std.ArrayList(Psr) = .empty;
    var files: std.ArrayList(FileEntry) = .empty;
    var classes: std.ArrayList(ClassEntry) = .empty;

    // Composer walks the package list in TWO different orders, and the
    // difference is deliberate on its part (AutoloadGenerator::parseAutoloads):
    //
    //   files            sorted, root LAST   — a bootstrap runs after the
    //                                          bootstraps it depends on
    //   psr-4/0, classmap REVERSED, root FIRST — so the root package's rules
    //                                          take precedence over a
    //                                          dependency's
    //
    // Reproducing both is what makes the output comparable byte for byte, and
    // the precedence half of it is load-bearing rather than cosmetic.

    // Composer injects its own runtime class into every classmap it writes, so
    // that `Composer\InstalledVersions` resolves without a psr-4 rule for it.
    //
    // Registered BEFORE the scan because Composer's `addClass` OVERWRITES,
    // whereas duplicates here are resolved first-wins. Under `-o` the scan of
    // composer/composer's own psr-4 root finds a second, different
    // `Composer\InstalledVersions` inside the vendored Composer source, and
    // that copy is not the one the loader must use.
    try classes.append(allocator, .{
        .fqcn = "Composer\\InstalledVersions",
        .path = .{ .anchor = .vendor, .rel = "/composer/InstalledVersions.php" },
    });

    // Composer refuses a psr-4 rule in a package with a target-dir before it
    // writes anything (`AutoloadGenerator::validatePackage`).
    if (try psrRefusal(allocator, installed) != null) return error.PsrTargetDirIncompatible;

    // The ONE place `target-dir` is stripped from an install path. The
    // installed.json this reads records where the files ARE; every autoload
    // rule is relative to the directory named after the package. `include_view`
    // is a second spelling of the same strip because Composer's include-path
    // pass tests for an EMPTY target dir where the rule pass does not.
    const installed_view = try stripTargetDirs(allocator, installed, false);
    const include_view = try stripTargetDirs(allocator, installed, true);
    const sorted = try sortPackages(allocator, installed_view);

    // `include-path` walks the PACKAGE MAP, which is a third order again: the
    // root first, then the packages as `installed.json` lists them. Not the
    // `files` order and not the reversed rule order — Composer builds the map
    // once and `getIncludePathsFile` reads it directly, so include_paths.php
    // comes out in map order even though every other generated file does not.
    var include_paths: std.ArrayList(Path) = .empty;
    for (root.include_path) |raw| {
        try include_paths.append(allocator, .{ .anchor = .base, .rel = try joinRel(allocator, "", raw) });
    }
    for (include_view) |pkg| {
        if (pkg.include_path.len == 0) continue;
        const at = try packageDir(allocator, pkg);
        for (pkg.include_path) |raw| {
            try include_paths.append(allocator, .{ .anchor = at.anchor, .rel = try joinRel(allocator, at.rel, raw) });
        }
    }

    for (sorted) |pkg| {
        const at = try packageDir(allocator, pkg);
        try collectFiles(allocator, io, base_dir, vendor_dir, pkg, at.anchor, at.rel, false, opts, &files);
    }
    try collectFiles(allocator, io, base_dir, vendor_dir, root, .base, "", true, opts, &files);

    var refusal: ?[]const u8 = null;
    try collectRules(allocator, io, base_dir, vendor_dir, root, .base, "", true, opts, &psr4, &psr0, &classes, &refusal);
    var i = sorted.len;
    while (i > 0) {
        i -= 1;
        const pkg = sorted[i];
        const at = try packageDir(allocator, pkg);
        try collectRules(allocator, io, base_dir, vendor_dir, pkg, at.anchor, at.rel, false, opts, &psr4, &psr0, &classes, &refusal);
    }

    // Composer merges rules for a prefix declared by more than one package,
    // keeping the order the packages were walked in.
    const merged4 = try mergeByPrefix(allocator, psr4.items);
    const merged0 = try mergeByPrefix(allocator, psr0.items);

    std.mem.sort(Psr, merged4, {}, prefixDescending);
    std.mem.sort(Psr, merged0, {}, prefixDescending);
    std.mem.sort(ClassEntry, classes.items, {}, classAscending);

    const deduped = try dedupeClasses(allocator, classes.items);

    return .{
        .psr4 = merged4,
        .psr0 = merged0,
        .classes = deduped.classes,
        .ambiguous = deduped.ambiguous,
        .class_paths = deduped.paths,
        .files = try files.toOwnedSlice(allocator),
        .include_paths = try include_paths.toOwnedSlice(allocator),
        .root_target = try rootTargetLoader(allocator, lay, root),
        .refusal = refusal,
        .hash = try staticSuffix(allocator, io, vendor_dir, base_dir, root, opts),
        .anchors = try Anchors.of(allocator, lay),
    };
}

/// `AutoloadGenerator::dump`: `if ($rootPackage->getTargetDir() && !empty($mainAutoload['psr-0']))`.
///
/// `root.target_dir` is already `Package::getTargetDir()`'s output (see
/// `manifest.normalizeTargetDir`), so PHP truthiness applies to it directly:
/// "" and "0" are false and write nothing. Only the ROOT's own `autoload` block
/// counts — `autoload-dev` is never consulted here, and `--no-dev` does not
/// change it.
pub fn rootTargetLoader(allocator: std.mem.Allocator, lay: layout.Layout, root: Manifest) !?runtime.TargetLoader {
    const target = root.target_dir orelse return null;
    if (target.len == 0 or std.mem.eql(u8, target, "0")) return null;
    if (root.autoload.psr0.len == 0) return null;

    // Composer's `$targetDir` in dump() is `<vendor>/composer`, and the `$dir`
    // expression is measured from there, not from the vendor directory.
    const composer_dir = try std.fs.path.join(allocator, &.{ lay.vendor, "composer" });
    const prefixes = try allocator.alloc([]const u8, root.autoload.psr0.len);
    // The RAW keys: `array_keys($mainAutoload['psr-0'])` is not ltrimmed.
    for (root.autoload.psr0, prefixes) |rule, *slot| slot.* = rule.prefix;

    return .{
        .base_code = try layout.shortestPathCode(allocator, composer_dir, lay.root, true, false),
        .levels = try targetLevels(allocator, target),
        .prefixes = prefixes,
    };
}

/// `substr_count(Filesystem::normalizePath($target), '/') + 1`.
///
/// `$target` is the `getTargetDir()` form, so the only work left for
/// `normalizePath` is: backslashes become separators; a leading `//` or `/` makes
/// the path absolute; a scheme (`ab://`) or drive (`C:`) prefix is kept verbatim;
/// `.` and empty segments go; `..` pops a segment, except where there is nothing
/// to pop onto; a trailing separator is dropped. Each slash that survives is
/// counted, and that count is the number of class segments the loader drops.
pub fn targetLevels(allocator: std.mem.Allocator, target: []const u8) !usize {
    const s0 = try allocator.dupe(u8, target);
    for (s0) |*c| {
        if (c.* == '\\') c.* = '/';
    }
    var s: []const u8 = s0;
    var slashes: usize = 0;

    // normalizePath: a leading '//' (longer than two bytes) is an absolute prefix
    // of two slashes, and a '/' after it overwrites that with one.
    var absolute: usize = 0;
    if (s.len > 2 and std.mem.startsWith(u8, s, "//")) {
        absolute = 2;
        s = s[2..];
    }
    const prefix_len = schemeOrDrivePrefix(s);
    slashes += std.mem.count(u8, s[0..prefix_len], "/");
    s = s[prefix_len..];
    if (s.len > 0 and s[0] == '/') {
        absolute = 1;
        s = s[1..];
    }

    var parts: std.ArrayList([]const u8) = .empty;
    var up = false;
    var it = std.mem.splitScalar(u8, s, '/');
    while (it.next()) |chunk| {
        if (std.mem.eql(u8, chunk, "..") and (absolute > 0 or up)) {
            if (parts.items.len > 0) parts.items.len -= 1;
            up = !(parts.items.len == 0 or std.mem.eql(u8, parts.items[parts.items.len - 1], ".."));
        } else if (!std.mem.eql(u8, chunk, ".") and chunk.len > 0) {
            try parts.append(allocator, chunk);
            up = !std.mem.eql(u8, chunk, "..");
        }
    }

    slashes += absolute;
    if (parts.items.len > 0) slashes += parts.items.len - 1;
    return slashes + 1;
}

/// The length of the `ab://`, `ab://x:` or `C:` prefix that PHP's
/// `preg_match('{^( [0-9a-z]{2,}+: (?://(?:[a-z]:)?)? | [a-z]: )}ix')` would keep
/// verbatim, or 0. The first alternative is tried first and is possessive.
fn schemeOrDrivePrefix(s: []const u8) usize {
    if (std.mem.indexOfScalar(u8, s, ':') == null) return 0;
    var run: usize = 0;
    while (run < s.len and std.ascii.isAlphanumeric(s[run])) run += 1;
    if (run >= 2 and run < s.len and s[run] == ':') {
        var end = run + 1;
        if (std.mem.startsWith(u8, s[end..], "//")) {
            end += 2;
            if (end + 1 < s.len and std.ascii.isAlphabetic(s[end]) and s[end + 1] == ':') end += 2;
        }
        return end;
    }
    if (s.len >= 2 and std.ascii.isAlphabetic(s[0]) and s[1] == ':') return 2;
    return 0;
}

/// The autoload blocks that apply to a package, written into `buf`.
///
/// `autoload-dev` belongs to the ROOT package only — a dependency's dev rules
/// are its own test scaffolding and Composer never registers them.
///
/// The buffer is the CALLER's because the obvious spelling — returning
/// `&.{ pkg.autoload, pkg.autoload_dev }` — takes the address of a temporary
/// that dies with this function, and the resulting slice segfaults at the first
/// read. Zig allows it; nothing warns.
fn blocksOf(
    pkg: Manifest,
    is_root: bool,
    opts: Options,
    buf: *[2]manifest.Autoload,
) []const manifest.Autoload {
    buf[0] = pkg.autoload;
    if (is_root and opts.dev) {
        buf[1] = pkg.autoload_dev;
        return buf[0..2];
    }
    return buf[0..1];
}

/// Collect one package's eagerly-included `files`.
fn collectFiles(
    allocator: std.mem.Allocator,
    io: Io,
    base_dir: []const u8,
    vendor_dir: []const u8,
    pkg: Manifest,
    anchor: Anchor,
    pkg_rel: []const u8,
    is_root: bool,
    opts: Options,
    files: *std.ArrayList(FileEntry),
) !void {
    var buf: [2]manifest.Autoload = undefined;
    for (blocksOf(pkg, is_root, opts, &buf)) |block| {
        for (block.files) |raw| {
            // The identifier hashes the path AFTER the prepend rule, because
            // Composer's `getFileIdentifier` is given the rewritten `$path`.
            const f = try effectivePath(allocator, io, base_dir, vendor_dir, anchor, pkg_rel, pkg.target_dir, is_root, raw);
            try files.append(allocator, .{
                .id = try pkg.fileIdentifier(allocator, f),
                .path = .{ .anchor = anchor, .rel = try joinRel(allocator, pkg_rel, f) },
            });
        }
    }
}

// ── target-dir ───────────────────────────────────────────────────────────────

/// The installed set with `target-dir` taken off each package's install path.
///
/// `AutoloadGenerator::parseAutoloadsType` cuts `strlen('/'.$targetDir)` bytes
/// from the end of the path whenever the target is not null, and it does that
/// blind rather than after checking the suffix. `getIncludePathsFile` does the
/// same but only when the target is non-empty, so `require_nonempty` selects
/// that second spelling. An empty target therefore strips a single byte from
/// the rule pass and nothing from the include pass — which is what Composer
/// does, and a fixture pins it.
fn stripTargetDirs(allocator: std.mem.Allocator, installed: []const Manifest, require_nonempty: bool) ![]const Manifest {
    var any = false;
    for (installed) |m| {
        if (targetOf(m, require_nonempty) != null) any = true;
    }
    if (!any) return installed;

    const out = try allocator.alloc(Manifest, installed.len);
    @memcpy(out, installed);
    for (out) |*m| {
        const target = targetOf(m.*, require_nonempty) orelse continue;
        const cut = 1 + target.len;
        const len = if (m.install_path.len >= cut) m.install_path.len - cut else 0;
        m.install_path = m.install_path[0..len];
    }
    return out;
}

fn targetOf(m: Manifest, require_nonempty: bool) ?[]const u8 {
    const t = m.target_dir orelse return null;
    if (require_nonempty and t.len == 0) return null;
    return t;
}

/// `AutoloadGenerator::validatePackage`: a psr-4 rule and a target-dir in the
/// same installed package cannot both be honoured, so Composer refuses. Null
/// when there is no such package.
pub fn psrRefusal(allocator: std.mem.Allocator, installed: []const Manifest) !?[]const u8 {
    for (installed) |m| {
        if (m.target_dir == null or m.autoload.psr4.len == 0) continue;
        return try std.fmt.allocPrint(
            allocator,
            "PSR-4 autoloading is incompatible with the target-dir property, remove the target-dir in package '{s}'.",
            .{m.name},
        );
    }
    return null;
}

/// Whether PHP's `is_readable` would say yes — `access(R_OK)`, which follows
/// symlinks and answers for a directory as well as a file.
fn isReadable(io: Io, path: []const u8) bool {
    Dir.cwd().access(io, path, .{ .read = true }) catch return false;
    return true;
}

/// Composer's prepend rule, `AutoloadGenerator::parseAutoloadsType`, for the
/// three keys that name files: `files`, `classmap` and `exclude-from-classmap`.
///
/// The condition is exact: the package's target dir is TRUTHY (so "" and "0"
/// do nothing) AND `isReadable(<installPath>/<path>)` is false, where the install
/// path is the one already stripped of the target. Then:
///
///   * a dependency's path is rewritten to `<target>/<path>`. Composer does NOT
///     check that the rewritten path exists; the rewrite is unconditional once
///     the original is unreadable.
///   * the ROOT package's path has a leading `<target>` removed instead, and its
///     readability probe is `/<path>` because Composer hands it an empty install
///     path. This is reproduced as written.
///
/// A readable path is returned untouched, which is what stops the rule firing
/// on a file that exists at the stripped location.
fn effectivePath(
    allocator: std.mem.Allocator,
    io: Io,
    base_dir: []const u8,
    vendor_dir: []const u8,
    anchor: Anchor,
    pkg_rel: []const u8,
    target: ?[]const u8,
    is_root: bool,
    raw: []const u8,
) ![]const u8 {
    const t = target orelse return raw;
    if (t.len == 0 or std.mem.eql(u8, t, "0")) return raw; // PHP: "" and "0" are false

    if (is_root) {
        const probe = try std.fmt.allocPrint(allocator, "/{s}", .{raw});
        if (isReadable(io, probe)) return raw;
        // `preg_quote` of the target with each separator matching either kind.
        var s = std.mem.trimStart(u8, raw, "\\/");
        if (matchesDirPrefix(s, t)) |n| s = s[n..];
        return std.mem.trimStart(u8, s, "\\/");
    }

    const anchor_dir = if (anchor == .vendor) vendor_dir else base_dir;
    const probe = try std.fmt.allocPrint(allocator, "{s}{s}/{s}", .{ anchor_dir, pkg_rel, raw });
    if (isReadable(io, probe)) return raw;
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ t, raw });
}

/// The length of `target` matched at the start of `path`, where a separator in
/// either string matches a separator of either kind — Composer's
/// `str_replace(['/', '\\'], '<dirsep>', ...)` followed by `[\\/]`.
fn matchesDirPrefix(path: []const u8, target: []const u8) ?usize {
    if (path.len < target.len) return null;
    for (target, 0..) |c, i| {
        const p = path[i];
        const sep_c = c == '/' or c == '\\';
        const sep_p = p == '/' or p == '\\';
        if (sep_c) {
            if (!sep_p) return null;
        } else if (c != p) return null;
    }
    return target.len;
}

/// Collect one package's psr-4, psr-0 and classmap rules.
fn collectRules(
    allocator: std.mem.Allocator,
    io: Io,
    base_dir: []const u8,
    vendor_dir: []const u8,
    pkg: Manifest,
    anchor: Anchor,
    pkg_rel: []const u8,
    is_root: bool,
    opts: Options,
    psr4: *std.ArrayList(Psr),
    psr0: *std.ArrayList(Psr),
    classes: *std.ArrayList(ClassEntry),
    refusal: *?[]const u8,
) !void {
    var buf: [2]manifest.Autoload = undefined;
    const blocks = blocksOf(pkg, is_root, opts, &buf);

    // The exclusion list is resolved to absolute prefixes once, because it is
    // consulted against every file the classmap scan visits.
    const exclusions = try absExclusions(allocator, io, base_dir, vendor_dir, anchor, pkg_rel, pkg.target_dir, is_root, blocks);

    for (blocks) |block| {
        for (block.psr4) |rule| {
            try noteIntegerKey(allocator, pkg, "psr-4", rule.prefix, refusal);
            try psr4.append(allocator, .{
                .prefix = namespaceKey(rule.prefix),
                .paths = try relPaths(allocator, anchor, pkg_rel, rule.paths),
            });
        }
        for (block.psr0) |rule| {
            try noteIntegerKey(allocator, pkg, "psr-0", rule.prefix, refusal);
            try psr0.append(allocator, .{
                .prefix = namespaceKey(rule.prefix),
                .paths = try relPaths(allocator, anchor, pkg_rel, rule.paths),
            });
        }

        // `classmap` entries are always scanned; psr-4/psr-0 roots only under -o.
        for (block.classmap) |raw| {
            const entry = try effectivePath(allocator, io, base_dir, vendor_dir, anchor, pkg_rel, pkg.target_dir, is_root, raw);
            const scan = try classmapScan(allocator, io, base_dir, vendor_dir, anchor, pkg_rel, entry, is_root);
            if (scan.refusal) |msg| {
                if (refusal.* == null) refusal.* = msg;
            }
            for (scan.entries) |e| {
                try scanInto(allocator, io, base_dir, vendor_dir, anchor, pkg_rel, e, exclusions, .classmap, classes, refusal);
            }
        }
        if (opts.optimize) {
            for (block.psr4) |rule| for (rule.paths) |p| {
                try scanInto(allocator, io, base_dir, vendor_dir, anchor, pkg_rel, p, exclusions, .{ .psr = .{ .kind = .psr4, .prefix = namespaceKey(rule.prefix) } }, classes, refusal);
            };
            for (block.psr0) |rule| for (rule.paths) |p| {
                try scanInto(allocator, io, base_dir, vendor_dir, anchor, pkg_rel, p, exclusions, .{ .psr = .{ .kind = .psr0, .prefix = namespaceKey(rule.prefix) } }, classes, refusal);
            };
        }
    }
}

/// The namespace as Composer's loader keys it: `AutoloadGenerator::parseAutoloadsType`
/// runs `ltrim($namespace, '\\')` on every psr-4 and psr-0 key before it is used.
/// The root's target-dir loader is the one place the raw key is written instead,
/// and it reads `root.autoload.psr0` directly rather than this.
fn namespaceKey(prefix: []const u8) []const u8 {
    return std.mem.trimStart(u8, prefix, "\\");
}

/// A psr-4 or psr-0 key that PHP stores as an integer. Composer then calls
/// `ltrim()` on it under `strict_types`, which throws a TypeError, so the dump
/// fails; ppkg refuses it rather than write an autoloader Composer would not.
fn noteIntegerKey(
    allocator: std.mem.Allocator,
    pkg: Manifest,
    kind: []const u8,
    prefix: []const u8,
    refusal: *?[]const u8,
) !void {
    if (refusal.* != null or !isPhpIntKey(prefix)) return;
    refusal.* = try std.fmt.allocPrint(
        allocator,
        "the {s} key \"{s}\" in package {s} is an integer to PHP, and Composer fails on it with a TypeError. Rename the namespace.",
        .{ kind, prefix, pkg.name },
    );
}

/// Whether PHP's array-key rule makes this string an integer key: a canonical
/// decimal, no leading zero, no sign except a minus on a non-zero value, within
/// int64. `"007"`, `"+5"` and `"-0"` stay strings.
fn isPhpIntKey(s: []const u8) bool {
    const v = std.fmt.parseInt(i64, s, 10) catch return false;
    var buf: [24]u8 = undefined;
    const canon = std.fmt.bufPrint(&buf, "{d}", .{v}) catch return false;
    return std.mem.eql(u8, canon, s);
}

/// The path Composer names a classmap entry by in its own error messages:
/// `AutoloadGenerator::parseAutoloadsType` builds `$installPath.'/'.$path`, so a
/// dependency's entry is an absolute path, and the root's is the path as written,
/// with an empty one written as `.`.
fn displayPath(
    allocator: std.mem.Allocator,
    base_dir: []const u8,
    vendor_dir: []const u8,
    anchor: Anchor,
    pkg_rel: []const u8,
    entry: []const u8,
    is_root: bool,
) ![]const u8 {
    if (is_root) return if (entry.len == 0) "." else entry;
    const install = try std.fmt.allocPrint(allocator, "{s}{s}", .{ if (anchor == .vendor) vendor_dir else base_dir, pkg_rel });
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ install, entry });
}

/// What one `classmap` entry scans, as Composer's `ClassMapGenerator::scanPaths`
/// decides it, in `AutoloadGenerator::dump`, which has no try around it:
///
///   1. a path that is a FILE scans;
///   2. a path that is a DIRECTORY scans, even if its name holds a `*`;
///   3. a path with a `*` is a GLOB — `Finder::in()` expands it with
///      `glob(GLOB_BRACE|GLOB_ONLYDIR)`, scans every match, and throws when
///      nothing matches (`The "…" directory does not exist.`);
///   4. anything else throws `Could not scan for classes inside …`.
///
/// `entries` are the paths to scan, relative to the package directory. A
/// refusal is the message the dump fails with, and it leaves `entries` empty.
const ClassmapScan = struct {
    entries: []const []const u8,
    refusal: ?[]const u8 = null,
};

fn classmapScan(
    allocator: std.mem.Allocator,
    io: Io,
    base_dir: []const u8,
    vendor_dir: []const u8,
    anchor: Anchor,
    pkg_rel: []const u8,
    entry: []const u8,
    is_root: bool,
) !ClassmapScan {
    const anchor_dir = if (anchor == .vendor) vendor_dir else base_dir;
    const rel = try joinRel(allocator, pkg_rel, entry);
    const abs = try std.fmt.allocPrint(allocator, "{s}{s}", .{ anchor_dir, rel });
    const display = try displayPath(allocator, base_dir, vendor_dir, anchor, pkg_rel, entry, is_root);
    const single = try allocator.dupe([]const u8, &.{entry});

    if (Dir.cwd().statFile(io, abs, .{})) |st| {
        if (st.kind == .file) return .{ .entries = single };
        if (st.kind == .directory) {
            // An unreadable directory is stat-able, so Composer's failure is the
            // directory read, and it is reported as that.
            //
            // `.iterate = true` is what makes this a test of READABILITY. Opened
            // without it, a mode-000 directory still opens on Linux and only
            // fails on macOS, so the same permission error surfaced here on one
            // platform — naming the declared `locked/` — and from scanTree below
            // on the other, naming the resolved absolute path. One condition,
            // two messages, decided by the host. Measured 2026-12-13 on
            // ubuntu-26.04 against macOS.
            var d = Dir.cwd().openDir(io, abs, .{ .iterate = true }) catch |e| return .{
                .entries = &.{},
                .refusal = try std.fmt.allocPrint(
                    allocator,
                    "Could not read \"{s}\" for the classmap: {s}.",
                    .{ display, @errorName(e) },
                ),
            };
            d.close(io);
            return .{ .entries = single };
        }
    } else |_| {}

    if (std.mem.indexOfScalar(u8, entry, '*') != null) {
        const base = try std.fmt.allocPrint(allocator, "{s}{s}", .{ anchor_dir, pkg_rel });
        const matches = try globDirs(allocator, io, base, entry);
        if (matches.len == 0) return .{
            .entries = &.{},
            .refusal = try std.fmt.allocPrint(allocator, "The \"{s}\" directory does not exist.", .{display}),
        };
        return .{ .entries = matches };
    }
    return .{
        .entries = &.{},
        .refusal = try std.fmt.allocPrint(
            allocator,
            "Could not scan for classes inside \"{s}\" which does not appear to be a file nor a folder",
            .{display},
        ),
    };
}

/// `glob($pattern, GLOB_BRACE | GLOB_ONLYDIR | GLOB_NOSORT)` over `base`, as
/// Composer's Finder runs it, with the results sorted. Each match is returned
/// relative to `base`, without a leading or trailing separator.
///
/// Measured against Composer 2.11.2: `sr*/` matches `src/`; `src/{a,b}*/` expands
/// the braces; a `*` does not match a name starting with `.`; a `*.php` pattern
/// matches only files, so ONLYDIR leaves nothing. Results are sorted in byte
/// order. PHP's `sort()` compares numeric strings numerically, which this does
/// not reproduce — see COMPOSER-PARITY, not verified here.
fn globDirs(
    allocator: std.mem.Allocator,
    io: Io,
    base: []const u8,
    pattern: []const u8,
) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (try expandBraces(allocator, pattern)) |p| {
        var prefixes: std.ArrayList([]const u8) = .empty;
        try prefixes.append(allocator, "");
        var segs = std.mem.splitScalar(u8, std.mem.trim(u8, p, "/"), '/');
        while (segs.next()) |seg| {
            if (seg.len == 0) continue;
            var next: std.ArrayList([]const u8) = .empty;
            for (prefixes.items) |prefix| {
                if (!hasGlobChars(seg)) {
                    const cand = try joinPrefix(allocator, prefix, seg);
                    if (isDirectory(io, try std.fmt.allocPrint(allocator, "{s}/{s}", .{ base, cand })))
                        try next.append(allocator, cand);
                    continue;
                }
                const dir_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ base, prefix });
                var d = Dir.cwd().openDir(io, if (prefix.len == 0) base else dir_path, .{ .iterate = true }) catch continue;
                defer d.close(io);
                var it = d.iterate();
                while (try it.next(io)) |entry| {
                    if (entry.name.len > 0 and entry.name[0] == '.' and seg[0] != '.') continue;
                    if (!segMatch(seg, entry.name)) continue;
                    const cand = try joinPrefix(allocator, prefix, entry.name);
                    if (isDirectory(io, try std.fmt.allocPrint(allocator, "{s}/{s}", .{ base, cand })))
                        try next.append(allocator, cand);
                }
            }
            prefixes = next;
        }
        for (prefixes.items) |m| if (m.len > 0) try out.append(allocator, m);
    }
    std.mem.sort([]const u8, out.items, {}, lessBytes);
    return out.toOwnedSlice(allocator);
}

fn lessBytes(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn joinPrefix(allocator: std.mem.Allocator, prefix: []const u8, name: []const u8) ![]const u8 {
    if (prefix.len == 0) return allocator.dupe(u8, name);
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ prefix, name });
}

fn hasGlobChars(seg: []const u8) bool {
    return std.mem.indexOfAny(u8, seg, "*?[{") != null;
}

/// Brace expansion as `GLOB_BRACE` does it: `{a,b}` becomes two patterns,
/// nested braces expand recursively. An unmatched `{` is literal.
fn expandBraces(allocator: std.mem.Allocator, pattern: []const u8) ![]const []const u8 {
    // `&.{pattern}` would be a pointer to a TEMPORARY: the anonymous array
    // lives in this frame, so returning it hands the caller a dangling slice.
    // Debug leaves the bytes behind and the bug is invisible; ReleaseSafe —
    // which is what a release ships — reuses the frame, and the caller's
    // `splitScalar` then walks off the end of garbage and segfaults. Measured:
    // a classmap glob with no braces at all, `sr*/`, crashed `ppkg autoload`
    // in ReleaseSafe and passed in Debug. Allocate instead.
    const open = std.mem.indexOfScalar(u8, pattern, '{') orelse
        return allocator.dupe([]const u8, &.{pattern});
    var depth: usize = 0;
    var close: ?usize = null;
    for (pattern[open..], open..) |c, i| {
        if (c == '{') depth += 1;
        if (c == '}') {
            depth -= 1;
            if (depth == 0) {
                close = i;
                break;
            }
        }
    }
    const end = close orelse return allocator.dupe([]const u8, &.{pattern});

    var out: std.ArrayList([]const u8) = .empty;
    var start = open + 1;
    var d: usize = 0;
    var i = open + 1;
    while (i <= end) : (i += 1) {
        const c = if (i == end) ',' else pattern[i];
        if (c == '{') d += 1;
        if (c == '}') d -= 1;
        if (c == ',' and d == 0) {
            const alt = pattern[start..i];
            const joined = try std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ pattern[0..open], alt, pattern[end + 1 ..] });
            for (try expandBraces(allocator, joined)) |x| try out.append(allocator, x);
            start = i + 1;
        }
    }
    return out.toOwnedSlice(allocator);
}

/// One path segment against a glob segment: `*`, `?`, and `[…]` (with `!` to
/// negate). A `[` with no `]` is literal, as in libc `fnmatch`.
fn segMatch(pat: []const u8, name: []const u8) bool {
    var pi: usize = 0;
    var ni: usize = 0;
    while (pi < pat.len) {
        const c = pat[pi];
        if (c == '*') {
            var k = ni;
            while (k <= name.len) : (k += 1) {
                if (segMatch(pat[pi + 1 ..], name[k..])) return true;
            }
            return false;
        }
        if (ni >= name.len) return false;
        if (c == '?') {
            pi += 1;
            ni += 1;
            continue;
        }
        if (c == '[') {
            if (std.mem.indexOfScalarPos(u8, pat, pi + 1, ']')) |close| {
                var body = pat[pi + 1 .. close];
                const negate = body.len > 0 and body[0] == '!';
                if (negate) body = body[1..];
                var hit = false;
                var j: usize = 0;
                while (j < body.len) {
                    if (j + 2 < body.len and body[j + 1] == '-') {
                        if (name[ni] >= body[j] and name[ni] <= body[j + 2]) hit = true;
                        j += 3;
                    } else {
                        if (name[ni] == body[j]) hit = true;
                        j += 1;
                    }
                }
                if (hit == negate) return false;
                pi = close + 1;
                ni += 1;
                continue;
            }
        }
        if (name[ni] != c) return false;
        pi += 1;
        ni += 1;
    }
    return ni == name.len;
}

/// How a scanned directory's classes are filtered.
///
/// A `classmap` rule takes everything it finds. A psr-0/psr-4 root does NOT:
/// Composer keeps only classes whose name maps back to the file they were found
/// in, and drops the rest as PSR violations. Two classes in one file — common
/// enough in real packages — means the second is deliberately absent from the
/// optimized classmap, so it keeps resolving through the psr-4 rule instead.
/// Skipping this filter produces a classmap that is a strict superset of
/// Composer's, which sounds harmless and is not: it silently changes which file
/// a class resolves from.
const ScanMode = union(enum) {
    classmap,
    psr: struct { kind: enum { psr0, psr4 }, prefix: []const u8 },
};

fn scanInto(
    allocator: std.mem.Allocator,
    io: Io,
    base_dir: []const u8,
    vendor_dir: []const u8,
    anchor: Anchor,
    pkg_rel: []const u8,
    entry: []const u8,
    exclusions: []const []const u8,
    mode: ScanMode,
    classes: *std.ArrayList(ClassEntry),
    refusal: *?[]const u8,
) !void {
    const rel = try joinRel(allocator, pkg_rel, entry);
    const anchor_dir = if (anchor == .vendor) vendor_dir else base_dir;
    const abs = try std.fmt.allocPrint(allocator, "{s}{s}", .{ anchor_dir, rel });

    var found: std.ArrayList(classmap.Found) = .empty;
    if (mode == .classmap and isRegularFile(io, abs)) {
        // Composer scans a classmap FILE whatever its extension: `is_file` hands
        // the path to the scanner as-is. classmap.scanTree reads only *.php, so
        // a file is read here, with the same exclusion test scanTree applies.
        if (!classmap.excludedPath(abs, exclusions)) {
            if (Dir.cwd().readFileAlloc(io, abs, allocator, .limited(8 * 1024 * 1024))) |src| {
                try classmap.scanSource(allocator, src, abs, &found);
            } else |e| {
                // PhpFileParser: an unreadable file throws, and the dump exits 1.
                if (refusal.* == null) refusal.* = try std.fmt.allocPrint(
                    allocator,
                    "File at \"{s}\" is not readable, check its permissions ({s}).",
                    .{ abs, @errorName(e) },
                );
            }
        }
    } else if (mode == .psr and !isDirectory(io, abs)) {
        // AutoloadGenerator::dump: `if (!is_dir($dir)) continue;`. A psr root that is
        // not a folder is skipped, not scanned, so it is not a failure.
    } else {
        // A folder under this one that cannot be read is a failed scan in Composer
        // (its RecursiveDirectoryIterator throws, and the dump exits 1). scanTree
        // keeps walking and reports the first such failure, which is refused here.
        var failure: ?classmap.Failure = null;
        try classmap.scanTree(allocator, io, abs, exclusions, &found, &failure);
        if (failure) |f| {
            if (refusal.* == null) refusal.* = if (f.is_file)
                try std.fmt.allocPrint(allocator, "File at \"{s}\" is not readable, check its permissions ({s}).", .{ f.path, @errorName(f.err) })
            else
                try std.fmt.allocPrint(allocator, "Could not read \"{s}\" for the classmap: {s}.", .{ f.path, @errorName(f.err) });
        }
    }

    // scanTree walks a file's declarations consecutively, so a run of equal
    // paths is one file — which is the unit Composer's filter works on.
    var i: usize = 0;
    while (i < found.items.len) {
        var j = i;
        while (j < found.items.len and std.mem.eql(u8, found.items[j].path, found.items[i].path)) j += 1;
        try acceptFile(allocator, found.items[i..j], abs, anchor, anchor_dir, mode, classes);
        i = j;
    }
}

/// `is_file()`: a regular file, following symlinks, as PHP's stat does.
fn isRegularFile(io: Io, path: []const u8) bool {
    const st = Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind == .file;
}

/// `is_dir()`: a directory, following symlinks.
fn isDirectory(io: Io, path: []const u8) bool {
    const st = Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind == .directory;
}

/// Apply the psr conformance rule to the classes found in ONE file.
fn acceptFile(
    allocator: std.mem.Allocator,
    file_classes: []const classmap.Found,
    base_abs: []const u8,
    anchor: Anchor,
    anchor_dir: []const u8,
    mode: ScanMode,
    classes: *std.ArrayList(ClassEntry),
) !void {
    const path = file_classes[0].path;
    if (!std.mem.startsWith(u8, path, anchor_dir)) return;
    const anchored: Path = .{ .anchor = anchor, .rel = path[anchor_dir.len..] };

    const psr = switch (mode) {
        .classmap => {
            for (file_classes) |f| try classes.append(allocator, .{ .fqcn = f.fqcn, .path = anchored, .abs = f.path });
            return;
        },
        .psr => |p| p,
    };

    // The file's path below the rule's directory, extension removed —
    // `Bridge/Symfony/LetMigrateBundle` for a class expected to be named
    // `<prefix>Bridge\Symfony\LetMigrateBundle`.
    if (path.len <= base_abs.len) return;
    var real_sub = path[base_abs.len..];
    real_sub = std.mem.trimStart(u8, real_sub, "/");
    if (std.mem.lastIndexOfScalar(u8, real_sub, '.')) |dot| real_sub = real_sub[0..dot];

    var valid: std.ArrayList(ClassEntry) = .empty;
    for (file_classes) |f| {
        const sub_path = (try expectedSubPath(allocator, f.fqcn, psr.prefix, psr.kind == .psr0)) orelse continue;
        if (std.mem.eql(u8, sub_path, real_sub)) {
            try valid.append(allocator, .{ .fqcn = f.fqcn, .path = anchored, .abs = f.path });
        }
    }

    // Composer's rule is all-or-nothing per file: with no conforming class it
    // records violations and contributes nothing, rather than half the file.
    if (valid.items.len == 0) return;
    try classes.appendSlice(allocator, valid.items);
}

/// The path a class name implies under its psr rule, or null when it cannot
/// belong to that rule at all.
fn expectedSubPath(
    allocator: std.mem.Allocator,
    fqcn: []const u8,
    prefix: []const u8,
    psr0: bool,
) !?[]const u8 {
    if (prefix.len > 0 and !std.mem.startsWith(u8, fqcn, prefix)) return null;
    const sub = if (prefix.len > 0) fqcn[prefix.len..] else fqcn;

    var out = try allocator.alloc(u8, sub.len);
    if (psr0) {
        // psr-0 turns underscores in the CLASS name (not the namespace) into
        // directory separators as well.
        const split = std.mem.lastIndexOfScalar(u8, sub, '\\');
        for (sub, 0..) |c, i| {
            const in_class_name = if (split) |at| i > at else true;
            out[i] = if (c == '\\' or (in_class_name and c == '_')) '/' else c;
        }
    } else {
        for (sub, 0..) |c, i| out[i] = if (c == '\\') '/' else c;
    }
    return out;
}

fn absExclusions(
    allocator: std.mem.Allocator,
    io: Io,
    base_dir: []const u8,
    vendor_dir: []const u8,
    anchor: Anchor,
    pkg_rel: []const u8,
    target: ?[]const u8,
    is_root: bool,
    blocks: []const manifest.Autoload,
) ![]const []const u8 {
    const anchor_dir = if (anchor == .vendor) vendor_dir else base_dir;

    var out: std.ArrayList([]const u8) = .empty;
    for (blocks) |b| for (b.exclude) |raw| {
        // The prepend rule applies to exclusions too, as Composer applies it to
        // the raw `$path`, before the pattern is built.
        const e = try effectivePath(allocator, io, base_dir, vendor_dir, anchor, pkg_rel, target, is_root, raw);
        // Composer (`AutoloadGenerator::parseAutoloadsType`) turns the entry into
        // a REGEX: `\` becomes `/`, runs of `/` collapse, the outer `/` are
        // trimmed, and the result is prefixed with the package directory. The
        // `*` and `**` wildcards are kept and matched by `classmap.excludedPath`.
        // A pattern is never dropped for containing a wildcard.
        const normalised = try normaliseExclusion(allocator, e);
        if (normalised.len == 0) continue;

        const rel = try joinRel(allocator, pkg_rel, normalised);
        try out.append(allocator, try std.fmt.allocPrint(allocator, "{s}{s}", .{ anchor_dir, rel }));
    };
    return out.toOwnedSlice(allocator);
}

/// Composer's normalisation of an `exclude-from-classmap` path before it becomes
/// a regex: `\` to `/`, runs of `/` collapsed, the outer `/` trimmed. Wildcards
/// are left alone; they are matched, not stripped.
fn normaliseExclusion(allocator: std.mem.Allocator, raw: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (raw) |c| {
        const ch: u8 = if (c == '\\') '/' else c;
        if (ch == '/' and out.items.len > 0 and out.items[out.items.len - 1] == '/') continue;
        try out.append(allocator, ch);
    }
    return std.mem.trim(u8, out.items, "/");
}

/// Where a package's files are, and which anchor the generated paths use.
///
/// `installed.json` spells `install-path` relative to `vendor/composer/`, and
/// THREE directions occur:
///
///   * `../guzzlehttp/guzzle` climbs out to `vendor/guzzlehttp/guzzle`;
///   * `./installers` sits alongside, at `vendor/composer/installers` —
///     Composer's own packages land there, so stripping a leading `../` gets
///     the first right and this one silently wrong;
///   * `../../web/app/plugins/one` leaves the vendor directory ENTIRELY, which
///     is what `extra.installer-paths` does. That path cannot be written as
///     `$vendorDir . '/…'` at all: Composer anchors it at `$baseDir`, and
///     emitting the vendor anchor produces an autoloader whose every rule for
///     that package points at a directory that does not exist.
///
/// So the path is resolved segment by segment from `composer/`, and the anchor
/// is chosen by whether the result is still inside the vendor directory.
fn packageDir(allocator: std.mem.Allocator, pkg: Manifest) !Path {
    if (pkg.install_path.len == 0) {
        // No install-path recorded: Composer's default layout is vendor/<name>.
        if (pkg.name.len == 0) return .{ .anchor = .vendor, .rel = "" };
        return .{ .anchor = .vendor, .rel = try std.fmt.allocPrint(allocator, "/{s}", .{pkg.name}) };
    }

    var segments: std.ArrayList([]const u8) = .empty;
    try segments.append(allocator, "composer");

    // How far above the vendor directory the path climbed. `vendor/composer`
    // is one level in, so a path that pops past it is outside vendor.
    var escaped: usize = 0;

    var it = std.mem.tokenizeScalar(u8, pkg.install_path, '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (segments.items.len > 0) {
                _ = segments.pop();
            } else {
                escaped += 1;
            }
            continue;
        }
        try segments.append(allocator, seg);
    }

    var out: std.ArrayList(u8) = .empty;
    for (segments.items) |seg| {
        try out.append(allocator, '/');
        try out.appendSlice(allocator, seg);
    }

    // Exactly one level out of `vendor/` is the project root, which is the only
    // case `installer-paths` produces and the only one `$baseDir` names. Two or
    // more would be above the project entirely — no anchor exists for that, and
    // Composer does not generate one either, so the vendor anchor is kept and
    // the path is left visibly wrong rather than silently rewritten.
    const anchor: Anchor = if (escaped == 1) .base else .vendor;
    return .{ .anchor = anchor, .rel = try out.toOwnedSlice(allocator) };
}

fn relPaths(
    allocator: std.mem.Allocator,
    anchor: Anchor,
    pkg_rel: []const u8,
    paths: []const []const u8,
) ![]const Path {
    var out: std.ArrayList(Path) = .empty;
    for (paths) |p| {
        try out.append(allocator, .{ .anchor = anchor, .rel = try joinRel(allocator, pkg_rel, p) });
    }
    return out.toOwnedSlice(allocator);
}

/// Join a package-relative sub-path onto the package's own anchored path.
///
/// An empty sub-path is the package directory itself — a real psr-4 spelling
/// (`{"Foo\\": ""}`), and one that must not produce a trailing slash, because
/// Composer's loader concatenates directly onto it.
fn joinRel(allocator: std.mem.Allocator, pkg_rel: []const u8, sub: []const u8) ![]const u8 {
    const s = std.mem.trim(u8, sub, "/");
    if (s.len == 0) return if (pkg_rel.len == 0) try allocator.dupe(u8, "/") else pkg_rel;
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ pkg_rel, s });
}

/// Composer's package order — `Composer\Util\PackageSorter::sortPackages`.
///
/// NOT a topological sort, and the difference is visible in the output, so it is
/// reproduced rather than approximated. Each package gets a WEIGHT computed from
/// the packages that require it:
///
///     weight(p) = - Σ over each user u of p:  (1 - weight(u))
///
/// so a package many things depend on sinks to a large negative weight and sorts
/// first. Packages of equal weight are ordered by `strnatcasecmp` on the name.
/// A requirement cycle returns 0 for the package currently being computed, which
/// is what stops the recursion.
fn sortPackages(allocator: std.mem.Allocator, packages: []const Manifest) ![]const Manifest {
    const weights = try allocator.alloc(i64, packages.len);
    const state = try allocator.alloc(State, packages.len);
    @memset(state, .unvisited);

    for (packages, 0..) |_, i| {
        weights[i] = importance(packages, weights, state, i);
    }

    const Item = struct { index: usize, weight: i64 };
    var items = try allocator.alloc(Item, packages.len);
    for (packages, 0..) |_, i| items[i] = .{ .index = i, .weight = weights[i] };

    const Ctx = struct {
        pkgs: []const Manifest,
        fn lessThan(ctx: @This(), a: Item, b: Item) bool {
            if (a.weight != b.weight) return a.weight < b.weight;
            return natCaseLess(ctx.pkgs[a.index].name, ctx.pkgs[b.index].name);
        }
    };
    // A STABLE sort, because Composer's usort tie-break is a total order on the
    // name and ours must not reorder equal keys differently.
    std.mem.sortUnstable(Item, items, Ctx{ .pkgs = packages }, Ctx.lessThan);

    var out = try allocator.alloc(Manifest, packages.len);
    for (items, 0..) |item, i| out[i] = packages[item.index];
    return out;
}

const State = enum { unvisited, computing, done };

/// The recursive half of Composer's weighting, memoised through `state`.
fn importance(packages: []const Manifest, weights: []i64, state: []State, target: usize) i64 {
    switch (state[target]) {
        .done => return weights[target],
        // A cycle contributes nothing rather than diverging — Composer's
        // `if (isset($computing[$name])) return 0;`.
        .computing => return 0,
        .unvisited => {},
    }
    state[target] = .computing;

    var weight: i64 = 0;
    const name = packages[target].name;
    for (packages, 0..) |user, i| {
        if (i == target) continue;
        if (!requires(user, name)) continue;
        weight -= 1 - importance(packages, weights, state, i);
    }

    weights[target] = weight;
    state[target] = .done;
    return weight;
}

fn requires(pkg: Manifest, name: []const u8) bool {
    for (pkg.require) |dep| {
        if (std.mem.eql(u8, dep.name, name)) return true;
    }
    return false;
}

/// PHP's `strnatcasecmp` as a less-than: digit runs compare NUMERICALLY.
///
/// Needed for real ordering, not pedantry — `symfony/polyfill-php73`,
/// `php80` and `php81` are ordered by the number, and a plain byte compare puts
/// `php8` after `php73`.
/// `strnatcasecmp` ordering, exported because `installed.php` sorts its
/// `provided` / `replaced` lists with PHP's SORT_NATURAL.
pub fn natCaseLess(a: []const u8, b: []const u8) bool {
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len and j < b.len) {
        const ca = std.ascii.toLower(a[i]);
        const cb = std.ascii.toLower(b[j]);

        if (std.ascii.isDigit(ca) and std.ascii.isDigit(cb)) {
            // Skip leading zeros, then compare run lengths, then digits.
            while (i < a.len and a[i] == '0') i += 1;
            while (j < b.len and b[j] == '0') j += 1;

            const a_start = i;
            const b_start = j;
            while (i < a.len and std.ascii.isDigit(a[i])) i += 1;
            while (j < b.len and std.ascii.isDigit(b[j])) j += 1;

            const a_run = a[a_start..i];
            const b_run = b[b_start..j];
            if (a_run.len != b_run.len) return a_run.len < b_run.len;
            if (!std.mem.eql(u8, a_run, b_run)) return std.mem.order(u8, a_run, b_run) == .lt;
            continue;
        }

        if (ca != cb) return ca < cb;
        i += 1;
        j += 1;
    }
    return (a.len - i) < (b.len - j);
}

/// Fold rules sharing a prefix into one entry, preserving directory order.
fn mergeByPrefix(allocator: std.mem.Allocator, rules: []const Psr) ![]Psr {
    var out: std.ArrayList(Psr) = .empty;

    for (rules) |rule| {
        var hit: ?usize = null;
        for (out.items, 0..) |existing, i| {
            if (std.mem.eql(u8, existing.prefix, rule.prefix)) {
                hit = i;
                break;
            }
        }
        if (hit) |i| {
            var merged: std.ArrayList(Path) = .empty;
            try merged.appendSlice(allocator, out.items[i].paths);
            try merged.appendSlice(allocator, rule.paths);
            out.items[i].paths = try merged.toOwnedSlice(allocator);
        } else {
            try out.append(allocator, rule);
        }
    }
    return out.toOwnedSlice(allocator);
}

/// What a dedupe produced: the map, and what it had to throw away.
const Deduped = struct {
    classes: []const ClassEntry,
    ambiguous: []const ambiguity.ClassAmbiguity,
    /// The map's paths, then the discarded ones. Composer assembles exactly
    /// this list before looking for case-only folder collisions.
    paths: []const []const u8,
};

/// First declaration of a class wins, matching Composer, which keeps the first
/// and warns about the rest.
///
/// `sorted` is sorted by class name with a STABLE sort, so entries for one
/// class are still in scan order and the first of them is the one Composer's
/// `addClass` would have kept. A later entry whose path is the SAME file is
/// not ambiguous — Composer's check is `$filePath !== getClassPath($class)`,
/// and one file scanned twice through two rules is one declaration.
fn dedupeClasses(allocator: std.mem.Allocator, sorted: []const ClassEntry) !Deduped {
    var out: std.ArrayList(ClassEntry) = .empty;
    var ambiguous: std.ArrayList(ambiguity.ClassAmbiguity) = .empty;
    var others: std.ArrayList([]const u8) = .empty;
    var discarded: std.ArrayList([]const u8) = .empty;

    for (sorted) |c| {
        const same = out.items.len > 0 and std.mem.eql(u8, out.items[out.items.len - 1].fqcn, c.fqcn);
        if (!same) {
            try flushAmbiguity(allocator, &out, &others, &ambiguous);
            try out.append(allocator, c);
            continue;
        }
        const kept = out.items[out.items.len - 1];
        if (std.mem.eql(u8, kept.abs, c.abs)) continue;
        try others.append(allocator, c.abs);
        try discarded.append(allocator, c.abs);
    }
    try flushAmbiguity(allocator, &out, &others, &ambiguous);

    var paths: std.ArrayList([]const u8) = .empty;
    for (out.items) |c| if (c.abs.len > 0) try paths.append(allocator, c.abs);
    try paths.appendSlice(allocator, discarded.items);

    return .{
        .classes = try out.toOwnedSlice(allocator),
        .ambiguous = try ambiguous.toOwnedSlice(allocator),
        .paths = try paths.toOwnedSlice(allocator),
    };
}

fn flushAmbiguity(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(ClassEntry),
    others: *std.ArrayList([]const u8),
    ambiguous: *std.ArrayList(ambiguity.ClassAmbiguity),
) !void {
    if (others.items.len == 0) return;
    const kept = out.items[out.items.len - 1];
    try ambiguous.append(allocator, .{
        .fqcn = kept.fqcn,
        .kept = kept.abs,
        .others = try others.toOwnedSlice(allocator),
    });
    others.* = .empty;
}

fn prefixDescending(_: void, a: Psr, b: Psr) bool {
    return std.mem.order(u8, a.prefix, b.prefix) == .gt;
}

fn classAscending(_: void, a: ClassEntry, b: ClassEntry) bool {
    return std.mem.order(u8, a.fqcn, b.fqcn) == .lt;
}

fn nameAscending(_: void, a: Manifest, b: Manifest) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

/// The suffix on `ComposerStaticInit…`, taken from the autoloader already in
/// place.
///
/// This MUST be preserved, not invented. Composer generates the suffix randomly
/// (`md5(uniqid())`) the first time and thereafter recovers it by regex from
/// `vendor/autoload.php` — and `autoload_real.php`, which this generator does
/// not rewrite, names the class literally:
///
///     \Composer\Autoload\ComposerStaticInit73f3771ab…::getInitializer($loader)
///
/// Emitting a static file under any other name leaves that call referring to a
/// class that no longer exists, and the project fatals on its very next
/// autoload. The fallback is derived from the root package rather than random so
/// that a vendor tree with no readable autoload.php still regenerates
/// reproducibly.
fn staticSuffix(
    allocator: std.mem.Allocator,
    io: Io,
    vendor_dir: []const u8,
    base_dir: []const u8,
    root: Manifest,
    opts: Options,
) ![]const u8 {
    const configured = opts.suffix;
    // `config.autoloader-suffix` outranks the file already on disk. That is
    // Composer's order and it is the whole point of the setting: a project
    // pins it so two builds of one source tree produce identical class names.
    if (configured) |s| {
        if (s.len > 0) return allocator.dupe(u8, s);
    }

    const path = try std.fs.path.join(allocator, &.{ vendor_dir, "autoload.php" });
    if (Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024 * 1024)) catch null) |content| {
        const marker = "ComposerAutoloaderInit";
        if (std.mem.indexOf(u8, content, marker)) |at| {
            const rest = content[at + marker.len ..];
            var end: usize = 0;
            while (end < rest.len and rest[end] != ':' and !std.ascii.isWhitespace(rest[end])) end += 1;
            if (end > 0) return allocator.dupe(u8, rest[0..end]);
        }
    }

    // Composer's own fallback, in its own order: the LOCK's `content-hash` when
    // there is a lock, and only then something invented. Composer invents
    // `bin2hex(random_bytes(16))`; inventing a random value here would make a
    // freshly installed tree differ from Composer's for no reason and differ
    // from itself on every run, so the derived value below stands in — it is
    // reached only by a project with no lock and no existing autoload.php.
    if (lockContentHash(allocator, io, base_dir, opts.lock_name)) |hash| return hash;

    var digest: [16]u8 = undefined;
    var h = std.crypto.hash.Md5.init(.{});
    h.update(root.name);
    h.update(":");
    h.update(base_dir);
    h.final(&digest);
    return std.fmt.allocPrint(allocator, "{x}", .{&digest});
}

/// The lock's `content-hash`, when it is one.
///
/// Composer requires it to match `^[a-f0-9]+$` before using it as a class-name
/// suffix, because the value ends up interpolated into a PHP identifier — and
/// a lock is a file anyone can edit.
fn lockContentHash(
    allocator: std.mem.Allocator,
    io: Io,
    base_dir: []const u8,
    lock_name: []const u8,
) ?[]const u8 {
    const path = std.fs.path.join(allocator, &.{ base_dir, lock_name }) catch return null;
    const body = Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024 * 1024)) catch return null;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, body, .{}) catch return null;
    if (parsed != .object) return null;

    const value = parsed.object.get("content-hash") orelse return null;
    const hash = switch (value) {
        .string => |v| v,
        else => return null,
    };
    if (hash.len == 0) return null;
    for (hash) |c| {
        if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return null;
    }
    return hash;
}

// ── --strict-psr ──────────────────────────────────────────────────────────────

/// One class whose location contradicts the psr rule that covers it.
pub const PsrViolation = struct {
    fqcn: []const u8,
    path: []const u8,
    /// The prefix whose directory it was found under.
    prefix: []const u8,
    /// That prefix's directory, absolute — the second half of Composer's
    /// `(rule: Acme\ => ./src)`.
    dir: []const u8 = "",
};

/// Classes that a psr-4 or psr-0 rule claims but could never load.
///
/// `--strict-psr`. The autoloader maps a class name to a path arithmetically,
/// so a class in the wrong file is not slow to find — it is unfindable. With
/// `-o` the classmap papers over it, which is worse than the plain failure: it
/// works in production, where the optimised autoloader is generated, and fails
/// in development, where it is not.
///
/// Reports rather than throws, because the answer is a LIST — a project fixing
/// this wants every offender, not the first one.
/// The strict-psr answer: the violations found, and the first folder or file
/// that could not be read. An unreadable one means the answer is not complete,
/// so the caller must refuse; the violations are still listed for the operator.
pub const StrictPsr = struct {
    violations: []const PsrViolation,
    unreadable: ?classmap.Failure = null,
};

/// Composer's `--strict-psr` scan with the unreadable case kept as data.
/// A psr root that is not a folder is skipped (`if (!is_dir($dir)) continue;`),
/// as AutoloadGenerator does; a folder under a root that cannot be read is
/// recorded and the walk continues, so one bad subfolder does not hide the
/// violations in the rest of the root.
pub fn strictPsrScan(
    allocator: std.mem.Allocator,
    io: Io,
    p: Plan,
    base_dir: []const u8,
    vendor_dir: []const u8,
) !StrictPsr {
    var out: std.ArrayList(PsrViolation) = .empty;
    var unreadable: ?classmap.Failure = null;

    for (p.psr4) |rule| {
        for (rule.paths) |dir| {
            const abs = try absoluteOf(allocator, dir, base_dir, vendor_dir);
            if (!isDirectory(io, abs)) continue;
            var found: std.ArrayList(classmap.Found) = .empty;
            var failure: ?classmap.Failure = null;
            try classmap.scanTree(allocator, io, abs, &.{}, &found, &failure);
            if (failure) |f| {
                if (unreadable == null) unreadable = f;
            }

            for (found.items) |f| {
                if (psr4Matches(allocator, rule.prefix, abs, f)) continue;
                // One directory may be claimed by several prefixes — a package
                // that maps both `Acme\` and `Acme\Legacy\` at the same root.
                // A class the OTHER rule can load is loadable, so it is not
                // reported: the question is whether the autoloader can find it,
                // not whether this particular rule can.
                if (try loadableByAnother(allocator, p, base_dir, vendor_dir, rule.prefix, f)) continue;
                try out.append(allocator, .{ .fqcn = f.fqcn, .path = f.path, .prefix = rule.prefix, .dir = abs });
            }
        }
    }

    return .{ .violations = try out.toOwnedSlice(allocator), .unreadable = unreadable };
}

/// `strictPsrScan` for a caller that can only report a list. An unreadable
/// folder is an error here, not an empty list, so it cannot look like a pass.
pub fn strictPsrViolations(
    allocator: std.mem.Allocator,
    io: Io,
    p: Plan,
    base_dir: []const u8,
    vendor_dir: []const u8,
) ![]const PsrViolation {
    const s = try strictPsrScan(allocator, io, p, base_dir, vendor_dir);
    if (s.unreadable != null) return error.UnreadableFolder;
    return s.violations;
}

/// Does `found` sit where psr-4 says a class of that name must?
///
/// The rule: strip the prefix from the class name, replace `\` with `/`, append
/// `.php`, and that is the path under the rule's directory. A class that does
/// not start with the prefix at all is NOT a violation — a directory may hold
/// several rules' worth of code, and another rule may well claim it.
fn psr4Matches(
    allocator: std.mem.Allocator,
    prefix: []const u8,
    dir: []const u8,
    found: classmap.Found,
) bool {
    if (!std.mem.startsWith(u8, found.fqcn, prefix)) return false;

    const rest = found.fqcn[prefix.len..];
    var want: std.ArrayList(u8) = .empty;
    want.appendSlice(allocator, dir) catch return true;
    want.append(allocator, '/') catch return true;
    for (rest) |c| want.append(allocator, if (c == '\\') '/' else c) catch return true;
    want.appendSlice(allocator, ".php") catch return true;

    return std.mem.eql(u8, want.items, found.path);
}

/// Can some OTHER psr-4 rule load this class from where it sits?
fn loadableByAnother(
    allocator: std.mem.Allocator,
    p: Plan,
    base_dir: []const u8,
    vendor_dir: []const u8,
    skip_prefix: []const u8,
    found: classmap.Found,
) !bool {
    for (p.psr4) |rule| {
        if (std.mem.eql(u8, rule.prefix, skip_prefix)) continue;
        for (rule.paths) |dir| {
            const abs = try absoluteOf(allocator, dir, base_dir, vendor_dir);
            if (psr4Matches(allocator, rule.prefix, abs, found)) return true;
        }
    }
    return false;
}

/// A generated `Path` back to an absolute one.
fn absoluteOf(
    allocator: std.mem.Allocator,
    p: Path,
    base_dir: []const u8,
    vendor_dir: []const u8,
) ![]const u8 {
    const anchor_dir = switch (p.anchor) {
        .base => base_dir,
        .vendor => vendor_dir,
    };
    if (p.rel.len == 0) return anchor_dir;
    return std.fmt.allocPrint(allocator, "{s}{s}", .{ anchor_dir, p.rel });
}

// ── rendering ─────────────────────────────────────────────────────────────────

const header_fmt =
    \\<?php
    \\
    \\// {s} @generated by Composer
    \\
    \\$vendorDir = {s};
    \\$baseDir = {s};
    \\
    \\return array(
    \\
;

/// The four-line preamble every non-static generated file opens with.
fn appendHeader(allocator: std.mem.Allocator, out: *std.ArrayList(u8), name: []const u8, a: Anchors) !void {
    try out.print(allocator, header_fmt, .{ name, a.vendor_code, a.base_code });
}

/// The five generated files, named so a caller can render one at a time.
pub const Which = enum {
    psr4,
    psr0,
    classmap,
    files,
    include_paths,
    static,

    pub fn fileName(self: Which) []const u8 {
        return switch (self) {
            .psr4 => "autoload_psr4.php",
            .psr0 => "autoload_namespaces.php",
            .classmap => "autoload_classmap.php",
            .files => "autoload_files.php",
            .include_paths => "include_paths.php",
            .static => "autoload_static.php",
        };
    }

    /// Written only when the project has entries for it, and DELETED when it
    /// does not — Composer `unlink`s both, and a stale one is not inert:
    /// `autoload_real.php` is generated to `require` exactly the files that
    /// exist, so a leftover describes paths that are no longer in the tree.
    pub fn conditional(self: Which) bool {
        return self == .files or self == .include_paths;
    }
};

/// Render one file's contents.
///
/// Public so `--check` can compare against disk without writing, which is how
/// the parity claim in this file's header is actually verified.
pub fn renderFor(allocator: std.mem.Allocator, p: Plan, which: Which) ![]const u8 {
    return switch (which) {
        .psr4 => renderPsr(allocator, which.fileName(), p.psr4, p.anchors),
        .psr0 => renderPsr(allocator, which.fileName(), p.psr0, p.anchors),
        .classmap => renderClassmap(allocator, p.classes, p.anchors),
        .files => renderFiles(allocator, p.files, p.anchors),
        .include_paths => renderIncludePaths(allocator, p.include_paths, p.anchors),
        .static => renderStatic(allocator, p),
    };
}

/// Is this file one the project actually has content for?
fn hasContentFor(p: Plan, which: Which) bool {
    return switch (which) {
        .files => p.files.len > 0,
        .include_paths => p.include_paths.len > 0,
        else => true,
    };
}

/// Write the generated files into `<vendor_dir>/composer/`.
///
/// Four of the five are unconditional. `autoload_files.php` is written only
/// when the project has `autoload.files` entries, and DELETED otherwise —
/// which is what `AutoloadGenerator` does, and it is not cosmetic: the
/// companion `autoload_real.php` reads `ComposerStaticInit…::$files`, and a
/// stale `autoload_files.php` left behind by a previous install describes files
/// that are no longer in the tree.
pub fn write(allocator: std.mem.Allocator, io: Io, vendor_dir: []const u8, p: Plan) !void {
    const dir = try std.fs.path.join(allocator, &.{ vendor_dir, "composer" });

    // std.enums.values rather than std.meta.fields: the Zig 0.17 dev build
    // hkm-kernel compiles this package with turns meta.fields into a compile
    // error, and values() has the same signature on 0.16 and 0.17.
    for (std.enums.values(Which)) |which| {
        if (which.conditional() and !hasContentFor(p, which)) {
            const stale = try std.fs.path.join(allocator, &.{ dir, which.fileName() });
            Dir.cwd().deleteFile(io, stale) catch {};
        } else {
            try writeFile(allocator, io, dir, which.fileName(), try renderFor(allocator, p, which));
        }
    }
}

fn writeFile(allocator: std.mem.Allocator, io: Io, dir: []const u8, name: []const u8, body: []const u8) !void {
    const path = try std.fs.path.join(allocator, &.{ dir, name });
    const util = @import("util.zig");
    try util.writeFileAtomic(io, path, body);
}

fn renderPsr(allocator: std.mem.Allocator, name: []const u8, rules: []const Psr, anchors: Anchors) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try appendHeader(allocator, &out, name, anchors);

    for (rules) |rule| {
        try out.appendSlice(allocator, "    '");
        try appendPhpSingle(allocator, &out, rule.prefix);
        try out.appendSlice(allocator, "' => array(");
        for (rule.paths, 0..) |path, i| {
            if (i > 0) try out.appendSlice(allocator, ", ");
            try appendDollarPath(allocator, &out, path);
        }
        try out.appendSlice(allocator, "),\n");
    }

    try out.appendSlice(allocator, ");\n");
    return out.toOwnedSlice(allocator);
}

fn renderClassmap(allocator: std.mem.Allocator, classes: []const ClassEntry, anchors: Anchors) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try appendHeader(allocator, &out, "autoload_classmap.php", anchors);

    for (classes) |c| {
        try out.appendSlice(allocator, "    '");
        try appendPhpSingle(allocator, &out, c.fqcn);
        try out.appendSlice(allocator, "' => ");
        try appendDollarPath(allocator, &out, c.path);
        try out.appendSlice(allocator, ",\n");
    }

    try out.appendSlice(allocator, ");\n");
    return out.toOwnedSlice(allocator);
}

fn renderFiles(allocator: std.mem.Allocator, files: []const FileEntry, anchors: Anchors) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try appendHeader(allocator, &out, "autoload_files.php", anchors);

    for (files) |f| {
        try out.print(allocator, "    '{s}' => ", .{f.id});
        try appendDollarPath(allocator, &out, f.path);
        try out.appendSlice(allocator, ",\n");
    }

    try out.appendSlice(allocator, ");\n");
    return out.toOwnedSlice(allocator);
}

/// `include_paths.php` — a flat list, no keys.
fn renderIncludePaths(allocator: std.mem.Allocator, paths: []const Path, anchors: Anchors) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try appendHeader(allocator, &out, "include_paths.php", anchors);

    for (paths) |p| {
        try out.appendSlice(allocator, "    ");
        try appendDollarPath(allocator, &out, p);
        try out.appendSlice(allocator, ",\n");
    }

    try out.appendSlice(allocator, ");\n");
    return out.toOwnedSlice(allocator);
}

fn renderStatic(allocator: std.mem.Allocator, p: Plan) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;

    try out.print(allocator,
        \\<?php
        \\
        \\// autoload_static.php @generated by Composer
        \\
        \\namespace Composer\Autoload;
        \\
        \\class ComposerStaticInit{s}
        \\{{
        \\
    , .{p.hash});

    if (p.files.len > 0) {
        try out.appendSlice(allocator, "    public static $files = array (\n");
        for (p.files) |f| {
            try out.print(allocator, "        '{s}' => ", .{f.id});
            try appendDirPath(allocator, &out, f.path, p.anchors);
            try out.appendSlice(allocator, ",\n");
        }
        try out.appendSlice(allocator, "    );\n\n");
    }

    // An empty prefix is not a prefix: ClassLoader::add sends it to the fallback
    // directories, and the static file carries that property, not a prefix map.
    // The property order is ClassLoader's declaration order, which is the order
    // `(array) $loader` walks.
    const named4 = try withPrefix(allocator, p.psr4, false);
    const fallback4 = try withPrefix(allocator, p.psr4, true);
    const named0 = try withPrefix(allocator, p.psr0, false);
    const fallback0 = try withPrefix(allocator, p.psr0, true);

    try renderStaticPsr(allocator, &out, "prefixLengthsPsr4", "prefixDirsPsr4", named4, true, p.anchors);
    try renderFallbackDirs(allocator, &out, "fallbackDirsPsr4", fallback4, p.anchors);
    try renderStaticPsr(allocator, &out, "prefixesPsr0", "", named0, false, p.anchors);
    try renderFallbackDirs(allocator, &out, "fallbackDirsPsr0", fallback0, p.anchors);

    if (p.classes.len > 0) {
        try out.appendSlice(allocator, "    public static $classMap = array (\n");
        for (p.classes) |c| {
            try out.appendSlice(allocator, "        '");
            try appendPhpSingle(allocator, &out, c.fqcn);
            try out.appendSlice(allocator, "' => ");
            try appendDirPath(allocator, &out, c.path, p.anchors);
            try out.appendSlice(allocator, ",\n");
        }
        try out.appendSlice(allocator, "    );\n\n");
    }

    try out.print(allocator,
        \\    public static function getInitializer(ClassLoader $loader)
        \\    {{
        \\        return \Closure::bind(function () use ($loader) {{
        \\
    , .{});
    if (named4.len > 0) {
        try out.print(allocator, "            $loader->prefixLengthsPsr4 = ComposerStaticInit{s}::$prefixLengthsPsr4;\n", .{p.hash});
        try out.print(allocator, "            $loader->prefixDirsPsr4 = ComposerStaticInit{s}::$prefixDirsPsr4;\n", .{p.hash});
    }
    if (fallback4.len > 0) {
        try out.print(allocator, "            $loader->fallbackDirsPsr4 = ComposerStaticInit{s}::$fallbackDirsPsr4;\n", .{p.hash});
    }
    if (named0.len > 0) {
        try out.print(allocator, "            $loader->prefixesPsr0 = ComposerStaticInit{s}::$prefixesPsr0;\n", .{p.hash});
    }
    if (fallback0.len > 0) {
        try out.print(allocator, "            $loader->fallbackDirsPsr0 = ComposerStaticInit{s}::$fallbackDirsPsr0;\n", .{p.hash});
    }
    if (p.classes.len > 0) {
        try out.print(allocator, "            $loader->classMap = ComposerStaticInit{s}::$classMap;\n", .{p.hash});
    }
    try out.appendSlice(allocator,
        \\
        \\        }, null, ClassLoader::class);
        \\    }
        \\}
        \\
    );

    return out.toOwnedSlice(allocator);
}

/// The rules whose prefix is empty (`empty == true`) or not (`empty == false`).
/// Composer's `ClassLoader::add` tests `!$prefix`, so "" — and a prefix PHP reads
/// as false — goes to the fallback directories whatever it is spelled as.
fn withPrefix(allocator: std.mem.Allocator, rules: []const Psr, empty: bool) ![]const Psr {
    var out: std.ArrayList(Psr) = .empty;
    for (rules) |rule| {
        if ((rule.prefix.len == 0) == empty) try out.append(allocator, rule);
    }
    return out.toOwnedSlice(allocator);
}

/// `public static $fallbackDirs… = array (…)`: one list of directories, indexed
/// from 0 in the order they were merged, as `ClassLoader` holds them. Written only
/// when there is something to write, which is how Composer's `count($value) === 0`
/// test skips it.
fn renderFallbackDirs(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    name: []const u8,
    rules: []const Psr,
    anchors: Anchors,
) !void {
    var total: usize = 0;
    for (rules) |rule| total += rule.paths.len;
    if (total == 0) return;

    try out.print(allocator, "    public static ${s} = array (\n", .{name});
    var n: usize = 0;
    for (rules) |rule| for (rule.paths) |path| {
        try out.print(allocator, "        {d} => ", .{n});
        try appendDirPath(allocator, out, path, anchors);
        try out.appendSlice(allocator, ",\n");
        n += 1;
    };
    try out.appendSlice(allocator, "    );\n\n");
}

/// PSR-4 static form is a two-level map keyed by first BYTE of the prefix, so
/// the loader can reject most prefixes with one array lookup. PSR-0's is keyed
/// by first byte then whole prefix, with no lengths.
fn renderStaticPsr(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    lengths_name: []const u8,
    dirs_name: []const u8,
    rules: []const Psr,
    with_lengths: bool,
    anchors: Anchors,
) !void {
    if (rules.len == 0) return;

    if (with_lengths) {
        try out.print(allocator, "    public static ${s} = array (\n", .{lengths_name});
        var i: usize = 0;
        while (i < rules.len) {
            const letter = rules[i].prefix[0];
            try out.appendSlice(allocator, "        '");
            try appendPhpSingle(allocator, out, rules[i].prefix[0..1]);
            try out.appendSlice(allocator, "' =>\n        array (\n");
            while (i < rules.len and rules[i].prefix[0] == letter) : (i += 1) {
                try out.appendSlice(allocator, "            '");
                try appendPhpSingle(allocator, out, rules[i].prefix);
                try out.print(allocator, "' => {d},\n", .{rules[i].prefix.len});
            }
            try out.appendSlice(allocator, "        ),\n");
        }
        try out.appendSlice(allocator, "    );\n\n");

        try out.print(allocator, "    public static ${s} = array (\n", .{dirs_name});
        for (rules) |rule| {
            try out.appendSlice(allocator, "        '");
            try appendPhpSingle(allocator, out, rule.prefix);
            try out.appendSlice(allocator, "' =>\n        array (\n");
            for (rule.paths, 0..) |path, n| {
                try out.print(allocator, "            {d} => ", .{n});
                try appendDirPath(allocator, out, path, anchors);
                try out.appendSlice(allocator, ",\n");
            }
            try out.appendSlice(allocator, "        ),\n");
        }
        try out.appendSlice(allocator, "    );\n\n");
        return;
    }

    try out.print(allocator, "    public static ${s} = array (\n", .{lengths_name});
    var i: usize = 0;
    while (i < rules.len) {
        const letter = rules[i].prefix[0];
        try out.appendSlice(allocator, "        '");
        try appendPhpSingle(allocator, out, rules[i].prefix[0..1]);
        try out.appendSlice(allocator, "' =>\n        array (\n");
        while (i < rules.len and rules[i].prefix[0] == letter) : (i += 1) {
            try out.appendSlice(allocator, "            '");
            try appendPhpSingle(allocator, out, rules[i].prefix);
            try out.appendSlice(allocator, "' =>\n            array (\n");
            for (rules[i].paths, 0..) |path, n| {
                try out.print(allocator, "                {d} => ", .{n});
                try appendDirPath(allocator, out, path, anchors);
                try out.appendSlice(allocator, ",\n");
            }
            try out.appendSlice(allocator, "            ),\n");
        }
        try out.appendSlice(allocator, "        ),\n");
    }
    try out.appendSlice(allocator, "    );\n\n");
}

/// `$vendorDir . '/x'` — the form the non-static files use.
fn appendDollarPath(allocator: std.mem.Allocator, out: *std.ArrayList(u8), path: Path) !void {
    try out.appendSlice(allocator, switch (path.anchor) {
        .vendor => "$vendorDir . '",
        .base => "$baseDir . '",
    });
    try appendPhpSingle(allocator, out, path.rel);
    try out.appendSlice(allocator, "'");
}

/// `__DIR__ . '/..' . '/x'` — the form autoload_static.php uses, because it is
/// evaluated from `vendor/composer/` with no variables in scope.
fn appendDirPath(allocator: std.mem.Allocator, out: *std.ArrayList(u8), path: Path, anchors: Anchors) !void {
    try out.appendSlice(allocator, switch (path.anchor) {
        .vendor => anchors.vendor_static,
        .base => anchors.base_static,
    });
    try appendPhpSingle(allocator, out, path.rel);
    try out.appendSlice(allocator, "'");
}

/// Escape for a PHP single-quoted literal: only `\` and `'` are special.
fn appendPhpSingle(allocator: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    for (s) |c| {
        if (c == '\\' or c == '\'') try out.append(allocator, '\\');
        try out.append(allocator, c);
    }
}

// ── tests ─────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "psr-4 rules render descending, with composer's path spelling" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const rules = [_]Psr{
        .{ .prefix = "Zed\\", .paths = &.{.{ .anchor = .base, .rel = "/src" }} },
        .{ .prefix = "Acme\\", .paths = &.{.{ .anchor = .vendor, .rel = "/acme/lib/src" }} },
    };
    const sorted = try a.dupe(Psr, &rules);
    std.mem.sort(Psr, sorted, {}, prefixDescending);

    const out = try renderPsr(a, "autoload_psr4.php", sorted, .{});
    try testing.expect(std.mem.indexOf(u8, out, "'Zed\\\\' => array($baseDir . '/src'),") != null);
    try testing.expect(std.mem.indexOf(u8, out, "'Acme\\\\' => array($vendorDir . '/acme/lib/src'),") != null);
    // Descending: Zed before Acme.
    try testing.expect(std.mem.indexOf(u8, out, "Zed").? < std.mem.indexOf(u8, out, "Acme").?);
}

test "install-path is rewritten relative to the vendor dir, or to the project" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const ordinary = try packageDir(a, .{ .name = "guzzlehttp/guzzle", .install_path = "../guzzlehttp/guzzle" });
    try testing.expectEqualStrings("/guzzlehttp/guzzle", ordinary.rel);
    try testing.expectEqual(Anchor.vendor, ordinary.anchor);

    // Composer's own packages sit INSIDE vendor/composer, and `./x` must not be
    // read as `vendor/x`.
    const beside = try packageDir(a, .{ .name = "composer/installers", .install_path = "./installers" });
    try testing.expectEqualStrings("/composer/installers", beside.rel);
    try testing.expectEqual(Anchor.vendor, beside.anchor);

    // `extra.installer-paths` leaves vendor/ entirely. Anchored at $vendorDir
    // this generates rules pointing at a directory that does not exist.
    const outside = try packageDir(a, .{ .name = "acme/one", .install_path = "../../web/app/plugins/one" });
    try testing.expectEqualStrings("/web/app/plugins/one", outside.rel);
    try testing.expectEqual(Anchor.base, outside.anchor);

    // No install-path recorded → Composer's default vendor/<name> layout.
    const fallback = try packageDir(a, .{ .name = "acme/lib" });
    try testing.expectEqualStrings("/acme/lib", fallback.rel);
    try testing.expectEqual(Anchor.vendor, fallback.anchor);
}

test "the most depended-upon package sorts first" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const pkgs = [_]Manifest{
        .{ .name = "a/app", .require = &.{ .{ .name = "b/lib", .constraint = "*" }, .{ .name = "php", .constraint = ">=8" } } },
        .{ .name = "b/lib", .require = &.{.{ .name = "c/core", .constraint = "*" }} },
        .{ .name = "c/core" },
    };
    const ordered = try sortPackages(arena.allocator(), &pkgs);

    // c/core is required by b/lib, which is required by a/app, so c sinks
    // furthest and a/app — required by nothing — stays at weight 0.
    try testing.expectEqualStrings("c/core", ordered[0].name);
    try testing.expectEqualStrings("b/lib", ordered[1].name);
    try testing.expectEqualStrings("a/app", ordered[2].name);
}

test "equal weights break the tie by natural, case-insensitive name order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    // Nothing requires anything: every weight is 0, so name order decides.
    const pkgs = [_]Manifest{
        .{ .name = "sym/polyfill-php80" },
        .{ .name = "sym/polyfill-php8" },
        .{ .name = "sym/polyfill-php73" },
        .{ .name = "Acme/Lib" },
    };
    const ordered = try sortPackages(arena.allocator(), &pkgs);

    try testing.expectEqualStrings("Acme/Lib", ordered[0].name);
    // Natural order compares the digit run as a number: 8 < 73 < 80.
    try testing.expectEqualStrings("sym/polyfill-php8", ordered[1].name);
    try testing.expectEqualStrings("sym/polyfill-php73", ordered[2].name);
    try testing.expectEqualStrings("sym/polyfill-php80", ordered[3].name);
}

test "a requirement cycle still emits every package" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const pkgs = [_]Manifest{
        .{ .name = "x/one", .require = &.{.{ .name = "y/two", .constraint = "*" }} },
        .{ .name = "y/two", .require = &.{.{ .name = "x/one", .constraint = "*" }} },
    };
    const ordered = try sortPackages(arena.allocator(), &pkgs);
    try testing.expectEqual(@as(usize, 2), ordered.len);
}

test "file identifiers match composer's md5(name:path)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const m = Manifest{ .name = "guzzlehttp/guzzle" };
    const id = try m.fileIdentifier(arena.allocator(), "src/functions_include.php");
    try testing.expectEqualStrings("37a3dc5111fe8f707ab4c132ef1dbc62", id);
}

test "an empty psr-4 path means the package directory itself" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const joined = try joinRel(arena.allocator(), "/acme/lib", "");
    try testing.expectEqualStrings("/acme/lib", joined);
}

test "target-dir is stripped once, and the include pass keeps an empty target" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const installed = [_]Manifest{
        .{ .name = "acme/legacy", .install_path = "../acme/legacy/Acme/Legacy", .target_dir = "Acme/Legacy" },
        .{ .name = "acme/empty", .install_path = "../acme/empty", .target_dir = "" },
        .{ .name = "acme/plain", .install_path = "../acme/plain" },
    };
    // The rule pass: a blind suffix cut, as parseAutoloadsType does it.
    const rules = try stripTargetDirs(a, &installed, false);
    try testing.expectEqualStrings("../acme/legacy", rules[0].install_path);
    // An empty target still cuts one byte: strlen('/' . '') is 1.
    try testing.expectEqualStrings("../acme/empt", rules[1].install_path);
    try testing.expectEqualStrings("../acme/plain", rules[2].install_path);
    // The include pass skips the empty target, as getIncludePathsFile does.
    const includes = try stripTargetDirs(a, &installed, true);
    try testing.expectEqualStrings("../acme/legacy", includes[0].install_path);
    try testing.expectEqualStrings("../acme/empty", includes[1].install_path);
    // The input is never mutated: a second pass strips from the original.
    try testing.expectEqualStrings("../acme/legacy/Acme/Legacy", installed[0].install_path);
}

test "a psr-4 rule and a target-dir in one package is refused, as Composer refuses it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const rule = [_]manifest.NamespaceRule{.{ .prefix = "Acme\\", .paths = &.{""} }};
    const bad = [_]Manifest{
        .{ .name = "acme/plain" },
        .{ .name = "acme/legacy", .target_dir = "Acme/Legacy", .autoload = .{ .psr4 = &rule } },
    };
    const msg = (try psrRefusal(a, &bad)).?;
    try testing.expectEqualStrings(
        "PSR-4 autoloading is incompatible with the target-dir property, remove the target-dir in package 'acme/legacy'.",
        msg,
    );
    // psr-0 is not refused, and neither is psr-4 without a target.
    const psr0 = [_]Manifest{.{ .name = "acme/legacy", .target_dir = "Acme/Legacy", .autoload = .{ .psr0 = &rule } }};
    try testing.expect((try psrRefusal(a, &psr0)) == null);
    const no_target = [_]Manifest{.{ .name = "acme/x", .autoload = .{ .psr4 = &rule } }};
    try testing.expect((try psrRefusal(a, &no_target)) == null);
}

test "the prepend rule fires only when the stripped path is unreadable" {
    const util = @import("util.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const vendor = try std.fs.path.join(a, &.{ base, "vendor" });
    const pkg = try std.fs.path.join(a, &.{ vendor, "acme", "legacy" });
    const target = try std.fs.path.join(a, &.{ pkg, "Acme", "Legacy" });
    try Dir.cwd().createDirPath(io, try std.fs.path.join(a, &.{ target, "Classes" }));
    // At the stripped location: helpers.php and a Shared/ directory.
    try util.writeFileAtomic(io, try std.fs.path.join(a, &.{ pkg, "helpers.php" }), "<?php\n");
    try Dir.cwd().createDirPath(io, try std.fs.path.join(a, &.{ pkg, "Shared" }));
    // Only inside the target dir: bootstrap.php and Classes/.
    try util.writeFileAtomic(io, try std.fs.path.join(a, &.{ target, "bootstrap.php" }), "<?php\n");

    const t: ?[]const u8 = "Acme/Legacy";
    // Readable at the stripped location: untouched.
    try testing.expectEqualStrings("helpers.php", try effectivePath(a, io, base, vendor, .vendor, "/acme/legacy", t, false, "helpers.php"));
    try testing.expectEqualStrings("Shared/", try effectivePath(a, io, base, vendor, .vendor, "/acme/legacy", t, false, "Shared/"));
    // Unreadable there: rewritten under the target, existence unchecked.
    try testing.expectEqualStrings("Acme/Legacy/bootstrap.php", try effectivePath(a, io, base, vendor, .vendor, "/acme/legacy", t, false, "bootstrap.php"));
    try testing.expectEqualStrings("Acme/Legacy/Classes/", try effectivePath(a, io, base, vendor, .vendor, "/acme/legacy", t, false, "Classes/"));
    try testing.expectEqualStrings("Acme/Legacy/missing.php", try effectivePath(a, io, base, vendor, .vendor, "/acme/legacy", t, false, "missing.php"));
    // "" and "0" are false in PHP, so the rule never fires for them.
    try testing.expectEqualStrings("bootstrap.php", try effectivePath(a, io, base, vendor, .vendor, "/acme/legacy", "", false, "bootstrap.php"));
    try testing.expectEqualStrings("bootstrap.php", try effectivePath(a, io, base, vendor, .vendor, "/acme/legacy", "0", false, "bootstrap.php"));
    // The ROOT package strips a leading target instead, and only when unreadable.
    try testing.expectEqualStrings("x.php", try effectivePath(a, io, base, vendor, .base, "", t, true, "Acme/Legacy/x.php"));
    try testing.expectEqualStrings("src/x.php", try effectivePath(a, io, base, vendor, .base, "", t, true, "src/x.php"));
}

test "a target dir matches its separators in either spelling, as a prefix" {
    // `{^Acme/Legacy}` with `[\\/]` for each separator: no boundary after it.
    try testing.expectEqual(@as(?usize, 11), matchesDirPrefix("Acme\\Legacy/x", "Acme/Legacy"));
    try testing.expectEqual(@as(?usize, 11), matchesDirPrefix("Acme/Legacyx", "Acme/Legacy"));
    try testing.expectEqual(@as(?usize, null), matchesDirPrefix("Acme/Lega", "Acme/Legacy"));
}

test "target-dir: normalisation and levels match Composer row for row" {
    // Generated by running Composer 2.11.2's own Package::getTargetDir() and
    // Filesystem::normalizePath() over each raw composer.json value. `levels` is
    // substr_count(normalizePath(getTargetDir), '/') + 1, and null is a PHP falsy
    // getTargetDir(): no loader is written for it.
    const rows = [_]struct { raw: []const u8, get: []const u8, levels: ?usize }{
        .{ .raw = "Acme/Legacy", .get = "Acme/Legacy", .levels = 2 },
        .{ .raw = "Acme/Legacy/", .get = "Acme/Legacy/", .levels = 2 },
        .{ .raw = "/Acme/Legacy", .get = "Acme/Legacy", .levels = 2 },
        .{ .raw = "/Acme/Legacy/", .get = "Acme/Legacy/", .levels = 2 },
        .{ .raw = "\\Acme\\Legacy", .get = "\\Acme\\Legacy", .levels = 3 },
        .{ .raw = "Acme\\Legacy", .get = "Acme\\Legacy", .levels = 2 },
        .{ .raw = "\\Acme", .get = "\\Acme", .levels = 2 },
        .{ .raw = "Acme//Legacy", .get = "Acme//Legacy", .levels = 2 },
        .{ .raw = "./Acme/Legacy", .get = "Acme/Legacy", .levels = 2 },
        .{ .raw = "Acme/../Legacy", .get = "Acme/Legacy", .levels = 2 },
        .{ .raw = "Acme/./Legacy/.", .get = "Acme/Legacy/", .levels = 2 },
        .{ .raw = "../x", .get = "x", .levels = 1 },
        .{ .raw = "a/../../b", .get = "a/b", .levels = 2 },
        .{ .raw = "a/b/..", .get = "a/b/", .levels = 2 },
        .{ .raw = "a/b/../..", .get = "a/b/", .levels = 2 },
        .{ .raw = "legacy", .get = "legacy", .levels = 1 },
        .{ .raw = "a/b/c", .get = "a/b/c", .levels = 3 },
        .{ .raw = "0", .get = "0", .levels = null },
        .{ .raw = "", .get = "", .levels = null },
        .{ .raw = "/", .get = "", .levels = null },
        .{ .raw = "./", .get = "", .levels = null },
        .{ .raw = "..", .get = "", .levels = null },
        .{ .raw = "//x/y", .get = "x/y", .levels = 2 },
        .{ .raw = "C:/x", .get = "C:/x", .levels = 2 },
        .{ .raw = "C:", .get = "C:", .levels = 1 },
        .{ .raw = "ab://x/y", .get = "ab://x/y", .levels = 4 },
        .{ .raw = "ab://x/y/z", .get = "ab://x/y/z", .levels = 5 },
        .{ .raw = "http:/x", .get = "http:/x", .levels = 2 },
        .{ .raw = "x..y/z", .get = "x..y/z", .levels = 2 },
        .{ .raw = "a/.b", .get = "a/.b", .levels = 2 },
        .{ .raw = "\\\\srv\\share", .get = "\\\\srv\\share", .levels = 4 },
        .{ .raw = "a\\..\\b", .get = "a/b", .levels = 2 },
        .{ .raw = "Acme/Legacy.d/x", .get = "Acme/Legacy.d/x", .levels = 3 },
    };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (rows) |row| {
        const t = try manifest.normalizeTargetDir(a, row.raw);
        try testing.expectEqualStrings(row.get, t);
        if (row.levels) |want| {
            try testing.expectEqual(want, try targetLevels(a, t));
        } else {
            try testing.expect(t.len == 0 or std.mem.eql(u8, t, "0"));
        }
    }
}

test "integer-looking psr keys are exactly the ones PHP stores as ints" {
    try testing.expect(isPhpIntKey("0"));
    try testing.expect(isPhpIntKey("12"));
    try testing.expect(isPhpIntKey("-12"));
    try testing.expect(isPhpIntKey("9223372036854775807"));
    try testing.expect(!isPhpIntKey("-0"));
    try testing.expect(!isPhpIntKey("007"));
    try testing.expect(!isPhpIntKey("+5"));
    try testing.expect(!isPhpIntKey("9223372036854775808"));
    try testing.expect(!isPhpIntKey(""));
    try testing.expect(!isPhpIntKey("1a"));
    try testing.expect(!isPhpIntKey("Acme\\"));
}

test "a leading backslash is removed from a psr key, and an empty key stays empty" {
    try testing.expectEqualStrings("Acme\\Legacy\\", namespaceKey("\\Acme\\Legacy\\"));
    try testing.expectEqualStrings("", namespaceKey("\\"));
    try testing.expectEqualStrings("", namespaceKey(""));
}

test "an empty psr-0 or psr-4 prefix goes to the fallback list, never the prefix map" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rules = [_]Psr{
        .{ .prefix = "", .paths = &.{.{ .anchor = .base, .rel = "/src" }} },
        .{ .prefix = "Acme\\", .paths = &.{.{ .anchor = .base, .rel = "/lib" }} },
    };
    const named = try withPrefix(a, &rules, false);
    const fallback = try withPrefix(a, &rules, true);
    try testing.expectEqual(@as(usize, 1), named.len);
    try testing.expectEqualStrings("Acme\\", named[0].prefix);
    try testing.expectEqual(@as(usize, 1), fallback.len);
    try testing.expectEqualStrings("", fallback[0].prefix);
}

test "a classmap entry that is missing is refused with Composer's own message" {
    const util = @import("util.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const vendor = try std.fs.path.join(a, &.{ base, "vendor" });
    try Dir.cwd().createDirPath(io, try std.fs.path.join(a, &.{ base, "src" }));
    try util.writeFileAtomic(io, try std.fs.path.join(a, &.{ base, "src", "Ok.php" }), "<?php\n");

    // A readable directory, a readable file, and the two spellings Composer refuses.
    try testing.expect((try classmapScan(a, io, base, vendor, .base, "", "src/", true)).refusal == null);
    try testing.expect((try classmapScan(a, io, base, vendor, .base, "", "src/Ok.php", true)).refusal == null);
    const missing = (try classmapScan(a, io, base, vendor, .base, "", "missing/", true)).refusal.?;
    try testing.expectEqualStrings("Could not scan for classes inside \"missing/\" which does not appear to be a file nor a folder", missing);
    // An empty entry names the project root, which is always there.
    try testing.expect((try classmapScan(a, io, base, vendor, .base, "", "", true)).refusal == null);
    // No `*`, so Composer does not glob it: the same "not a file nor a folder" text.
    const bracket = (try classmapScan(a, io, base, vendor, .base, "", "src/[ab]/", true)).refusal.?;
    try testing.expect(std.mem.indexOf(u8, bracket, "does not appear to be a file nor a folder") != null);
}

test "a classmap glob expands to its directory matches, as Composer's Finder does" {
    const util = @import("util.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const vendor = try std.fs.path.join(a, &.{ base, "vendor" });
    for ([_][]const u8{ "src/abc", "src/bx", "src/zz", "src/.hid", "src/a*b" }) |d| {
        try Dir.cwd().createDirPath(io, try std.fs.path.join(a, &.{ base, d }));
    }
    try util.writeFileAtomic(io, try std.fs.path.join(a, &.{ base, "src", "F.php" }), "<?php\n");

    // Braces and a trailing `*`: the matches, sorted, relative to the package.
    // `a*b` is a match too: `a` then `*` (which matches `*b`).
    const braces = try classmapScan(a, io, base, vendor, .base, "", "src/{a,b}*/", true);
    try testing.expect(braces.refusal == null);
    try testing.expectEqual(@as(usize, 3), braces.entries.len);
    try testing.expectEqualStrings("src/a*b", braces.entries[0]);
    try testing.expectEqualStrings("src/abc", braces.entries[1]);
    try testing.expectEqualStrings("src/bx", braces.entries[2]);

    // A `*` does not match a dot-directory unless the pattern starts with a dot.
    const star = try classmapScan(a, io, base, vendor, .base, "", "src/*", true);
    try testing.expectEqual(@as(usize, 4), star.entries.len);

    // A `*.php` matches files, and ONLYDIR leaves nothing: Composer's message.
    const files = (try classmapScan(a, io, base, vendor, .base, "", "src/*.php", true)).refusal.?;
    try testing.expectEqualStrings("The \"src/*.php\" directory does not exist.", files);
    const nothing = (try classmapScan(a, io, base, vendor, .base, "", "nomatch/*", true)).refusal.?;
    try testing.expectEqualStrings("The \"nomatch/*\" directory does not exist.", nothing);

    // A directory whose name holds a literal `*` is scanned as itself.
    const literal = try classmapScan(a, io, base, vendor, .base, "", "src/a*b/", true);
    try testing.expect(literal.refusal == null);
    try testing.expectEqual(@as(usize, 1), literal.entries.len);
}
