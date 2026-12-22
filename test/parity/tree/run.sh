#!/usr/bin/env bash
#
# R1 side-by-side for P3, "tree correctness": the four things that change the
# SHAPE of what an install leaves on disk, rather than which version it picks.
#
#   target-dir                  a package whose files go one level deeper than
#                               the directory named after it, and every path
#                               the metadata records for it
#   COMPOSER_MIRROR_PATH_REPOS  a path repository COPIED instead of symlinked,
#                               and `transport-options.symlink` overriding it
#   htaccess-protect            `Deny from all` in Composer's own three
#                               directories — not in vendor/, which is the
#                               common misreading of the name
#   notify-on-install           the POST the serving repository asked for
#   secure-svn-domains          a plaintext svn:// checkout refused, or allowed
#                               because the project named the host
#
# One repository, served by `php -S` with a router that logs POST bodies, and
# one path repository on disk. Packagist is switched off in the project, so
# every answer comes from a repository this script controls and nothing here
# needs the network.
#
# Both tools install from THE SAME LOCK — composer writes it once and it is
# copied to the other tree — so a difference in the comparison is the
# installer's and never the resolver's.
#
#   ./run.sh              compare, print a table, exit non-zero on a difference
#   ./run.sh --record     the same, and rewrite RECORDED.txt
#
# Needs `composer`, `php`, `python3` and `zip` on PATH, and a ppkg binary:
# $PPKG, else ../../../zig-out/bin/ppkg.
set -uo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ppkg=${PPKG:-$here/../../../zig-out/bin/ppkg}
record=0
[ "${1:-}" = "--record" ] && record=1

for tool in composer php python3 zip; do
    command -v "$tool" >/dev/null || { echo "need $tool on PATH" >&2; exit 2; }
done
[ -x "$ppkg" ] || { echo "no ppkg binary at $ppkg — run 'zig build' first, or set \$PPKG" >&2; exit 2; }

work=$(mktemp -d) || exit 2
set +m   # so the server's SIGTERM at exit is not announced
# `exec` below, so $! is php's own pid: killing the subshell instead leaves the
# server listening, and the NEXT run then talks to a server whose document root
# has been deleted and reads every 404 as an authoritative "no such package".
trap 'kill ${pid_s:-0} 2>/dev/null; wait 2>/dev/null; rm -rf "$work"' EXIT

fails=0
rows=()
check() {                    # $1 = what, $2 = composer's answer, $3 = ppkg's
    local mark='ok'
    if [ "$2" != "$3" ]; then mark="DIFFERS: composer=$2 ppkg=$3"; fails=$((fails + 1)); fi
    printf '%-56s %s\n' "$1" "$mark"
    rows+=("$(printf '%-56s %s' "$1" "$mark")")
}
note() {                     # a recorded value that is the same for both
    printf '%-56s %s\n' "$1" "$2"
    rows+=("$(printf '%-56s %s' "$1" "$2")")
}
# Both tools must agree AND the answer must be the one recorded, so a row
# cannot pass because the two of them failed in the same way.
# $1 = what, $2 = expected, $3 = composer's, $4 = ppkg's.
expect_both() {
    local mark="ok ($2)"
    if [ "$3" != "$2" ] || [ "$4" != "$2" ]; then
        mark="DIFFERS: expected '$2', composer='$3' ppkg='$4'"
        fails=$((fails + 1))
    fi
    printf '%-56s %s\n' "$1" "$mark"
    rows+=("$(printf '%-56s %s' "$1" "$mark")")
}
# A recorded DIVERGENCE: the two tools differ, deliberately, and the row fails
# if either side stops being what was recorded — so a divergence cannot quietly
# become a different one. $1 = what, $2/$3 = recorded, $4/$5 = actual.
#
# No caller since 0.4.0, when the symlink trailing slash became an agreement:
# kept because it is how this fixture records the next one, and because a row
# that turns into a divergence should be written this way rather than relaxed.
expect_pair() {
    local mark="composer=$4 ppkg=$5 (recorded divergence)"
    if [ "$2" != "$4" ] || [ "$3" != "$5" ]; then
        mark="CHANGED: recorded composer=$2 ppkg=$3, got composer=$4 ppkg=$5"
        fails=$((fails + 1))
    fi
    printf '%-56s %s\n' "$1" "$mark"
    rows+=("$(printf '%-56s %s' "$1" "$mark")")
}

