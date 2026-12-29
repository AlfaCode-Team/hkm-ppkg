//! `ppkg validate` — Composer's own manifest checks, sentence for sentence.
//!
//! Composer answers `validate` in three buckets, and each moves the exit code
//! differently, so all three are kept apart here:
//!
//! ```
//! errors         → exit 2            ValidatingArrayLoader's refusals
//! publish errors → exit 2            what only the STRICT schema requires
//! warnings       → exit 1 under --strict, else 0
//! ```
//!
//! Above the buckets sits a fourth answer that is not one: Composer never
//! reaches its report when something it reads the manifest WITH throws. A bad
//! URL, an unparseable constraint, a self-require or a malformed link key is a
//! `RuntimeException` out of `Factory`, `RootPackageLoader` or `ArrayLoader`,
//! rendered in a Symfony box, exit **1** — the validator's lists are computed
//! and then discarded unprinted. `Outcome.refused` is that case. Parity for it
//! is claimed on the exit status and on the refusal naming the offending
//! property, never on the box.
//!
//! The rule that decides which answer a fault gets, from
//! `JsonFile::validateSchema` (the strict schema is the lax one plus
//! `additionalProperties: false` and `required: [name, description]`):
//!
//! ```
//! violates the LAX schema   → Factory throws later   → refused, exit 1
//! violates only the STRICT  → publish error          → exit 2
//! ```
//!
//! MEASURED against Composer 2.11.4 on 2026-12-28 over 48 manifests; the
//! recording is `test/parity/validate/RECORDED.txt`.
//!
//! What is NOT checked here is listed in `notes`, printed on every run, because
//! a silent pass would read as "Composer passes too":
//!
//!   * the `version`, `repositories`, `php-ext`, `source`, `dist`, `archive`
//!     and `config` sub-schemas,
//!   * Perforce and other repository-type specifics,
//!   * `php-ext.*` value enumerations.
//!
//! [R12](../docs/COMPOSER-PARITY.md): nothing here prints. It returns sentences
//! and the caller renders them.

const std = @import("std");
const spdx = @import("spdx.zig");
const constraint = @import("constraint.zig");
const manifest = @import("manifest.zig");

/// Composer's two validation flags, as `validate` sets them.
pub const Flags = struct {
    /// `--no-check-version` clears it. Gates ONLY the "version field is
    /// present" warning (`ConfigValidator::CHECK_VERSION`).
    check_version: bool = true,
    /// `--no-check-all` clears it, which passes 0 for the
    /// `ValidatingArrayLoader` flags and so drops the unbound- and
    /// exact-constraint warnings. It does NOT drop the loader's errors.
    check_all: bool = true,
    /// Now, in seconds since the epoch. Only `time` is read against it, to
    /// answer `ValidatingArrayLoader`'s eight-day gate on the licence check.
    /// Null means the clock was not supplied, and then the gate opens — which
    /// is also what Composer does for a manifest with no `time` at all.
    now_seconds: ?i64 = null,
};

/// The three buckets plus ppkg's own notes, each entry a finished sentence.
pub const Report = struct {
    errors: []const []const u8 = &.{},
    publish_errors: []const []const u8 = &.{},
    warnings: []const []const u8 = &.{},
    /// ppkg's own findings. Printed, never counted: a note must not move an
    /// exit code Composer would leave alone.
    notes: []const []const u8 = &.{},
};

pub const Outcome = union(enum) {
    /// Composer throws instead of reporting. The lines are the refusal, in
    /// order; exit 1.
    refused: []const []const u8,
    report: Report,
};

/// The strict schema's `required`, and so the only two publish errors that are
/// about a MISSING property rather than an unknown one.
const required_properties = [_][]const u8{ "name", "description" };

/// The schema's top-level `properties`, in schema order. Anything else is an
/// `additionalProperties` publish error under the strict schema.
const known_properties = [_][]const u8{
    "name",         "description",          "license",         "type",
    "abandoned",    "version",              "default-branch",  "non-feature-branches",
    "keywords",     "readme",               "time",            "authors",
    "homepage",     "support",              "funding",         "source",
    "dist",         "_comment",             "require",         "require-dev",
    "replace",      "conflict",             "provide",         "suggest",
    "repositories", "minimum-stability",    "prefer-stable",   "autoload",
    "autoload-dev", "target-dir",           "include-path",    "bin",
    "archive",      "php-ext",              "config",          "extra",
    "scripts",      "scripts-descriptions", "scripts-aliases",
};

/// `BasePackage::$supportedLinkTypes`, in the order Composer iterates them.
const link_types = [_][]const u8{ "require", "conflict", "provide", "replace", "require-dev" };

/// The schema's `name` pattern, quoted in the refusal verbatim.
const name_pattern = "^[a-z0-9]([_.-]?[a-z0-9]+)*/[a-z0-9](([_.]|-{1,2})?[a-z0-9]+)*$";

/// `minimum-stability`'s enumeration, json-encoded as json-schema prints it.
const stability_enum = "[\"dev\",\"alpha\",\"beta\",\"rc\",\"RC\",\"stable\"]";

/// `BasePackage::STABILITIES` keys, as ValidatingArrayLoader lists them.
const stability_keys = "stable, RC, beta, alpha, dev";

/// `support`'s URL-formatted keys.
const support_uri_keys = [_][]const u8{
    "issues", "forum", "wiki", "irc", "chat", "source", "docs", "rss", "security",
};

/// `autoload`'s permitted section names, in the order the error message lists.
const autoload_types = [_][]const u8{ "psr-0", "psr-4", "classmap", "files", "exclude-from-classmap" };

/// `ValidatingArrayLoader::hasPackageNamingError`'s reserved names, in order.
const reserved_names = [_][]const u8{
    "nul",  "con",  "prn",  "aux",  "com1", "com2", "com3", "com4", "com5",
    "com6", "com7", "com8", "com9", "lpt1", "lpt2", "lpt3", "lpt4", "lpt5",
    "lpt6", "lpt7", "lpt8", "lpt9",
};

