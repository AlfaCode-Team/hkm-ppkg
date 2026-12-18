#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# sign-selftest.sh DIST — run the real signing path against throwaway keys.
#
#   .github/scripts/sign-selftest.sh dist
#
# Why this exists. Signing credentials cannot live in a pull request: a fork
# cannot read them, and nobody should want them readable there. So the signed
# path would be exercised only by a release — which is the one run where finding
# out it is broken is most expensive, and the run that ends in an immutable tag.
#
# Here the keys are MANUFACTURED: a self-signed code-signing certificate and a
# throwaway GPG key, both generated seconds before use and thrown away after.
# Windows will trust that certificate no more than it trusts nothing. That is
# fine — what is under test is the PIPELINE, not the trust: that jsign is
# invoked correctly, that the .msi survives being signed, that the archive is
# repacked with the same layout, that rpm's macros are right on this rpm
# version, that a signature reads back under a different tool, and that
# sign.sh's own checks pass when they should. Every one of those has been wrong
# at least once, and none of them depends on who issued the certificate.
#
# It runs on the packages the job has ALREADY built, so it adds no compile time.
# Assets are signed in place; the caller is a throwaway CI dist and nothing
# else, which is why this script refuses to touch a release version.
# ---------------------------------------------------------------------------
set -euo pipefail

DIST="${1:?usage: sign-selftest.sh DIST}"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
[ -d "$DIST" ] || { echo "::error::no such directory: $DIST" >&2; exit 1; }

# `sed -n 1p` and never `head -1`, throughout this script and sign.sh.
#
# `head` EXITS after its line, so the command feeding it gets EPIPE and fails,
# and under `pipefail` that fails the whole script. GNU tar reports it —
# "tar: stdout: write error", exit 2 — and BSD tar, which is what macOS ships,
# exits 0 without a word. So `tar -tzf x | head -1` passed every local run and
# killed this script on the ubuntu runner before a single check had run.
# Measured on ubuntu-26.04 against macOS 27. `sed -n 1p` reads to EOF, so
# nothing upstream ever sees a closed pipe.
#
# That is the THIRD platform-difference of this shape in this one change: bash
# 5.2 tilde-expanding a replacement where 3.2 does not, `\|` alternation working
# in GNU sed and not BSD, and now this. Two of the three were invisible locally.
#
# ── The guard that keeps a throwaway certificate away from anything real.
#
# The version is read from the FOLDER INSIDE an archive, not from a file name:
# asset names carry no version on purpose — `ppkg-linux-x86_64.tar.gz`, so that
# `releases/latest/download/<asset>` is a stable URL — and an earlier draft of
# this guard looked for `ppkg-0.0.0-*` in the directory, matched nothing, and
# would have refused every dist it was ever given. The archive's top-level
# folder is `ppkg-<version>-<platform>/`, which is where the version actually is.
probe="$(find "$DIST" -name 'ppkg-*.tar.gz' -type f | sort | sed -n '1p')"
if [ -n "$probe" ]; then
  # The FIRST member is not necessarily the folder. An archive written by BSD
  # tar on macOS leads with an AppleDouble `._ppkg-<version>-<target>` entry,
  # because macOS attaches `com.apple.provenance` to the files and BSD tar
  # stores xattrs as `._*` members. Reading line 1 then yields `._ppkg-0.0.0-…`,
  # which does not match the `ppkg-0.0.0*` case below, and the guard refuses a
  # build it should have signed. So: scan every member, take the first
  # TOP-LEVEL component that looks like the release folder. `awk` without
  # `exit`, because exiting closes the pipe and SIGPIPEs `tar` — the same bug
  # that `sed -n 1p` replaced `head -1` for, three lines of reasoning up.
  inside="$(tar -tzf "$probe" | awk -F/ '$1 ~ /^ppkg-[0-9]/ { if (!v) v = $1 } END { print v }')"
  case "$inside" in
    ppkg-0.0.0*) ;;
    *) echo "::error::$DIST holds $inside — that is not a 0.0.0 CI build, and this script signs with a certificate nobody trusts. Refusing." >&2
       exit 1 ;;
  esac
  echo "── signing a throwaway build: $inside"
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
pass=0
ok()  { printf '  %-58s ok\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  %-58s FAILED\n' "$1"; echo "::error::sign-selftest: $1 — $2" >&2; exit 1; }

