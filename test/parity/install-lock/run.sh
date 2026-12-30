#!/usr/bin/env bash
#
# R1 side-by-side: does `install` install what the lock says?
# (docs/COMPOSER-PARITY.md, P6)
#
# Two questions, one command. The first is whether the LOCK answers the
# manifest, and it is what the first 29 rows are. The second is whether the TREE
# holds what the lock says — the last 43 rows, added 2026-12-30, which also
# carry what `--dry-run`, `ppkg status` and `--download-only` do about the same
# tree; their own sections below have the reasoning, the fixtures and the
# history each row is built from.
#
# `ppkg install` read the lock and nothing else. It never opened composer.json,
# so a requirement added by hand, or a constraint widened after a merge, was
# installed around rather than reported — the lock's packages went in, the
# missing one did not, and the exit status said everything was fine. Composer
# refuses that tree and exits 4. `ppkg validate` already had the two sentences
# for it; `install`, the command CI runs, did not ask.
#
# Both halves of Composer's check are measured here, and they are INDEPENDENT:
#
#   * the `content-hash` no longer describing the manifest is a WARNING, on
#     both sides, and on its own never a refusal;
#   * a requirement the lock cannot answer is a REFUSAL, and stays one when the
#     hash has been hand-corrected so no warning is printed at all.
#
# The fixture is two PATH repositories, so every row runs with no network and a
# difference is a reader's difference rather than a resolver's. Each row gives
# the two tools their OWN copy of the same baseline tree, so neither sees what
# the other did.
#
# What is compared by the lock-against-manifest rows: the exit status, and the
# `- Required …` sentences byte for byte after the gutter is stripped.
#
# What is NOT compared, and why: the stale-lock warning's TEXT, because ppkg
# names its own command in it (`ppkg update`, not `composer update`), as it does
# in every message it adapts; its PRESENCE is compared, which is the part that
# is a behaviour. And the surrounding report layout, which is ppkg's own.
#
#   ./run.sh              compare, print a table, exit non-zero on an unrecorded difference
#   ./run.sh --record     the same, and rewrite RECORDED.txt
#
# The `--download-only` rows serve their dist from a local `php -S` on
# 127.0.0.1:8215, because the flag's product is a warm cache and a `file://`
# dist is never fetched. Nothing here leaves the loopback.
#
# Needs `composer`, `php`, `python3`, `curl`, and a ppkg binary: $PPKG, else
# ../../../zig-out/bin/ppkg.
set -o pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ppkg=${PPKG:-$here/../../../zig-out/bin/ppkg}
record=0
[ "${1:-}" = "--record" ] && record=1

for tool in composer php python3 curl; do
    command -v "$tool" >/dev/null || { echo "need $tool on PATH" >&2; exit 2; }
done
[ -x "$ppkg" ] || { echo "no ppkg binary at $ppkg — run 'zig build' first, or set \$PPKG" >&2; exit 2; }

work=$(mktemp -d) || exit 2
if [ -n "${IL_KEEP:-}" ]; then
    trap 'echo "kept: $work" >&2' EXIT
else
    trap 'rm -rf "$work"' EXIT
fi
export COMPOSER_HOME="$work/home" COMPOSER_CACHE_DIR="$work/home/cache"
export NO_COLOR=1 COLUMNS=1000
mkdir -p "$COMPOSER_HOME"

fails=0
rows=()
# A row that says what the answer must BE, rather than that the two tools agree:
# two tools agreeing on a wrong answer is still a pass, so some claims have to be
# stated absolutely. $1 label, $2 what is required, $3 what was observed.
expect() {
    local mark='ok'
    if [ "$2" != "$3" ]; then
        mark="DIFFERS: want=[$2] got=[$3]"; fails=$((fails + 1))
    fi
    printf '%-54s %s\n' "$1" "$mark"
    rows+=("$(printf '%-54s %s' "$1" "$mark")")
}

# A row where the two tools must agree. $1 label, $2 composer, $3 ppkg.
check() {
    local mark='ok'
    if [ -z "$2$3" ]; then
        # Two empty answers agree trivially. That is nothing compared, not a pass.
        mark="EMPTY on both sides: nothing was compared"; fails=$((fails + 1))
    elif [ "$2" != "$3" ]; then
        mark="DIFFERS: composer=[$2] ppkg=[$3]"; fails=$((fails + 1))
    fi
    printf '%-54s %s\n' "$1" "$mark"
    rows+=("$(printf '%-54s %s' "$1" "$mark")")
}

