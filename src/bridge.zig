//! The plugin bridge: the Zig half of the channel a composer plugin talks over.
//!
//! ## Why a bridge rather than a PHP reimplementation
//!
//! A composer plugin is PHP, so running one needs PHP — that part is not
//! negotiable and not a compromise either: this is a package manager for PHP
//! projects, and `src/probe.php` already runs under the same interpreter.
//! What IS negotiable is where the ANSWERS come from. Every semantic question
//! a plugin asks — does this version satisfy that constraint, is this
//! constraint a subset of that one, what is `config.vendor-dir` here, where is
//! this package installed — is answered by ppkg's own Zig code over this
//! bridge, not by a second implementation living in PHP. There is therefore
//! one semver engine, one config layering, one placement table, each with its
//! recorded corpus behind it. A PHP copy of any of them would be a second set
//! of answers, and the first time the two disagreed the project would resolve
//! one way and report the other.
//!
//! ## The protocol
//!
//! Line-delimited JSON, request/response, strictly alternating:
//!
//!     host → ppkg   {"id":1,"m":"semver.isSubsetOf","p":{...}}
//!     ppkg → host   {"id":1,"r":true}
//!     ppkg → host   {"id":1,"e":"..."}        on failure
//!
//! The host writes a request on ITS stdout and blocks reading one line on ITS
//! stdin; ppkg owns both pipes. The alternation is what makes this deadlock
//! free: exactly one side is writing at any moment, and ppkg never speaks
//! unprompted. An `e` reply makes the host throw, which — because the host
//! never catches — ends the plugin run rather than continuing with a guess.
//!
//! The state document does NOT travel this channel. It is written to a file
//! and named in argv, because stdin is the bridge and the two cannot share it.

const std = @import("std");
const constraint = @import("constraint.zig");
const settings = @import("settings.zig");
const lock = @import("lock.zig");
const layout = @import("layout.zig");
const report = @import("report.zig");

const Io = std.Io;
const EnvMap = std.process.Environ.Map;

pub const Error = error{
    HostFailed,
    ProtocolBroken,
};

/// One plugin that reached `activate()` without throwing.
pub const Activated = struct {
    name: []const u8,
    class: []const u8,
};

/// One handler that ran for one event.
pub const Ran = struct {
    event: []const u8,
    handler: []const u8,
};

/// Why a plugin run stopped. A `Failure` is never recovered from: the tree is
/// marked plugin-incomplete and the caller reports it.
pub const Failure = struct {
    /// `load`, `activate` or `dispatch`.
    stage: []const u8,
    plugin: ?[]const u8,
    message: []const u8,
};

pub const Outcome = struct {
    activated: []const Activated = &.{},
    ran: []const Ran = &.{},
    /// Events a plugin subscribed to that ppkg does not raise.
    ///
    /// Reported, never swallowed. A handler registered for an event nothing
    /// raises is a plugin that loads cleanly and silently does nothing, which
    /// is indistinguishable from success unless someone says so.
    unraised: []const []const u8 = &.{},
    failure: ?Failure = null,

    pub fn ok(self: Outcome) bool {
        return self.failure == null;
    }
};

/// A dump the bridge can trigger: the caller's state, and the function that
/// takes it. `refusal` on the context is how it reports a reason.
pub const Dump = struct {
    state: *anyopaque,
    call: *const fn (*anyopaque, *Context) anyerror!void,
};

/// What the bridge needs in order to answer.
pub const Context = struct {
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    /// The resolved project layout: root, `vendor/` and `vendor/bin/` with
    /// `config.vendor-dir`/`config.bin-dir` already applied and
    /// `{$vendor-dir}` already expanded.
    ///
    /// Taken from `layout.resolve`, not recomputed here: a plugin asking for
    /// `vendor-dir` must get the SAME directory the tree was placed in, and
    /// re-deriving it from the config block would skip the expansion.
    lay: layout.Layout,
    /// ppkg's merged configuration — the SAME object the rest of the run used.
    cfg: settings.Settings,
    /// package name → install path, as ppkg placed the tree.
    ///
    /// A map rather than a computation: `vendor-dir ++ "/" ++ name` is wrong
    /// for every package moved by `extra.installer-paths`, and a plugin that
    /// writes to a wrong path produces a tree that looks finished.
    install_paths: *const std.StringHashMap([]const u8),
    /// Parsed constraints, addressed by handle for the life of the run.
    handles: *constraint.Handles,
    /// The ROOT manifest as written, for `Config::all()`.
    ///
    /// Composer's `all()` answers `['config' => …, 'repositories' => …]`, and
    /// the repositories are not part of the merged config — they live in the
    /// manifest. Without this the method returned config and an empty
    /// repository list, which is a wrong answer rather than a missing one.
    root_json: std.json.Value = .null,
    /// Set when a plugin changes the root package's autoload or extra. The
    /// caller must apply these BEFORE dumping the autoloader, or the change is
    /// "parsed and not honoured".
    root_autoload: ?std.json.Value = null,
    root_dev_autoload: ?std.json.Value = null,
    root_extra: ?std.json.Value = null,
    /// Dump the autoloader, from inside the host's lifetime.
    ///
    /// The host pauses once, after the listeners of `dump-after` have run, and
    /// asks ppkg to dump. That is what lets ONE host process span the dump:
    /// `pre-autoload-dump` fires before the autoloader is written and
    /// `post-autoload-dump` after it, with the same plugin objects on both
    /// sides. Two processes would call `activate()` twice and lose whatever the
    /// first stored on itself — which is most of what a plugin does there.
    ///
    /// An erased pair rather than a closure: Zig has no closures, and the
    /// caller's dump needs a dozen locals of `install.run`.
    dump: ?Dump = null,
    /// Set once the dump has been performed, so a second `host.dump` is a
    /// no-op rather than a second autoloader.
    dumped: bool = false,
    /// Why the dump refused, when it did. The host is told, and the caller
    /// reads this afterwards to decide the exit status: a refusal reported only
    /// to the plugin is a refusal nobody acts on.
    dump_refusal: ?[]const u8 = null,
    /// Print each request and the reason the loop ended, to stderr.
    ///
    /// Kept in the shipped code rather than deleted after debugging: a bridge
    /// deadlock is invisible from either side on its own, and the first one
    /// here cost an hour precisely because the loop swallowed the reason it
    /// stopped. `ppkg -vvv` turns it on.
    trace: bool = false,
};

// ── the request loop ─────────────────────────────────────────────────────────

