#!/usr/bin/env bash
#
# R1 side-by-side for THE JSON DESCRIPTOR — `help <command> --format=json` and
# `list --format=json`, the shape Symfony's `JsonDescriptor` prints.
#
# The claim this suite checks is a SHAPE claim, not a byte claim ([R5]): the
# keys, their order, their types and the nesting are Symfony's, so a consumer
# that reads Composer's help JSON reads ppkg's without a change — while the
# VALUES are this tool's own descriptions and its own option sets.
#
# What that leaves comparable is the STRUCTURE of each option and argument, and
# that is exactly where a hand-written table can be wrong in a way no screen
# reveals. Composer's descriptor walks the `InputDefinition` objects that parse
# the argv, so it cannot disagree with its own parser; ppkg's walks a table, so
# it can. The first run of this comparison found 48 differences across 649
# shared groups, and six were real defects rather than divergences:
#
#   * `--ansi` defaulted to false where Symfony has null — it is a TRI-STATE,
#     and null is "decide for yourself";
#   * `--bump-after-update`, whose value is optional, defaulted to null where
#     Symfony has false: not given at all and given with no value differ;
#   * `suggests --list` printed `-l`, which the parser REFUSES;
#   * `validate --with-dependencies` printed `-w`, where the parser takes `-A`;
#   * `show` printed `-a` for `--all` AND for `--available`, one letter for two
#     options, where the parser gives it to `--available` as Composer does;
#   * `outdated --patch-only` and `search --type` hid the letters `-p` and
#     `-t`, which the parser has always taken.
#
# A seventh came out of the same pass without being visible here: `ownShorts`,
# the cluster table, lacked `f` for `install` and `init`, so `ppkg install -fo`
# answered "Unknown option '-f'" where `-f -o` worked and `composer install
# -fo` is accepted. `src/cli.zig`'s "every short letter a help screen prints"
# test now holds all three tables — screen, cluster table, parser — together.
#
# Two divergences are pinned rather than fixed, and in both ppkg's metadata is
# the more truthful: `completion <shell>` and `create-project <package>` are
# `is_required: true` here and `false` in Composer's JSON, while `composer
# completion` with no shell exits 2 all the same.
#
# `--short`, which shortens the JSON as well as the other two shapes, is
# compared in `test/parity/help-xml-md/` rather than here: it is ONE option
# across three descriptors, and the claim worth checking is that all three
# shorten the same way.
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

# A project with one script and one alias for it, because a script is a command
# on both tools and therefore has a descriptor too.
python3 - "$work" <<'PY'
import json, sys
json.dump({
    "name": "acme/app",
    "description": "the help-json fixture",
    "license": "MIT",
    "scripts": {"mytask": "echo hi"},
    "scripts-descriptions": {"mytask": "does a thing"},
    "scripts-aliases": {"mytask": ["mt"]},
    "repositories": [{"packagist.org": False}],
}, open(f"{sys.argv[1]}/proj/composer.json", "w"), indent=4)
PY

cd "$work/proj" || exit 2
python3 -I "$here/compare.py" "$ppkg" > "$work/now.txt" 2>"$work/err.txt"
status=$?
cat "$work/err.txt" >&2
[ "$status" = 0 ] || { echo "the comparison itself failed; see above" >&2; exit 2; }
cat "$work/now.txt"

fails=0
if [ "$record" = 1 ]; then
    cp "$work/now.txt" "$here/RECORDED.txt"
    echo "recorded $(wc -l < "$here/RECORDED.txt" | tr -d ' ') rows"
elif [ -f "$here/RECORDED.txt" ]; then
    if ! diff -u "$here/RECORDED.txt" "$work/now.txt" >"$work/diff.txt"; then
        echo "RECORDED.txt no longer matches:" >&2
        cat "$work/diff.txt" >&2
        fails=1
    else
        echo "matches RECORDED.txt ($(wc -l < "$here/RECORDED.txt" | tr -d ' ') rows)"
    fi
else
    echo "no RECORDED.txt yet — run with --record" >&2
    fails=1
fi

grep -q "UNRECORDED" "$work/now.txt" && fails=1
[ "$fails" = 0 ] && { echo "ok"; exit 0; }
echo "needs attention" >&2
exit 1
