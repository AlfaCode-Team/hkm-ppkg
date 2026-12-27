#!/usr/bin/env bash
#
# R1 side-by-side for `outdated` (docs/COMPOSER-PARITY.md, P6): Composer's
# `outdated -f json` against ppkg's, over one project whose candidates come from
# a `composer` repository served by `php -S` on 127.0.0.1:8093. Packagist is
# switched off, so nothing here depends on the network.
#
# The installed tree is a REAL `composer install` from zip dists served by the
# same server, so Composer and ppkg read the same vendor/ and the same lock.
#
# Compared, per package, as jq-normalised JSON: the set of keys, and the values
# of name, version, latest, latest-status, direct-dependency, abandoned and
# cooldown-latest. The release-age, release-date and cooldown-available-in
# VALUES are time-relative and are compared for presence only.
#
#   ./run.sh              compare, exit non-zero on an unrecorded difference
#   ./run.sh --record     the same, and rewrite RECORDED.txt
#
# Needs composer, php, jq and python3, and a ppkg binary: $PPKG, else
# ../../../zig-out/bin/ppkg.
set -uo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ppkg=${PPKG:-$here/../../../zig-out/bin/ppkg}
record=0
[ "${1:-}" = "--record" ] && record=1

for tool in composer php jq python3; do
    command -v "$tool" >/dev/null || { echo "need $tool on PATH" >&2; exit 2; }
done
[ -x "$ppkg" ] || { echo "no ppkg binary at $ppkg — run 'zig build' first, or set \$PPKG" >&2; exit 2; }

port=8093
if curl -s -o /dev/null "http://127.0.0.1:$port/"; then
    echo "port $port is already serving something — refusing to compare against a stranger" >&2
    exit 2
fi

work=$(mktemp -d) || exit 2
set +m
trap 'kill ${pid:-0} 2>/dev/null; wait 2>/dev/null; rm -rf "$work"' EXIT
# HKM_PKG_CACHE too: ppkg caches the repository root document under
# $HOME/Library/Caches/hkm/pkg for an hour and COMPOSER_HOME does not move
# it, so without this a run answers from the PREVIOUS run's fixture.
export COMPOSER_HOME="$work/home" COMPOSER_CACHE_DIR="$work/home/cache"
export HKM_PKG_CACHE="$work/home/cache"
mkdir -p "$COMPOSER_HOME"

# The fixture: packages with release times relative to today, one release
# inside a seven-day cooldown, every version carrying published-time.
mkdir -p "$work/satis/dist" "$work/proj"
python3 - "$work" "$port" <<'PY'
import json, zipfile, datetime, sys, os
work, port = sys.argv[1], sys.argv[2]
now = datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0)
def t(days):
    return (now - datetime.timedelta(days=days)).isoformat()
def v(name, ver, norm, days, req=None):
    o = {"name": name, "version": ver, "version_normalized": norm, "time": t(days),
         "published-time": t(days), "type": "library",
         "dist": {"type": "zip", "url": f"http://127.0.0.1:{port}/dist/{name.replace('/', '-')}-{ver}.zip", "reference": "0" * 40}}
    if req: o["require"] = req
    return o
pk = {
  "acme/lib": [v("acme/lib","1.0.0","1.0.0.0",900), v("acme/lib","1.2.0","1.2.0.0",500,{"acme/transit":"^1.0"}),
               v("acme/lib","1.3.0","1.3.0.0",200), v("acme/lib","2.0.0","2.0.0.0",100),
               v("acme/lib","2.1.0-beta1","2.1.0.0-beta1",3), v("acme/lib","2.1.0","2.1.0.0",1)],
  "acme/tool": [v("acme/tool","1.0.0","1.0.0.0",900), v("acme/tool","1.0.1","1.0.1.0",400),
                v("acme/tool","1.1.0","1.1.0.0",150), v("acme/tool","1.1.1","1.1.1.0",2)],
  "acme/transit": [v("acme/transit","1.0.0","1.0.0.0",800), v("acme/transit","1.1.0","1.1.0.0",50)],
  "acme/devtool": [v("acme/devtool","1.0.0","1.0.0.0",700), v("acme/devtool","1.1.0","1.1.0.0",20)],
}
packages = {k: {x["version"]: x for x in vs} for k, vs in pk.items()}
for name, vers in packages.items():
    for ver in vers:
        fn = f"{work}/satis/dist/{name.replace('/', '-')}-{ver}.zip"
        with zipfile.ZipFile(fn, "w") as z:
            z.writestr(f"{name.split('/')[1]}/composer.json", json.dumps({"name": name, "version": ver}))
json.dump({"packages": packages}, open(f"{work}/satis/packages.json", "w"), indent=2)
json.dump({"name": "acme/app",
           "require": {"acme/lib": "1.2.0", "acme/tool": "1.0.1"},
           "require-dev": {"acme/devtool": "1.0.0"},
           "minimum-stability": "stable",
           "repositories": [{"type": "composer", "url": f"http://127.0.0.1:{port}"}, {"packagist.org": False}],
           "config": {"secure-http": False}},
          open(f"{work}/proj/composer.json", "w"), indent=4)
PY

( cd "$work/satis" && exec php -S 127.0.0.1:$port >/dev/null 2>"$work/php.log" ) & pid=$!
ready=0
for _ in $(seq 1 50); do
    body=$(curl -fsS "http://127.0.0.1:$port/packages.json" 2>/dev/null)
    case "$body" in *acme/devtool*) ready=1; break ;; esac
    sleep 0.1