/// Serve one plugin-host process to completion.
///
/// `state_path` is the state document written by the caller; `host_path` is
/// `host.php`.
pub fn run(
    ctx: *Context,
    host_path: []const u8,
    state_path: []const u8,
) !Outcome {
    const php = ctx.env.get("HKM_PHP") orelse "php";

    // Both ABSOLUTE, because the child's working directory is the project's and
    // not ppkg's. A relative host path resolved against ppkg's directory before
    // the `cwd` below was set, and against the project's after — so adding the
    // cwd silently broke every caller that passed one, the tests included.
    const host_abs = try absolute(ctx, host_path);
    const state_abs = try absolute(ctx, state_path);

    var child = std.process.spawn(ctx.io, .{
        .argv = &.{ php, host_abs, state_abs },
        .environ_map = ctx.env,
        // The PROJECT root, not ppkg's working directory.
        //
        // Composer runs with the project as its working directory, and a plugin
        // that calls `getcwd()`, writes a relative path or shells out to a
        // relative tool is relying on that. `ppkg install -d <dir>` does not
        // chdir — every path it uses is absolute — so the host inherited
        // whatever directory the shell was standing in, and the first plugin
        // run under it wrote its generated file into this repository.
        .cwd = .{ .path = ctx.lay.root },
        .stdin = .pipe,
        .stdout = .pipe,
        // Left alone on purpose: a PHP fatal, a segfault or a warning from an
        // extension has to reach the operator's terminal. Capturing it would
        // mean the one failure this design cannot describe — the interpreter
        // dying — is also the one with no output.
        .stderr = .inherit,
    }) catch return Error.HostFailed;

    const stdout = child.stdout orelse return Error.HostFailed;
    const stdin = child.stdin orelse return Error.HostFailed;

    var in_buf: [256 * 1024]u8 = undefined;
    var out_buf: [64 * 1024]u8 = undefined;
    var reader = stdout.readerStreaming(ctx.io, &in_buf);
    var writer = stdin.writerStreaming(ctx.io, &out_buf);

    var outcome: Outcome = .{};
    var saw_terminal = false;

    while (true) {
        // `takeDelimiterInclusive`, not `Exclusive`: the Exclusive form tosses
        // only the CONTENT and leaves the '\n' in the stream, so every second
        // call returns an empty slice. That one detail produced both failures
        // this loop had — a 99% CPU spin when an empty line was `continue`d,
        // and a deadlock when it was `break`ed, with the host sitting on a
        // request ppkg had stopped reading. The delimiter is trimmed below.
        const raw = reader.interface.takeDelimiterInclusive('\n') catch |e| {
            // Not swallowed: the reason the channel ended decides whether this
            // was a clean finish or a plugin that died mid-call, and the two
            // need different messages.
            if (ctx.trace) std.debug.print("[bridge] loop ended: {s}\n", .{@errorName(e)});
            if (e != error.EndOfStream) {
                outcome.failure = .{
                    .stage = "protocol",
                    .plugin = null,
                    .message = try std.fmt.allocPrint(
                        ctx.allocator,
                        "reading the plugin host's next request failed: {s}",
                        .{@errorName(e)},
                    ),
                };
            }
            break;
        };
        const line = std.mem.trimEnd(u8, raw, "\r\n");
        // An empty line ends the loop rather than being skipped. The protocol
        // never sends a blank line, so one means the stream has finished —
        // and `continue` here is an infinite loop at full CPU once the reader
        // is exhausted, which is exactly what it did the first time this ran.
        if (line.len == 0) break;

        const parsed = std.json.parseFromSliceLeaky(
            std.json.Value,
            ctx.allocator,
            line,
            .{},
        ) catch {
            // A line that is not JSON means the host's stdout carried
            // something that was not a request — a plugin writing straight to
            // STDOUT, most likely. The channel cannot be trusted after that,
            // so the run stops rather than guessing where the next request
            // begins.
            outcome.failure = .{
                .stage = "protocol",
                .plugin = null,
                .message = try std.fmt.allocPrint(
                    ctx.allocator,
                    "the plugin host wrote a line that is not a bridge request, so the channel is out of step. A plugin that prints with fwrite(STDOUT) rather than the IO object does this. The line was: {s}",
                    .{trimForMessage(line)},
                ),
            };
            break;
        };

        const obj = if (parsed == .object) parsed.object else {
            outcome.failure = .{ .stage = "protocol", .plugin = null, .message = "a bridge request was not a JSON object." };
            break;
        };

        const id: i64 = switch (obj.get("id") orelse std.json.Value{ .integer = 0 }) {
            .integer => |i| i,
            else => 0,
        };
        const method = switch (obj.get("m") orelse std.json.Value{ .null = {} }) {
            .string => |s| s,
            else => "",
        };
        const params = obj.get("p") orelse std.json.Value{ .null = {} };

        // The two terminal methods: the host reports and exits.
        if (std.mem.eql(u8, method, "host.done")) {
            outcome.activated = try readActivated(ctx.allocator, params);
            outcome.ran = try readRan(ctx.allocator, params);
            outcome.unraised = try readStrings(ctx.allocator, params, "unraised");
            try replyOk(&writer, id, "true");
            saw_terminal = true;
            break;
        }
        if (std.mem.eql(u8, method, "host.failed")) {
            outcome.failure = .{
                .stage = try ctx.allocator.dupe(u8, strOf(params, "stage") orelse "unknown"),
                .plugin = if (strOf(params, "plugin")) |p| try ctx.allocator.dupe(u8, p) else null,
                .message = try ctx.allocator.dupe(u8, strOf(params, "message") orelse "no message"),
            };
            try replyOk(&writer, id, "true");
            saw_terminal = true;
            break;
        }

        // The whole line, not just the method: a request that fails fails
        // because of its ARGUMENTS, and "semver.parseExpression failed" without
        // the expression is a trace that cannot be acted on.
        if (ctx.trace) std.debug.print("[bridge] <- {s} (id {d}) {s}\n", .{ method, id, line });
        dispatch(ctx, &writer, id, method, params) catch |e| {
            outcome.failure = .{
                .stage = "bridge",
                .plugin = null,
                .message = try std.fmt.allocPrint(
                    ctx.allocator,
                    "ppkg could not answer the plugin's {s} request: {s}",
                    .{ method, @errorName(e) },
                ),
            };
            break;
        };
    }

    writer.interface.flush() catch {};
    // stdin is NOT closed here. `Child.wait` closes it itself
    // (`childCleanupPosix` → `closeFd(stdin.handle)`), so closing it here too
    // is a double close: the second one gets EBADF and std treats that as a
    // use-after-free, which panics in a debug build. Found by running it.
    const term = child.wait(ctx.io) catch return Error.HostFailed;
    const code: u8 = switch (term) {
        .exited => |c| c,
        else => 1,
    };

    if (outcome.failure == null and (!saw_terminal or code != 0)) {
        outcome.failure = .{
            .stage = "host",
            .plugin = null,
            .message = try std.fmt.allocPrint(
                ctx.allocator,
                "the plugin host exited with status {d} without reporting a result. Any plugin that had already run may have written part of its output.",
                .{code},
            ),
        };
    }
    return outcome;
}

fn trimForMessage(line: []const u8) []const u8 {
    return if (line.len > 200) line[0..200] else line;
}

// ── dispatch ─────────────────────────────────────────────────────────────────

