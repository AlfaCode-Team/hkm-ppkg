#!/usr/bin/env bash
#
# R1 side-by-side for the update group: `--with`, the `vendor/name:constraint`
# shorthand, `--patch-only`, `-m/--minimal-changes`, `--bump-after-update`, and
# `bump` itself (docs/COMPOSER-PARITY.md, P6).
#
# These five flags share one mechanism in two halves. `--with`, the shorthand
# and `--patch-only` become TEMPORARY CONSTRAINTS, which Composer applies in the
# pool builder — a version the constraint excludes is REMOVED from the pool, so
# the search fails rather than quietly serving something the operator ruled out
# (PoolBuilder.php:297). `-m` is the other half: a POLICY, not a filter, so a
# package that cannot stay where it is still moves (DefaultPolicy::
# pruneToBestVersion returns the preferred literals only "when any exist").
# `--bump-after-update` then runs `bump` over whatever the lock transaction
# installed or updated.
#
# The rows that earn their place, each a defect this caught or a measured
# surprise:
#
#   * `bump` wrote `^1.3.0` where Composer writes `^1.3`: `VersionBumper`
#     strips trailing `.0` groups from the NORMALISED version first.
#   * `bump` rewrote `>=1.0` as a caret range, changing the constraint's KIND
#     and so its upper bound. Composer replaces only the matching part and keeps
#     the operator it found.
#   * `bump` ran on a STALE lock and wrote constraints nobody had resolved.
#     Composer refuses with exit 2 — including from
#     `update --bump-after-update --dry-run`, where the dry run leaves the lock
#     file untouched and `doBump` checks the FILE.
#   * `bump --dry-run` with changes exits 1, which is what makes it a CI gate.
#   * `--with` alone is a FULL update: it carries no allow-list, so every
#     package moves and only the named one is additionally constrained.
#   * `--with acme/*:1.0.*` expands the pattern over the ROOT REQUIREMENTS.
#   * a temporary constraint outside the manifest's own is refused before any
#     repository is loaded, and the wildcard form of that message has no
#     "Run `composer require` instead" second line.
#   * `--patch-only` without a lock is refused; with one it ANDs `~X.Y.Z` into
#     whatever `--with` already said.
#   * `--bump-after-update=bogus` is treated as the default. Composer compares
#     against 'dev' and 'no-dev' and validates nothing else.
#
# What is compared, per row: the exit status, the versions the lock ends up
# holding, and the manifest's `require` / `require-dev` — the whole observable
# result of an update. For the `bump` rows, stdout byte for byte as well, since
# `bump`'s output is one of the byte-identical surfaces.
#
# What is NOT compared, and why: `update`'s own stdout. Composer narrates to
# stderr and ppkg narrates to stdout in its own frame; neither is a claim about
# what resolved. The messages that ARE claims — the temporary-constraint
# refusals — are pinned as rows of their own, by exit status, and verbatim by
# unit tests in src/resolve.zig.
#
# Offline: packagist is switched off and every dist is a zip this script builds
# under $work. The dists must not be `path` type — PoolBuilder deliberately
# UNLOCKS a locked package whose distType is `path` on a partial update
# (PoolBuilder.php:239), which would make every partial row move everything.
#
#   ./run.sh              compare, print a table, exit non-zero on an unrecorded difference
#   ./run.sh --record     the same, and rewrite RECORDED.txt
#
# Needs `composer` and `php`, and a ppkg binary: $PPKG, else ../../../zig-out/bin/ppkg.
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
unset COMPOSER_ROOT_VERSION COMPOSER_MINIMAL_CHANGES
mkdir -p "$COMPOSER_HOME" "$work/dists"

# One zip per declared version. The contents do not matter — nothing here runs
# an install — but the dist TYPE does.
php -r '
$dists = $argv[1];
$rows = [["lib","1.0.0"],["lib","1.0.1"],["lib","1.1.0"],["lib","1.2.3"],["lib","2.0.0"],
         ["dep","1.0.0"],["dep","1.0.5"],["dep","1.3.0"]];
foreach ($rows as [$n, $v]) {
    $zip = new ZipArchive();
    $zip->open("$dists/$n-$v.zip", ZipArchive::CREATE | ZipArchive::OVERWRITE);
    $zip->addFromString("composer.json", json_encode(["name" => "acme/$n", "version" => $v]));
    $zip->close();
}' "$work/dists" || { echo "could not build the dists" >&2; exit 2; }

# The two baselines every row starts from, built by REAL Composer so the lock a
# row reads was never written by the tool under test.
build_base() {
    local name="$1"; shift
    local dir="$work/base-$name"
    mkdir -p "$dir"
    sed "s#__DISTS__#$work/dists#g" "$here/fixture/composer.json" > "$dir/composer.json"
    ( cd "$dir" && composer update --no-install --no-progress -q "$@" >/dev/null 2>&1 ) || {
        echo "baseline $name failed" >&2; exit 2
    }
}
build_base latest
build_base floor --prefer-lowest

