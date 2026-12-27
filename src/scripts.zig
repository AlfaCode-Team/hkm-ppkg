//! `scripts` — running the commands a project declares for install events.
//!
//! ## The safety property, stated first
//!
//! **Only the ROOT package's `scripts` are ever run.** A dependency's scripts
//! are read for reporting and never executed. This is Composer's rule too, and
//! it is the whole reason running scripts is defensible: the commands executed
//! are the ones written in the manifest sitting in front of the person who
//! typed the command, not something that arrived in a tarball from the network.
//!
//! Everything else here is downstream of that. `--no-scripts` (or
//! `HKM_PPKG_NO_SCRIPTS=1`) turns it off, and `hkm ppkg compat` still lists what
//! a project declares, so a project can be inspected before it is run.
//!
//! Running them by DEFAULT is the deliberate choice, and it is the safer of the
//! two. A project whose `post-install-cmd` clears a compiled container, writes
//! a `.env`, or builds an asset manifest is not complete without it; an
//! installer that silently skips that step produces a vendor tree that looks
//! finished and an application that is subtly broken, with nothing in the
//! output to explain it.
//!
//! ## What a script entry may be
//!
//! | Written | Meaning |
//! |---|---|
//! | `"phpunit"` | a shell command, with the bin directory on `PATH` |
//! | `"@test"` | another script in the same block |
//! | `"@php bin/console x"` | the PHP binary, whichever one is running this |
//! | `"@composer dump-autoload"` | this tool, so a project does not need Composer |
//! | `"@putenv X=1"` | set a variable for the REST of this event, and nothing else |
//! | `"Acme\\Hooks::afterInstall"` | a static PHP method, called with the autoloader loaded |
//!
//! An entry may also be a LIST of any of the above, run in order, stopping at
//! the first failure — because a script that continues past a failed step
//! reports success for work it did not do.
//!
//! ## The shell is a parameter, not this machine
//!
//! Composer hands a string command to `ProcessExecutor`, which hands it to
//! Symfony's `Process::fromShellCommandline`. On Unix that is `/bin/sh -c`; on
//! Windows `Process::prepareWindowsCommandLine` builds
//! `<ComSpec> /V:ON /E:ON /D /C (<command>)` with every newline replaced by a
//! space. `Shell` carries that choice as a value so both branches can be
//! asserted from either platform — the same reason `bin.zig` takes its host as
//! an argument.
//!
//! Two Windows details come from `EventDispatcher` rather than from the
//! executor, and both are here: the first whitespace-delimited token of a
//! command has its `/` turned into `\\` (because `cmd.exe` reads a leading
//! `/x` as a switch), and `PATH` is assembled with `;`.
//!
//! **The one thing that cannot be done from this toolchain.** Composer passes
//! the whole `cmd.exe` line to `proc_open` as a STRING, so the quotes in it are
//! read by `cmd.exe` itself. `std.process.spawn` takes an argv list and
//! serialises it with the `CommandLineToArgvW` rules, which escape a `"` as
//! `\\"` — a spelling `cmd.exe` does not understand. There is no way to hand it
//! a raw command line in this Zig version, so a command containing a double
//! quote is REFUSED on Windows, by name, rather than run in a form that would
//! quietly mean something else.

const std = @import("std");
const rootfile = @import("rootfile.zig");
const layout = @import("layout.zig");
const util = @import("util.zig");
const prompt = @import("report.zig");

const Io = std.Io;
const Dir = std.Io.Dir;
const EnvMap = std.process.Environ.Map;

pub const Error = error{ ScriptFailed, SpawnFailed };

/// Which program a string command is handed to.
///
/// Named for the shell rather than the platform, because the choice is about
/// the command line and not about the host: PHP running under WSL is a Linux
/// process spawning `/bin/sh`, so WSL is `posix` here while it is a Windows
/// host in `bin.zig`.
pub const Shell = enum {
    posix,
    cmd,

    /// This machine's.
    pub const native: Shell = if (@import("builtin").os.tag == .windows) .cmd else .posix;

    /// `PATH`'s separator. One character, and the only thing standing between
    /// a project's own `vendor/bin/phpunit` and the one installed globally.
    pub fn pathSeparator(self: Shell) u8 {
        return switch (self) {
            .posix => ':',
            .cmd => ';',
        };
    }
};

/// The install-lifecycle events this package can raise.
///
/// Composer defines more, but the rest fire per PACKAGE inside the installer's
/// own loop (`pre-package-install`, `post-package-update`, …) and exist to let
/// plugins intervene in an installation step. Nothing here loads plugins, so
/// raising them would be an event with no possible listener.
pub const Event = enum {
    pre_install_cmd,
    post_install_cmd,
    pre_update_cmd,
    post_update_cmd,
    pre_autoload_dump,
    post_autoload_dump,
    post_create_project_cmd,
    pre_status_cmd,
    post_status_cmd,
    pre_archive_cmd,
    post_archive_cmd,

    pub fn name(self: Event) []const u8 {
        return switch (self) {
            .pre_install_cmd => "pre-install-cmd",
            .post_install_cmd => "post-install-cmd",
            .pre_update_cmd => "pre-update-cmd",
            .post_update_cmd => "post-update-cmd",
            .pre_autoload_dump => "pre-autoload-dump",
            .post_autoload_dump => "post-autoload-dump",
            .post_create_project_cmd => "post-create-project-cmd",
            .pre_status_cmd => "pre-status-cmd",
            .post_status_cmd => "post-status-cmd",
            .pre_archive_cmd => "pre-archive-cmd",
            .post_archive_cmd => "post-archive-cmd",
        };
    }
};

/// Whether `name` is one of Composer's own script EVENTS.
///
/// `Console/Application.php` skips such a name when it registers a script as a
/// command:
///
///     if (!defined('Composer\Script\ScriptEvents::'.str_replace('-', '_', strtoupper($script)))) {
///
/// so `composer post-install-cmd` is "not defined" even though the script is
/// declared, and `composer run-script post-install-cmd` is how it is run by
/// hand. MEASURED: exit 1 for the first, 0 for the second.
///
/// The list is `Script\ScriptEvents`'s twelve constants, which is not the same
/// as `Event` above: `post-root-package-install` is in it because the check is
/// about Composer's constant list, and nothing here raises that event.
pub fn isEventName(name: []const u8) bool {
    const reserved = [_][]const u8{
        "pre-install-cmd",           "post-install-cmd",
        "pre-update-cmd",            "post-update-cmd",
        "pre-status-cmd",            "post-status-cmd",
        "pre-autoload-dump",         "post-autoload-dump",
        "post-root-package-install", "post-create-project-cmd",
        "pre-archive-cmd",           "post-archive-cmd",
    };
    for (reserved) |r| {
        if (std.mem.eql(u8, r, name)) return true;
    }
    return false;
}

