//! The dependency walk behind `why`, `prohibits` and `show --tree`.
//!
//! Composer answers all three from `InstalledRepository::getDependents`, and
//! `--tree` is not a second traversal — `BaseDependencyCommand` sets
//! `$recursive = $renderTree || $input->getOption('recursive')`, so the tree and
//! the recursive table are two renderings of ONE result. They are here for the
//! same reason: two walkers would be two chances to disagree about which edges
//! exist, and the edge set is the whole answer.
//!
//! `show --tree` is a different question and has its own walker below. It
//! descends a package's `require` graph from each ROOT requirement, showing the
//! declared CONSTRAINT at each edge, where `why` ascends from a needle to the
//! packages that require it, showing the link that was followed.
//!
//! ## What the walk is, precisely
//!
//! Composer's recursion guard is the CHAIN, not a visited set: `$packagesInTree`
//! carries the names from the needle down to the current node, and a link whose
//! other end is already in that chain yields a node with `children = false` —
//! rendered as `(circular dependency aborted here)`. A global visited set would
//! be a different (smaller) tree: the same package reached by two independent
//! paths appears under BOTH, which is the point of the view.
//!
//! Nothing here prints. The renderers take the result and are told which sink
//! to use by the caller, per `report`.

const std = @import("std");

const manifest = @import("manifest.zig");
const constraint = @import("constraint.zig");
const phpjson = @import("phpjson.zig");
const prompt = @import("report.zig");

/// What kind of declaration produced an edge. Composer prints this through
/// `Link::getDescription()`, and it is in the JSON and the table as well as the
/// tree, so it is data rather than wording.
pub const LinkKind = enum {
    requires,
    requires_dev,
    replaces,
    conflicts,
    /// Composer's `TYPE_DOES_NOT_REQUIRE`, which it synthesises for the root
    /// when a conflict is explained by what the root did NOT ask for.
    does_not_require,

    pub fn description(self: LinkKind) []const u8 {
        return switch (self) {
            .requires => "requires",
            .requires_dev => "requires (for development)",
            .replaces => "replaces",
            .conflicts => "conflicts",
            .does_not_require => "does not require",
        };
    }
};

pub const Link = struct {
    kind: LinkKind,
    /// The package that DECLARED the link.
    source: []const u8,
    /// What it points at.
    target: []const u8,
    /// As written in the manifest, not normalised: Composer prints
    /// `getPrettyConstraint()`.
    constraint: []const u8,

    /// Composer de-duplicates table rows on `(string) $link`, which is
    /// `"<source> <description> <target> (<constraint>)"`. Two different
    /// declarations that stringify the same really are the same row.
    pub fn id(self: Link, allocator: std.mem.Allocator) ![]const u8 {
        return std.fmt.allocPrint(allocator, "{s} {s} {s} ({s})", .{
            self.source, self.kind.description(), self.target, self.constraint,
        });
    }
};

/// One package as the walk sees it: the installed set plus the root project,
/// which Composer adds through `RootPackageRepository` and which is therefore a
/// dependent like any other. Leaving it out is why `ppkg why acme/a` used to
/// answer "nothing" about a package the project requires by name.
pub const Party = struct {
    name: []const u8,
    /// Empty for the root: Composer compares against
    /// `RootPackage::DEFAULT_PRETTY_VERSION` and prints `-` in the table and
    /// nothing in the tree.
    version: []const u8,
    description: []const u8 = "",
    is_root: bool = false,
    requires: []const manifest.Dep = &.{},
    /// The root's `require-dev`. Only the root contributes these to the walk —
    /// `getDependents` adds `getDevRequires()` under
    /// `instanceof RootPackageInterface`.
    requires_dev: []const manifest.Dep = &.{},
    replaces: []const manifest.Dep = &.{},
    provides: []const manifest.Dep = &.{},
    conflicts: []const manifest.Dep = &.{},
};

