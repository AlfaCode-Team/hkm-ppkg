//! `bump`'s one hard part: rewriting a constraint so its FLOOR is the version
//! the lock pins, without changing anything else about it.
//!
//! The naive rule — "replace the constraint with `^<locked>`" — is wrong in
//! four ways at once, and all four were live in this package before this file
//! existed. It writes `^1.3.0` where Composer writes `^1.3`; it turns `>=1.0`
//! into a caret range, changing the KIND of the constraint and so its upper
//! bound; it discards the alternatives in `^1.0 || ^2.0`; and it overwrites an
//! `@dev` stability suffix the author put there on purpose.
//!
//! Composer's `VersionBumper::bumpRequirement` instead finds the parts of the
//! written constraint that mention the locked major, and replaces each in
//! place, preserving the operator it found. That is what is transcribed here,
//! including the two interval checks at the end that reject a rewrite which
//! either changed nothing or would EXCLUDE the locked version — because a bump
//! that makes the lock uninstallable is worse than no bump at all.
//!
//! The regular expression Composer matches with is transcribed as a small
//! hand-written scanner (`findMatches`), since this package has no PCRE. The
//! alternation order and the greedy-with-backtracking behaviour of each branch
//! are reproduced deliberately: `^1.2.3-beta` matches NOTHING there, because
//! every length the first branch can take fails the trailing separator, and a
//! scanner that accepted the prefix would silently drop the `-beta`.

const std = @import("std");
const constraint = @import("constraint.zig");
const lock = @import("lock.zig");

/// The constraint `pretty` should become, given that `version` is installed.
///
/// Returns `pretty` itself when nothing should change — which is the common
/// answer, and is how the caller decides whether there is anything to write.
/// `version` is a PRETTY version as a lock records it (`1.2.3`, `v2.0.0`,
/// `1.x-dev`); it is normalised here, because Composer's own code runs these
/// regexes over `Package::getVersion()`, which is the normal form.
pub fn bumpRequirement(
    allocator: std.mem.Allocator,
    pretty: []const u8,
    version_pretty: []const u8,
) ![]const u8 {
    // A constraint that names a branch is not a range with a floor to raise.
    if (std.mem.startsWith(u8, pretty, "dev-")) return pretty;

    var vbuf: [256]u8 = undefined;
    const version = lock.normalizeInto(&vbuf, version_pretty) catch return pretty;

    // `dev-<branch>`: Composer looks for a branch alias in `extra` and bumps to
    // that. This package does not read branch aliases here, so it leaves the
    // constraint alone — declared divergence, documented in COMPOSER-PARITY.
    if (std.mem.startsWith(u8, version, "dev-")) return pretty;

    const current = constraint.parse(allocator, pretty) catch return pretty;

    // `Intervals::get(...)['branches']['names']`: a constraint that admits a
    // named branch is left alone.
    for (current.groups) |group| {
        for (group) |term| {
            if (term.version.isBranch()) return pretty;
        }
    }

    const major = majorOf(version);
    const without_suffix = withoutSuffix(version);

    // `{^\^\d+(\.\d+)*$}` over `'^'.$versionWithoutSuffix` — a version that
    // still carries a stability suffix cannot become a caret range.
    if (!isPlainNumeric(without_suffix)) return pretty;

    const matches = try findMatches(allocator, pretty, major);
    if (matches.len == 0) return pretty;

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(allocator, pretty);

    var i = matches.len;
    while (i > 0) {
        i -= 1;
        const m = matches[i];
        const text = pretty[m.start..m.end];

        // A `>=` branch only moves when the whole `||` part it sits in accepts
        // the installed version. `>=1.0 || >=2.0` with 1.5 installed must raise
        // the first part and leave the second: raising both would exclude
        // everything the second part was there to allow.
        if (std.mem.startsWith(u8, text, ">=")) {
            const part = partAround(pretty, m.start);
            const pc = constraint.parse(allocator, part) catch continue;
            const v = constraint.parseVersion(version) orelse continue;
            if (!pc.matches(v)) continue;
        }

        const dots = std.mem.count(u8, text, ".");
        const suffix: []const u8 = if (dots == 2 and std.mem.count(u8, without_suffix, ".") == 1)
            ".0"
        else
            "";

        const replacement = if (text[0] == '~' and dots != 1)
            try tildeReplacement(allocator, without_suffix, dots)
        else if (std.mem.eql(u8, text, "*") or std.mem.startsWith(u8, text, ">="))
            try std.fmt.allocPrint(allocator, ">={s}{s}", .{ without_suffix, suffix })
        else
            try std.fmt.allocPrint(allocator, "^{s}{s}", .{ without_suffix, suffix });

        try out.replaceRange(allocator, m.start, m.end - m.start, replacement);
    }

    const modified = out.items;
    const next = constraint.parse(allocator, modified) catch return pretty;

    // Equivalent constraints are not a change worth writing.
    const narrower = constraint.isSubsetOf(allocator, next, current) catch return pretty;
    const wider = constraint.isSubsetOf(allocator, current, next) catch return pretty;
    if (narrower and wider) return pretty;

    // And the rewrite must still admit everything the old constraint admitted
    // from the installed version upwards. A rewrite that drops the locked
    // version itself is a broken manifest, so it is discarded.
    const v = constraint.parseVersion(version) orelse return pretty;
    const floor = constraint.Constraint{ .groups = &.{&.{.{ .op = .gte, .version = v }}} };
    const both = constraint.combineConstraints(allocator, &.{ current, floor }, true) catch return pretty;
    const kept = constraint.isSubsetOf(allocator, both, next) catch return pretty;
    if (!kept) return pretty;

    return modified;
}

