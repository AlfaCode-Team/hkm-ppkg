//! Resolving a Zig requirement to an exact, locked package.
//!
//! One requirement — `"AlfaCode-Team/hkm-string": "^0.1.0"` — becomes one
//! `ppkg.lock` entry, in four steps:
//!
//!   1. **list the refs.** `vcs.refs` — one `git ls-remote`, cached for five
//!      minutes, the same call the Composer side makes. Nothing here talks to
//!      GitHub's API, so a token is never required and a rate limit cannot
//!      stop a resolve.
//!   2. **pick the tag.** `constraint.zig` parses `^0.1.0` and
//!      `constraint.Version.order` picks the HIGHEST tag that satisfies it.
//!      Composer's grammar, Composer's ordering, because this tool already has
//!      one version language and a second would be a second set of rules.
//!   3. **pin it.** The lock records the commit the tag pointed at, not the
//!      tag: a tag can be moved and a commit cannot, which is the only reason
//!      a lock is worth committing. The URL is written in Zig's own pinned
//!      spelling, `git+<url>?ref=<tag>#<sha>` — MEASURED from what `zig fetch
//!      --save` itself writes.
//!   4. **ask Zig for the hash.** `zig fetch <url>` prints it. The hash is NOT
//!      computed here and never will be: it is a digest of the files a
//!      toolchain selected, by rules that belong to that toolchain, and a
//!      second implementation of them would be wrong the first time either
//!      side changed. This is the one place the Zig surface shells out, and it
//!      shells out to the thing that owns the answer.
//!
//! Step 4 is also where the dependency KEY comes from, free: Zig composes the
//! hash as `$name-$semver-$hashplus` from the package's own manifest, so the
//! name it would have used as the `.dependencies` key is already in the string.
//!
//! This module runs subprocesses but PRINTS NOTHING. A failure comes back as an
//! error with Zig's own stderr attached, for the command layer to render.

const std = @import("std");
const constraint = @import("constraint.zig");
const vcs = @import("vcs.zig");
const zigpkg = @import("zigpkg.zig");

const Io = std.Io;
const EnvMap = std.process.Environ.Map;

pub const Error = error{
    /// No `zig` on PATH. Reported rather than worked around: this tool manages
    /// Zig projects, and a machine with no Zig cannot build one.
    ZigMissing,
    /// `zig fetch` exited non-zero. Its stderr is in the `Diagnostic`.
    FetchFailed,
    /// `zig fetch` exited 0 but printed nothing a hash could be read from.
    NoHashPrinted,
    /// The repository has no tags at all.
    NoTags,
    /// It has tags, but none satisfies the constraint.
    NoMatchingTag,
    /// The constraint does not parse.
    BadConstraint,
    /// A requirement whose name is not `owner/repo`.
    NotARepository,
};

/// Whatever the failing tool said, for the command layer to print.
///
/// Carried rather than swallowed because `zig fetch`'s stderr is the only place
/// the real reason lives — a bad ref, a private repository, no network — and a
/// tool that reported "fetch failed" and dropped the sentence underneath it
/// would be sending people to run the command by hand to find out why.
pub const Diagnostic = struct {
    allocator: ?std.mem.Allocator = null,
    message: []const u8 = "",

    pub fn deinit(self: *Diagnostic) void {
        if (self.allocator) |a| if (self.message.len > 0) a.free(self.message);
        self.* = .{};
    }
};

/// The Zig executable to drive. `$ZIG` overrides, which is how a project pinned
/// to a toolchain other than the one on PATH is built — `tools/ci/setup-zig.sh`
/// installs exactly that situation.
pub fn exeName(env: ?*const EnvMap) []const u8 {
    if (env) |e| if (e.get("ZIG")) |v| if (v.len > 0) return v;
    return "zig";
}

