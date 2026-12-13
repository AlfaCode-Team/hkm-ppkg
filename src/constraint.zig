//! Composer's version constraint algebra.
//!
//! The foundation every resolution step stands on: "does version V satisfy
//! constraint C". Ported from `composer/semver`'s `VersionParser`, because the
//! rules are not the ones a reasonable person would guess and the differences
//! are silent —
//!
//!   * `~1.2` means `>=1.2 <2.0`, NOT `>=1.2 <1.3`. Tilde increments the
//!     component one place LEFT of the last one written. (`~1.2.3` does mean
//!     `>=1.2.3 <1.3.0`, which is where the wrong intuition comes from.)
//!   * every bound carries an implicit `-dev` suffix, so `^1.2.3` is
//!     `>=1.2.3.0-dev <2.0.0.0-dev` — that is what lets a dev build of a
//!     version satisfy a constraint on it.
//!   * versions normalise to FOUR components, so `1.2.3` is `1.2.3.0` and
//!     comparison is on the four, not three.
//!
//! Getting any of these subtly wrong yields a resolver that picks a plausible
//! but different version set from Composer's, which is the worst possible
//! outcome: it installs, it runs, and it disagrees with the lock everyone else
//! has.

const std = @import("std");
const lock = @import("lock.zig");

/// Release stability, ordered as PHP's `version_compare` orders the suffixes.
///
/// `patch` above `stable` is not a typo: `1.0.0-pl1` is a patched release and
/// sorts ABOVE `1.0.0`, exactly as `version_compare` says.
/// The value Composer pads a branch alias with (`1.2.x-dev` →
/// `1.2.9999999.9999999-dev`), so the alias sorts above every tagged release on
/// that branch.
pub const branch_alias_pad: u32 = 9999999;

pub const Stability = enum(u8) {
    dev = 0,
    alpha = 1,
    beta = 2,
    rc = 3,
    stable = 4,
    patch = 5,
};

/// Parse a `minimum-stability` value. Unknown text means `stable`, which is
/// the safe direction: a typo must not silently widen the pool to dev builds.
pub fn stabilityFromName(name: []const u8) Stability {
    const table = [_]struct { []const u8, Stability }{
        .{ "dev", .dev },
        .{ "alpha", .alpha },
        .{ "beta", .beta },
        .{ "rc", .rc },
        .{ "RC", .rc },
        .{ "stable", .stable },
    };
    for (table) |e| {
        if (std.ascii.eqlIgnoreCase(name, e[0])) return e[1];
    }
    return .stable;
}

pub const Version = struct {
    parts: [4]u32 = .{ 0, 0, 0, 0 },
    stability: Stability = .stable,
    /// The number after the suffix: `beta2` → 2.
    stability_num: u32 = 0,
    /// A non-numeric branch (`dev-master`); compares equal only to itself.
    branch: []const u8 = "",

    pub fn isBranch(self: Version) bool {
        return self.branch.len > 0;
    }

    pub fn order(a: Version, b: Version) std.math.Order {
        // A named branch is not on the numeric line at all. Composer treats two
        // different branches as incomparable; ordering them arbitrarily but
        // consistently keeps sorts total without implying one is "newer".
        if (a.isBranch() or b.isBranch()) {
            if (a.isBranch() and b.isBranch()) return std.mem.order(u8, a.branch, b.branch);
            return if (a.isBranch()) .lt else .gt;
        }

        for (a.parts, b.parts) |x, y| {
            if (x != y) return if (x < y) .lt else .gt;
        }
        const sa = @backingInt(a.stability);
        const sb = @backingInt(b.stability);
        if (sa != sb) return if (sa < sb) .lt else .gt;
        if (a.stability_num != b.stability_num) {
            return if (a.stability_num < b.stability_num) .lt else .gt;
        }
        return .eq;
    }
};

/// Parse a version, normalised or not: `1.2.3`, `v1.2`, `1.2.3.0`,
/// `1.0.0-beta.2`, `1.x-dev`, `2024-01-02`, `dev-master`.
///
/// The string goes through Composer's own normalisation (`lock.normalizeInto`),
/// so the meaning of every spelling is Composer's, not a second guess at it.
/// Returns null for a string Composer refuses, and for one whose normal form
/// does not fit the 256-byte buffer. That buffer is a ceiling of this function,
/// not of Composer: a version whose normal form exceeds 256 bytes parses as "not
/// a version" here. Declared divergence; the corpus has no row that long.
pub fn parseVersion(raw: []const u8) ?Version {
    var buf: [256]u8 = undefined;
    const normal = lock.normalizeInto(&buf, raw) catch return null;
    return fromNormalized(raw, normal);
}

/// Reads a normalised version back into the ordering struct. The input is always
/// Composer's normal form, so the shapes are: `dev-<branch>`, `N[.N…][-stab[N]]`
/// and `N[.N…]-dev`, with the date form carrying more than four components.
fn fromNormalized(raw: []const u8, n: []const u8) ?Version {
    if (std.mem.startsWith(u8, n, "dev-")) {
        // The branch slice must outlive `parseVersion`'s stack buffer, so it is
        // taken from the caller's input: every normalisation step either cuts
        // from the ends or rewrites only the `dev-` prefix, so the branch text
        // is always a verbatim substring of `raw`.
        const at = std.mem.indexOf(u8, raw, n[4..]) orelse return null;
        return .{ .branch = raw[at .. at + (n.len - 4)], .stability = .dev };
    }

    var numeric = n;
    // Composer's `parseStability` checks for a trailing `-dev` BEFORE it reads
    // the suffix, so `1.0.0.0-beta2-dev` is a dev build, not a beta.
    const dev = std.mem.endsWith(u8, n, "-dev");
    if (dev) numeric = n[0 .. n.len - 4];

    var suffix: []const u8 = "";
    if (std.mem.indexOfScalar(u8, numeric, '-')) |at| {
        suffix = numeric[at + 1 ..];
        numeric = numeric[0..at];
    }

    // Four components are kept, as before. A date-form version with more
    // components is truncated here; the ordering struct has no room for them.
    var out: Version = .{};
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, numeric, '.');
    while (it.next()) |part| {
        if (count >= 4) break;
        out.parts[count] = std.fmt.parseInt(u32, part, 10) catch return null;
        count += 1;
    }
    if (count == 0) return null;

    if (dev) {
        out.stability = .dev;
        return out;
    }
    if (suffix.len > 0) {
        const parsed = parseStability(suffix) orelse return .{
            .parts = out.parts,
            .branch = "",
            .stability = .stable,
        };
        out.stability = parsed.stability;
        out.stability_num = parsed.number;
    }
    return out;
}

fn parseOperandVersion(raw: []const u8) ?Version {
    var s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 0) return null;

    if (std.mem.startsWith(u8, s, "dev-")) {
        return .{ .branch = s[4..], .stability = .dev };
    }
    // The `<branch>-dev` spelling of the same thing, when the branch is not
    // numeric (`master-dev`). A numeric one (`2.0.x-dev`) is a real range.
    if (s[0] == 'v' or s[0] == 'V') s = s[1..];
    if (s.len == 0) return null;

    // Build metadata never affects precedence.
    if (std.mem.indexOfScalar(u8, s, '+')) |at| s = s[0..at];

    var numeric = s;
    var suffix: []const u8 = "";
    if (std.mem.indexOfAny(u8, s, "-")) |at| {
        numeric = s[0..at];
        suffix = s[at + 1 ..];
    }

    var out: Version = .{};
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, numeric, '.');
    while (it.next()) |part| {
        if (count >= 4) break;
        // `13.2.x-dev` is a BRANCH ALIAS, and Composer normalises it to
        // `13.2.9999999.9999999-dev` — padded to the maximum so it outranks
        // every real release on that branch. Zeroing instead makes
        // `13.2.x-dev` fail `^13.2.6`, which is how a lock referring to a
        // branch alias stops resolving.
        if (part.len == 1 and (part[0] == 'x' or part[0] == 'X' or part[0] == '*')) {
            while (count < 4) : (count += 1) out.parts[count] = branch_alias_pad;
            break;
        }
        if (part.len == 0) return null;
        out.parts[count] = std.fmt.parseInt(u32, part, 10) catch return null;
        count += 1;
    }
    if (count == 0) return null;

    if (suffix.len > 0) {
        const parsed = parseStability(suffix) orelse return .{
            .parts = out.parts,
            .branch = "",
            .stability = .stable,
        };
        out.stability = parsed.stability;
        out.stability_num = parsed.number;
    }
    return out;
}

const ParsedStability = struct { stability: Stability, number: u32 };

fn parseStability(raw: []const u8) ?ParsedStability {
    var s = raw;
    // Composer writes `-beta.2` and `-beta2`; both mean the same thing.
    var stability: Stability = .stable;
    var matched: usize = 0;

    const table = [_]struct { name: []const u8, s: Stability }{
        .{ .name = "dev", .s = .dev },
        .{ .name = "alpha", .s = .alpha },
        .{ .name = "a", .s = .alpha },
        .{ .name = "beta", .s = .beta },
        .{ .name = "b", .s = .beta },
        .{ .name = "rc", .s = .rc },
        .{ .name = "patch", .s = .patch },
        .{ .name = "pl", .s = .patch },
        .{ .name = "p", .s = .patch },
    };
    // Longest name first, so `alpha` is not read as `a` with a trailing `lpha`.
    var best: usize = 0;
    for (table) |entry| {
        if (s.len >= entry.name.len and std.ascii.eqlIgnoreCase(s[0..entry.name.len], entry.name)) {
            if (entry.name.len > best) {
                best = entry.name.len;
                stability = entry.s;
            }
        }
    }
    if (best == 0) return null;
    matched = best;

    var rest = s[matched..];
    rest = std.mem.trimStart(u8, rest, ".-");
    const number = std.fmt.parseInt(u32, rest, 10) catch 0;
    return .{ .stability = stability, .number = number };
}

// ── constraints ───────────────────────────────────────────────────────────────

pub const Op = enum { eq, ne, lt, lte, gt, gte };

/// One comparison. `any` is the unconstrained `*`.
pub const Term = struct {
    op: Op,
    version: Version,
    any: bool = false,

    pub fn matches(self: Term, v: Version) bool {
        if (self.any) return true;

        // A branch satisfies only an exact match on itself. Comparing
        // `dev-master` against `>=1.0` numerically would be meaningless, and
        // answering "true" there is how a resolver picks a branch nobody asked
        // for.
        if (v.isBranch() or self.version.isBranch()) {
            if (self.op != .eq and self.op != .ne) return false;
            const same = v.isBranch() and self.version.isBranch() and
                std.mem.eql(u8, v.branch, self.version.branch);
            return if (self.op == .eq) same else !same;
        }

        const o = v.order(self.version);
        return switch (self.op) {
            .eq => o == .eq,
            .ne => o != .eq,
            .lt => o == .lt,
            .lte => o != .gt,
            .gt => o == .gt,
            .gte => o != .lt,
        };
    }
};

/// A disjunction of conjunctions: `(a AND b) OR (c AND d)`.
///
/// Every Composer constraint reduces to this shape, which is why no general
/// boolean solver is needed to evaluate one.
pub const Constraint = struct {
    groups: []const []const Term,

    pub fn matches(self: Constraint, v: Version) bool {
        if (self.groups.len == 0) return true;
        for (self.groups) |group| {
            var all = true;
            for (group) |term| {
                if (!term.matches(v)) {
                    all = false;
                    break;
                }
            }
            if (all) return true;
        }
        return false;
    }

    /// Does `raw` (a version string) satisfy this?
    pub fn accepts(self: Constraint, raw: []const u8) bool {
        const v = parseVersion(raw) orelse return false;
        return self.matches(v);
    }

    /// The same constraint with every upper bound dropped.
    ///
    /// What `--ignore-platform-req=php+` means: keep the floor, lift the
    /// ceiling. A project whose dependencies declare `^8.1` can then be tested
    /// on PHP 9 without also pretending it runs on PHP 5 — which is what the
    /// unsuffixed form would say, and which is a different and much larger
    /// claim.
    ///
    /// A group left with no terms accepts everything, which is correct: `<8.0`
    /// with its ceiling removed is `*`.
    pub fn withoutUpperBounds(self: Constraint, allocator: std.mem.Allocator) !Constraint {
        var groups: std.ArrayList([]const Term) = .empty;
        for (self.groups) |group| {
            var kept: std.ArrayList(Term) = .empty;
            for (group) |term| {
                if (term.op == .lt or term.op == .lte) continue;
                try kept.append(allocator, term);
            }
            try groups.append(allocator, try kept.toOwnedSlice(allocator));
        }
        return .{ .groups = try groups.toOwnedSlice(allocator) };
    }
};

pub const Error = error{BadConstraint};

