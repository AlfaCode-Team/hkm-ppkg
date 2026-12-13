#!/usr/bin/env bash
#
# R1 side-by-side for the `config.policy` GATE: which version does each tool
# choose, and does it refuse, for each shape of the policy Composer 2.11
# introduced?
#
# This is the "deliberately-blocked fixture" docs/COMPOSER-PARITY.md asks for.
# Two local `composer`-type repositories served by `php -S`, with packagist
# switched off in the project, so every advisory, every abandonment flag, every
# publication time and the one malware entry come from documents this script
# writes. Nothing here depends on the network or on a real advisory that may be
# withdrawn next month.
#
# The fixture is GENERATED (make-fixture.py) rather than committed, because a
# cooldown row is only meaningful relative to NOW: the question is whether a
# release is younger than the configured period, and a committed timestamp
# stops being young the day after it is written.
#
#   ./run.sh              compare composer and ppkg, print a table, exit
#                         non-zero on any disagreement
#   ./run.sh --record     the same, and rewrite RECORDED.txt
#
# Needs `composer`, `php` and `python3` on PATH, and a ppkg binary: $PPKG, else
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

# Deliberately not 8096-8099: test/parity/repositories/run.sh uses those, and
# two harnesses that share a port read each other's fixture.
port=8085
mport=8084

work=$(mktemp -d) || exit 2
set +m   # so the servers' SIGTERM at exit is not announced
trap 'kill ${pid_r:-0} ${pid_m:-0} 2>/dev/null; wait 2>/dev/null; rm -rf "$work"' EXIT

python3 "$here/make-fixture.py" "$work" "$port" "$mport" || exit 2
cp -R "$here/proj" "$work/"
mkdir -p "$work/logs"

# `exec`, so $! is php's own pid: killing the subshell instead leaves the
# server listening after this script exits, and the NEXT run then talks to a
# server whose document root has been deleted and reads every 404 as an
# authoritative "no such package".
( cd "$work/repo"  && exec php -S 127.0.0.1:$port  >/dev/null 2>"$work/logs/r.log" ) & pid_r=$!
( cd "$work/mrepo" && exec php -S 127.0.0.1:$mport >/dev/null 2>"$work/logs/m.log" ) & pid_m=$!

# Wait for OUR fixture, not merely for something on the port: a stray server
# from an earlier run answers, and answers wrongly.
ready=0
for _ in $(seq 1 50); do
    a=$(curl -fsS "http://127.0.0.1:$port/packages.json" 2>/dev/null)
    b=$(curl -fsS "http://127.0.0.1:$mport/packages.json" 2>/dev/null)
    case "$a" in *security-advisories*) case "$b" in *summary-url*) ready=1 ;; esac ;; esac
    [ "$ready" = 1 ] && break
    sleep 0.1
done
if [ "$ready" != 1 ]; then
    echo "ports $port/$mport are not serving this fixture — something else is listening on them" >&2
    exit 2
fi

MREPO="{\"type\":\"composer\",\"url\":\"http://127.0.0.1:$mport\"}"

# One answer per tool per row, reduced to a single word:
#
#   <version>  the version it chose
#   blocked    it refused, and said config.policy was the reason
#   refused    a policy question it could not DECIDE — not the same claim
#   badconfig  it refused the config.policy document itself
#   unresolved it refused for some other reason
#
# `blocked`, `refused` and `badconfig` are kept apart on purpose: each sends
# the operator to a different place, and a harness that merged them would pass
# while one tool silently did the wrong one of the three.
#
# The exit code is read WITHOUT a pipe. `$?` after `cmd | grep` is grep's
# status, and every row here would then read as a success.
#
# Phrases are matched against the output with ALL whitespace removed, because
# composer prints a refusal inside a box that hard-wraps mid-word: "cannot
# tel\nl whether" defeats any grep for the sentence as written.
classify() {
    local out=$1 flat
    flat=$(tr -d " \t\n\r" < "$out")
    case "$flat" in
        *cannottellwhetheritisneworold*) echo refused; return ;;
        *config.policy.cooldown*) echo badconfig; return ;;
        *config.policycannotberead*) echo badconfig; return ;;
        *werenotloaded,because*|*wasnotloaded,because*) echo blocked; return ;;
        *withheldbyconfig.policy*|*permittedbyconfig.policy*) echo blocked; return ;;
    esac
    echo unresolved
}