done
[ "$ready" = 1 ] || { echo "the fixture server did not come up on $port" >&2; exit 2; }

cd "$work/proj" || exit 2
composer update --no-progress -q >"$work/update.log" 2>&1 || { echo "composer update failed; see $work/update.log" >&2; cat "$work/update.log" >&2; exit 2; }
composer install -q >/dev/null 2>&1 || { echo "composer install failed" >&2; exit 2; }

fails=0
rows=()
mark() { printf '%-54s %s\n' "$1" "$2"; rows+=("$(printf '%-54s %s' "$1" "$2")"); }
# A row where both tools must agree. $1 label, $2 composer, $3 ppkg.
check() {
    local m='ok'
    if [ -z "$2$3" ]; then m="EMPTY on both sides: nothing was compared"; fails=$((fails+1))
    elif [ "$2" != "$3" ]; then m="DIFFERS: composer=$2 ppkg=$3"; fails=$((fails+1)); fi
    mark "$1" "$m"
}
# A deliberate divergence, with both answers pinned. $1 label, $2 composer's
# recorded, $3 ppkg's recorded, $4 composer's got, $5 ppkg's got.
row() {
    local m
    if [ "$2" != "$4" ] || [ "$3" != "$5" ]; then
        m="CHANGED: composer=$4 ppkg=$5 (recorded composer=$2 ppkg=$3)"; fails=$((fails+1))
    else m="diverges as recorded: composer=$2 ppkg=$3"; fi
    mark "$1" "$m"
}

# The comparable projection: values that are stable, and key presence for the
# time-relative ones. Sorted by name so the order of the list is not compared.
project='[.installed // .locked // [] | sort_by(.name)[] |
  {name, version, latest, "latest-status", "direct-dependency", abandoned, "cooldown-latest",
   keys: (keys | sort)}]'
run_both() {       # $1 label, rest = flags. Prints the two projections, exit codes via globals.
    local label=$1; shift
    c_out=$( composer outdated -f json "$@" 2>/dev/null ); c_rc=$?
    p_out=$( "$ppkg" outdated -f json "$@" 2>/dev/null ); p_rc=$?
    c_json=$(printf '%s' "$c_out" | jq -S -c "$project" 2>/dev/null)
    p_json=$(printf '%s' "$p_out" | jq -S -c "$project" 2>/dev/null)
}

for flags in "" "-a" "-M" "-m" "-p" "-D" "--ignore acme/lib" "--no-dev" "--locked" "--all -D"; do
    # shellcheck disable=SC2086
    run_both "$flags" $flags
    check "outdated -f json ${flags:-(default)}: rows, keys, values" "$c_json" "$p_json"
    check "outdated -f json ${flags:-(default)}: exit status" "$c_rc" "$p_rc"
done

run_both strict --strict
check "outdated --strict: exit status" "$c_rc" "$p_rc"

run_both cool --cooldown-period "7 days"
check "outdated --cooldown-period '7 days': rows" "$c_json" "$p_json"
check "outdated --cooldown-period '7 days': exit status" "$c_rc" "$p_rc"
check "outdated --cooldown-period: cooldown keys present" "$(printf '%s' "$c_out" | jq -c '[.installed[] | has("cooldown-available-in")]' 2>/dev/null)" "$(printf '%s' "$p_out" | jq -c '[.installed[] | has("cooldown-available-in")]' 2>/dev/null)"

# `-A` was refused here until the show/outdated tranche; this recording was not
# re-made when it landed, so the row kept asserting a refusal the tool no longer
# makes. Both the exit status and the ORDER are compared now — the order is the
# whole point of the flag, and the other rows read an unsorted document.
c_rc=$( composer outdated -A >/dev/null 2>&1; echo $? )
p_rc=$( "$ppkg" outdated -A >/dev/null 2>&1; echo $? )
check "outdated -A (sort-by-age): exit status" "$c_rc" "$p_rc"
# The names in the order each tool printed them: `usort` on the INSTALLED
# release's date, ascending, with an undated release first (PHP's `<=>` puts
# null below any DateTimeInterface).
c_out=$( composer outdated -A -f json 2>/dev/null )
p_out=$( "$ppkg" outdated -A -f json 2>/dev/null )
check "outdated -A: the order itself" \
    "$(printf '%s' "$c_out" | jq -c '[.installed[].name]' 2>/dev/null)" \
    "$(printf '%s' "$p_out" | jq -c '[.installed[].name]' 2>/dev/null)"

# An unrecorded, refused-then-run pair: two filters at once.
c_rc=$( composer outdated -M -m >/dev/null 2>&1; echo $? )
p_rc=$( "$ppkg" outdated -M -m >/dev/null 2>&1; echo $? )
check "outdated -M -m: exit status" "$c_rc" "$p_rc"

if [ "$record" = 1 ]; then
    {
        echo "Recorded side-by-side: composer $(composer --version 2>/dev/null | awk '{print $3}') vs ppkg, $(date +%F)."
        echo "Regenerate with ./run.sh --record."
        echo
        echo "A fixture server on 127.0.0.1:$port, a real composer install from zip dists."
        echo
        for r in "${rows[@]}"; do echo "$r"; done
    } > "$here/RECORDED.txt"
    echo "RECORDED.txt rewritten."
fi

if [ "$fails" -gt 0 ]; then echo "FAIL: $fails difference(s) not recorded." >&2; exit 1; fi
echo "OK: every difference is recorded, and every agreement holds."
