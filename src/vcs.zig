//! `repositories: [{ "type": "vcs", ... }]` — packages read from git.
//!
//! ## Why this is faster than Composer, and not by a little
//!
//! Composer's `GitHubDriver` talks to **api.github.com**: one call to list
//! refs, then one per ref to read that ref's composer.json. Unauthenticated
//! that budget is 60 calls an hour for the whole machine. A project here
//! declares **34 vcs repositories**, so a single `composer update` exhausts the
//! hour's quota before it has finished looking, and Composer then falls back to
//! a full `git clone` of every repository. That is the 250-second install this
//! package was written to replace.
//!
//! Nothing here touches the API:
//!
//!   * **refs** come from `git ls-remote`, which is the git protocol, not the
//!     API, and has no quota at all. One process per repository, no clone, no
//!     working tree — a few kilobytes over the wire.
//!   * **composer.json at a ref** comes from `raw.githubusercontent.com`, which
//!     serves static content and is not the API either.
//!   * **the archive** comes from the zipball URL, which redirects to codeload
//!     and costs no quota, exactly as it already does for packagist packages.
//!
//! ## And why the cache can be permanent
//!
//! Every one of those reads is keyed by a COMMIT SHA. A sha names one immutable
//! tree, so a composer.json fetched for it can be cached forever with no
//! staleness question to answer. Packagist metadata gets a one-hour TTL because
//! a new release changes it; `raw/<sha>/composer.json` cannot change.
//!
//! ## Everywhere else
//!
//! No other host serves a file at a commit without an API. GitLab and Bitbucket
//! have the endpoint behind theirs; Gitea and Forgejo vary by instance; `ssh://`
//! has no HTTP surface at all. Those go through `git.zig`, which keeps ONE bare
//! mirror per repository under the cache and answers refs, manifests and the
//! archive itself out of it — the git protocol is the one thing every host has
//! in common.
//!
//! That is slower than the GitHub path on a cold cache (a mirror clone, once)
//! and about the same afterwards, since every subsequent question is a local
//! read. It is not slower than Composer, whose generic driver clones as well.
//! The reason GitHub keeps its own path is that it can skip the clone entirely,
//! not that the general one does not work.
//!
//! ## A host's KIND comes from config, never from its name
//!
//! Composer does not ask "is this hostname github.com". It asks whether the
//! host is in `config.github-domains`, `config.gitlab-domains` or
//! `config.forgejo-domains`, so that a GitHub Enterprise instance, a
//! self-hosted GitLab and a Forgejo other than Codeberg are each read as the
//! thing they are. `HostPolicy` holds those lists, `settings.applyTransport`
//! fills it in from the merged config, and `classify` is the only thing that
//! decides what a URL is.
//!
//! Two rules in here exist because getting them wrong is band 1 of R9 — code
//! from an origin the project did not declare:
//!
//!   * **The static fast path is for `github.com` and nothing else.**
//!     `raw.githubusercontent.com/<owner>/<repo>/…` is a URL on the public
//!     github.com. Building it for a GitHub Enterprise host would read a
//!     PRIVATE package's manifest from whatever public repository happens to
//!     share that owner and name. So a GitHub-classified host that is not
//!     github.com is read through its own git remote, over the bare mirror.
//!   * **`use-github-api: false` is obeyed.** It is the setting a project uses
//!     when GitHub's endpoints are blocked, or when it wants no traffic to them
//!     at all, and Composer honours it by handing the URL to its plain
//!     `GitDriver`. Here it moves github.com onto the mirror path too.
//!
//! What a classified host does NOT get is a host-specific API driver: there is
//! no GitLab, Forgejo or GitHub-Enterprise metadata reader here. Those hosts
//! are read over the git protocol, which every one of them speaks. The visible
//! consequences are stated rather than hidden: no generated-archive `dist` in
//! the lock for them (the installer builds the tree with `git archive`), and no
//! `support.issues`/`abandoned` enrichment that only an API answers.

const std = @import("std");
const fetch = @import("fetch.zig");
const git = @import("git.zig");
const auth = @import("auth.zig");
const hg = @import("hg.zig");
const svn = @import("svn.zig");
const packagist = @import("packagist.zig");
const manifest = @import("manifest.zig");
const lock = @import("lock.zig");
const util = @import("util.zig");

const Io = std.Io;
const Dir = std.Io.Dir;
const EnvMap = std.process.Environ.Map;

pub const Error = error{
    UnsupportedUrl,
    LsRemoteFailed,
    /// The host refused us and nothing was configured for it. A different claim
    /// from "the credential was rejected", and a very different claim from "the
    /// repository does not publish this package" — see R6 and `git.mirror`.
    NoCredentialForHost,
};

pub const Provider = enum {
    /// Static endpoints, no clone, no API quota. github.com only — see the
    /// file header for why this is not "any GitHub-classified host".
    github,
    /// Any other git host, over a bare mirror.
    generic,
    hg,
    svn,
};

/// What kind of software answers on a host, per `config.*-domains`.
///
/// This is independent of `Provider`, which says how the repository is READ.
/// A GitHub Enterprise host is `class: .github` and `provider: .generic`: it is
/// a GitHub instance, and it is read over its own git remote.
pub const HostClass = enum { github, gitlab, forgejo, other };

/// `config.gitlab-protocol` — which clone URL a GitLab package records.
///
/// Composer collapses `http` and `https` into one internal value ('http') and
/// rejects every other spelling, including `ssh`.
pub const GitlabProtocol = enum { git, http, https };

/// The host lists from `config`, as Composer's defaults.
///
/// A set-once global, like `fetch.credentials` and `git.credentials`, and for
/// the same reason: the repository readers run in a worker pool whose functions
/// take a fixed context. `settings.applyTransport` is the only writer.
pub const HostPolicy = struct {
    github_domains: []const []const u8 = &.{"github.com"},
    gitlab_domains: []const []const u8 = &.{"gitlab.com"},
    forgejo_domains: []const []const u8 = &.{"codeberg.org"},
    gitlab_protocol: ?GitlabProtocol = null,
    use_github_api: bool = true,
};

pub var hosts: HostPolicy = .{};

pub const Repo = struct {
    /// As declared in composer.json.
    url: []const u8,
    provider: Provider,
    /// What the host is, per `config.*-domains`.
    class: HostClass = .other,
    /// The origin the class was decided for, as Composer's drivers spell it:
    /// `github.com`, `gl.acme.example:8443`, `gl.acme.example/gitlab`. Empty
    /// for `.other`, and for hg and svn.
    origin: []const u8 = "",
    /// The owner, or — on GitLab, where subgroups nest — the namespace, which
    /// may itself contain slashes. Empty unless the host was classified.
    owner: []const u8 = "",
    name: []const u8 = "",
    /// Only meaningful for `svn` — which directories are tags and branches.
    layout: svn.Layout = .{},

    /// The URL `git ls-remote` is pointed at.
    ///
    /// For everything but the github.com fast path this is the URL the project
    /// DECLARED, deliberately. Rewriting a declared `git@…` remote into an
    /// https one (or the reverse) would point the clone at a transport the
    /// machine may have no credential for, and the operator wrote the one they
    /// meant.
    pub fn gitUrl(self: Repo, allocator: std.mem.Allocator) ![]const u8 {
        if (self.provider != .github) return self.url;
        return std.fmt.allocPrint(allocator, "https://{s}/{s}/{s}.git", .{ self.origin, self.owner, self.name });
    }

    /// The URL written into `composer.lock` as `source.url`.
    ///
    /// Normally the same thing `git ls-remote` was pointed at. `gitlab-protocol`
    /// is the one setting that separates them: it tells Composer which of a
    /// GitLab project's two clone URLs to record, and the lock is read on OTHER
    /// machines, so a wrong answer here is a lock that resolves once and then
    /// cannot be cloned.
    ///
    /// With the key unset Composer asks the GitLab API and records the ssh URL
    /// for a private project and the http one for a public project. There is no
    /// API call here to ask, and guessing wrong writes exactly the lock this is
    /// meant to prevent — so unset keeps the declared URL, which is the one the
    /// project itself uses.
    pub fn sourceUrl(self: Repo, allocator: std.mem.Allocator) ![]const u8 {
        if (self.class != .gitlab or self.name.len == 0) return self.gitUrl(allocator);
        const proto = hosts.gitlab_protocol orelse return self.gitUrl(allocator);

        return switch (proto) {
            // `ssh_url_to_repo`. An origin carrying a port or a path prefix
            // cannot be spelled in the scp-like form, which is why Composer's
            // `generateSshUrl` has two shapes.
            .git => if (self.hasNonstandardOrigin())
                std.fmt.allocPrint(allocator, "ssh://git@{s}/{s}/{s}.git", .{ self.origin, self.owner, self.name })
            else
                std.fmt.allocPrint(allocator, "git@{s}:{s}/{s}.git", .{ self.origin, self.owner, self.name }),
            // `http_url_to_repo`. Composer treats `http` and `https` as one
            // value and takes the scheme from the declared URL, so a project on
            // a plain-http instance keeps plain http rather than being handed an
            // https URL its instance does not serve.
            .http, .https => std.fmt.allocPrint(allocator, "{s}://{s}/{s}/{s}.git", .{
                if (std.mem.startsWith(u8, self.url, "http://")) "http" else "https",
                self.origin,
                self.owner,
                self.name,
            }),
        };
    }

    fn hasNonstandardOrigin(self: Repo) bool {
        return std.mem.indexOfAny(u8, self.origin, ":/") != null;
    }
};

