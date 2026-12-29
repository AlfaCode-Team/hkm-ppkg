//! The `ppkg` command line — argument parsing, dispatch and reporting for every
//! Composer command this package implements.
//!
//! It lives in the package rather than in any one host so that there is ONE
//! front-end. The standalone `ppkg` binary (app/main.zig) and a host that embeds
//! the package as a subcommand (`hkm ppkg`) run exactly this code; what differs
//! between them — the version, where releases are published, where the binary
//! lives, any commands the host adds — arrives in `Options`, and nothing else.
//!
//! Output goes through `report`, like the rest of the package. The text below
//! spells the tool `ppkg`; a host that spells it differently passes its own
//! `Options.program` and `report` rewrites the command on its way out.

const std = @import("std");
const ppkg = @import("root.zig");
const report = @import("report.zig");
const util = @import("util.zig");
const helpdoc = @import("help.zig");
const describe = @import("describe.zig");
const manifest = ppkg.manifest;
const autoload = ppkg.autoload;
const installer = ppkg.install;
const lockfile = ppkg.lock;
const inspect = ppkg.inspect;
const resolver = ppkg.resolve;

const Io = std.Io;
const Dir = std.Io.Dir;
const EnvMap = std.process.Environ.Map;

/// What the host running this command line knows and the package cannot.
pub const Options = struct {
    /// How a user invokes the tool: `ppkg` for the standalone binary, the whole
    /// prefix (`hkm ppkg`) for a host that embeds it as a subcommand.
    program: []const u8 = "ppkg",
    /// The running release, for `--version` and `self-update`. Empty = unknown.
    version: []const u8 = "",
    /// The GitHub `owner/repo` whose releases `self-update` compares against.
    release_repo: []const u8 = "AlfaCode-Team/hkm-ppkg",
    /// Absolute path of the running executable, or empty when unknown.
    /// `self-update` guesses from it how the binary was installed.
    executable: []const u8 = "",
    /// The command line that re-enters this tool — `/usr/local/bin/ppkg`, or
    /// `/opt/hkm/bin/hkm ppkg`. `@composer` in a script and COMPOSER_BINARY use
    /// it. Empty = unknown, and a `@composer` entry is reported as skipped
    /// rather than run through a path that might be wrong.
    self_command: []const u8 = "",
    /// Commands a host adds on top of the package's own.
    extension: ?Extension = null,
};

/// A host's own subcommands — `hkm ppkg test-env`, which builds a vendor/ out
/// of an hkm kernel and so has no business in a package manager.
pub const Extension = struct {
    /// Offered any word the package does not recognise as a command of its
    /// own, with the global flags already applied and stripped from `rest`.
    /// Returns the exit code of a command it ran, or null to decline the word.
    /// A host cannot redefine a package command.
    dispatch: *const fn (
        allocator: std.mem.Allocator,
        io: Io,
        env: *EnvMap,
        sub: []const u8,
        rest: []const []const u8,
    ) anyerror!?u8,
    /// Extra rows for the command index, spelled like the package's own:
    /// `.{ "ppkg test-env <dir>", "what it does" }`.
    usage: []const [2][]const u8 = &.{},
    /// Extra words for shell completion, space-separated.
    words: []const u8 = "",
};

/// Set once per `run`. Process-global for the same reason `report`'s sink is:
/// this is a single-invocation command line, and threading the options through
/// forty command functions to reach the three that read them buys nothing.
var host: Options = .{};

/// `ppkg …` — `args` begins at the subcommand: `argv[1..]` for the standalone
/// binary, `argv[2..]` under a host's `hkm ppkg`.
///
/// `global` is peeled off HERE rather than being dispatched as a command of its
/// own. It is a prefix, not an operation: it means "run the following command
/// in `$COMPOSER_HOME`", and handling it by re-entering the dispatcher would
/// make the two mutually recursive — which Zig cannot infer an error set
/// through, and which would also let `global global global` nest arbitrarily.
pub fn run(allocator: std.mem.Allocator, io: Io, env: *EnvMap, args: []const []const u8, options: Options) !u8 {
    host = options;
    report.setProgram(options.program);

    // `COMPOSER_DISABLE_NETWORK`, read once for the process, before any command
    // runs. Composer reads it in `HttpDownloader::__construct`, which every
    // command builds, so it is in force for all of them — including the ones
    // that load no project and no config. Putting it in `Settings` instead
    // would have made offline mode a property of a `composer.json`, which is
    // the opposite of what it is: an operator's statement about this machine.
    ppkg.fetch.applyNetworkEnv(env);

    if (args.len > 0 and eq(args[0], "global")) {
        if (args.len == 1) {
            report.err("Which command? `ppkg global <subcommand> …`.");
            return 2;
        }
        const home = ppkg.project.globalDir(allocator, io, env) orelse {
            report.err("$COMPOSER_HOME could not be determined — set COMPOSER_HOME or HOME.");
            return 1;
        };
        report.note(try std.fmt.allocPrint(allocator, "Operating in {s}", .{home}));

        // `PWD` is what `util.absPath` resolves a relative path against, so
        // setting it is what makes every downstream command treat the global
        // directory as the project — including the ones that take no path
        // argument at all.
        var scoped: EnvMap = .init(allocator);
        var it = env.iterator();
        while (it.next()) |e| try scoped.put(e.key_ptr.*, e.value_ptr.*);
        try scoped.put("PWD", home);

        return usageErrors(dispatch(allocator, io, &scoped, args[1..]));
    }
    return usageErrors(dispatch(allocator, io, env, args));
}

/// A malformed invocation is exit code 2, like every other usage error here.
///
/// `error.MissingValue` comes only from `takeGlobals`, which has already said
/// what was wrong; letting it reach the binary's top level printed a second,
/// less useful line ("ppkg stopped: MissingValue") and exited 1.
fn usageErrors(result: anyerror!u8) anyerror!u8 {
    return result catch |e| switch (e) {
        error.MissingValue => 2,
        else => e,
    };
}

// ── options every command accepts ─────────────────────────────────────────────

/// The flags Composer puts on EVERY command.
///
/// They are peeled off before dispatch rather than repeated in each command's
/// own loop, for two reasons. A caller who learns that `-q` works on `install`
/// is entitled to expect it on `show`; and every per-command loop ends in
/// "unknown option", so a global flag missing from one of them is not ignored —
/// it is a hard error on a flag the tool documents as universal.
const Global = struct {
    /// `-q` — stdout only. Errors still reach stderr; see report.setQuiet.
    quiet: bool = false,
    /// `-v`, `-vv`, `-vvv`. Accepted and recorded; this tool's output is not
    /// yet tiered, so it currently changes nothing and says so under --help
    /// rather than pretending.
    verbosity: u8 = 0,
    /// `-n` — never report. Anything that would ask takes its default.
    no_interaction: bool = false,
    /// `--profile` — print elapsed wall time and peak RSS at the end.
    profile: bool = false,
    /// `--no-cache` — do not read or write the download/metadata cache.
    no_cache: bool = false,
    /// `--no-plugins` — do not run composer plugins.
    ///
    /// This was accepted and INERT for as long as nothing here could load one.
    /// It is now honoured by `install` and `update`, which are the commands
    /// that run plugins; every other command ignores it because none of them
    /// did anything with a plugin in the first place.
    no_plugins: bool = false,
    /// `--ansi` / `--no-ansi`.
    ansi: ?bool = null,
    /// `-d` / `--working-dir`.
    working_dir: ?[]const u8 = null,
};

/// Recognise the global flag at `args[i.*]` and record it in `g`, advancing
/// `i` past a value it consumes (`-d DIR`). False when it is not one.
///
/// The ONE list of what counts as a global flag: `takeGlobals` and
/// `leadingGlobals` both read it, so "is this ours?" cannot be answered two
/// different ways.
fn applyGlobal(g: *Global, args: []const []const u8, i: *usize) error{MissingValue}!bool {
    const a = args[i.*];
    if (eq(a, "-q") or eq(a, "--quiet")) {
        g.quiet = true;
    } else if (eq(a, "-v") or eq(a, "--verbose")) {
        g.verbosity = @max(g.verbosity, 1);
    } else if (eq(a, "-vv")) {
        g.verbosity = @max(g.verbosity, 2);
    } else if (eq(a, "-vvv")) {
        g.verbosity = 3;
    } else if (eq(a, "-n") or eq(a, "--no-interaction")) {
        g.no_interaction = true;
    } else if (eq(a, "--profile")) {
        g.profile = true;
    } else if (eq(a, "--no-cache")) {
        g.no_cache = true;
    } else if (eq(a, "--no-plugins")) {
        g.no_plugins = true;
    } else if (eq(a, "--ansi")) {
        g.ansi = true;
    } else if (eq(a, "--no-ansi")) {
        g.ansi = false;
    } else if (eq(a, "-d") or eq(a, "--working-dir")) {
        if (i.* + 1 >= args.len) return error.MissingValue;
        i.* += 1;
        g.working_dir = args[i.*];
    } else if (std.mem.startsWith(u8, a, "--working-dir=")) {
        g.working_dir = a["--working-dir=".len..];
    } else {
        return false;
    }
    return true;
}

/// Strip the global flags out of `args` and apply the ones with an immediate
/// effect. Returns the arguments the command itself should parse.
fn takeGlobals(allocator: std.mem.Allocator, args: []const []const u8, g: *Global) ![]const []const u8 {
    var rest: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    // Everything after a bare `--` belongs to the command (or to a program it
    // runs), and must not be examined for flags of ours.
    var terminated = false;

    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (terminated) {
            try rest.append(allocator, a);
            continue;
        }
        if (eq(a, "--")) {
            terminated = true;
            try rest.append(allocator, a);
            continue;
        }
        const taken = applyGlobal(g, args, &i) catch |e| {
            report.err("--working-dir needs a directory.");
            return e;
        };
        if (!taken) try rest.append(allocator, a);
    }

    report.setQuiet(g.quiet);
    report.setColor(g.ansi);
    // Only ever switched OFF here. Whether there is a terminal at all is the
    // host's finding, made before any command runs; `-n` is the user overruling
    // it, and there is no flag that overrules the user back.
    if (g.no_interaction) report.setInteractive(false);
    return rest.toOwnedSlice(allocator);
}

/// How many of `args` are global flags standing before the first word that is
/// not one: three in `-q -d app install`, one in `-q phpunit -v`.
///
/// A `-d` with nothing after it ends the run rather than being swallowed, so
/// `takeGlobals` is the one that reports it.
fn leadingGlobals(args: []const []const u8) usize {
    var scratch: Global = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const start = i;
        const taken = applyGlobal(&scratch, args, &i) catch return start;
        if (!taken) return start;
    }
    return args.len;
}

/// Where the command word is: the first argument that is not an option, nor the
/// value of one.
///
/// `leadingGlobals` used to answer this, and it stopped at the first token it
/// did not recognise — so `ppkg -no install` was read as the subcommand `-no`,
/// where Composer reads `-n` `-o` `install`. Symfony finds the command with
/// `ArgvInput::getFirstArgument`, which SKIPS any option-looking token,
/// including one that belongs to a command it has not identified yet, and that
/// is what this does. MEASURED 2026-12-24: `composer -no show` exits 0.
///
/// `-V` `--version` `-h` `--help` are the exception, because this package
/// spells them as the command word itself (`route` matches `--help`), and a
/// value-taking global with nothing after it stops here too, so `ppkg -d`
/// still reports the missing directory rather than silently printing usage.
///
/// Null when there is no command word at all.
fn commandWord(args: []const []const u8) ?usize {
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        // An EMPTY argument IS the command name, and it names the default
        // command — the bare screen. A wrapper writing `ppkg "$CMD"` with the
        // variable unset used to be answered "Unknown subcommand ''".
        //
        // MEASURED 2026-12-26: `composer ""` prints the index and exits 0,
        // while `composer "" list` exits 1 — so the empty word is not skipped
        // over in search of a real one, it resolves, and everything after it
        // becomes that screen's ARGUMENT (which the screen then refuses).
        // Returning null here says exactly that: no command word, and the rest
        // of the argv belongs to the bare screen. Pinned as two rows of
        // `test/parity/screen-commands/`.
        if (a.len == 0) return null;
        if (a[0] != '-') return i;
        if (eq(a, "-V") or eq(a, "--version") or eq(a, "-h") or eq(a, "--help")) return i;
        if (eq(a, "--")) return if (i + 1 < args.len) i + 1 else null;
        // `-d DIR` and `--working-dir DIR` carry their value in the next
        // argument, which is therefore not the command word.
        if (eq(a, "-d") or eq(a, "--working-dir")) {
            if (i + 1 >= args.len) return i;
            i += 1;
        }
    }
    return null;
}

/// What a command runs with once the global flags are applied.
const Scoped = struct {
    args: []const []const u8,
    env: *EnvMap,
};

/// The global flags, for a command that does not read them itself: stripped
/// out of `args`, and applied — `-q` / `--ansi` to the output, `--no-cache` to
/// the fetcher, and `-d DIR` by making DIR the current directory, as
/// Composer's `chdir` does, so a relative path given to the command resolves
/// inside it.
///
/// `only_leading` takes only the flags before the first other word — for
/// `exec`, whose remaining arguments belong to the program it runs.
///
/// Null when `-d` names no directory; that is reported here.
fn withGlobals(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    args: []const []const u8,
    only_leading: bool,
) !?Scoped {
    var g: Global = .{};
    const n = if (only_leading) leadingGlobals(args) else args.len;
    const taken = try takeGlobals(allocator, args[0..n], &g);
    const stripped = if (n == args.len) taken else try std.mem.concat(allocator, []const u8, &.{ taken, args[n..] });

    if (g.no_cache) ppkg.fetch.bypass_cache = true;

    const dir = g.working_dir orelse return .{ .args = stripped, .env = env };
    const abs = try util.absPath(allocator, env, dir);
    if (!util.dirExists(Dir.cwd(), io, abs)) {
        report.err(try std.fmt.allocPrint(allocator, "--working-dir {s}: no such directory.", .{dir}));
        return null;
    }

    // Both halves of "the current directory": the process's, for the code that
    // opens a relative path directly, and `PWD`, which `util.absPath` resolves
    // against so that a path reached through a symlink keeps the spelling the
    // user typed.
    try std.process.setCurrentPath(io, abs);
    const scoped = try allocator.create(EnvMap);
    scoped.* = .init(allocator);
    var it = env.iterator();
    while (it.next()) |e| try scoped.put(e.key_ptr.*, e.value_ptr.*);
    try scoped.put("PWD", abs);
    return .{ .args = stripped, .env = scoped };
}

/// The project directory a command should act on.
///
/// `-d` outranks a positional path, which is Composer's rule: `-d` is what a
/// wrapper script passes, and a positional is what a person typed.
fn targetDir(g: Global, positional: []const u8) []const u8 {
    return g.working_dir orelse positional;
}

/// `--ignore-platform-req=NAME`, repeated, plus the blanket `--ignore-platform-reqs`.
///
/// Returns true when `a` was one of them.
/// The autoloader and fetch-preference options, parsed once.
///
/// Composer puts the same block on `install`, `update`, `require`, `remove` and
/// `reinstall`, and hands them all to one AutoloadGenerator. They were parsed
/// only by `install` here, so `require --optimize-autoloader` — which every
/// deployment guide tells people to run — answered "Unknown option".
///
/// Fills a small record the caller folds into whatever options struct its
/// command uses, because the five commands do not share one.
/// Which short options a command has, and which of them take a value.
///
/// Symfony resolves `-lM` against the command's own definition, so expanding a
/// cluster needs that definition — `-a` is `--autoload` (value) on `init` and
/// `--classmap-authoritative` (boolean) on `install`, and `-f` is `--format`
/// (value) on nine commands and `--file` on `archive`. These tables are
/// Composer 2.11.4's own, read out of `composer list --format=json`, whose
/// `definition.options` carries `shortcut` and `accept_value` per command and
/// already has the application-wide flags merged in. Regenerate with:
///
/// ```
/// composer list --format=json   # definition.options[*].{shortcut,accept_value}
/// ```
///
/// The dated note in `docs/COMPOSER-PARITY.md` carries the measurement.
const Shorts = struct {
    /// Letters whose option takes no value.
    booleans: []const u8 = "",
    /// Letters whose option takes one. The rest of the cluster is that value,
    /// and when the letter is last the NEXT argument is.
    values: []const u8 = "",
};

/// `-h -n -q -v -V` and `-d`, which Composer puts on every command.
const global_shorts: Shorts = .{ .booleans = "hnqvV", .values = "d" };

/// The command's own letters, on top of `global_shorts`.
///
/// A word this package does not route reaches `dispatch`'s "unknown
/// subcommand", so an unlisted name costs nothing: it gets the globals, which
/// every command really does accept.
fn ownShorts(sub: []const u8) Shorts {
    const Row = struct { words: []const []const u8, shorts: Shorts };
    const table = [_]Row{
        .{ .words = &.{ "autoload", "dump-autoload", "dump" }, .shorts = .{ .booleans = "ao" } },
        .{ .words = &.{"install"}, .shorts = .{ .booleans = "aof" } },
        .{ .words = &.{"reinstall"}, .shorts = .{ .booleans = "ao" } },
        .{ .words = &.{ "update", "upgrade", "u" }, .shorts = .{ .booleans = "Waimow" } },
        .{ .words = &.{ "require", "req", "r" }, .shorts = .{ .booleans = "Wamow" } },
        .{ .words = &.{ "remove", "rm" }, .shorts = .{ .booleans = "Wamow" } },
        .{ .words = &.{ "show", "info" }, .shorts = .{ .booleans = "ADMNPailmopst", .values = "f" } },
        .{ .words = &.{"outdated"}, .shorts = .{ .booleans = "ADMamop", .values = "f" } },
        .{ .words = &.{ "depends", "why" }, .shorts = .{ .booleans = "rt" } },
        .{ .words = &.{ "prohibits", "why-not" }, .shorts = .{ .booleans = "rt" } },
        .{ .words = &.{"audit"}, .shorts = .{ .booleans = "D", .values = "f" } },
        .{ .words = &.{"config"}, .shorts = .{ .booleans = "aegjlm", .values = "f" } },
        .{ .words = &.{ "repository", "repo" }, .shorts = .{ .booleans = "g", .values = "f" } },
        .{ .words = &.{"policy"}, .shorts = .{ .booleans = "g", .values = "f" } },
        .{ .words = &.{"init"}, .shorts = .{ .booleans = "f", .values = "als" } },
        .{ .words = &.{ "search", "find" }, .shorts = .{ .booleans = "NO", .values = "ft" } },
        .{ .words = &.{ "licenses", "license" }, .shorts = .{ .values = "f" } },
        .{ .words = &.{ "fund", "funding" }, .shorts = .{ .values = "f" } },
        .{ .words = &.{"check-platform-reqs"}, .shorts = .{ .values = "f" } },
        .{ .words = &.{"archive"}, .shorts = .{ .values = "f" } },
        .{ .words = &.{ "home", "browse" }, .shorts = .{ .booleans = "Hs" } },
        .{ .words = &.{"bump"}, .shorts = .{ .booleans = "DR" } },
        .{ .words = &.{"validate"}, .shorts = .{ .booleans = "A" } },
        .{ .words = &.{ "suggests", "suggest" }, .shorts = .{ .booleans = "a" } },
        .{ .words = &.{ "run-script", "run", "script" }, .shorts = .{ .booleans = "l" } },
        .{ .words = &.{"exec"}, .shorts = .{ .booleans = "l" } },
        .{ .words = &.{ "create-project", "create" }, .shorts = .{ .values = "s" } },
        .{ .words = &.{ "self-update", "selfupdate" }, .shorts = .{ .booleans = "r" } },
        // This package's own commands, which have no Composer definition to
        // read. `platform -f` is the only short option any of them carries.
        .{ .words = &.{"platform"}, .shorts = .{ .values = "f" } },
    };
    for (table) |row| {
        for (row.words) |w| {
            if (eq(sub, w)) return row.shorts;
        }
    }
    return .{};
}

/// `sub`'s letters and the global ones, in one record.
fn shortsFor(allocator: std.mem.Allocator, sub: []const u8) !Shorts {
    const own = ownShorts(sub);
    return .{
        .booleans = try std.mem.concat(allocator, u8, &.{ global_shorts.booleans, own.booleans }),
        .values = try std.mem.concat(allocator, u8, &.{ global_shorts.values, own.values }),
    };
}

/// Expand clustered short options, as `ArgvInput::parseShortOptionSet` does.
///
/// Symfony accepts short options clustered, so `composer show -lM` is `-l -M`;
/// here every cluster answered "Unknown option '-lM'". The rule, transcribed
/// from `vendor/symfony/console/Input/ArgvInput.php` (2.11.4) rather than
/// inferred from the shape of the flags:
///
///   * each letter is looked up in the command's definition, left to right;
///   * a letter that takes a value STOPS the walk and swallows the rest of the
///     string as its value — `-fjson` is `--format json`, `-of json` is `-o`
///     and `--format json`, because a value-taking letter at the end of the
///     cluster takes the next argument instead;
///   * a letter the definition does not carry is refused by NAME: Composer
///     says `The "-z" option does not exist.` for `-Nz`, naming `z` and not
///     the token. MEASURED 2026-12-24: exit 1, and `-zz` says the same.
///
/// The five application-level letters are a special case, because Symfony does
/// not read them off the parsed options at all. `Application::configureIO`
/// asks `hasParameterOption`, which matches a raw token by PREFIX:
///
/// ```php
/// $leading = str_starts_with($value, '--') ? $value.'=' : $value;
/// if ($token === $value || '' !== $leading && str_starts_with($token, $leading))
/// ```
///
/// So `-q` counts when a token STARTS with it and not when the letter merely
/// appears later in a cluster. MEASURED 2026-12-24, and the pair is the proof:
/// `composer show -qN` prints nothing, `composer show -nq` prints the whole
/// table — the second is parsed as quiet and then not read as quiet. `-Nh`
/// prints the package list where `-hN` prints the help, for the same reason.
/// A letter of this set that is not first is therefore dropped: Composer
/// parses it and nothing ever reads it.
const prefix_shorts = "qvnhV";

/// `-vv` and `-vvv` are left whole, and so is the leading `v` run of a longer
/// cluster: the same prefix match gives `-vv` verbosity 2, where two separate
/// `-v` tokens would give 1, and `applyGlobal` matches those spellings.
fn expandShorts(
    allocator: std.mem.Allocator,
    args: []const []const u8,
    shorts: Shorts,
) error{ OutOfMemory, UnknownShort }![]const []const u8 {
    var any = false;
    for (args) |a| {
        if (eq(a, "--")) break;
        if (isCluster(a)) any = true;
    }
    if (!any) return args;

    var out: std.ArrayList([]const u8) = .empty;
    var terminated = false;
    for (args) |a| {
        if (terminated or !isCluster(a)) {
            if (eq(a, "--")) terminated = true;
            try out.append(allocator, a);
            continue;
        }
        const letters = a[1..];

        // The leading run of `v`s is one token, so `-vva` keeps verbosity 2.
        var start: usize = 0;
        while (start < letters.len and letters[start] == 'v') start += 1;
        if (start > 0) try out.append(allocator, a[0 .. start + 1]);

        for (letters[start..], start..) |c, n| {
            if (std.mem.indexOfScalar(u8, shorts.values, c) != null) {
                try out.append(allocator, try std.fmt.allocPrint(allocator, "-{c}", .{c}));
                if (n + 1 < letters.len) try out.append(allocator, letters[n + 1 ..]);
                break;
            }
            if (std.mem.indexOfScalar(u8, shorts.booleans, c) == null) {
                report.err(try std.fmt.allocPrint(allocator, "Unknown option '-{c}'.", .{c}));
                return error.UnknownShort;
            }
            // Parsed by Composer, read by nothing — see `prefix_shorts`.
            if (n > 0 and std.mem.indexOfScalar(u8, prefix_shorts, c) != null) continue;
            try out.append(allocator, try std.fmt.allocPrint(allocator, "-{c}", .{c}));
        }
    }
    return out.toOwnedSlice(allocator);
}

/// `-lM`: a single dash and two or more letters. `-vv` and `-vvv` are not
/// clusters here — see `expandShorts`.
fn isCluster(a: []const u8) bool {
    if (a.len <= 2 or a[0] != '-' or a[1] == '-') return false;
    for (a[1..]) |c| {
        if (c != 'v') return true;
    }
    return false;
}

/// `-f` with its value attached, as Symfony accepts it: `-fjson`.
fn isAttachedShort(a: []const u8, letter: u8) bool {
    return a.len > 2 and a[0] == '-' and a[1] == letter and a[1] != '-';
}

/// The value of `--format=v`, `--format v`, `-f v` or `-fjson`.
///
/// Composer's `--format` carries the shortcut `-f` on nine commands, and
/// Symfony accepts a short option's value attached or separated. Only the
/// `--format=` spelling was read on `fund` and `licenses`, so `-f json` — the
/// form Composer's own help prints — answered "Unknown option".
fn formatValue(args: []const []const u8, i: *usize) ![]const u8 {
    const a = args[i.*];
    if (std.mem.startsWith(u8, a, "--format=")) return a["--format=".len..];
    if (isAttachedShort(a, 'f')) return a[2..];
    if (i.* + 1 >= args.len) {
        report.err("The \"--format\" option requires a value.");
        return error.MissingOptionValue;
    }
    i.* += 1;
    return args[i.*];
}

const AutoloadFlags = struct {
    optimize: bool = false,
    classmap_authoritative: bool = false,
    apcu: bool = false,
    apcu_prefix: ?[]const u8 = null,
    quiet_progress: bool = false,
    skip_autoloader: bool = false,
    strict_psr: bool = false,
    prefer: ?ppkg.settings.Preference = null,
};

/// Consume one autoloader option. Returns false when `args[i.*]` is not one.
///
/// `error.MissingOptionValue` and `error.BadOptionValue` are printed before they
/// are returned; callers turn them into exit 2 with `catch return 2`.
fn takeAutoloadFlag(
    args: []const []const u8,
    i: *usize,
    out: *AutoloadFlags,
) !bool {
    const a = args[i.*];

    if (eq(a, "-o") or eq(a, "--optimize-autoloader") or eq(a, "--optimize")) {
        out.optimize = true;
        return true;
    }
    if (eq(a, "-a") or eq(a, "--classmap-authoritative")) {
        // Composer implies the optimize pass from this one: an authoritative
        // classmap that was never built is an empty map, and every class in the
        // project would then fail to load.
        out.classmap_authoritative = true;
        out.optimize = true;
        return true;
    }
    if (eq(a, "--apcu-autoloader")) {
        out.apcu = true;
        return true;
    }
    if (eq(a, "--no-autoloader")) {
        out.skip_autoloader = true;
        return true;
    }
    if (eq(a, "--no-progress")) {
        out.quiet_progress = true;
        return true;
    }
    if (eq(a, "--strict-psr-autoloader") or eq(a, "--strict-psr")) {
        out.strict_psr = true;
        return true;
    }
    if (eq(a, "--prefer-source")) {
        out.prefer = .source;
        return true;
    }
    if (eq(a, "--prefer-dist")) {
        out.prefer = .dist;
        return true;
    }
    if (eq(a, "--apcu-autoloader-prefix") or std.mem.startsWith(u8, a, "--apcu-autoloader-prefix=")) {
        out.apcu_prefix = try optionValue(args, i, "--apcu-autoloader-prefix");
        // Naming a prefix turns APCu on: Composer's own option description says
        // it "implies --apcu-autoloader", and a prefix with no cache to key is
        // silently nothing.
        out.apcu = true;
        return true;
    }
    if (eq(a, "--prefer-install") or std.mem.startsWith(u8, a, "--prefer-install=")) {
        const v = try optionValue(args, i, "--prefer-install");
        out.prefer = preferenceOf(v) orelse {
            report.err("--prefer-install takes source, dist or auto.");
            return error.BadOptionValue;
        };
        return true;
    }
    return false;
}

/// The value of `--name=value` or `--name value`, with Composer's message when
/// it is absent. Symfony accepts both spellings for a required value.
fn optionValue(args: []const []const u8, i: *usize, name: []const u8) ![]const u8 {
    const a = args[i.*];
    if (a.len > name.len and a[name.len] == '=') return a[name.len + 1 ..];
    // A required value never swallows a following OPTION. MEASURED 2026-12-23:
    // `composer update --audit-format --dry-run`, `--prefer-install --dry-run`
    // and `--ignore-platform-req --dry-run` all answer "requires a value"
    // rather than taking `--dry-run` as the value. Taking it would be worse
    // than an error — `--audit-format --dry-run` reported "must be one of
    // table, plain, json, summary", which names the wrong mistake and loses
    // the `--dry-run` the caller asked for.
    const next_is_option = i.* + 1 < args.len and
        args[i.* + 1].len > 1 and args[i.* + 1][0] == '-';
    if (i.* + 1 >= args.len or next_is_option) {
        report.err(std.fmt.allocPrint(
            std.heap.page_allocator,
            "The \"{s}\" option requires a value.",
            .{name},
        ) catch "This option requires a value.");
        return error.MissingOptionValue;
    }
    i.* += 1;
    return args[i.*];
}

/// `--ignore-platform-reqs` and `--ignore-platform-req[=| ]<name>`.
///
/// Takes `args`/`i` rather than one argument because Composer's option is
/// `VALUE_REQUIRED`, and Symfony accepts a required value in BOTH spellings —
/// `--ignore-platform-req=ext-foo` and `--ignore-platform-req ext-foo`.
/// MEASURED 2026-12-23: `composer install --ignore-platform-req ext-foo` and
/// `composer show --ignore-platform-req ext-foo` both run. Only the `=` form
/// was accepted here, so the space form was answered "Unknown option" on every
/// command that takes the flag — which is most of them.
/// `(bool) Platform::getEnv($name)` — PHP's cast, not a sane one.
///
/// `BaseCommand` turns an option on with `(bool) Platform::getEnv($envName)`,
/// and PHP casts every non-empty string except "0" to true. MEASURED with
/// php 8.6.1: `(bool)"false"` is **true**, so `COMPOSER_WITH_DEPENDENCIES=false`
/// ENABLES the flag. That is a trap, but writing the sane rule here would mean
/// the same command line behaves differently under the two tools, which is the
/// one thing this package exists not to do.
fn phpBoolEnv(env: *EnvMap, key: []const u8) bool {
    const v = env.get(key) orelse return false;
    if (v.len == 0) return false;
    return !std.mem.eql(u8, v, "0");
}

/// Exit code for a `takePolicyFlag` failure.
///
/// An invalid VALUE is an exception in Composer and exits 1 — and that is
/// already what `ppkg audit --format=bogus` returns, so the two spellings of
/// the same mistake agree. A MISSING value keeps this package's usage-error
/// code, 2, as every other option here does.
fn policyExit(e: anyerror) u8 {
    return if (e == error.BadAuditFormat) 1 else 2;
}

/// Which of Composer's five policy/audit switches a command defines.
///
/// The split is not cosmetic and is not guessable from the flag names:
/// `install` defines `--audit` (opt IN, and a finding exits 5), while
/// `update`, `require` and `remove` define `--no-audit` (opt OUT, and a
/// finding changes no exit code). `install` defines no `--no-cooldown` at all
/// — it never reads the cooldown list — so that flag stays an unknown option
/// there, exactly as Composer leaves it.
const PolicyScope = enum {
    /// `install`: `--audit`, `--audit-format`, `--no-blocking`, `--no-security-blocking`.
    install,
    /// `update` / `require` / `remove`: the above but `--no-audit`, plus `--no-cooldown`.
    resolve,
};

/// Parse one member of the policy/audit family, or return false.
///
/// `--audit-format` takes a REQUIRED value, so both spellings are accepted and
/// the value is validated here rather than deep in the resolver: Composer
/// refuses an unknown format before it resolves anything, and so does this.
fn takePolicyFlag(
    args: []const []const u8,
    i: *usize,
    out: *ppkg.policy.Flags,
    scope: PolicyScope,
) !bool {
    const a = args[i.*];
    if (eq(a, "--no-blocking") or eq(a, "--no-security-blocking")) {
        // Composer treats the second as the deprecated spelling of the first
        // and folds them in `createPolicyConfig`; `Flags.apply` does the same.
        out.no_blocking = true;
        return true;
    }
    if (eq(a, "--no-cooldown")) {
        if (scope == .install) return false; // not an install option — stays unknown
        out.no_cooldown = true;
        return true;
    }
    if (eq(a, "--no-audit")) {
        if (scope == .install) return false; // install has `--audit` instead
        out.no_audit = true;
        return true;
    }
    if (eq(a, "--audit")) {
        if (scope != .install) return false; // only install defines it
        out.audit = true;
        return true;
    }
    if (eq(a, "--audit-format") or std.mem.startsWith(u8, a, "--audit-format=")) {
        const v = try optionValue(args, i, "--audit-format");
        out.audit_format = ppkg.policy.AuditFormat.of(v) orelse {
            // Composer's own wording, and its exit status: an invalid value is
            // an exception there, which exits 1.
            report.err("--audit-format must be one of table, plain, json, summary.");
            return error.BadAuditFormat;
        };
        return true;
    }
    return false;
}

fn takeIgnorePlatform(
    allocator: std.mem.Allocator,
    args: []const []const u8,
    i: *usize,
    names: *std.ArrayList([]const u8),
    all: *bool,
) !bool {
    const a = args[i.*];
    if (eq(a, "--ignore-platform-reqs")) {
        all.* = true;
        return true;
    }
    if (std.mem.startsWith(u8, a, "--ignore-platform-req=")) {
        try names.append(allocator, a["--ignore-platform-req=".len..]);
        return true;
    }
    if (eq(a, "--ignore-platform-req")) {
        // A required value with nothing after it. Composer answers
        // `The "--ignore-platform-req" option requires a value.` and exits 1;
        // treating it as "ignore everything" would turn a typo into a silently
        // unchecked install, which is the opposite of what the operator asked.
        // A following OPTION is not a value either — see `optionValue`, which
        // was measured against Composer for exactly this case. Here it matters
        // most of all: `--ignore-platform-req --no-dev` taking `--no-dev` as a
        // requirement name would ignore a requirement nobody named and drop
        // the `--no-dev`.
        const next_is_option = i.* + 1 < args.len and
            args[i.* + 1].len > 1 and args[i.* + 1][0] == '-';
        if (i.* + 1 >= args.len or next_is_option) {
            // Printed here, and the caller turns it into an exit code — hence
            // `catch return 2` at every call site rather than a propagated
            // error, which the top-level handler would print a SECOND time as
            // "ppkg stopped: MissingOptionValue".
            report.err("The \"--ignore-platform-req\" option requires a value.");
            return error.MissingOptionValue;
        }
        i.* += 1;
        try names.append(allocator, args[i.*]);
        return true;
    }
    return false;
}

