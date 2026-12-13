#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# inspect-packages.sh VERSION DIST [format...] — assert what the packages hold.
#
#   .github/scripts/inspect-packages.sh 0.1.0 dist            # every format
#   .github/scripts/inspect-packages.sh 0.1.0 dist deb rpm    # just those
#
# The format list matters because the release builds in two places. On a macOS
# runner only the .pkg has been built, and a missing .deb there is a job that
# was not asked to make one — not a defect. Naming the formats is how the two
# are told apart; the `.exe` check needs nothing but `file`, which exists
# everywhere, so a tool probe alone cannot make that distinction.
#
# Building a package and reading its metadata are different claims, and every
# defect in this packaging was found by the second: an rpm that installed to
# /opt/homebrew/bin because %_bindir is inherited; an rpm header carrying the
# build machine's hostname; a .deb whose files would have been owned by uid 501.
# `dpkg-deb --build` reported success for all of them.
#
# So: each assertion below is a `<tool> --query` on the finished file. Skips a
# format whose tool is absent, and says which — a silent skip is a green run
# that checked nothing.
# ---------------------------------------------------------------------------
set -uo pipefail

VERSION="${1:?usage: inspect-packages.sh VERSION DIST [format...]}"
DIST="${2:?usage: inspect-packages.sh VERSION DIST [format...]}"
case "$DIST" in /*) ;; *) DIST="$PWD/$DIST" ;; esac
shift 2
FORMATS="$*"
# `~` through a VARIABLE, never written literally in the replacement. Bash 5.2+
# tilde-expands the replacement of `${v/pat/repl}`, so a literal `${VERSION/-/~}`
# yields `0.2.0/home/runnerci.1` and dpkg rejects it — measured on bash 5.3 and
# on both CI runners, while bash 3.2 (stock macOS) got it right, so it passed
# every local run. Quoting it as `"~"` is NOT the fix: 3.2 then embeds the quote
# characters themselves. A parameter expansion's result is never tilde-expanded.
tilde='~'
PKGVER="${VERSION/-/$tilde}"

# want <format> — named on the command line, or nothing was named at all.
want() {
  [ -z "$FORMATS" ] && return 0
  case " $FORMATS " in *" $1 "*) return 0 ;; *) return 1 ;; esac
}

fails=0
skipped=()
ok()   { printf '  %-58s ok\n' "$1"; }
bad()  { printf '  %-58s FAILED: %s\n' "$1" "$2"; fails=$((fails + 1)); }
is()   { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected '$3', got '$2'"; fi; }
# A herestring, not a pipe: under `pipefail` the exit status of `grep -q` racing
# a `printf` it SIGPIPEs is not reliable (SC2337), and these two decide whether a
# release ships. With `<<<` grep reads a file and its status is its own.
has()  { if grep -qF -- "$3" <<<"$2"; then ok "$1"; else bad "$1" "'$3' not in: $2"; fi; }
hasnt(){ if grep -qF -- "$3" <<<"$2"; then bad "$1" "'$3' should NOT be there"; else ok "$1"; fi; }

# must_exist <file...> — the asset is there at all, asked BEFORE the tool probe.
# Reading a package's metadata needs a query tool; seeing that it was built does
# not. Kept apart so a reported skip means "contents unverified" and never also
# "nobody looked for the file" — on the release's assemble runner the .pkg can
# only be checked this way, and a release missing one is a defect.
must_exist() {
  for f in "$@"; do
    if [ -f "$DIST/$f" ]; then ok "$f exists"; else bad "$f exists" "no such file"; fi
  done
}

if want deb; then
echo "── .deb"
for a in amd64 arm64 armhf riscv64; do must_exist "ppkg_${PKGVER}_${a}.deb"; done
if command -v dpkg-deb >/dev/null; then
  for pair in "amd64 x86-64" "arm64 ARM aarch64" "armhf ARM, EABI5" "riscv64 UCB RISC-V"; do
    arch=${pair%% *}; elf=${pair#* }
    f="$DIST/ppkg_${PKGVER}_${arch}.deb"
    [ -f "$f" ] || continue   # already reported by must_exist
    info=$(dpkg-deb --info "$f" 2>/dev/null)
    files=$(dpkg-deb --contents "$f" 2>/dev/null)
    has  "$arch: Architecture field"            "$info"  "Architecture: $arch"
    has  "$arch: Version field"                 "$info"  "Version: $PKGVER"
    has  "$arch: installs /usr/bin/ppkg"        "$files" "./usr/bin/ppkg"
    has  "$arch: carries a copyright file"      "$files" "./usr/share/doc/ppkg/copyright"
    # Ownership is the one that bites: a package installing files owned by the
    # build user fails on any machine without that uid.
    has  "$arch: files are owned by root/root"  "$files" "root/root"
    # And that the payload really is that architecture, not amd64 four times.
    d=$(mktemp -d); dpkg-deb -x "$f" "$d" 2>/dev/null
    has  "$arch: payload is the right ELF"      "$(file -b "$d/usr/bin/ppkg" 2>/dev/null)" "$elf"
    rm -rf "$d"
  done
else
  skipped+=("deb contents (no dpkg-deb)")
fi
fi

if want rpm; then
echo "── .rpm"
for a in x86_64 aarch64 armv7hl riscv64; do must_exist "ppkg-$PKGVER-1.$a.rpm"; done
if command -v rpm >/dev/null; then
  for pair in "x86_64 x86-64" "aarch64 ARM aarch64" "armv7hl ARM, EABI5" "riscv64 UCB RISC-V"; do
    arch=${pair%% *}; elf=${pair#* }
    f="$DIST/ppkg-$PKGVER-1.$arch.rpm"
    [ -f "$f" ] || continue   # already reported by must_exist
    is   "$arch: ARCH header"                   "$(rpm -qp --qf '%{ARCH}' "$f" 2>/dev/null)" "$arch"
    is   "$arch: VERSION header"                "$(rpm -qp --qf '%{VERSION}' "$f" 2>/dev/null)" "$PKGVER"
    # Set explicitly, or the header records gethostname() — somebody's laptop.
    is   "$arch: BUILDHOST is not a real host"  "$(rpm -qp --qf '%{BUILDHOST}' "$f" 2>/dev/null)" "ppkg-release"
    files=$(rpm -qlp "$f" 2>/dev/null)
    has  "$arch: installs /usr/bin/ppkg"        "$files" "/usr/bin/ppkg"
    # The defect this exists for: %_bindir derives from %_prefix, and a Homebrew
    # rpm has %_prefix /opt/homebrew.
    hasnt "$arch: nothing under /opt"           "$files" "/opt/"
  done
else
  skipped+=("rpm contents (no rpm)")
fi
fi

if want msi; then
echo "── .msi"
must_exist "ppkg-windows-x86_64.msi"
if command -v msiinfo >/dev/null; then
  f="$DIST/ppkg-windows-x86_64.msi"
  if [ -f "$f" ]; then   # absence already reported by must_exist
    has "msi: x64 template"        "$(msiinfo suminfo "$f" 2>/dev/null)" "Template: x64"
    props=$(msiinfo export "$f" Property 2>/dev/null)
    has "msi: ProductName"         "$props" "ppkg"
    has "msi: ProductVersion"      "$props" "${VERSION%%-*}"
    # Stable across releases, or Windows installs a second copy instead of
    # upgrading the first.
    has "msi: the stable UpgradeCode" "$props" "E69C5F13-C80B-531C-B762-A495EA3993C2"
    # WiX encodes "append to PATH" as `=*PATH` with `[~]` as the separator.
    has "msi: appends INSTALLDIR to PATH" "$(msiinfo export "$f" Environment 2>/dev/null)" "=*PATH"
    has "msi: ships ppkg.exe"      "$(msiinfo export "$f" File 2>/dev/null)" "ppkg.exe"
  fi
else
  skipped+=("msi contents (no msiinfo)")
fi
fi

if want exe; then
echo "── .exe"
for plat in windows-x86_64 windows-aarch64; do
  must_exist "ppkg-$plat-setup.exe"
  f="$DIST/ppkg-$plat-setup.exe"
  [ -f "$f" ] || continue
  # NSIS emits a 32-bit x86 stub whatever the payload's architecture. If this
  # ever says something else, the build changed shape.
  has "$plat: is an NSIS installer" "$(file -b "$f" 2>/dev/null)" "Nullsoft"
done
fi

if want pkg; then
echo "── .pkg"
for pl in macos-x86_64 macos-aarch64; do must_exist "ppkg-$pl.pkg"; done
if command -v pkgutil >/dev/null && [ "$(uname -s)" = Darwin ]; then
  for pair in "macos-x86_64 x86_64" "macos-aarch64 arm64"; do
    plat=${pair%% *}; mach=${pair#* }
    f="$DIST/ppkg-$plat.pkg"
    [ -f "$f" ] || continue   # already reported by must_exist
    # `--payload-files` lists AppleDouble `._` companions for macOS's own
    # com.apple.provenance xattr; `--expand-full` shows the tree that installs.
    d=$(mktemp -d); pkgutil --expand-full "$f" "$d/x" >/dev/null 2>&1
    tree=$(cd "$d/x/Payload" 2>/dev/null && find . -type f | sort)
    has   "$plat: installs usr/local/bin/ppkg" "$tree" "./usr/local/bin/ppkg"
    hasnt "$plat: no AppleDouble files install" "$tree" "/._"
    has   "$plat: payload is the right Mach-O" "$(file -b "$d/x/Payload/usr/local/bin/ppkg" 2>/dev/null)" "$mach"
    rm -rf "$d"
  done
else
  skipped+=("pkg contents (macOS only)")
fi
fi

echo
for s in ${skipped[@]+"${skipped[@]}"}; do echo "SKIPPED: $s"; done
if [ "$fails" -gt 0 ]; then
  echo "::error::$fails package assertion(s) failed." >&2
  exit 1
fi
echo "every package assertion holds."
