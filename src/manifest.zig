//! Composer manifest model — `composer.json` and `vendor/composer/installed.json`.
//!
//! The shared vocabulary for every `hkm ppkg` subcommand, and deliberately the
//! FIRST thing written: phase 1 (autoload generation, zero-network test
//! environments) reads these structures off disk, and phase 2 (a Packagist
//! client and solver) produces the same structures from the network. Nothing
//! downstream should need to know which of the two filled them in.
//!
//! Parsing is lenient in one specific direction: an unknown or malformed field
//! yields the empty value rather than an error. These files are hand-edited, and
//! a plugin whose `autoload` block has a typo should lose that one rule, not
//! make `hkm ppkg autoload` refuse to run and leave the project with no
//! autoloader at all.

const std = @import("std");
const rootfile = @import("rootfile.zig");
const lock = @import("lock.zig");

const Io = std.Io;
const Dir = std.Io.Dir;
const EnvMap = std.process.Environ.Map;

/// One `"prefix" => path(s)` entry from a psr-4 / psr-0 block.
///
/// Composer permits both a bare string and an array of strings on the right;
/// both are normalised to `paths` here so consumers never branch on it.
pub const NamespaceRule = struct {
    prefix: []const u8,
    paths: []const []const u8,

    /// The manifest wrote ONE path as a bare string rather than as a
    /// one-element list.
    ///
    /// Read only by `show <package> --format json`, which re-encodes the block
    /// and so must give back the shape it was given: Composer's
    /// `appendAutoload` copies the raw value, so `"src"` stays a string and
    /// `["src"]` stays a list. Everything else here treats the two alike,
    /// which is why `paths` does not keep the distinction on its own.
    scalar: bool = false,
};

/// A package's `autoload` (or `autoload-dev`) block.
pub const Autoload = struct {
    psr4: []const NamespaceRule = &.{},
    psr0: []const NamespaceRule = &.{},
    classmap: []const []const u8 = &.{},
    files: []const []const u8 = &.{},
    exclude: []const []const u8 = &.{},

    /// The block's keys in the order the file declares them.
    ///
    /// Nothing in loading or generation reads this: `show <package>` does.
    /// Composer prints the autoload section by WALKING the JSON object, so a
    /// package declaring `{"files": …, "psr-4": …}` lists `files` first, and a
    /// reader comparing two outputs sees a fixed order here as a difference.
    /// The parsed fields above have no order to recover, which is why the
    /// order is kept beside them rather than derived.
    order: []const []const u8 = &.{},

    pub const empty: Autoload = .{};

    /// Nothing to contribute to a generated autoloader.
    pub fn isEmpty(self: Autoload) bool {
        return self.psr4.len == 0 and self.psr0.len == 0 and
            self.classmap.len == 0 and self.files.len == 0;
    }
};

/// A `require` / `require-dev` entry: package name and version constraint.
pub const Dep = struct {
    name: []const u8,
    constraint: []const u8,

    /// A platform requirement (`php`, `ext-json`, `lib-icu`) rather than a
    /// package to fetch. Phase 2's solver checks these against the running PHP
    /// instead of looking for them in a repository.
    pub fn isPlatform(self: Dep) bool {
        return isPlatformName(self.name);
    }
};

/// Composer's `PlatformRepository::PLATFORM_PACKAGE_REGEX`, transcribed:
///
///   {^(?:php(?:-64bit|-ipv6|-zts|-debug)?|hhvm|(?:ext|lib)-[a-z0-9](?:[_.-]?[a-z0-9]+)*|composer(?:-(?:plugin|runtime)-api)?)$}iD
///
/// Case-insensitive, and anchored at both ends (`D`). A PREFIX test is wrong:
/// `php-http/client-common` and `php-di/invoker` are ordinary vendor packages,
/// and a prefix test reads them as the interpreter, so they never enter the
/// pool. `ext-` / `lib-` names take one alphanumeric first character, then
/// alphanumeric runs separated by a single `_`, `.` or `-`.
pub fn isPlatformName(name: []const u8) bool {
    const exact = [_][]const u8{
        "php",                  "php-64bit", "php-ipv6", "php-zts",
        "php-debug",            "hhvm",      "composer", "composer-plugin-api",
        "composer-runtime-api",
    };
    for (exact) |e| if (std.ascii.eqlIgnoreCase(name, e)) return true;

    const prefixes = [_][]const u8{ "ext-", "lib-" };
    for (prefixes) |p| {
        if (!std.ascii.startsWithIgnoreCase(name, p)) continue;
        return isPlatformSuffix(name[p.len..]);
    }
    return false;
}

/// `[a-z0-9](?:[_.-]?[a-z0-9]+)*` — at least one character, alphanumeric at
/// both ends, and never two separators in a row.
fn isPlatformSuffix(rest: []const u8) bool {
    if (rest.len == 0) return false;
    if (!std.ascii.isAlphanumeric(rest[0]) or !std.ascii.isAlphanumeric(rest[rest.len - 1])) return false;
    var prev_sep = false;
    for (rest) |c| {
        if (std.ascii.isAlphanumeric(c)) {
            prev_sep = false;
        } else if (c == '_' or c == '.' or c == '-') {
            if (prev_sep) return false;
            prev_sep = true;
        } else {
            return false;
        }
    }
    return true;
}

