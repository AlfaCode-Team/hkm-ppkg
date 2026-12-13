#!/bin/sh
# R1 check for the constraint leniency finding (docs/COMPOSER-PARITY.md, R1 and R3).
#
# compat.zig warns on every constraint spelling that constraint.zig's table marks
# LENIENT-*: Composer refuses the project, this package accepts it. The warning is
# only as true as the table, so this asks REAL composer to refuse every LENIENT row,
# by the message composer gives for an unparseable link constraint. The row count is
# read from the table, not hard-coded, and must be non-zero.
#
# Needs composer and php on PATH; no network (composer refuses each row before it
# resolves anything). Exits non-zero if any row is accepted by composer, or if the
# table cannot be read. Writes nothing into the repository.
#
#   ./run.sh            check
#   ./run.sh --record  also write RECORDED.txt with composer's answer per row
set -u
here=$(cd "$(dirname "$0")" && pwd)
src="$here/../../../src/constraint.zig"
record=0
[ "${1:-}" = "--record" ] && record=1

command -v composer >/dev/null 2>&1 || { echo "composer not on PATH" >&2; exit 2; }
command -v php >/dev/null 2>&1 || { echo "php not on PATH" >&2; exit 2; }

work=$(mktemp -d "${TMPDIR:-/tmp}/p7-constraints.XXXXXX") || exit 2
trap 'rm -rf "$work"' EXIT
export COMPOSER_HOME="$work/home"
export COMPOSER_NO_INTERACTION=1
# Symfony wraps console output at the terminal width, which splits the phrase the
# check looks for. A wide width keeps it on one line; the phrase itself is unchanged.
export COLUMNS=400

count=$(php "$here/gen.php" "$src" "$work") || { echo "gen.php failed" >&2; exit 2; }
if [ "$count" -eq 0 ] 2>/dev/null; then echo "no LENIENT rows read from $src" >&2; exit 2; fi

want='should be a valid version constraint'
refused=0
accepted=0
out="$here/RECORDED.txt.new"
: > "$out"
while IFS="$(printf '\t')" read -r idx tag json; do
    dir="$work/row$idx"
    text=$(cd "$dir" && composer install --no-scripts --no-plugins --no-progress >"$dir/out.txt" 2>&1; echo "exit=$?")
    code=${text#exit=}
    if [ "$code" != "0" ] && grep -q "$want" "$dir/out.txt"; then
        refused=$((refused + 1))
        verdict="refused"
    else
        accepted=$((accepted + 1))
        verdict="ACCEPTED (exit $code)"
    fi
    printf '%s\t%s\t%s\n' "$tag" "$json" "$verdict" >> "$out"
done < "$work/rows.tsv"

echo "constraint leniency: rows=$count refused-by-composer=$refused accepted-by-composer=$accepted"
if [ "$record" -eq 1 ]; then
    mv "$out" "$here/RECORDED.txt"
    echo "wrote $here/RECORDED.txt"
else
    rm -f "$out"
fi
[ "$accepted" -eq 0 ] && [ "$refused" -eq "$count" ]
