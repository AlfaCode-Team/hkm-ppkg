//! The machine-readable description of a command, in the three shapes Symfony
//! prints: `json`, `xml` and `md` — what `composer help <command> --format=…`
//! and `composer list --format=…` hand a script or a docs build.
//!
//! Composer's descriptors walk the `InputDefinition` objects that PARSE the
//! argv, so they cannot describe an option the parser lacks. These walk
//! `help.zig`, a hand-written table, so they can — which is why
//! `test/parity/help-coverage/` probes every pair it claims against the real
//! binary, and why every structural fact below is derived ONCE, in `optFacts`,
//! and read off the one spelling each option already carries:
//!
//!   accept_value       the spelling has `=`            `--format=FORMAT`
//!   is_value_required  it has `=` and not `[=`         `--bump-after-update[=dev|no-dev]`
//!   shortcut           its `-x` tokens, `|`-joined     `-v, -vv, -vvv` → `-v|-vv|-vvv`
//!   is_multiple        the table's `multi`             set where the parser accumulates
//!   default            the table's `dflt`, else        false for a flag, [] for a
//!                      Symfony's own rule             repeatable, null otherwise
//!
//! The default is held as its JSON literal and restated for the other two by
//! `phpDefault` and `xmlDefault`, so the three descriptors cannot disagree
//! about a fact: one table, one derivation, three renderings. `Described` is
//! that single view, and a project script becomes one exactly as a command
//! does.
//!
//! **This is a SHAPE claim, not a byte claim** ([R5]). The elements, their
//! order, their nesting and their attributes are Symfony's — a consumer that
//! reads Composer's descriptor reads this one without a change. The VALUES are
//! this tool's: its own descriptions, its own option sets, and a `usage[0]`
//! that says `[options]` where Composer enumerates every option in the
//! synopsis. Four encoding differences are deliberate and harmless:
//!
//!   * PHP's `json_encode` escapes `/` as `\/` and this does not;
//!   * PHP encodes an EMPTY map as `[]` — which this DOES reproduce, because
//!     `definition.arguments` is empty on most commands and a consumer
//!     indexing it would otherwise meet two types;
//!   * Composer's markdown ends WITHOUT a trailing newline and this one ends
//!     with it, because every line here goes out through `report.raw`;
//!   * `commands` is in this tool's own workflow order (install, update,
//!     require, …) where Composer sorts alphabetically; the sorted list is
//!     `namespaces[0].commands`, and the markdown index is sorted too.
//!
//! Markdown carries one field the other two do not: `Is negatable`, and one
//! option of either tool has it — `--ansi`. Symfony models that as ONE option
//! with two spellings, and the four shapes expand it differently: the screen
//! and the markdown print a single `--ansi|--no-ansi` row, while the JSON and
//! the XML emit a second entry whose description Symfony generates. That is
//! `help.zig`'s `negatable`, expanded by `negationOf` below.
//!
//! Prints nothing: every function returns the text, and `cli.zig` writes it
//! ([R12]).
//!
//! Measured against Composer 2.11.4, including its bundled
//! `Symfony\Component\Console\Descriptor\{Json,Xml,Markdown}Descriptor`.

const std = @import("std");
const help = @import("help.zig");

/// Which descriptor to render. `txt` is the human screen and lives in
/// `cli.zig`; these three are the machine-readable ones.
pub const Shape = enum { json, xml, md };

/// `--short`: describe each command by NAME, DESCRIPTION and its aliases, and
/// stop — no help text, no arguments, no options.
///
/// Symfony's `short`, which `list` passes and `help` does not. It is a no-op
/// on the text screen (MEASURED: `composer list --short` is byte-identical to
/// `composer list`, because `TextDescriptor::describeApplication` never reads
/// the option), so it reaches only these three shapes. The shortened `usage`
/// is the ALIASES ALONE — the synopsis goes with the definition it summarises,
/// which is why a command with no alias describes as `"usage": []`.
pub const Detail = enum { full, short };

/// A project script, which is a command here as it is under Composer.
pub const Script = struct {
    name: []const u8,
    description: []const u8,
    aliases: []const []const u8 = &.{},
};

/// `--dev`, `--no-dev` and `args` — the whole of Composer's
/// `ScriptAliasCommand` definition, and the whole of this tool's.
const script_opts = [_]help.Opt{
    .{ .name = "--dev", .spell = "--dev", .text = "run it with dev mode on" },
    .{ .name = "--no-dev", .spell = "--no-dev", .text = "run it with dev mode off" },
};

/// A script takes every remaining positional, and Composer's own `args`
/// carries no description — so neither does this, and the markdown descriptor
/// omits the paragraph where the XML writes `<description></description>`
/// (MEASURED: `composer help mytask --format=xml`).
const script_args = [_]help.Arg{
    .{ .name = "args", .text = "", .array = true },
};

/// `--dev`, `--no-dev`, then the flags every command carries — Symfony's
/// merged definition, in its order.
const script_all_opts = script_opts ++ help.globals;

const script_help_text = "A script of this project, from the `scripts` block of composer.json. Everything after `--` is the script's own.";

/// One command as every descriptor here needs it, whether it came from
/// `help.zig` or from the project's `scripts` block. Building this once is
/// what keeps the three renderings from drifting apart.
const Described = struct {
    name: []const u8,
    description: []const u8,
    /// Symfony's `usage`: the synopsis first, then one entry per alias.
    usages: []const []const u8,
    /// Symfony's `help`, the long text.
    help: []const u8,
    args: []const help.Arg,
    /// The command's own options first, then the ones every command carries —
    /// the order Composer's merged definition has them in.
    opts: []const help.Opt,

    /// Both builders own the same four allocations, so a caller frees a view
    /// the same way whichever it came from. `args` is borrowed either way: a
    /// command's arguments are in `help.zig` and a script's are `script_args`.
    fn deinit(d: Described, allocator: std.mem.Allocator) void {
        allocator.free(d.usages[0]);
        allocator.free(d.usages);
        allocator.free(d.help);
        allocator.free(d.opts);
    }
};

// ───────────────────────────────── entry points ─────────────────────────────

/// One command, as `help <command> --format=<shape>`.
pub fn command(
    allocator: std.mem.Allocator,
    shape: Shape,
    detail: Detail,
    c: help.Command,
) ![]const u8 {
    const d = try describedOf(allocator, c);
    defer d.deinit(allocator);
    return render(allocator, shape, detail, d);
}

/// One project script, which Composer describes through `ScriptAliasCommand`:
/// `--dev`, `--no-dev`, an `args` array, and run-script's own help text.
pub fn script(
    allocator: std.mem.Allocator,
    shape: Shape,
    detail: Detail,
    s: Script,
) ![]const u8 {
    const d = try describedOfScript(allocator, s);
    defer d.deinit(allocator);
    return render(allocator, shape, detail, d);
}

