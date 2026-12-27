#!/usr/bin/env bash
#
# THE ZIG SURFACE, end to end (docs/COMPOSER-PARITY.md, P6).
#
# Every other suite here is a SIDE-BY-SIDE: the same argv to composer and to
# ppkg, and the bytes must agree. This one cannot be, because Composer has no
# opinion about Zig. So the right-hand side is the toolchain itself:
#
#   * `ppkg zig require <owner/repo>` must produce a project that `zig build`
#     builds and whose dependency `@import` RESOLVES. That is the only claim
#     worth making, and a unit test cannot make it — it needs a real fetch, a
#     real build and a real import. `ppkg zig init` must do the same for a
#     project that was already using `zig fetch --save`, without a network.
#   * `ppkg zig install` must install the LOCK. A requirement the lock does
#     not answer is a refusal that names it, the way `composer install`
#     refuses one, and never a reason to go to the network.
#   * `update`, `remove` and `list` must each leave the four files agreeing
#     with one another, and `update`/`remove` must move no pin they were not
#     asked to move.
#   * the generated `build.zig.zon` must still hold everything ppkg does not
#     own, `.fingerprint` first among them.
#   * every refusal must be a SENTENCE and an exit status, not an error name.
#
# Needs: zig, git, and a network for the one real fetch. $PPKG, else
# ../../../zig-out/bin/ppkg.
#
#   ./run.sh              check, exit non-zero on a row that moved
#   ./run.sh --record     the same, and rewrite RECORDED.txt
set -u
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
root=$(cd -- "$here/../../.." && pwd)
ppkg=${PPKG:-$root/zig-out/bin/ppkg}
record=0
[ "${1:-}" = "--record" ] && record=1

for tool in zig git; do
    command -v "$tool" >/dev/null || { echo "need $tool on PATH" >&2; exit 2; }
done
[ -x "$ppkg" ] || { echo "no ppkg binary at $ppkg — run 'zig build' first, or set \$PPKG" >&2; exit 2; }

work=$(mktemp -d) || exit 2
if [ -n "${ZP_KEEP:-}" ]; then
    trap 'echo "kept: $work" >&2' EXIT
else
    trap 'rm -rf "$work"' EXIT
fi
export NO_COLOR=1 COLUMNS=1000
# A cache of its own, so a row cannot pass only because a previous run left the
# package behind, and cannot fail because somebody else's run is mid-write.
export HKM_PKG_CACHE="$work/cache"
export ZIG_GLOBAL_CACHE_DIR="$work/zig-cache"

rows=()
fails=0
mark() { printf '%-56s %s\n' "$1" "$2"; rows+=("$(printf '%-56s %s' "$1" "$2")"); }

# The package this suite adds. Pinned to a tag that exists: the suite is about
# ppkg's behaviour, and a moving target would make a red row ambiguous.
pkg="AlfaCode-Team/hkm-string"
tag="v0.1.0"
key="hkm_string"

fresh() {
    rm -rf "$work/proj"
    mkdir -p "$work/proj"
    ( cd "$work/proj" && zig init >/dev/null 2>&1 )
}

# A row that must hold. `$2` is a shell test over the project.
holds() {
    local label="$1" cond="$2" m='ok'
    if ! ( cd "$work/proj" && eval "$cond" ) >/dev/null 2>&1; then
        m="DOES NOT HOLD: $cond"; fails=$((fails+1))
    fi
    mark "$label" "$m"
}

# A refusal: this exit status, and a message that is a sentence rather than an
# error name. `ppkg stopped: LsRemoteFailed` passed every other check this
# suite makes until this row was written.
refuses() {
    local label="$1" want="$2"; shift 2
    local out status m='ok'
    out=$( cd "$work/proj" && "$ppkg" "$@" 2>&1 ); status=$?
    if [ "$status" != "$want" ]; then
        m="DIFFERS: exit want=$want got=$status"; fails=$((fails+1))
    elif printf '%s' "$out" | grep -qE 'ppkg stopped:|error\.[A-Z]'; then
        m="DIFFERS: an error NAME reached the screen"; fails=$((fails+1))
    elif ! printf '%s' "$out" | grep -qE '[a-z]{3,}[^|]*\.'; then
        m="DIFFERS: no sentence in the output"; fails=$((fails+1))
    fi
    mark "$label" "$m"
}

echo "== require: one name, and the project is wired"
fresh
if ! ( cd "$work/proj" && "$ppkg" zig require "$pkg" ) > "$work/require.log" 2>&1; then
    echo "ppkg zig require failed; see $work/require.log" >&2
    cat "$work/require.log" >&2
    exit 2
fi

holds "ppkg.json names the package"        "grep -q '\"$pkg\"' ppkg.json"
holds "ppkg.json holds a RANGE, not a pin" "grep -qE '\"\\^[0-9]+\\.[0-9]+\"' ppkg.json"
holds "ppkg.lock pins the tag"             "grep -q '\"version\": \"$tag\"' ppkg.lock"
holds "ppkg.lock pins a COMMIT"            "grep -qE '\"reference\": \"[0-9a-f]{40}\"' ppkg.lock"
holds "ppkg.lock carries a content-hash"   "grep -qE '\"content-hash\": \"[0-9a-f]{64}\"' ppkg.lock"
holds "ppkg.lock says which zig wrote it"  "grep -qE '\"zig\": \"[0-9]+\\.' ppkg.lock"
holds "ppkg.lock says not to edit it"      "grep -q 'Do not edit it' ppkg.lock"
holds "build.zig.zon has the dependency"   "grep -q '\\.$key = \\.{' build.zig.zon"
holds "its url is zig's pinned spelling"   "grep -qE '\\.url = \"git\\+https://[^\"]+\\?ref=$tag#[0-9a-f]{40}\"' build.zig.zon"
holds "the hash carries name and version"  "grep -qE '\\.hash = \"${key}-[0-9]+\\.[0-9]+\\.[0-9]+-' build.zig.zon"
holds "the hook was generated"             "test -f ppkg_deps.zig"
holds "the hook says DO NOT EDIT"          "grep -q 'DO NOT EDIT' ppkg_deps.zig"
holds "the hook names the module"          "grep -q 'module.addImport(\"$key\"' ppkg_deps.zig"