answer() {
    local tool=$1 out=$work/out.txt code
    if [ "$tool" = composer ]; then
        ( cd "$work/proj" && env "${rowenv_arr[@]}" COMPOSER_HOME="$work/chome" \
            composer update --dry-run --no-install --no-audit >"$out" 2>&1 )
        code=$?
        if [ "$code" = 0 ]; then
            grep -oE 'Locking acme/[a-z]+ \(([0-9.]+)\)' "$out" | head -1 | sed -E 's/.*\(([0-9.]+)\)/\1/'
            return
        fi
    else
        ( cd "$work/proj" && env "${rowenv_arr[@]}" HKM_PKG_CACHE="$work/pcache" \
            "$ppkg" resolve >"$out" 2>&1 )
        code=$?
        if [ "$code" = 0 ]; then
            sed -n '/Chosen/,$p' "$out" | grep -oE 'acme/[a-z]+ +[0-9][0-9.]*' | head -1 | awk '{print $2}'
            return
        fi
    fi
    classify "$out"
}

# label | require | config.policy | extra repository | env | recorded answer
#
# A row with five fields must have the two tools AGREE on whatever they say. A
# row with a sixth field asserts that answer from BOTH tools, which is how a
# row whose point is the VALUE (and not merely agreement) is pinned.
rows=(
  'advisory on 1.1.0, require ^1.0|{"acme/lib":"^1.0"}|null|||1.0.0'
  'advisory on 1.1.0, require ^1.1|{"acme/lib":"^1.1"}|null|||blocked'
  '  + COMPOSER_NO_BLOCKING=1|{"acme/lib":"^1.1"}|null||COMPOSER_NO_BLOCKING=1|1.1.0'
  '  + COMPOSER_NO_SECURITY_BLOCKING=1|{"acme/lib":"^1.1"}|null||COMPOSER_NO_SECURITY_BLOCKING=1|1.1.0'
  '  + COMPOSER_POLICY_ADVISORIES_BLOCK=0|{"acme/lib":"^1.1"}|null||COMPOSER_POLICY_ADVISORIES_BLOCK=0|1.1.0'
  '  + policy.advisories.ignore-id|{"acme/lib":"^1.1"}|{"advisories":{"ignore-id":["PKSA-TEST-0001"]}}|||1.1.0'
  '  + ignore-id naming the CVE|{"acme/lib":"^1.1"}|{"advisories":{"ignore-id":["CVE-2026-00001"]}}|||1.1.0'
  '  + ignore-id naming another advisory|{"acme/lib":"^1.1"}|{"advisories":{"ignore-id":["PKSA-OTHER"]}}|||blocked'
  '  + policy.advisories.ignore|{"acme/lib":"^1.1"}|{"advisories":{"ignore":{"acme/lib":"accepted"}}}|||1.1.0'
  '  + policy.advisories.ignore-severity|{"acme/lib":"^1.1"}|{"advisories":{"ignore-severity":["high"]}}|||1.1.0'
  '  + policy.advisories.block false|{"acme/lib":"^1.1"}|{"advisories":{"block":false}}|||1.1.0'
  '  + policy false|{"acme/lib":"^1.1"}|false|||1.1.0'
  'abandoned, default policy|{"acme/old":"^1.0"}|null|||1.0.0'
  'abandoned, policy.abandoned.block true|{"acme/old":"^1.0"}|{"abandoned":{"block":true}}|||blocked'
  '  + advisories.block false (one filter, both lists)|{"acme/old":"^1.0"}|{"abandoned":{"block":true},"advisories":{"block":false}}|||1.0.0'
  '  + abandoned.ignore|{"acme/old":"^1.0"}|{"abandoned":{"block":true,"ignore":["acme/old"]}}|||1.0.0'
  'cooldown 7 days, require ^1.0|{"acme/fresh":"^1.0"}|{"cooldown":{"period":"7 days"}}|||1.0.0'
  'cooldown 7 days, require ^1.1|{"acme/fresh":"^1.1"}|{"cooldown":{"period":"7 days"}}|||blocked'
  '  + COMPOSER_POLICY_COOLDOWN_BLOCK=0|{"acme/fresh":"^1.1"}|{"cooldown":{"period":"7 days"}}||COMPOSER_POLICY_COOLDOWN_BLOCK=0|1.1.0'
  '  + COMPOSER_POLICY_COOLDOWN_PERIOD=1 hour|{"acme/fresh":"^1.1"}|{"cooldown":{"period":"7 days"}}||COMPOSER_POLICY_COOLDOWN_PERIOD=1~hour|1.1.0'
  '  + cooldown.ignore with a constraint|{"acme/fresh":"^1.1"}|{"cooldown":{"period":"7 days","ignore":{"acme/fresh":{"constraint":"^1.1"}}}}|||1.1.0'
  '  + cooldown.block false|{"acme/fresh":"^1.1"}|{"cooldown":{"period":"7 days","block":false}}|||1.1.0'
  '  + no cooldown configured|{"acme/fresh":"^1.1"}|null|||1.1.0'
  'cooldown, release has no published-time|{"acme/undated":"^1.1"}|{"cooldown":{"period":"7 days"}}|||refused'
  '  + require-published-time false on the repo|{"acme/undated":"^1.1"}|{"cooldown":{"period":"7 days"}}|require-published-time||blocked'
  'malware list names 1.1.0, require ^1.1|{"acme/bad":"^1.1"}|null|mrepo||blocked'
  '  + policy.malware.block false|{"acme/bad":"^1.1"}|{"malware":{"block":false}}|mrepo||1.1.0'
  'summary names 1.1.0, document lists only 1.0.0|{"acme/stale":"^1.1"}|null|mrepo||'
  'an unparseable cooldown period|{"acme/lib":"^1.0"}|{"cooldown":{"period":"tomorrow"}}|||badconfig'
)

