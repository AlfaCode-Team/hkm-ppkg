#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# sign.sh <what> FILE... — sign a release asset, if the credentials exist.
#
#   sign.sh pe        .../ppkg.exe            # Authenticode on the binary
#   sign.sh msi       dist/ppkg-windows-*.msi # Authenticode on the installers
#   sign.sh macho     .../ppkg                # codesign, Developer ID
#   sign.sh archives  dist                    # the same, inside the macOS tarballs
#   sign.sh pkg       dist/ppkg-macos-*.pkg   # productsign + notarise + staple
#   sign.sh notarize  dist/ppkg-macos-*.tar.gz  # notarise the bare binaries
#   sign.sh rpm       dist/*.rpm              # rpm --addsign
#   sign.sh deb       dist/*.deb              # GPG, in the .deb's own _gpg member
#   sign.sh checksums dist/SHA256SUMS         # detached armoured GPG signature
#
# THE CONTRACT, and it is the whole design:
#
#   * No credentials for a format → a loud SKIPPED line and exit 0. A fork, a
#     pull request and a local `package.sh` all keep working, and they produce
#     the same unsigned assets they produced before this script existed.
#   * Credentials present → sign, then VERIFY the signature, and exit non-zero
#     if the verification fails. A release that signs but cannot prove it signed
#     is worse than one that never tried: the asset looks trustworthy and isn't.
#   * A credential group that is HALF supplied is an error, never a skip. An
#     Azure endpoint with no client secret is a misconfigured release, not an
#     unsigned one, and quietly shipping unsigned bytes is how that goes
#     unnoticed for a version or two.
#
# WHAT SIGNING DOES AND DOES NOT BUY — read this before buying a certificate:
#
#   Windows. Authenticode replaces "Unknown publisher" with the organisation
#   name, and that is ALL it replaces. It does not clear SmartScreen. Microsoft
#   removed every EV code-signing OID from its Trusted Root Program in August
#   2024, so OV and EV certificates now accrue SmartScreen reputation the same
#   organic way: by download volume against that exact certificate, and a
#   renewal starts over. Anyone who buys a certificate expecting the warning to
#   disappear on the first release has bought the wrong thing.
#
#   macOS. Developer ID plus notarisation is the one place where signing really
#   does remove the warning: a notarised, stapled `.pkg` installs on a
#   double-click instead of being refused. A bare CLI binary cannot be stapled —
#   there is nowhere in a Mach-O to put the ticket — so `notarize` registers its
#   cdhash with Apple, and Gatekeeper then has to be online to see it.
#
#   Linux. There is no warning to remove. `dpkg -i` checks no signature at all,
#   and `dnf install ./x.rpm` checks one only when the key is already imported.
#   What is actually worth something to a user here is the detached GPG
#   signature over SHA256SUMS, which covers every asset in the release at once.
#
# Secrets, by format. Each group is all-or-nothing:
#
#   pe, msi   either  AZURE_SIGN_ENDPOINT AZURE_SIGN_ACCOUNT AZURE_SIGN_PROFILE
#                     AZURE_TENANT_ID AZURE_CLIENT_ID AZURE_CLIENT_SECRET
#             or      WINDOWS_PFX_BASE64 WINDOWS_PFX_PASSWORD
#   macho     MACOS_CERT_P12_BASE64 MACOS_CERT_PASSWORD MACOS_SIGN_IDENTITY
#   pkg       MACOS_INSTALLER_P12_BASE64 MACOS_INSTALLER_PASSWORD
#             MACOS_INSTALLER_IDENTITY  +  the notary keys below
#   notarize  MACOS_NOTARY_KEY_BASE64 MACOS_NOTARY_KEY_ID MACOS_NOTARY_ISSUER_ID
#   rpm, deb, checksums   GPG_PRIVATE_KEY GPG_PASSPHRASE GPG_KEY_ID
#
# See docs/SIGNING.md for where each of those comes from and what it costs.
# ---------------------------------------------------------------------------
set -euo pipefail

WHAT="${1:?usage: sign.sh <pe|msi|macho|archives|pkg|notarize|rpm|deb|checksums> FILE...}"
shift

die()  { echo "::error::sign.sh $WHAT: $*" >&2; exit 1; }
note() { echo "   $*"; }
skip() { echo "── sign $WHAT   SKIPPED — $1"; exit 0; }

