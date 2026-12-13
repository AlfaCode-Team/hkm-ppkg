//! `vendor/bin/` — the executables a package publishes.
//!
//! A package declares `"bin": ["phpunit"]`, and Composer puts a launcher at
//! `vendor/bin/phpunit`. That launcher is not a symlink: it is a proxy that
//! sets two globals the target script relies on —
//!
//!     $GLOBALS['_composer_bin_dir']        where the launcher lives
//!     $GLOBALS['_composer_autoload_path']  which autoloader to use
//!
//! A symlink cannot do that, and a tool invoked through one resolves `__DIR__`
//! to the wrong place and loads the wrong autoloader (or none).
//!
//! ## Four shapes, decided by the target's first bytes
//!
//! `BinaryInstaller::generateUnixyProxyCode` reads the first 500 bytes of the
//! target and branches. All four are reproduced here, because which one a
//! project gets is not a detail — it decides whether the tool runs:
//!
//!   1. not PHP at all      → a SHELL proxy that execs the target
//!   2. `<?php` with no shebang → a PHP proxy, no stream wrapper
//!   3. shebang then `<?php`    → the same, plus the PHP<8 stream wrapper
//!   4. `vendor/phpunit/phpunit/phpunit` → shape 3 plus two PHPUnit workarounds
//!
//! The stream wrapper used to be omitted here, on the reasoning that this
//! platform requires PHP 8.4 and the branch is unreachable. That reasoning does
//! not survive this being a general Composer replacement: the vendor tree it
//! writes is deployed to whatever PHP the PROJECT supports, not the one this
//! tool was built for. On PHP 7 an `include` of a file with a shebang prints
//! the shebang, and `__DIR__` inside the target resolves to `vendor/bin` —
//! silently, in production, for anyone still on 7.4.
//!
//! ## And a fifth, for Windows
//!
//! `installFullBinaries` writes a `.bat` BESIDE the proxy, whose body is
//! `generateWindowsProxyCode` — a `cmd.exe` script that sets `BIN_TARGET` and
//! hands it to the interpreter named by the target's own shebang. Which of the
//! two branches runs is `config.bin-compat`, resolved against the host:
//!
//! | `bin-compat` | Unix | Windows / WSL |
//! |---|---|---|
//! | `auto` (default) | proxy | proxy **and** `.bat` |
//! | `full` | proxy **and** `.bat` | proxy **and** `.bat` |
//! | `proxy` | proxy | proxy |
//! | `symlink` | proxy | proxy |
//!
//! `symlink` writing a PROXY rather than a symlink is not a shortcut taken
//! here: Composer 2.2 deprecated the value and removed the behaviour, and
//! `installBinaries` now routes everything that is not `full` to
//! `installUnixyProxyBinaries`. Recorded in `testdata/binary_shapes.json` by
//! running Composer 2.11.2 with each of the four values and listing the files
//! and symlinks it produced — `symlink` produced one regular file and no
//! symlink.
//!
//! The host enters as a PARAMETER (`Options.host`), never as a
//! `builtin.os.tag` at the point of use, because the `.bat` branch has to be
//! testable from the platform this is developed on. `bin-compat: full` on Unix
//! runs the identical code path Windows takes for `auto`, which is also how
//! the output below was diffed against Composer's at all.

const std = @import("std");
const util = @import("util.zig");
const layout = @import("layout.zig");
const settings = @import("settings.zig");
const prompt = @import("report.zig");

const Io = std.Io;
const Dir = std.Io.Dir;

/// What `bin-compat: auto` resolves against.
///
/// Composer asks `Platform::isWindows() || Platform::isWindowsSubsystemForLinux()`,
/// so a tree built from inside WSL gets the Windows shapes too — the `vendor/`
/// it writes is usually also reachable from the Windows side of the same
/// machine, where a proxy with a `#!` line is not executable.
pub const Host = enum {
    unix,
    windows,
    /// Linux, with a Windows kernel underneath. Not Docker — see `wslFromProbe`.
    wsl,
};

pub const Options = struct {
    /// `config.bin-compat`, as `settings.Settings.binCompat` resolved it.
    compat: settings.BinCompat = .auto,
    /// Which host the tree is for. Left null, this machine answers.
    host: ?Host = null,
};

/// Which launcher files one declared binary turns into.
pub const Shapes = struct {
    /// The Unix proxy, at `<bin-dir>/<name>`.
    unixy: bool,
    /// The `cmd.exe` proxy, at `<bin-dir>/<name>.bat`.
    bat: bool,
};

/// `installBinaries`' branch, with the platform as an argument.
///
/// `target_is_bat` is the one case where the two shapes are not written side by
/// side: `installFullBinaries` skips the Unix proxy for a target that is itself
/// a `.bat`, and puts the Windows proxy at the EXTENSIONLESS link — which for a
/// bin declared as `bin/tool.bat` means the single file `vendor/bin/tool.bat`
/// holds `cmd.exe` code rather than `sh` code.
pub fn shapes(compat: settings.BinCompat, host: Host, target_is_bat: bool) Shapes {
    const full = switch (compat) {
        .full => true,
        .auto => host != .unix,
        // Composer 2.2 removed the symlink behaviour; the value survives as a
        // deprecation notice and lands in the same branch as `proxy`.
        .proxy, .symlink => false,
    };
    if (!full) return .{ .unixy = true, .bat = false };
    return .{ .unixy = !target_is_bat, .bat = true };
}

/// Create the launcher(s) for one declared binary, with this machine's host and
/// Composer's default `bin-compat`.
pub fn install(
    allocator: std.mem.Allocator,
    io: Io,
    lay: layout.Layout,
    package_dir: []const u8,
    bin_rel: []const u8,
) !void {
    return installWith(allocator, io, lay, package_dir, bin_rel, .{});
}

