//! `ppkg.json` and `ppkg.lock` — the two files a Zig project is managed from.
//!
//! The same split Composer and npm use, for the same reason:
//!
//!   * **`ppkg.json`** is the MANIFEST. A person writes it, or `ppkg zig
//!     require` writes it for them. It holds ranges — `"^0.1.0"` — and says
//!     nothing about which version is installed.
//!   * **`ppkg.lock`** is the LOCK. ppkg writes it, nobody edits it. It holds
//!     the exact tag, the exact commit and the exact Zig package hash, so a
//!     second machine resolves nothing and gets the same bytes.
//!   * **`build.zig.zon`** is neither: it is GENERATED from the lock, because
//!     the toolchain reads that file and no other. `zigproj.zig` writes it, and
//!     owns only its `.dependencies` field.
//!
//! A project therefore has one file to edit, one to commit, and one that is
//! output. `zig fetch --save` is never the way a dependency is added, and
//! nothing asks anybody to paste a URL.
//!
//! ## Names
//!
//! A requirement is keyed the way Composer keys one — `vendor/package`:
//!
//! ```json
//! "require": {
//!     "zig": "^0.17.1",
//!     "AlfaCode-Team/hkm-string": "^0.1.0"
//! }
//! ```
//!
//! `owner/repo` IS the name, because Zig has no registry to hand out names:
//! measured 2026-12-26, the package manager has been registry-free since 0.11
//! and the community indexes are unofficial. The repository is the only
//! authority there is, so this tool uses it rather than inventing a second one.
//! `zig` is a platform requirement, exactly as `php` is in `composer.json`.
//!
//! The Zig side of the name — the `.dependencies` key, which is what
//! `b.dependency()` is called with — is NOT derived from `owner/repo`. It is
//! read off the package hash, which Zig composes as `"$name-$semver-$hashplus"`
//! from the dependency's own `build.zig.zon`. Guessing it from the repository
//! name would get `zig-args` and `foo.zig` wrong; reading it cannot be wrong,
//! because it is the same string `zig fetch --save` would have used as the key.

const std = @import("std");
const phpjson = @import("phpjson.zig");

const Io = std.Io;
const Dir = std.Io.Dir;

pub const manifest_basename = "ppkg.json";
pub const lock_basename = "ppkg.lock";

/// A manifest or lock larger than this is not one.
pub const max_bytes: usize = 16 * 1024 * 1024;

/// The platform requirement, spelled as Composer spells `php`.
pub const zig_platform = "zig";

pub const Error = error{
    NoManifest,
    NoLock,
    /// The file is not JSON, or its top level is not an object.
    MalformedManifest,
    MalformedLock,
    /// A `hash` that is not Zig's `$name-$semver-$hashplus`, so no dependency
    /// key can be read from it.
    BadPackageHash,
    /// A requirement whose key is neither `zig` nor `owner/repo`.
    BadRequirementName,
};

/// One `"name": "constraint"` pair, kept in FILE ORDER.
///
/// Order matters for writing: a manifest rewritten with its requirements
/// reordered produces a diff nobody asked for, and `ppkg zig require` appending
/// to the end is what a reader expects.
pub const Requirement = struct {
    name: []const u8,
    constraint: []const u8,

    /// `zig` is a platform requirement, not a package to fetch.
    pub fn isPlatform(self: Requirement) bool {
        return std.mem.eql(u8, self.name, zig_platform);
    }
};

/// `owner/repo`, taken apart.
pub const Source = struct {
    owner: []const u8,
    repo: []const u8,

    /// The https clone URL. GitHub is the only host this spelling implies; a
    /// package elsewhere is named by its full URL, which `parse` leaves alone.
    pub fn gitUrl(self: Source, allocator: std.mem.Allocator) ![]const u8 {
        return std.fmt.allocPrint(allocator, "https://github.com/{s}/{s}", .{ self.owner, self.repo });
    }
};

/// Split `owner/repo`. Null for a platform requirement or anything else.
pub fn sourceOf(name: []const u8) ?Source {
    const slash = std.mem.indexOfScalar(u8, name, '/') orelse return null;
    if (slash == 0 or slash + 1 >= name.len) return null;
    const owner = name[0..slash];
    const repo = name[slash + 1 ..];
    // One slash only: `a/b/c` is a path or a URL fragment, not a repository.
    if (std.mem.indexOfScalar(u8, repo, '/') != null) return null;
    return .{ .owner = owner, .repo = repo };
}

