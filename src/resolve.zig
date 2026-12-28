//! `hkm ppkg resolve` — run the solver against a project and report the result.
//!
//! The point of this command is that the resolver's claim is CHECKABLE.
//! `--check` resolves the project's `composer.json` from scratch and diffs the
//! answer against the `composer.lock` Composer produced, package by package.
//! Agreement on a real 107-package graph is evidence; a passing unit test on a
//! four-package fixture is not.
//!
//! Path repositories are read from disk and contributed as a single pinned
//! candidate. They are not a resolution decision — the project says where they
//! are — but they must be in the pool, because other packages depend on them and
//! a missing one would look like an unsatisfiable graph.

const std = @import("std");
const rootfile = @import("rootfile.zig");
const constraint = @import("constraint.zig");
const packagist = @import("packagist.zig");
const solver = @import("solver.zig");
const manifest = @import("manifest.zig");
const layout = @import("layout.zig");
const scripts_mod = @import("scripts.zig");
const lockfile = @import("lock.zig");
const fetch = @import("fetch.zig");
const prompt = @import("report.zig");
const util = @import("util.zig");
const lockwrite = @import("lockwrite.zig");
const contenthash = @import("contenthash.zig");
const compat = @import("compat.zig");
const vcs = @import("vcs.zig");
const repo_mod = @import("repo.zig");
const git = @import("git.zig");
const auth = @import("auth.zig");
const platform_mod = @import("platform.zig");
const phpserialize = @import("phpserialize.zig");
const settings = @import("settings.zig");
const policy = @import("policy.zig");

const Io = std.Io;
const Dir = std.Io.Dir;
const EnvMap = std.process.Environ.Map;

/// Load every credential source and hand the result to the two things that make
/// requests.
///
/// Both are set-once globals rather than parameters — see `fetch.credentials`
/// for why — so this is the single place that writes them, called at the top of
/// each entry point rather than from a library function that might run twice.
pub fn useCredentials(allocator: std.mem.Allocator, io: Io, env: *EnvMap, root_dir: []const u8) void {
    const store = auth.load(allocator, io, env, root_dir);
    fetch.credentials = store;
    git.credentials = store;

    if (store.hasAny()) {
        var hosts: std.ArrayList(u8) = .empty;
        for (store.credentials, 0..) |c, i| {
            if (i > 0) hosts.appendSlice(allocator, ", ") catch break;
            // The host and the scheme, never the secret.
            hosts.appendSlice(allocator, c.redacted(allocator)) catch break;
        }
        prompt.item("credentials", hosts.items);
    }
}

/// A pool that answers from every repository the project declares, in
/// declaration order, with packagist last — and not at all when the project
/// switched it off.
///
/// ## Why the order is the whole point
///
/// Composer consults repositories in the order they are declared and appends
/// the implicit packagist entry LAST, so a declared repository outranks it.
/// This pool used to hold path, `package`/`artifact`, `vcs` — and then
/// packagist, with `packagist.Options.repo` left at its default and never
/// assigned: a project declaring a Satis, a Private Packagist or
/// `packages.drupal.org` had that repository parsed, reported as supported,
/// and never queried. The package installed came from packagist under the same
/// name. Nothing warned, because nothing knew.
///
/// ## Canonical, and what `namesFound` means
///
/// A CANONICAL repository (the default) that has a package ends the search for
/// it: `PoolBuilder::loadPackagesMarkedForLoading` removes the name from the
/// batch every lower-priority repository is then asked about. A NON-canonical
/// one (`"canonical": false`) contributes its versions and lets the search
/// continue, so the pool holds the union and a lower repository can still win
/// on version — `FilterRepository::loadPackages` empties `namesFound` for
/// exactly that effect. Both behaviours are recorded from composer 2.11.2
/// against two local repositories serving the same name.
/// Composer's `warnUnreachable` shape: one warning line, then each source. Both
/// texts are Composer's own (`FilterListPoolFilter` and `SecurityAdvisoryPoolFilter`).
fn warnUnreachable(allocator: std.mem.Allocator, labels: []const []const u8, header: []const u8) !void {
    if (labels.len == 0) return;
    prompt.warn(header);
    for (labels) |label| prompt.muted(try std.fmt.allocPrint(allocator, "  - {s}", .{label}));
    // "Unreachable" is the wrong word for a source nobody tried to reach, and
    // the difference decides what the reader does next: wait for a network to
    // come back, or accept that this run's advisory cover is partial on
    // purpose. `policy.ignore-unreachable` makes this a warning rather than a
    // refusal, so the sentence is all the reader gets.
    if (fetch.network_disabled) {
        prompt.muted("  Not a network fault: COMPOSER_DISABLE_NETWORK is set, so none of these was asked.");
    }
}