fails=0
rows=()
base=latest
stdout_too=0
edit=''
# Set before a row whose difference is DECLARED in docs/COMPOSER-PARITY.md: the
# row still prints what differs, and still fails if the difference CHANGES,
# because RECORDED.txt holds the text. It just does not count as unrecorded.
declared=0

# The observable result of a run: what the lock holds and what the manifest
# requires. Printed by php so the comparison is of VALUES and not of the key
# order or whitespace either tool happens to write.
state() {
    php -r '
$dir = $argv[1];
$out = [];
$lock = $dir . "/composer.lock";
if (is_file($lock)) {
    $j = json_decode(file_get_contents($lock), true);
    $v = [];
    foreach (array_merge($j["packages"] ?? [], $j["packages-dev"] ?? []) as $p) {
        $v[] = $p["name"] . "@" . $p["version"];
    }
    sort($v);
    $out[] = "lock: " . implode(" ", $v);
} else {
    $out[] = "lock: <absent>";
}
$j = json_decode(file_get_contents($dir . "/composer.json"), true);
$out[] = "require: " . json_encode($j["require"] ?? null);
$out[] = "require-dev: " . json_encode($j["require-dev"] ?? null);
echo implode("\n", $out), "\n";
' "$1"
}

# One case: both tools run it over a fresh copy of the baseline, and the exit
# status plus the resulting state must agree.
check() {
    local label="$1"; shift
    local mark='ok' co po ce pe sa sb
    local a="$work/run-c" b="$work/run-p"
    rm -rf "$a" "$b"
    cp -R "$work/base-$base" "$a"
    cp -R "$work/base-$base" "$b"
    if [ -n "$edit" ]; then
        php -r "$edit" "$a" || exit 2
        php -r "$edit" "$b" || exit 2
    fi
    edit=''

    co=$( cd "$a" && composer "$@" 2>/dev/null ); ce=$?
    po=$( cd "$b" && "$ppkg" "$@" 2>/dev/null ); pe=$?
    sa=$(state "$a"); sb=$(state "$b")

    local counts=$((1 - declared)) kind='DIFFERS'
    [ "$declared" = 1 ] && kind='DECLARED'
    if [ "$ce" != "$pe" ]; then
        mark="$kind: exit composer=$ce ppkg=$pe"; fails=$((fails + counts))
    elif [ "$sa" != "$sb" ]; then
        mark="$kind: result"; fails=$((fails + counts))
        printf '%s\n' "--- composer" "$sa" "--- ppkg" "$sb" >&2
    elif [ "$stdout_too" = 1 ] && [ "$co" != "$po" ]; then
        mark="$kind: stdout"; fails=$((fails + counts))
        printf '%s\n' "--- composer" "$co" "--- ppkg" "$po" >&2
    fi
    stdout_too=0
    declared=0
    rows+=("$(printf '%-56s %s' "$label" "$mark")")
    printf '%-56s %s\n' "$label" "$mark"
}

stale="\$d=\$argv[1];\$j=json_decode(file_get_contents(\"\$d/composer.json\"),true);\$j[\"require\"]=[\"acme/lib\"=>\"^1.1\",\"acme/dep\"=>\"^1.0\"];file_put_contents(\"\$d/composer.json\",json_encode(\$j,JSON_PRETTY_PRINT|JSON_UNESCAPED_SLASHES).\"\n\");"
as_project="\$d=\$argv[1];\$j=json_decode(file_get_contents(\"\$d/composer.json\"),true);\$j[\"type\"]=\"project\";file_put_contents(\"\$d/composer.json\",json_encode(\$j,JSON_PRETTY_PRINT|JSON_UNESCAPED_SLASHES).\"\n\");"
kinds="\$d=\$argv[1];\$j=json_decode(file_get_contents(\"\$d/composer.json\"),true);\$j[\"require\"]=[\"acme/lib\"=>\">=1.0 || ^2.0\",\"acme/dep\"=>\"~1.0.0\"];file_put_contents(\"\$d/composer.json\",json_encode(\$j,JSON_PRETTY_PRINT|JSON_UNESCAPED_SLASHES).\"\n\");"
no_lock="\$d=\$argv[1];unlink(\"\$d/composer.lock\");"
cfg_bump="\$d=\$argv[1];\$j=json_decode(file_get_contents(\"\$d/composer.json\"),true);\$j[\"config\"]=[\"bump-after-update\"=>true];file_put_contents(\"\$d/composer.json\",json_encode(\$j,JSON_PRETTY_PRINT|JSON_UNESCAPED_SLASHES).\"\n\");"
cfg_minimal="\$d=\$argv[1];\$j=json_decode(file_get_contents(\"\$d/composer.json\"),true);\$j[\"config\"]=[\"update-with-minimal-changes\"=>true];file_put_contents(\"\$d/composer.json\",json_encode(\$j,JSON_PRETTY_PRINT|JSON_UNESCAPED_SLASHES).\"\n\");"

