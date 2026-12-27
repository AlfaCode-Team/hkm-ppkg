#!/usr/bin/env bash
#
# R1 side-by-side for three things a project does to itself, none of which needs
# a repository (docs/COMPOSER-PARITY.md, P6):
#
#   * COMPOSER_DEV_MODE — what every script is told about the run it is part of.
#     `run-script --dev/--no-dev`, and the value `install`, `update`,
#     `dump-autoload`, `require` and `remove` export.
#   * `dump-autoload --strict-ambiguous` — the ambiguity report, and the exit
#     code it turns into.
#   * `validate --with-dependencies` — the same validator over every installed
#     dependency, and `max()` of the codes.
#
# The rows that earn their place, each a measured surprise or a defect this
# caught:
#
#   * `run-script`'s dev mode is `--dev || !--no-dev`, so the DEFAULT is dev and
#     `--dev --no-dev` together is DEV. ppkg exported 1 unconditionally, which
#     told every script of an `install --no-dev` that it was a dev install.
#   * `dump-autoload` takes its dev mode from `installed.json`'s `dev` key, not
#     from the project — the last install decided it.
#   * ppkg ran NEITHER `pre-autoload-dump` nor `post-autoload-dump`. The whole
#     reason a package declares those is to regenerate something beside the
#     autoloader, and they were silently skipped.
#   * `--strict-ambiguous` without `-o`/`-a` is refused with its own sentence
#     and exit 1 — the flag is about the RETURN VALUE of an optimized dump, so
#     without one there is nothing for it to decide.
#   * the ambiguity warnings are printed on EVERY optimized dump, `install`
#     included; `--strict-ambiguous` only drops the test/fixture/example/stub
#     path filter and makes what is left exit 2.
#   * a class found in two files reads "was found in both A and B"; in three or
#     more, "was found 3x: in A and B, C". Two sentences, one condition.
#   * `validate -A` counts PUBLISH errors from a dependency too, because
#     `outputResult` merges them before the code is computed.
#
# The fixture's dependencies are PATH repositories, so nothing here touches the
# network and the manifests under test are editable in place.
#
#   ./run.sh              compare, exit non-zero on an unrecorded difference
#   ./run.sh --record     the same, and rewrite RECORDED.txt
#
# Needs composer and php, and a ppkg binary: $PPKG, else ../../../zig-out/bin/ppkg.
set -uo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ppkg=${PPKG:-$here/../../../zig-out/bin/ppkg}
record=0
[ "${1:-}" = "--record" ] && record=1

for tool in composer php; do
    command -v "$tool" >/dev/null || { echo "need $tool on PATH" >&2; exit 2; }
done
[ -x "$ppkg" ] || { echo "no ppkg binary at $ppkg — run 'zig build' first, or set \$PPKG" >&2; exit 2; }

work=$(mktemp -d) || exit 2
trap 'rm -rf "$work"' EXIT
export COMPOSER_HOME="$work/home" COMPOSER_CACHE_DIR="$work/home/cache"
export COMPOSER_ROOT_VERSION=1.0.0
# An INHERITED value must not survive: Composer sets this from the run, and a
# script that read a stale one would be told about the wrong install.
export COMPOSER_DEV_MODE=7
mkdir -p "$COMPOSER_HOME"

python3 - "$work" <<'PY'
import json, os, sys
work = sys.argv[1]
base = f"{work}/base"

# Two path dependencies. `acme/good` is valid; `acme/bad` has publish errors —
# no description and no license — so `validate -A` has something to find. The
# defects are deliberately ones `install` TOLERATES: a psr-4 prefix missing its
# trailing separator is fatal to the autoload generator, so the fixture could
# not be built at all with one.
for name, extra in (("good", {"description": "a valid dependency",
                              "license": "MIT",
                              "autoload": {"psr-4": {"Acme\\Good\\": "src"}}}),
                    ("bad", {"autoload": {"psr-4": {"Acme\\Bad\\": "src"}}})):
    d = f"{base}/pkg/{name}"
    os.makedirs(f"{d}/src", exist_ok=True)
    open(f"{d}/src/.keep", "w").close()
    json.dump({"name": f"acme/{name}", "version": "1.0.0", **extra},
              open(f"{d}/composer.json", "w"), indent=4)

