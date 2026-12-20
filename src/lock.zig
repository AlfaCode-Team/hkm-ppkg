//! `composer.lock` — the exact set of packages an install must produce.
//!
//! A lock is the reason a native installer needs no dependency solver: every
//! version is already decided and every package carries the URL and reference to
//! fetch it from. `hkm ppkg install` is therefore a DOWNLOAD, not a resolution —
//! which is also why it is untouched by the GitHub API rate limit that makes
//! Composer slow here. Metadata calls are what get throttled; dist downloads
//! redirect to codeload and cost no quota.
//!
//! Each package keeps its RAW json object alongside the parsed fields, because
//! `vendor/composer/installed.json` is very nearly the lock's package objects
//! with three keys added. Re-emitting from the original preserves every field
//! this tool does not model — funding, authors, support, extra — instead of
//! silently dropping them from the installed metadata.

const std = @import("std");
const rootfile = @import("rootfile.zig");

const Io = std.Io;
const Dir = std.Io.Dir;
const EnvMap = std.process.Environ.Map;

pub const DistType = enum { zip, tar, path, none };

pub const Dist = struct {
    kind: DistType = .none,
    url: []const u8 = "",
    reference: []const u8 = "",
    shasum: []const u8 = "",
};

/// Where a package's code comes from when there is no dist archive.
///
/// Composer omits `dist` entirely for a package whose repository publishes no
/// downloadable archive — a self-hosted git remote, a `package` repository that
/// only names a source. Those install from a CLONE, which is slower and is why
/// this is a fallback rather than the normal path, but a lock entry with a
/// source and no dist is a package Composer installs and this used to refuse.
pub const Source = struct {
    /// `git`, `hg` or `svn` — all three are installable.
    kind: []const u8 = "",
    url: []const u8 = "",
    reference: []const u8 = "",

    pub fn isGit(self: Source) bool {
        return self.isKind("git");
    }

    pub fn isHg(self: Source) bool {
        return self.isKind("hg");
    }

    pub fn isSvn(self: Source) bool {
        return self.isKind("svn");
    }

    /// Any source this package knows how to install from.
    pub fn installable(self: Source) bool {
        return self.isGit() or self.isHg() or self.isSvn();
    }

    fn isKind(self: Source, kind: []const u8) bool {
        return std.mem.eql(u8, self.kind, kind) and self.url.len > 0 and self.reference.len > 0;
    }
};

pub const Package = struct {
    name: []const u8,
    version: []const u8,
    kind: []const u8 = "library",
    dist: Dist = .{},
    source: Source = .{},
    /// Executables the package publishes, relative to its own directory.
    bin: []const []const u8 = &.{},
    /// True when the package came from `packages-dev`.
    dev: bool = false,
    /// The package object exactly as the lock spells it.
    raw: std.json.Value,

    /// Where this package is installed, relative to the vendor directory.
    pub fn installDir(self: Package, allocator: std.mem.Allocator) ![]const u8 {
        return std.fmt.allocPrint(allocator, "{s}", .{self.name});
    }

    /// The version `extra.branch-alias` says this dev branch IS, or null.
    ///
    /// Composer builds every locked package through `ArrayLoader`, which turns
    /// this field into an `AliasPackage`, so a package locked as `dev-master`
    /// and declaring `{"dev-master": "2.0.x-dev"}` satisfies `2.0.x-dev` as
    /// well as `dev-master`. Anything deciding whether a locked version meets a
    /// constraint has to ask this too, or it contradicts Composer on a shape
    /// that is common in the wild — `psr/http-message` is locked exactly this
    /// way.
    ///
    /// Lives on `Package` rather than in one command's file because two callers
    /// need it: `install` records it as `aliases` in the generated metadata,
    /// and `validate` needs it to avoid reporting a false mismatch.
    pub fn branchAlias(self: Package) ?[]const u8 {
        if (self.raw != .object) return null;
        const extra = self.raw.object.get("extra") orelse return null;
        if (extra != .object) return null;
        const aliases = extra.object.get("branch-alias") orelse return null;
        if (aliases != .object) return null;
        const hit = aliases.object.get(self.version) orelse return null;
        return switch (hit) {
            .string => |str| str,
            else => null,
        };
    }
};