/// Parse a constraint expression.
pub fn parse(allocator: std.mem.Allocator, text: []const u8) !Constraint {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return .{ .groups = &.{} };

    var groups: std.ArrayList([]const Term) = .empty;

    // `||` (and the legacy single `|`) separate alternatives.
    var alt = std.mem.splitSequence(u8, trimmed, "||");
    while (alt.next()) |chunk| {
        var single = std.mem.splitScalar(u8, chunk, '|');
        while (single.next()) |piece| {
            const group = try parseGroup(allocator, piece);
            if (group.len > 0) try groups.append(allocator, group);
        }
    }

    if (groups.items.len == 0) return .{ .groups = &.{} };
    return .{ .groups = try groups.toOwnedSlice(allocator) };
}

/// One conjunction: comma- or space-separated terms, or a hyphen range.
fn parseGroup(allocator: std.mem.Allocator, text: []const u8) ![]const Term {
    const chunk = std.mem.trim(u8, text, " \t\r\n");
    if (chunk.len == 0) return &.{};

    var terms: std.ArrayList(Term) = .empty;

    // A hyphen range (`1.0 - 2.0`) must be spotted before tokenising, since its
    // separator is a space-delimited '-' that would otherwise split badly.
    if (std.mem.indexOf(u8, chunk, " - ")) |at| {
        const low = std.mem.trim(u8, chunk[0..at], " \t");
        const high = std.mem.trim(u8, chunk[at + 3 ..], " \t");
        try terms.append(allocator, .{ .op = .gte, .version = parseVersion(low) orelse return Error.BadConstraint });
        // An upper bound given to less precision is inclusive of that whole
        // range: `- 2.0` means "up to the end of 2.0", not "up to 2.0.0".
        try terms.append(allocator, .{ .op = .lt, .version = try hyphenUpperBound(high) });
        return terms.toOwnedSlice(allocator);
    }

    // `>= 8.1` is ONE term written with a space in it, not a bare `>=` followed
    // by `8.1`. Composer's splitter has a lookbehind that refuses to break after
    // an operator character for exactly this reason; tokenising on whitespace
    // and then rejoining is the same rule, arrived at from the other side.
    //
    // It matters more than the spelling suggests: a constraint that fails to
    // parse is not a near miss, it is a package whose requirement this tool
    // cannot evaluate at all.
    var it = std.mem.tokenizeAny(u8, chunk, ", \t");
    var pending: ?[]const u8 = null;
    var skip_alias = false;
    while (it.next()) |token| {
        if (skip_alias) {
            skip_alias = false;
            continue;
        }
        if (pending) |op| {
            pending = null;
            try appendTerms(allocator, try std.fmt.allocPrint(allocator, "{s}{s}", .{ op, token }), &terms);
            continue;
        }
        // `<source> as <alias>`: Composer normalises the source and drops the
        // alias (VersionParser::parseConstraint, line 328). An alias with no
        // source, or with no alias after it, is not a constraint.
        if (std.mem.eql(u8, token, "as")) {
            if (terms.items.len == 0) return Error.BadConstraint;
            skip_alias = true;
            continue;
        }
        if (isBareOperator(token)) {
            pending = token;
            continue;
        }
        try appendTerms(allocator, token, &terms);
    }
    // A trailing operator with nothing after it is malformed, and saying so
    // beats silently dropping half of what the manifest asked for.
    if (pending != null or skip_alias) return Error.BadConstraint;
    return terms.toOwnedSlice(allocator);
}

/// `^(v)?[xX*](\.[xX*])*$`. Null when the token is not a bare wildcard; true
/// when it is one Composer turns into `>=0.0.0.0-dev` (a `v` or a dot is
/// present); false for a lone `x`, `X` or `*`, which is match-all.
fn bareWildcard(token: []const u8) ?bool {
    var s = token;
    var with_v = false;
    if (s.len > 0 and (s[0] == 'v' or s[0] == 'V')) {
        with_v = true;
        s = s[1..];
    }
    if (s.len == 0 or !isWildChar(s[0])) return null;
    var dotted = false;
    var i: usize = 1;
    while (i < s.len) : (i += 2) {
        if (s[i] != '.' or i + 1 >= s.len or !isWildChar(s[i + 1])) return null;
        dotted = true;
    }
    return with_v or dotted;
}

fn isWildChar(c: u8) bool {
    return c == 'x' or c == 'X' or c == '*';
}

/// `master`, `trunk` or `default`, exactly as Composer's normalize spells them.
fn isDefaultBranchName(token: []const u8) bool {
    return std.mem.eql(u8, token, "master") or std.mem.eql(u8, token, "trunk") or std.mem.eql(u8, token, "default");
}

/// A token that is ONLY an operator, so the version it applies to is the next
/// token along.
fn isBareOperator(token: []const u8) bool {
    for ([_][]const u8{ ">=", "<=", "!=", "<>", "==", ">", "<", "=", "^", "~" }) |op| {
        if (std.mem.eql(u8, token, op)) return true;
    }
    return false;
}

fn hyphenUpperBound(raw: []const u8) !Version {
    const spec = try componentsOf(raw);
    // Fewer than three components → bump the last one given and exclude it.
    if (spec.count >= 3) {
        var v = spec.version;
        v.parts[3] += 1;
        return v;
    }
    var v = spec.version;
    const idx = if (spec.count == 0) 0 else spec.count - 1;
    v.parts[idx] += 1;
    var i = idx + 1;
    while (i < 4) : (i += 1) v.parts[i] = 0;
    v.stability = .dev;
    return v;
}

const Components = struct { version: Version, count: usize, has_stability: bool };

/// Split a version literal into its numeric components, remembering HOW MANY
/// were written — the thing every range operator keys off.
fn componentsOf(raw: []const u8) !Components {
    var s = std.mem.trim(u8, raw, " \t");
    if (s.len == 0) return Error.BadConstraint;
    if (s[0] == 'v' or s[0] == 'V') s = s[1..];

    var numeric = s;
    var has_stability = false;
    if (std.mem.indexOfScalar(u8, s, '-')) |at| {
        numeric = s[0..at];
        has_stability = true;
    }
    if (std.mem.indexOfScalar(u8, s, '@')) |at| {
        numeric = numeric[0..@min(numeric.len, at)];
        has_stability = true;
    }

    var out: Components = .{ .version = .{}, .count = 0, .has_stability = has_stability };
    var it = std.mem.splitScalar(u8, numeric, '.');
    while (it.next()) |part| {
        if (out.count >= 4) break;
        if (part.len == 0) return Error.BadConstraint;
        if (part.len == 1 and (part[0] == 'x' or part[0] == 'X' or part[0] == '*')) break;
        out.version.parts[out.count] = std.fmt.parseInt(u32, part, 10) catch return Error.BadConstraint;
        out.count += 1;
    }
    if (out.count == 0) return Error.BadConstraint;

    const full = parseOperandVersion(s) orelse return Error.BadConstraint;
    out.version.stability = full.stability;
    out.version.stability_num = full.stability_num;
    return out;
}

/// A comparator or exact-pin operand, read the way Composer reads it: a version
/// its normaliser accepts, or else `<branch>-dev`, which means `dev-<branch>`
/// (VersionParser::parseConstraint, lines 506-517). `feature-x-dev` is therefore
/// a branch, not a refusal.
fn operandVersion(operand: []const u8) ?Version {
    if (parseVersion(operand)) |v| return v;
    if (!std.mem.endsWith(u8, operand, "-dev")) return null;
    const branch = operand[0 .. operand.len - 4];
    // `-dev` alone spells the branch `dev-`, which Composer compares as a string
    // no version matches. This struct has no empty branch (an empty branch
    // would compare as 0.0.0.0), so it is refused: a declared divergence.
    if (branch.len == 0) return null;
    for (branch) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '/')) return null;
    }
    var spelled: [256]u8 = undefined;
    if ("dev-".len + branch.len > spelled.len) return null;
    @memcpy(spelled[0..4], "dev-");
    @memcpy(spelled[4 .. 4 + branch.len], branch);
    var buf: [256]u8 = undefined;
    const normal = lock.normalizeInto(&buf, spelled[0 .. 4 + branch.len]) catch return null;
    // The branch text is a substring of `operand`, so the slice outlives `buf`.
    return fromNormalized(branch, normal);
}

/// Expand one token into the terms it stands for.
fn appendTerms(allocator: std.mem.Allocator, raw_token: []const u8, out: *std.ArrayList(Term)) !void {
    var token = std.mem.trim(u8, raw_token, " \t");
    if (token.len == 0) return;

    if (std.mem.eql(u8, token, "*") or std.ascii.eqlIgnoreCase(token, "any")) {
        try out.append(allocator, .{ .op = .eq, .version = .{}, .any = true });
        return;
    }

    // Composer's `^(v)?[xX*](\.[xX*])*$` (VersionParser::parseConstraint, line
    // 345): a bare `x` or `*` is everything, but a `v`-prefixed or dotted
    // wildcard (`v*`, `x.x`, `*.*`) is `>=0.0.0.0-dev`, which excludes nothing
    // a dev build could be. Both forms are wildcards, so neither is a version.
    if (bareWildcard(token)) |dotted_or_v| {
        if (dotted_or_v) {
            try out.append(allocator, .{ .op = .gte, .version = parseVersion("0.0.0.0-dev").? });
        } else {
            try out.append(allocator, .{ .op = .eq, .version = .{}, .any = true });
        }
        return;
    }

    // A trailing stability flag (`@dev`, `@stable`) selects which stabilities
    // are acceptable rather than which versions; the version half still applies.
    if (std.mem.indexOfScalar(u8, token, '@')) |at| {
        token = std.mem.trim(u8, token[0..at], " \t");
        if (token.len == 0) {
            try out.append(allocator, .{ .op = .eq, .version = .{}, .any = true });
            return;
        }
    }

    // A source reference (`dev-foo#abc`, `1.x-dev#abc`) names the branch and
    // not the commit: Composer keeps the part before the `#`
    // (VersionParser::parseConstraint, line 341).
    if (std.mem.indexOfScalar(u8, token, '#')) |at| {
        const head = token[0..at];
        const branch_like = std.ascii.startsWithIgnoreCase(head, "dev-") or
            (head.len >= 6 and std.ascii.eqlIgnoreCase(head[head.len - 6 ..], ".x-dev"));
        if (branch_like and at + 1 < token.len) token = head;
    }

    // A bare `master`, `trunk` or `default` is the branch of that name
    // (Composer's normalize, line 143), so it takes the branch path.
    if (std.ascii.startsWithIgnoreCase(token, "dev-") or isDefaultBranchName(token)) {
        try out.append(allocator, .{ .op = .eq, .version = parseVersion(token) orelse return Error.BadConstraint });
        return;
    }

    inline for (.{
        .{ ">=", Op.gte },
        .{ "<=", Op.lte },
        .{ "!=", Op.ne },
        .{ "<>", Op.ne },
        .{ ">", Op.gt },
        .{ "<", Op.lt },
        .{ "==", Op.eq },
        .{ "=", Op.eq },
    }) |pair| {
        if (std.mem.startsWith(u8, token, pair[0])) {
            const operand = token[pair[0].len..];
            var v = operandVersion(operand) orelse return Error.BadConstraint;
            // Composer's implicit `-dev` (VersionParser::parseConstraint, line
            // 522): a `<` or `>=` bound with no stability of its own is read as
            // its `-dev` form, so `>=2` admits `2.0.0.0-RC1` and `<2` does not.
            // An operand that carries `@flag` was handled above, and a branch
            // has no numeric bound to adjust.
            const bound_is_lower_or_upper = pair[1] == Op.lt or pair[1] == Op.gte;
            if (bound_is_lower_or_upper and !v.isBranch() and
                std.mem.indexOfScalar(u8, raw_token, '@') == null and
                !lock.endsWithModifier(operand))
            {
                v.stability = .dev;
                v.stability_num = 0;
            }
            try out.append(allocator, .{ .op = pair[1], .version = v });
            return;
        }
    }

    if (token[0] == '^') return caret(allocator, token[1..], out);
    if (token[0] == '~') return tilde(allocator, token[1..], out);

    // A wildcard is only an X-RANGE when nothing follows it. `1.2.*` is the
    // range `>=1.2 <1.3`, but `13.2.x-dev` is a BRANCH ALIAS — one specific
    // version, `13.2.9999999.9999999-dev` — and matches only itself.
    // Composer's X-range pattern is anchored at the end for exactly this
    // reason. Treating the second as a range makes `13.2.6` satisfy a
    // requirement that asked for the 13.2 development branch, which is how a
    // resolver quietly swaps a branch for a tag.
    const has_suffix = std.mem.indexOfScalar(u8, token, '-') != null;
    if (!has_suffix and std.mem.indexOfAny(u8, token, "xX*") != null) {
        return wildcard(allocator, token, out);
    }

    // A bare version is an EXACT pin at every precision. `1.0` normalises to
    // `1.0.0.0` and matches only that — it is not shorthand for the 1.0 series,
    // however much it reads like one. Composer answers false for `3.0.2` against
    // `3.0`, and a resolver that answers true silently accepts a patch release
    // where an exact version was pinned.
    // Validated by Composer's grammar (operandVersion), not by componentsOf: Composer
    // accepts a trailing dot (`23.` is `23.0.0.0`), which componentsOf refuses.
    try out.append(allocator, .{ .op = .eq, .version = operandVersion(token) orelse return Error.BadConstraint });
}