/// A `repositories[]` entry. Carried through phase 1 unused, because it is what
/// phase 2's resolver dispatches on — and because recording it now keeps the
/// parser in one place.
pub const Repo = struct {
    kind: Kind,
    url: []const u8,
    /// The entry's `name`, or the key it was declared under in the object form.
    /// Empty for an unnamed array entry, which Composer addresses by url.
    name: []const u8 = "",
    /// The entry exactly as declared.
    ///
    /// A `package` repository's whole point is the package definition INSIDE
    /// the entry — there is nothing to fetch and no url to follow — so the
    /// parsed shape has to keep it. Every other kind ignores this.
    raw: ?std.json.Value = null,

    /// `{"packagist.org": false}` — a repository switched OFF rather than
    /// declared, which is the only way to take away the implicit packagist
    /// entry. It has no type and no url.
    ///
    /// Modelled here and not only in `repository.zig` because the resolver is
    /// what has to act on it: a disable entry that only the `repository`
    /// listing command understands leaves packagist in the pool, and a project
    /// that switched it off resolves against it anyway — the single most
    /// severe thing a package manager can get wrong, since the package it then
    /// installs comes from somewhere the project deliberately excluded.
    disabled_name: []const u8 = "",

    /// `only` — this repository serves ONLY these package names. Patterns, in
    /// which `*` matches any substring (`BasePackage::packageNameToRegexp`).
    only: []const []const u8 = &.{},
    /// `exclude` — it serves everything EXCEPT these names.
    exclude: []const []const u8 = &.{},
    /// `canonical` — default true. A canonical repository that has a package
    /// ENDS the search for it: no lower-priority repository is consulted.
    /// A non-canonical one contributes its versions and lets the search go on,
    /// so the pool holds the union and a lower repository can still win.
    canonical: bool = true,
    /// A filtering key whose VALUE is the wrong type — `"only": "acme/*"`
    /// rather than `["acme/*"]`, or a non-boolean `canonical`. Composer
    /// refuses the project for each of these rather than coerce the value
    /// ("String value found, but an array is required", recorded from composer
    /// 2.11.2 on `update`), and this records which key it was so `compat` can
    /// refuse with the same specificity.
    ///
    /// Reading such a key as "absent" is the silent-wrong-source failure in
    /// miniature: the project asked for a restriction and would not get one.
    malformed_key: []const u8 = "",

    pub const Kind = enum { composer, vcs, hg, svn, path, package, artifact, disabled, unknown };

    pub fn kindOf(name: []const u8) Kind {
        if (std.mem.eql(u8, name, "composer")) return .composer;
        // `forgejo` and `git-bitbucket` join the list now that a host's kind
        // comes from `config.*-domains` rather than from its hostname: both are
        // read over their git remote, and classification decides which
        // credential scheme reaches them. Before that, accepting `forgejo` here
        // would have meant reading a Codeberg repository with no credential.
        if (std.mem.eql(u8, name, "vcs") or std.mem.eql(u8, name, "git") or
            std.mem.eql(u8, name, "forgejo") or std.mem.eql(u8, name, "git-bitbucket") or
            std.mem.eql(u8, name, "github") or std.mem.eql(u8, name, "gitlab") or
            std.mem.eql(u8, name, "bitbucket")) return .vcs;
        // Composer accepts both spellings of each, and a project that wrote the
        // long one is not declaring something different.
        if (std.mem.eql(u8, name, "hg") or std.mem.eql(u8, name, "mercurial")) return .hg;
        if (std.mem.eql(u8, name, "svn") or std.mem.eql(u8, name, "subversion")) return .svn;
        if (std.mem.eql(u8, name, "path")) return .path;
        if (std.mem.eql(u8, name, "package")) return .package;
        if (std.mem.eql(u8, name, "artifact")) return .artifact;
        return .unknown;
    }

    /// Is this one of the three kinds `vcs.zig` reads?
    pub fn isVcs(self: Repo) bool {
        return self.kind == .vcs or self.kind == .hg or self.kind == .svn;
    }

    /// `{"<name>": false}` rather than a repository declaration.
    pub fn isDisabled(self: Repo) bool {
        return self.kind == .disabled;
    }

    /// Does this entry declare BOTH `only` and `exclude`?
    ///
    /// Composer refuses the project outright — "Only one of \"only\" and
    /// \"exclude\" can be specified for repository …" — rather than guessing
    /// which one was meant, and so does this: the two readings select
    /// different code.
    pub fn filtersConflict(self: Repo) bool {
        return self.only.len > 0 and self.exclude.len > 0;
    }

    /// Whether this repository may be asked about `package_name` at all.
    ///
    /// `FilterRepository::isAllowed`. With neither key declared every name is
    /// allowed; `only` is a whitelist; `exclude` a blacklist. The check happens
    /// BEFORE the repository is queried, so a filtered-out name costs no
    /// request — and, more importantly, a repository that holds a package it is
    /// not allowed to serve does not shadow the one below it.
    pub fn serves(self: Repo, package_name: []const u8) bool {
        if (self.only.len > 0) return matchesAny(self.only, package_name);
        if (self.exclude.len > 0) return !matchesAny(self.exclude, package_name);
        return true;
    }

    /// What to call this entry in a message: its name, else its url.
    pub fn label(self: Repo) []const u8 {
        if (self.name.len > 0) return self.name;
        if (self.url.len > 0) return self.url;
        if (self.disabled_name.len > 0) return self.disabled_name;
        return "(unnamed)";
    }

    /// Does this entry declare any of the three filtering keys?
    ///
    /// Asked by the kinds that cannot act on them yet, so that an unhonoured
    /// filter is REPORTED rather than silently dropped.
    pub fn hasFilters(self: Repo) bool {
        return self.only.len > 0 or self.exclude.len > 0 or !self.canonical;
    }
};

fn matchesAny(patterns: []const []const u8, name: []const u8) bool {
    for (patterns) |p| {
        if (nameMatches(p, name)) return true;
    }
    return false;
}

/// Composer's package-name pattern match, case-insensitive, anchored at both
/// ends, with `*` standing for any run of characters — `/` included.
///
/// `BasePackage::packageNameToRegexp` quotes the pattern and then turns `\*`
/// back into `.*`, wrapping the result in `{^…$}i`. So `acme/*` matches
/// `acme/lib`, `*/log` matches `psr/log`, and `acme/l*b` matches `acme/lib`;
/// a pattern with no `*` is an exact (case-insensitive) name.
///
/// Each literal run between two stars is matched at its LEFTMOST occurrence
/// and never reconsidered — no backtracking. A regexp engine would retry, so a
/// pattern whose literals repeat (`*ab*ab*`) can in principle be matched by
/// PCRE and missed here. Package-name patterns in the wild are `vendor/*` and
/// `*/name`, where the two agree; the limitation is written down rather than
/// hidden because the failure direction is a repository consulted when the
/// project said not to.
pub fn nameMatches(pattern: []const u8, name: []const u8) bool {
    // Anchored both ends: walk the literal runs between the stars in order.
    var p = pattern;
    var n = name;

    // Before the first star the match must be at the very start.
    const first = std.mem.indexOfScalar(u8, p, '*') orelse
        return std.ascii.eqlIgnoreCase(p, n);
    if (!std.ascii.startsWithIgnoreCase(n, p[0..first])) return false;
    n = n[first..];
    p = p[first + 1 ..];

    while (std.mem.indexOfScalar(u8, p, '*')) |star| {
        const literal = p[0..star];
        if (literal.len > 0) {
            const at = indexOfIgnoreCase(n, literal) orelse return false;
            n = n[at + literal.len ..];
        }
        p = p[star + 1 ..];
    }

    // After the last star the remainder must land on the end.
    return std.ascii.endsWithIgnoreCase(n, p) and n.len >= p.len;
}

fn indexOfIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len > haystack.len) return null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return i;
    }
    return null;
}

/// A root `require` inline alias: `"acme/lib": "dev-main as 1.0"`.
///
/// Built as `RootPackageLoader::extractAliases` builds its entries: the
/// package name lowercased, both versions normalised, the alias kept as
/// written.
pub const RootAlias = struct {
    package: []const u8,
    /// The source version, normalised (`dev-main`, `1.0.0.0`).
    version: []const u8,
    /// The alias exactly as declared (`1.0`).
    alias: []const u8,
    /// The alias, normalised (`1.0.0.0`).
    alias_normalized: []const u8,
};

/// Why the root's aliases were refused. `message` is Composer's own wording,
/// so the refusal reads the same in both tools.
pub const AliasRefusal = struct {
    message: []const u8 = "",
};

