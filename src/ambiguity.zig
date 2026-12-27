//! Ambiguous classes and ambiguous folders — the two things
//! `dump-autoload --strict-ambiguous` fails on.
//!
//! Both come from `composer/class-map-generator`'s `ClassMap`, and both are
//! reported by `AutoloadGenerator::dump` on EVERY optimized dump, not only
//! under the flag. What the flag changes is the FILTER: by default Composer
//! drops paths that look like test material, and `--strict-ambiguous` passes
//! `false` for that filter so nothing is dropped, then returns 2 if anything
//! is left.
//!
//!   ambiguous CLASS   one class name found in two different files. Composer
//!                     keeps the first and the loader resolves to it, so the
//!                     other copy is silently unreachable.
//!   ambiguous FOLDER  two paths that differ only in letter case. On a
//!                     case-insensitive filesystem (macOS, Windows) they are
//!                     ONE directory, so a tree that works on Linux does not
//!                     autoload there.
//!
//! The folder algorithm is `ClassMap::findAmbiguousFolders`, transcribed. It is
//! not obvious and it is not re-derived here: `test/…` and the corpus in
//! `ambiguity_corpus.zig` were produced by running Composer's own `ClassMap`,
//! which is the only way the `skipUntil`, `rootLength` and ordering rules were
//! settled.

const std = @import("std");

/// One class found in more than one file: the path it resolved to, then the
/// paths that lost.
pub const ClassAmbiguity = struct {
    fqcn: []const u8,
    /// The path the loader will use — `ClassMap::getClassPath`.
    kept: []const u8,
    /// The other files declaring it, in scan order.
    others: []const []const u8,
};

/// Composer's `ClassMap::DEFAULT_DUPLICATES_FILTER`:
/// `{(?:^|/)(test|fixture|example|stub)s?/}i`.
///
/// A path under a directory named `test`, `tests`, `fixture`, `fixtures`,
/// `example`, `examples`, `stub` or `stubs`, case-insensitively. The trailing
/// `/` is required, so a FILE called `tests.php` does not match.
pub fn looksLikeTestMaterial(path: []const u8) bool {
    const names = [_][]const u8{ "test", "fixture", "example", "stub" };
    var i: usize = 0;
    while (i < path.len) : (i += 1) {
        // `(?:^|/)` — the segment must start the string or follow a slash. A
        // BACKSLASH counts too, because Composer applies `strtr($path, '\\', '/')`
        // before every match; matching both spares the copy. CHECKED in PHP:
        // the bare regex does not match a Windows path, the normalised one does.
        if (i != 0 and path[i - 1] != '/' and path[i - 1] != '\\') continue;
        for (names) |name| {
            var at = i + name.len;
            if (at > path.len) continue;
            if (!std.ascii.eqlIgnoreCase(path[i..at], name)) continue;
            // `s?`
            if (at < path.len and (path[at] == 's' or path[at] == 'S')) at += 1;
            if (at < path.len and (path[at] == '/' or path[at] == '\\')) return true;
        }
    }
    return false;
}

/// `getAmbiguousClasses($duplicatesFilter)`: with the filter on, a class keeps
/// only the losing paths that are not test material, and drops out entirely
/// when none are left. The KEPT path is never filtered — it is the one the
/// loader uses either way.
pub fn filterClasses(
    allocator: std.mem.Allocator,
    items: []const ClassAmbiguity,
    strict: bool,
) ![]const ClassAmbiguity {
    if (strict) return items;
    var out: std.ArrayList(ClassAmbiguity) = .empty;
    for (items) |it| {
        var kept: std.ArrayList([]const u8) = .empty;
        for (it.others) |p| {
            if (looksLikeTestMaterial(p)) continue;
            try kept.append(allocator, p);
        }
        if (kept.items.len == 0) continue;
        try out.append(allocator, .{
            .fqcn = it.fqcn,
            .kept = it.kept,
            .others = try kept.toOwnedSlice(allocator),
        });
    }
    return out.toOwnedSlice(allocator);
}

fn slashedAlloc(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    const out = try allocator.dupe(u8, path);
    for (out) |*c| if (c.* == '\\') {
        c.* = '/';
    };
    return out;
}

/// `strtr($str, 'A..Z', 'a..z')` — ASCII only, which is what Composer folds.
fn foldCase(allocator: std.mem.Allocator, s: []const u8) ![]const u8 {
    const out = try allocator.alloc(u8, s.len);
    return std.ascii.lowerString(out, s);
}

/// One group of paths that differ only in case: the first spelling the sorted
/// walk met, then every other spelling, in the order they were met.
pub const FolderGroup = []const []const u8;

