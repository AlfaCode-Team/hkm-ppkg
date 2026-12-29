//! `audit`, and `search` — the packagist search index the `search` command reads.
//!
//! `audit` asks each composer repository the project consults which of the
//! locked or installed versions have a published security advisory. It follows
//! Composer's `Auditor` and `RepositorySet::getMatchingSecurityAdvisories`:
//!
//!   * sources are the repositories `policy.installRepos` names, read through
//!     `policy.repoPolicy`. A repository's `security-advisories` block is read
//!     ONLY when its root document also carries `metadata-url`, which is where
//!     Composer's `ComposerRepository` parses that block (recorded against 2.11.2
//!     in test/parity/audit).
//!   * the advisory data is fetched and matched by `policy.advisoriesFor` and
//!     the `affectedVersions` constraint, so the request names packages, never
//!     versions.
//!   * the ignore rules are Composer's AUDIT rules (`onAudit`), which differ from
//!     the gate's block rules — the same data, read with the other flag.
//!
//! Output follows Composer's four formats; `table` is ppkg's own layout and is
//! not claimed to match Composer's table rendering.

const std = @import("std");
const fetch = @import("fetch.zig");
const manifest = @import("manifest.zig");
const packagist = @import("packagist.zig");
const policy = @import("policy.zig");
const inspect = @import("inspect.zig");
const settings = @import("settings.zig");
const phpjson = @import("phpjson.zig");
const constraint = @import("constraint.zig");
const util = @import("util.zig");
const prompt = @import("report.zig");

const Io = std.Io;
const EnvMap = std.process.Environ.Map;

/// The packagist site `search` queries. Audit does not use it: audit reads each
/// repository's own `packages.json`, packagist's included.
pub const default_repo = "https://packagist.org";

pub const Format = enum {
    table,
    plain,
    json,
    summary,

    pub fn of(text: []const u8) ?Format {
        return std.meta.stringToEnum(Format, text);
    }
};

pub const Options = struct {
    /// `--no-dev` clears this.
    dev: bool = true,
    /// `--locked`: audit the lock file rather than vendor/.
    locked: bool = false,
    /// `--direct` / `-D`.
    direct: bool = false,
    format: Format = .table,
    /// `--ignore-severity`, repeatable.
    ignore_severity: []const []const u8 = &.{},
    /// `--abandoned`; null means `policy.abandoned.audit` decides.
    abandoned: ?policy.Audit = null,
    /// `--ignore-unreachable`.
    ignore_unreachable: bool = false,
};

/// The advisory API is queried with a package NAME list; the versions stay
/// local, so the request is not an inventory of what the project runs.
const MetaCtx = struct {
    template: []const u8,

    /// The advisory document url for one package.
    ///
    /// This was a second, weaker copy of `packagist.Protocol.urlFor`: it
    /// replaced only the FIRST `%package%` — while `packagist.substitute`, which
    /// the metadata path uses, replaces every one, and its comment says why
    /// ("`%package%` appears twice in some hand-written `metadata-url` values,
    /// and once is not enough") — and it returned the template UNCHANGED when
    /// there was no placeholder at all, which would have asked one url about
    /// every package in the project and read the answer as each of their
    /// advisories in turn. It now calls the same substitution, and lowercases
    /// the name first as composer does (`ComposerRepository.php`,
    /// `startCachedAsyncDownload`: `strtolower` then `str_replace`).
    pub fn urlFor(self: MetaCtx, allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
        return packagist.urlFromTemplate(allocator, self.template, name);
    }
};

const Hit = struct {
    package: []const u8,
    version: []const u8,
    f: policy.Finding,
};

const Ignored = struct {
    hit: Hit,
    reason: ?[]const u8,
};

const Abandoned = struct {
    name: []const u8,
    /// Null for `abandoned: true`, which names no replacement.
    replacement: ?[]const u8,
};

