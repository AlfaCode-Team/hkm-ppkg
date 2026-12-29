#!/usr/bin/env bash
#
# R1 side-by-side for the read-only surface (docs/COMPOSER-PARITY.md, P6):
# `exec`, `validate`, and `--locked` on show / licenses / depends / prohibits,
# plus `--no-dev` on show and licenses.
#
# One fixture tree is built by REAL Composer (path repositories, so no network),
# and then both tools read that same tree. A difference is therefore a reader's
# difference, never a resolver's. Scenarios that change a file (a stale lock, a
# missing description, no lock) do so in their own copy.
#
#   ./run.sh              compare, print a table, exit non-zero on an unrecorded difference
#   ./run.sh --record     the same, and rewrite RECORDED.txt
#
# A recorded divergence is a row carrying BOTH answers. It passes while both
# tools still give exactly those answers, so it cannot quietly become another
# divergence.
#
# Needs `composer`, `php`, and a ppkg binary: $PPKG, else ../../../zig-out/bin/ppkg.
# Composer runs with COMPOSER_HOME and COMPOSER_CACHE_DIR pointed into the
# scratch directory, so nothing here touches the user's cache.
set -o pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ppkg=${PPKG:-$here/../../../zig-out/bin/ppkg}
record=0
[ "${1:-}" = "--record" ] && record=1

for tool in composer php; do
    command -v "$tool" >/dev/null || { echo "need $tool on PATH" >&2; exit 2; }
done
[ -x "$ppkg" ] || { echo "no ppkg binary at $ppkg — run 'zig build' first, or set \$PPKG" >&2; exit 2; }

work=$(mktemp -d) || exit 2
trap 'rm -rf "$work"' EXIT
export COMPOSER_HOME="$work/home" COMPOSER_CACHE_DIR="$work/home/cache"
mkdir -p "$COMPOSER_HOME"

fails=0
rows=()
# A row whose two answers must both still hold. $1 label, $2 composer's
# recorded answer, $3 ppkg's recorded answer, $4 composer's got, $5 ppkg's got.
row() {
    local mark='ok'
    if [ "$2" != "$4" ] || [ "$3" != "$5" ]; then
        mark="CHANGED: composer=$4 ppkg=$5 (recorded composer=$2 ppkg=$3)"
        fails=$((fails + 1))
    else
        mark="diverges as recorded: composer=$2 ppkg=$3"
    fi
    printf '%-46s %s\n' "$1" "$mark"
    rows+=("$(printf '%-46s %s' "$1" "$mark")")
}
# A row where the two tools must agree. $1 label, $2 composer, $3 ppkg.
check() {
    local mark='ok'
    if [ -z "$2$3" ]; then
        # Two empty answers agree trivially. That is nothing compared, not a pass.
        mark="EMPTY on both sides: nothing was compared"; fails=$((fails + 1))
    elif [ "$2" != "$3" ]; then
        mark="DIFFERS: composer=$2 ppkg=$3"; fails=$((fails + 1))
    fi
    printf '%-46s %s\n' "$1" "$mark"
    rows+=("$(printf '%-46s %s' "$1" "$mark")")
}

# The fixture, built once by Composer. Path repositories: no network.
base="$work/base"
cp -R "$here/fixture" "$base"
( cd "$base" && composer update --no-progress -q ) >/dev/null 2>&1 || { echo "composer update failed on the fixture" >&2; exit 2; }
( cd "$base" && composer install -q ) >/dev/null 2>&1 || { echo "composer install failed on the fixture" >&2; exit 2; }

# A fresh copy of the built tree, so a scenario cannot leak into the next.
scenario() {                 # $1 = name; prints the copy's path
    local dir="$work/s-$1"
    rm -rf "$dir"
    cp -R "$base" "$dir"
    printf '%s' "$dir"
}
# The package names a report mentions, one per line, sorted. Both tools print
# names as `vendor/package`, so the names are what is compared.
names() { grep -oE '[a-z0-9][a-z0-9._-]*/[a-z0-9][a-z0-9._-]*' | sort -u; }

