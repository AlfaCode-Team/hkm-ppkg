#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# package.sh VERSION [OUT] — build every release archive, plus SHA256SUMS.
#
#   .github/scripts/package.sh 0.2.0          # → dist/
#
# The single source of truth for what a release contains. release.yml calls
# it; running it locally produces byte-for-byte the same file list, which is
# how a change to packaging is checked before it ships.
#
# Every target is CROSS-COMPILED from one machine — Zig needs no SDK, sysroot or
# runner per platform. Linux builds are static (musl), so one binary runs on
# every distribution regardless of its libc.
#
# Asset names carry NO version (`ppkg-linux-x86_64.tar.gz`) so that
#   https://github.com/<repo>/releases/latest/download/<asset>
# is a stable URL: install.sh / install.ps1 fetch it without asking the API
# which release is newest, and so without its rate limit. The version is on the
# folder inside the archive and in `ppkg --version`.
# ---------------------------------------------------------------------------
set -euo pipefail

VERSION="${1:?usage: package.sh VERSION [OUT]}"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="${2:-$ROOT/dist}"
case "$OUT" in /*) ;; *) OUT="$PWD/$OUT" ;; esac
TARGETS="$ROOT/.github/targets.txt"

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
rm -rf "$OUT"
mkdir -p "$OUT"
cd "$ROOT"

# Composer's ClassLoader.php and InstalledVersions.php are embedded in the
# binary (src/res/), and their MIT licence requires the notice to travel with
# every copy. It ships beside the binary as LICENSE-composer.
[ -f src/res/LICENSE ] || { echo "src/res/LICENSE is missing — refusing to ship Composer's code without it" >&2; exit 1; }

# ReleaseSafe keeps every bounds and overflow check — this binary unpacks
# archives from the internet. Stripped, because the debug info is most of an
# unstripped ELF (13 MB against 3) and a panic still prints its message.
grep -Ev '^[[:space:]]*(#|$)' "$TARGETS" | while read -r target name cpu; do
  echo "── $name ($target${cpu:+, cpu $cpu})"
  zig build -Dtarget="$target" ${cpu:+-Dcpu="$cpu"} -Doptimize=ReleaseSafe -Dstrip=true \
    -Dversion="$VERSION" -p "$STAGE/$name/out"

  case "$name" in
    windows-*) exe="ppkg.exe" ;;
    *)         exe="ppkg" ;;
  esac

  folder="ppkg-$VERSION-$name"
  dir="$STAGE/$name/$folder"
  mkdir -p "$dir"
  cp "$STAGE/$name/out/bin/$exe" "$dir/"
  cp LICENSE README.md CHANGELOG.md "$dir/"
  cp src/res/LICENSE "$dir/LICENSE-composer"

  # Authenticode BEFORE the archive, and before the installers that are built
  # from it: the .msi and the setup .exe each wrap this exact file, so signing
  # it here is what makes the binary a user ends up running a signed one. Signed
  # afterwards it would be signed in the archive and unsigned in both
  # installers. A no-op with a loud line when there are no credentials.
  case "$name" in
    windows-*) bash "$ROOT/.github/scripts/sign.sh" pe "$dir/$exe" ;;
  esac

  # zip for Windows, where Explorer opens it natively; tar.gz everywhere else,
  # because it keeps the executable bit a zip does not reliably carry.
  case "$name" in
    windows-*) (cd "$STAGE/$name" && zip -qr "$OUT/ppkg-$name.zip" "$folder") ;;
    *)         tar -C "$STAGE/$name" -czf "$OUT/ppkg-$name.tar.gz" "$folder" ;;
  esac
done

cp install.sh install.ps1 "$OUT/"

# ── the OS-native installers ────────────────────────────────────────────────
#
# .deb / .rpm / .msi / .exe, built from the archives just written — so the
# binary a .deb installs is byte-identical to the one in the tarball. The .pkg
# needs macOS and is built by the release's own macOS job.
#
# ON by default, because a release that quietly ships without installers is
# worse than one that fails to build. PPKG_SKIP_NATIVE=1 is the documented way
# out for a local run with none of the tools installed.
if [ "${PPKG_SKIP_NATIVE:-0}" = 1 ]; then
  echo
  echo "native installers: SKIPPED (PPKG_SKIP_NATIVE=1)"
else
  echo
  bash "$ROOT/.github/scripts/package-native.sh" "$VERSION" "$OUT" deb rpm msi exe

  # The installers, now that they exist. Signed AFTER they are built and before
  # the checksums below — the only window in which both are true.
  #
  # `${#a[@]}` on an empty array is 0 on bash 3.2 as well as 5; it is EXPANDING
  # an empty `"${a[@]}"` under `set -u` that 3.2 calls an unbound variable. So
  # the count is the guard, and nullglob makes the count honest when a format
  # was skipped.
  echo
  shopt -s nullglob
  win=( "$OUT"/ppkg-windows-*.msi "$OUT"/ppkg-windows-*-setup.exe )
  rpms=( "$OUT"/*.rpm )
  debs=( "$OUT"/*.deb )
  shopt -u nullglob
  [ "${#win[@]}"  -gt 0 ] && bash "$ROOT/.github/scripts/sign.sh" msi "${win[@]}"
  [ "${#rpms[@]}" -gt 0 ] && bash "$ROOT/.github/scripts/sign.sh" rpm "${rpms[@]}"
  [ "${#debs[@]}" -gt 0 ] && bash "$ROOT/.github/scripts/sign.sh" deb "${debs[@]}"
fi

# One checksum file covering every asset, installers included. Both install
# scripts refuse an archive that does not match it. Written LAST — and written
# again by the release after its macOS job adds the .pkg, which is why it is its
# own script rather than a few lines here.
bash "$ROOT/.github/scripts/checksums.sh" "$OUT" >/dev/null

# And a detached signature over it. LAST, because it covers the checksum file,
# which covers every asset — so a single `gpg --verify` settles the whole
# release. On the release path the macOS job adds a .pkg after this runs and
# `assemble` rewrites both files; here it completes a local build.
echo
bash "$ROOT/.github/scripts/sign.sh" checksums "$OUT/SHA256SUMS"

echo
echo "dist: $OUT"
ls -l "$OUT"