/// Recognise a repository URL, and what kind of host it is on.
///
/// The classification comes from `hosts`, never from the hostname — see the
/// file header. The read path that follows from it:
///
///   * github.com, with `use-github-api` on → the static fast path
///   * every other classified host, and every unclassified one → bare mirror
///
/// A URL this cannot take apart at all is `UnsupportedUrl` rather than a
/// silently skipped repository.
pub fn parse(allocator: std.mem.Allocator, url: []const u8) !Repo {
    const trimmed = std.mem.trimEnd(u8, std.mem.trim(u8, url, " \t"), "/");
    const owned = try allocator.dupe(u8, trimmed);

    const split = splitUrl(owned) orelse return .{ .url = owned, .provider = .generic };
    const found = classify(allocator, split);

    if (found.class == .other) return .{ .url = owned, .provider = .generic };

    // A classified host whose path is not a project path. On github.com this
    // used to be `UnsupportedUrl` and stays so: `https://github.com/a/b/c` is
    // not a repository, and reading it as owner `a`, repo `b/c` produced a
    // permanent 404 on every manifest fetch.
    if (found.name.len == 0 or found.owner.len == 0) return Error.UnsupportedUrl;

    const is_public_github = found.class == .github and std.mem.eql(u8, found.origin, "github.com");

    return .{
        .url = owned,
        .provider = if (is_public_github and hosts.use_github_api) .github else .generic,
        .class = found.class,
        .origin = found.origin,
        .owner = found.owner,
        .name = found.name,
    };
}

/// A URL taken apart into the pieces the `*-domains` lists are matched against.
const Split = struct {
    /// As written, without userinfo. Kept verbatim because the URL is what the
    /// clone is pointed at; every comparison against a configured domain is
    /// case-insensitive instead (`listed`), which is how Composer compares its
    /// side of it.
    host: []const u8,
    /// Without the leading colon; empty when the URL carries none.
    port: []const u8 = "",
    /// The path, with no leading or trailing slash and no `.git` suffix.
    path: []const u8,
};

fn splitUrl(url: []const u8) ?Split {
    var rest = url;

    if (std.mem.indexOf(u8, rest, "://")) |at| {
        rest = rest[at + 3 ..];
    } else if (std.mem.indexOfScalar(u8, rest, '@')) |at| {
        // The scp-like form, `git@host:owner/repo.git`. The separator is a
        // colon, and what follows is a PATH, not a port — `git@h:2222/x/y.git`
        // is a path beginning `2222`, which is why this does not try to read a
        // port here.
        const host_and_path = rest[at + 1 ..];
        const colon = std.mem.indexOfScalar(u8, host_and_path, ':') orelse return null;
        return .{
            .host = host_and_path[0..colon],
            .path = trimPath(host_and_path[colon + 1 ..]),
        };
    } else return null;

    // `scheme://user@host:port/path`
    if (std.mem.indexOfScalar(u8, rest, '/')) |slash| {
        const authority = rest[0..slash];
        return splitAuthority(authority, trimPath(rest[slash + 1 ..]));
    }
    return splitAuthority(rest, "");
}

fn splitAuthority(authority: []const u8, path: []const u8) ?Split {
    var host = authority;
    if (std.mem.lastIndexOfScalar(u8, host, '@')) |at| host = host[at + 1 ..];

    var port: []const u8 = "";
    if (std.mem.lastIndexOfScalar(u8, host, ':')) |colon| {
        // Not an IPv6 literal, the same test `auth.hostOf` makes.
        if (std.mem.indexOfScalar(u8, host, ']') == null) {
            port = host[colon + 1 ..];
            host = host[0..colon];
        }
    }
    if (host.len == 0) return null;
    return .{ .host = host, .port = port, .path = path };
}

fn trimPath(path: []const u8) []const u8 {
    var p = std.mem.trim(u8, path, "/");
    if (std.mem.endsWith(u8, p, ".git")) p = p[0 .. p.len - 4];
    return std.mem.trim(u8, p, "/");
}

/// What `classify` worked out: the kind of host, the origin it was decided for,
/// and the project path split the way that host's driver splits it.
const Origin = struct {
    class: HostClass,
    origin: []const u8 = "",
    owner: []const u8 = "",
    name: []const u8 = "",
};

/// Decide a host's kind from `hosts` and from the credentials configured.
///
/// The order is Composer's driver order in `VcsRepository::$drivers`: github,
/// gitlab, then forgejo. It matters only for a host named in two lists, which
/// is a contradiction in the config rather than a shape to be clever about.
fn classify(allocator: std.mem.Allocator, split: Split) Origin {
    // GitHub. Composer's regex captures `host:port` as one origin string, and
    // `supports()` strips a leading `www.` before matching.
    {
        const bare = stripWww(split.host);
        if (listed(allocator, hosts.github_domains, bare, split.port) or impliedIs(allocator, .github, bare, split.port)) {
            const two = twoSegments(split.path);
            return .{
                .class = .github,
                // `GitHubDriver::initialize` normalises `www.github.com`, and
                // every URL it builds is `https://<originUrl>/…`.
                .origin = originString(allocator, bare, split.port),
                .owner = two.owner,
                .name = two.name,
            };
        }
    }

    // GitLab, whose origin may swallow leading path segments: an instance
    // served at `https://code.acme.example/gitlab/` is configured as
    // `gitlab-domains: ["code.acme.example/gitlab"]`.
    if (gitlabOrigin(allocator, split)) |found| return found;

    // Forgejo. An exact origin and exactly `owner/repo` — `ForgejoUrl::tryFrom`
    // has no path-prefix form and no `www.` stripping.
    if (listed(allocator, hosts.forgejo_domains, split.host, split.port) or
        impliedIs(allocator, .forgejo, split.host, split.port))
    {
        const two = twoSegments(split.path);
        return .{
            .class = .forgejo,
            .origin = originString(allocator, split.host, split.port),
            .owner = two.owner,
            .name = two.name,
        };
    }

    return .{ .class = .other };
}

/// `host`, or `host:port` when the URL carried one.
fn originString(allocator: std.mem.Allocator, host: []const u8, port: []const u8) []const u8 {
    if (port.len == 0) return host;
    return std.fmt.allocPrint(allocator, "{s}:{s}", .{ host, port }) catch host;
}

/// Is `host`, or `host:port`, in this list?
///
/// Composer tries both spellings (`determineOrigin`, and the same shape in
/// `GitHubDriver::supports` where the port is part of the captured origin), so
/// `gl.acme.example:8443` and `gl.acme.example` are both accepted entries for a
/// URL that names the port.
fn listed(
    allocator: std.mem.Allocator,
    domains: []const []const u8,
    host: []const u8,
    port: []const u8,
) bool {
    const with_port = if (port.len == 0) host else originString(allocator, host, port);
    for (domains) |d| {
        if (std.ascii.eqlIgnoreCase(d, host)) return true;
        if (port.len > 0 and std.ascii.eqlIgnoreCase(d, with_port)) return true;
    }
    return false;
}