/// The script a `scripts-aliases` entry names, for a bare `ppkg <alias>`.
///
/// Verified against Composer 2.11.2 (`Console/Application.php` around line 435,
/// and `Command/ScriptAliasCommand.php`): every script becomes a command, and
/// its aliases become that command's aliases. So `composer t` runs the `test`
/// script when `"scripts-aliases": {"test": ["t"]}`. The same verification
/// shows `composer run-script t` is REFUSED ("Script "t" is not defined in this
/// package"), so `run-script` must not resolve aliases, and `runNamed` does not.
///
/// Returns the script name, or null when no entry lists `alias`.
pub fn aliasTarget(root: std.json.Value, alias: []const u8) ?[]const u8 {
    if (root != .object) return null;
    const block = root.object.get("scripts-aliases") orelse return null;
    if (block != .object) return null;
    var it = block.object.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* != .array) continue;
        for (entry.value_ptr.array.items) |item| {
            if (item == .string and std.mem.eql(u8, item.string, alias)) return entry.key_ptr.*;
        }
    }
    return null;
}

/// Every alias declared for `script`, in declaration order — the other
/// direction of `aliasTarget`. `composer list` prints them before the
/// description, as `aliased  [al|a2] Runs the aliased script …`, so the caller
/// needs them in the order the manifest gives.
pub fn aliasesOf(
    allocator: std.mem.Allocator,
    root: std.json.Value,
    script: []const u8,
) error{OutOfMemory}![]const []const u8 {
    if (root != .object) return &.{};
    const block = root.object.get("scripts-aliases") orelse return &.{};
    if (block != .object) return &.{};
    const v = block.object.get(script) orelse return &.{};
    if (v != .array) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    for (v.array.items) |item| {
        if (item == .string) try out.append(allocator, item.string);
    }
    return out.toOwnedSlice(allocator);
}

/// `scripts-descriptions[script]`, the text Composer shows beside a script in
/// `composer list` and `run-script --list`. Null when none is declared, so the
/// caller can supply Composer's default: `Runs the <script> script as defined
/// in composer.json`.
pub fn descriptionOf(root: std.json.Value, script: []const u8) ?[]const u8 {
    if (root != .object) return null;
    const block = root.object.get("scripts-descriptions") orelse return null;
    if (block != .object) return null;
    const v = block.object.get(script) orelse return null;
    return if (v == .string) v.string else null;
}

pub const Options = struct {
    /// Do not run anything. `--no-scripts`.
    disabled: bool = false,
    /// `COMPOSER_DEV_MODE`, which scripts branch on.
    dev: bool = true,
    /// Set `COMPOSER_DEV_MODE` only when the environment does not already carry
    /// it. This is the autoload-dump path and nothing else:
    ///
    ///     if (!isset($_SERVER['COMPOSER_DEV_MODE'])) {
    ///         Platform::putEnv('COMPOSER_DEV_MODE', $this->devMode ? '1' : '0');
    ///     }
    ///
    /// (AutoloadGenerator.php:200). `install` and `update` go through
    /// `Installer.php:332`, which sets it unconditionally — so the two paths
    /// really do differ, and MEASURED they do: with `COMPOSER_DEV_MODE=3` in
    /// the environment, `composer dump-autoload` hands its scripts `3` and
    /// `composer install` hands them `1`.
    dev_only_if_unset: bool = false,
    /// The PHP binary `@php` and a PHP callable are run with.
    php: []const u8 = "php",
    /// This executable, for `@composer`. Empty means `@composer` cannot run,
    /// which is reported rather than silently skipped.
    self_binary: []const u8 = "",
    /// Print each command before running it.
    verbose: bool = false,
    /// Which shell a string command goes through. Defaults to this machine's;
    /// a test sets it to the other one.
    shell: Shell = Shell.native,
    /// `%ComSpec%`, for `.cmd`. Empty means "ask the environment", which is
    /// what every real caller wants; a test passes a literal.
    comspec: []const u8 = "",
    /// What `run-script <name> a b` typed after the name: appended to every
    /// command the script runs, escaped one argument at a time.
    ///
    /// Composer's `run-script` declares `args` as an `IS_ARRAY` argument and
    /// hands it to `dispatchScript($script, $devMode, $args)`, which puts it on
    /// `Event::getArguments()`; `EventDispatcher::doDispatch` then appends it to
    /// EVERY listener of the event — so a script written as a list of two
    /// commands runs both with the same arguments. MEASURED.
    args: []const []const u8 = &.{},
};

/// Run every command `event` declares in the ROOT manifest.
///
/// Returns the exit code of the first command that failed, or 0. Absent event,
/// absent `scripts` block and `disabled` are all "nothing to do" — 0, silently.
pub fn run(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    lay: layout.Layout,
    event: Event,
    opts: Options,
) !u8 {
    if (opts.disabled) return 0;
    if (util.envIsTruthyIn(env, "HKM_PPKG_NO_SCRIPTS")) return 0;

    const source = Dir.cwd().readFileAlloc(
        io,
        try rootfile.manifestPath(allocator, env, lay.root),
        allocator,
        .limited(8 * 1024 * 1024),
    ) catch return 0;

    const root = std.json.parseFromSliceLeaky(std.json.Value, allocator, source, .{}) catch return 0;
    if (root != .object) return 0;
    const scripts = root.object.get("scripts") orelse return 0;
    if (scripts != .object) return 0;

    var ctx = Context{
        .allocator = allocator,
        .io = io,
        .env = try dup(allocator, env, lay, opts),
        .lay = lay,
        .scripts = scripts.object,
        .opts = opts,
    };
    return ctx.dispatch(event.name(), 0, opts.args);
}

/// Run a script by NAME rather than by event — `hkm ppkg run-script test`.
///
/// The same block holds a project's own tasks and its install hooks, and both
/// are reached the same way; the only difference is that an event name is one
/// this package raises and a task name is one a person types.
pub fn runNamed(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    lay: layout.Layout,
    name: []const u8,
    opts: Options,
) !u8 {
    if (opts.disabled) return 0;

    const source = Dir.cwd().readFileAlloc(
        io,
        try rootfile.manifestPath(allocator, env, lay.root),
        allocator,
        .limited(8 * 1024 * 1024),
    ) catch {
        prompt.err("No composer.json here.");
        return 1;
    };

    const root = std.json.parseFromSliceLeaky(std.json.Value, allocator, source, .{}) catch {
        prompt.err("composer.json could not be parsed.");
        return 1;
    };
    const block = if (root == .object) root.object.get("scripts") else null;
    if (block == null or block.? != .object or block.?.object.get(name) == null) {
        prompt.err(try std.fmt.allocPrint(
            allocator,
            "No script named '{s}'. Run `ppkg run-script --list` to see what is declared.",
            .{name},
        ));
        return 1;
    }

    var ctx = Context{
        .allocator = allocator,
        .io = io,
        .env = try dup(allocator, env, lay, opts),
        .lay = lay,
        .scripts = block.?.object,
        .opts = opts,
    };
    return ctx.dispatch(name, 0, opts.args);
}

