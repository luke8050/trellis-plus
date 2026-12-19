#!/bin/bash
# Regression suite for trellis-plus v3.
#
# usage:  BASE=/path/to/unzipped/trellis-project  bash test-harness/run-regression.sh
#   BASE     a project produced by `trellis init --opencode` (Trellis 0.6.17 was used); required
#   TOOL     trellis-plus directory (default: parent of this script)
#   ONLY     comma separated groups to run, e.g. ONLY=D,E   (default: all)
#   V11_TOOL optional: a v1.1 trellis-plus directory; enables the v1.1 -> v2 upgrade test in group A
#
# Conventions
#   * run with bash (not sh/dash). Exit code = number of failed assertions.
#   * every gate rule has a positive case, a negative case and a REVERSE control: `reverse` breaks the rule's logic in the
#     installed gate.mjs (exact-string mutation, the anchor must match exactly N times) and the very same check must then FAIL;
#     the original is restored afterwards. A rule whose check survives its own mutation is a bad test.
#   * assertions on error texts always check the expected message, never the exit code alone (v1.1 lesson: two "passing"
#     tests were failing for the wrong reason).
#   * nothing here talks to a real ocr / mvn / network: fake-ocr and fake-mvn are used.

HERE="$(cd "$(dirname "$0")" && pwd)"
TOOL="${TOOL:-$(dirname "$HERE")}"
BASE="${BASE:?set BASE=/path/to/a/trellis-initialized/project}"
BASE="$(cd "$BASE" && pwd)" || { echo "BASE is not a directory: $BASE" >&2; exit 2; }   # absolute: the suite cd's around, a relative BASE breaks every group after the first
WORK="$(mktemp -d /tmp/plus-reg.XXXXXX)"
export TRELLIS_CONTEXT_ID=plusreg
TVER="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["version"])' "$TOOL/package.json")"; TVER_RE="${TVER//./\\.}"   # the tool version, read from the tool under test
# BASE from git has no .trellis/.developer (gitignored): task.py create needs one
export TRELLIS_DEVELOPER="${TRELLIS_DEVELOPER:-regression}"
unset TRELLIS_PLUS_TASK TRELLIS_PLUS_SKIP_GATE
PASS=0; FAIL=0; SKIP=0; LAST=""; RC=0
export PATH="$HERE/fake-ocr:$HERE/fake-mvn:$PATH"

ok()   { echo "  ✓ $1"; PASS=$((PASS+1)); }
bad()  { echo "  ✗ $1"; FAIL=$((FAIL+1)); }
skip() { echo "  - SKIPPED $1"; SKIP=$((SKIP+1)); }
run()  { LAST="$("$@" 2>&1)"; RC=$?; }                       # run <cmd...>  → $LAST output, $RC exit code
show() { echo "$LAST" | head -${2:-8} | sed 's/^/      /'; }
exit_is() { [ "$RC" -eq "$2" ] && ok "$1" || { bad "$1 (exit $RC, want $2)"; show; }; }
has()   { echo "$LAST" | grep -qE -- "$2" && ok "$1" || { bad "$1 (pattern: $2)"; show; }; }
hasnt() { echo "$LAST" | grep -qE -- "$2" && { bad "$1 (unexpected: $2)"; show; } || ok "$1"; }
# check <label> <want-exit> <pattern|-> <cmd...> : one assertion = exit code AND message
check() { local label="$1" want="$2" pat="$3"; shift 3; run "$@"
  if [ "$RC" -eq "$want" ] && { [ "$pat" = "-" ] || echo "$LAST" | grep -qE -- "$pat"; }; then ok "$label"; else bad "$label (exit $RC, want $want; pattern: $pat)"; show 10; fi; }
# chk <want-exit> <pattern|-> <cmd...> : silent version, returns 0/1 (used by reverse)
chk() { local want="$1" pat="$2"; shift 2; local out; out="$("$@" 2>&1)"; local rc=$?
  [ "$rc" -eq "$want" ] && { [ "$pat" = "-" ] || echo "$out" | grep -qE -- "$pat"; }; }
want() { [ -z "$ONLY" ] || [[ ",$ONLY," == *",$1,"* ]]; }

# sedi <sed-args...>: in-place sed that works on both BSD (macOS, needs an empty backup suffix) and GNU sed
sedi() { if sed --version >/dev/null 2>&1; then sed -i "$@"; else sed -i '' "$@"; fi; }
# edit <file> <old> <new> [count]: exact replacement; the anchor must occur exactly <count> (default 1) times
edit() { F="$1" OLD="$2" NEW="$3" CNT="${4:-1}" python3 - <<'PY' || bad "edit: anchor not found exactly ${4:-1}x in $1: ${2:0:60}"
import os, sys
f = os.environ["F"]; s = open(f, encoding="utf8").read()
if s.count(os.environ["OLD"]) != int(os.environ["CNT"]): sys.exit(1)
open(f, "w", encoding="utf8").write(s.replace(os.environ["OLD"], os.environ["NEW"]))
PY
}
# reverse <label> <count> <old> <new> <chk-args...>: break the rule in the installed gate.mjs, the check must fail, then restore
reverse() {
  local label="$1" cnt="$2" old="$3" new="$4"; shift 4
  local gf="$W/.trellis/plus/gate.mjs"; cp "$gf" "$WORK/gate.orig"
  if ! F="$gf" OLD="$old" NEW="$new" CNT="$cnt" python3 - <<'PY'
import os, sys
f = os.environ["F"]; s = open(f, encoding="utf8").read()
if s.count(os.environ["OLD"]) != int(os.environ["CNT"]): sys.exit(1)
open(f, "w", encoding="utf8").write(s.replace(os.environ["OLD"], os.environ["NEW"]))
PY
  then bad "reverse [$label]: mutation anchor does not occur exactly $cnt time(s) in gate.mjs"; cp "$WORK/gate.orig" "$gf"; return; fi
  if "$@" >/dev/null 2>&1; then bad "reverse [$label]: the check still passes with the rule broken (useless test)"; else ok "reverse [$label]: check fails when the rule is broken"; fi
  cp "$WORK/gate.orig" "$gf"
  "$@" >/dev/null 2>&1 || bad "reverse [$label]: check does not pass again after restoring gate.mjs"
}
# reverse_file <label> <relpath-in-tool> <count> <old> <new> <fn> [args]: mutate a file of a COPY of the tool (the installer or an asset);
# <fn> gets the copy's directory as its LAST argument and must FAIL there (and pass with the real tool).
reverse_file() {
  local label="$1" rel="$2" cnt="$3" old="$4" new="$5"; shift 5
  rm -rf "$WORK/toolmut"; cp -r "$TOOL" "$WORK/toolmut"
  if ! F="$WORK/toolmut/$rel" OLD="$old" NEW="$new" CNT="$cnt" python3 - <<'PY'
import os, sys
f = os.environ["F"]; s = open(f, encoding="utf8").read()
if s.count(os.environ["OLD"]) != int(os.environ["CNT"]): sys.exit(1)
open(f, "w", encoding="utf8").write(s.replace(os.environ["OLD"], os.environ["NEW"]))
PY
  then bad "reverse [$label]: mutation anchor does not occur exactly $cnt time(s) in $rel"; rm -rf "$WORK/toolmut"; return; fi
  if "$@" "$WORK/toolmut" >/dev/null 2>&1; then bad "reverse [$label]: the check still passes with the rule broken (useless test)"; else ok "reverse [$label]: check fails when the rule is broken"; fi
  "$@" "$TOOL" >/dev/null 2>&1 || bad "reverse [$label]: the check does not pass with the real tool"
  rm -rf "$WORK/toolmut"
}

gc() { git -c user.email=a@b -c user.name=t commit -q --no-verify "$@" >/dev/null 2>&1; }
fresh() { rm -rf "$1"; cp -r "$BASE" "$1"; ( cd "$1" && git init -q . && git add -A >/dev/null 2>&1 && gc -m init ); }
snap()  { ( cd "$1" && find .trellis .opencode -type f -not -path '*/backup/*' -not -name '*.pyc' | sort | xargs sha256sum ); }
newtask() { ( cd "$1" && python3 .trellis/scripts/task.py create "$2" --slug "$2" --description "regression task" >/dev/null 2>&1 ); ls -d "$1"/.trellis/tasks/*-"$2" | sed "s#^$1/##"; }
# use <project>: all gate calls go through $G
use() { W="$1"; G="node $W/.trellis/plus/gate.mjs"; }
# mkproj <dir>: BASE + apply --all + the order-dedupe Java sources, committed (hook bypassed)
mkproj() { fresh "$1"; node "$TOOL/trellis-plus.mjs" apply "$1" --all >/dev/null 2>&1
  mkdir -p "$1/src/main/java/com/acme"; cp "$HERE"/fixtures/lint/java/*.java "$1/src/main/java/com/acme/"
  ( cd "$1" && git add -A >/dev/null 2>&1 && gc -m plus ); use "$1"; }
# setprof <profile>: set profile in the installed plus.config.json (groups that test blocking review/manifests gates use strict; the shipped default is standard)
setprof() { python3 - "$W/.trellis/plus/plus.config.json" "$1" <<'PY3'
import json, sys
f = sys.argv[1]; d = json.load(open(f, encoding="utf8")); d["profile"] = sys.argv[2]; json.dump(d, open(f, "w", encoding="utf8"), indent=2)
PY3
}
# tri <task> <round> <lines...>: write reviews/ocr-triage.md for ocr-r<round>.json
tri() { local t="$1" n="$2"; shift 2; mkdir -p "$W/$t/reviews"; { printf 'Report: ocr-r%s.json\nRound: %s\n\n' "$n" "$n"; printf '%s\n' "$@"; } > "$W/$t/reviews/ocr-triage.md"; }
SAMPLE="$TOOL/assets/spec/plus-doc-samples"; FX="$HERE/fixtures/lint"
# fill <task> [tier]: the shipped sample + fixtures as a valid plan (L: with code map)
fill() { local T="$1"; cp "$SAMPLE/prd.md" "$W/$T/prd.md"
  if [ "${2:-L}" != "S" ]; then cp "$SAMPLE/design.md" "$W/$T/design.md"; cp "$FX/implement.md" "$W/$T/implement.md"; fi
  if [ "${2:-L}" = "L" ]; then mkdir -p "$W/$T/research"; cp "$FX/code-map.md" "$W/$T/research/code-map.md"; fi; }
# mkplan <slug> <tier>: task + tier + seed + valid documents; echoes the task path
mkplan() { local T; T="$(newtask "$W" "$1")"; $G tier "$T" "$2" --reason "regression: tier $2" >/dev/null 2>&1; $G seed "$T" >/dev/null 2>&1; fill "$T" "$2"; echo "$T"; }

# editall <file> <old> <new>: replace every occurrence (at least one must exist)
editall() { F="$1" OLD="$2" NEW="$3" python3 - <<'PY' || bad "editall: anchor not found in $1: ${2:0:60}"
import os, sys
f = os.environ["F"]; s = open(f, encoding="utf8").read()
if os.environ["OLD"] not in s: sys.exit(1)
open(f, "w", encoding="utf8").write(s.replace(os.environ["OLD"], os.environ["NEW"]))
PY
}
# dropline <file> <prefix>: delete the lines that start with <prefix> (at least one must exist)
dropline() { F="$1" PRE="$2" python3 - <<'PY' || bad "dropline: no line starts with: ${2:0:60}"
import os, sys
f = os.environ["F"]; L = open(f, encoding="utf8").read().split("\n"); keep = [l for l in L if not l.startswith(os.environ["PRE"])]
if len(keep) == len(L): sys.exit(1)
open(f, "w", encoding="utf8").write("\n".join(keep))
PY
}
# dropsection <file> <heading line>: delete a "## " section up to the next "## " heading
dropsection() { F="$1" H="$2" python3 - <<'PY' || bad "dropsection: heading not found: $2"
import os, re, sys
f = os.environ["F"]; s = open(f, encoding="utf8").read(); h = os.environ["H"]
a = s.find("\n" + h + "\n")
if a < 0: sys.exit(1)
m = re.search(r"\n## ", s[a + 1 + len(h):])
b = a + 1 + len(h) + (m.start() if m else len(s))
open(f, "w", encoding="utf8").write(s[:a] + s[b:])
PY
}

# tool version from package.json, available to every selected group
tv() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]+"/package.json"))["version"])' "$1"; }
TV="$(tv "$TOOL")"

echo "regression workdir: $WORK"

############################################################################################################
if want A; then
echo "== A. install / idempotency / doctor / parser / breadcrumbs / plugin / upgrade / revert"
W1="$WORK/a"; fresh "$W1"
cp "$W1/.trellis/workflow.md" "$WORK/o.workflow"; cp "$W1/.trellis/scripts/task.py" "$WORK/o.task"
cp "$W1/.opencode/lib/trellis-context.js" "$WORK/o.ctx"; cp "$W1/.opencode/plugins/inject-subagent-context.js" "$WORK/o.inject"; cp "$W1/.trellis/config.yaml" "$WORK/o.config"
cp "$W1/.opencode/agents/trellis-implement.md" "$WORK/o.impl"; cp "$W1/.opencode/agents/trellis-check.md" "$WORK/o.check"
run node "$TOOL/trellis-plus.mjs" apply "$W1" --all;           exit_is "apply --all (project path as argument, cwd elsewhere)" 0
snap "$W1" > "$WORK/s1"; run node "$TOOL/trellis-plus.mjs" apply "$W1" --all; snap "$W1" > "$WORK/s2"
cmp -s "$WORK/s1" "$WORK/s2" && ok "apply is idempotent" || bad "apply is idempotent"
run node "$TOOL/trellis-plus.mjs" doctor "$W1";                exit_is "doctor passes after apply" 0
cfgver() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("version"))' "$1/.trellis/plus/plus.config.json"; }
[ "$(cfgver "$W1")" = "$TV" ] && ok "a fresh apply leaves plus.config.json with the package.json version ($TV)" || bad "a fresh apply leaves plus.config.json with the package.json version ($TV; got $(cfgver "$W1"))"
cp "$W1/.trellis/plus/plus.config.json" "$WORK/a.ver.cfg"
python3 - "$W1/.trellis/plus/plus.config.json" <<'PY2'
import json, sys
f = sys.argv[1]; d = json.load(open(f)); d.pop("version"); d["ocr"]["maxRerun"] = 1; json.dump(d, open(f, "w"), indent=2)
PY2
run node "$TOOL/trellis-plus.mjs" doctor "$W1"; exit_is "doctor flags a plus.config.json without a version" 1; has "...and says what is wrong" "plus.config.json version is missing"
run node "$TOOL/trellis-plus.mjs" apply "$W1" --all; exit_is "apply stamps the missing version" 0
[ "$(cfgver "$W1")" = "$TV" ] && ok "...version is $TV again" || bad "...version is $TV again"
[ "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["ocr"]["maxRerun"])' "$W1/.trellis/plus/plus.config.json")" = "1" ] && ok "...and the user's own keys are untouched (ocr.maxRerun stays 1)" || bad "...and the user's own keys are untouched"
sedi "s/\"version\": \"$TV\"/\"version\": \"2.0.0\"/" "$W1/.trellis/plus/plus.config.json"
run node "$TOOL/trellis-plus.mjs" doctor "$W1"; exit_is "doctor flags an older version" 1; has "...naming both versions" "version is \"2.0.0\", this tool is $TV"
run node "$TOOL/trellis-plus.mjs" apply "$W1" --all; [ "$(cfgver "$W1")" = "$TV" ] && ok "apply upgrades 2.0.0 -> $TV" || bad "apply upgrades 2.0.0 -> $TV"
cp "$WORK/a.ver.cfg" "$W1/.trellis/plus/plus.config.json"
ver_stamped() { local t="$1" w="$WORK/vs"; fresh "$w"; node "$t/trellis-plus.mjs" apply "$w" --all >/dev/null 2>&1
  python3 - "$w/.trellis/plus/plus.config.json" <<'PY3'
import json, sys
f = sys.argv[1]; d = json.load(open(f)); d.pop("version", None); json.dump(d, open(f, "w"), indent=2)
PY3
  node "$t/trellis-plus.mjs" apply "$w" --all >/dev/null 2>&1; [ "$(cfgver "$w")" = "$(tv "$t")" ]; }
chk 0 - ver_stamped "$TOOL" && ok "apply re-stamps the version (helper holds on the real tool)" || bad "apply re-stamps the version (helper)"
reverse_file "apply stamps the version" trellis-plus.mjs 1 '  stampVersion()
  let good = patchWorkflow()' '  let good = patchWorkflow()' ver_stamped
# the version comes from package.json: change it in a COPY of the tool and the stamped value must follow (not a constant)
ver_follows() { local t="$1" c="$WORK/tvcopy" w="$WORK/vf"; rm -rf "$c"; cp -r "$t" "$c"
  python3 - "$c/package.json" <<'PY3'
import json, sys
f = sys.argv[1]; d = json.load(open(f)); d["version"] = "9.9.9"; json.dump(d, open(f, "w"), indent=2)
PY3
  fresh "$w"; node "$c/trellis-plus.mjs" apply "$w" --all >/dev/null 2>&1; [ "$(cfgver "$w")" = "9.9.9" ] && node "$c/trellis-plus.mjs" doctor "$w" >/dev/null 2>&1; }
chk 0 - ver_follows "$TOOL" && ok "the stamped version follows package.json (copy set to 9.9.9: config says 9.9.9, doctor passes)" || bad "the stamped version follows package.json (copy set to 9.9.9)"
reverse_file "version is read from package.json" trellis-plus.mjs 1 '  TOOL_VERSION = doc.version' '  TOOL_VERSION = "2.1.0"' ver_follows
# the shipped config no longer carries a second, hard-coded version
[ "$(grep -c '"version"' "$TOOL/assets/plus/plus.config.json")" = "0" ] && ok "assets/plus/plus.config.json has no hard-coded version (package.json is the only source)" || bad "assets/plus/plus.config.json has no hard-coded version"
# unreadable / invalid package.json: apply and doctor stop with exit 2, say why, and write nothing; --help still works
ver_bad() { local mode="$1" cmd="$2" t="$3" c="$WORK/tvbad" w="$WORK/vb"; rm -rf "$c"; cp -r "$t" "$c"
  case "$mode" in
    missing) rm "$c/package.json" ;;
    invalid) echo '{ not json' > "$c/package.json" ;;
    nover)   echo '{"name":"x"}' > "$c/package.json" ;;
    badver)  echo '{"version":"latest"}' > "$c/package.json" ;;
  esac
  fresh "$w"; snap "$w" > "$WORK/vb.before"
  run node "$c/trellis-plus.mjs" $cmd "$w" --all; ver_bad_rc=$RC; ver_bad_out="$LAST"
  snap "$w" > "$WORK/vb.after"
  [ "$ver_bad_rc" = "2" ] && echo "$ver_bad_out" | grep -qE 'cannot read the tool version|"version" must be a semver' && cmp -s "$WORK/vb.before" "$WORK/vb.after" && [ ! -e "$w/.trellis/plus" ]; }
for m in missing invalid nover badver; do
  chk 0 - ver_bad "$m" apply "$TOOL" && ok "apply with package.json '$m' exits 2, explains, and writes nothing" || bad "apply with package.json '$m' exits 2, explains, and writes nothing"
done
chk 0 - ver_bad missing doctor "$TOOL" && ok "doctor with a missing package.json exits 2 as well" || bad "doctor with a missing package.json exits 2 as well"
ver_bad_dry() { local t="$1" c="$WORK/tvbad2" w="$WORK/vb2"; rm -rf "$c"; cp -r "$t" "$c"; rm "$c/package.json"; fresh "$w"
  node "$c/trellis-plus.mjs" apply "$w" --dry-run >/dev/null 2>&1; [ $? -eq 2 ]; }
chk 0 - ver_bad_dry "$TOOL" && ok "apply --dry-run with a missing package.json also exits 2" || bad "apply --dry-run with a missing package.json also exits 2"
ver_help_ok() { local t="$1" c="$WORK/tvbad3"; rm -rf "$c"; cp -r "$t" "$c"; rm "$c/package.json"; node "$c/trellis-plus.mjs" -h 2>&1 | grep -q "Usage"; }
chk 0 - ver_help_ok "$TOOL" && ok "-h works without package.json (help does not need the version)" || bad "-h works without package.json"
ver_bad_missing_t() { ver_bad missing apply "$1"; }; ver_bad_semver_t() { ver_bad badver apply "$1"; }
reverse_file "package.json errors stop apply" trellis-plus.mjs 1 '  if (!loadToolVersion()) return false
' '' ver_bad_missing_t
reverse_file "a non-semver version is rejected" trellis-plus.mjs 1 '!SEMVER_RE.test(doc.version)' 'false' ver_bad_semver_t
no_grill_warning() { local t="$1" w="$WORK/ng"; fresh "$w"; local o; o="$(HOME="$WORK/emptyhome" node "$t/trellis-plus.mjs" apply "$w" --all 2>&1)"; ! echo "$o" | grep -qiE "grill-me|grilling"; }
chk 0 - no_grill_warning "$TOOL" && ok "apply does not look for /grill-me or grilling (no warning when they are not installed)" || bad "apply does not look for /grill-me or grilling"
reverse_file "no grill-me check at install" trellis-plus.mjs 1 '  stampVersion()
  let good = patchWorkflow()' '  log.warn("skill \"grill-me\" not found")
  let good = patchWorkflow()' no_grill_warning
cp "$W1/.trellis/plus/plus.config.json" "$WORK/a.cfg"
python3 - "$W1/.trellis/plus/plus.config.json" <<'PY2'
import json, sys
f = sys.argv[1]; d = json.load(open(f)); d["gates"] = {"lintplan": "warn"}; json.dump(d, open(f, "w"))
PY2
run node "$TOOL/trellis-plus.mjs" doctor "$W1"; has "doctor warns about an invalid gates key (every gate would exit 2)" "plus.config.json: plus.config.json: gates.lintplan is unknown|gates.lintplan is unknown.*exits 2"
python3 - "$W1/.trellis/plus/plus.config.json" <<'PY2'
import json, sys
f = sys.argv[1]; d = json.load(open(f)); d["gates"] = {"lintPlan": "warn", "designReview": "off"}; json.dump(d, open(f, "w"))
PY2
run node "$TOOL/trellis-plus.mjs" doctor "$W1"; has "doctor lists the switches that are not error" 'gate switches that are not "error": lintPlan=warn, designReview=off'; exit_is "...and stays green (switches are the user's choice)" 0
cp "$WORK/a.cfg" "$W1/.trellis/plus/plus.config.json"
for s in 1.6 1.7 2.4 2.5; do
  run bash -c "cd '$W1' && python3 .trellis/scripts/get_context.py --mode phase --step $s --platform opencode | head -1"
  has "get_context --step $s finds the step" "^#### $s "
done
run bash -c "cd '$W1' && python3 .trellis/scripts/get_context.py --mode phase --step 1.8 --platform opencode | head -3"
hasnt "the v1.1 step 1.8 (alignment) is gone" "^#### 1\.8 "
run node "$HERE/smoke_load.mjs" "$W1";                          has "patched inject-subagent-context.js really imports" "LOAD OK"
LAST="$(grep -c 'plus-design-reviewer' "$W1/.opencode/lib/trellis-context.js")"; has "trellis-context.js excludes plus-design-reviewer from the breadcrumb" "^1$"
LAST="$(grep -c 'plus-design-accuracy' "$W1/.opencode/lib/trellis-context.js")"; has "no v1.1 reviewer names left in trellis-context.js" "^0$"
# per-turn breadcrumb hygiene: [plus] lines <= 400 chars per block, no HTML comment in them, every required step has a line
bc_check() { python3 - "$1" <<'PY'
import re, sys
t = open(sys.argv[1], encoding="utf8").read(); bad = 0
for status, steps in (("planning", ("1.6", "1.7")), ("in_progress", ("2.4", "2.5")), ("planning-inline", ("1.6", "1.7")), ("in_progress-inline", ("2.4", "2.5"))):
    m = re.search(r"\[workflow-state:%s\]\n(.*?)\n\s*\[/workflow-state:%s\]" % (status, status), t, re.S)
    if not m and status.endswith("-inline"): continue
    plus = [l for l in m.group(1).split("\n") if l.startswith("[plus] ")]
    n = sum(len(l) for l in plus)
    print("%s: %d [plus] line(s), %d chars" % (status, len(plus), n))
    if not plus or n > 400: print("  TOO LONG or MISSING"); bad = 1
    if any("<!--" in l for l in plus): print("  HTML comment in breadcrumb"); bad = 1
    for s in steps:
        if s not in " ".join(plus): print("  step %s has no breadcrumb line" % s); bad = 1
sys.exit(bad)
PY
}
check "breadcrumb: [plus] lines <= 400 chars per block, no HTML comment, required steps present" 0 "^in_progress: 1 \[plus\] line" bc_check "$W1/.trellis/workflow.md"
show 4
cp "$W1/.trellis/workflow.md" "$WORK/wf.bad"; edit "$WORK/wf.bad" "[plus] After trellis-check:" "[plus] $(printf 'x%.0s' $(seq 1 120)) After trellis-check:" 2
check "breadcrumb check REJECTS an over-long [plus] line (reverse control)" 1 "TOO LONG" bc_check "$WORK/wf.bad"
cp "$W1/.trellis/workflow.md" "$WORK/wf.bad2"; edit "$WORK/wf.bad2" "2.5 \`gate.mjs ocr" "2.x \`gate.mjs ocr" 2
check "breadcrumb check REJECTS a required step without a breadcrumb line (reverse control)" 1 "step 2.5 has no breadcrumb" bc_check "$WORK/wf.bad2"
# v1.1 -> v2 upgrade (needs the v1.1 sources)
if [ -n "$V11_TOOL" ] && [ -f "$V11_TOOL/trellis-plus.mjs" ]; then
  W2="$WORK/a11"; fresh "$W2"; node "$V11_TOOL/trellis-plus.mjs" apply "$W2" --all >/dev/null 2>&1
  echo "local edit" >> "$W2/.opencode/skills/plus-align/SKILL.md"
  run node "$TOOL/trellis-plus.mjs" apply "$W2" --all;          exit_is "upgrade v1.1 -> v2 apply succeeds" 0
  [ ! -e "$W2/.opencode/agents/plus-design-accuracy.md" ] && [ ! -e "$W2/.opencode/agents/plus-req-coverage.md" ] && [ ! -e "$W2/.opencode/agents/plus-impact-analysis.md" ] && ok "upgrade removes the three v1.1 reviewers" || bad "upgrade removes the three v1.1 reviewers"
  [ ! -e "$W2/.opencode/skills/plus-planning-depth/SKILL.md" ] && [ ! -e "$W2/.trellis/plus/templates/alignment.md" ] && [ ! -e "$W2/.trellis/spec/guides/plus-design-review-rubric.md" ] && ok "upgrade removes planning-depth skill, alignment template, rubric" || bad "upgrade removes planning-depth skill, alignment template, rubric"
  [ -e "$W2/.opencode/skills/plus-align/SKILL.md" ] && has "an obsolete file edited locally is KEPT with a warning" "obsolete .*plus-align.* edited locally" || bad "locally edited obsolete file was deleted"
  LAST="$(grep -c 'plus-design-reviewer' "$W2/.opencode/lib/trellis-context.js")"; has "upgrade rewrites the v1.1 plugin pattern" "^1$"
  run node "$TOOL/trellis-plus.mjs" doctor "$W2";               exit_is "doctor passes after the upgrade" 0; has "doctor warns about v1.x config keys" "v1\.x key"
  grep -q "Plus Enhancements" "$W2/.trellis/workflow.md" && ! grep -q "Requirement alignment" "$W2/.trellis/workflow.md" && ok "upgrade replaces the v1.1 workflow blocks" || bad "upgrade replaces the v1.1 workflow blocks"
  rm -f "$W2/.opencode/skills/plus-align/SKILL.md"
else skip "v1.1 -> v2 upgrade (set V11_TOOL=<v1.1 trellis-plus dir>)"; fi
run node "$TOOL/trellis-plus.mjs" apply "$W1" --align-skill foo;  has "--align-skill is reported as gone" "--align-skill is gone"
run node "$TOOL/trellis-plus.mjs" revert "$W1" --purge
for p in ".trellis/workflow.md:o.workflow" ".trellis/scripts/task.py:o.task" ".opencode/lib/trellis-context.js:o.ctx" ".opencode/plugins/inject-subagent-context.js:o.inject" ".trellis/config.yaml:o.config" ".opencode/agents/trellis-implement.md:o.impl" ".opencode/agents/trellis-check.md:o.check"; do
  cmp -s "$W1/${p%%:*}" "$WORK/${p##*:}" && ok "revert restores ${p%%:*} byte-for-byte" || bad "revert restores ${p%%:*}"
done
( cd "$BASE" && find . -type f -not -name '*.pyc' | sort | xargs sha256sum ) > "$WORK/base.sum"
( cd "$W1" && find . -path ./.git -prune -o -type f -not -path './.trellis/plus/*' -not -name '*.pyc' -print | sort | xargs sha256sum ) > "$WORK/w1.sum"
diff -q <(grep -v "\./\.trellis/plus/\|\.git/" "$WORK/base.sum") "$WORK/w1.sum" >/dev/null && ok "revert --purge leaves the project byte-identical to BASE (outside .trellis/plus config/backup)" || { bad "revert --purge leaves the project identical to BASE"; diff <(grep -v "\./\.trellis/plus/\|\.git/" "$WORK/base.sum") "$WORK/w1.sum" | head -5; }
fi

############################################################################################################
if want B; then
echo "== B. tier S/M/L: storage, reasons, refusals, legacy"
mkproj "$WORK/b"; cd "$W"
T="$(newtask "$W" t1)"
meta_is() { python3 - "$1" "$2" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf8"))
assert d.get("meta", {}).get("plus_tier") == sys.argv[2], d.get("meta")
assert "status" in d and "title" in d, "other task.json keys lost"
print("meta.plus_tier =", d["meta"]["plus_tier"])
PY
}
meta_sugg() { python3 - "$1" <<'PY'
import json, sys
m = json.load(open(sys.argv[1], encoding="utf8")).get("meta", {})
print("tier=%s suggested=%s override=%s" % (m.get("plus_tier"), m.get("plus_tier_suggested"), m.get("plus_tier_override")))
PY
}
meta_sugg_after() { $G tier "$1" M --reason "human chose M" >/dev/null 2>&1; meta_sugg "$W/$1/task.json"; }
check "a new task has no tier" 0 "not set" $G tier "$T"
check "seed refuses without a tier" 1 "set the tier first" $G seed "$T"
check "align refuses without a tier" 1 "task has no tier" $G align "$T"
check "pre-start refuses without a tier" 1 "task has no tier" $G pre-start "$T"
check "tier S needs a reason" 2 "needs --reason" $G tier "$T" S
check "tier M needs a reason" 2 "needs --reason" $G tier "$T" M
check "a short reason is not enough" 2 "needs --reason" $G tier "$T" S --reason abc
check "an invalid tier is rejected" 2 "tier must be S, M or L" $G tier "$T" X
check "tier L needs no reason" 0 "tier L set" $G tier "$T" L
check "tier is stored in task.json meta.plus_tier, other keys kept" 0 "meta.plus_tier = L" meta_is "$W/$T/task.json" L
check "tier is shown" 0 "^tier: L" $G tier "$T"
check "tier S with a reason" 0 "tier S set" $G tier "$T" S --reason "docs only change"
run $G tier "$T"; has "the reason is shown" "tier: S — docs only change"
# legacy: v1.x markers
T2="$(newtask "$W" t2)"; echo "typo fix only" > "$W/$T2/.plus-lightweight"
check "a v1.1 .plus-lightweight marker counts as tier S (legacy)" 0 "tier: S \(legacy" $G tier "$T2"
T3="$(newtask "$W" t3)"; echo "x" > "$W/$T3/alignment.md"
check "a v1.1 alignment.md makes the task legacy L" 0 "tier: L \(legacy" $G tier "$T3"
T4="$(newtask "$W" t4)"; printf '# d\n\n## 3. Change Inventory\n| DES-1 | a |\n' > "$W/$T4/design.md"
check "v1.1 DES-n ids make the task legacy L" 0 "tier: L \(legacy" $G tier "$T4"
T5="$(newtask "$W" t5)"
check "gate lightweight is a deprecated alias of tier S" 0 "deprecated" $G lightweight "$T5" --reason "typo fix outside services"
check "...and really stores tier S" 0 "meta.plus_tier = S" meta_is "$W/$T5/task.json" S
# refusals depend on the working tree
echo "// edit" >> src/main/java/com/acme/OrderService.java
T6="$(newtask "$W" t6)"
check "tier S is kept while a Service/Controller is changed (a warning, no refusal: the human decides)" 0 "tier S set" $G tier "$T6" S --reason "human chose S"
has "...with a warning that names the suggested tier" "WARN  tier S is below the suggested M"
check "...the human's tier is what is stored, the suggestion sits next to it" 0 "tier=S suggested=M override=True" meta_sugg "$W/$T6/task.json"
check "tier M is accepted for 1 changed Service" 0 "tier M set" $G tier "$T6" M --reason "one service only"
check "...no suggestion is kept when the tier is not below it" 0 "tier=M suggested=None override=None" meta_sugg "$W/$T6/task.json"
check "tier L is always accepted" 0 "tier L set" $G tier "$T6" L
for n in A B C D; do printf 'package com.acme;\npublic class %sService { public int f() { return 1; } }\n' $n > src/main/java/com/acme/${n}Service.java; done
check "tier M is kept for more than 3 Service/Controller files (warning: suggested L)" 0 "tier M set" $G tier "$T6" M --reason "human chose M"
has "...the warning names the suggested tier and the size rule" "WARN  tier M is below the suggested L: 5 Service/Controller file\(s\) in 1 module\(s\)"
check "...stored as M with suggestion L" 0 "tier=M suggested=L override=True" meta_sugg "$W/$T6/task.json"
hasnt "...and nothing tells the AI to use another tier" "Use L|Use M|refused"
git checkout -q -- . ; git clean -fdq src; mkdir -p mod-a/src/main/java/x mod-b/src/main/java/x; echo "<project/>" > mod-a/pom.xml; echo "<project/>" > mod-b/pom.xml
printf 'package x;\npublic class AService { public int f() { return 1; } }\n' > mod-a/src/main/java/x/AService.java
printf 'package x;\npublic class BService { public int f() { return 1; } }\n' > mod-b/src/main/java/x/BService.java
check "tier M is kept when the change spans 2 Maven modules (warning)" 0 "suggested L: 2 Service/Controller file\(s\) in 2 module\(s\)" $G tier "$T6" M --reason "two modules, human chose M"
rm -rf mod-a mod-b
# reverse controls
echo "// edit" >> src/main/java/com/acme/OrderService.java
reverse "the human's tier S is kept, not refused" 1 '  writeTier(taskDir, t, reason, below ? suggested : null)' '  if (below) return 1; writeTier(taskDir, t, reason, below ? suggested : null)' chk 0 "tier S set" $G tier "$T6" S --reason "human chose S"
git checkout -q -- .
for n in A B C D; do printf 'package com.acme;\npublic class %sService { public int f() { return 1; } }\n' $n > src/main/java/com/acme/${n}Service.java; done
reverse "the human's tier M is kept above the suggested size" 1 '  writeTier(taskDir, t, reason, below ? suggested : null)' '  if (below) return 1; writeTier(taskDir, t, reason, below ? suggested : null)' chk 0 "tier M set" $G tier "$T6" M --reason "human chose M"
reverse "the suggestion is recorded next to the tier" 1 'below ? suggested : null)
  console.log(' 'null)
  console.log(' chk 0 "suggested=L override=True" meta_sugg_after "$T6"
git clean -fdq src
reverse "reason required for S/M" 1 'if (t !== "L" && reason.length < 6) fail2(' 'if (false) fail2(' chk 2 "needs --reason" $G tier "$T" S
reverse "seed needs a tier" 1 'if (ti.unset) { rep.error("set the tier first' 'if (false) { rep.error("set the tier first' chk 1 "set the tier first" $G seed "$(newtask "$W" t7)"
reverse "unset tier is an error (needTier)" 1 'if (!ti.unset) return false' 'return false' chk 1 "task has no tier" $G align "$(newtask "$W" t8)"
reverse "legacy lightweight marker counts as S" 1 'if (existsSync(join(taskDir, ".plus-lightweight")))' 'if (false)' chk 0 "tier: S \(legacy" $G tier "$T2"
fi

############################################################################################################
if want C; then
echo "== C. seed per tier"
mkproj "$WORK/c"; cd "$W"
TS="$(newtask "$W" s1)"; $G tier "$TS" S --reason "docs only change" >/dev/null
check "seed S: prd.md is created from the plus template" 0 "replaced the untouched Trellis prd.md skeleton" $G seed "$TS"
[ ! -e "$W/$TS/design.md" ] && [ ! -e "$W/$TS/implement.md" ] && ok "seed S: no design.md / implement.md" || bad "seed S: no design.md / implement.md"
LAST="$(head -c 300 "$W/$TS/prd.md")"; has "seed replaces the untouched Trellis prd.md skeleton (TBD) with the plus structure" "对齐状态：未对齐"
TM="$(newtask "$W" m1)"; $G tier "$TM" M --reason "single service change" >/dev/null; run $G seed "$TM"
[ -e "$W/$TM/design.md" ] && [ -e "$W/$TM/implement.md" ] && [ ! -e "$W/$TM/research/code-map.md" ] && ok "seed M: prd + design + implement, no code-map" || bad "seed M: prd + design + implement, no code-map"
TL="$(newtask "$W" l1)"; $G tier "$TL" L >/dev/null; run $G seed "$TL"
[ -e "$W/$TL/design.md" ] && [ -e "$W/$TL/implement.md" ] && [ -e "$W/$TL/research/code-map.md" ] && [ -d "$W/$TL/reviews" ] && ok "seed L: + research/code-map.md and reviews/" || bad "seed L: + research/code-map.md and reviews/"
run $G seed "$TL"; has "seed keeps existing files" "design.md exists — kept"
LAST="$(grep -c 'plus-testing-guide' "$W/$TL/implement.jsonl" "$W/$TL/check.jsonl" | tr '\n' ' ')"; has "seed registers the testing guide once per manifest (M/L), also after a second seed" "implement.jsonl:1 .*check.jsonl:1"
LAST="$(grep -c 'plus-testing-guide' "$W/$TS/implement.jsonl" | tr '\n' ' ')"; has "seed S does not register the testing guide" "^0"
for f in design implement; do LAST="$(grep -c '【填写' "$W/$TL/$f.md")"; [ "$LAST" -gt 0 ] && ok "template $f.md carries fill-in slots (so an unfilled draft fails the gate)" || bad "template $f.md carries fill-in slots"; done
# a prd.md the user already wrote is never overwritten
TE="$(newtask "$W" e1)"; $G tier "$TE" S --reason "docs only change" >/dev/null; printf '# mine\n\n## Requirements\n- do the thing\n' > "$W/$TE/prd.md"
check "seed keeps a user-written prd.md and warns that the plus structure is missing" 0 "without the plus structure" $G seed "$TE"
LAST="$(cat "$W/$TE/prd.md")"; has "...and did not touch it" "^# mine"
# templates must not trip the gate by their own instruction text (v1.1 E07 lesson)
for f in prd design implement code-map; do
  LAST="$(sed 's/【填写[^】]*】//g' "$TOOL/assets/plus/templates/$f.md" | python3 -c 'import re,sys; t=re.sub(r"<!--.*?-->","",sys.stdin.read(),flags=re.S); print("HIT" if re.search(r"\bTBD\b|\bTODO\b|\bXXX\b|待补充|待定|\{\{[^}]*\}\}",t) else "CLEAN")')"; has "template $f.md: instruction text contains no placeholder keyword" "^CLEAN$"
done
seeded_prd_ok() { local t; t="$(newtask "$W" "sk$RANDOM")"; $G tier "$t" S --reason "docs only change" >/dev/null; $G seed "$t" >/dev/null 2>&1; grep -q "^对齐状态：未对齐" "$W/$t/prd.md"; }
jsonl_once() { local t; t="$(newtask "$W" "jl$RANDOM")"; $G tier "$t" L >/dev/null; $G seed "$t" >/dev/null 2>&1; $G seed "$t" >/dev/null 2>&1; [ "$(grep -c plus-testing-guide "$W/$t/implement.jsonl")" = "1" ]; }
s_only_prd() { local t; t="$(newtask "$W" "so$RANDOM")"; $G tier "$t" S --reason "docs only change" >/dev/null; $G seed "$t" >/dev/null 2>&1; [ -e "$W/$t/prd.md" ] && [ ! -e "$W/$t/design.md" ]; }
chk 0 - seeded_prd_ok && chk 0 - jsonl_once && chk 0 - s_only_prd && ok "seed helpers pass on the intact gate" || bad "seed helpers pass on the intact gate"
reverse "skeleton replacement" 1 'if (cur !== null && PRD_SKELETON_RE.test(cur) &&' 'if (false &&' chk 0 - seeded_prd_ok
reverse "jsonl registration is deduplicated" 1 'if (readJsonl(p).some((e) => e.file === guide[0])) continue' '' chk 0 - jsonl_once
reverse "S tier gets only prd.md" 1 'if (ti.tier !== "S" && !prdOnly) { put("design.md", "design.md"); put("implement.md", "implement.md") }' 'if (!prdOnly) { put("design.md", "design.md"); put("implement.md", "implement.md") }' chk 0 - s_only_prd
fi

############################################################################################################
if want D; then
echo "== D. align: the four checks on prd.md"
FXO="$HERE/fixtures/ocr"; export FAKE_OCR_LOG="$WORK/ocr-d.log"
mkproj "$WORK/d"; cd "$W"
T="$(mkplan al L)"
check "valid prd (shipped sample) passes" 0 "3 requirement\(s\), 3 decision\(s\), status 已对齐" $G align "$T"
P="$W/$T/prd.md"; goodprd() { cp "$SAMPLE/prd.md" "$P"; }
# 1 status line
edit "$P" "对齐状态：已对齐" "对齐状态：未对齐"
check "未对齐 fails" 1 "对齐状态 is 未对齐" $G align "$T"
reverse "status check" 1 'else if (status !== "已对齐") soft(' 'else if (false) soft(' chk 1 "对齐状态 is 未对齐" $G align "$T"
goodprd; edit "$P" "对齐状态：已对齐" "（状态行被删）"
check "missing status line fails" 1 "missing the line .对齐状态" $G align "$T"
goodprd; edit "$P" "对齐状态：已对齐" "<!-- 对齐状态：已对齐 -->"
check "a status line inside an HTML comment does not count" 1 "missing the line .对齐状态" $G align "$T"
# 2 open questions
goodprd; edit "$P" $'## 5 待确认问题\n\n无' $'## 5 待确认问题\n\n- 并发下是否需要分布式锁？'
check "open question fails" 1 "待确认问题 is not empty \(1 item" $G align "$T"
reverse "open-question check" 1 'if (!NONE_RE.test(body)) soft(' 'if (false) soft(' chk 1 "待确认问题 is not empty" $G align "$T"
goodprd; edit "$P" $'## 5 待确认问题\n\n无' $'## 5 待确认问题\n\nNone.'
check "'None.' counts as empty" 0 "PASS" $G align "$T"
goodprd; python3 - "$P" <<'PY'
import re, sys
s = open(sys.argv[1], encoding="utf8").read(); s = s[:s.index("## 5 待确认问题")]; open(sys.argv[1], "w", encoding="utf8").write(s)
PY
check "missing 待确认问题 section fails" 1 'missing section "待确认问题"' $G align "$T"
# 3 decision log (M/L only)
goodprd; python3 - "$P" <<'PY'
import sys
f = sys.argv[1]; s = open(f, encoding="utf8").read()
s = "\n".join(l for l in s.split("\n") if not l.startswith("| D")); open(f, "w", encoding="utf8").write(s)
PY
check "L: empty decision log fails" 1 "决策记录 has no D<n> row" $G align "$T"
reverse "decision-log check (M/L)" 1 'else if (decs.length === 0) {' 'else if (false) {' chk 1 "决策记录 has no D<n> row" $G align "$T"
TSx="$(newtask "$W" als)"; $G tier "$TSx" S --reason "docs only change" >/dev/null; cp "$P" "$W/$TSx/prd.md"
check "S: the same prd without decisions passes" 0 "PASS" $G align "$TSx"
# a skipped clarification (e.g. /grill-me not installed): ONE line `无：<原因>` replaces the D<n> rows
nodec() { goodprd; python3 - "$P" "$1" <<'PY'
import re, sys
f = sys.argv[1]; s = open(f, encoding="utf8").read()
s = "\n".join(l for l in s.split("\n") if not l.startswith("| D"))
s = re.sub(r"(^##[^\n]*决策记录[^\n]*\n)", lambda m: m.group(1) + "\n" + sys.argv[2] + "\n", s, count=1, flags=re.M)
open(f, "w", encoding="utf8").write(s)
PY
}
nodec "- 无：未安装 grill-me，需求已在对话中确认"
check "L: a skipped clarification (one line 无：<原因>) is accepted, and says so" 0 "clarification skipped — 未安装 grill-me" $G align "$T"
reverse "skipped clarification is accepted" 1 'const skip = stripComments(decSec.body).match(SKIP_CLARIFY_RE)' 'const skip = null' chk 0 "clarification skipped" $G align "$T"
nodec "- 无：略"; check "L: a skip line without a real reason (< 6 chars) still fails" 1 "决策记录 has no D<n> row" $G align "$T"
nodec "- 备注：未澄清，直接开始"; check "L: any other free text is not a skip line" 1 "决策记录 has no D<n> row" $G align "$T"
goodprd
reverse "S tier is exempt from the decision log" 1 'if (ti.tier !== "S") {
    if (!decSec)' 'if (true) {
    if (!decSec)' chk 0 "PASS" $G align "$TSx"
# 4 numbered requirements
goodprd; edit "$P" "| R2 | 重复提交对外返回" "| 第二条 | 重复提交对外返回"
check "requirement without R<n> fails" 1 "item without a number R<n>" $G align "$T"
reverse "requirement numbering check" 1 'if (!m) { soft(`prd.md 需求: item without a number' 'if (false) { soft(`prd.md 需求: item without a number' chk 1 "item without a number" $G align "$T"
goodprd; edit "$P" "| R3 | 入参为空" "| R2 | 入参为空"
check "duplicate R<n> fails" 1 "duplicate R2" $G align "$T"
reverse "duplicate id check" 1 'if (reqIds.includes(m[0])) soft(' 'if (false) soft(' chk 1 "duplicate R2" $G align "$T"
goodprd; python3 - "$P" <<'PY'
import sys
f = sys.argv[1]; s = open(f, encoding="utf8").read(); a = s.index("## 2 需求与验收"); b = s.index("## 3 非目标")
open(f, "w", encoding="utf8").write(s[:a] + "## 2 需求与验收\n\n- R1 重复订单号只创建一次\n- R2 重复提交返回 409\n- R3 空入参行为不变\n\n" + s[b:])
PY
check "requirements written as a list are fine" 0 "3 requirement\(s\)" $G align "$T"
goodprd; python3 - "$P" <<'PY'
import sys
f = sys.argv[1]; s = open(f, encoding="utf8").read(); a = s.index("## 2 需求与验收"); b = s.index("## 3 非目标")
open(f, "w", encoding="utf8").write(s[:a] + "## 2 需求与验收\n\n说明文字\n\n" + s[b:])
PY
check "no requirement at all fails" 1 "no requirement R<n> found" $G align "$T"
# requirements grouped by function: ### headings, one table each
goodprd; check "grouped sample: 3 requirements in 2 function groups, no warning" 0 "3 requirement\(s\), 3 decision\(s\), status 已对齐, 2 function group\(s\)" $G align "$T"
LAST="$($G align "$T" 2>&1)"; hasnt "...and no grouping warning" "not grouped by function|has no requirement"
reverse "every table of the requirement section counts (multi-table)" 1 'for (const t of tablesOf(body)) for (const row of t) items.push(' 'for (const row of parseTable(body)) items.push(' chk 0 "3 requirement\(s\)" $G align "$T"
goodprd; python3 - "$P" <<'PY2'
import sys
f = sys.argv[1]; s = open(f, encoding="utf8").read(); a = s.index("## 2 需求与验收"); b = s.index("## 3 非目标")
open(f, "w", encoding="utf8").write(s[:a] + "## 2 需求与验收\n\n| 编号 | 需求 | 验收 |\n| --- | --- | --- |\n| R1 | a | x |\n| R2 | b | y |\n| R3 | c | z |\n\n" + s[b:])
PY2
check "one flat table (no ### headings) passes but warns to group by function" 0 "WARN  prd.md 需求: not grouped by function" $G align "$T"
reverse "grouping hint" 1 'if (reqIds.length && groups.length === 0) rep.warn(' 'if (false) rep.warn(' chk 0 "not grouped by function" $G align "$T"
goodprd; edit "$P" $'### 2.2 入参校验兼容\n\n| 编号 | 需求 | 验收标准（在什么条件下应看到什么结果） |\n| --- | --- | --- |\n| R3 | 入参为空的行为保持不变 | 传入 null 仍抛出 IllegalArgumentException，接口返回 400 |' $'### 2.2 入参校验兼容\n\n（待写）\n\n### 2.3 空小节后面还有内容\n\n| 编号 | 需求 | 验收 |\n| --- | --- | --- |\n| R3 | 入参为空的行为保持不变 | 传入 null 仍抛出异常 |'
check "a ### group without any requirement only warns" 0 'WARN  prd.md 需求: group "2.2 入参校验兼容" has no requirement R<n>' $G align "$T"
reverse "empty group warning" 1 'for (const g of groups) if (!g.items.some(' 'for (const g of []) if (!g.items.some(' chk 0 'group "2.2 入参校验兼容" has no requirement' $G align "$T"
goodprd; edit "$P" "| R3 | 入参为空的行为保持不变" "| R1 | 入参为空的行为保持不变"
check "the same R<n> in two function groups is still a duplicate" 1 "duplicate R1" $G align "$T"
# v2.2: dotted ids (R1.1) are whole ids; nested list lines are not requirements
goodprd; edit "$P" "| R1 | 创建订单时" "| R1.1 | 创建订单时"; edit "$P" "| R2 | 重复提交对外" "| R1.2 | 重复提交对外"; edit "$P" "| R3 | 入参为空" "| R2.1 | 入参为空"
check "dotted ids R1.1 / R1.2 / R2.1 are 3 distinct requirements (no duplicate R1)" 0 "3 requirement\(s\)" $G align "$T"
reverse "dotted requirement ids" 1 'const R_HEAD_RE = /^R\d+(?:\.\d+)*\b/' 'const R_HEAD_RE = /^R\d+\b/' chk 0 "3 requirement\(s\)" $G align "$T"
goodprd; python3 - "$P" <<'PY4'
import sys
f = sys.argv[1]; s = open(f, encoding="utf8").read()
a = s.index("## 2 需求与验收"); b = s.index("## 3 非目标")
open(f, "w", encoding="utf8").write(s[:a] + "## 2 需求与验收\n\n- R1 创建订单时订单号已存在则拒绝\n  - 验收：第二次创建仍只有 1 条\n- R2 重复提交返回 409\n  - 验收：状态码 409\n- R3 入参为空行为不变\n    - 验收：仍抛 IllegalArgumentException\n\n" + s[b:])
PY4
check "a list with nested acceptance lines: only the R lines are requirements" 0 "3 requirement\(s\)" $G align "$T"
reverse "nested list lines are not requirements" 1 'm[1].replace(/\t/g, "  ").length >= 2 &&' 'false &&' chk 0 "3 requirement\(s\)" $G align "$T"
goodprd
goodprd; edit "$P" "### 2.2 入参校验兼容" "### 2.2 【填写：功能或需求模块名】"
check "an unfilled group heading from the template is a placeholder error" 1 "prd.md:[0-9]+ unresolved placeholder: ### 2.2" $G align "$T"
bg_all() { local t; t="$(newtask "$W" "bga$RANDOM")"; cp "$SAMPLE/prd.md" "$W/$t/prd.md"; FAKE_OCR_FINDINGS_FILE="$FXO/findings-empty.json" $G ocr --task "$t" --run >/dev/null 2>&1
  grep -q 'R1 | 创建订单时' "$W/$t/reviews/ocr-background.md" && grep -q 'R3 | 入参为空' "$W/$t/reviews/ocr-background.md" && ! grep -q '^编号 | 需求' "$W/$t/reviews/ocr-background.md"; }
chk 0 - bg_all && ok "ocr background lists the requirements of ALL groups (R1, R3) and takes no table header for a requirement" || bad "ocr background lists the requirements of ALL groups"
reverse "background reads every requirement table" 1 'for (const t of tablesOf(body)) for (const row of t) items.push(' 'for (const row of parseTable(body)) items.push(' chk 0 - bg_all
# placeholders / size
goodprd; edit "$P" "- 目标：同一订单号只能成功创建一次" "- 目标：【填写：目标】"
check "an unresolved placeholder fails" 1 "prd.md:[0-9]+ unresolved placeholder" $G align "$T"
reverse "placeholder check" 1 'if (!PLACEHOLDER_RE.test(line)) return' 'return' chk 1 "unresolved placeholder" $G align "$T"
goodprd; python3 -c "print('<!-- ' + 'x' * 11000 + ' -->')" >> "$P"
check "prd.md over 10 KB only warns (size is a hint, never blocks)" 0 "WARN  prd.md is [0-9]+ bytes \(> 10240\)" $G align "$T"
reverse "prd size hint" 1 'if (bytesOf(raw) > cfg.limits.prd) rep.warn(' 'if (false) rep.warn(' chk 0 "WARN  prd.md is" $G align "$T"
# warnings only
goodprd; edit "$P" "| D3 | 入参为空是否一并调整 | 不调整，保持现状 | 代码 src/main/java/com/acme/OrderService.java:8 | R3 |" "| D3 | 入参为空是否一并调整 | 不调整，保持现状 |  | R9 |"
check "a decision without source / citing an unknown R only warns" 0 "WARN  prd.md D3: needs both|WARN  prd.md D3: 影响 cites R9" $G align "$T"
# legacy: v1.1 task = warnings only
goodprd; TL="$(newtask "$W" allegacy)"; echo "x" > "$W/$TL/alignment.md"; printf '# old\n\n## Requirements\n- REQ-1 old format\n' > "$W/$TL/prd.md"
check "legacy (v1.1) task: format findings are warnings only" 0 "legacy task: " $G align "$TL"
reverse "legacy leniency" 2 'const soft = (m) => (ti.legacy ? rep.warn(`legacy task: ${m}`) : rep.error(m))' 'const soft = (m) => rep.error(m)' chk 0 "legacy task: " $G align "$TL"
goodprd; check "restored: valid prd passes again" 0 "PASS" $G align "$T"
fi

############################################################################################################
if want E; then
echo "== E. lint-plan: truth findings are errors, style findings are warnings"
mkproj "$WORK/e"; cd "$W"
T="$(mkplan lp L)"; D="$W/$T/design.md"; I="$W/$T/implement.md"; M="$W/$T/research/code-map.md"
good() { fill "$T" L; }
check "valid plan (shipped sample + fixtures) passes" 0 "3 requirement\(s\); 2 Service/Controller class\(es\) need tests; 7 test-matrix row" $G lint-plan "$T"
# unfilled templates
TU="$(newtask "$W" lpu)"; $G tier "$TU" L >/dev/null; $G seed "$TU" >/dev/null
check "unfilled templates fail (placeholders, capped list)" 1 "unresolved placeholder.*\n?" $G lint-plan "$TU"; has "...the list is capped (no 45-line wall)" "more unresolved placeholder\(s\)"
# anchors
editall "$D" "OrderService.java:7#create" "OrderService.java:30#create"
check "anchor with a line out of range fails" 1 "anchor .*OrderService.java:30#create — line out of range" $G lint-plan "$T"
reverse "anchor line range" 1 'if (a < 1 || b > lines.length || a > b) {' 'if (false) {' chk 1 "line out of range" $G lint-plan "$T"
good; editall "$D" "OrderController.java:6#post" "OrderController.java:6#placeOrderV2"
check "anchor with a hallucinated symbol fails" 1 'symbol "placeOrderV2" not found within' $G lint-plan "$T"
reverse "anchor symbol" 1 'if (!slice.includes(bare))' 'if (false)' chk 1 "not found within" $G lint-plan "$T"
good; editall "$D" "src/main/java/com/acme/OrderService.java:7#create" "src/main/java/com/acme/Missing.java:7#create"
check "anchor on a missing file fails" 1 "Missing.java:7#create — file does not exist" $G lint-plan "$T"
reverse "anchor file existence" 1 'if (cands.length === 0) { rep.error(`${name}: anchor' 'if (false) { rep.error(`${name}: anchor' chk 1 "file does not exist" $G lint-plan "$T"
# short paths: the full path is NOT required, the file is looked up in the repo
good; editall "$D" "src/main/java/com/acme/OrderService.java:7#create" "OrderService.java:7#create"
check "a bare file name in an anchor resolves (no full path needed)" 0 "PASS" $G lint-plan "$T"
good; editall "$D" "src/main/java/com/acme/OrderService.java:7#create" "acme/OrderService.java:7#create"
check "a partial path (suffix) in an anchor resolves" 0 "PASS" $G lint-plan "$T"
good; editall "$D" "src/main/java/com/acme/OrderService.java:7#create" "OrderService.java:30#create"
check "a short path is still verified: line out of range fails" 1 "OrderService.java:30#create — line out of range" $G lint-plan "$T"
good; editall "$D" "src/main/java/com/acme/OrderService.java:7#create" "OrderService.java:7#hallucinated"
check "a short path is still verified: unknown symbol fails" 1 'symbol "hallucinated" not found within' $G lint-plan "$T"
good; editall "$D" "src/main/java/com/acme/OrderService.java:7#create" "OrderService.java:7#create"
reverse "short path lookup" 1 'return fileIndex().filter((x) => x === f || x.endsWith("/" + f))' 'return []' chk 0 "PASS" $G lint-plan "$T"
mkdir -p "$W/other/src/main/java/com/acme" && printf 'package com.acme;\npublic class OrderService { public int create() { return 2; } }\n' > "$W/other/src/main/java/com/acme/OrderService.java"
check "a name shared by two files warns (write a longer path) but is verified against the candidates" 0 "WARN  design.md: anchor OrderService.java matches 2 files" $G lint-plan "$T"
rm -rf "$W/other"; good
good; editall "$M" "OrderService.java:9#insert" "OrderService.java:99#insert"
check "anchors in research/code-map.md are verified too" 1 "research/code-map.md: anchor .*:99#insert — line out of range" $G lint-plan "$T"
good; editall "$I" "OrderService.java\`" "OrderService.java:4#nothing\`"
good
# required sections
dropsection "$D" "## 6 异常与边界"
check "missing required design section fails" 1 'design.md missing section "## 6 异常与边界"' $G lint-plan "$T"
reverse "required design sections" 1 'if (!s) { soft(`design.md missing section' 'if (false) { soft(`design.md missing section' chk 1 'missing section "## 6' $G lint-plan "$T"
good; python3 - "$D" <<'PY'
import sys
f = sys.argv[1]; s = open(f, encoding="utf8").read(); a = s.index("## 11 开放问题"); open(f, "w", encoding="utf8").write(s[:a] + "## 11 开放问题\n\n")
PY
check "an empty design section fails (write 无 / 省略：原因)" 1 'section "11 开放问题" is empty' $G lint-plan "$T"
reverse "empty section check" 1 'if (s.body.replace(/\s+/g, " ").trim().length === 0) soft(`design.md section' 'if (false) soft(`design.md section' chk 1 "is empty" $G lint-plan "$T"
# 4 数据库变更: one chapter with ALL database changes (or "无变更：原因")
good; check "the shipped sample (数据库变更 = 无变更：原因) passes" 0 "PASS" $G lint-plan "$T"
dropsection "$D" "## 4 数据库变更"
check "L: missing 数据库变更 chapter fails" 1 'design.md missing section "## 4 数据库变更"' $G lint-plan "$T"
reverse "数据库变更 is a required chapter" 1 '["数据库变更", "4 数据库变更"], ' '' chk 1 'missing section "## 4 数据库变更"' $G lint-plan "$T"
good; python3 - "$D" <<'PY2'
import sys
f = sys.argv[1]; s = open(f, encoding="utf8").read(); a = s.index("## 4 数据库变更"); b = s.index("## 5 详细设计"); open(f, "w", encoding="utf8").write(s[:a] + "## 4 数据库变更\n\n" + s[b:])
PY2
check "an empty 数据库变更 chapter fails (write 无变更：原因)" 1 'section "4 数据库变更" is empty' $G lint-plan "$T"
good; python3 - "$D" <<'PY2'
import sys
f = sys.argv[1]; s = open(f, encoding="utf8").read(); a = s.index("## 4 数据库变更"); b = s.index("## 5 详细设计")
open(f, "w", encoding="utf8").write(s[:a] + "## 4 数据库变更\n\n| 对象 | 变更类型 | 变更内容 | 兼容与回滚 | 对应R |\n| --- | --- | --- | --- | --- |\n| orders | 加字段 | ADD COLUMN dedup_key VARCHAR(64) NULL COMMENT '去重键' | 存量为空；回滚 DROP COLUMN | R1 |\n\n" + s[b:])
PY2
check "a real database change table passes" 0 "PASS" $G lint-plan "$T"
good; python3 - "$D" <<'PY2'
import sys
f = sys.argv[1]; s = open(f, encoding="utf8").read(); a = s.index("## 4 数据库变更"); b = s.index("## 5 详细设计")
open(f, "w", encoding="utf8").write(s[:a] + "## 4 数据库变更\n\n| 对象 | 变更类型 | 变更内容 | 兼容与回滚 | 对应R |\n| --- | --- | --- | --- | --- |\n| 【填写：表名】 | 加字段 | x | y | R1 |\n\n" + s[b:])
PY2
check "an unfilled template row in 数据库变更 is a placeholder error" 1 "design.md:[0-9]+ unresolved placeholder" $G lint-plan "$T"
good; python3 - "$D" <<'PY2'
import sys
f = sys.argv[1]; s = open(f, encoding="utf8").read(); a = s.index("关键逻辑（伪代码）：\n\n```\n") + len("关键逻辑（伪代码）：\n\n```\n")
open(f, "w", encoding="utf8").write(s[:a] + "【填写：入口方法()】  // 谁调用\n" + s[a:])
PY2
check "an unfilled slot inside the pseudo-code block is a placeholder error" 1 "design.md:[0-9]+ unresolved placeholder: 【填写：入口方法" $G lint-plan "$T"
good
TMd="$(mkplan lpmd M)"; dropsection "$W/$TMd/design.md" "## 4 数据库变更"
check "M: 数据库变更 is required too" 1 'design.md missing section "## 4 数据库变更"' $G lint-plan "$TMd"
LAST="$(sed -n '/^## 5 详细设计/,/^## 6 /p' "$SAMPLE/design.md")"; hasnt "sample: 详细设计 has neither 主流程 nor 数据结构 (moved / removed)" "主流程|数据结构"; has "sample: 关键逻辑 is pseudo-code in a code block" '^```'
LAST="$(sed -n '/^## 5 详细设计/,/^## 6 /p' "$TOOL/assets/plus/templates/design.md")"; hasnt "template: 详细设计 has neither 主流程 nor 数据结构" "主流程|数据结构"; has "template: 关键逻辑 pseudo-code tree" "├──"; has "template: 字段与口径 limited to changed fields" "只写本次新增或修改的字段"
good; dropsection "$D" "## 2 术语与约定"; dropsection "$D" "## 8 非功能"
check "L: sections 2 and 8 are required" 1 'missing section "## 2 术语与约定"' $G lint-plan "$T"
TM="$(mkplan lpm M)"; DM="$W/$TM/design.md"; dropsection "$DM" "## 2 术语与约定"; dropsection "$DM" "## 8 非功能"
check "M: sections 2 and 8 may be omitted" 0 "tier M" $G lint-plan "$TM"
reverse "M may omit sections 2/8" 1 'const need = ti.tier === "L" ? [...DESIGN_ALWAYS, ...DESIGN_L_ONLY] : DESIGN_ALWAYS' 'const need = [...DESIGN_ALWAYS, ...DESIGN_L_ONLY]' chk 0 "tier M" $G lint-plan "$TM"
good; rm -f "$M"
check "L: research/code-map.md is required" 1 "research/code-map.md missing" $G lint-plan "$T"
check "M: no code-map needed" 0 "PASS" $G lint-plan "$TM"
good; rm -f "$D"
check "design.md missing fails" 1 "design.md missing" $G lint-plan "$T"
good
# requirement coverage (v2.2: there is no 模块拆分 chapter; coverage = 覆盖矩阵)
LAST="$(cat "$D")"; hasnt "the sample has no 模块拆分 chapter" "模块拆分"
LAST="$(cat "$TOOL/assets/plus/templates/design.md")"; hasnt "the template has no 模块拆分 chapter" "模块拆分"
dropline "$D" "| R3 | OrderService | OrderServiceTest#create_null_throws |"
check "a requirement missing from the coverage matrix fails" 1 "R3 is missing from design.md 覆盖矩阵" $G lint-plan "$T"
reverse "coverage matrix" 1 'else for (const q of leafIds(reqIds)) if (!covCited.has(q)) soft(' 'else for (const q of leafIds(reqIds)) if (false) soft(' chk 1 "R3 is missing from design.md 覆盖矩阵" $G lint-plan "$T"
good; editall "$D" "| R3 | OrderService | OrderServiceTest#create_null_throws |" "| R3, R7 | OrderService | OrderServiceTest#create_null_throws |"
check "an unknown R in the coverage matrix fails" 1 "cites R7, which prd.md does not define" $G lint-plan "$T"
reverse "unknown R reference" 1 'if (reqIds.length && !knownId(r, reqIds)) rep.error(`${name} cites' 'if (false) rep.error(`${name} cites' chk 1 "cites R7" $G lint-plan "$T"
good
# dotted ids in the plan: citing the group R1 covers R1.1 and R1.2
good; edit "$W/$T/prd.md" "| R1 | 创建订单时，订单号已存在则拒绝创建 |" "| R1.1 | 创建订单时，订单号已存在则拒绝创建 |"
edit "$W/$T/prd.md" $'\n\n### 2.2 入参校验兼容' $'\n| R1.2 | 附加需求 | 附加验收 |\n\n### 2.2 入参校验兼容'
check "citing a group (R1) in the plan covers its children R1.1 / R1.2" 0 "PASS" $G lint-plan "$T"
reverse "group citation covers children" 1 'for (const o of ids) if (o.startsWith(c + ".")) out.add(o)' '' chk 0 "PASS" $G lint-plan "$T"
editall "$D" "| R1 | OrderService |" "| R1.1 | OrderService |"
check "a child (R1.2) missing from the coverage matrix fails" 1 "R1.2 is missing from design.md 覆盖矩阵" $G lint-plan "$T"
good
# impact analysis
editall "$D" '"OrderService.create"` → 1' '"OrderService.create"` → 7'
check "7 references without 高风险 fails" 1 'has 7 references \(>= 5\) — mark it 高风险' $G lint-plan "$T"
reverse "high-risk rule" 1 'hits >= cfg.planning.highRiskRefs &&' 'false &&' chk 1 "has 7 references" $G lint-plan "$T"
editall "$D" "| 唯一调用方 OrderController#post，同步修改 |" "| 高风险：唯一调用方 OrderController#post，兼容靠 R3 用例回归 |"
check "...marked 高风险 passes" 0 "PASS" $G lint-plan "$T"
good; editall "$D" "| 唯一调用方 OrderController#post，同步修改 |" "|  |"
check "an impact row without 处置 fails" 1 'OrderService#create" has no 处置' $G lint-plan "$T"
reverse "impact disposition" 1 'if (!disp.trim()) {' 'if (false) {' chk 1 "has no 处置" $G lint-plan "$T"
good; editall "$D" '`git grep -n "OrderService.create"` → 1' '见代码'
check "an impact row without a number only warns" 0 'WARN  design.md 影响分析: "OrderService#create" — write the references as' $G lint-plan "$T"
good
# implement.md: files, tests
editall "$I" 'src/main/java/com/acme/OrderController.java`' 'src/main/java/com/acme/Ghost.java`'
check "a path that does not exist fails" 1 'Ghost.java` does not exist' $G lint-plan "$T"
reverse "implement path existence" 1 'if (cands.length === 0 && !isNew) rep.error(' 'if (false) rep.error(' chk 1 "does not exist" $G lint-plan "$T"
editall "$I" "改什么：post 捕获" "改什么：新增 post 捕获"
check "...the same path in a step marked 新增 passes" 0 "PASS" $G lint-plan "$T"
good; dropline "$I" "| R2 | OrderControllerTest"
check "a Controller without any matrix row fails" 1 "no cases for OrderController \(Service/Controller\)" $G lint-plan "$T"
reverse "matrix class rows" 1 'if (rows.length === 0) { rep.error(`implement.md 测试矩阵 has no cases for' 'if (false) { rep.error(`implement.md 测试矩阵 has no cases for' chk 1 "no cases for OrderController" $G lint-plan "$T"
good; dropline "$I" "| R1 | OrderServiceTest | create_firstOrderNo_inserts"
check "a Service without a 边界 case fails" 1 "OrderService has no 边界 case" $G lint-plan "$T"
reverse "matrix case types" 1 'if (!rows.some((r) => re.test(col(r, ["类型", "type"]))))' 'if (false)' chk 1 "has no 边界 case" $G lint-plan "$T"
good; dropline "$I" "| R2 | OrderControllerTest"; editall "$I" $'## 3 测试豁免\n\n无' $'## 3 测试豁免\n\n- src/main/java/com/acme/OrderController.java: thin controller covered by the contract suite'
check "an exempted Controller needs no rows (and is flagged for sign-off)" 0 "WARN  EXEMPT src/main/java/com/acme/OrderController.java" $G lint-plan "$T"
reverse "test exemption" 1 'if (!isSvcCtl(f) || exempt.has(f) || exempt.has(written)) continue' 'if (!isSvcCtl(f)) continue' chk 0 "WARN  EXEMPT" $G lint-plan "$T"
good; editall "$I" "| R3 | OrderServiceTest | create_null_throws" "| R8 | OrderServiceTest | create_null_throws"
check "an unknown R in the test matrix fails" 1 "implement.md 测试矩阵 cites R8" $G lint-plan "$T"
good
# size limits
python3 -c "print('y' * 31000)" >> "$D"
check "design.md over the L hint only warns (size never blocks)" 0 "WARN  design.md is [0-9]+ bytes \(> 30720\)" $G lint-plan "$T"
reverse "size hints" 1 'if (b > max) rep.warn(' 'if (false) rep.warn(' chk 0 "WARN  design.md is" $G lint-plan "$T"
good; python3 -c "print('z' * 30000)" >> "$M"
check "research/code-map.md has NO size limit (it is not injected into sub-agents)" 0 "PASS" $G lint-plan "$T"
hasnt "...and no size warning for it either" "code-map.md is [0-9]+ bytes"
good; python3 -c "print('y' * 13000)" >> "$DM"
check "M: design.md over 12 KB only warns" 0 "WARN  design.md is [0-9]+ bytes \(> 12288\)" $G lint-plan "$TM"
reverse "M has a lower design hint" 1 'const dLimit = ti.tier === "M" ? L.designM : L.designL' 'const dLimit = L.designL' chk 0 "> 12288" $G lint-plan "$TM"
good; python3 -c "print('y' * 13000)" >> "$D"; check "...a 13 KB design is fine for L" 0 "PASS" $G lint-plan "$T"
good; fill "$TM" M; cp "$W/.trellis/plus/plus.config.json" "$WORK/plus.config.bak"
python3 - "$W/.trellis/plus/plus.config.json" <<'PY'
import json, sys
f = sys.argv[1]; c = json.load(open(f)); c["limits"]["total"] = 6000; json.dump(c, open(f, "w"), indent=2)
PY
check "prd+design+implement over the total hint only warns" 0 "WARN  prd\+design\+implement is [0-9]+ bytes \(> 6000\)" $G lint-plan "$T"
reverse "total hint" 1 'if (total > L.total) rep.warn(' 'if (false) rep.warn(' chk 0 "WARN  prd\+design\+implement is" $G lint-plan "$T"
cp "$WORK/plus.config.bak" "$W/.trellis/plus/plus.config.json"
# tier M: at most 3 classes
TM_ro="$(newtask "$W" "lpro$RANDOM")"; $G tier "$TM_ro" M --reason "human chose M" >/dev/null 2>&1
for n in A B C D; do printf 'package com.acme;\npublic class %sService { public int f() { return 1; } }\n' $n > "$W/src/main/java/com/acme/${n}Service.java"; done
fill "$TM" M; python3 - "$W/$TM/implement.md" <<'PY'
import sys
f = sys.argv[1]; s = open(f, encoding="utf8").read()
extra = "".join("\n### 步骤 %d：%sService\n\n- 文件：`src/main/java/com/acme/%sService.java`\n- 改什么：新增查询\n" % (i + 3, n, n) for i, n in enumerate("ABCD"))
rows = "".join("| R1 | %sServiceTest | f_%s | %s |\n" % (n, k, t) for n in "ABCD" for k, t in (("ok", "正常"), ("edge", "边界"), ("bad", "异常")))
open(f, "w", encoding="utf8").write(s.replace("\n## 2 测试矩阵", extra + "\n## 2 测试矩阵").replace("\n## 3 测试豁免", rows + "\n## 3 测试豁免"))
PY
check "M: more than 3 Service/Controller classes in the plan only warns (the human chose M)" 0 "WARN  tier M \(your choice, kept\) covers 6 Service/Controller class\(es\) in 1 module\(s\)" $G lint-plan "$TM"
hasnt "...and never says to raise the tier" "raise the tier"
reverse "M size in the plan is a warning, not an error" 1 'if (needTest.size > cfg.tiers.maxClassesM || mods.size > 1) rep.warn(' 'if (needTest.size > cfg.tiers.maxClassesM || mods.size > 1) rep.error(' chk 0 "your choice, kept" $G lint-plan "$TM"
sugg_is() { python3 - "$1" <<'PY'
import json, sys
m = json.load(open(sys.argv[1], encoding="utf8")).get("meta", {})
print("suggested=%s override=%s" % (m.get("plus_tier_suggested"), m.get("plus_tier_override")))
PY
}
clear_sugg() { python3 - "$1" <<'PY'
import json, sys
f = sys.argv[1]; d = json.load(open(f, encoding="utf8")); m = d.get("meta", {})
m.pop("plus_tier_suggested", None); m.pop("plus_tier_override", None); json.dump(d, open(f, "w", encoding="utf8"), indent=2)
PY
}
check "...lint-plan records plus_tier_suggested=L in task.json" 0 "suggested=L override=True" sugg_is "$W/$TM/task.json"
lp_sugg_fresh() { local t; t="$(newtask "$W" "lpsg$RANDOM")"; $G tier "$t" M --reason "human chose M" >/dev/null 2>&1; clear_sugg "$W/$t/task.json"; $G seed "$t" >/dev/null 2>&1; cp "$W/$TM/prd.md" "$W/$t/prd.md"; cp "$W/$TM/design.md" "$W/$t/design.md"; cp "$W/$TM/implement.md" "$W/$t/implement.md"; $G lint-plan "$t" >/dev/null 2>&1; sugg_is "$W/$t/task.json"; }
reverse "lint-plan records tier suggestion" 1 'if (opts.record !== false && !ti.inherited && (needTest.size > cfg.tiers.maxClassesM || mods.size > 1)) recordTierSuggestion(taskDir, "M", "L")' '' chk 0 "suggested=L override=True" lp_sugg_fresh
$G seed "$TM_ro" >/dev/null 2>&1; cp "$W/$TM/prd.md" "$W/$TM_ro/prd.md"; cp "$W/$TM/design.md" "$W/$TM_ro/design.md"; cp "$W/$TM/implement.md" "$W/$TM_ro/implement.md"
$G status "$TM_ro" >/dev/null 2>&1
check "...gate status does NOT write plus_tier_suggested (stays read-only)" 0 "suggested=None override=None" sugg_is "$W/$TM_ro/task.json"
rm -f "$W"/src/main/java/com/acme/[ABCD]Service.java
# tier S
TSx="$(newtask "$W" lps)"; $G tier "$TSx" S --reason "docs only change" >/dev/null; cp "$SAMPLE/prd.md" "$W/$TSx/prd.md"
check "S: lint-plan only needs prd.md" 0 "tier S .*only prd.md is required" $G lint-plan "$TSx"
reverse "S skips design/implement" 1 'if (ti.tier === "S") { rep.note(' 'if (false) { rep.note(' chk 0 "only prd.md is required" $G lint-plan "$TSx"
# style findings are warnings
good; python3 - "$D" <<'PY'
import sys
f = sys.argv[1]; s = open(f, encoding="utf8").read()
s = s.replace("| B 数据库唯一索引 | 彻底杜绝重复 | 需迁移存量重复数据，发布窗口长 | 放弃，另立项 |\n", "")
s = s.replace("| 并发提交 | 两请求同时通过查重 | 可能各插入一条，本次接受，索引另立项 | 无（已在第 0 节说明） |", "| 并发提交 | 两请求同时通过查重 | 可能各插入一条，本次接受，索引另立项 |  |")
s = s.replace("## 11 开放问题\n\n无", "## 11 开放问题\n\n- [ ] 唯一索引何时立项")
open(f, "w", encoding="utf8").write(s)
PY
check "整体方案 without any alternatives table passes (no comparison is required)" 0 "PASS" $G lint-plan "$T"
hasnt "...and there is no 'compare at least two options' warning" "compare at least two options"
has "...scenario without a test" 'WARN  design.md 异常与边界: scenario "并发提交" has no 对应测试'; has "...unchecked open question" "WARN  design.md 开放问题: 1 unchecked item"
no_alt_warning() { local o; o="$($G lint-plan "$T" 2>&1)"; ! echo "$o" | grep -q "compare at least two options"; }
chk 0 - no_alt_warning && ok "...(helper holds on the intact gate)" || bad "no_alt_warning helper"
reverse "整体方案 needs no alternatives table" 1 '  // 整体方案 holds only the chosen solution (summary + diagram): no alternatives table is required or checked' '  const alt = findSection(dSecs, "整体方案")
  if (alt && parseTable(alt.body).length < 2) rep.warn("design.md 整体方案: compare at least two options (采用 + one rejected)")' chk 0 - no_alt_warning
# legacy
good; TLg="$(newtask "$W" lplegacy)"; echo x > "$W/$TLg/alignment.md"; cp "$SAMPLE/prd.md" "$W/$TLg/prd.md"; printf '# old\n\n## 1. Old section\ntext\n' > "$W/$TLg/design.md"; printf '# old plan\n' > "$W/$TLg/implement.md"
check "legacy (v1.1) task: format findings are warnings, exit 0" 0 "legacy task: design.md missing section" $G lint-plan "$TLg"
reverse "legacy leniency in lint-plan" 2 'const soft = (m) => (ti.legacy ? rep.warn(`legacy task: ${m}`) : rep.error(m))' 'const soft = (m) => rep.error(m)' chk 0 "legacy task: design.md missing section" $G lint-plan "$TLg"
check "legacy: anchors/placeholders stay errors" 1 "unresolved placeholder" bash -c "printf 'TBD\n' >> $W/$TLg/implement.md; node $W/.trellis/plus/gate.mjs lint-plan $TLg"
good
fi

############################################################################################################
if want F; then
echo "== F. anchors / matrix / status / usage (0-token helpers)"
mkproj "$WORK/f"; cd "$W"; setprof strict
T="$(mkplan hp L)"; D="$W/$T/design.md"; I="$W/$T/implement.md"; M="$W/$T/research/code-map.md"; good() { fill "$T" L; }
check "anchors: the sample's anchors verify" 0 "5 distinct anchor\(s\) verified" $G anchors "$T"
editall "$M" '搜索：`git grep -n "order_no"`' '搜索：待查'
check "anchors: NOT-FOUND without the search command only warns" 0 "WARN  research/code-map.md:[0-9]+ NOT-FOUND without the search command" $G anchors "$T"
reverse "NOT-FOUND needs a command" 1 'if (/NOT-FOUND/.test(line) && !/`[^`]+`/.test(line))' 'if (false)' chk 0 "NOT-FOUND without the search command" $G anchors "$T"
good; editall "$M" "OrderController.java:6#post" "OrderController.java:6#postV2"
check "anchors: a wrong symbol in code-map fails" 1 'research/code-map.md: anchor .*postV2.* not found within' $G anchors "$T"
good
check "matrix prints R → module → test" 0 "\| R1 \| OrderService \| OrderServiceTest#create_valid_savesAndReturnsId" $G matrix "$T"
check "matrix --check passes on a complete plan" 0 "R3 \| OrderService" $G matrix "$T" --check
hasnt "matrix: no 模块拆分 reference any more" "模块拆分"
dropline "$I" "| R3 | OrderServiceTest"
check "matrix --check fails when a requirement has no test row" 1 "R3: no row in implement.md 测试矩阵" $G matrix "$T" --check
reverse "matrix --check exit code" 1 'return opts.check && gaps.length ? 1 : 0' 'return 0' chk 1 "R3: no row" $G matrix "$T" --check
good
check "status: tier line" 0 "^  tier: L" $G status "$T"
has "status: lint-plan passes" "✓ lint-plan"; has "status: design-review is the open gate" "✗ design-review"; has "status: sizes are shown" "✓ design.md [0-9]+/30720 bytes"
check "status: the next step is the review (L, no review yet)" 0 "next: step 1.7" $G status "$T"
reverse "status next-step hint" 1 'if (!r.ok && !next) next = hint' 'if (false) next = hint' chk 0 "next: step 1.7" $G status "$T"
editall "$W/$T/prd.md" "对齐状态：已对齐" "对齐状态：未对齐"
check "status: a failing align is reported" 0 "✗ align — " $G status "$T"
has "status: ...and the next step points at the clarification" "next: step 1.6: clarify"
good
TN="$(newtask "$W" hpn)"; check "status: tier not set" 0 "not set" $G status "$TN"
# usage
check "usage: record a phase" 0 "recorded 12000 tokens" $G usage "$T" --phase 勘探 --tokens 12000 --note "code map"
check "usage: the sum and the tier target" 0 "tokens: 20000 / 320000 \(tier L target, not measured\)" $G usage "$T" --phase 起草 --tokens 8000
run $G usage "$T"; has "usage: both rows listed" "勘探: 12000 — code map"; has "usage: total adds up" "tokens: 20000"
check "usage: a non-numeric --tokens is rejected" 2 "--tokens must be a number" $G usage "$T" --phase x --tokens abc
check "usage: over the target is flagged" 0 "over the tier L target" $G usage "$T" --phase 实现 --tokens 400000
check "usage --check fails when over the target" 1 "over the tier L target" $G usage "$T" --check
reverse "usage budget check" 1 'if (budget && total > budget) {' 'if (false) {' chk 1 "over the tier L target" $G usage "$T" --check
fi

############################################################################################################
if want G; then
echo "== G. design-review (L): header, blocker/resolution consistency"
mkproj "$WORK/g"; cd "$W"; setprof strict
T="$(mkplan dr L)"; R="$W/$T/reviews"; mkdir -p "$R"
report() { # report <round> <blockers-in-header> <confirm> <rows-file-or-none>
  { printf '轮次：%s\n阻塞：%s\n需人工确认：%s\n\n## 1. 需求覆盖矩阵\n| 需求编号 | 摘要 | 对应模块 | 对应验收点 | 结论 |\n| --- | --- | --- | --- | --- |\n| R1 | 查重 | OrderService | 第二次创建失败 | 已覆盖 |\n\n## 2. 问题清单\n' "$1" "$2" "$3"
    if [ "$4" = none ]; then echo "无"; else printf '| 编号 | 位置 | 问题描述 | 证据 | 严重程度 | 修改建议 |\n| --- | --- | --- | --- | --- | --- |\n%s\n' "$4"; fi
    printf '\n## 3. 假设清单\n- 无\n\n## 4. 需人工确认\n- 并发是否接受\n\n## 5. 已检查无问题的维度\n- 术语一致性\n'; } > "$R/design-review.md"; }
ROWS2='| 1 | §5.1 | 缺少查重步骤 | src/main/java/com/acme/OrderService.java:7 | 阻塞 | 补充步骤 |
| 2 | §6 | 409 未说明 | prd.md R2 | 阻塞 | 补充 |
| 3 | §3 | 方案对比略 | prd.md | 建议 | 补充 |'
resolution() { printf '%s\n' "$@" > "$R/design-review-resolution.md"; }
rm -rf "$R"/*; check "L: no review report fails" 1 "reviews/design-review.md missing" $G design-review "$T"
reverse "L needs a review report" 1 'else rep.error("reviews/design-review.md missing' 'else rep.note("reviews/design-review.md missing' chk 1 "design-review.md missing" $G design-review "$T"
report 1 0 1 none
check "no blockers: passes without a resolution file" 0 "round 1: 0 blocker\(s\)" $G design-review "$T"
report 1 2 1 "$ROWS2"
check "blockers without a resolution file fail" 1 "design-review-resolution.md missing" $G design-review "$T"
resolution "- #1 采纳 — 已在 5.1 增加查重步骤"
check "a blocker without an entry fails" 1 "blocker #2 has no entry" $G design-review "$T"
reverse "every blocker needs an entry" 1 'if (!r) { rep.error(`blocker #${n} has no entry' 'if (false) { rep.error(`blocker #${n} has no entry' chk 1 "blocker #2 has no entry" $G design-review "$T"
resolution "- #1 采纳 — 已在 5.1 增加查重步骤" "- #2 驳回 — src/main/java/com/acme/OrderController.java:6 已有统一异常映射"
check "采纳 + 驳回 with an existing code anchor passes" 0 "round 1: 2 blocker\(s\), 1 suggestion\(s\)" $G design-review "$T"
resolution "- #1 采纳 — 已在 5.1 增加查重步骤" "- #2 驳回 — 需求 prd.md 第 2 节明确要求 409"
check "驳回 citing prd.md passes" 0 "PASS" $G design-review "$T"
resolution "- #1 采纳 — 已在 5.1 增加查重步骤" "- #2 驳回 — 我认为没问题"
check "驳回 without evidence fails" 1 "#2 驳回 needs evidence" $G design-review "$T"
reverse "驳回 needs evidence" 1 'if (r.kind === "驳回" && !(hasCodeEvidence(r.text)' 'if (false && !(hasCodeEvidence(r.text)' chk 1 "#2 驳回 needs evidence" $G design-review "$T"
resolution "- #1 采纳 — 已在 5.1 增加查重步骤" "- #2 驳回 — src/main/java/com/acme/Nope.java:6 不存在的文件"
check "驳回 with an anchor that does not exist fails" 1 "#2 驳回 needs evidence" $G design-review "$T"
resolution "- #1 采纳 — ok" "- #2 采纳 — 已补充 409 说明"
check "采纳 without saying what changed fails" 1 "#1 采纳: say what changed" $G design-review "$T"
reverse "采纳 needs content" 1 'if (r.kind === "采纳" && r.text.length < 4)' 'if (false)' chk 1 "say what changed" $G design-review "$T"
resolution "- #1 采纳 — 已在 5.1 增加查重步骤" "- #2 采纳 — 已补充 409 说明" "- #1 采纳 — 再次说明已改"
check "answering a blocker twice only warns" 0 "WARN  design-review-resolution.md: #1 answered twice" $G design-review "$T"
# header consistency
report 1 1 1 "$ROWS2"; resolution "- #1 采纳 — 已在 5.1 增加查重步骤" "- #2 采纳 — 已补充 409 说明"
check "header 阻塞：1 but 2 blocker rows → inconsistent, fails" 1 "header says 阻塞：1 but the 问题清单 table has 2 blocker row" $G design-review "$T"
reverse "header must match the table" 1 'if (blockers !== null && blockRows.length !== blockers)' 'if (false)' chk 1 "header says" $G design-review "$T"
report 1 2 1 "$ROWS2"; sedi '/^阻塞：/d' "$R/design-review.md"
check "missing header line 阻塞 fails" 1 '阻塞：N" missing' $G design-review "$T"
reverse "header 阻塞 required" 1 'if (blockers === null) rep.error(' 'if (false) rep.error(' chk 1 '阻塞：N" missing' $G design-review "$T"
report 1 2 1 "$ROWS2"; sedi '/^需人工确认：/d' "$R/design-review.md"
check "missing header line 需人工确认 fails" 1 '需人工确认：M" missing' $G design-review "$T"
report 2 2 1 "$ROWS2"; resolution "- #1 采纳 — 已在 5.1 增加查重步骤" "- #2 采纳 — 已补充 409 说明"
check "round 2 only warns (maxRounds=1, human decides)" 0 "WARN  round 2 exceeds review.maxRounds=1" $G design-review "$T"
reverse "round limit warning" 1 'if (round !== null && round > cfg.review.maxRounds)' 'if (false)' chk 0 "round 2 exceeds" $G design-review "$T"
report 1 2 3 "$ROWS2"
check "3+ items for a human → suggests /plus-grill-design" 0 "consider /plus-grill-design" $G design-review "$T"
report 1 2 1 "$ROWS2"; python3 -c 'import os,sys,time; t=time.time()+30; os.utime(sys.argv[1], (t,t))' "$W/$T/design.md"
check "editing design.md after the review only warns" 0 "WARN  design.md changed after the review was written" $G design-review "$T"
reverse "stale-document warning" 1 'if (later.length) rep.warn(' 'if (false) rep.warn(' chk 0 "changed after the review" $G design-review "$T"
touch "$W/$T/design.md"
# tiers
TMx="$(newtask "$W" drm)"; $G tier "$TMx" M --reason "single service change" >/dev/null
check "M: no independent review needed" 0 "tier M: independent design review is not required" $G design-review "$TMx"
reverse "review only for L" 1 'if (ti.tier !== "L") { rep.note(`tier ${ti.tier}: independent design review' 'if (false) { rep.note(`tier ${ti.tier}: independent design review' chk 0 "not required" $G design-review "$TMx"
# legacy: v1.1 three-lens reports accepted, nothing at all is not
TLg="$(newtask "$W" drlegacy)"; echo x > "$W/$TLg/alignment.md"; mkdir -p "$W/$TLg/reviews"
check "legacy L without any review fails" 1 "design-review.md missing" $G design-review "$TLg"
for k in accuracy coverage impact; do echo "PASS" > "$W/$TLg/reviews/design-r1-$k.md"; done
check "legacy L with v1.1 three-lens reports is accepted" 0 "legacy task: v1.x three-lens reports present" $G design-review "$TLg"
reverse "legacy reports accepted" 1 'if (ti.legacy && old)' 'if (false)' chk 0 "three-lens reports present" $G design-review "$TLg"
fi

############################################################################################################
if want H; then
echo "== H. hard gate: pre-start per tier and task.py start"
mkproj "$WORK/h"; cd "$W"; setprof strict
real() { for k in implement check; do echo '{"file":".trellis/spec/backend/index.md","reason":"spec"}' >> "$W/$1/$k.jsonl"; done; }
start() { ( cd "$W" && python3 .trellis/scripts/task.py start "$1" ); }
tier_is() { python3 - "$W/$1/task.json" "$2" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf8")); assert d["meta"]["plus_tier"] == sys.argv[2]; print("tier kept:", d["meta"]["plus_tier"], "status:", d["status"])
PY
}
TN="$(newtask "$W" hn)"; real "$TN"
check "task.py start is refused for a task without a tier" 1 "task has no tier" start "$TN"
LAST="$(cd "$W" && python3 .trellis/scripts/task.py start "$TN" 2>&1 | tail -3)"; has "...with the hard-gate summary" "pre-start gate failed"
check "TRELLIS_PLUS_SKIP_GATE=1 bypasses the hard gate" 0 - env TRELLIS_PLUS_SKIP_GATE=1 bash -c "cd $W && python3 .trellis/scripts/task.py start $TN"
# tier S
TS="$(mkplan hs S)"
check "S: manifests with only [plus] entries are refused" 1 "no project spec/research entries" $G pre-start "$TS"
real "$TS"
check "S: prd + manifests are enough (no design / lint-plan / review)" 0 "== align" $G pre-start "$TS"
hasnt "S: lint-plan and design-review are not run" "== lint-plan|== design-review"
check "S: task.py start is allowed" 0 - start "$TS"
check "...and the tier survives start in task.json" 0 "tier kept: S status: in_progress" tier_is "$TS" S
# tier M
TM="$(newtask "$W" hm)"; $G tier "$TM" M --reason "single service change" >/dev/null; $G seed "$TM" >/dev/null; cp "$SAMPLE/prd.md" "$W/$TM/prd.md"; real "$TM"
check "M: unfilled design/implement templates are refused" 1 "unresolved placeholder" $G pre-start "$TM"
check "M: task.py start is refused too" 1 "pre-start gate failed" start "$TM"
fill "$TM" M
check "M: filled plan passes (align + lint-plan + manifests, no review)" 0 "== lint-plan" $G pre-start "$TM"; hasnt "M: no design-review gate" "== design-review"
check "M: task.py start is allowed" 0 - start "$TM"
# tier L
TL="$(mkplan hl L)"; real "$TL"; mkdir -p "$W/$TL/reviews"
check "L: no design review yet → refused" 1 "reviews/design-review.md missing" $G pre-start "$TL"
check "L: task.py start is refused" 1 "pre-start gate failed" start "$TL"
printf '轮次：1\n阻塞：0\n需人工确认：0\n\n## 2. 问题清单\n无\n' > "$W/$TL/reviews/design-review.md"
check "L: with a clean review it passes (all four gates)" 0 "== design-review" $G pre-start "$TL"
check "L: task.py start is allowed" 0 - start "$TL"
check "...and the tier is kept in task.json after start" 0 "tier kept: L status: in_progress" tier_is "$TL" L
# reverse controls (through pre-start: it has no side effects)
TMr="$(newtask "$W" hmr)"; $G tier "$TMr" M --reason "single service change" >/dev/null; $G seed "$TMr" >/dev/null; cp "$SAMPLE/prd.md" "$W/$TMr/prd.md"; real "$TMr"
reverse "M/L run lint-plan before start" 1 'if (ti.tier !== "S") reps.push(runGate("lintPlan", cfg, "lint-plan", () => lintPlan(taskDir, cfg, ti)))' 'if (false) reps.push(runGate("lintPlan", cfg, "lint-plan", () => lintPlan(taskDir, cfg, ti)))' chk 1 "unresolved placeholder" $G pre-start "$TMr"
TLr="$(mkplan hlr L)"; real "$TLr"
reverse "L needs the design review before start" 1 'if (ti.tier === "L") reps.push(runGate("designReview", cfg, "design-review", () => designReview(taskDir, cfg, ti)))' 'if (false) reps.push(runGate("designReview", cfg, "design-review", () => designReview(taskDir, cfg, ti)))' chk 1 "design-review.md missing" $G pre-start "$TLr"
TSr="$(mkplan hsr S)"
reverse "manifests need real spec entries" 1 'if (real.length === 0) man.error(' 'if (false) man.error(' chk 1 "no project spec/research entries" $G pre-start "$TSr"
real "$TSr"; editall "$W/$TSr/prd.md" "对齐状态：已对齐" "对齐状态：未对齐"
reverse "align runs before start" 1 'const reps = [runGate("align", cfg, "align", () => alignGate(taskDir, cfg, ti))]' 'const reps = []' chk 1 "对齐状态 is 未对齐" $G pre-start "$TSr"
fi

############################################################################################################
if want I; then
echo "== I. unit-test gate: Java scenario, method-level, tier limits, staged, base, git subdirectory"
fresh "$WORK/i"; node "$TOOL/trellis-plus.mjs" apply "$WORK/i" --all >/dev/null 2>&1
( cd "$WORK/i" && git add -A >/dev/null 2>&1 && gc -m plus ); bash "$HERE/mkjava.sh" "$WORK/i" no >/dev/null; use "$WORK/i"; cd "$W"
T="$(newtask "$W" gate)"
check "the Java scenario fails overall" 1 "problem\(s\)" $G test --task "$T"
has   "OrderService passes (test changed, has @Test)"            "ok  src/main/java/com/acme/OrderService.java"
has   "PayServiceImpl passes via PayServiceTest (Impl stripped)" "ok  src/main/java/com/acme/PayServiceImpl.java"
has   "pure interface UserService is skipped"                    "skip \(pure interface\): src/main/java/com/acme/UserService.java"
has   "OrderController without a test fails"                     "OrderController.java\n?.*no unit test found|no unit test found in module"
has   "StockService shell test (no @Test) fails"                 "no JUnit test method"
hasnt "deleted AuditService is ignored"                          "AuditService"
no_audit() { local o; o="$($G test --task "$T" 2>&1)"; ! echo "$o" | grep -q AuditService; }
chk 0 - no_audit && ok "...(helper holds on the intact gate)" || bad "no_audit helper"
# reverse controls on the failing scenario
reverse "a missing test is an error" 1 'if (existing.length === 0) { rep.error(' 'if (false) { rep.error(' chk 1 "no unit test found in module" $G test --task "$T"
reverse "a test without @Test is an error" 1 'if (!existing.some((c) => re.test(read(resolve(ROOT, c)) ?? ""))) {' 'if (false) {' chk 1 "no JUnit test method" $G test --task "$T"
reverse "pure interfaces are skipped" 1 'if (tg.skipInterfaces && isPureInterface(src)) {' 'if (false) {' chk 1 "skip \(pure interface\): src/main/java/com/acme/UserService.java" $G test --task "$T"
reverse "Impl suffix is stripped" 1 'for (const suf of tg.stripSuffixes || []) {' 'for (const suf of []) {' chk 1 "ok  src/main/java/com/acme/PayServiceImpl.java" $G test --task "$T"
cat > src/test/java/com/acme/OrderControllerTest.java <<'X'
package com.acme;
import org.junit.jupiter.api.Test;
class OrderControllerTest { @Test void post_ok() {} }
X
sedi 's/void helperOnly() {}/@org.junit.jupiter.api.Test void left_ok() {}/' src/test/java/com/acme/StockServiceTest.java
check "after adding the missing tests the gate passes" 0 "✓ PASS" $G test --task "$T"
# staged mode: nothing staged → nothing to check; staged → checked
git add -A >/dev/null 2>&1; git reset -q src/test/java/com/acme/OrderControllerTest.java
check "--staged: a staged Controller whose test is not staged fails" 1 "OrderController.java" $G test --task "$T" --staged
git add -A >/dev/null 2>&1; check "--staged: everything staged passes" 0 "staged: [0-9]+ file" $G test --task "$T" --staged
git reset -q; git add -N . >/dev/null 2>&1; git reset -q
check "--staged with an empty index checks nothing" 0 "staged: 0 file\(s\)" $G test --task "$T" --staged
reverse "--staged reads the index only" 1 'const args = staged' 'const args = false' chk 0 "staged: 0 file\(s\)" $G test --task "$T" --staged
git add -A >/dev/null 2>&1
# an existing but unchanged test
git -c user.email=a@b -c user.name=t commit -qm wip --no-verify >/dev/null 2>&1
echo "// again" >> src/main/java/com/acme/OrderService.java
check "an existing-but-unchanged test fails (requireTestChanged)" 1 "was not added/modified in this change" $G test --task "$T"
reverse "requireTestChanged" 1 'if (tg.requireTestChanged && !existing.some((c) => changedSet.has(c))) {' 'if (false) {' chk 1 "was not added/modified in this change" $G test --task "$T"
git checkout -q -- .
# committed changes need --base
echo "// committed edit" >> src/main/java/com/acme/OrderService.java; echo "// t" >> src/test/java/com/acme/OrderServiceTest.java
git add -A >/dev/null 2>&1; git -c user.email=a@b -c user.name=t commit -qm feature --no-verify >/dev/null 2>&1
check "already committed: nothing found against HEAD, with a hint" 0 "already committed\? pass --base" $G test --task "$T"
check "--base <ref> sees the committed change" 0 "ok  src/main/java/com/acme/OrderService.java" $G test --task "$T" --base HEAD~1
reverse "--base is honoured" 1 'const base = typeof opts.base === "string" ? opts.base : "HEAD"' 'const base = "HEAD"' chk 0 "ok  src/main/java/com/acme/OrderService.java" $G test --task "$T" --base HEAD~1

# method-level approximation (multi-line Service so methods have real line spans)
mkdir -p src/main/java/com/acme src/test/java/com/acme
cat > src/main/java/com/acme/ShipService.java <<'X'
package com.acme;
public class ShipService {
    public int pack(String id) {
        return id.length();
    }

    public int send(String id) {
        int n = id.length();
        return n + 1;
    }

    private int helper() {
        return 0;
    }
}
X
cat > src/test/java/com/acme/ShipServiceTest.java <<'X'
package com.acme;
import org.junit.jupiter.api.Test;
class ShipServiceTest { @Test void pack_ok() { new ShipService().pack("a"); } }
X
git add -A >/dev/null 2>&1; git -c user.email=a@b -c user.name=t commit -qm ship --no-verify >/dev/null 2>&1
sedi 's/return n + 1;/return n + 2;/' src/main/java/com/acme/ShipService.java; echo "// t" >> src/test/java/com/acme/ShipServiceTest.java
meth_warn() { local o; o="$($G test --task "$T" 2>&1)"; local rc=$?; [ $rc -eq 0 ] && echo "$o" | grep -q "changed method(s) never referenced by ShipServiceTest.java: send"; }
check "method-level: a changed method the test never references only warns (default)" 0 "changed method\(s\) never referenced by ShipServiceTest.java: send" $G test --task "$T"
reverse "method-level detection" 1 'if (missing.length) {' 'if (false) {' chk 0 "never referenced by ShipServiceTest.java: send" $G test --task "$T"
reverse "changed lines map to the right method" 1 'for (const m of methods) if (m.start <= b && m.end >= a) names.add(m.name)' 'for (const m of methods) if (m.start <= b && m.end >= a && false) names.add(m.name)' chk 0 "never referenced by ShipServiceTest.java: send" $G test --task "$T"
cp .trellis/plus/plus.config.json "$WORK/i.cfg"
python3 - .trellis/plus/plus.config.json error <<'PY'
import json, sys
f = sys.argv[1]; c = json.load(open(f)); c["testGate"]["methodLevel"] = sys.argv[2]; json.dump(c, open(f, "w"), indent=2)
PY
check "methodLevel=error: the same finding fails the gate" 1 "FAIL  src/main/java/com/acme/ShipService.java" $G test --task "$T"
reverse "methodLevel=error" 1 'if (tg.methodLevel === "error") {' 'if (false) {' chk 1 "FAIL  src/main/java/com/acme/ShipService.java" $G test --task "$T"
python3 - .trellis/plus/plus.config.json off <<'PY'
import json, sys
f = sys.argv[1]; c = json.load(open(f)); c["testGate"]["methodLevel"] = sys.argv[2]; json.dump(c, open(f, "w"), indent=2)
PY
no_meth() { local o; o="$($G test --task "$T" 2>&1)"; local rc=$?; [ $rc -eq 0 ] && ! echo "$o" | grep -q "never referenced"; }
chk 0 - no_meth && ok "methodLevel=off: no method-level finding" || bad "methodLevel=off: no method-level finding"
reverse "methodLevel=off" 1 'if (tg.methodLevel !== "off" &&' 'if (true &&' chk 0 - no_meth
cp "$WORK/i.cfg" .trellis/plus/plus.config.json
sedi 's/return n + 2;/return n + 1;/' src/main/java/com/acme/ShipService.java; sedi 's/return 0;/return 1;/' src/main/java/com/acme/ShipService.java
no_meth2() { local o; o="$($G test --task "$T" 2>&1)"; local rc=$?; [ $rc -eq 0 ] && ! echo "$o" | grep -q "never referenced"; }
check "a changed PRIVATE method is not demanded in the test" 0 "ok  src/main/java/com/acme/ShipService.java" $G test --task "$T"
chk 0 - no_meth2 && ok "...and produces no method-level warning" || bad "...and produces no method-level warning"
reverse "private methods are ignored" 1 'const methods = javaMethods(read(abs) ?? "").filter((m) => !m.priv)' 'const methods = javaMethods(read(abs) ?? "")' chk 0 - no_meth2
git checkout -q -- .
printf 'package com.acme;\npublic class NewService {\n    public int a() {\n        return 1;\n    }\n    public int b() {\n        return 2;\n    }\n}\n' > src/main/java/com/acme/NewService.java
printf 'package com.acme;\nimport org.junit.jupiter.api.Test;\nclass NewServiceTest { @Test void a_ok() { new NewService().a(); } }\n' > src/test/java/com/acme/NewServiceTest.java
check "a NEW Service: every public method must be referenced" 0 "never referenced by NewServiceTest.java: b" $G test --task "$T"
rm -f src/main/java/com/acme/NewService.java src/test/java/com/acme/NewServiceTest.java
echo "// c" >> src/main/java/com/acme/OrderController.java; sedi 's#// t#// t2#' src/test/java/com/acme/OrderControllerTest.java; echo "// t" >> src/test/java/com/acme/OrderControllerTest.java
sedi 's/class OrderController { public Long post(String no) { return 1L; } }/class OrderController {\n    public Long post(String no) {\n        return 2L;\n    }\n}/' src/main/java/com/acme/OrderController.java
no_ctl() { local o; o="$($G test --task "$T" 2>&1)"; ! echo "$o" | grep -q "never referenced by OrderControllerTest"; }
chk 0 - no_ctl && ok "Controllers are checked by file only (no method-level finding)" || bad "Controllers are checked by file only"
reverse "controllers are exempt from the method-level check" 1 '!/Controller$/.test(basename(f, ".java"))' 'true' chk 0 - no_ctl
git checkout -q -- .

# tier limits in the test gate
TS="$(newtask "$W" tgs)"; $G tier "$TS" S --reason "docs only change" >/dev/null; echo "// s" >> src/main/java/com/acme/OrderService.java; echo "// t" >> src/test/java/com/acme/OrderServiceTest.java
check "tier S + a changed Service with its test passes with a warning (the human's tier is kept)" 0 "WARN  task is tier S .*changes 1 Service/Controller" $G test --task "$TS"
has "...the warning says the choice is kept" "tier S is your choice and is kept"
hasnt "...and does not tell the AI to raise the tier" "raise it"
reverse "tier S in the test gate is a warning, not an error" 1 'if (ti.tier === "S") rep.warn(' 'if (ti.tier === "S") rep.error(' chk 0 "WARN  task is tier S" $G test --task "$TS"
git checkout -q -- src/test; check "tier S does not relax the unit-test rule: a changed Service without a changed test still fails" 1 "was not added/modified in this change" $G test --task "$TS"; echo "// t" >> src/test/java/com/acme/OrderServiceTest.java
TLw="$(newtask "$W" tgw)"; echo "x" > "$W/$TLw/.plus-lightweight"
check "legacy .plus-lightweight is treated the same way (warning)" 0 "WARN  task is marked lightweight" $G test --task "$TLw"
TMt="$(newtask "$W" tgm)"; $G tier "$TMt" M --reason "single service change" >/dev/null
check "tier M + 1 changed Service with a test passes" 0 "ok  src/main/java/com/acme/OrderService.java" $G test --task "$TMt"
git checkout -q -- .
for n in A B C D; do printf 'package com.acme;\npublic class %sService {\n    public int f() {\n        return 1;\n    }\n}\n' $n > src/main/java/com/acme/${n}Service.java; printf 'package com.acme;\nimport org.junit.jupiter.api.Test;\nclass %sServiceTest { @Test void f_ok() { new %sService().f(); } }\n' $n $n > src/test/java/com/acme/${n}ServiceTest.java; done
git add -A >/dev/null 2>&1; git -c user.email=a@b -c user.name=t commit -qm four --no-verify >/dev/null 2>&1
TM_hook="$(newtask "$W" "tghk$RANDOM")"; $G tier "$TM_hook" M --reason "human chose M" >/dev/null 2>&1
for n in A B C D; do sedi 's/return 1;/return 2;/' src/main/java/com/acme/${n}Service.java; echo "// t" >> src/test/java/com/acme/${n}ServiceTest.java; done
check "tier M + 4 changed Services (each with its test) passes with a warning (the human's tier is kept)" 0 "WARN  tier M \(your choice, kept\): this change has 4 Service/Controller class\(es\) in 1 module\(s\)" $G test --task "$TMt"
reverse "tier M size in the test gate is a warning, not an error" 1 'if (concrete.length > cfg.tiers.maxClassesM || mods.size > 1) rep.warn(' 'if (concrete.length > cfg.tiers.maxClassesM || mods.size > 1) rep.error(' chk 0 "your choice, kept" $G test --task "$TMt"
tsugg_is() { python3 - "$1" <<'PY'
import json, sys
m = json.load(open(sys.argv[1], encoding="utf8")).get("meta", {})
print("tier=%s suggested=%s override=%s" % (m.get("plus_tier"), m.get("plus_tier_suggested"), m.get("plus_tier_override")))
PY
}
clear_tsugg() { python3 - "$1" <<'PY'
import json, sys
f = sys.argv[1]; d = json.load(open(f, encoding="utf8")); m = d.get("meta", {})
m.pop("plus_tier_suggested", None); m.pop("plus_tier_override", None); json.dump(d, open(f, "w", encoding="utf8"), indent=2)
PY
}
check "...direct test gate on tier S records plus_tier_suggested=M" 0 "tier=S suggested=M override=True" tsugg_is "$W/$TS/task.json"
check "...direct test gate on tier M (>3 classes) records plus_tier_suggested=L" 0 "tier=M suggested=L override=True" tsugg_is "$W/$TMt/task.json"
tg_sugg_fresh() { local t; t="$(newtask "$W" "tgsg$RANDOM")"; $G tier "$t" M --reason "human chose M" >/dev/null 2>&1; clear_tsugg "$W/$t/task.json"; $G test --task "$t" >/dev/null 2>&1; tsugg_is "$W/$t/task.json"; }
reverse "testGate records tier suggestion" 1 'if (TIER_RANK[sug] > TIER_RANK[ti.tier]) recordTierSuggestion(taskDir, ti.tier, sug)' '' chk 0 "tier=M suggested=L override=True" tg_sugg_fresh
git add src >/dev/null 2>&1
$G pre-commit --hook --task "$TM_hook" >/dev/null 2>&1 || true
check "...pre-commit --hook (staged) does NOT mutate task.json with plus_tier_suggested" 0 "tier=M suggested=None override=None" tsugg_is "$W/$TM_hook/task.json"
git reset -q
TLt="$(newtask "$W" tgl)"; $G tier "$TLt" L >/dev/null
check "tier L has no class limit" 0 "ok  src/main/java/com/acme/DService.java" $G test --task "$TLt"
git checkout -q -- .; git clean -fdq src

# project root below the git root (changedFiles --relative)
R="$WORK/i8"; rm -rf "$R"; mkdir -p "$R"; cp -r "$BASE" "$R/proj"; ( cd "$R" && git init -q . && git add -A >/dev/null 2>&1 && gc -m init )
node "$TOOL/trellis-plus.mjs" apply "$R/proj" >/dev/null 2>&1
mkdir -p "$R/proj/src/main/java/com/acme" "$R/proj/src/test/java/com/acme"
printf 'package com.acme;\npublic class OrderService {\n    public Long create(String no) {\n        return 1L;\n    }\n}\n' > "$R/proj/src/main/java/com/acme/OrderService.java"
( cd "$R" && git add -A >/dev/null 2>&1 && gc -m java ); echo "// edit" >> "$R/proj/src/main/java/com/acme/OrderService.java"
sub() { ( cd "$R/proj" && node .trellis/plus/gate.mjs test ); }
check "git root above the project: a changed Service without a test is found" 1 "OrderService.java" sub
cp "$W/.trellis/plus/gate.mjs" "$WORK/gate.keep"; W="$R/proj"
reverse "paths are relative to the project root" 1 '"--diff-filter=ACMR", "--relative", base]' '"--diff-filter=ACMR", base]' chk 1 "no unit test found" sub
W="$WORK/i"
fi

############################################################################################################
if want J; then
echo "== J. Maven multi-module: module detection, same-module tests, per-module run commands (fake mvn)"
fresh "$WORK/j"; node "$TOOL/trellis-plus.mjs" apply "$WORK/j" >/dev/null 2>&1; use "$WORK/j"; cd "$W"
for m in "" svc-a svc-b svc-a/inner; do mkdir -p "$m"; echo "<project/>" > "${m:+$m/}pom.xml"; done
mk() { # mk <module-dir-or-.> <Class> : source + test in the same module
  local d="${1%/.}"; [ "$1" = . ] && d=""; local p="${d:+$d/}"
  mkdir -p "${p}src/main/java/x" "${p}src/test/java/x"
  printf 'package x;\npublic class %s { public int f() { return 1; } }\n' "$2" > "${p}src/main/java/x/$2.java"
  printf 'package x;\nimport org.junit.jupiter.api.Test;\nclass %sTest { @Test void f_ok() { new %s().f(); } }\n' "$2" "$2" > "${p}src/test/java/x/${2}Test.java"; }
mk svc-a AService; mk svc-b BService; mk svc-a/inner InnerService; mk . RootService
( git add -A >/dev/null 2>&1; gc -m modules )
touch_all() { for f in svc-a/src/main/java/x/AService svc-b/src/main/java/x/BService svc-a/inner/src/main/java/x/InnerService src/main/java/x/RootService; do echo "// e" >> "$f.java"; done
  for f in svc-a/src/test/java/x/AServiceTest svc-b/src/test/java/x/BServiceTest svc-a/inner/src/test/java/x/InnerServiceTest src/test/java/x/RootServiceTest; do echo "// e" >> "$f.java"; done; }
touch_all; T="$(newtask "$W" mm)"; export FAKE_MVN_LOG="$WORK/mvn.log"; : > "$FAKE_MVN_LOG"
check "four modules, every Service has its own module's test" 0 "ok  svc-a/src/main/java/x/AService.java" $G test --task "$T" --run
LAST="$(cat "$FAKE_MVN_LOG")"
has "run: svc-a gets -pl svc-a -am with only its own test class" "^-q -pl svc-a -am test -Dtest=AServiceTest -Dsurefire.failIfNoSpecifiedTests=false$"
has "run: svc-b gets its own command" "^-q -pl svc-b -am test -Dtest=BServiceTest -Dsurefire.failIfNoSpecifiedTests=false$"
has "run: a nested module uses the NEAREST pom (svc-a/inner)" "^-q -pl svc-a/inner -am test -Dtest=InnerServiceTest "
has "run: the root module has no -pl" "^-q test -Dtest=RootServiceTest -Dsurefire.failIfNoSpecifiedTests=false$"
LAST="$(wc -l < "$FAKE_MVN_LOG" | tr -d ' ')"; has "run: exactly one mvn call per module (4)" "^4$"
chk_log() { : > "$FAKE_MVN_LOG"; $G test --task "$T" --run >/dev/null 2>&1; grep -q "$1" "$FAKE_MVN_LOG"; }
reverse "module grouping" 1 'const mod = moduleOf(f)' 'const mod = ""' chk 0 - chk_log "^-q -pl svc-a -am test -Dtest=AServiceTest "
reverse "-pl command per module" 1 'const tpl = mod ? cfg.testGate.runCommand.replace("{module}", mod) : cfg.testGate.runCommandRoot' 'const tpl = cfg.testGate.runCommandRoot' chk 0 - chk_log "^-q -pl svc-b -am test"
reverse "nearest pom wins" 1 'if (existsSync(resolve(ROOT, d, "pom.xml"))) return d === "." ? "" : d' 'if (d === "svc-a" && existsSync(resolve(ROOT, d, "pom.xml"))) return d' chk 0 - chk_log "^-q -pl svc-a/inner -am test"
# a test of the same name in ANOTHER module does not count
rm -f svc-b/src/test/java/x/BServiceTest.java; cp svc-a/src/test/java/x/AServiceTest.java svc-a/src/test/java/x/BServiceTest.java; sedi 's/AServiceTest/BServiceTest/; s/AService/BService/' svc-a/src/test/java/x/BServiceTest.java
check "a same-named test in ANOTHER module does not satisfy the gate" 1 'no unit test found in module "svc-b"' $G test --task "$T"
has "...and the expected path is inside svc-b" "svc-b/src/test/java/x/BServiceTest.java"
reverse "tests must live in the same module" 1 'to: "$1src/test/java/$2/$3Test.java" },' 'to: "svc-a/src/test/java/$2/$3Test.java" },' chk 1 'no unit test found in module "svc-b"' $G test --task "$T"
rm -f svc-a/src/test/java/x/BServiceTest.java; git checkout -q -- svc-b/src/test/java/x/BServiceTest.java; echo "// e" >> svc-b/src/test/java/x/BServiceTest.java
# --run only after the static checks pass
rm -f svc-b/src/test/java/x/BServiceTest.java; : > "$FAKE_MVN_LOG"
check "--run: static findings stop before maven" 1 "no unit test found" $G test --task "$T" --run
LAST="$(wc -c < "$FAKE_MVN_LOG" | tr -d ' ')"; has "...maven was not called" "^0$"
reverse "no maven run after a failing static check" 1 'if (opts.run && ok) reps.push(runTests(groups, cfg))' 'if (opts.run) reps.push(runTests(groups, cfg))' chk 0 - bash -c ": > $FAKE_MVN_LOG; node $W/.trellis/plus/gate.mjs test --task $T --run >/dev/null 2>&1; [ ! -s $FAKE_MVN_LOG ]"
git checkout -q -- svc-b/src/test/java/x/BServiceTest.java; echo "// e" >> svc-b/src/test/java/x/BServiceTest.java
# maven failures propagate
export FAKE_MVN_FAIL=1; check "a failing mvn run fails the gate and names the module" 1 'test command for module "svc-a" exited with 1' $G test --task "$T" --run; unset FAKE_MVN_FAIL
reverse "maven exit code is honoured" 1 'if (r.status !== 0) rep.error(`test command for module' 'if (false) rep.error(`test command for module' chk 1 "exited with 1" env FAKE_MVN_FAIL=1 node "$W/.trellis/plus/gate.mjs" test --task "$T" --run
# custom commands from plus.config.json
cp .trellis/plus/plus.config.json "$WORK/j.cfg"
python3 - .trellis/plus/plus.config.json <<'PY'
import json, sys
f = sys.argv[1]; c = json.load(open(f)); c["testGate"]["runCommand"] = "mvn -pl {module} verify -Dtest={classes}"; json.dump(c, open(f, "w"), indent=2)
PY
: > "$FAKE_MVN_LOG"; $G test --task "$T" --run >/dev/null 2>&1; LAST="$(cat "$FAKE_MVN_LOG")"; has "runCommand from plus.config.json is used" "^-pl svc-a verify -Dtest=AServiceTest$"
cp "$WORK/j.cfg" .trellis/plus/plus.config.json
# tier M: one module only
git checkout -q -- . ; git clean -fdq -e .trellis -- . >/dev/null 2>&1
TMm="$(newtask "$W" mmm)"; check "tier M can be set on a clean tree" 0 "tier M set" $G tier "$TMm" M --reason "small change"
echo "// e" >> svc-a/src/main/java/x/AService.java; echo "// e" >> svc-a/src/test/java/x/AServiceTest.java; echo "// e" >> svc-b/src/main/java/x/BService.java; echo "// e" >> svc-b/src/test/java/x/BServiceTest.java
check "tier M: one class per module in 2 modules passes with a warning (the human's tier is kept)" 0 "WARN  tier M \(your choice, kept\): this change has 2 Service/Controller class\(es\) in 2 module\(s\)" $G test --task "$TMm"
reverse "tier M module count is reported" 1 'if (concrete.length > cfg.tiers.maxClassesM || mods.size > 1) rep.warn(' 'if (concrete.length > cfg.tiers.maxClassesM || false) rep.warn(' chk 0 "in 2 module" $G test --task "$TMm"
unset FAKE_MVN_LOG
fi

############################################################################################################
if want K; then
echo "== K. OCR gate (fake ocr): triage by severity, rerun budget, background, version"
fresh "$WORK/k"; node "$TOOL/trellis-plus.mjs" apply "$WORK/k" --all >/dev/null 2>&1
( cd "$WORK/k" && git add -A >/dev/null 2>&1 && gc -m plus ); bash "$HERE/mkjava.sh" "$WORK/k" no >/dev/null; use "$WORK/k"; cd "$W"
FXO="$HERE/fixtures/ocr"; export FAKE_OCR_LOG="$WORK/ocr.log"; : > "$FAKE_OCR_LOG"
OS=src/main/java/com/acme/OrderService.java
ocr_with() { local fx="$1"; shift; FAKE_OCR_FINDINGS_FILE="$FXO/$fx" "$@"; }
T="$(newtask "$W" o1)"
check "no report fails with the command to run" 1 "no reviews/ocr-rN.json. Run: node .trellis/plus/gate.mjs ocr --task" $G ocr --task "$T"
check "--run without a triage file fails" 1 "2 finding\(s\) need triage but reviews/ocr-triage.md is missing" $G ocr --task "$T" --run
LAST="$(cat "$FAKE_OCR_LOG")"; has "ocr is called as \`review --audience agent --format json\` (the real ocr has no --output flag)" "^review --audience agent --format json --background-file"
has "...and with the task background file" "--background-file .*reviews/ocr-background.md"
tri "$T" 1 "- [fixed] OrderService.java:8 — [high] possible NPE — added a null check" "- [false-positive] OrderController.java:5 — [low] missing @Valid — validated upstream by the gateway"
check "a complete triage passes" 0 "triage: 2 entr\(ies\) — fixed 1, false-positive 1" $G ocr --task "$T"
tri "$T" 2 "- [fixed] OrderService.java:8 — x" "- [fixed] OrderController.java:5 — y"
check "a triage that names another report fails" 1 "ocr-triage.md refers to ocr-r2.json but the latest report is ocr-r1.json" $G ocr --task "$T"
reverse "triage must name the latest report" 1 'if (Number(rn) !== cur.n) rep.error(' 'if (false) rep.error(' chk 1 "refers to ocr-r2.json" $G ocr --task "$T"
tri "$T" 1 "- [fixed] OrderService.java:8 — [high] NPE — added a null check"
check "a finding without a triage line fails" 1 "finding not triaged: \[low\] OrderController.java:5" $G ocr --task "$T"
reverse "every finding needs a triage line" 1 'if (!e) { rep.error(`finding not triaged' 'if (false) { rep.error(`finding not triaged' chk 1 "finding not triaged" $G ocr --task "$T"
tri "$T" 1 "- [fixed] OrderService.java:8 — [high] NPE — added a null check" "- [pending] OrderController.java:5 — [low] missing @Valid — to look at"
check "[pending] fails" 1 "1 finding\(s\) still \[pending\]" $G ocr --task "$T"
reverse "pending is not a triage result" 1 'if (count("pending")) rep.error(' 'if (false) rep.error(' chk 1 "still \[pending\]" $G ocr --task "$T"
rm -f "$W/$T/reviews/ocr-triage.md"
reverse "a missing triage file is an error" 1 'if (!triage) { rep.error(' 'if (false) { rep.error(' chk 1 "reviews/ocr-triage.md is missing" $G ocr --task "$T"
# severity rules
T2="$(newtask "$W" o2)"; ocr_with findings-critical.json run $G ocr --task "$T2" --run >/dev/null
tri "$T2" 1 "- [deferred] OrderService.java:8 — [critical] SQL injection — later"
check "critical cannot be deferred" 1 "\[critical\] OrderService.java:8 was deferred" $G ocr --task "$T2"
reverse "critical/high cannot be deferred" 1 'if (blocking && e.status === "deferred") rep.error(' 'if (false) rep.error(' chk 1 "was deferred" $G ocr --task "$T2"
tri "$T2" 1 "- [false-positive] OrderService.java:8 — [critical] SQL injection — it is parameterized, trust me"
check "critical false-positive without code evidence fails" 1 "marked false-positive without code evidence" $G ocr --task "$T2"
reverse "false-positive on critical/high needs evidence" 1 'else if (blocking && e.status === "false-positive" && !hasCodeEvidence(e.note)) rep.error(' 'else if (false) rep.error(' chk 1 "without code evidence" $G ocr --task "$T2"
tri "$T2" 1 "- [false-positive] OrderService.java:8 — [critical] SQL injection — no such file src/main/java/com/acme/Nope.java:3 proves it"
check "evidence pointing at a file that does not exist fails" 1 "without code evidence" $G ocr --task "$T2"
reverse "evidence must be a real path:line" 1 'if (abs.startsWith(ROOT) && existsSync(abs) && Number(m[2]) >= 1 && Number(m[2]) <= (read(abs) ?? "").split("\n").length) return true' 'return true' chk 1 "without code evidence" $G ocr --task "$T2"
tri "$T2" 1 "- [false-positive] OrderService.java:8 — [critical] SQL injection — the value is a constant, see $OS:2"
check "evidence with an existing path:line passes" 0 "triage: 1 entr" $G ocr --task "$T2"
tri "$T2" 1 "- [fixed] OrderService.java:8 — [critical] SQL injection — switched to a parameterized query"
check "critical fixed passes" 0 "✓ PASS" $G ocr --task "$T2"
T3="$(newtask "$W" o3)"; ocr_with findings-high-low.json run $G ocr --task "$T3" --run >/dev/null
tri "$T3" 1 "- [fixed] OrderService.java:8 — [high] NPE — added a null check" "- [deferred] OrderController.java:5 — [low] missing @Valid — style, ask the user"
check "a deferred LOW finding passes with a warning for the user" 0 "WARN  1 deferred finding\(s\)" $G ocr --task "$T3"
tri "$T3" 1 "- [fixed] OrderService.java:8 — [high] NPE — added a null check" "- [false-positive] OrderController.java:5 — ok"
check "a low false-positive needs a reason of 10+ chars" 1 "OrderController.java:5 false-positive needs a reason" $G ocr --task "$T3"
reverse "low false-positive needs a reason" 1 'else if (!blocking && e.status === "false-positive" && e.note.length < 10) rep.error(' 'else if (false) rep.error(' chk 1 "false-positive needs a reason" $G ocr --task "$T3"
T4="$(newtask "$W" o4)"; ocr_with findings-no-severity.json run $G ocr --task "$T4" --run >/dev/null
tri "$T4" 1 "- [deferred] OrderService.java:8 — resource not closed — minor, ask the user"
check "a finding without severity is treated as medium (may be deferred)" 0 "medium 1" $G ocr --task "$T4"
reverse "unknown severity defaults to medium" 1 'return "medium" // unknown / missing: still has to be triaged' 'return "high" // unknown / missing: still has to be triaged' chk 0 "medium 1" $G ocr --task "$T4"
T5="$(newtask "$W" o5)"; ocr_with findings-array-root.json run $G ocr --task "$T5" --run >/dev/null
check "--inspect shows the extracted keys (array root, path/start_line/comment)" 0 "keys: file=path line=start_line msg=comment severity=severity" $G ocr --task "$T5" --inspect
tri "$T5" 1 "- [fixed] OrderService.java:8 — unchecked cast — fixed" "- [fixed] StockService.java:3 — unused import — removed"
check "an array-root report with other key names is parsed and triaged" 0 "findings: 2 \(critical 0, high 0, medium 1, low 1\)" $G ocr --task "$T5"
T6="$(newtask "$W" o6)"; ocr_with findings-empty.json run $G ocr --task "$T6" --run >/dev/null
check "no findings: no triage file needed" 0 "findings: 0" $G ocr --task "$T6"
# staleness
T7="$(newtask "$W" o7)"; $G ocr --task "$T7" --run >/dev/null 2>&1; tri "$T7" 1 "- [fixed] OrderService.java:8 — [high] NPE — fixed" "- [fixed] OrderController.java:5 — [low] x — fixed"
check "fresh report + triage passes" 0 "✓ PASS" $G ocr --task "$T7"
sleep 1.3; echo "// edit" >> "$OS"
check "a source edited after the report and its triage makes it STALE" 1 "report is STALE — 1 file\(s\) changed after the report and its triage" $G ocr --task "$T7"
reverse "stale detection" 1 'if (stale.length) rep.error(' 'if (false) rep.error(' chk 1 "report is STALE" $G ocr --task "$T7"
git checkout -q -- "$OS"; echo "x" >> .opencode/agents/trellis-check.md
check "editing only .opencode/ does NOT make the report stale" 0 "✓ PASS" $G ocr --task "$T7"
git checkout -q -- .opencode 2>/dev/null
# rerun budget
T8="$(newtask "$W" o8)"; export FAKE_OCR_FINDINGS_FILE="$FXO/findings-critical.json"
tri "$T8" 1 "- [fixed] OrderService.java:8 — [critical] injection — fixed"
check "run 1 is always allowed" 0 "ocr-r1.json" $G ocr --task "$T8" --run
tri "$T8" 2 "- [fixed] OrderService.java:8 — [critical] injection — fixed again"
check "rerun 1 after a critical finding is allowed" 0 "ocr-r2.json" $G ocr --task "$T8" --run
tri "$T8" 3 "- [fixed] OrderService.java:8 — [critical] injection — fixed once more"
check "rerun 2 is allowed" 0 "ocr-r3.json" $G ocr --task "$T8" --run
check "rerun 3 exceeds ocr.maxRerun=2 and is refused" 1 "would be rerun #3 \(> ocr.maxRerun=2\)" $G ocr --task "$T8" --run
[ ! -e "$W/$T8/reviews/ocr-r4.json" ] && ok "...and no report r4 was written" || bad "...and no report r4 was written"
fourth_run_refused() { local t; t="$(newtask "$W" "cap$RANDOM")"; for n in 1 2 3; do tri "$t" $n "- [fixed] OrderService.java:8 — [critical] injection — fixed"; $G ocr --task "$t" --run >/dev/null 2>&1; done
  local o; o="$($G ocr --task "$t" --run 2>&1)"; local rc=$?; [ $rc -eq 1 ] && echo "$o" | grep -q "ocr.maxRerun=2" && [ ! -e "$W/$t/reviews/ocr-r4.json" ]; }
reverse "rerun cap" 1 'const refused = n > 1 + oc.maxRerun' 'const refused = false && n > 1 + oc.maxRerun' chk 0 - fourth_run_refused
mk3() { local t; t="$(newtask "$W" "f$RANDOM")"; for n in 1 2 3; do tri "$t" $n "- [fixed] OrderService.java:8 — [critical] injection — fixed"; $G ocr --task "$t" --run >/dev/null 2>&1; done; echo "$t"; }
force_noreason() { local t o rc; t="$(mk3)"; o="$($G ocr --task "$t" --run --force 2>&1)"; rc=$?; [ $rc -eq 1 ] && echo "$o" | grep -q -- "--force needs --reason" && [ ! -e "$W/$t/reviews/ocr-r4.json" ]; }
force_reason() { local t o rc; t="$(mk3)"; tri "$t" 4 "- [fixed] OrderService.java:8 — [critical] injection — fixed"; o="$($G ocr --task "$t" --run --force --reason "user approved a 4th round" 2>&1)"; rc=$?
  [ $rc -eq 0 ] && [ -e "$W/$t/reviews/ocr-r4.json" ] && grep -q "user approved a 4th round" "$W/$t/reviews/ocr-overrides.log" && echo "$o" | grep -q "recorded in reviews/ocr-overrides.log"; }
force_warned() { local t o; t="$(mk3)"; $G ocr --task "$t" --run --force --reason "user approved a 4th round" >/dev/null 2>&1; tri "$t" 4 "- [fixed] OrderService.java:8 — [critical] injection — fixed"
  o="$($G ocr --task "$t" 2>&1)"; echo "$o" | grep -q "was used 1 time(s)"; }
no_force_hint() { local t o; t="$(mk3)"; o="$($G ocr --task "$t" --run 2>&1)"; echo "$o" | grep -q "would be rerun #3" && ! echo "$o" | grep -q "override: --force"; }
chk 0 - force_noreason && ok "--force without --reason is refused (no round 4 is written)" || bad "--force without --reason is refused"
chk 0 - force_reason && ok "--force with --reason runs, is logged in reviews/ocr-overrides.log and says so" || bad "--force with --reason runs and is logged"
chk 0 - force_warned && ok "a later check warns that --force was used" || bad "a later check warns that --force was used"
chk 0 - no_force_hint && ok "the refusal no longer advertises --force" || bad "the refusal no longer advertises --force"
reverse "--force needs a reason" 1 'if (why.length < 6) {' 'if (false) {' chk 0 - force_noreason
reverse "--force is logged" 1 'appendFileSync(join(rdir, "ocr-overrides.log"), ' 'void (' chk 0 - force_reason
reverse "--force use is warned about" 1 'if (ov && ov.trim()) rep.warn(' 'if (false) rep.warn(' chk 0 - force_warned
reverse "refusal does not advertise --force" 1 ' — stop and ask the user`' ' — stop and ask the user (override: --force)`' chk 0 - no_force_hint
# the dead end the 5-round run hit: fixing findings changes the source, so the report went STALE and only --force could get past it
OSDEV="$W/$OS"
fix_medium_ok() { local t o rc; t="$(newtask "$W" "fm$RANDOM")"; printf '{"comments":[{"file":"%s","line":2,"severity":"medium","message":"m"}]}' "$OS" > "$WORK/medium2.json"
  FAKE_OCR_FINDINGS_FILE="$WORK/medium2.json" $G ocr --task "$t" --run >/dev/null 2>&1
  sleep 1.3; echo "// fix" >> "$OSDEV"; sleep 1.3; tri "$t" 1 "- [fixed] OrderService.java:2 — [medium] m — fixed"
  o="$($G ocr --task "$t" 2>&1)"; rc=$?; git checkout -q -- "$OS"; [ $rc -eq 0 ] && echo "$o" | grep -q "PASS"; }
fix_after_cap_ok() { local t o rc; t="$(mk3)"; sleep 1.3; echo "// fix" >> "$OSDEV"; sleep 1.3; tri "$t" 3 "- [fixed] OrderService.java:8 — [critical] injection — fixed"
  o="$($G ocr --task "$t" 2>&1)"; rc=$?; git checkout -q -- "$OS"; [ $rc -eq 0 ] && echo "$o" | grep -q "PASS"; }
other_report_stale() { local t o rc; t="$(newtask "$W" "or$RANDOM")"; printf '{"comments":[{"file":"%s","line":2,"severity":"medium","message":"m"}]}' "$OS" > "$WORK/medium2.json"
  FAKE_OCR_FINDINGS_FILE="$WORK/medium2.json" $G ocr --task "$t" --run >/dev/null 2>&1
  sleep 1.3; echo "// fix" >> "$OSDEV"; sleep 1.3; tri "$t" 9 "- [fixed] OrderService.java:2 — [medium] m — fixed"
  o="$($G ocr --task "$t" 2>&1)"; rc=$?; git checkout -q -- "$OS"; [ $rc -eq 1 ] && echo "$o" | grep -q "report is STALE"; }
chk 0 - fix_medium_ok && ok "medium-only report: fixing it and updating the triage passes — no rerun, no --force" || bad "medium-only report: fix + triage passes"
chk 0 - fix_after_cap_ok && ok "after the last allowed round: fixing the critical finding and updating the triage passes — no --force" || bad "after the last round: fix + triage passes"
chk 0 - other_report_stale && ok "a triage that names a different report does not extend the baseline (STALE)" || bad "a triage naming another report keeps STALE"
reverse "triage is the staleness baseline (medium)" 1 'base = Math.max(base, statSync(triFile).mtimeMs)' 'base = base' chk 0 - fix_medium_ok
reverse "triage is the staleness baseline (last round)" 1 'base = Math.max(base, statSync(triFile).mtimeMs)' 'base = base' chk 0 - fix_after_cap_ok
reverse "only a triage of THIS report counts" 1 '=== cur.n) base = Math.max(base' '!== 0) base = Math.max(base' chk 0 - other_report_stale
unset FAKE_OCR_FINDINGS_FILE
no_rerun_after_medium() { local t; t="$(newtask "$W" "nr$RANDOM")"; printf '{"comments":[{"file":"%s","line":2,"severity":"medium","message":"m"}]}' "$OS" > "$WORK/medium.json"
  tri "$t" 1 "- [fixed] OrderService.java:2 — [medium] m — fixed"; FAKE_OCR_FINDINGS_FILE="$WORK/medium.json" $G ocr --task "$t" --run >/dev/null 2>&1
  local o; o="$(FAKE_OCR_FINDINGS_FILE="$WORK/medium.json" $G ocr --task "$t" --run 2>&1)"; local rc=$?; [ $rc -eq 1 ] && echo "$o" | grep -q "has no critical/high finding, so no rerun is needed" && [ ! -e "$W/$t/reviews/ocr-r2.json" ]; }
chk 0 - no_rerun_after_medium && ok "a rerun after a medium-only report is refused (no critical/high finding)" || bad "a rerun after a medium-only report is refused"
reverse "rerun only after critical/high" 1 ': !hasBlocking(cur0.path, oc)' ': false' chk 0 - no_rerun_after_medium
# background file
mkbig() { local t="$1"
  python3 - "$W" "$t" <<'PY'
import json, sys, os
w, t = sys.argv[1], sys.argv[2]
tj = os.path.join(w, t, "task.json"); d = json.load(open(tj, encoding="utf8")); d["title"] = "背景测试 " + "T" * 4000; json.dump(d, open(tj, "w", encoding="utf8"), ensure_ascii=False, indent=2)
PY
  local rows=""; for i in $(seq 1 20); do rows="$rows| R$i | $(printf 'r%.0s' $(seq 1 150)) | acc |\n"; done
  { printf '# t\n\n对齐状态：已对齐\n\n## 2 需求与验收\n\n| 编号 | 需求 | 验收 |\n| --- | --- | --- |\n'; printf "$rows"; printf '\n## 4 决策记录\n\n| 编号 | 问题 | 结论 | 来源 | 影响 |\n| --- | --- | --- | --- | --- |\n'; for i in $(seq 1 10); do echo "| D$i | $(printf 'q%.0s' $(seq 1 100)) | c | s | R1 |"; done; printf '\n## 5 待确认问题\n\n无\n'; } > "$W/$t/prd.md"
  { printf '# impl\n\n## 1 实施步骤\n\n'; for i in $(seq 1 40); do printf '### 步骤 %s：f\n\n- 文件：`src/main/java/com/acme/pkg%s/Some%sThing.java`\n\n' $i $i $i; done; printf '## 2 测试矩阵\n\n## 3 测试豁免\n\n无\n'; } > "$W/$t/implement.md"; }
chars() { python3 -c "import sys; print(len(open(sys.argv[1], encoding='utf8').read()))" "$1"; }
T="$(newtask "$W" bg)"; mkbig "$T"; $G ocr --task "$T" --run >/dev/null 2>&1; BG="$W/$T/reviews/ocr-background.md"
LAST="$(chars "$BG")"; [ "$LAST" -le 3000 ] && ok "background file is <= 3000 chars ($LAST) even with a 4000-char title, 20 requirements, 10 decisions, 40 files" || bad "background file is <= 3000 chars ($LAST)"
LAST="$(cat "$BG")"; has "background keeps the review instructions (shrunk by dropping items, not by cutting the tail)" "## Review instructions"; has "background contains requirements" "## Requirements \(prd.md\)"; has "background says it was truncated" "\(truncated\)"
LAST="$(grep '^Task:' "$BG" | head -1 | python3 -c 'import sys; print(len(sys.stdin.read()))')"; [ "$LAST" -le 340 ] && ok "the task title is capped ($LAST chars incl. prefix)" || bad "the task title is capped ($LAST)"
bg_fresh() { local t; t="$(newtask "$W" "bgx$RANDOM")"; mkbig "$t"; $G ocr --task "$t" --run >/dev/null 2>&1; BGF="$W/$t/reviews/ocr-background.md"; }
bg_ok() { bg_fresh; [ "$(chars "$BGF")" -le 3000 ] && grep -q "## Review instructions" "$BGF"; }
title_capped() { bg_fresh; [ "$(grep '^Task:' "$BGF" | head -1 | python3 -c 'import sys; print(len(sys.stdin.read()))')" -le 340 ]; }
reverse "task title cap" 1 '.slice(0, 120)}${tj.description' '}${tj.description' chk 0 - title_capped
reverse "background shrinks by dropping items" 1 'shrink(exLines, 0); shrink(files, 3); shrink(decLines, 0); shrink(reqLines, 3)' '' chk 0 - bg_ok
# --background-file unknown to this ocr build
T11="$(newtask "$W" o11)"; : > "$FAKE_OCR_LOG"
check "an ocr build without --background-file: retry without it, with a warning" 1 "WARN  this ocr build does not know --background-file" env FAKE_OCR_REJECT_BACKGROUND=1 $G ocr --task "$T11" --run
LAST="$(cat "$FAKE_OCR_LOG")"; has "...the retry call has no --background-file" "^review --audience agent --format json$"
reverse "background retry" 1 'if (r.status !== 0 && bg.length && /background/i.test(r.stderr || "")' 'if (false && /background/i.test(r.stderr || "")' chk 1 "WARN  this ocr build does not know" env FAKE_OCR_REJECT_BACKGROUND=1 $G ocr --task "$(newtask "$W" o12)" --run
# --- real ocr v1.9.8 report shape (comments[] with path / content / start_line / severity; status partial; manifest) ---
T9="$(newtask "$W" o9)"; ocr_with real-partial.json $G ocr --task "$T9" --run >/dev/null
check "real report: a partial status warns and names the file that was NOT reviewed" 1 'ocr report status is "partial".*NOT reviewed: 003_insert.sql' $G ocr --task "$T9"
reverse "partial status warning" 1 'if (meta && meta.status && meta.status !== "complete") rep.warn(' 'if (false) rep.warn(' chk 1 'ocr report status is "partial"' $G ocr --task "$T9"
check "real report: --inspect shows the real keys (path / start_line / content / severity)" 0 "keys: file=path line=start_line msg=content severity=severity" $G ocr --task "$T9" --inspect
LAST="$($G ocr --task "$T9" --inspect 2>&1)"; has "...and extracts exactly the 6 comments, nothing from the manifest" "6 finding\(s\) extracted"
python3 - "$FXO" "$WORK" <<'PY'
import json, sys
d = json.load(open(sys.argv[1] + "/real-partial.json", encoding="utf8")); d["hints"] = [{"path": "Decoy.java", "start_line": 1, "content": "looks like a finding but is not under comments"}]
json.dump(d, open(sys.argv[2] + "/decoy.json", "w", encoding="utf8"), ensure_ascii=False)
json.dump({"status": "complete", "comments": [{"severity": "high"}]}, open(sys.argv[2] + "/nofields.json", "w"))
PY
T9b="$(newtask "$W" o9b)"; FAKE_OCR_FINDINGS_FILE="$WORK/decoy.json" $G ocr --task "$T9b" --run >/dev/null
check "comments[] is the single source: a finding-like object elsewhere in the document is ignored" 0 "6 finding\(s\) extracted" $G ocr --task "$T9b" --inspect
reverse "comments[] is the single source of findings" 1 'if (root && !Array.isArray(root) && typeof root === "object" && Array.isArray(root.comments)) {' 'if (false) {' chk 0 "6 finding\(s\) extracted" $G ocr --task "$T9b" --inspect
T9c="$(newtask "$W" o9c)"; FAKE_OCR_FINDINGS_FILE="$WORK/nofields.json" $G ocr --task "$T9c" --run >/dev/null
check "a comment without path/line/text is still a finding (never silently dropped)" 0 "1 finding\(s\) extracted" $G ocr --task "$T9c" --inspect
reverse "a comment entry is never dropped" 1 'if (root && !Array.isArray(root) && typeof root === "object" && Array.isArray(root.comments)) {' 'if (false) {' chk 0 "1 finding\(s\) extracted" $G ocr --task "$T9c" --inspect
tri "$T9" 1 "- [fixed] OrderService.java:3 — [medium] retCode check added" "- [fixed] OrderService.java:8 — [high] path traversal rejected" "- [fixed] OrderService.java:8 — [high] rollback on failure added" "- [fixed] OrderController.java:5 — [low] renamed" "- [fixed] 001_rollback.sql:7 — [low] IF EXISTS added" "- [fixed] 003_insert.sql:15 — [medium] insert first"
check "real report: one triage line per finding passes (the status warning stays visible)" 0 "findings: 6 \(critical 0, high 2, medium 2, low 2\)" $G ocr --task "$T9"
tri "$T9" 1 "- [fixed] OrderService.java:3 — [medium] retCode check added" "- [fixed] OrderService.java:8 — [high] path traversal rejected" "- [fixed] OrderController.java:5 — [low] renamed" "- [fixed] 001_rollback.sql:7 — [low] IF EXISTS added" "- [fixed] 003_insert.sql:15 — [medium] insert first"
check "two findings on the same file:line need two triage lines" 1 "finding not triaged: \[high\] OrderService.java:8" $G ocr --task "$T9"
reverse "an entry is not reused by a second finding" 1 'c = entries.filter((e) => !e.used && basename(e.file)' 'c = entries.filter((e) => basename(e.file)' chk 1 "finding not triaged: \[high\] OrderService.java:8" $G ocr --task "$T9"
tri "$T9" 1 "- [fixed] OrderService.java:4 — [medium] wrong line" "- [fixed] OrderService.java:8 — [high] a" "- [fixed] OrderService.java:8 — [high] b" "- [fixed] OrderController.java:5 — [low] renamed" "- [fixed] 001_rollback.sql:7 — [low] IF EXISTS added" "- [fixed] 003_insert.sql:15 — [medium] insert first"
check "triage lines are matched on start_line (a wrong line is not accepted)" 1 "finding not triaged: \[medium\] OrderService.java:3" $G ocr --task "$T9"
reverse "start_line is the line key of a real report" 1 'line: ["line", "start_line",' 'line: ["line", "xx_start_line",' chk 1 "finding not triaged: \[medium\] OrderService.java:3" $G ocr --task "$T9"
T9d="$(newtask "$W" o9d)"; ocr_with real-empty-complete.json $G ocr --task "$T9d" --run >/dev/null
check "status complete with comments [] → no triage needed" 0 "findings: 0" $G ocr --task "$T9d"
LAST="$($G ocr --task "$T9d" 2>&1)"; hasnt "...and no partial warning" "ocr report status"
# The real ocr has no --output flag (ocr review --help): the report is printed on stdout and the gate saves it as ocr-r<N>.json
: > "$FAKE_OCR_LOG"; T9e="$(newtask "$W" o9e)"
check "the report is taken from stdout and saved as ocr-r1.json" 0 "report: .*ocr-r1.json" env FAKE_OCR_FINDINGS_FILE="$FXO/real-empty-complete.json" $G ocr --task "$T9e" --run
[ -s "$W/$T9e/reviews/ocr-r1.json" ] && ok "...and ocr-r1.json exists and is JSON" || bad "...and ocr-r1.json exists"
LAST="$(cat "$FAKE_OCR_LOG")"; hasnt "...and --output is never passed to ocr" "--output"
reverse "ocr is not called with --output (the real ocr rejects it)" 1 'const base = ["review", "--audience", "agent", "--format", "json"]' 'const base = ["review", "--audience", "agent", "--format", "json", "--output", out]' chk 0 "report: .*ocr-r1.json" env FAKE_OCR_FINDINGS_FILE="$FXO/real-empty-complete.json" $G ocr --task "$(newtask "$W" o9f)" --run
quiet_report() { local o; o="$(FAKE_OCR_FINDINGS_FILE="$FXO/real-partial.json" $G ocr --task "$(newtask "$W" "q$RANDOM")" --run 2>&1)"; ! echo "$o" | grep -qE 'session_id|existing_code'; }
chk 0 - quiet_report && ok "the full JSON report is not echoed into the conversation (it stays in ocr-rN.json)" || bad "the full JSON report is not echoed"
reverse "the report stays on disk, not on screen" 1 'writeFileSync(out, JSON.stringify(j, null, 2) + "\n") //' 'process.stdout.write(r.stdout); writeFileSync(out, JSON.stringify(j, null, 2) + "\n") //' chk 0 - quiet_report
check "ocr printing no JSON at all is an error (never a silent pass)" 1 "printed no JSON report on stdout" env FAKE_OCR_NO_JSON=1 $G ocr --task "$(newtask "$W" o9i)" --run
reverse "no JSON on stdout is an error" 1 'rep.error(`ocr exited with ${r.status ?? r.error?.message} and printed no JSON report on stdout`)' 'rep.note("x")' chk 1 "printed no JSON report" env FAKE_OCR_NO_JSON=1 $G ocr --task "$(newtask "$W" o9j)" --run
check "ocr exiting non-zero but printing the report: kept, with a warning" 1 "WARN  ocr exited with 3 \(JSON report printed" env FAKE_OCR_EXIT=3 $G ocr --task "$(newtask "$W" o9k)" --run
reverse "non-zero exit warning" 1 'if (r.status !== 0) rep.warn(`ocr exited with ${r.status} (JSON report printed' 'if (false) rep.warn(`ocr exited with ${r.status} (JSON report printed' chk 1 "WARN  ocr exited with 3" env FAKE_OCR_EXIT=3 $G ocr --task "$(newtask "$W" o9l)" --run
python3 - "$FXO" "$WORK" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1] + "/real-partial.json", encoding="utf8")); d["comments"] = []; d["summary"]["comments"] = 0
c = d["manifest"]["coverage"]; c["failed"] = c["selected"]; c["completed"] = []; d["status"] = "failed"; d["message"] = "Review failed: 5 of 5 selected item(s) failed."
json.dump(d, open(sys.argv[2] + "/none-reviewed.json", "w", encoding="utf8"), ensure_ascii=False)
PY2
TN="$(newtask "$W" o9m)"; FAKE_OCR_FINDINGS_FILE="$WORK/none-reviewed.json" $G ocr --task "$TN" --run >/dev/null 2>&1
check "every selected file failed: no comments is NOT a clean review (error)" 1 "ocr reviewed none of the 5 selected file\(s\)" $G ocr --task "$TN"
reverse "an all-failed run is an error" 1 'if (meta && meta.selected > 0 && meta.completed === 0) rep.error(' 'if (false) rep.error(' chk 1 "reviewed none of the 5" $G ocr --task "$TN"
# availability = `ocr llm test`; no version / git checks; failure -> delegation mode (ocr.mode: auto | cli | delegate)
NB="$WORK/nobin"; mkdir -p "$NB"; for b in node git python3; do ln -sf "$(command -v $b)" "$NB/$b"; done
setmode() { python3 - "$W/.trellis/plus/plus.config.json" "$1" <<'PY2'
import json, sys
f = sys.argv[1]; d = json.load(open(f, encoding="utf8")); d.setdefault("ocr", {})["mode"] = sys.argv[2]; json.dump(d, open(f, "w", encoding="utf8"), indent=2)
PY2
}
cp "$W/.trellis/plus/plus.config.json" "$WORK/k.cfg"
: > "$FAKE_OCR_LOG"; TA="$(newtask "$W" m1)"; $G ocr --task "$TA" --run >/dev/null 2>&1
LAST="$(head -1 "$FAKE_OCR_LOG")"; has "auto: the first ocr call is \`llm test\`, before any review" "^llm test$"
LAST="$(sed -n 2p "$FAKE_OCR_LOG")"; has "...and the review follows" "^review --audience agent"
check "an old ocr version is NOT refused any more (no version check)" 0 "report: .*ocr-r1.json" env FAKE_OCR_VERSION=0.0.1 FAKE_OCR_FINDINGS_FILE="$FXO/findings-empty.json" $G ocr --task "$(newtask "$W" m2)" --run
LAST="$(grep -c 'minGitVersion\|minVersion\|verGte' "$W/.trellis/plus/gate.mjs")"; has "gate.mjs has no ocr/git version check left" "^0$"
: > "$FAKE_OCR_LOG"; TB="$(newtask "$W" m3)"
check "auto + \`ocr llm test\` fails -> DELEGATION MODE (exit 0, warning, instructions)" 0 "WARN  OCR is not usable .*llm test.* exited with 1.*DELEGATION MODE" env FAKE_OCR_LLM_TEST_EXIT=1 $G ocr --task "$TB" --run
LAST="$(env FAKE_OCR_LLM_TEST_EXIT=1 $G ocr --task "$TB" --run 2>&1)"; has "...the instructions name the report file and its shape" 'ocr-r1.json as: \{"status":"complete","comments":\[\{"path"'
LAST="$(cat "$FAKE_OCR_LOG")"; hasnt "...and ocr review was never called" "^review "
[ ! -e "$W/$TB/reviews/ocr-r1.json" ] && ok "...and no report was invented" || bad "...and no report was invented"
reverse "llm test failure triggers the fallback" 1 'if (t.error || t.status !== 0) why =' 'if (false) why =' chk 0 "DELEGATION MODE" env FAKE_OCR_LLM_TEST_EXIT=1 $G ocr --task "$(newtask "$W" m4)" --run
check "ocr missing (not on PATH) -> DELEGATION MODE" 0 "ocr. not found.*DELEGATION MODE|not found\) → DELEGATION MODE" env PATH="$NB" $G ocr --task "$(newtask "$W" m5)" --run
reverse "a missing ocr falls back too" 1 'if (t.error || t.status !== 0) why =' 'if (false) why =' chk 0 "DELEGATION MODE" env PATH="$NB" $G ocr --task "$(newtask "$W" m6)" --run
# a delegated report is accepted and triaged like an ocr report
TC="$(newtask "$W" m7)"; mkdir -p "$W/$TC/reviews"
printf '{"status":"complete","comments":[{"path":"%s","start_line":8,"end_line":9,"severity":"high","category":"bug","content":"possible NPE"}]}' "$OS" > "$W/$TC/reviews/ocr-r1.json"
check "delegated report without a triage file fails like an ocr report" 1 "1 finding\(s\) need triage" $G ocr --task "$TC"
tri "$TC" 1 "- [fixed] OrderService.java:8 — [high] possible NPE — added a null check"
check "delegated report + triage passes" 0 "✓ PASS" $G ocr --task "$TC"
# modes
setmode cli
check "mode cli + llm test fails -> error, no fallback" 1 'ocr.mode is "cli", so there is no fallback' env FAKE_OCR_LLM_TEST_EXIT=1 $G ocr --task "$(newtask "$W" m8)" --run
reverse "cli mode has no fallback" 1 'if (oc.mode === "cli") { rep.error(' 'if (false) { rep.error(' chk 1 'so there is no fallback' env FAKE_OCR_LLM_TEST_EXIT=1 $G ocr --task "$(newtask "$W" m9)" --run
check "mode cli + working ocr runs it" 0 "report: .*ocr-r1.json" env FAKE_OCR_FINDINGS_FILE="$FXO/findings-empty.json" $G ocr --task "$(newtask "$W" m10)" --run
setmode delegate; : > "$FAKE_OCR_LOG"
check "mode delegate: never calls ocr, prints the instructions" 0 'ocr.mode is "delegate".*DELEGATION MODE' $G ocr --task "$(newtask "$W" m11)" --run
[ ! -s "$FAKE_OCR_LOG" ] && ok "...and ocr was not called at all (not even llm test)" || bad "...and ocr was not called at all"
reverse "delegate mode never calls ocr" 1 'if (oc.mode === "delegate") why =' 'if (false) why =' chk 0 'ocr.mode is "delegate"' $G ocr --task "$(newtask "$W" m12)" --run
cp "$WORK/k.cfg" "$W/.trellis/plus/plus.config.json"
# summary.comments must match the extracted comments (a dropped finding is a silent pass)
python3 - "$FXO" "$WORK" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1] + "/real-partial.json", encoding="utf8")); d["summary"]["comments"] = d["summary"]["comments"] + 1
json.dump(d, open(sys.argv[2] + "/count-mismatch.json", "w", encoding="utf8"), ensure_ascii=False)
PY2
TD="$(newtask "$W" m13)"; FAKE_OCR_FINDINGS_FILE="$WORK/count-mismatch.json" $G ocr --task "$TD" --run >/dev/null
check "summary.comments != extracted comments -> error" 1 "report says summary.comments=7 but 6 comment\(s\) were extracted" $G ocr --task "$TD"
reverse "summary.comments reconciliation" 1 'if (claimed !== null && claimed !== findings.length) rep.error(' 'if (false) rep.error(' chk 1 "report says summary.comments=7" $G ocr --task "$TD"
LAST="$($G ocr --task "$T9" --inspect 2>&1)"; hasnt "a consistent real report has no count error" "summary.comments="
unset FAKE_OCR_LOG
fi

############################################################################################################
if want L; then
echo "== L. git pre-commit hook and task selection (session / TRELLIS_PLUS_TASK / the only in_progress task)"
fresh "$WORK/l"; node "$TOOL/trellis-plus.mjs" apply "$WORK/l" --all >/dev/null 2>&1
( cd "$WORK/l" && git add -A >/dev/null 2>&1 && gc -m plus ); bash "$HERE/mkjava.sh" "$WORK/l" no >/dev/null; use "$WORK/l"; cd "$W"
cat > src/test/java/com/acme/OrderControllerTest.java <<'X'
package com.acme;
import org.junit.jupiter.api.Test;
class OrderControllerTest { @Test void post_ok() {} }
X
sedi 's/void helperOnly() {}/@org.junit.jupiter.api.Test void left_ok() {}/' src/test/java/com/acme/StockServiceTest.java
git add -A >/dev/null 2>&1; git -c user.email=a@b -c user.name=t commit -qm complete --no-verify >/dev/null 2>&1
# default profile (standard): the hook blocks (error). light profile warns.
echo "// x" >> src/main/java/com/acme/OrderService.java; git add src
check "default profile: the hook blocks an untested source change" 1 "commit blocked by the pre-commit hook" $G pre-commit --hook
python3 - "$W/.trellis/plus/plus.config.json" <<'PY3'
import json, sys
f = sys.argv[1]; d = json.load(open(f, encoding="utf8")); d["profile"] = "light"; json.dump(d, open(f, "w", encoding="utf8"), indent=2)
PY3
check "light profile: the hook only warns — an untested source change is let through" 0 "\(hook=warn, profile light\) the checks above would block this commit" $G pre-commit --hook
has "...and still prints what is wrong" "was not added/modified in this change"
reverse "the light profile makes the hook warn" 1 'light: { lintPlan: "warn", designReview: "off", manifests: "off", ocr: "warn", bugfix: "warn", hook: "warn" }' 'light: { lintPlan: "warn", designReview: "off", manifests: "off", ocr: "warn", bugfix: "warn" }' chk 0 "hook=warn, profile light" $G pre-commit --hook
git reset -q; git checkout -q -- .
export FAKE_OCR_FINDINGS_FILE="$HERE/fixtures/ocr/findings-high-low.json"
gcm() { git -c user.email=a@b -c user.name=t commit -q -m "$1" 2>&1; }          # a real commit: the hook runs
stage_ok() { echo "// $RANDOM" >> src/main/java/com/acme/OrderService.java; echo "// $RANDOM" >> src/test/java/com/acme/OrderServiceTest.java; git add src; }
unstage() { git reset -q; git checkout -q -- .; }
check "the hook is installed and executable" 0 "trellis-plus" bash -c "test -x $W/.git/hooks/pre-commit && grep -c '>>> trellis-plus >>>' $W/.git/hooks/pre-commit && cat $W/.git/hooks/pre-commit"
echo "doc" > README.md; git add README.md
check "a commit that stages no source files passes untouched" 0 - gcm docs
echo "// x" >> src/main/java/com/acme/OrderService.java; git add src
check "hook: source change without a changed test is blocked" 1 "commit blocked by the pre-commit hook" gcm nope
has "...with the reason" "was not added/modified in this change"; has "...and how to bypass" "TRELLIS_PLUS_SKIP_GATE=1 git commit"
unstage
stage_ok
check "hook: no task and tests are fine → the commit goes through, OCR is skipped with a note" 0 - gcm "no task"
LAST="$(cd "$W" && stage_ok && git -c user.email=a@b -c user.name=t commit -q -m t2 2>&1; true)"; has "...the note says the commit is not part of a Trellis task" "no in_progress task — OCR check skipped"
reverse "hook without a task skips OCR (does not block)" 1 '} else if (opts.hook) rep.note("no in_progress task' '} else if (false) rep.note("no in_progress task' chk 0 - bash -c "cd $W && echo '// $RANDOM' >> src/main/java/com/acme/OrderService.java && echo '// $RANDOM' >> src/test/java/com/acme/OrderServiceTest.java && git add src && node .trellis/plus/gate.mjs pre-commit --hook; rc=\$?; git reset -q; git checkout -q -- .; exit \$rc"
# Trellis's own bootstrap task is in_progress in every fresh project and must not count as a candidate
BS=".trellis/tasks/00-bootstrap-guidelines"; python3 -c "import json,sys; sys.exit(0 if json.load(open('$W/$BS/task.json'))['status']=='in_progress' else 1)" && ok "precondition: BASE carries 00-bootstrap-guidelines as in_progress" || bad "precondition: 00-bootstrap-guidelines is in_progress in BASE"
only_bootstrap() { env -u TRELLIS_CONTEXT_ID $G ocr 2>&1 | grep -q "active task not found"; }
chk 0 - only_bootstrap && ok "CLI: with only the bootstrap task in_progress there is no active task" || bad "CLI: with only the bootstrap task in_progress there is no active task"
reverse "the bootstrap task is not a candidate" 1 'if (/^00-bootstrap/.test(d)) continue' '' chk 0 - only_bootstrap
# one in_progress task → OCR is required
TA="$(newtask "$W" ha)"; TB="$(newtask "$W" hb)"
for t in "$TA"; do $G tier "$t" L >/dev/null; for k in implement check; do echo '{"file":".trellis/spec/backend/index.md","reason":"spec"}' >> "$W/$t/$k.jsonl"; done; done
TRELLIS_PLUS_SKIP_GATE=1 python3 .trellis/scripts/task.py start "$TA" >/dev/null 2>&1
stage_ok
check "hook: the ONLY in_progress task is used, its OCR report is required" 1 "no reviews/ocr-rN.json. Run: node .trellis/plus/gate.mjs ocr --task $TA" gcm withtask
has "...and the hook message names that task" "OCR:  node .trellis/plus/gate.mjs ocr --task $TA --run"
$G ocr --task "$TA" --run >/dev/null 2>&1; tri "$TA" 1 "- [fixed] OrderService.java:8 — [high] NPE — added a null check" "- [fixed] OrderController.java:5 — [low] x — fixed"
check "hook: with a fresh report and a complete triage the commit goes through" 0 - gcm withreport
# two in_progress tasks, no session context
for k in implement check; do echo '{"file":".trellis/spec/backend/index.md","reason":"spec"}' >> "$W/$TB/$k.jsonl"; done
TRELLIS_PLUS_SKIP_GATE=1 python3 .trellis/scripts/task.py start "$TB" >/dev/null 2>&1
python3 -c "import json; print(sorted(d['status'] for d in [json.load(open('$W/$TA/task.json')), json.load(open('$W/$TB/task.json'))]))" | grep -q "in_progress.*in_progress" && ok "precondition: two real tasks are in_progress" || bad "precondition: two real tasks are in_progress"
stage_ok; export -n TRELLIS_CONTEXT_ID
check "CLI: two in_progress tasks and no hint → refuses to guess" 1 "2 tasks are in_progress \($TA, $TB\) and nothing says which one" env -u TRELLIS_CONTEXT_ID $G ocr
reverse "never 'newest wins'" 1 'if (all.length === 1) {' 'if (all.length >= 1) {' chk 1 "2 tasks are in_progress" env -u TRELLIS_CONTEXT_ID $G ocr
check "hook: two in_progress tasks → OCR check skipped with a warning, tests still enforced" 0 "WARN  OCR check skipped: 2 tasks are in_progress" env -u TRELLIS_CONTEXT_ID node "$W/.trellis/plus/gate.mjs" pre-commit --hook
reverse "ambiguity is a warning in the hook" 1 'if (opts.hook) rep.warn(`OCR check skipped: ${m}`); else rep.error(m)' 'rep.error(m)' chk 0 "WARN  OCR check skipped" env -u TRELLIS_CONTEXT_ID node "$W/.trellis/plus/gate.mjs" pre-commit --hook
check "TRELLIS_PLUS_TASK picks the task" 1 "no reviews/ocr-rN.json. Run: node .trellis/plus/gate.mjs ocr --task $TB" env -u TRELLIS_CONTEXT_ID TRELLIS_PLUS_TASK="$TB" $G ocr
reverse "TRELLIS_PLUS_TASK" 1 'const env = process.env.TRELLIS_PLUS_TASK' 'const env = ""' chk 1 "ocr --task $TB" env -u TRELLIS_CONTEXT_ID TRELLIS_PLUS_TASK="$TB" $G ocr
check "--task beats TRELLIS_PLUS_TASK" 0 "latest report: $TA/reviews/ocr-r1.json" env -u TRELLIS_CONTEXT_ID TRELLIS_PLUS_TASK="$TB" $G ocr --task "$TA" 
check "an unknown TRELLIS_PLUS_TASK is a usage error" 2 "task directory not found: nope" env -u TRELLIS_CONTEXT_ID TRELLIS_PLUS_TASK=nope $G ocr
export TRELLIS_CONTEXT_ID=plusreg
check "the session task (TB: the last one started in this session) wins over 'ambiguous'" 1 "ocr --task $TB --run" $G ocr
reverse "the session task is consulted" 1 'if (r.status === 0 && r.stdout) {' 'if (false) {' chk 1 "ocr --task $TB --run" $G ocr
check "the pre-commit hook honours the session task too" 0 "OCR|ocr-gate" bash -c "cd $W && node .trellis/plus/gate.mjs pre-commit --hook | head -20"
unstage
# bypass
stage_ok; echo "// y" >> src/main/java/com/acme/PayServiceImpl.java; git add src
check "the hook blocks a change without a test" 1 "commit blocked" gcm blocked
check "TRELLIS_PLUS_SKIP_GATE=1 git commit bypasses the hook" 0 - env TRELLIS_PLUS_SKIP_GATE=1 git -c user.email=a@b -c user.name=t commit -q -m skip
echo "// z" >> src/main/java/com/acme/PayServiceImpl.java; git add src
check "git commit --no-verify bypasses the hook" 0 - git -c user.email=a@b -c user.name=t commit -q --no-verify -m nv
check "gate pre-commit --hook honours TRELLIS_PLUS_SKIP_GATE" 0 "TRELLIS_PLUS_SKIP_GATE is set — skipped" env TRELLIS_PLUS_SKIP_GATE=1 node "$W/.trellis/plus/gate.mjs" pre-commit --hook
reverse "skip env inside the gate" 1 'if (hook && process.env.TRELLIS_PLUS_SKIP_GATE) {' 'if (false) {' chk 0 "TRELLIS_PLUS_SKIP_GATE is set — skipped" env TRELLIS_PLUS_SKIP_GATE=1 node "$W/.trellis/plus/gate.mjs" pre-commit --hook
# nothing to gate
git reset -q; git checkout -q -- .; echo "doc2" >> README.md; git add README.md
check "pre-commit --hook with only non-source files staged: nothing to gate" 0 "nothing to gate" node "$W/.trellis/plus/gate.mjs" pre-commit --hook
reverse "hook ignores commits without source files" 1 'if (!sf.some((f) => isSource(f, cfg.ocr) || matchAny(cfg.testGate.include, f))) {' 'if (false) {' chk 0 "nothing to gate" node "$W/.trellis/plus/gate.mjs" pre-commit --hook
git reset -q; git checkout -q -- .
# the project below the git root: the hook path is relative to the repository top
R="$WORK/l8"; rm -rf "$R"; mkdir -p "$R"; cp -r "$BASE" "$R/proj"; ( cd "$R" && git init -q . && git add -A >/dev/null 2>&1 && gc -m init )
node "$TOOL/trellis-plus.mjs" apply "$R/proj" --git-hook >/dev/null 2>&1
python3 - "$R/proj/.trellis/plus/plus.config.json" <<'PY3'
import json, sys
f = sys.argv[1]; d = json.load(open(f, encoding="utf8")); d.setdefault("gates", {})["hook"] = "error"; json.dump(d, open(f, "w", encoding="utf8"), indent=2)
PY3
mkdir -p "$R/proj/src/main/java/com/acme"; printf 'package com.acme;\npublic class OrderService {\n    public Long create(String no) {\n        return 1L;\n    }\n}\n' > "$R/proj/src/main/java/com/acme/OrderService.java"
( cd "$R" && git add -A >/dev/null 2>&1 && gc -m java ); echo "// e" >> "$R/proj/src/main/java/com/acme/OrderService.java"; ( cd "$R" && git add -A )
LAST="$(cd "$R" && git -c user.email=a@b -c user.name=t commit -q -m sub 2>&1)"; RC=$?; exit_is "project below the git root: the hook (run from the repo top) blocks a Service without a test" 1; has "...naming the right file" "proj/src/main/java/com/acme/OrderService.java|src/main/java/com/acme/OrderService.java"
unset FAKE_OCR_FINDINGS_FILE
fi

############################################################################################################
if want M; then
echo "== M. shipped assets: reviewer agent, token budget of the workflow blocks, samples, no stale references"
AG="$TOOL/assets/agents/plus-design-reviewer.md"
[ "$(ls "$TOOL/assets/agents" | tr '\n' ' ')" = "plus-design-reviewer.md " ] && ok "exactly one reviewer agent is shipped (no accuracy/coverage/impact trio)" || bad "exactly one reviewer agent is shipped"
agent_ok() { local f="$1"; head -1 "$f" | grep -q '^---$' && ! grep -q '^model:' "$f" && grep -q 'Recursion Guard' "$f" \
  && for k in 需求覆盖矩阵 问题清单 假设清单 需人工确认 已检查 '^阻塞：<' '^轮次：<' '^需人工确认：<' 'design-review.md' 'Round: 1' 'Max 1 round' '<!-- trellis-hook-injected -->'; do grep -qE -- "$k" "$f" || { echo "missing: $k"; return 1; }; done \
  && ! grep -qE '\[(需求文档|设计文档|代码).*(路径|目录)\]' "$f"; }
check "reviewer agent: frontmatter, no model:, recursion guard, the five output parts, header lines, max 1 round, dual-mode hook marker, no unreplaced [路径] placeholders" 0 - agent_ok "$AG"
cp "$AG" "$WORK/agent.bad"; edit "$WORK/agent.bad" "mode: subagent" $'mode: subagent\nmodel: some-model'
check "reverse: an agent that pins a model is rejected" 1 - agent_ok "$WORK/agent.bad"
cp "$AG" "$WORK/agent.bad2"; edit "$WORK/agent.bad2" "需人工确认：<需人工确认一节的条数>" "（头部被删）"
check "reverse: an agent without the 需人工确认 header line is rejected" 1 "missing: \^需人工确认：<" agent_ok "$WORK/agent.bad2"
# token budget of the per-project workflow blocks (v1.1: 9511 bytes) and the per-turn breadcrumbs (checked in A)
wf_bytes() { cat "$1/assets/workflow/index.md" "$1/assets/workflow/phase1.md" "$1/assets/workflow/phase2.md" | wc -c | tr -d ' '; }
wf_budget() { [ "$(wf_bytes "$1")" -le 8000 ]; }
LAST="$(wf_bytes "$TOOL")"; has "workflow blocks total $LAST bytes (v1.1: 9511)" "^[0-9]+$"
check "workflow blocks stay within 8000 bytes (regression line for the token goal; raised from 7000 for the bugfix flow)" 0 - wf_budget "$TOOL"
sec3_clean() { local d="$1" f
  for f in "$d/assets/plus/templates/design.md" "$d/assets/spec/plus-doc-samples/design.md"; do
    sed -n '/^## 3 /,/^## 4 /p' "$f" | grep -qE '^\| 方案 \|' && return 1
    sed -n '/^## 3 /,/^## 4 /p' "$f" | grep -q '方案摘要' || return 1
  done; return 0; }
chk 0 - sec3_clean "$TOOL" && ok "design template and sample: 整体方案 holds only the chosen solution (no alternatives table)" || bad "design template/sample 整体方案 has no alternatives table"
reverse_file "template 整体方案 has no table" assets/plus/templates/design.md 1 '- 方案摘要：【填写：三五句话说清本次采用的方案】

' '- 方案摘要：【填写：三五句话说清本次采用的方案】

| 方案 | 优点 | 缺点 | 结论 |
| --- | --- | --- | --- |
| A | x | y | 采用 |

' sec3_clean
reverse_file "sample 整体方案 has no table" assets/spec/plus-doc-samples/design.md 1 '## 3 整体方案

' '## 3 整体方案

| 方案 | 优点 | 缺点 | 结论 |
| --- | --- | --- | --- |
| A | x | y | 采用 |

' sec3_clean
wf_text() { local f="$1/assets/workflow"
  grep -q 'Overrides `trellis-brainstorm`: in 1.1 do NOT write design.md / implement.md' "$f/index.md" && grep -q 'if absent or declined, skip it' "$f/index.md" \
  && grep -q 'Do NOT edit yet' "$f/phase1.md" && grep -q 'only after they confirm' "$f/phase2.md" && grep -q 'Fixing, then updating the triage, is enough: no rerun' "$f/phase2.md" \
  && grep -q -- '`--force` needs `--reason`' "$f/phase2.md"; }
chk 0 - wf_text "$TOOL" && ok "workflow text: brainstorm override, optional /grill-me, list-then-confirm for review and OCR, fix+triage needs no rerun, --force needs a reason" || bad "workflow text for this version"
reverse_file "workflow: brainstorm override" assets/workflow/index.md 1 'Overrides `trellis-brainstorm`: in 1.1' 'Note: in 1.1' wf_text
reverse_file "workflow: grill-me is optional" assets/workflow/index.md 1 'if absent or declined, skip it' 'always ask the user to run it' wf_text
reverse_file "workflow: review lists before editing" assets/workflow/phase1.md 1 'Do NOT edit yet' 'Edit at once' wf_text
reverse_file "workflow: OCR lists before editing" assets/workflow/phase2.md 1 'only after they confirm' 'at once' wf_text
reverse_file "workflow: fix + triage needs no rerun" assets/workflow/phase2.md 1 'Fixing, then updating the triage, is enough: no rerun.' 'Fixing needs a rerun.' wf_text
reverse_file "workflow: --force needs a reason" assets/workflow/phase2.md 1 '`--force` needs `--reason`' '`--force` is fine' wf_text
mkdir -p "$WORK/fat/assets/workflow"; cp "$TOOL"/assets/workflow/*.md "$WORK/fat/assets/workflow/"; python3 -c "print('x'*3000)" >> "$WORK/fat/assets/workflow/phase1.md"
check "reverse: bloated workflow blocks are rejected" 1 - wf_budget "$WORK/fat"
# Phase 1 flow: one step per line, in execution order, and it says outright that the ids are not a sequence
flow_ok() { python3 - "$1" <<'PY2'
import re, sys
t = open(sys.argv[1], encoding="utf8").read(); a = t.index("Phase 1 (M/L)"); b = t.index("Phase 2:")
blk = t[a:b]; ids = re.findall(r"^  (1\.\d) ", blk, re.M)
ok = ids == ["1.0", "1.2", "1.1", "1.6", "1.7", "1.3"] and "NOT a sequence" in blk and "→" not in blk
print("steps:", ids, "| not-a-sequence note:", "NOT a sequence" in blk, "| no arrow chain:", "→" not in blk)
sys.exit(0 if ok else 1)
PY2
}
check "workflow index: Phase 1 lists 1.0, 1.2, 1.1, 1.6, 1.7, 1.3 one per line, says the ids are not a sequence, no arrow chain" 0 "steps: \['1.0', '1.2', '1.1', '1.6', '1.7', '1.3'\]" flow_ok "$TOOL/assets/workflow/index.md"
sed 's/NOT a sequence/a sequence/' "$TOOL/assets/workflow/index.md" > "$WORK/index.nonote"; check "reverse: the flow without the 'not a sequence' note is rejected" 1 "not-a-sequence note: False" flow_ok "$WORK/index.nonote"
python3 - "$TOOL/assets/workflow/index.md" "$WORK/index.arrow" <<'PY2'
import sys
t = open(sys.argv[1], encoding="utf8").read(); t = t.replace("  1.6 [new session]", "  → 1.6 [new session]", 1).replace("  1.0 create", "  1.1 create", 1); open(sys.argv[2], "w", encoding="utf8").write(t)
PY2
check "reverse: a flow with wrong order / an arrow chain is rejected" 1 "steps:" flow_ok "$WORK/index.arrow"
# samples and templates
lines_ok() { for f in "$@"; do [ "$(wc -l < "$f")" -le 150 ] || { echo "$f too long"; return 1; }; done; }
check "golden samples are <= 150 lines each" 0 - lines_ok "$SAMPLE/prd.md" "$SAMPLE/design.md"
python3 -c "print('\n' * 160)" > "$WORK/long.md"; check "reverse: a 160-line sample is rejected" 1 "too long" lines_ok "$WORK/long.md"
tpl_ok() { for f in prd design implement code-map; do [ -s "$1/assets/plus/templates/$f.md" ] || return 1; done; [ ! -e "$1/assets/plus/templates/alignment.md" ]; }
check "the four templates exist and the v1.1 alignment template is gone" 0 - tpl_ok "$TOOL"
impl_slim() { local f="$1"; [ "$(wc -c < "$f")" -le 1500 ] && ! grep -qE '验证命令|回滚点|手工验证|提交前验证|Given' "$f"; }
check "implement template is slim: <= 1500 bytes, no per-step test prose / verification command / rollback / manual checklist / pre-commit section" 0 - impl_slim "$TOOL/assets/plus/templates/implement.md"
cp "$TOOL/assets/plus/templates/implement.md" "$WORK/impl.fat"; printf -- '- 验证命令：`mvn -q test`\n- 回滚点：只回退本文件\n' >> "$WORK/impl.fat"
check "reverse: a template with 验证命令 / 回滚点 is rejected" 1 - impl_slim "$WORK/impl.fat"
python3 -c "print('x' * 2000)" >> "$WORK/impl.fat"; cp "$TOOL/assets/plus/templates/implement.md" "$WORK/impl.big"; python3 -c "print('x' * 2000)" >> "$WORK/impl.big"
check "reverse: an oversized template is rejected" 1 - impl_slim "$WORK/impl.big"
check "the lint fixture (a valid plan without 预期 column / per-step extras) is slim as well" 0 - impl_slim "$HERE/fixtures/lint/implement.md"
# skills
skills_ok() { for sk in plus-draft plus-test-gate plus-ocr-review; do f="$1/assets/skills/$sk/SKILL.md"; head -1 "$f" | grep -q '^---$' && grep -q "^name: $sk$" "$f" && grep -q '^description: ' "$f" || { echo "bad skill $sk"; return 1; }; done
  [ ! -e "$1/assets/skills/plus-align" ] && [ ! -e "$1/assets/skills/plus-planning-depth" ] && ! grep -q "tier S that changes a Service/Controller fails" "$1/assets/skills/plus-test-gate/SKILL.md"; }
check "skills: plus-draft / plus-test-gate / plus-ocr-review with frontmatter; S-tier no longer fails in plus-test-gate; old skills gone" 0 - skills_ok "$TOOL"
# stale references to removed concepts
stale_refs() { grep -rnE 'alignment\.md|plus-align|plus-planning-depth|plus-design-accuracy|plus-req-coverage|plus-impact-analysis|__ALIGN_SKILL__|design-review-rubric|REQ-[0-9]|DES-[0-9]|\bIMP-[0-9]|step 1\.8|idMode' "$1/assets/workflow" "$1/assets/skills" "$1/assets/agents" "$1/assets/spec" "$1/assets/patches" "$1/assets/plus/templates" "$1/assets/plus/plus.config.json" | grep -v 'v1\.x key'; [ $? -eq 1 ]; }
check "no stale references to v1.1 concepts in the shipped assets" 0 - stale_refs "$TOOL"
mkdir -p "$WORK/stale"; cp -r "$TOOL/assets" "$WORK/stale/"; echo "see plus-align" >> "$WORK/stale/assets/skills/plus-draft/SKILL.md"
check "reverse: a leftover reference is detected" 1 "plus-align" stale_refs "$WORK/stale"
# agent patches
for k in implement check; do LAST="$(cat "$TOOL/assets/patches/agent-$k.md")"; has "agent patch $k: tells the sub-agent where the task is (Active task) and what to run (static test gate)" "node ./.trellis/plus/gate.mjs test --task <TASK_DIR>"; done
# one formal `test --run` per task: the sub-agents only run the static check
norun() { ! grep -q 'gate.mjs test --task <TASK_DIR> --run' "$1"; }
check "implement agent patch does not run the formal test --run (static check only)" 0 - norun "$TOOL/assets/patches/agent-implement.md"
check "check agent patch does not run the formal test --run (static check only)" 0 - norun "$TOOL/assets/patches/agent-check.md"
printf 'x `node ./.trellis/plus/gate.mjs test --task <TASK_DIR> --run` y\n' > "$WORK/patch.dup"; check "reverse: a patch that runs test --run again is rejected" 1 - norun "$WORK/patch.dup"
LAST="$(cat "$TOOL"/assets/workflow/*.md | grep -c 'test --task {TASK_DIR} --run')"; has "the workflow runs the formal test --run exactly once (2.4)" "^1$"
once_only() { [ "$(cat "$1"/*.md | grep -c 'test --task {TASK_DIR} --run')" = "1" ]; }
mkdir -p "$WORK/wfdup"; cp "$TOOL"/assets/workflow/*.md "$WORK/wfdup/"; echo 'node ./.trellis/plus/gate.mjs test --task {TASK_DIR} --run' >> "$WORK/wfdup/phase1.md"; check "reverse: a second test --run in the workflow is rejected" 1 - once_only "$WORK/wfdup"
nopc() { ! grep -q 'pre-commit --task <TASK_DIR> --run' "$1"; }
check "plus-ocr-review does not tell the agent to run the tests a second time before commit" 0 - nopc "$TOOL/assets/skills/plus-ocr-review/SKILL.md"
printf 'x pre-commit --task <TASK_DIR> --run y\n' > "$WORK/skill.dup"; check "reverse: a skill that re-runs tests at pre-commit is rejected" 1 - nopc "$WORK/skill.dup"
no17lint() { ! grep -q 'Then `GATE lint-plan' "$1"; }
check "1.7 does not tell the agent to re-run lint-plan by hand (1.4 re-checks)" 0 - no17lint "$TOOL/assets/workflow/phase1.md"
printf 'Then `GATE lint-plan {TASK_DIR}`.\n' > "$WORK/p1.dup"; check "reverse: a repeated manual lint-plan in 1.7 is rejected" 1 - no17lint "$WORK/p1.dup"
# installed state after apply: patched agents + skills present
mkproj "$WORK/m"; for f in .opencode/agents/trellis-implement.md .opencode/agents/trellis-check.md; do grep -q "trellis-plus" "$W/$f" && ok "apply --all patched $f" || bad "apply --all patched $f"; done
for sk in plus-draft plus-test-gate plus-ocr-review; do [ -f "$W/.opencode/skills/$sk/SKILL.md" ] && ok "installed skill $sk" || bad "installed skill $sk"; done
command_ok() { f="$1/.opencode/commands/plus-grill-design.md"; head -1 "$f" | grep -q '^---$' && grep -q '^description: ' "$f" && grep -q 'ONE question at a time' "$f" && grep -q 'Never touch code' "$f" && [ "$(wc -l < "$f")" -le 40 ]; }
check "installed command /plus-grill-design: description, one question at a time, no code edits, <= 40 lines" 0 - command_ok "$W"
cp -r "$W" "$WORK/mbad"; edit "$WORK/mbad/.opencode/commands/plus-grill-design.md" "Never touch code." "Edit code as needed."
check "reverse: a command that may edit code is rejected" 1 - command_ok "$WORK/mbad"
[ -f "$W/.opencode/agents/plus-design-reviewer.md" ] && [ -f "$W/.trellis/spec/guides/plus-doc-samples/design.md" ] && [ -f "$W/.trellis/spec/guides/plus-testing-guide.md" ] && ok "installed reviewer agent, doc samples and the testing guide" || bad "installed reviewer agent, doc samples and the testing guide"
fi

############################################################################################################
if want N; then
echo "== N. gate switches: profile / gates.<name> = error | warn | off, \`gate gates\`"
mkproj "$WORK/n"; cd "$W"
setcfg() { python3 - "$W/.trellis/plus/plus.config.json" "$1" <<'PY2'
import json, sys
f = sys.argv[1]; d = json.load(open(f, encoding="utf8")); d.pop("profile", None); d.pop("gates", None); d.update(json.loads(sys.argv[2])); json.dump(d, open(f, "w", encoding="utf8"), indent=2)
PY2
}
cp "$W/.trellis/plus/plus.config.json" "$WORK/n.cfg"
T="$(mkplan sw L)"
check "gates lists all 8 gates; the default profile is standard" 0 "profile: standard" $G gates
LAST="$($G gates 2>&1)"; [ "$(echo "$LAST" | grep -cE '^  [a-zA-Z]+ +error ')" = "6" ] && [ "$(echo "$LAST" | grep -cE '^  designReview +warn ')" = "1" ] && [ "$(echo "$LAST" | grep -cE '^  manifests +off ')" = "1" ] && ok "...standard: 6 gates error (incl. hook & bugfix), designReview warn, manifests off" || { bad "...standard: 6 gates error (incl. hook & bugfix), designReview warn, manifests off"; show; }
std_manifests_off() { setcfg '{"profile":"standard"}'; local o; o="$($G gates 2>&1)"; setcfg '{}'; echo "$o" | grep -qE '^  manifests +off '; }
reverse "standard profile skips manifests" 1 'standard: { designReview: "warn", manifests: "off" },' 'standard: { designReview: "warn", manifests: "warn" },' chk 0 - std_manifests_off
std_hook_error() { setcfg '{"profile":"standard"}'; local o; o="$($G gates 2>&1)"; setcfg '{}'; echo "$o" | grep -qE '^  hook +error '; }
check "standard profile: the git hook is error (blocks commits)" 0 - std_hook_error
reverse "standard profile keeps the hook as error" 1 'standard: { designReview: "warn", manifests: "off" },' 'standard: { designReview: "warn", manifests: "off", hook: "warn" },' chk 0 - std_hook_error
light_hook_warn() { setcfg '{"profile":"light"}'; local o; o="$($G gates 2>&1)"; setcfg '{}'; echo "$o" | grep -qE '^  hook +warn '; }
check "light profile: the git hook is warn" 0 - light_hook_warn
strict_hook_error() { setcfg '{"profile":"strict"}'; local o; o="$($G gates 2>&1)"; setcfg '{}'; echo "$o" | grep -qE '^  hook +error '; }
check "strict profile: the git hook blocks" 0 - strict_hook_error
setcfg '{}' # no profile key: the default comes from gate.mjs itself
reverse "default profile is standard" 1 'profile: "standard",' 'profile: "strict",' chk 0 "profile: standard" $G gates
setcfg '{"profile":"strict"}'; LAST="$($G gates 2>&1)"; [ "$(echo "$LAST" | grep -cE '^  [a-zA-Z]+ +error ')" = "8" ] && ok "...strict: exactly 8 gate lines with mode error" || { bad "...strict: exactly 8 gate lines with mode error"; show; }
setcfg '{}'
has "...and says what can never be switched off" "Always on, not switchable"
setcfg '{"profile":"light","gates":{"ocr":"error"}}'; LAST="$($G gates 2>&1)"; has "light profile: designReview off, source shown" "designReview +off +\[profile light\]"; has "...an explicit gates.ocr beats the profile" "ocr +error +\[gates.ocr\]"
setcfg '{}'
# lint-plan under each switch (a plan with a placeholder)
printf '\n【填写：补充说明】\n' >> "$W/$T/design.md"
check "strict: a placeholder in design.md blocks lint-plan" 1 "unresolved placeholder" $G lint-plan "$T"
setcfg '{"gates":{"lintPlan":"warn"}}'
check "gates.lintPlan=warn: the same finding is a warning, exit 0" 0 "WARN  \(gates.lintPlan=warn, would block otherwise\) design.md:[0-9]+ unresolved placeholder" $G lint-plan "$T"
reverse "warn demotes errors to warnings" 1 'if (gateMode(cfg, name) === "warn" && rep.errors.length) {' 'if (false) {' chk 0 "gates.lintPlan=warn" $G lint-plan "$T"
setcfg '{"profile":"light"}'
check "profile light: lintPlan is warn" 0 "gates.lintPlan=warn" $G lint-plan "$T"
setcfg '{"profile":"light","gates":{"lintPlan":"error"}}'
check "an explicit gates.lintPlan=error beats profile light" 1 "unresolved placeholder" $G lint-plan "$T"
reverse "gates.<name> overrides the profile" 1 'if (cfg.gates && cfg.gates[name]) return' 'if (false) return' chk 1 "unresolved placeholder" $G lint-plan "$T"
setcfg '{"gates":{"lintPlan":"off"}}'
check "gates.lintPlan=off: not run, one note" 0 "skipped: lintPlan is off \(gates.lintPlan\)" $G lint-plan "$T"
reverse "off skips the gate" 1 'if (gateMode(cfg, name) === "off") return skippedReport(title, name)' 'if (false) return skippedReport(title, name)' chk 0 "skipped: lintPlan is off" $G lint-plan "$T"
setcfg '{"profile":"strict"}'; sedi '$d' "$W/$T/design.md"; sedi '$d' "$W/$T/design.md"
# design-review (L) missing report
check "strict: an L task without a review report fails design-review" 1 "reviews/design-review.md missing" $G design-review "$T"
setcfg '{"gates":{"designReview":"off"}}'
check "gates.designReview=off: skipped" 0 "skipped: designReview is off" $G design-review "$T"
setcfg '{"gates":{"designReview":"warn"}}'
check "gates.designReview=warn: shown as a warning" 0 "WARN  \(gates.designReview=warn, would block otherwise\) reviews/design-review.md missing" $G design-review "$T"
# pre-start (the hard gate behind task.py start) honours the switches
setcfg '{"profile":"strict"}'
check "pre-start strict: the missing review blocks" 1 "reviews/design-review.md missing" $G pre-start "$T"
setcfg '{}'
check "pre-start with the DEFAULT profile (standard): a missing review is a warning, start is allowed" 0 "gates.designReview=warn" $G pre-start "$T"
reverse "default profile reaches pre-start" 1 'profile: "standard",' 'profile: "strict",' chk 0 "gates.designReview=warn" $G pre-start "$T"
setcfg '{"profile":"standard"}'
check "pre-start profile standard: designReview is a warning, start is allowed" 0 "gates.designReview=warn" $G pre-start "$T"
LAST="$($G pre-start "$T" 2>&1)"; has "...and manifests is skipped in standard" "skipped: manifests is off \(profile standard\)"
reverse "pre-start applies the switches" 1 'reps.push(runGate("designReview", cfg, "design-review", () => designReview(taskDir, cfg, ti)))' 'reps.push(designReview(taskDir, cfg, ti))' chk 0 "gates.designReview=warn" $G pre-start "$T"
setcfg '{"profile":"light"}'
check "pre-start profile light: design review and manifests are skipped" 0 "skipped: designReview is off \(profile light\)" $G pre-start "$T"
LAST="$($G pre-start "$T" 2>&1)"; has "...manifests skipped as well" "skipped: manifests is off \(profile light\)"
setcfg '{}'
# align
printf '%s\n' "$(sed 's/对齐状态：已对齐/对齐状态：未对齐/' "$W/$T/prd.md")" > "$WORK/prd.un"; cp "$W/$T/prd.md" "$WORK/prd.ok"; cp "$WORK/prd.un" "$W/$T/prd.md"
check "strict: 未对齐 blocks align" 1 "对齐状态 is 未对齐" $G align "$T"
setcfg '{"gates":{"align":"off"}}'
check "gates.align=off: skipped" 0 "skipped: align is off" $G align "$T"
setcfg '{"gates":{"align":"warn"}}'
check "gates.align=warn: a warning" 0 "gates.align=warn, would block otherwise\) prd.md: 对齐状态 is 未对齐" $G align "$T"
cp "$WORK/prd.ok" "$W/$T/prd.md"; setcfg '{}'
# status follows the switches
setcfg '{"gates":{"designReview":"off"}}'
check "status: a skipped gate counts as passed (next step moves on)" 0 "✓ design-review" $G status "$T"
setcfg '{}'
# ocr off: ocr is not even called
export FAKE_OCR_LOG="$WORK/ocr-n.log"; : > "$FAKE_OCR_LOG"; setcfg '{"gates":{"ocr":"off"}}'
check "gates.ocr=off: --run does not call ocr" 0 "skipped: ocr is off" $G ocr --task "$T" --run
[ ! -s "$FAKE_OCR_LOG" ] && ok "...and the fake ocr log is empty" || bad "...and the fake ocr log is empty"
reverse "ocr off really skips the call" 1 'if (gateMode(cfg, name) === "off") return skippedReport(title, name)' 'if (false) return skippedReport(title, name)' chk 0 "skipped: ocr is off" $G ocr --task "$T" --run
setcfg '{}'
# validation: a typo must not silently mean "everything on"
setcfg '{"gates":{"lintplan":"warn"}}'; check "an unknown gate name is a usage error (exit 2)" 2 "gates.lintplan is unknown" $G gates
setcfg '{"gates":{"align":"maybe"}}'; check "an invalid mode is a usage error (exit 2)" 2 'gates.align = "maybe" is invalid' $G gates
setcfg '{"profile":"loose"}'; check "an unknown profile is a usage error (exit 2)" 2 'profile "loose" is unknown' $G gates
reverse "config validation" 1 '  checkGates(cfg)
  return cfg' '  return cfg' chk 2 "is unknown" $G gates
setcfg '{}'; check "restored: default config is valid" 0 "profile: standard" $G gates
# test gate / hook on the Java scenario
fresh "$WORK/n2"; node "$TOOL/trellis-plus.mjs" apply "$WORK/n2" --all >/dev/null 2>&1
( cd "$WORK/n2" && git add -A >/dev/null 2>&1 && gc -m plus ); bash "$HERE/mkjava.sh" "$WORK/n2" yes >/dev/null; use "$WORK/n2"; cd "$W"
cp "$W/.trellis/plus/plus.config.json" "$WORK/n2.cfg"; T="$(newtask "$W" nt)"
check "strict: the Java scenario (untested controller) fails the test gate" 1 "no unit test found" $G test --task "$T"
setcfg '{"gates":{"test":"warn"}}'
check "gates.test=warn: findings become warnings, exit 0" 0 "gates.test=warn, would block otherwise\) .*OrderController.java" $G test --task "$T"
reverse "test gate honours warn" 1 '        const r = testGate(t, cfg, { base: opts.base, staged: !!opts.staged })
        reps.push(applyMode(r.rep, cfg, "test"))' '        const r = testGate(t, cfg, { base: opts.base, staged: !!opts.staged })
        reps.push(r.rep)' chk 0 "gates.test=warn" $G test --task "$T"
setcfg '{"gates":{"test":"off"}}'
check "gates.test=off: skipped" 0 "skipped: test is off" $G test --task "$T"
reverse "test off skips the gate" 2 'if (gateMode(cfg, "test") === "off") reps.push(skippedReport("test-gate", "test"))' 'if (false) reps.push(skippedReport("test-gate", "test"))' chk 0 "skipped: test is off" $G test --task "$T"
setcfg '{"gates":{"test":"off","ocr":"off"}}'
check "pre-commit (CLI) with gates.test=off skips the test gate" 0 "skipped: test is off" $G pre-commit --task "$T"
reverse "pre-commit honours test off" 2 'if (gateMode(cfg, "test") === "off") reps.push(skippedReport("test-gate", "test"))' 'if (false) reps.push(skippedReport("test-gate", "test"))' chk 0 "skipped: test is off" $G pre-commit --task "$T"
setcfg '{}'
check "default profile (standard): staged untested controller blocks" 1 "commit blocked by the pre-commit hook" $G pre-commit --hook
setcfg '{"profile":"light"}'
check "light profile: the hook warns and lets the commit through" 0 "\(hook=warn, profile light\)" $G pre-commit --hook
setcfg '{"profile":"strict"}'
check "strict profile: staged untested controller blocks" 1 "commit blocked by the pre-commit hook" $G pre-commit --hook
setcfg '{"gates":{"hook":"error"}}'
check "gates.hook=error: staged untested controller blocks" 1 "commit blocked by the pre-commit hook" $G pre-commit --hook
setcfg '{"gates":{"hook":"warn"}}'
check "gates.hook=warn: the hook prints what would block and lets the commit through" 0 "\(hook=warn, gates.hook\) the checks above would block this commit" $G pre-commit --hook
reverse "hook warn lets the commit through" 1 'if (code && hook && gateMode(cfg, "hook") === "warn") {' 'if (false) {' chk 0 "hook=warn, gates.hook" $G pre-commit --hook
setcfg '{"gates":{"hook":"off"}}'
check "gates.hook=off: the hook is skipped" 0 "the hook is off \(gates.hook\)" $G pre-commit --hook
reverse "hook off skips" 1 'if (hook && gateMode(cfg, "hook") === "off") {' 'if (false) {' chk 0 "the hook is off" $G pre-commit --hook
cp "$WORK/n2.cfg" "$W/.trellis/plus/plus.config.json"
fi

############################################################################################################
if want P; then
echo "== P. full-stack: one shared PRD on the parent, design + implement per child task"
mkproj "$WORK/p"; cd "$W"
PT="$(newtask "$W" fs)"; $G tier "$PT" L --reason "regression: full stack" >/dev/null
cp "$SAMPLE/prd.md" "$W/$PT/prd.md"
mkchild() { ( cd "$W" && python3 .trellis/scripts/task.py create "$1" --slug "$1" --parent "$PT" --description "child" >/dev/null 2>&1 ); ls -d "$W"/.trellis/tasks/*-"$1" | sed "s#^$W/##"; }
CB="$(mkchild fsb)"; CF="$(mkchild fsf)"
check "a child task inherits the parent's tier" 0 "tier: L .*inherited from parent" $G tier "$CB"
reverse "tier inheritance" 1 'if (TIERS.includes(pt)) return {' 'if (false) return {' chk 0 "inherited from parent" $G tier "$CB"
check "seed on the parent with children creates the prd only" 0 "Next:" $G seed "$PT"
[ ! -f "$W/$PT/design.md" ] && ok "...no design.md / implement.md on the parent" || bad "parent got a design.md"
check "seed on a child creates design + implement and a pointer prd.md" 0 "prd.md is a pointer to the parent's shared PRD" $G seed "$CB"
[ -f "$W/$CB/design.md" ] && [ -f "$W/$CB/implement.md" ] && ok "...design.md and implement.md exist in the child" || bad "child design/implement missing"
run grep -c "$PT/prd.md" "$W/$CB/implement.jsonl" "$W/$CB/check.jsonl"; has "...the parent's prd.md is registered in implement.jsonl" "implement.jsonl:1"; has "...and in check.jsonl" "check.jsonl:1"
check "seed twice does not duplicate the manifest entry" 0 "Next:" $G seed "$CB"
run grep -c "$PT/prd.md" "$W/$CB/implement.jsonl"; has "...(still exactly one entry)" "^1$"
check "align on a child checks the parent's PRD" 0 "inherited from the parent task" $G align "$CB"
reverse "child reads the parent's PRD" 1 'if (par && !/^对齐状态[:：]/m.test(stripComments(read(own) ?? ""))) {' 'if (false) {' chk 0 "inherited from the parent task" $G align "$CB"
# the backend child covers R1 and R3, the frontend child only R2
cp "$SAMPLE/design.md" "$W/$CB/design.md"; cp "$FX/implement.md" "$W/$CB/implement.md"; mkdir -p "$W/$CB/research" "$W/$CF/research"; cp "$FX/code-map.md" "$W/$CB/research/code-map.md"; cp "$FX/code-map.md" "$W/$CF/research/code-map.md"
python3 - "$W/$CB/design.md" <<'PY5'
import sys
f = sys.argv[1]; s = open(f, encoding="utf8").read()
s = s.replace("| R2 | OrderController | OrderControllerTest#post_duplicate_returns409 |\n", "")
open(f, "w", encoding="utf8").write(s)
PY5
check "child lint-plan: warns about a requirement no child covers yet (R2)" 0 "WARN  requirement\(s\) not yet in the 覆盖矩阵 of any child task.*R2" $G lint-plan "$CB"
reverse "family coverage hint" 1 'if (missing.length) rep[level](' 'if (false) rep[level](' chk 0 "not yet in the 覆盖矩阵 of any child" $G lint-plan "$CB"
cp "$SAMPLE/design.md" "$W/$CF/design.md"; cp "$FX/implement.md" "$W/$CF/implement.md"
python3 - "$W/$CF/design.md" <<'PY6'
import sys
f = sys.argv[1]; s = open(f, encoding="utf8").read()
s = s.replace("| R1 | OrderService | OrderServiceTest#create_duplicate_throws |\n", "").replace("| R3 | OrderService | OrderServiceTest#create_null_throws |\n", "")
open(f, "w", encoding="utf8").write(s)
PY6
run $G lint-plan "$CB"; hasnt "once both children are drafted, no uncovered requirement is reported" "not yet in the 覆盖矩阵"
check "a child 覆盖矩阵 citing no requirement fails" 1 "覆盖矩阵 cites no requirement" env TRELLIS_PLUS_X=1 bash -c "cd '$W' && python3 - '$W/$CF/design.md' <<'PY7'
import sys,re
f = sys.argv[1]; s = open(f, encoding='utf8').read()
a = s.index('## 10 覆盖矩阵'); b = s.index('上线检查：')
open(f, 'w', encoding='utf8').write(s[:a] + '## 10 覆盖矩阵与上线检查\n\n| 需求 | 模块 | 测试 |\n| --- | --- | --- |\n| 无 | x | y |\n\n' + s[b:])
PY7
node .trellis/plus/gate.mjs lint-plan '$CF'"
cp "$SAMPLE/design.md" "$W/$CF/design.md"
python3 - "$W/$CF/design.md" <<'PY6'
import sys
f = sys.argv[1]; s = open(f, encoding="utf8").read()
s = s.replace("| R1 | OrderService | OrderServiceTest#create_duplicate_throws |\n", "").replace("| R3 | OrderService | OrderServiceTest#create_null_throws |\n", "")
open(f, "w", encoding="utf8").write(s)
PY6
check "parent lint-plan: design/implement live in the children" 0 "parent task with 2 child task\(s\)" $G lint-plan "$PT"
check "matrix on the parent prints the whole family" 0 "\| R2 \| .*OrderController" $G matrix "$PT"
fi

if want Q; then
echo "== Q. install: pinned Trellis init + apply --all + doctor (fake trellis / npx, no network)"
QPATH="$HERE/fake-trellis:$PATH"
QLOG="$WORK/q.log"
export FAKE_TRELLIS_BASE="$BASE"
qi() { env PATH="$QPATH" FAKE_TRELLIS_LOG="$QLOG" "$@"; }       # run with the fake trellis/npx first on PATH
INST="node $TOOL/trellis-plus.mjs install"

# --- dry-run plans only
QD="$WORK/q-dry"; mkdir -p "$QD"; : > "$QLOG"
check "dry-run on an empty dir prints the init plan" 0 "plan: .*init --opencode -u luke -y" qi $INST "$QD" -u luke --dry-run
[ -z "$(ls -A "$QD")" ] && ok "dry-run creates nothing" || bad "dry-run creates nothing"
grep -q " init" "$QLOG" && { bad "dry-run never runs init (the read-only --version probe is fine)"; cat "$QLOG"; } || ok "dry-run never runs init (the read-only --version probe is fine)"

# --- no developer name: refused with a clear message (HOME without git config, no env)
QN="$WORK/q-noname"; mkdir -p "$QN"; mkdir -p "$WORK/nohome"
check "no developer name -> exit 2 with the hint" 2 "developer name is required" env -u TRELLIS_DEVELOPER HOME="$WORK/nohome" GIT_CONFIG_NOSYSTEM=1 PATH="$QPATH" $INST "$QN"
check "...the same call with -u works" 0 "Installed: Trellis 0.6.17" qi $INST "$QN" -u luke

# --- fresh project via the (pinned) global trellis; -u before and after the path
QF="$WORK/q-fresh"; mkdir -p "$QF"; : > "$QLOG"
check "install on an empty dir: init + apply --all + doctor" 0 "Installed: Trellis 0.6.17 \+ trellis-plus $TVER_RE" qi $INST -u luke "$QF"
has "...the project path is the directory, not the -u value" "project: $QF "
grep -q "init --opencode -u luke -y" "$QLOG" && ok "init got --opencode -u luke -y" || { bad "init got --opencode -u luke -y"; cat "$QLOG"; }
grep -q "^npx" "$QLOG" && bad "pinned global trellis is used, npx is not" || ok "pinned global trellis is used, npx is not"
for f in .trellis/plus/gate.mjs .opencode/agents/plus-design-reviewer.md; do [ -f "$QF/$f" ] && ok "installed $f" || bad "installed $f"; done
grep -q "trellis-plus" "$QF/.trellis/scripts/task.py" && ok "task.py hard gate patched (--all)" || bad "task.py hard gate patched (--all)"
check "doctor agrees after install" 0 "everything in place" node "$TOOL/trellis-plus.mjs" doctor "$QF"
check "install again is idempotent" 0 "0 created, 0 updated" qi $INST "$QF"
[ "$(grep -c '^trellis init' "$QLOG")" = 1 ] && ok "second install did not run init again" || bad "second install did not run init again"
check "no git repo: warns that the hook was skipped" 0 "pre-commit hook was skipped" qi $INST "$QF"
check "existing project also honours --git-init" 0 "Installed" qi $INST "$QF" --git-init
[ -x "$QF/.git/hooks/pre-commit" ] && ok "...and installs the hook on the existing project" || bad "...and installs the hook on the existing project"
QG="$WORK/q-git"; mkdir -p "$QG"
check "--git-init creates the repo so the hook is installed" 0 "Installed" qi $INST "$QG" -u luke --git-init
[ -x "$QG/.git/hooks/pre-commit" ] && ok "pre-commit hook exists after --git-init" || bad "pre-commit hook exists after --git-init"
grep -q "trellis-plus:begin:rules" "$QG/AGENTS.md" && ok "install writes the coding rules to AGENTS.md" || bad "install writes the coding rules to AGENTS.md"

# --- init failure: nothing patched
QX="$WORK/q-fail"; mkdir -p "$QX"
check "init failure -> exit 1, says nothing was patched" 1 "trellis init failed .*nothing was patched" qi env FAKE_TRELLIS_FAIL=1 $INST "$QX" -u luke
[ ! -e "$QX/.trellis/plus" ] && ok "failed init leaves no trellis-plus files" || bad "failed init leaves no trellis-plus files"

# --- a global trellis of another version is NOT used: npx with the pinned spec (or --trellis-pkg)
QV="$WORK/q-npx"; mkdir -p "$QV"; : > "$QLOG"
check "global trellis 0.6.16 -> falls back to npx" 0 "Installed" qi env FAKE_TRELLIS_VERSION=0.6.16 $INST "$QV" -u luke
grep -q "^npx -y -p @mindfoldhq/trellis@0.6.17 trellis init" "$QLOG" && ok "npx is pinned to @mindfoldhq/trellis@0.6.17" || { bad "npx is pinned to @mindfoldhq/trellis@0.6.17"; cat "$QLOG"; }
QT="$WORK/q-tgz"; mkdir -p "$QT"; : > "$QLOG"
check "--trellis-pkg <tgz> (offline/intranet) is honoured even when a global trellis matches" 0 "Installed" qi $INST "$QT" -u luke --trellis-pkg ./mindfoldhq-trellis-0.6.17.tgz
grep -q "^npx -y -p $(pwd -P)/mindfoldhq-trellis-0.6.17.tgz trellis init" "$QLOG" && ok "npx got the resolved tarball path" || { bad "npx got the resolved tarball path"; cat "$QLOG"; }
QT_CWD="$WORK/q-cwd"; QT_DST="$WORK/q-tgz-rel"; mkdir -p "$QT_CWD" "$QT_DST"; QT_CWD_P="$(cd "$QT_CWD" && pwd -P)"
pkg_rel_ok() { local d="$WORK/qt-$RANDOM"; mkdir -p "$d"; : > "$QLOG"; ( cd "$QT_CWD" && qi node "${!#}/trellis-plus.mjs" install "$d" -u luke --trellis-pkg ./offline.tgz >/dev/null 2>&1 ) && grep -q "^npx -y -p $QT_CWD_P/offline.tgz trellis init" "$QLOG"; }
check "--trellis-pkg relative path resolves against caller cwd (not project root)" 0 - pkg_rel_ok "$TOOL"
reverse_file "--trellis-pkg resolves relative path" trellis-plus.mjs 1 'const spec = resolveTrellisPkg(opt("trellis-pkg"))' 'const spec = opt("trellis-pkg")' pkg_rel_ok
QNPX="$WORK/q-npx-bin"; QNP="$WORK/q-pkg-no-npx"; mkdir -p "$QNPX" "$QNP"; ln -sf /usr/bin/false "$QNPX/npx"
check "--trellis-pkg without npx fails in preflight with an actionable hint" 2 "omit --trellis-pkg" env PATH="$QNPX:$QPATH" FAKE_TRELLIS_BASE="$BASE" FAKE_TRELLIS_LOG="$QLOG" node "$TOOL/trellis-plus.mjs" install "$QNP" -u luke --trellis-pkg ./offline.tgz
[ ! -e "$QNP/.trellis" ] && ok "...and nothing was patched" || bad "...and nothing was patched"

# --- existing project: init is skipped, the version is enforced
QE="$WORK/q-exist"; fresh "$QE"; : > "$QLOG"
check "existing .trellis/.opencode: init skipped" 0 "skipping .trellis init." qi $INST "$QE"
[ ! -s "$QLOG" ] && ok "...and trellis was not called" || { bad "...and trellis was not called"; cat "$QLOG"; }
QM="$WORK/q-mismatch"; fresh "$QM"; echo "0.6.18" > "$QM/.trellis/.version"
check "project on Trellis 0.6.18 -> refused" 1 "project Trellis is 0.6.18, this trellis-plus targets 0.6.17" qi $INST "$QM"
[ ! -e "$QM/.trellis/plus" ] && ok "...and nothing was patched" || bad "...and nothing was patched"
check "--allow-version overrides (control for the refusal above)" 0 "continuing: --allow-version" qi $INST "$QM" --allow-version
[ "$(qi $INST "$QM" --allow-version 2>&1 | grep -c 'is tested with Trellis')" = 1 ] && ok "version warning printed once, not per step" || bad "version warning printed once, not per step"
QU="$WORK/q-nover"; fresh "$QU"; rm -f "$QU/.trellis/.version"
check "missing .trellis/.version -> refused" 1 "\.trellis/\.version missing" qi $INST "$QU"

# --- existing .trellis/ without .opencode/: init is skipped, .opencode/ is not created, doctor passes
QTO="$WORK/q-trellis-only"; mkdir -p "$QTO"; cp -R "$BASE/.trellis" "$QTO/"; : > "$QLOG"
check "existing .trellis/ without .opencode/: init skipped" 0 "skipping .trellis init." qi $INST "$QTO"
[ ! -s "$QLOG" ] && ok "...and trellis was not called" || { bad "...and trellis was not called"; cat "$QLOG"; }
[ ! -e "$QTO/.opencode" ] && ok "...and .opencode/ was not created" || bad "...and .opencode/ was not created"
[ -f "$QTO/.trellis/plus/gate.mjs" ] && grep -q "trellis-plus" "$QTO/.trellis/scripts/task.py" && grep -q "trellis-plus:begin:rules" "$QTO/AGENTS.md" && ok "...installed gate, task.py hard gate and AGENTS.md rules" || bad "...installed gate, task.py hard gate and AGENTS.md rules"
check "doctor passes on .trellis/-only project" 0 "everything in place" node "$TOOL/trellis-plus.mjs" doctor "$QTO"
q_trellis_only_ok() {
  local t="${!#}" d="$WORK/qto-$RANDOM"; mkdir -p "$d"; cp -R "$BASE/.trellis" "$d/"; : > "$QLOG"
  qi node "$t/trellis-plus.mjs" install "$d" -u luke >/dev/null 2>&1 && [ ! -s "$QLOG" ] && [ ! -e "$d/.opencode" ]
}
check "trellis-only check helper holds" 0 - q_trellis_only_ok "$TOOL"
reverse_file "hasTrellis checks only .trellis" trellis-plus.mjs 1 'const needInit = !hasTrellis' 'const needInit = !hasTrellis || !detectPlatforms().length' q_trellis_only_ok

# --- install --codex on empty dir (first-class platform: TOML agents + .agents/skills/)
QCD="$WORK/q-codex-dry"; mkdir -p "$QCD"; : > "$QLOG"
check "dry-run with --codex prints init --codex plan" 0 "plan: .*init --codex -u luke -y" qi $INST "$QCD" --codex -u luke --dry-run
hasnt "...and does not pass --opencode" "--opencode"
QCX="$WORK/q-codex"; mkdir -p "$QCX"; : > "$QLOG"
check "install --codex on empty dir exits 0" 0 "Installed: Trellis 0.6.17 \+ trellis-plus $TVER_RE" qi $INST "$QCX" --codex -u luke
grep -q "init --codex -u luke -y" "$QLOG" && ! grep -q -- "--opencode" "$QLOG" && ok "init got --codex -u luke -y without --opencode" || { bad "init got --codex -u luke -y without --opencode"; cat "$QLOG"; }
[ -d "$QCX/.trellis" ] && [ -d "$QCX/.codex" ] && [ ! -e "$QCX/.opencode" ] && ok ".trellis/ and .codex/ exist, .opencode/ does not" || bad ".trellis/ and .codex/ exist, .opencode/ does not"
[ -f "$QCX/.codex/agents/plus-design-reviewer.toml" ] && [ -f "$QCX/.agents/skills/plus-draft/SKILL.md" ] && [ -f "$QCX/.agents/skills/plus-grill-design/SKILL.md" ] && ok "codex install created TOML reviewer and .agents/skills/* (including plus-grill-design skill)" || bad "codex install created TOML reviewer and .agents/skills/*"
grep -q "trellis-plus:begin:agent" "$QCX/.codex/agents/trellis-implement.toml" && grep -q "trellis-plus:begin:agent" "$QCX/.codex/agents/trellis-check.toml" && ok "codex install patched trellis-{implement,check}.toml" || bad "codex install patched trellis-{implement,check}.toml"
python3 - "$QCX/.codex/agents/plus-design-reviewer.toml" "$QCX/.codex/agents/trellis-implement.toml" "$QCX/.codex/agents/trellis-check.toml" <<'PY' && ok "all Codex .toml agent files parse cleanly" || bad "Codex .toml parse failed"
import sys
try:
    import tomllib
except ImportError:
    sys.exit(0)
for p in sys.argv[1:]:
    d = tomllib.loads(open(p, encoding="utf8").read())
    assert d.get("name") and d.get("developer_instructions")
PY
[ -f "$QCX/.trellis/plus/gate.mjs" ] && grep -q "trellis-plus" "$QCX/.trellis/scripts/task.py" && grep -q "trellis-plus:begin:rules" "$QCX/AGENTS.md" && ok "codex install wrote gate.mjs, task.py hard gate and AGENTS.md" || bad "codex install wrote gate.mjs, task.py hard gate and AGENTS.md"
grep -q "\[plus\]" <(sed -n '/\[workflow-state:planning-inline\]/,/\[\/workflow-state:planning-inline\]/p' "$QCX/.trellis/workflow.md") && ok "workflow.md planning-inline breadcrumb patched for Codex inline mode" || bad "workflow.md planning-inline breadcrumb patched"
check "doctor passes after install --codex" 0 "everything in place" node "$TOOL/trellis-plus.mjs" doctor "$QCX"
check "install --codex again is idempotent" 0 "0 created, 0 updated" qi $INST "$QCX"
[ "$(grep -c '^trellis init' "$QLOG")" = 1 ] && ok "second install on codex project did not run init again" || bad "second install on codex project did not run init again"
node "$TOOL/trellis-plus.mjs" revert "$QCX" --purge >/dev/null 2>&1
[ ! -e "$QCX/.codex/agents/plus-design-reviewer.toml" ] && [ ! -e "$QCX/.agents/skills/plus-draft" ] && [ -d "$QCX/.agents/skills/trellis-start" ] && ! grep -q "trellis-plus" "$QCX/.codex/agents/trellis-implement.toml" && ok "codex revert --purge removes plus files, restores .toml, keeps .agents/skills/trellis-start" || bad "codex revert --purge"

# --- install --omp on empty dir
QOMP="$WORK/q-omp"; mkdir -p "$QOMP"; : > "$QLOG"
check "install --omp on empty dir exits 0" 0 "Installed: Trellis 0.6.17 \+ trellis-plus $TVER_RE" qi $INST "$QOMP" --omp -u luke
[ -f "$QOMP/.omp/agents/plus-design-reviewer.md" ] && [ -f "$QOMP/.omp/skills/plus-draft/SKILL.md" ] && [ -f "$QOMP/.omp/commands/plus-grill-design.md" ] && ok "omp install created agent, skills, and command" || bad "omp install created agent, skills, and command"
grep -q "plus-design-reviewer" "$QOMP/.omp/extensions/trellis/index.ts" && grep -q 'agentType === "plus-design-reviewer") return \[\]' "$QOMP/.omp/extensions/trellis/index.ts" && ok "omp extension patched (TRELLIS_AGENTS + taskContextJsonlNames)" || bad "omp extension patched"
grep -q "trellis-plus:begin:agent" "$QOMP/.omp/agents/trellis-implement.md" && ok "omp trellis-implement.md patched" || bad "omp trellis-implement.md patched"
check "doctor passes after install --omp" 0 "everything in place" node "$TOOL/trellis-plus.mjs" doctor "$QOMP"
node "$TOOL/trellis-plus.mjs" revert "$QOMP" --purge >/dev/null 2>&1
! grep -q "plus-design-reviewer" "$QOMP/.omp/extensions/trellis/index.ts" && ! grep -q "trellis-plus" "$QOMP/.omp/agents/trellis-implement.md" && [ -d "$QOMP/.omp/skills" ] && ok "omp revert --purge restores index.ts and agent files cleanly" || bad "omp revert --purge"

# --- install --pi on empty dir
QPI="$WORK/q-pi"; mkdir -p "$QPI"; : > "$QLOG"
check "install --pi on empty dir exits 0" 0 "Installed: Trellis 0.6.17 \+ trellis-plus $TVER_RE" qi $INST "$QPI" --pi -u luke
[ -f "$QPI/.pi/agents/plus-design-reviewer.md" ] && [ -f "$QPI/.agents/skills/plus-draft/SKILL.md" ] && [ -f "$QPI/.pi/prompts/plus-grill-design.md" ] && ok "pi install created agent, .agents/skills/*, and .pi/prompts/plus-grill-design.md" || bad "pi install created files"
! head -1 "$QPI/.pi/prompts/plus-grill-design.md" | grep -q '^---$' && ok "pi prompt strips YAML frontmatter" || bad "pi prompt strips YAML frontmatter"
grep -q 'name === "plus-design-reviewer"' "$QPI/.pi/extensions/trellis/index.ts" && ok "pi extension normalizeAgent patched for plus-design-reviewer" || bad "pi extension normalizeAgent patched"
grep -q "trellis-plus:begin:agent" "$QPI/.pi/agents/trellis-implement.md" && ok "pi trellis-implement.md patched" || bad "pi trellis-implement.md patched"
check "doctor passes after install --pi" 0 "everything in place" node "$TOOL/trellis-plus.mjs" doctor "$QPI"
node "$TOOL/trellis-plus.mjs" revert "$QPI" --purge >/dev/null 2>&1
! grep -q "plus-design-reviewer" "$QPI/.pi/extensions/trellis/index.ts" && ! grep -q "trellis-plus" "$QPI/.pi/agents/trellis-implement.md" && [ ! -e "$QPI/.pi/prompts/plus-grill-design.md" ] && [ -f "$QPI/.pi/prompts/trellis-start.md" ] && ok "pi revert --purge restores index.ts, agents, and preserves trellis-start.md" || bad "pi revert --purge"

# --- multi-platform --codex --pi (shared .agents/skills/ deduplication + revert)
QCPI="$WORK/q-codex-pi"; mkdir -p "$QCPI"; : > "$QLOG"
check "install --codex --pi exits 0" 0 "Installed: Trellis 0.6.17 \+ trellis-plus $TVER_RE" qi $INST "$QCPI" --codex --pi -u luke
[ -f "$QCPI/.codex/agents/plus-design-reviewer.toml" ] && [ -f "$QCPI/.pi/agents/plus-design-reviewer.md" ] && [ -f "$QCPI/.agents/skills/plus-draft/SKILL.md" ] && [ -f "$QCPI/.agents/skills/plus-grill-design/SKILL.md" ] && [ -f "$QCPI/.pi/prompts/plus-grill-design.md" ] && ok "--codex --pi installed both platforms and deduplicated .agents/skills/" || bad "--codex --pi installed both platforms"
check "doctor passes after install --codex --pi" 0 "everything in place" node "$TOOL/trellis-plus.mjs" doctor "$QCPI"
check "re-running install --codex --pi is idempotent" 0 "0 created, 0 updated" qi $INST "$QCPI"

# --- unsupported platform (--claude): gracefully skips platform-specific assets
QCL="$WORK/q-claude"; mkdir -p "$QCL"; : > "$QLOG"
check "install --claude (unsupported adapter) exits 0" 0 "Installed: Trellis 0.6.17 \+ trellis-plus $TVER_RE" qi $INST "$QCL" --claude -u luke
[ -d "$QCL/.claude" ] && [ ! -e "$QCL/.opencode" ] && [ -f "$QCL/.trellis/plus/gate.mjs" ] && ok "--claude skipped platform assets while installing .trellis/plus" || bad "--claude fallback"
check "doctor passes after install --claude" 0 "everything in place" node "$TOOL/trellis-plus.mjs" doctor "$QCL"

# --- stray non-Trellis .codex/ directory alongside .opencode/ must not cause false-positive detection
QSTRAY="$WORK/q-stray-codex"; fresh "$QSTRAY"; mkdir -p "$QSTRAY/.codex"; echo 'model = "o3"' > "$QSTRAY/.codex/config.toml"
check "stray user .codex/ without Trellis agents does not break apply or doctor" 0 "everything in place" bash -c "node '$TOOL/trellis-plus.mjs' apply '$QSTRAY' --all >/dev/null && node '$TOOL/trellis-plus.mjs' doctor '$QSTRAY'"
[ ! -e "$QSTRAY/.codex/agents/plus-design-reviewer.toml" ] && ok "...and did not inject Trellis files into stray .codex/" || bad "stray .codex/ polluted"

# --- install --agent / multi-agent / invalid --agent
QAG="$WORK/q-agent-codex"; mkdir -p "$QAG"; : > "$QLOG"
check "install --agent codex uses project dir, not agent name as root" 0 "project: $QAG " qi $INST --agent codex "$QAG" -u luke
grep -q "init --codex -u luke -y" "$QLOG" && [ ! -e "$QAG/.opencode" ] && ok "--agent codex ran init --codex without creating .opencode/" || { bad "--agent codex ran init --codex without creating .opencode/"; cat "$QLOG"; }
check "doctor passes after install --agent codex" 0 "everything in place" node "$TOOL/trellis-plus.mjs" doctor "$QAG"

QMD="$WORK/q-multi-dry"; mkdir -p "$QMD"
check "install --codex --claude --dry-run passes both flags" 0 "plan: .*init --codex --claude -u luke -y" qi $INST "$QMD" --codex --claude -u luke --dry-run
check "install --agent=codex,claude --dry-run passes both flags" 0 "plan: .*init --codex --claude -u luke -y" qi $INST "$QMD" --agent=codex,claude -u luke --dry-run

QOC="$WORK/q-opencode-codex"; mkdir -p "$QOC"; : > "$QLOG"
check "install --opencode --codex exits 0" 0 "Installed: Trellis 0.6.17" qi $INST "$QOC" --opencode --codex -u luke
grep -q "init --opencode --codex -u luke -y" "$QLOG" && [ -d "$QOC/.opencode" ] && [ -d "$QOC/.codex" ] && [ -f "$QOC/.opencode/agents/plus-design-reviewer.md" ] && [ -f "$QOC/.codex/agents/plus-design-reviewer.toml" ] && ok "multi-agent install created both .opencode/ and .codex/ assets" || { bad "multi-agent install created both .opencode/ and .codex/ assets"; cat "$QLOG"; }
check "doctor passes after multi-agent install" 0 "everything in place" node "$TOOL/trellis-plus.mjs" doctor "$QOC"

QBAD="$WORK/q-agent-bad"; mkdir -p "$QBAD"
check "install --agent without value -> exit 2" 2 "--agent requires a value" qi $INST "$QBAD" --agent
check "install --agent with invalid name -> exit 2" 2 "invalid --agent value" qi $INST "$QBAD" --agent "bad/name"
fi

if want R; then
echo "== R. update: pinned trellis update --force + apply + doctor, user traces kept (fake trellis)"
RPATH="$HERE/fake-trellis:$PATH"; RLOG="$WORK/r.log"; export FAKE_TRELLIS_BASE="$BASE"
ri() { env PATH="$RPATH" FAKE_TRELLIS_LOG="$RLOG" "$@"; }
UPD="node $TOOL/trellis-plus.mjs update"
# the user-owned part of a project (plus.config.json is checked separately: only its version may change)
mine() { ( cd "$1" && find .trellis/spec .trellis/tasks .trellis/workspace .trellis/.developer .trellis/config.yaml -type f 2>/dev/null | grep -v '\.plus-new$' | sort | xargs sha256sum ); }
# a project with trellis-plus applied (--all) and some "usage traces"
mkuse() { mkproj "$1"
  mkdir -p "$1/.trellis/workspace/luke" "$1/.trellis/tasks/11-14-demo" "$1/.trellis/spec/backend"
  echo "my backend rule" > "$1/.trellis/spec/backend/my-rules.md"; echo "journal" > "$1/.trellis/workspace/luke/journal-1.md"
  echo "task notes" > "$1/.trellis/tasks/11-14-demo/notes.md"; echo luke > "$1/.trellis/.developer"
  echo "# MY CUSTOM SETTING" >> "$1/.trellis/config.yaml"
  python3 - "$1/.trellis/plus/plus.config.json" <<'PY'
import json, sys
f = sys.argv[1]; d = json.load(open(f)); d["__mine"] = True; json.dump(d, open(f, "w"), indent=2)
PY
}

# --- not an installed project
RN="$WORK/r-none"; mkdir -p "$RN"
check "update on a dir without .trellis -> exit 2, points to install" 2 "nothing to update. Use .install." ri $UPD "$RN"

# --- dry-run changes nothing and never runs update --force
RD="$WORK/r-dry"; mkuse "$RD"; snap "$RD" > "$WORK/rd1"; mine "$RD" > "$WORK/rd-mine1"; : > "$RLOG"
check "dry-run prints the plan and the protected set" 0 "protected \(kept as they are\): .*\.trellis/spec" ri $UPD "$RD" --dry-run
has "...including config.yaml" "\.trellis/config\.yaml"
has "...and the read-only trellis preview" "dry-run preview"
snap "$RD" > "$WORK/rd2"; cmp -s "$WORK/rd1" "$WORK/rd2" && ok "dry-run changed no file" || bad "dry-run changed no file"
grep -q "update --force" "$RLOG" && bad "dry-run never runs update --force" || ok "dry-run never runs update --force"

# --- happy path: traces kept byte for byte, managed files overwritten, patches back
RU="$WORK/r-up"; mkuse "$RU"; mine "$RU" > "$WORK/ru-before"; : > "$RLOG"
echo "// local edit" >> "$RU/.trellis/plus/gate.mjs"                  # plus-managed, outside spec/: may be overwritten
echo "my edit" >> "$RU/.trellis/spec/guides/plus-testing-guide.md"    # plus-managed, INSIDE spec/: must be kept
mine "$RU" > "$WORK/ru-before"
check "update: exit 0 and the from -> to line" 0 "Updated: Trellis 0.6.17 -> 0.6.17, trellis-plus .* -> $TVER_RE" ri $UPD "$RU"
mine "$RU" > "$WORK/ru-after"
cmp -s "$WORK/ru-before" "$WORK/ru-after" && ok "spec/ tasks/ workspace/ .developer config.yaml are byte-identical (plus.config is checked separately)" || { bad "protected files are byte-identical"; diff "$WORK/ru-before" "$WORK/ru-after" | head -5; }
has "config.yaml: the rewrite by trellis was undone" "config\.yaml: Trellis rewrote it, your version was put back"
grep -q "update --force" "$RLOG" && ok "trellis update ran with --force" || bad "trellis update ran with --force"
grep -q -- "--migrate" "$RLOG" && bad "no --migrate when the version does not change" || ok "no --migrate when the version does not change"
grep -q "local edit" "$RU/.trellis/plus/gate.mjs" && bad "gate.mjs local edit overwritten" || ok "gate.mjs local edit overwritten (managed file outside spec/)"
has "...and said so" "updated \.trellis/plus/gate\.mjs \(overwrote local edits, backup kept\)"
grep -q "my edit" "$RU/.trellis/spec/guides/plus-testing-guide.md" && ok "plus guide edited inside spec/ is kept" || bad "plus guide edited inside spec/ is kept"
[ -f "$RU/.trellis/spec/guides/plus-testing-guide.md.plus-new" ] && ok "...with the new version next to it (.plus-new)" || bad "...with the new version next to it (.plus-new)"
check "doctor accepts the kept edit (warn, not a failure)" 0 "your local edit is kept" node "$TOOL/trellis-plus.mjs" doctor "$RU"
{ grep -q "trellis-plus" "$RU/.trellis/scripts/task.py" && ! cmp -s "$BASE/.trellis/scripts/task.py" "$RU/.trellis/scripts/task.py"; } && ok "hard gate patch is back in task.py" || bad "hard gate patch is back in task.py"
[ -x "$RU/.git/hooks/pre-commit" ] && ok "pre-commit hook still installed" || bad "pre-commit hook still installed"
ls -d "$RU"/.trellis/plus/backup/*/protected >/dev/null 2>&1 && ok "protected files were copied to .trellis/plus/backup/<time>/protected" || bad "protected snapshot exists"

# --- plus.config.json: version may advance, every other byte stays
RC="$WORK/r-plus-config"; mkuse "$RC"; RPC="$RC/.trellis/plus/plus.config.json"; ROLD=0.0.1-test
[ "$ROLD" = "$TV" ] && ROLD=0.0.2-test
python3 - "$RPC" "$TV" "$ROLD" <<'PY' || bad "could not set a non-current plus.config version"
import sys
f, current, old = sys.argv[1:]
s = open(f, encoding="utf8").read()
anchor = f'"version": "{current}"'
assert s.count(anchor) == 1
open(f, "w", encoding="utf8").write(s.replace(anchor, f'"version": "{old}"', 1))
PY
cp "$RPC" "$WORK/rc-before"
check "a non-current plus.config version is updated by update" 0 "Updated:" ri $UPD "$RC"
if python3 - "$WORK/rc-before" "$RPC" "$ROLD" "$TV" <<'PY'
import json, sys
before_f, after_f, old, current = sys.argv[1:]
before = open(before_f, encoding="utf8").read()
after = open(after_f, encoding="utf8").read()
expected = before.replace(f'"version": "{old}"', f'"version": "{current}"', 1)
assert after == expected, "plus.config changed beyond the version text"
assert json.loads(after)["__mine"] is True
PY
then ok "...only version changes; the user's other keys and layout remain"; else bad "...only version changes; the user's other keys and layout remain"; fi

# --- a violation by trellis (modifies / deletes protected files) is undone and stops before apply
RV="$WORK/r-viol"; mkuse "$RV"; mine "$RV" > "$WORK/rv-before"
check "trellis modifies a spec file -> exit 1, restored" 1 "protected: \.trellis/spec/backend/my-rules\.md was modified" ri env FAKE_TRELLIS_TOUCH=.trellis/spec/backend/my-rules.md $UPD "$RV"
[ "$(cat "$RV/.trellis/spec/backend/my-rules.md")" = "my backend rule" ] && ok "...the file has its content back" || bad "...the file has its content back"
hasnt "...and apply did not run after the violation" "trellis-plus apply"
check "trellis deletes a task file -> exit 1, restored" 1 "protected: \.trellis/tasks/11-14-demo/notes\.md was deleted" ri env FAKE_TRELLIS_DELETE=.trellis/tasks/11-14-demo/notes.md $UPD "$RV"
[ -f "$RV/.trellis/tasks/11-14-demo/notes.md" ] && ok "...the deleted task file is back" || bad "...the deleted task file is back"
RA="$WORK/r-added"; mkuse "$RA"
check "trellis adds a protected spec file -> exit 1, removed" 1 "protected: \.trellis/spec/backend/added\.md was added" ri env FAKE_TRELLIS_TOUCH=.trellis/spec/backend/added.md $UPD "$RA"
[ ! -e "$RA/.trellis/spec/backend/added.md" ] && ok "...the added file is gone" || bad "...the added file is gone"
mine "$RV" > "$WORK/rv-after"; cmp -s "$WORK/rv-before" "$WORK/rv-after" && ok "after both violations everything protected is identical" || bad "after both violations everything protected is identical"

# --- trellis update fails
RF="$WORK/r-fail"; mkuse "$RF"; mine "$RF" > "$WORK/rf-before"
check "trellis update failure -> exit 1, protected intact, says how to continue" 1 "trellis update failed .*Protected files are intact" ri env FAKE_TRELLIS_FAIL_UPDATE=1 $UPD "$RF"
mine "$RF" > "$WORK/rf-after"; cmp -s "$WORK/rf-before" "$WORK/rf-after" && ok "...nothing protected changed" || bad "...nothing protected changed"

# --- versions
RW="$WORK/r-ver"; mkuse "$RW"; echo "0.6.18" > "$RW/.trellis/.version"
check "project newer than the pin -> refused" 1 "newer than the 0\.6\.17 this trellis-plus targets" ri $UPD "$RW"
: > "$RLOG"; check "--allow-downgrade moves it back to the pin" 0 "downgrading Trellis 0\.6\.18 -> 0\.6\.17" ri $UPD "$RW" --allow-downgrade
grep -q -- "--allow-downgrade" "$RLOG" && ok "...and passes --allow-downgrade to trellis update" || bad "...and passes --allow-downgrade to trellis update"
[ -f "$RW/.trellis/config.yaml.trellis-new" ] && ok "downgrade saves Trellis's new config.yaml as config.yaml.trellis-new" || bad "downgrade saves config.yaml.trellis-new"
grep -q "MY CUSTOM SETTING" "$RW/.trellis/config.yaml" && ok "...while the user's config.yaml is kept" || bad "...while the user's config.yaml is kept"
RO="$WORK/r-old"; mkuse "$RO"; echo "0.6.16" > "$RO/.trellis/.version"; : > "$RLOG"
check "project older than the pin -> upgraded" 0 "Updated: Trellis 0\.6\.16 -> 0\.6\.17" ri $UPD "$RO"
grep -q "update --force --migrate" "$RLOG" && ok "upgrade passes --migrate" || { bad "upgrade passes --migrate"; cat "$RLOG"; }
[ -f "$RO/.trellis/config.yaml.trellis-new" ] && ok "version change: trellis's new config.yaml saved as config.yaml.trellis-new" || bad "version change: config.yaml.trellis-new"
grep -q "MY CUSTOM SETTING" "$RO/.trellis/config.yaml" && ok "...while your config.yaml is kept" || bad "...while your config.yaml is kept"
RM="$WORK/r-nover"; mkuse "$RM"; rm -f "$RM/.trellis/.version"
check "missing .trellis/.version -> refused" 1 "\.trellis/\.version missing" ri $UPD "$RM"
check "...--allow-version overrides" 0 "Updated:" ri $UPD "$RM" --allow-version

# --- options: the previous ones are kept; no record -> the full set
RP="$WORK/r-prev"; fresh "$RP"; node "$TOOL/trellis-plus.mjs" apply "$RP" --hard-gate >/dev/null 2>&1
check "update re-applies only the previously chosen options" 0 "Updated:" ri $UPD "$RP"
[ ! -f "$RP/.git/hooks/pre-commit" ] && ok "git hook was not enabled before, still not" || bad "git hook was not enabled before, still not"
cmp -s "$BASE/.opencode/agents/trellis-check.md" "$RP/.opencode/agents/trellis-check.md" && ok "agent prompts untouched (not enabled before)" || bad "agent prompts untouched (not enabled before)"
r_plain_apply() { local d="$WORK/rplain-$RANDOM"; fresh "$d"; node "${!#}/trellis-plus.mjs" apply "$d" >/dev/null 2>&1; ri node "${!#}/trellis-plus.mjs" update "$d" >/dev/null 2>&1 && [ ! -e "$d/.git/hooks/pre-commit" ] && ! grep -q "trellis-plus" "$d/.trellis/scripts/task.py" && ! grep -q "trellis-plus:begin:rules" "$d/AGENTS.md"; }
check "update after plain apply (all options false) does NOT turn on --all" 0 - r_plain_apply "$TOOL"
reverse_file "all-false manifest options stay false on update" trellis-plus.mjs 1 'if (!ALL && Object.keys(prev).length === 0)' 'if (!ALL && !Object.values(prev).some(Boolean))' r_plain_apply
RQ="$WORK/r-nomani"; fresh "$RQ"
check "no manifest -> applies the full set" 0 "no previous trellis-plus options recorded" ri $UPD "$RQ"
[ -x "$RQ/.git/hooks/pre-commit" ] && ok "...hook installed" || bad "...hook installed"

# --- offline: --trellis-pkg goes to npx (resolved against caller cwd)
RK="$WORK/r-pkg"; mkuse "$RK"; : > "$RLOG"
check "--trellis-pkg <tgz> is used for the update" 0 "Updated:" ri $UPD "$RK" --trellis-pkg ./mindfoldhq-trellis-0.6.17.tgz
grep -q "^npx -y -p $(pwd -P)/mindfoldhq-trellis-0.6.17.tgz trellis update" "$RLOG" && ok "npx got the resolved tarball path" || { bad "npx got the resolved tarball path"; cat "$RLOG"; }
r_dry_migrate() { local d="$WORK/rdm-$RANDOM"; mkuse "$d"; echo "0.6.16" > "$d/.trellis/.version"; : > "$RLOG"; ri node "$TOOL/trellis-plus.mjs" update "$d" --dry-run >/dev/null 2>&1; grep -q "^trellis update --dry-run --migrate$" "$RLOG"; }
check "update --dry-run on older project passes --migrate to preview" 0 - r_dry_migrate
r_upd_allowver() { local d="$WORK/ruv-$RANDOM"; mkuse "$d"; echo "0.6.18" > "$d/.trellis/.version"; FAKE_TRELLIS_TO=0.6.18 ri node "$TOOL/trellis-plus.mjs" update "$d" --allow-downgrade --allow-version; }
check "update prints the actual resulting Trellis version" 0 "Updated: Trellis 0\.6\.18 -> 0\.6\.18" r_upd_allowver

# --- snapshots do not pile up: only the 3 newest are kept
RS="$WORK/r-prune"; mkuse "$RS"
for i in 1 2 3 4 5; do ri $UPD "$RS" >/dev/null 2>&1; done
[ "$(ls -d "$RS"/.trellis/plus/backup/*/protected 2>/dev/null | wc -l | tr -d ' ')" = 3 ] && ok "after 5 updates only 3 protected snapshots remain" || bad "after 5 updates only 3 protected snapshots remain ($(ls -d "$RS"/.trellis/plus/backup/*/protected 2>/dev/null | wc -l | tr -d ' '))"
[ "$(find "$RS/.trellis/plus/backup" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ')" = 3 ] && ok "...and managed backup directories are bounded too" || bad "...and managed backup directories are bounded too"

# --- failed updates and standalone apply runs must not grow backups without bound
RFIVE="$WORK/r-prune-fail"; mkuse "$RFIVE"
for i in 1 2 3 4 5; do ri env FAKE_TRELLIS_FAIL_UPDATE=1 $UPD "$RFIVE" >/dev/null 2>&1; done
[ "$(find "$RFIVE/.trellis/plus/backup" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ')" -le 3 ] && ok "failed updates keep at most 3 backup directories" || bad "failed updates keep at most 3 backup directories"
RA="$WORK/r-prune-apply"; mkuse "$RA"
for i in 1 2 3 4 5; do echo "// apply $i" >> "$RA/.trellis/plus/gate.mjs"; node "$TOOL/trellis-plus.mjs" apply "$RA" --all --force >/dev/null 2>&1; done
[ "$(find "$RA/.trellis/plus/backup" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ')" -le 3 ] && ok "standalone apply also keeps at most 3 backup directories" || bad "standalone apply also keeps at most 3 backup directories"
# coding rules: a manifest from before they existed gets them on update; update keeps them otherwise
r_update_default() { local d="$WORK/rr$RANDOM"; mkuse "$d"
  python3 - "$d/.trellis/plus/manifest.json" "$d/AGENTS.md" <<'PY'
import json, re, sys
m = json.load(open(sys.argv[1], encoding="utf8")); m["options"].pop("codingRules", None); json.dump(m, open(sys.argv[1], "w", encoding="utf8"), indent=2)
s = open(sys.argv[2], encoding="utf8").read(); open(sys.argv[2], "w", encoding="utf8").write(re.sub(r"\n<!-- trellis-plus:begin:rules -->.*?<!-- trellis-plus:end:rules -->\n", "", s, flags=re.S))
PY
  ri node "${!#}/trellis-plus.mjs" update "$d" >/dev/null 2>&1; grep -q "trellis-plus:begin:rules" "$d/AGENTS.md"; }
r_update_keeps() { local d="$WORK/rk$RANDOM"; mkuse "$d"; ri node "${!#}/trellis-plus.mjs" update "$d" >/dev/null 2>&1; [ "$(grep -c "trellis-plus:begin:rules" "$d/AGENTS.md")" = 1 ]; }
check "update: an old manifest (no coding-rules option) gets the rules" 0 - r_update_default "$TOOL"
check "update: the rules stay, exactly one block" 0 - r_update_keeps "$TOOL"
reverse_file "update defaults the rules on for an old manifest" trellis-plus.mjs 1 ' || (UPDATING && prev.codingRules === undefined)' '' r_update_default

# --- update on non-OpenCode platforms (--codex, --omp, --pi, and unsupported --claude)
RCX="$WORK/r-codex-upd"; mkdir -p "$RCX"; : > "$RLOG"
ri node "$TOOL/trellis-plus.mjs" install "$RCX" --codex -u luke >/dev/null 2>&1
mkdir -p "$RCX/.trellis/spec/backend"
echo "codex spec rule" > "$RCX/.trellis/spec/backend/rule.md"
check "update on --codex project exits 0" 0 "Updated: Trellis 0\.6\.17 -> 0\.6\.17" ri $UPD "$RCX"
[ "$(cat "$RCX/.trellis/spec/backend/rule.md")" = "codex spec rule" ] && [ ! -e "$RCX/.opencode" ] && grep -q "trellis-plus:begin:agent" "$RCX/.codex/agents/trellis-implement.toml" && ok "...protected spec kept, .opencode/ not created, Codex TOML re-patched" || bad "...codex update state"
check "doctor passes after update on --codex project" 0 "everything in place" node "$TOOL/trellis-plus.mjs" doctor "$RCX"

ROMP="$WORK/r-omp-upd"; mkdir -p "$ROMP"; : > "$RLOG"
ri node "$TOOL/trellis-plus.mjs" install "$ROMP" --omp -u luke >/dev/null 2>&1
check "update on --omp project re-patches extension and agents" 0 "Updated: Trellis 0\.6\.17 -> 0\.6\.17" ri $UPD "$ROMP"
grep -q "plus-design-reviewer" "$ROMP/.omp/extensions/trellis/index.ts" && grep -q "trellis-plus:begin:agent" "$ROMP/.omp/agents/trellis-implement.md" && ok "...OMP extension and agents re-patched" || bad "...OMP update state"
check "doctor passes after update on --omp project" 0 "everything in place" node "$TOOL/trellis-plus.mjs" doctor "$ROMP"

RPI="$WORK/r-pi-upd"; mkdir -p "$RPI"; : > "$RLOG"
ri node "$TOOL/trellis-plus.mjs" install "$RPI" --pi -u luke >/dev/null 2>&1
check "update on --pi project re-patches extension and agents" 0 "Updated: Trellis 0\.6\.17 -> 0\.6\.17" ri $UPD "$RPI"
grep -q 'name === "plus-design-reviewer"' "$RPI/.pi/extensions/trellis/index.ts" && grep -q "trellis-plus:begin:agent" "$RPI/.pi/agents/trellis-implement.md" && ok "...Pi extension and agents re-patched" || bad "...Pi update state"
check "doctor passes after update on --pi project" 0 "everything in place" node "$TOOL/trellis-plus.mjs" doctor "$RPI"

RCL="$WORK/r-claude-upd"; mkdir -p "$RCL"; : > "$RLOG"
ri node "$TOOL/trellis-plus.mjs" install "$RCL" --claude -u luke >/dev/null 2>&1
check "update on .trellis-only (--claude) project exits 0" 0 "Updated: Trellis 0\.6\.17 -> 0\.6\.17" ri $UPD "$RCL"
[ ! -e "$RCL/.opencode" ] && ok "...no .opencode/ created on --claude project" || bad "...claude update state"
check "doctor passes after update on --claude project" 0 "everything in place" node "$TOOL/trellis-plus.mjs" doctor "$RCL"
fi

if want S; then
echo "== S. task flow record: task.json meta.plus_progress is written by the gates (tier, steps, current)"
mkproj "$WORK/s"; cd "$W"
flow_is() { python3 - "$W/$1/task.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf8"))
m = d.get("meta", {})
assert not isinstance(m.get("plus_flow"), dict), "legacy object plus_flow should have migrated to plus_progress"
f = m.get("plus_progress")
if not f: print("no flow"); sys.exit(0)
assert "status" in d and "title" in d, "other task.json keys lost"
print("tier=%s current=%s done=%s steps=%s" % (f["tier"], f["current"], ",".join(x["id"] for x in f["steps"] if x["state"] == "done"), ",".join(x["id"] for x in f["steps"])))
PY
}
setgate() { python3 - "$W/.trellis/plus/plus.config.json" "$1" "$2" <<'PY3'
import json, sys
f = sys.argv[1]; d = json.load(open(f, encoding="utf8")); d.setdefault("gates", {})
if sys.argv[3] == "-": d["gates"].pop(sys.argv[2], None)
else: d["gates"][sys.argv[2]] = sys.argv[3]
json.dump(d, open(f, "w", encoding="utf8"), indent=2)
PY3
}
TN="$(newtask "$W" fl0)"
check "a task without a tier has no flow record" 0 "no flow" flow_is "$TN"
$G tier "$TN" M --reason "regression: flow M" >/dev/null 2>&1
check "tier M writes the flow: 8 steps, 1.0 done, current 1.1" 0 "tier=M current=1.1 done=1.0 steps=1.0,1.1,1.6,1.4,2.1,2.4,2.5,3.4$" flow_is "$TN"
TS1="$(newtask "$W" fl1)"; $G tier "$TS1" S --reason "regression: flow S" >/dev/null 2>&1
check "tier S: 7 steps (no plan documents, no review)" 0 "tier=S current=1.1 done=1.0 steps=1.0,1.1,1.4,2.1,2.4,2.5,3.4$" flow_is "$TS1"
TL1="$(newtask "$W" fl2)"; $G tier "$TL1" L >/dev/null 2>&1
check "tier L: 10 steps with code map (1.2) and design review (1.7)" 0 "tier=L current=1.2 done=1.0 steps=1.0,1.2,1.1,1.6,1.7,1.4,2.1,2.4,2.5,3.4$" flow_is "$TL1"
flow_m_steps() { local t; t="$(newtask "$W" "fo$RANDOM")"; $G tier "$t" M --reason "regression: flow M" >/dev/null 2>&1; flow_is "$t"; }
reverse "tier M has no design review step" 1 'M: ["1.0", "1.1", "1.6", "1.4",' 'M: ["1.0", "1.1", "1.6", "1.7", "1.4",' chk 0 "steps=1.0,1.1,1.6,1.4,2.1,2.4,2.5,3.4$" flow_m_steps
# gates record their result
mk_m() { local t; t="$(mkplan "$1" M)"; echo "$t"; }
flow_align()  { local t; t="$(mk_m "fa$RANDOM")"; $G align "$t" >/dev/null 2>&1; flow_is "$t"; }
flow_lint()   { local t; t="$(mk_m "fb$RANDOM")"; $G align "$t" >/dev/null 2>&1; $G lint-plan "$t" >/dev/null 2>&1; flow_is "$t"; }
flow_reset()  { local t; t="$(mk_m "fc$RANDOM")"; $G align "$t" >/dev/null 2>&1; echo "TBD" >> "$W/$t/prd.md"; $G align "$t" >/dev/null 2>&1; flow_is "$t"; }
check "align passes → 1.1 done, current 1.6" 0 "tier=M current=1.6 done=1.0,1.1 " flow_align
check "lint-plan passes → 1.6 done, current 1.4 (start)" 0 "tier=M current=1.4 done=1.0,1.1,1.6 " flow_lint
check "a gate that fails again takes the step (and later ones) back to todo" 0 "tier=M current=1.1 done=1.0 " flow_reset
reverse "a passing gate is recorded" 1 'recordStep(taskDir, g[1], reps.every(passed))' 'recordStep(taskDir, g[1], false)' chk 0 "current=1.6 done=1.0,1.1 " flow_align
reverse "a failing gate resets the step" 1 'k >= i && x.state === "done"' 'false && x.state === "done"' chk 0 "current=1.1 done=1.0 " flow_reset
# a gate that is off or does not apply leaves the record alone
flow_off() { local t; t="$(mk_m "fd$RANDOM")"; setgate align off; $G align "$t" >/dev/null 2>&1; setgate align -; flow_is "$t"; }
check "gates.align=off does not mark 1.1 done" 0 "current=1.1 done=1.0 " flow_off
reverse "a skipped gate is not recorded" 1 'if (g && !skipped(reps[0])) recordStep' 'if (g) recordStep' chk 0 "current=1.1 done=1.0 " flow_off
flow_m_review() { local t; t="$(mk_m "fe$RANDOM")"; LAST="$($G design-review "$t" 2>&1)"; echo "$LAST"; flow_is "$t"; }
check "tier M: design-review says skip step 1.7, nothing is recorded" 0 "skip step 1.7, do not dispatch plus-design-reviewer" flow_m_review
check "...and the M flow stays without 1.7" 0 "steps=1.0,1.1,1.6,1.4,2.1,2.4,2.5,3.4$" flow_m_review
reverse "M is told to skip the review" 1 '(L only) — skip step 1.7, do not dispatch plus-design-reviewer' '(L only)' chk 0 "skip step 1.7" flow_m_review
# standard profile: design-review is warn — a failure that would block is NOT a pass
flow_l_warn() { local t; t="$(mkplan "ff$RANDOM" L)"; $G design-review "$t" >/dev/null 2>&1; flow_is "$t"; }
check "L: design-review in warn mode with no review report still exits 0 (warn)" 0 "tier=L" flow_l_warn
has "...1.7 is not among the done steps" "done=1.0( |,)"
hasnt "...(1.7 absent from done)" "done=[0-9.,]*1\\.7[ ,]"
reverse "a warn-mode failure is not a pass" 1 'const passed = (r) => r.ok && !r.warnings.some(' 'const passed = (r) => r.ok || !r.warnings.some(' chk 0 "done=1.0 " flow_l_warn
# 2.4 and 2.5: only the formal runs count
flow_test_static() { local t; t="$(mk_m "fg$RANDOM")"; $G test --task "$t" >/dev/null 2>&1; flow_is "$t"; }
flow_test_run()    { local t; t="$(mk_m "fh$RANDOM")"; $G test --task "$t" --run >/dev/null 2>&1; flow_is "$t"; }
check "test --run (step 2.4) passes → 2.4 and everything before it are done" 0 "current=2.5 done=1.0,1.1,1.6,1.4,2.1,2.4 " flow_test_run
check "test without --run records nothing" 0 "current=1.1 done=1.0 " flow_test_static
reverse "only test --run counts" 1 'if (opts.run) flowTask = t' 'flowTask = t' chk 0 "current=1.1 done=1.0 " flow_test_static
flow_test_fail() { local t; t="$(mk_m "fi$RANDOM")"; $G test --task "$t" --run >/dev/null 2>&1; echo "// f" >> "$W/src/main/java/com/acme/OrderService.java"; $G test --task "$t" --run >/dev/null 2>&1; local o; o="$(flow_is "$t")"; git checkout -q -- .; echo "$o"; }
check "a later failing test --run takes 2.4 back to todo" 0 "current=2.4 done=1.0,1.1,1.6,1.4,2.1 " flow_test_fail
export FAKE_OCR_FINDINGS_FILE="$HERE/fixtures/ocr/findings-empty.json"
flow_ocr_ok() { local t; t="$(mk_m "fj$RANDOM")"; $G ocr --task "$t" --run >/dev/null 2>&1; flow_is "$t"; }
check "ocr passes (no findings) → 2.5 done, current 3.4" 0 "current=3.4 done=1.0,1.1,1.6,1.4,2.1,2.4,2.5 " flow_ocr_ok
export FAKE_OCR_FINDINGS_FILE="$HERE/fixtures/ocr/findings-high-low.json"
flow_ocr_bad() { local t; t="$(mk_m "fk$RANDOM")"; $G ocr --task "$t" --run >/dev/null 2>&1; flow_is "$t"; }
check "ocr with untriaged findings does not mark 2.5 done" 0 "current=1.1 done=1.0 " flow_ocr_bad
unset FAKE_OCR_FINDINGS_FILE
# pre-start = step 1.4
flow_start_ok()  { local t; t="$(mk_m "fl$RANDOM")"; $G pre-start "$t" >/dev/null 2>&1; flow_is "$t"; }
flow_start_bad() { local t; t="$(newtask "$W" "fm$RANDOM")"; $G tier "$t" M --reason "regression: flow M" >/dev/null 2>&1; $G seed "$t" >/dev/null 2>&1; $G pre-start "$t" >/dev/null 2>&1; flow_is "$t"; }
check "pre-start passes → 1.4 done, current 2.1" 0 "current=2.1 done=1.0,1.1,1.6,1.4 " flow_start_ok
check "pre-start with unfilled templates fails → nothing beyond 1.0 is done" 0 "current=1.1 done=1.0 " flow_start_bad
reverse "pre-start records 1.4" 1 'if (reps.every((r) => r.ok)) recordStep(taskDir, "1.4", true)' 'if (false) recordStep(taskDir, "1.4", true)' chk 0 "current=2.1 done=1.0,1.1,1.6,1.4 " flow_start_ok
flow_start_l_std() { local t; t="$(mkplan "fls$RANDOM" L)"; $G pre-start "$t" >/dev/null 2>&1; flow_is "$t"; }
flow_start_l_strict() { local t; t="$(mkplan "flx$RANDOM" L)"; $G lint-plan "$t" >/dev/null 2>&1; setgate designReview error; $G pre-start "$t" >/dev/null 2>&1; setgate designReview -; flow_is "$t"; }
check "L: pre-start in standard profile (designReview=warn) allows start and marks 1.4 done" 0 "current=2.1 done=1.0,1.2,1.1,1.6,1.7,1.4 " flow_start_l_std
check "L: pre-start with designReview=error blocks and keeps 1.7 todo" 0 "current=1.7 done=1.0,1.2,1.1,1.6 " flow_start_l_strict
reverse "pre-start warn-mode allows 1.4 progress" 1 'if (g && !skipped(r) && !r.ok)' 'if (g && !skipped(r) && !passed(r))' chk 0 "current=2.1 done=1.0,1.2,1.1,1.6,1.7,1.4 " flow_start_l_std
# legacy v3.1.0 meta.plus_flow object is migrated cleanly to meta.plus_progress
TL_MIG="$(mk_m "fmig$RANDOM")"
python3 - "$W/$TL_MIG/task.json" <<'PY'
import json, sys
f = sys.argv[1]; d = json.load(open(f, encoding="utf8"))
d["meta"]["plus_flow"] = d["meta"].pop("plus_progress")
json.dump(d, open(f, "w", encoding="utf8"), indent=2)
PY
$G align "$TL_MIG" >/dev/null 2>&1
check "legacy object meta.plus_flow migrates to meta.plus_progress on gate run" 0 "tier=M current=1.6 done=1.0,1.1 " flow_is "$TL_MIG"
# changing the tier keeps the progress that still applies
flow_retier() { local t; t="$(mk_m "fn$RANDOM")"; $G align "$t" >/dev/null 2>&1; $G tier "$t" L --reason "x" >/dev/null 2>&1; flow_is "$t"; }
check "M → L keeps the done steps and uses the L step list" 0 "tier=L current=1.2 done=1.0,1.1 steps=1.0,1.2,1.1,1.6,1.7,1.4,2.1,2.4,2.5,3.4$" flow_retier
reverse "a tier change keeps the progress" 1 '    if (o?.state === "done") return { id, name: FLOW_STEPS[id]' '    if (false) return { id, name: FLOW_STEPS[id]' chk 0 "done=1.0,1.1 " flow_retier
fi

if want T; then
echo "== T. coding rules in AGENTS.md (apply --all / --coding-rules / --no-coding-rules, doctor, revert)"
RB='<!-- trellis-plus:begin:rules -->'
newproj() { local d="$WORK/t$RANDOM$RANDOM"; fresh "$d"; echo "$d"; }
r_all()   { local d; d="$(newproj)"; node "${!#}/trellis-plus.mjs" apply "$d" --all >/dev/null 2>&1; grep -q '## Coding Rules (trellis-plus)' "$d/AGENTS.md"; }
r_idem()  { local d; d="$(newproj)"; node "${!#}/trellis-plus.mjs" apply "$d" --all >/dev/null 2>&1; node "${!#}/trellis-plus.mjs" apply "$d" --all >/dev/null 2>&1; [ "$(grep -c "$RB" "$d/AGENTS.md")" = 1 ]; }
r_keep()  { local d; d="$(newproj)"; echo "MY OWN RULE" >> "$d/AGENTS.md"; cp "$d/AGENTS.md" "$WORK/agents.orig"; node "${!#}/trellis-plus.mjs" apply "$d" --all >/dev/null 2>&1; head -c "$(wc -c < "$WORK/agents.orig")" "$d/AGENTS.md" | cmp -s - "$WORK/agents.orig"; }
r_off()   { local d; d="$(newproj)"; node "${!#}/trellis-plus.mjs" apply "$d" --all --no-coding-rules >/dev/null 2>&1; ! grep -q "$RB" "$d/AGENTS.md"; }
r_only()  { local d; d="$(newproj)"; node "${!#}/trellis-plus.mjs" apply "$d" --coding-rules >/dev/null 2>&1; grep -q "$RB" "$d/AGENTS.md"; }
r_none()  { local d; d="$(newproj)"; node "${!#}/trellis-plus.mjs" apply "$d" --git-hook >/dev/null 2>&1; ! grep -q "$RB" "$d/AGENTS.md"; }
r_revert(){ local d; d="$(newproj)"; cp "$d/AGENTS.md" "$WORK/agents.orig2"; node "${!#}/trellis-plus.mjs" apply "$d" --all >/dev/null 2>&1; node "${!#}/trellis-plus.mjs" revert "$d" >/dev/null 2>&1; cmp -s "$d/AGENTS.md" "$WORK/agents.orig2"; }
r_create(){ local d; d="$(newproj)"; rm -f "$d/AGENTS.md"; node "${!#}/trellis-plus.mjs" apply "$d" --all >/dev/null 2>&1; grep -q "$RB" "$d/AGENTS.md" && node "${!#}/trellis-plus.mjs" revert "$d" >/dev/null 2>&1 && [ ! -e "$d/AGENTS.md" ]; }
r_create_idem(){ local d; d="$(newproj)"; rm -f "$d/AGENTS.md"; node "${!#}/trellis-plus.mjs" apply "$d" --all >/dev/null 2>&1; cp "$d/AGENTS.md" "$WORK/tci1"; node "${!#}/trellis-plus.mjs" apply "$d" --all >/dev/null 2>&1; cmp -s "$WORK/tci1" "$d/AGENTS.md" && ! head -1 "$d/AGENTS.md" | grep -qx ""; }
r_crlf(){ local d; d="$(newproj)"; python3 -c 'import sys; p=sys.argv[1]; s=open(p,encoding="utf8").read().replace("\r\n","\n").replace("\n","\r\n"); open(p,"wb").write(s.encode("utf8"))' "$d/AGENTS.md"; cp "$d/AGENTS.md" "$WORK/tcrlf.orig"
  node "${!#}/trellis-plus.mjs" apply "$d" --all >/dev/null 2>&1; cp "$d/AGENTS.md" "$WORK/tcrlf.1"
  node "${!#}/trellis-plus.mjs" apply "$d" --all >/dev/null 2>&1
  cmp -s "$WORK/tcrlf.1" "$d/AGENTS.md" && node "${!#}/trellis-plus.mjs" doctor "$d" >/dev/null 2>&1 && node "${!#}/trellis-plus.mjs" revert "$d" >/dev/null 2>&1 && cmp -s "$WORK/tcrlf.orig" "$d/AGENTS.md"; }
r_impl_ref(){ local d; d="$(newproj)"; node "${!#}/trellis-plus.mjs" apply "$d" --all >/dev/null 2>&1
  grep -q 'AGENTS\.md' "$d/.opencode/agents/trellis-implement.md" && grep -q 'Coding Rules (trellis-plus)' "$d/.opencode/agents/trellis-implement.md"; }
r_doctor(){ local d; d="$(newproj)"; node "${!#}/trellis-plus.mjs" apply "$d" --all >/dev/null 2>&1
  python3 - "$d/AGENTS.md" <<'PY'
import re, sys
s = open(sys.argv[1], encoding="utf8").read(); open(sys.argv[1], "w", encoding="utf8").write(re.sub(r"\n<!-- trellis-plus:begin:rules -->.*?<!-- trellis-plus:end:rules -->\n", "", s, flags=re.S))
PY
  ! node "${!#}/trellis-plus.mjs" doctor "$d" >/dev/null 2>&1; }   # succeeds when doctor reports the missing block
r_fix()   { local d; d="$(newproj)"; node "${!#}/trellis-plus.mjs" apply "$d" --all >/dev/null 2>&1; python3 - "$d/AGENTS.md" <<'PY'
import re, sys
s = open(sys.argv[1], encoding="utf8").read(); open(sys.argv[1], "w", encoding="utf8").write(re.sub(r"\n<!-- trellis-plus:begin:rules -->.*?<!-- trellis-plus:end:rules -->\n", "", s, flags=re.S))
PY
  node "${!#}/trellis-plus.mjs" doctor "$d" --fix >/dev/null 2>&1; grep -q "$RB" "$d/AGENTS.md"; }
r_text()  { local d; d="$(newproj)"; node "${!#}/trellis-plus.mjs" apply "$d" --all >/dev/null 2>&1; local f="$d/AGENTS.md"
  [ "$(grep -cE '^[1-6]\. \*\*' "$f")" = 6 ] && grep -q 'validate only at system boundaries' "$f" && grep -q 'you are a sub-agent' "$f" && grep -q 'extra process layers' "$f"; }
check "apply --all appends the coding rules to AGENTS.md" 0 - r_all "$TOOL"
check "apply --all twice: exactly one block (idempotent)" 0 - r_idem "$TOOL"
check "text the user already has in AGENTS.md stays byte for byte in front of the block" 0 - r_keep "$TOOL"
check "--no-coding-rules leaves them out even with --all" 0 - r_off "$TOOL"
check "--coding-rules alone writes only the rules" 0 - r_only "$TOOL"
check "apply without --all / --coding-rules does not touch AGENTS.md" 0 - r_none "$TOOL"
check "revert restores AGENTS.md byte for byte" 0 - r_revert "$TOOL"
check "missing AGENTS.md is created, and removed again by revert" 0 - r_create "$TOOL"
check "missing AGENTS.md: second apply --all is byte-identical (no extra blank line)" 0 - r_create_idem "$TOOL"
check "CRLF AGENTS.md: idempotent apply, doctor passes, byte-exact revert" 0 - r_crlf "$TOOL"
check "trellis-implement patch instructs sub-agent to follow AGENTS.md coding rules" 0 - r_impl_ref "$TOOL"
check "doctor reports a missing coding-rules block" 0 - r_doctor "$TOOL"
check "doctor --fix puts the block back" 0 - r_fix "$TOOL"
check "the rules: 6 numbered rules, boundary validation, sub-agent case, no extra process layers" 0 - r_text "$TOOL"
reverse_file "apply --all writes the rules" trellis-plus.mjs 1 'codingRules: !NO_RULES && (ALL ||' 'codingRules: !NO_RULES && (false ||' r_all
reverse_file "writing the rules twice does not duplicate" trellis-plus.mjs 1 '  if (RULES_RE.test(t)) {
    const nt' '  if (false) {
    const nt' r_idem
reverse_file "missing AGENTS.md stays byte-identical on re-apply" trellis-plus.mjs 1 '(offset === 0 ? body : nl + body)' 'nl + body' r_create_idem
reverse_file "--no-coding-rules is honoured" trellis-plus.mjs 1 'codingRules: !NO_RULES && (' 'codingRules: (' r_off
reverse_file "--coding-rules alone" trellis-plus.mjs 1 'flag("coding-rules") ||' 'false ||' r_only
reverse_file "revert removes the block" trellis-plus.mjs 1 'unpatchRules(m0); ' '' r_revert
reverse_file "revert deletes an AGENTS.md that trellis-plus created" trellis-plus.mjs 1 'manifest?.createdAgentsMd && nt.trim() === ""' 'false' r_create
reverse_file "doctor checks the block" trellis-plus.mjs 1 'if (o.codingRules && !rulesPatched())' 'if (false)' r_doctor
reverse_file "the rules text keeps the boundary-validation qualifier" assets/patches/agents-md-rules.md 1 'validate only at system boundaries (user input, external calls)' 'never validate' r_text
reverse_file "the rules text covers the sub-agent case" assets/patches/agents-md-rules.md 1 'If you cannot ask (e.g. you are a sub-agent), pick the simplest reading and note it in your report.' '' r_text
reverse_file "agent-implement references AGENTS.md coding rules" assets/patches/agent-implement.md 1 'Coding Rules (trellis-plus)' 'Other' r_impl_ref
fi

if want U; then
echo "== U. trellis-plus status: workflow progress of the active tasks"
mkproj "$WORK/u"; cd "$W"; U="$W"; export TRELLIS_CONTEXT_ID=plusreg
startt() { ( cd "$W" && TRELLIS_PLUS_SKIP_GATE=1 python3 .trellis/scripts/task.py start "$1" --allow-empty-context >"$WORK/startt.log" 2>&1 ); }
TA="$(mkplan fu-a M)"; $G align "$TA" >/dev/null 2>&1
TB="$(newtask "$W" fu-b)"; $G tier "$TB" S --reason "regression: status S" >/dev/null 2>&1
TC="$(newtask "$W" fu-c)"
TBF="$(newtask "$W" fu-bf)"; $G flow "$TBF" bugfix --from "$TA" >/dev/null 2>&1
TCHD="$( ( cd "$W" && python3 .trellis/scripts/task.py create "child" --slug fu-chd --description "child task" --parent "$(basename "$TA")" >/dev/null 2>&1 ); ls -d "$W/.trellis/tasks/"*-fu-chd | sed "s#^$W/##" )"
TLEG="$(newtask "$W" fu-leg)"
python3 - "$W/$TLEG/task.json" <<'PY'
import json, sys
f = sys.argv[1]; d = json.load(open(f, encoding="utf8"))
d["meta"] = {"plus_tier": "S", "plus_flow": {"tier": "S", "steps": [{"id": "1.0", "name": "定级", "state": "done"}, {"id": "1.1", "name": "澄清与对齐", "state": "todo"}], "current": "1.1"}}
json.dump(d, open(f, "w", encoding="utf8"), indent=2)
PY
startt "$TA"   # `task.py create` makes the new task the session task: make TA the current one again
st() { node "${!#}/trellis-plus.mjs" status "$U" "${@:1:$#-1}"; }
st_default() { local o; o="$(node "${!#}/trellis-plus.mjs" status "$U" 2>&1)"; echo "$o" | grep -q "fu-a" && ! echo "$o" | grep -q "fu-b" && ! echo "$o" | grep -q "fu-c"; }
st_bootstrap() { ! node "${!#}/trellis-plus.mjs" status "$U" 2>&1 | grep -q "00-bootstrap"; }
st_progress() { node "${!#}/trellis-plus.mjs" status "$U" 2>&1 | grep -qF '[██░░░░░░] 2/8   next: 1.6 计划文档'; }
st_glyphs() { local o; o="$(node "${!#}/trellis-plus.mjs" status "$U" 2>&1)"; echo "$o" | grep -q '✔ 1.1' && echo "$o" | grep -q '▶ 1.6' && echo "$o" | grep -q '○ 1.4'; }
st_all() { local o; o="$(node "${!#}/trellis-plus.mjs" status "$U" --all 2>&1)"; echo "$o" | grep -q "fu-b" && echo "$o" | grep -q "tier not set" && echo "$o" | grep -q "choose the tier first"; }
st_json() { node "${!#}/trellis-plus.mjs" status "$U" --json 2>/dev/null | python3 -c 'import json,sys; d=json.load(sys.stdin); a=[x for x in d if x["task"].endswith("fu-a")][0]; assert a["tier"]=="M" and a["current"]=="1.6" and len(a["steps"])==8 and a["steps"][1]["done"] is True'; }
st_suggest() { python3 - "$W/$TA/task.json" <<'PY'
import json, sys
f = sys.argv[1]; d = json.load(open(f, encoding="utf8")); d["meta"]["plus_tier_suggested"] = "L"; json.dump(d, open(f, "w", encoding="utf8"), indent=2)
PY
  node "${!#}/trellis-plus.mjs" status "$U" 2>&1 | grep -q "tier M (suggested L, your choice is kept)"; }
st_done() { python3 - "$W/$TB/task.json" <<'PY'
import json, sys
f = sys.argv[1]; d = json.load(open(f, encoding="utf8")); d["status"] = "completed"; json.dump(d, open(f, "w", encoding="utf8"), indent=2)
PY
  local o; o="$(node "${!#}/trellis-plus.mjs" status "$U" --all 2>&1)"
  python3 - "$W/$TB/task.json" <<'PY'
import json, sys
f = sys.argv[1]; d = json.load(open(f, encoding="utf8")); d["status"] = "planning"; json.dump(d, open(f, "w", encoding="utf8"), indent=2)
PY
  echo "$o" | grep -q "7/7   all steps done"; }
st_noflow() { local o; o="$(node "${!#}/trellis-plus.mjs" status "$U" --all 2>&1)"; echo "$o" | grep -q "7/7\|0/7\|1/7" ; }
check "default: only the active task (in_progress) is listed" 0 - st_default "$TOOL"
check "the bootstrap task is not listed" 0 - st_bootstrap "$TOOL"
check "progress bar and the next step" 0 - st_progress "$TOOL"
check "done / current / todo glyphs" 0 - st_glyphs "$TOOL"
check "--all also lists planning tasks, with the missing tier called out" 0 - st_all "$TOOL"
check "--json is machine readable (tier, current step, 8 steps)" 0 - st_json "$TOOL"
check "an overridden tier shows the suggestion" 0 - st_suggest "$TOOL"
check "a completed task shows every step done" 0 - st_done "$TOOL"
check "not a Trellis project: exit 2" 2 "not a Trellis project" node "$TOOL/trellis-plus.mjs" status "$WORK"
EMPTY="$WORK/u-empty"; fresh "$EMPTY"; node "$TOOL/trellis-plus.mjs" apply "$EMPTY" --all >/dev/null 2>&1
st_empty() { node "${!#}/trellis-plus.mjs" status "$EMPTY" 2>&1 | grep -q "no active tasks"; }
check "no active task: says so (bootstrap does not count)" 0 - st_empty "$TOOL"
echo "{ broken" > "$W/$TC/task.json"
st_invalid() { node "${!#}/trellis-plus.mjs" status "$U" --all 2>&1 | grep -q "invalid task.json"; }
check "--all: a broken task.json is reported, not fatal" 0 - st_invalid "$TOOL"
echo '{"title":"x","status":"planning"}' > "$W/$TC/task.json"
st_bugfix() { local o; o="$(node "${!#}/trellis-plus.mjs" status "$U" --all 2>&1 | grep -A3 "fu-bf")"; echo "$o" | grep -q "flow bugfix (from .*fu-a)" && echo "$o" | grep -q "next: 1.6" && ! echo "$o" | grep -qE "tier not set|choose the tier first"; }
st_legacy() { node "${!#}/trellis-plus.mjs" status "$U" --all 2>&1 | grep -A3 "fu-leg" | grep -qF '[█░] 1/2   next: 1.1'; }
st_child()  { node "${!#}/trellis-plus.mjs" status "$U" --all 2>&1 | grep -E "fu-chd" | grep -q "tier M (inherited)"; }
check "bugfix task in status shows flow bugfix and bugfix progress (no tier prompt)" 0 - st_bugfix "$TOOL"
check "legacy v3.1.0 meta.plus_flow object is still read by status" 0 - st_legacy "$TOOL"
check "child feature task inherits parent tier in status" 0 - st_child "$TOOL"
reverse_file "default lists only active tasks" trellis-plus.mjs 1 '!(data.status === "in_progress" || name === current)' 'false' st_default
reverse_file "the bootstrap task is skipped" trellis-plus.mjs 1 '/^00-bootstrap/.test(name) || ' '' st_bootstrap
reverse_file "progress bar" trellis-plus.mjs 1 '"█".repeat(done)' '"░".repeat(done)' st_progress
reverse_file "current step glyph" trellis-plus.mjs 1 'x.id === v.current ? "▶" : "○"' '"○"' st_glyphs
reverse_file "--all lists every task" trellis-plus.mjs 1 'const all = flag("all")' 'const all = false' st_all
reverse_file "--json output" trellis-plus.mjs 1 'if (flag("json"))' 'if (false)' st_json
reverse_file "the suggestion is shown" trellis-plus.mjs 1 '${v.suggested ? ' '${false ? ' st_suggest
reverse_file "a completed task is all done" trellis-plus.mjs 1 'finished || x.state === "done"' 'x.state === "done"' st_done
reverse_file "status recognises bugfix flow" trellis-plus.mjs 1 'const isBugfix = m.plus_flow === "bugfix"' 'const isBugfix = false' st_bugfix
reverse_file "status inherits parent tier for child tasks" trellis-plus.mjs 1 'allData?.get(data.parent)?.meta?.plus_tier' 'null' st_child
fi


############################################################################################################

if want V; then
echo "== V. bugfix flow: flow / seed / bug-plan / pre-start / bug-verify / test + hook integration / ocr background / assets"
FXO="$HERE/fixtures/ocr"; export FAKE_OCR_LOG="$WORK/ocr-v.log"
mkproj "$WORK/v"; cd "$W"
mkdir -p src/test/java/com/acme
printf 'package com.acme;\nimport org.junit.jupiter.api.Test;\nclass OrderServiceTest {\n @Test void create_ok() {}\n}\n' > src/test/java/com/acme/OrderServiceTest.java
printf 'package com.acme;\npublic class StringUtil {\n public static String trim(String s) {\n  return s == null ? "" : s.trim();\n }\n}\n' > src/main/java/com/acme/StringUtil.java
printf 'package com.acme;\nimport org.junit.jupiter.api.Test;\nclass StringUtilTest {\n @Test void trim_ok() {}\n}\n' > src/test/java/com/acme/StringUtilTest.java
git add -A >/dev/null 2>&1; gc -m "s baseline"

# a valid bugfix.md for OrderService#create (the fixture java file; line 7 is `public Long create(OrderDTO dto) {`)
bugdoc() { cat > "$W/$1/bugfix.md" <<'BUGX'
# Bugfix：重复订单号被重复创建

关联任务：无

## 1 现象与复现

| 前置条件/输入 | 期望 | 实际 |
| --- | --- | --- |
| 同一订单号提交两次 | 第二次被拒绝 | 创建了两条订单 |

## 2 根因

`OrderService.java:7#create` 创建前没有按订单号查重，直接写库，重复订单号被写入两次。

## 3 修复方案

在 OrderService#create 写库之前先按订单号查询，已存在则抛出 IllegalStateException 且不再写库；入参校验、返回值和事务边界保持不变，只增加这一处前置判断。

## 4 允许改动文件

| 文件 | 改什么 |
| --- | --- |
| `src/main/java/com/acme/OrderService.java` | create 增加查重 |
| `src/test/java/com/acme/OrderServiceTest.java` | 新增回归用例 |

## 5 回归测试

| 测试类#方法 | 修复前（失败命令与摘要） |
| --- | --- |
| OrderServiceTest#create_duplicateNo_rejected | mvn -q test -Dtest=OrderServiceTest → expected IllegalStateException but nothing was thrown |

## 6 影响面

| 符号 | 引用数 | 处置 |
| --- | --- | --- |
| OrderService#create | `git grep -n "create("` → 1 | 唯一调用方 OrderController#post，行为兼容 |

## 7 高风险处置

无

## 8 范围确认

无
BUGX
}
mkbug() { local t; t="$(newtask "$W" "$1")"; $G flow "$t" bugfix >/dev/null 2>&1; $G seed "$t" >/dev/null 2>&1; bugdoc "$t"; echo "$t"; }
# the same document for StringUtil#trim (a fix that is NOT in a Service/Controller)
bugdoc_util() { bugdoc "$1"; sed -i.bak -e 's|OrderService.java:7#create|StringUtil.java:3#trim|; s|OrderServiceTest|StringUtilTest|g; s|OrderService|StringUtil|g; s|create_duplicateNo_rejected|trim_blank_returnsEmpty|g' "$W/$1/bugfix.md"; rm -f "$W/$1/bugfix.md.bak"; }
sfix_order() { echo "// fix" >> src/main/java/com/acme/OrderService.java; printf 'package com.acme;\nimport org.junit.jupiter.api.Test;\nclass OrderServiceTest {\n @Test void create_ok() {}\n @Test void create_duplicateNo_rejected() {}\n}\n' > src/test/java/com/acme/OrderServiceTest.java; }
sreset() { git checkout -q -- . ; git clean -fdq src mod-a mod-b db >/dev/null 2>&1; rm -rf mod-a mod-b db; }
setbf() { python3 - "$W/.trellis/plus/plus.config.json" "$1" "$2" <<'PYS'
import json, sys
f = sys.argv[1]; d = json.load(open(f, encoding="utf8")); k = sys.argv[2]
v = json.loads(sys.argv[3])
if k.startswith("gates."): d.setdefault("gates", {})[k[6:]] = v
else: d.setdefault("bugfix", {})[k] = v
json.dump(d, open(f, "w", encoding="utf8"), indent=2)
PYS
}
cfgreset() { git checkout -q -- .trellis/plus/plus.config.json; }
# setcfg is defined by group N; S must also run alone (ONLY=S)
type setcfg >/dev/null 2>&1 || setcfg() { python3 - "$W/.trellis/plus/plus.config.json" "$1" <<'PY2'
import json, sys
f = sys.argv[1]; d = json.load(open(f, encoding="utf8")); d.pop("profile", None); d.pop("gates", None); d.update(json.loads(sys.argv[2])); json.dump(d, open(f, "w", encoding="utf8"), indent=2)
PY2
}
flow_meta() { python3 - "$W/$1/task.json" "$2" "$3" <<'PYS'
import json, sys
m = json.load(open(sys.argv[1], encoding="utf8")).get("meta", {})
want_flow = sys.argv[2] if sys.argv[2] != "-" else None; want_src = sys.argv[3] if sys.argv[3] != "-" else None
assert m.get("plus_flow") == want_flow, m
assert m.get("plus_bug_source") == want_src, m
print("meta ok:", m.get("plus_flow"), m.get("plus_bug_source"))
PYS
}

# ---------------- S1. gate flow ----------------
SRC="$(newtask "$W" bsrc)"; $G tier "$SRC" L >/dev/null 2>&1
TF="$(newtask "$W" bf1)"
check "flow: a new task is a feature task" 0 "^flow: feature$" $G flow "$TF"
check "flow bugfix --from <existing task> sets the flow and remembers the source" 0 "flow bugfix set .*\(from .*bsrc\)" $G flow "$TF" bugfix --from "$SRC"
check "...meta.plus_flow / meta.plus_bug_source are stored in task.json" 0 "meta ok: bugfix .*bsrc" flow_meta "$TF" bugfix "$(basename "$SRC")"
check "...and the flow is shown with its source" 0 "^flow: bugfix \(from .*bsrc\)$" $G flow "$TF"
check "flow bugfix --from <unknown task> is a usage error" 2 "--from: task not found: nope" $G flow "$TF" bugfix --from nope
check "flow bugfix --from <the task itself> is a usage error" 2 "--from cannot be the task itself" $G flow "$TF" bugfix --from "$TF"
check "flow bugfix --from without a value is a usage error" 2 "--from needs the task" $G flow "$TF" bugfix --from
check "an unknown flow value is a usage error" 2 "flow must be bugfix or feature" $G flow "$TF" hotfix
check "flow feature clears both keys again" 0 "flow feature set" $G flow "$TF" feature
check "...(meta has neither key)" 0 "meta ok: None None" flow_meta "$TF" - -
check "flow bugfix without --from is allowed (no source)" 0 "flow bugfix set" $G flow "$TF" bugfix
# flow bugfix clears plus_tier (and suggested/override); cmdTier refuses setting S/M/L on a bugfix task
TTIER="$(newtask "$W" bft)"; echo "// x" >> src/main/java/com/acme/OrderService.java; $G tier "$TTIER" S --reason "initially small" >/dev/null 2>&1; git checkout -q -- .
check "flow bugfix clears an existing plus_tier" 0 "flow bugfix set" $G flow "$TTIER" bugfix
python3 - "$W/$TTIER/task.json" <<'PYS'
import json, sys
m = json.load(open(sys.argv[1], encoding="utf8")).get("meta", {})
assert "plus_tier" not in m and "plus_tier_reason" not in m, m
assert "plus_tier_suggested" not in m and "plus_tier_override" not in m, m
assert m.get("plus_progress", {}).get("flow") == "bugfix", m
PYS
[ $? -eq 0 ] && ok "...meta.plus_tier, reason, suggested, override removed and bugfix plus_progress initialized" || bad "...meta.plus_tier, reason, suggested, override removed and bugfix plus_progress initialized"
reverse "flow bugfix clears plus_tier" 1 '    delete meta.plus_tier
    delete meta.plus_tier_reason' '    /* kept */' chk 0 - bash -c "cd '$W' && t=\$(ls -d .trellis/tasks/*-bft | head -1) && node .trellis/plus/gate.mjs flow \"\$t\" feature >/dev/null && node .trellis/plus/gate.mjs tier \"\$t\" S --reason 'small task' >/dev/null && node .trellis/plus/gate.mjs flow \"\$t\" bugfix >/dev/null && python3 -c \"import json,sys; m=json.load(open('\$t/task.json')).get('meta',{}); sys.exit(0 if 'plus_tier' not in m else 1)\""
check "tier query on a bugfix task says no tier applies" 0 "flow bugfix uses no S/M/L tier" $G tier "$TTIER"
check "tier S/M/L cannot be set on a bugfix task" 1 "task is in flow bugfix .*flow <task> feature" $G tier "$TTIER" S --reason "should fail"
cmdtier_refuses_bf() { $G flow "$TTIER" bugfix >/dev/null 2>&1; chk 1 "task is in flow bugfix" $G tier "$TTIER" S --reason "should fail"; }
reverse "cmdTier refuses bugfix tasks" 1 'if (taskFlow(taskDir).bugfix) {
    if (!value)' 'if (false) {
    if (!value)' cmdtier_refuses_bf
reverse "flow is stored in meta" 1 '    meta.plus_flow = "bugfix"' '    meta.plus_flow = "feature"' chk 0 "^flow: bugfix$" bash -c "$G flow '$TF' bugfix >/dev/null; $G flow '$TF'"
reverse "--from must name an existing task" 1 'if (!sd) fail2(' 'if (false) fail2(' chk 2 "task not found: nope" $G flow "$TF" bugfix --from nope
reverse "--from cannot be the task itself" 1 'if (resolve(sd) === resolve(taskDir)) fail2(' 'if (false) fail2(' chk 2 "cannot be the task itself" $G flow "$TF" bugfix --from "$TF"
reverse "flow feature clears the source" 1 '} else { delete meta.plus_flow; delete meta.plus_bug_source; if (meta.plus_progress?.flow === "bugfix") delete meta.plus_progress }' '} else { /* kept */ }' chk 0 "meta ok: None None" bash -c "cd '$W' && node .trellis/plus/gate.mjs flow '$TF' bugfix --from '$SRC' >/dev/null && node .trellis/plus/gate.mjs flow '$TF' feature >/dev/null && python3 -c \"import json,sys; m=json.load(open('$W/$TF/task.json')).get('meta',{}); assert 'plus_flow' not in m and 'plus_bug_source' not in m and 'plus_progress' not in m; print('meta ok: None None')\""
# flow feature must NOT erase feature progress; child bugfix under tiered parent must keep plus_flow=bugfix across all gates
TFEAT_KEEP="$(newtask "$W" bfkeep)"; $G tier "$TFEAT_KEEP" M --reason "keep feature progress" >/dev/null 2>&1
$G flow "$TFEAT_KEEP" feature >/dev/null 2>&1
feat_prog_kept() { python3 -c "import json; m=json.load(open('$W/$TFEAT_KEEP/task.json')).get('meta',{}); sys.exit(0 if m.get('plus_progress',{}).get('tier')=='M' else 1)" ; }
python3 -c "import json,sys; m=json.load(open('$W/$TFEAT_KEEP/task.json')).get('meta',{}); assert m.get('plus_progress',{}).get('tier')=='M', m" && ok "flow feature preserves existing feature plus_progress" || bad "flow feature preserves existing feature plus_progress"
reverse "flow feature preserves feature progress" 1 'if (meta.plus_progress?.flow === "bugfix") delete meta.plus_progress' 'delete meta.plus_progress' chk 0 - bash -c "cd '$W' && t=\$(ls -d .trellis/tasks/*-bfkeep | head -1) && node .trellis/plus/gate.mjs tier \"\$t\" M --reason 'keep feature progress' >/dev/null && node .trellis/plus/gate.mjs flow \"\$t\" feature >/dev/null && python3 -c \"import json,sys; m=json.load(open('\$t/task.json')).get('meta',{}); sys.exit(0 if m.get('plus_progress',{}).get('tier')=='M' else 1)\""
TCHI_BF="$( ( cd "$W" && python3 .trellis/scripts/task.py create "child bug" --slug bchi --description "child bug" --parent "$(basename "$SRC")" >/dev/null 2>&1 ); ls -d "$W/.trellis/tasks/"*-bchi | sed "s#^$W/##" )"
$G flow "$TCHI_BF" bugfix >/dev/null 2>&1; bugdoc "$TCHI_BF"
child_bf_safe() { local t="$1"; $G anchors "$t" >/dev/null 2>&1; $G bug-plan "$t" >/dev/null 2>&1; $G pre-start "$t" >/dev/null 2>&1; python3 - "$W/$t/task.json" <<'PYS'
import json, sys
m = json.load(open(sys.argv[1], encoding="utf8")).get("meta", {})
assert m.get("plus_flow") == "bugfix", m
p = m.get("plus_progress", {})
assert p.get("flow") == "bugfix" and p.get("current") == "2.1", p
done = [x["id"] for x in p["steps"] if x["state"] == "done"]
assert done == ["1.0", "1.6", "1.4"], done
PYS
}
check "child bugfix under tiered parent keeps meta.plus_flow=bugfix and advances bugfix progress" 0 - child_bf_safe "$TCHI_BF"
reverse "recordStep handles bugfix separately from inherited parent tier" 1 'if (fl.bugfix) {' 'if (false) {' chk 0 - child_bf_safe "$TCHI_BF"
# lint-plan on a bugfix task must NOT mark bugfix 1.6 done
TBF_LP="$(newtask "$W" bflp)"; $G flow "$TBF_LP" bugfix >/dev/null 2>&1
$G lint-plan "$TBF_LP" >/dev/null 2>&1
python3 -c "import json; p=json.load(open('$W/$TBF_LP/task.json'))['meta']['plus_progress']; assert p['current']=='1.6', p" && ok "lint-plan on bugfix does not falsely mark 1.6 done" || bad "lint-plan on bugfix does not falsely mark 1.6 done"
reverse "feature-only gate commands do not advance bugfix progress" 1 'if (taskFlow(taskDir).bugfix ? FEATURE_ONLY_FLOW_CMDS.has(cmd) : BUGFIX_ONLY_FLOW_CMDS.has(cmd)) return' '' chk 0 - bash -c "cd '$W' && t=\$(ls -d .trellis/tasks/*-bflp | head -1) && node .trellis/plus/gate.mjs flow \"\$t\" feature >/dev/null && node .trellis/plus/gate.mjs flow \"\$t\" bugfix >/dev/null && node .trellis/plus/gate.mjs lint-plan \"\$t\" >/dev/null && python3 -c \"import json,sys; p=json.load(open('\$t/task.json'))['meta']['plus_progress']; sys.exit(0 if p['current']=='1.6' else 1)\""

# ---------------- S2. seed in the bugfix flow ----------------
TS="$(newtask "$W" bf2)"; $G flow "$TS" bugfix --from "$SRC" >/dev/null 2>&1
check "seed (bugfix) needs no tier and creates bugfix.md" 0 "created .*bugfix.md" $G seed "$TS"
[ -f "$W/$TS/bugfix.md" ] && [ ! -f "$W/$TS/design.md" ] && [ ! -f "$W/$TS/implement.md" ] && [ ! -e "$W/$TS/research/code-map.md" ] && ok "...no design.md / implement.md / code-map" || bad "...no design.md / implement.md / code-map"
grep -q "^关联任务：$(basename "$SRC")$" "$W/$TS/bugfix.md" && ok "...关联任务 is pre-filled from --from" || bad "...关联任务 is pre-filled from --from"
reverse "seed pre-fills 关联任务 from --from" 1 'if (fl.source) tpl = tpl.replace(' 'if (false) tpl = tpl.replace(' chk 0 - bash -c "cd '$W' && rm -f '$W/$TS/bugfix.md' && node .trellis/plus/gate.mjs seed '$TS' >/dev/null && grep -q '^关联任务：$(basename "$SRC")$' '$W/$TS/bugfix.md'"
LAST="$(grep -c "$TS/bugfix.md" "$W/$TS/implement.jsonl" "$W/$TS/check.jsonl" | tr '\n' ' ')"; has "...bugfix.md itself reaches both sub-agents' manifests" "implement.jsonl:1 .*check.jsonl:1"
bugfix_in_jsonl() { local t; t="$(newtask "$W" "sbinj$RANDOM")"; $G flow "$t" bugfix >/dev/null 2>&1; $G seed "$t" >/dev/null 2>&1; grep -q 'bugfix.md' "$W/$t/implement.jsonl" && grep -q 'bugfix.md' "$W/$t/check.jsonl"; }
reverse "bugfix.md is injected into sub-agent manifests" 1 '[relative(ROOT, dst).replace(/\\/g, "/"), "[plus] bugfix.md: root cause, minimal fix plan, allowed files and regression tests"],' '' chk 0 - bugfix_in_jsonl
! grep -q "TBD" "$W/$TS/prd.md" && grep -q "bugfix.md" "$W/$TS/prd.md" && ok "...untouched Trellis prd.md TBD skeleton is replaced with a pointer to bugfix.md" || bad "...untouched Trellis prd.md TBD skeleton is replaced with a pointer to bugfix.md"
prd_replaced_ok() { local t; t="$(newtask "$W" "sbprd$RANDOM")"; $G flow "$t" bugfix >/dev/null 2>&1; $G seed "$t" >/dev/null 2>&1; ! grep -q 'TBD' "$W/$t/prd.md" && grep -q 'bugfix.md' "$W/$t/prd.md"; }
reverse "untouched prd.md skeleton is replaced for bugfix" 1 'if (curPrd !== null && PRD_SKELETON_RE.test(curPrd)' 'if (false && PRD_SKELETON_RE.test(curPrd)' chk 0 - prd_replaced_ok
LAST="$(grep -c 'plus-testing-guide' "$W/$TS/implement.jsonl" "$W/$TS/check.jsonl" | tr '\n' ' ')"; has "...the unit-test guide is registered once per manifest" "implement.jsonl:1 .*check.jsonl:1"
LAST="$(grep -c "$(basename "$SRC")/prd.md" "$W/$TS/implement.jsonl" "$W/$TS/check.jsonl" | tr '\n' ' ')"; has "...the source task's prd.md reaches both sub-agents' manifests" "implement.jsonl:1 .*check.jsonl:1"
check "seed twice keeps bugfix.md and does not duplicate entries" 0 "bugfix.md exists — kept" $G seed "$TS"
LAST="$(grep -c 'plus-testing-guide' "$W/$TS/implement.jsonl")"; has "...(still exactly one guide entry)" "^1$"
seed_bug_ok() { local t; t="$(newtask "$W" "sb$RANDOM")"; $G flow "$t" bugfix >/dev/null 2>&1; $G seed "$t" >/dev/null 2>&1; [ -f "$W/$t/bugfix.md" ] && [ ! -f "$W/$t/design.md" ]; }
chk 0 - seed_bug_ok && ok "seed helper holds on the intact gate" || bad "seed helper holds on the intact gate"
reverse "seed branches on the flow" 1 'if (taskFlow(taskDir).bugfix) return seedBugfix(taskDir)' 'if (false) return seedBugfix(taskDir)' chk 0 - seed_bug_ok
src_in_jsonl() { local t; t="$(newtask "$W" "sj$RANDOM")"; $G flow "$t" bugfix --from "$SRC" >/dev/null 2>&1; $G seed "$t" >/dev/null 2>&1; grep -q "$(basename "$SRC")/prd.md" "$W/$t/implement.jsonl"; }
chk 0 - src_in_jsonl && ok "source-task helper holds on the intact gate" || bad "source-task helper holds on the intact gate"
reverse "the source task's prd.md / design.md are injected" 1 'if (srcDir) for (const f of ["prd.md", "design.md"])' 'if (false) for (const f of ["prd.md", "design.md"])' chk 0 - src_in_jsonl
LAST="$(sed 's/【填写[^】]*】//g' "$TOOL/assets/plus/templates/bugfix.md" | python3 -c 'import re,sys; t=re.sub(r"<!--.*?-->","",sys.stdin.read(),flags=re.S); print("HIT" if re.search(r"\bTBD\b|\bTODO\b|\bXXX\b|待补充|待定|\{\{[^}]*\}\}",t) else "CLEAN")')"; has "template bugfix.md: instruction text contains no placeholder keyword" "^CLEAN$"

# ---------------- S3. bug-plan ----------------
TP="$(mkbug bp)"
check "bug-plan: a complete bugfix.md passes" 0 "2 allowed file\(s\), 1 regression test\(s\)" $G bug-plan "$TP"
TU="$(newtask "$W" bpu)"; $G flow "$TU" bugfix >/dev/null 2>&1; $G seed "$TU" >/dev/null 2>&1
check "bug-plan: the unfilled template fails (placeholders)" 1 "bugfix.md:[0-9]+ unresolved placeholder" $G bug-plan "$TU"
check "bug-plan on a feature task is refused" 1 "task is not a bugfix-flow task" $G bug-plan "$SRC"
TN="$(newtask "$W" bpn)"; $G flow "$TN" bugfix >/dev/null 2>&1
check "bug-plan without bugfix.md fails" 1 "bugfix.md missing" $G bug-plan "$TN"
reverse "bug-plan needs a bugfix-flow task" 1 'if (!fl.bugfix) { rep.error("task is not a bugfix-flow task — run' 'if (false) { rep.error("task is not a bugfix-flow task — run' chk 1 "task is not a bugfix-flow task" $G bug-plan "$SRC"
reverse "bug-plan needs bugfix.md" 1 'if (raw === null) { rep.error("bugfix.md missing — run `gate seed <task>`, then fill it (skill plus-bugfix)"); return rep }' 'if (raw === null) { raw = "" }' chk 1 "bugfix.md missing" $G bug-plan "$TN"
reverse "placeholders are errors" 1 '  placeholders("bugfix.md", txt, rep)
' '' chk 1 "unresolved placeholder" $G bug-plan "$TU"

P="$W/$TP/bugfix.md"; goodb() { bugdoc "$TP"; }
dropsection "$P" "## 3 修复方案"
check "a missing required section fails" 1 'bugfix.md missing section "## 3 修复方案"' $G bug-plan "$TP"
reverse "required sections" 1 'if (!s) rep.error(`bugfix.md missing section' 'if (false) rep.error(`bugfix.md missing section' chk 1 'missing section "## 3 修复方案"' $G bug-plan "$TP"
goodb; python3 - "$P" <<'PYS'
import sys
f = sys.argv[1]; s = open(f, encoding="utf8").read(); a = s.index("## 7 高风险处置"); b = s.index("## 8 范围确认")
open(f, "w", encoding="utf8").write(s[:a] + "## 7 高风险处置\n\n" + s[b:])
PYS
check "an empty section fails (影响面 / 高风险处置: write 无：原因)" 1 'section "7 高风险处置" is empty \(write 无' $G bug-plan "$TP"
reverse "empty section check" 1 'else if (s.body.replace(/\s+/g, "").length === 0) rep.error(' 'else if (false) rep.error(' chk 1 "is empty" $G bug-plan "$TP"

goodb; editall "$P" '`OrderService.java:7#create` 创建前' '创建前'
check "a root cause without a code anchor fails" 1 "cite the root cause as a code anchor" $G bug-plan "$TP"
reverse "root cause needs an anchor" 1 'seen) === 0) rep.error(' 'seen) === 99) rep.error(' chk 1 "cite the root cause as a code anchor" $G bug-plan "$TP"
goodb; editall "$P" "OrderService.java:7#create" "OrderService.java:30#create"
check "a root-cause anchor with a line out of range fails" 1 "bugfix.md 根因: anchor .*OrderService.java:30#create — line out of range" $G bug-plan "$TP"
goodb; editall "$P" "OrderService.java:7#create" "OrderService.java:7#placeOrderV2"
check "a root-cause anchor with a hallucinated symbol fails" 1 'symbol "placeOrderV2" not found within' $G bug-plan "$TP"
reverse "root-cause anchors are verified" 1 'verifyAnchors(rc.body, "bugfix.md 根因", rep, cfg.planning, seen)' 'seen.size' chk 1 'symbol "placeOrderV2" not found within' $G bug-plan "$TP"
goodb; editall "$P" "OrderService#create 写库之前先按订单号查询" "OrderService.java:30#create 写库之前先按订单号查询"
check "an anchor in the fix plan is verified too" 1 "bugfix.md 修复方案: anchor .*:30#create — line out of range" $G bug-plan "$TP"
reverse "fix-plan anchors are verified" 1 'verifyAnchors(fp.body, "bugfix.md 修复方案", rep, cfg.planning, new Set())' '0' chk 1 "bugfix.md 修复方案: anchor" $G bug-plan "$TP"

goodb; python3 - "$P" <<'PYS'
import sys
f = sys.argv[1]; s = open(f, encoding="utf8").read(); a = s.index("在 OrderService#create 写库之前"); b = s.index("## 4 允许改动文件")
open(f, "w", encoding="utf8").write(s[:a] + "改一下查重逻辑。\n\n" + s[b:])
PYS
check "a fix plan that says too little fails (the plan must be written out)" 1 "修复方案 is too short" $G bug-plan "$TP"
reverse "fix plan length" 1 '.length < 40) rep.error("bugfix.md 修复方案 is too short' '.length < 0) rep.error("bugfix.md 修复方案 is too short' chk 1 "修复方案 is too short" $G bug-plan "$TP"

goodb; editall "$P" "| 同一订单号提交两次 | 第二次被拒绝 | 创建了两条订单 |" "| 同一订单号提交两次 | 第二次被拒绝 | |"
check "a reproduction row with an empty cell fails" 1 "every row needs 前置条件/输入, 期望 and 实际" $G bug-plan "$TP"
reverse "reproduction cells" 1 'Object.values(r).some((v) => !String(v).trim())' 'false' chk 1 "every row needs 前置条件" $G bug-plan "$TP"

goodb; editall "$P" "src/main/java/com/acme/OrderService.java\` | create 增加查重" "src/main/java/com/acme/Ghost.java\` | create 增加查重"
check "an allowed file that does not exist fails" 1 'Ghost.java` does not exist' $G bug-plan "$TP"
editall "$P" "Ghost.java\` | create 增加查重" "Ghost.java\` | 新增 create 增加查重"
check "...the same file marked 新增 passes" 0 "PASS" $G bug-plan "$TP"
goodb; editall "$P" "src/main/java/com/acme/OrderService.java\` | create 增加查重" "src/main/java/com/acme/Ghost.java\` | create 增加查重"
reverse "allowed files must exist unless 新增" 1 'if (a.cands.length === 0 && !a.isNew) rep.error(' 'if (false) rep.error(' chk 1 "does not exist" $G bug-plan "$TP"
goodb; editall "$P" "src/main/java/com/acme/OrderService.java\`" "OrderService.java\`"
check "a bare file name in 允许改动文件 resolves" 0 "PASS" $G bug-plan "$TP"
goodb; python3 - "$P" <<'PYS'
import sys
f = sys.argv[1]; s = open(f, encoding="utf8").read(); a = s.index("| 文件 | 改什么 |"); b = s.index("## 5 回归测试")
open(f, "w", encoding="utf8").write(s[:a] + "改 OrderService 的 create 方法即可。\n\n" + s[b:])
PYS
check "允许改动文件 without a table fails" 1 "needs a table \(文件 \| 改什么\)" $G bug-plan "$TP"
reverse "allowed files table" 1 'if (al.length === 0) rep.error(' 'if (false) rep.error(' chk 1 "needs a table" $G bug-plan "$TP"

goodb; editall "$P" "| OrderServiceTest#create_duplicateNo_rejected |" "| 回归用例 |"
check "a regression test not written as 测试类#方法 fails" 1 'is not written as 测试类#方法' $G bug-plan "$TP"
reverse "regression test format" 2 'if (!g.cls) { rep.error(`bugfix.md 回归测试:' 'if (false) { rep.error(`bugfix.md 回归测试:' chk 1 "is not written as 测试类#方法" $G bug-plan "$TP"
goodb; editall "$P" "OrderServiceTest#create_duplicateNo_rejected" "GhostTest#create_x"
check "a regression test class that does not exist (and is not listed 新增) fails" 1 "test class GhostTest not found under src/test" $G bug-plan "$TP"
editall "$P" "| 新增回归用例 |" "| 新增回归用例 |
| \`src/test/java/com/acme/GhostTest.java\` | 新增 |"
check "...listed as 新增 in 允许改动文件 it passes" 0 "PASS" $G bug-plan "$TP"
goodb; editall "$P" "OrderServiceTest#create_duplicateNo_rejected" "GhostTest#create_x"
reverse "regression test class must exist" 1 'if (testFilesOf(g.cls).length === 0 && !listed) rep.error(' 'if (false) rep.error(' chk 1 "not found under src/test" $G bug-plan "$TP"
goodb; editall "$P" "| mvn -q test -Dtest=OrderServiceTest → expected IllegalStateException but nothing was thrown |" "| 待先红验证 |"
check "bug-plan accepts 待先红验证 in section 5 (no code edit needed before task.py start)" 0 "PASS" $G bug-plan "$TP"
reverse "bug-plan allows 待先红验证" 1 'if (!BEFORE_PENDING_RE.test(b) && b.replace(/\s+/g, "").length < 6)' 'if (b.replace(/\s+/g, "").length < 6)' chk 0 "PASS" $G bug-plan "$TP"
goodb; editall "$P" "| mvn -q test -Dtest=OrderServiceTest → expected IllegalStateException but nothing was thrown |" "| |"
check "a regression test without 待先红验证 or before-fix result fails" 1 'needs either "待先红验证" .* or the before-fix result' $G bug-plan "$TP"
reverse "before-fix evidence" 1 'if (!BEFORE_PENDING_RE.test(b) && b.replace(/\s+/g, "").length < 6) rep.error(' 'if (false) rep.error(' chk 1 "before-fix result" $G bug-plan "$TP"
# bug-plan pre-checks scale and high-risk files listed in section 4 (before coding starts)
goodb; editall "$P" "| 新增回归用例 |" "| 新增回归用例 |
| \`pom.xml\` | 新增依赖 |"
check "bug-plan pre-checks planned pom.xml without 7 高风险处置 -> fails" 1 "high-risk change \(build file \(pom.xml / build.gradle\)\)" $G bug-plan "$TP"
editall "$P" "## 7 高风险处置

无" "## 7 高风险处置

新增 pom 依赖用于修 bug；回滚：删除该依赖；兼容：无破坏"
check "...with 7 高风险处置 filled, bug-plan passes" 0 "PASS" $G bug-plan "$TP"
goodb; editall "$P" "| 新增回归用例 |" "| 新增回归用例 |
| \`src/main/java/com/acme/AService.java\` | 新增 1 |
| \`src/main/java/com/acme/BService.java\` | 新增 2 |
| \`src/main/java/com/acme/CService.java\` | 新增 3 |"
check "bug-plan pre-checks >3 planned Service/Controller files -> fails without confirmed 7 高风险处置" 1 "not a minimal fix: 4 Service/Controller file\(s\)" $G bug-plan "$TP"
reverse "bug-plan pre-checks scale/risk" 1 'checkBugfixScaleAndRisk(plannedFiles, secs, cfg, rep, "bug-plan")' '0' chk 1 "not a minimal fix" $G bug-plan "$TP"
editall "$P" "## 7 高风险处置

无" "## 7 高风险处置

公共状态机跨类修复；回滚：整组提交回退；兼容：接口不变（用户确认：张三 2026-11-19）"
check "...escalated with confirmed 7 高风险处置 (用户确认), bug-plan passes" 0 "high-risk bugfix escalated .*confirmed in bugfix.md 7 高风险处置" $G bug-plan "$TP"
reverse "escalation requires 用户确认 in section 7" 1 'return { ok, confirmed: ok && USER_CONFIRM_RE.test(hr) }' 'return { ok, confirmed: ok }' chk 1 "not a minimal fix" bash -c "cd '$W' && cp '$P' '$P.bk' && sed -i.s 's/（用户确认：张三 2026-11-19）//' '$P' && rm -f '$P.s' && node .trellis/plus/gate.mjs bug-plan '$TP'; rc=\$?; mv '$P.bk' '$P'; exit \$rc"
goodb; python3 - "$P" <<'PYS'
import sys
f = sys.argv[1]; s = open(f, encoding="utf8").read(); a = s.index("| 测试类#方法 |"); b = s.index("## 6 影响面")
open(f, "w", encoding="utf8").write(s[:a] + "补一个单测。\n\n" + s[b:])
PYS
check "a bug fix without any regression test row fails (a unit test is mandatory)" 1 "needs a table row per test" $G bug-plan "$TP"
reverse "a regression test is mandatory" 1 'if (rg.length === 0) rep.error("bugfix.md 回归测试: needs' 'if (false) rep.error("bugfix.md 回归测试: needs' chk 1 "needs a table row per test" $G bug-plan "$TP"

goodb; editall "$P" "| 唯一调用方 OrderController#post，行为兼容 |" "| |"
check "an impact row without 处置 fails" 1 'OrderService#create" has no 处置' $G bug-plan "$TP"
reverse "impact disposition" 1 'if (!col(r, ["处置"]).trim()) {' 'if (false) {' chk 1 "has no 处置" $G bug-plan "$TP"
goodb; editall "$P" '`git grep -n "create("` → 1' '`git grep -n "create("` → 7'
check "7 references without 高风险 fails" 1 'has 7 references \(>= 5\) — mark it 高风险' $G bug-plan "$TP"
editall "$P" "| 唯一调用方 OrderController#post，行为兼容 |" "| 高风险：调用方靠回归用例保持兼容 |"
check "...marked 高风险 passes" 0 "PASS" $G bug-plan "$TP"
goodb; editall "$P" '`git grep -n "create("` → 1' '`git grep -n "create("` → 7'
reverse "high-risk references" 1 'n >= cfg.planning.highRiskRefs &&' 'false &&' chk 1 "has 7 references" $G bug-plan "$TP"
goodb; python3 - "$W/$TP/task.json" <<'PYS'
import json, sys
f = sys.argv[1]; d = json.load(open(f)); d["meta"]["plus_bug_source"] = "no-such-task"; json.dump(d, open(f, "w"), indent=2)
PYS
check "a source task that is not there only warns" 0 "WARN +source task no-such-task" $G bug-plan "$TP"
reverse "source task warning" 1 'if (fl.source && !taskDirByName(fl.source)) rep.warn(' 'if (false) rep.warn(' chk 0 "WARN +source task" $G bug-plan "$TP"
goodb

# ---------------- S4. pre-start, status and the feature gates ----------------
TH="$(mkbug hs)"
check "pre-start: a bugfix task needs no tier, no prd.md, no align" 0 "== bug-plan" $G pre-start "$TH"
LAST="$($G pre-start "$TH" 2>&1)"; hasnt "...and runs neither align, lint-plan nor design-review" "== align|== lint-plan|== design-review|task has no tier"
check "pre-start: the unfilled template is refused" 1 "unresolved placeholder" $G pre-start "$TU"
check "task.py start is refused for the unfilled bugfix task" 1 "pre-start gate failed" bash -c "cd '$W' && python3 .trellis/scripts/task.py start '$TU'"
check "task.py start is allowed for a complete bugfix.md" 0 - bash -c "cd '$W' && python3 .trellis/scripts/task.py start '$TH'"
check "...and meta.plus_flow survives task.py start" 0 "meta ok: bugfix None" flow_meta "$TH" bugfix -
reverse "pre-start branches on the flow" 1 'if (taskFlow(taskDir).bugfix) return [runGate("bugfix"' 'if (false) return [runGate("bugfix"' chk 0 "== bug-plan" $G pre-start "$TH"
reverse "pre-start runs bug-plan" 1 'return [runGate("bugfix", cfg, "bug-plan", () => bugfixPlan(taskDir, cfg)), runGate("manifests"' 'return [runGate("bugfix", cfg, "bug-plan", () => new Report("x")), runGate("manifests"' chk 1 "unresolved placeholder" $G pre-start "$TU"
check "status: shows the flow, bug-plan and the next step" 0 "flow: bugfix" $G status "$TH"
has "...status: bug-plan is listed as passed" "✓ bug-plan"
has "...next step points at the fix and the gates" "next: bug-plan passes"
check "status: an unfilled bugfix.md reports the failing bug-plan" 0 "✗ bug-plan — [0-9]+ problem" $G status "$TU"
reverse "status branches on the flow" 1 'if (taskFlow(taskDir).bugfix) return statusBugfix(taskDir, cfg)' 'if (false) return statusBugfix(taskDir, cfg)' chk 0 "flow: bugfix" $G status "$TH"
check "align on a bugfix task says it belongs to the feature flow" 0 "flow bugfix: this gate belongs to the feature flow" $G align "$TH"
check "lint-plan on a bugfix task: same" 0 "flow bugfix: this gate belongs to the feature flow" $G lint-plan "$TH"
check "design-review on a bugfix task: same" 0 "flow bugfix: this gate belongs to the feature flow" $G design-review "$TH"
reverse "feature gates step aside for a bugfix task" 3 'if (taskFlow(taskDir).bugfix) { rep.note("flow bugfix: this gate belongs' 'if (false) { rep.note("flow bugfix: this gate belongs' chk 0 "flow bugfix: this gate belongs" $G align "$TH"
check "a feature task is untouched: align still wants its prd.md" 1 "prd.md|对齐状态|task has no tier" $G align "$SRC"
# anchors command verifies bugfix.md anchors for a bugfix task
check "anchors verifies bugfix.md on a bugfix task" 0 "1 distinct anchor\(s\) verified" $G anchors "$TH"
cp "$W/$TH/bugfix.md" "$WORK/th.bug.bak"
editall "$W/$TH/bugfix.md" "OrderService.java:7#create" "OrderService.java:7#missingSym"
check "anchors catches a bad anchor in bugfix.md" 1 'bugfix.md: anchor .*missingSym.* not found within' $G anchors "$TH"
reverse "anchors scans bugfix.md for bugfix flow" 1 'const files = taskFlow(taskDir).bugfix
    ? [["bugfix.md", "bugfix.md"]]' 'const files = false
    ? [["bugfix.md", "bugfix.md"]]' chk 1 "missingSym" $G anchors "$TH"
mv "$WORK/th.bug.bak" "$W/$TH/bugfix.md"

# ---------------- S5. bug-verify: scope, regression test in the diff, risk signals ----------------
TV="$(mkbug bv)"; sreset
sfix_order
check "bug-verify: fix + new regression test in the diff passes, no warning" 0 "ok  OrderServiceTest#create_duplicateNo_rejected  ←  src/test/java/com/acme/OrderServiceTest.java" $G bug-verify "$TV"
LAST="$($G bug-verify "$TV" 2>&1)"; hasnt "...without any WARN" "WARN"
sreset; echo "// fix" >> src/main/java/com/acme/OrderService.java
check "a fix without the regression test in the diff fails" 1 "OrderServiceTest.java was not added/modified in this change — a bug fix needs a new or changed unit test" $G bug-verify "$TV"
reverse "the regression test file must be in the diff" 1 'const t = cands.find((c) => changedSet.has(c))' 'const t = cands[0]' chk 1 "was not added/modified in this change" $G bug-verify "$TV"
echo "// touched" >> src/test/java/com/acme/OrderServiceTest.java
check "the test file touched but the regression method not added fails" 1 "OrderServiceTest#create_duplicateNo_rejected: the method is not in the diff" $G bug-verify "$TV"
reverse "the regression method must be in the diff" 1 '.test(fileDiff(t, base, staged).added) && !changedMethodNames(t, base, staged).has(g.method)) {' '.test(fileDiff(t, base, staged).added) && !changedMethodNames(t, base, staged).has(g.method) && false) {' chk 1 "the method is not in the diff" $G bug-verify "$TV"
sreset; echo "// fix" >> src/main/java/com/acme/OrderService.java
printf 'package com.acme;\nclass OrderServiceTest {\n void create_ok() {}\n void create_duplicateNo_rejected() {}\n}\n' > src/test/java/com/acme/OrderServiceTest.java
check "a regression test file without @Test fails" 1 "contains no JUnit test method" $G bug-verify "$TV"
reverse "the regression test needs @Test" 1 'if (tg.requireTestAnnotation && !annRe.test(' 'if (false && !annRe.test(' chk 1 "contains no JUnit test method" $G bug-verify "$TV"
# changing the BODY of an existing test method counts as changing the test
sreset; echo "// fix" >> src/main/java/com/acme/OrderService.java
printf 'package com.acme;\nimport org.junit.jupiter.api.Test;\nclass OrderServiceTest {\n @Test\n void create_ok() {\n  int x = 1;\n }\n}\n' > src/test/java/com/acme/OrderServiceTest.java
git add -A src >/dev/null 2>&1; git -c user.email=a@b -c user.name=t commit -qm "fix: test with a body" --no-verify >/dev/null 2>&1
echo "// fix2" >> src/main/java/com/acme/OrderService.java; sed -i.bak 's/int x = 1;/int x = 2;/' src/test/java/com/acme/OrderServiceTest.java; rm -f src/test/java/com/acme/OrderServiceTest.java.bak
sed -i.bak 's/OrderServiceTest#create_duplicateNo_rejected/OrderServiceTest#create_ok/' "$W/$TV/bugfix.md"; rm -f "$W/$TV/bugfix.md.bak"
check "changing the body of an existing test method counts (method-level, not only the signature line)" 0 "ok  OrderServiceTest#create_ok" $G bug-verify "$TV"
reverse "a changed existing test method counts" 1 'changedMethodNames(t, base, staged).has(g.method)' 'false' chk 0 "ok  OrderServiceTest#create_ok" $G bug-verify "$TV"
sreset; bugdoc "$TV"
# bug-verify rejects 待先红验证 (must fill real failing command + summary after writing the red test)
sfix_order; editall "$W/$TV/bugfix.md" "mvn -q test -Dtest=OrderServiceTest → expected IllegalStateException but nothing was thrown" "待先红验证"
check "bug-verify rejects 待先红验证 in section 5 until real before-fix evidence is filled" 1 "still lacks the before-fix failure evidence" $G bug-verify "$TV"
reverse "bug-verify requires real before-fix evidence" 1 'if (BEFORE_PENDING_RE.test(b) || b.replace(/\s+/g, "").length < 6) rep.error(' 'if (false) rep.error(' chk 1 "still lacks the before-fix failure evidence" $G bug-verify "$TV"
bugdoc "$TV"

# scope: confirm (default) blocks unconfirmed unlisted files until user confirms in 8 范围确认 or adds to 4; error is strict (4 only)
sfix_order; echo "// other" >> src/main/java/com/acme/OrderController.java
check "scope: a changed file outside 允许改动文件 FAILS by default (scopeLock=confirm) until user confirms" 1 "FAIL +scope: 1 changed file\(s\) are not in bugfix.md 4 允许改动文件: src/main/java/com/acme/OrderController.java" $G bug-verify "$TV"
has "...the prompt says what to record after the user agreed" "STOP and ask the user.*8 范围确认|用户确认：<姓名/日期>"
reverse "scopeLock=confirm blocks unconfirmed out-of-scope files" 1 'if (open.length) rep.error(`scope:' 'if (open.length) rep.warn(`scope:' chk 1 "FAIL +scope:" $G bug-verify "$TV"
setbf scopeLock '"off"'
run $G bug-verify "$TV"; hasnt "bugfix.scopeLock=off: no scope finding" "scope:"; exit_is "...and the verify passes" 0
reverse "scopeLock=off skips the check" 1 'if (mode !== "off") {' 'if (true) {' chk 0 - bash -c "! node '$W/.trellis/plus/gate.mjs' bug-verify '$TV' 2>&1 | grep -q 'scope:'"
cfgreset
printf '\n- src/main/java/com/acme/OrderController.java — 同类入口一并修复（用户确认：张三 2026-11-14）\n' >> "$W/$TV/bugfix.md"; python3 - "$W/$TV/bugfix.md" <<'PYS'
import sys
f = sys.argv[1]; s = open(f, encoding="utf8").read()
s = s.replace("## 8 范围确认\n\n无\n\n- src", "## 8 范围确认\n\n- src")
open(f, "w", encoding="utf8").write(s)
PYS
run $G bug-verify "$TV"; exit_is "scope: a change confirmed in 8 范围确认 passes under confirm" 0; has "...and is noted" "confirmed by the user \(bugfix.md 8 范围确认\)"; hasnt "...with no scope failure" "FAIL +scope:"
reverse "a confirmed file is accepted under confirm" 1 'const open = outside.filter((f) => !acked(f))' 'const open = outside' chk 0 - bash -c "! node '$W/.trellis/plus/gate.mjs' bug-verify '$TV' 2>&1 | grep -qE 'FAIL +scope:'"
setbf scopeLock '"error"'
check "bugfix.scopeLock=error (strict): fails even when confirmed in 8 范围确认" 1 "FAIL +scope: 1 changed file.*strict scopeLock=error" $G bug-verify "$TV"
reverse "scopeLock=error ignores section 8 confirmation" 1 'if (mode === "error") {' 'if (false) {' chk 1 "strict scopeLock=error" $G bug-verify "$TV"
cfgreset
editall "$W/$TV/bugfix.md" "（用户确认：张三 2026-11-14）" "（我觉得需要）"
check "a 范围确认 line without 用户确认 does not count (still fails)" 1 "FAIL +scope: 1 changed file" $G bug-verify "$TV"
reverse "a confirmation must say 用户确认" 1 'if (m && USER_CONFIRM_RE.test(m[2]))' 'if (m)' chk 1 "FAIL +scope: 1 changed file" $G bug-verify "$TV"
bugdoc "$TV"; sreset; sfix_order
editall "$W/$TV/bugfix.md" "src/main/java/com/acme/OrderService.java\`" "OrderService.java\`"
check "scope: a listed file written as a bare name is in scope" 0 "PASS" $G bug-verify "$TV"; bugdoc "$TV"
printf 'package com.acme;\nimport org.junit.jupiter.api.Test;\nclass PayServiceTest { @Test void pay_ok() {} }\n' > src/test/java/com/acme/PayServiceTest.java
run $G bug-verify "$TV"; exit_is "scope: a changed test file that is not listed is free" 0; hasnt "...no scope finding" "FAIL +scope:"
reverse "test files are free in the scope check" 1 'const outside = changed.filter((f) => !isTestPath(f) && !listed(f))' 'const outside = changed.filter((f) => !listed(f))' chk 0 - bash -c "! node '$W/.trellis/plus/gate.mjs' bug-verify '$TV' 2>&1 | grep -qE 'FAIL +scope:'"
reverse "listed files are in scope" 1 'const listed = (f) => al.some((a) => a.cands.includes(f) || f === a.written || f.endsWith("/" + a.written))' 'const listed = () => false' chk 0 - bash -c "! node '$W/.trellis/plus/gate.mjs' bug-verify '$TV' 2>&1 | grep -qE 'FAIL +scope:'"
reverse "task files (.trellis / platform dirs) are not part of the scope" 1 '!/^\.(trellis|opencode|codex|omp|pi|agents)\//.test(f) && ' '' chk 0 - bash -c "! node '$W/.trellis/plus/gate.mjs' bug-verify '$TV' 2>&1 | grep -qE 'FAIL +scope:'"

# one fix stays small (or escalates with confirmed 7 高风险处置)
sreset; sfix_order
for n in A B; do printf 'package com.acme;\npublic class %sService {\n public int f() {\n  return 1;\n }\n}\n' $n > src/main/java/com/acme/${n}Service.java; done
run $G bug-verify "$TV"; hasnt "3 Service/Controller files (OrderService + 2 more) are within the limit" "not a minimal fix"
for n in C D; do printf 'package com.acme;\npublic class %sService {\n public int f() {\n  return 1;\n }\n}\n' $n > src/main/java/com/acme/${n}Service.java; done
check "more than 3 Service/Controller files is not a bug fix" 1 "not a minimal fix: 5 Service/Controller file\(s\) in 1 module\(s\)" $G bug-verify "$TV"
has "...and says how to continue (feature flow + tier L or section 7 confirmation)" "gate flow <task> feature.*gate tier <task> L"
reverse "the Service/Controller limit of a bug fix" 1 'if (mods.size > 1 || sc.length > limit) {' 'if (false) {' chk 1 "not a minimal fix" $G bug-verify "$TV"
sreset; sfix_order; mkdir -p mod-a/src/main/java/x mod-b/src/main/java/x; echo "<project/>" > mod-a/pom.xml; echo "<project/>" > mod-b/pom.xml
printf 'package x;\npublic class AService {\n public int f() {\n  return 1;\n }\n}\n' > mod-a/src/main/java/x/AService.java
printf 'package x;\npublic class BService {\n public int f() {\n  return 1;\n }\n}\n' > mod-b/src/main/java/x/BService.java
check "a change spanning 2 Maven modules is not a bug fix" 1 "not a minimal fix: 3 Service/Controller file\(s\) in 3 module\(s\)" $G bug-verify "$TV"
# cross-module non-Service change is also caught, and can escalate via confirmed 7 高风险处置
sreset; sfix_order; mkdir -p mod-b/src/main/java/x; echo "<project/>" > mod-b/pom.xml
printf 'package x;\npublic class HelperUtil { public static int f() { return 1; } }\n' > mod-b/src/main/java/x/HelperUtil.java
check "cross-module change with non-Service file is also caught" 1 "not a minimal fix: 1 Service/Controller file\(s\) in 2 module\(s\)" $G bug-verify "$TV"
editall "$W/$TV/bugfix.md" "| 新增回归用例 |" "| 新增回归用例 |
| \`mod-b/pom.xml\` | 新增模块 pom |
| \`mod-b/src/main/java/x/HelperUtil.java\` | 新增跨模块工具 |"
editall "$W/$TV/bugfix.md" "## 7 高风险处置

无" "## 7 高风险处置

跨模块公共工具修复；回滚：两模块一起回退；兼容：方法签名不变（用户确认：张三 2026-11-19）"
check "...escalated with confirmed 7 高风险处置 passes bug-verify" 0 "high-risk bugfix escalated .*confirmed in bugfix.md 7 高风险处置" $G bug-verify "$TV"
bugdoc "$TV"; sreset

# risk signals come from the diff
sfix_order; echo "<project/>" > pom.xml
check "a pom.xml change without 7 高风险处置 fails" 1 "high-risk change \(build file \(pom.xml / build.gradle\)\) but bugfix.md 7 高风险处置 is empty or 无" $G bug-verify "$TV"
reverse "pom.xml is a high-risk signal" 1 'if (files.some(isBuildFile)) sig.push(' 'if (false) sig.push(' chk 1 "high-risk change" $G bug-verify "$TV"
reverse "a high-risk change needs 7 高风险处置 (error, not a warning)" 1 'rep.error(`high-risk change (' 'rep.warn(`high-risk change (' chk 1 "FAIL +high-risk change" $G bug-verify "$TV"
editall "$W/$TV/bugfix.md" "## 7 高风险处置

无" "## 7 高风险处置

无：不涉及"
check "...'无：不涉及' is still not a handling" 1 "high-risk change" $G bug-verify "$TV"
editall "$W/$TV/bugfix.md" "| 新增回归用例 |" "| 新增回归用例 |
| \`pom.xml\` | 新增测试依赖 |"
editall "$W/$TV/bugfix.md" "无：不涉及" "新增 pom 依赖只为测试；回滚：删除该依赖；兼容：运行时无影响"
check "...a real rollback / compatibility text (with pom.xml in scope) passes" 0 "PASS" $G bug-verify "$TV"
bugdoc "$TV"; rm -f pom.xml; mkdir -p db/migration; echo "alter table t add c int;" > db/migration/V2__add_c.sql
check "a SQL / migration file without 7 高风险处置 fails" 1 "database script / migration" $G bug-verify "$TV"
reverse "SQL / migration is a high-risk signal" 1 'if (files.some(isSqlOrMigration)) sig.push(' 'if (false) sig.push(' chk 1 "database script / migration" $G bug-verify "$TV"
rm -rf db; sreset; sfix_order
run $G bug-verify "$TV"; hasnt "an ordinary fix has no risk signal and no size warning" "risk signal:|larger than a minimal fix"
sed -i.bak 's|^// fix$|@Transactional // fix|' src/main/java/com/acme/OrderService.java; rm -f src/main/java/com/acme/OrderService.java.bak
check "a transaction / concurrency annotation in the diff warns (confirm with the user)" 0 "WARN +risk signal: .*@Transactional \(OrderService.java\)" $G bug-verify "$TV"
reverse "risk signals from the diff" 1 'if (sensitive.size) rep.warn(' 'if (false) rep.warn(' chk 0 "WARN +risk signal" $G bug-verify "$TV"
sreset; sfix_order; setbf warnLines 1
check "a change larger than the hint warns (never blocks)" 0 "WARN +the change is larger than a minimal fix" $G bug-verify "$TV"
reverse "diff size hint" 1 'if (srcFiles > cfg.bugfix.warnFiles || lines > cfg.bugfix.warnLines) rep.warn(' 'if (false) rep.warn(' chk 0 "larger than a minimal fix" $G bug-verify "$TV"
cfgreset; sreset

# --staged: only the index counts (what the hook sees)
sfix_order; git add src/main/java/com/acme/OrderService.java src/test/java/com/acme/OrderServiceTest.java; echo "// unrelated" >> src/main/java/com/acme/OrderController.java
check "--staged: the staged fix passes, an unrelated unstaged change is not looked at" 0 "staged: 2 file\(s\)" $G bug-verify "$TV" --staged
run $G bug-verify "$TV" --staged; hasnt "...no scope finding" "scope:"
reverse "--staged reads the index only" 1 'const changed = changedFiles(base, staged).filter(' 'const changed = changedFiles(base, false).filter(' chk 0 - bash -c "! node '$W/.trellis/plus/gate.mjs' bug-verify '$TV' --staged 2>&1 | grep -q 'scope:'"
git reset -q; sreset
check "bug-verify on a feature task is refused" 1 "task is not a bugfix-flow task" $G bug-verify "$SRC"
reverse "bug-verify needs a bugfix-flow task" 1 'if (!taskFlow(taskDir).bugfix) { rep.error("task is not a bugfix-flow task — `node .trellis/plus/gate.mjs flow <task> bugfix`")' 'if (false) { rep.error("task is not a bugfix-flow task — `node .trellis/plus/gate.mjs flow <task> bugfix`")' chk 1 "task is not a bugfix-flow task" $G bug-verify "$SRC"

# ---------------- S6. test gate + hook integration ----------------
TI="$(newtask "$W" bi)"; $G flow "$TI" bugfix >/dev/null 2>&1; $G seed "$TI" >/dev/null 2>&1; bugdoc_util "$TI"
check "bug-plan: a fix outside Service/Controller (StringUtil) is a normal bug fix" 0 "PASS" $G bug-plan "$TI"
sreset; export FAKE_MVN_LOG="$WORK/mvn-s.log"; : > "$FAKE_MVN_LOG"
echo "// fix" >> src/main/java/com/acme/StringUtil.java
printf 'package com.acme;\nimport org.junit.jupiter.api.Test;\nclass StringUtilTest {\n @Test void trim_ok() {}\n @Test void trim_blank_returnsEmpty() {}\n}\n' > src/test/java/com/acme/StringUtilTest.java
check "gate test --run: the regression test of a non-Service fix is run by Maven" 0 "ok  StringUtilTest#trim_blank_returnsEmpty" $G test --task "$TI" --run
grep -q -- "-Dtest=StringUtilTest" "$FAKE_MVN_LOG" && ok "...and the Maven call names the regression test class" || { bad "...and the Maven call names the regression test class"; cat "$FAKE_MVN_LOG"; }
mvn_ran() { : > "$FAKE_MVN_LOG"; node "$W/.trellis/plus/gate.mjs" test --task "$TI" --run >/dev/null 2>&1; grep -q -- "-Dtest=StringUtilTest" "$FAKE_MVN_LOG"; }
chk 0 - mvn_ran && ok "(helper holds on the intact gate)" || bad "mvn_ran helper"
reverse "regression test classes join the Maven run" 1 'for (const c of s) groups.get(m).add(c)' 'for (const c of []) groups.get(m).add(c)' chk 0 - mvn_ran
git checkout -q -- src/test/java/com/acme/StringUtilTest.java
: > "$FAKE_MVN_LOG"
check "gate test --run: a failing bug-verify stops Maven even when testGate passes" 1 "StringUtilTest.java was not added/modified in this change" $G test --task "$TI" --run
LAST="$(wc -c < "$FAKE_MVN_LOG" | tr -d ' ')"; has "...maven was not called when bug-verify failed" "^0$"
bugverify_stops_mvn() {
  printf 'package com.acme;\nimport org.junit.jupiter.api.Test;\nclass StringUtilTest {\n @Test void trim_ok() {}\n @Test void trim_blank_returnsEmpty() {}\n}\n' > "$W/src/test/java/com/acme/StringUtilTest.java"
  echo "extra" > "$W/extra.txt"
  : > "$FAKE_MVN_LOG"
  node "$W/.trellis/plus/gate.mjs" test --task "$TI" --run >/dev/null 2>&1
  local rc=$?
  git -C "$W" checkout -q -- src/test/java/com/acme/StringUtilTest.java
  rm -f "$W/extra.txt"
  [ $rc -eq 1 ] && [ ! -s "$FAKE_MVN_LOG" ]
}
reverse "bug-verify failure blocks Maven run" 1 'if (!bugfixAddReports(t, cfg, { base: opts.base, staged: !!opts.staged }, reps, groups)) ok = false' 'bugfixAddReports(t, cfg, { base: opts.base, staged: !!opts.staged }, reps, groups)' chk 0 - bugverify_stops_mvn
reverse "test runs bug-verify for a bugfix task" 1 'staged: !!opts.staged }, reps, groups)' 'staged: !!opts.staged }, [], groups)' chk 1 "was not added/modified in this change" $G test --task "$TI"
# gates.test=off does NOT silently disable gates.bugfix
setbf gates.test '"off"'
check "gates.test=off still runs bug-verify for a bugfix task" 1 "StringUtilTest.java was not added/modified in this change" $G test --task "$TI"
cfgreset
# testGate ignores stale/inherited tier S on a bugfix task
TSB="$(mkbug bts)"; python3 - "$W/$TSB/task.json" <<'PYS'
import json, sys
f = sys.argv[1]; d = json.load(open(f)); d.setdefault("meta", {})["plus_tier"] = "S"; json.dump(d, open(f, "w"), indent=2)
PYS
sreset; sfix_order
check "testGate ignores tier S on a bugfix task" 0 "ok  OrderServiceTest#create_duplicateNo_rejected" $G test --task "$TSB"
no_tier_warn() { local o; o="$($G test --task "$TSB" 2>&1)"; [ $? -eq 0 ] && echo "$o" | grep -q "ok  OrderServiceTest#create_duplicateNo_rejected" && ! echo "$o" | grep -q "Service/Controller file(s)"; }
reverse "testGate skips tier limits for bugfix flow" 1 'const ti = taskDir && !taskFlow(taskDir).bugfix ? taskTier(taskDir) : null' 'const ti = taskDir ? taskTier(taskDir) : null' no_tier_warn
sreset; echo "// fix" >> src/main/java/com/acme/StringUtil.java
setbf gates.bugfix '"warn"'
check "gates.bugfix=warn: the verify finding is shown but does not block" 0 "\(gates.bugfix=warn, would block otherwise\)" $G test --task "$TI"
reverse "gates.bugfix=warn downgrades" 1 'const applied = applyMode(r.rep, cfg, "bugfix")' 'const applied = r.rep' chk 0 "gates.bugfix=warn" $G test --task "$TI"
setbf gates.bugfix '"off"'
run $G test --task "$TI"; hasnt "gates.bugfix=off: bug-verify is not run" "bug-verify"; exit_is "...and the test gate passes" 0
reverse "gates.bugfix=off skips bug-verify" 1 'gateMode(cfg, "bugfix") === "off") return' 'false) return' chk 0 - bash -c "! node '$W/.trellis/plus/gate.mjs' test --task '$TI' 2>&1 | grep -q 'bug-verify'"
cfgreset
# bugfix test --run with gates.test=off still records 2.4 in meta.plus_progress when bug-verify runs
T24="$(mkbug b24)"; bugdoc_util "$T24"; sreset
echo "// fix" >> src/main/java/com/acme/StringUtil.java
printf 'package com.acme;\nimport org.junit.jupiter.api.Test;\nclass StringUtilTest {\n @Test void trim_ok() {}\n @Test void trim_blank_returnsEmpty() {}\n}\n' > src/test/java/com/acme/StringUtilTest.java
setcfg '{"gates":{"test":"off"}}'
check "bugfix test --run with gates.test=off still records 2.4 progress" 0 "ok  StringUtilTest#trim_blank_returnsEmpty" $G test --task "$T24" --run
python3 -c "import json; p=json.load(open('$W/$T24/task.json'))['meta']['plus_progress']; assert p['current']=='2.5' and any(s['id']=='2.4' and s['state']=='done' for s in p['steps']), p" && ok "...2.4 is done and current=2.5" || bad "...2.4 is done and current=2.5"
cfgreset
check "gate bug-plan / bug-verify under gates.bugfix=off are skipped" 0 "skipped: bugfix is off" bash -c "cd '$W' && python3 - <<'PYC'
import json
f = '.trellis/plus/plus.config.json'; d = json.load(open(f)); d.setdefault('gates', {})['bugfix'] = 'off'; json.dump(d, open(f, 'w'), indent=2)
PYC
node .trellis/plus/gate.mjs bug-verify '$TI'; rc=\$?; git checkout -q -- .trellis/plus/plus.config.json; exit \$rc"
# the hook: staged files only; OCR is switched off here (covered by K); hook=error to test blocking
sreset; setcfg '{"gates":{"ocr":"off","hook":"error"}}'
echo "// fix" >> src/main/java/com/acme/StringUtil.java; git add src/main/java/com/acme/StringUtil.java
check "pre-commit --hook: a staged fix without a staged regression test is blocked" 1 "FAIL +regression test StringUtilTest#trim_blank_returnsEmpty: .*was not added/modified" $G pre-commit --hook --task "$TI"
reverse "the hook runs bug-verify for a bugfix task" 1 '{ base: opts.base, staged }, reps, groups)' '{ base: opts.base, staged }, [], groups)' chk 1 "was not added/modified" $G pre-commit --hook --task "$TI"
printf 'package com.acme;\nimport org.junit.jupiter.api.Test;\nclass StringUtilTest {\n @Test void trim_ok() {}\n @Test void trim_blank_returnsEmpty() {}\n}\n' > src/test/java/com/acme/StringUtilTest.java; git add src/test/java/com/acme/StringUtilTest.java
setcfg '{"gates":{"ocr":"off","hook":"error"}}'
check "pre-commit --hook: fix + regression test staged passes" 0 "ok  StringUtilTest#trim_blank_returnsEmpty" $G pre-commit --hook --task "$TI"
git reset -q; sreset; cfgreset

# config validation
setbf scopeLock '"strict"'
check "an invalid bugfix.scopeLock makes every gate exit 2" 2 'bugfix.scopeLock "strict" is invalid \(use confirm \| error \| off\)' $G gates
reverse "bugfix.scopeLock is validated" 1 'if (!SCOPE_MODES.includes(cfg.bugfix.scopeLock)) fail2(' 'if (false) fail2(' chk 2 "bugfix.scopeLock" $G gates
cfgreset
check "gate gates lists the bugfix gate" 0 "bugfix +error +\[profile standard\] +flow bugfix: bug-plan" $G gates
setprof light
check "profile light: the bugfix gate is a warning" 0 "bugfix +warn +\[profile light\]" $G gates
reverse "light profile downgrades bugfix" 1 'ocr: "warn", bugfix: "warn", hook: "warn" }' 'ocr: "warn", hook: "warn" }' chk 0 "bugfix +warn +\[profile light\]" $G gates
git checkout -q -- .trellis/plus/plus.config.json
reverse "bugfix is a known gate name" 1 '  bugfix: "flow bugfix: bug-plan' '  bugfixx: "flow bugfix: bug-plan' chk 0 "bugfix +error" $G gates

# ---------------- S7. ocr background of a bugfix task ----------------
TO="$(mkbug bo)"; sreset; sfix_order
FAKE_OCR_FINDINGS_FILE="$FXO/findings-empty.json" $G ocr --task "$TO" --run >/dev/null 2>&1
BG="$W/$TO/reviews/ocr-background.md"
bg_has() { grep -q "BUG FIX" "$BG" && grep -q "## Root cause" "$BG" && grep -q "OrderService.java:7#create" "$BG" && grep -q "## Fix plan" "$BG" && grep -q -- "- src/main/java/com/acme/OrderService.java" "$BG" && grep -q -- "- OrderServiceTest#create_duplicateNo_rejected" "$BG" && grep -q "Would a regression test fail without the fix" "$BG"; }
chk 0 - bg_has && ok "ocr background of a bugfix task: root cause, fix plan, allowed files, regression tests, bug-specific instructions" || { bad "ocr background of a bugfix task"; head -30 "$BG"; }
reverse "ocr background branches on the flow" 1 'if (taskFlow(taskDir).bugfix) return buildBugfixBackground(taskDir, cfg)' 'if (false) return buildBugfixBackground(taskDir, cfg)' chk 0 - bash -c "cd '$W' && rm -f '$W/$TO/reviews/ocr-r1.json' && FAKE_OCR_FINDINGS_FILE='$FXO/findings-empty.json' node .trellis/plus/gate.mjs ocr --task '$TO' --run >/dev/null 2>&1; grep -q 'BUG FIX' '$BG'"
setbf backgroundMaxChars 700 >/dev/null 2>&1
python3 - "$W/.trellis/plus/plus.config.json" <<'PYS'
import json, sys
f = sys.argv[1]; d = json.load(open(f)); d.setdefault("ocr", {})["backgroundMaxChars"] = 700; json.dump(d, open(f, "w"), indent=2)
PYS
rm -f "$W/$TO/reviews/ocr-r1.json"; FAKE_OCR_FINDINGS_FILE="$FXO/findings-empty.json" $G ocr --task "$TO" --run >/dev/null 2>&1
bg_small() { node -e 'process.exit(require("fs").readFileSync(process.argv[1], "utf8").length <= 700 ? 0 : 1)' "$BG" && grep -q "Would a regression test fail without the fix" "$BG" && grep -q "(truncated)" "$BG"; }
chk 0 - bg_small && ok "a small backgroundMaxChars truncates the document body, never the review instructions" || { bad "a small backgroundMaxChars truncates the body, not the instructions"; wc -c "$BG"; }
bg_small_run() { rm -f "$W/$TO/reviews/ocr-r1.json"; FAKE_OCR_FINDINGS_FILE="$FXO/findings-empty.json" node "$W/.trellis/plus/gate.mjs" ocr --task "$TO" --run >/dev/null 2>&1; bg_small; }
reverse "the background respects backgroundMaxChars" 1 'if (head.length + tail.length > max) head = head.slice(' 'if (false) head = head.slice(' chk 0 - bg_small_run
# OCR delegation mode on a bugfix task points to bugfix.md (not prd.md)
TDEL="$(mkbug bdel)"; sreset; sfix_order
python3 - "$W/.trellis/plus/plus.config.json" <<'PYS'
import json, sys
f = sys.argv[1]; d = json.load(open(f)); d.setdefault("ocr", {})["mode"] = "delegate"; json.dump(d, open(f, "w"), indent=2)
PYS
check "ocr delegation mode on a bugfix task references bugfix.md (not prd.md)" 0 "against bugfix\.md and .*ocr-background\.md" $G ocr --task "$TDEL" --run
reverse "ocr delegation mode uses bugfix.md for bugfix flow" 1 'const docRef = taskFlow(taskDir).bugfix ? "bugfix.md" : "prd.md"' 'const docRef = "prd.md"' chk 0 "against bugfix\.md" $G ocr --task "$TDEL" --run
cfgreset; sreset

# ---------------- S8. installed assets, workflow text, breadcrumbs ----------------
[ -f "$W/.trellis/plus/templates/bugfix.md" ] && [ -f "$W/.opencode/skills/plus-bugfix/SKILL.md" ] && ok "apply installs templates/bugfix.md and the plus-bugfix skill" || bad "apply installs templates/bugfix.md and the plus-bugfix skill"
run node "$TOOL/trellis-plus.mjs" doctor "$W"; exit_is "doctor passes with the new files" 0
LAST="$(head -4 "$TOOL/assets/skills/plus-bugfix/SKILL.md")"; has "skill plus-bugfix: frontmatter name + description" "^name: plus-bugfix"
skill_names_gate() { grep -q 'gate bug-plan\|bug-plan' "$1/assets/skills/plus-bugfix/SKILL.md" && grep -q '回归测试' "$1/assets/skills/plus-bugfix/SKILL.md" && grep -q '8 范围确认' "$1/assets/skills/plus-bugfix/SKILL.md"; }
chk 0 - skill_names_gate "$TOOL" && ok "skill plus-bugfix tells: bug-plan, the regression test, 范围确认" || bad "skill plus-bugfix content"
grep -q 'bugfix.md' "$TOOL/assets/patches/agent-implement.md" && grep -q 'bugfix.md' "$TOOL/assets/patches/agent-check.md" && grep -q 'bug-verify' "$TOOL/assets/workflow/phase2.md" && ok "agent-implement, agent-check and phase2 cover bugfix.md / bug-verify" || bad "agent-implement, agent-check and phase2 cover bugfix.md / bug-verify"
wf_has_bugfix() { grep -q 'GATE flow <TASK_DIR> bugfix' "$1/assets/workflow/index.md" && grep -q 'GATE bug-plan' "$1/assets/workflow/index.md"; }
chk 0 - wf_has_bugfix "$TOOL" && ok "workflow index block describes the bugfix flow" || bad "workflow index block describes the bugfix flow"
reverse_file "workflow bugfix text" assets/workflow/index.md 1 'GATE flow <TASK_DIR> bugfix --from' 'GATE x <TASK_DIR> y --from' wf_has_bugfix
grep -q 'GATE flow <TASK_DIR> bugfix' "$W/.trellis/workflow.md" && ok "...and it is in the project's workflow.md" || bad "...and it is in the project's workflow.md"
bc_has_bugfix() { grep -q 'gate.mjs flow <TASK_DIR> bugfix' "$1/trellis-plus.mjs"; }
chk 0 - bc_has_bugfix "$TOOL" && ok "the planning breadcrumb names the bugfix entry point" || bad "the planning breadcrumb names the bugfix entry point"
reverse_file "breadcrumb bugfix hint" trellis-plus.mjs 1 'gate.mjs flow <TASK_DIR> bugfix --from <src>' 'gate.mjs x <TASK_DIR> y --from <src>' bc_has_bugfix
fi

if want W; then
echo "== W. cross-platform Python fallback (python3 / python / TRELLIS_PYTHON)"
REAL_PY="$(command -v python3)"
REAL_GIT="$(command -v git)"
REAL_NODE="$(command -v node)"
REAL_SH="$(command -v sh)"
REAL_BASH="$(command -v bash)"
REAL_CP="$(command -v cp)"
REAL_RM="$(command -v rm)"
REAL_MKDIR="$(command -v mkdir)"
REAL_ENV="$(command -v env)"
REAL_CAT="$(command -v cat)"

mk_py_bin() {
  local d="$1"; rm -rf "$d"; mkdir -p "$d"
  for b in "$REAL_GIT" "$REAL_NODE" "$REAL_SH" "$REAL_BASH" "$REAL_CP" "$REAL_RM" "$REAL_MKDIR" "$REAL_ENV" "$REAL_CAT"; do
    [ -n "$b" ] && [ -x "$b" ] && ln -sf "$b" "$d/$(basename "$b")"
  done
}

# 1) Windows-like PATH: only `python` (>=3.9), NO `python3`
W_BIN_ONLY="$WORK/w-py-only"; mk_py_bin "$W_BIN_ONLY"
ln -sf "$REAL_PY" "$W_BIN_ONLY/python"
W_PROJ1="$WORK/w-proj1"; mkdir -p "$W_PROJ1"
W_LOG="$WORK/w.log"; : > "$W_LOG"
check "install succeeds when only 'python' (no python3) is on PATH" 0 "Installed: Trellis 0.6.17" \
  env -u TRELLIS_PYTHON PATH="$HERE/fake-trellis:$W_BIN_ONLY" FAKE_TRELLIS_BASE="$BASE" FAKE_TRELLIS_LOG="$W_LOG" \
  "$REAL_NODE" "$TOOL/trellis-plus.mjs" install "$W_PROJ1" -u luke --git-init
check "doctor passes when only 'python' is on PATH" 0 "everything in place" \
  env -u TRELLIS_PYTHON PATH="$W_BIN_ONLY" "$REAL_NODE" "$TOOL/trellis-plus.mjs" doctor "$W_PROJ1"

# create a planning task and set it as current to test status & gate.mjs taskFromOpts
( cd "$W_PROJ1" && "$REAL_GIT" -c user.email=a@b -c user.name=t commit --allow-empty -qm init )
W_TASK_NAME="$( ( cd "$W_PROJ1" && "$REAL_PY" .trellis/scripts/task.py create "winpy" --slug "winpy" --description "w" >/dev/null 2>&1 ) && basename "$(ls -d "$W_PROJ1"/.trellis/tasks/*-winpy | head -1)" )"
printf '.trellis/tasks/%s\n' "$W_TASK_NAME" > "$W_PROJ1/.trellis/.current-task"
check "trellis-plus status resolves current task with only 'python' on PATH" 0 "\* $W_TASK_NAME" \
  env -u TRELLIS_PYTHON PATH="$W_BIN_ONLY" "$REAL_NODE" "$TOOL/trellis-plus.mjs" status "$W_PROJ1"
check "gate.mjs test resolves current task via 'python' when only 'python' is on PATH" 0 "✓ PASS" \
  env -u TRELLIS_PYTHON PATH="$W_BIN_ONLY" "$REAL_NODE" "$W_PROJ1/.trellis/plus/gate.mjs" test

# 2) Windows Store stub: `python3` exits 9009, real `python` is present
W_BIN_STUB="$WORK/w-py-stub"; mk_py_bin "$W_BIN_STUB"
ln -sf "$REAL_PY" "$W_BIN_STUB/python"
printf '#!/bin/sh\nexit 9009\n' > "$W_BIN_STUB/python3"; chmod +x "$W_BIN_STUB/python3"
W_PROJ2="$WORK/w-proj2"; mkdir -p "$W_PROJ2"
check "install skips Windows Store python3 stub (exit 9009) and falls back to 'python'" 0 "Installed: Trellis 0.6.17" \
  env -u TRELLIS_PYTHON PATH="$HERE/fake-trellis:$W_BIN_STUB" FAKE_TRELLIS_BASE="$BASE" FAKE_TRELLIS_LOG="$W_LOG" \
  "$REAL_NODE" "$TOOL/trellis-plus.mjs" install "$W_PROJ2" -u luke
check "gate.mjs test skips python3 stub (exit 9009) and uses 'python'" 0 "✓ PASS" \
  env -u TRELLIS_PYTHON PATH="$W_BIN_STUB" "$REAL_NODE" "$W_PROJ1/.trellis/plus/gate.mjs" test

# 3) Old Python (< 3.9) rejected; TRELLIS_PYTHON override accepted
W_BIN_OLD="$WORK/w-py-old"; mk_py_bin "$W_BIN_OLD"
printf '#!/bin/sh\necho 308\n' > "$W_BIN_OLD/python3"; chmod +x "$W_BIN_OLD/python3"
printf '#!/bin/sh\necho 308\n' > "$W_BIN_OLD/python"; chmod +x "$W_BIN_OLD/python"
W_PROJ3="$WORK/w-proj3"; mkdir -p "$W_PROJ3"
check "install rejects Python 3.8 with actionable hint" 2 "Python >= 3\.9 is required.*TRELLIS_PYTHON" \
  env -u TRELLIS_PYTHON PATH="$HERE/fake-trellis:$W_BIN_OLD" FAKE_TRELLIS_BASE="$BASE" FAKE_TRELLIS_LOG="$W_LOG" \
  "$REAL_NODE" "$TOOL/trellis-plus.mjs" install "$W_PROJ3" -u luke
check "TRELLIS_PYTHON overrides old python3/python on PATH" 0 "Installed: Trellis 0.6.17" \
  env TRELLIS_PYTHON="$REAL_PY" PATH="$HERE/fake-trellis:$W_BIN_OLD" FAKE_TRELLIS_BASE="$BASE" FAKE_TRELLIS_LOG="$W_LOG" \
  "$REAL_NODE" "$TOOL/trellis-plus.mjs" install "$W_PROJ3" -u luke

# 4) Agent & command templates note Windows `python` fallback (Option A)
grep -q 'or `python` on Windows' "$TOOL/assets/agents/plus-design-reviewer.md" && ok "plus-design-reviewer.md notes Windows python fallback" || bad "plus-design-reviewer.md missing Windows python note"
grep -q 'or `python` on Windows' "$TOOL/assets/commands/plus-grill-design.md" && ok "plus-grill-design.md notes Windows python fallback" || bad "plus-grill-design.md missing Windows python note"
fi

############################################################################################################
if want X; then
echo "== X. OpenCode child-session subagent transform plugin, artifact reservation, plus-design-reviewer injection & hash guard"
WX="$WORK/x"; fresh "$WX"
run node "$TOOL/trellis-plus.mjs" apply "$WX" --all; exit_is "X: apply --all installs child-transform plugin" 0
run node "$TOOL/trellis-plus.mjs" doctor "$WX"; exit_is "X: doctor passes with child-transform plugin" 0

# Runtime behavior tests against the installed OpenCode plugin
run env -u TRELLIS_CONTEXT_ID node - "$WX" <<'MJS'
import assert from "node:assert/strict"
import { mkdirSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { pathToFileURL } from "node:url"

const dir = process.argv[2]
const taskRel = ".trellis/tasks/01-01-demo"
const taskDir = join(dir, taskRel)
const otherRel = ".trellis/tasks/01-02-other"
mkdirSync(taskDir, { recursive: true })
mkdirSync(join(dir, otherRel), { recursive: true })
mkdirSync(join(dir, ".trellis", ".runtime", "sessions"), { recursive: true })
mkdirSync(join(dir, ".trellis", "spec", "demo"), { recursive: true })

// Parent session points to taskRel
writeFileSync(
  join(dir, ".trellis", ".runtime", "sessions", "opencode_parent-ses.json"),
  JSON.stringify({ current_task: taskRel }),
)

// Specs (~28 KB total) + artifacts (~14 KB total) + tight 20 KB total budget
const bigSpec1 = "S1-CONTENT\n" + "a".repeat(12000)
const bigSpec2 = "S2-CONTENT\n" + "b".repeat(12000)
writeFileSync(join(dir, ".trellis", "spec", "demo", "s1.md"), bigSpec1)
writeFileSync(join(dir, ".trellis", "spec", "demo", "s2.md"), bigSpec2)
writeFileSync(
  join(taskDir, "implement.jsonl"),
  JSON.stringify({ file: ".trellis/spec/demo/s1.md", reason: "spec 1" }) + "\n" +
  JSON.stringify({ file: ".trellis/spec/demo/s2.md", reason: "spec 2" }) + "\n",
)
writeFileSync(
  join(taskDir, "check.jsonl"),
  JSON.stringify({ file: ".trellis/spec/demo/s1.md", reason: "check spec 1" }) + "\n",
)
writeFileSync(join(taskDir, "prd.md"), "PRD-BODY\n" + "p".repeat(3000))
writeFileSync(join(taskDir, "design.md"), "DESIGN-BODY\n" + "d".repeat(5000))
writeFileSync(join(taskDir, "implement.md"), "IMPLEMENT-BODY\n" + "i".repeat(5000))
writeFileSync(
  join(dir, ".trellis", "config.yaml"),
  "context_injection:\n  max_file_bytes: 32768\n  max_artifact_bytes: 65536\n  max_total_bytes: 20000\n",
)

const mod = await import(pathToFileURL(join(dir, ".opencode/plugins/inject-subagent-context.js")).href)
const hooks = await mod.default({ directory: dir, platform: "darwin", env: {} })
const before = hooks["tool.execute.before"]
const transform = hooks["experimental.chat.messages.transform"]

// 1) bash still gets TRELLIS_CONTEXT_ID
const bashOut = { args: { command: "echo hi" } }
await before({ tool: "bash", sessionID: "parent-ses" }, bashOut)
assert.match(bashOut.args.command, /TRELLIS_CONTEXT_ID=/)

// 2) task does NOT inline specs/artifacts and overwrites conflicting Active task hint
const taskOut = {
  args: {
    subagent_type: "trellis-implement",
    prompt: `Active task: ${otherRel}\nImplement feature X`,
  },
}
await before({ tool: "task", sessionID: "parent-ses" }, taskOut)
assert.ok(taskOut.args.prompt.length < 300, `parent prompt should stay small, got ${taskOut.args.prompt.length}`)
assert.ok(taskOut.args.prompt.includes(`Active task: ${taskRel}`), "parent taskDir should overwrite stale hint")
assert.ok(!taskOut.args.prompt.includes("PRD-BODY"), "parent prompt must not contain prd body")
assert.ok(!taskOut.args.prompt.includes("S1-CONTENT"), "parent prompt must not contain spec body")

// 3) plus-design-reviewer in tool.execute.before also gets Active task prepended without inlining
const revTaskOut = { args: { subagent_type: "plus-design-reviewer", prompt: "Round: 1\nReview design" } }
await before({ tool: "task", sessionID: "parent-ses" }, revTaskOut)
assert.ok(revTaskOut.args.prompt.startsWith(`Active task: ${taskRel}\n\nRound: 1`))
assert.ok(!revTaskOut.args.prompt.includes("DESIGN-BODY"))

// 4) child transform for trellis-implement: reserves budget for artifacts, degrades specs, adds degraded warning
const childMsgs1 = [
  { info: { role: "user", agent: "trellis-implement", sessionID: "child-impl-1" }, parts: [{ type: "text", text: taskOut.args.prompt }] },
]
await transform({}, { messages: childMsgs1 })
assert.equal(childMsgs1[0].parts.length, 2)
const inj1 = childMsgs1[0].parts[0].text
assert.ok(childMsgs1[0].parts[0].synthetic === true)
assert.ok(inj1.includes("<!-- trellis-hook-injected -->"))
assert.ok(inj1.includes("PRD-BODY") && inj1.includes("DESIGN-BODY") && inj1.includes("IMPLEMENT-BODY"), "all 3 artifacts preserved under tight budget")
assert.ok(inj1.includes("[Trellis: not inlined (total context limit reached)"), "overflowing specs degraded to index lines")
assert.ok(inj1.includes("You MUST Read any index-listed or truncated file"), "degraded warning added")
assert.ok(!inj1.includes("All dev specs are injected above"), "stale unconditional wording suppressed when degraded")

// 5) snapshot cache & first-user anchoring on multi-turn / task_id resume
writeFileSync(join(taskDir, "prd.md"), "PRD-MODIFIED-AFTER-TURN-1")
const childMsgs2 = [
  { info: { role: "user", agent: "trellis-implement", sessionID: "child-impl-1" }, parts: [{ type: "text", text: taskOut.args.prompt }] },
  { info: { role: "assistant", sessionID: "child-impl-1" }, parts: [{ type: "text", text: "working..." }] },
  { info: { role: "user", agent: "build", sessionID: "child-impl-1" }, parts: [{ type: "text", text: "follow-up" }] },
]
await transform({}, { messages: childMsgs2 })
assert.equal(childMsgs2[0].parts.length, 2, "anchored to first user message")
assert.equal(childMsgs2[2].parts.length, 1, "later user message untouched")
assert.equal(childMsgs2[0].parts[0].text, inj1, "cached snapshot reused across turns")

// 6) plus-design-reviewer child transform: injects prd/design/implement ONLY (no specs from jsonl)
writeFileSync(join(taskDir, "prd.md"), "PRD-FOR-REVIEWER")
const revMsgs = [
  { info: { role: "user", agent: "plus-design-reviewer", sessionID: "child-rev-1" }, parts: [{ type: "text", text: revTaskOut.args.prompt }] },
]
await transform({}, { messages: revMsgs })
assert.equal(revMsgs[0].parts.length, 2)
const revInj = revMsgs[0].parts[0].text
assert.ok(revInj.includes("<!-- trellis-hook-injected -->"))
assert.ok(revInj.includes("PRD-FOR-REVIEWER") && revInj.includes("DESIGN-BODY") && revInj.includes("IMPLEMENT-BODY"))
assert.ok(!revInj.includes("S1-CONTENT") && !revInj.includes("s1.md"), "reviewer must not get implement.jsonl/check.jsonl specs")

// 7) main session build agent is untouched
const mainMsgs = [
  { info: { role: "user", agent: "build", sessionID: "parent-ses" }, parts: [{ type: "text", text: "hello" }] },
]
await transform({}, { messages: mainMsgs })
assert.equal(mainMsgs[0].parts.length, 1, "main session untouched")

console.log("PLUGIN_BEHAVIOR_OK")
MJS
exit_is "X: plugin runtime tests (slim parent, child transform, budget reservation, cache, reviewer)" 0
has "X: all runtime assertions passed" "PLUGIN_BEHAVIOR_OK"

# Hash guard: local edit blocks apply without --force, succeeds with --force
WX2="$WORK/x2"; fresh "$WX2"
echo "// hand edit" >> "$WX2/.opencode/plugins/inject-subagent-context.js"
run node "$TOOL/trellis-plus.mjs" apply "$WX2" --all
exit_is "X: locally edited inject-subagent-context.js refuses overwrite without --force" 1
has "X: reports hash mismatch" "hash mismatch"
run node "$TOOL/trellis-plus.mjs" apply "$WX2" --all --force
exit_is "X: --force overwrites locally edited inject-subagent-context.js" 0
has "X: warns about --force overwrite" "replaced with --force"

# --tune-context without --patch-plugin warns about parent session accumulation
WX3="$WORK/x3"; fresh "$WX3"
run node "$TOOL/trellis-plus.mjs" apply "$WX3" --tune-context
exit_is "X: apply --tune-context succeeds" 0
has "X: warns when --tune-context used without --patch-plugin" "without --patch-plugin this accumulates in parent session history"
fi

############################################################################################################
if want Y; then
echo "== Y. update safety hardening: protected files, pre-update snapshot, manifest fail-fast, orig/ guard, prune guard, doctor"
YPATH="$HERE/fake-trellis:$PATH"; YLOG="$WORK/y.log"; export FAKE_TRELLIS_BASE="$BASE"
yi() { env PATH="$YPATH" FAKE_TRELLIS_LOG="$YLOG" "$@"; }
YUPD="node $TOOL/trellis-plus.mjs update"
YAPP="node $TOOL/trellis-plus.mjs apply"
YDOC="node $TOOL/trellis-plus.mjs doctor"
YREV="node $TOOL/trellis-plus.mjs revert"

# 1) .trellis/.gitignore, big-question/, .runtime/ protection + delete detection for RESTORE_QUIETLY
WY1="$WORK/y1"; mkproj "$WY1"
printf "# MY GITIGNORE RULE\n" >> "$WY1/.trellis/.gitignore"
mkdir -p "$WY1/.trellis/big-question" "$WY1/.trellis/.runtime/sessions"
echo "known issue" > "$WY1/.trellis/big-question/known.md"
echo '{"current_task":"demo"}' > "$WY1/.trellis/.runtime/sessions/s1.json"
check "Y: update restores rewritten .trellis/.gitignore and saves .trellis-new" 0 "saved as \.trellis/\.gitignore\.trellis-new" yi env FAKE_TRELLIS_OVERWRITE_GITIGNORE="# upstream gitignore" $YUPD "$WY1"
grep -q "MY GITIGNORE RULE" "$WY1/.trellis/.gitignore" && ok "Y: user .trellis/.gitignore line kept" || bad "Y: user .trellis/.gitignore line kept"
grep -q "upstream gitignore" "$WY1/.trellis/.gitignore.trellis-new" && ok "Y: .trellis/.gitignore.trellis-new contains upstream content" || bad "Y: .trellis/.gitignore.trellis-new contains upstream content"
check "Y: deleting .trellis/.gitignore is a violation" 1 "protected: \.trellis/\.gitignore was deleted" yi env FAKE_TRELLIS_DELETE=.trellis/.gitignore $YUPD "$WY1"
grep -q "MY GITIGNORE RULE" "$WY1/.trellis/.gitignore" && ok "Y: deleted .trellis/.gitignore restored" || bad "Y: deleted .trellis/.gitignore restored"
check "Y: deleting .trellis/config.yaml is a violation (not silent)" 1 "protected: \.trellis/config\.yaml was deleted" yi env FAKE_TRELLIS_DELETE=.trellis/config.yaml $YUPD "$WY1"
[ -f "$WY1/.trellis/config.yaml" ] && ok "Y: deleted config.yaml restored" || bad "Y: deleted config.yaml restored"
check "Y: modifying big-question/ is a violation" 1 "protected: \.trellis/big-question/known\.md was modified" yi env FAKE_TRELLIS_TOUCH=.trellis/big-question/known.md $YUPD "$WY1"
[ "$(cat "$WY1/.trellis/big-question/known.md")" = "known issue" ] && ok "Y: big-question/ restored" || bad "Y: big-question/ restored"
check "Y: deleting .runtime/ file is a violation" 1 "protected: \.trellis/\.runtime/sessions/s1\.json was deleted" yi env FAKE_TRELLIS_DELETE=.trellis/.runtime/sessions/s1.json $YUPD "$WY1"
[ -f "$WY1/.trellis/.runtime/sessions/s1.json" ] && ok "Y: .runtime/ file restored" || bad "Y: .runtime/ file restored"

# 2) pre-update snapshot + AGENTS.md user-content check + dirty tree warn + upstreamBackup accuracy
WY2="$WORK/y2"; mkproj "$WY2"
printf "\n# MY PROJECT RULE\n" >> "$WY2/AGENTS.md"
mkdir -p "$WY2/.trellis/.backup-2000-01-01T00-00-00-000Z"
check "Y: update warns about dirty git tree and changed AGENTS.md user content" 0 "uncommitted change" yi env FAKE_TRELLIS_OVERWRITE_AGENTS="<!-- TRELLIS:START -->\nnew\n<!-- TRELLIS:END -->" $YUPD "$WY2"
has "Y: warns when AGENTS.md user content changed" "content outside the Trellis/trellis-plus blocks changed"
hasnt "Y: does not report stale pre-existing upstream .backup-*" "\.backup-2000-01-01"
ls -d "$WY2"/.trellis/plus/backup/*/pre-update/AGENTS.md >/dev/null 2>&1 && ok "Y: pre-update/AGENTS.md snapshot exists" || bad "Y: pre-update/AGENTS.md snapshot exists"
ls -d "$WY2"/.trellis/plus/backup/*/pre-update/.trellis/workflow.md >/dev/null 2>&1 && ok "Y: pre-update/.trellis/workflow.md snapshot exists" || bad "Y: pre-update/.trellis/workflow.md snapshot exists"
check "Y: update reports only newly created upstream backup" 0 "\.backup-2099-01-01" yi env FAKE_TRELLIS_MKBACKUP=1 $YUPD "$WY2"

# 3) config.yaml.trellis-new avoids false positive for --tune-context when upstream unchanged
WY3="$WORK/y3"; fresh "$WY3"
run $YAPP "$WY3" --all --tune-context; exit_is "Y: apply --all --tune-context" 0
check "Y: update without real config diff skips config.yaml.trellis-new" 0 "Updated:" yi $YUPD "$WY3"
[ ! -e "$WY3/.trellis/config.yaml.trellis-new" ] && ok "Y: no false-positive config.yaml.trellis-new" || bad "Y: no false-positive config.yaml.trellis-new"

# 4) stale .plus-new cleaned after update overwrites managed file
WY4="$WORK/y4"; mkproj "$WY4"
echo "// local edit" >> "$WY4/.trellis/plus/gate.mjs"
echo "// stale new" > "$WY4/.trellis/plus/gate.mjs.plus-new"
check "Y: update removes stale .plus-new" 0 "removed stale \.trellis/plus/gate\.mjs\.plus-new" yi $YUPD "$WY4"
[ ! -e "$WY4/.trellis/plus/gate.mjs.plus-new" ] && ok "Y: stale .plus-new gone" || bad "Y: stale .plus-new gone"

# 5) loadManifest fail-fast on corrupted JSON
WY5="$WORK/y5"; mkproj "$WY5"
echo "{broken json" > "$WY5/.trellis/plus/manifest.json"
check "Y: update refuses corrupted manifest.json" 2 "corrupted or invalid JSON" yi $YUPD "$WY5"
check "Y: apply refuses corrupted manifest.json" 2 "corrupted or invalid JSON" $YAPP "$WY5" --all
check "Y: doctor refuses corrupted manifest.json" 2 "corrupted or invalid JSON" $YDOC "$WY5"
[ "$(cat "$WY5/.trellis/plus/manifest.json")" = "{broken json" ] && ok "Y: corrupted manifest.json left untouched" || bad "Y: corrupted manifest.json left untouched"

# 6) orig/ safety: never save previous trellis-plus patch as upstream original; honest --force log; revert warn when orig missing
WY6="$WORK/y6"; mkproj "$WY6"
rm -rf "$WY6/.trellis/plus/orig"
# Simulate an older trellis-plus patch whose sha matches manifest.pluginInjectSha
echo "// old trellis-plus OpenCode patch" > "$WY6/.opencode/plugins/inject-subagent-context.js"
python3 - "$WY6/.trellis/plus/manifest.json" "$WY6/.opencode/plugins/inject-subagent-context.js" <<'PY'
import hashlib, json, sys
m = json.load(open(sys.argv[1], encoding="utf8"))
m["pluginInjectSha"] = hashlib.sha256(open(sys.argv[2], "rb").read()).hexdigest()
json.dump(m, open(sys.argv[1], "w", encoding="utf8"), indent=2)
PY
check "Y: apply refuses to save old patch as orig/ when orig missing" 0 "NOT saving the previous trellis-plus patch" $YAPP "$WY6" --all
[ ! -e "$WY6/.trellis/plus/orig/.opencode/plugins/inject-subagent-context.js" ] && ok "Y: orig/ was not polluted with old patch" || bad "Y: orig/ was not polluted with old patch"
check "Y: revert warns when orig/ is missing for patched inject plugin" 0 "backup missing in \.trellis/plus/orig" $YREV "$WY6"
WY6B="$WORK/y6b"; mkproj "$WY6B"
echo "// hand edit" >> "$WY6B/.opencode/plugins/inject-subagent-context.js"
check "Y: --force with existing orig/ keeps existing upstream copy and logs honestly" 0 "existing upstream copy kept" $YAPP "$WY6B" --all --force

# 7) pruneObsolete does not delete platform files when platform dir still exists without entry files
WY7="$WORK/y7"; mkdir -p "$WY7"
yi node "$TOOL/trellis-plus.mjs" install "$WY7" --codex -u luke >/dev/null 2>&1
rm -f "$WY7/.codex/agents/trellis-implement.toml" "$WY7/.codex/agents/trellis-check.toml"
check "Y: apply keeps Codex managed files when .codex/ exists without entry files" 0 "skipping prune to avoid accidental deletion" $YAPP "$WY7" --all
[ -f "$WY7/.codex/agents/plus-design-reviewer.toml" ] && ok "Y: plus-design-reviewer.toml preserved" || bad "Y: plus-design-reviewer.toml preserved"

# 8) stampVersion only touches top-level version, never nested version
WY8="$WORK/y8"; mkproj "$WY8"
python3 - "$WY8/.trellis/plus/plus.config.json" <<'PY'
import sys
open(sys.argv[1], "w", encoding="utf8").write('{\n  "custom": { "version": "0.1.0" },\n  "version": "1.0.0"\n}\n')
PY
check "Y: apply stamps only top-level version" 0 "version $TVER_RE" $YAPP "$WY8" --all
python3 - "$WY8/.trellis/plus/plus.config.json" "$TV" <<'PY'
import sys
s = open(sys.argv[1], encoding="utf8").read()
expected = '{\n  "custom": { "version": "0.1.0" },\n  "version": "' + sys.argv[2] + '"\n}\n'
assert s == expected, repr(s)
PY
[ $? -eq 0 ] && ok "Y: nested version and layout preserved byte-for-byte" || bad "Y: nested version and layout preserved byte-for-byte"

# 9) doctor catches broken gate.mjs and failing Python parser check
WY9="$WORK/y9"; mkproj "$WY9"
echo "this is ( not valid js" > "$WY9/.trellis/plus/gate.mjs"
check "Y: doctor reports broken gate.mjs as not runnable" 1 "gate\.mjs not runnable" $YDOC "$WY9"
WY9B="$WORK/y9b"; mkproj "$WY9B"
echo "raise RuntimeError('boom')" > "$WY9B/.trellis/scripts/common/workflow_phase.py"
check "Y: doctor reports failing workflow_phase step parser" 1 "workflow_phase step parser check failed" $YDOC "$WY9B"
fi

echo
echo "================ passed: $PASS   failed: $FAIL   skipped: $SKIP   (workdir: $WORK)"
exit $FAIL
