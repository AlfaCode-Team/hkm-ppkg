//! Per-command help: what `ppkg <command> --help` and `ppkg help <command>`
//! print.
//!
//! Composer registers one `Command` per subcommand, and Symfony's
//! `TextDescriptor` renders its definition — description, usage, arguments,
//! options — so Composer's help is generated from the very objects that parse
//! the argv and cannot describe an option the command does not have. This file
//! is the stand-in for that, and it is only as true as it is kept: nothing
//! here is read by a parser.
//!
//! So it is MEASURED rather than asserted. Every (command, option) pair below
//! was probed against the real binary — 547 of them — and only the pairs the
//! parser accepts are listed; `create-project`'s missing group and
//! `self-update`'s channel flags are named in `notes` instead of being listed
//! as though they worked. `test/help-coverage/run.sh` re-runs that probe, so a
//! parser that stops taking a flag this claims fails a check rather than
//! quietly lying to the reader.
//!
//! Data only: this module prints nothing ([R12](../docs/COMPOSER-PARITY.md)).
//! `src/cli.zig` renders it through `report`.

const std = @import("std");

/// One positional argument.
pub const Arg = struct {
    name: []const u8,
    text: []const u8,
    /// `<name>` in the usage line, not `[<name>]` — Symfony's `is_required`.
    required: bool = false,
    /// `<name>…`: it takes every remaining positional. Symfony's `is_array`,
    /// whose default is therefore `[]` rather than `null`.
    array: bool = false,
    /// What the command does when the argument is absent, as the JSON literal
    /// to emit. Empty means Symfony's rule: `[]` for an array, `null` else.
    dflt: []const u8 = "",
};

/// One option. `name` is the long spelling, which is how a command names it;
/// `spell` is what the help prints, Composer's `-o, --optimize` shape.
pub const Opt = struct {
    name: []const u8,
    /// How the screen prints it: `-f, --format=FORMAT`. A `=` says the option
    /// takes a value and `[=…]` that the value is optional, which is where
    /// `accept_value` and `is_value_required` are read from; the `-x` tokens
    /// are the shortcut. One spelling, one source.
    spell: []const u8,
    text: []const u8,
    /// Repeatable — Symfony's `is_multiple`, whose default is `[]`. Set only
    /// where this tool's parser really accumulates; a unit test holds it to
    /// what the option's own text says.
    multi: bool = false,
    /// What the option carries when it is not given, as the JSON literal to
    /// emit. Empty means Symfony's own rule applies: `false` for a flag, `[]`
    /// for a repeatable, `null` for anything else.
    dflt: []const u8 = "",
    /// `--no-<name>` turns it off, and is not a row of its own.
    ///
    /// Symfony's `isNegatable`, which is ONE option with two spellings rather
    /// than two options, and the four descriptors expand it differently: the
    /// screen and the markdown print a single `--ansi|--no-ansi` row, while
    /// the JSON and the XML emit a second entry whose description Symfony
    /// generates. Modelling it as two rows here made the screen and the
    /// markdown disagree with Composer's, so it is modelled as Symfony has it
    /// and expanded where each shape wants it (MEASURED: `--ansi` is the only
    /// negatable option in Composer 2.11.4, on all 36 of its commands).
    negatable: bool = false,
};

pub const Command = struct {
    /// The canonical name first, then every other spelling `route` answers to.
    words: []const []const u8,
    usage: []const u8,
    about: []const u8,
    args: []const Arg = &.{},
    /// Long spellings, resolved against `options`.
    opts: []const []const u8 = &.{},
    /// Rows that replace the pooled text for THIS command. A spelling can mean
    /// two things — `archive --format` is tar or zip where everywhere else it
    /// is text or json, and `update --lock` REWRITES the lock where
    /// `check-platform-reqs --lock` reads it — and one pooled sentence cannot
    /// be true of both. Each must also appear in `opts`, which a test asserts.
    over: []const Opt = &.{},
    /// What this command does differently from Composer's of the same name,
    /// and what it refuses. One sentence each.
    notes: []const []const u8 = &.{},
};

/// The flags every command takes, before the command word or after it.
pub const globals = [_]Opt{
    .{ .name = "--quiet", .spell = "-q, --quiet", .text = "no output on stdout; errors still go to stderr" },
    .{ .name = "--no-interaction", .spell = "-n, --no-interaction", .text = "never prompt; take the default" },
    .{ .name = "--working-dir", .spell = "-d, --working-dir=DIR", .text = "act on this project rather than the current directory" },
    .{ .name = "--no-cache", .spell = "--no-cache", .text = "neither read nor write the download cache" },
    // ONE negatable option, as Symfony has it: the parser takes each spelling
    // separately, and every descriptor expands this row the way its own shape
    // wants. `--ansi` defaults to null rather than false because it is a
    // TRI-STATE — unset means "decide for yourself".
    .{ .name = "--ansi", .spell = "--ansi|--no-ansi", .text = "force colour on, or off with --no-ansi", .dflt = "null", .negatable = true },
    .{ .name = "--no-plugins", .spell = "--no-plugins", .text = "do not run composer plugins (install, update)" },
    .{ .name = "--verbose", .spell = "-v, -vv, -vvv", .text = "more detail; three levels" },
    .{ .name = "--profile", .spell = "--profile", .text = "accepted; this tool already reports its own timing" },
    .{ .name = "--help", .spell = "-h, --help", .text = "this screen, for the command it follows" },
    .{ .name = "--version", .spell = "-V, --version", .text = "the version of this tool" },
};

