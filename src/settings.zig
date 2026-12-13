//! `config` — the block Composer reads before it does anything else.
//!
//! Composer's `Config` object is assembled from four layers, and reading only
//! the project's own `composer.json` gets three of them wrong:
//!
//!     1. defaults
//!     2. `$COMPOSER_HOME/config.json`   the machine's own settings
//!     3. the project's `composer.json`  `config` block
//!     4. `COMPOSER_*` environment variables
//!
//! Later layers win, per key — a project setting `optimize-autoloader` does not
//! discard the machine's `cafile`. That per-KEY merge is the whole reason this
//! file exists rather than a `?[]const u8` per setting hung off `Manifest`: a
//! global config.json is where an operator puts the CA bundle, the process
//! timeout and the preferred install method for every project on the machine,
//! and a package manager that silently ignores it is one that behaves
//! differently from the tool it replaces on exactly the machines that were
//! configured most carefully.
//!
//! ## What is here, and what is not
//!
//! Every key with a CONSUMER is exposed as a named accessor with Composer's own
//! default. Keys that describe behaviour this package does not have are read by
//! `raw()` and reported by `hkm ppkg config --list`, but nothing acts on them —
//! and `compat` names the ones whose absence changes an outcome, rather than
//! letting a project discover it.
//!
//! Layer 1 lives in the accessor defaults rather than in a table, so that the
//! default and the key that overrides it are one line apart and cannot drift.

const std = @import("std");
const rootfile = @import("rootfile.zig");
const manifest = @import("manifest.zig");
const auth = @import("auth.zig");
const util = @import("util.zig");
const fetch = @import("fetch.zig");
const vcs = @import("vcs.zig");
const svn = @import("svn.zig");

const Io = std.Io;
const Dir = std.Io.Dir;
const EnvMap = std.process.Environ.Map;

/// How a package should be obtained — `config.preferred-install`.
pub const Preference = enum {
    /// A downloadable archive: fast, and what a deployment wants.
    dist,
    /// A working copy with its VCS metadata: what a contributor wants.
    source,
    /// Composer's default — dist for a tagged release, source for a branch.
    auto,
};

/// `config.bin-compat` — which launcher shapes to write into `vendor/bin`.
pub const BinCompat = enum {
    /// Unix launchers on Unix, plus `.bat` on Windows. Composer's default.
    auto,
    /// Both shapes everywhere — for a tree shared between Windows and WSL.
    full,
    /// A PHP proxy rather than a symlink, on every platform.
    proxy,
    /// A plain symlink. Fails on Windows without developer mode.
    symlink,
};

/// `config.audit.abandoned` — what an abandoned package does to `audit`.
pub const Abandoned = enum { ignore, report, fail };

/// Composer's `Config::$defaultConfig` for the three host lists.
///
/// Read out of `Config.php` rather than from the documentation, and checked
/// with `composer config <key>` on a fixture: `github-domains` and
/// `gitlab-domains` are UNION-merged with these defaults at every layer, while
/// `forgejo-domains` is replaced outright — see `overlayObject`.
const default_github_domains = [_][]const u8{"github.com"};
const default_gitlab_domains = [_][]const u8{"gitlab.com"};
const default_forgejo_domains = [_][]const u8{"codeberg.org"};

/// The config keys whose value is a LIST that accumulates rather than being
/// overwritten when a later layer sets it. Composer special-cases exactly these
/// two in `Config::merge` (`array_unique(array_merge(...))`); `forgejo-domains`
/// is deliberately NOT one of them.
const union_merged_keys = [_][]const u8{ "github-domains", "gitlab-domains" };

