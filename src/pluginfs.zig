//! The plugin runtime, embedded — `host.php`, `ppkg.php` and the whole shim.
//!
//! ## Why these are embedded and extracted rather than read from disk
//!
//! `preflight.php` goes to PHP on stdin, because it is one self-contained
//! script. The host cannot: it `require`s `ppkg.php`, and the shim resolves
//! through an autoloader that maps `Composer\…` onto `__DIR__ . '/shim/…'`.
//! That needs real files in a real directory tree.
//!
//! A released `ppkg` is ONE binary. Reading these from `src/res/plugin/` works
//! only in a checkout of this repository, which is how the bridge tests run and
//! is exactly why the gap survived: every test passed, and an installed binary
//! had no host at all. So the files ride in the executable and are written into
//! the cache on first use.
//!
//! ## Why the directory is named by a content hash
//!
//! `plugin-runtime/<hash>/` where the hash covers every embedded file's path
//! AND body. Two ppkg versions on one machine then keep separate trees, an
//! upgrade cannot leave a half-old shim behind, and the extraction is skipped
//! whenever the tree is already complete. A fixed directory name would mean a
//! stale shim after an upgrade — a plugin talking to the previous version's API
//! surface, which is the failure the manifest exists to prevent.

const std = @import("std");

const Io = std.Io;
const Dir = std.Io.Dir;

/// One file of the plugin runtime, at the path it must be written to.
pub const File = struct {
    path: []const u8,
    body: []const u8,
};