/// What a project declares, for reporting without running anything.
pub fn declared(allocator: std.mem.Allocator, root: std.json.Value) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (root != .object) return out.toOwnedSlice(allocator);
    const scripts = root.object.get("scripts") orelse return out.toOwnedSlice(allocator);
    if (scripts != .object) return out.toOwnedSlice(allocator);
    var it = scripts.object.iterator();
    while (it.next()) |e| try out.append(allocator, e.key_ptr.*);
    return out.toOwnedSlice(allocator);
}

const Context = struct {
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    lay: layout.Layout,
    scripts: std.json.ObjectMap,
    opts: Options,

    /// Run one named script. `depth` bounds `@self` recursion, which a manifest
    /// can otherwise make unbounded with two scripts that call each other.
    /// The error set is written out rather than inferred: `dispatch` and `one`
    /// call each other, and Zig cannot infer two mutually recursive sets.
    const Fail = std.mem.Allocator.Error;

    fn dispatch(self: *Context, name: []const u8, depth: usize, args: []const []const u8) Fail!u8 {
        if (depth > 16) {
            prompt.err("scripts: too deeply nested — a script referring to itself?");
            return 1;
        }

        const entry = self.scripts.get(name) orelse return 0;
        switch (entry) {
            .string => |cmd| return self.one(cmd, depth, args),
            .array => |list| {
                for (list.items) |item| {
                    if (item != .string) continue;
                    // The same arguments go to EVERY command of the list, which
                    // is what `doDispatch` does: it reads them off the event
                    // once per listener. MEASURED: a two-command script run as
                    // `run-script twice x` runs both with `'x'`.
                    const code = try self.one(item.string, depth, args);
                    // Stop at the first failure. Continuing would run the rest
                    // of a sequence whose precondition did not hold.
                    if (code != 0) return code;
                }
                return 0;
            },
            else => return 0,
        }
    }

    fn one(self: *Context, raw: []const u8, depth: usize, args_in: []const []const u8) Fail!u8 {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == 0) return 0;

        // `@no_additional_args`, anywhere in the string: the token goes and the
        // arguments go with it.
        //
        //     if (is_string($callable) && str_contains($callable, '@no_additional_args')) {
        //         $callable = Preg::replace('{ ?@no_additional_args}', '', $callable);
        //         $additionalArgs = [];
        //     }
        //
        // The optional leading space is in the pattern, so `x @no_additional_args`
        // becomes `x` and not `x `.
        var args = args_in;
        var cmd = trimmed;
        if (std.mem.indexOf(u8, trimmed, no_args_token) != null) {
            cmd = std.mem.trim(u8, try strip(self.allocator, trimmed, no_args_token), " \t\r\n");
            args = &.{};
            if (cmd.len == 0) return 0;
        }

        if (cmd[0] == '@') {
            const space = std.mem.indexOfScalar(u8, cmd, ' ');
            const word = if (space) |at| cmd[1..at] else cmd[1..];
            const rest = if (space) |at| std.mem.trim(u8, cmd[at + 1 ..], " \t") else "";

            // `@putenv` is the one form the arguments are never appended to:
            // `doDispatch` takes `$exec = $callable` for it and nothing else.
            if (std.mem.eql(u8, word, "putenv")) return self.putenv(rest);
            if (std.mem.eql(u8, word, "php")) {
                // `EventDispatcher` rewrites the slashes of the SCRIPT path
                // before putting the interpreter in front of it, so the
                // conversion applies to `bin/console` and never to the path of
                // php itself. The arguments land on the end of the line before
                // that rewrite, which cannot reach them: it only ever touches
                // the first token.
                const with_args = try self.withArgs(rest, args);
                const path_and_args = try winFirstToken(self.allocator, self.opts.shell, with_args);
                return self.spawnShell(
                    try std.fmt.allocPrint(self.allocator, "{s} {s}", .{ self.opts.php, path_and_args }),
                );
            }
            if (std.mem.eql(u8, word, "composer")) {
                if (self.opts.self_binary.len == 0) {
                    prompt.warn(try std.fmt.allocPrint(
                        self.allocator,
                        "scripts: '@composer {s}' skipped — this build does not know its own path.",
                        .{rest},
                    ));
                    return 0;
                }
                return self.spawnShell(try std.fmt.allocPrint(
                    self.allocator,
                    "{s} {s}",
                    .{ self.opts.self_binary, try self.withArgs(rest, args) },
                ));
            }
            // `@some-script` — another entry in the same block. Its own written
            // arguments come first and the additional ones are merged into
            // them, at the `@additional_args` position when it names one.
            // These are a LIST, not a command line: the referenced script
            // escapes them itself when it builds one.
            return self.dispatch(word, depth + 1, try self.mergeArgs(rest, args));
        }

        // `Vendor\Class::method` — a PHP callable, not a program on PATH.
        // Composer hands it the `Event`, whose `getArguments()` carries these;
        // that object is not reproduced here (see `callable`), so neither are
        // the arguments. Refusing to run it would be worse than running it
        // without them, which is what Composer's own `@no_additional_args` does.
        if (isCallable(cmd)) return self.callable(cmd);

        return self.spawnShell(try self.withArgs(cmd, args));
    }

    /// The arguments on a command LINE: substituted where the command names
    /// `@additional_args`, appended otherwise, and nothing at all when there
    /// are none (so no trailing space is added to a bare command).
    fn withArgs(self: *Context, cmd: []const u8, args: []const []const u8) Fail![]const u8 {
        const text = try escapeAll(self.allocator, self.opts.shell, args);
        if (std.mem.indexOf(u8, cmd, args_token) != null) {
            return substitute(self.allocator, cmd, args_token, text);
        }
        if (text.len == 0) return cmd;
        return std.fmt.allocPrint(self.allocator, "{s} {s}", .{ cmd, text });
    }

    /// The arguments for a referenced script: a list, built from the written
    /// tokens with the additional ones spliced in.
    ///
    ///     $hasAdditionalArgs = in_array('@additional_args', $script, true);
    ///     foreach ($script as $arg) {
    ///         if ($arg === '@additional_args') { $args = array_merge($args, $additionalArgs); }
    ///         else { $args[] = $arg; }
    ///     }
    ///     if (!$hasAdditionalArgs) { $args = array_merge($args, $additionalArgs); }
    ///
    /// The token has to be a WHOLE argument there, where on a command line it
    /// is a substring — that asymmetry is Composer's.
    fn mergeArgs(self: *Context, rest: []const u8, args: []const []const u8) Fail![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        var named = false;
        for (try splitScriptArgs(self.allocator, rest)) |tok| {
            if (std.mem.eql(u8, tok, args_token)) {
                named = true;
                try out.appendSlice(self.allocator, args);
            } else {
                try out.append(self.allocator, tok);
            }
        }
        if (!named) try out.appendSlice(self.allocator, args);
        return out.toOwnedSlice(self.allocator);
    }

    /// `@putenv KEY=VALUE` — scoped to the rest of THIS event, because `env` is
    /// a copy made per `run()` call and never written back to the process.
    fn putenv(self: *Context, assignment: []const u8) Fail!u8 {
        const at = std.mem.indexOfScalar(u8, assignment, '=') orelse {
            try self.env.put(assignment, "");
            return 0;
        };
        try self.env.put(assignment[0..at], assignment[at + 1 ..]);
        return 0;
    }

    /// A static method call, run in a PHP process that has the project's
    /// autoloader loaded.
    ///
    /// Composer calls it in-process, which lets a callable inspect the
    /// `Event` object it is handed. That object is Composer's own API and is
    /// not reproduced: a callable expecting one gets a PHP error naming the
    /// missing class, which is a better outcome than a silent no-op.
    fn callable(self: *Context, spec: []const u8) Fail!u8 {
        const autoload = try std.fs.path.join(self.allocator, &.{ self.lay.vendor, "autoload.php" });
        if (!util.fileExists(self.io, autoload)) {
            prompt.warn(try std.fmt.allocPrint(
                self.allocator,
                "scripts: '{s}' needs {s}, which does not exist yet.",
                .{ spec, autoload },
            ));
            return 0;
        }

        // Single-quoted in the PHP source with `'` escaped, so a class name can
        // never close the literal and become code.
        const php = try std.fmt.allocPrint(
            self.allocator,
            "require {s}; $c = {s}; if (!is_callable($c)) {{ fwrite(STDERR, \"script callable not found: \" . {s} . PHP_EOL); exit(1); }} $r = $c(); exit(is_int($r) ? $r : 0);",
            .{
                try phpLiteral(self.allocator, autoload),
                try phpLiteral(self.allocator, spec),
                try phpLiteral(self.allocator, spec),
            },
        );

        return self.spawn(&.{ self.opts.php, "-r", php });
    }

    /// Run a command line through the shell, as Composer's ProcessExecutor
    /// does: `scripts` entries in the wild use pipes, `&&`, globs and quoting,
    /// and splitting on spaces would break every one of them.
    fn spawnShell(self: *Context, raw: []const u8) Fail!u8 {
        const cmd = try winFirstToken(self.allocator, self.opts.shell, raw);
        if (self.opts.verbose) prompt.muted(try std.fmt.allocPrint(self.allocator, "  > {s}", .{cmd}));

        const argv = shellArgv(self.allocator, self.opts.shell, self.comspec(), cmd) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            // Not "could not run": the command was never attempted, and the
            // reason is a property of the command line rather than of the
            // machine. See the note at the top of this file.
            error.CommandHasQuote => {
                prompt.err(try std.fmt.allocPrint(
                    self.allocator,
                    "scripts: refused to run '{s}' — a command containing a double quote cannot be passed to cmd.exe from this build. Run it with composer, or rewrite it without quotes.",
                    .{cmd},
                ));
                return 1;
            },
        };
        return self.spawn(argv);
    }

    /// `%ComSpec%`, which is what `cmd.exe` itself sets and the only value on a
    /// Windows machine that is reliably right.
    ///
    /// Symfony searches `PATH` for `cmd.exe` and falls back to
    /// `%SystemRoot%\\System32\\cmd.exe`; there is no executable finder here, so
    /// the environment is asked first and that same fallback used after it. A
    /// machine with neither variable gets the literal default, which is where
    /// `cmd.exe` has been since Windows NT.
    fn comspec(self: *Context) []const u8 {
        return comspecFor(self.allocator, self.env, self.opts.comspec);
    }

    fn spawn(self: *Context, argv: []const []const u8) Fail!u8 {
        var child = std.process.spawn(self.io, .{
            .argv = argv,
            .environ_map = self.env,
            .cwd = .{ .path = self.lay.root },
            // Scripts are the user's own commands: their output is the point,
            // and an interactive one may legitimately want stdin.
            .stdin = .inherit,
            .stdout = .inherit,
            .stderr = .inherit,
        }) catch {
            prompt.err(try std.fmt.allocPrint(self.allocator, "scripts: could not run '{s}'.", .{argv[argv.len - 1]}));
            return 1;
        };

        return switch (child.wait(self.io) catch return 1) {
            .exited => |code| code,
            else => 1,
        };
    }
};