/// Did a credential block declare this host to be of this kind?
///
/// Composer's `implicit-due-to-auth`, from `BaseIO::loadConfiguration`: a token
/// in `github-oauth` for a host that is not in `github-domains` adds it to the
/// list. The store is read through `git.credentials` because that is where the
/// process's one credential store lives — `resolve.useCredentials` sets it, and
/// the fetcher and the git layer read the same object.
fn impliedIs(
    allocator: std.mem.Allocator,
    kind: auth.HostKind,
    host: []const u8,
    port: []const u8,
) bool {
    if (git.credentials.impliedKind(host)) |k| return k == kind;
    if (port.len > 0) {
        if (git.credentials.impliedKind(originString(allocator, host, port))) |k| return k == kind;
    }
    return false;
}

fn stripWww(host: []const u8) []const u8 {
    if (std.ascii.startsWithIgnoreCase(host, "www.")) return host[4..];
    return host;
}

const TwoSegments = struct { owner: []const u8 = "", name: []const u8 = "" };

/// `owner/repo`, and nothing else. A deeper or shallower path is not a project
/// path for GitHub or Forgejo, whose URL patterns both end at two segments.
fn twoSegments(path: []const u8) TwoSegments {
    const slash = std.mem.indexOfScalar(u8, path, '/') orelse return .{};
    const owner = path[0..slash];
    const name = path[slash + 1 ..];
    if (owner.len == 0 or name.len == 0) return .{};
    if (std.mem.indexOfScalar(u8, name, '/') != null) return .{};
    return .{ .owner = owner, .name = name };
}

/// `GitLabDriver::determineOrigin`, with both of its quirks kept.
///
/// The origin is the host, or `host:port`, or the host followed by as many
/// leading path segments as it takes to match a configured domain — an instance
/// mounted under a path is configured as `gl.acme.example/gitlab`. Whatever is
/// left over is `namespace/repository`, and the namespace nests, because GitLab
/// subgroups do.
fn gitlabOrigin(allocator: std.mem.Allocator, split: Split) ?Origin {
    if (listed(allocator, hosts.gitlab_domains, split.host, split.port) or
        impliedIs(allocator, .gitlab, split.host, split.port))
    {
        return gitlabProject(split.path, originString(allocator, split.host, split.port));
    }

    var consumed: usize = 0;
    while (std.mem.indexOfScalarPos(u8, split.path, consumed, '/')) |slash| {
        consumed = slash + 1;
        const candidate = std.fmt.allocPrint(allocator, "{s}/{s}", .{
            originString(allocator, split.host, split.port),
            split.path[0..slash],
        }) catch return null;
        const bare = std.fmt.allocPrint(allocator, "{s}/{s}", .{ split.host, split.path[0..slash] }) catch return null;

        for (hosts.gitlab_domains) |d| {
            if (std.ascii.eqlIgnoreCase(d, candidate) or std.ascii.eqlIgnoreCase(d, bare)) {
                // Composer keeps the port in the origin it returns even when
                // the configured entry omitted it, so the clone URL it builds
                // still names the port.
                return gitlabProject(split.path[consumed..], candidate);
            }
        }
        if (git.credentials.impliedKind(candidate) orelse git.credentials.impliedKind(bare)) |k| {
            if (k == .gitlab) return gitlabProject(split.path[consumed..], candidate);
        }
    }
    return null;
}

/// `namespace/repository` out of what the origin did not take.
fn gitlabProject(rest: []const u8, origin: []const u8) ?Origin {
    const last = std.mem.lastIndexOfScalar(u8, rest, '/') orelse return null;
    if (last == 0 or last + 1 >= rest.len) return null;
    return .{
        .class = .gitlab,
        .origin = origin,
        .owner = rest[0..last],
        .name = rest[last + 1 ..],
    };
}

/// Recognise a repository whose TYPE was declared, rather than guessed.
///
/// `"type": "hg"` and `"type": "svn"` say which tool to use, and Composer
/// honours that without probing. Only a bare `"type": "vcs"` is auto-detected —
/// and even then only between the git flavours here, with hg and svn tried as a
/// fallback in `candidates` when git cannot read the URL at all.
///
/// A declared `"type": "github"`, `"gitlab"` or `"forgejo"` reaches `parse`
/// like a bare `vcs` entry does, and the host lists are what settle it: a
/// declaration that a URL is on a GitLab instance the config does not name is
/// still read over the git protocol, which is the one thing every host speaks.
pub fn parseAs(
    allocator: std.mem.Allocator,
    kind: manifest.Repo.Kind,
    url: []const u8,
    declared: ?std.json.Value,
) !Repo {
    const trimmed = std.mem.trimEnd(u8, std.mem.trim(u8, url, " \t"), "/");
    return switch (kind) {
        .hg => .{ .url = try allocator.dupe(u8, trimmed), .provider = .hg },
        .svn => .{
            .url = try allocator.dupe(u8, trimmed),
            .provider = .svn,
            .layout = svn.layoutOf(declared),
        },
        else => parse(allocator, url),
    };
}

pub const RefKind = enum { tag, branch };

pub const Ref = struct {
    /// `v1.2.3`, `master`.
    name: []const u8,
    sha: []const u8,
    kind: RefKind,
};

/// How long a ref listing is trusted, in seconds.
///
/// Refs are MUTABLE — a tag pushed a minute ago changes the answer — so unlike
/// the sha-keyed manifests this cannot be cached forever. Five minutes is the
/// span over which someone re-runs a resolve while working, and re-listing 34
/// repositories takes about fifteen seconds of pure latency. `--refresh` skips
/// it for the case where the push being waited on is your own.
pub const refs_ttl_seconds: i64 = 300;

/// Ignore the cached ref listings for this process.
pub var refresh_refs: bool = false;

fn refsCachePath(allocator: std.mem.Allocator, cache_dir: []const u8, repo: Repo) ?[]const u8 {
    const key = std.fmt.allocPrint(allocator, "{s}-{s}.refs", .{ repo.owner, repo.name }) catch return null;
    return std.fs.path.join(allocator, &.{ cache_dir, "vcs", key }) catch null;
}

/// Every tag and branch, from one `git ls-remote`.
pub fn refs(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    repo: Repo,
    cache_dir: []const u8,
) ![]const Ref {
    const url = try repo.gitUrl(allocator);

    if (repo.provider == .hg) {
        const dir = try hg.mirror(allocator, io, env, cache_dir, repo.url);
        const found = hg.refs(allocator, io, env, dir) catch return Error.LsRemoteFailed;
        var out: std.ArrayList(Ref) = .empty;
        for (found) |r| {
            try out.append(allocator, .{
                .name = r.name,
                .sha = r.node,
                .kind = if (r.kind == .tag) .tag else .branch,
            });
        }
        return out.toOwnedSlice(allocator);
    }

    if (repo.provider == .svn) {
        // No mirror: Subversion answers over the network directly, so there is
        // nothing local that could disagree with the server.
        const found = svn.refs(allocator, io, env, repo.url, repo.layout) catch return Error.LsRemoteFailed;
        var out: std.ArrayList(Ref) = .empty;
        for (found) |r| {
            try out.append(allocator, .{
                .name = r.name,
                // The `sha` here is an svn IDENTIFIER — `/tags/1.0/@42` — not a
                // hash. It plays the same role: the immutable thing a version
                // resolves to, and what the lock records as its reference.
                .sha = r.identifier,
                .kind = if (r.kind == .tag) .tag else .branch,
            });
        }
        return out.toOwnedSlice(allocator);
    }

    // A non-GitHub git host is read out of its mirror. `ls-remote` against a
    // local directory is a disk read, so the TTL that guards it is the
    // MIRROR's, in `git.zig`, and there is no second cache file to keep in step.
    if (repo.provider != .github) {
        const dir = try git.mirror(allocator, io, env, cache_dir, url);
        const out = git.refLines(allocator, io, env, dir) catch return Error.LsRemoteFailed;
        return parseRefs(allocator, out);
    }

    const cache_path = refsCachePath(allocator, cache_dir, repo);
    if (!refresh_refs) {
        if (cache_path) |path| {
            if (freshEnough(io, path)) {
                if (Dir.cwd().readFileAlloc(io, path, allocator, .limited(4 * 1024 * 1024)) catch null) |cached| {
                    return parseRefs(allocator, cached);
                }
            }
        }
    }

    const out = runGit(allocator, io, env, &.{
        "git",
        "ls-remote",
        "--heads",
        "--tags",
        // NOT `--refs`. A peeled entry (`refs/tags/x^{}`) names the COMMIT an
        // annotated tag points at, and the unpeeled one names the tag OBJECT —
        // which has no tree, so fetching `raw/<that sha>/composer.json` is a
        // 404 and the version disappears from the pool without a word.
        //
        // Found by disagreeing with composer over one package out of 71:
        // `phpshots/bind-it` tag `0.1.4` is annotated, so this recorded
        // 6da47806 (the tag object) where composer had 97cf256a (the commit).
        url,
    }) catch return Error.LsRemoteFailed;

    if (cache_path) |path| {
        if (util.parentOf(path)) |parent| Dir.cwd().createDirPath(io, parent) catch {};
        util.writeFileAtomic(io, path, out) catch {};
    }

    return parseRefs(allocator, out);
}

