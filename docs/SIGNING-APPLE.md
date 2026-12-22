# Apple signing for a ppkg release — the runbook

Companion to [SIGNING.md](SIGNING.md). That document explains *what* each secret is and
*why* the macOS path is the one worth paying for. This is the sequence to
execute, in order, with the commands.

Everything here is done once. After it, every release signs itself.

---

## Before you start: you will be the first person to run the second half

[SIGNING.md](SIGNING.md) is blunt about this and so is this runbook. The macOS work
splits in two, and only one half has ever executed:

| Path | Status |
|---|---|
| `codesign` on the `ppkg` binary inside the tarball | **Verified** against a throwaway certificate — real signature, hardened runtime, trusted timestamp, archive repacked, binary still runs |
| `productsign` on the `.pkg`, notarisation, stapling | **Never run.** Not once. |

The second cannot be rehearsed. `productsign` validates the identity against
Apple's installer policy rather than the certificate's extended key usage, so a
stand-in carrying Apple's Developer ID Installer EKU
(`1.2.840.113635.100.4.13`) was tried and refused with *"Could not find
appropriate signing identity"*. A real Apple Developer account is the only way
to exercise it.

So budget for the first signed release failing somewhere in steps 8–9 for a
reason nobody has seen yet. It fails loudly rather than publishing something
unverified — `release.yml` asserts what the `.pkg` contains *after* signing and
stapling, reading the bytes that actually ship — but it is a step that has never
run, and that is the honest position.

