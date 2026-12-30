//! What `vendor/composer/installed.json` says the tree holds.
//!
//! Composer's "present packages" — the `InstalledRepository` it loads from that
//! file — is the ONLY record `Transaction::calculateOperations` compares a
//! locked set against. It consults nothing else.
//!
//! Two commands here need the same answer, and until 2026-12-30 neither asked
//! for it. `install` decided "already current" from the cache-side stamp table
//! (`stamps.zig`) alone, and `status` reported from the same table, so a tree
//! another install had put back at an older version was called current by both.
//! The records are not interchangeable: this one is written by whichever tool
//! installed last, the stamp table only by ppkg.

const std = @import("std");
const manifest = @import("manifest.zig");
const lockfile = @import("lock.zig");

const Io = std.Io;

/// One package as a record of WHAT IS INSTALLED, reduced to the fields
/// Composer's comparison reads and nothing else.
///
/// Built from a json object, so the locked package and the `installed.json` row
/// go through the same reader and the comparison cannot be a difference in how
/// the two sides were parsed.
pub const Present = struct {
    /// Composer compares `getVersion()`, which is the NORMALISED string —
    /// never the pretty one. `ArrayLoader::load` term for term: the row's own
    /// `version_normalized` when it is a string, and `VersionParser::normalize`
    /// over `version` when it is not.
    ///
    /// Normalising is not optional here, and the fast path is what proves it: a
    /// lock Composer writes for an inline `package` entry carries NO
    /// `version_normalized`, while the `installed.json` written from that lock
    /// adds one. Comparing the two strings as they are found makes `1.1.0`
    /// differ from `1.1.0.0`, and every package is re-placed on every run.
    version: []const u8 = "",
    /// The version as a human wrote it — `getPrettyVersion()`, `v8.1.15` and
    /// not `8.1.15.0`. Deliberately OUTSIDE `same()`: Composer's condition
    /// reads `getVersion()`, so the pretty form is for the report line and has
    /// no vote in whether a package is current. Its caller is
    /// `maintain.installedVersion`.
    pretty: []const u8 = "",
    dist_reference: []const u8 = "",
    source_reference: []const u8 = "",
    /// `abandoned`: absent or `false` is not abandoned, `true` is abandoned
    /// with no replacement named, and a string is abandoned with that one.
    abandoned: bool = false,
    replacement: []const u8 = "",

    pub fn fromObject(allocator: std.mem.Allocator, raw: std.json.Value) Present {
        if (raw != .object) return .{};
        const obj = raw.object;
        var out: Present = .{
            .version = loaderVersion(allocator, obj),
            .pretty = strOf(obj, "version") orelse "",
        };
        if (objectField(raw, "dist")) |d| out.dist_reference = strOf(d, "reference") orelse "";
        if (objectField(raw, "source")) |src| out.source_reference = strOf(src, "reference") orelse "";
        if (obj.get("abandoned")) |v| switch (v) {
            .bool => |b| out.abandoned = b,
            .string => |str| {
                out.abandoned = true;
                out.replacement = str;
            },
            else => {},
        };
        return out;
    }

    /// Composer's own condition, term for term and in its own order
    /// (`Transaction::calculateOperations`, 2.11.4): a present package is left
    /// alone only when the version, the dist reference, the source reference
    /// AND the abandonment pair all match. Any one of them differing is an
    /// `UpdateOperation`, which re-places the tree.
    pub fn same(self: Present, other: Present) bool {
        return std.mem.eql(u8, self.version, other.version) and
            std.mem.eql(u8, self.dist_reference, other.dist_reference) and
            std.mem.eql(u8, self.source_reference, other.source_reference) and
            self.abandoned == other.abandoned and
            std.mem.eql(u8, self.replacement, other.replacement);
    }
};

/// `ArrayLoader`'s version for one package row.
///
/// A version Composer's parser refuses comes back untouched rather than empty,
/// so two rows carrying the same unparseable string still compare equal — the
/// alternative silently makes every such package differ from itself.
fn loaderVersion(allocator: std.mem.Allocator, obj: std.json.ObjectMap) []const u8 {
    if (strOf(obj, "version_normalized")) |v| return v;
    const pretty = strOf(obj, "version") orelse return "";
    return lockfile.normalizeVersion(allocator, pretty) catch pretty;
}

