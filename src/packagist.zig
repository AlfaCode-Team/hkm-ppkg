//! Packagist v2 metadata — the list of versions a package actually has.
//!
//! This is the half of Composer the rate limit punishes. Resolution needs to
//! know every version of every candidate, and the v2 API answers that in one
//! request per package from a CDN, with no GitHub API call at all — which is
//! why a resolver built on it is not subject to the 60-requests-an-hour cap
//! that makes Composer's VCS driver crawl on this project.
//!
//!     https://repo.packagist.org/p2/<vendor>/<name>.json        tagged releases
//!     https://repo.packagist.org/p2/<vendor>/<name>~dev.json    dev branches
//!
//! ## The minified format, and why it cannot be ignored
//!
//! A v2 response is marked `"minified": "composer/2.0"`, and only the FIRST
//! version entry is complete: every later one lists just the fields that differ
//! from the entry before it, with the string `"__unset"` meaning "remove this
//! key". Reading the array as-is therefore yields versions with no `require`
//! and no `dist` — they look like packages with no dependencies, which a
//! resolver would happily accept and then install nothing.

const std = @import("std");
const fetch = @import("fetch.zig");
const util = @import("util.zig");
const manifest = @import("manifest.zig");

const Io = std.Io;
const Dir = std.Io.Dir;
const EnvMap = std.process.Environ.Map;

pub const default_repo = "https://repo.packagist.org";

pub const Error = error{
    MetadataUnavailable,
    MalformedMetadata,
    /// The repository's own `packages.json` could not be read — so nothing is
    /// known about what it serves or where its metadata lives.
    ///
    /// Distinct from `MetadataUnavailable`, which means a package was looked
    /// for and not found. This one means the repository was never successfully
    /// QUERIED, and continuing would resolve its packages from somewhere else.
    RepositoryUnavailable,
    /// This repository is not allowed to serve this package name — `only`,
    /// `exclude`, or an `available-packages` list that does not contain it.
    /// Again not "no such version": the repository was deliberately not asked.
    NotInRepository,
    /// The repository was not asked because `COMPOSER_DISABLE_NETWORK` is set,
    /// and nothing is cached for it.
    ///
    /// A narrower `RepositoryUnavailable`, and worth the extra variant for the
    /// message alone: "could not be reached" sends an operator to look at DNS
    /// and firewalls over a variable they set themselves. It behaves exactly
    /// like `RepositoryUnavailable` everywhere a decision is made — the search
    /// STOPS here rather than letting another repository answer for this name.
    NetworkDisabled,
};

/// One candidate version of a package, fully expanded.
/// The `notification-url` packagist applies to every package it serves.
///
/// A REPOSITORY property, not a package one: it is absent from the per-package
/// metadata and present in every lock entry, because `ComposerRepository` sets
/// it on each package as it loads. Composer calls it after an install to record
/// download counts.
pub const notification_url = "https://packagist.org/downloads/";

/// `list`, as packagist's own `packages.json` advertises it (fetched
/// 2026-12-24). Hardcoded for the same reason `metadata-url` is: the default
/// layout needs no request to discover, and every other repository is asked.
pub const list_endpoint = "https://packagist.org/packages/list.json";

/// Which repository produced a candidate.
///
/// It decides one thing in the lock and nothing else: `notification-url` is a
/// property of the REPOSITORY, not of the package, and Composer writes it only
/// for packages served by a composer-type repository. Stamping it on a package
/// read from a git remote or declared inline claims packagist served something
/// it has never seen.
pub const Origin = enum { packagist, vcs, declared, path };

pub const Candidate = struct {
    name: []const u8,
    version: []const u8,
    version_normalized: []const u8,
    kind: []const u8 = "library",
    origin: Origin = .packagist,
    /// The `notification-url` of the repository that served this candidate.
    ///
    /// Three states, and the difference matters in the lock: `null` means no
    /// repository was asked (the default layout was assumed, so packagist's
    /// url applies, which is what every lock written before this contained);
    /// `""` means a repository WAS asked and declares none, so the lock entry
    /// gets no `notification-url`; anything else is what it declared.
    ///
    /// Stamping packagist's url on a package a private Satis served is a claim
    /// that packagist served it — the same false-origin class of defect one
    /// field down.
    notify_url: ?[]const u8 = null,
    /// The complete, expanded package object — what a lock entry is written from.
    raw: std.json.Value,

    pub fn field(self: Candidate, key: []const u8) ?std.json.Value {
        if (self.raw != .object) return null;
        return self.raw.object.get(key);
    }

    pub fn requires(self: Candidate, allocator: std.mem.Allocator) ![]const Requirement {
        return requirementsOf(allocator, self.raw, "require");
    }

    pub fn conflicts(self: Candidate, allocator: std.mem.Allocator) ![]const Requirement {
        return requirementsOf(allocator, self.raw, "conflict");
    }

    pub fn replaces(self: Candidate, allocator: std.mem.Allocator) ![]const Requirement {
        return requirementsOf(allocator, self.raw, "replace");
    }

    pub fn provides(self: Candidate, allocator: std.mem.Allocator) ![]const Requirement {
        return requirementsOf(allocator, self.raw, "provide");
    }

    /// The version a constraint should be matched against, when the package
    /// declares `extra.branch-alias` for the branch it is on.
    ///
    /// This is not a nicety. `alfacode-team/http` is installed as `dev-master`,
    /// and the kernel requires it at `^1.0`. A branch compares equal only to
    /// itself, so without the alias — `{"dev-master": "1.0.x-dev"}` — that
    /// requirement can never be satisfied and the package looks uninstallable.
    pub fn branchAlias(self: Candidate) ?[]const u8 {
        if (self.raw != .object) return null;
        const extra = self.raw.object.get("extra") orelse return null;
        if (extra != .object) return null;
        const aliases = extra.object.get("branch-alias") orelse return null;
        if (aliases != .object) return null;
        const hit = aliases.object.get(self.version) orelse return null;
        return switch (hit) {
            .string => |v| v,
            else => null,
        };
    }
};

pub const Requirement = struct { name: []const u8, constraint: []const u8 };

fn requirementsOf(allocator: std.mem.Allocator, raw: std.json.Value, key: []const u8) ![]const Requirement {
    if (raw != .object) return &.{};
    const section = raw.object.get(key) orelse return &.{};
    if (section != .object) return &.{};

    var out: std.ArrayList(Requirement) = .empty;
    var it = section.object.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.* != .string) continue;
        try out.append(allocator, .{ .name = e.key_ptr.*, .constraint = e.value_ptr.string });
    }
    return out.toOwnedSlice(allocator);
}

