//! `config` and `init` — reading and writing `composer.json` itself.
//!
//! `config` is the command that keeps a manifest edit out of an editor: setting
//! `config.vendor-dir` by hand is easy to get wrong in a file that already has
//! a `config` block, and the whole point of `jsonedit.zig` is that doing it
//! this way changes one line rather than reformatting the file.
//!
//! The key space is Composer's, and it is not flat. `vendor-dir` means
//! `config.vendor-dir`; `name` means the top-level `name`. A key naming a
//! section this package does not know is still settable — the manifest is the
//! project's, not this tool's, and refusing to write a key because it is not on
//! a list would make `config` useless the day Composer adds one.

const std = @import("std");
const advisory = @import("advisory.zig");
const auth = @import("auth.zig");
const edit = @import("edit.zig");
const fetch = @import("fetch.zig");
const git = @import("git.zig");
const rootfile = @import("rootfile.zig");
const jsonedit = @import("jsonedit.zig");
const manifest = @import("manifest.zig");
const phpjson = @import("phpjson.zig");
const util = @import("util.zig");
const prompt = @import("report.zig");

const Io = std.Io;
const Dir = std.Io.Dir;
const EnvMap = std.process.Environ.Map;

/// Top-level keys that are NOT nested under `config`.
///
/// Everything else a bare key names goes to `config.<key>`, which is what
/// `composer config vendor-dir lib/vendor` does.
const root_level = [_][]const u8{
    "name",              "description",   "version",              "type",
    "keywords",          "homepage",      "readme",               "time",
    "license",           "authors",       "support",              "funding",
    "minimum-stability", "prefer-stable", "autoload",             "autoload-dev",
    "repositories",      "extra",         "scripts",              "bin",
    "archive",           "abandoned",     "non-feature-branches",
};

/// The dotted path a key resolves to.
///
/// `["config", "vendor-dir"]` for `vendor-dir`, `["name"]` for `name`,
/// `["extra", "branch-alias"]` for `extra.branch-alias`.
pub fn pathOf(allocator: std.mem.Allocator, key: []const u8) ![]const []const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, key, '.');
    while (it.next()) |p| if (p.len > 0) try parts.append(allocator, p);
    if (parts.items.len == 0) return parts.toOwnedSlice(allocator);

    const head = parts.items[0];
    for (root_level) |r| {
        if (std.mem.eql(u8, head, r)) return parts.toOwnedSlice(allocator);
    }
    if (std.mem.eql(u8, head, "config")) return parts.toOwnedSlice(allocator);

    // A bare key is a `config` key.
    var prefixed: std.ArrayList([]const u8) = .empty;
    try prefixed.append(allocator, "config");
    try prefixed.appendSlice(allocator, parts.items);
    return prefixed.toOwnedSlice(allocator);
}

/// Where a `config` run reads and writes: the project manifest, or the machine's
/// `config.json` under `-g`.
pub const Target = struct {
    /// The file, as the filesystem names it.
    path: []const u8,
    /// The file, as a message names it: `composer.json` in a project, the full
    /// path under `-g`. Also what `--source` prints.
    name: []const u8,
    /// `-g`: the machine's config.json, which holds `config.*` keys only.
    global: bool = false,
    /// The directory `--absolute` resolves a relative `*-dir` value against.
    base: []const u8,
};

/// The flags that change what a read or a write does.
pub const Flags = struct {
    /// `--json`: the value is strict JSON.
    json: bool = false,
    /// `--merge`: combine the value with the current one.
    merge: bool = false,
    /// `--absolute`: a `*-dir` value is returned as a path under `Target.base`.
    absolute: bool = false,
    /// `--source`: print where the value came from after it.
    source: bool = false,
};

/// `hkm ppkg config <key>` — print one value.
pub fn get(allocator: std.mem.Allocator, io: Io, t: Target, flags: Flags, key: []const u8) !u8 {
    const source = try read(allocator, io, t) orelse return 1;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, source, .{}) catch {
        prompt.err(try std.fmt.allocPrint(allocator, "{s} could not be parsed.", .{t.name}));
        return 1;
    };

    const path = try pathOf(allocator, key);
    var cursor = parsed;
    for (path) |segment| {
        if (cursor != .object) {
            prompt.err(try std.fmt.allocPrint(allocator, "'{s}' is not set.", .{key}));
            return 1;
        }
        cursor = cursor.object.get(segment) orelse {
            prompt.err(try std.fmt.allocPrint(allocator, "'{s}' is not set.", .{key}));
            return 1;
        };
    }

    var text = try render(allocator, cursor);
    if (isDirKey(path) and cursor == .string) {
        if (std.mem.indexOf(u8, cursor.string, "{$") != null) {
            // Composer expands these; ppkg does not yet, so it refuses rather than
            // print a path with the placeholder still in it.
            prompt.err(try std.fmt.allocPrint(allocator, "'{s}' uses a {{$...}} placeholder, which config does not expand yet.", .{key}));
            return 1;
        }
        text = trimTrailingSlashes(cursor.string);
        if (flags.absolute) text = try absoluteUnder(allocator, t.base, text);
    }
    if (flags.source) text = try std.fmt.allocPrint(allocator, "{s} ({s})", .{ text, t.name });
    prompt.raw(text);
    return 0;
}

/// `hkm ppkg config --list` — every key that is set, in dotted form.
pub fn list(allocator: std.mem.Allocator, io: Io, t: Target, flags: Flags) !u8 {
    const source = try read(allocator, io, t) orelse return 1;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, source, .{}) catch {
        prompt.err(try std.fmt.allocPrint(allocator, "{s} could not be parsed.", .{t.name}));
        return 1;
    };
    if (parsed != .object) return 1;

    const suffix = if (flags.source)
        try std.fmt.allocPrint(allocator, " ({s})", .{t.name})
    else
        "";

    prompt.section(t.name);
    var it = parsed.object.iterator();
    while (it.next()) |e| {
        // One level of nesting is expanded, which is where every settable key
        // lives; a deeper tree is printed as the JSON it is rather than
        // flattened into paths nothing can set.
        if (e.value_ptr.* == .object and isFlat(e.value_ptr.object)) {
            var inner = e.value_ptr.object.iterator();
            while (inner.next()) |sub| {
                prompt.item(
                    try std.fmt.allocPrint(allocator, "{s}.{s}", .{ e.key_ptr.*, sub.key_ptr.* }),
                    try std.fmt.allocPrint(allocator, "{s}{s}", .{ try render(allocator, sub.value_ptr.*), suffix }),
                );
            }
            continue;
        }
        prompt.item(e.key_ptr.*, try std.fmt.allocPrint(allocator, "{s}{s}", .{ try render(allocator, e.value_ptr.*), suffix }));
    }
    prompt.blank();
    return 0;
}

/// `hkm ppkg config <key> <value>` — set one value.
///
/// The value is read as JSON when it parses as JSON (`true`, `42`, `["a"]`) and
/// as a string otherwise, which is how `config sort-packages true` sets a bool
/// and `config vendor-dir lib/vendor` sets a string without either needing
/// quoting rules of its own. `--json` makes that strict, and is honoured for
/// `extra.*` only: any other key refuses it rather than store a string Composer
/// would have decoded.
pub fn set(
    allocator: std.mem.Allocator,
    io: Io,
    t: Target,
    flags: Flags,
    key: []const u8,
    raw_value: []const u8,
) !u8 {
    const path = try pathOf(allocator, key);
    if (path.len == 0 or path.len > 2) {
        prompt.err("config: only top-level keys and one level of nesting can be set.");
        return 2;
    }
    if (isRepositoryKey(path)) {
        prompt.err("config: repositories are not set here yet; edit the repositories list in the manifest.");
        return 2;
    }
    if (t.global and !std.mem.eql(u8, path[0], "config")) {
        prompt.err(try std.fmt.allocPrint(allocator, "'{s}' is a project setting and cannot be set in the global config.json.", .{key}));
        return 1;
    }

    const source = try read(allocator, io, t) orelse return 1;
    var doc = jsonedit.Document.init(allocator, source) catch {
        prompt.err(try std.fmt.allocPrint(allocator, "{s} is not a JSON object.", .{t.name}));
        return 1;
    };

    var value: std.json.Value = undefined;
    if (flags.json) {
        if (!(path.len == 2 and std.mem.eql(u8, path[0], "extra"))) {
            prompt.err(try std.fmt.allocPrint(allocator, "config: --json is honoured for extra.* keys only, not '{s}'.", .{key}));
            return 2;
        }
        value = std.json.parseFromSliceLeaky(std.json.Value, allocator, raw_value, .{}) catch {
            prompt.err(try std.fmt.allocPrint(allocator, "config: '{s}' is not valid JSON.", .{raw_value}));
            return 1;
        };
        if (flags.merge) value = try mergeWithCurrent(allocator, source, path, value);
    } else {
        if (flags.merge) {
            prompt.err("config: --merge needs --json, and applies to extra.* keys.");
            return 2;
        }
        value = parseValue(allocator, raw_value);
    }

    const ok = if (path.len == 1)
        try doc.addMainKey(path[0], value)
    else
        try doc.addSubNode(path[0], path[1], value);

    if (!ok) {
        prompt.err(try std.fmt.allocPrint(allocator, "config: could not set '{s}'.", .{key}));
        return 1;
    }

    try ensureParentDir(allocator, io, t.path);
    try util.writeFileAtomic(io, t.path, try doc.output());
    prompt.item(key, try render(allocator, value));
    return 0;
}

