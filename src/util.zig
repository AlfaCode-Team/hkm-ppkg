//! The small filesystem and string helpers this package needs.
//!
//! Deliberately narrow. Everything here is a pure function over `std`, with no
//! knowledge of packages, so it is the one file a reader can skip. It exists
//! rather than being pulled from a host application's utility module because
//! that would make this repository unusable on its own — the point of it being
//! a repository.

const std = @import("std");

const Io = std.Io;
const Dir = std.Io.Dir;
const EnvMap = std.process.Environ.Map;

// ── writing ───────────────────────────────────────────────────────────────────

/// Write a file by staging and renaming, so a reader sees either the previous
/// file or the new one and never a half-written one.
///
/// Every generated artefact goes through here. A truncated `autoload_static.php`
/// is not a file with a mistake in it — it is a parse error at the top of every
/// request the application serves, and the process that wrote it has already
/// exited by the time anyone sees that.
pub fn writeFileAtomic(io: Io, path: []const u8, data: []const u8) !void {
    // The temp name carries the pid, so two processes writing the same target
    // cannot land on one another's staging file — one would otherwise rename a
    // half-written copy over the target the other was still filling.
    const pid: u32 = switch (@import("builtin").os.tag) {
        // A constant here would have made the comment above FALSE on Windows:
        // every process would stage through `<path>.pkg-tmp.0`, which is
        // precisely the collision the pid is in the name to prevent.
        .windows => std.os.windows.GetCurrentProcessId(),
        .linux => @bitCast(std.os.linux.getpid()),
        else => @bitCast(std.c.getpid()),
    };
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp = std.fmt.bufPrint(&buf, "{s}.pkg-tmp.{d}", .{ path, pid }) catch {
        // No room for the suffix — a direct write still beats not writing.
        return Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
    };

    // The TARGET's permissions, before it is replaced. A rename gives the
    // target the staging file's mode, so without this every atomic rewrite
    // widens a restricted file to the default — and the files this writes
    // include `auth.json`, which holds tokens, and `$COMPOSER_HOME/config.json`,
    // which Composer and ppkg both CREATE at 0600. MEASURED: `ppkg config
    // --global vendor-dir x` twice left the second copy -rw-r--r--, where
    // Composer's was -rw------- both times.
    const keep: ?std.Io.File.Permissions = blk: {
        const st = Dir.cwd().statFile(io, path, .{}) catch break :blk null;
        break :blk st.permissions;
    };

    try Dir.cwd().writeFile(io, .{ .sub_path = tmp, .data = data });
    if (keep) |perms| {
        const f = Dir.cwd().openFile(io, tmp, .{ .mode = .read_only }) catch null;
        if (f) |file| {
            defer file.close(io);
            // Best effort: a filesystem that cannot carry the mode (and
            // Windows, where it means something else) is not a reason to
            // refuse the write.
            file.setPermissions(io, perms) catch {};
        }
    }
    Dir.cwd().rename(tmp, Dir.cwd(), path, io) catch |e| {
        Dir.cwd().deleteFile(io, tmp) catch {};
        return e;
    };
}

/// Write only if the file's content would change; report whether it did.
///
/// Composer's `Filesystem::filePutContentsIfModified`, and it is not an
/// optimisation. Rewriting a byte-identical `autoload_static.php` bumps its
/// mtime, which invalidates the opcache entry for a file whose contents did
/// not move — and every build system that decides what to rebuild by stat'ing
/// a tree sees a change that did not happen.
pub fn writeFileIfModified(
    allocator: std.mem.Allocator,
    io: Io,
    path: []const u8,
    data: []const u8,
) !bool {
    if (Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024 * 1024)) catch null) |existing| {
        if (std.mem.eql(u8, existing, data)) return false;
    }
    try writeFileAtomic(io, path, data);
    return true;
}

