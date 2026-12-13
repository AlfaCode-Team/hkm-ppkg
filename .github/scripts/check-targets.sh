#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# check-targets.sh — every asset the installers can ASK FOR must be one a
# release actually ships.
#
#   .github/scripts/check-targets.sh
#
# `install.sh` turns `uname -s`/`uname -m` into `ppkg-<os>-<arch>.tar.gz` and
# `install.ps1` turns `PROCESSOR_ARCHITECTURE` into `ppkg-windows-<arch>.zip`.
# `.github/targets.txt` says what is built. When the first list is wider than
# the second, that platform's user gets a 404 from the download step — not the
# clear "no ppkg build for …" the script prints for a platform it does not know,
# and not a build failure anyone here would see. `freebsd-aarch64` was in that
# state: derivable, never built.
#
# The same question is then asked of the NATIVE packages: a platform added to
# the target list that `package-native.sh` has no architecture mapping for ships
# a tarball and no `.deb`, which nobody notices because nothing fails.
#
# Every list is READ OUT OF the script that owns it rather than restated here,
# so this cannot drift from any of them. A platform deliberately not shipped
# belongs in the `die` arm of the installer's `case`, which is what makes it say
# so; a format deliberately not built for a platform is declared below.
# ---------------------------------------------------------------------------
set -euo pipefail

cd "$(dirname "$0")/../.."

fail() { echo "::error::$*" >&2; exit 1; }

[ -f install.sh ] || fail "install.sh is missing"
[ -f install.ps1 ] || fail "install.ps1 is missing"
[ -f .github/targets.txt ] || fail ".github/targets.txt is missing"

# The asset names a release ships, one per line.
shipped="$(grep -Ev '^[[:space:]]*(#|$)' .github/targets.txt | awk '{print $2}')"

# install.sh's pair guard: the `case "$OS-$ARCH"` arms, which is the list the
# script will actually accept. Read out of the script rather than restated, so
# the two cannot drift.
block="$(awk '/^case "\$OS-\$ARCH" in$/,/^esac$/' install.sh)"
[ -n "$block" ] || fail "install.sh has no 'case \"\$OS-\$ARCH\"' guard — a platform it cannot serve would 404 at the download step instead of being refused by name"
sh_pairs="$(printf '%s\n' "$block" \
  | sed -n 's/^[[:space:]]*\([a-z0-9_|-]*\))[[:space:]]*;;[[:space:]]*$/\1/p' \
  | tr '|' '\n' | grep -v '^\*$' | grep -v '^$' | sort -u)"
[ -n "$sh_pairs" ] || fail "could not read any platform out of install.sh's guard — has it changed shape?"

# install.ps1: the architectures its switch maps, always against `windows`.
ps_arches="$(sed -n "s/^[[:space:]]*'[A-Za-z0-9]*'[[:space:]]*{[[:space:]]*'\([a-z0-9_]*\)'.*/\1/p" install.ps1 | sort -u)"
[ -n "$ps_arches" ] || fail "could not read any arch out of install.ps1's switch — has it changed shape?"
ps_pairs="$(printf '%s\n' "$ps_arches" | sed 's/^/windows-/')"

claimed="$(printf '%s\n%s\n' "$sh_pairs" "$ps_pairs" | sort -u)"
built="$(printf '%s\n' "$shipped" | sort -u)"

# BOTH directions. An installer asking for an asset no release ships is a 404
# for that platform; a target built and shipped that no installer will ever ask
# for is a binary nobody can install with `curl | sh`, which is just as quiet.
missing="$(comm -23 <(printf '%s\n' "$claimed") <(printf '%s\n' "$built"))"
extra="$(comm -13 <(printf '%s\n' "$claimed") <(printf '%s\n' "$built"))"

bad=0
if [ -n "$missing" ]; then
  printf '%s\n' "$missing" | while read -r m; do
    echo "  the installers accept $m, which .github/targets.txt does not build" >&2
  done
  bad=1
fi
if [ -n "$extra" ]; then
  printf '%s\n' "$extra" | while read -r m; do
    echo "  .github/targets.txt builds $m, which neither installer will ever request" >&2
  done
  bad=1
fi
[ "$bad" = 0 ] || fail "install.sh / install.ps1 and .github/targets.txt disagree about which platforms exist"

# ── The native packages cover the same platforms ──────────────────────────
#
# `package-native.sh`'s loops are keyed by the SAME asset names, so each one can
# be compared against the target list directly. Read out of the script for the
# same reason as the installers' lists.
NATIVE=.github/scripts/package-native.sh
[ -f "$NATIVE" ] || fail "$NATIVE is missing"

# loop_platforms <line-match> — the first word of each "plat arch" pair in the
# `for pair in ...` line that matches. Empty when the line is not there, NOT a
# non-zero exit: under `set -e` a failing command substitution would end the
# script right here, with exit 1 and nothing said — which is the shape of
# failure this whole file exists to replace. The caller reports the miss.
loop_platforms() {
  grep -m1 -- "$1" "$NATIVE" 2>/dev/null \
    | grep -o '"[a-z0-9_-]* [a-z0-9_, +.-]*"' \
    | tr -d '"' | awk '{print $1}' | sort -u || true
}

deb_plats="$(loop_platforms 'for pair in "linux-x86_64 amd64"')"
rpm_plats="$(loop_platforms 'for pair in "linux-x86_64 x86_64"')"
exe_plats="$(loop_platforms 'for pair in "windows-x86_64 x64"')"
pkg_plats="$(loop_platforms 'for pair in "macos-x86_64 x86_64"')"

# Expected: every shipped platform of that OS. The ONE declared exception is the
# `.msi`, built for windows-x86_64 only — `wixl` targets x86 and x64 and has no
# ARM64 backend, so Windows-on-ARM is served by the NSIS `-setup.exe`. That is a
# gap in the tool, recorded in the README, not drift.
for spec in "deb linux $deb_plats" "rpm linux $rpm_plats" \
            "exe windows $exe_plats" "pkg macos $pkg_plats"; do
  fmt=${spec%% *}; rest=${spec#* }; os=${rest%% *}; got=${rest#* }
  [ -n "$got" ] || fail "could not read the $fmt loop out of $NATIVE — has it changed shape?"
  wantp="$(printf '%s\n' "$built" | grep "^$os-" | sort -u)"
  gotp="$(printf '%s\n' "$got" | tr ' ' '\n' | sort -u)"
  if [ "$wantp" != "$gotp" ]; then
    # Unquoted ON PURPOSE: both hold a NEWLINE-separated list, and the split
    # is what reflows it onto one line for the message. Quoting prints the
    # newlines and makes the two lists unreadable side by side.
    # shellcheck disable=SC2086
    echo "  the .$fmt is built for: $(printf '%s ' $gotp)" >&2
    # shellcheck disable=SC2086
    echo "  but a release ships $os binaries for: $(printf '%s ' $wantp)" >&2
    bad=1
  fi
done
[ "$bad" = 0 ] || fail ".github/targets.txt and package-native.sh disagree about which platforms get a native package"

echo "$(printf '%s\n' "$built" | wc -l | tr -d ' ') platforms, and the installers, the target list and the native packages name the same ones:"
printf '%s\n' "$built" | sed 's/^/  /'
echo "  (.msi: windows-x86_64 only — wixl has no ARM64 target; the .exe covers it)"