/// Is a cached listing younger than the TTL?
///
/// The same shape as the metadata cache's check in `packagist.zig`, including
/// its treatment of clock skew: a file that appears to be from the future is
/// trusted rather than refetched, because a wrong clock should not turn every
/// resolve into a full re-listing.
fn freshEnough(io: Io, path: []const u8) bool {
    if (refs_ttl_seconds <= 0) return false;
    const st = Dir.cwd().statFile(io, path, .{}) catch return false;

    const now = std.Io.Timestamp.now(io, .real).nanoseconds;
    const age_ns = now - @as(i96, st.mtime.nanoseconds);
    if (age_ns < 0) return true;
    return age_ns < @as(i96, refs_ttl_seconds) * std.time.ns_per_s;
}

fn parseRefs(allocator: std.mem.Allocator, out: []const u8) ![]const Ref {
    var list: std.ArrayList(Ref) = .empty;

    var lines = std.mem.tokenizeScalar(u8, out, '\n');
    while (lines.next()) |line| {
        const tab = std.mem.indexOfScalar(u8, line, '\t') orelse continue;
        const sha = std.mem.trim(u8, line[0..tab], " \t\r");
        const full = std.mem.trim(u8, line[tab + 1 ..], " \t\r");

        if (std.mem.startsWith(u8, full, "refs/tags/")) {
            var name = full["refs/tags/".len..];

            // A peeled entry names the same tag, at the commit rather than the
            // tag object, and it is the one to keep. Both orderings are handled
            // because git lists them adjacently but the pair may arrive either
            // way round depending on the server.
            const peeled = std.mem.endsWith(u8, name, "^{}");
            if (peeled) name = name[0 .. name.len - 3];

            var replaced = false;
            for (list.items) |*existing| {
                if (existing.kind != .tag or !std.mem.eql(u8, existing.name, name)) continue;
                replaced = true;
                if (peeled) existing.sha = sha; // the commit wins
                break;
            }
            if (!replaced) try list.append(allocator, .{ .name = name, .sha = sha, .kind = .tag });
        } else if (std.mem.startsWith(u8, full, "refs/heads/")) {
            try list.append(allocator, .{
                .name = full["refs/heads/".len..],
                .sha = sha,
                .kind = .branch,
            });
        }
    }

    return list.toOwnedSlice(allocator);
}

/// The composer.json at one commit.
///
/// Cached by sha, permanently: a sha names an immutable tree, so there is no
/// staleness question to answer and no TTL to get wrong.
pub fn manifestAt(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    cache_dir: []const u8,
    repo: Repo,
    sha: []const u8,
) ?[]const u8 {
    if (repo.provider == .hg) {
        const dir = hg.mirror(allocator, io, env, cache_dir, repo.url) catch return null;
        return hg.fileAt(allocator, io, env, dir, sha, "composer.json");
    }
    if (repo.provider == .svn) {
        return svn.fileAt(allocator, io, env, repo.url, sha, "composer.json");
    }

    if (repo.provider != .github) {
        const url = repo.gitUrl(allocator) catch return null;
        const dir = git.mirror(allocator, io, env, cache_dir, url) catch return null;
        // No second cache: the blob is already on this disk, inside the mirror.
        // Copying it into a parallel cache would only create a way for the two
        // to disagree.
        const body = git.blobAt(allocator, io, env, dir, sha, "composer.json") orelse return null;
        return if (body.len == 0) null else body;
    }

    // Everything below this line is a request to the PUBLIC github.com, and
    // `parse` is what guarantees it is only reached for a repository that is
    // on it: a GitHub Enterprise host is classified `.github` and read with
    // `.generic`, precisely so that a private package's manifest is never
    // fetched from whatever public repository shares its owner and name.
    std.debug.assert(std.mem.eql(u8, repo.origin, "github.com"));

    const path = std.fs.path.join(allocator, &.{
        cache_dir,
        "vcs",
        std.fmt.allocPrint(allocator, "{s}-{s}", .{ repo.owner, repo.name }) catch return null,
        std.fmt.allocPrint(allocator, "{s}.json", .{sha}) catch return null,
    }) catch return null;

    if (Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024 * 1024)) catch null) |cached| {
        // A recorded MISS is a zero-byte file: a repository with no
        // composer.json at that ref must not be re-requested on every resolve.
        return if (cached.len == 0) null else cached;
    }

    const url = std.fmt.allocPrint(
        allocator,
        "https://raw.githubusercontent.com/{s}/{s}/{s}/composer.json",
        .{ repo.owner, repo.name, sha },
    ) catch return null;

    const body = fetch.download(allocator, io, url) catch |err| {
        // A refused request is NOT an absence. The empty file written below is
        // a cached "this sha has no composer.json", and recording one for a
        // request offline mode never made would make that answer outlive the
        // offline run — the next online resolve would read the marker and
        // never ask. Fail soft without writing anything instead.
        if (err == fetch.Error.NetworkDisabled) return null;

        if (util.parentOf(path)) |parent| Dir.cwd().createDirPath(io, parent) catch {};
        util.writeFileAtomic(io, path, "") catch {};
        return null;
    };

    if (util.parentOf(path)) |parent| Dir.cwd().createDirPath(io, parent) catch {};
    util.writeFileAtomic(io, path, body) catch {};
    return body;
}

/// Settle which tool a bare `"type": "vcs"` entry actually needs.
///
/// Done ONCE, here, and the result is used for every subsequent question about
/// the repository. Probing inside `refs` alone was not enough and produced a
/// repository that listed its versions and then had no manifest for any of
/// them: `candidates` went on to ask `manifestAt` and `sourceOf` with the
/// ORIGINAL provider, which was still git.
///
/// Probed rather than guessed from the URL, because a URL says almost nothing:
/// `https://code.example/acme/thing` is a valid address for all three tools.
/// The probe only ever runs once git has already failed to read the URL, which
/// for a git repository is never — an explicit `"type": "hg"` or `"type":
/// "svn"` skips it entirely.
///
/// The order is Mercurial then Subversion, and it is not arbitrary: `hg
/// identify` on a Subversion URL fails immediately, while `svn info` on a
/// Mercurial URL can sit waiting on a server that speaks a different protocol.
pub fn resolveProvider(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    cache_dir: []const u8,
    repo: Repo,
) Repo {
    if (repo.provider != .generic) return repo;

    const url = repo.gitUrl(allocator) catch return repo;
    if (git.mirror(allocator, io, env, cache_dir, url)) |_| {
        return repo;
    } else |_| {}

    // A host the config CLASSIFIED is a git host — GitHub, GitLab and Forgejo
    // all are — so there is nothing to probe for. The mirror failing on one of
    // them means the clone failed, not that the URL might be Mercurial, and
    // `hg identify` followed by `svn info` against a GitLab instance is two
    // network waits that can only fail.
    if (repo.class != .other) return repo;

    if (hg.available(allocator, io, env)) {
        if (hg.run(allocator, io, env, &.{ "hg", "identify", "--", repo.url }) catch null) |_| {
            return .{ .url = repo.url, .provider = .hg };
        }
    }
    if (svn.available(allocator, io, env) and svn.probe(allocator, io, env, repo.url)) {
        return .{ .url = repo.url, .provider = .svn };
    }
    return repo;
}