/// Create the file's parent directory, as Composer's `JsonFile::write` does.
///
/// Without this, `config -g` fails on any machine where `$COMPOSER_HOME` does
/// not exist yet — which is every fresh machine, and the first thing a new user
/// does with the flag. `util.writeFileAtomic` deliberately does not create
/// directories: for a generated file inside `vendor/` a missing parent means
/// the caller got the path wrong, and creating it would hide that. Writing a
/// config file is the case where Composer really does create the tree.
///
/// Both refusals are Composer's own distinction: a path that exists and is not
/// a directory is a different mistake from one that could not be created, and
/// telling them apart is what lets someone fix it.
fn ensureParentDir(allocator: std.mem.Allocator, io: Io, path: []const u8) !void {
    const dir = std.fs.path.dirname(path) orelse return;
    if (util.dirExists(Dir.cwd(), io, dir)) return;
    if (util.fileExists(io, dir)) {
        prompt.err(try std.fmt.allocPrint(allocator, "{s} exists and is not a directory.", .{dir}));
        return error.NotADirectory;
    }
    // `createDirPath`, not `createDir`: `$COMPOSER_HOME` can be several levels
    // deep and none of it need exist. This is Composer's `mkdir($dir, 0777, true)`.
    Dir.cwd().createDirPath(io, dir) catch {
        prompt.err(try std.fmt.allocPrint(allocator, "{s} does not exist and could not be created.", .{dir}));
        return error.MakeDirFailed;
    };
}

/// `hkm ppkg config --unset <key>`.
pub fn unset(allocator: std.mem.Allocator, io: Io, t: Target, key: []const u8) !u8 {
    const path = try pathOf(allocator, key);
    if (path.len == 0 or path.len > 2) {
        prompt.err("config: only top-level keys and one level of nesting can be unset.");
        return 2;
    }
    if (isRepositoryKey(path)) {
        prompt.err("config: repositories are not unset here yet; edit the repositories list in the manifest.");
        return 2;
    }
    if (t.global and !std.mem.eql(u8, path[0], "config")) {
        prompt.err(try std.fmt.allocPrint(allocator, "'{s}' is a project setting and cannot be unset in the global config.json.", .{key}));
        return 1;
    }

    const source = try read(allocator, io, t) orelse return 1;
    var doc = jsonedit.Document.init(allocator, source) catch {
        prompt.err(try std.fmt.allocPrint(allocator, "{s} is not a JSON object.", .{t.name}));
        return 1;
    };

    if (path.len == 1) {
        _ = try doc.removeMainKey(path[0]);
    } else {
        _ = try doc.removeSubNode(path[0], path[1]);
        // An emptied `config` block is noise; Composer's own `--unset` leaves
        // it, but leaving `"config": {}` behind is a diff for no reason.
        _ = try doc.removeMainKeyIfEmpty(path[0]);
    }

    try ensureParentDir(allocator, io, t.path);
    try util.writeFileAtomic(io, t.path, try doc.output());
    prompt.item(key, "unset");
    return 0;
}

/// `extra.*` with `--merge`: Composer's `array_merge` for two lists, and
/// `$value + $current` otherwise, so the new value's keys win and the current
/// ones fill in the rest.
fn mergeWithCurrent(allocator: std.mem.Allocator, source: []const u8, path: []const []const u8, value: std.json.Value) !std.json.Value {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, source, .{}) catch return value;
    if (parsed != .object) return value;
    const section = parsed.object.get(path[0]) orelse return value;
    if (section != .object) return value;
    const current = section.object.get(path[1]) orelse return value;

    if (value == .array and current == .array) {
        var out: std.ArrayList(std.json.Value) = .empty;
        try out.appendSlice(allocator, current.array.items);
        try out.appendSlice(allocator, value.array.items);
        return .{ .array = .fromOwnedSlice(allocator, try out.toOwnedSlice(allocator)) };
    }
    if (value == .object and current == .object) {
        var out: std.json.ObjectMap = .empty;
        var vi = value.object.iterator();
        while (vi.next()) |e| try out.put(allocator, e.key_ptr.*, e.value_ptr.*);
        var ci = current.object.iterator();
        while (ci.next()) |e| {
            if (!out.contains(e.key_ptr.*)) try out.put(allocator, e.key_ptr.*, e.value_ptr.*);
        }
        return .{ .object = out };
    }
    return value;
}

fn isDirKey(path: []const []const u8) bool {
    return path.len == 2 and std.mem.eql(u8, path[0], "config") and std.mem.endsWith(u8, path[1], "-dir");
}

fn isRepositoryKey(path: []const []const u8) bool {
    return std.mem.eql(u8, path[0], "repo") or std.mem.eql(u8, path[0], "repositories");
}

/// Composer's `rtrim($val, '/\\')`.
fn trimTrailingSlashes(s: []const u8) []const u8 {
    return std.mem.trimEnd(u8, s, "/\\");
}

/// `Config::realpath`: a value that is already absolute stays as it is, and a
/// relative one is joined under the base directory.
fn absoluteUnder(allocator: std.mem.Allocator, base: []const u8, value: []const u8) ![]const u8 {
    const absolute = value.len > 0 and (value[0] == '/' or value[0] == '\\' or
        (value.len > 1 and std.ascii.isAlphabetic(value[0]) and value[1] == ':') or
        std.mem.indexOf(u8, value, "://") != null);
    if (absolute) return value;
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ base, value });
}

// ── init ──────────────────────────────────────────────────────────────────────

pub const InitOptions = struct {
    /// Empty means "not given" throughout. Composer distinguishes a null option
    /// from an empty string, but only to turn `''` straight back into null for
    /// every one of these except `--author`, where `''` is an error; one spelling
    /// of absent is enough here.
    name: []const u8 = "",
    description: []const u8 = "",
    kind: []const u8 = "",
    license: []const u8 = "",
    homepage: []const u8 = "",
    author: []const u8 = "",
    /// `--require vendor/pkg:^1.0`, already split.
    require: []const manifest.Dep = &.{},
    require_dev: []const manifest.Dep = &.{},
    /// `--repository` — a URL, a `.json` path, or a JSON object, as given.
    repositories: []const []const u8 = &.{},
    /// `--autoload src/` → a psr-4 rule for a namespace derived from the name.
    autoload: []const u8 = "",
    stability: []const u8 = "",
    /// Accepted and inert. `composer init` has no such flag and overwrites, so
    /// honouring it would be the one difference that breaks a script moved
    /// across; it stays only so that an invocation written against the older
    /// `ppkg init`, which REQUIRED it to overwrite, still runs.
    force: bool = false,
};

/// What `init` has decided must happen next but cannot do itself.
///
/// Composer's `init` ends by running two OTHER commands — `dump-autoload` when
/// a PSR-4 mapping was set and nothing was required, and `update` when the
/// person answers yes to installing what they just required. Running them from
/// here would mean this module reaching the resolver, the layout and the
/// loader writer; the command line already has all three, so it is told what to
/// run instead. That is also what Composer does: `$this->getApplication()
/// ->find('dump-autoload')`.
pub const Followup = struct {
    /// Regenerate the autoloader: a mapping was written and nothing required.
    dump_autoload: bool = false,
    /// Resolve and install: something was required and the person said yes.
    install: bool = false,
    /// The relative path the mapping points at, for the closing hint lines.
    autoload_path: []const u8 = "",
    /// The namespace it maps, already stripped of its trailing separator.
    namespace: []const u8 = "",
};

