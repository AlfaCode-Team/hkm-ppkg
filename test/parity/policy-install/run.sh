#!/usr/bin/env bash
#
# R1 side-by-side for the `config.policy` gate on INSTALL: does `composer install`
# from a lock refuse the same locked packages that `ppkg install` refuses, for
# each shape of policy that matters to the install scope?
#
# The install scope is narrower than update's. Composer's `doInstall` builds a
# filter pool from the install-scope lists only (ListPolicyConfig::shouldBlock
# with 'install'): malware, and a custom list whose block-scope says so. It does
# NOT run the advisory, abandoned or cooldown filters. Each row below asks
# whether the two tools agree on a lock that contains a version each policy
# would refuse at update time.
#
# Every fixture is generated (make-fixture.py): two local `composer` repositories
# with real dist zips, so `composer install` can extract what it does not refuse.
# The malware repository's packages.json is rewritten per row (set-mrepo.py) to
# choose the shape a row tests. Packagist is switched off in each project.
#
#   ./run.sh              compare composer install and ppkg install, print a table,
#                         exit non-zero on any difference that is not recorded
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

# Not 8084/8085 (test/parity/policy) and not 8096-8099 (test/parity/repositories).
port=8087
mport=8086
dead=8199

if curl -fsS -o /dev/null "http://127.0.0.1:$dead/" 2>/dev/null; then
    echo "port $dead answers; the 'summary unreachable' rows need it closed" >&2
    exit 2
fi

work=$(mktemp -d) || exit 2
set +m   # so the servers' SIGTERM at exit is not announced
trap 'kill ${pid_r:-0} ${pid_m:-0} 2>/dev/null; wait 2>/dev/null; rm -rf "$work"' EXIT

python3 -I "$here/make-fixture.py" "$work/fx" "$port" "$mport" || exit 2
mkdir -p "$work/logs"

# `exec`, so $! is php's own pid: killing the subshell instead leaves the server
# listening after this script exits, and the next run then talks to a server
# whose document root has been deleted.
( cd "$work/fx/repo"  && exec php -S 127.0.0.1:$port  >/dev/null 2>"$work/logs/r.log" ) & pid_r=$!
( cd "$work/fx/mrepo" && exec php -S 127.0.0.1:$mport >/dev/null 2>"$work/logs/m.log" ) & pid_m=$!

# Wait for OUR fixture, not merely for something on the port.
ready=0
for _ in $(seq 1 50); do
    a=$(curl -fsS "http://127.0.0.1:$port/packages.json" 2>/dev/null)
    b=$(curl -fsS "http://127.0.0.1:$mport/packages.json" 2>/dev/null)
    case "$a" in *PKSA*|*security-advisories*) case "$b" in *malware*) ready=1 ;; esac ;; esac
    [ "$ready" = 1 ] && break
    sleep 0.1
done
if [ "$ready" != 1 ]; then
    echo "ports $port/$mport are not serving this fixture — something else is listening on them" >&2
    exit 2
fi

# One answer per tool per row, reduced to one word:
#
#   installed    exit 0, and the required package is in vendor/
#   blocked      refused, and the refusal names a filter list (malware)
#   refused      this tool refused for a reason it does not apply to Composer's
#                own rules: an unverified branch, left refusing on purpose
#   unresolved   failed for some other reason
#
# The exit code is read WITHOUT a pipe: `$?` after `cmd | grep` is grep's status.
classify() {
    local out=$1 code=$2 pkgdir=$3 flat
    flat=$(tr -d " \t\n\r" < "$out")
    if [ "$code" = 0 ]; then
        if [ -d "$pkgdir" ]; then echo installed; else echo unresolved; fi
        return
    fi
    case "$flat" in
        *flaggedasmalware*|*refusedbyconfig.policy*) echo blocked; return ;;
        *cannotbereadforaninstall*|*nofilter.summary-url*|*nometadata-url*|*doesnotquerytheapi*) echo refused; return ;;
        *declaresthecustomlist*|*packagedocumentcouldnotbefetched*|*packagedocumentfor*cannotberead*) echo refused; return ;;
    esac
    echo unresolved
}

