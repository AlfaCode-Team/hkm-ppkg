#!/usr/bin/env bash
#
# R1 side-by-side for THE SCRIPT ALIAS — `composer test` for a project that
# declares a `test` script (docs/COMPOSER-PARITY.md, P6).
#
# Composer registers one command per entry in `scripts`, which is why a project
# can be driven by the names it chose rather than through `run-script`. The
# rules are in `Application::doRun` and `Command/ScriptAliasCommand.php`
# (2.11.4), and none of them is inferable from the manifest:
#
#   * a name a COMMAND already answers to is skipped, with a warning —
#     "A script named X would override a Composer command and has been skipped";
#   * a name that is a `Script\ScriptEvents` constant is never registered at
#     all, warning or not, so `post-install-cmd` stays unknown;
#   * the warning and the registration only happen when the argv might need a
#     script command: no command, `list`, `help`, `run-script`, or a word no
#     command resolves. `composer validate` never pays for either;
#   * the command's definition is `--dev`, `--no-dev` and `args` — nothing else.
#     `-d`/`--working-dir` still works because the APPLICATION reads it with
#     `hasParameterOption` before the command binds;
#   * `scripts-aliases` gives extra names for one script, and `composer list`
#     prints them as `aliased  [al|a2] …`;
#   * `scripts-descriptions` is the text in that list, with Composer's own
#     fallback sentence for a script that declares none.
#
# Rows that earn their place, each a measured surprise:
#
#   * an UNKNOWN option on a script is not refused by Composer — the bind
#     aborts and every argument from it on is silently dropped, so
#     `composer echoer --filter=X y` runs the script with NO arguments and
#     exits 0. ppkg refuses it instead (R3/R4: silence is the enemy), which is
#     the one pinned divergence here.
#   * `--` makes even `-q` and `--help` the script's own arguments, on both
#     tools, because `hasParameterOption(..., onlyParams: true)` stops there.
#   * an alias resolves to the SCRIPT, so the script's own written arguments
#     come first: `al x` runs `./show.sh aliased x`.
#
# The fixture has no dependencies, so nothing here touches the network.
#
#   ./run.sh              compare, exit non-zero on an unrecorded difference
#   ./run.sh --record     the same, and rewrite RECORDED.txt
#
# Needs composer and php, and a ppkg binary: $PPKG, else ../../../zig-out/bin/ppkg.
set -u
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ppkg=${PPKG:-$here/../../../zig-out/bin/ppkg}
record=0
[ "${1:-}" = "--record" ] && record=1

for tool in composer php python3; do
    command -v "$tool" >/dev/null || { echo "need $tool on PATH" >&2; exit 2; }
done
[ -x "$ppkg" ] || { echo "no ppkg binary at $ppkg — run 'zig build' first, or set \$PPKG" >&2; exit 2; }

work=$(mktemp -d) || exit 2
trap 'rm -rf "$work"' EXIT
export COMPOSER_HOME="$work/home" COMPOSER_CACHE_DIR="$work/home/cache"
export HKM_PKG_CACHE="$work/home/cache"
export COMPOSER_ROOT_VERSION=1.0.0
export COLUMNS=1000
mkdir -p "$COMPOSER_HOME" "$work/proj"

# The script prints a token it ASSEMBLES at run time, so the echoed command
# line cannot be mistaken for the script's own report of its arguments.
cat > "$work/proj/show.sh" <<'EOF'
#!/bin/sh
t=SCRIPT; t="${t}ARGS"
printf '%s[%s]' "$t" "$#"
for a in "$@"; do printf ' <%s>' "$a"; done
printf '\n'
EOF
chmod +x "$work/proj/show.sh"