pub const Settings = struct {
    /// The merged `config` block. Borrowed from the arena the loader was given.
    merged: std.json.ObjectMap,
    env: ?*EnvMap,
    allocator: std.mem.Allocator,

    // ── raw access ────────────────────────────────────────────────────────────

    /// The merged value for a key, whatever its JSON type.
    pub fn raw(self: Settings, key: []const u8) ?std.json.Value {
        return self.merged.get(key);
    }

    pub fn str(self: Settings, key: []const u8) ?[]const u8 {
        const v = self.merged.get(key) orelse return null;
        return switch (v) {
            .string => |s| if (s.len == 0) null else s,
            else => null,
        };
    }

    /// Composer accepts `true`, `"true"` and `1` for the same setting, because
    /// three different files write it three different ways — an env var is
    /// always a string, and a hand-edited config.json often is.
    pub fn flag(self: Settings, key: []const u8, default: bool) bool {
        const v = self.merged.get(key) orelse return default;
        return truthy(v) orelse default;
    }

    pub fn int(self: Settings, key: []const u8, default: i64) i64 {
        const v = self.merged.get(key) orelse return default;
        return switch (v) {
            .integer => |i| i,
            .float => |f| @intFromFloat(f),
            .string => |s| std.fmt.parseInt(i64, s, 10) catch default,
            else => default,
        };
    }

    // ── the autoloader ────────────────────────────────────────────────────────

    /// `config.optimize-autoloader` — scan psr-4/0 roots into the classmap.
    /// The `-o` flag sets the same thing; a project that has declared it does
    /// not have to pass the flag on every dump.
    pub fn optimizeAutoloader(self: Settings) bool {
        // `classmap-authoritative` implies it: an authoritative classmap that
        // was not built from a scan resolves nothing.
        return self.flag("optimize-autoloader", false) or self.classmapAuthoritative();
    }

    /// `config.classmap-authoritative` — never touch the filesystem on a miss.
    pub fn classmapAuthoritative(self: Settings) bool {
        return self.flag("classmap-authoritative", false);
    }

    /// `config.apcu-autoloader` — memoise class lookups in APCu.
    pub fn apcuAutoloader(self: Settings) bool {
        return self.flag("apcu-autoloader", false);
    }

    /// `config.apcu-autoloader-prefix` — the APCu key prefix.
    ///
    /// Composer generates `bin2hex(random_bytes(10))` when the key is absent.
    /// Returning null here rather than inventing one lets the caller decide,
    /// which matters because a random prefix rewrites `autoload_real.php` on
    /// every single dump.
    pub fn apcuPrefix(self: Settings) ?[]const u8 {
        return self.str("apcu-autoloader-prefix");
    }

    /// `config.prepend-autoloader` — register ahead of other autoloaders.
    pub fn prependAutoloader(self: Settings) bool {
        return self.flag("prepend-autoloader", true);
    }

    /// `config.use-include-path` — also search PHP's own include_path.
    pub fn useIncludePath(self: Settings) bool {
        return self.flag("use-include-path", false);
    }

    /// `config.autoloader-suffix` — pin the generated class-name suffix.
    ///
    /// A project sets this to make a build reproducible: without it the suffix
    /// comes from the lock's content-hash, so any dependency change renames
    /// every generated class.
    pub fn autoloaderSuffix(self: Settings) ?[]const u8 {
        const s = self.str("autoloader-suffix") orelse return null;
        // It is interpolated into a PHP class name. A config file is something
        // anyone can edit, and a suffix with a quote or a brace in it produces
        // a vendor tree that fatals on every request.
        for (s) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '_') return null;
        }
        return s;
    }

    /// `config.strict-psr-autoloader` — default FALSE.
    ///
    /// Composer reads this in `install`, `update` AND `dump-autoload`, and in
    /// each it is `flag || config`, so the key turns the check on exactly as the
    /// `--strict-psr` flag does. The coercion is Composer's own,
    /// `$val !== 'false' && (bool) $val` (Config.php:421), not `flag()`: a
    /// measured `composer config strict-psr-autoloader` reads `"0.0"`, `"FALSE"`
    /// and `"off"` as ON, and `""`, `"0"`, `0`, `null`, `[]` and `{}` as OFF.
    pub fn strictPsrAutoloader(self: Settings) bool {
        const v = self.merged.get("strict-psr-autoloader") orelse return false;
        return composerBool(v);
    }

    // ── installing ────────────────────────────────────────────────────────────

    /// `config.preferred-install` for a specific package.
    ///
    /// Two shapes: a bare string for every package, or an object of
    /// `"vendor/pattern" => "source"`. Composer takes the FIRST matching
    /// pattern in declaration order, so a specific rule must be written above
    /// the `*` that follows it — order matters and is preserved here.
    pub fn preferredInstall(self: Settings, package: []const u8) Preference {
        const v = self.merged.get("preferred-install") orelse return .auto;
        switch (v) {
            .string => |s| return preferenceOf(s),
            .object => |o| {
                var it = o.iterator();
                while (it.next()) |e| {
                    if (globMatch(e.key_ptr.*, package)) {
                        return switch (e.value_ptr.*) {
                            .string => |s| preferenceOf(s),
                            else => .auto,
                        };
                    }
                }
                return .auto;
            },
            else => return .auto,
        }
    }

    /// `config.bin-compat`.
    pub fn binCompat(self: Settings) BinCompat {
        const s = self.str("bin-compat") orelse return .auto;
        if (std.mem.eql(u8, s, "full")) return .full;
        if (std.mem.eql(u8, s, "proxy")) return .proxy;
        if (std.mem.eql(u8, s, "symlink")) return .symlink;
        return .auto;
    }

    /// `config.discard-changes` — overwrite a package whose source was edited.
    ///
    /// Composer's third value, `"stash"`, needs a git working copy to stash
    /// into; it is read as `true` here and `compat` says so, because silently
    /// treating "stash my work" as "keep my work" would strand changes the
    /// operator asked to have moved out of the way.
    pub fn discardChanges(self: Settings) bool {
        const v = self.merged.get("discard-changes") orelse return false;
        if (v == .string and std.mem.eql(u8, v.string, "stash")) return true;
        return truthy(v) orelse false;
    }

    /// `config.lock` — write a composer.lock at all.
    ///
    /// A library that deliberately does not ship a lock sets this false; an
    /// update that writes one anyway adds a file to their repository.
    pub fn writesLock(self: Settings) bool {
        return self.flag("lock", true);
    }

    /// `config.sort-packages` — keep `require` alphabetically ordered.
    pub fn sortPackages(self: Settings) bool {
        return self.flag("sort-packages", false);
    }

    /// `config.platform-check` — `true`, `false` or `"php-only"`.
    pub fn platformCheck(self: Settings) ?[]const u8 {
        const v = self.merged.get("platform-check") orelse return null;
        return switch (v) {
            .string => |s| s,
            .bool => |b| if (b) "true" else "false",
            else => null,
        };
    }

    // ── which host is which ───────────────────────────────────────────────────

    /// `config.github-domains` — every host to be read as GitHub.
    ///
    /// Composer's default is `["github.com"]` and a project ADDS to it rather
    /// than replacing it, so github.com is always present. The list, not the
    /// hostname, is what decides: a GitHub Enterprise instance belongs here,
    /// and until it is classified as GitHub its packages are read with the
    /// wrong driver and authenticated with the wrong scheme — band 1 of R9.
    pub fn githubDomains(self: Settings) []const []const u8 {
        return self.domainList("github-domains", &default_github_domains, true);
    }

    /// `config.gitlab-domains` — every host to be read as GitLab.
    ///
    /// An entry may carry a port (`gl.acme:8443`) or a path prefix
    /// (`gl.acme/gitlab`), both of which Composer matches in
    /// `GitLabDriver::determineOrigin`.
    pub fn gitlabDomains(self: Settings) []const []const u8 {
        return self.domainList("gitlab-domains", &default_gitlab_domains, true);
    }

    /// `config.forgejo-domains` — every host to be read as Forgejo. New in 2.11.
    ///
    /// Note the asymmetry, which is Composer's and not a slip here: this key is
    /// absent from `Config::merge`'s union list, so a project that sets it
    /// REPLACES the default and loses `codeberg.org`. Verified with
    /// `composer config forgejo-domains` on a fixture that sets it in both the
    /// home config and the project.
    pub fn forgejoDomains(self: Settings) []const []const u8 {
        return self.domainList("forgejo-domains", &default_forgejo_domains, false);
    }

    /// `config.gitlab-protocol` — `git`, `http` or `https`; null when unset.
    ///
    /// This one writes itself into `composer.lock`: it decides the `source.url`
    /// of every GitLab package, so a wrong answer here produces a lock that
    /// resolves on this machine and cannot be cloned on the next one.
    ///
    /// An unrecognised value is null rather than a guess. Composer throws
    /// (`gitlab-protocol must be one of git, http.`); an accessor cannot, and
    /// treating `ssh` — a plausible spelling that Composer rejects — as `git`
    /// would be inventing a Composer behaviour.
    pub fn gitlabProtocol(self: Settings) ?vcs.GitlabProtocol {
        const s = self.str("gitlab-protocol") orelse return null;
        if (std.mem.eql(u8, s, "git")) return .git;
        if (std.mem.eql(u8, s, "http")) return .http;
        if (std.mem.eql(u8, s, "https")) return .https;
        return null;
    }

    /// `config.use-github-api` — may GitHub's own endpoints be used at all?
    ///
    /// `false` is an instruction to go through git instead, and Composer obeys
    /// it by handing the URL to its plain `GitDriver`. It is the setting a
    /// project uses when the API is blocked by a proxy, or when it wants no
    /// traffic to `api.github.com` on principle, so ignoring it sends requests
    /// somewhere the project has forbidden.
    ///
    /// There is no `COMPOSER_USE_GITHUB_API`: in `Config::get` this key is in
    /// the group that reads no environment variable at all.
    pub fn useGithubApi(self: Settings) bool {
        return self.flag("use-github-api", true);
    }

    /// Everything the VCS layer needs to decide what a host is.
    ///
    /// The lists BORROW from this settings object's allocator, which is the
    /// command's arena — the same lifetime `fetch.applySettings` already
    /// requires of `cafile` and the cache directory, and the reason both are
    /// pushed from one place at the top of a command rather than rebuilt.
    pub fn hostPolicy(self: Settings) vcs.HostPolicy {
        return .{
            .github_domains = self.githubDomains(),
            .gitlab_domains = self.gitlabDomains(),
            .forgejo_domains = self.forgejoDomains(),
            .gitlab_protocol = self.gitlabProtocol(),
            .use_github_api = self.useGithubApi(),
        };
    }

    /// A list-of-hosts key, with Composer's default and its merge rule.
    ///
    /// `with_default` is the difference between `github-domains` (the default
    /// is always in the list) and `forgejo-domains` (a project replaces it).
    fn domainList(
        self: Settings,
        key: []const u8,
        default: []const []const u8,
        with_default: bool,
    ) []const []const u8 {
        const v = self.merged.get(key) orelse return default;
        const items = switch (v) {
            .array => |arr| arr.items,
            else => return default,
        };

        var out: std.ArrayList([]const u8) = .empty;
        if (with_default) {
            for (default) |d| out.append(self.allocator, d) catch return default;
        }
        for (items) |item| {
            const s = switch (item) {
                .string => |str_val| str_val,
                else => continue,
            };
            if (s.len == 0) continue;
            // Kept verbatim, so that `config --list` shows what was written.
            // Composer compares a lower-cased host against this list as it
            // stands (`in_array(strtolower($originUrl), $config->get(...))`),
            // which means an entry spelled `GHE.Acme` classifies nothing there;
            // `vcs.listed` compares case-insensitively instead. That is a
            // DIVERGENCE, in the direction of honouring what the operator
            // plainly meant, and it cannot move code between origins: the only
            // host it can add to a list is the one the operator named, and
            // every URL this package builds for a classified host is built from
            // that host.
            const host = s;
            // `array_unique`: a host named twice is one host.
            var seen = false;
            for (out.items) |existing| {
                if (std.mem.eql(u8, existing, host)) seen = true;
            }
            if (!seen) out.append(self.allocator, host) catch return default;
        }
        if (out.items.len == 0) return &.{};
        return out.toOwnedSlice(self.allocator) catch default;
    }

    // ── the network ───────────────────────────────────────────────────────────

    /// `config.secure-svn-domains` — the hosts an `svn://` URL may name.
    ///
    /// Composer's default is the EMPTY list and `Config::prohibitUrlByConfig`
    /// refuses every other `svn://` host while `secure-http` is on, so this is
    /// the one host list whose default admits nothing. No union merge: it is
    /// not in `Config::merge`'s special-cased pair, so a project that sets it
    /// replaces the machine's.
    pub fn secureSvnDomains(self: Settings) []const []const u8 {
        return self.domainList("secure-svn-domains", &.{}, false);
    }

    /// `config.secure-http` — refuse plain HTTP.
    ///
    /// ON by default, which is Composer's default and the only safe one: a
    /// package downloaded over http is a package any host on the path may
    /// replace, and this one is about to be executed.
    pub fn secureHttp(self: Settings) bool {
        return self.flag("secure-http", true);
    }

    /// `config.disable-tls` — do not verify certificates, or use TLS at all.
    pub fn disableTls(self: Settings) bool {
        return self.flag("disable-tls", false);
    }

    /// `config.cafile` — the CA bundle to verify against.
    pub fn cafile(self: Settings) ?[]const u8 {
        return self.str("cafile");
    }

    /// `config.capath` — a directory of CA certificates.
    pub fn capath(self: Settings) ?[]const u8 {
        return self.str("capath");
    }

    /// `config.process-timeout` — seconds a spawned command may run.
    ///
    /// Applies to scripts and to the VCS tools: a `git clone` of a large
    /// repository over a slow link is the case this exists for, and a project
    /// that raised it did so because the default was not enough.
    pub fn processTimeout(self: Settings) u32 {
        const v = self.int("process-timeout", 300);
        if (v <= 0) return 0; // 0 = no limit, which Composer also allows
        return @intCast(@min(v, std.math.maxInt(u32)));
    }

    /// `config.cache-dir`.
    pub fn cacheDir(self: Settings) ?[]const u8 {
        return self.str("cache-dir");
    }

    // `cache-files-ttl` and `cache-read-only` used to have accessors here. Neither
    // had a caller: nothing garbage-collects this package's cache, and nothing
    // stops it writing. An accessor with no caller is "parsed, not honoured" (R4),
    // so they are gone, and `compat` names both keys as declarations this package
    // does not act on. See `compat.cacheFindings`.

    // ── Composer's own directories ────────────────────────────────────────────

    /// `config.htaccess-protect` — default TRUE.
    ///
    /// Composer's coercion for this key is `$val !== 'false' && (bool) $val`,
    /// which is NOT what `flag()` does and is why this is written out: the
    /// comparison against `'false'` is case-SENSITIVE, so `"FALSE"` is a
    /// non-empty string that casts to true and the protection stays ON. Any
    /// other non-empty string that is not `"0"` is also on.
    pub fn htaccessProtect(self: Settings) bool {
        const v = self.merged.get("htaccess-protect") orelse return true;
        return switch (v) {
            .bool => |b| b,
            .integer => |i| i != 0,
            .float => |f| f != 0,
            .null => false,
            .string => |s| !(s.len == 0 or std.mem.eql(u8, s, "0") or std.mem.eql(u8, s, "false")),
            else => true,
        };
    }

    /// `config.data-dir` — where Composer keeps data that is not a cache.
    ///
    /// Nothing in this package writes there; it is here because
    /// `htaccess-protect` covers it, and a `.htaccess` missing from one of the
    /// three directories is the one that gets served.
    ///
    /// `Factory::getDataDir`: `COMPOSER_HOME` wins outright, then an XDG data
    /// directory, then the home. The XDG branch is narrower here than
    /// Composer's — it keys on `XDG_DATA_HOME` being set rather than on
    /// `useXdg()`, which is true when ANY `XDG_*` variable exists or `/etc/xdg`
    /// is a directory. That divergence is `auth.composerHome`'s already (it
    /// keys on `XDG_CONFIG_HOME`), and the two have to agree or the home and
    /// the data directory disagree about which layout the machine is using.
    pub fn dataDir(self: Settings, home: []const u8) []const u8 {
        if (self.str("data-dir")) |explicit| return explicit;
        const e = self.env orelse return home;
        if (e.get("COMPOSER_HOME")) |v| {
            if (v.len > 0) return util.trimSlash(v);
        }
        if (e.get("XDG_DATA_HOME")) |xdg| {
            if (xdg.len > 0) {
                return std.fs.path.join(self.allocator, &.{ util.trimSlash(xdg), "composer" }) catch home;
            }
        }
        return home;
    }

    /// Write `Deny from all` into each directory, unless one is there already.
    ///
    /// `Factory::createConfig` does this on EVERY command, for the home, the
    /// cache and the data directory — not for `vendor/`, which is a common
    /// misreading of the setting's name. A vendor tree under a document root is
    /// the project's problem; Composer's own three directories hold downloaded
    /// archives and credentials, and an Apache server with no deny rule hands
    /// them out.
    ///
    /// Silent and best-effort, exactly as Composer's `Silencer::call` pair is:
    /// a read-only home directory is not a reason to refuse an install. The
    /// file is `Deny from all` with NO trailing newline — recorded with `xxd`
    /// against composer 2.11.2, because a trailing byte would be a difference
    /// in a diffed tree.
    pub fn writeHtaccessProtection(self: Settings, io: Io, dirs: []const []const u8) void {
        if (!self.htaccessProtect()) return;
        for (dirs) |dir| {
            if (dir.len == 0) continue;
            const path = std.fs.path.join(self.allocator, &.{ dir, ".htaccess" }) catch continue;
            if (util.fileExists(io, path)) continue;
            Dir.cwd().createDirPath(io, dir) catch continue;
            Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "Deny from all" }) catch {};
        }
    }

    // ── archives ──────────────────────────────────────────────────────────────

    /// `config.archive-format` — the default for `archive`.
    pub fn archiveFormat(self: Settings) []const u8 {
        return self.str("archive-format") orelse "tar";
    }

    /// `config.archive-dir` — where `archive` writes by default.
    pub fn archiveDir(self: Settings) []const u8 {
        return self.str("archive-dir") orelse ".";
    }

    // ── audit ─────────────────────────────────────────────────────────────────

    /// Push the transport settings into the download layer, and the host
    /// classification into the VCS layer.
    ///
    /// Called once per command, right after loading. These are process-wide
    /// facts about how this machine talks to the network — which CA bundle,
    /// whether plain HTTP is allowed, which hosts are GitHub — and both the
    /// download path and the repository readers are reached from a worker pool
    /// whose functions take a fixed context, so they cannot be threaded through
    /// as parameters.
    ///
    /// The host policy has to land BEFORE any repository URL is parsed: it is
    /// what decides whether a URL is read over GitHub's static endpoints, over
    /// a bare mirror, or not at all. Both callers (`resolve.command`,
    /// `install.run`) already call this before they touch `vcs.parseAs`.
    pub fn applyTransport(self: Settings) void {
        fetch.applySettings(
            self.secureHttp(),
            self.cafile(),
            self.capath(),
            self.disableTls(),
            self.cacheDir(),
            self.processTimeout(),
        );
        vcs.hosts = self.hostPolicy();
        // Subversion's own allow-list. It has to land with the rest of the
        // transport settings rather than at the point a repository is read:
        // an install from a lock never reads the repository list, and that is
        // exactly the path a plaintext `svn://` URL would otherwise take
        // unchecked.
        svn.secure_svn_domains = self.secureSvnDomains();
    }

    /// `config.audit.abandoned`.
    pub fn auditAbandoned(self: Settings) Abandoned {
        const v = self.merged.get("audit") orelse return .report;
        if (v != .object) return .report;
        const a = v.object.get("abandoned") orelse return .report;
        if (a != .string) return .report;
        if (std.mem.eql(u8, a.string, "ignore")) return .ignore;
        if (std.mem.eql(u8, a.string, "fail")) return .fail;
        return .report;
    }
};

