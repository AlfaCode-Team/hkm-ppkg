//! The standalone binary's terminal — where `report`'s calls land when nothing
//! is hosting the package.
//!
//! It draws the same shape the hkm launcher does (a gutter, a title, a closing
//! line) so `ppkg install` and `hkm ppkg install` read alike, and it follows
//! the same stream rules, each of which exists because its absence was a bug:
//!
//!   * RESULTS go to stdout and DIAGNOSTICS (errors, warnings) to stderr, so
//!     `ppkg show > deps.txt` captures the answer and not the commentary;
//!   * colour is decided per stream — off when `NO_COLOR` is set, when
//!     `TERM=dumb`, or when that stream is not a terminal — and `--ansi` /
//!     `--no-ansi` override the guess;
//!   * `-q` silences stdout and never stderr: a quiet run that fails still says
//!     why.
//!
//! Process-global state, set once in main before anything prints. This is a
//! single-invocation command line, and threading an `Io` through every render
//! helper buys nothing.

const std = @import("std");
const builtin = @import("builtin");
const ppkg = @import("ppkg");

const Io = std.Io;
const EnvMap = std.process.Environ.Map;

var out_io: ?Io = null;
var color_out = false;
var color_err = false;
/// What `init` detected, so `--ansi`/`--no-ansi` can be undone.
var detected_out = false;
var detected_err = false;
var quiet_mode = false;
/// `--raw`: every writer drops the gutter, the corners and the colour.
var plain_mode = false;

/// This terminal, as the package's output sink.
pub fn sink() ppkg.report.Sink {
    return .{
        .intro = intro,
        .outro = outro,
        .section = section,
        .item = item,
        .note = note,
        .ok = ok,
        .muted = muted,
        .warn = warn,
        .err = err,
        .blank = blank,
        .raw = raw,
        .quiet = setQuiet,
        .undecorate = setPlain,
        .color = setColor,
        .ask = ask,
    };
}

/// Bind the streams and decide colour. Call before anything prints; until it
/// runs, output falls back to `std.debug.print` (stderr).
pub fn init(io: Io, env: *EnvMap) void {
    out_io = io;

    // Presence is what counts for NO_COLOR, not the value — the published
    // convention (no-color.org) — but an empty `NO_COLOR=` is read as unset,
    // which is how every shell spells "remove this".
    const no_color = if (env.get("NO_COLOR")) |v| v.len > 0 else false;
    const dumb = if (env.get("TERM")) |t| std.mem.eql(u8, t, "dumb") else false;

    if (builtin.os.tag == .windows) utf8Console();

    detected_out = !no_color and !dumb and colourCapable(io, std.Io.File.stdout());
    detected_err = !no_color and !dumb and colourCapable(io, std.Io.File.stderr());
    color_out = detected_out;
    color_err = detected_err;

    // Whether there is anybody to answer a question: stdin must be a TERMINAL.
    //
    // stdin is the stream that decides it, not stdout — `ppkg init > log.txt`
    // still has a person at the keyboard. And a redirected stdin means NOT
    // interactive even though it can be read, which is the rule that matters
    // for compatibility: `composer init` behind a pipe ignores what comes down
    // it and takes every default, because Symfony's `isInteractive()` is false
    // off a tty. Measured, not assumed — feeding answers to `composer init`
    // through a pipe produces the same file as `composer init -n`.
    //
    // Treating a pipe as answerable, which this did at first, is worse than
    // merely different: a script whose stdin happens to carry something else
    // would have had that read as its answers.
    ppkg.report.setInteractive(std.Io.File.stdin().isTty(io) catch false);
}

/// ONE reader over stdin for the whole process, created on first use.
///
/// Not one per question: a buffered read takes everything available, so a
/// second reader over the same descriptor starts after what the first one
/// swallowed. With a terminal that is invisible — a person answers one line at
/// a time — and through a pipe it loses every answer but the first, which is
/// how it was found. `File.Reader` holds no pointer into itself (its
/// `interface.buffer` is the buffer handed in), so a global copy is sound.
var stdin_buf: [4096]u8 = undefined;
var stdin_reader: ?std.Io.File.Reader = null;

