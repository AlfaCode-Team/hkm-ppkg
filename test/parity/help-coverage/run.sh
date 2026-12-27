#!/usr/bin/env bash
#
# PER-COMMAND HELP, checked in both directions (docs/COMPOSER-PARITY.md, P6).
#
# `src/help.zig` is a hand-written table, so unlike Composer's help — which
# Symfony generates from the very objects that parse the argv — nothing stops
# it from describing an option the parser does not take, or from omitting one
# it does. Both failures are silent to a reader, and the second is the reason
# this tranche exists at all. So the table is checked from both ends:
#
#   A. every (command, option) pair the help CLAIMS is accepted by the real
#      binary — it must not answer "Unknown option" for anything it advertises;
#   B. every option COMPOSER documents for that command is either listed on
#      ppkg's screen or named in its Notes. A Composer user who reads the screen
#      must not be left to discover an absence by typing it.
#
# (B) is what makes this a parity suite rather than a self-test: the right-hand
# side is `composer list --format=json`, whose `definition.options` is the same
# source the short-option table was built from.
#
# Both halves walk EVERY spelling a command answers to, because an alias that
# routes to the same function can still be missing from a table.
#
# One probe argument is load-bearing: `browse` and `home` are given `-s`, which
# makes them PRINT the url. Without it they spawn `open <url>` for real, and
# this suite opened a browser four times a run.
#
#   ./run.sh              check, exit non-zero on a claim that does not hold
#   ./run.sh --record     the same, and rewrite RECORDED.txt
#
# Needs composer, php and python3, and a ppkg binary: $PPKG, else
# ../../../zig-out/bin/ppkg.
set -u
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
root=$(cd -- "$here/../../.." && pwd)
ppkg=${PPKG:-$root/zig-out/bin/ppkg}
record=0
[ "${1:-}" = "--record" ] && record=1

for tool in composer php python3; do
    command -v "$tool" >/dev/null || { echo "need $tool on PATH" >&2; exit 2; }
done
[ -x "$ppkg" ] || { echo "no ppkg binary at $ppkg — run 'zig build' first, or set \$PPKG" >&2; exit 2; }

work=$(mktemp -d) || exit 2
# $HC_KEEP leaves the fixture behind, for chasing a row by hand.
if [ -n "${HC_KEEP:-}" ]; then
    trap 'echo "kept: $work" >&2' EXIT
else
    trap 'rm -rf "$work"' EXIT
fi
export COMPOSER_HOME="$work/home" COMPOSER_CACHE_DIR="$work/home/cache"
export HKM_PKG_CACHE="$work/home/cache"
export COMPOSER_ROOT_VERSION=1.0.0
export COLUMNS=1000 NO_COLOR=1
mkdir -p "$COMPOSER_HOME" "$work/proj/src"

# A project with one real dependency, so the commands that need an installed
# tree have one and the probe exercises the same code path a reader would.
cat > "$work/proj/composer.json" <<'JSON'
{
    "name": "acme/app",
    "description": "the help-coverage fixture",
    "license": "MIT",
    "require": { "psr/log": "^3.0" },
    "autoload": { "psr-4": { "Acme\\App\\": "src/" } }
}
JSON
( cd "$work/proj" && composer install --no-progress -q ) >"$work/install.log" 2>&1 || {
    echo "composer install failed; see $work/install.log" >&2; cat "$work/install.log" >&2; exit 2; }
# $work/proj is the PRISTINE tree from here on; each command is probed in a
# fresh copy of it. Probing them all in one directory let the installing
# commands grow it — `install --prefer-source` brings a .git with it — until
# `archive --ignore-filters` was packing thousands of files and timing out,
# which the row reported as "advertised and refused".
mv "$work/proj" "$work/base"

composer list --format=json > "$work/clist.json" 2>/dev/null || { echo "composer list failed" >&2; exit 2; }

python3 - "$root/src/help.zig" "$work/clist.json" "$ppkg" "$work/base" "$here" "$record" <<'PY'
import json, re, shutil, subprocess, sys, os

help_zig, clist_path, ppkg, base, here, record = sys.argv[1:7]
# Each command gets this directory, refilled from `base` before its own probes,
# so no probe can be affected by what another left behind.
proj = os.path.join(os.path.dirname(base), "probe")

# PWD, not just cwd: `util.absPath` resolves a relative path against $PWD
# rather than getcwd(), so a child whose cwd was changed WITHOUT its PWD being
# updated — which is what subprocess's `cwd=` does — acts on the directory PWD
# still names. That made every probe here run against the REPOSITORY: `archive`
# packed 840 MB of it and was killed at 137s, and the row read "advertised and
# refused" until the two were made to agree.
def fresh():
    shutil.rmtree(proj, ignore_errors=True)
    shutil.copytree(base, proj, symlinks=True)