/// `{^([1-9][0-9]*|0\.\d+).*}` → `$1`: the part of a version that identifies
/// its major line. `1.3.0.0` → `1`, `0.5.1.0` → `0.5`, and anything else is
/// returned whole, exactly as a non-matching `Preg::replace` would.
fn majorOf(version: []const u8) []const u8 {
    if (version.len > 0 and version[0] >= '1' and version[0] <= '9') {
        var e: usize = 1;
        while (e < version.len and std.ascii.isDigit(version[e])) e += 1;
        return version[0..e];
    }
    if (std.mem.startsWith(u8, version, "0.") and version.len > 2 and std.ascii.isDigit(version[2])) {
        var e: usize = 2;
        while (e < version.len and std.ascii.isDigit(version[e])) e += 1;
        return version[0..e];
    }
    return version;
}

/// `{(?:\.(?:0|9999999))+(-dev)?$}` removed: `1.3.0.0` → `1.3`, `1.0.0.0` →
/// `1`, `1.9999999.9999999.9999999-dev` → `1`.
///
/// Note the anchor: the groups must END the string (after an optional `-dev`),
/// so `1.0.10` keeps every component.
fn withoutSuffix(version: []const u8) []const u8 {
    var cut = version.len;
    if (std.mem.endsWith(u8, version, "-dev")) cut -= 4;

    var groups: usize = 0;
    while (true) {
        if (std.mem.endsWith(u8, version[0..cut], ".0")) {
            cut -= 2;
            groups += 1;
        } else if (std.mem.endsWith(u8, version[0..cut], ".9999999")) {
            cut -= 8;
            groups += 1;
        } else break;
    }
    // No group matched: the regex did not match at all, so nothing — not even
    // the `-dev` — comes off.
    if (groups == 0) return version;
    return version[0..cut];
}

fn isPlainNumeric(text: []const u8) bool {
    if (text.len == 0) return false;
    var digits_in_part: usize = 0;
    for (text) |c| {
        if (std.ascii.isDigit(c)) {
            digits_in_part += 1;
        } else if (c == '.') {
            if (digits_in_part == 0) return false;
            digits_in_part = 0;
        } else return false;
    }
    return digits_in_part > 0;
}

/// `~` with other than one dot keeps its own precision: `~1.2.2` with 1.3.0
/// installed becomes `~1.3.0`, not `~1.3`, because `~1.3` and `~1.3.0` have
/// different upper bounds.
fn tildeReplacement(
    allocator: std.mem.Allocator,
    without_suffix: []const u8,
    dots: usize,
) ![]const u8 {
    var bits: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, without_suffix, '.');
    while (it.next()) |b| try bits.append(allocator, b);
    while (bits.items.len < dots + 1) try bits.append(allocator, "0");

    const joined = try std.mem.join(allocator, ".", bits.items[0 .. dots + 1]);
    return std.fmt.allocPrint(allocator, "~{s}", .{joined});
}