# ── the served repository ─────────────────────────────────────────────────────
# The dists are built here rather than committed: a zip in the repository would
# be an opaque binary whose shasum has to be kept in step with its contents by
# hand, and `packages.json` carries that shasum.
#
# Both packages are given the SAME dist reference on purpose. That is what a
# hand-written `package` repository, an `artifact` repository and an svn
# revision all produce, and it is what caught a cache keyed on the reference
# alone serving one package's archive for the other. Keep it identical.
mkdir -p "$work/satis/dist/acme"
cp "$here/satis/router.php" "$work/satis/"
for pkg in acme-legacy acme-plain; do
    name=${pkg#acme-}
    ( cd "$here/packages/$pkg" && zip -qr "$work/satis/dist/acme/$name-1.0.0.zip" . )
done

python3 - "$here" "$work" <<'PY'
import hashlib, json, sys
here, work = sys.argv[1], sys.argv[2]
packages = {}
for folder, dist in (("acme-legacy", "legacy-1.0.0.zip"), ("acme-plain", "plain-1.0.0.zip")):
    meta = json.load(open(f"{here}/packages/{folder}/composer.json"))
    digest = hashlib.sha1(open(f"{work}/satis/dist/acme/{dist}", "rb").read()).hexdigest()
    meta["dist"] = {
        "type": "zip",
        "url": f"http://127.0.0.1:8095/dist/acme/{dist}",
        "reference": meta["version"].replace(".", ""),
        "shasum": digest,
    }
    packages[meta["name"]] = {meta["version"]: meta}
json.dump(
    {"_fixture": "hkm-ppkg/parity/tree",
     "notify-batch": "http://127.0.0.1:8095/downloads/", "packages": packages},
    open(f"{work}/satis/packages.json", "w"),
    indent=2,
)
PY

# NOTIFY_LOG belongs to the SERVER's environment, not the client's: the router
# runs inside `php -S`, so exporting it around the composer call logs nothing
# and the comparison then passes on two empty files.
( cd "$work/satis" && NOTIFY_LOG="$work/notify.log" exec php -S 127.0.0.1:8095 router.php \
    >/dev/null 2>"$work/access.log" ) & pid_s=$!

# Wait for OUR fixture, not merely for something on the port, and key the
# check on a marker only this fixture serves. A stray `php -S` from an earlier
# run holds the port, answers every request, and answers from a document root
# that is not this one — which cost an hour of this file's authoring, because
# the two tools then agreed with each other about the wrong fixture.
ready=0
for _ in $(seq 1 50); do
    case "$(curl -fsS http://127.0.0.1:8095/packages.json 2>/dev/null)" in
        *hkm-ppkg/parity/tree*) ready=1; break ;;
    esac
    sleep 0.1
done
if [ "$ready" != 1 ]; then
    echo "port 8095 is not serving this fixture — something else is listening on it" >&2
    echo "(lsof -ti :8095 names it; a leftover 'php -S' from an interrupted run is the usual cause)" >&2
    exit 2
fi

# ── the two project trees ─────────────────────────────────────────────────────
# `empty/` cannot be committed (git stores no empty directory) and the mirror
# is supposed to keep one, so it is created here. `.gitattributes` is likewise
# copied in from `gitattributes.in` rather than committed under its real name.
prepare() {                  # $1 = the tool's directory
    local dir=$work/$1
    mkdir -p "$dir/proj" "$dir/home/cache"
    cp -R "$here/pathlib" "$dir/pathlib"
    mv "$dir/pathlib/gitattributes.in" "$dir/pathlib/.gitattributes"
    mkdir -p "$dir/pathlib/empty"
    chmod 755 "$dir/pathlib/bin/tool"
    cp "$here/proj/composer.json" "$dir/proj/"
}

