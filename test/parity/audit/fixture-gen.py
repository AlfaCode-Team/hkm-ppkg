# Fixture for test/parity/audit/run.sh: packages, dists, advisories and a project.
# Usage: fixture-gen.py <work-dir> <port>
# packages.json has NO metadata-url: `composer update` needs the p2 documents it
# names, so run.sh adds the key once the tree is installed.
import json, zipfile, datetime, sys, os
work, port = sys.argv[1], sys.argv[2]
now = datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0)
def t(days): return (now - datetime.timedelta(days=days)).isoformat()
def v(name, ver, norm, days, req=None, extra=None):
    o = {"name": name, "version": ver, "version_normalized": norm, "time": t(days),
         "type": "library",
         "dist": {"type": "zip", "url": f"http://127.0.0.1:{port}/dist/{name.replace('/', '-')}-{ver}.zip", "reference": "0"*40}}
    if req: o["require"] = req
    if extra: o.update(extra)
    return o
pk = {
  "acme/lib": [v("acme/lib","1.0.0","1.0.0.0",900), v("acme/lib","1.2.0","1.2.0.0",500,{"acme/transit":"^1.0"}),
               v("acme/lib","1.3.0","1.3.0.0",200), v("acme/lib","2.0.0","2.0.0.0",100)],
  "acme/tool": [v("acme/tool","1.0.0","1.0.0.0",900), v("acme/tool","1.0.1","1.0.1.0",400),
                v("acme/tool","1.1.0","1.1.0.0",150)],
  "acme/transit": [v("acme/transit","1.0.0","1.0.0.0",800), v("acme/transit","1.1.0","1.1.0.0",50)],
  "acme/devtool": [v("acme/devtool","1.0.0","1.0.0.0",700), v("acme/devtool","1.1.0","1.1.0.0",20)],
  "acme/old": [v("acme/old","1.0.0","1.0.0.0",700, None, {"abandoned": "acme/new"})],
  # A dev branch: Composer never asks advisories about `dev-*` (isUnversionedBranch).
  "acme/branch": [v("acme/branch","dev-main","dev-main",1)],
}
packages = {k: {x["version"]: x for x in vs} for k, vs in pk.items()}
for name, vers in packages.items():
    for ver in vers:
        fn = f"{work}/satis/dist/{name.replace('/', '-')}-{ver}.zip"
        with zipfile.ZipFile(fn, "w") as z:
            z.writestr(f"{name.split('/')[1]}/composer.json", json.dumps({"name": name, "version": ver}))
json.dump({"packages": packages,
           "security-advisories": {"api-url": f"http://127.0.0.1:{port}/api/security-advisories/"}},
          open(f"{work}/satis/packages.json", "w"), indent=2)
A = "2026-01-15T10:00:00+00:00"
adv = {"advisories": {
  "acme/lib": [{"advisoryId": "PKSA-fix-lib1", "packageName": "acme/lib", "remoteId": "ACME-1",
                "title": "Lib RCE", "link": "https://example.test/lib1", "cve": "CVE-2026-0001",
                "affectedVersions": ">=1.0.0,<1.2.1", "severity": "high", "reportedAt": A,
                "sources": [{"name": "acme", "remoteId": "ACME-1"}]},
               # Unparseable as written, and with no leading version: never matches.
               {"advisoryId": "PKSA-junk-lib", "packageName": "acme/lib", "affectedVersions": "nonsense"}],
  "acme/tool": [{"advisoryId": "PKSA-fix-tool", "packageName": "acme/tool", "title": "Tool XSS",
                 "link": None, "cve": None, "affectedVersions": "<0.5|<1.1.0", "severity": "medium",
                 "reportedAt": "2026-02-01T00:00:00Z", "sources": [{"name": "acme", "remoteId": "ACME-2"}]},
                # A PARTIAL advisory: no title, sources or reportedAt. The range does not
                # parse as written, so Composer keeps the leading ">=1.0.0" and matches on it.
                {"advisoryId": "PKSA-partial-tool", "packageName": "acme/tool",
                 "affectedVersions": ">=1.0.0,<1.1.0 || weird"}],
  "acme/transit": [{"advisoryId": "PKSA-fix-transit", "packageName": "acme/transit", "title": "Transit SQLi",
                    "link": "https://example.test/t", "cve": "CVE-2026-0003", "affectedVersions": "<1.1.1",
                    "severity": "critical", "reportedAt": "2026-02-01T03:00:00+03:00", "sources": [{"name": "acme", "remoteId": "ACME-3"}]}],
  "acme/devtool": [{"advisoryId": "PKSA-fix-dev", "packageName": "acme/devtool", "title": "Dev only",
                    "link": "https://example.test/d", "cve": "CVE-2026-0004", "affectedVersions": "*",
                    "severity": "low", "reportedAt": A, "sources": [{"name": "acme", "remoteId": "ACME-4"}]},
                   # A PARTIAL advisory that still carries a severity, a CVE and a source. Composer
                   # reads a partial as its id and ranges only (no title, sources or reportedAt), so
                   # ignore-severity, the CVE and the remoteId must not apply to it.
                   {"advisoryId": "PKSA-partial-dev", "packageName": "acme/devtool", "affectedVersions": ">=1.0.0",
                    "severity": "critical", "cve": "CVE-2026-0009", "sources": [{"name": "acme", "remoteId": "ACME-PARTIAL"}]}],
  # Matches every version, including the dev branch, which Composer never asks about.
  "acme/branch": [{"advisoryId": "PKSA-fix-branch", "packageName": "acme/branch", "title": "Branch",
                   "link": None, "cve": None, "affectedVersions": "*", "severity": "high",
                   "reportedAt": A, "sources": [{"name": "acme", "remoteId": "ACME-5"}]}],
}}
json.dump(adv, open(f"{work}/satis/advisories.json", "w"), indent=2)
json.dump({"name": "acme/app",
           "require": {"acme/lib": "1.2.0", "acme/tool": "1.0.1", "acme/old": "1.0.0", "acme/branch": "dev-main"},
           "require-dev": {"acme/devtool": "1.0.0"},
           "repositories": [{"type": "composer", "url": f"http://127.0.0.1:{port}"}, {"packagist.org": False}],
           "config": {"secure-http": False}},
          open(f"{work}/proj/composer.json", "w"), indent=4)
