#!/usr/bin/env bash
#
# R1 side-by-side for `audit` (docs/COMPOSER-PARITY.md, P6): Composer 2.11.2's
# `composer audit` against ppkg's, over one project whose advisories come from a
# `composer` repository served by `php -S` on 127.0.0.1:8131. Both tools read the
# SAME advisory data: the fixture's router answers the advisory API for GET (ppkg)
# and POST (Composer), and logs the method it received.
#
# Packagist is switched off in the project, so nothing here depends on the
# network. The repository's root document carries `security-advisories` AND
# `metadata-url`, because Composer reads that block only inside the metadata-url
# branch (checked against the phar: without it Composer never queries the API).
#
# What is compared:
#   * the JSON (key order included) and the exit status, for every --format json
#     scenario: default (installed), --no-dev, -D, --locked, --ignore-severity,
#     --abandoned, a lock out of step with vendor/, config.policy ignore lists, and
#     --ignore-unreachable on a repository that refuses connections
#   * plain and summary stdout, byte for byte
#   * the refusals (bad --format, bad --abandoned, no vendor/, no lock)
#   * a lock of 606 packages, audited with --locked: the report, the number of
#     advisory requests, the names over all of them, and the method. Both tools
#     batch at 500, so both make exactly two POSTs — the row exists because ppkg
#     once asked with ONE GET, which packagist answers 414 past ~170 names, and
#     a tolerated 414 reads as "no advisories"
#
# What is NOT compared, and why: the table format (ppkg's own layout, declared in
# advisory.zig), and the text of the unreachable-repositories entries (Composer's
# TransportException message; the count is compared, and its difference declared).
# A positional path is accepted by ppkg and refused by Composer: a declared divergence.
#
# The MALWARE LIST is a second fixture, on its own port (8133): a repository that
# publishes `filter` the way packagist does, with a summary that names candidates
# and a package document that confirms them. Composer's `audit` exits 1 on a match
# on a list whose audit is `fail`, so the rows there pin ppkg's exit to Composer's,
# and the audit-policy variants (report, ignore, ignore, ignore-source, unreachable
# summary) each get a row. fixture-malware-gen.py is that fixture.
#
#   ./run.sh              compare; exit non-zero on an unrecorded difference
#   ./run.sh --record     the same, and rewrite RECORDED.txt (refuses if a row
#                         differs and is not a declared divergence)
#   ./run.sh --keep       leave the work directory in place and print its path
#
# Needs composer, php and python3, and a ppkg binary: $PPKG, else
# ../../../zig-out/bin/ppkg. Every run writes under a fresh mktemp dir and points
# COMPOSER_HOME at it, so the real $COMPOSER_HOME is never touched.
set -uo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ppkg=${PPKG:-$here/../../../zig-out/bin/ppkg}
record=0
keep=0
for a in "$@"; do
    case "$a" in
        --record) record=1 ;;
        --keep) keep=1 ;;
        *) echo "usage: $0 [--record] [--keep]" >&2; exit 2 ;;
    esac
done

for tool in composer php python3; do
    command -v "$tool" >/dev/null || { echo "need $tool on PATH" >&2; exit 2; }
done
[ -x "$ppkg" ] || { echo "no ppkg binary at $ppkg — run 'zig build' first, or set \$PPKG" >&2; exit 2; }

port=8131
mport=8133
for p in $port $mport; do
    if curl -s -o /dev/null -m 2 "http://127.0.0.1:$p/"; then
        echo "port $p is already serving something — refusing to compare against a stranger" >&2
        exit 2
    fi
done

work=$(mktemp -d) || exit 2
pid=0
pid2=0
cleanup() {
    # A pid of 0 would signal this process group, so each server is guarded.
    [ "$pid" -gt 0 ] && kill "$pid" 2>/dev/null
    [ "$pid2" -gt 0 ] && kill "$pid2" 2>/dev/null
    wait 2>/dev/null
    if [ "$keep" = 1 ]; then echo "kept work directory: $work" >&2; else rm -rf "$work"; fi
}
trap cleanup EXIT
export COMPOSER_HOME="$work/home"
export COMPOSER_CACHE_DIR="$work/home/cache"
export HKM_PKG_CACHE="$work/pcache"
mkdir -p "$COMPOSER_HOME" "$work/satis/dist" "$work/proj"

