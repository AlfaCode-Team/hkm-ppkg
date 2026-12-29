# hkm-ppkg

A Composer-compatible package manager, written in Zig.

[![CI](https://github.com/AlfaCode-Team/hkm-ppkg/actions/workflows/ci.yml/badge.svg)](https://github.com/AlfaCode-Team/hkm-ppkg/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Zig](https://img.shields.io/badge/zig-0.17-orange.svg)](https://ziglang.org)

A drop-in replacement for the Composer commands a project actually uses:
`install`, `update`, `require`, `remove`, `init`, `config`, `audit`,
`dump-autoload` and the rest — reading and writing the same files, byte for
byte, without starting a PHP process to do it.

```
Resolve a 34-vcs-repo, 71-pkg tree composer   375.6s     ppkg   1.67s
Plugin verify (one plugin, cold)   composer  250.06s     ppkg   0.45s
composer dump-autoload             composer    0.70s     ppkg   0.05s
install, warm cache                composer    6.56s     ppkg   2.18s
install, cold cache                                      ppkg  24.10s
resolve 107 packages                                     ppkg   3.40s
```

The first row is the one to look at, and the two resolutions **agree exactly** —
same 71 packages, same versions, same commit references, same content-hash.
Composer is slow there because it reads `vcs` repositories through
`api.github.com`, reaches the unauthenticated limit of 60 calls an hour partway
through the 34 of them, and falls back to cloning each one. `git ls-remote` and
`raw.githubusercontent.com` answer the same questions with no quota at all.

The second row is why this exists. It is not a faster autoloader; it is the
difference between a tool that asks Composer to re-derive a dependency graph
from 34 VCS repositories in order to reach a phpunit that was already on disk,
and one that does not.

## Install

Prebuilt binaries are attached to every
[release](https://github.com/AlfaCode-Team/hkm-ppkg/releases): Linux (x86_64,
aarch64, armv7, riscv64 — static, so one binary runs on any distribution),
macOS (Apple Silicon and Intel), Windows (x64 and ARM64) and FreeBSD (x86_64
and aarch64) — ten in all, cross-compiled from one runner and listed once in
`.github/targets.txt`, which `.github/scripts/check-targets.sh` holds the two
installers and the native packages' architecture maps to, in both directions.

```sh
# Linux, macOS, FreeBSD — installs ~/.local/bin/ppkg, no root
curl -fsSL https://raw.githubusercontent.com/AlfaCode-Team/hkm-ppkg/main/install.sh | sh
```

```powershell
# Windows — installs into %LOCALAPPDATA%\Programs\ppkg and adds it to your Path
irm https://raw.githubusercontent.com/AlfaCode-Team/hkm-ppkg/main/install.ps1 | iex
```

> **Installing a project on Windows is refused — for want of evidence, not of
> code.** The install path is implemented: `.bat` launchers beside
> `vendor/bin/*`, `config.bin-compat` honoured for all four values, `scripts`
> through `cmd.exe`, `;` in `PATH`, and the project root resolved through
> ntdll. The launcher bodies are checked against Composer's own
> `BinaryInstaller` output in a committed corpus, and the identical
> `bin-compat: full` branch is diffed byte for byte against Composer on Unix.
> But not one line of it has ever been EXECUTED on Windows, and cross-compiling
> for two Windows targets is not a run — so `install` and `update` are blocked
> there, and the byte-identical-tree claim below is a claim about Linux, macOS
> and FreeBSD. The read-only commands work. Use Composer on Windows until
> somebody runs this on a real machine and downgrades the block.

Both installers check the download against the release's `SHA256SUMS` and
install nothing on a mismatch. Pin a release with `--version v0.2.0`
(`-Version v0.2.0` in PowerShell) and choose the directory with
`PPKG_INSTALL_DIR`. Re-running either one upgrades in place, which is also what
`ppkg self-update` tells you to do.

### Or an OS-native package

Every release also carries installers for the systems that have one, built from
the very archives above — the binary inside a package is byte-identical to the
one in its tarball, which `.github/scripts/inspect-packages.sh` asserts before a
release gets so much as a checksum file.

| System | Asset | Installs | Command |
|---|---|---|---|
| Debian, Ubuntu | `ppkg_<version>_<amd64\|arm64\|armhf\|riscv64>.deb` | `/usr/bin/ppkg` | `sudo dpkg -i ppkg_*.deb` |
| Fedora, RHEL, openSUSE | `ppkg-<version>-1.<x86_64\|aarch64\|armv7hl\|riscv64>.rpm` | `/usr/bin/ppkg` | `sudo rpm -i ppkg-*.rpm` |
| macOS | `ppkg-macos-<x86_64\|aarch64>.pkg` | `/usr/local/bin/ppkg` | double-click, or `sudo installer -pkg ppkg-*.pkg -target /` |
| Windows (per-user) | `ppkg-windows-<x86_64\|aarch64>-setup.exe` | `%LOCALAPPDATA%\Programs\ppkg`, and adds it to your `Path` | double-click |
| Windows (per-machine) | `ppkg-windows-x86_64.msi` | `C:\Program Files\ppkg`, and adds it to the system `Path` | `msiexec /i ppkg-windows-x86_64.msi` |

Three things to know before you reach for one:

- **No platform signature yet.** No Authenticode certificate, no Apple Developer
  ID, no GPG key on the `.deb` or `.rpm`. So Windows SmartScreen will warn, and
  macOS Gatekeeper will refuse a downloaded `.pkg` until you clear the quarantine
  flag (`xattr -d com.apple.quarantine ppkg-macos-aarch64.pkg`) or
  right-click → Open. The pipeline that signs all of these is wired and tested;
  what it is waiting on is certificates, which are a purchase and a key-custody
  decision rather than a code change — [docs/SIGNING.md](docs/SIGNING.md) records
  which ones, what each costs and what each actually buys.

  What you *can* verify today, on every asset and with no key to import first,
  is **build provenance**: GitHub signs a statement that these exact bytes came
  out of this repository's release workflow at this commit.

  ```sh
  gh attestation verify ppkg-linux-x86_64.tar.gz --repo AlfaCode-Team/hkm-ppkg
  ```

  Neither Windows nor macOS reads that, so it removes no warning — but it is a
  stronger claim about origin than a checksum, and it covers all ten platforms.
  `SHA256SUMS` covers every asset as well, and both install scripts check it.
- **There is no apt or dnf repository.** These are files to download, not a
  source to add, so `apt upgrade` will never move ppkg. Upgrading means
  installing the next release's package, or using the shell installer, which
  does upgrade in place.
- **No ARM64 `.msi`.** The MSI is built with `wixl`, whose only targets are x86
  and x64. On Windows-on-ARM use the `-setup.exe`, which NSIS builds for both.

A pre-release sorts below its release in both package managers, so the version
in a `.deb` or `.rpm` name is spelled with `~`: `0.2.0-rc.1` is published as
`ppkg_0.2.0~rc.1_amd64.deb`. SemVer and dpkg disagree about what follows a
hyphen, and `~` is the spelling both agree sorts first.

### Or build it

`zig build -Doptimize=ReleaseSafe` puts the binary in `zig-out/bin/ppkg`.

## Verified against Composer, not against its documentation

Two claims here are checked mechanically, because "looks right" is not a
property a package manager can be shipped with:

- **The autoloader is byte-identical.** All five generated files match
  `composer dump-autoload` exactly, with and without `-o`, across 107 packages
  and 6176 classmap entries. That required reproducing Composer's *two*
  different package walk orders (`files` sorted with the root last; PSR-4/0 and
  classmap reversed with the root first), its `sortPackages` weighting, and
  `strnatcasecmp` ordering — none of which are documented, and each of which
  produces a file that looks fine and loads a different class.
- **The constraint algebra is checked differentially.** **18,716** recorded
  `(version, constraint, answer)` rows, evaluated by `Composer\Semver\Semver`
  itself, across `src/testdata/semver_corpus.json` (6,046) and
  `src/testdata/version_parse.json` (12,670 — the two overlap on 9 pairs), run
  as unit tests that report their own tally and fail on any disagreement a
  divergence has not been declared for. It
  found four bugs that reviewing the code did not: `~1.2`'s upper bound,
  branch-alias padding, `X.Y.x-dev` being an exact match rather than a range,
  and a bare `1.0` being an exact pin rather than a series.
- **The interval algebra is checked the same way.** 37,533 rows of
  `Composer\Semver\Intervals` — `get`, `compact`, `isSubsetOf`,
  `haveIntersections` — plus `Semver::matches` and the `Bound` sentinels, in
  `test/parity/intervals/intervals_corpus.json`. It found a fifth bug the first
  corpus could not: `^` and `~` on a branch-alias operand (`^1.x-dev`) computed
  the wrong upper bound, 121 rows wrong, now 0. It also settled that
  `Semver::satisfies` and `Intervals::haveIntersections` are different questions
  — they disagree on 292 of 11,307 pairs — so swapping one for the other is
  wrong in both directions.
- **`content-hash` is checked the same way.** 201 real composer.json files
  paired with the answer from `Locker::getContentHash`. That field is an md5
  over PHP's `json_encode($data, 0)`, so a defensible encoder is still a wrong
  one: escaped slashes, `\uXXXX` with surrogate pairs, `{}` encoding as `[]`,
  and objects keyed `0..n-1` encoding as arrays all have to be exactly right.
- **Platform checking agrees with `composer check-platform-reqs`** on a
  107-package tree — the same 18 distinct requirements, and the same two
  satisfied by a polyfill rather than by the runtime.
- **The lock it writes is byte-identical to Composer's.** `hkm ppkg update`
  matched `composer update` exactly on five differently-shaped projects, 76 real
  locks re-render unchanged, and Composer installs from a lock this wrote
  without reporting it out of date. Getting there meant matching things no
  documentation mentions: `ArrayDumper`'s key order, `source`/`dist` field
  order, `notification-url` coming from the REPOSITORY rather than the package,
  and `homepage: ""` vanishing because `ArrayLoader` guards it with PHP's
  `empty()`. One of those facts has already gone stale once: `published-time`
  used to be dropped, Composer 2.11 gave the loader a property for it, and
  nothing but re-running the comparison would have said so.
- **`composer.json` edits are byte-identical.** 1920 operations that
  `Composer\Json\JsonManipulator` itself applied to 109 real manifests, stored
  as the minimal splice between input and output, live in
  `src/testdata/jsonedit_corpus.json`. That is the property `require` and
  `remove` depend on: an edit changes one line of a file a human wrote, rather
  than reformatting it into a diff nobody can review.
- **Composer's generated path expressions are reproduced.** 832 rows from
  `Filesystem::findShortestPathCode` and `findShortestPath`, in both their
  modes. They decide what `$baseDir` is in every generated autoload file and
  what a `vendor/bin` launcher includes — and once `config.vendor-dir` moves the
  tree, the answer stops being the constant it looks like.
- **`require`, `remove`, `bump` and `init` produce the same file Composer
  does.** Checked operation by operation against `composer require`,
  `composer remove`, `composer bump` and `composer init -n` on the same inputs,
  manifest and lock both. `init` is checked twice over: 48 non-interactive
  invocations diffed byte-for-byte against `composer init -n`, and the guided
  flow driven through a real pty with the same keystrokes as `composer init`.
- **`audit` finds the same advisories, and the same malware.** Same 9 CVEs, same
  severities, same order as `composer audit --locked` on a deliberately
  vulnerable tree, and a package on Packagist's malware list now exits 1 as
  Composer does. Note the default source: like Composer, `audit` reads the
  INSTALLED set (`vendor/composer/installed.json`) and reads the lock only with
  `--locked`.
- **A non-GitHub `vcs` repository produces the same lock AND the same tree.**
  Checked against a self-hosted git remote: `composer.lock` byte-identical
  (including the commit `time`, which is the author timestamp in UTC), and
  `vendor/` file-for-file identical.
- **`artifact` and `package` repositories are byte-identical too.** A directory
  of a zip and a tarball plus an inline definition: same lock, same `vendor/`,
  same `installed.json` — including that an artifact records a sha1 and no
  `reference`, and that a `package` entry records neither.
- **A `path` repository's `options` are read, and so is the version a path
  package gets when nothing declares one.** All four keys `PathRepository`
  honours — `versions`, `symlink`, `relative`, `reference` — plus the three
  other things that decide the entry: `COMPOSER_ROOT_VERSION` when the package
  shares the project's git HEAD, the branch of the repository the package
  merely SITS IN when it has none of its own, and `dev-main` when there is no
  git at all. Eight shapes in `test/parity/path-options/`, each tool writing
  its own lock and then installing it. The GUESS itself — what `VersionGuesser`
  makes of a git checkout — is nine more shapes in `test/parity/path-version/`:
  `dev-<full branch name>` while a branch is checked out (the whole ref, so
  `feature/x` is `dev-feature/x`), the tag verbatim when HEAD is detached on
  one, `dev-<sha>` when it is detached on none, and `dev-main` with no git.
  That suite exists because five of its nine disagreed: the detached cases are
  the ones every git submodule is in, and the kernel's own
  `phpshots/bind-it 0.1.4` is an annotated tag whose objects are packed, which
  made that project's committed lock impossible for this tool to reproduce.
  `dist.reference` is
  `sha1($json . serialize($options))`, so every option key is in it whether the
  installer reads that key or not — which is why PHP's `serialize()` had to be
  reproduced, numeric-string array keys included.

- **Offline mode means the same thing.** `COMPOSER_DISABLE_NETWORK` refuses
  every request rather than making it, and — exactly as in Composer — that
  stops requests, not work: a resolve whose metadata is cached still writes a
  lock and an install whose archives are cached still builds `vendor/`.
  Twenty-one rows in `test/parity/offline/`, whose fixture repository stays up
  for all of them, so a refusal there cannot be a reachability failure. Eleven
  are the truthiness table, because Composer's call site is `(bool)
  Platform::getEnv(...)` and not the `getBoolEnv()` beside it: `""` and the
  single character `"0"` are the only false values, so
  **`COMPOSER_DISABLE_NETWORK=false` turns offline mode ON**, as do `no`,
  `off`, `00` and a single space. `prime` is honoured as the one value that
  still permits a git mirror sync, measured against a local `git daemon`
  rather than read off the condition.

- **`validate` reports what `composer validate` reports, sentence for
  sentence.** Not a subset of it: the SPDX licence checks (including expressions
  such as `(MIT OR Apache-2.0)`, and all three forms of Composer's deprecation
  advice), the schema's type, pattern, enumeration, URL and email checks, the
  link checks, `ValidatingArrayLoader`'s errors and its unbound- and
  exact-constraint warnings, and `ConfigValidator`'s own set down to a duplicate
  JSON key and the line it is on. Seventy-eight rows in
  `test/parity/validate/`, each comparing the exit status and the SET of problem
  sentences, nine of them negative controls that must report nothing.
  Two things are worth knowing about the exit codes, because neither is in the
  documentation: a fault the lax schema refuses — a bad `homepage`, a
  non-string `description`, an unparseable constraint — ends `composer validate`
  at **1** with a thrown exception and no report at all, and only three faults
  are publish errors (a missing `name`, a missing `description`, an unknown
  top-level key). ppkg answers both the same way.
  Two deliberate differences: ppkg's URL and email checks are approximations
  that can accept what Composer refuses and never the reverse, so they cannot
  refuse a manifest Composer accepts; and findings Composer does not have at all
  — a psr-4 prefix pointing nowhere, an `autoload.files` entry that is missing,
  a project with no lock — are printed as NOTES and counted in neither bucket,
  so they never move the exit code.

- **`extra.installer-paths` places packages exactly where Composer's
  `composer/installers` places them.** Same tree under `web/app/`, same
  `install-path` in `installed.json`, and the same `$baseDir`-anchored rules in
  all five autoload files — that last one is what breaks if the anchor is
  wrong, silently, for every package that lives outside `vendor/`.
- **`archive` produces the same CONTENTS as `composer archive`**, in zip and
  tar.gz, over the same `.gitignore` and `archive.exclude` filtering. Not the
  same bytes — a zip stores a timestamp per entry — so the check is that both
  archives extract to identical trees.
- **`create-project` produces the same project.** Compared against
  `composer create-project` on the same package: identical after each has run
  its own `install`.
- **Mercurial and Subversion produce the same lock and the same tree.** Checked
  against real `hg` and `svn` repositories with tags and a trunk:
  byte-identical `composer.lock` — including each tool's own `time` quirk, which
  is NOT the same quirk — and a `vendor/` identical except that Composer's
  source install leaves a `.hg` / `.svn` directory behind and this one does not
  — git is the one that DOES leave a working copy, because `--prefer-source`
  exists so that a dependency can be edited and diffed in place. A bare
  `"type": "vcs"` pointed at either produces the same answer as the explicit
  type.
- **`lib-*` versions match `composer show --platform` exactly** — the same 31
  libraries with the same versions on this machine, from a port of Composer's
  whole `PlatformRepository` switch. The verdicts agree too, including a
  provided alias (`lib-dom-libxml` "provided by lib-libxml") and the decisive
  rejection of `lib-icu ^70` against an ICU of 78.3.
- **The whole vendor tree is byte-identical, `vendor/bin` included.** `diff -r`
  against a Composer-built tree reports nothing, on projects with binaries, with
  path repositories, and with `include-path`. Reaching that meant reproducing
  the four different shapes `BinaryInstaller` emits — a shell proxy for a
  non-PHP target, a PHP proxy, the same plus the PHP<8 stream wrapper, and
  PHPUnit's two extra workarounds — and it meant this tool keeping no bookkeeping
  file of its own anywhere under `vendor/`.
- **The loader is generated, not borrowed.** `vendor/autoload.php` and
  `autoload_real.php` come from the same templates `AutoloadGenerator`
  interpolates, every conditional included: the `$files` block, the
  `include_paths.php` block, `platform_check.php`, `setClassMapAuthoritative`,
  `setApcuPrefix`, `setUseIncludePath` and the prepend flag. `ClassLoader.php`
  and `InstalledVersions.php` are Composer's own MIT source, embedded with its
  licence — so an install on a machine that has never had Composer produces a
  working tree.
- **A partial update moves what was named and nothing else.** `update psr/log`
  on a tree holding an older `monolog/monolog` leaves monolog exactly where it
  was — the same answer `composer update psr/log` gives, checked side by side.

## Will it handle YOUR project?

Ask it:

```sh
ppkg compat        # or: hkm ppkg compat
```

It reads composer.json and reports anything it cannot honour, before touching
a file. `install` and `update` run the same audit and refuse rather than
proceed when the answer would be wrong-but-plausible — a `vcs` repository
resolved by silently taking the packagist package of the same name is the case
that motivated it.

A finding **blocks** when proceeding produces a wrong answer that looks right
and **warns** when the result is merely incomplete.
`--ignore-unsupported` downgrades a block, for an operator who knows their
`vcs` entry is a mirror.

Across the 48 composer.json files in the workspace this was developed against —
the kernel, its bundled packages, every plugin and every project — the audit
reports **46 fully compatible, 2 with a caveat, 0 blocked**. Both caveats are
`config.allow-plugins` on a tree with no `vendor/` yet; run `compat` against an
installed tree and it names each plugin and says what that specific plugin
would have done.

## Does an existing Composer project still work?

Yes, in both directions, and it is checked rather than asserted:

- `vendor/` built by this package is **file-for-file identical** to
  `composer install`'s, on Linux, macOS and FreeBSD. That includes every
  generated autoload file, the `vendor/bin` launchers, `installed.json` and
  `installed.php`. It is not a claim about Windows, where the install path is
  implemented but has never been run — see the note under [Install](#install).
- `composer install` on a tree this built reports **"Nothing to install, update
  or remove"** and rewrites none of it.
- The kernel's own 389-test suite passes through a `vendor/` this produced, as
  does a 60-test plugin suite whose tree came from 34 `vcs` repositories.
- `composer.json` survives a `config` set-then-unset **byte-identically**.
- **`install` refuses a lock that no longer answers `composer.json`**, which is
  what `composer install` does and what this did not do until 2026-12-27. A
  requirement the lock has never heard of, or one it holds at a version the
  manifest has since ruled out, stops the install with Composer's own sentence
  and **exit 4**:

  ```
  $ ppkg install
  ▲ The lock file is not up to date with the latest changes in composer.json. …
  ■ composer.lock does not answer composer.json, so there is nothing safe to install.
  │  - Required package "psr/container" is not present in the lock file.
  └  nothing installed                                                  # exit 4
  ```

  Both halves of Composer's check are measured and reproduced, and they are
  independent: a `content-hash` that has merely moved is a **warning** and
  exit 0 on both sides, while a requirement the lock cannot answer is refused
  even when the hash has been hand-corrected so nothing warns at all.
  `--no-dev` does not ask about `require-dev`, measured and matched. `--dry-run`
  is not an exemption. A lock with no `packages-dev` key at all is a different
  fault with a different code — measured, Composer refuses it in **every** mode,
  with `--no-dev` and with no `require-dev` in the manifest, exits 1 and on a
  fresh tree installs nothing — so it is reported as the missing section rather
  than as every dev package being absent one by one.
  The other half is whether the TREE answers the lock, which `install` did not ask
  either until 2026-12-30: it judged a package current from its own record in the
  cache and never read `vendor/composer/installed.json`, the file Composer
  compares a lock against. A tree something else had put back at an older version
  was reported `already current`, left alone, and then had its `installed.json`
  rewritten from the lock — so the metadata named a version the files were not,
  and `audit`, which reads the tree, called it fixed.
  `--download-only` belongs to the same question and was wrong in the same way
  until 2026-12-30: it ran the placement loop and stopped after it, leaving every
  package unpacked in `vendor/` with no `installed.json` to describe it, no
  autoloader to load it and no record that it was there. Composer downloads and
  stops before executing a single operation, and dispatches `post-install-cmd`
  anyway — both measured, both matched now.
  `test/parity/install-lock/run.sh` is the side-by-side, 67 rows and no declared
  divergence among them; with the lock-against-manifest check removed it fails on
  12, with the `installed.json` clause removed on 4 more, and with
  `--download-only` placing files again on 4 others.

## What it does not do

Stated plainly, because a package manager that overstates its coverage is worse
than one that does less:

- **`--strict-psr` without `-o` is accepted here and REFUSED by Composer.**
  `composer dump-autoload --strict-psr` exits 1 with "--strict-psr mode only
  works with optimized autoloader" unless `--optimize`, `--classmap-authoritative`,
  `config.optimize-autoloader` or `config.classmap-authoritative` is in play.
  ppkg's scan does not need the optimized pass, so it runs and answers. It warns
  when it does, because the same CI step passes here and fails under Composer.
- **A usage error exits 2 here and 1 under Composer.** An unknown option, a
  missing option value or an unknown subcommand exits 2 from every ppkg
  command; Symfony's console exits 1. Two codes carry more than one, and a
  wrapper that wants to tell "you typed it wrong" from "the answer is no" can.
  The cost is a collision wherever Composer gives 2 a meaning of its own inside
  a command: `check-platform-reqs` returns 2 for an ABSENT requirement — which
  ppkg matches — so a 2 from that command is ambiguous. Composer's meaning wins
  inside the command; the usage code was left as it is.
- **`-q` silences the frame, not the machine-readable output.** Composer's `-q`
  sets its IO to QUIET and prints nothing at all: `show -N`, `show -f json`,
  `licenses -f json`, `outdated -f json` and even `--version` are silent under
  it. ppkg silences its own framed output and still writes those. (Composer is
  not uniform either — `composer config -q --list` prints its whole list — so
  neither tool means exactly "silent"; they differ about which way round.)
- **An unknown option on a script is refused, not dropped.** `ppkg test` runs
  the `test` script, as `composer test` does. But Composer's script command
  calls `ignoreValidationErrors()`, so an option its definition does not carry
  aborts the bind and takes every argument from it on with it:
  `composer test --filter=X y` runs the script with NO arguments and exits 0.
  ppkg exits 2 and names the spelling that works, `ppkg test -- --filter=X y`,
  which both tools read the same way. A script that quietly receives none of
  its arguments is the worst of the four states in Part 4 of
  `docs/COMPOSER-PARITY.md`, so it is not reproduced.
- **`ppkg help` with no argument is the command INDEX.** Composer's describes
  its own `help` command, and lists the commands under `composer list`. Here the
  two screens are one, so `ppkg help`, `ppkg --help`, `ppkg -h` and `ppkg list`
  all print the index, and `ppkg help <command>` prints that command's own
  arguments, options and notes.
- **`--format` on `help` and `list` prints Symfony's descriptor, in all four
  shapes.** `txt` is the screen; `json`, `xml` and `md` are the same three
  documents `composer help <command> --format=…` and `composer list --format=…`
  hand a script or a docs build. JSON is
  `{name, description, usage, help, definition, hidden}`, with
  `definition.arguments` and `definition.options` keyed by name and carrying
  `shortcut`, `accept_value`, `is_value_required`, `is_multiple` and `default`;
  XML is `<command id name hidden>` over `<usages>`, `<description>`, `<help>`,
  `<arguments>` and `<options>`, with `shortcut` and `shortcuts` split apart and
  `<defaults>` present only where a value is accepted; markdown is the
  underlined heading, `### Usage`, `### Arguments` and `### Options` with
  Symfony's five bullets, `Is negatable` among them. **That is a shape claim,
  not a byte claim** — the elements, their order, their nesting and their
  attributes are Symfony's, so a consumer reads either tool without a change,
  while the values are this tool's own descriptions and option sets. All three
  are rendered from one derivation, so they cannot disagree about a fact, and
  `test/parity/help-xml-md/` fails if they ever do.
  `usage[0]` says `[options]` where Composer enumerates every option in the
  synopsis, and PHP's `json_encode` escapes `/` as `\/` where this does not;
  an empty `arguments` map IS encoded as `[]`, as PHP encodes one, so a consumer
  indexing it never meets two types; the markdown ends with a trailing newline
  where Composer's ends without one; and `commands` is in this tool's own
  workflow order where Composer sorts, the sorted list being
  `namespaces[0].commands` and the markdown index. A project script has a
  descriptor in every shape too.
  **The spelling of the default is Symfony's `txt`, not `show -f`'s `text`** —
  `composer list --format=text` exits 1 as well.
- **`--raw` and `--short` are honoured on `help` and `list`.** `--raw` on the
  command index prints the bare `name  description` table and nothing else — no
  banner, no global options, no headings — and on `help <command>` the same five
  sections with no frame drawn around them. `--short` describes each command by
  its name, description and aliases alone, dropping the synopsis with the
  definition it summarises; it reaches `--format=json`, `xml` and `md` only,
  which is the only place Composer honours it either (MEASURED: `composer list
  --short` is byte-identical to `composer list`, because Symfony's text
  descriptor never reads the option). One divergence, in this tool's favour:
  **Composer's `--raw` mangles the usage line of every command with a
  positional** — `composer help show --raw` prints `show [options] [--] [\ [\]]`,
  because `strip_tags` eats `<package>` and `<version>`. This prints the line.
- **`outdated --format json` on an empty tree prints an object, not `[]`.**
  Composer fills its view data only for a package type it actually has, so with
  nothing installed `--format json` encodes an empty array; with one up-to-date
  package and `--outdated` it is back to `{"installed": []}`. ppkg always prints
  the object. `show --format json` on an empty tree agrees.
- **A dependency tree is always drawn in ASCII.** Composer draws `|--` and
  `` `-- `` when its output is piped and `├──`/`└──` when it is a terminal;
  ppkg always draws the piped form, on `why --tree`, `prohibits --tree` and
  `show --tree`. The library cannot ask whether the host's stdout is a tty —
  that is the host's business — so it never changes its mind about the
  drawing. A piped ppkg tree is byte-identical to Composer's; one on a
  terminal is the same tree in ASCII.
- **`ppkg why` and `ppkg prohibits` name ppkg in their suggestions.** Where
  Composer says ``run `composer why acme/c` ``, ppkg says ``run `ppkg why
  acme/c` `` — the sentence is Composer's, the command is the one you are
  running. (The audit summary still says `composer audit`, which is the
  opposite choice; the two were made at different times.)
- **`ppkg prohibits <pkg> <version>` answers from the installed tree alone.**
  When the version you ask about is not installed, Composer looks it up in your
  repositories and folds what it finds into the answer — so its tree can carry
  a node for that version's own unmet requirements. ppkg warns that the answer
  is partial and shows the part it can see, without a network call.
- **`ppkg update -i` prints the package list instead of completing it.**
  Composer's prompt is a Symfony autocompleter: it prints the same
  `  [acme/dep] 1.0.0 => 1.3.0` lines above the question, then tab-completes a
  name against them. ppkg prints the lines and also accepts the row's number,
  since it has no completion to offer. It can only list packages a `composer`
  repository serves, for the same reason `outdated` can — one from an inline
  `package` entry, a `path`, an `artifact` or a `vcs` has no "latest" to compare
  against. The list says how many it could not check rather than implying they
  are current.
- **`ppkg bump` does not follow a `branch-alias`.** For a package locked to a
  `dev-` branch, Composer reads `extra.branch-alias` and raises the constraint
  to the aliased version; ppkg leaves it alone. A branch has no numeric floor of
  its own, and the alias is a claim the package makes about itself.
- **`ppkg search` queries packagist alone.** Composer searches the installed
  set, the platform and every repository the project declares. A package that
  only a private Satis serves cannot be found through `search` here, though
  `require`, `install` and `browse` all reach it.
- **`ppkg show <package>` prints the licence IDENTIFIER, not its SPDX name.**
  The detail view is otherwise byte-identical to Composer's, in text and in
  `--format json`. Composer resolves `MIT` through `composer/spdx-licenses` to
  `MIT License (MIT) (OSI approved) https://spdx.org/licenses/MIT.html#licenseText`,
  and to a `{name, osi, url}` object in JSON; ppkg prints `MIT`, which is the
  fallback Composer itself takes for an identifier that table does not know.
  Carrying the table would mean vendoring 727 entries of SPDX list data.
- **`ppkg show --available <package>` and `show --all <package>` are refused.**
  Those two are the repository-wide detail view: the `versions` line carries
  every release the declared repositories offer — `dev-master, 3.x-dev, * 3.0.2,
  3.0.1, …` — and the package need not be installed at all. The installed detail
  view (`show <package>`) and the platform one (`show -p <name>`) both work, and
  so do `show --available` and `show --all` without a name.
- **`ppkg show --platform` lists no `composer` package.** It reports
  `composer-runtime-api` and `composer-plugin-api`, which are compatibility
  constants, but not `composer` itself: that one is a claim about which Composer
  is running, and none is. A project requiring `"composer": "^2.0"` therefore
  resolves here where Composer would check its own version.
- **`ppkg show --platform` and `show --all` print ppkg's own list layout.**
  Composer aligns three columns; ppkg frames the rows. `--name-only` is bare in
  both, because that one is read by programs. `show --available` prints names
  only, which is Composer's own choice for that mode — and it cannot enumerate a
  `vcs`, `hg` or `svn` repository, so it says how many it skipped rather than
  implying the list is complete.
- **`ppkg show --self` works only with `--name-only`.** Composer prints the ROOT
  package's detail view; this prints the root's name and refuses the rest. The
  view is the same one `show <package>` now prints, but its `versions` line is
  the GUESSED root version, and ppkg's guess already differs from Composer's in
  cases `test/parity/p7-rootversion/` records — so the view would inherit a
  divergence rather than add one of its own.
- **`ppkg status` exits 1 in a project with no lock; `composer status` exits 0.**
  Composer's `status` reads the installed set rather than the lock, so matching
  it is not the one-line change it looks like, and guessing which source to read
  is how you get a confidently wrong answer. Measured and declared, not yet fixed.
- **Three options are refused rather than silently ignored.**
  `run-script --timeout` (Composer accepts it; nothing here stops a script that
  overruns), `clear-cache --gc` (Composer expires three cache directories by
  their own TTLs; this keeps those roles in one cache root, with the install
  record in it), and a `config.policy` custom filter list carrying `sources`.
  Each exits non-zero with its reason, which is the honest answer when the
  capability is missing; accepting the flag and doing nothing is not. These
  three are now the whole list: `list --raw`, `list --short` and `help --raw`
  were refused on the same grounds until the frame pass of 2026-12-26, which
  gave the output frame something to switch.
- **Two positionals are `is_required: true` here and `false` in Composer's own
  descriptor.** `completion <shell>` and `create-project <package>`, in all
  three shapes. In both cases ppkg's metadata is the more truthful one:
  `composer completion` with no shell exits 2 all the same. Pinned as rows of
  `test/parity/help-json/` and `test/parity/help-xml-md/`.
- **`util.absPath` resolves a relative path against `$PWD`, where Composer uses
  `getcwd()`.** Deliberate: a shell that followed a symlink into a tree reports
  the path the user walked, and an install recording the `getcwd` form writes an
  `install-path` into `installed.json` that the user cannot recognise. The cost
  is that a CALLER which changes directory without updating the variable — a
  Python `subprocess(cwd=…)`, a Go or Node wrapper, a CI harness — makes every
  command act on whatever `$PWD` still names, silently and with no error.
  `ppkg -d DIR` and `ppkg global` both set the variable alongside the process's
  own directory, so the tool's own paths are consistent; an external launcher
  must set `PWD` too, or unset it, in which case the process directory is used.
  Measured the hard way: a test harness spawned with `cwd=` alone had `ppkg
  archive` pack the repository the harness was launched from.
- **`audit` takes a positional path and Composer refuses one.** `composer audit`
  accepts no arguments; here a directory argument audits that directory.
- **Repository order is honoured WITHIN a kind, not across kinds.** A project's
  `composer` repositories are searched in the order it declares them, with
  packagist last, and `only` / `exclude` / `canonical` are applied. But the
  pool is still assembled kind by kind — path, then `package`/`artifact`, then
  `vcs`, then `composer` — whereas Composer uses one global declaration order.
  So a project that declares a `composer` entry BEFORE a `vcs` entry, and whose
  two entries both publish a package of the same name, gets this tool's answer
  rather than Composer's. Declaring the same name twice across two kinds is the
  only way to notice.
- **A Composer 1 repository is REFUSED rather than read.** A `composer` entry
  serving the old `providers` / `providers-url` layout — Satis 1, an unmigrated
  private mirror — is read by Composer and refused here, because reading it as
  empty would send every one of its packages to packagist instead and produce a
  lock that looks ordinary and points somewhere else. The refusal happens at
  `resolve`, and `compat` does NOT predict it: the layout is only visible in the
  served `packages.json`, and `compat` answers from the manifest without
  touching the network. So a project with a v1 repository passes `compat` and is
  then refused.
- **The solver is not Composer's.** Composer runs a CDCL SAT solver. This is a
  backtracking search with a most-constrained-first heuristic and a step budget,
  and it reports `exhausted` as an outcome *distinct* from `unsatisfiable` —
  because it can give up on a problem that does have a solution, and answering
  "impossible" when the honest answer is "I stopped looking" is the one failure
  mode a resolver must not have.
- **Composer PLUGINS run, through a shim, and refuse rather than half-run.** A
  plugin is a PHP class handed Composer's own object graph — `Composer\Composer`,
  `InstallationManager`, `RepositoryManager`, `IOInterface` and the package model
  under all of them — and it may call anything on it. Running one means either
  depending on `composer/composer` (which makes a Composer replacement require
  Composer) or shipping a shim of that graph, which works until a plugin reaches
  a method the shim lacks and then fails PART WAY THROUGH, having already written
  some of its output.

  The second route is now built, and it is built to fail CLOSED. A PHP host
  (`src/res/plugin/host.php`) loads a shim of the object graph, and every
  question only ppkg can answer — a config value, an install path, the whole of
  `Composer\Semver\Intervals` and the constraint object model — goes back to the
  Zig side over a line-delimited JSON bridge rather than being answered by PHP.
  Any member the shim does not implement throws `Ppkg\UnsupportedApi` **naming
  itself**, which stops the run before the plugin can write anything, and a
  preflight pass tokenises each installed plugin and refuses it up front with the
  list of classes and methods it would have needed. The shim's surface is
  generated from its own source and a test fails the suite when the generated
  table goes stale: 42 classes, 403 methods, 71 constants, 37 members refused by
  name. `phpstan/extension-installer` and
  `dealerdirect/phpcodesniffer-composer-installer` come out runnable;
  `cweagans/composer-patches`, `php-http/discovery` and `composer/installers`
  come out refused, each with the missing members named.

  `ppkg install` and `ppkg update` run it. The install builds a state document,
  starts the host, and the host spans the autoload dump: it pauses after the
  `pre-autoload-dump` listeners, asks ppkg to dump, and carries on — so
  `pre-autoload-dump` really does fire before the autoloader is written and
  `post-autoload-dump` after it, with the SAME plugin objects on both sides. One
  process, because two would call `activate()` twice and throw away whatever the
  plugin put in `$this`. A plugin's `setAutoload`, `setDevAutoload` and
  `setExtra` are read back off the bridge and applied to the root package before
  the dump, so a rule a plugin adds reaches the generated files.

  `test/parity/plugins/` is the evidence, and it is the real `composer` beside
  the real `ppkg`: a fixture plugin's added `psr-4` rule reaching
  `autoload_psr4.php` and a class loading through it, every generated file,
  `diff -r` over both vendor trees, the exact event order under `install` and
  under `update`, all five states of `config.allow-plugins`, `--no-plugins`, and
  `phpstan/extension-installer` off packagist producing a byte-identical
  `GeneratedConfig.php`. 53 rows, no difference.

  A plugin the shim cannot serve is still REFUSED before the install starts, and
  `compat` still names it: which plugins are installed, which the project
  allowed, and what each specific one would have done —
  `cweagans/composer-patches` leaves packages unpatched — rather than a generic
  "plugins are not loaded" that no reader can act on. `--ignore-unsupported`
  installs anyway, saying what the tree will be missing.

  Five divergences in the shim are deliberate and will not change
  ([R14](docs/COMPOSER-PARITY.md#r14--divergence-is-declared-in-the-readme-before-it-is-discovered)):
  `IOInterface` does **not** extend `Psr\Log\LoggerInterface`, because shipping a
  copy of PSR-3 would put a second definition of those interfaces in a tree that
  very likely already has one; `VersionParser::parseConstraints` returns a
  `PpkgParsedConstraint` — a handle, not a `MultiConstraint` — so every
  `ConstraintInterface` method behaves the same while `instanceof MultiConstraint`
  and `getConstraints()` do not; and a plugin that writes to `STDOUT`
  directly corrupts the bridge, because the host's own replies travel on that
  stream. `echo` and `print` are safe — each plugin call runs inside an output
  buffer and whatever it printed is forwarded as an `io.write` — but a direct
  stream write bypasses the buffer and is **not prevented**, because replacing
  the process's stdout would leave a PHP fatal nowhere to go. It is DETECTED
  instead: the Zig side stops the run on the first line that is not a bridge
  request, quoting that line and saying what causes it, rather than guessing
  where the next request begins.

  The last two are about WHEN plugins run and what they can reach. ppkg runs
  them after the tree is placed, so a plugin cannot move or re-download a
  package the way Composer's `PackageEvents` let one do — the dump is the first
  thing a plugin can still change, and that is the point the host is built
  around. And `ProcessExecutor::execute` has **no timeout**, where Composer's
  defaults to `config.process-timeout` (300s): a plugin that shells out to
  something that hangs hangs the install, rather than being cut off.

  The one exception is `composer/installers`, because a wrong LOCATION is a
  broken tree rather than a tree with something missing. Its root-package
  mechanism, `extra.installer-paths`, is pure data and is implemented natively
  and verified byte-for-byte. Its built-in per-framework table (a hundred PHP
  classes, several with their own name inflection) is not, and a project relying
  on it is BLOCKED rather than silently misplaced.
- `auth.json` credentials cover every scheme Composer has: `github-oauth`,
  `gitlab-token`, `gitlab-oauth`, `bitbucket-oauth`, `http-basic`, `bearer`,
  `custom-headers` and `client-certificate`, from the four sources Composer
  reads in Composer's precedence order. What is not covered is any INTERACTIVE
  prompt — a missing credential fails and says which host it was for, rather
  than asking.

  Two of those are worth a note. `custom-headers` are sent verbatim, and a line
  that is not a header is dropped rather than turned into a malformed request.
  `client-certificate` cannot go through `std.http.Client` at all — Zig's TLS
  client has no field for one — so a host configured with a certificate is
  fetched through `curl`, and the key passphrase goes to it on stdin rather than
  in an argument that `ps` would show to every user on the machine.
- **A non-GitHub `vcs` host costs a mirror clone, once.** GitHub is read over
  static endpoints with no clone at all; every other host — GitLab, Bitbucket,
  Gitea, self-hosted, `ssh://` — goes through a bare mirror in the cache, and
  every question after the first is answered from disk. That is not slower than
  Composer, whose generic driver clones too, but it is slower than the GitHub
  path and it is worth knowing which one a repository is on.
- **`config` is read from all four layers Composer reads it from** — defaults,
  `$COMPOSER_HOME/config.json`, the project, then `COMPOSER_*` variables —
  merged per key. Every setting with an effect is honoured: the autoloader ones
  (`optimize-autoloader`, `classmap-authoritative`, `apcu-autoloader`,
  `autoloader-suffix`, `prepend-autoloader`, `use-include-path`),
  `preferred-install` in both its shapes, `vendor-dir`, `bin-dir`,
  `platform`, `platform-check`, `sort-packages`, `lock`, `archive-format`,
  `archive-dir`, `cache-dir`, `secure-http`, `disable-tls`, `cafile` and
  `capath`.

  `strict-psr-autoloader` is honoured too, in the one place Composer applies it:
  `install`, `update` and `dump-autoload` take it as `--strict-psr` does, and a
  PSR violation makes the exit code 1 from `dump-autoload` and 6 from `install`
  or `update`. `require` and `remove` leave it alone, as Composer does.

  One is honoured only in part, and `compat` says so rather than leaving it to
  be discovered: **`process-timeout`** bounds the network fetch and nothing
  else, so a script or a `git clone` that overruns it is not killed.
  **`policy`** used to be in that list — written, read back, and enforced by
  nobody. It is enforced now, on `install` and `update` and in `audit`, and a
  `config.policy` that cannot be parsed is refused rather than treated as no
  policy at all.

  `cafile`, `capath`, `disable-tls` and a client certificate all route the
  request through `curl`, because Zig's TLS client accepts none of them.
- **`$COMPOSER` renames the root manifest, and the lock follows from it.**
  `COMPOSER=composer-ci.json` is read, written and reported throughout — the
  lock becomes `composer-ci.lock` by Composer's own derivation (a `.json`
  extension is replaced, anything else is appended to), the static autoloader's
  class-name suffix comes from THAT lock's `content-hash`, and every message
  names the file the project actually has rather than `composer.json`. A
  dependency's manifest is `composer.json` whatever the variable says, because
  that is the name its author wrote. The variable naming a directory is refused,
  as Composer refuses it. Recorded side by side with `composer` in
  `test/parity/composer-env/`.
- `lib-*` requirements ARE determined now — `src/probe.php` is a port of
  Composer's whole `PlatformRepository` library switch, kept as PHP so that
  `php -l` checks it and its output can be diffed against
  `composer show --platform` directly. What is still reported as `unmodelled`
  rather than `missing` is every requirement on a machine with no interpreter
  to ask: "this machine does not have ext-json" and "nothing here could be
  asked" are different claims, and only one of them is honest.
- **`svn` and `hg` are read, and each in the way its own tool works.** Mercurial
  gets a `--noupdate` clone in the cache, like git's mirror. Subversion gets no
  cache at all: it is a server protocol, so `svn ls`, `svn cat` and `svn export`
  talk to the remote directly and there is nothing local that could disagree
  with it. `fossil` and `perforce` are not read.
- A dist with no `shasum` in the lock is still installed — GitHub publishes no
  digest for a generated zipball, so refusing would refuse every `vcs` package,
  and Composer does not refuse either. It is no longer SILENT: the install
  reports how many archives arrived with nothing to check them against, and
  `--require-checksums` refuses instead, for a build that may not ship a byte
  nobody vouched for.

## The commands

```
install      build vendor/ from composer.lock          require    add a dependency
update       resolve composer.json and write the lock  remove     drop one
autoload     regenerate the autoloader                 init       write a composer.json
run-script   run one entry from `scripts`              config     read/write one manifest key
exec         run a binary from the project's bin dir   bump       raise constraints to the lock

audit        security advisories against the lock      show       what is installed
search       look a package up on packagist            why        what requires it
outdated     what has moved on since the lock          prohibits  what blocks a version
status       what differs from the lock                licenses   what you are shipping
suggests     optional companions not installed         validate   is composer.json sound
fund         who to support                            home       a package's url

archive      write the project out as a tar or zip     browse     open a package's url
create-project  start a new project from a package     global     operate on $COMPOSER_HOME
diagnose     can this machine do the work at all       self-update  is a newer release out
repository   list/add/remove a repositories entry      completion   a shell completion script
policy       record a dependency-policy source         list         the command index

check-platform-reqs   does this machine satisfy every php/ext-* requirement
compat                can this tool handle this project, or is Composer required
content-hash          what composer.lock's content-hash should be, and whether it agrees
lock --check          is composer.lock in canonical form
reinstall             delete a package so the next install replaces it
clear-cache           empty the download and metadata cache

zig <action>          a ZIG project: init, require, install, update, remove, list
```

`ppkg help <command>` prints that one command: what it is for, its positional
arguments, every option it accepts — measured against the binary, not asserted —
the flags every command takes, and a `Notes` section naming what it does
differently from Composer's command of the same name and what it refuses
outright. `ppkg <command> --help`, `ppkg <command> -h` and `ppkg -h <command>`
are the same screen, as they are under Composer.

And the project's own: every entry in `scripts` is a command of the same name,
with the arguments after it — `ppkg test --` then whatever the script takes —
plus any extra names in `scripts-aliases`. `ppkg list` prints them under the
commands with their `scripts-descriptions` text. A script whose name a command
already answers to is skipped with a warning, and an event name
(`post-install-cmd`) is never a command; both are Composer's rules, and
`ppkg run-script <name>` still reaches either.

Every command takes the flags Composer puts on all of them — `-q`, `-n`,
`-d/--working-dir`, `--no-cache`, `--ansi`/`--no-ansi`, `--no-plugins` —
before the command word or after it (`ppkg -d app install`, `ppkg install -d
app`). `-d` changes directory the way Composer's does, so a relative path given
to the command resolves inside it. `exec` takes them only before the binary's
name, because what follows belongs to the program it runs. The ones that
install take `--ignore-platform-reqs` (and its `=name` and
`=php+` forms), `--prefer-source` / `--prefer-dist`, `--no-autoloader`,
`--download-only`, `--no-progress`, `-a`, `--apcu-autoloader`. `update` and
`require` take package names for a PARTIAL update, with `-w` / `-W`,
`--prefer-lowest`, `--prefer-stable`, `--lock` and `--root-reqs`. `update` also
takes the group that constrains ONE run without editing composer.json: `--with
vendor/name:^2.0` (or the shorter `ppkg update vendor/name:^2.0`),
`--patch-only`, `-m`/`--minimal-changes`, `-i`/`--interactive`, and
`--bump-after-update[=dev|no-dev]`, which runs `bump` over whatever moved.

Three commands do less than Composer's of the same name, deliberately:

- **`policy`** only records a source in `config.policy`, byte-identically — its
  one action is `add-source`. That is a narrower command than Composer's, but it
  is no longer a narrower CAPABILITY: since 2026-12-12 the recorded policy is
  enforced where it matters, by the gate on `install` and `update` and by
  `audit`'s malware evaluation. Writing the key and acting on it are simply two
  different commands here.
- **`archive`** archives the project, not a named dependency. Archiving a
  dependency means resolving and downloading it, which is a different command
  wearing the same name; it is refused rather than quietly archiving the wrong
  thing.
- **`self-update`** reports the newest release and the command that installs it
  for however this binary was installed — it does not overwrite the file. The
  binary was put there by Homebrew, an installer or a build tree, each of which
  owns it, and a package manager overwriting a file Homebrew believes it manages
  leaves the machine in a state neither tool can reason about.

## Zig projects: `ppkg zig`

Everything above is about PHP. This one command is not.

`build.zig.zon` is a lock file that a person is expected to write by hand. Each
dependency carries an exact url and an exact hash and no range at all, so
"move to the newest 0.1.x" means reading a repository's tags yourself and then
running `zig fetch --save` with the answer. As of this writing there is no
registry, no `^0.1`, and no command that updates a direct dependency.

`ppkg zig` adds the missing half, in the shape Composer and npm use — you write
ranges, the tool writes pins:

| File | What it is | Who writes it |
|---|---|---|
| `ppkg.json` | what the project depends on, as RANGES — `"zig"` among them; `"lazy"`, and a `"modules"` override for a package whose module name is not its own | you |
| `ppkg.lock` | the tag, commit and hash each range resolved to | ppkg |
| `build.zig.zon` → `.dependencies` | generated from the lock | ppkg |
| `ppkg_deps.zig` | one `addImport` per dependency | ppkg |

```
$ ppkg zig init                            # adopt a project you already have
$ ppkg zig require AlfaCode-Team/hkm-string
$ ppkg zig require AlfaCode-Team/hkm-string:^0.1
$ ppkg zig install                         # from ppkg.lock, resolving nothing
$ ppkg zig install --frozen-lockfile
$ ppkg zig update                          # re-resolve every range
$ ppkg zig update AlfaCode-Team/hkm-string # re-resolve one, hold the rest
$ ppkg zig remove AlfaCode-Team/hkm-string
$ ppkg zig list                            # what the files say; fetches nothing
```

`require` resolves the constraint against the repository's tags with `git
ls-remote`, pins the highest that satisfies it, hands the pinned url to `zig
fetch` for the hash, and writes all four files. With no constraint it takes the
newest tag and records `^major.minor`.

**`install` installs the lock.** Once `ppkg.lock` exists it is the answer, and a
requirement it does not hold — or holds at a version `ppkg.json` has since ruled
out — stops the command and is named, rather than being resolved behind the
lock's back. That is `composer install`, measured against 2.11.4 on 2026-12-27,
and the reason is that `install` is the command CI runs: an install that quietly
fetches whatever the lock was missing builds something no lock file describes.

```
$ ppkg zig install
■  ppkg.lock does not answer ppkg.json.
│  - Required package "acme/nope" is not present in ppkg.lock.
│
│  `ppkg zig install` installs ppkg.lock and resolves nothing. Run `ppkg zig
│  update <owner/repo>` for the ones above, or `ppkg zig update` for every
│  package, which moves the rest of them too.
└  nothing written                                                     # exit 1
```

Measured on Composer and reproduced here, including where it does NOT refuse:

| The lock | `composer install` | `ppkg zig install` |
|---|---|---|
| holds every requirement | installs it | installs it |
| has no entry for one | `is not present in the lock file.`, exit 4 | the same sentence, exit 1 |
| holds one outside its range | `is in the lock file as "1.0.0" but that does not satisfy your constraint "^3.0".`, exit 4 | the same sentence, exit 1 |
| content hash moved, every pin still answers | a warning, then installs, exit 0 | rewrites the hash, exit 0 |
| does not exist at all | resolves and writes one, exit 0 | the same |

Two deliberate differences. The exit status is **1**, not Composer's 4, because
every other `ppkg zig` refusal exits 1 and a script that checks for one specific
code should not have to learn a second; `ppkg zig` is ppkg's own surface, so
there is no `composer zig install` whose code there would be anything to match.
And where Composer warns about a moved content hash and leaves it moved, ppkg
rewrites it, because it has just written the file the hash describes.

`--frozen-lockfile` stays stronger than this, and stays the flag for CI: it also
refuses a lock whose content hash has moved, and a project with no lock at all.

**Every operation is partial**, which is Composer's default and not an option
there either: `require`, `remove` and `update <owner/repo>` resolve only the
packages they name, and every other pin stays exactly as the lock has it. Only
`ppkg zig update` with no names re-resolves the lot. Whether a package needs
resolving is asked per package — is it named, is it in the lock, and does the
pin the lock holds still satisfy the range the manifest states — so widening one
constraint by hand moves that one package, and editing a `description` moves
none.

`ppkg zig init` is the way INTO all of this from a project that already exists.
It reads `build.zig.zon`, writes `ppkg.json` and `ppkg.lock` describing exactly
what is already there, and touches no network at all: `owner/repo` and the tag
are inside the pinned url, and the version is inside the package hash. It is
**additive** — an existing `ppkg.json` keeps every line, and a requirement
already there keeps the constraint its author wrote. A dependency it cannot name
as `owner/repo` (a `path` entry, a host that is not GitHub, an entry with no
hash) stops the adoption, by name and with the reason: taking over half a
project and leaving the rest for the next `install` to refuse is the same
failure one step later.

`ppkg zig list` reports and fetches nothing — the ranges, the pins, the module
names, whether the lock still answers the manifest, whether the toolchain
satisfies the `zig` requirement, and whether `build.zig` calls the hook yet. Its
exit status is 1 when any of those says the project would not build, so it is
the one to run in CI next to `--frozen-lockfile`.

`remove` takes the name out of `require`, and out of `modules` and `lazy` with
it. Composer's `remove` touches only `require` because it has no counterpart to
either of those; leaving them would leave `ppkg.json` explaining how to import a
package the project no longer has.

Wire it into the build once, and never again:

```zig
@import("ppkg_deps.zig").addAll(b, exe.root_module, .{
    .target = target, .optimize = optimize,
});
```

That generated file is how a range becomes an import. `ppkg zig require
AlfaCode-Team/hkm-string` then `@import("hkm_string")` is the whole sequence;
there is no `b.dependency` call to write, no module name to look up, and no
second place to keep in step. A dependency named in `ppkg.json`'s `"lazy"`
array is emitted as `b.lazyDependency` instead, which is a fact about your build
and not about the package, so it is the one place it can be stated.

**ppkg owns `.dependencies` and nothing else in `build.zig.zon`.** It parses the
file with Zig's own AST and replaces exactly that one node, so `.fingerprint`,
`.name`, `.version`, `.paths`, `.minimum_zig_version` and every comment survive
byte for byte — `.fingerprint` especially, because it is unique per project and
regenerating it would make the package a different package. A manifest ppkg did
not write is adopted, not rejected.

And it never silently drops anything. A dependency in `build.zig.zon` that
`ppkg.json` does not name is a dependency someone added by hand or with `zig
fetch --save`; `install` refuses, names it, and writes nothing, because
regenerating the node would delete it. `--prune` is how you say yes.

Two measurements the design rests on, both taken against Zig 0.17.1 rather than
inferred: `build.zig.zon`'s parser ignores unknown fields deliberately, at the
top level and inside each dependency, and `zig fetch --save` preserves sibling
fields when it rewrites a `url` and `hash`. So the generated node is one Zig and
`zig fetch` both still accept, and the two tools can be used on the same project.
`ppkg zig require AlfaCode-Team/hkm-string` and `zig fetch --save
git+https://github.com/AlfaCode-Team/hkm-string?ref=v0.1.0#<sha>` write the same
url and the same hash, byte for byte; `test/parity/zig-project/run.sh` is the
suite that holds it, and unlike every other suite there the right-hand side is
the Zig toolchain, because Composer has no opinion about Zig.

`"require": { "zig": "^0.17" }` is a requirement and not a note: it is checked
against `zig version` before the first `git ls-remote`, and a toolchain that does
not satisfy it refuses the install and names both versions. The algebra is
Composer's, in which `^0.17` on a 0.x release pins the minor — which is what a
Zig user means by it too. A nightly calls itself `0.18.0-dev.1234+abcdef12`; the
counter and the build metadata are dropped, leaving the prerelease `0.18.0-dev`,
which `^0.18` and `>=0.17 <0.19` accept and `^0.17` does not.

One declared divergence, and it is deliberate. MEASURED against Composer 2.11.4
on 2026-12-26, `composer init --no-interaction` OVERWRITES an existing
`composer.json`: run over a manifest requiring two packages it left `"require":
{}` behind and exited 0. `ppkg init` copies that for PHP, because a script
written against `composer init` has to behave the same way; `ppkg zig init` does
not, because no script was ever written against a `composer init` for Zig and
adoption is the entire point of the command.

What it does not do yet: a path dependency is not resolved — `ppkg.json` names
published repositories only, a `.path` entry already in `build.zig.zon` is
reported as unmanaged rather than rewritten, and `init` refuses to adopt one.
Neither is a package hosted anywhere but GitHub, because `owner/repo` is a
GitHub spelling.

## Layout

| File | What it is |
|---|---|
| `manifest.zig` | composer.json / installed.json — packages, autoload blocks, repositories |
| `lock.zig` | composer.lock, and Composer's version normalisation |
| `settings.zig` | the merged `config` block — machine, project, environment |
| `repository.zig` | reading and editing the `repositories` list |
| `stamps.zig` | which reference each installed directory holds, kept in the cache |
| `constraint.zig` | the constraint algebra — `^`, `~`, ranges, wildcards, stability |
| `contenthash.zig` | composer.lock's `content-hash` |
| `lockwrite.zig` | writing composer.lock, in Composer's exact key order |
| `phpjson.zig` | PHP's `json_encode`, in both configurations Composer uses |
| `platform.zig` | `php` / `ext-*` / `config.platform`, from one interpreter probe |
| `packagist.zig` | the packagist.org v2 client, including the minified diff format |
| `solver.zig` | backtracking resolution over a candidate pool |
| `resolve.zig` | resolving a project on disk — path repos, git branches, lock diffing |
| `fetch.zig` | HTTP with a content-addressed cache, and parallel prefetch |
| `archive.zig` | unpacking a dist, and symlinking a path repository |
| `install.zig` | placement, `installed.json`, `installed.php` |
| `bin.zig` | `vendor/bin/*` launcher proxies |
| `layout.zig` | `config.vendor-dir` / `bin-dir`, and Composer's generated path expressions |
| `platformcheck.zig` | `vendor/composer/platform_check.php`, generated from what is installed |
| `jsonedit.zig` | editing composer.json in place, without reformatting it |
| `edit.zig` | `require` / `remove` — edit, re-lock, install, or undo |
| `config.zig` | `config` and `init` |
| `scripts.zig` | the ROOT package's install-event commands, and nothing else's |
| `advisory.zig` | `audit` and `search` |
| `maintain.zig` | `status`, `bump`, `reinstall`, `exec`, `clear-cache` |
| `vcs.zig` | `vcs` repositories, read without touching a rate-limited API |
| `git.zig` | the bare mirror that makes a non-GitHub host readable |
| `hg.zig` | Mercurial, over a `--noupdate` clone in the cache |
| `svn.zig` | Subversion, straight over its own protocol — no cache |
| `probe.php` | one PHP process reporting php, ext-* and lib-* — Composer's switch, ported |
| `repo.zig` | `package` and `artifact` repositories — the two that need no server |
| `auth.zig` | `auth.json`, `COMPOSER_AUTH`, and the config credential blocks |
| `installers.zig` | `extra.installer-paths` — placing a package outside `vendor/` |
| `plugins.zig` | composer plugins: what is installed, and whether the shim can serve it |
| `preflight.php` | a tokenizer-only scan of a plugin's source — every class and member it would reach |
| `pluginrun.zig` | permission, preflight and the state document — what the host is told before it starts |
| `bridge.zig` | the line-delimited JSON protocol the shim's questions come back on |
| `pluginfs.zig` | the host, the shim and its manifest, embedded in the binary and extracted on demand |
| `pack.zig` | `archive` — writing a package out as a tar or a zip |
| `diagnose.zig` | `diagnose` — can this machine and this project do the work |
| `project.zig` | `create-project`, `global`, `browse`, `self-update` |
| `runtime.zig` | the loader — generated, with Composer's MIT source in `res/` |
| `classmap.zig` | a PHP lexer that finds classes, interfaces, traits and enums |
| `autoload.zig` | `composer dump-autoload`, byte for byte |
| `inspect.zig` | show / why / licenses / validate / outdated |
| `compat.zig` | what it cannot do for a given project, said first |
| `cli.zig` | the command line itself — parsing, dispatch, `--version`, completion; one front-end for every host |
| `report.zig` | where output goes — silent until a host installs a sink |
| `util.zig` | the few path and file helpers the above are built on |

Path traversal during extraction (`../`, absolute paths, backslashes) is
rejected by the STANDARD LIBRARY, not by code in this repository — `std.zip`
for a zip and `std.tar` for a tarball, both of which fail the archive rather
than write outside the destination. That is a guarantee that moves with the
standard library, and one that anything replacing either extractor inherits.

Credentials get one line of their own: they are sent as `privileged_headers`,
which `std.http.Client` STRIPS when a redirect crosses to a different parent
domain. Every dist URL in a lock is a redirect to somewhere else, so a token in
the ordinary header list would follow a 302 wherever the server pointed it.

`runtime.zig` is worth a paragraph. `vendor/autoload.php` and
`autoload_real.php` are GENERATED, from the same templates `AutoloadGenerator`
interpolates; `ClassLoader.php` and `InstalledVersions.php` are Composer's own
MIT-licensed source, **embedded in `src/res/` with its licence text**, and
written out beside the files that use them.

They used to be copied from a donor vendor tree instead, on the reasoning that
carrying someone else's code inside a build tool is a maintainer's decision.
The reasoning was sound and the consequence was not: on a machine with no
donor — a fresh checkout, a CI container, anyone who does not already have
Composer — an install placed every package correctly and then reported that it
could not produce an entry point, and told the operator to run `composer
install` once. A package manager whose failure mode is "install the tool I
replace" is bootstrapped by that tool, not a substitute for it.

`composer_source_version` records which Composer release the two embedded files
came from, and `diagnose` reports it, so the drift is visible rather than
silent.

## Using it

### As a command

`ppkg <command>` — every command is listed [above](#the-commands). `ppkg
--version` prints the release; `ppkg completion bash|zsh|fish` prints a
completion script. Results go to stdout and diagnostics to stderr, so `ppkg
show > deps.txt` captures the answer and not the commentary; colour follows
`NO_COLOR`, `TERM=dumb` and whether the stream is a terminal.

`HKM_PHP` names the PHP binary used to run a project's `scripts` and to probe
`php` / `ext-*` for platform checks. `HKM_PKG_CACHE` moves the download cache
and `HKM_PKG_JOBS` sets how many downloads run in parallel.

### As a library

```zig
// build.zig
const ppkg = b.dependency("hkm_ppkg", .{}).module("ppkg");
exe.root_module.addImport("ppkg", ppkg);
```

or, for a sibling checkout with no package manager involved:

```zig
const ppkg = b.createModule(.{
    .root_source_file = b.path("../modules/hkm-ppkg/src/root.zig"),
    .target = target,
    .optimize = optimize,
});
```

Nothing prints until a host asks it to. Install an output sink once at startup:

```zig
ppkg.report.use(.{ .intro = myIntro, .item = myKeyValue, .warn = myWarn, ... });
```

Every field defaults to a no-op, so a partial installation is fine — and a host
that installs nothing gets a silent library rather than a library that has
decided what its stdout looks like.

### Embedding the command line

A host that wants the whole command line rather than its pieces runs the same
front-end the standalone binary does, with what only the host knows:

```zig
return ppkg.cli.run(allocator, io, env, args_after_the_subcommand, .{
    .program = "hkm ppkg",               // how the user invokes it
    .version = build_info.version,
    .release_repo = "owner/repo",        // what `self-update` compares against
    .executable = exe_path,              // how `self-update` guesses the install
    .self_command = "/path/to/hkm ppkg", // what `@composer` in a script runs
    .extension = .{ .dispatch = myCommands, .usage = &.{...}, .words = "my-cmd" },
});
```

`program` is applied by `report`. Every message spells the tool `ppkg`, and a
host's spelling replaces it only where it names a command — at the start of a
line, or straight after a backtick — so a package called `acme/ppkg` or a URL
ending in `hkm-ppkg` passes through untouched, and so does everything written
with `report.raw`. Install the sink's `quiet` and `color` too, or `-q` and
`--ansi` will parse and then do nothing.

### Building

```sh
zig build                  # the binary → zig-out/bin/ppkg
zig build run -- about     # build and run it
zig build test             # every test, including the differential corpora
zig build check            # compile library and binary for -Dtarget=… without running

test/parity/*/run.sh       # the recorded side-by-sides against the real composer
```

`zig build test` needs Zig **and a PHP interpreter** — that second requirement is
new, and it is the language only, never `composer`. Three tests spawn the real
plugin host over the real bridge protocol, and one regenerates the plugin shim's
surface manifest from the shim's own source and fails on any difference. They
**fail** rather than skip when no interpreter is found, because a green suite
that quietly skipped its only end-to-end coverage is worse than a red one. The
probe looks at `/opt/homebrew/bin/php`, `/usr/local/bin/php` and `/usr/bin/php`;
`HKM_PHP` overrides it with an absolute path.

The side-by-sides under `test/parity/` are still separate, because they drive the
real `composer` as well, and one of them reaches packagist; each prints a table
and exits non-zero on any difference it was not told to expect. Run them after
changing anything that writes a file Composer also writes.

## Contributing

[CONTRIBUTING.md](CONTRIBUTING.md) — the short version is that a claim about
Composer's behaviour must be checked against Composer, and the corpora in
`src/testdata/` and the side-by-sides in `test/parity/` exist so that it can be.
A recorded fact is pinned to a Composer version and goes stale silently: 2.11
started writing a lock field this tool had a test asserting was never written.

[docs/COMPOSER-PARITY.md](docs/COMPOSER-PARITY.md) is the map: every command,
flag, `composer.json` key, `config` key, repository type, event and `COMPOSER_*`
variable Composer 2.11 has, each with a status, enumerated from Composer's own
schema and `composer list --format=json` rather than from its documentation. It
carries the rules a change has to satisfy, the order the remaining gaps get
closed in, and the commands that regenerate its own counts — read it before
adding a feature, and regenerate it after a Composer release. Security reports go through [SECURITY.md](SECURITY.md), never a
public issue.

## Where it is used

- **`ppkg`**, the standalone binary built from `app/` and published for every
  platform on each release.
- **`hkm ppkg`** in [hkm-kernel](https://github.com/AlfaCode-Team/hkm-kernel),
  which embeds the same command line through `cli.run` and adds `test-env` —
  the one command that knows what an hkm plugin is — through
  `Options.extension`. The hkm side is a page of code; nothing in this
  repository knows what an hkm plugin is.

## Related

- [hkm-string](https://github.com/AlfaCode-Team/hkm-string) — PHP's string
  library in Zig, held to a running PHP 8.6.1 instead of to the manual, the
  same way this repository is held to Composer instead of to its documentation.

## Licence

MIT — see [LICENSE](LICENSE).