/// Read `owner/repo` back OUT of a `build.zig.zon` URL.
///
/// The inverse of `Source.gitUrl`, and the whole reason `ppkg zig init` needs
/// no network: a project already managed with `zig fetch --save` holds the
/// pinned URL, and the name ppkg keys requirements by is inside it.
///
/// Every spelling `zig fetch --save` and a person's own hand produce is read —
/// `git+https://github.com/o/r?ref=v1.0.0#sha`, a bare clone URL, a `.git`
/// suffix, and the tarball form `https://github.com/o/r/archive/...` — because
/// all four appear in real manifests. A host other than GitHub returns null:
/// `owner/repo` IS a GitHub spelling here, so naming a Codeberg package that
/// way would produce a requirement that resolves to the wrong repository. The
/// caller refuses it by name rather than guessing.
pub fn sourceOfUrl(url: []const u8) ?Source {
    const marker = "github.com/";
    const at = std.mem.indexOf(u8, url, marker) orelse return null;
    var rest = url[at + marker.len ..];
    // Everything a URL can carry after the path, dropped before it is split:
    // a query, a fragment, or both.
    for ([_]u8{ '?', '#' }) |c| {
        if (std.mem.indexOfScalar(u8, rest, c)) |cut| rest = rest[0..cut];
    }
    var it = std.mem.splitScalar(u8, rest, '/');
    const owner = it.next() orelse return null;
    var repo = it.next() orelse return null;
    if (std.mem.endsWith(u8, repo, ".git")) repo = repo[0 .. repo.len - ".git".len];
    if (owner.len == 0 or repo.len == 0) return null;
    return .{ .owner = owner, .repo = repo };
}

/// The `?ref=` of a pinned URL — the tag or branch it names.
///
/// Null when there is none, which a URL pinned to a bare commit has. The
/// caller then takes the version from the package hash instead, which carries
/// the dependency's own `.version` and is the better answer anyway: a ref can
/// be a branch, and a branch is not a version.
pub fn refOfUrl(url: []const u8) ?[]const u8 {
    const marker = "ref=";
    const at = std.mem.indexOf(u8, url, marker) orelse return null;
    // Only in the QUERY: `ref=` inside a path segment is part of a name.
    if (at == 0) return null;
    if (url[at - 1] != '?' and url[at - 1] != '&') return null;
    var rest = url[at + marker.len ..];
    for ([_]u8{ '&', '#' }) |c| {
        if (std.mem.indexOfScalar(u8, rest, c)) |cut| rest = rest[0..cut];
    }
    return if (rest.len == 0) null else rest;
}

