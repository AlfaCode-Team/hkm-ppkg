#!/usr/bin/env bash
#
# R1 side-by-side for THE SCREEN-ONLY COMMANDS — `list`, `about`, `help`, the
# bare screen, and `global` as a prefix in front of them.
#
# These are the commands that print and do nothing else, and they were the last
# place in this tool where an argument could be DROPPED. Until 2026-12-26
# `ppkg list --no-such-flag` exited 0: the branch rendered its screen and never
# looked at what followed. Every other command of this tool exits 2 for an
# unknown option, and Composer exits 1 — so the one command a newcomer types
# first taught them the wrong thing about all the rest.
#
# What this suite pins, each of it measured against composer 2.11.4:
#
#   * `list`, `about` and the bare screen refuse an unknown option, where they
#     used to drop it. Composer exits 1 with *The "--x" option does not exist*;
#     this exits 2, the repo-wide usage code (Part 5).
#   * `help` does NOT refuse one, and that is parity rather than an oversight:
#     MEASURED, `composer help --no-such-flag` exits 0 and prints the screen.
#     Symfony's HelpCommand is bound with validation errors ignored.
#   * Composer's `--format`, `--raw` and `--short` are REAL options on `list`
#     and `help`. All four of Symfony's `--format` shapes are answered here
#     too — `json` since 2026-12-26 and `xml` and `md` the same day — and
#     `test/parity/help-json/` and `test/parity/help-xml-md/` compare each
#     descriptor's shape against Composer's group by group. `--raw` and
#     `--short` landed the same day: `--raw` prints the command table with no
#     frame round it (and on `help <cmd>` the same sections undecorated), and
#     `--short` reaches the three machine shapes, which is the only place
#     Composer honours it either — MEASURED, `composer list --short` is
#     byte-identical to `composer list`, because Symfony's text descriptor
#     never reads the option.
#   * The spelling of the default is Symfony's `txt`, NOT `show -f`'s `text`:
#     `composer list --format=text` exits 1 and this one says which to use.
#   * The global flags reach the BARE screen. `composer -q` prints nothing;
#     this printed all 103 lines of the index, because the flags were applied
#     on the way to a command and the bare screen is not one.
#   * An EMPTY argument is not the command word — `composer ""` prints the
#     index, and this answered "Unknown subcommand ''" until the same day.
#   * A positional is refused too — this tool has no command namespaces for
#     `list` to filter by, and `about` never took one.
#
# The fixture requires nothing, and packagist is off, so no row touches the
# network.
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
mkdir -p "$COMPOSER_HOME" "$work/proj" "$work/other"

python3 - "$work" <<'PY'
import json, sys
work = sys.argv[1]
for d, name in (("proj", "acme/app"), ("other", "acme/other")):
    json.dump({
        "name": name,
        "description": "the screen-commands fixture",
        "license": "MIT",
        "scripts": {"only-here": "echo hi"} if d == "other" else {},
        "repositories": [{"packagist.org": False}],
    }, open(f"{work}/{d}/composer.json", "w"), indent=4)
PY

cd "$work/proj" || exit 2

fails=0
rows=()
mark() { printf '%-58s %s\n' "$1" "$2"; rows+=("$(printf '%-58s %s' "$1" "$2")"); }

# Both tools answer with the same exit status, and both actually printed a
# screen. The screens themselves differ — they describe different tools — so
# the claim compared is "answered, and answered the same way", not the text.
agree() {
    local label="$1"; shift
    local ce pe cn pn m='ok'
    composer "$@" >"$work/c.out" 2>&1; ce=$?
    "$ppkg"   "$@" >"$work/p.out" 2>&1; pe=$?
    cn=$(wc -l < "$work/c.out" | tr -d ' '); pn=$(wc -l < "$work/p.out" | tr -d ' ')
    if [ "$ce" != "$pe" ]; then
        m="DIFFERS: exit composer=$ce ppkg=$pe"; fails=$((fails+1))
    elif [ "$cn" -lt 3 ] || [ "$pn" -lt 3 ]; then
        m="EMPTY: composer=$cn ppkg=$pn lines, so nothing was compared"; fails=$((fails+1))
    else
        m="both exit $ce, both print a screen"
    fi
    mark "$label" "$m"
}

