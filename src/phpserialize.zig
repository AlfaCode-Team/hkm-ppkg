//! PHP's `serialize()`, for the one value Composer feeds to it.
//!
//! `PathRepository::initialize` computes a path package's `dist.reference` as
//!
//!     hash('sha1', $json . serialize($this->options))
//!
//! so the bytes of this function are part of a lock file. Get them wrong and
//! every path package in the lock carries a reference nothing else computes —
//! which `install` then uses to decide whether what is on disk is still the
//! locked thing.
//!
//! The input is always a `repositories[].options` object as `json_decode($s,
//! true)` produced it, so the value space is JSON's, not PHP's: no objects, no
//! resources, no references. What that decode DOES change is array keys —
//! PHP converts a canonical decimal-integer string key to an int key, and the
//! serialisation spells the two differently (`i:0;` vs `s:1:"0";`). That rule
//! is the only subtle thing here, and `intKey` is where it lives.
//!
//! Verified against PHP 8.5's own `serialize()` over the corpus in this file's
//! tests, recorded rather than reasoned about.

const std = @import("std");

/// `serialize($value)`, where `$value` came through `json_decode($s, true)`.
pub fn serialize(allocator: std.mem.Allocator, v: std.json.Value) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try write(allocator, &out, v);
    return out.toOwnedSlice(allocator);
}

fn write(allocator: std.mem.Allocator, out: *std.ArrayList(u8), v: std.json.Value) !void {
    switch (v) {
        .null => try out.appendSlice(allocator, "N;"),
        .bool => |b| try out.appendSlice(allocator, if (b) "b:1;" else "b:0;"),
        .integer => |i| try out.print(allocator, "i:{d};", .{i}),
        // `serialize_precision = -1` has been the default since PHP 7.1: the
        // shortest decimal that round-trips, which is also what Zig's `{d}`
        // prints. A float in a repository's options is not a shape Composer
        // documents, so this arm exists to be correct rather than to be used.
        .float => |f| try out.print(allocator, "d:{d};", .{f}),
        // json_decode never produces this; a number too large for i64 arrives
        // as a string of digits, and PHP would have made it a float. Serialise
        // it as the number it spells rather than silently as a string.
        .number_string => |s| try out.print(allocator, "d:{s};", .{s}),
        .string => |s| try writeString(allocator, out, s),
        .array => |arr| {
            try out.print(allocator, "a:{d}:{{", .{arr.items.len});
            for (arr.items, 0..) |item, idx| {
                try out.print(allocator, "i:{d};", .{idx});
                try write(allocator, out, item);
            }
            try out.append(allocator, '}');
        },
        .object => |obj| {
            try out.print(allocator, "a:{d}:{{", .{obj.count()});
            var it = obj.iterator();
            while (it.next()) |e| {
                if (intKey(e.key_ptr.*)) |n| {
                    try out.print(allocator, "i:{d};", .{n});
                } else {
                    try writeString(allocator, out, e.key_ptr.*);
                }
                try write(allocator, out, e.value_ptr.*);
            }
            try out.append(allocator, '}');
        },
    }
}

/// `s:<BYTES>:"…";` — the length is in BYTES, not characters. `héllo ✓` is 10.
fn writeString(allocator: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.print(allocator, "s:{d}:\"{s}\";", .{ s.len, s });
}

/// The int a PHP array key decays to, or null when the key stays a string.
///
/// `zend_handle_numeric_str`: an optional `-`, then digits, with NO leading
/// zero unless the whole thing is `0`, and the result must fit in a 64-bit
/// int. So `"0"` and `"-3"` become ints; `"007"`, `"+1"`, `"1.0"`, `" 1"` and
/// `"9223372036854775808"` stay strings. `"-0"` stays a string too — PHP
/// rejects it explicitly, and reading it as 0 would merge two distinct keys.
fn intKey(key: []const u8) ?i64 {
    if (key.len == 0) return null;
    const negative = key[0] == '-';
    const digits = if (negative) key[1..] else key;
    if (digits.len == 0) return null;
    if (digits.len > 1 and digits[0] == '0') return null;
    if (negative and digits.len == 1 and digits[0] == '0') return null;
    for (digits) |c| if (c < '0' or c > '9') return null;
    return std.fmt.parseInt(i64, key, 10) catch null;
}

// ── tests ─────────────────────────────────────────────────────────────────────