/// Composer's `RootPackageLoader::extractAliases`, over `require` and then
/// `require-dev`. A malformed alias is a refusal of the whole project, not a
/// constraint that is quietly read without its alias. The message goes into
/// `refusal` so the caller can print it.
pub fn rootAliases(allocator: std.mem.Allocator, root: Manifest, refusal: *AliasRefusal) ![]const RootAlias {
    var out: std.ArrayList(RootAlias) = .empty;
    for ([_][]const Dep{ root.require, root.require_dev }) |list| {
        for (list) |dep| {
            if (matchAlias(dep.constraint)) |m| {
                const source = lock.normalizeStrict(allocator, m.source) catch {
                    refusal.message = try std.fmt.allocPrint(
                        allocator,
                        "Invalid version string \"{s}\" in \"{s}\", the alias source must be an exact version, if it is a branch name you should prefix it with dev-",
                        .{ m.source, dep.constraint },
                    );
                    return error.InvalidAlias;
                };
                const alias_norm = lock.normalizeStrict(allocator, m.alias) catch {
                    refusal.message = try std.fmt.allocPrint(
                        allocator,
                        "Invalid version string \"{s}\" in \"{s}\", the alias must be an exact version",
                        .{ m.alias, dep.constraint },
                    );
                    return error.InvalidAlias;
                };
                try out.append(allocator, .{
                    .package = try std.ascii.allocLowerString(allocator, dep.name),
                    .version = source,
                    .alias = m.alias,
                    .alias_normalized = alias_norm,
                });
            } else if (std.mem.indexOf(u8, dep.constraint, " as ") != null) {
                refusal.message = try std.fmt.allocPrint(
                    allocator,
                    "Invalid alias definition in \"{s}\": \"{s}\". Aliases should be in the form \"exact-version as other-exact-version\".",
                    .{ dep.name, dep.constraint },
                );
                return error.InvalidAlias;
            }
        }
    }
    return out.toOwnedSlice(allocator);
}

const AliasMatch = struct { source: []const u8, alias: []const u8 };

/// Composer's `^(?:^|\| *|, *)([^,\s#|]+)(?:#[^ ]+)? +as +([^,\s|]+)(?:$| *\|| *,)`,
/// scanned left to right and stopping at the first match, as `preg_match` does.
fn matchAlias(text: []const u8) ?AliasMatch {
    for (0..text.len + 1) |i| {
        if (!aliasMayStartAt(text, i)) continue;
        if (matchAliasAt(text, i)) |m| return m;
    }
    return null;
}

/// `^` at the start, or after a `|` or `,` with any spaces between.
fn aliasMayStartAt(text: []const u8, i: usize) bool {
    if (i == 0) return true;
    var j = i;
    while (j > 0 and text[j - 1] == ' ') j -= 1;
    if (j == 0) return false;
    return text[j - 1] == '|' or text[j - 1] == ',';
}

fn isSourceChar(c: u8) bool {
    return !(c == ',' or c == '#' or c == '|' or std.ascii.isWhitespace(c));
}

fn isAliasChar(c: u8) bool {
    return !(c == ',' or c == '|' or std.ascii.isWhitespace(c));
}

fn matchAliasAt(text: []const u8, start: usize) ?AliasMatch {
    const n = text.len;
    var k = start;
    while (k < n and isSourceChar(text[k])) k += 1;
    if (k == start) return null;
    const source = text[start..k];

    if (k < n and text[k] == '#') {
        var h = k + 1;
        while (h < n and text[h] != ' ') h += 1;
        if (h == k + 1) return null;
        k = h;
    }

    // ` +as +`
    if (k >= n or text[k] != ' ') return null;
    while (k < n and text[k] == ' ') k += 1;
    if (!std.mem.startsWith(u8, text[k..], "as")) return null;
    k += 2;
    if (k >= n or text[k] != ' ') return null;
    while (k < n and text[k] == ' ') k += 1;

    const alias_start = k;
    while (k < n and isAliasChar(text[k])) k += 1;
    if (k == alias_start) return null;
    const alias = text[alias_start..k];

    // `$` or ` *\|` or ` *,`
    if (k == n) return .{ .source = source, .alias = alias };
    var t = k;
    while (t < n and text[t] == ' ') t += 1;
    if (t < n and (text[t] == '|' or text[t] == ',')) return .{ .source = source, .alias = alias };
    return null;
}

/// The root version `COMPOSER_ROOT_VERSION` names, when the root declares no
/// `version` of its own. Composer's `VersionGuesser::getRootVersionFromEnv`
/// and the check in `RootPackageLoader::load` that precedes it:
///
///   - unset, empty, or `"0"`: not a version. PHP reads the string `"0"` as
///     false, so Composer falls through to guessing from the VCS, and so does
///     this (returns null).
///   - `N-dev` (`1.2-dev`) becomes `N.x-dev` (`1.2.x-dev`).
///   - anything else is taken as written, and must normalise: Composer's
///     ArrayLoader refuses a version it cannot normalise, and so does this.
///
/// The returned string is the PRETTY version. Normalisation is the caller's.
pub fn rootVersionFromEnv(allocator: std.mem.Allocator, value: ?[]const u8) !?[]const u8 {
    const raw = value orelse return null;
    if (raw.len == 0 or std.mem.eql(u8, raw, "0")) return null;

    var out: []const u8 = raw;
    if (raw.len > 4 and std.ascii.eqlIgnoreCase(raw[raw.len - 4 ..], "-dev")) {
        const head = raw[0 .. raw.len - 4];
        // `^(\d+(?:\.\d+)*)-dev$`: digit groups separated by single dots.
        var ok = head.len > 0 and std.ascii.isDigit(head[0]) and std.ascii.isDigit(head[head.len - 1]);
        for (head, 0..) |c, i| {
            if (std.ascii.isDigit(c)) continue;
            if (c == '.' and i > 0 and i + 1 < head.len and head[i - 1] != '.' and head[i + 1] != '.') continue;
            ok = false;
        }
        if (ok) out = try std.fmt.allocPrint(allocator, "{s}.x-dev", .{head});
    }

    _ = lock.normalizeStrict(allocator, out) catch {
        return error.InvalidRootVersion;
    };
    return out;
}

/// Composer's bin check, `ValidatingArrayLoader::validatePackage`:
/// `(?:^|[\\/])\.\.(?:[\\/]|$)` over each binary. A `..` that is a whole path
/// segment, at the start, middle or end; `x..y` and `a..` are not.
pub fn binEscapes(bin: []const u8) bool {
    var i: usize = 0;
    while (i + 1 < bin.len) : (i += 1) {
        if (bin[i] != '.' or bin[i + 1] != '.') continue;
        const before_ok = i == 0 or bin[i - 1] == '/' or bin[i - 1] == '\\';
        const after_ok = i + 2 == bin.len or bin[i + 2] == '/' or bin[i + 2] == '\\';
        if (before_ok and after_ok) return true;
    }
    return false;
}

/// The refusal Composer raises when a chosen package declares such a bin. It
/// is raised for the whole project, at the transaction, not for the one
/// binary: `src/bin.zig` skipping the file is the second line of defence, and
/// this is the first. Null when the package's `bin` is clean or absent.
pub fn binRefusal(allocator: std.mem.Allocator, name: []const u8, raw: ?std.json.Value) !?[]const u8 {
    const value = raw orelse return null;
    if (value != .object) return null;
    const bin = value.object.get("bin") orelse return null;
    switch (bin) {
        .string => |b| if (binEscapes(b)) return try refusalText(allocator, name, b),
        .array => |a| for (a.items) |item| {
            if (item == .string and binEscapes(item.string)) return try refusalText(allocator, name, item.string);
        },
        else => {},
    }
    return null;
}