/// Composer's version for a ref.
///
/// Tags become the version they name; branches become a dev version. The
/// numeric-branch rule is the one that matters in practice: a branch called
/// `1.0` is `1.0.x-dev`, not `dev-1.0`, and a constraint of `^1.0` matches the
/// first and not the second.
pub fn versionOf(allocator: std.mem.Allocator, ref: Ref) !?[]const u8 {
    if (ref.kind == .tag) {
        const name = if (ref.name.len > 1 and (ref.name[0] == 'v' or ref.name[0] == 'V'))
            ref.name[1..]
        else
            ref.name;
        if (name.len == 0 or !std.ascii.isDigit(name[0])) return null;
        return ref.name;
    }

    if (numericBranch(ref.name)) |base| {
        const v: []const u8 = try std.fmt.allocPrint(allocator, "{s}.x-dev", .{base});
        return v;
    }
    const v: []const u8 = try std.fmt.allocPrint(allocator, "dev-{s}", .{ref.name});
    return v;
}

/// `1.0`, `v2`, `3.4.x` → the numeric stem; anything else → null.
fn numericBranch(name: []const u8) ?[]const u8 {
    var s = name;
    if (s.len > 1 and (s[0] == 'v' or s[0] == 'V')) s = s[1..];
    if (s.len == 0 or !std.ascii.isDigit(s[0])) return null;

    var end: usize = 0;
    var seen_digit = false;
    while (end < s.len) : (end += 1) {
        const c = s[end];
        if (std.ascii.isDigit(c)) {
            seen_digit = true;
            continue;
        }
        if (c == '.') continue;
        if ((c == 'x' or c == 'X') and end + 1 == s.len) break;
        return null;
    }
    if (!seen_digit) return null;

    var stem = if (end < s.len) s[0..end] else s;
    stem = std.mem.trimEnd(u8, stem, ".");
    return if (stem.len == 0) null else stem;
}

/// Every version this repository offers, as candidates the solver can use.
///
/// One `git ls-remote`, then one static fetch per ref that is not already
/// cached. A repository whose refs have all been seen before costs exactly one
/// network round trip; Composer's equivalent costs one API call per ref, every
/// time, against a 60-per-hour budget.
pub fn candidates(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    cache_dir: []const u8,
    declared: Repo,
) ![]const packagist.Candidate {
    // Settled first, and then used for every question below. See
    // `resolveProvider` for the failure this ordering exists to prevent.
    const repo = resolveProvider(allocator, io, env, cache_dir, declared);
    const all = try refs(allocator, io, env, repo, cache_dir);

    var out: std.ArrayList(packagist.Candidate) = .empty;
    for (all) |ref| {
        const version = (try versionOf(allocator, ref)) orelse continue;
        const source = manifestAt(allocator, io, env, cache_dir, repo, ref.sha) orelse continue;

        const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, source, .{}) catch continue;
        if (parsed != .object) continue;

        var obj = try parsed.object.clone(allocator);
        const name = switch (obj.get("name") orelse continue) {
            .string => |v| v,
            else => continue,
        };

        // The version comes from the REF, never from a `version` field in the
        // file. A package that hard-codes one and forgets to bump it would
        // otherwise report every tag as the same release.
        try obj.put(allocator, "version", .{ .string = version });
        try obj.put(allocator, "source", .{ .object = try sourceOf(allocator, repo, ref.sha) });
        // Only GitHub publishes a generated archive at a URL. Everywhere else
        // the lock records the SOURCE alone, exactly as Composer does, and the
        // installer builds the tree with `git archive` off the mirror. Writing
        // a fabricated dist URL here would produce a lock that resolves and
        // then 404s on a different machine.
        if (repo.provider == .github) {
            try obj.put(allocator, "dist", .{ .object = try distOf(allocator, repo, ref.sha) });
        } else {
            _ = obj.orderedRemove("dist");
        }

        // Composer's ArrayLoader defaults an absent `type` to `library`, and
        // the lock records it, so a manifest that omits the key still produces
        // `"type": "library"` in the lock rather than no key at all.
        const kind = switch (obj.get("type") orelse std.json.Value{ .string = "library" }) {
            .string => |v| v,
            else => "library",
        };
        try obj.put(allocator, "type", .{ .string = kind });

        // The commit date, which Composer takes from the driver and writes as
        // the lock's `time`. Free here: the mirror is on this disk, and for
        // GitHub the sha-keyed cache means one call per new ref ever.
        if (commitTime(allocator, io, env, cache_dir, repo, ref.sha)) |t| {
            try obj.put(allocator, "time", .{ .string = t });
        }

        // Composer's VcsRepository wraps each tag's load in a catch and skips
        // the tag, so a tag it cannot normalise is skipped here too.
        const normalized = lock.normalizeStrict(allocator, version) catch |e| switch (e) {
            error.InvalidVersion => continue,
            else => return e,
        };
        try out.append(allocator, .{
            .name = name,
            .version = version,
            .version_normalized = normalized,
            .kind = kind,
            .origin = .vcs,
            .raw = .{ .object = obj },
        });
    }

    return out.toOwnedSlice(allocator);
}

/// The commit's author date, in the format the lock records.
///
/// Composer's `time`. For GitHub it comes from the API; here it comes from the
/// mirror for a generic host, and from a sha-keyed cache file for GitHub, where
/// there is no mirror to ask. A missing time is omitted rather than guessed:
/// the lock's own key order puts `time` last and Composer skips it when the
/// driver has none.
fn commitTime(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    cache_dir: []const u8,
    repo: Repo,
    sha: []const u8,
) ?[]const u8 {
    if (repo.provider == .hg) {
        const dir = hg.mirror(allocator, io, env, cache_dir, repo.url) catch return null;
        return hg.changeDate(allocator, io, env, dir, sha);
    }
    if (repo.provider == .svn) {
        return svn.changeDate(allocator, io, env, repo.url, sha);
    }

    if (repo.provider == .hg) {
        const dir = hg.mirror(allocator, io, env, cache_dir, repo.url) catch return null;
        return hg.changeDate(allocator, io, env, dir, sha);
    }
    if (repo.provider == .svn) {
        // One `svn info` against the revision the identifier already names.
        return svn.changeDate(allocator, io, env, repo.url, sha);
    }

    if (repo.provider == .github) {
        // No mirror exists for GitHub — that is the whole point of its fast
        // path — and the commit date is not in the raw composer.json. Composer
        // gets it from the API; this deliberately does not, so the field is
        // omitted rather than fetched at the cost of the rate limit the fast
        // path exists to avoid.
        return null;
    }

    const url = repo.gitUrl(allocator) catch return null;
    const dir = git.mirror(allocator, io, env, cache_dir, url) catch return null;
    // `%at` — the AUTHOR timestamp, as a unix epoch, which is what Composer's
    // GitDriver reads (`rev-list -n1 --format=%at`). The committer date is a
    // different number on any commit that was rebased or cherry-picked, and
    // picking the wrong one puts a lock one rewrite out of step with Composer's
    // for no visible reason.
    const out = git.run(allocator, io, env, &.{
        "git", "--git-dir", dir, "log", "-1", "--format=%at", sha,
    }) catch return null;
    const epoch = std.fmt.parseInt(i64, std.mem.trim(u8, out, " \t\r\n"), 10) catch return null;
    return util.utcRfc3339(allocator, epoch) catch null;
}

fn sourceOf(allocator: std.mem.Allocator, repo: Repo, sha: []const u8) !std.json.ObjectMap {
    var o: std.json.ObjectMap = .empty;
    // The type is what tells `install` which tool to reach for. Recording
    // `git` for a Mercurial package would produce a lock that resolves and then
    // fails to install with an error about a git remote that never existed.
    try o.put(allocator, "type", .{ .string = switch (repo.provider) {
        .github, .generic => "git",
        .hg => "hg",
        .svn => "svn",
    } });
    // `sourceUrl`, not `gitUrl`: `config.gitlab-protocol` decides which of a
    // GitLab project's two clone URLs the LOCK records, and the lock is read on
    // machines other than this one.
    try o.put(allocator, "url", .{ .string = switch (repo.provider) {
        .github, .generic => try repo.sourceUrl(allocator),
        .hg, .svn => repo.url,
    } });
    try o.put(allocator, "reference", .{ .string = sha });
    return o;
}

