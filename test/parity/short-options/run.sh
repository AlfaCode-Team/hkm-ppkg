#!/usr/bin/env bash
#
# R1 side-by-side for CLUSTERED SHORT OPTIONS — `show -lM`, `-fjson`, `-of json`
# (docs/COMPOSER-PARITY.md, P6).
#
# Symfony resolves a cluster against the command's own definition, so the rule
# is per command and cannot be checked once for the tool. Transcribed from
# `vendor/symfony/console/Input/ArgvInput.php` (2.11.4), `parseShortOption` and
# `parseShortOptionSet`:
#
#   * letters are looked up left to right;
#   * the first letter that TAKES A VALUE stops the walk and swallows the rest
#     of the string — and when it is last, the next argument is its value;
#   * a letter the definition does not carry is refused by name.
#
# Three kinds of row, because three different things are being claimed:
#
#   same      — Composer and ppkg print the same bytes for the same argv. Only
#               for the commands whose output already agrees; most of this
#               tool's output is framed differently by design, which would
#               drown the claim this suite exists to make.
#   both      — the clustered spelling and the separated spelling mean the same
#               thing, asserted on BOTH tools. Composer's half proves the pair
#               really is equivalent; ppkg's half is the parity claim, and it
#               holds whatever either tool's house style does to the output.
#   pinned    — a recorded divergence, with both answers written into the row,
#               so it fails when either CHANGES and not merely because they
#               differ.
#
# Usage: run.sh [--record]

set -u
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ppkg=${PPKG:-$here/../../../zig-out/bin/ppkg}
record=0
[ "${1:-}" = "--record" ] && record=1

for tool in composer php python3; do
    command -v "$tool" >/dev/null || { echo "need $tool on PATH" >&2; exit 2; }
done
[ -x "$ppkg" ] || { echo "no ppkg binary at $ppkg — run 'zig build' first, or set \$PPKG" >&2; exit 2; }

port=8098
if curl -s -o /dev/null "http://127.0.0.1:$port/"; then
    echo "port $port is already serving something — refusing to compare against a stranger" >&2
    exit 2
fi

work=$(mktemp -d) || exit 2
set +m
trap 'kill ${pid:-0} 2>/dev/null; wait 2>/dev/null; rm -rf "$work"' EXIT
# HKM_PKG_CACHE as well as COMPOSER_CACHE_DIR: ppkg's cache lives under $HOME
# and COMPOSER_HOME does not move it, so without this a `-l` row answers from
# the previous run's fixture.
export COMPOSER_HOME="$work/home" COMPOSER_CACHE_DIR="$work/home/cache"
export HKM_PKG_CACHE="$work/home/cache"
export COMPOSER_ROOT_VERSION=1.0.0
export COLUMNS=1000
mkdir -p "$COMPOSER_HOME" "$work/satis/dist" "$work/proj"

python3 - "$work" "$port" <<'PY'
import json, zipfile, sys
work, port = sys.argv[1], sys.argv[2]

def pkg(name, ver, **extra):
    o = {"name": name, "version": ver, "version_normalized": ver + ".0",
         "time": "2024-09-11T07:18:45+00:00", "type": "library",
         "license": ["MIT"], "description": "a fixture package",
         "dist": {"type": "zip", "reference": "f" * 40,
                  "url": f"http://127.0.0.1:{port}/dist/{name.replace('/', '-')}-{ver}.zip"},
         "source": {"type": "git", "url": f"https://example.invalid/{name}.git",
                    "reference": "f" * 40}}
    o.update(extra)
    return o

# acme/old is installed behind its newest release, which is what gives `-l`,
# `-o`, `-M` and `-m` something to differ about.
rows = [pkg("acme/one", "1.0.0", suggest={"acme/extra": "for the extra thing"}),
        pkg("acme/old", "1.0.0"), pkg("acme/old", "2.0.0")]
packages = {}
for p in rows:
    packages.setdefault(p["name"], {})[p["version"]] = p
for name, vers in packages.items():
    for ver in vers:
        fn = f"{work}/satis/dist/{name.replace('/', '-')}-{ver}.zip"
        with zipfile.ZipFile(fn, "w") as z:
            z.writestr("composer.json", json.dumps({"name": name, "version": ver}))
json.dump({"packages": packages}, open(f"{work}/satis/packages.json", "w"), indent=2)
json.dump({"name": "acme/app", "description": "the fixture root", "license": "MIT",
           "require": {"acme/one": "^1.0", "acme/old": "1.0.0"},
           "scripts": {"hello": "echo hello"},
           "repositories": [{"type": "composer", "url": f"http://127.0.0.1:{port}"},
                            {"packagist.org": False}],
           "config": {"secure-http": False}},
          open(f"{work}/proj/composer.json", "w"), indent=4)
PY