# Two classes by the same name in two files, plus a third copy under tests/ —
# which the default filter drops and `--strict-ambiguous` keeps.
amb = f"{base}/dupes"
for sub in ("a", "b", "tests"):
    os.makedirs(f"{amb}/{sub}", exist_ok=True)
    open(f"{amb}/{sub}/Dupe.php", "w").write("<?php\nclass AcmeDupe {}\n")

# The token is SPLIT in the source so the echoed command line does not contain
# it: Composer prints each script command before running it, and a grep over the
# output would otherwise match the command as well as its result — which it did,
# reporting two values per event, one of them the inherited one.
scripts = {}
for ev in ("pre-autoload-dump", "post-autoload-dump", "post-install-cmd",
           "post-update-cmd", "probe"):
    scripts[ev] = [f"@php -r 'echo \"DEV\", \"MODE[{ev}]=\", getenv(\"COMPOSER_DEV_MODE\"), \"\\n\";'"]

# A script that reports the arguments it was given. The token it prints is
# assembled at runtime, for the same reason the DEV MODE one is split: Composer
# echoes each command before running it, and a grep over the output would match
# the command line too.
open(f"{base}/args.php", "w").write(
    "<?php\n$tag = $argv[1] ?? '?';\n"
    "echo \"SCRIPT\", \"ARGS[\", $tag, \"]=\", implode(\"|\", array_slice($argv, 2)), \"\\n\";\n")

scripts.update({
    # The four placements of the additional arguments, and the two kinds of
    # command they can be appended to.
    "argecho": "@php args.php echo",
    "argshell": "php args.php shell",
    "argmid": "@php args.php mid pre @additional_args post",
    "argnone": "@php args.php none fixed @no_additional_args",
    "argtwice": ["@php args.php one", "@php args.php two"],
    "argref": "@argecho",
    "argrefw": "@argecho written 'two words'",
})

json.dump({"name": "acme/app",
           "description": "the fixture root",
           "license": "MIT",
           "version": "1.0.0",
           "require": {"acme/good": "1.0.0", "acme/bad": "1.0.0"},
           "autoload": {"classmap": ["dupes/"]},
           "repositories": [{"type": "path", "url": "pkg/*",
                             "options": {"symlink": False}},
                            {"packagist.org": False}],
           "scripts": scripts},
          open(f"{base}/composer.json", "w"), indent=4)
PY

( cd "$work/base" && composer install --no-progress -q >"$work/install.log" 2>&1 ) || {
    echo "composer install failed; see $work/install.log" >&2; cat "$work/install.log" >&2; exit 2; }

fails=0
rows=()
mark() { printf '%-52s %s\n' "$1" "$2"; rows+=("$(printf '%-52s %s' "$1" "$2")"); }

# One row: both tools run the same argv over a fresh copy, and must agree on the
# exit status and on the LINES THAT ARE CLAIMS — the script echoes, the
# ambiguity warnings and the validator's findings — wherever each tool put them.
# Both streams are read, because Composer narrates to stderr and ppkg to stdout,
# and the claim is in the text and not in the stream it arrived on.
claims() {
    # `/private` goes first: Composer realpaths the paths it names and macOS
    # resolves $TMPDIR through a symlink, so the same directory is `/var/...`
    # to one tool and `/private/var/...` to the other. That is the platform,
    # not a disagreement about which file a class was found in.
    sed 's#/private/var/#/var/#g' \
        | grep -aoE 'DEVMODE\[[a-z-]+\]=[0-9]*|SCRIPTARGS\[[a-z]+\]=.*|Ambiguous class resolution, "[^"]*" was found [^.]*\.|Ambiguous path casing, [^.]*\.|exclude-from-classmap|acme/(good|bad)' \
        | sort
}