/// `ppkg.json`.
pub const Manifest = struct {
    arena: std.heap.ArenaAllocator,

    name: []const u8 = "",
    description: []const u8 = "",
    version: []const u8 = "",
    license: []const u8 = "",
    /// Every requirement, platform included, in file order.
    require: []const Requirement = &.{},
    /// `"modules": { "owner/repo": "module_name" }` — the module to import from
    /// a dependency, when it is not the package's own name. Only needed by a
    /// package whose `build.zig` calls `addModule` with something else, which
    /// ppkg cannot see from the outside.
    modules: []const Requirement = &.{},
    /// `"scripts": { "test": "zig build test" }`.
    scripts: []const Requirement = &.{},
    /// `"lazy": ["owner/repo"]` — the dependencies `build.zig` must ask for
    /// with `b.lazyDependency`, so they are not fetched until something needs
    /// them. It has to be stated here and not inferred: whether a dependency is
    /// optional is a fact about the DEPENDING project's build, and nothing in
    /// the package itself says it.
    lazy: []const []const u8 = &.{},

    pub fn deinit(self: *Manifest) void {
        self.arena.deinit();
    }

    /// The `zig` requirement's constraint, if the manifest states one.
    pub fn zigConstraint(self: Manifest) ?[]const u8 {
        for (self.require) |r| if (r.isPlatform()) return r.constraint;
        return null;
    }

    /// Every requirement that names a package to fetch — the platform dropped.
    pub fn packages(self: Manifest, allocator: std.mem.Allocator) ![]const Requirement {
        var out: std.ArrayList(Requirement) = .empty;
        for (self.require) |r| {
            if (r.isPlatform()) continue;
            try out.append(allocator, r);
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn find(self: Manifest, name: []const u8) ?Requirement {
        for (self.require) |r| if (std.mem.eql(u8, r.name, name)) return r;
        return null;
    }

    /// The module to import from `name`: its override, else its Zig package
    /// name, which the caller reads off the lock.
    pub fn moduleOverride(self: Manifest, name: []const u8) ?[]const u8 {
        for (self.modules) |m| if (std.mem.eql(u8, m.name, name)) return m.constraint;
        return null;
    }

    /// Whether `build.zig` must reach `name` through `b.lazyDependency`.
    pub fn isLazy(self: Manifest, name: []const u8) bool {
        for (self.lazy) |n| if (std.mem.eql(u8, n, name)) return true;
        return false;
    }
};

/// One resolved package in `ppkg.lock`.
pub const Locked = struct {
    /// `owner/repo`, as the manifest names it.
    name: []const u8,
    /// The tag the constraint resolved to, as the repository spells it: `v0.1.0`.
    version: []const u8,
    /// The commit the tag pointed at when the lock was written. A tag can be
    /// moved; this cannot, which is the whole point of a lock.
    reference: []const u8 = "",
    /// What goes in `build.zig.zon`'s `.url`.
    url: []const u8,
    /// What goes in its `.hash` — and the string the dependency KEY is read
    /// from.
    hash: []const u8,
    /// The `.dependencies` key, from the hash.
    key: []const u8,
    /// The module to `addImport`. Normally the key.
    module: []const u8,
    lazy: bool = false,
};

/// `ppkg.lock`.
pub const Lock = struct {
    arena: std.heap.ArenaAllocator,

    /// The manifest's requirement set, hashed. A lock whose hash does not match
    /// the manifest is STALE — the same check, and the same wording, as
    /// `composer.lock`'s `content-hash`.
    content_hash: []const u8 = "",
    /// The Zig that wrote it. Recorded because a hash is computed by a
    /// toolchain, so a lock written by another one is a fact worth reporting
    /// rather than a mystery mismatch.
    zig_version: []const u8 = "",
    packages: []const Locked = &.{},

    pub fn deinit(self: *Lock) void {
        self.arena.deinit();
    }

    pub fn find(self: Lock, name: []const u8) ?Locked {
        for (self.packages) |p| if (std.mem.eql(u8, p.name, name)) return p;
        return null;
    }
};

// ---------------------------------------------------------------------------
// The package hash
// ---------------------------------------------------------------------------

/// What a Zig package hash says about itself.
pub const HashParts = struct {
    /// The dependency's own `.name` — a valid Zig identifier, and the key
    /// `.dependencies` must use.
    name: []const u8,
    /// Its `.version`.
    version: []const u8,
};

/// Read the name and version out of `$name-$semver-$hashplus`.
///
/// From Zig's own `Package.Hash.init`: the name is the `.name` field "assumed
/// to be a valid zig identifier" — so it contains no `-` and the FIRST one ends
/// it — and `hashplus` is 33 bytes base64-encoded without padding, which is
/// always exactly 44 characters. The version is what lies between, and may
/// itself contain a `-` (a semver prerelease), which is why this reads from
/// both ends and never splits on the last separator it happens to find.
pub fn hashParts(hash: []const u8) !HashParts {
    const tail = 44;
    if (hash.len < tail + 4) return Error.BadPackageHash;
    const name_end = std.mem.indexOfScalar(u8, hash, '-') orelse return Error.BadPackageHash;
    if (name_end == 0) return Error.BadPackageHash;
    const digest_start = hash.len - tail;
    if (digest_start < name_end + 2) return Error.BadPackageHash;
    if (hash[digest_start - 1] != '-') return Error.BadPackageHash;
    return .{
        .name = hash[0..name_end],
        .version = hash[name_end + 1 .. digest_start - 1],
    };
}

/// Is `s` something Zig will accept as a bare `.dependencies` key?
///
/// Checked rather than assumed: the key is written into generated source, and a
/// name that needed quoting would produce a manifest that does not parse. The
/// writer quotes it anyway (`std.zig.fmtId`), so this is for REPORTING — a
/// package whose name is not an identifier is worth naming to the user.
pub fn isIdentifier(s: []const u8) bool {
    if (s.len == 0) return false;
    if (!std.ascii.isAlphabetic(s[0]) and s[0] != '_') return false;
    for (s[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    }
    return !std.zig.isPrimitive(s) and std.zig.Token.getKeyword(s) == null;
}

// ---------------------------------------------------------------------------
// Reading
// ---------------------------------------------------------------------------

/// Read `ppkg.json` from `dir`.
pub fn readManifest(gpa: std.mem.Allocator, io: Io, dir: Dir) !Manifest {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const source = dir.readFileAlloc(io, manifest_basename, arena.allocator(), .limited(max_bytes)) catch |err| switch (err) {
        error.FileNotFound => return Error.NoManifest,
        else => return err,
    };
    return try parseInto(&arena, source);
}

/// Parse manifest bytes.
///
/// The returned `Manifest` OWNS an arena holding every string in it, so the
/// caller's only obligation is `deinit`. An earlier shape took the arena as a
/// parameter BY VALUE and leaked: the allocations went into the copy this
/// function kept, and the caller's `deinit` freed a different bookkeeping
/// state. The testing allocator caught it; nothing else would have.
pub fn parseManifest(gpa: std.mem.Allocator, source: []const u8) !Manifest {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    return try parseInto(&arena, source);
}

fn parseInto(arena: *std.heap.ArenaAllocator, source: []const u8) !Manifest {
    var m: Manifest = .{ .arena = arena.* };
    errdefer m.arena.deinit();
    const a = m.arena.allocator();

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, source, .{}) catch
        return Error.MalformedManifest;
    const obj = switch (parsed) {
        .object => |o| o,
        else => return Error.MalformedManifest,
    };

    m.name = stringAt(obj, "name") orelse "";
    m.description = stringAt(obj, "description") orelse "";
    m.version = stringAt(obj, "version") orelse "";
    m.license = stringAt(obj, "license") orelse "";
    m.require = try pairsAt(a, obj, "require");
    m.modules = try pairsAt(a, obj, "modules");
    m.scripts = try pairsAt(a, obj, "scripts");
    m.lazy = try stringsAt(a, obj, "lazy");
    return m;
}

/// Read `ppkg.lock` from `dir`.
pub fn readLock(gpa: std.mem.Allocator, io: Io, dir: Dir) !Lock {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const source = dir.readFileAlloc(io, lock_basename, arena.allocator(), .limited(max_bytes)) catch |err| switch (err) {
        error.FileNotFound => return Error.NoLock,
        else => return err,
    };
    return try parseLockInto(&arena, source);
}

/// Parse lock bytes. The result owns its arena — see `parseManifest`.
pub fn parseLock(gpa: std.mem.Allocator, source: []const u8) !Lock {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    return try parseLockInto(&arena, source);
}

fn parseLockInto(arena: *std.heap.ArenaAllocator, source: []const u8) !Lock {
    var l: Lock = .{ .arena = arena.* };
    errdefer l.arena.deinit();
    const a = l.arena.allocator();

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, source, .{}) catch
        return Error.MalformedLock;
    const obj = switch (parsed) {
        .object => |o| o,
        else => return Error.MalformedLock,
    };

    l.content_hash = stringAt(obj, "content-hash") orelse "";
    l.zig_version = stringAt(obj, "zig") orelse "";

    var out: std.ArrayList(Locked) = .empty;
    if (obj.get("packages")) |v| switch (v) {
        .array => |items| for (items.items) |item| {
            const p = switch (item) {
                .object => |o| o,
                else => continue,
            };
            const hash = stringAt(p, "hash") orelse continue;
            const key = stringAt(p, "key") orelse (hashParts(hash) catch continue).name;
            try out.append(a, .{
                .name = stringAt(p, "name") orelse continue,
                .version = stringAt(p, "version") orelse "",
                .reference = stringAt(p, "reference") orelse "",
                .url = stringAt(p, "url") orelse continue,
                .hash = hash,
                .key = key,
                .module = stringAt(p, "module") orelse key,
                .lazy = boolAt(p, "lazy") orelse false,
            });
        },
        else => return Error.MalformedLock,
    };
    l.packages = try out.toOwnedSlice(a);
    return l;
}

fn stringAt(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

fn boolAt(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .bool => |b| b,
        else => null,
    };
}

/// A `{ "k": "v" }` block as ordered pairs. A non-string value is DROPPED
/// rather than failing the read, the way `manifest.zig` treats a malformed
/// field: one bad requirement should cost that requirement, not the project.
fn pairsAt(a: std.mem.Allocator, obj: std.json.ObjectMap, key: []const u8) ![]const Requirement {
    const v = obj.get(key) orelse return &.{};
    const inner = switch (v) {
        .object => |o| o,
        else => return &.{},
    };
    var out: std.ArrayList(Requirement) = .empty;
    var it = inner.iterator();
    while (it.next()) |e| {
        const text = switch (e.value_ptr.*) {
            .string => |s| s,
            else => continue,
        };
        try out.append(a, .{ .name = e.key_ptr.*, .constraint = text });
    }
    return out.toOwnedSlice(a);
}

// ---------------------------------------------------------------------------
// Writing
// ---------------------------------------------------------------------------

/// `ppkg.json`, rendered.
///
/// Four-space indentation and unescaped slashes, which is `composer.json`'s
/// shape — a URL in a manifest reads as a URL and not as `https:\/\/`.
pub fn renderManifest(gpa: std.mem.Allocator, m: Manifest) ![]u8 {
    // One arena for the tree, freed on the way out: `std.json.Value` is a
    // borrowing type, and every map and array below would otherwise have to be
    // torn down by hand in the right order on every error path.
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var root: std.json.ObjectMap = .empty;
    if (m.name.len > 0) try root.put(a, "name", .{ .string = m.name });
    if (m.description.len > 0) try root.put(a, "description", .{ .string = m.description });
    if (m.version.len > 0) try root.put(a, "version", .{ .string = m.version });
    if (m.license.len > 0) try root.put(a, "license", .{ .string = m.license });
    if (m.require.len > 0) try root.put(a, "require", .{ .object = try objectOf(a, m.require) });
    if (m.modules.len > 0) try root.put(a, "modules", .{ .object = try objectOf(a, m.modules) });
    if (m.scripts.len > 0) try root.put(a, "scripts", .{ .object = try objectOf(a, m.scripts) });
    if (m.lazy.len > 0) try root.put(a, "lazy", .{ .array = try arrayOf(a, m.lazy) });

    return try encode(gpa, .{ .object = root });
}

/// `ppkg.lock`, rendered.
pub fn renderLock(gpa: std.mem.Allocator, l: Lock) ![]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var root: std.json.ObjectMap = .empty;
    // A note saying what the file is, IN the file: the first thing anybody
    // does with a lock is open it and wonder whether to edit it. Composer's
    // lock carries the same courtesy.
    try root.put(a, "_readme", .{ .string = "This file is generated by `ppkg zig`. " ++
        "Commit it. Do not edit it: edit ppkg.json and run `ppkg zig install`." });
    try root.put(a, "content-hash", .{ .string = l.content_hash });
    if (l.zig_version.len > 0) try root.put(a, "zig", .{ .string = l.zig_version });

    var packages: std.ArrayList(std.json.Value) = .empty;
    for (l.packages) |p| {
        var o: std.json.ObjectMap = .empty;
        try o.put(a, "name", .{ .string = p.name });
        try o.put(a, "version", .{ .string = p.version });
        if (p.reference.len > 0) try o.put(a, "reference", .{ .string = p.reference });
        try o.put(a, "url", .{ .string = p.url });
        try o.put(a, "hash", .{ .string = p.hash });
        try o.put(a, "key", .{ .string = p.key });
        try o.put(a, "module", .{ .string = p.module });
        if (p.lazy) try o.put(a, "lazy", .{ .bool = true });
        try packages.append(a, .{ .object = o });
    }
    try root.put(a, "packages", .{ .array = .fromOwnedSlice(a, try packages.toOwnedSlice(a)) });

    return try encode(gpa, .{ .object = root });
}