python3 - "$work" <<'PY'
import json, sys
work = sys.argv[1]
json.dump({
    "name": "acme/app",
    "description": "the script-alias fixture",
    "license": "MIT",
    "scripts": {
        "echoer": "./show.sh",
        "middle": "./show.sh pre @additional_args post",
        "refer": "@echoer",
        "aliased": "./show.sh aliased",
        # A name a command already answers to: registered by neither tool, and
        # both say so. `install` is a NAME; `rm` is an ALIAS, and Composer's
        # `$this->has()` is true for either.
        "install": "./show.sh shadow-install",
        "rm": "./show.sh shadow-rm",
        # An event name: never a command, and never warned about either.
        "post-install-cmd": "./show.sh hooked",
    },
    "scripts-descriptions": {"echoer": "echoes its arguments"},
    "scripts-aliases": {"aliased": ["al", "a2"]},
    # Nothing is required, and packagist is off, so neither tool goes near the
    # network for the lock that `install` needs.
    "repositories": [{"packagist.org": False}],
}, open(f"{work}/proj/composer.json", "w"), indent=4)
PY

cd "$work/proj" || exit 2
composer update -q --no-scripts >"$work/update.log" 2>&1 || {
    echo "composer update failed; see $work/update.log" >&2; cat "$work/update.log" >&2; exit 2; }

fails=0
rows=()
mark() { printf '%-56s %s\n' "$1" "$2"; rows+=("$(printf '%-56s %s' "$1" "$2")"); }

# What a row compares. Three claims and nothing else:
#   * what the SCRIPT saw — the token it assembles, arguments included;
#   * the shadowed-command warning, with the tool's own name taken out of it,
#     because "a ppkg command" and "a Composer command" are the same claim;
#   * the row a script gets in the command index, aliases and description.
claims() {
    sed -E 's/(would override a )[A-Za-z]+( command)/\1TOOL\2/' \
        | grep -aoE 'SCRIPTARGS\[[0-9]+\][^$]*|A script named [a-z-]+ would override a TOOL command and has been skipped|echoer +echoes its arguments|aliased +\[al\|a2\] Runs the aliased script as defined in composer.json' \
        | sed -E 's/  +/ /g' \
        | sort
}

# Both tools, same argv: the same claims and the same exit status.
same() {
    local label="$1"; shift
    local co po ce pe m='ok'
    co=$( composer "$@" 2>&1 | claims ); ce=${PIPESTATUS[0]}
    po=$( "$ppkg" "$@" 2>&1 | claims ); pe=${PIPESTATUS[0]}
    if [ "$ce" != "$pe" ]; then
        m="DIFFERS: exit composer=$ce ppkg=$pe"; fails=$((fails+1))
    elif [ -z "$co$po" ]; then
        m="EMPTY on both sides: nothing was compared"; fails=$((fails+1))
    elif [ "$co" != "$po" ]; then
        m="DIFFERS: claims"; fails=$((fails+1))
        diff <(printf '%s\n' "$co") <(printf '%s\n' "$po") >&2
    fi
    mark "$label" "$m"
}

# A row whose claim is that NEITHER tool says a thing — the warning a command
# that cannot need a script command must not pay for.
silent() {
    local label="$1"; shift
    local co po m='ok'
    co=$( composer "$@" 2>&1 | claims ); po=$( "$ppkg" "$@" 2>&1 | claims )
    if [ -n "$co" ]; then
        m="COMPOSER SPOKE: the row's premise is wrong"; fails=$((fails+1))
        printf '%s\n' "$co" >&2
    elif [ -n "$po" ]; then
        m="DIFFERS: ppkg spoke where Composer did not"; fails=$((fails+1))
        printf '%s\n' "$po" >&2
    fi
    mark "$label" "$m"
}