# The baseline: a tree REAL composer resolved and locked, with no network.
base="$work/base"
cp -R "$here/fixture" "$base"
( cd "$base" && composer install --no-interaction -q ) >"$work/base.log" 2>&1 \
    || { echo "composer install failed on the fixture; see $work/base.log" >&2; cat "$work/base.log" >&2; exit 2; }

# One copy per tool, every time, so a refusal row cannot pass because the other
# tool had already written vendor/.
stage() {
    rm -rf "$work/cc" "$work/cp"
    cp -R "$base" "$work/cc"
    cp -R "$base" "$work/cp"
}

# The same edit to composer.json in both trees. $1 is python over `m`.
both_json() {
    local d
    for d in "$work/cc" "$work/cp"; do
        python3 - "$d/composer.json" "$1" <<'PY'
import json, sys
p, code = sys.argv[1], sys.argv[2]
m = json.load(open(p))
exec(code)
json.dump(m, open(p, "w"), indent=4)
PY
    done
}

# The sentences, from `- Required` to the end of the line, with ppkg's gutter
# dropped by -o. Sorted, because the ORDER of two missing requirements is not
# something this suite claims.
sentences() {
    local got
    got=$(grep -oE '\- Required .*' "$1" | sort | tr '\n' '|')
    printf '%s' "${got:-none}"
}
warned() { grep -qE 'lock file is not up to date' "$1" && printf 'warned' || printf 'silent'; }

# Run the same argv against both trees and compare what matters.
run_pair() {
    local label="$1"; shift
    local ce pe
    ce=$( cd "$work/cc" && composer install --no-interaction "$@" >"$work/cc.out" 2>&1; echo $? )
    pe=$( cd "$work/cp" && "$ppkg" install "$@" >"$work/cp.out" 2>&1; echo $? )
    check "$label: exit" "$ce" "$pe"
    check "$label: the sentences" "$(sentences "$work/cc.out")" "$(sentences "$work/cp.out")"
}

echo "== the lock answers the manifest"
stage
run_pair "a lock that answers"
check "and neither warned about a stale lock" "$(warned "$work/cc.out")" "$(warned "$work/cp.out")"

echo
echo "== a requirement the lock has never heard of"
stage
both_json 'm["require"]["probe/two"] = "^1.0"'
run_pair "require gained a package by hand"
check "both warn that the lock is behind" "$(warned "$work/cc.out")" "$(warned "$work/cp.out")"
# The refusal must come before anything is written. Composer refuses the tree
# whole; so must this, or a half-installed vendor/ ships.
check "neither installed the missing package" \
    "$( [ -e "$work/cc/vendor/probe/two" ] && echo installed || echo absent )" \
    "$( [ -e "$work/cp/vendor/probe/two" ] && echo installed || echo absent )"

echo
echo "== a pin the constraint no longer admits"
stage
both_json 'm["require"]["probe/one"] = "^3.0"'
run_pair "a constraint widened past the pin"

echo
echo "== the hash hand-corrected, the requirement still missing"
# `composer update --lock` rewrites the hash and NOTHING else — measured, it
# leaves a requirement the lock does not hold exactly where it was. So this is
# the row that proves the two checks are independent: no warning, still a
# refusal.
stage
both_json 'm["require"]["probe/two"] = "^1.0"'
for d in "$work/cc" "$work/cp"; do ( cd "$d" && composer update --lock --no-interaction -q ) >/dev/null 2>&1; done
run_pair "hash refreshed, package still absent"
check "and neither says the lock is stale" "$(warned "$work/cc.out")" "$(warned "$work/cp.out")"

echo
echo "== require-dev, which --no-dev does not ask about"
stage
both_json 'm["require-dev"] = {"probe/two": "^1.0"}'
run_pair "--no-dev over a dev requirement" --no-dev
stage
both_json 'm["require-dev"] = {"probe/two": "^1.0"}'
run_pair "the same tree with the dev set"

echo
echo "== a lock with no dev section at all"
# A DIFFERENT fault from a missing requirement, and the obvious reading of it is
# wrong: every `require-dev` entry looks absent, so reporting them one by one
# names the packages and misses the fault. MEASURED 2026-12-27, Composer exits
# 1 here and not 4 — `Locker::getLockedRepository(true)` throws rather than
# returning a list — and the first cut of this check in ppkg exited 4 naming the
# package, which is this row's whole reason for existing.
stage
both_json 'm["require-dev"] = {"probe/two": "^1.0"}'
for d in "$work/cc" "$work/cp"; do
    python3 - "$d/composer.lock" <<'PY'