/// Composer normalises a caret or tilde operand whole, so the lower bound of a
/// branch-alias operand (`1.x-dev`) keeps its `9999999` padding. Zero-padding the
/// written components, as `lowerBound` does, gives `1.0.0.0-dev` instead.
fn lowerBoundOf(body: []const u8, spec: Components) Version {
    if (isAliasOperand(body)) {
        var buf: [128]u8 = undefined;
        const text = if (std.mem.endsWith(u8, body, "-dev")) body else (std.fmt.bufPrint(&buf, "{s}-dev", .{body}) catch return lowerBound(spec));
        if (parseVersion(text)) |v| return v;
    }
    return lowerBound(spec);
}

/// A caret or tilde operand ending in a branch alias (`1.x-dev`, `2.0.*-dev`).
fn isAliasOperand(body: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(body, "x-dev") or std.ascii.endsWithIgnoreCase(body, "*-dev");
}

/// `^1.2.3` → `>=1.2.3.0-dev <2.0.0.0-dev`; `^0.2.3` → `<0.3.0`; `^0.0.3` → `<0.0.4`.
///
/// The bound moves at the left-most NON-ZERO component, which is what "does not
/// change the left-most non-zero digit" means in practice.
fn caret(allocator: std.mem.Allocator, body: []const u8, out: *std.ArrayList(Term)) !void {
    const spec = try componentsOf(body);

    var position: usize = 0;
    if (spec.version.parts[0] != 0 or spec.count < 2) {
        position = 0;
    } else if (spec.version.parts[1] != 0 or spec.count < 3) {
        position = 1;
    } else {
        position = 2;
    }

    try out.append(allocator, .{ .op = .gte, .version = lowerBoundOf(body, spec) });
    try out.append(allocator, .{ .op = .lt, .version = bump(spec.version, position) });
}

/// `~1.2.3` → `>=1.2.3.0-dev <1.3.0.0-dev`; `~1.2` → `<2.0.0.0-dev`.
///
/// The upper bound moves one position LEFT of the last component written —
/// which is why `~1.2` and `~1.2.3` behave differently, and why this is the
/// operator most often mis-remembered.
fn tilde(allocator: std.mem.Allocator, body: []const u8, out: *std.ArrayList(Term)) !void {
    const spec = try componentsOf(body);
    // An alias operand (`2.0.x-dev`) counts its wildcard as one more written
    // component, so `~2.0.x-dev` is `<2.1.0.0-dev`, as Composer gives it.
    const written: usize = if (isAliasOperand(body)) spec.count + 1 else spec.count;
    const position = if (written <= 1) 0 else written - 2;

    try out.append(allocator, .{ .op = .gte, .version = lowerBoundOf(body, spec) });
    try out.append(allocator, .{ .op = .lt, .version = bump(spec.version, position) });
}

fn wildcard(allocator: std.mem.Allocator, token: []const u8, out: *std.ArrayList(Term)) !void {
    return wildcardFrom(allocator, try componentsOf(token), out);
}

/// `1.2.*` → `>=1.2.0.0-dev <1.3.0.0-dev`.
fn wildcardFrom(allocator: std.mem.Allocator, spec: Components, out: *std.ArrayList(Term)) !void {
    var low = spec.version;
    var i = spec.count;
    while (i < 4) : (i += 1) low.parts[i] = 0;
    low.stability = .dev;
    low.stability_num = 0;

    try out.append(allocator, .{ .op = .gte, .version = low });
    try out.append(allocator, .{ .op = .lt, .version = bump(spec.version, spec.count - 1) });
}

/// The `>=` bound: the written version, padded, carrying the implicit `-dev`
/// that lets a dev build of exactly this version satisfy the constraint.
fn lowerBound(spec: Components) Version {
    var v = spec.version;
    var i = spec.count;
    while (i < 4) : (i += 1) v.parts[i] = 0;
    if (!spec.has_stability) {
        v.stability = .dev;
        v.stability_num = 0;
    }
    return v;
}

/// Increment `position`, zero everything after it, and mark it `-dev` so the
/// bound excludes every pre-release of the version it names.
fn bump(version: Version, position: usize) Version {
    var v = version;
    v.parts[position] += 1;
    var i = position + 1;
    while (i < 4) : (i += 1) v.parts[i] = 0;
    v.stability = .dev;
    v.stability_num = 0;
    v.branch = "";
    return v;
}

// ── interval algebra (Composer\Semver\Intervals) ──────────────────────────────
//
// Composer answers "which versions does this constraint accept" as a list of
// numeric intervals plus a separate branch set, and derives `isSubsetOf`,
// `haveIntersections` and `compactConstraint` from that list. This is a port of
// `Intervals.php` (the copy in composer 2.11.2's vendor tree) working on a tree
// shaped the way `VersionParser::parseConstraints` shapes one. The shape matters:
// the algorithm is not canonical, so one set written as two trees can yield two
// interval lists, and `isSubsetOf` compares interval lists exactly.
//
// Branches (`dev-*`) are a SEPARATE set from the numeric line. The set operations
// on them are PHP's `array_intersect` / `array_diff` / `array_merge` /
// `array_unique`, and those keep or renumber keys. `isSubsetOf` looks branch names
// up by key, so the keys are carried, not dropped.
//
// Checked against Composer by test/parity/intervals/intervals_corpus.json, written
// by test/parity/intervals/gen.php. Declared divergences:
//   * the upper bound of an unbounded interval, Composer's version
//     `9223372036854775807.0.0.0`, is the flag `Leaf.infinity`, because `Version`
//     parts are u32;
//   * Composer's `$intervalsCache` and `$compactedCache` are not kept. They
//     memoise a pure function of the constraint's string form, so they change
//     speed and not answers.

/// A node of Composer's constraint tree: `leaf` is `Constraint(op, version)`,
/// `multi` is `MultiConstraint`.
pub const Node = union(enum) {
    match_all,
    match_none,
    leaf: Leaf,
    multi: Multi,
};

pub const Leaf = struct {
    op: Op,
    version: Version,
    /// Composer's `9223372036854775807.0.0.0`, the bound of an unbounded interval.
    infinity: bool = false,
};

pub const Multi = struct {
    conjunctive: bool,
    children: []const Node,
};

pub const Interval = struct {
    start: Leaf,
    end: Leaf,
};

/// A branch name with the key Composer's array carries for it.
pub const BranchName = struct {
    key: usize,
    /// The full version string, `dev-` prefix included, as `Constraint::getVersion()` gives it.
    name: []const u8,
};

pub const Branches = struct {
    names: []const BranchName,
    exclude: bool,
};

pub const Intervals = struct {
    numeric: []const Interval,
    branches: Branches,
};

/// `MultiConstraint::__construct` refuses fewer than two children. Composer's
/// `compactConstraint` reaches that refusal for an input whose numeric line is
/// empty and whose only branch is excluded, e.g. `!=dev-x <1.0 >2.0`.
pub const IntervalError = error{ InvalidMultiConstraint, OutOfMemory };

const from_zero: Leaf = .{ .op = .gte, .version = .{ .stability = .dev } };
const until_infinity: Leaf = .{ .op = .lt, .version = .{}, .infinity = true };

fn isZeroDev(v: Version) bool {
    if (v.isBranch() or v.stability != .dev or v.stability_num != 0) return false;
    return v.parts[0] == 0 and v.parts[1] == 0 and v.parts[2] == 0 and v.parts[3] == 0;
}

fn sameVersion(a: Version, b: Version) bool {
    return std.mem.eql(u32, &a.parts, &b.parts) and a.stability == b.stability and
        a.stability_num == b.stability_num and std.mem.eql(u8, a.branch, b.branch);
}

/// `version_compare($a, $b)` for two numeric bounds, the infinity included.
fn boundOrder(a: Leaf, b: Leaf) std.math.Order {
    if (a.infinity or b.infinity) {
        if (a.infinity and b.infinity) return .eq;
        return if (a.infinity) .gt else .lt;
    }
    return a.version.order(b.version);
}

/// `$a->getVersion() === $b->getVersion()`: the same version string.
fn sameVersionOf(a: Leaf, b: Leaf) bool {
    if (a.infinity or b.infinity) return a.infinity == b.infinity;
    return sameVersion(a.version, b.version);
}

/// `(string) $a === (string) $b`: the same operator and the same version string.
fn sameBound(a: Leaf, b: Leaf) bool {
    return a.op == b.op and sameVersionOf(a, b);
}

fn isFromZero(l: Leaf) bool {
    return sameBound(l, from_zero);
}

fn isUntilInfinity(l: Leaf) bool {
    return sameBound(l, until_infinity);
}

fn isMatchAll(n: Node) bool {
    return switch (n) {
        .match_all => true,
        else => false,
    };
}

fn isMatchNone(n: Node) bool {
    return switch (n) {
        .match_none => true,
        else => false,
    };
}

fn nodeIsFromZero(n: Node) bool {
    return switch (n) {
        .leaf => |l| isFromZero(l),
        else => false,
    };
}

fn oneInterval(a: std.mem.Allocator, iv: Interval) ![]const Interval {
    const s = try a.alloc(Interval, 1);
    s[0] = iv;
    return s;
}

fn oneName(a: std.mem.Allocator, key: usize, name: []const u8) ![]const BranchName {
    const s = try a.alloc(BranchName, 1);
    s[0] = .{ .key = key, .name = name };
    return s;
}

fn anyDev() Branches {
    return .{ .names = &.{}, .exclude = true };
}

fn noDev() Branches {
    return .{ .names = &.{}, .exclude = false };
}

fn hasName(list: []const BranchName, name: []const u8) bool {
    for (list) |n| {
        if (std.mem.eql(u8, n.name, name)) return true;
    }
    return false;
}

/// `array_intersect($lhs, $rhs)`: the entries of `lhs` whose value is in `rhs`, keys kept.
fn arrayIntersect(a: std.mem.Allocator, lhs: []const BranchName, rhs: []const BranchName) ![]const BranchName {
    var out: std.ArrayList(BranchName) = .empty;
    for (lhs) |n| {
        if (hasName(rhs, n.name)) try out.append(a, n);
    }
    return out.toOwnedSlice(a);
}

/// `array_diff($lhs, $rhs)`: the entries of `lhs` whose value is not in `rhs`, keys kept.
fn arrayDiff(a: std.mem.Allocator, lhs: []const BranchName, rhs: []const BranchName) ![]const BranchName {
    var out: std.ArrayList(BranchName) = .empty;
    for (lhs) |n| {
        if (!hasName(rhs, n.name)) try out.append(a, n);
    }
    return out.toOwnedSlice(a);
}

/// `array_merge($lhs, $rhs)`: both lists in order, integer keys renumbered from 0.
fn arrayMerge(a: std.mem.Allocator, lhs: []const BranchName, rhs: []const BranchName) ![]const BranchName {
    var out: std.ArrayList(BranchName) = .empty;
    for (lhs) |n| try out.append(a, .{ .key = out.items.len, .name = n.name });
    for (rhs) |n| try out.append(a, .{ .key = out.items.len, .name = n.name });
    return out.toOwnedSlice(a);
}

/// `array_unique($names)`: the first occurrence of each value, its key kept.
fn arrayUnique(a: std.mem.Allocator, list: []const BranchName) ![]const BranchName {
    var out: std.ArrayList(BranchName) = .empty;
    for (list) |n| {
        if (!hasName(out.items, n.name)) try out.append(a, n);
    }
    return out.toOwnedSlice(a);
}

/// `Intervals::generateIntervals($constraint, $stopOnFirstValidInterval)`.
fn generate(a: std.mem.Allocator, node: Node, stop_first: bool) IntervalError!Intervals {
    switch (node) {
        .match_all => return .{
            .numeric = try oneInterval(a, .{ .start = from_zero, .end = until_infinity }),
            .branches = anyDev(),
        },
        .match_none => return .{ .numeric = &.{}, .branches = noDev() },
        .leaf => |l| return singleIntervals(a, l),
        .multi => |m| return combine(a, m, stop_first),
    }
}

