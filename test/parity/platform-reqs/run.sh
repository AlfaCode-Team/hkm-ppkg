#!/usr/bin/env bash
#
# R1 side-by-side for `check-platform-reqs` and `browse` (docs/COMPOSER-PARITY.md,
# P6). Both were 0/3 and 0/2 — neither accepted a single one of its flags — and
# behind that were two defects that gave WRONG answers rather than refusing:
#
#   * `check-platform-reqs` honoured `config.platform`, which inverts the one
#     command whose whole purpose is to ignore it and report on the MACHINE.
#     The fixture pins `config.platform.php = 7.4.0` for exactly this row: a
#     tool that reads the pin says 7.4.0, and both tools must say what `php`
#     actually is.
#   * `browse` preferred the homepage over `support.source`, where Composer's
#     `PackageInfo::getViewSourceUrl()` is `support['source'] ?? getSourceUrl()`
#     and reaches the homepage only as a fallback or under `-H`.
#
# One fixture tree is built by REAL Composer (path repositories, so no network),
# and then both tools read that same tree. A difference is therefore a reader's
# difference, never a resolver's.
#
#   ./run.sh              compare, print a table, exit non-zero on an unrecorded difference
#   ./run.sh --record     the same, and rewrite RECORDED.txt
#
# What is compared: every `-f json` document key for key, and the exit status,
# for all six flag combinations of `check-platform-reqs`; and `browse --show`
# stdout plus exit status for the url-precedence cases.
#
# What is NOT compared, and why: the text table (ppkg's own report layout, which
# names each requirement in a sentence instead of a column — declared in
# inspect.zig), and `browse` without `-s`, which spawns a browser.
#
# Needs `composer`, `php`, and a ppkg binary: $PPKG, else ../../../zig-out/bin/ppkg.
set -o pipefail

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
mkdir -p "$COMPOSER_HOME"

fails=0
rows=()
# A row where the two tools must agree. $1 label, $2 composer, $3 ppkg.
check() {
    local mark='ok'
    if [ -z "$2$3" ]; then
        # Two empty answers agree trivially. That is nothing compared, not a pass.
        mark="EMPTY on both sides: nothing was compared"; fails=$((fails + 1))
    elif [ "$2" != "$3" ]; then
        mark="DIFFERS: composer=$2 ppkg=$3"; fails=$((fails + 1))
    fi
    printf '%-52s %s\n' "$1" "$mark"
    rows+=("$(printf '%-52s %s' "$1" "$mark")")
}

# `--ignore-platform-reqs`, or the fixture's deliberately absent extension stops
# the install before there is a tree to read.
base="$work/base"
cp -R "$here/fixture" "$base"
( cd "$base" && composer update --no-progress --ignore-platform-reqs -q ) >/dev/null 2>&1 \
    || { echo "composer update failed on the fixture" >&2; exit 2; }

# JSON compared key for key, with the keys sorted, so a difference is a
# difference in the ANSWER and not in PHP's and Zig's map ordering.
norm() { php -r '$s=stream_get_contents(STDIN); $d=json_decode($s,true); if($d===null){echo "not-json"; exit;} array_walk_recursive($d,function(&$v){}); echo json_encode($d);'; }

for flags in "" "--no-dev" "--lock" "--lock --no-dev"; do
    label=${flags:-"(no flags)"}
    cj=$( cd "$base" && composer check-platform-reqs $flags -f json 2>/dev/null | norm )
    ce=$( cd "$base" && composer check-platform-reqs $flags >/dev/null 2>&1; echo $? )
    pj=$( cd "$base" && "$ppkg" check-platform-reqs $flags -f json 2>/dev/null | norm )
    pe=$( cd "$base" && "$ppkg" check-platform-reqs $flags >/dev/null 2>&1; echo $? )
    check "check-platform-reqs $label json" "$cj" "$pj"
    check "check-platform-reqs $label exit" "$ce" "$pe"
done