check() {
    local label="$1"; shift
    local ce pe ca cb m='ok'
    rm -rf "$work/a" "$work/b"
    cp -R "$work/base" "$work/a"
    cp -R "$work/base" "$work/b"
    ( cd "$work/a" && composer "$@" ) >"$work/a.out" 2>&1; ce=$?
    ( cd "$work/b" && "$ppkg" "$@" ) >"$work/b.out" 2>&1; pe=$?
    ca=$(claims < "$work/a.out"); cb=$(claims < "$work/b.out")
    if [ "$ce" != "$pe" ]; then
        m="DIFFERS: exit composer=$ce ppkg=$pe"; fails=$((fails+1))
    elif [ -z "$ca$cb" ]; then
        m="EMPTY on both sides: nothing was compared"; fails=$((fails+1))
    elif [ "$ca" != "$cb" ]; then
        m="DIFFERS: claims"; fails=$((fails+1))
        diff <(printf '%s\n' "$ca") <(printf '%s\n' "$cb") >&2
    fi
    mark "$label" "$m"
}

# A row where only the exit status is the claim.
exits() {
    local label="$1"; shift
    local ce pe m='ok'
    rm -rf "$work/a" "$work/b"
    cp -R "$work/base" "$work/a"
    cp -R "$work/base" "$work/b"
    ( cd "$work/a" && composer "$@" ) >/dev/null 2>&1; ce=$?
    ( cd "$work/b" && "$ppkg" "$@" ) >/dev/null 2>&1; pe=$?
    if [ "$ce" != "$pe" ]; then
        m="DIFFERS: exit composer=$ce ppkg=$pe"; fails=$((fails+1))
    fi
    mark "$label" "exit=$ce${m:+ }$([ "$m" = ok ] && echo ok || echo "$m")"
}

# A row whose answer is a REFUSAL. Composer boxes its message and wraps it
# MID-WORD, so the sentence is compared with the whitespace and the framing
# characters removed: ppkg's must appear inside Composer's.
sentence() {
    local label="$1"; shift
    local ce pe cm pm m='ok'
    rm -rf "$work/a" "$work/b"
    cp -R "$work/base" "$work/a"
    cp -R "$work/base" "$work/b"
    ( cd "$work/a" && composer "$@" ) >"$work/a.out" 2>&1; ce=$?
    ( cd "$work/b" && "$ppkg" "$@" ) >"$work/b.out" 2>&1; pe=$?
    # ppkg's frame goes first — the box rules and the leading marker are
    # decoration, not part of the sentence, and they land on the same stream.
    cm=$(sed -e '/^[┌│└]/d' -e 's/^[■✓] *//' "$work/a.out" | tr -cd '[:alnum:]".,()/<>=:_-')
    pm=$(sed -e '/^[┌│└]/d' -e 's/^[■✓] *//' "$work/b.out" | tr -cd '[:alnum:]".,()/<>=:_-')
    if [ "$ce" != "$pe" ]; then
        m="DIFFERS: exit composer=$ce ppkg=$pe"; fails=$((fails+1))
    elif [ -z "$pm" ]; then
        m="DIFFERS: ppkg said nothing"; fails=$((fails+1))
    elif [ "${cm#*"$pm"}" = "$cm" ]; then
        m="DIFFERS: sentence"; fails=$((fails+1))
        printf '%s\n' "--- composer" "$(cat "$work/a.out")" "--- ppkg" "$(cat "$work/b.out")" >&2
    fi
    mark "$label" "$m"
}

