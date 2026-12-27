//! Zig projects: reading and editing `build.zig.zon` the way `zig` does.
//!
//! The Composer half of this tool manages PHP. This half manages the project
//! the tool is itself written in, because Zig's package manager stops one step
//! short of where Composer and npm stop:
//!
//!   * **there is no name-based install.** `zig fetch --save` takes a URL, so
//!     adding a dependency means finding its repository, picking a tag by hand
//!     and pasting a URL. `composer require vendor/pkg` takes a NAME.
//!   * **there is no constraint.** The manifest records a url and a hash, both
//!     exact. Nothing in the file says which versions the project would accept,
//!     so nothing can work out that a newer one exists.
//!   * **there is no `update`.** MEASURED 2026-12-26 against Zig 0.17.1: `zig
//!     fetch --save` re-pins whatever ref it is given, and no subcommand
//!     re-resolves a direct dependency to a newer tag.
//!   * **the dependency is not wired.** After a successful fetch the build
//!     still fails until `build.zig` names the module by hand. npm and Composer
//!     ask for no build-file edit at all.
//!
//! ## `build.zig.zon` is GENERATED
//!
//! The manifest a person edits is `ppkg.json`, and the exact versions live in
//! `ppkg.lock` — Composer's two files, npm's two files. `build.zig.zon` is the
//! third: an OUTPUT, regenerated from the lock, the way `vendor/` is
//! regenerated from `composer.lock`. Zig still reads it, because Zig has to;
//! nobody edits it by hand.
//!
//! That is only honest while ppkg owns a BOUNDED part of the file. So it owns
//! exactly one field:
//!
//!   * `.dependencies` is replaced wholesale on every write.
//!   * `.name`, `.version`, `.fingerprint`, `.minimum_zig_version`, `.paths`,
//!     and every comment, are left byte-for-byte alone.
//!
//! `.fingerprint` is the reason that distinction is not a nicety. Zig's own
//! manifest calls it "globally unique" and warns that regenerating it on a fork
//! is hostile — "attempting to take control over the original project's
//! identity". A generator that rewrote the whole file would have to reproduce
//! that value, and a generator that got it wrong would silently change what the
//! package IS. Not touching it cannot get it wrong.
//!
//! This module PRINTS NOTHING and runs no subprocess. Resolving a tag, calling
//! `zig fetch` and reporting all belong to the command layer.

const std = @import("std");
const Ast = std.zig.Ast;

pub const Error = error{
    /// No `build.zig.zon` where one was expected.
    NoManifest,
    /// The manifest does not parse as Zig source at all.
    NotZon,
    /// It parses, but the top level is not a struct — so it is not a manifest.
    NotAStruct,
    /// `.dependencies` is present but is not a struct.
    BadDependencies,
    /// The named dependency is not in the manifest.
    NoSuchDependency,
};

/// The file name, as Zig spells it. Not configurable — the toolchain hard-codes
/// it (`Package.Manifest.basename`), so a project that renamed it would not
/// build.
pub const basename = "build.zig.zon";

/// Zig's own ceiling on the manifest, from `Package.Manifest.max_bytes`.
pub const max_bytes = 10 * 1024 * 1024;

/// One entry of `.dependencies`.
pub const Dep = struct {
    /// The key, which is also the name `b.dependency()` is called with.
    key: []const u8,
    /// Mutually exclusive, as Zig requires: a package comes from a url or sits
    /// at a path.
    url: ?[]const u8 = null,
    path: ?[]const u8 = null,
    hash: ?[]const u8 = null,
    lazy: bool = false,

    /// The entry's own struct-init node, kept so a reader can report where in
    /// the file a dependency came from.
    node: Ast.Node.Index,
    /// The `.hash` field's value node. New `.ppkg` text is appended after this
    /// when present, which is where `zig fetch --save` leaves the cursor and
    /// therefore where a reader expects to find it.
    hash_node: ?Ast.Node.Index = null,
    /// `.url` or `.path`, whichever the entry carries. The fallback anchor: a
    /// path dependency has no hash, and one whose url was saved without a hash
    /// is a known Zig bug (ziglang/zig#21690), so neither can be assumed.
    location_node: ?Ast.Node.Index = null,
};

