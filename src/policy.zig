//! `config.policy` — the gate Composer 2.11 put in front of `update`.
//!
//! This is a DEFAULT INVERSION, not a missing extra, and that is why it is a
//! file of its own rather than a flag on the resolver. Composer 2.11 moved
//! `config.audit` to a deprecated fallback, introduced `config.policy`
//! defaulting to **on**, and now refuses to CHOOSE a version that has an active
//! security advisory, is abandoned (opt-in), carries a malware report, or is
//! younger than a configured cooldown. A package manager that writes the key,
//! reads it back and gates nothing therefore produces trees Composer would have
//! refused — the whole project's reason for existing, reversed.
//!
//! ## Where the gate goes, and why it is not an error check
//!
//! Composer removes a blocked version from the POOL (`SecurityAdvisoryPoolFilter`,
//! `CooldownPoolFilter`), so `acme/lib: ^1.0` with an advisory against 1.1.0
//! resolves to 1.0.0 and succeeds. Only when every candidate is removed does the
//! command fail. Checking after the solve instead would turn the first case into
//! a failure and the second into the wrong sentence, so the gate lives where
//! candidates enter the pool.
//!
//! `Removal` exists for the same reason `PolicyRemovalReason` exists in
//! Composer: the REASON a version was withheld has to survive to the message.
//! "no candidate satisfies the constraint" and "every candidate is blocked by
//! policy" are different claims with different fixes, and a tool that merges
//! them has moved an hour of debugging onto its user.
//!
//! ## Fail closed
//!
//! A gate that is present but wrong is worse than an absent one, because the
//! documentation stops warning about it. Every branch this cannot evaluate —
//! a custom policy list drawing on a source document, a malware list a
//! repository advertises in a shape with no summary to read — REFUSES rather
//! than permits, names itself, and points at the switch that turns it off.
//! `unevaluable` is a distinct `Reason` for exactly that.

const std = @import("std");
const constraint = @import("constraint.zig");
const settings = @import("settings.zig");
const manifest = @import("manifest.zig");
const fetch = @import("fetch.zig");
const util = @import("util.zig");
const packagist = @import("packagist.zig");

const Io = std.Io;
const Dir = std.Io.Dir;
const EnvMap = std.process.Environ.Map;

// ── the model ─────────────────────────────────────────────────────────────────

/// `policy.<list>.audit` — what `audit` does about a finding on this list.
///
/// Read and recorded; `audit`'s own treatment of it is not this file's job.
/// Blocking is `block`, which is a separate key — a list can be reported and
/// not blocked, or blocked and not reported.
pub const Audit = enum { ignore, report, fail };

/// `policy.<list>.block-scope` — which commands a list blocks.
///
/// `update` covers `update`/`require`/`remove`; `install` covers installing a
/// lock that already exists. Only `malware` and custom lists support `install`
/// at all (`ListPolicyConfig::supportsInstallBlockScope`), which is why an
/// advisory-affected version already in a lock installs without complaint.
pub const Scope = enum { update, install, all };

/// `policy.<list>.ignore` — one rule, as Composer's `IgnorePackageRule`.
///
/// `pattern` is a package name in which `*` matches any substring, and
/// `version` bounds which releases the exemption covers. `on_block` /
/// `on_audit` come from `apply` (legacy) or `on-block`/`on-audit`, and the
/// distinction is load-bearing: a project may exempt a package from the gate
/// while still wanting `audit` to name it.
pub const IgnoreRule = struct {
    pattern: []const u8,
    version: ?constraint.Constraint = null,
    reason: ?[]const u8 = null,
    on_block: bool = true,
    on_audit: bool = true,

    pub fn covers(self: IgnoreRule, name: []const u8, version: []const u8) bool {
        if (!manifest.nameMatches(self.pattern, name)) return false;
        const c = self.version orelse return true;
        return c.accepts(version);
    }
};

/// `policy.advisories.ignore-id` and `policy.advisories.ignore-severity`.
///
/// One shape for both: a key (an advisory id, a CVE, a source remote id, or a
/// severity word) that switches a finding off.
pub const KeyRule = struct {
    key: []const u8,
    reason: ?[]const u8 = null,
    on_block: bool = true,
    on_audit: bool = true,
};

/// The fields every list has. `name` is what the message quotes back, so it is
/// the config key and not a prettier word.
pub const List = struct {
    name: []const u8,
    block: bool,
    audit: Audit,
    scope: Scope,
    ignore: []const IgnoreRule = &.{},

    /// `ListPolicyConfig::shouldBlock` — `install` only counts for the lists
    /// that declare they support it.
    pub fn blocksIn(self: List, scope: Scope) bool {
        if (!self.block) return false;
        if (scope == .install and !supportsInstall(self.name)) return false;
        if (self.scope == .all) return true;
        return self.scope == scope;
    }

    pub fn exempt(self: List, name: []const u8, version: []const u8) bool {
        for (self.ignore) |r| {
            if (r.on_block and r.covers(name, version)) return true;
        }
        return false;
    }
};

/// Only `malware` and custom lists are evaluated when installing an existing
/// lock. Advisories, abandonment and cooldown are update-time only — which is
/// why `composer install` happily installs a locked version with a published
/// advisory against it, recorded against composer 2.11.2.
fn supportsInstall(list_name: []const u8) bool {
    return !std.mem.eql(u8, list_name, "advisories") and
        !std.mem.eql(u8, list_name, "abandoned") and
        !std.mem.eql(u8, list_name, "cooldown");
}

pub const Advisories = struct {
    list: List,
    ignore_id: []const KeyRule = &.{},
    ignore_severity: []const KeyRule = &.{},

    /// Whether this finding is switched off for BLOCKING.
    ///
    /// Composer flattens `ignore` to a bare package name here
    /// (`getIgnoreListForOperation` → `getFlatIgnoreForOperation`), so an
    /// advisory `ignore` entry carrying a `constraint` exempts every version of
    /// the package, not only the matching ones. Reproduced rather than
    /// corrected: the constraint IS honoured for cooldown, and a tool that
    /// "fixed" this one would block a version Composer installs.
    pub fn ignores(self: Advisories, pkg: []const u8, a: Finding) bool {
        for (self.list.ignore) |r| {
            if (r.on_block and manifest.nameMatches(r.pattern, pkg)) return true;
        }
        for (self.ignore_id) |r| {
            if (!r.on_block) continue;
            if (std.mem.eql(u8, r.key, a.id)) return true;
            if (a.cve.len > 0 and std.mem.eql(u8, r.key, a.cve)) return true;
            for (a.remote_ids) |rid| {
                if (std.mem.eql(u8, r.key, rid)) return true;
            }
        }
        for (self.ignore_severity) |r| {
            if (r.on_block) {
                if (a.severity.len > 0 and std.ascii.eqlIgnoreCase(r.key, a.severity)) return true;
            }
        }
        return false;
    }
};

pub const Cooldown = struct {
    list: List,
    /// `policy.cooldown.period`, in seconds. Null means no cooldown at all, and
    /// `block` alone then does nothing — Composer's `hasCooldown()` guard.
    period: ?i64 = null,

    pub fn active(self: Cooldown, scope: Scope) bool {
        const p = self.period orelse return false;
        if (p <= 0) return false;
        return self.list.blocksIn(scope);
    }

    /// `ignore` here DOES honour the constraint — `CooldownPolicyConfig::isIgnored`
    /// matches the rule's constraint against the exact version.
    pub fn exempt(self: Cooldown, name: []const u8, version: []const u8) bool {
        return self.list.exempt(name, version);
    }
};

/// A custom `policy.<name>` list: a project's own block-list, fed by `sources`.
///
/// Recorded, never evaluated — fetching and parsing a source document is not
/// implemented. A custom list that BLOCKS in the current scope therefore
/// refuses the command rather than passing silently; see `Gate.unevaluable`.
pub const Custom = struct {
    list: List,
    sources: usize = 0,
};

pub const Config = struct {
    /// `config.policy: false` — every list off, including the defaults.
    enabled: bool = true,
    advisories: Advisories,
    malware: List,
    abandoned: List,
    cooldown: Cooldown,
    custom: []const Custom = &.{},
    /// `policy.ignore-unreachable` — for which operations an unreachable
    /// policy source is tolerated rather than fatal. Default: update and
    /// install yes, audit no.
    ignore_unreachable_update: bool = true,
    ignore_unreachable_install: bool = true,
    ignore_unreachable_audit: bool = false,
    /// Set by `withoutBlocking`, because a `[]const Custom` cannot be mutated
    /// in place without an allocator and the answer is the same for all of them.
    custom_blocking_disabled: bool = false,

    /// Composer's defaults, as `Config::$defaultConfig` plus each
    /// `*PolicyConfig::fromRawConfig` default, with no project config at all.
    ///
    /// Note which defaults are which: advisories BLOCK, malware BLOCKS in every
    /// scope, abandoned does NOT block but DOES fail an audit, and cooldown
    /// blocks only once a period is set.
    pub fn defaults() Config {
        return .{
            .enabled = true,
            .advisories = .{ .list = .{ .name = "advisories", .block = true, .audit = .fail, .scope = .update } },
            .malware = .{ .name = "malware", .block = true, .audit = .fail, .scope = .all },
            .abandoned = .{ .name = "abandoned", .block = false, .audit = .fail, .scope = .update },
            .cooldown = .{ .list = .{ .name = "cooldown", .block = true, .audit = .ignore, .scope = .update }, .period = null },
        };
    }

    /// `config.policy: false`, which is not the same as every list defaulted
    /// off: it also makes `ignore-unreachable` total.
    pub fn disabled() Config {
        return .{
            .enabled = false,
            .advisories = .{ .list = .{ .name = "advisories", .block = false, .audit = .ignore, .scope = .update } },
            .malware = .{ .name = "malware", .block = false, .audit = .ignore, .scope = .all },
            .abandoned = .{ .name = "abandoned", .block = false, .audit = .ignore, .scope = .update },
            .cooldown = .{ .list = .{ .name = "cooldown", .block = false, .audit = .ignore, .scope = .update }, .period = null },
            .ignore_unreachable_update = true,
            .ignore_unreachable_install = true,
            .ignore_unreachable_audit = true,
        };
    }

    /// `--no-blocking` / `COMPOSER_NO_BLOCKING` / the deprecated
    /// `--no-security-blocking`: every list stops blocking, auditing untouched.
    pub fn withoutBlocking(self: Config) Config {
        var c = self;
        c.advisories.list.block = false;
        c.malware.block = false;
        c.abandoned.block = false;
        c.cooldown.list.block = false;
        // `custom` is a slice of values; blocking is read through
        // `customBlocks`, which consults this flag.
        c.custom_blocking_disabled = true;
        return c;
    }

    /// `--no-cooldown`: the cooldown list only. Composer applies this as an
    /// ELSE to `--no-blocking`, so the two never compound.
    pub fn withoutCooldownBlocking(self: Config) Config {
        var c = self;
        c.cooldown.list.block = false;
        return c;
    }
};

/// `composer audit --format` and `--audit-format` — `Auditor::FORMATS`.
pub const AuditFormat = enum {
    table,
    plain,
    json,
    summary,

    pub fn of(text: []const u8) ?AuditFormat {
        if (std.mem.eql(u8, text, "table")) return .table;
        if (std.mem.eql(u8, text, "plain")) return .plain;
        if (std.mem.eql(u8, text, "json")) return .json;
        if (std.mem.eql(u8, text, "summary")) return .summary;
        return null;
    }
};

/// What the command line said about the gate.
///
/// Kept as one struct so a caller wires five flags by setting fields on it and
/// never has to know what `config.policy` looks like. The environment is read
/// in `apply`, not by the caller: `COMPOSER_NO_BLOCKING` and `--no-blocking`
/// are the same decision, and splitting them across two files is how one of
/// them ends up honoured and the other not.
pub const Flags = struct {
    /// `--no-blocking`, and the deprecated `--no-security-blocking`.
    no_blocking: bool = false,
    /// `--no-cooldown` — the cooldown list only.
    no_cooldown: bool = false,
    /// `--no-audit` — skip the report that follows a successful resolve. It
    /// does NOT affect the gate; the two are separate in Composer too.
    no_audit: bool = false,
    /// `install --audit`. Install is the ODD ONE OUT and the flag's own
    /// description ("Run an audit after installation is complete") does not
    /// say how: `InstallCommand` passes it to BOTH `createAuditConfig` and
    /// `setErrorOnAudit`, so on install it decides whether the audit runs at
    /// all AND whether a finding fails the command. `Installer::run` ends
    /// `audit(...) > 0 && $this->errorOnAudit ? self::ERROR_AUDIT_FAILED : 0`,
    /// and `ERROR_AUDIT_FAILED` is **5**.
    ///
    /// `update`, `require` and `remove` take the opposite default — they audit
    /// unless `--no-audit` — and none of the three calls `setErrorOnAudit`, so
    /// a finding prints there and changes nothing. Measured against Composer
    /// 2.11.4, not read off the option descriptions, which mislead here.
    audit: bool = false,
    /// `--audit-format`.
    audit_format: AuditFormat = .summary,

    /// Fold the flags and the `COMPOSER_NO_*` variables into a config.
    ///
    /// `--no-cooldown` is an ELSE to `--no-blocking` exactly as
    /// `BaseCommand::createPolicyConfig` has it, so passing both is not
    /// different from passing the first.
    pub fn apply(self: Flags, cfg: Config, env: ?*EnvMap) Config {
        var no_blocking = self.no_blocking;
        if (env) |e| {
            if (boolEnv(e, "COMPOSER_NO_BLOCKING") orelse false) no_blocking = true;
            if (boolEnv(e, "COMPOSER_NO_SECURITY_BLOCKING") orelse false) no_blocking = true;
        }
        if (no_blocking) return cfg.withoutBlocking();
        if (self.no_cooldown) return cfg.withoutCooldownBlocking();
        return cfg;
    }

    /// `--no-audit` / `COMPOSER_NO_AUDIT`.
    pub fn audits(self: Flags, env: ?*EnvMap) bool {
        if (self.no_audit) return false;
        if (env) |e| {
            if (boolEnv(e, "COMPOSER_NO_AUDIT") orelse false) return false;
        }
        return true;
    }
};

// ── parsing ───────────────────────────────────────────────────────────────────

/// Built-in list names, which may not be reused as a custom list.
const builtin_names = [_][]const u8{ "advisories", "abandoned", "malware", "cooldown" };

/// Keys under `policy` that are settings rather than lists.
const non_list_keys = [_][]const u8{"ignore-unreachable"};

/// `BadPolicy` is a `config.policy` Composer itself refuses — an unknown
/// `audit` value, an unparseable `period`, a reserved list name. Refused here
/// too: reading an unparseable policy as "absent" is the one thing a security
/// gate may never do. `OutOfMemory` rides along so the parsers can use `try`.
pub const Error = error{BadPolicy} || std.mem.Allocator.Error;

/// The reason a policy document was refused, for the operator.
///
/// Carried out of band rather than encoded in the error, because `BadPolicy`
/// is one error name and these are several different things to go and fix.
pub var refusal: []const u8 = "";

/// Read `config.policy`, falling back to the deprecated `config.audit`.
pub fn fromSettings(allocator: std.mem.Allocator, cfg: settings.Settings, env: ?*EnvMap) Error!Config {
    const policy_raw = cfg.raw("policy");
    const audit_raw = cfg.raw("audit");

    // `config.policy: false` switches the whole subsystem off before any
    // other key is consulted — `PolicyConfig::fromConfig`'s first branch.
    if (policy_raw) |p| {
        if (p == .bool and !p.bool) return applyEnv(allocator, Config.disabled(), env);
    }

    const policy: ?std.json.ObjectMap = if (policy_raw) |p|
        (if (p == .object) p.object else null)
    else
        null;
    const audit: ?std.json.ObjectMap = if (audit_raw) |a|
        (if (a == .object) a.object else null)
    else
        null;

    var out = Config.defaults();

    out.advisories = try advisoriesFrom(allocator, policy, audit);
    out.malware = try malwareFrom(allocator, policy);
    out.abandoned = try abandonedFrom(allocator, policy, audit);
    out.cooldown = try cooldownFrom(allocator, policy);
    out.custom = try customFrom(allocator, policy);

    // `ignore-unreachable` under `policy` wins; the deprecated `audit` spelling
    // only ever covered the audit scope.
    if (policy) |p| {
        if (p.get("ignore-unreachable")) |v| {
            applyUnreachable(&out, v, false);
        } else if (audit) |a| {
            if (a.get("ignore-unreachable")) |v| applyUnreachable(&out, v, true);
        }
    } else if (audit) |a| {
        if (a.get("ignore-unreachable")) |v| applyUnreachable(&out, v, true);
    }

    return applyEnv(allocator, out, env);
}

fn applyUnreachable(out: *Config, v: std.json.Value, legacy: bool) void {
    switch (v) {
        .bool => |b| {
            if (legacy) {
                // `audit.ignore-unreachable: true` was ONLY ever about `audit`.
                out.ignore_unreachable_audit = b;
                return;
            }
            out.ignore_unreachable_audit = b;
            out.ignore_unreachable_install = b;
            out.ignore_unreachable_update = b;
        },
        .array => |a| {
            out.ignore_unreachable_audit = false;
            out.ignore_unreachable_install = false;
            out.ignore_unreachable_update = false;
            for (a.items) |item| {
                if (item != .string) continue;
                if (std.mem.eql(u8, item.string, "audit")) out.ignore_unreachable_audit = true;
                if (std.mem.eql(u8, item.string, "install")) out.ignore_unreachable_install = true;
                if (std.mem.eql(u8, item.string, "update")) out.ignore_unreachable_update = true;
            }
        },
        else => {},
    }
}

