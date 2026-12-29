#!/usr/bin/env bash
#
# R1 side-by-side for OFFLINE MODE — `COMPOSER_DISABLE_NETWORK`.
#
# The fixture is a local `composer` repository served by `php -S`, and THE
# SERVER STAYS UP for every row. That is the point of the design: a refusal
# here cannot be a reachability failure, because the repository is answering
# throughout. Whatever a row refuses, it refuses because of the variable.
#
# What the rows pin, in groups:
#
#   truthiness   The variable is read with PHP's `(bool)` cast of a STRING —
#                `(bool) Platform::getEnv(...)`, and NOT the neighbouring
#                `Platform::getBoolEnv()`, which would have refused anything
#                but `0` and `1`. So exactly `""` and the single character
#                `"0"` are off and EVERY other spelling is on, including
#                `false`, `no`, `off` and `00`. Eleven spellings, both tools.
#                This is the trap in the whole feature: somebody who writes
#                `COMPOSER_DISABLE_NETWORK=false` gets offline mode.
#
#   cold/warm    With nothing cached, both tools refuse. With the metadata
#                cached, both resolve and both write the SAME locked version;
#                with the dist cached as well, both install it. Offline mode
#                stops requests, not work, and the two halves of that are
#                separate rows because they are separate caches.
#
#   ordering     A plain-HTTP repository with `secure-http` ON, offline: both
#                tools must blame the NETWORK and not the URL. Composer's
#                disabled branch returns from `HttpDownloader::startJob`
#                before `CurlDownloader` ever applies the plain-HTTP rule, so
#                "your configuration does not allow connections to ..." is the
#                wrong answer and sends a reader to edit a URL that is fine.
#
#   poisoning    THE ROW THAT MATTERS MOST. A refused request is not an
#                absence. Each tool caches "this repository has no such
#                document" as a marker with the same lifetime as a hit, so a
#                refusal recorded as a miss would answer "no such package" for
#                the next hour — including to runs made with the network back
#                on. The row refuses offline and then IMMEDIATELY resolves
#                online against the same cache directory; a tool that recorded
#                the refusal fails the second half.
#
#   mirror       `COMPOSER_DISABLE_NETWORK=prime` is the one value Composer
#                treats specially, and only in `Git::syncMirror`:
#                `(bool) $v && $v !== 'prime'`. Three rows over a `git://`
#                repository served by a local `git daemon` — unset, `1` and
#                `prime` — because reading that condition is not the same as
#                knowing it fires: measured, `1` aborts the sync and `prime`
#                resolves exactly as unset does. SKIPPED, not failed, where a
#                daemon cannot be started.
#
# A `path` repository would make a poor fixture for any of this: it issues no
# request at all, so offline mode is invisible against one.
#
#   ./run.sh              compare, print a table, exit non-zero on a difference
#   ./run.sh --record     the same, and rewrite RECORDED.txt
#
# Needs `composer`, `php`, `git`, `curl` and `python3` on PATH, and a ppkg
# binary: $PPKG, else ../../../zig-out/bin/ppkg.
set -uo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ppkg=${PPKG:-$here/../../../zig-out/bin/ppkg}
record=0
[ "${1:-}" = "--record" ] && record=1

for t in composer php git curl python3; do
    command -v "$t" >/dev/null || { echo "need $t on PATH" >&2; exit 2; }
done
[ -x "$ppkg" ] || { echo "no ppkg binary at $ppkg — run 'zig build' first, or set \$PPKG" >&2; exit 2; }

port=8142
gport=9419

work=$(mktemp -d) || exit 2
set +m   # so the servers' SIGTERM at exit is not announced
trap 'kill ${pid_r:-0} ${pid_g:-0} 2>/dev/null; wait 2>/dev/null; rm -rf "$work"' EXIT

python3 -I "$here/make-fixture.py" "$work" "$port" > /dev/null || exit 2
mkdir -p "$work/logs"

# `exec`, so $! is php's own pid: killing the subshell instead leaves the
# server listening after this script exits, and the NEXT run then talks to a
# server whose document root has been deleted — reading every 404 as an
# authoritative "no such package".
( cd "$work/repo" && exec php -S 127.0.0.1:$port "$here/router.php" >/dev/null 2>"$work/logs/r.log" ) & pid_r=$!

