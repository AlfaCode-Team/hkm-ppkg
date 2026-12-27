#!/usr/bin/env bash
#
# R1 side-by-side for `show <package>` — the single-package DETAIL view
# (docs/COMPOSER-PARITY.md, P6), in all four of its shapes: text, `-f json`,
# with `--latest`, and over a PLATFORM package.
#
# This view is the one `show` surface that is byte-identical to Composer's, so
# it is compared byte for byte and not by projection. The exception is the
# `license` line and the JSON `licenses` array, where Composer resolves the SPDX
# identifier through composer/spdx-licenses to a full name, an OSI flag and a
# url, and ppkg prints the identifier — the fallback Composer itself takes for
# an identifier that table does not know. That divergence is DECLARED and is
# pinned as a row of its own, so it fails if it ever changes shape; the
# remaining rows compare the output with those lines removed.
#
# The rows that earn their place, each a measured surprise or a defect this
# caught while it was being written:
#
#   * `versions` lists the INSTALLED release alone, marked `*`. Without
#     `--all`/`--available` Composer builds this view from an installed-only
#     repository set, so the package's release history is not in it. A view
#     that listed every version would be a different command's answer.
#   * the autoload section prints a heading for EVERY key the block declares and
#     entries only under psr-0, psr-4 and classmap — so `files` and
#     `exclude-from-classmap` show a bare heading — and it walks the JSON, so
#     the FILE's key order is the output's. ppkg printed a fixed order and put
#     `files` after `psr-4` where the package declares it first.
#   * in JSON a psr-4 path keeps the SHAPE the manifest gave it, not one chosen
#     by its count: `"src"` comes back a string and `["one"]` comes back a
#     one-element list, because Composer's `appendAutoload` copies the raw
#     value. The fixture declares all three shapes for that reason.
#   * `"autoload": []` — an empty ARRAY, not `{}` — when a package's autoload
#     block holds none of those three keys. PHP's `$autoload = []` stays a list
#     through `json_encode`.
#   * `released` and `path` are gated on the package being INSTALLED, which a
#     platform package is not: `show -p php` prints nine lines, not eleven.
#   * `show -p <name>` is the platform DETAIL view. ppkg printed the whole
#     platform list and dropped the name.
#   * `type` is `php-ext` for an extension and `library` for php, `lib-*` and
#     the three `composer*` pseudo-packages.
#   * `show -o --strict <package>` exits 1 from the DETAIL branch too, not only
#     from the table.
#   * a `*` in the package name is a LIST, not a detail view, whatever `-l` says.
#   * `show -a <name>` and `show --all <name>` are the repository-wide detail
#     view, which ppkg does not have; it refuses by name rather than answering
#     with the name list, which is a different question.
#
# Candidates come from a `composer` repository served by `php -S` on
# 127.0.0.1:8097, with packagist switched off, so nothing here touches the
# network. The installed tree is a REAL `composer install` from that server, so
# both tools read the same vendor/ and the same lock.
#
#   ./run.sh              compare, exit non-zero on an unrecorded difference
#   ./run.sh --record     the same, and rewrite RECORDED.txt
#
# Needs composer, php and python3, and a ppkg binary: $PPKG, else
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

port=8097
if curl -s -o /dev/null "http://127.0.0.1:$port/"; then
    echo "port $port is already serving something — refusing to compare against a stranger" >&2
    exit 2
fi

work=$(mktemp -d) || exit 2
set +m
trap 'kill ${pid:-0} 2>/dev/null; wait 2>/dev/null; rm -rf "$work"' EXIT
# HKM_PKG_CACHE as well as COMPOSER_CACHE_DIR: ppkg keeps its own cache under
# $HOME/Library/Caches/hkm/pkg and COMPOSER_HOME does not move it, so without
# this every `--latest` row here was answered from whatever the machine had
# cached for 127.0.0.1:8097 — which, with a one-hour TTL on the repository
# root document, is the PREVIOUS run of this very suite. That is how a
# package added to the fixture went missing from ppkg's answer and present
# in Composer's.
export COMPOSER_HOME="$work/home" COMPOSER_CACHE_DIR="$work/home/cache"
export HKM_PKG_CACHE="$work/home/cache"
export COMPOSER_ROOT_VERSION=1.0.0
mkdir -p "$COMPOSER_HOME"