// ── the composer repository protocol ─────────────────────────────────────────
//
// `{repo}/p2/{name}.json` is packagist's layout, not the protocol. A composer
// repository DECLARES its layout in `{repo}/packages.json`, and the schema
// (`composer-repository-schema.json`) requires one of four shapes: `packages`
// inline, `metadata-url`, or one of the two deprecated v1 provider layouts.
// Hardcoding the v2 path worked for exactly one repository — the one whose
// `packages.json` happens to advertise `https://repo.packagist.org/p2/%package%.json`
// (verified by fetching it) — and silently found nothing at every Satis,
// Private Packagist or `packages.drupal.org` entry a project declared. Finding
// nothing there does not stop a resolve: packagist is in the pool too, so the
// package installed came from somewhere the project never named.

/// What a repository's own `packages.json` says about itself.
///
/// Everything here is READ from the repository, never assumed. The one
/// exception is `metadata_url`, which falls back to the v2 convention when the
/// document does not say — that keeps a repository whose root file cannot be
/// parsed working exactly as it did before this existed.
pub const Protocol = struct {
    /// The repository url, trailing slash trimmed.
    repo: []const u8 = default_repo,
    /// `metadata-url`, canonicalised against `repo`, with `%package%` intact.
    /// Empty means "use the v2 default", `{repo}/p2/%package%.json`.
    metadata_url: []const u8 = "",
    /// `list` — the url that answers `{"packageNames":[…]}` for the WHOLE
    /// repository. Canonicalised against `repo`. Read only by
    /// `show --available`/`--all`, which is the one surface that enumerates a
    /// repository rather than looking a name up.
    list_url: []const u8 = "",
    /// `available-packages` — the exact names this repository has.
    available: []const []const u8 = &.{},
    /// `available-package-patterns` — the same, as `*` patterns.
    patterns: []const []const u8 = &.{},
    /// Either list was present, so a name outside them CANNOT be here. The
    /// flag is separate because an EMPTY list is not the same as no list.
    has_available_list: bool = false,
    /// The root file's own `packages` object — `hasPartialPackages`. Satis
    /// writes small repositories this way and serves nothing else, which is
    /// why it is read rather than treated as the v1 layout it resembles.
    inline_packages: ?std.json.Value = null,
    /// `notify-batch`, canonicalised. A lock entry's `notification-url` comes
    /// from the REPOSITORY, so a package served by a private repository that
    /// declares none must not be stamped with packagist's.
    notify_url: ?[]const u8 = null,
    /// The key that proves this is a v1-only repository (`providers`,
    /// `provider-includes`, `providers-url`, `providers-lazy-url`), or an
    /// `includes` layout. Empty when the repository speaks v2.
    ///
    /// Recorded rather than acted on: `compat` turns it into a BLOCK, because
    /// a repository this cannot read is a repository whose packages would come
    /// from packagist instead.
    v1_layout: []const u8 = "",
    /// Keys this understood, did not act on, and will not pretend about.
    ignored: []const []const u8 = &.{},
    /// `warnings[]` / `infos[]` — messages the repository asks the client to
    /// show its operator.
    messages: []const []const u8 = &.{},
    /// Was `packages.json` actually read? False means the default layout is
    /// being assumed, which is only safe for packagist itself.
    discovered: bool = false,

    /// Packagist, whose layout is the default and needs no request.
    ///
    /// Not an assumption: `https://repo.packagist.org/packages.json` advertises
    /// `metadata-url: https://repo.packagist.org/p2/%package%.json` and
    /// `notify-batch: https://packagist.org/downloads/` — byte for byte what
    /// is hardcoded here (checked 2026-12-11). Fetching it on every resolve
    /// would buy one extra request and nothing else.
    pub const packagist: Protocol = .{
        .repo = default_repo,
        .notify_url = notification_url,
        .list_url = list_endpoint,
    };

    /// Can this repository have `name` at all?
    ///
    /// `available-packages` / `available-package-patterns` exist so a
    /// repository with a handful of packages need not serve a 404 per lookup.
    /// Composer skips the request entirely — and so the package is NOT found
    /// there even if a metadata file for it happens to exist, which is checked
    /// against composer 2.11.2 rather than assumed.
    pub fn serves(self: Protocol, name: []const u8) bool {
        if (!self.has_available_list) return true;
        for (self.available) |a| {
            if (std.ascii.eqlIgnoreCase(a, name)) return true;
        }
        for (self.patterns) |p| {
            if (manifest.nameMatches(p, name)) return true;
        }
        return false;
    }

    /// The metadata url for one package, `%package%` substituted.
    pub fn urlFor(self: Protocol, allocator: std.mem.Allocator, name: []const u8, dev: bool) ![]const u8 {
        // Composer asks for `vendor/name~dev` as the package name, not for a
        // `~dev` suffix on the url — which is the same string for the default
        // layout and NOT the same for `/dist/%package%.json?v=2`.
        const subject = if (dev)
            try std.fmt.allocPrint(allocator, "{s}~dev", .{name})
        else
            name;

        if (self.metadata_url.len == 0) {
            return std.fmt.allocPrint(allocator, "{s}/p2/{s}.json", .{
                util.trimSlash(self.repo), try lowered(allocator, subject),
            });
        }
        return urlFromTemplate(allocator, self.metadata_url, subject);
    }

    /// The versions this repository serves INSIDE its root file, if any.
    ///
    /// Two shapes are accepted because both are in the wild: the v1
    /// `{"name": {"1.0.0": {…}}}` map Satis writes, and the v2
    /// `{"name": [{…}, {…}]}` array a p2 document uses.
    pub fn inlineVersionsOf(
        self: Protocol,
        allocator: std.mem.Allocator,
        name: []const u8,
    ) !?[]const Candidate {
        const packages = self.inline_packages orelse return null;
        if (packages != .object) return null;

        const entry = packages.object.get(name) orelse return null;
        var out: std.ArrayList(Candidate) = .empty;

        switch (entry) {
            // A root file is never minified — `minified` applies to a p2
            // document — so every entry is complete as written.
            .array => |a| try expand(allocator, name, a.items, false, &out),
            .object => |o| {
                var it = o.iterator();
                while (it.next()) |e| {
                    if (e.value_ptr.* != .object) continue;
                    var merged = try e.value_ptr.object.clone(allocator);
                    // The map KEY is the version when the object omits it.
                    if (merged.get("version") == null) {
                        try merged.put(allocator, "version", .{ .string = e.key_ptr.* });
                    }
                    try out.append(allocator, .{
                        .name = strOf(merged, "name") orelse name,
                        .version = strOf(merged, "version") orelse continue,
                        .version_normalized = strOf(merged, "version_normalized") orelse "",
                        .kind = strOf(merged, "type") orelse "library",
                        .raw = .{ .object = merged },
                    });
                }
            },
            else => return null,
        }

        if (out.items.len == 0) return null;
        return try out.toOwnedSlice(allocator);
    }
};