import json, sys
p = sys.argv[1]
l = json.load(open(p))
del l["packages-dev"]
json.dump(l, open(p, "w"), indent=4)
PY
done
run_pair "a lock with its dev section deleted"
# Both must blame the SECTION, not a package. Composer's sentence and ppkg's
# differ in the command words they name, so what is compared is which fault each
# one reports.
blames() {
    if grep -qE 'does not contain require-dev information' "$1"; then printf 'the missing dev section'
    elif grep -qE '\- Required' "$1"; then printf 'a named package'
    else printf 'nothing'; fi
}
check "and both blame the section, not a package" "$(blames "$work/cc.out")" "$(blames "$work/cp.out")"
# `--no-dev` is NOT an escape from it, though the message advises exactly that:
# measured, Composer does the install work and throws afterwards, from the same
# line. And the manifest does not come into it — a lock in that shape is refused
# with no `require-dev` in composer.json at all. Both rows, because together
# they are what says this is a fact about the LOCK and not about the dev set.
nodev_lock() {
    local d
    for d in "$work/cc" "$work/cp"; do
        python3 - "$d/composer.lock" <<'PY'
import json, sys
p = sys.argv[1]
l = json.load(open(p))
del l["packages-dev"]
json.dump(l, open(p, "w"), indent=4)
PY
    done
}
stage
both_json 'm["require-dev"] = {"probe/two": "^1.0"}'
nodev_lock
run_pair "the same lock under --no-dev" --no-dev
stage
nodev_lock
# The baseline tree already HAS a vendor/, so the row below would compare two
# directories neither tool wrote. Taken away first, or it proves nothing.
rm -rf "$work/cc/vendor" "$work/cp/vendor"
run_pair "and with no require-dev in the manifest"
# On a fresh tree Composer installs nothing at all before it throws, so neither
# may leave a half-built vendor/ behind.
check "neither left a vendor/ behind" \
    "$( [ -e "$work/cc/vendor/autoload.php" ] && echo built || echo none )" \
    "$( [ -e "$work/cp/vendor/autoload.php" ] && echo built || echo none )"

echo
echo "== a content-hash that moved on its own"
stage
both_json 'm["minimum-stability"] = "dev"'
run_pair "a manifest edit that moves no requirement"
check "both warn, and both install anyway" "$(warned "$work/cc.out")" "$(warned "$work/cp.out")"

echo
echo "== --dry-run is not an exemption"
stage
both_json 'm["require"]["probe/two"] = "^1.0"'
run_pair "--dry-run over a lock that cannot answer" --dry-run

# ── the TREE is behind, not the lock ──────────────────────────────────────────
#
# The other half of "does install install what the lock says". Everything above
# asks whether the lock answers the MANIFEST; these rows ask whether the tree
# holds what the LOCK says, which is the question Composer answers in
# `Transaction::calculateOperations` by comparing the locked packages against
# the present ones — `vendor/composer/installed.json`, and nothing else. An
# `UpdateOperation`, and so a re-extract, is emitted when the version, the dist
# reference, the source reference or the abandonment pair differs (2.11.4,
# read from the phar).
#
# ppkg never opened that file. It judged "already current" from its own record
# in the CACHE (`src/stamps.zig`), which is a different record and can disagree
# with the tree: a vendor/ that something else put back at an older version was
# reported `already current`, left alone, and then had its `installed.json`
# rewritten from the lock — so the metadata claimed a version the files were
# not, and `audit`, which reads the tree rather than the lock, went on reporting
# advisories the lock had already fixed. Found on a kernel whose vendor/ held
# symfony/mime v8.1.10 under a lock naming v8.1.15, 2026-12-29.
#
# The fixture for these rows is a project of its own, because the question needs
# a dist that is NOT a `path` repository: a path package is a symlink into the
# user's own source tree, which `place()` never judges current, so the two path
# repositories above cannot put a wrong version in a tree.
#
# Nothing here is hand-edited. The state each row starts from is built by the
# tools themselves, in the order a two-tool project reaches it:
#
#   1. the project is locked at 1.1.0 and installed BY THE TOOL UNDER TEST, so
#      the record that tool keeps of the tree is the one it will consult;
#   2. the project is then pinned back to 1.0.0 and installed by REAL composer —
#      a checkout of an older branch, in other words, which rolls the tree and
#      installed.json back together;
#   3. the manifest and lock are restored to 1.1.0, and nothing else is touched.
#
# The tool under test is then asked to install, from a tree holding 1.0.0 under
# a lock naming 1.1.0, with its own prior install of 1.1.0 in its record.
mkdir -p "$work/dists"
php -r '
$d = $argv[1];
foreach (["1.0.0", "1.1.0"] as $v) {
    $z = new ZipArchive();
    $z->open("$d/moving-$v.zip", ZipArchive::CREATE | ZipArchive::OVERWRITE);
    $z->addFromString("composer.json", json_encode(["name" => "probe/moving", "version" => $v]));
    // The one file that says which version the FILES are, as opposed to which
    // version the metadata claims. The whole point of these rows is that those
    // two answers came apart.
    $z->addFromString("WHICH", $v);
    $z->close();
}' "$work/dists" || { echo "could not build the stale-row dists" >&2; exit 2; }