/// The `||`-delimited part of `pretty` that contains the byte at `offset`,
/// trimmed. `strrpos`/`strpos` over a single `|`, as Composer does, which lands
/// the boundary between the two pipes of a `||` and leaves the trim to tidy up.
fn partAround(pretty: []const u8, offset: usize) []const u8 {
    const start = if (std.mem.lastIndexOfScalar(u8, pretty[0..offset], '|')) |at| at + 1 else 0;
    const end = if (std.mem.indexOfScalarPos(u8, pretty, offset, '|')) |at| at else pretty.len;
    return std.mem.trim(u8, pretty[start..end], " \t\r\n|");
}

// ── the pattern ───────────────────────────────────────────────────────────────

const Match = struct { start: usize, end: usize };

/// Composer's bump pattern, transcribed:
///
///     (?<=,|\ |\||^)
///     (?P<constraint>
///           \^v?MAJOR(?:\.\d+)*        # ^2, ^2.1, ^2.1.3
///         | ~v?MAJOR(?:\.\d+){1,3}     # ~2.2, ~2.2.2, ~2.2.2.2
///         | v?MAJOR(?:\.[*x])+         # 2.*, 2.x.x
///         | >=v?\d+(?:\.\d+)*          # >=2, >=1.2
///         | \*                         # the full wildcard
///     )
///     (?=,|$|\ |\||@)
///
/// Alternation is ordered and each branch backtracks its own repeat, so a
/// branch that cannot reach a trailing separator at ANY length yields to the
/// next branch rather than matching a prefix.
fn findMatches(
    allocator: std.mem.Allocator,
    pretty: []const u8,
    major: []const u8,
) ![]const Match {
    var out: std.ArrayList(Match) = .empty;
    var i: usize = 0;
    while (i < pretty.len) {
        if (!leadingOk(pretty, i)) {
            i += 1;
            continue;
        }
        if (try matchAt(allocator, pretty, i, major)) |end| {
            try out.append(allocator, .{ .start = i, .end = end });
            i = end;
        } else i += 1;
    }
    return out.toOwnedSlice(allocator);
}

fn leadingOk(pretty: []const u8, i: usize) bool {
    if (i == 0) return true;
    return switch (pretty[i - 1]) {
        ',', ' ', '|' => true,
        else => false,
    };
}

fn trailingOk(pretty: []const u8, end: usize) bool {
    if (end >= pretty.len) return true;
    return switch (pretty[end]) {
        ',', ' ', '|', '@' => true,
        else => false,
    };
}

fn matchAt(
    allocator: std.mem.Allocator,
    pretty: []const u8,
    i: usize,
    major: []const u8,
) !?usize {
    if (try caretAlt(allocator, pretty, i, major)) |e| return e;
    if (try tildeAlt(allocator, pretty, i, major)) |e| return e;
    if (try starAlt(allocator, pretty, i, major)) |e| return e;
    if (try gteAlt(allocator, pretty, i)) |e| return e;
    if (pretty[i] == '*' and trailingOk(pretty, i + 1)) return i + 1;
    return null;
}

/// `\^v?MAJOR(?:\.\d+)*`
fn caretAlt(
    allocator: std.mem.Allocator,
    pretty: []const u8,
    i: usize,
    major: []const u8,
) !?usize {
    if (pretty[i] != '^') return null;
    var p = i + 1;
    if (p < pretty.len and pretty[p] == 'v') p += 1;
    if (!std.mem.startsWith(u8, pretty[p..], major)) return null;
    p += major.len;
    return longestWithSeparator(allocator, pretty, p, dotDigits, 0, std.math.maxInt(usize));
}

/// `~v?MAJOR(?:\.\d+){1,3}`
fn tildeAlt(
    allocator: std.mem.Allocator,
    pretty: []const u8,
    i: usize,
    major: []const u8,
) !?usize {
    if (pretty[i] != '~') return null;
    var p = i + 1;
    if (p < pretty.len and pretty[p] == 'v') p += 1;
    if (!std.mem.startsWith(u8, pretty[p..], major)) return null;
    p += major.len;
    return longestWithSeparator(allocator, pretty, p, dotDigits, 1, 3);
}

