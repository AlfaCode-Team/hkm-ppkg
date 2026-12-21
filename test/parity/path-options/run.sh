#!/usr/bin/env bash
#
# R1 side-by-side for `repositories[].options` on a `path` repository — the
# four keys `PathRepository` reads, and what each one changes.
#
# One fixture package, `lib/`, declaring NO version of its own, re-used under
# five option shapes. Each tool writes its OWN lock and then installs from it,
# because here the lock IS the claim: `options.versions` decides the locked
# version, `options.symlink` and `options.relative` ride into it as
# `transport-options` and decide the tree, and `options.reference` decides
# `dist.reference` — which is `sha1($json . serialize($this->options))`, so
# every option key is part of it whether the installer reads that key or not.
#
#   none       no `options` at all: Composer appends `relative` itself, and a
#              package with no version of its own is `dev-main`
#   versions   the shape the hkm kernel uses for `alfacode-team/http`
#   symlink    `symlink: false` — the tree is MIRRORED, not linked
#   reference  `reference: none` — `dist.reference` is PHP null
#   absolute   an absolute `url`, so `relative` defaults to false and the
#              symlink target is the absolute path rather than a `../` chain
#
# and two more that pin the OTHER source of a path package's version, the one
# that is not an option at all:
#
#   rootversion      the package is a directory of the project's own git
#                    repository, so its HEAD is the project's HEAD and
#                    `COMPOSER_ROOT_VERSION` names it — the monorepo shape
#   enclosing        no variable at all, and the project repository is on a
#                    branch that is not `main`: the package has no git of its
#                    own, so the name can only come from the repository it
#                    sits in
#   rootversion-sep  the same variable, but the package is its OWN git
#                    repository, so the HEADs differ and the variable is
#                    ignored. The negative control: without it, "reads
#                    COMPOSER_ROOT_VERSION" could mean "reads it always"
#
# No network: `path` repositories only, and packagist is switched off so a
# missing candidate cannot be quietly served from it.
#
#   ./run.sh              compare, print a table, exit non-zero on a difference
#   ./run.sh --record     the same, and rewrite RECORDED.txt
#
# Needs `composer` and `php` on PATH, and a ppkg binary: $PPKG, else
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
    printf '%-52s %s\n' "$1" "$2"
    rows+=("$(printf '%-52s %s' "$1" "$2")")
    case "$2" in ok*) ;; *) fails=$((fails + 1)) ;; esac
}

# The `options` object for each shape, and the url it goes with. `absolute`
# takes the staged copy's own path, which is why it is filled in per run.
options_for() {              # $1 = shape
    case "$1" in
        none)      echo 'null' ;;
        versions)  echo '{"versions":{"acme/lib":"1.0.1"}}' ;;
        symlink)   echo '{"symlink":false}' ;;
        reference) echo '{"reference":"none","versions":{"acme/lib":"2.0.0"}}' ;;
        absolute)  echo '{"versions":{"acme/lib":"1.0.1"}}' ;;
        rootversion) echo 'null' ;;
        enclosing)   echo 'null' ;;
        # `config` rather than the default `auto`: with its own git repository
        # this package WOULD get its HEAD as the reference, and the two staged
        # copies are two separate `git init`s, so that sha differs between the
        # tools for a reason that has nothing to do with what this row pins.
        rootversion-sep) echo '{"reference":"config"}' ;;
    esac
}

# `versions` pins a version, so those shapes can ask for it by number. The
# shapes with no pin get `*`: the package declares no version and there is no
# git here, which is exactly the case whose answer this pins.
constraint_for() {           # $1 = shape
    case "$1" in
        versions|absolute) echo '^1.0' ;;
        reference)         echo '^2.0' ;;
        *)                 echo '*' ;;
    esac
}

