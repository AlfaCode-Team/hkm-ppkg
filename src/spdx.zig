//! SPDX licence identifiers and expressions, as Composer validates them.
//!
//! `composer validate` asks two different questions about `license`, through
//! two different objects, and they are NOT the same question:
//!
//! * `ConfigValidator` calls `SpdxLicenses::getLicenseByIdentifier($license)`
//!   on each entry — a plain table lookup, no expression grammar — purely to
//!   read the DEPRECATION flag and warn about it.
//! * `ValidatingArrayLoader` calls `SpdxLicenses::validate($license)`, which
//!   runs the full SPDX **expression** grammar, to warn that an entry is not a
//!   valid identifier at all.
//!
//! So `MIT OR Apache-2.0` is a valid expression (no "not a valid identifier"
//! warning) and is NOT a table hit (no deprecation warning), and the two
//! functions here are kept separate for that reason rather than merged into one
//! "is this licence ok".
//!
//! The grammar is Composer's, transcribed from the `preg_match` in
//! `SpdxLicenses::isValidLicenseString`:
//!
//! ```text
//! idstring            := 1*( ALPHA / DIGIT / - / . )
//! license-ref         := [ "DocumentRef-" idstring ":" ] "LicenseRef-" idstring
//! simple-expression   := license-id [ "+" ] / license-ref
//! compound-head       := simple-expression [ 1*WS "WITH" 1*WS exception-id ]
//!                      / "(" *WS compound-expression *WS ")"
//! compound-expression := compound-head [ 1*WS ("AND" / "OR") 1*WS compound-expression ]
//! license-expression  := compound-expression / simple-expression
//! top                 := "NONE" / "NOASSERTION" / license-expression
//! ```
//!
//! Recursive descent rather than a regex because Zig has no PCRE: `(?(DEFINE))`
//! with recursive subroutine calls is not something `std` can express, and
//! hand-writing the equivalent backtracking by hand is how a grammar quietly
//! becomes a different grammar. The one place that needs care is noted at
//! `simpleExpression`.
//!
//! **Case-insensitive throughout**, because the PHP regex carries `xi` and the
//! table is keyed by `strtolower()`. `mit or apache-2.0` is valid, and so is
//! `MIT With Classpath-exception-2.0`.

const std = @import("std");
const data = @import("spdx_data.zig");

/// SPDX's own deprecation flag for an identifier, or null when the identifier
/// is not in the table at all.
///
/// Null and `false` are different answers and the caller must keep them apart:
/// `ConfigValidator` warns about deprecation ONLY on a table hit, so an
/// unknown identifier produces no deprecation warning from it — the "not a
/// valid SPDX license identifier" warning comes from the other object.
pub fn deprecated(identifier: []const u8) ?bool {
    for (data.licenses) |row| {
        if (std.ascii.eqlIgnoreCase(row[0], identifier)) return row[1];
    }
    return null;
}

/// `SpdxLicenses::validate` for a single string: is this a valid SPDX licence
/// expression?
pub fn validExpression(license: []const u8) bool {
    // `isValidLicenseString` short-circuits on a plain table hit before it
    // builds the regex at all. Kept, because it is also the common case.
    if (deprecated(license) != null) return true;

    if (eqIgnoreCase(license, "NONE") or eqIgnoreCase(license, "NOASSERTION")) return true;

    var p: Parser = .{ .s = license };
    // `license_expression` is `compound_expression | simple_expression`, and
    // `compound_expression` already accepts a bare `simple_expression`, so one
    // call covers both alternatives.
    if (!p.compoundExpression()) return false;
    return p.i == license.len;
}

/// `SpdxLicenses::validate` for the ARRAY form: Composer joins a multi-entry
/// list with ` OR ` inside parentheses and validates that, and passes a
/// single-entry list through as the bare string.
///
/// Not used by `validate` — `ValidatingArrayLoader` validates each entry on its
/// own — but it is the other half of the function's contract, and leaving it
/// out would invite someone to call `validExpression` on a joined list and get
/// a different answer than Composer's.
pub fn validList(allocator: std.mem.Allocator, licenses: []const []const u8) !bool {
    if (licenses.len == 0) return validExpression("");
    if (licenses.len == 1) return validExpression(licenses[0]);

    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(allocator);
    try joined.append(allocator, '(');
    for (licenses, 0..) |l, n| {
        if (n > 0) try joined.appendSlice(allocator, " OR ");
        try joined.appendSlice(allocator, l);
    }
    try joined.append(allocator, ')');
    return validExpression(joined.items);
}

