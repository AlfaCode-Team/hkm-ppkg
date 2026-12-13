#!/usr/bin/env python3
"""Rewrite the malware repository's packages.json for one row.

    set-mrepo.py <mrepo-dir> <mode> <mport> <dead-port>

modes:
  summary      the default: a malware list with a summary-url that serves it
  nosummary    the list is advertised with no summary-url
  deadsummary  the summary-url points at a port nothing listens on
  api          the filter advertises an api-url as well as the summary
  nometadata   the filter block has no `metadata` flag, so Composer's hasFilter is false
  docnofilter  the summary names 1.1.0, but its package document has no malware entry
"""

import json
import os
import sys

d, mode, mport, dead = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
path = os.path.join(d, "packages.json")
# Always from the pristine documents, never from whatever an earlier row left.
doc = json.load(open(os.path.join(d, "packages.default.json")))
bad_path = os.path.join(d, "dist", "acme", "bad.json")
bad = json.load(open(os.path.join(d, "dist", "acme", "bad.default.json")))
if mode == "docnofilter":
    bad.pop("filter", None)
json.dump(bad, open(bad_path, "w"), indent=1)
flt = doc["filter"]
if mode == "nosummary":
    flt.pop("summary-url", None)
elif mode == "deadsummary":
    flt["summary-url"] = "http://127.0.0.1:%d/lists/summary.json" % dead
elif mode == "api":
    flt["api-url"] = "/api/security-advisories/"
elif mode == "nometadata":
    flt.pop("metadata", None)
elif mode not in ("summary", "docnofilter"):
    sys.exit("unknown mode " + mode)
json.dump(doc, open(path, "w"))