pub const Lock = struct {
    packages: []const Package,
    content_hash: []const u8 = "",
    /// `platform` requirements recorded at lock time (php, ext-*).
    platform: []const Requirement = &.{},

    pub const Requirement = struct { name: []const u8, constraint: []const u8 };

    /// The packages to install, sorted by name.
    ///
    /// Sorted because `installed.json` and `installed.php` are written from
    /// this list and Composer writes both with the runtime and dev sets MERGED
    /// and ordered by name — not `packages` followed by `packages-dev`, which
    /// is how they arrive from the lock. Reproducing that here means the two
    /// tools produce the same metadata rather than the same content in a
    /// different order.
    pub fn selected(self: Lock, allocator: std.mem.Allocator, with_dev: bool) ![]const Package {
        var out: std.ArrayList(Package) = .empty;
        for (self.packages) |p| {
            if (!with_dev and p.dev) continue;
            try out.append(allocator, p);
        }
        const items = try out.toOwnedSlice(allocator);
        std.mem.sort(Package, items, {}, byName);
        return items;
    }

    fn byName(_: void, a: Package, b: Package) bool {
        return std.mem.order(u8, a.name, b.name) == .lt;
    }
};

pub const Error = error{ NoLockFile, MalformedLock };

/// Read the ROOT project's lock.
///
/// Named after the root manifest, not fixed: `$COMPOSER=composer-ci.json`
/// locks to `composer-ci.lock`. There is no reader for a dependency's lock
/// because a dependency's lock is not consulted — Composer ignores it, and so
/// does this. See `rootfile`.
pub fn read(allocator: std.mem.Allocator, io: Io, env: ?*EnvMap, dir: []const u8) !Lock {
    const path = try rootfile.lockPath(allocator, env, dir);
    const source = Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024 * 1024)) catch {
        return Error.NoLockFile;
    };
    return parse(allocator, source);
}

pub fn parse(allocator: std.mem.Allocator, source: []const u8) !Lock {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, source, .{}) catch {
        return Error.MalformedLock;
    };
    if (parsed != .object) return Error.MalformedLock;
    const obj = parsed.object;

    var packages: std.ArrayList(Package) = .empty;
    try collect(allocator, obj, "packages", false, &packages);
    try collect(allocator, obj, "packages-dev", true, &packages);

    return .{
        .packages = try packages.toOwnedSlice(allocator),
        .content_hash = strField(obj, "content-hash") orelse "",
        .platform = try requirements(allocator, obj, "platform"),
    };
}

fn collect(
    allocator: std.mem.Allocator,
    obj: std.json.ObjectMap,
    key: []const u8,
    dev: bool,
    out: *std.ArrayList(Package),
) !void {
    const raw = obj.get(key) orelse return;
    if (raw != .array) return;

    for (raw.array.items) |item| {
        if (item != .object) continue;
        const name = strField(item.object, "name") orelse continue;
        try out.append(allocator, .{
            .name = name,
            .version = strField(item.object, "version") orelse "",
            .kind = strField(item.object, "type") orelse "library",
            .dist = distOf(item.object),
            .source = sourceOf(item.object),
            .bin = try strList(allocator, item.object, "bin"),
            .dev = dev,
            .raw = item,
        });
    }
}

fn distOf(obj: std.json.ObjectMap) Dist {
    const raw = obj.get("dist") orelse return .{};
    if (raw != .object) return .{};

    const kind_name = strField(raw.object, "type") orelse "";
    return .{
        .kind = if (std.mem.eql(u8, kind_name, "zip"))
            .zip
        else if (std.mem.eql(u8, kind_name, "tar"))
            .tar
        else if (std.mem.eql(u8, kind_name, "path"))
            .path
        else
            .none,
        .url = strField(raw.object, "url") orelse "",
        .reference = strField(raw.object, "reference") orelse "",
        .shasum = strField(raw.object, "shasum") orelse "",
    };
}

fn sourceOf(obj: std.json.ObjectMap) Source {
    const raw = obj.get("source") orelse return .{};
    if (raw != .object) return .{};
    return .{
        .kind = strField(raw.object, "type") orelse "",
        .url = strField(raw.object, "url") orelse "",
        .reference = strField(raw.object, "reference") orelse "",
    };
}

fn requirements(allocator: std.mem.Allocator, obj: std.json.ObjectMap, key: []const u8) ![]const Lock.Requirement {
    const raw = obj.get(key) orelse return &.{};
    if (raw != .object) return &.{};

    var out: std.ArrayList(Lock.Requirement) = .empty;
    var it = raw.object.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.* != .string) continue;
        try out.append(allocator, .{ .name = e.key_ptr.*, .constraint = e.value_ptr.string });
    }
    return out.toOwnedSlice(allocator);
}