/// Read a repository's `packages.json` and model what it serves.
///
/// Cached, because every lookup against the repository needs it and it changes
/// only when the repository is republished. A fetch failure falls back to a
/// stale copy and otherwise FAILS: the one thing this must never do is answer
/// "this repository has nothing", because the caller would then take the
/// packagist package of the same name.
pub fn discover(
    allocator: std.mem.Allocator,
    io: Io,
    cache_dir: []const u8,
    repo_url: []const u8,
    ttl_seconds: i64,
) !Protocol {
    const base = util.trimSlash(repo_url);
    if (base.len == 0) return Error.RepositoryUnavailable;

    const body = try rootBody(allocator, io, cache_dir, base, ttl_seconds);

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, body, .{}) catch {
        return Error.MalformedMetadata;
    };
    if (parsed != .object) return Error.MalformedMetadata;
    const obj = parsed.object;

    var p: Protocol = .{ .repo = base, .discovered = true };

    if (strValue(obj, "metadata-url")) |u| {
        p.metadata_url = try canonicalUrl(allocator, base, u);
    }
    if (strValue(obj, "notify-batch") orelse strValue(obj, "notify")) |u| {
        p.notify_url = try canonicalUrl(allocator, base, u);
    }
    if (strValue(obj, "list")) |u| {
        p.list_url = try canonicalUrl(allocator, base, u);
    }

    // `packages` is only PARTIAL content when a metadata-url is also declared;
    // on its own it is the whole repository. Either way it is read the same.
    if (obj.get("packages")) |v| {
        if (v == .object and v.object.count() > 0) p.inline_packages = v;
    }

    if (obj.get("available-packages")) |v| {
        if (v == .array and v.array.items.len > 0) {
            p.available = try stringsOf(allocator, v.array.items);
            p.has_available_list = true;
        }
    }
    if (obj.get("available-package-patterns")) |v| {
        if (v == .array and v.array.items.len > 0) {
            p.patterns = try stringsOf(allocator, v.array.items);
            p.has_available_list = true;
        }
    }

    // A v1-only repository. The order of this check matters: packagist's own
    // root file carries `providers-url` AND `metadata-url`, and Composer
    // discards the former when the latter is present — so looking for the v1
    // keys first would block on packagist itself.
    if (p.metadata_url.len == 0 and p.inline_packages == null) {
        for ([_][]const u8{ "providers", "provider-includes", "providers-url", "providers-lazy-url", "includes" }) |key| {
            if (obj.get(key) != null) {
                p.v1_layout = key;
                break;
            }
        }
    }

    // Noticed and NOT acted on. Named individually so the operator can decide;
    // `compat.repositoryProtocol` gives each one its own sentence, because each
    // costs something different.
    //
    // ## Five keys used to be in this list
    //
    // They were audited one by one against Composer 2.11.2's source, and none
    // of them belongs here:
    //
    //   * `security-advisories` and `filter` are ACTED ON. `policy.zig` reads
    //     both, the resolve gate blocks on both, and `audit` reports both. The
    //     warning said the opposite, about precisely the two keys that carry
    //     security data.
    //   * `metadata-changes-url` is not read by Composer 2.11.2 either. It
    //     appears in that version's `res/composer-repository-schema.json` and
    //     in no PHP file at all, so there is no divergence to report: composer
    //     keeps its metadata fresh with a conditional GET per document, not
    //     with a changes feed.
    //   * `search` reaches no surface of this package: `ppkg search` queries
    //     packagist directly whatever a project declares, so honouring the key
    //     would change nothing. `list` DOES now — `show --available` and
    //     `show --all` enumerate every declared repository through it, which
    //     is the only place either tool asks a repository for its contents
    //     rather than for one name.
    //
    // And all five are published by packagist's OWN root document (fetched
    // 2026-12-13: `list`, `search`, `providers-api`, `filter`,
    // `metadata-changes-url`, `security-advisories`). So the warning fired on
    // the reference repository, about itself, for every project that declares
    // packagist explicitly — six keys named, two of them falsely.
    {
        var ignored: std.ArrayList([]const u8) = .empty;
        if (obj.get("mirrors") != null) try ignored.append(allocator, "mirrors");
        if (obj.get("providers-api") != null) try ignored.append(allocator, "providers-api");
        // `includes` alongside a v2 layout: extra packages served from include
        // files this does not follow. Not the v1 block, but not nothing.
        if (p.v1_layout.len == 0 and obj.get("includes") != null) try ignored.append(allocator, "includes");
        p.ignored = try ignored.toOwnedSlice(allocator);
    }

    p.messages = try operatorMessages(allocator, obj);

    return p;
}

/// `warnings[]` / `infos[]`, plus the deprecated singular spellings.
///
/// The repository is addressing the operator — "this mirror is retiring", "use
/// the new url" — and dropping that is the kind of silence this package treats
/// as a defect. The `versions` constraint on each is NOT evaluated: it bounds
/// which composer versions should show the message, and this is not composer.
fn operatorMessages(allocator: std.mem.Allocator, obj: std.json.ObjectMap) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "warnings", "infos" }) |key| {
        const v = obj.get(key) orelse continue;
        if (v != .array) continue;
        for (v.array.items) |item| {
            if (item != .object) continue;
            if (strValue(item.object, "message")) |m| try out.append(allocator, m);
        }
    }
    for ([_][]const u8{ "warning", "info" }) |key| {
        if (strValue(obj, key)) |m| try out.append(allocator, m);
    }
    return out.toOwnedSlice(allocator);
}

/// `{repo}/packages.json`, from cache when fresh, else from the network.
fn rootBody(
    allocator: std.mem.Allocator,
    io: Io,
    cache_dir: []const u8,
    base: []const u8,
    ttl_seconds: i64,
) ![]const u8 {
    const dir = try std.fs.path.join(allocator, &.{ cache_dir, "metadata" });
    Dir.cwd().createDirPath(io, dir) catch {};

    const file_name = try std.fmt.allocPrint(allocator, "root-{s}.json", .{try slugOf(allocator, base)});
    const path = try std.fs.path.join(allocator, &.{ dir, file_name });

    if (fresh(io, path, ttl_seconds)) {
        if (Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024 * 1024)) catch null) |cached| {
            if (cached.len > 0) return cached;
        }
    }

    // `…/repo.json` is a complete url already — Composer only appends
    // `/packages.json` when the url has no `.json` in its path.
    const url = if (std.mem.indexOf(u8, base, ".json") != null)
        base
    else
        try std.fmt.allocPrint(allocator, "{s}/packages.json", .{base});

    const body = fetch.download(allocator, io, url) catch |err| {
        // Yesterday's copy of the layout is still the right layout. A MISS is
        // never recorded for this file: an empty root document would mean "this
        // repository serves nothing", which is the wrong answer for an hour.
        if (Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024 * 1024)) catch null) |stale| {
            if (stale.len > 0) {
                served_stale.store(true, .monotonic);
                return stale;
            }
        }
        if (err == fetch.Error.NetworkDisabled) return Error.NetworkDisabled;
        return Error.RepositoryUnavailable;
    };

    util.writeFileAtomic(io, path, body) catch {};
    return body;
}

