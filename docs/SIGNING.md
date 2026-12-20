# Signing a ppkg release

Everything the release pipeline needs in order to sign, what each credential
costs, and — the part worth reading first — what each one actually buys.

The pipeline is already wired. `sign.sh` runs at eight points across
`package.sh` and `release.yml`, and with none of these secrets set it prints a
`SKIPPED` line at each and the release is exactly the unsigned release it was
before. Nothing below needs a code change; it needs credentials in
**Settings → Secrets and variables → Actions**.

---

## Read this before you buy anything

The request behind this document is usually some form of *"sign it so Windows
and macOS stop calling it a virus."* Signing does not do that on both platforms,
and the difference is worth knowing before money changes hands.

| | What a signature actually does |
|---|---|
| **macOS** | **Fixes it.** A notarised, stapled `.pkg` installs on a double-click. Today an unsigned one cannot be installed without a right-click → Open or clearing the quarantine flag by hand. This is a real, immediate, visible fix, and it costs $99/year. |
| **Windows** | **Does not fix it.** Authenticode replaces *"Unknown publisher"* with your organisation's name in the UAC prompt — and that is the whole of it. SmartScreen keeps warning until the certificate accrues download reputation. |
| **Linux** | **There is no warning to fix.** `dpkg -i` verifies no signature at all, and `dnf install ./x.rpm` verifies one only if the key is already imported. What helps a Linux user is the detached signature over `SHA256SUMS`, which costs nothing. |

### Why an EV certificate will not clear SmartScreen either

It used to. It stopped in **August 2024**, when Microsoft removed every EV
code-signing OID from its Trusted Root Program; OV and EV certificates are now
treated identically and both accrue SmartScreen reputation the same organic way
— by download volume against *that exact certificate*. A renewal starts the
reputation over, because reputation is tied to the certificate and there is no
supported way to carry it across.

So the honest shape of the Windows outcome is:

- **Day one, signed:** UAC says "AlfaCode Team" instead of "Unknown publisher".
  SmartScreen still shows *"Windows protected your PC"*. Fewer users bounce,
  because the publisher is named, but the warning is there.
- **After enough downloads:** SmartScreen goes quiet on its own.
- **Unsigned forever:** the warning never goes away, and the publisher is never
  named. This is where ppkg is today.

A paid Windows certificate is still worth having — it is the only way the
publisher is ever named, it is a precondition for reputation accruing at all,
and some corporate software policies block unsigned binaries outright. It is
simply not a same-day fix for the warning, and anyone who promises you it is has
mis-sold it.

### The free one that is not a certificate

Every release now also carries **build provenance** — GitHub signs a statement
that these exact bytes came out of this workflow, at this commit, against a
short-lived Sigstore identity. It needs no certificate, costs nothing, and
covers all ten platforms, including the six no runner can execute.

```sh
gh attestation verify ppkg-linux-x86_64.tar.gz --repo AlfaCode-Team/hkm-ppkg
```

Neither Windows nor macOS reads it, so it removes no warning. It is the
strongest statement this release can make for free, and it is the right thing to
point a sceptical user at.

---

## macOS — $99/year, and it genuinely fixes the warning

Start here if you only do one platform. **[SIGNING-APPLE.md](SIGNING-APPLE.md)**
is the step-by-step for everything below, with the commands.