fn strList(allocator: std.mem.Allocator, obj: std.json.ObjectMap, key: []const u8) ![]const []const u8 {
    const raw = obj.get(key) orelse return &.{};
    if (raw != .array) return &.{};

    var out: std.ArrayList([]const u8) = .empty;
    for (raw.array.items) |item| if (item == .string) try out.append(allocator, item.string);
    return out.toOwnedSlice(allocator);
}

fn strField(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

// ── version normalisation ─────────────────────────────────────────────────────

/// Why a version string could not be normalised.
pub const VersionError = error{
    /// Composer's `VersionParser::normalize` throws `UnexpectedValueException`
    /// for this input. The refusal is a behaviour: `normalizeStrict` reports it,
    /// and `normalizeVersion` keeps the historical untouched fallback for callers.
    InvalidVersion,
    /// The output buffer was too small.
    NoSpaceLeft,
} || std.mem.Allocator.Error;

/// Composer's `Composer\Semver\VersionParser::normalize`, ported rule by rule.
///
/// Source: `vendor/composer/semver/src/VersionParser.php` in Composer 2.11.2.
/// The rules, in the order Composer applies them:
///
///   1. `<source> as <alias>` keeps `<source>`                   (line 133)
///   2. a trailing `@stable|@RC|@beta|@alpha|@dev` is removed    (line 138)
///   3. bare `master|trunk|default` becomes `dev-<name>`         (line 143)
///   4. `dev-` in any case becomes `dev-` + the rest, case kept  (line 148)
///   5. `+build` metadata is removed                             (line 153)
///   6. `v?N[.N[.N[.N]]]` + stability + dev, padded to four        (line 158)
///   7. `YYYY[.:-]MM…` date form: separators become `.`, no pad   (line 165)
///   8. `<numeric>.x-dev` becomes `N.9999999.…-dev`                (line 187)
///   9. anything else is refused                                  (line 207)
///
/// Stability suffixes are expanded (`a`→alpha, `b`→beta, `p`/`pl`→patch,
/// `rc`→RC) and the separator BEFORE the stability digits is dropped, so
/// `1.0.0-beta.2` is `1.0.0.0-beta2`. A separator between the stability word and
/// its digits is NOT accepted: `1.0.0-beta_2` is refused, as Composer refuses it.
///
/// Writes into `out` and returns the written slice.
pub fn normalizeInto(out: []u8, input: []const u8) VersionError![]const u8 {
    var w: Writer = .{ .out = out };
    try normalizeWrite(&w, input);
    return w.out[0..w.len];
}

/// Like `normalizeInto`, but allocates. A refusal is `error.InvalidVersion`.
pub fn normalizeStrict(allocator: std.mem.Allocator, version: []const u8) ![]const u8 {
    // Composer's longest expansion is a few bytes per input byte (`p` → `patch`,
    // `x` → `9999999`, four `.0` pads); eight times plus a constant is a bound.
    const buf = try allocator.alloc(u8, 8 * version.len + 64);
    defer allocator.free(buf);
    const n = try normalizeInto(buf, version);
    return allocator.dupe(u8, n);
}

/// The lock writer's form. A version Composer refuses is returned trimmed and
/// untouched, which is what every caller in the tree has always received. Code
/// that must match Composer's refusal (skip the version, as Composer's
/// repository loader does) calls `normalizeStrict` instead.
pub fn normalizeVersion(allocator: std.mem.Allocator, version: []const u8) ![]const u8 {
    const n = normalizeStrict(allocator, version) catch |e| switch (e) {
        error.InvalidVersion => return allocator.dupe(u8, phpTrim(version)),
        else => return e,
    };
    return n;
}

const Writer = struct {
    out: []u8,
    len: usize = 0,

    fn put(self: *Writer, s: []const u8) VersionError!void {
        if (self.len + s.len > self.out.len) return error.NoSpaceLeft;
        @memcpy(self.out[self.len..][0..s.len], s);
        self.len += s.len;
    }
};

/// PHP's `trim()` default character set.
fn phpTrim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\n\r\x00\x0B");
}