/// `ComposerRepository::canonicalizeUrl` — a leading `/` is relative to the
/// repository's SCHEME AND HOST, not to its path, and anything else is taken
/// as already absolute.
fn canonicalUrl(allocator: std.mem.Allocator, base: []const u8, url: []const u8) ![]const u8 {
    if (url.len == 0) return base;
    if (url[0] != '/') return url;

    // `{^[^:]++://[^/]*+}` — scheme and authority of the repository url.
    const scheme_end = std.mem.indexOf(u8, base, "://") orelse return base;
    const after = scheme_end + 3;
    const slash = std.mem.indexOfScalarPos(u8, base, after, '/') orelse base.len;
    return std.fmt.allocPrint(allocator, "{s}{s}", .{ base[0..slash], url });
}

/// A repository url as one cache filename. Distinct per repository, which is
/// the point: two repositories serving `acme/lib` must not share a cache entry.
fn slugOf(allocator: std.mem.Allocator, url: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var last_dash = false;
    for (url) |c| {
        const ok = std.ascii.isAlphanumeric(c) or c == '.' or c == '-';
        if (ok) {
            try out.append(allocator, std.ascii.toLower(c));
            last_dash = false;
        } else if (!last_dash) {
            try out.append(allocator, '-');
            last_dash = true;
        }
    }
    const text = try out.toOwnedSlice(allocator);
    // Long enough to collide only on a shared 120-character prefix, short
    // enough to stay inside every filesystem's name limit.
    return if (text.len > 120) text[0..120] else text;
}

/// One package's document url, from a `%package%` template.
///
/// The one place a package name becomes a url, so the two rules composer applies
/// are applied once, here: the name is LOWERCASED
/// (`ComposerRepository::startCachedAsyncDownload` does `strtolower($fileName)`
/// before the substitution) and EVERY `%package%` is replaced, not the first.
///
/// Lowercasing matters because nothing upstream does it. A project may write
/// `Monolog/Monolog` in `require`, and a repository serving its documents off a
/// case-sensitive filesystem answers only the lowercase path — packagist happens
/// to route either, which is exactly why this stayed invisible.
pub fn urlFromTemplate(
    allocator: std.mem.Allocator,
    template: []const u8,
    name: []const u8,
) ![]const u8 {
    return substitute(allocator, template, "%package%", try lowered(allocator, name));
}

/// ASCII lowercase, as PHP's `strtolower` does it for a package name.
fn lowered(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    const out = try allocator.alloc(u8, name.len);
    for (name, 0..) |c, i| out[i] = std.ascii.toLower(c);
    return out;
}

/// Every occurrence of `needle` replaced — `%package%` appears twice in some
/// hand-written `metadata-url` values, and once is not enough.
fn substitute(
    allocator: std.mem.Allocator,
    subject: []const u8,
    needle: []const u8,
    with: []const u8,
) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = subject;
    while (std.mem.indexOf(u8, rest, needle)) |at| {
        try out.appendSlice(allocator, rest[0..at]);
        try out.appendSlice(allocator, with);
        rest = rest[at + needle.len ..];
    }
    try out.appendSlice(allocator, rest);
    return out.toOwnedSlice(allocator);
}

fn stringsOf(allocator: std.mem.Allocator, items: []const std.json.Value) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (items) |item| if (item == .string) try out.append(allocator, item.string);
    return out.toOwnedSlice(allocator);
}

fn strValue(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| if (s.len > 0) s else null,
        else => null,
    };
}

pub const Options = struct {
    /// Include dev branches (`~dev.json`). Off unless a constraint needs one,
    /// since it doubles the requests for a resolution that usually wants tags.
    dev: bool = false,
    /// How long a cached metadata file is trusted, in seconds.
    ///
    /// Metadata is MUTABLE — a new release changes it — so unlike an archive
    /// (keyed by an immutable sha) it cannot be cached forever. An hour keeps a
    /// multi-package resolution to one request per package while staying fresh
    /// enough that a release published this morning is visible this afternoon.
    ttl_seconds: i64 = 3600,
    repo: []const u8 = default_repo,
    /// What `discover` learned about this repository, when it was asked.
    ///
    /// Null means "assume the v2 default layout", which is right for packagist
    /// and a guess anywhere else — so the resolver discovers every DECLARED
    /// repository and passes the result here. A pointer because `Options` is
    /// copied into every worker thread and the protocol is read-only.
    protocol: ?*const Protocol = null,
};

/// Every known version of `name`, newest first.
pub fn versionsOf(
    allocator: std.mem.Allocator,
    io: Io,
    cache_dir: []const u8,
    name: []const u8,
    opts: Options,
) ![]const Candidate {
    if (opts.protocol) |p| {
        // Asked and answered without a request: the repository published the
        // list of what it has, and this name is not on it.
        if (!p.serves(name)) return Error.NotInRepository;

        // Served from the root document — Satis writes a small repository this
        // way, and Composer prefers these over a metadata request too.
        if (try p.inlineVersionsOf(allocator, name)) |inline_list| {
            return stamped(allocator, inline_list, p.*);
        }
    }

    var out: std.ArrayList(Candidate) = .empty;

    try collectInto(allocator, io, cache_dir, name, opts, false, &out);
    if (opts.dev) try collectInto(allocator, io, cache_dir, name, opts, true, &out);

    if (out.items.len == 0) {
        // The repository PUBLISHED that it has this package and then did not
        // serve it. That is a broken repository, not an absent package — and
        // the difference decides whether the caller may go on to the next
        // repository, because going on means installing somebody else's
        // package of the same name.
        //
        // A repository that declares an available-packages list is held to it:
        // it said it serves this name, so an empty result is the repository's
        // fault and not the package's. The HTTP status now carries the same
        // distinction for every repository — `fetch.Error.NotFound` is an
        // authoritative 404 and anything else fails closed in `metadataBody` —
        // so this check is the stricter of two guards, not the only one.
        if (opts.protocol) |p| {
            if (p.has_available_list) return Error.RepositoryUnavailable;
        }
        return Error.MetadataUnavailable;
    }

    const all = try out.toOwnedSlice(allocator);
    if (opts.protocol) |p| return stamped(allocator, all, p.*);
    return all;
}