/// A parsed `build.zig.zon`, with the node indices an edit needs.
///
/// Holds its own source and AST: every string in `deps` points into one or the
/// other, so the whole thing is freed together by `deinit`.
pub const Project = struct {
    gpa: std.mem.Allocator,
    /// The file's bytes, as read.
    source: [:0]const u8,
    ast: Ast,
    arena: std.heap.ArenaAllocator,

    /// `.name`, as written — an enum literal since Zig 0.14, so `.hkm_string`
    /// reads as `hkm_string`.
    name: []const u8 = "",
    version: ?[]const u8 = null,
    /// `.minimum_zig_version`, when the manifest states one. Read for ADOPTION
    /// only: `ppkg zig init` copies it into `ppkg.json`'s `zig` requirement, so
    /// a project that already declared a floor keeps it. ppkg never writes this
    /// field — the manifest's own, like `.fingerprint`.
    minimum_zig_version: ?[]const u8 = null,
    deps: []const Dep = &.{},

    /// `.dependencies`'s value node, absent when the manifest has no such
    /// field. An add has three shapes depending on which of these is null,
    /// exactly as `zig fetch --save` does.
    dependencies_node: ?Ast.Node.Index = null,
    /// `.version`'s value node — where a whole `.dependencies = .{…}` field is
    /// appended when the manifest has none, because that is where Zig puts it.
    version_node: ?Ast.Node.Index = null,

    pub fn deinit(self: *Project) void {
        self.ast.deinit(self.gpa);
        self.gpa.free(self.source);
        self.arena.deinit();
    }

    /// The dependency under `key`, or null. Linear — a manifest with more than
    /// a handful of direct dependencies is rare, and a map would have to be
    /// kept in step with the slice the editors walk.
    pub fn find(self: Project, key: []const u8) ?Dep {
        for (self.deps) |d| if (std.mem.eql(u8, d.key, key)) return d;
        return null;
    }
};

/// Read and parse the manifest in `dir`.
///
/// `dir` is the BUILD ROOT — the directory holding `build.zig.zon` — and is
/// never searched upwards from. Composer walks up to find `composer.json`;
/// `zig build` does not, and a tool that disagreed with the toolchain about
/// which project it was in would be worse than one that simply says it cannot
/// find the file.
pub fn read(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) !Project {
    const bytes = dir.readFileAllocOptions(
        io,
        basename,
        gpa,
        .limited(max_bytes),
        .of(u8),
        // Sentinel-terminated: `Ast.parse` takes `[:0]const u8`, and a copy
        // made only to add the sentinel would double the manifest in memory
        // for no reason.
        0,
    ) catch |err| switch (err) {
        error.FileNotFound => return Error.NoManifest,
        else => return err,
    };
    errdefer gpa.free(bytes);
    return parse(gpa, bytes);
}

/// Parse manifest bytes that are already in memory.
///
/// Takes ownership of `source`: it is freed by `Project.deinit`. Separate from
/// `read` so the tests can parse a literal without touching a filesystem.
pub fn parse(gpa: std.mem.Allocator, source: [:0]const u8) !Project {
    var ast = try Ast.parse(gpa, source, .{ .mode = .zon });
    errdefer ast.deinit(gpa);
    if (ast.errors.len > 0) return Error.NotZon;

    var p: Project = .{
        .gpa = gpa,
        .source = source,
        .ast = ast,
        .arena = .init(gpa),
    };
    errdefer p.arena.deinit();
    const arena = p.arena.allocator();

    const root = ast.nodeData(.root).node;
    var buf: [2]Ast.Node.Index = undefined;
    const top = ast.fullStructInit(&buf, root) orelse return Error.NotAStruct;

    var deps: std.ArrayList(Dep) = .empty;

    for (top.ast.fields) |field| {
        const field_name = fieldName(ast, field);
        if (std.mem.eql(u8, field_name, "name")) {
            // An enum literal (`.hkm_string`) since Zig 0.14; a string in
            // manifests written before that. Both spellings are read, because
            // this tool is pointed at other people's projects.
            p.name = try identOrString(arena, ast, field) orelse "";
        } else if (std.mem.eql(u8, field_name, "version")) {
            p.version = try stringValue(arena, ast, field);
            p.version_node = field;
        } else if (std.mem.eql(u8, field_name, "minimum_zig_version")) {
            p.minimum_zig_version = try stringValue(arena, ast, field);
        } else if (std.mem.eql(u8, field_name, "dependencies")) {
            p.dependencies_node = field;
            var dbuf: [2]Ast.Node.Index = undefined;
            const list = ast.fullStructInit(&dbuf, field) orelse return Error.BadDependencies;
            for (list.ast.fields) |entry| {
                try deps.append(arena, try parseDep(arena, ast, entry));
            }
        }
    }

    p.deps = try deps.toOwnedSlice(arena);
    return p;
}