const Builder = struct {
    a: std.mem.Allocator,
    errors: std.ArrayList([]const u8) = .empty,
    publish: std.ArrayList([]const u8) = .empty,
    warnings: std.ArrayList([]const u8) = .empty,
    notes: std.ArrayList([]const u8) = .empty,
    /// Lax-schema violations, collected so the refusal can name all of them.
    schema: std.ArrayList([]const u8) = .empty,
    now_seconds: ?i64 = null,

    fn err(self: *Builder, comptime f: []const u8, args: anytype) !void {
        try self.errors.append(self.a, try std.fmt.allocPrint(self.a, f, args));
    }
    fn publishErr(self: *Builder, comptime f: []const u8, args: anytype) !void {
        try self.publish.append(self.a, try std.fmt.allocPrint(self.a, f, args));
    }
    fn warn(self: *Builder, comptime f: []const u8, args: anytype) !void {
        try self.warnings.append(self.a, try std.fmt.allocPrint(self.a, f, args));
    }
    fn note(self: *Builder, comptime f: []const u8, args: anytype) !void {
        try self.notes.append(self.a, try std.fmt.allocPrint(self.a, f, args));
    }
    /// A schema violation at `path`. json-schema renders these as
    /// `property : message`, with the whole message `ucfirst`ed — which is why
    /// every message here already starts with a capital.
    fn bad(self: *Builder, path: []const u8, comptime f: []const u8, args: anytype) !void {
        const msg = try std.fmt.allocPrint(self.a, f, args);
        try self.schema.append(self.a, try std.fmt.allocPrint(self.a, "{s} : {s}", .{ path, msg }));
    }
};

/// Check one manifest source. `label` is the file as Composer would print it
/// (`./composer.json`, or whatever `$COMPOSER`/the file argument says), because
/// it appears inside two of the sentences.
pub fn check(
    a: std.mem.Allocator,
    source: []const u8,
    label: []const u8,
    flags: Flags,
) !Outcome {
    var b: Builder = .{ .a = a, .now_seconds = flags.now_seconds };

    // `use_last`, because PHP's `json_decode` keeps the last of a repeated key
    // and Composer validates the manifest it got. The repetition itself is
    // reported separately, by `duplicateKey` over the raw bytes — Zig's default
    // of refusing the document outright would turn Composer's WARNING into
    // "does not contain valid JSON".
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, source, .{
        .duplicate_field_behavior = .use_last,
    }) catch {
        return .{ .refused = try lines(a, &.{
            try std.fmt.allocPrint(a, "\"{s}\" does not contain valid JSON", .{label}),
        }) };
    };
    if (parsed != .object) {
        return .{ .refused = try lines(a, &.{
            try std.fmt.allocPrint(a, "\"{s}\" does not match the expected JSON schema:", .{label}),
            try std.fmt.allocPrint(a, " - {s} value found, but an object is required", .{foundName(parsed)}),
        }) };
    }
    const root = parsed.object;

    try laxSchema(&b, root);
    if (b.schema.items.len > 0) {
        var out: std.ArrayList([]const u8) = .empty;
        try out.append(a, try std.fmt.allocPrint(a, "\"{s}\" does not match the expected JSON schema:", .{label}));
        for (b.schema.items) |s| try out.append(a, try std.fmt.allocPrint(a, " - {s}", .{s}));
        return .{ .refused = out.items };
    }

    // Three faults that throw out of RootPackageLoader/ArrayLoader once the
    // schema is satisfied. Checked in Composer's order: the self-link throw
    // comes from `extractAliases`' caller, before the naming loop.
    if (try linkRefusal(a, root)) |refusal| return .{ .refused = refusal };

    try strictSchema(&b, root);
    try configValidator(&b, root, source, label, flags);
    try loaderChecks(&b, root, flags);

    return .{ .report = .{
        .errors = b.errors.items,
        .publish_errors = b.publish.items,
        .warnings = b.warnings.items,
        .notes = b.notes.items,
    } };
}

fn lines(a: std.mem.Allocator, items: []const []const u8) ![]const []const u8 {
    return a.dupe([]const u8, items);
}

/// PHP's `gettype`, `ucfirst`ed as `BaseConstraint::addError` does.
fn foundName(v: std.json.Value) []const u8 {
    return switch (v) {
        .null => "NULL",
        .bool => "Boolean",
        .integer, .number_string => "Integer",
        .float => "Double",
        .string => "String",
        .array => "Array",
        .object => "Object",
    };
}

// ---------------------------------------------------------------------------
// The lax schema. A violation here is a REFUSAL, because Composer's Factory
// validates against this same schema after the validator has run and throws.
// ---------------------------------------------------------------------------

