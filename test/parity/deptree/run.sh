#!/usr/bin/env bash
#
# R1 side-by-side for the dependency walk: `why` / `depends`, `prohibits` /
# `why-not`, and `show --tree` (docs/COMPOSER-PARITY.md, P6).
#
# Composer answers `why` and `prohibits` from ONE result — `BaseDependencyCommand`
# sets `$recursive = $renderTree || $input->getOption('recursive')`, so the tree
# and the recursive table are two renderings of the same edge set. `show --tree`
# is the other direction: down a package's requires from each root requirement.
# Both walkers live in src/deptree.zig, and this is what holds them to Composer.
#
# The rows that earn their place, each a defect this caught:
#
#   * a `replace` is walked THREE times. `getDependents` merges replaces into
#     the require-shaped loop (`$links += $package->getReplaces()`) after the
#     replace block has already appended the target to `$needles`, so the same
#     package matches again through the name it just added. ppkg rendered one
#     node where Composer renders three.
#   * every table column is padded to its width PLUS ONE, the last included, so
#     Composer's rows carry a trailing space.
#   * an absent `description` is null, not "": `show --tree` writes
#     `acme/nodesc 1.0.0` with nothing after the version and `"description":
#     null`, where a description of `""` ends the line in a space.
#   * a cycle ends in `(circular dependency aborted here)` because the guard is
#     the CHAIN, not a visited set — and the first level of `show --tree`
#     carries no guard at all, so a package requiring ITSELF is walked one level
#     before the marker appears.
#   * `why php` is a question these two commands answer and `show` does not:
#     they build their repository WITH a PlatformRepository, `show` does not.
#
# One fixture tree, built by REAL Composer over path repositories, then read by
# both tools — so a difference here is a reader's difference, never a
# resolver's, and nothing needs the network.
#
#   ./run.sh              compare, print a table, exit non-zero on an unrecorded difference
#   ./run.sh --record     the same, and rewrite RECORDED.txt
#
# What is compared: stdout byte for byte, and the exit status, for every case.
#
# What is NOT compared, and why: stderr. Both tools put their messages there,
# but ppkg frames them in its own gutter and Symfony word-wraps a thrown message
# inside a box — neither difference is about the walk. The messages themselves
# are pinned by unit tests in src/inspect.zig.
#
# Needs `composer` and `php`, and a ppkg binary: $PPKG, else ../../../zig-out/bin/ppkg.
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

proj="$work/proj"
cp -R "$here/fixture" "$proj"
rm -rf "$proj/vendor" "$proj/composer.lock"
( cd "$proj" && composer update --no-progress -q >/dev/null 2>&1 ) || {
    echo "fixture install failed" >&2; exit 2
}

fails=0
rows=()

# Set for a case whose expected output names the tool's own command: ppkg says
# `ppkg why`, Composer says `composer why`, and `report.setProgram` exists so a
# host embedding ppkg can respell it again. The word is substituted before the
# comparison; everything else in the line is still compared byte for byte.
own_name=0