fn parseDep(arena: std.mem.Allocator, ast: Ast, node: Ast.Node.Index) !Dep {
    var dep: Dep = .{ .key = fieldName(ast, node), .node = node };

    var buf: [2]Ast.Node.Index = undefined;
    // A dependency that is not a struct is left with its key and nothing else
    // rather than failing the whole read: the manifest is Zig's to validate,
    // and `zig build` will say so in its own words.
    const entry = ast.fullStructInit(&buf, node) orelse return dep;

    for (entry.ast.fields) |field| {
        const name = fieldName(ast, field);
        if (std.mem.eql(u8, name, "url")) {
            dep.url = try stringValue(arena, ast, field);
            dep.location_node = field;
        } else if (std.mem.eql(u8, name, "path")) {
            dep.path = try stringValue(arena, ast, field);
            dep.location_node = field;
        } else if (std.mem.eql(u8, name, "hash")) {
            dep.hash = try stringValue(arena, ast, field);
            dep.hash_node = field;
        } else if (std.mem.eql(u8, name, "lazy")) {
            dep.lazy = boolValue(ast, field) orelse false;
        }
    }
    return dep;
}

/// The field name a value node belongs to.
///
/// `.foo = value` is three tokens before the value: the identifier, `=`, then
/// the value's first token. This is how Zig's own manifest parser finds it
/// (`ast.firstToken(field_init) - 2`), and it is why every walker here takes
/// the VALUE node and reads its name backwards rather than being handed both.
fn fieldName(ast: Ast, value_node: Ast.Node.Index) []const u8 {
    const first = ast.firstToken(value_node);
    if (first < 2) return "";
    const name_token = first - 2;
    if (ast.tokenTag(name_token) != .identifier) return "";
    return std.mem.trim(u8, ast.tokenSlice(name_token), "@\"");
}

fn stringValue(arena: std.mem.Allocator, ast: Ast, node: Ast.Node.Index) !?[]const u8 {
    if (ast.nodeTag(node) != .string_literal) return null;
    const token = ast.nodeMainToken(node);
    return std.zig.string_literal.parseAlloc(arena, ast.tokenSlice(token)) catch null;
}

/// `.name` is an enum literal in a current manifest and a string in an old one.
fn identOrString(arena: std.mem.Allocator, ast: Ast, node: Ast.Node.Index) !?[]const u8 {
    if (ast.nodeTag(node) == .enum_literal) {
        return std.mem.trim(u8, ast.tokenSlice(ast.nodeMainToken(node)), "@\"");
    }
    return stringValue(arena, ast, node);
}

fn boolValue(ast: Ast, node: Ast.Node.Index) ?bool {
    if (ast.nodeTag(node) != .identifier) return null;
    const text = ast.tokenSlice(ast.nodeMainToken(node));
    if (std.mem.eql(u8, text, "true")) return true;
    if (std.mem.eql(u8, text, "false")) return false;
    return null;
}

// ---------------------------------------------------------------------------
// Editing
//
// Every editor returns the WHOLE new file and writes nothing. The caller holds
// the decision to write, which is what lets `--dry-run` be the same code path
// as a real run rather than a second one that can disagree with it.
// ---------------------------------------------------------------------------

/// Record `.ppkg = .{ .source = …, .require = … }` on an existing dependency.
///
/// Replaces the field when it is already there, appends after `.hash` when it
/// is not. Appending after the hash rather than at the end of the entry puts it
/// where `zig fetch --save` leaves off, so a manifest ppkg has touched and one
/// it has not differ by an addition and never by a reordering.
/// One dependency as it will be WRITTEN — the lock's view, not the file's.
pub const Entry = struct {
    /// The `.dependencies` key, which is the name `b.dependency()` is called
    /// with. A Zig identifier: `hkm_string`, never `hkm-string`.
    key: []const u8,
    url: []const u8,
    hash: []const u8,
    /// `zig build --fetch` skips a lazy dependency until something asks for it.
    lazy: bool = false,
};