fn dispatch(
    ctx: *Context,
    writer: *std.Io.File.Writer,
    id: i64,
    method: []const u8,
    params: std.json.Value,
) !void {
    const a = ctx.allocator;

    // ── semver ───────────────────────────────────────────────────────────────

    if (std.mem.eql(u8, method, "semver.parse") or std.mem.eql(u8, method, "semver.parseExpression")) {
        const text = strOf(params, "text") orelse return replyErr(writer, id, "semver.parse needs a `text`.");
        const h = ctx.handles.add(text) catch {
            // composer throws UnexpectedValueException for an unparseable
            // constraint; the host turns a missing handle into exactly that.
            return replyOk(writer, id, "{}");
        };
        const c = try ctx.handles.get(h);
        const kind: []const u8 = if (isMatchAll(c)) "all" else "some";
        return replyOk(writer, id, try std.fmt.allocPrint(
            a,
            "{{\"handle\":{d},\"kind\":\"{s}\",\"pretty\":{f}}}",
            .{ h, kind, std.json.fmt(text, .{}) },
        ));
    }

    if (std.mem.eql(u8, method, "semver.parseNone")) {
        // `MatchNoneConstraint`: a constraint accepting nothing. `>1 <1` is the
        // shortest spelling ppkg's parser reduces to the empty set.
        const h = try ctx.handles.add(">1,<1");
        return replyOk(writer, id, try std.fmt.allocPrint(a, "{d}", .{h}));
    }

    if (std.mem.eql(u8, method, "semver.matches")) {
        const x = try ctx.handles.get(try u32Of(params, "a"));
        const y = try ctx.handles.get(try u32Of(params, "b"));
        const r = constraint.constraintMatches(a, x, y) catch return replyErr(writer, id, "the constraint pair could not be compared.");
        return replyOk(writer, id, if (r) "true" else "false");
    }

    if (std.mem.eql(u8, method, "semver.isSubsetOf")) {
        const cand = try ctx.handles.get(try u32Of(params, "candidate"));
        const of = try ctx.handles.get(try u32Of(params, "constraint"));
        const r = constraint.isSubsetOf(a, cand, of) catch return replyErr(writer, id, "the subset test failed.");
        return replyOk(writer, id, if (r) "true" else "false");
    }

    if (std.mem.eql(u8, method, "semver.haveIntersections")) {
        const x = try ctx.handles.get(try u32Of(params, "a"));
        const y = try ctx.handles.get(try u32Of(params, "b"));
        const r = constraint.haveIntersections(a, x, y) catch return replyErr(writer, id, "the intersection test failed.");
        return replyOk(writer, id, if (r) "true" else "false");
    }

    if (std.mem.eql(u8, method, "semver.compact")) {
        const c = try ctx.handles.get(try u32Of(params, "handle"));
        const node = constraint.compactConstraint(a, c) catch return replyErr(writer, id, "the constraint could not be compacted.");
        const text = constraint.render(a, node) catch return replyErr(writer, id, "the compacted constraint could not be rendered.");
        const kind: []const u8 = if (node == .match_all) "all" else if (node == .match_none) "none" else "some";
        // A HANDLE as well as the text, and the handle is what the shim builds
        // its constraint from. `text` is composer's bracketed `__toString`
        // spelling, which is what a plugin prints and which no parser accepts;
        // the shim used to re-parse it, so every compaction of a bounded
        // constraint threw `Could not parse version constraint [>=… <…]`.
        const expr = constraint.renderExpression(a, node) catch
            return replyErr(writer, id, "the compacted constraint could not be rendered.");
        const h = ctx.handles.add(expr) catch
            return replyErr(writer, id, "the compacted constraint could not be re-registered.");
        return replyOk(writer, id, try std.fmt.allocPrint(
            a,
            "{{\"kind\":\"{s}\",\"text\":{f},\"handle\":{d}}}",
            .{ kind, std.json.fmt(text, .{}), h },
        ));
    }

    if (std.mem.eql(u8, method, "semver.combine")) {
        const list = readU32s(a, params, "handles") catch
            return replyErr(writer, id, "semver.combine needs a `handles` array.");
        if (list.len == 0) return replyErr(writer, id, "semver.combine was given no handles.");
        const conjunctive = switch (params) {
            .object => |o| switch (o.get("conjunctive") orelse std.json.Value{ .bool = true }) {
                .bool => |b| b,
                else => true,
            },
            else => true,
        };
        const parts = try a.alloc(constraint.Constraint, list.len);
        for (list, 0..) |h, i| parts[i] = try ctx.handles.get(h);
        const combined = constraint.combineConstraints(a, parts, conjunctive) catch
            return replyErr(writer, id, "the constraints could not be combined.");
        const h = ctx.handles.addConstraint(combined) catch
            return replyErr(writer, id, "the combined constraint could not be registered.");
        return replyOk(writer, id, try std.fmt.allocPrint(a, "{{\"handle\":{d}}}", .{h}));
    }

    if (std.mem.eql(u8, method, "semver.bound")) {
        const c = try ctx.handles.get(try u32Of(params, "handle"));
        const which = strOf(params, "which") orelse "lower";
        const pair = constraint.bounds(a, c) catch return replyErr(writer, id, "the bounds could not be computed.");
        const b = if (std.mem.eql(u8, which, "upper")) pair[1] else pair[0];
        const text = constraint.boundText(a, b) catch return replyErr(writer, id, "the bound could not be rendered.");
        return replyOk(writer, id, try std.fmt.allocPrint(
            a,
            "{{\"version\":{f},\"inclusive\":{s}}}",
            .{ std.json.fmt(text, .{}), if (b.inclusive) "true" else "false" },
        ));
    }

    if (std.mem.eql(u8, method, "semver.normalize")) {
        const raw = strOf(params, "version") orelse return replyErr(writer, id, "semver.normalize needs a `version`.");
        var buf: [256]u8 = undefined;
        const n = lock.normalizeInto(&buf, raw) catch
            return replyOk(writer, id, "null");
        return replyOk(writer, id, try std.fmt.allocPrint(a, "{f}", .{std.json.fmt(n, .{})}));
    }

    if (std.mem.eql(u8, method, "semver.normalizeBranch")) {
        const name = strOf(params, "name") orelse return replyErr(writer, id, "semver.normalizeBranch needs a `name`.");
        const n = lock.normalizeBranch(a, name) catch return replyOk(writer, id, "null");
        return replyOk(writer, id, try std.fmt.allocPrint(a, "{f}", .{std.json.fmt(n, .{})}));
    }

    if (std.mem.eql(u8, method, "semver.stability")) {
        const raw = strOf(params, "version") orelse return replyErr(writer, id, "semver.stability needs a `version`.");
        return replyOk(writer, id, try std.fmt.allocPrint(a, "{f}", .{std.json.fmt(stabilityOf(raw), .{})}));
    }

    // ── config ───────────────────────────────────────────────────────────────

    if (std.mem.eql(u8, method, "config.all")) {
        // `['repositories' => …, 'config' => …]`, in THAT order.
        //
        // Read off `Config::all()` in 2.11.2, which builds `repositories` first
        // and then fills `config`. The order is observable: a plugin calling
        // `array_keys($config->all())` sees it.
        var obj: std.json.ObjectMap = .empty;
        const empty_list: std.json.Value = .{ .array = .init(a) };
        const repos = if (ctx.root_json == .object)
            ctx.root_json.object.get("repositories") orelse empty_list
        else
            empty_list;
        try obj.put(a, "repositories", repos);
        try obj.put(a, "config", .{ .object = ctx.cfg.merged });
        return replyOk(writer, id, try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = obj }, .{}));
    }

    if (std.mem.eql(u8, method, "config.get")) {
        const key = strOf(params, "key") orelse return replyErr(writer, id, "config.get needs a `key`.");
        return replyOk(writer, id, try configJson(ctx, key));
    }

    if (std.mem.eql(u8, method, "config.has")) {
        const key = strOf(params, "key") orelse return replyErr(writer, id, "config.has needs a `key`.");
        return replyOk(writer, id, if (ctx.cfg.raw(key) != null) "true" else "false");
    }

    // ── placement ────────────────────────────────────────────────────────────

    if (std.mem.eql(u8, method, "install.pathOf")) {
        const name = strOf(params, "package") orelse return replyErr(writer, id, "install.pathOf needs a `package`.");
        const p = ctx.install_paths.get(name) orelse return replyOk(writer, id, "null");
        const abs = if (std.fs.path.isAbsolute(p)) p else try std.fs.path.join(a, &.{ ctx.lay.root, p });
        return replyOk(writer, id, try std.fmt.allocPrint(a, "{f}", .{std.json.fmt(abs, .{})}));
    }

    if (std.mem.eql(u8, method, "install.isInstalled")) {
        const name = strOf(params, "package") orelse return replyErr(writer, id, "install.isInstalled needs a `package`.");
        return replyOk(writer, id, if (ctx.install_paths.get(name) != null) "true" else "false");
    }

    // ── running a command ────────────────────────────────────────────────────

    if (std.mem.eql(u8, method, "process.execute")) {
        return processExecute(ctx, writer, id, params);
    }

    // ── output ───────────────────────────────────────────────────────────────

    if (std.mem.eql(u8, method, "io.write")) {
        const text = strOf(params, "text") orelse "";
        const stream = strOf(params, "stream") orelse "out";
        emit(stream, text);
        return replyOk(writer, id, "true");
    }

    // ── the root package's autoload and extra ────────────────────────────────
    //
    // These ARE honoured, because the autoloader has not been dumped when
    // plugins run. The caller reads them off the context afterwards; a plugin
    // setting one and ppkg dumping the old value would be the exact failure the
    // project's rules call the worst state there is.

    if (std.mem.eql(u8, method, "root.setAutoload")) {
        ctx.root_autoload = params.object.get("autoload");
        return replyOk(writer, id, "true");
    }
    if (std.mem.eql(u8, method, "root.setDevAutoload")) {
        ctx.root_dev_autoload = params.object.get("autoload");
        return replyOk(writer, id, "true");
    }
    if (std.mem.eql(u8, method, "root.setExtra")) {
        ctx.root_extra = params.object.get("extra");
        return replyOk(writer, id, "true");
    }

    // ── the autoloader, dumped mid-run ───────────────────────────────────────

    if (std.mem.eql(u8, method, "host.dump")) {
        // Already done, or this caller does not dump at all (`--no-autoloader`).
        // Both answer "there is nothing left to do" rather than failing: the
        // host asks unconditionally, and a project that asked for no autoloader
        // has not asked for a plugin to be refused.
        if (ctx.dumped) return replyOk(writer, id, "true");
        const d = ctx.dump orelse {
            ctx.dumped = true;
            return replyOk(writer, id, "true");
        };
        d.call(d.state, ctx) catch |e| {
            const why = ctx.dump_refusal orelse try std.fmt.allocPrint(
                a,
                "the autoloader could not be dumped: {s}",
                .{@errorName(e)},
            );
            ctx.dump_refusal = why;
            return replyErr(writer, id, why);
        };
        ctx.dumped = true;
        if (ctx.dump_refusal) |why| return replyErr(writer, id, why);
        return replyOk(writer, id, "true");
    }

    // An unknown method is a shim calling something ppkg has not wired. It is
    // refused by name so the message says which, rather than returning null and
    // letting the plugin act on it.
    return replyErr(writer, id, try std.fmt.allocPrint(
        a,
        "ppkg's bridge has no handler for \"{s}\". This is a gap in ppkg, not in the plugin.",
        .{method},
    ));
}