# $1 directory, $2 the constraint to require. Rewritten rather than edited, so
# the manifest a step leaves behind is exactly the fixture's.
stale_manifest() {
    mkdir -p "$1"
    sed -e "s#__DISTS__#$work/dists#g" -e "s#__REQ__#$2#" \
        "$here/fixture/stale/composer.json" > "$1/composer.json"
}

# One install by the named tool. ppkg's cache is pinned per tool and reused
# across its runs: the stamp table is what the pre-fix code consulted, so a row
# that gave ppkg a fresh cache each time would pass without touching the bug.
stale_install() {
    if [ "$1" = composer ]; then
        ( cd "$2" && composer install --no-interaction --no-progress )
    else
        ( cd "$2" && HKM_PKG_CACHE="$work/stale-ppkg-cache" "$ppkg" install --no-progress )
    fi
}

# Steps 1-3 above, for one tool, ending with the lock at 1.1.0 and the tree at
# 1.0.0.
stale_history() {
    local d="$work/stale-$1"
    rm -rf "$d"
    stale_manifest "$d" "1.1.0"
    ( cd "$d" && composer update --no-install --no-interaction -q ) || return 2
    stale_install "$1" "$d" >/dev/null 2>&1 || return 2
    stale_manifest "$d" "1.0.0"
    ( cd "$d" && composer update --no-install --no-interaction -q ) || return 2
    ( cd "$d" && composer install --no-interaction --no-progress -q ) || return 2
    stale_manifest "$d" "1.1.0"
    ( cd "$d" && composer update --no-install --no-interaction -q ) || return 2
}

# Which version the FILES in the tree are.
stale_files() { cat "$1/vendor/probe/moving/WHICH" 2>/dev/null || printf 'absent'; }
# Which version `installed.json` claims they are.
stale_meta() {
    php -r '
    $f = $argv[1];
    if (!is_file($f)) { echo "absent"; exit; }
    $d = json_decode(file_get_contents($f), true);
    foreach ($d["packages"] ?? [] as $p) { if ($p["name"] === "probe/moving") { echo $p["version"]; return; } }
    echo "absent";' "$1"
}
# How many packages the run PUT on disk. Composer counts them in a line of its
# own — an update re-extracts, so installs and updates both count — and ppkg
# counts them as `installed`. A number, because the two wordings cannot be
# compared any other way, and it is the number that is the behaviour.
placed_composer() {
    grep -q 'Nothing to install, update or remove' "$1" && { printf 0; return; }
    local line
    line=$(grep -oE 'Package operations: [0-9]+ installs?, [0-9]+ updates?' "$1" | head -1)
    [ -z "$line" ] && { printf 'no-operations-line'; return; }
    printf '%d' "$(( $(printf '%s' "$line" | grep -oE '[0-9]+' | paste -sd+ -) ))"
}
placed_ppkg() {
    awk '/installed[[:space:]]+[0-9]+[[:space:]]*$/ { n = $NF } END { print n + 0 }' "$1"
}
# The same number as a FORECAST. A separate reader, not a looser pattern,
# because the label is half of what these rows pin: a dry run must say
# `would install` and must not say `installed`, which is the past tense it used
# to print over a tree it had not touched.
forecast_ppkg() {
    awk '/would install[[:space:]]+[0-9]+[[:space:]]*$/ { n = $NF } END { print n + 0 }' "$1"
}
# Whether a run's closing line claims the tree is current.
claims_current() { grep -q 'is up to date' "$1" && printf 'present' || printf 'absent'; }
# ppkg's status, over a tree one of the histories above left behind.
stale_status() {
    ( cd "$1" && HKM_PKG_CACHE="$work/stale-ppkg-cache" "$ppkg" status )
}

echo
echo "== the tree holds a version the lock has moved off"
stale_history composer || { echo "could not build the composer history" >&2; exit 2; }
stale_history ppkg     || { echo "could not build the ppkg history" >&2; exit 2; }
check "the state both tools are asked about: the files" \
    "$(stale_files "$work/stale-composer")" "$(stale_files "$work/stale-ppkg")"
check "the state both tools are asked about: installed.json" \
    "$(stale_meta "$work/stale-composer/vendor/composer/installed.json")" \
    "$(stale_meta "$work/stale-ppkg/vendor/composer/installed.json")"