/// `zig version`, or `ZigMissing`.
pub fn version(gpa: std.mem.Allocator, io: Io, env: ?*const EnvMap) ![]const u8 {
    var diag: Diagnostic = .{};
    defer diag.deinit();
    const out = run(gpa, io, env, &.{ exeName(env), "version" }, &diag) catch
        return Error.ZigMissing;
    defer gpa.free(out);
    return gpa.dupe(u8, std.mem.trim(u8, out, " \t\r\n"));
}

/// One resolved requirement, ready to be written to the lock.
pub const Resolution = struct {
    /// `owner/repo`.
    name: []const u8,
    /// The tag, as the repository spells it: `v0.1.0`.
    tag: []const u8,
    /// The commit it pointed at.
    reference: []const u8,
    /// The pinned URL for `build.zig.zon`.
    url: []const u8,
    /// Zig's package hash.
    hash: []const u8,
    /// The `.dependencies` key, read out of the hash.
    key: []const u8,

    pub fn locked(self: Resolution, module: []const u8, lazy: bool) zigpkg.Locked {
        return .{
            .name = self.name,
            .version = self.tag,
            .reference = self.reference,
            .url = self.url,
            .hash = self.hash,
            .key = self.key,
            .module = module,
            .lazy = lazy,
        };
    }
};

/// The highest tag satisfying `text`.
///
/// Branches are skipped: a constraint names versions, and a branch is not one.
/// `ppkg zig require owner/repo:dev-main` is a separate spelling, handled by
/// the caller, precisely so this function cannot silently answer a version
/// question with a moving ref.
pub fn pick(
    gpa: std.mem.Allocator,
    refs: []const vcs.Ref,
    text: []const u8,
) !vcs.Ref {
    const want = constraint.parse(gpa, text) catch return Error.BadConstraint;

    var best: ?vcs.Ref = null;
    var best_version: constraint.Version = .{};
    var saw_tag = false;

    for (refs) |ref| {
        if (ref.kind != .tag) continue;
        saw_tag = true;
        const text_version = (try vcs.versionOf(gpa, ref)) orelse continue;
        const v = constraint.parseVersion(text_version) orelse continue;
        if (v.isBranch()) continue;
        if (!want.matches(v)) continue;
        if (best == null or v.order(best_version) == .gt) {
            best = ref;
            best_version = v;
        }
    }

    if (best) |b| return b;
    return if (saw_tag) Error.NoMatchingTag else Error.NoTags;
}

/// Zig's pinned spelling of a git source.
///
/// MEASURED from `zig fetch --save` itself: given `#main` it rewrote the entry
/// to `git+https://github.com/owner/repo?ref=main#<sha>`. Writing the same
/// shape means a manifest ppkg generated and one Zig saved are the same file,
/// which is what lets a project move between the two without a diff.
pub fn pinnedUrl(
    gpa: std.mem.Allocator,
    clone_url: []const u8,
    ref: []const u8,
    sha: []const u8,
) ![]const u8 {
    const bare = std.mem.trimEnd(u8, clone_url, "/");
    const without_git = if (std.mem.endsWith(u8, bare, ".git")) bare[0 .. bare.len - 4] else bare;
    return std.fmt.allocPrint(gpa, "git+{s}?ref={s}#{s}", .{ without_git, ref, sha });
}

/// `zig fetch <url>` — the hash, as Zig computed it.
///
/// Without `--save`: this never touches `build.zig.zon`, because that file is
/// generated from the lock and letting the toolchain edit it halfway through
/// would put two writers on one file.
pub fn fetch(
    gpa: std.mem.Allocator,
    io: Io,
    env: ?*const EnvMap,
    url: []const u8,
    diag: *Diagnostic,
) ![]const u8 {
    const out = try run(gpa, io, env, &.{ exeName(env), "fetch", url }, diag);
    defer gpa.free(out);

    // The hash is the last non-empty line: `zig fetch` prints progress and
    // `info:` lines before it, and reading the FIRST line got the resolved-ref
    // note instead on every git URL.
    var last: []const u8 = "";
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len > 0) last = trimmed;
    }
    if (last.len == 0) return Error.NoHashPrinted;
    // A line that is not a hash is not a hash: checked, so a future change to
    // what `zig fetch` prints is a named failure and not a lock full of prose.
    _ = zigpkg.hashParts(last) catch return Error.NoHashPrinted;
    return gpa.dupe(u8, last);
}