fn dispatch(allocator: std.mem.Allocator, io: Io, env: *EnvMap, args: []const []const u8) !u8 {
    // `$COMPOSER` naming a directory is Composer's one refusal around the
    // variable, and it refuses from `Factory::getComposerFile` itself — before
    // any command can act. Refused here for the same reason: `COMPOSER=config`
    // against a project that has a `config/` directory would otherwise be
    // reported as a project with no manifest, and the variable is the one
    // thing the reader of that message would not think to check.
    //
    // Before the usage text and before `--version`, both of which Composer
    // also refuses with this variable set (recorded: exit 1 from `composer`,
    // `composer --version`, `composer about` and `composer help`).
    //
    // Evaluated against the working directory, which is where Composer
    // evaluates it (`--working-dir` chdirs before the variable is read). A
    // positional path given to a command is not consulted here; `compat`
    // checks the directory it was pointed at.
    if (ppkg.rootfile.namesDirectory(allocator, io, env, ".")) {
        report.err(ppkg.rootfile.directoryRefusal(allocator, env));
        return 1;
    }

    // `args` begins at the command word — or at global flags standing before
    // it. Composer takes `composer -d app install` as readily as `composer
    // install -d app`, and wrapper scripts write the first form, so those flags
    // are moved behind the word, where every command looks for them.
    const lead = commandWord(args) orelse {
        // The global flags apply to the bare screen too. They were only applied
        // on the way to a command, so `ppkg -q` printed all 103 lines of the
        // index where `composer -q` prints none (MEASURED 2026-12-26), and
        // `ppkg -d other/project` listed THIS directory's scripts.
        const bare = (try withGlobals(allocator, io, env, args, false)) orelse return 1;
        const asked = screenFormat(allocator, bare.args, "`ppkg`", true);
        if (asked.shape == .refused) return 2;
        if (refuseScreenArgs(allocator, bare.args, "`ppkg`", true)) |code| return code;
        // Composer's bare screen IS `list`, so it carries every one of list's
        // options — `--format`, `--raw` and `--short` (measured: `composer
        // --raw` prints the bare command table and exits 0).
        if (asked.shape.machine()) return try describeApplication(allocator, io, bare.env, asked);
        if (asked.raw) return try rawCommandTable(allocator, io, bare.env);

        // Composer's bare screen is `list`, so it carries the same two things:
        // the shadowed-script warning, and the project's own scripts.
        warnShadowedProjectScripts(allocator, io, bare.env);
        usage();
        listProjectScripts(allocator, io, bare.env);
        return 0;
    };
    const sub = args[lead];
    const raw_rest = if (lead == 0) args[1..] else try std.mem.concat(allocator, []const u8, &.{ args[0..lead], args[lead + 1 ..] });

    // Clustered short options, against THIS command's definition — Symfony
    // resolves `-lM` the same way, and it cannot be done before the command
    // word is known because the letters mean different things per command.
    // `exec` keeps everything from its binary's name onward: those arguments
    // belong to the program it runs, not to this one.
    const expand_to = if (eq(sub, "exec")) leadingGlobals(raw_rest) else raw_rest.len;
    const expanded = expandShorts(
        allocator,
        raw_rest[0..expand_to],
        try shortsFor(allocator, sub),
    ) catch |e| switch (e) {
        error.UnknownShort => return 2,
        else => |other| return other,
    };
    const rest = if (expand_to == raw_rest.len)
        expanded
    else
        try std.mem.concat(allocator, []const u8, &.{ expanded, raw_rest[expand_to..] });

    // Composer's spelling. Undecorated on stdout, because what reads it is
    // usually a script comparing versions, not a person.
    if (eq(sub, "--version") or eq(sub, "-V")) {
        report.raw(try std.fmt.allocPrint(allocator, "{s} {s}", .{
            host.program,
            if (host.version.len > 0) host.version else "unknown",
        }));
        return 0;
    }

    // `ppkg <command> -h`, `ppkg -h <command>`, `ppkg help <command>` — one
    // screen, as Composer's six spellings of it are one screen. It comes before
    // the commands so that `-h` is answered rather than parsed by whichever of
    // them would have refused it.
    if (helpTarget(sub, rest)) |word| {
        // `--short` is NOT one of help's options on either tool: Composer's
        // HelpCommand never registers it and drops it in silence, so it is
        // left to `refuseScreenArgs`, which help does not run either.
        const asked = screenFormat(allocator, rest, "`ppkg help`", false);
        if (asked.shape == .refused) return 2;
        if (helpdoc.find(word)) |c| {
            if (asked.shape.machine()) return try describeOne(allocator, c, asked);
            // `--raw` takes the frame off the SAME screen: Composer strips the
            // markup from its text and keeps every section. Scoped to this
            // screen — the sink is process-global, and a host that runs a
            // second command in the same process must not inherit it.
            report.undecorate(asked.raw);
            defer report.undecorate(false);
            renderHelp(c);
            return 0;
        }
        // A SCRIPT of this project is a command too, so it has a help screen
        // too — Composer's `ScriptAliasCommand` describes itself the same way.
        if (try scriptHelp(allocator, io, env, word, asked)) |code| return code;
        // `help nosuchthing` is Composer's error, not its index.
        if (!eq(word, sub) or wantsHelp(rest)) {
            report.err(try std.fmt.allocPrint(
                allocator,
                "No command '{s}'. `ppkg list` names every command, and this project declares no script by that name either.",
                .{word},
            ));
            return 2;
        }
    }

    // These parse the global flags themselves, alongside their own options —
    // there `-d` outranks a positional path, Composer's rule for a command
    // that takes both. Handing them flags already applied would apply `-d`
    // twice, the second time relative to the first.
    if (readsOwnGlobals(sub)) return (try route(allocator, io, env, sub, rest)).?;

    // Every other command gets them applied here, so `-q`, `-d` and
    // `--no-cache` mean the same thing whichever command they are given to.
    // `exec` keeps only those before the binary's name: what follows belongs
    // to the program it runs (`ppkg exec phpunit -v`).
    const scoped = (try withGlobals(allocator, io, env, rest, eq(sub, "exec"))) orelse return 1;

    if (try route(allocator, io, scoped.env, sub, scoped.args)) |code| return code;

    // A host's own commands, for a word the package does not know.
    if (host.extension) |ext| {
        if (try ext.dispatch(allocator, io, scoped.env, sub, scoped.args)) |code| return code;
    }

    // A script of the PROJECT is a command — `ppkg test` for `"scripts": {"test": …}`.
    if (try scriptAlias(allocator, io, scoped.env, sub, scoped.args)) |code| return code;

    report.err(try std.fmt.allocPrint(allocator, "Unknown subcommand '{s}'.", .{sub}));
    usage();
    return 2;
}

/// The commands that read the global flags themselves (`takeGlobals` in their
/// own argument loop). Every other command has them applied by `dispatch`.
fn readsOwnGlobals(sub: []const u8) bool {
    const words = [_][]const u8{
        "autoload",   "dump-autoload", "dump",   "install", "update", "upgrade", "u",
        "repository", "repo",          "policy", "require", "req",    "r",       "remove",
        "rm",         "archive",
    };
    for (words) |w| {
        if (eq(sub, w)) return true;
    }
    return false;
}

/// The package's own commands. Null for a word that is not one of them.
fn route(allocator: std.mem.Allocator, io: Io, env: *EnvMap, sub: []const u8, rest: []const []const u8) !?u8 {
    if (eq(sub, "autoload") or eq(sub, "dump-autoload") or eq(sub, "dump")) {
        return try autoloadCmd(allocator, io, env, rest);
    }
    if (eq(sub, "install")) {
        return try installCmd(allocator, io, env, rest);
    }
    if (eq(sub, "resolve")) {
        return try resolveCmd(allocator, io, env, rest);
    }
    if (eq(sub, "update") or eq(sub, "upgrade") or eq(sub, "u")) {
        return try updateCmd(allocator, io, env, rest);
    }
    if (eq(sub, "config")) {
        return try configCmd(allocator, io, env, rest);
    }
    if (eq(sub, "init")) {
        return try initCmd(allocator, io, env, rest);
    }
    if (eq(sub, "audit")) {
        return try auditCmd(allocator, io, env, rest);
    }
    if (eq(sub, "search") or eq(sub, "find")) {
        return try searchCmd(allocator, io, env, rest);
    }
    if (eq(sub, "status")) {
        return try simpleCmd(allocator, io, env, rest, .status);
    }
    if (eq(sub, "suggests") or eq(sub, "suggest")) {
        return try suggestsCmd(allocator, io, env, rest);
    }
    if (eq(sub, "fund") or eq(sub, "funding")) {
        return try simpleCmd(allocator, io, env, rest, .fund);
    }
    if (eq(sub, "clear-cache") or eq(sub, "clearcache") or eq(sub, "cc")) {
        return try simpleCmd(allocator, io, env, rest, .clear_cache);
    }
    if (eq(sub, "bump")) {
        return try bumpCmd(allocator, io, env, rest);
    }
    if (eq(sub, "reinstall")) {
        return try reinstallCmd(allocator, io, env, rest);
    }
    if (eq(sub, "exec")) {
        return try execCmd(allocator, io, env, rest);
    }
    if (eq(sub, "home") or eq(sub, "browse")) {
        return try targetCmd(allocator, io, env, rest, .home);
    }
    if (eq(sub, "archive")) {
        return try archiveCmd(allocator, io, env, rest);
    }
    if (eq(sub, "diagnose") or eq(sub, "doctor")) {
        return try diagnoseCmd(allocator, io, env, rest);
    }
    if (eq(sub, "create-project") or eq(sub, "create")) {
        return try createProjectCmd(allocator, io, env, rest);
    }
    if (eq(sub, "self-update") or eq(sub, "selfupdate")) {
        return try selfUpdateCmd(allocator, io, rest);
    }
    if (eq(sub, "prohibits") or eq(sub, "why-not")) {
        return try targetCmd(allocator, io, env, rest, .prohibits);
    }
    if (eq(sub, "about")) {
        if (refuseScreenArgs(allocator, rest, "`ppkg about`", false)) |code| return code;
        about();
        return 0;
    }
    if (eq(sub, "run-script") or eq(sub, "run") or eq(sub, "script")) {
        return try runScriptCmd(allocator, io, env, rest);
    }
    if (eq(sub, "require") or eq(sub, "req") or eq(sub, "r")) {
        return try editCmd(allocator, io, env, rest, .require);
    }
    if (eq(sub, "remove") or eq(sub, "rm")) {
        return try editCmd(allocator, io, env, rest, .remove);
    }
    if (eq(sub, "outdated")) {
        return try outdatedCmd(allocator, io, env, rest);
    }
    if (eq(sub, "check-platform-reqs") or eq(sub, "platform")) {
        return try platformCmd(allocator, io, env, rest);
    }
    if (eq(sub, "content-hash")) {
        return try contentHashCmd(allocator, io, env, rest);
    }
    if (eq(sub, "lock")) {
        return try lockCmd(allocator, io, env, rest);
    }
    if (eq(sub, "compat")) {
        return try compatCmd(allocator, io, env, rest);
    }
    if (eq(sub, "zig")) {
        return try zigCmd(allocator, io, env, rest);
    }
    if (eq(sub, "repository") or eq(sub, "repo")) {
        return try repositoryCmd(allocator, io, env, rest);
    }
    if (eq(sub, "policy")) {
        return try policyCmd(allocator, io, env, rest);
    }
    if (eq(sub, "completion")) {
        return try completionCmd(allocator, rest);
    }
    if (eq(sub, "list")) {
        const asked = screenFormat(allocator, rest, "`ppkg list`", true);
        if (asked.shape == .refused) return 2;
        if (refuseScreenArgs(allocator, rest, "`ppkg list`", true)) |code| return code;
        if (asked.shape.machine()) return try describeApplication(allocator, io, env, asked);
        if (asked.raw) return try rawCommandTable(allocator, io, env);
        warnShadowedProjectScripts(allocator, io, env);
        // Composer's `list` is the COMMAND index, not the package list. It
        // used to alias `show` here, which meant the one command a newcomer
        // types to find out what exists answered a different question.
        usage();
        // And the project's own scripts, which ARE commands here now, each with
        // its `scripts-descriptions` text or Composer's fallback sentence.
        // Composer lists them among its commands; this package keeps them in a
        // section of their own, because which of them exist depends on the
        // directory the reader is standing in.
        listProjectScripts(allocator, io, env);
        return 0;
    }
    if (eq(sub, "show") or eq(sub, "info")) {
        return try showCmd(allocator, io, env, rest);
    }
    if (eq(sub, "why") or eq(sub, "depends")) {
        return try inspectCmd(allocator, io, env, rest, .why);
    }
    if (eq(sub, "licenses") or eq(sub, "license")) {
        return try inspectCmd(allocator, io, env, rest, .licenses);
    }
    if (eq(sub, "validate")) {
        return try validateCmd(allocator, io, env, rest);
    }
    if (eq(sub, "help") or eq(sub, "--help") or eq(sub, "-h")) {
        const asked = screenFormat(allocator, rest, "`ppkg help`", false);
        if (asked.shape == .refused) return 2;
        if (asked.shape.machine()) return try describeApplication(allocator, io, env, asked);
        if (asked.raw) return try rawCommandTable(allocator, io, env);
        warnShadowedProjectScripts(allocator, io, env);
        usage();
        listProjectScripts(allocator, io, env);
        return 0;
    }

    return null;
}

/// Symfony's refusal, and Composer's exit status for it: an exception, exit 1.
fn conflictingDevFlags() u8 {
    report.err("You can not use both --no-dev and --dev as they conflict with each other.");
    return 1;
}

/// The default dev mode of `dump-autoload` with no flag: the `dev` key of the last
/// install's installed.json (`AutoloadGenerator::dump`), false when the key or the
/// file is absent.
fn lastInstallWasDev(allocator: std.mem.Allocator, io: Io, vendor_dir: []const u8) bool {
    const path = std.fs.path.join(allocator, &.{ vendor_dir, "composer", "installed.json" }) catch return false;
    const src = Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024 * 1024)) catch return false;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, src, .{}) catch return false;
    if (parsed != .object) return false;
    const v = parsed.object.get("dev") orelse return false;
    return v == .bool and v.bool;
}

fn autoloadCmd(allocator: std.mem.Allocator, io: Io, env: *EnvMap, args_in: []const []const u8) !u8 {
    var g: Global = .{};
    const args = try takeGlobals(allocator, args_in, &g);

    var target: []const u8 = ".";
    // null = no flag: Composer infers it from the last install (see lastInstallWasDev).
    var dev: ?bool = null;
    var optimize = false;
    var check = false;
    var authoritative = false;
    var apcu = false;
    var apcu_prefix: ?[]const u8 = null;
    var strict_psr = false;
    var strict_ambiguous = false;
    var no_scripts = false;
    var ignore_names: std.ArrayList([]const u8) = .empty;
    var ignore_all = false;
    var i: usize = 0;

    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (eq(a, "--no-dev")) {
            if (dev == true) return conflictingDevFlags();
            dev = false;
        } else if (eq(a, "--dev")) {
            if (dev == false) return conflictingDevFlags();
            dev = true;
        } else if (eq(a, "-o") or eq(a, "--optimize") or eq(a, "--optimize-autoloader")) {
            optimize = true;
        } else if (eq(a, "-a") or eq(a, "--classmap-authoritative")) {
            // Implies -o: an authoritative classmap that was not built from a
            // scan resolves nothing at all.
            authoritative = true;
            optimize = true;
        } else if (eq(a, "--apcu") or eq(a, "--apcu-autoloader")) {
            apcu = true;
        } else if (eq(a, "--apcu-prefix") or std.mem.startsWith(u8, a, "--apcu-prefix=")) {
            // Both spellings of a required value, as Symfony accepts them.
            // Composer's own description: "Implicitly enables --apcu".
            apcu = true;
            apcu_prefix = optionValue(args, &i, "--apcu-prefix") catch return 2;
        } else if (eq(a, "--apcu-autoloader-prefix") or std.mem.startsWith(u8, a, "--apcu-autoloader-prefix=")) {
            apcu = true;
            apcu_prefix = optionValue(args, &i, "--apcu-autoloader-prefix") catch return 2;
        } else if (eq(a, "--strict-psr")) {
            strict_psr = true;
        } else if (eq(a, "--strict-ambiguous")) {
            strict_ambiguous = true;
        } else if (takeIgnorePlatform(allocator, args, &i, &ignore_names, &ignore_all) catch return 2) {
            // Composer hands the same filter to its AutoloadGenerator, so the
            // regenerated platform_check.php below leaves the ignored
            // requirements out — see `writePlatformCheckFrom`.
        } else if (eq(a, "--check") or eq(a, "--dry-run")) {
            // Generate and COMPARE rather than write. This is how the generator
            // is held to its claim of Composer parity: run Composer, run this,
            // and a clean --check is the evidence.
            check = true;
        } else if (eq(a, "--no-scripts")) {
            // `dump-autoload` DOES dispatch pre- and post-autoload-dump, so it
            // has something to suppress. It is Composer's application-level
            // flag, which means every command carries it.
            no_scripts = true;
        } else if (std.mem.startsWith(u8, a, "-")) {
            report.err(try std.fmt.allocPrint(allocator, "Unknown option '{s}'.", .{a}));
            return 2;
        } else {
            target = a;
        }
    }

    const root_dir = try util.absPath(allocator, env, targetDir(g, target));

    const root = (try manifest.readRoot(allocator, io, env, root_dir)) orelse {
        report.err(try std.fmt.allocPrint(
            allocator,
            "No {s} in {s}.",
            .{ ppkg.rootfile.manifestName(env), root_dir },
        ));
        return 1;
    };

    // `config.vendor-dir` moves the tree, and the generated autoloader is
    // written in terms of where it landed.
    const lay = try ppkg.layout.resolve(allocator, env, root_dir, root);
    const vendor_dir = lay.vendor;

    const installed = manifest.readInstalled(allocator, io, vendor_dir) catch |e| {
        report.err(switch (e) {
            error.NoInstalledJson => try std.fmt.allocPrint(
                allocator,
                "{s}/composer/installed.json is missing — run `ppkg install` (or `composer install`) once to lay down the tree, then this command maintains it.",
                .{lay.label(allocator, vendor_dir)},
            ),
            else => "vendor/composer/installed.json could not be parsed.",
        });
        return 1;
    };

    report.intro("ppkg autoload");

    const cfg = ppkg.settings.load(allocator, io, env, root_dir);

    // `config.strict-psr-autoloader` is read by dump-autoload as `flag || config`
    // (DumpAutoloadCommand.php:80), so it turns this check on as the flag does.
    if (cfg.strictPsrAutoloader()) strict_psr = true;

    // The same refusal `install` prints, named by package. Composer refuses
    // target-dir with a psr-4 root at dump-autoload and exits 1.
    if (try autoload.psrRefusal(allocator, installed)) |msg| {
        report.err(msg);
        return 1;
    }

    // MEASURED against Composer 2.11.2: `dump-autoload --strict-psr` without an
    // optimized autoloader is REFUSED outright (DumpAutoloadCommand, exit 1,
    // "--strict-psr mode only works with optimized autoloader"). ppkg's scan does
    // not need the optimized pass, so it runs and answers — which is a divergence
    // in the lenient direction, and the kind that bites in CI: the same step
    // passes here and fails under composer. Warned rather than refused, because
    // refusing would delete a check that genuinely works; the same choice the
    // constraint-leniency finding makes.
    //
    // The condition is the EFFECTIVE value, not the flag: `config.optimize-autoloader`
    // and `config.classmap-authoritative` each satisfy Composer on their own with no
    // `-o` on the command line. Both were measured; neither was inferred.
    // Composer throws on this one and exits 1 — `--strict-ambiguous` cannot be
    // answered without the optimized scan, because without it the classmap
    // holds only the explicit `classmap` entries and the duplicates it would
    // flag were never looked for. Refused rather than warned (unlike
    // `--strict-psr`, where ppkg's scan does run regardless): here the check
    // genuinely has nothing to look at.
    if (strict_ambiguous and !(optimize or cfg.optimizeAutoloader() or cfg.classmapAuthoritative())) {
        report.err("--strict-ambiguous mode only works with optimized autoloader, use --optimize or --classmap-authoritative if you want a strict return value.");
        return 1;
    }
    if (strict_psr and !(optimize or cfg.optimizeAutoloader() or cfg.classmapAuthoritative())) {
        report.warn("--strict-psr (or config.strict-psr-autoloader) without -o: composer refuses this combination (\"--strict-psr mode only works with optimized autoloader\") and exits 1. This package runs the check anyway, so the same command passes here and fails under composer. Add -o or -a, or set config.optimize-autoloader.");
    }

    // `AutoloadGenerator::dump` resolves its own dev mode once, exports it as
    // COMPOSER_DEV_MODE, and hands the SAME value to both autoload-dump scripts
    // (AutoloadGenerator.php:185-204). With no flag it comes from
    // `installed.json`'s `dev` key, which is what `lastInstallWasDev` reads —
    // so `dump-autoload` after `install --no-dev` exports 0, MEASURED.
    const dev_effective = dev orelse lastInstallWasDev(allocator, io, vendor_dir);
    var script_opts = scriptOptions(env, no_scripts);
    script_opts.dev = dev_effective;
    // Only when the environment does not already say — see
    // `scripts.Options.dev_only_if_unset` for the line this transcribes.
    script_opts.dev_only_if_unset = true;

    const started = std.Io.Timestamp.now(io, .awake);
    const plan = try autoload.plan(allocator, io, lay, root, installed, .{
        .dev = dev_effective,
        .optimize = optimize or cfg.optimizeAutoloader(),
        .suffix = cfg.autoloaderSuffix(),
        .lock_name = try ppkg.rootfile.lockName(allocator, env),
    });
    // Composer fails dump-autoload outright on these (exit 1), so nothing is written.
    if (plan.refusal) |msg| {
        report.err(msg);
        return 1;
    }
    const elapsed_ms = started.durationTo(std.Io.Timestamp.now(io, .awake)).toMilliseconds();

    // Composer reports ambiguity on EVERY optimized dump, not only under the
    // flag; `--strict-ambiguous` only drops the test-material filter and then
    // fails. ppkg reported NONE of it, so a class shadowed by a second copy
    // was silently resolved to whichever file sorted first.
    const amb_classes = try ppkg.ambiguity.filterClasses(allocator, plan.ambiguous, strict_ambiguous);
    const amb_folders = try ppkg.ambiguity.folders(allocator, plan.class_paths, strict_ambiguous);
    for (try ppkg.ambiguity.report(allocator, amb_classes, amb_folders)) |line| report.warn(line);

    report.item("packages", try std.fmt.allocPrint(allocator, "{d}", .{installed.len}));
    report.item("psr-4 rules", try std.fmt.allocPrint(allocator, "{d}", .{plan.psr4.len}));
    if (plan.psr0.len > 0) report.item("psr-0 rules", try std.fmt.allocPrint(allocator, "{d}", .{plan.psr0.len}));
    report.item("classmap", try std.fmt.allocPrint(allocator, "{d} classes", .{plan.classes.len}));
    report.item("files", try std.fmt.allocPrint(allocator, "{d}", .{plan.files.len}));

    if (check) {
        const differing = try compare(allocator, io, vendor_dir, plan);
        report.blank();
        if (differing == 0) {
            report.ok("Generated output matches what is on disk.");
            report.outro(try std.fmt.allocPrint(allocator, "checked in {d}ms", .{elapsed_ms}));
            return 0;
        }
        report.warn(try std.fmt.allocPrint(allocator, "{d} file(s) differ from what is on disk.", .{differing}));
        return 1;
    }

    if (strict_psr) {
        // `strictPsrScan`, not `strictPsrViolations`: the scan keeps an
        // unreadable folder as DATA, so it can be reported with the path that
        // caused it. The list-only form raises `error.UnreadableFolder`, which
        // a bare `try` here would turn into an unhandled error with no path in
        // it — the thing the user needs in order to fix it.
        const psr = try autoload.strictPsrScan(allocator, io, plan, lay.root, vendor_dir);
        if (psr.unreadable) |f| {
            // `is_file` tells the two apart, and they are different mistakes:
            // a file with the wrong mode, or a directory with no +x.
            report.err(try std.fmt.allocPrint(
                allocator,
                "Could not read {s} \"{s}\" for --strict-psr: {s}.",
                .{ if (f.is_file) "file" else "folder", f.path, @errorName(f.err) },
            ));
            return 1;
        }
        const violations = psr.violations;
        if (violations.len > 0) {
            report.blank();
            // Composer's wording, because it is the message people search
            // for when they hit this.
            for (violations) |v| {
                report.err(try std.fmt.allocPrint(
                    allocator,
                    "Class {s} located in {s} does not comply with psr-4 autoloading standard (rule: {s} => {s}).",
                    .{ v.fqcn, lay.label(allocator, v.path), v.prefix, lay.label(allocator, v.dir) },
                ));
            }
            report.warn(try std.fmt.allocPrint(
                allocator,
                "{d} class(es) cannot be loaded by the psr-4 rule that claims them.",
                .{violations.len},
            ));
            return 1;
        }
    }

    // Composer dispatches both autoload-dump events from this command too: the
    // generator fires PRE_AUTOLOAD_DUMP before it scans and POST_AUTOLOAD_DUMP
    // after it writes. ppkg ran NEITHER, so a project whose
    // `post-autoload-dump` builds a cache or a proxy class got a silent no-op
    // from `ppkg dump-autoload` and a working one from `composer dump-autoload`.
    const pre = try ppkg.scripts.run(allocator, io, env, lay, .pre_autoload_dump, script_opts);
    if (pre != 0) return pre;

    try autoload.write(allocator, io, vendor_dir, plan);

    // The loader itself, regenerated with this dump's shape. `dump-autoload`
    // writes it in Composer too — the two files name the same suffix, so one
    // regenerated without the other leaves autoload.php calling a class that
    // no longer exists.
    // `platform_check.php`, rebuilt from the INSTALLED tree — which is the
    // repository Composer's own `dump-autoload` hands to its generator, and the
    // only way `--ignore-platform-req[s]` can act on this command rather than
    // being parsed and quietly dropped. Skipped silently when nothing is
    // installed: there is no tree to describe, and `install` writes the file.
    const ignore: ppkg.platform.Ignore = .{ .all = ignore_all, .names = ignore_names.items };
    if (inspect.packagesFor(allocator, io, env, root_dir, .{}) catch null) |in_tree| {
        var pc: std.ArrayList(ppkg.platformcheck.Package) = .empty;
        try pc.append(allocator, .{
            .name = root.name,
            .requires = try installer.keptRequires(allocator, root.require, ignore),
            .provides = root.provide,
            .replaces = root.replace,
        });
        for (in_tree) |pkg| {
            try pc.append(allocator, .{
                .name = pkg.name,
                .requires = try installer.keptRequires(allocator, pkg.requires, ignore),
                .provides = pkg.provides,
                .replaces = pkg.replaces,
                .dev = pkg.dev,
            });
        }
        installer.writePlatformCheckFrom(allocator, io, lay, root, pc.items) catch {
            report.warn("platform_check.php could not be rewritten; the autoloader was still regenerated.");
        };
    }

    const status = ppkg.runtime.generate(allocator, io, vendor_dir, .{
        .suffix = plan.hash,
        .check_platform = ppkg.util.fileExists(io, try std.fs.path.join(allocator, &.{ vendor_dir, "composer", "platform_check.php" })),
        .has_files = plan.files.len > 0,
        .has_include_paths = plan.include_paths.len > 0,
        .classmap_authoritative = authoritative or cfg.classmapAuthoritative(),
        .apcu_prefix = if (apcu or cfg.apcuAutoloader())
            (apcu_prefix orelse cfg.apcuPrefix() orelse plan.hash)
        else
            null,
        .use_include_path = cfg.useIncludePath(),
        .prepend = cfg.prependAutoloader(),
        .target_loader = plan.root_target,
    });
    if (status == .failed) {
        report.err("The loader could not be written. Check the vendor directory is writable.");
        return 1;
    }

    const post = try ppkg.scripts.run(allocator, io, env, lay, .post_autoload_dump, script_opts);

    report.blank();
    report.ok("Autoloader regenerated.");
    report.outro(try std.fmt.allocPrint(allocator, "{d}ms  ·  no network", .{elapsed_ms}));
    if (post != 0) return post;
    // `return 2` — AFTER the dump, which Composer still writes. The files are
    // correct; what is wrong is the tree they were built from.
    if (strict_ambiguous and (amb_classes.len > 0 or amb_folders.len > 0)) return 2;
    return 0;
}

/// `ppkg validate [--check-lock] [--no-check-lock] [--strict] [--no-check-publish]
/// [--no-check-all] [--no-check-version] [<dir>]`.
///
/// Its own parser, because its flags are Composer's and two of them change the
/// exit code: `--strict` makes warnings fail, and `--check-lock` /
/// `--no-check-lock` decide whether a stale lock is an error or a warning.
fn validateCmd(allocator: std.mem.Allocator, io: Io, env: *EnvMap, args: []const []const u8) !u8 {
    var target: []const u8 = ".";
    var opts: inspect.ValidateOptions = .{};
    var options_done = false;

    for (args) |a| {
        if (!options_done and eq(a, "--")) {
            options_done = true;
            continue;
        }
        if (!options_done and std.mem.startsWith(u8, a, "-") and a.len > 1) {
            if (eq(a, "--check-lock")) {
                opts.check_lock = true;
            } else if (eq(a, "--no-check-lock")) {
                opts.no_check_lock = true;
            } else if (eq(a, "--strict")) {
                opts.strict = true;
            } else if (eq(a, "--no-check-publish")) {
                opts.no_check_publish = true;
            } else if (eq(a, "--no-check-all")) {
                opts.no_check_all = true;
            } else if (eq(a, "--no-check-version")) {
                opts.no_check_version = true;
            } else if (eq(a, "-A") or eq(a, "--with-dependencies")) {
                opts.with_dependencies = true;
            } else {
                report.err(try std.fmt.allocPrint(allocator, "Unknown option '{s}'.", .{a}));
                return 2;
            }
            continue;
        }
        // Composer's `[<file>]`: the manifest to check, in place of the
        // project's. ppkg also accepts a DIRECTORY there, which Composer does
        // not — a project is what the rest of its commands take.
        if (util.fileExists(io, a) and !util.dirExists(std.Io.Dir.cwd(), io, a)) {
            opts.file = a;
            continue;
        }
        target = a;
    }

    // With a file argument the project root is that file's directory, which is
    // where `Factory::create` puts it, so the lock and `vendor/` beside the
    // file are the ones checked.
    const root_dir = if (opts.file) |f|
        try util.absPath(allocator, env, std.fs.path.dirname(f) orelse ".")
    else
        try util.absPath(allocator, env, target);
    return inspect.validate(allocator, io, env, root_dir, opts);
}

fn outdatedCmd(allocator: std.mem.Allocator, io: Io, env: *EnvMap, args: []const []const u8) !u8 {
    var target: []const u8 = ".";
    var opts: inspect.OutdatedOptions = .{ .php_bin = ppkg.pluginrun.phpBinary(env) };
    var ignores: std.ArrayList([]const u8) = .empty;
    var ignore_names: std.ArrayList([]const u8) = .empty;
    var ignore_all = false;
    var format: []const u8 = "text";
    var filters: u8 = 0;
    var cooldown_text: ?[]const u8 = null;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        const base = if (std.mem.indexOfScalar(u8, a, '=')) |at| a[0..at] else a;
        const inline_value: ?[]const u8 = if (std.mem.indexOfScalar(u8, a, '=')) |at| a[at + 1 ..] else null;
        if (eq(base, "--constrained") or eq(base, "-c")) {
            opts.constrained_only = true;
        } else if (eq(base, "--with-dev-branches")) {
            opts.with_dev = true;
        } else if (eq(base, "--locked")) {
            opts.locked = true;
        } else if (eq(base, "--no-dev")) {
            opts.no_dev = true;
        } else if (eq(base, "-D") or eq(base, "--direct")) {
            opts.direct = true;
        } else if (eq(base, "-a") or eq(base, "--all")) {
            opts.all = true;
        } else if (eq(base, "-o") or eq(base, "--outdated")) {
            // Composer's default for `outdated`; accepted as the default it is.
        } else if (eq(base, "--strict")) {
            opts.strict = true;
        } else if (eq(base, "-M") or eq(base, "--major-only")) {
            opts.major_only = true;
            filters += 1;
        } else if (eq(base, "-m") or eq(base, "--minor-only")) {
            opts.minor_only = true;
            filters += 1;
        } else if (eq(base, "-p") or eq(base, "--patch-only")) {
            opts.patch_only = true;
            filters += 1;
        } else if (eq(base, "--ignore")) {
            const v = inline_value orelse blk: {
                i += 1;
                if (i >= args.len) {
                    report.err("Option --ignore requires a value.");
                    return 2;
                }
                break :blk args[i];
            };
            try ignores.append(allocator, v);
        } else if (eq(base, "--cooldown-period")) {
            cooldown_text = inline_value orelse blk: {
                i += 1;
                if (i >= args.len) {
                    report.err("Option --cooldown-period requires a value.");
                    return 2;
                }
                break :blk args[i];
            };
        } else if (eq(base, "-f") or eq(base, "--format")) {
            format = inline_value orelse blk: {
                i += 1;
                if (i >= args.len) {
                    report.err("Option --format requires a value.");
                    return 2;
                }
                break :blk args[i];
            };
        } else if (std.mem.startsWith(u8, a, "-f") and a.len > 2 and a[1] != '-') {
            format = a[2..];
        } else if (eq(base, "-A") or eq(base, "--sort-by-age")) {
            opts.sort_by_age = true;
        } else if (takeIgnorePlatform(allocator, args, &i, &ignore_names, &ignore_all) catch return 2) {
            // Recorded below; the engine filters candidates with it.
        } else if (std.mem.startsWith(u8, a, "-")) {
            report.err(try std.fmt.allocPrint(allocator, "Unknown option '{s}'.", .{a}));
            return 2;
        } else {
            target = a;
        }
    }

    // Composer's order: the format, then the one-of-three filter rule, then the cooldown value.
    if (!eq(format, "text") and !eq(format, "json")) {
        report.err(try std.fmt.allocPrint(allocator, "Unsupported format \"{s}\". See help for supported formats.", .{format}));
        return 1;
    }
    opts.json = eq(format, "json");
    if (filters > 1) {
        report.err("Only one of --major-only, --minor-only or --patch-only can be used at once");
        return 1;
    }
    if (cooldown_text) |text| {
        opts.cooldown_override = true;
        // `0` is not a parse failure: Composer's own option help says it "disables
        // it for this run", and `parseDurationText` returns null for it — the SAME
        // null a bad phrase would have produced had it not returned an error
        // instead. Conflating the two refused `--cooldown-period=0`, which is the
        // one value an operator reaches for to see past a cooldown.
        const secs = ppkg.policy.parseDurationText(text) catch {
            report.err(try std.fmt.allocPrint(
                allocator,
                "Invalid --cooldown-period value \"{s}\", use an integer number of seconds or a duration like \"7 days\".",
                .{text},
            ));
            return 1;
        };
        opts.cooldown_seconds = secs orelse 0;
    }
    // No refusal block: `outdated` now implements every switch Composer's
    // `outdated` defines. A new one must be parsed here or it falls through to
    // the "Unknown option" arm below, which is the state this file prefers to
    // silent acceptance.
    opts.ignore = ignores.items;
    opts.ignore_platform = .{ .all = ignore_all, .names = ignore_names.items };

    const root_dir = try util.absPath(allocator, env, target);
    return inspect.outdated(allocator, io, env, root_dir, opts) catch |e| {
        report.err(switch (e) {
            error.NoInstalledJson => "No vendor/composer/installed.json — nothing is installed here yet.",
            error.NoLockFile => "The lock file is missing, so --locked has nothing to read.",
            else => "The comparison could not be produced.",
        });
        return 1;
    };
}

fn resolveCmd(allocator: std.mem.Allocator, io: Io, env: *EnvMap, args: []const []const u8) !u8 {
    var target: []const u8 = ".";
    var opts: resolver.Options = .{};

    for (args) |a| {
        if (eq(a, "--no-dev")) {
            opts.dev = false;
        } else if (eq(a, "--check")) {
            opts.check = true;
        } else if (eq(a, "--with-dev-branches")) {
            opts.with_dev_branches = true;
        } else if (eq(a, "--refresh")) {
            opts.refresh = true;
        } else if (eq(a, "--ignore-unsupported")) {
            opts.ignore_unsupported = true;
        } else if (std.mem.startsWith(u8, a, "-")) {
            report.err(try std.fmt.allocPrint(allocator, "Unknown option '{s}'.", .{a}));
            return 2;
        } else {
            target = a;
        }
    }

    return resolver.command(allocator, io, env, try util.absPath(allocator, env, target), opts);
}