ready=0
for _ in $(seq 1 50); do
    case "$(curl -fsS "http://127.0.0.1:$port/packages.json" 2>/dev/null)" in
        *metadata-url*) ready=1 ;;
    esac
    [ "$ready" = 1 ] && break
    sleep 0.1
done
if [ "$ready" != 1 ]; then
    echo "port $port is not serving this fixture — something else is listening on it" >&2
    exit 2
fi

fails=0
skips=0
rows=()
check() {                    # $1 = what, $2 = verdict
    printf '%-46s %s\n' "$1" "$2"
    rows+=("$(printf '%-46s %s' "$1" "$2")")
    case "$2" in ok*|SKIP*) ;; *) fails=$((fails + 1)) ;; esac
}

# ── one project, per tool, per row ────────────────────────────────────────────

# $1 = destination, $2 = repository url, $3 = the project's `config` block as
# JSON. It defaults to `{"secure-http":false}`, which every row needs except
# the one row that is ABOUT `secure-http`: Composer's SECOND plain-HTTP rule,
# `Config::prohibitUrlByConfig`, gates a repository url and — unlike the
# downloader's rule — has no loopback exemption at all, so `composer update`
# against `http://127.0.0.1:<port>` is refused before any request is made.
# Pass an empty string to write no `config` block at all, which is how the one
# row that is about `secure-http` keeps the default in force.
project() {
    local dest=$1 url=$2 extra=${3-'{"secure-http":false}'}
    mkdir -p "$dest"
    REPO_URL="$url" EXTRA="$extra" php -r '
        $root = [
            "name" => "acme/app",
            "require" => ["acme/lib" => "^1.0"],
            "repositories" => [
                ["type" => getenv("REPO_URL") === "" ? "composer" : (str_starts_with(getenv("REPO_URL"), "git://") ? "vcs" : "composer"),
                 "url"  => getenv("REPO_URL")],
                ["packagist.org" => false],
            ],
        ];
        $extra = getenv("EXTRA");
        if ($extra !== "" && $extra !== false) {
            $root["config"] = json_decode($extra, true);
        }
        file_put_contents($argv[1], json_encode($root, JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES) . "\n");
    ' "$dest/composer.json"
}

# Run one tool in one project with one value of the variable.
#   $1 = tool (composer|ppkg)  $2 = project dir  $3 = cache home
#   $4 = value, or the literal UNSET          $5.. = the command
# Prints the exit status on the first line and the combined output after it.
invoke() {
    local tool=$1 dir=$2 home=$3 value=$4; shift 4
    local -a envv=( "COMPOSER_HOME=$home" "HKM_PKG_CACHE=$home/hkm-cache" )
    # ppkg's own cache lives under $HOME rather than $COMPOSER_HOME, so a row
    # that moved only COMPOSER_HOME would answer from the LAST row's cache.
    [ "$value" = UNSET ] || envv+=( "COMPOSER_DISABLE_NETWORK=$value" )
    local out status
    if [ "$tool" = composer ]; then
        out=$( cd "$dir" && env "${envv[@]}" composer "$@" --no-interaction --no-progress 2>&1 ); status=$?
    else
        out=$( cd "$dir" && env "${envv[@]}" "$ppkg" "$@" 2>&1 ); status=$?
    fi
    printf '%s\n%s' "$status" "$out"
}

status_of() { printf '%s' "$1" | head -1; }
body_of()   { printf '%s' "$1" | tail -n +2; }

# What a refusal BLAMES, reduced to one word. Both tools write their own
# sentences — this suite is not a byte comparison of prose — so the claim each
# row makes is about the CAUSE each tool named, which is the part a reader
# acts on.
blame() {
    local body=$1
    if printf '%s' "$body" | grep -qiE "network disabled|network is disabled|COMPOSER_DISABLE_NETWORK"; then
        printf 'offline'
    elif printf '%s' "$body" | grep -qiE "secure-http|does not allow connections|plain HTTP"; then
        printf 'insecure-url'
    elif printf '%s' "$body" | grep -qiE "could not be fully loaded|could not be reached|curl error|Connection refused"; then
        printf 'unreachable'
    else
        printf 'none'
    fi
}