/// `hkm ppkg audit` — Composer's `AuditCommand` and `Auditor::audit`.
pub fn audit(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    opts: Options,
) !u8 {
    const root = (try manifest.readRoot(allocator, io, env, root_dir)) orelse manifest.Manifest{};
    const st = settings.load(allocator, io, env, root_dir);
    const cfg = policy.fromSettings(allocator, st, env) catch {
        prompt.err(try std.fmt.allocPrint(allocator, "config.policy cannot be read: {s}.", .{policy.refusal}));
        return 1;
    };
    // `policy.malware.ignore-source` is not in `policy.Config`; read it here.
    const ignore_source = malwareIgnoreSource(allocator, st) catch {
        prompt.err("policy.malware.ignore-source must be a list of source names.");
        return 1;
    };

    // ── the packages audited ──────────────────────────────────────────────────
    const empty: []const inspect.Installed = &.{};
    var pkgs: []const inspect.Installed = inspect.packagesFor(allocator, io, env, root_dir, .{
        .locked = opts.locked,
        .no_dev = !opts.dev,
    }) catch |e| switch (e) {
        error.NoInstalledJson => empty,
        error.NoLockFile, error.MalformedLock => {
            prompt.err("Valid composer.json and composer.lock files are required to run this command with --locked");
            return 1;
        },
        else => {
            prompt.err(try std.fmt.allocPrint(allocator, "The installed packages could not be read: {s}.", .{@errorName(e)}));
            return 1;
        },
    };

    if (pkgs.len == 0) {
        if (root.require.len > 0 or (opts.dev and root.require_dev.len > 0)) {
            prompt.err("No installed packages found. Please run \"composer install\" before running \"audit\" or pass \"--locked\" to audit the lock file.");
            return 1;
        }
        prompt.note("No packages - skipping audit.");
        return 0;
    }

    // `packages` then `packages-dev` is the lock's order (Composer's
    // getLockedRepository); the loader sorts by name, so re-partition.
    if (opts.locked) pkgs = try devLast(allocator, pkgs);

    if (opts.direct) {
        var kept: std.ArrayList(inspect.Installed) = .empty;
        for (pkgs) |p| {
            if (directlyRequired(root, opts.dev, p)) try kept.append(allocator, p);
        }
        if (kept.items.len == 0) {
            prompt.note("No direct dependencies - skipping audit.");
            return 0;
        }
        pkgs = kept.items;
    }

    // ── advisories, per repository, in Composer's order ───────────────────────
    const cache_dir = try fetch.cacheRoot(allocator, env, root_dir);
    // `RepositorySet::getMatchingSecurityAdvisories` skips `isUnversionedBranch`
    // packages (`dev-*`, and the `9999999-dev` alias): they are never asked about.
    const queryable = try versioned(allocator, pkgs);
    const names = try allNames(allocator, queryable);
    const ignore_unreachable = opts.ignore_unreachable or cfg.ignore_unreachable_audit;

    var unreach: std.ArrayList([]const u8) = .empty;
    var groups: std.StringArrayHashMapUnmanaged(std.ArrayList(Hit)) = .empty;
    // Every list name any repository advertises, for the custom-list check below.
    var advertised: std.StringArrayHashMapUnmanaged(void) = .empty;
    var filters: FilterAudit = .{};

    // Every composer repository is read the same way, packagist included: its
    // root document carries the `security-advisories` block, exactly as a
    // private repository's does (`RepositorySet::getSecurityAdvisoriesForConstraints`
    // asks each repository that `hasSecurityAdvisories()`).
    const repos = try policy.installRepos(allocator, root.repositories);
    for (repos) |r| {
        // `r.user_filter` is the project's own `repositories[].filter` switch,
        // which `installRepos` carried over from the manifest entry: audit must
        // honour it for the same reason install does.
        const rp = policy.repoPolicy(allocator, io, cache_dir, r.url, policy.document_ttl_seconds, r.user_filter) catch |e| {
            if (try unreachableOr(allocator, ignore_unreachable, &unreach, r.url, e)) return unreachable_exit;
            // Composer reads the same root document for its filter lists, and when
            // any filter list is audited it lists the repository a second time
            // (`FilterListProviderSet` rethrows the constructor's exception into
            // the unreachable list). The message is the same exception's text.
            if (filterInPlay(cfg)) try unreach.append(allocator, unreach.items[unreach.items.len - 1]);
            continue;
        };
        for (rp.filter_lists) |n| try advertised.put(allocator, n, {});

        // The malware list is asked of the same repository, as Composer's
        // `FilterListProviderSet` asks every repository that `hasFilter()`.
        if ((try repoFilters(allocator, io, cache_dir, cfg, ignore_source, r, pkgs, ignore_unreachable, &unreach, &filters)) == .stop) {
            return unreachable_exit;
        }

        // Composer parses `security-advisories` only inside the metadata-url
        // (v2) branch of a repository's root document; without it, the block is
        // not read at all.
        if (rp.metadata_url.len == 0) continue;
        if (rp.advisory_api.len == 0 and !rp.advisory_metadata) continue;

        const found = policy.advisoriesFor(allocator, io, cache_dir, r.url, rp, names, MetaCtx{
            .template = rp.metadata_url,
        }) catch |e| {
            if (try unreachableOr(allocator, ignore_unreachable, &unreach, r.url, e)) return unreachable_exit;
            continue;
        };

        for (queryable) |p| {
            const list = found.get(p.name) orelse continue;
            for (list) |f| {
                const c = f.parsed orelse continue;
                if (!c.accepts(p.version)) continue;
                const gop = try groups.getOrPut(allocator, p.name);
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                try gop.value_ptr.append(allocator, .{ .package = p.name, .version = p.version, .f = f });
            }
        }
    }

    // Composer's `getAdvisories` returns a ksort()ed map; the ignore pass and
    // every output walk that order, so the groups are re-keyed by name here.
    var ordered: std.StringArrayHashMapUnmanaged(std.ArrayList(Hit)) = .empty;
    for (try sortedKeys(allocator, groups.keys())) |k| {
        try ordered.put(allocator, k, groups.get(k).?);
    }
    groups = ordered;

    // Composer's filtered-package map follows the installed packages' order (its
    // `foreach ($packages …)`), not the order the repositories answered in.
    filters.by_package = try inPackageOrder(allocator, pkgs, filters.by_package);

    // ── Composer's processAdvisories: the AUDIT ignore lists ─────────────────
    var ignore_list: std.StringArrayHashMapUnmanaged(?[]const u8) = .empty;
    for (cfg.advisories.ignore_id) |k| {
        if (k.on_audit) try ignore_list.put(allocator, k.key, k.reason);
    }
    for (cfg.advisories.list.ignore) |r| {
        if (!r.on_audit) continue;
        try mergeInto(allocator, &ignore_list, r.pattern, r.reason);
    }

    var ignored_sev: std.StringArrayHashMapUnmanaged(?[]const u8) = .empty;
    for (cfg.advisories.ignore_severity) |k| {
        if (k.on_audit) try ignored_sev.put(allocator, k.key, k.reason);
    }
    for (opts.ignore_severity) |s| {
        // `withIgnoreSeverity` adds a rule only when the config has none for it.
        if (!hasSeverityRule(cfg.advisories.ignore_severity, s)) try ignored_sev.put(allocator, s, null);
    }

    var active: std.StringArrayHashMapUnmanaged(std.ArrayList(Hit)) = .empty;
    var ignored: std.StringArrayHashMapUnmanaged(std.ArrayList(Ignored)) = .empty;
    var active_total: usize = 0;
    var ignored_total: usize = 0;
    var git = groups.iterator();
    while (git.next()) |g| {
        for (g.value_ptr.items) |h| {
            var is_ignored = false;
            var reason: ?[]const u8 = null;
            if (ignore_list.get(h.package)) |r| {
                is_ignored = true;
                reason = r;
            }
            if (ignore_list.get(h.f.id)) |r| {
                is_ignored = true;
                reason = r;
            }
            // Composer checks severity, CVE and source remoteIds only on a full
            // SecurityAdvisory; a partial one is matched on its package and id.
            if (h.f.full and h.f.severity.len > 0) {
                if (ignored_sev.get(h.f.severity)) |r| {
                    is_ignored = true;
                    reason = r orelse try std.fmt.allocPrint(allocator, "{s} severity is ignored", .{h.f.severity});
                }
            }
            if (h.f.full and h.f.cve.len > 0) {
                if (ignore_list.get(h.f.cve)) |r| {
                    is_ignored = true;
                    reason = r;
                }
            }
            if (h.f.full) {
                for (h.f.remote_ids) |rid| {
                    if (ignore_list.get(rid)) |r| {
                        is_ignored = true;
                        reason = r;
                        break;
                    }
                }
            }

            if (is_ignored) {
                const gop = try ignored.getOrPut(allocator, h.package);
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                try gop.value_ptr.append(allocator, .{ .hit = h, .reason = reason });
                ignored_total += 1;
            } else {
                const gop = try active.getOrPut(allocator, h.package);
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                try gop.value_ptr.append(allocator, h);
                active_total += 1;
            }
        }
    }

    // ── abandoned packages ───────────────────────────────────────────────────
    const abandoned_mode: policy.Audit = opts.abandoned orelse cfg.abandoned.audit;
    var abandoned: std.ArrayList(Abandoned) = .empty;
    if (abandoned_mode != .ignore) {
        for (pkgs) |p| {
            if (!p.abandoned.flag) continue;
            if (abandonedIgnored(cfg.abandoned.ignore, p.name)) continue;
            try abandoned.append(allocator, .{
                .name = p.name,
                .replacement = if (p.abandoned.replacement.len > 0) p.abandoned.replacement else null,
            });
        }
    }
    const abandoned_failing = abandoned_mode == .fail and abandoned.items.len > 0;

    // A `package` repository that publishes its own filter lists. Composer
    // treats one as a filter provider like any other (`PackageRepository`
    // `hasFilter()`/`getFilterLists()`, and `audit` hands it every repository),
    // and this tool reads lists only from a `composer` repository's root
    // document — `installRepos` keeps composer entries and drops the rest. So
    // the lists it declares are not evaluated, and a report that did not say so
    // would be claiming a clean result over fewer lists than composer checks.
    // `install` refuses outright for the same reason; audit reports and exits 1.
    if (filterInPlay(cfg)) {
        if (try policy.packageFilterRefusal(allocator, root.repositories)) |why| {
            try filters.unevaluated.append(allocator, why);
        }
    }

    // A custom list ppkg cannot evaluate, which Composer would ask: a list with
    // sources (the sources are fetched by Composer, never by this tool), or a
    // list a repository advertises under the same name.
    for (cfg.custom) |c| {
        if (c.list.audit == .ignore) continue;
        if (c.sources > 0) {
            try filters.unevaluated.append(allocator, try std.fmt.allocPrint(allocator, "policy.{s} declares sources, which audit does not fetch, so the \"{s}\" list is not evaluated.", .{ c.list.name, c.list.name }));
        } else if (advertised.contains(c.list.name)) {
            try filters.unevaluated.append(allocator, try std.fmt.allocPrint(allocator, "A repository advertises the \"{s}\" filter list, which audit does not evaluate.", .{c.list.name}));
        }
    }
    // Composer's JSON always carries `filter` and `cooldown`. A list that was
    // not evaluated leaves `filter` out: an empty `[]` would read as "nothing
    // matched". Cooldown is not evaluated here, so its key follows the same rule.
    const filter_unanswered = filters.unevaluated.items.len > 0;
    const cooldown_unanswered = cfg.enabled and cfg.cooldown.list.audit != .ignore;

    const format = opts.format;
    if (format == .json) {
        const out = try jsonReport(allocator, active, ignored, unreach.items, abandoned.items, &filters, !filter_unanswered, !cooldown_unanswered);
        prompt.raw(out);
    } else {
        try writeText(allocator, format, active, ignored, active_total, ignored_total, abandoned.items, unreach.items, &filters);
    }

    if (cooldown_unanswered) {
        prompt.warn("policy.cooldown.audit is set, but audit does not evaluate the cooldown yet; cooldown findings are not reported.");
    }
    for (filters.unevaluated.items) |u| {
        prompt.err(try std.fmt.allocPrint(allocator, "{s} The result is not a clean report: exit 1.", .{u}));
    }

    // Composer exits 1 for any package with an active advisory, for a package a
    // filter list matches on a list whose audit is `fail`, and for an abandoned
    // package when abandoned audits as `fail`. A list this tool could not
    // evaluate also exits 1, so an exit 0 never claims a list was checked.
    const failed = active.count() > 0 or abandoned_failing or filters.fails > 0 or filter_unanswered;
    return if (failed) 1 else 0;
}