/// Make a path executable (0755). Best-effort, and a no-op on Windows: a
/// `vendor/bin` proxy that could not be chmod'd is worth reporting at the point
/// it fails to run, not worth failing an otherwise complete install.
pub fn chmodExec(io: Io, path: []const u8) void {
    if (@import("builtin").os.tag == .windows) return;
    const f = Dir.cwd().openFile(io, path, .{}) catch return;
    defer f.close(io);
    f.setPermissions(io, @fromBackingInt(@intCast(0o755))) catch {};
}

// ── paths ─────────────────────────────────────────────────────────────────────

/// Drop trailing separators, keeping a bare root intact.
pub fn trimSlash(path: []const u8) []const u8 {
    var p = path;
    while (p.len > 1 and (p[p.len - 1] == '/' or p[p.len - 1] == '\\')) p = p[0 .. p.len - 1];
    return p;
}

/// Drop leading "./" segments so joined absolute paths stay clean.
pub fn stripDotSlash(path: []const u8) []const u8 {
    var p = path;
    while (p.len >= 2 and p[0] == '.' and (p[1] == '/' or p[1] == '\\')) p = p[2..];
    return p;
}

/// Parent directory of a path (null when there is no separator).
pub fn parentOf(path: ?[]const u8) ?[]const u8 {
    const p = path orelse return null;
    const t = trimSlash(p);
    const idx = std.mem.lastIndexOfScalar(u8, t, '/') orelse return null;
    if (idx == 0) return "/";
    return t[0..idx];
}

/// Absolutise a path against `PWD`.
///
/// `PWD` rather than the process cwd because the paths this resolves are the
/// ones a user typed at a shell prompt, and a shell that followed a symlink
/// into the tree reports the path the user walked, not the one `getcwd`
/// resolves it to. An install writing the resolved form records a
/// `install-path` the user cannot recognise in their own `installed.json`.
pub fn absPath(allocator: std.mem.Allocator, env: *EnvMap, raw: []const u8) ![]const u8 {
    const path = stripDotSlash(raw);
    if (path.len > 0 and (path[0] == '/' or path[0] == '\\')) return path;
    const pwd = env.get("PWD") orelse return path;
    if (pwd.len == 0) return path;
    if (path.len == 0 or std.mem.eql(u8, path, ".")) return pwd;
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ pwd, path });
}

/// Whether an environment variable is set to something meaning "yes".
///
/// Accepts 1 / true / yes / on, case-insensitively. Anything else — unset, an
/// empty value, or "0" — is false. One definition, so a toggle cannot read as
/// enabled to one part of the package and disabled to another.
pub fn envIsTruthyIn(env: *EnvMap, key: []const u8) bool {
    const raw = env.get(key) orelse return false;
    const v = std.mem.trim(u8, raw, " \t\r\n");
    for ([_][]const u8{ "1", "true", "yes", "on" }) |t| {
        if (std.ascii.eqlIgnoreCase(v, t)) return true;
    }
    return false;
}

// ── probes ────────────────────────────────────────────────────────────────────

/// True if `path` is accessible (relative to the process cwd).
pub fn fileExists(io: Io, path: []const u8) bool {
    Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// True if `path` opens as a directory under `dir`.
pub fn dirExists(dir: Dir, io: Io, path: []const u8) bool {
    var d = dir.openDir(io, path, .{}) catch return false;
    d.close(io);
    return true;
}

// ── lists ─────────────────────────────────────────────────────────────────────

/// Join a string list with ", " for display.
pub fn joinList(allocator: std.mem.Allocator, items: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (items, 0..) |it, i| {
        if (i > 0) try out.appendSlice(allocator, ", ");
        try out.appendSlice(allocator, it);
    }
    return out.toOwnedSlice(allocator);
}

/// Is `needle` one of `haystack`?
pub fn contains(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |h| {
        if (std.mem.eql(u8, h, needle)) return true;
    }
    return false;
}

// ── tests ─────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "trimSlash keeps a bare root but drops trailing separators" {
    try testing.expectEqualStrings("/a/b", trimSlash("/a/b/"));
    try testing.expectEqualStrings("/a/b", trimSlash("/a/b///"));
    try testing.expectEqualStrings("/", trimSlash("/"));
    try testing.expectEqualStrings("", trimSlash(""));
}