# ── exec ──────────────────────────────────────────────────────────────────────
d=$(scenario exec)
c=$( cd "$d" && composer exec --list 2>/dev/null | sed -n 's/^- //p' | sort )
p=$( cd "$d" && "$ppkg" exec --list 2>/dev/null | sed -n 's/^│  //p' | grep -v 'Available binaries' | sed 's/[[:space:]]*$//' | sort )
check "exec --list: the binaries" "$c" "$p"

( cd "$d" && composer exec hello a b >"$work/c.out" 2>/dev/null ); c_rc=$?
( cd "$d" && "$ppkg" exec hello a b >"$work/p.out" 2>/dev/null ); p_rc=$?
check "exec hello a b: stdout" "$(cat "$work/c.out")" "$(cat "$work/p.out")"
check "exec hello a b: exit status" "$c_rc" "$p_rc"

( cd "$d" && composer exec -- hello x >"$work/c.out" 2>/dev/null ); c_rc=$?
( cd "$d" && "$ppkg" exec -- hello x >"$work/p.out" 2>/dev/null ); p_rc=$?
check "exec -- hello x: exit status" "$c_rc" "$p_rc"

# Composer's own `-v` is consumed by Composer after the binary name; ppkg
# forwards it to the program. Both behaviours are deliberate in their tool.
( cd "$d" && composer exec hello -v >"$work/c.out" 2>/dev/null ); c_out=$(cat "$work/c.out")
( cd "$d" && "$ppkg" exec hello -v >"$work/p.out" 2>/dev/null ); p_out=$(cat "$work/p.out")
row "exec hello -v: stdout" "hello " "hello -v" "$c_out" "$p_out"

# Composer runs a binary that is not in bin-dir from PATH; ppkg refuses it.
( cd "$d" && composer exec -- sh -c 'exit 7' >/dev/null 2>&1 ); c_rc=$?
( cd "$d" && "$ppkg" exec sh -c 'exit 7' >/dev/null 2>&1 ); p_rc=$?
row "exec sh (not in bin-dir): exit status" 7 1 "$c_rc" "$p_rc"

empty="$work/empty"
mkdir -p "$empty/vendor/bin"
printf '{"name":"acme/empty","require":{}}\n' > "$empty/composer.json"
( cd "$empty" && composer exec >/dev/null 2>&1 ); c_rc=$?
( cd "$empty" && "$ppkg" exec >/dev/null 2>&1 ); p_rc=$?
check "exec with no binaries: exit status" "$c_rc" "$p_rc"

# ── validate ──────────────────────────────────────────────────────────────────
validate_matrix() {          # $1 = label, $2 = directory
    local label=$1 dir=$2 flags c_rc p_rc
    for flags in "" "--strict" "--check-lock" "--no-check-lock" "--check-lock --strict" "--no-check-lock --strict" "--no-check-publish"; do
        read -r -a arr <<< "$flags"
        ( cd "$dir" && composer validate "${arr[@]}" >/dev/null 2>&1 ); c_rc=$?
        ( cd "$dir" && "$ppkg" validate "${arr[@]}" >/dev/null 2>&1 ); p_rc=$?
        check "validate $label [${flags:-no flags}]" "$c_rc" "$p_rc"
    done
}

validate_matrix "clean fixture" "$(scenario valid)"

d=$(scenario stale)
printf '{"name":"acme/app","description":"Read-only parity fixture","license":"MIT","type":"project","minimum-stability":"dev","prefer-stable":true,"repositories":[{"type":"path","url":"./libs/*"}],"require":{"acme/a":"^1.0","acme/b":"^2.0","php":">=8.1"},"require-dev":{"acme/dev":"^1.0"}}\n' > "$d/composer.json"
validate_matrix "stale lock" "$d"

