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
fn takeIgnorePlatform(
    allocator: std.mem.Allocator,
    a: []const u8,
    names: *std.ArrayList([]const u8),
    all: *bool,
) !bool {
    if (eq(a, "--ignore-platform-reqs")) {
        all.* = true;
        return true;
    }
    if (std.mem.startsWith(u8, a, "--ignore-platform-req=")) {
        try names.append(allocator, a["--ignore-platform-req=".len..]);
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
    const lead = leadingGlobals(args);
    if (lead == args.len) {
        usage();
        return 0;
    }
    const sub = args[lead];
    const rest = if (lead == 0) args[1..] else try std.mem.concat(allocator, []const u8, &.{ args[0..lead], args[lead + 1 ..] });

    // Composer's spelling. Undecorated on stdout, because what reads it is
    // usually a script comparing versions, not a person.
    if (eq(sub, "--version") or eq(sub, "-V")) {
        report.raw(try std.fmt.allocPrint(allocator, "{s} {s}", .{
            host.program,
            if (host.version.len > 0) host.version else "unknown",
        }));
        return 0;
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
        return try simpleCmd(allocator, io, env, rest, .suggests);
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
        // Composer's `list` is the COMMAND index, not the package list. It
        // used to alias `show` here, which meant the one command a newcomer
        // types to find out what exists answered a different question.
        usage();
        return 0;
    }
    if (eq(sub, "show")) {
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
        usage();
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
        } else if (std.mem.startsWith(u8, a, "--apcu-prefix=")) {
            apcu = true;
            apcu_prefix = a["--apcu-prefix=".len..];
        } else if (std.mem.startsWith(u8, a, "--apcu-autoloader-prefix=")) {
            apcu = true;
            apcu_prefix = a["--apcu-autoloader-prefix=".len..];
        } else if (eq(a, "--strict-psr")) {
            strict_psr = true;
        } else if (eq(a, "--check") or eq(a, "--dry-run")) {
            // Generate and COMPARE rather than write. This is how the generator
            // is held to its claim of Composer parity: run Composer, run this,
            // and a clean --check is the evidence.
            check = true;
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
    if (strict_psr and !(optimize or cfg.optimizeAutoloader() or cfg.classmapAuthoritative())) {
        report.warn("--strict-psr (or config.strict-psr-autoloader) without -o: composer refuses this combination (\"--strict-psr mode only works with optimized autoloader\") and exits 1. This package runs the check anyway, so the same command passes here and fails under composer. Add -o or -a, or set config.optimize-autoloader.");
    }

    const started = std.Io.Timestamp.now(io, .awake);
    const plan = try autoload.plan(allocator, io, lay, root, installed, .{
        .dev = dev orelse lastInstallWasDev(allocator, io, vendor_dir),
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

    try autoload.write(allocator, io, vendor_dir, plan);

    // The loader itself, regenerated with this dump's shape. `dump-autoload`
    // writes it in Composer too — the two files name the same suffix, so one
    // regenerated without the other leaves autoload.php calling a class that
    // no longer exists.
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

    report.blank();
    report.ok("Autoloader regenerated.");
    report.outro(try std.fmt.allocPrint(allocator, "{d}ms  ·  no network", .{elapsed_ms}));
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
            } else if (eq(a, "--no-check-all") or eq(a, "--no-check-version")) {
                // Switch off checks that ppkg does not run in the first place;
                // the output says so on every run, so nothing is hidden here.
            } else if (eq(a, "-A") or eq(a, "--with-dependencies")) {
                report.err("validate -A is not implemented: ppkg checks the project's own manifest and lock. Run `composer validate` inside each dependency.");
                return 2;
            } else {
                report.err(try std.fmt.allocPrint(allocator, "Unknown option '{s}'.", .{a}));
                return 2;
            }
            continue;
        }
        // A file argument is Composer's `[<file>]`. ppkg validates a project
        // directory, so a file is refused rather than the directory beside it
        // being checked in its place.
        if (util.fileExists(io, a) and !util.dirExists(std.Io.Dir.cwd(), io, a)) {
            report.err(try std.fmt.allocPrint(allocator, "validate takes a project directory, not a file: '{s}'.", .{a}));
            return 2;
        }
        target = a;
    }

    const root_dir = try util.absPath(allocator, env, target);
    return inspect.validate(allocator, io, env, root_dir, opts);
}

fn outdatedCmd(allocator: std.mem.Allocator, io: Io, env: *EnvMap, args: []const []const u8) !u8 {
    var target: []const u8 = ".";
    var opts: inspect.OutdatedOptions = .{};
    var ignores: std.ArrayList([]const u8) = .empty;
    var format: []const u8 = "text";
    var refused: ?[]const u8 = null;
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
        } else if (eq(base, "-A") or eq(base, "--sort-by-age") or eq(base, "--ignore-platform-req") or eq(base, "--ignore-platform-reqs")) {
            if (refused == null) refused = base;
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
        const secs = ppkg.policy.parseDurationText(text) catch null;
        if (secs == null) {
            report.err(try std.fmt.allocPrint(
                allocator,
                "Invalid --cooldown-period value \"{s}\", use an integer number of seconds or a duration like \"7 days\".",
                .{text},
            ));
            return 1;
        }
        opts.cooldown_seconds = secs.?;
    }
    if (refused) |flag| {
        report.err(try std.fmt.allocPrint(
            allocator,
            "`outdated {s}` is not implemented in ppkg yet. It is refused, not ignored, because the answer it would give would differ.",
            .{flag},
        ));
        return 2;
    }
    opts.ignore = ignores.items;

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
    var refused: ?[]const u8 = null;
    var only_positional = false;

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
        } else if (showRefusal(base)) {
            if (refused == null) refused = base;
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
    if (!eq(format, "text") and !eq(format, "json")) {
        report.err(try std.fmt.allocPrint(allocator, "Unsupported format \"{s}\". See help for supported formats.", .{format}));
        return 1;
    }
    opts.json = eq(format, "json");

    if (opts.direct and refused != null and
        (eq(refused.?, "--all") or eq(refused.?, "-a") or eq(refused.?, "--available") or eq(refused.?, "-p") or eq(refused.?, "--platform")))
    {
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
        if (installed_flag or opts.scope.locked or refused != null) {
            report.err("`show --self` is implemented only as `show --self --name-only` in ppkg; combine it with neither --installed, --locked nor the refused switches.");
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

    if (refused) |flag| {
        report.err(try std.fmt.allocPrint(
            allocator,
            "`show {s}` is not implemented in ppkg yet. It is refused, not ignored, because the answer it would give would differ.",
            .{flag},
        ));
        return 2;
    }

    const root_dir = try util.absPath(allocator, env, target);
    return inspect.show(allocator, io, env, root_dir, package, version, opts) catch |e| {
        switch (e) {
            error.NoInstalledJson => report.err("No vendor/composer/installed.json — nothing is installed here yet."),
            error.MalformedInstalled => report.err("vendor/composer/installed.json could not be parsed."),
            else => return reportLocked(allocator, env, e),
        }
        return 1;
    };
}

/// The `show` switches ppkg does not implement yet. Returns true for a switch
/// that must be refused, so it is never accepted and then ignored.
fn showRefusal(base: []const u8) bool {
    const refused = [_][]const u8{
        "--all",        "-a",                    "--available",            "-p",            "--platform",
        "-t",           "--tree",                "-l",                     "--latest",      "-o",
        "--outdated",   "--ignore",              "-M",                     "--major-only",  "-m",
        "--minor-only", "--patch-only",          "-A",                     "--sort-by-age", "--cooldown-period",
        "--strict",     "--ignore-platform-req", "--ignore-platform-reqs",
    };
    for (refused) |r| if (eq(base, r)) return true;
    return false;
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

    for (args) |a| {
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

    return switch (which) {
        .why => inspect.why(allocator, io, env, root_dir, subject, scope),
        .licenses => inspect.licenses(allocator, io, env, root_dir, scope),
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
        } else if (std.mem.startsWith(u8, a, "--prefer-install=")) {
            const v = a["--prefer-install=".len..];
            opts.prefer = if (eq(v, "source")) .source else if (eq(v, "dist")) .dist else if (eq(v, "auto")) .auto else {
                report.err("--prefer-install takes source, dist or auto.");
                return 2;
            };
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
        } else if (try takeIgnorePlatform(allocator, a, &ignore_names, &ignore_all)) {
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
        } else if (eq(a, "--no-blocking") or eq(a, "--no-security-blocking")) {
            // The two switches Composer's `install` defines. `--no-cooldown`
            // is not one of them: install never reads the cooldown, so it is
            // refused as an unknown option like any other.
            opts.policy.no_blocking = true;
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
    const started = std.Io.Timestamp.now(io, .awake);
    const lname = try ppkg.rootfile.lockName(allocator, env);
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

    report.item("installed", try std.fmt.allocPrint(allocator, "{d}", .{summary.installed}));
    if (summary.linked > 0) report.item("linked", try std.fmt.allocPrint(allocator, "{d}  (path repositories)", .{summary.linked}));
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
    report.ok(try std.fmt.allocPrint(allocator, "{s}/ is up to date.", .{summary.vendor_label}));
    report.outro(try std.fmt.allocPrint(allocator, "{d}ms", .{elapsed_ms}));
    return 0;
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

fn usage() void {
    report.intro("ppkg");
    report.section("Commands");
    report.item("ppkg install [path]", "build vendor/ from composer.lock — no resolution");
    report.item("ppkg autoload [path]", "regenerate vendor/composer/autoload_*.php — no network");
    report.item("ppkg resolve [path]", "resolve composer.json against packagist (--check diffs the lock)");
    report.item("ppkg outdated [path]", "compare installed versions against packagist");
    report.item("ppkg show [name]", "list installed packages");
    report.item("ppkg why <pkg>", "which installed packages require it");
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
    if (host.extension) |ext| for (ext.usage) |row| report.item(row[0], row[1]);
    report.section("Manifest");
    report.item("ppkg init", "write a new composer.json, asking as composer init does");
    report.item("ppkg config <key> [val]", "read or write one composer.json key (--list, --unset)");
    report.item("ppkg repository <action>", "list/add/remove/set-url/get-url/enable/disable");
    report.item("ppkg policy add-source", "record a dependency-policy source (NOT enforced)");
    report.item("ppkg bump", "raise each constraint to the version the lock pins");
    report.section("Reports");
    report.item("ppkg audit", "security advisories against the locked versions");
    report.item("ppkg search <terms>", "look a package up on packagist");
    report.item("ppkg status", "which installed packages differ from the lock");
    report.item("ppkg suggests", "optional companions that are not installed");
    report.item("ppkg fund", "how to support the installed packages");
    report.item("ppkg home <pkg>", "print a package's homepage url");
    report.item("ppkg prohibits <pkg> <v>", "what stands in the way of that version");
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
    report.item("--ansi, --no-ansi", "force colour on or off");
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
    report.item("--ignore-platform-reqs", "install/update: do not enforce php/ext-* (also `=name`, `=php+`)");
    report.item("--no-autoloader", "install: place packages, generate nothing");
    report.item("--download-only", "install: fill the cache and stop");
    report.item("--no-progress", "install: drop the per-package lines, keep the summary");
    report.item("-w / -W", "update/require: also move dependencies / all dependencies");
    report.item("--prefer-lowest, --prefer-stable", "update: take the floor, or prefer stable releases");
    report.item("--lock", "update: rewrite the lock without moving any version");
    report.item("--root-reqs", "update: restrict the update to direct requirements");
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

    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (eq(a, "--php") and i + 1 < args.len) {
            i += 1;
            php_bin = args[i];
        } else if (std.mem.startsWith(u8, a, "--php=")) {
            php_bin = a["--php=".len..];
        } else if (try takeIgnorePlatform(allocator, a, &ignore_names, &ignore_all)) {
            // recorded above
        } else if (std.mem.startsWith(u8, a, "-")) {
            report.err(try std.fmt.allocPrint(allocator, "Unknown option '{s}'.", .{a}));
            return 2;
        } else {
            target = a;
        }
    }
    const ignore: ppkg.platform.Ignore = .{ .all = ignore_all, .names = ignore_names.items };

    const root_dir = try util.absPath(allocator, env, target);
    return inspect.checkPlatformReqs(allocator, io, env, root_dir, php_bin, ignore);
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
    var ignore_names: std.ArrayList([]const u8) = .empty;
    var ignore_all = false;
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
        } else if (try takeIgnorePlatform(allocator, a, &ignore_names, &ignore_all)) {
            // recorded below
        } else if (std.mem.startsWith(u8, a, "--with=")) {
            // `--with vendor/name:^2.0` — a temporary constraint for this run.
            // Recorded as a package to move; the constraint itself needs a
            // manifest edit, which is `require`, so it is refused rather than
            // silently ignored.
            report.err("--with is not implemented: it changes a constraint for one run only. Use `ppkg require` to state the constraint, or edit composer.json.");
            return 2;
        } else if (std.mem.startsWith(u8, a, "-")) {
            report.err(try std.fmt.allocPrint(allocator, "Unknown option '{s}'.", .{a}));
            return 2;
        } else if (std.mem.indexOfScalar(u8, a, '/') != null and !eq(a, ".") and !std.mem.startsWith(u8, a, "./") and !std.mem.startsWith(u8, a, "/")) {
            // A PACKAGE, not a path. `vendor/name` is the shape Composer takes
            // here, and a directory argument was this command's own extension
            // — so the two are told apart rather than one of them silently
            // winning. A real directory is still reachable as `./vendor/name`
            // or by `-d`, both of which are excluded above.
            try only.append(allocator, a);
        } else {
            target = a;
        }
    }
    opts.scripts = scriptOptions(env, no_scripts);
    opts.only = try only.toOwnedSlice(allocator);
    opts.ignore_platform = .{ .all = ignore_all, .names = ignore_names.items };
    if (g.no_cache) ppkg.fetch.bypass_cache = true;

    if (opts.only.len > 0 and opts.lock_only) {
        report.err("--lock moves nothing, so naming packages to update contradicts it.");
        return 2;
    }
    const root_dir = try util.absPath(allocator, env, targetDir(g, target));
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

    const code = try resolver.command(allocator, io, env, root_dir, opts);
    if (code != 0 or opts.dry_run or !opts.write) return code;

    // Composer's `update` installs what it just resolved. Skipping that leaves
    // a lock the tree does not match — every later command then reports a
    // vendor directory that is out of date, which is a state nobody asked for.
    if (no_install) return 0;

    const install_opts: installer.Options = .{
        .dev = opts.dev,
        .scripts = opts.scripts,
        .ignore_unsupported = opts.ignore_unsupported,
        .ignore_platform = opts.ignore_platform,
        // `update` is the other command Composer enforces the strict check in.
        .enforce_strict_psr = true,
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
    return summary.exit_code;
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
fn simpleCmd(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    args: []const []const u8,
    which: enum { status, suggests, fund, clear_cache },
) !u8 {
    var target: []const u8 = ".";
    // `--no-scripts` is one of Composer's APPLICATION options, so it is accepted
    // on every command, `status` included — MEASURED: `composer status
    // --no-scripts` exits 0, while this command used to answer "Unknown option"
    // and exit 2. It is parsed here rather than added to `Global`, because four
    // commands already parse it themselves; making it global would shadow those
    // and silently stop their `--no-scripts` from disabling anything.
    var no_scripts = false;
    for (args) |a| {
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

    report.intro(switch (which) {
        .status => "ppkg status",
        .suggests => "ppkg suggests",
        .fund => "ppkg fund",
        .clear_cache => "ppkg clear-cache",
    });

    return switch (which) {
        // `statusWithScripts`, so `pre-status-cmd` and `post-status-cmd` actually
        // run. Declared-and-never-raised is the failure R3 names.
        .status => ppkg.maintain.statusWithScripts(allocator, io, env, root_dir, scriptOptions(env, no_scripts)),
        .suggests => inspect.suggests(allocator, io, env, root_dir),
        .fund => inspect.fund(allocator, io, env, root_dir),
        .clear_cache => ppkg.maintain.clearCache(allocator, io, env, root_dir),
    } catch |e| reportRead(allocator, e);
}

/// The reports that take a package name.
fn targetCmd(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    args: []const []const u8,
    which: enum { home, prohibits },
) !u8 {
    var target: []const u8 = ".";
    var positional: std.ArrayList([]const u8) = .empty;
    var locked = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if ((eq(a, "-d") or eq(a, "--working-dir")) and i + 1 < args.len) {
            i += 1;
            target = args[i];
        } else if (eq(a, "--locked") and which == .prohibits) {
            locked = true;
        } else if (std.mem.startsWith(u8, a, "-")) {
            report.err(try std.fmt.allocPrint(allocator, "Unknown option '{s}'.", .{a}));
            return 2;
        } else {
            try positional.append(allocator, a);
        }
    }

    const root_dir = try util.absPath(allocator, env, target);
    switch (which) {
        .home => {
            if (positional.items.len < 1) {
                report.err("Usage: `ppkg home <package>`");
                return 2;
            }
            return inspect.home(allocator, io, env, root_dir, positional.items[0]) catch |e| reportRead(allocator, e);
        },
        .prohibits => {
            if (positional.items.len < 2) {
                report.err("Usage: `ppkg prohibits <package> <version>`");
                return 2;
            }
            report.intro("ppkg prohibits");
            return inspect.prohibits(
                allocator,
                io,
                env,
                root_dir,
                positional.items[0],
                positional.items[1],
                .{ .locked = locked },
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
    var positional: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (eq(a, "--append")) {
            placement = .append;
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
    const action: []const u8 = if (positional.items.len > 0) positional.items[0] else "list";
    const rest = if (positional.items.len > 1) positional.items[1..] else &[_][]const u8{};

    report.intro("ppkg repository");

    if (eq(action, "list")) {
        const entries = ppkg.repository.list(allocator, io, env, root_dir) catch |e| return reportRepo(allocator, env, e);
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
            env,
            root_dir,
            rest[0],
            rest[1],
            if (rest.len > 2) rest[2] else null,
            placement,
        ) catch |e| return reportRepo(allocator, env, e);
        report.ok(try std.fmt.allocPrint(allocator, "{s} added.", .{rest[0]}));
        report.outro(try std.fmt.allocPrint(allocator, "{s} written", .{ppkg.rootfile.manifestName(env)}));
        return 0;
    }

    if (eq(action, "remove")) {
        if (rest.len < 1) {
            report.err("Which repository? `repository remove <name>`.");
            return 2;
        }
        ppkg.repository.remove(allocator, io, env, root_dir, rest[0]) catch |e| return reportRepo(allocator, env, e);
        report.ok(try std.fmt.allocPrint(allocator, "{s} removed.", .{rest[0]}));
        report.outro(try std.fmt.allocPrint(allocator, "{s} written", .{ppkg.rootfile.manifestName(env)}));
        return 0;
    }

    if (eq(action, "get-url")) {
        if (rest.len < 1) {
            report.err("Which repository? `repository get-url <name>`.");
            return 2;
        }
        const url = ppkg.repository.urlOf(allocator, io, env, root_dir, rest[0]) catch |e| return reportRepo(allocator, env, e);
        report.raw(url);
        return 0;
    }

    if (eq(action, "set-url")) {
        if (rest.len < 2) {
            report.err("Usage: repository set-url <name> <url>.");
            return 2;
        }
        ppkg.repository.setUrl(allocator, io, env, root_dir, rest[0], rest[1]) catch |e| return reportRepo(allocator, env, e);
        report.ok(try std.fmt.allocPrint(allocator, "{s} now points at {s}.", .{ rest[0], rest[1] }));
        report.outro(try std.fmt.allocPrint(allocator, "{s} written", .{ppkg.rootfile.manifestName(env)}));
        return 0;
    }

    if (eq(action, "enable") or eq(action, "disable")) {
        if (rest.len < 1) {
            report.err(try std.fmt.allocPrint(allocator, "Which repository? `repository {s} <name>`.", .{action}));
            return 2;
        }
        const on = eq(action, "enable");
        ppkg.repository.setEnabled(allocator, io, env, root_dir, rest[0], on) catch |e| return reportRepo(allocator, env, e);
        report.ok(try std.fmt.allocPrint(
            allocator,
            "{s} {s}.",
            .{ rest[0], if (on) "enabled" else "disabled" },
        ));
        report.outro(try std.fmt.allocPrint(allocator, "{s} written", .{ppkg.rootfile.manifestName(env)}));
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
    "run-script search self-update show status suggests update validate why";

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
        } else if (eq(a, "--json")) {
            flags.json = true;
        } else if (eq(a, "--merge")) {
            flags.merge = true;
        } else if (eq(a, "--absolute")) {
            flags.absolute = true;
        } else if (eq(a, "--source")) {
            flags.source = true;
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
    const t = (try ppkg.config.targetFor(allocator, env, root_dir, global)) orelse return 1;

    if (do_list or positional.items.len == 0) {
        report.intro("ppkg config");
        return ppkg.config.list(allocator, io, t, flags);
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
fn searchCmd(allocator: std.mem.Allocator, io: Io, env: *EnvMap, args: []const []const u8) !u8 {
    _ = env;
    var limit: usize = 15;
    var terms: std.ArrayList([]const u8) = .empty;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if ((eq(a, "--limit") or eq(a, "-n")) and i + 1 < args.len) {
            i += 1;
            limit = std.fmt.parseInt(usize, args[i], 10) catch 15;
        } else if (std.mem.startsWith(u8, a, "-")) {
            report.err(try std.fmt.allocPrint(allocator, "Unknown option '{s}'.", .{a}));
            return 2;
        } else {
            try terms.append(allocator, a);
        }
    }

    if (terms.items.len == 0) {
        report.err("Usage: `ppkg search <terms…>`");
        return 2;
    }

    const query = try std.mem.join(allocator, " ", terms.items);
    report.intro("ppkg search");
    return ppkg.advisory.search(allocator, io, query, limit, ppkg.advisory.default_repo);
}

/// `ppkg bump [path]`
fn bumpCmd(allocator: std.mem.Allocator, io: Io, env: *EnvMap, args: []const []const u8) !u8 {
    var target: []const u8 = ".";
    var opts: ppkg.maintain.BumpOptions = .{};
    for (args) |a| {
        if (eq(a, "--dry-run")) {
            opts.dry_run = true;
        } else if (eq(a, "--no-dev")) {
            opts.dev = false;
        } else if (std.mem.startsWith(u8, a, "-")) {
            report.err(try std.fmt.allocPrint(allocator, "Unknown option '{s}'.", .{a}));
            return 2;
        } else {
            target = a;
        }
    }
    const root_dir = try util.absPath(allocator, env, target);
    report.intro("ppkg bump");
    return ppkg.maintain.bump(allocator, io, env, root_dir, opts);
}

/// `ppkg reinstall <pkg>…`
fn reinstallCmd(allocator: std.mem.Allocator, io: Io, env: *EnvMap, args: []const []const u8) !u8 {
    var target: []const u8 = ".";
    var names: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if ((eq(a, "-d") or eq(a, "--working-dir")) and i + 1 < args.len) {
            i += 1;
            target = args[i];
        } else if (std.mem.startsWith(u8, a, "-")) {
            report.err(try std.fmt.allocPrint(allocator, "Unknown option '{s}'.", .{a}));
            return 2;
        } else {
            try names.append(allocator, a);
        }
    }
    const root_dir = try util.absPath(allocator, env, target);
    report.intro("ppkg reinstall");
    return ppkg.maintain.reinstall(allocator, io, env, root_dir, names.items);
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

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (eq(a, "--list") or eq(a, "-l")) {
            list = true;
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
    return ppkg.scripts.runNamed(
        allocator,
        io,
        env,
        lay,
        name.?,
        scriptOptions(env, false),
    );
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

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (eq(a, "--dev") or eq(a, "--dev-only")) {
            opts.dev = true;
        } else if (eq(a, "--fixed")) {
            opts.fixed = true;
        } else if (eq(a, "-W") or eq(a, "--with-all-dependencies")) {
            opts.with_all_dependencies = true;
        } else if (eq(a, "-w") or eq(a, "--with-dependencies")) {
            opts.with_dependencies = true;
        } else if (eq(a, "--update-no-dev")) {
            opts.update_no_dev = true;
        } else if (eq(a, "--prefer-lowest")) {
            opts.prefer_lowest = true;
        } else if (eq(a, "--prefer-stable")) {
            opts.prefer_stable = true;
        } else if (try takeIgnorePlatform(allocator, a, &ignore_names, &ignore_all)) {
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
        } else if (std.mem.startsWith(u8, a, "-")) {
            report.err(try std.fmt.allocPrint(allocator, "Unknown option '{s}'.", .{a}));
            return 2;
        } else {
            try names.append(allocator, a);
        }
    }

    opts.scripts = scriptOptions(env, no_scripts);
    opts.no_plugins = g.no_plugins;
    opts.ignore_platform = .{ .all = ignore_all, .names = ignore_names.items };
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

test "every show switch is either parsed or refused by name, never accepted and dropped" {
    // A refused switch is one ppkg does not implement. The list must name the
    // switches Composer's `show` has that change the answer, and must not name
    // one this file implements.
    try testing.expect(showRefusal("--latest"));
    try testing.expect(showRefusal("-l"));
    try testing.expect(showRefusal("--outdated"));
    try testing.expect(showRefusal("--major-only"));
    try testing.expect(showRefusal("--tree"));
    try testing.expect(!showRefusal("--name-only"));
    try testing.expect(!showRefusal("-N"));
    try testing.expect(!showRefusal("--direct"));
    try testing.expect(!showRefusal("--format"));
    try testing.expect(!showRefusal("--locked"));
}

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