fn refusalText(allocator: std.mem.Allocator, name: []const u8, bin: []const u8) ![]const u8 {
    return std.fmt.allocPrint(
        allocator,
        "{s} has an invalid bin {s}, it must not contain \"..\" path segments",
        .{ name, bin },
    );
}

/// `Composer\Package\Package::getTargetDir`, which is where the traversal
/// guard for this key lives.
///
/// Two branches, and the cheap one is first in Composer too: a value with no
/// `.` in it only loses a leading separator. A value that HAS one has every
/// run of `.`/`..` SEGMENTS replaced by a single `/` — so `../../etc` is
/// `etc` and cannot climb out of the vendor tree — and then loses its leading
/// separators.
///
/// The segment rule is what makes it a guard rather than a cleanup: `x..y` and
/// `foo.bar/baz` are untouched, because the dots there are not segments of
/// their own. Rows checked against the real method in `php -r`, and kept as a
/// test below.
/// The ONE normalisation rule for `target-dir`. `install.zig` and the planner
/// both reach it through here, so they cannot disagree about a spelling.
pub fn normalizeTargetDir(allocator: std.mem.Allocator, raw: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, raw, '.') == null) {
        return std.mem.trimStart(u8, raw, "/");
    }

    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) {
        // A match may begin at the start of the string or at a run of
        // separators — Composer's `(?:^|[\\/]+)`.
        const seps = sepRun(raw, i);
        if (i == 0 or seps > 0) {
            if (dotSegmentRun(raw, i + seps)) |end| {
                try out.append(allocator, '/');
                i = end;
                continue;
            }
        }
        try out.append(allocator, raw[i]);
        i += 1;
    }
    return std.mem.trimStart(u8, out.items, "/");
}

fn isSep(c: u8) bool {
    return c == '/' or c == '\\';
}

fn sepRun(s: []const u8, from: usize) usize {
    var n: usize = 0;
    while (from + n < s.len and isSep(s[from + n])) n += 1;
    return n;
}

/// The end of a run of `.`/`..` segments starting at `from`, or null.
///
/// Each segment must be followed by separators or by the end of the string —
/// Composer's `\.\.? (?:[\\/]+|$)` — which is what keeps `x..y` out.
fn dotSegmentRun(s: []const u8, from: usize) ?usize {
    var i = from;
    var matched = false;
    while (i < s.len and s[i] == '.') {
        var seg_end = i + 1;
        if (seg_end < s.len and s[seg_end] == '.') seg_end += 1;
        const after = sepRun(s, seg_end);
        if (after == 0 and seg_end != s.len) break;
        matched = true;
        i = seg_end + after;
    }
    return if (matched) i else null;
}

/// One package: the root project or an installed dependency.
pub const Manifest = struct {
    name: []const u8 = "",
    version: []const u8 = "",
    kind: []const u8 = "library",

    /// `homepage` and `support.source` — read for `browse`, which needs a url
    /// for the ROOT package too (Composer searches `RootPackageRepository`
    /// first). Nothing in resolution reads either.
    homepage: []const u8 = "",
    support_source: []const u8 = "",

    require: []const Dep = &.{},
    require_dev: []const Dep = &.{},

    autoload: Autoload = .empty,
    autoload_dev: Autoload = .empty,

    repositories: []const Repo = &.{},

    /// `minimum-stability` — the floor for what may enter the candidate pool.
    /// Absent means `stable`, which is Composer's default.
    minimum_stability: []const u8 = "stable",
    /// `prefer-stable` — take a stable release over a newer unstable one.
    prefer_stable: bool = false,

    /// `conflict` / `replace` / `provide` — the three relations that decide
    /// whether two packages can coexist, and which names a package answers to
    /// besides its own. Modelling `require` alone gets a graph that looks solved
    /// and is not: `symfony/polyfill-mbstring` PROVIDES `ext-mbstring`, and
    /// `psr/log` 3.x REPLACES nothing but CONFLICTS with implementations pinned
    /// to 1.x.
    conflict: []const Dep = &.{},
    replace: []const Dep = &.{},
    provide: []const Dep = &.{},

    /// `config.platform` — the operator's declaration of the machine this
    /// project targets, which overrides whatever the running interpreter says.
    config_platform: []const Dep = &.{},
    /// `config.vendor-dir` — where the tree is installed. Resolved into a
    /// `layout.Layout` rather than used raw: it may be relative, absolute, or
    /// overridden by `COMPOSER_VENDOR_DIR`.
    config_vendor_dir: ?[]const u8 = null,
    /// `config.bin-dir`. Defaults to `{$vendor-dir}/bin`, and is NOT implied by
    /// `vendor-dir` — a project may move one without the other.
    config_bin_dir: ?[]const u8 = null,
    /// `config.platform-check` — `"true"`, `"false"` or `"php-only"`, kept as
    /// written because the key is a bool in two of its three spellings and a
    /// string in the third.
    config_platform_check: ?[]const u8 = null,
    /// `config.allow-plugins` is present — the project expects composer plugins
    /// to run, and none will.
    config_allow_plugins: bool = false,
    /// The whole `config` block, unparsed.
    ///
    /// The four fields above are the ones the loader and the layout need before
    /// anything else exists; every OTHER key is read through `settings.zig`,
    /// which merges this block with `$COMPOSER_HOME/config.json` and the
    /// environment. Keeping the raw object is what lets that merge happen
    /// without this struct growing a field per key — there are sixty-one of
    /// them, and a project may set one this build has never heard of.
    config_raw: ?std.json.ObjectMap = null,

    /// `include-path` — directories to add to PHP's include_path.
    ///
    /// A PSR-0-era mechanism, still declared by packages old enough to predate
    /// autoloading conventions. Composer collects these into
    /// `vendor/composer/include_paths.php`; a tree missing that file leaves
    /// such a package unable to find its own classes.
    include_path: []const []const u8 = &.{},
    /// `extra.class` on a `composer-plugin` — the entry point Composer would
    /// instantiate. The FIRST one, when the key holds a list: Composer accepts
    /// both spellings, and the full list is read off the preflight report,
    /// which parses the plugin's own composer.json rather than this record.
    plugin_class: []const u8 = "",
    /// `extra.plugin-optional === true`. Composer then SKIPS a plugin with no
    /// matching `allow-plugins` rule instead of throwing `PluginBlockedException`
    /// — the difference between a quiet skip and a failed run, so it has to be
    /// read before permission is decided rather than after.
    ///
    /// Composer compares with `===`, so the string `"true"` does not count.
    plugin_optional: bool = false,
    /// `archive.exclude` — the patterns `pack` keeps out of a published
    /// archive, in gitignore spelling.
    archive_exclude: []const []const u8 = &.{},
    /// The script EVENTS declared, for reporting. The commands themselves are
    /// not read: nothing here runs them, and holding a list of shell commands
    /// this package will never execute invites someone to execute them.
    scripts: []const []const u8 = &.{},

    /// Where this package's files live, RELATIVE to the vendor directory
    /// (`vendor/composer/installed.json` spells it `install-path`, e.g.
    /// `../guzzlehttp/guzzle`). Empty for the root package, whose autoload
    /// paths are relative to the project root instead — the distinction the
    /// generated `__DIR__ . '/..'` versus `__DIR__ . '/../..'` prefixes encode.
    install_path: []const u8 = "",

    /// `target-dir` — the legacy key that moves a package's files into a
    /// SUBDIRECTORY of the directory named after it. Normalised by
    /// `normalizeTargetDir`, and KEPT even when the result is "": Composer's
    /// `getTargetDir()` returns "" rather than null, and the autoload planner's
    /// strip (`substr($installPath, 0, -strlen('/'.$targetDir))`) and its psr-4
    /// refusal both test for null, not for emptiness. Null means the key is absent.
    target_dir: ?[]const u8 = null,

    /// The identifier Composer hashes to key an `autoload.files` entry:
    /// `md5("<package name>:<relative path>")`. The root package uses its own
    /// name here too, which is why `name` is read even when nothing else needs it.
    pub fn fileIdentifier(self: Manifest, allocator: std.mem.Allocator, relative: []const u8) ![]const u8 {
        var digest: [16]u8 = undefined;
        var h = std.crypto.hash.Md5.init(.{});
        h.update(self.name);
        h.update(":");
        h.update(relative);
        h.final(&digest);
        return std.fmt.allocPrint(allocator, "{x}", .{&digest});
    }
};