/// Every command, as `list --format=<shape>`: the application, each command's
/// own descriptor, and the one namespace this tool has.
///
/// The namespace carries every NAME, aliases included and sorted, where the
/// command list carries one entry per command — Composer's split, and the
/// reason a completion script can read the cheap list and still resolve an
/// alias.
pub fn application(
    allocator: std.mem.Allocator,
    shape: Shape,
    detail: Detail,
    program: []const u8,
    version: []const u8,
    scripts: []const Script,
) ![]const u8 {
    const shown = if (version.len > 0) version else "unknown";
    const names = try spellings(allocator, scripts);
    defer allocator.free(names);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    switch (shape) {
        .json => try applicationJson(allocator, &out, detail, program, shown, scripts, names),
        .xml => try applicationXml(allocator, &out, detail, program, shown, scripts, names),
        .md => try applicationMd(allocator, &out, detail, program, shown, scripts, names),
    }
    return out.toOwnedSlice(allocator);
}

fn render(allocator: std.mem.Allocator, shape: Shape, detail: Detail, d: Described) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    switch (shape) {
        .json => try commandJson(allocator, &out, detail, d),
        .xml => {
            try out.appendSlice(allocator, xml_header);
            try commandXml(allocator, &out, detail, d, 0);
        },
        .md => try commandMd(allocator, &out, detail, d),
    }
    return out.toOwnedSlice(allocator);
}

// ──────────────────────────────── the one view ──────────────────────────────

fn describedOf(allocator: std.mem.Allocator, c: help.Command) !Described {
    var opts: std.ArrayList(help.Opt) = .empty;
    for (c.opts) |name| {
        if (help.optOf(c, name)) |o| try opts.append(allocator, o);
    }
    for (help.globals) |o| try opts.append(allocator, o);

    // Symfony's `help` is the long text, falling back to the description when
    // the command declares none. This tool's long text is its `Notes`, one
    // paragraph each, which is the same thing in a different place.
    const long = if (c.notes.len == 0)
        try allocator.dupe(u8, c.about)
    else
        try std.mem.join(allocator, "\n\n", c.notes);

    var usages: std.ArrayList([]const u8) = .empty;
    try usages.append(allocator, try allocator.dupe(u8, synopsis(c.usage)));
    for (c.words[1..]) |alias| try usages.append(allocator, alias);

    return .{
        .name = c.words[0],
        .description = c.about,
        .usages = try usages.toOwnedSlice(allocator),
        .help = long,
        .args = c.args,
        .opts = try opts.toOwnedSlice(allocator),
    };
}

fn describedOfScript(allocator: std.mem.Allocator, s: Script) !Described {
    var usages: std.ArrayList([]const u8) = .empty;
    try usages.append(allocator, try std.fmt.allocPrint(
        allocator,
        "{s} [--dev] [--no-dev] [--] [<args>...]",
        .{s.name},
    ));
    for (s.aliases) |alias| try usages.append(allocator, alias);
    return .{
        .name = s.name,
        .description = s.description,
        .usages = try usages.toOwnedSlice(allocator),
        .help = try allocator.dupe(u8, script_help_text),
        .args = &script_args,
        .opts = try allocator.dupe(help.Opt, &script_all_opts),
    };
}

/// Every spelling of every command and script, sorted: Symfony's
/// `namespaces[0].commands`, and the markdown index.
fn spellings(allocator: std.mem.Allocator, scripts: []const Script) ![][]const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    for (help.commands) |c| for (c.words) |word| try names.append(allocator, word);
    for (scripts) |s| {
        try names.append(allocator, s.name);
        for (s.aliases) |a| try names.append(allocator, a);
    }
    const out = try names.toOwnedSlice(allocator);
    std.mem.sort([]const u8, out, {}, lessThan);
    return out;
}

/// The command a spelling belongs to, for the markdown index's anchors: an
/// alias links to the section of the command it is an alias OF, as Composer's
/// `str_replace(':', '', getCommand($name)->getName())` does.
fn canonical(word: []const u8, scripts: []const Script) []const u8 {
    if (help.find(word)) |c| return c.words[0];
    for (scripts) |s| {
        if (std.mem.eql(u8, s.name, word)) return s.name;
        for (s.aliases) |a| if (std.mem.eql(u8, a, word)) return s.name;
    }
    return word;
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

// ────────────────────────────── derived facts ───────────────────────────────

/// What a descriptor says about how one option is parsed, derived once.
const OptFacts = struct {
    /// Symfony's JSON and Markdown `shortcut`: every `-x` token, `|`-joined.
    /// Owned by the caller.
    shortcut: []const u8,
    /// Symfony's XML splits the same thing in two: `shortcut` is the FIRST
    /// token and `shortcuts` the whole list, written only when there is more
    /// than one. A slice of `shortcut`.
    first: []const u8,
    many: bool,
    accept_value: bool,
    is_value_required: bool,
    is_multiple: bool,
    /// The default as its JSON literal. `phpDefault` and `xmlDefault` restate
    /// it, so no descriptor holds a second opinion about it.
    dflt: []const u8,
};

fn optFacts(allocator: std.mem.Allocator, o: help.Opt) !OptFacts {
    const shortcut = try shortcutOf(allocator, o.spell);
    const bar = std.mem.indexOfScalar(u8, shortcut, '|');
    const takes = std.mem.indexOfScalar(u8, o.spell, '=') != null;
    return .{
        .shortcut = shortcut,
        .first = if (bar) |b| shortcut[0..b] else shortcut,
        .many = bar != null,
        .accept_value = takes,
        .is_value_required = takes and std.mem.indexOf(u8, o.spell, "[=") == null,
        .is_multiple = o.multi,
        .dflt = optDefault(o, takes),
    };
}

/// Symfony's own rule where the table says nothing: a flag that is absent is
/// `false`, a repeatable is the empty list, and a value option is `null`.
fn optDefault(o: help.Opt, takes: bool) []const u8 {
    if (o.dflt.len > 0) return o.dflt;
    if (o.multi) return "[]";
    return if (takes) "null" else "false";
}

/// The second entry a negatable option expands into for the JSON and the XML
/// descriptors: `--no-<name>`, with no shortcut, no value, a `false` default
/// and the sentence Symfony generates for it. Not a row of `help.zig`, because
/// nothing about it is a choice.
fn negationOf(allocator: std.mem.Allocator, o: help.Opt) !help.Opt {
    return .{
        .name = try std.fmt.allocPrint(allocator, "--no-{s}", .{o.name[2..]}),
        .spell = try std.fmt.allocPrint(allocator, "--no-{s}", .{o.name[2..]}),
        .text = try std.fmt.allocPrint(allocator, "Negate the \"{s}\" option", .{o.name}),
        .dflt = "false",
    };
}

fn freeNegation(allocator: std.mem.Allocator, o: help.Opt) void {
    allocator.free(o.name);
    allocator.free(o.spell);
    allocator.free(o.text);
}

/// How many entries a list of options becomes once every negatable one is
/// expanded — what the JSON and the XML write, and one more than the screen
/// and the markdown print for each.
fn expandedLen(opts: []const help.Opt) usize {
    var n: usize = 0;
    for (opts) |o| n += if (o.negatable) 2 else 1;
    return n;
}

fn argDefault(a: help.Arg) []const u8 {
    if (a.dflt.len > 0) return a.dflt;
    return if (a.array) "[]" else "null";
}

/// A default as PHP's `var_export` spells it, which is what Symfony's Markdown
/// descriptor prints inside backticks.
fn phpDefault(allocator: std.mem.Allocator, literal: []const u8) ![]const u8 {
    if (std.mem.eql(u8, literal, "null")) return allocator.dupe(u8, "NULL");
    // `var_export([], true)` is "array (\n)" and the descriptor strips the
    // newline, which is where the space in `array ()` comes from.
    if (std.mem.eql(u8, literal, "[]")) return allocator.dupe(u8, "array ()");
    if (literal.len > 1 and literal[0] == '"')
        return std.fmt.allocPrint(allocator, "'{s}'", .{literal[1 .. literal.len - 1]});
    return allocator.dupe(u8, literal); // `true` and `false` spell the same
}

/// The `<default>` child Symfony's XML descriptor writes for a default, or
/// null for none — `<defaults/>`.
///
/// PHP's rule, which is where the asymmetry comes from: an array gives one
/// child per element (none here, because every array default is empty), a bool
/// gives `var_export`, and anything else gives a child only when it is TRUTHY.
/// So `null` and `""` give none — and so would `"0"`, which no default here is.
fn xmlDefault(literal: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, literal, "null") or std.mem.eql(u8, literal, "[]")) return null;
    if (literal.len > 1 and literal[0] == '"') {
        const inner = literal[1 .. literal.len - 1];
        return if (inner.len == 0) null else inner;
    }
    return literal;
}