/// PCRE's `\s` in the default (non-UTF) tables.
fn isPcreSpace(c: u8) bool {
    return c == ' ' or (c >= '\t' and c <= '\r');
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

fn normalizeWrite(w: *Writer, input: []const u8) VersionError!void {
    var v = phpTrim(input);

    if (aliasSource(v)) |source| v = source;
    if (stripAtStability(v)) |head| v = head;

    if (std.mem.eql(u8, v, "master") or std.mem.eql(u8, v, "trunk") or std.mem.eql(u8, v, "default")) {
        try w.put("dev-");
        return w.put(v);
    }
    if (v.len >= 4 and std.ascii.eqlIgnoreCase(v[0..4], "dev-")) {
        try w.put("dev-");
        return w.put(v[4..]);
    }
    if (stripBuildMetadata(v)) |head| v = head;

    if (matchNumeric(v)) |n| return writeNumeric(w, n);
    if (matchDate(v)) |d| return writeDate(w, d);
    if (branchAliasName(v)) |name| {
        if (try writeBranchAlias(w, name)) return;
    }
    return error.InvalidVersion;
}

/// `^([^,\s]++) ++as ++([^,\s]++)$` — the source half, or null.
fn aliasSource(v: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < v.len and v[i] != ',' and !isPcreSpace(v[i])) i += 1;
    if (i == 0 or i >= v.len or v[i] != ' ') return null;
    var j = i;
    while (j < v.len and v[j] == ' ') j += 1;
    if (!std.mem.startsWith(u8, v[j..], "as")) return null;
    var k = j + 2;
    if (k >= v.len or v[k] != ' ') return null;
    while (k < v.len and v[k] == ' ') k += 1;
    if (k >= v.len) return null;
    var m = k;
    while (m < v.len and v[m] != ',' and !isPcreSpace(v[m])) m += 1;
    if (m != v.len) return null;
    return v[0..i];
}

/// `@(?:stable|RC|beta|alpha|dev)$`, case-insensitive. Only the LAST `@` can
/// match, because the word after it contains no `@`.
fn stripAtStability(v: []const u8) ?[]const u8 {
    const at = std.mem.lastIndexOfScalar(u8, v, '@') orelse return null;
    const tail = v[at + 1 ..];
    for ([_][]const u8{ "stable", "RC", "beta", "alpha", "dev" }) |word| {
        if (std.ascii.eqlIgnoreCase(tail, word)) return v[0..at];
    }
    return null;
}

/// `^([^,\s+]++)\+[^\s]++$` — build metadata, which Composer discards.
fn stripBuildMetadata(v: []const u8) ?[]const u8 {
    for (v) |c| if (isPcreSpace(c)) return null;
    const at = std.mem.indexOfScalar(u8, v, '+') orelse return null;
    if (at == 0 or at + 1 >= v.len) return null;
    if (std.mem.indexOfScalar(u8, v[0..at], ',') != null) return null;
    return v[0..at];
}

/// A stability/dev modifier: `[._-]?(stable|beta|b|RC|alpha|a|patch|pl|p)(digits)?([.-]?dev)?`.
const Mod = struct {
    stab: []const u8 = "",
    digits: []const u8 = "",
    dev: bool = false,
};

/// The first numeric form, `^v?(\d{1,5}+)(\.\d++)?(\.\d++)?(\.\d++)?MOD$`.
const Numeric = struct {
    lead: []const u8,
    /// Each dotted group keeps its leading `.`, as the PCRE capture does.
    dotted: [3][]const u8,
    mod: Mod,
};

fn matchNumeric(v: []const u8) ?Numeric {
    var i: usize = 0;
    if (i < v.len and (v[i] == 'v' or v[i] == 'V')) i += 1;
    const d0 = i;
    while (i < v.len and isDigit(v[i])) i += 1;
    // `\d{1,5}+` is possessive: a sixth leading digit can match nothing.
    if (i == d0 or i - d0 > 5) return null;

    var out: Numeric = .{ .lead = v[d0..i], .dotted = .{ "", "", "" }, .mod = .{} };
    for (&out.dotted) |*seg| {
        if (i + 1 < v.len and v[i] == '.' and isDigit(v[i + 1])) {
            const st = i;
            i += 1;
            while (i < v.len and isDigit(v[i])) i += 1;
            seg.* = v[st..i];
        } else break;
    }
    out.mod = parseMod(v[i..]) orelse return null;
    return out;
}

fn writeNumeric(w: *Writer, n: Numeric) VersionError!void {
    try w.put(n.lead);
    for (n.dotted) |seg| try w.put(if (seg.len > 0) seg else ".0");
    return writeModifier(w, n.mod);
}