/// Record which repository served each candidate, for the lock.
fn stamped(
    allocator: std.mem.Allocator,
    list: []const Candidate,
    protocol: Protocol,
) ![]const Candidate {
    const out = try allocator.alloc(Candidate, list.len);
    for (list, out) |src, *dst| {
        dst.* = src;
        dst.notify_url = protocol.notify_url orelse "";
    }
    return out;
}

fn collectInto(
    allocator: std.mem.Allocator,
    io: Io,
    cache_dir: []const u8,
    name: []const u8,
    opts: Options,
    dev: bool,
    out: *std.ArrayList(Candidate),
) !void {
    const body = metadataBody(allocator, io, cache_dir, name, opts, dev) catch |err| switch (err) {
        // The repository itself could not be asked. Propagate: the caller has
        // to stop the search for this name rather than let a lower-priority
        // repository answer it.
        Error.RepositoryUnavailable, Error.NetworkDisabled => return err,
        // Anything else means this document is not there. For `~dev.json` that
        // is the ordinary case — most packages publish no dev branches — and
        // for the tagged document it means the repository was asked and has no
        // package by that name.
        else => return,
    };

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, body, .{}) catch {
        return Error.MalformedMetadata;
    };
    if (parsed != .object) return Error.MalformedMetadata;

    const packages = parsed.object.get("packages") orelse return Error.MalformedMetadata;
    if (packages != .object) return Error.MalformedMetadata;

    const list = packages.object.get(name) orelse return;
    if (list != .array) return;

    const minified = if (parsed.object.get("minified")) |m| m == .string else false;
    try expand(allocator, name, list.array.items, minified, out);
}

/// Walk the version array, carrying forward fields the minified form omits.
fn expand(
    allocator: std.mem.Allocator,
    name: []const u8,
    items: []const std.json.Value,
    minified: bool,
    out: *std.ArrayList(Candidate),
) !void {
    // The accumulator every later entry is a diff against.
    var current: std.json.ObjectMap = .empty;
    var have_current = false;

    for (items) |item| {
        if (item != .object) continue;

        var merged: std.json.ObjectMap = undefined;
        if (!minified or !have_current) {
            merged = try item.object.clone(allocator);
            have_current = true;
        } else {
            merged = try current.clone(allocator);
            var it = item.object.iterator();
            while (it.next()) |e| {
                // `"__unset"` is a deletion, not a value — storing it would give
                // the version a `require` of the literal string "__unset".
                if (e.value_ptr.* == .string and std.mem.eql(u8, e.value_ptr.string, "__unset")) {
                    _ = merged.orderedRemove(e.key_ptr.*);
                    continue;
                }
                try merged.put(allocator, e.key_ptr.*, e.value_ptr.*);
            }
        }
        current = merged;

        const value: std.json.Value = .{ .object = merged };
        try out.append(allocator, .{
            .name = strOf(merged, "name") orelse name,
            .version = strOf(merged, "version") orelse continue,
            .version_normalized = strOf(merged, "version_normalized") orelse "",
            .kind = strOf(merged, "type") orelse "library",
            .raw = value,
        });
    }
}