/// Every option named below, once. A command references a row by its long
/// spelling; the tests assert that each reference resolves and that each row
/// is referenced, so a typo in either direction fails the build.
pub const options = [_]Opt{
    .{ .name = "--abandoned", .spell = "--abandoned=HOW", .text = "what an abandoned package does: ignore, report or fail" },
    .{ .name = "--absolute", .spell = "--absolute", .text = "print a *-dir value as an absolute path" },
    .{ .name = "--after", .spell = "--after=NAME", .text = "insert the new repository after this one" },
    .{ .name = "--all", .spell = "-a, --all", .text = "every installed package, with its newest version" },
    .{ .name = "--apcu", .spell = "--apcu", .text = "memoise class lookups in APCu" },
    .{ .name = "--apcu-autoloader", .spell = "--apcu-autoloader", .text = "memoise class lookups in APCu" },
    .{ .name = "--apcu-autoloader-prefix", .spell = "--apcu-autoloader-prefix=P", .text = "a prefix for the APCu cache; implies --apcu-autoloader" },
    .{ .name = "--apcu-prefix", .spell = "--apcu-prefix=P", .text = "a prefix for the APCu cache; implies --apcu" },
    .{ .name = "--append", .spell = "--append", .text = "add at the END (lowest priority) rather than the front" },
    .{ .name = "--audit", .spell = "--audit", .text = "audit the installed tree when the install finishes" },
    .{ .name = "--audit-format", .spell = "--audit-format=F", .text = "that audit's format: table, plain, json or summary", .dflt = "\"summary\"" },
    .{ .name = "--auth", .spell = "-a, --auth", .text = "read or write auth.json rather than composer.json" },
    .{ .name = "--author", .spell = "--author=NAME", .text = "the author line to write" },
    .{ .name = "--autoload", .spell = "-a, --autoload=DIR", .text = "a PSR-4 mapping from the package namespace to this directory" },
    .{ .name = "--available", .spell = "-a, --available", .text = "what the repositories offer, rather than what is installed" },
    .{ .name = "--before", .spell = "--before=NAME", .text = "insert the new repository before this one" },
    .{ .name = "--bump-after-update", .spell = "--bump-after-update[=dev|no-dev]", .text = "run bump over whatever moved", .dflt = "false" },
    .{ .name = "--by-package", .spell = "--by-package", .text = "group by the package doing the suggesting (the default)" },
    .{ .name = "--by-suggestion", .spell = "--by-suggestion", .text = "group by the package being suggested" },
    .{ .name = "--check", .spell = "--check", .text = "compare instead of writing, and exit non-zero on a difference" },
    .{ .name = "--check-lock", .spell = "--check-lock", .text = "check the lock even when config.lock is false" },
    .{ .name = "--classmap-authoritative", .spell = "-a, --classmap-authoritative", .text = "the classmap is the whole truth; never fall back to the filesystem" },
    .{ .name = "--constrained", .spell = "--constrained", .text = "only packages held back by a constraint in composer.json" },
    .{ .name = "--cooldown-period", .spell = "--cooldown-period=DAYS", .text = "override policy.cooldown.period for this run; 0 disables it" },
    .{ .name = "--debug", .spell = "--debug", .text = "the completion script's own tracing" },
    .{ .name = "--description", .spell = "--description=TEXT", .text = "the description to write" },
    .{ .name = "--dev", .spell = "--dev", .text = "include require-dev (the default; present for symmetry)" },
    .{ .name = "--dev-only", .spell = "-D, --dev-only", .text = "bump only what require-dev asks for" },
    .{ .name = "--diff", .spell = "--diff", .text = "print what differs rather than only whether it does" },
    .{ .name = "--dir", .spell = "--dir=DIR", .text = "write the archive into this directory" },
    .{ .name = "--direct", .spell = "-D, --direct", .text = "only the packages the root package requires itself" },
    .{ .name = "--download-only", .spell = "--download-only", .text = "fill the cache and stop; write no vendor tree" },
    .{ .name = "--editor", .spell = "-e, --editor", .text = "open the file in $EDITOR" },
    .{ .name = "--dry-run", .spell = "--dry-run", .text = "report what would happen and write nothing" },
    .{ .name = "--file", .spell = "-f, --file=FILE", .text = "act on this file instead of the default one" },
    .{ .name = "--fixed", .spell = "--fixed", .text = "write the exact version, not a caret range" },
    .{ .name = "--force", .spell = "-f, --force", .text = "reinstall a package already at the locked reference" },
    .{ .name = "--format", .spell = "-f, --format=FORMAT", .text = "text (the default) or json", .dflt = "\"text\"" },
    .{ .name = "--gc", .spell = "--gc", .text = "collect expired entries only — REFUSED, see Notes" },
    .{ .name = "--global", .spell = "-g, --global", .text = "act on $COMPOSER_HOME rather than this project" },
    .{ .name = "--homepage", .spell = "-H, --homepage", .text = "the homepage rather than the repository url" },
    .{ .name = "--ignore", .spell = "--ignore=NAME", .text = "leave this package out (repeatable, wildcards allowed)", .multi = true },
    .{ .name = "--ignore-filters", .spell = "--ignore-filters", .text = "archive everything, ignoring .gitignore and archive.exclude" },
    .{ .name = "--ignore-lock", .spell = "--ignore-lock", .text = "resolve afresh rather than installing the package's own lock" },
    .{ .name = "--ignore-platform-req", .spell = "--ignore-platform-req=NAME", .text = "do not enforce this php/ext-* requirement (repeatable; `php+` for php and up)", .multi = true },
    .{ .name = "--ignore-platform-reqs", .spell = "--ignore-platform-reqs", .text = "do not enforce any php/ext-* requirement" },
    .{ .name = "--ignore-severity", .spell = "--ignore-severity=LEVEL", .text = "pass over advisories at this severity (repeatable)", .multi = true },
    .{ .name = "--ignore-unreachable", .spell = "--ignore-unreachable", .text = "a source that will not answer is not an error" },
    .{ .name = "--ignore-unsupported", .spell = "--ignore-unsupported", .text = "carry on past a declaration this tool does not model" },
    .{ .name = "--install", .spell = "--install", .text = "install the resolved tree as well as writing the lock" },
    .{ .name = "--installed", .spell = "-i, --installed", .text = "installed packages only (the default; present for symmetry)" },
    .{ .name = "--interactive", .spell = "-i, --interactive", .text = "choose from the packages that can move" },
    .{ .name = "--json", .spell = "-j, --json", .text = "read the value as JSON (extra.*, policy.* and audit.ignore* only)" },
    .{ .name = "--latest", .spell = "-l, --latest", .text = "add the newest installable version to every row" },
    .{ .name = "--license", .spell = "-l, --license=SPDX", .text = "the licence to write" },
    .{ .name = "--list", .spell = "-l, --list", .text = "list what there is, and do nothing else" },
    .{ .name = "--lock", .spell = "--lock", .text = "read composer.lock instead of the installed tree" },
    .{ .name = "--locked", .spell = "--locked", .text = "answer from composer.lock instead of vendor/" },
    .{ .name = "--major-only", .spell = "-M, --major-only", .text = "only packages whose newest release is a major move" },
    .{ .name = "--merge", .spell = "-m, --merge", .text = "merge into the current value rather than replacing it" },
    .{ .name = "--minimal-changes", .spell = "-m, --minimal-changes", .text = "move only what has to move" },
    .{ .name = "--minor-only", .spell = "-m, --minor-only", .text = "only packages whose newest release is a minor move" },
    .{ .name = "--name", .spell = "--name=VENDOR/PKG", .text = "the package name to write" },
    .{ .name = "--name-only", .spell = "-N, --name-only", .text = "names alone, one per line" },
    .{ .name = "--no-audit", .spell = "--no-audit", .text = "skip the audit this command would otherwise run" },
    .{ .name = "--no-autoloader", .spell = "--no-autoloader", .text = "place the packages and generate nothing" },
    .{ .name = "--no-blocking", .spell = "--no-blocking", .text = "let every policy through for this run, cooldown included" },
    .{ .name = "--no-check-all", .spell = "--no-check-all", .text = "do not report a constraint that is too strict or too loose" },
    .{ .name = "--no-check-lock", .spell = "--no-check-lock", .text = "do not check whether the lock is current" },
    .{ .name = "--no-check-publish", .spell = "--no-check-publish", .text = "do not report what would stop a publish" },
    .{ .name = "--no-check-version", .spell = "--no-check-version", .text = "do not warn about a `version` key" },
    .{ .name = "--no-cooldown", .spell = "--no-cooldown", .text = "ignore the cooldown policy for this run; the others still apply" },
    .{ .name = "--no-dev", .spell = "--no-dev", .text = "leave require-dev out" },
    .{ .name = "--no-dev-only", .spell = "-R, --no-dev-only", .text = "bump only what require asks for" },
    .{ .name = "--frozen-lockfile", .spell = "--frozen-lockfile", .text = "install exactly what ppkg.lock says; fail if it is stale" },
    .{ .name = "--no-install", .spell = "--no-install", .text = "re-lock, and do not touch vendor/" },
    .{ .name = "--no-lock", .spell = "--no-lock", .text = "write no composer.lock for the new project" },
    .{ .name = "--no-network", .spell = "--no-network", .text = "skip every check that would leave this machine" },
    .{ .name = "--no-progress", .spell = "--no-progress", .text = "drop the per-package lines, keep the summary" },
    .{ .name = "--no-scripts", .spell = "--no-scripts", .text = "run none of the project's scripts" },
    .{ .name = "--no-security-blocking", .spell = "--no-security-blocking", .text = "deprecated spelling of --no-blocking" },
    .{ .name = "--no-suggest", .spell = "--no-suggest", .text = "accepted and inert, as Composer's is" },
    .{ .name = "--no-update", .spell = "--no-update", .text = "edit composer.json only; implies --no-install" },
    .{ .name = "--no-update-with-dependencies", .spell = "--no-update-with-dependencies", .text = "do not let inherited dependencies move" },
    .{ .name = "--offline", .spell = "--offline", .text = "skip the packagist reachability check" },
    .{ .name = "--only-name", .spell = "-N, --only-name", .text = "match package NAMES only, not descriptions" },
    .{ .name = "--only-vendor", .spell = "-O, --only-vendor", .text = "report the matching vendors, not their packages" },
    .{ .name = "--optimize", .spell = "-o, --optimize", .text = "scan the psr-0/psr-4 roots into the classmap" },
    .{ .name = "--optimize-autoloader", .spell = "-o, --optimize-autoloader", .text = "scan the psr-0/psr-4 roots into the classmap" },
    .{ .name = "--outdated", .spell = "-o, --outdated", .text = "only the rows with something newer" },
    .{ .name = "--patch-only", .spell = "--patch-only", .text = "hold every package to its patch line" },
    .{ .name = "--path", .spell = "-P, --path", .text = "where each package sits on disk" },
    .{ .name = "--php", .spell = "--php=VERSION", .text = "answer for this php version rather than the running one" },
    .{ .name = "--platform", .spell = "-p, --platform", .text = "the platform packages: php, ext-*, lib-*" },
    .{ .name = "--prefer-dist", .spell = "--prefer-dist", .text = "take the published archive (the default)" },
    .{ .name = "--prefer-install", .spell = "--prefer-install=WHICH", .text = "dist, source or auto" },
    .{ .name = "--prefer-lowest", .spell = "--prefer-lowest", .text = "take the floor of every constraint" },
    .{ .name = "--prefer-source", .spell = "--prefer-source", .text = "take a working copy, with its VCS metadata" },
    .{ .name = "--prefer-stable", .spell = "--prefer-stable", .text = "prefer a stable release where one satisfies the constraint" },
    .{ .name = "--prune", .spell = "--prune", .text = "drop build.zig.zon dependencies ppkg.json does not name" },
    .{ .name = "--raw", .spell = "--raw", .text = "no frame: the same lines with nothing drawn round them" },
    .{ .name = "--recursive", .spell = "-r, --recursive", .text = "follow each dependent up to the root project" },
    .{ .name = "--refresh", .spell = "--refresh", .text = "re-read the repositories rather than answering from the cache" },
    .{ .name = "--repository", .spell = "--repository=URL", .text = "a repository to look the package up in (repeatable)", .multi = true },
    .{ .name = "--require", .spell = "--require=PKG:C", .text = "a dependency to write as well (repeatable)", .multi = true },
    .{ .name = "--require-checksums", .spell = "--require-checksums", .text = "refuse a dist the lock records no checksum for" },
    .{ .name = "--require-dev", .spell = "--require-dev=PKG:C", .text = "a require-dev entry to write (repeatable)", .multi = true },
    .{ .name = "--root-reqs", .spell = "--root-reqs", .text = "restrict the update to the root package's own requirements" },
    .{ .name = "--self", .spell = "-s, --self", .text = "the root package, rather than its dependencies" },
    .{ .name = "--short", .spell = "--short", .text = "each command by name, description and aliases only" },
    .{ .name = "--show", .spell = "-s, --show", .text = "print the url instead of opening it" },
    .{ .name = "--sort-by-age", .spell = "-A, --sort-by-age", .text = "oldest installed release first, with its age" },
    .{ .name = "--sort-packages", .spell = "--sort-packages", .text = "keep the require block sorted" },
    .{ .name = "--source", .spell = "--source", .text = "say which file each value came from" },
    .{ .name = "--stability", .spell = "-s, --stability=S", .text = "the minimum-stability to write" },
    .{ .name = "--strict", .spell = "--strict", .text = "exit non-zero when there is anything to report" },
    .{ .name = "--strict-ambiguous", .spell = "--strict-ambiguous", .text = "exit 2 when one class is found in more than one file" },
    .{ .name = "--strict-psr", .spell = "--strict-psr", .text = "exit non-zero when a class is not where psr-4 says" },
    .{ .name = "--strict-psr-autoloader", .spell = "--strict-psr-autoloader", .text = "the same check, on the install path" },
    .{ .name = "--timeout", .spell = "--timeout=SECONDS", .text = "cap a script's run time — REFUSED, see Notes" },
    .{ .name = "--tree", .spell = "-t, --tree", .text = "draw the walk as a tree" },
    .{ .name = "--type", .spell = "--type=TYPE", .text = "restrict to one package type" },
    .{ .name = "--unset", .spell = "--unset", .text = "remove the key" },
    .{ .name = "--unused", .spell = "--unused", .text = "also drop every locked package nothing else requires" },
    .{ .name = "--update-no-dev", .spell = "--update-no-dev", .text = "run the update that follows with --no-dev" },
    .{ .name = "--update-with-all-dependencies", .spell = "-W, --update-with-all-dependencies", .text = "let every inherited dependency move, root requirements included" },
    .{ .name = "--update-with-dependencies", .spell = "-w, --update-with-dependencies", .text = "let inherited dependencies move with the named ones" },
    .{ .name = "--with", .spell = "--with=PKG:C", .text = "a constraint for this run only, written nowhere (repeatable)", .multi = true },
    .{ .name = "--with-all-dependencies", .spell = "-W, --with-all-dependencies", .text = "let every inherited dependency move, root requirements included" },
    .{ .name = "--with-dependencies", .spell = "-w, --with-dependencies", .text = "let inherited dependencies move with the named ones" },
    .{ .name = "--with-dev-branches", .spell = "--with-dev-branches", .text = "consider dev-* branches as candidate versions" },
};