# Composer's cache-dir and data-dir both derive from COMPOSER_HOME, so pointing
# that at one directory per tool puts all three of the htaccess-protected
# directories inside it. ppkg reads COMPOSER_HOME for the home and
# HKM_PKG_CACHE for the cache, which is why the cache is named twice.
run_composer() {             # the rest of the arguments are the composer command
    ( cd "$work/composer/proj" && \
      COMPOSER_HOME="$work/composer/home" \
      COMPOSER_CACHE_DIR="$work/composer/home/cache" \
      "$@" )
}
run_ppkg() {
    ( cd "$work/ppkg/proj" && \
      COMPOSER_HOME="$work/ppkg/home" \
      HKM_PKG_CACHE="$work/ppkg/home/cache" \
      "$@" )
}

prepare composer
prepare ppkg

# One lock, written by composer, installed by both.
run_composer composer update --no-install --no-audit -q || { echo "composer update failed" >&2; exit 2; }
cp "$work/composer/proj/composer.lock" "$work/ppkg/proj/composer.lock"

note "the lock's target-dir for acme/legacy" \
    "$(python3 -c 'import json,sys;print([p.get("target-dir") for p in json.load(open(sys.argv[1]))["packages"] if p["name"]=="acme/legacy"][0])' "$work/composer/proj/composer.lock")"

# ── 1. install, default strategy (a symlinked path repository) ────────────────
# One tool at a time, with the notification log moved aside in between, so a
# POST can be attributed to the tool that made it.
: > "$work/notify.log"
run_composer composer install -q || { echo "composer install failed" >&2; exit 2; }
mv "$work/notify.log" "$work/composer-notify.txt"

: > "$work/notify.log"
run_ppkg "$ppkg" install >"$work/ppkg-install.log" 2>&1 || {
    echo "ppkg install failed; see below" >&2; cat "$work/ppkg-install.log" >&2; exit 2;
}
mv "$work/notify.log" "$work/ppkg-notify.txt"

# `diff -r` follows a symlink, so this compares the CONTENT of the two trees
# including the path repository. The link itself is compared below, on the
# string, which is the part `diff -r` cannot see.
diff_out=$(diff -r "$work/composer/proj/vendor" "$work/ppkg/proj/vendor" 2>&1)
if [ -n "$diff_out" ]; then
    echo "$diff_out" > "$work/vendor.diff"
fi
check "diff -r of the two vendor trees" "" "$diff_out"

# The two paths target-dir decides, read out of each tool's own metadata.
install_path() {             # $1 = tool, $2 = package
    python3 -c 'import json,sys
d = json.load(open(sys.argv[1]))
print([p.get("install-path") for p in d["packages"] if p["name"] == sys.argv[2]][0])' \
        "$work/$1/proj/vendor/composer/installed.json" "$2"
}
check "installed.json install-path, acme/legacy" \
    "$(install_path composer acme/legacy)" "$(install_path ppkg acme/legacy)"

on_disk() {                  # $1 = tool
    ( cd "$work/$1/proj" && ls vendor/acme/legacy/Acme/Legacy/Thing.php 2>/dev/null || echo MISSING )
}
check "the package's own file, on disk" "$(on_disk composer)" "$(on_disk ppkg)"

# A binary of a target-dir package: the launcher has to point INTO the target
# directory, which is the one place the two paths must not be mixed up.
launcher_target() {          # $1 = tool
    grep -o "legacy/Acme/Legacy/bin/legacy" "$work/$1/proj/vendor/bin/legacy" | head -1
}
check "vendor/bin/legacy points into the target dir" \
    "$(launcher_target composer)" "$(launcher_target ppkg)"

# psr-0 for a target-dir package is resolved against the directory NAMED after
# the package, one level ABOVE where the files are. Getting this backwards
# installs a package nothing can load.
psr0_root() {                # $1 = tool
    grep -o "/acme/legacy[^']*" "$work/$1/proj/vendor/composer/autoload_namespaces.php" | head -1
}
check "autoload_namespaces.php psr-0 root" "$(psr0_root composer)" "$(psr0_root ppkg)"

# ── 2. the notification POST ─────────────────────────────────────────────────
composer_notify=$(cat "$work/composer-notify.txt" 2>/dev/null)
ppkg_notify=$(cat "$work/ppkg-notify.txt" 2>/dev/null)
check "notify-on-install: the POST body" "$composer_notify" "$ppkg_notify"
# An empty log on BOTH sides would make the row above pass while proving
# nothing, which is exactly what happened when NOTIFY_LOG was exported into the
# wrong process.
if [ -z "$composer_notify" ]; then
    echo "composer sent no notification — the fixture is not exercising notify-on-install" >&2
    fails=$((fails + 1))