# try LABEL FAILMSG -- cmd...      the command must SUCCEED
# deny LABEL FAILMSG -- cmd...     the command must FAIL
#
# Written as helpers rather than `cmd && ok || bad`, which is not if-then-else:
# in that form `bad` also runs when `cmd` succeeded and `ok` did not.
try() {
  local label="$1" msg="$2"; shift 3
  if "$@" >/dev/null 2>&1; then ok "$label"; else bad "$label" "$msg"; fi
}
deny() {
  local label="$1" msg="$2"; shift 3
  if "$@" >/dev/null 2>&1; then bad "$label" "$msg"; else ok "$label"; fi
}
same() {   # same LABEL FAILMSG WANT GOT
  if [ "$3" = "$4" ]; then ok "$1"; else bad "$1" "$2"; fi
}
differs() {
  if [ "$3" != "$4" ]; then ok "$1"; else bad "$1" "$2"; fi
}
has() {    # has LABEL FAILMSG HAYSTACK NEEDLE
  if grep -q -- "$4" <<<"$3"; then ok "$1"; else bad "$1" "$2"; fi
}
# The member list a USER cares about: the folder and the files in it. AppleDouble
# `._*` members are xattr carriers, not layout, and whether they appear at all
# depends on which tar wrote the archive — BSD tar emits one per file that has
# an xattr and folds them back into xattrs on extract, GNU tar emits none and
# extracts any it finds as ordinary files. Comparing the raw listing therefore
# compares the two tars, not the repack: feed a BSD-written archive through a
# GNU-tar run and the top-level `._ppkg-<version>-<target>` is gone afterwards,
# because sign_archives repacks the FOLDER and that member sits beside it. That
# is a metadata difference and a desirable one — inspect-packages.sh asserts no
# AppleDouble file installs — so it must not read as a layout change.
# `grep -E` and not a BRE: `\|` alternation is a GNU extension and BSD grep,
# which is what macOS ships, would match nothing and filter nothing.
shape() { tar -tzf "$1" | grep -Ev '(^|/)\._' | sort; }

hasnt() {
  if grep -q -- "$4" <<<"$3"; then bad "$1" "$2"; else ok "$1"; fi
}

echo "── a throwaway code-signing certificate"
cat > "$WORK/req.cnf" <<'EOF'
[req]
distinguished_name = dn
x509_extensions = v3
prompt = no
[dn]
CN = ppkg CI self-test (NOT A REAL CERTIFICATE)
O  = AlfaCode Team
[v3]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
subjectKeyIdentifier = hash
EOF
openssl req -x509 -newkey rsa:3072 -keyout "$WORK/key.pem" -out "$WORK/cert.pem" \
  -days 2 -nodes -sha256 -config "$WORK/req.cnf" 2>/dev/null

# `-legacy` is required, and is not a style choice: OpenSSL 3+ writes a PKCS#12
# with an AES/SHA-256 MAC that Apple's `security import` cannot read, and fails
# with "MAC verification failed during PKCS12 import (wrong password?)" — which
# reads as a wrong password and is not one. Measured on macOS 27.
if openssl pkcs12 -export -legacy -out "$WORK/id.p12" -inkey "$WORK/key.pem" \
     -in "$WORK/cert.pem" -passout pass:selftest -name ci 2>/dev/null; then
  :
else
  openssl pkcs12 -export -out "$WORK/id.p12" -inkey "$WORK/key.pem" \
    -in "$WORK/cert.pem" -passout pass:selftest -name ci 2>/dev/null
fi
P12_B64="$(base64 < "$WORK/id.p12" | tr -d '\n')"

