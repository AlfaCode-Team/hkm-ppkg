#!/usr/bin/env bash
#
# R1 side-by-side for COMPOSER PLUGINS: the one part of this package where a
# third party's PHP runs inside the installer. ppkg has no plugin architecture
# of its own — it starts a PHP host process, hands plugin code a 42-class shim
# of Composer's API, and answers the shim's calls over a JSON bridge. Whether
# that is parity or theatre is not decidable from ppkg's own tests, which is
# why this directory exists: every row below is the real `composer` and the
# real `ppkg` on one fixture, with the difference asserted.
#
# What is pinned:
#
#   install      a plugin that MUTATES the root package from pre-autoload-dump,
#                reads an install path at post-install-cmd, and records every
#                event it receives. Both vendor trees compared byte for byte,
#                every generated autoload file, and PHP asked to load a class
#                that exists only because the plugin added a psr-4 rule
#   update       the same plugin under `update`: post-update-cmd fires and
#                post-install-cmd does not. Composer fires exactly two script
#                events per command and so must ppkg
#   permissions  all five states of `config.allow-plugins` — a true rule, a
#                false rule, blanket true, blanket false, and NO rule, which
#                Composer refuses outright with a non-zero exit
#   --no-plugins the flag, on a project whose plugin is allowed
#   refused      a plugin reaching for `Composer::getDownloadManager`, which
#                the shim does not serve. A RECORDED DIVERGENCE: Composer runs
#                it, ppkg refuses the install. Both sides are asserted, so the
#                divergence cannot quietly become a different one
#   real plugin  phpstan/extension-installer from packagist, if it is
#                reachable — the rows are skipped, not failed, when it is not
#
# Every local package is a `path` repository. Only the last group needs the
# network.
#
#   ./run.sh              compare, print a table, exit non-zero on a difference
#   ./run.sh --record     the same, and rewrite RECORDED.txt
#
# Needs `composer` and `php` on PATH, and a ppkg binary: $PPKG, else
# ../../../zig-out/bin/ppkg (run `zig build` first).
set -uo pipefail
unset COMPOSER_ROOT_VERSION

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
hit() { if grep -qF -- "$2" "$1" 2>/dev/null; then echo yes; else echo no; fi; }
# The contents of a file the plugin wrote, or the word "absent". A missing
# evidence file is an answer: it says the plugin did not reach that point.
body() { if [ -f "$1" ]; then tr -d '\n' < "$1"; else echo absent; fi; }
# Every event the plugin saw, in order, on one line.
events() { if [ -f "$1" ]; then tr '\n' ',' < "$1" | sed 's/,$//'; else echo none; fi; }
sum_of() { if [ -f "$1" ]; then cksum < "$1"; else echo absent; fi; }
generated=(autoload_namespaces.php autoload_classmap.php autoload_files.php autoload_psr4.php)

# A pair of trees — one for each tool — with a sibling copy of the fixture's
# path repositories. $1 = name, $2 = the `config` object to write (the literal
# word `drop` removes the key), rest = extra composer.json merge, as JSON.
lay() {
    local name=$1 cfg=$2 extra=${3:-'{}'}
    local who
    for who in c p; do
        mkdir -p "$work/$name/$who/home" "$work/$name/$who/cache"
        cp -R "$here/fixture/pkgs" "$work/$name/$who/pkgs"
        cp -R "$here/fixture/proj" "$work/$name/$who/proj"
        php -r '
            $f = $argv[1];
            $j = json_decode(file_get_contents($f), true);
            if ($argv[2] === "drop") { unset($j["config"]); } else { $j["config"] = json_decode($argv[2], true); }
            foreach (json_decode($argv[3], true) as $k => $v) { $j[$k] = $v; }
            file_put_contents($f, json_encode($j, JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES) . "\n");
        ' "$work/$name/$who/proj/composer.json" "$cfg" "$extra"
    done
    # One lock, written by real Composer with plugins OFF so the lock itself
    # cannot be a plugin's doing, then copied to both trees.
    ( cd "$work/$name/c/proj" && COMPOSER_HOME="$work/$name/c/home" \
        composer update --no-install --no-plugins --no-audit -q ) \
        || { echo "$name: composer update failed" >&2; exit 2; }
    cp "$work/$name/c/proj/composer.lock" "$work/$name/p/proj/composer.lock"
}
run_c() {                    # $1 = tree name, rest = composer args
    local name=$1; shift
    ( cd "$work/$name/c/proj" && COLUMNS=1000 COMPOSER_HOME="$work/$name/c/home" \
        composer "$@" --no-interaction > "$work/$name/c.out" 2>&1 )
}
run_p() {                    # $1 = tree name, rest = ppkg args
    local name=$1; shift
    ( cd "$work/$name/p/proj" && COLUMNS=1000 COMPOSER_HOME="$work/$name/p/home" \
        HKM_PKG_CACHE="$work/$name/p/cache" "$ppkg" "$@" > "$work/$name/p.out" 2>&1 )
}