/// `Intervals::generateSingleConstraintIntervals`.
fn singleIntervals(a: std.mem.Allocator, l: Leaf) IntervalError!Intervals {
    if (l.version.isBranch()) {
        const name = try std.fmt.allocPrint(a, "dev-{s}", .{l.version.branch});
        switch (l.op) {
            .ne => return .{
                .numeric = try oneInterval(a, .{ .start = from_zero, .end = until_infinity }),
                .branches = .{ .names = try oneName(a, 0, name), .exclude = true },
            },
            .eq => return .{
                .numeric = &.{},
                .branches = .{ .names = try oneName(a, 0, name), .exclude = false },
            },
            else => return .{ .numeric = &.{}, .branches = noDev() },
        }
    }
    switch (l.op) {
        .gt, .gte => return .{
            .numeric = try oneInterval(a, .{ .start = l, .end = until_infinity }),
            .branches = noDev(),
        },
        .lt, .lte => {
            if (l.op == .lt and isZeroDev(l.version)) return .{ .numeric = &.{}, .branches = noDev() };
            return .{
                .numeric = try oneInterval(a, .{ .start = from_zero, .end = l }),
                .branches = noDev(),
            };
        },
        .ne => {
            const pair = try a.alloc(Interval, 2);
            pair[0] = .{ .start = from_zero, .end = .{ .op = .lt, .version = l.version } };
            pair[1] = .{ .start = .{ .op = .gt, .version = l.version }, .end = until_infinity };
            return .{ .numeric = pair, .branches = anyDev() };
        },
        .eq => return .{
            .numeric = try oneInterval(a, .{
                .start = .{ .op = .gte, .version = l.version },
                .end = .{ .op = .lte, .version = l.version },
            }),
            .branches = noDev(),
        },
    }
}

const Border = struct { leaf: Leaf, start: bool };

/// The `usort` comparator of `generateIntervals`: version first, then the
/// operator's rank (`>=` -3, `<` -2, `>` 2, `<=` 3). PHP's sort is stable, so
/// equal borders keep their input order.
fn borderOrder(x: Border, y: Border) std.math.Order {
    const v = boundOrder(x.leaf, y.leaf);
    if (v != .eq) return v;
    return std.math.order(opRank(x.leaf.op), opRank(y.leaf.op));
}

fn opRank(op: Op) i32 {
    return switch (op) {
        .gte => -3,
        .lt => -2,
        .gt => 2,
        .lte => 3,
        else => 0,
    };
}

fn sortBorders(items: []Border) void {
    var i: usize = 1;
    while (i < items.len) : (i += 1) {
        const x = items[i];
        var j = i;
        while (j > 0 and borderOrder(items[j - 1], x) == .gt) : (j -= 1) items[j] = items[j - 1];
        items[j] = x;
    }
}

/// The `MultiConstraint` arm of `generateIntervals`: branches by set algebra, then
/// the numeric sweep over sorted borders.
fn combine(a: std.mem.Allocator, m: Multi, stop_first: bool) IntervalError!Intervals {
    const results = try a.alloc(Intervals, m.children.len);
    for (m.children, 0..) |child, i| results[i] = try generate(a, child, false);

    var br: Branches = if (m.conjunctive) anyDev() else noDev();
    for (results) |r| {
        const b = r.branches;
        if (!m.conjunctive) {
            if (b.exclude) {
                if (br.exclude) {
                    br.names = try arrayIntersect(a, br.names, b.names);
                } else {
                    br.exclude = true;
                    br.names = try arrayDiff(a, b.names, br.names);
                }
            } else {
                if (br.exclude) {
                    br.names = try arrayDiff(a, br.names, b.names);
                } else {
                    br.names = try arrayMerge(a, br.names, b.names);
                }
            }
        } else {
            if (b.exclude) {
                if (br.exclude) {
                    br.names = try arrayMerge(a, br.names, b.names);
                } else {
                    br.names = try arrayDiff(a, br.names, b.names);
                }
            } else {
                if (br.exclude) {
                    br.names = try arrayDiff(a, b.names, br.names);
                    br.exclude = false;
                } else {
                    br.names = try arrayIntersect(a, br.names, b.names);
                }
            }
        }
    }
    br.names = try arrayUnique(a, br.names);

    if (results.len == 1) return .{ .numeric = results[0].numeric, .branches = br };

    var borders: std.ArrayList(Border) = .empty;
    for (results) |r| {
        for (r.numeric) |iv| {
            try borders.append(a, .{ .leaf = iv.start, .start = true });
            try borders.append(a, .{ .leaf = iv.end, .start = false });
        }
    }
    sortBorders(borders.items);

    const threshold: i64 = if (m.conjunctive) @intCast(results.len) else 1;
    var active: i64 = 0;
    var out: std.ArrayList(Interval) = .empty;
    var start: ?Leaf = null;
    for (borders.items) |bd| {
        active += if (bd.start) 1 else -1;
        if (start == null and active >= threshold) {
            start = bd.leaf;
        } else if (start) |s| {
            if (active < threshold) {
                const empty = boundOrder(s, bd.leaf) == .eq and
                    ((s.op == .gt and bd.leaf.op == .lte) or (s.op == .gte and bd.leaf.op == .lt));
                // An empty interval is dropped (PHP's `unset`, which leaves the index unused).
                if (!empty) {
                    try out.append(a, .{ .start = s, .end = bd.leaf });
                    if (stop_first) break;
                }
                start = null;
            }
        }
    }
    return .{ .numeric = try out.toOwnedSlice(a), .branches = br };
}

fn compactConstraintNode(a: std.mem.Allocator, node: Node) IntervalError!Node {
    const m = switch (node) {
        .multi => |mm| mm,
        else => return node,
    };
    const iv = try generate(a, .{ .multi = m }, false);
    const numeric = iv.numeric;
    const count = numeric.len;

    var constraints: std.ArrayList(Node) = .empty;
    var has_numeric_match_all = false;

    if (count == 1 and isFromZero(numeric[0].start) and isUntilInfinity(numeric[0].end)) {
        try constraints.append(a, .{ .leaf = from_zero });
        has_numeric_match_all = true;
    } else {
        var skip_not_equal = false;
        if (!iv.branches.exclude and count > 1 and
            isFromZero(numeric[0].start) and isUntilInfinity(numeric[count - 1].end))
        {
            skip_not_equal = true;
            var i: usize = 0;
            while (i < count - 1) : (i += 1) {
                if (numeric[i].end.op != .lt or numeric[i + 1].start.op != .gt or
                    !sameVersionOf(numeric[i].end, numeric[i + 1].start))
                {
                    skip_not_equal = false;
                    break;
                }
            }
        }

        var un: std.ArrayList(Node) = .empty;
        for (numeric, 0..) |cur, i| {
            if (!skip_not_equal and cur.end.op == .lt and i + 1 < count) {
                const next = numeric[i + 1];
                if (sameVersionOf(cur.end, next.start) and next.start.op == .gt) {
                    if (un.items.len == 0 and !isFromZero(cur.start)) try un.append(a, .{ .leaf = cur.start });
                    try un.append(a, .{ .leaf = .{ .op = .ne, .version = cur.end.version, .infinity = cur.end.infinity } });
                    continue;
                }
            }

            if (un.items.len > 0) {
                if (!isUntilInfinity(cur.end)) try un.append(a, .{ .leaf = cur.end });
                if (un.items.len > 1) {
                    try constraints.append(a, .{ .multi = .{ .conjunctive = true, .children = try un.toOwnedSlice(a) } });
                } else {
                    try constraints.append(a, un.items[0]);
                }
                un = .empty;
                continue;
            }

            if (sameVersionOf(cur.start, cur.end) and cur.start.op == .gte and cur.end.op == .lte) {
                try constraints.append(a, .{ .leaf = .{ .op = .eq, .version = cur.start.version, .infinity = cur.start.infinity } });
                continue;
            }

            if (isFromZero(cur.start)) {
                try constraints.append(a, .{ .leaf = cur.end });
            } else if (isUntilInfinity(cur.end)) {
                try constraints.append(a, .{ .leaf = cur.start });
            } else {
                const pair = try a.alloc(Node, 2);
                pair[0] = .{ .leaf = cur.start };
                pair[1] = .{ .leaf = cur.end };
                try constraints.append(a, .{ .multi = .{ .conjunctive = true, .children = pair } });
            }
        }
    }

    var devs: std.ArrayList(Node) = .empty;
    if (iv.branches.names.len == 0) {
        if (iv.branches.exclude and has_numeric_match_all) return .match_all;
    } else {
        for (iv.branches.names) |n| {
            const v: Version = .{ .branch = n.name[4..], .stability = .dev };
            try devs.append(a, .{ .leaf = .{ .op = if (iv.branches.exclude) .ne else .eq, .version = v } });
        }
        if (iv.branches.exclude) {
            if (constraints.items.len > 1) {
                const kids = try a.alloc(Node, 1 + devs.items.len);
                kids[0] = .{ .multi = .{ .conjunctive = false, .children = try constraints.toOwnedSlice(a) } };
                @memcpy(kids[1..], devs.items);
                return .{ .multi = .{ .conjunctive = true, .children = kids } };
            }
            if (constraints.items.len == 1 and nodeIsFromZero(constraints.items[0])) {
                if (devs.items.len > 1) return .{ .multi = .{ .conjunctive = true, .children = try devs.toOwnedSlice(a) } };
                return devs.items[0];
            }
            if (constraints.items.len + devs.items.len < 2) return error.InvalidMultiConstraint;
            const all = try a.alloc(Node, constraints.items.len + devs.items.len);
            @memcpy(all[0..constraints.items.len], constraints.items);
            @memcpy(all[constraints.items.len..], devs.items);
            return .{ .multi = .{ .conjunctive = true, .children = all } };
        }
        try constraints.appendSlice(a, devs.items);
    }

    if (constraints.items.len > 1) return .{ .multi = .{ .conjunctive = false, .children = try constraints.toOwnedSlice(a) } };
    if (constraints.items.len == 1) return constraints.items[0];
    return .match_none;
}

/// A `Term` as a tree node: `*` is MatchAll, anything else a `Constraint`.
fn termNode(t: Term) Node {
    if (t.any) return .match_all;
    return .{ .leaf = .{ .op = t.op, .version = t.version } };
}

/// The tree `VersionParser::parseConstraints` builds for `c`: a `Constraint` for a
/// lone term, a conjunctive `MultiConstraint` for a comma- or space-joined group,
/// and a disjunctive one over the groups, optimised as `MultiConstraint::create` does.
pub fn toNode(a: std.mem.Allocator, c: Constraint) IntervalError!Node {
    if (c.groups.len == 0) return .match_all;
    var groups: std.ArrayList(Node) = .empty;
    for (c.groups) |group| {
        if (group.len == 0) {
            try groups.append(a, .match_all);
        } else if (group.len == 1) {
            try groups.append(a, termNode(group[0]));
        } else {
            const kids = try a.alloc(Node, group.len);
            for (group, 0..) |t, i| kids[i] = termNode(t);
            try groups.append(a, .{ .multi = .{ .conjunctive = true, .children = kids } });
        }
    }
    return createDisjunction(a, groups.items);
}

/// `MultiConstraint::create($groups, false)`.
fn createDisjunction(a: std.mem.Allocator, items: []const Node) IntervalError!Node {
    if (items.len == 0) return .match_all;
    if (items.len == 1) return items[0];
    if (try mergeAdjacent(a, items)) |merged| {
        if (merged.len == 1) return merged[0];
        return .{ .multi = .{ .conjunctive = false, .children = merged } };
    }
    return .{ .multi = .{ .conjunctive = false, .children = try a.dupe(Node, items) } };
}

/// `MultiConstraint::optimizeConstraints`: fuses `>=a <b` followed by `>=b <c`
/// into `>=a <c` (a disjunction it is only allowed to fuse with adjacent groups).
fn mergeAdjacent(a: std.mem.Allocator, items: []const Node) IntervalError!?[]const Node {
    var merged: std.ArrayList(Node) = .empty;
    var left = items[0];
    var optimized = false;
    for (items[1..]) |right| {
        if (try mergeablePair(a, left, right)) |pair| {
            optimized = true;
            left = .{ .multi = .{ .conjunctive = true, .children = try a.dupe(Node, &pair) } };
        } else {
            try merged.append(a, left);
            left = right;
        }
    }
    if (!optimized) return null;
    try merged.append(a, left);
    return try merged.toOwnedSlice(a);
}

fn mergeablePair(a: std.mem.Allocator, left: Node, right: Node) IntervalError!?[2]Node {
    const l = switch (left) {
        .multi => |m| m,
        else => return null,
    };
    const r = switch (right) {
        .multi => |m| m,
        else => return null,
    };
    if (!l.conjunctive or !r.conjunctive or l.children.len != 2 or r.children.len != 2) return null;
    const l0 = try render(a, l.children[0]);
    const l1 = try render(a, l.children[1]);
    const r0 = try render(a, r.children[0]);
    const r1 = try render(a, r.children[1]);
    if (!(l0.len >= 2 and l0[0] == '>' and l0[1] == '=')) return null;
    if (!(l1.len >= 1 and l1[0] == '<')) return null;
    if (!(r0.len >= 2 and r0[0] == '>' and r0[1] == '=')) return null;
    if (!(r1.len >= 1 and r1[0] == '<')) return null;
    if (!std.mem.eql(u8, tailFrom(l1, 2), tailFrom(r0, 3))) return null;
    return .{ l.children[0], r.children[1] };
}

/// PHP's `substr($s, $n)` for a string of at least `n` bytes, and "" past it.
fn tailFrom(s: []const u8, n: usize) []const u8 {
    return if (s.len > n) s[n..] else "";
}