/// Create `<bin-dir>/<name>` — and `<bin-dir>/<name>.bat` when `opts` asks for
/// it — for one declared binary.
///
/// `package_dir` is the package's directory, ABSOLUTE — not a name relative to
/// `vendor/`: `extra.installer-paths` can put a package anywhere in the
/// project, and a launcher whose target is computed from `vendor/<name>` would
/// point at a directory that does not exist.
///
/// The two paths the proxy needs — its autoloader and its target — are computed
/// with Composer's own `findShortestPathCode`, not assembled from `'/../'`.
/// With `bin-dir` moved out of the vendor tree those two literals differ from
/// each other AND from the default, and a launcher that guesses wrong is a
/// `require` of a file that is not there.
pub fn installWith(
    allocator: std.mem.Allocator,
    io: Io,
    lay: layout.Layout,
    package_dir: []const u8,
    bin_rel: []const u8,
    opts: Options,
) !void {
    // `isSafeBinPath` first, and on every platform: Composer refuses a declared
    // bin path holding a character that would become syntax inside a proxy,
    // whatever the host. Refusing it HERE rather than at the write is what
    // keeps `vendor/bin` free of a file whose name is half a shell command.
    if (!isSafeBinPath(bin_rel)) {
        prompt.warn(try std.fmt.allocPrint(
            allocator,
            "{s}: skipped — the bin path contains invalid characters",
            .{bin_rel},
        ));
        return error.UnsafeBinPath;
    }

    const name = std.fs.path.basename(bin_rel);
    const target = try std.fs.path.join(allocator, &.{ package_dir, std.mem.trim(u8, bin_rel, "/") });

    // Composer's next three checks, in its order, each with its own message and
    // all of them BEFORE the bin directory is created — which is why a package
    // whose every bin is skipped leaves no `vendor/bin` at all. Writing a proxy
    // for a bin that is not there produces a launcher that execs nothing, and
    // the operator meets it at the point of use rather than at install.
    const st = Dir.cwd().statFile(io, target, .{}) catch {
        prompt.warn(try std.fmt.allocPrint(
            allocator,
            "{s}: skipped — file not found in package",
            .{bin_rel},
        ));
        return error.BinNotFound;
    };
    if (st.kind == .directory) {
        prompt.warn(try std.fmt.allocPrint(
            allocator,
            "{s}: skipped — found a directory at that path",
            .{bin_rel},
        ));
        return error.BinIsDirectory;
    }
    if (!try isInsidePackage(allocator, package_dir, target)) {
        prompt.warn(try std.fmt.allocPrint(
            allocator,
            "{s}: skipped — the bin resolves to a path outside of the package directory",
            .{bin_rel},
        ));
        return error.BinOutsidePackage;
    }

    try Dir.cwd().createDirPath(io, lay.bin);
    const link = try std.fs.path.join(allocator, &.{ lay.bin, name });

    // The probe reads `/proc/version`, so it runs only when its answer can
    // change something: `auto` is the one value that asks about the host.
    const host = opts.host orelse if (opts.compat == .auto) nativeHost(io) else Host.unix;
    const target_is_bat = std.mem.endsWith(u8, target, ".bat");
    const want = shapes(opts.compat, host, target_is_bat);

    if (want.bat and (!isRepresentableInBatchProxy(target) or !isRepresentableInBatchProxy(lay.bin))) {
        prompt.warn(try std.fmt.allocPrint(
            allocator,
            "{s}: skipped — the path contains a double quote or line break, which cannot be used in a Windows bin proxy",
            .{bin_rel},
        ));
        return error.UnrepresentableInBatchProxy;
    }

    // Composer decides the Unix shape from the target's own bytes, and the
    // `.bat`'s caller from its first line, so the target has to be read.
    // 500 bytes, exactly as it reads.
    const first_bytes = head(allocator, io, target);

    if (want.unixy) {
        const paths = try pathsFor(allocator, link, target, lay.vendor, first_bytes);
        try util.writeFileAtomic(io, link, try proxy(allocator, paths));
        util.chmodExec(io, link);
    }

    if (want.bat) {
        // `installFullBinaries` appends `.bat` to the link it has just written
        // the proxy to, except when the target IS a `.bat` and there is no
        // proxy — then the Windows code goes to the plain link.
        const bat_link = if (target_is_bat)
            link
        else
            try std.fmt.allocPrint(allocator, "{s}.bat", .{link});

        // Composer leaves an existing `.bat` alone and says so. This rewrites
        // it, because it has just rewritten the proxy beside it: this package
        // has no `removeBinaries` pass before a reinstall, so skipping would
        // leave a `.bat` pointing at the previous version's path next to a
        // proxy pointing at the current one.
        try util.writeFileAtomic(io, bat_link, try batProxy(allocator, bat_link, target, first_bytes));
        util.chmodExec(io, bat_link);
    }
}

/// The first 500 bytes of the target, or empty when it cannot be read.
///
/// A PREFIX read, not a whole-file read with a cap: `readFileAlloc` with a
/// limit FAILS on a file larger than it, and every real binary is. Reading the
/// prefix through the file handle is the difference between classifying the
/// target and classifying nothing — which came out as a shell proxy wrapped
/// around a PHP script.
fn head(allocator: std.mem.Allocator, io: Io, target: []const u8) []const u8 {
    const f = Dir.cwd().openFile(io, target, .{}) catch return "";
    defer f.close(io);

    const buf = allocator.alloc(u8, 500) catch return "";
    var reader = f.reader(io, buf);
    const chunk = reader.interface.peekGreedy(1) catch return "";
    return chunk;
}

/// What a launcher is written in terms of.
pub const Paths = struct {
    /// Reaches `<vendor>/autoload.php` from the launcher.
    autoload: []const u8,
    /// Reaches the package's real script from the launcher.
    target: []const u8,
    /// The same path as plain text, for the comment at the top of the file and
    /// for the shell proxy's `cd`. Composer writes
    /// `(../phpunit/phpunit/phpunit)` there — a relative path, not an
    /// expression.
    bare_target: []const u8 = "",
    /// The target's opening bytes, which decide the shape.
    head: []const u8 = "<?php",
    /// Is this the real PHPUnit binary?
    is_phpunit: bool = false,

    /// The default layout's answers, so a test or a caller with no Layout in
    /// hand still gets the strings Composer writes for `vendor/bin`.
    pub fn forDefault(allocator: std.mem.Allocator, target: []const u8) !Paths {
        return .{
            .autoload = "__DIR__ . '/..'.'/autoload.php'",
            .target = try std.fmt.allocPrint(allocator, "__DIR__ . '/..'.'/{s}'", .{target}),
            .bare_target = try std.fmt.allocPrint(allocator, "../{s}", .{target}),
        };
    }
};

/// Everything the Unix proxy is written in terms of, derived the way
/// `generateUnixyProxyCode` derives it.
///
/// From the LINK, not from the bin directory: Composer passes `$link` to both
/// `findShortestPath` and `findShortestPathCode` with `$directories = false`.
/// The two spellings agree for every ordinary layout — a file one level under
/// the directory counts the same slash — and stop agreeing when the target
/// lives INSIDE the bin directory, where the `$from.'/'` prefix branch fires
/// for one and not the other.
pub fn pathsFor(
    allocator: std.mem.Allocator,
    link: []const u8,
    target: []const u8,
    vendor_dir: []const u8,
    first_bytes: []const u8,
) !Paths {
    const autoload = try std.fs.path.join(allocator, &.{ vendor_dir, "autoload.php" });
    return .{
        .autoload = try layout.shortestPathCode(allocator, link, autoload, false, true),
        .target = try layout.shortestPathCode(allocator, link, target, false, true),
        .bare_target = try layout.shortestPath(allocator, link, target, false),
        .head = first_bytes,
        // The PHPUnit workarounds key off the package PATH, not the binary's
        // name: a package that happens to ship a binary called `phpunit` is not
        // PHPUnit, and giving it PHPUnit's globals would be wrong. Composer
        // compares the normalised target against `<vendor-dir>/phpunit/phpunit/phpunit`
        // exactly, so a PHPUnit relocated by `installer-paths` is not it either.
        .is_phpunit = try isPhpUnit(allocator, vendor_dir, target),
    };
}