**What you get for the $99/year:** on macOS, the Gatekeeper warning genuinely
goes away. This is the one platform where signing does what people expect it to
do. (Windows is different — see [SIGNING.md](SIGNING.md), "Why an EV certificate
will not clear SmartScreen either".)

---

## 1. Enrol

[Apple Developer Program](https://developer.apple.com/programs/) — $99/year.
An organisation enrolment needs a D-U-N-S number and can take days; an
individual enrolment is usually same-day. The team name you enrol under becomes
part of the identity string in step 3, so it is what users will see.

## 2. Create **two** certificates

They are not interchangeable. Using one where the other belongs is the most
common failure on this path.

| Certificate | Signs |
|---|---|
| **Developer ID Application** | the `ppkg` binary |
| **Developer ID Installer** | the `.pkg` |

Generate a CSR once and reuse it for both:

> Keychain Access → **Certificate Assistant** → *Request a Certificate From a
> Certificate Authority* → your email, your name, **Saved to disk**.

Then at <https://developer.apple.com/account/resources/certificates/list>, add a
certificate twice — once as *Developer ID Application*, once as *Developer ID
Installer* — uploading that CSR each time. Download both `.cer` files and
double-click each to install it into your login keychain.

## 3. Read the exact identity strings

```sh
security find-identity -v -p codesigning     # the Application identity
security find-identity -v                   # both, including the Installer
```

Copy the quoted common names verbatim — for example
`Developer ID Application: AlfaCode Team (A1B2C3D4E5)`. `MACOS_SIGN_IDENTITY`
and `MACOS_INSTALLER_IDENTITY` must match these exactly, including the team ID
in parentheses.

> `-v` filters to identities with a *trusted* chain. For a real Developer ID
> that is what you want. It is also why a self-signed test certificate appears
> as "0 valid identities found" while `codesign` signs with it happily — worth
> knowing if you ever test this path with a stand-in.

## 4. Export both as `.p12`

In Keychain Access, expand each certificate, select **the certificate and its
private key together**, right-click → *Export 2 items* → `.p12`, and set an
export password. Do this twice:

- `DeveloperIDApplication.p12`
- `DeveloperIDInstaller.p12`

> **Export from Keychain Access, not `openssl pkcs12 -export`.** Modern OpenSSL
> writes a PKCS#12 with an AES/SHA-256 MAC that Apple's `security` cannot read.
> The import fails with *"MAC verification failed during PKCS12 import (wrong
> password?)"*, which sounds like a wrong password and is not. If you must use
> OpenSSL, pass `-legacy`.

## 5. Create an App Store Connect API key

Free. <https://appstoreconnect.apple.com/access/integrations/api> → **Keys** →
generate one with the **Developer** role.

Download the `.p8` **now** — Apple shows it exactly once. From the same page,
note the **Key ID** (e.g. `ABC123DEFG`) and the **Issuer ID** (a UUID).

## 6. Load all nine secrets

Base64 with `-i` and strip the newlines; a wrapped value will not survive the
round trip.

```sh
cd /path/to/your/certs
R=AlfaCode-Team/hkm-ppkg

base64 -i DeveloperIDApplication.p12 | tr -d '\n' | gh secret set MACOS_CERT_P12_BASE64 -R $R
base64 -i DeveloperIDInstaller.p12   | tr -d '\n' | gh secret set MACOS_INSTALLER_P12_BASE64 -R $R
base64 -i AuthKey_ABC123DEFG.p8      | tr -d '\n' | gh secret set MACOS_NOTARY_KEY_BASE64 -R $R

gh secret set MACOS_CERT_PASSWORD        -R $R   # prompts, nothing echoed
gh secret set MACOS_INSTALLER_PASSWORD   -R $R
gh secret set MACOS_SIGN_IDENTITY        -R $R   # "Developer ID Application: … (TEAMID)"
gh secret set MACOS_INSTALLER_IDENTITY   -R $R   # "Developer ID Installer: … (TEAMID)"
gh secret set MACOS_NOTARY_KEY_ID        -R $R
gh secret set MACOS_NOTARY_ISSUER_ID     -R $R
```

Confirm all nine arrived:

```sh
gh secret list -R AlfaCode-Team/hkm-ppkg | grep MACOS_
```

**All nine or none.** The installer certificate without a notary key fails the
release deliberately: a signed-but-unnotarised `.pkg` is refused by Gatekeeper
exactly as an unsigned one is, so it would ship looking finished and behaving
as before.

Delete the `.p12` and `.p8` files from disk once the secrets are set. They are
in the repository now, and a copy in `~/Downloads` is a liability with no use.

## 7. Trigger a signed release

Secrets are read at run time, but a published release cannot be re-cut: the
assets for `v0.3.0` are already out, and a released tag is immutable. **Cut a
new patch version** — that is the supported path and the only clean one.

Add a `## [0.3.1] - <date>` heading to `CHANGELOG.md`, set `.version = "0.3.1"`
in `build.zig.zon`, open a PR, and merge it. `auto-release.yml` reads the first
versioned heading, creates the tag itself, and chains into `release.yml`.

Do **not** delete and re-push `v0.3.0` to force a re-run. It rewrites a
published release, breaks anyone who already pinned it, and the release notes
on a tag are what users read.

## 8. Watch the run

```sh
gh run watch -R AlfaCode-Team/hkm-ppkg
```

The macOS signing happens in the Darwin jobs. What you want to see, instead of
the `SKIPPED` lines the unsigned releases print:

- `codesign` replacing Zig's ad-hoc signature on the binary
- `productsign` producing `<asset>.pkg.signed`
- `notarytool submit --wait` returning **Accepted**
- `stapler staple` then `stapler validate`

`notarytool submit` runs with `--wait --timeout 30m`, so the job blocks on
Apple's verdict rather than holding a runner indefinitely; the step passes only
on `status: Accepted`.

If Apple rejects it, **the reason is already in the CI output** — `sign.sh`
catches the rejection, pulls the submission id out of the log and fetches
`notarytool log` for you, because the submit output says only *that* it was
rejected and never *why*. To fetch it again later, by hand:

```sh
xcrun notarytool log <submission-id> --key AuthKey_ABC123DEFG.p8 \
  --key-id ABC123DEFG --issuer <issuer-uuid>
```

## 9. Verify what actually shipped

Download the published `.pkg` and check it as a user would — not as the pipeline
does, since the point is to confirm the bytes on the release page:

```sh
gh release download v0.3.1 -R AlfaCode-Team/hkm-ppkg -p 'ppkg-macos-aarch64.pkg'

pkgutil --check-signature ppkg-macos-aarch64.pkg    # names the Developer ID
spctl --assess --type install -vv ppkg-macos-aarch64.pkg   # expect: accepted
xcrun stapler validate ppkg-macos-aarch64.pkg       # ticket is attached

tar xzf ppkg-macos-aarch64.tar.gz
codesign --verify --strict --verbose=2 ppkg-*/ppkg
```

The real test is the one no pipeline can run: open the `.pkg` by
double-clicking it on a Mac that has never seen this certificate, ideally one
that did not build it. If Gatekeeper opens it without a warning, the $99 did
what it was bought to do.

---

## Known failure modes

| Symptom | Cause |
|---|---|
| *MAC verification failed during PKCS12 import (wrong password?)* | The `.p12` came from modern OpenSSL. Re-export from Keychain Access, or use `-legacy`. |
| *Could not find appropriate signing identity* from `productsign` | The Installer certificate is missing, or `MACOS_INSTALLER_IDENTITY` does not match its common name exactly. |
| `1 identity imported` immediately followed by *no identity found* | The keychain imported but never joined the search list. `sign.sh` handles this; if you hit it locally, `security list-keychains -d user -s <kc> <existing…>`. |
| `0 valid identities found` but `codesign` works | `find-identity -v` filters to trusted chains. Expected with a stand-in certificate; not expected with a real Developer ID. |
| Everything prints `SKIPPED` | No secrets, or they went to the wrong repository. Check `gh secret list -R AlfaCode-Team/hkm-ppkg`. |
| Release fails on a *half supplied* error | Deliberate. A credential group partly set is a misconfigured release, not an unsigned one. |

## What this does not cover

Windows (`AZURE_*` or `WINDOWS_PFX_*`) and the GPG signature over `SHA256SUMS`
(`GPG_*`) — both in [SIGNING.md](SIGNING.md). The GPG group is free and covers every
asset at once, including the Linux packages, so it is the cheapest thing to do
after this one.