fn stdinReader(io: Io) *std.Io.File.Reader {
    if (stdin_reader == null) stdin_reader = std.Io.File.stdin().reader(io, &stdin_buf);
    return &stdin_reader.?;
}

/// Read one line from stdin, having written the question to stderr.
///
/// stderr, not stdout, because the answer may be the thing being captured:
/// Composer writes every prompt with `writeError` for the same reason, and a
/// question in the middle of `ppkg config vendor-dir > path.txt` would corrupt
/// the file it is being asked about.
fn ask(question: []const u8, buf: []u8) ?[]const u8 {
    const io = out_io orelse return null;

    // The prompt is NOT routed through `emit`: it must appear before the read
    // even though it has no newline to flush it, and `-q` must not swallow it.
    // A silenced run that still asks a question would hang showing nothing.
    const stderr = std.Io.File.stderr();
    stderr.writeStreamingAll(io, question) catch {};

    const reader = stdinReader(io);

    // INCLUSIVE, so the newline is consumed with the line.
    //
    // `takeDelimiterExclusive` leaves the delimiter in place — it tosses only
    // what it returns — so a second call sees the newline straight away and
    // returns an empty slice, for ever. Every question after the first then
    // took its default while still printing, which looked exactly like a
    // terminal that was ignoring what was typed into it.
    const line = reader.interface.takeDelimiterInclusive('\n') catch |e| switch (e) {
        error.EndOfStream => blk: {
            // A final line with no newline after it is still an answer; only an
            // empty remainder means there is nobody there.
            const rest = reader.interface.buffered();
            if (rest.len == 0) {
                // Latch it off, so the rest of a sequence of questions does not
                // each re-read a closed stdin. Composer decides
                // `isInteractive()` once, too.
                ppkg.report.setInteractive(false);
                return null;
            }
            reader.interface.toss(rest.len);
            break :blk rest;
        },
        else => return null,
    };

    const trimmed = std.mem.trim(u8, line, "\r\n");
    const n = @min(trimmed.len, buf.len);
    @memcpy(buf[0..n], trimmed[0..n]);
    return buf[0..n];
}

/// A terminal that will interpret escape sequences rather than print them.
///
/// On Windows, enabling is what switches the console into VT mode — a legacy
/// console that refuses gets plain text instead of `←[36m` littered through
/// every line. Elsewhere a terminal already understands them.
fn colourCapable(io: Io, file: std.Io.File) bool {
    if (!(file.isTty(io) catch false)) return false;
    file.enableAnsiEscapeCodes(io) catch return false;
    return true;
}

/// Switch the Windows console to UTF-8 output, so the gutter and the glyphs
/// arrive as characters rather than as three bytes each in the console's
/// legacy code page. Best effort: a console that refuses keeps its page.
fn utf8Console() void {
    const kernel32 = struct {
        extern "kernel32" fn SetConsoleOutputCP(code_page: c_uint) callconv(.winapi) c_int;
    };
    _ = kernel32.SetConsoleOutputCP(65001);
}

/// `-q`.
pub fn setQuiet(on: bool) void {
    quiet_mode = on;
}

/// `--raw`: the same content with no frame around it.
///
/// Colour goes with the frame rather than being switched off separately: the
/// styles are concatenated into the format strings at compile time, so the
/// plain spelling of each writer simply has none. A reader who wants colour
/// without the gutter has `--ansi`, which this does not touch.
pub fn setPlain(on: bool) void {
    plain_mode = on;
}

/// `--ansi` (true), `--no-ansi` (false), or back to what `init` detected (null).
/// Colour on a non-tty is a legitimate request: it is how a CI log viewer that
/// understands ANSI gets coloured output through a pipe.
pub fn setColor(choice: ?bool) void {
    color_out = choice orelse detected_out;
    color_err = choice orelse detected_err;
}

// ── ANSI ──────────────────────────────────────────────────────────────────────

