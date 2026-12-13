#!/usr/bin/env bash
#
# R2 side-by-side: which version does each tool resolve, for each shape of the
# `repositories` list?
#
# Two local `composer`-type repositories, served by `php -S`, with packagist
# switched off in the project — so every answer comes from a repository this
# script controls and nothing depends on the network. Repository A publishes
# acme/lib 1.1.0 and 1.2.0; repository B publishes 1.3.0 only. Two further
# repositories cover the layouts a `packages.json` may arrive in: `inline`
# serves its packages in the root document with no `metadata-url` at all, and
# `v1` serves Composer 1's `providers` / `providers-url` layout. The variants
# below change nothing but the `repositories` array, so a difference between
# the two tools is a difference in how the list is read.
#
#   ./run.sh              compare composer and ppkg, print a table, exit non-zero
#                         on any disagreement
#   ./run.sh --record     the same, and rewrite RECORDED.txt
#
# Needs `composer` and `php` on PATH, and a ppkg binary: $PPKG, else
# ../../../zig-out/bin/ppkg.
set -uo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ppkg=${PPKG:-$here/../../../zig-out/bin/ppkg}
record=0
[ "${1:-}" = "--record" ] && record=1

for tool in composer php python3; do
    command -v "$tool" >/dev/null || { echo "need $tool on PATH" >&2; exit 2; }
done
[ -x "$ppkg" ] || { echo "no ppkg binary at $ppkg — run 'zig build' first, or set \$PPKG" >&2; exit 2; }

work=$(mktemp -d) || exit 2
set +m   # so the servers' SIGTERM at exit is not announced
trap 'kill ${pid_a:-0} ${pid_b:-0} ${pid_i:-0} ${pid_v:-0} 2>/dev/null; wait 2>/dev/null; rm -rf "$work"' EXIT

cp -R "$here/satisA" "$here/satisB" "$here/satisInline" "$here/satisV1" "$here/proj" "$work/"
mkdir -p "$work/logs"

# `php -S` logs every request to stderr, which is how the "did either tool ask
# for a package the filter excluded?" half of this is checked.
# `exec`, so $! is php's own pid: killing the subshell instead leaves the
# server listening after this script exits, and the NEXT run then talks to a
# server whose document root has been deleted and reads every 404 as an
# authoritative "no such package".
( cd "$work/satisA"      && exec php -S 127.0.0.1:8099 >/dev/null 2>"$work/logs/a.log" ) & pid_a=$!
( cd "$work/satisB"      && exec php -S 127.0.0.1:8098 >/dev/null 2>"$work/logs/b.log" ) & pid_b=$!
( cd "$work/satisInline" && exec php -S 127.0.0.1:8097 >/dev/null 2>"$work/logs/i.log" ) & pid_i=$!
( cd "$work/satisV1"     && exec php -S 127.0.0.1:8096 >/dev/null 2>"$work/logs/v.log" ) & pid_v=$!

