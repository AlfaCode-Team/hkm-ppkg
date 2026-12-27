#!/usr/bin/env python3
"""Record ppkg's real command surface into ppkg_data.json.

Nothing here is written from memory: every description, argument, option and
note is read back out of `ppkg help <command>`, and every worked example is a
command this script actually ran, with the output and exit status it produced.
A flag that is renamed or dropped therefore changes the manual, rather than
leaving a stale claim in it.
"""
import json, os, re, shutil, subprocess, sys, tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
PPKG = os.path.join(ROOT, "zig-out", "bin", "ppkg")
GUTTER = re.compile(r"^[\u250c\u2502\u2514\u251c][\s\u2500]*")
SECTIONS = {"Description", "Usage", "Arguments", "Options",
            "Options \u2014 every command", "Notes", "Commands", "Manifest",
            "Reports", "Tree", "Machine"}


def run(args, cwd=None, env=None):
    e = dict(os.environ)
    e["NO_COLOR"] = "1"
    # ppkg resolves the project from $PWD, not from getcwd(), so a leaked PWD
    # from this script's own directory would silently probe the wrong tree.
    if cwd:
        e["PWD"] = cwd
    if env:
        e.update(env)
    p = subprocess.run([PPKG] + args, cwd=cwd, env=e,
                       capture_output=True, text=True, timeout=90)
    return p.returncode, p.stdout + p.stderr


def strip_gutter(text):
    out = []
    for line in text.splitlines():
        line = line.rstrip()
        if not line:
            out.append("")
            continue
        m = GUTTER.match(line)
        if m:
            line = line[m.end():]
        out.append(line.rstrip())
    while out and not out[0]:
        out.pop(0)
    while out and not out[-1]:
        out.pop()
    return out


def split_pairs(lines):
    """Two-column rows: a name, >=2 spaces, then prose. Continuations fold in."""
    rows = []
    for line in lines:
        if not line.strip():
            continue
        m = re.match(r"^(\S.*?)\s{2,}(\S.*)$", line)
        if m:
            rows.append([m.group(1).strip(), m.group(2).strip()])
        elif rows:
            rows[-1][1] += " " + line.strip()
        else:
            rows.append([line.strip(), ""])
    return [{"name": a, "text": b} for a, b in rows]


def parse_help(text):
    lines = strip_gutter(text)
    if lines and lines[0].startswith("ppkg"):
        lines = lines[1:]
    buckets, current = {}, None
    for line in lines:
        s = line.strip()
        if s in SECTIONS:
            current = s
            buckets.setdefault(current, [])
            continue
        if current:
            buckets[current].append(line)
    out = {}
    for key, body in buckets.items():
        if key in ("Description",):
            out["description"] = " ".join(x.strip() for x in body if x.strip())
        elif key == "Usage":
            usage = [x.strip() for x in body if x.strip()]
            out["usage"] = [u for u in usage if not u.startswith("also spelled")]
            al = [u for u in usage if u.startswith("also spelled")]
            out["aliases"] = (al[0][len("also spelled"):].strip().split(", ")
                              if al else [])
        elif key == "Arguments":
            out["arguments"] = split_pairs(body)
        elif key == "Options":
            out["options"] = split_pairs(body)
        elif key == "Options \u2014 every command":
            out["global_options"] = split_pairs(body)
        elif key == "Notes":
            notes, buf = [], ""
            for line in body:
                if not line.strip():
                    continue
                if line.startswith("  ") and buf:
                    buf += " " + line.strip()
                else:
                    if buf:
                        notes.append(buf)
                    buf = line.strip()
            if buf:
                notes.append(buf)
            out["notes"] = notes
    return out


def list_commands():
    """Command names and their group, from `ppkg list` itself."""
    code, text = run(["list"])
    if code != 0:
        sys.exit(f"ppkg list failed ({code})\n{text}")
    groups, group, seen = [], None, set()
    for line in strip_gutter(text):
        s = line.strip()
        if s in ("Commands", "Manifest", "Reports", "Tree", "Machine"):
            group = {"name": s, "commands": []}
            groups.append(group)
            continue
        if s.startswith("Options"):
            group = None
            continue
        if group is None or not s.startswith("ppkg "):
            continue
        m = re.match(r"^ppkg ([a-z0-9-]+)", s)
        if m and m.group(1) not in seen:
            seen.add(m.group(1))
            group["commands"].append(m.group(1))
    return groups, text


# --------------------------------------------------------------------------
# Worked examples. Every one is RUN, offline, in a throwaway copy of a fixture;
# the transcript and exit status in the manual are what came back.
# --------------------------------------------------------------------------
FIXTURE = os.path.join(ROOT, "test", "parity", "install-lock", "fixture")

ZON = """.{
    .name = .demo,
    .version = "0.1.0",
    .fingerprint = 0x1f2e3d4c5b6a7988,
    .paths = .{""},
    .dependencies = .{},
}
"""


def php_fixture(tmp):
    d = os.path.join(tmp, "php")
    shutil.copytree(FIXTURE, d)
    # Switch packagist off, so resolution can only be answered by the two path
    # repositories. Without this, `update` goes to the network and the manual
    # would depend on what packagist served the day it was built.
    mf = os.path.join(d, "composer.json")
    m = json.load(open(mf))
    m["repositories"].append({"packagist.org": False})
    json.dump(m, open(mf, "w"), indent=4)
    return d