/// The date form, `^v?(\d{4}(?:[.:-]?\d{2}){1,6}(?:[.:-]?\d{1,3}){0,2})MOD$`.
const DateForm = struct { text: []const u8, mod: Mod };

fn matchDate(v: []const u8) ?DateForm {
    var i: usize = 0;
    if (i < v.len and (v[i] == 'v' or v[i] == 'V')) i += 1;
    const d0 = i;
    if (i + 4 > v.len) return null;
    for (v[i .. i + 4]) |c| if (!isDigit(c)) return null;
    i += 4;

    var pairs: usize = 0;
    while (pairs < 6) : (pairs += 1) {
        var j = i;
        if (j < v.len and isDateSep(v[j])) j += 1;
        if (j + 2 <= v.len and isDigit(v[j]) and isDigit(v[j + 1])) {
            i = j + 2;
        } else break;
    }
    if (pairs == 0) return null;

    var groups: usize = 0;
    while (groups < 2) : (groups += 1) {
        var j = i;
        if (j < v.len and isDateSep(v[j])) j += 1;
        var k = j;
        while (k < v.len and k - j < 3 and isDigit(v[k])) k += 1;
        if (k == j) break;
        i = k;
    }

    const mod = parseMod(v[i..]) orelse return null;
    return .{ .text = v[d0..i], .mod = mod };
}

fn isDateSep(c: u8) bool {
    return c == '.' or c == ':' or c == '-';
}

fn writeDate(w: *Writer, d: DateForm) VersionError!void {
    // `preg_replace('{\D}', '.', …)`: every separator becomes a dot. No padding.
    for (d.text) |c| {
        if (isDigit(c)) try w.put(&[_]u8{c}) else try w.put(".");
    }
    return writeModifier(w, d.mod);
}

/// The stability word, in Composer's alternation order.
const stab_words = [_][]const u8{ "stable", "beta", "b", "rc", "alpha", "a", "patch", "pl", "p" };

fn stabAt(r: []const u8, i: usize) ?usize {
    for (stab_words) |word| {
        if (i + word.len <= r.len and std.ascii.eqlIgnoreCase(r[i..][0..word.len], word)) return word.len;
    }
    return null;
}

/// `[.-]?dev` at `i`, case-insensitive: the number of bytes it spans, or null.
fn devAt(r: []const u8, i: usize) ?usize {
    if (i + 3 <= r.len and std.ascii.eqlIgnoreCase(r[i..][0..3], "dev")) return 3;
    if (i + 4 <= r.len and (r[i] == '.' or r[i] == '-') and std.ascii.eqlIgnoreCase(r[i + 1 ..][0..3], "dev")) return 4;
    return null;
}

/// Parses a whole modifier tail, or null when anything is left over.
fn parseMod(r: []const u8) ?Mod {
    var i: usize = 0;
    var m: Mod = .{};
    if (i < r.len and (r[i] == '.' or r[i] == '_' or r[i] == '-')) i += 1;

    if (stabAt(r, i)) |n| {
        m.stab = r[i .. i + n];
        i += n;
        // `((?:[.-]?\d+)*+)?` — the stability digits, possessive.
        const ds = i;
        while (true) {
            var j = i;
            if (j < r.len and (r[j] == '.' or r[j] == '-')) j += 1;
            const dg = j;
            while (j < r.len and isDigit(r[j])) j += 1;
            if (j == dg) break;
            i = j;
        }
        m.digits = r[ds..i];
    }
    if (devAt(r, i)) |n| {
        m.dev = true;
        i += n;
    }
    if (i != r.len) return null;
    return m;
}

/// Appends the stability expansion and `-dev`. Shared by both numeric forms.
fn writeModifier(w: *Writer, m: Mod) VersionError!void {
    if (m.stab.len > 0) {
        // Composer compares the word case-sensitively here, so `stable` with an
        // exact lower-case spelling drops everything after it, `STABLE` does not.
        if (std.mem.eql(u8, m.stab, "stable")) return;
        try w.put("-");
        try writeStability(w, m.stab);
        try w.put(trimLeadingDotDash(m.digits));
    }
    if (m.dev) try w.put("-dev");
}