# A recorded divergence: both exit codes are pinned, and ppkg's refusal must
# still name the option, so the row fails when either side CHANGES.
pinned() {
    local label="$1" want_c="$2" want_p="$3" needle="$4"; shift 4
    local ce pe m
    composer "$@" >"$work/c.out" 2>&1; ce=$?
    "$ppkg" "$@" >"$work/p.out" 2>&1; pe=$?
    if [ "$ce" != "$want_c" ] || [ "$pe" != "$want_p" ]; then
        m="CHANGED: exit composer=$ce ppkg=$pe (recorded $want_c/$want_p)"; fails=$((fails+1))
    elif ! grep -qa -- "$needle" "$work/p.out"; then
        m="CHANGED: ppkg's answer no longer says '$needle'"; fails=$((fails+1))
        cat "$work/p.out" >&2
    else
        m="diverges as recorded: exit $ce vs $pe"
    fi
    mark "$label" "$m"
}

echo "== a script is a command, and it is handed the arguments"
same "echoer x y"                       echoer x y
same "echoer, with nothing to pass"     echoer
same "middle: @additional_args"         middle a b
same "refer: a @script reference"       refer z
same "--dev is the command's, not the script's"      echoer --dev x
same "--no-dev likewise"                             echoer --no-dev x

echo
echo "== the alias names from scripts-aliases"
same "al x"                             al x
same "a2 x: the second alias"           a2 x

echo
echo "== -- hands everything after it to the script"
same "echoer -- --filter=X"             echoer -- --filter=X
same "echoer -- --help"                 echoer -- --help
same "echoer -- -q x: even a global"    echoer -- -q x
same "echoer -- --dev: even the command's own"       echoer -- --dev

echo
echo "== the working directory, which the application reads, not the command"
same "-d <dir> before the name"         -d "$work/proj" echoer d1
same "--working-dir= before the name"   --working-dir="$work/proj" echoer d2
same "-d after the name"                echoer -d "$work/proj" d3

echo
echo "== the names that are not registered"
# `install` is both a command and a script here. The command runs — and the
# script named `install` does not — while `post-install-cmd` still fires,
# because an event is dispatched by the command, not resolved as one.
same "a shadowed NAME: the command runs, the script does not"  install
same "the index lists the scripts, and the aliases"            list

echo
echo "== and the commands that must not pay for any of it"
silent "validate asks nothing of the scripts block"  validate
silent "status likewise"                             status
# `rm` is an ALIAS of a command, so the same rule holds for it: the command is
# resolved, the script of that name is neither run nor warned about.
silent "a shadowed ALIAS: rm resolves to remove"     rm --no-update --no-interaction acme/nothing

echo
echo "== recorded divergences"
# Composer: the unknown option aborts `bind()`, the exception is swallowed by
# `ignoreValidationErrors()`, and the script runs with NOTHING. MEASURED:
# `composer echoer --filter=X y` prints SCRIPTARGS[0] and exits 0.
pinned "an unknown option: dropped there, refused here" 0 2 "--filter=X" echoer --filter=X y
# This tool's usage exit is 2 where Symfony's is 1 — repo-wide, not about
# scripts; the row is here so a change to it is caught on this path too.
pinned "a word that is neither command nor script"     1 2 "nosuchthing" nosuchthing

echo
printf '%s\n' "${rows[@]}" > "$work/now.txt"
if [ "$record" = 1 ]; then
    cp "$work/now.txt" "$here/RECORDED.txt"
    echo "recorded $(wc -l < "$here/RECORDED.txt" | tr -d ' ') rows"
elif [ -f "$here/RECORDED.txt" ]; then
    if diff -u "$here/RECORDED.txt" "$work/now.txt" >"$work/diff.txt"; then
        echo "matches RECORDED.txt ($(wc -l < "$here/RECORDED.txt" | tr -d ' ') rows)"
    else
        echo "DIFFERS from RECORDED.txt:"; cat "$work/diff.txt"; fails=$((fails+1))
    fi
else
    echo "no RECORDED.txt yet — run with --record"
fi

[ "$fails" = 0 ] && echo "ok" || echo "$fails row(s) need attention"
exit $(( fails == 0 ? 0 : 1 ))
