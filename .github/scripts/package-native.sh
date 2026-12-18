#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# package-native.sh VERSION DIST [format...] — the OS-native installers.
#
#   .github/scripts/package-native.sh 0.2.0 dist          # every format
#   .github/scripts/package-native.sh 0.2.0 dist deb msi  # just those
#
# Runs AFTER package.sh and reads its archives: every package here is built by
# unpacking `dist/ppkg-<platform>.tar.gz` (or `.zip`) and wrapping that exact
# binary. One source of truth — the file a `.deb` installs is byte-identical to
# the one in the tarball, and `SHA256SUMS` covers both.
#
#   .deb   amd64, arm64, armhf, riscv64   dpkg-deb
#   .rpm   x86_64, aarch64, armv7hl, riscv64   rpmbuild
#   .msi   x64, arm64                     wixl        (msitools — no Windows needed)
#   .exe   x64, arm64                     makensis    (NSIS — no Windows needed)
#   .pkg   x86_64, aarch64                pkgbuild    (macOS ONLY; skipped elsewhere)
#
# NOTHING HERE SIGNS ANYTHING, and that is a division of labour rather than a
# gap: sign.sh does the signing, and package.sh calls it at the two points where
# the order matters — the Windows binary BEFORE this script wraps it in a .msi
# and a setup .exe, and those installers after. Signing anything here would do it
# in the wrong order or twice.
#
# Whether a given build IS signed depends on the credentials in the environment
# and on nothing in this file; with none set, sign.sh prints SKIPPED and the
# packages are exactly what they were before it existed. docs/SIGNING.md has the
# whole story, including what each certificate does and does not buy.
#
# Every Linux binary is static musl, so `Depends:`/`Requires:` are empty by fact
# and not by omission.
# ---------------------------------------------------------------------------
set -euo pipefail