# The fixture. Every field the detail view prints is set on at least one
# package, and the shapes that caught a defect are set deliberately:
#   acme/full      — every line, and an autoload block declaring `files` BEFORE
#                    `psr-4`, plus `exclude-from-classmap`, so the heading order
#                    and the bare headings are both exercised.
#   acme/bare      — a package with almost nothing: no keywords, no homepage,
#                    no support, no description, and an autoload block that
#                    holds only `files`, which is the `"autoload": []` case.
#   acme/relations — provides, replaces, conflicts, suggests and require-dev,
#                    so `names` and all five link sections print.
#   acme/old       — installed behind its newest release, which is what makes
#                    `-l`, `-o` and `-o --strict` say different things.
#   acme/gone      — abandoned on its NEWER release only, so the warning is
#                    about `$latestPackage` and appears under `-l` and not
#                    under a plain `show`. acme/successor is what it names.
mkdir -p "$work/satis/dist" "$work/proj"
python3 - "$work" "$port" <<'PY'
import json, zipfile, sys
work, port = sys.argv[1], sys.argv[2]

def dist(name, ver):
    return {"type": "zip", "reference": "f" * 40,
            "url": f"http://127.0.0.1:{port}/dist/{name.replace('/', '-')}-{ver}.zip"}

def src(name, ver):
    return {"type": "git", "url": f"https://example.invalid/{name}.git", "reference": "f" * 40}

def pkg(name, ver, **extra):
    o = {"name": name, "version": ver, "version_normalized": ver + ".0",
         "time": "2024-09-11T07:18:45+00:00", "type": "library",
         "license": ["MIT"], "dist": dist(name, ver), "source": src(name, ver)}
    o.update(extra)
    return o

full = pkg("acme/full", "1.0.0",
           description="A package that fills every line of the detail view",
           keywords=["alpha", "beta", "gamma"],
           homepage="https://example.invalid/full",
           support={"issues": "https://example.invalid/full/issues",
                    "source": "https://example.invalid/full/tree/1.0.0"},
           require={"php": ">=8.0.0", "acme/relations": "^1.0"})
# The autoload block's key order is the output's, so `files` is declared first
# on purpose, and the two keys Composer prints as bare headings are both here.
full["autoload"] = {"files": ["bootstrap.php"],
                    "psr-4": {"Acme\\Full\\": "src",
                              "Acme\\Full\\One\\": ["one"],
                              "Acme\\Full\\Extra\\": ["extra", "more"]},
                    "classmap": ["legacy/"],
                    "exclude-from-classmap": ["/tests/"]}

bare = pkg("acme/bare", "1.0.0")
del bare["license"]
bare["autoload"] = {"files": ["fn.php"]}

relations = pkg("acme/relations", "1.0.0",
                description="Every link section at once",
                provide={"acme/virtual": "1.0.0", "ext-fake": "*"},
                replace={"acme/legacy": "*"},
                conflict={"acme/rival": "<2.0"},
                suggest={"acme/extra": "for the extra thing"})
relations["require-dev"] = {"acme/bare": "^1.0"}

# Abandoned, with a replacement — and abandoned only on the NEWER release, so
# `-l` warns about it and a plain `show` does not. Composer's warning is about
# `$latestPackage`, which it defaults to the installed package when there is no
# `--latest`, and that is the only way to tell the two apart.
gone_100 = pkg("acme/gone", "1.0.0", description="Abandoned on its newer release only")
gone_200 = pkg("acme/gone", "2.0.0", description="Abandoned on its newer release only",
               abandoned="acme/successor")
successor = pkg("acme/successor", "1.0.0", description="what the abandoned one points at")

old_100 = pkg("acme/old", "1.0.0", description="Installed behind its newest release")
old_200 = pkg("acme/old", "2.0.0", description="Installed behind its newest release")
old_200["time"] = "2026-12-01T00:00:00+00:00"

rows = [full, bare, relations, old_100, old_200, gone_100, gone_200, successor]
packages = {}
for p in rows:
    packages.setdefault(p["name"], {})[p["version"]] = p
for name, vers in packages.items():
    for ver, body in vers.items():
        fn = f"{work}/satis/dist/{name.replace('/', '-')}-{ver}.zip"
        with zipfile.ZipFile(fn, "w") as z:
            z.writestr("composer.json", json.dumps({"name": name, "version": ver,
                                                    "autoload": body.get("autoload", {})}))
            # Every path the autoload block names must EXIST, or Composer's
            # ClassMapGenerator refuses the install with "does not appear to be
            # a file nor a folder". The dist is what the autoloader scans.
            al = body.get("autoload", {})
            for f in al.get("files", []):
                z.writestr(f, "<?php\n")
            for paths in al.get("psr-4", {}).values():
                for d in ([paths] if isinstance(paths, str) else paths):
                    z.writestr(d.rstrip("/") + "/.keep", "")
            for d in al.get("classmap", []):
                z.writestr(d.rstrip("/") + "/.keep", "")