fi

# ── 3. htaccess-protect ──────────────────────────────────────────────────────
protected() {                # $1 = tool
    ( cd "$work/$1/home" && find . -name .htaccess | sort | tr '\n' ' ' )
}
check "htaccess-protect: which directories got one" "$(protected composer)" "$(protected ppkg)"
check "htaccess-protect: the file's bytes" \
    "$(cksum < "$work/composer/home/.htaccess" 2>/dev/null)" \
    "$(cksum < "$work/ppkg/home/.htaccess" 2>/dev/null)"

# Off is off: nothing is written, and nothing creates the directory either.
rm -rf "$work/off"
mkdir -p "$work/off/composer" "$work/off/ppkg"
( cd "$work/composer/proj" && COMPOSER_HOME="$work/off/composer/home" COMPOSER_CACHE_DIR="$work/off/composer/home/cache" \
    COMPOSER_HTACCESS_PROTECT=0 composer config --list -g >/dev/null 2>&1 )
( cd "$work/ppkg/proj" && COMPOSER_HOME="$work/off/ppkg/home" HKM_PKG_CACHE="$work/off/ppkg/home/cache" \
    COMPOSER_HTACCESS_PROTECT=0 "$ppkg" install >/dev/null 2>&1 )
check "COMPOSER_HTACCESS_PROTECT=0 writes nothing" \
    "$(find "$work/off/composer" -name .htaccess | wc -l | tr -d ' ')" \
    "$(find "$work/off/ppkg" -name .htaccess | wc -l | tr -d ' ')"

# ── 4. the path repository: link, or copy ────────────────────────────────────
link_target() {              # $1 = tool
    readlink "$work/$1/proj/vendor/acme/pathlib" 2>/dev/null || echo "(not a symlink)"
}
# Composer symlinks with a TRAILING SLASH — `symlink($shortestPath.'/', $path)`
# in `PathDownloader::install`. This package did not until 0.4.0, and the row
# was a recorded divergence; it is an agreement now. The string is still pinned
# rather than merely compared, because `diff -r` cannot see a link's own text
# and the next row — which resolves both links — passes either way.
expect_both "path repo symlink target" "../../../pathlib/" \
    "$(link_target composer)" "$(link_target ppkg)"
check "the symlink resolves to the same package" \
    "$(cd "$work/composer/proj/vendor/acme/pathlib" && pwd -P | sed "s|$work/composer||")" \
    "$(cd "$work/ppkg/proj/vendor/acme/pathlib" && pwd -P | sed "s|$work/ppkg||")"

# COMPOSER_MIRROR_PATH_REPOS turns the link into a copy. The variable is read
# with PHP's `(bool)` cast, so the literal word `false` MIRRORS — which is why
# each value is a row of its own rather than an assumption.
for value in 1 0 false; do
    for who in composer ppkg; do
        rm -rf "$work/$who/proj/vendor/acme/pathlib"
    done
    ( cd "$work/composer/proj" && COMPOSER_HOME="$work/composer/home" COMPOSER_CACHE_DIR="$work/composer/home/cache" \
        COMPOSER_MIRROR_PATH_REPOS="$value" composer install -q >/dev/null 2>&1 )
    ( cd "$work/ppkg/proj" && COMPOSER_HOME="$work/ppkg/home" HKM_PKG_CACHE="$work/ppkg/home/cache" \
        COMPOSER_MIRROR_PATH_REPOS="$value" "$ppkg" install --force >/dev/null 2>&1 )
    shape() {                # $1 = tool
        if [ -L "$work/$1/proj/vendor/acme/pathlib" ]; then echo symlink; else echo copy; fi
    }
    check "COMPOSER_MIRROR_PATH_REPOS='$value' -> link or copy" "$(shape composer)" "$(shape ppkg)"
done