/// Parse a `composer.json` document.
///
/// `allocator` should be an arena: every string returned borrows from the
/// parsed JSON tree, which is itself leaked into it.
pub fn parse(allocator: std.mem.Allocator, source: []const u8) !Manifest {
    const trimmed = std.mem.trim(u8, source, " \t\r\n\u{FEFF}");
    if (trimmed.len == 0) return .{};

    // `use_last`: PHP's `json_decode` keeps the LAST of a repeated key, so a
    // manifest with one is a manifest Composer reads and acts on — refusing it
    // outright would diverge on every command, not only `validate` (which
    // reports the repetition separately, as a warning).
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, trimmed, .{
        .duplicate_field_behavior = .use_last,
    }) catch {
        return error.MalformedManifest;
    };
    if (parsed != .object) return error.MalformedManifest;

    return fromObject(allocator, parsed.object);
}

/// Build a Manifest from an already-parsed object — the shape both
/// `composer.json` and each element of `installed.json` `packages[]` have.
pub fn fromObject(allocator: std.mem.Allocator, obj: std.json.ObjectMap) !Manifest {
    var m = Manifest{};

    if (strField(obj, "name")) |v| m.name = v;
    if (strField(obj, "homepage")) |v| m.homepage = v;
    if (obj.get("support")) |sup| {
        if (sup == .object) {
            if (strField(sup.object, "source")) |v| m.support_source = v;
        }
    }
    if (strField(obj, "version")) |v| m.version = v;
    if (strField(obj, "type")) |v| m.kind = v;
    if (strField(obj, "install-path")) |v| m.install_path = v;
    if (strField(obj, "target-dir")) |v| m.target_dir = try normalizeTargetDir(allocator, v);
    if (strField(obj, "minimum-stability")) |v| m.minimum_stability = v;
    if (obj.get("prefer-stable")) |v| {
        if (v == .bool) m.prefer_stable = v.bool;
    }

    m.require = try deps(allocator, obj, "require");
    m.require_dev = try deps(allocator, obj, "require-dev");
    m.conflict = try deps(allocator, obj, "conflict");
    m.replace = try deps(allocator, obj, "replace");
    m.provide = try deps(allocator, obj, "provide");

    if (obj.get("config")) |cfg| {
        if (cfg == .object) {
            m.config_platform = try deps(allocator, cfg.object, "platform");
            if (cfg.object.get("vendor-dir")) |v| {
                if (v == .string) m.config_vendor_dir = v.string;
            }
            if (cfg.object.get("bin-dir")) |v| {
                if (v == .string) m.config_bin_dir = v.string;
            }
            if (cfg.object.get("platform-check")) |v| {
                m.config_platform_check = switch (v) {
                    .string => |t| t,
                    .bool => |b| if (b) "true" else "false",
                    else => null,
                };
            }
            m.config_allow_plugins = cfg.object.get("allow-plugins") != null;
            m.config_raw = cfg.object;
        }
    }

    m.include_path = try strList(allocator, obj, "include-path");

    if (obj.get("extra")) |ex| {
        if (ex == .object) {
            if (ex.object.get("class")) |v| switch (v) {
                .string => |one| m.plugin_class = one,
                // `extra.class` may be a LIST. Composer's PluginManager accepts
                // both; reading only the string form left a two-class plugin
                // looking as if it declared no entry point at all.
                .array => |list| for (list.items) |item| switch (item) {
                    .string => |one| {
                        m.plugin_class = one;
                        break;
                    },
                    else => {},
                },
                else => {},
            };
            m.plugin_optional = switch (ex.object.get("plugin-optional") orelse std.json.Value{ .null = {} }) {
                .bool => |b| b,
                else => false,
            };
        }
    }

    if (obj.get("archive")) |ar| {
        if (ar == .object) m.archive_exclude = try strList(allocator, ar.object, "exclude");
    }

    if (obj.get("scripts")) |sc| {
        if (sc == .object) {
            var events: std.ArrayList([]const u8) = .empty;
            var it = sc.object.iterator();
            while (it.next()) |e| try events.append(allocator, e.key_ptr.*);
            m.scripts = try events.toOwnedSlice(allocator);
        }
    }

    if (obj.get("autoload")) |v| m.autoload = try autoloadOf(allocator, v);
    if (obj.get("autoload-dev")) |v| m.autoload_dev = try autoloadOf(allocator, v);

    m.repositories = try repositories(allocator, obj);

    return m;
}

/// Read `vendor/composer/installed.json` — every package Composer put in place.
///
/// Composer 2 wraps the list in `{"packages": [...], "dev": bool}`; Composer 1
/// wrote a bare array. Both are accepted because a vendor tree outlives the
/// Composer that produced it, and refusing the old shape would mean refusing to
/// generate an autoloader for a project that currently has a working one.
pub fn readInstalled(
    allocator: std.mem.Allocator,
    io: Io,
    vendor_dir: []const u8,
) ![]const Manifest {
    const path = try std.fs.path.join(allocator, &.{ vendor_dir, "composer", "installed.json" });
    const source = Dir.cwd().readFileAlloc(io, path, allocator, .limited(32 * 1024 * 1024)) catch {
        return error.NoInstalledJson;
    };

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, source, .{}) catch {
        return error.MalformedManifest;
    };

    const list: std.json.Array = switch (parsed) {
        .array => |a| a,
        .object => |o| blk: {
            const p = o.get("packages") orelse return error.MalformedManifest;
            if (p != .array) return error.MalformedManifest;
            break :blk p.array;
        },
        else => return error.MalformedManifest,
    };

    var out: std.ArrayList(Manifest) = .empty;
    for (list.items) |item| {
        if (item != .object) continue;
        try out.append(allocator, try fromObject(allocator, item.object));
    }
    return out.toOwnedSlice(allocator);
}