/// Composer's `(string)` form of a node: `op version` for a leaf, `[a b]` for a
/// conjunction, `[a || b]` for a disjunction, `*` and `[]` for MatchAll and MatchNone.
/// The same tree, rendered so that `parse` reads it back.
///
/// `render` reproduces composer's `MultiConstraint::__toString`, brackets and
/// all — `[>=1.0.0.0-dev <2.0.0.0-dev]` — which is right for a string a plugin
/// prints and wrong for one anything parses: neither composer's parser nor
/// ppkg's accepts a bracketed expression. The plugin shim used to hand the
/// bracketed form straight back over the bridge to be re-parsed, and every
/// `Intervals::compactConstraint` on a bounded constraint threw.
///
/// `compactConstraint` returns at most two levels — a disjunction of leaves and
/// conjunctions of leaves — which is exactly `parse`'s grammar, so dropping the
/// brackets is lossless for its output.
pub fn renderExpression(a: std.mem.Allocator, node: Node) IntervalError![]const u8 {
    switch (node) {
        .match_all => return "*",
        // `parse` has no spelling for the empty set; this is the shortest one
        // it reduces to it, and the bridge answers `kind: "none"` anyway.
        .match_none => return ">1,<1",
        .leaf => |l| return renderLeaf(a, l),
        .multi => |m| {
            const parts = try a.alloc([]const u8, m.children.len);
            for (m.children, 0..) |child, i| parts[i] = try renderExpression(a, child);
            const sep: []const u8 = if (m.conjunctive) " " else " || ";
            return std.mem.join(a, sep, parts);
        },
    }
}

pub fn render(a: std.mem.Allocator, node: Node) IntervalError![]const u8 {
    switch (node) {
        .match_all => return "*",
        .match_none => return "[]",
        .leaf => |l| return renderLeaf(a, l),
        .multi => |m| {
            const parts = try a.alloc([]const u8, m.children.len);
            for (m.children, 0..) |child, i| parts[i] = try render(a, child);
            const sep: []const u8 = if (m.conjunctive) " " else " || ";
            return std.fmt.allocPrint(a, "[{s}]", .{try std.mem.join(a, sep, parts)});
        },
    }
}

fn renderLeaf(a: std.mem.Allocator, l: Leaf) IntervalError![]const u8 {
    const op: []const u8 = switch (l.op) {
        .eq => "==",
        .ne => "!=",
        .lt => "<",
        .lte => "<=",
        .gt => ">",
        .gte => ">=",
    };
    if (l.infinity) return std.fmt.allocPrint(a, "{s} 9223372036854775807.0.0.0", .{op});
    if (l.version.isBranch()) return std.fmt.allocPrint(a, "{s} dev-{s}", .{ op, l.version.branch });
    const v = l.version;
    const word: []const u8 = switch (v.stability) {
        .stable => "",
        .dev => "-dev",
        .alpha => "-alpha",
        .beta => "-beta",
        .rc => "-RC",
        .patch => "-patch",
    };
    const num: []const u8 = if (v.stability_num != 0)
        try std.fmt.allocPrint(a, "{d}", .{v.stability_num})
    else
        "";
    return std.fmt.allocPrint(a, "{s} {d}.{d}.{d}.{d}{s}{s}", .{ op, v.parts[0], v.parts[1], v.parts[2], v.parts[3], word, num });
}

/// `Intervals::get`: the numeric intervals and the branch set of `c`.
pub fn intervals(a: std.mem.Allocator, c: Constraint) IntervalError!Intervals {
    return generate(a, try toNode(a, c), false);
}

/// `Intervals::isSubsetOf($candidate, $constraint)`: every version `candidate`
/// accepts is accepted by `constraint`.
pub fn isSubsetOf(a: std.mem.Allocator, candidate: Constraint, constraint: Constraint) IntervalError!bool {
    const cand = try toNode(a, candidate);
    const want = try toNode(a, constraint);
    if (isMatchAll(want)) return true;
    if (isMatchNone(cand) or isMatchNone(want)) return false;

    const pair = [_]Node{ cand, want };
    const inter = try generate(a, .{ .multi = .{ .conjunctive = true, .children = &pair } }, false);
    const cur = try generate(a, cand, false);

    if (inter.numeric.len != cur.numeric.len) return false;
    for (inter.numeric, 0..) |iv, idx| {
        if (idx >= cur.numeric.len) return false;
        if (!sameBound(cur.numeric[idx].start, iv.start)) return false;
        if (!sameBound(cur.numeric[idx].end, iv.end)) return false;
    }

    if (inter.branches.exclude != cur.branches.exclude) return false;
    if (inter.branches.names.len != cur.branches.names.len) return false;
    for (inter.branches.names) |n| {
        var found = false;
        for (cur.branches.names) |c| {
            if (c.key == n.key) {
                found = true;
                if (!std.mem.eql(u8, c.name, n.name)) return false;
                break;
            }
        }
        if (!found) return false;
    }
    return true;
}

/// `Intervals::haveIntersections($a, $b)`: some version (or branch) is accepted by both.
pub fn haveIntersections(a: std.mem.Allocator, x: Constraint, y: Constraint) IntervalError!bool {
    const na = try toNode(a, x);
    const nb = try toNode(a, y);
    if (isMatchAll(na) or isMatchAll(nb)) return true;
    if (isMatchNone(na) or isMatchNone(nb)) return false;

    const pair = [_]Node{ na, nb };
    const inter = try generate(a, .{ .multi = .{ .conjunctive = true, .children = &pair } }, true);
    return inter.numeric.len > 0 or inter.branches.exclude or inter.branches.names.len > 0;
}

/// `Intervals::compactConstraint`: the simplified equivalent of `c`. A
/// `Constraint` input is returned unchanged, as Composer does.
pub fn compactConstraint(a: std.mem.Allocator, c: Constraint) IntervalError!Node {
    return compactConstraintNode(a, try toNode(a, c));
}

/// The conjunction or disjunction of several constraints, in ppkg's own
/// disjunction-of-conjunctions form.
///
/// A disjunction concatenates the groups. A conjunction is the cross product of
/// them — `(a|b) AND (c|d)` is `ac | ad | bc | bd` — which is what makes this a
/// function rather than a slice append.
///
/// Exists so the shim's `MultiConstraint` can be built from the HANDLES of its
/// children rather than from their rendered text: a child that is itself a
/// MultiConstraint renders bracketed, and handing that back to be parsed is the
/// bug this replaces.
pub fn combineConstraints(
    a: std.mem.Allocator,
    parts: []const Constraint,
    conjunctive: bool,
) !Constraint {
    if (parts.len == 0) return .{ .groups = &.{} };
    if (parts.len == 1) return parts[0];

    if (!conjunctive) {
        var groups: std.ArrayList([]const Term) = .empty;
        for (parts) |p| {
            // An empty group list is `*`, which absorbs a disjunction.
            if (p.groups.len == 0) return .{ .groups = &.{} };
            try groups.appendSlice(a, p.groups);
        }
        return .{ .groups = try groups.toOwnedSlice(a) };
    }

    var acc: []const []const Term = parts[0].groups;
    for (parts[1..]) |p| {
        if (p.groups.len == 0) continue;
        if (acc.len == 0) {
            acc = p.groups;
            continue;
        }
        var next: std.ArrayList([]const Term) = .empty;
        for (acc) |left| {
            for (p.groups) |right| {
                var terms: std.ArrayList(Term) = .empty;
                try terms.appendSlice(a, left);
                try terms.appendSlice(a, right);
                try next.append(a, try terms.toOwnedSlice(a));
            }
        }
        acc = try next.toOwnedSlice(a);
    }
    return .{ .groups = acc };
}

// ── tests ─────────────────────────────────────────────────────────────────────

const testing = std.testing;

fn accepts(a: std.mem.Allocator, constraint: []const u8, version: []const u8) !bool {
    const c = try parse(a, constraint);
    return c.accepts(version);
}

test "caret allows the series and stops at the next breaking component" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expect(try accepts(a, "^1.2.3", "1.2.3"));
    try testing.expect(try accepts(a, "^1.2.3", "1.9.9"));
    try testing.expect(!try accepts(a, "^1.2.3", "1.2.2"));
    try testing.expect(!try accepts(a, "^1.2.3", "2.0.0"));

    // Below 1.0 the minor is the breaking component.
    try testing.expect(try accepts(a, "^0.2.3", "0.2.9"));
    try testing.expect(!try accepts(a, "^0.2.3", "0.3.0"));
    // And below 0.1 it is the patch.
    try testing.expect(try accepts(a, "^0.0.3", "0.0.3"));
    try testing.expect(!try accepts(a, "^0.0.3", "0.0.4"));
}

test "tilde bumps one component left of the last one written" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The case everyone remembers.
    try testing.expect(try accepts(a, "~1.2.3", "1.2.9"));
    try testing.expect(!try accepts(a, "~1.2.3", "1.3.0"));

    // The case almost everyone gets wrong: ~1.2 is >=1.2 <2.0, NOT <1.3.
    try testing.expect(try accepts(a, "~1.2", "1.9.0"));
    try testing.expect(!try accepts(a, "~1.2", "2.0.0"));
}

test "alternation accepts a version matching any branch of it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // A real constraint out of the kernel's lock.
    const c = "^9.6.35 || ^10.5.64 || ^11.5.56 || ^12.5.31 || ^13.0.6";
    try testing.expect(try accepts(a, c, "13.2.6"));
    try testing.expect(try accepts(a, c, "10.5.64"));
    try testing.expect(!try accepts(a, c, "9.6.34"));
    try testing.expect(!try accepts(a, c, "14.0.0"));

    // The legacy single-pipe spelling means the same thing.
    try testing.expect(try accepts(a, "^1.1|^2|^3", "2.5.0"));
}

test "comparators and conjunctions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expect(try accepts(a, ">=1.0 <2.0", "1.5.0"));
    try testing.expect(!try accepts(a, ">=1.0 <2.0", "2.0.0"));
    try testing.expect(try accepts(a, ">=1.0,<2.0", "1.5.0"));
    try testing.expect(try accepts(a, "!=1.5.0", "1.6.0"));
    try testing.expect(!try accepts(a, "!=1.5.0", "1.5.0"));
}

test "wildcards and partial versions denote a series" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expect(try accepts(a, "1.2.*", "1.2.7"));
    try testing.expect(!try accepts(a, "1.2.*", "1.3.0"));
    try testing.expect(try accepts(a, "1.*", "1.9.9"));
    try testing.expect(!try accepts(a, "1.*", "2.0.0"));
    try testing.expect(try accepts(a, "*", "42.0.0"));

    // A BARE partial version is not a wildcard: it is an exact pin on the
    // normalised four-component form, so 1.2 means 1.2.0.0 and nothing else.
    try testing.expect(!try accepts(a, "1.2", "1.2.5"));
    try testing.expect(try accepts(a, "1.2", "1.2.0"));
}

test "stability ordering follows version_compare" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const dev = parseVersion("1.0.0-dev").?;
    const alpha = parseVersion("1.0.0-alpha1").?;
    const beta = parseVersion("1.0.0-beta2").?;
    const rc = parseVersion("1.0.0-RC1").?;
    const stable = parseVersion("1.0.0").?;

    try testing.expectEqual(std.math.Order.lt, dev.order(alpha));
    try testing.expectEqual(std.math.Order.lt, alpha.order(beta));
    try testing.expectEqual(std.math.Order.lt, beta.order(rc));
    try testing.expectEqual(std.math.Order.lt, rc.order(stable));

    // A pre-release DOES satisfy a caret on the release it precedes, because
    // every caret bound carries an implicit `-dev`. Verified against
    // Composer\Semver\Semver::satisfies, which answers true here too.
    //
    // What keeps a beta out of a normal install is therefore NOT the constraint
    // — it is `minimum-stability`, applied when the candidate pool is built.
    // Conflating the two produces a resolver that rejects pre-releases even when
    // a project has explicitly asked for them.
    try testing.expect(try accepts(a, "^1.0.0", "1.0.0-beta1"));
    try testing.expect(try accepts(a, "^1.0.0", "1.0.1"));
}

test "an x-dev constraint is a branch alias, not a range" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Verified against Composer\Semver\Semver::satisfies, which answers false
    // for the tagged release and true only for the alias itself.
    try testing.expect(!try accepts(a, "13.2.x-dev", "13.2.6"));
    try testing.expect(try accepts(a, "13.2.x-dev", "13.2.x-dev"));
    try testing.expect(!try accepts(a, "2.0.x-dev", "2.0"));
    try testing.expect(!try accepts(a, "2.0.x-dev", "dev-master"));

    // The plain wildcard, with nothing after it, is still a range.
    try testing.expect(try accepts(a, "13.2.*", "13.2.6"));
}