pub fn strOf(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

/// Every package `installed.json` lists, by name.
///
/// Absent or malformed is EMPTY, never an error. An empty tree means every
/// locked package is an install, which is what Composer does with no
/// `installed.json` and the safe direction to fail in: not knowing what is
/// there means putting it there.
pub const Tree = struct {
    names: []const []const u8 = &.{},
    rows: []const Present = &.{},

    pub const empty: Tree = .{};

    pub fn get(self: Tree, name: []const u8) ?Present {
        for (self.names, self.rows) |n, row| {
            if (std.mem.eql(u8, n, name)) return row;
        }
        return null;
    }
};

pub fn read(allocator: std.mem.Allocator, io: Io, vendor_dir: []const u8) Tree {
    const parsed = manifest.readInstalledJson(allocator, io, vendor_dir) catch return .empty;
    const list: std.json.Array = switch (parsed) {
        .array => |a| a,
        .object => |o| blk: {
            const p = o.get("packages") orelse return .empty;
            if (p != .array) return .empty;
            break :blk p.array;
        },
        else => return .empty,
    };

    var names: std.ArrayList([]const u8) = .empty;
    var rows: std.ArrayList(Present) = .empty;
    for (list.items) |item| {
        if (item != .object) continue;
        const name = strOf(item.object, "name") orelse continue;
        names.append(allocator, name) catch return .empty;
        rows.append(allocator, Present.fromObject(allocator, item)) catch return .empty;
    }
    return .{ .names = names.items, .rows = rows.items };
}

fn objectField(raw: std.json.Value, key: []const u8) ?std.json.ObjectMap {
    if (raw != .object) return null;
    const v = raw.object.get(key) orelse return null;
    return if (v == .object) v.object else null;
}

test "a locked package and its installed.json row are compared on Composer's four clauses" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The shape a real pair has. Composer writes NO `version_normalized` into a
    // lock entry for an inline `package` repository, and ppkg's installed.json
    // adds one — so these two rows describe the same installed package, and a
    // comparison that reads the strings as it finds them says they differ.
    const locked =
        \\{"name": "acme/lib", "version": "1.1.0",
        \\ "dist": {"type": "zip", "reference": "bbbb1111"}}
    ;
    const row =
        \\{"name": "acme/lib", "version": "1.1.0", "version_normalized": "1.1.0.0",
        \\ "dist": {"type": "zip", "reference": "bbbb1111"}, "install-path": "../acme/lib"}
    ;

    const Case = struct { label: []const u8, row: []const u8, same: bool };
    const rows = [_]Case{
        .{ .label = "the same package, pretty against normalised", .row = row, .same = true },
        // Each clause on its own, because any one of them is an UpdateOperation.
        .{ .label = "the version moved", .same = false, .row =
        \\{"name": "acme/lib", "version": "1.0.0", "version_normalized": "1.0.0.0",
        \\ "dist": {"type": "zip", "reference": "bbbb1111"}}
        },
        .{ .label = "the dist reference moved", .same = false, .row =
        \\{"name": "acme/lib", "version": "1.1.0", "version_normalized": "1.1.0.0",
        \\ "dist": {"type": "zip", "reference": "aaaa0000"}}
        },
        .{ .label = "a source reference appeared", .same = false, .row =
        \\{"name": "acme/lib", "version": "1.1.0", "version_normalized": "1.1.0.0",
        \\ "dist": {"type": "zip", "reference": "bbbb1111"},
        \\ "source": {"type": "git", "reference": "cccc2222"}}
        },
        .{ .label = "the package became abandoned", .same = false, .row =
        \\{"name": "acme/lib", "version": "1.1.0", "version_normalized": "1.1.0.0",
        \\ "dist": {"type": "zip", "reference": "bbbb1111"}, "abandoned": true}
        },
        .{ .label = "abandoned, and now naming a replacement", .same = false, .row =
        \\{"name": "acme/lib", "version": "1.1.0", "version_normalized": "1.1.0.0",
        \\ "dist": {"type": "zip", "reference": "bbbb1111"}, "abandoned": "acme/next"}
        },
        .{ .label = "the dist reference disappeared", .same = false, .row =
        \\{"name": "acme/lib", "version": "1.1.0", "version_normalized": "1.1.0.0",
        \\ "dist": {"type": "zip"}}
        },
    };

    const want = Present.fromObject(a, try std.json.parseFromSliceLeaky(std.json.Value, a, locked, .{}));
    for (rows) |case| {
        const got = Present.fromObject(a, try std.json.parseFromSliceLeaky(std.json.Value, a, case.row, .{}));
        try std.testing.expectEqual(case.same, got.same(want));
        try std.testing.expectEqual(case.same, want.same(got));
    }

    // `pretty` is read and reported and must have NO vote: Composer's condition
    // reads `getVersion()`, so two rows that normalise the same are the same
    // package however their pretty forms are spelled. `v8.1.15` and `8.1.15`
    // both normalise to `8.1.15.0`, and a tool that re-placed a package over
    // the leading `v` would re-place half of Symfony on every run.
    const pretty_v = Present.fromObject(a, try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"name": "acme/lib", "version": "v1.1.0", "dist": {"type": "zip", "reference": "bbbb1111"}}
    , .{}));
    try std.testing.expectEqualStrings("1.1.0.0", pretty_v.version);
    try std.testing.expectEqualStrings("v1.1.0", pretty_v.pretty);
    try std.testing.expect(pretty_v.same(want));

    // An artifact repository's zip has no reference on EITHER side, and two
    // rows with none are still the same package. A tool that read that as a
    // difference would re-extract every artifact on every run.
    const refless =
        \\{"name": "acme/art", "version": "1.1.0", "dist": {"type": "zip", "shasum": "dead"}}
    ;
    const art_lock = Present.fromObject(a, try std.json.parseFromSliceLeaky(std.json.Value, a, refless, .{}));
    const art_row = Present.fromObject(a, try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"name": "acme/art", "version": "1.1.0", "version_normalized": "1.1.0.0",
        \\ "dist": {"type": "zip", "shasum": "dead"}, "install-path": "../acme/art"}
    , .{}));
    try std.testing.expect(art_row.same(art_lock));

    // `abandoned: false` is Composer's own spelling of "not abandoned", so it
    // must not read as a change of state.
    const not_abandoned = Present.fromObject(a, try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"name": "acme/lib", "version": "1.1.0", "version_normalized": "1.1.0.0",
        \\ "dist": {"type": "zip", "reference": "bbbb1111"}, "abandoned": false}
    , .{}));
    try std.testing.expect(not_abandoned.same(want));
}

test "the local repository answers from installed.json's rows, and empty when there are none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const body =
        \\{"packages": [
        \\  {"name": "acme/one", "version": "1.0.0", "version_normalized": "1.0.0.0",
        \\   "dist": {"reference": "aaaa"}},
        \\  {"name": "acme/two", "version": "2.0.0", "version_normalized": "2.0.0.0",
        \\   "dist": {"reference": "bbbb"}}
        \\]}
    ;
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});

    var names: std.ArrayList([]const u8) = .empty;
    var rows: std.ArrayList(Present) = .empty;
    for (parsed.object.get("packages").?.array.items) |item| {
        try names.append(a, strOf(item.object, "name").?);
        try rows.append(a, Present.fromObject(a, item));
    }
    const repo: Tree = .{ .names = names.items, .rows = rows.items };

    try std.testing.expectEqualStrings("1.0.0.0", repo.get("acme/one").?.version);
    try std.testing.expectEqualStrings("bbbb", repo.get("acme/two").?.dist_reference);
    // A package installed.json does not list is not present, which is an
    // INSTALL and never a reuse — the same answer an absent file gives.
    try std.testing.expect(repo.get("acme/three") == null);
    try std.testing.expect(Tree.empty.get("acme/one") == null);
}