/// `hkm ppkg init` — write a new `composer.json`.
///
/// This follows `composer init` rather than improving on it, because the whole
/// value of the command is that someone who knows Composer already knows this.
/// So: interactive by default, the same questions in the same order, the same
/// guesses for the name and the author, and the same silent overwrite. `-n`
/// takes every default without asking, which is what a script wants.
///
/// The one safeguard kept over Composer: when a manifest is already there, the
/// confirmation says it will be REPLACED. That is additive — Composer asks for
/// the same confirmation, just without saying what it costs — so a script,
/// which never reaches a prompt, behaves identically either way.
pub fn init(
    allocator: std.mem.Allocator,
    io: Io,
    env: ?*EnvMap,
    root_dir: []const u8,
    opts_in: InitOptions,
    /// Filled in with what the caller should run once this returns 0.
    followup: ?*Followup,
) !u8 {
    var opts = opts_in;
    const target = try path_of(allocator, env, root_dir);
    const existed = util.fileExists(io, target);

    // Composer's `initialize()`: the two guesses are made when NOT interactive.
    // Interactively they are offered as the default of their question instead,
    // which is the same value arrived at one step later.
    const guessed_name = try defaultPackageName(allocator, io, env, root_dir);
    const guessed_author = try defaultAuthor(allocator, io, env);

    if (!prompt.isInteractive()) {
        if (opts.name.len == 0) opts.name = guessed_name;
        if (opts.author.len == 0) opts.author = guessed_author orelse "";
    } else {
        const code = try interact(allocator, io, env, root_dir, &opts, guessed_name, guessed_author);
        if (code != 0) return code;
    }

    // Composer validates `--name` in `execute` too, so a bad one given on the
    // command line is refused in both modes.
    if (!validPackageName(opts.name)) {
        prompt.err(try std.fmt.allocPrint(
            allocator,
            "The package name {s} is invalid, it should be lowercase and have a vendor name, a forward slash, and a package name, matching: [a-z0-9_.-]+/[a-z0-9_.-]+",
            .{opts.name},
        ));
        return 1;
    }

    // Built as a value and pretty-printed, NOT assembled with `jsonedit`.
    // That module exists to preserve formatting a human chose; a file that does
    // not exist yet has no formatting to preserve, and Composer's own `init`
    // writes through `JsonFile::encode` for the same reason.
    //
    // The key ORDER below is Composer's, and it is neither the order the options
    // are documented in nor alphabetical. It falls out of how
    // `InitCommand::execute` builds the array, and the only way to get it right
    // is to follow those steps:
    //
    //   * the keys start in the order the OPTIONS WERE DEFINED, which is
    //     name, description, author, type, homepage, require, require-dev,
    //     stability, license, repository, autoload — so `homepage` lands before
    //     `license`, and `autoload` after it;
    //   * `author`, `repository` and `stability` are then each unset and
    //     re-added under another name, and in PHP that moves a key to the END.
    //     Hence `authors`, `repositories`, `minimum-stability`, in that order;
    //   * `require` is assigned LAST of all. An assignment to a key that is
    //     still there keeps its position, so a non-empty `require` stays up at
    //     position six — but an EMPTY one was dropped by the `array_filter`
    //     above (`$val !== []`), so assigning it appends, and `{}` comes out
    //     after `minimum-stability`.
    //
    // That last point is why this cannot be one `put` in one place.
    var root: std.json.ObjectMap = .empty;
    try root.put(allocator, "name", .{ .string = opts.name });
    if (opts.description.len > 0) try root.put(allocator, "description", .{ .string = opts.description });
    if (opts.kind.len > 0) try root.put(allocator, "type", .{ .string = opts.kind });
    if (opts.homepage.len > 0) try root.put(allocator, "homepage", .{ .string = opts.homepage });

    if (opts.require.len > 0) try root.put(allocator, "require", try linkObject(allocator, opts.require));
    if (opts.require_dev.len > 0) try root.put(allocator, "require-dev", try linkObject(allocator, opts.require_dev));

    if (opts.license.len > 0) try root.put(allocator, "license", .{ .string = opts.license });

    if (opts.autoload.len > 0) {
        // `acme/my-app` + `src/` → `Acme\MyApp\` => `src/`, which is the rule
        // Composer's interactive init offers and almost everyone accepts.
        var psr4: std.json.ObjectMap = .empty;
        try psr4.put(allocator, try namespaceFor(allocator, opts.name), .{ .string = opts.autoload });
        var block: std.json.ObjectMap = .empty;
        try block.put(allocator, "psr-4", .{ .object = psr4 });
        try root.put(allocator, "autoload", .{ .object = block });
    }

    if (opts.author.len > 0) {
        const parsed = splitAuthor(opts.author) catch |e| {
            prompt.err(switch (e) {
                AuthorError.BadEmail => try std.fmt.allocPrint(
                    allocator,
                    "Invalid email \"{s}\"",
                    .{bracketedEmail(std.mem.trim(u8, opts.author, " \t")) orelse opts.author},
                ),
                AuthorError.BadShape => "Invalid author string.  Must be in the formats: Jane Doe or John Smith <john@example.com>",
            });
            return 1;
        };
        var author: std.json.ObjectMap = .empty;
        try author.put(allocator, "name", .{ .string = parsed.name });
        if (parsed.email.len > 0) try author.put(allocator, "email", .{ .string = parsed.email });
        var arr: std.ArrayList(std.json.Value) = .empty;
        try arr.append(allocator, .{ .object = author });
        try root.put(allocator, "authors", .{ .array = .fromOwnedSlice(allocator, try arr.toOwnedSlice(allocator)) });
    }

    if (opts.repositories.len > 0) {
        var arr: std.ArrayList(std.json.Value) = .empty;
        for (opts.repositories) |spec| {
            const entry = repositoryFromString(allocator, io, env, root_dir, spec) catch {
                prompt.err(try std.fmt.allocPrint(
                    allocator,
                    "Invalid repository url ({s}) given. Has to be a .json file, an http url or a JSON object.",
                    .{spec},
                ));
                return 1;
            };
            try arr.append(allocator, entry);
        }
        try root.put(allocator, "repositories", .{ .array = .fromOwnedSlice(allocator, try arr.toOwnedSlice(allocator)) });
    }

    if (opts.stability.len > 0) try root.put(allocator, "minimum-stability", .{ .string = opts.stability });

    // See the note above: an empty `require` is written HERE, at the end, and
    // it is always written. A manifest with no `require` key at all is a file
    // whose owner's next act is to hand-edit one in.
    if (opts.require.len == 0) try root.put(allocator, "require", try linkObject(allocator, opts.require));

    var out: std.ArrayList(u8) = .empty;
    try phpjson.encode(allocator, &out, .{ .object = root }, .{
        .escape_slashes = false,
        .escape_unicode = false,
        .pretty = true,
    });
    try out.append(allocator, '\n');

    // Composer shows the document and asks before writing it.
    if (prompt.isInteractive()) {
        prompt.blank();
        prompt.raw(out.items);
        prompt.blank();
        const question = if (existed)
            try std.fmt.allocPrint(allocator, "Do you confirm generation, REPLACING the {s} already here [yes]? ", .{rootfile.manifestName(env)})
        else
            try allocator.dupe(u8, "Do you confirm generation [yes]? ");
        if (!prompt.confirm(question, true)) {
            prompt.err("Command aborted");
            return 1;
        }
    } else {
        prompt.note(try std.fmt.allocPrint(allocator, "Writing {s}", .{target}));
    }

    try ensureParentDir(allocator, io, target);
    try util.writeFileAtomic(io, target, out.items);

    // Composer writes the file, validates it against the manifest SCHEMA, and
    // on failure deletes it again and exits 1. That order is observable — the
    // message says "Writing …" before it says the document is wrong — so it is
    // kept, rather than checking first and never writing.
    //
    // This is NOT a general schema validator. `init` writes free-form strings,
    // objects of strings and arrays, and `minimum-stability` is the only key
    // among them that a schema can reject: its value is an ENUM. Anything else
    // the schema would catch cannot be produced from these options.
    if (opts.stability.len > 0 and !schemaStability(opts.stability)) {
        prompt.err("Schema validation error, aborting");
        prompt.err(try std.fmt.allocPrint(
            allocator,
            "\"{s}\" does not match the expected JSON schema:\n - minimum-stability : Does not have a value in the enumeration [\"dev\",\"alpha\",\"beta\",\"rc\",\"RC\",\"stable\"]",
            .{target},
        ));
        Dir.cwd().deleteFile(io, target) catch {};
        return 1;
    }

    if (!prompt.isInteractive()) prompt.raw(out.items);

    const has_dependencies = opts.require.len > 0 or opts.require_dev.len > 0;

    if (opts.autoload.len > 0) {
        // Composer's `ensureDirectoryExists($autoloadPath)`. A PSR-4 rule
        // pointing at a directory that is not there makes `dump-autoload`
        // map nothing, silently.
        const dir = try absoluteUnder(allocator, root_dir, opts.autoload);
        Dir.cwd().createDirPath(io, util.trimSlash(dir)) catch {};
        if (followup) |f| {
            f.autoload_path = opts.autoload;
            f.namespace = std.mem.trimEnd(u8, try namespaceFor(allocator, opts.name), "\\");
            // Only when nothing was required: with dependencies the install
            // that follows writes the loader anyway.
            f.dump_autoload = !has_dependencies;
        }
    }

    // The two offers Composer makes to a project that is under git, in its
    // order. Both only ever APPEND a line, and only when the line is not
    // already there.
    if (prompt.isInteractive() and util.dirExists(Dir.cwd(), io, try absoluteUnder(allocator, root_dir, ".git"))) {
        const ignore_file = try absoluteUnder(allocator, root_dir, ".gitignore");
        if (!hasLineMatching(allocator, io, ignore_file, isVendorIgnoreLine)) {
            if (prompt.confirm("Would you like the vendor directory added to your .gitignore [yes]? ", true)) {
                appendLine(allocator, io, ignore_file, "/vendor/") catch
                    prompt.warn("Could not write .gitignore.");
            }
        }

        // Composer asks this one only for a library, which is what an absent
        // `type` also means.
        if (opts.kind.len == 0 or std.mem.eql(u8, opts.kind, "library")) {
            const attributes_file = try absoluteUnder(allocator, root_dir, ".gitattributes");
            if (!hasLineMatching(allocator, io, attributes_file, isLockExportIgnoreLine)) {
                if (prompt.confirm("Would you like composer.lock marked as export-ignore in your .gitattributes [yes]? ", true)) {
                    appendLine(allocator, io, attributes_file, "composer.lock export-ignore") catch
                        prompt.warn("Could not write .gitattributes.");
                }
            }
        }
    }

    if (prompt.isInteractive() and has_dependencies) {
        if (prompt.confirm("Would you like to install dependencies now [yes]? ", true)) {
            if (followup) |f| f.install = true;
        }
    }

    return 0;
}