# ── 1. install: the plugin runs, and what it did reaches the tree ───────────
lay basic '{"allow-plugins":{"acme/hello":true}}'
run_c basic install; bc=$?
run_p basic install; bp=$?
expect_both "install: exit status" 0 "$bc" "$bp"

# The whole vendor tree, byte for byte. `vendor/composer/installed.json` and
# the four generated files are in here too; the rows below name them so a
# difference says WHICH file, not just that one exists.
check "install: diff -r of the two vendor trees" "" \
    "$(diff -r "$work/basic/c/proj/vendor" "$work/basic/p/proj/vendor" 2>&1)"
for f in "${generated[@]}"; do
    check "install: $f" \
        "$(sum_of "$work/basic/c/proj/vendor/composer/$f")" \
        "$(sum_of "$work/basic/p/proj/vendor/composer/$f")"
done

# The mutation itself: a rule composer.json does not contain.
expect_both "install: the plugin's psr-4 rule is in autoload_psr4.php" yes \
    "$(hit "$work/basic/c/proj/vendor/composer/autoload_psr4.php" "App\\\\Generated\\\\")" \
    "$(hit "$work/basic/p/proj/vendor/composer/autoload_psr4.php" "App\\\\Generated\\\\")"
# …and PHP agreeing to load a class through it. A generated file that merely
# mentions the prefix is not the claim; the claim is that the class loads.
cat > "$work/load-check.php" <<'PHP'
<?php
require $argv[1] . '/vendor/autoload.php';
echo class_exists('App\\Generated\\Thing') ? 'loads' : 'missing', "\n";
PHP
expect_both "install: a class under the plugin's rule loads" loads \
    "$(php "$work/load-check.php" "$work/basic/c/proj")" \
    "$(php "$work/load-check.php" "$work/basic/p/proj")"

# The three evidence files, and the order.
for e in pre post install; do
    check "install: EVIDENCE-$e.txt" \
        "$(body "$work/basic/c/proj/EVIDENCE-$e.txt")" \
        "$(body "$work/basic/p/proj/EVIDENCE-$e.txt")"
done
check "install: the events the plugin saw, in order" \
    "$(events "$work/basic/c/proj/EVENTS.txt")" \
    "$(events "$work/basic/p/proj/EVENTS.txt")"
note "install: that order" "$(events "$work/basic/c/proj/EVENTS.txt")"
expect_both "install: post-update-cmd did NOT fire" absent \
    "$(body "$work/basic/c/proj/EVIDENCE-update.txt")" \
    "$(body "$work/basic/p/proj/EVIDENCE-update.txt")"

# ── 2. update: the other command, and the other pair of script events ───────
# Run over the tree the install just built, so the plugin is already placed and
# both tools load it from the installed repository rather than from the lock.
rm -f "$work/basic"/{c,p}/proj/EVENTS.txt "$work/basic"/{c,p}/proj/EVIDENCE-*.txt
run_c basic update --no-audit; uc=$?
run_p basic update; up=$?
expect_both "update: exit status" 0 "$uc" "$up"
check "update: the events the plugin saw, in order" \
    "$(events "$work/basic/c/proj/EVENTS.txt")" \
    "$(events "$work/basic/p/proj/EVENTS.txt")"
note "update: that order" "$(events "$work/basic/c/proj/EVENTS.txt")"
check "update: EVIDENCE-update.txt" \
    "$(body "$work/basic/c/proj/EVIDENCE-update.txt")" \
    "$(body "$work/basic/p/proj/EVIDENCE-update.txt")"
expect_both "update: post-install-cmd did NOT fire" absent \
    "$(body "$work/basic/c/proj/EVIDENCE-install.txt")" \
    "$(body "$work/basic/p/proj/EVIDENCE-install.txt")"