/// `v?MAJOR(?:\.[*x])+`
fn starAlt(
    allocator: std.mem.Allocator,
    pretty: []const u8,
    i: usize,
    major: []const u8,
) !?usize {
    var p = i;
    if (pretty[p] == 'v') p += 1;
    if (!std.mem.startsWith(u8, pretty[p..], major)) return null;
    p += major.len;
    return longestWithSeparator(allocator, pretty, p, dotWildcard, 1, std.math.maxInt(usize));
}

/// `>=v?\d+(?:\.\d+)*`
fn gteAlt(allocator: std.mem.Allocator, pretty: []const u8, i: usize) !?usize {
    if (!std.mem.startsWith(u8, pretty[i..], ">=")) return null;
    var p = i + 2;
    if (p < pretty.len and pretty[p] == 'v') p += 1;
    const digits_start = p;
    while (p < pretty.len and std.ascii.isDigit(pretty[p])) p += 1;
    if (p == digits_start) return null;
    return longestWithSeparator(allocator, pretty, p, dotDigits, 0, std.math.maxInt(usize));
}

/// One `\.\d+`.
fn dotDigits(pretty: []const u8, p: usize) ?usize {
    if (p >= pretty.len or pretty[p] != '.') return null;
    var e = p + 1;
    while (e < pretty.len and std.ascii.isDigit(pretty[e])) e += 1;
    return if (e == p + 1) null else e;
}

/// One `\.[*x]`.
fn dotWildcard(pretty: []const u8, p: usize) ?usize {
    if (p + 1 >= pretty.len or pretty[p] != '.') return null;
    return if (pretty[p + 1] == '*' or pretty[p + 1] == 'x') p + 2 else null;
}

/// Consume `step` greedily from `from`, then hand back the longest end that
/// both satisfies the trailing separator and used at least `min` repeats —
/// PCRE's backtracking, for a repeat whose body cannot itself vary.
fn longestWithSeparator(
    allocator: std.mem.Allocator,
    pretty: []const u8,
    from: usize,
    comptime step: fn ([]const u8, usize) ?usize,
    min: usize,
    max: usize,
) !?usize {
    var ends: std.ArrayList(usize) = .empty;
    try ends.append(allocator, from);
    var p = from;
    while (ends.items.len <= max) {
        const e = step(pretty, p) orelse break;
        try ends.append(allocator, e);
        p = e;
    }

    var n = ends.items.len;
    while (n > min) {
        n -= 1;
        if (trailingOk(pretty, ends.items[n])) return ends.items[n];
    }
    return null;
}

// ── tests ─────────────────────────────────────────────────────────────────────

const testing = std.testing;