const ProjectPool = struct {
    io: Io,
    allocator: std.mem.Allocator,
    root_dir: []const u8,
    cache_dir: []const u8,
    locals: []const Local,
    /// `COMPOSER_ROOT_VERSION`, already through `rootVersionFromEnv` (so PHP's
    /// falsy values are null here). `PathRepository::initialize` gives this to
    /// a path package that declares no version when the package's git HEAD is
    /// the SAME commit as the project's — the monorepo case, where the path
    /// entries are directories of the repository being built.
    root_version_env: ?[]const u8 = null,
    /// The process environment, ONLY for the detached-HEAD tag lookup in
    /// `pathVersion`.
    ///
    /// Resolution is otherwise process-free, and stays that way: this is read
    /// only when a path package's HEAD is detached AND its tag could not be
    /// peeled from the ref files, which is the packed-annotated-tag case. Null
    /// in the test harness, where there is no environment to spawn into; the
    /// ref-file path still answers every unpacked shape.
    env: ?*EnvMap = null,
    /// `package`, `artifact`, `vcs`, `hg` and `svn` entries, read up front and
    /// kept PER DECLARED ENTRY.
    ///
    /// Not one merged list: `only`, `exclude` and `canonical` are properties of
    /// the entry, and a flat list of candidates cannot say which entry served
    /// one — so a filter on a flat list is a filter that cannot be applied.
    groups: []const Group = &.{},
    /// The `composer` repositories, in declaration order, packagist last.
    ///
    /// Mutable: `loadRepoPolicies` fills in each one's advisory and filter
    /// configuration after discovery, and a `[]const` here would mean copying
    /// the slice to do it.
    remotes: []Remote = &.{},
    /// `{"packagist.org": false}`, as the project spelled it. Empty when
    /// packagist is in the pool.
    ///
    /// Kept so a failure can SAY so: "nothing matched" and "the repository
    /// that would have had it was switched off" send a reader to different
    /// places, and only one of them is true here.
    packagist_disabled_as: []const u8 = "",
    meta: packagist.Options,
    /// Candidate lists already built, keyed by package name.
    ///
    /// Not an optimisation to file away for later: the solver asks for a
    /// package's candidates every time it reconsiders it, and answering means
    /// re-reading the metadata document and re-expanding every version in it.
    /// For `aws/aws-sdk-php` that is several hundred objects rebuilt per
    /// lookup, and with backtracking the same list gets rebuilt dozens of
    /// times — the difference between a resolution that takes a second and one
    /// that burns a minute of CPU and runs the arena out of memory.
    memo: std.ArrayList(Memo) = .empty,
    /// Sources whose filter lists could not be read and were tolerated by
    /// `policy.ignore-unreachable`. Printed once, after the read, so a gap in the
    /// data is said out loud on `update` as it is on `install`.
    unreachable_malware: std.ArrayList([]const u8) = .empty,
    unreachable_advisory: std.ArrayList([]const u8) = .empty,
    /// The `config.policy` gate, armed after the metadata warm.
    ///
    /// Null during warming: the gate needs the advisory data, and the names to
    /// ask about are what warming discovers. `arm` installs it and drops the
    /// memo, so nothing the solver sees was decided without it.
    gate: ?policy.Gate = null,
    /// Advisories by package NAME, from the repositories that publish them.
    /// Matching one against a VERSION happens in the gate.
    advisories: std.StringHashMapUnmanaged([]const policy.Finding) = .empty,
    /// Every version this run withheld, and why — Composer's
    /// `PolicyRemovalReason`, kept because the reason has to reach the message.
    /// "no candidate satisfies the constraint" and "every candidate is blocked
    /// by policy" are different claims with different fixes.
    removals: std.ArrayList(policy.Removal) = .empty,
    /// A policy question that could not be ANSWERED — a cooldown with no
    /// publication time to measure against. Not "this version is too young":
    /// not knowing is a third state, and it stops the run.
    policy_refusal: []const u8 = "",
    /// Names the lock pins for this run. Composer exempts a locked package
    /// from the advisory and cooldown filters, because a partial update that
    /// may not move it cannot act on the finding either.
    pinned: []const []const u8 = &.{},
    /// Repositories that answered badly, by package name.
    ///
    /// A failure is not a miss: "this repository has no such package" lets the
    /// search move on, while "this repository answered with a broken document"
    /// must not, because moving on means taking a different repository's
    /// package of the same name.
    failures: std.ArrayList(Failure) = .empty,

    const Local = struct {
        name: []const u8,
        dir: []const u8,
        /// The url exactly as `repositories` declared it — what goes into the
        /// lock, and what `install` resolves against the project root. An
        /// absolute path here would make the lock unusable on any other
        /// machine.
        url: []const u8 = "",
        /// The declaration, for `only` / `exclude` / `canonical`.
        entry: manifest.Repo = .{ .kind = .path, .url = "" },
    };

    const Failure = struct {
        name: []const u8,
        repository: []const u8,
        reason: []const u8,
    };

    /// One repository whose packages are read before the solver starts.
    const Group = struct {
        entry: manifest.Repo,
        candidates: []const packagist.Candidate = &.{},
    };

    /// One `composer` repository: the declaration, plus what its own
    /// `packages.json` says about where its metadata lives and what it has.
    const Remote = struct {
        entry: manifest.Repo,
        protocol: packagist.Protocol,
        /// The implicit packagist entry, which no project declares and every
        /// project has unless it switched it off.
        implicit: bool = false,
        /// What its `packages.json` says about advisories and filter lists.
        policy_doc: policy.RepoPolicy = .{},
        /// Its filter list, read from `filter.summary-url`. Null when it
        /// advertises none, or when nothing blocks on one.
        malware: ?policy.FilterSummary = null,

        fn label(self: Remote) []const u8 {
            if (self.implicit) return "packagist.org";
            return self.entry.label();
        }
    };

    /// `hash('sha1', $json . serialize($this->options))`.
    fn pathReference(
        allocator: std.mem.Allocator,
        composer_json: []const u8,
        options: std.json.ObjectMap,
    ) ![]const u8 {
        var digest: [20]u8 = undefined;
        var h = std.crypto.hash.Sha1.init(.{});
        h.update(composer_json);
        h.update(try phpserialize.serialize(allocator, .{ .object = options }));
        h.final(&digest);
        return std.fmt.allocPrint(allocator, "{x}", .{&digest});
    }

    /// `$this->options` for a path repository.
    ///
    /// `PathRepository::__construct` takes the entry's `options` object as
    /// declared and appends `relative` when it is absent, its value being
    /// whether the url is NOT absolute. The append order is load-bearing: this
    /// map is PHP-serialised into `dist.reference`, and a map that put
    /// `relative` first would hash differently from Composer's for every
    /// project that declares any other option.
    fn pathOptions(allocator: std.mem.Allocator, local: Local) !std.json.ObjectMap {
        var out: std.json.ObjectMap = .empty;

        if (local.entry.raw) |raw| {
            if (raw == .object) {
                if (raw.object.get("options")) |o| {
                    if (o == .object) {
                        var it = o.object.iterator();
                        while (it.next()) |e| try out.put(allocator, e.key_ptr.*, e.value_ptr.*);
                    }
                }
            }
        }

        if (out.get("relative") == null) {
            try out.put(allocator, "relative", .{ .bool = !isAbsolutePath(local.url) });
        }
        return out;
    }

    /// `Filesystem::isAbsolutePath`, plus the `~` that `Platform::expandPath`
    /// turns into one before the check ever runs.
    fn isAbsolutePath(url: []const u8) bool {
        if (url.len == 0) return false;
        if (url[0] == '/' or url[0] == '\\') return true;
        if (url[0] == '~') return true;
        // `C:\…` — a drive letter, which is what Composer tests for.
        if (url.len > 1 and url[1] == ':') return true;
        return std.mem.startsWith(u8, url, "file://");
    }

    /// The commit `HEAD` names, when `dir` is its OWN git working copy.
    ///
    /// Composer replaces the options hash with this for `reference: auto`, but
    /// only behind `is_dir($path . '/.git')` — so a submodule or a linked
    /// worktree, where `.git` is a file holding `gitdir:`, is deliberately NOT
    /// covered and keeps the hash. `resolveGitDir` is therefore the wrong
    /// helper here: following the pointer would hand back a sha where Composer
    /// records a hash, for every submodule in the project.
    ///
    /// Returns null when the repository cannot be read, which is the branch
    /// Composer takes when its `git rev-list` fails: the hash stands.
    fn gitHeadOfWorkingCopy(allocator: std.mem.Allocator, io: Io, dir: []const u8) !?[]const u8 {
        const dot_git = try std.fs.path.join(allocator, &.{ dir, ".git" });
        var d = Dir.cwd().openDir(io, dot_git, .{}) catch return null;
        d.close(io);

        return headSha(allocator, io, dot_git);
    }

    /// What `git rev-parse HEAD` would print in `dir`, or null if it would
    /// fail. Unlike `gitHeadOfWorkingCopy` this FOLLOWS the `gitdir:` pointer,
    /// because `git rev-parse` works in a submodule and in a worktree too —
    /// this models the command, not Composer's `is_dir('.git')` test.
    fn gitHead(allocator: std.mem.Allocator, io: Io, dir: []const u8) !?[]const u8 {
        return headSha(allocator, io, try discoverGitDir(allocator, io, dir) orelse return null);
    }

    /// The git directory `dir` BELONGS to, found the way git finds it: look
    /// for `.git` here, then in each parent. A directory of a repository is
    /// not itself a repository, and `git rev-parse HEAD` run inside one still
    /// answers — which is the command Composer runs, so stopping at `dir`
    /// would make a path package in a monorepo look like no git at all.
    fn discoverGitDir(allocator: std.mem.Allocator, io: Io, dir: []const u8) !?[]const u8 {
        // Absolute, so the walk up terminates and does not depend on cwd.
        var at: []const u8 = Dir.cwd().realPathFileAlloc(io, dir, allocator) catch dir;
        while (true) {
            const git_dir = try resolveGitDir(allocator, io, at);
            const head = try std.fs.path.join(allocator, &.{ git_dir, "HEAD" });
            if (Dir.cwd().access(io, head, .{})) |_| return git_dir else |_| {}
            at = std.fs.path.dirname(at) orelse return null;
            if (at.len == 0) return null;
        }
    }

    /// The commit id HEAD names inside an already-resolved git directory.
    /// Reads the ref files rather than spawning git: resolution is otherwise
    /// process-free, and `git` need not be on PATH in a deployed tree.
    fn headSha(allocator: std.mem.Allocator, io: Io, git_dir: []const u8) !?[]const u8 {
        const head_path = try std.fs.path.join(allocator, &.{ git_dir, "HEAD" });
        const head = Dir.cwd().readFileAlloc(io, head_path, allocator, .limited(4096)) catch return null;
        const text = std.mem.trim(u8, head, " \n\r\t");

        if (!std.mem.startsWith(u8, text, "ref: ")) {
            return if (isObjectId(text)) text else null;
        }
        const ref = std.mem.trim(u8, text["ref: ".len..], " \n\r\t");

        // A loose ref first, then packed-refs — the two places git keeps one.
        const loose_path = try std.fs.path.join(allocator, &.{ git_dir, ref });
        if (Dir.cwd().readFileAlloc(io, loose_path, allocator, .limited(4096))) |loose| {
            const sha = std.mem.trim(u8, loose, " \n\r\t");
            if (isObjectId(sha)) return sha;
        } else |_| {}

        const packed_path = try std.fs.path.join(allocator, &.{ git_dir, "packed-refs" });
        const packed_text = Dir.cwd().readFileAlloc(io, packed_path, allocator, .limited(4 * 1024 * 1024)) catch return null;
        var lines = std.mem.splitScalar(u8, packed_text, '\n');
        while (lines.next()) |line| {
            const row = std.mem.trim(u8, line, " \r\t");
            if (row.len == 0 or row[0] == '#' or row[0] == '^') continue;
            const sp = std.mem.indexOfScalar(u8, row, ' ') orelse continue;
            if (!std.mem.eql(u8, row[sp + 1 ..], ref)) continue;
            const sha = row[0..sp];
            if (isObjectId(sha)) return sha;
        }
        return null;
    }

    /// A git object id: 40 hex characters for sha1, 64 for a sha256 repository.
    fn isObjectId(s: []const u8) bool {
        if (s.len != 40 and s.len != 64) return false;
        for (s) |c| {
            const hex = (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F');
            if (!hex) return false;
        }
        return true;
    }
    const Memo = struct { name: []const u8, candidates: []const packagist.Candidate };

    fn pool(self: *ProjectPool) solver.Pool {
        return .{ .context = self, .lookup = lookup };
    }

    fn lookup(context: *anyopaque, allocator: std.mem.Allocator, name: []const u8) anyerror![]const packagist.Candidate {
        const self: *ProjectPool = @ptrCast(@alignCast(context));

        for (self.memo.items) |m| {
            if (std.mem.eql(u8, m.name, name)) return m.candidates;
        }

        const built = try self.build(allocator, name);
        try self.memo.append(self.allocator, .{ .name = name, .candidates = built });
        return built;
    }

    /// Every candidate for `name`, with the policy gate applied.
    ///
    /// The gate runs HERE, where candidates enter the pool, and not after the
    /// solve. Composer removes a blocked version from the pool
    /// (`SecurityAdvisoryPoolFilter`, `CooldownPoolFilter`), so `^1.0` with an
    /// advisory against 1.1.0 resolves to 1.0.0 and succeeds; checking
    /// afterwards would turn that into a failure. Only when every candidate is
    /// withheld does the search have nothing to work with, and then the claim
    /// is `PolicyBlockedEveryVersion` rather than "no such package".
    fn build(self: *ProjectPool, allocator: std.mem.Allocator, name: []const u8) ![]const packagist.Candidate {
        var needs_time: std.ArrayList(bool) = .empty;
        const all = try self.collect(allocator, name, &needs_time);
        const gate = self.gate orelse return all;
        if (!gate.blocksAnything()) return all;

        try self.ensureAdvisories(allocator, name);
        const findings = self.advisories.get(name) orelse &.{};

        var kept: std.ArrayList(packagist.Candidate) = .empty;
        var withheld: usize = 0;
        for (all, 0..) |c, i| {
            const subject = self.subjectOf(c, if (i < needs_time.items.len) needs_time.items[i] else false);
            switch (try gate.check(subject, findings)) {
                .allow => {},
                .block => |r| {
                    try self.removals.append(self.allocator, r);
                    withheld += 1;
                    continue;
                },
                // Not "this version is too young" — the question could not be
                // answered at all, and a gate that guesses is not a gate.
                .refuse => |why| {
                    self.policy_refusal = why;
                    return error.PolicyUndecidable;
                },
            }
            if (try self.malwareEntry(allocator, gate, c)) |hit| {
                try self.removals.append(self.allocator, .{
                    .name = c.name,
                    .version = c.version,
                    .reason = .{ .filter_list = .{
                        .list = "malware",
                        .repository = hit.repository,
                        .reason = hit.confirmed.reason,
                        .url = hit.confirmed.url,
                    } },
                });
                withheld += 1;
                continue;
            }
            try kept.append(allocator, c);
        }

        if (kept.items.len == 0 and withheld > 0) return error.PolicyBlockedEveryVersion;
        return kept.toOwnedSlice(allocator);
    }

    /// One candidate as the gate sees it.
    fn subjectOf(
        self: *const ProjectPool,
        c: packagist.Candidate,
        published_time_required: bool,
    ) policy.Subject {
        const parsed = constraint.parseVersion(c.version);
        const is_dev = if (parsed) |v| v.isBranch() or v.stability == .dev else false;

        // `abandoned` is `true` or the replacement's name, and `false` is the
        // same as absent. Reading `false` as "abandoned" would block every
        // package that bothered to say it is not.
        var abandoned: ?[]const u8 = null;
        if (c.field("abandoned")) |v| switch (v) {
            .bool => |b| abandoned = if (b) "" else null,
            .string => |t| abandoned = t,
            else => {},
        };

        return .{
            .name = c.name,
            .version = c.version,
            .abandoned = abandoned,
            .is_dev = is_dev,
            .pinned = util.contains(self.pinned, c.name),
            .published_at = policy.parseTime(c.field("published-time")),
            .released_at = policy.parseTime(c.field("time")),
            .published_time_required = published_time_required and !is_dev,
        };
    }

    /// Whether a repository's filter summary names this version AND its own
    /// package document confirms it.
    ///
    /// The summary only narrows: Composer's `getFilter` reads each candidate's
    /// package document and blocks what that document lists, so a summary hit
    /// the document does not confirm does not block. That is `policy.confirmMalware`,
    /// the same call the install gate makes. A document that cannot be fetched
    /// or read refuses the command rather than reading as unlisted.
    ///
    /// `policy.malware.block` defaults to TRUE in every scope, and packagist
    /// advertises a `malware` list, so this is on for an ordinary project that
    /// configured nothing.
    fn malwareEntry(
        self: *ProjectPool,
        allocator: std.mem.Allocator,
        gate: policy.Gate,
        c: packagist.Candidate,
    ) !?struct { confirmed: policy.MalwareEntry, repository: []const u8 } {
        if (!gate.config.malware.blocksIn(gate.scope)) return null;
        if (gate.config.malware.exempt(c.name, c.version)) return null;
        for (self.remotes) |*remote| {
            const summary = remote.malware orelse continue;
            if (summary.matches(allocator, "malware", c.name, c.version) == null) continue;

            const confirmed = policy.confirmMalware(
                allocator,
                self.io,
                self.cache_dir,
                remote.protocol.repo,
                remote.policy_doc.metadata_url,
                c.name,
                c.version,
            ) catch |e| {
                self.policy_refusal = if (e == policy.FilterReadError.NoMetadataUrl)
                    try std.fmt.allocPrint(
                        allocator,
                        "{s} lists {s} {s} as malware, but publishes no metadata-url, so the package document that confirms it cannot be read. Set \"policy.malware.block\": false if that is acceptable, or run with --no-blocking.",
                        .{ remote.label(), c.name, c.version },
                    )
                else if (policy.isDocumentReadError(e))
                    try std.fmt.allocPrint(
                        allocator,
                        "{s}'s package document for {s} cannot be read as Composer reads it. Set \"policy.malware.block\": false to proceed without it, or run with --no-blocking.",
                        .{ remote.label(), c.name },
                    )
                else
                    try std.fmt.allocPrint(
                        allocator,
                        "{s} lists {s} {s} as malware, but its package document could not be fetched ({s}). The update is refused rather than read as unlisted. Set \"policy.malware.block\": false to proceed without it, or run with --no-blocking.",
                        .{ remote.label(), c.name, c.version, reasonText(e) },
                    );
                return error.PolicyUndecidable;
            };
            if (confirmed) |hit| return .{ .confirmed = hit, .repository = remote.label() };
        }
        return null;
    }

    /// Fetch the advisories for one name, if they are not already in hand.
    ///
    /// The bulk of them arrive in one request per repository right after the
    /// metadata warm; this covers a name the warm did not discover, so that a
    /// package the solver finds late is gated too rather than waved through.
    fn ensureAdvisories(self: *ProjectPool, allocator: std.mem.Allocator, name: []const u8) !void {
        const gate = self.gate orelse return;
        if (!gate.needsAdvisories()) return;
        if (self.advisories.contains(name)) return;
        // A name with no advisories has to be recorded as such, or every
        // lookup for it asks again.
        try self.advisories.put(self.allocator, name, &.{});
        try self.loadAdvisories(allocator, &.{name});
    }

    /// Every removal recorded for one package name.
    fn removalsFor(
        self: *const ProjectPool,
        allocator: std.mem.Allocator,
        name: []const u8,
    ) ![]const policy.Removal {
        var out: std.ArrayList(policy.Removal) = .empty;
        for (self.removals.items) |r| {
            if (std.ascii.eqlIgnoreCase(r.name, name)) try out.append(allocator, r);
        }
        return out.toOwnedSlice(allocator);
    }

    /// Ask every repository that publishes advisories about these names.
    fn loadAdvisories(
        self: *ProjectPool,
        allocator: std.mem.Allocator,
        names: []const []const u8,
    ) !void {
        for (self.remotes) |*remote| {
            const rp = remote.policy_doc;
            // Composer reads the whole `security-advisories` block only inside
            // the `metadata-url` branch of the root document
            // (`ComposerRepository::loadRootServerFile`), so without one the
            // block does not exist as far as composer is concerned. `audit`
            // applies that rule; this gate did not, so a repository publishing
            // advisories with no metadata-url was IGNORED by `ppkg audit` and
            // BLOCKING on `ppkg install` — the same tool answering two ways
            // about one repository, and neither answer composer's.
            if (rp.metadata_url.len == 0) continue;
            if (rp.advisory_api.len == 0 and !rp.advisory_metadata) continue;

            var mine: std.ArrayList([]const u8) = .empty;
            for (names) |n| {
                if (solver.isPlatform(n)) continue;
                if (!remote.entry.serves(n)) continue;
                if (!remote.protocol.serves(n)) continue;
                try mine.append(allocator, n);
            }
            if (mine.items.len == 0) continue;

            // Record every name asked about, BEFORE the answer: a name with no
            // advisories has to be remembered as such, or the next lookup for
            // it asks the endpoint again. Left out, a 67-package graph made 67
            // round trips during the solve and took five seconds where the
            // ungated solve takes four milliseconds.
            for (mine.items) |n| {
                if (!self.advisories.contains(n)) try self.advisories.put(self.allocator, n, &.{});
            }

            const ctx = MetadataUrl{ .protocol = &remote.protocol };
            var found = policy.advisoriesFor(
                allocator,
                self.io,
                self.cache_dir,
                remote.protocol.repo,
                rp,
                mine.items,
                &ctx,
            ) catch |e| {
                // Losing the advisory list must never read as "no advisories".
                // That is the exact failure this gate exists to prevent, so it
                // is a refusal unless the project said to tolerate it.
                if (self.gate) |g| {
                    if (g.config.ignore_unreachable_update) {
                        try self.unreachable_advisory.append(self.allocator, remote.label());
                    } else {
                        self.policy_refusal = try std.fmt.allocPrint(
                            allocator,
                            "{s} could not be asked for security advisories ({s}), and a policy that blocks on advisories cannot be enforced without them. Set \"policy.ignore-unreachable\": [\"update\"] to tolerate it, or run with --no-blocking.",
                            .{ remote.label(), reasonText(e) },
                        );
                        return error.PolicyUndecidable;
                    }
                }
                continue;
            };

            var it = found.iterator();
            while (it.next()) |e| {
                try self.advisories.put(self.allocator, e.key_ptr.*, e.value_ptr.*);
            }
        }
    }

    fn collect(
        self: *ProjectPool,
        allocator: std.mem.Allocator,
        name: []const u8,
        needs_time: *std.ArrayList(bool),
    ) ![]const packagist.Candidate {
        var acc: std.ArrayList(packagist.Candidate) = .empty;

        // 1. path repositories — a checkout on disk beats anything remote.
        for (self.locals) |local| {
            if (!std.mem.eql(u8, local.name, name)) continue;
            if (!local.entry.serves(name)) continue;
            const one = try self.localCandidate(allocator, local);
            try acc.appendSlice(allocator, one);
            // A checkout on disk has no publication time and never needs one.
            for (one) |_| try needs_time.append(allocator, false);
            if (local.entry.canonical) return acc.toOwnedSlice(allocator);
        }

        // 2. `package` / `artifact` / `vcs` / `hg` / `svn`, in declaration
        //    order: everything read before the search started.
        for (self.groups) |group| {
            if (!group.entry.serves(name)) continue;
            var found = false;
            for (group.candidates) |c| {
                if (!std.mem.eql(u8, c.name, name)) continue;
                try acc.append(allocator, c);
                try needs_time.append(allocator, false);
                found = true;
            }
            if (found and group.entry.canonical) return acc.toOwnedSlice(allocator);
        }

        // 3. `composer` repositories, in declaration order, packagist last —
        //    and absent entirely when the project switched it off.
        for (self.remotes) |*remote| {
            // Two separate reasons not to ask, neither of them "it has no such
            // package": the project's own filter, and the repository's own
            // published list of what it holds.
            if (!remote.entry.serves(name)) continue;
            if (!remote.protocol.serves(name)) continue;

            const list = packagist.versionsOf(
                allocator,
                self.io,
                self.cache_dir,
                name,
                self.metaFor(remote),
            ) catch |e| switch (e) {
                // "Not here" — the only answer that allows the search to go on
                // to a lower-priority repository.
                packagist.Error.MetadataUnavailable, packagist.Error.NotInRepository => continue,
                // Anything else means the repository ANSWERED BADLY: a broken
                // document, or a failure on a package its own published list
                // says it has. Taking a lower repository's package of the same
                // name after that is how a lock ends up pointing at somebody
                // else's code, so the search stops here and says why.
                else => {
                    try self.failures.append(self.allocator, .{
                        .name = name,
                        .repository = remote.label(),
                        .reason = reasonText(e),
                    });
                    return e;
                },
            };

            try acc.appendSlice(allocator, list);
            // `require-published-time` is the repository's own waiver. With it
            // unset, a cooldown over a release this repository served without a
            // `published-time` is REFUSED rather than measured against the
            // package's own `time`, which a release can backdate.
            for (list) |_| try needs_time.append(allocator, remote.policy_doc.requires_published_time);
            if (list.len > 0 and remote.entry.canonical) return acc.toOwnedSlice(allocator);
        }

        if (acc.items.len == 0) return packagist.Error.MetadataUnavailable;
        return acc.toOwnedSlice(allocator);
    }

    /// A `*const fn` taking an allocator and a package name cannot carry the
    /// protocol it needs, so the protocol rides in a context the gate calls back
    /// into. One struct rather than a global, because two repositories are read in
    /// the same run.
    const MetadataUrl = struct {
        protocol: *const packagist.Protocol,

        pub fn urlFor(self: *const MetadataUrl, allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
            return self.protocol.urlFor(allocator, name, false);
        }
    };

    /// Install the gate, and forget everything decided without it.
    ///
    /// The memo is dropped because the metadata warm asks the pool for every
    /// package in the graph, and a list memoised before the gate was armed
    /// would be handed to the solver ungated — a gate that is bypassed by a
    /// cache is not a gate.
    fn arm(self: *ProjectPool, gate: policy.Gate, pinned: []const []const u8) void {
        self.gate = gate;
        self.pinned = pinned;
        self.memo.clearRetainingCapacity();
    }

    /// Read each repository's `packages.json` for what it publishes about
    /// advisories and filter lists, and fetch the filter summary when a list
    /// this run blocks on is advertised.
    fn loadRepoPolicies(self: *ProjectPool, allocator: std.mem.Allocator, gate: policy.Gate) !void {
        for (self.remotes) |*remote| {
            // `repositories[].filter` is the PROJECT's switch and lives on the
            // manifest ENTRY, not in the document the repository serves. Update
            // used to ignore it entirely, so an operator who turned a list off
            // was obeyed by `install` and `audit` and overruled by `update`.
            var user_filter: ?std.json.Value = null;
            if (remote.entry.raw) |raw| {
                if (raw == .object) user_filter = raw.object.get("filter");
            }

            remote.policy_doc = policy.repoPolicy(
                allocator,
                self.io,
                self.cache_dir,
                remote.protocol.repo,
                policy.document_ttl_seconds,
                user_filter,
            ) catch |e| switch (e) {
                // Composer throws on a `filter` setting it cannot read rather
                // than running without it, and so does `install`. Degrading to
                // "no policy" here would turn a typo in the project's own
                // manifest into a silently unscreened update.
                policy.FilterReadError.UnsupportedFilterConfig => {
                    self.policy_refusal = try std.fmt.allocPrint(
                        allocator,
                        "{s} has a \"filter\" setting in this project's repositories[] that cannot be read: it must be false, or an object whose values are all booleans. Composer refuses to run with anything else, and so does this.",
                        .{remote.label()},
                    );
                    return error.PolicyUndecidable;
                },
                // The document itself could not be read. That is not "this
                // repository publishes nothing": it is "nobody asked it", and a
                // run with a gate on must not read the two the same way.
                else => blk: {
                    if (gate.config.malware.blocksIn(gate.scope) or gate.config.advisories.list.blocksIn(gate.scope)) {
                        if (gate.config.ignore_unreachable_update) {
                            try self.unreachable_advisory.append(self.allocator, remote.label());
                        } else {
                            self.policy_refusal = try std.fmt.allocPrint(
                                allocator,
                                "{s} could not serve the packages.json that declares its advisory and filter-list endpoints ({s}), so this run cannot tell whether it publishes any. Set \"policy.ignore-unreachable\": [\"update\"] to tolerate it, or run with --no-blocking.",
                                .{ remote.label(), reasonText(e) },
                            );
                            return error.PolicyUndecidable;
                        }
                    }
                    break :blk .{};
                },
            };

            // `require-published-time` is declared on the ENTRY, not served by
            // the repository: it is the project saying it accepts the weaker
            // guarantee from this one.
            if (remote.entry.raw) |raw| {
                if (raw == .object) {
                    if (raw.object.get("require-published-time")) |v| {
                        if (v == .bool) remote.policy_doc.requires_published_time = v.bool;
                    }
                }
            }

            if (!gate.config.malware.blocksIn(gate.scope)) continue;
            if (!util.contains(remote.policy_doc.filter_lists, "malware")) continue;

            // Composer POSTs to `api-url` and then never reads the summary, so
            // reading the summary instead can give a different answer about the
            // same package. `install` refuses here (`filterDocOf`); update
            // refused nothing, which is how one repository came to be screened
            // by one command and not by the other.
            if (remote.policy_doc.filter_api.len > 0) {
                self.policy_refusal = try std.fmt.allocPrint(
                    allocator,
                    "{s} answers its \"malware\" filter list over filter.api-url, which composer POSTs to and this tool does not ask; reading its summary instead could give a different answer about the same package. Set \"policy.malware.block\": false if that is acceptable, or run with --no-blocking.",
                    .{remote.label()},
                );
                return error.PolicyUndecidable;
            }

            if (remote.policy_doc.filter_summary.len == 0) {
                // The repository advertises a malware list in a shape with no
                // summary to read. Permitting silently would leave a policy
                // that is on by default enforcing nothing, so it refuses and
                // names the switch.
                self.policy_refusal = try std.fmt.allocPrint(
                    allocator,
                    "{s} advertises a \"malware\" filter list but publishes no filter.summary-url, and this tool reads only that shape. Set \"policy.malware.block\": false if that is acceptable, or run with --no-blocking.",
                    .{remote.label()},
                );
                return error.PolicyUndecidable;
            }

            remote.malware = policy.filterSummary(
                allocator,
                self.io,
                self.cache_dir,
                remote.protocol.repo,
                remote.policy_doc.filter_summary,
                policy.document_ttl_seconds,
            ) catch |e| {
                if (gate.config.ignore_unreachable_update) {
                    try self.unreachable_malware.append(self.allocator, remote.label());
                    continue;
                }
                self.policy_refusal = try std.fmt.allocPrint(
                    allocator,
                    "{s} could not serve its malware filter list ({s}), and \"policy.malware.block\" is on. Set \"policy.ignore-unreachable\": [\"update\"] to tolerate it, or run with --no-blocking.",
                    .{ remote.label(), reasonText(e) },
                );
                return error.PolicyUndecidable;
            };
        }
    }

    /// The metadata options for one repository: its url, and the layout it
    /// published. The protocol is passed BY POINTER into the arena the remotes
    /// live in, so a worker thread reading it sees the discovered values.
    fn metaFor(self: *const ProjectPool, remote: *const Remote) packagist.Options {
        var opts = self.meta;
        opts.repo = remote.protocol.repo;
        opts.protocol = &remote.protocol;
        return opts;
    }

    /// One repository failure, in words an operator can act on.
    ///
    /// `@errorName` is not that: `RepositoryUnavailable` is the name of a Zig
    /// declaration, and a reader cannot tell from it whether the repository was
    /// unreachable, refused them, or served something unparseable — which are
    /// three different things to go and fix.
    fn reasonText(e: anyerror) []const u8 {
        return switch (e) {
            packagist.Error.RepositoryUnavailable => "could not be reached, or answered with something other than an authoritative 404",
            packagist.Error.NetworkDisabled => "was NOT ASKED: COMPOSER_DISABLE_NETWORK is set and nothing is cached for this package. Unset it, or prime the cache from a machine that has the network",
            packagist.Error.MalformedMetadata => "served a metadata document that could not be parsed",
            packagist.Error.MetadataUnavailable => "published this package in its own available-packages list and then failed to serve it",
            error.InsecureUrl => "would have been fetched over plain HTTP, which `config.secure-http` forbids",
            else => "could not be read",
        };
    }

    /// Why no repository could serve `name` — repository by repository.
    ///
    /// The one claim this must never make is that a package does not exist
    /// when the truth is that the repository holding it was never asked. Each
    /// line says which of the two happened.
    fn explainMiss(self: *const ProjectPool, allocator: std.mem.Allocator, name: []const u8) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;

        // A repository that answered badly comes first, and ends the
        // explanation: the search deliberately stopped there rather than take
        // a different repository's package of the same name.
        for (self.failures.items) |f| {
            if (!std.mem.eql(u8, f.name, name)) continue;
            try out.append(allocator, try std.fmt.allocPrint(
                allocator,
                "{s}: {s} — the search STOPPED here rather than take another repository's package of this name",
                .{ f.repository, f.reason },
            ));
            return out.toOwnedSlice(allocator);
        }

        for (self.groups) |group| {
            if (group.entry.serves(name)) continue;
            try out.append(allocator, try std.fmt.allocPrint(
                allocator,
                "{s}: not consulted — this project's {s} list for it does not cover {s}",
                .{ group.entry.label(), if (group.entry.only.len > 0) "`only`" else "`exclude`", name },
            ));
        }

        for (self.remotes) |remote| {
            if (!remote.entry.serves(name)) {
                try out.append(allocator, try std.fmt.allocPrint(
                    allocator,
                    "{s}: not consulted — this project's {s} list for it does not cover {s}",
                    .{ remote.label(), if (remote.entry.only.len > 0) "`only`" else "`exclude`", name },
                ));
                continue;
            }
            if (!remote.protocol.serves(name)) {
                try out.append(allocator, try std.fmt.allocPrint(
                    allocator,
                    "{s}: not consulted — its own available-packages list does not contain {s}",
                    .{ remote.label(), name },
                ));
                continue;
            }
            try out.append(allocator, try std.fmt.allocPrint(
                allocator,
                "{s}: queried, and has no package by that name",
                .{remote.label()},
            ));
        }

        if (self.packagist_disabled_as.len > 0) {
            try out.append(allocator, try std.fmt.allocPrint(
                allocator,
                "packagist.org: NEVER queried — composer.json switches it off with {{\"{s}\": false}}",
                .{self.packagist_disabled_as},
            ));
        }

        return out.toOwnedSlice(allocator);
    }

    /// A path repository contributes exactly one candidate: whatever is on disk.
    /// `COMPOSER_ROOT_VERSION` for a path package, when Composer would use it:
    /// the variable is set to a truthy value AND `git rev-parse HEAD` answers
    /// the same commit in the package directory and in the project root. Both
    /// reads must succeed — Composer's condition is two successful `execute`
    /// calls with equal output, so a directory with no git is not a match.
    fn rootVersionForPath(self: *ProjectPool, allocator: std.mem.Allocator, dir: []const u8) !?[]const u8 {
        const root_version = self.root_version_env orelse return null;
        const here = (try gitHead(allocator, self.io, dir)) orelse return null;
        const root = (try gitHead(allocator, self.io, self.root_dir)) orelse return null;
        if (!std.mem.eql(u8, here, root)) return null;
        return root_version;
    }

    fn localCandidate(self: *ProjectPool, allocator: std.mem.Allocator, local: Local) ![]const packagist.Candidate {
        const path = try std.fs.path.join(allocator, &.{ local.dir, "composer.json" });
        const source = Dir.cwd().readFileAlloc(self.io, path, allocator, .limited(4 * 1024 * 1024)) catch {
            return error.NotFound;
        };
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, allocator, source, .{});
        if (parsed != .object) return error.NotFound;

        var obj = try parsed.object.clone(allocator);

        // `$this->options` as `PathRepository::__construct` builds it: the
        // entry's `options` object exactly as declared, with `relative`
        // APPENDED when the project did not set it. Everything below reads
        // this and nothing else — each of the four keys Composer documents
        // here changes what lands in the lock.
        const options = try pathOptions(allocator, local);

        // `options.versions[<name>]` wins over a declared `version`: the
        // package is parsed first and the pin written over it afterwards.
        // This is the key the kernel's own `alfacode-team/http` entry uses,
        // and reading it as absent is what made this package REFUSE a project
        // Composer locks without complaint.
        const pinned: ?[]const u8 = blk: {
            const v = options.get("versions") orelse break :blk null;
            if (v != .object) break :blk null;
            const pin = v.object.get(local.name) orelse break :blk null;
            break :blk if (pin == .string) pin.string else null;
        };

        // A path package has no version of its own; Composer gives it the branch
        // it is checked out on, and the branch-alias is what lets a numeric
        // constraint match it.
        //
        // Before the guess there is one more source, and only when nothing has
        // named a version yet: `COMPOSER_ROOT_VERSION`, when this package's git
        // HEAD is the same commit as the project's own. That is the monorepo
        // shape — `{"type":"path","url":"packages/*"}` over directories of the
        // repository being built — where Composer names every path package
        // after the root instead of after the branch.
        const declared: ?[]const u8 = if (obj.get("version")) |v| switch (v) {
            .string => |s| s,
            else => null,
        } else null;

        const version = pinned orelse declared orelse
            (try self.rootVersionForPath(allocator, local.dir)) orelse
            try self.pathVersion(allocator, local.dir);

        try obj.put(allocator, "version", .{ .string = version });

        // `ArrayLoader` defaults a package with no declared type to `library`,
        // and the lock dumper writes the field unconditionally — so a path
        // package whose composer.json omits it still ends up with it in the
        // lock. Omitting it here is a one-line diff against every lock
        // Composer writes for the same project.
        if (obj.get("type") == null) try obj.put(allocator, "type", .{ .string = "library" });

        // The `dist` a path package gets. Without it the lock records a package
        // with no source of any kind, and `install` refuses it — correctly,
        // because nothing in the entry says where the files are.
        //
        // `PathRepository::initialize`:
        //
        //     dist.type      "path"
        //     dist.url       the url AS DECLARED, relative to the project
        //     dist.reference per `options.reference`, below
        var dist: std.json.ObjectMap = .empty;
        try dist.put(allocator, "type", .{ .string = "path" });
        try dist.put(allocator, "url", .{ .string = local.url });

        // `options.reference` — default `auto`:
        //
        //     none            dist.reference is NULL
        //     config | auto   sha1(composer.json bytes . serialize(options))
        //     anything else   no `reference` key at all
        //
        // and then, for `auto` ONLY, a path that is its own git working copy
        // replaces that hash with the commit HEAD points at. `is_dir` is the
        // condition Composer uses, so a submodule or a worktree — where `.git`
        // is a FILE — keeps the hash. Every module in the hkm kernel is a
        // submodule, which is why its committed lock holds hashes.
        const ref_mode: []const u8 = if (options.get("reference")) |r|
            (if (r == .string) r.string else "")
        else
            "auto";

        const is_auto = std.mem.eql(u8, ref_mode, "auto");
        if (std.mem.eql(u8, ref_mode, "none")) {
            // `$package['dist']['reference'] = null` — and then `ArrayDumper`
            // writes `dist.reference` only `if (null !== $value)`, so the key
            // is ABSENT from the lock rather than present and null. A null
            // there would be a value `install` has to interpret.
        } else if (is_auto or std.mem.eql(u8, ref_mode, "config")) {
            const hashed = try pathReference(allocator, source, options);
            const head: ?[]const u8 = if (is_auto)
                try gitHeadOfWorkingCopy(allocator, self.io, local.dir)
            else
                null;
            try dist.put(allocator, "reference", .{ .string = head orelse hashed });
        }
        try obj.put(allocator, "dist", .{ .object = dist });

        // `array_intersect_key($this->options, ['symlink' => true, 'relative'
        // => true])` — only those two keys, in the order `$this->options`
        // holds them, and `versions` deliberately not among them.
        //
        // Dropping `symlink: false` here is not a cosmetic lock diff: it is
        // the flag `install` reads to decide between a symlink and a copy, so
        // a lock written without it makes the next install SYMLINK a tree the
        // project asked to have mirrored — silently, and in the direction
        // where an edit under vendor/ writes through to the source.
        var transport: std.json.ObjectMap = .empty;
        var opt_it = options.iterator();
        while (opt_it.next()) |e| {
            const k = e.key_ptr.*;
            if (std.mem.eql(u8, k, "symlink") or std.mem.eql(u8, k, "relative")) {
                try transport.put(allocator, k, e.value_ptr.*);
            }
        }
        try obj.put(allocator, "transport-options", .{ .object = transport });

        const one = try allocator.alloc(packagist.Candidate, 1);
        one[0] = .{
            .name = local.name,
            .version = version,
            // The declared version, normalised as ArrayLoader normalises it: a
            // path package declaring `1.0.0-beta.2` is locked as `1.0.0.0-beta2`.
            .version_normalized = try lockfile.normalizeVersion(allocator, version),
            .raw = .{ .object = obj },
        };
        return one;
    }

    /// The version Composer's `VersionGuesser` gives a path package that
    /// declares none.
    ///
    /// MEASURED against Composer 2.11.4 on eight git shapes
    /// (`test/parity/path-version/`). The order below is Composer's, and four
    /// of those rows used to differ here — each one a DIFFERENT VERSION STRING
    /// in composer.lock for identical inputs, which is the one class of bug
    /// this package exists to not have:
    ///
    ///   | shape                                  | composer        | was        |
    ///   |----------------------------------------|-----------------|------------|
    ///   | on branch `master`, tagged or not       | `dev-master`    | same       |
    ///   | DETACHED at tag, a branch also there    | `0.1.4`         | dev-master |
    ///   | DETACHED at tag, no branch there        | `0.1.4`         | dev-<sha>  |
    ///   | DETACHED, no tag, a branch there        | `dev-<sha>`     | dev-master |
    ///   | DETACHED, no tag, no branch             | `dev-<sha>`     | same       |
    ///   | no `.git` at all                        | `dev-main`      | same       |
    ///   | on branch `feature/x`                   | `dev-feature/x` | dev-x      |
    ///
    /// Two things that look sensible and are NOT what Composer does, both of
    /// which this used to do:
    ///
    ///   * **A branch sitting on the detached commit is not used.** Composer
    ///     reads the branch from `git branch`'s CURRENT-branch marker, and a
    ///     detached HEAD has none — it does not then go looking for a branch
    ///     that happens to point at the same commit. Preferring `master` here
    ///     was a guess, and it is why `phpshots/bind-it` resolved as
    ///     `dev-master` against a lock Composer had written as `0.1.4`.
    ///   * **`basename` is wrong for a branch name.** `refs/heads/feature/x` is
    ///     the branch `feature/x`, not `x`; Composer locks `dev-feature/x`.
    fn pathVersion(self: *ProjectPool, allocator: std.mem.Allocator, dir: []const u8) ![]const u8 {
        // The repository the package BELONGS to, not one it must itself be:
        // Composer guesses by running git inside the directory, and git walks
        // up. A `packages/x` with no `.git` of its own in a monorepo is named
        // after the branch the monorepo is on — measured, `test/parity/
        // path-options/` row `enclosing`, where Composer says `dev-topic`
        // and stopping at the directory said `dev-main`.
        const git_dir = (try discoverGitDir(allocator, self.io, dir)) orelse return "dev-main";
        const head_path = try std.fs.path.join(allocator, &.{ git_dir, "HEAD" });

        const head = Dir.cwd().readFileAlloc(self.io, head_path, allocator, .limited(4096)) catch {
            // No VCS at all. `PathRepository::initialize` ends with
            // `$package['version'] = 'dev-main'` when `guessVersion` has
            // nothing to say, so a path package in a plain directory locks as
            // `dev-main` — not as the name of the branch git would have been
            // on. Measured against Composer 2.11.2 on a fixture with no `.git`.
            return "dev-main";
        };
        const trimmed = std.mem.trim(u8, head, " \n\r\t");

        if (std.mem.startsWith(u8, trimmed, "ref: ")) {
            const ref = std.mem.trim(u8, trimmed["ref: ".len..], " \n\r\t");
            // The WHOLE name under refs/heads/, slashes included.
            const name = if (std.mem.startsWith(u8, ref, "refs/heads/"))
                ref["refs/heads/".len..]
            else
                std.fs.path.basename(ref);
            return std.fmt.allocPrint(allocator, "dev-{s}", .{name});
        }

        // Detached HEAD — the normal state of a submodule pinned to a commit.
        // Composer's guesser asks `git describe --exact-match --tags` here and
        // uses the TAG when HEAD sits exactly on one. That is the whole of the
        // special case: no tag means `dev-<sha>`.
        if (try self.exactTag(allocator, dir, git_dir, trimmed)) |tag| return tag;
        return std.fmt.allocPrint(allocator, "dev-{s}", .{trimmed});
    }

    /// The tag whose target is exactly `sha`, or null.
    ///
    /// Ref FILES first, because resolution is otherwise process-free and they
    /// answer every shape but one: a lightweight tag names the commit directly,
    /// and `packed-refs` carries a `^{}` peel line for an annotated tag it
    /// holds. The exception is an annotated tag whose OBJECT lives in a
    /// packfile — exactly `phpshots/bind-it` — where the loose ref names the
    /// tag object and peeling it would mean reading the pack index and its
    /// delta chains. For that one case git is asked, if it is there; Composer
    /// requires git for this guess at all, so needing it is no new dependency.
    /// With no git and no peel line the answer is null, and the caller falls
    /// back to `dev-<sha>` rather than inventing a version.
    fn exactTag(
        self: *ProjectPool,
        allocator: std.mem.Allocator,
        dir: []const u8,
        git_dir: []const u8,
        sha: []const u8,
    ) !?[]const u8 {
        if (try looseTagAt(allocator, self.io, git_dir, sha)) |t| return t;
        if (try packedTagAt(allocator, self.io, git_dir, sha)) |t| return t;

        const env = self.env orelse return null;
        if (!git.available(allocator, self.io, env)) return null;
        const out = git.run(allocator, self.io, env, &.{
            "git", "-C", dir, "describe", "--exact-match", "--tags", sha,
        }) catch return null;
        const name = std.mem.trim(u8, out, " \n\r\t");
        if (name.len == 0) return null;
        return try allocator.dupe(u8, name);
    }

    /// A loose `refs/tags/**` whose file content is `sha` — a LIGHTWEIGHT tag.
    ///
    /// Walked recursively: `refs/tags/v1/1.0` is a legal tag name.
    fn looseTagAt(
        allocator: std.mem.Allocator,
        io: Io,
        git_dir: []const u8,
        sha: []const u8,
    ) !?[]const u8 {
        const root = try std.fs.path.join(allocator, &.{ git_dir, "refs", "tags" });
        return walkTags(allocator, io, root, "", sha);
    }

    fn walkTags(
        allocator: std.mem.Allocator,
        io: Io,
        base: []const u8,
        prefix: []const u8,
        sha: []const u8,
    ) !?[]const u8 {
        var d = Dir.cwd().openDir(io, base, .{ .iterate = true }) catch return null;
        defer d.close(io);

        var it = d.iterate();
        while (try it.next(io)) |entry| {
            const name = if (prefix.len == 0)
                try allocator.dupe(u8, entry.name)
            else
                try std.fmt.allocPrint(allocator, "{s}/{s}", .{ prefix, entry.name });

            if (entry.kind == .directory) {
                const sub = try std.fs.path.join(allocator, &.{ base, entry.name });
                if (try walkTags(allocator, io, sub, name, sha)) |t| return t;
                continue;
            }
            if (entry.kind != .file) continue;

            const ref_path = try std.fs.path.join(allocator, &.{ base, entry.name });
            const body = Dir.cwd().readFileAlloc(io, ref_path, allocator, .limited(256)) catch continue;
            if (std.mem.eql(u8, std.mem.trim(u8, body, " \n\r\t"), sha)) return name;
        }
        return null;
    }

    /// `packed-refs`, where an annotated tag git has packed carries its peeled
    /// commit on the following `^<sha>` line.
    fn packedTagAt(
        allocator: std.mem.Allocator,
        io: Io,
        git_dir: []const u8,
        sha: []const u8,
    ) !?[]const u8 {
        const path = try std.fs.path.join(allocator, &.{ git_dir, "packed-refs" });
        const body = Dir.cwd().readFileAlloc(io, path, allocator, .limited(4 * 1024 * 1024)) catch return null;

        var last_tag: ?[]const u8 = null;
        var lines = std.mem.splitScalar(u8, body, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \r\t");
            if (line.len == 0 or line[0] == '#') continue;

            // `^<sha>` peels the ref on the line ABOVE it.
            if (line[0] == '^') {
                if (last_tag) |t| {
                    if (std.mem.eql(u8, line[1..], sha)) return t;
                }
                continue;
            }

            last_tag = null;
            const space = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
            const ref_sha = line[0..space];
            const ref_name = std.mem.trim(u8, line[space + 1 ..], " \t");
            if (!std.mem.startsWith(u8, ref_name, "refs/tags/")) continue;

            const tag = ref_name["refs/tags/".len..];
            // A lightweight tag in packed-refs names the commit outright.
            if (std.mem.eql(u8, ref_sha, sha)) return tag;
            last_tag = tag;
        }
        return null;
    }

    /// `<dir>/.git`, following the `gitdir:` indirection when it is a file.
    fn resolveGitDir(allocator: std.mem.Allocator, io: Io, dir: []const u8) ![]const u8 {
        const dot_git = try std.fs.path.join(allocator, &.{ dir, ".git" });

        const body = Dir.cwd().readFileAlloc(io, dot_git, allocator, .limited(4096)) catch {
            return dot_git; // a real directory
        };
        const text = std.mem.trim(u8, body, " \n\r\t");
        if (!std.mem.startsWith(u8, text, "gitdir:")) return dot_git;

        const target = std.mem.trim(u8, text["gitdir:".len..], " \n\r\t");
        if (target.len > 0 and target[0] == '/') return allocator.dupe(u8, target);
        return std.fs.path.join(allocator, &.{ dir, target });
    }
};