/// `isBinPathInsidePackage` — does the declared bin still land in the package?
///
/// Composer compares the two `realpath`s; this compares the two NORMALISED
/// paths, because the rest of this package describes where files will be
/// written rather than resolving what is already there, and `realpath` on a
/// path repository's symlink answers about the donor tree instead of the one
/// being written. The difference shows only for a bin that IS a symlink out of
/// the package, where Composer refuses and this does not.
///
/// A `..` in the declared path is the case this catches. Composer also refuses
/// it a step earlier, when the manifest is loaded ("it must not contain '..'
/// path segments"), and refuses the whole project rather than the one binary.
fn isInsidePackage(allocator: std.mem.Allocator, package_dir: []const u8, target: []const u8) !bool {
    const dir = try layout.normalise(allocator, package_dir);
    const bin = try layout.normalise(allocator, target);
    const prefix = try std.fmt.allocPrint(allocator, "{s}/", .{std.mem.trimEnd(u8, dir, "/")});
    return std.mem.startsWith(u8, bin, prefix);
}

fn isPhpUnit(allocator: std.mem.Allocator, vendor_dir: []const u8, target: []const u8) !bool {
    const canonical = try layout.normalise(
        allocator,
        try std.fs.path.join(allocator, &.{ vendor_dir, "phpunit/phpunit/phpunit" }),
    );
    return std.mem.eql(u8, try layout.normalise(allocator, target), canonical);
}

/// What the target's first bytes say about it.
const Shape = struct {
    /// Does it open with `<?php`, optionally after a shebang?
    is_php: bool,
    /// The shebang line as written, trailing whitespace trimmed. Empty when
    /// there is none — and its presence is what decides the stream wrapper.
    shebang: []const u8,
};

/// Composer's `{^(#!.*\r?\n)?[\r\n\t ]*<\?php}`, by hand.
fn shapeOf(source: []const u8) Shape {
    var rest = source;
    var shebang: []const u8 = "";

    if (std.mem.startsWith(u8, rest, "#!")) {
        const nl = std.mem.indexOfScalar(u8, rest, '\n') orelse return .{ .is_php = false, .shebang = "" };
        // `rtrim($match[1], " \t\r\n")` — trailing spaces and tabs go too, so a
        // shebang written with one does not become a caller with one.
        shebang = std.mem.trimEnd(u8, rest[0..nl], " \t\r");
        rest = rest[nl + 1 ..];
    }

    rest = std.mem.trimStart(u8, rest, "\r\n\t ");
    return .{ .is_php = std.mem.startsWith(u8, rest, "<?php"), .shebang = shebang };
}

/// The launcher.
pub fn proxy(allocator: std.mem.Allocator, paths: Paths) ![]const u8 {
    const shape = shapeOf(paths.head);
    if (!shape.is_php) return shellProxy(allocator, paths);

    var out: std.ArrayList(u8) = .empty;

    // The target's OWN shebang is carried over only when it names a PHP
    // interpreter. Composer 2.11 asks `shebangCaller()` first, so a file that
    // opens `#!/usr/bin/env node` and then `<?php` gets `#!/usr/bin/env php` —
    // the proxy is PHP whatever the target asked for, and a launcher that
    // handed PHP source to node would not run at all.
    const caller = try shebangCaller(allocator, shape.shebang);
    const php_shebang = caller != null and isPhpInterpreter(caller.?);
    try out.appendSlice(allocator, if (php_shebang) shape.shebang else "#!/usr/bin/env php");

    try out.appendSlice(allocator, "\n<?php\n\n/**\n * Proxy PHP file generated by Composer\n *\n");
    try out.print(allocator, " * This file includes the referenced bin path ({s})\n", .{
        try commentPath(allocator, paths.bare_target),
    });

    // The hint line exists only when the wrapper below does.
    const wrapped = shape.shebang.len > 0;
    if (wrapped) {
        try out.appendSlice(allocator, " * using a stream wrapper to prevent the shebang from being output on PHP<8\n *\n");
    } else {
        try out.appendSlice(allocator, " *\n");
    }

    try out.appendSlice(allocator,
        \\ * @generated
        \\ */
        \\
        \\namespace Composer;
        \\
        \\$GLOBALS['_composer_bin_dir'] = __DIR__;
        \\
    );
    try out.print(allocator, "$GLOBALS['_composer_autoload_path'] = {s};\n", .{paths.autoload});

    // PHPUnit reads this global to keep its own launcher out of the list of
    // files re-included in an isolated child process. Composer special-cases it
    // for the same reason; without it, process-isolation tests re-enter the
    // proxy and fail in a way that has nothing to do with the test.
    if (paths.is_phpunit) {
        try out.print(
            allocator,
            "$GLOBALS['__PHPUNIT_ISOLATION_EXCLUDE_LIST'] = $GLOBALS['__PHPUNIT_ISOLATION_BLACKLIST'] = array(realpath({s}));\n",
            .{paths.target},
        );
    }

    // Composer's template is `"$globalsCode\n$streamProxyCode\nreturn include …"`
    // and `$globalsCode` already ends in a newline, so a target with no shebang
    // — where `$streamProxyCode` is the empty string — gets TWO blank lines
    // before the `return`. That is the commonest shape there is, and emitting
    // one blank line here is a one-byte difference on most launchers Composer
    // has ever written.
    try out.appendSlice(allocator, "\n");
    if (wrapped) try appendStreamProxy(allocator, &out, paths);
    try out.appendSlice(allocator, "\n");
    try out.print(allocator, "return include {s};\n", .{paths.target});

    return out.toOwnedSlice(allocator);
}

/// `str_replace('*/', '* /', str_replace(["\r", "\n"], ' ', $binPath))`.
///
/// A path that closed the comment would make the proxy a syntax error.
/// Unreachable for a bin that passed `isSafeBinPath`, which rejects `*` and
/// every control character — kept because Composer's guard is on the whole
/// relative path and the bin DIRECTORY is not checked by that gate.
fn commentPath(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < path.len) : (i += 1) {
        if (path[i] == '\r' or path[i] == '\n') {
            try out.append(allocator, ' ');
        } else if (path[i] == '*' and i + 1 < path.len and path[i + 1] == '/') {
            try out.appendSlice(allocator, "* /");
            i += 1;
        } else {
            try out.append(allocator, path[i]);
        }
    }
    return out.toOwnedSlice(allocator);
}