fn eqIgnoreCase(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

const Parser = struct {
    s: []const u8,
    i: usize = 0,

    fn rest(self: *const Parser) []const u8 {
        return self.s[self.i..];
    }

    /// `\s+` — at least one. Returns false when there is none, because every
    /// place the grammar spells `\s+` requires one.
    fn spaces(self: *Parser) bool {
        const start = self.i;
        while (self.i < self.s.len and std.ascii.isWhitespace(self.s[self.i])) self.i += 1;
        return self.i > start;
    }

    fn optionalSpaces(self: *Parser) void {
        while (self.i < self.s.len and std.ascii.isWhitespace(self.s[self.i])) self.i += 1;
    }

    fn word(self: *Parser, w: []const u8) bool {
        if (self.rest().len < w.len) return false;
        if (!std.ascii.eqlIgnoreCase(self.rest()[0..w.len], w)) return false;
        self.i += w.len;
        return true;
    }

    /// `1*( ALPHA / DIGIT / - / . )`. The PHP class is `[\pL\pN.-]`, which is
    /// Unicode letters and numbers; every identifier SPDX publishes is ASCII,
    /// and a `LicenseRef-` an author invents could in principle not be. Bytes
    /// ≥ 0x80 are accepted so that a non-ASCII `LicenseRef-` is not called
    /// invalid here while Composer calls it valid; they can only appear inside
    /// a `LicenseRef-`, since every other production matches the table.
    fn idstring(self: *Parser) bool {
        const start = self.i;
        while (self.i < self.s.len) {
            const c = self.s[self.i];
            if (std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c >= 0x80) {
                self.i += 1;
            } else break;
        }
        return self.i > start;
    }

    /// `[DocumentRef-idstring:]LicenseRef-idstring`
    fn licenseRef(self: *Parser) bool {
        const save = self.i;
        if (self.word("DocumentRef-")) {
            if (!self.idstring()) {
                self.i = save;
                return false;
            }
            if (self.i >= self.s.len or self.s[self.i] != ':') {
                self.i = save;
                return false;
            }
            self.i += 1;
        }
        if (!self.word("LicenseRef-")) {
            self.i = save;
            return false;
        }
        if (!self.idstring()) {
            self.i = save;
            return false;
        }
        return true;
    }

    /// The longest table identifier that is a prefix of what is left.
    ///
    /// LONGEST, and that is the care point. PHP builds the alternation with
    /// `rsort()`, so a PCRE alternation tries `gpl-3.0-or-later` before
    /// `gpl-3.0`; matching the first table hit instead would consume `gpl-3.0`
    /// out of `GPL-3.0-or-later` and then fail on the remaining `-or-later`.
    fn licenseId(self: *Parser) bool {
        var best: usize = 0;
        for (data.licenses) |row| {
            const id = row[0];
            if (id.len <= best) continue;
            if (self.rest().len < id.len) continue;
            if (!std.ascii.eqlIgnoreCase(self.rest()[0..id.len], id)) continue;
            best = id.len;
        }
        if (best == 0) return false;
        self.i += best;
        return true;
    }

    fn exceptionId(self: *Parser) bool {
        var best: usize = 0;
        for (data.exceptions) |id| {
            if (id.len <= best) continue;
            if (self.rest().len < id.len) continue;
            if (!std.ascii.eqlIgnoreCase(self.rest()[0..id.len], id)) continue;
            best = id.len;
        }
        if (best == 0) return false;
        self.i += best;
        return true;
    }

    /// `license-id "+"? | license-ref`
    ///
    /// A `license-ref` is tried FIRST even though the grammar lists it second.
    /// It has to be: `LicenseRef-MIT-variant` begins with no table identifier,
    /// but `DocumentRef-x:LicenseRef-y` could in principle collide with one,
    /// and a `license-id` match that stopped mid-token would leave the parser
    /// pointing at `-` with no production able to continue. PCRE would
    /// backtrack into the second alternative; this cannot, so the ordering does
    /// that work.
    fn simpleExpression(self: *Parser) bool {
        if (self.licenseRef()) return true;
        if (!self.licenseId()) return false;
        if (self.i < self.s.len and self.s[self.i] == '+') self.i += 1;
        return true;
    }

    /// `simple-expression [WS WITH WS exception-id] | "(" compound ")"`
    fn compoundHead(self: *Parser) bool {
        if (self.i < self.s.len and self.s[self.i] == '(') {
            const save = self.i;
            self.i += 1;
            self.optionalSpaces();
            if (!self.compoundExpression()) {
                self.i = save;
                return false;
            }
            self.optionalSpaces();
            if (self.i >= self.s.len or self.s[self.i] != ')') {
                self.i = save;
                return false;
            }
            self.i += 1;
            return true;
        }

        if (!self.simpleExpression()) return false;

        // The WITH clause is optional, so a failure to parse one must leave the
        // position where the simple expression ended rather than consuming the
        // whitespace: `MIT AND Apache-2.0` would otherwise eat the space before
        // `AND` and then fail.
        const after_simple = self.i;
        if (self.spaces() and self.word("WITH")) {
            if (self.spaces() and self.exceptionId()) return true;
        }
        self.i = after_simple;
        return true;
    }

    /// `compound-head [WS (AND|OR) WS compound-expression]`
    fn compoundExpression(self: *Parser) bool {
        if (!self.compoundHead()) return false;

        const after_head = self.i;
        if (self.spaces()) {
            const op = self.word("AND") or self.word("OR");
            if (op and self.spaces() and self.compoundExpression()) return true;
        }
        self.i = after_head;
        return true;
    }
};

// ── tests ─────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "the table answers deprecation, and distinguishes unknown from not-deprecated" {
    // SPDX deprecated the bare GPL identifiers in favour of -only/-or-later.
    try testing.expectEqual(@as(?bool, true), deprecated("GPL-3.0"));
    try testing.expectEqual(@as(?bool, false), deprecated("GPL-3.0-only"));
    try testing.expectEqual(@as(?bool, false), deprecated("MIT"));
    // Case-insensitive, as `strtolower($identifier)` makes it.
    try testing.expectEqual(@as(?bool, false), deprecated("mit"));
    try testing.expectEqual(@as(?bool, false), deprecated("mIt"));
    // NOT in the table at all — a different answer from "not deprecated", and
    // the caller must not collapse them: Composer warns about deprecation only
    // on a hit, and about validity only through the expression grammar.
    try testing.expectEqual(@as(?bool, null), deprecated("Nonsense-9.9"));
    // `proprietary` is Composer's own addition and is NOT an SPDX identifier.
    try testing.expectEqual(@as(?bool, null), deprecated("proprietary"));
}

