# Changelog

All notable changes to this project are documented here.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

Until `1.0.0`, the public surface — `src/root.zig` and the `report` sink — may
change in a minor release. Anything that would silently produce a *different
vendor tree* is called out under **Changed** whether or not the API moved,
because that is the change that matters to a consumer.

## [Unreleased]

### Added

- **`validate` now runs Composer's manifest checks, not five of them.** It
  checked the name shape, `name`/`description` presence, the psr-4 trailing
  backslash, autoload paths and the lock, and said in a standing note that the
  rest was unchecked. It now carries the SPDX licence checks (absent, deprecated
  in all three of Composer's message forms, not a valid identifier, extra
  spaces), the strict schema's three publish errors, the lax schema's type,
  pattern, enumeration, URL and email checks over 30 keys, the link checks
  (self-require, a malformed or reserved or uppercase link key, an unparseable
  constraint), `ValidatingArrayLoader`'s errors (`autoload` section name, psr-4
  separator, conflict-with-replaced, `target-dir` with psr-4, `..` in a `bin`
  entry) and warnings (unbound, exact and impossible constraints,
  `extra.branch-alias`), and the rest of `ConfigValidator` (`version` present,
  `composer-installer`, require ∩ require-dev, provide/replace satisfying a
  requirement, commit-refs, orphan script descriptions and aliases, empty
  autoload prefixes, a duplicate JSON key with its line). Each sentence is
  Composer's, word for word.
  The exit codes are Composer's three-bucket rule, including the part that is
  not obvious: a fault the LAX schema refuses ends the command at **1** with a
  thrown exception and no report at all, because `ValidateCommand` builds the
  validator's lists and only then constructs the Composer instance that throws.
  Only three faults are publish errors — a missing `name`, a missing
  `description`, an unknown top-level key — and they exit 2.
  New: `src/spdx.zig` and a generated `src/spdx_data.zig` (727 SPDX
  identifiers, 32 deprecated, plus the exceptions), so a licence EXPRESSION like
  `(MIT OR Apache-2.0)` or `GPL-3.0-only WITH Classpath-exception-2.0` validates
  as one.
  Pinned by the new `test/parity/validate/` suite, 78 rows, each comparing the
  exit status and the set of problem sentences. Nine of them are negative
  controls that must draw no sentence at all. With the checks taken back out,
  58 rows fail.

- **`COMPOSER_DISABLE_NETWORK` — offline mode.** Every request is refused rather
  than made, and the refusal says so: `update`, `install`, `audit`, `search`, the
  `vcs` drivers and the dist downloader each name the variable instead of
  reporting that something could not be reached. A machine that was told not to
  use the network should not send its operator to look at DNS.
  Offline mode stops REQUESTS, not work: both tools resolve, lock and install
  from a warm cache with it set. The two halves of that are separate caches and
  separate rows — `update --no-install` leaves the metadata warm and the dist
  cold, which is exactly the state that then fails an `install`.
  The truthiness rule is PHP's `(bool)` cast of a string, because that is what
  Composer's call site is, and it is worth stating plainly: only `""` and the
  single character `"0"` are false, so **`COMPOSER_DISABLE_NETWORK=false` turns
  offline mode ON**, as do `no`, `off`, `00` and a single space. Measured on
  eleven spellings against Composer 2.11.4.
  `prime` is honoured too — the one value that still permits a git mirror sync,
  and only there, measured against a local `git daemon` rather than read off the
  condition.
  Pinned by the new `test/parity/offline/` suite, 21 rows, whose fixture
  repository stays up throughout so that a refusal cannot be a reachability
  failure. With the feature taken back out, 14 rows fail.

- **Every flag Composer documents is now accepted and honoured.** A sweep of all
  247 non-global flags across 23 commands, run against Composer 2.11.4 and
  re-measured after each change, went from 171 working to 247. The ones that
  landed, by command: `reinstall` (all twelve), the `--ignore-platform-req`
  family, the autoloader family, `suggests` / `fund` / `licenses`, the
  audit/policy set, the update-with-dependencies group, `show` and `outdated`,
  `search` / `check-platform-reqs` / `browse`, `--tree` / `--recursive` on
  `why` / `prohibits` / `show`, the update group (`--with`, `--patch-only`,
  `-m`, `-i`, `--bump-after-update`), and finally `config --append --auth
  --editor --file`, `repository --file --global`, `run-script --dev --no-dev`,
  `dump-autoload --strict-ambiguous` and `validate --with-dependencies`.
  `docs/COMPOSER-PARITY.md` carries a dated note per group with the measurement
  behind it.
- **The recorded baseline moves to Composer 2.11.4**, which is the version every
  measurement in this release was taken against. `.composer-baseline` still said
  `2.11.2`, so CI judged these harnesses with a Composer none of them had been
  recorded against, and `script-alias` went red on both platforms for it: 2.11.2
  prints `A script named rm would override a Composer command and has been
  skipped` on `composer rm`, 2.11.4 prints nothing, and ppkg — which has the
  warning, and emits it on `list` — is silent there like 2.11.4. Measured on
  both phars from identical fixtures, alternating, repeatably.
  The obligations the move carries were discharged rather than assumed:
  `PluginInterface::PLUGIN_API_VERSION` is `2.11.0` and
  `Composer::RUNTIME_API_VERSION` is `2.2.2` in BOTH versions, matching
  `platform.zig`, and `composer list` still reports 37 commands, so the Part 2.1
  count stands. The other 28 harnesses pass against both versions unchanged.
- **`install` no longer installs a lock that does not answer `composer.json`.**
  It read the lock and nothing else: a requirement added by hand, or a
  constraint widened after a merge, was installed AROUND — the lock's packages
  went in, the missing one did not, and the exit status said the build was fine.
  `composer install` refuses that tree and exits 4. The two sentences were
  already written for `ppkg validate`; the command CI runs never asked.
  Both halves of Composer's check are measured against 2.11.4 and reproduced,
  and they are independent: a `content-hash` that no longer describes the
  manifest is a WARNING and exit 0 on both sides, while a requirement the lock
  cannot answer is a refusal even when the hash has been hand-corrected so
  nothing warns — measured on a lock `composer update --lock` had refreshed with
  the requirement still absent. `--no-dev` does not ask about `require-dev`
  (measured: exit 0 where the same tree with the dev set exits 4, naming it
  `Required (in require-dev) package`), and `--dry-run` is not an exemption.
  Exit **4** is Composer's `ERROR_LOCK_FILE_INVALID`; 1, 2 and 3 are already a
  general failure, a policy refusal and a failed pre-install hook here.
  A lock with no `packages-dev` key is a different fault and gets Composer's
  other sentence and its exit 1: the first cut of this check reported every
  `require-dev` entry as absent, which names the packages and misses the fault.
  Measured, that one is about the lock's SHAPE and nothing else — Composer
  refuses it under `--no-dev`, and with no `require-dev` in the manifest at all,
  and on a fresh tree writes neither a package nor an autoloader. Which is also
  why `install`'s copy of that sentence drops Composer's `--no-dev` advice: it
  is the flag the failing run already passed. `validate` keeps the full wording,
  where it is compared against `composer validate`.
  `test/parity/install-lock/` is the side-by-side, 29 rows over a pair of path
  repositories so it needs no network, with no declared divergence among them —
  and with the check taken back out it fails on 12, which is the only evidence
  that the rows mean anything.
- **`show <package>` prints Composer's detail view**, in text and in
  `--format json`, byte-identical but for the licence line (ppkg prints the SPDX
  identifier, not its resolved name — see the README). `show --platform`,
  `show --available` and `show --all` list their repositories, and `show -p
  <name>` is the platform package's detail view.
- **Short options cluster, as they do under Composer.** `show -lM` is `-l -M`,
  `show -fjson` is `--format json`, and `show -of json` is `-o` plus a
  `--format` that takes the next argument — against each command's own
  definition, because `-a` takes a value on `init` and none on `install`. A
  letter the command does not carry is refused by name (`-Nz` names `-z`), and
  a cluster may stand before the command word (`ppkg -no install`). The five
  application-level letters `-q -v -n -h -V` follow Composer's rule of being
  matched on the token's prefix, so one of them later in a cluster is inert.
- **`ppkg <command> --help` prints that command's help.** It answered `Unknown
  option` before. The screen carries the description, the usage line, every
  positional argument, every option the command accepts, the flags every command
  takes, and a `Notes` section naming what it does differently from Composer's
  command of the same name and what it refuses outright. `show -h`, `-h show`,
  `--help show` and `help show` are the same screen, as they are under Composer,
  and `show -hN` is help where `show -Nh` is not. A project SCRIPT has a screen
  too, built from `scripts-descriptions` and `scripts-aliases`.
  **Every (command, option) pair on these screens was probed against the binary
  before it was written down** — Composer's help is generated from the objects
  that parse the argv and so cannot lie, where a table can — and
  `test/parity/help-coverage/` re-runs all 557 of them, in both directions.
  `ppkg help` with no argument is still this tool's command index.
- **`ppkg zig` manages a Zig project the way Composer manages a PHP one.** Zig
  ships a package manager with no registry, no version constraint and no update
  command: `build.zig.zon` is a lock file whose author is a person, carrying an
  exact url and an exact hash per dependency and no range at all. This adds the
  other half. `ppkg.json` holds the RANGES, `ppkg.lock` holds the tag, commit and
  hash each one resolved to, and `build.zig.zon`'s `.dependencies` is GENERATED
  from the lock. `ppkg zig require AlfaCode-Team/hkm-string` resolves the
  repository's tags over `git ls-remote`, pins the highest that satisfies the
  constraint (`^major.minor` when none is given, as `composer require` does),
  hands the pinned url to `zig fetch` for the hash, and writes all four files;
  `ppkg zig install` rebuilds the generated two from the lock alone, resolving
  nothing, which is what `--frozen-lockfile` holds it to.
  **It also writes `ppkg_deps.zig`** — one `addImport` per dependency — so
  `build.zig` carries a single `@import("ppkg_deps.zig").addAll(b,
  exe.root_module, .{ .target = target, .optimize = optimize })` and never a
  `b.dependency` call: `require` a name, then `@import` it. Names in
  `ppkg.json`'s `lazy` array come out as `b.lazyDependency`, and `modules`
  overrides the module name to import where it is not the package's own.
  **ppkg owns `.dependencies` and nothing else in that file**: it is edited
  through Zig's own AST, so `.fingerprint`, `.paths`, `.minimum_zig_version` and
  every comment survive byte for byte — `.fingerprint` especially, which is
  unique per project and would make the package a different package if
  regenerated. A dependency the manifest does not name is NAMED and the install
  refused rather than dropped; `--prune` is how a person says yes. The pins agree
  with `zig fetch --save` byte for byte, because `zig fetch` computes the hash:
  a second implementation of a digest is wrong the first time either side
  changes. `"require": { "zig": "^0.17" }` is
  checked against `zig version` before anything is resolved, in Composer's
  algebra — `^` pins the minor on a 0.x release, and a nightly's
  `-dev.<n>+<hash>` is read as the prerelease `-dev`, which Composer's own
  grammar refuses outright.
  **Six actions, with Composer's partial semantics.** `init` adopts a project
  already managed with `zig fetch --save`: it writes `ppkg.json` and `ppkg.lock`
  describing what `build.zig.zon` already holds and touches no network at all,
  since `owner/repo` and the tag are inside the pinned url and the version is
  inside the package hash. It is ADDITIVE — an existing `ppkg.json` keeps every
  line and every constraint its author wrote — which is a declared divergence
  from `composer init`, measured 2026-12-26 to overwrite an existing
  `composer.json` and leave `"require": {}` behind. A `.dependencies` entry it
  cannot name as `owner/repo` stops the adoption by name and with the reason,
  rather than leaving the rest for the next install to refuse. `update`
  re-resolves every range, or only the names given; `remove` takes a name out of
  `require`, `modules` and `lazy` together and out of all four files; `list`
  reports the ranges, the pins, the module names, whether the lock still answers
  the manifest and whether `build.zig` calls the hook, fetching nothing, and
  exits 1 when any of that says the project would not build.
  **Every operation is partial**, which Composer's are too: measured 2026-12-26,
  `composer require` reported `1 install, 0 updates` and left both existing
  packages at the floor they were locked to, and `composer update psr/log` moved
  that one and not its sibling. `ppkg zig require` had been re-resolving the
  whole project; resolution is now decided per requirement — named, absent from
  the lock, or holding a pin that no longer satisfies the range — and that last
  test is one the `content-hash` cannot make, since a hand-edited constraint
  moves the hash and no pin. A name nobody requires is reported and ignored with
  a zero exit, as Composer does, and never promoted to a full update.
  **`install` installs the lock**, as `composer install` does. Once `ppkg.lock`
  exists, a requirement it does not hold — or holds at a version `ppkg.json` has
  since ruled out — is refused by name instead of being resolved behind the
  lock's back, and the refusal names `ppkg zig update <owner/repo>` as the way
  out. Measured 2026-12-27, Composer refuses both of those and exits 4, with the
  two sentences reproduced here; measured the same day, it does NOT refuse a lock
  whose content hash has merely moved while every pin still answers, nor a
  project with no lock at all, and neither does this. `--frozen-lockfile` stays
  stronger than a plain install and stays the flag for CI: it refuses those two
  as well. An earlier `ppkg zig install` resolved what the lock lacked and exited
  0, which made `--frozen-lockfile` carry a guarantee `install` should carry
  itself.
  An option an action cannot honour is refused rather than ignored: only
  `install` takes `--frozen-lockfile`, and `list` takes neither that nor
  `--dry-run`. `test/parity/zig-project/` is the
  suite, 119 rows, and the only one here whose right-hand side is the toolchain
  rather than Composer; `docs/COMPOSER-PARITY.md` Part 7 records the model, the
  measurements it rests on and what is still missing — path dependencies, and
  any host but GitHub.
- **`info` is accepted as a spelling of `show`**, as it is under Composer. It
  was missing altogether.
- **`--format=json` on `help` and `list` prints Symfony's JSON descriptor.** The
  same shape `composer help <command> --format=json` and `composer list
  --format=json` hand a script: `{name, description, usage, help, definition,
  hidden}`, with `definition.arguments` and `definition.options` keyed by name
  and carrying `shortcut`, `accept_value`, `is_value_required`, `is_multiple`
  and `default`. A project script has a descriptor too. **It is a shape claim,
  not a byte claim** — a consumer that reads Composer's help JSON reads this
  without a change, while the values are this tool's own. The spelling of the
  default is Symfony's `txt`, not `show -f`'s `text`. `test/parity/help-json/`
  compares the structure of all 666 shared (command, option) groups against
  Composer.
- **`--format=xml` and `--format=md` print them too.** All four of Symfony's
  shapes are now answered on `help` and `list`: `xml` is
  `<command id name hidden>` over `<usages>`, `<description>`, `<help>`,
  `<arguments>` and `<options>`, with `shortcut` and `shortcuts` split apart and
  `<defaults>` written only where a value is accepted; `md` is the underlined
  heading, `### Usage`, `### Arguments` and `### Options`, each option a `####`
  heading over Symfony's five bullets. `list` gives the application document in
  either shape. All three descriptors are rendered from ONE derivation, so they
  cannot disagree about a fact, and `test/parity/help-xml-md/` fails if they
  ever do — 1,282 shared groups compared against Composer, and against its
  bundled `Symfony\Component\Console\Descriptor` sources.
