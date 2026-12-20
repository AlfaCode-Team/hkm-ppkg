#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# install-jsign.sh — put `jsign` on PATH, at a pinned version.
#
# jsign is what signs the Windows assets, and it is NOT in Debian or Ubuntu:
# `apt-get install jsign` fails with "Unable to locate package". That was worth
# finding out here rather than in a release — the same class of mistake as
# installing `msitools` and expecting `wixl`, which cost this project a release
# build once already. Checked against the Ubuntu package index on 2026-12-14:
# `osslsigncode` and `wixl` are packages, `jsign` is not.
#
# So it comes from its own GitHub release, PINNED and checksum-verified. A
# package manager would make the version float, and a tool that rewrites the
# bytes of a signed release asset is the last place to want that.
#
# `apt-get install ./file.deb` rather than `dpkg -i`, because the package
# declares `default-jre-headless (>= 2:1.8) | java8-runtime-headless` and dpkg
# does not resolve dependencies — it would leave the package half-configured and
# `jsign` would fail at the first signature with a Java error instead of here.
# ---------------------------------------------------------------------------
set -euo pipefail

# Bump both together. The checksum is of the .deb published for this tag; a
# release's assets are immutable, so a mismatch means the download was
# tampered with or truncated, and either way signing must not proceed.
JSIGN_VERSION="7.6"
JSIGN_DEB_SHA256="0fef4c11fde986d04134bd59d9bb241226170c84fd14c5285811ca27ee0c6dbc"

die() { echo "::error::install-jsign: $*" >&2; exit 1; }

if command -v jsign >/dev/null; then
  echo "jsign already on PATH: $(jsign --version 2>&1 | sed -n '1p')"
  exit 0
fi

case "$(uname -s)" in
  Darwin)
    command -v brew >/dev/null || die "no Homebrew — brew install jsign, or put the jar on PATH yourself"
    brew install jsign
    ;;
  Linux)
    work="$(mktemp -d)"
    trap 'rm -rf "$work"' EXIT
    url="https://github.com/ebourg/jsign/releases/download/${JSIGN_VERSION}/jsign_${JSIGN_VERSION}_all.deb"
    echo "── jsign ${JSIGN_VERSION}"
    curl -fsSL --retry 3 --retry-delay 2 -o "$work/jsign.deb" "$url" ||
      die "could not download $url"

    got="$(sha256sum "$work/jsign.deb" | cut -d' ' -f1)"
    [ "$got" = "$JSIGN_DEB_SHA256" ] ||
      die "checksum mismatch on jsign_${JSIGN_VERSION}_all.deb
  expected $JSIGN_DEB_SHA256
  got      $got
A release asset is immutable, so this is a tampered or truncated download. Refusing to sign anything with it."

    sudo apt-get install -y --no-install-recommends "$work/jsign.deb" ||
      die "apt-get could not install the jsign package"
    ;;
  *) die "no install route for $(uname -s)" ;;
esac

command -v jsign >/dev/null || die "installed, but jsign is still not on PATH"
echo "jsign: $(jsign --version 2>&1 | sed -n '1p')"
