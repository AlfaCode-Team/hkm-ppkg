#!/usr/bin/env bash
#
# R1 side-by-side: does `install` still install a lock that no longer answers
# the manifest? (docs/COMPOSER-PARITY.md, P6)
#
# `ppkg install` read the lock and nothing else. It never opened composer.json,
# so a requirement added by hand, or a constraint widened after a merge, was
# installed around rather than reported — the lock's packages went in, the
# missing one did not, and the exit status said everything was fine. Composer
# refuses that tree and exits 4. `ppkg validate` already had the two sentences
# for it; `install`, the command CI runs, did not ask.
#
# Both halves of Composer's check are measured here, and they are INDEPENDENT:
#
#   * the `content-hash` no longer describing the manifest is a WARNING, on
#     both sides, and on its own never a refusal;
#   * a requirement the lock cannot answer is a REFUSAL, and stays one when the
#     hash has been hand-corrected so no warning is printed at all.
#
# The fixture is two PATH repositories, so every row runs with no network and a
# difference is a reader's difference rather than a resolver's. Each row gives
# the two tools their OWN copy of the same baseline tree, so neither sees what
# the other did.
#
# What is compared: the exit status, and the `- Required …` sentences byte for
# byte after the gutter is stripped.
#
# What is NOT compared, and why: the stale-lock warning's TEXT, because ppkg
# names its own command in it (`ppkg update`, not `composer update`), as it does
# in every message it adapts; its PRESENCE is compared, which is the part that
# is a behaviour. And the surrounding report layout, which is ppkg's own.
#
#   ./run.sh              compare, print a table, exit non-zero on an unrecorded difference
#   ./run.sh --record     the same, and rewrite RECORDED.txt
#
# Needs `composer`, `php`, `python3`, and a ppkg binary: $PPKG, else
# ../../../zig-out/bin/ppkg.
set -o pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ppkg=${PPKG:-$here/../../../zig-out/bin/ppkg}
record=0
[ "${1:-}" = "--record" ] && record=1

for tool in composer php python3; do
    command -v "$tool" >/dev/null || { echo "need $tool on PATH" >&2; exit 2; }
done
[ -x "$ppkg" ] || { echo "no ppkg binary at $ppkg — run 'zig build' first, or set \$PPKG" >&2; exit 2; }

work=$(mktemp -d) || exit 2
if [ -n "${IL_KEEP:-}" ]; then
    trap 'echo "kept: $work" >&2' EXIT
else
    trap 'rm -rf "$work"' EXIT
fi
export COMPOSER_HOME="$work/home" COMPOSER_CACHE_DIR="$work/home/cache"
export NO_COLOR=1 COLUMNS=1000
mkdir -p "$COMPOSER_HOME"

fails=0
rows=()
# A row where the two tools must agree. $1 label, $2 composer, $3 ppkg.
check() {
    local mark='ok'
    if [ -z "$2$3" ]; then
        # Two empty answers agree trivially. That is nothing compared, not a pass.
        mark="EMPTY on both sides: nothing was compared"; fails=$((fails + 1))
    elif [ "$2" != "$3" ]; then
        mark="DIFFERS: composer=[$2] ppkg=[$3]"; fails=$((fails + 1))
    fi
    printf '%-54s %s\n' "$1" "$mark"
    rows+=("$(printf '%-54s %s' "$1" "$mark")")
}

# The baseline: a tree REAL composer resolved and locked, with no network.
base="$work/base"
cp -R "$here/fixture" "$base"
( cd "$base" && composer install --no-interaction -q ) >"$work/base.log" 2>&1 \
    || { echo "composer install failed on the fixture; see $work/base.log" >&2; cat "$work/base.log" >&2; exit 2; }

# One copy per tool, every time, so a refusal row cannot pass because the other
# tool had already written vendor/.
stage() {
    rm -rf "$work/cc" "$work/cp"
    cp -R "$base" "$work/cc"
    cp -R "$base" "$work/cp"
}

# The same edit to composer.json in both trees. $1 is python over `m`.
both_json() {
    local d
    for d in "$work/cc" "$work/cp"; do
        python3 - "$d/composer.json" "$1" <<'PY'
import json, sys
p, code = sys.argv[1], sys.argv[2]
m = json.load(open(p))
exec(code)
json.dump(m, open(p, "w"), indent=4)
PY
    done
}

# The sentences, from `- Required` to the end of the line, with ppkg's gutter
# dropped by -o. Sorted, because the ORDER of two missing requirements is not
# something this suite claims.
sentences() {
    local got
    got=$(grep -oE '\- Required .*' "$1" | sort | tr '\n' '|')
    printf '%s' "${got:-none}"
}
warned() { grep -qE 'lock file is not up to date' "$1" && printf 'warned' || printf 'silent'; }

# Run the same argv against both trees and compare what matters.
run_pair() {
    local label="$1"; shift
    local ce pe
    ce=$( cd "$work/cc" && composer install --no-interaction "$@" >"$work/cc.out" 2>&1; echo $? )
    pe=$( cd "$work/cp" && "$ppkg" install "$@" >"$work/cp.out" 2>&1; echo $? )
    check "$label: exit" "$ce" "$pe"
    check "$label: the sentences" "$(sentences "$work/cc.out")" "$(sentences "$work/cp.out")"
}