fn stringsAt(a: std.mem.Allocator, obj: std.json.ObjectMap, key: []const u8) ![]const []const u8 {
    const v = obj.get(key) orelse return &.{};
    const items = switch (v) {
        .array => |arr| arr,
        else => return &.{},
    };
    var out: std.ArrayList([]const u8) = .empty;
    for (items.items) |item| switch (item) {
        .string => |text| try out.append(a, text),
        else => continue,
    };
    return out.toOwnedSlice(a);
}

fn arrayOf(a: std.mem.Allocator, names: []const []const u8) !std.json.Array {
    var out: std.ArrayList(std.json.Value) = .empty;
    for (names) |n| try out.append(a, .{ .string = n });
    return .fromOwnedSlice(a, try out.toOwnedSlice(a));
}

fn objectOf(a: std.mem.Allocator, pairs: []const Requirement) !std.json.ObjectMap {
    var o: std.json.ObjectMap = .empty;
    for (pairs) |p| try o.put(a, p.name, .{ .string = p.constraint });
    return o;
}

fn encode(gpa: std.mem.Allocator, v: std.json.Value) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try phpjson.encode(gpa, &out, v, .{ .pretty = true, .escape_slashes = false, .escape_unicode = false });
    try out.append(gpa, '\n');
    return try out.toOwnedSlice(gpa);
}