cp "$here/router.php" "$work/satis/router.php"
python3 -I "$here/fixture-gen.py" "$work" "$port" || { echo "fixture generation failed" >&2; exit 2; }

# `exec` so the TERM from the trap reaches php itself, not a subshell wrapping it.
( cd "$work/satis" && exec php -S 127.0.0.1:$port -t . router.php >/dev/null 2>"$work/php.log" ) & pid=$!
ready=0
for _ in $(seq 1 50); do
    body=$(curl -fsS "http://127.0.0.1:$port/packages.json" 2>/dev/null)
    # Readiness is the FIXTURE's content, not any server: a stale server on the
    # port would answer a bare probe and every row would agree for the wrong reason.
    case "$body" in *acme/devtool*) ready=1; break ;; esac
    sleep 0.1
done
[ "$ready" = 1 ] || { echo "the fixture server did not come up on $port" >&2; exit 2; }

cd "$work/proj" || exit 2
composer update --no-progress -q >"$work/update.log" 2>&1 || { echo "composer update failed; see $work/update.log" >&2; exit 2; }
composer install -q >/dev/null 2>&1 || { echo "composer install failed" >&2; exit 2; }

# Composer reads `security-advisories` only inside the metadata-url branch, so the
# key goes in now, after the tree exists: the packages were installed from the
# plain document, and the advisory data is what both tools then audit.
python3 -I -c '
import json, sys
d = json.load(open(sys.argv[1]))
d["metadata-url"] = "/p2/%package%.json"
json.dump(d, open(sys.argv[1], "w"), indent=2)' "$work/satis/packages.json" || { echo "could not add metadata-url" >&2; exit 2; }
# Both tools cache the root document (Composer for 600 s, ppkg for an hour), and
# the copy fetched during `update` has no metadata-url: drop both caches.
rm -rf "$COMPOSER_CACHE_DIR" "$HKM_PKG_CACHE"

rows="$work/rows.tsv"
: >"$rows"
fails=0
row() {                 # $1 label, $2 verdict
    printf '%s\t%s\n' "$1" "$2" >>"$rows"
    printf '%-72s %s\n' "$1" "$2"
    # A declared divergence is not a failure here: it is compared with RECORDED.txt
    # below, and a CHANGED one fails there.
    case "$2" in ok|"declared divergence:"*) ;; *) fails=$((fails+1)) ;; esac
}
# Both sides must be non-empty and equal. $1 label, $2 composer, $3 ppkg.
check() {
    if [ -z "$2$3" ]; then row "$1" "EMPTY on both sides: nothing was compared"
    elif [ "$2" != "$3" ]; then row "$1" "DIFFERS: composer=$2 ppkg=$3"
    else row "$1" "ok"; fi
}
# A divergence that is declared, not a failure: the verdict is written to
# RECORDED.txt and must stay exactly that. $1 label, $2 composer, $3 ppkg.
declared() {
    if [ "$2" = "$3" ]; then row "$1" "CHANGED: declared divergence no longer diverges ($2)"
    else row "$1" "declared divergence: composer=$2 ppkg=$3"; fi
}

# Normalised JSON, key order kept (both tools write it in the order it is compared).
# Invalid JSON normalises to PARSE-FAIL, which is never equal to a real answer.
# The unreachable entries are compared by count: their text is not Composer's.
norm() {
    python3 -I -c '
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    print("PARSE-FAIL"); sys.exit(0)
if "unreachable-repositories" in d:
    d["unreachable-repositories"] = len(d["unreachable-repositories"])
print(json.dumps(d))' "$1"
}

norm_without_unreachable() {
    python3 -I -c '
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    print("PARSE-FAIL"); sys.exit(0)
d.pop("unreachable-repositories", None)
print(json.dumps(d))' "$1"
}
unreachable_count() {
    python3 -I -c '
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    print("PARSE-FAIL"); sys.exit(0)
print(len(d.get("unreachable-repositories", [])))' "$1"
}

# Runs both tools with one set of flags. Sets c_rc/p_rc and writes the outputs.
run_both() {            # $1 = a tag, $2.. = flags (each an argument)
    local tag=$1; shift
    composer audit "$@" >"$work/$tag.c.out" 2>"$work/$tag.c.err"; c_rc=$?
    "$ppkg" audit "$@" >"$work/$tag.p.out" 2>"$work/$tag.p.err"; p_rc=$?
}