# Secrets land in files: jsign, codesign, gpg and notarytool all want files, and
# a password in argv is readable by anything that can list processes. 077 so
# nothing else on the runner can read them, and a trap so they do not outlive
# the call even when a signing tool dies half way through.
umask 077
WORK="$(mktemp -d)"
# The keychain search list is process-global and OUTLIVES this script, so if
# keychain() prepends to it the list has to be put back — otherwise a
# maintainer's Mac is left pointing at a keychain in a deleted temp directory.
# Captured HERE, at the top level, and not inside keychain() — keychain() is
# called as `kc="$(keychain ...)"`, a command substitution, so it runs in a
# SUBSHELL and anything it assigns to a global is thrown away when that subshell
# ends. Measured: with the capture inside keychain(), a run that died in
# sign_archives left the temp keychain in the search list afterwards, pointing
# at a deleted directory. Same shape as the `have()` bug noted further down —
# twice now in this one file.
KC_SEARCH_RESTORE=""
if command -v security >/dev/null 2>&1; then
  KC_SEARCH_RESTORE="$(security list-keychains -d user | sed -e 's/^[[:space:]]*//' -e 's/"//g' | tr '\n' ' ')"
fi
cleanup() {
  if [ -n "$KC_SEARCH_RESTORE" ]; then
    # shellcheck disable=SC2086
    security list-keychains -d user -s $KC_SEARCH_RESTORE >/dev/null 2>&1 || true
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT

[ "$#" -gt 0 ] || die "no files given"
# `archives` is handed the dist DIRECTORY and finds the macOS tarballs itself;
# every other target is handed the files it signs.
if [ "$WHAT" != archives ]; then
  for f in "$@"; do [ -f "$f" ] || die "no such file: $f"; done
fi

# have VAR... — sets HAVE to "all" or "none", or dies naming what is missing.
#
# It sets a global and does NOT echo, which looks like the worse design and is
# not. `st="$(have ...)"` runs `have` in a SUBSHELL, so the `die` inside it
# exits that subshell and the script carries on with an empty `st` — and
# because every caller is reached through `||`, `set -e` is suspended there too
# and does not catch it either. Measured: a half-configured GPG setup printed
# the error AND THEN the SKIPPED line, and exited 0, which is precisely the
# unsigned-but-looks-fine release this contract exists to prevent.
#
# Written with strings rather than arrays on purpose: on bash 3.2 — stock macOS,
# and what a maintainer runs this under locally — EXPANDING an empty array as
# `"${a[@]}"` under `set -u` is an unbound variable. (`${#a[@]}` is fine: it is
# 0 on both, which is why package.sh guards its arrays with a count.)
HAVE=none
have() {
  local yes="" no="" v
  for v in "$@"; do
    if [ -n "${!v:-}" ]; then yes="$yes $v"; else no="$no $v"; fi
  done
  if [ -z "$no" ];  then HAVE=all;  return 0; fi
  if [ -z "$yes" ]; then HAVE=none; return 0; fi
  die "${yes# } is set but${no} is not — refusing to ship an unsigned asset from a half-configured signing setup"
}

# An RFC 3161 timestamp is what keeps a signature valid after the certificate
# expires. Without one, every binary signed today stops verifying the day the
# certificate does — which, for Azure's 72-hour certificates, is three days.
TSA="${SIGN_TSA_URL:-http://timestamp.digicert.com}"

# ── Windows: Authenticode, from Linux, with jsign ───────────────────────────
#
# jsign rather than signtool because the installers are CROSS-built on a Linux
# runner — wixl and makensis need no Windows — and signtool does not exist
# there. Splitting signing onto a windows runner would mean shipping the binary
# between jobs twice and building the .msi from a binary that a different job
# signed. jsign signs PE and MSI alike, in the job that already holds both.
#
# Both backends keep the key off the runner, which is not a preference: since
# June 2023 the CA/Browser Forum has required code-signing keys to live on
# FIPS 140-2 level 2 hardware, so a bare .pfx from a public CA is not something
# you can buy any more. WINDOWS_PFX_BASE64 remains for a self-signed or
# internal CA — which is exactly how this script's own tests exercise it.
authenticode() {
  local az pfx host token
  have AZURE_SIGN_ENDPOINT AZURE_SIGN_ACCOUNT AZURE_SIGN_PROFILE \
       AZURE_TENANT_ID AZURE_CLIENT_ID AZURE_CLIENT_SECRET
  az="$HAVE"
  have WINDOWS_PFX_BASE64 WINDOWS_PFX_PASSWORD
  pfx="$HAVE"

  if [ "$az" = all ] && [ "$pfx" = all ]; then
    die "both the Azure and the .pfx credentials are set — pick one, or which certificate signs the release depends on argument order"
  fi

  local opts=()
  if [ "$az" = all ]; then
    # A trailing slash on the endpoint answers HTTP 404 with no hint that the
    # URL is the problem. Strip it rather than making someone find that out.
    host="${AZURE_SIGN_ENDPOINT%/}"
    host="${host#https://}"
    note "Azure Artifact Signing · ${AZURE_SIGN_ACCOUNT}/${AZURE_SIGN_PROFILE}"
    token="$(az_token)" || die "could not get an Azure access token for code signing"
    # The token, not the client secret, is what reaches jsign: a bearer token
    # that leaks into a log has hours of life left, a client secret has months.
    opts=(--storetype TRUSTEDSIGNING
          --keystore "$host"
          --alias "${AZURE_SIGN_ACCOUNT}/${AZURE_SIGN_PROFILE}"
          --storepass "$token")
  elif [ "$pfx" = all ]; then
    note "PKCS#12 key file"
    printf '%s' "$WINDOWS_PFX_BASE64" | base64 -d > "$WORK/cert.p12" 2>/dev/null ||
      die "WINDOWS_PFX_BASE64 is not valid base64"
    opts=(--storetype PKCS12
          --keystore "$WORK/cert.p12"
          --storepass "$WINDOWS_PFX_PASSWORD")
  else
    skip "no Authenticode credentials (AZURE_SIGN_* or WINDOWS_PFX_BASE64)"
  fi

  command -v jsign >/dev/null ||
    die "jsign is needed to sign Windows assets — apt-get install jsign, or brew install jsign"

  # SHA-256 throughout: a SHA-1 Authenticode signature is rejected outright by
  # every supported Windows version.
  # --replace, because jsign APPENDS by default. Signing an already-signed asset
  # a second time leaves TWO signatures in it — `osslsigncode verify` then
  # reports "Number of verified signatures: 2" — and a release that re-runs its
  # packaging step would ship a file carrying a stale signature beside the
  # current one. Measured, on an asset signed twice by this script.
  opts+=(--replace --alg SHA-256 --tsaurl "$TSA" --tsmode RFC3161
         --name ppkg --url "https://github.com/AlfaCode-Team/hkm-ppkg")

  local f
  for f in "$@"; do
    jsign "${opts[@]}" "$f" >/dev/null || die "jsign failed on $(basename "$f")"
    verify_authenticode "$f"
    note "→ $(basename "$f")  signed"
  done
}

# A service-principal token with no Azure CLI on the runner: the OAuth2
# client-credentials grant is four form fields. `--data-urlencode` and not
# `--form-string`, because this endpoint takes
# application/x-www-form-urlencoded and answers multipart with a 400.
az_token() {
  curl -sS --fail-with-body \
    -X POST "https://login.microsoftonline.com/${AZURE_TENANT_ID}/oauth2/v2.0/token" \
    --data-urlencode "client_id=${AZURE_CLIENT_ID}" \
    --data-urlencode "client_secret=${AZURE_CLIENT_SECRET}" \
    --data-urlencode "scope=https://codesigning.azure.net/.default" \
    --data-urlencode "grant_type=client_credentials" |
    sed -n 's/.*"access_token":"\([^"]*\)".*/\1/p' | grep . || return 1
}

# Read the signature back with a DIFFERENT tool than the one that wrote it.
# osslsigncode parses the PKCS#7 out of both PE and MSI, so one check covers
# every Windows asset.
#
# Three separate claims, because they fail for different reasons and only two of
# them are this script's business:
#
#   1. The signature covers THESE bytes. Checked by comparing the two digests
#      osslsigncode prints, not by hunting for the word MISMATCH. This is the
#      one a mis-ordered pipeline breaks — sign first, rewrite the asset after —
#      and the one worth the most.
#   2. It carries a verified RFC 3161 timestamp, without which it stops
#      verifying the day the certificate expires.
#   3. The certificate chain is publicly trusted. That is a property of the
#      CERTIFICATE, settled by the CA at issuance, and nothing a packaging step
#      can fix. It is still checked, because a missing intermediate is a real
#      defect — but SIGN_ALLOW_UNTRUSTED_CHAIN=1 downgrades it to a note, which
#      is how the self-test runs with a certificate nobody trusts.
#
# A note on the pattern, because this was wrong once and silently: the overall
# verdict is the line `Signature verification: ok`, and osslsigncode ALSO prints
# `Timestamp Server Signature verification: ok`. An unanchored substring match
# for the first matches the second, so the check passed on the timestamp while
# the real verdict read "failed". Measured on a self-signed certificate, where
# the two disagree. Hence `grep -qx`.
# digest_of Current|Calculated OUTPUT — every such digest, one per line.
# Every one, not the first: a file carrying more than one signature prints a
# pair per signature, and all of them have to match.
digest_of() {
  # awk, not sed: `\|` alternation in a sed BRE is a GNU EXTENSION. BSD sed, which
  # is what macOS ships, treats it as a literal and matches nothing — so this
  # would have verified every Windows asset on the Linux runner and found no
  # signature at all on a maintainer's machine. awk's ERE is the same on both.
  # (The mirror image of the bash-5 tilde bug, which went the other way: right
  # on macOS, wrong in CI.)
  #
  # The label is passed IN rather than alternated over, and that is the whole
  # point of this function having three arguments. osslsigncode on the ubuntu
  # runner prints BOTH of these for an .msi:
  #
  #     Calculated DigitalSignature      : 1C9C8216…
  #     Calculated message digest        : D1646C1D…
  #
  # The second is a different digest of a different thing and is not expected to
  # equal anything here. Matching "message digest OR DigitalSignature" therefore
  # returned TWO values for `Calculated` and one for `Current`, so the equality
  # test compared a two-line string against a one-line string and reported the
  # .msi as "signed over different bytes" — which read exactly like a real
  # tampering failure. Measured on ubuntu-26.04; the local osslsigncode 2.16
  # labels that line "Calculated simple message digest", so it did not match
  # there and every local run passed.
  #
  # $NF rather than a capture group, because the digest is the last field and
  # the formats pad the label to different widths. First match only, via a flag
  # and not `exit`, which would close the pipe.
  awk -v w="$1" -v l="$2" '$0 ~ "^" w " " l " *:" { if (!v) v = $NF } END { print v }' <<<"$3"
}

verify_authenticode() {
  local out cur calc
  command -v osslsigncode >/dev/null || {
    note "(osslsigncode absent — signature written but NOT read back)"
    return 0
  }
  out="$(osslsigncode verify -ignore-cdp -ignore-crl -in "$1" 2>&1 || true)"

  # The two labels differ BY FORMAT, which is the sort of thing only a real .msi
  # tells you: osslsigncode prints "Current/Calculated message digest" for a PE
  # and "Current/Calculated DigitalSignature" for an MSI. A check written
  # against the PE labels alone finds nothing in an .msi and reads as "no
  # signature" — measured, on the .msi this pipeline ships.
  # Which label this format uses is read off the output rather than guessed from
  # the file extension, because osslsigncode is the authority on what it printed.
  # An `if`, not `grep … && label=…`: under `set -e` an AND-list whose left side
  # fails takes the whole script down, so the PE case — where that grep finds
  # nothing, which is the normal case — would abort instead of falling through.
  local label="message digest"
  if grep -q "^Current DigitalSignature" <<<"$out"; then label="DigitalSignature"; fi
  cur="$(digest_of Current "$label" "$out")"
  calc="$(digest_of Calculated "$label" "$out")"
  if [ -z "$cur" ] || [ -z "$calc" ]; then
    printf '%s\n' "$out" >&2
    die "signed $(basename "$1") but no signature could be read back out of it"
  fi
  if [ "$cur" != "$calc" ]; then
    printf '%s\n' "$out" >&2
    die "signed $(basename "$1") but the signature is over different bytes — something rewrote it after signing"
  fi

  grep -qx "Timestamp Server Signature verification: ok" <<<"$out" ||
    { printf '%s\n' "$out" >&2
      die "$(basename "$1") carries no verified RFC 3161 timestamp — it would stop verifying the day the certificate expires"; }

  if ! grep -qx "Signature verification: ok" <<<"$out"; then
    if [ "${SIGN_ALLOW_UNTRUSTED_CHAIN:-0}" = 1 ]; then
      note "(chain not publicly trusted — expected, SIGN_ALLOW_UNTRUSTED_CHAIN=1)"
    else
      printf '%s\n' "$out" >&2
      die "$(basename "$1") is signed over the right bytes and timestamped, but its certificate chain does not verify — a user's Windows will not trust it either. Check that the CA's intermediate is in the certificate."
    fi
  fi
}

# ── macOS: Developer ID ─────────────────────────────────────────────────────
#
# A keychain of its own, deleted on the way out. The login keychain is not
# unlockable on a runner without a password nobody has, `security import` into
# the system keychain needs sudo, and more to the point a throwaway keychain
# cannot leave a private key behind on a self-hosted machine.
#
# The keychain is NOT added to the search list: `codesign --keychain` and
# `productsign --keychain` name it outright, and editing a developer's search
# list from a script is a side effect a signing step has no business having.
keychain() {
  local p12="$1" pass="$2" kc="$WORK/sign.keychain-db" kcpass
  kcpass="$(openssl rand -hex 24)"
  printf '%s' "$p12" | base64 -d > "$WORK/id.p12" 2>/dev/null ||
    die "the certificate is not valid base64"
  # Every `security` call writes to stdout; only the path may, since the caller
  # captures it.
  security create-keychain -p "$kcpass" "$kc" >&2
  security set-keychain-settings -lut 21600 "$kc" >&2
  security unlock-keychain -p "$kcpass" "$kc" >&2
  # -T, plus set-key-partition-list, or every signing call blocks on a GUI
  # prompt that a runner has nobody to answer.
  security import "$WORK/id.p12" -k "$kc" -P "$pass" \
    -T /usr/bin/codesign -T /usr/bin/productsign -T /usr/bin/security >&2 ||
    die "the certificate did not import — wrong password, or not a PKCS#12 file"
  security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$kcpass" "$kc" >/dev/null 2>&1

  # The keychain has to JOIN THE SEARCH LIST, even though codesign is given
  # --keychain explicitly. On macOS 27 it is found without this; on the
  # macos-latest runner it is not, and codesign answers
  #
  #     ppkg CI self-test (NOT A REAL CERTIFICATE): no identity found
  #
  # immediately after `security import` reported "1 identity imported". So the
  # import is not the thing that makes an identity reachable, and --keychain
  # does not override the search list on every macOS. Measured: the self-test
  # passed locally and failed on the runner at exactly that call.
  #
  # Prepended to the list captured at the top of the script, which cleanup()
  # puts back. Unquoted on purpose: `security` takes the paths as separate
  # arguments.
  # shellcheck disable=SC2086
  security list-keychains -d user -s "$kc" $KC_SEARCH_RESTORE >&2

  # And then PROVE the identity is there, rather than finding out inside
  # codesign, which reports both "the certificate is missing" and "the keychain
  # is not reachable" as the same four words: "no identity found".
  #
  # WITHOUT -v, deliberately. `-v` means valid — it filters to identities whose
  # chain the machine trusts — and a self-signed certificate is not one of
  # those. Measured: `find-identity -v -p codesigning` on the self-test keychain
  # prints "0 valid identities found" while `codesign --keychain` signs with it
  # perfectly well, so a -v check here would fail every self-test run and would
  # have been a false alarm, not a finding.
  local ids
  ids="$(security find-identity -p codesigning "$kc" 2>&1 || true)"
  if ! grep -qF "$MACOS_SIGN_IDENTITY" <<<"$ids"; then
    printf '%s\n' "$ids" >&2
    die "the certificate imported but no codesigning identity matching '$MACOS_SIGN_IDENTITY' is usable from it — check MACOS_SIGN_IDENTITY against the Subject CN listed above"
  fi
  echo "$kc"
}

# One Mach-O, with the keychain the caller already opened.
codesign_one() {
  local kc="$1" f="$2" vfy dsc
  # --options runtime is the hardened runtime, and notarisation REFUSES a
  # binary without it; --timestamp is likewise a notarisation requirement and
  # not an optimisation. --force replaces the ad-hoc signature Zig already puts
  # on aarch64-macos output, which the kernel requires to be present at all on
  # Apple Silicon.
  codesign --force --timestamp --options runtime \
    --keychain "$kc" --sign "$MACOS_SIGN_IDENTITY" "$f" ||
    die "codesign failed on $(basename "$f")"
  # A herestring, not a pipe: under `pipefail` the status of a `grep -q` that
  # SIGPIPEs the command feeding it is not reliable (SC2337), and every check in
  # this script decides whether a release ships.
  vfy="$(codesign --verify --strict --verbose=2 "$f" 2>&1 || true)"
  grep -q "satisfies its Designated Requirement" <<<"$vfy" ||
    { printf '%s\n' "$vfy" >&2
      die "signed $(basename "$f") but it does not satisfy its own designated requirement"; }

  # And that it is not still the AD-HOC signature. This check exists because the
  # one above passes on an ad-hoc signature too — Zig's linker-signed output
  # satisfies its own designated requirement perfectly well, so "verified" alone
  # cannot tell a Developer ID signature from no signature at all. Measured on
  # the aarch64-macos binary this very script signs.
  dsc="$(codesign --display --verbose=4 "$f" 2>&1 || true)"
  grep -q "^Signature=adhoc" <<<"$dsc" &&
    { printf '%s\n' "$dsc" >&2
      die "$(basename "$f") still carries only Zig's ad-hoc signature — the identity was not applied"; }
  grep -q "^Authority=" <<<"$dsc" ||
    { printf '%s\n' "$dsc" >&2
      die "$(basename "$f") carries a signature with no certificate authority — it is not a Developer ID signature"; }
  grep -q "^Timestamp=" <<<"$dsc" ||
    die "$(basename "$f") carries no trusted timestamp — notarisation will refuse it"
}

macos_ready() {
  have MACOS_CERT_P12_BASE64 MACOS_CERT_PASSWORD MACOS_SIGN_IDENTITY
  [ "$HAVE" = all ] || skip "no Developer ID Application certificate (MACOS_CERT_P12_BASE64)"
  [ "$(uname -s)" = Darwin ] || die "codesign is macOS-only, and this is $(uname -s)"
}

sign_macho() {
  local kc f
  macos_ready
  kc="$(keychain "$MACOS_CERT_P12_BASE64" "$MACOS_CERT_PASSWORD")"
  note "Developer ID Application · $MACOS_SIGN_IDENTITY"
  for f in "$@"; do
    codesign_one "$kc" "$f"
    note "→ $(basename "$f")  signed"
  done
}

# ── The macOS archives, signed IN PLACE ─────────────────────────────────────
#
# The tarballs are built on a Linux runner, where there is no codesign, so the
# binary inside each one is unsigned when it reaches macOS. This unpacks it,
# signs it, and packs it back under the same name — and it runs BEFORE the .pkg
# is built, so the .pkg wraps the signed binary and the claim that the two carry
# the same bytes stays true.
#
# Only the macOS archives: an ELF or a PE has no Mach-O signature to add, and
# rewriting those tarballs would churn their checksums for nothing.
sign_archives() {
  local dist="$1" kc t tmp folder bin found=0
  macos_ready
  [ -d "$dist" ] || die "no such directory: $dist"
  kc="$(keychain "$MACOS_CERT_P12_BASE64" "$MACOS_CERT_PASSWORD")"
  note "Developer ID Application · $MACOS_SIGN_IDENTITY"

  for t in "$dist"/ppkg-macos-*.tar.gz; do
    [ -f "$t" ] || continue
    found=1
    tmp="$WORK/ar"; rm -rf "$tmp"; mkdir -p "$tmp"
    tar -C "$tmp" -xzf "$t"
    # The folder is found BY NAME, not by being the only thing there, and this
    # is the second shape of the same lesson. An archive written by BSD tar on
    # macOS carries an AppleDouble `._ppkg-<version>-<target>` member beside the
    # real folder, because macOS 14+ attaches `com.apple.provenance` to files
    # and BSD tar stores xattrs as `._*` entries. GNU tar extracts those as REAL
    # FILES, so `ls` returns two names and `$tmp/$folder/ppkg` resolves to
    # nothing — while BSD tar folds them back into xattrs, so `ls` returns one
    # and it works. Measured: the macOS archive from a local package.sh run
    # lists `._ppkg-0.0.0-ci.1-macos-aarch64` as its FIRST member.
    folder="$(cd "$tmp" && find . -mindepth 1 -maxdepth 1 -type d -name 'ppkg-*' | sed 's#^\./##' | sort | sed -n '1p')"
    [ -n "$folder" ] || die "$(basename "$t") has no ppkg-* folder in it"
    bin="$tmp/$folder/ppkg"
    [ -f "$bin" ] || die "$(basename "$t") has no ppkg at $folder/ppkg"
    codesign_one "$kc" "$bin"
    # Repacked with the same -C/-czf shape package.sh uses, so the archive
    # layout a user sees does not change between a signed and an unsigned build.
    tar -C "$tmp" -czf "$t" "$folder"
    note "→ $(basename "$t")  binary signed, archive repacked"
  done
  [ "$found" = 1 ] || die "no ppkg-macos-*.tar.gz in $dist — package.sh must run first"

  # The ticket is recorded against the binary's cdhash, so this has to come
  # after the signing above and before anything else repacks the archive.
  have MACOS_NOTARY_KEY_BASE64 MACOS_NOTARY_KEY_ID MACOS_NOTARY_ISSUER_ID
  if [ "$HAVE" = all ]; then
    notarize_files "$dist"/ppkg-macos-*.tar.gz
  else
    note "(no notary key — the binaries are signed but not notarised, so Gatekeeper still refuses a quarantined copy)"
  fi
}

sign_pkg() {
  local kc f chk
  have MACOS_INSTALLER_P12_BASE64 MACOS_INSTALLER_PASSWORD MACOS_INSTALLER_IDENTITY
  [ "$HAVE" = all ] || skip "no Developer ID Installer certificate (MACOS_INSTALLER_P12_BASE64)"
  [ "$(uname -s)" = Darwin ] || die "productsign is macOS-only, and this is $(uname -s)"

  # Checked BEFORE anything is signed. A signed-but-unnotarised .pkg is the one
  # outcome with no audience: Gatekeeper refuses it exactly as it refuses an
  # unsigned one, so it would ship looking finished and behaving as before.
  have MACOS_NOTARY_KEY_BASE64 MACOS_NOTARY_KEY_ID MACOS_NOTARY_ISSUER_ID
  [ "$HAVE" = all ] ||
    die "an installer certificate is set but no notary key is — a signed, unnotarised .pkg is refused by Gatekeeper just as an unsigned one is, so this would ship as if it were finished"

  kc="$(keychain "$MACOS_INSTALLER_P12_BASE64" "$MACOS_INSTALLER_PASSWORD")"
  note "Developer ID Installer · $MACOS_INSTALLER_IDENTITY"
  for f in "$@"; do
    productsign --keychain "$kc" --sign "$MACOS_INSTALLER_IDENTITY" "$f" "$f.signed" ||
      die "productsign failed on $(basename "$f")"
    mv "$f.signed" "$f"
    chk="$(pkgutil --check-signature "$f" 2>&1 || true)"
    grep -q "Status: signed" <<<"$chk" ||
      { printf '%s\n' "$chk" >&2
        die "signed $(basename "$f") but pkgutil does not see a signature"; }
    note "→ $(basename "$f")  signed"
  done

  notarize_files "$@"

  # The ticket goes INSIDE the .pkg, so a stapled package installs on a machine
  # that has never been online — which is the whole reason to prefer the .pkg
  # over the tarball for someone installing by double-click.
  for f in "$@"; do
    xcrun stapler staple "$f" || die "could not staple the notarisation ticket to $(basename "$f")"
    xcrun stapler validate "$f" || die "stapled $(basename "$f") but the ticket does not validate"
    note "→ $(basename "$f")  stapled"
  done
}

notarize_files() {
  local f sub id base tmp
  printf '%s' "$MACOS_NOTARY_KEY_BASE64" | base64 -d > "$WORK/notary.p8" 2>/dev/null ||
    die "MACOS_NOTARY_KEY_BASE64 is not valid base64"

  for f in "$@"; do
    case "$f" in
      # notarytool takes .pkg, .dmg and .zip, and nothing else. A .tar.gz has to
      # be repacked as a .zip to be submitted at all — the ticket is recorded
      # against the CDHASH of the binary inside, so notarising the zip notarises
      # the very bytes the tarball carries.
      *.tar.gz)
        base="$(basename "$f" .tar.gz)"
        tmp="$WORK/notarize"
        rm -rf "$tmp"; mkdir -p "$tmp"
        tar -C "$tmp" -xzf "$f"
        ( cd "$tmp" && ditto -c -k --keepParent . "$WORK/$base.zip" )
        sub="$WORK/$base.zip"
        ;;
      *) sub="$f" ;;
    esac

    note "notarising $(basename "$f") — Apple decides this, not us, and it can take minutes"
    # --wait blocks until Apple answers. Submissions have been seen to stall for
    # days, so this fails the release after 30 minutes rather than holding a
    # runner until the job timeout.
    xcrun notarytool submit "$sub" \
      --key "$WORK/notary.p8" --key-id "$MACOS_NOTARY_KEY_ID" \
      --issuer "$MACOS_NOTARY_ISSUER_ID" --wait --timeout 30m \
      > "$WORK/notary.log" 2>&1 || true
    cat "$WORK/notary.log"
    if ! grep -q "status: Accepted" "$WORK/notary.log"; then
      # The submit output says only that it was rejected. WHY is in the log,
      # which has to be fetched by submission id, or a rejection is
      # unactionable from the CI output alone.
      id="$(sed -n 's/^ *id: \([0-9a-f-]*\)$/\1/p' "$WORK/notary.log" | sed -n '1p')"
      if [ -n "$id" ]; then
        xcrun notarytool log "$id" --key "$WORK/notary.p8" \
          --key-id "$MACOS_NOTARY_KEY_ID" --issuer "$MACOS_NOTARY_ISSUER_ID" >&2 || true
      fi
      die "Apple did not accept $(basename "$f")"
    fi
    note "→ $(basename "$f")  notarised"
  done
}