/// True when `path` already holds a line that `matches`. A file that is not
/// there holds no such line, which is not an error.
fn hasLineMatching(
    allocator: std.mem.Allocator,
    io: Io,
    path: []const u8,
    matches: *const fn ([]const u8) bool,
) bool {
    const text = Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024 * 1024)) catch return false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        if (matches(std.mem.trimEnd(u8, raw, "\r"))) return true;
    }
    return false;
}

/// Composer's `{^/?vendor(/\*?)?$}` — `vendor`, `/vendor`, `vendor/`, `vendor/*`
/// and the slashed forms of those.
fn isVendorIgnoreLine(line: []const u8) bool {
    var rest = line;
    if (rest.len > 0 and rest[0] == '/') rest = rest[1..];
    if (!std.mem.startsWith(u8, rest, "vendor")) return false;
    rest = rest["vendor".len..];
    return rest.len == 0 or std.mem.eql(u8, rest, "/") or std.mem.eql(u8, rest, "/*");
}

/// Composer's `{^/?composer\.lock\s.*(?<!\S)export-ignore(?!\S)\s*$}` — the
/// lockfile, whitespace, and `export-ignore` as a whole word somewhere after.
fn isLockExportIgnoreLine(line: []const u8) bool {
    var rest = line;
    if (rest.len > 0 and rest[0] == '/') rest = rest[1..];
    if (!std.mem.startsWith(u8, rest, "composer.lock")) return false;
    rest = rest["composer.lock".len..];
    if (rest.len == 0 or !isSpace(rest[0])) return false;
    var words = std.mem.tokenizeAny(u8, rest, " \t");
    while (words.next()) |w| {
        if (std.mem.eql(u8, w, "export-ignore")) return true;
    }
    return false;
}

/// Append `line` to `path`, creating it if need be, and adding the newline the
/// file is missing first — Composer's `addVendorIgnore`, which exists because a
/// file not ending in a newline would otherwise have two rules spliced into one.
fn appendLine(allocator: std.mem.Allocator, io: Io, path: []const u8, line: []const u8) !void {
    const existing = Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024 * 1024)) catch "";
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(allocator, existing);
    if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(allocator, '\n');
    try out.appendSlice(allocator, line);
    try out.append(allocator, '\n');
    try util.writeFileAtomic(io, path, out.items);
}

/// Composer's `interact()` — the guided sequence, in its order, with its
/// wording, each question defaulting to what the non-interactive run would have
/// used. Non-zero is a refusal that should end the command.
fn interact(
    allocator: std.mem.Allocator,
    io: Io,
    env: ?*EnvMap,
    root_dir: []const u8,
    opts: *InitOptions,
    guessed_name: []const u8,
    guessed_author: ?[]const u8,
) !u8 {
    var buf: [4096]u8 = undefined;

    prompt.blank();
    prompt.section("Welcome to the ppkg config generator");
    prompt.note("This command will guide you through creating your composer.json config.");
    prompt.blank();

    // 1. Package name. Re-asked until valid, which is `askAndValidate`.
    {
        const current: []const u8 = if (opts.name.len > 0) opts.name else guessed_name;
        while (true) {
            const q = try std.fmt.allocPrint(allocator, "Package name (<vendor>/<name>) [{s}]: ", .{current});
            const answer = prompt.ask(q, &buf) orelse {
                opts.name = current;
                break;
            };
            const typed = try allocator.dupe(u8, answer);
            if (validPackageName(typed)) {
                opts.name = typed;
                break;
            }
            prompt.err(try std.fmt.allocPrint(
                allocator,
                "The package name {s} is invalid, it should be lowercase and have a vendor name, a forward slash, and a package name, matching: [a-z0-9_.-]+/[a-z0-9_.-]+",
                .{typed},
            ));
            // `current` is deliberately NOT replaced with what was typed: the
            // question keeps offering the guess, which is what `askAndValidate`
            // does with a default it was given once.
        }
    }

    // 2. Description.
    {
        const q = try std.fmt.allocPrint(allocator, "Description [{s}]: ", .{opts.description});
        if (prompt.ask(q, &buf)) |answer| opts.description = try allocator.dupe(u8, answer);
    }

    // 3. Author, with `n` to skip — the only question whose skip word is not a
    //    blank line, because blank means "take the git identity".
    {
        const current = if (opts.author.len > 0) opts.author else (guessed_author orelse "");
        const q = if (current.len > 0)
            try std.fmt.allocPrint(allocator, "Author [{s}, n to skip]: ", .{current})
        else
            try allocator.dupe(u8, "Author [n to skip]: ");
        if (prompt.ask(q, &buf)) |answer| {
            if (eqIgnoreCase(answer, "n") or eqIgnoreCase(answer, "no")) {
                opts.author = "";
            } else {
                opts.author = try allocator.dupe(u8, answer);
            }
        } else {
            opts.author = current;
        }
    }

    // 4. Minimum stability.
    {
        const q = try std.fmt.allocPrint(allocator, "Minimum Stability [{s}]: ", .{opts.stability});
        while (prompt.ask(q, &buf)) |answer| {
            if (validStability(answer)) {
                opts.stability = try allocator.dupe(u8, answer);
                break;
            }
            prompt.err(try std.fmt.allocPrint(
                allocator,
                "Invalid minimum stability \"{s}\". Must be empty or one of: stable, RC, beta, alpha, dev",
                .{answer},
            ));
        }
    }

    // 5. Type.
    {
        const q = try std.fmt.allocPrint(
            allocator,
            "Package Type (e.g. library, project, metapackage, composer-plugin) [{s}]: ",
            .{opts.kind},
        );
        if (prompt.ask(q, &buf)) |answer| opts.kind = try allocator.dupe(u8, answer);
    }

    // 6. License. `COMPOSER_DEFAULT_LICENSE` seeds the default, as in Composer.
    {
        var current = opts.license;
        if (current.len == 0) {
            if (env) |e| current = e.get("COMPOSER_DEFAULT_LICENSE") orelse "";
        }
        const q = try std.fmt.allocPrint(allocator, "License [{s}]: ", .{current});
        opts.license = if (prompt.ask(q, &buf)) |answer| try allocator.dupe(u8, answer) else current;
    }

    prompt.blank();
    prompt.note("Define your dependencies.");
    prompt.blank();

    // 7/8. Dependencies. A list given on the command line is taken as already
    //      answered, exactly as Composer does.
    if (opts.require.len == 0) {
        if (prompt.confirm("Would you like to define your dependencies (require) interactively [yes]? ", true)) {
            opts.require = try askRequirements(allocator, io, env, root_dir, opts.stability, &buf);
        }
    }
    if (opts.require_dev.len == 0) {
        if (prompt.confirm("Would you like to define your dev dependencies (require-dev) interactively [yes]? ", true)) {
            opts.require_dev = try askRequirements(allocator, io, env, root_dir, opts.stability, &buf);
        }
    }

    // 9. PSR-4 mapping, defaulting to `src/` rather than to nothing.
    {
        const current = if (opts.autoload.len > 0) opts.autoload else "src/";
        const ns = try namespaceFor(allocator, opts.name);
        const q = try std.fmt.allocPrint(
            allocator,
            "Add PSR-4 autoload mapping? Maps namespace \"{s}\" to the entered relative path. [{s}, n to skip]: ",
            .{ std.mem.trimEnd(u8, ns, "\\"), current },
        );
        if (prompt.ask(q, &buf)) |answer| {
            if (eqIgnoreCase(answer, "n") or eqIgnoreCase(answer, "no")) {
                opts.autoload = "";
            } else {
                opts.autoload = try allocator.dupe(u8, answer);
            }
        } else {
            opts.autoload = current;
        }
    }

    return 0;
}