# One case: both tools run it, stdout and exit status must agree.
check() {
    local label="$1"; shift
    local co po ce pe mark='ok'
    co=$( cd "$proj" && composer "$@" 2>/dev/null ); ce=$?
    po=$( cd "$proj" && "$ppkg" "$@" 2>/dev/null ); pe=$?
    if [ "$own_name" = 1 ]; then
        po=${po//\`ppkg /\`composer }
        own_name=0
    fi
    if [ "$ce" != "$pe" ]; then
        mark="DIFFERS: exit composer=$ce ppkg=$pe"; fails=$((fails + 1))
    elif [ "$co" != "$po" ]; then
        mark="DIFFERS: stdout"; fails=$((fails + 1))
        printf '%s\n' "--- composer" "$co" "--- ppkg" "$po" >&2
    elif [ -z "$co" ] && [ "$ce" = 0 ]; then
        # Two empty answers on a successful run agree trivially. That is
        # nothing compared, not a pass.
        mark="EMPTY on both sides: nothing was compared"; fails=$((fails + 1))
    fi
    rows+=("$(printf '%-52s %s' "$label" "$mark")")
    printf '%-52s %s\n' "$label" "$mark"
}

echo "== why / depends: the walk UP, table and tree"
check "why acme/c"                       why acme/c
check "why acme/c -r"                    why acme/c -r
check "why acme/c --tree"                why acme/c --tree
check "why acme/a"                       why acme/a
check "why acme/a --recursive"           why acme/a --recursive
check "why acme/b --recursive"           why acme/b --recursive
check "depends acme/sib -r"              depends acme/sib -r
check "why acme/sib --tree"              why acme/sib --tree
check "why acme/l4 --tree"               why acme/l4 --tree

echo
echo "== why: a replace is walked three times, and a cycle stops"
check "why acme/prov --recursive"        why acme/prov --recursive
check "why acme/legacy-c --tree"         why acme/legacy-c --tree
check "why acme/cyc1 --tree"             why acme/cyc1 --tree
check "why acme/cyc2 --tree"             why acme/cyc2 --tree
check "why acme/selfreq --tree"          why acme/selfreq --tree
check "why acme/multi --tree"            why acme/multi --tree

echo
echo "== why: a platform needle, which only these commands can answer"
check "why php"                          why php
check "why php --tree"                   why php --tree
check "why ext-json"                     why ext-json

echo
echo "== prohibits / why-not: the walk UP, inverted"
check "prohibits acme/c 2.0"             prohibits acme/c 2.0
check "prohibits acme/c 2.0 -r"          prohibits acme/c 2.0 -r
check "prohibits acme/c 2.0 --tree"      prohibits acme/c 2.0 --tree
own_name=1
check "prohibits acme/c 1.0.0"           prohibits acme/c 1.0.0
check "prohibits acme/b 2.0 --tree"      prohibits acme/b 2.0 --tree
check "prohibits acme/l4 2.0 -r"         prohibits acme/l4 2.0 -r
check "prohibits acme/cyc1 2.0 --tree"   prohibits acme/cyc1 2.0 --tree
check "prohibits php 5.0"                prohibits php 5.0
check "prohibits php 5.0 --tree"         prohibits php 5.0 --tree

echo
echo "== show --tree: the walk DOWN, text and json"
check "show --tree"                      show --tree
check "show --tree -f json"              show --tree -f json
check "show acme/a --tree"               show acme/a --tree
check "show acme/l1 --tree"              show acme/l1 --tree
check "show acme/cyc1 --tree"            show acme/cyc1 --tree
check "show acme/selfreq --tree"         show acme/selfreq --tree
check "show acme/nodesc --tree -f json"  show acme/nodesc --tree -f json
check "show acme/multi --tree -f json"   show acme/multi --tree -f json
check "show --tree --no-dev"             show --tree --no-dev
check "show --tree --locked"             show --tree --locked

echo
echo "== show --tree: the combinations it refuses, and a name it cannot find"
check "show --tree --latest"             show --tree --latest
check "show --tree --path"               show --tree --path
check "show nosuch/pkg --tree"           show nosuch/pkg --tree

# Every case either prints something or exits non-zero, so `check`'s
# empty-on-both guard never fires here and nothing is subtracted. A row that
# starts printing nothing on both sides is a row that stopped testing anything,
# and this keeps it failing rather than passing quietly.
expected_empty=0

printf '\n'
out=$(printf '%s\n' "${rows[@]}")
if [ "$record" = 1 ]; then
    printf '%s\n' "$out" > "$here/RECORDED.txt"
    echo "recorded $(printf '%s\n' "${rows[@]}" | wc -l | tr -d ' ') rows"
fi

if [ -f "$here/RECORDED.txt" ]; then
    if diff -u "$here/RECORDED.txt" <(printf '%s\n' "$out") > "$work/d"; then
        echo "matches RECORDED.txt"
    else
        echo "DIFFERS FROM RECORDED.txt:"; cat "$work/d"; exit 1
    fi
fi

real=$((fails - expected_empty))
echo "rows=${#rows[@]} unrecorded-differences=$fails expected-empty=$expected_empty"
[ "$real" -le 0 ] || exit 1
exit 0