( cd "$work/satis" && exec php -S 127.0.0.1:$port >/dev/null 2>"$work/php.log" ) & pid=$!
ready=0
for _ in $(seq 1 50); do
    body=$(curl -fsS "http://127.0.0.1:$port/packages.json" 2>/dev/null)
    case "$body" in *acme/old*) ready=1; break ;; esac
    sleep 0.1
done
[ "$ready" = 1 ] || { echo "the fixture server did not come up on $port" >&2; exit 2; }

cd "$work/proj" || exit 2
composer update --no-progress -q >"$work/update.log" 2>&1 || {
    echo "composer update failed; see $work/update.log" >&2; cat "$work/update.log" >&2; exit 2; }

fails=0
rows=()
mark() { printf '%-54s %s\n' "$1" "$2"; rows+=("$(printf '%-54s %s' "$1" "$2")"); }

# The footer carries the elapsed time, which differs between two runs of the
# same argv and is not what any row here is about.
norm() { sed -E 's/[0-9]+(\.[0-9]+)?(ms|µs|s)/TIME/g'; }

# Both tools, same argv, same bytes on stdout and the same exit status.
same() {
    local label="$1"; shift
    local co po ce pe m='ok'
    co=$( composer "$@" 2>/dev/null ); ce=$?
    po=$( "$ppkg" "$@" 2>/dev/null ); pe=$?
    if [ "$ce" != "$pe" ]; then
        m="DIFFERS: exit composer=$ce ppkg=$pe"; fails=$((fails+1))
    elif [ "$co" != "$po" ]; then
        m="DIFFERS: stdout"; fails=$((fails+1))
        diff <(printf '%s\n' "$co") <(printf '%s\n' "$po") >&2
    fi
    mark "$label" "$m"
}

# The clustered spelling and the separated spelling are the same request —
# asserted on Composer first, so the pair is known to be equivalent there, and
# then on ppkg, which is the parity claim. stderr is included: a refusal is an
# answer, and two spellings of one request must be refused alike.
both() {
    local label="$1" clustered="$2" separated="$3"
    local m='ok' ca cb cx cy pa pb px py
    ca=$( eval composer $clustered 2>&1 | norm ); cx=${PIPESTATUS[0]}
    cb=$( eval composer $separated 2>&1 | norm ); cy=${PIPESTATUS[0]}
    pa=$( eval "\"$ppkg\"" $clustered 2>&1 | norm ); px=${PIPESTATUS[0]}
    pb=$( eval "\"$ppkg\"" $separated 2>&1 | norm ); py=${PIPESTATUS[0]}
    if [ "$ca" != "$cb" ] || [ "$cx" != "$cy" ]; then
        m="NOT EQUIVALENT IN COMPOSER: the row's premise is wrong (exit $cx/$cy)"
        fails=$((fails+1))
        diff <(printf '%s\n' "$ca") <(printf '%s\n' "$cb") >&2
    elif [ "$px" != "$py" ]; then
        m="DIFFERS: ppkg exit clustered=$px separated=$py"; fails=$((fails+1))
    elif [ "$pa" != "$pb" ]; then
        m="DIFFERS: ppkg stdout+stderr"; fails=$((fails+1))
        diff <(printf '%s\n' "$pa") <(printf '%s\n' "$pb") >&2
    fi
    mark "$label" "$m"
}

# A recorded divergence: both answers are pinned, so the row fails when either
# CHANGES. `$2` and `$3` are what each tool is recorded as exiting with.
pinned() {
    local label="$1" want_c="$2" want_p="$3"; shift 3
    local ce pe m
    composer "$@" >/dev/null 2>"$work/ce"; ce=$?
    "$ppkg" "$@" >/dev/null 2>"$work/pe"; pe=$?
    if [ "$ce" != "$want_c" ] || [ "$pe" != "$want_p" ]; then
        m="CHANGED: exit composer=$ce ppkg=$pe (recorded $want_c/$want_p)"; fails=$((fails+1))
    elif ! grep -q -- "-z" "$work/pe"; then
        m="CHANGED: ppkg no longer names the letter"; fails=$((fails+1))
        cat "$work/pe" >&2
    else
        m="diverges as recorded: exit $ce vs $pe, both name -z"
    fi
    mark "$label" "$m"
}

echo "== the same bytes from both, for the commands whose output already agrees"
same "-Nl: two booleans"                    show -Nl
same "-NP: two booleans"                    show -NP
same "-lN: the same pair, other way round"  show -lN
same "-tN over one package"                 show -tN acme/old
same "-fjson: the value is attached"        show -fjson
same "-ofjson: a boolean, then the value"   show -ofjson
same "-of json: value-taker last"           show -of json
same "-nN: a global clustered with a local" show -nN
same "-Nq: q later in the run is inert"      show -Nq
same "-Nh: h later in the run is inert"      show -Nh
same "-vvN: the v run stays one token"       show -vvN
same "-N -- -zz: nothing after -- expands"  show -N -- -zz