fn strOf(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

/// The metadata document, from cache when fresh enough, else from the network.
fn metadataBody(
    allocator: std.mem.Allocator,
    io: Io,
    cache_dir: []const u8,
    name: []const u8,
    opts: Options,
    dev: bool,
) ![]const u8 {
    const dir = try std.fs.path.join(allocator, &.{ cache_dir, "metadata" });
    Dir.cwd().createDirPath(io, dir) catch {};

    // The repository is part of the cache KEY, not just of the url. Two
    // repositories can both publish `acme/lib`, and a cache keyed by package
    // name alone answers a lookup against the private one with whatever the
    // public one put there first — the same wrong-source failure one level
    // down. The default repository keeps the bare name so an existing cache
    // stays valid.
    const prefix = if (std.mem.eql(u8, util.trimSlash(opts.repo), default_repo))
        ""
    else
        try std.fmt.allocPrint(allocator, "{s}-", .{try slugOf(allocator, util.trimSlash(opts.repo))});

    const file_name = try std.fmt.allocPrint(allocator, "{s}{s}{s}.json", .{
        prefix,
        try flatten(allocator, name),
        if (dev) "~dev" else "",
    });
    const path = try std.fs.path.join(allocator, &.{ dir, file_name });

    if (fresh(io, path, opts.ttl_seconds)) {
        if (Dir.cwd().readFileAlloc(io, path, allocator, .limited(32 * 1024 * 1024)) catch null) |cached| {
            // A zero-byte file is a recorded MISS — see the write below.
            if (cached.len == 0) return Error.MetadataUnavailable;
            return cached;
        }
    }

    // The layout the repository DECLARED, when it was asked; the v2 convention
    // otherwise. `/p2/<name>.json` is packagist's answer to the same question.
    const url = if (opts.protocol) |p|
        try p.urlFor(allocator, name, dev)
    else
        try std.fmt.allocPrint(allocator, "{s}/p2/{s}{s}.json", .{
            util.trimSlash(opts.repo),
            name,
            if (dev) "~dev" else "",
        });

    const body = fetch.download(allocator, io, url) catch |err| {
        // A stale copy beats no copy: the network may simply be absent, and a
        // resolution against yesterday's metadata is far more useful than a
        // failure.
        if (Dir.cwd().readFileAlloc(io, path, allocator, .limited(32 * 1024 * 1024)) catch null) |stale| {
            if (stale.len > 0) {
                served_stale.store(true, .monotonic);
                return stale;
            }
        }

        // Offline mode, with nothing cached. Before the `NotFound` branch
        // below, and that order is the whole point: a refused request must
        // NEVER be recorded as an absence. The miss is written as an empty
        // file under the same TTL, so one refusal would answer "no such
        // package" for the next hour of runs — including runs made with the
        // network back on.
        if (err == fetch.Error.NetworkDisabled) return Error.NetworkDisabled;

        // Nothing cached, and the repository did not say "no such document" —
        // it said nothing we can interpret. FAIL CLOSED: report that this
        // repository could not be queried, so the search stops instead of
        // continuing to one that would serve another package of this name.
        //
        // Recording a miss here would be worse than a wrong answer once: the
        // empty file is cached under the same TTL, so one 500 would answer
        // "this package does not exist" for the next hour of runs.
        //
        // `curl` carries the status no further than its exit code (it is used
        // only for a client-certificate, a custom CA bundle or `disable-tls`),
        // so a host on that path never produces `NotFound` and always takes
        // this branch. Conservative, never wrong.
        if (err != fetch.Error.NotFound) return Error.RepositoryUnavailable;

        // Record the ABSENCE, as an empty file under the same TTL.
        //
        // Most packages have no `~dev.json` — it exists only where a repository
        // publishes dev branches — so a project resolving with dev branches
        // enabled asks for a document that is not there once per package. Not
        // recording the miss meant re-asking on every single run: measured at
        // ten seconds of pure 404s on a 189-package closure whose metadata was
        // otherwise entirely cached.
        util.writeFileAtomic(io, path, "") catch {};
        return Error.MetadataUnavailable;
    };

    util.writeFileAtomic(io, path, body) catch {};
    return body;
}

/// `vendor/name` → `vendor-name`, so it is one flat filename.
fn flatten(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    const out = try allocator.dupe(u8, name);
    for (out) |*c| if (c.* == '/') {
        c.* = '-';
    };
    return out;
}

/// Did this process serve any metadata from a STALE cached copy?
///
/// Composer says when it does — `"<url> could not be fully loaded (<reason>),
/// package information was loaded from the local cache and may be out of
/// date"` — and this did not, which made the most consequential thing a
/// resolve can do silent: a lock written from last week's metadata is
/// indistinguishable, in the output, from one written from today's. A flag
/// rather than a message here because this module prints nothing; `resolve`
/// reports it.
///
/// A FLAG and not a count, deliberately. One document is read more than once
/// per run — the warm pass fetches it and the solver reads it again — so a
/// counter said "2 metadata documents" for a project with exactly one, which
/// is a false sentence in the place where the output is meant to be trusted.
/// Counting distinct documents would need a shared set behind a mutex, for a
/// number that changes nothing the reader does.
///
/// Atomic because `prefetch` fetches metadata on a worker pool, so the stale
/// branch is reached from several threads at once.
pub var served_stale: std.atomic.Value(bool) = .init(false);

fn fresh(io: Io, path: []const u8, ttl_seconds: i64) bool {
    if (ttl_seconds <= 0) return false;
    const st = Dir.cwd().statFile(io, path, .{}) catch return false;

    const now = std.Io.Timestamp.now(io, .real).nanoseconds;
    const age_ns = now - @as(i96, st.mtime.nanoseconds);
    if (age_ns < 0) return true; // clock skew — trust it rather than refetch
    return age_ns < @as(i96, ttl_seconds) * std.time.ns_per_s;
}

// ── parallel warm ─────────────────────────────────────────────────────────────

/// Fetch metadata for many packages concurrently, into the cache.
///
/// The solver looks packages up one at a time as it discovers them, and each
/// miss is a round trip. On a 107-package graph that is ~200 sequential
/// requests — the same latency problem the archive downloader had, with the
/// same fix. Nothing here changes what the solver decides; it only means the
/// lookups hit a warm cache.
///
/// Failures are silent by design: a name that does not exist on Packagist (a
/// path repository, a private package) is not an error at this stage, and the
/// solver will report it properly if it turns out to matter.
pub fn warm(
    allocator: std.mem.Allocator,
    io: Io,
    cache_dir: []const u8,
    names: []const []const u8,
    opts: Options,
    workers: usize,
) usize {
    if (names.len == 0) return 0;

    var shared: Warm = .{
        .io = io,
        .cache_dir = cache_dir,
        .names = names,
        .opts = opts,
        .next = .init(0),
        .done = .init(0),
    };

    const n = @min(@max(workers, 1), names.len);
    if (n == 1) {
        warmWork(&shared);
        return shared.done.load(.monotonic);
    }

    var threads: [fetch.max_workers]std.Thread = undefined;
    var started: usize = 0;
    while (started < n and started < fetch.max_workers) : (started += 1) {
        threads[started] = std.Thread.spawn(.{}, warmWork, .{&shared}) catch break;
    }
    warmWork(&shared);
    for (threads[0..started]) |t| t.join();

    _ = allocator;
    return shared.done.load(.monotonic);
}

const Warm = struct {
    io: Io,
    cache_dir: []const u8,
    names: []const []const u8,
    opts: Options,
    next: std.atomic.Value(usize),
    done: std.atomic.Value(usize),
};

fn warmWork(shared: *Warm) void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();

    while (true) {
        const i = shared.next.fetchAdd(1, .monotonic);
        if (i >= shared.names.len) return;

        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        const name = shared.names[i];

        _ = metadataBody(a, shared.io, shared.cache_dir, name, shared.opts, false) catch {};
        if (shared.opts.dev) {
            _ = metadataBody(a, shared.io, shared.cache_dir, name, shared.opts, true) catch {};
        }
        _ = shared.done.fetchAdd(1, .monotonic);
    }
}

// ── tests ─────────────────────────────────────────────────────────────────────

const testing = std.testing;

fn expandOf(a: std.mem.Allocator, src: []const u8, minified: bool) ![]const Candidate {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, src, .{});
    var out: std.ArrayList(Candidate) = .empty;
    try expand(a, "acme/lib", parsed.array.items, minified, &out);
    return out.toOwnedSlice(a);
}

test "minified entries inherit the fields they omit" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Exactly the shape packagist returns: the first entry complete, the rest
    // diffs. Without expansion, 2.0.0 would look like a package that requires
    // nothing at all.
    const got = try expandOf(a,
        \\[{"name":"acme/lib","version":"3.0.0","type":"library","require":{"php":">=8.0"},
        \\  "dist":{"type":"zip","url":"u3"}},
        \\ {"version":"2.0.0","dist":{"type":"zip","url":"u2"}}]
    , true);

    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expectEqualStrings("2.0.0", got[1].version);
    try testing.expectEqualStrings("acme/lib", got[1].name);

    const reqs = try got[1].requires(a);
    try testing.expectEqual(@as(usize, 1), reqs.len);
    try testing.expectEqualStrings("php", reqs[0].name);
    try testing.expectEqualStrings(">=8.0", reqs[0].constraint);
}

test "__unset removes an inherited field rather than setting it to a string" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const got = try expandOf(a,
        \\[{"name":"acme/lib","version":"2.0.0","require":{"php":">=8.0"}},
        \\ {"version":"1.0.0","require":"__unset"}]
    , true);

    try testing.expectEqual(@as(usize, 0), (try got[1].requires(a)).len);
    // And the earlier version keeps what it declared.
    try testing.expectEqual(@as(usize, 1), (try got[0].requires(a)).len);
}

