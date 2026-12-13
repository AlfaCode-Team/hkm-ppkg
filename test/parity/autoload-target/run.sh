#!/usr/bin/env bash
#
# R1 side-by-side for `target-dir` on the AUTOLOAD side: the planner strips the
# key once, and the prepend rule rewrites files / classmap / exclude-from-classmap
# paths that are unreadable at the stripped location. Four shapes:
#
#   install     composer install and ppkg install of a path-repository package
#               with target-dir, from one lock; every byte of vendor/ compared
#   standalone  composer dump-autoload and ppkg autoload over one hand-laid
#               vendor tree, the case the strip used to be missing from
#   edge        target-dir "" and "0" — values PHP reads as false, which Composer
#               still strips from the rule pass (a blind cut) but never prepends
#   refusals    psr-4 with a target-dir; a bin with a ".." segment; and
#               COMPOSER_ROOT_VERSION, which decides the root's own version
#
# Nothing here needs the network: every package is a `path` repository or is
# written into the tree by this script.
#
#   ./run.sh              compare, print a table, exit non-zero on a difference
#   ./run.sh --record     the same, and rewrite RECORDED.txt
#
# Needs `composer`, `php` and `python3` on PATH, and a ppkg binary: $PPKG, else
# ../../../zig-out/bin/ppkg (run `zig build` first).
set -uo pipefail
unset COMPOSER_ROOT_VERSION

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ppkg=${PPKG:-$here/../../../zig-out/bin/ppkg}
record=0
[ "${1:-}" = "--record" ] && record=1

for tool in composer php python3; do
    command -v "$tool" >/dev/null || { echo "need $tool on PATH" >&2; exit 2; }
done
[ -x "$ppkg" ] || { echo "no ppkg binary at $ppkg — run 'zig build' first, or set \$PPKG" >&2; exit 2; }

work=$(mktemp -d) || exit 2
# The unreadable-directory rows chmod a directory to 000; restore it before removal.
trap 'chmod -R u+rwx "$work" 2>/dev/null; rm -rf "$work"' EXIT

fails=0
rows=()
check() {                    # $1 = what, $2 = composer's answer, $3 = ppkg's
    local mark='ok'
    if [ "$2" != "$3" ]; then mark="DIFFERS: composer=$2 ppkg=$3"; fails=$((fails + 1)); fi
    printf '%-62s %s\n' "$1" "$mark"
    rows+=("$(printf '%-62s %s' "$1" "$mark")")
}
note() {                     # a recorded value that is the same for both tools
    printf '%-62s %s\n' "$1" "$2"
    rows+=("$(printf '%-62s %s' "$1" "$2")")
}
# $1 = what, $2 = expected, $3 = composer's, $4 = ppkg's. Both must agree AND
# match the expected value, so a pair cannot pass by failing the same way.
expect_both() {
    local mark="ok ($2)"
    if [ "$3" != "$2" ] || [ "$4" != "$2" ]; then
        mark="DIFFERS: expected '$2', composer='$3' ppkg='$4'"
        fails=$((fails + 1))
    fi
    printf '%-62s %s\n' "$1" "$mark"
    rows+=("$(printf '%-62s %s' "$1" "$mark")")
}
# A RECORDED divergence: the two tools differ on purpose and the row fails if
# either side changes. $1 = what, $2/$3 = recorded, $4/$5 = actual.
expect_pair() {
    local mark="composer=$4 ppkg=$5 (recorded divergence)"
    if [ "$2" != "$4" ] || [ "$3" != "$5" ]; then
        mark="CHANGED: recorded composer=$2 ppkg=$3, got composer=$4 ppkg=$5"
        fails=$((fails + 1))
    fi
    printf '%-62s %s\n' "$1" "$mark"
    rows+=("$(printf '%-62s %s' "$1" "$mark")")
}

# The planner, run the same way on both trees: the four files it writes, and
# what PHP does with them. A class that does not load is the bug this guards.
cat > "$work/load-check.php" <<'PHP'
<?php
require $argv[1] . '/vendor/autoload.php';
echo json_encode([
    'thing' => class_exists('Acme\\Legacy\\Thing'),
    'widget' => class_exists('Acme\\Legacy\\Classes\\Widget'),
    'hidden' => class_exists('Acme\\Legacy\\Classes\\Skip\\Hidden'),
    'loaded' => $GLOBALS['loaded'] ?? null,
]), "\n";
PHP
generated=(autoload_namespaces.php autoload_classmap.php autoload_files.php autoload_psr4.php)
# The checksum of a generated file, or the word "absent": a missing file is an
# answer too, and it must not print a shell error from the redirection.
sum_of() { if [ -f "$1" ]; then cksum < "$1"; else echo absent; fi; }

# Composer's and ppkg's trees, each with a sibling copy of every path repository.
for who in c p; do
    mkdir -p "$work/$who"
    cp -R "$here/fixture/legacy" "$work/$who/legacy"
    cp -R "$here/fixture/proj" "$work/$who/proj"
    mkdir -p "$work/$who/home" "$work/$who/cache"
done
run_composer() {             # $1 = tree (c|p), rest = composer command
    local who=$1; shift
    ( cd "$work/c/proj" && COMPOSER_HOME="$work/c/home" COMPOSER_CACHE_DIR="$work/c/cache" "$@" )
}
run_ppkg() {                 # $1 = tree (p), rest = ppkg command
    local who=$1; shift
    ( cd "$work/p/proj" && COMPOSER_HOME="$work/p/home" HKM_PKG_CACHE="$work/p/cache" "$ppkg" "$@" )
}