# Both tools exit the same way and both print valid JSON. The CONTENTS differ
# by design — they describe different tools — so the shape comparison lives in
# `test/parity/help-json/`; the claim here is only that both answered, in this
# spelling.
json_ok() {
    local label="$1"; shift
    local ce pe cv pv m='ok'
    composer "$@" >"$work/c.out" 2>/dev/null; ce=$?
    "$ppkg"   "$@" >"$work/p.out" 2>/dev/null; pe=$?
    cv=$(python3 -I -c 'import json,sys; json.load(open(sys.argv[1]))' "$work/c.out" 2>/dev/null && echo yes || echo no)
    pv=$(python3 -I -c 'import json,sys; json.load(open(sys.argv[1]))' "$work/p.out" 2>/dev/null && echo yes || echo no)
    if [ "$ce" != "$pe" ]; then
        m="DIFFERS: exit composer=$ce ppkg=$pe"; fails=$((fails+1))
    elif [ "$cv" != yes ] || [ "$pv" != yes ]; then
        m="NOT JSON: composer=$cv ppkg=$pv"; fails=$((fails+1))
    else
        m="both exit $ce, both print JSON"
    fi
    mark "$label" "$m"
}

# Neither tool writes a byte to STDOUT. This is what `-q` is for, and the row
# exists because the bare screen used to ignore it.
quiet() {
    local label="$1"; shift
    local ce pe cn pn m='ok'
    composer "$@" >"$work/c.out" 2>/dev/null; ce=$?
    "$ppkg"   "$@" >"$work/p.out" 2>/dev/null; pe=$?
    cn=$(wc -c < "$work/c.out" | tr -d ' '); pn=$(wc -c < "$work/p.out" | tr -d ' ')
    if [ "$ce" != "$pe" ]; then
        m="DIFFERS: exit composer=$ce ppkg=$pe"; fails=$((fails+1))
    elif [ "$cn" != 0 ] || [ "$pn" != 0 ]; then
        m="SPOKE: composer=$cn ppkg=$pn bytes on stdout"; fails=$((fails+1))
    else
        m="silent on both, exit $ce"
    fi
    mark "$label" "$m"
}

# Both tools exit the same way and both print a document a real XML parser
# accepts. As with `json_ok`, the CONTENTS differ by design; the structural
# comparison lives in `test/parity/help-xml-md/`.
xml_ok() {
    local label="$1"; shift
    local ce pe cv pv m='ok'
    composer "$@" >"$work/c.out" 2>/dev/null; ce=$?
    "$ppkg"   "$@" >"$work/p.out" 2>/dev/null; pe=$?
    cv=$(python3 -I -c 'import sys,xml.etree.ElementTree as E; E.parse(sys.argv[1])' "$work/c.out" 2>/dev/null && echo yes || echo no)
    pv=$(python3 -I -c 'import sys,xml.etree.ElementTree as E; E.parse(sys.argv[1])' "$work/p.out" 2>/dev/null && echo yes || echo no)
    if [ "$ce" != "$pe" ]; then
        m="DIFFERS: exit composer=$ce ppkg=$pe"; fails=$((fails+1))
    elif [ "$cv" != yes ] || [ "$pv" != yes ]; then
        m="NOT XML: composer=$cv ppkg=$pv"; fails=$((fails+1))
    else
        m="both exit $ce, both print XML"
    fi
    mark "$label" "$m"
}

# Both tools print the bare command table: every line is `name`, two or more
# spaces, then a description, and no line carries a frame glyph or an escape.
raw_table() {
    local label="$1"; shift
    local ce pe cbad pbad m='ok'
    composer "$@" >"$work/c.out" 2>/dev/null; ce=$?
    "$ppkg"   "$@" >"$work/p.out" 2>/dev/null; pe=$?
    cbad=$(grep -cvE '^[A-Za-z0-9:_-]+ {2,}[^ ].*$' "$work/c.out")
    pbad=$(grep -cvE '^[A-Za-z0-9:_-]+ {2,}[^ ].*$' "$work/p.out")
    if [ "$ce" != "$pe" ]; then
        m="DIFFERS: exit composer=$ce ppkg=$pe"; fails=$((fails+1))
    elif [ "$cbad" != 0 ] || [ "$pbad" != 0 ]; then
        m="NOT A TABLE: composer=$cbad ppkg=$pbad stray line(s)"; fails=$((fails+1))
        grep -nvE '^[A-Za-z0-9:_-]+ {2,}[^ ].*$' "$work/p.out" | head -3 >&2
    else
        m="both exit $ce, both a bare table ($(wc -l < "$work/c.out" | tr -d ' ')/$(wc -l < "$work/p.out" | tr -d ' ') rows)"
    fi
    mark "$label" "$m"
}