test "a branch alias pads to the maximum, so it satisfies its own series" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const v = parseVersion("13.2.x-dev").?;
    try testing.expectEqual(@as(u32, 13), v.parts[0]);
    try testing.expectEqual(@as(u32, 2), v.parts[1]);
    try testing.expectEqual(branch_alias_pad, v.parts[2]);
    try testing.expectEqual(Stability.dev, v.stability);

    // The behaviour that matters: phpunit's 13.2.x-dev satisfies ^13.2.6.
    try testing.expect(try accepts(a, "^13.2.6", "13.2.x-dev"));
    try testing.expect(!try accepts(a, "^14.0", "13.2.x-dev"));
}

test "a branch satisfies only an exact match on itself" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expect(try accepts(a, "dev-master", "dev-master"));
    try testing.expect(!try accepts(a, "dev-master", "dev-main"));
    // The dangerous one: a branch must not silently satisfy a numeric range.
    try testing.expect(!try accepts(a, "^1.0", "dev-master"));
    try testing.expect(!try accepts(a, ">=1.0", "dev-master"));
}

test "a stability flag does not widen the version half" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expect(try accepts(a, "^2.0@dev", "2.1.0"));
    try testing.expect(!try accepts(a, "^2.0@dev", "3.0.0"));
    try testing.expect(try accepts(a, "@dev", "1.0.0"));
}

test "hyphen ranges are inclusive to the precision written" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expect(try accepts(a, "1.0 - 2.0", "1.5.0"));
    // `- 2.0` covers the whole 2.0 series.
    try testing.expect(try accepts(a, "1.0 - 2.0", "2.0.9"));
    try testing.expect(!try accepts(a, "1.0 - 2.0", "2.1.0"));
}

test "minimum-stability names map to the ordering, unknown text stays strict" {
    try testing.expectEqual(Stability.dev, stabilityFromName("dev"));
    try testing.expectEqual(Stability.beta, stabilityFromName("BETA"));
    try testing.expectEqual(Stability.rc, stabilityFromName("RC"));
    try testing.expectEqual(Stability.stable, stabilityFromName("stable"));
    // A typo must not widen the pool.
    try testing.expectEqual(Stability.stable, stabilityFromName("devv"));
}

test "an empty constraint constrains nothing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect(try accepts(a, "", "1.0.0"));
}

test "agrees with composer's own Semver on every constraint in the kernel's tree" {
    // A differential test, not a hand-written one. The corpus is
    //   testdata/semver_corpus.json — [version, constraint, composer's answer]
    // built from every (require, locked version) pair in the kernel's
    // composer.lock, then crossed with a spread of versions for negative
    // coverage, and evaluated by `Composer\Semver\Semver::satisfies` itself.
    //
    // The last 165 rows cover constraints written with a SPACE between the
    // operator and the version (`>= 8.1`, `^ 8.1`, `>= 1.0 < 2.0`). Composer
    // accepts every one of them; this parser used to reject them outright, and
    // a constraint that will not parse is not a rounding error — it is a
    // requirement the resolver cannot evaluate at all.
    //
    // Regenerate with the two commands in docs/hkm-cli-usage.md; the point is
    // that agreement is MEASURED against the implementation being replaced,
    // rather than asserted from a reading of the rules.
    const corpus = @embedFile("testdata/semver_corpus.json");

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, corpus, .{});
    try testing.expect(parsed == .array);

    var checked: usize = 0;
    var disagreements: usize = 0;

    for (parsed.array.items) |row| {
        if (row != .array or row.array.items.len != 3) continue;
        const version = row.array.items[0].string;
        const text = row.array.items[1].string;
        const want = row.array.items[2].bool;

        const c = parse(a, text) catch {
            std.debug.print("could not parse constraint '{s}'\n", .{text});
            disagreements += 1;
            continue;
        };
        const got = c.accepts(version);
        checked += 1;

        if (got != want) {
            disagreements += 1;
            if (disagreements <= 10) {
                std.debug.print(
                    "disagree: version '{s}' vs constraint '{s}' — composer says {}, we say {}\n",
                    .{ version, text, want, got },
                );
            }
        }
    }

    try testing.expect(checked > 6000);
    try testing.expectEqual(@as(usize, 0), disagreements);
}

/// Every constraint on which ppkg and Composer's `Semver::satisfies` disagree,
/// each with the reason. A row is a declared divergence only if its constraint is
/// listed here, and an entry is only kept while it still diverges (see the test).
const declared_satisfies = [_]struct { []const u8, []const u8 }{
    .{ "", "LENIENT-SPLIT: Composer refuses an empty constraint; ppkg reads it as `*`, pinned by a unit test" },
    .{ " ", "LENIENT-SPLIT: Composer refuses an empty constraint; ppkg reads it as `*`, pinned by a unit test" },
    .{ "  ", "LENIENT-SPLIT: a whitespace-only constraint; Composer refuses it, ppkg reads it as `*`" },
    .{ "  @devRC", "LENIENT-FLAG: a malformed @stability flag or alias; Composer refuses it" },
    .{ " *  3||", "LENIENT-SPLIT: a malformed OR or separator; Composer refuses it, ppkg drops the empty part" },
    .{ " ,", "LENIENT-SPLIT: a malformed OR or separator; Composer refuses it, ppkg drops the empty part" },
    .{ " 0-dev||", "LENIENT-SPLIT: a malformed OR or separator; Composer refuses it, ppkg drops the empty part" },
    .{ " 10 as 2beta|", "LENIENT-SPLIT: a malformed OR or separator; Composer refuses it, ppkg drops the empty part" },
    .{ " 10@dev2", "LENIENT-FLAG: a malformed @stability flag or alias; Composer refuses it" },
    .{ " 1@dev0", "LENIENT-FLAG: a malformed @stability flag or alias; Composer refuses it" },
    .{ " 3. as beta|", "LENIENT-SPLIT: a malformed OR or separator; Composer refuses it, ppkg drops the empty part" },
    .{ " @devbeta...", "LENIENT-FLAG: a malformed @stability flag or alias; Composer refuses it" },
    .{ " @devx0", "LENIENT-FLAG: a malformed @stability flag or alias; Composer refuses it" },
    .{ " @devx@dev-x", "LENIENT-FLAG: a malformed @stability flag or alias; Composer refuses it" },
    .{ " |", "LENIENT-SPLIT: a malformed OR or separator; Composer refuses it, ppkg drops the empty part" },
    .{ " |10beta.0", "LENIENT-SPLIT: a malformed OR or separator; Composer refuses it, ppkg drops the empty part" },
    .{ " ||", "LENIENT-SPLIT: a malformed OR or separator; Composer refuses it, ppkg drops the empty part" },
    .{ "*  as @dev@dev ", "LENIENT-FLAG: a malformed @stability flag or alias; Composer refuses it" },
    .{ "* as RC as @dev1", "LENIENT-FLAG: a malformed @stability flag or alias; Composer refuses it" },
    .{ "*|", "LENIENT-SPLIT: a malformed OR or separator; Composer refuses it, ppkg drops the empty part" },
    .{ "*||", "LENIENT-SPLIT: a malformed OR or separator; Composer refuses it, ppkg drops the empty part" },
    .{ ",", "LENIENT-SPLIT: a malformed OR or separator; Composer refuses it, ppkg drops the empty part" },
    .{ ", ", "LENIENT-SPLIT: a malformed OR or separator; Composer refuses it, ppkg drops the empty part" },
    .{ "1.*.3", "LENIENT-WILDCARD: Composer's caret and x-range take no such wildcard" },
    .{ "1.0 , , 2.0", "LENIENT-SPLIT: a malformed OR or separator; Composer refuses it, ppkg drops the empty part" },
    .{ "1.0 ||", "LENIENT-SPLIT: a malformed OR or separator; Composer refuses it, ppkg drops the empty part" },
    .{ "1.0- 2.0", "LENIENT-OPERAND: a hyphen range with a space on one side only; Composer refuses it" },
    .{ "1.0.0@", "LENIENT-FLAG: a malformed @stability flag or alias; Composer refuses it" },
    .{ "1.0@foo", "LENIENT-FLAG: a malformed @stability flag or alias; Composer refuses it" },
    .{ "3@dev2", "LENIENT-FLAG: a malformed @stability flag or alias; Composer refuses it" },
    .{ "==02|", "LENIENT-SPLIT: a malformed OR or separator; Composer refuses it, ppkg drops the empty part" },
    .{ "==10.|", "LENIENT-SPLIT: a malformed OR or separator; Composer refuses it, ppkg drops the empty part" },
    .{ ">3.|", "LENIENT-SPLIT: a malformed OR or separator; Composer refuses it, ppkg drops the empty part" },
    .{ "^ 1.2", "LENIENT-OPERATOR: Composer's caret and tilde take no space after the operator" },
    .{ "^1.2.*", "LENIENT-WILDCARD: Composer's caret and x-range take no such wildcard" },
    .{ "^1.x", "LENIENT-WILDCARD: Composer's caret and x-range take no such wildcard" },
    .{ "^10-dev3", "LENIENT-FLAG: a caret over a dev suffix and a number; Composer refuses it" },
    .{ "^3--", "LENIENT-FLAG: a caret over a dangling separator; Composer refuses it" },
    .{ "any", "LENIENT-ANY: `any` is not Composer syntax (`*` and `x` are); ppkg accepts it" },
    .{ "|", "LENIENT-SPLIT: a malformed OR or separator; Composer refuses it, ppkg drops the empty part" },
    .{ "| 10", "LENIENT-SPLIT: a malformed OR or separator; Composer refuses it, ppkg drops the empty part" },
    .{ "|20", "LENIENT-SPLIT: a malformed OR or separator; Composer refuses it, ppkg drops the empty part" },
    .{ "||", "LENIENT-SPLIT: a malformed OR or separator; Composer refuses it, ppkg drops the empty part" },
    .{ "|| 1.0", "LENIENT-SPLIT: a malformed OR or separator; Composer refuses it, ppkg drops the empty part" },
    .{ "~ 1.2", "LENIENT-OPERATOR: Composer's caret and tilde take no space after the operator" },
    .{ " -dev", "REFUSED-EMPTY-BRANCH: as `-dev`, with a leading space; Composer reads it as `dev-`" },
    .{ "*@dev", "REFUSED-FLAG-ON-WILDCARD: Composer accepts a stability flag on `*`; ppkg refuses it" },
    .{ "*||dev-master - ||1", "REFUSED-OPERAND: a hyphen range whose operand is a branch, then an empty OR; ppkg refuses it" },
    .{ "-dev", "REFUSED-EMPTY-BRANCH: Composer reads `-dev` as the branch `dev-`, which no version matches; this struct has no empty branch" },
    .{ "1.0 - 2.0,3.0", "REFUSED-OPERAND: a hyphen range followed by a comma-separated term; ppkg refuses it" },
    .{ "==-dev", "REFUSED-EMPTY-BRANCH: Composer reads `-dev` as the branch `dev-`, which no version matches; this struct has no empty branch" },
    .{ "==-dev as #2@dev", "REFUSED-EMPTY-BRANCH: as `==-dev`, with an alias and a `#` reference" },
    .{ ">-dev", "REFUSED-EMPTY-BRANCH: Composer reads `-dev` as the branch `dev-`, which no version matches; this struct has no empty branch" },
    .{ ">=-dev", "REFUSED-EMPTY-BRANCH: Composer reads `-dev` as the branch `dev-`, which no version matches; this struct has no empty branch" },
    .{ "^21RC", "REFUSED-STABILITY-IN-CARET: Composer's caret takes a stability word inside the version; ppkg refuses it" },
    .{ "^2beta1310", "REFUSED-STABILITY-IN-CARET: Composer's caret takes a stability word inside the version; ppkg refuses it" },
};

test "constraint parsing agrees with composer's Semver::satisfies on the owed corpus" {
    // Differential, against Composer's own Semver::satisfies, from
    // testdata/version_parse.json (written by tools/parity/version_parse.php).
    // A row that disagrees is acceptable only if its constraint is in
    // `declared_satisfies`, with the reason written beside it. Every declared
    // entry must still produce a disagreement, so an entry cannot outlive the
    // divergence it describes.
    const corpus = @embedFile("testdata/version_parse.json");

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const root = try std.json.parseFromSliceLeaky(std.json.Value, a, corpus, .{});
    const rows = root.object.get("satisfies").?.array.items;

    var agree: usize = 0;
    var declared_rows: usize = 0;
    var undeclared: usize = 0;
    var used: [declared_satisfies.len]bool = undefined;
    for (&used) |*u| u.* = false;

    for (rows) |row| {
        const version = row.object.get("version").?.string;
        const text = row.object.get("constraint").?.string;
        const want = row.object.get("ok");

        // Each entry of `declared_satisfies` names one constraint string. Find it.
        const declared_index: ?usize = blk: {
            for (declared_satisfies, 0..) |entry, i| {
                if (std.mem.eql(u8, entry[0], text)) break :blk i;
            }
            break :blk null;
        };

        const c_result = parse(a, text);
        const disagrees = if (want == null) blk: {
            // Composer refused it; a disagreement is ppkg accepting it.
            if (c_result) |_| break :blk true else |_| break :blk false;
        } else blk: {
            const c = c_result catch break :blk true;
            break :blk c.accepts(version) != want.?.bool;
        };

        if (!disagrees) {
            agree += 1;
            continue;
        }
        if (declared_index) |i| {
            used[i] = true;
            declared_rows += 1;
        } else {
            undeclared += 1;
            if (undeclared <= 12) std.debug.print("UNDECLARED: '{s}' vs '{s}'\n", .{ text, version });
        }
    }

    var stale: usize = 0;
    for (used, 0..) |u, i| {
        if (!u) {
            stale += 1;
            std.debug.print("STALE declaration (no longer diverges): '{s}'\n", .{declared_satisfies[i][0]});
        }
    }

    std.debug.print(
        "satisfies: rows={d} agree={d} declared-divergent-rows={d} declared-constraints={d} undeclared={d}\n",
        .{ rows.len, agree, declared_rows, declared_satisfies.len, undeclared },
    );
    try testing.expectEqual(@as(usize, 0), undeclared);
    try testing.expectEqual(@as(usize, 0), stale);
}