fn sub(o: ?std.json.ObjectMap, key: []const u8) ?std.json.Value {
    const obj = o orelse return null;
    return obj.get(key);
}

fn boolAt(o: std.json.ObjectMap, key: []const u8, dflt: bool) bool {
    const v = o.get(key) orelse return dflt;
    return switch (v) {
        .bool => |b| b,
        .integer => |i| i != 0,
        .string => |s| std.mem.eql(u8, s, "1") or std.ascii.eqlIgnoreCase(s, "true"),
        else => dflt,
    };
}

fn auditAt(o: std.json.ObjectMap, key: []const u8, dflt: Audit) Error!Audit {
    const v = o.get(key) orelse return dflt;
    if (v != .string) return Error.BadPolicy;
    return auditOf(v.string) orelse {
        refusal = "policy.<list>.audit must be one of ignore, report, fail";
        return Error.BadPolicy;
    };
}

fn auditOf(s: []const u8) ?Audit {
    if (std.mem.eql(u8, s, "ignore")) return .ignore;
    if (std.mem.eql(u8, s, "report")) return .report;
    if (std.mem.eql(u8, s, "fail")) return .fail;
    return null;
}

fn scopeAt(o: std.json.ObjectMap, dflt: Scope) Error!Scope {
    const v = o.get("block-scope") orelse return dflt;
    if (v != .string) return Error.BadPolicy;
    if (std.mem.eql(u8, v.string, "all")) return .all;
    if (std.mem.eql(u8, v.string, "update")) return .update;
    if (std.mem.eql(u8, v.string, "install")) return .install;
    refusal = "policy.<list>.block-scope must be one of all, update, install";
    return Error.BadPolicy;
}

fn advisoriesFrom(
    allocator: std.mem.Allocator,
    policy: ?std.json.ObjectMap,
    audit: ?std.json.ObjectMap,
) Error!Advisories {
    // The deprecated `config.audit` only applies when `policy.advisories` is
    // absent AND `config.audit` is non-empty — `AdvisoriesPolicyConfig::fromRawConfig`.
    if (sub(policy, "advisories") == null) {
        if (audit) |a| {
            if (a.count() > 0) {
                const legacy = try legacyIgnore(allocator, a.get("ignore"));
                return .{
                    .list = .{
                        .name = "advisories",
                        .block = boolAt(a, "block-insecure", true),
                        .audit = .fail,
                        .scope = .update,
                        .ignore = legacy.packages,
                    },
                    .ignore_id = legacy.ids,
                    .ignore_severity = try legacyKeys(allocator, a.get("ignore-severity")),
                };
            }
        }
    }

    const raw = sub(policy, "advisories") orelse std.json.Value{ .object = .empty };
    if (raw == .bool and !raw.bool) {
        return .{ .list = .{ .name = "advisories", .block = false, .audit = .ignore, .scope = .update } };
    }
    const o = if (raw == .object) raw.object else std.json.ObjectMap.empty;

    return .{
        .list = .{
            .name = "advisories",
            .block = boolAt(o, "block", true),
            .audit = try auditAt(o, "audit", .fail),
            .scope = .update,
            .ignore = try ignoreRules(allocator, o.get("ignore")),
        },
        .ignore_id = try keyRules(allocator, o.get("ignore-id"), "ignore-id"),
        .ignore_severity = try keyRules(allocator, o.get("ignore-severity"), "ignore-severity"),
    };
}

fn malwareFrom(allocator: std.mem.Allocator, policy: ?std.json.ObjectMap) Error!List {
    const raw = sub(policy, "malware") orelse std.json.Value{ .object = .empty };
    if (raw == .bool and !raw.bool) {
        return .{ .name = "malware", .block = false, .audit = .ignore, .scope = .all };
    }
    const o = if (raw == .object) raw.object else std.json.ObjectMap.empty;
    return .{
        .name = "malware",
        .block = boolAt(o, "block", true),
        .audit = try auditAt(o, "audit", .fail),
        .scope = try scopeAt(o, .all),
        .ignore = try ignoreRules(allocator, o.get("ignore")),
    };
}

fn abandonedFrom(
    allocator: std.mem.Allocator,
    policy: ?std.json.ObjectMap,
    audit: ?std.json.ObjectMap,
) Error!List {
    if (sub(policy, "abandoned") == null) {
        if (audit) |a| {
            if (a.count() > 0) {
                return .{
                    .name = "abandoned",
                    .block = boolAt(a, "block-abandoned", false),
                    .audit = try auditAt(a, "abandoned", .fail),
                    .scope = .update,
                    .ignore = (try legacyIgnore(allocator, a.get("ignore-abandoned"))).packages,
                };
            }
        }
    }

    const raw = sub(policy, "abandoned") orelse std.json.Value{ .object = .empty };
    if (raw == .bool and !raw.bool) {
        return .{ .name = "abandoned", .block = false, .audit = .ignore, .scope = .update };
    }
    const o = if (raw == .object) raw.object else std.json.ObjectMap.empty;
    return .{
        .name = "abandoned",
        // The one built-in list whose `block` default is FALSE: an abandoned
        // package still works, it is merely unmaintained.
        .block = boolAt(o, "block", false),
        .audit = try auditAt(o, "audit", .fail),
        .scope = .update,
        .ignore = try ignoreRules(allocator, o.get("ignore")),
    };
}

fn cooldownFrom(allocator: std.mem.Allocator, policy: ?std.json.ObjectMap) Error!Cooldown {
    const raw = sub(policy, "cooldown") orelse std.json.Value{ .object = .empty };
    if (raw == .bool and !raw.bool) {
        return .{ .list = .{ .name = "cooldown", .block = false, .audit = .ignore, .scope = .update }, .period = null };
    }
    const o = if (raw == .object) raw.object else std.json.ObjectMap.empty;
    return .{
        .list = .{
            .name = "cooldown",
            .block = boolAt(o, "block", true),
            // The only built-in whose audit default is `ignore`: a release
            // being young is not a finding, it is a waiting period.
            .audit = try auditAt(o, "audit", .ignore),
            .scope = .update,
            .ignore = try ignoreRules(allocator, o.get("ignore")),
        },
        .period = try parseDuration(o.get("period")),
    };
}

fn customFrom(allocator: std.mem.Allocator, policy: ?std.json.ObjectMap) Error![]const Custom {
    const p = policy orelse return &.{};
    var out: std.ArrayList(Custom) = .empty;

    var it = p.iterator();
    while (it.next()) |e| {
        const name = e.key_ptr.*;
        if (util.contains(&builtin_names, name)) continue;
        if (util.contains(&non_list_keys, name)) continue;

        // Composer refuses these names outright rather than treating them as
        // custom lists, so that a future release can claim them.
        if (std.mem.startsWith(u8, name, "ignore")) {
            refusal = "a custom policy list may not start with \"ignore\" — that prefix is reserved";
            return Error.BadPolicy;
        }
        for ([_][]const u8{
            "package",  "packages", "license",     "licence",  "licenses",
            "licences", "support",  "maintenance", "security", "minimum-release-age",
        }) |reserved| {
            if (std.mem.eql(u8, name, reserved)) {
                refusal = "that custom policy list name is reserved for future use";
                return Error.BadPolicy;
            }
        }

        const raw = e.value_ptr.*;
        if (raw == .bool and !raw.bool) continue;
        const o = if (raw == .object) raw.object else std.json.ObjectMap.empty;

        var sources: usize = 0;
        if (o.get("sources")) |s| {
            if (s == .array) sources = s.array.items.len;
        }

        try out.append(allocator, .{
            .list = .{
                .name = name,
                .block = boolAt(o, "block", true),
                .audit = try auditAt(o, "audit", .fail),
                // A custom list defaults to `update`, unlike malware's `all`.
                .scope = try scopeAt(o, .update),
                .ignore = try ignoreRules(allocator, o.get("ignore")),
            },
            .sources = sources,
        });
    }

    return out.toOwnedSlice(allocator);
}

const LegacyIgnore = struct { packages: []const IgnoreRule, ids: []const KeyRule };

/// `config.audit.ignore` — one list holding both package names and advisory
/// ids, told apart by the `/` a package name always has.
fn legacyIgnore(allocator: std.mem.Allocator, v: ?std.json.Value) Error!LegacyIgnore {
    var pkgs: std.ArrayList(IgnoreRule) = .empty;
    var ids: std.ArrayList(KeyRule) = .empty;
    const raw = v orelse return .{ .packages = &.{}, .ids = &.{} };

    switch (raw) {
        .array => |a| for (a.items) |item| {
            if (item != .string) continue;
            if (std.mem.indexOfScalar(u8, item.string, '/') != null) {
                try pkgs.append(allocator, .{ .pattern = item.string });
            } else {
                try ids.append(allocator, .{ .key = item.string });
            }
        },
        .object => |o| {
            var it = o.iterator();
            while (it.next()) |e| {
                const apply = try legacyApply(e.value_ptr.*);
                if (std.mem.indexOfScalar(u8, e.key_ptr.*, '/') != null) {
                    try pkgs.append(allocator, .{
                        .pattern = e.key_ptr.*,
                        .reason = apply.reason,
                        .on_block = apply.on_block,
                        .on_audit = apply.on_audit,
                    });
                } else {
                    try ids.append(allocator, .{
                        .key = e.key_ptr.*,
                        .reason = apply.reason,
                        .on_block = apply.on_block,
                        .on_audit = apply.on_audit,
                    });
                }
            }
        },
        else => {},
    }

    return .{
        .packages = try pkgs.toOwnedSlice(allocator),
        .ids = try ids.toOwnedSlice(allocator),
    };
}

fn legacyKeys(allocator: std.mem.Allocator, v: ?std.json.Value) Error![]const KeyRule {
    return keyRules(allocator, v, "ignore-severity");
}

const Applied = struct { reason: ?[]const u8, on_block: bool, on_audit: bool };

/// `apply: audit|block|all` on a legacy ignore entry. An unknown value is
/// refused, as `parseLegacySingleIgnore` refuses it.
fn legacyApply(v: std.json.Value) Error!Applied {
    return switch (v) {
        .string => |s| .{ .reason = s, .on_block = true, .on_audit = true },
        .object => |o| blk: {
            var on_block = true;
            var on_audit = true;
            if (o.get("apply")) |a| {
                if (a != .string) return Error.BadPolicy;
                if (std.mem.eql(u8, a.string, "audit")) {
                    on_block = false;
                } else if (std.mem.eql(u8, a.string, "block")) {
                    on_audit = false;
                } else if (!std.mem.eql(u8, a.string, "all")) {
                    refusal = "an ignore entry's \"apply\" must be audit, block or all";
                    return Error.BadPolicy;
                }
            }
            const reason: ?[]const u8 = if (o.get("reason")) |r|
                (if (r == .string) r.string else null)
            else
                null;
            break :blk .{ .reason = reason, .on_block = on_block, .on_audit = on_audit };
        },
        else => .{ .reason = null, .on_block = true, .on_audit = true },
    };
}

/// `policy.<list>.ignore` — four shapes, all of them in the schema.
fn ignoreRules(allocator: std.mem.Allocator, v: ?std.json.Value) Error![]const IgnoreRule {
    var out: std.ArrayList(IgnoreRule) = .empty;
    const raw = v orelse return &.{};

    switch (raw) {
        // `["vendor/a", "vendor/b"]`
        .array => |a| for (a.items) |item| {
            if (item != .string) {
                refusal = "a policy ignore list may only hold package names";
                return Error.BadPolicy;
            }
            try out.append(allocator, .{ .pattern = item.string });
        },
        .object => |o| {
            var it = o.iterator();
            while (it.next()) |e| {
                const name = e.key_ptr.*;
                switch (e.value_ptr.*) {
                    // `{"vendor/a": null}` and `{"vendor/a": "why"}`
                    .null => try out.append(allocator, .{ .pattern = name }),
                    .string => |s| try out.append(allocator, .{ .pattern = name, .reason = s }),
                    // `{"vendor/a": {"constraint": "<2", "reason": "…"}}`
                    .object => |ro| try out.append(allocator, try ruleObject(allocator, name, ro)),
                    // `{"vendor/a": [{…}, {…}]}` — several rules for one name.
                    .array => |ra| for (ra.items) |one| {
                        if (one != .object) {
                            refusal = "a policy ignore rule list may only hold rule objects";
                            return Error.BadPolicy;
                        }
                        try out.append(allocator, try ruleObject(allocator, name, one.object));
                    },
                    else => {
                        refusal = "a policy ignore entry must be null, a reason, a rule object or a list of rule objects";
                        return Error.BadPolicy;
                    },
                }
            }
        },
        else => {
            refusal = "policy.<list>.ignore must be an array or an object";
            return Error.BadPolicy;
        },
    }

    return out.toOwnedSlice(allocator);
}

fn ruleObject(allocator: std.mem.Allocator, name: []const u8, o: std.json.ObjectMap) Error!IgnoreRule {
    var rule: IgnoreRule = .{ .pattern = name };
    if (o.get("constraint")) |c| {
        if (c != .string) return Error.BadPolicy;
        rule.version = constraint.parse(allocator, c.string) catch {
            refusal = "a policy ignore rule's \"constraint\" is not a valid version constraint";
            return Error.BadPolicy;
        };
    }
    if (o.get("reason")) |r| {
        if (r == .string) rule.reason = r.string;
    }
    rule.on_block = boolAt(o, "on-block", true);
    rule.on_audit = boolAt(o, "on-audit", true);
    return rule;
}

/// `ignore-id` / `ignore-severity` — a list of keys, or a map of key to reason
/// or rule object.
fn keyRules(allocator: std.mem.Allocator, v: ?std.json.Value, what: []const u8) Error![]const KeyRule {
    var out: std.ArrayList(KeyRule) = .empty;
    const raw = v orelse return &.{};

    switch (raw) {
        .array => |a| for (a.items) |item| {
            if (item != .string) {
                refusal = what;
                return Error.BadPolicy;
            }
            try out.append(allocator, .{ .key = item.string });
        },
        .object => |o| {
            var it = o.iterator();
            while (it.next()) |e| {
                const key = e.key_ptr.*;
                switch (e.value_ptr.*) {
                    .null => try out.append(allocator, .{ .key = key }),
                    .string => |s| try out.append(allocator, .{ .key = key, .reason = s }),
                    .object => |ro| try out.append(allocator, .{
                        .key = key,
                        .reason = if (ro.get("reason")) |r| (if (r == .string) r.string else null) else null,
                        .on_block = boolAt(ro, "on-block", true),
                        .on_audit = boolAt(ro, "on-audit", true),
                    }),
                    else => {
                        refusal = what;
                        return Error.BadPolicy;
                    },
                }
            }
        },
        else => {
            refusal = what;
            return Error.BadPolicy;
        },
    }

    return out.toOwnedSlice(allocator);
}

/// `policy.cooldown.period` — an integer of seconds, or `<n> <unit>`.
///
/// Composer's grammar exactly (`CooldownPolicyConfig::parseDuration`): null,
/// `""`, `0` and `"0"` all mean no cooldown; a bare integer string is seconds;
/// `7 days` / `24 hours` / `1 week` are the only phrases. A float, a negative
/// and `tomorrow` are REFUSED rather than read as zero, because reading an
/// unparseable period as "no cooldown" silently removes the gate.
pub fn parseDuration(v: ?std.json.Value) Error!?i64 {
    const raw = v orelse return null;
    switch (raw) {
        .null => return null,
        .integer => |i| {
            if (i < 0) {
                refusal = "policy.cooldown.period cannot be negative";
                return Error.BadPolicy;
            }
            return if (i == 0) null else i;
        },
        .float => {
            refusal = "policy.cooldown.period must be whole seconds or a phrase like \"7 days\"";
            return Error.BadPolicy;
        },
        .string => |s| return parseDurationText(s),
        else => {
            refusal = "policy.cooldown.period must be a string, an integer or null";
            return Error.BadPolicy;
        },
    }
}

pub fn parseDurationText(s: []const u8) Error!?i64 {
    if (s.len == 0 or std.mem.eql(u8, s, "0")) return null;

    var all_digits = true;
    for (s) |c| {
        if (!std.ascii.isDigit(c)) {
            all_digits = false;
            break;
        }
    }
    if (all_digits) {
        const n = std.fmt.parseInt(i64, s, 10) catch {
            refusal = "policy.cooldown.period is not a number of seconds";
            return Error.BadPolicy;
        };
        return if (n == 0) null else n;
    }

    // `<digits><space?><unit><s?>`, and nothing else. Composer rejects
    // `1.5 days` and every relative phrase.
    var i: usize = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {}
    if (i == 0) {
        refusal = "policy.cooldown.period must be whole seconds or a phrase like \"7 days\", \"24 hours\", \"1 week\"";
        return Error.BadPolicy;
    }
    const count = std.fmt.parseInt(i64, s[0..i], 10) catch {
        refusal = "policy.cooldown.period is not a number of seconds";
        return Error.BadPolicy;
    };
    var unit = std.mem.trim(u8, s[i..], " \t");
    if (std.mem.endsWith(u8, unit, "s")) unit = unit[0 .. unit.len - 1];

    const seconds: i64 = if (std.mem.eql(u8, unit, "second"))
        1
    else if (std.mem.eql(u8, unit, "minute"))
        60
    else if (std.mem.eql(u8, unit, "hour"))
        3600
    else if (std.mem.eql(u8, unit, "day"))
        86400
    else if (std.mem.eql(u8, unit, "week"))
        604800
    else {
        refusal = "policy.cooldown.period must be whole seconds or a phrase like \"7 days\", \"24 hours\", \"1 week\"";
        return Error.BadPolicy;
    };

    const total = count * seconds;
    return if (total == 0) null else total;
}