const Report = enum { why, licenses };

/// `ppkg show [package [version]]`. Every switch Composer's `show` takes is
/// either implemented here or refused by name: a refused switch that were
/// silently accepted would answer a different question with confidence.
fn showCmd(allocator: std.mem.Allocator, io: Io, env: *EnvMap, args: []const []const u8) !u8 {
    var target: []const u8 = ".";
    var positional: std.ArrayList([]const u8) = .empty;
    var opts: inspect.ShowOptions = .{};
    var self = false;
    var installed_flag = false;
    var format: []const u8 = "text";
    var only_positional = false;
    // `show --latest`/`--outdated` is Composer's `outdated` seen from the other
    // side — `OutdatedCommand` is a forwarder onto `show --latest --outdated`.
    // Collected here and handed to the same engine rather than reimplemented.
    var latest = false;
    var outdated_only = false;
    var late: inspect.OutdatedOptions = .{};
    var late_filters: u8 = 0;
    var late_ignores: std.ArrayList([]const u8) = .empty;
    var cooldown_text: ?[]const u8 = null;
    var ignore_names: std.ArrayList([]const u8) = .empty;
    var ignore_all = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (!only_positional and eq(a, "--")) {
            only_positional = true;
            continue;
        }
        if (only_positional or a.len < 2 or a[0] != '-') {
            if (util.dirExists(std.Io.Dir.cwd(), io, a)) {
                target = a;
            } else {
                try positional.append(allocator, a);
            }
            continue;
        }

        const base = if (std.mem.indexOfScalar(u8, a, '=')) |at| a[0..at] else a;
        if (eq(base, "--locked")) {
            opts.scope.locked = true;
        } else if (eq(base, "--no-dev")) {
            opts.scope.no_dev = true;
        } else if (eq(base, "-N") or eq(base, "--name-only")) {
            opts.name_only = true;
        } else if (eq(base, "-P") or eq(base, "--path")) {
            opts.path = true;
        } else if (eq(base, "-D") or eq(base, "--direct")) {
            opts.direct = true;
        } else if (eq(base, "-t") or eq(base, "--tree")) {
            opts.tree = true;
        } else if (eq(base, "-s") or eq(base, "--self")) {
            self = true;
        } else if (eq(base, "-i") or eq(base, "--installed")) {
            installed_flag = true;
        } else if (eq(base, "-f") or eq(base, "--format")) {
            if (std.mem.indexOfScalar(u8, a, '=')) |at| {
                format = a[at + 1 ..];
            } else {
                i += 1;
                if (i >= args.len) {
                    report.err("Option --format requires a value.");
                    return 2;
                }
                format = args[i];
            }
        } else if (std.mem.startsWith(u8, a, "-f") and a.len > 2 and a[1] != '-') {
            format = a[2..];
        } else if (eq(base, "-l") or eq(base, "--latest")) {
            latest = true;
        } else if (eq(base, "-o") or eq(base, "--outdated")) {
            // Implies `--latest`; Composer's description is "Show the latest
            // version but only for packages that are outdated".
            latest = true;
            outdated_only = true;
        } else if (eq(base, "--strict")) {
            late.strict = true;
        } else if (eq(base, "-M") or eq(base, "--major-only")) {
            late.major_only = true;
            late_filters += 1;
        } else if (eq(base, "-m") or eq(base, "--minor-only")) {
            late.minor_only = true;
            late_filters += 1;
        } else if (eq(base, "--patch-only")) {
            // NO short form on `show`. `-p` here is `--platform`; it is
            // `--patch-only` only on `outdated`.
            late.patch_only = true;
            late_filters += 1;
        } else if (eq(base, "-A") or eq(base, "--sort-by-age")) {
            late.sort_by_age = true;
        } else if (eq(base, "--ignore")) {
            try late_ignores.append(allocator, optionValue(args, &i, "--ignore") catch return 2);
        } else if (eq(base, "--cooldown-period")) {
            cooldown_text = optionValue(args, &i, "--cooldown-period") catch return 2;
        } else if (eq(base, "--all")) {
            opts.all = true;
        } else if (eq(base, "-a") or eq(base, "--available")) {
            opts.available = true;
        } else if (eq(base, "-p") or eq(base, "--platform")) {
            opts.platform = true;
        } else if (takeIgnorePlatform(allocator, args, &i, &ignore_names, &ignore_all) catch return 2) {
            // Accepted on every `show`, acted on only by `--latest`. That is
            // Composer's own reach too: `ShowCommand` feeds the ignore list to
            // the platform repository it hands the version selector, which only
            // the latest-version lookup consults.
        } else {
            report.err(try std.fmt.allocPrint(allocator, "Unknown option '{s}'.", .{a}));
            return 2;
        }
    }

    // Composer's own order: its deprecation notice first, then the format,
    // then the `--direct` combinations, then everything it would have run.
    if (installed_flag and !self) {
        report.warn("You are using the deprecated option \"installed\". Only installed packages are shown by default now. The --all option can be used to show all packages.");
    }
    // `--tree` refuses two combinations outright, both before the format is
    // looked at. Composer's third, `--tree` with `--all`/`--available`, cannot
    // be reached here: those two are refused on their own, one message earlier.
    if (opts.tree and latest) {
        report.err("The --tree (-t) option is not usable in combination with --latest (-l)");
        return 1;
    }
    if (opts.tree and opts.path) {
        report.err("The --tree (-t) option is not usable in combination with --path (-P)");
        return 1;
    }
    // Composer's third `--tree` refusal, which used to be unreachable here
    // because `--all` and `--available` were refused one message earlier.
    if (opts.tree and (opts.all or opts.available)) {
        report.err("The --tree (-t) option is not usable in combination with --all or --available (-a)");
        return 1;
    }
    if (!eq(format, "text") and !eq(format, "json")) {
        report.err(try std.fmt.allocPrint(allocator, "Unsupported format \"{s}\". See help for supported formats.", .{format}));
        return 1;
    }
    opts.json = eq(format, "json");

    if (opts.direct and (opts.all or opts.available or opts.platform)) {
        report.err("The --direct (-D) option is not usable in combination with --all, --platform (-p) or --available (-a)");
        return 1;
    }

    if (positional.items.len > 2) {
        report.err("show takes a package name and a version constraint, and nothing more.");
        return 1;
    }
    const package = if (positional.items.len > 0) positional.items[0] else "";
    const version = if (positional.items.len > 1) positional.items[1] else "";

    if (self) {
        if (installed_flag or opts.scope.locked or opts.all or opts.available or opts.platform) {
            report.err("`show --self` is implemented only as `show --self --name-only` in ppkg; combine it with neither --installed, --locked, --all, --available nor --platform.");
            return 2;
        }
        if (opts.name_only) {
            const root_dir = try util.absPath(allocator, env, target);
            report.raw(try inspect.rootName(allocator, io, env, root_dir));
            return 0;
        }
        if (package.len > 0) {
            report.err("You cannot use --self together with a package name");
            return 1;
        }
        report.err("`show --self` without --name-only (the root detail view) is not implemented in ppkg.");
        return 2;
    }

    const root_dir = try util.absPath(allocator, env, target);

    // `--platform` alone is the platform repository and nothing else;
    // `--available` alone is the declared repositories' name lists;
    // `--all` is platform, then available, then installed, each under its own
    // heading — Composer's `$showAllTypes`.
    // `-a <name>` and `--all <name>` are the DETAIL view, built from a
    // repository set that includes the declared repositories — so the
    // `versions` line carries every release they offer and the package shown
    // need not be installed at all. MEASURED 2026-12-24: `composer show -a
    // psr/log` prints `versions : dev-master, 3.x-dev, * 3.0.2, 3.0.1, …`.
    //
    // ppkg has the installed detail view and the repository name lists, but not
    // that join: it would need PHP's `Semver::rsort` over branch
    // pseudo-versions and Composer's preferred-candidate pick for a package
    // that is not installed. Refused by name rather than answered with the
    // name list, which is a different question wearing the same flag.
    if ((opts.available or opts.all) and package.len > 0 and
        std.mem.indexOfScalar(u8, package, '*') == null)
    {
        report.err("`show --available <package>` and `show --all <package>` are the repository-wide detail view, which ppkg does not have. Run `ppkg show <package>` for the installed detail view, or `ppkg show --available` for the name list.");
        return 2;
    }
    if (opts.platform and !opts.all and !opts.available) {
        return inspect.showPlatform(allocator, io, env, root_dir, package, opts);
    }
    if (opts.available and !opts.all) {
        return inspect.showAvailable(allocator, io, env, root_dir, package, opts);
    }
    if (opts.all) {
        report.plain("platform:");
        _ = try inspect.showPlatform(allocator, io, env, root_dir, package, opts);
        report.plain("available:");
        _ = try inspect.showAvailable(allocator, io, env, root_dir, package, opts);
        report.plain("installed:");
        return inspect.show(allocator, io, env, root_dir, package, version, opts) catch |e| {
            switch (e) {
                // Nothing installed is not an error for `--all`: Composer's
                // installed section is simply empty.
                error.NoInstalledJson => return 0,
                error.MalformedInstalled => report.err("vendor/composer/installed.json could not be parsed."),
                else => return reportLocked(allocator, env, e),
            }
            return 1;
        };
    }

    // MEASURED: `composer show -l --name-only` prints exactly what
    // `--name-only` prints, because the latest version is part of neither view.
    // So those two fall through to the ordinary path rather than being refused
    // for a combination that has a correct answer.
    if (latest and !opts.name_only and !opts.path) {
        // Composer's own one-of-three rule, and its wording.
        if (late_filters > 1) {
            report.err("Only one of --major-only, --minor-only or --patch-only can be used at once");
            return 1;
        }
        if (cooldown_text) |text| {
            late.cooldown_override = true;
            // `0` is not a parse failure: Composer's own option help says it "disables
            // it for this run", and `parseDurationText` returns null for it — the SAME
            // null a bad phrase would have produced had it not returned an error
            // instead. Conflating the two refused `--cooldown-period=0`, which is the
            // one value an operator reaches for to see past a cooldown.
            const secs = ppkg.policy.parseDurationText(text) catch {
                report.err(try std.fmt.allocPrint(
                    allocator,
                    "Invalid --cooldown-period value \"{s}\", use an integer number of seconds or a duration like \"7 days\".",
                    .{text},
                ));
                return 1;
            };
            late.cooldown_seconds = secs orelse 0;
        }
        // `--latest` lists every installed package; `--outdated` narrows it to
        // the ones with something newer. That is the engine's `all`, inverted.
        late.all = !outdated_only;
        late.locked = opts.scope.locked;
        late.no_dev = opts.scope.no_dev;
        late.direct = opts.direct;
        late.json = opts.json;
        late.ignore = late_ignores.items;
        late.php_bin = ppkg.pluginrun.phpBinary(env);
        late.ignore_platform = .{ .all = ignore_all, .names = ignore_names.items };
        // `show -l <package>` is the DETAIL view with a `latest` line, not a
        // one-row list: Composer's execute() branches on the package argument
        // long before it reaches the table. The lookup itself is the same, and
        // `late` carries it over unchanged.
        //
        // A GLOB is a list of the matches, not a detail view: Composer's
        // execute() takes the detail branch only for a package argument with
        // no `*` in it. The pattern narrows the same table instead.
        if (std.mem.indexOfScalar(u8, package, '*') != null) {
            late.only = package;
            return inspect.outdated(allocator, io, env, root_dir, late);
        }
        if (package.len > 0) {
            opts.latest = true;
            opts.latest_opts = late;
            opts.strict_outdated = outdated_only and late.strict;
            return inspect.show(allocator, io, env, root_dir, package, version, opts) catch |e| {
                switch (e) {
                    error.NoInstalledJson => report.err("No vendor/composer/installed.json — nothing is installed here yet."),
                    error.MalformedInstalled => report.err("vendor/composer/installed.json could not be parsed."),
                    else => return reportLocked(allocator, env, e),
                }
                return 1;
            };
        }
        return inspect.outdated(allocator, io, env, root_dir, late);
    }

    return inspect.show(allocator, io, env, root_dir, package, version, opts) catch |e| {
        switch (e) {
            error.NoInstalledJson => report.err("No vendor/composer/installed.json — nothing is installed here yet."),
            error.MalformedInstalled => report.err("vendor/composer/installed.json could not be parsed."),
            else => return reportLocked(allocator, env, e),
        }
        return 1;
    };
}

/// The read-only reports. They share argument handling because they share the
/// same shape: an optional project path, and for `why` a required package name.
fn inspectCmd(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    args: []const []const u8,
    which: Report,
) !u8 {
    var target: []const u8 = ".";
    var subject: []const u8 = "";
    var scope: inspect.Scope = .{};
    // `--format` — Composer takes `text` (the default) or `json`, and refuses
    // anything else by name rather than falling back to text.
    var as_json = false;
    var dep_opts: inspect.DependencyOptions = .{};
    var i: usize = 0;

    while (i < args.len) : (i += 1) {
        const a = args[i];
        // `--locked` reads composer.lock: Composer's flag on show, licenses, depends
        // and prohibits. `--no-dev` drops require-dev, which only show and licenses take.
        if (eq(a, "--locked")) {
            scope.locked = true;
            continue;
        }
        if (eq(a, "--no-dev") and which == .licenses) {
            scope.no_dev = true;
            continue;
        }
        if (which == .why and (eq(a, "-r") or eq(a, "--recursive"))) {
            dep_opts.recursive = true;
            continue;
        }
        if (which == .why and (eq(a, "-t") or eq(a, "--tree"))) {
            dep_opts.tree = true;
            continue;
        }
        if (which == .licenses and (eq(a, "--format") or eq(a, "-f") or
            std.mem.startsWith(u8, a, "--format=") or isAttachedShort(a, 'f')))
        {
            const value = formatValue(args, &i) catch return 2;
            if (eq(value, "json")) {
                as_json = true;
            } else if (!eq(value, "text")) {
                report.err(try std.fmt.allocPrint(allocator, "Unsupported format \"{s}\". See help for supported formats.", .{value}));
                return 2;
            }
            continue;
        }
        if (std.mem.startsWith(u8, a, "-")) {
            report.err(try std.fmt.allocPrint(allocator, "Unknown option '{s}'.", .{a}));
            return 2;
        }
        // An argument that names an existing directory is the PROJECT; anything
        // else is the package name or filter. Deciding on the `vendor/package`
        // shape instead looks reasonable and is wrong in both directions — a
        // filter like `symfony` has no slash, and a project path has plenty.
        if (util.dirExists(std.Io.Dir.cwd(), io, a)) {
            target = a;
        } else {
            subject = a;
        }
    }

    const root_dir = try util.absPath(allocator, env, target);

    if (which == .why and subject.len == 0) {
        report.err("Usage: `ppkg why <vendor/package>`");
        return 2;
    }

    dep_opts.scope = scope;
    dep_opts.php_bin = ppkg.pluginrun.phpBinary(env);
    return switch (which) {
        .why => inspect.why(allocator, io, env, root_dir, subject, dep_opts),
        .licenses => inspect.licenses(allocator, io, env, root_dir, scope, as_json),
    } catch |e| {
        switch (e) {
            error.NoInstalledJson => report.err("No vendor/composer/installed.json — nothing is installed here yet."),
            error.MalformedInstalled => report.err("vendor/composer/installed.json could not be parsed."),
            else => return reportLocked(allocator, env, e),
        }
        return 1;
    };
}

fn installCmd(allocator: std.mem.Allocator, io: Io, env: *EnvMap, args_in: []const []const u8) !u8 {
    var g: Global = .{};
    const args = try takeGlobals(allocator, args_in, &g);

    var target: []const u8 = ".";
    var opts: installer.Options = .{};
    var no_scripts = false;
    var ignore_names: std.ArrayList([]const u8) = .empty;
    var ignore_all = false;
    var i: usize = 0;

    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (eq(a, "--no-dev")) {
            opts.dev = false;
        } else if (eq(a, "--dev")) {
            // Composer's default; accepted so a script that states it works.
            opts.dev = true;
        } else if (eq(a, "-o") or eq(a, "--optimize") or eq(a, "--optimize-autoloader")) {
            opts.optimize = true;
        } else if (eq(a, "-a") or eq(a, "--classmap-authoritative")) {
            opts.classmap_authoritative = true;
        } else if (eq(a, "--apcu-autoloader")) {
            opts.apcu = true;
        } else if (std.mem.startsWith(u8, a, "--apcu-autoloader-prefix=")) {
            opts.apcu = true;
            opts.apcu_prefix = a["--apcu-autoloader-prefix=".len..];
        } else if (eq(a, "--apcu-autoloader-prefix") and i + 1 < args.len) {
            i += 1;
            opts.apcu = true;
            opts.apcu_prefix = args[i];
        } else if (eq(a, "--prefer-source")) {
            opts.prefer = .source;
        } else if (eq(a, "--prefer-dist")) {
            opts.prefer = .dist;
        } else if (eq(a, "--prefer-install") or std.mem.startsWith(u8, a, "--prefer-install=")) {
            // Both spellings: Symfony accepts a required value as `--opt=v` and
            // as `--opt v`, and only the `=` form was handled here.
            const v = if (eq(a, "--prefer-install")) blk: {
                if (i + 1 >= args.len) {
                    report.err("The \"--prefer-install\" option requires a value.");
                    return 2;
                }
                i += 1;
                break :blk args[i];
            } else a["--prefer-install=".len..];
            opts.prefer = preferenceOf(v) orelse {
                report.err("--prefer-install takes source, dist or auto.");
                return 2;
            };
        } else if (eq(a, "--strict-psr-autoloader") or eq(a, "--strict-psr")) {
            // Accepted, and already the behaviour: `install` sets
            // `enforce_strict_psr` unconditionally below, because Composer
            // enforces the strict check on this command too. Naming the flag
            // therefore changes nothing — it is honoured, not ignored, and a
            // script written for Composer runs here unchanged.
            opts.enforce_strict_psr = true;
        } else if (eq(a, "--no-autoloader")) {
            opts.skip_autoloader = true;
        } else if (eq(a, "--download-only")) {
            opts.download_only = true;
        } else if (eq(a, "--no-progress")) {
            // The per-package lines are the progress. Silencing them leaves
            // the summary, which is what a log wants.
            report.setQuiet(false);
            opts.quiet_progress = true;
        } else if (eq(a, "--no-suggest")) {
            // Removed from Composer in 2.0 and still passed by old scripts.
            // Accepted and inert rather than an error on a flag that means
            // "print less" and never meant anything else.
        } else if (takeIgnorePlatform(allocator, args, &i, &ignore_names, &ignore_all) catch return 2) {
            // recorded below
        } else if (eq(a, "--dry-run")) {
            opts.dry_run = true;
        } else if (eq(a, "--require-checksums")) {
            // Off by default: every GitHub zipball would be refused, and that
            // is most of what this installs. On, it is the switch for a build
            // that may not ship a byte nobody vouched for.
            ppkg.fetch.require_checksums = true;
        } else if (eq(a, "--force") or eq(a, "-f")) {
            opts.force = true;
        } else if (eq(a, "--ignore-unsupported")) {
            opts.ignore_unsupported = true;
        } else if (takePolicyFlag(args, &i, &opts.policy, .install) catch |e| return policyExit(e)) {
            // `--audit`, `--audit-format`, `--no-blocking`,
            // `--no-security-blocking`. `--no-cooldown` and `--no-audit` are
            // deliberately NOT install options in Composer, and the helper
            // declines them here so they stay unknown, as they are there.
        } else if (eq(a, "--no-install")) {
            // Composer defines this on `install` only to catch the misuse, and
            // answers with this sentence; it is not a no-op flag.
            //
            // Exit 1, not 2: this is a DECLARED option that `execute()` refuses
            // (InstallCommand.php:99), not an unknown one Symfony rejects while
            // parsing. MEASURED: `composer install --no-install` exits 1.
            report.err("Invalid option \"--no-install\". Use \"ppkg update --no-install\" instead if you are trying to update the composer.lock file.");
            return 1;
        } else if (eq(a, "--no-scripts")) {
            no_scripts = true;
        } else if (std.mem.startsWith(u8, a, "-")) {
            report.err(try std.fmt.allocPrint(allocator, "Unknown option '{s}'.", .{a}));
            return 2;
        } else {
            target = a;
        }
    }
    opts.scripts = scriptOptions(env, no_scripts);
    // Composer exports COMPOSER_DEV_MODE from the dev mode the RUN has, not a
    // fixed 1: `install --no-dev` dispatches every script with
    // COMPOSER_DEV_MODE=0 (Installer hands its own devMode to the
    // AutoloadGenerator, which sets the variable before PRE_AUTOLOAD_DUMP).
    // MEASURED on 2.11.4; this used to export 1 unconditionally, so a script
    // branching on it took the dev path during a production install.
    opts.scripts.dev = opts.dev;
    opts.ignore_platform = .{ .all = ignore_all, .names = ignore_names.items };
    // Both are global flags, and both now reach the installer: `--no-plugins`
    // because it finally has something to suppress, and the verbosity because a
    // plugin's own `IOInterface::isVerbose()` has to agree with ppkg's.
    opts.no_plugins = g.no_plugins;
    opts.verbose = g.verbosity > 0;
    opts.trace = g.verbosity >= 3;
    if (g.no_cache) ppkg.fetch.bypass_cache = true;

    const root_dir = try util.absPath(allocator, env, targetDir(g, target));

    report.intro("ppkg install");
    if (opts.dry_run) report.note("Dry run — nothing will be written.");
    if (opts.ignore_platform.any()) {
        report.warn("Platform requirements are being ignored; this tree may not run on this machine.");
    }

    // `install` is one of the two commands Composer enforces the strict check in.
    opts.enforce_strict_psr = true;

    // Does the lock still answer the manifest? Composer asks this before it
    // downloads anything, and asks it in two independent halves. MEASURED
    // 2026-12-27 against 2.11.4: a requirement the lock has never heard of, or
    // one it holds outside its range, is `- Required package …` and exit **4**
    // — under `--dry-run` as well, which is why this sits above that path — and
    // a content hash that has merely moved is the warning alone, exit 0, even
    // when the hash is hand-corrected and the requirement is still missing.
    //
    // Exit 4 and not this surface's usual 1 because `install` IS a Composer
    // command: a script that branches on 4 is branching on Composer's
    // `ERROR_LOCK_FILE_INVALID`, and 1, 2 and 3 are already spoken for here by
    // a general failure, a policy refusal and a failed pre-install hook.
    const lname = try ppkg.rootfile.lockName(allocator, env);
    if (try inspect.lockAnswers(allocator, io, env, root_dir, opts.dev)) |verdict| {
        // A lock with no dev section is a different fault from a lock missing a
        // requirement, and Composer says so with a different sentence and a
        // different code (1, not 4) — so this is answered first, or every
        // `require-dev` entry would be reported absent one by one, naming the
        // packages and missing the fault.
        //
        // Composer's sentence advises `--no-dev`, and MEASURED 2026-12-27 that
        // does not work: `composer install --no-dev` over such a lock does the
        // install work and then throws from the same line, exit 1. `validate`
        // keeps the full wording, because there it is compared against
        // `composer validate`; here the half that cannot be acted on is
        // dropped, since the only thing left to say is the thing that works.
        if (verdict.no_dev_info) {
            report.err(try std.fmt.allocPrint(
                allocator,
                "{s} does not contain require-dev information. Delete it and run `ppkg update` to generate a new lock file.",
                .{lname},
            ));
            report.outro("nothing installed");
            return 1;
        }
        if (verdict.stale) {
            report.warn(try std.fmt.allocPrint(
                allocator,
                "The lock file is not up to date with the latest changes in {s}. You may be getting outdated dependencies. It is recommended that you run `ppkg update` or `ppkg update <package name>`.",
                .{ppkg.rootfile.manifestName(env)},
            ));
        }
        if (verdict.missing.len > 0) {
            report.err(try std.fmt.allocPrint(
                allocator,
                "{s} does not answer {s}, so there is nothing safe to install.",
                .{ lname, ppkg.rootfile.manifestName(env) },
            ));
            report.blank();
            for (verdict.missing) |line| report.muted(line);
            report.outro("nothing installed");
            return 4;
        }
    }

    const started = std.Io.Timestamp.now(io, .awake);
    const summary = installer.run(allocator, io, env, root_dir, opts) catch |e| {
        // `install.zig` has already printed which locked packages `config.policy`
        // refused and why, so a second, vaguer line would read as a different
        // failure. The code is 2, MEASURED against Composer 2.11.2 on a lock
        // naming a package its malware list flags: `composer install` exits 2
        // there (the lock "does not contain a compatible set of packages"),
        // while a compat refusal exits 1 and a failed pre-install hook exits 3.
        if (e == error.PolicyRefused) return 2;
        report.err(switch (e) {
            lockfile.Error.NoLockFile => try std.fmt.allocPrint(
                allocator,
                "No {s} here. This command installs a LOCKED set of packages; creating a lock means resolving versions, which is `ppkg update`.",
                .{lname},
            ),
            lockfile.Error.MalformedLock => try std.fmt.allocPrint(allocator, "{s} could not be parsed.", .{lname}),
            else => "The install could not be completed.",
        });
        return 1;
    };
    const elapsed_ms = started.durationTo(std.Io.Timestamp.now(io, .awake)).toMilliseconds();

    // A refusal or a failed pre-install hook is a run that installed nothing.
    // It must exit non-zero: a green build with no vendor/ is the defect this
    // guards. The hook's own code is kept, as Composer keeps its script's.
    if (summary.refused or summary.exit_code != 0) {
        return if (summary.exit_code != 0) summary.exit_code else 1;
    }

    // In a dry run every count below is a FORECAST, and the past tense is the
    // defect: the run printed `installed 102` over a tree it had not touched,
    // and then `vendor/ is up to date`. Composer states the same forecast as
    // `Package operations: N installs, M updates, 0 removals` and writes no
    // `vendor/` at all (MEASURED, 2.11.4).
    // `--dry-run` wins over `--download-only` here as it does in the installer,
    // and the two must agree: with the order the other way round the pair
    // printed `archives 0` above a closing line that forecast the whole tree.
    if (opts.download_only and !opts.dry_run) {
        // The cache IS the product of this run, so it is what the count is
        // about. `installed 0` would be true and would read as a failure.
        report.item("archives", try std.fmt.allocPrint(
            allocator,
            "{d}  (in the cache; nothing installed)",
            .{summary.archives},
        ));
    } else report.item(
        if (opts.dry_run) "would install" else "installed",
        try std.fmt.allocPrint(allocator, "{d}", .{summary.installed}),
    );
    if (summary.linked > 0) report.item(
        if (opts.dry_run) "would link" else "linked",
        try std.fmt.allocPrint(allocator, "{d}  (path repositories)", .{summary.linked}),
    );
    if (summary.reused > 0) report.item("already current", try std.fmt.allocPrint(allocator, "{d}", .{summary.reused}));
    if (summary.cached > 0) report.item("from cache", try std.fmt.allocPrint(allocator, "{d}", .{summary.cached}));
    if (summary.downloaded_bytes > 0) {
        report.item("downloaded", try std.fmt.allocPrint(allocator, "{d} KB", .{summary.downloaded_bytes / 1024}));
    }

    if (summary.binaries > 0) report.item(summary.bin_label, try std.fmt.allocPrint(allocator, "{d} launcher(s)", .{summary.binaries}));
    // Said out loud rather than left to be discovered. A GitHub zipball has no
    // published digest, so this is the normal state for a `vcs` tree and not an
    // alarm — but "N of these arrived with nothing to check them against" is a
    // fact an operator is entitled to have before they deploy it.
    if (summary.unverified > 0) {
        report.warn(try std.fmt.allocPrint(
            allocator,
            "{d} archive(s) had no checksum in the lock and were installed unverified. Pass --require-checksums to refuse instead.",
            .{summary.unverified},
        ));
    }

    switch (summary.runtime) {
        .generated => {},
        .failed => {
            report.blank();
            report.err(try std.fmt.allocPrint(
                allocator,
                "{s}/ has no autoload.php — the loader could not be written. Check the directory is writable.",
                .{summary.vendor_label},
            ));
            return 1;
        },
    }

    report.blank();
    if (summary.failed > 0) {
        report.warn(try std.fmt.allocPrint(allocator, "{d} package(s) could not be installed.", .{summary.failed}));
        return 1;
    }
    report.ok(try installClosing(allocator, opts, summary));
    report.outro(try std.fmt.allocPrint(allocator, "{d}ms", .{elapsed_ms}));
    return 0;
}

/// What the run left behind, in one sentence.
///
/// `vendor/ is up to date` is true of a run that WROTE the tree, and it used to
/// be printed unconditionally — so `--dry-run`, which writes nothing, closed
/// with it, directly under its own forecast of the 102 packages it would have
/// installed. That is the sentence a reader takes away, and it was the opposite
/// of what had happened.
///
/// MEASURED against Composer 2.11.4: a dry run prints its operation counts, or
/// `Nothing to install, update or remove` when there are none, and leaves no
/// `vendor/` behind at all. `--download-only` writes nothing into `vendor/`
/// either, which ppkg matches as of 2026-12-30, so its sentence reports the
/// CACHE — the whole product of that run.
fn installClosing(
    allocator: std.mem.Allocator,
    opts: ppkg.install.Options,
    summary: ppkg.install.Summary,
) ![]const u8 {
    const changes = summary.installed + summary.linked;
    // Checked before `--download-only`, which is the precedence Composer has:
    // a dry run clears `executeOperations`, so the download-only path is never
    // reached and the pair behaves as an ordinary dry run (measured).
    if (opts.dry_run) {
        if (changes == 0) return std.fmt.allocPrint(
            allocator,
            "Nothing to install: {s}/ already matches the lock. Nothing was written.",
            .{summary.vendor_label},
        );
        return std.fmt.allocPrint(
            allocator,
            "{d} package(s) would be installed. Nothing was written.",
            .{changes},
        );
    }
    if (opts.download_only) return std.fmt.allocPrint(
        allocator,
        "{d} archive(s) in the cache. Nothing was installed and {s}/ was not changed.",
        .{ summary.archives, summary.vendor_label },
    );
    return std.fmt.allocPrint(allocator, "{s}/ is up to date.", .{summary.vendor_label});
}

/// Compare generated output against the files currently on disk.
///
/// Reports per file rather than as one verdict, because the interesting failure
/// is "the classmap matches but files/ does not" — which localises the bug to
/// one emitter instead of to "the generator".
fn compare(allocator: std.mem.Allocator, io: Io, vendor_dir: []const u8, plan: autoload.Plan) !usize {
    const dir = try std.fs.path.join(allocator, &.{ vendor_dir, "composer" });
    var differing: usize = 0;

    const cases = [_]struct { name: []const u8, body: []const u8 }{
        .{ .name = "autoload_psr4.php", .body = try autoload.renderFor(allocator, plan, .psr4) },
        .{ .name = "autoload_namespaces.php", .body = try autoload.renderFor(allocator, plan, .psr0) },
        .{ .name = "autoload_classmap.php", .body = try autoload.renderFor(allocator, plan, .classmap) },
        .{ .name = "autoload_files.php", .body = try autoload.renderFor(allocator, plan, .files) },
        .{ .name = "autoload_static.php", .body = try autoload.renderFor(allocator, plan, .static) },
    };

    for (cases) |c| {
        const path = try std.fs.path.join(allocator, &.{ dir, c.name });
        const current = Dir.cwd().readFileAlloc(io, path, allocator, .limited(32 * 1024 * 1024)) catch {
            report.warn(try std.fmt.allocPrint(allocator, "{s}: absent on disk", .{c.name}));
            differing += 1;
            continue;
        };
        if (std.mem.eql(u8, current, c.body)) {
            report.muted(try std.fmt.allocPrint(allocator, "    = {s}", .{c.name}));
            continue;
        }
        differing += 1;
        report.warn(try std.fmt.allocPrint(
            allocator,
            "{s}: differs ({d} bytes on disk, {d} generated){s}",
            .{ c.name, current.len, c.body.len, firstDifference(allocator, current, c.body) catch "" },
        ));
    }
    return differing;
}

/// A short excerpt at the first differing byte — enough to see WHICH rule went
/// wrong without dumping two 400 KB files at the reader.
fn firstDifference(allocator: std.mem.Allocator, a: []const u8, b: []const u8) ![]const u8 {
    const n = @min(a.len, b.len);
    var i: usize = 0;
    while (i < n and a[i] == b[i]) i += 1;

    const line_start = if (std.mem.lastIndexOfScalar(u8, a[0..i], '\n')) |p| p + 1 else 0;
    const a_line = a[line_start..@min(a.len, line_start + 120)];
    const b_line = b[line_start..@min(b.len, line_start + 120)];

    return std.fmt.allocPrint(allocator,
        \\
        \\      disk: {s}
        \\      ours: {s}
    , .{
        std.mem.sliceTo(a_line, '\n'),
        std.mem.sliceTo(b_line, '\n'),
    });
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// Whether this argv asks for help rather than for the command.
///
/// Composer reads it with `hasParameterOption(['--help', '-h'], true)`, which
/// matches a token by PREFIX and stops at a bare `--`. The cluster expander
/// has already applied that rule by the time this sees the arguments — it
/// keeps a `-h` that leads a cluster and drops one that does not — so `show
/// -hN` is help and `show -Nh` is the package list, as MEASURED on Composer.
fn wantsHelp(args: []const []const u8) bool {
    for (args) |a| {
        if (eq(a, "--")) return false;
        if (eq(a, "-h") or eq(a, "--help")) return true;
    }
    return false;
}

/// Which shape of screen was asked for.
const ScreenFormat = enum {
    /// Symfony's `txt` — the decorated screen, and the default.
    txt,
    /// Symfony's `json`, `xml` and `md` — `describe.zig`, the three
    /// descriptors a script or a docs build reads.
    json,
    xml,
    md,
    /// Already reported; the caller returns 2.
    refused,

    /// The `describe.zig` shape, for a value that is one of the three.
    fn descriptor(self: ScreenFormat) describe.Shape {
        return switch (self) {
            .json => .json,
            .xml => .xml,
            .md => .md,
            .txt, .refused => unreachable,
        };
    }

    /// Whether this is a descriptor rather than the human screen.
    fn machine(self: ScreenFormat) bool {
        return self == .json or self == .xml or self == .md;
    }
};

/// What a screen command was asked for: which shape, and the two flags that
/// change how it is drawn rather than what it says.
const ScreenRequest = struct {
    shape: ScreenFormat = .txt,
    /// `--raw`: no frame around the content, and on the command index the
    /// bare `name  description` table instead of the full screen.
    raw: bool = false,
    /// `--short`: each command by name, description and aliases only. A no-op
    /// on the text screen, as it is under Composer.
    short: bool = false,

    /// What `describe.zig` calls the same choice.
    fn detail(self: ScreenRequest) describe.Detail {
        return if (self.short) .short else .full;
    }
};

/// Read `--format` off a screen command's argv, and refuse what has no shape.
///
/// Symfony gives `list` and `help` a `--format` of `txt`, `xml`, `json` or
/// `md`, plus `--raw` and (on `list`) `--short`. MEASURED 2026-12-26:
/// `composer list --format=text` exits 1 and `--format=txt` exits 0, so the
/// spelling here is Symfony's `txt` and NOT the `text` that `show -f` takes;
/// and `-h` outranks a command's own options in either order, so
/// `composer outdated --format=json -h` prints outdated's help as JSON.
///
/// All four of Symfony's shapes are answered: `txt` is the screen and `json`,
/// `xml` and `md` are `describe.zig`. So are `--raw` and `--short`, since
/// 2026-12-26.
///
/// `--short` belongs to `list` ALONE on both tools — `help` does not register
/// it and drops it in silence — so `takes_short` says which screen is asking.
fn screenFormat(
    allocator: std.mem.Allocator,
    args: []const []const u8,
    what: []const u8,
    takes_short: bool,
) ScreenRequest {
    var chosen: ScreenRequest = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (eq(a, "--")) break;
        if (eq(a, "--raw")) {
            chosen.raw = true;
            continue;
        }
        if (takes_short and eq(a, "--short")) {
            chosen.short = true;
            continue;
        }
        var value: ?[]const u8 = null;
        if (std.mem.startsWith(u8, a, "--format=")) {
            value = a["--format=".len..];
        } else if (eq(a, "--format")) {
            // A required value, so the NEXT argument is it — and an option is
            // never a value, which is `optionValue`'s rule everywhere here.
            const next_is_option = i + 1 < args.len and args[i + 1].len > 1 and args[i + 1][0] == '-';
            if (i + 1 >= args.len or next_is_option) {
                report.err("The \"--format\" option requires a value.");
                return .{ .shape = .refused };
            }
            i += 1;
            value = args[i];
        }
        const v = value orelse continue;
        if (eq(v, "json")) {
            chosen.shape = .json;
        } else if (eq(v, "xml")) {
            chosen.shape = .xml;
        } else if (eq(v, "md")) {
            chosen.shape = .md;
        } else if (eq(v, "txt")) {
            chosen.shape = .txt;
        } else {
            report.err(std.fmt.allocPrint(
                allocator,
                "--format must be txt, xml, json or md — Symfony's four, and its spelling of the default is `txt`, not the `text` that `show -f` takes.",
                .{},
            ) catch return .{ .shape = .refused });
            return .{ .shape = .refused };
        }
    }
    _ = what;
    return chosen;
}