// ---------------------------------------------------------------------------
// The content hash
// ---------------------------------------------------------------------------

/// A digest of everything in the manifest that could change what gets
/// installed.
///
/// `composer.lock`'s `content-hash` answers one question — "is this lock still
/// the answer to that manifest?" — and so does this. What it covers is
/// therefore exactly the requirement set and the module overrides: a changed
/// `description` must NOT invalidate a lock, or every README edit would ask for
/// a re-resolve.
pub fn contentHash(gpa: std.mem.Allocator, m: Manifest) ![]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    for (m.require) |r| {
        hasher.update(r.name);
        hasher.update("\x00");
        hasher.update(r.constraint);
        hasher.update("\x00");
    }
    hasher.update("\x01");
    for (m.modules) |r| {
        hasher.update(r.name);
        hasher.update("\x00");
        hasher.update(r.constraint);
        hasher.update("\x00");
    }
    // Separated from `modules` by its own byte, so that moving a name from one
    // list to the other changes the hash.
    hasher.update("\x02");
    for (m.lazy) |n| {
        hasher.update(n);
        hasher.update("\x00");
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return try std.fmt.allocPrint(gpa, "{x}", .{&digest});
}

/// Is `lock` still the answer to `m`?
pub fn lockMatches(gpa: std.mem.Allocator, m: Manifest, l: Lock) !bool {
    const want = try contentHash(gpa, m);
    defer gpa.free(want);
    return std.mem.eql(u8, want, l.content_hash);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "a package hash gives up the dependency key Zig would have used" {
    const real = "hkm_string-0.1.0-P2P7bzNBCQAGAWLUb6WeEmAxj-J2ljbH5yKkaQkKOISL";
    const parts = try hashParts(real);
    try testing.expectEqualStrings("hkm_string", parts.name);
    try testing.expectEqualStrings("0.1.0", parts.version);
    try testing.expect(isIdentifier(parts.name));

    // A prerelease version carries its own `-`, which is why neither end is
    // found by splitting on the last separator.
    const pre = "pkg-1.0.0-rc.1-P2P7bzNBCQAGAWLUb6WeEmAxj-J2ljbH5yKkaQkKOISL";
    const p2 = try hashParts(pre);
    try testing.expectEqualStrings("pkg", p2.name);
    try testing.expectEqualStrings("1.0.0-rc.1", p2.version);

    try testing.expectError(Error.BadPackageHash, hashParts("short"));
    try testing.expectError(Error.BadPackageHash, hashParts("-1.0.0-P2P7bzNBCQAGAWLUb6WeEmAxj-J2ljbH5yKkaQkKOISL"));
}

test "a requirement name is a repository, a platform, or neither" {
    const s = sourceOf("AlfaCode-Team/hkm-string").?;
    try testing.expectEqualStrings("AlfaCode-Team", s.owner);
    try testing.expectEqualStrings("hkm-string", s.repo);

    try testing.expect(sourceOf("zig") == null);
    try testing.expect(sourceOf("a/b/c") == null);
    try testing.expect(sourceOf("/leading") == null);
    try testing.expect(sourceOf("trailing/") == null);

    const url = try s.gitUrl(testing.allocator);
    defer testing.allocator.free(url);
    try testing.expectEqualStrings("https://github.com/AlfaCode-Team/hkm-string", url);
}

test "owner/repo is read back out of every URL spelling a manifest carries" {
    // What `zig fetch --save` writes, which is the common case.
    const pinned = "git+https://github.com/AlfaCode-Team/hkm-string?ref=v0.1.0#ac9e3fd";
    const a = sourceOfUrl(pinned).?;
    try testing.expectEqualStrings("AlfaCode-Team", a.owner);
    try testing.expectEqualStrings("hkm-string", a.repo);
    try testing.expectEqualStrings("v0.1.0", refOfUrl(pinned).?);

    // A commit with no ref: there is a name but no version to read from the
    // URL, which is why the caller falls back to the package hash.
    const bare = "git+https://github.com/o/r#ac9e3fd";
    try testing.expectEqualStrings("r", sourceOfUrl(bare).?.repo);
    try testing.expect(refOfUrl(bare) == null);

    // A `.git` suffix, and a plain clone URL.
    try testing.expectEqualStrings("r", sourceOfUrl("https://github.com/o/r.git").?.repo);
    try testing.expectEqualStrings("o", sourceOfUrl("https://github.com/o/r").?.owner);

    // The tarball form. Still GitHub, still nameable — the extra path segments
    // are dropped because only the first two are the repository.
    const tar = "https://github.com/o/r/archive/refs/tags/v1.0.0.tar.gz";
    try testing.expectEqualStrings("o", sourceOfUrl(tar).?.owner);
    try testing.expectEqualStrings("r", sourceOfUrl(tar).?.repo);

    // Another host cannot be spelled `owner/repo` here, because that spelling
    // MEANS github.com — adopting it would name a repository that is not the
    // one in the file.
    try testing.expect(sourceOfUrl("https://codeberg.org/o/r") == null);
    try testing.expect(sourceOfUrl("../local/path") == null);
    try testing.expect(sourceOfUrl("https://github.com/only-owner") == null);

    // `ref=` has to be in the QUERY. Inside a path segment it is part of a name
    // — `refs/tags/...` above would otherwise read as a ref of `s/tags/...`.
    try testing.expect(refOfUrl(tar) == null);
    try testing.expectEqualStrings("main", refOfUrl("git+https://github.com/o/r?foo=1&ref=main#sha").?);
}

test "a manifest reads its requirements in file order, platform included" {
    const text =
        \\{
        \\    "name": "acme/app",
        \\    "description": "a thing",
        \\    "require": {
        \\        "zig": "^0.17.1",
        \\        "AlfaCode-Team/hkm-string": "^0.1.0"
        \\    },
        \\    "modules": { "AlfaCode-Team/hkm-string": "strings" },
        \\    "scripts": { "test": "zig build test" }
        \\}
    ;
    var m = try parseManifest(testing.allocator, text);
    defer m.deinit();

    try testing.expectEqualStrings("acme/app", m.name);
    try testing.expectEqual(@as(usize, 2), m.require.len);
    try testing.expectEqualStrings("zig", m.require[0].name);
    try testing.expect(m.require[0].isPlatform());
    try testing.expectEqualStrings("^0.17.1", m.zigConstraint().?);
    try testing.expectEqualStrings("strings", m.moduleOverride("AlfaCode-Team/hkm-string").?);
    try testing.expect(m.moduleOverride("other/thing") == null);

    const pkgs = try m.packages(testing.allocator);
    defer testing.allocator.free(pkgs);
    try testing.expectEqual(@as(usize, 1), pkgs.len);
    try testing.expectEqualStrings("AlfaCode-Team/hkm-string", pkgs[0].name);
}

test "a manifest round-trips through its own writer" {
    var m = try parseManifest(testing.allocator,
        \\{"name":"acme/app","version":"0.1.0","require":{"zig":"^0.17.1","o/r":"^1.0"}}
    );
    defer m.deinit();

    const out = try renderManifest(testing.allocator, m);
    defer testing.allocator.free(out);

    // Pretty, four spaces, and a URL-safe encoding: no `\/` anywhere.
    try testing.expect(std.mem.indexOf(u8, out, "\n    \"name\": \"acme/app\"") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\\/") == null);

    var again = try parseManifest(testing.allocator, out);
    defer again.deinit();
    try testing.expectEqualStrings("acme/app", again.name);
    try testing.expectEqual(@as(usize, 2), again.require.len);
    try testing.expectEqualStrings("^1.0", again.find("o/r").?.constraint);
}

test "a lock round-trips, and names itself as generated" {
    const l: Lock = .{
        .arena = .init(testing.allocator),
        .content_hash = "abc123",
        .zig_version = "0.17.1",
        .packages = &.{.{
            .name = "AlfaCode-Team/hkm-string",
            .version = "v0.1.0",
            .reference = "e17e34f746bcdddbd540ca55a254b35d9e28e61f",
            .url = "git+https://github.com/AlfaCode-Team/hkm-string?ref=v0.1.0#e17e34f",
            .hash = "hkm_string-0.1.0-P2P7bzNBCQAGAWLUb6WeEmAxj-J2ljbH5yKkaQkKOISL",
            .key = "hkm_string",
            .module = "hkm_string",
        }},
    };
    const out = try renderLock(testing.allocator, l);
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "Do not edit it") != null);

    var back = try parseLock(testing.allocator, out);
    defer back.deinit();
    try testing.expectEqualStrings("abc123", back.content_hash);
    try testing.expectEqual(@as(usize, 1), back.packages.len);
    const p = back.find("AlfaCode-Team/hkm-string").?;
    try testing.expectEqualStrings("v0.1.0", p.version);
    try testing.expectEqualStrings("hkm_string", p.key);
    try testing.expect(!p.lazy);

    // Arena ownership: `l` holds the first arena and is never deinitialised
    // here, so free it by hand rather than leaving the test to leak it.
    var owned = l;
    owned.deinit();
}