/// The dist Composer records for a GitHub package.
///
/// `api.github.com/.../zipball/<sha>` is what ends up in a lock, and it is what
/// this records so the two agree. Fetching it costs no API quota: it answers
/// with a 302 to codeload, and only the redirect target carries the bytes.
fn distOf(allocator: std.mem.Allocator, repo: Repo, sha: []const u8) !std.json.ObjectMap {
    // `api.github.com` is public github.com, so this is only ever built for a
    // repository there — the same guarantee `manifestAt` relies on. A GitHub
    // Enterprise package records no dist at all and is installed from its
    // mirror with `git archive`; Composer would record
    // `https://<host>/api/v3/repos/<o>/<r>/zipball/<sha>`, which is a declared
    // difference in the lock's bytes and not a difference in what is installed.
    std.debug.assert(std.mem.eql(u8, repo.origin, "github.com"));

    var o: std.json.ObjectMap = .empty;
    try o.put(allocator, "type", .{ .string = "zip" });
    try o.put(allocator, "url", .{ .string = try std.fmt.allocPrint(
        allocator,
        "https://api.github.com/repos/{s}/{s}/zipball/{s}",
        .{ repo.owner, repo.name, sha },
    ) });
    try o.put(allocator, "reference", .{ .string = sha });
    // GitHub does not publish a checksum for a generated zipball, and Composer
    // records the field empty rather than omitting it.
    try o.put(allocator, "shasum", .{ .string = "" });
    return o;
}

/// Read every declared repository, in parallel, into one candidate list.
///
/// Eager rather than on-demand, because a lookup for `acme/thing` cannot know
/// which of 34 repositories publishes it without asking them — and asking one
/// at a time is the serial wait this package exists to remove. Composer has the
/// same problem and solves it the same way; the difference is what each query
/// costs.
///
/// A repository that cannot be read is SKIPPED and counted, not fatal: one
/// unreachable mirror in a list of thirty-four should not fail a resolve that
/// never needed it.
pub fn prime(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    cache_dir: []const u8,
    repos: []const Repo,
    workers: usize,
) Primed {
    if (repos.len == 0) return .{ .candidates = &.{}, .failed = 0 };

    const results = allocator.alloc([]const packagist.Candidate, repos.len) catch
        return .{ .candidates = &.{}, .failed = repos.len };
    for (results) |*r| r.* = &.{};

    const notes = allocator.alloc(?CredentialNote, repos.len) catch
        return .{ .candidates = &.{}, .failed = repos.len };
    for (notes) |*n| n.* = null;

    var shared: Shared = .{
        .io = io,
        .env = env,
        .cache_dir = cache_dir,
        .repos = repos,
        .results = results,
        .notes = notes,
        .next = .init(0),
        .failed = .init(0),
    };

    const n = @min(@max(workers, 1), repos.len);
    if (n == 1) {
        primeWork(&shared);
    } else {
        var threads: [fetch.max_workers]std.Thread = undefined;
        var started: usize = 0;
        while (started < n - 1 and started < fetch.max_workers) : (started += 1) {
            threads[started] = std.Thread.spawn(.{}, primeWork, .{&shared}) catch break;
        }
        primeWork(&shared);
        for (threads[0..started]) |t| t.join();
    }

    var all: std.ArrayList(packagist.Candidate) = .empty;
    for (results) |list| {
        all.appendSlice(allocator, list) catch continue;
    }

    var creds: std.ArrayList(CredentialNote) = .empty;
    for (notes) |note| {
        if (note) |one| creds.append(allocator, one) catch continue;
    }

    return .{
        .candidates = all.toOwnedSlice(allocator) catch &.{},
        .failed = shared.failed.load(.monotonic),
        .credentials = creds.toOwnedSlice(allocator) catch &.{},
    };
}

pub const Primed = struct {
    candidates: []const packagist.Candidate,
    /// Repositories that could not be read at all.
    failed: usize,
    /// The ones that failed over a CREDENTIAL, and which claim each is.
    ///
    /// Counting them among `failed` and saying no more would collapse three
    /// different claims into one message (R6), and the one this exists for is
    /// the dangerous one: a repository that needed a credential and had none is
    /// a repository whose packages may now be taken from somewhere public
    /// instead (R10, band 1 of R9). The host has to be NAMED, and only the
    /// worker that failed still knows it.
    credentials: []const CredentialNote = &.{},
};

pub const CredentialNote = struct {
    host: []const u8,
    /// `.missing` — the host asked for a credential and nothing was configured.
    /// `.rejected` — something was configured, and the host refused it.
    /// `.not_found_unauthenticated` — the host said the repository is not
    /// there, with nothing configured for it. GitHub answers a private
    /// repository that way on purpose, so this one claim covers two
    /// possibilities and both have to be said out loud.
    claim: enum { missing, rejected, not_found_unauthenticated },
};

const Shared = struct {
    io: Io,
    env: *EnvMap,
    cache_dir: []const u8,
    repos: []const Repo,
    results: [][]const packagist.Candidate,
    notes: []?CredentialNote,
    next: std.atomic.Value(usize),
    failed: std.atomic.Value(usize),
};

fn primeWork(shared: *Shared) void {
    // Each worker owns an arena that outlives the call: the candidates it
    // builds are handed back and read by the solver, so this deliberately does
    // not reset between repositories the way the metadata warmer does.
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    const a = arena.allocator();

    while (true) {
        const i = shared.next.fetchAdd(1, .monotonic);
        if (i >= shared.repos.len) return;

        shared.results[i] = candidates(a, shared.io, shared.env, shared.cache_dir, shared.repos[i]) catch |err| {
            _ = shared.failed.fetchAdd(1, .monotonic);
            // Written to this worker's own slot, so no lock is needed: the
            // index came from the atomic counter and belongs to this thread.
            shared.notes[i] = noteFor(err, shared.repos[i]);
            continue;
        };
    }
}

/// A failure that was about a credential, named by its host.
///
/// Anything else is null: a clone that failed for its own reasons is already
/// counted, and claiming a credential problem for a mistyped URL would send the
/// reader to add a token that was never the issue.
fn noteFor(err: anyerror, repo: Repo) ?CredentialNote {
    const claim: @FieldType(CredentialNote, "claim") = switch (err) {
        git.Error.NoCredentialForHost => .missing,
        git.Error.CredentialRejected => .rejected,
        git.Error.NotFoundUnauthenticated => .not_found_unauthenticated,
        else => return null,
    };
    // The URL's own host, so the name printed is the one to put in auth.json.
    // An scp-like remote (`git@host:o/r.git`) has no scheme for `hostOf` to
    // find, and for a classified host the origin is the same string.
    const host = auth.hostOf(repo.url) orelse
        (if (repo.origin.len > 0) repo.origin else return null);
    return .{ .host = host, .claim = claim };
}

// ── running git ───────────────────────────────────────────────────────────────

fn runGit(allocator: std.mem.Allocator, io: Io, env: *EnvMap, argv: []const []const u8) ![]const u8 {
    var child = std.process.spawn(io, .{
        .argv = argv,
        .environ_map = env,
        .stdin = .ignore,
        .stdout = .pipe,
        // git writes progress and "Cloning into" chatter to stderr; none of it
        // is ours to relay, and a credential prompt would hang the resolve.
        .stderr = .ignore,
    }) catch return Error.LsRemoteFailed;

    var out: std.ArrayList(u8) = .empty;
    if (child.stdout) |f| {
        var buf: [8192]u8 = undefined;
        var reader = f.reader(io, &buf);
        while (true) {
            const chunk = reader.interface.peekGreedy(1) catch break;
            out.appendSlice(allocator, chunk) catch break;
            reader.interface.toss(chunk.len);
        }
    }

    const term = child.wait(io) catch return Error.LsRemoteFailed;
    switch (term) {
        .exited => |c| if (c != 0) return Error.LsRemoteFailed,
        else => return Error.LsRemoteFailed,
    }
    return out.toOwnedSlice(allocator);
}

// ── tests ─────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "github urls are recognised in every spelling composer accepts" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    for ([_][]const u8{
        "https://github.com/AlfaCode-Team/hkm-kernel",
        "https://github.com/AlfaCode-Team/hkm-kernel/",
        "https://github.com/AlfaCode-Team/hkm-kernel.git",
        "git@github.com:AlfaCode-Team/hkm-kernel.git",
        "ssh://git@github.com/AlfaCode-Team/hkm-kernel",
    }) |url| {
        const r = try parse(a, url);
        try testing.expectEqual(Provider.github, r.provider);
        try testing.expectEqualStrings("AlfaCode-Team", r.owner);
        try testing.expectEqualStrings("hkm-kernel", r.name);
    }

    const other = try parse(a, "https://gitlab.com/x/y");
    try testing.expectEqual(Provider.generic, other.provider);
}