# ── Linux and the checksum file: GPG ────────────────────────────────────────
#
# Skips in place rather than returning a status for the caller to interpret: a
# `gpg_import || skip` call site puts the whole function on the left of `||`,
# which suspends `set -e` inside it and lets a failed `die` fall through.
gpg_import() {
  local fpr
  have GPG_PRIVATE_KEY GPG_PASSPHRASE GPG_KEY_ID
  [ "$HAVE" = all ] || skip "no GPG key (GPG_PRIVATE_KEY)"
  command -v gpg >/dev/null || die "gpg is needed to sign this — apt-get install gnupg"
  export GNUPGHOME="$WORK/gnupg"
  mkdir -p "$GNUPGHOME"
  printf '%s' "$GPG_PRIVATE_KEY" | gpg --batch --quiet --import 2>/dev/null ||
    die "GPG_PRIVATE_KEY did not import — it must be an ASCII-armoured SECRET key, as from gpg --armor --export-secret-keys"
  printf '%s' "$GPG_PASSPHRASE" > "$WORK/pass"
  # Trust is not implied by an import: without this the key reads as unknown,
  # and the verification below would warn on a signature we just made.
  fpr="$(gpg --batch --with-colons --list-keys --fingerprint "$GPG_KEY_ID" |
    awk -F: '/^fpr:/ {print $10; exit}')"
  [ -n "$fpr" ] || die "GPG_KEY_ID '$GPG_KEY_ID' is not in the imported key"
  echo "$fpr:6:" | gpg --batch --import-ownertrust 2>/dev/null
  return 0
}