# ── 3. config.allow-plugins: all five states ───────────────────────────────
# The permission gate is the only thing standing between a lock file and
# arbitrary code execution, so each state is asserted on its own.
perm() {                     # $1 = name, $2 = config, $3 = expected exit, $4 = expected events
    lay "$1" "$2"
    run_c "$1" install; local pc=$?
    run_p "$1" install; local pp=$?
    expect_both "allow-plugins $1: exit status" "$3" "$pc" "$pp"
    expect_both "allow-plugins $1: events" "$4" \
        "$(events "$work/$1/c/proj/EVENTS.txt")" \
        "$(events "$work/$1/p/proj/EVENTS.txt")"
}
ran='activate,pre-autoload-dump,post-autoload-dump,post-install-cmd'
perm rule-true  '{"allow-plugins":{"acme/hello":true}}'  0 "$ran"
perm rule-false '{"allow-plugins":{"acme/hello":false}}' 0 none
perm all-true   '{"allow-plugins":true}'                 0 "$ran"
perm all-false  '{"allow-plugins":false}'                0 none
# No rule at all. Composer throws PluginBlockedException and exits non-zero
# rather than guessing; ppkg must not be more permissive than that.
perm no-rule    'drop'                                   1 none
expect_both "allow-plugins no-rule: the message names the package" yes \
    "$(hit "$work/no-rule/c.out" 'acme/hello')" "$(hit "$work/no-rule/p.out" 'acme/hello')"
expect_both "allow-plugins no-rule: it names allow-plugins" yes \
    "$(hit "$work/no-rule/c.out" 'allow-plugins')" "$(hit "$work/no-rule/p.out" 'allow-plugins')"
expect_both "allow-plugins no-rule: nothing was written to vendor/composer" absent \
    "$(sum_of "$work/no-rule/c/proj/vendor/composer/autoload_psr4.php")" \
    "$(sum_of "$work/no-rule/p/proj/vendor/composer/autoload_psr4.php")"

# ── 4. --no-plugins on a project whose plugin IS allowed ───────────────────
lay noflag '{"allow-plugins":{"acme/hello":true}}'
run_c noflag install --no-plugins; nc=$?
run_p noflag install --no-plugins; np=$?
expect_both "--no-plugins: exit status" 0 "$nc" "$np"
expect_both "--no-plugins: events" none \
    "$(events "$work/noflag/c/proj/EVENTS.txt")" \
    "$(events "$work/noflag/p/proj/EVENTS.txt")"
# The tree is still installed and still dumps — it just has no plugin's rule in
# it, which is the difference a `--no-plugins` tree is FOR.
expect_both "--no-plugins: the tree is still dumped" present \
    "$([ -f "$work/noflag/c/proj/vendor/composer/autoload_psr4.php" ] && echo present || echo absent)" \
    "$([ -f "$work/noflag/p/proj/vendor/composer/autoload_psr4.php" ] && echo present || echo absent)"
expect_both "--no-plugins: and carries no plugin rule" no \
    "$(hit "$work/noflag/c/proj/vendor/composer/autoload_psr4.php" "App\\\\Generated\\\\")" \
    "$(hit "$work/noflag/p/proj/vendor/composer/autoload_psr4.php" "App\\\\Generated\\\\")"
check "--no-plugins: diff -r of the two vendor trees" "" \
    "$(diff -r "$work/noflag/c/proj/vendor" "$work/noflag/p/proj/vendor" 2>&1)"

# ── 5. a plugin the shim does not serve — RECORDED DIVERGENCE ──────────────
# `Composer::getDownloadManager` is on the shim's refused list. ppkg refuses
# the install rather than running the plugin until it reaches that call and
# dies mid-dump with half a tree written.
lay refused '{"allow-plugins":{"acme/refused":true}}' \
    '{"require":{"acme/refused":"^1.0"},"repositories":[{"type":"path","url":"../pkgs/refused"},{"packagist.org":false}]}'
run_c refused install; rc=$?
run_p refused install; rp=$?
expect_pair "refused plugin: install exit status" 0 1 "$rc" "$rp"
expect_pair "refused plugin: the plugin's evidence file" \
    "got=Composer\\Downloader\\DownloadManager" absent \
    "$(body "$work/refused/c/proj/EVIDENCE-refused.txt")" \
    "$(body "$work/refused/p/proj/EVIDENCE-refused.txt")"
note "refused plugin: ppkg names the method it cannot serve" \
    "$(hit "$work/refused/p.out" 'getDownloadManager')"