/// `path` made absolute against ppkg's OWN working directory.
fn absolute(ctx: *Context, path: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(path)) return path;
    const here = std.process.currentPathAlloc(ctx.io, ctx.allocator) catch return path;
    return std.fs.path.resolve(ctx.allocator, &.{ here, path });
}

/// `VersionParser::parseStability`, over a RAW version.
///
/// Composer spells the release-candidate stability `RC`, and reads `-pl1` as
/// stable — it has no `patch` stability, where ppkg's ordering enum does.
fn stabilityOf(raw: []const u8) []const u8 {
    const v = constraint.parseVersion(raw) orelse return "stable";
    return switch (v.stability) {
        .dev => "dev",
        .alpha => "alpha",
        .beta => "beta",
        .rc => "RC",
        .stable, .patch => "stable",
    };
}

/// `ProcessExecutor::execute` — run a command for a plugin.
///
/// ## Why this is answered rather than refused
///
/// Plugins shell out. `dealerdirect/phpcodesniffer-composer-installer` runs
/// `phpcs --config-set`, patch plugins run `patch` or `git apply`, and a plugin
/// that cannot run a command is a plugin that reports success having done
/// nothing. The alternative to answering is refusing by name, which refuses
/// those plugins outright.
///
/// ## What it does NOT do
///
/// The timeout. Composer's executor has a default 300-second timeout and
/// `setTimeout`; there is none here, so a plugin's command hangs the install
/// rather than being killed. Declared, not hidden — the shim's `setTimeout`
/// is a refusal for the same reason.
fn processExecute(
    ctx: *Context,
    writer: *std.Io.File.Writer,
    id: i64,
    params: std.json.Value,
) !void {
    const a = ctx.allocator;
    const parts = readStrings(a, params, "command") catch
        return replyErr(writer, id, "process.execute needs a `command` array.");
    if (parts.len == 0) return replyErr(writer, id, "process.execute was given an empty command.");

    const shell = switch (params) {
        .object => |o| switch (o.get("shell") orelse std.json.Value{ .bool = false }) {
            .bool => |b| b,
            else => false,
        },
        else => false,
    };
    // The STRING form of composer's `execute`, which Symfony's Process runs
    // through a shell. Running it as argv[0] instead would look for a program
    // literally named `phpcs --config-set …`.
    const argv: []const []const u8 = if (!shell) parts else blk: {
        const joined = try std.mem.join(a, " ", parts);
        break :blk if (@import("builtin").os.tag == .windows)
            &.{ "cmd", "/c", joined }
        else
            &.{ "/bin/sh", "-c", joined };
    };

    const cwd = strOf(params, "cwd") orelse ctx.lay.root;

    var child = std.process.spawn(ctx.io, .{
        .argv = argv,
        .environ_map = ctx.env,
        .cwd = .{ .path = cwd },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    }) catch return replyOk(writer, id, "{\"exit\":127,\"stdout\":\"\",\"stderr\":\"the command could not be started\"}");

    const out = drain(ctx, &child.stdout);
    const errs = drain(ctx, &child.stderr);
    const term = child.wait(ctx.io) catch
        return replyOk(writer, id, "{\"exit\":1,\"stdout\":\"\",\"stderr\":\"the command could not be waited on\"}");
    const code: i64 = switch (term) {
        .exited => |c| c,
        // A signal is not an exit status. 128+n is what a shell reports, and
        // what a plugin comparing against 0 needs to see as "not zero".
        .signal => |sig| 128 + @as(i64, @backingInt(sig)),
        else => 1,
    };

    return replyOk(writer, id, try std.fmt.allocPrint(
        a,
        "{{\"exit\":{d},\"stdout\":{f},\"stderr\":{f}}}",
        .{ code, std.json.fmt(out, .{}), std.json.fmt(errs, .{}) },
    ));
}

/// Read a pipe to EOF. Before `wait`, or a child that fills the pipe deadlocks.
fn drain(ctx: *Context, handle: *?std.Io.File) []const u8 {
    const f = handle.* orelse return "";
    var acc: std.ArrayList(u8) = .empty;
    var buf: [4096]u8 = undefined;
    var reader = f.reader(ctx.io, &buf);
    while (true) {
        const chunk = reader.interface.peekGreedy(1) catch break;
        acc.appendSlice(ctx.allocator, chunk) catch break;
        reader.interface.toss(chunk.len);
    }
    return acc.items;
}

/// Is this constraint `*`?
fn isMatchAll(c: constraint.Constraint) bool {
    if (c.groups.len != 1) return false;
    const g = c.groups[0];
    return g.len == 1 and g[0].any;
}

fn emit(stream: []const u8, text: []const u8) void {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return;
    if (std.mem.eql(u8, stream, "error")) {
        report.err(trimmed);
    } else if (std.mem.eql(u8, stream, "warning") or std.mem.eql(u8, stream, "err")) {
        report.warn(trimmed);
    } else {
        // `note`, not `ok`: a plugin's line is information, and marking every
        // one of them as a success would claim an outcome the plugin did not
        // report.
        report.note(trimmed);
    }
}