/// Replace `.dependencies` with exactly `entries`, and change nothing else.
///
/// Adding, removing and re-pinning are all this one operation, because the lock
/// is the source: there is no diff to apply, only a state to assert. A manifest
/// with no `.dependencies` field gains one after `.version`, which is where
/// `zig fetch --save` puts it.
pub fn setDependencies(
    gpa: std.mem.Allocator,
    project: Project,
    entries: []const Entry,
) ![]u8 {
    // The indent of whichever field is being replaced or followed, so the
    // generated block lines up with the file it is going into rather than at a
    // depth this function picked.
    const anchor = project.dependencies_node orelse
        project.version_node orelse
        return Error.NotAStruct;
    const indent = indentOf(project, anchor);

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);

    if (entries.len == 0) {
        // `.{}` and not `.{\n}`: an empty struct on one line is what `zig fmt`
        // produces, so a project with no dependencies renders the same whether
        // ppkg wrote the field or a person did.
        try body.appendSlice(gpa, ".{}");
    } else {
        try body.appendSlice(gpa, ".{\n");
        for (entries) |e| {
            const text = try std.fmt.allocPrint(gpa,
                \\{s}    .{f} = .{{
                \\{s}        .url = "{f}",
                \\{s}        .hash = "{f}",
                \\
            , .{
                indent, std.zig.fmtId(e.key),
                indent, std.zig.fmtString(e.url),
                indent, std.zig.fmtString(e.hash),
            });
            defer gpa.free(text);
            try body.appendSlice(gpa, text);
            if (e.lazy) {
                const lazy = try std.fmt.allocPrint(gpa, "{s}        .lazy = true,\n", .{indent});
                defer gpa.free(lazy);
                try body.appendSlice(gpa, lazy);
            }
            const close = try std.fmt.allocPrint(gpa, "{s}    }},\n", .{indent});
            defer gpa.free(close);
            try body.appendSlice(gpa, close);
        }
        try body.appendSlice(gpa, indent);
        try body.appendSlice(gpa, "}");
    }

    var fixups: Ast.Render.Fixups = .{};
    defer fixups.deinit(gpa);

    if (project.dependencies_node) |node| {
        try fixups.replace_nodes_with_string.put(gpa, node, body.items);
        return try render(gpa, project.ast, fixups);
    }

    // No `.dependencies` at all. MEASURED: the insertion lands after the
    // anchor AND after its trailing comma, with the renderer supplying the
    // newline and indent in front of it — so the text carries no leading comma
    // and no leading newline (either renders a stray `,` on its own line) and
    // does carry a trailing one.
    const text = try std.fmt.allocPrint(gpa, ".dependencies = {s},\n", .{body.items});
    defer gpa.free(text);
    try fixups.append_string_after_node.put(gpa, anchor, text);
    return try render(gpa, project.ast, fixups);
}

/// Delete a dependency entry outright.
///
/// A SPLICE, not a render — `jsonedit.zig`'s mechanism rather than this file's
/// other one, and for a measured reason: `Fixups.omit_nodes` says "these global
/// declarations will be omitted", and a field of a struct initialiser is not a
/// global declaration. Rendering with the entry in `omit_nodes` returns the
/// manifest UNCHANGED — no error, nothing missing, the dependency still there.
/// That is the one outcome this project treats as unacceptable, so removal cuts
/// bytes between two offsets instead, and nothing outside them can move.
///
/// The cut runs from the start of the line the key sits on to just past the
/// newline after its closing comma. A comment on that last line goes with it; a
/// comment on its own line ABOVE the entry stays, because it may as easily
/// belong to what follows.
pub fn removeDep(gpa: std.mem.Allocator, project: Project, key: []const u8) ![]u8 {
    const dep = project.find(key) orelse return Error.NoSuchDependency;
    const src = project.source;
    const ast = &project.ast;

    const first = ast.firstToken(dep.node);
    if (first < 2) return Error.NoSuchDependency;
    var from = ast.tokenStart(first - 2);
    if (std.mem.lastIndexOfScalar(u8, src[0..from], '\n')) |nl| from = @intCast(nl + 1);

    const last = ast.lastToken(dep.node);
    var to = ast.tokenStart(last) + @as(u32, @intCast(ast.tokenSlice(last).len));
    to = eat(src, to, " \t");
    if (to < src.len and src[to] == ',') to += 1;
    to = eat(src, to, " \t\r");
    if (to < src.len and src[to] == '\n') to += 1;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, src[0..from]);
    try out.appendSlice(gpa, src[to..]);
    return try out.toOwnedSlice(gpa);
}