/// A node of the answer: who, by which link, and what hangs under it.
pub const Node = struct {
    party: Party,
    link: Link,
    /// `null` is Composer's `false` — the walk stopped because this name is
    /// already in the chain above. An empty slice means "recursion was not
    /// asked for", which renders without the circular note.
    children: ?[]const Node,
};

/// Composer's `getDependents`, with its arguments in the same roles.
///
/// `needles` grows during the walk exactly as Composer's does: a matched
/// `replaces` link adds its target, so a package that replaces another is found
/// through both names.
pub fn dependents(
    allocator: std.mem.Allocator,
    parties: []const Party,
    needles_in: []const []const u8,
    /// `why`/`prohibits`'s version argument, already parsed. Null for `*`.
    want: ?constraint.Constraint,
    inverted: bool,
    recurse: bool,
    /// The names from the original needle down to here.
    chain_in: []const []const u8,
) ![]const Node {
    var out: std.ArrayList(Node) = .empty;
    var needles: std.ArrayList([]const u8) = .empty;
    for (needles_in) |n| try needles.append(allocator, n);

    for (parties) |party| {
        var chain: std.ArrayList([]const u8) = .empty;
        for (chain_in) |c| try chain.append(allocator, c);

        // `!$invert`: a `replaces` whose SOURCE is the needle is an edge too.
        // Composer merges `getReplaces()` into `$links` here, and separately
        // walks them to match on the source — the second is what produces the
        // `replaces` rows, so both are needed.
        if (!inverted) {
            for (party.replaces) |dep| {
                for (needles.items) |needle| {
                    if (!eqName(party.name, needle)) continue;
                    const link: Link = .{
                        .kind = .replaces,
                        .source = party.name,
                        .target = dep.name,
                        .constraint = dep.constraint,
                    };
                    if (want) |c| {
                        if (!linkMatches(allocator, dep.constraint, c, false)) continue;
                    }
                    if (containsName(chain.items, dep.name)) {
                        try out.append(allocator, .{ .party = party, .link = link, .children = null });
                        continue;
                    }
                    try chain.append(allocator, dep.name);
                    const kids = if (recurse)
                        try dependents(allocator, parties, &.{dep.name}, null, false, true, chain.items)
                    else
                        &[_]Node{};
                    try out.append(allocator, .{ .party = party, .link = link, .children = kids });
                    try needles.append(allocator, dep.name);
                }
            }
        }

        // `$links = $package->getRequires();` then, for the non-inverted walk,
        // `$links += $package->getReplaces();` — PHP's array union, keyed by
        // TARGET NAME, so a require keeps its slot and a replace only adds a
        // name the requires do not already carry. The root then adds its
        // `require-dev`, which is why a root dev requirement is an ordinary
        // edge carrying a different description rather than a separate pass.
        //
        // The merged replaces matter for more than completeness. The block
        // above appends a matched replace's TARGET to `needles`, and this loop
        // reads that grown list — so a package that replaces something is
        // matched a SECOND time here, through the name it just added, and
        // recursed into a third time. Composer renders all three, nested under
        // one another and ending in "(circular dependency aborted here)". It
        // reads like a quirk and it is one, but the edge set is the whole
        // answer: dropping those nodes makes `why --tree` differ from Composer
        // on any tree containing a `replace`. MEASURED 2026-12-24 on a fixture
        // whose `acme/prov` replaces `acme/legacy-c`.
        var links: std.ArrayList(Link) = .empty;
        for (party.requires) |dep| try links.append(allocator, .{
            .kind = .requires,
            .source = party.name,
            .target = dep.name,
            .constraint = dep.constraint,
        });
        if (!inverted) {
            for (party.replaces) |dep| {
                var already = false;
                for (links.items) |l| {
                    if (eqName(l.target, dep.name)) already = true;
                }
                if (already) continue;
                try links.append(allocator, .{
                    .kind = .replaces,
                    .source = party.name,
                    .target = dep.name,
                    .constraint = dep.constraint,
                });
            }
        }
        if (party.is_root) {
            for (party.requires_dev) |dep| try links.append(allocator, .{
                .kind = .requires_dev,
                .source = party.name,
                .target = dep.name,
                .constraint = dep.constraint,
            });
        }

        for (links.items) |link| {
            for (needles.items) |needle| {
                if (!eqName(link.target, needle)) continue;
                // `matches($constraint) === !$invert`: `why` keeps the links a
                // version SATISFIES, `prohibits` keeps the ones it does not.
                // One expression, and reading it as two cases is how the
                // inverted command ends up answering the other question.
                if (want) |c| {
                    if (!linkMatches(allocator, link.constraint, c, inverted)) continue;
                }
                if (containsName(chain.items, link.source)) {
                    try out.append(allocator, .{ .party = party, .link = link, .children = null });
                    continue;
                }
                try chain.append(allocator, link.source);
                const kids = if (recurse)
                    try dependents(allocator, parties, &.{link.source}, null, false, true, chain.items)
                else
                    &[_]Node{};
                try out.append(allocator, .{ .party = party, .link = link, .children = kids });
            }
        }

        // `conflict` is reported only for the inverted command, and only for a
        // conflict that this version would actually trip.
        if (inverted and containsAny(needles.items, party.name)) {
            for (party.conflicts) |dep| {
                for (parties) |other| {
                    if (!eqName(other.name, dep.name)) continue;
                    const c = constraint.parse(allocator, dep.constraint) catch continue;
                    if (c.accepts(other.version) != inverted) continue;
                    try out.append(allocator, .{
                        .party = party,
                        .link = .{
                            .kind = .conflicts,
                            .source = party.name,
                            .target = dep.name,
                            .constraint = dep.constraint,
                        },
                        .children = null,
                    });
                }
            }
        }
        for (party.conflicts) |dep| {
            if (!containsAny(needles.items, dep.name)) continue;
            for (parties) |other| {
                if (!eqName(other.name, dep.name)) continue;
                const c = constraint.parse(allocator, dep.constraint) catch continue;
                if (c.accepts(other.version) != inverted) continue;
                try out.append(allocator, .{
                    .party = party,
                    .link = .{
                        .kind = .conflicts,
                        .source = party.name,
                        .target = dep.name,
                        .constraint = dep.constraint,
                    },
                    .children = null,
                });
            }
        }
    }
    return out.toOwnedSlice(allocator);
}