pub const Options = struct {
    dev: bool = true,
    check: bool = false,
    with_dev_branches: bool = false,
    /// Write the resolution to composer.lock.
    write: bool = false,
    /// Resolve and report what WOULD be written, touching nothing.
    dry_run: bool = false,
    /// Re-list vcs refs even when a cached listing is still within its TTL.
    refresh: bool = false,
    /// Proceed despite a blocking compatibility finding.
    ///
    /// The operator's override, not a default: only they can know that their
    /// `vcs` entry mirrors the packagist package it shadows.
    ignore_unsupported: bool = false,
    /// The ROOT package's `scripts` — `pre-update-cmd` and `post-update-cmd`
    /// fire around a run that WRITES. A `--check` or `--dry-run` raises
    /// neither, because nothing happened for a hook to react to.
    scripts: scripts_mod.Options = .{},
    /// Whether THIS call dispatches `post-update-cmd`.
    ///
    /// False when an install follows, which then dispatches it at the end —
    /// where Composer's `Installer::run` has it, after the autoloader is
    /// written. `pre-update-cmd` has no such flag because it belongs here
    /// either way: it fires before the resolution it is meant to guard.
    post_update_script: bool = true,

    // ── partial update ────────────────────────────────────────────────────────

    /// Package names this run may move. Empty means every package.
    ///
    /// `composer update vendor/name` — the difference between reviewing one
    /// dependency bump and reviewing all of them. Patterns are accepted
    /// (`symfony/*`), as Composer accepts them.
    only: []const []const u8 = &.{},
    /// `-w` — also move what the named packages require, EXCEPT packages the
    /// root requires directly. Those are the project's own declarations, and
    /// moving one because something else pulled it in is a change the operator
    /// did not ask for.
    with_dependencies: bool = false,
    /// `-W` — move the transitive dependencies too, root requirements included.
    with_all_dependencies: bool = false,
    /// `--root-reqs` — restrict the update to first-degree dependencies.
    root_reqs_only: bool = false,
    /// `--lock` — re-write the lock without moving a single version.
    ///
    /// For a manifest edit that does not change what resolves: the lock's
    /// content-hash goes stale and every later command warns about it. This
    /// pins everything and rewrites the file.
    lock_only: bool = false,
    /// `--with vendor/name:^2.0`, and the `vendor/name:^2.0` form of the
    /// packages argument: a constraint that applies to THIS RUN only.
    ///
    /// Held as written, not parsed: the name may be a pattern (`acme/*`),
    /// which expands over the root requirements, and the subset check that
    /// follows quotes both the constraint and the pattern back.
    with: []const TemporaryRequest = &.{},
    /// `--patch-only` — every non-dev locked package is additionally held to
    /// `~X.Y.Z` of the version it is at.
    patch_only: bool = false,
    /// Filled with the names the lock gained or moved, when a caller asks.
    ///
    /// `--bump-after-update` bumps exactly those: Composer collects them from
    /// the lock transaction's Install and Update operations (removals are not
    /// collected — a package that left has no constraint left to raise). An
    /// out-parameter rather than a return value because `command` already
    /// returns an exit code, and because a dry run must report the same set
    /// without writing anything.
    changed_out: ?*std.ArrayList(Changed) = null,
    /// `--minimal-changes` (`-m`), `COMPOSER_MINIMAL_CHANGES=1` or
    /// `config.update-with-minimal-changes`: keep every package the lock
    /// already holds where it is, unless the resolution cannot.
    ///
    /// Not a pin. A package that cannot stay still moves — which is what makes
    /// this usable after a manifest edit, and what makes it do nothing at all
    /// when there is no edit and no package named.
    minimal_changes: bool = false,
    /// `--prefer-lowest` — take the floor of every constraint.
    prefer_lowest: bool = false,
    /// `--prefer-stable` on the command line, overriding the manifest.
    prefer_stable: bool = false,
    /// `--ignore-platform-req` — platform requirements not to enforce.
    ignore_platform: platform_mod.Ignore = .{},
    /// `--no-blocking` / `--no-security-blocking` / `--no-cooldown` /
    /// `--no-audit` / `--audit-format`, and the `COMPOSER_NO_*` spellings of
    /// the first three.
    policy: policy.Flags = .{},
};

/// A package the lock gained or moved, with the version it moved TO.
///
/// The version matters for `--dry-run`: no lock is written then, so `bump`
/// cannot read the new versions back off disk and has to be handed them.
pub const Changed = struct {
    name: []const u8,
    version: []const u8,
};

/// One `--with` entry, as the operator wrote it.
pub const TemporaryRequest = struct {
    /// A package name, or a pattern containing `*`.
    name: []const u8,
    /// The constraint text.
    constraint: []const u8,
};