/// The PHP<8 stream wrapper, verbatim from `BinaryInstaller`.
///
/// Two lines of it are conditional and both belong to PHPUnit: it is the one
/// package whose binary is re-included by its own test runner, so it is the one
/// that needs `__DIR__` and `__FILE__` rewritten as well as the shebang
/// stripped.
fn appendStreamProxy(allocator: std.mem.Allocator, out: *std.ArrayList(u8), paths: Paths) !void {
    try out.appendSlice(allocator,
        \\if (PHP_VERSION_ID < 80000) {
        \\    if (!class_exists('Composer\BinProxyWrapper')) {
        \\        /**
        \\         * @internal
        \\         */
        \\        final class BinProxyWrapper
        \\        {
        \\            private $handle;
        \\            private $position;
        \\            private $realpath;
        \\
        \\            public function stream_open($path, $mode, $options, &$opened_path)
        \\            {
        \\                // get rid of phpvfscomposer:// prefix for __FILE__ & __DIR__ resolution
        \\                $opened_path = substr($path, 17);
        \\                $this->realpath = realpath($opened_path) ?: $opened_path;
        \\
    );

    // `$phpunitHack1` — the prefix is kept only for PHPUnit.
    if (paths.is_phpunit) {
        try out.appendSlice(allocator, "                $opened_path = 'phpvfscomposer://'.$this->realpath;\n");
    } else {
        try out.appendSlice(allocator, "                $opened_path = $this->realpath;\n");
    }

    try out.appendSlice(allocator,
        \\                $this->handle = fopen($this->realpath, $mode);
        \\                $this->position = 0;
        \\
        \\                return (bool) $this->handle;
        \\            }
        \\
        \\            public function stream_read($count)
        \\            {
        \\                $data = fread($this->handle, $count);
        \\
        \\                if ($this->position === 0) {
        \\                    $data = preg_replace('{^#!.*\r?\n}', '', $data);
        \\                }
        \\
    );

    // `$phpunitHack2`.
    if (paths.is_phpunit) {
        try out.appendSlice(allocator,
            \\                $data = str_replace('__DIR__', var_export(dirname($this->realpath), true), $data);
            \\                $data = str_replace('__FILE__', var_export($this->realpath, true), $data);
            \\
        );
    }

    try out.appendSlice(allocator,
        \\
        \\                $this->position += strlen($data);
        \\
        \\                return $data;
        \\            }
        \\
        \\            public function stream_cast($castAs)
        \\            {
        \\                return $this->handle;
        \\            }
        \\
        \\            public function stream_close()
        \\            {
        \\                fclose($this->handle);
        \\            }
        \\
        \\            public function stream_lock($operation)
        \\            {
        \\                return $operation ? flock($this->handle, $operation) : true;
        \\            }
        \\
        \\            public function stream_seek($offset, $whence)
        \\            {
        \\                if (0 === fseek($this->handle, $offset, $whence)) {
        \\                    $this->position = ftell($this->handle);
        \\                    return true;
        \\                }
        \\
        \\                return false;
        \\            }
        \\
        \\            public function stream_tell()
        \\            {
        \\                return $this->position;
        \\            }
        \\
        \\            public function stream_eof()
        \\            {
        \\                return feof($this->handle);
        \\            }
        \\
        \\            public function stream_stat()
        \\            {
        \\                return array();
        \\            }
        \\
        \\            public function stream_set_option($option, $arg1, $arg2)
        \\            {
        \\                return true;
        \\            }
        \\
        \\            public function url_stat($path, $flags)
        \\            {
        \\                $path = substr($path, 17);
        \\                if (file_exists($path)) {
        \\                    return stat($path);
        \\                }
        \\
        \\                return false;
        \\            }
        \\        }
        \\    }
        \\
        \\    if (
        \\        (function_exists('stream_get_wrappers') && in_array('phpvfscomposer', stream_get_wrappers(), true))
        \\        || (function_exists('stream_wrapper_register') && stream_wrapper_register('phpvfscomposer', 'Composer\BinProxyWrapper'))
        \\    ) {
        \\
    );
    try out.print(allocator, "        return include(\"phpvfscomposer://\" . {s});\n", .{paths.target});
    try out.appendSlice(allocator, "    }\n}\n");
}

/// The launcher for a target that is not PHP at all.
///
/// A shell script, because the target may be a compiled binary or a shell
/// script of its own — `include`ing it would be a syntax error. It still
/// exports `COMPOSER_RUNTIME_BIN_DIR`, which is how a non-PHP tool finds the
/// rest of the vendor tree.
///
/// Both halves of the path go through `escapeShellArg`, which is why the
/// basename sits OUTSIDE the quotes: `exec "${dir}/"'tool.sh' "$@"`. Composer
/// 2.11 writes it that way so that a package directory containing a `$` or a
/// backtick cannot be expanded by the shell running the launcher.
fn shellProxy(allocator: std.mem.Allocator, paths: Paths) ![]const u8 {
    const dir = try escapeShellArg(allocator, std.fs.path.dirname(paths.bare_target) orelse ".");
    const file = try escapeShellArg(allocator, std.fs.path.basename(paths.bare_target));

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(allocator,
        \\#!/usr/bin/env sh
        \\
        \\# Support bash to support `source` with fallback on $0 if this does not run with bash
        \\# https://stackoverflow.com/a/35006505/6512
        \\selfArg="$BASH_SOURCE"
        \\if [ -z "$selfArg" ]; then
        \\    selfArg="$0"
        \\fi
        \\
        \\self=$(realpath "$selfArg" 2> /dev/null)
        \\if [ -z "$self" ]; then
        \\    self="$selfArg"
        \\fi
        \\
        \\
    );
    try out.print(allocator, "dir=$(cd \"${{self%[/\\\\]*}}\" > /dev/null; cd {s} && pwd)\n", .{dir});
    try out.appendSlice(allocator,
        \\
        \\if [ -d /proc/cygdrive ]; then
        \\    case $(which php) in
        \\        $(readlink -n /proc/cygdrive)/*)
        \\            # We are in Cygwin using Windows php, so the path must be translated
        \\            dir=$(cygpath -m "$dir");
        \\            ;;
        \\    esac
        \\fi
        \\
        \\export COMPOSER_RUNTIME_BIN_DIR="$(cd "${self%[/\\]*}" > /dev/null; pwd)"
        \\
        \\# If bash is sourcing this file, we have to source the target as well
        \\bashSource="$BASH_SOURCE"
        \\if [ -n "$bashSource" ]; then
        \\    if [ "$bashSource" != "$0" ]; then
        \\
    );
    try out.print(allocator, "        source \"${{dir}}/\"{s} \"$@\"\n", .{file});
    try out.appendSlice(allocator,
        \\        return
        \\    fi
        \\fi
        \\
        \\
    );
    try out.print(allocator, "exec \"${{dir}}/\"{s} \"$@\"\n", .{file});
    return out.toOwnedSlice(allocator);
}

/// `BinaryInstaller::escapeShellArg` — single quotes, with `'` closed, escaped
/// and reopened. NOT `escapeshellarg()`, which would also quote on Windows.
fn escapeShellArg(allocator: std.mem.Allocator, arg: []const u8) ![]const u8 {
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

// ── the Windows proxy ─────────────────────────────────────────────────────────

/// `generateWindowsProxyCode` — the `.bat` beside the launcher.
///
/// `link` is the path the BAT is written to, which is the extensionless link
/// plus `.bat` in every case but a target that is already a `.bat`. It is an
/// argument rather than derived here because Composer derives the target name
/// from it with `basename($link, '.bat')`, and getting that wrong writes a
/// `.bat` that calls itself.
pub fn batProxy(
    allocator: std.mem.Allocator,
    link: []const u8,
    target: []const u8,
    first_bytes: []const u8,
) ![]const u8 {
    const caller = try binaryCaller(allocator, target, first_bytes);

    // For a PHP target the `.bat` points at its SIBLING proxy — `php
    // "%~dp0/phpunit"` — so the globals the proxy sets are still set. For
    // anything else there is no proxy to point at, so the `.bat` reaches the
    // real file.
    const bin_target = if (isPhpInterpreter(caller))
        phpBasename(std.fs.path.basename(link), ".bat")
    else
        try layout.shortestPath(allocator, link, target, false);

    var out: std.ArrayList(u8) = .empty;
    // CRLF throughout: a `.bat` with Unix line endings runs, but `cmd.exe`
    // keeps the CR as part of the last token of each line, so a trailing
    // argument arrives with a stray character in it.
    try out.appendSlice(allocator, "@ECHO OFF\r\nsetlocal DISABLEDELAYEDEXPANSION\r\n");
    try out.print(allocator, "SET \"BIN_TARGET=%~dp0/{s}\"\r\n", .{
        try escapeBatchSetValue(allocator, bin_target),
    });
    try out.appendSlice(allocator, "SET \"COMPOSER_RUNTIME_BIN_DIR=%~dp0\"\r\n");
    try out.print(allocator, "{s} \"%BIN_TARGET%\" %*\r\n", .{caller});
    return out.toOwnedSlice(allocator);
}

/// `determineBinaryCaller` — what the `.bat` invokes the target with.
///
/// `.bat` and `.exe` are `call`ed by extension without the file being read at
/// all; everything else is the interpreter named by its shebang, and `php`
/// when there is none or it cannot be read as one.
///
/// Composer reads the first line with `fgets`, which has no length bound.
/// `first_bytes` is the same 500-byte prefix the Unix shape is decided from, so
/// a target whose FIRST LINE is longer than 500 bytes is classified from a
/// truncated line. No shebang is remotely that long; a file with no newline in
/// its first 500 bytes is a compiled binary, and both answers for one are
/// `php`.
fn binaryCaller(
    allocator: std.mem.Allocator,
    target: []const u8,
    first_bytes: []const u8,
) ![]const u8 {
    if (std.mem.endsWith(u8, target, ".bat") or std.mem.endsWith(u8, target, ".exe")) return "call";

    const nl = std.mem.indexOfScalar(u8, first_bytes, '\n') orelse first_bytes.len;
    const line = std.mem.trimEnd(u8, first_bytes[0..nl], " \t\r\n");
    return (try shebangCaller(allocator, line)) orelse "php";
}

/// `shebangCaller` — the interpreter a `#!` line names, or null.
///
/// Composer's regex is
/// `{^#!(?:/[a-zA-Z0-9_.+-]+)*/([a-zA-Z0-9_.+][a-zA-Z0-9_.+-]*(?:[ \t].*)?)$}`.
/// The capture cannot contain a `/` before its first space — but it CAN after
/// one, so `#!/usr/bin/env /opt/php` captures `env /opt/php` and the final `/`
/// of the pattern is NOT simply the last `/` in the line. The walk below is
/// that backtracking: every position a `(?:/seg)*` prefix can end at is a
/// candidate, and the greedy engine takes the LAST one that leaves a valid
/// capture.
///
/// Returning null is not an error: the caller falls back to `php`, which is
/// what Composer's `?? 'php'` does. A shebang holding one of the unsafe
/// characters is deliberately refused rather than quoted, because there is no
/// quoting of `%` or `!` inside a `.bat` that survives both expansion passes.
fn shebangCaller(allocator: std.mem.Allocator, shebang: []const u8) !?[]const u8 {
    if (!std.mem.startsWith(u8, shebang, "#!")) return null;
    const s = shebang[2..];

    var capture: ?[]const u8 = null;
    var at: usize = 0;
    while (at < s.len and s[at] == '/') {
        if (captureMatches(s[at + 1 ..])) capture = s[at + 1 ..];

        var end = at + 1;
        while (end < s.len and isSegmentChar(s[end])) end += 1;
        // `[a-zA-Z0-9_.+-]+` needs at least one character, so an empty segment
        // ends the prefix and with it the walk.
        if (end == at + 1) break;
        at = end;
    }

    const group = capture orelse return null;
    if (hasUnsafeProxyChar(group)) return null;

    // `preg_replace('{^env[ \t]+(?:-S[ \t]*)?}', '', $match[1])` — `env` and
    // `env -S` are wrappers, not interpreters, so the real caller is what
    // follows them.
    var caller = group;
    if (std.mem.startsWith(u8, group, "env") and group.len > 3 and isBlank(group[3])) {
        var i: usize = 3;
        while (i < group.len and isBlank(group[i])) i += 1;
        if (std.mem.startsWith(u8, group[i..], "-S")) {
            i += 2;
            while (i < group.len and isBlank(group[i])) i += 1;
        }
        caller = group[i..];
    }

    if (caller.len == 0 or std.mem.eql(u8, caller, "env")) return null;

    // `env -i`: an option, not a program. Composer puts `env` back in front of
    // it so the `.bat` line still names something runnable.
    if (caller[0] == '-') {
        const prefixed: []const u8 = try std.fmt.allocPrint(allocator, "env {s}", .{caller});
        return prefixed;
    }
    return caller;
}

/// `([a-zA-Z0-9_.+][a-zA-Z0-9_.+-]*(?:[ \t].*)?)$` against the whole rest.
fn captureMatches(s: []const u8) bool {
    if (s.len == 0) return false;
    if (!isSegmentChar(s[0]) or s[0] == '-') return false;
    var i: usize = 1;
    while (i < s.len and isSegmentChar(s[i])) i += 1;
    if (i == s.len) return true;
    // Anything at all may follow a space or a tab — `.` does not match a
    // newline, and there is none here: the line was cut at the first one.
    return isBlank(s[i]);
}

fn isSegmentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == '+' or c == '-';
}

fn isBlank(c: u8) bool {
    return c == ' ' or c == '\t';
}

/// `isPhpInterpreter` — `{^php[0-9.]*(?:[ \t]|$)}`.
///
/// `php`, `php8.1` and `php -d x=1` are PHP; `phpdbg` is not, and neither is
/// `node`. The answer decides whether the `.bat` calls the SIBLING proxy (which
/// sets the Composer globals) or the target file directly.
fn isPhpInterpreter(caller: []const u8) bool {
    if (!std.mem.startsWith(u8, caller, "php")) return false;
    var i: usize = 3;
    while (i < caller.len and (std.ascii.isDigit(caller[i]) or caller[i] == '.')) i += 1;
    return i == caller.len or isBlank(caller[i]);
}

/// `escapeBatchSetValue` — `%` doubled, so `SET "X=…"` stores the literal.
///
/// A single `%` inside a quoted `SET` value is consumed by `cmd.exe`'s first
/// expansion pass, and a package directory with one in its name would leave
/// `BIN_TARGET` pointing at a path that does not exist.
fn escapeBatchSetValue(allocator: std.mem.Allocator, value: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (value) |c| {
        if (c == '%') try out.append(allocator, '%');
        try out.append(allocator, c);
    }
    return out.toOwnedSlice(allocator);
}

/// `basename($path, $suffix)` — PHP drops the suffix only when something is
/// left of the name without it.
fn phpBasename(name: []const u8, suffix: []const u8) []const u8 {
    if (name.len > suffix.len and std.mem.endsWith(u8, name, suffix)) {
        return name[0 .. name.len - suffix.len];
    }
    return name;
}

// ── the safety gates ──────────────────────────────────────────────────────────

/// `BinaryInstaller::UNSAFE_PROXY_CHARS` — `{[*$`"&^|<>()%!;\x00-\x1f\x7f]}`.
fn hasUnsafeProxyChar(s: []const u8) bool {
    for (s) |c| {
        if (c <= 0x1f or c == 0x7f) return true;
        switch (c) {
            '*', '$', '`', '"', '&', '^', '|', '<', '>', '(', ')', '%', '!', ';' => return true,
            else => {},
        }
    }
    return false;
}

/// `isSafeBinPath` — may this DECLARED bin path be turned into a launcher at
/// all?
///
/// Composer checks it on every platform and skips the binary when it fails,
/// because the path is interpolated into both a shell proxy and a `.bat`, and
/// one of those two reads nearly every punctuation character as syntax.
pub fn isSafeBinPath(bin: []const u8) bool {
    return !hasUnsafeProxyChar(bin);
}

/// `isRepresentableInBatchProxy` — `{["\r\n\x1a]}`.
///
/// A narrower test than `isSafeBinPath`, applied to the ABSOLUTE target and bin
/// directory when a `.bat` is about to be written: those two are not under the
/// package's control, so a project living under a directory with a quote in its
/// name loses the `.bat` rather than the whole binary.
pub fn isRepresentableInBatchProxy(path: []const u8) bool {
    for (path) |c| {
        if (c == '"' or c == '\r' or c == '\n' or c == 0x1a) return false;
    }
    return true;
}

// ── which host is this ────────────────────────────────────────────────────────

/// This machine, for `bin-compat: auto`.
///
/// Only ever a DEFAULT: every decision below takes the answer as an argument,
/// so both branches are reachable from a test on either platform.
pub fn nativeHost(io: Io) Host {
    if (@import("builtin").os.tag == .windows) return .windows;
    if (@import("builtin").os.tag != .linux) return .unix;

    var buf: [4096]u8 = undefined;
    const version = Dir.cwd().readFile(io, "/proc/version", &buf) catch return .unix;
    const docker = util.fileExists(io, "/.dockerenv") or
        util.fileExists(io, "/run/.containerenv") or
        util.fileExists(io, "/var/run/.containerenv");
    return if (wslFromProbe(version, docker)) .wsl else .unix;
}

/// `Platform::isWindowsSubsystemForLinux`, as a function of what it reads.
///
/// The Docker exclusion is Composer's and it matters: Docker Desktop's Linux VM
/// also reports a `microsoft` kernel, and a container's `vendor/` is not
/// reachable from Windows, so writing `.bat` files into it is output Composer
/// would not have produced.
fn wslFromProbe(proc_version: []const u8, in_container: bool) bool {
    if (in_container) return false;
    // `stripos` — the string is `Microsoft` on WSL1 and `microsoft` on WSL2.
    var i: usize = 0;
    while (i + "microsoft".len <= proc_version.len) : (i += 1) {
        if (std.ascii.startsWithIgnoreCase(proc_version[i..], "microsoft")) return true;
    }
    return false;
}

// ── tests ─────────────────────────────────────────────────────────────────────

const testing = std.testing;

/// The three inputs the shape check distinguishes.
const php_with_shebang = "#!/usr/bin/env php\n<?php\n";
const php_bare = "<?php\n";
const not_php = "#!/bin/sh\necho hi\n";

// The corpus is every launcher Composer 2.11.2 writes for 19 target shapes
// across two layouts, in both the Unix and the Windows form — generated by
// calling `BinaryInstaller::generateUnixyProxyCode` and
// `::generateWindowsProxyCode` themselves, never by writing an expected string
// here. It is the only form of evidence available for the `.bat` on a machine
// that cannot run one: `bin-compat: full` takes the same branch on Unix that
// Windows takes for `auto`, so the bytes are Composer's own.
test "every launcher shape matches the one Composer wrote" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const corpus = try std.json.parseFromSliceLeaky(
        std.json.Value,
        a,
        @embedFile("testdata/binary_shapes.json"),
        .{},
    );

    var unixy: usize = 0;
    var bat: usize = 0;
    for (corpus.object.get("launchers").?.array.items) |row| {
        const o = row.object;
        const link = o.get("link").?.string;
        const target = o.get("bin").?.string;
        const first_bytes = o.get("head").?.string;
        const want = o.get("out").?.string;

        const got = if (std.mem.eql(u8, o.get("kind").?.string, "bat")) blk: {
            bat += 1;
            break :blk try batProxy(a, link, target, first_bytes);
        } else blk: {
            unixy += 1;
            break :blk try proxy(a, try pathsFor(a, link, target, o.get("vendor").?.string, first_bytes));
        };

        testing.expectEqualStrings(want, got) catch |e| {
            std.debug.print("kind={s} bin={s} link={s}\n", .{
                o.get("kind").?.string, target, link,
            });
            return e;
        };
    }
    try testing.expectEqual(@as(usize, 38), unixy);
    try testing.expectEqual(@as(usize, 38), bat);
}

// `determineBinaryCaller` decides which program the `.bat` names, and it is the
// one part of the Windows launcher that depends on the target's CONTENT. Every
// row is Composer's own answer for a file written with that first line.
test "the .bat caller is the one Composer determined" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const corpus = try std.json.parseFromSliceLeaky(
        std.json.Value,
        a,
        @embedFile("testdata/binary_shapes.json"),
        .{},
    );

    var checked: usize = 0;
    for (corpus.object.get("callers").?.array.items) |row| {
        const o = row.object;
        const got = try binaryCaller(a, o.get("bin").?.string, o.get("head").?.string);
        testing.expectEqualStrings(o.get("caller").?.string, got) catch |e| {
            std.debug.print("bin={s} head={s}\n", .{ o.get("bin").?.string, o.get("head").?.string });
            return e;
        };
        checked += 1;
    }
    try testing.expectEqual(@as(usize, 58), checked);
}