/// Composer's `Search for a package: ` loop, until a blank answer ends it.
///
/// Where Composer prints numbered search results and takes a number, this takes
/// the name: a search term without a `/` runs the search and prints what it
/// found, then asks again. The constraint question is Composer's, and a blank
/// answer resolves the newest release the same way `ppkg require` does.
fn askRequirements(
    allocator: std.mem.Allocator,
    io: Io,
    env: ?*EnvMap,
    root_dir: []const u8,
    stability: []const u8,
    buf: []u8,
) ![]const manifest.Dep {
    var deps: std.ArrayList(manifest.Dep) = .empty;
    while (prompt.ask("Search for a package: ", buf)) |typed| {
        const entry = try allocator.dupe(u8, typed);
        const spec = edit.Spec.parse(entry);
        if (std.mem.indexOfScalar(u8, spec.name, '/') == null) {
            // Not a package name: treat it as Composer treats every answer here,
            // as something to look up.
            _ = advisory.search(allocator, io, spec.name, &.{spec.name}, advisory.default_repo, .{}) catch {};
            continue;
        }
        if (spec.constraint) |c| {
            try deps.append(allocator, .{ .name = spec.name, .constraint = c });
            continue;
        }
        const answer = prompt.ask(
            "Enter the version constraint to require (or leave blank to use the latest version): ",
            buf,
        );
        if (answer) |c| {
            try deps.append(allocator, .{ .name = spec.name, .constraint = try allocator.dupe(u8, c) });
            continue;
        }
        const chosen = bestFor(allocator, io, env, root_dir, spec.name, stability) catch {
            prompt.warn(try std.fmt.allocPrint(
                allocator,
                "Could not find a matching version of package {s}. Check the package spelling, your version constraint and that the package is available in a stability which matches your minimum-stability ({s}).",
                .{ spec.name, if (stability.len > 0) stability else "stable" },
            ));
            continue;
        };
        try deps.append(allocator, .{ .name = spec.name, .constraint = chosen });
    }
    return deps.items;
}

/// The newest release of `name` as a caret constraint — `ppkg require`'s answer
/// to a bare package name, reached through the same function so the two cannot
/// disagree.
fn bestFor(
    allocator: std.mem.Allocator,
    io: Io,
    env: ?*EnvMap,
    root_dir: []const u8,
    name: []const u8,
    stability: []const u8,
) ![]const u8 {
    const e = env orelse return error.NoEnvironment;
    const cache_dir = try fetch.cacheRoot(allocator, e, root_dir);
    // A manifest that does not exist yet still has a minimum-stability, and it
    // decides whether a pre-release counts as the newest. Parsed rather than
    // constructed so the struct's own defaults apply to every other field.
    const synthetic = try std.fmt.allocPrint(
        allocator,
        "{{\"name\":\"ppkg/init\",\"minimum-stability\":\"{s}\"}}",
        .{if (stability.len > 0) stability else "stable"},
    );
    const root = try manifest.parse(allocator, synthetic);
    return edit.bestConstraint(allocator, io, cache_dir, name, root, false);
}

/// Composer's `getDefaultPackageName()` — `<vendor>/<directory>`.
///
/// The package half is the working directory's name; the vendor half is the
/// first of `COMPOSER_DEFAULT_VENDOR`, git's `github.user`, `USERNAME`, `USER`,
/// falling back to the package half so there is always something to show.
fn defaultPackageName(
    allocator: std.mem.Allocator,
    io: Io,
    env: ?*EnvMap,
    root_dir: []const u8,
) ![]const u8 {
    const base = std.fs.path.basename(util.trimSlash(root_dir));
    const name = try sanitizeNameComponent(allocator, if (base.len > 0) base else "project");

    var vendor = name;
    if (env) |e| {
        if (nonEmpty(e.get("COMPOSER_DEFAULT_VENDOR"))) |v| {
            vendor = v;
        } else if (try gitConfigValue(allocator, io, e, "github.user")) |v| {
            vendor = v;
        } else if (nonEmpty(e.get("USERNAME"))) |v| {
            vendor = v;
        } else if (nonEmpty(e.get("USER"))) |v| {
            vendor = v;
        }
    }

    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ try sanitizeNameComponent(allocator, vendor), name });
}

/// Composer's `getDefaultAuthor()` — `Name <email>`, or null unless BOTH halves
/// are known. A name with no address is not offered, which is Composer's rule.
fn defaultAuthor(allocator: std.mem.Allocator, io: Io, env: ?*EnvMap) !?[]const u8 {
    const e = env orelse return null;
    const name = nonEmpty(e.get("COMPOSER_DEFAULT_AUTHOR")) orelse
        (try gitConfigValue(allocator, io, e, "user.name")) orelse return null;
    const email = nonEmpty(e.get("COMPOSER_DEFAULT_EMAIL")) orelse
        (try gitConfigValue(allocator, io, e, "user.email")) orelse return null;
    return try std.fmt.allocPrint(allocator, "{s} <{s}>", .{ name, email });
}

/// One key out of `git config -l`, or null when git is absent, the key is unset,
/// or git failed for any other reason — none of which is an error here, because
/// every caller has a fallback.
///
/// The LAST occurrence wins, which is what git itself resolves a repeated key
/// to and what Composer's loop over the same output arrives at.
fn gitConfigValue(
    allocator: std.mem.Allocator,
    io: Io,
    env: *EnvMap,
    key: []const u8,
) !?[]const u8 {
    const out = git.run(allocator, io, env, &.{ "git", "config", "-l" }) catch return null;
    var found: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        const at = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        if (!std.mem.eql(u8, line[0..at], key)) continue;
        const value = line[at + 1 ..];
        if (value.len > 0) found = value;
    }
    return found;
}

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const v = value orelse return null;
    return if (v.len > 0) v else null;
}

/// Composer's `sanitizePackageNameComponent()`, in its order: split camelCase
/// with a `-`, lowercase, drop every character a package name may not hold and
/// any separator at either end, then collapse a run of separators to its last.
///
/// The camelCase split comes FIRST, because after lowercasing there is no
/// boundary left to find: `MyApp` is `my-app`, not `myapp`.
fn sanitizeNameComponent(allocator: std.mem.Allocator, raw: []const u8) ![]const u8 {
    var split: std.ArrayList(u8) = .empty;
    for (raw, 0..) |c, i| {
        // `([a-z])([A-Z])` → `my|App`, and `([A-Z])([A-Z][a-z])` → `HTML|Page`.
        if (i > 0 and std.ascii.isUpper(c)) {
            const prev = raw[i - 1];
            const next: ?u8 = if (i + 1 < raw.len) raw[i + 1] else null;
            const lower_then_upper = std.ascii.isLower(prev);
            const upper_run_ending = std.ascii.isUpper(prev) and next != null and std.ascii.isLower(next.?);
            if (lower_then_upper or upper_run_ending) try split.append(allocator, '-');
        }
        try split.append(allocator, std.ascii.toLower(c));
    }

    var kept: std.ArrayList(u8) = .empty;
    for (split.items) |c| {
        if ((c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '_' or c == '.' or c == '-') {
            try kept.append(allocator, c);
        }
    }

    var collapsed: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < kept.items.len) {
        if (isSeparator(kept.items[i])) {
            var j = i;
            while (j < kept.items.len and isSeparator(kept.items[j])) j += 1;
            // `$1` is the LAST capture of the repeated group, so a run becomes
            // its final character — `a-_-b` is `a-b`, not `a--b`.
            try collapsed.append(allocator, kept.items[j - 1]);
            i = j;
            continue;
        }
        try collapsed.append(allocator, kept.items[i]);
        i += 1;
    }

    const trimmed = std.mem.trim(u8, collapsed.items, "_.-");
    return allocator.dupe(u8, trimmed);
}