// ── the environment ───────────────────────────────────────────────────────────

/// The `COMPOSER_POLICY*` family, applied after the config as Composer applies
/// it — each override replaces one field and leaves the rest of its list alone.
fn applyEnv(allocator: std.mem.Allocator, in: Config, env: ?*EnvMap) Error!Config {
    _ = allocator;
    var out = in;
    const e = env orelse return out;

    if (boolEnv(e, "COMPOSER_POLICY_ADVISORIES_BLOCK")) |b| out.advisories.list.block = b;
    if (boolEnv(e, "COMPOSER_POLICY_MALWARE_BLOCK")) |b| out.malware.block = b;

    // Two spellings, the second kept for the 2.10 name. `??` in Composer, so
    // the first that is SET wins rather than the last.
    if (boolEnv(e, "COMPOSER_POLICY_ABANDONED_BLOCK")) |b| {
        out.abandoned.block = b;
    } else if (boolEnv(e, "COMPOSER_SECURITY_BLOCKING_ABANDONED")) |b| {
        out.abandoned.block = b;
    }

    if (e.get("COMPOSER_AUDIT_ABANDONED")) |raw| {
        out.abandoned.audit = auditOf(raw) orelse {
            refusal = "COMPOSER_AUDIT_ABANDONED must be one of ignore, report, fail";
            return Error.BadPolicy;
        };
    }

    if (boolEnv(e, "COMPOSER_POLICY_COOLDOWN_BLOCK")) |b| out.cooldown.list.block = b;

    if (e.get("COMPOSER_POLICY_COOLDOWN_PERIOD")) |raw| {
        if (raw.len > 0) out.cooldown.period = try parseDurationText(raw);
    }

    return out;
}

/// `Platform::getBoolEnv` — null when unset, so an unset variable leaves the
/// config's own value alone rather than forcing it to false.
fn boolEnv(env: *EnvMap, key: []const u8) ?bool {
    const v = env.get(key) orelse return null;
    if (v.len == 0) return null;
    if (std.mem.eql(u8, v, "0") or std.ascii.eqlIgnoreCase(v, "false")) return false;
    return true;
}

// ── the gate ──────────────────────────────────────────────────────────────────

/// One advisory, reduced to what the gate needs.
pub const Finding = struct {
    id: []const u8 = "",
    cve: []const u8 = "",
    link: []const u8 = "",
    title: []const u8 = "",
    severity: []const u8 = "",
    affected: []const u8 = "",
    /// `reportedAt` — the date the advisory was published. Carried on the
    /// finding because `audit` prints it and `--format json` emits it; the
    /// policy gate itself never looks at it.
    reported_at: []const u8 = "",
    /// `sources` as it arrived, for `audit --format json` to emit verbatim.
    ///
    /// `remote_ids` below is the parsed-out `remoteId` list the gate matches
    /// `ignore-id` against; this is the whole array, because Composer's audit
    /// JSON reproduces every key a source carries and inventing that shape
    /// from `remote_ids` would drop the rest.
    sources: std.json.Value = .null,
    /// `sources[].remoteId` — one more key `ignore-id` may name.
    remote_ids: []const []const u8 = &.{},
    /// Composer's SecurityAdvisory rather than a PartialSecurityAdvisory: the
    /// advisory carries `title`, `sources` and `reportedAt`. A partial one has
    /// only its id and its ranges, so `audit` prints and ignores it as Composer
    /// does (no severity, CVE, or source checks, and no ignore reason).
    full: bool = true,
    /// `affectedVersions`, parsed once when the advisory was read.
    ///
    /// The gate asks "does this advisory cover this version" for every
    /// candidate of the package, and a long-lived package with an advisory
    /// against its whole 1.x line has two hundred of them.
    parsed: ?constraint.Constraint = null,
};

/// Which clock a cooldown decision was made against.
///
/// Composer says this out loud in the failure, because the two are not the same
/// guarantee: `published-time` is the repository's own record of when it started
/// serving the release, and `time` is whatever the package author put in the
/// metadata — which a malicious release can backdate.
pub const TimeSource = enum { published_time, time };

pub const Reason = union(enum) {
    advisories: []const Finding,
    abandoned: []const u8, // the replacement, or empty
    cooldown: struct {
        released_at: i64,
        available_in_seconds: i64,
        source: TimeSource,
    },
    /// A named filter list published by a repository — `malware`, and any
    /// custom list whose document this tool could read.
    /// `reason` and `url` are the matched entry's own, from the package
    /// document, when the install gate read them. Empty otherwise.
    filter_list: struct { list: []const u8, repository: []const u8, reason: []const u8 = "", url: []const u8 = "" },
    /// A list this tool cannot evaluate, blocking in this scope. Never
    /// permitted silently.
    unevaluable: struct { list: []const u8, why: []const u8 },
};

pub const Removal = struct {
    name: []const u8,
    version: []const u8,
    reason: Reason,

    /// Composer's `PolicyRemovalReason::getDescription`, which is the half of
    /// the sentence after "because it ".
    pub fn describe(self: Removal, allocator: std.mem.Allocator) ![]const u8 {
        return switch (self.reason) {
            .abandoned => |replacement| if (replacement.len > 0)
                try std.fmt.allocPrint(allocator, "is abandoned (the author points at {s})", .{replacement})
            else
                "is abandoned",
            .advisories => |list| blk: {
                var ids: std.ArrayList(u8) = .empty;
                for (list, 0..) |a, i| {
                    if (i > 0) try ids.appendSlice(allocator, "\", \"");
                    try ids.appendSlice(allocator, if (a.id.len > 0) a.id else a.cve);
                }
                break :blk try std.fmt.allocPrint(
                    allocator,
                    "is affected by security advisories (\"{s}\")",
                    .{ids.items},
                );
            },
            .cooldown => |c| try std.fmt.allocPrint(
                allocator,
                "is still in the cooldown period configured in \"policy.cooldown\" (available in {s}{s})",
                .{
                    try humanDuration(allocator, c.available_in_seconds),
                    if (c.source == .time)
                        ", based on the package-supplied time field as the repository provides no published-time"
                    else
                        "",
                },
            ),
            .filter_list => |f| blk: {
                const base = try std.fmt.allocPrint(
                    allocator,
                    "was flagged by the \"{s}\" filter list {s} publishes",
                    .{ f.list, f.repository },
                );
                if (f.reason.len == 0 and f.url.len == 0) break :blk base;
                break :blk try std.fmt.allocPrint(allocator, "{s}: \"{s}\" {s}", .{ base, f.reason, f.url });
            },
            .unevaluable => |u| try std.fmt.allocPrint(
                allocator,
                "is subject to the \"{s}\" policy list, which this tool CANNOT evaluate — {s}",
                .{ u.list, u.why },
            ),
        };
    }

    /// What to change to make this version installable, short of turning the
    /// policy off — Composer's `getRemedy`.
    pub fn remedy(self: Removal) []const u8 {
        return switch (self.reason) {
            .abandoned => "",
            .advisories => "To ignore the advisories, add their IDs to the \"policy.advisories.ignore-id\" config or add the package to \"policy.advisories.ignore\".",
            .cooldown => "To exempt the package from the cooldown policy, add it to the \"policy.cooldown.ignore\" config, or run the command with --no-cooldown for a one-off bypass.",
            // The entry's own `source`, `url` and `reason` live in the
            // repository's per-package document, which the summary this reads
            // does not carry — so the message says where to look rather than
            // inventing a reason.
            .filter_list => |f| if (f.reason.len > 0 or f.url.len > 0)
                "To ignore this entry for this package, add the package to the \"policy.malware.ignore\" config."
            else
                "The repository's own list entry carries the source and reason. To ignore filters for this package, add the package to that list's \"ignore\" config.",
            .unevaluable => "Run the command with --no-blocking to proceed without the gate, or use composer for the check itself.",
        };
    }

    /// The config key that turns the whole list off.
    pub fn offSwitch(self: Removal, allocator: std.mem.Allocator) ![]const u8 {
        return switch (self.reason) {
            .abandoned => "\"policy.abandoned.block\"",
            .advisories => "\"policy.advisories.block\"",
            .cooldown => "\"policy.cooldown.block\"",
            .filter_list => |f| try std.fmt.allocPrint(allocator, "\"policy.{s}.block\"", .{f.list}),
            .unevaluable => |u| try std.fmt.allocPrint(allocator, "\"policy.{s}.block\"", .{u.list}),
        };
    }
};

/// `<n> days <n> hours`, as `CooldownPolicyConfig::formatTimeUntilAvailable`
/// renders it: days and hours, or minutes when both are zero.
pub fn humanDuration(allocator: std.mem.Allocator, seconds: i64) ![]const u8 {
    const total = if (seconds < 0) 0 else seconds;
    const days = @divFloor(total, 86400);
    const hours = @divFloor(@mod(total, 86400), 3600);
    const minutes = @divFloor(@mod(total, 3600), 60);

    var out: std.ArrayList(u8) = .empty;
    if (days > 0) try out.print(allocator, "{d} day{s}", .{ days, if (days > 1) @as([]const u8, "s") else "" });
    if (hours > 0) {
        if (out.items.len > 0) try out.append(allocator, ' ');
        try out.print(allocator, "{d} hour{s}", .{ hours, if (hours > 1) @as([]const u8, "s") else "" });
    }
    if (out.items.len == 0 and minutes > 0) {
        try out.print(allocator, "{d} minute{s}", .{ minutes, if (minutes > 1) @as([]const u8, "s") else "" });
    }
    if (out.items.len == 0) return "less than a minute";
    return out.toOwnedSlice(allocator);
}

/// One candidate, as the gate sees it.
pub const Subject = struct {
    name: []const u8,
    version: []const u8,
    /// `abandoned` — `true` or a replacement package name.
    abandoned: ?[]const u8 = null,
    /// A branch rather than a release. Cooldown skips these: a branch has no
    /// publication date to be young relative to.
    is_dev: bool = false,
    /// The lock already holds this exact version and this run may not move it.
    /// Composer exempts locked packages from the advisory and cooldown filters.
    pinned: bool = false,
    /// `published-time`, seconds since the epoch. The repository's own record.
    published_at: ?i64 = null,
    /// `time`, seconds since the epoch. The package's own claim.
    released_at: ?i64 = null,
    /// The repository could not supply a `published-time` and did not waive
    /// `require-published-time`. Composer REFUSES the command in that case
    /// rather than fall back, because falling back silently weakens the gate.
    published_time_required: bool = false,
};

pub const Verdict = union(enum) {
    /// Keep the candidate.
    allow,
    /// Drop the candidate, and remember why.
    block: Removal,
    /// Stop the command: the cooldown cannot be decided for this package at
    /// all. Separate from `block` because it is not about this version being
    /// young — it is about not knowing.
    refuse: []const u8,
};

pub const Gate = struct {
    config: Config,
    /// Seconds since the epoch, taken once per run so that two candidates
    /// compared in the same resolution are compared against the same instant.
    now: i64,
    /// Which command this is. `update` covers `require` and `remove`.
    scope: Scope = .update,
    allocator: std.mem.Allocator,

    /// Does any list block at all? When nothing does, the resolver skips the
    /// advisory fetch entirely rather than paying for data it will not read.
    pub fn blocksAnything(self: Gate) bool {
        if (!self.config.enabled) return false;
        return self.config.advisories.list.blocksIn(self.scope) or
            self.config.abandoned.blocksIn(self.scope) or
            self.config.malware.blocksIn(self.scope) or
            self.config.cooldown.active(self.scope) or
            self.customBlocks() != null;
    }

    /// Does the advisory gate need advisory data for this run?
    ///
    /// Abandonment rides on the SAME filter in Composer: `SecurityAdvisoryPoolFilter`
    /// returns early when `advisories.block` is false, and the abandoned check
    /// lives inside it — so `policy.advisories.block: false` switches abandoned
    /// blocking off too even with `policy.abandoned.block: true`. Recorded
    /// against composer 2.11.2 rather than inferred; a "tidier" reading here
    /// would block a package Composer installs.
    pub fn needsAdvisories(self: Gate) bool {
        if (!self.config.enabled) return false;
        if (self.config.advisories.list.blocksIn(self.scope)) return true;
        // `--no-blocking` turns the GATE off, not the REPORT. MEASURED against
        // Composer 2.11.4 on a tree pinned to guzzlehttp/guzzle 6.5.0:
        // `composer update --no-blocking` still ends "Found 23 security
        // vulnerability advisories affecting 2 packages", because
        // `createPolicyConfig` and `createAuditConfig` are two separate calls
        // and `--no-blocking` touches only the first. Keying this on `block`
        // alone starved the audit of its data, so the one run where an
        // operator has deliberately waved packages through was the one run
        // that said nothing about them.
        //
        // The install scope is excluded on purpose: advisories are update-time
        // only (`supportsInstall`), and `install --audit` goes through
        // `advisory.audit`, which fetches for itself.
        if (self.scope == .install) return false;
        return self.config.advisories.list.audit != .ignore;
    }

    /// The first custom list that blocks in this scope and cannot be evaluated.
    pub fn customBlocks(self: Gate) ?Custom {
        if (self.config.custom_blocking_disabled) return null;
        for (self.config.custom) |c| {
            if (c.list.blocksIn(self.scope)) return c;
        }
        return null;
    }

    /// The verdict for one candidate.
    ///
    /// `findings` are the advisories the serving repository published for this
    /// package NAME; matching them against this VERSION happens here, with the
    /// same constraint algebra the resolver uses.
    pub fn check(self: Gate, s: Subject, findings: []const Finding) !Verdict {
        if (!self.config.enabled) return .allow;

        // Abandonment first, as `SecurityAdvisoryPoolFilter` orders it: a
        // package that is both abandoned and vulnerable is reported as
        // abandoned. Gated on advisories.block for the reason in
        // `needsAdvisories`.
        if (self.config.advisories.list.blocksIn(self.scope) and
            self.config.abandoned.blocksIn(self.scope))
        {
            if (s.abandoned) |replacement| {
                if (!self.config.abandoned.exempt(s.name, s.version)) {
                    return .{ .block = .{
                        .name = s.name,
                        .version = s.version,
                        .reason = .{ .abandoned = replacement },
                    } };
                }
            }
        }

        if (self.config.advisories.list.blocksIn(self.scope) and !s.pinned) {
            var matched: std.ArrayList(Finding) = .empty;
            for (findings) |f| {
                if (self.config.advisories.ignores(s.name, f)) continue;
                if (f.affected.len > 0) {
                    const c = f.parsed orelse constraint.parse(self.allocator, f.affected) catch continue;
                    if (!c.accepts(s.version)) continue;
                }
                try matched.append(self.allocator, f);
            }
            if (matched.items.len > 0) {
                return .{ .block = .{
                    .name = s.name,
                    .version = s.version,
                    .reason = .{ .advisories = try matched.toOwnedSlice(self.allocator) },
                } };
            }
        }

        if (self.config.cooldown.active(self.scope) and !s.pinned and !s.is_dev) {
            if (!self.config.cooldown.exempt(s.name, s.version)) {
                if (s.published_at == null and s.published_time_required) {
                    return .{ .refuse = try std.fmt.allocPrint(
                        self.allocator,
                        "{s} {s} has no published-time, so the cooldown policy configured in \"policy.cooldown\" cannot tell whether it is new or old. Make sure the repository provides publication times, or set \"require-published-time\": false on that repository to fall back to the package-supplied \"time\" field, which offers weaker protection.",
                        .{ s.name, s.version },
                    ) };
                }
                const source: TimeSource = if (s.published_at != null) .published_time else .time;
                if (s.published_at orelse s.released_at) |at| {
                    const period = self.config.cooldown.period orelse 0;
                    const cutoff = self.now - period;
                    if (at > cutoff) {
                        return .{ .block = .{
                            .name = s.name,
                            .version = s.version,
                            .reason = .{ .cooldown = .{
                                .released_at = at,
                                .available_in_seconds = at + period - self.now,
                                .source = source,
                            } },
                        } };
                    }
                }
            }
        }

        return .allow;
    }
};

// ── timestamps ────────────────────────────────────────────────────────────────

/// `published-time` / `time` as seconds since the epoch.
///
/// Composer's `Package::prepareDateString` — a string of digits is a unix
/// timestamp, anything else goes to `DateTimeImmutable` in UTC. Only the
/// RFC 3339 shape every repository actually writes is parsed here; an
/// unparseable value returns null, which makes the version UNDATED and
/// therefore outside the cooldown rather than inside it. That is Composer's
/// behaviour too (`getEffectiveDate` returning null keeps the package), and the
/// `require-published-time` refusal is what stops it from being a silent hole.
pub fn parseTime(v: ?std.json.Value) ?i64 {
    const raw = v orelse return null;
    return switch (raw) {
        .integer => |i| i,
        .string => |s| parseTimeText(s),
        else => null,
    };
}