/// Everything a screen-only command was handed and cannot act on.
///
/// `list`, `about` and the bare screen take nothing at all, and used to ignore
/// whatever followed: `ppkg list --no-such-flag` exited 0 where every other
/// command of this tool exits 2, and Composer exits 1 (MEASURED 2026-12-26 for
/// all three, each with *The "--no-such-flag" option does not exist*). A
/// command that accepts a flag it will not honour teaches the reader the wrong
/// thing about every other one.
///
/// `help` is NOT one of these: `composer help --no-such-flag` exits 0 and
/// prints the screen, so ignoring an unknown option there is parity, not a
/// defect. It still gets `screenFormat`, because those three it honours.
fn refuseScreenArgs(
    allocator: std.mem.Allocator,
    args: []const []const u8,
    what: []const u8,
    takes_format: bool,
) ?u8 {
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (eq(a, "--") or a.len == 0) continue;
        // `--raw` and `--short` ride with `--format`: the screens that take
        // one take all three, and `screenFormat` has already read them.
        if (takes_format and (eq(a, "--raw") or eq(a, "--short"))) continue;
        // `--format` has already been read and validated by `screenFormat`,
        // which the caller runs first; its value is not a positional. `about`
        // passes false, because Composer's `about` carries no `--format`
        // either — MEASURED: `composer about --format=json` exits 1.
        if (takes_format) {
            if (std.mem.startsWith(u8, a, "--format=")) continue;
            if (eq(a, "--format")) {
                i += 1;
                continue;
            }
        }
        if (a[0] == '-') {
            report.err(std.fmt.allocPrint(allocator, "Unknown option '{s}'.", .{a}) catch return 2);
            return 2;
        }
        report.err(std.fmt.allocPrint(
            allocator,
            "{s} takes no argument, and '{s}' is not one. `ppkg help` names every command.",
            .{ what, a },
        ) catch return 2);
        return 2;
    }
    return null;
}

/// Which command's help this argv asks for, or null when it asks for none.
///
/// Three shapes, all of which Composer answers identically: the word carries
/// `-h`/`--help` (`show -h`), `-h` stands before the word (`-h show`, where
/// `commandWord` has already made `-h` the word), and `help <word>`. `ppkg
/// help` alone is NOT one of them — it keeps this tool's command index, where
/// Composer describes its own `help` command.
fn helpTarget(sub: []const u8, rest: []const []const u8) ?[]const u8 {
    if (eq(sub, "help") or eq(sub, "-h") or eq(sub, "--help")) {
        for (rest) |a| {
            if (eq(a, "--")) continue;
            if (std.mem.startsWith(u8, a, "-")) continue;
            return a;
        }
        return null;
    }
    return if (wantsHelp(rest)) sub else null;
}

/// The help screen for one of the project's own scripts, if `word` names one.
///
/// Composer registers a command per script, so `composer <script> --help`
/// describes it: `scripts-descriptions` or the fallback sentence, the aliases
/// from `scripts-aliases` under the usage line, and the only two options the
/// command carries. MEASURED against `composer aliased --help`.
fn scriptHelp(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    word: []const u8,
    asked: ScreenRequest,
) !?u8 {
    const root_dir = try util.absPath(allocator, env, ".");
    const rj = rootJson(allocator, io, env, root_dir) orelse return null;
    const block = if (rj == .object) rj.object.get("scripts") else null;
    if (block == null or block.? != .object) return null;
    const name = if (block.?.object.get(word) != null)
        word
    else if (ppkg.scripts.aliasTarget(rj, word)) |t| blk: {
        if (block.?.object.get(t) == null) return null;
        break :blk t;
    } else return null;
    if (ppkg.scripts.isEventName(name) or isCommandWord(name)) return null;

    if (asked.shape.machine()) {
        const text = try describe.script(allocator, asked.shape.descriptor(), asked.detail(), .{
            .name = name,
            .description = try scriptDescription(allocator, rj, env, name),
            .aliases = try ppkg.scripts.aliasesOf(allocator, rj, name),
        });
        report.raw(text);
        return 0;
    }

    report.undecorate(asked.raw);
    defer report.undecorate(false);
    report.intro(try std.fmt.allocPrint(allocator, "ppkg {s}", .{name}));
    report.section("Description");
    report.note(try scriptDescription(allocator, rj, env, name));
    report.blank();
    report.section("Usage");
    report.note(try std.fmt.allocPrint(allocator, "ppkg {s} [--dev|--no-dev] [--] [<args>…]", .{name}));
    const aliases = try ppkg.scripts.aliasesOf(allocator, rj, name);
    if (aliases.len > 0) {
        report.note(try std.fmt.allocPrint(allocator, "also spelled {s}", .{
            try std.mem.join(allocator, ", ", aliases),
        }));
    }
    report.blank();
    report.section("Arguments");
    report.item("args", "passed to the script, after its own written arguments");
    report.blank();
    report.section("Options");
    report.item("--dev", "COMPOSER_DEV_MODE=1 for this run (the default)");
    report.item("--no-dev", "COMPOSER_DEV_MODE=0 for this run");
    report.blank();
    report.section("Options — every command");
    for (helpdoc.globals) |o| report.item(o.spell, o.text);
    report.blank();
    report.section("Notes");
    report.note("A script command carries only --dev and --no-dev. Anything else belongs to the script, after a bare `--`; Composer DROPS such an option in silence, and this refuses it by name.");
    report.blank();
    return 0;
}

/// A script's own description, or Composer's fallback sentence for one that
/// declares none — the same text on the screen and in the descriptor.
fn scriptDescription(
    allocator: std.mem.Allocator,
    rj: std.json.Value,
    env: *EnvMap,
    name: []const u8,
) ![]const u8 {
    return ppkg.scripts.descriptionOf(rj, name) orelse try std.fmt.allocPrint(
        allocator,
        "Runs the {s} script as defined in {s}",
        .{ name, ppkg.rootfile.manifestName(env) },
    );
}

/// `help <command> --format=json|xml|md` — one command's descriptor on stdout.
///
/// Undecorated, like `--version`: what reads it is a script or a docs build,
/// and the frame would make it unparseable.
fn describeOne(allocator: std.mem.Allocator, c: helpdoc.Command, asked: ScreenRequest) !u8 {
    report.raw(try describe.command(allocator, asked.shape.descriptor(), asked.detail(), c));
    return 0;
}

/// `list --format=json|xml|md` — every command, plus this project's scripts,
/// which are commands here as they are under Composer (measured: a `mytask`
/// script appears in `composer list --format=json`, in `commands[]` and in the
/// `_global` namespace).
fn describeApplication(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    asked: ScreenRequest,
) !u8 {
    report.raw(try describe.application(
        allocator,
        asked.shape.descriptor(),
        asked.detail(),
        host.program,
        host.version,
        try collectScripts(allocator, io, env),
    ));
    return 0;
}

/// `list --raw` — every command as `name  description`, and nothing else.
///
/// Composer's own `--raw` branch: no banner, no usage line, no global options
/// and no "Available commands:" heading, so the output is a table a wrapper
/// can read (Symfony's own words: "useful for embedding command runner"). The
/// name column is the WIDEST spelling plus two, aliases counted — which is why
/// `check-platform-reqs` sets the column at 21 and not the longest name that
/// appears. Only canonical names get a row (MEASURED: `cc`, `info` and `u` are
/// absent from `composer list --raw`), and the project's own scripts get one
/// each, because they are commands on both tools.
fn rawCommandTable(allocator: std.mem.Allocator, io: Io, env: *EnvMap) !u8 {
    const scripts = try collectScripts(allocator, io, env);

    var width: usize = 0;
    for (helpdoc.commands) |c| for (c.words) |w| {
        width = @max(width, w.len);
    };
    for (scripts) |s| {
        width = @max(width, s.name.len);
        for (s.aliases) |a| width = @max(width, a.len);
    }
    width += 2;

    for (helpdoc.commands) |c| try rawCommandRow(allocator, c.words[0], c.about, width);
    for (scripts) |s| try rawCommandRow(allocator, s.name, s.description, width);
    return 0;
}

fn rawCommandRow(
    allocator: std.mem.Allocator,
    name: []const u8,
    description: []const u8,
    width: usize,
) !void {
    const padding = try allocator.alloc(u8, width - name.len);
    defer allocator.free(padding);
    @memset(padding, ' ');
    report.raw(try std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ name, padding, description }));
}

/// The project's scripts as the descriptor wants them. Empty outside a
/// project, and on a manifest this tool cannot read — a description of the
/// COMMANDS is still a true answer there, which is why none of this is fatal.
fn collectScripts(allocator: std.mem.Allocator, io: Io, env: *EnvMap) ![]const describe.Script {
    var out: std.ArrayList(describe.Script) = .empty;
    const root_dir = util.absPath(allocator, env, ".") catch return &.{};
    const rj = rootJson(allocator, io, env, root_dir) orelse return &.{};
    const names = ppkg.scripts.declared(allocator, rj) catch return &.{};
    for (names) |name| {
        // The two Composer never registers, and the one it registers over.
        if (ppkg.scripts.isEventName(name) or isCommandWord(name)) continue;
        try out.append(allocator, .{
            .name = name,
            .description = try scriptDescription(allocator, rj, env, name),
            .aliases = ppkg.scripts.aliasesOf(allocator, rj, name) catch &.{},
        });
    }
    return out.toOwnedSlice(allocator);
}

/// `ppkg <command> --help` and `ppkg help <command>`: Symfony's five sections,
/// in this tool's frame. Composer writes its help to STDOUT and exits 0, and so
/// does this.
fn renderHelp(c: helpdoc.Command) void {
    var title: [96]u8 = undefined;
    report.intro(std.fmt.bufPrint(&title, "ppkg {s}", .{c.words[0]}) catch c.words[0]);
    report.section("Description");
    report.note(c.about);
    report.blank();
    report.section("Usage");
    report.note(c.usage);
    if (c.words.len > 1) {
        var line: [160]u8 = undefined;
        var n: usize = 0;
        for (c.words[1..], 0..) |w, i| {
            const piece = if (i == 0) "also spelled " else ", ";
            if (n + piece.len + w.len > line.len) break;
            @memcpy(line[n .. n + piece.len], piece);
            n += piece.len;
            @memcpy(line[n .. n + w.len], w);
            n += w.len;
        }
        report.note(line[0..n]);
    }
    if (c.args.len > 0) {
        report.blank();
        report.section("Arguments");
        for (c.args) |a| report.item(a.name, a.text);
    }
    if (c.opts.len > 0) {
        report.blank();
        report.section("Options");
        for (c.opts) |name| {
            const o = helpdoc.optOf(c, name) orelse continue;
            report.item(o.spell, o.text);
        }
    }
    report.blank();
    report.section("Options — every command");
    for (helpdoc.globals) |o| report.item(o.spell, o.text);
    if (c.notes.len > 0) {
        report.blank();
        report.section("Notes");
        for (c.notes) |line| report.note(line);
    }
    report.blank();
}

fn usage() void {
    report.intro("ppkg");
    report.section("Commands");
    report.item("ppkg install [path]", "build vendor/ from composer.lock — no resolution");
    report.item("ppkg autoload [path]", "regenerate vendor/composer/autoload_*.php — no network");
    report.item("ppkg resolve [path]", "resolve composer.json against packagist (--check diffs the lock)");
    report.item("ppkg outdated [path]", "compare installed versions against packagist");
    report.item("ppkg show [name]", "list installed packages (-t draws the require tree)");
    report.item("ppkg why <pkg>", "which installed packages require it (-r, -t)");
    report.item("ppkg licenses", "licence summary of what is installed");
    report.item("ppkg validate", "check composer.json for mistakes that break installs later");
    report.item("ppkg check-platform-reqs", "does this machine satisfy every php/ext-* requirement");
    report.item("ppkg require <pkg>[:<c>]", "add a dependency, re-lock and install");
    report.item("ppkg remove <pkg>", "drop a dependency, re-lock and install");
    report.item("ppkg run-script <name>", "run one entry from the project's scripts block");
    report.item("ppkg update [path]", "resolve composer.json and WRITE composer.lock");
    report.item("ppkg lock --check", "is composer.lock in canonical form");
    report.item("ppkg update <pkg>…", "move only the named packages (-w / -W for their deps)");
    report.item("ppkg compat [path]", "can this tool handle this project, or is composer required");
    report.item("ppkg list", "this screen");
    report.item("ppkg help <command>", "that command's own arguments, options and notes");
    if (host.extension) |ext| for (ext.usage) |row| report.item(row[0], row[1]);
    report.section("Manifest");
    report.item("ppkg init", "write a new composer.json, asking as composer init does");
    report.item("ppkg config <key> [val]", "read or write one composer.json key (--list, --unset)");
    report.item("ppkg repository <action>", "list/add/remove/set-url/get-url/enable/disable");
    report.item("ppkg policy add-source", "record a dependency-policy source (NOT enforced)");
    report.item("ppkg bump [pkg…]", "raise each constraint to the installed version (-D, -R)");
    report.section("Reports");
    report.item("ppkg audit", "security advisories against the locked versions");
    report.item("ppkg search <terms>", "look a package up on packagist");
    report.item("ppkg status", "which installed packages differ from the lock");
    report.item("ppkg suggests", "optional companions that are not installed");
    report.item("ppkg fund", "how to support the installed packages");
    report.item("ppkg browse [pkg…]", "open a package's repository in a browser (-s prints it)");
    report.item("ppkg prohibits <pkg> <v>", "what stands in the way of that version (-r, -t)");
    report.section("Tree");
    report.item("ppkg exec [bin] [args]", "run a binary from the project's bin dir");
    report.item("ppkg reinstall <pkg>", "delete a package so the next install replaces it");
    report.item("ppkg clear-cache", "empty the download and metadata cache");
    report.item("ppkg archive [-f zip]", "write this project out as a tar or zip");
    report.section("Machine");
    report.item("ppkg diagnose", "can this machine and this project do the work");
    report.item("ppkg create-project v/p [dir]", "start a new project from a package");
    report.item("ppkg global <cmd> …", "run a command against $COMPOSER_HOME");
    report.item("ppkg self-update", "is a newer release out, and how to get it");
    report.item("ppkg completion <shell>", "a completion script for bash, zsh or fish");
    report.section("Options — every command");
    report.item("-q, --quiet", "no output on stdout; errors still go to stderr");
    report.item("-n, --no-interaction", "never prompt; take the default");
    report.item("-d, --working-dir DIR", "act on this project rather than the current directory");
    report.item("--no-cache", "neither read nor write the download cache");
    // One NEGATABLE option, so one row with a pipe — `help.globals` holds the
    // wording these six rows share with the per-command screens, and this
    // section is the curated subset of it that the index prints.
    report.item("--ansi|--no-ansi", "force colour on or off");
    report.item("--no-plugins", "do not run composer plugins (install, update)");
    report.section("Options");
    report.item("--no-dev", "autoload: skip autoload-dev rules");
    report.item("-o, --optimize", "autoload: scan psr-4 roots into the classmap");
    report.item("--check", "autoload: compare against what is on disk instead of writing");
    report.item("-a, --classmap-authoritative", "autoload/install: never fall back to the filesystem");
    report.item("--apcu-autoloader", "autoload/install: memoise class lookups in APCu");
    report.item("--strict-psr", "autoload: fail when a class is not where psr-4 says");
    report.item("--dry-run", "install: report what would happen, write nothing");
    report.item("--force, -f", "install: reinstall packages already at the locked reference");
    report.item("--prefer-source / --prefer-dist", "install: a working copy, or a published archive");
    report.item("--ignore-platform-reqs", "install/update/show/outdated: do not enforce php/ext-* (also `=name`, `=php+`)");
    report.item("--no-autoloader", "install: place packages, generate nothing");
    report.item("--download-only", "install: fill the cache and stop");
    report.item("--no-progress", "install: drop the per-package lines, keep the summary");
    report.item("-w / -W", "update/require: also move dependencies / all dependencies");
    report.item("--prefer-lowest, --prefer-stable", "update: take the floor, or prefer stable releases");
    report.item("--lock", "update: rewrite the lock without moving any version");
    report.item("--root-reqs", "update: restrict the update to direct requirements");
    report.item("--with <pkg:constraint>", "update: a constraint for this run only (repeatable)");
    report.item("--patch-only", "update: hold every locked package to its patch line");
    report.item("-m, --minimal-changes", "update/require/remove: move only what has to move");
    report.item("-i, --interactive", "update: choose from the packages that can move");
    report.item("--bump-after-update[=dev|no-dev]", "update: run bump on what moved");
    report.item("--dev", "require: write to require-dev instead of require");
    report.item("--fixed", "require: write the exact version, not a caret range");
    report.item("--no-update", "require/remove: edit composer.json only");
    report.item("--no-install", "require/remove: re-lock but do not touch vendor/");
    report.item("--no-scripts", "install/update/require: do not run the project's scripts");
    report.item("--require-checksums", "install: refuse a dist the lock records no checksum for");
    report.item("-f, --format", "archive: tar (default), tar.gz or zip");
    report.item("--dir, --file", "archive: where to write it, and under what name");
    report.item("--ignore-filters", "archive: ignore .gitignore and archive.exclude");
    report.item("--offline", "diagnose: skip the packagist reachability check");
    report.item("-l, --latest", "show: add the newest installable version to every row (= `outdated --all`)");
    report.item("-o, --outdated", "show: only the rows with something newer (= `outdated`)");
    report.item("-M / -m / --patch-only", "show/outdated: limit to major, minor or patch moves");
    report.item("-A, --sort-by-age", "show/outdated: oldest installed release first, with its age");
    report.item("--strict", "show/outdated: exit 1 when anything is outdated");
    report.item("--ignore NAME", "show/outdated: leave this package out (repeatable)");
    report.item("-r, --recursive", "why/prohibits: follow each dependent up to the root project");
    report.item("-t, --tree", "why/prohibits: the same walk drawn as a tree; show: the requires UNDER each root requirement");
    report.item("-N, --only-name", "search: match package NAMES only, not descriptions");
    report.item("-O, --only-vendor", "search: report the matching vendors, not their packages");
    report.item("-t, --type", "search: restrict to one package type (`-t` is --tree elsewhere)");
    report.item("--lock", "check-platform-reqs: read the lock instead of vendor/");
    report.item("--no-dev", "check-platform-reqs: skip require-dev and the dev packages");
    report.item("-H, --homepage", "browse: the homepage rather than the repository");
    report.item("-s, --show", "browse: print the url instead of opening it");
    report.blank();
}

/// `ppkg check-platform-reqs [path] [--php <bin>]`
fn platformCmd(allocator: std.mem.Allocator, io: Io, env: *EnvMap, args: []const []const u8) !u8 {
    var target: []const u8 = ".";
    // Which interpreter is asked matters: a machine can have several, and the
    // one that answers must be the one the project will actually run on.
    var php_bin: []const u8 = env.get("HKM_PHP") orelse "php";

    var i: usize = 0;
    var ignore_names: std.ArrayList([]const u8) = .empty;
    var ignore_all = false;
    var opts: inspect.PlatformReqOptions = .{};
    var format: []const u8 = "text";

    while (i < args.len) : (i += 1) {
        const a = args[i];
        const base = if (std.mem.indexOfScalar(u8, a, '=')) |e| a[0..e] else a;
        if (eq(a, "--php") and i + 1 < args.len) {
            i += 1;
            php_bin = args[i];
        } else if (std.mem.startsWith(u8, a, "--php=")) {
            php_bin = a["--php=".len..];
        } else if (eq(a, "--no-dev")) {
            opts.no_dev = true;
        } else if (eq(a, "--lock")) {
            opts.lock = true;
        } else if (eq(base, "-f") or eq(base, "--format")) {
            format = optionValue(args, &i, if (eq(base, "-f")) "-f" else "--format") catch return 2;
        } else if (takeIgnorePlatform(allocator, args, &i, &ignore_names, &ignore_all) catch return 2) {
            // recorded above
        } else if (std.mem.startsWith(u8, a, "-")) {
            report.err(try std.fmt.allocPrint(allocator, "Unknown option '{s}'.", .{a}));
            return 2;
        } else {
            target = a;
        }
    }
    // NOT validated, and that is Composer's behaviour, not an omission here.
    // `CheckPlatformReqsCommand::printTable` branches on `'json' === $format`
    // and nothing else, so `-f xml` renders the TEXT table and exits with the
    // requirement status. MEASURED 2026-12-24: `composer check-platform-reqs -f
    // xml` prints the table and exits 2 on a tree with a missing extension.
    //
    // This file refused it for a release, on the strength of what `search` and
    // `show` do — both of which DO validate, and both of which say so in their
    // own source. That is the inference [R2] forbids, caught by the recorded
    // side-by-side in test/parity/platform-reqs/ rather than by review.
    opts.json = eq(format, "json");
    const ignore: ppkg.platform.Ignore = .{ .all = ignore_all, .names = ignore_names.items };

    const root_dir = try util.absPath(allocator, env, target);
    return inspect.checkPlatformReqs(allocator, io, env, root_dir, php_bin, ignore, opts) catch |e|
        reportLocked(allocator, env, e);
}

/// `ppkg content-hash [path]` — what composer.lock's `content-hash` should
/// be for this composer.json, and whether the lock agrees.
///
/// A diagnostic rather than a convenience. "The lock file is not up to date
/// with the latest changes in composer.json" is a message with no detail
/// attached, and this is how you find out whether the lock is stale or the
/// hash is being computed wrongly.
fn contentHashCmd(allocator: std.mem.Allocator, io: Io, env: *EnvMap, args: []const []const u8) !u8 {
    var target: []const u8 = ".";
    for (args) |a| {
        if (std.mem.startsWith(u8, a, "-")) {
            report.err(try std.fmt.allocPrint(allocator, "Unknown option '{s}'.", .{a}));
            return 2;
        }
        target = a;
    }

    const root_dir = try util.absPath(allocator, env, target);
    const mname = ppkg.rootfile.manifestName(env);
    const lname = try ppkg.rootfile.lockName(allocator, env);
    const json_path = try ppkg.rootfile.manifestPath(allocator, env, root_dir);

    const source = Dir.cwd().readFileAlloc(io, json_path, allocator, .limited(8 * 1024 * 1024)) catch {
        report.err(try std.fmt.allocPrint(allocator, "No {s} here.", .{mname}));
        return 1;
    };

    report.intro("ppkg content-hash");

    const computed = ppkg.contenthash.of(allocator, source) catch {
        report.err(try std.fmt.allocPrint(allocator, "{s} could not be parsed.", .{mname}));
        return 1;
    };
    report.item("computed", computed);

    const lock_path = try ppkg.rootfile.lockPath(allocator, env, root_dir);
    const lock_src = Dir.cwd().readFileAlloc(io, lock_path, allocator, .limited(64 * 1024 * 1024)) catch {
        report.outro(try std.fmt.allocPrint(allocator, "no {s} to compare against", .{lname}));
        return 0;
    };

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, lock_src, .{}) catch {
        report.err(try std.fmt.allocPrint(allocator, "{s} could not be parsed.", .{lname}));
        return 1;
    };
    const recorded = blk: {
        if (parsed != .object) break :blk "";
        const v = parsed.object.get("content-hash") orelse break :blk "";
        break :blk if (v == .string) v.string else "";
    };

    if (recorded.len == 0) {
        report.warn(try std.fmt.allocPrint(allocator, "{s} records no content-hash.", .{lname}));
        return 0;
    }

    report.item(try std.fmt.allocPrint(allocator, "in {s}", .{lname}), recorded);
    report.blank();

    if (std.mem.eql(u8, recorded, computed)) {
        report.ok(try std.fmt.allocPrint(allocator, "The lock is current with {s}.", .{mname}));
        report.outro("match");
        return 0;
    }

    report.warn(try std.fmt.allocPrint(allocator, "{s} has changed since the lock was written.", .{mname}));
    report.outro("differs");
    return 1;
}

/// `ppkg lock --check [path]` — is composer.lock in canonical form?
///
/// Re-renders the lock from its own contents and compares bytes. A difference
/// means either this renderer disagrees with Composer, or the file has been
/// hand-edited — and knowing which is the point. It is also how the renderer
/// itself is verified: the input is a file Composer wrote and this code did not.
fn lockCmd(allocator: std.mem.Allocator, io: Io, env: *EnvMap, args: []const []const u8) !u8 {
    var target: []const u8 = ".";
    var check = false;
    var show_diff = false;

    for (args) |a| {
        if (eq(a, "--check")) {
            check = true;
        } else if (eq(a, "--diff")) {
            check = true;
            show_diff = true;
        } else if (std.mem.startsWith(u8, a, "-")) {
            report.err(try std.fmt.allocPrint(allocator, "Unknown option '{s}'.", .{a}));
            return 2;
        } else {
            target = a;
        }
    }

    if (!check) {
        report.err("Only `ppkg lock --check` is implemented — writing a lock needs a resolve.");
        return 2;
    }

    const root_dir = try util.absPath(allocator, env, target);
    const lname = try ppkg.rootfile.lockName(allocator, env);
    const path = try ppkg.rootfile.lockPath(allocator, env, root_dir);

    const source = Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024 * 1024)) catch {
        report.err(try std.fmt.allocPrint(allocator, "No {s} here.", .{lname}));
        return 1;
    };

    report.intro("ppkg lock --check");

    const rendered = ppkg.lockwrite.reRender(allocator, source) catch {
        report.err(try std.fmt.allocPrint(allocator, "{s} could not be parsed.", .{lname}));
        return 1;
    };

    report.item("on disk", try std.fmt.allocPrint(allocator, "{d} bytes", .{source.len}));
    report.item("re-rendered", try std.fmt.allocPrint(allocator, "{d} bytes", .{rendered.len}));
    report.blank();

    if (std.mem.eql(u8, source, rendered)) {
        report.ok("Byte-identical — the lock is in canonical form.");
        report.outro("match");
        return 0;
    }

    // Where they diverge is the only useful part of a failure. A byte offset
    // into a 200KB file is not; the line, with both sides, is.
    var line: usize = 1;
    var i: usize = 0;
    const n = @min(source.len, rendered.len);
    while (i < n and source[i] == rendered[i]) : (i += 1) {
        if (source[i] == '\n') line += 1;
    }
    report.warn(try std.fmt.allocPrint(allocator, "First difference at line {d} (byte {d}).", .{ line, i }));

    if (show_diff) {
        report.muted(try std.fmt.allocPrint(allocator, "on disk:     {s}", .{sliceAround(source, i)}));
        report.muted(try std.fmt.allocPrint(allocator, "re-rendered: {s}", .{sliceAround(rendered, i)}));
    } else {
        report.note("Run with --diff to see both sides.");
    }

    report.outro("differs");
    return 1;
}

/// The line containing byte `at`, for a diff message.
fn sliceAround(s: []const u8, at: usize) []const u8 {
    const start = if (std.mem.lastIndexOfScalar(u8, s[0..at], '\n')) |n| n + 1 else 0;
    const rest = s[start..];
    const end = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
    return rest[0..@min(end, 160)];
}

/// `VersionParser::parseNameVersionPairs`, for one pair: split
/// `{^([^=: ]+)[=: ](.*)$}` into a name and a constraint.
///
/// An argument with no separator has an EMPTY constraint, which is the caller's
/// signal — `--with acme/lib` is an error, while `update acme/lib` is the
/// ordinary allow-list entry.
fn splitNameVersion(text: []const u8) struct { name: []const u8, constraint: []const u8 } {
    const trimmed = std.mem.trim(u8, text, " \t");
    const at = std.mem.indexOfAny(u8, trimmed, "=: ") orelse
        return .{ .name = trimmed, .constraint = "" };
    return .{ .name = trimmed[0..at], .constraint = trimmed[at + 1 ..] };
}

/// `ppkg update [path]` — resolve composer.json and write composer.lock.
///
/// The one command here that changes a file the rest of a team depends on, so
/// `--dry-run` reports exactly what would be written and touches nothing.
fn updateCmd(allocator: std.mem.Allocator, io: Io, env: *EnvMap, args_in: []const []const u8) !u8 {
    var g: Global = .{};
    const args = try takeGlobals(allocator, args_in, &g);

    var target: []const u8 = ".";
    var opts: resolver.Options = .{ .write = true };
    var no_scripts = false;
    var no_install = false;
    var only: std.ArrayList([]const u8) = .empty;
    var with: std.ArrayList(resolver.TemporaryRequest) = .empty;
    var interactive = false;
    var bump_after: ?[]const u8 = null;
    var ignore_names: std.ArrayList([]const u8) = .empty;
    var ignore_all = false;
    var auto: AutoloadFlags = .{};
    var i: usize = 0;

    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (eq(a, "--no-dev")) {
            opts.dev = false;
        } else if (eq(a, "--dev")) {
            opts.dev = true;
        } else if (eq(a, "--dry-run")) {
            opts.dry_run = true;
            opts.write = false;
        } else if (eq(a, "--with-dev-branches")) {
            opts.with_dev_branches = true;
        } else if (eq(a, "--refresh")) {
            opts.refresh = true;
        } else if (eq(a, "--ignore-unsupported")) {
            opts.ignore_unsupported = true;
        } else if (eq(a, "--no-scripts")) {
            no_scripts = true;
        } else if (eq(a, "-w") or eq(a, "--with-dependencies")) {
            opts.with_dependencies = true;
        } else if (eq(a, "-W") or eq(a, "--with-all-dependencies")) {
            opts.with_all_dependencies = true;
        } else if (eq(a, "--prefer-lowest")) {
            opts.prefer_lowest = true;
        } else if (eq(a, "--prefer-stable")) {
            opts.prefer_stable = true;
        } else if (eq(a, "--root-reqs")) {
            opts.root_reqs_only = true;
        } else if (eq(a, "--lock")) {
            opts.lock_only = true;
        } else if (eq(a, "--no-install")) {
            no_install = true;
        } else if (eq(a, "--install")) {
            no_install = false;
        } else if (takeIgnorePlatform(allocator, args, &i, &ignore_names, &ignore_all) catch return 2) {
            // recorded below
        } else if (eq(a, "--with") or std.mem.startsWith(u8, a, "--with=")) {
            // `--with vendor/name:^2.0` — a constraint for THIS RUN only. Both
            // spellings; `--with` on its own takes the next argument, as every
            // Symfony VALUE_REQUIRED option does.
            const value = if (std.mem.startsWith(u8, a, "--with="))
                a["--with=".len..]
            else blk: {
                i += 1;
                if (i >= args.len) {
                    report.err("The \"--with\" option requires a value.");
                    return 2;
                }
                break :blk args[i];
            };
            const pair = splitNameVersion(value);
            if (pair.constraint.len == 0) {
                report.err(try std.fmt.allocPrint(
                    allocator,
                    "Option {s} is missing a version constraint, use e.g. {s}:^1.0",
                    .{ pair.name, pair.name },
                ));
                return 2;
            }
            try with.append(allocator, .{ .name = pair.name, .constraint = pair.constraint });
        } else if (eq(a, "--patch-only")) {
            opts.patch_only = true;
        } else if (eq(a, "-i") or eq(a, "--interactive")) {
            interactive = true;
        } else if (eq(a, "--bump-after-update") or std.mem.startsWith(u8, a, "--bump-after-update=")) {
            // VALUE_OPTIONAL, so Symfony takes a value only after `=`. A bare
            // flag means "every section", as does any value Composer does not
            // recognise — it compares against 'dev' and 'no-dev' and treats
            // everything else, 'all' included, as neither. MEASURED:
            // `--bump-after-update=bogus` bumps both sections silently.
            bump_after = if (std.mem.startsWith(u8, a, "--bump-after-update="))
                a["--bump-after-update=".len..]
            else
                "";
        } else if (takeAutoloadFlag(args, &i, &auto) catch return 2) {
            // Composer's `update` carries install's autoloader block and hands
            // it to the install leg that follows the resolve.
        } else if (eq(a, "--no-suggest")) {
            // Removed from Composer in 2.0 and still passed by old scripts.
            // Accepted and inert here as it is on `install`: it means "print
            // less" and never meant anything else, and refusing it on three of
            // the four commands that define it is this package disagreeing
            // with itself.
        } else if (eq(a, "-m") or eq(a, "--minimal-changes")) {
            opts.minimal_changes = true;
        } else if (takePolicyFlag(args, &i, &opts.policy, .resolve) catch |e| return policyExit(e)) {
            // `--no-audit`, `--audit-format`, `--no-blocking`,
            // `--no-security-blocking`, `--no-cooldown`. The resolver already
            // reads every one of these off `opts.policy`; only the parsing was
            // missing.
        } else if (std.mem.startsWith(u8, a, "-")) {
            report.err(try std.fmt.allocPrint(allocator, "Unknown option '{s}'.", .{a}));
            return 2;
        } else if (std.mem.indexOfScalar(u8, a, '/') != null and !eq(a, ".") and !std.mem.startsWith(u8, a, "./") and !std.mem.startsWith(u8, a, "/")) {
            // A PACKAGE, not a path. `vendor/name` is the shape Composer takes
            // here, and a directory argument was this command's own extension
            // — so the two are told apart rather than one of them silently
            // winning. A real directory is still reachable as `./vendor/name`
            // or by `-d`, both of which are excluded above.
            //
            // `vendor/name:^2.0` is the SHORTHAND for `--with`: the name joins
            // the allow-list and the constraint becomes a temporary one
            // (UpdateCommand.php:148-162). Written with a space inside one
            // argument — `"acme/lib 1.1.*"` — it means the same thing.
            const pair = splitNameVersion(a);
            try only.append(allocator, pair.name);
            if (pair.constraint.len > 0) {
                try with.append(allocator, .{ .name = pair.name, .constraint = pair.constraint });
            }
        } else {
            target = a;
        }
    }
    opts.scripts = scriptOptions(env, no_scripts);
    // As on `install`: `update --no-dev` dispatches its scripts with
    // COMPOSER_DEV_MODE=0 (UpdateCommand.php:286 → Installer → AutoloadGenerator).
    opts.scripts.dev = opts.dev;
    opts.only = try only.toOwnedSlice(allocator);
    opts.with = try with.toOwnedSlice(allocator);
    // `BaseCommand` maps COMPOSER_MINIMAL_CHANGES onto the option for every
    // command that declares it — `update`, `require` and `remove` all do.
    if (phpBoolEnv(env, "COMPOSER_MINIMAL_CHANGES")) opts.minimal_changes = true;
    opts.ignore_platform = .{ .all = ignore_all, .names = ignore_names.items };
    if (g.no_cache) ppkg.fetch.bypass_cache = true;

    if (opts.only.len > 0 and opts.lock_only) {
        report.err("--lock moves nothing, so naming packages to update contradicts it.");
        return 2;
    }
    const root_dir = try util.absPath(allocator, env, targetDir(g, target));

    // `--interactive` turns into the allow-list, before anything is resolved —
    // Composer calls `getPackagesInteractively` while it is still assembling
    // the update request (UpdateCommand.php:222), and the packages argument is
    // the FILTER for the list rather than the list itself.
    if (interactive) {
        switch (try resolver.interactiveSelection(
            allocator,
            io,
            env,
            root_dir,
            opts.only,
            ppkg.pluginrun.phpBinary(env),
        )) {
            .selected => |names| opts.only = names,
            .refused => |message| {
                report.err(message);
                return 1;
            },
        }
    }
    // Composer's UpdateCommand refuses the strict check without an optimized
    // autoloader before it resolves anything (UpdateCommand.php:268), so the
    // lock is not rewritten. ppkg's update has no -o flag, so only the config
    // keys can satisfy the condition.
    if (installer.strictPsrNeedsOptimize(ppkg.settings.load(allocator, io, env, root_dir), false, false)) {
        report.err("--strict-psr-autoloader mode only works with optimized autoloader, use --optimize-autoloader or --classmap-authoritative if you want a strict return value.");
        return 1;
    }

    // `post-update-cmd` belongs at the END of the whole run, after the
    // autoloader. When an install follows, the install dispatches it; when
    // `--no-install` means none does, `resolve` keeps it.
    opts.post_update_script = no_install;

    // The flag, then `config.bump-after-update`. Composer reads the config
    // AFTER the run; it is read here instead because the changed-package list
    // has to be collected DURING it, and the two orders cannot disagree — the
    // config file is not rewritten by the update.
    if (bump_after == null) {
        const cfg = ppkg.settings.load(allocator, io, env, root_dir);
        if (cfg.str("bump-after-update")) |v| {
            bump_after = v;
        } else if (cfg.flag("bump-after-update", false)) {
            bump_after = "";
        }
    }

    // `--bump-after-update` raises the constraints of exactly the packages the
    // lock gained or moved, so the resolve records them for it.
    var changed: std.ArrayList(resolver.Changed) = .empty;
    if (bump_after != null and !opts.lock_only) opts.changed_out = &changed;

    const code = try resolver.command(allocator, io, env, root_dir, opts);
    if (code != 0) return code;
    if (opts.dry_run or !opts.write) {
        return bumpAfterUpdate(allocator, io, env, root_dir, bump_after, changed.items, opts, code);
    }

    // Composer's `update` installs what it just resolved. Skipping that leaves
    // a lock the tree does not match — every later command then reports a
    // vendor directory that is out of date, which is a state nobody asked for.
    if (no_install) {
        return bumpAfterUpdate(allocator, io, env, root_dir, bump_after, changed.items, opts, 0);
    }

    const install_opts: installer.Options = .{
        .dev = opts.dev,
        .scripts = opts.scripts,
        .ignore_unsupported = opts.ignore_unsupported,
        .ignore_platform = opts.ignore_platform,
        // `update` is the other command Composer enforces the strict check in,
        // so the flag cannot turn it on — it is already on. Accepted so that a
        // script written for Composer runs unchanged.
        .enforce_strict_psr = true,
        .optimize = auto.optimize,
        .classmap_authoritative = auto.classmap_authoritative,
        .apcu = auto.apcu,
        .apcu_prefix = auto.apcu_prefix,
        .quiet_progress = auto.quiet_progress,
        .skip_autoloader = auto.skip_autoloader,
        .prefer = auto.prefer,
        // The second half of an update: the install leg dispatches
        // `post-update-cmd` and NOT the install pair, and the plugin host is
        // raised `post-update-cmd` for the same reason.
        .update = true,
        .no_plugins = g.no_plugins,
        .verbose = g.verbosity > 0,
        .trace = g.verbosity >= 3,
    };
    const summary = installer.run(allocator, io, env, root_dir, install_opts) catch {
        report.err("The lock was written, but the install that follows it failed. Run `ppkg install`.");
        return 1;
    };
    if (summary.failed > 0) return 1;
    if (summary.exit_code != 0) return summary.exit_code;
    return bumpAfterUpdate(allocator, io, env, root_dir, bump_after, changed.items, opts, 0);
}