# A row where the claim is whether a NAME appears in the output, on either
# stream. $1 label, $2 the name, then the argv.
names() {
    local label="$1" who="$2"; shift 2
    local ce pe ca pa m='ok'
    rm -rf "$work/a" "$work/b"
    cp -R "$work/base" "$work/a"
    cp -R "$work/base" "$work/b"
    ( cd "$work/a" && composer "$@" ) >"$work/a.out" 2>&1; ce=$?
    ( cd "$work/b" && "$ppkg" "$@" ) >"$work/b.out" 2>&1; pe=$?
    ca=$(grep -ac -- "$who" "$work/a.out"); ca=${ca:-0}
    pa=$(grep -ac -- "$who" "$work/b.out"); pa=${pa:-0}
    if [ "$ce" != "$pe" ]; then
        m="DIFFERS: exit composer=$ce ppkg=$pe"; fails=$((fails+1))
    elif { [ "$ca" -gt 0 ] && [ "$pa" -eq 0 ]; } || { [ "$ca" -eq 0 ] && [ "$pa" -gt 0 ]; }; then
        m="DIFFERS: composer names it $ca time(s), ppkg $pa"; fails=$((fails+1))
    fi
    mark "$label" "$m"
}

echo "== COMPOSER_DEV_MODE: what a script is told about its run"
check "run-script, the default is dev"       run-script probe
check "run-script --dev"                     run-script --dev probe
check "run-script --no-dev"                  run-script --no-dev probe
check "run-script --dev --no-dev is DEV"     run-script --dev --no-dev probe
check "dump-autoload reads installed.json"   dump-autoload
check "dump-autoload --no-dev"               dump-autoload --no-dev
check "dump-autoload --dev"                  dump-autoload --dev
check "dump-autoload --no-scripts is silent" dump-autoload --no-scripts

echo
echo "== --strict-ambiguous: the report, and what it returns"
check "an optimized dump reports ambiguity"  dump-autoload -o
sentence "--strict-ambiguous needs -o or -a" dump-autoload --strict-ambiguous
check "--strict-ambiguous -o"                dump-autoload -o --strict-ambiguous
check "--strict-ambiguous -a"                dump-autoload -a --strict-ambiguous
check "--strict-ambiguous --classmap-auth"   dump-autoload --classmap-authoritative --strict-ambiguous
check "a plain dump reports nothing"         dump-autoload

echo
echo "== run-script: the arguments typed after the script's name"
check "arguments reach the script"            run-script argecho x y
check "no arguments, no trailing anything"    run-script argecho
check "an argument with a space"              run-script argecho "a b"
check "an argument with a single quote"       run-script argecho "it's"
check "an EMPTY argument is still one"        run-script argecho ""
check "a glob is not expanded on the way"     run-script argecho "*"
check "a shell variable is not expanded"      run-script argecho '$HOME'
check "shell metacharacters survive"          run-script argecho "a;b" "c|d"
check "a plain shell command too"             run-script argshell x y
check "@additional_args places them"          run-script argmid x y
check "@no_additional_args drops them"        run-script argnone x y
check "a LIST runs both with the same args"   run-script argtwice x
check "a @script reference forwards them"     run-script argref x
check "its own written arguments come first"  run-script argrefw x
check "-- passes an option-looking argument"  run-script argecho -- -v
check "-- before the name: still the name"    run-script -- argecho x
check "an option before the name is ours"     run-script --no-dev argecho x
check "an install event is given none"        install --no-progress

echo
echo "== validate --with-dependencies"
# The exit code is the claim, plus the NAME of the package that failed. ppkg
# does not implement Composer's warning checks — the schema, the license and
# the constraint advice — so Composer prints `acme/good is valid, but with a few
# warnings` where ppkg prints nothing about it. That scope difference is
# DECLARED for `validate` as a whole and is older than this suite; what is
# compared here is that `-A` reaches the dependencies at all, finds the one with
# a publish error, and raises the exit code to match. Under
# `--no-check-publish` the same package is valid-with-warnings, which Composer
# prints and ppkg does not — so there is no row asserting the name is absent.
exits "validate alone passes"                validate
exits "validate -A finds the dependency"     validate --with-dependencies
exits "validate -A short spelling"           validate -A
exits "-A with --no-check-publish"           validate -A --no-check-publish
exits "-A with --no-check-all"               validate -A --no-check-all
names "-A names the offending package"       acme/bad validate -A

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
