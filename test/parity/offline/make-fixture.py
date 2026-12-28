#!/usr/bin/env python3
"""Build the local `composer` repository this suite serves with `php -S`.

One package, `acme/lib`, at one version, with a real zip dist so an install
from a lock has something to download and then something to find in the cache.
The repository is static files: `packages.json` naming a `metadata-url`, the
v2 metadata document under `p2/`, and the zip under `dist/`.

Usage: make-fixture.py <workdir> <port>
"""

import hashlib
import json
import os
import sys
import zipfile

work, port = sys.argv[1], sys.argv[2]
base = f"http://127.0.0.1:{port}"
repo = os.path.join(work, "repo")

os.makedirs(os.path.join(repo, "p2", "acme"), exist_ok=True)
os.makedirs(os.path.join(repo, "dist"), exist_ok=True)

# ── the dist ──────────────────────────────────────────────────────────────────
# A zip both tools can unpack, with the single-root-directory layout a real
# dist has, so neither tool's strip-the-top-level-folder rule is exercised
# differently from the other's.
zip_path = os.path.join(repo, "dist", "acme-lib-1.0.0.zip")
with zipfile.ZipFile(zip_path, "w") as z:
    z.writestr(
        "acme-lib-1.0.0/composer.json",
        json.dumps(
            {"name": "acme/lib", "autoload": {"psr-4": {"Acme\\Lib\\": "src/"}}},
            indent=4,
        )
        + "\n",
    )
    z.writestr(
        "acme-lib-1.0.0/src/Thing.php",
        "<?php\n\nnamespace Acme\\Lib;\n\nfinal class Thing\n{\n}\n",
    )

shasum = hashlib.sha1(open(zip_path, "rb").read()).hexdigest()

# ── the metadata ──────────────────────────────────────────────────────────────
with open(os.path.join(repo, "packages.json"), "w") as f:
    json.dump({"metadata-url": "/p2/%package%.json"}, f, indent=4)
    f.write("\n")

with open(os.path.join(repo, "p2", "acme", "lib.json"), "w") as f:
    json.dump(
        {
            "packages": {
                "acme/lib": [
                    {
                        "name": "acme/lib",
                        "version": "1.0.0",
                        "version_normalized": "1.0.0.0",
                        "type": "library",
                        "autoload": {"psr-4": {"Acme\\Lib\\": "src/"}},
                        "dist": {
                            "type": "zip",
                            "url": f"{base}/dist/acme-lib-1.0.0.zip",
                            "reference": "1.0.0",
                            "shasum": shasum,
                        },
                    }
                ]
            }
        },
        f,
        indent=4,
    )
    f.write("\n")

print(shasum)