/// `ClassMap::findAmbiguousFolders`.
///
/// `paths` is every path in the class map PLUS every losing path of an
/// ambiguous class, exactly as Composer assembles it. `strict` is the `false`
/// duplicates filter: with it off, a variant group survives only when some
/// non-test path still reaches that folded prefix.
pub fn folders(
    allocator: std.mem.Allocator,
    paths_in: []const []const u8,
    strict: bool,
) ![]const FolderGroup {
    // `strtr` then `sort($paths, SORT_STRING)` — a plain byte sort, and the
    // order is load-bearing: "first" below means first in THIS order, not
    // first scanned.
    const paths = try allocator.alloc([]const u8, paths_in.len);
    for (paths_in, 0..) |p, i| paths[i] = try slashedAlloc(allocator, p);
    std.mem.sort([]const u8, paths, {}, byteLess);

    const Variant = struct { name: []const u8, full: []const u8 };
    const Bucket = struct { folded: []const u8, names: std.ArrayList(Variant) };

    var first: std.StringHashMapUnmanaged([]const u8) = .empty;
    var buckets: std.ArrayList(Bucket) = .empty;
    var index: std.StringHashMapUnmanaged(usize) = .empty;

    var previous: []const u8 = "";
    for (paths) |path| {
        // `strspn($path ^ $previous, "\0")` — the length of the common prefix,
        // bounded by the shorter string, because PHP's string XOR stops there.
        const common = commonPrefixLen(path, previous);
        // `strrpos($path, '/', $common - strlen($path) - 1)`: the last slash at
        // an index no greater than `common - 1`, or 0. PROBED in PHP rather
        // than inferred — a negative offset there bounds the search to
        // `[0, strlen + offset]` inclusive.
        const skip_until: usize = if (common == 0)
            0
        else
            std.mem.lastIndexOfScalar(u8, path[0..@min(common, path.len)], '/') orelse 0;
        previous = path;

        const folded_path = try foldCase(allocator, path);
        const root_length = rootLength(path);

        var offset: usize = 0;
        var it = std.mem.splitScalar(u8, path, '/');
        while (it.next()) |name| {
            const end = offset + name.len;
            defer offset = end + 1;
            if (name.len == 0 or end <= root_length or end <= skip_until) continue;

            const folded_prefix = folded_path[0..end];
            const gop = try first.getOrPut(allocator, folded_prefix);
            if (!gop.found_existing) {
                gop.value_ptr.* = path[0..end];
                continue;
            }
            // `substr_compare($first[$foldedPrefix], $name, $offset)`: does the
            // spelling already recorded at this position differ from this one?
            const seen = gop.value_ptr.*;
            if (seen.len >= offset and std.mem.eql(u8, seen[offset..], name)) continue;

            const slot = try index.getOrPut(allocator, folded_prefix);
            if (!slot.found_existing) {
                slot.value_ptr.* = buckets.items.len;
                try buckets.append(allocator, .{ .folded = folded_prefix, .names = .empty });
            }
            const bucket = &buckets.items[slot.value_ptr.*];
            // `!isset($variants[$foldedPrefix][$name])` — one entry per spelling.
            var already = false;
            for (bucket.names.items) |v| {
                if (std.mem.eql(u8, v.name, name)) already = true;
            }
            if (already) continue;
            try bucket.names.append(allocator, .{ .name = name, .full = path[0..end] });
        }
    }

    if (buckets.items.len == 0) return &.{};

    // The filter does not drop a PATH, it drops a folded prefix no non-test
    // path reaches. A group under `tests/` therefore disappears, while one
    // under `src/` that a test file also reaches survives.
    var relevant: std.StringHashMapUnmanaged(void) = .empty;
    if (!strict) {
        for (paths) |path| {
            if (looksLikeTestMaterial(path)) continue;
            const folded_path = try foldCase(allocator, path);
            var at: usize = 0;
            while (std.mem.indexOfScalarPos(u8, folded_path, at, '/')) |sep| {
                try relevant.put(allocator, folded_path[0..sep], {});
                at = sep + 1;
            }
            try relevant.put(allocator, folded_path, {});
        }
    }

    var out: std.ArrayList(FolderGroup) = .empty;
    for (buckets.items) |b| {
        if (!strict and !relevant.contains(b.folded)) continue;
        var group: std.ArrayList([]const u8) = .empty;
        try group.append(allocator, first.get(b.folded).?);
        for (b.names.items) |v| try group.append(allocator, v.full);
        try out.append(allocator, try group.toOwnedSlice(allocator));
    }
    // `ksort($ambiguousPaths, SORT_STRING)` over the FOLDED prefix.
    const groups = try out.toOwnedSlice(allocator);
    std.mem.sort(FolderGroup, groups, {}, groupLess);
    return groups;
}

/// Sorting by the group's folded prefix is sorting by its first member's
/// folded form: the prefix IS that member, lower-cased.
fn groupLess(_: void, a: FolderGroup, b: FolderGroup) bool {
    var ba: [512]u8 = undefined;
    var bb: [512]u8 = undefined;
    const la = lowerInto(&ba, a[0]);
    const lb = lowerInto(&bb, b[0]);
    return std.mem.order(u8, la, lb) == .lt;
}

fn lowerInto(buf: []u8, s: []const u8) []const u8 {
    if (s.len > buf.len) return s;
    return std.ascii.lowerString(buf[0..s.len], s);
}