/// Read and merge every layer for the project at `root_dir`.
///
/// `allocator` should be an arena — the returned settings borrow from the
/// parsed JSON of both files.
pub fn load(
    allocator: std.mem.Allocator,
    io: Io,
    env: ?*EnvMap,
    root_dir: []const u8,
) Settings {
    var merged: std.json.ObjectMap = .empty;

    // 2. the machine's own settings
    if (auth.composerHome(allocator, env)) |home| {
        const path = std.fs.path.join(allocator, &.{ home, "config.json" }) catch null;
        if (path) |p| overlayFile(allocator, io, &merged, p);
    }

    // 3. the project
    const project = rootfile.manifestPath(allocator, env, root_dir) catch null;
    if (project) |p| overlayFile(allocator, io, &merged, p);

    // 4. the environment
    overlayEnv(allocator, env, &merged);

    return .{ .merged = merged, .env = env, .allocator = allocator };
}

/// Settings for a caller that has nothing to read — tests, and the paths that
/// operate on a manifest they were handed rather than a directory.
pub fn empty(allocator: std.mem.Allocator) Settings {
    return .{ .merged = .empty, .env = null, .allocator = allocator };
}

/// Merge an already-parsed manifest's `config` block. For callers holding a
/// `Manifest` and no directory.
pub fn fromManifest(allocator: std.mem.Allocator, m: manifest.Manifest) Settings {
    var merged: std.json.ObjectMap = .empty;
    if (m.config_raw) |obj| overlayObject(allocator, &merged, obj);
    return .{ .merged = merged, .env = null, .allocator = allocator };
}