/// Every file the host needs at run time.
///
/// `preflight.php` is NOT here: it is piped to the interpreter and never lands
/// on disk. `manifest.php` is not here either — it is a development tool that
/// regenerates `shim-manifest.json`, and shipping it would put a code generator
/// in a user's cache.
///
/// Kept in sync by a test rather than by hand: see "every shim file is embedded"
/// at the foot of this file, which walks the source tree and fails on a file
/// this list does not name.
pub const files = [_]File{
    .{ .path = "host.php", .body = @embedFile("res/plugin/host.php") },
    .{ .path = "ppkg.php", .body = @embedFile("res/plugin/ppkg.php") },
    .{ .path = "shim/Composer/Composer.php", .body = @embedFile("res/plugin/shim/Composer/Composer.php") },
    .{ .path = "shim/Composer/Config.php", .body = @embedFile("res/plugin/shim/Composer/Config.php") },
    .{ .path = "shim/Composer/EventDispatcher/Event.php", .body = @embedFile("res/plugin/shim/Composer/EventDispatcher/Event.php") },
    .{ .path = "shim/Composer/EventDispatcher/EventDispatcher.php", .body = @embedFile("res/plugin/shim/Composer/EventDispatcher/EventDispatcher.php") },
    .{ .path = "shim/Composer/EventDispatcher/EventSubscriberInterface.php", .body = @embedFile("res/plugin/shim/Composer/EventDispatcher/EventSubscriberInterface.php") },
    .{ .path = "shim/Composer/IO/IOInterface.php", .body = @embedFile("res/plugin/shim/Composer/IO/IOInterface.php") },
    .{ .path = "shim/Composer/IO/PpkgIO.php", .body = @embedFile("res/plugin/shim/Composer/IO/PpkgIO.php") },
    .{ .path = "shim/Composer/Installer/InstallationManager.php", .body = @embedFile("res/plugin/shim/Composer/Installer/InstallationManager.php") },
    .{ .path = "shim/Composer/Installer/InstallerInterface.php", .body = @embedFile("res/plugin/shim/Composer/Installer/InstallerInterface.php") },
    .{ .path = "shim/Composer/Installer/PackageEvents.php", .body = @embedFile("res/plugin/shim/Composer/Installer/PackageEvents.php") },
    .{ .path = "shim/Composer/Package/AliasPackage.php", .body = @embedFile("res/plugin/shim/Composer/Package/AliasPackage.php") },
    .{ .path = "shim/Composer/Package/BasePackage.php", .body = @embedFile("res/plugin/shim/Composer/Package/BasePackage.php") },
    .{ .path = "shim/Composer/Package/CompletePackage.php", .body = @embedFile("res/plugin/shim/Composer/Package/CompletePackage.php") },
    .{ .path = "shim/Composer/Package/CompletePackageInterface.php", .body = @embedFile("res/plugin/shim/Composer/Package/CompletePackageInterface.php") },
    .{ .path = "shim/Composer/Package/Link.php", .body = @embedFile("res/plugin/shim/Composer/Package/Link.php") },
    .{ .path = "shim/Composer/Package/Package.php", .body = @embedFile("res/plugin/shim/Composer/Package/Package.php") },
    .{ .path = "shim/Composer/Package/PackageInterface.php", .body = @embedFile("res/plugin/shim/Composer/Package/PackageInterface.php") },
    .{ .path = "shim/Composer/Package/RootPackage.php", .body = @embedFile("res/plugin/shim/Composer/Package/RootPackage.php") },
    .{ .path = "shim/Composer/Package/RootPackageInterface.php", .body = @embedFile("res/plugin/shim/Composer/Package/RootPackageInterface.php") },
    .{ .path = "shim/Composer/Package/Version/VersionParser.php", .body = @embedFile("res/plugin/shim/Composer/Package/Version/VersionParser.php") },
    .{ .path = "shim/Composer/PartialComposer.php", .body = @embedFile("res/plugin/shim/Composer/PartialComposer.php") },
    .{ .path = "shim/Composer/Plugin/PluginEvents.php", .body = @embedFile("res/plugin/shim/Composer/Plugin/PluginEvents.php") },
    .{ .path = "shim/Composer/Plugin/PluginInterface.php", .body = @embedFile("res/plugin/shim/Composer/Plugin/PluginInterface.php") },
    .{ .path = "shim/Composer/Repository/InstalledRepository.php", .body = @embedFile("res/plugin/shim/Composer/Repository/InstalledRepository.php") },
    .{ .path = "shim/Composer/Repository/InstalledRepositoryInterface.php", .body = @embedFile("res/plugin/shim/Composer/Repository/InstalledRepositoryInterface.php") },
    .{ .path = "shim/Composer/Repository/RepositoryInterface.php", .body = @embedFile("res/plugin/shim/Composer/Repository/RepositoryInterface.php") },
    .{ .path = "shim/Composer/Repository/RepositoryManager.php", .body = @embedFile("res/plugin/shim/Composer/Repository/RepositoryManager.php") },
    .{ .path = "shim/Composer/Repository/WritableRepositoryInterface.php", .body = @embedFile("res/plugin/shim/Composer/Repository/WritableRepositoryInterface.php") },
    .{ .path = "shim/Composer/Script/Event.php", .body = @embedFile("res/plugin/shim/Composer/Script/Event.php") },
    .{ .path = "shim/Composer/Script/ScriptEvents.php", .body = @embedFile("res/plugin/shim/Composer/Script/ScriptEvents.php") },
    .{ .path = "shim/Composer/Semver/Constraint/Bound.php", .body = @embedFile("res/plugin/shim/Composer/Semver/Constraint/Bound.php") },
    .{ .path = "shim/Composer/Semver/Constraint/Constraint.php", .body = @embedFile("res/plugin/shim/Composer/Semver/Constraint/Constraint.php") },
    .{ .path = "shim/Composer/Semver/Constraint/ConstraintInterface.php", .body = @embedFile("res/plugin/shim/Composer/Semver/Constraint/ConstraintInterface.php") },
    .{ .path = "shim/Composer/Semver/Constraint/MatchAllConstraint.php", .body = @embedFile("res/plugin/shim/Composer/Semver/Constraint/MatchAllConstraint.php") },
    .{ .path = "shim/Composer/Semver/Constraint/MatchNoneConstraint.php", .body = @embedFile("res/plugin/shim/Composer/Semver/Constraint/MatchNoneConstraint.php") },
    .{ .path = "shim/Composer/Semver/Constraint/MultiConstraint.php", .body = @embedFile("res/plugin/shim/Composer/Semver/Constraint/MultiConstraint.php") },
    .{ .path = "shim/Composer/Semver/Constraint/PpkgConstraint.php", .body = @embedFile("res/plugin/shim/Composer/Semver/Constraint/PpkgConstraint.php") },
    .{ .path = "shim/Composer/Semver/Constraint/PpkgParsedConstraint.php", .body = @embedFile("res/plugin/shim/Composer/Semver/Constraint/PpkgParsedConstraint.php") },
    .{ .path = "shim/Composer/Semver/Intervals.php", .body = @embedFile("res/plugin/shim/Composer/Semver/Intervals.php") },
    .{ .path = "shim/Composer/Semver/VersionParser.php", .body = @embedFile("res/plugin/shim/Composer/Semver/VersionParser.php") },
    .{ .path = "shim/Composer/Util/Filesystem.php", .body = @embedFile("res/plugin/shim/Composer/Util/Filesystem.php") },
    .{ .path = "shim/Composer/Util/ProcessExecutor.php", .body = @embedFile("res/plugin/shim/Composer/Util/ProcessExecutor.php") },
};