/// `expandStability`: lower-case, then a→alpha, b→beta, p/pl→patch, rc→RC.
fn writeStability(w: *Writer, stab: []const u8) VersionError!void {
    var low: [8]u8 = undefined;
    for (stab, 0..) |c, i| low[i] = std.ascii.toLower(c);
    const word = low[0..stab.len];
    if (std.mem.eql(u8, word, "a")) return w.put("alpha");
    if (std.mem.eql(u8, word, "b")) return w.put("beta");
    if (std.mem.eql(u8, word, "p") or std.mem.eql(u8, word, "pl")) return w.put("patch");
    if (std.mem.eql(u8, word, "rc")) return w.put("RC");
    return w.put(word);
}

/// `/-MOD$/i` — does `s` end in a dash followed by a stability and/or dev
/// modifier? Composer asks this of a `<` or `>=` operand: when it is false, the
/// bound gets an implicit `-dev`, so `>=1.0` means `>=1.0.0.0-dev`.
pub fn endsWithModifier(s: []const u8) bool {
    for (s, 0..) |c, k| {
        if (c == '-' and parseMod(s[k + 1 ..]) != null) return true;
    }
    return false;
}

fn trimLeadingDotDash(s: []const u8) []const u8 {
    return std.mem.trimStart(u8, s, ".-");
}

/// `(.*?)[.-]?dev$`, case-insensitive. Returns the branch-ish prefix.
fn branchAliasName(v: []const u8) ?[]const u8 {
    if (v.len < 3 or !std.ascii.eqlIgnoreCase(v[v.len - 3 ..], "dev")) return null;
    var end = v.len - 3;
    if (end >= 1 and (v[end - 1] == '.' or v[end - 1] == '-')) end -= 1;
    return v[0..end];
}

/// `VersionParser::normalizeBranch` in full: the numeric alias when the name is
/// numeric, and `dev-<name>` when it is not.
///
/// Composer's own method is two branches and this is the second one; it exists
/// because the shim calls it over the bridge and had nothing to call.
pub fn normalizeBranch(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    var buf: [256]u8 = undefined;
    var w: Writer = .{ .out = &buf };
    if (try writeBranchAlias(&w, name)) return allocator.dupe(u8, buf[0..w.len]);
    return std.fmt.allocPrint(allocator, "dev-{s}", .{phpTrim(name)});
}

/// `normalizeBranch` for a numeric name: `1`, `1.x`, `v1.2.*`, `1.2.3.X`.
/// Writes `N.9999999…-dev` and returns true, or returns false (writing nothing)
/// when the name is not numeric. Composer pads to FOUR segments, so `1.x` is
/// `1.9999999.9999999.9999999-dev`.
fn writeBranchAlias(w: *Writer, raw: []const u8) VersionError!bool {
    const s = phpTrim(raw);
    var i: usize = 0;
    if (i < s.len and (s[i] == 'v' or s[i] == 'V')) i += 1;
    const d0 = i;
    while (i < s.len and isDigit(s[i])) i += 1;
    if (i == d0) return false;
    const lead = s[d0..i];

    // Up to three `.N` / `.x` / `.*` segments. A wildcard and an absent segment
    // both pad to 9999999, so the list records only the numeric ones.
    var segs: [3]?[]const u8 = .{ null, null, null };
    for (&segs) |*seg| {
        if (i + 1 < s.len and s[i] == '.' and isDigit(s[i + 1])) {
            const st = i + 1;
            i += 1;
            while (i < s.len and isDigit(s[i])) i += 1;
            seg.* = s[st..i];
        } else if (i + 1 < s.len and s[i] == '.' and (s[i + 1] == 'x' or s[i + 1] == 'X' or s[i + 1] == '*')) {
            i += 2;
        } else break;
    }
    if (i != s.len) return false;

    try w.put(lead);
    for (segs) |seg| {
        if (seg) |digits| {
            try w.put(".");
            try w.put(digits);
        } else try w.put(".9999999");
    }
    try w.put("-dev");
    return true;
}

// ── tests ─────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "version normalisation matches composer's four-component form" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqualStrings("1.2.3.0", try normalizeVersion(a, "1.2.3"));
    try testing.expectEqualStrings("1.2.0.0", try normalizeVersion(a, "v1.2"));
    try testing.expectEqualStrings("14.2.4.0", try normalizeVersion(a, "14.2.4"));
    try testing.expectEqualStrings("1.0.0.0-beta1", try normalizeVersion(a, "1.0.0-beta1"));
}