d=$(scenario unlisted)
( cd "$d" && composer update --lock -q ) >/dev/null 2>&1
printf '{"name":"acme/app","description":"Read-only parity fixture","license":"MIT","type":"project","minimum-stability":"dev","prefer-stable":true,"repositories":[{"type":"path","url":"./libs/*"}],"require":{"acme/a":"^1.0","acme/zzz":"^1.0"},"require-dev":{"acme/dev":"^1.0"}}\n' > "$d/composer.json"
( cd "$d" && composer update --lock -q ) >/dev/null 2>&1
( cd "$d" && composer validate --no-check-lock >/dev/null 2>&1 ); c_rc=$?
( cd "$d" && "$ppkg" validate --no-check-lock >/dev/null 2>&1 ); p_rc=$?
check "validate: lock names a package it lacks" "$c_rc" "$p_rc"

d=$(scenario nodevkey)
python3 - "$d/composer.lock" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1]))
d.pop('packages-dev', None)
json.dump(d, open(sys.argv[1], 'w'), indent=4)
PY2
( cd "$d" && composer validate >/dev/null 2>&1 ); c_rc=$?
( cd "$d" && "$ppkg" validate >/dev/null 2>&1 ); p_rc=$?
check "validate: lock without packages-dev" "$c_rc" "$p_rc"

d=$(scenario nodesc)
printf '{"name":"acme/app","license":"MIT","type":"project","require":{}}\n' > "$d/composer.json"
rm -f "$d/composer.lock"
validate_matrix "no description" "$d"

# A project with no lock at all. ppkg says so, but as a NOTE rather than a
# warning: Composer says nothing here, and counting it would fail `--strict` on
# a project Composer passes. This row was a declared divergence until
# 2026-12-28.
d=$(scenario nolock)
rm -f "$d/composer.lock"
( cd "$d" && composer validate --strict >/dev/null 2>&1 ); c_rc=$?
( cd "$d" && "$ppkg" validate --strict >/dev/null 2>&1 ); p_rc=$?
check "validate --strict with no lock" "$c_rc" "$p_rc"

d=$(scenario missing)
rm -f "$d/composer.json"
( cd "$d" && composer validate >/dev/null 2>&1 ); c_rc=$?
( cd "$d" && "$ppkg" validate >/dev/null 2>&1 ); p_rc=$?
check "validate: no manifest" "$c_rc" "$p_rc"

# Composer's `[<file>]` argument. ppkg takes it too, and also takes a
# DIRECTORY there, which Composer does not. A declared divergence until
# 2026-12-28, when it was a refusal.
d=$(scenario fileargs)
( cd "$d" && composer validate composer.json >/dev/null 2>&1 ); c_rc=$?
( cd "$d" && "$ppkg" validate composer.json >/dev/null 2>&1 ); p_rc=$?
check "validate composer.json (a file argument)" "$c_rc" "$p_rc"

# The same manifest named through a path, so that the project root is taken
# from the file's directory and not from the working directory.
( cd "$d/.." && composer validate "$(basename "$d")/composer.json" >/dev/null 2>&1 ); c_rc=$?
( cd "$d/.." && "$ppkg" validate "$(basename "$d")/composer.json" >/dev/null 2>&1 ); p_rc=$?
check "validate <dir>/composer.json (a path argument)" "$c_rc" "$p_rc"

# ── --locked and --no-dev ─────────────────────────────────────────────────────
d=$(scenario locked)
for args in "show --locked" "show --locked --no-dev"; do
    c=$( cd "$d" && composer $args 2>/dev/null | awk '{print $1}' | names )
    p=$( cd "$d" && "$ppkg" $args 2>/dev/null | sed -n 's/^│  //p' | grep -E '^[a-z0-9]' | awk '{print $1}' | names )
    check "$args: package names" "$c" "$p"
done

c=$( cd "$d" && composer show --no-dev 2>/dev/null | awk '{print $1}' | names )
p=$( cd "$d" && "$ppkg" show --no-dev 2>/dev/null | sed -n 's/^│  //p' | grep -E '^[a-z0-9]' | awk '{print $1}' | names )
check "show --no-dev (installed): package names" "$c" "$p"