echo
echo "== what ppkg does NOT own in build.zig.zon survived"
# The fingerprint is the one that matters: Zig's own manifest calls
# regenerating it on a fork hostile, so a generator that rewrote the whole file
# could silently change what the package IS.
holds "the fingerprint is untouched"       "grep -qE '\\.fingerprint = 0x[0-9a-f]+' build.zig.zon"
holds "its security comment is untouched"  "grep -q 'security and trust implications' build.zig.zon"
holds "minimum_zig_version is untouched"   "grep -q '.minimum_zig_version' build.zig.zon"
holds "paths are untouched"                "grep -q '\"build.zig\"' build.zig.zon"
holds "the name is untouched"              "grep -q '.name = .proj' build.zig.zon"

echo
echo "== the dependency actually builds and imports"
# The claim no unit test can make. One line is added to build.zig — the same
# line ppkg printed — and then the dependency is USED.
( cd "$work/proj" && python3 - <<'PY'
s = open("build.zig").read()
anchor = "    b.installArtifact(exe);"
assert s.count(anchor) == 1, "zig init's build.zig changed shape"
line = '    @import("ppkg_deps.zig").addAll(b, mod, .{ .target = target, .optimize = optimize });\n\n'
open("build.zig", "w").write(s.replace(anchor, line + anchor))
PY
) || { echo "could not wire build.zig" >&2; exit 2; }

cat >> "$work/proj/src/root.zig" <<'ZIG'

test "the ppkg-managed dependency imports" {
    const dep = @import("hkm_string");
    const shout = try dep.strtoupper(std.testing.allocator, "ppkg");
    defer std.testing.allocator.free(shout);
    try std.testing.expectEqualStrings("PPKG", shout);
}
ZIG

if ( cd "$work/proj" && zig build test ) > "$work/build.log" 2>&1; then
    mark "zig build test passes with the dependency" "ok"
else
    mark "zig build test passes with the dependency" "DOES NOT HOLD: see the log"
    fails=$((fails+1))
    tail -20 "$work/build.log" >&2
fi

echo
echo "== install: a second machine resolves nothing"
# What a fresh checkout is: the two committed files, and neither the generated
# manifest field nor the hook.
rm -f "$work/proj/ppkg_deps.zig"
python3 - "$work/proj/build.zig.zon" <<'PY'
import re, sys
p = sys.argv[1]
s = open(p).read()
open(p, "w").write(re.sub(r"\.dependencies = \.\{.*?\n    \},", ".dependencies = .{},", s, flags=re.S))
PY
out=$( cd "$work/proj" && "$ppkg" zig install 2>&1 ); status=$?
if [ "$status" != 0 ]; then
    mark "install from the lock succeeds" "DIFFERS: exit $status"; fails=$((fails+1))
elif ! printf '%s' "$out" | grep -q 'from ppkg.lock'; then
    mark "install from the lock succeeds" "DIFFERS: it resolved instead of reading the lock"; fails=$((fails+1))
else
    mark "install from the lock succeeds" "ok"
fi
holds "it regenerated the dependency"      "grep -q '\\.$key = \\.{' build.zig.zon"
holds "it regenerated the hook"            "test -f ppkg_deps.zig"
holds "it did NOT rewrite the lock"        "grep -q '\"version\": \"$tag\"' ppkg.lock"

if ( cd "$work/proj" && zig build test ) >> "$work/build.log" 2>&1; then
    mark "and the rebuilt project still builds" "ok"
else
    mark "and the rebuilt project still builds" "DOES NOT HOLD: see the log"
    fails=$((fails+1))
fi

echo
echo "== a dependency ppkg.json does not name is NAMED, never dropped"
python3 - "$work/proj/build.zig.zon" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
anchor = "        .hkm_string = .{"
assert s.count(anchor) == 1
open(p, "w").write(s.replace(anchor, '        .sibling = .{\n            .path = "../sibling",\n        },\n' + anchor))
PY
out=$( cd "$work/proj" && "$ppkg" zig install 2>&1 ); status=$?
if [ "$status" != 1 ]; then
    mark "install refuses, exit 1" "DIFFERS: exit $status"; fails=$((fails+1))
elif ! printf '%s' "$out" | grep -q 'sibling'; then
    # The row that found a real defect: the key was read off an AST freed
    # before the screen was drawn, and printed as replacement characters.
    mark "install refuses, exit 1" "DIFFERS: it did not name the dependency"; fails=$((fails+1))
else
    mark "install refuses, exit 1" "ok"
fi
holds "and wrote nothing: the entry is still there" "grep -q '.sibling' build.zig.zon"

out=$( cd "$work/proj" && "$ppkg" zig install --prune 2>&1 ); status=$?
if [ "$status" != 0 ]; then
    mark "--prune drops it, exit 0" "DIFFERS: exit $status"; fails=$((fails+1))
elif ! printf '%s' "$out" | grep -q 'Dropped from build.zig.zon'; then
    mark "--prune drops it, exit 0" "DIFFERS: it dropped it without saying so"; fails=$((fails+1))