/// Advance past any of `set`, staying inside `src`.
fn eat(src: []const u8, at: u32, comptime set: []const u8) u32 {
    var i = at;
    while (i < src.len and std.mem.indexOfScalar(u8, set, src[i]) != null) i += 1;
    return i;
}

fn render(gpa: std.mem.Allocator, ast: Ast, fixups: Ast.Render.Fixups) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try ast.render(gpa, &aw.writer, fixups);
    return try aw.toOwnedSlice();
}

/// The whitespace at the start of the line a node sits on.
fn indentOf(project: Project, node: Ast.Node.Index) []const u8 {
    const token = project.ast.firstToken(node);
    const start = project.ast.tokenStart(token);
    const line_start = if (std.mem.lastIndexOfScalar(u8, project.source[0..start], '\n')) |at|
        at + 1
    else
        0;
    const line = project.source[line_start..start];
    const end = for (line, 0..) |c, i| {
        if (c != ' ' and c != '\t') break i;
    } else line.len;
    return line[0..end];
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

/// The manifest `zig init` writes, cut down but keeping a comment, the
/// fingerprint and the commented-out example entry. Those three are what a
/// whole-file re-render destroys, and not destroying them is this module's
/// entire reason to exist.
const init_manifest =
    \\.{
    \\    .name = .app,
    \\    // This is a [Semantic Version](https://semver.org/).
    \\    .version = "0.0.0",
    \\    .fingerprint = 0xc96e70cf945a19a2, // Changing this has security and trust implications.
    \\    .minimum_zig_version = "0.17.1",
    \\    .dependencies = .{
    \\        // See `zig fetch --save <url>` for a command-line interface.
    \\        .hkm_string = .{
    \\            .url = "git+https://github.com/AlfaCode-Team/hkm-string#v0.1.0",
    \\            .hash = "hkm_string-0.1.0-P2P7bzNBCQAGAWLUb6WeEmAxj-J2ljbH5yKkaQkKOISL",
    \\        },
    \\    },
    \\    .paths = .{
    \\        "build.zig",
    \\        "src",
    \\    },
    \\}
    \\
;

fn parseOwned(text: []const u8) !Project {
    const src = try testing.allocator.dupeSentinel(u8, text, 0);
    errdefer testing.allocator.free(src);
    return try parse(testing.allocator, src);
}

test "a manifest reads back as its name, version and dependencies" {
    var p = try parseOwned(init_manifest);
    defer p.deinit();

    try testing.expectEqualStrings("app", p.name);
    try testing.expectEqualStrings("0.0.0", p.version.?);
    try testing.expectEqual(@as(usize, 1), p.deps.len);

    const dep = p.find("hkm_string").?;
    try testing.expectEqualStrings("git+https://github.com/AlfaCode-Team/hkm-string#v0.1.0", dep.url.?);
    try testing.expectEqualStrings("hkm_string-0.1.0-P2P7bzNBCQAGAWLUb6WeEmAxj-J2ljbH5yKkaQkKOISL", dep.hash.?);
    try testing.expect(p.find("absent") == null);
}

test "writing the dependencies leaves the fingerprint and every comment alone" {
    var p = try parseOwned(init_manifest);
    defer p.deinit();

    const out = try setDependencies(testing.allocator, p, &.{
        .{ .key = "hkm_string", .url = "git+https://example.com/s#v0.2.0", .hash = "hkm_string-0.2.0-BBBB" },
        .{ .key = "hkm_memory", .url = "git+https://example.com/m#v1.0.0", .hash = "hkm_memory-1.0.0-CCCC", .lazy = true },
    });
    defer testing.allocator.free(out);

    // Untouched: the fingerprint as a HEX literal, and both comments outside
    // the field being replaced.
    try testing.expect(std.mem.indexOf(u8, out, "0xc96e70cf945a19a2") != null);
    try testing.expect(std.mem.indexOf(u8, out, "security and trust implications") != null);
    try testing.expect(std.mem.indexOf(u8, out, "[Semantic Version](https://semver.org/)") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"build.zig\"") != null);

    // Replaced: the old pin is gone, both new ones are there, and `lazy` only
    // on the one that asked for it.
    try testing.expect(std.mem.indexOf(u8, out, "v0.1.0") == null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, ".lazy = true"));

    var again = try parseOwned(out);
    defer again.deinit();
    try testing.expectEqual(@as(usize, 2), again.deps.len);
    try testing.expectEqualStrings("hkm_string-0.2.0-BBBB", again.find("hkm_string").?.hash.?);
    try testing.expectEqualStrings("git+https://example.com/m#v1.0.0", again.find("hkm_memory").?.url.?);
    try testing.expect(again.find("hkm_memory").?.lazy);
    // And the parts that are not ppkg's to own survived the round trip.
    try testing.expectEqualStrings("app", again.name);
    try testing.expectEqualStrings("0.0.0", again.version.?);
}