fn overlayFile(allocator: std.mem.Allocator, io: Io, into: *std.json.ObjectMap, path: []const u8) void {
    const body = Dir.cwd().readFileAlloc(io, path, allocator, .limited(16 * 1024 * 1024)) catch return;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, body, .{}) catch return;
    if (parsed != .object) return;
    const cfg = parsed.object.get("config") orelse return;
    if (cfg != .object) return;
    overlayObject(allocator, into, cfg.object);
}

fn overlayObject(allocator: std.mem.Allocator, into: *std.json.ObjectMap, from: std.json.ObjectMap) void {
    var it = from.iterator();
    while (it.next()) |e| {
        // Two keys ACCUMULATE instead of being replaced, and the difference is
        // visible: a machine whose config.json names its GitHub Enterprise host
        // keeps that classification when a project also names one of its own.
        // Composer does this in `Config::merge` for exactly `github-domains`
        // and `gitlab-domains`, and nothing else — `forgejo-domains` falls
        // through to plain replacement, which was checked rather than assumed
        // (`composer config forgejo-domains` prints only the project's list).
        if (isUnionMerged(e.key_ptr.*)) {
            if (unionOf(allocator, into.get(e.key_ptr.*), e.value_ptr.*)) |merged| {
                into.put(allocator, e.key_ptr.*, merged) catch return;
                continue;
            }
        }
        into.put(allocator, e.key_ptr.*, e.value_ptr.*) catch return;
    }
}

