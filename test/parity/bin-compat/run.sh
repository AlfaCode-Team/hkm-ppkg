#!/usr/bin/env bash
#
# R1 side-by-side for `vendor/bin`: the launcher files Composer's
# `BinaryInstaller` writes, and the `config.bin-compat` value that selects
# which shapes it writes.
#
# Two fixtures, both `path` repositories only, so no row needs the network:
#
#   shapes/  seven packages covering every launcher shape there is — a PHP file
#            with a `#!` line, a bare `<?php` with none, a `/bin/sh` script, a
#            `#!/usr/bin/env node` file that is nonetheless PHP, a nested
#            `Resources/bin/` path, a target that is itself a `.bat`, and a
#            declared bin path holding a `$`, which Composer refuses
#   skips/   two packages whose declared bin cannot be installed at all: one
#            missing, one that is a directory. Composer skips both and leaves
#            NO `vendor/bin` — the assertion is the absent directory
#
# Both tools install from ONE lock, written once by Composer and copied to
# each side. That is deliberate: this harness pins launcher bytes, and letting
# each tool write its own lock would let a lock difference show up here as a
# launcher difference. `composer-env/` is the harness that pins lock bytes.
#
# `bin-compat: full` is the branch Windows takes for `auto`, so running it on
# Unix is how the `.bat` bodies are reachable from a machine that cannot run
# them. It is NOT a claim about Windows: nothing here has been run there, and
# `ppkg compat` blocks on Windows for that reason.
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

for t in composer php; do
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

# Stage a fixture into $work/<mode>/<tool>, with the lock Composer wrote.
# `git` cannot carry an empty directory, so the two fixtures that ARE empty
# directories — a bin that is missing, and a bin that is a directory — are
# created here rather than committed.
stage() {                    # $1 = fixture, $2 = destination
    mkdir -p "$2"
    cp -R "$here/$1/." "$2/"
    [ -d "$2/pkgs/gone" ] && mkdir -p "$2/pkgs/gone/bin"
    [ -d "$2/pkgs/dir" ] && mkdir -p "$2/pkgs/dir/bin/adir"
    return 0
}

lock_for() {                 # $1 = fixture -> echoes a path to a composer.lock
    local s="$work/lock-$1"
    stage "$1" "$s"
    ( cd "$s" && composer update --no-install -q ) || { echo "composer update failed in $1" >&2; exit 2; }
    echo "$s/composer.lock"
}

shapes_lock=$(lock_for shapes)
skips_lock=$(lock_for skips)

# ── the four bin-compat values, over every launcher shape ─────────────────────
for mode in auto full proxy symlink; do
    for tool in composer ppkg; do
        d="$work/$mode/$tool"
        stage shapes "$d"
        cp "$shapes_lock" "$d/composer.lock"
        if [ "$tool" = composer ]; then
            ( cd "$d" && COMPOSER_BIN_COMPAT=$mode composer install -q ) \
                || { echo "composer install failed ($mode)" >&2; exit 2; }
        else
            ( cd "$d" && COMPOSER_BIN_COMPAT=$mode "$ppkg" install >/dev/null 2>&1 ) \
                || { echo "ppkg install failed ($mode)" >&2; exit 2; }
        fi
    done

    # `auto` on Unix writes only the Unix proxy, so the whole tree is
    # comparable. For the other three, compare vendor/bin: the rest of the
    # tree is what `auto` already pinned.
    if [ "$mode" = auto ]; then
        subject="the whole vendor tree"
        out=$(diff -r "$work/$mode/composer/vendor" "$work/$mode/ppkg/vendor" 2>&1)
    else
        subject="vendor/bin"
        out=$(diff -r "$work/$mode/composer/vendor/bin" "$work/$mode/ppkg/vendor/bin" 2>&1)
    fi
    if [ -z "$out" ]; then
        n=$(find "$work/$mode/ppkg/vendor/bin" -type f | wc -l | tr -d ' ')
        check "bin-compat: $mode — $subject" "ok ($n launcher files, identical)"
    else
        check "bin-compat: $mode — $subject" "DIFFERS"
        echo "$out" | sed 's/^/    /' >&2
    fi
done