test "parentOf stops at the root rather than returning an empty path" {
    try testing.expectEqualStrings("/a", parentOf("/a/b").?);
    try testing.expectEqualStrings("/", parentOf("/a").?);
    try testing.expect(parentOf("relative") == null);
    try testing.expect(parentOf(null) == null);
}

test "stripDotSlash removes every leading ./" {
    try testing.expectEqualStrings("a/b", stripDotSlash("./a/b"));
    try testing.expectEqualStrings("a/b", stripDotSlash("././a/b"));
    try testing.expectEqualStrings("/a", stripDotSlash("/a"));
}

test "joinList renders an empty list as an empty string" {
    const a = testing.allocator;
    const empty = try joinList(a, &.{});
    defer a.free(empty);
    try testing.expectEqualStrings("", empty);

    const three = try joinList(a, &.{ "x", "y", "z" });
    defer a.free(three);
    try testing.expectEqualStrings("x, y, z", three);
}

/// A unix timestamp as the lock spells a date: RFC 3339, always in UTC.
///
/// Composer builds the `DateTimeImmutable` with an explicit UTC zone, so the
/// offset in a lock is `+00:00` regardless of where the commit was authored or
/// which machine is writing the lock. Formatting in local time produced a lock
/// that differed from Composer's by exactly the writer's offset — the kind of
/// difference that shows up as a spurious diff on a colleague's machine.
pub fn utcRfc3339(allocator: std.mem.Allocator, epoch: i64) ![]const u8 {
    const day_seconds = @rem(epoch, std.time.s_per_day);
    const days = @divFloor(epoch, std.time.s_per_day);
    const secs: u17 = @intCast(if (day_seconds < 0) day_seconds + std.time.s_per_day else day_seconds);
    const epoch_day: std.time.epoch.EpochDay = .{
        .day = @intCast(if (day_seconds < 0) days - 1 else days),
    };

    const year_day = epoch_day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_secs: std.time.epoch.DaySeconds = .{ .secs = secs };

    return std.fmt.allocPrint(allocator, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}+00:00", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        day_secs.getHoursIntoDay(),
        day_secs.getMinutesIntoHour(),
        day_secs.getSecondsIntoMinute(),
    });
}

/// A `path` repository's `url`, resolved against the project root.
///
/// `std.fs.path.join` is NOT enough on its own: handed an absolute url it
/// produces `<root>/<abs>`, a path that exists nowhere, and a path repository
/// that resolves to nothing does not fail — it silently contributes no
/// candidate, and the package is then served by whatever else is in the pool.
/// Composer accepts an absolute `url` (`Platform::expandPath` runs first and
/// `realpath` follows), so a project that writes one must not quietly resolve
/// against packagist here.
///
/// This is the FILESYSTEM question. `options.relative`'s default answers a
/// different one — what Composer's own `Filesystem::isAbsolutePath` says about
/// the url it is going to hash — and the two must not be merged.
pub fn resolveRepoPath(
    allocator: std.mem.Allocator,
    root_dir: []const u8,
    url: []const u8,
) ![]const u8 {
    if (std.fs.path.isAbsolute(url)) return allocator.dupe(u8, url);
    return std.fs.path.join(allocator, &.{ root_dir, url });
}

test "an absolute path repository url is not joined onto the project root" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try std.testing.expectEqualStrings(
        "/srv/libs/acme",
        try resolveRepoPath(a, "/home/project", "/srv/libs/acme"),
    );
    try std.testing.expectEqualStrings(
        "/home/project/libs/acme",
        try resolveRepoPath(a, "/home/project", "libs/acme"),
    );
}