// ── matches, bounds and handles ───────────────────────────────────────────────
//
// `ConstraintInterface::matches($provider)` is NOT the same question as
// `haveIntersections`: Composer's own corpus (test/parity/intervals) has `matches`
// and `haveIntersections` disagreeing on pairs. These functions port
// `Constraint::matchSpecific`, `Constraint::versionCompare` and
// `MultiConstraint::matches` as written, and `extractBounds` for the bounds.

fn noEqualOp(op: Op) []const u8 {
    return switch (op) {
        .eq => "",
        .ne => "!",
        .lt, .lte => "<",
        .gt, .gte => ">",
    };
}

/// `Constraint::versionCompare($a, $b, $op)` with compareBranches off.
fn versionCompare(a: Version, b: Version, op: Op) bool {
    const ab = a.isBranch();
    const bb = b.isBranch();
    if (op == .ne and (ab or bb)) return !sameVersion(a, b);
    if (ab and bb) return op == .eq and sameVersion(a, b);
    if (ab or bb) return false;
    const o = a.order(b);
    return switch (op) {
        .eq => o == .eq,
        .ne => o != .eq,
        .lt => o == .lt,
        .lte => o != .gt,
        .gt => o == .gt,
        .gte => o != .lt,
    };
}

/// PHP `version_compare($a, $b) === 0` on two version strings.
fn phpVersionEqual(a: Version, b: Version) bool {
    if (a.isBranch() or b.isBranch()) return sameVersion(a, b);
    return a.order(b) == .eq;
}

/// `Constraint::matchSpecific($provider)` for two leaves, compareBranches off.
fn matchSpecific(t: Leaf, p: Leaf) bool {
    const t_eq = t.op == .eq;
    const t_ne = t.op == .ne;
    const p_eq = p.op == .eq;
    const p_ne = p.op == .ne;
    const t_branch = t.version.isBranch();
    const p_branch = p.version.isBranch();

    if (t_ne or p_ne) {
        if (t_ne and !p_ne and !p_eq and p_branch) return false;
        if (p_ne and !t_ne and !t_eq and t_branch) return false;
        if (!t_eq and !p_eq) return true;
        return versionCompare(p.version, t.version, .ne);
    }
    if (t.op != .eq and std.mem.eql(u8, noEqualOp(t.op), noEqualOp(p.op))) {
        return !(t_branch or p_branch);
    }
    const v1 = if (t_eq) t.version else p.version;
    const v2 = if (t_eq) p.version else t.version;
    const op = if (t_eq) p.op else t.op;
    if (!versionCompare(v1, v2, op)) return false;
    // `!(provider's op has no '=' && this op has '=' && version_compare(p, t, '==') )`.
    const p_no_eq = p.op == .lt or p.op == .gt;
    const t_has_eq = t.op == .eq or t.op == .lte or t.op == .gte;
    return !(p_no_eq and t_has_eq and phpVersionEqual(p.version, t.version));
}

/// `ConstraintInterface::matches($provider)` over two trees, dispatched as Composer does.
pub fn matchesNode(self: Node, provider: Node) bool {
    switch (self) {
        .match_all => return true,
        .match_none => return false,
        .leaf => |l| switch (provider) {
            .leaf => |p| return matchSpecific(l, p),
            .multi => return matchesNode(provider, self),
            .match_all => return true,
            .match_none => return false,
        },
        .multi => |m| {
            if (!m.conjunctive) {
                for (m.children) |child| {
                    if (matchesNode(provider, child)) return true;
                }
                return false;
            }
            const provider_disjunctive = switch (provider) {
                .multi => |pm| !pm.conjunctive,
                else => false,
            };
            if (provider_disjunctive) return matchesNode(provider, self);
            for (m.children) |child| {
                if (!matchesNode(provider, child)) return false;
            }
            return true;
        },
    }
}

/// `Constraint::matches($provider)` on two parsed constraints. This is
/// Composer's `matches`, which is not `haveIntersections`.
pub fn constraintMatches(a: std.mem.Allocator, self: Constraint, provider: Constraint) IntervalError!bool {
    return matchesNode(try toNode(a, self), try toNode(a, provider));
}

/// A `Bound`: a version and whether the bound includes it.
pub const Bound = struct {
    version: Version,
    inclusive: bool,
    /// Composer's `PHP_INT_MAX.0.0.0`, the positive infinity bound.
    infinity: bool = false,
};

/// `Bound::zero()`: version `0.0.0.0-dev`, inclusive.
pub const bound_zero: Bound = .{ .version = .{ .stability = .dev }, .inclusive = true };
/// `Bound::positiveInfinity()`: `PHP_INT_MAX.0.0.0`, exclusive.
pub const bound_positive_infinity: Bound = .{ .version = .{}, .inclusive = false, .infinity = true };

fn boundVersionOrder(a: Bound, b: Bound) std.math.Order {
    return boundOrder(.{ .op = .eq, .version = a.version, .infinity = a.infinity }, .{ .op = .eq, .version = b.version, .infinity = b.infinity });
}

/// `Bound::compareTo($other, $op)`, with `$op` `>` when `greater` and `<` otherwise.
fn boundCompareTo(self: Bound, other: Bound, greater: bool) bool {
    const same_version = if (self.infinity or other.infinity)
        self.infinity == other.infinity
    else
        sameVersion(self.version, other.version);
    // `$this == $other` on two Bound objects.
    if (same_version and self.inclusive == other.inclusive) return false;
    const c = boundVersionOrder(self, other);
    if (c != .eq) return (if (greater) std.math.Order.gt else std.math.Order.lt) == c;
    return if (greater) other.inclusive else !other.inclusive;
}

/// `Constraint::extractBounds` for one leaf.
fn leafBounds(l: Leaf) [2]Bound {
    if (l.version.isBranch()) return .{ bound_zero, bound_positive_infinity };
    const v = l.version;
    return switch (l.op) {
        .eq => .{ .{ .version = v, .inclusive = true }, .{ .version = v, .inclusive = true } },
        .lt => .{ bound_zero, .{ .version = v, .inclusive = false } },
        .lte => .{ bound_zero, .{ .version = v, .inclusive = true } },
        .gt => .{ .{ .version = v, .inclusive = false }, bound_positive_infinity },
        .gte => .{ .{ .version = v, .inclusive = true }, bound_positive_infinity },
        .ne => .{ bound_zero, bound_positive_infinity },
    };
}

/// `getLowerBound()` and `getUpperBound()` of a tree, as `MultiConstraint::extractBounds` combines them.
pub fn boundsOf(node: Node) [2]Bound {
    switch (node) {
        .match_all => return .{ bound_zero, bound_positive_infinity },
        .match_none => {
            const z: Bound = .{ .version = .{ .stability = .dev }, .inclusive = false };
            return .{ z, z };
        },
        .leaf => |l| return leafBounds(l),
        .multi => |m| {
            var lo: ?Bound = null;
            var hi: ?Bound = null;
            for (m.children) |child| {
                const cb = boundsOf(child);
                if (lo == null or hi == null) {
                    lo = cb[0];
                    hi = cb[1];
                    continue;
                }
                if (boundCompareTo(cb[0], lo.?, m.conjunctive)) lo = cb[0];
                const c = boundVersionOrder(cb[1], hi.?);
                if (c == .eq) {
                    if (cb[1].inclusive == !m.conjunctive) hi = cb[1];
                } else if (c == (if (m.conjunctive) std.math.Order.lt else std.math.Order.gt)) {
                    hi = cb[1];
                }
            }
            return .{ lo.?, hi.? };
        },
    }
}

/// `[getLowerBound(), getUpperBound()]` of a parsed constraint.
pub fn bounds(a: std.mem.Allocator, c: Constraint) IntervalError![2]Bound {
    return boundsOf(try toNode(a, c));
}

/// A version as Composer writes it in a bound: `1.0.0.0-dev`, `dev-x`, or the infinity sentinel.
pub fn boundText(a: std.mem.Allocator, b: Bound) IntervalError![]const u8 {
    if (b.infinity) return "9223372036854775807.0.0.0";
    const v = b.version;
    if (v.isBranch()) return std.fmt.allocPrint(a, "dev-{s}", .{v.branch});
    const word: []const u8 = switch (v.stability) {
        .stable => "",
        .dev => "-dev",
        .alpha => "-alpha",
        .beta => "-beta",
        .rc => "-RC",
        .patch => "-patch",
    };
    const num: []const u8 = if (v.stability_num != 0) try std.fmt.allocPrint(a, "{d}", .{v.stability_num}) else "";
    return std.fmt.allocPrint(a, "{d}.{d}.{d}.{d}{s}{s}", .{ v.parts[0], v.parts[1], v.parts[2], v.parts[3], word, num });
}

/// Parsed constraints addressed by integer handle, for a bridge that keeps one PHP
/// object per constraint and asks several questions about it.
///
/// Lifetime: a handle is valid from `add` until `release` or `deinit`. Handles are
/// numbered from 1, never reused, and never 0, so a released or invented handle is
/// `error.UnknownHandle` rather than a silent reach into another constraint.
/// `release` invalidates the handle; the memory is one arena freed only by `deinit`.
/// Not thread-safe: one table per worker.
pub const Handles = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    slots: std.ArrayList(?Constraint) = .empty,

    pub fn init(gpa: std.mem.Allocator) Handles {
        return .{ .gpa = gpa, .arena = std.heap.ArenaAllocator.init(gpa) };
    }

    pub fn deinit(self: *Handles) void {
        self.slots.deinit(self.gpa);
        self.arena.deinit();
    }

    /// Parses `text` once and returns its handle.
    pub fn add(self: *Handles, text: []const u8) !u32 {
        const a = self.arena.allocator();
        // Terms keep slices of their input (branch names), so the text is copied into the arena first.
        const owned = try a.dupe(u8, text);
        const c = try parse(a, owned);
        try self.slots.append(self.gpa, c);
        return @intCast(self.slots.items.len);
    }

    /// Register a constraint ppkg built itself.
    ///
    /// The caller's memory is kept, not copied: every caller allocates from the
    /// same run arena as the table, and a deep copy of a `Constraint` would have
    /// to copy the branch-name slices inside each `Term`. Callers outside that
    /// arena must not use this.
    pub fn addConstraint(self: *Handles, c: Constraint) !u32 {
        try self.slots.append(self.gpa, c);
        return @intCast(self.slots.items.len);
    }

    pub fn get(self: *Handles, h: u32) error{UnknownHandle}!Constraint {
        if (h == 0 or h > self.slots.items.len) return error.UnknownHandle;
        return self.slots.items[h - 1] orelse error.UnknownHandle;
    }

    pub fn release(self: *Handles, h: u32) error{UnknownHandle}!void {
        if (h == 0 or h > self.slots.items.len) return error.UnknownHandle;
        if (self.slots.items[h - 1] == null) return error.UnknownHandle;
        self.slots.items[h - 1] = null;
    }
};

// ── interval algebra: tests ───────────────────────────────────────────────────

test "a branch is its own set and never sits on the numeric line" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const iv = try intervals(a, try parse(a, "dev-master"));
    try testing.expectEqual(@as(usize, 0), iv.numeric.len);
    try testing.expect(!iv.branches.exclude);
    try testing.expectEqual(@as(usize, 1), iv.branches.names.len);
    try testing.expectEqualStrings("dev-master", iv.branches.names[0].name);

    // `!=dev-master`: every numeric version, and every branch but this one.
    const ne = try intervals(a, try parse(a, "!=dev-master"));
    try testing.expectEqual(@as(usize, 1), ne.numeric.len);
    try testing.expect(ne.branches.exclude);
}

test "isSubsetOf and haveIntersections on a caret and its alternation" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const one = try parse(a, "^1.0");
    const either = try parse(a, "^1.0 || ^2.0");
    try testing.expect(try isSubsetOf(a, one, either));
    try testing.expect(!try isSubsetOf(a, either, one));
    try testing.expect(try haveIntersections(a, one, either));
}