test "a non-minified document is taken at face value" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const got = try expandOf(a,
        \\[{"name":"acme/lib","version":"2.0.0","require":{"php":">=8.0"}},
        \\ {"name":"acme/lib","version":"1.0.0"}]
    , false);

    // No inheritance: 1.0.0 genuinely declares nothing.
    try testing.expectEqual(@as(usize, 0), (try got[1].requires(a)).len);
}

test "package names flatten to one cache filename" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("psr-log", try flatten(arena.allocator(), "psr/log"));
}

// ── tests: the repository protocol ────────────────────────────────────────────

/// Discover against a cache that has been seeded by hand, so the test is
/// offline: `rootBody` reads a fresh cache file and never reaches the network.
fn discoverFromCache(
    a: std.mem.Allocator,
    io: Io,
    cache_dir: []const u8,
    repo: []const u8,
    root_json: []const u8,
) !Protocol {
    const dir = try std.fs.path.join(a, &.{ cache_dir, "metadata" });
    try Dir.cwd().createDirPath(io, dir);
    const name = try std.fmt.allocPrint(a, "root-{s}.json", .{try slugOf(a, util.trimSlash(repo))});
    try util.writeFileAtomic(io, try std.fs.path.join(a, &.{ dir, name }), root_json);
    return discover(a, io, cache_dir, repo, 3600);
}

test "metadata-url is honoured, with %package% substituted" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const p: Protocol = .{ .repo = "https://satis.example", .metadata_url = "https://satis.example/dist/%package%.json" };
    try testing.expectEqualStrings(
        "https://satis.example/dist/acme/lib.json",
        try p.urlFor(a, "acme/lib", false),
    );
    // A dev lookup asks for the package name with `~dev` on it — not for a
    // url with a suffix bolted on, which is the same string here and a
    // different one for any metadata-url carrying a query.
    try testing.expectEqualStrings(
        "https://satis.example/dist/acme/lib~dev.json",
        try p.urlFor(a, "acme/lib", true),
    );

    // No metadata-url: the v2 convention, exactly as before this existed.
    const bare: Protocol = .{ .repo = "https://satis.example/" };
    try testing.expectEqualStrings(
        "https://satis.example/p2/acme/lib.json",
        try bare.urlFor(a, "acme/lib", false),
    );
}

test "a leading-slash metadata-url is relative to the host, not to the path" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // `ComposerRepository::canonicalizeUrl` matches `{^[^:]++://[^/]*+}` — so
    // the repository's own path segment is DROPPED. Getting this wrong points
    // every metadata request at a path that 404s.
    try testing.expectEqualStrings(
        "https://satis.example/dist/%package%.json",
        try canonicalUrl(a, "https://satis.example/private/repo", "/dist/%package%.json"),
    );
    // Not leading with a slash: already absolute, used as written.
    try testing.expectEqualStrings(
        "https://cdn.example/p2/%package%.json",
        try canonicalUrl(a, "https://satis.example", "https://cdn.example/p2/%package%.json"),
    );
}

test "discovery reads metadata-url, notify-batch and the available list" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // `tmpDir` roots itself under the local cache; the sub-path is the only
    // handle on it the Io.Dir API exposes.
    const cache = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });

    const p = try discoverFromCache(a, io, cache, "https://satis.example",
        \\{"metadata-url":"/dist/%package%.json",
        \\ "notify-batch":"/downloads/",
        \\ "available-packages":["acme/lib"],
        \\ "available-package-patterns":["private/*"]}
    );

    try testing.expect(p.discovered);
    try testing.expectEqualStrings("https://satis.example/dist/%package%.json", p.metadata_url);
    try testing.expectEqualStrings("https://satis.example/downloads/", p.notify_url.?);
    try testing.expectEqualStrings("", p.v1_layout);

    // Recorded against composer 2.11.2: a name outside both lists is not
    // requested at all, and the resolve fails even though the metadata file
    // for it exists on the server.
    try testing.expect(p.has_available_list);
    try testing.expect(p.serves("acme/lib"));
    try testing.expect(p.serves("ACME/LIB"));
    try testing.expect(p.serves("private/thing"));
    try testing.expect(!p.serves("acme/other"));
}

test "a repository with no available list is asked about everything" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // `tmpDir` roots itself under the local cache; the sub-path is the only
    // handle on it the Io.Dir API exposes.
    const cache = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });

    const p = try discoverFromCache(a, io, cache, "https://satis.example",
        \\{"metadata-url":"/dist/%package%.json"}
    );
    try testing.expect(!p.has_available_list);
    try testing.expect(p.serves("anything/at-all"));
}

test "packages inside the root document are served from it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // `tmpDir` roots itself under the local cache; the sub-path is the only
    // handle on it the Io.Dir API exposes.
    const cache = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });

    // Satis writes a small repository exactly like this, with no metadata-url
    // at all — composer 2.11.2 resolves it from `packages.json` in ONE request
    // (verified against a local server's access log).
    const p = try discoverFromCache(a, io, cache, "https://satis.example",
        \\{"packages":{"acme/lib":{
        \\   "1.4.0":{"name":"acme/lib","version":"1.4.0","type":"library","require":{"php":">=8.1"}},
        \\   "1.5.0":{"name":"acme/lib","version":"1.5.0","type":"library"}}}}
    );

    try testing.expectEqualStrings("", p.v1_layout);
    const got = (try p.inlineVersionsOf(a, "acme/lib")).?;
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expectEqualStrings("1.4.0", got[0].version);
    try testing.expectEqual(@as(usize, 1), (try got[0].requires(a)).len);

    // A name the document does not carry is not invented.
    try testing.expect((try p.inlineVersionsOf(a, "acme/other")) == null);
}

