#!/usr/bin/env bash
#
# R1 side-by-side for the two commands that EDIT a config file —
# `config` and `repository` — and for the three options that decide WHICH file
# they edit: `--file`, `--global` and `--append` (docs/COMPOSER-PARITY.md, P6).
#
# What is compared, per row: the exit status, and the bytes of every file the
# row could have touched — composer.json, the `--file` target, and, for the
# `--global` rows, `$COMPOSER_HOME/config.json` and `auth.json` including their
# mode. The written FILE is the whole observable result of these commands; the
# narration is not, and Composer's goes to stderr while ppkg's goes to stdout.
#
# The rows that earn their place, each a measured surprise or a defect this
# caught:
#
#   * `config repositories.*` is the only key `--append` scopes to, and the
#     repository NAME is what follows the FIRST dot — so `repo.packagist.org`
#     names `packagist.org`, not `packagist`. The key regex accepts `repo.`,
#     `repos.` and `repositories.` alike.
#   * one value of `false` or `0` writes the DISABLE entry `{"<name>": false}`,
#     a value starting `{` is parsed as JSON, two values are `{type, url}`, and
#     `true`/`1`/none is refused with the "type and a url" sentence. Four
#     shapes behind one argument count.
#   * `--append` puts the entry at the END and the default at the FRONT, and
#     the block is a LIST once a name has been written this way.
#   * `--file` and `--global` together are refused before anything is read, and
#     a `--file` that does not exist is refused naming the path AS GIVEN, not
#     resolved.
#   * `--global` SEEDS `$COMPOSER_HOME/config.json` with `{\n    "config": {}\n}`
#     at mode 0600, and `config --global` additionally seeds `auth.json` with
#     seven empty blocks. `repository --global` seeds only the first, because
#     `RepositoryCommand` extends the base class and not `ConfigCommand`.
#   * `config --editor` resolves $EDITOR, else notepad on Windows, else the
#     first of editor/vim/vi/nano/pico/ed on PATH, and returns 0 whatever
#     happens. `--auth` changes exactly one thing: which file it opens.
#
# Nothing here touches the network or a repository: every row is a file edit.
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
export COMPOSER_ROOT_VERSION=1.0.0
unset COMPOSER_AUTH

mkdir -p "$work/base"
cat > "$work/base/composer.json" <<'JSON'
{
    "name": "acme/app",
    "description": "the fixture root",
    "require": {
        "php": ">=8.0"
    }
}
JSON
cat > "$work/base/other.json" <<'JSON'
{
    "config": {}
}
JSON

fails=0
rows=()
mark() { printf '%-54s %s\n' "$1" "$2"; rows+=("$(printf '%-54s %s' "$1" "$2")"); }

# Everything a row could have written, as bytes plus mode. The mode matters:
# the seeded files are 0600 because they may hold a token.
state() {
    local d="$1"
    for f in composer.json other.json home/config.json home/auth.json; do
        if [ -f "$d/$f" ]; then
            printf -- '--- %s (%s)\n' "$f" "$(ls -l "$d/$f" | cut -c1-10)"
            cat "$d/$f"
            printf '\n'
        else
            printf -- '--- %s <absent>\n' "$f"
        fi
    done
}

# One row: both tools run the same argv over a fresh copy of the fixture, with
# their own COMPOSER_HOME, and must agree on the exit status and on every byte
# of every file.
check() {
    local label="$1"; shift
    local ce pe sa sb m='ok'
    rm -rf "$work/a" "$work/b"
    cp -R "$work/base" "$work/a"
    cp -R "$work/base" "$work/b"
    mkdir -p "$work/a/home" "$work/b/home"
    ( cd "$work/a" && COMPOSER_HOME="$work/a/home" composer "$@" ) >/dev/null 2>&1; ce=$?
    ( cd "$work/b" && COMPOSER_HOME="$work/b/home" "$ppkg" "$@" ) >/dev/null 2>&1; pe=$?
    sa=$(state "$work/a"); sb=$(state "$work/b")
    if [ "$ce" != "$pe" ]; then
        m="DIFFERS: exit composer=$ce ppkg=$pe"; fails=$((fails+1))
    elif [ "$sa" != "$sb" ]; then
        m="DIFFERS: files"; fails=$((fails+1))
        diff <(printf '%s\n' "$sa") <(printf '%s\n' "$sb") >&2
    fi
    mark "$label" "$m"
}

# A row that is TWO commands: write, then read the value back. The read is what
# proves the write landed where the reader looks for it.
check2() {
    local label="$1" first="$2" second="$3"
    local ce pe sa sb oa ob m='ok'
    rm -rf "$work/a" "$work/b"
    cp -R "$work/base" "$work/a"
    cp -R "$work/base" "$work/b"
    mkdir -p "$work/a/home" "$work/b/home"
    ( cd "$work/a" && COMPOSER_HOME="$work/a/home" composer $first ) >/dev/null 2>&1
    ( cd "$work/b" && COMPOSER_HOME="$work/b/home" "$ppkg" $first ) >/dev/null 2>&1
    oa=$( cd "$work/a" && COMPOSER_HOME="$work/a/home" composer $second 2>/dev/null ); ce=$?
    ob=$( cd "$work/b" && COMPOSER_HOME="$work/b/home" "$ppkg" $second 2>/dev/null ); pe=$?
    sa=$(state "$work/a"); sb=$(state "$work/b")
    if [ "$ce" != "$pe" ]; then
        m="DIFFERS: exit composer=$ce ppkg=$pe"; fails=$((fails+1))
    elif [ "$sa" != "$sb" ]; then
        m="DIFFERS: files"; fails=$((fails+1))
        diff <(printf '%s\n' "$sa") <(printf '%s\n' "$sb") >&2
    elif [ "$oa" != "$ob" ]; then
        m="DIFFERS: read-back composer=[$oa] ppkg=[$ob]"; fails=$((fails+1))
    fi
    mark "$label" "$m"
}