test "branch aliases pad to the maximum so they outrank releases" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqualStrings("13.2.9999999.9999999-dev", try normalizeVersion(a, "13.2.x-dev"));
    try testing.expectEqualStrings("2.2.9999999.9999999-dev", try normalizeVersion(a, "2.2.x-dev"));
}

test "a dev branch is its own normal form" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqualStrings("dev-master", try normalizeVersion(a, "dev-master"));
    try testing.expectEqualStrings(
        "dev-68f72dbeb9740a814e7c47c937c955b3f130edda",
        try normalizeVersion(a, "dev-68f72dbeb9740a814e7c47c937c955b3f130edda"),
    );
}

test "an unrecognised version is returned untouched, not guessed at" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("weird-thing", try normalizeVersion(arena.allocator(), "weird-thing"));
}

test "dev packages are separated from runtime packages" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const l = try parse(a,
        \\{"packages":[{"name":"a/one","version":"1.0.0","dist":{"type":"zip","url":"u","reference":"r"}}],
        \\ "packages-dev":[{"name":"b/two","version":"2.0.0"}],
        \\ "content-hash":"abc"}
    );

    try testing.expectEqual(@as(usize, 2), l.packages.len);
    try testing.expectEqualStrings("abc", l.content_hash);
    try testing.expect(!l.packages[0].dev);
    try testing.expect(l.packages[1].dev);
    try testing.expectEqual(DistType.zip, l.packages[0].dist.kind);

    const runtime_only = try l.selected(a, false);
    try testing.expectEqual(@as(usize, 1), runtime_only.len);
    try testing.expectEqualStrings("a/one", runtime_only[0].name);
}

test "every version in the kernel's own vendor tree normalises as composer wrote it" {
    // Extracted from vendor/composer/installed.json — 81 distinct
    // (version, version_normalized) pairs as Composer actually produced them.
    // A table of real data rather than invented cases: the failure this guards
    // against is a rule that looks right and disagrees with Composer on some
    // shape nobody thought to imagine.
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "1.0.0", "1.0.0.0" },
        .{ "1.0.1", "1.0.1.0" },
        .{ "1.0.3", "1.0.3.0" },
        .{ "1.0.5", "1.0.5.0" },
        .{ "1.1.0", "1.1.0.0" },
        .{ "1.12.1", "1.12.1.0" },
        .{ "1.13.4", "1.13.4.0" },
        .{ "1.17.0", "1.17.0.0" },
        .{ "1.2.0", "1.2.0.0" },
        .{ "1.2.2", "1.2.2.0" },
        .{ "1.3.0", "1.3.0.0" },
        .{ "1.5.13", "1.5.13.0" },
        .{ "1.6.0", "1.6.0.0" },
        .{ "1.7.3", "1.7.3.0" },
        .{ "13.2.x-dev", "13.2.9999999.9999999-dev" },
        .{ "14.2.4", "14.2.4.0" },
        .{ "2.0.1", "2.0.1.0" },
        .{ "2.0.2", "2.0.2.0" },
        .{ "2.0.4", "2.0.4.0" },
        .{ "2.10.2", "2.10.2.0" },
        .{ "2.13.0", "2.13.0.0" },
        .{ "2.2.x-dev", "2.2.9999999.9999999-dev" },
        .{ "2.5.2", "2.5.2.0" },
        .{ "2.9.2", "2.9.2.0" },
        .{ "3.0.0", "3.0.0.0" },
        .{ "3.0.2", "3.0.2.0" },
        .{ "3.0.3", "3.0.3.0" },
        .{ "3.0.5", "3.0.5.0" },
        .{ "3.2.1", "3.2.1.0" },
        .{ "3.31.0", "3.31.0.0" },
        .{ "3.35.2", "3.35.2.0" },
        .{ "3.390.5", "3.390.5.0" },
        .{ "3.4.0", "3.4.0.0" },
        .{ "3.4.4", "3.4.4.0" },
        .{ "5.0.1", "5.0.1.0" },
        .{ "5.0.2", "5.0.2.0" },
        .{ "6.0.0", "6.0.0.0" },
        .{ "6.10.0", "6.10.0.0" },
        .{ "7.0.0", "7.0.0.0" },
        .{ "7.0.1", "7.0.1.0" },
        .{ "7.15.3", "7.15.3.0" },
        .{ "8.0.0", "8.0.0.0" },
        .{ "8.0.1", "8.0.1.0" },
        .{ "8.1.1", "8.1.1.0" },
        .{ "8.1.x-dev", "8.1.9999999.9999999-dev" },
        .{ "8.3.0", "8.3.0.0" },
        .{ "9.0.0", "9.0.0.0" },
        .{ "9.0.1", "9.0.1.0" },
        .{ "9.3.2", "9.3.2.0" },
        .{ "dev-68f72dbeb9740a814e7c47c937c955b3f130edda", "dev-68f72dbeb9740a814e7c47c937c955b3f130edda" },
        .{ "dev-main", "dev-main" },
        .{ "dev-master", "dev-master" },
        .{ "v0.1.1", "0.1.1.0" },
        .{ "v0.6.7", "0.6.7.0" },
        .{ "v1.14.0", "1.14.0.0" },
        .{ "v1.17.0", "1.17.0.0" },
        .{ "v1.2.0", "1.2.0.0" },
        .{ "v1.2.7", "1.2.7.0" },
        .{ "v1.24.1", "1.24.1.0" },
        .{ "v1.3.0", "1.3.0.0" },
        .{ "v1.37.0", "1.37.0.0" },
        .{ "v1.38.0", "1.38.0.0" },
        .{ "v1.38.1", "1.38.1.0" },
        .{ "v1.38.2", "1.38.2.0" },
        .{ "v1.4.0", "1.4.0.0" },
        .{ "v1.40.0", "1.40.0.0" },
        .{ "v1.41.0", "1.41.0.0" },
        .{ "v1.6.0", "1.6.0.0" },
        .{ "v3.0.2", "3.0.2.0" },
        .{ "v3.3.0", "3.3.0.0" },
        .{ "v3.7.1", "3.7.1.0" },
        .{ "v3.95.18", "3.95.18.0" },
        .{ "v4.7.2", "4.7.2.0" },
        .{ "v5.8.0", "5.8.0.0" },
        .{ "v7.1.0", "7.1.0.0" },
        .{ "v7.4.14", "7.4.14.0" },
        .{ "v7.4.15", "7.4.15.0" },
        .{ "v8.1.0", "8.1.0.0" },
        .{ "v8.1.1", "8.1.1.0" },
        .{ "v8.1.2", "8.1.2.0" },
        .{ "v8.1.3", "8.1.3.0" },
    };

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    for (cases) |c| {
        const got = try normalizeVersion(arena.allocator(), c[0]);
        testing.expectEqualStrings(c[1], got) catch |e| {
            std.debug.print("normalising '{s}': expected '{s}', got '{s}'\n", .{ c[0], c[1], got });
            return e;
        };
    }
}