printf '%-52s %-11s %s\n' 'policy' 'composer' 'ppkg'
fails=0
recorded=()
for row in "${rows[@]}"; do
    IFS='|' read -r label req pol extra rowenv want <<<"$row"
    rm -rf "$work/chome" "$work/pcache" "$work/proj/composer.lock"

    # A `~` in the env column stands for a space: the value `1 hour` has one,
    # and an unquoted `env $ROWENV` would split it into a second command to run.
    # The array is never empty: bash 3.2, which is what macOS ships, treats
    # "${arr[@]}" on an empty array as an unbound variable under `set -u`.
    rowenv_arr=("PPKG_PARITY_ROW=1")
    [ -n "$rowenv" ] && rowenv_arr+=("${rowenv//\~/ }")

    REQ=$req POL=$pol EXTRA=$extra MREPO=$MREPO PORT=$port python3 - "$work/proj/composer.json" <<'PY'
import json, os, sys
path = sys.argv[1]
d = json.load(open(path))
d['require'] = json.loads(os.environ['REQ'])
cfg = d.setdefault('config', {})
cfg['secure-http'] = False
pol = json.loads(os.environ['POL'])
if pol is None:
    cfg.pop('policy', None)
else:
    cfg['policy'] = pol
main = {"type": "composer", "url": "http://127.0.0.1:%s" % os.environ['PORT']}
if os.environ['EXTRA'] == 'require-published-time':
    main['require-published-time'] = False
repos = [main]
if os.environ['EXTRA'] == 'mrepo':
    repos.append(json.loads(os.environ['MREPO']))
