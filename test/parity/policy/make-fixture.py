#!/usr/bin/env python3
"""Write the two local `composer` repositories this side-by-side resolves against.

Generated rather than committed because a cooldown fixture is only meaningful
RELATIVE TO NOW: the whole question is whether a release is younger than the
configured period, and a committed `published-time` stops being young the day
after it is written. Everything else here is fixed.

    make-fixture.py <dir> <advisory-port> <malware-port>

Writes <dir>/repo (the ordinary repository) and <dir>/mrepo (the one that
advertises a malware filter list), each servable by `php -S` with no router.

The packages:

    acme/lib     1.0.0 clean, 1.1.0 carries an advisory affecting >=1.1.0,<1.2.0
    acme/old     1.0.0 abandoned, pointing at acme/lib
    acme/fresh   1.0.0 published 400 days ago, 1.1.0 published 2 hours ago
    acme/undated 1.0.0 old, 1.1.0 has a `time` of 2 hours ago and NO
                 `published-time` — the shape that makes a cooldown
                 undecidable unless the repository waives it
"""

import datetime
import json
import os
import sys


def version(name, v, port, published=None, released=None, extra=None):
    entry = {
        "name": name,
        "version": v,
        "version_normalized": v + ".0",
        "type": "library",
        "dist": {
            "type": "zip",
            "url": "http://127.0.0.1:%d/zips/%s-%s.zip" % (port, name.split("/")[1], v),
            "reference": "r" + v,
            "shasum": "",
        },
    }
    # `time` is the package's own claim and `published-time` is the
    # repository's record. Composer prefers the latter and says so in the
    # failure when it had to fall back — so they are set independently here.
    if released is not None:
        entry["time"] = released
    if published is not None:
        entry["published-time"] = published
    if extra:
        entry.update(extra)
    return entry


def main():
    out, port, mport = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
    now = datetime.datetime.now(datetime.timezone.utc)
    old = (now - datetime.timedelta(days=400)).strftime("%Y-%m-%dT%H:%M:%S+00:00")
    fresh = (now - datetime.timedelta(hours=2)).strftime("%Y-%m-%dT%H:%M:%S+00:00")

    advisory = {
        "advisoryId": "PKSA-TEST-0001",
        "packageName": "acme/lib",
        "affectedVersions": ">=1.1.0,<1.2.0",
        "title": "Deliberate test advisory, served by this fixture",
        "cve": "CVE-2026-00001",
        "link": "http://127.0.0.1:%d/advisory" % port,
        "reportedAt": "2026-01-01T00:00:00+00:00",
        "severity": "high",
        "sources": [{"name": "fixture", "remoteId": "fixture/0001"}],
    }

    docs = {
        "lib": {
            "packages": {
                "acme/lib": [
                    version("acme/lib", "1.1.0", port, published=old, released=old),
                    version("acme/lib", "1.0.0", port, published=old, released=old),
                ]
            },
            # `security-advisories: {"metadata": true}` in packages.json makes
            # composer read advisories out of this very document.
            "security-advisories": [advisory],
        },
        "old": {
            "packages": {
                "acme/old": [
                    version(
                        "acme/old", "1.0.0", port,
                        published=old, released=old, extra={"abandoned": "acme/lib"},
                    )
                ]
            }
        },
        "fresh": {
            "packages": {
                "acme/fresh": [
                    version("acme/fresh", "1.1.0", port, published=fresh, released=fresh),
                    version("acme/fresh", "1.0.0", port, published=old, released=old),
                ]
            }
        },
        "undated": {
            "packages": {
                "acme/undated": [
                    version("acme/undated", "1.1.0", port, released=fresh),
                    version("acme/undated", "1.0.0", port, released=old),
                ]
            }
        },
    }

    root = {
        "metadata-url": "/dist/%package%.json",
        "available-packages": ["acme/lib", "acme/old", "acme/fresh", "acme/undated"],
        "security-advisories": {"metadata": True},
    }

    os.makedirs(os.path.join(out, "repo", "dist", "acme"), exist_ok=True)
    with open(os.path.join(out, "repo", "packages.json"), "w") as fh:
        json.dump(root, fh)
    for leaf, doc in docs.items():
        with open(os.path.join(out, "repo", "dist", "acme", leaf + ".json"), "w") as fh:
            json.dump(doc, fh, indent=1)

    # The malware repository. Both halves are served: the `summary-url`
    # composer uses to narrow the candidate set, and the per-package `filter`
    # block it then confirms against.
    os.makedirs(os.path.join(out, "mrepo", "dist", "acme"), exist_ok=True)
    os.makedirs(os.path.join(out, "mrepo", "lists"), exist_ok=True)
    mroot = {
        "metadata-url": "/dist/%package%.json",
        "available-packages": ["acme/bad", "acme/stale"],
        "filter": {
            "metadata": True,
            "lists": {"malware": {"enabled": True}},
            "summary-url": "/lists/summary.json",
        },
    }
    with open(os.path.join(out, "mrepo", "packages.json"), "w") as fh:
        json.dump(mroot, fh)
    with open(os.path.join(out, "mrepo", "lists", "summary.json"), "w") as fh:
        # acme/stale: the summary names 1.1.0, and its document lists only
        # 1.0.0. Composer narrows to it, reads the document, and blocks nothing.
        json.dump({"filter": {"malware": {"acme/bad": "1.1.0", "acme/stale": "1.1.0"}}}, fh)
    with open(os.path.join(out, "mrepo", "dist", "acme", "stale.json"), "w") as fh:
        json.dump(
            {
                "packages": {
                    "acme/stale": [
                        version("acme/stale", "1.1.0", mport, published=old, released=old),
                        version("acme/stale", "1.0.0", mport, published=old, released=old),
                    ]
                },
                "filter": {
                    "malware": [
                        {"constraint": "1.0.0", "source": "fixture", "reason": "lists 1.0.0 only"}
                    ]
                },
            },
            fh,
            indent=1,
        )
    with open(os.path.join(out, "mrepo", "dist", "acme", "bad.json"), "w") as fh:
        json.dump(
            {
                "packages": {
                    "acme/bad": [
                        version("acme/bad", "1.1.0", mport, published=old, released=old),
                        version("acme/bad", "1.0.0", mport, published=old, released=old),
                    ]
                },
                # `constraint`, not `versions`:
                # `FilterListEntryBuilder::build` skips an entry that has no
                # `constraint` key, so the misspelling makes the whole list a
                # no-op and the fixture silently stops testing anything.
                "filter": {
                    "malware": [
                        {
                            "constraint": "1.1.0",
                            "source": "fixture",
                            "reason": "deliberate test entry",
                        }
                    ]
                },
            },
            fh,
            indent=1,
        )


if __name__ == "__main__":
    main()