test "normalisation agrees with composer's VersionParser::normalize on every corpus row" {
    // A differential test. src/testdata/version_parse.json is written by
    // tools/parity/version_parse.php from VersionParser::normalize itself. A row
    // with "ok" must normalise to exactly that string; a row with "refused" must
    // be refused, because a refusal is a behaviour ppkg must reproduce.
    const corpus = @embedFile("testdata/version_parse.json");

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const root = try std.json.parseFromSliceLeaky(std.json.Value, a, corpus, .{});
    const rows = root.object.get("normalize").?.array.items;

    var checked: usize = 0;
    var disagreements: usize = 0;
    for (rows) |row| {
        const input = row.object.get("in").?.string;
        const got = normalizeStrict(a, input);
        checked += 1;

        const ok = false;
        _ = ok;
        if (row.object.get("ok")) |want| {
            const g = got catch |e| {
                disagreements += 1;
                if (disagreements <= 10) std.debug.print("'{s}': composer says '{s}', we refuse ({s})\n", .{ input, want.string, @errorName(e) });
                continue;
            };
            if (!std.mem.eql(u8, g, want.string)) {
                disagreements += 1;
                if (disagreements <= 10) std.debug.print("'{s}': composer says '{s}', we say '{s}'\n", .{ input, want.string, g });
            }
        } else {
            if (got) |g| {
                disagreements += 1;
                if (disagreements <= 10) std.debug.print("'{s}': composer refuses, we say '{s}'\n", .{ input, g });
            } else |e| {
                if (e != error.InvalidVersion) {
                    disagreements += 1;
                    if (disagreements <= 10) std.debug.print("'{s}': composer refuses, we fail with {s}\n", .{ input, @errorName(e) });
                }
            }
        }
    }

    try testing.expect(checked > 3000);
    try testing.expectEqual(@as(usize, 0), disagreements);
}
