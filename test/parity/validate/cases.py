#!/usr/bin/env python3
"""Write one fixture project per case, for `run.sh` to hand to both tools.

Data only: it writes `<dir>/<case>/composer.json` and prints one
`<case>\t<kind>\t<token>` line per case on stdout, where

  kind   report   both tools reach their validation report, so the suite
                  compares the exit status AND the set of problem sentences
         refuse   Composer THROWS instead of reporting (exit 1) and renders a
                  Symfony box whose text is wrapped to the terminal. Byte
                  equality is not claimable there, so the suite compares the
                  exit status and that `token` appears in both outputs
  token  the property or package the refusal must name, or EMPTY when
         Composer's own box names none — a PHP TypeError reports the line of
         Composer's source that raised it and nothing about the manifest, so
         the exit status is the whole claim for such a row

Nothing here is a claim about Composer: `run.sh` runs the real thing.
"""
import json
import os
import sys

# (case, kind, token, manifest) — `manifest` as a dict, or a str written raw
# when the bytes themselves are the fixture.
CASES = [
    # ── a clean manifest, the negative control ──────────────────────────────
    ("clean", "report", "", {"name": "acme/app", "description": "d", "license": "MIT"}),

    # ── ConfigValidator's licence block ─────────────────────────────────────
    ("no-license", "report", "", {"name": "acme/app", "description": "d"}),
    ("license-empty-string", "report", "", {"name": "acme/app", "description": "d", "license": ""}),
    ("license-empty-array", "report", "", {"name": "acme/app", "description": "d", "license": []}),
    ("license-proprietary", "report", "", {"name": "acme/app", "description": "d", "license": "proprietary"}),
    ("license-deprecated-gpl", "report", "", {"name": "acme/app", "description": "d", "license": "GPL-3.0"}),
    ("license-deprecated-lgpl", "report", "", {"name": "acme/app", "description": "d", "license": "LGPL-2.1"}),
    ("license-deprecated-plus", "report", "", {"name": "acme/app", "description": "d", "license": "GPL-2.0+"}),
    ("license-deprecated-other", "report", "", {"name": "acme/app", "description": "d", "license": "eCos-2.0"}),
    ("license-unknown", "report", "", {"name": "acme/app", "description": "d", "license": "Nonsense-9.9"}),
    ("license-array", "report", "", {"name": "acme/app", "description": "d", "license": ["MIT", "GPL-3.0"]}),
    ("license-expression", "report", "", {"name": "acme/app", "description": "d", "license": "(MIT OR Apache-2.0)"}),
    ("license-expression-bad", "report", "", {"name": "acme/app", "description": "d", "license": "(MIT OR Nope-1.0)"}),
    ("license-with-exception", "report", "", {"name": "acme/app", "description": "d",
                                              "license": "GPL-3.0-only WITH Classpath-exception-2.0"}),
    ("license-spaces", "report", "", {"name": "acme/app", "description": "d", "license": " MIT "}),
    ("license-old-release", "report", "", {"name": "acme/app", "description": "d",
                                           "license": "Nonsense-9.9", "time": "2001-01-01"}),

    # ── the other ConfigValidator checks ────────────────────────────────────
    ("version-present", "report", "", {"name": "acme/app", "description": "d", "license": "MIT", "version": "1.2.3"}),
    ("type-composer-installer", "report", "", {"name": "acme/app", "description": "d", "license": "MIT",
                                               "type": "composer-installer"}),
    ("require-overlap", "report", "", {"name": "acme/app", "description": "d", "license": "MIT",
                                       "require": {"psr/log": "^3.0"}, "require-dev": {"psr/log": "^3.0"}}),
    ("require-overlap-2", "report", "", {"name": "acme/app", "description": "d", "license": "MIT",
                                         "require": {"psr/log": "^3.0", "psr/cache": "^3.0"},
                                         "require-dev": {"psr/log": "^3.0", "psr/cache": "^3.0"}}),
    ("provide-overlap", "report", "", {"name": "acme/app", "description": "d", "license": "MIT",
                                       "require": {"psr/log": "^3.0"}, "provide": {"psr/log": "1.0"}}),
    ("replace-overlap", "report", "", {"name": "acme/app", "description": "d", "license": "MIT",
                                       "require-dev": {"psr/log": "^3.0"}, "replace": {"psr/log": "1.0"}}),
    ("commit-ref", "report", "", {"name": "acme/app", "description": "d", "license": "MIT",
                                  "require": {"psr/log": "dev-main#abc1234"}}),
    ("scripts-desc-orphan", "report", "", {"name": "acme/app", "description": "d", "license": "MIT",
                                           "scripts": {"test": "phpunit"}, "scripts-descriptions": {"nope": "x"}}),
    ("scripts-desc-present", "report", "", {"name": "acme/app", "description": "d", "license": "MIT",
                                            "scripts": {"test": "phpunit"}, "scripts-descriptions": {"test": "x"}}),
    ("scripts-alias-orphan", "report", "", {"name": "acme/app", "description": "d", "license": "MIT",
                                            "scripts": {"test": "phpunit"}, "scripts-aliases": {"nope": ["x"]}}),
    ("psr0-empty", "report", "", {"name": "acme/app", "description": "d", "license": "MIT",
                                  "autoload": {"psr-0": {"": "src/"}}}),
    ("psr4-empty", "report", "", {"name": "acme/app", "description": "d", "license": "MIT",
                                  "autoload": {"psr-4": {"": "src/"}}}),

    # ── the strict schema's delta: publish errors, exit 2 ───────────────────
    ("no-name", "report", "", {"description": "d", "license": "MIT"}),
    ("no-description", "report", "", {"name": "acme/app", "license": "MIT"}),
    ("no-name-no-description", "report", "", {"license": "MIT"}),
    ("unknown-top-key", "report", "", {"name": "acme/app", "description": "d", "license": "MIT",
                                       "nonsense-key": "x"}),

    # ── ValidatingArrayLoader's errors, exit 2 ──────────────────────────────
    ("psr4-no-separator", "report", "", {"name": "acme/app", "description": "d", "license": "MIT",
                                         "autoload": {"psr-4": {"Acme": "src/"}}}),
    ("autoload-unknown-type", "report", "", {"name": "acme/app", "description": "d", "license": "MIT",
                                             "autoload": {"psr-5": {"Acme\\": "src/"}}}),
    ("conflict-replaced", "report", "", {"name": "acme/app", "description": "d", "license": "MIT",
                                         "replace": {"psr/log": "1.0"}, "conflict": {"psr/log": "<1.0"}}),
    ("target-dir-psr4", "report", "", {"name": "acme/app", "description": "d", "license": "MIT",
                                       "target-dir": "Acme", "autoload": {"psr-4": {"Acme\\": "src/"}}}),
    ("bin-dotdot", "report", "", {"name": "acme/app", "description": "d", "license": "MIT", "bin": ["../x"]}),
    ("bin-dotdot-string", "report", "", {"name": "acme/app", "description": "d", "license": "MIT", "bin": "../x"}),
    ("bin-clean", "report", "", {"name": "acme/app", "description": "d", "license": "MIT", "bin": ["bin/x"]}),

    # ── ValidatingArrayLoader's constraint warnings ─────────────────────────
    ("constraint-caret", "report", "", {"name": "acme/app", "description": "d", "license": "MIT",
                                        "require": {"psr/log": "^1.0"}}),
    ("constraint-tilde", "report", "", {"name": "acme/app", "description": "d", "license": "MIT",
                                        "require": {"psr/log": "~1.2"}}),
    ("unbound-constraint", "report", "", {"name": "acme/app", "description": "d", "license": "MIT",
                                          "require": {"psr/log": ">=1.0"}}),
    ("unbound-star", "report", "", {"name": "acme/app", "description": "d", "license": "MIT",
                                    "require": {"psr/log": "*"}}),
    ("unbound-platform", "report", "", {"name": "acme/app", "description": "d", "license": "MIT",
                                        "require": {"php": ">=8.1", "ext-json": "*"}}),
    ("unbound-in-require-dev", "report", "", {"name": "acme/app", "description": "d", "license": "MIT",
                                              "require-dev": {"psr/log": ">=1.0"}}),
    ("exact-constraint", "report", "", {"name": "acme/app", "description": "d", "license": "MIT",
                                        "require": {"psr/log": "1.0.0"}}),
    ("exact-constraint-eq", "report", "", {"name": "acme/app", "description": "d", "license": "MIT",
                                           "require": {"psr/log": "==1.0.0"}}),
    ("exact-constraint-zero", "report", "", {"name": "acme/app", "description": "d", "license": "MIT",
                                             "require": {"psr/log": "0.5.0"}}),
    ("exact-constraint-dev", "report", "", {"name": "acme/app", "description": "d", "license": "MIT",
                                            "require": {"psr/log": "dev-main"}}),
    ("impossible-constraint", "report", "", {"name": "acme/app", "description": "d", "license": "MIT",
                                             "require": {"psr/log": ">2,<1"}}),
    ("self-version", "report", "", {"name": "acme/app", "description": "d", "license": "MIT",
                                    "version": "1.0.0", "require": {"psr/log": "self.version"}}),
    ("branch-alias-bad", "report", "", {"name": "acme/app", "description": "d", "license": "MIT",
                                        "extra": {"branch-alias": {"dev-main": "2.0"}}}),
    ("branch-alias-good", "report", "", {"name": "acme/app", "description": "d", "license": "MIT",
                                         "extra": {"branch-alias": {"dev-main": "2.0.x-dev"}}}),
    ("suggest-ok", "report", "", {"name": "acme/app", "description": "d", "license": "MIT",
                                  "suggest": {"psr/log": "for logging"}}),

    # ── refusals: Composer throws instead of reporting, exit 1 ──────────────
    ("name-uppercase", "refuse", "name", {"name": "Acme/MyApp", "description": "d", "license": "MIT"}),
    ("name-no-slash", "refuse", "name", {"name": "acme", "description": "d", "license": "MIT"}),
    ("type-uppercase", "refuse", "type", {"name": "acme/app", "description": "d", "license": "MIT", "type": "Library"}),
    ("bad-constraint", "refuse", "psr/log", {"name": "acme/app", "description": "d", "license": "MIT",
                                             "require": {"psr/log": "not a constraint"}}),
    # A PHP TypeError out of `ConfigValidator`'s commit-ref `Preg::isMatch`,
    # whose box names `ConfigValidator.php` and not the package. Exit status
    # only — ppkg names `require.psr/log`, which is strictly more useful, and
    # claiming a shared token here would be claiming something false.
    ("constraint-not-string", "refuse", "", {"name": "acme/app", "description": "d", "license": "MIT",
                                             "require": {"psr/log": 123}}),
    ("bad-link-key", "refuse", "require", {"name": "acme/app", "description": "d", "license": "MIT",
                                           "require": {"psr log!": "^1.0"}}),
    ("link-key-uppercase", "refuse", "require", {"name": "acme/app", "description": "d", "license": "MIT",
                                                 "require": {"Psr/Log": "^1.0"}}),
    ("self-require", "refuse", "acme/app", {"name": "acme/app", "description": "d", "license": "MIT",
                                            "require": {"acme/app": "^1.0"}}),
    ("bad-min-stability", "refuse", "minimum-stability", {"name": "acme/app", "description": "d", "license": "MIT",
                                                          "minimum-stability": "nonsense"}),
    ("suggest-not-string", "refuse", "suggest", {"name": "acme/app", "description": "d", "license": "MIT",
                                                 "suggest": {"psr/log": ["x"]}}),
    ("homepage-bad", "refuse", "homepage", {"name": "acme/app", "description": "d", "license": "MIT",
                                            "homepage": "notaurl"}),
    ("author-bad-email", "refuse", "email", {"name": "acme/app", "description": "d", "license": "MIT",
                                             "authors": [{"name": "A", "email": "nope"}]}),
    ("author-unknown-key", "refuse", "authors", {"name": "acme/app", "description": "d", "license": "MIT",
                                                 "authors": [{"name": "A", "twitter": "@a"}]}),
    ("support-bad-email", "refuse", "support.email", {"name": "acme/app", "description": "d", "license": "MIT",
                                                      "support": {"email": "nope"}}),
    ("support-bad-url", "refuse", "support.issues", {"name": "acme/app", "description": "d", "license": "MIT",
                                                     "support": {"issues": "nope"}}),
    ("funding-bad-url", "refuse", "url", {"name": "acme/app", "description": "d", "license": "MIT",
                                          "funding": [{"type": "other", "url": "nope"}]}),
    ("keywords-not-string", "refuse", "keywords", {"name": "acme/app", "description": "d", "license": "MIT",
                                                   "keywords": [["x"]]}),
    ("description-not-string", "refuse", "description", {"name": "acme/app", "description": 123, "license": "MIT"}),
    ("type-not-string", "refuse", "type", {"name": "acme/app", "description": "d", "license": "MIT", "type": 123}),
    ("prefer-stable-not-bool", "refuse", "prefer-stable", {"name": "acme/app", "description": "d", "license": "MIT",
                                                           "prefer-stable": "yes"}),

    # ── the bytes themselves are the fixture ────────────────────────────────
    ("duplicate-key", "report", "", '{\n'
                                    '    "name": "acme/app",\n'
                                    '    "description": "d",\n'
                                    '    "license": "MIT",\n'
                                    '    "require": {},\n'
                                    '    "require": {}\n'
                                    '}\n'),
    ("duplicate-key-nested", "report", "", '{\n'
                                           '    "name": "acme/app",\n'
                                           '    "description": "d",\n'
                                           '    "license": "MIT",\n'
                                           '    "require": {"psr/log": "^1.0", "psr/log": "^2.0"}\n'
                                           '}\n'),
    ("repeated-across-objects", "report", "", '{\n'
                                              '    "name": "acme/app",\n'
                                              '    "description": "d",\n'
                                              '    "license": "MIT",\n'
                                              '    "require": {"psr/log": "^1.0"},\n'
                                              '    "require-dev": {"psr/log": "^1.0"}\n'
                                              '}\n'),
    ("not-json", "refuse", "composer.json", '{ "name": "acme/app", \n'),
]


def main() -> int:
    root = sys.argv[1]
    for case, kind, token, body in CASES:
        d = os.path.join(root, case)
        os.makedirs(d, exist_ok=True)
        with open(os.path.join(d, "composer.json"), "w") as f:
            if isinstance(body, str):
                f.write(body)
            else:
                json.dump(body, f, indent=4)
                f.write("\n")
        print(f"{case}\t{kind}\t{token}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