// ── filter lists (the malware list) ──────────────────────────────────────────
//
// Composer's `Auditor::audit` asks `FilterListProviderSet::getMatchingFilterLists`
// for every audit-active list, then `FilterListAuditor::getMatchingAuditEntries`
// matches the entries against each installed version. For `malware` that is:
//
//   * each composer repository whose root document has `filter.metadata` and an
//     enabled `malware` list (`ComposerRepository::hasFilter`, `getFilterLists`);
//   * its `filter.summary-url` narrows the installed names to candidates
//     (`getFilter`, `loadFilterSummary`); with no summary, every name is a candidate;
//   * each candidate's package document is read through `metadata-url`, and each
//     `filter.malware` entry in it applies to the version its `constraint` names
//     (`FilterListEntryBuilder::build`);
//   * `policy.malware.ignore` (audit rules) and `policy.malware.ignore-source`
//     remove entries; a list whose audit is `fail` makes the exit status 1.
//
// Recorded against composer 2.11.2 in test/parity/audit (the malware rows).

/// One entry of a filter list, as Composer's `FilterListEntry` holds it. An
/// optional field is null where the document omits it (`$data['url'] ?? null`).
const FilterEntry = struct {
    package: []const u8,
    /// The constraint as written: Composer prints `getPrettyString()`, which is
    /// the same text for the single-version constraints this is checked on.
    constraint_text: []const u8,
    parsed: constraint.Constraint,
    url: ?[]const u8,
    reason: ?[]const u8,
    id: ?[]const u8,
    source: ?[]const u8,
};

/// An entry that applies to one installed version.
const FilterHit = struct {
    list: []const u8,
    entry: FilterEntry,
    /// The list's audit is `fail`: this entry makes the exit status 1.
    fails: bool,
};

/// What the filter lists say about the audited packages.
pub const FilterAudit = struct {
    /// Package name => the entries that match one of its installed versions, in
    /// the installed packages' order.
    by_package: std.StringArrayHashMapUnmanaged(std.ArrayList(FilterHit)) = .empty,
    /// Entries on lists whose audit is `fail`.
    fails: usize = 0,
    /// Each list Composer would evaluate and this tool cannot. A non-empty list
    /// means the result is NOT a clean report, and the exit status is 1.
    unevaluated: std.ArrayList([]const u8) = .empty,
};

const Step = enum { go_on, stop };

/// Whether Composer asks any filter list at all in this audit: the policy is
/// on and a filter list (malware, or a custom list) is audited.
fn filterInPlay(cfg: policy.Config) bool {
    if (!cfg.enabled) return false;
    if (cfg.malware.audit != .ignore) return true;
    for (cfg.custom) |c| if (c.list.audit != .ignore) return true;
    return false;
}

/// `policy.malware.ignore-source`: the sources whose entries are not applied.
/// Composer types it as an array (`MalwarePolicyConfig`), so anything else is
/// refused rather than read as "no sources".
fn malwareIgnoreSource(allocator: std.mem.Allocator, st: settings.Settings) ![]const []const u8 {
    const p = st.raw("policy") orelse return &.{};
    if (p != .object) return &.{};
    const m = p.object.get("malware") orelse return &.{};
    if (m != .object) return &.{};
    const v = m.object.get("ignore-source") orelse return &.{};
    if (v == .null) return &.{};
    if (v != .array) return error.BadIgnoreSource;
    var out: std.ArrayList([]const u8) = .empty;
    for (v.array.items) |item| {
        if (item != .string) return error.BadIgnoreSource;
        try out.append(allocator, item.string);
    }
    return out.toOwnedSlice(allocator);
}

/// The malware entries one package document carries for `name`, as
/// `FilterListEntryBuilder::build` keeps them. Refuses (`Unreadable`) the shapes
/// this tool cannot confirm: an entry that names another package (Composer would
/// attach it to that package), a non-string constraint or url, and a constraint
/// that does not parse. Composer fails on those too.
fn malwareEntries(allocator: std.mem.Allocator, body: []const u8, name: []const u8) ![]const FilterEntry {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, body, .{}) catch return error.Unreadable;
    if (parsed != .object) return error.Unreadable;
    const filter = parsed.object.get("filter") orelse return &.{};
    if (filter != .object) return &.{};
    const malware = filter.object.get("malware") orelse return &.{};
    if (malware != .array) return &.{};

    var out: std.ArrayList(FilterEntry) = .empty;
    for (malware.array.items) |item| {
        if (item != .object) continue;
        const c = item.object.get("constraint") orelse continue;
        if (c == .null) continue;
        if (c != .string) return error.Unreadable;
        if (item.object.get("package")) |p| switch (p) {
            .null => {},
            .string => |s| if (!std.ascii.eqlIgnoreCase(s, name)) return error.Unreadable,
            else => return error.Unreadable,
        };
        const cons = constraint.parse(allocator, c.string) catch return error.Unreadable;
        try out.append(allocator, .{
            .package = name,
            .constraint_text = c.string,
            .parsed = cons,
            .url = try optionalString(item.object, "url"),
            .reason = try optionalString(item.object, "reason"),
            .id = try optionalString(item.object, "id"),
            .source = try optionalString(item.object, "source"),
        });
    }
    return out.toOwnedSlice(allocator);
}

fn optionalString(o: std.json.ObjectMap, key: []const u8) error{Unreadable}!?[]const u8 {
    const v = o.get(key) orelse return null;
    return switch (v) {
        .null => null,
        .string => |s| s,
        else => error.Unreadable,
    };
}

/// Whether a failure is the transport kind `--ignore-unreachable` covers.
fn isTransport(e: anyerror) bool {
    return e == fetch.Error.NotFound or e == fetch.Error.DownloadFailed;
}

/// One operator-readable reason per filter-data failure. No `@errorName`.
fn filterReadReason(e: anyerror) []const u8 {
    return switch (e) {
        error.MalformedPackagesJson => "its packages.json is not a JSON object",
        error.UnsupportedFilterConfig => "its repositories[].filter setting is one this tool does not read",
        error.UnverifiedFilterApi => "its filter data is served from an api-url, which this tool does not query",
        error.MalformedFilterSummary => "its malware summary is not a document this tool reads",
        fetch.Error.InsecureUrl => "its URL is plain HTTP and config.secure-http is on",
        fetch.Error.NetworkDisabled => "COMPOSER_DISABLE_NETWORK is set, so it was not asked",
        else => "it could not be read",
    };
}

