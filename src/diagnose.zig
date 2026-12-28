//! `diagnose` — is this machine able to do the work, and is this project in a
//! state where the work would mean anything.
//!
//! ## What this is for
//!
//! Every other command answers a question about a project. This one answers a
//! question about the SITUATION, and it exists because the failures it catches
//! are the ones that present as something else:
//!
//!   * no `git` on the PATH — every `vcs` repository "could not be read", which
//!     reads as a network problem;
//!   * an unwritable cache — every install re-downloads everything, silently,
//!     forever;
//!   * a `composer.lock` that does not match `composer.json` — `install`
//!     faithfully builds a tree for requirements that are no longer declared;
//!   * no credential for a declared private host — a 404 that reads as "no such
//!     package".
//!
//! Each of those is a one-line check. Together they are the difference between
//! a support conversation and a self-service answer.
//!
//! ## The rule about exit codes
//!
//! A FAILED check exits non-zero; a warning does not. `diagnose` is a thing CI
//! runs, and a check that turns a passing build red for "your php is 8.4 and
//! the project wants 8.2 or later" would be turned off within a week.

const std = @import("std");
const rootfile = @import("rootfile.zig");
const manifest = @import("manifest.zig");
const lockfile = @import("lock.zig");
const contenthash = @import("contenthash.zig");
const platform = @import("platform.zig");
const fetch = @import("fetch.zig");
const git = @import("git.zig");
const auth = @import("auth.zig");
const layout = @import("layout.zig");
const util = @import("util.zig");
const prompt = @import("report.zig");

const Io = std.Io;
const Dir = std.Io.Dir;
const EnvMap = std.process.Environ.Map;

pub const Level = enum { ok, warn, fail };

pub const Check = struct {
    name: []const u8,
    level: Level,
    detail: []const u8,
};

pub const Options = struct {
    /// Skip the one check that needs the network.
    offline: bool = false,
};

pub fn run(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    opts: Options,
) !u8 {
    prompt.intro("ppkg diagnose");

    var checks: std.ArrayList(Check) = .empty;

    try checks.append(allocator, gitCheck(allocator, io, env));
    try checks.append(allocator, phpCheck(allocator, io, env));

    const declared = try manifest.readRoot(allocator, io, env, root_dir);
    try checks.append(allocator, manifestCheck(allocator, env, declared));

    // Only when the project actually declares one. Reporting a missing `hg` to
    // a project that has never mentioned Mercurial is noise, and noise is what
    // makes a diagnostic get skimmed.
    if (declared) |root| {
        if (declaresKind(root, .hg)) try checks.append(allocator, toolCheck(
            allocator,
            io,
            env,
            "hg",
            &.{ "hg", "--version" },
            "Mercurial",
            "this project declares an hg repository, and every package only it publishes will be missing from the resolve",
        ));
        if (declaresKind(root, .svn)) try checks.append(allocator, toolCheck(
            allocator,
            io,
            env,
            "svn",
            &.{ "svn", "--version", "--quiet" },
            "",
            "this project declares an svn repository, and every package only it publishes will be missing from the resolve",
        ));
    }

    const cache_dir = try fetch.cacheRoot(allocator, env, root_dir);
    try checks.append(allocator, cacheCheck(allocator, io, cache_dir));

    if (declared) |root| {
        try checks.append(allocator, try lockCheck(allocator, io, env, root_dir));
        try checks.append(allocator, try vendorCheck(allocator, io, env, root_dir, root));
        try checks.append(allocator, platformCheck(allocator, io, env, root));
        try checks.append(allocator, credentialCheck(allocator, io, env, root_dir, root));
    }

    // A check that was not run SAYS so. It used to be omitted outright under
    // `--offline`, which left the screen looking as though packagist had been
    // reached and found healthy. Composer prints the line too — `Checking http
    // connectivity to packagist: SKIP Network is disabled by
    // COMPOSER_DISABLE_NETWORK.` — and counts it as neither a pass nor a
    // failure, which is why this is an `.ok` item rather than a warning: the
    // operator asked for it, and the exit status must not change.
    if (opts.offline) {
        try checks.append(allocator, .{
            .name = "packagist",
            .level = .ok,
            .detail = "not checked — `--offline`",
        });
    } else if (fetch.network_disabled) {
        try checks.append(allocator, .{
            .name = "packagist",
            .level = .ok,
            .detail = "not checked — COMPOSER_DISABLE_NETWORK is set",
        });
    } else {
        try checks.append(allocator, reachabilityCheck(allocator, io));
    }

    var failed: usize = 0;
    var warned: usize = 0;
    for (checks.items) |c| {
        switch (c.level) {
            .ok => prompt.item(c.name, c.detail),
            .warn => {
                warned += 1;
                prompt.warn(try std.fmt.allocPrint(allocator, "{s}: {s}", .{ c.name, c.detail }));
            },
            .fail => {
                failed += 1;
                prompt.err(try std.fmt.allocPrint(allocator, "{s}: {s}", .{ c.name, c.detail }));
            },
        }
    }

    prompt.blank();
    if (failed > 0) {
        prompt.outro(try std.fmt.allocPrint(
            allocator,
            "{d} check{s} failed, {d} warning{s}",
            .{ failed, plural(failed), warned, plural(warned) },
        ));
        return 1;
    }
    // A warning is a thing to look at, not a thing to stop a build for.
    prompt.ok("Everything this command can check is in order.");
    prompt.outro(if (warned == 0)
        "healthy"
    else
        try std.fmt.allocPrint(allocator, "healthy — {d} warning{s}", .{ warned, plural(warned) }));
    return 0;
}