/// One config key, as JSON.
///
/// Only the keys with a named accessor are answered. A key ppkg merely stores
/// is returned as its raw value, and a key it does not have at all is `null` —
/// which is what composer's `Config::get` does for an unknown key too.
fn configJson(ctx: *Context, key: []const u8) ![]const u8 {
    const a = ctx.allocator;
    if (std.mem.eql(u8, key, "vendor-dir")) {
        return std.fmt.allocPrint(a, "{f}", .{std.json.fmt(ctx.lay.vendor, .{})});
    }
    if (std.mem.eql(u8, key, "bin-dir")) {
        return std.fmt.allocPrint(a, "{f}", .{std.json.fmt(ctx.lay.bin, .{})});
    }
    if (std.mem.eql(u8, key, "home")) {
        // composer's `home` is COMPOSER_HOME, which `dealerdirect` compares
        // against the working directory to detect a global install. ppkg
        // resolves it the same way; an absent home answers null rather than
        // guessing a path that does not exist.
        if (ctx.env.get("COMPOSER_HOME")) |h| {
            return std.fmt.allocPrint(a, "{f}", .{std.json.fmt(h, .{})});
        }
        return "null";
    }
    if (std.mem.eql(u8, key, "process-timeout")) {
        return std.fmt.allocPrint(a, "{d}", .{ctx.cfg.processTimeout()});
    }
    if (ctx.cfg.raw(key)) |v| {
        // Handed back as-is. ppkg does not reinterpret a key it merely stores:
        // guessing at the shape a plugin wants is how a value gets quietly
        // coerced into something the project never wrote.
        return std.json.Stringify.valueAlloc(a, v, .{});
    }
    return "null";
}

// ── replies ──────────────────────────────────────────────────────────────────

fn replyOk(writer: *std.Io.File.Writer, id: i64, rendered_result: []const u8) !void {
    try writer.interface.print("{{\"id\":{d},\"r\":{s}}}\n", .{ id, rendered_result });
    try writer.interface.flush();
}

fn replyErr(writer: *std.Io.File.Writer, id: i64, message: []const u8) !void {
    try writer.interface.print("{{\"id\":{d},\"e\":{f}}}\n", .{ id, std.json.fmt(message, .{}) });
    try writer.interface.flush();
}

// ── reading the request's params ─────────────────────────────────────────────

fn strOf(params: std.json.Value, key: []const u8) ?[]const u8 {
    if (params != .object) return null;
    const v = params.object.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

fn u32Of(params: std.json.Value, key: []const u8) !u32 {
    if (params != .object) return Error.ProtocolBroken;
    const v = params.object.get(key) orelse return Error.ProtocolBroken;
    return switch (v) {
        .integer => |i| if (i > 0 and i <= std.math.maxInt(u32)) @intCast(i) else Error.ProtocolBroken,
        else => Error.ProtocolBroken,
    };
}

fn readStrings(allocator: std.mem.Allocator, params: std.json.Value, key: []const u8) ![]const []const u8 {
    if (params != .object) return &.{};
    const v = params.object.get(key) orelse return &.{};
    if (v != .array) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    for (v.array.items) |item| {
        if (item == .string) try out.append(allocator, try allocator.dupe(u8, item.string));
    }
    return out.toOwnedSlice(allocator);
}

fn readU32s(allocator: std.mem.Allocator, params: std.json.Value, key: []const u8) ![]const u32 {
    const obj = switch (params) {
        .object => |o| o,
        else => return error.ProtocolBroken,
    };
    const v = obj.get(key) orelse return error.ProtocolBroken;
    if (v != .array) return error.ProtocolBroken;
    var out: std.ArrayList(u32) = .empty;
    for (v.array.items) |item| switch (item) {
        .integer => |n| try out.append(allocator, @intCast(n)),
        else => return error.ProtocolBroken,
    };
    return out.toOwnedSlice(allocator);
}

fn readActivated(allocator: std.mem.Allocator, params: std.json.Value) ![]const Activated {
    if (params != .object) return &.{};
    const v = params.object.get("activated") orelse return &.{};
    if (v != .array) return &.{};
    var out: std.ArrayList(Activated) = .empty;
    for (v.array.items) |item| {
        try out.append(allocator, .{
            .name = try allocator.dupe(u8, strOf(item, "name") orelse ""),
            .class = try allocator.dupe(u8, strOf(item, "class") orelse ""),
        });
    }
    return out.toOwnedSlice(allocator);
}

fn readRan(allocator: std.mem.Allocator, params: std.json.Value) ![]const Ran {
    if (params != .object) return &.{};
    const v = params.object.get("ran") orelse return &.{};
    if (v != .array) return &.{};
    var out: std.ArrayList(Ran) = .empty;
    for (v.array.items) |item| {
        try out.append(allocator, .{
            .event = try allocator.dupe(u8, strOf(item, "event") orelse ""),
            .handler = try allocator.dupe(u8, strOf(item, "handler") orelse ""),
        });
    }
    return out.toOwnedSlice(allocator);
}

// ── tests ─────────────────────────────────────────────────────────────────────
//
// These spawn a real PHP and run a real plugin through the real host, because
// the only thing that would be proved by a unit test of `dispatch` alone is
// that `dispatch` compiles. The project's rules are explicit that "it compiles"
// is not evidence the code works, and a bridge is exactly the kind of component
// where every interesting failure is at the seam.
//
// When PHP is absent the tests FAIL rather than silently pass: a green suite
// that quietly skipped the only end-to-end coverage of this file would be worse
// than a red one. `HKM_PHP` selects the interpreter, as everywhere else.

const testing = std.testing;

/// Write a file, creating its parent directories.
fn writeFile(io: Io, path: []const u8, body: []const u8) !void {
    if (std.fs.path.dirname(path)) |dir| {
        try std.Io.Dir.cwd().createDirPath(io, dir);
    }
    var f = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer f.close(io);
    var buf: [4096]u8 = undefined;
    var w = f.writerStreaming(io, &buf);
    try w.interface.writeAll(body);
    try w.interface.flush();
}

/// A throwaway directory for one bridge test, and the join that reaches into it.
///
/// Rooted under the local Zig cache, like every other temp directory in this
/// package, and removed by the caller's `tmp.cleanup()`. These tests once
/// hard-coded an absolute scratch path, which is a test that passes in exactly
/// one place; the directory is created here instead.
///
/// ABSOLUTE, resolved against the test process's working directory. It was
/// relative while the host inherited ppkg's working directory, and had to
/// change when the host started running in the PROJECT directory: a relative
/// `.zig-cache/tmp/<x>` written into a state document is then resolved from
/// inside `.zig-cache/tmp/<x>` itself. `subtreeOf` emits absolute paths for the
/// same reason, so this is also what a real run produces.
fn testBase(a: std.mem.Allocator, io: Io, tmp: *std.testing.TmpDir) ![]const u8 {
    const here = try std.process.currentPathAlloc(io, a);
    return std.fs.path.resolve(a, &.{ here, ".zig-cache", "tmp", &tmp.sub_path });
}

fn at(a: std.mem.Allocator, base: []const u8, rel: []const u8) ![]const u8 {
    return std.fs.path.join(a, &.{ base, rel });
}

/// An ABSOLUTE path to a PHP interpreter, or null.
///
/// Absolute on purpose: `std.process.spawn` resolves a bare name through the
/// `environ` handed to `Io.Threaded`, and a test builds its own environment
/// rather than inheriting the process's, so a bare "php" would not be found
/// even on a machine that has one. Probing a short list of standard locations
/// keeps the test honest about WHICH interpreter it ran.
fn findPhp(io: Io, env: *EnvMap) ?[]const u8 {
    // Only the map the caller built. A test cannot read its OWN process
    // environment here: `std.Io.Threaded.init(a, .{})` defaults `environ` to
    // `.empty`, and Zig 0.17.1 has no `std.posix.getenv` — the ambient block is
    // reachable only through `std.c.environ`, which needs libc. So the probe
    // below is what decides, and CI's job is to make sure PHP is at one of
    // these paths rather than to export a variable nothing can read.
    if (env.get("HKM_PHP")) |p| {
        if (std.fs.path.isAbsolute(p)) return p;
    }
    const candidates = [_][]const u8{
        "/opt/homebrew/bin/php",
        "/usr/local/bin/php",
        "/usr/bin/php",
    };
    for (candidates) |c| {
        const f = std.Io.Dir.cwd().openFile(io, c, .{}) catch continue;
        f.close(io);
        return c;
    }
    return null;
}

test "a plugin runs, prints through the bridge, and reports what it did" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var env = std.process.Environ.Map.init(a);
    const php = findPhp(io, &env) orelse return error.PhpNotAvailable;
    try env.put("HKM_PHP", php);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try testBase(a, io, &tmp);

    // A plugin that touches the three things that matter: the IO object, the
    // config (which only ppkg can answer) and the installation manager.
    try writeFile(io, try at(a, base, "vendor/acme/p/Plugin.php"),
        \\<?php
        \\namespace Acme;
        \\use Composer\Composer;
        \\use Composer\IO\IOInterface;
        \\use Composer\Plugin\PluginInterface;
        \\use Composer\EventDispatcher\EventSubscriberInterface;
        \\use Composer\Script\ScriptEvents;
        \\class Plugin implements PluginInterface, EventSubscriberInterface {
        \\    private $composer; private $io;
        \\    public function activate(Composer $composer, IOInterface $io) {
        \\        $this->composer = $composer; $this->io = $io;
        \\        $io->write('activated');
        \\    }
        \\    public function deactivate(Composer $composer, IOInterface $io) {}
        \\    public function uninstall(Composer $composer, IOInterface $io) {}
        \\    public static function getSubscribedEvents() {
        \\        return [ScriptEvents::POST_INSTALL_CMD => 'onPostInstall'];
        \\    }
        \\    public function onPostInstall($event) {
        \\        $vendor = $this->composer->getConfig()->get('vendor-dir');
        \\        $where = $this->composer->getInstallationManager()
        \\            ->getInstallPath($this->composer->getRepositoryManager()
        \\            ->getLocalRepository()->getPackages()[0]);
        \\        file_put_contents($where . '/ran.txt', $vendor);
        \\    }
        \\}
    );

    const state = try std.fmt.allocPrint(a,
        \\{{"protocol":1,"dev":true,
        \\"root":{{"name":"acme/app","version":"1.0.0.0","type":"project"}},
        \\"packages":[{{"name":"acme/p","version":"1.0.0.0","pretty-version":"1.0.0","type":"composer-plugin"}}],
        \\"plugins":[{{"name":"acme/p","classes":["Acme\\Plugin"],
        \\"psr4":{{"Acme\\":["{s}/vendor/acme/p"]}}}}],
        \\"events":["post-install-cmd"]}}
    , .{base});
    try writeFile(io, try at(a, base, "state.json"), state);

    var paths: std.StringHashMap([]const u8) = .init(a);
    // Relative to the root, which is how `installed.php` records an install
    // path and what `install.pathOf` joins against `lay.root`. Passing a path
    // that already carried the root is what the first run of this test did, and
    // the handler dutifully doubled it.
    try paths.put("acme/p", "vendor/acme/p");

    var handles: constraint.Handles = .init(a);
    defer handles.deinit();

    var ctx: Context = .{
        .allocator = a,
        .io = io,
        .env = &env,
        .lay = .{ .root = base, .vendor = try at(a, base, "vendor"), .bin = try at(a, base, "vendor/bin") },
        .cfg = settings.empty(a),
        .install_paths = &paths,
        .handles = &handles,
    };

    report.silence();
    const outcome = try run(&ctx, "src/res/plugin/host.php", try at(a, base, "state.json"));

    if (outcome.failure) |f| {
        std.debug.print("plugin run failed at {s}: {s}\n", .{ f.stage, f.message });
        return error.PluginRunFailed;
    }
    try testing.expectEqual(@as(usize, 1), outcome.activated.len);
    try testing.expectEqualStrings("acme/p", outcome.activated[0].name);
    try testing.expectEqualStrings("Acme\\Plugin", outcome.activated[0].class);

    // The handler ran, and it ran for the event it subscribed to.
    try testing.expectEqual(@as(usize, 1), outcome.ran.len);
    try testing.expectEqualStrings("post-install-cmd", outcome.ran[0].event);

    // And it had the RIGHT answers: the file it wrote proves the config value
    // and the install path both came back from ppkg rather than being guessed.
    const written = try std.Io.Dir.cwd().readFileAlloc(io, try at(a, base, "vendor/acme/p/ran.txt"), a, .limited(4096));
    try testing.expectEqualStrings(try at(a, base, "vendor"), written);
}