fn laxSchema(b: *Builder, root: std.json.ObjectMap) !void {
    if (root.get("name")) |v| {
        if (try wantString(b, "name", v)) {
            if (!matchesName(v.string)) try b.bad("name", "Does not match the regex pattern {s}", .{name_pattern});
        }
    }
    if (root.get("description")) |v| _ = try wantString(b, "description", v);
    if (root.get("readme")) |v| _ = try wantString(b, "readme", v);
    if (root.get("time")) |v| _ = try wantString(b, "time", v);
    if (root.get("target-dir")) |v| _ = try wantString(b, "target-dir", v);

    if (root.get("type")) |v| {
        if (try wantString(b, "type", v)) {
            if (!matchesType(v.string)) try b.bad("type", "Does not match the regex pattern ^[a-z0-9-]+$", .{});
        }
    }

    if (root.get("homepage")) |v| {
        if (try wantString(b, "homepage", v) and !validUri(v.string)) {
            try b.bad("homepage", "Invalid URL format", .{});
        }
    }

    if (root.get("license")) |v| switch (v) {
        .string => {},
        .array => |arr| for (arr.items, 0..) |it, i| {
            if (it != .string) {
                const path = try std.fmt.allocPrint(b.a, "license[{d}]", .{i});
                try b.bad(path, "{s} value found, but a string is required", .{foundName(it)});
            }
        },
        else => try b.bad("license", "{s} value found, but a string or an array is required", .{foundName(v)}),
    };

    if (root.get("keywords")) |v| switch (v) {
        .array => |arr| for (arr.items, 0..) |it, i| {
            if (it != .string) {
                const path = try std.fmt.allocPrint(b.a, "keywords[{d}]", .{i});
                try b.bad(path, "{s} value found, but a string is required", .{foundName(it)});
            }
        },
        else => try b.bad("keywords", "{s} value found, but an array is required", .{foundName(v)}),
    };

    if (root.get("authors")) |v| switch (v) {
        .array => |arr| for (arr.items, 0..) |it, i| {
            const at = try std.fmt.allocPrint(b.a, "authors[{d}]", .{i});
            if (it != .object) {
                try b.bad(at, "{s} value found, but an object is required", .{foundName(it)});
                continue;
            }
            const o = it.object;
            if (o.get("name")) |n| {
                _ = try wantString(b, try std.fmt.allocPrint(b.a, "{s}.name", .{at}), n);
            } else {
                try b.bad(at, "The property name is required", .{});
            }
            if (o.get("email")) |e| {
                const p = try std.fmt.allocPrint(b.a, "{s}.email", .{at});
                if (try wantString(b, p, e) and !validEmail(e.string)) try b.bad(p, "Invalid email", .{});
            }
            if (o.get("homepage")) |h| {
                const p = try std.fmt.allocPrint(b.a, "{s}.homepage", .{at});
                if (try wantString(b, p, h) and !validUri(h.string)) try b.bad(p, "Invalid URL format", .{});
            }
            if (o.get("role")) |r| {
                _ = try wantString(b, try std.fmt.allocPrint(b.a, "{s}.role", .{at}), r);
            }
            for (o.keys()) |k| {
                if (oneOf(k, &.{ "name", "email", "homepage", "role" })) continue;
                try b.bad(at, "The property {s} is not defined and the definition does not allow additional properties", .{k});
            }
        },
        else => try b.bad("authors", "{s} value found, but an array is required", .{foundName(v)}),
    };

    if (root.get("support")) |v| switch (v) {
        .object => |o| {
            if (o.get("email")) |e| {
                if (try wantString(b, "support.email", e) and !validEmail(e.string)) {
                    try b.bad("support.email", "Invalid email", .{});
                }
            }
            for (support_uri_keys) |k| {
                const u = o.get(k) orelse continue;
                const p = try std.fmt.allocPrint(b.a, "support.{s}", .{k});
                if (try wantString(b, p, u) and !validUri(u.string)) try b.bad(p, "Invalid URL format", .{});
            }
        },
        else => try b.bad("support", "{s} value found, but an object is required", .{foundName(v)}),
    };

    if (root.get("funding")) |v| switch (v) {
        .array => |arr| for (arr.items, 0..) |it, i| {
            const at = try std.fmt.allocPrint(b.a, "funding[{d}]", .{i});
            if (it != .object) {
                try b.bad(at, "{s} value found, but an object is required", .{foundName(it)});
                continue;
            }
            if (it.object.get("type")) |t| {
                _ = try wantString(b, try std.fmt.allocPrint(b.a, "{s}.type", .{at}), t);
            }
            if (it.object.get("url")) |u| {
                const p = try std.fmt.allocPrint(b.a, "{s}.url", .{at});
                if (try wantString(b, p, u) and !validUri(u.string)) try b.bad(p, "Invalid URL format", .{});
            }
        },
        else => try b.bad("funding", "{s} value found, but an array is required", .{foundName(v)}),
    };

    for (link_types) |lt| try wantStringMap(b, root, lt);
    try wantStringMap(b, root, "suggest");
    try wantStringMap(b, root, "scripts-descriptions");

    if (root.get("scripts-aliases")) |v| switch (v) {
        .object => |o| {
            for (o.keys(), o.values()) |k, val| {
                if (val == .array) continue;
                const p = try std.fmt.allocPrint(b.a, "scripts-aliases.{s}", .{k});
                try b.bad(p, "{s} value found, but an array is required", .{foundName(val)});
            }
        },
        else => try b.bad("scripts-aliases", "{s} value found, but an object is required", .{foundName(v)}),
    };

    if (root.get("minimum-stability")) |v| {
        if (try wantString(b, "minimum-stability", v)) {
            if (!oneOf(v.string, &.{ "dev", "alpha", "beta", "rc", "RC", "stable" })) {
                try b.bad("minimum-stability", "Does not have a value in the enumeration {s}", .{stability_enum});
            }
        }
    }

    for ([_][]const u8{ "prefer-stable", "default-branch" }) |k| {
        const v = root.get(k) orelse continue;
        if (v != .bool) try b.bad(k, "{s} value found, but a boolean is required", .{foundName(v)});
    }

    if (root.get("abandoned")) |v| switch (v) {
        .bool, .string => {},
        else => try b.bad("abandoned", "{s} value found, but a boolean or a string is required", .{foundName(v)}),
    };

    for ([_][]const u8{ "non-feature-branches", "include-path" }) |k| {
        const v = root.get(k) orelse continue;
        switch (v) {
            .array => |arr| for (arr.items, 0..) |it, i| {
                if (it == .string) continue;
                const p = try std.fmt.allocPrint(b.a, "{s}[{d}]", .{ k, i });
                try b.bad(p, "{s} value found, but a string is required", .{foundName(it)});
            },
            else => try b.bad(k, "{s} value found, but an array is required", .{foundName(v)}),
        }
    }

    if (root.get("bin")) |v| switch (v) {
        .string => {},
        .array => |arr| for (arr.items, 0..) |it, i| {
            if (it == .string) continue;
            const p = try std.fmt.allocPrint(b.a, "bin[{d}]", .{i});
            try b.bad(p, "{s} value found, but a string is required", .{foundName(it)});
        },
        else => try b.bad("bin", "{s} value found, but a string or an array is required", .{foundName(v)}),
    };

    if (root.get("extra")) |v| switch (v) {
        .object, .array => {},
        else => try b.bad("extra", "{s} value found, but an object or an array is required", .{foundName(v)}),
    };

    for ([_][]const u8{ "autoload", "autoload-dev", "archive", "config", "scripts" }) |k| {
        const v = root.get(k) orelse continue;
        if (v != .object) try b.bad(k, "{s} value found, but an object is required", .{foundName(v)});
    }
}

fn wantString(b: *Builder, path: []const u8, v: std.json.Value) !bool {
    if (v == .string) return true;
    try b.bad(path, "{s} value found, but a string is required", .{foundName(v)});
    return false;
}

/// An object whose every value must be a string — every link type, `suggest`
/// and `scripts-descriptions` share that shape.
fn wantStringMap(b: *Builder, root: std.json.ObjectMap, key: []const u8) !void {
    const v = root.get(key) orelse return;
    switch (v) {
        .object => |o| for (o.keys(), o.values()) |k, val| {
            if (val == .string) continue;
            const p = try std.fmt.allocPrint(b.a, "{s}.{s}", .{ key, k });
            try b.bad(p, "{s} value found, but a string is required", .{foundName(val)});
        },
        else => try b.bad(key, "{s} value found, but an object is required", .{foundName(v)}),
    }
}

// ---------------------------------------------------------------------------
// The strict delta: `required` and `additionalProperties: false`. These, and
// ONLY these, are publish errors — Composer's Factory uses the lax schema, so a
// manifest failing only here still loads, and `validate` exits 2 with a report.
// ---------------------------------------------------------------------------

fn strictSchema(b: *Builder, root: std.json.ObjectMap) !void {
    for (required_properties) |k| {
        if (root.get(k) != null) continue;
        try b.publishErr("{s} : The property {s} is required", .{ k, k });
    }
    for (root.keys()) |k| {
        if (oneOf(k, &known_properties)) continue;
        try b.publishErr("The property {s} is not defined and the definition does not allow additional properties", .{k});
    }
}

// ---------------------------------------------------------------------------
// Faults that THROW once the schema is satisfied: `RootPackageLoader` refuses a
// self-link and any link key with a naming error, and `ArrayLoader` refuses an
// unparseable constraint. Each ends the command at exit 1.
// ---------------------------------------------------------------------------