# Somewhere for `archive` to write that is NOT the project: an archive left in
# the tree is packed by the next one, and with `--ignore-filters` the fourth
# run took over a minute. That read as "advertised and refused" until the row
# was made to print TIMEOUT.
arch = os.path.join(os.path.dirname(base), "arch")
os.makedirs(arch, exist_ok=True)
record = record == "1"
src = open(help_zig).read()

# --- the table, read out of the Zig source -------------------------------
# The POOL only: a `.over` row is formatted identically, and reading the whole
# file let `init`'s `--homepage=URL` overwrite the pooled boolean that `browse`
# carries, which made the probe append a value and the row fail.
pool_src = src[src.index("pub const options = [_]Opt{"):src.index("pub const commands = [_]Command{")]
spell = dict(re.findall(r'\.name = "(--[a-z0-9.-]+)", \.spell = "([^"]*)"', pool_src))
body = src[src.index("pub const commands = [_]Command{"):]
cmds = []
for block in re.findall(r"\n    \.\{\n(.*?)\n    \},", body, re.S):
    words = re.findall(r'"([a-z0-9.-]+)"', re.search(r"\.words = &\.\{(.*?)\},", block, re.S).group(1))
    opts = []
    m = re.search(r"\.opts = &\.\{(.*?)\n        \},", block, re.S)
    if m: opts = re.findall(r'"(--[a-z0-9.-]+)"', m.group(1))
    # A command's own rows win: `archive --format` is tar or zip and takes a
    # value, `browse --homepage` is a boolean where `init --homepage` is not.
    over = dict(re.findall(r'\.name = "(--[a-z0-9.-]+)", \.spell = "([^"]*)"',
                           re.search(r"\.over = &\.\{(.*?)\n        \},", block, re.S).group(1))) if ".over = " in block else {}
    notes = " ".join(re.findall(r'"((?:[^"\\]|\\.)*)"', re.search(r"\.notes = &\.\{(.*?)\n        \},", block, re.S).group(1))) if ".notes" in block else ""
    cmds.append((words, opts, notes, over))
if not cmds:
    print("could not read any command out of src/help.zig", file=sys.stderr); sys.exit(2)

# --- Composer's own definition -------------------------------------------
cl = json.load(open(clist_path))
def opts_of(c):
    o = c["definition"]["options"]
    return list(o.values()) if isinstance(o, dict) else o
glob = set.intersection(*[{o["name"] for o in opts_of(c)} for c in cl["commands"]])
comp = {c["name"]: {o["name"] for o in opts_of(c)} - glob for c in cl["commands"]}
for c in cl["commands"]:
    for a in c.get("usage", [])[1:]:
        comp[a.strip()] = comp[c["name"]]

VAL = {"--format":"json","--audit-format":"table","--dir":".","--file":"a.zip","--ignore-severity":"low",
 "--abandoned":"report","--type":"library","--prefer-install":"dist","--apcu-autoloader-prefix":"p",
 "--apcu-prefix":"p","--ignore-platform-req":"ext-foo","--ignore":"ext-foo","--with":"psr/log:^3.0",
 "--name":"x/y","--stability":"dev","--license":"MIT","--autoload":"src/","--php":"8.4","--limit":"5",
 "--repository":"https://example.invalid","--require":"x/y:^1.0","--require-dev":"x/y:^1.0",
 "--cooldown-period":"0","--bump-after-update":"dev","--timeout":"5","--author":"A <a@b.c>",
 "--description":"d","--homepage":"https://example.invalid","--after":"x","--before":"x"}
POS = {"require":["psr/log"],"remove":["psr/log"],"reinstall":["psr/log"],"why":["psr/log"],
 "depends":["psr/log"],"prohibits":["psr/log","1.0"],"why-not":["psr/log","1.0"],
 # `-s` is NOT optional here: without it `browse`/`home` really do spawn
 # `open <url>`, and probing their two options on both spellings opened
 # github.com/php-fig/log in the user's browser on every run of this suite.
 "browse":["-s","psr/log"],"home":["-s","psr/log"],"show":["psr/log"],"info":["psr/log"],
 "bump":["psr/log"],"search":["log"],"find":["log"],"run-script":["nosuchscript"],
 "run":["nosuchscript"],"script":["nosuchscript"],"create-project":["acme/nope","/tmp/ppkg-hc-probe"],
 "create":["acme/nope","/tmp/ppkg-hc-probe"],"completion":["bash"],"repository":["list"],
 "repo":["list"],"policy":["list"],"global":["about"]}
DRY = {"install","update","upgrade","u","require","req","r","remove","rm"}