sign_checksums() {
  local f
  gpg_import
  for f in "$@"; do
    # Armoured and detached: the user verifies with two files and one command,
    # and SHA256SUMS stays readable in a browser.
    gpg --batch --yes --pinentry-mode loopback --passphrase-file "$WORK/pass" \
      --local-user "$GPG_KEY_ID" --armor --detach-sign --output "$f.asc" "$f" ||
      die "could not sign $(basename "$f")"
    gpg --batch --verify "$f.asc" "$f" 2>/dev/null ||
      die "signed $(basename "$f") but the signature does not verify"
    # The `umask 077` this script runs under is for the KEY material, and it
    # caught this file too: a release asset left mode 600 is unreadable to
    # anyone but the builder, which a local `package.sh` then hands to a user.
    chmod 644 "$f.asc"
    note "→ $(basename "$f").asc  written"
  done
}

sign_rpms() {
  local f rc info
  gpg_import
  command -v rpm >/dev/null || die "rpm is needed to sign an .rpm"

  # rpm shells out to gpg and composes the command line itself, so the
  # passphrase is injected through the macro rpm provides for exactly that
  # (`_gpg_sign_cmd_extra_args`) rather than by redefining `__gpg_sign_cmd`
  # wholesale — which would silently drop whatever else the distribution's rpm
  # puts in it. Written to $WORK/.rpmmacros with HOME pointed at $WORK, because
  # `--macros=` REPLACES the macro path and would lose every standard macro.
  rc="$WORK/.rpmmacros"
  {
    echo "%_gpg_name $GPG_KEY_ID"
    # `%__gpg` defaults to the literal /usr/bin/gpg, and rpm execs it directly
    # rather than searching PATH. On a runner that is where gpg is; on macOS,
    # where a maintainer tests this, Homebrew puts it elsewhere and rpm answers
    # "Could not exec /usr/bin/gpg". Resolving it makes the two agree.
    echo "%__gpg $(command -v gpg)"
    echo "%_gpg_sign_cmd_extra_args --pinentry-mode loopback --passphrase-file $WORK/pass"
  } > "$rc"

  for f in "$@"; do
    HOME="$WORK" rpm --addsign "$f" >/dev/null 2>&1 ||
      die "rpm --addsign failed on $(basename "$f")"
    # `rpm -K` on a package whose key is not in the rpm keyring says NOKEY,
    # which is not a failure to sign. What is asserted here is that a signature
    # is PRESENT, which is the part this script can get wrong.
    # Checked against the HUMAN output rather than a header tag, because the tag
    # moved: rpm 4 carries the signature in RSAHEADER/DSAHEADER and rpm 6 in
    # OPENPGP, so a tag query passes on the runner and reads empty on a
    # maintainer's machine. Both versions print "Key ID" for a signed package
    # and "(none)" for an unsigned one — rpm 6 just wraps it onto a
    # continuation line, which is what an anchored `^Signature` pattern missed.
    info="$(rpm -qpi "$f" 2>/dev/null || true)"
    if grep -qiE "^Signature *: *\(none\)" <<<"$info" || ! grep -q "Key ID" <<<"$info"; then
      printf '%s\n' "$info" >&2
      die "signed $(basename "$f") but it reports no signature"
    fi
    note "→ $(basename "$f")  signed"
  done
}