fn isUnionMerged(key: []const u8) bool {
    for (union_merged_keys) |k| {
        if (std.mem.eql(u8, k, key)) return true;
    }
    return false;
}

/// `array_unique(array_merge($existing, $new))`, for a list of strings.
///
/// Null when there is nothing to merge — no earlier value, or either side is
/// not an array — so the caller falls back to plain replacement and a
/// mis-typed value behaves exactly as it did before.
fn unionOf(
    allocator: std.mem.Allocator,
    existing: ?std.json.Value,
    incoming: std.json.Value,
) ?std.json.Value {
    const prev = existing orelse return null;
    if (prev != .array or incoming != .array) return null;

    var out: std.json.Array = .init(allocator);
    for ([_][]const std.json.Value{ prev.array.items, incoming.array.items }) |side| {
        for (side) |item| {
            if (item != .string) continue;
            var seen = false;
            for (out.items) |kept| {
                if (kept == .string and std.mem.eql(u8, kept.string, item.string)) seen = true;
            }
            if (!seen) out.append(item) catch return null;
        }
    }
    return .{ .array = out };
}

/// The `COMPOSER_*` variables that override a config key.
///
/// Composer reads these in `Factory::createConfig`, and they are the layer a
/// CI job uses — a container sets `COMPOSER_PROCESS_TIMEOUT` rather than
/// editing a file it does not own.
const env_keys = [_]struct { []const u8, []const u8 }{
    .{ "COMPOSER_CACHE_DIR", "cache-dir" },
    .{ "COMPOSER_PROCESS_TIMEOUT", "process-timeout" },
    .{ "COMPOSER_DISCARD_CHANGES", "discard-changes" },
    .{ "COMPOSER_PREFER_STABLE", "prefer-stable" },
    .{ "COMPOSER_PREFER_LOWEST", "prefer-lowest" },
    .{ "COMPOSER_HTACCESS_PROTECT", "htaccess-protect" },
    .{ "COMPOSER_CAFILE", "cafile" },
    .{ "COMPOSER_CAPATH", "capath" },
    .{ "COMPOSER_DISABLE_TLS", "disable-tls" },
    .{ "COMPOSER_SECURE_HTTP", "secure-http" },
    .{ "COMPOSER_BIN_COMPAT", "bin-compat" },
    .{ "COMPOSER_AUTOLOADER_SUFFIX", "autoloader-suffix" },
};