test "removing the last dependency writes an empty struct, not a broken one" {
    var p = try parseOwned(init_manifest);
    defer p.deinit();

    const out = try setDependencies(testing.allocator, p, &.{});
    defer testing.allocator.free(out);

    try testing.expect(std.mem.indexOf(u8, out, "hkm_string") == null);
    try testing.expect(std.mem.indexOf(u8, out, ".dependencies = .{}") != null);

    var again = try parseOwned(out);
    defer again.deinit();
    try testing.expectEqual(@as(usize, 0), again.deps.len);
    try testing.expectEqualStrings("app", again.name);
}

test "a manifest with no dependencies field gains one" {
    const text =
        \\.{
        \\    .name = .app,
        \\    .version = "0.0.0",
        \\    .paths = .{""},
        \\}
        \\
    ;
    var p = try parseOwned(text);
    defer p.deinit();
    try testing.expect(p.dependencies_node == null);

    const out = try setDependencies(testing.allocator, p, &.{
        .{ .key = "dep", .url = "git+https://example.com/d#v1.0.0", .hash = "dep-1.0.0-DDDD" },
    });
    defer testing.allocator.free(out);

    var again = try parseOwned(out);
    defer again.deinit();
    try testing.expectEqual(@as(usize, 1), again.deps.len);
    try testing.expectEqualStrings("dep-1.0.0-DDDD", again.find("dep").?.hash.?);
    try testing.expect(std.mem.indexOf(u8, out, ",,") == null);
}

test "a key that is not a bare identifier is written as one Zig accepts" {
    var p = try parseOwned(init_manifest);
    defer p.deinit();

    // Not reachable from a lock ppkg wrote — keys are derived as identifiers —
    // but the writer must not be the thing that produces an unparsable file if
    // one ever arrives.
    const out = try setDependencies(testing.allocator, p, &.{
        .{ .key = "while", .url = "git+https://example.com/w#v1.0.0", .hash = "w-1.0.0-EEEE" },
    });
    defer testing.allocator.free(out);

    var again = try parseOwned(out);
    defer again.deinit();
    try testing.expectEqual(@as(usize, 1), again.deps.len);
}

test "a manifest ppkg did not write is adopted, not rejected" {
    // A path dependency, no hash, and `.name` in the pre-0.14 string spelling.
    // Each has been a reason for some tool to refuse a manifest; none is one
    // here, because `ppkg zig init` is pointed at projects it did not create.
    const text =
        \\.{
        \\    .name = "legacy",
        \\    .version = "1.2.3",
        \\    .dependencies = .{
        \\        .sibling = .{
        \\            .path = "../sibling",
        \\        },
        \\    },
        \\    .paths = .{""},
        \\}
        \\
    ;
    var p = try parseOwned(text);
    defer p.deinit();

    try testing.expectEqualStrings("legacy", p.name);
    const dep = p.find("sibling").?;
    try testing.expectEqualStrings("../sibling", dep.path.?);
    try testing.expect(dep.hash == null);
    try testing.expect(dep.url == null);
}

test "a manifest that is not a manifest is named as such" {
    const not_zon = try testing.allocator.dupeSentinel(u8, ".{ this is not zon", 0);
    defer testing.allocator.free(not_zon);
    try testing.expectError(Error.NotZon, parse(testing.allocator, not_zon));

    const not_struct = try testing.allocator.dupeSentinel(u8, "\"a string\"", 0);
    defer testing.allocator.free(not_struct);
    try testing.expectError(Error.NotAStruct, parse(testing.allocator, not_struct));
}