note "refused plugin: ppkg names the package" \
    "$(hit "$work/refused/p.out" 'acme/refused')"
# The refusal has to be a refusal, not a crash: no partial tree.
expect_both "refused plugin: ppkg wrote no autoloader" absent absent \
    "$(sum_of "$work/refused/p/proj/vendor/composer/autoload_psr4.php")"
# …and `--ignore-unsupported` is the documented way past it: the tree installs,
# the plugin does not run, and the user was told what they are missing.
run_p refused install --ignore-unsupported; ip=$?
note "refused plugin: --ignore-unsupported exit status" "$ip"
note "refused plugin: --ignore-unsupported still dumps" \
    "$([ -f "$work/refused/p/proj/vendor/composer/autoload_psr4.php" ] && echo present || echo absent)"
note "refused plugin: --ignore-unsupported did not run it" \
    "$(body "$work/refused/p/proj/EVIDENCE-refused.txt")"

# ── 6. a real plugin from packagist, if it is reachable ────────────────────
# phpstan/extension-installer is the plugin P8 of docs/COMPOSER-PARITY.md names:
# it reads the installed repository, resolves install paths, and WRITES a PHP
# file into its own vendor directory from post-install-cmd. Nothing about it was
# written for this fixture.
if curl -fsS --max-time 10 -o /dev/null https://repo.packagist.org/packages.json 2>/dev/null; then
    for who in c p; do
        mkdir -p "$work/real/$who/proj" "$work/real/$who/home" "$work/real/$who/cache"
        cat > "$work/real/$who/proj/composer.json" <<'JSON'
{
    "name": "acme/real",
    "require": { "phpstan/extension-installer": "^1.4" },
    "config": { "allow-plugins": { "phpstan/extension-installer": true } }
}
JSON
    done
    ( cd "$work/real/c/proj" && COMPOSER_HOME="$work/real/c/home" \
        composer update --no-install --no-plugins --no-audit -q ) \
        || { echo "real: composer update failed" >&2; exit 2; }
    cp "$work/real/c/proj/composer.lock" "$work/real/p/proj/composer.lock"
    ( cd "$work/real/c/proj" && COLUMNS=1000 COMPOSER_HOME="$work/real/c/home" \
        composer install --no-interaction > "$work/real/c.out" 2>&1 ); xc=$?
    ( cd "$work/real/p/proj" && COLUMNS=1000 COMPOSER_HOME="$work/real/p/home" \
        HKM_PKG_CACHE="$work/real/p/cache" "$ppkg" install > "$work/real/p.out" 2>&1 ); xp=$?
    expect_both "phpstan/extension-installer: install exit status" 0 "$xc" "$xp"

    gen=vendor/phpstan/extension-installer/src/GeneratedConfig.php
    expect_both "phpstan/extension-installer: it wrote GeneratedConfig.php" present \
        "$([ -f "$work/real/c/proj/$gen" ] && echo present || echo absent)" \
        "$([ -f "$work/real/p/proj/$gen" ] && echo present || echo absent)"
    # The file records install paths, so its bytes are the clearest evidence
    # that the plugin was handed the same answers. Compared with each tool's own
    # project directory normalised away, since the two trees are in different
    # directories by construction.
    norm() { sed -e "s#$2#@PROJECT@#g" "$1" 2>/dev/null; }
    check "phpstan/extension-installer: GeneratedConfig.php, paths normalised" \
        "$(norm "$work/real/c/proj/$gen" "$work/real/c/proj")" \
        "$(norm "$work/real/p/proj/$gen" "$work/real/p/proj")"
    # And the whole tree, byte for byte, with no normalisation at all. This row
    # passing means GeneratedConfig.php holds no absolute path — which is the
    # plugin's own doing, not ppkg's, and is why the normalised row above is
    # kept: it is the one that would still say something if that changed.
    check "phpstan/extension-installer: diff -r of the two vendor trees" "" \
        "$(diff -r "$work/real/c/proj/vendor" "$work/real/p/proj/vendor" 2>&1)"
    for f in "${generated[@]}"; do
        check "phpstan/extension-installer: $f" \
            "$(sum_of "$work/real/c/proj/vendor/composer/$f")" \
            "$(sum_of "$work/real/p/proj/vendor/composer/$f")"
    done
else
    note "phpstan/extension-installer" "SKIPPED — repo.packagist.org unreachable"
fi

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