fn overlayEnv(allocator: std.mem.Allocator, env: ?*EnvMap, into: *std.json.ObjectMap) void {
    const e = env orelse return;
    for (env_keys) |pair| {
        const value = e.get(pair[0]) orelse continue;
        if (value.len == 0) continue;
        into.put(allocator, pair[1], .{ .string = value }) catch return;
    }
}

/// `true`, `"true"`, `"1"`, `1` — and their negatives. Null when the value is
/// not a boolean in any spelling, so a caller can keep its own default rather
/// than read a typo as `false`.
fn truthy(v: std.json.Value) ?bool {
    return switch (v) {
        .bool => |b| b,
        .integer => |i| i != 0,
        .string => |s| blk: {
            if (s.len == 0) break :blk null;
            if (std.ascii.eqlIgnoreCase(s, "true") or std.mem.eql(u8, s, "1")) break :blk true;
            if (std.ascii.eqlIgnoreCase(s, "false") or std.mem.eql(u8, s, "0")) break :blk false;
            break :blk null;
        },
        else => null,
    };
}

/// PHP's `(bool)` cast of a decoded JSON value, for a key Composer reads as
/// `$val !== 'false' && (bool) $val`. Differs from `truthy` on purpose: `truthy`
/// refuses to guess and keeps the default, Composer casts. An empty array and an
/// empty object are both false, because PHP decodes `{}` to `[]`.
fn composerBool(v: std.json.Value) bool {
    return switch (v) {
        .bool => |b| b,
        .integer => |i| i != 0,
        .float => |f| f != 0,
        .null => false,
        .string => |s| !(s.len == 0 or std.mem.eql(u8, s, "0") or std.mem.eql(u8, s, "false")),
        .array => |a| a.items.len != 0,
        .object => |o| o.count() != 0,
        else => true,
    };
}

fn preferenceOf(s: []const u8) Preference {
    if (std.mem.eql(u8, s, "source")) return .source;
    if (std.mem.eql(u8, s, "dist")) return .dist;
    return .auto;
}

/// `preferred-install` patterns are fnmatch, not the single-`*` form
/// `allow-plugins` uses: `symfony/*` and `*/*-bundle` both appear in the wild.
fn globMatch(pattern: []const u8, name: []const u8) bool {
    return globAt(pattern, name);
}

fn globAt(pattern: []const u8, name: []const u8) bool {
    var p: usize = 0;
    var n: usize = 0;
    var star: ?usize = null;
    var star_n: usize = 0;

    while (n < name.len) {
        if (p < pattern.len and (pattern[p] == '?' or pattern[p] == name[n])) {
            p += 1;
            n += 1;
        } else if (p < pattern.len and pattern[p] == '*') {
            star = p;
            star_n = n;
            p += 1;
        } else if (star) |s| {
            p = s + 1;
            star_n += 1;
            n = star_n;
        } else return false;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

// ── tests ─────────────────────────────────────────────────────────────────────

const testing = std.testing;

fn settingsFrom(arena: std.mem.Allocator, json: []const u8) !Settings {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
    var merged: std.json.ObjectMap = .empty;
    overlayObject(arena, &merged, parsed.object);
    return .{ .merged = merged, .env = null, .allocator = arena };
}

test "defaults are Composer's defaults, not zero values" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const s = empty(arena.allocator());

    try testing.expect(s.secureHttp()); // ON — the only safe default
    try testing.expect(s.prependAutoloader()); // Composer registers first
    try testing.expect(s.writesLock());
    try testing.expect(!s.optimizeAutoloader());
    try testing.expect(!s.disableTls());
    try testing.expectEqual(@as(u32, 300), s.processTimeout());
    try testing.expectEqual(Preference.auto, s.preferredInstall("acme/thing"));
    try testing.expectEqual(BinCompat.auto, s.binCompat());
    try testing.expectEqualStrings("tar", s.archiveFormat());
}

test "classmap-authoritative implies optimize" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const s = try settingsFrom(arena.allocator(), "{\"classmap-authoritative\": true}");

    // Not a convenience: an authoritative classmap built without a scan
    // resolves nothing, and the failure is a class-not-found at runtime.
    try testing.expect(s.optimizeAutoloader());
}

test "a bool written as a string is still a bool" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // Every env var arrives as a string, and hand-edited config.json often does.
    const s = try settingsFrom(arena.allocator(), "{\"secure-http\": \"false\", \"optimize-autoloader\": \"1\"}");

    try testing.expect(!s.secureHttp());
    try testing.expect(s.optimizeAutoloader());
}

test "a value that is not a bool in any spelling keeps the default" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const s = try settingsFrom(arena.allocator(), "{\"secure-http\": \"yes-please\"}");

    // Reading a typo as `false` would silently turn off the check that stops a
    // package being fetched over plain HTTP.
    try testing.expect(s.secureHttp());
}

test "preferred-install: first matching pattern wins, in declaration order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const s = try settingsFrom(arena.allocator(),
        \\{"preferred-install": {"acme/special": "source", "acme/*": "dist", "*": "auto"}}
    );

    try testing.expectEqual(Preference.source, s.preferredInstall("acme/special"));
    try testing.expectEqual(Preference.dist, s.preferredInstall("acme/other"));
    try testing.expectEqual(Preference.auto, s.preferredInstall("other/thing"));
}

test "preferred-install as a bare string covers everything" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const s = try settingsFrom(arena.allocator(), "{\"preferred-install\": \"source\"}");

    try testing.expectEqual(Preference.source, s.preferredInstall("anything/at-all"));
}

test "fnmatch patterns, not just a single trailing star" {
    try testing.expect(globMatch("symfony/*", "symfony/console"));
    try testing.expect(globMatch("*/*-bundle", "acme/admin-bundle"));
    try testing.expect(!globMatch("*/*-bundle", "acme/admin"));
    try testing.expect(globMatch("*", "anything"));
    try testing.expect(globMatch("acme/th?ng", "acme/thing"));
}