else
    mark "--prune drops it, exit 0" "ok"
fi
holds "and the entry is gone"              "! grep -q '.sibling' build.zig.zon"

echo
echo "== lazy: stated in ppkg.json, honoured all the way to build.zig"
# Lazy is a fact about THIS project's build, not about the package, so it can
# only be stated here. The chain under test is ppkg.json -> ppkg.lock ->
# build.zig.zon -> ppkg_deps.zig, and `b.dependency` where `b.lazyDependency`
# belongs turns an optional dependency into a required one.
python3 - "$work/proj/ppkg.json" "$pkg" <<'LAZY'
import json, sys
p = sys.argv[1]
m = json.load(open(p))
m["lazy"] = [sys.argv[2]]
json.dump(m, open(p, "w"), indent=4)
LAZY
out=$( cd "$work/proj" && "$ppkg" zig install 2>&1 ); status=$?
if [ "$status" != 0 ]; then
    mark "marking it lazy rewrites, exit 0" "DIFFERS: exit $status"; fails=$((fails+1))
elif ! printf '%s' "$out" | grep -q 'from ppkg.lock'; then
    # `lazy` is not a version: it moves the content-hash and no pin, so the
    # lock is rewritten from the pins it already holds and nothing is fetched.
    mark "marking it lazy rewrites, exit 0" "DIFFERS: it went back to the network"; fails=$((fails+1))
else
    mark "marking it lazy rewrites, exit 0" "ok"
fi
holds "the lock records it as lazy"        "grep -q '\"lazy\": true' ppkg.lock"
holds "build.zig.zon marks it lazy"        "grep -q '\.lazy = true' build.zig.zon"
holds "the hook asks for it lazily"        "grep -q 'b.lazyDependency(\"$key\"' ppkg_deps.zig"
holds "and no longer eagerly"              "! grep -q 'b.dependency(\"$key\"' ppkg_deps.zig"
if ( cd "$work/proj" && zig build test ) >> "$work/build.log" 2>&1; then
    mark "a lazy dependency still builds and imports" "ok"
else
    mark "a lazy dependency still builds and imports" "DOES NOT HOLD: see the log"
    fails=$((fails+1))
fi

echo
echo "== the zig requirement is a requirement"
# `"require": { "zig": "^0.17" }` was parsed and never checked, which is this
# repository's worst state (R4). Both directions are rows, and ppkg.json is
# restored byte for byte afterwards so the rows below still see what they expect.
cp "$work/proj/ppkg.json" "$work/ppkg.json.bak"
zigv=$( zig version )
setzig() {
    python3 - "$work/proj/ppkg.json" "$1" <<'ZV'
import json, sys
p = sys.argv[1]
m = json.load(open(p))
m["require"] = {"zig": sys.argv[2], **m["require"]}
json.dump(m, open(p, "w"), indent=4)
ZV
}
setzig ">=0.17 <0.99"
out=$( cd "$work/proj" && "$ppkg" zig install 2>&1 ); status=$?
if [ "$status" != 0 ]; then
    mark "a satisfied zig requirement installs" "DIFFERS: exit $status"; fails=$((fails+1))
else
    mark "a satisfied zig requirement installs" "ok"
fi
cp "$work/ppkg.json.bak" "$work/proj/ppkg.json"
setzig "^0.99"
lock_before=$(cat "$work/proj/ppkg.lock")
out=$( cd "$work/proj" && "$ppkg" zig install 2>&1 ); status=$?
if [ "$status" != 1 ]; then
    mark "an unsatisfied one refuses, exit 1" "DIFFERS: exit $status"; fails=$((fails+1))
elif ! printf '%s' "$out" | grep -q "requires zig \^0.99; this is $zigv"; then
    mark "an unsatisfied one refuses, exit 1" "DIFFERS: it did not name both versions"; fails=$((fails+1))
elif printf '%s' "$out" | grep -qE 'ppkg stopped:|error\.[A-Z]'; then
    mark "an unsatisfied one refuses, exit 1" "DIFFERS: an error NAME reached the screen"; fails=$((fails+1))
else
    mark "an unsatisfied one refuses, exit 1" "ok"
fi
if [ "$lock_before" != "$(cat "$work/proj/ppkg.lock")" ]; then
    mark "and wrote nothing" "DIFFERS: the lock changed"; fails=$((fails+1))
else
    mark "and wrote nothing" "ok"
fi
cp "$work/ppkg.json.bak" "$work/proj/ppkg.json"
holds "ppkg.json is back as it was"        "diff -q ppkg.json '$work/ppkg.json.bak'"

echo
echo "== --dry-run and --frozen-lockfile"
python3 - "$work/proj/ppkg.json" <<'PY'
import sys, re
p = sys.argv[1]
s = open(p).read()
open(p, "w").write(re.sub(r'"\^[0-9]+\.[0-9]+"', '"*"', s))
PY
before=$(cat "$work/proj/ppkg.lock")
out=$( cd "$work/proj" && "$ppkg" zig install --dry-run 2>&1 ); status=$?
if [ "$status" != 0 ]; then
    mark "--dry-run exits 0" "DIFFERS: exit $status"; fails=$((fails+1))
elif ! printf '%s' "$out" | grep -q 'nothing written'; then
    mark "--dry-run exits 0" "DIFFERS: it did not say it wrote nothing"; fails=$((fails+1))
else
    mark "--dry-run exits 0" "ok"
fi
if [ "$before" != "$(cat "$work/proj/ppkg.lock")" ]; then
    mark "--dry-run wrote nothing" "DIFFERS: the lock changed"; fails=$((fails+1))
