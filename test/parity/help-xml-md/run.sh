#!/usr/bin/env bash
#
# R1 side-by-side for THE XML AND MARKDOWN DESCRIPTORS — `help <command>
# --format=xml|md` and `list --format=xml|md`, the shapes Symfony's
# `XmlDescriptor` and `MarkdownDescriptor` print.
#
# The claim is a SHAPE claim, not a byte claim ([R5]): the elements, their
# order, their nesting, their attributes and the markdown's sections and
# bullets are Symfony's, so a consumer that reads Composer's descriptor reads
# ppkg's without a change — while the VALUES are this tool's own descriptions
# and its own option sets.
#
# Three things are compared here that `test/parity/help-json/` cannot reach:
#
#   * `shortcut` versus `shortcuts`. The XML descriptor is the only one that
#     splits them: `shortcut` holds the FIRST short spelling and `shortcuts`
#     the whole `|`-joined list, written only when there is more than one.
#     `--verbose` is the one option in either tool that has three.
#   * The `<defaults>` rule, which JSON cannot express. A flag has no
#     `<defaults>` element AT ALL, a value option always has one, and an empty
#     or null default leaves it self-closed — so the absence of an element and
#     an element with no children mean different things.
#   * `Is negatable`, which markdown carries and the other two do not. It is
#     `no` on every option of both tools, because `--no-ansi` and its like are
#     separate options rather than one negatable option.
#
# And one claim that is about ppkg alone, and is the reason this suite exists
# rather than a fourth descriptor being written by eye: THE THREE DESCRIPTORS
# MUST AGREE. They are three renderings of one table, derived once in
# `describe.zig`'s `optFacts`; if `accept_value`, `is_value_required`,
# `is_multiple`, the shortcut or the default ever differ between the JSON, the
# XML and the markdown for the same option, one of the three renderings has
# grown an opinion of its own and the row below fails.
#
# Two divergences are declared rather than fixed, both carried over from the
# JSON descriptor and in both of which ppkg's metadata is the more truthful:
# `completion <shell>` and `create-project <package>` are required here and
# optional in Composer's descriptor, while `composer completion` with no shell
# exits 2 all the same.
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
# on both tools and therefore has a descriptor in all three shapes.
python3 - "$work" <<'PY'
import json, sys
json.dump({
    "name": "acme/app",
    "description": "the help-xml-md fixture",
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