# Writes composer.json for one row, and prints the package it requires.
write_project() {
    local require=$1 policy=$2 userfilter=$3 env=$4
    REQ=$require POL=$policy UF=$userfilter PORT=$port MPORT=$mport python3 -I - "$work/proj/composer.json" <<'PY'
import json, os, sys
req = json.loads(os.environ['REQ'])
d = {
    "name": "acme/app",
    "require": req,
    "repositories": [
        {"type": "composer", "url": "http://127.0.0.1:%s" % os.environ['PORT']},
    ],
    "config": {"secure-http": False},
}
mrepo = {"type": "composer", "url": "http://127.0.0.1:%s" % os.environ['MPORT']}
uf = os.environ['UF']
if uf != '-':
    mrepo["filter"] = json.loads(uf)
d["repositories"].append(mrepo)
d["repositories"].append({"packagist.org": False})
pol = os.environ['POL']
if pol != 'null':
    d["config"]["policy"] = json.loads(pol)
json.dump(d, open(sys.argv[1], 'w'), indent=4)
print(list(req.keys())[0])
PY
}

answer() {
    local tool=$1 pkg=$2 rowenv=$3 out code
    out=$work/out-$tool.txt
    rm -rf "$work/proj/vendor" "$work/home-$tool" "$work/pcache"
    if [ "$tool" = composer ]; then
        ( cd "$work/proj" && env $rowenv COMPOSER_HOME="$work/home-composer" \
            composer install --no-interaction >"$out" 2>&1 )
    else
        ( cd "$work/proj" && env $rowenv HKM_PKG_CACHE="$work/pcache" \
            "$ppkg" install >"$out" 2>&1 )
    fi
    code=$?
    classify "$out" "$code" "$work/proj/vendor/$pkg"
}

# label | require | config.policy | malware repo shape | repo filter | env | composer | ppkg
#
# The last two columns are what each tool is recorded to answer. A row where the
# two agree records one answer. A row where they differ records BOTH, and the
# difference is a documented divergence, never a silent one.
rows=(
  'malware lists acme/bad 1.1.0, default policy|{"acme/bad":"^1.1"}|null|summary|-|-|blocked|blocked'
  'malware lists acme/bad 1.1.0, lock holds 1.0.0 (the version it does not name)|{"acme/bad":"1.0.0"}|null|summary|-|-|installed|installed'
  '  + malware block-scope update|{"acme/bad":"^1.1"}|{"malware":{"block-scope":"update"}}|summary|-|-|installed|installed'
  '  + malware block false|{"acme/bad":"^1.1"}|{"malware":{"block":false}}|summary|-|-|installed|installed'
  '  + COMPOSER_NO_BLOCKING=1|{"acme/bad":"^1.1"}|null|summary|-|COMPOSER_NO_BLOCKING=1|installed|installed'
  '  + malware.ignore names acme/bad|{"acme/bad":"^1.1"}|{"malware":{"ignore":{"acme/bad":"accepted"}}}|summary|-|-|installed|installed'
  'summary served by a dead port, default ignore-unreachable|{"acme/bad":"^1.1"}|null|deadsummary|-|-|installed|installed'
  '  + ignore-unreachable without install|{"acme/bad":"^1.1"}|{"ignore-unreachable":["update"]}|deadsummary|-|-|unresolved|refused'
  'malware advertised with no summary-url|{"acme/bad":"^1.1"}|null|nosummary|-|-|blocked|refused'
  'filter metadata absent (hasFilter false)|{"acme/bad":"^1.1"}|null|nometadata|-|-|installed|installed'
  'filter advertises an api-url|{"acme/bad":"^1.1"}|null|api|-|-|installed|refused'
  'repository filter: false (whole repository off)|{"acme/bad":"^1.1"}|null|summary|false|-|installed|installed'
  'repository filter: {"malware": false}|{"acme/bad":"^1.1"}|null|summary|{"malware":false}|-|installed|installed'
  'custom list, block true, block-scope update (malware off, to isolate it)|{"acme/bad":"^1.1"}|{"malware":{"block":false},"corp":{"block":true}}|summary|-|-|installed|installed'
  'custom list, block-scope install, no sources (malware off)|{"acme/bad":"^1.1"}|{"malware":{"block":false},"corp":{"block":true,"block-scope":"install"}}|summary|-|-|installed|installed'
  'advisory on locked acme/lib 1.1.0|{"acme/lib":"^1.1"}|null|summary|-|-|installed|installed'
  'abandoned locked acme/old, policy.abandoned.block true|{"acme/old":"^1.0"}|{"abandoned":{"block":true}}|summary|-|-|installed|installed'
  'cooldown 7 days, locked acme/fresh 1.1.0 two hours old|{"acme/fresh":"^1.1"}|{"cooldown":{"period":"7 days"}}|summary|-|-|installed|installed'
  'summary names 1.1.0, its package document carries no malware entry|{"acme/bad":"^1.1"}|null|docnofilter|-|-|installed|installed'
  'config.policy false, malware listed|{"acme/bad":"^1.1"}|false|summary|-|-|installed|installed'
)