c=$( cd "$d" && composer licenses --locked 2>/dev/null | grep -c '^acme/' )
p=$( cd "$d" && "$ppkg" licenses --locked 2>/dev/null | grep -oE '[0-9]+ package\(s\)' | tail -1 | grep -oE '^[0-9]+' )
check "licenses --locked: package count" "$c" "$p"

c=$( cd "$d" && composer licenses --locked --no-dev 2>/dev/null | grep -c '^acme/' )
p=$( cd "$d" && "$ppkg" licenses --locked --no-dev 2>/dev/null | grep -oE '[0-9]+ package\(s\)' | tail -1 | grep -oE '^[0-9]+' )
check "licenses --locked --no-dev: count" "$c" "$p"

c=$( cd "$d" && composer depends acme/b --locked 2>/dev/null | grep 'requires' | awk '{print $1}' | names )
p=$( cd "$d" && "$ppkg" why acme/b --locked 2>/dev/null | grep 'requires' | sed 's/^│ *//' | awk '{print $1}' | names )
check "depends acme/b --locked: dependents" "$c" "$p"

c=$( cd "$d" && composer prohibits acme/b 3.0 --locked 2>/dev/null | grep 'requires' | awk '{print $1}' | names )
p=$( cd "$d" && "$ppkg" prohibits acme/b 3.0 --locked 2>/dev/null | grep 'requires' | sed 's/^│ *//' | awk '{print $1}' | names )
check "prohibits acme/b 3.0 --locked: blockers" "$c" "$p"

( cd "$d" && composer prohibits acme/b 3.0 --locked >/dev/null 2>&1 ); c_rc=$?
( cd "$d" && "$ppkg" prohibits acme/b 3.0 --locked >/dev/null 2>&1 ); p_rc=$?
check "prohibits acme/b 3.0 --locked: exit status" "$c_rc" "$p_rc"

nolock="$work/nolock"
mkdir -p "$nolock"
printf '{"name":"acme/nolock","require":{}}\n' > "$nolock/composer.json"
( cd "$nolock" && composer show --locked >/dev/null 2>&1 ); c_rc=$?
( cd "$nolock" && "$ppkg" show --locked >/dev/null 2>&1 ); p_rc=$?
check "show --locked with no lock: exit status" "$c_rc" "$p_rc"

# ── show: the list flags (P6) ─────────────────────────────────────────────────
# Composer's JSON and ppkg's are compared after `jq -S`, so key order is not
# what is being asserted; the key SET, the nesting and every value are.
d=$(scenario showflags)
jsn() { jq -S -c . 2>/dev/null; }

c=$( cd "$d" && composer show --name-only 2>/dev/null )
p=$( cd "$d" && "$ppkg" show --name-only 2>/dev/null )
check "show -N: names" "$c" "$p"

c=$( cd "$d" && composer show -D -N 2>/dev/null )
p=$( cd "$d" && "$ppkg" show -D -N 2>/dev/null )
check "show -D -N: direct names" "$c" "$p"

c=$( cd "$d" && composer show -N --no-dev 2>/dev/null )
p=$( cd "$d" && "$ppkg" show -N --no-dev 2>/dev/null )
check "show -N --no-dev: names" "$c" "$p"

c=$( cd "$d" && composer show -N --locked 2>/dev/null )
p=$( cd "$d" && "$ppkg" show -N --locked 2>/dev/null )
check "show -N --locked: names" "$c" "$p"

c=$( cd "$d" && composer show -N 'acme/*' 2>/dev/null )
p=$( cd "$d" && "$ppkg" show -N 'acme/*' 2>/dev/null )
check "show -N 'acme/*': glob" "$c" "$p"

c=$( cd "$d" && composer show -N 'ACME/*' 2>/dev/null )
p=$( cd "$d" && "$ppkg" show -N 'ACME/*' 2>/dev/null )
check "show -N 'ACME/*': glob, case-folded" "$c" "$p"