# Wait for OUR fixture, not merely for something on the port: a stray server
# from an earlier run answers, and answers wrongly.
ready=0
for _ in $(seq 1 50); do
    a=$(curl -fsS http://127.0.0.1:8099/packages.json 2>/dev/null)
    b=$(curl -fsS http://127.0.0.1:8098/packages.json 2>/dev/null)
    case "$a$b" in *available-packages*available-packages*) ready=1; break ;; esac
    sleep 0.1
done
if [ "$ready" != 1 ]; then
    echo "ports 8098/8099 are not serving this fixture — something else is listening on them" >&2
    exit 2
fi

A='{"type":"composer","url":"http://127.0.0.1:8099"}'
B='{"type":"composer","url":"http://127.0.0.1:8098"}'
INLINE='{"type":"composer","url":"http://127.0.0.1:8097"}'
V1='{"type":"composer","url":"http://127.0.0.1:8096"}'
OFF='{"packagist.org":false}'

# label | the repositories array | the package to require | expected answers
#
# A row with no expected pair must have the two tools AGREE. A row that names
# one is a DELIBERATE divergence, recorded with what each tool does, and it
# fails if either side stops behaving that way — which is what keeps a
# divergence from quietly becoming a different divergence.
variants=(
  "A (canonical default) + B|[$A,$B,$OFF]|acme/lib"
  "A \"canonical\": false + B|[${A%\}}, \"canonical\": false},$B,$OFF]|acme/lib"
  "A \"only\": [\"other/*\"] + B|[${A%\}}, \"only\": [\"other/*\"]},$B,$OFF]|acme/lib"
  "A \"exclude\": [\"acme/lib\"] + B|[${A%\}}, \"exclude\": [\"acme/lib\"]},$B,$OFF]|acme/lib"
  "A \"only\" AND \"exclude\"|[${A%\}}, \"only\": [\"x/*\"], \"exclude\": [\"y/*\"]},$B,$OFF]|acme/lib"
  "a name outside A's available-packages|[$A,$OFF]|acme/missing"
  "packages served inline in packages.json|[$INLINE,$OFF]|acme/lib"
  "the Composer 1 \"providers\" layout|[$V1,$OFF]|acme/lib|1.5.0|refused"
)

# One answer per tool per variant, reduced to the version chosen or the refusal.
# The ppkg side matches the VERDICT line ('this project needs composer'), not the
# sentence explaining the refusal: a 2026-12-13 reword of that sentence turned a
# still-correct refusal into '(no answer)' and failed this suite for a wording
# change. The verdict is what the row is about; the prose is free to improve.
answer() {                   # $1 = composer|ppkg
    if [ "$1" = composer ]; then
        COMPOSER_HOME=$work/chome composer update --dry-run --no-install --no-audit 2>&1 \
            | grep -ioE 'locking acme/[a-z]+ \(([0-9.]+)\)|could not be found|only one of "only" and "exclude"' \
            | head -1 | sed -E 's/.*\(([0-9.]+)\)/\1/; s/could not be found/not found/I; s/only one of.*/refused/I'
    else
        HKM_PKG_CACHE=$work/pcache "$ppkg" resolve 2>&1 \
            | grep -ioE 'acme/[a-z]+ +[0-9.]+|could serve|declares both|this project needs composer' \
            | head -1 \
            | sed -E 's/acme\/[a-z]+ +//; s/could serve/not found/; s/declares both/refused/; s/this project needs composer/refused/'
    fi
}

printf '%-52s %-11s %s\n' repositories composer ppkg
fails=0
rows=()
for v in "${variants[@]}"; do
    IFS='|' read -r label repos want want_c want_p <<<"$v"
    cd "$work/proj" || exit 2
    rm -rf "$work/chome" "$work/pcache" composer.lock
    python3 - "$repos" "$want" <<'PY'
import json, sys
d = json.load(open('composer.json'))
d['repositories'] = json.loads(sys.argv[1])
d['require'] = {sys.argv[2]: '^1.0'}
json.dump(d, open('composer.json', 'w'), indent=4)
PY
    c=$(answer composer); p=$(answer ppkg)
    [ -z "$c" ] && c='(no answer)'
    [ -z "$p" ] && p='(no answer)'
    mark=''
    if [ -n "${want_c:-}" ]; then
        # A recorded divergence: both sides must still be what was recorded.
        if [ "$c" = "$want_c" ] && [ "$p" = "$want_p" ]; then
            mark='   (expected divergence)'
        else
            mark="   <-- CHANGED, recorded $want_c / $want_p"
            fails=$((fails + 1))
        fi
    elif [ "$c" != "$p" ]; then
        mark='   <-- DIFFERS'
        fails=$((fails + 1))
    fi
    printf '%-52s %-11s %s%s\n' "$label" "$c" "$p" "$mark"
    rows+=("$(printf '%-52s %-11s %-9s %s' "$label" "$c" "$p" "${want_c:+(recorded divergence)}")")
done

# A filtered-out package must not be REQUESTED, not merely not used: a tool that
# fetches it and then discards it has told the repository what the project
# depends on.
asked=$(grep -c 'dist/acme/missing' "$work/logs/a.log" 2>/dev/null || true)
echo
echo "requests for the excluded package in A's access log: ${asked:-0} (expected 0)"
[ "${asked:-0}" = 0 ] || fails=$((fails + 1))

cd "$here" || exit 2
if [ "$record" = 1 ]; then
    {
        echo "Recorded side-by-side: composer $(composer --version 2>/dev/null | awk '{print $3}') vs ppkg, $(date +%F)."
        echo "Regenerate with ./run.sh --record. Each row: the version each tool chose."
        echo
        printf '%-52s %-11s %-9s %s\n' repositories composer ppkg ''
        for r in "${rows[@]}"; do echo "$r" | sed -E 's/ +$//'; done
        echo
        echo "requests for the excluded package in A's access log: ${asked:-0}"
        cat <<'NOTE'

The one divergence, and its limit. `ppkg resolve` REFUSES a composer repository
serving Composer 1's `providers` layout, rather than reading it as empty and
silently taking the packagist package of the same name. `ppkg compat` does NOT
report it: the layout is only visible in the served `packages.json`, and compat
answers from the manifest alone without touching the network. So a project with
a v1 satis passes `compat` and is refused by `resolve`. Verified 2026-12-12.
NOTE
    } > RECORDED.txt
    echo "RECORDED.txt rewritten."
fi

if [ "$fails" -gt 0 ]; then
    echo "FAIL: $fails disagreement(s)." >&2
    exit 1
fi
echo "OK: every variant matches what was recorded (agreement, or a recorded divergence)."