echo "── a throwaway GPG key"
export GNUPGHOME="$WORK/gnupg"
mkdir -p "$GNUPGHOME"; chmod 700 "$GNUPGHOME"
cat > "$WORK/keyparams" <<'EOF'
Key-Type: eddsa
Key-Curve: ed25519
Key-Usage: sign
Name-Real: ppkg CI self-test
Name-Email: selftest@example.invalid
Expire-Date: 2
Passphrase: selftestpass
%commit
EOF
gpg --batch --quiet --generate-key "$WORK/keyparams"
GPG_FPR="$(gpg --batch --with-colons --list-keys selftest@example.invalid |
  awk -F: '/^fpr:/ {print $10; exit}')"
gpg --batch --yes --pinentry-mode loopback --passphrase selftestpass \
  --armor --export-secret-keys "$GPG_FPR" > "$WORK/secret.asc"
gpg --batch --armor --export "$GPG_FPR" > "$WORK/public.asc"
unset GNUPGHOME

export GPG_PRIVATE_KEY GPG_PASSPHRASE GPG_KEY_ID
GPG_PRIVATE_KEY="$(cat "$WORK/secret.asc")"
GPG_PASSPHRASE=selftestpass
GPG_KEY_ID="$GPG_FPR"

sign() { bash "$ROOT/.github/scripts/sign.sh" "$@"; }

# osslsigncode labels the digest pair differently per format: "message digest"
# in a PE, "DigitalSignature" in an MSI. The label is therefore chosen per
# output, by asking the output, and NOT alternated over — alternating matches a
# third, unrelated line that an MSI also carries:
#
#     Calculated DigitalSignature      : 1C9C8216…   ← the one that must match
#     Calculated message digest        : D1646C1D…   ← a digest of something else
#
# so `Calculated` came back with two values and `Current` with one, and the
# comparison below failed on a perfectly good .msi. The local osslsigncode 2.16
# labels that second line "Calculated simple message digest", which the
# alternation did not match, so this passed every local run and failed on the
# ubuntu runner — the same divergence, and the same osslsigncode line, that
# sign.sh's own copy of this logic was fixed for. Two copies, one bug, fixed
# once each.
digest_label() {
  if grep -q "^Current DigitalSignature" <<<"$1"; then
    echo "DigitalSignature"
  else
    echo "message digest"
  fi
}
digest_of() {
  # awk, not sed: `\|` alternation in a sed BRE is a GNU EXTENSION. BSD sed, which
  # is what macOS ships, treats it as a literal and matches nothing — so this
  # would have verified every Windows asset on the Linux runner and found no
  # signature at all on a maintainer's machine. awk's ERE is the same on both.
  # (The mirror image of the bash-5 tilde bug, which went the other way: right
  # on macOS, wrong in CI.)
  #
  # EVERY match is printed, not just the first, because the idempotence check
  # below counts the lines to count the signatures. With an exact label there is
  # one line per signature, which is what makes that count meaningful.
  #
  # $NF rather than a capture group, because the digest is the last field and
  # the formats pad the label to different widths.
  awk -v w="$1" -v l="$2" '$0 ~ "^" w " " l " *:" { print $NF }' <<<"$3"
}

# The certificate above is self-signed, so the chain will not verify and MUST
# not: sign.sh fails a release whose chain does not check out, which is correct
# for a release and wrong for this. This is the only place that sets it.
export SIGN_ALLOW_UNTRUSTED_CHAIN=1

# ── 1. the contract, before any signing: absent is a skip, half is an error ──
echo
echo "── the credential contract"
no_creds()   { ( unset GPG_PRIVATE_KEY GPG_PASSPHRASE GPG_KEY_ID; sign checksums "$DIST/SHA256SUMS" ); }
half_creds() { ( unset GPG_PRIVATE_KEY;                            sign checksums "$DIST/SHA256SUMS" ); }
try  "no credentials at all → skipped, exit 0" "it did not exit 0" -- no_creds
deny "half the credentials → refused, exit 1" \
     "it exited 0, and a release would have shipped unsigned" -- half_creds