pub fn parseTimeText(s: []const u8) ?i64 {
    if (s.len == 0) return null;

    var digits = true;
    for (s) |c| {
        if (!std.ascii.isDigit(c)) {
            digits = false;
            break;
        }
    }
    if (digits) return std.fmt.parseInt(i64, s, 10) catch null;

    // `YYYY-MM-DDTHH:MM:SS` with an optional offset, and the `YYYY-MM-DD HH:MM:SS`
    // spelling Satis writes.
    if (s.len < 19) return null;
    const year = std.fmt.parseInt(i32, s[0..4], 10) catch return null;
    if (s[4] != '-' or s[7] != '-') return null;
    const month = std.fmt.parseInt(u8, s[5..7], 10) catch return null;
    const day = std.fmt.parseInt(u8, s[8..10], 10) catch return null;
    if (s[10] != 'T' and s[10] != ' ') return null;
    const hour = std.fmt.parseInt(u8, s[11..13], 10) catch return null;
    if (s[13] != ':' or s[16] != ':') return null;
    const minute = std.fmt.parseInt(u8, s[14..16], 10) catch return null;
    const second = std.fmt.parseInt(u8, s[17..19], 10) catch return null;
    if (month < 1 or month > 12 or day < 1 or day > 31) return null;

    var epoch = daysFromCivil(year, month, day) * 86400 +
        @as(i64, hour) * 3600 + @as(i64, minute) * 60 + @as(i64, second);

    // A trailing offset, `+02:00` / `-0500` / `Z`. Dropping it would move a
    // release by up to half a day, which at the edge of a cooldown window is
    // the difference between blocked and allowed.
    const rest = s[19..];
    if (rest.len >= 6 and (rest[0] == '+' or rest[0] == '-')) {
        const oh = std.fmt.parseInt(i64, rest[1..3], 10) catch 0;
        const om = std.fmt.parseInt(i64, rest[4..6], 10) catch 0;
        const offset = oh * 3600 + om * 60;
        epoch += if (rest[0] == '+') -offset else offset;
    } else if (rest.len >= 5 and (rest[0] == '+' or rest[0] == '-')) {
        const oh = std.fmt.parseInt(i64, rest[1..3], 10) catch 0;
        const om = std.fmt.parseInt(i64, rest[3..5], 10) catch 0;
        const offset = oh * 3600 + om * 60;
        epoch += if (rest[0] == '+') -offset else offset;
    }

    return epoch;
}

/// Howard Hinnant's civil-to-days, which is the standard way to do this without
/// a timezone database. Correct for every proleptic Gregorian date.
fn daysFromCivil(y_in: i32, m: u8, d: u8) i64 {
    var y: i64 = y_in;
    if (m <= 2) y -= 1;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp: i64 = @mod(@as(i64, m) + 9, 12);
    const doy = @divFloor(153 * mp + 2, 5) + @as(i64, d) - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

/// The wall clock, in seconds since the epoch.
pub fn nowSeconds(io: Io) i64 {
    const ns = std.Io.Timestamp.now(io, .real).nanoseconds;
    return @intCast(@divFloor(ns, std.time.ns_per_s));
}

// ── advisory data from a repository ───────────────────────────────────────────

/// What a `composer` repository publishes about advisories and filter lists.
///
/// Read from its `packages.json` a second time rather than from
/// `packagist.Protocol`, which models the LAYOUT keys and nothing else. One
/// request per repository per run, cached beside the metadata.
///
/// `Protocol` used to record `security-advisories` and `filter` as
/// understood-but-not-acted-on, and this comment used to say so. Both are acted
/// on — by this function, by `filterDocOf`, by the resolve gate and by
/// `audit` — so both have been taken out of that list; `compat` no longer tells
/// an operator their advisory and malware data is ignored.
/// How long a policy document is trusted, in seconds.
///
/// Shorter than an archive's lifetime and shorter than a repository's layout:
/// an advisory is published between one resolve and the next, and a gate
/// reading an hour-old list is a gate that misses this morning's CVE.
pub const document_ttl_seconds: i64 = 3600;

pub const RepoPolicy = struct {
    /// `security-advisories.api-url`, canonicalised. Empty when absent.
    advisory_api: []const u8 = "",
    /// `security-advisories.metadata` — advisories ride along in each package's
    /// own metadata document.
    advisory_metadata: bool = false,
    /// The repository advertises a filter list this tool cannot evaluate, and
    /// this is its `summary-url` (empty when it publishes none).
    filter_summary: []const u8 = "",
    /// Which filter lists it advertises — `malware`, and whatever else. Only the
    /// ones Composer would read: an object `enabled` that is truthy, minus what
    /// the project switched off. See `filterInfoOf`.
    filter_lists: []const []const u8 = &.{},
    /// `filter.api-url`. Non-empty means the repository answers its list over an
    /// endpoint this tool does not ask, so a run that would USE the list must
    /// refuse rather than read the summary instead. The caller decides, because
    /// only it knows whether the list is in scope.
    filter_api: []const u8 = "",
    /// `metadata-url` from the same document, canonicalised: the template a
    /// package document is fetched from, and the document a summary hit is
    /// confirmed against. Empty when absent.
    metadata_url: []const u8 = "",
    /// `require-published-time` on the repository ENTRY (not the served
    /// document): false waives the cooldown's demand for a publication time.
    requires_published_time: bool = true,
};

/// Read a repository's `packages.json` for its policy-relevant keys.
pub fn repoPolicy(
    allocator: std.mem.Allocator,
    io: Io,
    cache_dir: []const u8,
    repo_url: []const u8,
    ttl_seconds: i64,
    /// `repositories[].filter` from the project's own manifest entry — the
    /// switch that turns this repository's lists, or all of them, off. Passed in
    /// because it is the PROJECT speaking, not the repository: it is not in the
    /// document this function fetches.
    user_filter: ?std.json.Value,
) !RepoPolicy {
    const base = util.trimSlash(repo_url);
    const body = try cachedDocument(allocator, io, cache_dir, base, "packages.json", ttl_seconds);
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, body, .{}) catch
        return RepoPolicy{};
    if (parsed != .object) return RepoPolicy{};

    var out: RepoPolicy = .{};

    if (parsed.object.get("security-advisories")) |sa| {
        if (sa == .object) {
            // Composer reads `metadata` as a PHP truth value, not as a JSON bool.
            if (sa.object.get("metadata")) |m| out.advisory_metadata = truthy(m);
            if (sa.object.get("api-url")) |u| {
                if (u == .string) out.advisory_api = try absoluteUrl(allocator, base, u.string);
            }
        }
    }

    if (parsed.object.get("metadata-url")) |m| {
        if (m == .string and m.string.len > 0) out.metadata_url = try absoluteUrl(allocator, base, m.string);
    }

    // The SAME reader `filterDocOf` uses. This used to be a second copy with
    // its own defaults; see `filterInfoOf` for what that cost.
    const info = try filterInfoOf(allocator, base, parsed.object, user_filter);
    out.filter_summary = info.summary_url;
    out.filter_lists = info.lists;
    out.filter_api = info.api_url;

    return out;
}

/// The packages a repository's filter list names, as `name => constraint`.
///
/// This is Composer's `loadFilterSummary`, and it only NARROWS the candidates:
/// Composer's `getFilter` then reads each candidate's package document, and a
/// summary hit that the document does not confirm blocks nothing. Both gates
/// confirm through `confirmMalware`, so the summary is never the answer alone.
pub const FilterSummary = struct {
    entries: []const Entry = &.{},

    pub const Entry = struct {
        list: []const u8,
        name: []const u8,
        affected: []const u8,
    };

    pub fn matches(
        self: FilterSummary,
        allocator: std.mem.Allocator,
        list: []const u8,
        name: []const u8,
        version: []const u8,
    ) ?Entry {
        for (self.entries) |e| {
            if (!std.mem.eql(u8, e.list, list)) continue;
            if (!std.ascii.eqlIgnoreCase(e.name, name)) continue;
            if (e.affected.len == 0) return e;
            const c = constraint.parse(allocator, e.affected) catch return e;
            if (c.accepts(version)) return e;
        }
        return null;
    }
};

pub fn filterSummary(
    allocator: std.mem.Allocator,
    io: Io,
    cache_dir: []const u8,
    repo_url: []const u8,
    summary_url: []const u8,
    ttl_seconds: i64,
) !FilterSummary {
    const body = try cachedUrl(
        allocator,
        io,
        cache_dir,
        util.trimSlash(repo_url),
        "filter-summary.json",
        summary_url,
        ttl_seconds,
    );
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, body, .{}) catch
        return error.MalformedFilterSummary;
    if (parsed != .object) return error.MalformedFilterSummary;
    const filter = parsed.object.get("filter") orelse return error.MalformedFilterSummary;
    if (filter != .object) return error.MalformedFilterSummary;

    var out: std.ArrayList(FilterSummary.Entry) = .empty;
    var lists = filter.object.iterator();
    while (lists.next()) |l| {
        if (l.value_ptr.* != .object) continue;
        var pkgs = l.value_ptr.object.iterator();
        while (pkgs.next()) |p| {
            try out.append(allocator, .{
                .list = l.key_ptr.*,
                .name = p.key_ptr.*,
                .affected = if (p.value_ptr.* == .string) p.value_ptr.string else "",
            });
        }
    }
    return .{ .entries = try out.toOwnedSlice(allocator) };
}

// ── the install scope ─────────────────────────────────────────────────────────
//
// `composer install` from a lock builds a different filter pool from
// `composer update`. Composer's `Installer::doInstall` passes
// `createFilterListPoolFilter(BLOCK_SCOPE_INSTALL)` and nothing else: no
// `SecurityAdvisoryPoolFilter` and no `CooldownPoolFilter`. `doUpdate` passes
// the update filter plus both of those. Which lists the install pool keeps is
// `ListPolicyConfig::shouldBlock('install')`, which is false unless the list
// overrides `supportsInstallBlockScope()`. Only `MalwarePolicyConfig` and
// `CustomListPolicyConfig` override it, and then `block-scope` must be `all` or
// `install`. Malware defaults to `all`, so it blocks an install. A custom list
// defaults to `update`, so it does not.
//
// The filter list is not per source. `FilterListProviderSet` asks EVERY
// repository that `hasFilter()` for EVERY package in the pool, so a locked
// package is checked against all the repositories' summaries and the lock never
// has to say which repository a package came from. The lock does not record
// that, and nothing here depends on it.

/// A composer repository the install consults for its filter lists.
pub const InstallRepo = struct {
    label: []const u8,
    url: []const u8,
    /// `repositories[].filter` as declared: Composer's per-repository switch
    /// for its own advertised lists. Null when absent.
    user_filter: ?std.json.Value = null,
};

/// `^https?://(?:[a-z0-9-.]+\.)?packagist.org(/|$)`, Composer's test for "this
/// declaration IS packagist". Same rule as resolve.zig's private copy.
pub fn isPackagistUrl(url: []const u8) bool {
    const rest = if (std.mem.startsWith(u8, url, "https://"))
        url["https://".len..]
    else if (std.mem.startsWith(u8, url, "http://"))
        url["http://".len..]
    else
        return false;

    const host_end = std.mem.indexOfAny(u8, rest, "/?") orelse rest.len;
    const host = rest[0..host_end];
    return std.ascii.eqlIgnoreCase(host, "packagist.org") or
        std.ascii.endsWithIgnoreCase(host, ".packagist.org");
}

/// The composer repositories a `composer install` consults, in declaration
/// order, with the implicit packagist entry last when it is in the pool.
///
/// The same declaration rules as resolve.zig's `composerRemotes`: a disabled
/// entry is not consulted, a non-composer or url-less entry is not consulted,
/// and declaring packagist's own url takes the place of the implicit entry.
pub fn installRepos(allocator: std.mem.Allocator, repos: []const manifest.Repo) ![]InstallRepo {
    var out: std.ArrayList(InstallRepo) = .empty;
    var packagist_suppressed = false;
    for (repos) |entry| {
        if (entry.isDisabled()) {
            if (std.ascii.eqlIgnoreCase(entry.disabled_name, "packagist.org") or
                std.ascii.eqlIgnoreCase(entry.disabled_name, "packagist"))
            {
                packagist_suppressed = true;
            }
            continue;
        }
        if (entry.kind != .composer or entry.url.len == 0) continue;
        if (isPackagistUrl(entry.url)) packagist_suppressed = true;
        try out.append(allocator, .{
            .label = entry.label(),
            .url = entry.url,
            .user_filter = if (entry.raw) |raw| (if (raw == .object) raw.object.get("filter") else null) else null,
        });
    }
    if (!packagist_suppressed) {
        try out.append(allocator, .{ .label = "packagist.org", .url = packagist.default_repo });
    }
    return out.toOwnedSlice(allocator);
}

/// Composer's PHP truthiness for a decoded JSON value. Used for `enabled` and
/// `metadata`, where a wrong answer decides whether a list is read at all, so
/// an unknown shape must not be read as false silently.
fn truthy(v: ?std.json.Value) bool {
    const x = v orelse return false;
    return switch (x) {
        .null => false,
        .bool => |b| b,
        .integer => |i| i != 0,
        .float => |f| f != 0,
        .number_string => |s| !(s.len == 0 or std.mem.eql(u8, s, "0")),
        .string => |s| !(s.len == 0 or std.mem.eql(u8, s, "0")),
        .array => |a| a.items.len > 0,
        .object => |o| o.count() > 0,
    };
}

/// A repository's `filter` block, as Composer reads it.
///
/// ## Why this exists
///
/// There used to be TWO readers of this block and they disagreed. `filterDocOf`
/// (install, audit) applied Composer's rules; `repoPolicy` (update) had its own
/// copy that defaulted a list's `enabled` to TRUE, never looked at `metadata` or
/// `api-url`, ignored the project's own `repositories[].filter` switch, and took
/// `summary-url: ""` for a url. So one document produced two different policies
/// depending on which command read it: `ppkg update` enforced lists that
/// `ppkg audit` ignored on the same project, and an operator's explicit opt-out
/// was honoured by two surfaces out of three.
///
/// Both now read it here. The rules are `ComposerRepositoryFilterInformation`:
///
///   * a list is kept only when its config is an OBJECT whose `enabled` is
///     truthy — `!is_array($config) || !(bool) ($config['enabled'] ?? false)`
///     drops it, so the default is OFF and a non-object config is not a list;
///   * `summary-url` and `api-url` count only when present AND non-empty
///     (`is_string(...) && ... !== ''`);
///   * `metadata` is `(bool) ($data['metadata'] ?? false)`, and `hasFilter()` is
///     false without it whatever else the block says.
pub const FilterInfo = struct {
    /// `filter.metadata`. Without it the repository is not a filter provider.
    metadata: bool = false,
    /// The lists whose `enabled` is truthy, minus the ones the project switched
    /// off, in document order.
    lists: []const []const u8 = &.{},
    /// `filter.summary-url`, absolute. Empty when absent or empty.
    summary_url: []const u8 = "",
    /// `filter.api-url`, absolute. Empty when absent or empty.
    ///
    /// Not fetched: Composer POSTs to it and then never reads the summary, and
    /// this tool reads only the summary, so the two would answer differently.
    /// Each caller refuses on it at the point where it knows whether the list
    /// would have been used at all.
    api_url: []const u8 = "",
};

/// Read the `filter` block of a root document, with the project's own switches
/// applied. `root` is the whole packages.json object; `base` is the repository
/// url that a relative `summary-url` is resolved against.
pub fn filterInfoOf(
    allocator: std.mem.Allocator,
    base: []const u8,
    root: std.json.ObjectMap,
    user_filter: ?std.json.Value,
) !FilterInfo {
    // `repositories[].filter`, read as `parseUserFilterConfig` reads it.
    // `false` switches the whole repository's filter off; an object switches
    // single lists off by name; anything else is a refusal, because Composer
    // refuses to run with it.
    var user_disabled: []const []const u8 = &.{};
    if (user_filter) |uf| switch (uf) {
        .null => {},
        .bool => |b| {
            if (!b) return .{};
        },
        .object => |o| {
            var it = o.iterator();
            while (it.next()) |e| {
                if (e.key_ptr.len == 0) return FilterReadError.UnsupportedFilterConfig;
                if (e.value_ptr.* != .bool) return FilterReadError.UnsupportedFilterConfig;
                if (!e.value_ptr.bool) {
                    user_disabled = try appendStr(allocator, user_disabled, e.key_ptr.*);
                }
            }
        },
        .array => |a| if (a.items.len > 0) return FilterReadError.UnsupportedFilterConfig,
        else => return FilterReadError.UnsupportedFilterConfig,
    };

    const filter = root.get("filter") orelse return .{};
    if (filter != .object) return .{};
    // `hasFilter()` is false without `metadata`, whatever else is declared.
    if (!truthy(filter.object.get("metadata"))) return .{};

    var out: FilterInfo = .{ .metadata = true };

    var names: std.ArrayList([]const u8) = .empty;
    if (filter.object.get("lists")) |l| {
        if (l == .object) {
            var it = l.object.iterator();
            while (it.next()) |e| {
                // Default OFF, and a config that is not an object is not a list.
                if (e.value_ptr.* != .object) continue;
                if (!truthy(e.value_ptr.object.get("enabled"))) continue;
                if (util.contains(user_disabled, e.key_ptr.*)) continue;
                try names.append(allocator, e.key_ptr.*);
            }
        }
    }
    out.lists = try names.toOwnedSlice(allocator);

    if (filter.object.get("summary-url")) |u| {
        if (u == .string and u.string.len > 0) {
            out.summary_url = try absoluteUrl(allocator, base, u.string);
        }
    }
    if (filter.object.get("api-url")) |u| {
        if (u == .string and u.string.len > 0) {
            out.api_url = try absoluteUrl(allocator, base, u.string);
        }
    }
    return out;
}

/// What one repository's packages.json says about its malware list.
pub const FilterDoc = struct {
    /// The repository advertises `malware` as an enabled list that Composer
    /// would read.
    malware: bool = false,
    /// `filter.summary-url`, absolute. Empty when absent.
    summary_url: []const u8 = "",
    /// The repository's `metadata-url` template, absolute, with `%package%`.
    /// Empty when absent. The package document that confirms a summary hit.
    metadata_url: []const u8 = "",
};

/// Why a repository's filter data, or one package document, could not be read
/// as Composer reads it. Every one of these refuses the install. A transport
/// failure is NOT in this set: it is `fetch.Error`, and `ignore-unreachable`
/// decides it.
pub const FilterReadError = error{
    MalformedPackagesJson,
    UnsupportedFilterConfig,
    UnverifiedFilterApi,
    MalformedFilterSummary,
    MalformedPackageDocument,
    UnverifiedEntry,
    /// A summary named a version, and the repository has no `metadata-url`
    /// from which its package document could be fetched. Composer's
    /// `startCachedAsyncDownload` throws in the same case.
    NoMetadataUrl,
};