fn linkRefusal(a: std.mem.Allocator, root: std.json.ObjectMap) !?[]const []const u8 {
    const own_name: ?[]const u8 = if (root.get("name")) |n| (if (n == .string) n.string else null) else null;

    // `RootPackageLoader` builds the links first, so an unparseable constraint
    // throws out of `ArrayLoader::parseLink` before the self-link test.
    if (own_name) |name| {
        for (link_types) |lt| {
            const v = root.get(lt) orelse continue;
            if (v != .object) continue;
            for (v.object.keys(), v.object.values()) |target, c| {
                if (c != .string) continue;
                if (std.mem.eql(u8, c.string, "self.version")) continue;
                var arena = std.heap.ArenaAllocator.init(a);
                defer arena.deinit();
                _ = constraint.parse(arena.allocator(), c.string) catch {
                    return try lines(a, &.{try std.fmt.allocPrint(
                        a,
                        "Link constraint in {s} {s} > {s} should be a valid version constraint, got \"{s}\"",
                        .{ name, linkDescription(lt), target, c.string },
                    )});
                };
            }
        }

        for (link_types) |lt| {
            const v = root.get(lt) orelse continue;
            if (v != .object) continue;
            for (v.object.keys()) |target| {
                if (!std.ascii.eqlIgnoreCase(target, name)) continue;
                return try lines(a, &.{
                    try std.fmt.allocPrint(a, "Root package '{s}' cannot require itself in its composer.json", .{name}),
                    "Did you accidentally name your root package after an external package?",
                });
            }
        }
    }

    for (link_types) |lt| {
        const v = root.get(lt) orelse continue;
        if (v != .object) continue;
        for (v.object.keys()) |target| {
            const problem = try namingError(a, target) orelse continue;
            return try lines(a, &.{try std.fmt.allocPrint(a, "{s}.{s}", .{ lt, problem })});
        }
    }
    return null;
}

/// `Link::$description` — what each link type calls itself in a message.
fn linkDescription(link_type: []const u8) []const u8 {
    if (std.mem.eql(u8, link_type, "require")) return "requires";
    if (std.mem.eql(u8, link_type, "require-dev")) return "requires (for development)";
    if (std.mem.eql(u8, link_type, "conflict")) return "conflicts";
    if (std.mem.eql(u8, link_type, "provide")) return "provides";
    if (std.mem.eql(u8, link_type, "replace")) return "replaces";
    return link_type;
}

/// `ValidatingArrayLoader::hasPackageNamingError($name, isLink: true)`. The
/// text is the tail of the sentence; the caller prefixes the link type.
fn namingError(a: std.mem.Allocator, name: []const u8) !?[]const u8 {
    if (manifest.isPlatformName(name)) return null;

    if (!matchesNameCaseless(name)) {
        return try std.fmt.allocPrint(
            a,
            "{s} is invalid, it should have a vendor name, a forward slash, and a package name. The vendor and package name can be words separated by -, . or _. The complete name should match \"^[a-z0-9]([_.-]?[a-z0-9]+)*/[a-z0-9](([_.]?|-{{0,2}})[a-z0-9]+)*$\".",
            .{name},
        );
    }

    const slash = std.mem.indexOfScalar(u8, name, '/').?;
    const vendor = try std.ascii.allocLowerString(a, name[0..slash]);
    const package = try std.ascii.allocLowerString(a, name[slash + 1 ..]);
    if (oneOf(vendor, &reserved_names) or oneOf(package, &reserved_names)) {
        var list: std.ArrayList(u8) = .empty;
        for (reserved_names, 0..) |r, i| {
            if (i > 0) try list.appendSlice(a, ", ");
            try list.appendSlice(a, r);
        }
        return try std.fmt.allocPrint(
            a,
            "{s} is reserved, package and vendor names can not match any of: {s}.",
            .{ name, list.items },
        );
    }

    if (std.mem.endsWith(u8, name, ".json")) {
        return try std.fmt.allocPrint(
            a,
            "{s} is invalid, package names can not end in .json, consider renaming it or perhaps using a -json suffix instead.",
            .{name},
        );
    }

    for (name) |ch| {
        if (!std.ascii.isUpper(ch)) continue;
        return try std.fmt.allocPrint(
            a,
            "{s} is invalid, it should not contain uppercase characters. Please use {s} instead.",
            .{ name, try std.ascii.allocLowerString(a, name) },
        );
    }
    return null;
}

// ---------------------------------------------------------------------------
// `ConfigValidator`'s own checks, in its order. These are the warnings a clean
// `composer validate` still prints.
// ---------------------------------------------------------------------------