/// `$link->getConstraint()->matches($constraint) === !$invert`.
///
/// This is CONSTRAINT-against-CONSTRAINT — `Constraint::matches($provider)` —
/// not a version tested against a constraint, and Composer's own corpus has
/// `matches` and `haveIntersections` disagreeing on pairs, so the two are not
/// interchangeable. `constraint.constraintMatches` is the port of the one
/// Composer calls here.
///
/// An unparseable link constraint is treated as NOT matching, which drops the
/// edge rather than inventing one: a manifest this tool cannot read is not
/// evidence about what blocks a version.
fn linkMatches(
    allocator: std.mem.Allocator,
    link_constraint: []const u8,
    want: constraint.Constraint,
    inverted: bool,
) bool {
    const parsed = constraint.parse(allocator, link_constraint) catch return false;
    const hit = constraint.constraintMatches(allocator, parsed, want) catch return false;
    return hit == !inverted;
}

fn eqName(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

fn containsName(list: []const []const u8, name: []const u8) bool {
    for (list) |n| if (eqName(n, name)) return true;
    return false;
}

fn containsAny(needles: []const []const u8, name: []const u8) bool {
    return containsName(needles, name);
}

// ── rendering ────────────────────────────────────────────────────────────────

/// Composer's `writeTreeLine` when the output is NOT decorated: `├`/`└`/`──`/`│`
/// become `|-`/`` `- ``/`-`/`|`. That is the form every pipe, capture and CI log
/// sees from Composer, and this package's `report` deliberately cannot ask the
/// terminal whether it is a terminal, so it is the form always emitted here.
/// Declared in the README.
const branch_mid = "|--";
const branch_last = "`--";
const trunk = "|  ";
const gap = "   ";

/// `--tree`: one line per edge, deepest last, with the chain drawn in the
/// prefix. The header line (`<needle> <version> <description>`) is the caller's,
/// because `why` and `prohibits` take it from different places.
pub fn printTree(
    allocator: std.mem.Allocator,
    nodes: []const Node,
    prefix: []const u8,
) !void {
    for (nodes, 0..) |node, i| {
        const is_last = i + 1 == nodes.len;
        const version_text = if (node.party.is_root) "" else node.party.version;

        var line: std.ArrayList(u8) = .empty;
        try line.appendSlice(allocator, prefix);
        try line.appendSlice(allocator, if (is_last) branch_last else branch_mid);
        try line.appendSlice(allocator, node.party.name);
        if (version_text.len > 0) {
            try line.append(allocator, ' ');
            try line.appendSlice(allocator, version_text);
        }
        try line.print(allocator, " ({s} {s} {s})", .{
            node.link.kind.description(), node.link.target, node.link.constraint,
        });
        if (node.children == null) {
            try line.appendSlice(allocator, " (circular dependency aborted here)");
        }
        prompt.raw(line.items);

        if (node.children) |kids| {
            if (kids.len == 0) continue;
            const deeper = try std.mem.concat(allocator, u8, &.{ prefix, if (is_last) gap else trunk });
            try printTree(allocator, kids, deeper);
        }
    }
}

/// `--recursive` without `--tree`: Composer's `printTable`, which is a
/// level-by-level walk that PREPENDS each level's rows, so the needle's direct
/// requirers end up at the bottom and the root at the top. Rows are
/// de-duplicated across the whole table on the link's string form.
pub fn printTable(allocator: std.mem.Allocator, nodes: []const Node) !void {
    var table: std.ArrayList([4][]const u8) = .empty;
    var seen: std.ArrayList([]const u8) = .empty;
    var level: []const Node = nodes;

    while (level.len > 0) {
        var queue: std.ArrayList(Node) = .empty;
        var rows: std.ArrayList([4][]const u8) = .empty;
        for (level) |node| {
            const unique = try node.link.id(allocator);
            if (containsExact(seen.items, unique)) continue;
            try seen.append(allocator, unique);
            try rows.append(allocator, .{
                node.party.name,
                if (node.party.is_root) "-" else node.party.version,
                node.link.kind.description(),
                try std.fmt.allocPrint(allocator, "{s} ({s})", .{ node.link.target, node.link.constraint }),
            });
            if (node.children) |kids| try queue.appendSlice(allocator, kids);
        }
        // Prepended, not appended: `$table = array_merge($rows, $table)`.
        var merged: std.ArrayList([4][]const u8) = .empty;
        try merged.appendSlice(allocator, rows.items);
        try merged.appendSlice(allocator, table.items);
        table = merged;
        level = try queue.toOwnedSlice(allocator);
    }

    var widths = [_]usize{ 0, 0, 0, 0 };
    for (table.items) |row| {
        for (row, 0..) |cell, i| widths[i] = @max(widths[i], cell.len);
    }
    for (table.items) |row| {
        var line: std.ArrayList(u8) = .empty;
        for (row, 0..) |cell, i| {
            try line.appendSlice(allocator, cell);
            // EVERY column is padded to its width plus one, the last included
            // — so Composer's rows carry trailing spaces, and a row that does
            // not is a byte-level difference. MEASURED: `composer why acme/c`
            // emits `acme/b 1.0.0 requires acme/c (^1.0) `, trailing space and
            // all.
            for (0..widths[i] - cell.len + 1) |_| try line.append(allocator, ' ');
        }
        prompt.raw(line.items);
    }
}

fn containsExact(list: []const []const u8, text: []const u8) bool {
    for (list) |n| if (std.mem.eql(u8, n, text)) return true;
    return false;
}

// ---------------------------------------------------------------------------
// `show --tree` — the same shape read the other way round
// ---------------------------------------------------------------------------

/// One node of `show --tree`.
///
/// Composer builds this as a nested PHP array in `generatePackageTree` /
/// `addTree` and renders it in `displayPackageTree` / `displayTree`, so the
/// JSON form IS the intermediate structure — which is why `version` means two
/// different things depending on depth, and why `description` appears only at
/// the top. Reproducing the structure reproduces both renderings at once.
pub const TreeNode = struct {
    name: []const u8,
    /// The tree's own package carries its pretty VERSION; every node below it
    /// carries the pretty CONSTRAINT its parent asked for. Composer writes the
    /// same key for both.
    version: []const u8,
    /// The tree's own package carries a description; a node below it never
    /// does. `is_tree_root` is what says which, because the VALUE may be null
    /// on a root too: `generatePackageTree` writes
    /// `'description' => $package->getDescription()` unconditionally, and that
    /// is `null` for a package whose manifest has no `description`.
    ///
    /// The difference is visible in both renderings. MEASURED 2026-12-24 on a
    /// package with no description: the text line is `acme/nodesc 1.0.0` with
    /// NOTHING after the version — `isset($package['description'])` is false
    /// for null, so `displayPackageTree` takes its `$io->write('')` branch and
    /// the separating space is never written — and the JSON says
    /// `"description": null`. A description of `""` is a different package:
    /// `isset` is true, so the line ends in a space and the JSON says `""`.
    description: ?[]const u8 = null,
    is_tree_root: bool = false,
    /// What is installed under this name, through a `provide` or `replace` as
    /// well as its own. Absent when nothing answers to it — a platform package
    /// among them, because `show` builds its repository WITHOUT the platform
    /// repo (`[$rootRepo, $localRepo]`), so `php` has no installed version
    /// here even though `show --platform` would list one. MEASURED 2026-12-24:
    /// `composer show --tree --format json` on a project requiring `psr/log`
    /// emits php's node with no `installed` key.
    installed: ?[]const u8 = null,
    requires: []const TreeNode = &.{},
    /// Composer decides this at render time, from the same chain `addTree`
    /// guards the recursion with, so it is exactly "an ancestor already has
    /// this name" — and never true at the first level, which is rendered by
    /// `displayPackageTree` and has no check.
    circular: bool = false,
};

/// The tree rooted at one installed package. `parties` is the installed set
/// only: `show` does not put the root project or the platform repo in it.
/// `description` is the package's own, or null when its manifest has none —
/// which the caller must tell apart, because `Party.description` cannot.
pub fn packageTree(
    allocator: std.mem.Allocator,
    parties: []const Party,
    pkg: Party,
    description: ?[]const u8,
) !TreeNode {
    const chain = [_][]const u8{pkg.name};
    return .{
        .name = pkg.name,
        .version = pkg.version,
        .description = description,
        .is_tree_root = true,
        .requires = try treeChildren(allocator, parties, pkg.requires, &chain, true),
    };
}

fn lessDepName(_: void, a: manifest.Dep, b: manifest.Dep) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

/// One level of `addTree`. `chain` holds the names from the tree's own package
/// down to the parent of `deps`, inclusive.
fn treeChildren(
    allocator: std.mem.Allocator,
    parties: []const Party,
    deps: []const manifest.Dep,
    chain: []const []const u8,
    first_level: bool,
) ![]const TreeNode {
    // `ksort($requires)` — by the require's NAME, which is the array key, and
    // not by the order the manifest wrote them in.
    const sorted = try allocator.dupe(manifest.Dep, deps);
    std.mem.sort(manifest.Dep, sorted, {}, lessDepName);

    var out: std.ArrayList(TreeNode) = .empty;
    for (sorted) |dep| {
        var node: TreeNode = .{ .name = dep.name, .version = dep.constraint };
        const provider = answersTo(parties, dep.name);
        if (provider) |p| node.installed = p.version;

        const seen = containsName(chain, dep.name);
        node.circular = !first_level and seen;
        // `generatePackageTree` recurses unconditionally; only `addTree`
        // carries the `!in_array(...)` guard. The difference shows only on a
        // package that requires ITSELF, which Composer walks one level into.
        if (first_level or !seen) {
            const next = try allocator.alloc([]const u8, chain.len + 1);
            @memcpy(next[0..chain.len], chain);
            next[chain.len] = dep.name;
            if (provider) |p| node.requires = try treeChildren(allocator, parties, p.requires, next, false);
        }
        try out.append(allocator, node);
    }
    return out.toOwnedSlice(allocator);
}

/// `InstalledRepository::findPackagesWithReplacersAndProviders`, first match:
/// its own name, then anything standing in for it.
fn answersTo(parties: []const Party, name: []const u8) ?Party {
    for (parties) |p| if (std.ascii.eqlIgnoreCase(p.name, name)) return p;
    for (parties) |p| {
        for (p.provides) |d| if (std.ascii.eqlIgnoreCase(d.name, name)) return p;
        for (p.replaces) |d| if (std.ascii.eqlIgnoreCase(d.name, name)) return p;
    }
    return null;
}

/// `displayPackageTree` — the tree's own package on one line, then its
/// requires, each with the subtree below it.
pub fn printPackageTree(allocator: std.mem.Allocator, trees: []const TreeNode) !void {
    for (trees) |tree| {
        // `write(name, false)`, `write(' '.version, false)`, `write(' '.desc)`
        // — three writes, one line, and the description's own first line only.
        // A package with no description still gets its separating space, so
        // the line ends in one.
        if (tree.description) |desc| {
            prompt.raw(try std.fmt.allocPrint(allocator, "{s} {s} {s}", .{
                tree.name,
                tree.version,
                firstLine(desc),
            }));
        } else {
            // `$io->write('')` — the third write contributes nothing, not even
            // the space that would have preceded a description.
            prompt.raw(try std.fmt.allocPrint(allocator, "{s} {s}", .{ tree.name, tree.version }));
        }
        for (tree.requires, 0..) |child, i| {
            const last = i + 1 == tree.requires.len;
            try printTreeNode(allocator, child, "", last);
        }
    }
}

/// One node and everything under it. `prefix` is what stands before this
/// node's own branch glyph.
fn printTreeNode(
    allocator: std.mem.Allocator,
    node: TreeNode,
    prefix: []const u8,
    last: bool,
) !void {
    var line: std.ArrayList(u8) = .empty;
    try line.appendSlice(allocator, prefix);
    try line.appendSlice(allocator, if (last) branch_last else branch_mid);
    try line.appendSlice(allocator, node.name);
    try line.append(allocator, ' ');
    try line.appendSlice(allocator, node.version);
    // `rtrim(sprintf('%s──%s %s %s', …))` — the warning is a fourth field, so
    // a node without one loses the space that would have preceded it.
    if (node.circular) try line.appendSlice(allocator, " (circular dependency aborted here)");
    prompt.raw(try line.toOwnedSlice(allocator));

    const deeper = try std.fmt.allocPrint(allocator, "{s}{s}", .{ prefix, if (last) gap else trunk });
    for (node.requires, 0..) |child, i| {
        try printTreeNode(allocator, child, deeper, i + 1 == node.requires.len);
    }
}

/// A description's first line: `strtok($description, "\r\n")`.
fn firstLine(text: []const u8) []const u8 {
    const cut = std.mem.indexOfAny(u8, text, "\r\n") orelse return text;
    return text[0..cut];
}

/// `JsonFile::encode(['installed' => $arrayTree])` — the nested array exactly
/// as it was built, keys in insertion order.
pub fn treeJson(allocator: std.mem.Allocator, trees: []const TreeNode) !std.json.Value {
    var items: std.ArrayList(std.json.Value) = .empty;
    for (trees) |t| try items.append(allocator, try treeNodeJson(allocator, t));
    var root: std.json.ObjectMap = .empty;
    try root.put(allocator, "installed", .{ .array = .fromOwnedSlice(allocator, try items.toOwnedSlice(allocator)) });
    return .{ .object = root };
}

fn treeNodeJson(allocator: std.mem.Allocator, node: TreeNode) !std.json.Value {
    var o: std.json.ObjectMap = .empty;
    try o.put(allocator, "name", .{ .string = node.name });
    try o.put(allocator, "version", .{ .string = node.version });
    if (node.is_tree_root) {
        try o.put(allocator, "description", if (node.description) |d| .{ .string = d } else .null);
    }
    if (node.installed) |v| try o.put(allocator, "installed", .{ .string = v });
    if (node.requires.len > 0) {
        var kids: std.ArrayList(std.json.Value) = .empty;
        for (node.requires) |c| try kids.append(allocator, try treeNodeJson(allocator, c));
        try o.put(allocator, "requires", .{ .array = .fromOwnedSlice(allocator, try kids.toOwnedSlice(allocator)) });
    }
    return .{ .object = o };
}

// ---------------------------------------------------------------------------
// tests
// ---------------------------------------------------------------------------

/// Captures `raw` lines so a renderer can be asserted on byte for byte.
var captured: std.ArrayList([]const u8) = .empty;
var capture_allocator: ?std.mem.Allocator = null;

fn captureRaw(line: []const u8) void {
    const a = capture_allocator orelse return;
    const copy = a.dupe(u8, line) catch return;
    captured.append(a, copy) catch {};
}

fn startCapture(a: std.mem.Allocator) void {
    captured = .empty;
    capture_allocator = a;
    prompt.use(.{ .raw = captureRaw });
}

fn stopCapture() void {
    prompt.silence();
    capture_allocator = null;
}

fn joined(a: std.mem.Allocator) ![]const u8 {
    return std.mem.join(a, "\n", captured.items);
}

fn need(name: []const u8, c: []const u8) manifest.Dep {
    return .{ .name = name, .constraint = c };
}

test "a dependents walk guards on the CHAIN, so a cycle ends in one aborted node" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // acme/one requires acme/two, acme/two requires acme/one — a real cycle.
    const parties = [_]Party{
        .{ .name = "acme/app", .version = "", .is_root = true, .requires = &.{need("acme/one", "^1.0")} },
        .{ .name = "acme/one", .version = "1.0.0", .requires = &.{need("acme/two", "^1.0")} },
        .{ .name = "acme/two", .version = "1.0.0", .requires = &.{need("acme/one", "^1.0")} },
    };

    const nodes = try dependents(a, &parties, &.{"acme/one"}, null, false, true, &.{"acme/one"});
    startCapture(a);
    defer stopCapture();
    try printTree(a, nodes, "");

    // The root comes first because the walk reads the parties in order and
    // Composer puts its `RootPackageRepository` first in the list. Under
    // `acme/two` the walk reaches `acme/one` again, whose own dependent
    // `acme/two` is already in the chain, so it renders without descending.
    try std.testing.expectEqualStrings(
        \\|--acme/app (requires acme/one ^1.0)
        \\`--acme/two 1.0.0 (requires acme/one ^1.0)
        \\   `--acme/one 1.0.0 (requires acme/two ^1.0) (circular dependency aborted here)
    , try joined(a));
}