# The copy is not `cp -r`: VCS directories and `.gitattributes` export-ignore
# rules are applied, and an empty directory survives.
contents() {                 # $1 = tool
    ( cd "$work/$1/proj/vendor/acme/pathlib" && find . | sort | tr '\n' ' ' )
}
check "the mirrored tree's contents" "$(contents composer)" "$(contents ppkg)"
check "the mirrored tool stays executable" \
    "$([ -x "$work/composer/proj/vendor/acme/pathlib/bin/tool" ] && echo yes || echo no)" \
    "$([ -x "$work/ppkg/proj/vendor/acme/pathlib/bin/tool" ] && echo yes || echo no)"

# `transport-options.symlink: true` beats the variable — it rides in the lock,
# so this variant needs its own update.
python3 - "$work" <<'PY'
import json, sys
work = sys.argv[1]
for who in ("composer", "ppkg"):
    path = f"{work}/{who}/proj/composer.json"
    d = json.load(open(path))
    for repo in d["repositories"]:
        if repo.get("type") == "path":
            repo["options"] = {"symlink": True}
    json.dump(d, open(path, "w"), indent=4)
PY
run_composer composer update --no-audit -q >/dev/null 2>&1
cp "$work/composer/proj/composer.lock" "$work/ppkg/proj/composer.lock"
for who in composer ppkg; do rm -rf "$work/$who/proj/vendor/acme/pathlib"; done
( cd "$work/composer/proj" && COMPOSER_HOME="$work/composer/home" COMPOSER_CACHE_DIR="$work/composer/home/cache" \
    COMPOSER_MIRROR_PATH_REPOS=1 composer install -q >/dev/null 2>&1 )
( cd "$work/ppkg/proj" && COMPOSER_HOME="$work/ppkg/home" HKM_PKG_CACHE="$work/ppkg/home/cache" \
    COMPOSER_MIRROR_PATH_REPOS=1 "$ppkg" install --force >/dev/null 2>&1 )
check "options.symlink:true beats the variable" \
    "$([ -L "$work/composer/proj/vendor/acme/pathlib" ] && echo symlink || echo copy)" \
    "$([ -L "$work/ppkg/proj/vendor/acme/pathlib" ] && echo symlink || echo copy)"

# ── 5. secure-svn-domains ────────────────────────────────────────────────
# A plaintext `svn://` checkout is code from an origin nothing authenticated,
# and `secure-http` (on by default) refuses it unless the project names the
# host in `secure-svn-domains` (empty by default). Composer checks per svn
# COMMAND — `Util\Svn::execute` — so the check also covers an install from a
# lock, which never reads the repository list. That is the case this pins: a
# hand-written lock with an svn source and no dist.
#
# Neither side reaches the network. The refusal happens before `svn` is
# spawned, and with the host allowed the .test name fails to resolve at once.
# The observable is therefore whether the tool's own configuration stopped it,
# which each of them says by naming the key.
svn_case() {                 # $1 = tool, $2 = allow|refuse
    local dir=$work/svn/$1-$2
    mkdir -p "$dir"
    python3 - "$dir" "$2" <<'SVNPY'
import json, sys
dir, mode = sys.argv[1], sys.argv[2]
root = {"name": "acme/svn-case", "require": {"acme/svnpkg": "1.0.0"}}
if mode == "allow":
    root["config"] = {"secure-svn-domains": ["svn.invalid.test"]}
json.dump(root, open(f"{dir}/composer.json", "w"), indent=4)
json.dump({
    "_readme": ["fixture"],
    "content-hash": "0" * 32,
    "packages": [{
        "name": "acme/svnpkg", "version": "1.0.0", "type": "library",
        "source": {"type": "svn", "url": "svn://svn.invalid.test/repo",
                   "reference": "/trunk/@12"},
    }],
    "packages-dev": [], "aliases": [], "minimum-stability": "stable",
    "stability-flags": {}, "prefer-stable": False, "prefer-lowest": False,
    "platform": {}, "platform-dev": {}, "plugin-api-version": "2.6.0",
}, open(f"{dir}/composer.lock", "w"), indent=4)
SVNPY
    local out
    if [ "$1" = composer ]; then
        out=$( cd "$dir" && COMPOSER_HOME="$work/svn/home" composer install 2>&1 )
    else
        out=$( cd "$dir" && COMPOSER_HOME="$work/svn/home" HKM_PKG_CACHE="$work/svn/cache" \
               "$ppkg" install 2>&1 )
    fi
    case "$out" in
        *secure-svn-domains*) echo "refused by config" ;;
        *)
            # The classification turns on one marker, so "attempted the
            # connection" is also what a tool that fell over EARLIER looks
            # like. On 2026-12-13 this row failed on both CI runners and
            # passed on two local machines, and the table could not say why
            # because the output was discarded. Print it to stderr — the
            # comparison reads stdout, so this changes no verdict.
            printf '      [%s %s] no secure-svn-domains marker; it said:\n' "$1" "$2" >&2
            printf '%s\n' "$out" | sed -e 's/^/        | /' -e '12,$d' >&2
            echo "attempted the connection"
            ;;
    esac
}
# Composer checks for the svn BINARY before it checks the config: with no `svn`
# on PATH it stops in SvnDownloader.php line 38 — "svn was not found in your
# PATH, skipping source download" — and never reaches `secure-svn-domains`.
# ppkg refuses from config either way, so without svn the two rows compare a
# tool that answered against one that never looked. Measured 2026-12-13: both
# CI runners ship no svn and both rows failed there while passing on two
# developer machines. Skipped LOUDLY rather than silently, so a green run that
# dropped this coverage still says so.
if command -v svn >/dev/null 2>&1; then
    expect_both "svn:// with the host unlisted" "refused by config" \
        "$(svn_case composer refuse)" "$(svn_case ppkg refuse)"
    expect_both "svn:// with the host in secure-svn-domains" "attempted the connection" \
        "$(svn_case composer allow)" "$(svn_case ppkg allow)"