sign_debs() {
  local f
  gpg_import
  # Not an error, and not silent either. `apt` verifies a repository's Release
  # file, not a per-package signature, so a signed .deb buys a user with a bare
  # file almost nothing — SHA256SUMS.asc already covers it. dpkg-sig is kept for
  # anyone feeding these into a tool that does check.
  command -v dpkg-sig >/dev/null ||
    skip "dpkg-sig is not installed — the .deb stays unsigned, and SHA256SUMS.asc still covers it (apt checks a repository's Release file, not a per-package signature)"
  for f in "$@"; do
    dpkg-sig -k "$GPG_KEY_ID" \
      -g "--batch --pinentry-mode loopback --passphrase-file $WORK/pass" \
      --sign builder "$f" >/dev/null || die "dpkg-sig failed on $(basename "$f")"
    dpkg-sig --verify "$f" >/dev/null 2>&1 ||
      die "signed $(basename "$f") but dpkg-sig cannot verify it"
    note "→ $(basename "$f")  signed"
  done
}

echo "── sign $WHAT"
case "$WHAT" in
  pe|msi)    authenticode "$@" ;;
  macho)     sign_macho "$@" ;;
  archives)  sign_archives "$1" ;;
  pkg)       sign_pkg "$@" ;;
  notarize)
    have MACOS_NOTARY_KEY_BASE64 MACOS_NOTARY_KEY_ID MACOS_NOTARY_ISSUER_ID
    [ "$HAVE" = all ] || skip "no App Store Connect notary key (MACOS_NOTARY_KEY_BASE64)"
    [ "$(uname -s)" = Darwin ] || die "notarytool is macOS-only, and this is $(uname -s)"
    notarize_files "$@"
    ;;
  rpm)       sign_rpms "$@" ;;
  deb)       sign_debs "$@" ;;
  checksums) sign_checksums "$@" ;;
  *) die "unknown target — one of pe, msi, macho, archives, pkg, notarize, rpm, deb, checksums" ;;
esac