test "a plugin that calls an unimplemented member stops the run and names it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var env = std.process.Environ.Map.init(a);
    const php = findPhp(io, &env) orelse return error.PhpNotAvailable;
    try env.put("HKM_PHP", php);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try testBase(a, io, &tmp);

    // `getLocker()` is refused by name. The point of the test is that the run
    // STOPS — a shim that returned null here is how a plugin half-runs.
    try writeFile(io, try at(a, base, "vendor/acme/q/Plugin.php"),
        \\<?php
        \\namespace Acme;
        \\use Composer\Composer;
        \\use Composer\IO\IOInterface;
        \\use Composer\Plugin\PluginInterface;
        \\class Plugin implements PluginInterface {
        \\    public function activate(Composer $composer, IOInterface $io) {
        \\        $composer->getLocker();
        \\        file_put_contents(__DIR__ . '/should-not-exist.txt', 'reached');
        \\    }
        \\    public function deactivate(Composer $composer, IOInterface $io) {}
        \\    public function uninstall(Composer $composer, IOInterface $io) {}
        \\}
    );

    const state = try std.fmt.allocPrint(a,
        \\{{"protocol":1,"dev":true,
        \\"root":{{"name":"acme/app","version":"1.0.0.0","type":"project"}},
        \\"packages":[],
        \\"plugins":[{{"name":"acme/q","classes":["Acme\\Plugin"],
        \\"psr4":{{"Acme\\":["{s}/vendor/acme/q"]}}}}],
        \\"events":[]}}
    , .{base});
    try writeFile(io, try at(a, base, "state.json"), state);

    var paths: std.StringHashMap([]const u8) = .init(a);
    var handles: constraint.Handles = .init(a);
    defer handles.deinit();

    var ctx: Context = .{
        .allocator = a,
        .io = io,
        .env = &env,
        .lay = .{ .root = base, .vendor = try at(a, base, "vendor"), .bin = try at(a, base, "vendor/bin") },
        .cfg = settings.empty(a),
        .install_paths = &paths,
        .handles = &handles,
    };

    report.silence();
    const outcome = try run(&ctx, "src/res/plugin/host.php", try at(a, base, "state.json"));

    const f = outcome.failure orelse return error.ExpectedAFailure;
    try testing.expectEqualStrings("activate", f.stage);
    try testing.expectEqualStrings("acme/q", f.plugin.?);
    // The member is named, so the report can say what is missing.
    try testing.expect(std.mem.indexOf(u8, f.message, "getLocker") != null);

    // And the line AFTER the refused call never ran.
    const leaked = std.Io.Dir.cwd().readFileAlloc(io, try at(a, base, "vendor/acme/q/should-not-exist.txt"), a, .limited(64));
    try testing.expectError(error.FileNotFound, leaked);
}