/// Composer's `ComposerRepository::hasFilter` / `getFilter` for the malware list,
/// as `audit` asks it. A transport failure follows `--ignore-unreachable`, as the
/// advisory sources do. Anything else this tool cannot read is recorded in
/// `acc.unevaluated`, which makes the exit status 1.
fn repoFilters(
    allocator: std.mem.Allocator,
    io: Io,
    cache_dir: []const u8,
    cfg: policy.Config,
    ignore_source: []const []const u8,
    r: policy.InstallRepo,
    pkgs: []const inspect.Installed,
    ignore_unreachable: bool,
    unreach: *std.ArrayList([]const u8),
    acc: *FilterAudit,
) !Step {
    if (cfg.malware.audit == .ignore) return .go_on;
    const base = util.trimSlash(r.url);

    // The root document was read a moment ago by `repoPolicy`: a failure here is
    // the same failure, and is reported the same way.
    const body = policy.cachedDocument(allocator, io, cache_dir, base, "packages.json", policy.document_ttl_seconds) catch |e| {
        return if (try unreachableOr(allocator, ignore_unreachable, unreach, r.url, e)) .stop else .go_on;
    };
    const doc = policy.filterDocOf(allocator, body, r) catch |e| {
        try acc.unevaluated.append(allocator, try std.fmt.allocPrint(allocator, "{s}'s malware list cannot be read ({s}).", .{ r.label, filterReadReason(e) }));
        return .go_on;
    };
    if (!doc.malware) return .go_on;

    // Platform requirements (`php`, `ext-*`) are never a vendor package, and
    // Composer never asks a repository about them. A vendor name has a `/`.
    var names: std.StringArrayHashMapUnmanaged(void) = .empty;
    if (doc.summary_url.len > 0) {
        const summary = policy.filterSummary(allocator, io, cache_dir, base, doc.summary_url, policy.document_ttl_seconds) catch |e| {
            if (isTransport(e)) {
                return if (try unreachableOr(allocator, ignore_unreachable, unreach, r.url, e)) .stop else .go_on;
            }
            try acc.unevaluated.append(allocator, try std.fmt.allocPrint(allocator, "{s}'s malware summary cannot be read ({s}).", .{ r.label, filterReadReason(e) }));
            return .go_on;
        };
        for (pkgs) |p| {
            if (std.mem.indexOfScalar(u8, p.name, '/') == null) continue;
            if (summary.matches(allocator, "malware", p.name, p.version) == null) continue;
            try names.put(allocator, p.name, {});
        }
    } else {
        for (pkgs) |p| {
            if (std.mem.indexOfScalar(u8, p.name, '/') == null) continue;
            try names.put(allocator, p.name, {});
        }
    }
    if (names.count() == 0) return .go_on;
    if (doc.metadata_url.len == 0) {
        try acc.unevaluated.append(allocator, try std.fmt.allocPrint(allocator, "{s} lists malware entries for installed packages but publishes no metadata-url, so the package documents that confirm them cannot be read.", .{r.label}));
        return .go_on;
    }

    // Each candidate's own document confirms its entries. A 404 is "no entries",
    // as `ComposerRepository::asyncFetchFile` reads it.
    var docs: std.StringArrayHashMapUnmanaged([]const FilterEntry) = .empty;
    for (names.keys()) |name| {
        const pdoc = policy.packageDocument(allocator, io, cache_dir, base, doc.metadata_url, name, policy.document_ttl_seconds) catch |e| {
            if (e == fetch.Error.NotFound) {
                try docs.put(allocator, name, &.{});
                continue;
            }
            if (isTransport(e)) {
                return if (try unreachableOr(allocator, ignore_unreachable, unreach, r.url, e)) .stop else .go_on;
            }
            try acc.unevaluated.append(allocator, try std.fmt.allocPrint(allocator, "{s}'s package document for {s} cannot be fetched or read ({s}).", .{ r.label, name, filterReadReason(e) }));
            continue;
        };
        const entries = malwareEntries(allocator, pdoc, name) catch {
            try acc.unevaluated.append(allocator, try std.fmt.allocPrint(allocator, "{s}'s package document for {s} cannot be read as Composer reads it.", .{ r.label, name }));
            continue;
        };
        try docs.put(allocator, name, entries);
    }

    // `FilterListAuditor::matchingEntries`, for each installed version.
    for (pkgs) |p| {
        const entries = docs.get(p.name) orelse continue;
        for (entries) |e| {
            if (!e.parsed.accepts(p.version)) continue;
            if (e.source) |s| {
                if (containsString(ignore_source, s)) continue;
            }
            if (auditExempt(cfg.malware, p.name, p.version)) continue;
            const fails = cfg.malware.audit == .fail;
            const gop = try acc.by_package.getOrPut(allocator, p.name);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(allocator, .{ .list = "malware", .entry = e, .fails = fails });
            if (fails) acc.fails += 1;
        }
    }
    return .go_on;
}

/// `ignorePackageRule` for the audit operation: `onAudit` and a matching name and version.
fn auditExempt(list: policy.List, name: []const u8, version: []const u8) bool {
    for (list.ignore) |r| {
        if (r.on_audit and r.covers(name, version)) return true;
    }
    return false;
}

fn containsString(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |h| if (std.mem.eql(u8, h, needle)) return true;
    return false;
}

/// The filtered-package map re-keyed in the installed packages' order.
fn inPackageOrder(
    allocator: std.mem.Allocator,
    pkgs: []const inspect.Installed,
    map: std.StringArrayHashMapUnmanaged(std.ArrayList(FilterHit)),
) !std.StringArrayHashMapUnmanaged(std.ArrayList(FilterHit)) {
    var out: std.StringArrayHashMapUnmanaged(std.ArrayList(FilterHit)) = .empty;
    for (pkgs) |p| {
        if (map.get(p.name)) |list| {
            if (!out.contains(p.name)) try out.put(allocator, p.name, list);
        }
    }
    return out;
}

fn nullableJson(v: ?[]const u8) std.json.Value {
    return if (v) |s| .{ .string = s } else .null;
}

/// Composer's `filter` member: package name => entries, each keyed in
/// `FilterListEntry`'s own order (packageName, listName, constraint, url, reason, id, source).
fn filterValue(allocator: std.mem.Allocator, filters: *const FilterAudit) !std.json.Value {
    if (filters.by_package.count() == 0) return emptyArray(allocator);
    var obj: std.json.ObjectMap = .empty;
    var it = filters.by_package.iterator();
    while (it.next()) |e| {
        var arr: std.ArrayList(std.json.Value) = .empty;
        for (e.value_ptr.items) |h| {
            var o: std.json.ObjectMap = .empty;
            try o.put(allocator, "packageName", .{ .string = h.entry.package });
            try o.put(allocator, "listName", .{ .string = h.list });
            try o.put(allocator, "constraint", .{ .string = h.entry.constraint_text });
            try o.put(allocator, "url", nullableJson(h.entry.url));
            try o.put(allocator, "reason", nullableJson(h.entry.reason));
            try o.put(allocator, "id", nullableJson(h.entry.id));
            try o.put(allocator, "source", nullableJson(h.entry.source));
            try arr.append(allocator, .{ .object = o });
        }
        try obj.put(allocator, e.key_ptr.*, .{ .array = .fromOwnedSlice(allocator, try arr.toOwnedSlice(allocator)) });
    }
    return .{ .object = obj };
}

// ── helpers ───────────────────────────────────────────────────────────────────

/// Composer lets an unreadable advisory source's transport exception escape,
/// which exits 100 (measured against 2.11.2: `composer audit` on a repository
/// that refuses connections). Tolerated by `--ignore-unreachable`.
const unreachable_exit: u8 = 100;

/// Records a source that could not be read. Returns true when the run must stop
/// (the flag is absent), after naming the source.
///
/// It takes the ERROR and not a string, because every call site used to pass
/// `@errorName(e)` and so printed a Zig declaration at an operator: `The
/// advisory source https://repo.packagist.org could not be read
/// (NetworkDisabled)`. `filterReadReason` already had the sentences; this now
/// uses them, so the one message a failed `audit` prints says what to go and
/// fix rather than which branch of the enum was taken.
fn unreachableOr(
    allocator: std.mem.Allocator,
    ignore: bool,
    unreach: *std.ArrayList([]const u8),
    url: []const u8,
    err: anyerror,
) !bool {
    const msg = try std.fmt.allocPrint(
        allocator,
        "The advisory source {s} could not be read — {s}",
        .{ url, filterReadReason(err) },
    );
    if (!ignore) {
        prompt.err(msg);
        return true;
    }
    try unreach.append(allocator, msg);
    return false;
}

fn devLast(allocator: std.mem.Allocator, pkgs: []const inspect.Installed) ![]const inspect.Installed {
    var out: std.ArrayList(inspect.Installed) = .empty;
    for (pkgs) |p| if (!p.dev) try out.append(allocator, p);
    for (pkgs) |p| if (p.dev) try out.append(allocator, p);
    return out.toOwnedSlice(allocator);
}

fn allNames(allocator: std.mem.Allocator, pkgs: []const inspect.Installed) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (pkgs) |p| try out.append(allocator, p.name);
    return out.toOwnedSlice(allocator);
}

/// Composer's `isUnversionedBranch`: a `dev-<branch>` package, or the
/// `9999999-dev` default-branch alias. Such a version is not a release, so no
/// advisory is asked about it.
fn isUnversionedBranch(version: []const u8) bool {
    return std.mem.startsWith(u8, version, "dev-") or std.mem.eql(u8, version, "9999999-dev");
}

fn versioned(allocator: std.mem.Allocator, pkgs: []const inspect.Installed) ![]const inspect.Installed {
    var out: std.ArrayList(inspect.Installed) = .empty;
    for (pkgs) |p| if (!isUnversionedBranch(p.version)) try out.append(allocator, p);
    return out.toOwnedSlice(allocator);
}

/// The keys sorted byte-wise: PHP's `ksort` on package names, which are never
/// numeric strings, so SORT_REGULAR compares them as plain strings.
fn sortedKeys(allocator: std.mem.Allocator, keys: []const []const u8) ![]const []const u8 {
    const out = try allocator.dupe([]const u8, keys);
    std.mem.sort([]const u8, out, {}, lessThanBytes);
    return out;
}

fn lessThanBytes(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// `RootPackage::getRequires()` or dev requires, against the names a package answers to.
fn directlyRequired(root: manifest.Manifest, dev: bool, p: inspect.Installed) bool {
    for (root.require) |d| if (answersTo(p, d.name)) return true;
    if (dev) for (root.require_dev) |d| if (answersTo(p, d.name)) return true;
    return false;
}

fn answersTo(p: inspect.Installed, name: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(p.name, name)) return true;
    for (p.provides) |v| if (std.ascii.eqlIgnoreCase(v.name, name)) return true;
    for (p.replaces) |v| if (std.ascii.eqlIgnoreCase(v.name, name)) return true;
    return false;
}