test "a lock entry with no key falls back to the one in its hash" {
    var l = try parseLock(testing.allocator,
        \\{"content-hash":"x","packages":[{"name":"o/r","url":"u",
        \\"hash":"derived-2.0.0-P2P7bzNBCQAGAWLUb6WeEmAxj-J2ljbH5yKkaQkKOISL"}]}
    );
    defer l.deinit();
    const p = l.find("o/r").?;
    try testing.expectEqualStrings("derived", p.key);
    try testing.expectEqualStrings("derived", p.module);
}

test "the content hash covers the requirements and nothing cosmetic" {
    var base = try parseManifest(testing.allocator, "{\"name\":\"a/b\",\"require\":{\"o/r\":\"^1.0\"}}");
    defer base.deinit();

    var described = try parseManifest(testing.allocator, "{\"name\":\"a/b\",\"description\":\"new\",\"require\":{\"o/r\":\"^1.0\"}}");
    defer described.deinit();

    var bumped = try parseManifest(testing.allocator, "{\"name\":\"a/b\",\"require\":{\"o/r\":\"^2.0\"}}");
    defer bumped.deinit();

    const h1 = try contentHash(testing.allocator, base);
    defer testing.allocator.free(h1);
    const h2 = try contentHash(testing.allocator, described);
    defer testing.allocator.free(h2);
    const h3 = try contentHash(testing.allocator, bumped);
    defer testing.allocator.free(h3);

    // A README edit must not ask for a re-resolve; a constraint change must.
    try testing.expectEqualStrings(h1, h2);
    try testing.expect(!std.mem.eql(u8, h1, h3));

    const l: Lock = .{ .arena = .init(testing.allocator), .content_hash = h1 };
    try testing.expect(try lockMatches(testing.allocator, base, l));
    try testing.expect(!try lockMatches(testing.allocator, bumped, l));
    var owned = l;
    owned.deinit();
}