fn configValidator(
    b: *Builder,
    root: std.json.ObjectMap,
    source: []const u8,
    label: []const u8,
    flags: Flags,
) !void {
    if (try duplicateKey(b.a, source)) |dup| {
        try b.warn("Key {s} is a duplicate in {s} at line {d}", .{ dup.key, label, dup.line });
    }

    try licenseChecks(b, root);

    if (flags.check_version and root.get("version") != null) {
        try b.warn("The version field is present, it is recommended to leave it out if the package is published on Packagist.", .{});
    }

    // Reachable only when the name passed the schema pattern, which forbids
    // uppercase — so in `validate` it never fires, and it is kept because
    // `ConfigValidator` is also called on a manifest that skipped the schema.
    if (root.get("name")) |n| {
        if (n == .string and hasUpper(n.string)) {
            try b.publishErr(
                "Name \"{s}\" does not match the best practice (e.g. lower-cased/with-dashes). We suggest using \"{s}\" instead. As such you will not be able to submit it to Packagist.",
                .{ n.string, try suggestName(b.a, n.string) },
            );
        }
    }

    if (root.get("type")) |t| {
        if (t == .string and std.mem.eql(u8, t.string, "composer-installer")) {
            try b.warn("The package type 'composer-installer' is deprecated. Please distribute your custom installers as plugins from now on. See https://getcomposer.org/doc/articles/plugins.md for plugin documentation.", .{});
        }
    }

    // require ∩ require-dev, named in `require`'s order and joined with ", ".
    if (objectAt(root, "require")) |req| {
        if (objectAt(root, "require-dev")) |dev| {
            var overlap: std.ArrayList([]const u8) = .empty;
            for (req.keys()) |k| {
                if (dev.get(k) != null) try overlap.append(b.a, k);
            }
            if (overlap.items.len > 0) {
                var joined: std.ArrayList(u8) = .empty;
                for (overlap.items, 0..) |k, i| {
                    if (i > 0) try joined.appendSlice(b.a, ", ");
                    try joined.appendSlice(b.a, k);
                }
                const plural = if (overlap.items.len > 1) "are" else "is";
                try b.warn(
                    "{s} {s} required both in require and require-dev, this can lead to unexpected behavior",
                    .{ joined.items, plural },
                );
            }
        }
    }

    for ([_][]const u8{ "provide", "replace" }) |link_type| {
        const provided = objectAt(root, link_type) orelse continue;
        for ([_][]const u8{ "require", "require-dev" }) |require_type| {
            const required = objectAt(root, require_type) orelse continue;
            for (provided.keys()) |name| {
                if (required.get(name) == null) continue;
                try b.warn(
                    "The package {s} in {s} is also listed in {s} which satisfies the requirement. Remove it from {s} if you wish to install it.",
                    .{ name, require_type, link_type, link_type },
                );
            }
        }
    }

    for ([_][]const u8{ "require", "require-dev" }) |key| {
        const o = objectAt(root, key) orelse continue;
        for (o.keys(), o.values()) |name, v| {
            if (v != .string) continue;
            if (std.mem.indexOfScalar(u8, v.string, '#') == null) continue;
            try b.warn(
                "The package \"{s}\" is pointing to a commit-ref, this is bad practice and can cause unforeseen issues.",
                .{name},
            );
        }
    }

    const scripts = objectAt(root, "scripts");
    if (objectAt(root, "scripts-descriptions")) |o| {
        for (o.keys()) |name| {
            const present = if (scripts) |s| s.get(name) != null else false;
            if (present) continue;
            try b.warn("Description for non-existent script \"{s}\" found in \"scripts-descriptions\"", .{name});
        }
    }
    if (objectAt(root, "scripts-aliases")) |o| {
        for (o.keys()) |name| {
            const present = if (scripts) |s| s.get(name) != null else false;
            if (present) continue;
            try b.warn("Aliases for non-existent script \"{s}\" found in \"scripts-aliases\"", .{name});
        }
    }

    if (objectAt(root, "autoload")) |al| {
        for ([_][]const u8{ "psr-0", "psr-4" }) |t| {
            const section = objectAt(al, t) orelse continue;
            if (section.get("") == null) continue;
            try b.warn("Defining autoload.{s} with an empty namespace prefix is a bad idea for performance", .{t});
        }
    }
}

/// `ConfigValidator`'s license block: absent, then each identifier's SPDX
/// deprecation, then `ValidatingArrayLoader`'s validity check.
fn licenseChecks(b: *Builder, root: std.json.ObjectMap) !void {
    const v = root.get("license");

    var declared: std.ArrayList([]const u8) = .empty;
    if (v) |value| switch (value) {
        .string => |s| try declared.append(b.a, s),
        .array => |arr| for (arr.items) |it| {
            if (it == .string) try declared.append(b.a, it.string);
        },
        else => {},
    };

    // The two gates are DIFFERENT and both can fire. `ConfigValidator` asks
    // `empty($manifest['license'])`, which is true for a missing key, `""` and
    // `[]` alike; `ValidatingArrayLoader` asks `isset()`, which is true for the
    // last two — so `"license": ""` draws BOTH the "no license specified"
    // warning and a `License "" is not a valid SPDX license identifier` one.
    // MEASURED 2026-12-28; reading either gate as the other loses a sentence.
    const php_empty = v == null or declared.items.len == 0 or
        (declared.items.len == 1 and declared.items[0].len == 0);
    if (php_empty) {
        try b.warn("No license specified, it is recommended to do so. For closed-source software you may use \"proprietary\" as license.", .{});
    }

    for (declared.items) |license| {
        if (std.mem.eql(u8, license, "proprietary")) continue;
        const is_deprecated = spdx.deprecated(license) orelse continue;
        if (!is_deprecated) continue;
        if (gplSuffixPlus(license)) {
            // `str_replace('+', '', $license).'-or-later'`
            var stripped: std.ArrayList(u8) = .empty;
            for (license) |ch| {
                if (ch != '+') try stripped.append(b.a, ch);
            }
            try b.warn(
                "License \"{s}\" is a deprecated SPDX license identifier, use \"{s}-or-later\" instead",
                .{ license, stripped.items },
            );
        } else if (gplPlain(license)) {
            try b.warn(
                "License \"{s}\" is a deprecated SPDX license identifier, use \"{s}-only\" or \"{s}-or-later\" instead",
                .{ license, license, license },
            );
        } else {
            try b.warn("License \"{s}\" is a deprecated SPDX license identifier, see https://spdx.org/licenses/", .{license});
        }
    }

    // `ValidatingArrayLoader` validates the whole expression, with
    // `proprietary` textually replaced by `MIT` first. Skipped entirely when
    // `time` is set more than 8 days back, as Composer skips it.
    if (recentEnough(root, b.now_seconds)) {
        for (declared.items) |license| {
            if (std.mem.eql(u8, license, "proprietary")) continue;
            const to_validate = try replaceAll(b.a, license, "proprietary", "MIT");
            if (spdx.validExpression(to_validate)) continue;
            const trimmed = std.mem.trim(u8, to_validate, " \t\n\r");
            if (spdx.validExpression(trimmed)) {
                try b.warn("License \"{s}\" must not contain extra spaces, make sure to trim it.", .{license});
            } else {
                try b.warn(
                    "License \"{s}\" is not a valid SPDX license identifier, see https://spdx.org/licenses/ if you use an open license.\nIf the software is closed-source, you may use \"proprietary\" as license.",
                    .{license},
                );
            }
        }
    }
}

/// `$releaseDate === null || $releaseDate->getTimestamp() >= strtotime('-8days')`.
/// `time` is a `YYYY-MM-DD` date in the manifest; absent means "unreleased", and
/// the check runs.
fn recentEnough(root: std.json.ObjectMap, now_seconds: ?i64) bool {
    const now = now_seconds orelse return true;
    const t = root.get("time") orelse return true;
    if (t != .string or t.string.len < 10) return true;
    const y = std.fmt.parseInt(i64, t.string[0..4], 10) catch return true;
    const mo = std.fmt.parseInt(i64, t.string[5..7], 10) catch return true;
    const d = std.fmt.parseInt(i64, t.string[8..10], 10) catch return true;
    const days = daysFromCivil(y, mo, d);
    const now_days = @divFloor(now, std.time.s_per_day);
    return days >= now_days - 8;
}