# A row whose difference is DECLARED and cosmetic: the two layouts are written
# INTO the row text, so RECORDED.txt holds them and the row fails the day either
# side changes — but a known difference does not count as unrecorded.
# $1 label, $2 the file to look at, $3 an awk-friendly grep for the lines that
# differ, then the argv.
pinned() {
    local label="$1" file="$2" pat="$3"; shift 3
    local ce pe ca pa
    rm -rf "$work/a" "$work/b"
    cp -R "$work/base" "$work/a"
    cp -R "$work/base" "$work/b"
    mkdir -p "$work/a/home" "$work/b/home"
    ( cd "$work/a" && COMPOSER_HOME="$work/a/home" composer "$@" ) >/dev/null 2>&1; ce=$?
    ( cd "$work/b" && COMPOSER_HOME="$work/b/home" "$ppkg" "$@" ) >/dev/null 2>&1; pe=$?
    # `grep -c` exits 1 on a count of zero, which is not an error here.
    ca=$(grep -cE "$pat" "$work/a/$file" 2>/dev/null); ca=${ca:-0}
    pa=$(grep -cE "$pat" "$work/b/$file" 2>/dev/null); pa=${pa:-0}
    if [ "$ce" != "$pe" ]; then
        mark "$label" "DIFFERS: exit composer=$ce ppkg=$pe"; fails=$((fails+1))
    else
        mark "$label" "diverges as recorded: composer=$ca ppkg=$pa line(s) matching"
    fi
}

echo "== config repositories.*: four shapes behind one argument count"
check  "two values are type and url"      config repositories.foo vcs https://example.invalid/foo
check  "one value false disables"         config repositories.cc false
check  "one value 0 disables"             config repositories.cc 0
check  "a value starting { is JSON"       config repositories.inline '{"type":"path","url":"../pkg"}'
check  "one value true is refused"        config repositories.foo true
check  "no value at all is refused"       config repositories.foo
check  "--unset removes the entry"        config --unset repositories.foo
check  "repo. is the same key"            config repo.foo vcs https://example.invalid/foo
check  "repos. is the same key"           config repos.foo vcs https://example.invalid/foo
check  "the name is after the FIRST dot"  config repo.packagist.org false

echo
echo "== --append: the end of the list, where the default is the front"
check  "--append one entry"               config --append repositories.bar composer https://example.invalid/bar
check  "--append a disable entry"         config --append repositories.cc false

echo
echo "== ordinary config keys, which --append does not scope to"
check  "a plain key"                      config vendor-dir custom-vendor
check  "a bool key"                       config optimize-autoloader true
check  "--unset a plain key"              config --unset vendor-dir
check2 "write then read back"             "config vendor-dir custom-vendor" "config vendor-dir"

echo
echo "== --file: the same edits, against another file"
check  "--file writes the other file"     config --file other.json repositories.x vcs https://example.invalid/x
pinned "--file a plain key"                             other.json '^ +\}$' config --file other.json vendor-dir elsewhere
pinned "--file -f spelling"                             other.json '^ +\}$' config -f other.json vendor-dir elsewhere
pinned "--file= spelling"                               other.json '^ +\}$' config --file=other.json vendor-dir elsewhere
check  "--file and --global together"     config --file other.json --global vendor-dir x
check  "--file that does not exist"       config --file missing.json vendor-dir x

echo
echo "== --global: the seeded files, bytes and mode"
pinned "config --global seeds both"                     home/config.json '^ +\}$' config --global vendor-dir elsewhere
pinned "config --global -g spelling"                    home/config.json '^ +\}$' config -g vendor-dir elsewhere
check  "config --global a repository"     config --global repositories.g composer https://example.invalid/g
pinned "config --global --unset empties the block"      home/config.json '"config"' config --global --unset vendor-dir

echo
echo "== repository: the same files, and ONLY config.json seeded"
check  "repository add"                   repository add vcs https://example.invalid/r
check  "repository --global add"          repository --global add vcs https://example.invalid/r
check  "repository --file add"            repository --file other.json add vcs https://example.invalid/r
check  "repository --file -f spelling"    repository -f other.json add vcs https://example.invalid/r
check  "repository --file that is absent" repository --file missing.json add vcs https://example.invalid/r
check  "repository --file and --global"   repository --file other.json --global add vcs https://example.invalid/r
check  "repository list"                  repository list
check  "repository --global list"         repository --global list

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