fn plural(n: usize) []const u8 {
    return if (n == 1) "" else "s";
}

// ── the checks ────────────────────────────────────────────────────────────────

fn gitCheck(allocator: std.mem.Allocator, io: Io, env: *EnvMap) Check {
    const out = git.run(allocator, io, env, &.{ "git", "--version" }) catch {
        return .{
            .name = "git",
            .level = .fail,
            // Named precisely, because the symptom is a network-shaped error.
            .detail = "not on PATH. Every `vcs` repository will report as unreadable, and a source install cannot happen at all.",
        };
    };
    return .{ .name = "git", .level = .ok, .detail = std.mem.trim(u8, out, " \t\r\n") };
}

fn phpCheck(allocator: std.mem.Allocator, io: Io, env: *EnvMap) Check {
    const out = git.run(allocator, io, env, &.{ "php", "-r", "echo PHP_VERSION;" }) catch {
        return .{
            .name = "php",
            .level = .warn,
            // A warning, not a failure: installing and generating an autoloader
            // never runs PHP. Only `scripts`, `exec` and the platform check do.
            .detail = "not on PATH. Installing still works; `run-script`, `exec` and platform verification do not.",
        };
    };
    return .{ .name = "php", .level = .ok, .detail = std.mem.trim(u8, out, " \t\r\n") };
}

fn declaresKind(root: manifest.Manifest, kind: manifest.Repo.Kind) bool {
    for (root.repositories) |repo| {
        if (repo.kind == kind) return true;
    }
    return false;
}

/// Is a version-control tool this project needs actually here?
///
/// A FAILURE, not a warning: without it the repository is unreadable, and the
/// package it publishes silently falls through to whatever packagist has under
/// the same name — which is the exact outcome the whole compatibility gate
/// exists to prevent.
fn toolCheck(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    name: []const u8,
    argv: []const []const u8,
    expect: []const u8,
    consequence: []const u8,
) Check {
    const out = git.runTool(allocator, io, env, argv) catch {
        return .{
            .name = name,
            .level = .fail,
            .detail = std.fmt.allocPrint(allocator, "not on PATH — {s}.", .{consequence}) catch consequence,
        };
    };
    if (expect.len > 0 and std.mem.indexOf(u8, out, expect) == null) {
        return .{ .name = name, .level = .fail, .detail = "did not identify itself as expected." };
    }
    const line = std.mem.trim(u8, out, " \t\r\n");
    return .{
        .name = name,
        .level = .ok,
        .detail = if (line.len > 0) firstLine(line) else "present",
    };
}

fn firstLine(text: []const u8) []const u8 {
    const nl = std.mem.indexOfScalar(u8, text, '\n') orelse return text;
    return text[0..nl];
}

fn manifestCheck(allocator: std.mem.Allocator, env: ?*EnvMap, declared: ?manifest.Manifest) Check {
    // Named after the file actually looked for. A diagnostic that says
    // "composer.json: missing" to a project whose manifest is `composer-ci.json`
    // and present is the diagnostic sending the reader to look at the wrong
    // thing, which is worse than saying nothing.
    const name = rootfile.manifestName(env);
    const root = declared orelse return .{
        .name = name,
        .level = .fail,
        .detail = "missing or unparseable in this directory.",
    };
    if (root.name.len == 0) {
        return .{
            .name = name,
            .level = .warn,
            .detail = "has no \"name\". It installs, but it cannot be required by anything.",
        };
    }
    return .{
        .name = name,
        .level = .ok,
        .detail = allocator.dupe(u8, root.name) catch root.name,
    };
}