# ── 2. Windows, where there is a .msi to sign ────────────────────────────────
if ls "$DIST"/*.msi >/dev/null 2>&1 && command -v jsign >/dev/null; then
  echo
  echo "── Authenticode"
  export WINDOWS_PFX_BASE64="$P12_B64" WINDOWS_PFX_PASSWORD=selftest
  before="$(cksum < "$DIST"/ppkg-windows-x86_64.msi)"

  win=()
  for a in "$DIST"/ppkg-windows-*.msi "$DIST"/ppkg-windows-*-setup.exe; do
    [ -f "$a" ] && win+=("$a")
  done
  sign msi "${win[@]}"

  differs "the .msi changed — it was really signed" "the bytes are identical" \
          "$before" "$(cksum < "$DIST"/ppkg-windows-x86_64.msi)"

  if command -v msiinfo >/dev/null; then
    try "the .msi is still a readable installer database" \
        "msiinfo cannot read it any more" -- msiinfo suminfo "$DIST"/ppkg-windows-x86_64.msi
  fi

  if command -v osslsigncode >/dev/null; then
    # Asserted the way sign.sh asserts it, and for the same reason: the overall
    # verdict is `Signature verification: ok` and osslsigncode also prints
    # `Timestamp Server Signature verification: ok`, so an UNANCHORED match for
    # the first silently matches the second. With this certificate the two
    # disagree — the chain is self-signed and the real verdict is "failed" —
    # which is exactly the condition that hid the bug. So what is checked here
    # is the claim that matters and that the chain cannot fake: the two digests.
    for a in "${win[@]}"; do
      out="$(osslsigncode verify -ignore-cdp -ignore-crl -in "$a" 2>&1 || true)"
      lbl="$(digest_label "$out")"
      cur="$(digest_of Current "$lbl" "$out")"
      calc="$(digest_of Calculated "$lbl" "$out")"
      if [ -n "$cur" ] && [ "$cur" = "$calc" ]; then
        ok "$(basename "$a") carries a signature over its own bytes"
      else
        bad "$(basename "$a") carries a signature over its own bytes" \
            "the digests do not match, or no signature was read back"
      fi
      has "$(basename "$a") is RFC 3161 timestamped" \
          "no verified timestamp — it would expire with the certificate" \
          "$out" "^Timestamp Server Signature verification: ok$"
    done

    # The check that matters most, because it is the one a mis-ordered pipeline
    # trips: sign first, rewrite the asset afterwards, ship something whose
    # signature is over different bytes.
    cp "$DIST"/ppkg-windows-x86_64.msi "$WORK/tampered.msi"
    printf 'XXXX' | dd of="$WORK/tampered.msi" bs=1 seek=2048 conv=notrunc status=none
    out="$(osslsigncode verify -ignore-cdp -ignore-crl -in "$WORK/tampered.msi" 2>&1 || true)"
    lbl="$(digest_label "$out")"
    cur="$(digest_of Current "$lbl" "$out")"
    calc="$(digest_of Calculated "$lbl" "$out")"
    if [ -n "$cur" ] && [ "$cur" != "$calc" ]; then
      ok "a file changed after signing is caught"
    else
      bad "a file changed after signing is caught" "a tampered .msi verified clean"
    fi

    # Signing is idempotent, which it is not by default: jsign APPENDS unless
    # told to replace, so an asset signed twice carries two signatures and a
    # re-run of the packaging step would ship a stale one beside the current.
    sign msi "$DIST"/ppkg-windows-x86_64.msi >/dev/null
    out="$(osslsigncode verify -ignore-cdp -ignore-crl -in "$DIST"/ppkg-windows-x86_64.msi 2>&1 || true)"
    n="$(digest_of Current "$(digest_label "$out")" "$out" | wc -l | tr -d ' ')"
    same "signing twice leaves ONE signature, not two" \
         "it left $n — jsign appended instead of replacing" "1" "$n"
  fi
  unset WINDOWS_PFX_BASE64 WINDOWS_PFX_PASSWORD
fi

# ── 3. the .rpm ──────────────────────────────────────────────────────────────
if ls "$DIST"/*.rpm >/dev/null 2>&1 && command -v rpm >/dev/null; then
  echo
  echo "── rpm --addsign"
  rpms=()
  for a in "$DIST"/*.rpm; do [ -f "$a" ] && rpms+=("$a"); done
  sign rpm "${rpms[@]}"
  info="$(rpm -qpi "${rpms[0]}" 2>/dev/null || true)"
  if grep -qiE "^Signature *: *\(none\)" <<<"$info" || ! grep -q "Key ID" <<<"$info"; then
    bad "the .rpm reports a signature" "rpm still says it is unsigned"
  else
    ok "the .rpm reports a signature"
  fi
fi

# ── 4. the macOS archives, where codesign exists ─────────────────────────────
if [ "$(uname -s)" = Darwin ] && ls "$DIST"/ppkg-macos-*.tar.gz >/dev/null 2>&1; then
  echo
  echo "── Developer ID (self-signed stand-in)"
  export MACOS_CERT_P12_BASE64="$P12_B64" MACOS_CERT_PASSWORD=selftest
  MACOS_SIGN_IDENTITY="ppkg CI self-test (NOT A REAL CERTIFICATE)"
  export MACOS_SIGN_IDENTITY
  t="$(find "$DIST" -name 'ppkg-macos-*.tar.gz' -type f | sort | sed -n '1p')"
  before="$(cksum < "$t")"
  shape_before="$(shape "$t")"

  sign archives "$DIST"

  differs "the macOS archive was repacked" "the bytes are identical" \
          "$before" "$(cksum < "$t")"
  same "the archive has the same layout as before" "repacking changed what is inside it" \
       "$shape_before" "$(shape "$t")"

  u="$WORK/unpack"; mkdir -p "$u"; tar -C "$u" -xzf "$t"
  bin="$(find "$u" -name ppkg -type f | sed -n '1p')"
  dsc="$(codesign --display --verbose=4 "$bin" 2>&1 || true)"
  hasnt "the ad-hoc signature was replaced" \
        "it still carries only Zig's ad-hoc signature" "$dsc" "^Signature=adhoc"
  has   "the binary names a certificate authority" \
        "no Authority line in the signature" "$dsc" "^Authority="
  has   "the hardened runtime is on (notarisation requires it)" \
        "no runtime flag" "$dsc" "runtime"
  try   "the signed binary still runs" "it will not execute after signing" -- "$bin" --version
  unset MACOS_CERT_P12_BASE64 MACOS_CERT_PASSWORD MACOS_SIGN_IDENTITY
fi

# ── 5. the checksum file, last, because signing changed the assets ───────────
echo
echo "── the detached signature over SHA256SUMS"
bash "$ROOT/.github/scripts/checksums.sh" "$DIST" >/dev/null
sign checksums "$DIST/SHA256SUMS"

# Verified the way a USER verifies it: a keyring holding only the public key.
export GNUPGHOME="$WORK/gnupg-verify"
mkdir -p "$GNUPGHOME"; chmod 700 "$GNUPGHOME"
gpg --batch --quiet --import "$WORK/public.asc"
try "it verifies with only the public key" "the signature does not check out" -- \
    gpg --batch --verify "$DIST/SHA256SUMS.asc" "$DIST/SHA256SUMS"

cp "$DIST/SHA256SUMS" "$WORK/doctored"
echo "0000000000000000000000000000000000000000000000000000000000000000  ppkg-evil.tar.gz" >> "$WORK/doctored"
deny "a doctored SHA256SUMS is rejected" "the signature matched a file with an extra line" -- \
     gpg --batch --verify "$DIST/SHA256SUMS.asc" "$WORK/doctored"
unset GNUPGHOME

# The release's own checksums must be the ones over the SIGNED assets. Leaving
# the self-test's signatures in place would hand `assemble` a dist whose
# checksums describe files signed by a throwaway certificate, so clear them.
rm -f "$DIST/SHA256SUMS.asc"

echo
echo "$pass checks passed — the signing path works end to end on this runner."
echo "(With a certificate nobody trusts, on purpose: what is proven is the"
echo " pipeline, not the trust.)"
