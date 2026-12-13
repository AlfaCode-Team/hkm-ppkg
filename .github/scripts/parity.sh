#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# parity.sh [name...] — run the recorded side-by-sides in test/parity/.
#
#   .github/scripts/parity.sh              # every harness with a run.sh
#   .github/scripts/parity.sh plugins      # just one
#
# Each harness drives the REAL `composer` and the REAL `ppkg` over one fixture
# and exits non-zero on any difference that is not already recorded. They are
# NOT part of `zig build test`, because they need `composer` and `php` on PATH
# and, in two places, the network — so without this script a difference from
# Composer shows up in nobody's build.
#
# R7 — "no dependency on composer at build or run time" — is intact: `composer`
# is needed to VERIFY this package, never to build it or to run it. Nothing
# under src/ shells out to it, and the shipped binary does not know it exists.
#
# `$PPKG` selects the binary; it defaults to zig-out/bin/ppkg, so `zig build`
# then this script is enough from a checkout.
# ---------------------------------------------------------------------------
set -uo pipefail

cd "$(dirname "$0")/../.." || exit 1
root="$PWD"
export PPKG="${PPKG:-$root/zig-out/bin/ppkg}"

for tool in composer php python3; do
  command -v "$tool" >/dev/null || { echo "::error::need $tool on PATH" >&2; exit 2; }
done
[ -x "$PPKG" ] || { echo "::error::no ppkg binary at $PPKG — run 'zig build' first, or set \$PPKG" >&2; exit 2; }

echo "composer: $(composer --version 2>/dev/null)"
echo "php:      $(php -r 'echo PHP_VERSION;')"
echo "ppkg:     $("$PPKG" --version)"
echo

if [ "$#" -gt 0 ]; then
  names=("$@")
else
  names=()
  for d in test/parity/*/; do
    [ -x "${d}run.sh" ] && names+=("$(basename "$d")")
  done
fi

failed=()
for name in "${names[@]}"; do
  dir="$root/test/parity/$name"
  [ -x "$dir/run.sh" ] || { echo "::error::no runnable test/parity/$name/run.sh"; exit 2; }
  echo "::group::parity: $name"
  start=$(date +%s)
  # Each harness manages its own temp tree and its own servers; run it from its
  # own directory because several resolve the fixture relative to $0.
  ( cd "$dir" && ./run.sh )
  status=$?
  took=$(( $(date +%s) - start ))
  echo "::endgroup::"
  if [ "$status" -eq 0 ]; then
    printf '%-18s %4ds  ok\n' "$name" "$took"
  else
    printf '%-18s %4ds  FAILED (exit %d)\n' "$name" "$took" "$status"
    failed+=("$name")
  fi
done

echo
if [ "${#failed[@]}" -gt 0 ]; then
  for name in "${failed[@]}"; do
    echo "::error title=parity::test/parity/$name disagrees with Composer — read its table above, then \`cd test/parity/$name && ./run.sh\`"
  done
  exit 1
fi
echo "${#names[@]} recorded side-by-sides, every row as recorded."