test "a bin path Composer refuses is refused here" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const corpus = try std.json.parseFromSliceLeaky(
        std.json.Value,
        a,
        @embedFile("testdata/binary_shapes.json"),
        .{},
    );

    var checked: usize = 0;
    for (corpus.object.get("safe").?.array.items) |row| {
        const o = row.object;
        const bin = o.get("bin").?.string;
        testing.expectEqual(o.get("safe").?.bool, isSafeBinPath(bin)) catch |e| {
            std.debug.print("bin={s}\n", .{bin});
            return e;
        };
        checked += 1;
    }
    try testing.expectEqual(@as(usize, 20), checked);
}

// The corpus rows were produced by running `installBinaries` with each of the
// four `bin-compat` values on a Unix host and listing what landed in the bin
// directory, so this asserts the EFFECT of the config key and not its parse.
test "bin-compat decides which files land, per Composer's own install run" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const corpus = try std.json.parseFromSliceLeaky(
        std.json.Value,
        a,
        @embedFile("testdata/binary_shapes.json"),
        .{},
    );

    var checked: usize = 0;
    for (corpus.object.get("modes").?.array.items) |row| {
        const o = row.object;
        const declared = o.get("bin").?.string;
        const compat: settings.BinCompat = if (std.mem.eql(u8, o.get("bin_compat").?.string, "full"))
            .full
        else if (std.mem.eql(u8, o.get("bin_compat").?.string, "proxy"))
            .proxy
        else if (std.mem.eql(u8, o.get("bin_compat").?.string, "symlink"))
            .symlink
        else
            .auto;

        const name = std.fs.path.basename(declared);
        const is_bat = std.mem.endsWith(u8, declared, ".bat");
        const want = shapes(compat, .unix, is_bat);

        var files: std.ArrayList([]const u8) = .empty;
        if (want.unixy) try files.append(a, name);
        if (want.bat) try files.append(a, if (is_bat) name else try std.fmt.allocPrint(a, "{s}.bat", .{name}));

        const recorded = o.get("files").?.array.items;
        try testing.expectEqual(recorded.len, files.items.len);
        for (recorded, files.items) |r, f| try testing.expectEqualStrings(r.string, f);

        // Composer 2.2 removed the symlink behaviour; the value is accepted,
        // deprecated, and produces the same regular file as `proxy`.
        try testing.expectEqual(@as(usize, 0), o.get("symlinks").?.array.items.len);
        checked += 1;
    }
    try testing.expectEqual(@as(usize, 8), checked);
}