else
    mark "--dry-run wrote nothing" "ok"
fi
refuses "--frozen-lockfile refuses a stale lock" 1 zig install --frozen-lockfile

echo
echo "== init: adopt a project that was managed with zig fetch --save"
# The reason this command exists. A project already using `zig fetch --save`
# cannot run `ppkg zig install` — the install refuses every dependency it did
# not put there — and `init` is the way out, with NO network: `owner/repo` and
# the ref are inside the pinned URL, and the version is inside the package hash.
fresh
( cd "$work/proj" && zig fetch --save "git+https://github.com/$pkg?ref=$tag" ) >/dev/null 2>&1 \
    || { echo "zig fetch --save failed" >&2; exit 2; }
cp "$work/proj/build.zig.zon" "$work/zon.before-init"

out=$( cd "$work/proj" && "$ppkg" zig init 2>&1 ); status=$?
if [ "$status" != 0 ]; then
    mark "init adopts, exit 0" "DIFFERS: exit $status"; fails=$((fails+1))
elif ! printf '%s' "$out" | grep -q 'Adopted into ppkg.json'; then
    mark "init adopts, exit 0" "DIFFERS: it adopted without saying so"; fails=$((fails+1))
else
    mark "init adopts, exit 0" "ok"
fi
holds "ppkg.json now names the package"    "grep -q '\"$pkg\"' ppkg.json"
holds "as a RANGE, not as the pin"         "grep -qE '\"\\^[0-9]+\\.[0-9]+\"' ppkg.json"
holds "it took the name from build.zig.zon" "grep -q '\"name\": \"proj\"' ppkg.json"
# `.minimum_zig_version` means `>=`, so it is adopted as `>=`. A caret would
# also rule out the next minor, which the project never said.
holds "and minimum_zig_version as a >= floor" "grep -qE '\"zig\": \">=[0-9]+\\.' ppkg.json"
holds "ppkg.lock pins the tag"             "grep -q '\"version\": \"$tag\"' ppkg.lock"
holds "ppkg.lock pins the commit"          "grep -qE '\"reference\": \"[0-9a-f]{40}\"' ppkg.lock"
holds "ppkg.lock carries the zon's hash"   "grep -qE '\"hash\": \"${key}-[0-9]+\\.' ppkg.lock"
holds "the hook was generated"             "grep -q 'addImport(\"$key\"' ppkg_deps.zig"
# Adoption changes nothing about what the project BUILDS, so there is no reason
# to hand anybody a diff of their own manifest.
holds "build.zig.zon was not touched"      "diff -q build.zig.zon '$work/zon.before-init'"

cp "$work/proj/ppkg.lock" "$work/lock.after-init"
out=$( cd "$work/proj" && "$ppkg" zig install 2>&1 ); status=$?
if [ "$status" != 0 ]; then
    mark "install after init resolves nothing" "DIFFERS: exit $status"; fails=$((fails+1))
elif ! printf '%s' "$out" | grep -q 'from ppkg.lock'; then
    mark "install after init resolves nothing" "DIFFERS: it went to the network"; fails=$((fails+1))
else
    mark "install after init resolves nothing" "ok"
fi
holds "and the lock it wrote is byte-identical" "diff -q ppkg.lock '$work/lock.after-init'"

( cd "$work/proj" && python3 - <<'PY'
s = open("build.zig").read()
anchor = "    b.installArtifact(exe);"
assert s.count(anchor) == 1, "zig init's build.zig changed shape"
line = '    @import("ppkg_deps.zig").addAll(b, mod, .{ .target = target, .optimize = optimize });\n\n'
open("build.zig", "w").write(s.replace(anchor, line + anchor))
PY
) || { echo "could not wire build.zig" >&2; exit 2; }
cat >> "$work/proj/src/root.zig" <<'ZIG'

test "the adopted dependency imports" {
    const dep = @import("hkm_string");
    const shout = try dep.strtoupper(std.testing.allocator, "ppkg");
    defer std.testing.allocator.free(shout);
    try std.testing.expectEqualStrings("PPKG", shout);
}
ZIG
if ( cd "$work/proj" && zig build test ) >> "$work/build.log" 2>&1; then
    mark "the adopted project builds and imports" "ok"
else
    mark "the adopted project builds and imports" "DOES NOT HOLD: see the log"
    fails=$((fails+1))
fi

echo
echo "== init is ADDITIVE, where composer init overwrites"
# MEASURED 2026-12-26, Composer 2.11.4: `composer init --no-interaction
# --name=probe/a` over a composer.json requiring two packages left `"require":
# {}` behind and exited 0. `ppkg init` copies that, because a script written
# for `composer init` has to behave the same. Nothing was ever written against
# a `composer init` for Zig, so nothing here has to lose a manifest.
python3 - "$work/proj/ppkg.json" "$pkg" <<'ADD'
import json, sys
p = sys.argv[1]
m = json.load(open(p))
m["require"][sys.argv[2]] = ">=0.1.0"          # a constraint a person chose
m["scripts"] = {"test": "zig build test"}       # a block init knows nothing of
m["description"] = "hand written"
json.dump(m, open(p, "w"), indent=4)
ADD
out=$( cd "$work/proj" && "$ppkg" zig init 2>&1 ); status=$?
if [ "$status" != 0 ]; then
    mark "a second init exits 0" "DIFFERS: exit $status"; fails=$((fails+1))
elif printf '%s' "$out" | grep -q 'Adopted into ppkg.json'; then
    mark "a second init exits 0" "DIFFERS: it adopted something already named"; fails=$((fails+1))
else
    mark "a second init exits 0" "ok"