const reset = "\x1b[0m";
const dim = "\x1b[2m";
const bold = "\x1b[1m";
const green = "\x1b[32m";
const cyan = "\x1b[36m";
const yellow = "\x1b[33m";
const red = "\x1b[31m";
const gray = "\x1b[90m";

/// Format once, then write to the chosen stream — stripping ANSI when that
/// stream is not receiving colour.
///
/// Stripping at write time is deliberate: the styles are concatenated into the
/// format strings at COMPILE time, so making colour conditional at each call
/// site would turn every one into a runtime branch.
fn emit(to_err: bool, comptime fmt: []const u8, args: anytype) void {
    if (quiet_mode and !to_err) return;

    const io = out_io orelse {
        std.debug.print(fmt, args);
        return;
    };
    const file = streamFor(to_err);

    var buf: [8192]u8 = undefined;
    const rendered = std.fmt.bufPrint(&buf, fmt, args) catch {
        // Longer than the buffer (a pathological path). Write it formatted, on
        // the SAME stream — rerouting an oversized result to stderr would be
        // the stream-mixing bug this file exists to prevent.
        var w = file.writerStreaming(io, &.{});
        w.interface.print(fmt, args) catch {};
        return;
    };

    if (if (to_err) color_err else color_out) {
        file.writeStreamingAll(io, rendered) catch {};
        return;
    }
    var plain: [8192]u8 = undefined;
    file.writeStreamingAll(io, stripAnsi(rendered, &plain)) catch {};
}

fn streamFor(to_err: bool) std.Io.File {
    return if (to_err) std.Io.File.stderr() else std.Io.File.stdout();
}

/// Copy `src` into `dst` with CSI escape sequences removed. `dst` is always
/// large enough, because stripping only ever shortens.
fn stripAnsi(src: []const u8, dst: []u8) []const u8 {
    var w: usize = 0;
    var i: usize = 0;
    while (i < src.len) {
        // An ESC always begins something that must not reach a log file, so it
        // is dropped whether or not a complete sequence follows — `emit`
        // renders into a fixed buffer, which can cut a sequence in half.
        if (src[i] == 0x1b) {
            i += 1;
            if (i < src.len and src[i] == '[') {
                i += 1;
                while (i < src.len and !(src[i] >= 0x40 and src[i] <= 0x7E)) i += 1;
                if (i < src.len) i += 1;
            }
            continue;
        }
        if (w >= dst.len) break;
        dst[w] = src[i];
        w += 1;
        i += 1;
    }
    return dst[0..w];
}

/// Display columns, not bytes: a key holding a multi-byte glyph occupies one
/// column, and padding it by its byte length shifts the description left.
fn displayWidth(s: []const u8) usize {
    var n: usize = 0;
    for (s) |c| {
        if ((c & 0xC0) != 0x80) n += 1;
    }
    return n;
}

fn out(comptime fmt: []const u8, args: anytype) void {
    emit(false, fmt, args);
}

fn diag(comptime fmt: []const u8, args: anytype) void {
    emit(true, fmt, args);
}

// ── the sink ──────────────────────────────────────────────────────────────────

const bar = dim ++ "│" ++ reset;
const corner_top = green ++ "┌" ++ reset;
const corner_bot = green ++ "└" ++ reset;

pub fn intro(title: []const u8) void {
    if (plain_mode) return out("{s}\n", .{title});
    out("\n" ++ corner_top ++ "  " ++ bold ++ "{s}" ++ reset ++ "\n" ++ bar ++ "\n", .{title});
}

pub fn outro(message: []const u8) void {
    if (plain_mode) return out("{s}\n", .{message});
    out(bar ++ "\n" ++ corner_bot ++ "  " ++ green ++ "{s}" ++ reset ++ "\n\n", .{message});
}

pub fn note(line: []const u8) void {
    if (plain_mode) return out("  {s}\n", .{line});
    out(bar ++ "  {s}\n", .{line});
}

pub fn ok(line: []const u8) void {
    if (plain_mode) return out("  {s}\n", .{line});
    out(bar ++ "  " ++ green ++ "✓" ++ reset ++ " {s}\n", .{line});
}

