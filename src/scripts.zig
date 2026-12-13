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
    return ctx.dispatch(event.name(), 0);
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
    return ctx.dispatch(name, 0);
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

    fn dispatch(self: *Context, name: []const u8, depth: usize) Fail!u8 {
        if (depth > 16) {
            prompt.err("scripts: too deeply nested — a script referring to itself?");
            return 1;
        }

        const entry = self.scripts.get(name) orelse return 0;
        switch (entry) {
            .string => |cmd| return self.one(cmd, depth),
            .array => |list| {
                for (list.items) |item| {
                    if (item != .string) continue;
                    const code = try self.one(item.string, depth);
                    // Stop at the first failure. Continuing would run the rest
                    // of a sequence whose precondition did not hold.
                    if (code != 0) return code;
                }
                return 0;
            },
            else => return 0,
        }
    }

    fn one(self: *Context, raw: []const u8, depth: usize) Fail!u8 {
        const cmd = std.mem.trim(u8, raw, " \t\r\n");
        if (cmd.len == 0) return 0;

        if (cmd[0] == '@') {
            const space = std.mem.indexOfScalar(u8, cmd, ' ');
            const word = if (space) |at| cmd[1..at] else cmd[1..];
            const rest = if (space) |at| std.mem.trim(u8, cmd[at + 1 ..], " \t") else "";

            if (std.mem.eql(u8, word, "putenv")) return self.putenv(rest);
            if (std.mem.eql(u8, word, "php")) {
                // `EventDispatcher` rewrites the slashes of the SCRIPT path
                // before putting the interpreter in front of it, so the
                // conversion applies to `bin/console` and never to the path of
                // php itself.
                const path_and_args = try winFirstToken(self.allocator, self.opts.shell, rest);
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
                    .{ self.opts.self_binary, rest },
                ));
            }
            // `@some-script` — another entry in the same block.
            return self.dispatch(word, depth + 1);
        }

        // `Vendor\Class::method` — a PHP callable, not a program on PATH.
        if (isCallable(cmd)) return self.callable(cmd);

        return self.spawnShell(cmd);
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

    try out.put("COMPOSER_DEV_MODE", if (opts.dev) "1" else "0");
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

test "every event has the name composer.json spells" {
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