/// The `-x` tokens of a spelling, `|`-joined: Symfony's `shortcut`, which is
/// `-v|-vv|-vvv` for the one option that has three.
fn shortcutOf(allocator: std.mem.Allocator, spell: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitSequence(u8, spell, ", ");
    while (it.next()) |raw| {
        const token = upToValue(raw);
        if (token.len < 2 or token[0] != '-' or token[1] == '-') continue;
        if (out.items.len > 0) try out.append(allocator, '|');
        try out.appendSlice(allocator, token);
    }
    return out.toOwnedSlice(allocator);
}

/// A spelling without its value placeholder: `--format=FORMAT` → `--format`.
fn upToValue(spell: []const u8) []const u8 {
    const cut = std.mem.indexOfAny(u8, spell, "=[") orelse return spell;
    return spell[0..cut];
}

/// The usage line without this tool's own name, which Symfony's synopsis never
/// carries: `ppkg show [options] …` → `show [options] …`.
fn synopsis(usage: []const u8) []const u8 {
    const space = std.mem.indexOfScalar(u8, usage, ' ') orelse return usage;
    return usage[space + 1 ..];
}

// ──────────────────────────────────── JSON ──────────────────────────────────

fn commandJson(
    allocator: std.mem.Allocator,
    w: *std.ArrayList(u8),
    detail: Detail,
    d: Described,
) !void {
    try w.appendSlice(allocator, "{\"name\":");
    try appendString(allocator, w, d.name);
    try w.appendSlice(allocator, ",\"description\":");
    try appendString(allocator, w, d.description);
    try w.appendSlice(allocator, ",\"usage\":[");
    // `--short` drops the synopsis with the definition it summarises, leaving
    // the aliases — so a command with none describes as `"usage": []`.
    const usages = if (detail == .short) d.usages[1..] else d.usages;
    for (usages, 0..) |u, i| {
        if (i > 0) try w.append(allocator, ',');
        try appendString(allocator, w, u);
    }
    try w.appendSlice(allocator, "]");
    if (detail == .short) {
        try w.appendSlice(allocator, ",\"hidden\":false}");
        return;
    }
    try w.appendSlice(allocator, ",\"help\":");
    try appendString(allocator, w, d.help);

    try w.appendSlice(allocator, ",\"definition\":{\"arguments\":");
    if (d.args.len == 0) {
        try w.appendSlice(allocator, "[]");
    } else {
        try w.append(allocator, '{');
        for (d.args, 0..) |a, i| {
            if (i > 0) try w.append(allocator, ',');
            try appendString(allocator, w, a.name);
            try w.appendSlice(allocator, ":{\"name\":");
            try appendString(allocator, w, a.name);
            try w.appendSlice(allocator, ",\"is_required\":");
            try w.appendSlice(allocator, if (a.required) "true" else "false");
            try w.appendSlice(allocator, ",\"is_array\":");
            try w.appendSlice(allocator, if (a.array) "true" else "false");
            try w.appendSlice(allocator, ",\"description\":");
            try appendString(allocator, w, a.text);
            try w.appendSlice(allocator, ",\"default\":");
            try w.appendSlice(allocator, argDefault(a));
            try w.append(allocator, '}');
        }
        try w.append(allocator, '}');
    }

    try w.appendSlice(allocator, ",\"options\":{");
    var wrote: usize = 0;
    for (d.opts) |row| {
        // A negatable row is two entries here, keyed by name, as Symfony's
        // JSON descriptor has them.
        const negation: ?help.Opt = if (row.negatable) try negationOf(allocator, row) else null;
        defer if (negation) |neg| freeNegation(allocator, neg);
        const pair = [_]?help.Opt{ row, negation };
        for (pair) |maybe| {
            const o = maybe orelse continue;
            if (wrote > 0) try w.append(allocator, ',');
            wrote += 1;
            try appendOptionJson(allocator, w, o);
        }
    }
    try w.appendSlice(allocator, "}},\"hidden\":false}");
}

fn appendOptionJson(allocator: std.mem.Allocator, w: *std.ArrayList(u8), o: help.Opt) !void {
    {
        const f = try optFacts(allocator, o);
        defer allocator.free(f.shortcut);
        try appendString(allocator, w, std.mem.trimStart(u8, o.name, "-"));
        try w.appendSlice(allocator, ":{\"name\":");
        try appendString(allocator, w, o.name);
        try w.appendSlice(allocator, ",\"shortcut\":");
        try appendString(allocator, w, f.shortcut);
        try w.appendSlice(allocator, ",\"accept_value\":");
        try w.appendSlice(allocator, if (f.accept_value) "true" else "false");
        try w.appendSlice(allocator, ",\"is_value_required\":");
        try w.appendSlice(allocator, if (f.is_value_required) "true" else "false");
        try w.appendSlice(allocator, ",\"is_multiple\":");
        try w.appendSlice(allocator, if (f.is_multiple) "true" else "false");
        try w.appendSlice(allocator, ",\"description\":");
        try appendString(allocator, w, o.text);
        try w.appendSlice(allocator, ",\"default\":");
        try w.appendSlice(allocator, f.dflt);
        try w.append(allocator, '}');
    }
}