printf '%-56s %-11s %s\n' 'install of a lock' 'composer' 'ppkg'
fails=0
recorded=()
for row in "${rows[@]}"; do
    IFS='|' read -r label req pol mode uf rowenv want_c want_p <<<"$row"
    # ONLY=<substring> runs the matching rows, for debugging one shape.
    if [ -n "${ONLY:-}" ] && [[ "$label" != *"$ONLY"* ]]; then continue; fi
    rm -rf "$work/proj" && mkdir -p "$work/proj"
    rowenv_arr=${rowenv//\~/ }
    [ "$rowenv_arr" = "-" ] && rowenv_arr=""

    pkg=$(write_project "$req" "$pol" "$uf" "$rowenv_arr") || { echo "composer.json for '$label' failed" >&2; exit 2; }
    python3 -I "$here/set-mrepo.py" "$work/fx/mrepo" "$mode" "$mport" "$dead" || exit 2

    # The lock is written by composer itself, with NO policy, so that the lock
    # contains the version each row is about. Install is then what is tested.
    ( cd "$work/proj" && COMPOSER_HOME="$work/home-lock" \
        composer update --no-blocking --no-install --no-interaction >"$work/lock.txt" 2>&1 )
    if [ $? != 0 ]; then
        echo "could not write a lock for '$label' — see $work/lock.txt" >&2
        exit 2
    fi

    c=$(answer composer "$pkg" "${rowenv_arr:-PPKG_PARITY_ROW=1}")
    p=$(answer ppkg "$pkg" "${rowenv_arr:-PPKG_PARITY_ROW=1}")
    if [ -n "${VERBOSE:-}" ]; then
        echo "  composer: $(tail -n 2 "$work/out-composer.txt" | tr '\n' ' ')"
        echo "  ppkg:     $(tail -n 2 "$work/out-ppkg.txt" | tr '\n' ' ')"
    fi

    mark=''
    if [ "$c" != "$want_c" ] || [ "$p" != "$want_p" ]; then
        mark="   <-- CHANGED: recorded composer=$want_c ppkg=$want_p"
        fails=$((fails + 1))
    elif [ "$c" != "$p" ]; then
        mark="   (documented divergence)"
    fi
    printf '%-56s %-11s %s%s\n' "$label" "$c" "$p" "$mark"
    recorded+=("$(printf '%-56s %-11s %s' "$label" "$c" "$p")")
done

cd "$here" || exit 2
if [ "$record" = 1 ]; then
    {
        echo "Recorded side-by-side: composer $(composer --version 2>/dev/null | awk '{print $3}') install vs ppkg install, $(date +%F)."
        echo "Regenerate with ./run.sh --record. Each row: installed, blocked (refused,"
        echo "naming a filter list), refused (this tool refused for a reason Composer"
        echo "does not share) or unresolved (failed for another reason)."
        echo
        printf '%-56s %-11s %s\n' 'install of a lock' 'composer' 'ppkg'
        for r in "${recorded[@]}"; do echo "$r" | sed -E 's/ +$//'; done
        cat <<'NOTE'

Three rows are documented divergences. Each is a place this tool refuses where
Composer does not refuse in the same way, and each is left refusing because the
branch is not implemented, not because it was measured to be wrong:

  * "malware advertised with no summary-url": Composer blocks anyway, from the
    malware entries in each package's own metadata document. This tool reads
    the summary, which is absent here, and refuses rather than read that as "no
    list". The outcome is a refusal in both; the reason text differs.
  * "filter advertises an api-url": Composer asks the api-url (a POST) and
    never the summary. Composer installed the lock here, because the api-url
    failed and ignore-unreachable tolerates that. This tool refuses rather than
    query an API it does not implement.
  * "ignore-unreachable without install": with the summary unreachable and
    install not in ignore-unreachable, Composer fails with an uncaught transport
    error (exit 100). This tool refuses with its own message. Both stop the
    install.

The row "summary served by a dead port, default ignore-unreachable" is the
other side of the same rule: Composer warns and installs, and so does this tool.

A summary hit is confirmed against the package's own document, as Composer does.
The row "summary names 1.1.0, its package document carries no malware entry"
installs in both tools, so the summary alone does not block.

Custom lists: the rows that isolate a custom list turn malware OFF, because
malware blocks every install by default and would hide the effect. A custom
list with `sources` that blocks is refused by this tool and is not in the table:
Composer evaluates such sources with a POST this harness does not serve.
NOTE
    } > RECORDED.txt
fi

echo
[ "$fails" = 0 ] && echo "all rows match the recorded answers" || echo "$fails row(s) differ from the recorded answers"
exit $(( fails > 0 ))