/// Every expectation below was PRODUCED BY Composer, not reasoned out: the
/// table is the output of `VersionBumper::bumpRequirement()` called directly on
/// Composer 2.11.4 over these (constraint, version) pairs, recorded on
/// 2026-12-24. Three rows are worth knowing by heart, because each is a rule a
/// hand-written bump gets wrong:
///
///   * `^1.0` with 1.0.0 installed stays `^1.0` — the rewrite would be
///     equivalent, and an equivalent rewrite is not a change.
///   * `>= 1.0` (with the space) is NEVER bumped: the pattern wants digits
///     immediately after `>=`, and nothing else in it matches a bare `1.0`.
///   * `~1.3` becomes `^1.3.5`, but `~1.3.0` becomes `~1.3.5` — a tilde with
///     one dot has a different upper bound from one with two, and only the
///     second keeps its operator.
const corpus = [_]struct { []const u8, []const u8, []const u8 }{
    .{ "^1.0", "1.3.0", "^1.3" },
    .{ "^1.0", "1.2.3", "^1.2.3" },
    .{ "^1.0", "1.0.0", "^1.0" },
    .{ "^1.0", "2.0.0", "^1.0" },
    .{ "^1.0", "1.0.1", "^1.0.1" },
    .{ "^1", "1.3.0", "^1.3" },
    .{ "^1.2", "1.2.5", "^1.2.5" },
    .{ "^v1.0", "1.3.0", "^1.3" },
    .{ ">=1.0", "1.3.0", ">=1.3" },
    .{ ">=1.0 || >=3.0", "1.5.0", ">=1.5 || >=3.0" },
    .{ ">=1.0 || >=3.0", "3.2.0", ">=3.2 || >=3.2" },
    .{ "~1.0.0", "1.3.0", "~1.3.0" },
    .{ "~1.2.2", "1.2.5", "~1.2.5" },
    .{ "~1.0", "1.3.0", "^1.3" },
    .{ "~1.2.3.4", "1.2.3.9", "~1.2.3.9" },
    .{ "*", "1.3.0", ">=1.3" },
    .{ "1.*", "1.3.0", "^1.3" },
    .{ "1.*.*", "1.3.0", "^1.3.0" },
    .{ "1.x", "1.3.0", "^1.3" },
    .{ "^1.0@dev", "1.3.0", "^1.3@dev" },
    .{ "^1.0 || ^2.0", "2.1.0", "^1.0 || ^2.1" },
    .{ "^1.0 || ^2.0", "1.1.0", "^1.1 || ^2.0" },
    .{ "^1.0-beta", "1.3.0", "^1.0-beta" },
    .{ "dev-main", "1.3.0", "dev-main" },
    .{ "^1.0 || dev-main", "1.3.0", "^1.0 || dev-main" },
    .{ "1.2.3", "1.2.3", "1.2.3" },
    .{ "^0.5", "0.5.3", "^0.5.3" },
    .{ "^0.5.1", "0.5.3", "^0.5.3" },
    .{ "0.5.*", "0.5.3", "^0.5.3" },
    .{ "^1.0,<1.9", "1.3.0", "^1.3,<1.9" },
    .{ ">=1.0 <2.0", "1.3.0", ">=1.3 <2.0" },
    .{ "^1.0 || ~2.0.0", "1.3.0", "^1.3 || ~2.0.0" },
    .{ "^10.0", "10.4.0", "^10.4" },
    .{ "^1.0", "1.10.0", "^1.10" },
    .{ "^1.0", "1.0.10", "^1.0.10" },
    .{ ">=1.0.0", "1.3.0", ">=1.3.0" },
    .{ ">= 1.0", "1.3.0", ">= 1.0" },
    .{ "^2 | ^3", "3.1.0", "^2 | ^3.1" },
    .{ "^1.0@stable", "1.3.0", "^1.3@stable" },
    .{ "~1.3", "1.3.5", "^1.3.5" },
};

test "bumpRequirement reproduces Composer's own VersionBumper" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    for (corpus) |row| {
        const got = try bumpRequirement(arena.allocator(), row[0], row[1]);
        testing.expectEqualStrings(row[2], got) catch |e| {
            std.debug.print("  bump({s}, {s})\n", .{ row[0], row[1] });
            return e;
        };
    }
}

test "majorOf and withoutSuffix follow the regexes they transcribe" {
    try testing.expectEqualStrings("1", majorOf("1.3.0.0"));
    try testing.expectEqualStrings("0.5", majorOf("0.5.1.0"));
    try testing.expectEqualStrings("10", majorOf("10.2.0.0"));
    // `0\.\d+` matches `0.0`, so a 0.0.x line's "major" is `0.0` — CHECKED
    // against the PHP regex, not inferred from it.
    try testing.expectEqualStrings("0.0", majorOf("0.0.1.0"));

    try testing.expectEqualStrings("1.3", withoutSuffix("1.3.0.0"));
    try testing.expectEqualStrings("1", withoutSuffix("1.0.0.0"));
    try testing.expectEqualStrings("1", withoutSuffix("1.9999999.9999999.9999999-dev"));
    try testing.expectEqualStrings("1.0.10", withoutSuffix("1.0.10"));
    try testing.expectEqualStrings("1.2.3-dev", withoutSuffix("1.2.3-dev"));
}

test "the part around an offset is the alternative it sits in" {
    try testing.expectEqualStrings(">=1.0", partAround(">=1.0 || >=3.0", 0));
    try testing.expectEqualStrings(">=3.0", partAround(">=1.0 || >=3.0", 9));
    try testing.expectEqualStrings(">=1.0 <2.0", partAround(">=1.0 <2.0", 0));
}