/// `vendor/composer/installed.json`, unparsed.
///
/// The plugin host is handed these rows nearly verbatim, because installed.json
/// IS the serialised package set and carries keys `Manifest` does not model —
/// `funding`, `support`, `abandoned`, a package's own `scripts`. Re-emitting
/// them from the parsed struct would hand a plugin a smaller package than
/// composer would.
pub fn readInstalledJson(
    allocator: std.mem.Allocator,
    io: Io,
    vendor_dir: []const u8,
) !std.json.Value {
    const path = try std.fs.path.join(allocator, &.{ vendor_dir, "composer", "installed.json" });
    const source = Dir.cwd().readFileAlloc(io, path, allocator, .limited(32 * 1024 * 1024)) catch {
        return error.NoInstalledJson;
    };
    return std.json.parseFromSliceLeaky(std.json.Value, allocator, source, .{}) catch error.MalformedManifest;
}

/// Read and parse a PACKAGE's `<dir>/composer.json`, or null when there is none.
///
/// Always that name. A dependency's manifest is called what its author called
/// it, whether it arrives from a path repository, an unpacked dist or a git
/// tree, and the root project's `$COMPOSER` has no say in it. For the root
/// project's own manifest, use `readRoot` — see `rootfile`.
pub fn read(allocator: std.mem.Allocator, io: Io, dir: []const u8) !?Manifest {
    const path = try std.fs.path.join(allocator, &.{ dir, "composer.json" });
    const source = Dir.cwd().readFileAlloc(io, path, allocator, .limited(8 * 1024 * 1024)) catch return null;
    return try parse(allocator, source);
}

/// Read and parse the ROOT project's manifest, or null when there is none.
///
/// `$COMPOSER` names the file; `rootfile` is where that rule lives. The
/// environment is optional so an embedding host with none to offer still gets
/// `composer.json`.
pub fn readRoot(
    allocator: std.mem.Allocator,
    io: Io,
    env: ?*EnvMap,
    root_dir: []const u8,
) !?Manifest {
    const path = try rootfile.manifestPath(allocator, env, root_dir);
    const source = Dir.cwd().readFileAlloc(io, path, allocator, .limited(8 * 1024 * 1024)) catch return null;
    return try parse(allocator, source);
}

// ── field readers ─────────────────────────────────────────────────────────────

pub fn autoloadOf(allocator: std.mem.Allocator, value: std.json.Value) !Autoload {
    if (value != .object) return .empty;
    const obj = value.object;

    return .{
        .psr4 = try namespaceRules(allocator, obj, "psr-4"),
        .psr0 = try namespaceRules(allocator, obj, "psr-0"),
        .classmap = try strList(allocator, obj, "classmap"),
        .files = try strList(allocator, obj, "files"),
        .exclude = try strList(allocator, obj, "exclude-from-classmap"),
        .order = try declaredKeys(allocator, obj),
    };
}

/// A JSON object's keys, in the order it declares them. `std.json.ObjectMap` is
/// an array hash map, so iteration order IS insertion order and the file's.
fn declaredKeys(allocator: std.mem.Allocator, obj: std.json.ObjectMap) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = obj.iterator();
    while (it.next()) |e| try out.append(allocator, e.key_ptr.*);
    return out.toOwnedSlice(allocator);
}

/// psr-4 / psr-0: `{"Prefix\\": "src"}` or `{"Prefix\\": ["src", "lib"]}`.
fn namespaceRules(
    allocator: std.mem.Allocator,
    obj: std.json.ObjectMap,
    key: []const u8,
) ![]const NamespaceRule {
    const raw = obj.get(key) orelse return &.{};
    if (raw != .object) return &.{};

    var out: std.ArrayList(NamespaceRule) = .empty;
    var it = raw.object.iterator();
    while (it.next()) |entry| {
        const paths = switch (entry.value_ptr.*) {
            .string => |s| blk: {
                const one = try allocator.alloc([]const u8, 1);
                one[0] = s;
                break :blk one;
            },
            .array => |a| blk: {
                var acc: std.ArrayList([]const u8) = .empty;
                for (a.items) |p| if (p == .string) try acc.append(allocator, p.string);
                break :blk try acc.toOwnedSlice(allocator);
            },
            else => continue,
        };
        if (paths.len == 0) continue;
        try out.append(allocator, .{
            .prefix = entry.key_ptr.*,
            .paths = paths,
            .scalar = entry.value_ptr.* == .string,
        });
    }
    return out.toOwnedSlice(allocator);
}

fn deps(allocator: std.mem.Allocator, obj: std.json.ObjectMap, key: []const u8) ![]const Dep {
    const raw = obj.get(key) orelse return &.{};
    if (raw != .object) return &.{};

    var out: std.ArrayList(Dep) = .empty;
    var it = raw.object.iterator();
    while (it.next()) |entry| {
        // `config.platform` may spell "pretend this is absent" as a JSON
        // `false` rather than a string. Recording it as the literal "false"
        // keeps one Dep shape for every relation; nothing else in composer.json
        // has a boolean here, so a `require` cannot be affected.
        const constraint_text = switch (entry.value_ptr.*) {
            .string => |v| v,
            .bool => |b| if (b) "*" else "false",
            else => continue,
        };
        try out.append(allocator, .{
            .name = entry.key_ptr.*,
            .constraint = constraint_text,
        });
    }
    return out.toOwnedSlice(allocator);
}

fn repositories(allocator: std.mem.Allocator, obj: std.json.ObjectMap) ![]const Repo {
    const raw = obj.get("repositories") orelse return &.{};

    var out: std.ArrayList(Repo) = .empty;

    // Composer accepts both a list and a name-keyed object here.
    switch (raw) {
        .array => |a| for (a.items) |item| {
            if (try repoOf(allocator, item, "")) |r| try out.append(allocator, r);
        },
        .object => |o| {
            var it = o.iterator();
            while (it.next()) |entry| {
                if (try repoOf(allocator, entry.value_ptr.*, entry.key_ptr.*)) |r| try out.append(allocator, r);
            }
        },
        else => return &.{},
    }
    return out.toOwnedSlice(allocator);
}

/// One entry, from either declaration shape. `key` is the name it was declared
/// under in the object form, and empty in the array form.
fn repoOf(allocator: std.mem.Allocator, value: std.json.Value, key: []const u8) !?Repo {
    // `{"packagist.org": false}` in the object form — the value itself is the
    // switch and the key is the repository being switched off.
    if (value == .bool) {
        if (value.bool) return null;
        if (key.len == 0) return null;
        return .{ .kind = .disabled, .url = "", .name = key, .disabled_name = key };
    }
    if (value != .object) return null;

    // The same switch in the array form, where it is a one-key object:
    // `"repositories": [{"packagist.org": false}]`. A two-key object is a
    // declaration — `{"name": "x", "canonical": false}` is not a disable.
    if (disabledNameOf(value.object)) |name| {
        return .{ .kind = .disabled, .url = "", .name = name, .disabled_name = name };
    }

    const kind = strField(value.object, "type") orelse return null;

    // A filtering key of the wrong TYPE. Composer refuses the project for each
    // of these — its schema requires an array for `only`/`exclude` and a
    // boolean for `canonical` — so recording which one keeps the refusal as
    // specific as composer's own message.
    var malformed: []const u8 = "";
    for ([_][]const u8{ "only", "exclude" }) |k| {
        if (value.object.get(k)) |v| {
            if (v != .array) malformed = k;
        }
    }
    if (value.object.get("canonical")) |v| {
        if (v != .bool) malformed = "canonical";
    }

    return .{
        .kind = Repo.kindOf(kind),
        .url = strField(value.object, "url") orelse "",
        .name = if (key.len > 0) key else strField(value.object, "name") orelse "",
        .raw = value,
        .only = try strList(allocator, value.object, "only"),
        .exclude = try strList(allocator, value.object, "exclude"),
        .malformed_key = malformed,
        // Absent means canonical; anything that is not a JSON `false` is
        // canonical too, because Composer rejects a non-boolean here rather
        // than coercing it — and a project with a malformed value has not
        // asked for the non-canonical behaviour.
        .canonical = if (value.object.get("canonical")) |c|
            !(c == .bool and !c.bool)
        else
            true,
    };
}