/// `@additional_args` — where a script wants the arguments PUT rather than
/// appended, and `@no_additional_args` — where it wants none of them.
const args_token = "@additional_args";
const no_args_token = "@no_additional_args";

/// Every occurrence of `needle` removed, with one optional space in front of
/// it: `Preg::replace('{ ?@no_additional_args}', '', $callable)`.
fn strip(allocator: std.mem.Allocator, text: []const u8, needle: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (std.mem.startsWith(u8, text[i..], needle)) {
            // The space belongs to the pattern, so it goes with the token.
            if (out.items.len > 0 and out.items[out.items.len - 1] == ' ') _ = out.pop();
            i += needle.len;
            continue;
        }
        try out.append(allocator, text[i]);
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}

/// Every occurrence of `needle` replaced by `with` — `str_replace`, which is
/// what the command-line form uses, so the token may sit inside a larger word.
fn substitute(
    allocator: std.mem.Allocator,
    text: []const u8,
    needle: []const u8,
    with: []const u8,
) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (std.mem.startsWith(u8, text[i..], needle)) {
            try out.appendSlice(allocator, with);
            i += needle.len;
            continue;
        }
        try out.append(allocator, text[i]);
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}

/// `ProcessExecutor::escape`, one argument.
///
/// On a POSIX shell that is the whole rule:
///
///     if ('' === $argument) return escapeshellarg($argument);      // ''
///     if (!Platform::isWindows()) return "'".str_replace("'", "'\\''", $argument)."'";
///
/// The Windows branch is `cmd.exe`'s, transcribed from the same function
/// rather than inferred, including the unicode look-alikes it folds first
/// (those are a defence against a homoglyph being read as a quote or a path
/// separator once `cmd.exe` has it).
pub fn escapeArg(allocator: std.mem.Allocator, shell: Shell, arg: []const u8) error{OutOfMemory}![]const u8 {
    if (arg.len == 0) return allocator.dupe(u8, "''");
    if (shell != .cmd) {
        var out: std.ArrayList(u8) = .empty;
        try out.append(allocator, '\'');
        for (arg) |c| {
            if (c == '\'') {
                try out.appendSlice(allocator, "'\\''");
            } else {
                try out.append(allocator, c);
            }
        }
        try out.append(allocator, '\'');
        return out.toOwnedSlice(allocator);
    }

    // strtr: a newline becomes a space, and thirteen look-alikes become the
    // character they imitate.
    var folded: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < arg.len) {
        if (arg[i] == '\n') {
            try folded.append(allocator, ' ');
            i += 1;
            continue;
        }
        var matched = false;
        for (homoglyphs) |pair| {
            if (std.mem.startsWith(u8, arg[i..], pair.from)) {
                try folded.append(allocator, pair.to);
                i += pair.from.len;
                matched = true;
                break;
            }
        }
        if (matched) continue;
        try folded.append(allocator, arg[i]);
        i += 1;
    }

    // `(\\*)"` → `$1$1\"`: every backslash run before a quote is doubled and
    // the quote escaped. `$dquotes` counts the replacements.
    var escaped: std.ArrayList(u8) = .empty;
    var dquotes: usize = 0;
    i = 0;
    while (i < folded.items.len) {
        if (folded.items[i] == '\\') {
            var slashes: usize = 0;
            while (i + slashes < folded.items.len and folded.items[i + slashes] == '\\') slashes += 1;
            if (i + slashes < folded.items.len and folded.items[i + slashes] == '"') {
                try escaped.appendNTimes(allocator, '\\', slashes * 2);
                try escaped.appendSlice(allocator, "\\\"");
                dquotes += 1;
                i += slashes + 1;
                continue;
            }
            try escaped.appendNTimes(allocator, '\\', slashes);
            i += slashes;
            continue;
        }
        if (folded.items[i] == '"') {
            try escaped.appendSlice(allocator, "\\\"");
            dquotes += 1;
            i += 1;
            continue;
        }
        try escaped.append(allocator, folded.items[i]);
        i += 1;
    }

    const text = escaped.items;
    var quote = std.mem.indexOfAny(u8, text, " \t,") != null;
    const meta = dquotes > 0 or hasPair(text, '%') or hasPair(text, '!');
    if (!meta and !quote) quote = std.mem.indexOfAny(u8, text, "^&|<>()") != null;

    var out: std.ArrayList(u8) = .empty;
    if (quote) {
        try out.append(allocator, '"');
        try out.appendSlice(allocator, text);
        // `(\\*)$` → `$1$1`: a trailing backslash run is doubled, or it would
        // escape the closing quote.
        var trailing: usize = 0;
        while (trailing < text.len and text[text.len - 1 - trailing] == '\\') trailing += 1;
        try out.appendNTimes(allocator, '\\', trailing);
        try out.append(allocator, '"');
    } else {
        try out.appendSlice(allocator, text);
    }

    if (!meta) return out.toOwnedSlice(allocator);

    // `(["^&|<>()%])` → `^$1`, then `(!)` → `^^$1`.
    var caretted: std.ArrayList(u8) = .empty;
    for (out.items) |c| {
        if (c == '!') {
            try caretted.appendSlice(allocator, "^^!");
        } else if (std.mem.indexOfScalar(u8, "\"^&|<>()%", c) != null) {
            try caretted.append(allocator, '^');
            try caretted.append(allocator, c);
        } else {
            try caretted.append(allocator, c);
        }
    }
    return caretted.toOwnedSlice(allocator);
}

