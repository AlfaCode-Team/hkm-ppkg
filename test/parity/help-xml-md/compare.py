"""The comparison behind run.sh — see its header for what is claimed and why.

Prints one row per check, and `UNRECORDED` on any difference the recorded set
does not already carry. Run from the fixture project; takes the ppkg binary.
"""
import json
import re
import subprocess
import sys
import xml.etree.ElementTree as ET

PPKG = sys.argv[1]

# The structural attributes of an option element: what the descriptor says
# about how the argv is parsed, as opposed to what the option MEANS. A
# description is not comparable across two tools; these are.
OPTION_ATTRS = ("shortcut", "shortcuts", "accept_value", "is_value_required", "is_multiple")
ARG_ATTRS = ("is_required", "is_array")

# The markdown bullets, in Symfony's order. `Is negatable` is the one field
# markdown carries that neither of the other two descriptors does.
OPTION_BULLETS = ("Accept value", "Is value required", "Is multiple", "Is negatable", "Default")
ARG_BULLETS = ("Is required", "Is array", "Default")

# Differences that are declared, with the reason. Everything else is a defect.
DECLARED = {
    ("completion", "<shell>", "is_required"):
        "ppkg requires it; Composer's XML says optional and then exits 2 anyway",
    ("create-project", "<package>", "is_required"):
        "ppkg requires it and says so; Composer's XML says optional",
    ("completion", "<shell>", "Is required"):
        "the same divergence, as markdown spells it",
    ("create-project", "<package>", "Is required"):
        "the same divergence, as markdown spells it",
}

rows = []
unrecorded = 0


def mark(label, verdict):
    rows.append("%-58s %s" % (label, verdict))


def bad(label, verdict):
    global unrecorded
    mark(label, "UNRECORDED: %s" % verdict)
    unrecorded += 1


def run(argv):
    r = subprocess.run(argv, capture_output=True, text=True)
    return r.stdout, r.returncode


def xml_of(argv):
    text, code = run(argv)
    try:
        return ET.fromstring(text), text, code
    except ET.ParseError as e:
        return None, "%s" % e, code


# ── markdown, read back into the same shape the XML gives ───────────────────

def md_sections(text):
    """`{command name: {"usages": [...], "args": {...}, "opts": {...}}}`.

    One reader for both tools, so a difference in what it finds is a
    difference in the document rather than in how it was read.
    """
    out = {}
    # A command heading is a backticked name on its own line, underlined with
    # dashes to the width of the name plus its two backticks.
    for m in re.finditer(r"^`([^`\n]+)`\n(-+)$", text, re.M):
        name, rule = m.group(1), m.group(2)
        start = m.end()
        nxt = re.search(r"^`[^`\n]+`\n-+$", text[start:], re.M)
        body = text[start:start + nxt.start()] if nxt else text[start:]
        out[name] = parse_md_body(name, rule, body)
    return out


def parse_md_body(name, rule, body):
    got = {
        "rule": len(rule),
        "want_rule": len(name) + 2,
        "usages": re.findall(r"^\* `(.+)`$", body, re.M),
        "args": {},
        "opts": {},
    }
    args_at = body.find("\n### Arguments")
    opts_at = body.find("\n### Options")
    if args_at >= 0:
        end = opts_at if opts_at > args_at else len(body)
        got["args"] = parse_md_entries(body[args_at:end])
    if opts_at >= 0:
        got["opts"] = parse_md_entries(body[opts_at:])
    return got


def parse_md_entries(block):
    out = {}
    for m in re.finditer(r"^#### `([^`\n]+)`$", block, re.M):
        key = m.group(1)
        start = m.end()
        nxt = re.search(r"^#### `[^`\n]+`$", block[start:], re.M)
        piece = block[start:start + nxt.start()] if nxt else block[start:]
        bullets = {}
        for b in re.finditer(r"^\* ([A-Za-z ]+): (.+)$", piece, re.M):
            bullets[b.group(1)] = b.group(2).strip()
        out[key] = bullets
    return out