/// Turn the `--with` requests and `--patch-only` into the pool filter the
/// solver applies, refusing the run when one of them contradicts the manifest.
///
/// Composer does this in `UpdateCommand` before it loads a repository
/// (UpdateCommand.php:170-217), and the order matters: a `--with` that cannot
/// intersect the root requirement is reported against the MANIFEST, with the
/// `require` command named as the way to change it for good. Doing it after
/// resolution would instead report "nothing satisfies ^1.0", which sends the
/// reader looking for a release rather than at the flag they typed.
fn temporaryConstraints(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    root: manifest.Manifest,
    opts: Options,
) !?[]const solver.Temporary {
    var out: std.ArrayList(solver.Temporary) = .empty;

    // `array_merge(getRequires(), getDevRequires())` — a dev requirement is
    // checked exactly like a production one.
    var root_reqs: std.ArrayList(manifest.Dep) = .empty;
    try root_reqs.appendSlice(allocator, root.require);
    try root_reqs.appendSlice(allocator, root.require_dev);

    for (opts.with) |req| {
        const lower = try std.ascii.allocLowerString(allocator, req.name);
        const parsed = constraint.parse(allocator, req.constraint) catch {
            prompt.err(try std.fmt.allocPrint(
                allocator,
                "Could not parse version constraint {s}: Invalid version string \"{s}\"",
                .{ req.constraint, req.constraint },
            ));
            return null;
        };

        if (std.mem.indexOfScalar(u8, lower, '*') != null) {
            for (root_reqs.items) |dep| {
                if (!nameMatches(lower, dep.name)) continue;
                try out.append(allocator, .{ .name = dep.name, .allows = parsed });
                if (!try intersects(allocator, parsed, dep.constraint)) {
                    prompt.err(try std.fmt.allocPrint(
                        allocator,
                        "The temporary constraint \"{s}\" for \"{s}\" matching \"{s}\" must be a subset of the constraint in your composer.json ({s})",
                        .{ req.constraint, lower, dep.name, dep.constraint },
                    ));
                    return null;
                }
            }
            continue;
        }

        try out.append(allocator, .{ .name = lower, .allows = parsed });
        for (root_reqs.items) |dep| {
            if (!std.ascii.eqlIgnoreCase(dep.name, lower)) continue;
            if (try intersects(allocator, parsed, dep.constraint)) break;
            prompt.err(try std.fmt.allocPrint(
                allocator,
                "The temporary constraint \"{s}\" for \"{s}\" must be a subset of the constraint in your composer.json ({s})",
                .{ req.constraint, lower, dep.constraint },
            ));
            // On stdout, where Composer puts it: it is the instruction, not the
            // diagnosis.
            prompt.plain(try std.fmt.allocPrint(
                allocator,
                "Run `ppkg require {s}` or `ppkg require {s}:{s}` instead to replace the constraint",
                .{ lower, lower, req.constraint },
            ));
            return null;
        }
    }

    if (opts.patch_only) {
        const lock = lockfile.read(allocator, io, env, root_dir) catch {
            prompt.err("patch-only can only be used with a lock file present");
            return null;
        };
        for (try lock.selected(allocator, true)) |pkg| {
            // `$package->isDev()`: a dev version has no patch line to hold.
            if (std.mem.startsWith(u8, pkg.version, "dev-")) continue;
            if (std.mem.endsWith(u8, pkg.version, "-dev")) continue;

            const line = patchLine(pkg.version) orelse continue;
            const tilde = try std.fmt.allocPrint(allocator, "~{s}", .{line});
            const parsed = constraint.parse(allocator, tilde) catch continue;

            // A `--with` for the same package is AND-ed with this, not
            // replaced: `--with acme/lib:1.1.* --patch-only` must honour both.
            var merged = false;
            for (out.items) |*t| {
                if (!std.ascii.eqlIgnoreCase(t.name, pkg.name)) continue;
                t.allows = try constraint.combineConstraints(allocator, &.{ t.allows, parsed }, true);
                merged = true;
                break;
            }
            if (!merged) try out.append(allocator, .{ .name = pkg.name, .allows = parsed });
        }
    }

    const slice: []const solver.Temporary = try out.toOwnedSlice(allocator);
    return slice;
}

/// `Intervals::haveIntersections` over a constraint and a manifest's text.
fn intersects(allocator: std.mem.Allocator, want: constraint.Constraint, text: []const u8) !bool {
    const theirs = constraint.parse(allocator, text) catch return true;
    return constraint.haveIntersections(allocator, want, theirs) catch true;
}

/// `{^(\d+\.\d+\.\d+)}` over a version: the `X.Y.Z` a `--patch-only` run
/// holds the package to. Null when the version does not start with three
/// numeric components, which is Composer's `continue`.
fn patchLine(version: []const u8) ?[]const u8 {
    const v = std.mem.trimStart(u8, version, "v");
    var seen: usize = 0;
    var i: usize = 0;
    while (seen < 3) : (seen += 1) {
        const start = i;
        while (i < v.len and std.ascii.isDigit(v[i])) i += 1;
        if (i == start) return null;
        if (seen < 2) {
            if (i >= v.len or v[i] != '.') return null;
            i += 1;
        }
    }
    return v[0..i];
}

/// The packages a partial update must NOT move.
///
/// Everything in the lock except what was named (and, under `-w`/`-W`, what
/// those depend on). A package with no pin is free to move; a pinned one is
/// offered exactly the version the lock holds.
fn computePins(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    root: manifest.Manifest,
    opts: Options,
) ![]const solver.Pin {
    if (!opts.lock_only and opts.only.len == 0 and !opts.root_reqs_only) return &.{};

    const lock = lockfile.read(allocator, io, env, root_dir) catch {
        // Nothing to hold anything at. Naming packages to update when there is
        // no lock is a request that cannot be honoured, and resolving
        // everything instead would quietly do the opposite of what was asked.
        prompt.err(try std.fmt.allocPrint(
            allocator,
            "A partial update needs an existing {s} — there is none here. Run a full update first.",
            .{try rootfile.lockName(allocator, env)},
        ));
        return error.NoLockFile;
    };

    var free: std.ArrayList([]const u8) = .empty;
    if (!opts.lock_only) {
        if (opts.root_reqs_only) {
            for (root.require) |d| try free.append(allocator, d.name);
            if (opts.dev) for (root.require_dev) |d| try free.append(allocator, d.name);
        }
        for (lock.packages) |p| {
            for (opts.only) |pattern| {
                if (nameMatches(pattern, p.name)) {
                    try free.append(allocator, p.name);
                    break;
                }
            }
        }
        if (opts.with_dependencies or opts.with_all_dependencies) {
            try expandDependencies(allocator, lock, root, opts, &free);
            // The walk starts from the LOCK, so a listed package the lock does
            // not hold — the usual case for `require`, where the package is
            // being ADDED — contributes nothing to expand from, and the flag
            // frees less than Composer's would. Composer builds its allow-list
            // from the RESOLVED graph; `computePins` runs before `warmGraph`,
            // so no metadata for the new package exists here yet.
            //
            // MEASURED: on a tree locking psr/log 1.0.2 under `^1.0`,
            // `composer require monolog/monolog:^2.0 -W` moves psr/log to
            // 1.1.4 (reachable from monolog) and leaves an unreachable
            // guzzlehttp/promises at 1.5.0. This package leaves both. Said out
            // loud rather than left as a quiet difference in what moved.
            for (opts.only) |pattern| {
                if (std.mem.indexOfScalar(u8, pattern, '*') != null) continue;
                if (findLocked(lock, pattern) != null) continue;
                prompt.warn(try std.fmt.allocPrint(
                    allocator,
                    "{s} is not in the lock yet, so --with-dependencies cannot widen the update through it. Its own dependencies will be resolved, but packages already locked that only it reaches stay pinned. Composer would allow those to move.",
                    .{pattern},
                ));
            }
        }
    }

    var pins: std.ArrayList(solver.Pin) = .empty;
    for (lock.packages) |p| {
        if (util.contains(free.items, p.name)) continue;
        try pins.append(allocator, .{ .name = p.name, .version = p.version });
    }
    return pins.toOwnedSlice(allocator);
}

/// Every package the lock holds, as a pin list. For `--minimal-changes` with
/// no allow-list, where `computePins` deliberately returns nothing.
fn lockedVersions(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
) ![]const solver.Pin {
    const lock = lockfile.read(allocator, io, env, root_dir) catch return &.{};
    var out: std.ArrayList(solver.Pin) = .empty;
    for (lock.packages) |p| try out.append(allocator, .{ .name = p.name, .version = p.version });
    const slice: []const solver.Pin = try out.toOwnedSlice(allocator);
    return slice;
}

/// Walk `require` from the already-free packages, freeing what they reach.
///
/// `-w` stops at a package the ROOT requires directly: that is the project's
/// own declaration, and moving it because a dependency reached it is a change
/// nobody asked for. `-W` does not stop.
fn expandDependencies(
    allocator: std.mem.Allocator,
    lock: lockfile.Lock,
    root: manifest.Manifest,
    opts: Options,
    free: *std.ArrayList([]const u8),
) !void {
    var cursor: usize = 0;
    while (cursor < free.items.len) : (cursor += 1) {
        const name = free.items[cursor];
        const pkg = findLocked(lock, name) orelse continue;
        if (pkg.raw != .object) continue;
        const m = manifest.fromObject(allocator, pkg.raw.object) catch continue;
        for (m.require) |dep| {
            if (solver.isPlatform(dep.name)) continue;
            if (util.contains(free.items, dep.name)) continue;
            if (!opts.with_all_dependencies and isRootRequirement(root, dep.name)) continue;
            if (findLocked(lock, dep.name) == null) continue;
            try free.append(allocator, dep.name);
        }
    }
}

fn findLocked(lock: lockfile.Lock, name: []const u8) ?lockfile.Package {
    for (lock.packages) |p| {
        if (std.ascii.eqlIgnoreCase(p.name, name)) return p;
    }
    return null;
}

fn isRootRequirement(root: manifest.Manifest, name: []const u8) bool {
    for (root.require) |d| {
        if (std.ascii.eqlIgnoreCase(d.name, name)) return true;
    }
    for (root.require_dev) |d| {
        if (std.ascii.eqlIgnoreCase(d.name, name)) return true;
    }
    return false;
}

/// `vendor/name`, or a pattern with `*` in it — Composer accepts both.
fn nameMatches(pattern: []const u8, name: []const u8) bool {
    if (std.mem.eql(u8, pattern, "*")) return true;
    const star = std.mem.indexOfScalar(u8, pattern, '*') orelse
        return std.ascii.eqlIgnoreCase(pattern, name);
    const head = pattern[0..star];
    const tail = pattern[star + 1 ..];
    if (name.len < head.len + tail.len) return false;
    return std.ascii.startsWithIgnoreCase(name, head) and
        std.ascii.endsWithIgnoreCase(name, tail);
}