const testing = std.testing;

/// Every expectation below was produced by running the JSON through PHP 8.5's
/// own `json_decode($s, true)` and `serialize()`, not derived from the manual.
fn recorded(a: std.mem.Allocator, json: []const u8) ![]const u8 {
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    return serialize(a, v);
}

test "the options shapes PathRepository actually builds" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // A plain path repository: Composer appends `relative` and nothing else.
    try testing.expectEqualStrings(
        "a:1:{s:8:\"relative\";b:1;}",
        try recorded(a, "{\"relative\":true}"),
    );
    // `symlink: false` — the option whose loss makes install mirror where it
    // should link, or the reverse.
    try testing.expectEqualStrings(
        "a:2:{s:7:\"symlink\";b:0;s:8:\"relative\";b:1;}",
        try recorded(a, "{\"symlink\":false,\"relative\":true}"),
    );
    // `versions` — this is the kernel's own alfacode-team/http entry, and the
    // sha1 of (composer.json . this) is the reference in its committed lock.
    try testing.expectEqualStrings(
        "a:2:{s:8:\"versions\";a:1:{s:18:\"alfacode-team/http\";s:5:\"1.0.1\";}s:8:\"relative\";b:1;}",
        try recorded(a, "{\"versions\":{\"alfacode-team/http\":\"1.0.1\"},\"relative\":true}"),
    );
    try testing.expectEqualStrings(
        "a:2:{s:9:\"reference\";s:4:\"none\";s:8:\"relative\";b:1;}",
        try recorded(a, "{\"reference\":\"none\",\"relative\":true}"),
    );
    // All four keys at once, in declaration order — `relative` is NOT moved to
    // the end when the project declared it itself.
    try testing.expectEqualStrings(
        "a:4:{s:7:\"symlink\";b:1;s:9:\"reference\";s:6:\"config\";s:8:\"versions\";" ++
            "a:2:{s:3:\"a/b\";s:3:\"2.0\";s:3:\"c/d\";s:8:\"dev-main\";}s:8:\"relative\";b:0;}",
        try recorded(a,
            "{\"symlink\":true,\"reference\":\"config\"," ++
                "\"versions\":{\"a/b\":\"2.0\",\"c/d\":\"dev-main\"},\"relative\":false}"),
    );
    try testing.expectEqualStrings("a:0:{}", try recorded(a, "{}"));
}

test "every scalar PHP can reach through json_decode" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqualStrings(
        "a:6:{s:1:\"n\";N;s:1:\"i\";i:42;s:3:\"neg\";i:-7;s:1:\"f\";d:1.5;" ++
            "s:4:\"list\";a:2:{i:0;s:1:\"a\";i:1;s:1:\"b\";}" ++
            "s:6:\"nested\";a:1:{s:1:\"k\";a:1:{s:4:\"deep\";b:1;}}}",
        try recorded(a,
            "{\"n\":null,\"i\":42,\"neg\":-7,\"f\":1.5,\"list\":[\"a\",\"b\"]," ++
                "\"nested\":{\"k\":{\"deep\":true}}}"),
    );
}

test "a numeric-looking key becomes an int key, and a padded one does not" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqualStrings(
        "a:4:{i:0;s:4:\"zero\";i:10;s:3:\"ten\";s:3:\"007\";s:6:\"padded\";i:-3;s:3:\"neg\";}",
        try recorded(a, "{\"0\":\"zero\",\"10\":\"ten\",\"007\":\"padded\",\"-3\":\"neg\"}"),
    );

    try testing.expect(intKey("0") != null);
    try testing.expect(intKey("-3") != null);
    try testing.expect(intKey("007") == null);
    try testing.expect(intKey("-0") == null);
    try testing.expect(intKey("+1") == null);
    try testing.expect(intKey("1.0") == null);
    try testing.expect(intKey(" 1") == null);
    try testing.expect(intKey("") == null);
    try testing.expect(intKey("-") == null);
    // One past i64: PHP leaves it a string key rather than wrapping.
    try testing.expect(intKey("9223372036854775808") == null);
    try testing.expect(intKey("9223372036854775807") != null);
}

test "the length prefix counts bytes, not characters" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqualStrings(
        "a:1:{s:3:\"utf\";s:10:\"héllo ✓\";}",
        try recorded(a, "{\"utf\":\"héllo ✓\"}"),
    );
}