test "bin-compat auto follows the host, and the other three do not" {
    // Composer: `auto` becomes `full` on Windows and under WSL, and stays a
    // bare proxy everywhere else.
    try testing.expectEqual(Shapes{ .unixy = true, .bat = false }, shapes(.auto, .unix, false));
    try testing.expectEqual(Shapes{ .unixy = true, .bat = true }, shapes(.auto, .windows, false));
    try testing.expectEqual(Shapes{ .unixy = true, .bat = true }, shapes(.auto, .wsl, false));

    // `full` writes both everywhere — the one value that makes the Windows
    // output testable on a Unix machine.
    try testing.expectEqual(Shapes{ .unixy = true, .bat = true }, shapes(.full, .unix, false));

    // `proxy` and `symlink` are the Unix shape on every host, Windows included.
    for ([_]settings.BinCompat{ .proxy, .symlink }) |compat| {
        for ([_]Host{ .unix, .windows, .wsl }) |host| {
            try testing.expectEqual(Shapes{ .unixy = true, .bat = false }, shapes(compat, host, false));
        }
    }

    // A target that is itself a `.bat` gets NO Unix proxy: the `.bat` takes the
    // extensionless link, which is the one case where the two shapes do not
    // sit side by side.
    try testing.expectEqual(Shapes{ .unixy = false, .bat = true }, shapes(.full, .unix, true));
    try testing.expectEqual(Shapes{ .unixy = true, .bat = false }, shapes(.proxy, .windows, true));
}