test "a dependents table prepends each level and pads every column, the last included" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const parties = [_]Party{
        .{ .name = "acme/app", .version = "", .is_root = true, .requires = &.{need("acme/b", "^1.0")} },
        .{ .name = "acme/b", .version = "1.0.0", .requires = &.{need("acme/c", "^1.0")} },
        .{ .name = "acme/c", .version = "1.0.0" },
    };

    const nodes = try dependents(a, &parties, &.{"acme/c"}, null, false, true, &.{"acme/c"});
    startCapture(a);
    defer stopCapture();
    try printTable(a, nodes);

    // The root's row comes FIRST even though the walk reached it second:
    // `$table = array_merge($rows, $table)` puts each deeper level on top.
    // Every column is padded to its width plus one, so each row ends in a
    // space — MEASURED, `composer why acme/c` emits exactly this.
    try std.testing.expectEqualStrings(
        "acme/app -     requires acme/b (^1.0) \n" ++
            "acme/b   1.0.0 requires acme/c (^1.0) ",
        try joined(a),
    );
}

test "a package tree ksorts each level and marks a repeat in the chain" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const parties = [_]Party{
        // Declared out of order on purpose: `ksort($requires)` decides.
        .{ .name = "acme/top", .version = "1.0.0", .description = "top", .requires = &.{ need("acme/z", "^1.0"), need("acme/mid", "^1.0") } },
        .{ .name = "acme/mid", .version = "1.0.0", .requires = &.{need("acme/top", "^1.0")} },
        .{ .name = "acme/z", .version = "1.0.0" },
    };

    const tree = try packageTree(a, &parties, parties[0], "top");
    startCapture(a);
    defer stopCapture();
    try printPackageTree(a, &.{tree});

    try std.testing.expectEqualStrings(
        \\acme/top 1.0.0 top
        \\|--acme/mid ^1.0
        \\|  `--acme/top ^1.0 (circular dependency aborted here)
        \\`--acme/z ^1.0
    , try joined(a));
}