test "a lazy dependency is named in the manifest and survives a round-trip" {
    var m = try parseManifest(testing.allocator,
        \\{"require":{"o/r":"^1.0","o/s":"^1.0"},"lazy":["o/s"]}
    );
    defer m.deinit();

    try testing.expect(!m.isLazy("o/r"));
    try testing.expect(m.isLazy("o/s"));
    try testing.expect(!m.isLazy("o/absent"));

    const out = try renderManifest(testing.allocator, m);
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "\"lazy\"") != null);

    var again = try parseManifest(testing.allocator, out);
    defer again.deinit();
    try testing.expect(again.isLazy("o/s"));
    try testing.expect(!again.isLazy("o/r"));

    // Marking one lazy is a change the BUILD can see, so it has to invalidate
    // the lock: otherwise `install` would keep writing `b.dependency`.
    var plain = try parseManifest(testing.allocator, "{\"require\":{\"o/r\":\"^1.0\",\"o/s\":\"^1.0\"}}");
    defer plain.deinit();
    const h1 = try contentHash(testing.allocator, plain);
    defer testing.allocator.free(h1);
    const h2 = try contentHash(testing.allocator, m);
    defer testing.allocator.free(h2);
    try testing.expect(!std.mem.eql(u8, h1, h2));
}

test "a malformed manifest is named, not guessed at" {
    try testing.expectError(Error.MalformedManifest, parseManifest(testing.allocator, "not json"));

    try testing.expectError(Error.MalformedManifest, parseManifest(testing.allocator, "[1,2]"));

    // But a requirement whose value is not a string costs that requirement
    // only — the rest of the manifest still reads.
    var m = try parseManifest(testing.allocator, "{\"name\":\"a/b\",\"require\":{\"o/r\":7,\"p/q\":\"^1.0\"}}");
    defer m.deinit();
    try testing.expectEqual(@as(usize, 1), m.require.len);
    try testing.expectEqualStrings("p/q", m.require[0].name);
}