echo
echo "== --dry-run over that tree: writes nothing, and does not call it current"
# Ordered before the installs deliberately: a dry run that wrote anything would
# change the state every row below starts from, and the rows here are what say
# it does not. MEASURED on Composer 2.11.4 — a dry run prints its operation
# counts, or `Nothing to install, update or remove`, and leaves no `vendor/`.
cexit=$( ( cd "$work/stale-composer" && composer install --dry-run --no-interaction --no-progress ) >"$work/cc.out" 2>&1; echo $? )
pexit=$( ( cd "$work/stale-ppkg" && HKM_PKG_CACHE="$work/stale-ppkg-cache" "$ppkg" install --dry-run --no-progress ) >"$work/cp.out" 2>&1; echo $? )
check "dry run over a stale tree: exit" "$cexit" "$pexit"
check "dry run over a stale tree: packages forecast" \
    "$(placed_composer "$work/cc.out")" "$(forecast_ppkg "$work/cp.out")"
check "and the files are untouched on both sides" \
    "$(stale_files "$work/stale-composer")" "$(stale_files "$work/stale-ppkg")"
expect "the files are still the version they were" "1.0.0" "$(stale_files "$work/stale-ppkg")"
# The sentence, which is the defect. `vendor/ is up to date` was printed
# unconditionally, so a dry run closed with it directly under its own forecast
# of the packages it had NOT installed.
expect "ppkg's dry run does not call the tree up to date" "absent" "$(claims_current "$work/cp.out")"
expect "and counts in the future tense, not the past" \
    "forecast=1 past=0" \
    "forecast=$(forecast_ppkg "$work/cp.out") past=$(placed_ppkg "$work/cp.out")"

echo
echo "== status over that tree, before anything is installed"
# `ppkg status` is NOT `composer status`, which asks whether a source-installed
# package has local modifications and answers `No local changes` on this exact
# tree — measured, and pinned as a row of its own so the day Composer makes it
# version-aware is a day this suite reports. ppkg's command answers "is the tree
# what the lock asks for", so these rows are absolute rather than comparisons.
#
# It read ppkg's cache-side stamp table alone until 2026-12-30, and there is no
# stamp here for the version REAL composer put back — so the package fell into
# the "not checked" bucket and was then counted in the `N package(s) match the
# lock` headline. The tool reported a stale tree green.
sexit=$( stale_status "$work/stale-ppkg" >"$work/st.out" 2>&1; echo $? )
expect "status over a stale tree: exit" "1" "$sexit"
expect "status names the drift, with both versions" \
    "installed as 1.0.0, lock says 1.1.0" \
    "$(grep -oE 'installed as [^,]+, lock says [^[:space:]]+' "$work/st.out" | head -1)"
expect "and does not report the tree as matching the lock" \
    "absent" "$(grep -q 'match the lock' "$work/st.out" && printf present || printf absent)"
expect "composer status, for the record, answers a different question" \
    "No local changes" \
    "$( ( cd "$work/stale-composer" && composer status --no-interaction ) 2>&1 | grep -oE 'No local changes' | head -1)"

echo
echo "== the install itself"
cexit=$( stale_install composer "$work/stale-composer" >"$work/cc.out" 2>&1; echo $? )
pexit=$( stale_install ppkg "$work/stale-ppkg" >"$work/cp.out" 2>&1; echo $? )
check "install over a stale tree: exit" "$cexit" "$pexit"
check "install over a stale tree: packages placed" \
    "$(placed_composer "$work/cc.out")" "$(placed_ppkg "$work/cp.out")"
check "and the files are the lock's version afterwards" \
    "$(stale_files "$work/stale-composer")" "$(stale_files "$work/stale-ppkg")"
check "and installed.json names the same version on both" \
    "$(stale_meta "$work/stale-composer/vendor/composer/installed.json")" \
    "$(stale_meta "$work/stale-ppkg/vendor/composer/installed.json")"
# Those rows are comparisons, and two tools agreeing on a wrong answer is still
# a pass. The next two are not comparisons: they say what the answer must BE.
#
# The second of them is the defect in one line, and the row above cannot see
# it. Skipping the package did NOT leave installed.json alone — the run
# rewrites it from the lock — so both tools ended up claiming 1.1.0 while only
# one of them had put 1.1.0 on disk. A tree whose metadata describes a version
# it does not hold is worse than a stale tree: it is a stale tree that every
# reader of installed.json, `audit` included, reports as fixed.
expect "the version on disk is the one the lock names" \
    "1.1.0" "$(stale_files "$work/stale-ppkg")"
