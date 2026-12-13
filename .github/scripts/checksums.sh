#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# checksums.sh DIST — write SHA256SUMS over every asset in DIST.
#
#   .github/scripts/checksums.sh dist
#
# Its own script, and not the tail of package.sh, because the release builds in
# two places: a Linux runner makes the archives and the .deb/.rpm/.msi/.exe, and
# a macOS runner makes the .pkg (pkgbuild has no cross-platform equivalent). The
# checksum file has to be written after BOTH, or it covers some of a release and
# silently not the rest — and both installers refuse an archive that is not in
# it, so a missing line is a download that cannot be verified.
#
# Idempotent: any existing SHA256SUMS is removed first, so re-running does not
# hash the previous one into the new one.
# ---------------------------------------------------------------------------
set -euo pipefail

DIST="${1:?usage: checksums.sh DIST}"
[ -d "$DIST" ] || { echo "::error::no such directory: $DIST" >&2; exit 1; }

cd "$DIST"
rm -f SHA256SUMS

shopt -s nullglob
assets=(*)
[ "${#assets[@]}" -gt 0 ] || { echo "::error::$DIST is empty — nothing to checksum" >&2; exit 1; }

if command -v sha256sum >/dev/null 2>&1; then
  sha256sum -- "${assets[@]}" > SHA256SUMS
else
  shasum -a 256 -- "${assets[@]}" > SHA256SUMS
fi

echo "SHA256SUMS: $(wc -l < SHA256SUMS | tr -d ' ') assets"
sed 's/^/  /' SHA256SUMS
