#!/usr/bin/env bash
#
# R1 side-by-side for the version Composer gives a `path` package that declares
# NONE — `VersionGuesser`, which is a guess made from git and nothing else.
#
# One fixture package, `lib/`, with no `version` and no `options.versions`, put
# into nine git shapes. The answer is the LOCKED VERSION STRING, so a row that
# differs is a different composer.lock for identical inputs — the one class of
# difference that silently produces a different vendor tree.
#
#   on-branch                   on `master`                      -> dev-master
#   on-branch-tagged            on `master`, HEAD also tagged    -> dev-master
#                               (the tag does NOT win while a branch is checked
#                               out: this is the negative control for the four
#                               rows below it)
#   on-branch-slashed           on `feature/x`                   -> dev-feature/x
#                               (`basename` would say `dev-x`)
#   detached-tag-branch-here    DETACHED on a tag, `master` also on that commit
#   detached-tag-no-branch      DETACHED on a tag, no branch on it
#   detached-tag-annotated      DETACHED on an ANNOTATED tag whose object has
#                               been packed — the loose ref names the tag
#                               object, not the commit, so peeling it needs more
#                               than the ref files. This is the shape every
#                               submodule of the hkm kernel is in
#   detached-no-tag-branch      DETACHED, no tag, `master` on that commit
#                               -> dev-<sha>, NOT dev-master: Composer reads the
#                               current-branch marker, and a detached HEAD has
#                               none. It does not look for a branch that merely
#                               points at the same commit
#   detached-no-tag-no-branch   DETACHED, no tag, no branch       -> dev-<sha>
#   no-git                      no `.git` at all                  -> dev-main
#
# Both tools get a BYTE COPY of the same prepared repository, so a sha is the
# same on both sides and an equal answer is a real agreement. The sha is then
# masked in the table, because `git init` mints a new one on every run and
# RECORDED.txt has to be stable. Equality is tested BEFORE masking.
#
# No network: one `path` repository, packagist switched off.
#
#   ./run.sh              compare, print a table, exit non-zero on a difference
#   ./run.sh --record     the same, and rewrite RECORDED.txt
#
# Needs `composer`, `php` and `git` on PATH, and a ppkg binary: $PPKG, else
# ../../../zig-out/bin/ppkg.
set -uo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ppkg=${PPKG:-$here/../../../zig-out/bin/ppkg}
record=0
[ "${1:-}" = "--record" ] && record=1

for t in composer php git; do
    command -v "$t" >/dev/null || { echo "need $t on PATH" >&2; exit 2; }
done
[ -x "$ppkg" ] || { echo "no ppkg binary at $ppkg — run 'zig build' first, or set \$PPKG" >&2; exit 2; }

work=$(mktemp -d) || exit 2
trap 'rm -rf "$work"' EXIT

fails=0
rows=()
check() {                    # $1 = what, $2 = verdict
    printf '%-40s %s\n' "$1" "$2"
    rows+=("$(printf '%-40s %s' "$1" "$2")")
    case "$2" in ok*) ;; *) fails=$((fails + 1)) ;; esac
}

git_q() { git -c user.email=parity@example.com -c user.name=parity "$@" >/dev/null 2>&1; }

# Build the package repository for one shape, ONCE. Copied to both tools after.
prepare() {                  # $1 = shape, $2 = package dir
    cp -R "$here/lib/." "$2/"
    case "$1" in
        no-git) return ;;
    esac
    git_q -C "$2" init -q -b master
    git_q -C "$2" add -A
    git_q -C "$2" commit -qm init
    case "$1" in
        on-branch) ;;
        on-branch-tagged)
            git_q -C "$2" tag 0.1.4 ;;
        on-branch-slashed)
            git_q -C "$2" checkout -q -b feature/x ;;
        detached-tag-branch-here)
            git_q -C "$2" tag 0.1.4
            git_q -C "$2" checkout -q --detach 0.1.4 ;;
        detached-tag-no-branch)
            git_q -C "$2" tag 0.1.4
            git_q -C "$2" checkout -q --detach 0.1.4
            git_q -C "$2" branch -D master ;;
        detached-tag-annotated)
            git_q -C "$2" tag -a 0.1.4 -m release
            git_q -C "$2" checkout -q --detach 0.1.4
            # Pack the OBJECTS (so the tag object leaves the loose store) while
            # leaving refs loose: `refs/tags/0.1.4` then holds the tag object's
            # sha, which is not the commit, and no `^{}` peel line exists.
            git_q -C "$2" repack -ad ;;
        detached-no-tag-branch)
            git_q -C "$2" checkout -q --detach HEAD ;;
        detached-no-tag-no-branch)
            git_q -C "$2" checkout -q --detach HEAD
            git_q -C "$2" branch -D master ;;
    esac
}

stage() {                    # $1 = prepared package dir, $2 = destination
    mkdir -p "$2/lib"
    cp -R "$1/." "$2/lib/"
    php -r '
        $root = [
            "name" => "acme/app",
            "require" => ["acme/lib" => "*"],
            "repositories" => [
                ["type" => "path", "url" => "lib"],
                ["packagist.org" => false],
            ],
            // A path package with no version of its own is usually a DEV
            // version, so the default stable floor would reject it before
            // either tool got as far as the guess.
            "minimum-stability" => "dev",
        ];
        file_put_contents($argv[1], json_encode($root, JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES) . "\n");
    ' "$2/composer.json"
}

locked_version() {           # $1 = project dir
    php -r '
        $f = $argv[1] . "/composer.lock";
        if (!is_file($f)) { echo "(no lock)"; return; }
        $l = json_decode(file_get_contents($f), true);
        $p = $l["packages"][0] ?? [];
        echo $p["version"] ?? "(absent)";
    ' "$1"
}

# `git init` mints a new commit sha per run, so the recorded table cannot carry
# one. Masked only for DISPLAY — the comparison above uses the raw strings.
mask() { printf '%s' "$1" | sed -E 's/[0-9a-f]{40}/<sha>/'; }

for shape in on-branch on-branch-tagged on-branch-slashed \
             detached-tag-branch-here detached-tag-no-branch detached-tag-annotated \
             detached-no-tag-branch detached-no-tag-no-branch no-git; do
    pkg="$work/$shape/pkg"
    mkdir -p "$pkg"
    prepare "$shape" "$pkg"

    c="$work/$shape/composer"
    p="$work/$shape/ppkg"
    stage "$pkg" "$c"
    stage "$pkg" "$p"

    ( cd "$c" && composer update --no-install --no-interaction --no-progress --no-scripts >/dev/null 2>&1 )
    ( cd "$p" && "$ppkg" update --no-install --no-scripts >/dev/null 2>&1 )

    cv=$(locked_version "$c"); pv=$(locked_version "$p")
    if [ "$cv" = "$pv" ]; then
        check "$shape" "ok  $(mask "$cv")"
    else
        check "$shape" "DIFFERS"
        printf '  composer: %s\n  ppkg    : %s\n' "$(mask "$cv")" "$(mask "$pv")"
    fi
done

if [ "$record" = 1 ]; then
    printf '%s\n' "${rows[@]}" > "$here/RECORDED.txt"
    echo "recorded $here/RECORDED.txt"
elif [ -f "$here/RECORDED.txt" ]; then
    if ! printf '%s\n' "${rows[@]}" | diff -u "$here/RECORDED.txt" - ; then
        echo "output differs from RECORDED.txt" >&2
        fails=$((fails + 1))
    fi
fi

[ "$fails" = 0 ] || { echo "$fails difference(s)" >&2; exit 1; }
echo "no differences"