fn isSeparator(c: u8) bool {
    return c == '_' or c == '.' or c == '-';
}

/// Composer's name pattern:
/// `^[a-z0-9]([_.-]?[a-z0-9]++)*+/[a-z0-9](([_.]|-{1,2})?[a-z0-9]++)*+$`
///
/// Written out rather than matched, because the two halves differ in one way
/// that is easy to miss: the package half admits a DOUBLE hyphen and the vendor
/// half does not.
pub fn validPackageName(name: []const u8) bool {
    const slash = std.mem.indexOfScalar(u8, name, '/') orelse return false;
    if (std.mem.indexOfScalar(u8, name[slash + 1 ..], '/') != null) return false;
    return validNamePart(name[0..slash], false) and validNamePart(name[slash + 1 ..], true);
}

fn validNamePart(s: []const u8, double_hyphen: bool) bool {
    if (s.len == 0 or !lowerAlnum(s[0])) return false;
    var i: usize = 1;
    while (i < s.len) {
        var seps: usize = 0;
        if (s[i] == '_' or s[i] == '.') {
            seps = 1;
        } else if (s[i] == '-') {
            seps = 1;
            if (double_hyphen and i + 1 < s.len and s[i + 1] == '-') seps = 2;
        }
        i += seps;
        // A separator must be followed by at least one more character, so a
        // name cannot end in one and cannot hold two in a row.
        const start = i;
        while (i < s.len and lowerAlnum(s[i])) i += 1;
        if (i == start) return false;
    }
    return true;
}

fn lowerAlnum(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9');
}

/// `BasePackage::STABILITIES` — what the interactive question accepts.
///
/// Case matters, and the two lists DISAGREE: these are the five keys of that
/// constant, and the manifest schema's enum (see `schemaStability`) has a sixth
/// spelling, lowercase `rc`. So `-s rc` is written by a non-interactive run and
/// refused by the question. That inconsistency is Composer's, reproduced here
/// because a tool that is right where Composer is wrong is a tool that behaves
/// differently.
fn validStability(s: []const u8) bool {
    const known = [_][]const u8{ "stable", "RC", "beta", "alpha", "dev" };
    for (known) |k| {
        if (std.mem.eql(u8, s, k)) return true;
    }
    return false;
}

/// The `minimum-stability` enum as the published manifest schema spells it —
/// `BasePackage::STABILITIES` and lowercase `rc` as well.
fn schemaStability(s: []const u8) bool {
    const known = [_][]const u8{ "dev", "alpha", "beta", "rc", "RC", "stable" };
    for (known) |k| {
        if (std.mem.eql(u8, s, k)) return true;
    }
    return false;
}

fn eqIgnoreCase(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

/// `RepositoryFactory::configFromString`, for the three forms `--repository`
/// takes. The fourth — a `.json` file holding a package list, which Composer
/// turns into a `filesystem` repository carrying the decoded file — is not
/// built here; such a path is reported as invalid rather than written wrongly.
fn repositoryFromString(
    allocator: std.mem.Allocator,
    io: Io,
    env: ?*EnvMap,
    root_dir: []const u8,
    spec: []const u8,
) !std.json.Value {
    if (spec.len == 0) return error.InvalidRepository;

    if (std.ascii.startsWithIgnoreCase(spec, "http")) {
        var obj: std.json.ObjectMap = .empty;
        try obj.put(allocator, "type", .{ .string = "composer" });
        try obj.put(allocator, "url", .{ .string = spec });
        return .{ .object = obj };
    }

    if (spec[0] == '{') {
        const parsed = std.json.parseFromSlice(std.json.Value, allocator, spec, .{}) catch
            return error.InvalidRepository;
        return parsed.value;
    }

    if (std.mem.endsWith(u8, spec, ".json")) {
        const abs = if (env) |e| try util.absPath(allocator, e, spec) else try absoluteUnder(allocator, root_dir, spec);
        if (!util.fileExists(io, abs)) return error.InvalidRepository;
        var obj: std.json.ObjectMap = .empty;
        try obj.put(allocator, "type", .{ .string = "composer" });
        try obj.put(allocator, "url", .{ .string = try std.fmt.allocPrint(allocator, "file://{s}", .{abs}) });
        return .{ .object = obj };
    }

    return error.InvalidRepository;
}

/// `acme/my-app` → `Acme\MyApp\`.
///
/// Composer's `namespaceFromPackageName` replaces every NON-ALPHANUMERIC run
/// with a space, capitalises each word and removes the spaces — so the split is
/// not on a fixed list of separators.
pub fn namespaceFor(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var segments = std.mem.splitScalar(u8, name, '/');
    while (segments.next()) |segment| {
        var at_word_start = true;
        for (segment) |c| {
            if (!std.ascii.isAlphanumeric(c)) {
                at_word_start = true;
                continue;
            }
            try out.append(allocator, if (at_word_start) std.ascii.toUpper(c) else c);
            at_word_start = false;
        }
        try out.appendSlice(allocator, "\\");
    }
    return out.toOwnedSlice(allocator);
}

/// `[{name, constraint}]` → `{"name": "constraint"}`, in the order given.
fn linkObject(allocator: std.mem.Allocator, deps: []const manifest.Dep) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    for (deps) |dep| try obj.put(allocator, dep.name, .{ .string = dep.constraint });
    return .{ .object = obj };
}

const Author = struct { name: []const u8, email: []const u8 };

/// Why an author string was refused. Composer has two distinct messages for it,
/// and they tell the person who typed it two different things.
const AuthorError = error{
    /// Not `Name`, and not `Name <email>` either.
    BadShape,
    /// The shape was right; what stood between the brackets was not an address.
    BadEmail,
};

/// `Jane Doe <jane@example.com>`, or a bare `Jane Doe` — the two forms
/// Composer's `parseAuthorString` accepts, and nothing else.
///
/// Its pattern carries three rules that are easy to miss:
///
///   * the name may hold letters, digits and `- .,'"()` and the typographic
///     apostrophe — an UNDERSCORE is not a letter here, so `Jane_Doe` is
///     refused;
///   * the `<` must be preceded by WHITESPACE, so `Jane<a@b.com>` is refused
///     whole rather than read as a name of `Jane`;
///   * what is between the brackets is then checked as an address.
fn splitAuthor(raw: []const u8) AuthorError!Author {
    const trimmed = std.mem.trim(u8, raw, " \t");
    if (trimmed.len == 0) return AuthorError.BadShape;

    var name = trimmed;
    var email: []const u8 = "";

    if (bracketedEmail(trimmed)) |found| {
        const open = std.mem.lastIndexOfScalar(u8, trimmed, '<').?;
        if (open == 0 or !isSpace(trimmed[open - 1])) return AuthorError.BadShape;
        name = std.mem.trim(u8, trimmed[0..open], " \t");
        email = found;
        if (name.len == 0 or email.len == 0) return AuthorError.BadShape;
    }

    if (!validAuthorName(name)) return AuthorError.BadShape;
    if (email.len > 0 and !validEmail(email)) return AuthorError.BadEmail;
    return .{ .name = name, .email = email };
}

/// The text between the last `<` and a closing `>` at the very end, or null
/// when the string does not end in a bracketed address at all.
fn bracketedEmail(trimmed: []const u8) ?[]const u8 {
    if (!std.mem.endsWith(u8, trimmed, ">")) return null;
    const open = std.mem.lastIndexOfScalar(u8, trimmed, '<') orelse return null;
    if (open + 1 > trimmed.len - 1) return null;
    return trimmed[open + 1 .. trimmed.len - 1];
}

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

/// The character class Composer's author pattern allows.
///
/// Any byte with its high bit set is taken as part of a multi-byte letter: this
/// does not decode UTF-8 and ask the Unicode tables which category it is in, so
/// a non-letter outside ASCII — an emoji, say — is accepted here and refused by
/// Composer. Stated rather than hidden, because it IS a difference.
fn validAuthorName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        if (c >= 0x80) continue;
        if (std.ascii.isAlphanumeric(c)) continue;
        if (std.mem.indexOfScalar(u8, "- .,'\"()", c) != null) continue;
        return false;
    }
    return true;
}