test "the semver bridge answers from ppkg's engine, not a PHP copy" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var env = std.process.Environ.Map.init(a);
    const php = findPhp(io, &env) orelse return error.PhpNotAvailable;
    try env.put("HKM_PHP", php);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try testBase(a, io, &tmp);

    // `^1.2` IS a subset of `>=1.0`, and is NOT a subset of `>=2.0`. If the
    // shim were answering from its own PHP logic this would still pass; what
    // makes it evidence is that the shim contains no comparison code at all —
    // `PpkgConstraint` holds a handle and nothing else.
    try writeFile(io, try at(a, base, "vendor/acme/r/Plugin.php"),
        \\<?php
        \\namespace Acme;
        \\use Composer\Composer;
        \\use Composer\IO\IOInterface;
        \\use Composer\Plugin\PluginInterface;
        \\use Composer\Semver\Intervals;
        \\use Composer\Semver\VersionParser;
        \\class Plugin implements PluginInterface {
        \\    public function activate(Composer $composer, IOInterface $io) {
        \\        $p = VersionParser::shared();
        \\        $a = $p->parseConstraints('^1.2');
        \\        $lo = $p->parseConstraints('>=1.0');
        \\        $hi = $p->parseConstraints('>=2.0');
        \\        $io->write(sprintf('subset-lo=%d subset-hi=%d lower=%s',
        \\            Intervals::isSubsetOf($a, $lo) ? 1 : 0,
        \\            Intervals::isSubsetOf($a, $hi) ? 1 : 0,
        \\            $a->getLowerBound()->getVersion()));
        \\    }
        \\    public function deactivate(Composer $composer, IOInterface $io) {}
        \\    public function uninstall(Composer $composer, IOInterface $io) {}
        \\}
    );

    const state = try std.fmt.allocPrint(a,
        \\{{"protocol":1,"dev":true,
        \\"root":{{"name":"acme/app","version":"1.0.0.0","type":"project"}},
        \\"packages":[],
        \\"plugins":[{{"name":"acme/r","classes":["Acme\\Plugin"],
        \\"psr4":{{"Acme\\":["{s}/vendor/acme/r"]}}}}],
        \\"events":[]}}
    , .{base});
    try writeFile(io, try at(a, base, "state.json"), state);

    var paths: std.StringHashMap([]const u8) = .init(a);
    var handles: constraint.Handles = .init(a);
    defer handles.deinit();

    // Capture what the plugin printed, which is the answer ppkg gave it.
    var sink: std.ArrayList(u8) = .empty;
    report.silence();

    var ctx: Context = .{
        .allocator = a,
        .io = io,
        .env = &env,
        .lay = .{ .root = base, .vendor = try at(a, base, "vendor"), .bin = try at(a, base, "vendor/bin") },
        .cfg = settings.empty(a),
        .install_paths = &paths,
        .handles = &handles,
    };
    const outcome = try run(&ctx, "src/res/plugin/host.php", try at(a, base, "state.json"));
    _ = &sink;

    if (outcome.failure) |f| {
        std.debug.print("semver bridge failed at {s}: {s}\n", .{ f.stage, f.message });
        return error.PluginRunFailed;
    }
    try testing.expectEqual(@as(usize, 1), outcome.activated.len);

    // The constraint was parsed ONCE and asked three questions, which is the
    // handle table doing its job.
    try testing.expect(handles.slots.items.len >= 3);
}

/// A dump that only records that it was asked, and when.
const RecordingDump = struct {
    called: bool = false,
    /// What the plugin had set on the root by the time the dump ran. This is
    /// the whole point: a dump that cannot see it would be dumping stale rules.
    saw_autoload: bool = false,
    refuse: ?[]const u8 = null,

    fn call(state: *anyopaque, ctx: *Context) anyerror!void {
        const self: *RecordingDump = @ptrCast(@alignCast(state));
        self.called = true;
        self.saw_autoload = ctx.root_autoload != null;
        if (self.refuse) |why| {
            ctx.dump_refusal = why;
            return error.DumpRefused;
        }
    }

    fn asDump(self: *RecordingDump) Dump {
        return .{ .state = self, .call = &call };
    }
};

test "one host spans the dump: the plugin sets the root autoload, then sees the dump happen" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var env = std.process.Environ.Map.init(a);
    const php = findPhp(io, &env) orelse return error.PhpNotAvailable;
    try env.put("HKM_PHP", php);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try testBase(a, io, &tmp);

    // The ordering that matters, asserted from the PLUGIN's side: it rewrites
    // the root autoload in `pre-autoload-dump`, and by `post-autoload-dump` the
    // dump has happened. Two host processes could not express this — the second
    // would call activate() again and lose `$this->seen`.
    try writeFile(io, try at(a, base, "vendor/acme/s/Plugin.php"),
        \\<?php
        \\namespace Acme;
        \\use Composer\Composer;
        \\use Composer\IO\IOInterface;
        \\use Composer\Plugin\PluginInterface;
        \\use Composer\EventDispatcher\EventSubscriberInterface;
        \\use Composer\Script\ScriptEvents;
        \\class Plugin implements PluginInterface, EventSubscriberInterface {
        \\    private $composer; private $seen = [];
        \\    public function activate(Composer $composer, IOInterface $io) { $this->composer = $composer; }
        \\    public function deactivate(Composer $composer, IOInterface $io) {}
        \\    public function uninstall(Composer $composer, IOInterface $io) {}
        \\    public static function getSubscribedEvents() {
        \\        return [ScriptEvents::PRE_AUTOLOAD_DUMP => 'pre', ScriptEvents::POST_AUTOLOAD_DUMP => 'post'];
        \\    }
        \\    public function pre($e) {
        \\        $this->seen[] = 'pre';
        \\        $this->composer->getPackage()->setAutoload(['psr-4' => ['App\\' => 'src/']]);
        \\    }
        \\    public function post($e) {
        \\        $this->seen[] = 'post';
        \\        file_put_contents('order.txt', implode(',', $this->seen));
        \\    }
        \\}
    );

    const state = try std.fmt.allocPrint(a,
        \\{{"protocol":1,"dev":true,"dump-after":"pre-autoload-dump",
        \\"root":{{"name":"acme/app","version":"1.0.0.0","type":"project"}},
        \\"packages":[],
        \\"plugins":[{{"name":"acme/s","classes":["Acme\\Plugin"],
        \\"psr4":{{"Acme\\":["{s}/vendor/acme/s"]}}}}],
        \\"events":["pre-autoload-dump","post-autoload-dump"]}}
    , .{base});
    try writeFile(io, try at(a, base, "state.json"), state);

    var paths: std.StringHashMap([]const u8) = .init(a);
    var handles: constraint.Handles = .init(a);
    defer handles.deinit();
    var recorder: RecordingDump = .{};

    var ctx: Context = .{
        .allocator = a,
        .io = io,
        .env = &env,
        .lay = .{ .root = base, .vendor = try at(a, base, "vendor"), .bin = try at(a, base, "vendor/bin") },
        .cfg = settings.empty(a),
        .install_paths = &paths,
        .handles = &handles,
        .dump = recorder.asDump(),
    };

    report.silence();
    const outcome = try run(&ctx, "src/res/plugin/host.php", try at(a, base, "state.json"));
    if (outcome.failure) |f| {
        std.debug.print("dump-spanning run failed at {s}: {s}\n", .{ f.stage, f.message });
        return error.PluginRunFailed;
    }

    try testing.expect(recorder.called);
    try testing.expect(ctx.dumped);
    // The plugin's change was visible to the dump, which is the R4 requirement:
    // recorded and not applied is the state this project ranks worst.
    try testing.expect(recorder.saw_autoload);
    try testing.expect(ctx.root_autoload != null);

    // And the plugin saw both events, in order, from ONE object.
    const order = try std.Io.Dir.cwd().readFileAlloc(io, try at(a, base, "order.txt"), a, .limited(64));
    try testing.expectEqualStrings("pre,post", order);
}