/// `%[^%]+%|![^!]+!` — a `cmd.exe` variable reference, in either spelling.
fn hasPair(text: []const u8, mark: u8) bool {
    const first = std.mem.indexOfScalar(u8, text, mark) orelse return false;
    if (first + 1 >= text.len) return false;
    const rest = text[first + 1 ..];
    const second = std.mem.indexOfScalar(u8, rest, mark) orelse return false;
    // `[^%]+` is one or more, so `%%` is not a reference.
    return second > 0;
}

const Homoglyph = struct { from: []const u8, to: u8 };

/// The table `escapeArgument` folds before it quotes anything.
const homoglyphs = [_]Homoglyph{
    .{ .from = "\u{ff02}", .to = '"' },
    .{ .from = "\u{02ba}", .to = '"' },
    .{ .from = "\u{301d}", .to = '"' },
    .{ .from = "\u{301e}", .to = '"' },
    .{ .from = "\u{030e}", .to = '"' },
    .{ .from = "\u{ff1a}", .to = ':' },
    .{ .from = "\u{0589}", .to = ':' },
    .{ .from = "\u{2236}", .to = ':' },
    .{ .from = "\u{ff0f}", .to = '/' },
    .{ .from = "\u{2044}", .to = '/' },
    .{ .from = "\u{2215}", .to = '/' },
    .{ .from = "\u{00b4}", .to = '/' },
};

/// Every argument escaped and joined with a space — `implode(' ', array_map(…))`.
/// Empty for no arguments, which is what keeps a bare command bare.
pub fn escapeAll(
    allocator: std.mem.Allocator,
    shell: Shell,
    args: []const []const u8,
) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (args, 0..) |a, n| {
        if (n > 0) try out.append(allocator, ' ');
        try out.appendSlice(allocator, try escapeArg(allocator, shell, a));
    }
    return out.toOwnedSlice(allocator);
}

/// `EventDispatcher::splitScriptArgs` — the arguments a `@script` reference
/// writes for itself.
///
///     Preg::matchAll('{(?:[^\s"\']+|"[^"]*"|\'[^\']*\'|["\'])+}', $command, $matches);
///     // then each token has its QUOTE PAIRS removed
///
/// So quotes group and then vanish, an unclosed quote is kept as a character,
/// and `a"b c"d` is one token reading `ab cd`.
fn splitScriptArgs(allocator: std.mem.Allocator, command: []const u8) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < command.len) {
        while (i < command.len and (command[i] == ' ' or command[i] == '\t' or
            command[i] == '\n' or command[i] == '\r')) i += 1;
        if (i >= command.len) break;

        var token: std.ArrayList(u8) = .empty;
        while (i < command.len and command[i] != ' ' and command[i] != '\t' and
            command[i] != '\n' and command[i] != '\r')
        {
            const c = command[i];
            if (c == '"' or c == '\'') {
                if (std.mem.indexOfScalarPos(u8, command, i + 1, c)) |close| {
                    try token.appendSlice(allocator, command[i + 1 .. close]);
                    i = close + 1;
                    continue;
                }
                // An unpaired quote is the pattern's `["\']` branch: it stays.
                try token.append(allocator, c);
                i += 1;
                continue;
            }
            try token.append(allocator, c);
            i += 1;
        }
        try out.append(allocator, try token.toOwnedSlice(allocator));
    }
    return out.toOwnedSlice(allocator);
}