/// An approximation of PHP's `filter_var($v, FILTER_VALIDATE_EMAIL)`, which is
/// what Composer checks an address with.
///
/// Calibrated against that function rather than against the RFC, because it is
/// what decides whether `composer init` accepts the string. Measured with PHP
/// 8.6: `a@b` is refused (a domain needs a dot), `a@b_c.com` is refused (no
/// underscore in a domain), `a..b@c.com` is refused, `a b@c.com` is refused,
/// and a non-ASCII address is refused. It is an APPROXIMATION, and is not
/// claimed to agree with filter_var on every possible input.
fn validEmail(value: []const u8) bool {
    const at = std.mem.lastIndexOfScalar(u8, value, '@') orelse return false;
    const local = value[0..at];
    const domain = value[at + 1 ..];
    if (local.len == 0 or domain.len == 0) return false;

    // Printable ASCII only, and no spaces — both ends of that range matter.
    for (value) |c| {
        if (c < 0x21 or c > 0x7e) return false;
    }
    if (local[0] == '.' or local[local.len - 1] == '.') return false;
    if (std.mem.indexOf(u8, local, "..") != null) return false;

    if (std.mem.indexOfScalar(u8, domain, '.') == null) return false;
    var labels = std.mem.splitScalar(u8, domain, '.');
    while (labels.next()) |label| {
        if (label.len == 0) return false;
        if (label[0] == '-' or label[label.len - 1] == '-') return false;
        for (label) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '-') return false;
        }
    }
    return true;
}

// ── shared ────────────────────────────────────────────────────────────────────

/// Where a `config` run reads and writes: the root project's manifest, or the
/// machine's `config.json` under `-g`.
pub fn targetFor(
    allocator: std.mem.Allocator,
    env: ?*EnvMap,
    root_dir: []const u8,
    global: bool,
    /// `--file`: a composer.json or config.json somewhere else. Relative to the
    /// WORKING DIRECTORY, as Composer resolves it (`Factory::getComposerFile`
    /// is only the fallback; the option is used verbatim).
    file: ?[]const u8,
) !?Target {
    // `BaseConfigCommand::initialize` refuses the pair before it reads
    // anything, with this sentence, and Symfony turns the RuntimeException into
    // exit 1. MEASURED on 2.11.4.
    if (global and file != null) {
        prompt.err("--file and --global can not be combined");
        return null;
    }
    if (file) |f| {
        const path = if (env) |e| try util.absPath(allocator, e, f) else f;
        return .{
            .path = path,
            // Composer names the file as it was GIVEN, not as it resolved —
            // the error sentence quotes the argument.
            .name = f,
            .base = std.fs.path.dirname(path) orelse root_dir,
        };
    }
    if (!global) return .{
        .path = try path_of(allocator, env, root_dir),
        .name = rootfile.manifestName(env),
        .base = root_dir,
    };
    const home = auth.composerHome(allocator, env) orelse {
        prompt.err("$COMPOSER_HOME could not be determined — set COMPOSER_HOME or HOME.");
        return null;
    };
    const path = try std.fs.path.join(allocator, &.{ home, "config.json" });
    return .{ .path = path, .name = path, .global = true, .base = home };
}

/// Create `$COMPOSER_HOME/config.json` — and, for the `config` command only,
/// `auth.json` — when `--global` names a file that is not there yet.
///
/// `BaseConfigCommand::initialize` touches config.json, writes
/// `{"config":{}}` and chmods it 0600; `ConfigCommand::initialize` does the
/// same for auth.json with the seven empty auth blocks. MEASURED byte for byte
/// against a fresh COMPOSER_HOME, including the 0600 mode. `repository`
/// extends only the BASE class, so it seeds config.json and not auth.json.
pub fn ensureGlobal(allocator: std.mem.Allocator, io: Io, env: ?*EnvMap, with_auth: bool) !void {
    const home = auth.composerHome(allocator, env) orelse return;
    Dir.cwd().createDirPath(io, home) catch {};

    const config_body =
        \\{
        \\    "config": {}
        \\}
        \\
    ;
    const auth_body =
        \\{
        \\    "bitbucket-oauth": {},
        \\    "github-oauth": {},
        \\    "gitlab-oauth": {},
        \\    "gitlab-token": {},
        \\    "http-basic": {},
        \\    "bearer": {},
        \\    "forgejo-token": {}
        \\}
        \\
    ;
    try seed(io, try std.fs.path.join(allocator, &.{ home, "config.json" }), config_body);
    if (!with_auth) return;
    try seed(io, try std.fs.path.join(allocator, &.{ home, "auth.json" }), auth_body);
}

/// Write `body` to `path` at mode 0600, unless the file is already there.
/// Failure is silent: Composer's own `touch`/`chmod` are wrapped in `Silencer`,
/// and a home directory that cannot be written is reported by the read that
/// follows, with the path in it.
fn seed(io: Io, path: []const u8, body: []const u8) !void {
    if (util.fileExists(io, path)) return;
    var f = Dir.cwd().createFile(io, path, .{}) catch return;
    defer f.close(io);
    var buf: [256]u8 = undefined;
    var w = f.writer(io, &buf);
    w.interface.writeAll(body) catch return;
    w.interface.flush() catch return;
    // Composer's `Silencer::call('chmod', ..., 0600)`: these hold tokens.
    if (@import("builtin").os.tag != .windows) {
        f.setPermissions(io, @fromBackingInt(@intCast(@as(std.posix.mode_t, 0o600)))) catch {};
    }
}

/// The auth file that goes with a target: `$COMPOSER_HOME/auth.json` under
/// `--global`, and `auth.json` BESIDE the config file otherwise
/// (`BaseConfigCommand::getAuthConfigFile`).
pub fn authFileFor(allocator: std.mem.Allocator, env: ?*EnvMap, t: Target) ![]const u8 {
    if (t.global) {
        const home = auth.composerHome(allocator, env) orelse return error.NoComposerHome;
        return std.fs.path.join(allocator, &.{ home, "auth.json" });
    }
    const dir = std.fs.path.dirname(t.path) orelse ".";
    return std.fs.path.join(allocator, &.{ dir, "auth.json" });
}

/// `/^repos?(?:itories)?\.(.+)/` — the repository NAME a `config` key names,
/// or null when the key is not a repositories key.
///
/// Split on the FIRST dot only, because a repository name contains dots:
/// `config repo.packagist.org false` names `packagist.org`, which the generic
/// dotted-path splitter would read as three segments.
pub fn repositoryName(key: []const u8) ?[]const u8 {
    const dot = std.mem.indexOfScalar(u8, key, '.') orelse return null;
    const head = key[0..dot];
    const rest = key[dot + 1 ..];
    if (rest.len == 0) return null;
    if (std.mem.eql(u8, head, "repo") or
        std.mem.eql(u8, head, "repos") or
        std.mem.eql(u8, head, "repositories")) return rest;
    return null;
}

test "repositoryName accepts Composer's three spellings and keeps dotted names whole" {
    try std.testing.expectEqualStrings("foo", repositoryName("repositories.foo").?);
    try std.testing.expectEqualStrings("foo", repositoryName("repos.foo").?);
    try std.testing.expectEqualStrings("packagist.org", repositoryName("repo.packagist.org").?);
    try std.testing.expect(repositoryName("repositories") == null);
    try std.testing.expect(repositoryName("repository.foo") == null);
    try std.testing.expect(repositoryName("vendor-dir") == null);
}

/// The ROOT manifest's path — `$COMPOSER` names it. Every function in this
/// file reads and writes the root project's own manifest and no other.
fn path_of(allocator: std.mem.Allocator, env: ?*EnvMap, root_dir: []const u8) ![]const u8 {
    return rootfile.manifestPath(allocator, env, root_dir);
}

fn read(allocator: std.mem.Allocator, io: Io, t: Target) !?[]const u8 {
    return Dir.cwd().readFileAlloc(io, t.path, allocator, .limited(8 * 1024 * 1024)) catch {
        // A machine with no config.json yet has no settings, which is not an error.
        if (t.global) return try allocator.dupe(u8, "{}");
        prompt.err(try std.fmt.allocPrint(allocator, "No {s} here.", .{t.name}));
        return null;
    };
}

/// `true` / `42` / `["a","b"]` are read as JSON; anything else is a string.
fn parseValue(allocator: std.mem.Allocator, raw: []const u8) std.json.Value {
    const trimmed = std.mem.trim(u8, raw, " \t");
    if (trimmed.len == 0) return .{ .string = raw };

    const looks_structured = trimmed[0] == '{' or trimmed[0] == '[' or
        std.mem.eql(u8, trimmed, "true") or std.mem.eql(u8, trimmed, "false") or
        std.mem.eql(u8, trimmed, "null") or
        (std.ascii.isDigit(trimmed[0]) or trimmed[0] == '-');
    if (!looks_structured) return .{ .string = raw };

    return std.json.parseFromSliceLeaky(std.json.Value, allocator, trimmed, .{}) catch
        .{ .string = raw };
}