expect "and installed.json describes the files that are there" \
    "$(stale_files "$work/stale-ppkg")" \
    "$(stale_meta "$work/stale-ppkg/vendor/composer/installed.json")"

expect "ppkg's real install DOES call the tree up to date" "present" "$(claims_current "$work/cp.out")"
sexit=$( stale_status "$work/stale-ppkg" >"$work/st.out" 2>&1; echo $? )
expect "status after the install: exit" "0" "$sexit"
expect "and now reports the tree as matching the lock" \
    "present" "$(grep -q 'match the lock' "$work/st.out" && printf present || printf absent)"

echo
echo "== a tree that IS current is still left alone"
# The other direction, and the reason the check is an AND rather than a swap: a
# second install must place nothing. Without this row, "re-place when in doubt"
# passes every row above and turns every install into a full re-extract.
cexit=$( stale_install composer "$work/stale-composer" >"$work/cc.out" 2>&1; echo $? )
pexit=$( stale_install ppkg "$work/stale-ppkg" >"$work/cp.out" 2>&1; echo $? )
check "a second install over a current tree: exit" "$cexit" "$pexit"
check "a second install over a current tree: packages placed" \
    "$(placed_composer "$work/cc.out")" "$(placed_ppkg "$work/cp.out")"
expect "and neither placed anything" "0" "$(placed_ppkg "$work/cp.out")"


# ── --download-only: the cache, and nothing else ──────────────────────────────
#
# The flag's whole product is a warm cache, so the rows have to prove the cache
# got warm — a `--download-only` that did nothing at all would pass every "it
# placed nothing" row on its own. That needs a dist the tools have to FETCH,
# which the sections above deliberately do not have (a `file://` dist is already
# on the machine and is read from where it is), so this one serves its zips over
# a local `php -S`. Still offline: nothing here leaves 127.0.0.1.
#
# ppkg used to run its placement loop first and stop only afterwards, so the
# tree it left had every package unpacked into `vendor/` with no
# `installed.json` to describe them, no autoloader to load them and no record
# that they were there — which the next install had to redo. Composer stops
# earlier, and its code says where exactly:
# `InstallationManager::downloadAndExecuteBatch` downloads every operation's
# package, waits on the promises, and then `if ($downloadOnly) { runCleanup;
# return; }` before executing a single install or update; `execute()` returns
# before `$repo->write()`, and `Installer::run` has already cleared
# `dumpAutoloader` (2.11.4, read from the phar).
#
# `post-install-cmd` is a row of its own because `--download-only` does NOT
# clear `runScripts` — only `--dry-run` does — so Composer fires both halves of
# the pair. ppkg fired the pre hook and skipped the post one, which breaks the
# build stage this flag exists for.
dlo_port=8215
mkdir -p "$work/srv"
php -r '
$d = $argv[1];
$z = new ZipArchive();
$z->open("$d/moving-1.1.0.zip", ZipArchive::CREATE | ZipArchive::OVERWRITE);
$z->addFromString("composer.json", json_encode(["name" => "probe/moving", "version" => "1.1.0"]));
$z->addFromString("WHICH", "1.1.0");
$z->close();
// A marker only this fixture serves, so the readiness check below cannot pass
// against a stray `php -S` left behind by an interrupted run.
file_put_contents("$d/WHOSE", "hkm-ppkg/parity/install-lock\n");
' "$work/srv" || { echo "could not build the served dist" >&2; exit 2; }

( cd "$work/srv" && exec php -S "127.0.0.1:$dlo_port" >/dev/null 2>"$work/srv.log" ) & pid_dlo=$!
trap 'kill $pid_dlo 2>/dev/null; [ -n "${IL_KEEP:-}" ] && echo "kept: $work" >&2 || rm -rf "$work"' EXIT

dlo_ready=0
for _ in $(seq 1 50); do
    case "$(curl -fsS "http://127.0.0.1:$dlo_port/WHOSE" 2>/dev/null)" in
        *hkm-ppkg/parity/install-lock*) dlo_ready=1; break ;;
    esac
    sleep 0.1
done
if [ "$dlo_ready" != 1 ]; then
    echo "port $dlo_port is not serving this fixture — something else is listening on it" >&2
    echo "(lsof -ti :$dlo_port names it; a leftover 'php -S' is the usual cause)" >&2
    exit 2
fi

dlo_sha=$(php -r 'echo sha1_file($argv[1]);' "$work/srv/moving-1.1.0.zip")