/// Resolve one requirement end to end.
pub fn resolve(
    gpa: std.mem.Allocator,
    io: Io,
    env: ?*const EnvMap,
    name: []const u8,
    text: []const u8,
    cache_dir: []const u8,
    diag: *Diagnostic,
) !Resolution {
    const source = zigpkg.sourceOf(name) orelse return Error.NotARepository;
    const clone_url = try source.gitUrl(gpa);

    const repo = try vcs.parse(gpa, clone_url);
    // `vcs.refs` builds its own prompt-free child environment and needs a
    // mutable map to do it, so the one place that lists refs takes a copy
    // rather than every signature here carrying a pointer it does not use.
    var listing: EnvMap = .init(gpa);
    if (env) |e| {
        var it = e.iterator();
        while (it.next()) |entry| listing.put(entry.key_ptr.*, entry.value_ptr.*) catch {};
    }
    const refs = try vcs.refs(gpa, io, &listing, repo, cache_dir);
    const ref = try pick(gpa, refs, text);

    const url = try pinnedUrl(gpa, clone_url, ref.name, ref.sha);
    const hash = try fetch(gpa, io, env, url, diag);
    const parts = try zigpkg.hashParts(hash);

    return .{
        .name = name,
        .tag = ref.name,
        .reference = ref.sha,
        .url = url,
        .hash = hash,
        .key = parts.name,
    };
}

/// Spawn, capture both streams, and keep stderr when the exit status is not 0.
fn run(
    gpa: std.mem.Allocator,
    io: Io,
    env: ?*const EnvMap,
    argv: []const []const u8,
    diag: *Diagnostic,
) ![]const u8 {
    var child = std.process.spawn(io, .{
        .argv = argv,
        .environ_map = env,
        .stdin = .ignore,
        .stdout = .pipe,
        // Captured, not discarded — see `Diagnostic`.
        .stderr = .pipe,
    }) catch |err| {
        // The spawn's own error name, kept: "zig not found" and "zig found but
        // could not be started" are different problems with different fixes,
        // and collapsing them sent a reader looking for a missing toolchain
        // that was in fact installed.
        diag.* = .{
            .allocator = gpa,
            .message = std.fmt.allocPrint(gpa, "could not run {s}: {s}", .{ argv[0], @errorName(err) }) catch "",
        };
        return Error.ZigMissing;
    };

    const out = try drain(gpa, io, child.stdout);
    errdefer gpa.free(out);
    const err_text = try drain(gpa, io, child.stderr);
    errdefer gpa.free(err_text);

    const term = child.wait(io) catch {
        diag.* = .{ .allocator = gpa, .message = err_text };
        gpa.free(out);
        return Error.FetchFailed;
    };
    switch (term) {
        .exited => |code| if (code == 0) {
            gpa.free(err_text);
            return out;
        },
        else => {},
    }
    diag.* = .{ .allocator = gpa, .message = err_text };
    gpa.free(out);
    return Error.FetchFailed;
}

fn drain(gpa: std.mem.Allocator, io: Io, file: ?std.Io.File) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    if (file) |f| {
        var buf: [64 * 1024]u8 = undefined;
        var reader = f.reader(io, &buf);
        while (true) {
            const chunk = reader.interface.peekGreedy(1) catch break;
            try out.appendSlice(gpa, chunk);
            reader.interface.toss(chunk.len);
        }
    }
    return out.toOwnedSlice(gpa);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn tagsOf(comptime names: []const []const u8) [names.len]vcs.Ref {
    var out: [names.len]vcs.Ref = undefined;
    for (names, 0..) |n, i| out[i] = .{ .name = n, .sha = "deadbeef", .kind = .tag };
    return out;
}