fi
holds "the hand-written constraint survived" "grep -q '\">=0.1.0\"' ppkg.json"
holds "a block init knows nothing of survived" "grep -q 'zig build test' ppkg.json"
holds "and the description survived"       "grep -q 'hand written' ppkg.json"

echo
echo "== init refuses what it cannot name, and writes nothing"
cp "$work/proj/ppkg.json" "$work/json.before-refusal"
python3 - "$work/proj/build.zig.zon" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
anchor = "        .hkm_string = .{"
assert s.count(anchor) == 1
open(p, "w").write(s.replace(anchor, '        .sibling = .{\n            .path = "../sibling",\n        },\n' + anchor))
PY
out=$( cd "$work/proj" && "$ppkg" zig init 2>&1 ); status=$?
if [ "$status" != 1 ]; then
    mark "init refuses a path dependency, exit 1" "DIFFERS: exit $status"; fails=$((fails+1))
elif ! printf '%s' "$out" | grep -q 'sibling'; then
    mark "init refuses a path dependency, exit 1" "DIFFERS: it did not name it"; fails=$((fails+1))
elif ! printf '%s' "$out" | grep -q 'path dependency'; then
    mark "init refuses a path dependency, exit 1" "DIFFERS: it did not say why"; fails=$((fails+1))
else
    mark "init refuses a path dependency, exit 1" "ok"
fi
holds "and ppkg.json is untouched"         "diff -q ppkg.json '$work/json.before-refusal'"
python3 - "$work/proj/build.zig.zon" <<'PY'
import sys, re
p = sys.argv[1]
s = open(p).read()
open(p, "w").write(re.sub(r"\s*\.sibling = \.\{\n\s*\.path = \"\.\./sibling\",\n\s*\},", "", s))
PY
holds "the stray entry is gone again"      "! grep -q '.sibling' build.zig.zon"

echo
echo "== update: the whole project, or the names given, and nothing else"
# A partial update is the DEFAULT everywhere in Composer, MEASURED 2026-12-26:
# `composer update psr/log` reported `0 installs, 1 update, 0 removals` and
# left its sibling at the version it was locked to. Showing the sibling stay
# put needs two packages and so two real fetches; the decision itself is pinned
# by the `mustResolve` unit test, and what this suite can show with one package
# is the half that matters most — an update that names something else resolves
# NOTHING.
python3 - "$work/proj/ppkg.json" "$pkg" <<'FIX'
import json, sys
p = sys.argv[1]
m = json.load(open(p))
m["require"][sys.argv[2]] = "^0.1"
json.dump(m, open(p, "w"), indent=4)
FIX
( cd "$work/proj" && "$ppkg" zig install ) >/dev/null 2>&1

out=$( cd "$work/proj" && "$ppkg" zig update 2>&1 ); status=$?
if [ "$status" != 0 ]; then
    mark "update with no names re-resolves, exit 0" "DIFFERS: exit $status"; fails=$((fails+1))
elif ! printf '%s' "$out" | grep -q '(resolved,'; then
    mark "update with no names re-resolves, exit 0" "DIFFERS: it read the lock instead"; fails=$((fails+1))
else
    mark "update with no names re-resolves, exit 0" "ok"
fi

out=$( cd "$work/proj" && "$ppkg" zig update "$pkg" 2>&1 ); status=$?
if [ "$status" != 0 ] || ! printf '%s' "$out" | grep -q '(resolved,'; then
    mark "update <the package> re-resolves it" "DIFFERS: exit $status"; fails=$((fails+1))
else
    mark "update <the package> re-resolves it" "ok"
fi

lock_before=$(cat "$work/proj/ppkg.lock")
out=$( cd "$work/proj" && "$ppkg" zig update acme/nope 2>&1 ); status=$?
if [ "$status" != 0 ]; then
    mark "update <a name nobody requires>, exit 0" "DIFFERS: exit $status"; fails=$((fails+1))
elif ! printf '%s' "$out" | grep -q 'not required in ppkg.json'; then
    mark "update <a name nobody requires>, exit 0" "DIFFERS: it said nothing about it"; fails=$((fails+1))
elif ! printf '%s' "$out" | grep -q 'from ppkg.lock'; then
    # The partial guarantee: a typo must not become a bump of the whole project.
    mark "update <a name nobody requires>, exit 0" "DIFFERS: it re-resolved everything"; fails=$((fails+1))
else
    mark "update <a name nobody requires>, exit 0" "ok"
fi
if [ "$lock_before" != "$(cat "$work/proj/ppkg.lock")" ]; then
    mark "and it moved no pin"                 "DIFFERS: the lock changed"; fails=$((fails+1))
else
    mark "and it moved no pin"                 "ok"
fi

echo
echo "== remove: out of all three files, and nothing else re-resolved"
# `modules` and `lazy` go with it. Composer's `remove` touches only `require`
# because it has no counterpart to either; leaving them would leave ppkg.json
# saying how to import a package the project no longer has.
python3 - "$work/proj/ppkg.json" "$pkg" <<'MARK'
import json, sys
p = sys.argv[1]
m = json.load(open(p))
m["modules"] = {sys.argv[2]: "strings"}
m["lazy"] = [sys.argv[2]]
json.dump(m, open(p, "w"), indent=4)
MARK
( cd "$work/proj" && "$ppkg" zig install ) >/dev/null 2>&1

out=$( cd "$work/proj" && "$ppkg" zig remove "$pkg" 2>&1 ); status=$?
if [ "$status" != 0 ]; then
    mark "remove exits 0"                      "DIFFERS: exit $status"; fails=$((fails+1))