fn applicationJson(
    allocator: std.mem.Allocator,
    w: *std.ArrayList(u8),
    detail: Detail,
    program: []const u8,
    version: []const u8,
    scripts: []const Script,
    names: []const []const u8,
) !void {
    try w.appendSlice(allocator, "{\"application\":{\"name\":");
    try appendString(allocator, w, program);
    try w.appendSlice(allocator, ",\"version\":");
    try appendString(allocator, w, version);
    try w.appendSlice(allocator, "},\"commands\":[");
    for (help.commands, 0..) |c, i| {
        if (i > 0) try w.append(allocator, ',');
        const one = try command(allocator, .json, detail, c);
        defer allocator.free(one);
        try w.appendSlice(allocator, one);
    }
    for (scripts) |s| {
        try w.append(allocator, ',');
        const one = try script(allocator, .json, detail, s);
        defer allocator.free(one);
        try w.appendSlice(allocator, one);
    }
    try w.appendSlice(allocator, "],\"namespaces\":[{\"id\":\"_global\",\"commands\":[");
    for (names, 0..) |n, i| {
        if (i > 0) try w.append(allocator, ',');
        try appendString(allocator, w, n);
    }
    try w.appendSlice(allocator, "]}]}");
}

fn appendString(allocator: std.mem.Allocator, w: *std.ArrayList(u8), text: []const u8) !void {
    const quoted = try std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(text, .{})});
    defer allocator.free(quoted);
    try w.appendSlice(allocator, quoted);
}

// ──────────────────────────────────── XML ───────────────────────────────────

const xml_header = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n";

/// `DOMDocument::saveXML` with `formatOutput`: two spaces a level, an element
/// holding only text kept on one line, and an element with no children
/// self-closed. An element whose text is EMPTY is not self-closed, because a
/// text node was appended all the same — `<description></description>`, which
/// is what Composer prints for a script's `args` (MEASURED).
fn commandXml(
    allocator: std.mem.Allocator,
    w: *std.ArrayList(u8),
    detail: Detail,
    d: Described,
    ind: usize,
) !void {
    try pad(allocator, w, ind);
    try w.appendSlice(allocator, "<command id=\"");
    try appendXmlAttr(allocator, w, d.name);
    try w.appendSlice(allocator, "\" name=\"");
    try appendXmlAttr(allocator, w, d.name);
    try w.appendSlice(allocator, "\" hidden=\"0\">\n");

    try pad(allocator, w, ind + 2);
    try w.appendSlice(allocator, "<usages>\n");
    // As in the JSON: `--short` keeps the aliases and drops the synopsis.
    const usages = if (detail == .short) d.usages[1..] else d.usages;
    for (usages) |u| {
        try pad(allocator, w, ind + 4);
        try w.appendSlice(allocator, "<usage>");
        try appendXmlText(allocator, w, u);
        try w.appendSlice(allocator, "</usage>\n");
    }
    try pad(allocator, w, ind + 2);
    try w.appendSlice(allocator, "</usages>\n");

    // Symfony indents every continuation line of the description and the help
    // by one space, so the text sits under its opening tag.
    try appendXmlLeaf(allocator, w, ind + 2, "description", d.description, true);
    if (detail == .short) {
        try pad(allocator, w, ind);
        try w.appendSlice(allocator, "</command>\n");
        return;
    }
    try appendXmlLeaf(allocator, w, ind + 2, "help", d.help, true);

    if (d.args.len == 0) {
        try pad(allocator, w, ind + 2);
        try w.appendSlice(allocator, "<arguments/>\n");
    } else {
        try pad(allocator, w, ind + 2);
        try w.appendSlice(allocator, "<arguments>\n");
        for (d.args) |a| {
            try pad(allocator, w, ind + 4);
            try w.appendSlice(allocator, "<argument name=\"");
            try appendXmlAttr(allocator, w, a.name);
            try w.appendSlice(allocator, "\" is_required=\"");
            try w.appendSlice(allocator, if (a.required) "1" else "0");
            try w.appendSlice(allocator, "\" is_array=\"");
            try w.appendSlice(allocator, if (a.array) "1" else "0");
            try w.appendSlice(allocator, "\">\n");
            try appendXmlLeaf(allocator, w, ind + 6, "description", a.text, false);
            try appendDefaultsXml(allocator, w, ind + 6, argDefault(a));
            try pad(allocator, w, ind + 4);
            try w.appendSlice(allocator, "</argument>\n");
        }
        try pad(allocator, w, ind + 2);
        try w.appendSlice(allocator, "</arguments>\n");
    }

    try pad(allocator, w, ind + 2);
    try w.appendSlice(allocator, "<options>\n");
    for (d.opts) |row| {
        // As in the JSON: a negatable row is two elements, the second one
        // generated. Symfony appends it inside `getInputOptionDocument`.
        const negation: ?help.Opt = if (row.negatable) try negationOf(allocator, row) else null;
        defer if (negation) |neg| freeNegation(allocator, neg);
        const pair = [_]?help.Opt{ row, negation };
        for (pair) |maybe| {
            const o = maybe orelse continue;
            try appendOptionXml(allocator, w, o, ind);
        }
    }
    try pad(allocator, w, ind + 2);
    try w.appendSlice(allocator, "</options>\n");

    try pad(allocator, w, ind);
    try w.appendSlice(allocator, "</command>\n");
}

fn appendOptionXml(
    allocator: std.mem.Allocator,
    w: *std.ArrayList(u8),
    o: help.Opt,
    ind: usize,
) !void {
    {
        const f = try optFacts(allocator, o);
        defer allocator.free(f.shortcut);
        try pad(allocator, w, ind + 4);
        try w.appendSlice(allocator, "<option name=\"");
        try appendXmlAttr(allocator, w, o.name);
        try w.appendSlice(allocator, "\" shortcut=\"");
        try appendXmlAttr(allocator, w, f.first);
        try w.append(allocator, '"');
        if (f.many) {
            try w.appendSlice(allocator, " shortcuts=\"");
            try appendXmlAttr(allocator, w, f.shortcut);
            try w.append(allocator, '"');
        }
        try w.appendSlice(allocator, " accept_value=\"");
        try w.appendSlice(allocator, if (f.accept_value) "1" else "0");
        try w.appendSlice(allocator, "\" is_value_required=\"");
        try w.appendSlice(allocator, if (f.is_value_required) "1" else "0");
        try w.appendSlice(allocator, "\" is_multiple=\"");
        try w.appendSlice(allocator, if (f.is_multiple) "1" else "0");
        try w.appendSlice(allocator, "\">\n");
        try appendXmlLeaf(allocator, w, ind + 6, "description", o.text, false);
        // A flag has no `<defaults>` at all, where a value option always has
        // one even when it is empty — Symfony writes it only inside
        // `if ($option->acceptValue())`.
        if (f.accept_value) try appendDefaultsXml(allocator, w, ind + 6, f.dflt);
        try pad(allocator, w, ind + 4);
        try w.appendSlice(allocator, "</option>\n");
    }
}