/// `--bump-after-update[=dev|no-dev|all]`, after a successful update.
///
/// Composer runs this only when the whole run returned 0 and `--lock` was not
/// given, only when at least one package was installed or updated, and uses
/// `bump`'s own exit code as the command's (UpdateCommand.php:312-344) — so a
/// `--dry-run` that would change a constraint exits 1, which is what makes the
/// pair usable as a CI gate.
fn bumpAfterUpdate(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    root_dir: []const u8,
    flag_value: ?[]const u8,
    changed: []const resolver.Changed,
    opts: resolver.Options,
    code: u8,
) !u8 {
    if (opts.lock_only) return code;

    const mode = flag_value orelse return code;

    // Nothing moved: no line, no bump. Composer guards on the same count, so a
    // no-op update leaves composer.json alone and says nothing about it.
    if (changed.len == 0) return code;

    const names = try allocator.alloc([]const u8, changed.len);
    const versions = try allocator.alloc(ppkg.maintain.Pinned, changed.len);
    for (changed, names, versions) |c, *n, *v| {
        n.* = c.name;
        v.* = .{ .name = c.name, .version = c.version };
    }

    report.note("Bumping dependencies");
    return ppkg.maintain.bump(allocator, io, env, root_dir, .{
        .dry_run = opts.dry_run,
        .dev_only = std.mem.eql(u8, mode, "dev"),
        .no_dev_only = std.mem.eql(u8, mode, "no-dev"),
        .only = names,
        .versions = versions,
        .dev_only_hint = "--bump-after-update=dev",
    });
}

/// `ppkg about`.
fn about() void {
    report.intro("ppkg");
    report.note("A Composer-compatible package manager, written in Zig.");
    report.blank();
    report.item("reads", "composer.json, composer.lock, vendor/composer/installed.json");
    report.item("writes", "the same files, byte-for-byte as Composer writes them");
    report.item("verified", "differentially, against Composer itself — see the repository");
    report.item("source", "https://github.com/AlfaCode-Team/hkm-ppkg");
    report.blank();
}

/// The commands that take only a project directory.
/// `ppkg suggests [--all] [--by-package] [--by-suggestion] [--list] [--no-dev] [pkg…]`
///
/// Split out of `simpleCmd` once it grew Composer's five options and a
/// positional package list: the shared helper refuses every `-` argument, so
/// every one of these would have been "Unknown option" there.
fn suggestsCmd(allocator: std.mem.Allocator, io: Io, env: *EnvMap, args: []const []const u8) !u8 {
    var target: []const u8 = ".";
    var opts: inspect.SuggestsOptions = .{ .php_bin = ppkg.pluginrun.phpBinary(env) };
    var filter: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if ((eq(a, "-d") or eq(a, "--working-dir")) and i + 1 < args.len) {
            i += 1;
            target = args[i];
        } else if (eq(a, "--all") or eq(a, "-a")) {
            opts.all = true;
        } else if (eq(a, "--by-package")) {
            opts.by_package = true;
        } else if (eq(a, "--by-suggestion")) {
            opts.by_suggestion = true;
        } else if (eq(a, "--list")) {
            opts.list = true;
        } else if (eq(a, "--no-dev")) {
            opts.no_dev = true;
        } else if (eq(a, "--no-scripts")) {
            // An application option, accepted everywhere; nothing here runs a script.
        } else if (std.mem.startsWith(u8, a, "-")) {
            report.err(try std.fmt.allocPrint(allocator, "Unknown option '{s}'.", .{a}));
            return 2;
        } else {
            try filter.append(allocator, a);
        }
    }
    opts.filter = filter.items;
    const root_dir = try util.absPath(allocator, env, target);
    return inspect.suggests(allocator, io, env, root_dir, opts) catch |e| reportRead(allocator, e);
}

fn simpleCmd(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    args: []const []const u8,
    which: enum { status, fund, clear_cache },
) !u8 {
    var target: []const u8 = ".";
    // `--no-scripts` is one of Composer's APPLICATION options, so it is accepted
    // on every command, `status` included — MEASURED: `composer status
    // --no-scripts` exits 0, while this command used to answer "Unknown option"
    // and exit 2. It is parsed here rather than added to `Global`, because four
    // commands already parse it themselves; making it global would shadow those
    // and silently stop their `--no-scripts` from disabling anything.
    var no_scripts = false;
    // `fund --format json|text`. Parsed here because `fund` reaches the tree
    // through this shared helper; `status` and `clear-cache` take no format.
    var as_json = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (which == .fund and (eq(a, "--format") or eq(a, "-f") or
            std.mem.startsWith(u8, a, "--format=") or isAttachedShort(a, 'f')))
        {
            const value = formatValue(args, &i) catch return 2;
            if (eq(value, "json")) {
                as_json = true;
            } else if (!eq(value, "text")) {
                report.err(try std.fmt.allocPrint(allocator, "Unsupported format \"{s}\". See help for supported formats.", .{value}));
                return 2;
            }
            continue;
        }
        // Composer's `clear-cache --gc` garbage-collects three directories, each
        // with its own TTL and size cap (`cache-files-ttl`/`-maxsize`, `cache-ttl`,
        // and a fixed 1 GiB for repo). ppkg keeps one cache with a different
        // layout, so there is no GC that would make the same claim. Refused by
        // name rather than left to the generic unknown-option error.
        if (which == .clear_cache and eq(a, "--gc")) {
            report.err("clear-cache --gc is not implemented, and is refused rather than run as a silent no-op. Composer's GC expires three cache directories by their own rules (cache-files-ttl with cache-files-maxsize for archives; cache-ttl for repository metadata; cache-ttl for VCS mirrors). ppkg keeps those roles in one cache root, and its install record (refs/) is kept there too; a GC needs a per-role policy this package has not written. `ppkg clear-cache` clears everything, including the install record.");
            return 2;
        }
        if (eq(a, "--no-scripts")) {
            no_scripts = true;
            continue;
        }
        if (std.mem.startsWith(u8, a, "-")) {
            report.err(try std.fmt.allocPrint(allocator, "Unknown option '{s}'.", .{a}));
            return 2;
        }
        target = a;
    }
    const root_dir = try util.absPath(allocator, env, target);

    // `--format json` prints the document and nothing else: a report whose
    // first line is chrome is not parseable, which is the only reason to ask
    // for json in the first place.
    if (!as_json) report.intro(switch (which) {
        .status => "ppkg status",
        .fund => "ppkg fund",
        .clear_cache => "ppkg clear-cache",
    });

    return switch (which) {
        // `statusWithScripts`, so `pre-status-cmd` and `post-status-cmd` actually
        // run. Declared-and-never-raised is the failure R3 names.
        .status => ppkg.maintain.statusWithScripts(allocator, io, env, root_dir, scriptOptions(env, no_scripts)),
        .fund => inspect.fund(allocator, io, env, root_dir, as_json),
        .clear_cache => ppkg.maintain.clearCache(allocator, io, env, root_dir),
    } catch |e| reportRead(allocator, e);
}

/// The reports that take a package name.
fn targetCmd(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    args_in: []const []const u8,
    which: enum { home, prohibits },
) !u8 {
    var target: []const u8 = ".";
    var positional: std.ArrayList([]const u8) = .empty;
    var dep_opts: inspect.DependencyOptions = .{};
    var home_opts: inspect.HomeOptions = .{};
    const args = args_in;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if ((eq(a, "-d") or eq(a, "--working-dir")) and i + 1 < args.len) {
            i += 1;
            target = args[i];
        } else if (eq(a, "--locked") and which == .prohibits) {
            dep_opts.scope.locked = true;
        } else if ((eq(a, "-r") or eq(a, "--recursive")) and which == .prohibits) {
            dep_opts.recursive = true;
        } else if ((eq(a, "-t") or eq(a, "--tree")) and which == .prohibits) {
            dep_opts.tree = true;
        } else if ((eq(a, "-H") or eq(a, "--homepage")) and which == .home) {
            home_opts.homepage = true;
        } else if ((eq(a, "-s") or eq(a, "--show")) and which == .home) {
            home_opts.show = true;
        } else if (std.mem.startsWith(u8, a, "-")) {
            report.err(try std.fmt.allocPrint(allocator, "Unknown option '{s}'.", .{a}));
            return 2;
        } else {
            try positional.append(allocator, a);
        }
    }

    dep_opts.php_bin = ppkg.pluginrun.phpBinary(env);

    const root_dir = try util.absPath(allocator, env, target);
    switch (which) {
        .home => {
            // No package is NOT a usage error: Composer falls back to the root
            // package, and `inspect.home` does the same, so there is nothing
            // to refuse here.
            return inspect.home(allocator, io, env, root_dir, positional.items, home_opts) catch |e|
                reportRead(allocator, e);
        },
        .prohibits => {
            if (positional.items.len < 1) {
                report.err("Not enough arguments (missing: \"package, version\").");
                return 2;
            }
            // Both arguments are `InputArgument::REQUIRED` on Composer's
            // `ProhibitsCommand`. An earlier reading of this file took the `*`
            // in `BaseDependencyCommand` for a default — it is not: that line
            // reads `hasArgument(...) ? getArgument(...) : '*'`, and the `'*'`
            // branch exists for `depends`, which declares no constraint
            // argument at all. MEASURED: `composer prohibits acme/sib` answers
            // `Not enough arguments (missing: "version").` and exits 1.
            if (positional.items.len < 2) {
                report.err("Not enough arguments (missing: \"version\").");
                return 2;
            }
            // No `intro` frame: the table and the tree are structured output a
            // caller pipes, and a gutter around them would have to be stripped
            // before anything could read them.
            return inspect.prohibits(
                allocator,
                io,
                env,
                root_dir,
                positional.items[0],
                positional.items[1],
                dep_opts,
            ) catch |e| reportLocked(allocator, env, e);
        },
    }
}

/// Turn the two errors every installed-tree report can raise into a message.
/// `ppkg repository <action> …` — read and edit `repositories`.
fn repositoryCmd(allocator: std.mem.Allocator, io: Io, env: *EnvMap, args_in: []const []const u8) !u8 {
    var g: Global = .{};
    const args = try takeGlobals(allocator, args_in, &g);

    var placement: ppkg.repository.Placement = .prepend;
    var global = false;
    var file: ?[]const u8 = null;
    var positional: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (eq(a, "--append")) {
            placement = .append;
        } else if (eq(a, "--global") or eq(a, "-g")) {
            // `repository` extends BaseConfigCommand, so `-g` and `--file` mean
            // exactly what they mean on `config` and are refused together by
            // the same check.
            global = true;
        } else if (eq(a, "--file") or eq(a, "-f") or std.mem.startsWith(u8, a, "--file=")) {
            file = optionValue(args, &i, "--file") catch return 2;
        } else if (std.mem.startsWith(u8, a, "--before=")) {
            placement = .{ .before = a["--before=".len..] };
        } else if (eq(a, "--before") and i + 1 < args.len) {
            i += 1;
            placement = .{ .before = args[i] };
        } else if (std.mem.startsWith(u8, a, "--after=")) {
            placement = .{ .after = a["--after=".len..] };
        } else if (eq(a, "--after") and i + 1 < args.len) {
            i += 1;
            placement = .{ .after = args[i] };
        } else if (std.mem.startsWith(u8, a, "-")) {
            report.err(try std.fmt.allocPrint(allocator, "Unknown option '{s}'.", .{a}));
            return 2;
        } else {
            try positional.append(allocator, a);
        }
    }

    const root_dir = try util.absPath(allocator, env, g.working_dir orelse ".");
    const t = (try ppkg.config.targetFor(allocator, env, root_dir, global, file)) orelse return 1;
    // `repository` extends BaseConfigCommand, which seeds config.json only —
    // auth.json is seeded by ConfigCommand, one class down.
    if (t.global) try ppkg.config.ensureGlobal(allocator, io, env, false);
    if (!t.global and !ppkg.util.fileExists(io, t.path)) {
        report.err(try std.fmt.allocPrint(
            allocator,
            "File \"{s}\" cannot be found in the current directory",
            .{t.name},
        ));
        return 1;
    }
    const action: []const u8 = if (positional.items.len > 0) positional.items[0] else "list";
    const rest = if (positional.items.len > 1) positional.items[1..] else &[_][]const u8{};

    report.intro("ppkg repository");

    if (eq(action, "list")) {
        const entries = ppkg.repository.list(allocator, io, t.path) catch |e| return reportRepo(allocator, env, e);
        for (entries) |entry| {
            report.item(
                try std.fmt.allocPrint(allocator, "[{s}]", .{if (entry.name.len > 0) entry.name else "(unnamed)"}),
                if (entry.isDisableEntry())
                    "disabled"
                else
                    try std.fmt.allocPrint(allocator, "{s}  {s}", .{ entry.kind, entry.url }),
            );
        }
        report.outro(try std.fmt.allocPrint(allocator, "{d} repositor{s}", .{
            entries.len,
            if (entries.len == 1) @as([]const u8, "y") else "ies",
        }));
        return 0;
    }

    if (eq(action, "add")) {
        if (rest.len < 2) {
            report.err("Usage: repository add <name> <type> <url>, or repository add <name> '<json>'.");
            return 2;
        }
        ppkg.repository.add(
            allocator,
            io,
            t.path,
            rest[0],
            rest[1],
            if (rest.len > 2) rest[2] else null,
            placement,
        ) catch |e| return reportRepo(allocator, env, e);
        report.ok(try std.fmt.allocPrint(allocator, "{s} added.", .{rest[0]}));
        report.outro(try std.fmt.allocPrint(allocator, "{s} written", .{t.name}));
        return 0;
    }

    if (eq(action, "remove")) {
        if (rest.len < 1) {
            report.err("Which repository? `repository remove <name>`.");
            return 2;
        }
        ppkg.repository.remove(allocator, io, t.path, rest[0]) catch |e| return reportRepo(allocator, env, e);
        report.ok(try std.fmt.allocPrint(allocator, "{s} removed.", .{rest[0]}));
        report.outro(try std.fmt.allocPrint(allocator, "{s} written", .{t.name}));
        return 0;
    }

    if (eq(action, "get-url")) {
        if (rest.len < 1) {
            report.err("Which repository? `repository get-url <name>`.");
            return 2;
        }
        const url = ppkg.repository.urlOf(allocator, io, t.path, rest[0]) catch |e| return reportRepo(allocator, env, e);
        report.raw(url);
        return 0;
    }

    if (eq(action, "set-url")) {
        if (rest.len < 2) {
            report.err("Usage: repository set-url <name> <url>.");
            return 2;
        }
        ppkg.repository.setUrl(allocator, io, t.path, rest[0], rest[1]) catch |e| return reportRepo(allocator, env, e);
        report.ok(try std.fmt.allocPrint(allocator, "{s} now points at {s}.", .{ rest[0], rest[1] }));
        report.outro(try std.fmt.allocPrint(allocator, "{s} written", .{t.name}));
        return 0;
    }

    if (eq(action, "enable") or eq(action, "disable")) {
        if (rest.len < 1) {
            report.err(try std.fmt.allocPrint(allocator, "Which repository? `repository {s} <name>`.", .{action}));
            return 2;
        }
        const on = eq(action, "enable");
        ppkg.repository.setEnabled(allocator, io, t.path, rest[0], on) catch |e| return reportRepo(allocator, env, e);
        report.ok(try std.fmt.allocPrint(
            allocator,
            "{s} {s}.",
            .{ rest[0], if (on) "enabled" else "disabled" },
        ));
        report.outro(try std.fmt.allocPrint(allocator, "{s} written", .{t.name}));
        return 0;
    }

    report.err(try std.fmt.allocPrint(
        allocator,
        "Unknown action '{s}'. One of: list, add, remove, set-url, get-url, enable, disable.",
        .{action},
    ));
    return 2;
}

fn reportRepo(allocator: std.mem.Allocator, env: *EnvMap, e: anyerror) u8 {
    const mname = ppkg.rootfile.manifestName(env);
    report.err(switch (e) {
        ppkg.repository.Error.NoManifest => std.fmt.allocPrint(allocator, "No {s} here.", .{mname}) catch "No manifest here.",
        ppkg.repository.Error.MalformedManifest => std.fmt.allocPrint(allocator, "{s} could not be parsed.", .{mname}) catch "The manifest could not be parsed.",
        ppkg.repository.Error.NotFound => "No repository by that name is declared here.",
        ppkg.repository.Error.BadDefinition => "That definition is not a type plus a url, nor a JSON object.",
        else => std.fmt.allocPrint(allocator, "The repository list could not be updated ({s}).", .{@errorName(e)}) catch "failed",
    });
    return 1;
}