elif ! printf '%s' "$out" | grep -q 'Removed from ppkg.json'; then
    mark "remove exits 0"                      "DIFFERS: it removed without saying so"; fails=$((fails+1))
elif printf '%s' "$out" | grep -q 'does not name'; then
    # It would have, before `Options.dropping`: the entry it had just taken out
    # of ppkg.json was still in build.zig.zon, and so read as somebody else's.
    mark "remove exits 0"                      "DIFFERS: it refused its own removal as unmanaged"; fails=$((fails+1))
else
    mark "remove exits 0"                      "ok"
fi
holds "ppkg.json no longer requires it"    "! grep -q '\"$pkg\"' ppkg.json"
holds "its modules override went with it"  "! grep -q 'strings' ppkg.json"
holds "its lazy entry went with it"        "! grep -q 'lazy' ppkg.json"
holds "ppkg.lock no longer pins it"        "! grep -q '\"$pkg\"' ppkg.lock"
holds "build.zig.zon no longer holds it"   "! grep -q '\\.$key = \\.{' build.zig.zon"
holds "and the hook no longer imports it"  "! grep -q 'addImport(\"$key\"' ppkg_deps.zig"
holds "the fingerprint survived the removal" "grep -qE '\\.fingerprint = 0x[0-9a-f]+' build.zig.zon"

out=$( cd "$work/proj" && "$ppkg" zig remove acme/nope 2>&1 ); status=$?
if [ "$status" != 0 ]; then
    mark "remove <a name nobody requires>, exit 0" "DIFFERS: exit $status"; fails=$((fails+1))
elif ! printf '%s' "$out" | grep -q 'not required in ppkg.json'; then
    mark "remove <a name nobody requires>, exit 0" "DIFFERS: it said nothing about it"; fails=$((fails+1))
else
    mark "remove <a name nobody requires>, exit 0" "ok"
fi

echo
echo "== list: reports the three files, and its exit status says ready or not"
( cd "$work/proj" && "$ppkg" zig require "$pkg" ) >/dev/null 2>&1
out=$( cd "$work/proj" && "$ppkg" zig list 2>&1 ); status=$?
if [ "$status" != 0 ]; then
    mark "list on a wired project, exit 0"     "DIFFERS: exit $status"; fails=$((fails+1))
elif ! printf '%s' "$out" | grep -q 'ready'; then
    mark "list on a wired project, exit 0"     "DIFFERS: it did not say it was ready"; fails=$((fails+1))
else
    mark "list on a wired project, exit 0"     "ok"
fi
for want in "$pkg" "ppkg.lock" "build.zig.zon" "ppkg_deps.zig" "Toolchain"; do
    if printf '%s' "$out" | grep -q -- "$want"; then
        mark "list names $want" "ok"
    else
        mark "list names $want" "DIFFERS: absent"; fails=$((fails+1))
    fi
done

mv "$work/proj/ppkg.lock" "$work/lock.parked"
out=$( cd "$work/proj" && "$ppkg" zig list 2>&1 ); status=$?
if [ "$status" != 1 ]; then
    mark "list with no lock, exit 1"           "DIFFERS: exit $status"; fails=$((fails+1))
elif ! printf '%s' "$out" | grep -q 'missing'; then
    mark "list with no lock, exit 1"           "DIFFERS: it did not say what was missing"; fails=$((fails+1))
else
    mark "list with no lock, exit 1"           "ok"
fi
mv "$work/lock.parked" "$work/proj/ppkg.lock"

echo
echo "== remove must not say one thing and do another"
# A name the LOCK holds and ppkg.json does not — what happens when somebody
# deletes a require line by hand. `remove` once reported "there is nothing to
# remove" and deleted the dependency from build.zig.zon anyway, because every
# name given was passed to the drop list rather than only the ones really found.
cp "$work/proj/ppkg.json" "$work/json.before-orphan"
python3 - "$work/proj/ppkg.json" "$pkg" <<'ORPHAN'
import json, sys
p = sys.argv[1]
m = json.load(open(p))
m["require"].pop(sys.argv[2], None)
json.dump(m, open(p, "w"), indent=4)
ORPHAN
out=$( cd "$work/proj" && "$ppkg" zig remove "$pkg" 2>&1 ); status=$?
if [ "$status" != 1 ]; then
    mark "remove <a name only the lock holds>, exit 1" "DIFFERS: exit $status"; fails=$((fails+1))
elif printf '%s' "$out" | grep -q 'nothing to remove'; then
    mark "remove <a name only the lock holds>, exit 1" "DIFFERS: it claimed there was nothing to do"; fails=$((fails+1))
elif ! printf '%s' "$out" | grep -q "$key"; then
    mark "remove <a name only the lock holds>, exit 1" "DIFFERS: it did not name the dependency"; fails=$((fails+1))
else
    mark "remove <a name only the lock holds>, exit 1" "ok"
fi
holds "and the dependency is still there"  "grep -q '\\.$key = \\.{' build.zig.zon"
cp "$work/json.before-orphan" "$work/proj/ppkg.json"

out=$( cd "$work/proj" && "$ppkg" zig remove "$pkg" --dry-run 2>&1 ); status=$?
if [ "$status" != 0 ]; then
    mark "remove --dry-run exits 0"            "DIFFERS: exit $status"; fails=$((fails+1))
elif printf '%s' "$out" | grep -q 'Removed from ppkg.json'; then
    # A heading in the past tense is a sentence a --dry-run did not earn.
    mark "remove --dry-run exits 0"            "DIFFERS: it claimed a write it did not make"; fails=$((fails+1))
elif ! printf '%s' "$out" | grep -q 'Would be removed'; then
    mark "remove --dry-run exits 0"            "DIFFERS: it did not say what it would do"; fails=$((fails+1))