/// `ListPolicyConfig::mergeReason`.
fn mergeInto(allocator: std.mem.Allocator, map: *std.StringArrayHashMapUnmanaged(?[]const u8), key: []const u8, new: ?[]const u8) !void {
    const existing_opt = map.get(key);
    if (existing_opt == null) {
        try map.put(allocator, key, new);
        return;
    }
    const existing = existing_opt.?;
    const merged: ?[]const u8 = blk: {
        const nw = new orelse break :blk existing;
        const ex = existing orelse break :blk nw;
        if (std.mem.eql(u8, ex, nw)) break :blk ex;
        var parts = std.mem.splitScalar(u8, ex, ';');
        while (parts.next()) |raw| {
            if (std.mem.eql(u8, std.mem.trim(u8, raw, " "), nw)) break :blk ex;
        }
        break :blk try std.fmt.allocPrint(allocator, "{s}; {s}", .{ ex, nw });
    };
    try map.put(allocator, key, merged);
}

fn hasSeverityRule(rules: []const policy.KeyRule, severity: []const u8) bool {
    for (rules) |r| if (std.mem.eql(u8, r.key, severity)) return true;
    return false;
}

/// `filterAbandonedPackages`: the abandoned ignore list is a package-name
/// pattern (`packageNamesToRegexp`), so `*` spans any part of a name.
fn abandonedIgnored(rules: []const policy.IgnoreRule, name: []const u8) bool {
    for (rules) |r| {
        if (r.on_audit and manifest.nameMatches(r.pattern, name)) return true;
    }
    return false;
}

/// `DateTimeImmutable` in UTC, formatted DATE_RFC3339 (`Y-m-d\TH:i:sP`). An
/// explicit offset is kept; a missing one is UTC. Anything else is passed through.
pub fn reportedAtAtom(allocator: std.mem.Allocator, raw: []const u8) ![]const u8 {
    if (raw.len < 19) return raw;
    if (raw[4] != '-' or raw[7] != '-' or (raw[10] != 'T' and raw[10] != ' ') or
        raw[13] != ':' or raw[16] != ':') return raw;
    var i: usize = 19;
    if (i < raw.len and raw[i] == '.') {
        i += 1;
        while (i < raw.len and std.ascii.isDigit(raw[i])) i += 1;
    }
    var offset: []const u8 = "+00:00";
    if (i < raw.len) {
        const rest = raw[i..];
        if (std.mem.eql(u8, rest, "Z")) {
            offset = "+00:00";
        } else if (rest.len == 6 and (rest[0] == '+' or rest[0] == '-') and rest[3] == ':') {
            offset = rest;
        } else if (rest.len == 5 and (rest[0] == '+' or rest[0] == '-')) {
            offset = try std.fmt.allocPrint(allocator, "{s}:{s}", .{ rest[0..3], rest[3..5] });
        } else return raw;
    }
    return std.fmt.allocPrint(allocator, "{s}T{s}{s}", .{ raw[0..10], raw[11..19], offset });
}

fn emptyArray(allocator: std.mem.Allocator) !std.json.Value {
    var none: std.ArrayList(std.json.Value) = .empty;
    return .{ .array = .fromOwnedSlice(allocator, try none.toOwnedSlice(allocator)) };
}

fn optString(s: []const u8) std.json.Value {
    return if (s.len == 0) .null else .{ .string = s };
}

fn advisoryValue(allocator: std.mem.Allocator, h: Hit, reason: ?[]const u8, is_ignored: bool) !std.json.Value {
    var o: std.json.ObjectMap = .empty;
    try o.put(allocator, "advisoryId", .{ .string = h.f.id });
    try o.put(allocator, "packageName", .{ .string = h.package });
    try o.put(allocator, "affectedVersions", .{ .string = h.f.affected });
    // A PartialSecurityAdvisory serialises its three fields and nothing else, and
    // is never wrapped as an ignored advisory, so it carries no ignoreReason.
    if (!h.f.full) return .{ .object = o };
    try o.put(allocator, "title", .{ .string = h.f.title });
    try o.put(allocator, "cve", optString(h.f.cve));
    try o.put(allocator, "link", optString(h.f.link));
    try o.put(allocator, "reportedAt", .{ .string = try reportedAtAtom(allocator, h.f.reported_at) });
    try o.put(allocator, "sources", h.f.sources);
    try o.put(allocator, "severity", optString(h.f.severity));
    if (is_ignored and reason != null) try o.put(allocator, "ignoreReason", .{ .string = reason.? });
    return .{ .object = o };
}

fn jsonReport(
    allocator: std.mem.Allocator,
    active: std.StringArrayHashMapUnmanaged(std.ArrayList(Hit)),
    ignored: std.StringArrayHashMapUnmanaged(std.ArrayList(Ignored)),
    unreach: []const []const u8,
    abandoned: []const Abandoned,
    filters: *const FilterAudit,
    with_filter: bool,
    with_cooldown: bool,
) ![]const u8 {
    var root: std.json.ObjectMap = .empty;

    var adv: std.json.ObjectMap = .empty;
    var ai = active.iterator();
    while (ai.next()) |e| {
        var arr: std.ArrayList(std.json.Value) = .empty;
        for (e.value_ptr.items) |h| try arr.append(allocator, try advisoryValue(allocator, h, null, false));
        try adv.put(allocator, e.key_ptr.*, .{ .array = .fromOwnedSlice(allocator, try arr.toOwnedSlice(allocator)) });
    }
    try root.put(allocator, "advisories", if (active.count() == 0)
        try emptyArray(allocator)
    else
        .{ .object = adv });

    if (ignored.count() > 0) {
        var ign: std.json.ObjectMap = .empty;
        var ii = ignored.iterator();
        while (ii.next()) |e| {
            var arr: std.ArrayList(std.json.Value) = .empty;
            for (e.value_ptr.items) |x| try arr.append(allocator, try advisoryValue(allocator, x.hit, x.reason, true));
            try ign.put(allocator, e.key_ptr.*, .{ .array = .fromOwnedSlice(allocator, try arr.toOwnedSlice(allocator)) });
        }
        try root.put(allocator, "ignored-advisories", .{ .object = ign });
    }

    if (unreach.len > 0) {
        var arr: std.ArrayList(std.json.Value) = .empty;
        for (unreach) |u| try arr.append(allocator, .{ .string = u });
        try root.put(allocator, "unreachable-repositories", .{ .array = .fromOwnedSlice(allocator, try arr.toOwnedSlice(allocator)) });
    }

    var ab: std.json.ObjectMap = .empty;
    for (abandoned) |a| try ab.put(allocator, a.name, if (a.replacement) |r| .{ .string = r } else .null);
    try root.put(allocator, "abandoned", if (abandoned.len == 0)
        try emptyArray(allocator)
    else
        .{ .object = ab });

    // Composer: `filter` is the filter-list hits (none, when no list is in play)
    // and `cooldown` the cooldown findings (none, when the audit is ignored).
    if (with_filter) try root.put(allocator, "filter", try filterValue(allocator, filters));
    if (with_cooldown) try root.put(allocator, "cooldown", try emptyArray(allocator));

    var out: std.ArrayList(u8) = .empty;
    try phpjson.encode(allocator, &out, .{ .object = root }, .{
        .escape_slashes = false,
        .escape_unicode = false,
        .pretty = true,
    });
    return out.toOwnedSlice(allocator);
}

fn foundLine(allocator: std.mem.Allocator, ignored_pass: bool, total: usize, pkg_count: usize, punct: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator, "Found {d} {s}security vulnerability advisor{s} affecting {d} package{s}{s}", .{
        total,
        if (ignored_pass) "ignored " else "",
        if (total == 1) "y" else "ies",
        pkg_count,
        if (pkg_count == 1) "" else "s",
        punct,
    });
}