test "compactConstraint reduces an exclusion and keeps MatchAll" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const bang = try compactConstraint(a, try parse(a, "!=1.5.0"));
    try testing.expectEqualStrings("!= 1.5.0.0", try render(a, bang));

    const star = try compactConstraint(a, try parse(a, "*"));
    try testing.expectEqualStrings("*", try render(a, star));

    // Two adjacent ranges fuse, as MultiConstraint::create fuses them in parseConstraints.
    const fused = try compactConstraint(a, try parse(a, ">=1.0 <2.0 || >=2.0 <3.0"));
    try testing.expectEqualStrings("[>= 1.0.0.0-dev < 3.0.0.0-dev]", try render(a, fused));
}

/// The `get` row in the corpus, rendered the way gen.php renders it:
/// `numeric|exclude|key=name,...`, each interval as `[start, end]`.
fn getRepr(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    const iv = try intervals(a, try parse(a, text));
    var out: []const u8 = "";
    for (iv.numeric, 0..) |x, i| {
        const s = try render(a, .{ .leaf = x.start });
        const e = try render(a, .{ .leaf = x.end });
        out = try std.fmt.allocPrint(a, "{s}{s}[{s}, {s}]", .{ out, if (i > 0) " " else "", s, e });
    }
    out = try std.fmt.allocPrint(a, "{s}|{any}|", .{ out, iv.branches.exclude });
    for (iv.branches.names, 0..) |n, i| {
        out = try std.fmt.allocPrint(a, "{s}{s}{d}={s}", .{ out, if (i > 0) "," else "", n.key, n.name });
    }
    return out;
}

/// The same format, rebuilt from the corpus row's recorded values.
fn getReprWant(a: std.mem.Allocator, row: []const std.json.Value) ![]const u8 {
    var out: []const u8 = "";
    for (row[1].array.items, 0..) |s, i| {
        out = try std.fmt.allocPrint(a, "{s}{s}{s}", .{ out, if (i > 0) " " else "", s.string });
    }
    out = try std.fmt.allocPrint(a, "{s}|{any}|", .{ out, row[2].bool });
    for (row[3].array.items, 0..) |pair, i| {
        out = try std.fmt.allocPrint(a, "{s}{s}{d}={s}", .{
            out,
            if (i > 0) "," else "",
            pair.array.items[0].integer,
            pair.array.items[1].string,
        });
    }
    return out;
}

test "interval algebra agrees with composer's Intervals on every row of intervals_corpus.json" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // Read at run time from the package root, where `zig build test` runs: the
    // corpus lives under test/, and @embedFile cannot reach outside src/.
    const corpus = try std.Io.Dir.cwd().readFileAlloc(io, "test/parity/intervals/intervals_corpus.json", a, .limited(16 * 1024 * 1024));
    const root = try std.json.parseFromSliceLeaky(std.json.Value, a, corpus, .{});
    const obj = root.object;

    var total: usize = 0;
    var checked: usize = 0;
    var disagree: usize = 0;
    var shown: usize = 0;

    for (obj.get("get").?.array.items) |row| {
        total += 1;
        const text = row.array.items[0].string;
        const got = getRepr(a, text) catch "ERROR";
        const want = try getReprWant(a, row.array.items);
        checked += 1;
        if (!std.mem.eql(u8, got, want)) {
            disagree += 1;
            if (shown < 10) {
                shown += 1;
                std.debug.print("get disagrees: '{s}'\n  zig: {s}\n  php: {s}\n", .{ text, got, want });
            }
        }
    }

    for (obj.get("compact").?.array.items) |row| {
        total += 1;
        const text = row.array.items[0].string;
        const want = row.array.items[1].string;
        const got = blk: {
            const node = compactConstraint(a, parse(a, text) catch break :blk "ERROR") catch |e| switch (e) {
                error.InvalidMultiConstraint => break :blk "THROWS InvalidArgumentException",
                error.OutOfMemory => return e,
            };
            break :blk try render(a, node);
        };
        checked += 1;
        if (!std.mem.eql(u8, got, want)) {
            disagree += 1;
            if (shown < 10) {
                shown += 1;
                std.debug.print("compact disagrees: '{s}'\n  zig: {s}\n  php: {s}\n", .{ text, got, want });
            }
        }
    }

    for (obj.get("subset").?.array.items) |row| {
        total += 1;
        const got = pairAnswer(a, row.array.items, .subset) catch "ERROR";
        const want: []const u8 = if (row.array.items[2].bool) "true" else "false";
        checked += 1;
        if (!std.mem.eql(u8, got, want)) {
            disagree += 1;
            if (shown < 10) {
                shown += 1;
                std.debug.print("isSubsetOf disagrees: '{s}' vs '{s}'\n  zig: {s}\n  php: {s}\n", .{
                    row.array.items[0].string, row.array.items[1].string, got, want,
                });
            }
        }
    }

    for (obj.get("intersects").?.array.items) |row| {
        total += 1;
        const got = pairAnswer(a, row.array.items, .intersects) catch "ERROR";
        const want: []const u8 = if (row.array.items[2].bool) "true" else "false";
        checked += 1;
        if (!std.mem.eql(u8, got, want)) {
            disagree += 1;
            if (shown < 10) {
                shown += 1;
                std.debug.print("haveIntersections disagrees: '{s}' vs '{s}'\n  zig: {s}\n  php: {s}\n", .{
                    row.array.items[0].string, row.array.items[1].string, got, want,
                });
            }
        }
    }

    std.debug.print("intervals corpus: rows={d} checked={d} disagree={d}\n", .{ total, checked, disagree });
    try testing.expect(total > 20000);
    try testing.expectEqual(total, checked);
    try testing.expectEqual(@as(usize, 0), disagree);
}

const PairKind = enum { subset, intersects };

/// Answers one subset or intersection row as "true" or "false"; "ERROR" when a side does not parse.
fn pairAnswer(a: std.mem.Allocator, items: []const std.json.Value, kind: PairKind) ![]const u8 {
    const x = parse(a, items[0].string) catch return "ERROR";
    const y = parse(a, items[1].string) catch return "ERROR";
    const answer = switch (kind) {
        .subset => try isSubsetOf(a, x, y),
        .intersects => try haveIntersections(a, x, y),
    };
    return if (answer) "true" else "false";
}

test "handles: add, get, release, and a released handle is refused" {
    var h = Handles.init(testing.allocator);
    defer h.deinit();

    const one = try h.add("^1.0");
    const other = try h.add("dev-master");
    try testing.expect(one != 0 and other != one);

    const c = try h.get(other);
    try testing.expect(c.groups.len == 1);
    try h.release(one);
    try testing.expectError(error.UnknownHandle, h.get(one));
    try testing.expectError(error.UnknownHandle, h.release(one));
    try testing.expectError(error.UnknownHandle, h.get(0));
    try testing.expectError(error.UnknownHandle, h.get(999));
}

test "matches and bounds agree with composer on every row of intervals_corpus.json" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const corpus = try std.Io.Dir.cwd().readFileAlloc(io, "test/parity/intervals/intervals_corpus.json", a, .limited(16 * 1024 * 1024));
    const root = try std.json.parseFromSliceLeaky(std.json.Value, a, corpus, .{});

    var checked: usize = 0;
    var disagree: usize = 0;
    var shown: usize = 0;

    for (root.object.get("matches").?.array.items) |row| {
        const items = row.array.items;
        const x = parse(a, items[0].string) catch null;
        const y = parse(a, items[1].string) catch null;
        const got: []const u8 = if (x != null and y != null)
            (if (try constraintMatches(a, x.?, y.?)) "true" else "false")
        else
            "ERROR";
        const want: []const u8 = if (items[2].bool) "true" else "false";
        checked += 1;
        if (!std.mem.eql(u8, got, want)) {
            disagree += 1;
            if (shown < 10) {
                shown += 1;
                std.debug.print("matches disagrees: '{s}' vs '{s}' zig={s} php={s}\n", .{ items[0].string, items[1].string, got, want });
            }
        }
    }

    for (root.object.get("bounds").?.array.items) |row| {
        const items = row.array.items;
        const c = parse(a, items[0].string) catch null;
        checked += 1;
        var ok = c != null;
        if (c) |cc| {
            const bs = try bounds(a, cc);
            const lo = try boundText(a, bs[0]);
            const hi = try boundText(a, bs[1]);
            ok = std.mem.eql(u8, lo, items[1].string) and bs[0].inclusive == items[2].bool and
                std.mem.eql(u8, hi, items[3].string) and bs[1].inclusive == items[4].bool;
            if (!ok and shown < 10) {
                shown += 1;
                std.debug.print("bounds disagree: '{s}' zig=[{s} {any}, {s} {any}] php=[{s} {any}, {s} {any}]\n", .{
                    items[0].string, lo,            bs[0].inclusive, hi,            bs[1].inclusive,
                    items[1].string, items[2].bool, items[3].string, items[4].bool,
                });
            }
        }
        if (!ok) disagree += 1;
    }

    std.debug.print("matches+bounds corpus: checked={d} disagree={d}\n", .{ checked, disagree });
    try testing.expectEqual(@as(usize, 0), disagree);
}

test "a compacted constraint renders in a form its own parser reads back" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The shape that used to break the plugin bridge: `^7.4 || ^8.0` compacts to
    // one bounded range, `render` spells it composer's bracketed way, and the
    // shim handed that back to be parsed. Both spellings are checked here, and
    // the bracket-free one has to PARSE.
    for ([_][]const u8{ "^7.4 || ^8.0", "^1.2", ">=1.0 <2.0 || >=3.0", "~2.5", "*" }) |text| {
        const c = try parse(a, text);
        const node = try compactConstraint(a, c);

        const pretty = try render(a, node);
        const expr = try renderExpression(a, node);
        const reparsed = parse(a, expr) catch {
            std.debug.print("renderExpression produced unparseable text for {s}: {s}\n", .{ text, expr });
            return error.UnparseableRender;
        };

        // And it must mean the same thing, not merely parse. Sampled across the
        // range the inputs cover.
        for ([_][]const u8{ "7.3.0", "7.4.0", "8.0.0", "8.4.1", "9.0.0", "1.2.0", "1.9.9", "2.0.0", "3.1.0", "2.5.4", "2.6.0" }) |v| {
            try testing.expectEqual(c.accepts(v), reparsed.accepts(v));
        }
        // composer's own `__toString` brackets a multi; a leaf is bare.
        if (node == .multi) try testing.expect(pretty[0] == '[');
    }
}

test "constraints combine as a disjunction of conjunctions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const lo = try parse(a, ">=2.3.8");
    const hi = try parse(a, "^2.3");

    // A conjunction of two single-group constraints is one group.
    const both = try combineConstraints(a, &.{ lo, hi }, true);
    try testing.expect(both.accepts("2.3.8"));
    try testing.expect(both.accepts("2.9.0"));
    try testing.expect(!both.accepts("2.3.7"));
    try testing.expect(!both.accepts("3.0.0"));

    // A conjunction with an ALTERNATION on one side is the cross product:
    // `(1.x|2.x) AND >=1.5` must keep both branches, each narrowed.
    const alt = try parse(a, "^1.0 || ^2.0");
    const floor = try parse(a, ">=1.5");
    const narrowed = try combineConstraints(a, &.{ alt, floor }, true);
    try testing.expect(!narrowed.accepts("1.4.0"));
    try testing.expect(narrowed.accepts("1.5.0"));
    try testing.expect(narrowed.accepts("2.1.0"));
    try testing.expect(!narrowed.accepts("3.0.0"));

    // A disjunction concatenates.
    const either = try combineConstraints(a, &.{ try parse(a, "^1.0"), try parse(a, "^3.0") }, false);
    try testing.expect(either.accepts("1.4.0"));
    try testing.expect(!either.accepts("2.0.0"));
    try testing.expect(either.accepts("3.1.0"));

    // `*` absorbs a disjunction and is transparent in a conjunction.
    const any = try parse(a, "*");
    try testing.expect((try combineConstraints(a, &.{ try parse(a, "^1.0"), any }, false)).accepts("9.9.9"));
    const kept = try combineConstraints(a, &.{ try parse(a, "^1.0"), any }, true);
    try testing.expect(kept.accepts("1.2.0"));
    try testing.expect(!kept.accepts("2.0.0"));

    // One constraint is itself.
    try testing.expect((try combineConstraints(a, &.{lo}, true)).accepts("2.3.8"));
}

test "a handle can be registered from a constraint ppkg built itself" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var handles: Handles = .init(a);
    defer handles.deinit();

    const h1 = try handles.add("^1.0");
    const h2 = try handles.add("^2.0");
    const combined = try combineConstraints(a, &.{ try handles.get(h1), try handles.get(h2) }, false);
    const h3 = try handles.addConstraint(combined);

    // A fresh handle, not one of the inputs — the bug this replaces returned
    // handle 1 for every combination.
    try testing.expect(h3 != h1 and h3 != h2);
    const back = try handles.get(h3);
    try testing.expect(back.accepts("1.5.0"));
    try testing.expect(back.accepts("2.5.0"));
    try testing.expect(!back.accepts("3.0.0"));
}