locked_version() {
    php -r '
        $f = $argv[1] . "/composer.lock";
        if (!is_file($f)) { echo "(no lock)"; return; }
        $l = json_decode(file_get_contents($f), true);
        echo $l["packages"][0]["version"] ?? "(absent)";
    ' "$1"
}

ok_or_not() { [ "$1" = 0 ] && printf 'ok' || printf 'refused'; }

# ── 1. truthiness ─────────────────────────────────────────────────────────────
#
# Server up, cache cold. "ok" means the tool resolved — which, against a
# repository that is answering, is what being online looks like. "refused"
# means offline mode was in force.

for spelling in 1 0 EMPTY false no off 00 0.0 SPACE prime yes; do
    case "$spelling" in
        EMPTY) value="" ;;
        SPACE) value=" " ;;
        *)     value="$spelling" ;;
    esac

    cv=""; pv=""
    for tool in composer ppkg; do
        d="$work/truth-$spelling-$tool"
        project "$d" "http://127.0.0.1:$port"
        r=$(invoke "$tool" "$d" "$d/home" "$value" update --no-install --no-scripts)
        v=$(ok_or_not "$(status_of "$r")")
        [ "$tool" = composer ] && cv=$v || pv=$v
    done

    if [ "$cv" = "$pv" ]; then
        check "truthy: COMPOSER_DISABLE_NETWORK='$spelling'" "ok  $cv"
    else
        check "truthy: COMPOSER_DISABLE_NETWORK='$spelling'" "DIFFERS"
        printf '  composer: %s\n  ppkg    : %s\n' "$cv" "$pv"
    fi
done

# ── 2. cold, warm metadata, warm dist ─────────────────────────────────────────

cv=""; pv=""
for tool in composer ppkg; do
    d="$work/cold-$tool"
    project "$d" "http://127.0.0.1:$port"
    r=$(invoke "$tool" "$d" "$d/home" 1 update --no-install --no-scripts)
    v="$(ok_or_not "$(status_of "$r")")/$(blame "$(body_of "$r")")"
    [ "$tool" = composer ] && cv=$v || pv=$v
done
if [ "$cv" = "$pv" ]; then check "update, cold cache, offline" "ok  $cv"
else check "update, cold cache, offline" "DIFFERS"; printf '  composer: %s\n  ppkg    : %s\n' "$cv" "$pv"; fi

# Warm each tool's own cache with an ONLINE run, then throw the lock away and
# resolve again offline. The warm run is not itself a row — it is the setup —
# so only the offline half is compared.
cv=""; pv=""
for tool in composer ppkg; do
    d="$work/warm-$tool"
    project "$d" "http://127.0.0.1:$port"
    invoke "$tool" "$d" "$d/home" UNSET update --no-install --no-scripts > /dev/null
    rm -f "$d/composer.lock"
    r=$(invoke "$tool" "$d" "$d/home" 1 update --no-install --no-scripts)
    v="$(ok_or_not "$(status_of "$r")")/$(locked_version "$d")"
    [ "$tool" = composer ] && cv=$v || pv=$v
done
if [ "$cv" = "$pv" ]; then check "update, warm metadata, offline" "ok  $cv"
else check "update, warm metadata, offline" "DIFFERS"; printf '  composer: %s\n  ppkg    : %s\n' "$cv" "$pv"; fi

# The same again with every cached file aged past any freshness window the tool
# keeps. The two tools reach the same answer by DIFFERENT mechanisms and this
# row is where that shows: Composer re-requests with `If-Modified-Since` and
# the disabled branch hands it a synthetic 304, while ppkg's cache is a TTL and
# an expired entry sends it to the transport, which refuses — so it falls back
# to the stale copy and says it did. What must match is the outcome: both
# resolve, and both lock the same version. A tool that failed here would be one
# whose offline mode works only inside its own cache window, which is not
# offline mode.
cv=""; pv=""
for tool in composer ppkg; do
    d="$work/aged-$tool"
    project "$d" "http://127.0.0.1:$port"
    invoke "$tool" "$d" "$d/home" UNSET update --no-install --no-scripts > /dev/null
    rm -f "$d/composer.lock"
    find "$d/home" -type f -exec touch -t 202001010000 {} + 2>/dev/null
    r=$(invoke "$tool" "$d" "$d/home" 1 update --no-install --no-scripts)
    v="$(ok_or_not "$(status_of "$r")")/$(locked_version "$d")"
    [ "$tool" = composer ] && cv=$v || pv=$v