# Stage one shape for one tool into its own directory, so neither can read the
# other's lock or cache.
stage() {                    # $1 = shape, $2 = destination
    mkdir -p "$2"
    cp -R "$here/lib" "$2/lib"
    local url='lib' opts
    opts=$(options_for "$1")
    [ "$1" = absolute ] && url="$2/lib"
    php -r '
        $url = $argv[1];
        $opts = $argv[2] === "null" ? null : json_decode($argv[2], true);
        $repo = ["type" => "path", "url" => $url];
        if ($opts !== null) { $repo["options"] = $opts; }
        $root = [
            "name" => "acme/app",
            "require" => ["acme/lib" => $argv[3]],
            "repositories" => [$repo, ["packagist.org" => false]],
            // A path package with no version of its own is a DEV version, so
            // the default stable floor would reject it before either tool got
            // as far as the options.
            "minimum-stability" => "dev",
        ];
        file_put_contents($argv[4], json_encode($root, JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES) . "\n");
    ' "$url" "$opts" "$(constraint_for "$1")" "$2/composer.json"

    # The two git shapes. `COMPOSER_ROOT_VERSION` only reaches a path package
    # when `git rev-parse HEAD` answers the same commit in the package and in
    # the project, so the difference between these two is which repository the
    # package belongs to — nothing in composer.json.
    case "$1" in
        rootversion)
            gitinit "$2"
            ;;
        rootversion-sep)
            gitinit "$2"
            gitinit "$2/lib"     # its own repository, and so its own HEAD
            ;;
        enclosing)
            # No COMPOSER_ROOT_VERSION, and a branch that is not `main`: the
            # package has no git of its own, so whatever names it comes from
            # the repository it SITS IN.
            gitinit "$2" topic
            ;;
    esac
}

gitinit() {                  # $1 = directory, $2 = branch (default main)
    git -C "$1" init -q -b "${2:-main}"
    git -C "$1" add -A >/dev/null 2>&1
    git -C "$1" \
        -c user.email=parity@example.com -c user.name=parity \
        commit -qm init >/dev/null 2>&1
}

# What the lock says about the one package, reduced to the fields this pins.
lock_facts() {               # $1 = project dir
    php -r '
        $l = json_decode(file_get_contents($argv[1] . "/composer.lock"), true);
        $p = $l["packages"][0] ?? [];
        $dist = $p["dist"] ?? null;
        // Each tool stages into its own directory, so an absolute `url` names
        // a different path on each side without that being a difference.
        if (is_array($dist) && isset($dist["url"])) {
            $dist["url"] = str_replace([realpath($argv[1]), $argv[1]], "<project>", $dist["url"]);
        }
        echo json_encode([
            "version"           => $p["version"] ?? null,
            "dist"              => $dist,
            "transport-options" => $p["transport-options"] ?? null,
            "scripts"           => $p["scripts"] ?? null,
            "minimum-stability" => array_key_exists("minimum-stability", $p) ? $p["minimum-stability"] : "<absent>",
        ], JSON_UNESCAPED_SLASHES);
    ' "$1"
}

# How the package landed: a link and its stored target, or a real directory.
tree_facts() {               # $1 = project dir
    local p="$1/vendor/acme/lib"
    if [ -L "$p" ]; then
        # The target is printed with the project root masked out, so the
        # recorded transcript does not carry a temporary directory.
        local real; real=$(cd "$1" && pwd -P)
        echo "symlink -> $(readlink "$p" | sed -e "s#$real#<project>#" -e "s#$1#<project>#")"
    elif [ -d "$p" ]; then
        echo "directory ($(find "$p" -type f | wc -l | tr -d ' ') files)"
    else
        echo "ABSENT"
    fi
}

for shape in none versions symlink reference absolute rootversion rootversion-sep enclosing; do
    c="$work/$shape/composer"
    p="$work/$shape/ppkg"
    stage "$shape" "$c"
    stage "$shape" "$p"

    # Set for the two git shapes only: everywhere else an inherited value from
    # the surrounding shell would change what the package is called.
    rootver=
    case "$shape" in rootversion|rootversion-sep) rootver=1.4.0 ;; esac

    ( cd "$c" && COMPOSER_ROOT_VERSION="$rootver" composer update --no-interaction --no-progress --no-scripts >/dev/null 2>&1 )
    ( cd "$p" && COMPOSER_ROOT_VERSION="$rootver" "$ppkg" update --no-scripts >/dev/null 2>&1 )

    cf=$(lock_facts "$c"); pf=$(lock_facts "$p")
    if [ "$cf" = "$pf" ]; then
        check "$shape: lock" "ok  $cf"
    else
        check "$shape: lock" "DIFFERS"
        printf '  composer: %s\n  ppkg    : %s\n' "$cf" "$pf"
    fi

    ct=$(tree_facts "$c"); pt=$(tree_facts "$p")
    if [ "$ct" = "$pt" ]; then
        check "$shape: tree" "ok  $ct"
    else
        check "$shape: tree" "DIFFERS"
        printf '  composer: %s\n  ppkg    : %s\n' "$ct" "$pt"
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
