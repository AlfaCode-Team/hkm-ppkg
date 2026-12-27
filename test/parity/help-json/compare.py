"""The comparison behind run.sh — see its header for what is claimed and why.

Prints one row per check, and `UNRECORDED` on any difference the recorded set
does not already carry. Run from the fixture project; takes the ppkg binary.
"""
import json
import subprocess
import sys

PPKG = sys.argv[1]

# The structural fields: what a descriptor says about how the argv is parsed,
# as opposed to what it says the option MEANS. These are comparable across the
# two tools; a description is not.
OPTION_FIELDS = ("shortcut", "accept_value", "is_value_required", "is_multiple", "default")
ARG_FIELDS = ("is_required", "is_array", "default")

# Differences that are declared, with the reason. Everything else is a defect.
DECLARED = {
    ("completion", "<shell>", "is_required"):
        "ppkg requires it; Composer's JSON says optional and then exits 2 anyway",
    ("create-project", "<package>", "is_required"):
        "ppkg requires it and says so; Composer's JSON says optional",
}

rows = []
unrecorded = 0


def mark(label, verdict):
    rows.append("%-58s %s" % (label, verdict))


def read(argv):
    r = subprocess.run(argv, capture_output=True, text=True)
    try:
        return json.loads(r.stdout), r.returncode
    except json.JSONDecodeError:
        return None, r.returncode


def main():
    global unrecorded

    pl, px = read([PPKG, "list", "--format=json"])
    cl, cx = read(["composer", "list", "--format=json"])
    if pl is None or cl is None:
        print("one of the two tools did not print JSON (ppkg exit %s, composer exit %s)" % (px, cx),
              file=sys.stderr)
        return 2

    # ── the shape of ppkg's own output, which only it can be wrong about ─────
    mark("list --format=json parses, and exits 0", "ok" if px == 0 else "DIFFERS: exit %s" % px)
    mark("application carries name and version",
         "ok" if set(pl["application"]) == {"name", "version"} else "DIFFERS: %s" % sorted(pl["application"]))

    keys = ["name", "description", "usage", "help", "definition", "hidden"]
    bad_keys = [c["name"] for c in pl["commands"] if list(c.keys()) != keys]
    mark("every descriptor has Symfony's six keys, in order",
         "ok" if not bad_keys else "DIFFERS: %s" % bad_keys[:3])

    # PHP encodes an empty map as `[]`, and a consumer indexing `arguments`
    # must not meet two types across commands.
    wrong_empty = [c["name"] for c in pl["commands"]
                   if c["definition"]["arguments"] == {} or
                   (isinstance(c["definition"]["arguments"], list) and c["definition"]["arguments"])]
    mark("an empty argument map is [] as PHP encodes one",
         "ok" if not wrong_empty else "DIFFERS: %s" % wrong_empty[:3])

    # A project script is a command on both tools, so it has a descriptor.
    pnames = {c["name"] for c in pl["commands"]}
    cnames = {c["name"] for c in cl["commands"]}
    mark("a project script is a command on both",
         "ok" if ("mytask" in pnames and "mytask" in cnames) else
         "DIFFERS: ppkg=%s composer=%s" % ("mytask" in pnames, "mytask" in cnames))
    pns = pl["namespaces"][0]["commands"]
    mark("its alias is in the namespace, which is sorted",
         "ok" if ("mt" in pns and pns == sorted(pns)) else "DIFFERS")

    # `help <command> --format=json` is the same bytes as that command's entry
    # in the list — one descriptor, two ways in.
    one, _ = read([PPKG, "help", "show", "--format=json"])
    from_list = [c for c in pl["commands"] if c["name"] == "show"][0]
    mark("help <cmd> --format=json equals its entry in the list",
         "ok" if one == from_list else "DIFFERS")
    script_one, _ = read([PPKG, "help", "mytask", "--format=json"])
    mark("help <script> --format=json describes the script",
         "ok" if script_one and script_one["name"] == "mytask" else "DIFFERS")

    # ── the structural comparison, option by option and argument by argument ─
    by_spelling = {}
    for c in cl["commands"]:
        for name in [c["name"]] + c["usage"][1:]:
            by_spelling[name] = c

    groups = 0
    diffs = []
    for p in sorted(pl["commands"], key=lambda c: c["name"]):
        c = by_spelling.get(p["name"])
        if c is None:
            continue
        po, co = p["definition"]["options"], c["definition"]["options"]
        for k, o in po.items():
            if k not in co:
                continue
            groups += 1
            for f in OPTION_FIELDS:
                if o[f] != co[k][f]:
                    diffs.append((p["name"], "--" + k, f, o[f], co[k][f]))
        pa, ca = p["definition"]["arguments"], c["definition"]["arguments"]
        if isinstance(pa, dict) and isinstance(ca, dict):
            for k, a in pa.items():
                if k not in ca:
                    continue
                groups += 1
                for f in ARG_FIELDS:
                    if a[f] != ca[k][f]:
                        diffs.append((p["name"], "<%s>" % k, f, a[f], ca[k][f]))

    mark("shared (command, option/argument) groups compared", str(groups))
    for cmd, opt, field, mine, theirs in diffs:
        why = DECLARED.get((cmd, opt, field))
        label = "%s %s %s" % (cmd, opt, field)
        if why:
            mark(label, "diverges as recorded: %s" % why)
        else:
            mark(label, "UNRECORDED: ppkg=%s composer=%s" % (json.dumps(mine), json.dumps(theirs)))
            unrecorded += 1

    for r in rows:
        print(r)
    return 0


sys.exit(main())