fn applicationXml(
    allocator: std.mem.Allocator,
    w: *std.ArrayList(u8),
    detail: Detail,
    program: []const u8,
    version: []const u8,
    scripts: []const Script,
    names: []const []const u8,
) !void {
    try w.appendSlice(allocator, xml_header);
    try w.appendSlice(allocator, "<symfony name=\"");
    try appendXmlAttr(allocator, w, program);
    try w.appendSlice(allocator, "\" version=\"");
    try appendXmlAttr(allocator, w, version);
    try w.appendSlice(allocator, "\">\n  <commands>\n");
    for (help.commands) |c| {
        const d = try describedOf(allocator, c);
        defer d.deinit(allocator);
        try commandXml(allocator, w, detail, d, 4);
    }
    for (scripts) |s| {
        const d = try describedOfScript(allocator, s);
        defer d.deinit(allocator);
        try commandXml(allocator, w, detail, d, 4);
    }
    try w.appendSlice(allocator, "  </commands>\n  <namespaces>\n    <namespace id=\"_global\">\n");
    for (names) |n| {
        try w.appendSlice(allocator, "      <command>");
        try appendXmlText(allocator, w, n);
        try w.appendSlice(allocator, "</command>\n");
    }
    try w.appendSlice(allocator, "    </namespace>\n  </namespaces>\n</symfony>\n");
}

fn appendXmlLeaf(
    allocator: std.mem.Allocator,
    w: *std.ArrayList(u8),
    ind: usize,
    tag: []const u8,
    text: []const u8,
    indent_lines: bool,
) !void {
    try pad(allocator, w, ind);
    try w.append(allocator, '<');
    try w.appendSlice(allocator, tag);
    try w.append(allocator, '>');
    if (indent_lines) {
        for (text) |ch| {
            if (ch == '\n') {
                try w.appendSlice(allocator, "\n ");
            } else {
                try appendXmlChar(allocator, w, ch, false);
            }
        }
    } else {
        try appendXmlText(allocator, w, text);
    }
    try w.appendSlice(allocator, "</");
    try w.appendSlice(allocator, tag);
    try w.appendSlice(allocator, ">\n");
}

fn appendDefaultsXml(
    allocator: std.mem.Allocator,
    w: *std.ArrayList(u8),
    ind: usize,
    literal: []const u8,
) !void {
    const value = xmlDefault(literal) orelse {
        try pad(allocator, w, ind);
        try w.appendSlice(allocator, "<defaults/>\n");
        return;
    };
    try pad(allocator, w, ind);
    try w.appendSlice(allocator, "<defaults>\n");
    try pad(allocator, w, ind + 2);
    try w.appendSlice(allocator, "<default>");
    try appendXmlText(allocator, w, value);
    try w.appendSlice(allocator, "</default>\n");
    try pad(allocator, w, ind);
    try w.appendSlice(allocator, "</defaults>\n");
}

fn pad(allocator: std.mem.Allocator, w: *std.ArrayList(u8), n: usize) !void {
    try w.appendNTimes(allocator, ' ', n);
}

fn appendXmlText(allocator: std.mem.Allocator, w: *std.ArrayList(u8), text: []const u8) !void {
    for (text) |ch| try appendXmlChar(allocator, w, ch, false);
}

fn appendXmlAttr(allocator: std.mem.Allocator, w: *std.ArrayList(u8), text: []const u8) !void {
    for (text) |ch| try appendXmlChar(allocator, w, ch, true);
}

/// libxml escapes `&`, `<` and `>` in a text node, and the quote as well in an
/// attribute value.
fn appendXmlChar(allocator: std.mem.Allocator, w: *std.ArrayList(u8), ch: u8, attr: bool) !void {
    switch (ch) {
        '&' => try w.appendSlice(allocator, "&amp;"),
        '<' => try w.appendSlice(allocator, "&lt;"),
        '>' => try w.appendSlice(allocator, "&gt;"),
        '"' => try w.appendSlice(allocator, if (attr) "&quot;" else "\""),
        else => try w.append(allocator, ch),
    }
}

// ───────────────────────────────── Markdown ─────────────────────────────────

/// Symfony's `MarkdownDescriptor`, whose spacing is load-bearing: the heading
/// is underlined to the width of the name PLUS its two backticks, a section
/// that has no rows is omitted entirely rather than left empty, and a
/// description that is empty takes its blank line with it.
fn commandMd(
    allocator: std.mem.Allocator,
    w: *std.ArrayList(u8),
    detail: Detail,
    d: Described,
) !void {
    try w.append(allocator, '`');
    try w.appendSlice(allocator, d.name);
    try w.appendSlice(allocator, "`\n");
    try w.appendNTimes(allocator, '-', d.name.len + 2);
    try w.appendSlice(allocator, "\n\n");
    if (d.description.len > 0) {
        try w.appendSlice(allocator, d.description);
        try w.appendSlice(allocator, "\n\n");
    }
    try w.appendSlice(allocator, "### Usage\n\n");
    const usages = if (detail == .short) d.usages[1..] else d.usages;
    for (usages) |u| {
        try w.appendSlice(allocator, "* `");
        try w.appendSlice(allocator, u);
        try w.appendSlice(allocator, "`\n");
    }
    // A short description stops at the aliases: Composer's short branch writes
    // the heading and that list and nothing more, so a command with no alias
    // ends on an empty `### Usage`.
    if (detail == .short) return;
    if (d.help.len > 0) {
        try w.append(allocator, '\n');
        try w.appendSlice(allocator, d.help);
    }
    if (d.args.len == 0 and d.opts.len == 0) return;
    try w.appendSlice(allocator, "\n\n");

    if (d.args.len > 0) {
        try w.appendSlice(allocator, "### Arguments");
        for (d.args) |a| {
            try w.appendSlice(allocator, "\n\n#### `");
            try w.appendSlice(allocator, a.name);
            try w.appendSlice(allocator, "`\n\n");
            if (a.text.len > 0) {
                try w.appendSlice(allocator, a.text);
                try w.appendSlice(allocator, "\n\n");
            }
            try w.appendSlice(allocator, "* Is required: ");
            try w.appendSlice(allocator, yesNo(a.required));
            try w.appendSlice(allocator, "\n* Is array: ");
            try w.appendSlice(allocator, yesNo(a.array));
            try w.appendSlice(allocator, "\n* Default: `");
            const dflt = try phpDefault(allocator, argDefault(a));
            defer allocator.free(dflt);
            try w.appendSlice(allocator, dflt);
            try w.append(allocator, '`');
        }
    }
    if (d.opts.len > 0) {
        if (d.args.len > 0) try w.appendSlice(allocator, "\n\n");
        try w.appendSlice(allocator, "### Options");
        for (d.opts) |o| {
            const f = try optFacts(allocator, o);
            defer allocator.free(f.shortcut);
            try w.appendSlice(allocator, "\n\n#### `");
            try w.appendSlice(allocator, o.name);
            // `--ansi|--no-ansi`: markdown prints a negatable as ONE row, its
            // negation beside it, where the JSON and the XML split them.
            if (o.negatable) {
                try w.appendSlice(allocator, "|--no-");
                try w.appendSlice(allocator, o.name[2..]);
            }
            if (f.shortcut.len > 0) {
                // `--verbose|-v|-vv|-vvv`: Symfony joins every shortcut here,
                // where the XML keeps the first apart from the rest.
                try w.append(allocator, '|');
                try w.appendSlice(allocator, f.shortcut);
            }
            try w.appendSlice(allocator, "`\n\n");
            if (o.text.len > 0) {
                try w.appendSlice(allocator, o.text);
                try w.appendSlice(allocator, "\n\n");
            }
            try w.appendSlice(allocator, "* Accept value: ");
            try w.appendSlice(allocator, yesNo(f.accept_value));
            try w.appendSlice(allocator, "\n* Is value required: ");
            try w.appendSlice(allocator, yesNo(f.is_value_required));
            try w.appendSlice(allocator, "\n* Is multiple: ");
            try w.appendSlice(allocator, yesNo(f.is_multiple));
            try w.appendSlice(allocator, "\n* Is negatable: ");
            try w.appendSlice(allocator, yesNo(o.negatable));
            try w.appendSlice(allocator, "\n* Default: `");
            const dflt = try phpDefault(allocator, f.dflt);
            defer allocator.free(dflt);
            try w.appendSlice(allocator, dflt);
            try w.append(allocator, '`');
        }
    }
}

