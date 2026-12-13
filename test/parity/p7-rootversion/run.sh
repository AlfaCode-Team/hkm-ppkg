#!/bin/sh
# R1 check for the root-version finding (src/compat.zig, rootVersionFindings).
#
# A project with no `version` takes its root version from the VCS. ppkg names a
# checkout `dev-<branch>`; Composer's VersionGuesser runs a branch-shape guess. The
# compat finding warns exactly where those two answers differ. This runs REAL
# composer and REAL ppkg over throwaway git checkouts, reads the root pretty_version
# each wrote into vendor/composer/installed.php, and asserts that "same" or "differs"
# matches the expectation written below. A scenario that changes answer fails the run.
#
# Needs composer, php, git. PPKG defaults to ../../../zig-out/bin/ppkg.
# Writes nothing into the repository.
set -u
here=$(cd "$(dirname "$0")" && pwd)
PPKG=${PPKG:-"$here/../../../zig-out/bin/ppkg"}
[ -x "$PPKG" ] || { echo "ppkg not built at $PPKG" >&2; exit 2; }
for t in composer php git; do command -v "$t" >/dev/null 2>&1 || { echo "$t not on PATH" >&2; exit 2; }; done

work=$(mktemp -d "${TMPDIR:-/tmp}/p7-rootversion.XXXXXX") || exit 2
trap 'rm -rf "$work"' EXIT
export COMPOSER_HOME="$work/home"
export GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@example.invalid
export GIT_COMMITTER_NAME=fixture GIT_COMMITTER_EMAIL=fixture@example.invalid
export GIT_CONFIG_NOSYSTEM=1 HOME="$work/home"
export COMPOSER_NO_INTERACTION=1

# The root pretty_version a tool wrote, from its installed.php.
root_pretty() {
    php -r '$d = require $argv[1]; echo $d["root"]["pretty_version"] ?? "(none)";' "$1/vendor/composer/installed.php" 2>/dev/null
}

# new_repo <dir>: a git repo on main with one commit and no version in composer.json.
#
# The identity is set PER REPOSITORY rather than taken from the machine: a fresh
# CI runner has no `user.email`, and `git commit` there fails with "Please tell
# me who you are" — a setup failure that reads as a parity failure. Setting it
# globally would edit the user's own git configuration, which a test must not do.
new_repo() {
    mkdir -p "$1" && cd "$1" || exit 2
    git init -q -b main
    git config user.name 'ppkg parity'
    git config user.email 'parity@example.invalid'
    printf '{"name":"acme/app","require":{}}\n' > composer.json
    git add composer.json && git commit -qm init
}

# scenario <name> <expected: same|differs> <setup-commands...>
fail=0
row() {
    name=$1; expect=$2; shift 2
    dir="$work/$name"
    new_repo "$dir"
    ( cd "$dir" && eval "$@" ) || { echo "$name: setup failed" >&2; fail=1; return; }

    # Both tools run INSIDE the checkout: the guess reads the git state there.
    # Each writes vendor/, so the tree is cleared between them.
    ( cd "$dir" && composer install --no-scripts --no-plugins --no-progress >"$work/composer-$name.log" 2>&1 ) || { echo "$name: composer install failed" >&2; fail=1; return; }
    cv=$(root_pretty "$dir")
    rm -rf "$dir/vendor" "$dir/composer.lock"
    ( cd "$dir" && "$PPKG" update --no-scripts >"$work/ppkg-$name.log" 2>&1 ) || { echo "$name: ppkg install failed (see $work/ppkg-$name.log)" >&2; fail=1; return; }
    pv=$(root_pretty "$dir")
    if [ "$cv" = "$pv" ]; then got=same; else got=differs; fi
    printf '%s\t%s\t%s\t%s\n' "$name" "composer=$cv" "ppkg=$pv" "$got"
    if [ "$got" != "$expect" ]; then
        echo "  MISMATCH: expected $expect" >&2
        fail=1
    fi
}

# Checkouts that Composer and ppkg name the same way: the finding must NOT fire.
row main-plain        same    "true"
row master-branch     same    "git checkout -q -b master"
row develop-branch    same    "git checkout -q -b develop"
row main-tag-at-head  same    "git tag v1.2.0"

# Checkouts where they differ: the finding MUST fire.
row feature-branch    differs "git checkout -q -b feature/x"
row numeric-branch    differs "git checkout -q -b 2.x"
row detached-no-tag   differs "git checkout -q --detach"
row detached-on-tag   differs "git tag v2.0.0 && git checkout -q --detach"

if [ "$fail" -ne 0 ]; then echo "root-version: MISMATCH" >&2; exit 1; fi
echo "root-version: every scenario answered as expected"