fn writeText(
    allocator: std.mem.Allocator,
    format: Format,
    active: std.StringArrayHashMapUnmanaged(std.ArrayList(Hit)),
    ignored: std.StringArrayHashMapUnmanaged(std.ArrayList(Ignored)),
    active_total: usize,
    ignored_total: usize,
    abandoned: []const Abandoned,
    unreach: []const []const u8,
    filters: *const FilterAudit,
) !void {
    const punct: []const u8 = if (format == .summary) "." else ":";

    if (active_total > 0 or ignored_total > 0) {
        if (ignored.count() > 0) {
            prompt.raw(try foundLine(allocator, true, ignored_total, ignored.count(), punct));
            if (format != .summary) try writeIgnoredBlock(allocator, format, ignored);
        }
        if (active.count() > 0) {
            prompt.raw(try foundLine(allocator, false, active_total, active.count(), punct));
            if (format != .summary) try writeActiveBlock(allocator, format, active);
        }
        if (format == .summary) prompt.raw("Run \"composer audit\" for a full list of advisories.");
    } else if (format == .table) {
        prompt.ok("No security vulnerability advisories found.");
    } else {
        // Composer writes this line undecorated in every non-JSON format; the
        // decorated form is ppkg's table layout only.
        prompt.raw("No security vulnerability advisories found.");
    }

    for (unreach) |u| prompt.warn(u);

    if (abandoned.len > 0 and format != .summary) {
        prompt.raw(try std.fmt.allocPrint(allocator, "Found {d} abandoned package{s}:", .{
            abandoned.len, if (abandoned.len > 1) "s" else "",
        }));
        for (abandoned) |a| {
            if (format == .plain) {
                prompt.raw(try std.fmt.allocPrint(allocator, "{s} is abandoned. {s}.", .{
                    a.name,
                    if (a.replacement) |r|
                        try std.fmt.allocPrint(allocator, "Use {s} instead", .{r})
                    else
                        "No replacement was suggested",
                }));
            } else {
                prompt.item(a.name, a.replacement orelse "none");
            }
        }
    }

    // Composer's `outputFilteredPackages` block: one line per packages-by-name,
    // and a summary line that names the count of PACKAGES, not of entries.
    if (filters.by_package.count() > 0) {
        prompt.raw(try std.fmt.allocPrint(allocator, "Found {d} package{s} matching filters{s}", .{
            filters.by_package.count(),
            if (filters.by_package.count() == 1) "" else "s",
            if (format == .summary) "." else ":",
        }));
        if (format != .summary) try writeFilterBlock(allocator, format, filters.by_package);
    }
}

/// `outputFilteredPackages`: the plain sentence per entry, or a table row.
fn writeFilterBlock(
    allocator: std.mem.Allocator,
    format: Format,
    by_package: std.StringArrayHashMapUnmanaged(std.ArrayList(FilterHit)),
) !void {
    var it = by_package.iterator();
    while (it.next()) |e| for (e.value_ptr.items) |h| {
        if (format == .plain) {
            var parts: std.ArrayList(u8) = .empty;
            try parts.print(allocator, "{s} matched dependency policy \"{s}\"", .{ h.entry.package, h.list });
            if (h.entry.reason) |r| try parts.print(allocator, ". Reason: {s}", .{r});
            if (h.entry.url) |u| try parts.print(allocator, ". URL: {s}", .{u});
            if (h.entry.source) |s| try parts.print(allocator, ". Source: {s}", .{s});
            try parts.append(allocator, '.');
            prompt.raw(parts.items);
        } else {
            prompt.item(
                try std.fmt.allocPrint(allocator, "{s} {s}", .{ h.entry.package, h.entry.constraint_text }),
                try std.fmt.allocPrint(allocator, "[{s}] {s}", .{ h.list, h.entry.reason orelse "" }),
            );
            prompt.muted(try std.fmt.allocPrint(allocator, "      {s}  {s}  ·  {s}", .{
                h.entry.id orelse "", h.entry.source orelse "", h.entry.url orelse "",
            }));
        }
    };
}

fn writeActiveBlock(allocator: std.mem.Allocator, format: Format, groups: std.StringArrayHashMapUnmanaged(std.ArrayList(Hit))) !void {
    var first = true;
    var it = groups.iterator();
    while (it.next()) |e| for (e.value_ptr.items) |h| {
        if (format == .plain) {
            if (!first) prompt.raw("--------");
            try writeFields(allocator, h.package, h.f, null);
        } else {
            try writeTable(allocator, h, null);
        }
        first = false;
    };
}

fn writeIgnoredBlock(allocator: std.mem.Allocator, format: Format, groups: std.StringArrayHashMapUnmanaged(std.ArrayList(Ignored))) !void {
    var first = true;
    var it = groups.iterator();
    while (it.next()) |e| for (e.value_ptr.items) |x| {
        if (format == .plain) {
            if (!first) prompt.raw("--------");
            try writeFields(allocator, x.hit.package, x.hit.f, x.reason orelse "None specified");
        } else {
            try writeTable(allocator, x.hit, x.reason orelse "None specified");
        }
        first = false;
    };
}

/// Composer's plain field list, in its order.
fn writeFields(allocator: std.mem.Allocator, package: []const u8, f: policy.Finding, ignore_reason: ?[]const u8) !void {
    prompt.raw(try std.fmt.allocPrint(allocator, "Package: {s}", .{package}));
    if (!f.full) {
        // getAdvisoryFields for a PartialSecurityAdvisory: three fields only.
        prompt.raw(try std.fmt.allocPrint(allocator, "Advisory ID: {s}", .{f.id}));
        prompt.raw(try std.fmt.allocPrint(allocator, "Affected versions: {s}", .{f.affected}));
        return;
    }
    prompt.raw(try std.fmt.allocPrint(allocator, "Severity: {s}", .{f.severity}));
    prompt.raw(try std.fmt.allocPrint(allocator, "Advisory ID: {s}", .{f.id}));
    prompt.raw(try std.fmt.allocPrint(allocator, "CVE: {s}", .{if (f.cve.len > 0) f.cve else "NO CVE"}));
    prompt.raw(try std.fmt.allocPrint(allocator, "Title: {s}", .{f.title}));
    prompt.raw(try std.fmt.allocPrint(allocator, "URL: {s}", .{f.link}));
    prompt.raw(try std.fmt.allocPrint(allocator, "Affected versions: {s}", .{f.affected}));
    prompt.raw(try std.fmt.allocPrint(allocator, "Reported at: {s}", .{try reportedAtAtom(allocator, f.reported_at)}));
    if (ignore_reason) |r| prompt.raw(try std.fmt.allocPrint(allocator, "Ignore reason: {s}", .{r}));
}

fn writeTable(allocator: std.mem.Allocator, h: Hit, ignore_reason: ?[]const u8) !void {
    prompt.item(
        try std.fmt.allocPrint(allocator, "{s} {s}", .{ h.package, h.version }),
        try std.fmt.allocPrint(allocator, "[{s}] {s}", .{ h.f.severity, h.f.title }),
    );
    prompt.muted(try std.fmt.allocPrint(allocator, "      {s}  {s}  ·  affects {s}", .{
        h.f.id, if (h.f.cve.len > 0) h.f.cve else "NO CVE", h.f.affected,
    }));
    if (h.f.link.len > 0) prompt.muted(try std.fmt.allocPrint(allocator, "      {s}", .{h.f.link}));
    if (ignore_reason) |r| prompt.muted(try std.fmt.allocPrint(allocator, "      ignored: {s}", .{r}));
}

// ── search ────────────────────────────────────────────────────────────────────

pub const Hit2 = struct {
    name: []const u8,
    description: []const u8,
    url: []const u8,
    downloads: i64,
    stars: i64,
};

/// `hkm ppkg search <terms>` — packagist's search index.
/// Which of Composer's three search modes to run. They are not three filters
/// on one query — each hits a DIFFERENT endpoint, which is why the results of
/// `search foo` and `search -N foo` are not subsets of one another.
pub const SearchMode = enum {
    /// `SEARCH_FULLTEXT` — the repository's `search` URL, descriptions included.
    fulltext,
    /// `-N` — Composer downloads the repository's whole package-name list and
    /// greps it with `{(?:tok1|tok2)}i`. Done here with the same list endpoint's
    /// server-side `?filter=*tok*`, which is exactly that substring test:
    /// MEASURED 2026-12-24, `composer search -N monolog` and
    /// `list.json?filter=*monolog*` both return 689 names, in the same order.
    /// One request per token, because the regex is an alternation.
    name,
    /// `-O` — the same list, reduced to its vendor halves. The filter becomes
    /// `*tok*/*`, which is what makes the test apply to the VENDOR part: a
    /// plain `*monolog*` matches `104corp/monolog-extensions`, whose vendor
    /// contains no "monolog" at all.
    vendor,
};