pub const commands = [_]Command{
    .{
        .words = &.{"install"},
        .usage = "ppkg install [options] [--] [<path>]",
        .about = "build vendor/ from composer.lock — no resolution",
        .args = &.{
            .{ .name = "path", .text = "the project directory; the current one by default" },
        },
        .opts = &.{
            "--apcu-autoloader",
            "--apcu-autoloader-prefix",
            "--audit",
            "--audit-format",
            "--classmap-authoritative",
            "--dev",
            "--download-only",
            "--dry-run",
            "--force",
            "--ignore-platform-req",
            "--ignore-platform-reqs",
            "--ignore-unsupported",
            "--no-autoloader",
            "--no-blocking",
            "--no-dev",
            "--no-install",
            "--no-progress",
            "--no-security-blocking",
            "--no-suggest",
            "--optimize",
            "--optimize-autoloader",
            "--prefer-dist",
            "--prefer-install",
            "--prefer-source",
            "--require-checksums",
            "--strict-psr",
            "--strict-psr-autoloader",
        },
        .over = &.{
            .{ .name = "--optimize", .spell = "--optimize", .text = "scan the psr-0/psr-4 roots into the classmap; `-o` here is --optimize-autoloader, as it is under Composer" },
        },
        .notes = &.{
            "`--require-checksums` refuses a dist the lock records no checksum for; without it the count of unverified archives is reported and the install proceeds.",
            "Set BOOT_CACHE aside: this command never resolves. A composer.json newer than the lock is reported, not acted on.",
        },
    },
    .{
        .words = &.{ "update", "upgrade", "u" },
        .usage = "ppkg update [options] [--] [<path>|<package>…]",
        .about = "resolve composer.json and WRITE composer.lock",
        .args = &.{
            .{ .name = "path", .text = "the project directory, when no package is named" },
            .{ .name = "package", .text = "move only these packages; `vendor/name:^2.0` constrains this run alone", .array = true },
        },
        .opts = &.{
            "--apcu-autoloader",
            "--apcu-autoloader-prefix",
            "--audit-format",
            "--bump-after-update",
            "--classmap-authoritative",
            "--dev",
            "--dry-run",
            "--ignore-platform-req",
            "--ignore-platform-reqs",
            "--ignore-unsupported",
            "--install",
            "--interactive",
            "--lock",
            "--minimal-changes",
            "--no-audit",
            "--no-autoloader",
            "--no-blocking",
            "--no-cooldown",
            "--no-dev",
            "--no-install",
            "--no-progress",
            "--no-security-blocking",
            "--no-suggest",
            "--optimize-autoloader",
            "--patch-only",
            "--prefer-dist",
            "--prefer-install",
            "--prefer-lowest",
            "--prefer-source",
            "--prefer-stable",
            "--refresh",
            "--root-reqs",
            "--strict-psr-autoloader",
            "--with",
            "--with-all-dependencies",
            "--with-dependencies",
            "--with-dev-branches",
        },
        .over = &.{
            .{ .name = "--lock", .spell = "--lock", .text = "rewrite composer.lock without moving any version" },
        },
    },
    .{
        .words = &.{ "require", "req", "r" },
        .usage = "ppkg require [options] [--] <package>[:<constraint>]…",
        .about = "add a dependency, re-lock and install",
        .args = &.{
            .{ .name = "package", .text = "`vendor/name` or `vendor/name:^1.2`", .required = true, .array = true },
        },
        .opts = &.{
            "--apcu-autoloader",
            "--apcu-autoloader-prefix",
            "--audit-format",
            "--classmap-authoritative",
            "--dev",
            "--dry-run",
            "--fixed",
            "--ignore-platform-req",
            "--ignore-platform-reqs",
            "--ignore-unsupported",
            "--minimal-changes",
            "--no-audit",
            "--no-blocking",
            "--no-cooldown",
            "--no-install",
            "--no-progress",
            "--no-security-blocking",
            "--no-suggest",
            "--no-update",
            "--optimize-autoloader",
            "--prefer-dist",
            "--prefer-install",
            "--prefer-lowest",
            "--prefer-source",
            "--prefer-stable",
            "--refresh",
            "--sort-packages",
            "--update-no-dev",
            "--update-with-all-dependencies",
            "--update-with-dependencies",
            "--with-all-dependencies",
            "--with-dependencies",
        },
        .over = &.{
            .{ .name = "--with-dependencies", .spell = "--with-dependencies", .text = "let inherited dependencies move with the named ones" },
            .{ .name = "--with-all-dependencies", .spell = "--with-all-dependencies", .text = "let every inherited dependency move, root requirements included" },
        },
        .notes = &.{
            "A positional path is not accepted here, because a bare argument is a PACKAGE NAME. Use -d.",
        },
    },
    .{
        .words = &.{ "remove", "rm" },
        .usage = "ppkg remove [options] [--] <package>…",
        .about = "drop a dependency, re-lock and install",
        .args = &.{
            .{ .name = "package", .text = "the package to remove", .required = true, .array = true },
        },
        .opts = &.{
            "--apcu-autoloader",
            "--apcu-autoloader-prefix",
            "--audit-format",
            "--classmap-authoritative",
            "--dev",
            "--dry-run",
            "--ignore-platform-req",
            "--ignore-platform-reqs",
            "--ignore-unsupported",
            "--minimal-changes",
            "--no-audit",
            "--no-blocking",
            "--no-cooldown",
            "--no-install",
            "--no-progress",
            "--no-security-blocking",
            "--no-update",
            "--no-update-with-dependencies",
            "--optimize-autoloader",
            "--refresh",
            "--unused",
            "--update-no-dev",
            "--update-with-all-dependencies",
            "--update-with-dependencies",
            "--with-all-dependencies",
        },
        .over = &.{
            .{ .name = "--with-all-dependencies", .spell = "--with-all-dependencies", .text = "let every inherited dependency move, root requirements included" },
        },
        .notes = &.{
            "A positional path is not accepted here, because a bare argument is a PACKAGE NAME. Use -d.",
        },
    },
    .{
        .words = &.{"reinstall"},
        .usage = "ppkg reinstall [options] [--] <package>…",
        .about = "delete a package so the next install replaces it",
        .args = &.{
            .{ .name = "package", .text = "the package to reinstall; a wildcard (*) is allowed", .required = true, .array = true },
        },
        .opts = &.{
            "--apcu-autoloader",
            "--apcu-autoloader-prefix",
            "--classmap-authoritative",
            "--ignore-platform-req",
            "--ignore-platform-reqs",
            "--no-autoloader",
            "--no-progress",
            "--optimize-autoloader",
            "--prefer-dist",
            "--prefer-install",
            "--prefer-source",
            "--type",
        },
        .over = &.{
            .{ .name = "--type", .spell = "--type=TYPE", .text = "reinstall every installed package of this type (repeatable)", .multi = true },
        },
    },
    .{
        .words = &.{ "autoload", "dump-autoload", "dump" },
        .usage = "ppkg autoload [options] [--] [<path>]",
        .about = "regenerate vendor/composer/autoload_*.php — no network",
        .args = &.{
            .{ .name = "path", .text = "the project directory" },
        },
        .opts = &.{
            "--apcu",
            "--apcu-prefix",
            "--check",
            "--classmap-authoritative",
            "--dev",
            "--dry-run",
            "--ignore-platform-req",
            "--ignore-platform-reqs",
            "--no-dev",
            "--optimize",
            "--strict-ambiguous",
            "--strict-psr",
        },
        .notes = &.{
            "The dev mode comes from vendor/composer/installed.json, not from this command line: the last install decided it.",
        },
    },
    .{
        .words = &.{"resolve"},
        .usage = "ppkg resolve [options] [--] [<path>]",
        .about = "resolve composer.json against the repositories, writing nothing",
        .args = &.{
            .{ .name = "path", .text = "the project directory" },
        },
        .opts = &.{
            "--check",
            "--ignore-unsupported",
            "--no-dev",
            "--refresh",
            "--with-dev-branches",
        },
        .notes = &.{
            "ppkg's own: Composer has no command that resolves without installing. `--check` diffs the result against composer.lock.",
        },
    },
    .{
        .words = &.{"lock"},
        .usage = "ppkg lock [options] [--] [<path>]",
        .about = "is composer.lock in canonical form",
        .args = &.{
            .{ .name = "path", .text = "the project directory" },
        },
        .opts = &.{
            "--check",
            "--diff",
        },
        .notes = &.{
            "ppkg's own. It compares the lock against the bytes this tool would write for the same resolution.",
        },
    },
    .{
        .words = &.{"outdated"},
        .usage = "ppkg outdated [options] [--] [<path>|<package>]",
        .about = "compare installed versions against the repositories",
        .args = &.{
            .{ .name = "path", .text = "the project directory" },
            .{ .name = "package", .text = "one package, or a name with a wildcard (*)" },
        },
        .opts = &.{
            "--all",
            "--constrained",
            "--cooldown-period",
            "--direct",
            "--format",
            "--ignore",
            "--ignore-platform-req",
            "--ignore-platform-reqs",
            "--locked",
            "--major-only",
            "--minor-only",
            "--no-dev",
            "--outdated",
            "--patch-only",
            "--sort-by-age",
            "--strict",
            "--with-dev-branches",
        },
        .over = &.{
            .{ .name = "--patch-only", .spell = "-p, --patch-only", .text = "hold every package to its patch line" },
        },
    },
    .{
        .words = &.{ "show", "info" },
        .usage = "ppkg show [options] [--] [<package> [<version>]]",
        .about = "what is installed, or one package in detail",
        .args = &.{
            .{ .name = "package", .text = "the package to inspect, or a name with a wildcard (*)" },
            .{ .name = "version", .text = "a version or constraint to inspect" },
        },
        .opts = &.{
            "--all",
            "--available",
            "--cooldown-period",
            "--direct",
            "--format",
            "--ignore",
            "--ignore-platform-req",
            "--ignore-platform-reqs",
            "--installed",
            "--latest",
            "--locked",
            "--major-only",
            "--minor-only",
            "--name-only",
            "--no-dev",
            "--outdated",
            "--patch-only",
            "--path",
            "--platform",
            "--self",
            "--sort-by-age",
            "--strict",
            "--tree",
        },
        .over = &.{
            .{ .name = "--all", .spell = "--all", .text = "every installed package, with its newest version" },
        },
        .notes = &.{
            "The licence line prints the SPDX IDENTIFIER, not Composer's resolved name and url.",
        },
    },
    .{
        .words = &.{ "why", "depends" },
        .usage = "ppkg why [options] [--] <package>",
        .about = "which installed packages require it",
        .args = &.{
            .{ .name = "package", .text = "the package to explain", .required = true },
        },
        .opts = &.{
            "--locked",
            "--recursive",
            "--tree",
        },
    },
    .{
        .words = &.{ "prohibits", "why-not" },
        .usage = "ppkg prohibits [options] [--] <package> <version>",
        .about = "what stands in the way of that version",
        .args = &.{
            .{ .name = "package", .text = "the package", .required = true },
            .{ .name = "version", .text = "the version or constraint asked about", .required = true },
        },
        .opts = &.{
            "--locked",
            "--recursive",
            "--tree",
        },
        .notes = &.{
            "Answered from the installed tree alone: Composer also looks the asked-for version up remotely and adds what it finds to the walk.",
        },
    },
    .{
        .words = &.{ "licenses", "license" },
        .usage = "ppkg licenses [options] [--] [<path>]",
        .about = "licence summary of what is installed",
        .args = &.{
            .{ .name = "path", .text = "the project directory" },
        },
        .opts = &.{
            "--format",
            "--locked",
            "--no-dev",
        },
    },
    .{
        .words = &.{ "suggests", "suggest" },
        .usage = "ppkg suggests [options] [--] [<package>…]",
        .about = "optional companions that are not installed",
        .args = &.{
            .{ .name = "package", .text = "limit the report to these packages", .array = true },
        },
        .opts = &.{
            "--all",
            "--by-package",
            "--by-suggestion",
            "--list",
            "--no-dev",
        },
        .over = &.{
            .{ .name = "--all", .spell = "-a, --all", .text = "every suggestion, including ones already installed" },
            .{ .name = "--list", .spell = "--list", .text = "the suggested package names alone, one per line" },
        },
    },
    .{
        .words = &.{ "fund", "funding" },
        .usage = "ppkg fund [options] [--] [<path>]",
        .about = "how to support the installed packages",
        .args = &.{
            .{ .name = "path", .text = "the project directory" },
        },
        .opts = &.{
            "--format",
        },
    },
    .{
        .words = &.{"audit"},
        .usage = "ppkg audit [options] [--] [<path>]",
        .about = "security advisories against the locked versions",
        .args = &.{
            .{ .name = "path", .text = "the project directory" },
        },
        .opts = &.{
            "--abandoned",
            "--direct",
            "--format",
            "--ignore-severity",
            "--ignore-unreachable",
            "--locked",
            "--no-dev",
        },
        .over = &.{
            .{ .name = "--format", .spell = "-f, --format=FORMAT", .text = "table (the default), plain, json or summary", .dflt = "\"table\"" },
        },
        .notes = &.{
            "The summary line names `composer audit`, verbatim as Composer prints it; the resolver's own report says `ppkg audit`.",
            "`--format=text` is refused here, where it is accepted on `show` and `outdated`: this command's set is Composer's own for `audit`.",
        },
    },
    .{
        .words = &.{ "search", "find" },
        .usage = "ppkg search [options] [--] <terms>…",
        .about = "look a package up on packagist",
        .args = &.{
            .{ .name = "terms", .text = "one or more words to search for", .required = true, .array = true },
        },
        .opts = &.{
            "--format",
            "--only-name",
            "--only-vendor",
            "--type",
        },
        .over = &.{
            .{ .name = "--type", .spell = "-t, --type=TYPE", .text = "restrict to one package type" },
        },
    },
    .{
        .words = &.{"status"},
        .usage = "ppkg status [options] [--] [<path>]",
        .about = "which installed packages differ from the lock",
        .args = &.{
            .{ .name = "path", .text = "the project directory" },
        },
        .opts = &.{
            "--no-scripts",
        },
    },
    .{
        .words = &.{"validate"},
        .usage = "ppkg validate [options] [--] [<path>]",
        .about = "check composer.json for mistakes that break installs later",
        .args = &.{
            .{ .name = "path", .text = "the project directory, or the manifest itself" },
        },
        .opts = &.{
            "--check-lock",
            "--no-check-all",
            "--no-check-lock",
            "--no-check-publish",
            "--no-check-version",
            "--strict",
            "--with-dependencies",
        },
        .over = &.{
            .{ .name = "--with-dependencies", .spell = "-A, --with-dependencies", .text = "validate every installed dependency's manifest too" },
        },
        .notes = &.{
            "Weaker than `composer validate`, and it says so in its own output: the schema is checked by hand here, not against res/composer-schema.json.",
        },
    },
    .{
        .words = &.{ "check-platform-reqs", "platform" },
        .usage = "ppkg check-platform-reqs [options]",
        .about = "does this machine satisfy every php/ext-* requirement",
        .opts = &.{
            "--format",
            "--lock",
            "--no-dev",
            "--php",
        },
        .notes = &.{
            "Exit 2 means a requirement is ABSENT, which is Composer's meaning. It collides with this tool's usage code; the command's meaning wins.",
        },
    },
    .{
        .words = &.{ "browse", "home" },
        .usage = "ppkg browse [options] [--] [<package>…]",
        .about = "open a package's repository in a browser",
        .args = &.{
            .{ .name = "package", .text = "the package, or none for the root package", .array = true },
        },
        .opts = &.{
            "--homepage",
            "--show",
        },
    },
    .{
        .words = &.{"archive"},
        .usage = "ppkg archive [options] [--] [<path>]",
        .about = "write this project out as a tar or zip",
        .args = &.{
            .{ .name = "path", .text = "the project directory" },
        },
        .opts = &.{
            "--dir",
            "--file",
            "--format",
            "--ignore-filters",
        },
        .over = &.{
            .{ .name = "--format", .spell = "-f, --format=FORMAT", .text = "tar (the default), tar.gz, tar.bz2 or zip" },
            .{ .name = "--file", .spell = "--file=NAME", .text = "the archive's file name; the format is appended to it" },
        },
        .notes = &.{
            "Project-only: Composer can archive a NAMED dependency, which means resolving and downloading it.",
        },
    },
    .{
        .words = &.{"exec"},
        .usage = "ppkg exec [options] [--] [<binary> [<args>…]]",
        .about = "run a binary from the project's bin dir",
        .args = &.{
            .{ .name = "binary", .text = "the binary to run" },
            .{ .name = "args", .text = "passed to it untouched", .array = true },
        },
        .opts = &.{
            "--list",
        },
        .over = &.{
            .{ .name = "--list", .spell = "-l, --list", .text = "the binaries this project's dependencies installed" },
        },
        .notes = &.{
            "The global flags are read only BEFORE the binary's name; everything after it belongs to the program.",
        },
    },
    .{
        .words = &.{ "run-script", "run", "script" },
        .usage = "ppkg run-script [options] [--] [<script> [<args>…]]",
        .about = "run one entry from the project's scripts block",
        .args = &.{
            .{ .name = "script", .text = "the script to run" },
            .{ .name = "args", .text = "passed to the script", .array = true },
        },
        .opts = &.{
            "--dev",
            "--list",
            "--no-dev",
            "--timeout",
        },
        .over = &.{
            .{ .name = "--dev", .spell = "--dev", .text = "COMPOSER_DEV_MODE=1 for this run (the default)" },
            .{ .name = "--no-dev", .spell = "--no-dev", .text = "COMPOSER_DEV_MODE=0 for this run" },
            .{ .name = "--list", .spell = "-l, --list", .text = "the scripts this project declares, with their descriptions" },
        },
        .notes = &.{
            "`--timeout` is refused rather than accepted and ignored: nothing here stops a script that overruns.",
            "A script is also a command of its own name — `ppkg <script>` — see `ppkg list`.",
        },
    },
    .{
        .words = &.{"init"},
        .usage = "ppkg init [options]",
        .about = "write a new composer.json, asking as composer init does",
        .opts = &.{
            "--author",
            "--autoload",
            "--description",
            "--force",
            "--homepage",
            "--license",
            "--name",
            "--repository",
            "--require",
            "--require-dev",
            "--stability",
            "--type",
        },
        .over = &.{
            .{ .name = "--type", .spell = "--type=TYPE", .text = "the package type to write: library, project, metapackage…" },
            .{ .name = "--homepage", .spell = "--homepage=URL", .text = "the homepage to write" },
            .{ .name = "--force", .spell = "-f, --force", .text = "overwrite an existing composer.json" },
        },
    },
    .{
        .words = &.{"config"},
        .usage = "ppkg config [options] [--] [<key> [<value>…]]",
        .about = "read or write one composer.json key",
        .args = &.{
            .{ .name = "key", .text = "the setting, dotted: `config.vendor-dir`" },
            .{ .name = "value", .text = "the value to write", .array = true },
        },
        .opts = &.{
            "--absolute",
            "--append",
            "--auth",
            "--editor",
            "--file",
            "--global",
            "--json",
            "--list",
            "--merge",
            "--source",
            "--unset",
        },
        .over = &.{
            .{ .name = "--list", .spell = "-l, --list", .text = "every setting and its value" },
            .{ .name = "--file", .spell = "-f, --file=FILE", .text = "read or write this manifest rather than the project's" },
        },
    },
    .{
        .words = &.{ "repository", "repo" },
        .usage = "ppkg repository [options] [--] [<action> [<name> [<url>]]]",
        .about = "list/add/remove/set-url/get-url/enable/disable a repositories entry",
        .args = &.{
            .{ .name = "action", .text = "list, add, remove, set-url, get-url, enable or disable", .dflt = "\"list\"" },
            .{ .name = "name", .text = "the repository's name" },
            .{ .name = "url", .text = "its url, for add and set-url" },
        },
        .opts = &.{
            "--after",
            "--append",
            "--before",
            "--file",
            "--global",
        },
        .notes = &.{
            "ppkg's own: Composer edits `repositories` through `config`, which this also supports.",
        },
    },
    .{
        .words = &.{"policy"},
        .usage = "ppkg policy [options] [--] <action> [<args>…]",
        .about = "record a dependency-policy source",
        .args = &.{
            .{ .name = "action", .text = "add-source, remove-source or list", .required = true },
            .{ .name = "args", .text = "that action's own arguments", .array = true },
        },
        .opts = &.{
            "--file",
            "--global",
        },
        .notes = &.{
            "Recorded, NOT enforced: nothing in this tool reads a policy source back when it resolves.",
        },
    },
    .{
        .words = &.{"bump"},
        .usage = "ppkg bump [options] [--] [<package>…]",
        .about = "raise each constraint to the installed version",
        .args = &.{
            .{ .name = "package", .text = "limit the bump to these", .array = true },
        },
        .opts = &.{
            "--dev-only",
            "--dry-run",
            "--no-dev-only",
        },
        .notes = &.{
            "A `dev-` locked package is left alone: Composer reads extra.branch-alias and bumps to the aliased version.",
        },
    },
    .{
        .words = &.{ "clear-cache", "clearcache", "cc" },
        .usage = "ppkg clear-cache [options]",
        .about = "empty the download and metadata cache",
        .opts = &.{
            "--gc",
            "--no-scripts",
        },
        .notes = &.{
            "`--gc` is refused rather than run as a no-op: Composer expires three cache directories by their own rules, and this keeps those roles in one root.",
        },
    },
    .{
        .words = &.{ "diagnose", "doctor" },
        .usage = "ppkg diagnose [options] [--] [<path>]",
        .about = "can this machine and this project do the work",
        .args = &.{
            .{ .name = "path", .text = "the project directory" },
        },
        .opts = &.{
            "--no-network",
            "--offline",
        },
    },
    .{
        .words = &.{ "create-project", "create" },
        .usage = "ppkg create-project [options] [--] <package> [<directory> [<version>]]",
        .about = "start a new project from a package",
        .args = &.{
            .{ .name = "package", .text = "the package to install", .required = true },
            .{ .name = "directory", .text = "where to put it" },
            .{ .name = "version", .text = "the version to take" },
        },
        .opts = &.{
            "--ignore-lock",
            "--no-dev",
            "--no-install",
            "--no-lock",
            "--no-scripts",
        },
        .notes = &.{
            "Composer has twenty-four options here and this takes five. Refused by name, not ignored: --add-repository, --ask, --audit-format, --dev, --ignore-platform-req, --ignore-platform-reqs, --no-audit, --no-blocking, --no-cooldown, --no-custom-installers, --no-progress, --no-secure-http, --no-security-blocking, --prefer-dist, --prefer-install, --prefer-source, --remove-vcs, --repository, --repository-url, --require, --stability, --keep-vcs.",
        },
    },
    .{
        .words = &.{ "self-update", "selfupdate" },
        .usage = "ppkg self-update [options]",
        .about = "is a newer release out, and how to get it",
        .opts = &.{
            "--check",
        },
        .over = &.{
            .{ .name = "--check", .spell = "--check", .text = "accepted and inert: this command only ever reports" },
        },
        .notes = &.{
            "It reports and never overwrites: the binary belongs to Homebrew, an installer or a build tree. So every flag that would change or revert an installation is refused by name: --1, --2, --2.2, --clean-backups, --no-progress, --preview, --rollback, --set-channel-only, --snapshot, --stable, --update-keys.",
        },
    },
    .{
        .words = &.{"global"},
        .usage = "ppkg global <command> [<args>…]",
        .about = "run a command against $COMPOSER_HOME",
        .args = &.{
            .{ .name = "command", .text = "the command to run there", .required = true },
            .{ .name = "args", .text = "its own arguments", .array = true },
        },
    },
    .{
        .words = &.{"completion"},
        .usage = "ppkg completion [--] <shell>",
        .about = "a completion script for bash, zsh or fish",
        .args = &.{
            .{ .name = "shell", .text = "bash, zsh or fish", .required = true },
        },
        .opts = &.{
            "--debug",
        },
    },
    .{
        .words = &.{"zig"},
        .usage = "ppkg zig [options] [--] <action> [<args>…]",
        .about = "manage a Zig project: ppkg.json, ppkg.lock, build.zig.zon",
        .args = &.{
            .{ .name = "action", .text = "init, require, install, update, remove or list" },
            .{ .name = "args", .text = "for require: owner/repo, or owner/repo:constraint; for update and remove: owner/repo" },
        },
        .opts = &.{
            "--dry-run",
            "--frozen-lockfile",
            "--prune",
        },
        .notes = &.{
            "ppkg's own, and the only part of this tool that is not about PHP: Zig's package manager has no name-based install, no version constraint and no update, so these supply them.",
            "`ppkg.json` holds the ranges and `ppkg.lock` the exact commits and hashes — Composer's two files. `build.zig.zon` is GENERATED from the lock: ppkg replaces its `.dependencies` and leaves `.fingerprint`, `.paths` and every comment alone.",
            "`require` with no constraint resolves the newest tag and writes `^major.minor`, as `composer require` does. `install` installs what the lock says and resolves NOTHING, `update` re-resolves, `remove` takes a name back out, and `list` reports what the files say without fetching anything.",
            "`init` adopts a project already managed with `zig fetch --save`: it writes `ppkg.json` and `ppkg.lock` from what `build.zig.zon` already holds, with no network, and it is ADDITIVE — an existing `ppkg.json` keeps every line, where `composer init` overwrites `composer.json`.",
            "Every operation is PARTIAL, as Composer's are: `require`, `remove` and `update <owner/repo>` move only the packages they name and leave every other pin where the lock has it. `update` with no names re-resolves the lot.",
            "Once `ppkg.lock` exists, `install` is faithful to it: a requirement the lock does not hold — or holds at a version the manifest has since ruled out — is refused BY NAME, the way `composer install` refuses one, rather than quietly resolved behind the lock's back. `ppkg zig update <owner/repo>` is the way out, and it is named in the refusal. A project with no lock at all is not refused: it resolves and writes one.",
            "An option an action cannot honour is refused: only `install` takes --frozen-lockfile, only install/update/remove take --prune, and `list` takes neither it nor --dry-run.",
            "`\"require\": { \"zig\": \"^0.17\" }` is checked against `zig version` before anything is resolved, in Composer's algebra — on a 0.x release `^` pins the minor — and a nightly's `-dev.<n>+<hash>` suffix is read as the prerelease `-dev`.",
            "It also writes `ppkg_deps.zig`, one `addImport` per dependency, so `build.zig` needs one line — `@import(\"ppkg_deps.zig\").addAll(b, exe.root_module, .{ .target = target, .optimize = optimize })` — and never a `b.dependency` call. Names in `ppkg.json`'s `lazy` array are asked for with `b.lazyDependency` instead; `modules` overrides the module name to import when it is not the package's own.",
            "A dependency in `build.zig.zon` that `ppkg.json` does not name is NAMED and the install refused, never silently dropped; `--prune` drops it on purpose.",
            "Needs `zig` on PATH ($ZIG overrides): the package hash is a digest the toolchain computes, and a second implementation of it would be wrong the first time either side changed.",
        },
    },
    .{
        .words = &.{"compat"},
        .usage = "ppkg compat [options] [--] [<path>]",
        .about = "can this tool handle this project, or is composer required",
        .args = &.{
            .{ .name = "path", .text = "the project directory" },
        },
        .notes = &.{
            "ppkg's own, and the one to run first: it answers from the manifest without touching the network.",
        },
    },
    .{
        .words = &.{"content-hash"},
        .usage = "ppkg content-hash [--] [<path>]",
        .about = "what composer.lock's content-hash should be, and whether it agrees",
        .args = &.{
            .{ .name = "path", .text = "the project directory" },
        },
        .notes = &.{
            "ppkg's own: Composer exposes this only as a side effect of writing a lock.",
        },
    },
    .{
        .words = &.{"about"},
        .usage = "ppkg about",
        .about = "what this tool is",
    },
    .{
        .words = &.{"list"},
        .usage = "ppkg list [--format FORMAT] [--raw] [--short]",
        .about = "the command index, and this project's scripts",
        .opts = &.{ "--format", "--raw", "--short" },
        .over = &.{
            .{ .name = "--format", .spell = "--format=FORMAT", .text = "txt (the default), xml, json or md — Symfony's four; the default is spelled `txt`, not `text`", .dflt = "\"txt\"" },
            .{ .name = "--raw", .spell = "--raw", .text = "every command as `name  description` and nothing else — no banner, no options, no headings" },
        },
        .notes = &.{
            "`ppkg help <command>` prints one command's options. `ppkg help` and `ppkg --help` print this index, where Composer's `help` with no argument describes the `help` command itself.",
            "--short reaches only --format=json, xml and md, which is where Composer honours it too: Symfony's text descriptor never reads the option, so `composer list --short` is byte-identical to `composer list`.",
        },
    },
    .{
        .words = &.{"help"},
        .usage = "ppkg help [--format FORMAT] [--raw] [--] [<command>]",
        .about = "the options of one command, or the index",
        .args = &.{
            .{ .name = "command", .text = "the command to describe" },
        },
        .opts = &.{ "--format", "--raw" },
        .over = &.{
            .{ .name = "--format", .spell = "--format=FORMAT", .text = "txt (the default), xml, json or md — Symfony's four; the default is spelled `txt`, not `text`", .dflt = "\"txt\"" },
        },
        .notes = &.{
            "A project script is a command too, so `ppkg help <script>` describes it from `scripts-descriptions` and `scripts-aliases`.",
            "--format takes all four of Symfony's shapes, and `-h` wins over a command's own options in either order — so `ppkg show -h --format=xml` describes show, as Composer does.",
            "--raw keeps every section and takes the frame off. Composer's also strips its markup, which MANGLES the usage line of any command with a positional — `composer help show --raw` prints `show [options] [--] [\\ [\\]]`, because `strip_tags` eats `<package>`. This keeps the line.",
            "An unknown option is IGNORED here, which is parity: `composer help --no-such-flag` also exits 0 and prints the screen. Every other command of this tool refuses one.",
        },
    },
};