# Both tools still print the screen, and neither puts a frame or an escape
# sequence anywhere in it.
undecorated() {
    local label="$1"; shift
    local ce pe cn pn m='ok'
    composer "$@" >"$work/c.out" 2>/dev/null; ce=$?
    "$ppkg"   "$@" >"$work/p.out" 2>/dev/null; pe=$?
    cn=$(wc -l < "$work/c.out" | tr -d ' '); pn=$(wc -l < "$work/p.out" | tr -d ' ')
    if [ "$ce" != "$pe" ]; then
        m="DIFFERS: exit composer=$ce ppkg=$pe"; fails=$((fails+1))
    elif [ "$cn" -lt 3 ] || [ "$pn" -lt 3 ]; then
        m="EMPTY: composer=$cn ppkg=$pn lines"; fails=$((fails+1))
    elif grep -qa -e $'\xe2\x94\x82' -e $'\x1b' "$work/p.out"; then
        m="FRAMED: ppkg still draws a gutter or an escape under --raw"; fails=$((fails+1))
    else
        m="both exit $ce, both undecorated"
    fi
    mark "$label" "$m"
}

# A pinned pair of exit codes, plus the words ppkg's answer must still carry.
# Fails when EITHER side changes, which is the point: a divergence that stops
# being true should break the suite, not sit in a doc.
pinned() {
    local label="$1" want_c="$2" want_p="$3" needle="$4"; shift 4
    local ce pe m
    composer "$@" >"$work/c.out" 2>&1; ce=$?
    "$ppkg"   "$@" >"$work/p.out" 2>&1; pe=$?
    if [ "$ce" != "$want_c" ] || [ "$pe" != "$want_p" ]; then
        m="CHANGED: exit composer=$ce ppkg=$pe (recorded $want_c/$want_p)"; fails=$((fails+1))
    elif ! grep -qa -- "$needle" "$work/p.out"; then
        m="CHANGED: ppkg's answer no longer says '$needle'"; fails=$((fails+1))
        cat "$work/p.out" >&2
    elif [ "$ce" = "$pe" ]; then
        m="agrees, and ppkg names it: exit $ce"
    else
        m="diverges as recorded: exit $ce vs $pe"
    fi
    mark "$label" "$m"
}

echo "== the screens still print"
# An empty argument IS the command name on both tools, and it names the default
# command — so `composer ""` prints the index, and `composer "" list` exits 1
# because `list` became that screen's ARGUMENT rather than the command. This
# answered "Unknown subcommand ''" to the first until 2026-12-26. A wrapper
# writing `ppkg "$CMD"` with the variable unset is how it is reached.
agree "an empty argument, alone"                ""
agree "list"                                    list
agree "about"                                   about
agree "help, with no argument"                  help
agree "help show"                               help show
agree "-h show: the same screen"                -h show
agree "list --: nothing follows the terminator" list --
agree "-- alone"                                --
agree "global list"                             global list
agree "-d <dir>: another project's screen"      -d "$work/other" list

echo
echo "== -q reaches the bare screen, which is not a command"
quiet "the bare screen under -q"                -q
quiet "list under -q"                           -q list
quiet "about under -q"                          -q about

echo
echo "== an unknown option is refused, where it used to be dropped"
# Composer: 1, with *The "--no-such-flag" option does not exist*. This: 2, the
# repo's usage code. Both name the option, which is the part that matters.
pinned "list"                   1 2 "--no-such-flag"  list --no-such-flag
pinned "about"                  1 2 "--no-such-flag"  about --no-such-flag
pinned "the bare screen"        1 2 "--no-such-flag"  --no-such-flag
# `global` is a prefix, so the refusal is the forwarded command's, in either
# position — and with no command at all it is the bare screen's.
pinned "global, before the command" 1 2 "--no-such-flag"  global --no-such-flag about
pinned "global, after the command"  1 2 "--no-such-flag"  global about --no-such-flag
pinned "global, with no command"    1 2 "--no-such-flag"  global --no-such-flag