echo
echo "== one request, two spellings — on both tools"
both "show -lM"             "show -lM"                  "show -l -M"
both "show -lm"             "show -lm"                  "show -l -m"
both "show -Dl"             "show -Dl"                  "show -D -l"
both "show -il"             "show -il"                  "show -i -l"
both "show -lA"             "show -lA"                  "show -l -A"
both "show -pN"             "show -pN"                  "show -p -N"
both "outdated -DM"         "outdated -DM"              "outdated -D -M"
both "outdated -aM"         "outdated -aM"              "outdated -a -M"
both "outdated -Df json"    "outdated -Df json"         "outdated -D -f json"
both "depends -rt"          "depends -rt acme/one"      "depends -r -t acme/one"
both "prohibits -rt"        "prohibits -rt acme/one 1"  "prohibits -r -t acme/one 1"
both "licenses -fjson"      "licenses -fjson"           "licenses -f json"
both "fund -fjson"          "fund -fjson"               "fund -f json"
both "audit -Df json"       "audit -Df json"            "audit -D -f json"
both "suggests -a"          "suggests -a"               "suggests --all"
both "validate -A"          "validate -A"               "validate --with-dependencies"
both "bump -DR"            "bump -DR --dry-run"        "bump -D -R --dry-run"
both "config -lj"           "config -lj"                "config -l -j"
both "install -oa"          "install -oa --dry-run"     "install -o -a --dry-run"
both "update -mW"           "update -mW --dry-run"      "update -m -W --dry-run"
both "update -oam"          "update -oam --dry-run"     "update -o -a -m --dry-run"
both "dump-autoload -ao"    "dump-autoload -ao"         "dump-autoload -a -o"
both "require -wW"          "require -wW --dry-run acme/one" "require -w -W --dry-run acme/one"
both "remove -wW"           "remove -wW --dry-run acme/one"  "remove -w -W --dry-run acme/one"

echo
echo "== the cluster standing BEFORE the command word"
# `-no show` is `-n -o show`, whose answer is the outdated listing — framed
# differently by each tool, so the claim is the equivalence of the spellings.
both "-no show"            "-no show"                  "-n -o show"
both "-nq show"            "-nq show"                  "-n show"
same "-n -q show, for comparison"           -n -q show
same "-nq show is not quiet"                -nq show -N

echo
echo "== what a cluster must NOT swallow"
# `-vv` and `-vvv` are read off the raw tokens by both tools, so they are not
# expanded into repeated `-v`; `-d` takes a value even when clustered.
same "-vv is not a cluster of two -v"       show -vv -N
same "-vvv likewise"                        show -vvv -N
both "-dDIR: a global takes its value"      "-d . show -N"              "--working-dir=. show -N"

echo
echo "== the two declared divergences a cluster runs into"
# `-q` is the first letter, so BOTH tools go quiet — and ppkg then prints its
# name-only output anyway, because `-q` silences its frame and not its
# machine-readable writers. Measured on `show -q -N` too: this is `-q`, not the
# cluster. Pinned until that is fixed.
quiet_row() {
    local label="$1"; shift
    local co po m
    co=$( composer "$@" 2>/dev/null | wc -l | tr -d ' ' )
    po=$( "$ppkg" "$@" 2>/dev/null | wc -l | tr -d ' ' )
    if [ "$co" != "0" ] || [ "$po" = "0" ]; then
        m="CHANGED: composer printed $co lines, ppkg $po (recorded 0 and non-zero)"
        fails=$((fails+1))
    else
        m="diverges as recorded: composer silent, ppkg prints $po line(s)"
    fi
    mark "$label" "$m"
}
quiet_row "-qN: -q reaches ppkg's frame only"   show -qN
quiet_row "-q -N: the same, unclustered"        show -q -N

echo
echo "== the refusal: a letter the command does not carry"
pinned "-zz names the letter, not the token" 1 2 show -zz
pinned "-Nz: the FIRST unknown letter"       1 2 show -Nz
pinned "-lz after a real letter"             1 2 show -lz

printf '\n'
if [ "$record" = 1 ]; then
    printf '%s\n' "${rows[@]}" > "$here/RECORDED.txt"
    echo "recorded $(printf '%s\n' "${rows[@]}" | wc -l | tr -d ' ') rows to RECORDED.txt"
    exit 0
fi

if [ ! -f "$here/RECORDED.txt" ]; then
    echo "no RECORDED.txt — run with --record once, and read what it recorded" >&2
    exit 2
fi
if ! diff -u "$here/RECORDED.txt" <(printf '%s\n' "${rows[@]}"); then
    echo "DIFFERS FROM RECORDED.txt" >&2
    exit 1
fi
echo "rows=${#rows[@]} unrecorded-differences=$fails"
[ "$fails" = 0 ] || exit 1
echo "OK: every clustered spelling means what the separated one does."