/// The command `word` names, whichever spelling it is.
pub fn find(word: []const u8) ?Command {
    for (commands) |c| {
        for (c.words) |w| {
            if (std.mem.eql(u8, w, word)) return c;
        }
    }
    return null;
}

/// The pool row for a long spelling.
pub fn optFor(name: []const u8) ?Opt {
    for (options) |o| {
        if (std.mem.eql(u8, o.name, name)) return o;
    }
    return null;
}

/// What `c` prints for `name`: its own row where it has one, else the pool's.
pub fn optOf(c: Command, name: []const u8) ?Opt {
    for (c.over) |o| {
        if (std.mem.eql(u8, o.name, name)) return o;
    }
    return optFor(name);
}

test "an override belongs to a command that lists the option" {
    for (commands) |c| {
        for (c.over) |o| {
            var listed = false;
            for (c.opts) |name| {
                if (std.mem.eql(u8, name, o.name)) listed = true;
            }
            if (!listed) {
                std.debug.print("{s} overrides {s}, which it does not list\n", .{ c.words[0], o.name });
                return error.StrayOverride;
            }
            // An override that repeats the pool in EVERY field says nothing.
            // The differing field is usually the text, but `show --all` and
            // `require --with-dependencies` differ only in `spell`: the letter
            // belongs to another option on those commands.
            if (optFor(o.name)) |pooled| {
                const same = std.mem.eql(u8, pooled.text, o.text) and
                    std.mem.eql(u8, pooled.spell, o.spell) and
                    std.mem.eql(u8, pooled.dflt, o.dflt) and
                    pooled.multi == o.multi;
                if (same) {
                    std.debug.print("{s} overrides {s} with the pooled row itself\n", .{ c.words[0], o.name });
                    return error.PointlessOverride;
                }
            }
        }
    }
}