pub const SearchOptions = struct {
    mode: SearchMode = .fulltext,
    /// `--type` — a package type to restrict to. Composer substitutes it into
    /// the `search` URL's `%type%`, so it acts on FULLTEXT only; the name and
    /// vendor modes never see it, and Composer does not warn about that.
    type_filter: []const u8 = "",
    /// `-f json` — Composer prints the raw result array, so this prints the
    /// repository's own objects rather than a re-description of them.
    json: bool = false,
    /// ppkg's own: how many fulltext results to ask the index for. Composer has
    /// no such flag and takes the index's default page, which packagist sets
    /// to 15.
    limit: usize = 15,
};

pub fn search(
    allocator: std.mem.Allocator,
    io: Io,
    query: []const u8,
    tokens: []const []const u8,
    repo: []const u8,
    opts: SearchOptions,
) !u8 {
    if (opts.mode != .fulltext) return listSearch(allocator, io, query, tokens, repo, opts);

    var url: std.ArrayList(u8) = .empty;
    try url.appendSlice(allocator, repo);
    try url.appendSlice(allocator, "/search.json?q=");
    try appendEncoded(allocator, &url, query);
    if (opts.type_filter.len > 0) {
        try url.appendSlice(allocator, "&type=");
        try appendEncoded(allocator, &url, opts.type_filter);
    }
    try url.print(allocator, "&per_page={d}", .{opts.limit});

    const body = fetch.download(allocator, io, url.items) catch |err| {
        prompt.err(if (err == fetch.Error.NetworkDisabled)
            "COMPOSER_DISABLE_NETWORK is set, and search has nothing to read offline: it is a live query against the package index, never a cached one."
        else
            "Could not reach the package index.");
        return 1;
    };

    if (opts.json) return rawResults(allocator, body);

    const hits = try parseHits(allocator, body);
    if (hits.len == 0) {
        prompt.note(try std.fmt.allocPrint(allocator, "Nothing matched '{s}'.", .{query}));
        return 0;
    }

    prompt.section(try std.fmt.allocPrint(allocator, "{d} result(s) for '{s}'", .{ hits.len, query }));
    for (hits) |h| {
        prompt.item(h.name, h.description);
        prompt.muted(try std.fmt.allocPrint(
            allocator,
            "      {d} installs  ·  {d} stars",
            .{ h.downloads, h.stars },
        ));
    }
    prompt.blank();
    return 0;
}

/// `-N` and `-O`: the name list, filtered. One request per token because
/// Composer's regex is an alternation over the tokens, and the union of N
/// substring filters is the same set.
fn listSearch(
    allocator: std.mem.Allocator,
    io: Io,
    query: []const u8,
    tokens: []const []const u8,
    repo: []const u8,
    opts: SearchOptions,
) !u8 {
    var names: std.ArrayList([]const u8) = .empty;

    for (tokens) |token| {
        // Composer `preg_quote`s the query in these modes, so `*` in a token is
        // a LITERAL asterisk — and no package name may contain one, so such a
        // token matches nothing. Sending it as a glob instead would silently
        // widen the search to everything.
        if (std.mem.indexOfAny(u8, token, "*") != null) continue;
        if (token.len == 0) continue;

        var url: std.ArrayList(u8) = .empty;
        try url.appendSlice(allocator, repo);
        try url.appendSlice(allocator, "/packages/list.json?filter=");
        try appendEncoded(allocator, &url, "*");
        try appendEncoded(allocator, &url, token);
        try appendEncoded(allocator, &url, if (opts.mode == .vendor) "*/*" else "*");

        const body = fetch.download(allocator, io, url.items) catch {
            prompt.err("Could not reach the package index.");
            return 1;
        };
        for (try parseNames(allocator, body)) |n| {
            if (!util.contains(names.items, n)) try names.append(allocator, n);
        }
    }

    // The list endpoint returns each request's names in order, but a union over
    // several tokens is not sorted; Composer greps ONE sorted list, so sorting
    // here is what makes the two agree.
    std.mem.sort([]const u8, names.items, {}, lessName);

    // `-O` reports vendors, each once, in the order their first package
    // appears. MEASURED: `composer search -O monolog` prints `monolog-http`
    // before `monolog`, which is name order (`-` sorts before `/`), not
    // alphabetical vendor order — so the vendors are derived AFTER the sort.
    var out: std.ArrayList([]const u8) = .empty;
    if (opts.mode == .vendor) {
        for (names.items) |n| {
            const v = n[0 .. std.mem.indexOfScalar(u8, n, '/') orelse n.len];
            if (!util.contains(out.items, v)) try out.append(allocator, v);
        }
    } else {
        out = names;
    }

    if (opts.json) {
        var arr: std.ArrayList(std.json.Value) = .empty;
        for (out.items) |n| {
            var o: std.json.ObjectMap = .empty;
            try o.put(allocator, "name", .{ .string = n });
            try o.put(allocator, "description", .{ .string = "" });
            try arr.append(allocator, .{ .object = o });
        }
        var buf: std.ArrayList(u8) = .empty;
        try phpjson.encode(allocator, &buf, .{
            .array = .fromOwnedSlice(allocator, try arr.toOwnedSlice(allocator)),
        }, .{ .escape_slashes = false, .escape_unicode = false, .pretty = true });
        prompt.raw(buf.items);
        return 0;
    }

    if (out.items.len == 0) {
        prompt.note(try std.fmt.allocPrint(allocator, "Nothing matched '{s}'.", .{query}));
        return 0;
    }
    prompt.section(try std.fmt.allocPrint(
        allocator,
        "{d} {s} for '{s}'",
        .{ out.items.len, if (opts.mode == .vendor) "vendor(s)" else "name(s)", query },
    ));
    for (out.items) |n| prompt.item(n, "");
    prompt.blank();
    return 0;
}

fn lessName(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// `packageNames` out of a `list.json` body.
pub fn parseNames(allocator: std.mem.Allocator, body: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, body, .{}) catch
        return out.toOwnedSlice(allocator);
    if (parsed != .object) return out.toOwnedSlice(allocator);
    const list = parsed.object.get("packageNames") orelse return out.toOwnedSlice(allocator);
    if (list != .array) return out.toOwnedSlice(allocator);
    for (list.array.items) |item| {
        if (item == .string) try out.append(allocator, item.string);
    }
    return out.toOwnedSlice(allocator);
}

/// `-f json` on a fulltext search. Composer writes `JsonFile::encode($results)`
/// — the repository's own result objects, keys and all, not a projection of
/// them. Re-encoding the index's array keeps `repository`, `abandoned` and
/// anything else packagist adds, which a struct with five fields would drop.
fn rawResults(allocator: std.mem.Allocator, body: []const u8) !u8 {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, body, .{}) catch {
        prompt.err("The package index returned something that is not JSON.");
        return 1;
    };
    const results = if (parsed == .object) parsed.object.get("results") else null;
    const value: std.json.Value = if (results) |r| r else .{
        .array = .fromOwnedSlice(allocator, &.{}),
    };
    var buf: std.ArrayList(u8) = .empty;
    try phpjson.encode(
        allocator,
        &buf,
        value,
        .{ .escape_slashes = false, .escape_unicode = false, .pretty = true },
    );
    prompt.raw(buf.items);
    return 0;
}

pub fn parseHits(allocator: std.mem.Allocator, body: []const u8) ![]const Hit2 {
    var out: std.ArrayList(Hit2) = .empty;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, body, .{}) catch
        return out.toOwnedSlice(allocator);
    if (parsed != .object) return out.toOwnedSlice(allocator);
    const results = parsed.object.get("results") orelse return out.toOwnedSlice(allocator);
    if (results != .array) return out.toOwnedSlice(allocator);

    for (results.array.items) |item| {
        if (item != .object) continue;
        try out.append(allocator, .{
            .name = str(item.object, "name"),
            .description = str(item.object, "description"),
            .url = str(item.object, "url"),
            .downloads = num(item.object, "downloads"),
            .stars = num(item.object, "favers"),
        });
    }
    return out.toOwnedSlice(allocator);
}

fn str(o: std.json.ObjectMap, key: []const u8) []const u8 {
    const v = o.get(key) orelse return "";
    return if (v == .string) v.string else "";
}