test "autoloader-suffix is refused when it is not a PHP identifier" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ok = try settingsFrom(arena.allocator(), "{\"autoloader-suffix\": \"MyApp1\"}");
    const bad = try settingsFrom(arena.allocator(), "{\"autoloader-suffix\": \"my'; echo\"}");

    try testing.expectEqualStrings("MyApp1", ok.autoloaderSuffix().?);
    // It is interpolated into a class name in a file included on every request.
    try testing.expect(bad.autoloaderSuffix() == null);
}

test "audit.abandoned is nested, and defaults to report" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const s = try settingsFrom(arena.allocator(), "{\"audit\": {\"abandoned\": \"fail\"}}");
    const d = empty(arena.allocator());

    try testing.expectEqual(Abandoned.fail, s.auditAbandoned());
    try testing.expectEqual(Abandoned.report, d.auditAbandoned());
}

test "process-timeout accepts 0 as no limit" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const s = try settingsFrom(arena.allocator(), "{\"process-timeout\": 0}");
    try testing.expectEqual(@as(u32, 0), s.processTimeout());
}

test "the host lists default to Composer's, and nothing else classifies a host" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const s = empty(arena.allocator());

    // `Config::$defaultConfig`, read from the source rather than the docs.
    try testing.expectEqual(@as(usize, 1), s.githubDomains().len);
    try testing.expectEqualStrings("github.com", s.githubDomains()[0]);
    try testing.expectEqualStrings("gitlab.com", s.gitlabDomains()[0]);
    try testing.expectEqualStrings("codeberg.org", s.forgejoDomains()[0]);

    // `use-github-api` defaults ON, and `gitlab-protocol` defaults to NOTHING
    // — the absence is the setting, not a synonym for `https`.
    try testing.expect(s.useGithubApi());
    try testing.expect(s.gitlabProtocol() == null);
}

test "github-domains accumulate across layers; forgejo-domains replaces" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Checked against Composer 2.11.2 rather than reasoned about: with this
    // exact pair of files, `composer config github-domains` prints
    // ["github.com","ghe.home","ghe.project"], `composer config
    // gitlab-domains` prints ["gitlab.com","gl.home"], and `composer config
    // forgejo-domains` prints ["forge.project"] — the home file's forgejo entry
    // and the codeberg.org default are both gone.
    var merged: std.json.ObjectMap = .empty;
    const machine = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"github-domains": ["ghe.home"], "gitlab-domains": ["gl.home"], "forgejo-domains": ["forge.home"]}
    , .{});
    const project = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"github-domains": ["ghe.project"], "forgejo-domains": ["forge.project"]}
    , .{});
    overlayObject(a, &merged, machine.object);
    overlayObject(a, &merged, project.object);

    const s = Settings{ .merged = merged, .env = null, .allocator = a };

    const gh = s.githubDomains();
    try testing.expectEqual(@as(usize, 3), gh.len);
    try testing.expectEqualStrings("github.com", gh[0]);
    try testing.expectEqualStrings("ghe.home", gh[1]);
    try testing.expectEqualStrings("ghe.project", gh[2]);

    // The machine's GitLab host survives a project that never mentioned one.
    const gl = s.gitlabDomains();
    try testing.expectEqual(@as(usize, 2), gl.len);
    try testing.expectEqualStrings("gl.home", gl[1]);

    // And the asymmetry, which is Composer's: this key is not in
    // `Config::merge`'s union list, so the project's value stands alone.
    const fj = s.forgejoDomains();
    try testing.expectEqual(@as(usize, 1), fj.len);
    try testing.expectEqualStrings("forge.project", fj[0]);
}

test "a host list that names the same host twice is one host" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // `array_unique`. The default is already in the list, and a project that
    // spells it out again must not make it two entries.
    const s = try settingsFrom(a,
        \\{"github-domains": ["github.com", "ghe.acme", "ghe.acme"]}
    );
    const gh = s.githubDomains();
    try testing.expectEqual(@as(usize, 2), gh.len);
    try testing.expectEqualStrings("github.com", gh[0]);
    try testing.expectEqualStrings("ghe.acme", gh[1]);
}

test "gitlab-protocol is one of three spellings, and a typo is not a guess" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqual(vcs.GitlabProtocol.git, (try settingsFrom(a, "{\"gitlab-protocol\": \"git\"}")).gitlabProtocol().?);
    try testing.expectEqual(vcs.GitlabProtocol.http, (try settingsFrom(a, "{\"gitlab-protocol\": \"http\"}")).gitlabProtocol().?);
    try testing.expectEqual(vcs.GitlabProtocol.https, (try settingsFrom(a, "{\"gitlab-protocol\": \"https\"}")).gitlabProtocol().?);

    // Composer throws on anything else (`gitlab-protocol must be one of git,
    // http.`), and `ssh` is the plausible spelling it rejects. Reading it as
    // `git` would be inventing a Composer behaviour, and it decides a URL that
    // goes into the lock.
    try testing.expect((try settingsFrom(a, "{\"gitlab-protocol\": \"ssh\"}")).gitlabProtocol() == null);
}

test "applying the settings is what makes a self-hosted host classify" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    defer vcs.hosts = .{};

    // The R4 test: not that the key parses, but that something downstream
    // behaves differently because of it. Before the config is applied, this
    // host is nothing in particular.
    vcs.hosts = .{};
    try testing.expectEqual(vcs.HostClass.other, (try vcs.parse(a, "https://ghe.acme.example/o/r.git")).class);

    const s = try settingsFrom(a,
        \\{"github-domains": ["ghe.acme.example"], "use-github-api": false,
        \\ "gitlab-protocol": "git"}
    );
    s.applyTransport();

    const ghe = try vcs.parse(a, "https://ghe.acme.example/o/r.git");
    try testing.expectEqual(vcs.HostClass.github, ghe.class);
    // Classified, and still read over its own git remote rather than
    // github.com's static hosts.
    try testing.expectEqual(vcs.Provider.generic, ghe.provider);

    // `use-github-api: false` reached the reader too.
    try testing.expectEqual(vcs.Provider.generic, (try vcs.parse(a, "https://github.com/o/r.git")).provider);

    // And so did `gitlab-protocol`, which decides what the lock records.
    const gl = try vcs.parse(a, "https://gitlab.com/group/thing.git");
    try testing.expectEqualStrings("git@gitlab.com:group/thing.git", try gl.sourceUrl(a));
}