test "a tree root with no description writes neither the space nor the field" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const parties = [_]Party{.{ .name = "acme/bare", .version = "1.0.0" }};
    const tree = try packageTree(a, &parties, parties[0], null);

    startCapture(a);
    defer stopCapture();
    try printPackageTree(a, &.{tree});
    // No trailing space: `isset($package['description'])` is false for null,
    // so `displayPackageTree` takes its `$io->write('')` branch.
    try std.testing.expectEqualStrings("acme/bare 1.0.0", try joined(a));

    // And the JSON keeps the key, with a null value.
    const doc = try treeJson(a, &.{tree});
    var out: std.ArrayList(u8) = .empty;
    try phpjson.encode(a, &out, doc, .{ .escape_slashes = false, .escape_unicode = false, .pretty = false });
    try std.testing.expectEqualStrings(
        "{\"installed\":[{\"name\":\"acme/bare\",\"version\":\"1.0.0\",\"description\":null}]}",
        out.items,
    );
}

test "a tree child carries its constraint, and its installed version only in JSON" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const parties = [_]Party{
        .{ .name = "acme/one", .version = "1.0.0", .description = "one", .requires = &.{ need("acme/two", "^1.0"), need("php", ">=8.1") } },
        .{ .name = "acme/two", .version = "2.3.4" },
    };
    const tree = try packageTree(a, &parties, parties[0], "one");

    const doc = try treeJson(a, &.{tree});
    var out: std.ArrayList(u8) = .empty;
    try phpjson.encode(a, &out, doc, .{ .escape_slashes = false, .escape_unicode = false, .pretty = false });
    // `php` gets no `installed` key: `show` builds its repository without the
    // platform repo, so nothing there answers to the name.
    try std.testing.expectEqualStrings(
        "{\"installed\":[{\"name\":\"acme/one\",\"version\":\"1.0.0\",\"description\":\"one\"," ++
            "\"requires\":[{\"name\":\"acme/two\",\"version\":\"^1.0\",\"installed\":\"2.3.4\"}," ++
            "{\"name\":\"php\",\"version\":\">=8.1\"}]}]}",
        out.items,
    );
}