else
    mark "remove --dry-run exits 0"            "ok"
fi
holds "and ppkg.json still requires it"    "grep -q '\"$pkg\"' ppkg.json"

echo
echo "== install installs the LOCK, the way composer install does"
# MEASURED against Composer 2.11.4 on 2026-12-27, on a project locked to
# psr/log 1.0.0:
#
#   * psr/container added to composer.json by hand →
#     `- Required package "psr/container" is not present in the lock file.`, 4
#   * the psr/log constraint hand-edited to ^3.0 →
#     `- Required package "psr/log" is in the lock file as "1.0.0" but that
#       does not satisfy your constraint "^3.0".`, 4
#   * composer.lock DELETED → no refusal: it resolves and writes one, 0
#   * minimum-stability added, so the content hash moved while every locked
#     version still answered → a warning, and exit 0
#
# All four are reproduced below, because `install` is the command CI runs and
# an install that quietly resolves whatever the lock was missing builds
# something no lock file describes.
cp "$work/proj/ppkg.json" "$work/json.before-strict"
cp "$work/proj/ppkg.lock" "$work/lock.before-strict"

# An install that must refuse, with the sentence naming WHICH requirement.
strict_refuses() {
    local label="$1" want_text="$2"
    local out status m='ok'
    out=$( cd "$work/proj" && "$ppkg" zig install 2>&1 ); status=$?
    if [ "$status" != 1 ]; then
        m="DIFFERS: exit want=1 got=$status"; fails=$((fails+1))
    elif ! printf '%s' "$out" | grep -qF "$want_text"; then
        m="DIFFERS: it never said: $want_text"; fails=$((fails+1))
    elif printf '%s' "$out" | grep -q 'Could not read that repository'; then
        # The refusal has to come BEFORE the network. Reaching a fetch failure
        # means it went looking for a package the lock had already settled.
        m="DIFFERS: it went to the network first"; fails=$((fails+1))
    fi
    mark "$label" "$m"
}

python3 - "$work/proj/ppkg.json" <<'ADDUNLOCKED'
import json, sys
p = sys.argv[1]
m = json.load(open(p))
m["require"]["acme/nope"] = "^1.0"
json.dump(m, open(p, "w"), indent=4)
ADDUNLOCKED
strict_refuses "a requirement the lock lacks, exit 1" '"acme/nope" is not present in ppkg.lock.'
holds "and the lock was not touched"       "cmp -s ppkg.lock '$work/lock.before-strict'"
holds "nor build.zig.zon"                  "grep -q '\\.$key = \\.{' build.zig.zon"
holds "and acme/nope reached neither"      "! grep -q 'acme' ppkg.lock build.zig.zon"
out=$( cd "$work/proj" && "$ppkg" zig install 2>&1 )
if printf '%s' "$out" | grep -q 'ppkg zig update'; then
    mark "and the refusal names the way out"  "ok"
else
    mark "and the refusal names the way out"  "DIFFERS: it refused without saying what to run"; fails=$((fails+1))
fi

# The second wording: in the lock, but at a version the manifest has since
# ruled out. A matching content-hash could never have caught this.
cp "$work/json.before-strict" "$work/proj/ppkg.json"
python3 - "$work/proj/ppkg.json" "$pkg" <<'OUTOFRANGE'
import json, sys
p = sys.argv[1]
m = json.load(open(p))
m["require"][sys.argv[2]] = "^99.0"
json.dump(m, open(p, "w"), indent=4)
OUTOFRANGE
strict_refuses "a pin the constraint now rules out, exit 1" 'does not satisfy your constraint "^99.0".'
out=$( cd "$work/proj" && "$ppkg" zig install 2>&1 )
if printf '%s' "$out" | grep -qE 'is in ppkg\.lock as "[0-9]+\.[0-9]+\.[0-9]+"'; then
    mark "and it quotes the version it compared"  "ok"
else
    mark "and it quotes the version it compared"  "DIFFERS: it did not say what the lock holds"; fails=$((fails+1))
fi
cp "$work/json.before-strict" "$work/proj/ppkg.json"

# The hatch the refusal names, on the shape a bad merge produces: the
# requirement is in ppkg.json and the lock has lost it.
python3 - "$work/proj/ppkg.lock" <<'EMPTYLOCK'
import json, sys
p = sys.argv[1]
l = json.load(open(p))
l["packages"] = []
json.dump(l, open(p, "w"), indent=4)
EMPTYLOCK
strict_refuses "a lock a merge emptied, exit 1" "is not present in ppkg.lock."
# Not a command substitution: `fails` has to survive, and a subshell's
# increment does not.
if ( cd "$work/proj" && "$ppkg" zig update "$pkg" ) >/dev/null 2>&1; then
    mark "and zig update <pkg> is the way out"  "ok"
else
    mark "and zig update <pkg> is the way out"  "DIFFERS: the hatch failed"; fails=$((fails+1))
fi
out=$( cd "$work/proj" && "$ppkg" zig install 2>&1 ); status=$?
if [ "$status" = 0 ]; then
    mark "then install goes through"           "ok"
else
    mark "then install goes through"           "DIFFERS: exit $status"; fails=$((fails+1))
fi

# A lock that does not exist is not a lock that failed to answer. MEASURED:
# `composer install` with no composer.lock resolves and writes one.
rm -f "$work/proj/ppkg.lock"
out=$( cd "$work/proj" && "$ppkg" zig install 2>&1 ); status=$?
if [ "$status" != 0 ]; then
    mark "no lock at all is NOT a refusal"     "DIFFERS: exit $status"; fails=$((fails+1))