test "a host's kind comes from the config list, not from its name" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    defer hosts = .{};
    hosts = .{ .github_domains = &.{ "github.com", "ghe.acme.example" } };

    // The whole point: a GitHub Enterprise instance is a GitHub instance, and
    // until it is classified as one its packages are read with the wrong
    // driver and authenticated with the wrong scheme.
    const ghe = try parse(a, "https://ghe.acme.example/acme/thing.git");
    try testing.expectEqual(HostClass.github, ghe.class);
    try testing.expectEqualStrings("ghe.acme.example", ghe.origin);
    try testing.expectEqualStrings("acme", ghe.owner);
    try testing.expectEqualStrings("thing", ghe.name);

    // And a host nobody listed stays unclassified rather than being guessed at
    // from a name that looks familiar.
    const lookalike = try parse(a, "https://github.acme.example/acme/thing.git");
    try testing.expectEqual(HostClass.other, lookalike.class);
    try testing.expectEqual(Provider.generic, lookalike.provider);
}

test "the static github path is for github.com and nothing else" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    defer hosts = .{};
    hosts = .{ .github_domains = &.{ "github.com", "ghe.acme.example" } };

    // `raw.githubusercontent.com/<owner>/<repo>/<sha>/composer.json` and
    // `api.github.com/repos/<owner>/<repo>/zipball/<sha>` are URLs on the
    // PUBLIC github.com. Taking them for an Enterprise host would read a
    // private package's manifest, and then its code, from whatever public
    // repository happens to share that owner and name — band 1 of R9.
    const ghe = try parse(a, "https://ghe.acme.example/acme/thing.git");
    try testing.expectEqual(Provider.generic, ghe.provider);

    // Nothing this file builds for that repository names github.com.
    try testing.expect(std.mem.indexOf(u8, try ghe.gitUrl(a), "github.com") == null);
    try testing.expect(std.mem.indexOf(u8, try ghe.sourceUrl(a), "github.com") == null);

    // github.com itself keeps the fast path, and the URL it clones from is
    // built from its own origin.
    const public = try parse(a, "git@github.com:acme/thing.git");
    try testing.expectEqual(Provider.github, public.provider);
    try testing.expectEqualStrings("https://github.com/acme/thing.git", try public.gitUrl(a));
}

test "use-github-api: false sends github.com through the mirror instead" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    defer hosts = .{};
    hosts = .{ .use_github_api = false };

    // Composer honours this by handing the URL to its plain GitDriver, so
    // nothing reaches api.github.com or the static hosts. The repository is
    // still a GitHub repository; only the way it is read changes.
    const repo = try parse(a, "https://github.com/acme/thing.git");
    try testing.expectEqual(HostClass.github, repo.class);
    try testing.expectEqual(Provider.generic, repo.provider);

    // And the clone URL is the one the project declared, not a rebuilt one.
    try testing.expectEqualStrings("https://github.com/acme/thing.git", try repo.gitUrl(a));

    // The lock records that same URL as the source, exactly as Composer's
    // GitDriver does.
    const source = try sourceOf(a, repo, "deadbeef");
    try testing.expectEqualStrings("https://github.com/acme/thing.git", source.get("url").?.string);
    try testing.expectEqualStrings("git", source.get("type").?.string);
}

test "a token configured for a host is also a statement about what it is" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    defer hosts = .{};
    const saved = git.credentials;
    defer git.credentials = saved;

    // Composer's `implicit-due-to-auth`: a `github-oauth` entry for a host
    // that no list names ADDS it to `github-domains`. Verified against 2.11.2
    // with `composer config --source github-domains`.
    var creds = [_]auth.Credential{
        .{ .host = "ghe.acme.example", .scheme = .github_token, .username = "ghp_x", .implies = .github },
        .{ .host = "forge.acme.example", .scheme = .basic, .username = "u", .password = "t", .implies = .forgejo },
        .{ .host = "repo.acme.example", .scheme = .basic, .username = "u", .password = "p" },
    };
    git.credentials = .{ .credentials = &creds };
    hosts = .{};

    try testing.expectEqual(HostClass.github, (try parse(a, "https://ghe.acme.example/o/r.git")).class);
    try testing.expectEqual(HostClass.forgejo, (try parse(a, "https://forge.acme.example/o/r.git")).class);

    // A username and a password say nothing about what software answers, so
    // that host is not classified — and must not be, or its packages would be
    // read with a driver nobody asked for.
    try testing.expectEqual(HostClass.other, (try parse(a, "https://repo.acme.example/o/r.git")).class);

    // Still not the static path: it is a GitHub instance, not github.com.
    try testing.expectEqual(Provider.generic, (try parse(a, "https://ghe.acme.example/o/r.git")).provider);
}

test "a gitlab origin may carry a port or a path prefix, and the namespace nests" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    defer hosts = .{};
    hosts = .{ .gitlab_domains = &.{
        "gitlab.com",
        "gl.acme.example:8443",
        "code.acme.example/gitlab",
    } };

    // GitLab subgroups nest, so the namespace is everything between the origin
    // and the last segment — `determineOrigin` plus `implode('/', $urlParts)`.
    const nested = try parse(a, "https://gitlab.com/group/sub/thing.git");
    try testing.expectEqual(HostClass.gitlab, nested.class);
    try testing.expectEqualStrings("gitlab.com", nested.origin);
    try testing.expectEqualStrings("group/sub", nested.owner);
    try testing.expectEqualStrings("thing", nested.name);

    const ported = try parse(a, "https://gl.acme.example:8443/group/thing.git");
    try testing.expectEqual(HostClass.gitlab, ported.class);
    try testing.expectEqualStrings("gl.acme.example:8443", ported.origin);
    try testing.expectEqualStrings("group", ported.owner);

    // An instance mounted under a path: the origin swallows leading segments
    // until it matches something configured.
    const prefixed = try parse(a, "https://code.acme.example/gitlab/group/thing.git");
    try testing.expectEqual(HostClass.gitlab, prefixed.class);
    try testing.expectEqualStrings("code.acme.example/gitlab", prefixed.origin);
    try testing.expectEqualStrings("group", prefixed.owner);
    try testing.expectEqualStrings("thing", prefixed.name);
}

test "gitlab-protocol decides the clone url the lock records" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    defer hosts = .{};

    // Unset. Composer asks the API and records ssh for a private project and
    // http for a public one; there is no API call here to ask with, and a
    // guess would write exactly the lock this is meant to prevent — so the
    // declared URL stands.
    hosts = .{};
    const declared = try parse(a, "https://gitlab.com/group/sub/thing.git");
    try testing.expectEqualStrings("https://gitlab.com/group/sub/thing.git", try declared.sourceUrl(a));

    // `git` → `ssh_url_to_repo`, in the scp-like spelling.
    hosts = .{ .gitlab_protocol = .git };
    const ssh = try parse(a, "https://gitlab.com/group/sub/thing.git");
    try testing.expectEqualStrings("git@gitlab.com:group/sub/thing.git", try ssh.sourceUrl(a));

    // An origin with a port cannot be spelled that way, which is why
    // `generateSshUrl` has a second shape.
    hosts = .{ .gitlab_protocol = .git, .gitlab_domains = &.{"gl.acme.example:8443"} };
    const ported = try parse(a, "https://gl.acme.example:8443/group/thing.git");
    try testing.expectEqualStrings("ssh://git@gl.acme.example:8443/group/thing.git", try ported.sourceUrl(a));

    // `http` and `https` are one value to Composer, and the scheme comes from
    // the declared URL so that a plain-http instance is not handed an https URL
    // it does not serve.
    hosts = .{ .gitlab_protocol = .http };
    const over_http = try parse(a, "http://gitlab.com/group/thing.git");
    try testing.expectEqualStrings("http://gitlab.com/group/thing.git", try over_http.sourceUrl(a));
    hosts = .{ .gitlab_protocol = .https };
    const over_https = try parse(a, "https://gitlab.com/group/thing.git");
    try testing.expectEqualStrings("https://gitlab.com/group/thing.git", try over_https.sourceUrl(a));

    // It is a GitLab setting and only a GitLab setting: a GitHub or Forgejo
    // package keeps the URL it was declared with.
    hosts = .{ .gitlab_protocol = .git };
    const forge = try parse(a, "https://codeberg.org/acme/thing.git");
    try testing.expectEqual(HostClass.forgejo, forge.class);
    try testing.expectEqualStrings("https://codeberg.org/acme/thing.git", try forge.sourceUrl(a));
}