pub fn command(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    opts: Options,
) !u8 {
    const root = (try manifest.readRoot(allocator, io, env, root_dir)) orelse {
        prompt.err(try std.fmt.allocPrint(allocator, "No {s} here.", .{rootfile.manifestName(env)}));
        return 1;
    };

    // Composer refuses the whole project for a malformed inline alias, while
    // it reads the root. Refusing here, before any request, matches that.
    var alias_refusal: manifest.AliasRefusal = .{};
    const root_aliases = manifest.rootAliases(allocator, root, &alias_refusal) catch {
        prompt.err(alias_refusal.message);
        return 1;
    };
    const flags = try stabilityFlagList(allocator, root);

    prompt.intro("ppkg resolve");

    // Credentials before any request. A private repository without one is a
    // 404, and a 404 during resolution reads as "no such package".
    useCredentials(allocator, io, env, root_dir);

    // And the transport settings the same config block carries — the CA
    // bundle, `secure-http`, the cache directory. Before the first request,
    // for the same reason.
    const cfg = settings.load(allocator, io, env, root_dir);
    cfg.applyTransport();

    // Before anything is fetched or written. A project this package cannot
    // honour must hear so BEFORE it gets a lock that looks ordinary and points
    // somewhere else.
    if (try reportCompat(allocator, io, env, root_dir, root, opts.ignore_unsupported)) |code| return code;

    // `--with` and `--patch-only`, checked against the manifest before a single
    // request goes out — a contradiction between the flag and composer.json is
    // the operator's typo, and reporting it after a minute of metadata requests
    // helps nobody.
    const temporary = (try temporaryConstraints(allocator, io, env, root_dir, root, opts)) orelse return 1;

    // `pre-update-cmd` fires before any metadata is fetched, so a project can
    // refuse an update it is not ready for — which a hook running afterwards
    // could not do.
    if (opts.write and !opts.dry_run) {
        const lay = try layout.resolve(allocator, env, root_dir, root);
        const code = try scripts_mod.run(allocator, io, env, lay, .pre_update_cmd, opts.scripts);
        if (code != 0) {
            prompt.err(try std.fmt.allocPrint(
                allocator,
                "pre-update-cmd failed; {s} was not touched.",
                .{try rootfile.lockName(allocator, env)},
            ));
            return code;
        }
    }

    var locals: std.ArrayList(ProjectPool.Local) = .empty;
    for (root.repositories) |repo| {
        if (repo.kind != .path or repo.url.len == 0) continue;
        const dir = try util.resolveRepoPath(allocator, root_dir, repo.url);
        if (try manifest.read(allocator, io, dir)) |m| {
            if (m.name.len > 0) try locals.append(allocator, .{
                .name = m.name,
                .dir = dir,
                .url = repo.url,
                .entry = repo,
            });
        }
    }
    if (locals.items.len > 0) {
        prompt.item("path repositories", try std.fmt.allocPrint(allocator, "{d} pinned from disk", .{locals.items.len}));
    }

    // What this run is allowed to move. Computed before anything is fetched,
    // so a partial update with no lock fails immediately rather than after a
    // minute of metadata requests.
    const pins = try computePins(allocator, io, env, root_dir, root, opts);

    // `--minimal-changes`: the locked version of everything OUTSIDE the update
    // allow-list is preferred. With no allow-list that is every locked package
    // — which is the case the flag is for, since a partial update already
    // holds the rest still. `cfg` is consulted because Composer ORs the flag
    // with `config.update-with-minimal-changes` (UpdateCommand.php:268).
    const minimal = opts.minimal_changes or cfg.flag("update-with-minimal-changes", false);
    const preferred: []const solver.Pin = if (!minimal)
        &.{}
    else if (!opts.lock_only and opts.only.len == 0 and !opts.root_reqs_only)
        try lockedVersions(allocator, io, env, root_dir)
    else
        pins;
    if (pins.len > 0) {
        prompt.item("held at the lock", try std.fmt.allocPrint(
            allocator,
            "{d} package{s}{s}",
            .{
                pins.len,
                if (pins.len == 1) @as([]const u8, "") else "s",
                if (opts.lock_only) "  (--lock: nothing will move)" else "",
            },
        ));
    }

    var roots: std.ArrayList(solver.Requirement) = .empty;
    for (root.require) |dep| try appendRoot(allocator, dep, &roots);
    if (opts.dev) for (root.require_dev) |dep| try appendRoot(allocator, dep, &roots);

    prompt.item("root requirements", try std.fmt.allocPrint(allocator, "{d}", .{roots.items.len}));
    prompt.item("stability floor", try std.fmt.allocPrint(
        allocator,
        "{s}{s}",
        .{ root.minimum_stability, if (root.prefer_stable) "  (prefer-stable)" else "" },
    ));

    // Dev branches live in a second metadata document (`~dev.json`) and cost a
    // second request per package, so they are not fetched unconditionally. They
    // ARE fetched whenever the project's floor is below stable: a project that
    // declares `minimum-stability: dev` is very likely to require a branch
    // somewhere (this kernel requires `psr/http-message: 2.0.x-dev`), and
    // without the dev document that requirement has an empty pool and looks
    // like a package with no matching release.
    const floor = stabilityOf(root);
    // A stability flag admits dev versions of one package (`"acme/lib": "dev-main"`),
    // and a dev version is served from the dev document, so the document is read.
    const need_dev = opts.with_dev_branches or
        @backingInt(floor) < @backingInt(constraint.Stability.stable) or
        flags.len > 0;

    var project: ProjectPool = .{
        .io = io,
        .allocator = allocator,
        .root_dir = root_dir,
        .cache_dir = try fetch.cacheRoot(allocator, env, root_dir),
        .locals = locals.items,
        .root_version_env = try manifest.rootVersionFromEnv(allocator, env.get("COMPOSER_ROOT_VERSION")),
        .env = env,
        .meta = .{ .dev = need_dev },
    };

    // Every repository that is read UP FRONT, kept per declared entry and in
    // declaration order: `package` and `artifact` (local — an inline
    // definition and a file on this disk) and then the version-control kinds.
    //
    // Per entry rather than merged, because `only`, `exclude` and `canonical`
    // are the entry's properties: a flat candidate list cannot say which entry
    // served a package, so a filter on a flat list is a filter that silently
    // does nothing.
    var groups: std.ArrayList(ProjectPool.Group) = .empty;

    // `package` and `artifact`: disk work, not network work — though an
    // artifact directory still has to be unpacked once to learn what is in it.
    {
        var declared: usize = 0;
        var rejected: usize = 0;
        for (root.repositories) |entry| {
            const result = switch (entry.kind) {
                .package => repo_mod.inlinePackages(allocator, entry) catch continue,
                .artifact => repo_mod.artifacts(allocator, io, root_dir, project.cache_dir, entry) catch continue,
                else => continue,
            };
            declared += result.candidates.len;
            try groups.append(allocator, .{ .entry = entry, .candidates = result.candidates });
            // Never silent. A rejected definition is a package the project
            // thinks it has, and the failure it would otherwise produce is
            // "could not find a matching version", which sends the reader
            // looking for a typo in a name that is spelled correctly.
            for (result.rejected) |r| {
                rejected += 1;
                prompt.warn(try std.fmt.allocPrint(allocator, "{s}: {s}", .{ r.subject, r.reason }));
                if (r.refuses) {
                    // Composer loads these with no catch: the repository, and
                    // so the project, is refused. Writing a lock without the
                    // definition would be a different answer from Composer's.
                    prompt.err(try std.fmt.allocPrint(
                        allocator,
                        "{s} cannot be normalised, and Composer refuses the whole repository for it. Fix the version in that package.",
                        .{r.subject},
                    ));
                    return 1;
                }
            }
        }
        if (declared > 0 or rejected > 0) {
            prompt.item("package/artifact repositories", try std.fmt.allocPrint(
                allocator,
                "{d} version{s} declared locally",
                .{ declared, if (declared == 1) @as([]const u8, "") else "s" },
            ));
        }
    }

    // The vcs repositories, read before solving. A lookup cannot know which of
    // them publishes a given name without asking, so they are all asked once,
    // concurrently, rather than one at a time as the search stumbles into them.
    //
    // Entries that declare a filter are primed ONE AT A TIME, because the
    // parallel path merges its results and the attribution is what a filter
    // needs. That is a handful of repositories at most; the unfiltered
    // majority still goes through in one parallel pass.
    {
        var plain_repos: std.ArrayList(vcs.Repo) = .empty;
        var plain_entries: std.ArrayList(manifest.Repo) = .empty;
        var filtered_repos: std.ArrayList(vcs.Repo) = .empty;
        var filtered_entries: std.ArrayList(manifest.Repo) = .empty;

        for (root.repositories) |entry| {
            if (!entry.isVcs() or entry.url.len == 0) continue;
            // Every host and every tool is read now — GitHub over its static
            // endpoints, any other git host through a bare mirror, Mercurial
            // through a `--noupdate` clone, Subversion straight over its own
            // protocol. A non-GitHub entry used to be dropped here, which meant
            // the packagist package of the same name was taken instead: a lock
            // that looks ordinary and points at somebody else's code.
            const parsed = vcs.parseAs(allocator, entry.kind, entry.url, entry.raw) catch continue;
            if (entry.hasFilters()) {
                try filtered_repos.append(allocator, parsed);
                try filtered_entries.append(allocator, entry);
            } else {
                try plain_repos.append(allocator, parsed);
                try plain_entries.append(allocator, entry);
            }
        }

        const total = plain_repos.items.len + filtered_repos.items.len;
        if (total > 0) {
            vcs.refresh_refs = opts.refresh;
            const started_vcs = std.Io.Timestamp.now(io, .awake);
            var versions: usize = 0;
            var failed: usize = 0;
            // Accumulated across BOTH priming passes: a credential failure that
            // only raised the `failed` count would tell an operator that "some
            // repository could not be read" and leave them to guess which host
            // and why. R10 requires the host be named.
            var cred_notes: std.ArrayList(vcs.CredentialNote) = .empty;

            for (filtered_repos.items, filtered_entries.items) |one, entry| {
                const primed = vcs.prime(allocator, io, env, project.cache_dir, &.{one}, 1);
                versions += primed.candidates.len;
                failed += primed.failed;
                try cred_notes.appendSlice(allocator, primed.credentials);
                try groups.append(allocator, .{ .entry = entry, .candidates = primed.candidates });
            }

            if (plain_repos.items.len > 0) {
                const primed = vcs.prime(
                    allocator,
                    io,
                    env,
                    project.cache_dir,
                    plain_repos.items,
                    fetch.workerCount(env),
                );
                versions += primed.candidates.len;
                failed += primed.failed;
                try cred_notes.appendSlice(allocator, primed.credentials);
                // One group for the unfiltered entries: with no filter and no
                // `canonical: false` among them, which of them served a name
                // changes nothing about what the pool answers.
                try groups.append(allocator, .{
                    .entry = .{ .kind = .vcs, .url = "", .name = "vcs repositories" },
                    .candidates = primed.candidates,
                });
            }

            const ms = started_vcs.durationTo(std.Io.Timestamp.now(io, .awake)).toMilliseconds();
            prompt.item("vcs repositories", try std.fmt.allocPrint(
                allocator,
                "{d} read in {d}ms — {d} versions, no API calls",
                .{ total, ms, versions },
            ));
            if (failed > 0) {
                prompt.warn(try std.fmt.allocPrint(
                    allocator,
                    "{d} vcs repositor{s} could not be read; anything only they publish will not resolve.",
                    .{ failed, if (failed == 1) @as([]const u8, "y") else "ies" },
                ));
                // Offline mode, which is a FOURTH thing, and not a fault:
                // `git.mirror` refused to clone rather than trying and
                // failing. Composer says it per repository — "Aborting git
                // mirror sync of <url> as network is disabled" — and a reader
                // who is told only "could not be read" goes looking for a
                // repository that is working exactly as instructed.
                if (fetch.network_disabled) {
                    prompt.muted("  COMPOSER_DISABLE_NETWORK is set: a repository with no mirror in the cache was not cloned.");
                }
                // Three different things to go and fix, so three different
                // sentences. "Could not be read" is where the previous message
                // stopped, and it is the one claim none of these three is.
                for (cred_notes.items) |note| prompt.warn(switch (note.claim) {
                    .missing => try std.fmt.allocPrint(
                        allocator,
                        "no credential is configured for {s}; its repositories were not read, so nothing only they publish can resolve.",
                        .{note.host},
                    ),
                    .rejected => try std.fmt.allocPrint(
                        allocator,
                        "{s} refused the credential configured for it.",
                        .{note.host},
                    ),
                    .not_found_unauthenticated => try std.fmt.allocPrint(
                        allocator,
                        "{s}: repository not found, and nothing is configured for that host — unauthenticated, a private repository is indistinguishable from one that does not exist.",
                        .{note.host},
                    ),
                });
            }
        }
    }
    project.groups = try groups.toOwnedSlice(allocator);

    // The `composer` repositories — the ones whose protocol has to be asked
    // for. Declaration order, packagist LAST, and no packagist at all when the
    // project switched it off.
    if (try composerRemotes(allocator, io, root, project.cache_dir, opts.ignore_unsupported)) |found| {
        project.remotes = found.remotes;
        project.packagist_disabled_as = found.packagist_disabled_as;
        if (found.declared > 0) {
            prompt.item("composer repositories", try std.fmt.allocPrint(
                allocator,
                "{d} declared, searched before packagist{s}",
                .{
                    found.declared,
                    if (found.packagist_disabled_as.len > 0) " — which this project switches OFF" else "",
                },
            ));
        } else if (found.packagist_disabled_as.len > 0) {
            prompt.warn("packagist.org is switched off and no composer repository is declared: nothing here can serve a package that is not a path, vcs, package or artifact entry.");
        }
    } else {
        return 1;
    }

    // The policy gate, read before anything is fetched so that an
    // unparseable `config.policy` fails the command rather than being read as
    // "no policy". The gate is ARMED after the warm, because it needs the
    // advisory data and the names to ask about are what the warm discovers.
    const gate = blk: {
        const base = policy.fromSettings(allocator, cfg, env) catch {
            prompt.blank();
            prompt.err(try std.fmt.allocPrint(
                allocator,
                "config.policy cannot be read: {s}. It is refused rather than skipped — a security policy that fails to parse must not become no policy at all.",
                .{policy.refusal},
            ));
            return 1;
        };
        break :blk policy.Gate{
            .config = opts.policy.apply(base, env),
            .now = policy.nowSeconds(io),
            .scope = .update,
            .allocator = allocator,
        };
    };

    // A `package` repository that publishes its own filter lists. `install`
    // refuses one (`install.zig`, `policy.packageFilterRefusal`); update did not
    // look, so the same project was screened by one command and not the other.
    // Composer reads a package repository's lists like any other provider
    // (`PackageRepository::getFilterLists`), and this tool reads lists only from
    // a `composer` repository's root document.
    if (gate.config.malware.blocksIn(gate.scope)) {
        if (try policy.packageFilterRefusal(allocator, root.repositories)) |why| {
            prompt.blank();
            prompt.err(why);
            return 1;
        }
    }

    if (gate.customBlocks()) |custom| {
        prompt.blank();
        prompt.err(try std.fmt.allocPrint(
            allocator,
            "config.policy declares the custom dependency policy '{s}' with blocking on, and this tool does not fetch or evaluate a policy source document. Proceeding would leave a policy the project believes is in force enforcing nothing, so nothing was resolved. Set \"policy.{s}.block\": false, or run with --no-blocking to proceed without the gate.",
            .{ custom.list.name, custom.list.name },
        ));
        return 1;
    }

    // `needsAdvisories` as well as `blocksAnything`: `loadAdvisories` below
    // reads `remote.policy_doc`, which only this call fills, so skipping it
    // leaves every repository looking like one that publishes no advisories.
    // That is how `--no-blocking` came to silence the audit report as well as
    // the gate — the data it reports on was never fetched.
    if (gate.blocksAnything() or gate.needsAdvisories()) {
        project.loadRepoPolicies(allocator, gate) catch |e| switch (e) {
            error.PolicyUndecidable => {
                prompt.blank();
                prompt.err(project.policy_refusal);
                return 1;
            },
            else => return e,
        };
        prompt.item("policy", try policySummary(allocator, gate));
        try warnUnreachable(allocator, project.unreachable_malware.items, "Filter list data could not be fetched from some sources (ignored per policy.ignore-unreachable); matches may be incomplete:");
    } else {
        prompt.item("policy", "nothing blocks — every list is off for this run");
    }

    // Warm the metadata cache for everything this resolution is likely to
    // touch, BEFORE the solver starts asking for packages one at a time.
    //
    // The seed list is the root requirements plus, when there is a lock, every
    // package in it — the best available guess at the closure. But a first
    // resolve has no lock, and then the seeds are just the two or three direct
    // requirements: the solver discovers the other seventy one at a time, each
    // a serial round trip. Measured on a 71-package tree that was 167 seconds
    // of wall clock against 9 seconds of CPU — the process was asleep on the
    // network for 95% of it.
    //
    // So the closure is discovered in WAVES instead: fetch what is known,
    // read what those packages require, fetch all of that at once, repeat. The
    // depth of a PHP dependency graph is small, so this is a handful of
    // parallel rounds rather than one serial chain.
    {
        var seeds: std.ArrayList([]const u8) = .empty;
        for (roots.items) |r| try seeds.append(allocator, r.name);
        if (lockfile.read(allocator, io, env, root_dir) catch null) |lock| {
            for (lock.packages) |p| {
                if (util.contains(seeds.items, p.name)) continue;
                try seeds.append(allocator, p.name);
            }
        }

        const started_warm = std.Io.Timestamp.now(io, .awake);
        const warmed = try warmGraph(allocator, io, env, &project, seeds.items);

        // One advisory request per repository for the whole discovered graph,
        // then the gate goes live and the memo the warm filled is dropped.
        project.arm(gate, pinNames(allocator, pins) catch &.{});
        project.loadAdvisories(allocator, warmed.names) catch |e| switch (e) {
            error.PolicyUndecidable => {
                prompt.blank();
                prompt.err(project.policy_refusal);
                return 1;
            },
            else => return e,
        };
        try warnUnreachable(allocator, project.unreachable_advisory.items, "Security advisory data could not be fetched from some repositories (ignored per policy.ignore-unreachable); matches may be incomplete:");

        const ms = started_warm.durationTo(std.Io.Timestamp.now(io, .awake)).toMilliseconds();
        if (warmed.fetched > 0) {
            prompt.item("metadata", try std.fmt.allocPrint(
                allocator,
                "{d} packages in {d} parallel wave{s}, {d}ms",
                .{ warmed.fetched, warmed.waves, if (warmed.waves == 1) @as([]const u8, "") else "s", ms },
            ));
        }

        // A resolution made against a cached copy the repository could not
        // confirm. Composer says so, in as many words — "<url> could not be
        // fully loaded (<reason>), package information was loaded from the
        // local cache and may be out of date" — and this did not, which made
        // the most consequential thing a resolve can do invisible: the lock
        // that comes out of an offline run, or out of a run while a repository
        // is down, is indistinguishable in the output from one resolved
        // against the live index.
        if (packagist.served_stale.load(.monotonic)) {
            prompt.warn("Some package metadata could not be re-read and was served from the local cache instead — it may be out of date, and so may the lock written from it.");
            if (fetch.network_disabled) {
                prompt.muted("  COMPOSER_DISABLE_NETWORK is set, so nothing was re-read on purpose.");
            }
        }
    }

    const started = std.Io.Timestamp.now(io, .awake);
    const solver_aliases = try allocator.alloc(solver.RootAlias, root_aliases.len);
    for (root_aliases, solver_aliases) |ra, *out| {
        out.* = .{ .name = ra.package, .version = ra.version, .alias_normalized = ra.alias_normalized };
    }
    const outcome = try solver.solve(allocator, project.pool(), roots.items, .{
        .minimum_stability = floor,
        .prefer_stable = root.prefer_stable or opts.prefer_stable,
        .with_dev = need_dev,
        .prefer_lowest = opts.prefer_lowest,
        .pins = pins,
        .preferred = preferred,
        .temporary = temporary,
        .root_aliases = solver_aliases,
        .stability_flags = flags,
    });
    const elapsed_ms = started.durationTo(std.Io.Timestamp.now(io, .awake)).toMilliseconds();

    const decisions = switch (outcome) {
        .solved => |d| d,
        .unsatisfiable => |c| {
            prompt.blank();
            // A version that WOULD have satisfied the constraint and was
            // withheld by policy is not a missing version. Saying only
            // "nothing satisfies it" sends the reader looking for a release
            // that is sitting right there in the repository, so the headline
            // states BOTH halves when both are true.
            const withheld = try project.removalsFor(allocator, c.name);
            prompt.err(if (withheld.len > 0) try std.fmt.allocPrint(
                allocator,
                "No version of {s} is both acceptable to every requirement on it and permitted by config.policy:",
                .{c.name},
            ) else try std.fmt.allocPrint(
                allocator,
                "No version of {s} satisfies every requirement on it:",
                .{c.name},
            ));
            for (c.demands) |d| {
                prompt.muted(try std.fmt.allocPrint(allocator, "    {s} requires {s}", .{ d.origin, d.text }));
            }
            if (c.available.len > 0) {
                prompt.blank();
                prompt.muted(try std.fmt.allocPrint(
                    allocator,
                    "  available, and permitted: {s}",
                    .{try util.joinList(allocator, c.available)},
                ));
            } else {
                prompt.muted("  available: nothing in the pool");
            }
            try reportRemovals(allocator, &project, c.name);
            return 1;
        },
        .unavailable => |name| {
            prompt.blank();
            // Three claims, and only one of them is "no such package". The
            // solver folds every pool failure into this one outcome, so the
            // pool itself is what says which happened.
            if (project.policy_refusal.len > 0) {
                prompt.err(project.policy_refusal);
                return 1;
            }
            const withheld = try project.removalsFor(allocator, name);
            if (withheld.len > 0) {
                prompt.err(try std.fmt.allocPrint(
                    allocator,
                    "Every version of {s} that matches this project's requirements was withheld by config.policy.",
                    .{name},
                ));
                try reportRemovals(allocator, &project, name);
                return 1;
            }
            prompt.err(try std.fmt.allocPrint(
                allocator,
                "No repository in this project's pool could serve {s}.",
                .{name},
            ));
            // Which repositories were asked, and which were not — never
            // collapsed into "no such package". A name that is missing because
            // the repository holding it was switched off, or filtered out by
            // `only`/`exclude`, or absent from a repository's own
            // available-packages list, sends the reader somewhere entirely
            // different from a typo.
            for (try project.explainMiss(allocator, name)) |line| {
                prompt.muted(try std.fmt.allocPrint(allocator, "    {s}", .{line}));
            }
            return 1;
        },
        .exhausted => |steps| {
            prompt.blank();
            // Deliberately not phrased as "impossible": the search gave up.
            prompt.err(try std.fmt.allocPrint(
                allocator,
                "Gave up after {d} decisions. This resolver backtracks; it cannot prove a graph unsatisfiable the way composer's SAT solver can.",
                .{steps},
            ));
            return 1;
        },
    };

    // Composer refuses the whole project when a chosen package declares a bin
    // that escapes the bin directory, at the transaction, before anything is
    // written. The per-file skip in bin.zig is the second line of defence.
    for (decisions) |d| {
        if (try manifest.binRefusal(allocator, d.name, d.candidate.raw)) |msg| {
            prompt.err(msg);
            return 1;
        }
    }

    prompt.item("resolved", try std.fmt.allocPrint(allocator, "{d} packages in {d}ms", .{ decisions.len, elapsed_ms }));

    // A version withheld on a resolve that SUCCEEDED is the quiet half of this
    // feature: nothing in the lock records that the pool was narrowed. The
    // wording stops at what is known -- a withheld version was unavailable to
    // the resolver -- because most withheld versions are old releases the
    // solver would never have picked, and claiming "you got an older release"
    // would be false on exactly the common case (an advisory against a
    // package's whole 1.x line, resolved on 7.x).
    if (project.removals.items.len > 0) {
        prompt.warn(try std.fmt.allocPrint(
            allocator,
            "{d} package version(s) were withheld by config.policy and were not available to the resolver.",
            .{project.removals.items.len},
        ));
        // One line per PACKAGE, not per version. A long-lived package with an
        // advisory against its whole 1.x line contributes twenty-odd versions
        // to this list, and twenty identical sentences bury the one package
        // name the reader needs. `ppkg audit` is where the detail belongs.
        var said: std.ArrayList([]const u8) = .empty;
        for (project.removals.items) |r| {
            if (util.contains(said.items, r.name)) continue;
            try said.append(allocator, r.name);
            var count: usize = 0;
            for (project.removals.items) |other| {
                if (std.ascii.eqlIgnoreCase(other.name, r.name)) count += 1;
            }
            prompt.muted(try std.fmt.allocPrint(
                allocator,
                "    {s}: {d} version(s) withheld, each because it {s}",
                .{ r.name, count, try r.describe(allocator) },
            ));
        }
    }

    if (opts.policy.audits(env)) try reportAudit(allocator, &project, decisions, opts.policy.audit_format);

    if (opts.write or opts.dry_run) {
        const code = try writeLock(allocator, io, env, root_dir, root, root_aliases, decisions, locals.items, opts, cfg);
        if (code != 0 or opts.dry_run) return code;
        // Only after a lock was actually written. `post-update-cmd` exists to
        // react to a changed dependency set, and a dry run changed nothing.
        //
        // Deferred when an install follows: Composer dispatches this at the END
        // of `Installer::run`, after the autoloader is written, so a hook that
        // reads the generated autoloader finds one. Firing it here and then
        // installing put it before the tree it reacts to.
        if (!opts.post_update_script) return 0;
        const lay = try layout.resolve(allocator, env, root_dir, root);
        return scripts_mod.run(allocator, io, env, lay, .post_update_cmd, opts.scripts);
    }

    if (!opts.check) {
        prompt.section("Chosen");
        for (decisions) |d| {
            prompt.muted(try std.fmt.allocPrint(allocator, "    {s} {s}", .{ d.name, d.candidate.version }));
        }
        prompt.outro("resolution only — no lock written");
        return 0;
    }

    return compareToLock(allocator, io, env, root_dir, decisions);
}

// ── the policy gate ───────────────────────────────────────────────────────────

/// One line saying which lists are in force, so the operator can see the gate
/// rather than infer it from a version they did not expect.
fn policySummary(allocator: std.mem.Allocator, gate: policy.Gate) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var first = true;
    const lists = [_]struct { on: bool, label: []const u8 }{
        .{ .on = gate.config.advisories.list.blocksIn(gate.scope), .label = "advisories" },
        .{ .on = gate.config.abandoned.blocksIn(gate.scope) and gate.config.advisories.list.blocksIn(gate.scope), .label = "abandoned" },
        .{ .on = gate.config.malware.blocksIn(gate.scope), .label = "malware" },
        .{ .on = gate.config.cooldown.active(gate.scope), .label = "cooldown" },
    };
    for (lists) |l| {
        if (!l.on) continue;
        if (!first) try out.appendSlice(allocator, ", ");
        try out.appendSlice(allocator, l.label);
        first = false;
    }
    if (gate.config.cooldown.active(gate.scope)) {
        if (gate.config.cooldown.period) |period| {
            try out.print(allocator, " ({s})", .{try policy.humanDuration(allocator, period)});
        }
    }
    if (first) return "nothing blocks";
    try out.appendSlice(allocator, " block this run");
    return out.toOwnedSlice(allocator);
}

/// The names a partial update holds at the lock.
///
/// Composer exempts a locked package from the advisory and cooldown filters:
/// a run that may not move it cannot act on the finding either, and failing
/// the command instead would make `update one/package` impossible on a project
/// with one old advisory anywhere in its tree.
fn pinNames(allocator: std.mem.Allocator, pins: []const solver.Pin) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (pins) |p| try out.append(allocator, p.name);
    return out.toOwnedSlice(allocator);
}

/// Composer's policy sentence, per withheld version: what it is, what to
/// change, and the switch that turns the whole list off.
fn reportRemovals(allocator: std.mem.Allocator, project: *const ProjectPool, name: []const u8) !void {
    const removals = try project.removalsFor(allocator, name);
    if (removals.len == 0) return;
    prompt.blank();
    for (removals) |r| {
        prompt.muted(try std.fmt.allocPrint(
            allocator,
            "    {s} {s} matches, but was NOT loaded: it {s}.",
            .{ r.name, r.version, try r.describe(allocator) },
        ));
        const remedy = r.remedy();
        if (remedy.len > 0) prompt.muted(try std.fmt.allocPrint(allocator, "      {s}", .{remedy}));
        prompt.muted(try std.fmt.allocPrint(
            allocator,
            "      To turn the policy off entirely, set {s} to false.",
            .{try r.offSwitch(allocator)},
        ));
    }
}