elif printf '%s' "$out" | grep -q 'not present in ppkg.lock'; then
    mark "no lock at all is NOT a refusal"     "DIFFERS: it refused a project that has no lock"; fails=$((fails+1))
else
    mark "no lock at all is NOT a refusal"     "ok"
fi
holds "and it wrote the lock it was missing" "test -f ppkg.lock"

# A content hash that moved while every pin still answers. Composer warns and
# installs; this rewrites the hash, which is the same decision one step
# further on. `--frozen-lockfile` is the flag that refuses it, and this is the
# row that keeps it strictly stronger than a plain install.
python3 - "$work/proj/ppkg.json" "$pkg" <<'MODULES'
import json, sys
p = sys.argv[1]
m = json.load(open(p))
m["modules"] = {sys.argv[2]: "renamed_by_hand"}
json.dump(m, open(p, "w"), indent=4)
MODULES
refuses "--frozen-lockfile still refuses a moved hash" 1 zig install --frozen-lockfile
out=$( cd "$work/proj" && "$ppkg" zig install 2>&1 ); status=$?
if [ "$status" = 0 ]; then
    mark "a moved hash alone is NOT a refusal"  "ok"
else
    mark "a moved hash alone is NOT a refusal"  "DIFFERS: exit $status"; fails=$((fails+1))
fi
holds "and the rename reached the hook"    "grep -q 'renamed_by_hand' ppkg_deps.zig"
cp "$work/json.before-strict" "$work/proj/ppkg.json"
( cd "$work/proj" && "$ppkg" zig install ) >/dev/null 2>&1

echo
echo "== a name given twice is one requirement, not two"
# Two requirements under one name become two `.dependencies` entries under ONE
# key, and that is a build.zig.zon the toolchain refuses to parse — so this is
# a row about the generated file staying valid, not about tidiness.
out=$( cd "$work/proj" && "$ppkg" zig require "$pkg" "$pkg" 2>&1 ); status=$?
if [ "$status" != 0 ]; then
    mark "require <name> <name>, exit 0"       "DIFFERS: exit $status"; fails=$((fails+1))
else
    mark "require <name> <name>, exit 0"       "ok"
fi
n_json=$( grep -c "$pkg" "$work/proj/ppkg.json" )
n_lock=$( grep -c "\"name\": \"$pkg\"" "$work/proj/ppkg.lock" )
n_zon=$( grep -c "\.$key = \.{" "$work/proj/build.zig.zon" )
if [ "$n_json" = 1 ] && [ "$n_lock" = 1 ] && [ "$n_zon" = 1 ]; then
    mark "one entry in each of the three files"  "ok"
else
    mark "one entry in each of the three files" \
        "DIFFERS: json=$n_json lock=$n_lock zon=$n_zon"; fails=$((fails+1))
fi
holds "and the toolchain still parses the zon" "zig build --help"

echo
echo "== an option an action cannot honour is refused, not ignored"
# A `--frozen-lockfile` quietly dropped by `remove` is a promise somebody made
# to CI that nothing kept.
refuses "--frozen-lockfile on remove"        2 zig remove "$pkg" --frozen-lockfile
refuses "--frozen-lockfile on update"        2 zig update --frozen-lockfile
refuses "--prune on init"                    2 zig init --prune
refuses "--dry-run on list"                  2 zig list --dry-run
refuses "remove with no package"             2 zig remove
refuses "list with a package"                2 zig list "$pkg"

echo
echo "== every refusal is a sentence"
refuses "no action named"                   2 zig
refuses "an action that does not exist"      2 zig frobnicate
refuses "require with no package"            2 zig require
refuses "install with a package"             2 zig install "$pkg"
refuses "an option that does not exist"      2 zig install --no-such-flag
refuses "a package that is not owner/repo"   1 zig require not-a-repo
refuses "a constraint nothing satisfies"     1 zig require "$pkg:^99.0"
refuses "a repository that does not exist"   1 zig require nobody/definitely-not-a-real-repo-xyz

rm -rf "$work/bare" && mkdir -p "$work/bare"
out=$( cd "$work/bare" && "$ppkg" zig install 2>&1 ); status=$?
if [ "$status" != 1 ] || ! printf '%s' "$out" | grep -q 'ppkg.json'; then
    mark "install with no ppkg.json names it" "DIFFERS: exit $status"; fails=$((fails+1))
else
    mark "install with no ppkg.json names it" "ok"
fi
out=$( cd "$work/bare" && "$ppkg" zig require "$pkg" 2>&1 ); status=$?
if [ "$status" != 1 ] || ! printf '%s' "$out" | grep -q 'build.zig.zon'; then
    mark "require outside a zig project names it" "DIFFERS: exit $status"; fails=$((fails+1))
else
    mark "require outside a zig project names it" "ok"
fi

printf '\n'
if [ "$record" = 1 ]; then
    printf '%s\n' "${rows[@]}" > "$here/RECORDED.txt"
    echo "recorded $(printf '%s\n' "${rows[@]}" | wc -l | tr -d ' ') rows to RECORDED.txt"
    exit 0
fi

if [ ! -f "$here/RECORDED.txt" ]; then
    echo "no RECORDED.txt — run with --record once, and read what it recorded" >&2
    exit 2
fi
if ! diff -u "$here/RECORDED.txt" <(printf '%s\n' "${rows[@]}"); then
    echo "DIFFERS FROM RECORDED.txt" >&2
    exit 1
fi
echo "rows=${#rows[@]} unrecorded-differences=$fails"
[ "$fails" = 0 ] || exit 1
echo "OK: one name in, a project that builds out."