fn cacheCheck(allocator: std.mem.Allocator, io: Io, cache_dir: []const u8) Check {
    Dir.cwd().createDirPath(io, cache_dir) catch {
        return .{
            .name = "cache",
            .level = .warn,
            .detail = std.fmt.allocPrint(
                allocator,
                "{s} cannot be created. Every install will re-download everything.",
                .{cache_dir},
            ) catch cache_dir,
        };
    };

    // Writable, not merely present: a directory owned by root from a `sudo`
    // install is the case that produces an install which is slow forever and
    // never says why.
    const probe = std.fs.path.join(allocator, &.{ cache_dir, ".ppkg-write-probe" }) catch cache_dir;
    util.writeFileAtomic(io, probe, "") catch {
        return .{
            .name = "cache",
            .level = .warn,
            .detail = std.fmt.allocPrint(
                allocator,
                "{s} is not writable. Every install will re-download everything.",
                .{cache_dir},
            ) catch cache_dir,
        };
    };
    Dir.cwd().deleteFile(io, probe) catch {};

    return .{ .name = "cache", .level = .ok, .detail = cache_dir };
}

fn lockCheck(allocator: std.mem.Allocator, io: Io, env: *EnvMap, root_dir: []const u8) !Check {
    const mname = rootfile.manifestName(env);
    const lname = try rootfile.lockName(allocator, env);
    const lock_path = try rootfile.lockPath(allocator, env, root_dir);
    if (!util.fileExists(io, lock_path)) {
        return .{
            .name = lname,
            .level = .warn,
            .detail = "absent. `install` has nothing to build from; run `update` first.",
        };
    }

    const lock = try lockfile.read(allocator, io, env, root_dir);
    const json_path = try rootfile.manifestPath(allocator, env, root_dir);
    const source = Dir.cwd().readFileAlloc(io, json_path, allocator, .limited(8 * 1024 * 1024)) catch
        return .{
            .name = lname,
            .level = .warn,
            .detail = try std.fmt.allocPrint(allocator, "{s} could not be re-read to compare.", .{mname}),
        };

    const want = contenthash.of(allocator, source) catch
        return .{
            .name = lname,
            .level = .warn,
            .detail = try std.fmt.allocPrint(allocator, "{s} could not be hashed to compare.", .{mname}),
        };

    if (lock.content_hash.len > 0 and !std.mem.eql(u8, lock.content_hash, want)) {
        return .{
            .name = lname,
            .level = .warn,
            // Not a failure: an out-of-date lock still installs, and telling CI
            // to go red for it is a policy decision the project makes, not this
            // command.
            .detail = try std.fmt.allocPrint(
                allocator,
                "is out of date with {s}. `install` will build the OLD requirements; run `update`.",
                .{mname},
            ),
        };
    }
    return .{
        .name = lname,
        .level = .ok,
        .detail = try std.fmt.allocPrint(
            allocator,
            "{d} packages, current with {s}",
            .{ lock.packages.len, mname },
        ),
    };
}

fn vendorCheck(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    root: manifest.Manifest,
) !Check {
    const lay = try layout.resolve(allocator, env, root_dir, root);
    const autoload_path = try std.fs.path.join(allocator, &.{ lay.vendor, "autoload.php" });

    if (!util.fileExists(io, autoload_path)) {
        return .{
            .name = "vendor",
            .level = .warn,
            .detail = try std.fmt.allocPrint(
                allocator,
                "{s} has no autoload.php. Nothing that requires it will boot.",
                .{lay.label(allocator, lay.vendor)},
            ),
        };
    }
    return .{ .name = "vendor", .level = .ok, .detail = lay.label(allocator, lay.vendor) };
}

fn platformCheck(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root: manifest.Manifest,
) Check {
    const present = platform.detect(allocator, io, env, "php", root.config_platform) catch
        return .{
            .name = "platform",
            .level = .warn,
            .detail = "could not be inspected — no usable php on PATH.",
        };

    var unmet: std.ArrayList(u8) = .empty;
    var count: usize = 0;
    for (root.require) |dep| {
        if (!dep.isPlatform()) continue;
        switch (present.check(allocator, dep)) {
            // `unmodelled` means no interpreter answered — the php check above
            // has already reported that, and counting it again as an unmet
            // requirement would fail a machine nobody managed to inspect.
            .satisfied, .unmodelled, .ignored => continue,
            .missing, .conflict => {},
        }
        count += 1;
        if (count <= 4) {
            if (unmet.items.len > 0) unmet.appendSlice(allocator, ", ") catch {};
            unmet.appendSlice(allocator, dep.name) catch {};
        }
    }

    if (count == 0) return .{ .name = "platform", .level = .ok, .detail = "every declared php/ext requirement is met" };
    return .{
        .name = "platform",
        .level = .fail,
        .detail = std.fmt.allocPrint(allocator, "unmet: {s}{s}", .{
            unmet.items,
            if (count > 4) " (and more)" else "",
        }) catch "unmet platform requirements",
    };
}