var digest_cache: ?[16]u8 = null;

/// The content hash of every embedded file.
///
/// Paths are hashed as well as bodies, so that MOVING a shim class changes the
/// directory name. A hash over bodies alone would let a rename reuse a tree in
/// which the old path is still present.
///
/// Computed at RUN time and memoised, not at compile time: these files are half
/// a megabyte, and hashing them in the comptime interpreter needs a branch
/// quota in the hundreds of millions and makes every build pay for it. At run
/// time it is one pass over memory already in the binary, and only on a project
/// that has a plugin to run.
pub fn digest() [16]u8 {
    if (digest_cache) |d| return d;
    var h = std.crypto.hash.Blake3.init(.{});
    for (files) |f| {
        h.update(f.path);
        h.update("\x00");
        h.update(f.body);
        h.update("\x00");
    }
    var out: [16]u8 = undefined;
    h.final(&out);
    digest_cache = out;
    return out;
}

/// `plugin-runtime/<hash>` — the directory this build's runtime is written to,
/// relative to whichever root the caller passes.
pub fn dirName(allocator: std.mem.Allocator) ![]const u8 {
    const d = digest();
    return std.fmt.allocPrint(allocator, "plugin-runtime/{x}", .{&d});
}

/// Write the runtime under `root` and return the path of `host.php`.
///
/// Idempotent: a tree whose marker file is already present is left alone, so
/// the usual cost of this on an install is one `openFile` that succeeds.
///
/// The marker is written LAST and holds the hash. A run interrupted part way
/// through extraction therefore leaves no marker, and the next run rewrites
/// everything rather than running a host against half a shim.
pub fn extract(allocator: std.mem.Allocator, io: Io, root: []const u8) ![]const u8 {
    const base = try std.fs.path.join(allocator, &.{ root, try dirName(allocator) });
    const host = try std.fs.path.join(allocator, &.{ base, "host.php" });
    const marker = try std.fs.path.join(allocator, &.{ base, ".complete" });

    if (Dir.cwd().openFile(io, marker, .{})) |f| {
        f.close(io);
        return host;
    } else |_| {}

    for (files) |f| {
        const dest = try std.fs.path.join(allocator, &.{ base, f.path });
        if (std.fs.path.dirname(dest)) |parent| try Dir.cwd().createDirPath(io, parent);
        try writeExact(io, dest, f.body);
    }
    try writeExact(io, marker, &std.fmt.bytesToHex(digest(), .lower));
    return host;
}

fn writeExact(io: Io, path: []const u8, body: []const u8) !void {
    var f = try Dir.cwd().createFile(io, path, .{});
    defer f.close(io);
    var buf: [8192]u8 = undefined;
    var w = f.writerStreaming(io, &buf);
    try w.interface.writeAll(body);
    try w.interface.flush();
}

// ── tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "every php file of the plugin runtime is embedded" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // Walks the SOURCE tree, so adding a shim class without listing it here
    // fails the suite instead of producing a binary whose host cannot load it.
    // `preflight.php` and `manifest.php` are excluded by name above; both are
    // asserted to be absent so that the exclusion stays deliberate.
    var dir = try Dir.cwd().openDir(io, "src/res/plugin", .{ .iterate = true });
    defer dir.close(io);

    var walker = try dir.walk(a);
    var seen: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.path, ".php")) continue;
        const rel = try a.dupe(u8, entry.path);
        std.mem.replaceScalar(u8, rel, std.fs.path.sep, '/');
        if (std.mem.eql(u8, rel, "preflight.php") or std.mem.eql(u8, rel, "manifest.php")) continue;

        var found = false;
        for (files) |f| {
            if (std.mem.eql(u8, f.path, rel)) {
                found = true;
                break;
            }
        }
        if (!found) {
            std.debug.print("src/res/plugin/{s} is not in pluginfs.files\n", .{rel});
            return error.UnembeddedPluginFile;
        }
        seen += 1;
    }
    try testing.expectEqual(files.len, seen);
}

test "extraction is idempotent and lands a loadable tree" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });

    const host = try extract(a, io, base);
    try testing.expect(std.mem.endsWith(u8, host, "host.php"));

    // The two files the host loads by path rather than through a class name.
    const ppkg_php = try std.fs.path.join(a, &.{ std.fs.path.dirname(host).?, "ppkg.php" });
    const composer = try std.fs.path.join(a, &.{ std.fs.path.dirname(host).?, "shim/Composer/Composer.php" });
    for ([_][]const u8{ host, ppkg_php, composer }) |p| {
        const f = try Dir.cwd().openFile(io, p, .{});
        f.close(io);
    }

    // A second call must not rewrite: proved by deleting a file the marker
    // claims is there and showing extraction leaves it deleted. That is the
    // behaviour the marker buys, and the reason it is written last.
    try Dir.cwd().deleteFile(io, composer);
    _ = try extract(a, io, base);
    try testing.expectError(error.FileNotFound, Dir.cwd().openFile(io, composer, .{}));
}

test "every bridge method the plugin runtime calls has a handler" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // The defect this exists for: the shim called `config.all`,
    // `process.execute`, `semver.normalize`, `semver.normalizeBranch` and
    // `semver.stability`, and `bridge.zig` answered none of them. Each had a
    // real PHP body, so `manifest.php` counted the method as SUPPORTED and the
    // preflight approved a plugin that used it — which then died mid-run with
    // "ppkg's bridge has no handler for …". Nothing in the suite compared the
    // two sides, because each side was correct on its own.
    const bridge_src = try Dir.cwd().readFileAlloc(io, "src/bridge.zig", a, .limited(1 << 20));

    // `host.*` is answered by the loop rather than by `dispatch`, so both
    // spellings count as a handler.
    var missing: std.ArrayList([]const u8) = .empty;
    var checked: usize = 0;

    for (files) |f| {
        if (!std.mem.endsWith(u8, f.path, ".php")) continue;
        var rest = f.body;
        while (std.mem.indexOf(u8, rest, "->call('")) |at| {
            rest = rest[at + "->call('".len ..];
            const end = std.mem.indexOfScalar(u8, rest, '\'') orelse break;
            const method = rest[0..end];
            rest = rest[end..];
            checked += 1;

            const quoted = try std.fmt.allocPrint(a, "\"{s}\"", .{method});
            if (std.mem.indexOf(u8, bridge_src, quoted) == null) {
                try missing.append(a, try a.dupe(u8, method));
            }
        }
    }

    try testing.expect(checked > 0);
    if (missing.items.len > 0) {
        for (missing.items) |m| {
            std.debug.print("the plugin runtime calls bridge method \"{s}\", which src/bridge.zig does not name\n", .{m});
        }
        return error.UnhandledBridgeMethod;
    }
}