/// Is this the one-key `{"<name>": false}` shape?
fn disabledNameOf(obj: std.json.ObjectMap) ?[]const u8 {
    if (obj.count() != 1) return null;
    var it = obj.iterator();
    const first = it.next() orelse return null;
    if (first.value_ptr.* != .bool or first.value_ptr.bool) return null;
    return first.key_ptr.*;
}

fn strList(allocator: std.mem.Allocator, obj: std.json.ObjectMap, key: []const u8) ![]const []const u8 {
    const raw = obj.get(key) orelse return &.{};
    if (raw != .array) return &.{};

    var out: std.ArrayList([]const u8) = .empty;
    for (raw.array.items) |item| if (item == .string) try out.append(allocator, item.string);
    return out.toOwnedSlice(allocator);
}

fn strField(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

// ── tests ─────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "a disable switch is parsed in both declaration shapes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The array form: a one-key object whose value is false.
    const array_form = try parse(a,
        \\{"repositories": [{"type":"composer","url":"https://satis.example"},
        \\                  {"packagist.org": false}]}
    );
    try testing.expectEqual(@as(usize, 2), array_form.repositories.len);
    try testing.expect(!array_form.repositories[0].isDisabled());
    try testing.expect(array_form.repositories[1].isDisabled());
    try testing.expectEqualStrings("packagist.org", array_form.repositories[1].disabled_name);

    // The keyed form: the value IS the switch.
    const object_form = try parse(a,
        \\{"repositories": {"satis": {"type":"composer","url":"https://satis.example"},
        \\                  "packagist.org": false}}
    );
    try testing.expectEqual(@as(usize, 2), object_form.repositories.len);
    try testing.expectEqualStrings("satis", object_form.repositories[0].name);
    try testing.expect(object_form.repositories[1].isDisabled());

    // `true` is "leave it on", which is the default — nothing to record.
    const enabled = try parse(a,
        \\{"repositories": {"packagist.org": true}}
    );
    try testing.expectEqual(@as(usize, 0), enabled.repositories.len);
}

test "a two-key object with canonical false is a declaration, not a disable" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const m = try parse(a,
        \\{"repositories": [{"type":"composer","url":"https://satis.example","canonical":false}]}
    );
    try testing.expectEqual(@as(usize, 1), m.repositories.len);
    try testing.expect(!m.repositories[0].isDisabled());
    try testing.expect(!m.repositories[0].canonical);
}

test "only / exclude / canonical are read off the entry" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const m = try parse(a,
        \\{"repositories": [
        \\  {"name":"private","type":"composer","url":"https://satis.example","only":["acme/*","vendor/one"]},
        \\  {"type":"composer","url":"https://mirror.example","exclude":["acme/secret"],"canonical":false}]}
    );

    const one = m.repositories[0];
    try testing.expectEqualStrings("private", one.label());
    try testing.expectEqual(@as(usize, 2), one.only.len);
    try testing.expect(one.canonical);
    try testing.expect(one.serves("acme/lib"));
    try testing.expect(one.serves("ACME/Lib")); // the regexp is /i
    try testing.expect(one.serves("vendor/one"));
    try testing.expect(!one.serves("vendor/two"));

    const two = m.repositories[1];
    try testing.expectEqualStrings("https://mirror.example", two.label());
    try testing.expect(!two.canonical);
    try testing.expect(two.serves("acme/lib"));
    try testing.expect(!two.serves("acme/secret"));
    try testing.expect(!two.filtersConflict());
}

test "declaring both only and exclude is a conflict, as composer treats it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Recorded against composer 2.11.2, which refuses the project:
    //   Only one of "only" and "exclude" can be specified for repository
    //   composer repo (http://127.0.0.1:8099)
    const m = try parse(a,
        \\{"repositories": [{"type":"composer","url":"u","only":["acme/*"],"exclude":["acme/lib"]}]}
    );
    try testing.expect(m.repositories[0].filtersConflict());
}

test "a name pattern is anchored, case-insensitive, and * crosses the slash" {
    try testing.expect(nameMatches("acme/*", "acme/lib"));
    try testing.expect(nameMatches("acme/l*b", "acme/lib"));
    try testing.expect(nameMatches("*/log", "psr/log"));
    try testing.expect(nameMatches("*", "anything/at-all"));
    try testing.expect(nameMatches("acme/lib", "ACME/LIB"));
    try testing.expect(nameMatches("ac*e/l*", "acme/lib"));

    // Anchored: a pattern is not a substring search.
    try testing.expect(!nameMatches("acme/lib", "acme/library"));
    try testing.expect(!nameMatches("acme/*", "other/acme-lib"));
    try testing.expect(!nameMatches("*/log", "psr/log-handler"));
    try testing.expect(!nameMatches("acme/l*b", "acme/lin"));
}

test "a filtering key of the wrong type is recorded, not read as absent" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Composer: '"only" key for repository … should be an array'. Reading the
    // string as "no filter" would consult a repository the project restricted.
    const only_string = try parse(a,
        \\{"repositories": [{"type":"composer","url":"u","only":"acme/*"}]}
    );
    try testing.expectEqualStrings("only", only_string.repositories[0].malformed_key);

    const canonical_string = try parse(a,
        \\{"repositories": [{"type":"composer","url":"u","canonical":"false"}]}
    );
    try testing.expectEqualStrings("canonical", canonical_string.repositories[0].malformed_key);
    // And it is NOT silently treated as non-canonical.
    try testing.expect(canonical_string.repositories[0].canonical);

    const fine = try parse(a,
        \\{"repositories": [{"type":"composer","url":"u","only":["acme/*"],"canonical":false}]}
    );
    try testing.expectEqualStrings("", fine.repositories[0].malformed_key);
}

test "platform names follow Composer's PLATFORM_PACKAGE_REGEX, not a prefix" {
    // Ordinary vendor packages whose vendor name begins with a platform word.
    try testing.expect(!isPlatformName("php-http/client-common"));
    try testing.expect(!isPlatformName("php-di/invoker"));
    try testing.expect(!isPlatformName("composer/semver"));
    try testing.expect(!isPlatformName("composer-plugin-foo"));
    // The exact names and the ext-/lib- shapes the regex admits.
    try testing.expect(isPlatformName("php"));
    try testing.expect(isPlatformName("PHP-64bit"));
    try testing.expect(isPlatformName("hhvm"));
    try testing.expect(isPlatformName("composer-runtime-api"));
    try testing.expect(isPlatformName("ext-json"));
    try testing.expect(isPlatformName("ext-Mb_String"));
    try testing.expect(isPlatformName("lib-icu.uc-1"));
    // Shapes the regex refuses: bare prefix, trailing or doubled separators.
    try testing.expect(!isPlatformName("ext-"));
    try testing.expect(!isPlatformName("ext-json-"));
    try testing.expect(!isPlatformName("ext-a--b"));
    try testing.expect(!isPlatformName("ext-_x"));
}