# ── JSON, and the exit status it implies ─────────────────────────────────────
scenarios=(
    "default:"
    "no-dev:--no-dev"
    "direct:-D"
    "direct-no-dev:-D --no-dev"
    "locked:--locked"
    "locked-no-dev:--locked --no-dev"
    "sev-high:--ignore-severity high"
    "sev-all:--ignore-severity high --ignore-severity medium --ignore-severity low --ignore-severity critical"
    "sev-bogus:--ignore-severity bogus"
    "abandoned-ignore:--abandoned ignore"
    "abandoned-report:--abandoned report"
    "abandoned-fail:--abandoned fail"
)
for s in "${scenarios[@]}"; do
    tag=${s%%:*}; flags=${s#*:}
    # shellcheck disable=SC2086
    run_both "$tag" -f json $flags
    check "audit -f json ($tag): output, key order included" \
        "$(norm "$work/$tag.c.out")" "$(norm "$work/$tag.p.out")"
    check "audit -f json ($tag): exit status" "$c_rc" "$p_rc"
done

# The table format is ppkg's own layout: only its exit status is compared.
run_both table-default
check "audit (table, default): exit status" "$c_rc" "$p_rc"

# ── plain and summary are byte-identical (stdout only) ────────────────────────
for fmt in plain summary; do
    for s in "default:" "sev-all:--ignore-severity high --ignore-severity medium --ignore-severity low --ignore-severity critical" "abandoned-report:--abandoned report"; do
        tag=${s%%:*}; flags=${s#*:}
        # shellcheck disable=SC2086
        run_both "$fmt-$tag" -f $fmt $flags
        check "audit -f $fmt ($tag): stdout" "$(cat "$work/$fmt-$tag.c.out")" "$(cat "$work/$fmt-$tag.p.out")"
        check "audit -f $fmt ($tag): exit status" "$c_rc" "$p_rc"
    done
done

# ── an empty project: nothing installed, nothing required ─────────────────────
mkdir -p "$work/empty" && printf '{"name": "acme/empty"}\n' >"$work/empty/composer.json"
( cd "$work/empty" && composer audit -f json >"$work/empty.c.out" 2>/dev/null ); c_rc=$?
( cd "$work/empty" && "$ppkg" audit -f json >"$work/empty.p.out" 2>/dev/null ); p_rc=$?
check "audit in an empty project (json): output" "$(norm "$work/empty.c.out")" "$(norm "$work/empty.p.out")"
check "audit in an empty project: exit status" "$c_rc" "$p_rc"

# ── refusals: same exit status ───────────────────────────────────────────────
run_both bad-format -f xml
check "audit -f xml: exit status" "$c_rc" "$p_rc"
run_both bad-abandoned --abandoned bogus
check "audit --abandoned bogus: exit status" "$c_rc" "$p_rc"
# Not an audit option in Composer. ppkg used to accept it as an exit-0 override.
run_both bad-no-fail --no-fail
check "audit --no-fail: exit status" "$c_rc" "$p_rc"
# Composer refuses a positional argument; ppkg audits the named directory instead.
# (Compared on stdout: both exit 1 here, because this project really has advisories.)
run_both positional .
# The row is a yes/no on "did composer write anything", which cannot say WHICH
# message arrived. On 2026-12-13 composer wrote to stdout here on both CI
# runners and nothing on two local machines, and the record could not explain
# it. Show the bytes whenever they exist; stderr, so no verdict moves.
if [ -s "$work/positional.c.out" ]; then
    printf '      [composer] stdout for a positional argument:\n' >&2
    sed -e 's/^/        | /' -e '12,$d' "$work/positional.c.out" >&2
fi
declared "audit with a positional path: stdout" \
    "$([ -s "$work/positional.c.out" ] && echo report || echo none)" \
    "$([ -s "$work/positional.p.out" ] && echo report || echo none)"

# ── the package set: a lock out of step with vendor/ ─────────────────────────
# Composer's `audit` reads vendor/composer/installed.json unless --locked is given.
# The lock says acme/lib 2.0.0 (no advisory covers it); vendor/ has 1.2.0 (one does).
cp composer.lock "$work/lock.aside"
python3 -I -c '
import json, sys
d = json.load(open(sys.argv[1]))
for p in d["packages"]:
    if p["name"] == "acme/lib":
        p["version"], p["version_normalized"] = "2.0.0", "2.0.0.0"
json.dump(d, open(sys.argv[1], "w"), indent=4)' composer.lock
run_both oos-default -f json
check "audit -f json (lock out of step, installed): output" "$(norm "$work/oos-default.c.out")" "$(norm "$work/oos-default.p.out")"
check "audit -f json (lock out of step, installed): exit status" "$c_rc" "$p_rc"
run_both oos-locked -f json --locked
check "audit -f json (lock out of step, --locked): output" "$(norm "$work/oos-locked.c.out")" "$(norm "$work/oos-locked.p.out")"
check "audit -f json (lock out of step, --locked): exit status" "$c_rc" "$p_rc"
cp "$work/lock.aside" composer.lock

# ── --locked without a lock ──────────────────────────────────────────────────
mv composer.lock "$work/lock.gone"
run_both nolock --locked
check "audit --locked with no composer.lock: exit status" "$c_rc" "$p_rc"
mv "$work/lock.gone" composer.lock

# ── config.policy ignore lists, which audit reads as its AUDIT rules ─────────
cp composer.json "$work/composer.json.aside"
python3 -I -c '
import json, sys
d = json.load(open(sys.argv[1]))
d.setdefault("config", {})["policy"] = {"advisories": {
    "ignore": {"acme/transit": "vendored copy"},
    "ignore-id": {"PKSA-fix-tool": "accepted until 1.1"},
}}
json.dump(d, open(sys.argv[1], "w"), indent=4)' composer.json
run_both config-ignore -f json
check "audit -f json (config.policy ignore lists): output" "$(norm "$work/config-ignore.c.out")" "$(norm "$work/config-ignore.p.out")"
check "audit -f json (config.policy ignore lists): exit status" "$c_rc" "$p_rc"
cp "$work/composer.json.aside" composer.json

# A PARTIAL advisory (acme/devtool, PKSA-partial-dev) named by its CVE, its source's
# remoteId and its severity. Composer's audit applies none of those to a partial, so
# it stays active; the full advisory it sits beside is what the ignore list changes.
python3 -I -c '
import json, sys
d = json.load(open(sys.argv[1]))
d.setdefault("config", {})["policy"] = {"advisories": {
    "ignore-id": {"CVE-2026-0009": "cve only", "ACME-PARTIAL": "remote id only"},
    "ignore-severity": {"critical": "severity only"},
}}
json.dump(d, open(sys.argv[1], "w"), indent=4)' composer.json
run_both partial-gates -f json
check "audit -f json (partial advisory, CVE/remoteId/severity ignores): output" "$(norm "$work/partial-gates.c.out")" "$(norm "$work/partial-gates.p.out")"
check "audit -f json (partial advisory, CVE/remoteId/severity ignores): exit status" "$c_rc" "$p_rc"
cp "$work/composer.json.aside" composer.json

# ── a repository that refuses connections ────────────────────────────────────
# Added after the install, so `composer install` is not what fails. Composer
# lets the transport exception escape (exit 100, measured against 2.11.2).
python3 -I -c '
import json, sys
d = json.load(open(sys.argv[1]))
d["repositories"].insert(1, {"type": "composer", "url": "http://127.0.0.1:1"})
json.dump(d, open(sys.argv[1], "w"), indent=4)' composer.json
run_both unreach -f json
check "audit -f json (unreachable repository): exit status" "$c_rc" "$p_rc"
run_both unreach-ignore -f json --ignore-unreachable
# Everything but the unreachable list: its text is Composer's exception message,
# and its count differs by design (below).
check "audit -f json (unreachable repository, --ignore-unreachable): output, unreachable list excluded" \
    "$(norm_without_unreachable "$work/unreach-ignore.c.out")" "$(norm_without_unreachable "$work/unreach-ignore.p.out")"
check "audit -f json (unreachable repository, --ignore-unreachable): exit status" "$c_rc" "$p_rc"
# Composer consults every repository a SECOND time for its malware filter list (active
# in audit by default), so the same dead repository is listed twice. ppkg does the same
# once a filter list is in play (advisory.zig, filterInPlay).
check "audit -f json (unreachable repository, --ignore-unreachable): unreachable entries, by count" \
    "$(unreachable_count "$work/unreach-ignore.c.out")" "$(unreachable_count "$work/unreach-ignore.p.out")"
cp "$work/composer.json.aside" composer.json

# ── the package set: an absent vendor/ ───────────────────────────────────────
mv vendor "$work/vendor.aside"
run_both novendor
check "audit with no vendor/: exit status" "$c_rc" "$p_rc"
mv "$work/vendor.aside" vendor

# ── more names than one request carries ──────────────────────────────────────
# The regression this pins, and the reason the request is a POST: ppkg used to
# ask with a GET carrying one packages[] parameter per name, which packagist
# answers 414 somewhere past 170 names (measured: 6,646 bytes of URL came back
# 200, 9,726 came back 414). Because an unreachable advisory list is TOLERATED
# by default — `ignore-unreachable`, which is Composer's default too — the 414
# never failed a run. It just removed the gate, on exactly the projects big
# enough to need one, and every fixture in this file was small enough to stay
# under the limit and keep agreeing.
#
# So: a lock with 600 extra packages, audited with --locked (no install, which
# is what keeps this affordable). Both tools batch at 500 — Composer's
# ADVISORY_API_BATCH_SIZE, ppkg's policy.advisory_batch_size — so both must make
# exactly two requests and both must ask about every name. The advisories that
# have to come back include one on a bulk package, which can only be answered if
# the second request was made at all.
mkdir -p "$work/bulk"
python3 -I -c '
import json, sys
work, port = sys.argv[1], sys.argv[2]
lock = json.load(open(work + "/proj/composer.lock"))
for i in range(600):
    lock["packages"].append({
        "name": "acme/bulk-%03d" % i, "version": "1.0.0", "version_normalized": "1.0.0.0",
        "type": "library",
        "dist": {"type": "zip", "url": "http://127.0.0.1:%s/dist/none.zip" % port, "reference": "0"*40},
    })
json.dump(lock, open(work + "/bulk/composer.lock", "w"), indent=4)
json.dump({"name": "acme/bulk-app",
           "repositories": [{"type": "composer", "url": "http://127.0.0.1:%s" % port}, {"packagist.org": False}],
           "config": {"secure-http": False}},
          open(work + "/bulk/composer.json", "w"), indent=4)
# An advisory on a name only the SECOND request can carry, whichever batch it
# lands in: if a tool asks about 500 of the 606 and calls that an answer, this
# is what is missing from its report.
adv = json.load(open(work + "/satis/advisories.json"))
adv["advisories"]["acme/bulk-599"] = [{
    "advisoryId": "PKSA-bulk-599", "packageName": "acme/bulk-599", "remoteId": "ACME-BULK",
    "title": "Bulk", "link": None, "cve": None, "affectedVersions": "*", "severity": "high",
    "reportedAt": "2026-01-15T10:00:00+00:00", "sources": [{"name": "acme", "remoteId": "ACME-BULK"}]}]
json.dump(adv, open(work + "/satis/advisories.json", "w"), indent=2)
' "$work" "$port" || { echo "bulk fixture generation failed" >&2; exit 2; }

# Each tool's requests are counted from its own slice of the log, so the two are
# never read as one another's.
log="$work/satis/requests.log"
lines_before=$(wc -l <"$log" 2>/dev/null || echo 0)
( cd "$work/bulk" && composer audit --locked -f json >"$work/bulk.c.out" 2>"$work/bulk.c.err" ); c_rc=$?
c_requests=$(tail -n +$((lines_before + 1)) "$log" | wc -l | tr -d ' ')
c_names=$(tail -n +$((lines_before + 1)) "$log" | awk -F'names=' '{s += $2} END {print s + 0}')
c_methods=$(tail -n +$((lines_before + 1)) "$log" | awk '{print $1}' | sort -u | paste -sd, -)
lines_before=$(wc -l <"$log")
( cd "$work/bulk" && "$ppkg" audit --locked -f json >"$work/bulk.p.out" 2>"$work/bulk.p.err" ); p_rc=$?
p_requests=$(tail -n +$((lines_before + 1)) "$log" | wc -l | tr -d ' ')
p_names=$(tail -n +$((lines_before + 1)) "$log" | awk -F'names=' '{s += $2} END {print s + 0}')
p_methods=$(tail -n +$((lines_before + 1)) "$log" | awk '{print $1}' | sort -u | paste -sd, -)

check "audit -f json --locked (606 packages): output, key order included" \
    "$(norm "$work/bulk.c.out")" "$(norm "$work/bulk.p.out")"
check "audit -f json --locked (606 packages): exit status" "$c_rc" "$p_rc"
check "audit --locked (606 packages): advisory requests made" "$c_requests" "$p_requests"
check "audit --locked (606 packages): names asked about, over all requests" "$c_names" "$p_names"
check "audit --locked (606 packages): request method" "$c_methods" "$p_methods"
# Pinned, not merely compared: two tools that agree on one request would agree
# for the wrong reason, and that is the state this test was written to end.
if [ "$p_requests" = 2 ] && [ "$p_methods" = POST ]; then
    row "audit --locked (606 packages): ppkg POSTs in two batches, not one GET" "ok"
else
    row "audit --locked (606 packages): ppkg POSTs in two batches, not one GET" \
        "DIFFERS: requests=$p_requests method=$p_methods"
fi
# The advisory on the far name is in the report, from both tools.
has_bulk() { grep -q 'PKSA-bulk-599' "$1" && echo reported || echo absent; }
check "audit --locked (606 packages): the advisory on the last name is reported" \
    "$(has_bulk "$work/bulk.c.out")" "$(has_bulk "$work/bulk.p.out")"

# ── the advisory request method, over the whole run ──────────────────────────
# Both tools POST. A GET here is the bug above, back again.
posts=$(grep -c '^POST ' "$log" 2>/dev/null || true)
gets=$(grep -c '^GET ' "$log" 2>/dev/null || true)
if [ "$posts" -gt 0 ] && [ "$gets" = 0 ]; then
    row "advisory API request method: POST, on both sides, every request" "ok"
else
    row "advisory API request method: POST, on both sides, every request" "DIFFERS: POST=$posts GET=$gets"
fi

# ── the malware filter list ──────────────────────────────────────────────────
# A second repository on 8133 that publishes `filter` the way packagist does: a
# summary naming the candidates, and a package document per candidate whose
# `filter.malware` confirms them. The project installs acme/bad with the
# install-time block off, so the lock and vendor/ exist for both tools; what is
# decided here is audit's answer under each config.policy.malware variant.
python3 -I "$here/fixture-malware-gen.py" "$work" "$mport" || { echo "malware fixture generation failed" >&2; exit 2; }
( cd "$work/mal-satis" && exec php -S 127.0.0.1:$mport -t . >/dev/null 2>"$work/php-mal.log" ) & pid2=$!
ready=0
for _ in $(seq 1 50); do
    case "$(curl -fsS "http://127.0.0.1:$mport/packages.json" 2>/dev/null)" in *acme/bad*) ready=1; break ;; esac
    sleep 0.1
done
[ "$ready" = 1 ] || { echo "the malware fixture server did not come up on $mport" >&2; exit 2; }

mproj="$work/mproj"
cd "$mproj" || exit 2
composer update --no-progress -q >"$work/mal-update.log" 2>&1 || { echo "malware fixture: composer update failed; see $work/mal-update.log" >&2; exit 2; }
composer install -q >/dev/null 2>&1 || { echo "malware fixture: composer install failed" >&2; exit 2; }
# The metadata-url goes in once the tree exists, as for the advisory fixture: the
# package documents are read by audit, not by the install.
python3 -I -c '
import json, sys
d = json.load(open(sys.argv[1]))
d["metadata-url"] = "/p2/%package%.json"
json.dump(d, open(sys.argv[1], "w"), indent=2)' "$work/mal-satis/packages.json" || { echo "could not add metadata-url" >&2; exit 2; }
rm -rf "$COMPOSER_CACHE_DIR" "$HKM_PKG_CACHE"
cp composer.json "$work/mproj.base.json"

# Runs both tools in the malware project under one config.policy (JSON). $1 tag,
# $2 config.policy JSON, $3.. the audit flags. Sets c_rc and p_rc.
mal_run() {
    local tag=$1 policy=$2; shift 2
    python3 -I -c '
import json, sys
d = json.load(open(sys.argv[1]))
d["config"]["policy"] = json.loads(sys.argv[2])
json.dump(d, open(sys.argv[3], "w"), indent=4)' "$work/mproj.base.json" "$policy" "$mproj/composer.json" || exit 2
    ( cd "$mproj" && composer audit "$@" >"$work/$tag.c.out" 2>"$work/$tag.c.err" ); c_rc=$?
    ( cd "$mproj" && "$ppkg" audit "$@" >"$work/$tag.p.out" 2>"$work/$tag.p.err" ); p_rc=$?
}
# The filter list's own entries, as the JSON carries them: the part under test.
filter_of() {
    python3 -I -c '
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    print("PARSE-FAIL"); sys.exit(0)
print(json.dumps(d.get("filter", "ABSENT")))' "$1"
}

mal_run mal-default '{"malware": {"block": false}}' -f json
check "malware: audit -f json (default fail): output, key order included" "$(norm "$work/mal-default.c.out")" "$(norm "$work/mal-default.p.out")"
check "malware: audit -f json (default fail): filter entries" "$(filter_of "$work/mal-default.c.out")" "$(filter_of "$work/mal-default.p.out")"
check "malware: audit -f json (default fail): exit status" "$c_rc" "$p_rc"

mal_run mal-plain '{"malware": {"block": false}}' -f plain
check "malware: audit -f plain (default fail): stdout" "$(cat "$work/mal-plain.c.out")" "$(cat "$work/mal-plain.p.out")"
check "malware: audit -f plain (default fail): exit status" "$c_rc" "$p_rc"

mal_run mal-summary '{"malware": {"block": false}}' -f summary
check "malware: audit -f summary (default fail): stdout" "$(cat "$work/mal-summary.c.out")" "$(cat "$work/mal-summary.p.out")"
check "malware: audit -f summary (default fail): exit status" "$c_rc" "$p_rc"

mal_run mal-table '{"malware": {"block": false}}'
check "malware: audit (table, default fail): exit status" "$c_rc" "$p_rc"

mal_run mal-locked '{"malware": {"block": false}}' -f json --locked
check "malware: audit -f json --locked (default fail): output, key order included" "$(norm "$work/mal-locked.c.out")" "$(norm "$work/mal-locked.p.out")"
check "malware: audit -f json --locked (default fail): exit status" "$c_rc" "$p_rc"

mal_run mal-report '{"malware": {"block": false, "audit": "report"}}' -f json
check "malware: audit -f json (audit report): output, key order included" "$(norm "$work/mal-report.c.out")" "$(norm "$work/mal-report.p.out")"
check "malware: audit -f json (audit report): exit status, a report does not fail" "$c_rc" "$p_rc"

mal_run mal-off '{"malware": {"block": false, "audit": "ignore"}}' -f json
check "malware: audit -f json (audit ignore): output, key order included" "$(norm "$work/mal-off.c.out")" "$(norm "$work/mal-off.p.out")"
check "malware: audit -f json (audit ignore): exit status" "$c_rc" "$p_rc"

mal_run mal-rule '{"malware": {"block": false, "ignore": {"acme/bad": "vetted"}}}' -f json
check "malware: audit -f json (ignore rule on the package): output, key order included" "$(norm "$work/mal-rule.c.out")" "$(norm "$work/mal-rule.p.out")"
check "malware: audit -f json (ignore rule on the package): exit status" "$c_rc" "$p_rc"

mal_run mal-cons '{"malware": {"block": false, "ignore": {"acme/bad": {"constraint": "<1.0.0", "reason": "x"}}}}' -f json
check "malware: audit -f json (ignore rule, constraint misses 1.0.0): output, key order included" "$(norm "$work/mal-cons.c.out")" "$(norm "$work/mal-cons.p.out")"
check "malware: audit -f json (ignore rule, constraint misses 1.0.0): exit status" "$c_rc" "$p_rc"

mal_run mal-src '{"malware": {"block": false, "ignore-source": ["alpha"]}}' -f json
check "malware: audit -f json (ignore-source alpha): output, key order included" "$(norm "$work/mal-src.c.out")" "$(norm "$work/mal-src.p.out")"
check "malware: audit -f json (ignore-source alpha): filter entries" "$(filter_of "$work/mal-src.c.out")" "$(filter_of "$work/mal-src.p.out")"
check "malware: audit -f json (ignore-source alpha): exit status" "$c_rc" "$p_rc"

# The summary names the candidate, so an unreachable summary is a transport failure:
# Composer lets it escape (exit 100). Fresh caches, so neither tool can answer from a
# copy fetched before the summary URL was broken.
cp "$work/mal-satis/packages.json" "$work/mal-packages.aside"
python3 -I -c '
import json, sys
d = json.load(open(sys.argv[1]))
d["filter"]["summary-url"] = "http://127.0.0.1:1/filter-summary.json"
json.dump(d, open(sys.argv[1], "w"), indent=2)' "$work/mal-satis/packages.json"
saved_c=$COMPOSER_CACHE_DIR; saved_p=$HKM_PKG_CACHE
export COMPOSER_CACHE_DIR="$work/cache-unreach" HKM_PKG_CACHE="$work/pcache-unreach"
mal_run mal-unreach '{"malware": {"block": false}}' -f json
check "malware: audit -f json (unreachable summary): exit status" "$c_rc" "$p_rc"
mal_run mal-unreach-ignore '{"malware": {"block": false}}' -f json --ignore-unreachable
check "malware: audit -f json (unreachable summary, --ignore-unreachable): output, unreachable list excluded" \
    "$(norm_without_unreachable "$work/mal-unreach-ignore.c.out")" "$(norm_without_unreachable "$work/mal-unreach-ignore.p.out")"
check "malware: audit -f json (unreachable summary, --ignore-unreachable): unreachable entries, by count" \
    "$(unreachable_count "$work/mal-unreach-ignore.c.out")" "$(unreachable_count "$work/mal-unreach-ignore.p.out")"
check "malware: audit -f json (unreachable summary, --ignore-unreachable): exit status" "$c_rc" "$p_rc"
export COMPOSER_CACHE_DIR=$saved_c HKM_PKG_CACHE=$saved_p
cp "$work/mal-packages.aside" "$work/mal-satis/packages.json"

# A custom list WITH sources. Composer fetches each source (https only), and the
# source here is unreachable, so Composer lets the transport failure escape (100).
# ppkg does not fetch a custom source: it refuses to call the report clean and exits 1
# (advisory.zig, the custom-list check). A declared divergence, and never an exit 0.
custom_src='"sources": [{"type": "url", "url": "https://127.0.0.1:1/list.json"}]'
mal_run mal-custom "{\"malware\": {\"block\": false, \"audit\": \"ignore\"}, \"mylist\": {\"audit\": \"fail\", $custom_src}}" -f json
declared "malware: custom list with sources (unreachable source): exit status" "$c_rc" "$p_rc"
# The same list with its audit ignored is never asked, by either tool: a clean 0.
mal_run mal-custom-off "{\"malware\": {\"block\": false, \"audit\": \"ignore\"}, \"mylist\": {\"audit\": \"ignore\", $custom_src}}" -f json
check "malware: custom list with sources, audit ignore: output, key order included" "$(norm "$work/mal-custom-off.c.out")" "$(norm "$work/mal-custom-off.p.out")"
check "malware: custom list with sources, audit ignore: exit status" "$c_rc" "$p_rc"

# ── the recording ────────────────────────────────────────────────────────────
recorded="$here/RECORDED.txt"
echo
if [ "$record" = 1 ]; then
    if [ "$fails" != 0 ]; then
        echo "audit parity: $fails row(s) differ and are not declared; RECORDED.txt not written" >&2
        exit 1
    fi
    { echo "Recorded side-by-side: composer 2.11.2 vs ppkg, $(date +%Y-%m-%d)."; echo "Regenerate with ./run.sh --record."; echo; cut -f1,2 "$rows" | sed 's/\t/  /'; } >"$recorded"
    echo "wrote $recorded"
    exit 0
fi
if [ -f "$recorded" ]; then
    expect=$(mktemp "$work/expect.XXXX")
    sed -n '/^$/,$p' "$recorded" | tail -n +2 >"$expect"
    if ! diff <(cut -f1,2 "$rows" | sed 's/\t/  /') "$expect" >"$work/recorded.diff"; then
        echo "rows differ from RECORDED.txt:" >&2
        cat "$work/recorded.diff" >&2
        fails=$((fails+1))
    fi
else
    echo "no RECORDED.txt: run ./run.sh --record once the rows are reviewed" >&2
    fails=$((fails+1))
fi

if [ "$fails" = 0 ]; then echo "audit parity: every row agrees or is a declared divergence"; exit 0; fi
echo "audit parity: $fails row(s) fail"; exit 1