pub fn muted(line: []const u8) void {
    if (plain_mode) return out("  {s}\n", .{line});
    out(bar ++ "  " ++ gray ++ "{s}" ++ reset ++ "\n", .{line});
}

/// stderr: commentary, not the answer.
pub fn warn(line: []const u8) void {
    if (plain_mode) return diag("  {s}\n", .{line});
    diag(bar ++ "  " ++ yellow ++ "▲ {s}" ++ reset ++ "\n", .{line});
}

pub fn blank() void {
    if (plain_mode) return out("\n", .{});
    out(bar ++ "\n", .{});
}

pub fn section(title: []const u8) void {
    // At column 0, where the frame would have indented it: a section heading
    // that lines up with its own rows is no longer a heading.
    if (plain_mode) return out("{s}\n", .{title});
    out(bar ++ "  " ++ bold ++ "{s}" ++ reset ++ "\n", .{title});
}

/// A key padded to 30 display columns, then its description. A key at or past
/// the column still gets a gap, or a long usage line reads as one word.
pub fn item(key: []const u8, desc: []const u8) void {
    const w = displayWidth(key);
    if (plain_mode) {
        if (w >= 30) return out("  {s}  {s}\n", .{ key, desc });
        var pad_buf: [30]u8 = undefined;
        const pad = pad_buf[0 .. 30 - w];
        @memset(pad, ' ');
        return out("  {s}{s}{s}\n", .{ key, pad, desc });
    }
    if (w >= 30) {
        out(bar ++ "  " ++ cyan ++ "{s}" ++ reset ++ "  " ++ gray ++ "{s}" ++ reset ++ "\n", .{ key, desc });
        return;
    }
    var pad_buf: [30]u8 = undefined;
    const pad = pad_buf[0 .. 30 - w];
    @memset(pad, ' ');
    out(bar ++ "  " ++ cyan ++ "{s}{s}" ++ reset ++ gray ++ "{s}" ++ reset ++ "\n", .{ key, pad, desc });
}

/// stderr, always — including under `-q`.
pub fn err(message: []const u8) void {
    diag("\n" ++ red ++ "■  {s}" ++ reset ++ "\n\n", .{message});
}

/// Verbatim on stdout, one trailing newline, no gutter and no colour — for
/// output a script captures (`ppkg config vendor-dir`, `ppkg --version`).
///
/// Deliberately NOT silenced by `-q`, matching the hkm launcher: `-q` means
/// less narration, and the value a script asked for is not narration.
pub fn raw(block: []const u8) void {
    const io = out_io orelse {
        std.debug.print("{s}\n", .{block});
        return;
    };
    std.Io.File.stdout().writeStreamingAll(io, block) catch {};
    std.Io.File.stdout().writeStreamingAll(io, "\n") catch {};
}

// ── tests ─────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "stripAnsi removes every sequence this file emits, and nothing else" {
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("plain", stripAnsi("plain", &buf));
    try testing.expectEqualStrings("hi", stripAnsi(cyan ++ "hi" ++ reset, &buf));
    try testing.expectEqualStrings("│  ok", stripAnsi(bar ++ "  " ++ green ++ "ok" ++ reset, &buf));
    // A sequence cut in half at the end of the buffer still loses its ESC.
    try testing.expectEqualStrings("x", stripAnsi("x\x1b", &buf));
    // Multi-byte text is not an escape sequence.
    try testing.expectEqualStrings("→ café ✓ ┌", stripAnsi("→ café ✓ ┌", &buf));
}

test "width is counted in columns, not bytes" {
    try testing.expectEqual(@as(usize, 4), displayWidth("ppkg"));
    try testing.expectEqual(@as(usize, 3), displayWidth("a→b"));
}

test "the sink covers every field report defines" {
    // A field left at its no-op default here is output the standalone binary
    // silently drops — `-q` doing nothing, or warnings never appearing.
    const s = sink();
    inline for (@typeInfo(ppkg.report.Sink).@"struct".field_names) |name| {
        const default = (ppkg.report.Sink{});
        try testing.expect(@field(s, name) != @field(default, name));
    }
}