def main():
    pxml, ptext, pcode = xml_of([PPKG, "list", "--format=xml"])
    cxml, ctext, ccode = xml_of(["composer", "list", "--format=xml"])
    if pxml is None or cxml is None:
        print("one of the two tools did not print XML (ppkg %s / composer %s)"
              % (ptext[:120], ctext[:120]), file=sys.stderr)
        return 2
    pmd, _ = run([PPKG, "list", "--format=md"])
    cmd_md, _ = run(["composer", "list", "--format=md"])
    pjson_full = json.loads(run([PPKG, "list", "--format=json"])[0])

    # ── the shape of ppkg's own output, which only it can be wrong about ────
    mark("list --format=xml parses, and exits 0", "ok" if pcode == 0 else "DIFFERS: exit %s" % pcode)
    mark("the root is <symfony name version>",
         "ok" if pxml.tag == "symfony" and set(pxml.attrib) == {"name", "version"}
         else "DIFFERS: <%s %s>" % (pxml.tag, sorted(pxml.attrib)))
    mark("it carries <commands> then <namespaces>",
         "ok" if [c.tag for c in pxml] == ["commands", "namespaces"]
         else "DIFFERS: %s" % [c.tag for c in pxml])

    pcmds = {c.get("name"): c for c in pxml.find("commands")}
    ccmds = {c.get("name"): c for c in cxml.find("commands")}
    order = ["usages", "description", "help", "arguments", "options"]
    wrong = [n for n, c in pcmds.items() if [x.tag for x in c] != order]
    mark("every <command> has Symfony's five children, in order",
         "ok" if not wrong else "DIFFERS: %s" % wrong[:3])

    # A flag has NO <defaults> at all; a value option always has one. JSON
    # cannot say this, which is why it is checked here.
    slips = []
    for n, c in pcmds.items():
        for o in c.find("options"):
            has = o.find("defaults") is not None
            if has != (o.get("accept_value") == "1"):
                slips.append("%s %s" % (n, o.get("name")))
    mark("<defaults> appears exactly where a value is accepted",
         "ok" if not slips else "DIFFERS: %s" % slips[:3])

    # The same rule in Composer's own output, so the row above is a claim
    # about Symfony rather than about this reader.
    theirs = []
    for n, c in ccmds.items():
        for o in c.find("options"):
            has = o.find("defaults") is not None
            if has != (o.get("accept_value") == "1"):
                theirs.append("%s %s" % (n, o.get("name")))
    mark("the same rule holds in Composer's XML",
         "ok" if not theirs else "DIFFERS: %s" % theirs[:3])

    # `shortcuts` is written only when there is more than one short spelling.
    extra = [(n, o.get("name")) for n, c in pcmds.items() for o in c.find("options")
             if ("shortcuts" in o.attrib) != ("|" in (o.get("shortcut") or "") or
                                              len((o.get("shortcuts") or "").split("|")) > 1)]
    many = [(n, o.get("name")) for n, c in pcmds.items() for o in c.find("options")
            if "shortcuts" in o.attrib]
    mark("shortcuts= only where there is more than one short spelling",
         "ok, %d of them" % len(many) if not extra else "DIFFERS: %s" % extra[:3])

    pmds = md_sections(pmd)
    cmds_md = md_sections(cmd_md)
    rules = [n for n, s in pmds.items() if s["rule"] != s["want_rule"]]
    mark("every markdown heading is underlined to its own width",
         "ok, %d sections" % len(pmds) if not rules else "DIFFERS: %s" % rules[:3])
    mark("Composer's markdown reads back the same way",
         "ok, %d sections" % len(cmds_md) if cmds_md else "DIFFERS: read nothing")

    # Every spelling in the index links to the section of the command it names.
    anchors = re.findall(r"^\* \[`([^`]+)`\]\(#([^)]+)\)$", pmd, re.M)
    dangling = [a for _, a in anchors if a not in pmds]
    mark("every index anchor points at a section that exists",
         "ok, %d entries" % len(anchors) if not dangling else "DIFFERS: %s" % dangling[:3])
    mark("the index is sorted",
         "ok" if [n for n, _ in anchors] == sorted(n for n, _ in anchors) else "DIFFERS")

    # A script is a command on both tools, in both shapes.
    mark("a project script is a command in XML and in markdown",
         "ok" if ("mytask" in pcmds and "mytask" in ccmds and
                  "mytask" in pmds and "mytask" in cmds_md) else
         "DIFFERS: xml=%s/%s md=%s/%s" % ("mytask" in pcmds, "mytask" in ccmds,
                                          "mytask" in pmds, "mytask" in cmds_md))

    # One descriptor, two ways in.
    one, _, _ = xml_of([PPKG, "help", "show", "--format=xml"])
    # The element is nested four spaces deeper inside the list, so the
    # indentation between siblings differs and nothing else may.
    mark("help <cmd> --format=xml equals its entry in the list",
         "ok" if one is not None and
         ET.tostring(undent(one)) == ET.tostring(undent(pcmds["show"])) else "DIFFERS")
    one_md, _ = run([PPKG, "help", "show", "--format=md"])
    mark("help <cmd> --format=md equals its section in the list",
         "ok" if md_sections(one_md).get("show") == pmds.get("show") else "DIFFERS")

    # ── --short, in all three shapes and on both tools ─────────────────────
    # Symfony's short branch keeps a command's name, its description and its
    # ALIASES, and drops the synopsis with the definition it summarises. So a
    # command with no alias describes as `"usage": []`, which is the case a
    # reader of one example never sees.
    ps, _ = run([PPKG, "list", "--format=json", "--short"])
    cs, _ = run(["composer", "list", "--format=json", "--short"])
    pshort, cshort = json.loads(ps), json.loads(cs)
    want = ["name", "description", "usage", "hidden"]
    pbad = [c["name"] for c in pshort["commands"] if list(c.keys()) != want]
    cbad = [c["name"] for c in cshort["commands"] if list(c.keys()) != want]
    mark("--short json is four keys, in order, on both tools",
         "ok" if not pbad and not cbad else "DIFFERS: ppkg=%s composer=%s" % (pbad[:2], cbad[:2]))
    # The one claim only ppkg can break: every command, not just the first.
    aliases_ok = all(c["usage"] == [a for a in full["usage"][1:]]
                     for c in pshort["commands"]
                     for full in [next(f for f in pjson_full["commands"] if f["name"] == c["name"])])
    mark("--short usage is exactly the aliases of the full descriptor",
         "ok, %d commands" % len(pshort["commands"]) if aliases_ok else "DIFFERS")

    pxs, _, _ = xml_of([PPKG, "list", "--format=xml", "--short"])
    cxs, _, _ = xml_of(["composer", "list", "--format=xml", "--short"])
    def short_children(root):
        return {tuple(x.tag for x in c) for c in root.find("commands")}
    mark("--short xml is <usages> and <description>, on both tools",
         "ok" if (pxs is not None and cxs is not None and
                  short_children(pxs) == {("usages", "description")} and
                  short_children(cxs) == {("usages", "description")})
         else "DIFFERS: ppkg=%s composer=%s" % (
             short_children(pxs) if pxs is not None else None,
             short_children(cxs) if cxs is not None else None))

    pms, _ = run([PPKG, "list", "--format=md", "--short"])
    cms, _ = run(["composer", "list", "--format=md", "--short"])
    mark("--short md carries no option or argument heading",
         "ok" if "#### `" not in pms and "#### `" not in cms
         else "DIFFERS: ppkg=%s composer=%s" % ("#### `" in pms, "#### `" in cms))
    # `--raw` is inert on a machine shape: Symfony's `raw_text` is read by the
    # TEXT descriptor alone, and a JSON document has no markup to strip.
    praw, _ = run([PPKG, "list", "--format=json", "--raw"])
    craw, _ = run(["composer", "list", "--format=json", "--raw"])
    mark("--raw changes nothing in a machine shape, on both tools",
         "ok" if praw == run([PPKG, "list", "--format=json"])[0] and
                 craw == run(["composer", "list", "--format=json"])[0] else "DIFFERS")

    # ── the three descriptors of ppkg must agree with each other ────────────
    pjson = pjson_full
    disagree = []
    for c in pjson["commands"]:
        n = c["name"]
        if n not in pcmds or n not in pmds:
            disagree.append("%s is missing from a shape" % n)
            continue
        xo = {o.get("name"): o for o in pcmds[n].find("options")}
        mo = pmds[n]["opts"]
        for key, o in c["definition"]["options"].items():
            x = xo.get(o["name"])
            # Markdown keys an option by `--name|--no-name|-s|-ss`: the
            # negation first where there is one, then the shortcuts, joined.
            md_key, shared = md_key_for(mo, o["name"], o["shortcut"])
            m = mo.get(md_key) if md_key else None
            if x is None or m is None:
                disagree.append("%s %s is missing from a shape" % (n, o["name"]))
                continue
            full = x.get("shortcuts") or x.get("shortcut") or ""
            if full != o["shortcut"]:
                disagree.append("%s %s shortcut json=%r xml=%r" % (n, o["name"], o["shortcut"], full))
            for field, attr in (("accept_value", "accept_value"),
                                ("is_value_required", "is_value_required"),
                                ("is_multiple", "is_multiple")):
                if (x.get(attr) == "1") != o[field]:
                    disagree.append("%s %s %s json=%s xml=%s" % (n, o["name"], field, o[field], x.get(attr)))
            bullet = {"accept_value": "Accept value", "is_value_required": "Is value required",
                      "is_multiple": "Is multiple"}
            for field, label in bullet.items():
                if m.get(label) != ("yes" if o[field] else "no"):
                    disagree.append("%s %s %s json=%s md=%s" % (n, o["name"], field, o[field], m.get(label)))
            # A NEGATABLE option is one markdown row and two JSON entries, so
            # `--ansi` and the `--no-ansi` the JSON splits out both land on the
            # row that describes the pair. The row carries the negatable's own
            # default and says `Is negatable: yes`; the negation's `false` and
            # the pairing itself are the JSON's way of saying the same thing,
            # and comparing them here would be comparing two shapes rather
            # than two facts. Everything above this line is still compared for
            # both entries.
            if shared:
                if m.get("Is negatable") != "yes":
                    disagree.append("%s %s is paired in markdown but not negatable" % (n, o["name"]))
                continue
            if m.get("Is negatable") != "no":
                disagree.append("%s %s is negatable in markdown" % (n, o["name"]))
            if m.get("Default") != "`%s`" % php_default(o["default"]):
                disagree.append("%s %s default json=%r md=%s" % (n, o["name"], o["default"], m.get("Default")))
            want = xml_default(o["default"])
            got = [d.text for d in x.find("defaults")] if x.find("defaults") is not None else None
            if x.get("accept_value") == "1" and got != want:
                disagree.append("%s %s default json=%r xml=%r" % (n, o["name"], o["default"], got))
        args = c["definition"]["arguments"]
        if isinstance(args, dict):
            xa = {a.get("name"): a for a in pcmds[n].find("arguments")}
            for key, a in args.items():
                x = xa.get(key)
                m = pmds[n]["args"].get(key)
                if x is None or m is None:
                    disagree.append("%s <%s> is missing from a shape" % (n, key))
                    continue
                for field, attr, label in (("is_required", "is_required", "Is required"),
                                           ("is_array", "is_array", "Is array")):
                    if (x.get(attr) == "1") != a[field]:
                        disagree.append("%s <%s> %s json=%s xml=%s" % (n, key, field, a[field], x.get(attr)))
                    if m.get(label) != ("yes" if a[field] else "no"):
                        disagree.append("%s <%s> %s json=%s md=%s" % (n, key, field, a[field], m.get(label)))
    if disagree:
        for d in disagree[:10]:
            bad("the three descriptors disagree", d)
    else:
        mark("ppkg's json, xml and md agree on every structural fact",
             "ok, %d commands" % len(pjson["commands"]))

    # ── the structural comparison against Composer, group by group ──────────
    by_spelling = {}
    for c in cxml.find("commands"):
        spellings = [c.get("name")] + [u.text for u in list(c.find("usages"))[1:]]
        for name in spellings:
            by_spelling[name] = c
    cmd_sections = {}
    for name, sec in cmds_md.items():
        cmd_sections[name] = sec

    groups = 0
    diffs = []
    # A group with no counterpart is not compared, and a comparison that did
    # not happen must be as visible as one that did ([R3]): an option whose
    # markdown KEY differs between the tools would otherwise vanish from the
    # count rather than fail.
    skipped = {"command": 0, "option": 0, "argument": 0, "md option": 0, "md argument": 0}
    for name in sorted(pcmds):
        c = by_spelling.get(name)
        if c is None:
            skipped["command"] += 1
            continue
        co = {o.get("name"): o for o in c.find("options")}
        for o in pcmds[name].find("options"):
            k = o.get("name")
            if k not in co:
                skipped["option"] += 1
                continue
            groups += 1
            for attr in OPTION_ATTRS:
                mine, theirs = o.get(attr), co[k].get(attr)
                if mine != theirs:
                    diffs.append((name, k, attr, mine, theirs))
            mine = [d.text for d in o.find("defaults")] if o.find("defaults") is not None else None
            theirs = [d.text for d in co[k].find("defaults")] if co[k].find("defaults") is not None else None
            if mine != theirs:
                diffs.append((name, k, "defaults", mine, theirs))
        ca = {a.get("name"): a for a in c.find("arguments")}
        for a in pcmds[name].find("arguments"):
            k = a.get("name")
            if k not in ca:
                skipped["argument"] += 1
                continue
            groups += 1
            for attr in ARG_ATTRS:
                mine, theirs = a.get(attr), ca[k].get(attr)
                if mine != theirs:
                    diffs.append((name, "<%s>" % k, attr, mine, theirs))

        # And the same groups again, as markdown spells them.
        if name in pmds and name in cmd_sections:
            for key, bullets in pmds[name]["opts"].items():
                theirs = cmd_sections[name]["opts"].get(key)
                if theirs is None:
                    skipped["md option"] += 1
                    continue
                groups += 1
                for label in OPTION_BULLETS:
                    if bullets.get(label) != theirs.get(label):
                        diffs.append((name, key, label, bullets.get(label), theirs.get(label)))
            for key, bullets in pmds[name]["args"].items():
                theirs = cmd_sections[name]["args"].get(key)
                if theirs is None:
                    skipped["md argument"] += 1
                    continue
                groups += 1
                for label in ARG_BULLETS:
                    if bullets.get(label) != theirs.get(label):
                        diffs.append((name, "<%s>" % key, label, bullets.get(label), theirs.get(label)))

    mark("shared (command, option/argument) groups compared", str(groups))
    # An option that exists on both tools but is keyed differently in markdown
    # would be skipped here and caught by the XML pass above, which compares
    # `shortcut` outright — so this row is a cross-check on the reader, and
    # the XML and markdown skips should move together.
    mark("groups skipped for want of a counterpart",
         ", ".join("%s %d" % (k, v) for k, v in skipped.items()))
    for cname, opt, field, mine, theirs in diffs:
        why = DECLARED.get((cname, opt, field))
        label = "%s %s %s" % (cname, opt, field)
        if why:
            mark(label, "diverges as recorded: %s" % why)
        else:
            bad(label, "ppkg=%s composer=%s" % (json.dumps(mine), json.dumps(theirs)))

    for r in rows:
        print(r)
    return 0