/// `%ComSpec%`, which is what `cmd.exe` itself sets and the only value on a
/// Windows machine that is reliably right.
///
/// Symfony searches `PATH` for `cmd.exe` and falls back to
/// `%SystemRoot%\\System32\\cmd.exe`; there is no executable finder here, so the
/// environment is asked first and that same fallback used after it. A machine
/// with neither variable gets the literal default, which is where `cmd.exe` has
/// been since Windows NT. Keys are matched case-insensitively on Windows by
/// `Environ.Map` itself, so `ComSpec` finds a `COMSPEC`.
fn comspecFor(allocator: std.mem.Allocator, env: *EnvMap, override: []const u8) []const u8 {
    if (override.len > 0) return override;
    if (env.get("ComSpec")) |v| {
        if (v.len > 0) return v;
    }
    if (env.get("SystemRoot")) |root| {
        if (root.len > 0) {
            return std.fmt.allocPrint(allocator, "{s}\\System32\\cmd.exe", .{root}) catch
                "C:\\Windows\\System32\\cmd.exe";
        }
    }
    return "C:\\Windows\\System32\\cmd.exe";
}

/// The argv one string command is spawned as.
///
/// `posix` is `/bin/sh -c <command>`, which is what
/// `Process::fromShellCommandline` becomes there.
///
/// `cmd` is `<ComSpec> /V:ON /E:ON /D /C (<command>)`, which is
/// `prepareWindowsCommandLine` verbatim, including the parentheses and the
/// newline flattening. The flags are not decoration: `/V:ON` is delayed
/// expansion, which the quoting trick in that function depends on and which
/// therefore also decides how a `!` in a script is read; `/D` skips AutoRun, so
/// a machine with a registry AutoRun command does not run it before every
/// script; `/E:ON` is command extensions, which `&&` needs.
///
/// Rejects a command holding a `"`. `std.process.spawn` serialises argv with
/// the `CommandLineToArgvW` escaping, where a `"` inside a quoted argument
/// becomes `\"` — and `cmd.exe` has no `\` escape, so it would see the
/// backslash as a character and the quote as a delimiter. There is no way to
/// pass `cmd.exe` a raw command line through this std, so the command is
/// refused rather than altered.
pub fn shellArgv(
    allocator: std.mem.Allocator,
    shell: Shell,
    comspec: []const u8,
    cmd: []const u8,
) error{ OutOfMemory, CommandHasQuote }![]const []const u8 {
    if (shell == .posix) {
        return allocator.dupe([]const u8, &.{ "/bin/sh", "-c", cmd });
    }

    if (std.mem.indexOfScalar(u8, cmd, '"') != null) return error.CommandHasQuote;

    // `str_replace("\n", ' ', $cmd)` — a `cmd.exe` line ends at the newline,
    // so a multi-line command would otherwise lose everything after the first.
    const flat = try allocator.dupe(u8, cmd);
    for (flat) |*c| {
        if (c.* == '\n') c.* = ' ';
    }

    return allocator.dupe([]const u8, &.{
        comspec,
        "/V:ON",
        "/E:ON",
        "/D",
        "/C",
        try std.fmt.allocPrint(allocator, "({s})", .{flat}),
    });
}

/// `Preg::replaceCallback('{^\S+}', str_replace('/', '\\'))` — the first
/// whitespace-delimited token of a command, with its forward slashes turned
/// round, on Windows only.
///
/// `cmd.exe` reads a leading `/` as the start of a switch, so
/// `bin/console cache:clear` has to be spelled `bin\console cache:clear`.
/// Composer applies it to the first token ONLY, which is why `cache:clear` and
/// any `--path=a/b` argument keep their slashes.
fn winFirstToken(allocator: std.mem.Allocator, shell: Shell, cmd: []const u8) error{OutOfMemory}![]const u8 {
    if (shell != .cmd or cmd.len == 0) return cmd;

    const end = std.mem.indexOfAny(u8, cmd, " \t\r\n") orelse cmd.len;
    if (std.mem.indexOfScalar(u8, cmd[0..end], '/') == null) return cmd;

    const out = try allocator.dupe(u8, cmd);
    for (out[0..end]) |*c| {
        if (c.* == '/') c.* = '\\';
    }
    return out;
}

/// The environment a script sees: the caller's, plus the bin directory at the
/// FRONT of `PATH` and the `COMPOSER_*` variables scripts read.
fn dup(
    allocator: std.mem.Allocator,
    env: *EnvMap,
    lay: layout.Layout,
    opts: Options,
) !*EnvMap {
    const out = try allocator.create(EnvMap);
    out.* = .init(allocator);

    var it = env.iterator();
    while (it.next()) |e| try out.put(e.key_ptr.*, e.value_ptr.*);

    // `"test": "phpunit"` resolves to the project's own phpunit, not whichever
    // one happens to be installed globally. Prepended, so the project wins.
    //
    // `;` on Windows. With `:` there, the whole variable is one unparseable
    // entry — so the project's own binaries are not found AND neither is
    // anything that was already on the path, which fails as "command not
    // found" for every script a project has.
    const path = env.get("PATH") orelse "";
    try out.put("PATH", try std.fmt.allocPrint(allocator, "{s}{c}{s}", .{
        lay.bin,
        opts.shell.pathSeparator(),
        path,
    }));

    if (!(opts.dev_only_if_unset and out.get("COMPOSER_DEV_MODE") != null)) {
        try out.put("COMPOSER_DEV_MODE", if (opts.dev) "1" else "0");
    }
    try out.put("COMPOSER_BIN_DIR", lay.bin);
    try out.put("COMPOSER_VENDOR_DIR", lay.vendor);
    if (opts.self_binary.len > 0) try out.put("COMPOSER_BINARY", opts.self_binary);
    return out;
}

/// `Vendor\Class::method` — a `::` outside any whitespace.
fn isCallable(cmd: []const u8) bool {
    const at = std.mem.indexOf(u8, cmd, "::") orelse return false;
    if (at == 0 or at + 2 >= cmd.len) return false;
    // A shell command containing `::` would also contain a space or a slash
    // before it; a callable is one bare token.
    for (cmd) |c| {
        if (c == ' ' or c == '\t' or c == '/' or c == '|' or c == '&') return false;
    }
    return true;
}

