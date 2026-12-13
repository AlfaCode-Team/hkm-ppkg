#!/usr/bin/env bash
#
# R1 side-by-side: which lock does each tool write for a root `require` that
# carries an inline alias (`"acme/lib": "dev-main as 1.0"`), and which
# refusals does each tool raise for a malformed one?
#
# Every case is a composer.json under cases/. Repositories are `package` entries
# declared inline, or one `composer` repository served by php -S from served/,
# and packagist is switched off in each case, so nothing here touches the
# network. Both tools write the lock; the rows compare what that lock SAYS
# (packages, packages-dev, aliases, stability-flags) rather than its bytes, and
# a refusal is compared by exit status and by whether a lock was written.
#
#   ./run.sh              compare composer and ppkg, exit non-zero on disagreement
#   ./run.sh --record     the same, and rewrite RECORDED.txt
#
# Needs `composer`, `php` and `python3` on PATH, and a ppkg binary: $PPKG, else
# ../../../zig-out/bin/ppkg.
set -uo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ppkg=${PPKG:-$here/../../../zig-out/bin/ppkg}
record=0
[ "${1:-}" = "--record" ] && record=1

for tool in composer php python3 curl; do
    command -v "$tool" >/dev/null || { echo "need $tool on PATH" >&2; exit 2; }
done
[ -x "$ppkg" ] || { echo "no ppkg binary at $ppkg — run 'zig build' first, or set \$PPKG" >&2; exit 2; }

work=$(mktemp -d) || exit 2
set +m
trap 'kill ${pid_s:-0} 2>/dev/null; wait 2>/dev/null; rm -rf "$work"' EXIT

# One server, for the composer-type case. `exec`, so $! is php's own pid: a
# subshell's pid would leave the server listening after this script exits.
# Port occupied is a hard stop, and readiness waits for OUR document.
if curl -fsS http://127.0.0.1:8113/packages.json >/dev/null 2>&1; then
    echo "port 8113 is already serving something — refusing to compare against it" >&2
    exit 2
fi
( cd "$here/served/bin-escape" && exec php -S 127.0.0.1:8113 >/dev/null 2>"$work/server.log" ) & pid_s=$!
ready=0
for _ in $(seq 1 50); do
    case "$(curl -fsS http://127.0.0.1:8113/packages.json 2>/dev/null)" in
        *'acme/esc'*) ready=1; break ;;
    esac
    sleep 0.1
done
[ "$ready" = 1 ] || { echo "port 8113 is not serving this fixture" >&2; exit 2; }

# What a lock SAYS, one line. Names are lowercased, as Composer's own lookups are.
summary() {
    python3 - "$1" <<'PY'
import json, sys
l = json.load(open(sys.argv[1]))
def pk(xs): return ','.join(sorted(f"{p['name'].lower()}@{p['version']}" for p in xs or []))
al = ','.join(f"{a['package']}:{a['version']}={a['alias']}({a['alias_normalized']})"
              for a in sorted(l.get('aliases') or [], key=lambda a: a['package']))
fl = ','.join(f"{k}:{v}" for k, v in sorted((l.get('stability-flags') or {}).items()))
print(f"packages[{pk(l.get('packages'))}] dev[{pk(l.get('packages-dev'))}] aliases[{al}] flags[{fl}]")
PY
}

# One answer per tool per case: the lock's summary, or REFUSED. A refusal is a
# non-zero exit with no lock written; a lock written with a non-zero exit is an
# install failure after resolution (no dist is reachable here), and is NOT a
# refusal.
answer() {                  # $1 = composer|ppkg, $2 = case dir (a copy)
    rm -f composer.lock
    if [ "$1" = composer ]; then
        COMPOSER_HOME=$work/chome composer update --no-install --no-scripts --no-plugins --no-audit \
            >"$work/out.txt" 2>&1
    else
        HKM_PKG_CACHE=$work/pcache "$ppkg" update >"$work/out.txt" 2>&1
    fi
    if [ -f composer.lock ]; then summary composer.lock; else echo REFUSED; fi
}

printf '%-36s %s\n' case composer-vs-ppkg
fails=0
rows=()
for dir in "$here"/cases/*/; do
    name=$(basename "$dir")
    cp -R "$dir" "$work/$name" || exit 2
    cd "$work/$name" || exit 2
    c=$(answer composer "$name")
    p=$(answer ppkg "$name")
    if [ "$c" = "$p" ]; then
        mark=''
    else
        mark='   <-- DIFFERS'
        fails=$((fails + 1))
    fi
    printf '%s\n  composer  %s\n  ppkg      %s%s\n' "$name" "$c" "$p" "$mark"
    rows+=("$name|$c|$p")
done

cd "$here" || exit 2
if [ "$record" = 1 ]; then
    {
        echo "Recorded side-by-side: composer $(composer --version 2>/dev/null | awk '{print $3}') vs ppkg, $(date +%F)."
        echo "Regenerate with ./run.sh --record. One row per case: the lock each tool wrote, or REFUSED."
        echo
        for r in "${rows[@]}"; do
            IFS='|' read -r n c p <<<"$r"
            echo "$n"
            echo "  composer  $c"
            echo "  ppkg      $p"
        done
    } > RECORDED.txt
    echo "RECORDED.txt rewritten."
fi

if [ "$fails" -gt 0 ]; then
    echo "FAIL: $fails case(s) differ." >&2
    exit 1
fi
echo "OK: every case writes the same lock, or refuses in both tools."