# ── 1. install: a path package with target-dir, from one lock ───────────────
run_composer c composer update --no-install --no-audit -q || { echo "composer update failed" >&2; exit 2; }
cp "$work/c/proj/composer.lock" "$work/p/proj/composer.lock"
run_composer c composer install --no-interaction -q >"$work/c-install.log" 2>&1 || { echo "composer install failed" >&2; cat "$work/c-install.log" >&2; exit 2; }
run_ppkg p install >"$work/p-install.log" 2>&1 || { echo "ppkg install failed" >&2; cat "$work/p-install.log" >&2; exit 2; }

vendor_diff=$(diff -r "$work/c/proj/vendor" "$work/p/proj/vendor" 2>&1)
check "install: diff -r of the two vendor trees" "" "$vendor_diff"
for f in "${generated[@]}"; do
    check "install: $f" \
        "$(sum_of "$work/c/proj/vendor/composer/$f")" \
        "$(sum_of "$work/p/proj/vendor/composer/$f")"
done
psr0_root() { grep -o "/acme/legacy[^']*" "$1/vendor/composer/autoload_namespaces.php" | head -1; }
expect_both "install: the psr-0 root is the package dir, not the files" \
    "/acme/legacy" "$(psr0_root "$work/c/proj")" "$(psr0_root "$work/p/proj")"
expect_both "install: the prepended file is the one that loads" \
    "Acme/Legacy/bootstrap.php" \
    "$(grep -o 'Acme/Legacy/bootstrap.php\|acme/legacy/bootstrap.php' "$work/c/proj/vendor/composer/autoload_files.php" | head -1)" \
    "$(grep -o 'Acme/Legacy/bootstrap.php\|acme/legacy/bootstrap.php' "$work/p/proj/vendor/composer/autoload_files.php" | head -1)"
check "install: what PHP loads from the installed tree" \
    "$(php "$work/load-check.php" "$work/c/proj")" "$(php "$work/load-check.php" "$work/p/proj")"

# ── 2. standalone: ppkg autoload on a tree it did not install ──────────────
# A hand-laid vendor tree, with a `helpers.php` readable at the STRIPPED location
# (so the prepend rule must NOT fire for it) and a `bootstrap.php` that exists
# only under the target dir (so it MUST). The install-path is the one Composer
# records, which carries the target dir.
write_tree() {               # $1 = dir, $2 = target-dir, $3 = install-path, $4 = psr key, $5 = full|psr-only
    mkdir -p "$1/src" "$1/vendor/composer" "$1/vendor/acme/legacy/Acme/Legacy/Classes/Skip" "$1/vendor/acme/legacy/Shared"
    printf '<?php\n$GLOBALS["loaded"][] = "bootstrap";\n' > "$1/vendor/acme/legacy/Acme/Legacy/bootstrap.php"
    printf '<?php\n$GLOBALS["loaded"][] = "helpers-at-package-dir";\n' > "$1/vendor/acme/legacy/helpers.php"
    printf '<?php\n$GLOBALS["loaded"][] = "helpers-in-target-dir";\n' > "$1/vendor/acme/legacy/Acme/Legacy/helpers.php"
    printf '<?php\nnamespace Acme\\Legacy;\nclass Thing {}\n' > "$1/vendor/acme/legacy/Acme/Legacy/Thing.php"
    printf '<?php\nnamespace Acme\\Legacy\\Classes;\nclass Widget {}\n' > "$1/vendor/acme/legacy/Acme/Legacy/Classes/Widget.php"
    printf '<?php\nnamespace Acme\\Legacy\\Classes\\Skip;\nclass Hidden {}\n' > "$1/vendor/acme/legacy/Acme/Legacy/Classes/Skip/Hidden.php"
    printf '<?php\nnamespace App;\nfinal class App {}\n' > "$1/src/App.php"
    printf '{\n    "name": "acme/app",\n    "require": {"acme/legacy": "1.0.0"},\n    "autoload": {"psr-4": {"App\\\\": "src/"}},\n    "config": {"secure-http": false}\n}\n' > "$1/composer.json"
    python3 - "$1" "$2" "$3" "$4" "$5" <<'PY'
import json, sys
root, target, install_path, psr, shape = sys.argv[1:6]
autoload = {"files": ["bootstrap.php", "helpers.php"], "classmap": ["Classes/"], "exclude-from-classmap": ["Classes/Skip/"]}
if shape == "psr-only":
    autoload = {}
autoload[psr] = {"Acme\\Legacy\\": ""}
pkg = {"name": "acme/legacy", "version": "1.0.0", "version_normalized": "1.0.0.0",
       "type": "library", "install-path": install_path, "autoload": autoload}
if target is not None:
    pkg["target-dir"] = target
json.dump({"packages": [pkg], "dev": False}, open(f"{root}/vendor/composer/installed.json", "w"), indent=4)
PY
}
# Each tree is written in full, never edited in place.
standalone_real() {          # $1 = name, $2 = target, $3 = install-path, $4 = psr key, $5 = shape
    local name=$1 target=$2 install_path=$3 psr=$4 shape=${5:-full}
    local c=$work/s-$name/c p=$work/s-$name/p
    mkdir -p "$c" "$p"
    write_tree "$c" "$target" "$install_path" "$psr" "$shape"
    cp -R "$c/." "$p"
}
dump_compare() {             # $1 = name, $2 = label
    local name=$1 label=$2
    local c=$work/s-$name/c p=$work/s-$name/p
    ( cd "$c" && COMPOSER_HOME="$work/c/home" composer dump-autoload --no-interaction -q >/dev/null 2>"$work/s-$name/c.err" ); local cx=$?
    ( cd "$p" && HKM_PKG_CACHE="$work/p/cache" "$ppkg" autoload >/dev/null 2>"$work/s-$name/p.err" ); local px=$?
    expect_both "$label: exit status of the dump" "0" "$cx" "$px"
    for f in "${generated[@]}"; do
        check "$label: $f" \
            "$(sum_of "$c/vendor/composer/$f")" \
            "$(sum_of "$p/vendor/composer/$f")"
    done
    check "$label: what PHP loads" \
        "$(php "$work/load-check.php" "$c")" "$(php "$work/load-check.php" "$p")"
}