- **`--raw` and `--short` are honoured on `help` and `list`.** `ppkg list --raw`
  prints the bare `name  description` table and nothing else — no banner, no
  global options, no headings, the shape Symfony documents as "useful for
  embedding command runner" — and `ppkg help <command> --raw` prints the same
  five sections with no frame around them. `--short` describes each command by
  its name, description and aliases alone, dropping the synopsis along with the
  definition it summarises; it reaches `--format=json`, `xml` and `md` only,
  which is the one place Composer honours it either (MEASURED: `composer list
  --short` is byte-identical to `composer list`). The three were the last
  options these screens refused. One divergence, declared: **Composer's `--raw`
  mangles the usage line of every command with a positional** —
  `composer help show --raw` prints `show [options] [--] [\ [\]]`, because
  `strip_tags` eats `<package>`; this prints the line.
- **A script is a command: `ppkg test` runs the `test` script.** Every entry in
  `scripts` is reachable by its own name, with the arguments after it, as
  Composer's `ScriptAliasCommand` makes them — including the extra names in
  `scripts-aliases` (`ppkg al` for `aliased`). Composer's three exclusions are
  kept: a name a command already answers to is skipped with its warning ("A
  script named install would override a ppkg command and has been skipped"), a
  name that is an event (`post-install-cmd`) is never a command, and both the
  warning and the registration are skipped on an argv that resolves to a
  command, so `ppkg validate` pays for neither. `-d`/`--working-dir` works
  before or after the name, because the application reads it and the command
  does not; `--dev`/`--no-dev` are the command's; everything after `--` is the
  script's. `ppkg list` prints the project's scripts with their
  `scripts-descriptions` text and their aliases. **One deliberate difference:**
  Composer drops an unknown option and everything after it in silence, so
  `composer test --filter=X y` runs the script with NO arguments and exits 0;
  ppkg refuses it and names the `--` spelling that works. Pinned by
  `test/parity/script-alias/` (22 rows).
- **`dump-autoload` reports ambiguous classes**, as Composer does on every
  optimized dump, and `--strict-ambiguous` drops the test/fixture path filter
  and exits 2 on what remains.

### Fixed

- **`install` left a package whose installed version differed from the lock's.**
  It judged "already current" from its own record in the cache
  (`src/stamps.zig`) and never opened `vendor/composer/installed.json` — the
  file Composer compares a lock against, and the only one it consults
  (`Transaction::calculateOperations`, 2.11.4). The two records can disagree,
  and in an ordinary two-tool project they do: ppkg installs a lock, a
  `composer install` of an older lock then puts the earlier version back, and
  the newer lock returns. ppkg reported `already current`, placed nothing, and
  then rewrote `installed.json` from the lock — so the metadata named a version
  the files on disk were not, and `audit`, which reads the tree rather than the
  lock, went on reporting the advisories the lock had already fixed. Reported
  against a kernel whose `vendor/` held symfony/mime v8.1.10 under a lock naming
  v8.1.15, 2026-12-29.
  A package is reused now only when `installed.json` agrees with the lock on
  Composer's own four clauses — version, dist reference, source reference, and
  the abandoned/replacement pair, any one of which is an `UpdateOperation` for
  Composer — **and** the stamp table still holds the reference. The version is
  compared the way `ArrayLoader` loads it, normalised: a lock Composer writes
  for an inline `package` entry carries no `version_normalized` and the
  `installed.json` written from it adds one, so comparing the strings as found
  makes `1.1.0` differ from `1.1.0.0` and re-places every package on every run.
  The reader is new — `src/localrepo.zig`, exposed as `ppkg.localrepo` — because
  `status` had the same blind spot and now shares it.
  Twenty-four rows in `test/parity/install-lock/`, over a state the two tools
  build themselves with nothing hand-edited; four of them fail with the
  `installed.json` clause taken back out, and two others fail if the check is
  short-circuited the other way.

- **`install --dry-run` closed with `vendor/ is up to date` over a tree it had
  not touched.** The line was printed on every successful run, so a dry run
  forecasting 102 packages to install signed off with the opposite of what it
  had just said, and the counts above it were in the past tense as well
  (`installed 102`). A dry run now counts in the future (`would install`) and
  closes with `N package(s) would be installed. Nothing was written.`, or
  `Nothing to install: vendor/ already matches the lock.` when there is nothing
  to do. A real install is unchanged. MEASURED against Composer 2.11.4, which
  prints its operation counts or `Nothing to install, update or remove` and
  leaves no `vendor/` behind either way.
  `--download-only` reports the cache instead — `archives N (in the cache;
  nothing installed)` and `N archive(s) in the cache. Nothing was installed and
  vendor/ was not changed.` — because the cache is the whole product of that
  run, and `installed 0` is true and reads as a failure.

- **`install --download-only` unpacked every package into `vendor/`.** It ran
  the placement loop and stopped after it, leaving a tree with packages in it
  that no `installed.json` described, no autoloader could load and nothing had
  recorded — so the next install redid all of it. `ppkg help install` has
  described the flag as "fill the cache and stop; write no vendor tree" the
  whole time, which is what it does now. Composer downloads every
  operation's package and then returns *before* executing a single install or
  update (`InstallationManager::downloadAndExecuteBatch`, and `execute()`
  returns before `$repo->write()`, with `dumpAutoloader` already cleared in
  `Installer::run`); measured on a fresh tree, it leaves no package directory,
  no `vendor/autoload.php` and no `installed.json`. ppkg stops at the same
  point now — after the prefetch, with the cache warm and nothing placed.
  Two things came with it. **`post-install-cmd` runs**: `--download-only` does
  not clear `runScripts`, only `--dry-run` does, so Composer dispatches both
  halves of the pair — ppkg fired the pre hook and skipped the post one, which
  breaks the build stage the flag exists for. And **a failed download fails
  again**: the prefetch swallows one on purpose because the placement pass
  reports it by name, and `--download-only` no longer reaches that pass, so
  without a guard a dead network would have printed the cache line and exited 0.
  `prefetchAll` stats each archive against the new `fetch.cachedPath` once the
  workers finish and returns the packages still missing; the run names them and
  exits 1.
  `--dry-run` wins when both flags are given, which is Composer's precedence —
  a dry run clears `executeOperations`, so the download-only path is never
  reached and the pair prints an ordinary dry run's `Package operations: 1
  install` and `- Installing …`, measured. The first cut of this change had the
  precedence the other way in both the installer and the report, and reported
  `Nothing to install` over a `vendor/` that needed all 107 packages; it was
  found by running the two flags together on a real tree.
  Twenty rows in `test/parity/install-lock/`, over a dist served by a
  local `php -S` so the cache has something to warm — including the one that
  keeps the rest honest: with the server then stopped, a plain `install` must
  still build a complete tree from the cache alone. With the stop moved back
  after the placement loop 4 rows fail; with the missing-archive guard removed,
  2; with the two flags' precedence reversed, 2; and with `--download-only` made
  a no-op entirely, 8.

- **`ppkg status` reported a stale tree as green.** It read ppkg's cache-side
  stamp table and nothing else, and a package with no stamp — one any
  `composer install` placed, or any tree whose cache has been cleared — was
  counted as "not checked" and then included in the `N package(s) match the
  lock` headline, which made the headline a count of packages it had NOT
  checked. MEASURED on a tree holding acme/lib 1.0.0 under a lock naming 1.1.0:
  `✓ 1 package(s) match the lock`, exit 0. It reads
  `vendor/composer/installed.json` as well now, reports the drift as
  `installed as 1.0.0, lock says 1.1.0`, exits 1, and counts only the packages
  something could actually speak for — the rest are named and reported as
  `N not checked`. Path repositories are excluded explicitly rather than by
  having no stamp: a symlink into the user's own source tree is modified by
  design and its metadata says nothing about its contents.
  The line names whichever thing actually moved. A branch constraint keeps one
  version string across every commit on it, so a package at `8.1.x-dev` under a
  lock naming `8.1.x-dev` and a different commit used to be reported as
  `installed as 8.1.x-dev, lock says 8.1.x-dev` — a real drift described by a
  line that repeated itself. It now reads
  `8.1.x-dev installed at 77aaed12, lock says 89ea0aac`. Measured on this
  repository's own tree, where symfony/cache is in exactly that state.
  This is not `composer status`, which asks whether a source-installed package
  has local modifications and answers `No local changes` on that same tree
  (measured). Both answers are now pinned as rows.

- **`validate --strict` failed a project with no lock, where Composer passes.**
  ppkg counted its own "no composer.lock — installs will not be reproducible"
  line as a warning, and `--strict` turns a warning into exit 1. It is a NOTE
  now: printed, and counted in neither bucket. The same rule is applied to the
  autoload-path findings, which Composer's validator — never touching the
  filesystem — does not have at all. A finding that moves the exit code where
  Composer leaves it alone makes every parity claim about the command false.
  This was a declared divergence in `test/parity/readonly/RECORDED.txt`; it now
  reads `ok`.

- **`ppkg validate composer.json` refused the file argument Composer takes.**
  Composer's `[<file>]` names the manifest to check; ppkg exited 2 with "takes a
  project directory, not a file". It takes the argument now, and reads the
  project root from that file's directory as `Factory::create` does, so the lock
  and `vendor/` beside the named file are the ones checked. A DIRECTORY is still
  accepted there, which Composer does not accept. The second declared divergence
  of `readonly/RECORDED.txt`, also now `ok`.

- **A manifest with a repeated key was refused outright.** Zig's JSON parser
  rejects a duplicate field by default; PHP's `json_decode` keeps the LAST one,
  and Composer validates and acts on the manifest it got. `manifest.parse` and
  `contenthash.of` now read such a file the way PHP does, so the repetition
  changes one command's output — `validate` reports `Key require is a duplicate
  in ./composer.json at line 6`, as a warning — instead of making every command
  refuse the project.

- **A failed `audit` printed a Zig declaration at the operator.** `The advisory
  source https://repo.packagist.org could not be read (NetworkDisabled)` — all
  five call sites passed `@errorName(e)`, so the one message a refused audit
  prints named the branch of the enum rather than the thing to go and fix. The
  sentences already existed in `filterReadReason`; the reporter takes the error
  now and uses them.

- **A resolve served from a stale cache said nothing.** When a repository could
  not be re-read, this fell back to the cached copy — correctly, and silently.
  Composer says so in as many words (`"<url> could not be fully loaded (<reason>),
  package information was loaded from the local cache and may be out of date"`),
  and the silence made the most consequential thing a resolve can do invisible: a
  lock written from last week's metadata was indistinguishable, in the output,
  from one written from today's. It now warns, and names offline mode as the
  cause when that is the cause. A FLAG and not a count, deliberately — one
  document is read more than once per run, so the first cut said "2 metadata
  documents" for a project with exactly one.
- **A refused request could be cached as an absence.** Both the metadata reader
  and the `vcs` driver's `composer.json`-at-a-sha cache record "there is no such
  document" as an empty file with the same lifetime as a hit. On any transport
  failure that is already guarded in the metadata reader, which records a miss
  only for an authoritative 404 — but the `vcs` driver wrote the marker for ANY
  failure, so a run that could not reach `raw.githubusercontent.com` taught the
  cache that a commit has no manifest, and the next run believed it. Neither
  records anything now for a request that was refused rather than answered.
- **`diagnose --offline` left the screen looking as though packagist had been
  reached and found healthy.** The check was omitted outright rather than
  reported as skipped. Composer prints the line — `Checking http connectivity to
  packagist: SKIP Network is disabled by COMPOSER_DISABLE_NETWORK.` — and counts
  it as neither a pass nor a failure; so does this now, under both `--offline`
  and the variable.

- **A `path` package with no `version` of its own was given the wrong one in five
  of nine git shapes**, which means a different `composer.lock` — and then a
  different `vendor/` — than Composer writes from identical inputs. The guess was
  reading the refs for a branch that points at HEAD's commit, where Composer
  reads the current-branch MARKER in `.git/HEAD`; it was taking `basename` of the
  ref, so `feature/x` locked as `dev-x`; and it never looked for a tag, which
  Composer prefers while HEAD is detached. All four git answers now match
  Composer's on all nine shapes: `dev-<full branch name>` while a branch is
  checked out, the tag verbatim when detached on one, `dev-<sha>` when detached
  on none, `dev-main` with no git at all.
  The shape that found it is the one every submodule of the hkm kernel is in — a
  detached HEAD on an ANNOTATED tag whose objects have been packed, where
  `refs/tags/<tag>` names the tag object rather than the commit and no `^{}` peel
  line exists. The kernel's committed lock holds `0.1.4` for `phpshots/bind-it`;
  this tool derived `dev-master`, so that lock could not be regenerated by ppkg
  alone. Tag lookup now reads loose `refs/tags/**` recursively, then `packed-refs`
  with its peel lines, and falls back to `git describe --exact-match --tags` only
  when neither file answers. Pinned by the new `test/parity/path-version/` suite,
  nine shapes side by side with real Composer; with the fix taken back out, five
  rows fail.

- **`list`, `about` and the bare screen no longer drop what follows them.**
  `ppkg list --no-such-flag` exited 0: the branch printed its screen and never
  looked at the rest of the argv. Every other command of this tool exits 2 for
  an unknown option and Composer exits 1, so the one command a newcomer types
  first taught them the wrong thing about all the others. All three refuse an
  unknown option now, and a positional too — there are no command namespaces
  here for `list` to filter by, and `about` never took an argument. `global`
  needs no rule of its own: it is a prefix, so the refusal is the forwarded
  command's, in either position. `help` is left alone deliberately — `composer
  help --no-such-flag` also exits 0 and prints the screen.
- **The global flags reach the bare screen.** They were applied on the way to a
  command, and the bare screen is not one, so `ppkg -q` printed all 103 lines of
  the index where `composer -q` prints none, and `ppkg -d other/project` listed
  the CURRENT directory's scripts.
- **An empty argument is the default command, not an error.** `ppkg ""` answered
  `Unknown subcommand ''`, where `composer ""` prints the index — reached by any
  wrapper writing `ppkg "$CMD"` with the variable unset. It resolves rather than
  giving way to a real word behind it, which is also Composer's behaviour:
  `composer "" list` exits 1, because `list` has become the screen's argument.
- **Composer's `--format`, `--raw` and `--short` on `list` and `help` are
  refused rather than dropped.** They are real options there and Composer
  honours them — `composer help show --format=json` prints that command's
  definition as JSON — so a reader piping to `jq` was handed decorated human
  text at exit 0, the one failure a script cannot detect. There is one shape of
  this tool's screen; it now says so and exits 2. `-h` outranks a command's own
  options under Composer in either order, so `ppkg show -h --format=json` is
  refused too.

  The four above are pinned by `test/parity/screen-commands/` (44 rows), which
  compares exit status with Composer on each and keeps both sides of every
  divergence.
- **`ppkg install -fo` and `ppkg init -nf` no longer answer `Unknown option
  '-f'`.** Both commands take `-f` — `--force` — and the separated `-f -o`
  always worked, but the cluster table that splits `-fo` did not carry the
  letter, so the clustered spelling Composer accepts was refused here.
- **Eight wrong claims on the help screens, found by comparing them with
  Composer's own descriptor rather than with the binary.** `suggests --list`
  advertised `-l`, which the parser refuses; `validate --with-dependencies`
  advertised `-w`, where the parser takes `-A`; `show` advertised `-a` for both
  `--all` and `--available`, and `install` advertised `-o` for both `--optimize`
  and `--optimize-autoloader`; `outdated --patch-only` and `search --type` hid
  the letters `-p` and `-t` that the parser has always taken; `audit --format`
  was described as "text or json" when the command takes table, plain, json or
  summary and REFUSES `text`; and `repository <action>` was documented as
  required when the parser defaults it to `list`. A screen that advertises a
  flag the parser refuses is the defect a self-test cannot find, so
  `src/cli.zig` now holds the screen, the cluster table and the parser together
  in one test.
- **`ppkg about -h` printed `--ansi` and `--no-ansi` as two rows, where
  `composer about -h` prints `--ansi|--no-ansi`.** `--ansi` is Composer's one
  NEGATABLE option: Symfony models it as a single option with two spellings, and
  the screen and the markdown descriptor print one row for it while the JSON and
  XML descriptors split it into two, the second with a generated description.
  `src/help.zig` carried two authored rows instead, so three of the four shapes
  disagreed with Composer. It is now one row with `negatable`, expanded per
  shape. Found by a parity row that counts the groups a comparison SKIPPED: 92
  markdown options against 22 in XML, and the 70-group gap was this.
- **`--ansi` and `--bump-after-update` carried the wrong default.** `--ansi` is
  a tri-state whose unset value is `null`, not `false`; an option whose value is
  OPTIONAL defaults to `false`, not `null`, because "not given" and "given with
  no value" are different states. Both are visible only through the descriptor,
  which is how they were found.
- **An atomic file rewrite no longer widens the target's permissions.** Writing
  through a staging file and renaming gave the target the staging file's mode,
  so every config write dropped a restricted file to the default — including
  `auth.json`, which holds tokens, and `$COMPOSER_HOME/config.json`, which is
  created at 0600. **Anyone who ran `ppkg config` against either file should
  check its mode.**
- **`COMPOSER_DEV_MODE` is the run's, not always `1`.** Every script of an
  `install --no-dev` was told it was part of a dev install. The value now comes
  from the run on each path, and on the autoload-dump path alone it is left
  alone when the environment already carries it, which is Composer's rule.
- **`run-script` passes its arguments to the script.** They were being dropped in
  silence: `ppkg run-script test --filter=X` ran the script with no arguments and
  said nothing, and `@additional_args` reached the shell as a literal word. They
  are now appended — escaped one at a time, so a space, a quote, a glob or a
  `$VAR` survives — or substituted where the script writes `@additional_args`,
  or dropped where it writes `@no_additional_args`, and never appended to a
  `@putenv`. A script written as a list runs every command with them, a
  `@script` reference forwards them after its own written arguments, and `--`
  passes an option-looking argument through.
- **`dump-autoload` runs `pre-autoload-dump` and `post-autoload-dump`.** Neither
  had ever run, so anything a package regenerates from them was silently skipped.
- **The latest-version lookup honours the platform.** `outdated` and `show -l`
  had always answered as though `--ignore-platform-reqs` were passed, naming
  upgrades the project cannot install.
- **The abandoned warning follows the latest release, as Composer's does.** It
  reads `$latestPackage`, which is the installed package only when `--latest`
  found nothing — so `show -l` now warns about a package whose newest release is
  abandoned, and stays quiet about one that has since been picked up again.
- `--cooldown-period=0` is accepted and disables the cooldown for that run,
  instead of being refused as an invalid value.
- `config --unset repositories.<name>` exits 0 for a name that is not there.

### Changed

- **`ppkg bump`'s positional argument is a package name, not a path.** Composer's
  is, and a path there would have silently bumped nothing.
- A usage error still exits 2 where Composer exits 1; that divergence and nine
  others are listed in the README under *What it does not do*.

## [0.5.0] - 2026-12-23

### Changed

- **`init` is `composer init`.** It was a one-shot writer: `--name` required,
  no questions, and a refusal to overwrite. That is a defensible command and it
  is not the one people have in their fingers, so it now follows Composer
  instead of improving on it.

  - **Interactive by default**, with Composer's questions in Composer's order
    and Composer's wording — name, description, author, minimum stability, type,
    license, the two dependency loops, the PSR-4 mapping — then the document and
    `Do you confirm generation [yes]?`. `-n`/`--no-interaction` takes every
    default, and so does a stdin that is not a terminal, which is the rule
    Symfony applies and therefore the rule a script already depends on.
  - **`--name` is optional**, guessed as `<vendor>/<directory>` from
    `COMPOSER_DEFAULT_VENDOR`, git's `github.user`, `$USERNAME` or `$USER`, with
    the directory name put through Composer's own sanitiser (camelCase splits on
    a hyphen BEFORE lowercasing, so `MyCoolApp` is `my-cool-app`). `--author`
    is guessed from `COMPOSER_DEFAULT_AUTHOR`/`COMPOSER_DEFAULT_EMAIL` or git's
    `user.name`/`user.email`, and offered only when both halves are known.
  - **The whole option set**, short forms and `--flag=value` included: `-l`,
    `-a`, `-s`, and `--repository` (a URL, a `.json` path or a JSON object),
    which was the one flag missing. `--require` takes all three spellings
    Composer documents — `foo/bar:1.0`, `foo/bar=1.0` and `"foo/bar 1.0"`.
  - **The same refusals, with the same messages and exit statuses**: the
    lowercase-only name pattern (and its quirk — a double hyphen is legal in the
    package half, not the vendor half), `Option <pkg> is missing a version
    constraint` for a bare `--require`, `Invalid email` and `Invalid author
    string` told apart, and a bad `minimum-stability` caught after the write by
    the schema's enum, which deletes the file again as Composer does.
  - **The same file**, down to key order — which is not alphabetical, not the
    documented option order, and puts an EMPTY `require: {}` last while a
    non-empty one sits sixth. It also creates the autoload directory, appends
    `/vendor/` to `.gitignore` and `composer.lock export-ignore` to
    `.gitattributes` when asked, and offers to install what was just required.
  - **`--force` is now inert.** `composer init` has no such flag and overwrites
    without one, so honouring it would have been the single difference that
    breaks a line moved across. It is still accepted, so an invocation written
    against the older behaviour still runs.

  Two differences remain and are deliberate. After `init` in an empty
  directory there is no `vendor/autoload.php`: Composer dumps one, and
  `ppkg autoload` maintains an installed tree rather than inventing one, so the
  dump is skipped until there is a tree — `ppkg install` writes it. And the
  interactive package search prints what it found and asks for the name, where
  Composer offers a numbered list to pick from.

### Added

- **`report.ask` and `report.confirm`**, and an `ask` member on the sink. The
  package still never touches stdin: a host supplies the reader, exactly as it
  supplies the writer, and a host that supplies neither gets a tool where every
  question takes its default.

## [0.4.0] - 2026-12-22

### Added

- **A `path` repository's `options` are read.** All four keys
  `PathRepository::initialize` honours, none of which this package parsed
  before — the string `"options"` appeared nowhere in `src/`:

  - `versions` pins a named package, overriding even a declared `version`. The
    hkm kernel uses it for `alfacode-team/http`, so `update` REFUSED a project
    that Composer locks without complaint.
  - `symlink: false` mirrors instead of linking, and rides into the lock as
    `transport-options.symlink`.
  - `relative` is appended by `__construct` when absent; `false` stores the
    absolute symlink target.
  - `reference` chooses what `dist.reference` is: `none` omits the key,
    `config` hashes, `auto` takes the git HEAD of a working copy and keeps the
    hash for a submodule or a worktree, where Composer's `is_dir('.git')` is
    false too.

  The reference is `sha1($json . serialize($this->options))`, so every option
  key is inside it whether the installer reads that key or not. `phpserialize`
  — a new public module on `root.zig` — reproduces PHP's `serialize()` over the
  json-decoded value space, numeric-string array keys included, against a
  corpus recorded from PHP 8.5. It reproduces the reference in the hkm kernel's
  committed lock exactly.

- **`test/parity/path-options/`**, eight shapes over one fixture, each tool
  writing its OWN lock and then installing it, so a row that agrees proves the
  writer and the reader agree. 16 rows, no differences.

### Changed

Each of these produces a **different lock, and so a different vendor tree**,
for a project that was already resolving without an error.

- **A path package's version has four sources, and three were missing.** In
  `PathRepository::initialize`'s order, each only when nothing earlier named
  one: the declared `version`, `options.versions`, `COMPOSER_ROOT_VERSION`
  when `git rev-parse HEAD` answers the same commit in the package and in the
  project — the monorepo shape — and finally the guess.

- **The guess reads the repository the package BELONGS to.** Composer guesses
  by running git inside the package directory, and git walks up, so a
  `packages/x` with no `.git` of its own is named after the branch of the
  repository it sits in. This package stopped at the directory: measured on a
  project checked out at `topic`, Composer said `dev-topic` and this said
  `dev-main`. That was a wrong version in the lock, silently, for every path
  package in a monorepo not on `main`. With no git anywhere above it the
  answer is `dev-main`, not `dev-master`.

- **`plugin-api-version` is `2.11.0`.** It was `2.9.0`, the value from Composer
  2.10.3, against a 2.11.2 baseline — every lock this wrote named an older
  plugin API than the Composer it claims parity with. Re-derived from the
  pinned phar, where `runtime-api-version` was re-checked and is unchanged.
  Re-derive both whenever `.composer-baseline` moves.

- **A path package's `minimum-stability` no longer reaches the lock or
  `installed.json`.** `ArrayDumper::dump` writes it only for a
  `RootPackageInterface`.

- **A scalar `scripts` entry is `(array)`-cast**, as `ArrayLoader` casts it, so
  `"test": "phpunit"` is `["phpunit"]` in both files.

### Fixed

- An **absolute `url`** on a `path` repository was joined onto the project
  root, producing a path that does not exist — and so a repository that was
  silently empty rather than one that failed.

- A symlinked path package now gets Composer's exact link: the target
  `realpath`ed with a trailing `/`, relative or absolute according to
  `transport-options.relative`, which defaults to true the way Composer's
  `+ ['relative' => true]` does. The trailing slash was a **recorded
  divergence** in `test/parity/tree/` — both links resolved to the same
  directory, so only the pinned string said which was true — and that row is an
  agreement now, asserted against the exact text rather than against the other
  tool.

- `audit`, `show`, `why`, `licenses`, `status`, `outdated`, `fund`, `suggests`
  and `prohibits` resolved the layout with a null environment, so
  `COMPOSER_VENDOR_DIR` and `COMPOSER_BIN_DIR` reached none of them. They read
  the tree the project configured.

### Documented

- `docs/COMPOSER-PARITY.md` records the `path` `options` table, the four
  version sources and the `plugin-api-version` re-derivation — and two rows of
  it that had gone stale are corrected: **"No plugin execution"** in Part 5,
  which stopped being true when §2.14 moved out of the blocked column, and the
  **inline-alias gap** in §2.5, which has had its own parity suite since.

- The embedded `ClassLoader.php` and `InstalledVersions.php` were re-hashed
  against the pinned 2.11.2 phar and are byte-identical to it.

## [0.3.0] - 2026-12-20

### Added

- **A release can now be signed on every platform it ships to**, through one
  credential-gated script, `.github/scripts/sign.sh`. Authenticode on the
  Windows binary, the `.msi` and the setup `.exe` via `jsign` — which signs PE
  and MSI alike on Linux, so the assets are signed in the job that cross-builds
  them rather than shipped to a Windows runner and back. Developer ID on the
  macOS binary inside its tarball, then `productsign`, Apple's notary service
  and a stapled ticket on the `.pkg`. `rpm --addsign` on the `.rpm`, and a
  detached GPG signature over `SHA256SUMS`, which is the one signature that
  covers the whole release at once.

  With no credentials set, every call prints a `SKIPPED` line and exits 0, so a
  fork, a pull request and a local `package.sh` produce exactly the assets they
  produced before. With a credential group HALF set it fails the release
  instead: an Azure endpoint with no client secret is a misconfigured release,
  not an unsigned one, and shipping unsigned bytes quietly is how that goes
  unnoticed for a version or two. Every signature is read back with a different
  tool than the one that wrote it, and a signature that does not verify fails
  the release.

  What each certificate costs and what it does and does not buy is in
  `docs/SIGNING.md`, including the part worth knowing before buying one:
  **Authenticode does not clear SmartScreen.** Microsoft removed every EV
  code-signing OID from its Trusted Root Program in August 2024, so OV and EV
  now accrue reputation identically — by download volume against that exact
  certificate — and a renewal starts over. macOS is the platform where signing
  really does remove the warning.

- **Build provenance on every asset**, which needs no certificate and costs
  nothing: GitHub signs a statement that these exact bytes came out of this
  workflow at this commit, verifiable with
  `gh attestation verify <asset> --repo AlfaCode-Team/hkm-ppkg`. It is the only
  attestation here that covers all ten platforms, the six with no runner to
  execute them included. Neither Windows nor macOS reads it, so it removes no
  warning — it is a stronger claim about origin than a checksum, and it is free.

### Changed

- **`SHA256SUMS` no longer lists `SHA256SUMS.asc`.** A signature over the
  checksum file cannot be listed inside it: the release writes a signature in
  the build job, rewrites the checksums once the macOS `.pkg` arrives, and signs
  again — so the first signature's hash would be recorded and then invalidated,
  and `sha256sum --check` would fail on the release's own signature file.

- **The release notes now report what the release actually carries** instead of
  asserting it. `release-notes.sh` reads the asset list, so the day a signing
  key lands in the repository secrets the notes stop saying the release is
  unsigned, with no second edit anywhere. The previous wording was a sentence
  that would have gone stale the moment signing was wired in.

### Fixed

- **The normal release path would have silently skipped every signature.**
  `auto-release.yml` calls `release.yml` through `workflow_call`, which passes
  **no secrets** unless told to, and `sign.sh` correctly reads an absent secret
  as "this release is not signed" — the right reading for a fork, and
  catastrophic here. The release would have published, every check would have
  been green, and nothing would have been signed. The call now passes
  `secrets: inherit`, and the `id-token`/`attestations` scopes the provenance
  needs, which a called workflow cannot hold unless its caller does.

## [0.2.1] - 2026-12-20

### Fixed

- **`validate` called a correctly locked dev branch an error.** A package locked
  at a dev version was matched against the root constraint on that version
  string alone, so `extra.branch-alias` was ignored. Composer loads every locked
  package through `ArrayLoader`, which turns that field into an `AliasPackage`,
  so the aliased version is one the package genuinely has for constraint
  purposes. The shape is common: a project requiring `psr/http-message` at
  `2.0.x-dev` locks it as `dev-master` with
  `{"dev-master": "2.0.x-dev"}`, and `ppkg validate` reported

      - Required package "psr/http-message" is in the lock file as "dev-master"
        but that does not satisfy your constraint "2.0.x-dev".

  where `composer validate` reported no lock error at all. Only the read-only
  `validate` surface was affected — `install` and `update` never consulted this
  check, so no vendor tree was ever wrong because of it. The alias is now
  *checked* against the constraint rather than merely accepted, so a lock whose
  alias does not cover the requirement is still reported.

### Changed

- `extra.branch-alias` is read in one place. The reader moved from `install.zig`
  to a `branchAlias` method on `lock.Package`, where both callers reach it:
  `install`, which records it as `aliases` in the generated metadata, and
  `validate`. The duplicate it would otherwise have needed is how the two
  surfaces came to disagree in the first place.

## [0.2.0] - 2026-12-13

### Fixed

- **The release could not have built its `.msi`.** Both build jobs installed
  `msitools` and called `wixl`, but in Debian and Ubuntu these are two different
  binary packages from one source: `wixl` builds the installer, `msitools`
  provides the `msiinfo` that reads it back. So `wixl` was never on PATH and
  `package-native.sh` stopped at the `.msi` — after building ten archives, four
  `.deb`s and four `.rpm`s. `ubuntu-latest` now resolves to **ubuntu-26.04**,
  which is where this was measured. Both jobs install `wixl` as well; the
  "Assemble dist" job, which only queries packages, keeps `msitools` alone.

- **One unreadable directory, two different messages, decided by the host.** The
  classmap read check opened the directory without `.iterate`, which does not
  test readability: a mode-000 directory still opens on Linux and fails only on
  macOS. So the same permission error was reported from one place on macOS,
  naming the declared `locked/`, and from `scanTree` on Linux, naming the
  resolved absolute path. The open now asks to iterate, which is what the check
  is about, so both platforms report it from the same place with the path the
  project declared.

- **Every pre-release package was named after `$HOME`.** The `~` that dpkg and
  rpm need in `0.2.0~rc.1` was written literally in a bash replacement,
  `${VERSION/-/~}`, in four places: both native version strings, the names
  `inspect-packages.sh` looks for, and the `apt`/`dnf` commands
  `release-notes.sh` prints into the release notes. **Bash 5.2+ tilde-expands
  the replacement of `${v/pat/repl}`**, so each produced
  `0.2.0/home/runnerci.1`, and `dpkg-deb` refused it: "invalid character in
  version number". Bash 3.2 — stock macOS, and what every local rehearsal ran —
  gets it right, so this was invisible until `packaging.yml` ran it on a runner.

  Quoting it as `"~"` is NOT the fix, and that is the trap worth recording: 3.2
  then embeds the quote characters, giving `0.2.0"~"rc.1`. The `~` now arrives
  through a variable, whose expansion is never tilde-expanded, and all four
  sites are verified under both 3.2 and 5.3. A version with no `-` never
  matched, so plain `0.2.0` was unaffected — only a `-rc` release would have
  shipped wrongly named packages with install commands to match.

- **`ppkg autoload` SEGFAULTED on a classmap glob — in the optimised build
  only, which is the one a release ships.** `expandBraces` returned
  `&.{pattern}` on both of its early-return paths: a pointer to an anonymous
  array in its OWN stack frame, so the caller got a dangling slice. Debug leaves
  those bytes undisturbed and every test passed; ReleaseSafe reuses the frame,
  and `splitScalar` then walked off the end of whatever replaced it. A classmap
  entry with a glob but no braces — `sr*/`, the common case — was enough.

  It was invisible to `zig build test` in both build modes, because no unit test
  calls `expandBraces` through a frame that is later reused. What found it was
  `test/parity/autoload-target`, which builds ReleaseSafe as a release does, the
  first time it ran anywhere but a developer's machine. `return &.{x}` now
  appears nowhere in `src/`; the two sites allocate.

- **One subsystem, two readers, opposite answers — the filter and advisory
  divergences the key audit turned up.** Auditing what `compat` claimed about
  eight repository keys (below) meant reading what the code actually does with
  each, and that found six divergences from Composer 2.11.2 in the code itself.
  Five were one cause: the same document parsed by two different functions.

  - **`filter` was read twice with opposite defaults.** `policy.filterDocOf`
    (install, audit) applied Composer's rules. `policy.repoPolicy` (update) had
    its own copy that defaulted a list's `enabled` to **true**, never looked at
    `metadata` or `api-url`, ignored the project's own
    `repositories[].filter` switch, and took `summary-url: ""` for a url.
    Composer is `ComposerRepositoryFilterInformation`: a list is dropped without
    `(bool) ($config['enabled'] ?? false)` (line 64), the urls count only when
    non-empty (89, 94), and `metadata` is `?? false` (99). So `ppkg update`
    enforced lists that `ppkg audit` ignored on the same project, and an
    operator who switched a list off was obeyed by two surfaces out of three.
    There is now ONE reader, `policy.filterInfoOf`, and both call it.
  - **The advisory gate skipped a precondition `audit` applies.** Composer reads
    the whole `security-advisories` block only inside the `metadata-url` branch
    of the root document. `audit` applied that; the resolve gate did not, so a
    repository publishing advisories without a `metadata-url` was ignored by
    `ppkg audit` and blocking on `ppkg install`.
  - **The advisory path had its own, weaker url builder.** `packagist.substitute`
    replaces every `%package%` — its comment says why: the placeholder "appears
    twice in some hand-written `metadata-url` values, and once is not enough" —
    but `advisory.MetaCtx.urlFor` was a second copy that replaced only the
    first, and returned the template unchanged when there was no placeholder at
    all. Both paths now go through `packagist.urlFromTemplate`, which also
    lowercases the name as Composer does; a repository serving documents off a
    case-sensitive filesystem answers only the lowercase path, and nothing
    upstream was lowercasing anything.
  - **That path was fail-open.** Each advisory document was fetched with
    `catch continue`, so a wrong url, a 5xx or a refused connection all came back
    as "this package has no advisories" and were never reported as unreachable.
    It is the same shape as the 414 fixed above, in the branch that fix did not
    touch. Only an authoritative 404/410 is now read as "no such document".
  - **`package` repositories were screened by `install` alone.** It refuses one
    that declares `filter`; `update` did not look and `audit` did not consult
    them, so the same project was screened by one command and not the others.
    Composer treats a package repository as a filter provider like any other.
  - **The solver skipped a lookup Composer always makes.** `answeredFor` treated
    a demand as settled when an already-chosen package `provide`s or `replace`s
    that name, and never fetched the real package of that name. Composer calls
    `markPackageNameForLoading` for every require target
    (`PoolBuilder.php:554-555`; the one exception, `skippedLoad`, is about a
    partial update), so the real package goes into its pool beside the provider
    and the solver chooses. This produced a different tree whenever a package
    provides a name that really exists — a fork providing what it forked. The
    lookup now happens; the provider still answers for a name no repository has
    heard of, which is what makes a polyfill work, and for a name whose real
    versions cannot satisfy the demands in force.

  Four of the six could change which version a project installs, so all 14
  parity suites were re-run rather than the three obviously affected ones.

- **`compat` told operators their security data was ignored, while the code
  enforced it.** `hkm ppkg compat` raised ONE finding naming every repository key
  it does not act on, explained by one sentence covering all of them. Eight keys
  went through that sentence, and it was audited key by key against Composer
  2.11.2's source on 2026-12-13: **five of the eight were wrong.**

  - `security-advisories` — "advisories from this repository are not consulted".
    They are: `policy.advisoriesFor` fetches them, the resolve gate blocks on
    them, `audit` reports them.
  - `filter` — "read and not acted on". The malware list is enforced on
    `install`, `update` and `audit`, and `install` **refuses** a repository that
    declares `api-url`, one with no `summary-url`, and a `package`-type
    repository that declares `filter` at all. That is a `warning`, so it read as
    "install proceeds" about conditions that stop it.
  - `metadata-changes-url` — warned as a divergence, but Composer 2.11.2 does not
    read the key either: it appears in that version's
    `res/composer-repository-schema.json` and in no PHP file.
  - `list` and `search` — true that they are unused, and inconsequential:
    resolution never enumerates a repository, `show --available` is refused, and
    Composer uses `search` for discovery UI only.
  - `mirrors` — the one specific claim, "so the lock's dist urls differ from
    composer's", is **false**. Composer's lock `dist.url` is the origin url too
    (`ArrayDumper`); what differs is the `dist.mirrors` array beside it, and that
    Composer puts a `preferred` mirror first and falls back to the next url when a
    download fails.

  Every one of the five removed keys is declared by **packagist's own root
  document** (`list`, `search`, `providers-api`, `filter`,
  `metadata-changes-url`, `security-advisories`, fetched 2026-12-13). So any
  project declaring packagist explicitly got a six-key warning about the
  repository this tool is measured against — and `compat` is the single authority
  on whether a project can move to ppkg. An operator told their advisory and
  malware data is ignored has every reason to switch the gate off.

  `Protocol.ignored` now carries only `mirrors`, `providers-api` and `includes`,
  and `compat` emits **one finding per key**, each saying what that key costs.
  The lumping was the root cause, not the wording: one sentence cannot describe
  eight keys whose consequences differ, and the only way it could was by being
  wrong about most of them. The v1 block no longer calls `includes` a "composer
  v1 layout" — nothing in Composer 2.11.2 does — and the stale "understood but
  not acted on" comment above `policy.repoPolicy` is gone.

  Reading each key against Composer also turned up six behavioural divergences in
  the same subsystem — the entry above fixes all six, and
  `docs/COMPOSER-PARITY.md` §2.13 keeps a record of what each one was.

- **The advisory gate stopped applying to any project big enough to need it.**
  The security-advisory API was asked with a GET carrying one `packages[]`
  parameter per package name, all of them in one request. Packagist answers that
  up to a point and then stops: measured against the live endpoint, 150 names is
  6,646 bytes of URL and comes back `200`, while 220 names is 9,726 bytes and
  comes back **414 URI Too Long**. Resolving `laravel/framework ^11` asks about
  **335**.

  What made it a security defect rather than a failed request is the default
  either side of it. An advisory list that cannot be fetched is *tolerated* —
  `policy.ignore-unreachable` is on for `install` and `update`, which is
  Composer's own default (`IgnoreUnreachable::default()` is
  `audit:false, install:true, update:true`, read off the 2.11.2 phar). So the
  414 did not fail the run. It printed one warning and resolved as though the
  project had no advisories at all. On `laravel/framework ^11` that wrote a lock
  pinning `v11.57.2`; `ppkg audit --locked` on that very lock then exits 1 with
  40 advisories, one of them `high`, and Composer refuses to resolve it at all.

  The request is now a **POST with a form body, in batches of 500** — the same
  shape and the same batch size as Composer
  (`ComposerRepository::requestAdvisories`, `ADVISORY_API_BATCH_SIZE`). A body
  also keeps the project's dependency list out of every proxy and access log on
  the path, which a query string cannot. `fetch.post` applies `secure-http`, the
  credential lookup, client certificates, the CA settings and `process-timeout`
  exactly as the GET path does; neither path follows a redirect on a POST,
  because curl and `std.http.Client` would both reissue a 301/302/303 as a
  bodyless GET and answer a question about no packages.

  **No test could have caught it.** Every fixture in `test/parity/` was a handful
  of packages, comfortably under the limit, so a one-package graph was gated
  correctly while a real one was not. `test/parity/audit/run.sh` now audits a
  lock of **606** packages: both tools make exactly two requests, both POST, both
  ask about all 605 versioned names (500 + 105 each, from the fixture server's
  own log), and both report the advisory that only the second request can carry.

- **The release pipeline could not publish, and CI was red on both hosts.**
  Three steps ran `ppkg init --name x` and then `ppkg validate`, under a shell
  with `set -e`. `validate` reports a manifest with no `description` as a
  **publish error and exits 2** — so each of those steps asserted a failure.
  Composer behaves identically (`composer init --name x -n` then
  `composer validate` also exits 2), so ppkg was right and the steps were wrong;
  they now pass `--description`. Because `smoke` gates `release`, this blocked
  every release, not just the check.

- **`install.sh` could ask for an archive no release ships.** It validated the
  operating system and the architecture SEPARATELY and then joined them, which
  accepts pairs that do not exist — `macos-riscv64`, `macos-armv7`,
  `freebsd-armv7`, `freebsd-riscv64` — and `freebsd-aarch64`, which does exist
  and simply was not built. All five ended as a 404 from the download step: the
  least useful way to learn a platform is unsupported, and nothing in CI would
  have noticed. There is now a `case "$OS-$ARCH"` guard that refuses an
  unsupported pair BY NAME, `freebsd-aarch64` is built and shipped (ten
  platforms), and `.github/scripts/check-targets.sh` fails CI when `install.sh`,
  `install.ps1` and `.github/targets.txt` disagree in EITHER direction — an
  installer asking for something unbuilt, or a target built that no installer
  will ever request.

- **`test/parity/p7-rootversion/` could not run on a fresh machine.** Its fixture
  repositories ran `git commit` with whatever identity the machine had, and a CI
  runner has none — so `git` refused with "Please tell me who you are" and the
  harness reported a setup failure as a parity failure. The identity is now set
  per fixture repository, never globally, because a test must not edit the
  user's own git configuration.

- **`^` and `~` on a branch-alias operand computed the wrong upper bound.**
  `^1.x-dev` and `~2.0.x-dev` resolved to a range Composer does not agree with,
  which is a wrong VERSION rather than a wrong source but still a tree neither
  Composer nor a lock file would produce. 121 disagreements against real
  `composer/semver`, now 0. The shape appears whenever a package requires a
  development branch of a sibling, and neither older corpus reached it:
  `src/testdata/semver_corpus.json` and `src/testdata/version_parse.json`
  contain zero rows of that form, so six thousand green rows said nothing about
  it. Found by the new interval corpus (see **Added**), which is the argument
  for adding corpora rather than for adding cases to the ones you have.

- **`audit` reported a malware-listed package as clean.** On a lock naming a
  package Packagist's malware list flags, `ppkg audit` exited **0** where
  `composer audit --locked` exits **1**. Exit 0 is a positive assertion of
  safety, so this was a false negative on a security question. The malware list
  is now evaluated as Composer evaluates it, and `config.policy` is enforced by
  the gate on `install` and `update` rather than merely recorded. `audit` also
  now reads the INSTALLED set by default and the lock only with `--locked`,
  which is Composer's default and was previously documented the other way round.

- **`--advisory-only` and `--no-fail` are gone.** Neither is a Composer option,
  and both turned a failed security audit into exit 0. Composer refuses them
  with "The \"--no-fail\" option does not exist."; so does this.

- **`exclude-from-classmap` matched on a bare prefix, so it excluded files it
  should have kept.** `"exclude-from-classmap": ["src/Skip"]` also excluded
  `src/SkipMe`, and an entry containing `*` was dropped entirely — so classes
  were silently missing from the autoloader, or silently present in it, with
  exit 0 either way. The key is a REGEX in Composer, not a glob: `*` becomes
  `[^/]+?`, `**` becomes `.+?`, and the match is anchored at end-of-path or `/`.

- **A `classmap` entry containing a glob was refused; Composer expands it.**
  `"classmap": ["src/*/"]` now resolves (exit 1 → **0**, with the classes
  included), following Composer's `GLOB_BRACE|GLOB_ONLYDIR` rules. A glob that
  matches nothing still exits 1, now with Composer's own message — `The "…"
  directory does not exist.` — while a pattern with no `*` (`[ab]`, `?rc`) keeps
  the different "does not appear to be a file nor a folder" wording, as Composer
  does.

- **An unreadable directory or PHP file under a classmap root was skipped in
  silence.** Both now refuse (exit 0 → **1**), as Composer does. The walk records
  the first failure and keeps going rather than abandoning the root, so one bad
  subfolder no longer hides what is wrong with the rest — which also means
  `--strict-psr` reports the path that could not be read instead of quietly
  returning nothing.

- **`config.bin-compat` was parsed and discarded.** `settings.zig` read
  `auto`/`full`/`proxy`/`symlink` and `bin.zig` never looked at it. It is now
  honoured, and all four values are compared against real Composer across seven
  launcher shapes.

- **Compatibility findings that need the checkout never reached `install` or
  `update`.** The gate called the manifest-only audit, so the root-version guess,
  a `forgejo-token` shape, an unwired script event and the cache keys were
  computed and then read by nobody. `ppkg compat` reaches them too now.

- **`pre-`/`post-status-cmd` and `pre-`/`post-archive-cmd` were declared and
  never raised.** `ppkg status` and `ppkg archive` now run them, in Composer's
  order; a failing `pre-archive-cmd` aborts with exit 1 and writes no archive,
  which was measured rather than assumed. `--no-scripts` is accepted on both
  commands — it is one of Composer's application-wide options, and both used to
  answer "Unknown option" and exit 2.

- **`run-script` with no script argument listed the scripts and exited 0.**
  Composer treats it as an error — exit 1, `Missing required argument "script"` —
  and the listing belongs behind `--list`. The old behaviour meant a CI step
  whose script name went missing passed silently. `run-script --list` now also
  shows `scripts-descriptions`, with Composer's own fallback sentence for a
  script that declares none.

- **`config -g` failed on a machine where `$COMPOSER_HOME` did not exist yet** —
  which is every fresh machine. The parent is created recursively, as Composer's
  `JsonFile::write` does, and the two failure modes are still told apart: a path
  that exists and is not a directory is a different mistake from one that could
  not be created.

- **`$COMPOSER` is honoured: the root manifest's name, and the lock's name
  derived from it.** `COMPOSER=composer-ci.json` is read, written and reported
  everywhere — the lock becomes `composer-ci.lock` by Composer's own derivation
  in `Factory::getLockFile` (a `.json` extension replaced, anything else
  appended to), and `src/rootfile.zig` is the one place either rule lives.
  Previously `"composer.json"` was hardcoded in more than a dozen places, so a
  project driven by the variable was reported as a project with no manifest —
  and worse, the autoloader's static class-name suffix comes from the LOCK's
  `content-hash`, so looking for `composer.lock` and not finding it fell through
  to an invented value, emitting a class under a name `autoload_real.php` does
  not call.

  The ROOT manifest only. A dependency's manifest is `composer.json` wherever it
  came from, because that is the name its author wrote, so
  `manifest.readRoot` takes an environment and `manifest.read` does not — which
  of the two a call site means is now visible at the call site. `create-project`
  clears the variable once the created directory has a `composer.json` of its
  own, as `CreateProjectCommand` does. `$COMPOSER` naming a directory is
  refused, with Composer's own wording, before any command acts.

- **`published-time` is kept in the lock and in `installed.json`.** It was
  dropped, on the recorded ground that `ArrayLoader` had no property for it —
  true when it was recorded, and Composer 2.11 added one
  (`setPublishedDateString`), with `Locker::lockPackages` placing the field
  immediately after `time`. So every lock Composer 2.11 wrote carried a field
  this dropped: `ppkg lock --check` reported a difference on every package of
  every current lock, and `installed.json` was no longer byte-identical. A value
  `ArrayLoader` would reject — an empty string — is still dropped.

- **A declared `composer` repository is now queried.** Satis, Private Packagist,
  `packages.drupal.org` — repositories are searched in declaration order with
  packagist LAST, so a declared repository outranks it. `packages.json` is
  fetched and cached per repository and its `metadata-url` honoured (with
  Composer's `canonicalizeUrl` rule, where a leading `/` is relative to
  scheme+host and not to the repository's path); `/p2/%package%.json` is only
  the default. `available-packages` and `available-package-patterns` skip a
  lookup that cannot succeed, and an inline root `packages` map is read.

  Previously `packagist.Options.repo` was never assigned anywhere in the
  codebase, so only `repo.packagist.org` was ever asked and a private package
  resolved to whatever packagist served under the same name — while `compat`
  reported the repository as fully supported.

- **`{"packagist.org": false}` removes packagist from the resolver's pool**, in
  both declaration shapes, plus the Composer 1 spelling `{"packagist": false}`
  that `Config::disableRepoByName` maps. A package that then has no source
  FAILS and the failure names the repository that was switched off. It was
  being dropped during parsing, so packagist stayed in the pool.

- **`only`, `exclude` and `canonical` are applied, for every repository kind.**
  A canonical repository holding a package ends the search for that name;
  `canonical: false` adds its versions and lets lower-priority repositories
  answer too. Declaring both `only` and `exclude` is refused, as Composer
  refuses it, and a wrongly typed value is refused rather than read as absent.

- **`require` and `outdated` asked packagist and nothing else** — the resolver's
  own defect one command over. `require acme/private-lib` on a project served by
  a private repository either failed on a package the project can see perfectly
  well, or derived a constraint from a PUBLIC package of the same name. Both now
  go through the declared-repository pool.

- **A 5xx from a repository is no longer indistinguishable from a 404.** Every
  non-200 collapsed into one error, so a broken private repository looked like
  an honest "no such package" and the search fell through to the next
  repository. 404 and 410 are now their own error and everything else fails
  closed, naming the repository. The old path also cached the wrong conclusion:
  a failure was recorded as an empty miss file under the metadata TTL, so one
  500 answered "this package does not exist" for the next hour.

- **GitHub's static endpoints are only ever used for github.com.** With
  `github-domains` making GitHub Enterprise hosts classifiable, the
  `raw.githubusercontent.com` / `api.github.com` fast path became reachable for
  a GHE repository — which would have fetched a private package's manifest, and
  then its code, from whatever PUBLIC repository shares its owner and name. A
  listed GHE host is read over its own git remote, guarded by assertions and a
  test that no URL built for such a repository contains `github.com`.

- **A lock entry's `notification-url` comes from the repository that served the
  package**, so a private repository with no `notify-batch` no longer has
  packagist's URL stamped on its packages.

- **A clone that failed over a credential is no longer reported as a clone that
  merely failed.** "No credential is configured for this host", "the host
  refused the credential" and "not found, with nothing configured for that host"
  are three different results, and each names its host.

### Added

- **Every release carries OS-native installers, not just tarballs.** Thirteen of
  them: a `.deb` and an `.rpm` for each of four Linux architectures (amd64 /
  x86_64, arm64 / aarch64, armhf / armv7hl, riscv64), a per-user `.exe` and a
  per-machine `.msi` for Windows, and a `.pkg` for each macOS architecture —
  twenty-three assets per release once the ten archives are counted. A package
  manager that can only be installed by piping a shell script is asking for more
  trust than the thing it installs, and on a managed fleet `curl | sh` is simply
  not allowed.

  Each one is built **from the published archive**, not from a second compile,
  so the binary inside a package is byte-identical to the one in its tarball.
  Then it is read back: `.github/scripts/inspect-packages.sh` makes sixty
  assertions about what the finished files declare and contain — architecture
  headers, versions, install paths, root ownership, the stable MSI
  `UpgradeCode`, that each payload really is the ELF or Mach-O for the
  architecture it claims — and it runs BEFORE `checksums.sh`, so a release that
  would have shipped a wrong package never gets a checksum file at all. Building
  a package and reading its metadata are different claims, and every packaging
  defect found so far was found by the second: a `%{_bindir}` that resolved to
  `/opt/homebrew/bin`, an rpm header carrying the build machine's hostname.

  `check-targets.sh` grew to ask the same question of the packages that it
  already asked of the installers: a platform added to `.github/targets.txt`
  that no `.deb` or `.rpm` architecture maps to would ship a tarball and no
  package, and nothing would fail. It now reads the architecture maps out of
  `package-native.sh` itself and compares them against the target list in both
  directions, with the ARM64 `.msi` recorded as the one declared exception.

  Pre-release versions are translated: dpkg and rpm both sort `0.2.0-rc.1`
  **above** `0.2.0`, because everything after the last hyphen is a packaging
  revision to them, so the packages are named `0.2.0~rc.1`, which both sort
  below the release. `packaging.yml` asserts that ordering on every pull request
  that touches a packaging script, builds the whole set at `0.0.0-ci.1`, and
  inspects it — the version with a suffix precisely because that is the path a
  plain `0.1.0` build never exercises.

  **Nothing is signed**, and the release notes say so on the page itself: no
  Authenticode certificate, no Apple Developer ID, no GPG key on the `.deb` or
  `.rpm`. `SHA256SUMS` is what can be verified today. No package has been
  installed on the OS it targets either — `dpkg -i`, `dnf install`, `msiexec`
  and `installer` are not run anywhere in the pipeline. There is also no ARM64
  `.msi`: `wixl` targets only x86 and x64, so Windows-on-ARM gets the
  `-setup.exe`, which NSIS builds for both.

- **CI runs the recorded side-by-sides, so a difference from Composer turns a
  build red.** `zig build test` replays the committed corpora with no PHP
  present; the fourteen harnesses under `test/parity/` drive the REAL `composer`
  beside the REAL `ppkg` and were, until now, run only when somebody remembered
  to. A regression in plugin execution left the unit suite green.
  `.github/scripts/parity.sh` runs them all (~6 minutes), and a new `parity` job
  runs it on Linux AND macOS — both, because the last real defect these caught
  was one only macOS could see: it resolves `/var` to `/private/var`, so every
  absolute path handed to a plugin had two spellings, and on Linux the row
  passes either way.

  Composer is pinned there to `.composer-baseline`, the version the
  `RECORDED.txt` files were recorded against, so a pull request is judged on its
  own change rather than on a Composer release that landed that morning.
  Catching that is `parity-latest.yml`, which runs the same script weekly
  against whatever Composer is current; its failure means one thing, and the
  fix is to re-record and bump the baseline. R7 is untouched — `composer` is
  needed to VERIFY this package, never to build it or to run it, and nothing
  under `src/` knows it exists.

- **Composer plugins RUN during `install` and `update`.** A
  plugin is a PHP class handed Composer's own object graph, so running one has
  always meant either depending on `composer/composer` (which makes a Composer
  replacement require Composer) or shimming that graph. This is the shim, and it
  is built to fail CLOSED:

  - `src/res/plugin/host.php` loads a shim of the object graph in-process and
    activates each plugin exactly as Composer does — `new $class()`, then
    `activate()`, then the subscribed events.
  - Every question only ppkg can answer — a config value, an install path, and
    the whole of `Composer\Semver\Intervals` and the constraint object model —
    travels back to the Zig side over a line-delimited JSON bridge
    (`src/bridge.zig`) instead of being answered by PHP. `PpkgParsedConstraint`
    holds a handle and a pretty string and contains no comparison code at all.
  - Any member the shim does not implement throws `Ppkg\UnsupportedApi` **naming
    itself**, deliberately not recoverable, so the run stops before the plugin
    can write part of its output. A test asserts both halves of that: the
    refusal names `getLocker`, and the line after it never executed.
  - A preflight pass tokenises each installed plugin and refuses it UP FRONT
    with the list of classes and methods it would have needed, rather than
    discovering the gap half-way through.
  - The shim's surface is generated from its own source
    (`src/res/plugin/manifest.php`) and a test regenerates it and fails the
    suite on any difference: **42 classes, 403 methods, 71 constants, 37 members
    refused by name**, against the 37 `Composer\*` classes the five plugins in
    this workspace reach for (a floor — two more are reachable only as return
    values and appear in no import). `phpstan/extension-installer` and
    `dealerdirect/phpcodesniffer-composer-installer` come out runnable;
    `cweagans/composer-patches`, `php-http/discovery` and `composer/installers`
    come out refused with their missing members named.

  `install` and `update` run it, and ONE host process spans the autoload dump:
  the host pauses after the `pre-autoload-dump` listeners and asks ppkg to dump,
  then carries on into `post-autoload-dump` with the same plugin objects. Two
  processes would call `activate()` twice and discard whatever the plugin put in
  `$this`. A plugin's `setAutoload`, `setDevAutoload` and `setExtra` are read
  back off the bridge and applied to the root package before the dump, so a rule
  a plugin adds reaches the generated files.

  The evidence is `test/parity/plugins/`: the real `composer` beside the real
  `ppkg` over one fixture, **53 rows, no difference** — `diff -r` of both vendor
  trees, each generated autoload file, a fixture plugin's added `psr-4` rule
  reaching `autoload_psr4.php` and a class loading through it, the event order
  under `install` and under `update`, all five states of `config.allow-plugins`,
  `--no-plugins`, a shim-refused plugin as a recorded divergence, and
  `phpstan/extension-installer` off packagist writing a byte-identical
  `GeneratedConfig.php`.

  Seven defects surfaced only when plugins were actually run, having passed
  every unit test: the whole plugin runtime was unembedded, so a shipped binary had no host
  to run; the shim declared five methods on `Composer` that Composer declares on
  `PartialComposer`, and because the preflight reports the DECLARING class, no
  plugin calling `getPackage()` could ever have run; the judge refused on any
  unresolved reference, which was all 22 of `phpstan/extension-installer`'s; five
  bridge methods the shim called were never answered while the PHP-side manifest
  counted them as supported; `MultiConstraint` read its handle as `(int)` of a
  JSON object; and `update` fired four script events where Composer fires two.
  And the seventh, which the parity harness itself caught: every absolute path a
  plugin was handed carried the spelling the user typed, where Composer's carry
  the symlink-RESOLVED one, because PHP's `getcwd()` resolves and Composer bases
  every derived path on it. The same directory, a different string — and
  observable twice over: a plugin stripping `getcwd()` off an install path to
  make it relative kept the whole absolute path, and
  `phpstan/extension-installer`, which writes install paths into a generated PHP
  file, emitted different bytes from Composer's. On macOS, where `/tmp` and
  `/var` are symlinks, that is the normal case rather than an edge one.

  A plugin the shim cannot serve is still refused before the install starts, with
  `--ignore-unsupported` as the documented way past it.

- **`config.allow-plugins` has three outcomes, not two**, matching Composer:
  allowed, silently denied (`false`), and **blocked** (no rule matched at all,
  which Composer exits 1 on). Treating "no rule" as "denied" is why a project
  with no `allow-plugins` block used to look fine here and fail under Composer.
  A key is a case-insensitive pattern in which every `*` is a wildcard, and the
  rules are first-match in DECLARATION order — which is also why
  `composer/package-versions-deprecated`'s hardcoded denial only applies when no
  rule matched: `"*": true` really does allow it (measured, exit 0).

- **The interval algebra — `Composer\Semver\Intervals`.** `get`, `compact`,
  `isSubsetOf`, `haveIntersections` and the `Bound` sentinels as a Zig ENGINE,
  behind a 37,533-row
  corpus at `test/parity/intervals/intervals_corpus.json` generated by `gen.php`
  from the real `composer/semver` and checked in, so the suite re-verifies every
  row with no PHP and no `composer`. Two things it settled that an API's shape
  would have got wrong: `Semver::satisfies` and `Intervals::haveIntersections`
  are different questions — they disagree on 292 of 11,307 pairs, so they are
  separate code paths here — and `Bound::zero()` is `'0.0.0.0-dev'` INCLUSIVE
  while `Bound::positiveInfinity()` is `PHP_INT_MAX . '.0.0.0'` EXCLUSIVE.

- **`config.strict-psr-autoloader` is honoured**, in the one place Composer
  applies it: `install`, `update` and `dump-autoload` read it as `--strict-psr`,
  and a PSR violation makes `dump-autoload` exit 1 and `install`/`update` exit 6.
  `require` and `remove` leave it alone, as Composer does. Verified side by side:
  ppkg `dump-autoload` exit 1 against Composer's exit 1.

- **Fifteen more `config` keys are declared rather than ignored**, each with what
  Composer does with it and what happens here instead, because a key read by
  nobody and reported by nobody is the state this project calls the worst there
  is. `github-protocols`, `allow-missing-requirements`, `bump-after-update`,
  `update-with-minimal-changes`, `store-auths`, `use-parent-dir`,
  `github-expose-hostname`, `bitbucket-expose-hostname`, `source-fallback`, and
  the six cache keys. Three of those carry a measurement that contradicts the
  obvious reading: `source-fallback` is read NOWHERE in Composer 2.11.2, so it
  changes nothing in either tool; `bitbucket-expose-hostname` likewise has no
  reader; and `github-protocols`' effective default is `['https','ssh']`, not the
  raw `['https','ssh','git']`, because `secure-http` strips `git`.

  One of the fifteen, **`cache-ttl`, was found by reconciling the parity document
  against the code rather than by a test.** It was in that document's *honoured*
  list, no accessor read it (`settings.zig:448` records that the accessor was
  deleted for having no caller), and no finding named it — silence on both
  sides. It now says what ppkg uses instead: fixed freshness windows of one hour
  for a metadata document and five minutes for a git mirror, both SHORTER than
  Composer's six-month default, so the cost is extra requests rather than a
  staler answer.

- **Host classification from config.** `github-domains`, `gitlab-domains` and
  `forgejo-domains` decide what a host is, so a GitHub Enterprise instance, a
  self-hosted GitLab and a Forgejo other than Codeberg are each read as that
  kind of host and authenticated with that kind of credential. The first two
  union across config layers and `forgejo-domains` replaces, as Composer does. A
  token in `github-oauth`, `gitlab-oauth`, `gitlab-token` or `forgejo-token`
  also classifies its host.

- **`forgejo-token`** (Composer 2.11), the ninth credential scheme: a
  `{username, token}` pair sent as basic auth, from all four credential sources.
  Its bare-string form is dropped rather than guessed, because
  `BaseIO::loadConfiguration` indexes `$cred['username']` and Composer cannot
  read it either.

- **`use-github-api: false` is honoured** — github.com is read over the git
  protocol instead of its static endpoints, and the lock records the source only.

- **`gitlab-protocol` is honoured** — it decides the `source.url` a GitLab
  package records in `composer.lock`. Unset keeps the declared URL, because
  Composer's choice there depends on project visibility, which only the GitLab
  API reports; `compat` says so rather than letting a guess write the lock.

- **`forgejo` and `git-bitbucket` are accepted as repository types**, now that a
  host's kind comes from config rather than from its hostname.

- **`compat` refuses** a composer-v1-only repository (`providers`,
  `provider-includes`, `providers-url`, `providers-lazy-url`, `includes` with no
  `metadata-url` and no inline `packages`), a `pear` repository, an entry
  declaring both `only` and `exclude`, a wrongly typed `only`/`exclude`/
  `canonical`, a `gitlab-protocol` outside the enum Composer throws on, and
  **installing a project on Windows**. It warns, per repository and by key,
  about `mirrors`, `providers-api` and `includes` alongside a v2 layout — the
  three keys that are genuinely unacted-on, per the audit under **Fixed** — and
  blocks a `config.bin-compat` value outside Composer's enum, which Composer
  throws on. A repository's own `warnings` / `infos` messages are printed, and a
  declared repository whose `packages.json` cannot be read fails the resolve,
  naming it.

- **`docs/COMPOSER-PARITY.md`** — every command, flag, `composer.json` key,
  `config` key, repository type, event and `COMPOSER_*` variable Composer 2.11.2
  has, each with a status, enumerated from `res/composer-schema.json` and
  `composer list --format=json` rather than from Composer's documentation. It
  carries the rules a change has to satisfy, the order the remaining gaps close
  in, and the commands that regenerate its own counts. Written because the
  counts in this file and in the README had already drifted from the code — the
  README claimed 5,881 differential semver rows against an actual 6,046.

- **`test/parity/` — recorded side-by-sides against the real `composer`.** Each
  is a fixture, a `run.sh` that drives both tools over it, and a `RECORDED.txt`
  that `run.sh --record` rewrites; `run.sh` exits non-zero on any difference it
  was not told to expect, so it can be run in CI. They are not part of
  `zig build test`, because they need the real `composer`. (`zig build test`
  itself needs Zig and a PHP interpreter — see **Changed** — but never
  `composer`.)

  `repositories/` serves two local `composer` repositories from `php -S` and
  pins which version each tool resolves for every shape of the `repositories`
  list — declaration order, `canonical`, `only`, `exclude`,
  `available-packages`, an inline `packages` map and the Composer 1 `providers`
  layout — and checks the access logs, because a tool that FETCHES a
  filtered-out package has told the repository what the project depends on even
  if it then discards the answer. `composer-env/` pins `$COMPOSER`: the derived
  lock name, all eight generated files, the static autoloader's class name
  against the lock's `content-hash`, `require`'s write-back, and the refusal.

  One row is a recorded DIVERGENCE rather than a match — a v1 `providers`
  repository, which Composer reads and this refuses — and the check asserts both
  tools still behave as recorded, so a deliberate divergence cannot quietly
  become a different one.

### Changed

- **`zig build test` now needs a PHP interpreter, and fails without one.** Three
  tests spawn the real plugin host over the real bridge, and one regenerates the
  shim's surface manifest from the shim's own source. They FAIL rather than skip
  when no interpreter is found, because a green suite that quietly dropped its
  only end-to-end coverage is worse than a red one. This is PHP the language
  only — never `composer`, at build time or at run time. The probe looks at
  `/opt/homebrew/bin/php`, `/usr/local/bin/php` and `/usr/bin/php`, and `HKM_PHP`
  overrides it with an absolute path; CI installs PHP and makes sure it is at one
  of those paths.

- **The five cache-layout `config` findings are now `config.`-prefixed**, like
  every other config finding `compat` emits. They were the only bare ones, which
  made a report filtered on `config.` quietly shorter than the report itself.

- **`run-script --timeout` is refused rather than reported as an unknown
  option.** It is a real Composer option, so "Unknown option" was a lie about
  the spelling instead of about the capability: nothing here stops a script that
  overruns. Exit 2, with that reason.

- **`--strict-psr` without `-o` now warns.** Composer REFUSES the combination
  (exit 1, "--strict-psr mode only works with optimized autoloader") unless
  `--optimize`, `--classmap-authoritative`, `config.optimize-autoloader` or
  `config.classmap-authoritative` is in play — all four measured. ppkg's scan
  does not need the optimized pass, so it runs and answers, and says that the
  same command fails under Composer. Accepted rather than refused, because
  refusing would delete a check that works.

- **`clear-cache --gc` states the real reason it is refused.** Composer's GC
  expires three cache directories by their own rules; this keeps those roles in
  one cache root, with the install record in it, so a GC needs a per-role policy
  that has not been written.

- **Zig 0.17.1 is now the pinned and minimum toolchain**, replacing 0.16.0.
  `.zig-version` and `build.zig.zon`'s `minimum_zig_version` both moved, and CI
  follows `.zig-version` so it needed no edit. The whole library already
  compiled and tested green on 0.17.1; the migration was three mechanical
  things: `b.args` was removed from `std.Build`, so `zig build run --` forwards
  through `Step.Run.addPassthruArgs()`; `@typeInfo(T).@"struct"` exposes
  `field_names` / `field_types` instead of `fields`, which the sink-coverage
  test in `app/term.zig` reflects over; and `@intFromEnum` / `@enumFromInt` are
  spelled `@backingInt` / `@fromBackingInt`, which `zig fmt` migrates.
  `zig fmt --check` is clean and the whole library passes under it — 330 tests
  at the time of the bump, 454 by the end of the parity work that followed.

  This also settles a split that was costing more than it looked: this package
  pinned a RELEASE while the kernel that consumes it pinned a 0.17 DEV build, so
  the same source was compiled by two toolchains and `autoload.zig` already
  carried a workaround for one of them. A dev pin is also the reason
  `tools/ci/setup-zig.sh` exists in that repository — upstream purges dev builds
  after a few months. One released pin, for both.

### Documented

- **Installing a project on Windows is blocked for want of EVIDENCE, not of
  code**, and the README says so beside the download link. The path is
  implemented — `.bat` launchers beside `vendor/bin/*`, `config.bin-compat`
  honoured for all four values, `scripts` through `cmd.exe`, `;` in `PATH`, the
  project root through ntdll — and the launcher bodies are checked against
  Composer's own `BinaryInstaller` output in a committed corpus. None of it has
  ever been EXECUTED on Windows, and cross-compiling for two Windows targets is
  not a run, so `compat` blocks `install` and `update` there. The asymmetry
  decides the severity: an unnecessary block costs one message telling an
  operator to use Composer, while a wrong permit writes a `vendor/` whose every
  path is wrong. The byte-identical-tree claim is stated as a claim about Linux,
  macOS and FreeBSD, which is what was actually diffed. Whoever first runs this
  on a real Windows machine gets to downgrade the block.

- **A Composer 1 repository is refused, and `compat` does not predict it.** A
  `composer` entry serving the `providers` / `providers-url` layout is read by
  Composer and refused here, because reading it as empty would send every one of
  its packages to packagist instead. The refusal happens at `resolve`, not at
  `compat`: the layout is only visible in the served `packages.json`, and
  `compat` answers from the manifest without touching the network. So such a
  project passes `compat` and is then refused — now stated in the README and in
  `test/parity/repositories/RECORDED.txt` rather than left to be met.

- **`config.policy` — what Composer 2.11 changed, and what is enforced here.**
  2.11 deprecated `config.audit`, introduced `config.policy` defaulting to
  `true`, and blocks `update` / `require` / `remove` on an active advisory, an
  abandoned package, a malware report or a release inside the cooldown window.
  The gate now runs on `install` and `update` here, and `audit` evaluates the
  malware list too — see **Fixed** for what it took to get there, and
  `docs/COMPOSER-PARITY.md` §2.13 for the one thing still owed: on the block
  path, `Advisories.ignores` appears to apply the severity, CVE and remote-id
  ignore rules to PARTIAL advisories, which Composer's `processAdvisories` does
  not. That reading is from Composer's source with no harness row behind it, so
  it is recorded as a suspicion rather than a finding. The audit path is
  measured and does not have the problem.

## [0.1.0] - 2026-09-14

### Added

- **A standalone `ppkg` binary, released for every platform.** Linux x86_64,
  aarch64, armv7 and riscv64 (static musl — one binary for every
  distribution), macOS on Apple Silicon and Intel, Windows x64 and ARM64, and
  FreeBSD, each built ReleaseSafe and attached to a GitHub release with
  `SHA256SUMS`. `install.sh` (`curl | sh`) and `install.ps1` (`irm | iex`)
  install it for the current user, verify the checksum first, and install
  nothing on a mismatch. Releasing is merging a CHANGELOG heading and a
  matching `build.zig.zon` version to `main` — see CONTRIBUTING.md,
  "Releasing". `ppkg --version` / `-V` report the release.

- **`cli` — the command line is part of the package.** It lived in hkm-kernel
  before, so there was no way to run this package without that host.
  `cli.run(allocator, io, env, args, Options)` is what the standalone binary
  runs and what `hkm ppkg` now calls; `Options` carries what only a host knows
  (its spelling, version, release repository, executable path) and
  `Options.extension` adds a host's own commands, which is how `test-env` stays
  in hkm-kernel. Completion scripts are generated for however the tool is
  invoked — `ppkg <cmd>` or `hkm ppkg <cmd>`.

- **`report.setProgram`**, plus `quiet` and `color` on the sink. Messages spell
  the tool `ppkg`; a host's spelling replaces it where it names a command (the
  start of a line, or after a backtick) and nowhere else, so package names,
  URLs and `raw` output are never rewritten. `-q` and `--ansi` reach a host's
  renderer through the two new sink fields, which default to no-ops.

- **The vendor tree no longer needs Composer to bootstrap it.**
  `vendor/autoload.php` and `vendor/composer/autoload_real.php` are now
  GENERATED, from the same templates `AutoloadGenerator` interpolates — every
  conditional included — and `ClassLoader.php`, `InstalledVersions.php` and
  Composer's licence are embedded in `src/res/`.

  They were copied from a donor vendor tree before, which meant that on a
  machine with no donor an install placed every package correctly and then
  reported that it could not produce an entry point, telling the operator to
  run `composer install` once. `runtime.zig` explains why the earlier reasoning
  did not survive that. `composer_source_version` records the Composer release
  the embedded files came from.

- **`include_paths.php`.** A package declaring `include-path` now gets the file
  Composer writes for it, and `autoload_real.php` gets the block that pushes
  those directories onto PHP's `include_path`. Without it such a package cannot
  find its own classes.

- **Partial updates.** `update vendor/name` moves the named packages and pins
  everything else to what the lock already holds, with `-w` / `-W` for their
  dependencies, plus `--root-reqs` and `--lock`. `require` is a partial update
  too, which is what it has always been in Composer: adding one package no
  longer moves the other forty. Verified against `composer update <pkg>` on the
  same tree.

- **`--ignore-platform-reqs`**, its per-name form `--ignore-platform-req=NAME`,
  and the `NAME+` form that lifts a constraint's ceiling while keeping its
  floor. An ignored requirement reports as `ignored`, never as satisfied, and
  suppresses `platform_check.php` — a project that installed against a machine
  it does not satisfy should not get a generated file that refuses to boot.

- **`--prefer-source` / `--prefer-dist` / `--prefer-install`, and
  `config.preferred-install` in both its shapes.** A source install now
  produces a real git working copy at the locked reference, with `.git` and an
  `origin` pointing at the package's own URL — which is what the flag is for:
  editing a dependency in place and producing a patch. `installation-source` in
  `installed.json` reports what the run actually did.

- **`settings.zig` — `config` read from all four layers**, merged per key:
  defaults, `$COMPOSER_HOME/config.json`, the project, then `COMPOSER_*`
  variables. Newly honoured: `optimize-autoloader`, `classmap-authoritative`,
  `apcu-autoloader`(`-prefix`), `autoloader-suffix`, `prepend-autoloader`,
  `use-include-path`, `preferred-install`, `lock`, `archive-format`,
  `archive-dir`, `cache-dir`, `secure-http`, `disable-tls`, `cafile`, `capath`.

- **`repository`, `policy`, `completion` and `list`.** `repository` reads and
  edits `repositories` — list, add, remove, set-url, get-url, enable, disable,
  with `--append` / `--before` / `--after` — writing the array-of-objects shape
  Composer writes, `},{` bracket placement included. `policy add-source`
  records a source and says, every time, that policies are not ENFORCED here.
  `completion` emits bash, zsh and fish scripts. `list` is now the command
  index, as it is in Composer, rather than an alias for `show`.

- **The global flags every Composer command accepts**: `-q`, `-v`/`-vv`/`-vvv`,
  `-n`, `--profile`, `--no-cache`, `--no-plugins`, `--ansi`/`--no-ansi` and
  `-d`/`--working-dir`, peeled off before dispatch so they work everywhere
  rather than on the commands that happened to parse them.

- **Install flags**: `--no-autoloader`, `--download-only`, `--no-progress`,
  `-a`/`--classmap-authoritative`, `--apcu-autoloader`. **Autoload flags**:
  the same two plus `--strict-psr`, which reports every class a psr-4 rule
  claims but could never load, in Composer's own wording and with Composer's
  exit code. **Update flags**: `--prefer-lowest`, `--prefer-stable`.
  **Require flags**: `--fixed`, `--update-no-dev`, `-w`/`-W`.

- **Mercurial and Subversion.** Both read, and each the way its own tool works.

  `hg` gets a `--noupdate` clone in the cache and answers refs, manifests and
  the archive off it, exactly as the git mirror does. Two lists are read, not
  one: Composer merges `hg branches` with `hg bookmarks`, and a repository that
  uses bookmarks as its branch model — common on Bitbucket-era projects — has
  nothing but `default` in the first, so reading only one makes every version of
  such a package disappear with no error at all.

  `svn` gets NO cache, because it is a server protocol: `svn ls`, `svn cat` and
  `svn export` talk to the remote directly, and a mirror would be a second copy
  of something the server is already authoritative for. Its identifiers are a
  path AND a revision (`/tags/1.2.0/@42`) because a Subversion tag is an
  ordinary directory anyone can commit to — a lock recording only the path would
  pin nothing.

  Verified against real repositories: byte-identical `composer.lock` for both,
  and a `vendor/` identical to Composer's except that its source install leaves
  a `.hg` / `.svn` directory behind and this one does not. A bare
  `"type": "vcs"` pointed at either gives the same answer as the explicit type —
  the tool is probed once, up front, and then used for every question about that
  repository.

- **`lib-*` platform versions.** `src/probe.php` is a port of Composer's whole
  `PlatformRepository` library switch, regex for regex — kept as a PHP FILE
  rather than a string in the Zig source so that `php -l` checks it and its
  output can be diffed against `composer show --platform` directly. It is: the
  same 31 libraries at the same versions on this machine.

  Provided aliases are recorded separately from real libraries. `lib-libxml`
  provides `lib-dom-libxml`, and a constraint on the latter is satisfied — but
  it is not a library this machine HAS, and `composer show --platform` does not
  list it either.

- **`custom-headers` and `client-certificate`.** Every credential scheme
  Composer has is now honoured. Custom headers are sent verbatim; a line that is
  not a header is dropped rather than turned into a malformed request.

  Client certificates cannot go through `std.http.Client` — Zig's TLS client has
  no field for one — so a host configured with a certificate is fetched through
  `curl`, and the key passphrase reaches it on stdin rather than in an argument
  that `ps` shows to every user on the machine.

- **`--require-checksums`**, and a count of what arrived without one. A dist
  with no `shasum` is still installed by default (GitHub publishes no digest for
  a generated zipball, so refusing would refuse every `vcs` package, and
  Composer does not refuse either) — but it is no longer silent, and the flag
  refuses for a build that may not ship a byte nobody vouched for.

- `diagnose` checks for `hg` and `svn`, but only when the project declares a
  repository of that kind. A missing tool is a FAILURE there, not a warning:
  without it the repository is unreadable and its package falls through to
  whatever packagist has under the same name.

- **Every repository type Composer reads.** `vcs` on any host, `package` and
  `artifact` — the three that were previously refused, each of which used to be
  a *blocking* finding because resolving without them silently takes the
  packagist package of the same name.

  - **Non-GitHub `vcs`** goes through a bare mirror kept in the cache
    (`git.zig`): refs from `git ls-remote` against the mirror, a manifest from
    `git cat-file blob <sha>:composer.json`, and the code itself from
    `git archive`. One fetch per repository per TTL; every question after that
    is a local read. GitHub keeps its own path because it can skip the clone
    entirely. Verified against a self-hosted remote: **byte-identical
    `composer.lock` and byte-identical `vendor/`**, the latter except that
    Composer's source install leaves a `.git` directory in the vendor tree and
    this one does not.
  - **`package`** repositories contribute their inline definitions. A definition
    with no `dist` and no `source` is REJECTED with the reason rather than
    accepted: it resolves, it locks, and then it fails to install — on whichever
    machine runs `install` next, not on the one that wrote the lock.
  - **`artifact`** repositories are scanned for `.zip`, `.tar`, `.tar.gz`,
    `.tgz` and `.tar.xz`; the version comes from the manifest INSIDE the
    archive, never from the filename. The extracted manifest is cached against
    the file's size and mtime, so a directory of fifty artifacts is unpacked
    once and then costs one `stat` each.

- **Credentials** — `auth.json` (project and `$COMPOSER_HOME`), `COMPOSER_AUTH`,
  and the `config` credential blocks, merged in Composer's precedence order so
  that CI overrides a checked-in value. `github-oauth`, `gitlab-token`,
  `gitlab-oauth`, `bitbucket-oauth`, `http-basic` and `bearer` are honoured, in
  the exact header spelling each one uses. `GITHUB_TOKEN`/`GH_TOKEN` are read
  too, at the lowest precedence — an addition rather than a compatibility claim,
  and documented as one.

  A credential must not follow a redirect to a host the operator never
  configured — every dist URL in a lock is a redirect to somewhere else. The
  first attempt at that used `std.http.Client`'s `privileged_headers`, which
  turned out never to be sent at all; see **Fixed** for what it does now.

- **`tar`, `tar.gz` and `tar.xz` distributions**, and the format is chosen by
  SNIFFING the leading bytes rather than by trusting the extension or the lock's
  `dist.type` — both are written by hand and both are wrong in the wild.

- **Source installs.** A lock entry with a `source` and no `dist` — which is
  what every non-GitHub `vcs` package and most `package` repositories look like
  — now installs, from `git archive` off the mirror (and `hg archive` or
  `svn export` for the other two). No `.git` lands in
  `vendor/`, and the bytes travel the same extractor, and therefore the same
  traversal checks, as a downloaded archive.

- **`extra.installer-paths`** — `composer/installers`' root-package mechanism,
  implemented natively. This is the one plugin behaviour that could not be
  reported and skipped: skipping it does not leave a tree missing something, it
  leaves the tree WRONG, with a WordPress project's plugins in `vendor/` while
  the application looks in `web/app/plugins/`. Verified against Composer running
  the real plugin: same tree, same `install-path` in `installed.json`, same
  `$baseDir`-anchored rules in all five autoload files.

- **`archive`, `diagnose`, `create-project`, `global`, `browse` and
  `self-update`.** `archive` writes tar / tar.gz / zip honouring `.gitignore`
  and `archive.exclude`, and extracts to a tree identical to
  `composer archive`'s. `create-project` produces a project identical to
  `composer create-project`'s. `diagnose` checks the things whose failures
  present as something else — no `git` on PATH reads as a network problem, an
  unwritable cache makes every install re-download silently — and exits non-zero
  only on a genuine FAILURE, never on a warning, because it is a thing CI runs.

- **A composer-plugin report worth reading.** `compat`, run against an installed
  tree, now names each plugin, says whether the project allowed it, and says
  what that specific plugin would have done —
  `phpstan/extension-installer` generates a `GeneratedConfig.php`;
  `cweagans/composer-patches` leaves packages unpatched. A generic "plugins are
  not loaded" is not something a reader can act on.

  `composer/installers` **blocks** when it is installed and the root declares no
  `installer-paths`, because then every location would come from its built-in
  per-framework table, which is not implemented — and the result would be a tree
  in the wrong place rather than a tree with something missing.

- **`require` and `remove`.** The two commands that make this a package manager
  rather than a fast installer: everything before them could only act on
  requirements someone else had written down.

  They are built on a new `jsonedit.zig`, which edits `composer.json` by
  splicing bytes between two offsets rather than decoding and re-encoding.
  Re-encoding is the obvious approach and the wrong one — it rewrites key order,
  indentation, the blank line the author left between sections, and turns `1.0`
  into `1` — so a one-line change arrives as a diff nobody can review.

  Agreement is measured: **1920 operations that `Composer\Json\JsonManipulator`
  itself applied to 109 real manifests** are recorded in
  `src/testdata/jsonedit_corpus.json` as the minimal splice between input and
  output, and the test requires this package to produce the same bytes. It found
  a defect on its first run (a byte-offset bug in the corpus generator, not the
  code) and catches a single extra space when mutated.

  End to end, `require`, `require --dev`, `remove`, `remove --dev`,
  `remove 'symfony/*'` and a constraint-less `require` all produce a
  **byte-identical composer.json and composer.lock** to Composer's, including
  under `config.sort-packages`.

  On failure the manifest is **restored**. A `require` that leaves a package in
  composer.json but not the lock has moved the project into a state neither
  `install` nor `update` can explain, and the person who ran it has no reason to
  suspect the manifest was touched.

- **`config`, `init`, `audit`, `search`, `run-script`, `status`, `bump`,
  `reinstall`, `exec`, `clear-cache`, `suggests`, `fund`, `prohibits`, `home`,
  `about`.** `init` writes a file byte-identical to `composer init -n` given the
  same options — including Composer's key order, which is neither documented nor
  alphabetical. `bump` matches `composer bump`. `audit` reports the same 9 CVEs,
  severities and order as `composer audit --locked` on a vulnerable tree, and
  exits non-zero so a CI step FAILS rather than logging.

- **`scripts` run.** The install-lifecycle events (`pre`/`post-install-cmd`,
  `pre`/`post-update-cmd`, `pre`/`post-autoload-dump`) fire, with every entry
  form Composer supports: a shell command, `@another-script`, `@php`,
  `@composer`, `@putenv`, and a `Vendor\Class::method` callable run against the
  project's own autoloader. `--no-scripts` and `HKM_PPKG_NO_SCRIPTS=1` disable
  them.

  **Only the ROOT package's scripts are ever run.** A dependency's are read for
  reporting and never executed — Composer's rule too, and the reason running
  them by default is defensible: the commands executed are the ones in the
  manifest in front of the person who typed the command, not something that
  arrived in a tarball.

- **`config.vendor-dir` and `config.bin-dir`**, including `{$vendor-dir}`
  interpolation and the `COMPOSER_VENDOR_DIR` / `COMPOSER_BIN_DIR` overrides.
  Both were previously REFUSED by the compatibility audit, which was the right
  call while the installer wrote to a hardcoded `vendor/`.

  The work is in a new `layout.zig`, whose second half is a port of
  `Filesystem::findShortestPathCode` and `findShortestPath` — the functions that
  decide what `$baseDir` is in a generated autoload file and what a
  `vendor/bin` launcher includes. **832 rows generated by calling Composer's own
  implementations** hold it to them, and the corpus caught two real bugs in the
  port on its first run. With `vendor-dir: lib/vendor` all five autoload files
  are byte-identical to Composer's, as are `installed.php`'s `install_path`
  entries and the bin launchers.

- **`vcs` repositories (GitHub), without touching a rate-limited API.** This was
  the one blocking gap: in the workspace this was written for, 33 of 64 projects
  declared one and 32 of those named the same repository. The audit now reports
  **0 blocked**.

  Composer's `GitHubDriver` uses `api.github.com` — one call to list refs, then
  one per ref for that ref's composer.json — against 60 calls an hour
  unauthenticated. A plugin here declares **34 vcs repositories**, so one
  `composer update` exhausts the hour partway through and falls back to cloning
  every repository. Nothing here touches the API: refs come from
  `git ls-remote` (the git protocol, no quota), a ref's composer.json from
  `raw.githubusercontent.com` (static, no quota), and the archive from the
  zipball URL that redirects to codeload.

  Measured on that plugin: **composer 6m15s → 1.67s**. The two resolutions
  AGREE — same 71 packages, same versions, same commit references, same
  content-hash — and the plugin's own suite passes against the result:
  `OK (60 tests, 257 assertions)`.

  One defect surfaced by that comparison, and it was silent: `git ls-remote
  --refs` strips peeled entries, so an ANNOTATED tag was recorded at its
  tag-object sha rather than the commit's. A tag object has no tree, so
  `raw/<sha>/composer.json` returned 404 and the version vanished from the pool
  without a word. It cost one package out of 71; dropping `--refs` took the
  version count found across those repositories from 86 to **300**.

- **Closure discovery in parallel waves.** The solver used to meet each new
  package one at a time, each a serial round trip — 167 seconds of wall clock
  against 9 seconds of CPU, asleep on the network for 95% of it. The closure is
  now discovered a level at a time with every name in a level fetched at once:
  **167s → 0.83s**.

- **Two caches that were missing.** Ref listings get a 5-minute TTL
  (`--refresh` overrides), taking a repeat resolve's vcs phase from 10.5s to
  12ms. And an ABSENT `~dev.json` is now recorded: most packages have none, so a
  dev-stability project asked for a document that was not there once per package
  on every run — ten seconds of pure 404s against an otherwise fully cached
  closure.

- **Platform requirements.** `php`, `php-64bit`/`-zts`/`-debug`/`-ipv6`, `ext-*`
  and `composer-runtime-api`/`composer-plugin-api` are now determined from the
  interpreter (one `php -r` probe) and checked, with `config.platform`
  overriding any of it. `lib-*` is reported as `unmodelled` rather than passed
  silently — a requirement nobody checked must not read as a requirement that
  was met.
- **`check-platform-reqs`.** Checks the root's requirements and every installed
  package's. Verified against `composer check-platform-reqs` on a 107-package
  tree: same 18 distinct requirements, same two satisfied by a polyfill's
  `provide`, same verdict.
- **`replace`, `provide` and `conflict` in the solver.** A demand can now be
  answered by a package that provides the name rather than by fetching it —
  without which nothing requiring `ext-ctype` resolves on a machine that relies
  on `symfony/polyfill-ctype`. `replace` additionally forbids the replaced
  package; `conflict` is honoured in both declaration directions, since which of
  two packages is chosen first is an accident of search order.
- **`content-hash`**, with `hkm ppkg content-hash` to compute and compare it.
  Reproduces PHP's `json_encode($data, 0)` byte for byte, including escaped
  slashes, `\uXXXX` escapes with surrogate pairs, empty objects encoding as
  `[]`, and objects keyed `0..n-1` encoding as arrays. Checked differentially
  against `Locker::getContentHash` over **201 real composer.json files** —
  recorded in `src/testdata/contenthash_corpus.json` and run as a test.
- **Writing `composer.lock`, and `update`.** `hkm ppkg update` resolves
  composer.json and writes the lock; `--dry-run` reports what would change and
  touches nothing. Verified three ways: 76 real locks re-render byte-identically
  through `hkm ppkg lock --check`; `update` produces a **byte-identical** file to
  `composer update` on five differently-shaped projects; and Composer itself
  installs from a lock this wrote without reporting it out of date.
- **`hkm ppkg lock --check`** — is a lock in canonical form, and if not, which
  line differs.
- `phpjson.zig`: PHP's `json_encode` in both the configurations Composer uses,
  shared by the content hash and the lock writer. They disagree about every `/`
  and every non-ASCII character, three lines apart in Composer's own source.
- Initial extraction from the `hkm-kernel` tooling into a standalone package.
- `report.zig`: output is a sink of function pointers, defaulting to no-ops, so
  the library prints nothing until a host installs one.
- Regression test for stamping: a path repository is never stamped.

- **`hkm ppkg compat`, and a gate on `install` / `update`.** Three features were
  being ignored SILENTLY: a `vcs` repository (resolution fell through to the
  packagist package of the same name), `config.vendor-dir` (the tree landed in
  `vendor/` while the project looks in `lib/`), and `scripts` (never run, never
  mentioned). Each produced a finding — and all three are IMPLEMENTED by the
  entries above, so what `compat` refuses today is a much shorter list than the
  one it was written for. What remains is the rule: a finding BLOCKS when
  proceeding would give a wrong answer that looks right, and WARNS when the
  result is merely incomplete; `--ignore-unsupported` downgrades a block for an
  operator who knows better.

### Fixed

- **It builds with Zig 0.17 as well as 0.16.** hkm-kernel compiles this
  package into its launcher with a pinned Zig 0.17 development build, where
  array repetition with `**` no longer parses and `std.meta.fields` is a
  compile error. The one use of each now takes a form both versions accept
  (`@splat`, `std.enums.values`).

- **The global flags work on every command.** `-q`, `-n`, `-d`/`--working-dir`,
  `--no-cache`, `--ansi`/`--no-ansi` and `--no-plugins` were read only by the
  eight commands that change the tree; `show`, `validate`, `config`, `init` and
  the rest refused them as an unknown option, although the README and `--help`
  both said every command took them. They now apply to every command, and are
  accepted before the command word as well as after it (`ppkg -d app show`), as
  Composer accepts them. `exec` takes them only before the binary's name.

- **`vendor/bin` launchers are byte-identical now.** `BinaryInstaller` emits
  four different shapes and this emitted one: a shell proxy for a target that
  is not PHP, a PHP proxy, the same plus the PHP<8 stream wrapper, and
  PHPUnit's two extra workarounds. The wrapper had been left out on the
  reasoning that this platform requires PHP 8.4 — which does not survive being
  a general Composer replacement, because the tree is deployed to whatever PHP
  the PROJECT supports. On PHP 7 the omission printed a shebang into program
  output and resolved `__DIR__` inside the target to `vendor/bin`.

- **A path repository now produces an installable lock entry.** Its `dist`
  (`type`, `url`, and the `sha1(composer.json . serialize(options))` reference)
  and its defaulted `type: library` were missing, so `install` refused the
  package with "the lock records neither a zip/tar distribution nor a git
  source". The lock is byte-identical to Composer's now.

- **Nothing is written into a package directory any more.** The record of which
  reference each directory holds moved out of `.ppkg-ref` files and into one
  file in the cache (`stamps.zig`). Those files were a divergence from
  Composer's tree in every installed package — visible in `git status`, in a
  `diff -r`, in an `archive`, and to any deployment that verifies a tree by
  checksum.

- `--strict-psr` reported nothing for the case it exists for. A class whose
  namespace does not match the rule that claims it was treated as another
  rule's business; it is a violation, and Composer reports it as one.

- `config.platform-check` and the generated `platform_check.php` are now
  suppressed together when platform requirements are ignored.

- **A credential was never actually sent.** It was passed as a
  `privileged_header`, whose documentation says it is stripped on a cross-domain
  redirect and kept otherwise — but in Zig 0.16 `std.http.Client` writes
  `extra_headers` to the wire and nothing else, so a privileged header is
  validated, stored, cleared on redirect, and never transmitted. Every
  authenticated request went out anonymous. Found by a local server that refused
  a request the tool believed it had authenticated.

  Redirects are followed by hand now, with the credential looked up fresh for
  each hop's URL. That is stricter than the field it replaces: std's rule keeps
  a header across a *parent-domain* redirect, which would send a `github.com`
  token to any `*.github.com`; this sends a credential only to a host the
  operator configured, and re-derives it if the hop lands somewhere that has one
  of its own.

- **A `lib-*` requirement was never checked.** It came back as `unmodelled` and
  was reported as unchecked, which was the safe direction and meant a project
  declaring `lib-openssl: ^3.0` got no answer at all. `unmodelled` now means the
  one thing that is genuinely unknowable — no interpreter answered — and applies
  to every requirement in that case rather than to `lib-*` alone, because
  "this machine does not have ext-json" is a claim about a machine nobody
  managed to inspect.

- `installation-source` and the source-install path only recognised `git`, so a
  Mercurial or Subversion package was recorded as `dist`.

- `hg archive` writes a `.hg_archival.txt` describing the archive itself. It is
  Mercurial's metadata, not the package's, and it was landing in every vendor
  directory that came from a Mercurial repository.

- **`notification-url` was written for every non-path package**, including ones
  read from a git remote or declared inline. It belongs to the REPOSITORY, and
  Composer writes it only for a package packagist actually served — so every
  `vcs` package in a lock this wrote carried a claim that packagist had served
  something it has never seen.

- **`platform_check.php` was written even when there was nothing to check.**
  Composer deletes the file AND drops the `require` from `autoload_real.php`;
  this wrote a check-nothing file and kept the line. The two now move together —
  they have to, or a tree fatals on a missing include.

- **The autoloader suffix ignored the lock.** Composer's fallback, when no
  `vendor/autoload.php` exists to recover it from, is the lock's `content-hash`;
  this invented one from the package name. Every generated class name in a
  freshly installed tree differed from Composer's for no reason.

- **`install-path` was hardcoded as `../<name>`.** Composer computes it with
  `findShortestPath`, and the two disagree for any package under
  `vendor/composer/` — `composer/installers` is recorded by Composer as
  `./installers`.

- **A package installed outside `vendor/` was anchored at `$vendorDir`** in the
  generated autoloader, producing rules that point at a directory which does not
  exist. It is anchored at `$baseDir` now, which is what Composer emits.

- **A `license` string was written through unchanged.** `ArrayLoader` normalises
  it to an array, so `"license": "MIT"` in a manifest read off a disk or a git
  remote must become `["MIT"]` in the lock.

- **`installation-source` was always `dist`,** and `installed.php` recorded an
  empty `reference` for a source-installed package — the one thing
  `InstalledVersions::getReference()` exists to answer. A package with neither
  reference now records PHP `null`, not `''`, because those are different values
  to code that tests `=== null`.

- **A shallow `EnvMap` copy corrupted the caller's environment.**
  `var quiet = env.*` shares the backing store while carrying its own stale
  capacity; the first `put` wrote past the end of the original's key array. It
  panicked on the first non-GitHub repository this was pointed at.

- **`platform_check.php` carried the DONOR's PHP floor.** It was copied from a
  donor vendor tree alongside Composer's four genuine runtime files, and it is
  not one of them: Composer derives it from the installed packages' `php` and
  `ext-*` requirements. Installing a project requiring `^8.1` from a kernel
  checkout requiring `^8.4` produced a vendor tree that refused to boot on 8.1,
  8.2 and 8.3 — the versions the project declared support for. It is now
  generated (`platformcheck.zig`), and is byte-identical to Composer's in all
  three `config.platform-check` modes.

- **`autoload_real.php` referenced `…::$files` in projects that have none.**
  Composer emits that block only when the project has `autoload.files`, and
  emits the matching `public static $files` only then too — so the copied loader
  produced `Access to undeclared static property` at the top of every request in
  a tree where every package was correctly in place. The copied file is now
  adapted to the project it landed in, and `autoload_files.php` is deleted
  rather than written empty, which is what Composer does.

- **`>= 8.1` did not parse.** A constraint with a space between the operator and
  the version — accepted by Composer, and written that way in the wild — was
  rejected outright, and a constraint that will not parse is a requirement the
  resolver cannot evaluate at all. 165 rows covering every spaced form were
  added to the differential corpus, which now stands at 6046.

- **`zig build test` and `zig build check` were not analysing private call
  trees.** `refAllDecls` references a public function, which analyses its
  SIGNATURE and not its body, so a wrong argument count three calls down stayed
  invisible — both steps passed while `install.run` called a four-parameter
  function with three arguments, and only linking the host binary found it. The
  test block now takes the ADDRESS of each public entry point, which forces
  codegen and walks everything it calls.

- **`hkm ppkg require --dev` put the package in `require`.** The host launcher
  consumes `--dev` anywhere in its arguments to select the development kernel,
  and stripped it before the subcommand saw it — silently, with a success
  message. The flag is now left alone when it follows a subcommand that defines
  it; `hkm --dev ppkg require x` still selects the kernel.

- **`vendor/` now matches `composer install` file for file**, bar two `bin/`
  proxies. Six differences were found by diffing a real 37-package tree:
  the autoloader suffix (Composer derives it from the lock's content-hash; this
  inherited the donor's), the root package missing from `installed.php`
  `versions` (so `InstalledVersions::getVersion` could not answer for the
  application itself), virtual `provide`/`replace` entries missing entirely,
  `installed.json` needing its OWN key order distinct from the lock's,
  `installed.json` needing the runtime and dev sets merged and sorted by name
  rather than concatenated, and `NULL` where Composer writes `null`.
- **The root package version.** With no `.git` and no `version` in
  composer.json, this recorded `dev-main` — a branch that may not exist. It now
  records `1.0.0+no-version-set` / `1.0.0.0` / `reference => null`, as Composer
  does, and an explicit `version` in composer.json wins outright.

- `zig build check`: plain `zig build` compiled nothing, because the package
  installs no artifact. The CI compile and cross-compile jobs written against it
  would have been green for every target regardless of whether the code built.
- The version-normalisation test's table of 81 real (version, version_normalized)
  pairs was empty, so the test asserted nothing while reading as the strongest
  one in the file. The pairs are present and a mutation confirms they run.
- A stamp file was written into path repositories. Because `vendor/<name>` for
  a path repo is a symlink into the user's own project, the write landed in
  their source checkout — leaving an untracked file in a git repository this
  tool has no business writing to. Stamps have since moved out of the vendor
  tree entirely (see `stamps.zig`), which removes the case rather than guarding
  it.

### Changed

- **The build module is named `ppkg`, not `pkg`**, matching the package name
  and what this README always told consumers to import:
  `b.dependency("hkm_ppkg", .{}).module("ppkg")`. `zig build` now builds the
  `ppkg` binary; it used to build nothing.

- `project.Installation.upgradeCommand` takes an allocator and the
  executable's path, so the Homebrew advice names the formula actually
  installed (`brew upgrade ppkg`, not always `brew upgrade hkm`). A binary under
  `~/.local/bin` — where both installers put one — is recognised as an
  installer install.

- `list` no longer means `show`. `hkm ppkg list` prints the command index,
  which is what a newcomer types it for and what Composer does with it; `hkm
  ppkg show` still lists installed packages.

- `install --prefer-source` leaves a git working copy where it previously left
  an export. A `vcs` package with no dist at all still gets the export: nothing
  was promised about `.git` there, and the smaller tree is the better default.

- The unpack staging directory is `<dest>.ppkg-unpack`. Existing trees
  re-install once; nothing is lost, because the stamp only decides whether
  extraction can be skipped.