done
if [ "$cv" = "$pv" ]; then check "update, AGED metadata cache, offline" "ok  $cv"
else check "update, AGED metadata cache, offline" "DIFFERS"; printf '  composer: %s\n  ppkg    : %s\n' "$cv" "$pv"; fi

# Install from a lock, with the dist cached and without it. Two rows, because
# they are two different caches and a tool can have one warm and the other
# cold — which is exactly the state a `--no-install` update leaves behind.
cv=""; pv=""
for tool in composer ppkg; do
    d="$work/instwarm-$tool"
    project "$d" "http://127.0.0.1:$port"
    invoke "$tool" "$d" "$d/home" UNSET update --no-scripts > /dev/null
    rm -rf "$d/vendor"
    r=$(invoke "$tool" "$d" "$d/home" 1 install --no-scripts)
    placed=no; [ -f "$d/vendor/acme/lib/src/Thing.php" ] && placed=yes
    v="$(ok_or_not "$(status_of "$r")")/placed=$placed"
    [ "$tool" = composer ] && cv=$v || pv=$v
done
if [ "$cv" = "$pv" ]; then check "install, warm dist cache, offline" "ok  $cv"
else check "install, warm dist cache, offline" "DIFFERS"; printf '  composer: %s\n  ppkg    : %s\n' "$cv" "$pv"; fi

cv=""; pv=""
for tool in composer ppkg; do
    d="$work/instcold-$tool"
    project "$d" "http://127.0.0.1:$port"
    # Resolve online WITHOUT installing, so the lock exists and the metadata is
    # cached but the dist never was.
    invoke "$tool" "$d" "$d/home" UNSET update --no-install --no-scripts > /dev/null
    r=$(invoke "$tool" "$d" "$d/home" 1 install --no-scripts)
    placed=no; [ -f "$d/vendor/acme/lib/src/Thing.php" ] && placed=yes
    v="$(ok_or_not "$(status_of "$r")")/placed=$placed/$(blame "$(body_of "$r")")"
    [ "$tool" = composer ] && cv=$v || pv=$v
done
if [ "$cv" = "$pv" ]; then check "install, cold dist cache, offline" "ok  $cv"
else check "install, cold dist cache, offline" "DIFFERS"; printf '  composer: %s\n  ppkg    : %s\n' "$cv" "$pv"; fi

# ── 3. offline outranks secure-http ───────────────────────────────────────────

cv=""; pv=""
for tool in composer ppkg; do
    d="$work/secure-$tool"
    # A plain-HTTP host that is NOT loopback: both tools exempt 127.0.0.1 from
    # `secure-http`, so a loopback url could not raise the question.
    project "$d" "http://offline-parity.invalid" ''
    r=$(invoke "$tool" "$d" "$d/home" 1 update --no-install --no-scripts)
    v="$(ok_or_not "$(status_of "$r")")/$(blame "$(body_of "$r")")"
    [ "$tool" = composer ] && cv=$v || pv=$v
done
if [ "$cv" = "$pv" ]; then check "plain HTTP + secure-http on, offline" "ok  $cv"
else check "plain HTTP + secure-http on, offline" "DIFFERS"; printf '  composer: %s\n  ppkg    : %s\n' "$cv" "$pv"; fi

# ── 4. a refusal is not an absence ────────────────────────────────────────────

cv=""; pv=""
for tool in composer ppkg; do
    d="$work/poison-$tool"
    project "$d" "http://127.0.0.1:$port"
    first=$(invoke "$tool" "$d" "$d/home" 1 update --no-install --no-scripts)
    rm -f "$d/composer.lock"
    # Same cache directory, network back on, no waiting: if the refusal above
    # was written to the cache as "no such document", this still fails.
    second=$(invoke "$tool" "$d" "$d/home" UNSET update --no-install --no-scripts)
    v="offline=$(ok_or_not "$(status_of "$first")")/then-online=$(ok_or_not "$(status_of "$second")")/$(locked_version "$d")"
    [ "$tool" = composer ] && cv=$v || pv=$v