fn applicationMd(
    allocator: std.mem.Allocator,
    w: *std.ArrayList(u8),
    detail: Detail,
    program: []const u8,
    version: []const u8,
    scripts: []const Script,
    names: []const []const u8,
) !void {
    const title = try std.fmt.allocPrint(allocator, "{s} {s}", .{ program, version });
    defer allocator.free(title);
    try w.appendSlice(allocator, title);
    try w.append(allocator, '\n');
    try w.appendNTimes(allocator, '=', title.len);
    try w.appendSlice(allocator, "\n\n");

    // The index: every spelling, sorted, each linking to the section of the
    // command it names — so an alias points at its own command's section.
    for (names, 0..) |n, i| {
        if (i > 0) try w.append(allocator, '\n');
        try w.appendSlice(allocator, "* [`");
        try w.appendSlice(allocator, n);
        try w.appendSlice(allocator, "`](#");
        try w.appendSlice(allocator, canonical(n, scripts));
        try w.appendSlice(allocator, ")");
    }

    for (help.commands) |c| {
        try w.appendSlice(allocator, "\n\n");
        const d = try describedOf(allocator, c);
        defer d.deinit(allocator);
        try commandMd(allocator, w, detail, d);
    }
    for (scripts) |s| {
        try w.appendSlice(allocator, "\n\n");
        const d = try describedOfScript(allocator, s);
        defer d.deinit(allocator);
        try commandMd(allocator, w, detail, d);
    }
}

fn yesNo(b: bool) []const u8 {
    return if (b) "yes" else "no";
}

// ─────────────────────────────────── tests ──────────────────────────────────

const testing = std.testing;

test "every command describes as JSON, in Symfony's shape" {
    const a = testing.allocator;
    for (help.commands) |c| {
        const text = try command(a, .json, .full, c);
        defer a.free(text);
        const parsed = std.json.parseFromSlice(std.json.Value, a, text, .{}) catch |e| {
            std.debug.print("{s} does not describe as JSON: {}\n{s}\n", .{ c.words[0], e, text });
            return e;
        };
        defer parsed.deinit();
        const o = parsed.value.object;
        // Symfony's keys, all six of them, and nothing invented.
        try testing.expectEqual(@as(usize, 6), o.count());
        for ([_][]const u8{ "name", "description", "usage", "help", "definition", "hidden" }) |k| {
            if (o.get(k) == null) {
                std.debug.print("{s} has no {s}\n", .{ c.words[0], k });
                return error.MissingKey;
            }
        }
        try testing.expectEqualStrings(c.words[0], o.get("name").?.string);
        // `usage` is the synopsis, then one entry per alias — never the
        // tool's own name, which Symfony's synopsis does not carry.
        const usage = o.get("usage").?.array;
        try testing.expectEqual(c.words.len, usage.items.len);
        try testing.expect(!std.mem.startsWith(u8, usage.items[0].string, "ppkg "));

        const def = o.get("definition").?.object;
        // An EMPTY argument map is `[]`, as PHP encodes one — a consumer that
        // indexes it must not meet two types across commands.
        const args = def.get("arguments").?;
        if (c.args.len == 0) {
            try testing.expect(args == .array);
            try testing.expectEqual(@as(usize, 0), args.array.items.len);
        } else {
            try testing.expectEqual(c.args.len, args.object.count());
        }
        // Every option the command lists, plus the ones every command
        // carries, plus one for the negation `--ansi` expands into.
        try testing.expectEqual(
            c.opts.len + expandedLen(&help.globals),
            def.get("options").?.object.count(),
        );
        // And that negation is a real entry, generated rather than authored.
        const no_ansi = def.get("options").?.object.get("no-ansi").?.object;
        try testing.expectEqualStrings("--no-ansi", no_ansi.get("name").?.string);
        try testing.expectEqualStrings("Negate the \"--ansi\" option", no_ansi.get("description").?.string);
        try testing.expectEqual(false, no_ansi.get("default").?.bool);
    }
}

test "the structural booleans are read off the one spelling each option carries" {
    const a = testing.allocator;
    const rows = [_]help.Opt{
        .{ .name = "--quiet", .spell = "-q, --quiet", .text = "x" },
        .{ .name = "--format", .spell = "-f, --format=FORMAT", .text = "x", .dflt = "\"text\"" },
        .{ .name = "--bump-after-update", .spell = "--bump-after-update[=dev|no-dev]", .text = "x", .dflt = "false" },
        .{ .name = "--ignore", .spell = "--ignore=NAME", .text = "x", .multi = true },
        .{ .name = "--verbose", .spell = "-v, -vv, -vvv", .text = "x" },
    };
    const expect = [_]struct {
        shortcut: []const u8,
        first: []const u8,
        many: bool,
        accept: bool,
        required: bool,
        multiple: bool,
        dflt: []const u8,
        php: []const u8,
        xml: ?[]const u8,
    }{
        .{ .shortcut = "-q", .first = "-q", .many = false, .accept = false, .required = false, .multiple = false, .dflt = "false", .php = "false", .xml = "false" },
        .{ .shortcut = "-f", .first = "-f", .many = false, .accept = true, .required = true, .multiple = false, .dflt = "\"text\"", .php = "'text'", .xml = "text" },
        // `[=` is Symfony's optional value: it accepts one and does not require
        // one, and "not given at all" is false rather than null.
        .{ .shortcut = "", .first = "", .many = false, .accept = true, .required = false, .multiple = false, .dflt = "false", .php = "false", .xml = "false" },
        // A repeatable defaults to the empty list, never to null — and an
        // empty list writes no `<default>` child at all.
        .{ .shortcut = "", .first = "", .many = false, .accept = true, .required = true, .multiple = true, .dflt = "[]", .php = "array ()", .xml = null },
        // The one option with three short spellings. JSON and Markdown join
        // them; XML keeps the first in `shortcut` and the list in `shortcuts`.
        .{ .shortcut = "-v|-vv|-vvv", .first = "-v", .many = true, .accept = false, .required = false, .multiple = false, .dflt = "false", .php = "false", .xml = "false" },
    };
    for (rows, expect) |row, want| {
        const f = try optFacts(a, row);
        defer a.free(f.shortcut);
        try testing.expectEqualStrings(want.shortcut, f.shortcut);
        try testing.expectEqualStrings(want.first, f.first);
        try testing.expectEqual(want.many, f.many);
        try testing.expectEqual(want.accept, f.accept_value);
        try testing.expectEqual(want.required, f.is_value_required);
        try testing.expectEqual(want.multiple, f.is_multiple);
        try testing.expectEqualStrings(want.dflt, f.dflt);

        // The same fact, restated for the other two descriptors.
        const php = try phpDefault(a, f.dflt);
        defer a.free(php);
        try testing.expectEqualStrings(want.php, php);
        const xml = xmlDefault(f.dflt);
        if (want.xml) |x| try testing.expectEqualStrings(x, xml.?) else try testing.expect(xml == null);
    }
    // The one default that is neither a bool nor a string: Symfony prints the
    // absent value of a value option as NULL and writes no `<default>`.
    const nothing = try phpDefault(a, "null");
    defer a.free(nothing);
    try testing.expectEqualStrings("NULL", nothing);
    try testing.expect(xmlDefault("null") == null);
}