standalone_real std 'Acme/Legacy' '../acme/legacy/Acme/Legacy' 'psr-0' full
dump_compare std "standalone target-dir"
note "standalone: psr-0 root, composer" "$(grep -o "/acme/legacy[^']*" "$work/s-std/c/vendor/composer/autoload_namespaces.php" | head -1)"

# ── 3. edge values: PHP's falsy "" and "0" ──────────────────────────────────
# Composer still strips them from the rule pass (a blind cut of len('/'.$t)) and
# never prepends for them. The psr-0 root it writes is therefore the broken path;
# ppkg must write the same broken path, not "fix" it. Only the psr-0 rule is in
# these trees, so the comparison is of the rule pass alone.
standalone_real empty '' '../acme/legacy' 'psr-0' psr-only
dump_compare empty "standalone target-dir \"\""
note "standalone target-dir \"\": psr-0 root, composer" "$(grep -o "/acme/legac[^']*" "$work/s-empty/c/vendor/composer/autoload_namespaces.php" 2>/dev/null | head -1)"
standalone_real zero '0' '../acme/legacy' 'psr-0' psr-only
dump_compare zero "standalone target-dir \"0\""
note "standalone target-dir \"0\": psr-0 root, composer" "$(grep -o "/acme/lega[^']*" "$work/s-zero/c/vendor/composer/autoload_namespaces.php" 2>/dev/null | head -1)"

# A classmap entry whose directory is not there. Composer's ClassMapGenerator
# throws on it, and the dump FAILS. This was a recorded divergence (ppkg skipped
# the directory and exited 0); it is agreement now, because the planner refuses
# a missing classmap entry with the same exit status. Section 6 covers the same
# claim without a target-dir.
standalone_real emptycm '' '../acme/legacy' 'psr-0' full
( cd "$work/s-emptycm/c" && COMPOSER_HOME="$work/c/home" composer dump-autoload --no-interaction -q >/dev/null 2>&1 ); cmx=$?
( cd "$work/s-emptycm/p" && HKM_PKG_CACHE="$work/p/cache" "$ppkg" autoload >/dev/null 2>&1 ); cmp_=$?
expect_both "target-dir \"\" + classmap: dump exit status" "1" "$cmx" "$cmp_"

# ── 4. refusals ─────────────────────────────────────────────────────────────
# 4a. psr-4 with a target-dir: Composer refuses at dump-autoload. ppkg refuses in
# both its install and its standalone autoload, and must not write the tree.
standalone_real psr4 'Acme/Legacy' '../acme/legacy/Acme/Legacy' 'psr-4' full
c4=$work/s-psr4/c; p4=$work/s-psr4/p
( cd "$c4" && COMPOSER_HOME="$work/c/home" composer dump-autoload --no-interaction -q >/dev/null 2>"$work/psr4-c.err" ); cx=$?
( cd "$p4" && HKM_PKG_CACHE="$work/p/cache" "$ppkg" autoload >"$work/psr4-p.out" 2>&1 ); px=$?
expect_both "psr-4 + target-dir: refused (exit status)" "1" "$cx" "$px"
# Both tools name the package. This was a recorded divergence (ppkg exited with
# the error name, not the message) until src/cli.zig printed psrRefusal's text;
# re-recorded as agreement when that change landed.
composer_names=$(grep -c "acme/legacy" "$work/psr4-c.err" || true)
ppkg_names=$(grep -c "acme/legacy" "$work/psr4-p.out" || true)
expect_both "psr-4 + target-dir: the message names the package" "1" \
    "$([ "$composer_names" -gt 0 ] && echo 1 || echo 0)" \
    "$([ "$ppkg_names" -gt 0 ] && echo 1 || echo 0)"

# 4b. psr-4 + target-dir through `ppkg install`, which must refuse before its tree
# is written: a path package in the same shape, from a lock.
mkdir -p "$work/psr4i/c" "$work/psr4i/p"
for who in c p; do
    cp -R "$here/fixture/psr4/legacy" "$work/psr4i/$who/legacy"
    cp -R "$here/fixture/psr4/proj" "$work/psr4i/$who/proj"
    mkdir -p "$work/psr4i/$who/home" "$work/psr4i/$who/cache"
done
( cd "$work/psr4i/c/proj" && COMPOSER_HOME="$work/psr4i/c/home" composer update --no-install --no-audit -q >/dev/null 2>&1 )
cp "$work/psr4i/c/proj/composer.lock" "$work/psr4i/p/proj/composer.lock"
( cd "$work/psr4i/c/proj" && COMPOSER_HOME="$work/psr4i/c/home" composer install --no-interaction -q >/dev/null 2>"$work/psr4i-c.err" ); cx=$?
( cd "$work/psr4i/p/proj" && COMPOSER_HOME="$work/psr4i/p/home" HKM_PKG_CACHE="$work/psr4i/p/cache" "$ppkg" install >"$work/psr4i-p.out" 2>&1 ); px=$?
expect_both "psr-4 + target-dir through install: refused (exit status)" "1" "$cx" "$px"

# 4c. a bin with a ".." segment, from a lock: Composer refuses the transaction.
mkdir -p "$work/esc/c" "$work/esc/p"
for who in c p; do
    cp -R "$here/fixture/esc/legacy" "$work/esc/$who/legacy"
    cp -R "$here/fixture/esc/proj" "$work/esc/$who/proj"
    mkdir -p "$work/esc/$who/home" "$work/esc/$who/cache"
done
# `composer update` refuses this bin itself (ValidatingArrayLoader, at resolve),
# so no lock can come from it. The lock is written by hand, and both tools
# install from that one file.
python3 - "$work/esc/c/proj/composer.lock" <<'PY'
import json, sys
json.dump({
    "_readme": ["hand-written: composer update refuses the bin, so no lock comes from it"],
    "content-hash": "0" * 32,
    "packages": [{
        "name": "acme/esc", "version": "1.0.0", "version_normalized": "1.0.0.0",
        "type": "library", "bin": ["../esc/real"],
        "dist": {"type": "path", "url": "../legacy", "reference": "none"},
    }],
    "packages-dev": [], "aliases": [], "minimum-stability": "stable",
    "stability-flags": {}, "prefer-stable": False, "prefer-lowest": False,
    "platform": {}, "platform-dev": {}, "plugin-api-version": "2.6.0",
}, open(sys.argv[1], "w"), indent=4)
PY
cp "$work/esc/c/proj/composer.lock" "$work/esc/p/proj/composer.lock"
( cd "$work/esc/c/proj" && COMPOSER_HOME="$work/esc/c/home" composer install --no-interaction -q >"$work/esc-c.out" 2>&1 ); cx=$?
( cd "$work/esc/p/proj" && COMPOSER_HOME="$work/esc/p/home" HKM_PKG_CACHE="$work/esc/p/cache" "$ppkg" install >"$work/esc-p.out" 2>&1 ); px=$?
expect_both "bin with '..' in the lock: refused (exit status)" "1" "$cx" "$px"
# Composer wraps its box at 80 columns, so the match stops before the wrap.
expect_both "bin with '..' in the lock: the refusal names the bin" "1" \
    "$(grep -c 'acme/esc has an invalid bin ../esc/real' "$work/esc-c.out" | awk '{print ($1>0)?1:0}')" \
    "$(grep -c 'acme/esc has an invalid bin ../esc/real' "$work/esc-p.out" | awk '{print ($1>0)?1:0}')"
check "bin with '..' in the lock: nothing was placed" \
    "$([ -e "$work/esc/c/proj/vendor/acme/esc" ] && echo placed || echo none)" \
    "$([ -e "$work/esc/p/proj/vendor/acme/esc" ] && echo placed || echo none)"

# 4d. COMPOSER_ROOT_VERSION: the root's own version in installed.php. The
# project has no version and no VCS, so only the env can name it.
for value in 1.2-dev 1.2.3 0 ""; do
    tag=$(printf '%s' "${value:-empty}" | tr -c 'a-zA-Z0-9.' '_')
    for who in c p; do
        d=$work/rv-$tag/$who
        mkdir -p "$d/home" "$d/cache"
        cp -R "$work/$who/legacy" "$d/legacy"
        cp -R "$work/$who/proj" "$d/proj"
        cp "$work/$who/proj/composer.lock" "$d/proj/composer.lock" 2>/dev/null
    done
    ( cd "$work/rv-$tag/c/proj" && COMPOSER_ROOT_VERSION="$value" COMPOSER_HOME="$work/rv-$tag/c/home" composer install --no-interaction -q >/dev/null 2>&1 )
    ( cd "$work/rv-$tag/p/proj" && COMPOSER_ROOT_VERSION="$value" COMPOSER_HOME="$work/rv-$tag/p/home" HKM_PKG_CACHE="$work/rv-$tag/p/cache" "$ppkg" install >/dev/null 2>&1 )
    root_version() { grep -o "'pretty_version' => '[^']*'" "$1/vendor/composer/installed.php" | head -1; }
    check "COMPOSER_ROOT_VERSION='$value': root pretty_version" \
        "$(root_version "$work/rv-$tag/c/proj")" \
        "$(root_version "$work/rv-$tag/p/proj")"
    note "COMPOSER_ROOT_VERSION='$value': the value both wrote" "$(root_version "$work/rv-$tag/c/proj")"
done

# ── 5. the ROOT target-dir loader (AutoloadGenerator::dump, $targetDirLoader) ──
# A root with a truthy target-dir and a non-empty psr-0 gets a $targetDirLoader
# method in autoload_real.php. Each row is a root-only project, dumped standalone
# by both tools with the suffix pinned, compared file by file, and then PHP is
# asked whether the root's class loads, so a row cannot pass on two empty answers.
cat > "$work/class-check.php" <<'PHP'
<?php
require $argv[1] . '/vendor/autoload.php';
echo json_encode(class_exists($argv[2])), "\n";
PHP
root_files=(autoload_namespaces.php autoload_psr4.php autoload_classmap.php autoload_files.php autoload_static.php autoload_real.php)
root_case() {                # $1 = name, $2 = composer.json members, $3 = class probed, $4 = what PHP answers
    local name=$1 members=$2 cls=$3 want=$4 c=$work/root-$1/c p=$work/root-$1/p d f cx px
    for d in "$c" "$p"; do
        mkdir -p "$d/vendor/composer"
        printf '{"name":"acme/root","config":{"autoloader-suffix":"PINNED"},%s}\n' "$members" > "$d/composer.json"
        printf '<?php\nnamespace Acme\\Legacy;\nclass Thing {}\n' > "$d/Thing.php"
        # dev true: with no --dev/--no-dev flag, Composer takes the mode from this file.
    printf '{"packages":[],"dev":true}\n' > "$d/vendor/composer/installed.json"
    done
    ( cd "$c" && COMPOSER_HOME="$work/c/home" composer dump-autoload --no-interaction -q >/dev/null 2>&1 ); cx=$?
    ( cd "$p" && HKM_PKG_CACHE="$work/p/cache" "$ppkg" autoload >/dev/null 2>&1 ); px=$?
    expect_both "root loader [$name]: dump exit status" 0 "$cx" "$px"
    for f in "${root_files[@]}"; do
        check "root loader [$name]: $f" "$(sum_of "$c/vendor/composer/$f")" "$(sum_of "$p/vendor/composer/$f")"
    done
    expect_both "root loader [$name]: $cls loads" "$want" \
        "$(php "$work/class-check.php" "$c" "$cls")" "$(php "$work/class-check.php" "$p" "$cls")"
}
ROOT_PSR0='"autoload":{"psr-0":{"Acme\\Legacy\\":""}}'
root_case slash      "$ROOT_PSR0,\"target-dir\":\"Acme/Legacy\""   'Acme\Legacy\Thing' true
root_case slash-end  "$ROOT_PSR0,\"target-dir\":\"Acme/Legacy/\""  'Acme\Legacy\Thing' true
root_case leading    "$ROOT_PSR0,\"target-dir\":\"/Acme/Legacy\""  'Acme\Legacy\Thing' true
root_case backslash  "$ROOT_PSR0,\"target-dir\":\"Acme\\\\Legacy\"" 'Acme\Legacy\Thing' true
root_case dotted     "$ROOT_PSR0,\"target-dir\":\"Acme/../Legacy\"" 'Acme\Legacy\Thing' true
root_case depth-3    "$ROOT_PSR0,\"target-dir\":\"a/b/c\""         'Acme\Legacy\Thing' false
root_case zero       "$ROOT_PSR0,\"target-dir\":\"0\""             'Acme\Legacy\Thing' false
root_case empty      "$ROOT_PSR0,\"target-dir\":\"\""              'Acme\Legacy\Thing' false
root_case two-prefix '"autoload":{"psr-0":{"Other\\":"","Acme\\Legacy\\":""}},"target-dir":"Acme/Legacy"' 'Acme\Legacy\Thing' true
root_case empty-key  '"autoload":{"psr-0":{"":"","Acme\\Legacy\\":""}},"target-dir":"Acme/Legacy"' 'Acme\Legacy\Thing' true
root_case raw-key    '"autoload":{"psr-0":{"\\Acme\\Legacy\\":""}},"target-dir":"Acme/Legacy"' 'Acme\Legacy\Thing' false
root_case psr4-only  '"autoload":{"psr-4":{"Other\\":"src/"}},"target-dir":"Acme/Legacy"' 'Acme\Legacy\Thing' false
root_case dev-psr0   '"autoload-dev":{"psr-0":{"Acme\\Legacy\\":""}},"target-dir":"Acme/Legacy"' 'Acme\Legacy\Thing' false

# ── 6. a classmap entry the dump cannot read (AutoloadGenerator::dump, no try) ──
# Composer's ClassMapGenerator throws on a path that is neither a file nor a
# folder, on an unreadable folder or file, and on a glob that matches nothing;
# the dump exits 1 on each. A glob that matches is expanded by both tools
# (GLOB_ONLYDIR, braces, sorted matches), and exclude-from-classmap is a regex
# in both (`*` one segment, `**` any depth, anchored at a segment boundary).
cm_tree() {                  # $1 = name, $2 = composer.json members, $3 = setup run in each tree, $4 = dump flags
    local name=$1 members=$2 setup=$3 flags=${4:-} w
    for w in c p; do
        local d=$work/cm-$name/$w
        mkdir -p "$d/vendor/composer" "$d/src"
        printf '{"name":"acme/root","config":{"autoloader-suffix":"PINNED"},%s}\n' "$members" > "$d/composer.json"
        printf '<?php\nnamespace Acme\\Legacy;\nclass Thing {}\n' > "$d/Thing.php"
        printf '<?php\nnamespace App;\nclass Ok {}\n' > "$d/src/Ok.php"
        printf '{"packages":[],"dev":false}\n' > "$d/vendor/composer/installed.json"
        ( cd "$d" && eval "$setup" )
    done
    ( cd "$work/cm-$name/c" && COLUMNS=1000 COMPOSER_HOME="$work/c/home" composer dump-autoload --no-interaction $flags > "$work/cm-$name/c.out" 2>&1 ); cm_c=$?
    ( cd "$work/cm-$name/p" && COLUMNS=1000 HKM_PKG_CACHE="$work/p/cache" "$ppkg" autoload $flags > "$work/cm-$name/p.out" 2>&1 ); cm_p=$?
}
cm_files() {                 # $1 = name, $2 = label: the generated files, byte for byte
    local f
    for f in "${root_files[@]}"; do
        check "$2: $f" "$(sum_of "$work/cm-$1/c/vendor/composer/$f")" "$(sum_of "$work/cm-$1/p/vendor/composer/$f")"
    done
}
hit() { if grep -qF -- "$2" "$1"; then echo yes; else echo no; fi; }

cm_tree missing '"autoload":{"classmap":["missing/"]}' ''
expect_both "classmap missing dir: dump exit status" 1 "$cm_c" "$cm_p"
expect_both "classmap missing dir: the message names it" yes \
    "$(hit "$work/cm-missing/c.out" 'Could not scan for classes inside "missing/"')" \
    "$(hit "$work/cm-missing/p.out" 'Could not scan for classes inside "missing/"')"

cm_tree missing-file '"autoload":{"classmap":["missing.php"]}' ''
expect_both "classmap missing .php file: dump exit status" 1 "$cm_c" "$cm_p"

cm_tree unreadable '"autoload":{"classmap":["locked/"]}' 'mkdir -p locked && printf "<?php\nclass L {}\n" > locked/L.php && chmod 000 locked'
if [ "$(id -u)" = 0 ]; then
    note "classmap unreadable dir" "skipped: running as root, which reads a 000 directory"
else
    expect_both "classmap unreadable dir: dump exit status" 1 "$cm_c" "$cm_p"
    # On 2026-12-13 ppkg exited 1 here on ubuntu — so it DID refuse — while this
    # row said its message was absent, and the same row passed on macOS. The
    # grep is for one exact spelling, `locked/` with its trailing slash, so a
    # path spelled differently on another platform reads as silence. Show what
    # it actually wrote; stderr, so no verdict moves.
    if [ "$(hit "$work/cm-unreadable/p.out" 'Could not read "locked/" for the classmap')" != yes ]; then
        printf '      [ppkg] no `Could not read "locked/"` in its output; it said:\n' >&2
        sed -e 's/^/        | /' -e '20,$d' "$work/cm-unreadable/p.out" >&2
    fi
    expect_pair "classmap unreadable dir: the message (Composer's read error, ppkg's own)" yes yes \
        "$(hit "$work/cm-unreadable/c.out" 'Failed to open directory')" \
        "$(hit "$work/cm-unreadable/p.out" 'Could not read "locked/" for the classmap')"
fi

# A folder UNDER a readable classmap folder that cannot be read. Composer's
# RecursiveDirectoryIterator throws, and the dump exits 1. scanTree records the
# failure and keeps walking; the classmap caller refuses.
if [ "$(id -u)" = 0 ]; then
    note "classmap unreadable nested dir" "skipped: running as root, which reads a 000 directory"
    note "classmap unreadable file" "skipped: running as root, which reads a 000 file"
else
    cm_tree nested-unreadable '"autoload":{"classmap":["src/"]}' 'mkdir -p src/sub && printf "<?php\nnamespace App\\\\Sub;\nclass Hidden {}\n" > src/sub/Hidden.php && chmod 000 src/sub'
    expect_both "classmap unreadable nested dir: dump exit status" 1 "$cm_c" "$cm_p"
    expect_both "classmap unreadable nested dir: the message names the failure" yes \
        "$(hit "$work/cm-nested-unreadable/c.out" 'Failed to open directory')" \
        "$(hit "$work/cm-nested-unreadable/p.out" 'Could not read "')"
    # Composer's PhpFileParser: an unreadable PHP file throws, and the dump exits 1.
    cm_tree unreadable-file '"autoload":{"classmap":["src/"]}' 'mkdir -p src && printf "<?php\nclass Ok {}\n" > src/Ok.php && printf "<?php\nclass Locked {}\n" > src/Locked.php && chmod 000 src/Locked.php'
    expect_both "classmap unreadable PHP file: dump exit status" 1 "$cm_c" "$cm_p"
    expect_both "classmap unreadable PHP file: the message names it" yes \
        "$(hit "$work/cm-unreadable-file/c.out" 'is not readable')" \
        "$(hit "$work/cm-unreadable-file/p.out" 'is not readable')"
fi

# A glob that matches: Composer expands it (GLOB_ONLYDIR) and scans every match.
cm_tree glob-hit '"autoload":{"classmap":["sr*/"]}' 'mkdir -p src/a && printf "<?php\nclass InA {}\n" > src/a/A.php && printf "<?php\nclass Top {}\n" > src/T.php'
expect_both "classmap glob that matches: dump exit status" 0 "$cm_c" "$cm_p"
cm_files glob-hit "classmap glob that matches"
expect_both "classmap glob that matches: its classes are in the map" yes \
    "$(hit "$work/cm-glob-hit/c/vendor/composer/autoload_classmap.php" 'InA')" \
    "$(hit "$work/cm-glob-hit/p/vendor/composer/autoload_classmap.php" 'InA')"

cm_tree glob-deep '"autoload":{"classmap":["src/**/"]}' 'mkdir -p src/a/x && printf "<?php\nclass Shallow {}\n" > src/a/S.php && printf "<?php\nclass Deep {}\n" > src/a/x/D.php'
expect_both "classmap glob src/**/: dump exit status" 0 "$cm_c" "$cm_p"
cm_files glob-deep "classmap glob src/**/"

cm_tree glob-brace '"autoload":{"classmap":["src/{a,b}*/"]}' 'mkdir -p src/abc src/bx src/zz && printf "<?php\nclass InAbc {}\n" > src/abc/A.php && printf "<?php\nclass InBx {}\n" > src/bx/B.php && printf "<?php\nclass InZz {}\n" > src/zz/Z.php'
expect_both "classmap glob with braces: dump exit status" 0 "$cm_c" "$cm_p"
cm_files glob-brace "classmap glob with braces"
expect_both "classmap glob with braces: zz is not matched" no \
    "$(hit "$work/cm-glob-brace/c/vendor/composer/autoload_classmap.php" 'InZz')" \
    "$(hit "$work/cm-glob-brace/p/vendor/composer/autoload_classmap.php" 'InZz')"

cm_tree glob-dup '"autoload":{"classmap":["*/"]}' 'mkdir -p a b && printf "<?php\nclass Dup {}\n" > a/X.php && printf "<?php\nclass Dup {}\n" > b/Y.php'
expect_both "classmap glob, duplicate class: dump exit status" 0 "$cm_c" "$cm_p"
cm_files glob-dup "classmap glob, duplicate class"

cm_tree glob-literal-star '"autoload":{"classmap":["a*b/"]}' 'mkdir -p "a*b" && printf "<?php\nclass Lit {}\n" > "a*b/L.php"'
expect_both "classmap literal * directory: dump exit status" 0 "$cm_c" "$cm_p"
cm_files glob-literal-star "classmap literal * directory"

cm_tree glob-bracket '"autoload":{"classmap":["src/[ab]/"]}' 'mkdir -p src/a && printf "<?php\nclass InA {}\n" > src/a/A.php'
expect_both "classmap [ab] with no *: dump exit status" 1 "$cm_c" "$cm_p"
expect_both "classmap [ab] with no *: the message" yes \
    "$(hit "$work/cm-glob-bracket/c.out" 'does not appear to be a file nor a folder')" \
    "$(hit "$work/cm-glob-bracket/p.out" 'does not appear to be a file nor a folder')"

cm_tree glob-files-only '"autoload":{"classmap":["src/*.php"]}' 'mkdir -p src && printf "<?php\nclass F {}\n" > src/F.php'
expect_both "classmap src/*.php (files only): dump exit status" 1 "$cm_c" "$cm_p"
expect_both "classmap src/*.php (files only): the message" yes \
    "$(hit "$work/cm-glob-files-only/c.out" 'The "src/*.php" directory does not exist.')" \
    "$(hit "$work/cm-glob-files-only/p.out" 'The "src/*.php" directory does not exist.')"

# Exclusions are regexes (Composer's parseAutoloadsType), not globs.
excl_row() {                 # $1 = name, $2 = exclude pattern, $3 = setup, $4 = class that must be absent, $5 = class that must stay
    cm_tree "$1" "\"autoload\":{\"classmap\":[\"src/\"],\"exclude-from-classmap\":[\"$2\"]}" "$3"
    expect_both "exclude-from-classmap $2: dump exit status" 0 "$cm_c" "$cm_p"
    cm_files "$1" "exclude-from-classmap $2"
    expect_both "exclude-from-classmap $2: $4 is excluded" no \
        "$(hit "$work/cm-$1/c/vendor/composer/autoload_classmap.php" "'$4' =>")" \
        "$(hit "$work/cm-$1/p/vendor/composer/autoload_classmap.php" "'$4' =>")"
    expect_both "exclude-from-classmap $2: $5 is kept" yes \
        "$(hit "$work/cm-$1/c/vendor/composer/autoload_classmap.php" "'$5' =>")" \
        "$(hit "$work/cm-$1/p/vendor/composer/autoload_classmap.php" "'$5' =>")"
}
excl_row excl-boundary 'src/Skip' 'mkdir -p src/Skip src/SkipMe && printf "<?php\nclass InSkip {}\n" > src/Skip/A.php && printf "<?php\nclass InSkipMe {}\n" > src/SkipMe/B.php' InSkip InSkipMe
excl_row excl-star 'src/*/Skip' 'mkdir -p src/a/Skip src/Skip && printf "<?php\nclass ASkip {}\n" > src/a/Skip/X.php && printf "<?php\nclass TopSkip {}\n" > src/Skip/Y.php' ASkip TopSkip
excl_row excl-wild 'src/Sk*' 'mkdir -p src/Skip src/Other && printf "<?php\nclass InSkip {}\n" > src/Skip/A.php && printf "<?php\nclass InOther {}\n" > src/Other/O.php' InSkip InOther

cm_tree excl-missing-glob '"autoload":{"classmap":["src/"],"exclude-from-classmap":["nomatch/*"]}' 'mkdir -p src && printf "<?php\nclass Kept {}\n" > src/K.php'
expect_both "exclude-from-classmap glob matching nothing: dump exit status" 0 "$cm_c" "$cm_p"
cm_files excl-missing-glob "exclude-from-classmap glob matching nothing"

cm_tree dev-default '"autoload-dev":{"psr-0":{"Dev\\":""}}' ''
composer_dev=$(grep -c 'Dev' "$work/cm-dev-default/c/vendor/composer/autoload_namespaces.php" || true)
ppkg_dev=$(grep -c 'Dev' "$work/cm-dev-default/p/vendor/composer/autoload_namespaces.php" || true)
expect_both "autoload-dev with installed.json dev=false, no flag: Dev is not mapped" 0 "$composer_dev" "$ppkg_dev"

cm_tree glob-miss '"autoload":{"classmap":["nomatch/*"]}' ''
expect_both "classmap glob that matches nothing: dump exit status" 1 "$cm_c" "$cm_p"
expect_both "classmap glob that matches nothing: the message" yes \
    "$(hit "$work/cm-glob-miss/c.out" 'The "nomatch/*" directory does not exist.')" \
    "$(hit "$work/cm-glob-miss/p.out" 'The "nomatch/*" directory does not exist.')"

cm_tree inc-file '"autoload":{"classmap":["data.inc"]}' "printf '<?php\nclass FromInc {}\n' > data.inc"
expect_both "classmap non-.php file: dump exit status" 0 "$cm_c" "$cm_p"
cm_files inc-file "classmap non-.php file"
expect_both "classmap non-.php file: its class loads" true \
    "$(php "$work/class-check.php" "$work/cm-inc-file/c" FromInc)" "$(php "$work/class-check.php" "$work/cm-inc-file/p" FromInc)"

cm_tree psr4-missing-o '"autoload":{"psr-4":{"Acme\\Legacy\\":"missing/"}}' '' '-o'
expect_both "psr-4 missing dir under -o: dump exit status (Composer skips it)" 0 "$cm_c" "$cm_p"
cm_files psr4-missing-o "psr-4 missing dir under -o"

cm_tree excl-missing '"autoload":{"classmap":["src/"],"exclude-from-classmap":["missing/"]}' ''
expect_both "exclude-from-classmap missing dir: dump exit status" 0 "$cm_c" "$cm_p"
cm_files excl-missing "exclude-from-classmap missing dir"

cm_tree files-missing '"autoload":{"files":["missing.php"]}' ''
expect_both "files missing: dump exit status (files are not checked)" 0 "$cm_c" "$cm_p"
cm_files files-missing "files missing"

cm_tree root-empty '"autoload":{"classmap":[""]}' ''
expect_both "classmap empty entry (the root): dump exit status" 0 "$cm_c" "$cm_p"
cm_files root-empty "classmap empty entry"

cm_tree int-key '"autoload":{"psr-0":{"0":"src/"}}' ''
expect_both "psr-0 integer-looking key: dump exit status (Composer TypeError)" 1 "$cm_c" "$cm_p"

cm_tree empty-psr4 '"autoload":{"psr-4":{"":"src/"}}' ''
expect_both "psr-4 empty prefix: dump exit status" 0 "$cm_c" "$cm_p"
cm_files empty-psr4 "psr-4 empty prefix"

cm_tree empty-psr0 '"autoload":{"psr-0":{"":"src/"}}' ''
expect_both "psr-0 empty prefix: dump exit status" 0 "$cm_c" "$cm_p"
cm_files empty-psr0 "psr-0 empty prefix"

cm_tree lead-psr4 '"autoload":{"psr-4":{"\\Acme\\Legacy\\":""}}' ''
expect_both "psr-4 leading backslash: dump exit status" 0 "$cm_c" "$cm_p"
cm_files lead-psr4 "psr-4 leading backslash"

# ── 7. an installed package whose classmap directory is missing ─────────────
# The same refusal on the install path: `composer install` and `ppkg install`
# both run the dump after placing the tree, and both must fail on the package.
mkdir -p "$work/dmiss/c" "$work/dmiss/p"
for who in c p; do
    mkdir -p "$work/dmiss/$who/dep/src" "$work/dmiss/$who/proj" "$work/dmiss/$who/home" "$work/dmiss/$who/cache"
    printf '{"name":"acme/dep","version":"1.0.0","autoload":{"classmap":["missing/"]}}\n' > "$work/dmiss/$who/dep/composer.json"
    printf '<?php\nnamespace Acme\\Dep;\nclass D {}\n' > "$work/dmiss/$who/dep/src/D.php"
    printf '{"name":"acme/proj","require":{"acme/dep":"*"},"repositories":[{"type":"path","url":"../dep"}],"config":{"secure-http":false}}\n' > "$work/dmiss/$who/proj/composer.json"
done
( cd "$work/dmiss/c/proj" && COMPOSER_HOME="$work/dmiss/c/home" composer update --no-install -q >/dev/null 2>&1 )
cp "$work/dmiss/c/proj/composer.lock" "$work/dmiss/p/proj/composer.lock"
( cd "$work/dmiss/c/proj" && COLUMNS=1000 COMPOSER_HOME="$work/dmiss/c/home" composer install --no-interaction -q > "$work/dmiss-c.out" 2>&1 ); dmc=$?
( cd "$work/dmiss/p/proj" && COLUMNS=1000 HKM_PKG_CACHE="$work/dmiss/p/cache" COMPOSER_HOME="$work/dmiss/p/home" "$ppkg" install > "$work/dmiss-p.out" 2>&1 ); dmp=$?
expect_both "installed package with a missing classmap dir: install exit status" 1 "$dmc" "$dmp"
expect_both "installed package with a missing classmap dir: the message names it" yes \
    "$(hit "$work/dmiss-c.out" 'Could not scan for classes inside')" "$(hit "$work/dmiss-p.out" 'Could not scan for classes inside')"

cd "$here" || exit 2
if [ "$record" = 1 ]; then
    {
        echo "Recorded side-by-side: composer $(composer --version 2>/dev/null | awk '{print $3}') vs ppkg, $(date +%F)."
        echo "Regenerate with ./run.sh --record."
        echo
        for r in "${rows[@]}"; do echo "$r" | sed -E 's/ +$//'; done
    } > RECORDED.txt
    echo "RECORDED.txt rewritten."
fi

if [ "$fails" -gt 0 ]; then
    echo "FAIL: $fails difference(s)." >&2
    exit 1
fi
echo "OK: every shape matches."