/// The audit Composer runs after a successful `update`.
///
/// It REPORTS and does not change the exit code — recorded from composer
/// 2.11.2, which prints "Found 1 security vulnerability advisory" and still
/// exits 0. The data is the advisory list the gate already fetched, so this
/// costs no request: a finding here is a version the gate deliberately allowed
/// (because the project ignored it, or `--no-blocking` was passed), which is
/// precisely what is worth saying out loud.
fn reportAudit(
    allocator: std.mem.Allocator,
    project: *const ProjectPool,
    decisions: []const solver.Decision,
    format: policy.AuditFormat,
) !void {
    var hits: std.ArrayList(struct { name: []const u8, version: []const u8, finding: policy.Finding }) = .empty;
    for (decisions) |d| {
        const findings = project.advisories.get(d.name) orelse continue;
        for (findings) |f| {
            if (f.affected.len > 0) {
                const c = constraint.parse(allocator, f.affected) catch continue;
                if (!c.accepts(d.candidate.version)) continue;
            }
            try hits.append(allocator, .{ .name = d.name, .version = d.candidate.version, .finding = f });
        }
    }

    if (format == .json) {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(allocator, "{\"advisories\":{");
        var first_pkg = true;
        for (hits.items, 0..) |h, i| {
            const new_pkg = i == 0 or !std.mem.eql(u8, hits.items[i - 1].name, h.name);
            if (new_pkg) {
                if (!first_pkg) try out.appendSlice(allocator, "],");
                try out.print(allocator, "\"{s}\":[", .{h.name});
                first_pkg = false;
            } else {
                try out.append(allocator, ',');
            }
            try out.print(
                allocator,
                "{{\"advisoryId\":\"{s}\",\"packageName\":\"{s}\",\"affectedVersions\":\"{s}\",\"title\":\"{s}\",\"cve\":\"{s}\",\"link\":\"{s}\",\"severity\":\"{s}\"}}",
                .{ h.finding.id, h.name, h.finding.affected, h.finding.title, h.finding.cve, h.finding.link, h.finding.severity },
            );
        }
        if (!first_pkg) try out.append(allocator, ']');
        // The three sibling keys Composer always emits, and that `ppkg audit
        // --format=json` already emits. They are empty here because the
        // resolver reports advisories only; a consumer that reads
        // `.abandoned` must not have to care which command produced the
        // document. Without them `update --audit-format=json` disagreed with
        // Composer AND with this package's own audit command.
        try out.appendSlice(allocator, "},\"abandoned\":[],\"filter\":[],\"cooldown\":[]}");
        prompt.raw(out.items);
        return;
    }

    if (hits.items.len == 0) {
        if (format != .summary) prompt.ok("No security vulnerability advisories found.");
        return;
    }

    if (format == .summary) {
        prompt.warn(try std.fmt.allocPrint(
            allocator,
            "Found {d} security vulnerability advisory(ies) affecting the locked set. Run `ppkg audit` for the full list.",
            .{hits.items.len},
        ));
        return;
    }

    // `plain` and `table` both list every finding; the difference in Composer
    // is the box drawn around it, and this package's output goes through one
    // sink that draws no boxes.
    prompt.section("Security advisories");
    for (hits.items) |h| {
        prompt.item(
            try std.fmt.allocPrint(allocator, "{s} {s}", .{ h.name, h.version }),
            try std.fmt.allocPrint(allocator, "[{s}] {s}", .{
                if (h.finding.severity.len > 0) h.finding.severity else "unknown",
                h.finding.title,
            }),
        );
        if (h.finding.id.len > 0 or h.finding.cve.len > 0) {
            prompt.muted(try std.fmt.allocPrint(
                allocator,
                "      {s}  {s}  ·  affects {s}",
                .{ h.finding.id, h.finding.cve, h.finding.affected },
            ));
        }
    }
    prompt.blank();
}

// ── the composer repositories ─────────────────────────────────────────────────

/// Every version of `name` the repositories THIS PROJECT declares can serve —
/// declaration order, packagist last, the project's `only`/`exclude` filters
/// and each repository's own `available-packages` list honoured, and the same
/// fail-closed rule the resolver uses.
///
/// This exists because `require`, `outdated` and anything else that asks "what
/// versions are there" used to call `packagist.versionsOf(..., .{})` directly,
/// which asks packagist and nothing else. On a project whose packages come from
/// a private repository that is the resolver's own band-1 defect one command
/// over: `require acme/private-lib` either fails on a package the project can
/// see perfectly well, or finds a PUBLIC package of the same name and writes a
/// constraint derived from somebody else's release history.
///
/// `meta` carries the caller's own options (`dev`, ttl); the repository and
/// protocol of each remote are filled in per repository.
pub fn declaredVersionsOf(
    allocator: std.mem.Allocator,
    io: Io,
    root: manifest.Manifest,
    cache_dir: []const u8,
    name: []const u8,
    meta: packagist.Options,
) ![]const packagist.Candidate {
    // `ignore_unsupported` is true here: these callers are not about to write a
    // vendor tree, so a repository this tool cannot model should not stop them
    // from answering about the ones it can. A repository that cannot be READ is
    // a different matter and still returns null below.
    const found = try composerRemotes(allocator, io, root, cache_dir, true);
    const remotes = (found orelse return packagist.Error.RepositoryUnavailable).remotes;

    var acc: std.ArrayList(packagist.Candidate) = .empty;
    for (remotes) |*remote| {
        if (!remote.entry.serves(name)) continue;
        if (!remote.protocol.serves(name)) continue;

        var opts = meta;
        opts.repo = remote.protocol.repo;
        opts.protocol = &remote.protocol;

        const list = packagist.versionsOf(allocator, io, cache_dir, name, opts) catch |e| switch (e) {
            packagist.Error.MetadataUnavailable, packagist.Error.NotInRepository => continue,
            // Fail closed, for the same reason the resolver does: a repository
            // that answered badly must not be stepped over in favour of one
            // that happens to publish the same name.
            else => return e,
        };

        try acc.appendSlice(allocator, list);
        if (list.len > 0 and remote.entry.canonical) return acc.toOwnedSlice(allocator);
    }

    if (acc.items.len == 0) return packagist.Error.MetadataUnavailable;
    return acc.toOwnedSlice(allocator);
}

const Remotes = struct {
    remotes: []ProjectPool.Remote,
    /// How many the PROJECT declared — packagist is not one of them.
    declared: usize,
    /// The name the project used to switch packagist off, or empty.
    ///
    /// Only an actual `{"packagist.org": false}` sets this. A project that
    /// declares packagist as an ordinary `composer` repository also suppresses
    /// the implicit entry, but packagist is then IN the pool — and saying it
    /// was switched off would be the one thing this field exists to prevent.
    packagist_disabled_as: []const u8 = "",
};

/// Discover every declared `composer` repository, in declaration order, and
/// append the implicit packagist entry last.
///
/// Returns null when the run must stop: a repository that cannot be read is
/// not an incomplete answer, it is a WRONG one waiting to happen — the names
/// it owns would be looked for on packagist and found there under the same
/// name. Composer fails the command in the same situation.
fn composerRemotes(
    allocator: std.mem.Allocator,
    io: Io,
    root: manifest.Manifest,
    cache_dir: []const u8,
    ignore_unsupported: bool,
) !?Remotes {
    var out: std.ArrayList(ProjectPool.Remote) = .empty;
    var findings: std.ArrayList(compat.Finding) = .empty;
    var disabled_as: []const u8 = "";
    var implicit_suppressed = false;
    var declared: usize = 0;

    for (root.repositories) |entry| {
        if (entry.isDisabled()) {
            // `{"packagist": false}` is the Composer 1 spelling and still
            // disables `packagist.org` — `Config::disableRepoByName` maps it.
            if (std.ascii.eqlIgnoreCase(entry.disabled_name, "packagist.org") or
                std.ascii.eqlIgnoreCase(entry.disabled_name, "packagist"))
            {
                disabled_as = entry.disabled_name;
                implicit_suppressed = true;
            }
            continue;
        }
        if (entry.kind != .composer or entry.url.len == 0) continue;

        // Declaring packagist explicitly TAKES THE PLACE of the implicit
        // entry rather than adding a second copy of it — `Config::merge`
        // disables `packagist.org` by name whenever a `composer` repository
        // url matches `^https?://(?:[a-z0-9-.]+\.)?packagist.org(/|$)`.
        if (isPackagistUrl(entry.url)) implicit_suppressed = true;

        const protocol = packagist.discover(allocator, io, cache_dir, entry.url, root_ttl_seconds) catch |e| {
            prompt.blank();
            prompt.err(try std.fmt.allocPrint(
                allocator,
                "The composer repository '{s}' {s}, fetching its packages.json from {s}. It was never QUERIED — resolving without it would take the packagist package of the same name, so nothing was resolved.",
                .{ entry.label(), ProjectPool.reasonText(e), entry.url },
            ));
            return null;
        };

        for (try compat.repositoryProtocol(allocator, entry.label(), protocol)) |f| {
            try findings.append(allocator, f);
        }
        // What the repository asks its operator to be told. Printed verbatim;
        // the `versions` constraint on each bounds which composer versions
        // should show it, and this is not composer.
        for (protocol.messages) |m| {
            prompt.note(try std.fmt.allocPrint(allocator, "{s}: {s}", .{ entry.label(), m }));
        }

        declared += 1;
        try out.append(allocator, .{ .entry = entry, .protocol = protocol });
    }

    if (try reportFindings(allocator, .{ .findings = findings.items }, ignore_unsupported)) |_| return null;

    if (!implicit_suppressed) {
        try out.append(allocator, .{
            .entry = .{ .kind = .composer, .url = packagist.default_repo, .name = "packagist.org" },
            .protocol = .packagist,
            .implicit = true,
        });
    }

    return .{
        .remotes = try out.toOwnedSlice(allocator),
        .declared = declared,
        .packagist_disabled_as = disabled_as,
    };
}

/// How long a repository's `packages.json` is trusted, in seconds.
///
/// Longer than package metadata: a repository changes its LAYOUT once in its
/// life, while its package list changes every release. Half a day keeps a
/// day's work to one request per repository.
const root_ttl_seconds: i64 = 12 * 3600;

/// `^https?://(?:[a-z0-9-.]+\.)?packagist.org(/|$)` — Composer's own test for
/// "this declaration IS packagist".
fn isPackagistUrl(url: []const u8) bool {
    const rest = if (std.mem.startsWith(u8, url, "https://"))
        url["https://".len..]
    else if (std.mem.startsWith(u8, url, "http://"))
        url["http://".len..]
    else
        return false;

    const host_end = std.mem.indexOfAny(u8, rest, "/?") orelse rest.len;
    const host = rest[0..host_end];
    return std.ascii.eqlIgnoreCase(host, "packagist.org") or
        std.ascii.endsWithIgnoreCase(host, ".packagist.org");
}

fn appendRoot(allocator: std.mem.Allocator, dep: manifest.Dep, out: *std.ArrayList(solver.Requirement)) !void {
    if (dep.isPlatform()) return;
    try out.append(allocator, .{
        .name = dep.name,
        .text = dep.constraint,
        .parsed = try constraint.parse(allocator, dep.constraint),
        .origin = "__root__",
    });
}

/// The pool floor for this project.
///
/// Load-bearing, and easy to overlook: the kernel declares
/// `"minimum-stability": "dev"`, and with the default `stable` floor every one
/// of its path packages — all on `dev-master` — is filtered out of the pool
/// before any constraint is consulted, so the graph looks unsatisfiable.
fn stabilityOf(root: manifest.Manifest) constraint.Stability {
    return constraint.stabilityFromName(root.minimum_stability);
}

/// Diff the resolution against the lock Composer produced.
fn compareToLock(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    decisions: []const solver.Decision,
) !u8 {
    const lock = lockfile.read(allocator, io, env, root_dir) catch {
        prompt.warn(try std.fmt.allocPrint(
            allocator,
            "No {s} to compare against.",
            .{try rootfile.lockName(allocator, env)},
        ));
        return 1;
    };

    var same: usize = 0;
    var differing: usize = 0;
    var missing: usize = 0;

    prompt.section(try std.fmt.allocPrint(
        allocator,
        "Against {s}",
        .{try rootfile.lockName(allocator, env)},
    ));

    for (decisions) |d| {
        var found: ?lockfile.Package = null;
        for (lock.packages) |p| {
            if (std.mem.eql(u8, p.name, d.name)) found = p;
        }
        const locked = found orelse {
            prompt.muted(try std.fmt.allocPrint(allocator, "    + {s} {s}  (not in the lock)", .{ d.name, d.candidate.version }));
            missing += 1;
            continue;
        };
        if (std.mem.eql(u8, locked.version, d.candidate.version)) {
            same += 1;
            continue;
        }
        differing += 1;
        prompt.muted(try std.fmt.allocPrint(
            allocator,
            "    ~ {s}  lock {s}  →  resolved {s}",
            .{ d.name, locked.version, d.candidate.version },
        ));
    }

    var absent: usize = 0;
    for (lock.packages) |p| {
        var seen = false;
        for (decisions) |d| {
            if (std.mem.eql(u8, d.name, p.name)) seen = true;
        }
        if (!seen) absent += 1;
    }

    prompt.blank();
    prompt.item("identical", try std.fmt.allocPrint(allocator, "{d}", .{same}));
    if (differing > 0) prompt.item("different version", try std.fmt.allocPrint(allocator, "{d}", .{differing}));
    if (missing > 0) prompt.item("not in the lock", try std.fmt.allocPrint(allocator, "{d}", .{missing}));
    if (absent > 0) prompt.item("in the lock only", try std.fmt.allocPrint(allocator, "{d}", .{absent}));

    prompt.blank();
    if (differing == 0 and missing == 0 and absent == 0) {
        prompt.ok("The resolution matches the lock exactly.");
        return 0;
    }
    // A newer release published since the lock was written is a legitimate
    // difference, not a defect — which is why this reports rather than fails.
    prompt.note("Differences are expected where a newer release exists than the lock pinned.");
    return 0;
}

// ── writing the lock ──────────────────────────────────────────────────────────

/// Turn a resolution into the root project's lock.
fn writeLock(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    root: manifest.Manifest,
    root_aliases: []const manifest.RootAlias,
    decisions: []const solver.Decision,
    locals: []const ProjectPool.Local,
    opts: Options,
    /// The merged `config`, for `lock`.
    cfg: settings.Settings,
) !u8 {
    const mname = rootfile.manifestName(env);
    const lname = try rootfile.lockName(allocator, env);

    // The hash is taken over the manifest ON DISK, not over the parsed one: it
    // is a fingerprint of the file's bytes-as-decoded, and any field this
    // package does not model still participates in it.
    const json_path = try rootfile.manifestPath(allocator, env, root_dir);
    const json_source = Dir.cwd().readFileAlloc(io, json_path, allocator, .limited(8 * 1024 * 1024)) catch {
        prompt.err(try std.fmt.allocPrint(allocator, "{s} could not be read.", .{mname}));
        return 1;
    };
    const hash = contenthash.of(allocator, json_source) catch {
        prompt.err(try std.fmt.allocPrint(allocator, "{s} could not be parsed.", .{mname}));
        return 1;
    };

    // A package is a DEV package when nothing reachable from `require` needs
    // it. Composer resolves both sets together and partitions afterwards for
    // the same reason: a package can be a direct dev requirement and also a
    // transitive runtime one, and it belongs in `packages` when it is.
    const runtime = try reachableFrom(allocator, root.require, decisions);

    var prod: std.ArrayList(lockwrite.Package) = .empty;
    var dev: std.ArrayList(lockwrite.Package) = .empty;
    for (decisions) |d| {
        const entry: lockwrite.Package = .{
            .name = d.name,
            .version = d.candidate.version,
            .raw = d.candidate.raw,
            // `notification-url` belongs to the REPOSITORY, not to the
            // package, so it is applied here rather than read from the
            // metadata — and only for a package a composer repository actually
            // served. A git remote, an inline definition and a path checkout
            // each get none, which is what Composer writes and what this used
            // to get wrong for every vcs package in a lock.
            //
            // Which repository matters: the url comes from that repository's
            // `notify-batch`, so a private Satis that declares none leaves the
            // field out. Stamping packagist's url there would claim packagist
            // served a package it has never seen.
            .notification_url = if (isLocalName(locals, d.name) or d.candidate.origin != .packagist)
                null
            else if (d.candidate.notify_url) |declared|
                (if (declared.len > 0) declared else null)
            else
                packagist.notification_url,
        };
        if (util.contains(runtime, d.name)) {
            try prod.append(allocator, entry);
        } else {
            try dev.append(allocator, entry);
        }
    }

    const data: lockwrite.Data = .{
        .content_hash = hash,
        .packages = prod.items,
        // `--no-dev` records null here; a resolution that considered dev
        // requirements records a list, empty or not.
        .packages_dev = if (opts.dev) dev.items else null,
        .minimum_stability = root.minimum_stability,
        .stability_flags = try stabilityFlags(allocator, root),
        .prefer_stable = root.prefer_stable,
        .platform = try platformMap(allocator, root.require),
        .platform_dev = try platformMap(allocator, root.require_dev),
        .platform_overrides = if (root.config_platform.len > 0)
            try depMap(allocator, root.config_platform)
        else
            null,
        .aliases = try lockAliases(allocator, root_aliases, decisions),
    };

    const rendered = try lockwrite.render(allocator, data);

    const lock_path = try rootfile.lockPath(allocator, env, root_dir);
    const existing = Dir.cwd().readFileAlloc(io, lock_path, allocator, .limited(64 * 1024 * 1024)) catch "";

    if (opts.changed_out) |out| {
        try collectChanged(allocator, io, env, root_dir, prod.items, if (opts.dev) dev.items else null, out);
    }
    const unchanged = existing.len > 0 and std.mem.eql(u8, existing, rendered);

    // Composer's note on a `--minimal-changes` run that changed nothing
    // (Installer.php:593): the flag restricts what an update may MOVE, so with
    // no package arguments and a lock already in step with the manifest there
    // is nothing for it to restrict, and the operator probably meant to name a
    // package.
    //
    // The test is Composer's own — no lock operations AND the locker is fresh
    // — and NOT byte-identity of the rendered file. A lock written by Composer
    // differs from this package's rendering in whitespace and key order while
    // holding exactly the same versions, and judging by bytes would withhold
    // the note on every such project, which is most of them.
    if ((opts.minimal_changes or cfg.flag("update-with-minimal-changes", false)) and
        opts.only.len == 0 and
        sameVersions(allocator, io, env, root_dir, hash, prod.items, if (opts.dev) dev.items else null))
    {
        prompt.warn("The --minimal-changes option should be used with package arguments or after modifying composer.json requirements, otherwise it will likely not yield any dependency changes.");
    }

    prompt.item("packages", try std.fmt.allocPrint(allocator, "{d}", .{prod.items.len}));
    if (opts.dev) {
        prompt.item("packages-dev", try std.fmt.allocPrint(allocator, "{d}", .{dev.items.len}));
    }
    prompt.item("content-hash", hash);

    if (opts.dry_run) {
        prompt.blank();
        if (unchanged) {
            prompt.ok(try std.fmt.allocPrint(allocator, "{s} is already exactly this.", .{lname}));
        } else if (existing.len == 0) {
            prompt.note(try std.fmt.allocPrint(
                allocator,
                "Would create {s} ({d} bytes).",
                .{ lname, rendered.len },
            ));
        } else {
            prompt.note(try std.fmt.allocPrint(
                allocator,
                "Would rewrite {s} ({d} → {d} bytes).",
                .{ lname, existing.len, rendered.len },
            ));
        }
        prompt.outro("dry run — nothing was written");
        return 0;
    }

    // `config.lock: false` — a library that deliberately ships no lock. Writing
    // one anyway adds a file to their repository, and the next `git status` is
    // where they would find out.
    if (!cfg.writesLock()) {
        prompt.note(try std.fmt.allocPrint(
            allocator,
            "config.lock is false — {s} was resolved but not written.",
            .{lname},
        ));
        prompt.outro("resolved");
        return 0;
    }

    util.writeFileAtomic(io, lock_path, rendered) catch {
        prompt.err(try std.fmt.allocPrint(allocator, "{s} could not be written.", .{lname}));
        return 1;
    };

    prompt.blank();
    prompt.ok(try std.fmt.allocPrint(allocator, "{s} written.", .{lname}));
    prompt.note("Run `ppkg install` to bring vendor/ in line with it.");
    prompt.outro(try std.fmt.allocPrint(allocator, "{d} bytes", .{rendered.len}));
    return 0;
}

