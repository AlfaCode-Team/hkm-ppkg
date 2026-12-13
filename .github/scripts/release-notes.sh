#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# release-notes.sh VERSION [REPO] — print the release body, to stdout.
#
#   .github/scripts/release-notes.sh 0.2.0 AlfaCode-Team/hkm-ppkg > body.md
#
# This version's CHANGELOG section, then how to install it. A script rather
# than a `run:` block because the body is markdown with fenced code blocks and
# backticks: inside a YAML block scalar a heredoc body cannot be unindented
# (which silently ends the scalar), and in a double-quoted bash string an
# under-escaped backtick becomes COMMAND SUBSTITUTION. An earlier draft of this
# as a `run:` block would have tried to execute the install commands in its own
# table. Here it is ordinary shell, and `./release-notes.sh 0.1.0` prints it so
# it can be read before a release rather than after.
# ---------------------------------------------------------------------------
set -euo pipefail

VERSION="${1:?usage: release-notes.sh VERSION [REPO]}"
REPO="${2:-${GITHUB_REPOSITORY:-AlfaCode-Team/hkm-ppkg}}"
cd "$(dirname "$0")/../.."

# SemVer spells a pre-release `0.2.0-rc.1`; dpkg and rpm both sort that ABOVE
# `0.2.0`, so the packages are named `0.2.0~rc.1` and so are these commands.
# `~` through a VARIABLE, never written literally in the replacement. Bash 5.2+
# tilde-expands the replacement of `${v/pat/repl}`, so a literal `${VERSION/-/~}`
# yields `0.2.0/home/runnerci.1` and dpkg rejects it — measured on bash 5.3 and
# on both CI runners, while bash 3.2 (stock macOS) got it right, so it passed
# every local run. Quoting it as `"~"` is NOT the fix: 3.2 then embeds the quote
# characters themselves. A parameter expansion's result is never tilde-expanded.
tilde='~'
PKGVER="${VERSION/-/$tilde}"

# The block between "## [VERSION]" and the next "## [" heading. index()==1 so a
# version quoted in prose cannot start it.
awk -v v="$VERSION" '
  index($0, "## [" v "]") == 1 { grab = 1; next }
  grab && /^## \[/ { exit }
  grab { print }
' CHANGELOG.md

cat <<MD

### Install

\`\`\`sh
# Linux, macOS, FreeBSD — no root, installs to ~/.local/bin
curl -fsSL https://raw.githubusercontent.com/$REPO/v$VERSION/install.sh | sh -s -- --version v$VERSION
\`\`\`

\`\`\`powershell
# Windows
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/$REPO/v$VERSION/install.ps1))) -Version v$VERSION
\`\`\`

#### Or a native package

| | |
|---|---|
| Debian, Ubuntu | \`sudo apt install ./ppkg_${PKGVER}_amd64.deb\` — also arm64, armhf, riscv64 |
| Fedora, RHEL, SUSE | \`sudo dnf install ./ppkg-${PKGVER}-1.x86_64.rpm\` — also aarch64, armv7hl, riscv64 |
| Windows | \`ppkg-windows-x86_64.msi\`, or \`ppkg-windows-x86_64-setup.exe\` / \`ppkg-windows-aarch64-setup.exe\` |
| macOS | \`ppkg-macos-x86_64.pkg\` / \`ppkg-macos-aarch64.pkg\` |

The \`.deb\` and \`.rpm\` carry a statically linked binary, so they have no
dependencies on any distribution. The \`.exe\` installs per-user under
\`%LOCALAPPDATA%\` with no administrator prompt and puts itself on \`PATH\`; the
\`.msi\` installs for all users under \`Program Files\`. There is no ARM64 \`.msi\` —
the toolchain that builds them without a Windows machine (msitools) emits x86
and x64 only — so ARM64 Windows is served by the \`.exe\` and by
\`ppkg-windows-aarch64.zip\`.

**Nothing here is signed**: no Authenticode certificate, no Apple Developer ID,
no GPG key on repository metadata. SmartScreen will warn on the \`.exe\`,
Gatekeeper needs a right-click → Open on the \`.pkg\`, and \`apt\`/\`dnf\` treat
these as local files rather than as a repository. Verify against \`SHA256SUMS\`:

\`\`\`sh
curl -fsSLO https://github.com/$REPO/releases/download/v$VERSION/SHA256SUMS
sha256sum --ignore-missing -c SHA256SUMS
\`\`\`

Every asset is listed there, installers and archives alike, and both install
scripts check it for you.
MD