c=$( cd "$d" && composer show -N '*/b' 2>/dev/null )
p=$( cd "$d" && "$ppkg" show -N '*/b' 2>/dev/null )
check "show -N '*/b': glob across the slash" "$c" "$p"

( cd "$d" && composer show 'zzz*' >/dev/null 2>&1 ); c_rc=$?
( cd "$d" && "$ppkg" show 'zzz*' >/dev/null 2>&1 ); p_rc=$?
check "show 'zzz*': no match, exit status" "$c_rc" "$p_rc"

( cd "$d" && composer show nosuch/pkg >/dev/null 2>&1 ); c_rc=$?
( cd "$d" && "$ppkg" show nosuch/pkg >/dev/null 2>&1 ); p_rc=$?
check "show nosuch/pkg: exit status" "$c_rc" "$p_rc"

c=$( cd "$d" && composer show -f json 2>/dev/null | jsn )
p=$( cd "$d" && "$ppkg" show -f json 2>/dev/null | jsn )
check "show -f json: keys, nesting, values" "$c" "$p"

c=$( cd "$d" && composer show -f json -N 2>/dev/null | jsn )
p=$( cd "$d" && "$ppkg" show -f json -N 2>/dev/null | jsn )
check "show -f json -N: keys, nesting, values" "$c" "$p"

c=$( cd "$d" && composer show -f json -D 2>/dev/null | jsn )
p=$( cd "$d" && "$ppkg" show -f json -D 2>/dev/null | jsn )
check "show -f json -D: keys, nesting, values" "$c" "$p"

c=$( cd "$d" && composer show -f json -P 2>/dev/null | jsn )
p=$( cd "$d" && "$ppkg" show -f json -P 2>/dev/null | jsn )
check "show -f json -P: keys, nesting, values" "$c" "$p"

c=$( cd "$d" && composer show -f json --locked 2>/dev/null | jsn )
p=$( cd "$d" && "$ppkg" show -f json --locked 2>/dev/null | jsn )
check "show -f json --locked: the 'locked' key" "$c" "$p"

c=$( cd "$d" && composer show -f json 'zzz*' 2>/dev/null | jsn )
p=$( cd "$d" && "$ppkg" show -f json 'zzz*' 2>/dev/null | jsn )
check "show -f json 'zzz*': no list is []" "$c" "$p"

( cd "$d" && composer show -f xml >/dev/null 2>&1 ); c_rc=$?
( cd "$d" && "$ppkg" show -f xml >/dev/null 2>&1 ); p_rc=$?
check "show -f xml: refused, exit status" "$c_rc" "$p_rc"

( cd "$d" && composer show -D --all >/dev/null 2>&1 ); c_rc=$?
( cd "$d" && "$ppkg" show -D --all >/dev/null 2>&1 ); p_rc=$?
check "show -D --all: refused, exit status" "$c_rc" "$p_rc"

c=$( cd "$d" && composer show -s -N 2>/dev/null )
p=$( cd "$d" && "$ppkg" show -s -N 2>/dev/null )
check "show -s -N: the root name" "$c" "$p"

c=$( cd "$d" && composer show acme/a -P 2>/dev/null | awk '{print $1}' )
p=$( cd "$d" && "$ppkg" show acme/a -P 2>/dev/null | awk '{print $1}' )
check "show acme/a -P: name" "$c" "$p"

c=$( cd "$d" && composer show acme/a -P 2>/dev/null | awk '{print $2}' )
p=$( cd "$d" && "$ppkg" show acme/a -P 2>/dev/null | awk '{print $2}' )
check "show acme/a -P: install path" "$c" "$p"

( cd "$d" && composer show acme/b -D >/dev/null 2>&1 ); c_rc=$?
( cd "$d" && "$ppkg" show acme/b -D >/dev/null 2>&1 ); p_rc=$?
check "show acme/b -D: not a direct dependency, exit status" "$c_rc" "$p_rc"