/// The packages this resolution ADDS to the lock or MOVES in it, by name.
///
/// Composer's `InstallOperation` and `UpdateOperation` names from the lock
/// transaction. A package only in the OLD lock is a removal and is not
/// collected: `bump` would have nothing to raise for it.
fn collectChanged(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    prod: []const lockwrite.Package,
    dev: ?[]const lockwrite.Package,
    out: *std.ArrayList(Changed),
) !void {
    const before = lockfile.read(allocator, io, env, root_dir) catch null;

    for ([_][]const lockwrite.Package{ prod, dev orelse &.{} }) |list| {
        for (list) |e| {
            var same = false;
            if (before) |lock| {
                for (lock.packages) |held| {
                    if (!std.ascii.eqlIgnoreCase(held.name, e.name)) continue;
                    same = std.mem.eql(u8, held.version, e.version);
                    break;
                }
            }
            if (!same) try out.append(allocator, .{ .name = e.name, .version = e.version });
        }
    }
}

/// Would writing this resolution leave the lock holding exactly what it holds
/// now, with its content-hash already in step with the manifest?
///
/// Composer's `!$lockTransaction->getOperations() && $locker->isFresh()`. Both
/// halves matter: a stale hash means the manifest moved even when no version
/// did, and that IS a change the flag could be responsible for.
fn sameVersions(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    hash: []const u8,
    prod: []const lockwrite.Package,
    dev: ?[]const lockwrite.Package,
) bool {
    const lock = lockfile.read(allocator, io, env, root_dir) catch return false;
    if (!std.mem.eql(u8, lock.content_hash, hash)) return false;

    var count: usize = prod.len;
    if (dev) |d| count += d.len;
    if (lock.packages.len != count) return false;

    for (lock.packages) |held| {
        var found = false;
        for (prod) |e| {
            if (std.ascii.eqlIgnoreCase(e.name, held.name)) {
                found = std.mem.eql(u8, e.version, held.version);
                break;
            }
        }
        if (!found) if (dev) |d| for (d) |e| {
            if (std.ascii.eqlIgnoreCase(e.name, held.name)) {
                found = std.mem.eql(u8, e.version, held.version);
                break;
            }
        };
        if (!found) return false;
    }
    return true;
}

/// Every package reachable from a set of root requirements, over the SOLVED
/// set — so the walk follows the versions actually chosen, not the whole pool.
fn reachableFrom(
    allocator: std.mem.Allocator,
    roots: []const manifest.Dep,
    decisions: []const solver.Decision,
) ![]const []const u8 {
    var seen: std.ArrayList([]const u8) = .empty;
    var queue: std.ArrayList([]const u8) = .empty;

    for (roots) |dep| {
        if (dep.isPlatform()) continue;
        try queue.append(allocator, dep.name);
    }

    while (queue.pop()) |name| {
        if (util.contains(seen.items, name)) continue;
        try seen.append(allocator, name);

        for (decisions) |d| {
            if (!std.mem.eql(u8, d.name, name)) continue;
            for (try d.candidate.requires(allocator)) |req| {
                if (solver.isPlatform(req.name)) continue;
                if (util.contains(seen.items, req.name)) continue;
                try queue.append(allocator, req.name);
            }
        }
    }

    return seen.toOwnedSlice(allocator);
}

/// The `platform` / `platform-dev` maps: the root's platform requirements,
/// ksorted, exactly as declared.
fn platformMap(allocator: std.mem.Allocator, deps: []const manifest.Dep) !std.json.Value {
    var only: std.ArrayList(manifest.Dep) = .empty;
    for (deps) |d| {
        if (d.isPlatform()) try only.append(allocator, d);
    }
    return depMap(allocator, only.items);
}

/// `platform`, `platform-dev` and `platform-overrides` keep the order they were
/// DECLARED in.
///
/// Not sorted, and the asymmetry is deliberate on Composer's part rather than an
/// oversight: `fixupJsonDataType` ksorts `stability-flags` and pointedly leaves
/// these alone, so they read back in the order the author wrote them in
/// composer.json. Sorting here is a diff on every project whose requirements
/// are not already alphabetical.
fn depMap(allocator: std.mem.Allocator, deps: []const manifest.Dep) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    for (deps) |d| try obj.put(allocator, d.name, .{ .string = d.constraint });
    return .{ .object = obj };
}

fn isLocalName(locals: []const ProjectPool.Local, name: []const u8) bool {
    for (locals) |l| {
        if (std.mem.eql(u8, l.name, name)) return true;
    }
    return false;
}

/// `composer.lock` `aliases`, as `LockTransaction::getAliases` selects them.
///
/// Composer keeps a root alias when some package of that name is in the
/// result as an AliasPackage, which happens when a decided version equals the
/// alias's source. Then EVERY root alias for that name is kept, in the order
/// `usort` leaves them by package name. `setLockData` writes a default-branch
/// source as `9999999-dev`.
fn lockAliases(
    allocator: std.mem.Allocator,
    root_aliases: []const manifest.RootAlias,
    decisions: []const solver.Decision,
) ![]const std.json.Value {
    var keep: std.ArrayList(manifest.RootAlias) = .empty;
    for (root_aliases) |ra| {
        var in_result = false;
        for (decisions) |d| {
            if (!std.ascii.eqlIgnoreCase(d.name, ra.package)) continue;
            if (std.mem.eql(u8, d.candidate.version_normalized, ra.version)) in_result = true;
        }
        if (!in_result) continue;
        try keep.append(allocator, ra);
    }
    // Every alias of a kept package is written, not only the one that matched.
    var out: std.ArrayList(std.json.Value) = .empty;
    for (root_aliases) |ra| {
        var named = false;
        for (keep.items) |k| {
            if (std.mem.eql(u8, k.package, ra.package)) named = true;
        }
        if (!named) continue;
        var obj: std.json.ObjectMap = .empty;
        const branch_default = std.mem.eql(u8, ra.version, "dev-master") or
            std.mem.eql(u8, ra.version, "dev-trunk") or
            std.mem.eql(u8, ra.version, "dev-default");
        try obj.put(allocator, "package", .{ .string = ra.package });
        try obj.put(allocator, "version", .{ .string = if (branch_default) "9999999-dev" else ra.version });
        try obj.put(allocator, "alias", .{ .string = ra.alias });
        try obj.put(allocator, "alias_normalized", .{ .string = ra.alias_normalized });
        try out.append(allocator, .{ .object = obj });
    }
    std.mem.sort(std.json.Value, out.items, {}, aliasNameLess);
    return out.toOwnedSlice(allocator);
}

fn aliasNameLess(_: void, a: std.json.Value, b: std.json.Value) bool {
    return std.mem.order(u8, a.object.get("package").?.string, b.object.get("package").?.string) == .lt;
}

/// `stability-flags` as the solver consumes them, one entry per package name,
/// keyed lowercase as `RootPackageLoader` keys them.
fn stabilityFlagList(allocator: std.mem.Allocator, root: manifest.Manifest) ![]const solver.StabilityFlag {
    var out: std.ArrayList(solver.StabilityFlag) = .empty;
    for ([_][]const manifest.Dep{ root.require, root.require_dev }) |list| {
        for (list) |dep| {
            if (dep.isPlatform()) continue;
            const flag = flagFor(dep.constraint) orelse continue;
            const name = try std.ascii.allocLowerString(allocator, dep.name);
            // A package named twice keeps the LOWEST number.
            var found = false;
            for (out.items) |*f| {
                if (!std.mem.eql(u8, f.name, name)) continue;
                found = true;
                if (flag < f.number) f.number = flag;
            }
            if (!found) try out.append(allocator, .{ .name = name, .number = flag });
        }
    }
    return out.toOwnedSlice(allocator);
}

/// `stability-flags` — per-package floors declared inside a constraint.
///
/// Transcribed from `RootPackageLoader::extractStabilityFlags`. Two rules, and
/// the first wins outright when it matches:
///
///   1. An explicit `@stability` suffix anywhere in the constraint.
///   2. Otherwise, a bare single-token constraint whose own stability is not
///      stable — which is how `dev-main` or `1.0.0-beta1` raises the floor for
///      that one package without touching `minimum-stability`.
///
/// A wrong value here is not cosmetic: Composer compares the whole lock array
/// and rewrites the file when it differs, so an incorrect flag means every
/// `composer install` reports the lock as out of date.
fn stabilityFlags(allocator: std.mem.Allocator, root: manifest.Manifest) !std.json.Value {
    const list = try stabilityFlagList(allocator, root);
    const order = try allocator.alloc([]const u8, list.len);
    for (list, order) |f, *o| o.* = f.name;
    std.mem.sort([]const u8, order, {}, lessBytes);

    var obj: std.json.ObjectMap = .empty;
    for (order) |name| {
        for (list) |f| {
            if (!std.mem.eql(u8, f.name, name)) continue;
            try obj.put(allocator, name, .{ .integer = f.number });
            break;
        }
    }
    return .{ .object = obj };
}

fn lessBytes(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// `BasePackage::STABILITIES` — the numbers the lock records.
fn stabilityNumber(s: constraint.Stability) i64 {
    return switch (s) {
        .stable, .patch => 0,
        .rc => 5,
        .beta => 10,
        .alpha => 15,
        .dev => 20,
    };
}

fn flagFor(text: []const u8) ?i64 {
    var best: ?i64 = null;

    var alternatives = std.mem.splitSequence(u8, text, "||");
    while (alternatives.next()) |alt| {
        var parts = std.mem.tokenizeAny(u8, alt, ", \t");
        // `<source> as <alias>`: rule 2 reads the source only, as Composer's
        // `preg_replace('{^([^,\s@]+) as .+$}')` does. Rule 1 still sees the
        // whole constraint.
        var in_alias = false;
        while (parts.next()) |raw| {
            const part = std.mem.trim(u8, raw, " \t");
            if (part.len == 0) continue;
            if (std.mem.eql(u8, part, "as")) {
                in_alias = true;
                continue;
            }
            const alias_token = in_alias;
            in_alias = false;

            // Rule 1: an explicit `@stability` suffix.
            if (std.mem.lastIndexOfScalar(u8, part, '@')) |at| {
                const name = part[at + 1 ..];
                if (name.len > 0) {
                    const s = constraint.stabilityFromName(name);
                    // stabilityFromName falls back to stable for anything it
                    // does not recognise, so an unknown suffix records nothing
                    // rather than silently pinning the package to stable.
                    if (!std.ascii.eqlIgnoreCase(name, "stable") and stabilityNumber(s) != 0) {
                        const n = stabilityNumber(s);
                        if (best == null or n < best.?) best = n;
                    }
                }
                continue;
            }

            // Rule 2: a bare token whose own stability is not stable.
            if (alias_token) continue;
            if (std.mem.indexOfAny(u8, part, "<>=!~^*") != null) continue;
            const v = constraint.parseVersion(part) orelse continue;
            const n = stabilityNumber(v.stability);
            if (n == 0) continue;
            if (best == null or n < best.?) best = n;
        }
    }

    return best;
}

/// Print the compatibility audit, and stop when it blocks.
///
/// Returns an exit code when the run must not continue, `null` to proceed.
pub fn reportCompat(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    root: manifest.Manifest,
    ignore_unsupported: bool,
) !?u8 {
    // `auditCheckout`, not `audit`: the findings that need the checkout and the
    // auth files — the root-version guess, a `forgejo-token` shape, an unwired
    // script event, a cache key — are exactly the ones a project most needs to
    // hear BEFORE a lock is written. `audit` alone parses them and reaches no
    // caller, which is the "parsed is not honoured" failure the rules name.
    return reportFindings(allocator, try compat.auditCheckout(allocator, io, env, root_dir, root), ignore_unsupported);
}

/// Print a report and stop when it blocks. The same gate is used twice: once
/// for what the manifest declares, and once for what a repository's own
/// `packages.json` turns out to declare — which is not knowable until it has
/// been fetched, and must still be heard before a lock is written.
fn reportFindings(
    allocator: std.mem.Allocator,
    report: compat.Report,
    ignore_unsupported: bool,
) !?u8 {
    if (report.findings.len == 0) return null;

    prompt.blank();
    for (report.findings) |f| {
        const line = try std.fmt.allocPrint(allocator, "{s} — {s}", .{ f.subject, f.detail });
        switch (f.severity) {
            .blocking => if (ignore_unsupported) prompt.warn(line) else prompt.err(line),
            .warning => prompt.warn(line),
        }
    }

    if (report.blocking() > 0 and !ignore_unsupported) {
        prompt.blank();
        prompt.note("Composer handles this project and this does not. Use `--ignore-unsupported` to proceed anyway, having read the above.");
        prompt.outro("refused — this project needs composer");
        return 1;
    }

    prompt.blank();
    return null;
}

// ── warming the whole closure, in waves ───────────────────────────────────────

const Warmed = struct {
    fetched: usize,
    waves: usize,
    /// Every package name the closure walk touched.
    ///
    /// The policy gate needs them: one advisory request per repository for the
    /// whole graph, instead of one per package as the solver stumbles into them.
    names: []const []const u8 = &.{},
};

/// Fetch metadata for the transitive closure of `seeds`, a level at a time.
///
/// Each wave fetches every newly discovered name concurrently, then reads what
/// those packages require to find the next wave. It stops when a wave discovers
/// nothing new.
///
/// This deliberately over-fetches: it reads the requirements of EVERY version
/// of a package, not only the one the solver will pick, because which version
/// that is has not been decided yet. Fetching a package the resolution turns
/// out not to need costs one cached file; not having fetched the one it does
/// need costs a serial round trip in the middle of the search.
fn warmGraph(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    project: *ProjectPool,
    seeds: []const []const u8,
) !Warmed {
    var seen: std.ArrayList([]const u8) = .empty;
    var pending: std.ArrayList([]const u8) = .empty;
    for (seeds) |n| {
        if (solver.isPlatform(n) or util.contains(pending.items, n)) continue;
        try pending.append(allocator, n);
    }

    var fetched: usize = 0;
    var waves: usize = 0;
    const workers = fetch.workerCount(env);

    // A ceiling on the rounds, not on the work. A graph deep enough to exceed
    // it still resolves — the solver simply fetches the remainder itself, the
    // way it did before this existed.
    const max_waves = 12;

    while (pending.items.len > 0 and waves < max_waves) : (waves += 1) {
        // Per repository, and only for the names it may actually hold.
        //
        // A repository that published an `available-packages` list is asked
        // about exactly its own names, which is the private-repository case
        // and costs no 404s. A repository that published no list is NOT
        // warmed: warming it would mean one speculative request per package in
        // the graph against a server that has three of them. Those lookups
        // happen during the search instead, where they are memoised.
        for (project.remotes) |*remote| {
            var mine: std.ArrayList([]const u8) = .empty;
            for (pending.items) |name| {
                if (!remote.entry.serves(name)) continue;
                if (!remote.protocol.serves(name)) continue;
                if (!remote.implicit and !remote.protocol.has_available_list) continue;
                try mine.append(allocator, name);
            }
            if (mine.items.len == 0) continue;
            fetched += packagist.warm(
                allocator,
                io,
                project.cache_dir,
                mine.items,
                project.metaFor(remote),
                workers,
            );
        }

        var next: std.ArrayList([]const u8) = .empty;
        for (pending.items) |name| {
            try seen.append(allocator, name);

            // From the pool, so a name published by a vcs repository is read
            // from there and never looked for on packagist.
            const list = project.pool().candidates(allocator, name) catch continue;
            for (list) |c| {
                for (c.requires(allocator) catch continue) |dep| {
                    if (solver.isPlatform(dep.name)) continue;
                    if (util.contains(seen.items, dep.name)) continue;
                    if (util.contains(next.items, dep.name)) continue;
                    try next.append(allocator, dep.name);
                }
            }
        }

        pending = next;
    }

    return .{ .fetched = fetched, .waves = waves, .names = seen.items };
}

// ── the interactive selector ──────────────────────────────────────────────────

/// What `--interactive` came back with.
pub const Interactive = union(enum) {
    /// The package names the operator chose.
    selected: []const []const u8,
    /// Composer throws here, so the caller prints this and exits 1.
    refused: []const u8,
};

/// `UpdateCommand::getPackagesInteractively` — ask which of the packages that
/// CAN move should move, and answer with the allow-list for a partial update.
///
/// Composer's own prompt is a Symfony autocompleter: it prints the question and
/// nothing else, and the operator tab-completes a package name against a hidden
/// list. There is no autocompleter here, so the list is PRINTED and the answer
/// may also be given by number. Declared divergence — the alternative is a
/// prompt with no way to discover what it accepts.
pub fn interactiveSelection(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    filter: []const []const u8,
    php_bin: []const u8,
) !Interactive {
    if (!prompt.isInteractive()) {
        return .{ .refused = "--interactive cannot be used in non-interactive terminals." };
    }

    const root = (try manifest.readRoot(allocator, io, env, root_dir)) orelse manifest.Manifest{};
    const cache_dir = try fetch.cacheRoot(allocator, env, root_dir);
    const floor = constraint.stabilityFromName(root.minimum_stability);
    const flags = try stabilityFlagList(allocator, root);
    const plat: platform_mod.Platform = if (php_bin.len == 0)
        platform_mod.Platform.empty
    else
        platform_mod.detect(allocator, io, env, php_bin, root.config_platform) catch
            platform_mod.Platform.empty;

    // The lock when there is one, the installed tree when there is not — the
    // same two sources Composer reads, in the same order.
    const Row = struct { name: []const u8, current: []const u8, latest: []const u8 };
    var rows: std.ArrayList(Row) = .empty;
    var unchecked: usize = 0;

    var held: std.ArrayList(solver.Pin) = .empty;
    if (lockfile.read(allocator, io, env, root_dir)) |lock| {
        for (try lock.selected(allocator, true)) |p| {
            try held.append(allocator, .{ .name = p.name, .version = p.version });
        }
    } else |_| {
        const lay = try layout.resolve(allocator, env, root_dir, root);
        const installed = manifest.readInstalled(allocator, io, lay.vendor) catch &.{};
        for (installed) |m| try held.append(allocator, .{ .name = m.name, .version = m.version });
    }

    prompt.note("Loading packages that can be updated...");

    for (held.items) |p| {
        if (filter.len > 0) {
            var matched = false;
            for (filter) |pattern| {
                if (nameMatches(pattern, p.name)) matched = true;
            }
            if (!matched) continue;
        }

        const current = constraint.parseVersion(p.version) orelse {
            unchecked += 1;
            continue;
        };
        const candidates = declaredVersionsOf(allocator, io, root, cache_dir, p.name, .{}) catch {
            // A package no `composer`-type repository serves: an inline
            // `package` entry, a path, an artifact, a vcs. `outdated` counts
            // these as "not on packagist" and so does this — saying "no newer
            // release" about a package nothing was asked about would be a
            // claim, and the wrong one.
            unchecked += 1;
            continue;
        };

        // The root's own constraint still applies: `--interactive` chooses what
        // to move, never what to move it to.
        const want: ?constraint.Constraint = blk: {
            const text = rootConstraintOf(root, p.name) orelse break :blk null;
            break :blk constraint.parse(allocator, text) catch null;
        };
        const allowed = stabilityCeiling(flags, p.name) orelse floor;

        var best: ?constraint.Version = null;
        var best_pretty: []const u8 = "";
        for (candidates) |c| {
            const v = constraint.parseVersion(c.version) orelse continue;
            if (v.isBranch()) continue;
            if (@backingInt(v.stability) < @backingInt(allowed)) continue;
            if (want) |w| if (!w.matches(v)) continue;
            // Composer hands its `$platformReqFilter` to `findBestCandidate`,
            // so a release that cannot run here is not offered as the one to
            // move to.
            if (!runsHere(allocator, c, plat)) continue;
            if (best == null or v.order(best.?) == .gt) {
                best = v;
                best_pretty = c.version;
            }
        }

        const top = best orelse continue;
        if (top.order(current) != .gt) continue;
        try rows.append(allocator, .{ .name = p.name, .current = p.version, .latest = best_pretty });
    }

    if (unchecked > 0) {
        prompt.warn(try std.fmt.allocPrint(
            allocator,
            "{d} package{s} could not be checked for a newer release — no composer-type repository here serves {s}. Composer would offer {s} here.",
            .{
                unchecked,
                if (unchecked == 1) @as([]const u8, "") else "s",
                if (unchecked == 1) @as([]const u8, "it") else "them",
                if (unchecked == 1) @as([]const u8, "it") else "them",
            },
        ));
    }

    if (rows.items.len == 0) {
        return .{ .refused = "Could not find any package with new versions available" };
    }

    // Composer's own line, from the autocompleter it prints above the prompt:
    //   `  [acme/dep] 1.0.0 => 1.3.0`
    for (rows.items) |row| {
        prompt.plain(try std.fmt.allocPrint(
            allocator,
            "  [{s}] {s} => {s}",
            .{ row.name, row.current, row.latest },
        ));
    }

    var buf: [4096]u8 = undefined;
    const answer = prompt.ask("Select packages: (Select more than one value separated by comma) ", &buf) orelse
        return .{ .refused = "Installation aborted." };

    var chosen: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, answer, ',');
    while (it.next()) |raw| {
        const token = std.mem.trim(u8, raw, " \t");
        if (token.len == 0) continue;

        if (std.fmt.parseInt(usize, token, 10) catch null) |n| {
            if (n >= 1 and n <= rows.items.len) {
                try chosen.append(allocator, rows.items[n - 1].name);
                continue;
            }
        }

        var found = false;
        for (rows.items) |row| {
            if (!std.ascii.eqlIgnoreCase(row.name, token)) continue;
            try chosen.append(allocator, row.name);
            found = true;
            break;
        }
        if (!found) {
            return .{ .refused = try std.fmt.allocPrint(
                allocator,
                "No package named \"{s}\" is installed.",
                .{token},
            ) };
        }
    }
    if (chosen.items.len == 0) return .{ .refused = "Installation aborted." };

    prompt.blank();
    prompt.section("Selected packages");
    for (chosen.items) |name| prompt.item(name, "");

    const one = chosen.items.len == 1;
    const question = try std.fmt.allocPrint(
        allocator,
        "Would you like to continue and update the above package{s} [yes]? ",
        .{if (one) "" else "s"},
    );
    if (!prompt.confirm(question, true)) return .{ .refused = "Installation aborted." };

    const slice: []const []const u8 = try chosen.toOwnedSlice(allocator);
    return .{ .selected = slice };
}