else
    note "svn:// with the host unlisted" "skipped: no svn on PATH, so composer stops before its config check"
    note "svn:// with the host in secure-svn-domains" "skipped: no svn on PATH"
fi

cd "$here" || exit 2
if [ "$record" = 1 ]; then
    {
        echo "Recorded side-by-side: composer $(composer --version 2>/dev/null | awk '{print $3}') vs ppkg, $(date +%F)."
        echo "Regenerate with ./run.sh --record."
        echo
        for r in "${rows[@]}"; do echo "$r" | sed -E 's/ +$//'; done
        echo
        echo "The notification POST, verbatim, as both tools sent it to the fixture:"
        sed 's/^/    /' "$work/composer-notify.txt" 2>/dev/null
        cat <<'NOTE'

What this fixture pins, and the one divergence.

`target-dir` is spelled TWICE and the two spellings differ on purpose, which is
the whole trap: `installed.json` records the path the files are AT
(`../acme/legacy/Acme/Legacy`), and the autoload roots are resolved against the
directory NAMED after the package (`vendor/acme/legacy`), because
`AutoloadGenerator::parseAutoloadsType` strips the target dir before it reads a
psr-0 root. The binary's launcher uses the first and `autoload_namespaces.php`
the second; both are rows above.

NOT covered: a `files`, `classmap` or `exclude-from-classmap` entry on a
target-dir package. Composer prepends the target dir to such a path when
`<base>/<path>` is unreadable, and this package does not — `ppkg autoload` run
on its own does not strip the target dir either, because the strip lives in the
installer rather than in the autoload planner.

The two packages served here deliberately declare the SAME dist reference.
That is what a `package` repository, an `artifact` repository and an svn
revision all produce, and it is what caught a dist cache keyed on the reference
alone handing one package's archive to the other. Keep it identical.

The symlink a path repository gets carries a trailing slash
(`symlink($shortestPath.'/', $path)`). This was a recorded divergence until
0.4.0 — composer's link had the slash and this package's did not — and both
resolve to the same directory either way, so only the pinned string says which
is true. It is an agreement now; the pin stays.
NOTE
    } > RECORDED.txt
    echo "RECORDED.txt rewritten."
fi

if [ "$fails" -gt 0 ]; then
    [ -f "$work/vendor.diff" ] && { echo; echo "diff -r of the two vendor trees:"; cat "$work/vendor.diff"; }
    echo "FAIL: $fails difference(s)." >&2
    exit 1
fi
echo "OK: every shape matches."