test "the environment beats the project, which beats the machine" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var merged: std.json.ObjectMap = .empty;
    const machine = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"process-timeout": 900, "cafile": "/etc/ssl/machine.pem"}
    , .{});
    const project = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"process-timeout\": 60}", .{});
    overlayObject(a, &merged, machine.object);
    overlayObject(a, &merged, project.object);

    var env: EnvMap = .init(a);
    defer env.deinit();
    try env.put("COMPOSER_PROCESS_TIMEOUT", "30");
    overlayEnv(a, &env, &merged);

    const s = Settings{ .merged = merged, .env = &env, .allocator = a };
    try testing.expectEqual(@as(u32, 30), s.processTimeout());
    // Per-KEY merge: the project overrode one key and kept the machine's other.
    try testing.expectEqualStrings("/etc/ssl/machine.pem", s.cafile().?);
}

test "htaccess-protect uses Composer's coercion, not this package's" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Default ON. A vendor tree is not what it protects — Composer's home,
    // cache and data directories are.
    try testing.expect(empty(a).htaccessProtect());

    // `$val !== 'false' && (bool) $val`. The comparison is case-sensitive and
    // the cast is PHP's, so the three rows that differ from `flag()` are the
    // interesting ones: "FALSE", "off" and "2" all leave it ON.
    const rows = [_]struct { []const u8, bool }{
        .{ "{\"htaccess-protect\": false}", false },
        .{ "{\"htaccess-protect\": true}", true },
        .{ "{\"htaccess-protect\": \"false\"}", false },
        .{ "{\"htaccess-protect\": \"0\"}", false },
        .{ "{\"htaccess-protect\": \"\"}", false },
        .{ "{\"htaccess-protect\": 0}", false },
        .{ "{\"htaccess-protect\": \"FALSE\"}", true },
        .{ "{\"htaccess-protect\": \"off\"}", true },
        .{ "{\"htaccess-protect\": \"2\"}", true },
    };
    for (rows) |row| {
        const s = try settingsFrom(a, row[0]);
        try testing.expectEqual(row[1], s.htaccessProtect());
    }
}

test "the protection is written as Deny from all, and only where it is missing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });

    const home = try std.fs.path.join(a, &.{ base, "home" });
    const cache = try std.fs.path.join(a, &.{ base, "home", "cache" });

    empty(a).writeHtaccessProtection(io, &.{ home, cache });

    // The directory is created if it was not there, which is what Composer's
    // `mkdir` before the write is for.
    for ([_][]const u8{ home, cache }) |dir| {
        const path = try std.fs.path.join(a, &.{ dir, ".htaccess" });
        const body = try Dir.cwd().readFileAlloc(io, path, a, .limited(64));
        // No trailing newline — recorded with `xxd` against composer 2.11.2.
        try testing.expectEqualStrings("Deny from all", body);
    }

    // An existing file is left alone: an operator who wrote their own rule
    // there does not have it replaced on every install.
    const path = try std.fs.path.join(a, &.{ home, ".htaccess" });
    try util.writeFileAtomic(io, path, "Require all denied");
    empty(a).writeHtaccessProtection(io, &.{home});
    try testing.expectEqualStrings(
        "Require all denied",
        try Dir.cwd().readFileAlloc(io, path, a, .limited(64)),
    );

    // Off means nothing is written at all.
    const off = try settingsFrom(a, "{\"htaccess-protect\": false}");
    const quiet = try std.fs.path.join(a, &.{ base, "quiet" });
    off.writeHtaccessProtection(io, &.{quiet});
    try testing.expect(!util.fileExists(io, try std.fs.path.join(a, &.{ quiet, ".htaccess" })));
}

test "strict-psr-autoloader uses Composer's (bool) cast, row by row as measured" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Default OFF, as Config.php:65 has it.
    try testing.expect(!empty(a).strictPsrAutoloader());

    // Each row is a value `composer config strict-psr-autoloader` was run
    // against (composer 2.11.2, PHP 8.5.12) and the printed answer recorded.
    const rows = [_]struct { []const u8, bool }{
        .{ "{\"strict-psr-autoloader\": false}", false },
        .{ "{\"strict-psr-autoloader\": true}", true },
        .{ "{\"strict-psr-autoloader\": \"false\"}", false },
        .{ "{\"strict-psr-autoloader\": \"true\"}", true },
        .{ "{\"strict-psr-autoloader\": \"0\"}", false },
        .{ "{\"strict-psr-autoloader\": \"1\"}", true },
        .{ "{\"strict-psr-autoloader\": \"\"}", false },
        .{ "{\"strict-psr-autoloader\": \"0.0\"}", true },
        .{ "{\"strict-psr-autoloader\": \"FALSE\"}", true },
        .{ "{\"strict-psr-autoloader\": 0}", false },
        .{ "{\"strict-psr-autoloader\": 1}", true },
        .{ "{\"strict-psr-autoloader\": null}", false },
        .{ "{\"strict-psr-autoloader\": []}", false },
        .{ "{\"strict-psr-autoloader\": [\"x\"]}", true },
        .{ "{\"strict-psr-autoloader\": {}}", false },
        .{ "{\"strict-psr-autoloader\": \"off\"}", true },
        .{ "{\"strict-psr-autoloader\": \"prompt\"}", true },
    };
    for (rows) |row| {
        const s = try settingsFrom(a, row[0]);
        try testing.expectEqual(row[1], s.strictPsrAutoloader());
    }
}