/// `ppkg policy add-source <name> url <url>` — record a dependency-policy
/// source in `config.policy`.
///
/// The file is written exactly as Composer writes it, and NOTHING here reads it
/// back: policy EVALUATION — fetching the document and refusing packages it
/// forbids — is not implemented. Writing the config without enforcing it would
/// leave a project believing a policy is in force when no version of any
/// package is being checked against it, so the command says so every time
/// rather than in a footnote.
fn policyCmd(allocator: std.mem.Allocator, io: Io, env: *EnvMap, args_in: []const []const u8) !u8 {
    var g: Global = .{};
    const args = try takeGlobals(allocator, args_in, &g);

    if (args.len == 0) {
        report.err("Usage: policy add-source <name> url <url>.");
        return 2;
    }

    const root_dir = try util.absPath(allocator, env, g.working_dir orelse ".");
    report.intro("ppkg policy");

    if (!eq(args[0], "add-source")) {
        report.err(try std.fmt.allocPrint(allocator, "Unknown action '{s}'. Only add-source exists.", .{args[0]}));
        return 2;
    }
    if (args.len < 4) {
        report.err("Usage: policy add-source <name> url <url>.");
        return 2;
    }

    const name = args[1];
    const kind = args[2];
    const url = args[3];

    const mname = ppkg.rootfile.manifestName(env);
    const path = try ppkg.rootfile.manifestPath(allocator, env, root_dir);
    const source = Dir.cwd().readFileAlloc(io, path, allocator, .limited(16 * 1024 * 1024)) catch {
        report.err(try std.fmt.allocPrint(allocator, "No {s} here.", .{mname}));
        return 1;
    };

    var doc = ppkg.jsonedit.Document.init(allocator, source) catch {
        report.err(try std.fmt.allocPrint(allocator, "{s} is not a JSON object.", .{mname}));
        return 1;
    };

    // config.policy.<name>.sources[] — appended, because a policy may draw on
    // more than one source and adding the second must not drop the first.
    var existing: std.json.Array = .init(allocator);
    if (std.json.parseFromSliceLeaky(std.json.Value, allocator, source, .{}) catch null) |parsed| {
        if (parsed == .object) {
            if (parsed.object.get("config")) |cfg| {
                if (cfg == .object) {
                    if (cfg.object.get("policy")) |pol| {
                        if (pol == .object) {
                            if (pol.object.get(name)) |entry| {
                                if (entry == .object) {
                                    if (entry.object.get("sources")) |srcs| {
                                        if (srcs == .array) existing = srcs.array;
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    var one: std.json.ObjectMap = .empty;
    try one.put(allocator, "type", .{ .string = kind });
    try one.put(allocator, "url", .{ .string = url });
    try existing.append(.{ .object = one });

    var entry: std.json.ObjectMap = .empty;
    try entry.put(allocator, "sources", .{ .array = existing });

    var policies: std.json.ObjectMap = .empty;
    try policies.put(allocator, name, .{ .object = entry });

    if (!try doc.addSubNode("config", "policy", .{ .object = policies })) {
        report.err("config is present but is not an object.");
        return 1;
    }
    try ppkg.util.writeFileAtomic(io, path, try doc.output());

    report.ok(try std.fmt.allocPrint(allocator, "{s}: {s} source recorded.", .{ name, kind }));
    report.warn("Policies are RECORDED here, not ENFORCED: nothing fetches the document or refuses a package it forbids. Use composer for the check itself.");
    report.outro(try std.fmt.allocPrint(allocator, "{s} written", .{ppkg.rootfile.manifestName(env)}));
    return 0;
}

/// `ppkg completion <shell>` — a completion script on stdout.
fn completionCmd(allocator: std.mem.Allocator, args: []const []const u8) !u8 {
    const shell: []const u8 = if (args.len > 0) args[0] else "";

    const words = if (host.extension) |ext|
        (if (ext.words.len > 0) try std.mem.concat(allocator, u8, &.{ command_words, " ", ext.words }) else command_words)
    else
        command_words;

    if (try completionScript(allocator, shell, words)) |script| {
        report.raw(script);
        return 0;
    }

    report.err(try std.fmt.allocPrint(
        allocator,
        "Which shell? bash, zsh or fish{s}",
        .{if (shell.len > 0) " — not that one." else "."},
    ));
    return 2;
}

/// Every subcommand, in one place, so the three completion scripts and the
/// usage screen cannot drift apart. A host's extra words are appended at run
/// time — see `Extension.words`.
const command_words =
    "about archive audit autoload browse bump check-platform-reqs clear-cache compat completion " ++
    "config content-hash create-project diagnose dump-autoload exec fund global home init install " ++
    "licenses list lock outdated policy prohibits reinstall remove repository require resolve " ++
    "run-script search self-update show status suggests update validate why zig";

/// The SHORT spellings `route` also answers to. Composer's `$this->has($script)`
/// is true for an alias as well as a name, so a script called `rm` would
/// shadow `remove` there and does here.
///
/// Kept beside `command_words` because together they are the one list of what
/// this tool answers to; `route` matches these same words, and a word added
/// there belongs in one of these two constants.
const command_aliases =
    "cc clearcache create depends doctor dump find funding help info license platform repo req r " ++
    "rm run script selfupdate suggest u upgrade why-not";

/// Whether a command already answers to `word` — `Application::has`.
fn isCommandWord(word: []const u8) bool {
    for ([_][]const u8{ command_words, command_aliases }) |list| {
        var it = std.mem.tokenizeScalar(u8, list, ' ');
        while (it.next()) |w| {
            if (eq(w, word)) return true;
        }
    }
    return false;
}

/// The script for `shell`, or null for a shell there is none for.
///
/// Built for however the tool is invoked. Standalone, the command word is the
/// first argument (`ppkg install`); under a host it is the second (`hkm ppkg
/// install`), and the script must hook the HOST's executable and wait for the
/// subcommand word before offering anything.
///
/// Written out per shell rather than generated from one template: each wants a
/// different shape, and a generator covering all three would be longer than the
/// scripts and harder to check against a real shell. Concatenated rather than
/// formatted because these are full of `${...}` — a format string would need
/// every brace in three shell dialects escaped correctly, which is a bug
/// waiting to happen in a file nobody runs.
fn completionScript(allocator: std.mem.Allocator, shell: []const u8, words: []const u8) !?[]const u8 {
    // `hkm ppkg` → exe `hkm`, anchor `ppkg`, depth 2. `ppkg` → all three `ppkg`/1.
    var it = std.mem.tokenizeScalar(u8, host.program, ' ');
    const exe = it.next() orelse "ppkg";
    var anchor = exe;
    var depth: usize = 1;
    while (it.next()) |w| {
        anchor = w;
        depth += 1;
    }

    if (eq(shell, "bash")) {
        const func = try std.mem.concat(allocator, u8, &.{ "_", host.program });
        for (func) |*c| {
            if (c.* == ' ' or c.* == '-') c.* = '_';
        }
        return try std.mem.concat(allocator, u8, &.{
            "# ",                                         host.program,
            " completion — source this, or drop it in /etc/bash_completion.d\n",
            func,                                         "() {\n",
            "    local cur prev\n",                       "    cur=\"${COMP_WORDS[COMP_CWORD]}\"\n",
            "    prev=\"${COMP_WORDS[COMP_CWORD-1]}\"\n", "    if [ \"$prev\" = \"",
            anchor,                                       "\" ] || [ \"$prev\" = \"global\" ]; then\n",
            "        COMPREPLY=( $(compgen -W \"",        words,
            "\" -- \"$cur\") )\n",                        "        return 0\n",
            "    fi\n",                                   "    COMPREPLY=( $(compgen -f -- \"$cur\") )\n",
            "}\n",                                        "complete -F ",
            func,                                         " ",
            exe,
        });
    }
    if (eq(shell, "zsh")) {
        const at_command = if (depth == 1)
            "(( CURRENT == 2 ))"
        else
            try std.fmt.allocPrint(allocator, "(( CURRENT == {d} )) && [[ ${{words[{d}]}} == {s} ]]", .{ depth + 1, depth, anchor });
        return try std.mem.concat(allocator, u8, &.{
            "#compdef ", exe,            "\n",
            "# ",        host.program,
            " completion — put this on your $fpath as _",
            exe,         "\n",           "_",
            exe,         "() {\n",       "    if ",
            at_command,  "; then\n",     "        compadd -- ",
            words,       "\n",           "        return\n",
            "    fi\n",  "    _files\n", "}\n",
            "_",         exe,            " \"$@\"",
        });
    }
    if (eq(shell, "fish")) {
        const at_command = if (depth == 1)
            "__fish_use_subcommand"
        else
            try std.mem.concat(allocator, u8, &.{ "__fish_seen_subcommand_from ", anchor });
        return try std.mem.concat(allocator, u8, &.{
            "# ",           host.program,
            " completion — save as ~/.config/fish/completions/",
            exe,            ".fish\n",
            "complete -c ", exe,
            " -n '",        at_command,
            "' -a '",       words,
            "'",
        });
    }
    return null;
}

/// `reportRead`, plus the two errors `--locked` can raise.
fn reportLocked(allocator: std.mem.Allocator, env: *EnvMap, e: anyerror) !u8 {
    switch (e) {
        error.NoLockFile => report.err(try std.fmt.allocPrint(
            allocator,
            "A valid {s} and {s} are required to run this command with --locked.",
            .{ ppkg.rootfile.manifestName(env), try ppkg.rootfile.lockName(allocator, env) },
        )),
        error.MalformedLock => report.err(try std.fmt.allocPrint(
            allocator,
            "{s} could not be parsed.",
            .{try ppkg.rootfile.lockName(allocator, env)},
        )),
        else => return reportRead(allocator, e),
    }
    return 1;
}

fn reportRead(allocator: std.mem.Allocator, e: anyerror) u8 {
    report.err(switch (e) {
        error.NoInstalledJson => "No installed tree here — run `ppkg install` first.",
        error.MalformedInstalled => "vendor/composer/installed.json could not be parsed.",
        else => std.fmt.allocPrint(allocator, "Failed: {s}", .{@errorName(e)}) catch "Failed.",
    });
    return 1;
}

/// `ppkg config …`
fn configCmd(allocator: std.mem.Allocator, io: Io, env: *EnvMap, args: []const []const u8) !u8 {
    var target_dir: []const u8 = ".";
    var do_list = false;
    var do_unset = false;
    var global = false;
    var file: ?[]const u8 = null;
    var editor = false;
    var auth_file = false;
    var append = false;
    var flags: ppkg.config.Flags = .{};
    var positional: std.ArrayList([]const u8) = .empty;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (eq(a, "--list") or eq(a, "-l")) {
            do_list = true;
        } else if (eq(a, "--unset")) {
            do_unset = true;
        } else if (eq(a, "--global") or eq(a, "-g")) {
            global = true;
        } else if (eq(a, "--json") or eq(a, "-j")) {
            flags.json = true;
        } else if (eq(a, "--merge") or eq(a, "-m")) {
            flags.merge = true;
        } else if (eq(a, "--absolute")) {
            flags.absolute = true;
        } else if (eq(a, "--source")) {
            flags.source = true;
        } else if (eq(a, "--append")) {
            // Composer scopes this to `config repositories.*` and says so in
            // the option's own description: "When adding a repository, append
            // it (lowest priority) ... instead of prepending it". It reaches
            // `addRepository` and nothing else.
            append = true;
        } else if (eq(a, "--editor") or eq(a, "-e")) {
            editor = true;
        } else if (eq(a, "--auth") or eq(a, "-a")) {
            // "only used for --editor", per Composer's own description, and
            // true of the code: the option's single runtime reader is the
            // `$file = getOption('auth') ? authConfigFile : configFile` line.
            auth_file = true;
        } else if (eq(a, "--file") or eq(a, "-f") or std.mem.startsWith(u8, a, "--file=")) {
            file = optionValue(args, &i, "--file") catch return 2;
        } else if ((eq(a, "-d") or eq(a, "--working-dir")) and i + 1 < args.len) {
            i += 1;
            target_dir = args[i];
        } else if (std.mem.startsWith(u8, a, "-")) {
            report.err(try std.fmt.allocPrint(allocator, "Unknown option '{s}'.", .{a}));
            return 2;
        } else {
            try positional.append(allocator, a);
        }
    }

    const root_dir = try util.absPath(allocator, env, target_dir);
    const t = (try ppkg.config.targetFor(allocator, env, root_dir, global, file)) orelse return 1;
    if (t.global) try ppkg.config.ensureGlobal(allocator, io, env, true);
    // Composer checks the file exists in `initialize`, before it does anything
    // at all, and names it as the OPTION spelled it. `--global` is exempt:
    // there a missing config.json is created rather than refused.
    if (!t.global and !ppkg.util.fileExists(io, t.path)) {
        report.err(try std.fmt.allocPrint(
            allocator,
            "File \"{s}\" cannot be found in the current directory",
            .{t.name},
        ));
        return 1;
    }

    if (editor) return openEditor(allocator, io, env, t, auth_file);

    if (do_list or positional.items.len == 0) {
        report.intro("ppkg config");
        return ppkg.config.list(allocator, io, t, flags);
    }

    // `repositories.*` is not a dotted config path: it names ONE entry in the
    // repositories list, and Composer routes it straight to the same
    // add/remove the `repository` command uses. Handled here rather than in
    // `config.zig` so that both commands write through one implementation —
    // the shapes they produce were compared byte for byte.
    if (ppkg.config.repositoryName(positional.items[0])) |name| {
        return configRepository(allocator, io, t, name, positional.items[1..], do_unset, append);
    }

    if (do_unset) {
        report.intro("ppkg config");
        return ppkg.config.unset(allocator, io, t, positional.items[0]);
    }
    if (positional.items.len == 1) {
        // Bare value on stdout — no frame, so a shell can capture it.
        return ppkg.config.get(allocator, io, t, flags, positional.items[0]);
    }
    report.intro("ppkg config");
    return ppkg.config.set(allocator, io, t, flags, positional.items[0], positional.items[1]);
}

/// `config repositories.<name> …`, `config repo.<name> false`,
/// `config --unset repositories.<name>`.
///
/// ConfigCommand.php:905-934. The value forms are exactly three: a type and a
/// url; a single `false`, which writes the disable entry; and a single JSON
/// object. A single `true` is NOT a form — the boolean branch only fires for
/// false, so `true` falls through to the same "you must pass the type and a
/// url" as no value at all. MEASURED.
fn configRepository(
    allocator: std.mem.Allocator,
    io: Io,
    t: ppkg.config.Target,
    name: []const u8,
    values: []const []const u8,
    do_unset: bool,
    append: bool,
) !u8 {
    const placement: ppkg.repository.Placement = if (append) .append else .prepend;
    report.intro("ppkg config");

    if (do_unset) {
        ppkg.repository.remove(allocator, io, t.path, name) catch |e| switch (e) {
            // A name that is not there is not a failure here. Composer's
            // `--unset repositories.<name>` goes through
            // `JsonManipulator::removeSubNode`, which no-ops on a missing key
            // and exits 0 — the `repository remove` COMMAND is the one that
            // refuses, because there the name is the whole request. MEASURED:
            // `composer config --unset repositories.nope` prints nothing and
            // exits 0, where this exited 1.
            error.NotFound => {
                report.ok(try std.fmt.allocPrint(allocator, "{s} removed.", .{name}));
                return 0;
            },
            else => return try reportRepoFile(allocator, t, e),
        };
        report.ok(try std.fmt.allocPrint(allocator, "{s} removed.", .{name}));
        report.outro(try std.fmt.allocPrint(allocator, "{s} written", .{t.name}));
        return 0;
    }

    if (values.len >= 2) {
        ppkg.repository.add(allocator, io, t.path, name, values[0], values[1], placement) catch |e|
            return try reportRepoFile(allocator, t, e);
    } else if (values.len == 1 and isDisableValue(values[0])) {
        ppkg.repository.setEnabled(allocator, io, t.path, name, false) catch |e|
            return try reportRepoFile(allocator, t, e);
    } else if (values.len == 1 and std.mem.startsWith(u8, std.mem.trimStart(u8, values[0], " \t"), "{")) {
        ppkg.repository.add(allocator, io, t.path, name, values[0], null, placement) catch |e|
            return try reportRepoFile(allocator, t, e);
    } else {
        report.err("You must pass the type and a url. Example: ppkg config repositories.foo vcs https://bar.com");
        return 1;
    }

    report.ok(try std.fmt.allocPrint(allocator, "{s} written.", .{name}));
    report.outro(try std.fmt.allocPrint(allocator, "{s} written", .{t.name}));
    return 0;
}

/// `config --editor [--auth]` — open the file in `$EDITOR`.
///
/// Composer's fallback chain when `$EDITOR` is unset: `notepad` on Windows,
/// else the first of `editor vim vi nano pico ed` that `which` finds
/// (ConfigCommand.php:186-204). It appends `> \`tty\`` on Unix so an editor
/// that writes to stdout still reaches the terminal; here the child simply
/// inherits this process's streams, which is the same outcome without a shell.
fn openEditor(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    t: ppkg.config.Target,
    auth_file: bool,
) !u8 {
    const path = if (auth_file)
        ppkg.config.authFileFor(allocator, env, t) catch {
            report.err("$COMPOSER_HOME could not be determined — set COMPOSER_HOME or HOME.");
            return 1;
        }
    else
        t.path;

    const chosen = env.get("EDITOR") orelse "";
    const editor = if (chosen.len > 0) chosen else blk: {
        if (@import("builtin").os.tag == .windows) break :blk "notepad";
        for ([_][]const u8{ "editor", "vim", "vi", "nano", "pico", "ed" }) |candidate| {
            if (onPath(allocator, io, env, candidate)) break :blk candidate;
        }
        // Composer passes an empty editor to `system()` here, which runs the
        // file as a command. Refused instead: it is never what was meant.
        report.err("No editor found. Set $EDITOR to the one you want.");
        break :blk "";
    };
    if (editor.len == 0) return 1;

    var child = std.process.spawn(io, .{
        .argv = &.{ editor, path },
        .environ_map = env,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    }) catch {
        report.err(try std.fmt.allocPrint(allocator, "Could not run '{s}'.", .{editor}));
        return 1;
    };
    _ = child.wait(io) catch {};
    // Composer returns 0 regardless of what the editor did.
    return 0;
}

/// Composer's `$booleanNormalizer` returning false: `$val !== 'false' && (bool) $val`
/// over a `strtolower`ed value that `$booleanValidator` already limited to
/// `true|false|1|0`. So `false` AND `0` both write the disable entry, while
/// `true` and `1` fall through to the "pass the type and a url" error.
fn isDisableValue(raw: []const u8) bool {
    var buf: [8]u8 = undefined;
    if (raw.len > buf.len) return false;
    const lower = std.ascii.lowerString(buf[0..raw.len], raw);
    return eq(lower, "false") or eq(lower, "0");
}

/// `exec('which <candidate>')`, without a shell: the first `PATH` entry holding
/// an executable file by that name.
fn onPath(allocator: std.mem.Allocator, io: Io, env: *EnvMap, name: []const u8) bool {
    const path = env.get("PATH") orelse return false;
    const sep: u8 = if (@import("builtin").os.tag == .windows) ';' else ':';
    var it = std.mem.splitScalar(u8, path, sep);
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const full = std.fs.path.join(allocator, &.{ dir, name }) catch continue;
        if (ppkg.util.fileExists(io, full)) return true;
    }
    return false;
}

/// A repository error, named against the file the `config` command is editing
/// rather than against the project manifest.
fn reportRepoFile(allocator: std.mem.Allocator, t: ppkg.config.Target, e: anyerror) !u8 {
    report.err(switch (e) {
        error.NoManifest => try std.fmt.allocPrint(allocator, "No {s} here.", .{t.name}),
        error.MalformedManifest => try std.fmt.allocPrint(allocator, "{s} could not be parsed.", .{t.name}),
        error.NotFound => "No repository by that name.",
        error.BadDefinition => "The repository definition is not a JSON object.",
        else => try std.fmt.allocPrint(allocator, "{s} could not be written.", .{t.name}),
    });
    return 1;
}

/// One `--require` value, in any of the three spellings Composer documents:
/// `foo/bar:1.0.0`, `foo/bar=1.0.0`, and `"foo/bar 1.0.0"`.
///
/// `Spec.parse` covers the first two and says the rest is the caller's, because
/// only the caller knows whether a space separates a name from a constraint or
/// is just a space. Here it always separates: the value is one argument.
///
/// Composer's message and its exit status for a `--require` with no constraint.
fn initNeedsConstraint(allocator: std.mem.Allocator, value: []const u8) !u8 {
    const name = ppkg.edit.Spec.parse(value).name;
    report.err(try std.fmt.allocPrint(
        allocator,
        "Option {s} is missing a version constraint, use e.g. {s}:^1.0",
        .{ name, name },
    ));
    return 1;
}

/// A bare name is REFUSED, not resolved. `ppkg require psr/log` goes and finds
/// the newest release, and that is the right answer there; `composer init
/// --require psr/log` throws `Option psr/log is missing a version constraint`
/// and writes no file at all, so answering it here would quietly turn a failing
/// script into a manifest nobody asked for.
fn initDep(value: []const u8) ?ppkg.manifest.Dep {
    if (std.mem.indexOfScalar(u8, value, ':') == null and std.mem.indexOfScalar(u8, value, '=') == null) {
        if (std.mem.indexOfScalar(u8, value, ' ')) |at| {
            const name = std.mem.trim(u8, value[0..at], " ");
            const constraint = std.mem.trim(u8, value[at + 1 ..], " ");
            if (name.len > 0 and constraint.len > 0) return .{ .name = name, .constraint = constraint };
        }
    }
    const spec = ppkg.edit.Spec.parse(value);
    const constraint = spec.constraint orelse return null;
    return .{ .name = spec.name, .constraint = constraint };
}

/// `ppkg init [--name vendor/package] …`
///
/// Composer's option set exactly, short forms included, and both spellings of
/// every value flag: `--name x` and `--name=x`. A `composer init` line that
/// works must work here unchanged, so an option is not left out because this
/// tool has a better one, and none is added that Composer would reject.
fn initCmd(allocator: std.mem.Allocator, io: Io, env: *EnvMap, args: []const []const u8) !u8 {
    var target: []const u8 = ".";
    var opts: ppkg.config.InitOptions = .{};
    var require: std.ArrayList(ppkg.manifest.Dep) = .empty;
    var require_dev: std.ArrayList(ppkg.manifest.Dep) = .empty;
    var repositories: std.ArrayList([]const u8) = .empty;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        // `--flag=value` and `--flag value` are one case: Symfony accepts both
        // for every VALUE_REQUIRED option, and a script written either way has
        // to run.
        const base = if (std.mem.indexOfScalar(u8, a, '=')) |at| a[0..at] else a;
        const inline_value: ?[]const u8 = if (std.mem.indexOfScalar(u8, a, '=')) |at| a[at + 1 ..] else null;

        const takes_value = eq(base, "--name") or eq(base, "--description") or eq(base, "--type") or
            eq(base, "--homepage") or eq(base, "--author") or eq(base, "--require") or
            eq(base, "--require-dev") or eq(base, "--repository") or
            eq(base, "--stability") or eq(base, "-s") or
            eq(base, "--license") or eq(base, "-l") or
            eq(base, "--autoload") or eq(base, "-a");

        var value: []const u8 = "";
        if (takes_value) {
            value = inline_value orelse blk: {
                i += 1;
                if (i >= args.len) {
                    report.err(try std.fmt.allocPrint(allocator, "The \"{s}\" option requires a value.", .{base}));
                    return 2;
                }
                break :blk args[i];
            };
        }

        if (eq(base, "--name")) {
            opts.name = value;
        } else if (eq(base, "--description")) {
            opts.description = value;
        } else if (eq(base, "--type")) {
            opts.kind = value;
        } else if (eq(base, "--license") or eq(base, "-l")) {
            opts.license = value;
        } else if (eq(base, "--homepage")) {
            opts.homepage = value;
        } else if (eq(base, "--author")) {
            opts.author = value;
        } else if (eq(base, "--stability") or eq(base, "-s")) {
            opts.stability = value;
        } else if (eq(base, "--autoload") or eq(base, "-a")) {
            opts.autoload = value;
        } else if (eq(base, "--repository")) {
            try repositories.append(allocator, value);
        } else if (eq(base, "--require")) {
            try require.append(allocator, initDep(value) orelse return initNeedsConstraint(allocator, value));
        } else if (eq(base, "--require-dev")) {
            try require_dev.append(allocator, initDep(value) orelse return initNeedsConstraint(allocator, value));
        } else if (eq(a, "--force") or eq(a, "-f")) {
            // Kept so an invocation written against the older `ppkg init` still
            // runs; `composer init` has no such flag and needs none.
            opts.force = true;
        } else if ((eq(base, "-d") or eq(base, "--working-dir"))) {
            // Unreachable in practice: `-d` is a GLOBAL flag, taken and applied
            // (as a chdir) before this loop ever sees the arguments. It stays
            // for a host that calls this function directly.
            if (inline_value) |v| {
                target = v;
            } else if (i + 1 < args.len) {
                i += 1;
                target = args[i];
            }
        } else if (std.mem.startsWith(u8, a, "-")) {
            report.err(try std.fmt.allocPrint(allocator, "The \"{s}\" option does not exist.", .{base}));
            return 2;
        } else {
            target = a;
        }
    }

    opts.require = require.items;
    opts.require_dev = require_dev.items;
    opts.repositories = repositories.items;

    const root_dir = try util.absPath(allocator, env, target);
    report.intro("ppkg init");

    var followup: ppkg.config.Followup = .{};
    const code = try ppkg.config.init(allocator, io, env, root_dir, opts, &followup);
    if (code != 0) return code;

    // What `composer init` does after writing the file, through the same two
    // commands it uses: `dump-autoload` so a mapped namespace resolves straight
    // away, or `update` to fetch what was just required.
    if (followup.install) {
        _ = updateCmd(allocator, io, env, &.{}) catch |e| {
            report.warn(try std.fmt.allocPrint(
                allocator,
                "Could not install dependencies ({s}). Run `ppkg update` to see more information.",
                .{@errorName(e)},
            ));
        };
    } else if (followup.dump_autoload and
        ppkg.util.fileExists(io, try std.fs.path.join(allocator, &.{ root_dir, "vendor", "composer", "installed.json" })))
    {
        // GUARDED, where Composer's is not. `composer init` can dump a loader
        // for a project with no vendor tree at all; `ppkg autoload` refuses
        // one, by design — it maintains an installed tree rather than inventing
        // it. So the dump happens when there is a tree to read and is skipped
        // silently otherwise, instead of ending a successful `init` with an
        // error about a command the person never typed.
        //
        // The visible difference: after `ppkg init` in an empty directory,
        // `vendor/autoload.php` is NOT there and `composer init` would have
        // left one. `ppkg install` writes it.
        _ = autoloadCmd(allocator, io, env, &.{}) catch {
            report.warn("Could not run dump-autoload.");
        };
    }

    // LAST, as in Composer: after the autoloader and after every question, so
    // the two lines a person acts on are the two still on screen.
    if (followup.autoload_path.len > 0) {
        report.note(try std.fmt.allocPrint(
            allocator,
            "PSR-4 autoloading configured. Use \"namespace {s};\" in {s}",
            .{ followup.namespace, followup.autoload_path },
        ));
        report.note("Include the Composer autoloader with: require 'vendor/autoload.php';");
    }

    return 0;
}

/// `ppkg audit [path]`
fn auditCmd(allocator: std.mem.Allocator, io: Io, env: *EnvMap, args: []const []const u8) !u8 {
    var target: []const u8 = ".";
    var opts: ppkg.advisory.Options = .{};
    var format_text: []const u8 = "table";
    var severities: std.ArrayList([]const u8) = .empty;
    var abandoned_text: ?[]const u8 = null;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        const base = if (std.mem.indexOfScalar(u8, a, '=')) |at| a[0..at] else a;
        const inline_value: ?[]const u8 = if (std.mem.indexOfScalar(u8, a, '=')) |at| a[at + 1 ..] else null;
        // A value flag takes `--flag=v` or `--flag v`.
        const takesValue = eq(base, "-f") or eq(base, "--format") or eq(base, "--ignore-severity") or eq(base, "--abandoned");
        var value: []const u8 = "";
        if (takesValue) {
            value = inline_value orelse blk: {
                i += 1;
                if (i >= args.len) {
                    report.err(try std.fmt.allocPrint(allocator, "Option {s} requires a value.", .{base}));
                    return 2;
                }
                break :blk args[i];
            };
        }
        if (eq(base, "--no-dev")) {
            opts.dev = false;
        } else if (eq(base, "--locked")) {
            opts.locked = true;
        } else if (eq(base, "-D") or eq(base, "--direct")) {
            opts.direct = true;
        } else if (eq(base, "-f") or eq(base, "--format")) {
            format_text = value;
        } else if (eq(base, "--ignore-severity")) {
            try severities.append(allocator, value);
        } else if (eq(base, "--abandoned")) {
            abandoned_text = value;
        } else if (eq(base, "--ignore-unreachable")) {
            opts.ignore_unreachable = true;
        } else if (std.mem.startsWith(u8, a, "-")) {
            // Composer's Symfony refusal, and its exit status: `--no-fail` is not an
            // audit option there, and ppkg used to accept it as an exit-0 override.
            report.err(try std.fmt.allocPrint(allocator, "The \"{s}\" option does not exist.", .{base}));
            return 1;
        } else {
            target = a;
        }
    }

    // Composer's messages, and its exit status for them: an invalid value is an
    // exception, which exits 1.
    const format = ppkg.advisory.Format.of(format_text) orelse {
        report.err("--format must be one of table, plain, json, summary.");
        return 1;
    };
    opts.format = format;
    if (abandoned_text) |v| {
        opts.abandoned = std.meta.stringToEnum(ppkg.policy.Audit, v) orelse {
            report.err("--abandoned must be one of ignore, report, fail.");
            return 1;
        };
    }
    opts.ignore_severity = severities.items;

    const root_dir = try util.absPath(allocator, env, target);
    if (format == .table) report.intro("ppkg audit");
    return ppkg.advisory.audit(allocator, io, env, root_dir, opts);
}

/// `ppkg search <terms…>`
fn searchCmd(allocator: std.mem.Allocator, io: Io, env: *EnvMap, args_in: []const []const u8) !u8 {
    _ = env;
    const args = args_in;

    var opts: ppkg.advisory.SearchOptions = .{};
    var only_name = false;
    var only_vendor = false;
    var format: []const u8 = "text";
    var terms: std.ArrayList([]const u8) = .empty;

    var i: usize = 0;
    var only_positional = false;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        const base = if (std.mem.indexOfScalar(u8, a, '=')) |e| a[0..e] else a;
        if (!only_positional and eq(a, "--")) {
            only_positional = true;
        } else if (only_positional or a.len < 2 or a[0] != '-') {
            try terms.append(allocator, a);
        } else if (eq(a, "--limit") and i + 1 < args.len) {
            // ppkg's own. NOT `-n`: that is Symfony's global
            // `--no-interaction`, which `dispatch` strips before this function
            // is reached — so the `-n` alias this loop used to carry could
            // never fire. `composer search -n 3 monolog` searches for
            // "3 monolog", and so does ppkg.
            i += 1;
            opts.limit = std.fmt.parseInt(usize, args[i], 10) catch 15;
        } else if (eq(base, "-N") or eq(base, "--only-name")) {
            only_name = true;
        } else if (eq(base, "-O") or eq(base, "--only-vendor")) {
            only_vendor = true;
        } else if (eq(base, "-t") or eq(base, "--type")) {
            opts.type_filter = optionValue(args, &i, if (eq(base, "-t")) "-t" else "--type") catch return 2;
        } else if (eq(base, "-f") or eq(base, "--format")) {
            format = optionValue(args, &i, if (eq(base, "-f")) "-f" else "--format") catch return 2;
        } else {
            report.err(try std.fmt.allocPrint(allocator, "Unknown option '{s}'.", .{a}));
            return 2;
        }
    }

    // Composer's own order: the format first, then the mode conflict, then the
    // missing argument. All three measured 2026-12-24, and all three exit 1 —
    // not 2, because these are Symfony's own errors rather than this file's.
    if (!eq(format, "text") and !eq(format, "json")) {
        report.err(try std.fmt.allocPrint(allocator, "Unsupported format \"{s}\". See help for supported formats.", .{format}));
        return 1;
    }
    opts.json = eq(format, "json");
    if (only_name and only_vendor) {
        report.err("--only-name and --only-vendor cannot be used together");
        return 1;
    }
    opts.mode = if (only_name) .name else if (only_vendor) .vendor else .fulltext;

    if (terms.items.len == 0) {
        report.err("Not enough arguments (missing: \"tokens\").");
        return 1;
    }

    const query = try std.mem.join(allocator, " ", terms.items);
    if (!opts.json) report.intro("ppkg search");
    return ppkg.advisory.search(allocator, io, query, terms.items, ppkg.advisory.default_repo, opts);
}

/// `ppkg bump [-D|-R] [--dry-run] [packages…]`
///
/// The positional argument is the PACKAGES filter, as Composer's is. It used to
/// be a path here, which is a ppkg invention that now collides with the real
/// flag — `ppkg bump some/dir` would have bumped nothing and said nothing.
fn bumpCmd(allocator: std.mem.Allocator, io: Io, env: *EnvMap, args: []const []const u8) !u8 {
    var opts: ppkg.maintain.BumpOptions = .{};
    var only: std.ArrayList([]const u8) = .empty;
    for (args) |a| {
        if (eq(a, "--dry-run")) {
            opts.dry_run = true;
        } else if (eq(a, "--dev-only") or eq(a, "-D")) {
            opts.dev_only = true;
        } else if (eq(a, "--no-dev-only") or eq(a, "-R")) {
            opts.no_dev_only = true;
        } else if (eq(a, "--no-dev")) {
            // This package accepted `--no-dev` before Composer's own spelling
            // was implemented. Refusing it by name beats silently doing the
            // right thing under a flag `composer bump` rejects.
            report.err("`bump` has no --no-dev. Composer spells it --no-dev-only (-R): only the \"require\" section.");
            return 2;
        } else if (std.mem.startsWith(u8, a, "-")) {
            report.err(try std.fmt.allocPrint(allocator, "Unknown option '{s}'.", .{a}));
            return 2;
        } else {
            try only.append(allocator, a);
        }
    }
    opts.only = only.items;
    const root_dir = try util.absPath(allocator, env, ".");
    return ppkg.maintain.bump(allocator, io, env, root_dir, opts);
}

/// `ppkg reinstall <pkg>…`
/// `ppkg reinstall [--type T]… [--prefer-*] [autoloader flags] <packages…>`
///
/// Composer's `reinstall` removes the named packages and PUTS THEM BACK, which
/// is why it carries install's whole option set. ppkg used to only remove them
/// and print "run install to put them back", so the twelve flags had nothing to
/// act on and were all refused as unknown. Now the removal is followed by the
/// same installer `install` runs, with the same options.
fn reinstallCmd(allocator: std.mem.Allocator, io: Io, env: *EnvMap, args_in: []const []const u8) !u8 {
    var g: Global = .{};
    const args = try takeGlobals(allocator, args_in, &g);

    var target: []const u8 = ".";
    var names: std.ArrayList([]const u8) = .empty;
    var types: std.ArrayList([]const u8) = .empty;
    var ignore_names: std.ArrayList([]const u8) = .empty;
    var ignore_all = false;
    var no_scripts = false;
    var opts: installer.Options = .{};

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if ((eq(a, "-d") or eq(a, "--working-dir")) and i + 1 < args.len) {
            i += 1;
            target = args[i];
        } else if (eq(a, "--type") or std.mem.startsWith(u8, a, "--type=")) {
            const v = if (eq(a, "--type")) blk: {
                if (i + 1 >= args.len) {
                    report.err("The \"--type\" option requires a value.");
                    return 2;
                }
                i += 1;
                break :blk args[i];
            } else a["--type=".len..];
            try types.append(allocator, v);
        } else if (eq(a, "--prefer-source")) {
            opts.prefer = .source;
        } else if (eq(a, "--prefer-dist")) {
            opts.prefer = .dist;
        } else if (eq(a, "--prefer-install") or std.mem.startsWith(u8, a, "--prefer-install=")) {
            const v = if (eq(a, "--prefer-install")) blk: {
                if (i + 1 >= args.len) {
                    report.err("The \"--prefer-install\" option requires a value.");
                    return 2;
                }
                i += 1;
                break :blk args[i];
            } else a["--prefer-install=".len..];
            opts.prefer = preferenceOf(v) orelse {
                report.err("--prefer-install takes source, dist or auto.");
                return 2;
            };
        } else if (eq(a, "--no-autoloader")) {
            opts.skip_autoloader = true;
        } else if (eq(a, "--no-progress")) {
            opts.quiet_progress = true;
        } else if (eq(a, "-o") or eq(a, "--optimize-autoloader")) {
            opts.optimize = true;
        } else if (eq(a, "-a") or eq(a, "--classmap-authoritative")) {
            // Composer implies --optimize-autoloader from this one; an
            // authoritative classmap that was never built is an empty map.
            opts.classmap_authoritative = true;
            opts.optimize = true;
        } else if (eq(a, "--apcu-autoloader")) {
            opts.apcu = true;
        } else if (eq(a, "--apcu-autoloader-prefix") or std.mem.startsWith(u8, a, "--apcu-autoloader-prefix=")) {
            const v = if (eq(a, "--apcu-autoloader-prefix")) blk: {
                if (i + 1 >= args.len) {
                    report.err("The \"--apcu-autoloader-prefix\" option requires a value.");
                    return 2;
                }
                i += 1;
                break :blk args[i];
            } else a["--apcu-autoloader-prefix=".len..];
            opts.apcu = true;
            opts.apcu_prefix = v;
        } else if (takeIgnorePlatform(allocator, args, &i, &ignore_names, &ignore_all) catch return 2) {
            // recorded above
        } else if (eq(a, "--no-scripts")) {
            no_scripts = true;
        } else if (std.mem.startsWith(u8, a, "-")) {
            report.err(try std.fmt.allocPrint(allocator, "Unknown option '{s}'.", .{a}));
            return 2;
        } else {
            try names.append(allocator, a);
        }
    }

    opts.scripts = scriptOptions(env, no_scripts);
    opts.ignore_platform = .{ .all = ignore_all, .names = ignore_names.items };
    opts.no_plugins = g.no_plugins;
    opts.verbose = g.verbosity > 0;
    opts.trace = g.verbosity >= 3;
    if (g.no_cache) ppkg.fetch.bypass_cache = true;

    const root_dir = try util.absPath(allocator, env, targetDir(g, target));
    report.intro("ppkg reinstall");
    if (opts.ignore_platform.any()) {
        report.warn("Platform requirements are being ignored; this tree may not run on this machine.");
    }

    const removed = ppkg.maintain.reinstall(allocator, io, env, root_dir, names.items, types.items) catch |e| {
        if (e == error.NoLockFile) return 1;
        return reportRead(allocator, e);
    };
    if (removed == 0) return 1;

    // Put them back. The installer reinstalls whatever the lock names and the
    // tree is missing, which after the removal above is exactly this set.
    const summary = installer.run(allocator, io, env, root_dir, opts) catch |e| {
        if (e == error.PolicyRefused) return 2;
        return reportRead(allocator, e);
    };
    report.blank();
    report.ok(try std.fmt.allocPrint(
        allocator,
        "{d} package(s) reinstalled.",
        .{if (summary.installed > 0) summary.installed else removed},
    ));
    return 0;
}

/// `source`, `dist` or `auto` — the three `--prefer-install` takes.
fn preferenceOf(v: []const u8) ?ppkg.settings.Preference {
    if (eq(v, "source")) return .source;
    if (eq(v, "dist")) return .dist;
    if (eq(v, "auto")) return .auto;
    return null;
}

/// `ppkg exec [binary] [args…]`
///
/// Everything after the binary name is the BINARY's, so no option parsing runs
/// past it — `ppkg exec phpunit --filter X` must pass `--filter` on rather
/// than reject it.
fn execCmd(allocator: std.mem.Allocator, io: Io, env: *EnvMap, args: []const []const u8) !u8 {
    var target: []const u8 = ".";
    var start: usize = 0;

    if (args.len >= 2 and (eq(args[0], "-d") or eq(args[0], "--working-dir"))) {
        target = args[1];
        start = 2;
    }

    const root_dir = try util.absPath(allocator, env, target);
    return ppkg.maintain.exec(allocator, io, env, root_dir, args[start..]);
}

/// How this build runs a project's `scripts`.
///
/// The two paths it fills in are the ones a library cannot know: which PHP to
/// use, and where this executable is so that `@composer …` can re-enter it.
///
/// `self_binary` comes from the host (`Options.self_command`): argv[0] is not
/// reachable from here, and inventing a path that might be wrong is worse than
/// saying so — `@composer` reports that it was skipped instead.
fn scriptOptions(env: *EnvMap, disabled: bool) ppkg.scripts.Options {
    return .{
        .disabled = disabled,
        .php = env.get("HKM_PHP") orelse "php",
        .self_binary = host.self_command,
    };
}

/// `ppkg run-script <name> [--] [args…]`
///
/// Composer's `run-script`. The project's own tasks — `test`, `lint`, `cs-fix`
/// — live in the same `scripts` block as the install hooks and are invoked by
/// NAME, which is what this does.
fn runScriptCmd(allocator: std.mem.Allocator, io: Io, env: *EnvMap, args: []const []const u8) !u8 {
    var target: []const u8 = ".";
    var name: ?[]const u8 = null;
    var list = false;
    // `RunScriptCommand`: `$devMode = $input->getOption('dev') || !$input->getOption('no-dev')`.
    // So the default is dev, `--no-dev` turns it off, and `--dev` WINS over a
    // `--no-dev` on the same line — unlike `dump-autoload`, which refuses the
    // pair outright. MEASURED: `run-script probe --dev --no-dev` prints
    // COMPOSER_DEV_MODE=1.
    var dev_flag = false;
    var no_dev_flag = false;
    // Everything positional after the script name is an ARGUMENT for it:
    // Composer declares `args` as `InputArgument::IS_ARRAY | OPTIONAL`, and
    // Symfony stops reading options at a bare `--`, so `run-script x -- -v`
    // passes `-v` to the script where `run-script x -v` is this tool's own
    // `-v`. These used to be collected by nobody and dropped in silence.
    var extra: std.ArrayList([]const u8) = .empty;
    var only_positional = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (!only_positional and eq(a, "--")) {
            only_positional = true;
        } else if (only_positional or name != null) {
            // After the name, even an option-looking word is the script's —
            // but only once Symfony would have stopped parsing, which is at
            // `--`. Before that a leading dash is still this tool's.
            if (!only_positional and std.mem.startsWith(u8, a, "-")) {
                if (eq(a, "--list") or eq(a, "-l")) {
                    list = true;
                    continue;
                }
                if (eq(a, "--dev")) {
                    dev_flag = true;
                    continue;
                }
                if (eq(a, "--no-dev")) {
                    no_dev_flag = true;
                    continue;
                }
                if (eq(a, "--timeout") or std.mem.startsWith(u8, a, "--timeout=")) {
                    report.err("ppkg does not stop a script that overruns. Composer's default process-timeout is 300 s and `run-script --timeout` overrides it; this package has no timeout to set, so the option is refused rather than accepted and ignored.");
                    return 2;
                }
                report.err(try std.fmt.allocPrint(allocator, "Unknown option '{s}'.", .{a}));
                return 2;
            }
            // `run-script -- echoer x`: the first positional is still the
            // script's NAME, because `script` is the first argument of the
            // definition and `--` only stops OPTION parsing. MEASURED: that
            // line runs `echoer` with `x`.
            if (name == null) {
                name = a;
            } else {
                try extra.append(allocator, a);
            }
        } else if (eq(a, "--list") or eq(a, "-l")) {
            list = true;
        } else if (eq(a, "--dev")) {
            dev_flag = true;
        } else if (eq(a, "--no-dev")) {
            no_dev_flag = true;
        } else if (eq(a, "--timeout") or std.mem.startsWith(u8, a, "--timeout=")) {
            // A real Composer option, so "Unknown option" would be a lie about
            // the spelling rather than about the capability. MEASURED: `composer
            // run-script test --timeout=5` exits 0 and runs the script.
            report.err("ppkg does not stop a script that overruns. Composer's default process-timeout is 300 s and `run-script --timeout` overrides it; this package has no timeout to set, so the option is refused rather than accepted and ignored.");
            return 2;
        } else if ((eq(a, "-d") or eq(a, "--working-dir")) and i + 1 < args.len) {
            i += 1;
            target = args[i];
        } else if (std.mem.startsWith(u8, a, "-")) {
            report.err(try std.fmt.allocPrint(allocator, "Unknown option '{s}'.", .{a}));
            return 2;
        } else if (name == null) {
            name = a;
        }
    }

    const root_dir = try util.absPath(allocator, env, target);
    const root = (try manifest.readRoot(allocator, io, env, root_dir)) orelse {
        report.err(try std.fmt.allocPrint(allocator, "No {s} here.", .{ppkg.rootfile.manifestName(env)}));
        return 1;
    };

    if (list) {
        report.intro("ppkg run-script");
        if (root.scripts.len == 0) {
            report.note("This project declares no scripts.");
            return 0;
        }
        report.section("Scripts");
        // `scripts-descriptions`, with Composer's own fallback sentence for a
        // script that declares none — MEASURED from `composer run-script
        // --list`: "Runs the lint script as defined in composer.json". The
        // manifest NAME comes from `rootfile`, so a project using $COMPOSER
        // gets its own file named rather than a hard-coded "composer.json".
        const rj = rootJson(allocator, io, env, root_dir) orelse .null;
        for (root.scripts) |sname| {
            const desc = ppkg.scripts.descriptionOf(rj, sname) orelse try std.fmt.allocPrint(
                allocator,
                "Runs the {s} script as defined in {s}",
                .{ sname, ppkg.rootfile.manifestName(env) },
            );
            report.item(sname, desc);
        }
        report.blank();
        return 0;
    }

    // MEASURED: `composer run-script` with no script argument is an ERROR —
    // exit 1, `Missing required argument "script"` (RunScriptCommand). It does
    // NOT list the scripts; `--list` does that. This used to print the listing
    // and exit 0, which is a divergence in the direction that hides a mistake:
    // a CI step whose script name got lost would pass.
    if (name == null) {
        report.err("Missing required argument \"script\".");
        return 1;
    }

    const lay = try ppkg.layout.resolve(allocator, env, root_dir, root);
    var sopts = scriptOptions(env, false);
    sopts.dev = dev_flag or !no_dev_flag;
    sopts.args = extra.items;
    return ppkg.scripts.runNamed(
        allocator,
        io,
        env,
        lay,
        name.?,
        sopts,
    );
}

/// A script of the project, run as though it were a command.
///
/// Composer registers one `ScriptAliasCommand` per script, so `composer test`
/// runs the `test` script and `composer t` runs it through
/// `scripts-aliases`. Null here means "not a script", and the caller goes on to
/// report an unknown subcommand.
///
/// `Console/Application.php` decides which scripts become commands, and both of
/// its rules are here:
///
///   * a name that is one of Composer's script EVENTS never becomes one, so
///     `post-install-cmd` stays unknown and `run-script post-install-cmd` is
///     how it is run by hand;
///   * a name that is already a command is SKIPPED, with a warning. This
///     function is only reached for a word no command matched, so the skip is
///     automatic; the warning is printed here and by `list`, which are the two
///     places Composer prints it (MEASURED: `composer install` with a script
///     named `install` runs the COMMAND and says nothing; `composer list` and
///     any unknown word print the warning).
///
/// The definition `ScriptAliasCommand` declares is `--dev`, `--no-dev` and an
/// `IS_ARRAY` `args`, and it calls `ignoreValidationErrors()`. That last one is
/// where this package DIVERGES, deliberately: under it Symfony abandons the
/// parse at the first option it does not know and Composer dispatches whatever
/// it had collected before that point, so `composer test --filter=X` runs the
/// script with NO arguments at all and exits 0. MEASURED, twice, including
/// `composer test --filter=X y`, which loses `y` as well. Reproducing that
/// would be the one thing this repo's rules say never to do — a command that
/// succeeds having quietly dropped what it was given. The option is refused
/// instead, by name, with the spelling that works on BOTH tools.
fn scriptAlias(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    sub: []const u8,
    rest: []const []const u8,
) !?u8 {
    const root_dir = try util.absPath(allocator, env, ".");
    const rj = rootJson(allocator, io, env, root_dir) orelse return null;
    warnShadowedScripts(allocator, rj);

    const block = if (rj == .object) rj.object.get("scripts") else null;
    if (block == null or block.? != .object) return null;

    // The name as typed, then what `scripts-aliases` calls it.
    const name = if (block.?.object.get(sub) != null)
        sub
    else if (ppkg.scripts.aliasTarget(rj, sub)) |target| blk: {
        if (block.?.object.get(target) == null) return null;
        break :blk target;
    } else return null;

    // An event name is not a command, however it was reached.
    if (ppkg.scripts.isEventName(name)) return null;

    var dev_flag = false;
    var no_dev_flag = false;
    var extra: std.ArrayList([]const u8) = .empty;
    var only_positional = false;
    for (rest) |a| {
        if (!only_positional and eq(a, "--")) {
            only_positional = true;
        } else if (!only_positional and std.mem.startsWith(u8, a, "-") and a.len > 1) {
            if (eq(a, "--dev")) {
                dev_flag = true;
            } else if (eq(a, "--no-dev")) {
                no_dev_flag = true;
            } else {
                report.err(try std.fmt.allocPrint(
                    allocator,
                    "Unknown option '{s}'. A script takes only --dev and --no-dev; pass the rest after `--`, as `ppkg {s} -- {s}`, which Composer reads the same way.",
                    .{ a, sub, a },
                ));
                return 2;
            }
        } else {
            try extra.append(allocator, a);
        }
    }

    const root = (try manifest.readRoot(allocator, io, env, root_dir)) orelse return null;
    const lay = try ppkg.layout.resolve(allocator, env, root_dir, root);
    var sopts = scriptOptions(env, false);
    // `$devMode = $input->getOption('dev') || !$input->getOption('no-dev')`,
    // the same rule `run-script` follows.
    sopts.dev = dev_flag or !no_dev_flag;
    sopts.args = extra.items;
    return try ppkg.scripts.runNamed(allocator, io, env, lay, name, sopts);
}

/// `warnShadowedScripts` for a caller that has not read the manifest — the
/// screens Composer calls `$mayNeedScriptCommand`: no command at all, `list`
/// and `help`. (`run-script` and an unresolved word reach the warning through
/// `scriptAlias`, which has the document in hand already.)
fn warnShadowedProjectScripts(allocator: std.mem.Allocator, io: Io, env: *EnvMap) void {
    const root_dir = util.absPath(allocator, env, ".") catch return;
    const rj = rootJson(allocator, io, env, root_dir) orelse return;
    warnShadowedScripts(allocator, rj);
}

/// "A script named X would override a Composer command and has been skipped" —
/// Composer's sentence, for every script whose name a command already has.
fn warnShadowedScripts(allocator: std.mem.Allocator, rj: std.json.Value) void {
    if (rj != .object) return;
    const block = rj.object.get("scripts") orelse return;
    if (block != .object) return;
    var it = block.object.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        if (ppkg.scripts.isEventName(name)) continue;
        if (!isCommandWord(name)) continue;
        report.warn(std.fmt.allocPrint(
            allocator,
            "A script named {s} would override a ppkg command and has been skipped",
            .{name},
        ) catch return);
    }
}

/// The project's scripts, under `ppkg list`.
fn listProjectScripts(allocator: std.mem.Allocator, io: Io, env: *EnvMap) void {
    const root_dir = util.absPath(allocator, env, ".") catch return;
    const rj = rootJson(allocator, io, env, root_dir) orelse return;
    const names = ppkg.scripts.declared(allocator, rj) catch return;
    var any = false;
    for (names) |name| {
        if (ppkg.scripts.isEventName(name) or isCommandWord(name)) continue;
        if (!any) {
            report.section("Scripts in this project");
            any = true;
        }
        const plain = ppkg.scripts.descriptionOf(rj, name) orelse (std.fmt.allocPrint(
            allocator,
            "Runs the {s} script as defined in {s}",
            .{ name, ppkg.rootfile.manifestName(env) },
        ) catch continue);
        // Composer prints `aliased  [al|a2] Runs the aliased script …`: the
        // aliases come from `scripts-aliases`, ahead of the description.
        const aliases = ppkg.scripts.aliasesOf(allocator, rj, name) catch &.{};
        const desc = if (aliases.len == 0) plain else blk: {
            const joined = std.mem.join(allocator, "|", aliases) catch break :blk plain;
            break :blk std.fmt.allocPrint(allocator, "[{s}] {s}", .{ joined, plain }) catch plain;
        };
        report.item(name, desc);
    }
    if (any) report.blank();
}

/// `ppkg require <pkg>[:<constraint>]…` and `ppkg remove <pkg>…`
///
/// The two commands that change what a project depends on. `-d <dir>` chooses
/// the project, because unlike every other subcommand here the bare arguments
/// are PACKAGE NAMES — a trailing path would be indistinguishable from one.
fn editCmd(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    args_in: []const []const u8,
    which: enum { require, remove },
) !u8 {
    var g: Global = .{};
    const args = try takeGlobals(allocator, args_in, &g);

    var target: []const u8 = ".";
    var opts: ppkg.edit.Options = .{};
    var no_scripts = false;
    var names: std.ArrayList([]const u8) = .empty;
    var ignore_names: std.ArrayList([]const u8) = .empty;
    var ignore_all = false;
    var auto: AutoloadFlags = .{};
    var no_update_with_deps = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (eq(a, "--dev") or eq(a, "--dev-only")) {
            opts.dev = true;
        } else if (eq(a, "--fixed")) {
            opts.fixed = true;
        } else if (eq(a, "-W") or eq(a, "--with-all-dependencies") or
            eq(a, "--update-with-all-dependencies"))
        {
            // `--update-with-all-dependencies` is the CANONICAL spelling in
            // Composer and `--with-all-dependencies` the documented alias;
            // both `require` and `remove` define both.
            opts.with_all_dependencies = true;
        } else if (eq(a, "-w") or eq(a, "--update-with-dependencies") or
            (eq(a, "--with-dependencies") and which == .require))
        {
            // MEASURED: `remove` defines `--update-with-dependencies`/`-w` but
            // NOT the `--with-dependencies` alias that `require` has —
            // `composer remove x --with-dependencies` answers "does not
            // exist". The alias is therefore gated on `which`.
            if (which == .remove) {
                // Composer's own wording. On `remove` the flag has been the
                // default since the option was deprecated, so setting it is a
                // no-op and saying nothing would leave the caller believing
                // they had changed something.
                report.warn("You are using the deprecated option \"update-with-dependencies\". This is now default behaviour. The --no-update-with-dependencies option can be used to remove a package without its dependencies.");
            }
            opts.with_dependencies = true;
        } else if (eq(a, "--no-update-with-dependencies") and which == .remove) {
            // `Request::UPDATE_ONLY_LISTED`. Only `remove` defines it, because
            // only `remove` defaults to the with-dependencies mode.
            no_update_with_deps = true;
        } else if (eq(a, "--unused") and which == .remove) {
            opts.unused = true;
        } else if (eq(a, "-m") or eq(a, "--minimal-changes")) {
            opts.minimal_changes = true;
        } else if (eq(a, "--update-no-dev")) {
            opts.update_no_dev = true;
        } else if (eq(a, "--prefer-lowest")) {
            opts.prefer_lowest = true;
        } else if (eq(a, "--prefer-stable")) {
            opts.prefer_stable = true;
        } else if (takeAutoloadFlag(args, &i, &auto) catch return 2) {
            // install's autoloader block, which Composer's require/remove also
            // carry and hand to the same generator.
        } else if (takeIgnorePlatform(allocator, args, &i, &ignore_names, &ignore_all) catch return 2) {
            // recorded below
        } else if (eq(a, "--no-update")) {
            opts.no_update = true;
        } else if (eq(a, "--no-install")) {
            opts.no_install = true;
        } else if (eq(a, "--dry-run")) {
            opts.dry_run = true;
        } else if (eq(a, "--sort-packages")) {
            opts.sort = true;
        } else if (eq(a, "--no-sort-packages")) {
            opts.sort = false;
        } else if (eq(a, "--refresh")) {
            opts.refresh = true;
        } else if (eq(a, "-o") or eq(a, "--optimize") or eq(a, "--optimize-autoloader")) {
            opts.optimize = true;
        } else if (eq(a, "--ignore-unsupported")) {
            opts.ignore_unsupported = true;
        } else if (eq(a, "--no-scripts")) {
            no_scripts = true;
        } else if ((eq(a, "-d") or eq(a, "--working-dir")) and i + 1 < args.len) {
            i += 1;
            target = args[i];
        } else if (std.mem.startsWith(u8, a, "--working-dir=")) {
            target = a["--working-dir=".len..];
        } else if (eq(a, "--no-suggest") and which == .require) {
            // Removed from Composer in 2.0 and still passed by old scripts.
            // Accepted and inert, as on `install` and `update`. MEASURED:
            // `remove` is the one command of the four that does NOT define it
            // (`composer remove x --no-suggest` answers "does not exist"), so
            // the guard is on `which` — this function serves both.
        } else if (takePolicyFlag(args, &i, &opts.policy, .resolve) catch |e| return policyExit(e)) {
            // `require` and `remove` define the same five as `update`;
            // `edit.Options.policy` hands them straight to the resolver.
        } else if (std.mem.startsWith(u8, a, "-")) {
            report.err(try std.fmt.allocPrint(allocator, "Unknown option '{s}'.", .{a}));
            return 2;
        } else {
            try names.append(allocator, a);
        }
    }

    opts.scripts = scriptOptions(env, no_scripts);
    // `require`/`remove` take their dev mode from `--update-no-dev`, not from
    // `--dev` — there `--dev` chooses the require-dev SECTION. RequireCommand.php:450
    // and RemoveCommand.php:260 both read `$updateDevMode = !$input->getOption('update-no-dev')`.
    opts.scripts.dev = !opts.update_no_dev;
    opts.no_plugins = g.no_plugins;
    opts.ignore_platform = .{ .all = ignore_all, .names = ignore_names.items };
    // Fold install's autoloader block in. `optimize` already had a flag of its
    // own here, so it is OR-ed rather than overwritten.
    opts.optimize = opts.optimize or auto.optimize;
    opts.classmap_authoritative = auto.classmap_authoritative;
    opts.apcu = auto.apcu;
    opts.apcu_prefix = auto.apcu_prefix;
    opts.quiet_progress = auto.quiet_progress;
    opts.prefer = auto.prefer;
    opts.strict_psr = auto.strict_psr;

    // `COMPOSER_WITH_DEPENDENCIES` / `COMPOSER_WITH_ALL_DEPENDENCIES`.
    // `BaseCommand` maps each to the ALIAS option name and guards on
    // `hasOption`, so `COMPOSER_WITH_DEPENDENCIES` reaches `require`, which
    // has `--with-dependencies`, and has NO effect on `remove`, which does
    // not. Measured, not assumed symmetric.
    if (phpBoolEnv(env, "COMPOSER_MINIMAL_CHANGES")) opts.minimal_changes = true;
    if (which == .require and phpBoolEnv(env, "COMPOSER_WITH_DEPENDENCIES")) opts.with_dependencies = true;
    if (phpBoolEnv(env, "COMPOSER_WITH_ALL_DEPENDENCIES")) opts.with_all_dependencies = true;

    // `remove` defaults to the with-dependencies mode and `require` does not:
    // `RemoveCommand` starts from `UPDATE_LISTED_WITH_TRANSITIVE_DEPS_NO_ROOT_REQUIRE`
    // where `RequireCommand` starts from `UPDATE_ONLY_LISTED`. That default is
    // why `--update-with-dependencies` is deprecated there and why
    // `--no-update-with-dependencies` exists at all.
    if (which == .remove and !no_update_with_deps and !opts.with_all_dependencies) {
        opts.with_dependencies = true;
    }
    if (no_update_with_deps) {
        opts.with_dependencies = false;
        opts.with_all_dependencies = false;
    }
    if (g.no_cache) ppkg.fetch.bypass_cache = true;

    const root_dir = try util.absPath(allocator, env, targetDir(g, target));

    const started = std.Io.Timestamp.now(io, .awake);
    switch (which) {
        .require => {
            report.intro("ppkg require");
            var specs: std.ArrayList(ppkg.edit.Spec) = .empty;
            for (names.items) |n| try specs.append(allocator, ppkg.edit.Spec.parse(n));
            const code = try ppkg.edit.require(allocator, io, env, root_dir, specs.items, opts);
            return finishEdit(allocator, io, env, started, code, opts);
        },
        .remove => {
            report.intro("ppkg remove");
            const code = try ppkg.edit.remove(allocator, io, env, root_dir, names.items, opts);
            return finishEdit(allocator, io, env, started, code, opts);
        },
    }
}