/// Howard Hinnant's `days_from_civil`, so a date compares without a calendar
/// library.
fn daysFromCivil(y_in: i64, m: i64, d: i64) i64 {
    const y = y_in - @as(i64, if (m <= 2) 1 else 0);
    const era = @divFloor(if (y >= 0) y else y - 399, 400);
    const yoe = y - era * 400;
    const doy = @divFloor(153 * (m + (if (m > 2) @as(i64, -3) else 9)) + 2, 5) + d - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

// ---------------------------------------------------------------------------
// `ValidatingArrayLoader`'s own errors and warnings.
// ---------------------------------------------------------------------------

fn loaderChecks(b: *Builder, root: std.json.ObjectMap, flags: Flags) !void {
    for (link_types) |lt| {
        const o = objectAt(root, lt) orelse continue;
        for (o.keys(), o.values()) |name, v| {
            if (v != .string) continue;
            if (std.mem.eql(u8, v.string, "self.version")) continue;

            var arena = std.heap.ArenaAllocator.init(b.a);
            defer arena.deinit();
            const aa = arena.allocator();
            const c = constraint.parse(aa, v.string) catch continue;

            if (std.mem.eql(u8, lt, "require") and !manifest.isPlatformName(name)) {
                // `$linkConstraint->matches(new Constraint('=', '10000000-dev'))`
                // — "unbound" means it still accepts a version nothing will
                // ever reach.
                if (flags.check_all and c.accepts("10000000-dev")) {
                    try b.warn("{s}.{s} : unbound version constraints ({s}) should be avoided", .{ lt, name, v.string });
                } else if (flags.check_all and isExactAtLeastOne(c)) {
                    try b.warn(
                        "{s}.{s} : exact version constraints ({s}) should be avoided if the package follows semantic versioning",
                        .{ lt, name, v.string },
                    );
                }
            }

            // `Intervals::compactConstraint($c) instanceof MatchNoneConstraint`
            if (matchesNothing(aa, c)) {
                try b.warn("{s}.{s} : this version constraint cannot possibly match anything ({s})", .{ lt, name, v.string });
            }
        }
    }

    if (objectAt(root, "replace")) |rep| {
        if (objectAt(root, "conflict")) |con| {
            var overlaps = false;
            for (rep.keys()) |k| {
                if (con.get(k) != null) overlaps = true;
            }
            // Composer emits one error per conflict entry once ANY replace
            // entry overlaps, which is `array_intersect_key` inside the loop.
            if (overlaps) {
                for (con.keys()) |k| {
                    try b.err("conflict.{s} : you cannot conflict with a package that is also replaced, as replace already creates an implicit conflict rule", .{k});
                }
            }
        }
    }

    if (objectAt(root, "suggest")) |o| {
        for (o.keys(), o.values()) |name, v| {
            if (v == .string) continue;
            try b.err("suggest.{s} : invalid value, must be a string describing why the package is suggested", .{name});
        }
    }

    if (root.get("minimum-stability")) |v| {
        if (v == .string and !oneOf(v.string, &.{ "dev", "alpha", "beta", "rc", "stable", "RC" })) {
            try b.err("minimum-stability : invalid value ({s}), must be one of {s}", .{ v.string, stability_keys });
        }
    }

    if (objectAt(root, "autoload")) |al| {
        for (al.keys(), al.values()) |t, section| {
            if (!oneOf(t, &autoload_types)) {
                var joined: std.ArrayList(u8) = .empty;
                for (autoload_types, 0..) |x, i| {
                    if (i > 0) try joined.appendSlice(b.a, ", ");
                    try joined.appendSlice(b.a, x);
                }
                try b.err("autoload : invalid value ({s}), must be one of {s}", .{ t, joined.items });
            }
            if (!std.mem.eql(u8, t, "psr-4")) continue;
            if (section != .object) continue;
            for (section.object.keys()) |ns| {
                if (ns.len == 0 or ns[ns.len - 1] == '\\') continue;
                try b.err("autoload.psr-4 : invalid value ({s}), namespaces must end with a namespace separator, should be {s}\\\\", .{ ns, ns });
            }
        }
        if (al.get("psr-4") != null and root.get("target-dir") != null) {
            try b.err("target-dir : this can not be used together with the autoload.psr-4 setting, remove target-dir to upgrade to psr-4", .{});
        }
    }

    if (root.get("bin")) |v| switch (v) {
        .string => |s| if (hasDotDot(s)) {
            try b.err("bin : invalid value ({s}), must not contain a \"..\" path component", .{s});
        },
        .array => |arr| for (arr.items, 0..) |it, i| {
            if (it != .string or !hasDotDot(it.string)) continue;
            try b.err("bin.{d} : invalid value ({s}), must not contain a \"..\" path component", .{ i, it.string });
        },
        else => {},
    };

    if (objectAt(root, "extra")) |extra| {
        if (objectAt(extra, "branch-alias")) |aliases| {
            for (aliases.keys(), aliases.values()) |source_branch, target| {
                if (!std.mem.startsWith(u8, source_branch, "dev-")) continue;
                if (target != .string) continue;
                if (std.mem.endsWith(u8, target.string, "-dev")) continue;
                try b.warn("extra.branch-alias.{s} : the target branch ({s}) must end in -dev", .{ source_branch, target.string });
            }
        }
    }
}

/// The standing note, stated on every run of the command rather than only when
/// a flag asks: the checks that are NOT run are the ones that could move
/// Composer's exit code, and a silent pass here would read as "Composer also
/// passes". Exposed rather than appended to every report, so that
/// `--with-dependencies` prints it ONCE instead of once per installed package.
pub const unchecked_note =
    "not checked by ppkg: the `version`, `repositories`, `php-ext`, `source`, " ++
    "`dist`, `archive` and `config` sub-schemas. Any of them can change " ++
    "Composer's exit code.";

/// `$c instanceof Constraint && $c->getOperator() in ['==','='] && (new
/// Constraint('>=', '1.0.0.0-dev'))->matches($c)`.
///
/// "Exact" is a shape, not a range: ONE `==` term and nothing else. A hyphen
/// range, a disjunction or anything with a second term is a `MultiConstraint`
/// under Composer and fails its `instanceof` before the version is looked at,
/// so reading the shape off the parsed constraint is what reads it right — a
/// text test would have to re-decide where `-` is a range and where it is a
/// pre-release suffix.
///
/// The floor keeps a `0.x` pin out of it: a package below 1.0 has made no
/// semver promise to break, so pinning it exactly is not the mistake this
/// warns about.
fn isExactAtLeastOne(c: constraint.Constraint) bool {
    if (c.groups.len != 1 or c.groups[0].len != 1) return false;
    const term = c.groups[0][0];
    if (term.any or term.op != .eq) return false;
    if (term.version.isBranch()) return false;
    const floor: constraint.Version = .{ .parts = .{ 1, 0, 0, 0 }, .stability = .dev };
    return constraint.Version.order(term.version, floor) != .lt;
}

/// Does the constraint accept nothing at all? `Intervals::compactConstraint`
/// reduces `>2,<1` to `MatchNoneConstraint`; here the interval view answers it.
fn matchesNothing(a: std.mem.Allocator, c: constraint.Constraint) bool {
    const node = constraint.compactConstraint(a, c) catch return false;
    return node == .match_none;
}

// ---------------------------------------------------------------------------
// Small predicates.
// ---------------------------------------------------------------------------

fn objectAt(o: std.json.ObjectMap, key: []const u8) ?std.json.ObjectMap {
    const v = o.get(key) orelse return null;
    return if (v == .object) v.object else null;
}

fn oneOf(needle: []const u8, haystack: []const []const u8) bool {
    for (haystack) |h| {
        if (std.mem.eql(u8, needle, h)) return true;
    }
    return false;
}

fn hasUpper(s: []const u8) bool {
    for (s) |ch| {
        if (std.ascii.isUpper(ch)) return true;
    }
    return false;
}

fn hasDotDot(s: []const u8) bool {
    return std.mem.indexOf(u8, s, "..") != null;
}

/// `Preg::replace('{(?:([a-z])([A-Z])|([A-Z])([A-Z][a-z]))}', '\1\3-\2\4')` then
/// `strtolower` — the kebab-case name `ConfigValidator` suggests.
fn suggestName(a: std.mem.Allocator, name: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < name.len) {
        const lower_upper = i + 1 < name.len and std.ascii.isLower(name[i]) and std.ascii.isUpper(name[i + 1]);
        const upper_upper_lower = i + 2 < name.len and std.ascii.isUpper(name[i]) and
            std.ascii.isUpper(name[i + 1]) and std.ascii.isLower(name[i + 2]);
        if (lower_upper) {
            try out.append(a, name[i]);
            try out.append(a, '-');
            try out.append(a, name[i + 1]);
            i += 2;
            continue;
        }
        if (upper_upper_lower) {
            try out.append(a, name[i]);
            try out.append(a, '-');
            try out.append(a, name[i + 1]);
            try out.append(a, name[i + 2]);
            i += 3;
            continue;
        }
        try out.append(a, name[i]);
        i += 1;
    }
    return std.ascii.allocLowerString(a, out.items);
}