test "WSL is a windows host, a container with a microsoft kernel is not" {
    const wsl2 = "Linux version 5.15.0-microsoft-standard-WSL2 (gcc ...)";
    const wsl1 = "Linux version 4.4.0-Microsoft (Microsoft@Microsoft.com)";
    const plain = "Linux version 6.8.0-45-generic (buildd@lcy02)";

    try testing.expect(wslFromProbe(wsl2, false));
    try testing.expect(wslFromProbe(wsl1, false));
    try testing.expect(!wslFromProbe(plain, false));

    // Docker Desktop's VM reports the same kernel and its `vendor/` is not
    // reachable from Windows — Composer excludes it, so `.bat` files there
    // would be output Composer never wrote.
    try testing.expect(!wslFromProbe(wsl2, true));
}

test "the proxy sets the globals a composer binary expects" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var paths = try Paths.forDefault(a, "seld/jsonlint/bin/jsonlint");
    paths.head = php_with_shebang;
    const php = try proxy(a, paths);

    try testing.expect(std.mem.startsWith(u8, php, "#!/usr/bin/env php\n<?php"));
    try testing.expect(std.mem.indexOf(u8, php, "$GLOBALS['_composer_bin_dir'] = __DIR__;") != null);
    // Composer's own spelling: two concatenated literals, not one. Matching it
    // is what lets a generated proxy be diffed against Composer's.
    try testing.expect(std.mem.indexOf(u8, php, "$GLOBALS['_composer_autoload_path'] = __DIR__ . '/..'.'/autoload.php';") != null);
    try testing.expect(std.mem.indexOf(u8, php, "return include __DIR__ . '/..'.'/seld/jsonlint/bin/jsonlint';") != null);
}

test "a target with no shebang gets no stream wrapper, and no hint line" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var paths = try Paths.forDefault(a, "acme/tool/bin/tool");
    paths.head = php_bare;
    const php = try proxy(a, paths);

    // The wrapper's whole job is stripping a shebang. A target without one
    // needs none, and Composer emits neither it nor the sentence explaining it.
    try testing.expect(std.mem.indexOf(u8, php, "BinProxyWrapper") == null);
    try testing.expect(std.mem.indexOf(u8, php, "stream wrapper") == null);
    try testing.expect(std.mem.indexOf(u8, php, "@generated") != null);
}

test "a shebang'd target gets the wrapper, without PHPUnit's two extras" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var paths = try Paths.forDefault(a, "nikic/php-parser/bin/php-parse");
    paths.head = php_with_shebang;
    const php = try proxy(a, paths);

    try testing.expect(std.mem.indexOf(u8, php, "BinProxyWrapper") != null);
    try testing.expect(std.mem.indexOf(u8, php, "$opened_path = $this->realpath;") != null);
    try testing.expect(std.mem.indexOf(u8, php, "'phpvfscomposer://'.$this->realpath") == null);
    try testing.expect(std.mem.indexOf(u8, php, "str_replace('__DIR__'") == null);
    try testing.expect(std.mem.indexOf(u8, php, "__PHPUNIT_ISOLATION") == null);
}

test "only the real phpunit binary gets the PHPUnit workarounds" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var unit = try Paths.forDefault(a, "phpunit/phpunit/phpunit");
    unit.head = php_with_shebang;
    unit.is_phpunit = true;
    const php = try proxy(a, unit);

    try testing.expect(std.mem.indexOf(u8, php, "__PHPUNIT_ISOLATION_EXCLUDE_LIST") != null);
    try testing.expect(std.mem.indexOf(u8, php, "$opened_path = 'phpvfscomposer://'.$this->realpath;") != null);
    try testing.expect(std.mem.indexOf(u8, php, "str_replace('__FILE__'") != null);

    // A package that merely ships a binary CALLED phpunit is not PHPUnit, and
    // `pathsFor` decides that from the path rather than the name.
    try testing.expect(!try isPhpUnit(a, "/p/vendor", "/p/vendor/acme/tools/bin/phpunit"));
    try testing.expect(try isPhpUnit(a, "/p/vendor", "/p/vendor/phpunit/phpunit/phpunit"));
    // Relocated by `installer-paths`, it is not Composer's PHPUnit either.
    try testing.expect(!try isPhpUnit(a, "/p/vendor", "/p/tools/phpunit/phpunit/phpunit"));
}

test "a target that is not PHP gets a shell proxy, not an include" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var paths = try Paths.forDefault(a, "acme/tool/bin/tool.sh");
    paths.head = not_php;
    const sh = try proxy(a, paths);

    // `include`ing a shell script would be a PHP syntax error at run time.
    try testing.expect(std.mem.startsWith(u8, sh, "#!/usr/bin/env sh"));
    // The basename is single-quoted OUTSIDE the double-quoted `${dir}/`, which
    // is how Composer 2.11 writes it.
    try testing.expect(std.mem.indexOf(u8, sh, "exec \"${dir}/\"'tool.sh' \"$@\"") != null);
    try testing.expect(std.mem.indexOf(u8, sh, "COMPOSER_RUNTIME_BIN_DIR") != null);
    try testing.expect(std.mem.indexOf(u8, sh, "<?php") == null);
}