test "both files are read back off a real disk" {
    // Not a formality: nothing else calls `readManifest` or `readLock`, and Zig
    // analyses only what is reached — an earlier revision of both carried a
    // `const arena` that cannot compile, and `zig build test` stayed green
    // because no test had ever reached the lines.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sub = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    var dir = try Dir.cwd().openDir(io, sub, .{});
    defer dir.close(io);

    try dir.writeFile(io, .{
        .sub_path = manifest_basename,
        .data =
        \\{
        \\    "name": "acme/app",
        \\    "require": { "zig": "^0.17.1", "AlfaCode-Team/hkm-string": "^0.1.0" }
        \\}
        ,
    });
    try dir.writeFile(io, .{
        .sub_path = lock_basename,
        .data =
        \\{"content-hash":"deadbeef","zig":"0.17.1","packages":[
        \\{"name":"AlfaCode-Team/hkm-string","version":"v0.1.0","url":"git+https://x#v0.1.0",
        \\"hash":"hkm_string-0.1.0-P2P7bzNBCQAGAWLUb6WeEmAxj-J2ljbH5yKkaQkKOISL",
        \\"key":"hkm_string","module":"hkm_string"}]}
        ,
    });

    var m = try readManifest(testing.allocator, io, dir);
    defer m.deinit();
    try testing.expectEqualStrings("acme/app", m.name);
    try testing.expectEqualStrings("^0.17.1", m.zigConstraint().?);

    var l = try readLock(testing.allocator, io, dir);
    defer l.deinit();
    try testing.expectEqualStrings("deadbeef", l.content_hash);
    try testing.expectEqualStrings("hkm_string", l.find("AlfaCode-Team/hkm-string").?.key);

    // The lock does not answer this manifest, and saying so is the whole job of
    // the content hash.
    try testing.expect(!try lockMatches(testing.allocator, m, l));
}

test "a missing file is a named error, not a crash" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sub = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    var dir = try Dir.cwd().openDir(io, sub, .{});
    defer dir.close(io);

    try testing.expectError(Error.NoManifest, readManifest(testing.allocator, io, dir));
    try testing.expectError(Error.NoLock, readLock(testing.allocator, io, dir));
}