echo "== --with: a constraint for one run, and the pattern form"
check "--with on a root require"            update --with acme/lib:1.1.* --no-install
check "--with a pattern over root requires" update --with 'acme/*:1.0.*' --no-install
check "--with on a transitive name"         update --with acme/dep:1.0.* --no-install
check "--with outside the manifest"         update --with acme/lib:^2.0 --no-install
check "--with a pattern, outside"           update --with 'acme/*:^2.0' --no-install
# Declared: this package answers a usage error with 2 where Symfony's thrown
# exception exits 1. The SENTENCE is identical — "Option acme/lib is missing a
# version constraint, use e.g. acme/lib:^1.0" — and that is what a reader needs.
declared=1
check "--with with no constraint"           update --with acme/lib --no-install
check "--with= spelling"                    update --with=acme/lib:1.1.* --no-install

echo
echo "== the vendor/name:constraint shorthand, which is --with plus an allow-list"
check "shorthand, colon"                    update acme/lib:1.1.* --no-install
check "shorthand, equals"                   update acme/lib=1.1.* --no-install
check "shorthand, space"                    update "acme/lib 1.1.*" --no-install

echo
echo "== --patch-only: ~X.Y.Z per non-dev locked package"
base=floor
check "--patch-only from a floor lock"      update --patch-only --no-install
check "--patch-only -W"                     update --patch-only -W --no-install
check "--patch-only with --with"            update --patch-only --with acme/lib:1.0.* --no-install
base=latest
check "--patch-only on the newest lock"     update --patch-only --no-install
edit="$no_lock"
check "--patch-only with no lock"           update --patch-only --no-install

echo
echo "== -m / --minimal-changes: a policy, so what cannot stay still still moves"
base=floor
edit="$stale"
check "-m after a manifest edit"            update -m --no-install
edit="$stale"
check "no -m after the same edit"           update --no-install
check "-m with a package argument"          update -m acme/lib --no-install
edit="$stale$cfg_minimal"
check "config.update-with-minimal-changes"  update --no-install
base=latest
check "-m on a fresh lock"                  update -m --no-install

echo
echo "== bump: the rewriter, byte for byte on stdout"
base=floor
edit="$stale"
check "bump on a stale lock"                bump --dry-run
base=latest
stdout_too=1
check "bump --dry-run"                      bump --dry-run
stdout_too=1
check "bump"                                bump
stdout_too=1
check "bump one package"                    bump acme/lib --dry-run
stdout_too=1
check "bump a filter carrying a constraint" bump acme/lib:^9.0 --dry-run
stdout_too=1
check "bump a filter matching nothing"      bump 'nope/*' --dry-run
stdout_too=1
check "bump -D"                             bump -D --dry-run
stdout_too=1
check "bump -R"                             bump -R --dry-run
stdout_too=1
edit="$as_project"
check "bump on a project (no warning)"      bump --dry-run
stdout_too=1
edit="$kinds"
check "bump keeps each constraint's kind"   bump --dry-run
stdout_too=1
edit="$no_lock"
check "bump with no lock"                   bump --dry-run

echo
echo "== --bump-after-update: bump over what the lock transaction moved"
base=floor
check "--bump-after-update"                 update --bump-after-update --no-install
check "--bump-after-update=dev"             update --bump-after-update=dev --no-install
check "--bump-after-update=no-dev"          update --bump-after-update=no-dev --no-install
check "--bump-after-update=all"             update --bump-after-update=all --no-install
check "--bump-after-update=bogus"           update --bump-after-update=bogus --no-install
check "--bump-after-update --dry-run"       update --bump-after-update --dry-run --no-install
check "--bump-after-update --lock"          update --bump-after-update --lock --no-install
check "--bump-after-update, partial"        update acme/lib --bump-after-update --no-install
edit="$cfg_bump"
check "config.bump-after-update"            update --no-install
base=latest
check "--bump-after-update, nothing moved"  update --bump-after-update --no-install

echo
echo "== -i / --interactive: refused where there is no terminal"
check "update -i"                           update -i --no-install

# Every row here asserts a RESULT rather than a transcript, so there is no
# empty-on-both case to subtract: `state` always prints three lines.
expected_empty=0

printf '\n'
out=$(printf '%s\n' "${rows[@]}")
if [ "$record" = 1 ]; then
    printf '%s\n' "$out" > "$here/RECORDED.txt"
    echo "recorded $(printf '%s\n' "${rows[@]}" | wc -l | tr -d ' ') rows"
fi

if [ -f "$here/RECORDED.txt" ]; then
    if diff -u "$here/RECORDED.txt" <(printf '%s\n' "$out") > "$work/d"; then
        echo "matches RECORDED.txt"
    else
        echo "DIFFERS FROM RECORDED.txt:"; cat "$work/d"; exit 1
    fi
fi

real=$((fails - expected_empty))
echo "rows=${#rows[@]} unrecorded-differences=$fails expected-empty=$expected_empty"
[ "$real" -le 0 ] || exit 1
exit 0