/// Read a repository's filter data from its packages.json document, given as
/// text. Pure: the caller fetches. Mirrors Composer's `ComposerRepository`
/// `hasFilter()` and `getFilterLists()`, and `parseUserFilterConfig`.
pub fn filterDocOf(allocator: std.mem.Allocator, body: []const u8, repo: InstallRepo) !FilterDoc {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, body, .{}) catch
        return FilterReadError.MalformedPackagesJson;
    if (parsed != .object) return FilterReadError.MalformedPackagesJson;

    const info = try filterInfoOf(allocator, repo.url, parsed.object, repo.user_filter);
    // Only the `malware` list decides an install. A repository may advertise
    // others; `advisory.zig` reports those, and `repoPolicy` carries their names.
    if (!util.contains(info.lists, "malware")) return .{};

    // Checked only now, with the malware list known to be in play: a repository
    // whose list this run would not have read is not refused for the shape of an
    // endpoint nobody was going to ask.
    if (info.api_url.len > 0) return FilterReadError.UnverifiedFilterApi;

    var metadata: []const u8 = "";
    if (parsed.object.get("metadata-url")) |m| {
        if (m == .string and m.string.len > 0) metadata = try absoluteUrl(allocator, repo.url, m.string);
    }
    return .{ .malware = true, .summary_url = info.summary_url, .metadata_url = metadata };
}

fn appendStr(allocator: std.mem.Allocator, list: []const []const u8, s: []const u8) ![]const []const u8 {
    const out = try allocator.alloc([]const u8, list.len + 1);
    @memcpy(out[0..list.len], list);
    out[list.len] = s;
    return out;
}

/// A locked package, as the install gate sees it.
pub const Pkg = struct { name: []const u8, version: []const u8 };

/// The malware verdicts for one install, decided before anything is written.
pub const InstallLists = struct {
    /// Every locked version a filter list blocks, each with the repository
    /// whose summary named it and whose package document confirmed it.
    blocked: []const Removal = &.{},
    /// Repositories whose filter data could not be fetched, and which
    /// `policy.ignore-unreachable` tolerates for install. Reported, not silent.
    unreachable_repos: []const []const u8 = &.{},
    /// A reason the install must not proceed. Empty when it may.
    refusal: []const u8 = "",
};

/// The package-document URL for one name: the repository's `metadata-url`
/// template with `%package%` replaced by the lowercased name, as Composer does.
fn metadataUrlFor(allocator: std.mem.Allocator, template: []const u8, name: []const u8) ![]const u8 {
    const lower = try std.ascii.allocLowerString(allocator, name);
    return std.mem.replaceOwned(u8, allocator, template, "%package%", lower);
}

/// The cache leaf for one package document. A `~` is not a legal package-name
/// character, so the mapping cannot collide with another name.
fn metaLeaf(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    const lower = try std.ascii.allocLowerString(allocator, name);
    const out = try std.fmt.allocPrint(allocator, "p-{s}.json", .{lower});
    for (out) |*c| if (c.* == '/') {
        c.* = '~';
    };
    return out;
}

/// Whether a package document lists this exact version as malware.
///
/// Mirrors `FilterListEntryBuilder::build` for one package: an entry counts when
/// it has a `constraint` and the version satisfies it. An entry that names a
/// DIFFERENT package is refused rather than followed, because Composer would
/// block that other package with it and this tool cannot yet say what that
/// means. A document that does not parse, or a constraint that does not, is
/// refused too: Composer fails on both.
pub const MalwareEntry = struct { reason: []const u8 = "", url: []const u8 = "" };

pub fn malwareEntryConfirms(allocator: std.mem.Allocator, body: []const u8, name: []const u8, version: []const u8) !?MalwareEntry {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, body, .{}) catch
        return FilterReadError.MalformedPackageDocument;
    if (parsed != .object) return FilterReadError.MalformedPackageDocument;
    const filter = parsed.object.get("filter") orelse return null;
    if (filter != .object) return null;
    const malware = filter.object.get("malware") orelse return null;
    if (malware != .array) return null;

    for (malware.array.items) |item| {
        if (item != .object) continue;
        const c = item.object.get("constraint") orelse continue;
        if (c == .null) continue;
        if (c != .string) return FilterReadError.MalformedPackageDocument;
        if (item.object.get("package")) |p| {
            if (p == .null) {} else if (p != .string or !std.ascii.eqlIgnoreCase(p.string, name)) {
                return FilterReadError.UnverifiedEntry;
            }
        }
        const cons = constraint.parse(allocator, c.string) catch return FilterReadError.MalformedPackageDocument;
        if (cons.accepts(version)) return .{
            .reason = strField(item.object, "reason"),
            .url = strField(item.object, "url"),
        };
    }
    return null;
}

/// The package document for one name, fetched through the policy cache.
///
/// The single fetch-and-cache both the install and the update gate use to read
/// a package's own document. The cache leaf is `p-{name}.json` under the
/// repository's policy directory, so a stale copy is served when the network
/// fails, as every policy document is.
pub fn packageDocument(
    allocator: std.mem.Allocator,
    io: Io,
    cache_dir: []const u8,
    repo_base: []const u8,
    metadata_template: []const u8,
    name: []const u8,
    ttl_seconds: i64,
) ![]const u8 {
    const base = util.trimSlash(repo_base);
    const url = try metadataUrlFor(allocator, metadata_template, name);
    const leaf = try metaLeaf(allocator, name);
    return cachedUrl(allocator, io, cache_dir, base, leaf, url, ttl_seconds);
}

/// Composer's second step for a `malware` summary hit: fetch the package's own
/// document and return the entry it carries for this version, or null when the
/// document does not confirm the hit.
///
/// Composer's `ComposerRepository::getFilter` takes the summary only as the set
/// of candidates, then reads `filter` from each candidate's package document,
/// and blocks only what that document lists. Both gates call this one function
/// so the two paths cannot disagree about a hit.
///
/// Errors: `NoMetadataUrl` when the repository has no template to fetch from;
/// `FilterReadError.MalformedPackageDocument` or `UnverifiedEntry` when the
/// document is not one this tool can read; anything else is the fetch failing.
pub fn confirmMalware(
    allocator: std.mem.Allocator,
    io: Io,
    cache_dir: []const u8,
    repo_base: []const u8,
    metadata_template: []const u8,
    name: []const u8,
    version: []const u8,
) !?MalwareEntry {
    if (metadata_template.len == 0) return FilterReadError.NoMetadataUrl;
    const body = try packageDocument(allocator, io, cache_dir, repo_base, metadata_template, name, document_ttl_seconds);
    return malwareEntryConfirms(allocator, body, name, version);
}

/// Whether a `confirmMalware` failure was the document's content rather than
/// its fetch. The two get different refusal sentences.
pub fn isDocumentReadError(e: anyerror) bool {
    return e == FilterReadError.MalformedPackageDocument or e == FilterReadError.UnverifiedEntry;
}

/// A string field of a JSON object, or empty when absent or not a string.
fn strField(o: std.json.ObjectMap, key: []const u8) []const u8 {
    const v = o.get(key) orelse return "";
    return if (v == .string) v.string else "";
}

/// Fetch every repository's malware data for an install, and decide each
/// locked version it names. Called once, before anything is written.
///
/// A repository's malware SUMMARY only narrows the candidates. The package's
/// own document confirms each one, as Composer's `ComposerRepository::getFilter`
/// does. A summary hit the document does not confirm does not block.
///
/// Returns an empty result, with no request made, when no list the install
/// scope blocks on is in force. That is Composer's `createFilterListPoolFilter`
/// returning null.
pub fn loadInstall(
    allocator: std.mem.Allocator,
    io: Io,
    cache_dir: []const u8,
    gate: Gate,
    repos: []const InstallRepo,
    packages: []const Pkg,
) !InstallLists {
    var out: InstallLists = .{};
    if (!gate.config.enabled) return out;
    if (installCustomBlocks(gate)) |c| {
        out.refusal = try std.fmt.allocPrint(
            allocator,
            "config.policy declares the custom list '{s}' with blocking on for install, and this tool does not fetch or evaluate a custom policy source. Installing would enforce a list the project believes is in force and this tool cannot check, so nothing was installed. Set \"policy.{s}.block\": false, or set \"block-scope\" to \"update\", or set COMPOSER_NO_BLOCKING=1 for one run.",
            .{ c.list.name, c.list.name },
        );
        return out;
    }
    if (!gate.config.malware.blocksIn(.install)) return out;

    var blocked: std.ArrayList(Removal) = .empty;
    var unreachable_repos: std.ArrayList([]const u8) = .empty;

    for (repos) |repo| {
        const base = util.trimSlash(repo.url);
        const body = cachedDocument(allocator, io, cache_dir, base, "packages.json", document_ttl_seconds) catch |e| {
            if (try tolerate(gate, e)) {
                try unreachable_repos.append(allocator, repo.label);
                continue;
            }
            out.refusal = try refusalFor(allocator, repo.label, e, gate);
            return out;
        };
        const doc = filterDocOf(allocator, body, repo) catch |e| {
            out.refusal = try refusalFor(allocator, repo.label, e, gate);
            return out;
        };
        if (!doc.malware) continue;

        // A malware list with no summary to narrow by. Composer still blocks
        // here, from the package documents, so this refuses rather than read
        // the absence of a summary as the absence of a list.
        if (doc.summary_url.len == 0) {
            out.refusal = try std.fmt.allocPrint(
                allocator,
                "{s} advertises a \"malware\" filter list with no filter.summary-url, and this tool reads only that shape. Composer would still check the package documents, which this tool does not yet do. Set \"policy.malware.block\": false if that is acceptable, or set COMPOSER_NO_BLOCKING=1 for one run.",
                .{repo.label},
            );
            return out;
        }

        const summary = filterSummary(allocator, io, cache_dir, base, doc.summary_url, document_ttl_seconds) catch |e| {
            if (try tolerate(gate, e)) {
                try unreachable_repos.append(allocator, repo.label);
                continue;
            }
            out.refusal = try refusalFor(allocator, repo.label, e, gate);
            return out;
        };

        for (packages) |pkg| {
            if (gate.config.malware.exempt(pkg.name, pkg.version)) continue;
            if (summary.matches(allocator, "malware", pkg.name, pkg.version) == null) continue;
            if (hasBlock(blocked.items, pkg.name, pkg.version)) continue;

            // The summary named it. Only the package's own document can say
            // whether the filter entry applies to this version.
            if (doc.metadata_url.len == 0) {
                out.refusal = try std.fmt.allocPrint(
                    allocator,
                    "{s} lists {s} {s} as malware, but publishes no metadata-url, so the package document that confirms it cannot be read. Set \"policy.malware.block\": false if that is acceptable, or set COMPOSER_NO_BLOCKING=1 for one run.",
                    .{ repo.label, pkg.name, pkg.version },
                );
                return out;
            }
            const entry = confirmMalware(allocator, io, cache_dir, base, doc.metadata_url, pkg.name, pkg.version) catch |e| {
                if (isDocumentReadError(e)) {
                    out.refusal = try std.fmt.allocPrint(
                        allocator,
                        "{s}'s package document for {s} cannot be read as Composer reads it ({s}). The install is refused rather than read as unlisted. Set \"policy.malware.block\": false to proceed without it, or set COMPOSER_NO_BLOCKING=1 for one run.",
                        .{ repo.label, pkg.name, switch (e) {
                            FilterReadError.UnverifiedEntry => "an entry names a different package",
                            else => "it is not a document this tool reads",
                        } },
                    );
                } else {
                    out.refusal = try std.fmt.allocPrint(
                        allocator,
                        "{s} lists {s} {s} as malware, but its package document could not be fetched ({s}). The install is refused rather than read as unlisted.",
                        .{ repo.label, pkg.name, pkg.version, reasonOf(e) },
                    );
                }
                return out;
            };
            if (entry) |hit| {
                try blocked.append(allocator, .{
                    .name = pkg.name,
                    .version = pkg.version,
                    .reason = .{ .filter_list = .{
                        .list = "malware",
                        .repository = repo.label,
                        .reason = hit.reason,
                        .url = hit.url,
                    } },
                });
            }
        }
    }

    out.blocked = try blocked.toOwnedSlice(allocator);
    out.unreachable_repos = try unreachable_repos.toOwnedSlice(allocator);
    return out;
}

/// The first custom list that blocks an install AND has sources to evaluate.
///
/// Composer builds a filter provider only for a custom list that has `sources`
/// (`FilterListProviderSet::create`). A list with none has nothing to ask, so it
/// blocks nothing: recorded against composer 2.11.2 (`custom list, block-scope
/// install, no sources`, installed). This tool does not evaluate sources, so a
/// list that has them and blocks is refused, and that refusal is not yet
/// recorded against Composer.
fn installCustomBlocks(gate: Gate) ?Custom {
    if (gate.config.custom_blocking_disabled) return null;
    for (gate.config.custom) |c| {
        if (c.sources == 0) continue;
        if (c.list.blocksIn(.install)) return c;
    }
    return null;
}

fn hasBlock(items: []const Removal, name: []const u8, version: []const u8) bool {
    for (items) |r| {
        if (std.mem.eql(u8, r.name, name) and std.mem.eql(u8, r.version, version)) return true;
    }
    return false;
}

/// Whether a fetch failure is one `ignore-unreachable` covers for install.
/// A transport failure is the only kind Composer ignores.
fn tolerate(gate: Gate, e: anyerror) !bool {
    return isTransport(e) and gate.config.ignore_unreachable_install;
}

fn isTransport(e: anyerror) bool {
    return e == fetch.Error.NotFound or e == fetch.Error.DownloadFailed;
}

fn reasonOf(e: anyerror) []const u8 {
    return switch (e) {
        error.MalformedPackagesJson => "it is not a JSON object",
        error.UnsupportedFilterConfig => "its repositories[].filter setting is one this tool does not read",
        error.UnverifiedFilterApi => "its filter data is served from an api-url, which this tool does not query",
        error.MalformedFilterSummary => "its malware summary is not a document this tool reads",
        fetch.Error.InsecureUrl => "its URL is plain HTTP and config.secure-http is on",
        fetch.Error.NotFound => "the server answered 404",
        fetch.Error.DownloadFailed => "the server could not be reached",
        else => "it could not be read",
    };
}

/// One operator-readable reason per repository failure. No `@errorName`.
fn refusalFor(allocator: std.mem.Allocator, label: []const u8, e: anyerror, gate: Gate) ![]const u8 {
    const tolerated = isTransport(e) and !gate.config.ignore_unreachable_install;
    return std.fmt.allocPrint(
        allocator,
        "{s}'s filter data cannot be read for an install ({s}). The install is refused rather than read as having no malware list.{s} Set \"policy.malware.block\": false to proceed without it, or set COMPOSER_NO_BLOCKING=1 for one run.",
        .{ label, reasonOf(e), if (tolerated) " \"policy.ignore-unreachable\" does not include install, so an unreachable repository is not tolerated." else "" },
    );
}

/// The malware verdict for one locked package, in the install scope. Null when
/// nothing blocks this version.
pub fn installBlock(lists: InstallLists, name: []const u8, version: []const u8) ?Removal {
    for (lists.blocked) |r| {
        if (std.mem.eql(u8, r.name, name) and std.mem.eql(u8, r.version, version)) return r;
    }
    return null;
}

/// A `package` repository that declares its own `filter` lists.
///
/// Composer's `PackageRepository` reads those lists as a filter source, and this
/// tool does not model them, so an install that has one is refused rather than
/// checked against less than Composer checks. An absent, null or empty `filter`
/// is not a source, as Composer's `$config['filter'] ?? []` and `hasFilter` have it.
pub fn packageFilterRefusal(allocator: std.mem.Allocator, repos: []const manifest.Repo) !?[]const u8 {
    for (repos) |r| {
        if (r.kind != .package) continue;
        const raw = r.raw orelse continue;
        if (raw != .object) continue;
        const f = raw.object.get("filter") orelse continue;
        switch (f) {
            .null => continue,
            .object => |o| if (o.count() == 0) continue,
            .array => |a| if (a.items.len == 0) continue,
            else => {},
        }
        return try std.fmt.allocPrint(
            allocator,
            "{s} is a package repository that declares its own \"filter\" lists. This tool does not read those, so the install is refused rather than checked against fewer lists than Composer checks. Set \"policy.malware.block\": false, or set COMPOSER_NO_BLOCKING=1 for one run.",
            .{r.label()},
        );
    }
    return null;
}

/// One line saying which lists are in force for this command, in the same
/// vocabulary as update's. For install it also says what install does not
/// check, so an operator who expects an advisory to refuse one is told why it
/// does not.
pub fn scopeSummary(allocator: std.mem.Allocator, gate: Gate) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var first = true;
    const lists = [_]struct { on: bool, label: []const u8 }{
        .{ .on = gate.config.advisories.list.blocksIn(gate.scope), .label = "advisories" },
        .{ .on = gate.config.abandoned.blocksIn(gate.scope) and gate.config.advisories.list.blocksIn(gate.scope), .label = "abandoned" },
        .{ .on = gate.config.malware.blocksIn(gate.scope), .label = "malware" },
        .{ .on = gate.config.cooldown.active(gate.scope), .label = "cooldown" },
    };
    for (lists) |l| {
        if (!l.on) continue;
        if (!first) try out.appendSlice(allocator, ", ");
        try out.appendSlice(allocator, l.label);
        first = false;
    }
    if (gate.config.cooldown.active(gate.scope)) {
        if (gate.config.cooldown.period) |period| {
            try out.print(allocator, " ({s})", .{try humanDuration(allocator, period)});
        }
    }
    if (first) return "nothing blocks";
    try out.appendSlice(allocator, " block this run");
    if (gate.scope == .install) {
        try out.appendSlice(allocator, "; advisories, abandoned and cooldown are checked by update, not install");
    }
    return out.toOwnedSlice(allocator);
}

