#!/usr/bin/env bash
#
# R1 side-by-side for `$COMPOSER`: the environment variable that renames the
# ROOT manifest, and from which the lock's name is derived.
#
# The project's manifest is `composer-ci.json` and there is no `composer.json`
# anywhere, so a tool that ignores the variable has nothing to read and cannot
# accidentally pass. Every step is run twice, once per tool, into its own
# directory, and the two directories are then compared byte for byte:
#
#   update     the lock each tool writes, and its NAME
#   install    the eight files each writes under vendor/composer, including the
#              static autoloader's class-name suffix — which Composer derives
#              from the LOCK's content-hash, so a tool reading the wrong lock
#              name emits a different class than `autoload_real.php` calls
#   require    the manifest each tool writes back
#
# `plugin-api-version` is excluded from the lock comparison: this package
# deliberately reports the API of the `InstalledVersions.php` it installs
# (2.9.0) rather than Composer's own, which is a declared divergence in README.
#
#   ./run.sh              compare, print a table, exit non-zero on a difference
#   ./run.sh --record     the same, and rewrite RECORDED.txt
#
# Needs `composer`, `php` and network access to packagist, and a ppkg binary:
# $PPKG, else ../../../zig-out/bin/ppkg.
set -uo pipefail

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

fails=0
rows=()
check() {                    # $1 = what, $2 = expected, $3 = got
    local mark='ok'
    if [ "$2" != "$3" ]; then mark="DIFFERS: composer=$2 ppkg=$3"; fails=$((fails + 1)); fi
    printf '%-46s %s\n' "$1" "$mark"
    rows+=("$(printf '%-46s %s' "$1" "$mark")")
}

export COMPOSER=composer-ci.json

for who in composer ppkg; do
    mkdir -p "$work/$who"
    cp "$here/proj/composer-ci.json" "$work/$who/"
done

# ── update ────────────────────────────────────────────────────────────────────
( cd "$work/composer" && composer update --no-install --no-audit -q ) || { echo "composer update failed" >&2; exit 2; }
( cd "$work/ppkg"     && "$ppkg" update >/dev/null 2>&1 )             || { echo "ppkg update failed" >&2; exit 2; }

for who in composer ppkg; do
    [ -f "$work/$who/composer-ci.lock" ] || { echo "$who wrote no composer-ci.lock" >&2; fails=$((fails + 1)); }
    [ -e "$work/$who/composer.lock" ] && { echo "$who wrote composer.lock, ignoring \$COMPOSER" >&2; fails=$((fails + 1)); }
done

strip_plugin_api() {
    python3 - "$1" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
d.pop('plugin-api-version', None)
print(json.dumps(d, indent=4, sort_keys=True))
PY
}
check "update: the lock, less plugin-api-version" \
    "$(strip_plugin_api "$work/composer/composer-ci.lock" | shasum -a 256 | awk '{print $1}')" \
    "$(strip_plugin_api "$work/ppkg/composer-ci.lock"     | shasum -a 256 | awk '{print $1}')"

# ── install ───────────────────────────────────────────────────────────────────
# From ONE lock, so a difference here is the installer's and not the resolver's.
cp "$work/composer/composer-ci.lock" "$work/ppkg/composer-ci.lock"
( cd "$work/composer" && composer install -q ) || { echo "composer install failed" >&2; exit 2; }
( cd "$work/ppkg"     && "$ppkg" install >/dev/null 2>&1 ) || { echo "ppkg install failed" >&2; exit 2; }

for f in installed.json installed.php autoload_real.php autoload_static.php \
         autoload_psr4.php autoload_namespaces.php autoload_classmap.php platform_check.php; do
    check "install: vendor/composer/$f" \
        "$(shasum -a 256 "$work/composer/vendor/composer/$f" 2>/dev/null | awk '{print $1}')" \
        "$(shasum -a 256 "$work/ppkg/vendor/composer/$f"     2>/dev/null | awk '{print $1}')"
done
check "install: vendor/autoload.php" \
    "$(shasum -a 256 "$work/composer/vendor/autoload.php" 2>/dev/null | awk '{print $1}')" \
    "$(shasum -a 256 "$work/ppkg/vendor/autoload.php"     2>/dev/null | awk '{print $1}')"

# The suffix is the lock's content-hash. Reported on its own line because it is
# the one value that proves the lock NAME was resolved from $COMPOSER: reading
# `composer.lock` finds nothing here, and Composer's fallback is a random hex
# string, so a wrong name shows up as a class name that nothing calls.
suffix() { grep -oE 'ComposerAutoloaderInit[a-zA-Z0-9]+' "$1/vendor/composer/autoload_real.php" | head -1; }
check "install: static autoloader class name" "$(suffix "$work/composer")" "$(suffix "$work/ppkg")"
lock_hash=$(python3 -c "import json;print(json.load(open('$work/composer/composer-ci.lock'))['content-hash'])")
check "install: ... equals the lock's content-hash" \
    "ComposerAutoloaderInit$lock_hash" "$(suffix "$work/ppkg")"

# ── require ───────────────────────────────────────────────────────────────────
( cd "$work/composer" && composer require psr/simple-cache --no-update -q )
( cd "$work/ppkg"     && "$ppkg" require psr/simple-cache --no-update >/dev/null 2>&1 )
check "require --no-update: the manifest written back" \
    "$(shasum -a 256 "$work/composer/composer-ci.json" | awk '{print $1}')" \
    "$(shasum -a 256 "$work/ppkg/composer-ci.json"     | awk '{print $1}')"

# ── the refusal ───────────────────────────────────────────────────────────────
# `$COMPOSER` naming a directory. Composer throws from getComposerFile(); this
# refuses from dispatch. Compared on the exit status, not the wording.
( cd "$work/ppkg" && COMPOSER=vendor composer status >/dev/null 2>&1 ); c=$?
( cd "$work/ppkg" && COMPOSER=vendor "$ppkg" status  >/dev/null 2>&1 ); p=$?
check "COMPOSER naming a directory: exit status" "$c" "$p"

if [ "$record" = 1 ]; then
    {
        echo "Recorded side-by-side: composer $(composer --version 2>/dev/null | awk '{print $3}') vs ppkg, $(date +%F)."
        echo "Regenerate with ./run.sh --record."
        echo
        echo "COMPOSER=composer-ci.json, no composer.json present."
        echo
        for r in "${rows[@]}"; do echo "$r"; done
        echo
        echo "The static autoloader class name both tools emitted:"
        echo "  $(suffix "$work/ppkg")"
    } > "$here/RECORDED.txt"
    echo "RECORDED.txt rewritten."
fi

if [ "$fails" -gt 0 ]; then
    echo "FAIL: $fails difference(s)." >&2
    exit 1
fi
echo "OK: composer and ppkg produce the same files under \$COMPOSER."