# The defect this fixture exists for: `config.platform.php` is 7.4.0 and both
# tools must report the interpreter's real version. A reader of the pin answers
# "7.4.0" and passes nothing else here, because the pinned 7.4.0 satisfies the
# root's `php >=8.1` only in the sense that it was never checked.
real_php=$( php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION.".".PHP_RELEASE_VERSION;' )
cver=$( cd "$base" && composer check-platform-reqs -f json 2>/dev/null \
    | php -r '$d=json_decode(stream_get_contents(STDIN),true); foreach($d as $r){ if($r["name"]==="php") echo $r["version"]; }' )
pver=$( cd "$base" && "$ppkg" check-platform-reqs -f json 2>/dev/null \
    | php -r '$d=json_decode(stream_get_contents(STDIN),true); foreach($d as $r){ if($r["name"]==="php") echo $r["version"]; }' )
check "php version reported is the MACHINE's" "$cver" "$pver"
check "and it is this interpreter, not the pin" "$real_php" "$pver"

# A `provide` settles a platform requirement before the runtime is asked, and
# both tools must say which package answered.
cprov=$( cd "$base" && composer check-platform-reqs -f json 2>/dev/null \
    | php -r '$d=json_decode(stream_get_contents(STDIN),true); foreach($d as $r){ if($r["name"]==="ext-nosuchext") echo $r["status"]."|".$r["provider"]; }' )
pprov=$( cd "$base" && "$ppkg" check-platform-reqs -f json 2>/dev/null \
    | php -r '$d=json_decode(stream_get_contents(STDIN),true); foreach($d as $r){ if($r["name"]==="ext-nosuchext") echo $r["status"]."|".$r["provider"]; }' )
check "a provided extension names its provider" "$cprov" "$pprov"

# No vendor dir: Composer falls back to the lock rather than reporting an empty
# tree as clean, and the exit code is the lock's answer, not 0.
novendor="$work/novendor"
cp -R "$base" "$novendor"
rm -rf "$novendor/vendor"
cj=$( cd "$novendor" && composer check-platform-reqs -f json 2>/dev/null | norm )
pj=$( cd "$novendor" && "$ppkg" check-platform-reqs -f json 2>/dev/null | norm )
ce=$( cd "$novendor" && composer check-platform-reqs >/dev/null 2>&1; echo $? )
pe=$( cd "$novendor" && "$ppkg" check-platform-reqs >/dev/null 2>&1; echo $? )
check "no vendor/ falls back to the lock, json" "$cj" "$pj"
check "no vendor/ falls back to the lock, exit" "$ce" "$pe"

# An unrecognised --format is NOT refused: `printTable` branches on
# `'json' === $format` and nothing else, so anything else renders the text
# table and exits with the requirement status. This file refused it for a
# release, inferring the behaviour from `search` and `show`, which do validate.
cf=$( cd "$base" && composer check-platform-reqs -f xml >/dev/null 2>&1; echo $? )
pf=$( cd "$base" && "$ppkg" check-platform-reqs -f xml >/dev/null 2>&1; echo $? )
check "check-platform-reqs -f xml is not refused" "$cf" "$pf"
cfj=$( cd "$base" && composer check-platform-reqs -f xml 2>/dev/null | norm )
pfj=$( cd "$base" && "$ppkg" check-platform-reqs -f xml 2>/dev/null | norm )
check "and -f xml is not JSON either" "${cfj:-empty}" "${pfj:-empty}"

# ── browse ───────────────────────────────────────────────────────────────────
# `support.source` first, the homepage only under -H or as a fallback, and a
# package with neither is refused with Composer's own two sentences.
for spec in \
    "acme/plain|--show" \
    "acme/plain|-H --show" \
    "acme/plain|-Hs" \
    "acme/poly|--show" \
    "acme/nourl|--show" \
    "acme/nourl|-H --show" \
    "no/suchpkg|--show" \
    "acme/plain acme/nourl|--show"
do
    pkgs=${spec%%|*}; flags=${spec##*|}
    cout=$( cd "$base" && composer browse $flags $pkgs 2>/dev/null | tr '\n' ' ' )
    pout=$( cd "$base" && "$ppkg" browse $flags $pkgs 2>/dev/null | tr '\n' ' ' )
    cexit=$( cd "$base" && composer browse $flags $pkgs >/dev/null 2>&1; echo $? )
    pexit=$( cd "$base" && "$ppkg" browse $flags $pkgs >/dev/null 2>&1; echo $? )
    check "browse $flags $pkgs" "${cout:-(none)}" "${pout:-(none)}"
    check "browse $flags $pkgs exit" "$cexit" "$pexit"
done

# A package with no url at all: both warn, on stderr, with the same words.
cwarn=$( cd "$base" && composer browse --show acme/nourl 2>&1 >/dev/null | grep -o 'Invalid or missing.*' )
pwarn=$( cd "$base" && "$ppkg" browse --show acme/nourl 2>&1 >/dev/null | grep -o 'Invalid or missing.*' )
check "browse warns in Composer's words" "$cwarn" "$pwarn"

# No package named: the root package, and Composer says so before trying.
croot=$( cd "$base" && composer browse --show 2>&1 >/dev/null | grep -o 'No package specified.*' )
proot=$( cd "$base" && "$ppkg" browse --show 2>&1 >/dev/null | grep -o 'No package specified.*' )
check "browse with no package names the root" "$croot" "$proot"
croot_out=$( cd "$base" && composer browse --show 2>/dev/null )
proot_out=$( cd "$base" && "$ppkg" browse --show 2>/dev/null )
check "and prints the root's own homepage" "$croot_out" "$proot_out"

printf '\n%d row(s), %d unrecorded difference(s)\n' "${#rows[@]}" "$fails"
if [ "$record" = 1 ]; then
    { printf '# Rewritten by ./run.sh --record. Composer: %s\n\n' "$(composer --version 2>/dev/null | head -1)"
      printf '%s\n' "${rows[@]}"; } > "$here/RECORDED.txt"
    echo "recorded to $here/RECORDED.txt"
fi
[ "$fails" = 0 ] || exit 1
