#!/usr/bin/env bash
#
# R1 side-by-side for `validate` — the manifest checks themselves, one fixture
# manifest per check, handed byte-identical to both tools.
#
# `composer validate` answers in three buckets (errors, publish errors,
# warnings) and each moves the exit code differently, so a suite that compared
# only the exit status would pass while naming the wrong fault. These rows
# compare BOTH: the exit status, and the SET of problem sentences.
#
# Two kinds of row, because Composer has two shapes of answer:
#
#   report   Composer reaches its validation report. Compared on the exit
#            status AND the set of sentences, verbatim.
#   refuse   Composer THROWS instead of reporting — `Factory`,
#            `RootPackageLoader` or `ArrayLoader` raises, the lists the
#            validator had already built are discarded unprinted, and the
#            command ends at 1. The text goes through Symfony's error box,
#            which WRAPS it to the terminal width, so byte equality is not a
#            claim anyone can make. Compared on the exit status and on both
#            refusals naming the offending property.
#
# `cases.py` holds the fixtures and says which kind each row is. It writes
# files and prints a table; it asserts nothing about Composer.
#
# The lock is out of scope here (`--no-check-lock` on both sides): the lock
# rows live in `install-lock/` and `readonly/`.
#
#   ./run.sh              compare, print a table, exit non-zero on a difference
#   ./run.sh --record     the same, and rewrite RECORDED.txt
#
# Needs `composer`, `php` and `python3` on PATH, and a ppkg binary: $PPKG, else
# ../../../zig-out/bin/ppkg. No network.
set -uo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ppkg=${PPKG:-$here/../../../zig-out/bin/ppkg}
record=0
[ "${1:-}" = "--record" ] && record=1

for t in composer php python3; do
    command -v "$t" >/dev/null || { echo "need $t on PATH" >&2; exit 2; }
done
[ -x "$ppkg" ] || { echo "no ppkg binary at $ppkg — run 'zig build' first, or set \$PPKG" >&2; exit 2; }

work=$(mktemp -d) || exit 2
trap 'rm -rf "$work"' EXIT
export COMPOSER_HOME="$work/composer-home"
mkdir -p "$COMPOSER_HOME"

fails=0
rows=()
check() {                    # $1 = what, $2 = verdict
    printf '%-40s %s\n' "$1" "$2"
    rows+=("$(printf '%-40s %s' "$1" "$2")")
    case "$2" in ok*) ;; *) fails=$((fails + 1)) ;; esac
}

# One sentence per line, sorted. Both tools print their problems as `- <text>`
# lines; ppkg wraps them in its own frame, which is stripped here. The one
# multi-line sentence Composer emits (the SPDX advice) is rejoined, so that a
# tool printing only its first half is a difference rather than a match.
sentences() {
    sed -e ':a' -e 's/^[[:space:]│■▲✓┌└─]//' -e 'ta' |
    awk '
        /^- / {
            if (n) print buf
            buf = substr($0, 3); n = 1; next
        }
        /^If the software is closed-source/ { if (n) buf = buf " " $0; next }
        { if (n) { print buf; n = 0 } }
        END { if (n) print buf }
    ' | sort
}

table=$(python3 -I "$here/cases.py" "$work/fixtures") || exit 2

while IFS=$'\t' read -r case kind token; do
    [ -n "$case" ] || continue
    src="$work/fixtures/$case/composer.json"

    c="$work/run/$case/composer"; mkdir -p "$c"; cp "$src" "$c/composer.json"
    p="$work/run/$case/ppkg";     mkdir -p "$p"; cp "$src" "$p/composer.json"

    ( cd "$c" && composer validate --no-interaction --no-check-lock >"$work/c.out" 2>&1 )
    cx=$?
    ( cd "$p" && "$ppkg" validate --no-check-lock >"$work/p.out" 2>&1 )
    px=$?

    if [ "$cx" != "$px" ]; then
        check "$case" "DIFFERS (exit composer=$cx ppkg=$px)"
        sed 's/^/  composer| /' "$work/c.out"
        sed 's/^/  ppkg    | /' "$work/p.out"
        continue
    fi

    if [ "$kind" = refuse ]; then
        # Both refused with the same status. The remaining claim is that each
        # refusal names the property at fault — a refusal that says only "the
        # manifest is wrong" would be useless and would pass an exit-code test.
        if [ -z "$token" ]; then
            check "$case" "ok  refused $cx (exit status only)"
            continue
        fi
        if grep -qF -- "$token" "$work/c.out" && grep -qF -- "$token" "$work/p.out"; then
            check "$case" "ok  refused $cx, both name '$token'"
        else
            check "$case" "DIFFERS (one refusal does not name '$token')"
            sed 's/^/  composer| /' "$work/c.out"
            sed 's/^/  ppkg    | /' "$work/p.out"
        fi
        continue
    fi

    sentences <"$work/c.out" >"$work/c.txt"
    sentences <"$work/p.out" >"$work/p.txt"
    if diff -q "$work/c.txt" "$work/p.txt" >/dev/null; then
        n=$(wc -l <"$work/c.txt" | tr -d ' ')
        check "$case" "ok  exit=$cx  $n sentence(s)"
    else
        check "$case" "DIFFERS (same exit $cx, different sentences)"
        diff -u "$work/c.txt" "$work/p.txt" | sed 's/^/  /'
    fi
done <<< "$table"

if [ "$record" = 1 ]; then
    printf '%s\n' "${rows[@]}" > "$here/RECORDED.txt"
    echo "recorded $here/RECORDED.txt"
elif [ -f "$here/RECORDED.txt" ]; then
    if ! printf '%s\n' "${rows[@]}" | diff -u "$here/RECORDED.txt" - ; then
        echo "output differs from RECORDED.txt" >&2
        fails=$((fails + 1))
    fi
fi

[ "$fails" = 0 ] || { echo "$fails difference(s)" >&2; exit 1; }
echo "no differences"