fn byteLess(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// The length of the longest common BYTE prefix, bounded by the shorter string.
fn commonPrefixLen(a: []const u8, b: []const u8) usize {
    const n = @min(a.len, b.len);
    var i: usize = 0;
    while (i < n and a[i] == b[i]) : (i += 1) {}
    return i;
}

/// `{^(?:[0-9a-z]{2,}+:(?://(?:[a-z]:)?)?|[a-z]:)}i` — the length of a scheme
/// or drive prefix, which is not a folder and must not be compared as one.
/// `C:` and `c:` are the same drive; `phar://` is not a directory called
/// `phar:`.
fn rootLength(path: []const u8) usize {
    // Alternative 1: two or more alphanumerics, then ':', then an optional
    // '//' and an optional drive letter after it.
    var i: usize = 0;
    while (i < path.len and std.ascii.isAlphanumeric(path[i])) : (i += 1) {}
    if (i >= 2 and i < path.len and path[i] == ':') {
        var end = i + 1;
        if (end + 1 < path.len and path[end] == '/' and path[end + 1] == '/') {
            end += 2;
            if (end + 1 < path.len and std.ascii.isAlphabetic(path[end]) and path[end + 1] == ':') {
                end += 2;
            }
        }
        return end;
    }
    // Alternative 2: a single drive letter.
    if (path.len >= 2 and std.ascii.isAlphabetic(path[0]) and path[1] == ':') return 2;
    return 0;
}

/// Everything `AutoloadGenerator::dump` writes about ambiguity, in its order
/// and its words: the per-class warnings, then the per-folder ones, then the
/// one-line pointer at `exclude-from-classmap` when there was anything at all.
///
/// Returned rather than printed so the library stays a sink-free; the caller
/// sends each line to its own warning channel, which is where Composer sends
/// them too (`writeError`).
pub fn report(
    allocator: std.mem.Allocator,
    classes: []const ClassAmbiguity,
    folder_groups: []const FolderGroup,
) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;

    for (classes) |c| {
        if (c.others.len > 1) {
            // `' was found '. (count($ambiguousPaths) + 1) .'x: in "'…`
            var rest: std.ArrayList(u8) = .empty;
            for (c.others, 0..) |o, i| {
                if (i > 0) try rest.appendSlice(allocator, "\", \"");
                try rest.appendSlice(allocator, o);
            }
            try out.append(allocator, try std.fmt.allocPrint(
                allocator,
                "Warning: Ambiguous class resolution, \"{s}\" was found {d}x: in \"{s}\" and \"{s}\", the first will be used.",
                .{ c.fqcn, c.others.len + 1, c.kept, rest.items },
            ));
        } else {
            try out.append(allocator, try std.fmt.allocPrint(
                allocator,
                "Warning: Ambiguous class resolution, \"{s}\" was found in both \"{s}\" and \"{s}\", the first will be used.",
                .{ c.fqcn, c.kept, c.others[0] },
            ));
        }
    }

    for (folder_groups) |g| {
        var joined: std.ArrayList(u8) = .empty;
        for (g, 0..) |pth, i| {
            if (i > 0) try joined.appendSlice(allocator, "\", \"");
            try joined.appendSlice(allocator, pth);
        }
        try out.append(allocator, try std.fmt.allocPrint(
            allocator,
            "Warning: Ambiguous path casing, \"{s}\" only differ in casing and merge into one on case-insensitive filesystems (e.g. Windows and macOS), which breaks autoloading there.",
            .{joined.items},
        ));
    }

    if (classes.len > 0 or folder_groups.len > 0) {
        try out.append(
            allocator,
            "To resolve ambiguity in classes not under your control you can ignore them by path using exclude-from-classmap",
        );
    }
    return out.toOwnedSlice(allocator);
}

test "looksLikeTestMaterial matches Composer's duplicates filter" {
    const t = std.testing;
    try t.expect(looksLikeTestMaterial("/p/tests/foo/B.php"));
    try t.expect(looksLikeTestMaterial("/p/test/B.php"));
    try t.expect(looksLikeTestMaterial("/p/Fixtures/x/B.php"));
    try t.expect(looksLikeTestMaterial("examples/a/B.php"));
    try t.expect(looksLikeTestMaterial("/p/stub/B.php"));
    // No trailing slash: a file, not a directory.
    try t.expect(!looksLikeTestMaterial("/p/tests.php"));
    try t.expect(!looksLikeTestMaterial("/p/src/Tester/B.php"));
    try t.expect(!looksLikeTestMaterial("/p/src/B.php"));
    // Composer normalises separators first, so a Windows path matches too.
    try t.expect(looksLikeTestMaterial("C:\\p\\tests\\foo\\B.php"));
}

test "rootLength recognises a drive and a scheme, and nothing else" {
    const t = std.testing;
    try t.expectEqual(@as(usize, 2), rootLength("C:/p/src/A.php"));
    try t.expectEqual(@as(usize, 7), rootLength("phar:///p/src/A.php"));
    try t.expectEqual(@as(usize, 0), rootLength("/p/src/A.php"));
    try t.expectEqual(@as(usize, 0), rootLength("src/A.php"));
}