# ── what each value actually produced, so an identical-but-empty tree cannot
#    pass every row above ───────────────────────────────────────────────────────
for mode in auto full proxy symlink; do
    for tool in composer ppkg; do
        eval "bats_$tool=\$(find \"$work/$mode/$tool/vendor/bin\" -name '*.bat' | wc -l | tr -d ' ')"
        eval "links_$tool=\$(find \"$work/$mode/$tool/vendor/bin\" -type l | wc -l | tr -d ' ')"
    done
    # shellcheck disable=SC2154
    if [ "$bats_composer" = "$bats_ppkg" ]; then
        check "  .bat files written under $mode" "ok ($bats_composer)"
    else
        check "  .bat files written under $mode" "DIFFERS: composer=$bats_composer ppkg=$bats_ppkg"
    fi
    # Composer 2.2 REMOVED the symlink behaviour; `symlink` now lands in the
    # same branch as `proxy`. A symlink appearing here would mean one of the
    # two tools still implements the old behaviour.
    if [ "$links_composer" = 0 ] && [ "$links_ppkg" = 0 ]; then
        check "  symlinks written under $mode" "ok (none, either tool)"
    else
        check "  symlinks written under $mode" "DIFFERS: composer=$links_composer ppkg=$links_ppkg"
    fi
done

# ── a declared bin path Composer refuses ─────────────────────────────────────
c=$(ls "$work/auto/composer/vendor/bin" | grep -c 'x.y' || true)
p=$(ls "$work/auto/ppkg/vendor/bin" | grep -c 'x.y' || true)
if [ "$c" = 0 ] && [ "$p" = 0 ]; then
    check "a bin path containing \$ gets no launcher" "ok (neither tool wrote one)"
else
    check "a bin path containing \$ gets no launcher" "DIFFERS: composer=$c ppkg=$p"
fi

# ── a package whose every bin is unusable leaves no vendor/bin ────────────────
for tool in composer ppkg; do
    d="$work/skips/$tool"
    stage skips "$d"
    cp "$skips_lock" "$d/composer.lock"
    if [ "$tool" = composer ]; then
        ( cd "$d" && composer install -q ) || { echo "composer install failed (skips)" >&2; exit 2; }
    else
        ( cd "$d" && "$ppkg" install >/dev/null 2>&1 ) || { echo "ppkg install failed (skips)" >&2; exit 2; }
    fi
done
cb=no; pb=no
[ -e "$work/skips/composer/vendor/bin" ] && cb=yes
[ -e "$work/skips/ppkg/vendor/bin" ] && pb=yes
if [ "$cb" = "$pb" ]; then
    check "a missing bin and a bin that is a directory" "ok (vendor/bin created: $cb)"
else
    check "a missing bin and a bin that is a directory" "DIFFERS: composer=$cb ppkg=$pb"
fi
out=$(diff -r "$work/skips/composer/vendor" "$work/skips/ppkg/vendor" 2>&1)
if [ -z "$out" ]; then
    check "  the rest of the skipped-bin tree" "ok (identical)"
else
    check "  the rest of the skipped-bin tree" "DIFFERS"
    echo "$out" | sed 's/^/    /' >&2
fi

# ── record / compare ─────────────────────────────────────────────────────────
recorded=$here/RECORDED.txt
if [ "$record" = 1 ]; then
    {
        echo "# Generated by run.sh --record. composer: $(composer --version 2>/dev/null | head -1)"
        echo "# ppkg: $("$ppkg" --version 2>/dev/null | head -1)"
        echo "#"
        echo "# Every row is both tools agreeing. There is no recorded divergence in"
        echo "# this harness: a launcher that differs from Composer's is a defect, not"
        echo "# a decision. NOT covered here: anything on Windows. The .bat bodies are"
        echo "# compared on Unix through the 'full' branch, which is the same code"
        echo "# Windows takes for 'auto', but no row has been produced by a Windows"
        echo "# binary and none of this has been executed there."
        echo
        printf '%s\n' "${rows[@]}"
    } > "$recorded"
    echo
    echo "recorded ${#rows[@]} rows in $recorded"
    exit 0
fi

echo
if [ ! -f "$recorded" ]; then
    echo "no RECORDED.txt — run './run.sh --record' once to create it" >&2
    exit 2
fi
if ! diff <(printf '%s\n' "${rows[@]}") <(grep -v '^#' "$recorded" | grep -v '^$') >/dev/null; then
    echo "the rows differ from RECORDED.txt:" >&2
    diff <(printf '%s\n' "${rows[@]}") <(grep -v '^#' "$recorded" | grep -v '^$') >&2
    exit 1
fi
if [ "$fails" -ne 0 ]; then
    echo "$fails row(s) differ between the two tools." >&2
    exit 1
fi
echo "OK: every launcher shape and every bin-compat value matches."