fn render(allocator: std.mem.Allocator, v: std.json.Value) ![]const u8 {
    if (v == .string) return v.string;
    var out: std.ArrayList(u8) = .empty;
    try phpjson.encode(allocator, &out, v, .{ .escape_slashes = false, .escape_unicode = false });
    return out.toOwnedSlice(allocator);
}

/// An object with no object or array values in it — safe to print as `a.b`.
fn isFlat(o: std.json.ObjectMap) bool {
    var it = o.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.* == .object or e.value_ptr.* == .array) return false;
    }
    return true;
}

// ── tests ─────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "a bare key means config.<key>, a known root key means itself" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const vendor = try pathOf(a, "vendor-dir");
    try testing.expectEqual(@as(usize, 2), vendor.len);
    try testing.expectEqualStrings("config", vendor[0]);
    try testing.expectEqualStrings("vendor-dir", vendor[1]);

    const name = try pathOf(a, "name");
    try testing.expectEqual(@as(usize, 1), name.len);
    try testing.expectEqualStrings("name", name[0]);

    // Already spelled out, and a nested non-config section.
    const explicit = try pathOf(a, "config.sort-packages");
    try testing.expectEqualStrings("config", explicit[0]);
    try testing.expectEqualStrings("sort-packages", explicit[1]);

    const extra = try pathOf(a, "extra.branch-alias");
    try testing.expectEqualStrings("extra", extra[0]);
    try testing.expectEqualStrings("branch-alias", extra[1]);
}

test "a value is JSON when it parses as JSON, and a string otherwise" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expect(parseValue(a, "true").bool);
    try testing.expectEqual(@as(i64, 42), parseValue(a, "42").integer);
    try testing.expectEqual(@as(usize, 2), parseValue(a, "[\"a\",\"b\"]").array.items.len);

    // The cases that must NOT be read as JSON: a path, a version, a word.
    try testing.expectEqualStrings("lib/vendor", parseValue(a, "lib/vendor").string);
    try testing.expectEqualStrings("php-only", parseValue(a, "php-only").string);
    // A bare version looks numeric and is not valid JSON; it stays a string.
    try testing.expectEqualStrings("8.4.1", parseValue(a, "8.4.1").string);
}

test "a namespace is derived from the package name the way init offers it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqualStrings("Acme\\MyApp\\", try namespaceFor(a, "acme/my-app"));
    try testing.expectEqualStrings("AlfacodeTeam\\Http\\", try namespaceFor(a, "alfacode-team/http"));
    try testing.expectEqualStrings("Psr\\Log\\", try namespaceFor(a, "psr/log"));
}

test "an author splits into name and email" {
    const full = try splitAuthor("Jane Doe <jane@example.com>");
    try testing.expectEqualStrings("Jane Doe", full.name);
    try testing.expectEqualStrings("jane@example.com", full.email);

    const bare = try splitAuthor("Jane Doe");
    try testing.expectEqualStrings("Jane Doe", bare.name);
    try testing.expectEqualStrings("", bare.email);

    // The punctuation Composer's name class allows.
    const punct = try splitAuthor("O'Brien, Jane (Dev) <j@e.com>");
    try testing.expectEqualStrings("O'Brien, Jane (Dev)", punct.name);

    // A multi-byte name is accepted; the bytes pass through untouched.
    const wide = try splitAuthor("日本語 <a@b.com>");
    try testing.expectEqualStrings("日本語", wide.name);

    // The two refusals, told apart — Composer prints a different message for
    // each, and both were measured against `composer init -n --author …`.
    try testing.expectError(AuthorError.BadShape, splitAuthor(""));
    // No space before the bracket: refused WHOLE, not read as a name of "Jane".
    try testing.expectError(AuthorError.BadShape, splitAuthor("Jane<a@b.com>"));
    // An underscore is not in the name class.
    try testing.expectError(AuthorError.BadShape, splitAuthor("Jane_Doe"));
    // Right shape, wrong address.
    try testing.expectError(AuthorError.BadEmail, splitAuthor("Jane <not-an-email>"));
    try testing.expectError(AuthorError.BadEmail, splitAuthor("Jane <a@b>"));
}

test "an email is judged the way filter_var judges it" {
    // Accepted — measured against PHP 8.6's FILTER_VALIDATE_EMAIL.
    for ([_][]const u8{ "a@b.c", "jane@example.com", "a@b.c.d", "a.b@c.com", "a+b@c.com" }) |ok| {
        try testing.expect(validEmail(ok));
    }
    // Refused, each for its own reason: no dot in the domain, a space, an
    // underscore in the domain, doubled dots, a hyphen at a label edge, and
    // bytes outside ASCII.
    for ([_][]const u8{
        "a@b",
        "not-an-email",
        "a b@c.com",
        "a@b_c.com",
        "a..b@c.com",
        "a@-b.com",
        "ünïcode@exämple.com",
        "@b.com",
        "a@",
    }) |bad| {
        try testing.expect(!validEmail(bad));
    }
}

test "a package name is judged the way composer's pattern judges it" {
    for ([_][]const u8{
        "acme/x",
        "acme/my-app",
        "acme/my--app", // a DOUBLE hyphen is legal in the package half
        "acme.co/my_app",
        "a1/b2",
        "psr/log",
    }) |ok| {
        try testing.expect(validPackageName(ok));
    }
    for ([_][]const u8{
        "Acme/X", // uppercase
        "acme", // no slash
        "ac--me/x", // double hyphen is NOT legal in the vendor half
        "acme-/x", // trailing separator
        "acme /x", // a space
        "/x",
        "acme/",
        "a/b/c", // two slashes
        "",
    }) |bad| {
        try testing.expect(!validPackageName(bad));
    }
}

test "a directory name is sanitised into a package name component" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // camelCase splits BEFORE lowercasing, or there is no boundary left.
    try testing.expectEqualStrings("my-cool-app", try sanitizeNameComponent(a, "MyCoolApp"));
    try testing.expectEqualStrings("html-parser", try sanitizeNameComponent(a, "HTMLParser"));
    try testing.expectEqualStrings("upper", try sanitizeNameComponent(a, "UPPER"));
    // A space is not in the allowed set, so it is dropped, not replaced.
    try testing.expectEqualStrings("myapp", try sanitizeNameComponent(a, "my app"));
    // Separators at the ends go; a run collapses to its LAST character.
    try testing.expectEqualStrings("weird", try sanitizeNameComponent(a, "--weird--"));
    try testing.expectEqualStrings("a.b", try sanitizeNameComponent(a, "a..b"));
    try testing.expectEqualStrings("a-b", try sanitizeNameComponent(a, "a-_-b"));
    try testing.expectEqualStrings("app2", try sanitizeNameComponent(a, "app2"));
}

test "the two stability lists disagree, as composer's do" {
    // `rc` lowercase is in the schema enum and NOT in BasePackage::STABILITIES,
    // so a non-interactive run writes it and the question refuses it.
    try testing.expect(schemaStability("rc"));
    try testing.expect(!validStability("rc"));
    // `RC` is in both.
    try testing.expect(schemaStability("RC"));
    try testing.expect(validStability("RC"));
    for ([_][]const u8{ "stable", "beta", "alpha", "dev" }) |both| {
        try testing.expect(schemaStability(both));
        try testing.expect(validStability(both));
    }
    try testing.expect(!schemaStability("nonsense"));
    try testing.expect(!validStability("nonsense"));
}

test "the gitignore and gitattributes lines are recognised before being added" {
    // Composer's `{^/?vendor(/\*?)?$}`.
    for ([_][]const u8{ "vendor", "/vendor", "vendor/", "/vendor/", "vendor/*", "/vendor/*" }) |hit| {
        try testing.expect(isVendorIgnoreLine(hit));
    }
    for ([_][]const u8{ "vendors", "vendor/foo", "# vendor", "", "node_modules" }) |miss| {
        try testing.expect(!isVendorIgnoreLine(miss));
    }

    // `export-ignore` must be a whole word after whitespace.
    try testing.expect(isLockExportIgnoreLine("composer.lock export-ignore"));
    try testing.expect(isLockExportIgnoreLine("/composer.lock\texport-ignore"));
    try testing.expect(isLockExportIgnoreLine("composer.lock -diff export-ignore"));
    try testing.expect(!isLockExportIgnoreLine("composer.lock"));
    try testing.expect(!isLockExportIgnoreLine("composer.lock export-ignored"));
    try testing.expect(!isLockExportIgnoreLine("composer.json export-ignore"));
}