**Join the [Apple Developer Program](https://developer.apple.com/programs/)**
($99/year). Then, in Xcode or on the developer portal, create **two** separate
certificates — they are not interchangeable, and using the wrong one is the most
common failure:

| Certificate | Signs | Secret |
|---|---|---|
| **Developer ID Application** | the `ppkg` binary | `MACOS_CERT_*` |
| **Developer ID Installer** | the `.pkg` | `MACOS_INSTALLER_*` |

Export each from Keychain Access as a `.p12`, then base64 it:

```sh
base64 -i DeveloperIDApplication.p12 | tr -d '\n' | pbcopy
```

> **Export from Keychain Access, not from `openssl pkcs12 -export`.** Modern
> OpenSSL writes a PKCS#12 with an AES/SHA-256 MAC that Apple's own `security`
> tool cannot read, and the import fails with *"MAC verification failed during
> PKCS12 import (wrong password?)"* — which sounds like a wrong password and is
> not. If you must build the file with OpenSSL, pass `-legacy`.

Then an **App Store Connect API key** for notarisation (free, under *Users and
Access → Integrations*): download the `.p8` once — Apple will not show it again.

| Secret | Value |
|---|---|
| `MACOS_CERT_P12_BASE64` | base64 of the Developer ID **Application** `.p12` |
| `MACOS_CERT_PASSWORD` | its export password |
| `MACOS_SIGN_IDENTITY` | e.g. `Developer ID Application: AlfaCode Team (TEAMID)` |
| `MACOS_INSTALLER_P12_BASE64` | base64 of the Developer ID **Installer** `.p12` |
| `MACOS_INSTALLER_PASSWORD` | its export password |
| `MACOS_INSTALLER_IDENTITY` | e.g. `Developer ID Installer: AlfaCode Team (TEAMID)` |
| `MACOS_NOTARY_KEY_BASE64` | base64 of the `.p8` |
| `MACOS_NOTARY_KEY_ID` | the key ID, e.g. `ABC123DEFG` |
| `MACOS_NOTARY_ISSUER_ID` | the issuer UUID from the same page |

`MACOS_SIGN_IDENTITY` must match the certificate's common name exactly;
`security find-identity -v -p codesigning` prints it.

Set the installer certificate without the notary key and the release **fails on
purpose**. A signed-but-unnotarised `.pkg` is refused by Gatekeeper exactly as
an unsigned one is, so it would ship looking finished and behaving as before.

---

## Windows — about $120/year, and it names the publisher

Since June 2023 the CA/Browser Forum has required code-signing keys to live on
FIPS 140-2 level 2 hardware, so there is no `.pfx` from a public CA to buy any
more. Two practical routes:

### Azure Artifact Signing (formerly Trusted Signing) — the cheap one

About **$9.99/month** (Basic, 5,000 signatures). Microsoft operates the CA, keys
never leave their HSM, and it works from a Linux runner with a service
principal — no hardware token, nothing to plug in.

Eligibility is the catch, and it is worth checking **before** you start:
organisations in the USA, Canada, the EU and the UK; individuals in the USA and
Canada only. Several resellers also report a three-year verifiable business
history requirement for organisations, which Microsoft's own page does not
state — treat it as likely but unconfirmed. A free, trial or sponsored Azure
subscription will not work; it has to be pay-as-you-go. **Uganda is not on the
list**, so for AlfaCode Team this route probably needs a US/EU entity or an
individual in the USA or Canada.

| Secret | Value |
|---|---|
| `AZURE_SIGN_ENDPOINT` | regional endpoint, e.g. `weu.codesigning.azure.net` — **no trailing slash** (one answers HTTP 404 with no hint that the URL is the problem) |
| `AZURE_SIGN_ACCOUNT` | the signing account name |
| `AZURE_SIGN_PROFILE` | the certificate profile name |
| `AZURE_TENANT_ID` `AZURE_CLIENT_ID` `AZURE_CLIENT_SECRET` | a service principal with the **Trusted Signing Certificate Profile Signer** role |

### A cloud-HSM certificate from a CA — the one that works anywhere

SSL.com eSigner, DigiCert KeyLocker, Certum and others sell an OV certificate
with cloud key storage for roughly **$120–$250/year**, with no country
restriction. Each exposes a PKCS#11 library or its own CLI; `jsign` speaks
PKCS#11, so wiring one in means adding a `--storetype PKCS11` branch to
`authenticode()` in `sign.sh` beside the two that are there.

### A self-signed certificate — for testing only

```sh
openssl req -x509 -newkey rsa:3072 -keyout key.pem -out cert.pem -days 365 \
  -nodes -sha256 -subj "/CN=Test/O=Test" \
  -addext "extendedKeyUsage=critical,codeSigning"
openssl pkcs12 -export -legacy -out test.p12 -inkey key.pem -in cert.pem -passout pass:test
base64 -i test.p12 | tr -d '\n'
```

Set as `WINDOWS_PFX_BASE64` / `WINDOWS_PFX_PASSWORD`. Windows will trust it no
more than it trusts nothing, but it exercises the whole signing path — which is
how every Windows assertion in this pipeline was verified.

Setting both the Azure and the `.pfx` credentials is an error, not a preference:
which certificate signed the release would otherwise depend on argument order.

---

## Linux and the checksum file — free

One GPG key covers the `.rpm`, the `.deb` and `SHA256SUMS`. Generate it on a
machine you trust, not on a runner:

```sh
gpg --quick-generate-key "AlfaCode Team <shamavurasheed@gmail.com>" ed25519 sign 2y
gpg --armor --export-secret-keys <KEYID>     # → GPG_PRIVATE_KEY
gpg --armor --export <KEYID> > ppkg-release.asc   # publish this one
```

| Secret | Value |
|---|---|
| `GPG_PRIVATE_KEY` | the **ASCII-armoured secret key**, whole, `-----BEGIN` line included |
| `GPG_PASSPHRASE` | its passphrase |
| `GPG_KEY_ID` | the long key ID or fingerprint |

Publish the **public** key where a user can get it independently of the release —
the repository root and the release body are both fine, and a keyserver is
better. A signature verified against a key downloaded from the same place as the
asset proves very little.

---

## What a user does with all this

```sh
# Everything at once: the checksum file covers every asset, and the signature
# covers the checksum file.
gpg --import ppkg-release.asc
gpg --verify SHA256SUMS.asc SHA256SUMS
sha256sum --check --ignore-missing SHA256SUMS

# Provenance — no key to import, nothing to trust ahead of time.
gh attestation verify ppkg-linux-x86_64.tar.gz --repo AlfaCode-Team/hkm-ppkg

# Per platform
rpm -K ppkg-0.2.0-1.x86_64.rpm            # after rpmkeys --import ppkg-release.asc
codesign --verify --strict --verbose=2 ppkg    # macOS binary
spctl --assess --type install -vv ppkg-macos-aarch64.pkg
pkgutil --check-signature ppkg-macos-aarch64.pkg
osslsigncode verify -in ppkg-windows-x86_64.msi      # or signtool verify /pa
```

---

## What is verified, and what is not

Straight, because a signing pipeline that overstates itself is worse than none.

**Verified end to end, against real artifacts, with a throwaway certificate:**

- Authenticode on the `ppkg.exe`, the `.msi` and the NSIS `-setup.exe`: signed
  with `jsign`, read back with `osslsigncode` — a different implementation than
  the one that wrote it — RFC 3161 timestamped by DigiCert's live TSA, and the
  `.msi` still reads as a valid installer database afterwards. A file tampered
  with after signing is caught.
- Developer ID signing of the macOS **binary** inside its tarball — which
  `codesign` does accept a self-signed identity for, unlike `productsign`: the
  ad-hoc signature Zig emits is replaced by a real authority, the hardened
  runtime flag is set, a trusted timestamp is applied, the archive is repacked
  with the same layout, and the binary still runs. An ad-hoc signature is
  rejected by the check, which matters because it *satisfies its designated
  requirement* and so passes a `codesign --verify` on its own.
- `rpm --addsign`, and `rpm -K` confirming the signature with only the public
  key imported.
- The detached signature over `SHA256SUMS`, verified by a third party holding
  only the public key, and failing correctly on a doctored checksum file.
- Every credential state: absent → skip and exit 0; half-supplied → error and
  exit 1; both Windows backends → error; installer certificate without a notary
  key → error.

**Not verified, and it cannot be from here:**

- **Everything `.pkg`, and Apple's notary service.** `productsign`, submission,
  stapling and `stapler validate` have never run. `productsign` cannot be
  exercised with a stand-in: it validates the identity against Apple's own
  installer policy, not merely against the certificate's extended key usage —
  a self-signed certificate carrying Apple's Developer ID Installer EKU
  (`1.2.840.113635.100.4.13`) was tried here and refused with *"Could not find
  appropriate signing identity"*. So this needs a real Apple Developer account
  and nothing less. It is the single largest untested stretch, and the one that
  matters most on macOS.

  One consequence worth knowing before the first signed release: `release.yml`
  asserts what the `.pkg` contains **after** signing and stapling, so it reads
  the bytes that actually ship. Whether `pkgutil` reads a stapled `.pkg` exactly
  as it reads an unsigned one is therefore untested. If it does not, the release
  fails loudly at that step rather than publishing something unverified — which
  is the right way round, but it is a step that has never run.
- **Azure Artifact Signing.** The token fetch and the `TRUSTEDSIGNING`
  keystore have never been exercised against Azure. The `.pfx` path through the
  same function is fully tested; what is untested is the authentication in front
  of it.
- **`dpkg-sig`**, which is not installed on the runner, so the `.deb` skips. Not
  a gap worth closing: `apt` verifies a repository's `Release` file, not a
  per-package signature.
- **Whether SmartScreen's warning actually goes away**, at any download volume.
  Nobody outside Microsoft can verify that, and nobody should claim it.
- **Any installer run on the OS it targets.** No `.pkg` has been installed from
  a signed build, and no `.msi` has met `msiexec`.