done
if [ "$cv" = "$pv" ]; then check "a refused request is not cached as absent" "ok  $cv"
else check "a refused request is not cached as absent" "DIFFERS"; printf '  composer: %s\n  ppkg    : %s\n' "$cv" "$pv"; fi

# ── 5. the git mirror, and `prime` ────────────────────────────────────────────

mkdir -p "$work/src-repo"
cat > "$work/src-repo/composer.json" <<'J'
{
    "name": "acme/lib",
    "autoload": { "psr-4": { "Acme\\Lib\\": "src/" } }
}
J
mkdir -p "$work/src-repo/src"
printf '<?php\n\nnamespace Acme\\Lib;\n\nfinal class Thing\n{\n}\n' > "$work/src-repo/src/Thing.php"
gq() { git -c user.email=parity@example.com -c user.name=parity "$@" >/dev/null 2>&1; }
gq -C "$work/src-repo" init -q -b main
gq -C "$work/src-repo" add -A
gq -C "$work/src-repo" commit -qm init
gq -C "$work/src-repo" tag v1.0.0

mkdir -p "$work/bare"
gq clone --bare -q "$work/src-repo" "$work/bare/src-repo.git"
touch "$work/bare/src-repo.git/git-daemon-export-ok"
( exec git daemon --reuseaddr --base-path="$work/bare" --export-all --port=$gport "$work/bare" \
    >/dev/null 2>"$work/logs/g.log" ) & pid_g=$!

daemon_up=0
for _ in $(seq 1 50); do
    if git ls-remote "git://127.0.0.1:$gport/src-repo.git" >/dev/null 2>&1; then daemon_up=1; break; fi
    sleep 0.1
done

if [ "$daemon_up" != 1 ]; then
    # Skipped rather than failed: `git daemon` is not present in every minimal
    # container, and an absent daemon is a fact about the machine and not
    # about either tool. It is still PRINTED, so a run that silently stopped
    # covering `prime` cannot look like a run that covered it.
    for v in UNSET 1 prime; do
        check "git mirror: COMPOSER_DISABLE_NETWORK=$v" "SKIP  no git daemon on $gport"
        skips=$((skips + 1))
    done
else
    for v in UNSET 1 prime; do
        cv=""; pv=""
        for tool in composer ppkg; do
            d="$work/mirror-$v-$tool"
            # `git://` is not HTTP, and `secure-http` forbids it outright in
            # BOTH tools — `Config::prohibitUrlByConfig`, which is the stricter
            # of the two rules and has no loopback exemption. Turned off here
            # so the row is about the mirror and not about that.
            project "$d" "git://127.0.0.1:$gport/src-repo.git" '{"secure-http":false}'
            r=$(invoke "$tool" "$d" "$d/home" "$v" update --no-install --no-scripts)
            value="$(ok_or_not "$(status_of "$r")")/$(locked_version "$d")"
            [ "$tool" = composer ] && cv=$value || pv=$value
        done
        if [ "$cv" = "$pv" ]; then check "git mirror: COMPOSER_DISABLE_NETWORK=$v" "ok  $cv"
        else check "git mirror: COMPOSER_DISABLE_NETWORK=$v" "DIFFERS"; printf '  composer: %s\n  ppkg    : %s\n' "$cv" "$pv"; fi
    done
fi

# ── the record ────────────────────────────────────────────────────────────────

if [ "$record" = 1 ]; then
    printf '%s\n' "${rows[@]}" > "$here/RECORDED.txt"
    echo "recorded $here/RECORDED.txt"
elif [ -f "$here/RECORDED.txt" ]; then
    if ! printf '%s\n' "${rows[@]}" | diff -u "$here/RECORDED.txt" - ; then
        echo "output differs from RECORDED.txt" >&2
        fails=$((fails + 1))
    fi
fi

[ "$skips" = 0 ] || echo "$skips row(s) skipped" >&2
[ "$fails" = 0 ] || { echo "$fails difference(s)" >&2; exit 1; }
echo "no differences"