json.dump({"packages": packages}, open(f"{work}/satis/packages.json", "w"), indent=2)
json.dump({"name": "acme/app",
           "description": "the fixture root",
           "require": {"acme/full": "^1.0", "acme/old": "1.0.0", "acme/gone": "1.0.0"},
           "require-dev": {"acme/bare": "^1.0"},
           "repositories": [{"type": "composer", "url": f"http://127.0.0.1:{port}"},
                            {"packagist.org": False}],
           "config": {"secure-http": False}},
          open(f"{work}/proj/composer.json", "w"), indent=4)
PY

( cd "$work/satis" && exec php -S 127.0.0.1:$port >/dev/null 2>"$work/php.log" ) & pid=$!
ready=0
for _ in $(seq 1 50); do
    body=$(curl -fsS "http://127.0.0.1:$port/packages.json" 2>/dev/null)
    case "$body" in *acme/relations*) ready=1; break ;; esac
    sleep 0.1
done
[ "$ready" = 1 ] || { echo "the fixture server did not come up on $port" >&2; exit 2; }

cd "$work/proj" || exit 2
composer update --no-progress -q >"$work/update.log" 2>&1 || {
    echo "composer update failed; see $work/update.log" >&2; cat "$work/update.log" >&2; exit 2; }

fails=0
rows=()
mark() { printf '%-50s %s\n' "$1" "$2"; rows+=("$(printf '%-50s %s' "$1" "$2")"); }

# The SPDX licence lines, which are the one declared divergence in this view.
# Dropped from every ordinary row and compared on their own, below.
strip_licence() { grep -vE '^license  :|^ *"licenses": \[|^ *"name": "MIT License",|^ *"osi": "MIT",|^ *"url": "https://spdx.org/licenses/|^ *\{$|^ *\}$|^ *"MIT"$'; }

# One row: both tools run the same argv and must agree on the exit status and,
# with the licence lines removed, on stdout byte for byte.
check() {
    local label="$1"; shift
    local co po ce pe m='ok'
    co=$( composer "$@" 2>/dev/null | strip_licence ); ce=$?
    po=$( "$ppkg" "$@" 2>/dev/null | strip_licence ); pe=$?
    if [ "$ce" != "$pe" ]; then
        m="DIFFERS: exit composer=$ce ppkg=$pe"; fails=$((fails+1))
    elif [ -z "$co$po" ]; then
        m="EMPTY on both sides: nothing was compared"; fails=$((fails+1))
    elif [ "$co" != "$po" ]; then
        m="DIFFERS: stdout"; fails=$((fails+1))
        diff <(printf '%s\n' "$co") <(printf '%s\n' "$po") >&2
    fi
    mark "$label" "$m"
}

# A row whose answer is a REFUSAL, so there is nothing on stdout to compare.
# The exit status must agree, and ppkg's sentence must appear inside Composer's
# — with the whitespace removed, because Composer boxes its message and wraps it
# mid-word, so the characters match and the line breaks do not.
refuses() {
    local label="$1"; shift
    local ce pe cm pm m='ok'
    composer "$@" >/dev/null 2>"$work/ce"; ce=$?
    "$ppkg" "$@" >/dev/null 2>"$work/pe"; pe=$?
    # Keep only the characters a sentence is made of: the whitespace goes
    # because Composer boxes and wraps mid-word, and everything else goes
    # because each tool frames its own refusal — Composer with a box and a
    # usage line, ppkg with a leading marker.
    cm=$(tr -cd '[:alnum:]".,()/<>=:_-' < "$work/ce")
    pm=$(tr -cd '[:alnum:]".,()/<>=:_-' < "$work/pe")
    if [ "$ce" != "$pe" ]; then
        m="DIFFERS: exit composer=$ce ppkg=$pe"; fails=$((fails+1))
    elif [ -z "$pm" ]; then
        m="DIFFERS: ppkg said nothing"; fails=$((fails+1))
    elif [ "${cm#*"$pm"}" = "$cm" ]; then
        m="DIFFERS: sentence"; fails=$((fails+1))
        printf '%s\n' "--- composer" "$(cat "$work/ce")" "--- ppkg" "$(cat "$work/pe")" >&2
    fi
    mark "$label" "$m"
}

# A row whose difference is DECLARED: both answers are pinned, so the row fails
# when either CHANGES and not merely because they differ.
declared() {
    local label="$1" want_c="$2" want_p="$3"; shift 3
    local co po m
    co=$( composer "$@" 2>/dev/null | grep -cE 'spdx\.org|^license' )
    po=$( "$ppkg" "$@" 2>/dev/null | grep -cE 'spdx\.org|^license' )
    if [ "$co" != "$want_c" ] || [ "$po" != "$want_p" ]; then
        m="CHANGED: composer=$co ppkg=$po (recorded composer=$want_c ppkg=$want_p)"
        fails=$((fails+1))
    else
        m="diverges as recorded: composer=$co ppkg=$po spdx line(s)"
    fi
    mark "$label" "$m"
}