# $1 directory, $2 the dist URL to lock against. A project of its own, with the
# script pair this section needs; `secure-http` is off because the fixture is
# served over plain HTTP on the loopback, which Composer refuses by default.
dlo_project() {
    mkdir -p "$1"
    cat > "$1/composer.json" <<JSON
{
    "name": "probe/dlo",
    "version": "1.0.0",
    "config": { "secure-http": false },
    "repositories": [
        { "packagist.org": false },
        { "type": "package", "package": [
            { "name": "probe/moving", "version": "1.1.0",
              "dist": { "type": "zip", "url": "$2", "reference": "bbbb1111bbbb1111bbbb1111bbbb1111bbbb1111", "shasum": "$dlo_sha" } }
        ] }
    ],
    "require": { "probe/moving": "1.1.0" },
    "scripts": {
        "pre-install-cmd": "@php -r \"file_put_contents(getcwd().'/PRE','ran');\"",
        "post-install-cmd": "@php -r \"file_put_contents(getcwd().'/POST','ran');\""
    }
}
JSON
}

# What a run left in the tree, as one string, so the whole shape is one row.
dlo_tree() {
    printf 'package=%s autoload=%s installed.json=%s' \
        "$( [ -d "$1/vendor/probe/moving" ] && echo yes || echo no )" \
        "$( [ -f "$1/vendor/autoload.php" ] && echo yes || echo no )" \
        "$( [ -f "$1/vendor/composer/installed.json" ] && echo yes || echo no )"
}
dlo_hooks() {
    printf 'pre=%s post=%s' \
        "$( [ -f "$1/PRE" ] && echo ran || echo no )" \
        "$( [ -f "$1/POST" ] && echo ran || echo no )"
}

echo
echo "== --download-only fills the cache and places nothing"
for tool in composer ppkg; do
    d="$work/dlo-$tool"
    rm -rf "$d"
    dlo_project "$d" "http://127.0.0.1:$dlo_port/moving-1.1.0.zip"
    ( cd "$d" && composer update --no-install --no-interaction -q ) \
        || { echo "could not lock the --download-only fixture" >&2; exit 2; }
done
# Each tool gets its own cache, so "the cache is warm" is a claim about what
# THIS run put there.
rm -rf "$work/dlo-cache-composer" "$work/dlo-cache-ppkg"
cexit=$( ( cd "$work/dlo-composer" && COMPOSER_CACHE_DIR="$work/dlo-cache-composer" composer install --download-only --no-interaction --no-progress ) >"$work/cc.out" 2>&1; echo $? )
pexit=$( ( cd "$work/dlo-ppkg" && HKM_PKG_CACHE="$work/dlo-cache-ppkg" "$ppkg" install --download-only --no-progress ) >"$work/cp.out" 2>&1; echo $? )
check "--download-only: exit" "$cexit" "$pexit"
check "--download-only: what it left in the tree" \
    "$(dlo_tree "$work/dlo-composer")" "$(dlo_tree "$work/dlo-ppkg")"
expect "--download-only placed nothing at all" \
    "package=no autoload=no installed.json=no" "$(dlo_tree "$work/dlo-ppkg")"
check "--download-only: both script hooks" \
    "$(dlo_hooks "$work/dlo-composer")" "$(dlo_hooks "$work/dlo-ppkg")"
expect "--download-only ran the post hook as well as the pre one" \
    "pre=ran post=ran" "$(dlo_hooks "$work/dlo-ppkg")"
# The cache, which is the only thing the run was asked to produce. Counted as
# "at least one archive", because the two tools lay their caches out
# differently and the claim is that the bytes are local now.
expect "--download-only put the archive in composer's cache" "yes" \
    "$( [ -n "$(find "$work/dlo-cache-composer" -name '*.zip' -o -name '*.tar' 2>/dev/null)" ] && echo yes || echo no )"
expect "--download-only put the archive in ppkg's cache" "yes" \
    "$( [ -n "$(find "$work/dlo-cache-ppkg" -name '*.zip' 2>/dev/null)" ] && echo yes || echo no )"

echo
echo "== --dry-run wins when both flags are given"
# Found by running the two together on a real tree, which reported `Nothing to
# install` over a vendor/ that needed all 107 packages: the download-only stop
# fired first and the forecast was never counted. Composer sets
# `executeOperations = false` for a dry run, so `InstallationManager::execute` is
# never reached and `--download-only` has nothing to act on — measured, the pair
# prints an ordinary dry run's `Package operations: 1 install` and
# `- Installing …`, not `- Downloading …`.
d="$work/dlo-both"
rm -rf "$d"
dlo_project "$d" "http://127.0.0.1:$dlo_port/moving-1.1.0.zip"
( cd "$d" && composer update --no-install --no-interaction -q ) \
    || { echo "could not lock the both-flags fixture" >&2; exit 2; }