/// A PHP single-quoted string literal.
fn phpLiteral(allocator: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(allocator, '\'');
    for (s) |c| {
        if (c == '\\' or c == '\'') try out.append(allocator, '\\');
        try out.append(allocator, c);
    }
    try out.append(allocator, '\'');
    return out.toOwnedSlice(allocator);
}

// ── tests ─────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "scripts-aliases reads in both directions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"scripts":{"aliased":"./x"},"scripts-aliases":{"aliased":["al","a2"],"other":"bad"}}
    , .{});

    try std.testing.expectEqualStrings("aliased", aliasTarget(root, "al").?);
    try std.testing.expectEqualStrings("aliased", aliasTarget(root, "a2").?);
    try std.testing.expectEqual(@as(?[]const u8, null), aliasTarget(root, "aliased"));

    const al = try aliasesOf(a, root, "aliased");
    try std.testing.expectEqual(@as(usize, 2), al.len);
    try std.testing.expectEqualStrings("al", al[0]);
    try std.testing.expectEqualStrings("a2", al[1]);
    // A declaration Composer throws on yields nothing rather than a guess, and
    // a script with no aliases yields an empty list, not null.
    try std.testing.expectEqual(@as(usize, 0), (try aliasesOf(a, root, "other")).len);
    try std.testing.expectEqual(@as(usize, 0), (try aliasesOf(a, root, "nosuch")).len);
}

test "very event has the name composer.json spells" {
    try testing.expectEqualStrings("post-install-cmd", Event.post_install_cmd.name());
    try testing.expectEqualStrings("pre-update-cmd", Event.pre_update_cmd.name());
    try testing.expectEqualStrings("post-autoload-dump", Event.post_autoload_dump.name());
    try testing.expectEqualStrings("pre-status-cmd", Event.pre_status_cmd.name());
    try testing.expectEqualStrings("post-status-cmd", Event.post_status_cmd.name());
    try testing.expectEqualStrings("pre-archive-cmd", Event.pre_archive_cmd.name());
    try testing.expectEqualStrings("post-archive-cmd", Event.post_archive_cmd.name());
}

test "an alias resolves to its script, and only for the names it lists" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const root = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"scripts": {"test": "x", "lint": "y"},
        \\ "scripts-aliases": {"test": ["t", "tst"], "lint": "not-a-list"},
        \\ "scripts-descriptions": {"test": "Runs the test suite"}}
    , .{});
    try testing.expectEqualStrings("test", aliasTarget(root, "t").?);
    try testing.expectEqualStrings("test", aliasTarget(root, "tst").?);
    // A malformed entry (a string, not a list) lists nothing, and an unknown name resolves to nothing.
    try testing.expect(aliasTarget(root, "not-a-list") == null);
    try testing.expect(aliasTarget(root, "nope") == null);
    try testing.expectEqualStrings("Runs the test suite", descriptionOf(root, "test").?);
    try testing.expect(descriptionOf(root, "lint") == null);
}

test "a callable is told apart from a shell command" {
    try testing.expect(isCallable("Acme\\Hooks::afterInstall"));
    try testing.expect(isCallable("Composer\\Config::disableProcessTimeout"));

    // These are commands that happen to contain `::` or look similar.
    try testing.expect(!isCallable("phpunit"));
    try testing.expect(!isCallable("php -r 'X::y();'"));
    try testing.expect(!isCallable("bin/console cache:clear"));
    try testing.expect(!isCallable("./x::y"));
    try testing.expect(!isCallable("::y"));
    try testing.expect(!isCallable("X::"));
}

test "a class name cannot escape the PHP literal it is put in" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqualStrings("'Acme\\\\Hooks::run'", try phpLiteral(a, "Acme\\Hooks::run"));
    // The injection attempt: a quote in the name closes nothing.
    try testing.expectEqualStrings(
        "'x\\'; system(\\'rm -rf /\\'); \\''",
        try phpLiteral(a, "x'; system('rm -rf /'); '"),
    );
}

test "declared lists a project's script events without running any" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const root = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"scripts": {"post-install-cmd": "x", "test": ["a", "b"]}}
    , .{});
    const events = try declared(a, root);
    try testing.expectEqual(@as(usize, 2), events.len);

    // No scripts block at all, and a non-object one, are both empty.
    try testing.expectEqual(@as(usize, 0), (try declared(a, try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"name": "acme/app"}
    , .{}))).len);
}

test "a posix command goes to /bin/sh, a windows one to cmd.exe" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const posix = try shellArgv(a, .posix, "", "phpunit --colors");
    try testing.expectEqual(@as(usize, 3), posix.len);
    try testing.expectEqualStrings("/bin/sh", posix[0]);
    try testing.expectEqualStrings("-c", posix[1]);
    try testing.expectEqualStrings("phpunit --colors", posix[2]);

    // `prepareWindowsCommandLine`: the flags in that order, and the command
    // inside parentheses.
    const win = try shellArgv(a, .cmd, "C:\\W\\cmd.exe", "phpunit --colors");
    try testing.expectEqual(@as(usize, 6), win.len);
    try testing.expectEqualStrings("C:\\W\\cmd.exe", win[0]);
    try testing.expectEqualStrings("/V:ON", win[1]);
    try testing.expectEqualStrings("/E:ON", win[2]);
    try testing.expectEqualStrings("/D", win[3]);
    try testing.expectEqualStrings("/C", win[4]);
    try testing.expectEqualStrings("(phpunit --colors)", win[5]);
}

test "a newline in a windows command becomes a space, not a lost tail" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const win = try shellArgv(a, .cmd, "cmd.exe", "a\nb");
    try testing.expectEqualStrings("(a b)", win[5]);

    // `/bin/sh -c` reads a newline as a statement separator, so the command is
    // handed over untouched there.
    const posix = try shellArgv(a, .posix, "", "a\nb");
    try testing.expectEqualStrings("a\nb", posix[2]);
}

test "a command with a double quote is refused on windows and run on posix" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The honest limit: std serialises argv with CommandLineToArgvW escaping,
    // which spells a quote `\"`, and cmd.exe does not read that spelling.
    try testing.expectError(error.CommandHasQuote, shellArgv(a, .cmd, "cmd.exe", "php -r \"echo 1;\""));

    const posix = try shellArgv(a, .posix, "", "php -r \"echo 1;\"");
    try testing.expectEqualStrings("php -r \"echo 1;\"", posix[2]);
}

test "only the first token of a windows command changes its slashes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqualStrings(
        "bin\\console cache:clear --path=a/b",
        try winFirstToken(a, .cmd, "bin/console cache:clear --path=a/b"),
    );
    // Nothing to do, and the input is returned as it came.
    try testing.expectEqualStrings("phpunit", try winFirstToken(a, .cmd, "phpunit"));
    try testing.expectEqualStrings("", try winFirstToken(a, .cmd, ""));
    try testing.expectEqualStrings(
        "bin/console cache:clear",
        try winFirstToken(a, .posix, "bin/console cache:clear"),
    );
}