def zig_fixture(tmp, manifest=None, lock=None):
    d = os.path.join(tmp, "zig-" + str(len(os.listdir(tmp))))
    os.makedirs(d)
    open(os.path.join(d, "build.zig.zon"), "w").write(ZON)
    if manifest is not None:
        open(os.path.join(d, "ppkg.json"), "w").write(manifest)
    if lock is not None:
        open(os.path.join(d, "ppkg.lock"), "w").write(lock)
    return d


def record(examples, title, args, cwd, note=""):
    code, text = run(args, cwd=cwd)
    examples.append({
        "title": title,
        "command": "ppkg " + " ".join(args),
        "output": "\n".join(strip_gutter(text)),
        "exit": code,
        "note": note,
    })


def collect_examples(tmp):
    ex = {"php": [], "zig": []}
    d = php_fixture(tmp)

    record(ex["php"], "Check a manifest before anything else touches it",
           ["validate"], d,
           "validate reads composer.json alone. It needs no lock, no vendor/ "
           "and no network, so it is the cheapest thing to run first.")
    record(ex["php"], "Resolve the manifest and write a lock",
           ["update"], d,
           "update is the only command that resolves and writes composer.lock. "
           "Here the two dependencies are path repositories, so it completes "
           "with no network at all.")
    record(ex["php"], "Install exactly what the lock says",
           ["install"], d,
           "install resolves NOTHING. It reads composer.lock and builds "
           "vendor/ from it, which is why it is the command CI should run.")
    record(ex["php"], "See what is installed",
           ["show"], d)
    record(ex["php"], "Draw the require tree",
           ["show", "-t"], d)
    record(ex["php"], "Ask who requires a package",
           ["why", "probe/one"], d)
    record(ex["php"], "Licences of what is installed",
           ["licenses"], d)
    record(ex["php"], "Does this machine satisfy the platform requirements",
           ["check-platform-reqs"], d)
    record(ex["php"], "Is the lock in canonical form",
           ["lock", "--check"], d)
    record(ex["php"], "Regenerate the autoloader without touching the network",
           ["autoload", "-o"], d)

    # The refusal: a requirement the lock cannot answer.
    strict = os.path.join(tmp, "strict")
    shutil.copytree(d, strict)
    mf = os.path.join(strict, "composer.json")
    m = json.load(open(mf))
    m["require"]["probe/two"] = "^1.0"
    json.dump(m, open(mf, "w"), indent=4)
    record(ex["php"], "install REFUSES a lock that does not answer the manifest",
           ["install"], strict,
           "probe/two was added to composer.json by hand and the lock was left "
           "alone. Composer exits 4 here and names the requirement; so does "
           "ppkg. Neither installs around it.")

    # --- Zig ---
    z = zig_fixture(tmp)
    record(ex["zig"], "Adopt a project that build.zig.zon already describes",
           ["zig", "init"], z,
           "init is ADDITIVE and needs no network: it writes ppkg.json and "
           "ppkg.lock from what build.zig.zon already holds. An existing "
           "ppkg.json keeps every line, where composer init overwrites.")
    record(ex["zig"], "Report what the files say, fetching nothing",
           ["zig", "list"], z)

    z2 = zig_fixture(tmp, manifest=json.dumps({
        "name": "demo",
        "require": {"zig": "^0.17", "example/pkg": "^1.0"},
    }, indent=4) + "\n", lock=json.dumps({"packages": {}}, indent=4) + "\n")
    record(ex["zig"], "install REFUSES a lock that does not answer ppkg.json",
           ["zig", "install"], z2,
           "The lock holds no pin for example/pkg, so install — which resolves "
           "nothing — refuses BY NAME instead of going to the network. The "
           "refusal names the way out.")
    record(ex["zig"], "--dry-run writes nothing",
           ["zig", "install", "--dry-run"], z2)
    return ex


def main():
    if not os.path.exists(PPKG):
        sys.exit(f"build it first: {PPKG} is missing (`zig build`)")
    code, version = run(["--version"])
    groups, list_screen = list_commands()

    commands = {}
    for g in groups:
        for name in g["commands"]:
            rc, text = run(["help", name])
            if rc != 0:
                sys.exit(f"ppkg help {name} failed ({rc})\n{text}")
            commands[name] = parse_help(text)

    rc, zig_help = run(["help", "zig"])
    if rc != 0:
        sys.exit("ppkg help zig failed")
    commands["zig"] = parse_help(zig_help)

    with tempfile.TemporaryDirectory() as tmp:
        examples = collect_examples(tmp)

    data = {
        "version": version.strip(),
        "groups": groups,
        "commands": commands,
        "list_screen": "\n".join(strip_gutter(list_screen)),
        "examples": examples,
    }
    out = os.path.join(os.path.dirname(os.path.abspath(__file__)), "ppkg_data.json")
    json.dump(data, open(out, "w"), indent=1)
    n_opt = sum(len(c.get("options", [])) for c in commands.values())
    print(f"recorded {len(commands)} commands, {n_opt} command options, "
          f"{len(examples['php'])} php + {len(examples['zig'])} zig examples "
          f"-> {out}")


if __name__ == "__main__":
    main()