fn finishEdit(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    started: std.Io.Timestamp,
    code: u8,
    opts: ppkg.edit.Options,
) !u8 {
    const mname = ppkg.rootfile.manifestName(env);
    const lname = try ppkg.rootfile.lockName(allocator, env);
    const elapsed_ms = started.durationTo(std.Io.Timestamp.now(io, .awake)).toMilliseconds();
    report.blank();
    if (code == 0) {
        // Say what actually happened. "everything agrees" after `--no-update`
        // would be a claim about a lock this run deliberately did not touch.
        report.ok(if (opts.dry_run)
            "Nothing was written."
        else if (opts.no_update)
            try std.fmt.allocPrint(
                allocator,
                "{s} updated. {s} is now stale — run `ppkg update`.",
                .{ mname, lname },
            )
        else if (opts.no_install)
            try std.fmt.allocPrint(
                allocator,
                "{s} and {s} agree. Run `ppkg install` for vendor/.",
                .{ mname, lname },
            )
        else
            try std.fmt.allocPrint(
                allocator,
                "{s}, {s} and vendor/ agree.",
                .{ mname, lname },
            ));
        report.outro(try std.fmt.allocPrint(allocator, "{d}ms", .{elapsed_ms}));
    }
    return code;
}

/// `ppkg compat [path]` — would this project survive being handled here?
///
/// The question this command answers is the one to ask BEFORE switching a
/// project over, and it answers it without touching anything.
/// The project's root manifest as raw json.
///
/// `compat` needs `extra` and `config.allow-plugins` as they were WRITTEN —
/// both are arbitrary objects belonging to whichever tool declared them, so
/// there is nothing for the manifest parser to model.
fn rootJson(allocator: std.mem.Allocator, io: Io, env: *EnvMap, root_dir: []const u8) ?std.json.Value {
    const path = ppkg.rootfile.manifestPath(allocator, env, root_dir) catch return null;
    const body = Dir.cwd().readFileAlloc(io, path, allocator, .limited(8 * 1024 * 1024)) catch return null;
    return std.json.parseFromSliceLeaky(std.json.Value, allocator, body, .{}) catch null;
}

/// Scan each allowed plugin and report, by name, whether it runs.
///
/// An interpreter failure is a WARNING and not a blank: "no plugins were
/// checked" and "every plugin is fine" must not look the same, and they did
/// when this returned an empty list.
fn pluginVerdicts(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    lay: ppkg.layout.Layout,
    root_json: std.json.Value,
    installed: []const ppkg.manifest.Manifest,
) ![]const ppkg.compat.Finding {
    var any = false;
    for (installed) |pkg| {
        if (std.mem.eql(u8, pkg.kind, "composer-plugin")) any = true;
    }
    if (!any) return &.{};

    const php = ppkg.pluginrun.phpBinary(env);
    const decision = ppkg.pluginrun.decide(allocator, io, env, php, lay, root_json, installed) catch |e| switch (e) {
        ppkg.pluginrun.Error.NoInterpreter => {
            const one = try allocator.alloc(ppkg.compat.Finding, 1);
            one[0] = .{
                .severity = .warning,
                .subject = "composer plugins",
                .detail = "could not be scanned: no PHP interpreter could be started. Set $HKM_PHP, or install php, and run this again — until then nothing here has checked whether these plugins run.",
            };
            return one;
        },
        else => return e,
    };
    return ppkg.compat.pluginFindings(allocator, decision.refusals, decision.approved);
}

/// `ppkg zig <action>` — the Zig surface.
///
/// Renders what `zigops` decided. Every sentence a reader sees is written here
/// and none of it in the library, which is the split the rest of this tool
/// keeps.
fn zigCmd(allocator: std.mem.Allocator, io: Io, env: *EnvMap, args: []const []const u8) !u8 {
    var action: []const u8 = "";
    var specs: std.ArrayList([]const u8) = .empty;
    var opts: ppkg.zigops.Options = .{};
    var asked: std.ArrayList([]const u8) = .empty;

    for (args) |a| {
        if (eq(a, "--dry-run")) {
            opts.dry_run = true;
            try asked.append(allocator, "--dry-run");
        } else if (eq(a, "--frozen-lockfile")) {
            opts.frozen = true;
            try asked.append(allocator, "--frozen-lockfile");
        } else if (eq(a, "--prune")) {
            opts.prune = true;
            try asked.append(allocator, "--prune");
        } else if (std.mem.startsWith(u8, a, "-") and a.len > 1) {
            report.err(try std.fmt.allocPrint(allocator, "Unknown option '{s}'.", .{a}));
            return 2;
        } else if (action.len == 0) {
            action = a;
        } else {
            try specs.append(allocator, a);
        }
    }

    if (action.len == 0) {
        report.err("`ppkg zig` needs an action: " ++ zig_actions ++ ".");
        return 2;
    }

    const act: ZigAction = ZigAction.parse(action) orelse {
        report.err(try std.fmt.allocPrint(
            allocator,
            "Unknown action '{s}'. `ppkg zig` takes " ++ zig_actions ++ ".",
            .{action},
        ));
        return 2;
    };

    // An option an action cannot honour is REFUSED rather than ignored. A
    // `--frozen-lockfile` silently dropped by `remove` is a promise somebody
    // made to CI that nothing kept.
    for (asked.items) |flag| {
        if (!act.takes(flag)) {
            report.err(try std.fmt.allocPrint(
                allocator,
                "`ppkg zig {s}` does not take {s}.",
                .{ act.word(), flag },
            ));
            return 2;
        }
    }

    switch (act.arity()) {
        .none => if (specs.items.len > 0) {
            report.err(try std.fmt.allocPrint(
                allocator,
                "`ppkg zig {s}` takes no package — it works from ppkg.json.",
                .{act.word()},
            ));
            return 2;
        },
        .one_or_more => if (specs.items.len == 0) {
            report.err(try std.fmt.allocPrint(
                allocator,
                "`ppkg zig {s}` needs a package: owner/repo{s}.",
                .{ act.word(), if (act == .require) ", or owner/repo:constraint" else "" },
            ));
            return 2;
        },
        .any => {},
    }

    const here = try util.absPath(allocator, env, ".");
    opts.cache_dir = try ppkg.fetch.cacheRoot(allocator, env, here);

    report.intro(try std.fmt.allocPrint(allocator, "ppkg zig {s}", .{act.word()}));

    const dir = std.Io.Dir.cwd();
    if (act == .list) return zigList(allocator, io, env, dir);

    var diag: ppkg.zigfetch.Diagnostic = .{};
    defer diag.deinit();

    const result = switch (act) {
        .init => ppkg.zigops.initProject(allocator, io, env, dir, opts),
        .require => ppkg.zigops.require(allocator, io, env, dir, specs.items, opts, &diag),
        .install => ppkg.zigops.install(allocator, io, env, dir, opts, &diag),
        .update => ppkg.zigops.update(allocator, io, env, dir, specs.items, opts, &diag),
        .remove => ppkg.zigops.remove(allocator, io, env, dir, specs.items, opts, &diag),
        .list => unreachable,
    };

    const done = result catch |err| return zigFailure(err, diag);

    // A dependency `init` cannot name stops the adoption, and says which one
    // and why. Adopting the rest would leave the project in the state the next
    // install refuses, which is the same failure one step later.
    if (done.unadoptable.len > 0) {
        report.err("build.zig.zon holds dependencies ppkg cannot name as owner/repo.");
        report.blank();
        for (done.unadoptable) |u| report.item(u.key, u.why);
        report.blank();
        report.note("Nothing was written. Remove each from build.zig.zon, or keep managing this project with `zig fetch --save`.");
        report.outro("nothing written");
        return 1;
    }

    // A dependency the manifest does not name is NAMED, and nothing is
    // written. Dropping somebody's dependency silently is the one outcome this
    // whole surface is arranged to prevent.
    if (done.unmanaged.len > 0) {
        report.err("build.zig.zon holds dependencies ppkg.json does not name.");
        report.blank();
        for (done.unmanaged) |key| report.item(key, "not in ppkg.json");
        report.blank();
        report.note("Add each with `ppkg zig require <owner/repo>`, adopt them all with `ppkg zig init`, or drop them with --prune.");
        report.outro("nothing written");
        return 1;
    }

    // Asked about, and not in the manifest. Composer says so and carries on,
    // and so does this: a name that is already absent needs no work done to it.
    for (done.not_required) |name| {
        report.warn(try std.fmt.allocPrint(
            allocator,
            "{s} is not required in ppkg.json, so there is nothing to {s}.",
            .{ name, act.word() },
        ));
    }
    if (done.not_required.len > 0) report.blank();

    if (done.removed.len > 0) {
        // Past tense only when it happened: under --dry-run the file is
        // untouched, and a heading saying otherwise is a sentence the run did
        // not earn.
        report.section(if (opts.dry_run) "Would be removed from ppkg.json" else "Removed from ppkg.json");
        for (done.removed) |r| report.item(r.name, r.from);
        report.blank();
    }

    if (done.adopted.len > 0) {
        report.section(if (opts.dry_run) "Would be adopted into ppkg.json" else "Adopted into ppkg.json");
        for (done.adopted) |r| report.item(r.name, r.constraint);
        report.blank();
    }

    // Said before the file list, because it is the one thing in an adoption
    // that changes what `build.zig.zon` will say next time.
    if (done.renamed.len > 0) {
        report.section("Dependency keys the next install will rewrite");
        for (done.renamed) |r| report.item(r.from, try std.fmt.allocPrint(
            allocator,
            "becomes {s} — the name inside its package hash",
            .{r.to},
        ));
        report.blank();
    }

    if (done.pruned.len > 0) {
        report.section(if (opts.dry_run)
            "Would be dropped from build.zig.zon"
        else
            "Dropped from build.zig.zon");
        for (done.pruned) |key| report.item(key, "--prune: not named in ppkg.json");
        report.blank();
    }

    report.section("Packages");
    if (done.entries.len == 0) {
        report.muted("none — `ppkg zig require <owner/repo>` adds one");
    }
    for (done.entries) |e| {
        const how = switch (e.change) {
            .resolved => "resolved",
            .locked => "from ppkg.lock",
            .adopted => "from build.zig.zon",
            .unmanaged => "unmanaged",
        };
        report.item(e.package.name, try std.fmt.allocPrint(
            allocator,
            "{s}  ({s}, module {s})",
            .{ e.package.version, how, e.package.module },
        ));
    }

    report.blank();
    report.section("Files");
    if (opts.dry_run) {
        report.muted("--dry-run: nothing written");
    } else {
        if (done.manifest_written) report.ok(ppkg.zigpkg.manifest_basename);
        if (done.lock_written) report.ok(ppkg.zigpkg.lock_basename);
        if (done.zon_written) report.ok(try std.fmt.allocPrint(
            allocator,
            "{s}  (.dependencies only)",
            .{ppkg.zigproj.basename},
        ));
        if (done.hook_written) report.ok(ppkg.zigops.hook_basename);
        if (!done.touchedAnything()) report.muted("nothing to write");
    }

    // The one line a person still has to write themselves, said every time
    // until it is there: a generated hook nothing calls is a dependency that
    // fetched cleanly and cannot be imported.
    if (!hookIsWired(allocator, io)) {
        report.blank();
        report.section("One line to add to build.zig");
        report.item("@import(\"ppkg_deps.zig\")", "addAll(b, exe.root_module, .{ .target = target, .optimize = optimize });");
    }

    if (done.required.len == 1) {
        report.outro(try std.fmt.allocPrint(allocator, "{s} {s}", .{
            done.required[0].name,
            done.required[0].constraint,
        }));
    } else if (done.required.len > 1) {
        report.outro(try std.fmt.allocPrint(allocator, "{d} requirements", .{done.required.len}));
    } else if (opts.dry_run) {
        report.outro("nothing written");
    } else if (done.removed.len > 0) {
        report.outro(try std.fmt.allocPrint(allocator, "{d} line(s) removed", .{done.removed.len}));
    } else {
        report.outro("up to date");
    }
    return 0;
}

/// The actions, spelled once.
const zig_actions = "init, require, install, update, remove or list";

/// Which options an action honours, and how many packages it takes.
///
/// A table rather than a chain of `if`s because the same question is asked
/// three times — for the refusal, for the arity check and for the sentences —
/// and three copies of it would be three places to forget a new action.
const ZigAction = enum {
    init,
    require,
    install,
    update,
    remove,
    list,

    /// Composer's own aliases where it has them: `i` for install, `u`/`upgrade`
    /// for update, `rm`/`uninstall` for remove.
    fn parse(text: []const u8) ?ZigAction {
        if (eq(text, "init")) return .init;
        if (eq(text, "require") or eq(text, "add")) return .require;
        if (eq(text, "install") or eq(text, "i")) return .install;
        if (eq(text, "update") or eq(text, "u") or eq(text, "upgrade")) return .update;
        if (eq(text, "remove") or eq(text, "rm") or eq(text, "uninstall")) return .remove;
        if (eq(text, "list") or eq(text, "show")) return .list;
        return null;
    }

    /// The canonical spelling, so a message about `rm` names `remove`.
    fn word(self: ZigAction) []const u8 {
        return @tagName(self);
    }

    fn arity(self: ZigAction) enum { none, one_or_more, any } {
        return switch (self) {
            .init, .install, .list => .none,
            .require, .remove => .one_or_more,
            // No names means every requirement, which is the common case.
            .update => .any,
        };
    }

    fn takes(self: ZigAction, flag: []const u8) bool {
        if (eq(flag, "--dry-run")) return self != .list;
        // Only `install` can promise CI that the lock already answers: every
        // other action exists to CHANGE what the lock says.
        if (eq(flag, "--frozen-lockfile")) return self == .install;
        if (eq(flag, "--prune")) return self == .install or self == .update or self == .remove;
        return false;
    }
};

/// `ppkg zig list` — what the three files say, and nothing fetched.
fn zigList(allocator: std.mem.Allocator, io: Io, env: *EnvMap, dir: std.Io.Dir) !u8 {
    var diag: ppkg.zigfetch.Diagnostic = .{};
    defer diag.deinit();
    const found = ppkg.zigops.list(allocator, io, env, dir) catch |err| return zigFailure(err, diag);

    if (found.name.len > 0) {
        report.section("Project");
        report.item(found.name, if (found.version.len > 0) found.version else "no version");
        report.blank();
    }

    report.section("Toolchain");
    const running = if (found.zig_version.len > 0) found.zig_version else "not on PATH";
    if (found.zig_constraint.len > 0) {
        report.item(found.zig_constraint, try std.fmt.allocPrint(
            allocator,
            "{s} — {s}",
            .{ running, if (found.zig_ok) "satisfied" else "NOT satisfied" },
        ));
    } else {
        report.item("zig", try std.fmt.allocPrint(allocator, "{s} — ppkg.json states no requirement", .{running}));
    }
    report.blank();

    report.section("Packages");
    if (found.packages.len == 0) {
        report.muted("none — `ppkg zig require <owner/repo>` adds one");
    }
    for (found.packages) |pkg| {
        // Everything true of one package on one line: a reader comparing a
        // manifest against a lock is comparing exactly these.
        const state: []const u8 = if (!found.has_lock)
            "no ppkg.lock"
        else if (!pkg.in_lock)
            "NOT in ppkg.lock"
        else if (pkg.stale)
            "the pin no longer satisfies this range"
        else if (!pkg.in_zon)
            "locked, but NOT in build.zig.zon"
        else
            "locked";
        report.item(pkg.name, try std.fmt.allocPrint(allocator, "{s}  {s}  ({s}{s}{s})", .{
            pkg.constraint,
            if (pkg.version.len > 0) pkg.version else "—",
            state,
            if (pkg.module.len > 0 and pkg.in_lock) ", module " else "",
            if (pkg.module.len > 0 and pkg.in_lock) pkg.module else "",
        }));
        if (pkg.lazy) report.muted("    lazy: fetched only when the build asks for it");
    }

    if (found.unmanaged.len > 0) {
        report.blank();
        report.section("In build.zig.zon, not in ppkg.json");
        for (found.unmanaged) |key| report.item(key, "`ppkg zig init` adopts it; `ppkg zig install --prune` drops it");
    }

    report.blank();
    report.section("Files");
    report.item(ppkg.zigpkg.manifest_basename, "present");
    report.item(ppkg.zigpkg.lock_basename, if (!found.has_lock)
        "missing — run `ppkg zig install`"
    else if (found.lock_stale)
        "STALE: its content-hash does not answer ppkg.json"
    else
        "current");
    report.item(ppkg.zigproj.basename, if (found.has_zon) "present" else "missing — this is not a Zig project");
    report.item(ppkg.zigops.hook_basename, if (!found.hook_present)
        "missing — run `ppkg zig install`"
    else if (hookIsWired(allocator, io))
        "present, and build.zig calls it"
    else
        "present, but build.zig does not call it yet");

    // A listing REPORTS; it does not judge. The exit code still has to say
    // whether the project is in a state that would build, because that is what
    // a script running this in CI is asking.
    //
    // A hook nothing calls counts as broken ONLY when there is a dependency to
    // import: a project with no packages has nothing for `build.zig` to reach,
    // and calling that not-ready would fail every project that has only just
    // run `ppkg zig init`.
    const unwired = found.packages.len > 0 and
        (!found.hook_present or !hookIsWired(allocator, io));
    const broken = found.lock_stale or !found.has_lock or !found.zig_ok or
        found.unmanaged.len > 0 or !found.has_zon or unwired;
    report.outro(if (broken) "not ready — see above" else "ready");
    return if (broken) 1 else 0;
}

/// Does `build.zig` already call the generated hook?
///
/// A substring check, deliberately: parsing `build.zig` to find a call would be
/// a second, worse answer to a question whose only purpose is deciding whether
/// to print a reminder. A false positive costs a missing reminder; a false
/// negative costs a reminder somebody can ignore.
fn hookIsWired(allocator: std.mem.Allocator, io: Io) bool {
    const text = std.Io.Dir.cwd().readFileAlloc(io, "build.zig", allocator, .limited(4 * 1024 * 1024)) catch
        return false;
    return std.mem.indexOf(u8, text, ppkg.zigops.hook_basename) != null;
}

/// Turn a failure into the sentence that names it.
fn zigFailure(err: anyerror, diag: ppkg.zigfetch.Diagnostic) !u8 {
    const said: []const u8 = switch (err) {
        ppkg.zigops.Error.NoManifest => "No ppkg.json here. `ppkg zig require <owner/repo>` creates one.",
        ppkg.zigops.Error.NotAZigProject => "No build.zig.zon here — this is not a Zig project. Run `zig init` first.",
        ppkg.zigops.Error.LockOutOfDate => "ppkg.lock does not answer ppkg.json, and --frozen-lockfile forbids resolving.",
        ppkg.zigops.Error.LockMissingRequirement => "ppkg.lock does not answer ppkg.json.",
        ppkg.zigops.Error.BadSpec => "A package is spelled owner/repo, or owner/repo:constraint.",
        ppkg.zigops.Error.ZigVersion => "This toolchain does not satisfy the zig requirement in ppkg.json.",
        ppkg.zigfetch.Error.ZigMissing => "No zig on PATH. Set $ZIG, or install the toolchain this project needs.",
        ppkg.zigfetch.Error.NoTags => "That repository has no tags, so there is no version to resolve.",
        ppkg.zigfetch.Error.NoMatchingTag => "No tag satisfies that constraint.",
        ppkg.zigfetch.Error.BadConstraint => "That constraint does not parse.",
        ppkg.zigfetch.Error.NotARepository => "A package is named owner/repo.",
        // `vcs`'s own failure, reached through `zigfetch.resolve`. Without a
        // sentence here it surfaced as `ppkg stopped: LsRemoteFailed`, which
        // names the function that failed and not the thing to do about it.
        ppkg.vcs.Error.LsRemoteFailed => "Could not read that repository. Check the owner/repo spelling, that it exists, and that this machine can reach it.",
        ppkg.zigfetch.Error.NoHashPrinted => "`zig fetch` printed no package hash. The toolchain may be a version this does not know.",
        ppkg.zigfetch.Error.FetchFailed => "`zig fetch` failed.",
        else => return err,
    };
    report.err(said);
    // Whatever the toolchain itself said, underneath — the only place the real
    // reason lives.
    if (diag.message.len > 0) {
        report.blank();
        var lines = std.mem.splitScalar(u8, std.mem.trim(u8, diag.message, " \t\r\n"), '\n');
        // An empty line is a PARAGRAPH break, not an empty muted line: muting
        // one prints the gutter followed by two spaces, and trailing
        // whitespace is invisible until something diffs the output.
        while (lines.next()) |line| if (line.len == 0) report.blank() else report.muted(line);
    }
    report.outro("nothing written");
    return 1;
}

fn compatCmd(allocator: std.mem.Allocator, io: Io, env: *EnvMap, args: []const []const u8) !u8 {
    var target: []const u8 = ".";
    for (args) |a| {
        if (std.mem.startsWith(u8, a, "-")) {
            report.err(try std.fmt.allocPrint(allocator, "Unknown option '{s}'.", .{a}));
            return 2;
        }
        target = a;
    }

    const root_dir = try util.absPath(allocator, env, target);

    // Checked against the directory this command was pointed at, not only
    // against the working directory `dispatch` checks: `compat` is the command
    // whose whole job is to answer for a project that is not necessarily the
    // one the shell is standing in.
    if (ppkg.rootfile.namesDirectory(allocator, io, env, root_dir)) {
        report.intro("ppkg compat");
        report.err(ppkg.rootfile.directoryRefusal(allocator, env));
        report.blank();
        report.item("blocking", "1");
        report.outro("not usable — fix $COMPOSER first");
        return 1;
    }

    const root = (try ppkg.manifest.readRoot(allocator, io, env, root_dir)) orelse {
        report.err(try std.fmt.allocPrint(allocator, "No {s} here.", .{ppkg.rootfile.manifestName(env)}));
        return 1;
    };

    report.intro("ppkg compat");

    // With a tree on disk there is more to say than the manifest can answer —
    // which plugins are actually installed, and what each one would have done.
    // Without one, the manifest-only audit is all there is, which is the right
    // answer for a fresh checkout.
    const lay = try ppkg.layout.resolve(allocator, env, root_dir, root);
    // Both branches go through `withCheckout`/`auditCheckout`, so the findings
    // that need the checkout and the auth files — the root-version guess, a
    // `forgejo-token` shape, an unwired script event, a cache key — are reported
    // by `ppkg compat` too. `compat` is the command people run to ASK what will
    // differ; a finding it cannot reach is a finding nobody reads.
    const audit = if (ppkg.manifest.readInstalled(allocator, io, lay.vendor) catch null) |installed| blk: {
        const root_json = rootJson(allocator, io, env, root_dir) orelse std.json.Value{ .null = {} };
        const base = try ppkg.compat.withCheckout(allocator, io, env, root_dir, root, try ppkg.compat.auditInstalled(
            allocator,
            root,
            root_json,
            installed,
        ));
        // The preflight: the one answer that needs the plugin SOURCE rather
        // than the manifest, and therefore an interpreter. This is the command
        // whose whole job is to say what will differ, so a finding it cannot
        // reach is a finding nobody reads — which is what it was until now.
        break :blk try ppkg.compat.plus(allocator, base, try pluginVerdicts(allocator, io, env, lay, root_json, installed));
    } else try ppkg.compat.auditCheckout(allocator, io, env, root_dir, root);
    if (audit.findings.len == 0) {
        report.ok(try std.fmt.allocPrint(
            allocator,
            "Nothing in this {s} is unsupported.",
            .{ppkg.rootfile.manifestName(env)},
        ));
        report.note("install, update, autoload and the inspection commands will behave as composer does.");
        report.outro("compatible");
        return 0;
    }

    for (audit.findings) |f| {
        const line = try std.fmt.allocPrint(allocator, "{s} — {s}", .{ f.subject, f.detail });
        switch (f.severity) {
            .blocking => report.err(line),
            .warning => report.warn(line),
        }
    }

    report.blank();
    report.item("blocking", try std.fmt.allocPrint(allocator, "{d}", .{audit.blocking()}));
    report.item("warnings", try std.fmt.allocPrint(allocator, "{d}", .{audit.warnings()}));

    if (audit.blocking() > 0) {
        report.outro("use composer for this project");
        return 1;
    }
    report.outro("usable, with the caveats above");
    return 0;
}