test "the application describes as JSON, with every name in its namespace" {
    const a = testing.allocator;
    const text = try application(a, .json, .full, "ppkg", "1.2.3", &.{
        .{ .name = "mytask", .description = "does a thing", .aliases = &.{"mt"} },
    });
    defer a.free(text);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, text, .{});
    defer parsed.deinit();
    const o = parsed.value.object;
    try testing.expectEqualStrings("ppkg", o.get("application").?.object.get("name").?.string);
    try testing.expectEqualStrings("1.2.3", o.get("application").?.object.get("version").?.string);
    // One entry per command, plus one per project script.
    try testing.expectEqual(help.commands.len + 1, o.get("commands").?.array.items.len);

    // The namespace carries every SPELLING, aliases included and sorted —
    // Composer's split, and what lets a completion script resolve an alias
    // without reading every descriptor.
    const names = o.get("namespaces").?.array.items[0].object.get("commands").?.array;
    var total: usize = 1 + 1; // the script and its alias
    for (help.commands) |c| total += c.words.len;
    try testing.expectEqual(total, names.items.len);
    for (names.items[1..], 0..) |n, i| {
        try testing.expect(std.mem.order(u8, names.items[i].string, n.string) != .gt);
    }
}

test "every command describes as XML, element for element" {
    const a = testing.allocator;
    for (help.commands) |c| {
        const text = try command(a, .xml, .full, c);
        defer a.free(text);
        try testing.expect(std.mem.startsWith(u8, text, xml_header));
        try testing.expect(std.mem.endsWith(u8, text, "</command>\n"));

        const open = try std.fmt.allocPrint(
            a,
            "<command id=\"{s}\" name=\"{s}\" hidden=\"0\">\n",
            .{ c.words[0], c.words[0] },
        );
        defer a.free(open);
        if (std.mem.indexOf(u8, text, open) == null) {
            std.debug.print("{s} has no opening element:\n{s}\n", .{ c.words[0], text });
            return error.NoOpeningElement;
        }
        // One `<usage>` per spelling: the synopsis, then the aliases.
        try testing.expectEqual(c.words.len, std.mem.count(u8, text, "<usage>"));
        // Symfony self-closes an EMPTY element, which is where a consumer that
        // walks `arguments` meets nothing rather than an empty list.
        if (c.args.len == 0) {
            try testing.expect(std.mem.indexOf(u8, text, "<arguments/>\n") != null);
        } else {
            try testing.expectEqual(c.args.len, std.mem.count(u8, text, "<argument name="));
        }
        try testing.expectEqual(
            c.opts.len + expandedLen(&help.globals),
            std.mem.count(u8, text, "<option name="),
        );
        try testing.expect(std.mem.indexOf(u8, text, "<option name=\"--no-ansi\" shortcut=\"\"") != null);
        // Every element that opens, closes.
        for ([_][]const u8{ "usages", "description", "options", "option", "command" }) |tag| {
            const opened = try std.fmt.allocPrint(a, "<{s}", .{tag});
            defer a.free(opened);
            const closed = try std.fmt.allocPrint(a, "</{s}>", .{tag});
            defer a.free(closed);
            // `<option` also matches `<options`, so count the longer first.
            const extra: usize = if (std.mem.eql(u8, tag, "option"))
                std.mem.count(u8, text, "<options")
            else if (std.mem.eql(u8, tag, "command"))
                0
            else
                0;
            try testing.expectEqual(
                std.mem.count(u8, text, opened) - extra,
                std.mem.count(u8, text, closed),
            );
        }
        // No raw `<` survives into a text node: every one is an entity.
        const help_start = std.mem.indexOf(u8, text, "<help>").? + "<help>".len;
        const help_end = std.mem.indexOf(u8, text[help_start..], "</help>").? + help_start;
        try testing.expect(std.mem.indexOfScalar(u8, text[help_start..help_end], '<') == null);
    }
}

test "every command describes as Markdown, section for section" {
    const a = testing.allocator;
    for (help.commands) |c| {
        const text = try command(a, .md, .full, c);
        defer a.free(text);

        // The heading is underlined to the width of the name AND its two
        // backticks — Symfony's `Helper::width($name) + 2`.
        var head = std.mem.splitScalar(u8, text, '\n');
        const first = head.next().?;
        const second = head.next().?;
        try testing.expectEqual(c.words[0].len + 2, first.len);
        try testing.expectEqualStrings(first[1 .. first.len - 1], c.words[0]);
        try testing.expectEqual(first.len, second.len);
        try testing.expectEqual(@as(usize, 0), std.mem.trim(u8, second, "-").len);

        try testing.expect(std.mem.indexOf(u8, text, "\n### Usage\n\n") != null);
        try testing.expect(std.mem.indexOf(u8, text, "\n### Options") != null);
        // A section with no rows is OMITTED, not printed empty.
        try testing.expectEqual(
            c.args.len > 0,
            std.mem.indexOf(u8, text, "\n### Arguments") != null,
        );
        try testing.expectEqual(c.words.len, std.mem.count(u8, text, "\n* `"));
        // Markdown prints a negatable as ONE row, where the JSON and the XML
        // split it in two — so there is no `#### --no-ansi` heading here.
        try testing.expectEqual(
            c.args.len + c.opts.len + help.globals.len,
            std.mem.count(u8, text, "\n#### `"),
        );
        try testing.expect(std.mem.indexOf(u8, text, "#### `--ansi|--no-ansi`") != null);
        // Every option row carries all five bullets, and `Is negatable` is the
        // field Markdown has that the other two descriptors do not.
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "* Is negatable: yes\n"));
        try testing.expectEqual(
            c.opts.len + help.globals.len - 1,
            std.mem.count(u8, text, "* Is negatable: no\n"),
        );
        try testing.expectEqual(
            c.args.len + c.opts.len + help.globals.len,
            std.mem.count(u8, text, "* Default: `"),
        );
    }
}