/// The advisories a repository publishes for these package names.
///
/// Two routes, as `ComposerRepository::getSecurityAdvisories` has two: the
/// advisory API (one request for every name, which is what packagist serves)
/// and the per-package metadata document. The API is preferred because it is
/// one request rather than one per package.
pub fn advisoriesFor(
    allocator: std.mem.Allocator,
    io: Io,
    cache_dir: []const u8,
    repo_url: []const u8,
    rp: RepoPolicy,
    names: []const []const u8,
    /// Anything with `urlFor(allocator, name)`: the per-package metadata url,
    /// which only the repository's own protocol can build. Passed as a context
    /// rather than a function pointer so two repositories can be read in one
    /// run without a global.
    ctx: anytype,
) !std.StringHashMapUnmanaged([]const Finding) {
    var out: std.StringHashMapUnmanaged([]const Finding) = .empty;
    if (names.len == 0) return out;

    if (rp.advisory_api.len > 0) {
        // One request per batch, and every batch must arrive: a `try` here, not
        // a `catch continue`, because a half-answered query that reads as a
        // complete one is the failure this whole path is guarding against. The
        // caller turns the error into "unreachable" and `ignore-unreachable`
        // decides whether that is tolerable.
        var start: usize = 0;
        while (start < names.len) : (start += advisory_batch_size) {
            const end = @min(start + advisory_batch_size, names.len);
            const body = try advisoryApiBody(allocator, io, rp.advisory_api, names[start..end]);
            try readAdvisoryObject(allocator, body, &out);
        }
        return out;
    }

    if (rp.advisory_metadata) {
        for (names) |name| {
            const url = try ctx.urlFor(allocator, name);
            const key = try std.fmt.allocPrint(allocator, "adv-{s}.json", .{try flatten(allocator, name)});
            // NOT `catch continue`. A document that cannot be read is not a
            // package with no advisories, and this branch used to treat the two
            // the same: a wrong url, a 5xx or a refused connection all came back
            // as "clean" and were never reported as unreachable — the same
            // fail-open that the batched POST above exists to prevent, in the
            // branch that fix did not touch.
            //
            // 404 and 410 are the exception, and only because they are
            // AUTHORITATIVE: the repository answered, and what it said is that
            // it serves no such document. Composer reads a missing
            // `security-advisories` key the same way.
            const body = cachedUrl(
                allocator,
                io,
                cache_dir,
                util.trimSlash(repo_url),
                key,
                url,
                document_ttl_seconds,
            ) catch |e| switch (e) {
                fetch.Error.NotFound => continue,
                else => return e,
            };
            const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, body, .{}) catch
                return FilterReadError.MalformedPackageDocument;
            if (parsed != .object) return FilterReadError.MalformedPackageDocument;
            // A document with no `security-advisories` key, or one whose value
            // is not an array, IS an answer: composer's `getSecurityAdvisories`
            // reads it as none for that package.
            const list = parsed.object.get("security-advisories") orelse continue;
            if (list != .array) continue;
            const found = try readAdvisoryArray(allocator, name, list.array.items);
            if (found.len > 0) try out.put(allocator, name, found);
        }
    }

    return out;
}

/// Names per advisory request.
///
/// Composer's `ComposerRepository::ADVISORY_API_BATCH_SIZE`, which is 500 and is
/// read here as a parity constant, not a tuning knob: it is how many names the
/// endpoint is known to answer for at once.
pub const advisory_batch_size: usize = 500;

/// `POST {api-url}`, `packages[]=…` as a form body.
///
/// ## Why this is a POST, after being a GET
///
/// Composer posts a form here (`ComposerRepository::requestAdvisories`:
/// `'method' => 'POST'`, `application/x-www-form-urlencoded`), in batches of
/// `ADVISORY_API_BATCH_SIZE`. This package used to put the same names in a
/// query string, which packagist answers identically — up to a point. Measured
/// against the live endpoint: 150 names is 6,646 bytes of URL and comes back
/// 200; 220 names is 9,726 bytes and comes back **414**. A project the size of
/// `laravel/framework ^11` asks about 335 names.
///
/// That mattered far more than a failed request usually does, because an
/// advisory list that cannot be fetched is TOLERATED by default — `install` and
/// `update` ship `ignore-unreachable` on, matching Composer's
/// `IgnoreUnreachable::default()`. So the 414 did not fail the run. It removed
/// the gate from exactly the projects big enough to need one, while small
/// fixtures — every test there was — stayed under the limit and kept passing.
///
/// A POST also keeps the project's dependency list out of every proxy, CDN and
/// access log between here and the endpoint, which a query string cannot.
///
/// The names, never the versions: matching happens locally, so the request is
/// not an inventory of what this project runs.
fn advisoryApiBody(
    allocator: std.mem.Allocator,
    io: Io,
    api_url: []const u8,
    names: []const []const u8,
) ![]const u8 {
    return fetch.post(
        allocator,
        io,
        api_url,
        "application/x-www-form-urlencoded",
        try advisoryForm(allocator, names),
    );
}

/// `packages%5B%5D=vendor%2Fname&packages%5B%5D=…`, PHP's `http_build_query`
/// over `['packages' => $names]`.
///
/// Split out from the request so it can be tested without one.
fn advisoryForm(allocator: std.mem.Allocator, names: []const []const u8) ![]const u8 {
    var form: std.ArrayList(u8) = .empty;
    for (names, 0..) |name, i| {
        if (i > 0) try form.append(allocator, '&');
        try form.appendSlice(allocator, "packages%5B%5D=");
        for (name) |c| {
            if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~') {
                try form.append(allocator, c);
            } else {
                try form.print(allocator, "%{X:0>2}", .{c});
            }
        }
    }
    return form.toOwnedSlice(allocator);
}

/// `{"advisories": {"vendor/name": [ … ]}}`.
pub fn readAdvisoryObject(
    allocator: std.mem.Allocator,
    body: []const u8,
    out: *std.StringHashMapUnmanaged([]const Finding),
) !void {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, body, .{}) catch return;
    if (parsed != .object) return;
    const advisories = parsed.object.get("advisories") orelse return;
    if (advisories != .object) return;

    var it = advisories.object.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.* != .array) continue;
        const found = try readAdvisoryArray(allocator, e.key_ptr.*, e.value_ptr.array.items);
        if (found.len > 0) try out.put(allocator, e.key_ptr.*, found);
    }
}

fn readAdvisoryArray(
    allocator: std.mem.Allocator,
    name: []const u8,
    items: []const std.json.Value,
) ![]const Finding {
    _ = name;
    var out: std.ArrayList(Finding) = .empty;
    for (items) |item| {
        if (item != .object) continue;
        var remote: std.ArrayList([]const u8) = .empty;
        if (item.object.get("sources")) |srcs| {
            if (srcs == .array) {
                for (srcs.array.items) |s| {
                    if (s != .object) continue;
                    if (s.object.get("remoteId")) |r| {
                        if (r == .string) try remote.append(allocator, r.string);
                    }
                }
            }
        }
        const affected = try parseAffected(allocator, strOf(item.object, "affectedVersions"));
        try out.append(allocator, .{
            .id = strOf(item.object, "advisoryId"),
            .cve = strOf(item.object, "cve"),
            .link = strOf(item.object, "link"),
            .title = strOf(item.object, "title"),
            .severity = strOf(item.object, "severity"),
            .affected = affected.text,
            .reported_at = strOf(item.object, "reportedAt"),
            .sources = item.object.get("sources") orelse .null,
            .remote_ids = try remote.toOwnedSlice(allocator),
            .full = hasValue(item.object, "title") and hasValue(item.object, "sources") and hasValue(item.object, "reportedAt"),
            .parsed = affected.constraint,
        });
    }
    return out.toOwnedSlice(allocator);
}

/// `affectedVersions` as Composer's `PartialSecurityAdvisory::create` reads it.
///
/// The string parses as written, or Composer keeps the leading `>=1.0`-shaped
/// prefix (`Preg::replace('{(^[>=<^~]*[\d.]+).*}', '$1', …)`) and parses that,
/// or the advisory is `0.0.0-invalid-version`, which matches no release. `text`
/// is what Composer prints for it: `getPrettyString()`, the string it was parsed
/// from.
const Affected = struct {
    constraint: ?constraint.Constraint,
    text: []const u8,
};

const invalid_affected = "0.0.0-invalid-version";

fn parseAffected(allocator: std.mem.Allocator, raw: []const u8) !Affected {
    if (constraint.parse(allocator, raw) catch null) |c| return .{ .constraint = c, .text = raw };
    const cut = leadingVersionPrefix(raw) orelse return .{ .constraint = null, .text = invalid_affected };
    if (constraint.parse(allocator, cut) catch null) |c| return .{ .constraint = c, .text = cut };
    return .{ .constraint = null, .text = invalid_affected };
}

/// `^[>=<^~]*[\d.]+` — the operators and version digits at the start, or null
/// when there are no digits there (the regex then matches nothing).
fn leadingVersionPrefix(raw: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < raw.len and std.mem.indexOfScalar(u8, ">=<^~", raw[i]) != null) i += 1;
    const digits = i;
    while (i < raw.len and (std.ascii.isDigit(raw[i]) or raw[i] == '.')) i += 1;
    if (i == digits) return null;
    return raw[0..i];
}

/// PHP `isset()` on one key: present and not null.
fn hasValue(o: std.json.ObjectMap, key: []const u8) bool {
    const v = o.get(key) orelse return false;
    return v != .null;
}

fn strOf(o: std.json.ObjectMap, key: []const u8) []const u8 {
    const v = o.get(key) orelse return "";
    return if (v == .string) v.string else "";
}

// ── a small cache of its own ──────────────────────────────────────────────────

/// A document fetched for the gate, kept beside the metadata cache.
///
/// Separate from the metadata cache because the documents are different: the
/// resolver keeps only a metadata document's `packages` member and discards its
/// `security-advisories` and `filter` siblings, which are exactly what the gate
/// reads. A stale copy is served when the network fails, because losing the
/// advisory list must not turn into "no advisories" — that is the failure this
/// whole file exists to prevent.
pub fn cachedDocument(
    allocator: std.mem.Allocator,
    io: Io,
    cache_dir: []const u8,
    repo_base: []const u8,
    leaf: []const u8,
    ttl_seconds: i64,
) ![]const u8 {
    const url = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ repo_base, leaf });
    return cachedUrl(allocator, io, cache_dir, repo_base, leaf, url, ttl_seconds);
}

fn cachedUrl(
    allocator: std.mem.Allocator,
    io: Io,
    cache_dir: []const u8,
    repo_base: []const u8,
    leaf: []const u8,
    url: []const u8,
    ttl_seconds: i64,
) ![]const u8 {
    const dir = try std.fs.path.join(allocator, &.{ cache_dir, "policy", try flatten(allocator, repo_base) });
    Dir.cwd().createDirPath(io, dir) catch {};
    const path = try std.fs.path.join(allocator, &.{ dir, leaf });

    if (!fetch.bypass_cache and freshEnough(io, path, ttl_seconds)) {
        if (Dir.cwd().readFileAlloc(io, path, allocator, .limited(8 * 1024 * 1024))) |body| {
            return body;
        } else |_| {}
    }

    const body = fetch.download(allocator, io, url) catch |e| {
        // A stale copy is better than a missing one here, and far better than
        // an empty one.
        if (Dir.cwd().readFileAlloc(io, path, allocator, .limited(8 * 1024 * 1024))) |body| {
            return body;
        } else |_| {}
        return e;
    };
    util.writeFileAtomic(io, path, body) catch {};
    return body;
}

fn freshEnough(io: Io, path: []const u8, ttl_seconds: i64) bool {
    if (ttl_seconds <= 0) return false;
    const st = Dir.cwd().statFile(io, path, .{}) catch return false;
    const now = std.Io.Timestamp.now(io, .real).nanoseconds;
    const age_ns = now - @as(i96, st.mtime.nanoseconds);
    if (age_ns < 0) return true;
    return age_ns < @as(i96, ttl_seconds) * std.time.ns_per_s;
}

fn flatten(allocator: std.mem.Allocator, s: []const u8) ![]const u8 {
    const out = try allocator.alloc(u8, s.len);
    for (s, out) |c, *o| {
        o.* = if (std.ascii.isAlphanumeric(c) or c == '.' or c == '-') c else '-';
    }
    return out;
}

/// A url from a repository document, made absolute against the repository.
///
/// A LEADING SLASH is relative to scheme+host, not to the repository's own
/// path — the same `canonicalizeUrl` rule the metadata url follows, and the
/// one that makes packagist's `/api/security-advisories/` resolve correctly
/// when the repository is `https://repo.packagist.org`.
fn absoluteUrl(allocator: std.mem.Allocator, base: []const u8, url: []const u8) ![]const u8 {
    if (std.mem.startsWith(u8, url, "http://") or std.mem.startsWith(u8, url, "https://")) {
        return url;
    }
    if (url.len > 0 and url[0] == '/') {
        const scheme_end = (std.mem.indexOf(u8, base, "://") orelse return url) + 3;
        const host_end = std.mem.indexOfScalarPos(u8, base, scheme_end, '/') orelse base.len;
        return std.fmt.allocPrint(allocator, "{s}{s}", .{ base[0..host_end], url });
    }
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ util.trimSlash(base), url });
}

// ── tests ─────────────────────────────────────────────────────────────────────

const testing = std.testing;

fn settingsOf(allocator: std.mem.Allocator, json: []const u8) !settings.Settings {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, allocator, json, .{});
    var merged: std.json.ObjectMap = .empty;
    if (parsed == .object) {
        if (parsed.object.get("config")) |cfg| {
            if (cfg == .object) {
                var it = cfg.object.iterator();
                while (it.next()) |e| try merged.put(allocator, e.key_ptr.*, e.value_ptr.*);
            }
        }
    }
    return .{ .merged = merged, .env = null, .allocator = allocator };
}

test "the defaults are composer 2.11's, and they are not all the same" {
    const c = Config.defaults();
    // Recorded from `AdvisoriesPolicyConfig`/`AbandonedPolicyConfig`/
    // `MalwarePolicyConfig`/`CooldownPolicyConfig::fromRawConfig`, and checked
    // against a real `composer update` on a fixture — see test/parity/policy.
    try testing.expect(c.advisories.list.block);
    try testing.expectEqual(Audit.fail, c.advisories.list.audit);
    try testing.expect(c.malware.block);
    try testing.expectEqual(Scope.all, c.malware.scope);
    try testing.expect(!c.abandoned.block); // opt-in, unlike the rest
    try testing.expectEqual(Audit.fail, c.abandoned.audit);
    try testing.expect(c.cooldown.list.block);
    try testing.expectEqual(Audit.ignore, c.cooldown.list.audit); // the only one
    try testing.expectEqual(@as(?i64, null), c.cooldown.period);
}

test "config.policy: false switches every list off" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cfg = try fromSettings(a, try settingsOf(a, "{\"config\":{\"policy\":false}}"), null);
    try testing.expect(!cfg.enabled);
    try testing.expect(!cfg.advisories.list.block);
    try testing.expect(!cfg.malware.block);

    const gate: Gate = .{ .config = cfg, .now = 0, .allocator = a };
    try testing.expect(!gate.blocksAnything());
}

test "a blocked version is dropped, and a clean one is kept" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const gate: Gate = .{ .config = Config.defaults(), .now = 0, .allocator = a };
    const finding: Finding = .{ .id = "PKSA-1", .affected = ">=1.1.0,<1.2.0", .severity = "high" };

    const blocked = try gate.check(.{ .name = "acme/lib", .version = "1.1.0" }, &.{finding});
    try testing.expect(blocked == .block);
    try testing.expectEqualStrings(
        "is affected by security advisories (\"PKSA-1\")",
        try blocked.block.describe(a),
    );

    // The version the advisory does NOT cover stays in the pool, which is what
    // makes `^1.0` resolve to 1.0.0 instead of failing.
    const kept = try gate.check(.{ .name = "acme/lib", .version = "1.0.0" }, &.{finding});
    try testing.expect(kept == .allow);
}

test "ignore-id, ignore-severity and a package ignore each let it through" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const finding: Finding = .{ .id = "PKSA-1", .cve = "CVE-1", .affected = "*", .severity = "high" };
    const subject: Subject = .{ .name = "acme/lib", .version = "1.1.0" };

    const cases = [_][]const u8{
        "{\"config\":{\"policy\":{\"advisories\":{\"ignore-id\":[\"PKSA-1\"]}}}}",
        "{\"config\":{\"policy\":{\"advisories\":{\"ignore-id\":[\"CVE-1\"]}}}}",
        "{\"config\":{\"policy\":{\"advisories\":{\"ignore-severity\":[\"high\"]}}}}",
        "{\"config\":{\"policy\":{\"advisories\":{\"ignore\":{\"acme/lib\":\"accepted\"}}}}}",
        "{\"config\":{\"policy\":{\"advisories\":{\"block\":false}}}}",
    };
    for (cases) |json| {
        const cfg = try fromSettings(a, try settingsOf(a, json), null);
        const gate: Gate = .{ .config = cfg, .now = 0, .allocator = a };
        const v = try gate.check(subject, &.{finding});
        try testing.expect(v == .allow);
    }

    // And an ignore-id for a DIFFERENT advisory does not.
    const cfg = try fromSettings(a, try settingsOf(a, "{\"config\":{\"policy\":{\"advisories\":{\"ignore-id\":[\"PKSA-9\"]}}}}"), null);
    const gate: Gate = .{ .config = cfg, .now = 0, .allocator = a };
    try testing.expect((try gate.check(subject, &.{finding})) == .block);
}