test "PATH is assembled with the separator the shell parses" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env: EnvMap = .init(a);
    try env.put("PATH", "/usr/bin");

    const lay = try layout.default(a, "/p");

    const unix = try dup(a, &env, lay, .{ .shell = .posix });
    try testing.expectEqualStrings("/p/vendor/bin:/usr/bin", unix.get("PATH").?);

    const win = try dup(a, &env, lay, .{ .shell = .cmd });
    try testing.expectEqualStrings("/p/vendor/bin;/usr/bin", win.get("PATH").?);

    // The rest of the environment is the same either way.
    try testing.expectEqualStrings("/p/vendor", win.get("COMPOSER_VENDOR_DIR").?);
    try testing.expectEqualStrings("1", win.get("COMPOSER_DEV_MODE").?);
}

test "cmd.exe is found from the environment, with Composer's fallback" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env: EnvMap = .init(a);
    try testing.expectEqualStrings("C:\\Windows\\System32\\cmd.exe", comspecFor(a, &env, ""));

    try env.put("SystemRoot", "D:\\WINNT");
    try testing.expectEqualStrings("D:\\WINNT\\System32\\cmd.exe", comspecFor(a, &env, ""));

    try env.put("ComSpec", "D:\\WINNT\\System32\\cmd.exe");
    try testing.expectEqualStrings("D:\\WINNT\\System32\\cmd.exe", comspecFor(a, &env, ""));

    // An explicit option wins over both, which is what a test or a caller
    // pinning the interpreter needs.
    try testing.expectEqualStrings("X:\\cmd.exe", comspecFor(a, &env, "X:\\cmd.exe"));
}

test "a posix argument is single-quoted, with Composer's escape for a quote" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // "'".str_replace("'", "'\\''", $argument)."'"
    try testing.expectEqualStrings("'plain'", try escapeArg(a, .posix, "plain"));
    try testing.expectEqualStrings("'a b'", try escapeArg(a, .posix, "a b"));
    try testing.expectEqualStrings("'it'\\''s'", try escapeArg(a, .posix, "it's"));
    try testing.expectEqualStrings("'$HOME'", try escapeArg(a, .posix, "$HOME"));
    try testing.expectEqualStrings("'*'", try escapeArg(a, .posix, "*"));
    // escapeshellarg('') is '' — a pair of quotes, so an empty argument stays
    // an argument instead of vanishing from the command line.
    try testing.expectEqualStrings("''", try escapeArg(a, .posix, ""));

    try testing.expectEqualStrings("'x' 'y'", try escapeAll(a, .posix, &.{ "x", "y" }));
    try testing.expectEqualStrings("", try escapeAll(a, .posix, &.{}));
}

test "a cmd.exe argument follows Composer's Windows branch" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Every expectation here was computed by PHP, running the same function's
    // Windows branch verbatim, rather than reasoned about from the regexes.
    const cases = [_]struct { in: []const u8, out: []const u8 }{
        .{ .in = "plain", .out = "plain" },
        .{ .in = "a b", .out = "\"a b\"" },
        .{ .in = "it's", .out = "it's" },
        .{ .in = "", .out = "''" },
        .{ .in = "a\"b", .out = "a\\^\"b" },
        .{ .in = "c:\\path\\", .out = "c:\\path\\" },
        .{ .in = "x\\\"y", .out = "x\\\\\\^\"y" },
        .{ .in = "a\\\\\"b", .out = "a\\\\\\\\\\^\"b" },
        .{ .in = "%PATH%", .out = "^%PATH^%" },
        .{ .in = "!DELAYED!", .out = "^^!DELAYED^^!" },
        .{ .in = "line\nbreak", .out = "\"line break\"" },
        .{ .in = "amp&and", .out = "\"amp&and\"" },
        .{ .in = "pipe|it", .out = "\"pipe|it\"" },
        .{ .in = "paren(s)", .out = "\"paren(s)\"" },
        .{ .in = "tab\there", .out = "\"tab\there\"" },
        .{ .in = "comma,sep", .out = "\"comma,sep\"" },
        // `%[^%]+%` is one or more, so a bare `%%` is not a variable.
        .{ .in = "%%", .out = "%%" },
    };
    for (cases) |c| {
        try testing.expectEqualStrings(c.out, try escapeArg(a, .cmd, c.in));
    }

    // A homoglyph is folded to the character it imitates BEFORE any of that,
    // so it cannot reach cmd.exe looking like a quote.
    try testing.expectEqualStrings("a\\^\"b", try escapeArg(a, .cmd, "a\u{ff02}b"));
}

test "the arguments land where the script says, or at the end" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // `@additional_args` is a str_replace on the command LINE, so it may sit
    // inside a larger word.
    try testing.expectEqualStrings(
        "./x pre 'one' 'two' post",
        try substitute(a, "./x pre @additional_args post", args_token, try escapeAll(a, .posix, &.{ "one", "two" })),
    );

    // `{ ?@no_additional_args}` — the optional space goes with the token.
    try testing.expectEqualStrings("./x fixed", try strip(a, "./x fixed @no_additional_args", no_args_token));
    // The space is BEFORE the token in the pattern, so a token at the start of
    // the string leaves the space after it behind — MEASURED in PHP, which
    // returns " ./x" here. `one` trims the command afterwards, so it makes no
    // difference to what runs; the test records the function's own answer.
    try testing.expectEqualStrings(" ./x", try strip(a, "@no_additional_args ./x", no_args_token));
    try testing.expectEqualStrings("a b", try strip(a, "a @no_additional_args b", no_args_token));
}

test "a script reference splits its own arguments the way Composer does" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const two = try splitScriptArgs(a, "written1 'written two'");
    try testing.expectEqual(@as(usize, 2), two.len);
    try testing.expectEqualStrings("written1", two[0]);
    try testing.expectEqualStrings("written two", two[1]);

    // The quotes GROUP and then vanish, so `a"b c"d` is one argument.
    const glued = try splitScriptArgs(a, "a\"b c\"d");
    try testing.expectEqual(@as(usize, 1), glued.len);
    try testing.expectEqualStrings("ab cd", glued[0]);

    // An unpaired quote is the pattern's own `["\']` branch: it is kept.
    const lone = try splitScriptArgs(a, "a'b");
    try testing.expectEqual(@as(usize, 1), lone.len);
    try testing.expectEqualStrings("a'b", lone[0]);

    try testing.expectEqual(@as(usize, 0), (try splitScriptArgs(a, "   ")).len);
}