test "a script describes in all three shapes, as the command it is" {
    const a = testing.allocator;
    const s: Script = .{ .name = "mytask", .description = "does a thing", .aliases = &.{"mt"} };

    const json_text = try script(a, .json, .full, s);
    defer a.free(json_text);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, json_text, .{});
    defer parsed.deinit();
    const def = parsed.value.object.get("definition").?.object;
    try testing.expectEqual(@as(usize, 2), parsed.value.object.get("usage").?.array.items.len);
    try testing.expect(def.get("arguments").?.object.get("args").?.object.get("is_array").?.bool);
    try testing.expectEqual(
        script_opts.len + expandedLen(&help.globals),
        def.get("options").?.object.count(),
    );

    const xml_text = try script(a, .xml, .full, s);
    defer a.free(xml_text);
    try testing.expect(std.mem.indexOf(u8, xml_text, "<command id=\"mytask\" name=\"mytask\" hidden=\"0\">") != null);
    try testing.expect(std.mem.indexOf(u8, xml_text, "<usage>mytask [--dev] [--no-dev] [--] [&lt;args&gt;...]</usage>") != null);
    // An argument with no description is still an element with a text node,
    // never a self-closed one (MEASURED against `composer help mytask`).
    try testing.expect(std.mem.indexOf(u8, xml_text, "<description></description>") != null);
    try testing.expect(std.mem.indexOf(u8, xml_text, "<argument name=\"args\" is_required=\"0\" is_array=\"1\">") != null);

    const md_text = try script(a, .md, .full, s);
    defer a.free(md_text);
    try testing.expect(std.mem.startsWith(u8, md_text, "`mytask`\n--------\n\ndoes a thing\n"));
    try testing.expect(std.mem.indexOf(u8, md_text, "* `mt`\n") != null);
    // An empty description takes its blank line with it: the bullets follow
    // the heading directly.
    try testing.expect(std.mem.indexOf(u8, md_text, "#### `args`\n\n* Is required: no\n* Is array: yes\n* Default: `array ()`") != null);
}

test "the application describes as XML and Markdown, indexed and nested" {
    const a = testing.allocator;
    const scripts = [_]Script{.{ .name = "mytask", .description = "does a thing", .aliases = &.{"mt"} }};

    const xml_text = try application(a, .xml, .full, "ppkg", "1.2.3", &scripts);
    defer a.free(xml_text);
    try testing.expect(std.mem.startsWith(u8, xml_text, xml_header ++ "<symfony name=\"ppkg\" version=\"1.2.3\">\n  <commands>\n"));
    try testing.expect(std.mem.indexOf(u8, xml_text, "\n  </commands>\n  <namespaces>\n    <namespace id=\"_global\">\n") != null);
    try testing.expect(std.mem.endsWith(u8, xml_text, "    </namespace>\n  </namespaces>\n</symfony>\n"));
    // Each command sits four spaces in, inside `<commands>`.
    try testing.expect(std.mem.indexOf(u8, xml_text, "\n    <command id=\"install\"") != null);
    try testing.expectEqual(help.commands.len + 1, std.mem.count(u8, xml_text, "    <command id="));

    const md_text = try application(a, .md, .full, "ppkg", "1.2.3", &scripts);
    defer a.free(md_text);
    try testing.expect(std.mem.startsWith(u8, md_text, "ppkg 1.2.3\n==========\n\n"));
    // An alias links to the section of the command it names, never to one of
    // its own — Composer's anchor rule.
    try testing.expect(std.mem.indexOf(u8, md_text, "* [`upgrade`](#update)\n") != null);
    try testing.expect(std.mem.indexOf(u8, md_text, "* [`mt`](#mytask)\n") != null);
    try testing.expectEqual(help.commands.len + 1, std.mem.count(u8, md_text, "\n### Usage\n\n"));
}

test "--short describes a command by its name, description and aliases alone" {
    const a = testing.allocator;
    // `show` has one alias, `install` has none — the two cases Composer's
    // short branch spells differently.
    for ([_][]const u8{ "show", "install" }) |word| {
        const c = help.find(word).?;
        const aliases = c.words.len - 1;

        const json_text = try command(a, .json, .short, c);
        defer a.free(json_text);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, json_text, .{});
        defer parsed.deinit();
        const o = parsed.value.object;
        // FOUR keys, and `definition` is not among them: a consumer that reads
        // a short descriptor must not find an empty definition and believe it.
        try testing.expectEqual(@as(usize, 4), o.count());
        for ([_][]const u8{ "name", "description", "usage", "hidden" }) |k| {
            if (o.get(k) == null) return error.MissingKey;
        }
        try testing.expect(o.get("help") == null);
        try testing.expect(o.get("definition") == null);
        // The synopsis goes with the definition it summarises; the aliases stay.
        try testing.expectEqual(aliases, o.get("usage").?.array.items.len);

        const xml_text = try command(a, .xml, .short, c);
        defer a.free(xml_text);
        try testing.expect(std.mem.indexOf(u8, xml_text, "<help>") == null);
        try testing.expect(std.mem.indexOf(u8, xml_text, "<arguments") == null);
        try testing.expect(std.mem.indexOf(u8, xml_text, "<options>") == null);
        try testing.expectEqual(aliases, std.mem.count(u8, xml_text, "<usage>"));
        const tail = try std.fmt.allocPrint(
            a,
            "</usages>\n  <description>{s}</description>\n</command>\n",
            .{c.about},
        );
        defer a.free(tail);
        try testing.expect(std.mem.endsWith(u8, xml_text, tail));

        const md_text = try command(a, .md, .short, c);
        defer a.free(md_text);
        try testing.expect(std.mem.indexOf(u8, md_text, "### Options") == null);
        try testing.expect(std.mem.indexOf(u8, md_text, "### Arguments") == null);
        // It ends on the alias list, which is empty for a command with none.
        try testing.expect(std.mem.endsWith(u8, md_text, if (aliases == 0)
            "### Usage\n\n"
        else
            "* `info`\n"));
    }
}

test "--short reaches every command of the application, in all three shapes" {
    const a = testing.allocator;
    const scripts = [_]Script{.{ .name = "mytask", .description = "does a thing", .aliases = &.{"mt"} }};

    const json_text = try application(a, .json, .short, "ppkg", "1.2.3", &scripts);
    defer a.free(json_text);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, json_text, .{});
    defer parsed.deinit();
    const commands = parsed.value.object.get("commands").?.array;
    try testing.expectEqual(help.commands.len + 1, commands.items.len);
    for (commands.items) |c| try testing.expectEqual(@as(usize, 4), c.object.count());
    // The namespace is untouched by `--short`: it never carried a definition.
    try testing.expect(parsed.value.object.get("namespaces") != null);

    const xml_text = try application(a, .xml, .short, "ppkg", "1.2.3", &scripts);
    defer a.free(xml_text);
    try testing.expectEqual(@as(usize, 0), std.mem.count(u8, xml_text, "<option name="));
    try testing.expectEqual(help.commands.len + 1, std.mem.count(u8, xml_text, "    <command id="));

    const md_text = try application(a, .md, .short, "ppkg", "1.2.3", &scripts);
    defer a.free(md_text);
    try testing.expectEqual(@as(usize, 0), std.mem.count(u8, md_text, "\n#### `"));
    try testing.expectEqual(help.commands.len + 1, std.mem.count(u8, md_text, "\n### Usage\n\n"));
}