/// Does every PLATFORM requirement this candidate declares hold on this
/// machine? `Installer`'s platform filter, for one candidate.
///
/// Unmodelled and ignored requirements pass: the question is whether anything
/// is known to be wrong, not whether everything could be checked.
fn runsHere(allocator: std.mem.Allocator, c: packagist.Candidate, plat: platform_mod.Platform) bool {
    const req = c.field("require") orelse return true;
    if (req != .object) return true;
    var it = req.object.iterator();
    while (it.next()) |e| {
        if (!manifest.isPlatformName(e.key_ptr.*)) continue;
        if (e.value_ptr.* != .string) continue;
        const dep = manifest.Dep{ .name = e.key_ptr.*, .constraint = e.value_ptr.*.string };
        switch (plat.check(allocator, dep)) {
            .satisfied, .ignored, .unmodelled => {},
            else => return false,
        }
    }
    return true;
}

/// The root's own constraint on `name`, from either requirement section.
fn rootConstraintOf(root: manifest.Manifest, name: []const u8) ?[]const u8 {
    for ([_][]const manifest.Dep{ root.require, root.require_dev }) |list| {
        for (list) |dep| {
            if (std.ascii.eqlIgnoreCase(dep.name, name)) return dep.constraint;
        }
    }
    return null;
}

/// The stability a `stability-flags` entry admits for `name`, when there is one.
fn stabilityCeiling(flags: []const solver.StabilityFlag, name: []const u8) ?constraint.Stability {
    for (flags) |f| {
        if (!std.ascii.eqlIgnoreCase(f.name, name)) continue;
        return switch (f.number) {
            0 => .stable,
            5 => .rc,
            10 => .beta,
            15 => .alpha,
            else => .dev,
        };
    }
    return null;
}

// ── tests ─────────────────────────────────────────────────────────────────────

const testing = std.testing;

/// A pool with no path, package, artifact or vcs entries and a cache seeded by
/// hand, so every lookup is answered from disk and nothing touches a network.
const PoolFixture = struct {
    arena: std.heap.ArenaAllocator,
    threaded: std.Io.Threaded,
    tmp: std.testing.TmpDir,
    cache: []const u8,
    pool: ProjectPool,

    fn init(backing: std.mem.Allocator) !*PoolFixture {
        const self = try backing.create(PoolFixture);
        self.* = .{
            .arena = std.heap.ArenaAllocator.init(backing),
            .threaded = .init(backing, .{}),
            .tmp = std.testing.tmpDir(.{}),
            .cache = "",
            .pool = undefined,
        };
        const a = self.arena.allocator();
        // `tmpDir` roots itself under the local cache; the sub-path is the only
        // handle on it the Io.Dir API exposes.
        self.cache = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &self.tmp.sub_path });
        self.pool = .{
            .io = self.threaded.io(),
            .allocator = a,
            .root_dir = self.cache,
            .cache_dir = self.cache,
            .locals = &.{},
            .meta = .{},
        };
        return self;
    }

    fn deinit(self: *PoolFixture, backing: std.mem.Allocator) void {
        self.tmp.cleanup();
        self.threaded.deinit();
        self.arena.deinit();
        backing.destroy(self);
    }

    fn allocator(self: *PoolFixture) std.mem.Allocator {
        return self.arena.allocator();
    }

    /// Write a p2 metadata document where `repo`'s cache key points, so a
    /// lookup against that repository reads it instead of fetching.
    fn seed(self: *PoolFixture, repo: []const u8, name: []const u8, version: []const u8) !void {
        const a = self.arena.allocator();
        const io = self.threaded.io();
        const dir = try std.fs.path.join(a, &.{ self.cache, "metadata" });
        try Dir.cwd().createDirPath(io, dir);

        const flat = try a.dupe(u8, name);
        for (flat) |*c| if (c.* == '/') {
            c.* = '-';
        };

        // The default repository keeps the bare filename; every other
        // repository is keyed by its url, which is what stops two repositories
        // serving one name from sharing a cache entry.
        const file = if (std.mem.eql(u8, repo, packagist.default_repo))
            try std.fmt.allocPrint(a, "{s}.json", .{flat})
        else blk: {
            var slug: std.ArrayList(u8) = .empty;
            var last_dash = false;
            for (repo) |c| {
                if (std.ascii.isAlphanumeric(c) or c == '.' or c == '-') {
                    try slug.append(a, std.ascii.toLower(c));
                    last_dash = false;
                } else if (!last_dash) {
                    try slug.append(a, '-');
                    last_dash = true;
                }
            }
            break :blk try std.fmt.allocPrint(a, "{s}-{s}.json", .{ slug.items, flat });
        };

        const body = try std.fmt.allocPrint(a,
            \\{{"packages":{{"{s}":[{{"name":"{s}","version":"{s}","type":"library"}}]}}}}
        , .{ name, name, version });
        try util.writeFileAtomic(io, try std.fs.path.join(a, &.{ dir, file }), body);
    }

    fn remote(self: *PoolFixture, entry: manifest.Repo, protocol: packagist.Protocol) !*ProjectPool.Remote {
        const a = self.arena.allocator();
        var list: std.ArrayList(ProjectPool.Remote) = .empty;
        try list.appendSlice(a, self.pool.remotes);
        try list.append(a, .{ .entry = entry, .protocol = protocol });
        self.pool.remotes = try list.toOwnedSlice(a);
        return @constCast(&self.pool.remotes[self.pool.remotes.len - 1]);
    }

    /// The implicit packagist entry, appended last exactly as `command` does.
    fn withPackagist(self: *PoolFixture) !void {
        _ = try self.remote(
            .{ .kind = .composer, .url = packagist.default_repo, .name = "packagist.org" },
            .packagist,
        );
    }

    fn versions(self: *PoolFixture, name: []const u8) ![]const []const u8 {
        const a = self.arena.allocator();
        const got = try self.pool.pool().candidates(a, name);
        var out: std.ArrayList([]const u8) = .empty;
        for (got) |c| try out.append(a, c.version);
        return out.toOwnedSlice(a);
    }
};

test "a declared composer repository is searched BEFORE packagist" {
    const fx = try PoolFixture.init(testing.allocator);
    defer fx.deinit(testing.allocator);

    const private = "https://satis.example";
    try fx.seed(private, "acme/lib", "9.9.9");
    try fx.seed(packagist.default_repo, "acme/lib", "1.0.0");

    _ = try fx.remote(
        .{ .kind = .composer, .url = private, .name = "private" },
        .{ .repo = private, .metadata_url = "https://satis.example/p2/%package%.json", .discovered = true },
    );
    try fx.withPackagist();

    // The whole defect this exists to close: before the pool knew about
    // declared composer repositories, this lookup returned 1.0.0 from
    // packagist and the lock recorded a package from an origin the project
    // never named.
    const got = try fx.versions("acme/lib");
    try testing.expectEqual(@as(usize, 1), got.len);
    try testing.expectEqualStrings("9.9.9", got[0]);
}

test "a non-canonical repository merges with the ones below it" {
    const fx = try PoolFixture.init(testing.allocator);
    defer fx.deinit(testing.allocator);

    const private = "https://satis.example";
    try fx.seed(private, "acme/lib", "9.9.9");
    try fx.seed(packagist.default_repo, "acme/lib", "1.0.0");

    // `"canonical": false` — `FilterRepository::loadPackages` empties
    // `namesFound`, so `PoolBuilder` keeps asking the repositories below and
    // the pool holds the union. Recorded against composer 2.11.2 with two
    // local repositories serving one name: the lower one's newer version won.
    _ = try fx.remote(
        .{ .kind = .composer, .url = private, .name = "private", .canonical = false },
        .{ .repo = private, .discovered = true },
    );
    try fx.withPackagist();

    const got = try fx.versions("acme/lib");
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expectEqualStrings("9.9.9", got[0]);
    try testing.expectEqualStrings("1.0.0", got[1]);
}

test "only and exclude decide which repository is asked at all" {
    const fx = try PoolFixture.init(testing.allocator);
    defer fx.deinit(testing.allocator);

    const private = "https://satis.example";
    try fx.seed(private, "acme/lib", "9.9.9");
    try fx.seed(packagist.default_repo, "acme/lib", "1.0.0");

    // `only` names what this repository may serve, and `acme/lib` is not in
    // it — so the repository is skipped even though it HOLDS the package, and
    // packagist answers. Composer 2.11.2 does the same (verified).
    _ = try fx.remote(
        .{ .kind = .composer, .url = private, .name = "private", .only = &.{"other/*"} },
        .{ .repo = private, .discovered = true },
    );
    try fx.withPackagist();

    const only = try fx.versions("acme/lib");
    try testing.expectEqual(@as(usize, 1), only.len);
    try testing.expectEqualStrings("1.0.0", only[0]);

    // And the same through `exclude`, which is the other spelling of it.
    const fx2 = try PoolFixture.init(testing.allocator);
    defer fx2.deinit(testing.allocator);
    try fx2.seed(private, "acme/lib", "9.9.9");
    try fx2.seed(packagist.default_repo, "acme/lib", "1.0.0");
    _ = try fx2.remote(
        .{ .kind = .composer, .url = private, .name = "private", .exclude = &.{"acme/lib"} },
        .{ .repo = private, .discovered = true },
    );
    try fx2.withPackagist();

    const excluded = try fx2.versions("acme/lib");
    try testing.expectEqual(@as(usize, 1), excluded.len);
    try testing.expectEqualStrings("1.0.0", excluded[0]);
}

test "a repository's own available-packages list keeps a name out of it" {
    const fx = try PoolFixture.init(testing.allocator);
    defer fx.deinit(testing.allocator);

    const private = "https://satis.example";
    // The metadata is THERE, in the cache, under the private repository's key.
    try fx.seed(private, "acme/lib", "9.9.9");
    try fx.seed(packagist.default_repo, "acme/lib", "1.0.0");

    _ = try fx.remote(
        .{ .kind = .composer, .url = private, .name = "private" },
        .{
            .repo = private,
            .available = &.{"acme/other"},
            .has_available_list = true,
            .discovered = true,
        },
    );
    try fx.withPackagist();

    // Composer skips the lookup entirely when the name is outside the
    // published list, and the package is NOT found there even though a
    // metadata document for it exists — recorded against a local server's
    // access log, which showed one request for packages.json and none for the
    // package.
    const got = try fx.versions("acme/lib");
    try testing.expectEqual(@as(usize, 1), got.len);
    try testing.expectEqualStrings("1.0.0", got[0]);
}

test "packagist switched off is not in the pool, and the failure says so" {
    const fx = try PoolFixture.init(testing.allocator);
    defer fx.deinit(testing.allocator);

    // Packagist's metadata is cached and complete. The only thing stopping it
    // being used is the project's `{"packagist.org": false}` — which is the
    // point: a disable that falls back is not a disable.
    try fx.seed(packagist.default_repo, "acme/lib", "1.0.0");
    fx.pool.packagist_disabled_as = "packagist.org";

    try testing.expectError(
        packagist.Error.MetadataUnavailable,
        fx.pool.pool().candidates(fx.allocator(), "acme/lib"),
    );

    // And the report names the repository that was switched off rather than
    // claiming the package does not exist.
    const lines = try fx.pool.explainMiss(fx.allocator(), "acme/lib");
    try testing.expectEqual(@as(usize, 1), lines.len);
    try testing.expect(std.mem.indexOf(u8, lines[0], "packagist.org") != null);
    try testing.expect(std.mem.indexOf(u8, lines[0], "NEVER queried") != null);
}

test "a miss distinguishes 'queried and empty' from 'never asked'" {
    const fx = try PoolFixture.init(testing.allocator);
    defer fx.deinit(testing.allocator);

    const private = "https://satis.example";
    _ = try fx.remote(
        .{ .kind = .composer, .url = private, .name = "private", .only = &.{"private/*"} },
        .{ .repo = private, .discovered = true },
    );
    try fx.withPackagist();

    const lines = try fx.pool.explainMiss(fx.allocator(), "acme/lib");
    try testing.expectEqual(@as(usize, 2), lines.len);
    // The filtered one was not consulted, and the line says which list did it.
    try testing.expect(std.mem.indexOf(u8, lines[0], "not consulted") != null);
    try testing.expect(std.mem.indexOf(u8, lines[0], "`only`") != null);
    // Packagist WAS asked and has no such package — a different claim.
    try testing.expect(std.mem.indexOf(u8, lines[1], "queried, and has no package") != null);
}

test "a package repository's filters are honoured per declared entry" {
    const fx = try PoolFixture.init(testing.allocator);
    defer fx.deinit(testing.allocator);
    const a = fx.allocator();

    try fx.seed(packagist.default_repo, "acme/lib", "1.0.0");

    var obj: std.json.ObjectMap = .empty;
    try obj.put(a, "name", .{ .string = "acme/lib" });
    try obj.put(a, "version", .{ .string = "7.7.7" });
    const inline_candidate: packagist.Candidate = .{
        .name = "acme/lib",
        .version = "7.7.7",
        .version_normalized = "7.7.7.0",
        .origin = .declared,
        .raw = .{ .object = obj },
    };

    // An inline `package` entry that EXCLUDES the very name it declares: the
    // declaration is then dead and packagist answers. Nonsense to write, and
    // exactly the shape that proves the filter is applied to this kind too
    // rather than only to composer repositories.
    fx.pool.groups = &.{.{
        .entry = .{ .kind = .package, .url = "", .name = "inline", .exclude = &.{"acme/lib"} },
        .candidates = &.{inline_candidate},
    }};
    try fx.withPackagist();

    const got = try fx.versions("acme/lib");
    try testing.expectEqual(@as(usize, 1), got.len);
    try testing.expectEqualStrings("1.0.0", got[0]);
}

test "a lock entry's notification-url comes from the repository that served it" {
    const fx = try PoolFixture.init(testing.allocator);
    defer fx.deinit(testing.allocator);

    const private = "https://satis.example";
    try fx.seed(private, "acme/lib", "9.9.9");
    _ = try fx.remote(
        .{ .kind = .composer, .url = private, .name = "private" },
        .{ .repo = private, .discovered = true },
    );

    // A private repository that declares no `notify-batch` must leave the
    // field out of the lock. Stamping packagist's url there claims packagist
    // served a package it has never seen.
    const got = try fx.pool.pool().candidates(fx.allocator(), "acme/lib");
    try testing.expectEqualStrings("", got[0].notify_url.?);

    // Packagist's own root file declares one, and it is the string that has
    // always been written (fetched and compared 2026-12-11).
    const fx2 = try PoolFixture.init(testing.allocator);
    defer fx2.deinit(testing.allocator);
    try fx2.seed(packagist.default_repo, "acme/lib", "1.0.0");
    try fx2.withPackagist();
    const public = try fx2.pool.pool().candidates(fx2.allocator(), "acme/lib");
    try testing.expectEqualStrings(packagist.notification_url, public[0].notify_url.?);
}

test "declaring packagist explicitly replaces the implicit entry" {
    // `Config::merge` disables `packagist.org` by name whenever a `composer`
    // repository url matches its own regexp — so the declaration takes the
    // place of the implicit entry instead of adding a second copy of it.
    try testing.expect(isPackagistUrl("https://repo.packagist.org"));
    try testing.expect(isPackagistUrl("https://packagist.org/"));
    try testing.expect(isPackagistUrl("http://repo.packagist.org/p2/"));
    try testing.expect(!isPackagistUrl("https://packagist.org.evil.example/"));
    try testing.expect(!isPackagistUrl("https://satis.example"));
    try testing.expect(!isPackagistUrl("/local/path"));
}

test "a repository that answers badly stops the search instead of falling through" {
    const fx = try PoolFixture.init(testing.allocator);
    defer fx.deinit(testing.allocator);

    // Packagist HAS a package of this name, cached and ready.
    try fx.seed(packagist.default_repo, "acme/lib", "1.0.0");

    // The private repository publishes that it holds `acme/lib` and then
    // cannot serve it — nothing cached, and plain HTTP to a non-local host is
    // refused by `fetch` before a socket is opened. That is a broken
    // repository, not an absent package, so taking packagist's copy would be
    // installing somebody else's code under a name the project expected from
    // here.
    _ = try fx.remote(
        .{ .kind = .composer, .url = "http://private.example", .name = "private" },
        .{
            .repo = "http://private.example",
            .available = &.{"acme/lib"},
            .has_available_list = true,
            .discovered = true,
        },
    );
    try fx.withPackagist();

    try testing.expectError(
        packagist.Error.RepositoryUnavailable,
        fx.pool.pool().candidates(fx.allocator(), "acme/lib"),
    );

    const lines = try fx.pool.explainMiss(fx.allocator(), "acme/lib");
    try testing.expectEqual(@as(usize, 1), lines.len);
    try testing.expect(std.mem.indexOf(u8, lines[0], "private") != null);
    try testing.expect(std.mem.indexOf(u8, lines[0], "STOPPED") != null);
}

test "patch-only reads the X.Y.Z line off a version" {
    try testing.expectEqualStrings("1.2.3", patchLine("1.2.3").?);
    try testing.expectEqualStrings("1.2.3", patchLine("1.2.3.0").?);
    try testing.expectEqualStrings("1.2.3", patchLine("v1.2.3").?);
    try testing.expectEqualStrings("10.0.4", patchLine("10.0.4-beta1").?);
    // Composer's `continue`: fewer than three numeric components is not a
    // patch line, so the package takes no temporary constraint at all.
    try testing.expect(patchLine("1.2") == null);
    try testing.expect(patchLine("dev-main") == null);
}

test "a temporary constraint intersects the manifest, or the run is refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const want = try constraint.parse(a, "^2.0");
    try testing.expect(!try intersects(a, want, "^1.0"));
    try testing.expect(try intersects(a, want, "^1.0 || ^2.0"));
    try testing.expect(try intersects(a, want, "*"));
    // Unparseable: treated as intersecting, because refusing the run over a
    // constraint this package cannot read would be the wrong half to blame.
    try testing.expect(try intersects(a, want, "<<<"));
}