test "codeberg.org is a forgejo host, and the list replaces rather than adds" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    defer hosts = .{};

    hosts = .{};
    const default_host = try parse(a, "https://codeberg.org/acme/thing.git");
    try testing.expectEqual(HostClass.forgejo, default_host.class);
    try testing.expectEqualStrings("codeberg.org", default_host.origin);
    // Read over its own git remote: there is no Forgejo API driver here, and
    // the mirror is the one path every host answers.
    try testing.expectEqual(Provider.generic, default_host.provider);

    // Composer's `forgejo-domains` is absent from `Config::merge`'s union list,
    // so a project that sets it loses codeberg.org. That asymmetry is
    // Composer's, and `settings.zig` reproduces it; here it only has to not be
    // second-guessed.
    hosts = .{ .forgejo_domains = &.{"forge.acme.example"} };
    try testing.expectEqual(HostClass.other, (try parse(a, "https://codeberg.org/acme/thing.git")).class);
    try testing.expectEqual(HostClass.forgejo, (try parse(a, "https://forge.acme.example/acme/thing.git")).class);
}

test "a repository that failed for want of a credential says so, by host" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    defer hosts = .{};
    hosts = .{ .github_domains = &.{ "github.com", "ghe.acme.example" } };
    const repo = try parse(a, "https://ghe.acme.example/acme/thing.git");

    // The claim that matters: nothing was configured, so this repository was
    // not read — and a package it alone publishes must not be quietly taken
    // from somewhere public instead.
    const missing = noteFor(git.Error.NoCredentialForHost, repo).?;
    try testing.expectEqualStrings("ghe.acme.example", missing.host);
    try testing.expectEqual(@as(@FieldType(CredentialNote, "claim"), .missing), missing.claim);

    // A different claim, and a different thing for the reader to do about it.
    const rejected = noteFor(git.Error.CredentialRejected, repo).?;
    try testing.expectEqual(@as(@FieldType(CredentialNote, "claim"), .rejected), rejected.claim);

    // The third claim, which is the one github.com produces: not found, and
    // nothing configured, so it may be private or it may be gone.
    try testing.expectEqual(
        @as(@FieldType(CredentialNote, "claim"), .not_found_unauthenticated),
        noteFor(git.Error.NotFoundUnauthenticated, repo).?.claim,
    );

    // And a clone that broke for its own reasons is not reported as any of them.
    try testing.expect(noteFor(git.Error.GitFailed, repo) == null);
    try testing.expect(noteFor(Error.LsRemoteFailed, repo) == null);

    // An scp-like remote has no scheme for `hostOf`, and falls back to the
    // origin the classification already established.
    const scp = try parse(a, "git@ghe.acme.example:acme/thing.git");
    try testing.expectEqualStrings("ghe.acme.example", noteFor(git.Error.NoCredentialForHost, scp).?.host);
}

test "a numeric branch is a version range, a named one is a dev version" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The distinction that decides whether `^1.0` matches a maintenance branch.
    try testing.expectEqualStrings("1.0.x-dev", (try versionOf(a, .{ .name = "1.0", .sha = "", .kind = .branch })).?);
    try testing.expectEqualStrings("2.x-dev", (try versionOf(a, .{ .name = "v2", .sha = "", .kind = .branch })).?);
    try testing.expectEqualStrings("3.4.x-dev", (try versionOf(a, .{ .name = "3.4.x", .sha = "", .kind = .branch })).?);

    try testing.expectEqualStrings("dev-master", (try versionOf(a, .{ .name = "master", .sha = "", .kind = .branch })).?);
    try testing.expectEqualStrings("dev-main", (try versionOf(a, .{ .name = "main", .sha = "", .kind = .branch })).?);
    try testing.expectEqualStrings(
        "dev-feature/x",
        (try versionOf(a, .{ .name = "feature/x", .sha = "", .kind = .branch })).?,
    );
}

test "a tag keeps its own spelling, and a non-version tag is skipped" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // `v1.2.3` stays `v1.2.3`: the lock records the tag as written, and the
    // normaliser strips the v when comparing.
    try testing.expectEqualStrings("v1.2.3", (try versionOf(a, .{ .name = "v1.2.3", .sha = "", .kind = .tag })).?);
    try testing.expectEqualStrings("1.2.3", (try versionOf(a, .{ .name = "1.2.3", .sha = "", .kind = .tag })).?);

    // A release name that is not a version at all.
    try testing.expect((try versionOf(a, .{ .name = "latest", .sha = "", .kind = .tag })) == null);
    try testing.expect((try versionOf(a, .{ .name = "nightly", .sha = "", .kind = .tag })) == null);
}

test "an annotated tag resolves to its COMMIT, not the tag object" {
    // The defect this exists to prevent, from a real repository: `0.1.4` is an
    // annotated tag, so `refs/tags/0.1.4` is a tag OBJECT with no tree and
    // `refs/tags/0.1.4^{}` is the commit. Recording the former makes
    // `raw/<sha>/composer.json` a 404 and the version vanishes from the pool —
    // silently, because a package with no manifest is simply skipped.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const sample =
        "6da4780659be5be40f9b955a1e04a6d4807202fd\trefs/tags/0.1.4\n" ++
        "97cf256a96219f7bbac436b71f850784c94f929b\trefs/tags/0.1.4^{}\n" ++
        "b1d214da5e78352b7b797c98c3384a9e5907d466\trefs/tags/0.1.3\n" ++
        "2e02a761b4f5cf897dd4cc7f8036ae4fe0346c90\trefs/heads/master\n";

    const parsed = try parseRefs(a, sample);

    // One entry for 0.1.4, not two, and it carries the commit.
    var seen: usize = 0;
    for (parsed) |r| {
        if (r.kind == .tag and std.mem.eql(u8, r.name, "0.1.4")) {
            seen += 1;
            try testing.expectEqualStrings("97cf256a96219f7bbac436b71f850784c94f929b", r.sha);
        }
    }
    try testing.expectEqual(@as(usize, 1), seen);
    try testing.expectEqual(@as(usize, 3), parsed.len);
}

test "a lightweight tag keeps its own sha, and the peeled entry may come first" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Peeled line BEFORE the plain one — the order is the server's choice.
    const reversed =
        "97cf256a\trefs/tags/1.0.0^{}\n" ++
        "6da47806\trefs/tags/1.0.0\n" ++
        "aaaa1111\trefs/tags/2.0.0\n";

    const parsed = try parseRefs(a, reversed);
    try testing.expectEqual(@as(usize, 2), parsed.len);
    for (parsed) |r| {
        if (std.mem.eql(u8, r.name, "1.0.0")) try testing.expectEqualStrings("97cf256a", r.sha);
        if (std.mem.eql(u8, r.name, "2.0.0")) try testing.expectEqualStrings("aaaa1111", r.sha);
    }
}

test "ls-remote output is parsed into tags and branches" {
    // The shape `git ls-remote --heads --tags --refs` prints.
    const sample =
        "9f1c4b2\trefs/heads/main\n" ++
        "aa11bb2\trefs/heads/1.0\n" ++
        "cc33dd4\trefs/tags/v1.0.0\n";

    var count_tags: usize = 0;
    var count_branches: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, sample, '\n');
    while (lines.next()) |line| {
        const tab = std.mem.indexOfScalar(u8, line, '\t').?;
        const full = line[tab + 1 ..];
        if (std.mem.startsWith(u8, full, "refs/tags/")) count_tags += 1;
        if (std.mem.startsWith(u8, full, "refs/heads/")) count_branches += 1;
    }
    try testing.expectEqual(@as(usize, 1), count_tags);
    try testing.expectEqual(@as(usize, 2), count_branches);
}

test "a commit timestamp is spelled as the lock spells it, in UTC" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The value in the lock this was checked against, and the epoch git
    // reported for the same commit.
    try testing.expectEqualStrings("2026-09-07T08:08:39+00:00", try util.utcRfc3339(a, 1788768519));

    // A round number, a leap day, and the epoch itself.
    try testing.expectEqualStrings("1970-01-01T00:00:00+00:00", try util.utcRfc3339(a, 0));
    try testing.expectEqualStrings("2024-02-29T12:34:56+00:00", try util.utcRfc3339(a, 1709210096));
    try testing.expectEqualStrings("2000-01-01T00:00:00+00:00", try util.utcRfc3339(a, 946684800));
}