fn credentialCheck(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    root: manifest.Manifest,
) Check {
    const store = auth.load(allocator, io, env, root_dir);

    // Only hosts this project actually declares. Reporting "no credential for
    // gitlab.com" to a project that has never mentioned gitlab is noise.
    var without: std.ArrayList(u8) = .empty;
    var count: usize = 0;
    for (root.repositories) |repo| {
        if (repo.kind != .vcs and repo.kind != .composer) continue;
        const host = auth.hostOf(repo.url) orelse continue;
        if (std.ascii.eqlIgnoreCase(host, "packagist.org")) continue;
        if (store.forHost(host) != null) continue;
        count += 1;
        if (count <= 3) {
            if (without.items.len > 0) without.appendSlice(allocator, ", ") catch {};
            without.appendSlice(allocator, host) catch {};
        }
    }

    if (!store.hasAny() and count == 0) {
        return .{ .name = "credentials", .level = .ok, .detail = "none configured, and none of the declared repositories needs one" };
    }
    if (count > 0) {
        return .{
            .name = "credentials",
            .level = .warn,
            // A warning: a public repository on a private-capable host needs
            // nothing, and this cannot tell the two apart without asking.
            .detail = std.fmt.allocPrint(
                allocator,
                "no credential for {s}. If any of those is private, its packages will 404 and read as \"no such package\".",
                .{without.items},
            ) catch "some declared hosts have no credential",
        };
    }
    return .{
        .name = "credentials",
        .level = .ok,
        .detail = std.fmt.allocPrint(allocator, "{d} host{s} configured", .{
            store.credentials.len,
            plural(store.credentials.len),
        }) catch "configured",
    };
}

fn reachabilityCheck(allocator: std.mem.Allocator, io: Io) Check {
    const body = fetch.download(allocator, io, "https://repo.packagist.org/packages.json") catch {
        return .{
            .name = "packagist",
            .level = .warn,
            // Composer's hint, in the one place this tool can give it
            // honestly. Composer attaches it to a TransportException whose text
            // names a timeout or a DNS failure; `fetch.download` collapses
            // every transport failure into one error and cannot tell a timeout
            // from a 500, so the advice would be wrong on a repository that
            // answered badly. Here the check has already concluded the network
            // is the problem, so it is the right advice.
            .detail = "unreachable. Resolution will fail; installing from a warm cache still works — set COMPOSER_DISABLE_NETWORK=1 to stop this tool reaching for the network at all.",
        };
    };
    return .{
        .name = "packagist",
        .level = .ok,
        .detail = std.fmt.allocPrint(allocator, "reachable ({d} bytes)", .{body.len}) catch "reachable",
    };
}

// ── tests ─────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "a missing manifest fails; a nameless one only warns" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqual(Level.fail, manifestCheck(a, null, null).level);
    try testing.expectEqual(Level.warn, manifestCheck(a, null, .{}).level);
    try testing.expectEqual(Level.ok, manifestCheck(a, null, .{ .name = "acme/thing" }).level);
}

test "the manifest check is named after the file $COMPOSER actually points at" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env: EnvMap = .init(a);
    try testing.expectEqualStrings("composer.json", manifestCheck(a, &env, null).name);

    // Without this, `diagnose` on a project driven by `COMPOSER` reports
    // "composer.json: missing" — true, irrelevant, and it sends the reader to
    // look for a file the project never had.
    try env.put("COMPOSER", "composer-ci.json");
    try testing.expectEqualStrings("composer-ci.json", manifestCheck(a, &env, null).name);
}

test "a cache directory that cannot be written is a warning, not a failure" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // Under a path that cannot exist. A slow install is not a broken one, so
    // this must never turn a build red.
    const bad = cacheCheck(a, io, "/dev/null/not-a-directory");
    try testing.expectEqual(Level.warn, bad.level);
    try testing.expect(std.mem.indexOf(u8, bad.detail, "re-download") != null);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const usable = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path, "cache" });
    try testing.expectEqual(Level.ok, cacheCheck(a, io, usable).level);
}