echo "== the lock answers the manifest"
stage
run_pair "a lock that answers"
check "and neither warned about a stale lock" "$(warned "$work/cc.out")" "$(warned "$work/cp.out")"

echo
echo "== a requirement the lock has never heard of"
stage
both_json 'm["require"]["probe/two"] = "^1.0"'
run_pair "require gained a package by hand"
check "both warn that the lock is behind" "$(warned "$work/cc.out")" "$(warned "$work/cp.out")"
# The refusal must come before anything is written. Composer refuses the tree
# whole; so must this, or a half-installed vendor/ ships.
check "neither installed the missing package" \
    "$( [ -e "$work/cc/vendor/probe/two" ] && echo installed || echo absent )" \
    "$( [ -e "$work/cp/vendor/probe/two" ] && echo installed || echo absent )"

echo
echo "== a pin the constraint no longer admits"
stage
both_json 'm["require"]["probe/one"] = "^3.0"'
run_pair "a constraint widened past the pin"

echo
echo "== the hash hand-corrected, the requirement still missing"
# `composer update --lock` rewrites the hash and NOTHING else — measured, it
# leaves a requirement the lock does not hold exactly where it was. So this is
# the row that proves the two checks are independent: no warning, still a
# refusal.
stage
both_json 'm["require"]["probe/two"] = "^1.0"'
for d in "$work/cc" "$work/cp"; do ( cd "$d" && composer update --lock --no-interaction -q ) >/dev/null 2>&1; done
run_pair "hash refreshed, package still absent"
check "and neither says the lock is stale" "$(warned "$work/cc.out")" "$(warned "$work/cp.out")"

echo
echo "== require-dev, which --no-dev does not ask about"
stage
both_json 'm["require-dev"] = {"probe/two": "^1.0"}'
run_pair "--no-dev over a dev requirement" --no-dev
stage
both_json 'm["require-dev"] = {"probe/two": "^1.0"}'
run_pair "the same tree with the dev set"

echo
echo "== a lock with no dev section at all"
# A DIFFERENT fault from a missing requirement, and the obvious reading of it is
# wrong: every `require-dev` entry looks absent, so reporting them one by one
# names the packages and misses the fault. MEASURED 2026-12-27, Composer exits
# 1 here and not 4 — `Locker::getLockedRepository(true)` throws rather than
# returning a list — and the first cut of this check in ppkg exited 4 naming the
# package, which is this row's whole reason for existing.
stage
both_json 'm["require-dev"] = {"probe/two": "^1.0"}'
for d in "$work/cc" "$work/cp"; do
    python3 - "$d/composer.lock" <<'PY'
import json, sys
p = sys.argv[1]
l = json.load(open(p))
del l["packages-dev"]
json.dump(l, open(p, "w"), indent=4)
PY
done
run_pair "a lock with its dev section deleted"
# Both must blame the SECTION, not a package. Composer's sentence and ppkg's
# differ in the command words they name, so what is compared is which fault each
# one reports.
blames() {
    if grep -qE 'does not contain require-dev information' "$1"; then printf 'the missing dev section'
    elif grep -qE '\- Required' "$1"; then printf 'a named package'
    else printf 'nothing'; fi
}
check "and both blame the section, not a package" "$(blames "$work/cc.out")" "$(blames "$work/cp.out")"
# `--no-dev` is NOT an escape from it, though the message advises exactly that:
# measured, Composer does the install work and throws afterwards, from the same
# line. And the manifest does not come into it — a lock in that shape is refused
# with no `require-dev` in composer.json at all. Both rows, because together
# they are what says this is a fact about the LOCK and not about the dev set.
nodev_lock() {
    local d
    for d in "$work/cc" "$work/cp"; do
        python3 - "$d/composer.lock" <<'PY'
import json, sys
p = sys.argv[1]
l = json.load(open(p))
del l["packages-dev"]
json.dump(l, open(p, "w"), indent=4)
PY
    done
}
stage
both_json 'm["require-dev"] = {"probe/two": "^1.0"}'
nodev_lock
run_pair "the same lock under --no-dev" --no-dev
stage
nodev_lock
# The baseline tree already HAS a vendor/, so the row below would compare two
# directories neither tool wrote. Taken away first, or it proves nothing.
rm -rf "$work/cc/vendor" "$work/cp/vendor"
run_pair "and with no require-dev in the manifest"
# On a fresh tree Composer installs nothing at all before it throws, so neither
# may leave a half-built vendor/ behind.
check "neither left a vendor/ behind" \
    "$( [ -e "$work/cc/vendor/autoload.php" ] && echo built || echo none )" \
    "$( [ -e "$work/cp/vendor/autoload.php" ] && echo built || echo none )"

echo
echo "== a content-hash that moved on its own"
stage
both_json 'm["minimum-stability"] = "dev"'
run_pair "a manifest edit that moves no requirement"
check "both warn, and both install anyway" "$(warned "$work/cc.out")" "$(warned "$work/cp.out")"

echo
echo "== --dry-run is not an exemption"
stage
both_json 'm["require"]["probe/two"] = "^1.0"'
run_pair "--dry-run over a lock that cannot answer" --dry-run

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
echo "OK: install installs a lock that answers, and refuses one that does not."