def md_key_for(mo, name, shortcut):
    """The markdown heading an option's JSON entry belongs to, and whether it
    is SHARED with another entry — which happens for a negatable option, whose
    one row stands for `--x` and the `--no-x` the JSON splits out."""
    exact = name + ("|" + shortcut if shortcut else "")
    if exact in mo:
        return exact, False
    for k in mo:
        if name in k.split("|"):
            return k, True
    return None, False


def undent(el):
    """A copy with the pretty-printing whitespace dropped: the text of an
    element that has children, and every tail. The text of a LEAF is left
    alone — `<help>` carries its own one-space continuation indent, which
    Symfony writes at every nesting depth alike."""
    out = ET.Element(el.tag, dict(el.attrib))
    kids = list(el)
    out.text = None if kids else el.text
    for k in kids:
        out.append(undent(k))
    return out


def php_default(value):
    """A JSON default as PHP's `var_export` spells it, which is what Symfony's
    markdown descriptor prints. The same table as `describe.zig`'s
    `phpDefault`, written here independently so a change to one is caught."""
    if value is None:
        return "NULL"
    if value is True:
        return "true"
    if value is False:
        return "false"
    if isinstance(value, list):
        return "array ()" if not value else "array (...)"
    return "'%s'" % value


def xml_default(value):
    """The `<default>` children Symfony's XML descriptor writes, or [] for
    `<defaults/>` — PHP's rule, which drops a null and an empty array."""
    if value is None or value == [] or value == "":
        return []
    if value is True:
        return ["true"]
    if value is False:
        return ["false"]
    if isinstance(value, list):
        return [str(v) for v in value]
    return [str(value)]


sys.exit(main())