echo "== the text detail view, byte for byte"
check "every line at once"                  show acme/full
check "a package with almost nothing"       show acme/bare
check "every link section"                  show acme/relations
check "behind its newest release"           show acme/old
check "a require-dev package"               show acme/bare
check "an exact version that matches"       show acme/full 1.0.0
refuses "an exact version that does not"             show acme/full ^2
refuses "a name no repository serves"                show acme/nope
check "--locked reads the lock"             show --locked acme/full
check "-D on a root require"                show -D acme/full
refuses "-D on a package the root does not"          show -D acme/relations
check "-P prints the path, not the view"    show -P acme/full
check "-N prints the name, not the view"    show -N acme/full

echo
echo "== -f json"
check "json, every line at once"            show -f json acme/full
check "json, almost nothing"                show -f json acme/bare
check "json, every link section"            show -f json acme/relations
check "json, --locked"                      show --locked -f json acme/full

echo
echo "== --latest and --outdated, which cost a repository lookup"
check "-l on an outdated package"           show -l acme/old
check "-l on an up-to-date package"         show -l acme/full
check "-o on an outdated package"           show -o acme/old
check "-o --strict on an outdated package"  show -o --strict acme/old
check "-o --strict on an up-to-date one"    show -o --strict acme/full
check "-l -M, a major target"               show -l -M acme/old
check "-l --patch-only"                     show -l --patch-only acme/old
check "-l -f json"                          show -l -f json acme/old
check "-l --cooldown-period=0"              show -l --cooldown-period=0 acme/old
refuses "-l on a name nothing serves"                show -l acme/nope
check "-l --locked reads the lock"          show --locked -l acme/old
check "abandoned only on the newer release" show acme/gone
check "-l sees the abandonment"             show -l acme/gone
check "-l -f json carries replacement"      show -l -f json acme/gone
check "-o on an abandoned newer release"    show -o --strict acme/gone

echo
echo "== the PLATFORM detail view: no path line, no released line"
check "-p php"                              show -p php
check "-p an extension, so type php-ext"    show -p ext-json
check "-p the runtime api"                  show -p composer-runtime-api
refuses "-p an extension that is absent"             show -p ext-definitely-not-here
check "-p php -f json"                      show -p php -f json
check "-p ext-json -f json"                 show -p ext-json -f json

echo
echo "== a glob is a LIST, whatever else is asked"
check "-p with a glob"                      show -p 'composer-*' -N
check "-p with a glob, no -N"               show -p 'ext-js*' -N

echo
echo "== the declared platform-set divergence"
# ppkg does not emit the `composer` platform package. The other two of that
# trio are compat CONSTANTS (`composer-runtime-api 2.2.2`,
# `composer-plugin-api 2.11.0`) and are emitted; `composer` would be a claim
# about which Composer is running, and no Composer is. Pinned here so the day
# it is added, this row says so.
composer_names=$( composer show -p 'composer*' -N 2>/dev/null | tr '\n' ' ' )
ppkg_names=$( "$ppkg" show -p 'composer*' -N 2>/dev/null | tr '\n' ' ' )
if [ "$composer_names" = "composer composer-plugin-api composer-runtime-api " ] &&
   [ "$ppkg_names" = "composer-plugin-api composer-runtime-api " ]; then
    mark "ppkg emits no \`composer\` platform package" "diverges as recorded: composer has 3, ppkg has 2"
else
    mark "ppkg emits no \`composer\` platform package" "CHANGED: composer=[$composer_names] ppkg=[$ppkg_names]"
    fails=$((fails+1))
fi

echo
echo "== the declared SPDX divergence, pinned by line count"
declared "text: composer resolves, ppkg prints the id" 1 1 show acme/full
declared "json: composer writes a resolved object"     1 0 show -f json acme/full

printf '\n'
out=$(printf '%s\n' "${rows[@]}")
if [ "$record" = 1 ]; then
    printf '%s\n' "$out" > "$here/RECORDED.txt"
    echo "recorded ${#rows[@]} rows"
fi

if [ -f "$here/RECORDED.txt" ]; then
    if diff -u "$here/RECORDED.txt" <(printf '%s\n' "$out") > "$work/d"; then
        echo "matches RECORDED.txt"
    else
        echo "DIFFERS FROM RECORDED.txt:"; cat "$work/d"; exit 1
    fi
fi

echo "rows=${#rows[@]} unrecorded-differences=$fails"
[ "$fails" -le 0 ] || exit 1
exit 0