test "the highest tag satisfying the constraint wins" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const refs = tagsOf(&.{ "v0.1.0", "v0.1.9", "v0.2.0", "v1.0.0" });

    // `^0.1.0` stops at the minor boundary while 0.x is in force, which is
    // Composer's caret and npm's: for a 0.x release the MINOR is the breaking
    // digit.
    try testing.expectEqualStrings("v0.1.9", (try pick(a, &refs, "^0.1.0")).name);
    try testing.expectEqualStrings("v1.0.0", (try pick(a, &refs, "*")).name);
    try testing.expectEqualStrings("v0.2.0", (try pick(a, &refs, "~0.2")).name);
    try testing.expectEqualStrings("v0.1.0", (try pick(a, &refs, "0.1.0")).name);
}

test "a branch is never the answer to a version constraint" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const refs = [_]vcs.Ref{
        .{ .name = "main", .sha = "aaa", .kind = .branch },
        .{ .name = "v1.0.0", .sha = "bbb", .kind = .tag },
    };
    try testing.expectEqualStrings("v1.0.0", (try pick(a, &refs, "*")).name);

    const only_branches = [_]vcs.Ref{.{ .name = "main", .sha = "aaa", .kind = .branch }};
    try testing.expectError(Error.NoTags, pick(a, &only_branches, "*"));
}

test "no tag matching is a different answer from no tag at all" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const refs = tagsOf(&.{ "v1.0.0", "v1.1.0" });
    try testing.expectError(Error.NoMatchingTag, pick(a, &refs, "^2.0"));
    try testing.expectError(Error.NoTags, pick(a, &.{}, "^1.0"));
    try testing.expectError(Error.BadConstraint, pick(a, &refs, "^^^"));
}

test "a tag that is not a version is skipped, not guessed at" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // `latest` and `release` are tags people really push; neither is a version,
    // and a resolver that mapped them onto one would pin to whatever they point
    // at today.
    const refs = tagsOf(&.{ "latest", "release", "v0.3.0" });
    try testing.expectEqualStrings("v0.3.0", (try pick(a, &refs, "*")).name);
}

test "the pinned URL is the spelling zig fetch --save writes" {
    const url = try pinnedUrl(testing.allocator, "https://github.com/AlfaCode-Team/hkm-string", "v0.1.0", "e17e34f");
    defer testing.allocator.free(url);
    try testing.expectEqualStrings("git+https://github.com/AlfaCode-Team/hkm-string?ref=v0.1.0#e17e34f", url);

    // A `.git` suffix and a trailing slash are both dropped: `zig fetch --save`
    // wrote the bare project URL, and two spellings of one source would hash
    // the same and diff differently.
    const suffixed = try pinnedUrl(testing.allocator, "https://github.com/a/b.git/", "main", "abc");
    defer testing.allocator.free(suffixed);
    try testing.expectEqualStrings("git+https://github.com/a/b?ref=main#abc", suffixed);
}

test "the toolchain is asked for its own version" {
    // Shells out on purpose: `$ZIG` resolution and the spawn path are what this
    // covers, and both have exactly one way to be wrong.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // `null` INHERITS this process's environment, which is what a test wants:
    // an empty map would be an empty environment, and spawning `zig` with no
    // `HOME` fails for reasons that have nothing to do with the code here.
    const v = version(testing.allocator, io, null) catch |err| {
        // A machine with no Zig is a legitimate place to run the OTHER tests.
        try testing.expectEqual(Error.ZigMissing, err);
        return;
    };
    defer testing.allocator.free(v);
    try testing.expect(v.len > 0);
    try testing.expect(std.ascii.isDigit(v[0]));
}

test "a tool that is not there is named, and says so once" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var env: EnvMap = .init(a);
    env.put("ZIG", "definitely-not-a-program-on-this-machine") catch {};
    _ = &env;
    try testing.expectEqualStrings("definitely-not-a-program-on-this-machine", exeName(&env));
    try testing.expectError(Error.ZigMissing, version(testing.allocator, io, &env));
}