fn num(o: std.json.ObjectMap, key: []const u8) i64 {
    const v = o.get(key) orelse return 0;
    return switch (v) {
        .integer => |i| i,
        .float => |f| @intFromFloat(f),
        else => 0,
    };
}

/// Percent-encode everything that is not unreserved.
fn appendEncoded(allocator: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~') {
            try out.append(allocator, c);
        } else {
            try out.print(allocator, "%{X:0>2}", .{c});
        }
    }
}

// ── tests ─────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "a query string cannot be widened by what is put in it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var out: std.ArrayList(u8) = .empty;
    try appendEncoded(a, &out, "guzzlehttp/guzzle");
    try testing.expectEqualStrings("guzzlehttp%2Fguzzle", out.items);

    var evil: std.ArrayList(u8) = .empty;
    try appendEncoded(a, &evil, "x&packages[]=y");
    try testing.expectEqualStrings("x%26packages%5B%5D%3Dy", evil.items);
}

test "search results are read out of packagist's shape" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const hits = try parseHits(a,
        \\{"results":[{"name":"psr/log","description":"Common interface for logging libraries",
        \\ "url":"https://packagist.org/packages/psr/log","downloads":1273947254,"favers":10603}]}
    );
    try testing.expectEqual(@as(usize, 1), hits.len);
    try testing.expectEqualStrings("psr/log", hits[0].name);
    try testing.expectEqual(@as(i64, 10603), hits[0].stars);

    try testing.expectEqual(@as(usize, 0), (try parseHits(a, "not json")).len);
    try testing.expectEqual(@as(usize, 0), (try parseHits(a, "{}")).len);
}

test "the advisory date is Composer's DATE_RFC3339 of the same instant" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqualStrings("2026-01-15T10:00:00+00:00", try reportedAtAtom(a, "2026-01-15T10:00:00+00:00"));
    try testing.expectEqualStrings("2026-02-01T00:00:00+00:00", try reportedAtAtom(a, "2026-02-01T00:00:00Z"));
    try testing.expectEqualStrings("2026-02-01T03:00:00+03:00", try reportedAtAtom(a, "2026-02-01T03:00:00+03:00"));
    try testing.expectEqualStrings("2026-02-01T03:00:00+00:00", try reportedAtAtom(a, "2026-02-01T03:00:00.123456"));
    try testing.expectEqualStrings("not a date", try reportedAtAtom(a, "not a date"));
}

test "a merged audit reason joins distinct reasons with a semicolon, as mergeReason does" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var map: std.StringArrayHashMapUnmanaged(?[]const u8) = .empty;
    try mergeInto(a, &map, "acme/lib", "first");
    try mergeInto(a, &map, "acme/lib", "second");
    try mergeInto(a, &map, "acme/lib", "first");
    try testing.expectEqualStrings("first; second", map.get("acme/lib").?.?);
}

test "abandoned ignore names are patterns, advisory ignore names are literal" {
    const rules = [_]policy.IgnoreRule{.{ .pattern = "acme/*", .on_audit = true }};
    try testing.expect(abandonedIgnored(&rules, "acme/old"));
    try testing.expect(!abandonedIgnored(&rules, "other/old"));
}

test "a malware entry is read the way FilterListEntryBuilder reads it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const doc =
        \\{"packages":{"acme/bad":{}},"filter":{"malware":[
        \\ {"constraint":"1.0.0","url":"https://example.test/a","reason":"r","id":"ID-A","source":"alpha"},
        \\ {"constraint":"2.0.0"},
        \\ {"package":"ACME/BAD","constraint":"3.0.0"},
        \\ {"id":"no-constraint"},
        \\ "not-an-object"
        \\]}}
    ;
    const entries = try malwareEntries(a, doc, "acme/bad");
    try testing.expectEqual(@as(usize, 3), entries.len);
    try testing.expectEqualStrings("1.0.0", entries[0].constraint_text);
    try testing.expectEqualStrings("alpha", entries[0].source.?);
    try testing.expect(entries[1].reason == null);
    try testing.expect(entries[1].source == null);
    try testing.expect(entries[0].parsed.accepts("1.0.0"));
    try testing.expect(!entries[0].parsed.accepts("1.0.1"));
}

test "a malware entry that names another package is refused, not attached to it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const other =
        \\{"filter":{"malware":[{"package":"acme/other","constraint":"1.0.0"}]}}
    ;
    try testing.expectError(error.Unreadable, malwareEntries(a, other, "acme/bad"));
    try testing.expectError(error.Unreadable, malwareEntries(a, "not json", "acme/bad"));
    const bad_constraint =
        \\{"filter":{"malware":[{"constraint":"not a constraint"}]}}
    ;
    try testing.expectError(error.Unreadable, malwareEntries(a, bad_constraint, "acme/bad"));
}

test "a package document with no malware member has no entries" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqual(@as(usize, 0), (try malwareEntries(a, "{\"packages\":{}}", "acme/bad")).len);
    try testing.expectEqual(@as(usize, 0), (try malwareEntries(a, "{\"filter\":{\"malware\":{}}}", "acme/bad")).len);
}

test "the audit ignore rules apply to audit, not to block" {
    const rules = [_]policy.IgnoreRule{
        .{ .pattern = "other/*", .on_audit = true, .on_block = false },
        .{ .pattern = "acme/blocked-only", .on_audit = false, .on_block = true },
    };
    const list: policy.List = .{ .name = "malware", .block = true, .audit = .fail, .scope = .all, .ignore = &rules };
    try testing.expect(auditExempt(list, "other/lib", "1.0.0"));
    try testing.expect(!auditExempt(list, "acme/blocked-only", "1.0.0"));
}

test "filter JSON keeps an empty string as a string and an absent one as null" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var filters: FilterAudit = .{};
    const entry: FilterEntry = .{
        .package = "acme/bad",
        .constraint_text = "1.0.0",
        .parsed = (try constraint.parse(a, "1.0.0")),
        .url = "",
        .reason = null,
        .id = "ID",
        .source = null,
    };
    const gop = try filters.by_package.getOrPut(a, "acme/bad");
    gop.value_ptr.* = .empty;
    try gop.value_ptr.append(a, .{ .list = "malware", .entry = entry, .fails = true });

    const v = try filterValue(a, &filters);
    const o = v.object.get("acme/bad").?.array.items[0].object;
    try testing.expectEqualStrings("", o.get("url").?.string);
    try testing.expect(o.get("reason").? == .null);
    try testing.expectEqualStrings("ID", o.get("id").?.string);
    try testing.expectEqualStrings("packageName", o.keys()[0]);
    try testing.expectEqualStrings("source", o.keys()[6]);
}

test "an unknown format is refused by name" {
    try testing.expect(Format.of("xml") == null);
    try testing.expectEqual(Format.json, Format.of("json").?);
}

test "search -O derives vendors from name order, not alphabetically" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // MEASURED: `composer search -O monolog` prints `monolog-http` BEFORE
    // `monolog`. That is not alphabetical vendor order — it is the order the
    // vendors first appear in the sorted NAME list, where `-` (0x2D) sorts
    // before `/` (0x2F). Deriving the vendors before sorting, or sorting them
    // afterwards, both get this backwards.
    var names = [_][]const u8{
        "monolog-http/client",
        "monolog/monolog",
        "monolog-http/factory",
        "monolog/system-daemon-handler",
    };
    std.mem.sort([]const u8, &names, {}, lessName);

    var vendors: std.ArrayList([]const u8) = .empty;
    for (names) |n| {
        const v = n[0 .. std.mem.indexOfScalar(u8, n, '/') orelse n.len];
        if (!util.contains(vendors.items, v)) try vendors.append(a, v);
    }
    try testing.expectEqual(@as(usize, 2), vendors.items.len);
    try testing.expectEqualStrings("monolog-http", vendors.items[0]);
    try testing.expectEqualStrings("monolog", vendors.items[1]);
}

test "a list.json body yields its packageNames, and a malformed one yields none" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const names = try parseNames(a, "{\"packageNames\":[\"a/b\",\"c/d\"]}");
    try testing.expectEqual(@as(usize, 2), names.len);
    try testing.expectEqualStrings("a/b", names[0]);

    // Every shape that is not a name list answers "nothing", never an error:
    // `search` prints "Nothing matched", which is a true statement about a
    // repository that returned something unusable.
    for ([_][]const u8{ "", "null", "[]", "{}", "{\"packageNames\":{}}", "not json" }) |body| {
        try testing.expectEqual(@as(usize, 0), (try parseNames(a, body)).len);
    }
}
