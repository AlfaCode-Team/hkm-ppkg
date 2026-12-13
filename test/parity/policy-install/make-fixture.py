#!/usr/bin/env python3
"""Write the two local `composer` repositories the install side-by-side reads.

Generated rather than committed, for the reason the policy harness gives: a
cooldown row is only meaningful relative to NOW, and the dist archives must be
real zips for `composer install` to extract.

    make-fixture.py <dir> <repo-port> <malware-port>

<dir>/repo  — ordinary packages, each with a real dist zip under dist/zips.
<dir>/mrepo — the same shape plus a malware filter list. set-mrepo.py rewrites
              its packages.json per row to choose the shape the row tests.

The packages:

    acme/lib    1.0.0 clean, 1.1.0 carries an advisory affecting >=1.1.0,<1.2.0
    acme/old    1.0.0 abandoned, pointing at acme/lib
    acme/fresh  1.0.0 published 400 days ago, 1.1.0 published 2 hours ago
    acme/clean  1.0.0 clean, never listed by anything
    acme/bad    (mrepo only) 1.0.0 clean, 1.1.0 listed by the malware summary of mrepo
"""

import datetime
import io
import json
import os
import sys
import zipfile


def make_zip(path, name, v):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with zipfile.ZipFile(path, "w") as z:
        z.writestr("composer.json", json.dumps({"name": name, "version": v}))
        z.writestr("src/Hello.php", "<?php // %s %s\n" % (name, v))


def version(name, v, port, published=None, released=None, extra=None):
    entry = {
        "name": name,
        "version": v,
        "version_normalized": v + ".0",
        "type": "library",
        "dist": {
            "type": "zip",
            "url": "http://127.0.0.1:%d/dist/zips/%s-%s.zip" % (port, name.split("/")[1], v),
            "reference": "r" + v,
            "shasum": "",
        },
    }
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
        "advisoryId": "PKSA-INSTALL-0001",
        "packageName": "acme/lib",
        "affectedVersions": ">=1.1.0,<1.2.0",
        "title": "Deliberate test advisory, served by this fixture",
        "cve": "CVE-2026-00002",
        "link": "http://127.0.0.1:%d/advisory" % port,
        "reportedAt": "2026-01-01T00:00:00+00:00",
        "severity": "high",
        "sources": [{"name": "fixture", "remoteId": "fixture/0002"}],
    }

    spec = {
        "lib": ("acme/lib", [("1.1.0", old), ("1.0.0", old)], {"advisory": True}),
        "old": ("acme/old", [("1.0.0", old, {"abandoned": "acme/lib"})], {}),
        "fresh": ("acme/fresh", [("1.1.0", fresh), ("1.0.0", old)], {}),
        "clean": ("acme/clean", [("1.0.0", old)], {}),
    }

    # The repository. Every version's dist is a real zip.
    repo_dir = os.path.join(out, "repo")
    os.makedirs(os.path.join(repo_dir, "dist"), exist_ok=True)
    root = {
        "metadata-url": "/dist/%package%.json",
        "available-packages": [s[0] for s in spec.values()],
        "security-advisories": {"metadata": True},
    }
    for leaf, (name, versions, flags) in spec.items():
        entries = []
        for item in versions:
            v, pub = item[0], item[1]
            extra = item[2] if len(item) > 2 else None
            entries.append(version(name, v, port, published=pub, released=pub, extra=extra))
            make_zip(os.path.join(repo_dir, "dist", "zips", "%s-%s.zip" % (name.split("/")[1], v)), name, v)
        os.makedirs(os.path.join(repo_dir, "dist", "acme"), exist_ok=True)
        with open(os.path.join(repo_dir, "dist", "acme", leaf + ".json"), "w") as fh:
            doc = {"packages": {name: entries}}
            if flags.get("advisory"):
                doc["security-advisories"] = [advisory]
            json.dump(doc, fh, indent=1)
    with open(os.path.join(repo_dir, "packages.json"), "w") as fh:
        json.dump(root, fh)

    # The malware repository. Same packages, plus the filter list. packages.json
    # is rewritten per row by set-mrepo.py; this is the default shape.
    mrepo_dir = os.path.join(out, "mrepo")
    os.makedirs(os.path.join(mrepo_dir, "dist"), exist_ok=True)
    os.makedirs(os.path.join(mrepo_dir, "lists"), exist_ok=True)
    mentries = []
    for v in ("1.1.0", "1.0.0"):
        mentries.append(version("acme/bad", v, mport, published=old, released=old))
        make_zip(os.path.join(mrepo_dir, "dist", "zips", "bad-%s.zip" % v), "acme/bad", v)
    os.makedirs(os.path.join(mrepo_dir, "dist", "acme"), exist_ok=True)
    # The package document, and its pristine copy. set-mrepo.py restores from the
    # copy for every row, and removes the malware entry for the one row that
    # tests a summary hit the document does not confirm.
    bad_doc = {
        "packages": {"acme/bad": mentries},
        # `constraint`, not `versions`: an entry without `constraint` is skipped,
        # and the list silently stops testing anything.
        "filter": {"malware": [{"constraint": "1.1.0", "source": "fixture", "reason": "deliberate test entry"}]},
    }
    for leaf in ("bad.json", "bad.default.json"):
        with open(os.path.join(mrepo_dir, "dist", "acme", leaf), "w") as fh:
            json.dump(bad_doc, fh, indent=1)
    with open(os.path.join(mrepo_dir, "lists", "summary.json"), "w") as fh:
        json.dump({"filter": {"malware": {"acme/bad": "1.1.0"}}}, fh)
    # The pristine document. set-mrepo.py rebuilds packages.json from this for
    # every row, so one row's shape cannot leak into the next.
    pristine = {
        "metadata-url": "/dist/%package%.json",
        "available-packages": ["acme/bad"],
        "filter": {
            "metadata": True,
            "lists": {"malware": {"enabled": True}},
            "summary-url": "/lists/summary.json",
        },
    }
    with open(os.path.join(mrepo_dir, "packages.default.json"), "w") as fh:
        json.dump(pristine, fh)
    with open(os.path.join(mrepo_dir, "packages.json"), "w") as fh:
        json.dump(pristine, fh)


if __name__ == "__main__":
    main()