test "a non-PHP shebang does not reach the proxy's own first line" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // A PHP file that asks for node: the proxy is PHP, so its shebang must be
    // php. The stream wrapper still appears, because the TARGET has a shebang.
    var paths = try Paths.forDefault(a, "acme/node/bin/cli");
    paths.head = "#!/usr/bin/env node\n<?php\n";
    const php = try proxy(a, paths);
    try testing.expect(std.mem.startsWith(u8, php, "#!/usr/bin/env php\n"));
    try testing.expect(std.mem.indexOf(u8, php, "BinProxyWrapper") != null);

    // A versioned PHP is still PHP and is carried over verbatim.
    paths.head = "#!/usr/bin/php8.1\n<?php\n";
    try testing.expect(std.mem.startsWith(u8, try proxy(a, paths), "#!/usr/bin/php8.1\n"));
}

test "shapeOf tells the three openings apart" {
    try testing.expect(shapeOf(php_bare).is_php);
    try testing.expectEqualStrings("", shapeOf(php_bare).shebang);

    try testing.expect(shapeOf(php_with_shebang).is_php);
    try testing.expectEqualStrings("#!/usr/bin/env php", shapeOf(php_with_shebang).shebang);

    try testing.expect(!shapeOf(not_php).is_php);

    // A target that could not be read at all: treated as not PHP, because an
    // empty head means the file could not be classified.
    try testing.expect(shapeOf("").is_php == false);

    // Composer's regex allows whitespace between the shebang and the tag, and
    // `rtrim` takes the trailing spaces of the shebang itself.
    try testing.expect(shapeOf("#!/usr/bin/env php\n\n  <?php").is_php);
    try testing.expectEqualStrings("#!/usr/bin/env php", shapeOf("#!/usr/bin/env php  \t\r\n<?php").shebang);
}

test "an interpreter is told from a wrapper, and PHP from everything else" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The capture may hold a `/` AFTER its first space, so the final `/` of
    // Composer's pattern is not the last one in the line.
    try testing.expectEqualStrings("/opt/php", (try shebangCaller(a, "#!/usr/bin/env /opt/php")).?);
    try testing.expectEqualStrings("php", (try shebangCaller(a, "#!/usr/bin/env php")).?);
    try testing.expectEqualStrings("php8.1", (try shebangCaller(a, "#!/usr/bin/php8.1")).?);
    try testing.expectEqualStrings("env -i", (try shebangCaller(a, "#!/usr/bin/env -i")).?);

    // No slash at all, and a lone `env`, are both nothing Composer can call.
    try testing.expect(try shebangCaller(a, "#!php") == null);
    try testing.expect(try shebangCaller(a, "#!/usr/bin/env") == null);
    try testing.expect(try shebangCaller(a, "not a shebang") == null);
    // An unsafe character is refused rather than quoted.
    try testing.expect(try shebangCaller(a, "#!/usr/bin/env ph$p") == null);

    try testing.expect(isPhpInterpreter("php"));
    try testing.expect(isPhpInterpreter("php8.1"));
    try testing.expect(isPhpInterpreter("php -d memory_limit=-1"));
    try testing.expect(!isPhpInterpreter("phpdbg"));
    try testing.expect(!isPhpInterpreter("node"));
    try testing.expect(!isPhpInterpreter("sh -e"));
}

test "a nested bin path keeps its directories but is named by its basename" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // symfony/var-dumper declares "Resources/bin/var-dump-server": the launcher
    // is `vendor/bin/var-dump-server`, pointing at the full inner path.
    var paths = try Paths.forDefault(a, "symfony/var-dumper/Resources/bin/var-dump-server");
    paths.head = php_with_shebang;
    const php = try proxy(a, paths);
    try testing.expect(std.mem.indexOf(u8, php, "'/..'.'/symfony/var-dumper/Resources/bin/var-dump-server';") != null);
    try testing.expectEqualStrings("var-dump-server", std.fs.path.basename("Resources/bin/var-dump-server"));
}

// The two expectations below are the literals Composer 2.10.3 wrote into
// `bin/php-parse` for a project with `vendor-dir: lib/vendor, bin-dir: bin` —
// recorded from the generated file, not derived.
test "a moved bin-dir changes both literals, and they stop agreeing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const lay = try layout.resolve(a, null, "/p", .{
        .config_vendor_dir = "lib/vendor",
        .config_bin_dir = "bin",
    });
    const paths = try pathsFor(
        a,
        try std.fs.path.join(a, &.{ lay.bin, "php-parse" }),
        "/p/lib/vendor/nikic/php-parser/bin/php-parse",
        lay.vendor,
        php_bare,
    );

    try testing.expectEqualStrings("__DIR__ . '/..'.'/lib/vendor/autoload.php'", paths.autoload);
    try testing.expectEqualStrings(
        "__DIR__ . '/..'.'/lib/vendor/nikic/php-parser/bin/php-parse'",
        paths.target,
    );

    const php = try proxy(a, paths);
    try testing.expect(std.mem.indexOf(u8, php, "return include __DIR__ . '/..'.'/lib/vendor/nikic/php-parser/bin/php-parse';") != null);
}

test "a path that would close the proxy's comment is neutralised" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqualStrings("../a* /b", try commentPath(a, "../a*/b"));
    try testing.expectEqualStrings("../a b", try commentPath(a, "../a\nb"));
    try testing.expectEqualStrings("../ok/bin/x", try commentPath(a, "../ok/bin/x"));
}

test "a bin directory with a quote in it loses the .bat, not the binary" {
    // `isSafeBinPath` guards the DECLARED path and `isRepresentableInBatchProxy`
    // the absolute one, and they are deliberately different widths.
    try testing.expect(isSafeBinPath("bin/tool"));
    // A space is above the control range and not in the unsafe set.
    try testing.expect(isSafeBinPath("bin/to ol"));
    try testing.expect(isRepresentableInBatchProxy("/home/me/p/vendor/bin"));
    try testing.expect(!isRepresentableInBatchProxy("/home/m\"e/p/vendor/bin"));
    try testing.expect(!isRepresentableInBatchProxy("/home/me\r/p"));
    // A space is fine for the `.bat` and fine for the declared path too.
    try testing.expect(isRepresentableInBatchProxy("/Users/me/My Project/vendor/bin"));
}

test "a bin that climbs out of its package is not installed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expect(try isInsidePackage(a, "/p/vendor/acme/tool", "/p/vendor/acme/tool/bin/tool"));
    try testing.expect(try isInsidePackage(a, "/p/vendor/acme/tool/", "/p/vendor/acme/tool/bin/tool"));

    // `"bin": ["../../../usr/bin/rm"]` — a launcher for it would point out of
    // the tree entirely. Composer refuses the project when it LOADS a manifest
    // like this; the installer checks it again, and so does this.
    try testing.expect(!try isInsidePackage(a, "/p/vendor/acme/tool", "/p/vendor/acme/tool/../../../usr/bin/rm"));
    try testing.expect(!try isInsidePackage(a, "/p/vendor/acme/tool", "/p/vendor/acme/toolkit/bin/x"));
    // The package directory itself is not a binary inside it.
    try testing.expect(!try isInsidePackage(a, "/p/vendor/acme/tool", "/p/vendor/acme/tool"));
}