test "an inline root alias is extracted with both versions normalised" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try parse(a,
        \\{"require": {"Acme/Lib": "dev-main as 1.0", "acme/tag": "1.0.0 as 2.0"},
        \\ "require-dev": {"acme/dev": "dev-master as 3.0"}}
    );
    var refusal: AliasRefusal = .{};
    const got = try rootAliases(a, root, &refusal);
    try testing.expectEqual(@as(usize, 3), got.len);
    try testing.expectEqualStrings("acme/lib", got[0].package);
    try testing.expectEqualStrings("dev-main", got[0].version);
    try testing.expectEqualStrings("1.0", got[0].alias);
    try testing.expectEqualStrings("1.0.0.0", got[0].alias_normalized);
    try testing.expectEqualStrings("1.0.0.0", got[1].version);
    try testing.expectEqualStrings("2.0.0.0", got[1].alias_normalized);
    try testing.expectEqualStrings("dev-master", got[2].version);
}

test "a malformed inline alias refuses the project, with Composer's wording" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var refusal: AliasRefusal = .{};

    const bad_source = try parse(a, "{\"require\": {\"acme/lib\": \"^1.0 as 2.0\"}}");
    try testing.expectError(error.InvalidAlias, rootAliases(a, bad_source, &refusal));
    try testing.expectEqualStrings(
        "Invalid version string \"^1.0\" in \"^1.0 as 2.0\", the alias source must be an exact version, if it is a branch name you should prefix it with dev-",
        refusal.message,
    );

    // Not matched by the alias pattern, but still an alias: Composer's second branch.
    const shape = try parse(a, "{\"require\": {\"acme/lib\": \"1.0 as 2.0 extra\"}}");
    try testing.expectError(error.InvalidAlias, rootAliases(a, shape, &refusal));
    try testing.expect(std.mem.startsWith(u8, refusal.message, "Invalid alias definition in \"acme/lib\""));
}

test "COMPOSER_ROOT_VERSION follows VersionGuesser, including PHP's falsy \"0\"" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expect((try rootVersionFromEnv(a, null)) == null);
    try testing.expect((try rootVersionFromEnv(a, "")) == null);
    try testing.expect((try rootVersionFromEnv(a, "0")) == null);
    try testing.expectEqualStrings("1.2.x-dev", (try rootVersionFromEnv(a, "1.2-dev")).?);
    try testing.expectEqualStrings("1.2.3.x-dev", (try rootVersionFromEnv(a, "1.2.3-DEV")).?);
    try testing.expectEqualStrings("dev-main", (try rootVersionFromEnv(a, "dev-main")).?);
    try testing.expectEqualStrings("2.0.0-beta1", (try rootVersionFromEnv(a, "2.0.0-beta1")).?);
    try testing.expectError(error.InvalidRootVersion, rootVersionFromEnv(a, "not-a-version"));
}

test "a bin with a ..  path segment is refused, as Composer refuses it" {
    try testing.expect(binEscapes("../esc/real"));
    try testing.expect(binEscapes("bin/../esc"));
    try testing.expect(binEscapes("bin\\..\\esc"));
    try testing.expect(binEscapes(".."));
    try testing.expect(!binEscapes("bin/x..y"));
    try testing.expect(!binEscapes("bin/a.."));
    try testing.expect(!binEscapes("bin/...dots"));
    try testing.expect(!binEscapes("bin/tool"));

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"name":"acme/esc","bin":["bin/ok","../esc/real"]}
    , .{});
    const msg = (try binRefusal(a, "acme/esc", raw)).?;
    try testing.expectEqualStrings(
        "acme/esc has an invalid bin ../esc/real, it must not contain \"..\" path segments",
        msg,
    );
    const clean = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"name\":\"acme/ok\",\"bin\":\"bin/x\"}", .{});
    try testing.expect((try binRefusal(a, "acme/ok", clean)) == null);
}

test "target-dir is normalised the way Composer normalises it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Rows generated by running `Composer\Package\Package::getTargetDir`'s own
    // body under `php -r` against composer 2.11.2. The two surprises are both
    // recorded rather than reasoned about: a value with no dot in it keeps its
    // backslashes untouched, and a TRAILING dot segment leaves the separator
    // behind (`foo/.` is `foo/`, not `foo`).
    const rows = [_]struct { []const u8, []const u8 }{
        .{ "Acme/Legacy", "Acme/Legacy" },
        .{ "/Acme/Legacy", "Acme/Legacy" },
        .{ "Symfony/Component/Form", "Symfony/Component/Form" },
        .{ "../../etc", "etc" },
        .{ "a/../b", "a/b" },
        .{ "a/./../b", "a/b" },
        .{ "./x", "x" },
        .{ "foo/.", "foo/" },
        .{ "a/..", "a/" },
        .{ "..", "" },
        .{ ".", "" },
        // Dots that are not segments of their own are left alone.
        .{ "x..y", "x..y" },
        .{ "foo.bar/baz", "foo.bar/baz" },
        .{ "\\\\win\\\\path", "\\\\win\\\\path" },
    };
    for (rows) |row| {
        try testing.expectEqualStrings(row[1], try normalizeTargetDir(a, row[0]));
    }
}

test "target_dir is absent as null, and present as the normalised string, even when empty" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expect((try parse(a, "{\"name\":\"acme/x\"}")).target_dir == null);
    // No dot in it, so only the leading separator goes; Composer keeps the trailing one.
    try testing.expectEqualStrings("Acme/Legacy/", (try parse(a, "{\"target-dir\":\"/Acme/Legacy/\"}")).target_dir.?);
    // Composer's getTargetDir() returns "" here, not null, and the strip and the
    // psr-4 refusal both see the difference.
    const empty = try parse(a, "{\"target-dir\":\"\"}");
    try testing.expect(empty.target_dir != null);
    try testing.expectEqualStrings("", empty.target_dir.?);
    // A non-string value is not a target dir.
    try testing.expect((try parse(a, "{\"target-dir\":5}")).target_dir == null);
}

test "the autoload block keeps the key order the file declares" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // `show <package>` prints the autoload section by walking this order, so
    // a package declaring `files` before `psr-4` must list it first. The
    // parsed fields carry no order, which is why `order` exists at all.
    const src =
        \\{"files": ["bootstrap.php"], "psr-4": {"Acme\\": "src"}, "exclude-from-classmap": ["/tests/"]}
    ;
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, src, .{});
    const al = try autoloadOf(a, parsed);
    try std.testing.expectEqual(@as(usize, 3), al.order.len);
    try std.testing.expectEqualStrings("files", al.order[0]);
    try std.testing.expectEqualStrings("psr-4", al.order[1]);
    try std.testing.expectEqualStrings("exclude-from-classmap", al.order[2]);
    // And the fields themselves are still parsed, whatever the order.
    try std.testing.expectEqual(@as(usize, 1), al.psr4.len);
    try std.testing.expectEqualStrings("Acme\\", al.psr4[0].prefix);
}