repos.append({"packagist.org": False})
d['repositories'] = repos
json.dump(d, open(path, 'w'), indent=4)
PY

    c=$(answer composer); p=$(answer ppkg)
    [ -z "$c" ] && c='(no answer)'
    [ -z "$p" ] && p='(no answer)'

    mark=''
    if [ -n "$want" ]; then
        if [ "$c" != "$want" ] || [ "$p" != "$want" ]; then
            mark="   <-- CHANGED, recorded $want for both"
            fails=$((fails + 1))
        fi
    elif [ "$c" != "$p" ]; then
        mark='   <-- DIFFERS'
        fails=$((fails + 1))
    fi
    printf '%-52s %-11s %s%s\n' "$label" "$c" "$p" "$mark"
    recorded+=("$(printf '%-52s %-11s %s' "$label" "$c" "$p")")
done

# The malware row must block because the filter list was READ, not because
# something else refused. The access log is the only place that can be checked:
# a tool that never requested the summary and still said "blocked" would pass
# the table and be wrong for a reason nobody would find.
asked=$(grep -c '/lists/summary.json' "$work/logs/m.log" 2>/dev/null || true)
echo
echo "requests for the malware filter summary: ${asked:-0} (expected 1 or more)"
[ "${asked:-0}" -ge 1 ] || fails=$((fails + 1))

cd "$here" || exit 2
if [ "$record" = 1 ]; then
    {
        echo "Recorded side-by-side: composer $(composer --version 2>/dev/null | awk '{print $3}') vs ppkg, $(date +%F)."
        echo "Regenerate with ./run.sh --record. Each row: the version each tool chose, or"
        echo "blocked (refused, naming config.policy), refused (a policy question it could"
        echo "not decide) or unresolved (refused for another reason)."
        echo
        printf '%-52s %-11s %s\n' 'policy' 'composer' 'ppkg'
        for r in "${recorded[@]}"; do echo "$r" | sed -E 's/ +$//'; done
        echo
        echo "requests for the malware filter summary: ${asked:-0}"
        cat <<'NOTE'

No row depends on an upstream advisory. The advisory, the abandonment flag, the
publication times and the one malware entry are all served by this fixture, so
no row can turn red because packagist withdrew something.

Three rows are recorded facts about composer that reading the code would get
wrong, and each is reproduced deliberately:

  * "advisories.block false (one filter, both lists)" — turning ADVISORY
    blocking off also turns ABANDONED blocking off, even with
    `policy.abandoned.block: true`. Composer runs both checks inside
    `SecurityAdvisoryPoolFilter`, which returns before the abandoned loop when
    `advisories->block` is false.
  * "require ^1.0" with an advisory against 1.1.0 SUCCEEDS at 1.0.0. The gate
    removes a version from the pool rather than failing the command, so the
    only visible sign is an older release than the newest published one.
  * "release has no published-time" REFUSES rather than falling back to the
    package-supplied `time`. The fallback happens only when the repository
    entry sets `"require-published-time": false`, and the failure then says the
    guarantee is weaker.

Composer uses `filter.summary-url` to NARROW the candidate set and then confirms
each hit against the package's own metadata document, and so does ppkg. The row
"summary names 1.1.0, document lists only 1.0.0" pins it: the summary names a
version whose document has no entry, and both tools install 1.1.0. Before the
document was read, ppkg refused that row, which was the conservative direction
but a false refusal. The "malware list names 1.1.0" row still blocks because
its document does confirm the version.

Not covered here, and not claimed: the `install` scope. `composer install`
installs a locked version with an active advisory against it, because the
advisory, abandoned and cooldown lists do not support that scope at all; that
is asserted as a unit test in src/policy.zig rather than here, because a
side-by-side would need a dist archive per package.
NOTE
    } > RECORDED.txt
    echo "RECORDED.txt rewritten."
fi

if [ "$fails" -gt 0 ]; then
    echo "FAIL: $fails disagreement(s)." >&2
    exit 1
fi
echo "OK: every row matches what was recorded."