cp -R "$d" "$work/dlo-both-p"
cexit=$( ( cd "$d" && COMPOSER_CACHE_DIR="$work/dlo-cache-both" composer install --dry-run --download-only --no-interaction --no-progress ) >"$work/cc.out" 2>&1; echo $? )
pexit=$( ( cd "$work/dlo-both-p" && HKM_PKG_CACHE="$work/dlo-cache-both-p" "$ppkg" install --dry-run --download-only --no-progress ) >"$work/cp.out" 2>&1; echo $? )
check "--dry-run --download-only: exit" "$cexit" "$pexit"
check "--dry-run --download-only: packages forecast" \
    "$(placed_composer "$work/cc.out")" "$(forecast_ppkg "$work/cp.out")"
expect "the forecast is not zero" "1" "$(forecast_ppkg "$work/cp.out")"
check "--dry-run --download-only: what it left in the tree" \
    "$(dlo_tree "$d")" "$(dlo_tree "$work/dlo-both-p")"
expect "and both flags together still wrote nothing" \
    "package=no autoload=no installed.json=no" "$(dlo_tree "$work/dlo-both-p")"

echo
echo "== and the cache it filled is enough to install from with the server gone"
# The row that makes the three above mean something. A `--download-only` that
# did nothing would pass "placed nothing"; it cannot pass this.
kill $pid_dlo 2>/dev/null
for _ in $(seq 1 50); do
    curl -fsS "http://127.0.0.1:$dlo_port/WHOSE" >/dev/null 2>&1 || break
    sleep 0.1
done
expect "the server really is down" "down" \
    "$(curl -fsS "http://127.0.0.1:$dlo_port/WHOSE" >/dev/null 2>&1 && echo up || echo down)"
rm -f "$work/dlo-composer/PRE" "$work/dlo-composer/POST" "$work/dlo-ppkg/PRE" "$work/dlo-ppkg/POST"
cexit=$( ( cd "$work/dlo-composer" && COMPOSER_CACHE_DIR="$work/dlo-cache-composer" composer install --no-interaction --no-progress ) >"$work/cc.out" 2>&1; echo $? )
pexit=$( ( cd "$work/dlo-ppkg" && HKM_PKG_CACHE="$work/dlo-cache-ppkg" "$ppkg" install --no-progress ) >"$work/cp.out" 2>&1; echo $? )
check "install from the warmed cache, server down: exit" "$cexit" "$pexit"
check "install from the warmed cache: what it left in the tree" \
    "$(dlo_tree "$work/dlo-composer")" "$(dlo_tree "$work/dlo-ppkg")"
expect "the tree is complete, built from the cache alone" \
    "package=yes autoload=yes installed.json=yes" "$(dlo_tree "$work/dlo-ppkg")"

echo
echo "== a dist that cannot be fetched is a FAILURE, not an empty success"
# Without this, the early stop would make a dead network silent: the prefetch
# swallows a failed download on purpose, because the placement pass reports it
# and knows the package name — and `--download-only` no longer reaches that
# pass. Composer throws from its downloader and exits 100; ppkg names the
# package and exits 1, which is this surface's general-failure code (README,
# "A usage error exits 2 here and 1 under Composer"). What is compared is that
# NEITHER reports success.
d="$work/dlo-dead"
dlo_project "$d" "http://127.0.0.1:8216/gone.zip"
( cd "$d" && composer update --no-install --no-interaction -q ) \
    || { echo "could not lock the unreachable fixture" >&2; exit 2; }
cp -R "$d" "$work/dlo-dead-p"
cexit=$( ( cd "$d" && COMPOSER_CACHE_DIR="$work/dlo-cache-dead" composer install --download-only --no-interaction --no-progress ) >"$work/cc.out" 2>&1; echo $? )
pexit=$( ( cd "$work/dlo-dead-p" && HKM_PKG_CACHE="$work/dlo-cache-dead-p" "$ppkg" install --download-only --no-progress ) >"$work/cp.out" 2>&1; echo $? )
check "an unreachable dist: neither reports success" \
    "$( [ "$cexit" != 0 ] && echo failed || echo "succeeded ($cexit)" )" \
    "$( [ "$pexit" != 0 ] && echo failed || echo "succeeded ($pexit)" )"
expect "and ppkg names the package it could not fetch" "probe/moving" \
    "$(grep -oE 'probe/moving' "$work/cp.out" | head -1)"
expect "neither left a tree behind" \
    "package=no autoload=no installed.json=no" "$(dlo_tree "$work/dlo-dead-p")"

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
echo "OK: install refuses a lock that does not answer the manifest, re-places a tree that does not hold the lock, and under --download-only places nothing at all."