test "advisories.block: false switches abandoned blocking off too" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Composer's `SecurityAdvisoryPoolFilter` returns before the abandoned
    // check when advisories are not blocking. Recorded against composer 2.11.2
    // on a fixture, not inferred — see test/parity/policy/RECORDED.txt.
    const cfg = try fromSettings(a, try settingsOf(
        a,
        "{\"config\":{\"policy\":{\"abandoned\":{\"block\":true},\"advisories\":{\"block\":false}}}}",
    ), null);
    const gate: Gate = .{ .config = cfg, .now = 0, .allocator = a };
    const v = try gate.check(.{ .name = "acme/old", .version = "1.0.0", .abandoned = "acme/lib" }, &.{});
    try testing.expect(v == .allow);

    const both = try fromSettings(a, try settingsOf(a, "{\"config\":{\"policy\":{\"abandoned\":{\"block\":true}}}}"), null);
    const gate2: Gate = .{ .config = both, .now = 0, .allocator = a };
    const blocked = try gate2.check(.{ .name = "acme/old", .version = "1.0.0", .abandoned = "acme/lib" }, &.{});
    try testing.expect(blocked == .block);
    try testing.expectEqualStrings(
        "is abandoned (the author points at acme/lib)",
        try blocked.block.describe(a),
    );
}

test "cooldown withholds a young release and lets an old one through" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cfg = try fromSettings(a, try settingsOf(a, "{\"config\":{\"policy\":{\"cooldown\":{\"period\":\"7 days\"}}}}"), null);
    try testing.expectEqual(@as(?i64, 7 * 86400), cfg.cooldown.period);

    const now: i64 = 1_800_000_000;
    const gate: Gate = .{ .config = cfg, .now = now, .allocator = a };

    const young = try gate.check(.{
        .name = "acme/fresh",
        .version = "1.1.0",
        .published_at = now - 2 * 3600,
    }, &.{});
    try testing.expect(young == .block);
    try testing.expectEqualStrings(
        "is still in the cooldown period configured in \"policy.cooldown\" (available in 6 days 22 hours)",
        try young.block.describe(a),
    );

    const old = try gate.check(.{
        .name = "acme/fresh",
        .version = "1.0.0",
        .published_at = now - 400 * 86400,
    }, &.{});
    try testing.expect(old == .allow);

    // A branch has no publication date to be young relative to.
    const branch = try gate.check(.{
        .name = "acme/fresh",
        .version = "dev-main",
        .is_dev = true,
        .published_at = now,
    }, &.{});
    try testing.expect(branch == .allow);
}

test "a cooldown with no publication time REFUSES rather than guesses" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cfg = try fromSettings(a, try settingsOf(a, "{\"config\":{\"policy\":{\"cooldown\":{\"period\":\"7 days\"}}}}"), null);
    const gate: Gate = .{ .config = cfg, .now = 1_800_000_000, .allocator = a };

    const refused = try gate.check(.{
        .name = "acme/fresh",
        .version = "1.1.0",
        .published_time_required = true,
    }, &.{});
    try testing.expect(refused == .refuse);

    // With `require-published-time: false` on the repository, the package's own
    // `time` is used and the WEAKER guarantee is stated in the message.
    const fell_back = try gate.check(.{
        .name = "acme/fresh",
        .version = "1.1.0",
        .released_at = 1_800_000_000 - 3600,
    }, &.{});
    try testing.expect(fell_back == .block);
    try testing.expect(std.mem.indexOf(
        u8,
        try fell_back.block.describe(a),
        "based on the package-supplied time field",
    ) != null);
}

test "--no-blocking and --no-cooldown differ, and neither touches the other list" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cfg = try fromSettings(a, try settingsOf(a, "{\"config\":{\"policy\":{\"cooldown\":{\"period\":\"7 days\"}}}}"), null);
    const now: i64 = 1_800_000_000;
    const young: Subject = .{ .name = "acme/fresh", .version = "1.1.0", .published_at = now };
    const vuln: Subject = .{ .name = "acme/lib", .version = "1.1.0" };
    const finding: Finding = .{ .id = "PKSA-1", .affected = "*" };

    const no_cooldown: Gate = .{ .config = cfg.withoutCooldownBlocking(), .now = now, .allocator = a };
    try testing.expect((try no_cooldown.check(young, &.{})) == .allow);
    try testing.expect((try no_cooldown.check(vuln, &.{finding})) == .block);

    const no_blocking: Gate = .{ .config = cfg.withoutBlocking(), .now = now, .allocator = a };
    try testing.expect((try no_blocking.check(young, &.{})) == .allow);
    try testing.expect((try no_blocking.check(vuln, &.{finding})) == .allow);
}

test "the COMPOSER_POLICY family overrides the config, and an unset one does not" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env: EnvMap = .init(a);
    defer env.deinit();

    // Unset: the config's own value survives.
    var cfg = try fromSettings(a, try settingsOf(a, "{\"config\":{}}"), &env);
    try testing.expect(cfg.advisories.list.block);

    try env.put("COMPOSER_POLICY_ADVISORIES_BLOCK", "0");
    try env.put("COMPOSER_POLICY_COOLDOWN_PERIOD", "1 hour");
    try env.put("COMPOSER_AUDIT_ABANDONED", "report");
    cfg = try fromSettings(a, try settingsOf(a, "{\"config\":{}}"), &env);
    try testing.expect(!cfg.advisories.list.block);
    try testing.expectEqual(@as(?i64, 3600), cfg.cooldown.period);
    try testing.expectEqual(Audit.report, cfg.abandoned.audit);

    // An env period overrides a configured one, as `getEnvPeriod` does.
    cfg = try fromSettings(a, try settingsOf(a, "{\"config\":{\"policy\":{\"cooldown\":{\"period\":\"7 days\"}}}}"), &env);
    try testing.expectEqual(@as(?i64, 3600), cfg.cooldown.period);
}

test "a period composer refuses is refused here, not read as no cooldown" {
    try testing.expectEqual(@as(?i64, 604800), try parseDurationText("1 week"));
    try testing.expectEqual(@as(?i64, 86400), try parseDurationText("1day"));
    try testing.expectEqual(@as(?i64, 3600), try parseDurationText("3600"));
    try testing.expectEqual(@as(?i64, null), try parseDurationText("0"));
    try testing.expectEqual(@as(?i64, null), try parseDurationText(""));

    // Each of these would silently REMOVE the gate if read as "no cooldown".
    try testing.expectError(Error.BadPolicy, parseDurationText("tomorrow"));
    try testing.expectError(Error.BadPolicy, parseDurationText("1.5 days"));
    try testing.expectError(Error.BadPolicy, parseDurationText("7 fortnights"));
    try testing.expectError(Error.BadPolicy, parseDuration(.{ .integer = -1 }));
}

test "the deprecated config.audit is still read when policy.advisories is absent" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cfg = try fromSettings(a, try settingsOf(
        a,
        "{\"config\":{\"audit\":{\"block-insecure\":false,\"ignore\":[\"CVE-9\",\"acme/lib\"]}}}",
    ), null);
    try testing.expect(!cfg.advisories.list.block);
    try testing.expectEqual(@as(usize, 1), cfg.advisories.ignore_id.len);
    try testing.expectEqualStrings("CVE-9", cfg.advisories.ignore_id[0].key);
    try testing.expectEqual(@as(usize, 1), cfg.advisories.list.ignore.len);
    try testing.expectEqualStrings("acme/lib", cfg.advisories.list.ignore[0].pattern);

    // And `policy.advisories` present means `config.audit` is NOT consulted.
    const both = try fromSettings(a, try settingsOf(
        a,
        "{\"config\":{\"audit\":{\"block-insecure\":false},\"policy\":{\"advisories\":{}}}}",
    ), null);
    try testing.expect(both.advisories.list.block);
}

test "a custom list that blocks is refused rather than ignored" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cfg = try fromSettings(a, try settingsOf(
        a,
        "{\"config\":{\"policy\":{\"company-blocklist\":{\"sources\":[{\"type\":\"url\",\"url\":\"https://example/l.json\"}]}}}}",
    ), null);
    try testing.expectEqual(@as(usize, 1), cfg.custom.len);
    try testing.expect(cfg.custom[0].list.block);

    const gate: Gate = .{ .config = cfg, .now = 0, .allocator = a };
    try testing.expect(gate.customBlocks() != null);
    try testing.expect(gate.blocksAnything());

    // `--no-blocking` is the operator's one-off bypass for it.
    const open: Gate = .{ .config = cfg.withoutBlocking(), .now = 0, .allocator = a };
    try testing.expect(open.customBlocks() == null);

    // A reserved name is refused outright, as composer refuses it.
    try testing.expectError(Error.BadPolicy, fromSettings(
        a,
        try settingsOf(a, "{\"config\":{\"policy\":{\"ignore-everything\":{}}}}"),
        null,
    ));
    try testing.expectError(Error.BadPolicy, fromSettings(
        a,
        try settingsOf(a, "{\"config\":{\"policy\":{\"licenses\":{}}}}"),
        null,
    ));
}

test "install scope: advisories, abandoned and cooldown are update-time, and malware blocks an install" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cfg = try fromSettings(a, try settingsOf(
        a,
        "{\"config\":{\"policy\":{\"abandoned\":{\"block\":true},\"cooldown\":{\"period\":\"7 days\"}}}}",
    ), null);

    // `composer install` installs a locked version with an advisory against it
    // — recorded, and the reason is that these three lists do not support the
    // install scope at all.
    try testing.expect(!cfg.advisories.list.blocksIn(.install));
    try testing.expect(!cfg.abandoned.blocksIn(.install));
    try testing.expect(!cfg.cooldown.active(.install));
    try testing.expect(cfg.malware.blocksIn(.install));

    try testing.expect(cfg.advisories.list.blocksIn(.update));
    try testing.expect(cfg.abandoned.blocksIn(.update));
    try testing.expect(cfg.cooldown.active(.update));
}

test "published-time is read in every shape a repository writes it" {
    // `2026-12-12T06:02:32+00:00`, the RFC 3339 shape packagist serves.
    try testing.expectEqual(@as(?i64, 1797055352), parseTimeText("2026-12-12T06:02:32+00:00"));
    // The same instant, written as a unix timestamp — `ctype_digit` in
    // `Package::prepareDateString`.
    try testing.expectEqual(@as(?i64, 1797055352), parseTimeText("1797055352"));
    // A `Z` suffix, and the space-separated spelling Satis writes.
    try testing.expectEqual(@as(?i64, 1797055352), parseTimeText("2026-12-12T06:02:32Z"));
    try testing.expectEqual(@as(?i64, 1797055352), parseTimeText("2026-12-12 06:02:32"));
    // An offset MOVES the instant — `08:02:32+02:00` is the SAME second as
    // `06:02:32Z`. Dropping it would be up to half a day of error, which at the
    // edge of a cooldown window is the difference between blocked and allowed.
    try testing.expectEqual(@as(?i64, 1797055352), parseTimeText("2026-12-12T08:02:32+02:00"));
    try testing.expectEqual(@as(?i64, 1797055352), parseTimeText("2026-12-12T01:02:32-05:00"));
    // Unparseable is null — an UNDATED version, which the cooldown keeps.
    try testing.expectEqual(@as(?i64, null), parseTimeText("last tuesday"));
    try testing.expectEqual(@as(?i64, null), parseTimeText(""));
}

test "a filter summary is read, and matches only the versions it names" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const body =
        \\{"filter":{"malware":{"acme/bad":"1.0.0|2.0.0","acme/worse":"*"}}}
    ;
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
    var entries: std.ArrayList(FilterSummary.Entry) = .empty;
    var lists = parsed.object.get("filter").?.object.iterator();
    while (lists.next()) |l| {
        var pkgs = l.value_ptr.object.iterator();
        while (pkgs.next()) |p| {
            try entries.append(a, .{ .list = l.key_ptr.*, .name = p.key_ptr.*, .affected = p.value_ptr.string });
        }
    }
    const summary: FilterSummary = .{ .entries = try entries.toOwnedSlice(a) };

    try testing.expect(summary.matches(a, "malware", "acme/bad", "1.0.0") != null);
    try testing.expect(summary.matches(a, "malware", "acme/bad", "1.1.0") == null);
    try testing.expect(summary.matches(a, "malware", "acme/worse", "9.9.9") != null);
    try testing.expect(summary.matches(a, "malware", "acme/fine", "1.0.0") == null);
}

test "a repository url with a leading slash is relative to the HOST" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqualStrings(
        "https://repo.packagist.org/api/security-advisories/",
        try absoluteUrl(a, "https://repo.packagist.org", "/api/security-advisories/"),
    );
    // Not to the repository's own path — the rule that makes a Satis under a
    // sub-path resolve the way composer resolves it.
    try testing.expectEqualStrings(
        "https://example.test/api/x",
        try absoluteUrl(a, "https://example.test/satis/repo", "/api/x"),
    );
    try testing.expectEqualStrings(
        "https://example.test/satis/repo/api/x",
        try absoluteUrl(a, "https://example.test/satis/repo", "api/x"),
    );
}

test "install scope: a custom list blocks an install only when its block-scope says so" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The default is `update`, which Composer's `CustomListPolicyConfig` sets,
    // so a custom list that blocks updates does not block a lock install.
    const dflt = try fromSettings(a, try settingsOf(a, "{\"config\":{\"policy\":{\"corp\":{\"block\":true}}}}"), null);
    try testing.expectEqual(@as(usize, 1), dflt.custom.len);
    try testing.expect(dflt.custom[0].list.blocksIn(.update));
    try testing.expect(!dflt.custom[0].list.blocksIn(.install));

    for ([_][]const u8{ "install", "all" }) |scope| {
        const json = try std.fmt.allocPrint(a, "{{\"config\":{{\"policy\":{{\"corp\":{{\"block\":true,\"block-scope\":\"{s}\"}}}}}}}}", .{scope});
        const cfg = try fromSettings(a, try settingsOf(a, json), null);
        try testing.expect(cfg.custom[0].list.blocksIn(.install));
    }
    const upd = try fromSettings(a, try settingsOf(a, "{\"config\":{\"policy\":{\"corp\":{\"block\":true,\"block-scope\":\"update\"}}}}"), null);
    try testing.expect(!upd.custom[0].list.blocksIn(.install));
}

test "install scope: malware blocks an install by default, and not when its block-scope is update" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const dflt = try fromSettings(a, try settingsOf(a, "{}"), null);
    try testing.expect(dflt.malware.blocksIn(.install));

    const upd = try fromSettings(a, try settingsOf(a, "{\"config\":{\"policy\":{\"malware\":{\"block-scope\":\"update\"}}}}"), null);
    try testing.expect(!upd.malware.blocksIn(.install));
    try testing.expect(upd.malware.blocksIn(.update));
}

test "install scope: nothing but malware and custom lists is in force for install" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Malware off, and every update-time list on: the install gate has nothing.
    const cfg = try fromSettings(a, try settingsOf(a,
        \\{"config":{"policy":{"malware":{"block":false},"abandoned":{"block":true},"cooldown":{"period":"7 days"}}}}
    ), null);
    const gate: Gate = .{ .config = cfg, .now = 0, .scope = .install, .allocator = a };
    try testing.expect(!gate.blocksAnything());
    try testing.expectEqualStrings("nothing blocks", try scopeSummary(a, gate));

    // Malware on: the one line names it, and says what install leaves to update.
    const on: Gate = .{ .config = try fromSettings(a, try settingsOf(a, "{}"), null), .now = 0, .scope = .install, .allocator = a };
    try testing.expect(on.blocksAnything());
    try testing.expectEqualStrings(
        "malware block this run; advisories, abandoned and cooldown are checked by update, not install",
        try scopeSummary(a, on),
    );
}

test "installBlock: only a version the filter list confirmed is refused, and its neighbours are not" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const blocked = [_]Removal{.{
        .name = "acme/bad",
        .version = "1.1.0",
        .reason = .{ .filter_list = .{ .list = "malware", .repository = "packagist.org" } },
    }};
    const lists: InstallLists = .{ .blocked = &blocked };

    const hit = installBlock(lists, "acme/bad", "1.1.0").?;
    try testing.expectEqualStrings("acme/bad", hit.name);
    try testing.expectEqualStrings("1.1.0", hit.version);
    try testing.expectEqualStrings("packagist.org", hit.reason.filter_list.repository);
    try testing.expect(installBlock(lists, "acme/bad", "1.0.0") == null);
    try testing.expect(installBlock(lists, "acme/fine", "1.1.0") == null);
    _ = a;
}