rows, fails = [], 0
def mark(label, msg):
    global fails
    print(f"{label:<54} {msg}")
    rows.append(f"{label:<54} {msg}")
    if msg != "ok": fails += 1

# --- A: nothing is advertised that the parser refuses ---------------------
# $HC_ONLY narrows the walk to one command while a row is being chased; the
# recording is of the whole thing, so a narrowed run never rewrites it.
only = os.environ.get("HC_ONLY", "")
print("== every option the help claims is accepted, on every spelling")
probed = 0
for words, opts, _, over in cmds:
    if only and words[0] != only: continue
    fresh()
    broken = []
    for w in words:
        for f in opts:
            argv = [ppkg, w] + POS.get(w, [])
            takes = "=" in over.get(f, spell.get(f, ""))
            argv.append((f + "=" + (arch if f == "--dir" else VAL.get(f, "1"))) if takes else f)
            if w == "archive" and f != "--dir": argv.append("--dir=" + arch)
            if w in DRY: argv.append("--dry-run")
            # A timeout is a MEASUREMENT that failed, not an answer from the
            # binary — and several probes here reach the network (`audit` wants
            # the advisory database, `update --dry-run` wants metadata), so a
            # stall on one of them is not a fact about the option. Recorded as
            # a verdict it made this suite irreproducible: two runs an hour
            # apart blamed `update --strict-psr-autoloader` and then
            # `audit --no-dev`, neither of which is broken. So the probe is
            # repeated once, and only a pair that stalls TWICE is reported —
            # which is still how a genuine hang shows up, just not how a slow
            # mirror does.
            t = None
            for attempt in (1, 2):
                try:
                    r = subprocess.run(argv, cwd=proj, capture_output=True, text=True, timeout=60,
                                       env={**os.environ, "NO_COLOR": "1", "EDITOR": "true",
                                            "PWD": proj})
                    t = r.stdout + r.stderr
                    break
                except subprocess.TimeoutExpired:
                    if os.environ.get("HC_DEBUG"):
                        print(f"  timed out (attempt {attempt}):", " ".join(argv),
                              "in", proj, file=sys.stderr)
            # The retry runs in the directory the first attempt was killed in
            # — not pristine, but the next COMMAND gets a fresh copy anyway,
            # and a pair that answers "Unknown option" does so before it has
            # touched anything.
            if t is None:
                t = "TIMEOUT"
            probed += 1
            if os.environ.get("HC_DEBUG"):
                print(f"  probe cwd={proj} files={len(os.listdir(proj))} argv={' '.join(argv[1:])} -> {' '.join(t.split())[:70]}", file=sys.stderr)
            if "Unknown option" in t or "Unknown subcommand" in t or "TIMEOUT" in t:
                # Say what was seen: a row that only names the pair leaves the
                # reader to reproduce it, and a probe artefact looks exactly
                # like a real defect until the sentence is read.
                why = "TIMEOUT" if t == "TIMEOUT" else " ".join(
                    (t.split("Unknown option", 1)[-1] if "Unknown option" in t
                     else t.split("Unknown subcommand", 1)[-1]).split())[:60]
                broken.append(f"{w} {f} ({why})")
    mark(f"{words[0]}: {len(opts)} option(s) × {len(words)} spelling(s)",
         "ok" if not broken else "ADVERTISED AND REFUSED: " + ", ".join(broken))

# --- B: nothing Composer documents is missing from the screen -------------
print()
print("== every option Composer documents is on the screen or in its Notes")
for words, opts, notes, _ in cmds:
    if only and words[0] != only: continue
    theirs = set()
    for w in words:
        theirs |= comp.get(w, set())
    missing = sorted(o for o in theirs
                     if o not in opts and o.lstrip("-") not in notes and o not in notes)
    mark(f"{words[0]}: {len(theirs)} Composer option(s)",
         "ok" if not missing else "ABSENT FROM THE SCREEN: " + " ".join(missing))

print()
print(f"probed {probed} (command, option) pairs")
now = "\n".join(rows) + "\n"
rec = os.path.join(here, "RECORDED.txt")
if only:
    print("(HC_ONLY was set: a narrowed run neither compares nor records)")
elif record:
    open(rec, "w").write(now)
    print(f"recorded {len(rows)} rows")
elif os.path.exists(rec) and not only:
    want = open(rec).read()
    if want == now:
        print(f"matches RECORDED.txt ({len(rows)} rows)")
    else:
        print("DIFFERS from RECORDED.txt:")
        import difflib
        sys.stdout.writelines(difflib.unified_diff(want.splitlines(True), now.splitlines(True),
                                                   "RECORDED.txt", "now"))
        fails += 1
else:
    print("no RECORDED.txt yet — run with --record")

print("ok" if fails == 0 else f"{fails} row(s) need attention")
sys.exit(0 if fails == 0 else 1)
PY