test "every option a command names resolves, and every row is named" {
    for (commands) |c| {
        for (c.opts) |name| {
            _ = optOf(c, name) orelse {
                std.debug.print("{s} names an option no row defines: {s}\n", .{ c.words[0], name });
                return error.UnknownOption;
            };
        }
    }
    for (options) |o| {
        var named = false;
        for (commands) |c| {
            for (c.opts) |name| {
                if (std.mem.eql(u8, o.name, name)) named = true;
            }
        }
        if (!named) {
            std.debug.print("no command names {s}\n", .{o.name});
            return error.UnusedOption;
        }
    }
}

test "a command is reachable by every spelling, and no spelling is claimed twice" {
    for (commands) |c| {
        try std.testing.expect(c.words.len > 0);
        for (c.words) |w| {
            const got = find(w) orelse return error.NotFound;
            try std.testing.expectEqualStrings(c.words[0], got.words[0]);
        }
    }
    for (commands, 0..) |a, i| {
        for (a.words) |w| {
            for (commands[i + 1 ..]) |b| {
                for (b.words) |v| {
                    if (std.mem.eql(u8, w, v)) {
                        std.debug.print("two commands claim '{s}'\n", .{w});
                        return error.DuplicateWord;
                    }
                }
            }
        }
    }
}

test "the usage line starts with the program and the command's own name" {
    for (commands) |c| {
        try std.testing.expect(std.mem.startsWith(u8, c.usage, "ppkg "));
        try std.testing.expect(std.mem.indexOf(u8, c.usage, c.words[0]) != null);
        // A one-line summary, in the index's voice: no full stop, nothing long.
        try std.testing.expect(c.about.len > 0 and c.about.len < 80);
        try std.testing.expect(c.about[c.about.len - 1] != '.');
    }
}