test "malwareEntryConfirms: the package document decides, and only for the version it names" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body =
        \\{"packages":{"acme/bad":[]},"filter":{"malware":[{"constraint":"1.1.0","source":"fixture"}]}}
    ;
    try testing.expect((try malwareEntryConfirms(a, body, "acme/bad", "1.1.0")) != null);
    try testing.expect((try malwareEntryConfirms(a, body, "acme/bad", "1.0.0")) == null);

    // A summary hit that the document does not confirm does not block.
    try testing.expect((try malwareEntryConfirms(a, "{\"packages\":{}}", "acme/bad", "1.1.0")) == null);
    try testing.expect((try malwareEntryConfirms(a, "{\"filter\":{\"malware\":[{\"reason\":\"no constraint\"}]}}", "acme/bad", "1.1.0")) == null);

    // The entry's own reason and url come back, for the operator to read.
    const with_detail = (try malwareEntryConfirms(a,
        \\{"filter":{"malware":[{"constraint":"1.1.0","reason":"malware","url":"https://example.test/x"}]}}
    , "acme/bad", "1.1.0")).?;
    try testing.expectEqualStrings("malware", with_detail.reason);
    try testing.expectEqualStrings("https://example.test/x", with_detail.url);

    // An entry that names another package is refused, not followed.
    try testing.expectError(FilterReadError.UnverifiedEntry, malwareEntryConfirms(a,
        \\{"filter":{"malware":[{"constraint":"1.1.0","package":"acme/other"}]}}
    , "acme/bad", "1.1.0"));
    // A constraint this tool cannot parse, or a document that is not an object, is refused.
    try testing.expectError(FilterReadError.MalformedPackageDocument, malwareEntryConfirms(a,
        \\{"filter":{"malware":[{"constraint":"not a version ((("}]}}
    , "acme/bad", "1.1.0"));
    try testing.expectError(FilterReadError.MalformedPackageDocument, malwareEntryConfirms(a, "[]", "acme/bad", "1.1.0"));
}

test "the package document url and its cache leaf are the lowercased name, with no path separator" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqualStrings(
        "https://r.test/dist/acme/bad.json",
        try metadataUrlFor(a, "https://r.test/dist/%package%.json", "Acme/Bad"),
    );
    try testing.expectEqualStrings("p-acme~bad.json", try metaLeaf(a, "acme/bad"));
}

test "confirmMalware: the package document confirms a summary hit, and one it does not list does not block" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cache = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const repo = "https://r.test/repo";
    const template = "https://r.test/dist/%package%.json";

    // Seeded fresh, so the confirmation reads the cache and asks the network
    // nothing. acme/bad's document lists 1.1.0; acme/stale's lists nothing.
    const dir = try std.fs.path.join(a, &.{ cache, "policy", try flatten(a, repo) });
    try Dir.cwd().createDirPath(io, dir);
    const bad_doc =
        \\{"packages":{},"filter":{"malware":[{"constraint":"1.1.0","reason":"fixture","url":"https://example.test/bad"}]}}
    ;
    const stale_doc =
        \\{"packages":{}}
    ;
    try util.writeFileAtomic(io, try std.fs.path.join(a, &.{ dir, "p-acme~bad.json" }), bad_doc);
    try util.writeFileAtomic(io, try std.fs.path.join(a, &.{ dir, "p-acme~stale.json" }), stale_doc);

    const hit = (try confirmMalware(a, io, cache, repo, template, "acme/bad", "1.1.0")).?;
    try testing.expectEqualStrings("fixture", hit.reason);
    try testing.expectEqualStrings("https://example.test/bad", hit.url);
    try testing.expect((try confirmMalware(a, io, cache, repo, template, "acme/bad", "1.0.0")) == null);
    // The summary named acme/stale 1.1.0 (in the caller's test); its document does not.
    try testing.expect((try confirmMalware(a, io, cache, repo, template, "acme/stale", "1.1.0")) == null);

    // No metadata-url means no document to confirm against: refused, not read as unlisted.
    try testing.expectError(FilterReadError.NoMetadataUrl, confirmMalware(a, io, cache, repo, "", "acme/bad", "1.1.0"));
}

test "installRepos: packagist is consulted last, unless switched off or declared" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const satis: manifest.Repo = .{ .kind = .composer, .url = "https://satis.example.test", .name = "satis" };
    const path: manifest.Repo = .{ .kind = .path, .url = "/somewhere" };

    const implicit = try installRepos(a, &.{ satis, path });
    try testing.expectEqual(@as(usize, 2), implicit.len);
    try testing.expectEqualStrings("satis", implicit[0].label);
    try testing.expectEqualStrings("packagist.org", implicit[1].label);
    try testing.expectEqualStrings(packagist.default_repo, implicit[1].url);

    const off: manifest.Repo = .{ .kind = .disabled, .url = "", .disabled_name = "packagist.org" };
    const switched = try installRepos(a, &.{ satis, off });
    try testing.expectEqual(@as(usize, 1), switched.len);
    try testing.expectEqualStrings("satis", switched[0].label);

    const declared: manifest.Repo = .{ .kind = .composer, .url = "https://repo.packagist.org" };
    const explicit = try installRepos(a, &.{declared});
    try testing.expectEqual(@as(usize, 1), explicit.len);
    try testing.expectEqualStrings("https://repo.packagist.org", explicit[0].url);
}

test "a package repository that declares its own filter lists is refused, and an empty one is not" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const with = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"filter\":{\"malware\":[]}}", .{});
    const without = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"filter\":{}}", .{});
    const repo_with: manifest.Repo = .{ .kind = .package, .url = "", .name = "inline", .raw = with };
    const repo_empty: manifest.Repo = .{ .kind = .package, .url = "", .name = "inline", .raw = without };
    const composer_repo: manifest.Repo = .{ .kind = .composer, .url = "https://x.test" };

    try testing.expect((try packageFilterRefusal(a, &.{ composer_repo, repo_with })) != null);
    try testing.expect((try packageFilterRefusal(a, &.{repo_empty})) == null);
    try testing.expect((try packageFilterRefusal(a, &.{composer_repo})) == null);
}

test "isPackagistUrl matches packagist and its subdomains, and nothing that only contains the name" {
    try testing.expect(isPackagistUrl("https://repo.packagist.org"));
    try testing.expect(isPackagistUrl("https://packagist.org/"));
    try testing.expect(isPackagistUrl("http://repo.packagist.org/p2/"));
    try testing.expect(!isPackagistUrl("https://packagist.org.evil.example/"));
    try testing.expect(!isPackagistUrl("ftp://packagist.org/"));
}

test "filterDocOf: a repository without metadata advertises no list, as Composer's hasFilter" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const repo: InstallRepo = .{ .label = "r", .url = "https://r.test" };

    const no_meta = try filterDocOf(a,
        \\{"filter":{"lists":{"malware":{"enabled":true}},"summary-url":"lists/summary.json"}}
    , repo);
    try testing.expect(!no_meta.malware);

    const meta = try filterDocOf(a,
        \\{"filter":{"metadata":true,"lists":{"malware":{"enabled":true}},"summary-url":"lists/summary.json"}}
    , repo);
    try testing.expect(meta.malware);
    try testing.expectEqualStrings("https://r.test/lists/summary.json", meta.summary_url);

    const with_template = try filterDocOf(a,
        \\{"metadata-url":"/dist/%package%.json","filter":{"metadata":true,"lists":{"malware":{"enabled":true}},"summary-url":"lists/summary.json"}}
    , repo);
    try testing.expectEqualStrings("https://r.test/dist/%package%.json", with_template.metadata_url);
}

test "filterDocOf: enabled defaults to OFF, and a string \"0\" is off" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const repo: InstallRepo = .{ .label = "r", .url = "https://r.test" };

    const bare = try filterDocOf(a, "{\"filter\":{\"metadata\":true,\"lists\":{\"malware\":{}}}}", repo);
    try testing.expect(!bare.malware);
    const zero = try filterDocOf(a, "{\"filter\":{\"metadata\":true,\"lists\":{\"malware\":{\"enabled\":\"0\"}}}}", repo);
    try testing.expect(!zero.malware);
    const one = try filterDocOf(a, "{\"filter\":{\"metadata\":1,\"lists\":{\"malware\":{\"enabled\":1}}}}", repo);
    try testing.expect(one.malware);
}

test "filterDocOf: an api-url is refused, because Composer would ask it instead of the summary" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const repo: InstallRepo = .{ .label = "r", .url = "https://r.test" };

    try testing.expectError(FilterReadError.UnverifiedFilterApi, filterDocOf(a,
        \\{"filter":{"metadata":true,"lists":{"malware":{"enabled":true}},"api-url":"https://r.test/api/"}}
    , repo));
}

test "filterDocOf: the repository's own filter switch is read as Composer reads it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body =
        \\{"filter":{"metadata":true,"lists":{"malware":{"enabled":true}},"summary-url":"s.json"}}
    ;

    // `filter: false` switches the whole repository off.
    const off = try filterDocOf(a, body, .{ .label = "r", .url = "https://r.test", .user_filter = .{ .bool = false } });
    try testing.expect(!off.malware);

    // An object with malware false switches that one list off.
    const list_off = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"malware\":false}", .{});
    const one = try filterDocOf(a, body, .{ .label = "r", .url = "https://r.test", .user_filter = list_off });
    try testing.expect(!one.malware);

    // Anything else is a refusal, because Composer refuses to run with it.
    const junk = try std.json.parseFromSliceLeaky(std.json.Value, a, "\"yes\"", .{});
    try testing.expectError(FilterReadError.UnsupportedFilterConfig, filterDocOf(a, body, .{ .label = "r", .url = "https://r.test", .user_filter = junk }));
}

test "filterDocOf: a document that is not a JSON object is refused, not read as empty" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const repo: InstallRepo = .{ .label = "r", .url = "https://r.test" };

    try testing.expectError(FilterReadError.MalformedPackagesJson, filterDocOf(a, "[]", repo));
    try testing.expectError(FilterReadError.MalformedPackagesJson, filterDocOf(a, "<html>", repo));
}

test "advisoryForm: the names go in a form body, http_build_query's encoding" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The slash is the whole reason this needs encoding at all, and `[` and `]`
    // are encoded in the KEY because PHP's http_build_query writes them that way
    // — `packages%5B%5D`, not `packages[]`. Composer's request is byte-identical.
    try testing.expectEqualStrings(
        "packages%5B%5D=acme%2Flib",
        try advisoryForm(a, &.{"acme/lib"}),
    );
    try testing.expectEqualStrings(
        "packages%5B%5D=acme%2Flib&packages%5B%5D=acme%2Fdev-tool.x",
        try advisoryForm(a, &.{ "acme/lib", "acme/dev-tool.x" }),
    );

    // No names, no parameters: the caller never sends this, and if it ever did
    // it must not read as "ask about everything".
    try testing.expectEqualStrings("", try advisoryForm(a, &.{}));
}

test "advisoryForm: a full batch keeps every name, and is a body no URL could carry" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var names: std.ArrayList([]const u8) = .empty;
    for (0..advisory_batch_size) |i| {
        try names.append(a, try std.fmt.allocPrint(a, "vendor{d}/package-name-{d}", .{ i, i }));
    }

    const form = try advisoryForm(a, names.items);
    try testing.expectEqual(advisory_batch_size, std.mem.count(u8, form, "packages%5B%5D="));

    // The point of the POST, as a number. Measured against the live endpoint:
    // 6,646 bytes of query string answered 200 and 9,726 answered 414, so one
    // full batch is several times over the line. A GET cannot ask this.
    try testing.expect(form.len > 9_726);
}

test "advisory_batch_size: Composer's ADVISORY_API_BATCH_SIZE" {
    // Not a tuning knob — it is how many names the endpoint is known to answer
    // for in one request, and it is read off ComposerRepository. A change here
    // without a change there is a divergence, so it is pinned.
    try testing.expectEqual(@as(usize, 500), advisory_batch_size);
}

test "filterInfoOf: composer's defaults, which the update path used to invert" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const read = struct {
        fn f(alloc: std.mem.Allocator, body: []const u8, user: ?std.json.Value) !FilterInfo {
            const parsed = try std.json.parseFromSliceLeaky(std.json.Value, alloc, body, .{});
            return filterInfoOf(alloc, "https://r.test", parsed.object, user);
        }
    }.f;

    // `enabled` DEFAULTS TO OFF. `repoPolicy` defaulted it to on, so a
    // repository advertising a list it had switched off was enforced by
    // `ppkg update` and ignored by `ppkg audit` on the same project.
    const off = try read(a,
        \\{"filter":{"metadata":true,"lists":{"malware":{}}}}
    , null);
    try testing.expectEqual(@as(usize, 0), off.lists.len);

    const on = try read(a,
        \\{"filter":{"metadata":true,"lists":{"malware":{"enabled":true}}}}
    , null);
    try testing.expectEqual(@as(usize, 1), on.lists.len);
    try testing.expectEqualStrings("malware", on.lists[0]);

    // A list whose config is not an OBJECT is not a list at all:
    // `!is_array($config)` drops it. `repoPolicy` read `true` as enabled.
    const not_object = try read(a,
        \\{"filter":{"metadata":true,"lists":{"malware":true,"other":"yes"}}}
    , null);
    try testing.expectEqual(@as(usize, 0), not_object.lists.len);

    // No `metadata`, no filter: `hasFilter()` is false whatever else is there.
    const no_meta = try read(a,
        \\{"filter":{"lists":{"malware":{"enabled":true}},"summary-url":"/s.json"}}
    , null);
    try testing.expect(!no_meta.metadata);
    try testing.expectEqual(@as(usize, 0), no_meta.lists.len);
    try testing.expectEqualStrings("", no_meta.summary_url);

    // An EMPTY url is absent, not a url. `repoPolicy` resolved "" against the
    // repository and got `https://r.test/`, then refused it as malformed.
    const empty = try read(a,
        \\{"filter":{"metadata":true,"lists":{"malware":{"enabled":true}},"summary-url":"","api-url":""}}
    , null);
    try testing.expectEqualStrings("", empty.summary_url);
    try testing.expectEqualStrings("", empty.api_url);

    // Both urls, canonicalised against scheme+host for a leading slash.
    const urls = try read(a,
        \\{"filter":{"metadata":true,"lists":{"malware":{"enabled":true}},"summary-url":"/s.json","api-url":"/api/"}}
    , null);
    try testing.expectEqualStrings("https://r.test/s.json", urls.summary_url);
    try testing.expectEqualStrings("https://r.test/api/", urls.api_url);
}

test "filterInfoOf: the project's own repositories[].filter switch" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const body =
        \\{"filter":{"metadata":true,"lists":{"malware":{"enabled":true},"other":{"enabled":true}}}}
    ;
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});

    // `false` switches the whole repository off.
    const all_off = try filterInfoOf(a, "https://r.test", parsed.object, .{ .bool = false });
    try testing.expectEqual(@as(usize, 0), all_off.lists.len);
    try testing.expect(!all_off.metadata);

    // An object switches single lists off BY NAME. The update path ignored this
    // entirely, so an operator's opt-out held on install and audit and not here.
    const one_off = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"malware\":false}", .{});
    const rest = try filterInfoOf(a, "https://r.test", parsed.object, one_off);
    try testing.expectEqual(@as(usize, 1), rest.lists.len);
    try testing.expectEqualStrings("other", rest.lists[0]);

    // Anything else is a refusal, because composer refuses to run with it.
    const junk = try std.json.parseFromSliceLeaky(std.json.Value, a, "\"yes\"", .{});
    try testing.expectError(
        FilterReadError.UnsupportedFilterConfig,
        filterInfoOf(a, "https://r.test", parsed.object, junk),
    );
}

test "advisoriesFor: a metadata document that cannot be read is an ERROR, never a clean answer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cache = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });

    const Ctx = struct {
        template: []const u8,
        pub fn urlFor(self: @This(), alloc: std.mem.Allocator, name: []const u8) ![]const u8 {
            return packagist.urlFromTemplate(alloc, self.template, name);
        }
    };
    const rp: RepoPolicy = .{ .advisory_metadata = true, .metadata_url = "x" };

    // ── the answer arrives ───────────────────────────────────────────────────
    // Seeded fresh, so this reads the cache and asks the network nothing. The
    // cache key is the one `advisoriesFor` builds, which is how the seeded file
    // stands in for the repository's answer.
    const repo = "https://r.test/repo";
    const dir = try std.fs.path.join(a, &.{ cache, "policy", try flatten(a, repo) });
    try Dir.cwd().createDirPath(io, dir);
    try Dir.cwd().writeFile(io, .{
        // `flatten` maps every non-alphanumeric to `-`, so this is the leaf
        // `advisoriesFor` builds for `acme/lib` — not a `~`, which is `metaLeaf`.
        .sub_path = try std.fs.path.join(a, &.{ dir, "adv-acme-lib.json" }),
        .data =
        \\{"security-advisories":[{"advisoryId":"PKSA-x","packageName":"acme/lib","affectedVersions":"<2.0.0","severity":"high"}]}
        ,
    });

    var found = try advisoriesFor(a, io, cache, repo, rp, &.{"acme/lib"}, Ctx{
        .template = "https://r.test/dist/%package%.json",
    });
    try testing.expectEqual(@as(usize, 1), found.count());

    // ── and when it does not ─────────────────────────────────────────────────
    // A repository on a closed port, with nothing cached for it. This used to
    // `catch continue` and hand back an EMPTY map, which every caller reads as
    // "none of these packages has an advisory" — a positive claim of safety
    // made out of a failed request. It must be an error, so that the caller's
    // `ignore-unreachable` decides instead.
    //
    // `secure-http` is lowered for the two calls below and restored: without it
    // the refusal would come from the url check, which proves the wrong thing.
    const saved = fetch.secure_http;
    fetch.secure_http = false;
    defer fetch.secure_http = saved;

    try testing.expectError(fetch.Error.DownloadFailed, advisoriesFor(
        a,
        io,
        cache,
        "http://127.0.0.1:1/repo",
        rp,
        &.{"acme/lib"},
        Ctx{ .template = "http://127.0.0.1:1/dist/%package%.json" },
    ));

    // The api-url path has always refused this; the two now agree.
    try testing.expectError(fetch.Error.DownloadFailed, advisoriesFor(
        a,
        io,
        cache,
        "http://127.0.0.1:1/repo",
        .{ .advisory_api = "http://127.0.0.1:1/api/", .metadata_url = "x" },
        &.{"acme/lib"},
        Ctx{ .template = "http://127.0.0.1:1/dist/%package%.json" },
    ));
}