test "a v1-only repository is recorded as such, and packagist is not" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // `tmpDir` roots itself under the local cache; the sub-path is the only
    // handle on it the Io.Dir API exposes.
    const cache = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });

    const v1 = try discoverFromCache(a, io, cache, "https://old.example",
        \\{"providers-url":"/p/%package%$%hash%.json","providers":{"acme/lib":{"sha256":"x"}}}
    );
    try testing.expectEqualStrings("providers", v1.v1_layout);

    // packagist.org's own root file carries `providers-url` ALONGSIDE
    // `metadata-url` (fetched 2026-12-11). Checking the v1 keys first would
    // block on packagist itself — Composer discards them when metadata-url is
    // present, and so does this.
    const packagist_shape = try discoverFromCache(a, io, cache, "https://repo.packagist.org",
        \\{"packages":[],"notify-batch":"https://packagist.org/downloads/",
        \\ "providers-url":"/p/%package%$%hash%.json",
        \\ "metadata-url":"https://repo.packagist.org/p2/%package%.json",
        \\ "search":"https://packagist.org/search.json?q=%query%","list":"https://packagist.org/packages/list.json",
        \\ "security-advisories":{"metadata":true,"api-url":"https://packagist.org/api/security-advisories/"},
        \\ "warning":"Support for Composer 1 has been shutdown"}
    );
    try testing.expectEqualStrings("", packagist_shape.v1_layout);
    try testing.expectEqualStrings("https://repo.packagist.org/p2/%package%.json", packagist_shape.metadata_url);
    // An empty `packages: []` is not inline content.
    try testing.expect(packagist_shape.inline_packages == null);
    // PACKAGIST RAISES NOTHING. Its root declares `search`, `list`,
    // `security-advisories`, `providers-api`, `filter` and
    // `metadata-changes-url`, and not one of them is a divergence worth telling
    // an operator about: two are acted on, one composer does not read either,
    // and two reach no surface of this package. A project that declares
    // packagist explicitly used to get a warning naming six keys, about the
    // repository this tool is measured against.
    try testing.expectEqual(@as(usize, 0), packagist_shape.ignored.len);

    // A repository declaring one that IS a divergence still raises it.
    const mirrored = try discoverFromCache(a, io, cache, "https://satis.example",
        \\{"metadata-url":"https://satis.example/p2/%package%.json",
        \\ "mirrors":[{"dist-url":"https://mirror.example/%package%/%reference%.zip","preferred":true}],
        \\ "security-advisories":{"metadata":true}}
    );
    try testing.expectEqual(@as(usize, 1), mirrored.ignored.len);
    try testing.expect(util.contains(mirrored.ignored, "mirrors"));
    // Acted on, so never reported as unsupported: `policy.repoPolicy` reads it.
    try testing.expect(!util.contains(mirrored.ignored, "security-advisories"));

    // The message the repository wants its operator to see.
    try testing.expectEqual(@as(usize, 1), packagist_shape.messages.len);
}

test "an unreachable repository is RepositoryUnavailable, never 'has nothing'" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // `tmpDir` roots itself under the local cache; the sub-path is the only
    // handle on it the Io.Dir API exposes.
    const cache = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });

    // Nothing cached and nothing resolvable: `fetch.download` fails on a host
    // that cannot exist, and the answer is the distinction R6 demands — the
    // repository was never queried, as opposed to queried and empty.
    // Plain HTTP to a non-local host is refused by `fetch` before a socket is
    // opened, so this reaches the failure path without a request: nothing
    // cached, nothing fetchable. The answer is the distinction R6 demands —
    // the repository was never queried, as opposed to queried and empty.
    try testing.expectError(
        Error.RepositoryUnavailable,
        discover(a, io, cache, "http://private.example", 3600),
    );
}

test "a filtered-out name is NotInRepository, not a missing package" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // `tmpDir` roots itself under the local cache; the sub-path is the only
    // handle on it the Io.Dir API exposes.
    const cache = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });

    const p: Protocol = .{
        .repo = "https://satis.example",
        .metadata_url = "https://satis.example/dist/%package%.json",
        .available = &.{"acme/lib"},
        .has_available_list = true,
    };
    try testing.expectError(
        Error.NotInRepository,
        versionsOf(a, io, cache, "acme/other", .{ .repo = p.repo, .protocol = &p }),
    );
}

test "two repositories serving one name do not share a cache entry" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // `tmpDir` roots itself under the local cache; the sub-path is the only
    // handle on it the Io.Dir API exposes.
    const cache = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });

    const dir = try std.fs.path.join(a, &.{ cache, "metadata" });
    try Dir.cwd().createDirPath(io, dir);

    // The private repository's copy, written where ITS cache key points.
    const slug = try slugOf(a, "https://satis.example");
    try util.writeFileAtomic(io, try std.fs.path.join(a, &.{ dir, try std.fmt.allocPrint(a, "{s}-acme-lib.json", .{slug}) }),
        \\{"packages":{"acme/lib":[{"name":"acme/lib","version":"9.9.9","type":"library"}]}}
    );
    // And packagist's, under the bare name the default repository has always
    // used.
    try util.writeFileAtomic(io, try std.fs.path.join(a, &.{ dir, "acme-lib.json" }),
        \\{"packages":{"acme/lib":[{"name":"acme/lib","version":"1.0.0","type":"library"}]}}
    );

    const private_versions = try versionsOf(a, io, cache, "acme/lib", .{ .repo = "https://satis.example" });
    try testing.expectEqualStrings("9.9.9", private_versions[0].version);

    const public_versions = try versionsOf(a, io, cache, "acme/lib", .{});
    try testing.expectEqualStrings("1.0.0", public_versions[0].version);
}

test "urlFromTemplate: every %package%, and the name lowercased" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // TWICE. The advisory path had its own copy that replaced the first only,
    // so a template of this shape fetched a url with a literal `%package%` left
    // in it — which 404s, and the advisory branch then read a 404 as "this
    // package has no advisories".
    try testing.expectEqualStrings(
        "https://r.test/acme/lib/acme/lib.json",
        try urlFromTemplate(a, "https://r.test/%package%/%package%.json", "acme/lib"),
    );

    // Lowercased, as `strtolower($fileName)` does before the substitution. A
    // project may write this in `require`, and a repository serving documents
    // off a case-sensitive filesystem answers only the lowercase path.
    try testing.expectEqualStrings(
        "https://r.test/p2/monolog/monolog.json",
        try urlFromTemplate(a, "https://r.test/p2/%package%.json", "Monolog/MonoLog"),
    );

    // A template with no placeholder is returned as it is. The old advisory
    // copy did the same, which meant ONE url was asked about every package in
    // the project and its answer read as each of their advisories in turn; it
    // is harmless here only because the caller fetches per package either way.
    try testing.expectEqualStrings(
        "https://r.test/all.json",
        try urlFromTemplate(a, "https://r.test/all.json", "acme/lib"),
    );
}

test "Protocol.urlFor: the same rules reach the metadata path" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const p: Protocol = .{
        .repo = "https://r.test",
        .metadata_url = "https://r.test/p2/%package%.json",
    };
    try testing.expectEqualStrings(
        "https://r.test/p2/acme/lib.json",
        try p.urlFor(a, "Acme/Lib", false),
    );
    // `~dev` is part of the package NAME composer asks for, not a url suffix.
    try testing.expectEqualStrings(
        "https://r.test/p2/acme/lib~dev.json",
        try p.urlFor(a, "Acme/Lib", true),
    );

    // And the default layout, for a repository that declares no metadata-url.
    const bare: Protocol = .{ .repo = "https://r.test/" };
    try testing.expectEqualStrings(
        "https://r.test/p2/acme/lib.json",
        try bare.urlFor(a, "Acme/Lib", false),
    );
}