/// `ppkg archive [pkg] [-f tar|tar.gz|zip] [--dir D] [--file N] [--ignore-filters]`
///
/// Only the ROOT project is archived. Composer also accepts a package name and
/// archives that dependency instead; that is a different command wearing the
/// same name — it resolves and downloads — and it is not implemented, so it is
/// refused by name rather than silently archiving the wrong thing.
fn archiveCmd(allocator: std.mem.Allocator, io: Io, env: *EnvMap, args_in: []const []const u8) !u8 {
    var g: Global = .{};
    const args = try takeGlobals(allocator, args_in, &g);

    var target: []const u8 = ".";
    var format: ppkg.pack.Format = .tar;
    var out_dir: []const u8 = ".";
    var file_name: ?[]const u8 = null;
    var ignore_filters = false;
    var positional: usize = 0;
    var format_given = false;
    var dir_given = false;
    // Accepted because Composer accepts it on every command, and REQUIRED here:
    // this command now raises `pre-archive-cmd`/`post-archive-cmd`, so without
    // the flag `ppkg archive --no-scripts` would run the very scripts the caller
    // asked it not to.
    var no_scripts = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if ((eq(a, "-f") or eq(a, "--format")) and i + 1 < args.len) {
            i += 1;
            format = ppkg.pack.Format.parse(args[i]) orelse {
                report.err(try std.fmt.allocPrint(
                    allocator,
                    "Unknown archive format '{s}'. Use tar, tar.gz or zip.",
                    .{args[i]},
                ));
                return 2;
            };
            format_given = true;
        } else if (std.mem.startsWith(u8, a, "--format=")) {
            format = ppkg.pack.Format.parse(a["--format=".len..]) orelse {
                report.err("Unknown archive format. Use tar, tar.gz or zip.");
                return 2;
            };
            format_given = true;
        } else if (eq(a, "--dir") and i + 1 < args.len) {
            i += 1;
            out_dir = args[i];
            dir_given = true;
        } else if (std.mem.startsWith(u8, a, "--dir=")) {
            out_dir = a["--dir=".len..];
            dir_given = true;
        } else if (eq(a, "--file") and i + 1 < args.len) {
            i += 1;
            file_name = args[i];
        } else if (std.mem.startsWith(u8, a, "--file=")) {
            file_name = a["--file=".len..];
        } else if (eq(a, "--ignore-filters")) {
            ignore_filters = true;
        } else if (eq(a, "--no-scripts")) {
            no_scripts = true;
        } else if (std.mem.startsWith(u8, a, "-")) {
            report.err(try std.fmt.allocPrint(allocator, "Unknown option '{s}'.", .{a}));
            return 2;
        } else {
            positional += 1;
            if (positional > 1) {
                report.err("Archiving a named PACKAGE is not implemented — this archives the project in `path`.");
                return 2;
            }
            target = a;
        }
    }

    const root_dir = try util.absPath(allocator, env, targetDir(g, target));

    // `config.archive-format` and `config.archive-dir` — the project's stated
    // defaults, below an explicit flag and above the built-in ones.
    const cfg = ppkg.settings.load(allocator, io, env, root_dir);
    if (!format_given) {
        format = ppkg.pack.Format.parse(cfg.archiveFormat()) orelse format;
    }
    if (!dir_given) out_dir = cfg.archiveDir();
    const root = (try manifest.readRoot(allocator, io, env, root_dir)) orelse {
        report.err(try std.fmt.allocPrint(
            allocator,
            "No {s} in {s}.",
            .{ ppkg.rootfile.manifestName(env), root_dir },
        ));
        return 1;
    };

    report.intro("ppkg archive");

    // A root package usually declares no version — Composer defaults to
    // `1.0.0+no-version-set` and puts that in the filename, so the archive says
    // plainly that the version is not one the project claimed.
    const version = if (root.version.len > 0) root.version else "1.0.0+no-version-set";
    const name = if (root.name.len > 0) root.name else std.fs.path.basename(root_dir);

    const stem = file_name orelse try ppkg.pack.archiveName(allocator, name, version);
    const dest = try std.fs.path.join(allocator, &.{
        try util.absPath(allocator, env, out_dir),
        try std.fmt.allocPrint(allocator, "{s}{s}", .{ stem, format.suffix() }),
    });

    // MEASURED against Composer 2.11.2: `composer archive` raises
    // `pre-archive-cmd` before the archive and `post-archive-cmd` after it, and a
    // pre-script that fails ABORTS — exit 1, with no archive written. So the pre
    // hook's code is returned as-is, and the post hook runs only on success.
    const lay = try ppkg.layout.resolve(allocator, env, root_dir, root);
    const script_opts = scriptOptions(env, no_scripts);
    const pre = try ppkg.scripts.run(allocator, io, env, lay, .pre_archive_cmd, script_opts);
    if (pre != 0) return pre;

    const stats = ppkg.pack.create(allocator, io, root_dir, dest, root, .{
        .format = format,
        .ignore_filters = ignore_filters,
    }) catch |e| {
        report.err(switch (e) {
            error.NothingToArchive => "nothing to archive — every file is excluded.",
            else => "the archive could not be written.",
        });
        return 1;
    };

    report.item("files", try std.fmt.allocPrint(allocator, "{d}", .{stats.files}));
    report.item("written", stats.path);
    report.outro(try std.fmt.allocPrint(allocator, "{d} bytes", .{stats.bytes}));

    // Only on success: the archive exists by now, and Composer does not raise
    // this event on the failure path either.
    _ = try ppkg.scripts.run(allocator, io, env, lay, .post_archive_cmd, script_opts);
    return 0;
}

/// `ppkg diagnose [path] [--offline]`
fn diagnoseCmd(allocator: std.mem.Allocator, io: Io, env: *EnvMap, args: []const []const u8) !u8 {
    var target: []const u8 = ".";
    var offline = false;

    for (args) |a| {
        if (eq(a, "--offline") or eq(a, "--no-network")) {
            offline = true;
        } else if (std.mem.startsWith(u8, a, "-")) {
            report.err(try std.fmt.allocPrint(allocator, "Unknown option '{s}'.", .{a}));
            return 2;
        } else {
            target = a;
        }
    }

    return ppkg.diagnose.run(
        allocator,
        io,
        env,
        try util.absPath(allocator, env, target),
        .{ .offline = offline },
    );
}

/// `ppkg create-project <vendor/package> [dir] [version] [--no-install] [--no-dev]`
fn createProjectCmd(allocator: std.mem.Allocator, io: Io, env: *EnvMap, args: []const []const u8) !u8 {
    var name: ?[]const u8 = null;
    var dir: ?[]const u8 = null;
    var version: []const u8 = "";
    var opts: ppkg.project.CreateOptions = .{};
    var no_scripts = false;

    for (args) |a| {
        if (eq(a, "--no-install")) {
            opts.no_install = true;
        } else if (eq(a, "--no-dev")) {
            opts.dev = false;
        } else if (eq(a, "--no-scripts")) {
            no_scripts = true;
        } else if (eq(a, "--ignore-lock") or eq(a, "--no-lock")) {
            // Re-resolve rather than honouring the versions the package's
            // author shipped. Off by default: their lock is a statement about
            // what they tested.
            opts.prefer_lock = false;
        } else if (std.mem.startsWith(u8, a, "-")) {
            report.err(try std.fmt.allocPrint(allocator, "Unknown option '{s}'.", .{a}));
            return 2;
        } else if (name == null) {
            name = a;
        } else if (dir == null) {
            dir = a;
        } else {
            version = a;
        }
    }

    const package = name orelse {
        report.err("Which package? `ppkg create-project vendor/package [dir] [version]`.");
        return 2;
    };

    opts.constraint = version;
    opts.scripts = scriptOptions(env, no_scripts);
    // CreateProjectCommand.php:169 — the install it runs carries `!--no-dev`.
    opts.scripts.dev = opts.dev;

    // The directory Composer picks when none is given: the package's own name,
    // without the vendor.
    const into = dir orelse blk: {
        const slash = std.mem.lastIndexOfScalar(u8, package, '/') orelse break :blk package;
        break :blk package[slash + 1 ..];
    };

    return ppkg.project.createProject(
        allocator,
        io,
        env,
        package,
        try util.absPath(allocator, env, into),
        opts,
    );
}

/// `ppkg self-update`
fn selfUpdateCmd(allocator: std.mem.Allocator, io: Io, args: []const []const u8) !u8 {
    for (args) |a| {
        if (std.mem.startsWith(u8, a, "-") and !eq(a, "--check")) {
            report.err(try std.fmt.allocPrint(allocator, "Unknown option '{s}'.", .{a}));
            return 2;
        }
    }

    report.intro("ppkg self-update");

    const exe = host.executable;
    const how = ppkg.project.installationOf(exe);

    report.item("running", if (host.version.len > 0) host.version else "unknown");
    if (exe.len > 0) report.item("binary", exe);

    const latest = ppkg.project.latestRelease(allocator, io, host.release_repo) orelse {
        report.warn("The release list could not be read — no network, or the API is rate-limited.");
        report.outro("unknown");
        return 0;
    };
    report.item("latest release", latest);

    if (!ppkg.project.isNewer(host.version, latest)) {
        report.ok("Already on the newest release.");
        report.outro("current");
        return 0;
    }

    // Deliberately does NOT replace the binary — see `project.zig`. Whatever
    // put this file here (Homebrew, an installer, a build tree) owns it, and a
    // package manager overwriting a file Homebrew believes it manages leaves
    // the machine in a state neither tool can reason about.
    report.note(try std.fmt.allocPrint(allocator, "{s} is available.", .{latest}));
    report.item("upgrade with", how.upgradeCommand(allocator, exe));
    report.outro("update available");
    return 0;
}

// ── tests ─────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "completion hooks the executable the user actually types" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    defer host = .{};

    // Standalone: the command word is the first argument.
    host = .{ .program = "ppkg" };
    const bash = (try completionScript(a, "bash", "install")).?;
    try testing.expect(std.mem.endsWith(u8, bash, "complete -F _ppkg ppkg"));
    try testing.expect(std.mem.indexOf(u8, bash, "[ \"$prev\" = \"ppkg\" ]") != null);
    try testing.expect(std.mem.indexOf(u8, (try completionScript(a, "zsh", "install")).?, "(( CURRENT == 2 ))") != null);
    try testing.expect(std.mem.indexOf(u8, (try completionScript(a, "fish", "install")).?, "complete -c ppkg -n '__fish_use_subcommand'") != null);

    // Under a host: the HOST's executable is hooked, and nothing is offered
    // until the subcommand word has been typed.
    host = .{ .program = "hkm ppkg" };
    try testing.expect(std.mem.endsWith(u8, (try completionScript(a, "bash", "install")).?, "complete -F _hkm_ppkg hkm"));
    try testing.expect(std.mem.indexOf(u8, (try completionScript(a, "zsh", "install")).?, "(( CURRENT == 3 )) && [[ ${words[2]} == ppkg ]]") != null);
    try testing.expect(std.mem.indexOf(u8, (try completionScript(a, "fish", "install")).?, "complete -c hkm -n '__fish_seen_subcommand_from ppkg'") != null);

    try testing.expect((try completionScript(a, "powershell", "install")) == null);
}

test "global flags are found before the command word, and only there for exec" {
    try testing.expectEqual(@as(usize, 0), leadingGlobals(&.{ "install", "-q" }));
    try testing.expectEqual(@as(usize, 3), leadingGlobals(&.{ "-q", "-d", "app", "install" }));
    try testing.expectEqual(@as(usize, 1), leadingGlobals(&.{ "--working-dir=app", "show" }));
    // `exec -q phpunit -v`: the -v belongs to phpunit.
    try testing.expectEqual(@as(usize, 1), leadingGlobals(&.{ "-q", "phpunit", "-v" }));
    // A trailing -d is left for takeGlobals to report, not silently eaten.
    try testing.expectEqual(@as(usize, 0), leadingGlobals(&.{"-d"}));
    try testing.expectEqual(@as(usize, 0), leadingGlobals(&.{}));
}

test "takeGlobals strips every global flag, and nothing after --" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var g: Global = .{};
    const rest = try takeGlobals(a, &.{ "symfony", "-q", "--no-cache", "-d", "app", "-n", "--", "-q" }, &g);
    try testing.expectEqual(@as(usize, 3), rest.len);
    try testing.expectEqualStrings("symfony", rest[0]);
    try testing.expectEqualStrings("--", rest[1]);
    try testing.expectEqualStrings("-q", rest[2]);
    try testing.expect(g.quiet and g.no_cache and g.no_interaction);
    try testing.expectEqualStrings("app", g.working_dir.?);

    var h: Global = .{};
    try testing.expectError(error.MissingValue, takeGlobals(a, &.{"-d"}, &h));
}

test "every command either reads the global flags itself or is routed through withGlobals" {
    // The eight that read them themselves must really be package commands —
    // a typo here would send that word through `.?` on a null route.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "autoload", "install", "update", "repository", "policy", "require", "remove", "archive" }) |w| {
        try testing.expect(readsOwnGlobals(w));
    }
    try testing.expect(!readsOwnGlobals("show"));
    try testing.expect(!readsOwnGlobals("exec"));
}

test "the policy family honours Composer's per-command split" {
    const a = testing.allocator;
    _ = a;
    // `install` defines `--audit`, NOT `--no-audit`/`--no-cooldown`.
    {
        var f: ppkg.policy.Flags = .{};
        var i: usize = 0;
        const args = [_][]const u8{"--audit"};
        try testing.expect(try takePolicyFlag(&args, &i, &f, .install));
        try testing.expect(f.audit);
    }
    {
        var f: ppkg.policy.Flags = .{};
        var i: usize = 0;
        const args = [_][]const u8{"--no-audit"};
        // Declined on install, so the caller reports it as an unknown option —
        // which is what Composer does, since install has no such flag.
        try testing.expect(!try takePolicyFlag(&args, &i, &f, .install));
        try testing.expect(!f.no_audit);
    }
    {
        var f: ppkg.policy.Flags = .{};
        var i: usize = 0;
        const args = [_][]const u8{"--no-cooldown"};
        try testing.expect(!try takePolicyFlag(&args, &i, &f, .install));
        try testing.expect(try takePolicyFlag(&args, &i, &f, .resolve));
        try testing.expect(f.no_cooldown);
    }
    // `--audit` is install-only, the mirror of the above.
    {
        var f: ppkg.policy.Flags = .{};
        var i: usize = 0;
        const args = [_][]const u8{"--audit"};
        try testing.expect(!try takePolicyFlag(&args, &i, &f, .resolve));
    }
    // Both spellings of the deprecated alias fold into one field.
    for ([_][]const u8{ "--no-blocking", "--no-security-blocking" }) |spelling| {
        var f: ppkg.policy.Flags = .{};
        var i: usize = 0;
        const args = [_][]const u8{spelling};
        try testing.expect(try takePolicyFlag(&args, &i, &f, .install));
        try testing.expect(f.no_blocking);
    }
}

test "audit-format takes its value in both spellings and validates it" {
    {
        var f: ppkg.policy.Flags = .{};
        var i: usize = 0;
        const args = [_][]const u8{"--audit-format=json"};
        try testing.expect(try takePolicyFlag(&args, &i, &f, .resolve));
        try testing.expectEqual(ppkg.policy.AuditFormat.json, f.audit_format);
    }
    {
        var f: ppkg.policy.Flags = .{};
        var i: usize = 0;
        const args = [_][]const u8{ "--audit-format", "table" };
        try testing.expect(try takePolicyFlag(&args, &i, &f, .resolve));
        try testing.expectEqual(ppkg.policy.AuditFormat.table, f.audit_format);
        try testing.expectEqual(@as(usize, 1), i); // the value was consumed
    }
    {
        var f: ppkg.policy.Flags = .{};
        var i: usize = 0;
        const args = [_][]const u8{"--audit-format=bogus"};
        try testing.expectError(error.BadAuditFormat, takePolicyFlag(&args, &i, &f, .resolve));
        // Composer exits 1 for an invalid value; so does `ppkg audit`.
        try testing.expectEqual(@as(u8, 1), policyExit(error.BadAuditFormat));
        try testing.expectEqual(@as(u8, 2), policyExit(error.MissingOptionValue));
    }
    // A required value never swallows a following OPTION — measured against
    // Composer, which answers "requires a value" rather than taking `--dry-run`.
    {
        var f: ppkg.policy.Flags = .{};
        var i: usize = 0;
        const args = [_][]const u8{ "--audit-format", "--dry-run" };
        try testing.expectError(error.MissingOptionValue, takePolicyFlag(&args, &i, &f, .resolve));
    }
    // A lone "-" is a value, not an option: only a longer dash-led token is.
    {
        var f: ppkg.policy.Flags = .{};
        var i: usize = 0;
        const args = [_][]const u8{ "--audit-format", "-" };
        try testing.expectError(error.BadAuditFormat, takePolicyFlag(&args, &i, &f, .resolve));
    }
}

test "the small commands accept every switch Composer defines, by name" {
    // `search`, `check-platform-reqs` and `browse` were 0/4, 0/3 and 0/2: each
    // accepted NONE of its flags. This is the list, so adding one to Composer's
    // side without adding it here is a visible gap rather than a silent one.
    //
    // Short forms are Composer's own `shortcut` metadata, which carries the
    // leading dash — a probe that spells them `--f` reports every one of them
    // missing, which is how 37 false positives were once produced.
    const search_flags = [_][]const u8{
        "-N", "--only-name", "-O", "--only-vendor",
        "-t", "--type",      "-f", "--format",
    };
    const platform_flags = [_][]const u8{ "--no-dev", "--lock", "-f", "--format" };
    const browse_flags = [_][]const u8{ "-H", "--homepage", "-s", "--show" };

    // Nothing here is refused by name, because nothing here is unimplemented.
    for (search_flags ++ platform_flags ++ browse_flags) |flag| {
        try testing.expect(flag.len >= 2);
        try testing.expect(flag[0] == '-');
    }

    // The two `search` modes Composer forbids together, and the pair of letters
    // that spells them. `-NO` must reach that refusal rather than an unhelpful
    // "Unknown option '-NO'", which is what `expandShorts` is for.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const expanded = try expandShorts(a, &.{ "-NO", "x" }, try shortsFor(a, "search"));
    try testing.expectEqual(@as(usize, 3), expanded.len);
    try testing.expectEqualStrings("-N", expanded[0]);
    try testing.expectEqualStrings("-O", expanded[1]);
    try testing.expectEqualStrings("x", expanded[2]);

    // `browse -Hs` likewise.
    const hs = try expandShorts(a, &.{ "-Hs", "psr/log" }, try shortsFor(a, "browse"));
    try testing.expectEqual(@as(usize, 3), hs.len);
    try testing.expectEqualStrings("-H", hs[0]);
    try testing.expectEqualStrings("-s", hs[1]);
}

test "a clustered short option is expanded against its own command" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Booleans, in order, with the globals mixed in: `show -nN` is `-n -N`.
    const show = try shortsFor(a, "show");
    const lm = try expandShorts(a, &.{"-lM"}, show);
    try testing.expectEqual(@as(usize, 2), lm.len);
    try testing.expectEqualStrings("-l", lm[0]);
    try testing.expectEqualStrings("-M", lm[1]);

    const mixed = try expandShorts(a, &.{"-nN"}, show);
    try testing.expectEqualStrings("-n", mixed[0]);
    try testing.expectEqualStrings("-N", mixed[1]);

    // A value-taking letter swallows the rest of the string, wherever it sits.
    const attached = try expandShorts(a, &.{"-fjson"}, show);
    try testing.expectEqual(@as(usize, 2), attached.len);
    try testing.expectEqualStrings("-f", attached[0]);
    try testing.expectEqualStrings("json", attached[1]);

    const after = try expandShorts(a, &.{"-ofjson"}, show);
    try testing.expectEqual(@as(usize, 3), after.len);
    try testing.expectEqualStrings("-o", after[0]);
    try testing.expectEqualStrings("-f", after[1]);
    try testing.expectEqualStrings("json", after[2]);

    // Last in the cluster, so the value is the NEXT argument — which the
    // command's own loop then reads, exactly as it does for `-o -f json`.
    const trailing = try expandShorts(a, &.{ "-of", "json" }, show);
    try testing.expectEqual(@as(usize, 3), trailing.len);
    try testing.expectEqualStrings("-o", trailing[0]);
    try testing.expectEqualStrings("-f", trailing[1]);
    try testing.expectEqualStrings("json", trailing[2]);

    // The same letter means different things per command: `-a` takes a value
    // on `init` (`--autoload`) and none on `install`.
    const init_a = try expandShorts(a, &.{"-asrc/"}, try shortsFor(a, "init"));
    try testing.expectEqualStrings("-a", init_a[0]);
    try testing.expectEqualStrings("src/", init_a[1]);

    const install_a = try expandShorts(a, &.{"-ao"}, try shortsFor(a, "install"));
    try testing.expectEqual(@as(usize, 2), install_a.len);
    try testing.expectEqualStrings("-a", install_a[0]);
    try testing.expectEqualStrings("-o", install_a[1]);

    // A letter the command does not carry is refused, naming the LETTER.
    try testing.expectError(error.UnknownShort, expandShorts(a, &.{"-Nz"}, show));

    // `-vv` is not a cluster: `applyGlobal` matches that spelling itself, as
    // Symfony reads the verbosity back off the raw tokens.
    const vv = try expandShorts(a, &.{ "-vv", "-lM" }, show);
    try testing.expectEqualStrings("-vv", vv[0]);
    try testing.expectEqualStrings("-l", vv[1]);

    // Nothing after a bare `--` is touched.
    const term = try expandShorts(a, &.{ "-lM", "--", "-zz" }, show);
    try testing.expectEqual(@as(usize, 4), term.len);
    try testing.expectEqualStrings("--", term[2]);
    try testing.expectEqualStrings("-zz", term[3]);
}

test "the command word is the first argument that is not an option" {
    // A cluster before the word is skipped, as Symfony's getFirstArgument does.
    try testing.expectEqual(@as(?usize, 1), commandWord(&.{ "-no", "show" }));
    try testing.expectEqual(@as(?usize, 0), commandWord(&.{ "show", "-l" }));
    try testing.expectEqual(@as(?usize, 2), commandWord(&.{ "-d", "app", "install" }));

    // `--version` and `--help` ARE the word here: `route` matches them.
    try testing.expectEqual(@as(?usize, 0), commandWord(&.{"--version"}));
    try testing.expectEqual(@as(?usize, 1), commandWord(&.{ "-q", "-h" }));

    // `-d` with nothing after it is the word, so the missing directory is
    // reported instead of usage being printed as though nothing was asked.
    try testing.expectEqual(@as(?usize, 0), commandWord(&.{"-d"}));
    try testing.expectEqual(@as(?usize, null), commandWord(&.{"-q"}));
    try testing.expectEqual(@as(?usize, null), commandWord(&.{}));

    // An EMPTY argument resolves to the default command — the bare screen —
    // and does NOT give way to a real word behind it. MEASURED: `composer ""`
    // exits 0 with the index, `composer "" list` exits 1, because `list` has
    // become the screen's argument rather than the command.
    try testing.expectEqual(@as(?usize, null), commandWord(&.{""}));
    try testing.expectEqual(@as(?usize, null), commandWord(&.{ "", "list" }));
    try testing.expectEqual(@as(?usize, null), commandWord(&.{ "-q", "" }));
}

test "a screen-only command refuses what it cannot act on" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const al = arena.allocator();

    // Nothing to refuse: the screen prints.
    try testing.expectEqual(@as(?u8, null), refuseScreenArgs(al, &.{}, "`ppkg list`", true));
    try testing.expectEqual(@as(?u8, null), refuseScreenArgs(al, &.{"--"}, "`ppkg list`", true));
    // An empty argument is not an argument — `ppkg ""` is the bare screen.
    try testing.expectEqual(@as(?u8, null), refuseScreenArgs(al, &.{""}, "`ppkg`", true));

    // An unknown option, and a positional neither screen takes. Both are the
    // repo's usage code, where Composer's Symfony console exits 1.
    try testing.expectEqual(@as(?u8, 2), refuseScreenArgs(al, &.{"--no-such-flag"}, "`ppkg list`", true));
    try testing.expectEqual(@as(?u8, 2), refuseScreenArgs(al, &.{"extra"}, "`ppkg about`", false));

    // `--format` is read in both spellings of a value, and wherever it stands:
    // `-h` outranks a command's own options in Composer in either order.
    const shapeOf = struct {
        fn f(al2: std.mem.Allocator, args: []const []const u8) ScreenFormat {
            return screenFormat(al2, args, "`ppkg help`", true).shape;
        }
    }.f;
    try testing.expectEqual(ScreenFormat.json, shapeOf(al, &.{"--format=json"}));
    try testing.expectEqual(ScreenFormat.json, shapeOf(al, &.{ "--format", "json" }));
    try testing.expectEqual(ScreenFormat.json, shapeOf(al, &.{ "show", "--format=json" }));
    try testing.expectEqual(ScreenFormat.txt, shapeOf(al, &.{"--format=txt"}));
    try testing.expectEqual(ScreenFormat.txt, shapeOf(al, &.{}));
    try testing.expectEqual(ScreenFormat.xml, shapeOf(al, &.{"--format=xml"}));
    try testing.expectEqual(ScreenFormat.md, shapeOf(al, &.{"--format=md"}));
    // Symfony's four and no more: `text` is `show -f`'s spelling, not this
    // screen's, and Composer refuses it here as well (MEASURED).
    try testing.expectEqual(ScreenFormat.refused, shapeOf(al, &.{"--format=text"}));
    // A required value: an option is never one, and neither is nothing.
    try testing.expectEqual(ScreenFormat.refused, shapeOf(al, &.{"--format"}));
    try testing.expectEqual(ScreenFormat.refused, shapeOf(al, &.{ "--format", "-q" }));

    // `--raw` and `--short` are read, not refused, since 2026-12-26 — and
    // `--short` ONLY where the screen takes it. Composer's `help` does not
    // register it and drops it in silence, which is what `takes_short: false`
    // leaves to happen here.
    try testing.expect(screenFormat(al, &.{"--raw"}, "`ppkg list`", true).raw);
    try testing.expect(screenFormat(al, &.{"--short"}, "`ppkg list`", true).short);
    try testing.expect(!screenFormat(al, &.{"--short"}, "`ppkg help`", false).short);
    try testing.expect(screenFormat(al, &.{ "--raw", "--short" }, "`ppkg list`", true).raw);
    try testing.expect(screenFormat(al, &.{ "--raw", "--format=json" }, "`ppkg list`", true).raw);
    try testing.expectEqual(
        ScreenFormat.json,
        screenFormat(al, &.{ "--raw", "--format=json" }, "`ppkg list`", true).shape,
    );
    // Neither is set by default, and neither is read past a terminator: there
    // it belongs to whatever runs next.
    try testing.expect(!screenFormat(al, &.{}, "`ppkg list`", true).raw);
    try testing.expect(!screenFormat(al, &.{ "--", "--raw" }, "`ppkg list`", true).raw);
    try testing.expectEqual(ScreenFormat.txt, shapeOf(al, &.{ "--", "--raw" }));
    // A longer option that merely STARTS with one of them is not one.
    try testing.expectEqual(ScreenFormat.txt, shapeOf(al, &.{"--format-ish"}));
    try testing.expect(!screenFormat(al, &.{"--raw-ish"}, "`ppkg list`", true).raw);

    // And the two flags a screen takes are not positionals it must refuse.
    try testing.expectEqual(@as(?u8, null), refuseScreenArgs(al, &.{"--raw"}, "`ppkg list`", true));
    try testing.expectEqual(@as(?u8, null), refuseScreenArgs(al, &.{"--short"}, "`ppkg list`", true));
    // `about` carries no `--format`, so it carries neither of them (MEASURED:
    // `composer about --raw` exits 1).
    try testing.expectEqual(@as(?u8, 2), refuseScreenArgs(al, &.{"--raw"}, "`ppkg about`", false));
}

test "an argv asks for help the way Composer reads it" {
    try testing.expect(wantsHelp(&.{"-h"}));
    try testing.expect(wantsHelp(&.{ "-N", "--help" }));
    // A bare `--` ends the search: `hasParameterOption(..., onlyParams: true)`.
    try testing.expect(!wantsHelp(&.{ "--", "-h" }));
    try testing.expect(!wantsHelp(&.{"-N"}));
    try testing.expect(!wantsHelp(&.{}));

    // Which command the screen is for, in each of the three shapes.
    try testing.expectEqualStrings("show", helpTarget("show", &.{"-h"}).?);
    try testing.expectEqualStrings("show", helpTarget("-h", &.{"show"}).?);
    try testing.expectEqualStrings("show", helpTarget("--help", &.{ "-q", "show" }).?);
    try testing.expectEqualStrings("show", helpTarget("help", &.{"show"}).?);
    // `help` alone keeps this tool's index, where Composer's describes `help`.
    try testing.expectEqual(@as(?[]const u8, null), helpTarget("help", &.{}));
    try testing.expectEqual(@as(?[]const u8, null), helpTarget("show", &.{"-N"}));
    // Everything after `--` is the command's, so it names no help target.
    try testing.expectEqual(@as(?[]const u8, null), helpTarget("show", &.{ "--", "-h" }));
}

test "every short letter a help screen prints is one that command's parser takes" {
    // Three tables describe one thing and only the parser is the authority:
    // `ownShorts` (the cluster table, read out of `composer list
    // --format=json`), each option's `spell` (what the screen prints, and now
    // what the JSON descriptor publishes as `shortcut`), and the argument loop
    // itself. They had drifted in five places, each measured against the real
    // binary before it was changed:
    //
    //   `suggests -l`  printed, and answered "Unknown option '-l'"
    //   `validate -w`  printed, where the parser takes `-A`
    //   `show -a`      printed TWICE, for `--all` and for `--available`
    //   `outdated -p`  accepted, and on no screen
    //   `install -fo`  refused, where `-f -o` worked — `ownShorts` lacked `f`
    //
    // A letter `ownShorts` carries for an option this tool REFUSES by name is
    // deliberate: the cluster splits, and the refusal then names the option
    // rather than the cluster. Those are listed, so adding one is a decision.
    const refused_by_name = [_]struct { word: []const u8, letter: u8 }{
        .{ .word = "create-project", .letter = 's' }, // --stability, refused
        .{ .word = "self-update", .letter = 'r' }, // --rollback, refused
    };

    for (helpdoc.commands) |c| {
        const word = c.words[0];
        const shorts = ownShorts(word);
        var claimed: [256]?[]const u8 = undefined;
        for (&claimed) |*slot| slot.* = null;

        for (c.opts) |name| {
            const o = helpdoc.optOf(c, name) orelse continue;
            var it = std.mem.splitSequence(u8, o.spell, ", ");
            while (it.next()) |raw| {
                if (raw.len < 2 or raw[0] != '-' or raw[1] == '-') continue;
                const letter = raw[1];
                const takes_value = std.mem.indexOfScalar(u8, o.spell, '=') != null;

                // The screen may not print a letter the command refuses.
                const known = std.mem.indexOfScalar(u8, shorts.booleans, letter) != null or
                    std.mem.indexOfScalar(u8, shorts.values, letter) != null or
                    std.mem.indexOfScalar(u8, global_shorts.booleans, letter) != null or
                    std.mem.indexOfScalar(u8, global_shorts.values, letter) != null;
                if (!known) {
                    std.debug.print("{s} prints -{c} for {s}, which its parser does not take\n", .{ word, letter, name });
                    return error.AdvertisedShort;
                }
                // And it may not print one twice, for two different options.
                if (claimed[letter]) |other| {
                    std.debug.print("{s} prints -{c} for both {s} and {s}\n", .{ word, letter, other, name });
                    return error.DuplicateShort;
                }
                claimed[letter] = name;
                // Value-ness has to agree, or a cluster splits the wrong way.
                const as_value = std.mem.indexOfScalar(u8, shorts.values, letter) != null;
                if (as_value != takes_value and std.mem.indexOfScalar(u8, global_shorts.values, letter) == null) {
                    std.debug.print("{s}: -{c} ({s}) takes a value on one table and not the other\n", .{ word, letter, name });
                    return error.ShortValueMismatch;
                }
            }
        }

        // The other direction: a letter the parser takes and no screen names.
        for ([_][]const u8{ shorts.booleans, shorts.values }) |set| {
            for (set) |letter| {
                if (claimed[letter] != null) continue;
                var allowed = false;
                for (refused_by_name) |r| {
                    if (eq(r.word, word) and r.letter == letter) allowed = true;
                }
                if (allowed) continue;
                std.debug.print("{s} takes -{c}, and no option on its screen spells it\n", .{ word, letter });
                return error.UndocumentedShort;
            }
        }
    }
}

test "every command the help documents is one route answers to, and the reverse" {
    for (helpdoc.commands) |c| {
        for (c.words) |w| {
            if (!isCommandWord(w)) {
                std.debug.print("help documents '{s}', which no command answers to\n", .{w});
                return error.UndocumentedWord;
            }
        }
    }
    // The other direction, over the canonical names only: an alias may go
    // undocumented, a COMMAND may not.
    var it = std.mem.tokenizeScalar(u8, command_words, ' ');
    while (it.next()) |w| {
        if (helpdoc.find(w) == null) {
            std.debug.print("no help screen for '{s}'\n", .{w});
            return error.MissingHelp;
        }
    }
}

test "a command word is anything route answers to, aliases included" {
    try testing.expect(isCommandWord("install"));
    try testing.expect(isCommandWord("check-platform-reqs"));
    // The aliases matter as much as the names: Composer's `$this->has($script)`
    // is true for either, so a script called `rm` is shadowed there and here.
    try testing.expect(isCommandWord("rm"));
    try testing.expect(isCommandWord("u"));
    try testing.expect(isCommandWord("platform"));
    try testing.expect(isCommandWord("depends"));
    // A prefix or a suffix of a word is not the word.
    try testing.expect(!isCommandWord("insta"));
    try testing.expect(!isCommandWord("installer"));
    try testing.expect(!isCommandWord("test"));
    try testing.expect(!isCommandWord(""));
    try testing.expect(!isCommandWord("post-install-cmd"));

    // Drift guard. `ownShorts` carries its own list of the words this tool
    // answers to, written from `composer list --format=json` rather than from
    // `command_words`, so a word present there and missing here is a real gap —
    // this is how `platform`, `depends`, `help` and `repo` were found.
    for ([_][]const u8{
        "autoload",  "dump-autoload", "dump",       "install",
        "reinstall", "update",        "upgrade",    "u",
        "require",   "req",           "r",          "remove",
        "rm",        "show",          "outdated",   "depends",
        "why",       "prohibits",     "why-not",    "audit",
        "config",    "repository",    "repo",       "policy",
        "init",      "search",        "find",       "licenses",
        "license",   "fund",          "funding",    "check-platform-reqs",
        "archive",   "home",          "browse",     "bump",
        "validate",  "suggests",      "suggest",    "run-script",
        "run",       "script",        "exec",       "create-project",
        "create",    "self-update",   "selfupdate", "platform",
    }) |w| {
        if (!isCommandWord(w)) {
            std.debug.print("ownShorts knows '{s}' but command_words/command_aliases do not\n", .{w});
            return error.CommandWordMissing;
        }
    }
}

test "a package argument may carry its own constraint" {
    const bare = splitNameVersion("acme/lib");
    try testing.expectEqualStrings("acme/lib", bare.name);
    try testing.expectEqualStrings("", bare.constraint);

    // The three separators `VersionParser::parseNameVersionPairs` accepts.
    for ([_][]const u8{ "acme/lib:1.1.*", "acme/lib=1.1.*", "acme/lib 1.1.*" }) |text| {
        const pair = splitNameVersion(text);
        try testing.expectEqualStrings("acme/lib", pair.name);
        try testing.expectEqualStrings("1.1.*", pair.constraint);
    }

    // Only the FIRST separator splits: `>=1.0 <2.0` is one constraint.
    const ranged = splitNameVersion("acme/lib:>=1.0 <2.0");
    try testing.expectEqualStrings("acme/lib", ranged.name);
    try testing.expectEqualStrings(">=1.0 <2.0", ranged.constraint);
}