test "SPDX expressions parse as Composer's grammar parses them" {
    const valid = [_][]const u8{
        "MIT",
        "mit",
        "GPL-3.0-or-later",
        // The longest-match rule: a first-hit match would take `GPL-3.0` and
        // choke on `-or-later`.
        "GPL-3.0+",
        "MIT OR Apache-2.0",
        "MIT AND Apache-2.0",
        "mit or apache-2.0",
        "(MIT OR Apache-2.0)",
        "(MIT OR Apache-2.0) AND BSD-3-Clause",
        "MIT OR (Apache-2.0 AND BSD-3-Clause)",
        "GPL-2.0-only WITH Classpath-exception-2.0",
        "gpl-2.0-only with classpath-exception-2.0",
        "LicenseRef-MyOwnLicence",
        "DocumentRef-spdx-tool:LicenseRef-23",
        "NONE",
        "NOASSERTION",
        "noassertion",
    };
    for (valid) |v| {
        testing.expect(validExpression(v)) catch |e| {
            std.debug.print("expected VALID: '{s}'\n", .{v});
            return e;
        };
    }

    const invalid = [_][]const u8{
        "",
        "Nonsense-9.9",
        "MIT OR",
        "OR MIT",
        "MIT Apache-2.0",
        "(MIT OR Apache-2.0",
        "MIT OR Apache-2.0)",
        "MIT WITH Nonsense-exception",
        "MIT WITH",
        "proprietary",
        // A trailing space: Composer's regex is anchored, so this fails and
        // triggers its "must not contain extra spaces, make sure to trim it"
        // warning rather than the "not a valid identifier" one.
        "MIT ",
        " MIT",
        "LicenseRef-",
    };
    for (invalid) |v| {
        testing.expect(!validExpression(v)) catch |e| {
            std.debug.print("expected INVALID: '{s}'\n", .{v});
            return e;
        };
    }
}

test "a multi-entry list is joined with OR inside parentheses, as validate() joins it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expect(try validList(a, &.{ "MIT", "Apache-2.0" }));
    try testing.expect(try validList(a, &.{"MIT"}));
    try testing.expect(!try validList(a, &.{ "MIT", "Nonsense-9.9" }));
}