echo
echo "== help does NOT refuse one, and that is parity"
pinned "help --no-such-flag: dropped on both sides" 0 0 "ppkg" help --no-such-flag

echo
echo "== a positional, which neither screen takes"
pinned "about extra"            1 2 "extra"  about extra
pinned "list extra"             1 2 "extra"  list extra
pinned "list -- extra"          1 2 "extra"  list -- extra
# `"" list` resolves the EMPTY word to the bare screen, which leaves `list` as
# its argument on both tools — not as the command.
pinned "an empty argument, then a word"  1 2 "list"  "" list

echo
echo "== --format=json is answered: the descriptor landed 2026-12-26"
# `test/parity/help-json/` compares the SHAPE of what these print against
# Composer's, group by group; these rows only pin that they are answered at all,
# in every spelling, and that the two ways into one descriptor agree.
json_ok "list --format=json"                      list --format=json
json_ok "help --format=json"                      help --format=json
json_ok "help show --format=json"                 help show --format=json
json_ok "show -h --format=json"                   show -h --format=json
json_ok "the bare screen --format=json"           --format=json
# Symfony's spelling of the default, which is NOT `show -f`'s `text`.
agree "list --format=txt"                       list --format=txt
agree "--format txt, as a separate argument"    list --format txt

echo
echo "== --format=xml and --format=md are answered too, as of the same day"
# `test/parity/help-xml-md/` compares these element for element and bullet for
# bullet; these rows pin that both tools answer, and that what ppkg prints for
# `xml` is a document a real parser accepts rather than angle brackets.
xml_ok "list --format=xml"                        list --format=xml
xml_ok "help show --format=xml"                   help show --format=xml
xml_ok "the bare screen --format=xml"             --format=xml
agree "list --format=md"                        list --format=md
agree "help show --format=md"                   help show --format=md
agree "--format md, as a separate argument"     help show --format md

echo
echo "== --raw drops the frame, and --short the definitions"
# `--raw` on the command index is a TABLE on both tools: one row per command,
# a name, at least two spaces, then a description — and nothing else, no
# banner and no headings. The names differ because the tools differ; the shape
# is what is compared, and that it carries no decoration at all.
raw_table "list --raw"                          list --raw
raw_table "the bare screen --raw"               --raw
raw_table "--raw --short together"              list --raw --short
# On `help <cmd>` it is the same sections with nothing drawn around them, so
# the claim is that both still print a screen and neither draws a frame.
undecorated "help show --raw"                   help show --raw
# `--short` on the TEXT screen does nothing on either tool. The row exists
# because that is a claim about Composer that is easy to get wrong: Symfony
# registers the option on `list` and its text descriptor never reads it.
agree "list --short, which changes nothing"     list --short
# `show -f text` is accepted; `list --format=text` is not, on EITHER tool —
# Symfony's spelling here is `txt`, and this says so rather than guessing.
pinned "list --format=text"     1 2 "txt"       list --format=text
# A required value: nothing after it, and an option after it, are both refused.
pinned "list --format (no value)" 1 2 "requires a value" list --format

echo
printf '%s\n' "${rows[@]}" > "$work/now.txt"
if [ "$record" = 1 ]; then
    cp "$work/now.txt" "$here/RECORDED.txt"
    echo "recorded $(wc -l < "$here/RECORDED.txt" | tr -d ' ') rows"
elif [ -f "$here/RECORDED.txt" ]; then
    if ! diff -u "$here/RECORDED.txt" "$work/now.txt" >"$work/diff.txt"; then
        echo "RECORDED.txt no longer matches:" >&2
        cat "$work/diff.txt" >&2
        fails=$((fails+1))
    else
        echo "matches RECORDED.txt ($(wc -l < "$here/RECORDED.txt" | tr -d ' ') rows)"
    fi
else
    echo "no RECORDED.txt yet — run with --record" >&2
    fails=$((fails+1))
fi

[ "$fails" = 0 ] && { echo "ok"; exit 0; }
echo "$fails row(s) need attention" >&2
exit 1