fn replaceAll(a: std.mem.Allocator, haystack: []const u8, needle: []const u8, with: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = haystack;
    while (std.mem.indexOf(u8, rest, needle)) |at| {
        try out.appendSlice(a, rest[0..at]);
        try out.appendSlice(a, with);
        rest = rest[at + needle.len ..];
    }
    try out.appendSlice(a, rest);
    return out.items;
}

/// `{^[AL]?GPL-[123](\.[01])?\+$}i`
fn gplSuffixPlus(license: []const u8) bool {
    if (license.len == 0 or license[license.len - 1] != '+') return false;
    return gplPlain(license[0 .. license.len - 1]);
}

/// `{^[AL]?GPL-[123](\.[01])?$}i`
fn gplPlain(license: []const u8) bool {
    var s = license;
    if (s.len > 0 and (std.ascii.toUpper(s[0]) == 'A' or std.ascii.toUpper(s[0]) == 'L')) s = s[1..];
    if (!std.ascii.startsWithIgnoreCase(s, "GPL-")) return false;
    s = s[4..];
    if (s.len == 0) return false;
    if (s[0] != '1' and s[0] != '2' and s[0] != '3') return false;
    s = s[1..];
    if (s.len == 0) return true;
    if (s.len != 2 or s[0] != '.') return false;
    return s[1] == '0' or s[1] == '1';
}

/// The schema's `name` pattern, case-SENSITIVE as the schema writes it.
fn matchesName(name: []const u8) bool {
    return matchesNameImpl(name, false);
}

/// `hasPackageNamingError`'s regex, which carries the `i` flag and so accepts
/// an uppercase name here and diagnoses it a step later.
fn matchesNameCaseless(name: []const u8) bool {
    return matchesNameImpl(name, true);
}

/// `^[a-z0-9]([_.-]?[a-z0-9]+)*/[a-z0-9](([_.]|-{1,2})?[a-z0-9]+)*$`
///
/// Hand-rolled because the two halves differ: only the package half may carry a
/// DOUBLE dash. Both halves must start and end on an alphanumeric, and a
/// separator must be followed by at least one.
fn matchesNameImpl(name: []const u8, caseless: bool) bool {
    const slash = std.mem.indexOfScalar(u8, name, '/') orelse return false;
    if (std.mem.indexOfScalarPos(u8, name, slash + 1, '/') != null) return false;
    if (!nameHalf(name[0..slash], false, caseless)) return false;
    return nameHalf(name[slash + 1 ..], true, caseless);
}

fn nameHalf(s: []const u8, allow_double_dash: bool, caseless: bool) bool {
    if (s.len == 0) return false;
    if (!isNameChar(s[0], caseless)) return false;
    var i: usize = 1;
    while (i < s.len) {
        const ch = s[i];
        if (isNameChar(ch, caseless)) {
            i += 1;
            continue;
        }
        if (ch != '_' and ch != '.' and ch != '-') return false;
        var seps: usize = 1;
        if (allow_double_dash and ch == '-' and i + 1 < s.len and s[i + 1] == '-') seps = 2;
        i += seps;
        if (i >= s.len or !isNameChar(s[i], caseless)) return false;
        i += 1;
    }
    return true;
}

fn isNameChar(ch: u8, caseless: bool) bool {
    if (ch >= '0' and ch <= '9') return true;
    if (ch >= 'a' and ch <= 'z') return true;
    return caseless and ch >= 'A' and ch <= 'Z';
}

/// `^[a-z0-9-]+$`
fn matchesType(t: []const u8) bool {
    if (t.len == 0) return false;
    for (t) |ch| {
        const ok = (ch >= 'a' and ch <= 'z') or (ch >= '0' and ch <= '9') or ch == '-';
        if (!ok) return false;
    }
    return true;
}

/// json-schema's `uri` format, approximated so that it never refuses what
/// Composer accepts: a scheme, `://`, and a host with no `..` — or one of the
/// non-hierarchical schemes with something after the colon. It accepts a few
/// URLs Composer's own regex refuses (illegal path characters), which is the
/// safe direction for a check whose false positive would be a wrong refusal.
fn validUri(s: []const u8) bool {
    if (std.mem.indexOf(u8, s, "://")) |at| {
        if (!validScheme(s[0..at])) return false;
        const rest = s[at + 3 ..];
        if (rest.len == 0) return false;
        const host_end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
        const host = rest[0..host_end];
        if (host.len == 0) return false;
        return std.mem.indexOf(u8, host, "..") == null;
    }
    const colon = std.mem.indexOfScalar(u8, s, ':') orelse return false;
    const scheme = s[0..colon];
    const body = s[colon + 1 ..];
    if (body.len == 0) return false;
    for ([_][]const u8{ "mailto", "data", "urn", "news", "tel", "file" }) |k| {
        if (std.ascii.eqlIgnoreCase(scheme, k)) return true;
    }
    return false;
}