VERSION="${1:?usage: package-native.sh VERSION DIST [format...]}"
DIST="${2:?usage: package-native.sh VERSION DIST [format...]}"
case "$DIST" in /*) ;; *) DIST="$PWD/$DIST" ;; esac
shift 2
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"

MAINTAINER_NAME="Hakeem Shamavu"
# The address SECURITY.md already publishes for this repository.
MAINTAINER_MAIL="shamavurasheed@gmail.com"
HOMEPAGE="https://github.com/AlfaCode-Team/hkm-ppkg"
SUMMARY="Composer-compatible package manager written in Zig"

want() {                      # want <format> — asked for, or nothing was asked
  [ "$#" -gt 0 ] || return 0
  case " ${FORMATS:-} " in *" $1 "*) return 0 ;; esac
  [ -z "${FORMATS:-}" ]
}
FORMATS="$*"

die() { echo "::error::$*" >&2; exit 1; }
need() {                      # need <tool> <how to get it>
  command -v "$1" >/dev/null || die "$1 is needed to build this format — $2 (or set PPKG_SKIP_NATIVE=1 to build archives only)"
}

[ -d "$DIST" ] || die "no $DIST — run package.sh first"

# ── versions, per packaging system ──────────────────────────────────────────
#
# SemVer spells a pre-release `0.2.0-rc.1`, and BOTH dpkg and rpm sort that
# ABOVE `0.2.0` — the opposite of what it means — because everything after the
# last `-` is a packaging revision, not part of the upstream version. `~` is the
# character both of them sort BELOW a plain release. Measured, not assumed:
#   dpkg --compare-versions 0.2.0-rc.1 lt 0.2.0  → false
#   dpkg --compare-versions 0.2.0~rc.1 lt 0.2.0  → true
#   rpm.vercmp('0.2.0~rc.1', '0.2.0')            → -1
# No backslash before the `~`. In a bash replacement the backslash is LITERAL,
# so `${VERSION/-/\~}` yields `0.2.0\~rc.1` — which dpkg rejects outright
# ("invalid character in version number") and rpm would have accepted silently.
# A plain release has no `-`, so this was invisible until the first pre-release.
# `~` through a VARIABLE, never written literally in the replacement. Bash 5.2+
# tilde-expands the replacement of `${v/pat/repl}`, so a literal `${VERSION/-/~}`
# yields `0.2.0/home/runnerci.1` and dpkg rejects it — measured on bash 5.3 and
# on both CI runners, while bash 3.2 (stock macOS) got it right, so it passed
# every local run. Quoting it as `"~"` is NOT the fix: 3.2 then embeds the quote
# characters themselves. A parameter expansion's result is never tilde-expanded.
tilde='~'
DEB_VERSION="${VERSION/-/$tilde}"
RPM_VERSION="${VERSION/-/$tilde}"
# MSI ProductVersion is three numbers (major ≤ 255, minor ≤ 255, build ≤ 65535)
# and Windows compares only those; a suffix is not representable, so it is cut.
# The full version stays in the product name and in `ppkg --version`.
MSI_VERSION="${VERSION%%-*}"

stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT

# binary_for <platform> → prints the path to the unpacked executable.
# Unpacked from the published archive rather than rebuilt, so what a package
# installs is the file the checksum file already covers.
binary_for() {
  local plat=$1 dir="$stage/bin/$1"
  [ -x "$dir/ppkg" ] || [ -f "$dir/ppkg.exe" ] || {
    mkdir -p "$dir"
    case "$plat" in
      windows-*)
        local zip="$DIST/ppkg-$plat.zip"
        [ -f "$zip" ] || die "no $zip — package.sh must run first"
        # The zip holds one top-level directory, `ppkg-<version>-<platform>/`.
        # Found by looking rather than by rebuilding the name from $VERSION:
        # `tar --strip-components=1` does not care what the directory is called
        # and the tar path never noticed a mismatch, so naming it here made the
        # Windows path the only one that broke when the two disagreed.
        #
        # `sed -n 1p` below, and not `head -1`: this script runs under
        # `pipefail`, and `head` exits after its line, so `find` gets EPIPE and
        # the whole pipeline fails. It survives today only because there is
        # exactly one directory to list and find has nothing more to write; a
        # second one would break the Windows .msi and .exe, intermittently. The
        # same shape in sign-selftest.sh DID fail, on the ubuntu runner only —
        # GNU tar reports it and BSD tar does not, so it passed every local run.
        ( cd "$dir" \
          && unzip -qo "$zip" \
          && top=$(find . -mindepth 1 -maxdepth 1 -type d | sed -n '1p') \
          && [ -n "$top" ] \
          && mv "$top"/* . \
          && rmdir "$top" )
        ;;
      *)
        local tgz="$DIST/ppkg-$plat.tar.gz"
        [ -f "$tgz" ] || die "no $tgz — package.sh must run first"
        tar -C "$dir" --strip-components=1 -xzf "$tgz"
        ;;
    esac
  }
  case "$plat" in
    windows-*) printf '%s\n' "$dir/ppkg.exe" ;;
    *)         printf '%s\n' "$dir/ppkg" ;;
  esac
}

# The licence text every package carries: ours, and Composer's, whose MIT notice
# must travel with the embedded ClassLoader.php and InstalledVersions.php.
copyright_file() {
  local out="$stage/copyright"
  [ -f "$out" ] || {
    {
      echo "ppkg — $SUMMARY"
      echo "$HOMEPAGE"
      echo
      cat "$ROOT/LICENSE"
      echo
      echo "---"
      echo
      echo "This binary embeds Composer's ClassLoader.php and InstalledVersions.php"
      echo "(src/res/), used under the following licence:"
      echo
      cat "$ROOT/src/res/LICENSE"
    } > "$out"
  }
  printf '%s\n' "$out"
}

built=()
# The real byte size, not `du`, which reports ALLOCATED BLOCKS — it called a
# 1.24 MB installer "2.0M" and sent me looking for a packaging bug that was not
# there. `wc -c` is the file.
size_of() { wc -c < "$1" | tr -d ' ' | awk '{printf "%.2f MB", $1/1048576}'; }
note() { echo "   → $(basename "$1") ($(size_of "$1"))"; built+=("$1"); }

# ── .deb ────────────────────────────────────────────────────────────────────
#
# Built with `dpkg-deb --build --root-owner-group`: without that flag every file
# is owned by whoever ran the build, and a package that installs files owned by
# uid 501 is a package that fails on a machine without that user.
build_deb() {
  need dpkg-deb "apt-get install dpkg-dev, or brew install dpkg"
  echo "── .deb"
  local plat arch root size
  for pair in "linux-x86_64 amd64" "linux-aarch64 arm64" "linux-armv7 armhf" "linux-riscv64 riscv64"; do
    # Unquoted ON PURPOSE: $pair is "<plat> <arch>" and the split is how it
    # becomes $1 and $2. Quoting makes it one argument and leaves $arch empty,
    # which names every package after the first architecture.
    # shellcheck disable=SC2086
    set -- $pair; plat=$1; arch=$2
    root="$stage/deb/$arch"
    install -d "$root/usr/bin" "$root/usr/share/doc/ppkg" "$root/DEBIAN"
    install -m 0755 "$(binary_for "$plat")" "$root/usr/bin/ppkg"
    install -m 0644 "$(copyright_file)" "$root/usr/share/doc/ppkg/copyright"
    # Policy wants a changelog, gzipped, and lintian checks the name. This is
    # the upstream changelog, so `changelog.gz` rather than `changelog.Debian.gz`.
    gzip -9nc "$ROOT/CHANGELOG.md" > "$root/usr/share/doc/ppkg/changelog.gz"
    chmod 0644 "$root/usr/share/doc/ppkg/changelog.gz"

    # In KiB, as the field is defined — and of the INSTALLED tree, not the package.
    size=$(du -sk "$root/usr" | cut -f1)

    cat > "$root/DEBIAN/control" <<CONTROL
Package: ppkg
Version: $DEB_VERSION
Architecture: $arch
Maintainer: $MAINTAINER_NAME <$MAINTAINER_MAIL>
Installed-Size: $size
Section: devel
Priority: optional
Homepage: $HOMEPAGE
Description: $SUMMARY
 A drop-in replacement for the Composer commands a project actually uses —
 install, update, require, remove, init, config, audit and dump-autoload —
 reading and writing the same files, byte for byte, without starting a PHP
 process to do it.
 .
 The binary is statically linked against musl, so it has no dependencies and
 runs on any distribution whatever its libc. PHP is needed only by the commands
 that run PHP: composer plugins and the platform probe.
CONTROL

    dpkg-deb --build --root-owner-group -Zgzip "$root" "$DIST/ppkg_${DEB_VERSION}_${arch}.deb" >/dev/null
    note "$DIST/ppkg_${DEB_VERSION}_${arch}.deb"
  done
}

# ── .rpm ────────────────────────────────────────────────────────────────────
#
# `AutoReqProv: no` because the binary is static: left on, rpmbuild would scan
# it, find no interpreter and no shared libraries, and add nothing — but it
# would also add `Provides:` for nothing. Saying so is cheaper than relying on
# the scan to find nothing.
#
# `%global debug_package %{nil}` because the binary is already stripped;
# without it rpmbuild fails looking for debug symbols to split out.
build_rpm() {
  need rpmbuild "apt-get install rpm, or brew install rpm"
  echo "── .rpm"
  local plat arch top
  top="$stage/rpmbuild"
  mkdir -p "$top"/{BUILD,RPMS,SOURCES,SPECS,BUILDROOT}
  for pair in "linux-x86_64 x86_64" "linux-aarch64 aarch64" "linux-armv7 armv7hl" "linux-riscv64 riscv64"; do
    # Unquoted ON PURPOSE: $pair is "<plat> <arch>" and the split is how it
    # becomes $1 and $2. Quoting makes it one argument and leaves $arch empty,
    # which names every package after the first architecture.
    # shellcheck disable=SC2086
    set -- $pair; plat=$1; arch=$2
    install -d "$stage/rpmroot/$arch"
    install -m 0755 "$(binary_for "$plat")" "$stage/rpmroot/$arch/ppkg"
    install -m 0644 "$(copyright_file)" "$stage/rpmroot/$arch/COPYRIGHT"

    # The spec is deliberately terse and its %%defines are not decoration:
    #
    #   _prefix/_bindir/_defaultlicensedir  pinned, not inherited. `%_bindir`
    #     derives from `%_prefix`, and a Homebrew rpm has `%_prefix
    #     /opt/homebrew` — so this script built `/opt/homebrew/bin/ppkg` on
    #     macOS and `/usr/bin/ppkg` on a Linux runner. Two different packages
    #     from one script, visible only in `rpm -qlp`.
    #   _buildhost  the header records `gethostname()` and `rpm -qip` prints
    #     it, which puts the name of somebody's laptop in a published artifact.
    #   debug_package/_build_id_links  the binary is already stripped; without
    #     these rpmbuild fails hunting for debug symbols to split out.
    #
    # NOTE: this heredoc is UNQUOTED, because it interpolates $arch, $stage and
    # $RPM_VERSION. A backtick in it would be command substitution — an earlier
    # draft put prose containing `%_bindir` inside the spec and the shell tried
    # to RUN it. Prose belongs here; the spec stays mechanical.
    cat > "$top/SPECS/ppkg-$arch.spec" <<SPEC
%global debug_package %{nil}
%global _build_id_links none
%define _binary_payload w9.gzdio
%define _prefix /usr
%define _bindir /usr/bin
%define _defaultlicensedir /usr/share/licenses
%define _buildhost ppkg-release

Name:           ppkg
Version:        $RPM_VERSION
Release:        1
Summary:        $SUMMARY
License:        MIT
URL:            $HOMEPAGE
AutoReqProv:    no

%description
A drop-in replacement for the Composer commands a project actually uses -
install, update, require, remove, init, config, audit and dump-autoload -
reading and writing the same files, byte for byte, without starting a PHP
process to do it.

The binary is statically linked against musl, so it has no dependencies and
runs on any distribution whatever its libc. PHP is needed only by the commands
that run PHP: composer plugins and the platform probe.

%install
mkdir -p %{buildroot}%{_bindir} %{buildroot}%{_defaultlicensedir}/ppkg
install -m 0755 $stage/rpmroot/$arch/ppkg %{buildroot}%{_bindir}/ppkg
install -m 0644 $stage/rpmroot/$arch/COPYRIGHT %{buildroot}%{_defaultlicensedir}/ppkg/COPYRIGHT

%files
%{_bindir}/ppkg
%{_defaultlicensedir}/ppkg/COPYRIGHT

%changelog
* $(LC_ALL=C date '+%a %b %d %Y') $MAINTAINER_NAME <$MAINTAINER_MAIL> - $RPM_VERSION-1
- See CHANGELOG.md in the source tree, and the GitHub release notes.
SPEC

    # `--target` is NOT how a foreign architecture is selected here, and this
    # cost an hour: rpm checks the target against a compiled-in compatibility
    # table and answers "No compatible architectures found for build" for
    # anything but the host. rpm 6 removed `rpmrc` altogether, so that table
    # cannot be extended from a file either. What does work is the macro the
    # table is read THROUGH — `%_target_cpu` defaults to `%_host_cpu`
    # (macros:1014) — so overriding both names the architecture without asking
    # rpm whether it could build for it. `BuildArch:` in the spec triggers the
    # same refusal and is therefore absent; the package's architecture comes
    # from `%_target_cpu`.
    #
    # Verified on an arm64 macOS host, which can build none of these four by
    # rpm's own reckoning: all four come out with the right `rpm -qip` arch.
    rpmbuild --define "_topdir $top" \
             --define "_host_cpu $arch" --define "_target_cpu $arch" \
             -bb "$top/SPECS/ppkg-$arch.spec" >/dev/null 2>&1 \
      || { rpmbuild --define "_topdir $top" --define "_host_cpu $arch" \
                    --define "_target_cpu $arch" -bb "$top/SPECS/ppkg-$arch.spec"; \
           die "rpmbuild failed for $arch"; }
    mv "$top/RPMS/$arch/ppkg-$RPM_VERSION-1.$arch.rpm" "$DIST/"
    note "$DIST/ppkg-$RPM_VERSION-1.$arch.rpm"
  done
}

# ── .msi ────────────────────────────────────────────────────────────────────
#
# Built with msitools' `wixl`, so no Windows machine is involved. Two measured
# limits shape what comes out, both from running it rather than reading about it:
#
#   * `wixl -a arm64` answers "arch of type 'arm64' is not supported". msitools
#     emits x86 and x64 only, so there is NO ARM64 .msi. ARM64 Windows is served
#     by the .exe installer and the .zip, and this is declared rather than
#     papered over with an x64 package renamed.
#   * `<Package Platform="x64">` is ignored — wixl warns that its Package class
#     has no such property. The architecture comes from `-a` alone, and the
#     result is visible as `Template: x64;1033` in `msiinfo suminfo`.
#
# The two GUIDs are DERIVED ONCE and must never change. `UpgradeCode` is how
# Windows recognises a later .msi as an upgrade of this product rather than a
# second copy of it; a new one on the next release leaves two ppkgs installed.
# The component GUID identifies the installed file for reference counting.
# Both are UUIDv5 of a fixed namespace, so they are reproducible from the name:
#   ns = uuid5(NAMESPACE_URL, 'https://github.com/AlfaCode-Team/hkm-ppkg')
#   uuid5(ns, 'upgrade-code'), uuid5(ns, 'component.exe')
MSI_UPGRADE_CODE="E69C5F13-C80B-531C-B762-A495EA3993C2"
MSI_COMPONENT_EXE="93F71894-063A-5F62-9BAC-DC6780D0398F"

build_msi() {
  need wixl "apt-get install msitools, or brew install msitools"
  echo "── .msi"
  local plat=windows-x86_64 arch=x64 dir="$stage/msi"
  mkdir -p "$dir"
  cp "$(binary_for "$plat")" "$dir/ppkg.exe"
  cp "$(copyright_file)" "$dir/LICENSE.txt"

  # `Product Id="*"` is a fresh product code per build, which is what makes
  # `MajorUpgrade` replace the previous version instead of installing beside it.
  # `Environment` with Part="last" appends the install directory to the system
  # PATH and removes it on uninstall.
  cat > "$dir/ppkg.wxs" <<WXS
<?xml version="1.0" encoding="utf-8"?>
<Wix xmlns="http://schemas.microsoft.com/wix/2006/wi">
  <Product Id="*" Name="ppkg" UpgradeCode="$MSI_UPGRADE_CODE"
           Language="1033" Codepage="utf-8" Version="$MSI_VERSION"
           Manufacturer="AlfaCode Team">
    <Package InstallerVersion="200" Compressed="yes" InstallScope="perMachine"
             Manufacturer="AlfaCode Team"
             Description="ppkg $VERSION — $SUMMARY"/>
    <MajorUpgrade DowngradeErrorMessage="A newer version of ppkg is already installed."/>
    <Media Id="1" Cabinet="ppkg.cab" EmbedCab="yes"/>
    <Directory Id="TARGETDIR" Name="SourceDir">
      <Directory Id="ProgramFiles64Folder">
        <Directory Id="INSTALLDIR" Name="ppkg">
          <Component Id="ppkgExe" Guid="$MSI_COMPONENT_EXE" Win64="yes">
            <File Id="ppkgExe" Name="ppkg.exe" Source="ppkg.exe" KeyPath="yes"/>
            <File Id="ppkgLicense" Name="LICENSE.txt" Source="LICENSE.txt"/>
            <Environment Id="PpkgPath" Name="PATH" Value="[INSTALLDIR]"
                         Permanent="no" Part="last" Action="set" System="yes"/>
          </Component>
        </Directory>
      </Directory>
    </Directory>
    <Feature Id="Main" Title="ppkg" Level="1">
      <ComponentRef Id="ppkgExe"/>
    </Feature>
  </Product>
</Wix>
WXS

  ( cd "$dir" && wixl -a "$arch" -o "$DIST/ppkg-$plat.msi" ppkg.wxs 2>/dev/null ) \
    || die "wixl failed for $arch"
  note "$DIST/ppkg-$plat.msi"
  echo "   (no ARM64 .msi: msitools does not emit one — see the note above)"
}

# ── .exe ────────────────────────────────────────────────────────────────────
#
# NSIS, which cross-builds from any host. Per-USER by default:
# `RequestExecutionLevel user` means no UAC prompt and no administrator, the
# files go under %LOCALAPPDATA%, and PATH is edited in HKCU — which is the only
# place a non-elevated installer may write it.
#
# NSIS emits a 32-bit x86 stub whatever the payload. That is how every NSIS
# installer works and it runs on x64 and on ARM64 Windows through emulation; the
# ppkg.exe INSIDE is the native binary for the named architecture.
build_exe() {
  need makensis "apt-get install nsis, or brew install makensis"
  echo "── .exe"
  local plat arch dir
  for pair in "windows-x86_64 x64" "windows-aarch64 arm64"; do
    # Unquoted ON PURPOSE: $pair is "<plat> <arch>" and the split is how it
    # becomes $1 and $2. Quoting makes it one argument and leaves $arch empty,
    # which names every package after the first architecture.
    # shellcheck disable=SC2086
    set -- $pair; plat=$1; arch=$2
    dir="$stage/nsis/$arch"
    mkdir -p "$dir"
    cp "$(binary_for "$plat")" "$dir/ppkg.exe"
    cp "$(copyright_file)" "$dir/LICENSE.txt"

    # `StrStr`-free PATH handling: read the user's PATH, append only when the
    # directory is not already in it, and broadcast WM_SETTINGCHANGE so a new
    # shell sees it without a sign-out. Writing PATH unconditionally is how an
    # installer grows a user's PATH by one copy of itself per reinstall.
    cat > "$dir/ppkg.nsi" <<'NSI'
Unicode true
ManifestDPIAware true
RequestExecutionLevel user
SetCompressor /SOLID lzma

!include "LogicLib.nsh"
!include "FileFunc.nsh"
!include "WinMessages.nsh"
; StrFunc's functions have to be DECLARED before use, by naming the macro on a
; line of its own, and separately for the installer and the uninstaller — hence
; ${StrStr} and ${UnStrRep}. There is no built-in substring search in NSIS;
; ${StrContains} is from a third-party snippet and makensis rejects it outright
; ("Invalid command"), which is how this was found.
!include "StrFunc.nsh"
${StrStr}
${UnStrRep}
!define REGUNINST "Software\Microsoft\Windows\CurrentVersion\Uninstall\ppkg"

Name "ppkg ${PPKG_VERSION}"
OutFile "${PPKG_OUTFILE}"
InstallDir "$LOCALAPPDATA\Programs\ppkg"
InstallDirRegKey HKCU "Software\ppkg" "InstallDir"
ShowInstDetails show
ShowUninstDetails show
LicenseData "LICENSE.txt"

Page license
Page directory
Page instfiles
UninstPage uninstConfirm
UninstPage instfiles

Function AddToPath
  ReadRegStr $0 HKCU "Environment" "PATH"
  ${If} $0 == ""
    WriteRegExpandStr HKCU "Environment" "PATH" "$INSTDIR"
  ${Else}
    ${StrStr} $1 "$0" "$INSTDIR"
    ${If} $1 == ""
      WriteRegExpandStr HKCU "Environment" "PATH" "$0;$INSTDIR"
    ${EndIf}
  ${EndIf}
  SendMessage ${HWND_BROADCAST} ${WM_WININICHANGE} 0 "STR:Environment" /TIMEOUT=2000
FunctionEnd

Section "ppkg" SecMain
  SetOutPath "$INSTDIR"
  File "ppkg.exe"
  File "LICENSE.txt"
  WriteRegStr HKCU "Software\ppkg" "InstallDir" "$INSTDIR"
  WriteUninstaller "$INSTDIR\uninstall.exe"

  ; Add/Remove Programs. Without EstimatedSize the entry shows a blank size.
  ${GetSize} "$INSTDIR" "/S=0K" $0 $1 $2
  WriteRegStr   HKCU "${REGUNINST}" "DisplayName"     "ppkg"
  WriteRegStr   HKCU "${REGUNINST}" "DisplayVersion"  "${PPKG_VERSION}"
  WriteRegStr   HKCU "${REGUNINST}" "Publisher"       "AlfaCode Team"
  WriteRegStr   HKCU "${REGUNINST}" "URLInfoAbout"    "${PPKG_HOMEPAGE}"
  WriteRegStr   HKCU "${REGUNINST}" "InstallLocation" "$INSTDIR"
  WriteRegStr   HKCU "${REGUNINST}" "UninstallString" '"$INSTDIR\uninstall.exe"'
  WriteRegDWORD HKCU "${REGUNINST}" "EstimatedSize"   "$0"
  WriteRegDWORD HKCU "${REGUNINST}" "NoModify"        1
  WriteRegDWORD HKCU "${REGUNINST}" "NoRepair"        1

  Call AddToPath
SectionEnd

Section "Uninstall"
  Delete "$INSTDIR\ppkg.exe"
  Delete "$INSTDIR\LICENSE.txt"
  Delete "$INSTDIR\uninstall.exe"
  RMDir  "$INSTDIR"

  ; Remove only OUR entry from PATH, leaving the rest of it alone.
  ReadRegStr $0 HKCU "Environment" "PATH"
  ${UnStrRep} $1 "$0" ";$INSTDIR" ""
  ${UnStrRep} $1 "$1" "$INSTDIR;" ""
  ${UnStrRep} $1 "$1" "$INSTDIR"  ""
  WriteRegExpandStr HKCU "Environment" "PATH" "$1"
  SendMessage ${HWND_BROADCAST} ${WM_WININICHANGE} 0 "STR:Environment" /TIMEOUT=2000

  DeleteRegKey HKCU "${REGUNINST}"
  DeleteRegKey HKCU "Software\ppkg"
SectionEnd
NSI

    ( cd "$dir" && makensis -V1 \
        "-DPPKG_VERSION=$VERSION" \
        "-DPPKG_HOMEPAGE=$HOMEPAGE" \
        "-DPPKG_OUTFILE=$DIST/ppkg-$plat-setup.exe" \
        ppkg.nsi ) || die "makensis failed for $plat"
    note "$DIST/ppkg-$plat-setup.exe"
  done
}

# ── .pkg ────────────────────────────────────────────────────────────────────
#
# macOS only: `pkgbuild` ships with Xcode's command line tools and has no
# cross-platform equivalent, so this format is SKIPPED on a Linux runner rather
# than faked. The release workflow runs it on a macOS runner for that reason.
#
# Unsigned and unnotarised. Gatekeeper refuses an unsigned .pkg on a double
# click; it opens from the context menu, and `installer -pkg` works from a
# terminal. Signing needs an Apple Developer ID, which is a key-custody
# decision rather than a packaging one.
build_pkg() {
  if [ "$(uname -s)" != "Darwin" ]; then
    echo "── .pkg   SKIPPED — pkgbuild is macOS-only, and this is $(uname -s)"
    return 0
  fi
  need pkgbuild "install Xcode command line tools: xcode-select --install"
  echo "── .pkg"
  local plat arch dir
  for pair in "macos-x86_64 x86_64" "macos-aarch64 arm64"; do
    # Unquoted ON PURPOSE: $pair is "<plat> <arch>" and the split is how it
    # becomes $1 and $2. Quoting makes it one argument and leaves $arch empty,
    # which names every package after the first architecture.
    # shellcheck disable=SC2086
    set -- $pair; plat=$1; arch=$2
    dir="$stage/pkg/$arch/usr/local/bin"
    mkdir -p "$dir" "$stage/pkg/$arch/usr/local/share/doc/ppkg"
    install -m 0755 "$(binary_for "$plat")" "$dir/ppkg"
    install -m 0644 "$(copyright_file)" "$stage/pkg/$arch/usr/local/share/doc/ppkg/COPYRIGHT"
    # `pkgutil --payload-files` on the result lists a `._ppkg` beside `ppkg`,
    # and a `._` companion for every directory — 17 entries for two files. That
    # looks like a package that litters /usr/local/bin, and it is NOT: those are
    # the AppleDouble encoding of `com.apple.provenance`, which macOS 14+ puts on
    # everything it copies and which `xattr -c` cannot remove. `installer`
    # reassembles them into the xattr.
    #
    # Checked rather than assumed — `pkgutil --expand-full` shows the tree that
    # actually installs, and it is exactly two files:
    #   /usr/local/bin/ppkg          (Mach-O, identical to the tarball)
    #   /usr/local/share/doc/ppkg/COPYRIGHT
    # If you come here because the payload listing looks wrong, expand it before
    # changing anything.
    pkgbuild --root "$stage/pkg/$arch" \
             --identifier "com.alfacode.ppkg" \
             --version "$VERSION" \
             --install-location "/" \
             "$DIST/ppkg-$plat.pkg" >/dev/null \
      || die "pkgbuild failed for $plat"
    note "$DIST/ppkg-$plat.pkg"
  done
}

# ── dispatch ────────────────────────────────────────────────────────────────
want deb && build_deb
want rpm && build_rpm
want msi && build_msi
want exe && build_exe
want pkg && build_pkg

echo
echo "${#built[@]} native package(s) in $DIST"