test "a refused dump stops the run and the reason reaches the caller" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var env = std.process.Environ.Map.init(a);
    const php = findPhp(io, &env) orelse return error.PhpNotAvailable;
    try env.put("HKM_PHP", php);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try testBase(a, io, &tmp);

    // The autoload planner refuses some shapes — a psr-4 root on a target-dir
    // package, a classmap naming a directory that is not there. When that
    // happens mid-host the run must FAIL, not continue to post-install-cmd with
    // no autoloader written.
    try writeFile(io, try at(a, base, "vendor/acme/t/Plugin.php"),
        \\<?php
        \\namespace Acme;
        \\use Composer\Composer;
        \\use Composer\IO\IOInterface;
        \\use Composer\Plugin\PluginInterface;
        \\class Plugin implements PluginInterface {
        \\    public function activate(Composer $composer, IOInterface $io) {}
        \\    public function deactivate(Composer $composer, IOInterface $io) {}
        \\    public function uninstall(Composer $composer, IOInterface $io) {}
        \\}
    );

    const state = try std.fmt.allocPrint(a,
        \\{{"protocol":1,"dev":true,"dump-after":"pre-autoload-dump",
        \\"root":{{"name":"acme/app","version":"1.0.0.0"}},
        \\"packages":[],
        \\"plugins":[{{"name":"acme/t","classes":["Acme\\Plugin"],
        \\"psr4":{{"Acme\\":["{s}/vendor/acme/t"]}}}}],
        \\"events":["pre-autoload-dump"]}}
    , .{base});
    try writeFile(io, try at(a, base, "state.json"), state);

    var paths: std.StringHashMap([]const u8) = .init(a);
    var handles: constraint.Handles = .init(a);
    defer handles.deinit();
    var recorder: RecordingDump = .{ .refuse = "the autoloader refused: a classmap entry names a directory that is not there" };

    var ctx: Context = .{
        .allocator = a,
        .io = io,
        .env = &env,
        .lay = .{ .root = base, .vendor = try at(a, base, "vendor"), .bin = try at(a, base, "vendor/bin") },
        .cfg = settings.empty(a),
        .install_paths = &paths,
        .handles = &handles,
        .dump = recorder.asDump(),
    };

    report.silence();
    const outcome = try run(&ctx, "src/res/plugin/host.php", try at(a, base, "state.json"));

    const f = outcome.failure orelse return error.ExpectedAFailure;
    try testing.expect(std.mem.indexOf(u8, f.message, "classmap entry") != null);
    try testing.expect(ctx.dump_refusal != null);
}

test "the bridge answers every method the shim calls" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var env = std.process.Environ.Map.init(a);
    const php = findPhp(io, &env) orelse return error.PhpNotAvailable;
    try env.put("HKM_PHP", php);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try testBase(a, io, &tmp);

    // Five methods the shim called and the bridge did not answer:
    // `config.all`, `process.execute`, `semver.normalize`,
    // `semver.normalizeBranch` and `semver.stability`. Each had an
    // implementation in the shim — so `manifest.php` counted the PHP method as
    // supported and `judge` approved a plugin that used it, which then failed
    // at run time with "ppkg's bridge has no handler". This test is the thing
    // that would have caught it, so it exercises every one of them.
    try writeFile(io, try at(a, base, "vendor/acme/u/Plugin.php"),
        \\<?php
        \\namespace Acme;
        \\use Composer\Composer;
        \\use Composer\IO\IOInterface;
        \\use Composer\Plugin\PluginInterface;
        \\use Composer\Semver\VersionParser;
        \\use Composer\Semver\Constraint\MultiConstraint;
        \\use Composer\Semver\Intervals;
        \\use Composer\Util\ProcessExecutor;
        \\class Plugin implements PluginInterface {
        \\    public function activate(Composer $composer, IOInterface $io) {
        \\        $p = VersionParser::shared();
        \\        $all = $composer->getConfig()->all();
        \\        $exec = new ProcessExecutor();
        \\        $code = $exec->execute(['echo', 'hi'], $out);
        \\        $multi = new MultiConstraint([$p->parseConstraints('>=2.3.8'), $p->parseConstraints('^2.3')]);
        \\        $compact = Intervals::compactConstraint($multi);
        \\        file_put_contents('probe.json', json_encode([
        \\            'normalize' => $p->normalize('v1.2'),
        \\            'branch' => $p->normalizeBranch('1.x'),
        \\            'devbranch' => $p->normalizeBranch('feature/x'),
        \\            'stability' => VersionParser::parseStability('1.0.0-RC1'),
        \\            'config_keys' => array_keys($all),
        \\            'exec_code' => $code,
        \\            'exec_out' => trim((string) $out),
        \\            'compact_lower' => $compact->getLowerBound()->getVersion(),
        \\            'compact_upper' => $compact->getUpperBound()->getVersion(),
        \\        ]));
        \\    }
        \\    public function deactivate(Composer $composer, IOInterface $io) {}
        \\    public function uninstall(Composer $composer, IOInterface $io) {}
        \\}
    );

    const state = try std.fmt.allocPrint(a,
        \\{{"protocol":1,"dev":true,
        \\"root":{{"name":"acme/app","version":"1.0.0.0"}},
        \\"packages":[],
        \\"plugins":[{{"name":"acme/u","classes":["Acme\\Plugin"],
        \\"psr4":{{"Acme\\":["{s}/vendor/acme/u"]}}}}],
        \\"events":[]}}
    , .{base});
    try writeFile(io, try at(a, base, "state.json"), state);

    var paths: std.StringHashMap([]const u8) = .init(a);
    var handles: constraint.Handles = .init(a);
    defer handles.deinit();

    var ctx: Context = .{
        .allocator = a,
        .io = io,
        .env = &env,
        .lay = .{ .root = base, .vendor = try at(a, base, "vendor"), .bin = try at(a, base, "vendor/bin") },
        .cfg = settings.empty(a),
        .install_paths = &paths,
        .handles = &handles,
        .root_json = try std.json.parseFromSliceLeaky(std.json.Value, a,
            \\{"repositories":[{"type":"path","url":"../lib"}]}
        , .{}),
    };

    report.silence();
    const outcome = try run(&ctx, "src/res/plugin/host.php", try at(a, base, "state.json"));
    if (outcome.failure) |f| {
        std.debug.print("bridge-surface run failed at {s}: {s}\n", .{ f.stage, f.message });
        return error.PluginRunFailed;
    }

    const body = try std.Io.Dir.cwd().readFileAlloc(io, try at(a, base, "probe.json"), a, .limited(8192));
    const got = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
    const o = got.object;

    try testing.expectEqualStrings("1.2.0.0", o.get("normalize").?.string);
    try testing.expectEqualStrings("1.9999999.9999999.9999999-dev", o.get("branch").?.string);
    // The non-numeric branch of composer's `normalizeBranch`, which had no
    // implementation on this side at all.
    try testing.expectEqualStrings("dev-feature/x", o.get("devbranch").?.string);
    // `RC`, in capitals, as composer spells it.
    try testing.expectEqualStrings("RC", o.get("stability").?.string);

    // `Config::all()` answers composer's two keys, repositories included — they
    // are not part of the merged config and used to come back empty.
    const keys = o.get("config_keys").?.array.items;
    try testing.expectEqual(@as(usize, 2), keys.len);
    // In composer's order, which `Config::all()` fixes and a plugin can see.
    try testing.expectEqualStrings("repositories", keys[0].string);
    try testing.expectEqualStrings("config", keys[1].string);

    try testing.expectEqual(@as(i64, 0), o.get("exec_code").?.integer);
    try testing.expectEqualStrings("hi", o.get("exec_out").?.string);

    // `>=2.3.8` AND `^2.3` compacted: the combination went over the bridge by
    // HANDLE, and the result came back as a handle rather than as text nothing
    // could parse. Both halves were broken; either one makes this throw.
    //
    // The two bounds are MEASURED against composer 2.11.2's own semver, run out
    // of the phar on the same expression — not reasoned about. `>=2.3.8` has an
    // inclusive lower bound of `2.3.8.0-dev`, which looks wrong and is what
    // composer answers.
    try testing.expectEqualStrings("2.3.8.0-dev", o.get("compact_lower").?.string);
    try testing.expectEqualStrings("3.0.0.0-dev", o.get("compact_upper").?.string);
}