fn validScheme(s: []const u8) bool {
    if (s.len == 0) return false;
    if (!std.ascii.isAlphabetic(s[0])) return false;
    for (s[1..]) |ch| {
        const ok = std.ascii.isAlphanumeric(ch) or ch == '+' or ch == '-' or ch == '.';
        if (!ok) return false;
    }
    return true;
}

/// `FILTER_VALIDATE_EMAIL`, approximated in the same safe direction: one `@`, a
/// non-empty local part, and a dotted domain with no empty label and no space.
fn validEmail(s: []const u8) bool {
    const at = std.mem.indexOfScalar(u8, s, '@') orelse return false;
    if (std.mem.indexOfScalarPos(u8, s, at + 1, '@') != null) return false;
    const local = s[0..at];
    const domain = s[at + 1 ..];
    if (local.len == 0 or domain.len == 0) return false;
    for (s) |ch| {
        if (ch == ' ' or ch == '\t' or ch < 0x20) return false;
    }
    if (std.mem.indexOfScalar(u8, domain, '.') == null) return false;
    if (domain[0] == '.' or domain[domain.len - 1] == '.') return false;
    return std.mem.indexOf(u8, domain, "..") == null;
}

/// The first duplicate key anywhere in the document, with the line it sits on —
/// `Seld\JsonLint`'s `DETECT_KEY_CONFLICTS`, which Composer runs over the raw
/// bytes because `json_decode` silently keeps the last of a repeated key.
pub const Duplicate = struct { key: []const u8, line: usize };

fn duplicateKey(a: std.mem.Allocator, source: []const u8) !?Duplicate {
    // One frame per open container. A key is only a key inside an OBJECT, and
    // only in the position after `{` or after a `,` — which is why the frame
    // carries the kind as well as the keys seen in it.
    const Frame = struct { object: bool, seen: std.StringHashMapUnmanaged(void) };
    var stack: std.ArrayList(Frame) = .empty;
    var line: usize = 1;
    var i: usize = 0;
    var expecting_key = false;

    while (i < source.len) : (i += 1) {
        switch (source[i]) {
            '\n' => line += 1,
            '{' => {
                try stack.append(a, .{ .object = true, .seen = .empty });
                expecting_key = true;
            },
            '[' => {
                try stack.append(a, .{ .object = false, .seen = .empty });
                expecting_key = false;
            },
            '}', ']' => {
                if (stack.items.len > 0) _ = stack.pop();
                expecting_key = false;
            },
            ',' => expecting_key = stack.items.len > 0 and stack.items[stack.items.len - 1].object,
            ':' => expecting_key = false,
            '"' => {
                const start = i + 1;
                var j = start;
                while (j < source.len) : (j += 1) {
                    if (source[j] == '\\') {
                        j += 1;
                        continue;
                    }
                    if (source[j] == '"') break;
                }
                const text = source[start..@min(j, source.len)];
                for (text) |c| {
                    if (c == '\n') line += 1;
                }
                if (expecting_key and stack.items.len > 0) {
                    const top = &stack.items[stack.items.len - 1];
                    if (top.object) {
                        if (top.seen.contains(text)) return .{ .key = text, .line = line };
                        try top.seen.put(a, text, {});
                    }
                }
                i = j;
            },
            else => {},
        }
    }
    return null;
}

// ---------------------------------------------------------------------------

test "the name pattern distinguishes the two halves" {
    try std.testing.expect(matchesName("acme/app"));
    try std.testing.expect(matchesName("a/b"));
    try std.testing.expect(matchesName("acme/my--app"));
    // A DOUBLE dash is legal only in the package half.
    try std.testing.expect(!matchesName("ac--me/app"));
    try std.testing.expect(!matchesName("Acme/app"));
    try std.testing.expect(!matchesName("acme"));
    try std.testing.expect(!matchesName("acme/"));
    try std.testing.expect(!matchesName("/app"));
    try std.testing.expect(!matchesName("acme/app/x"));
    try std.testing.expect(!matchesName("acme-/app"));
    try std.testing.expect(!matchesName("acme/app-"));
    // The link regex carries `i`, so the same name passes there and is caught
    // by the uppercase branch instead.
    try std.testing.expect(matchesNameCaseless("Acme/app"));
}

test "the URI and email checks refuse what Composer refuses" {
    try std.testing.expect(!validUri("notaurl"));
    try std.testing.expect(!validUri("nope"));
    try std.testing.expect(validUri("https://example.com"));
    try std.testing.expect(validUri("http://example.com/a/b?c#d"));
    try std.testing.expect(validUri("irc://irc.example.com/chan"));
    try std.testing.expect(validUri("mailto:a@example.com"));
    try std.testing.expect(!validUri("https://exa..mple.com"));
    try std.testing.expect(!validUri("https://"));

    try std.testing.expect(!validEmail("nope"));
    try std.testing.expect(!validEmail("a@b"));
    try std.testing.expect(validEmail("a@b.com"));
    try std.testing.expect(!validEmail("a@@b.com"));
    try std.testing.expect(!validEmail("@b.com"));
}

test "the GPL deprecation branches pick Composer's three sentences" {
    try std.testing.expect(gplPlain("GPL-3.0"));
    try std.testing.expect(gplPlain("LGPL-2.1"));
    try std.testing.expect(gplPlain("AGPL-3.0"));
    try std.testing.expect(!gplPlain("GPL-3.0-only"));
    try std.testing.expect(gplSuffixPlus("GPL-2.0+"));
    try std.testing.expect(!gplSuffixPlus("GPL-2.0"));
    try std.testing.expect(!gplPlain("eCos-2.0"));
}

test "a repeated key is found with its line" {
    const src =
        \\{
        \\  "name": "a/b",
        \\  "require": {"x": "1"},
        \\  "description": "d",
        \\  "require": {"y": "2"}
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const dup = (try duplicateKey(arena.allocator(), src)).?;
    try std.testing.expectEqualStrings("require", dup.key);
    try std.testing.expectEqual(@as(usize, 5), dup.line);
}

test "a key repeated in a DIFFERENT object is not a duplicate" {
    const src =
        \\{
        \\  "require": {"x": "1"},
        \\  "require-dev": {"x": "1"}
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqual(@as(?Duplicate, null), try duplicateKey(arena.allocator(), src));
}

test "the kebab suggestion follows Composer's two capture groups" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("acme/my-app", try suggestName(a, "Acme/MyApp"));
    try std.testing.expectEqualStrings("acme-corp/app", try suggestName(a, "ACMECorp/app"));
}