# Both tools print the detail view. Until 2026-12-24 this was a recorded
# divergence — ppkg printed a one-line row and a warning, so it had no
# `versions` line at all. The whole view is compared row by row in
# test/parity/show-detail; what this asserts is that the reader `readonly`
# exercises, over a tree REAL Composer built, reaches the same answer.
c=$( cd "$d" && composer show acme/a 2>/dev/null | sed -n 's/^versions : //p' )
p=$( cd "$d" && "$ppkg" show acme/a 2>/dev/null | sed -n 's/^versions : //p' )
check "show acme/a: the versions line" "$c" "$p"

# ── install: a refused run exits non-zero (P6 item 3) ─────────────────────────
# A refusal or a failing pre-install hook installs nothing, so it must not exit
# 0 and print "vendor/ is up to date". Both answers are compared against
# Composer's exit status, never against zero.
d=$(scenario hookfail)
python3 - "$d/composer.json" <<'PY3'
import json, sys
d = json.load(open(sys.argv[1]))
d['scripts'] = {'pre-install-cmd': 'exit 3'}
json.dump(d, open(sys.argv[1], 'w'), indent=4)
PY3
( cd "$d" && composer install -q >/dev/null 2>&1 ); c_rc=$?
( cd "$d" && "$ppkg" install >/dev/null 2>&1 ); p_rc=$?
check "install: failing pre-install-cmd, exit status" "$c_rc" "$p_rc"
p_up=$( cd "$d" && "$ppkg" install 2>&1 | grep -c 'is up to date' )
check "install: failing pre-install-cmd does not claim up to date" "0" "$p_up"

d=$(scenario compatblock)
python3 - "$d/composer.json" <<'PY3'
import json, sys
d = json.load(open(sys.argv[1]))
d['repositories'][0]['only'] = ['acme/*']
d['repositories'][0]['exclude'] = ['acme/b']
json.dump(d, open(sys.argv[1], 'w'), indent=4)
PY3
( cd "$d" && composer install -q >/dev/null 2>&1 ); c_rc=$?
( cd "$d" && "$ppkg" install >/dev/null 2>&1 ); p_rc=$?
check "install: compat refusal (only + exclude), exit status" "$c_rc" "$p_rc"
p_up=$( cd "$d" && "$ppkg" install 2>&1 | grep -c 'is up to date' )
check "install: compat refusal does not claim up to date" "0" "$p_up"

# `install --no-cooldown` is not an install switch in Composer 2.11.2 (only
# --no-blocking and --no-security-blocking are). Composer's unknown-option exit
# is 1; ppkg's is 2 across every command. Pinned, so either change is noticed.
( cd "$d" && composer install --no-cooldown >/dev/null 2>&1 ); c_rc=$?
( cd "$d" && "$ppkg" install --no-cooldown >/dev/null 2>&1 ); p_rc=$?
row "install --no-cooldown: unknown option, exit status" 1 2 "$c_rc" "$p_rc"

# ── clear-cache --gc ──────────────────────────────────────────────────────────
# Run against the scratch COMPOSER_CACHE_DIR, which is empty. Composer exits 0.
( cd "$d" && composer clear-cache --gc >/dev/null 2>&1 ); c_rc=$?
( cd "$d" && "$ppkg" clear-cache --gc >/dev/null 2>&1 ); p_rc=$?
row "clear-cache --gc" 0 2 "$c_rc" "$p_rc"

if [ "$record" = 1 ]; then
    {
        echo "Recorded side-by-side: composer $(composer --version 2>/dev/null | awk '{print $3}') vs ppkg, $(date +%F)."
        echo "Regenerate with ./run.sh --record."
        echo
        echo "The fixture is built by Composer (path repositories), and both tools read that tree."
        echo
        for r in "${rows[@]}"; do echo "$r"; done
    } > "$here/RECORDED.txt"
    echo "RECORDED.txt rewritten."
fi

if [ "$fails" -gt 0 ]; then
    echo "FAIL: $fails difference(s) not recorded." >&2
    exit 1
fi
echo "OK: every difference is recorded, and every agreement holds."
