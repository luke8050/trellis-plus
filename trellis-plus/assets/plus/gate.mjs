/**
 * trellis-plus gate — deterministic checks for the Trellis planning/execution workflow (v2).
 *
 * Installed by `trellis-plus.mjs apply` into `.trellis/plus/gate.mjs`. Zero dependencies, Node >= 18.
 * Commit this file with the project so teammates can run the gates without the installer.
 *
 * Usage: node .trellis/plus/gate.mjs <command> [task-dir] [options]
 *
 *   tier <task> [S|M|L] [--reason "<why>"]   show / set the task tier (stored in task.json meta.plus_tier); S/M need a reason
 *   seed <task> [--prd-only]   create the templates for the tier (prd.md; M/L: design.md, implement.md; L: research/code-map.md).
 *                          Full-stack: seed the PARENT with --prd-only (shared prd.md), then seed each child task (own design.md + implement.md, shared PRD)
 *   align <task>           prd.md: "对齐状态：已对齐", no open questions, decision log (M/L), every requirement numbered R<n>
 *   anchors <task>         verify every `path:line#Symbol` anchor in design / implement / research/code-map.md
 *   lint-plan <task>       size hints, placeholders, anchors, sections, R coverage, impact table, test matrix
 *   design-review <task>   L tier: reviews/design-review.md header + every blocker answered in design-review-resolution.md
 *   matrix <task>          print the R -> module -> test coverage matrix (paste into design.md section 10; on a parent task: the whole family)
 *   status <task>          tier, file sizes, gate results and the next step (0 tokens)
 *   usage <task> [--phase <name> --tokens <n> [--note <text>]]   record / sum the tokens spent per phase
 *   pre-start <task>       tier-aware gate behind `task.py start`
 *   test [--task <t>] [--base <ref>] [--staged] [--run]   every changed Service/Controller needs a unit test (Maven multi-module)
 *   ocr  [--task <t>] [--run] [--inspect] [--force --reason "<why>"]       run / verify alibaba open-code-review + severity-aware triage
 *   pre-commit [--task <t>] [--run] [--hook]   test + ocr (--hook = git pre-commit mode: staged files only)
 *   gates                  list every gate, its switch (profile / gates.* in plus.config.json) and what it checks (0 tokens)
 *   flow <task> [bugfix|feature] [--from <task>] show / set the flow: a bug fix of a committed feature is flow bugfix (no tier, no prd.md, no align; one bugfix.md)
 *   bug-plan <task> bugfix flow: bugfix.md sections, real root-cause anchors, a clear fix plan, allowed files, regression tests (also run by pre-start)
 *   bug-verify <task> [--base <ref>] [--staged] bugfix flow: scope (ask the user), regression test in the diff, risk signals (also run by test / pre-commit)
 * lightweight <task> --reason "<why>" deprecated alias of `tier <task> S`
 *
 * Exit code: 0 = pass, 1 = gate failed, 2 = usage / environment error.
 * Bypass (deliberate, e.g. in a git hook): TRELLIS_PLUS_SKIP_GATE=1
 * Hook task selection: --task, then TRELLIS_PLUS_TASK, then the session task, then the ONLY in_progress task.
 */
import { existsSync, readFileSync, writeFileSync, mkdirSync, readdirSync, statSync, copyFileSync, appendFileSync } from "node:fs"
import { join, resolve, dirname, relative, basename, sep } from "node:path"
import { spawnSync } from "node:child_process"
import { fileURLToPath } from "node:url"

const HERE = dirname(fileURLToPath(import.meta.url))
const ROOT = resolve(HERE, "..", "..")
const PLUS_DIR = HERE
const IS_WIN = process.platform === "win32"

let _pyCache = undefined
/** Resolve a Python >= 3.9 executable across POSIX and Windows (skips Windows Store python3.exe stub). */
function resolvePython() {
  if (_pyCache !== undefined) return _pyCache
  const candidates = []
  if (process.env.TRELLIS_PYTHON?.trim()) candidates.push([process.env.TRELLIS_PYTHON.trim()])
  candidates.push(["python3"], ["python"])
  if (IS_WIN) candidates.push(["py", "-3"])
  for (const [cmd, ...pre] of candidates) {
    const r = spawnSync(cmd, [...pre, "-c", "import sys; print(sys.version_info[0]*100+sys.version_info[1])"], { encoding: "utf8", windowsHide: true })
    const ver = r.status === 0 ? Number((r.stdout || "").trim()) : NaN
    if (!r.error && Number.isFinite(ver) && ver >= 309) return (_pyCache = { cmd, pre, version: ver })
  }
  return (_pyCache = null)
}
function runPython(args, opts = {}) {
  const py = resolvePython()
  if (!py) return { error: new Error("Python >= 3.9 not found"), status: null, stdout: "", stderr: "" }
  return spawnSync(py.cmd, [...py.pre, ...args], { encoding: "utf8", windowsHide: true, ...opts })
}

// ───────────────────────── config ─────────────────────────

const DEFAULT_CONFIG = {
  tiers: {
    budget: { S: 60000, M: 150000, L: 320000 }, // token targets (upper bounds, not measured); OCR is not counted
    maxClassesM: 3, // tier M: at most this many changed Service/Controller classes, one Maven module
  },
  limits: { prd: 10240, designM: 12288, designL: 30720, implement: 20480, total: 61440 }, // bytes, WARNING only (never blocks); total = prd+design+implement (sub-agents get all three injected). research/code-map.md has no limit: it is not injected
  planning: {
    anchorSymbolWindow: 15,
    highRiskRefs: 5, // a symbol with >= this many references must be marked 高风险 in design.md section 7
  },
  review: { maxRounds: 1 },
  bugfix: { scopeLock: "confirm", warnFiles: 5, warnLines: 200 }, // flow bugfix: a changed file outside bugfix.md 允许改动文件: "confirm" = blocks until user confirms in 8 范围确认 or adds to 4 (default) | "error" = strict allowlist (4 only) | "off"; the size hints only warn
  profile: "standard", // preset of the gate switches: "standard" (v2 default) | "strict" | "light"; `gates.<name>` overrides single gates
  gates: {}, // { align | lintPlan | designReview | manifests | test | ocr | hook : "error" | "warn" | "off" }
  hook: { runTests: false }, // git pre-commit hook: also run the unit tests (slow); default = static checks only
  testGate: {
    include: [
      "**/src/main/java/**/*Controller.java",
      "**/src/main/java/**/*Service.java",
      "**/src/main/java/**/*ServiceImpl.java",
    ],
    exclude: ["**/src/test/**", "**/target/**"],
    testPathMap: [
      { from: "^(.*)src/main/java/(.*)/([A-Za-z0-9_$]+)\\.java$", to: "$1src/test/java/$2/$3Test.java" },
      { from: "^(.*)src/main/java/(.*)/([A-Za-z0-9_$]+)\\.java$", to: "$1src/test/java/$2/$3Tests.java" },
    ],
    stripSuffixes: ["Impl"],
    skipInterfaces: true,
    requireTestChanged: true,
    requireTestAnnotation: true,
    testAnnotationPattern: "@(?:[\\w.]+\\.)?(Test|ParameterizedTest|RepeatedTest|TestFactory)\\b",
    methodLevel: "warn", // changed Service methods must be referenced by the test class: "warn" | "error" | "off" (approximate, name based)
    // Maven multi-module: the module is the nearest pom.xml directory above the changed file; tests must live in the same module.
    runCommand: "mvn -q -pl {module} -am test -Dtest={classes} -Dsurefire.failIfNoSpecifiedTests=false",
    runCommandRoot: "mvn -q test -Dtest={classes} -Dsurefire.failIfNoSpecifiedTests=false", // module == project root
  },
  ocr: {
    enabled: true,
    required: true,
    command: "ocr",
    extraArgs: [],
    maxRerun: 2, // first run is free; a rerun is allowed only after critical/high findings, at most this many times
    mode: "auto", // "auto": `ocr llm test` first, ocr when it works, otherwise delegation mode (the coding agent reviews the code itself) | "cli": ocr only (failure = error) | "delegate": never call ocr
    sourceGlobs: ["**/*.java", "**/*.kt", "**/*.groovy", "**/*.xml", "**/*.sql", "**/*.properties", "**/*.yml", "**/*.yaml"],
    sourceExclude: ["**/target/**", "**/.trellis/**", "**/.opencode/**", "**/.codex/**", "**/.omp/**", "**/.pi/**", "**/.agents/**", "**/node_modules/**"],
    blockingSeverities: ["critical", "high"], // may not be deferred; false-positive needs a code anchor
    background: true, // pass a short task summary to ocr via --background-file
    backgroundMaxChars: 3000,
  },
}

function deepMerge(a, b) {
  if (Array.isArray(a) || Array.isArray(b) || typeof a !== "object" || typeof b !== "object" || !a || !b) {
    return b === undefined ? a : b
  }
  const out = { ...a }
  for (const k of Object.keys(b)) out[k] = deepMerge(a[k], b[k])
  return out
}

function loadConfig() {
  const p = join(PLUS_DIR, "plus.config.json")
  let cfg = DEFAULT_CONFIG
  if (existsSync(p)) {
    try { cfg = deepMerge(DEFAULT_CONFIG, JSON.parse(readFileSync(p, "utf8"))) } catch (e) { fail2(`plus.config.json is not valid JSON: ${e.message}`) }
  }
  checkGates(cfg)
  return cfg
}

// ───────────────────────── gate switches ─────────────────────────
// Every blocking check can be switched: "error" (blocks, exit 1) | "warn" (printed, never blocks) | "off" (not run at all).
// `profile` presets the switches, `gates.<name>` overrides one of them. Default = standard. Use "strict" for the stricter variants (ocr.onIncomplete + methodLevel error).

const GATES = {
  align: "prd.md: 对齐状态：已对齐, 待确认问题 empty, 决策记录 (M/L), every requirement numbered R<n>, placeholders, size",
  lintPlan: "M/L design.md + implement.md: placeholders, real anchors, sections, R coverage, impact table, test matrix, tier M limits (size is a warning)",
  designReview: "L: reviews/design-review.md header + every blocker answered in design-review-resolution.md",
  manifests: "task.py start: implement.jsonl / check.jsonl carry real spec entries besides the [plus] guides (step 1.3)",
  test: "every changed Service/Controller has a changed JUnit5 unit test (same Maven module); tier S/M limits",
  ocr: "ocr review (or delegation mode) report exists, is fresh, every finding triaged by severity",
  bugfix: "flow bugfix: bug-plan (bugfix.md sections, anchors, fix plan, allowed files, regression tests) before start; bug-verify (scope, regression test in the diff, risk signals) at 2.4 / pre-commit",
  hook: "git pre-commit hook (tests + OCR triage on the staged files)",
}
const PROFILES = {
  strict: {},
  standard: { designReview: "warn", manifests: "off" },
  light: { lintPlan: "warn", designReview: "off", manifests: "off", ocr: "warn", bugfix: "warn", hook: "warn" },
}
const GATE_MODES = ["error", "warn", "off"]

function checkGates(cfg) {
  if (!PROFILES[cfg.profile]) fail2(`plus.config.json: profile "${cfg.profile}" is unknown (use ${Object.keys(PROFILES).join(" | ")})`)
  for (const [k, v] of Object.entries(cfg.gates ?? {})) {
    if (!GATES[k]) fail2(`plus.config.json: gates.${k} is unknown (gates: ${Object.keys(GATES).join(", ")})`)
    if (!GATE_MODES.includes(v)) fail2(`plus.config.json: gates.${k} = ${JSON.stringify(v)} is invalid (use ${GATE_MODES.join(" | ")})`)
  }
  if (!SCOPE_MODES.includes(cfg.bugfix.scopeLock)) fail2(`plus.config.json: bugfix.scopeLock "${cfg.bugfix.scopeLock}" is invalid (use ${SCOPE_MODES.join(" | ")})`)
}

/** Effective mode of a gate and where it comes from. */
function gateInfo(cfg, name) {
  if (cfg.gates && cfg.gates[name]) return { mode: cfg.gates[name], from: `gates.${name}` }
  if (PROFILES[cfg.profile][name]) return { mode: PROFILES[cfg.profile][name], from: `profile ${cfg.profile}` }
  return { mode: "error", from: cfg.profile === "strict" ? "default (strict)" : `profile ${cfg.profile}` }
}
const gateMode = (cfg, name) => gateInfo(cfg, name).mode

/** warn: failures are shown as warnings and never block. */
function applyMode(rep, cfg, name) {
  if (gateMode(cfg, name) === "warn" && rep.errors.length) {
    rep.warnings.push(...rep.errors.map((e) => `(gates.${name}=warn, would block otherwise) ${e}`))
    rep.errors = []
  }
  return rep
}
function skippedReport(title, name) {
  const r = new Report(title)
  r.note(`skipped: ${name} is off (${gateInfo(CFG, name).from})`)
  return r
}
/** Run a gate under its switch: off = not executed at all (no side effects, e.g. no ocr call). */
function runGate(name, cfg, title, fn) {
  if (gateMode(cfg, name) === "off") return skippedReport(title, name)
  return applyMode(fn(), cfg, name)
}
let CFG = DEFAULT_CONFIG

function cmdGates(cfg) {
  console.log(`== gates  (profile: ${cfg.profile}) ==`)
  for (const k of Object.keys(GATES)) {
    const g = gateInfo(cfg, k)
    console.log(`  ${k.padEnd(13)} ${g.mode.padEnd(5)} [${g.from}]  ${GATES[k]}`)
  }
  console.log("  Always on, not switchable: the tier decision before seed/start in feature flow (flow bugfix uses no tier), exit-code contract, TRELLIS_PLUS_SKIP_GATE.")
  console.log('  Change: plus.config.json  "profile": "strict|standard|light"  and/or  "gates": { "<name>": "error|warn|off" }')
  return 0
}

// ───────────────────────── helpers ─────────────────────────

class Report {
  constructor(title) {
    this.title = title
    this.errors = []
    this.warnings = []
    this.notes = []
  }
  error(m) { this.errors.push(m) }
  warn(m) { this.warnings.push(m) }
  note(m) { this.notes.push(m) }
  get ok() { return this.errors.length === 0 }
  print() {
    console.log(`\n== ${this.title} ==`)
    for (const n of this.notes) console.log(`  · ${n}`)
    for (const w of this.warnings) console.log(`  ! WARN  ${w}`)
    for (const e of this.errors) console.log(`  ✗ FAIL  ${e}`)
    console.log(this.ok ? `  ✓ PASS${this.warnings.length ? ` (${this.warnings.length} warning(s))` : ""}` : `  ✗ ${this.errors.length} problem(s) — gate failed`)
  }
}

function fail2(msg) {
  console.error(`trellis-plus gate: ${msg}`)
  process.exit(2)
}

function parseArgs(argv) {
  const pos = []
  const opts = {}
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i]
    if (a.startsWith("--")) {
      const key = a.slice(2)
      const next = argv[i + 1]
      if (next !== undefined && !next.startsWith("--")) { opts[key] = next; i++ } else opts[key] = true
    } else pos.push(a)
  }
  return { pos, opts }
}

function resolveTask(input) {
  if (!input) fail2("task directory required (e.g. .trellis/tasks/10-09-my-task)")
  const cands = [
    resolve(process.cwd(), input),
    resolve(ROOT, input),
    resolve(ROOT, ".trellis", "tasks", input),
  ]
  for (const c of cands) if (existsSync(c) && statSync(c).isDirectory()) return c
  const tasksDir = join(ROOT, ".trellis", "tasks")
  if (existsSync(tasksDir)) {
    const hit = readdirSync(tasksDir).filter((d) => d === input || d.endsWith("-" + input))
    if (hit.length === 1) return join(tasksDir, hit[0])
  }
  fail2(`task directory not found: ${input}`)
}

/**
 * All tasks whose task.json says status=in_progress — except Trellis's own onboarding task (`00-bootstrap-*`): every
 * freshly initialised project carries it as in_progress, and it would make "the only in_progress task" never true.
 */
function inProgressTasks() {
  const tasksDir = join(ROOT, ".trellis", "tasks")
  if (!existsSync(tasksDir)) return []
  const out = []
  for (const d of readdirSync(tasksDir)) {
    if (/^00-bootstrap/.test(d)) continue
    const tj = join(tasksDir, d, "task.json")
    if (!existsSync(tj)) continue
    try { if (JSON.parse(readFileSync(tj, "utf8")).status === "in_progress") out.push(join(tasksDir, d)) } catch { /* ignore broken task.json */ }
  }
  return out
}

/** Set by taskFromOpts when several tasks are in_progress and nothing says which one is meant. */
let TASK_AMBIGUOUS = null

/**
 * Task selection: --task > TRELLIS_PLUS_TASK > the session task (`task.py current`) > the ONLY in_progress task.
 * With several in_progress tasks and no hint the result is null and TASK_AMBIGUOUS lists the candidates (never "newest wins").
 */
function taskFromOpts(opts) {
  TASK_AMBIGUOUS = null
  if (opts.task && opts.task !== true) return resolveTask(opts.task)
  const env = process.env.TRELLIS_PLUS_TASK
  if (env && env.trim()) return resolveTask(env.trim())
  const r = runPython([join(ROOT, ".trellis", "scripts", "task.py"), "current", "--json"], { cwd: ROOT })
  if (r.status === 0 && r.stdout) {
    try {
      const j = JSON.parse(r.stdout)
      // 0.6.x: {"current_task": {"dir": ".trellis/tasks/<name>", "id": ..., "status": ...}, "source": ...}
      const ct = j.current_task
      const p = (ct && typeof ct === "object" ? ct.dir : ct) || j.task_path || j.path || j.task
      if (typeof p === "string" && p) return resolveTask(p)
    } catch { /* fall through */ }
  }
  const all = inProgressTasks()
  if (all.length === 1) {
    console.log(`  · no session task context; using the only in_progress task: ${relative(ROOT, all[0])}`)
    return all[0]
  }
  if (all.length > 1) TASK_AMBIGUOUS = all.map((d) => relative(ROOT, d))
  return null
}

const read = (p) => (existsSync(p) ? readFileSync(p, "utf8").replace(/\r\n/g, "\n") : null)
const bytesOf = (s) => Buffer.byteLength(s ?? "")

function git(args) {
  const r = spawnSync("git", args, { cwd: ROOT, encoding: "utf8", maxBuffer: 64 * 1024 * 1024 })
  return { ok: r.status === 0, out: (r.stdout || "").trim(), err: (r.stderr || "").trim() }
}

/** Tracked + untracked (not ignored) files of the repo, cached: used to resolve short / partial paths. */
let FILE_INDEX = null
function fileIndex() {
  if (FILE_INDEX) return FILE_INDEX
  const r = git(["ls-files", "--cached", "--others", "--exclude-standard"])
  FILE_INDEX = r.ok ? r.out.split("\n").filter(Boolean) : []
  return FILE_INDEX
}

/**
 * Resolve a path as written in a document to files of the repo. The full path from the repo root is not required:
 * `OrderService.java` or `service/OrderService.java` find `src/main/java/.../service/OrderService.java` by suffix.
 * Returns the repo-relative candidates (exactly one = unambiguous, none = the file does not exist).
 */
function resolveFile(file) {
  const f = String(file).replace(/\\/g, "/").replace(/^\.\//, "")
  const abs = resolve(ROOT, f)
  if (abs.startsWith(ROOT) && existsSync(abs) && statSync(abs).isFile()) return [relative(ROOT, abs).replace(/\\/g, "/")]
  if (f.startsWith("/") || f.split("/").includes("..")) return []
  return fileIndex().filter((x) => x === f || x.endsWith("/" + f))
}

function globToRegex(glob) {
  let re = ""
  for (let i = 0; i < glob.length; i++) {
    const c = glob[i]
    if (c === "*") {
      if (glob[i + 1] === "*") {
        if (glob[i + 2] === "/") { re += "(?:.*/)?"; i += 2 } else { re += ".*"; i += 1 }
      } else re += "[^/]*"
    } else if (c === "?") re += "[^/]"
    else if ("\\^$+.()|{}[]".includes(c)) re += "\\" + c
    else re += c
  }
  return new RegExp("^" + re + "$")
}
const matchAny = (globs, path) => globs.some((g) => globToRegex(g).test(path))
const toPosix = (p) => p.split(sep).join("/")

/** Split markdown into sections keyed by H2 heading text (fenced code ignored). */
function sectionsOf(md) {
  const out = []
  let cur = null
  let inFence = false
  for (const line of md.split("\n")) {
    if (/^```/.test(line)) inFence = !inFence
    const m = !inFence && line.match(/^##\s+(.*)$/)
    if (m) { cur = { heading: m[1].trim(), body: [] }; out.push(cur); continue }
    if (cur) cur.body.push(line)
  }
  return out.map((s) => ({ heading: s.heading, body: s.body.join("\n") }))
}
const findSection = (secs, key) => secs.find((s) => s.heading.toLowerCase().includes(key.toLowerCase()))

function parseTable(body) {
  const rows = []
  for (const line of body.split("\n")) {
    if (!/^\s*\|/.test(line)) continue
    const cells = line.trim().replace(/^\||\|$/g, "").split("|").map((c) => c.trim())
    if (cells.every((c) => /^:?-{2,}:?$/.test(c))) continue
    rows.push(cells)
  }
  if (rows.length < 2) return []
  const head = rows[0].map((h) => h.toLowerCase())
  return rows.slice(1).map((r) => Object.fromEntries(head.map((h, i) => [h, (r[i] ?? "").replace(/`/g, "").trim()])))
}
/** value of the first column whose header contains one of `keys` */
const col = (row, keys) => { const k = Object.keys(row).find((h) => keys.some((x) => h.includes(x))); return k === undefined ? "" : row[k] }

/** Remove HTML comments but keep line numbers stable. */
const stripComments = (t) => t.replace(/<!--[\s\S]*?-->/g, (m) => m.replace(/[^\n]/g, ""))
const refs = (t, re) => [...new Set([...(t ?? "").matchAll(re)].map((m) => m[0]))]
const R_RE = /\bR\d+(?:\.\d+)*\b/g // R1, R1.1, R2.3.1: the whole dotted id is one requirement id
const R_HEAD_RE = /^R\d+(?:\.\d+)*\b/
/** Leaf ids: R1 is only a group when R1.1 exists; groups need no coverage of their own. */
const leafIds = (ids) => ids.filter((q) => !ids.some((o) => o.startsWith(q + ".")))
/** A cited id is known when it is defined, or when it is a group whose children are defined. */
const knownId = (r, ids) => ids.includes(r) || ids.some((o) => o.startsWith(r + "."))
/** Citing a group (R1) covers its children (R1.1, R1.2…). */
const expandIds = (cited, ids) => { const out = new Set(); for (const c of cited) { out.add(c); for (const o of ids) if (o.startsWith(c + ".")) out.add(o) } return out }

// A template slot looks like 【填写：…】, so unfilled templates fail; instruction text in templates must not use these words.
const PLACEHOLDER_RE = /(\bTBD\b|\bTODO\b|\bXXX\b|待补充|待定|<填写[^>]*>|【填写[^】]*】|\{\{[^}]*\}\})/
const ANCHOR_RE = /`?([A-Za-z0-9_@.\-/\\[\]]+\.[A-Za-z0-9]+):(\d+)(?:-(\d+))?#([A-Za-z_$][\w$.<>]*)`?/g

function placeholders(name, txt, rep, max = 5) {
  let n = 0
  txt.split("\n").forEach((line, i) => {
    if (!PLACEHOLDER_RE.test(line)) return
    if (++n <= max) rep.error(`${name}:${i + 1} unresolved placeholder: ${line.trim().slice(0, 80)}`)
  })
  if (n > max) rep.error(`${name}: … and ${n - max} more unresolved placeholder(s)`)
}

/** Changed files relative to ROOT. staged=true → index only (git hook); otherwise working tree + untracked vs base. */
function changedFiles(base, staged = false) {
  const files = new Set()
  const args = staged
    ? ["diff", "--cached", "--name-only", "--diff-filter=ACMR", "--relative"]
    : ["diff", "--name-only", "--diff-filter=ACMR", "--relative", base]
  const d = git(args)
  if (!d.ok) fail2(`git diff failed: ${d.err}`)
  d.out.split("\n").filter(Boolean).forEach((f) => files.add(f))
  if (!staged) {
    const u = git(["ls-files", "--others", "--exclude-standard"])
    if (u.ok) u.out.split("\n").filter(Boolean).forEach((f) => files.add(f))
  }
  return [...files].map(toPosix)
}

const isSource = (f, oc) => matchAny(oc.sourceGlobs, f) && !matchAny(oc.sourceExclude, f)

function readJsonl(p) {
  return (read(p) ?? "").split("\n").map((l) => l.trim()).filter(Boolean).flatMap((l) => {
    try { const o = JSON.parse(l); return o && typeof o === "object" && o.file ? [o] : [] } catch { return [] }
  })
}

// ───────────────────────── tier ─────────────────────────

const TIERS = ["S", "M", "L"]

function readTaskJson(taskDir) {
  const p = join(taskDir, "task.json")
  try { return { path: p, raw: readFileSync(p, "utf8"), data: JSON.parse(readFileSync(p, "utf8")) } } catch { return null }
}

// ── parent / child tasks (full-stack work: ONE shared prd.md on the parent, one design.md + implement.md per child) ──

const TASKS_ROOT = () => join(ROOT, ".trellis", "tasks")
const taskDirByName = (name) => {
  const d = join(TASKS_ROOT(), basename(String(name).trim()))
  return existsSync(join(d, "task.json")) ? d : null
}
/** The parent task directory (task.json `parent`), or null. */
function parentOf(taskDir) {
  const p = readTaskJson(taskDir)?.data?.parent
  return typeof p === "string" && p.trim() ? taskDirByName(p) : null
}
/** Child task directories (task.json `children`) that exist on disk. */
function childrenOf(taskDir) {
  const c = readTaskJson(taskDir)?.data?.children
  return Array.isArray(c) ? c.map((n) => (typeof n === "string" ? taskDirByName(n) : null)).filter(Boolean) : []
}
/**
 * Where the PRD of a task lives. A child task whose own prd.md has no plus structure (no 对齐状态 line: absent, or the
 * stub / Trellis skeleton) uses the parent's prd.md; a child that carries a complete prd.md of its own keeps it.
 */
function prdSource(taskDir) {
  const own = join(taskDir, "prd.md")
  const par = parentOf(taskDir)
  if (par && !/^对齐状态[:：]/m.test(stripComments(read(own) ?? ""))) {
    const pp = join(par, "prd.md")
    if (existsSync(pp)) return { path: pp, inherited: true, owner: par }
  }
  return { path: own, inherited: false, owner: taskDir }
}
const readPrd = (taskDir) => read(prdSource(taskDir).path)

/**
 * Tier resolution. Stored in task.json `meta.plus_tier` (same place `task.py set-meta` writes).
 * A v1.x `.plus-lightweight` marker counts as S. No tier: `legacy` = the task carries v1.x artifacts (alignment.md,
 * design-r*-*.md reviews, DES-n ids) and is judged as L with format findings downgraded to warnings;
 * anything else is "unset" and has to get a tier first.
 */
function taskTier(taskDir) {
  const tj = readTaskJson(taskDir)
  const m = tj?.data?.meta
  const t = typeof m?.plus_tier === "string" ? m.plus_tier.trim().toUpperCase() : ""
  if (TIERS.includes(t)) return { tier: t, reason: String(m.plus_tier_reason ?? ""), legacy: false, unset: false }
  // a child task without a tier of its own takes the parent's (the human decision was made once, for the whole requirement)
  const par = parentOf(taskDir)
  const pm = par ? readTaskJson(par)?.data?.meta : null
  const pt = typeof pm?.plus_tier === "string" ? pm.plus_tier.trim().toUpperCase() : ""
  if (TIERS.includes(pt)) return { tier: pt, reason: `inherited from parent ${basename(par)}${pm.plus_tier_reason ? `: ${pm.plus_tier_reason}` : ""}`, legacy: false, unset: false, inherited: true }
  if (existsSync(join(taskDir, ".plus-lightweight"))) return { tier: "S", reason: (read(join(taskDir, ".plus-lightweight")) ?? "").trim(), legacy: true, unset: false }
  const rdir = join(taskDir, "reviews")
  const oldReview = existsSync(rdir) && readdirSync(rdir).some((f) => /^design-r\d+-(accuracy|coverage|impact)\.md$/.test(f))
  const oldDesign = /\bDES-\d+\b/.test(read(join(taskDir, "design.md")) ?? "")
  if (existsSync(join(taskDir, "alignment.md")) || oldReview || oldDesign) return { tier: "L", reason: "", legacy: true, unset: false }
  return { tier: null, reason: "", legacy: false, unset: true }
}

function needTier(rep, ti) {
  if (!ti.unset) return false
  rep.error("task has no tier. You propose S/M/L with the reasons, ASK the user to choose in the conversation, then record their choice: `node .trellis/plus/gate.mjs tier <task> S|M|L --reason \"<reasons + user confirmed>\"`")
  return true
}

const TIER_RANK = { S: 0, M: 1, L: 2 }
/** The smallest tier the changed files support: a recommendation only, never enforced. */
function suggestTier(sc, cfg) {
  const mods = new Set(sc.map(moduleOf))
  return sc.length > cfg.tiers.maxClassesM || mods.size > 1 ? "L" : sc.length > 0 ? "M" : "S"
}

// ── progress record: task.json meta.plus_progress = { flow, tier, steps: [{ id, name, state: done|todo, at? }], current } ──
// Written by the gates themselves when they pass or fail (0 tokens, nothing self-reported by the AI); `trellis-plus status` only reads it.
// (Previously stored in meta.plus_flow; readProgress still reads legacy object values and migrates them to meta.plus_progress on write.)
const FLOW_STEPS = { "1.0": "定级", "1.2": "代码勘探", "1.1": "澄清与对齐", "1.6": "计划文档", "1.7": "设计评审", "1.4": "启动任务", "2.1": "实现与检查", "2.4": "单测门禁", "2.5": "OCR 评审", "3.4": "提交" }
const FLOW_BY_TIER = {
  S: ["1.0", "1.1", "1.4", "2.1", "2.4", "2.5", "3.4"],
  M: ["1.0", "1.1", "1.6", "1.4", "2.1", "2.4", "2.5", "3.4"],
  L: ["1.0", "1.2", "1.1", "1.6", "1.7", "1.4", "2.1", "2.4", "2.5", "3.4"],
}
const FLOW_BUGFIX = [
  ["1.0", "bugfix 建单"],
  ["1.6", "缺陷分析 (bug-plan)"],
  ["1.4", "启动任务"],
  ["2.1", "先红后绿修复"],
  ["2.4", "单测与范围校验"],
  ["2.5", "OCR 评审"],
  ["3.4", "提交"],
]
const isProgressObj = (v) => !!(v && typeof v === "object" && Array.isArray(v.steps))
const readProgress = (meta) => (isProgressObj(meta?.plus_progress) ? meta.plus_progress : isProgressObj(meta?.plus_flow) ? meta.plus_flow : null)
const withCurrent = (f) => ({ ...(f.flow ? { flow: f.flow } : {}), tier: f.tier ?? null, steps: f.steps, current: f.steps.find((x) => x.state !== "done")?.id ?? null })
/** The step list of a tier; steps already done in `prev` stay done (a tier change keeps the progress). 1.0 is done by definition. */
function buildFlow(tier, prev) {
  const old = new Map((Array.isArray(prev?.steps) ? prev.steps : []).map((x) => [x.id, x]))
  const now = new Date().toISOString()
  return withCurrent({ flow: "feature", tier, steps: FLOW_BY_TIER[tier].map((id) => {
    const o = old.get(id)
    if (o?.state === "done") return { id, name: FLOW_STEPS[id], state: "done", at: o.at }
    return id === "1.0" ? { id, name: FLOW_STEPS[id], state: "done", at: now } : { id, name: FLOW_STEPS[id], state: "todo" }
  }) })
}
function buildBugfixFlow(prev) {
  const old = new Map((Array.isArray(prev?.steps) ? prev.steps : []).map((x) => [x.id, x]))
  const now = new Date().toISOString()
  return withCurrent({
    flow: "bugfix",
    tier: null,
    steps: FLOW_BUGFIX.map(([id, name]) => {
      const o = old.get(id)
      if (o?.state === "done") return { id, name, state: "done", at: o.at }
      return id === "1.0" ? { id, name, state: "done", at: now } : { id, name, state: "todo" }
    }),
  })
}
/** A gate passed (ok) -> that step and every earlier one are done; failed -> that step and every later one are todo again. */
function recordStep(taskDir, id, ok) {
  const tj = readTaskJson(taskDir)
  if (!tj) return
  const fl = taskFlow(taskDir)
  const meta = tj.data.meta && typeof tj.data.meta === "object" ? tj.data.meta : {}
  let prog = readProgress(meta)
  if (fl.bugfix) {
    if (!prog || prog.flow !== "bugfix" || !Array.isArray(prog.steps)) prog = buildBugfixFlow(null)
  } else {
    const ti = taskTier(taskDir)
    if (ti.unset || ti.legacy) return
    if (!prog || prog.flow === "bugfix" || prog.tier !== ti.tier || !Array.isArray(prog.steps)) prog = buildFlow(ti.tier, prog?.flow === "bugfix" ? null : prog)
  }
  const i = prog.steps.findIndex((x) => x.id === id)
  if (i < 0) return
  const now = new Date().toISOString()
  const steps = prog.steps.map((x, k) => ok
    ? (k <= i && x.state !== "done" ? { id: x.id, name: x.name, state: "done", at: now } : x)
    : (k >= i && x.state === "done" ? { id: x.id, name: x.name, state: "todo" } : x))
  const next = withCurrent({ flow: prog.flow ?? (fl.bugfix ? "bugfix" : "feature"), tier: prog.tier ?? null, steps })
  const migrated = isProgressObj(meta.plus_flow)
  if (!migrated && JSON.stringify(next) === JSON.stringify(meta.plus_progress)) return
  meta.plus_progress = next
  if (migrated) delete meta.plus_flow
  tj.data.meta = meta
  writeFileSync(tj.path, JSON.stringify(tj.data, null, 2) + (tj.raw.endsWith("\n") ? "\n" : ""))
}
const FLOW_GATES = [["anchors", "1.2"], ["align", "1.1"], ["lint-plan", "1.6"], ["design-review", "1.7"], ["bug-plan", "1.6"], ["bug-verify", "2.4"], ["test-gate", "2.4"], ["ocr-gate", "2.5"]]
const FEATURE_ONLY_FLOW_CMDS = new Set(["align", "anchors", "lint-plan", "design-review"])
const BUGFIX_ONLY_FLOW_CMDS = new Set(["bug-plan", "bug-verify"])
/** After a gate command: record its result. A gate that was switched off or does not apply leaves the record alone. */
function recordFlow(cmd, taskDir, reps) {
  if (!taskDir) return
  if (taskFlow(taskDir).bugfix ? FEATURE_ONLY_FLOW_CMDS.has(cmd) : BUGFIX_ONLY_FLOW_CMDS.has(cmd)) return
  const skipped = (r) => r.notes.some((n) => /^skipped:/.test(n))
  // a gate in `warn` mode that WOULD have blocked has not passed (applyMode moved its errors into warnings)
  const passed = (r) => r.ok && !r.warnings.some((w) => /^\(gates\.\w+=warn, would block otherwise\)/.test(w))
  if (cmd === "pre-start") {
    for (const r of reps) { const g = FLOW_GATES.find(([p]) => r.title.startsWith(p)); if (g && !skipped(r) && !r.ok) { recordStep(taskDir, g[1], false); return } }
    if (reps.every((r) => r.ok)) recordStep(taskDir, "1.4", true)
    return
  }
  if (cmd === "test") {
    const active = reps.filter((r) => !skipped(r))
    if (active.length) recordStep(taskDir, "2.4", active.every(passed))
    return
  }
  const g = FLOW_GATES.find(([p]) => reps[0]?.title.startsWith(p))
  if (g && !skipped(reps[0])) recordStep(taskDir, g[1], reps.every(passed))
}

function writeTier(taskDir, tier, reason, suggested = null) {
  const tj = readTaskJson(taskDir)
  if (!tj) fail2(`task.json not found / not valid JSON in ${relative(ROOT, taskDir)}`)
  const meta = tj.data.meta && typeof tj.data.meta === "object" ? tj.data.meta : {}
  meta.plus_tier = tier
  if (reason) meta.plus_tier_reason = reason; else delete meta.plus_tier_reason
  if (suggested) { meta.plus_tier_suggested = suggested; meta.plus_tier_override = true } else { delete meta.plus_tier_suggested; delete meta.plus_tier_override }
  const prev = readProgress(meta)
  meta.plus_progress = buildFlow(tier, prev?.flow === "bugfix" ? null : prev)
  if (isProgressObj(meta.plus_flow)) delete meta.plus_flow
  tj.data.meta = meta
  writeFileSync(tj.path, JSON.stringify(tj.data, null, 2) + (tj.raw.endsWith("\n") ? "\n" : ""))
}

/** Record an observed tier suggestion when lint-plan or test detects a task exceeding its chosen tier (never downgrades). */
function recordTierSuggestion(taskDir, tier, suggested) {
  if (!taskDir || taskFlow(taskDir).bugfix || TIER_RANK[suggested] <= TIER_RANK[tier]) return
  const tj = readTaskJson(taskDir)
  if (!tj) return
  const meta = tj.data.meta && typeof tj.data.meta === "object" ? tj.data.meta : {}
  if (typeof meta.plus_tier !== "string" || !meta.plus_tier.trim()) return
  const cur = typeof meta.plus_tier_suggested === "string" ? meta.plus_tier_suggested.trim().toUpperCase() : ""
  if (cur && TIER_RANK[cur] >= TIER_RANK[suggested]) return
  meta.plus_tier_suggested = suggested
  meta.plus_tier_override = true
  tj.data.meta = meta
  writeFileSync(tj.path, JSON.stringify(tj.data, null, 2) + (tj.raw.endsWith("\n") ? "\n" : ""))
}

/** Concrete (non-interface) Service/Controller sources among `files`, with their Maven module. */
function svcCtlChanges(files, cfg) {
  const tg = cfg.testGate
  return files
    .filter((f) => matchAny(tg.include, f) && !matchAny(tg.exclude, f) && existsSync(resolve(ROOT, f)))
    .filter((f) => !(tg.skipInterfaces && isPureInterface(read(resolve(ROOT, f)) ?? "")))
}

function cmdTier(taskDir, value, opts, cfg) {
  if (taskFlow(taskDir).bugfix) {
    if (!value) { console.log("tier: (none — flow bugfix uses no S/M/L tier)"); return 0 }
    console.error("trellis-plus gate: task is in flow bugfix (no S/M/L tier). To use tiers, switch first: `node .trellis/plus/gate.mjs flow <task> feature`")
    return 1
  }
  const ti = taskTier(taskDir)
  if (!value) {
    console.log(ti.unset ? `tier: (not set)` : `tier: ${ti.tier}${ti.legacy ? " (legacy task: no meta.plus_tier)" : ""}${ti.reason ? ` — ${ti.reason}` : ""}`)
    return 0
  }
  const t = String(value).toUpperCase()
  if (!TIERS.includes(t)) fail2("tier must be S, M or L")
  const reason = typeof opts.reason === "string" ? opts.reason.trim() : ""
  if (t !== "L" && reason.length < 6) fail2(`tier ${t} needs --reason "<why this task is small>" (>= 6 chars): the human decision is the audit trail`)
  const changed = (() => { const r = git(["diff", "--name-only", "--diff-filter=ACMR", "--relative", "HEAD"]); const u = git(["ls-files", "--others", "--exclude-standard"]); return [...new Set([...(r.ok ? r.out.split("\n") : []), ...(u.ok ? u.out.split("\n") : [])].filter(Boolean))].map(toPosix) })()
  const sc = svcCtlChanges(changed, cfg)
  // The tier is the human's call and is kept. The cheap facts only produce a recommendation (stored next to it as audit trail).
  const suggested = suggestTier(sc, cfg)
  const below = TIER_RANK[suggested] > TIER_RANK[t]
  if (below) console.log(`  ! WARN  tier ${t} is below the suggested ${suggested}: ${sc.length} Service/Controller file(s) in ${new Set(sc.map(moduleOf)).size} module(s) changed (suggested: S none, M up to ${cfg.tiers.maxClassesM} files in 1 module, otherwise L). Your choice is kept: tier ${t}.`)
  writeTier(taskDir, t, reason, below ? suggested : null)
  console.log(`tier ${t} set for ${relative(ROOT, taskDir)}${reason ? ` — ${reason}` : ""}\n  ${t === "S" ? "S: prd.md only; the unit-test gate and the commit hook still apply to every changed Service/Controller." : t === "M" ? `M: prd.md + design.md + implement.md, no independent design review (L only); suggested size: up to ${cfg.tiers.maxClassesM} Service/Controller classes in one module.` : "L: full flow with independent design review."}`)
  return 0
}

/** Maven module of a project-relative file: directory of the nearest pom.xml above it ("" = the project root). */
function moduleOf(file) {
  let d = dirname(file)
  while (true) {
    if (existsSync(resolve(ROOT, d, "pom.xml"))) return d === "." ? "" : d
    if (d === "." || d === "" || d === "/") return ""
    d = dirname(d)
  }
}


// ───────────────────────── anchors ─────────────────────────

/** Verify every `path:line#Symbol` anchor in `text` against the working tree. Returns the number of NEW distinct anchors. */
function verifyAnchors(text, name, rep, pl, seen = new Set()) {
  let n = 0
  for (const m of text.matchAll(ANCHOR_RE)) {
    const [, file, l1, l2, sym] = m
    const key = `${file}:${l1}:${l2 ?? ""}#${sym}`
    if (seen.has(key)) continue
    seen.add(key)
    n++
    const cands = resolveFile(file)
    if (cands.length === 0) { rep.error(`${name}: anchor ${file}:${l1}#${sym} — file does not exist`); continue }
    const label = `${file}:${l1}${l2 ? "-" + l2 : ""}#${sym}`
    const problems = []
    let okAny = false
    for (const c of cands) {
      const lines = (read(resolve(ROOT, c)) ?? "").split("\n")
      const a = Number(l1), b = Number(l2 ?? l1)
      if (a < 1 || b > lines.length || a > b) { problems.push(`${c}: line out of range (file has ${lines.length} lines)`); continue }
      const w = pl.anchorSymbolWindow
      const slice = lines.slice(Math.max(0, a - 1 - w), Math.min(lines.length, b + w)).join("\n")
      const bare = sym.split(/[.<]/).filter(Boolean).pop()
      if (!slice.includes(bare)) { problems.push(`${c}: symbol "${bare}" not found within ±${w} lines`); continue }
      okAny = true
      break
    }
    if (!okAny) rep.error(`${name}: anchor ${label} — ${cands.length === 1 ? problems[0].replace(/^[^:]+: /, "") : `no candidate matches (${problems.slice(0, 3).join("; ")})`}`)
    else if (cands.length > 1) rep.warn(`${name}: anchor ${file} matches ${cands.length} files (${cands.slice(0, 3).join(", ")}${cands.length > 3 ? ", …" : ""}) — write a longer path to make it exact`)
  }
  return n
}

function anchorsGate(taskDir, cfg) {
  const rep = new Report(`anchors  ${relative(ROOT, taskDir)}`)
  const seen = new Set()
  let n = 0
  const files = taskFlow(taskDir).bugfix
    ? [["bugfix.md", "bugfix.md"]]
    : [["design.md", "design.md"], ["implement.md", "implement.md"], ["research/code-map.md", "research/code-map.md"]]
  for (const [name, f] of files) {
    const txt = read(join(taskDir, f))
    if (txt === null) { rep.note(`${name} not present — skipped`); continue }
    const clean = stripComments(txt)
    n += verifyAnchors(clean, name, rep, cfg.planning, seen)
    if (f.endsWith("code-map.md")) {
      clean.split("\n").forEach((line, i) => {
        if (/NOT-FOUND/.test(line) && !/`[^`]+`/.test(line)) rep.warn(`${name}:${i + 1} NOT-FOUND without the search command (write: NOT-FOUND: <what> — 搜索：\`git grep -n "…"\`)`)
      })
    }
  }
  rep.note(`${n} distinct anchor(s) verified`)
  return rep
}

// ───────────────────────── align (prd.md) ─────────────────────────

const NONE_RE = /^(无|无。|none\.?|—|-)$/i
const SKIP_CLARIFY_RE = /^\s*(?:[-*]\s*)?无[:：]\s*(\S.{5,})\s*$/m // 决策记录 may hold one line `无：<原因 >= 6 chars>` when the clarification was skipped

/** Items of a section: table rows (first cell) and list lines. */
function sectionItems(body) {
  const items = []
  for (const t of tablesOf(body)) for (const row of t) items.push({ head: String(Object.values(row)[0] ?? ""), text: Object.values(row).join(" | ") }) // every table counts: requirements may be grouped under ### headings, one table each
  for (const line of body.split("\n")) {
    const m = line.match(/^(\s*)(?:[-*]|\d+[.)])\s+(.*)$/)
    if (!m) continue
    // a nested line (acceptance criteria, notes under a requirement) is not an item of its own unless it carries an id (- R1.1 …)
    if (m[1].replace(/\t/g, "  ").length >= 2 && !R_HEAD_RE.test(m[2].replace(/[*_`]/g, "").trim())) continue
    items.push({ head: m[2], text: m[2] })
  }
  return items
}

/**
 * Four mechanical checks on prd.md (the human conversation itself cannot be verified; the decision log is the audit trail):
 *  1 "对齐状态：已对齐"  2 "待确认问题" is empty  3 "决策记录" has entries (M/L)  4 every requirement carries an id R<n>.
 */
function alignGate(taskDir, cfg, ti = taskTier(taskDir)) {
  const rep = new Report(`align  ${relative(ROOT, taskDir)}`)
  if (taskFlow(taskDir).bugfix) { rep.note("flow bugfix: this gate belongs to the feature flow — a bug fix is checked by `gate bug-plan` / `gate bug-verify`"); return rep }
  const soft = (m) => (ti.legacy ? rep.warn(`legacy task: ${m}`) : rep.error(m))
  const src = prdSource(taskDir)
  const raw = read(src.path)
  if (raw === null) { rep.error("prd.md missing"); return rep }
  if (needTier(rep, ti)) return rep
  if (src.inherited) rep.note(`prd.md is inherited from the parent task ${basename(src.owner)} (shared by all child tasks)`)
  const txt = stripComments(raw)
  placeholders("prd.md", txt, rep)
  if (bytesOf(raw) > cfg.limits.prd) rep.warn(`prd.md is ${bytesOf(raw)} bytes (> ${cfg.limits.prd}); consider splitting the task (every sub-agent dispatch injects it)`)

  const status = (txt.match(/^对齐状态[:：]\s*(已对齐|未对齐)\s*$/m) || [])[1]
  if (!status) soft('prd.md: missing the line "对齐状态：已对齐" (or "对齐状态：未对齐")')
  else if (status !== "已对齐") soft("prd.md: 对齐状态 is 未对齐 — finish the clarification, confirm the summary with the user, then set 对齐状态：已对齐")

  const secs = sectionsOf(txt)
  const open = findSection(secs, "待确认问题")
  if (!open) soft('prd.md: missing section "待确认问题" (write 无 when nothing is open)')
  else {
    const body = open.body.replace(/\s+/g, " ").trim()
    if (!NONE_RE.test(body)) soft(`prd.md: 待确认问题 is not empty (${Math.max(sectionItems(open.body).length, 1)} item(s)) — ask the user, move each answer to 决策记录, leave 无`)
  }

  const reqSec = findSection(secs, "需求")
  const reqIds = []
  let nGroups = 0
  if (!reqSec) soft('prd.md: missing section "需求" (a table or list; every requirement numbered R1, R2…)')
  else {
    for (const it of sectionItems(reqSec.body)) {
      const m = it.head.replace(/[*_`]/g, "").trim().match(R_HEAD_RE)
      if (!m) { soft(`prd.md 需求: item without a number R<n>: ${it.text.slice(0, 60)}`); continue }
      if (reqIds.includes(m[0])) soft(`prd.md 需求: duplicate ${m[0]}`)
      reqIds.push(m[0])
    }
    if (reqIds.length === 0) soft("prd.md 需求: no requirement R<n> found")
    // grouping by function: every `### <function>` heading carries its own requirement table (style finding: warning only)
    const groups = reqSec.body.split(/^###[ \t]+/m).slice(1).map((b) => ({ title: b.split("\n")[0].trim(), items: sectionItems(b.split("\n").slice(1).join("\n")) }))
    nGroups = groups.length
    if (reqIds.length && groups.length === 0) rep.warn('prd.md 需求: not grouped by function — put each function / requirement module under its own "### <name>" heading, with its requirements below it')
    for (const g of groups) if (!g.items.some((i) => R_HEAD_RE.test(i.head.replace(/[*_`]/g, "").trim()))) rep.warn(`prd.md 需求: group "${g.title}" has no requirement R<n>`)
  }

  const decSec = findSection(secs, "决策记录")
  const decs = decSec ? parseTable(decSec.body).filter((r) => /^D\d+$/.test(String(Object.values(r)[0] ?? "").trim())) : []
  if (ti.tier !== "S") {
    if (!decSec) soft('prd.md: missing section "决策记录" (M/L: one row per clarified conclusion: D<n> | 问题 | 结论 | 来源 | 影响)')
    else if (decs.length === 0) {
      const skip = stripComments(decSec.body).match(SKIP_CLARIFY_RE)
      if (skip) rep.note(`prd.md 决策记录: clarification skipped — ${skip[1].trim().slice(0, 60)}`)
      else soft("prd.md: 决策记录 has no D<n> row — M/L tasks record what was clarified with the user (or one line `无：<原因>` when the clarification was skipped, e.g. /grill-me is not installed)")
    }
  }
  for (const d of decs) {
    const id = Object.values(d)[0]
    if (!col(d, ["结论"]).trim() || !col(d, ["来源"]).trim()) rep.warn(`prd.md ${id}: needs both 结论 and 来源 (user + date, or file:line)`)
    for (const r of refs(col(d, ["影响"]), R_RE)) if (reqIds.length && !knownId(r, reqIds)) rep.warn(`prd.md ${id}: 影响 cites ${r}, which prd.md does not define`)
  }
  rep.note(`tier ${ti.tier ?? "?"}${ti.legacy ? " (legacy)" : ""}: ${reqIds.length} requirement(s), ${decs.length} decision(s), status ${status ?? "?"}, ${nGroups} function group(s)`)
  return rep
}

// ───────────────────────── lint-plan ─────────────────────────

function parseExemptions(body) {
  const m = new Map()
  for (const line of body.split("\n")) {
    const x = line.match(/^\s*(?:[-*]\s+)?`?([^\s`:：]+\.java)`?\s*[:：]\s*(.{8,})$/)
    if (x) m.set(x[1], x[2].trim())
  }
  return m
}

/** Number of references in an impact-table cell: "`git grep -n x` → 7". null = no number found. */
function hitCount(cell) {
  const m = cell.match(/(?:→|=>|->)\s*(\d+)|(?:命中|hits?)[:：]?\s*(\d+)/i) || cell.match(/^\s*(\d+)\s*(?:处|个|hits?)?\s*$/i)
  return m ? Number(m[1] ?? m[2]) : null
}

const DESIGN_ALWAYS = [["评审导读", "0 评审导读"], ["背景与目标", "1 背景与目标、非目标"], ["整体方案", "3 整体方案"], ["数据库变更", "4 数据库变更"], ["详细设计", "5 详细设计"], ["异常与边界", "6 异常与边界"], ["影响分析", "7 影响分析"], ["依赖", "9 依赖、风险、兼容与回滚"], ["覆盖矩阵", "10 覆盖矩阵与上线检查"], ["开放问题", "11 开放问题"]]
const DESIGN_L_ONLY = [["术语", "2 术语与约定"], ["非功能", "8 非功能"]]
const IMPL_REQUIRED = [["实施步骤", "1 实施步骤"], ["测试矩阵", "2 测试矩阵"], ["测试豁免", "3 测试豁免"]]
const TYPE_RE = { 正常: /正常|normal/i, 边界: /边界|boundary/i, 异常: /异常|错误|error|exception/i }

/**
 * Truth-type findings (anchors that do not exist, files that do not exist, a PRD requirement nobody covers, a Service without
 * normal/boundary/error tests, a size limit) are errors. Legacy (v1.x) tasks get the format findings as warnings only.
 */
function lintPlan(taskDir, cfg, ti = taskTier(taskDir), opts = {}) {
  const rep = new Report(`lint-plan  ${relative(ROOT, taskDir)}`)
  if (taskFlow(taskDir).bugfix) { rep.note("flow bugfix: this gate belongs to the feature flow — a bug fix is checked by `gate bug-plan` / `gate bug-verify`"); return rep }
  const soft = (m) => (ti.legacy ? rep.warn(`legacy task: ${m}`) : rep.error(m))
  const L = cfg.limits
  const prdRaw = readPrd(taskDir)
  const isChild = prdSource(taskDir).inherited
  if (!prdRaw) { rep.error("prd.md missing"); return rep }
  if (needTier(rep, ti)) return rep
  if (ti.tier === "S") { rep.note(`tier S${ti.reason ? ` (${ti.reason})` : ""}: only prd.md is required; design/implement are not checked`); return rep }

  const designRaw = read(join(taskDir, "design.md"))
  const implRaw = read(join(taskDir, "implement.md"))
  const kids = childrenOf(taskDir)
  if (kids.length && !designRaw && !implRaw) { // a parent task: the shared PRD lives here, design.md / implement.md live in the child tasks
    const reqIds = refs(findSection(sectionsOf(stripComments(prdRaw)), "需求")?.body ?? "", R_RE)
    rep.note(`parent task with ${kids.length} child task(s): design.md / implement.md are checked in the children (${kids.map((k) => basename(k)).join(", ")})`)
    familyCoverage(kids, reqIds, rep, "warn")
    return rep
  }
  if (!designRaw) rep.error("design.md missing (run `gate seed <task>`, then draft it — skill plus-draft)")
  if (!implRaw) rep.error("implement.md missing (run `gate seed <task>`, then draft it — skill plus-draft)")
  if (!designRaw || !implRaw) return rep
  const mapRaw = read(join(taskDir, "research", "code-map.md"))
  const prd = stripComments(prdRaw), design = stripComments(designRaw), impl = stripComments(implRaw), cmap = stripComments(mapRaw ?? "")

  // ── size hints (sub-agents get prd+design+implement injected on every dispatch): warnings only, research/code-map.md is not injected and has no limit ──
  const dLimit = ti.tier === "M" ? L.designM : L.designL
  const sizes = [["prd.md", bytesOf(prdRaw), L.prd], ["design.md", bytesOf(designRaw), dLimit], ["implement.md", bytesOf(implRaw), L.implement]]
  for (const [n, b, max] of sizes) if (b > max) rep.warn(`${n} is ${b} bytes (> ${max}); consider splitting the task into parent/child tasks or tightening the document`)
  const total = bytesOf(prdRaw) + bytesOf(designRaw) + bytesOf(implRaw)
  if (total > L.total) rep.warn(`prd+design+implement is ${total} bytes (> ${L.total}); every implement/check dispatch injects all three`)

  // ── truth: placeholders and anchors ──
  placeholders("design.md", design, rep)
  placeholders("implement.md", impl, rep)
  if (mapRaw !== null) placeholders("research/code-map.md", cmap, rep)
  const seen = new Set()
  let anchors = 0
  for (const [name, txt] of [["design.md", design], ["implement.md", impl], ["research/code-map.md", cmap]]) anchors += verifyAnchors(txt, name, rep, cfg.planning, seen)
  rep.note(`tier ${ti.tier}${ti.legacy ? " (legacy)" : ""}; ${anchors} distinct anchor(s) verified`)
  if (ti.tier === "L" && mapRaw === null) soft("research/code-map.md missing (L tier: the exploration result the design is grounded in)")

  // ── design.md structure ──
  const reqSec = findSection(sectionsOf(prd), "需求")
  const reqIds = refs(reqSec ? reqSec.body : prd, R_RE)
  if (!reqIds.length) rep.error("prd.md defines no requirement ids (R1, R2…): run `gate align`")
  const dSecs = sectionsOf(design)
  const need = ti.tier === "L" ? [...DESIGN_ALWAYS, ...DESIGN_L_ONLY] : DESIGN_ALWAYS
  for (const [key, label] of need) {
    const s = findSection(dSecs, key)
    if (!s) { soft(`design.md missing section "## ${label}"`); continue }
    if (s.body.replace(/\s+/g, " ").trim().length === 0) soft(`design.md section "${s.heading}" is empty (write 无 / 省略：<原因>)`)
  }
  const unknownR = (name, text) => { for (const r of refs(text, R_RE)) if (reqIds.length && !knownId(r, reqIds)) rep.error(`${name} cites ${r}, which prd.md does not define`) }
  const cov = findSection(dSecs, "覆盖矩阵")
  const covCited = cov ? expandIds(refs(cov.body, R_RE), reqIds) : new Set()
  if (cov) {
    unknownR("design.md 覆盖矩阵", cov.body)
    if (isChild) { // child task: it covers its own share of the shared PRD, the family is checked together
      if (!refs(cov.body, R_RE).length) soft("design.md 覆盖矩阵 cites no requirement R<n> (a child task lists the requirements of the shared prd.md it implements)")
      const par = parentOf(taskDir)
      if (par) familyCoverage(childrenOf(par), reqIds, rep, "warn")
    } else for (const q of leafIds(reqIds)) if (!covCited.has(q)) soft(`${q} is missing from design.md 覆盖矩阵`)
  }
  // 整体方案 holds only the chosen solution (summary + diagram): no alternatives table is required or checked
  const exc = findSection(dSecs, "异常与边界")
  if (exc) for (const r of parseTable(exc.body)) if (!col(r, ["对应测试", "测试"]).trim()) rep.warn(`design.md 异常与边界: scenario "${col(r, ["场景"])}" has no 对应测试`)

  // impact analysis: every symbol has a disposition; >= highRiskRefs references must be called out
  const imp = findSection(dSecs, "影响分析")
  if (imp) {
    const rows = parseTable(imp.body)
    if (rows.length === 0 && imp.body.replace(/\s+/g, " ").trim().length < 4) soft("design.md 影响分析 is empty: list the symbols with their reference counts, or write 无 and why")
    for (const r of rows) {
      const sym = col(r, ["符号"]) || "?"
      const disp = col(r, ["处置"])
      if (!disp.trim()) { rep.error(`design.md 影响分析: "${sym}" has no 处置`); continue }
      const hits = hitCount(col(r, ["引用"]))
      if (hits === null) rep.warn(`design.md 影响分析: "${sym}" — write the references as "命令 → 命中数"`)
      else if (hits >= cfg.planning.highRiskRefs && !/高风险|high[- ]?risk/i.test(Object.values(r).join(" "))) rep.error(`design.md 影响分析: "${sym}" has ${hits} references (>= ${cfg.planning.highRiskRefs}) — mark it 高风险 and state the compatibility / regression handling`)
    }
  }
  const open = findSection(dSecs, "开放问题")
  if (open) { const n = (open.body.match(/^\s*[-*]\s*\[ \]/gm) || []).length; if (n) rep.warn(`design.md 开放问题: ${n} unchecked item(s) — clear them or mark "带着风险推进" before the review`) }

  // ── implement.md ──
  const iSecs = sectionsOf(impl)
  for (const [key, label] of IMPL_REQUIRED) {
    const s = findSection(iSecs, key)
    if (!s) soft(`implement.md missing section "## ${label}"`)
    else if (s.body.replace(/\s+/g, " ").trim().length === 0) soft(`implement.md section "${s.heading}" is empty`)
  }
  const stepsSec = findSection(iSecs, "实施步骤")
  const blocks = stepsSec ? stepsSec.body.split(/^###\s+/m).slice(1) : []
  if (stepsSec && blocks.length === 0) soft("implement.md 实施步骤 has no `### 步骤 n：…` blocks")
  const exempt = parseExemptions(findSection(iSecs, "测试豁免")?.body ?? "")
  const tg = cfg.testGate
  const isSvcCtl = (f) => matchAny(tg.include, f) && !matchAny(tg.exclude, f)
  const needTest = new Map() // class -> file
  for (const b of blocks) {
    for (const m of b.matchAll(/`((?:[\w.\-]+\/)+[\w.\-]+\.[A-Za-z]{1,10}|[\w\-]+\.java)`/g)) {
      const written = m[1].replace(/^\.\//, "")
      const cands = resolveFile(written) // a short / partial path is fine: it is looked up in the repo
      const isNew = /新增|新建|\badd\b|\bnew\b|\bcreate\b/i.test(b)
      if (cands.length === 0 && !isNew) rep.error(`implement.md: \`${written}\` does not exist — fix the path, or write 新增 in the step if the file is new`)
      if (cands.length > 1) rep.warn(`implement.md: \`${written}\` matches ${cands.length} files (${cands.slice(0, 3).join(", ")}) — write a longer path to make it exact`)
      const f = cands[0] ?? written
      const abs = resolve(ROOT, f)
      if (!isSvcCtl(f) || exempt.has(f) || exempt.has(written)) continue
      if (existsSync(abs) && tg.skipInterfaces && isPureInterface(read(abs) ?? "")) continue
      needTest.set(basename(f, ".java"), f)
    }
  }
  for (const [f, why] of exempt) rep.warn(`EXEMPT ${f} — ${why} (needs human sign-off)`)
  if (ti.tier === "M") {
    const mods = new Set([...needTest.values()].map(moduleOf))
    if (needTest.size > cfg.tiers.maxClassesM || mods.size > 1) rep.warn(`tier M (your choice, kept) covers ${needTest.size} Service/Controller class(es) in ${mods.size} module(s); suggested size: up to ${cfg.tiers.maxClassesM} in one module`)
    if (opts.record !== false && !ti.inherited && (needTest.size > cfg.tiers.maxClassesM || mods.size > 1)) recordTierSuggestion(taskDir, "M", "L")
  }
  const matrix = findSection(iSecs, "测试矩阵")
  const mrows = matrix ? parseTable(matrix.body) : []
  if (matrix && needTest.size && mrows.length === 0) rep.error("implement.md 测试矩阵 has no table rows (对应R | 类 | 用例 | 类型 | 预期)")
  for (const r of mrows) {
    const rs = refs(col(r, ["对应r", "对应需求"]), R_RE)
    if (!rs.length) rep.warn(`implement.md 测试矩阵: row "${col(r, ["用例"])}" has no 对应R`)
    unknownR("implement.md 测试矩阵", col(r, ["对应r", "对应需求"]))
  }
  for (const [cls] of needTest) {
    const rows = mrows.filter((r) => col(r, ["类", "class"]).includes(cls))
    if (rows.length === 0) { rep.error(`implement.md 测试矩阵 has no cases for ${cls} (Service/Controller) — add normal/boundary/error rows or list it under 测试豁免`); continue }
    for (const [type, re] of Object.entries(TYPE_RE)) if (!rows.some((r) => re.test(col(r, ["类型", "type"])))) rep.error(`implement.md 测试矩阵: ${cls} has no ${type} case`)
  }
  const tested = expandIds(mrows.flatMap((r) => refs(col(r, ["对应r", "对应需求"]), R_RE)), reqIds)
  // a child task answers for the requirements its own 覆盖矩阵 lists; a single task for all leaf requirements
  const mine = isChild ? leafIds(reqIds).filter((q) => covCited.has(q)) : leafIds(reqIds)
  for (const q of mine) if (mrows.length && !tested.has(q)) rep.warn(`${q} has no row in implement.md 测试矩阵 (fine only if no code behaviour changes)`)
  rep.note(`${reqIds.length} requirement(s)${isChild ? ` (shared PRD; ${mine.length} in this child)` : ""}; ${needTest.size} Service/Controller class(es) need tests; ${mrows.length} test-matrix row(s)`)
  return rep
}

// ───────────────────────── matrix ─────────────────────────

/**
 * Family coverage: every leaf requirement of the shared prd.md should appear in the 覆盖矩阵 of at least one child task.
 * `level` "warn": siblings may not be drafted yet, so it never blocks.
 */
function familyCoverage(kids, reqIds, rep, level = "warn") {
  const cited = new Set()
  for (const k of kids) {
    const d = stripComments(read(join(k, "design.md")) ?? "")
    const cov = findSection(sectionsOf(d), "覆盖矩阵")
    if (cov) for (const x of expandIds(refs(cov.body, R_RE), reqIds)) cited.add(x)
  }
  const missing = leafIds(reqIds).filter((q) => !cited.has(q))
  if (missing.length) rep[level](`requirement(s) not yet in the 覆盖矩阵 of any child task (${kids.map((k) => basename(k)).join(", ")}): ${missing.join(", ")}`)
  return missing
}

/** Module = a `### x.y <name>` block of design.md 详细设计; it covers the requirements it cites. */
function designModules(design, reqIds) {
  const det = findSection(sectionsOf(design), "详细设计")
  const blocks = det ? det.body.split(/^###\s+/m).slice(1) : []
  return blocks.map((b) => ({ name: b.split("\n")[0].replace(/^[\d.]+\s*/, "").trim(), rs: expandIds(refs(b, R_RE), reqIds) }))
}

function cmdMatrix(taskDir, opts) {
  const prd = stripComments(readPrd(taskDir) ?? "")
  const reqSec = findSection(sectionsOf(prd), "需求")
  const reqIds = refs(reqSec ? reqSec.body : prd, R_RE)
  const kids = childrenOf(taskDir)
  // a parent task prints the whole family: the shared requirements against the modules / tests of all child tasks
  const parts = kids.length && !existsSync(join(taskDir, "design.md")) ? kids : [taskDir]
  const modules = [], testRows = []
  for (const d of parts) {
    const design = stripComments(read(join(d, "design.md")) ?? "")
    const impl = stripComments(read(join(d, "implement.md")) ?? "")
    const tag = parts.length > 1 ? `${basename(d).replace(/^\d+-\d+-/, "")}/` : ""
    for (const m of designModules(design, reqIds)) modules.push({ name: tag + m.name, rs: m.rs })
    const mat = findSection(sectionsOf(impl), "测试矩阵")
    for (const r of mat ? parseTable(mat.body) : []) testRows.push({ r, rs: expandIds(refs(col(r, ["对应r", "对应需求"]), R_RE), reqIds) })
  }
  const gaps = []
  const lines = ["| 需求 | 模块 | 测试 |", "| --- | --- | --- |"]
  for (const q of leafIds(reqIds)) {
    const mods = modules.filter((m) => m.rs.has(q)).map((m) => m.name)
    const tests = testRows.filter((t) => t.rs.has(q)).map((t) => `${col(t.r, ["类"])}#${col(t.r, ["用例"])}`)
    if (!mods.length) gaps.push(`${q}: not cited in any module of design.md 详细设计 (### x.y <module>)`)
    if (!tests.length) gaps.push(`${q}: no row in implement.md 测试矩阵`)
    lines.push(`| ${q} | ${mods.join("、") || "（无）"} | ${tests.join("、") || "（无）"} |`)
  }
  console.log(lines.join("\n"))
  for (const g of gaps) console.log(`  ! ${g}`)
  return opts.check && gaps.length ? 1 : 0
}


// ───────────────────────── design-review (L tier) ─────────────────────────

/** Contiguous markdown tables in `text`, each parsed with its own header row. */
function tablesOf(text) {
  const out = []
  let cur = []
  for (const line of text.split("\n")) {
    if (/^\s*\|/.test(line)) cur.push(line)
    else { if (cur.length) out.push(parseTable(cur.join("\n"))); cur = [] }
  }
  if (cur.length) out.push(parseTable(cur.join("\n")))
  return out
}

const RESOLUTION_RE = /^\s*[-*]\s*#(\d+)\s+(采纳|驳回)\s*[—–:：-]+\s*(.*)$/

function designReview(taskDir, cfg, ti = taskTier(taskDir)) {
  const rep = new Report(`design-review  ${relative(ROOT, taskDir)}`)
  if (taskFlow(taskDir).bugfix) { rep.note("flow bugfix: this gate belongs to the feature flow — a bug fix is checked by `gate bug-plan` / `gate bug-verify`"); return rep }
  if (needTier(rep, ti)) return rep
  if (ti.tier !== "L") { rep.note(`tier ${ti.tier}: independent design review is not required (L only) — skip step 1.7, do not dispatch plus-design-reviewer`); return rep }
  const rdir = join(taskDir, "reviews")
  const report = read(join(rdir, "design-review.md"))
  if (report === null) {
    const old = existsSync(rdir) && readdirSync(rdir).some((f) => /^design-r\d+-(accuracy|coverage|impact)\.md$/.test(f))
    if (ti.legacy && old) rep.note("legacy task: v1.x three-lens reports present — accepted without re-review")
    else rep.error("reviews/design-review.md missing — dispatch the plus-design-reviewer agent (step 1.7)")
    return rep
  }
  const head = report.split("\n").slice(0, 15).join("\n")
  const int = (re) => { const m = head.match(re); return m ? Number(m[1]) : null }
  const blockers = int(/^阻塞[:：]\s*(\d+)\s*$/m), confirm = int(/^需人工确认[:：]\s*(\d+)\s*$/m), round = int(/^轮次[:：]\s*(\d+)/m)
  if (blockers === null) rep.error('design-review.md: header line "阻塞：N" missing (first 15 lines)')
  if (confirm === null) rep.error('design-review.md: header line "需人工确认：M" missing (first 15 lines)')
  if (round !== null && round > cfg.review.maxRounds) rep.warn(`round ${round} exceeds review.maxRounds=${cfg.review.maxRounds}; stop and let the human decide`)
  for (const k of ["需求覆盖矩阵", "问题清单", "假设清单", "需人工确认", "已检查"]) if (!report.includes(k)) rep.warn(`design-review.md has no "${k}" part (the reviewer's output format)`)

  // the issue table: header must carry 严重程度; the number in the header must match the table
  const issues = tablesOf(report).filter((t) => t.length && Object.keys(t[0]).some((h) => h.includes("严重程度"))).flat()
  const blockRows = issues.filter((r) => col(r, ["严重程度"]).includes("阻塞"))
  const nums = blockRows.map((r) => Number(col(r, ["编号"])))
  if (blockers !== null && blockRows.length !== blockers) rep.error(`design-review.md header says 阻塞：${blockers} but the 问题清单 table has ${blockRows.length} blocker row(s) — fix the header or the table`)
  for (const r of blockRows) if (!col(r, ["证据"]).trim()) rep.warn(`blocker #${col(r, ["编号"])} has no evidence`)
  rep.note(`round ${round ?? "?"}: ${blockRows.length} blocker(s), ${issues.length - blockRows.length} suggestion(s), ${confirm ?? "?"} item(s) need a human`)
  if (confirm !== null && confirm >= 3) rep.note("3+ items need a human: consider /plus-grill-design to settle them")

  // every blocker needs a written reaction: 采纳 (what changed) or 驳回 (with evidence)
  const resText = read(join(rdir, "design-review-resolution.md"))
  const reacted = new Map()
  if (resText) {
    for (const line of resText.split("\n")) {
      const m = line.match(RESOLUTION_RE)
      if (!m) continue
      if (reacted.has(Number(m[1]))) rep.warn(`design-review-resolution.md: #${m[1]} answered twice (the last one counts)`)
      reacted.set(Number(m[1]), { kind: m[2], text: m[3].trim() })
    }
  }
  if (blockRows.length && !resText) rep.error("reviews/design-review-resolution.md missing — answer every blocker: `- #<编号> 采纳 — <改了什么>` or `- #<编号> 驳回 — <证据：文件:行 或 prd.md 原文>`")
  for (const n of nums) {
    const r = reacted.get(n)
    if (!resText) break
    if (!r) { rep.error(`blocker #${n} has no entry in design-review-resolution.md`); continue }
    if (r.kind === "采纳" && r.text.length < 4) rep.error(`#${n} 采纳: say what changed (section / sentence)`)
    if (r.kind === "驳回" && !(hasCodeEvidence(r.text) || /prd\.md|需求原文/.test(r.text))) rep.error(`#${n} 驳回 needs evidence: an existing \`path:line\` that disproves it, or a quote location in prd.md`)
  }
  for (const n of reacted.keys()) if (resText && !nums.includes(n) && issues.length && !issues.some((r) => Number(col(r, ["编号"])) === n)) rep.warn(`design-review-resolution.md answers #${n}, which is not in the report`)

  // documents edited after the review are expected (that is the fix); say so, do not force a re-review
  const ref = existsSync(join(rdir, "design-review-resolution.md")) ? join(rdir, "design-review-resolution.md") : join(rdir, "design-review.md")
  const refTime = statSync(ref).mtimeMs
  const later = [prdSource(taskDir).path, join(taskDir, "design.md"), join(taskDir, "implement.md")].filter((f) => existsSync(f) && statSync(f).mtimeMs > refTime + 1000).map((f) => basename(f))
  if (later.length) rep.warn(`${later.join(", ")} changed after the review was written — fine for blocker fixes${(round ?? 1) < cfg.review.maxRounds ? `; if the change is substantive run round ${(round ?? 1) + 1}` : "; review the changes with the user"}`)
  return rep
}

// ───────────────────────── pre-start ─────────────────────────

function manifestsCheck(taskDir) {
  const man = new Report("manifests")
  for (const kind of ["implement", "check"]) {
    const p = join(taskDir, `${kind}.jsonl`)
    if (!existsSync(p)) continue
    const real = readJsonl(p).filter((e) => !String(e.reason || "").startsWith("[plus]"))
    if (real.length === 0) man.error(`${kind}.jsonl has no project spec/research entries besides the [plus] guides (step 1.3)`)
  }
  return man
}

function preStart(taskDir, cfg) {
  if (taskFlow(taskDir).bugfix) return [runGate("bugfix", cfg, "bug-plan", () => bugfixPlan(taskDir, cfg)), runGate("manifests", cfg, "manifests", () => manifestsCheck(taskDir))]
  const ti = taskTier(taskDir)
  const tr = new Report(`tier  ${relative(ROOT, taskDir)}`)
  if (needTier(tr, ti)) return [tr]
  const reps = [runGate("align", cfg, "align", () => alignGate(taskDir, cfg, ti))]
  if (ti.tier !== "S") reps.push(runGate("lintPlan", cfg, "lint-plan", () => lintPlan(taskDir, cfg, ti)))
  if (ti.tier === "L") reps.push(runGate("designReview", cfg, "design-review", () => designReview(taskDir, cfg, ti)))
  reps.push(runGate("manifests", cfg, "manifests", () => manifestsCheck(taskDir)))
  return reps
}

// ───────────────────────── seed ─────────────────────────

const PRD_SKELETON_RE = /##\s+Requirements\s+-\s+TBD/

function cmdSeed(taskDir, cfg, opts = {}) {
  if (taskFlow(taskDir).bugfix) return seedBugfix(taskDir)
  const ti = taskTier(taskDir)
  const rep = new Report("seed")
  if (ti.unset) { rep.error("set the tier first (a human decides): node .trellis/plus/gate.mjs tier <task> S|M|L [--reason \"…\"]"); rep.print(); return 1 }
  const tplDir = join(PLUS_DIR, "templates")
  const put = (src, dstRel) => {
    const dst = join(taskDir, dstRel)
    mkdirSync(dirname(dst), { recursive: true })
    if (existsSync(dst)) { rep.note(`${dstRel} exists — kept`); return }
    copyFileSync(join(tplDir, src), dst)
    rep.note(`created ${relative(ROOT, dst)}`)
  }
  // `task.py create` writes a prd.md skeleton ("Requirements - TBD"); an untouched one is replaced by the v2 structure.
  const prdPath = join(taskDir, "prd.md")
  const cur = read(prdPath)
  const shared = prdSource(taskDir)
  if (shared.inherited) {
    // child task: requirements / decisions / alignment live in the parent's prd.md; this prd.md is only a pointer
    if (cur === null || (PRD_SKELETON_RE.test(cur) && cur.length < 800)) {
      writeFileSync(prdPath, `# 子任务：沿用父任务 PRD\n\n本任务不单独写 PRD。需求、决策记录和对齐状态以父任务的 prd.md 为准：\`${relative(ROOT, shared.path).replace(/\\/g, "/")}\`（实现与检查子 agent 通过 implement.jsonl / check.jsonl 读取它）。\n\n## 本子任务负责的需求\n\n- 在 design.md 的“覆盖矩阵”里列出本任务实现的 R 编号；其余编号由其他子任务负责。\n`)
      rep.note("prd.md is a pointer to the parent's shared PRD")
    } else rep.note("prd.md exists — kept")
  } else if (cur !== null && PRD_SKELETON_RE.test(cur) && !/^对齐状态[:：]/m.test(cur) && cur.length < 800) {
    copyFileSync(join(tplDir, "prd.md"), prdPath)
    rep.note("replaced the untouched Trellis prd.md skeleton with the plus structure (需求 R<n>, 决策记录, 对齐状态)")
  } else {
    if (cur !== null && !/^对齐状态[:：]/m.test(cur)) rep.warn("prd.md exists without the plus structure — add 对齐状态 / 需求(R<n>) / 决策记录 / 待确认问题 (see .trellis/plus/templates/prd.md)")
    put("prd.md", "prd.md")
  }
  // --prd-only: the parent task of a full-stack requirement holds the shared prd.md; design.md / implement.md belong to the children
  const prdOnly = !!opts["prd-only"] || childrenOf(taskDir).length > 0
  if (ti.tier !== "S" && !prdOnly) { put("design.md", "design.md"); put("implement.md", "implement.md") }
  if (ti.tier === "L" && !prdOnly) { put("code-map.md", "research/code-map.md"); mkdirSync(join(taskDir, "reviews"), { recursive: true }) }
  if (ti.tier !== "S" && shared.inherited) { // the sub-agents of a child read the parent's prd.md through the manifests
    const ent = [relative(ROOT, shared.path).replace(/\\/g, "/"), "[plus] shared PRD of the parent task (requirements R<n>, decisions)"]
    for (const kind of ["implement", "check"]) {
      const jp = join(taskDir, `${kind}.jsonl`)
      if (!existsSync(jp) || readJsonl(jp).some((e) => e.file === ent[0])) continue
      appendFileSync(jp, (read(jp)?.endsWith("\n") || !read(jp) ? "" : "\n") + JSON.stringify({ file: ent[0], reason: ent[1] }) + "\n")
      rep.note(`${kind}.jsonl += ${ent[0]}`)
    }
  }
  if (ti.tier !== "S" && !prdOnly) {
    const guide = [".trellis/spec/guides/plus-testing-guide.md", "[plus] unit-test rules for Java 8 + JUnit5 + Mockito"]
    for (const kind of ["implement", "check"]) {
      const p = join(taskDir, `${kind}.jsonl`)
      if (!existsSync(p)) continue
      if (readJsonl(p).some((e) => e.file === guide[0])) continue
      appendFileSync(p, (read(p)?.endsWith("\n") || !read(p) ? "" : "\n") + JSON.stringify({ file: guide[0], reason: guide[1] }) + "\n")
      rep.note(`${kind}.jsonl += ${guide[0]}`)
    }
  }
  rep.note(ti.tier === "S" ? "Next: fill prd.md → `gate align` → step 1.3 / start" : ti.tier === "M" ? "Next: /grill-me with the user → decisions into prd.md → `gate align`; then draft (skill plus-draft) → `gate lint-plan`" : "Next: code map (trellis-research) → /grill-me → `gate align`; new session: draft (skill plus-draft) → `gate lint-plan` → design review")
  rep.print()
  return 0
}

// ───────────────────────── bugfix flow ─────────────────────────
// A defect fix is a task of its own kind (task.json meta.plus_flow = "bugfix"), orthogonal to the S/M/L tier: no prd.md, no align, no design.md /
// implement.md / code-map / design review. ONE document, bugfix.md (symptom, root cause with real anchors, the fix plan, the files the fix may
// touch, the regression tests), is checked by `bug-plan` before `task.py start` and by `bug-verify` (scope, regression test in the diff, risk
// signals) in step 2.4 and in the pre-commit hook. test / ocr / hook stay as they are.

const BUGFIX_SECTIONS = [["现象与复现", "1 现象与复现"], ["根因", "2 根因"], ["修复方案", "3 修复方案"], ["允许改动文件", "4 允许改动文件"], ["回归测试", "5 回归测试"], ["影响面", "6 影响面"], ["高风险处置", "7 高风险处置"]]
const SCOPE_MODES = ["confirm", "error", "off"]
const REG_RE = /^([A-Za-z0-9_$.]+)#([A-Za-z0-9_$]+)/
const BEFORE_PENDING_RE = /^(?:待先红验证|待验证|pending)$/i
const USER_CONFIRM_RE = /用户确认|user confirmed|confirmed by/i
const RISKY_RE = /@Transactional|\bsynchronized\b|\bReentrantLock\b|\b[Ll]ock\(|@Async|@Version\b|@Cacheable|@CacheEvict|@PreAuthorize/g
const isTestPath = (f) => /(^|\/)src\/test\//.test(f)
const isBuildFile = (f) => /(^|\/)(pom\.xml|build\.gradle(?:\.kts)?)$/.test(f)
const isSqlOrMigration = (f) => /\.sql$/i.test(f) || /(^|\/)(db\/migration|migrations?|flyway|liquibase)\//i.test(f)
const isCodePath = (f) => /\.(java|kt|groovy)$/.test(f)

/** High-risk handling in bugfix.md 7 高风险处置: non-empty substantive text (>= 10 chars, not 无/none), optionally with user confirmation. */
function highRiskState(secs) {
  const hr = (findSection(secs, "高风险处置")?.body ?? "").replace(/\s+/g, " ").trim()
  const ok = hr.replace(/\s+/g, "").length >= 10 && !/^(无|none)(?:[:：。.]|$)/i.test(hr)
  return { ok, confirmed: ok && USER_CONFIRM_RE.test(hr) }
}

/** Check scale & high-risk signals (pom/SQL, >maxClassesM Service/Controller, or >1 Maven module) for both bug-plan and bug-verify. */
function checkBugfixScaleAndRisk(files, secs, cfg, rep, phase) {
  const tg = cfg.testGate
  const sc = files.filter((f) => {
    if (!matchAny(tg.include, f) || matchAny(tg.exclude, f)) return false
    const abs = resolve(ROOT, f)
    if (existsSync(abs) && tg.skipInterfaces && isPureInterface(read(abs) ?? "")) return false
    return true
  })
  const nonTestCode = files.filter((f) => isCodePath(f) && !isTestPath(f))
  const mods = new Set((nonTestCode.length ? nonTestCode : sc).map(moduleOf))
  const limit = cfg.tiers.maxClassesM
  const hr = highRiskState(secs)
  if (mods.size > 1 || sc.length > limit) {
    if (hr.confirmed) rep.note(`${phase}: high-risk bugfix escalated (${sc.length} Service/Controller file(s) in ${mods.size} module(s)) — confirmed in bugfix.md 7 高风险处置`)
    else rep.error(`not a minimal fix: ${sc.length} Service/Controller file(s) in ${mods.size} module(s) (a bug fix: at most ${limit}, one module). Split the task, or treat it as a feature: \`gate flow <task> feature\` then \`gate tier <task> L\`; if this is truly one complex defect, ask the user and record rollback/impact + \`用户确认：<姓名/日期>\` in bugfix.md 7 高风险处置`)
  }
  const sig = []
  if (files.some(isBuildFile)) sig.push("build file (pom.xml / build.gradle)")
  if (files.some(isSqlOrMigration)) sig.push("database script / migration")
  if (sig.length && !hr.ok) {
    rep.error(`high-risk change (${sig.join("; ")}) but bugfix.md 7 高风险处置 is empty or 无 — write the rollback and compatibility handling, and tell the user`)
  }
}

/** Flow of a task: "bugfix" (meta.plus_flow) or "feature" (default, the S/M/L flow). */
function taskFlow(taskDir) {
  const m = readTaskJson(taskDir)?.data?.meta
  const bugfix = m?.plus_flow === "bugfix"
  const src = bugfix && typeof m.plus_bug_source === "string" ? m.plus_bug_source.trim() : ""
  return { bugfix, flow: bugfix ? "bugfix" : "feature", source: src || null }
}

/** gate flow <task> [bugfix|feature] [--from <source task>] — show / set the flow (stored in task.json meta, next to plus_tier). */
function cmdFlow(taskDir, value, opts) {
  const cur = taskFlow(taskDir)
  if (!value) { console.log(`flow: ${cur.flow}${cur.source ? ` (from ${cur.source})` : ""}`); return 0 }
  const v = String(value).toLowerCase()
  if (v !== "bugfix" && v !== "feature") fail2("flow must be bugfix or feature")
  const tj = readTaskJson(taskDir)
  if (!tj) fail2(`task.json not found / not valid JSON in ${relative(ROOT, taskDir)}`)
  const meta = tj.data.meta && typeof tj.data.meta === "object" ? tj.data.meta : {}
  let src = null
  if (v === "bugfix") {
    if (opts.from === true) fail2("--from needs the task the defect came from (e.g. --from 10-09-order-feature)")
    if (opts.from !== undefined) {
      const sd = taskDirByName(opts.from)
      if (!sd) fail2(`--from: task not found: ${opts.from}`)
      if (resolve(sd) === resolve(taskDir)) fail2("--from cannot be the task itself")
      src = basename(sd)
    }
    meta.plus_flow = "bugfix"
    delete meta.plus_tier
    delete meta.plus_tier_reason
    delete meta.plus_tier_suggested
    delete meta.plus_tier_override
    if (src) meta.plus_bug_source = src; else delete meta.plus_bug_source
    meta.plus_progress = buildBugfixFlow(meta.plus_progress?.flow === "bugfix" ? meta.plus_progress : null)
  } else { delete meta.plus_flow; delete meta.plus_bug_source; if (meta.plus_progress?.flow === "bugfix") delete meta.plus_progress }
  tj.data.meta = meta
  writeFileSync(tj.path, JSON.stringify(tj.data, null, 2) + (tj.raw.endsWith("\n") ? "\n" : ""))
  console.log(v === "bugfix"
    ? `flow bugfix set for ${relative(ROOT, taskDir)}${src ? ` (from ${src})` : ""}\n  No tier, no prd.md, no align. Next: \`gate seed <task>\` creates bugfix.md (skill plus-bugfix) → fill it → \`gate bug-plan\` → \`task.py start\`.`
    : `flow feature set for ${relative(ROOT, taskDir)} — the S/M/L tier flow applies again (\`gate tier <task> S|M|L\`).`)
  return 0
}

/** Test files (src/test) of a test class name, looked up in the repo. */
const testFilesOf = (cls) => resolveFile(`${cls}.java`).filter(isTestPath)

/** bugfix.md 4 允许改动文件: [{ written, cands, isNew }] */
function bugfixAllowed(secs) {
  const sec = findSection(secs, "允许改动文件")
  return (sec ? parseTable(sec.body) : []).map((r) => {
    const written = col(r, ["文件", "file"]).replace(/\\/g, "/").replace(/^\.\//, "").trim()
    return { written, cands: written ? resolveFile(written) : [], isNew: /新增|新建|\bnew\b/i.test(Object.values(r).join(" ")) }
  }).filter((a) => a.written)
}

/** bugfix.md 5 回归测试: [{ raw, cls, method, before }] */
function bugfixRegression(secs) {
  const sec = findSection(secs, "回归测试")
  return (sec ? parseTable(sec.body) : []).map((r) => {
    const raw = col(r, ["测试类", "测试"]).trim()
    const m = raw.match(REG_RE)
    return { raw, cls: m ? m[1].split(".").pop() : null, method: m ? m[2] : null, before: col(r, ["修复前"]) }
  })
}

/** bugfix.md 8 范围确认: lines `- <path> — <reason>（用户确认：<who/when>）` — the record that the user approved a change outside the file list. */
function confirmedScope(secs) {
  const s = findSection(secs, "范围确认")
  const out = []
  for (const line of (s ? s.body : "").split("\n")) {
    const m = line.match(/^\s*[-*]\s*`?([^\s`]+?)`?\s+[—–-]\s+(.+)$/)
    if (m && USER_CONFIRM_RE.test(m[2])) out.push({ path: m[1].replace(/\\/g, "/").replace(/^\.\//, ""), text: m[2].trim() })
  }
  return out
}

/** Added / removed lines of one file (working tree vs base, or the index when staged); an untracked new file counts as all added. */
function fileDiff(file, base, staged) {
  const d = git(["diff", "-U0", "--relative", ...(staged ? ["--cached"] : [base]), "--", file])
  const added = [], removed = []
  for (const l of (d.ok ? d.out : "").split("\n")) {
    if (/^(\+\+\+|---) (?:[ab]\/|\/dev\/null)/.test(l)) continue
    if (l.startsWith("+")) added.push(l.slice(1)); else if (l.startsWith("-")) removed.push(l.slice(1))
  }
  if (!staged && added.length === 0 && removed.length === 0) {
    const u = git(["ls-files", "--others", "--exclude-standard", "--", file])
    if (u.ok && u.out.split("\n").includes(file)) added.push(...(read(resolve(ROOT, file)) ?? "").split("\n"))
  }
  return { added: added.join("\n"), removed: removed.join("\n"), n: added.length + removed.length }
}

/** bug-plan: bugfix.md is complete and true BEFORE the fix starts (sections, real anchors, a clear fix plan, existing files, regression tests, scale/risk pre-check). */
function bugfixPlan(taskDir, cfg) {
  const rep = new Report(`bug-plan ${relative(ROOT, taskDir)}`)
  const fl = taskFlow(taskDir)
  if (!fl.bugfix) { rep.error("task is not a bugfix-flow task — run `node .trellis/plus/gate.mjs flow <task> bugfix --from <source task>` first"); return rep }
  const raw = read(join(taskDir, "bugfix.md"))
  if (raw === null) { rep.error("bugfix.md missing — run `gate seed <task>`, then fill it (skill plus-bugfix)"); return rep }
  const txt = stripComments(raw)
  placeholders("bugfix.md", txt, rep)
  const secs = sectionsOf(txt)
  for (const [key, label] of BUGFIX_SECTIONS) {
    const s = findSection(secs, key)
    if (!s) rep.error(`bugfix.md missing section "## ${label}"`)
    else if (s.body.replace(/\s+/g, "").length === 0) rep.error(`bugfix.md section "${s.heading}" is empty${key === "影响面" || key === "高风险处置" ? " (write 无：<原因>)" : ""}`)
  }
  const nonEmpty = (key) => { const s = findSection(secs, key); return s && s.body.replace(/\s+/g, "").length > 0 ? s : null }
  const sym = nonEmpty("现象与复现")
  if (sym) {
    const rows = parseTable(sym.body)
    if (rows.length === 0) rep.error("bugfix.md 现象与复现: needs a table row (前置条件/输入 | 期望 | 实际)")
    for (const r of rows) if (Object.values(r).some((v) => !String(v).trim())) rep.error("bugfix.md 现象与复现: every row needs 前置条件/输入, 期望 and 实际")
  }
  const rc = nonEmpty("根因")
  if (rc) {
    const seen = new Set()
    if (verifyAnchors(rc.body, "bugfix.md 根因", rep, cfg.planning, seen) === 0) rep.error("bugfix.md 根因: cite the root cause as a code anchor `文件:行#符号` (e.g. `OrderService.java:42#create`) — a description alone is not enough")
  }
  const fp = nonEmpty("修复方案")
  if (fp) {
    verifyAnchors(fp.body, "bugfix.md 修复方案", rep, cfg.planning, new Set())
    if (fp.body.replace(/\s+/g, "").length < 40) rep.error("bugfix.md 修复方案 is too short (< 40 chars): say which class / method changes, to what logic, why that removes the root cause, and what stays unchanged")
  }
  const al = bugfixAllowed(secs)
  if (nonEmpty("允许改动文件")) {
    if (al.length === 0) rep.error("bugfix.md 允许改动文件: needs a table (文件 | 改什么), one row per file the fix changes — the scope check reads it")
    for (const a of al) {
      if (a.cands.length === 0 && !a.isNew) rep.error(`bugfix.md 允许改动文件: \`${a.written}\` does not exist — fix the path, or write 新增 in its row if the file is new`)
      if (a.cands.length > 1) rep.warn(`bugfix.md 允许改动文件: \`${a.written}\` matches ${a.cands.length} files (${a.cands.slice(0, 3).join(", ")}) — write a longer path to make it exact`)
    }
    const plannedFiles = al.map((a) => a.cands[0] ?? a.written)
    checkBugfixScaleAndRisk(plannedFiles, secs, cfg, rep, "bug-plan")
  }
  const rg = bugfixRegression(secs)
  if (nonEmpty("回归测试")) {
    if (rg.length === 0) rep.error("bugfix.md 回归测试: needs a table row per test (测试类#方法 | 修复前（失败命令与摘要）) — a bug fix adds or changes a unit test")
    for (const g of rg) {
      if (!g.cls) { rep.error(`bugfix.md 回归测试: "${g.raw.slice(0, 40)}" is not written as 测试类#方法`); continue }
      const listed = al.some((a) => basename(a.written, ".java") === g.cls)
      if (testFilesOf(g.cls).length === 0 && !listed) rep.error(`bugfix.md 回归测试: test class ${g.cls} not found under src/test — list it as 新增 in 允许改动文件, or fix the name`)
      const b = g.before.trim()
      if (!BEFORE_PENDING_RE.test(b) && b.replace(/\s+/g, "").length < 6) rep.error(`bugfix.md 回归测试: ${g.cls}#${g.method} needs either "待先红验证" (fill the real failing command + line in Phase 2) or the before-fix result (>= 6 chars)`)
    }
  }
  const im = nonEmpty("影响面")
  if (im) for (const r of parseTable(im.body)) {
    const name = col(r, ["符号"]) || "?"
    if (!col(r, ["处置"]).trim()) { rep.error(`bugfix.md 影响面: "${name}" has no 处置`); continue }
    const n = hitCount(col(r, ["引用"]))
    if (n !== null && n >= cfg.planning.highRiskRefs && !/高风险|high[- ]?risk/i.test(Object.values(r).join(" "))) rep.error(`bugfix.md 影响面: "${name}" has ${n} references (>= ${cfg.planning.highRiskRefs}) — mark it 高风险 and say how the callers stay compatible`)
  }
  if (fl.source && !taskDirByName(fl.source)) rep.warn(`source task ${fl.source} (meta.plus_bug_source) is not under .trellis/tasks`)
  rep.note(`flow bugfix${fl.source ? ` (from ${fl.source})` : ""}; ${al.length} allowed file(s), ${rg.length} regression test(s)`)
  return rep
}

/**
 * bug-verify: the diff against bugfix.md. Returns the report and the regression test classes per Maven module (so `test --run` runs them even
 * when the fix is not in a Service/Controller). opts: { base, staged } like the test gate.
 *  - scope: bugfix.scopeLock "confirm" (default) blocks unconfirmed files outside 允许改动文件 until the user confirms in 8 范围确认 or adds to 4; "error" is strict (section 4 only); "off" skips
 *  - every regression test of bugfix.md is in the diff, its method was added/changed, and its 修复前 column has real before-fix evidence (not 待先红验证)
 *  - scale & high-risk: > maxClassesM Service/Controller or > 1 Maven module requires splitting / feature+L OR confirmed 7 高风险处置; pom / SQL changes need 7 高风险处置
 */
function bugfixVerify(taskDir, cfg, opts = {}) {
  const rep = new Report(`bug-verify ${relative(ROOT, taskDir)} (scope, regression tests, risk signals)`)
  const groups = new Map()
  if (!taskFlow(taskDir).bugfix) { rep.error("task is not a bugfix-flow task — `node .trellis/plus/gate.mjs flow <task> bugfix`"); return { rep, groups } }
  const raw = read(join(taskDir, "bugfix.md"))
  if (raw === null) { rep.error("bugfix.md missing — run `gate seed <task>`, then fill it (skill plus-bugfix)"); return { rep, groups } }
  const secs = sectionsOf(stripComments(raw))
  const staged = !!opts.staged
  const base = typeof opts.base === "string" && opts.base ? opts.base : "HEAD"
  const changed = changedFiles(base, staged).filter((f) => !/^\.(trellis|opencode|codex|omp|pi|agents)\//.test(f) && !/(^|\/)target\//.test(f))
  const changedSet = new Set(changed)
  const mode = cfg.bugfix.scopeLock
  rep.note(staged ? `staged: ${changed.length} file(s)` : `base=${base}, ${changed.length} changed file(s)`)

  // 1 scope: the files the fix changes are the files bugfix.md announces (tests are free); anything else blocks until the user confirms
  const al = bugfixAllowed(secs)
  const acks = confirmedScope(secs)
  const listed = (f) => al.some((a) => a.cands.includes(f) || f === a.written || f.endsWith("/" + a.written))
  const acked = (f) => acks.some((c) => f === c.path || f.endsWith("/" + c.path))
  const outside = changed.filter((f) => !isTestPath(f) && !listed(f))
  if (mode !== "off") {
    if (mode === "error") {
      if (outside.length) rep.error(`scope: ${outside.length} changed file(s) are not in bugfix.md 4 允许改动文件 (strict scopeLock=error): ${outside.slice(0, 5).join(", ")}${outside.length > 5 ? ", …" : ""}\n      Add the file to bugfix.md 4 允许改动文件 (after user approval) or revert it.`)
    } else {
      for (const f of outside.filter(acked)) rep.note(`scope: ${f} is outside 允许改动文件 — confirmed by the user (bugfix.md 8 范围确认)`)
      const open = outside.filter((f) => !acked(f))
      if (open.length) rep.error(`scope: ${open.length} changed file(s) are not in bugfix.md 4 允许改动文件: ${open.slice(0, 5).join(", ")}${open.length > 5 ? ", …" : ""}\n      STOP and ask the user whether they belong to this fix. Yes → list the file in 4 (it is part of the fix) or record it in 8 范围确认 as "- <path> — <原因>（用户确认：<姓名/日期>）"; no → revert it.`)
    }
  }

  // 2 the regression tests: a bug fix always adds or changes a unit test, its method is in this diff, and before-fix failure was recorded
  const tg = cfg.testGate
  const annRe = new RegExp(tg.testAnnotationPattern)
  const rg = bugfixRegression(secs)
  if (rg.length === 0) rep.error("bugfix.md 回归测试 lists no test — a bug fix adds or changes a unit test (测试类#方法)")
  for (const g of rg) {
    if (!g.cls) { rep.error(`bugfix.md 回归测试: "${g.raw.slice(0, 40)}" is not written as 测试类#方法`); continue }
    const b = g.before.trim()
    if (BEFORE_PENDING_RE.test(b) || b.replace(/\s+/g, "").length < 6) rep.error(`regression test ${g.cls}#${g.method}: bugfix.md 5 回归测试 still lacks the before-fix failure evidence (run the test before the fix and record "命令 → 失败行", >= 6 chars)`)
    const cands = testFilesOf(g.cls)
    if (cands.length === 0) { rep.error(`regression test class ${g.cls} not found under src/test`); continue }
    const t = cands.find((c) => changedSet.has(c))
    if (!t) { rep.error(`regression test ${g.cls}#${g.method}: ${cands[0]} was not added/modified in this change — a bug fix needs a new or changed unit test`); continue }
    if (!new RegExp(`\\b${g.method.replace(/\$/g, "\\$")}\\b`).test(fileDiff(t, base, staged).added) && !changedMethodNames(t, base, staged).has(g.method)) { rep.error(`regression test ${g.cls}#${g.method}: the method is not in the diff of ${t} — add or change it in this fix`); continue }
    if (tg.requireTestAnnotation && !annRe.test(read(resolve(ROOT, t)) ?? "")) { rep.error(`${t} contains no JUnit test method (${tg.testAnnotationPattern})`); continue }
    rep.note(`ok  ${g.cls}#${g.method}  ←  ${t}`)
    const mod = moduleOf(t)
    if (!groups.has(mod)) groups.set(mod, new Set())
    groups.get(mod).add(g.cls)
  }

  // 3 size and risk of the change (objective signals from the diff, not from what the document says)
  checkBugfixScaleAndRisk(changed, secs, cfg, rep, "bug-verify")
  let lines = 0
  const sensitive = new Set()
  for (const f of changed) {
    const d = fileDiff(f, base, staged)
    lines += d.n
    if (isCodePath(f) && !isTestPath(f)) for (const m of `${d.added}\n${d.removed}`.matchAll(RISKY_RE)) sensitive.add(`${m[0].replace(/\($/, "")} (${basename(f)})`)
  }
  if (sensitive.size) rep.warn(`risk signal: the diff touches transaction / concurrency / cache / security code: ${[...sensitive].slice(0, 5).join(", ")}${sensitive.size > 5 ? ", …" : ""} — confirm with the user that boundaries and error handling are unchanged`)
  const srcFiles = changed.filter((f) => !isTestPath(f)).length
  if (srcFiles > cfg.bugfix.warnFiles || lines > cfg.bugfix.warnLines) rep.warn(`the change is larger than a minimal fix (${srcFiles} non-test file(s), ${lines} changed line(s); hint: ${cfg.bugfix.warnFiles} files / ${cfg.bugfix.warnLines} lines) — ask the user whether it is still one fix`)
  return { rep, groups }
}

/** test / pre-commit of a bugfix task: add the bug-verify report, merge its regression test classes into the Maven run, and return whether it passed. */
function bugfixAddReports(taskDir, cfg, opts, reps, groups) {
  if (!taskDir || !taskFlow(taskDir).bugfix || gateMode(cfg, "bugfix") === "off") return true
  const r = bugfixVerify(taskDir, cfg, opts)
  const applied = applyMode(r.rep, cfg, "bugfix")
  reps.push(applied)
  for (const [m, s] of r.groups) {
    if (!groups.has(m)) groups.set(m, new Set())
    for (const c of s) groups.get(m).add(c)
  }
  return applied.ok
}

/** seed of a bugfix task: bugfix.md only; sub-agents receive bugfix.md, the unit-test guide, and the original task's prd.md / design.md. */
function seedBugfix(taskDir) {
  const rep = new Report("seed (bugfix flow)")
  const fl = taskFlow(taskDir)
  const dst = join(taskDir, "bugfix.md")
  if (existsSync(dst)) rep.note("bugfix.md exists — kept")
  else {
    let tpl = readFileSync(join(PLUS_DIR, "templates", "bugfix.md"), "utf8")
    if (fl.source) tpl = tpl.replace(/^关联任务：.*$/m, `关联任务：${fl.source}`)
    writeFileSync(dst, tpl)
    rep.note(`created ${relative(ROOT, dst)}`)
  }
  // Replace an untouched Trellis prd.md skeleton ("Requirements - TBD") so inject-subagent-context does not inject a TBD stub.
  const prdPath = join(taskDir, "prd.md")
  const curPrd = read(prdPath)
  if (curPrd !== null && PRD_SKELETON_RE.test(curPrd) && !/^对齐状态[:：]/m.test(curPrd) && curPrd.length < 800) {
    writeFileSync(prdPath, `# Bugfix 任务：无独立 PRD\n\n本任务为缺陷修复流程（flow bugfix），不写独立 PRD。请以同目录的 \`bugfix.md\` 为准${fl.source ? `；原需求边界见关联任务 \`${fl.source}\` 的 prd.md / design.md` : ""}。\n`)
    rep.note("replaced the untouched Trellis prd.md skeleton with a pointer to bugfix.md")
  }
  const add = [
    [relative(ROOT, dst).replace(/\\/g, "/"), "[plus] bugfix.md: root cause, minimal fix plan, allowed files and regression tests"],
    [".trellis/spec/guides/plus-testing-guide.md", "[plus] unit-test rules for Java 8 + JUnit5 + Mockito"],
  ]
  const srcDir = fl.source ? taskDirByName(fl.source) : null
  if (srcDir) for (const f of ["prd.md", "design.md"]) if (existsSync(join(srcDir, f))) add.push([relative(ROOT, join(srcDir, f)).replace(/\\/g, "/"), `[plus] ${f} of the task this defect came from (${fl.source}): the original requirement boundary`])
  for (const kind of ["implement", "check"]) {
    const p = join(taskDir, `${kind}.jsonl`)
    if (!existsSync(p)) continue
    for (const [file, reason] of add) {
      if (readJsonl(p).some((e) => e.file === file)) continue
      appendFileSync(p, (read(p)?.endsWith("\n") || !read(p) ? "" : "\n") + JSON.stringify({ file, reason }) + "\n")
      rep.note(`${kind}.jsonl += ${file}`)
    }
  }
  rep.note("Next: fill bugfix.md (skill plus-bugfix; write 待先红验证 in section 5 before start) → `gate bug-plan` → `task.py start` → write failing test, record failure in section 5, fix → `gate test --run` → `gate ocr --run`")
  rep.print()
  return 0
}

function statusBugfix(taskDir, cfg) {
  const fl = taskFlow(taskDir)
  console.log(`== status  ${relative(ROOT, taskDir)} ==`)
  console.log(`  flow: bugfix${fl.source ? ` (from ${fl.source})` : ""} — no tier, no prd.md, no align`)
  const t = read(join(taskDir, "bugfix.md"))
  console.log(`  ${t === null ? "–" : "✓"} bugfix.md${t === null ? " (absent)" : ` ${bytesOf(t)} bytes`}`)
  for (const f of ["reviews/ocr-triage.md", "usage.md"]) console.log(`  ${existsSync(join(taskDir, f)) ? "✓" : "–"} ${f}`)
  if (t === null) { console.log("  next: `gate seed <task>`, then fill bugfix.md (skill plus-bugfix)"); return 0 }
  const r = runGate("bugfix", cfg, "bug-plan", () => bugfixPlan(taskDir, cfg))
  console.log(`  ${r.ok ? "✓" : "✗"} bug-plan${r.ok ? "" : ` — ${r.errors.length} problem(s), first: ${r.errors[0].slice(0, 110)}`}${r.ok && r.warnings.length ? ` (${r.warnings.length} warning(s))` : ""}`)
  console.log(`  next: ${r.ok ? "bug-plan passes — step 1.3 manifests, then `task.py start`; after the fix and its unit test: `gate test --run` (also checks scope and the regression test), `gate ocr --run`" : "fix what `gate bug-plan` lists"}`)
  return 0
}

/** Short background for ocr (--background-file) of a bugfix task: root cause, fix plan, files, regression tests, and what to look for. */
function buildBugfixBackground(taskDir, cfg) {
  const max = cfg.ocr.backgroundMaxChars
  let tj = {}
  try { tj = JSON.parse(read(join(taskDir, "task.json")) ?? "{}") } catch { /* ignore */ }
  const secs = sectionsOf(stripComments(read(join(taskDir, "bugfix.md")) ?? ""))
  const body = (k, n) => (findSection(secs, k)?.body ?? "").replace(/\s+/g, " ").trim().slice(0, n)
  const files = bugfixAllowed(secs).map((a) => a.written).slice(0, 10)
  const tests = bugfixRegression(secs).filter((g) => g.cls).map((g) => `${g.cls}#${g.method}`).slice(0, 6)
  const tail = [
    "## Review instructions",
    "1. Does the change remove the stated root cause, not only the symptom? Do similar code paths or other callers have the same defect?",
    "2. Point out every change that is NOT in the fix plan (files or logic).",
    "3. Check that transaction boundaries, concurrency / idempotency, exception handling and error codes are unchanged, and null / boundary input is covered.",
    "4. Would a regression test fail without the fix and pass with it?",
  ].join("\n") + "\n"
  let head = [
    "# Review background (generated by trellis-plus) — BUG FIX",
    "",
    `Task: ${String(tj.title ?? basename(taskDir)).replace(/\s+/g, " ").slice(0, 120)}`,
    "",
    "## Root cause (bugfix.md)", body("根因", 300), "",
    "## Fix plan", body("修复方案", 400), "",
    ...(files.length ? ["## Files the fix may change", ...files.map((f) => `- ${f}`), ""] : []),
    ...(tests.length ? ["## Regression tests", ...tests.map((t) => `- ${t}`), ""] : []),
  ].join("\n") + "\n"
  if (head.length + tail.length > max) head = head.slice(0, Math.max(0, max - tail.length - 15)) + "\n(truncated)\n"
  const p = join(taskDir, "reviews", "ocr-background.md")
  mkdirSync(dirname(p), { recursive: true })
  writeFileSync(p, head + tail)
  return p
}

// ───────────────────────── usage / status ─────────────────────────

function cmdUsage(taskDir, opts, cfg) {
  const ti = taskTier(taskDir)
  const f = join(taskDir, "usage.md")
  if (opts.phase && opts.tokens) {
    const n = Number(String(opts.tokens).replace(/[,_]/g, ""))
    if (!Number.isFinite(n) || n < 0) fail2("--tokens must be a number")
    if (!existsSync(f)) writeFileSync(f, "# Token 记录\n\n<!-- 人工从当前 AI 会话界面读取，每个阶段结束记一行。目标是上限，未实测。OCR 不计入。 -->\n\n| 日期 | 阶段 | token | 备注 |\n| --- | --- | --- | --- |\n")
    const note = typeof opts.note === "string" ? opts.note.replace(/\|/g, "/") : ""
    appendFileSync(f, `| ${new Date().toISOString().slice(0, 10)} | ${String(opts.phase).replace(/\|/g, "/")} | ${n} | ${note} |\n`)
    console.log(`recorded ${n} tokens for "${opts.phase}"`)
  }
  const rows = existsSync(f) ? parseTable(read(f) ?? "") : []
  let total = 0
  for (const r of rows) { total += Number(col(r, ["token"]).replace(/[,_]/g, "")) || 0 }
  const budget = ti.tier ? cfg.tiers.budget[ti.tier] : null
  console.log(`tokens: ${total}${budget ? ` / ${budget} (tier ${ti.tier} target, not measured)` : ""}`)
  for (const r of rows) console.log(`  · ${col(r, ["阶段"])}: ${col(r, ["token"])}${col(r, ["备注"]) ? ` — ${col(r, ["备注"])}` : ""}`)
  if (budget && total > budget) { console.log(`  ! over the tier ${ti.tier} target — consider splitting the task or a lower tier`); return opts.check ? 1 : 0 }
  return 0
}

function cmdStatus(taskDir, cfg) {
  if (taskFlow(taskDir).bugfix) return statusBugfix(taskDir, cfg)
  const rel = relative(ROOT, taskDir)
  const ti = taskTier(taskDir)
  console.log(`== status  ${rel} ==`)
  console.log(`  tier: ${ti.unset ? "(not set — propose S/M/L with reasons, ask the user, then `gate tier <task> S|M|L --reason …`)" : `${ti.tier}${ti.legacy ? " (legacy)" : ""}${ti.reason ? ` — ${ti.reason}` : ""}`}`)
  const L = cfg.limits
  const lim = { "prd.md": L.prd, "design.md": ti.tier === "M" ? L.designM : L.designL, "implement.md": L.implement } // size hints only (warnings); research/code-map.md has no limit
  const psrc = prdSource(taskDir)
  for (const [f, max] of Object.entries(lim)) {
    const t = f === "prd.md" ? read(psrc.path) : read(join(taskDir, f))
    const tag = f === "prd.md" && psrc.inherited ? " (parent's)" : ""
    console.log(`  ${t === null ? "–" : bytesOf(t) > max ? "!" : "✓"} ${f}${tag}${t === null ? " (absent)" : ` ${bytesOf(t)}/${max} bytes${bytesOf(t) > max ? " (over the hint)" : ""}`}`)
  }
  if (existsSync(join(taskDir, "research", "code-map.md"))) console.log("  ✓ research/code-map.md")
  for (const f of ["reviews/design-review.md", "reviews/design-review-resolution.md", "usage.md"]) console.log(`  ${existsSync(join(taskDir, f)) ? "✓" : "–"} ${f}`)
  if (ti.unset) { console.log("  next: propose the tier with reasons, let the user choose, then `gate seed <task>`"); return 0 }
  const steps = [["align", () => runGate("align", cfg, "align", () => alignGate(taskDir, cfg, ti)), "step 1.6: clarify with the user (/grill-me for M/L), fill prd.md, set 对齐状态：已对齐"]]
  if (ti.tier !== "S") steps.push(["lint-plan", () => runGate("lintPlan", cfg, "lint-plan", () => lintPlan(taskDir, cfg, ti, { record: false })), "step 1.6: draft design.md / implement.md (skill plus-draft), fix what lint-plan lists"])
  if (ti.tier === "L") steps.push(["design-review", () => runGate("designReview", cfg, "design-review", () => designReview(taskDir, cfg, ti)), "step 1.7: dispatch plus-design-reviewer, answer every blocker in design-review-resolution.md"])
  let next = null
  for (const [name, run, hint] of steps) {
    const r = run()
    console.log(`  ${r.ok ? "✓" : "✗"} ${name}${r.ok ? "" : ` — ${r.errors.length} problem(s), first: ${r.errors[0].slice(0, 110)}`}${r.ok && r.warnings.length ? ` (${r.warnings.length} warning(s))` : ""}`)
    if (!r.ok && !next) next = hint
  }
  console.log(`  next: ${next ?? "plan gates pass — step 1.3 manifests, then `task.py start`; after coding: `gate test --run`, `gate ocr --run`"}`)
  return 0
}


// ───────────────────────── test gate ─────────────────────────

function isPureInterface(src) {
  const code = src.replace(/\/\*[\s\S]*?\*\//g, "").replace(/\/\/.*$/gm, "")
  return /\binterface\s+\w+/.test(code) && !/\b(default|static)\s+[\w<>\[\], ?]+\s+\w+\s*\(/.test(code)
}

function testCandidates(file, tg) {
  const out = []
  for (const m of tg.testPathMap) {
    const re = new RegExp(m.from)
    if (re.test(file)) out.push(file.replace(re, m.to))
  }
  // Impl-suffix stripping: FooServiceImpl → FooServiceTest
  for (const suf of tg.stripSuffixes || []) {
    const name = basename(file, ".java")
    if (name.endsWith(suf) && name.length > suf.length) {
      const stripped = file.replace(new RegExp(`${name}\\.java$`), `${name.slice(0, -suf.length)}.java`)
      for (const m of tg.testPathMap) {
        const re = new RegExp(m.from)
        if (re.test(stripped)) out.push(stripped.replace(re, m.to))
      }
    }
  }
  return [...new Set(out)]
}

/** Methods of a Java source with their line spans (approximate: one level of parentheses in parameter lists, comments/strings blanked). */
function javaMethods(src) {
  const clean = src.replace(/\/\*[\s\S]*?\*\/|\/\/[^\n]*|"(?:\\.|[^"\\\n])*"|'(?:\\.|[^'\\\n])'/g, (m) => m.replace(/[^\n]/g, " "))
  const re = /(^|\n)[ \t]*((?:(?:public|protected|private|static|final|synchronized|abstract|default|native)\s+)*)(?:<[^>\n]+>\s+)?([\w.<>\[\]?, ]+?)\s+(\w+)\s*\(((?:[^()]|\([^()]*\))*)\)\s*(?:throws\s+[\w., ]+)?\s*\{/g
  const CONTROL = new Set(["if", "for", "while", "switch", "catch", "synchronized", "try", "else", "return", "new", "throw"])
  const lineAt = (idx) => clean.slice(0, idx).split("\n").length
  const out = []
  let m
  while ((m = re.exec(clean))) {
    const [, , mods, type, name] = m
    if (CONTROL.has(name) || CONTROL.has(type.trim().split(/\s+/)[0])) continue
    const open = m.index + m[0].length - 1
    let depth = 0, end = open
    for (let i = open; i < clean.length; i++) {
      if (clean[i] === "{") depth++
      else if (clean[i] === "}") { depth--; if (depth === 0) { end = i; break } }
    }
    out.push({ name, priv: /\bprivate\b/.test(mods), start: lineAt(m.index + (m[1] ? 1 : 0)), end: lineAt(end) })
  }
  return out
}

/** Names of the non-private methods whose lines changed (all of them for a new file). */
function changedMethodNames(file, base, staged) {
  const abs = resolve(ROOT, file)
  const methods = javaMethods(read(abs) ?? "").filter((m) => !m.priv)
  const added = git(staged ? ["diff", "--cached", "--name-only", "--diff-filter=A", "--relative"] : ["diff", "--name-only", "--diff-filter=A", "--relative", base])
  const untracked = git(["ls-files", "--others", "--exclude-standard"])
  const isNew = (added.ok && added.out.split("\n").includes(file)) || (untracked.ok && untracked.out.split("\n").includes(file))
  if (isNew) return new Set(methods.map((m) => m.name))
  const d = git(["diff", "-U0", "--relative", ...(staged ? ["--cached"] : [base]), "--", file])
  const names = new Set()
  if (!d.ok) return names
  for (const h of d.out.matchAll(/^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@/gm)) {
    const a = Number(h[1]), n = h[2] === undefined ? 1 : Number(h[2])
    const b = n === 0 ? a : a + n - 1
    for (const m of methods) if (m.start <= b && m.end >= a) names.add(m.name)
  }
  return names
}

/** opts: { base, staged }. staged=true looks at the git index only (pre-commit hook). Returns the report and the test classes grouped per Maven module. */
function testGate(taskDir, cfg, opts = {}) {
  const tg = cfg.testGate
  const rep = new Report("test-gate (every changed Service/Controller needs a unit test)")
  const staged = !!opts.staged
  const base = typeof opts.base === "string" ? opts.base : "HEAD"
  const changed = changedFiles(base, staged)
  const changedSet = new Set(changed)
  rep.note(staged ? `staged: ${changed.length} file(s)` : `base=${base}, ${changed.length} changed file(s)`)
  const groups = new Map() // module -> Set(test class)
  const targets = changed.filter((f) => matchAny(tg.include, f) && !matchAny(tg.exclude, f) && existsSync(resolve(ROOT, f)))
  const ti = taskDir && !taskFlow(taskDir).bugfix ? taskTier(taskDir) : null
  if (targets.length === 0) {
    rep.note("no changed Service/Controller sources matched testGate.include" + (!staged && base === "HEAD" ? " (already committed? pass --base <branch>)" : ""))
    return { rep, groups }
  }
  const exempt = taskDir ? parseExemptions(findSection(sectionsOf(read(join(taskDir, "implement.md")) ?? ""), "测试豁免")?.body ?? "") : new Map()
  const concrete = []
  for (const f of targets) {
    const src = read(resolve(ROOT, f)) ?? ""
    if (tg.skipInterfaces && isPureInterface(src)) { rep.note(`skip (pure interface): ${f}`); continue }
    if (exempt.has(f)) { rep.warn(`EXEMPT ${f} — ${exempt.get(f)} (needs human sign-off)`); continue }
    concrete.push(f)
    const cands = testCandidates(f, tg)
    const existing = cands.filter((c) => existsSync(resolve(ROOT, c)))
    if (existing.length === 0) { rep.error(`${f}\n      no unit test found in module "${moduleOf(f) || "."}". Expected one of:\n        ${cands.join("\n        ")}`); continue }
    const t = existing[0]
    if (tg.requireTestChanged && !existing.some((c) => changedSet.has(c))) {
      rep.error(`${f}\n      test ${t} exists but was not added/modified in this change — update it to cover the new behavior`)
      continue
    }
    if (tg.requireTestAnnotation) {
      const re = new RegExp(tg.testAnnotationPattern)
      if (!existing.some((c) => re.test(read(resolve(ROOT, c)) ?? ""))) { rep.error(`${t} contains no JUnit test method (${tg.testAnnotationPattern})`); continue }
    }
    // approximate method-level check: every changed non-private Service method is referenced by the test class (Controllers are driven by path, not by name)
    if (tg.methodLevel !== "off" && !/Controller$/.test(basename(f, ".java"))) {
      const testText = existing.map((c) => read(resolve(ROOT, c)) ?? "").join("\n")
      const missing = [...changedMethodNames(f, base, staged)].filter((n) => !new RegExp(`\\b${n.replace(/\$/g, "\\$")}\\b`).test(testText))
      if (missing.length) {
        const msg = `${f}\n      changed method(s) never referenced by ${basename(t)}: ${missing.join(", ")} (name-based approximation; add a test that calls them)`
        if (tg.methodLevel === "error") { rep.error(msg); continue } else rep.warn(msg)
      }
    }
    rep.note(`ok  ${f}  ←  ${existing.join(", ")}`)
    const mod = moduleOf(f)
    if (!groups.has(mod)) groups.set(mod, new Set())
    for (const c of existing) groups.get(mod).add(basename(c, ".java"))
  }
  // Tier limits: S/M only warn (the human's choice stands), and record the suggested tier on direct test runs.
  if (ti && !ti.unset && concrete.length > 0) {
    const label = ti.legacy && ti.tier === "S" ? "marked lightweight" : `tier ${ti.tier}`
    if (ti.tier === "S") rep.warn(`task is ${label}${ti.reason ? ` (${ti.reason})` : ""} but changes ${concrete.length} Service/Controller file(s): ${concrete.slice(0, 3).join(", ")}${concrete.length > 3 ? ", …" : ""} — tier S is your choice and is kept; the unit-test rules above still apply`)
    else if (ti.tier === "M") {
      const mods = new Set(concrete.map(moduleOf))
      if (concrete.length > cfg.tiers.maxClassesM || mods.size > 1) rep.warn(`tier M (your choice, kept): this change has ${concrete.length} Service/Controller class(es) in ${mods.size} module(s); suggested size: up to ${cfg.tiers.maxClassesM} in one module`)
    }
    if (!staged && !ti.legacy && !ti.inherited) {
      const sug = suggestTier(concrete, cfg)
      if (TIER_RANK[sug] > TIER_RANK[ti.tier]) recordTierSuggestion(taskDir, ti.tier, sug)
    }
  }
  return { rep, groups }
}

function runTests(groups, cfg) {
  const rep = new Report("test run")
  if (groups.size === 0) { rep.note("nothing to run"); return rep }
  for (const [mod, classes] of groups) {
    const tpl = mod ? cfg.testGate.runCommand.replace("{module}", mod) : cfg.testGate.runCommandRoot
    const cmd = tpl.replace("{classes}", [...classes].join(","))
    rep.note(`$ ${cmd}`)
    const r = spawnSync(cmd, { cwd: ROOT, shell: true, stdio: "inherit" })
    if (r.status !== 0) rep.error(`test command for module "${mod || "."}" exited with ${r.status}`)
  }
  return rep
}

// ───────────────────────── ocr gate ─────────────────────────

const SEV_ORDER = ["critical", "high", "medium", "low"]
function normSeverity(s) {
  const v = String(s ?? "").toLowerCase().trim()
  if (/^(critical|blocker|fatal)$/.test(v)) return "critical"
  if (/^(high|major|error)$/.test(v)) return "high"
  if (/^(medium|moderate|warning|warn)$/.test(v)) return "medium"
  if (/^(low|minor|info|suggestion|nit)$/.test(v)) return "low"
  return "medium" // unknown / missing: still has to be triaged
}

const FINDING_KEYS = {
  file: ["file", "path", "filename", "file_path", "filePath"],
  line: ["line", "start_line", "startLine", "line_number", "lineNumber", "range", "position"],
  msg: ["comment", "message", "content", "description", "title", "issue", "body", "text"],
  sev: ["severity", "level", "priority", "risk"],
}
const toLine = (v) => {
  if (typeof v === "number") return v
  if (typeof v === "string" && /^\d+/.test(v)) return Number(v.match(/^\d+/)[0])
  if (Array.isArray(v)) return toLine(v[0])
  if (v && typeof v === "object") return toLine(v.start ?? v.line ?? v.startLine ?? v.begin)
  return null
}

/**
 * The OCR JSON schema is not pinned here (UNVERIFIED): any object that carries a file key, a line key AND a message key is a finding.
 * `gate ocr --inspect` shows what was extracted so the extraction can be tightened once a real report is available.
 */
function extractFindings(root) {
  const out = []
  const K = FINDING_KEYS
  // Verified shape (ocr v1.9.8, `--format json`): { status, message, summary, comments: [ { path, content, start_line, end_line, category, severity, existing_code, suggestion_code? } ], manifest }.
  // `comments` is the single source of truth. EVERY entry is a finding (a missing field never drops it: dropping = a silent pass); the rest of the document (manifest, summary) is not scanned.
  if (root && !Array.isArray(root) && typeof root === "object" && Array.isArray(root.comments)) {
    return root.comments.filter((c) => c && typeof c === "object").map((c) => {
      const keys = Object.keys(c)
      const fk = K.file.find((x) => keys.includes(x)), lk = K.line.find((x) => keys.includes(x)), mk = K.msg.find((x) => keys.includes(x)), sk = K.sev.find((x) => keys.includes(x))
      return { file: fk ? String(c[fk]) : "", line: lk ? toLine(c[lk]) : null, severity: normSeverity(sk ? c[sk] : undefined), message: mk ? String(c[mk]).replace(/\s+/g, " ") : JSON.stringify(c).slice(0, 120), keys: { file: fk ?? null, line: lk ?? null, msg: mk ?? null, sev: sk ?? null } }
    })
  }
  const walk = (v) => {
    if (Array.isArray(v)) return v.forEach(walk)
    if (v && typeof v === "object") {
      const keys = Object.keys(v)
      const fk = K.file.find((x) => keys.includes(x)), lk = K.line.find((x) => keys.includes(x)), mk = K.msg.find((x) => keys.includes(x))
      if (fk && lk && mk) {
        const sk = K.sev.find((x) => keys.includes(x))
        out.push({ file: String(v[fk]), line: toLine(v[lk]), severity: normSeverity(sk ? v[sk] : undefined), message: String(v[mk]).replace(/\s+/g, " "), keys: { file: fk, line: lk, msg: mk, sev: sk ?? null } })
      } else Object.values(v).forEach(walk)
    }
  }
  walk(root)
  return out
}

/** status / failed items of an ocr report (`status` is "complete" or "partial"; manifest.coverage.failed lists the files that were NOT reviewed). */
function reportMeta(root) {
  if (!root || Array.isArray(root) || typeof root !== "object") return null
  const failed = Array.isArray(root.manifest?.coverage?.failed) ? root.manifest.coverage.failed.map((f) => String(f?.path ?? "?")) : []
  const cov = root.manifest?.coverage
  const selected = Array.isArray(cov?.selected) ? cov.selected.length : null, completed = Array.isArray(cov?.completed) ? cov.completed.length : null
  return { status: typeof root.status === "string" ? root.status : null, message: typeof root.message === "string" ? root.message : "", failed, selected, completed }
}

/** The JSON document in a text that may also carry log lines: tries every line that starts an object / array and parses to the end. */
function jsonFromText(text) {
  const lines = String(text ?? "").split("\n")
  let pos = 0
  for (const l of lines) {
    if (/^[{[]/.test(l)) {
      try { const j = JSON.parse(text.slice(pos)); if (j && typeof j === "object") return j } catch { /* not the start of the report (e.g. a "[ocr] …" log line) */ }
    }
    pos += l.length + 1
  }
  return null
}

const TRIAGE_RE = /^\s*[-*]\s*\[(fixed|false-positive|deferred|pending)\]\s+(\S+?)(?::(\d+))?\s+[—–-]\s+(.*)$/i
const TRIAGE_LOOSE_RE = /^\s*[-*]\s*\[(fixed|false-positive|deferred|pending)\]/i
function parseTriage(txt) {
  const entries = []
  let loose = 0
  for (const l of txt.split("\n")) {
    if (TRIAGE_LOOSE_RE.test(l)) loose++
    const m = l.match(TRIAGE_RE)
    if (m) entries.push({ status: m[1].toLowerCase(), file: m[2].replace(/\\/g, "/"), line: m[3] ? Number(m[3]) : null, note: m[4].trim(), used: false })
  }
  return { entries, loose }
}

function matchEntry(f, entries) {
  const bn = basename(f.file.replace(/\\/g, "/"))
  // one triage line per finding: an entry already used by another finding is not reused (two findings on the same file:line need two lines)
  const c = entries.filter((e) => !e.used && basename(e.file) === bn && (e.line == null || f.line == null || e.line === f.line))
  return c.find((e) => e.line != null && e.line === f.line) ?? c[0] ?? null
}

/** A false-positive on a blocking finding must cite code: `path:line` pointing at a real file/line. */
function hasCodeEvidence(note) {
  for (const m of note.matchAll(/([\w./\\-]+\.\w+):(\d+)/g)) {
    const abs = resolve(ROOT, m[1])
    if (abs.startsWith(ROOT) && existsSync(abs) && Number(m[2]) >= 1 && Number(m[2]) <= (read(abs) ?? "").split("\n").length) return true
  }
  return false
}

function latestOcr(rdir) {
  const files = existsSync(rdir) ? readdirSync(rdir).map((f) => f.match(/^ocr-r(\d+)\.json$/)).filter(Boolean) : []
  if (!files.length) return null
  const n = Math.max(...files.map((m) => Number(m[1])))
  return { n, path: join(rdir, `ocr-r${n}.json`) }
}

/** Short task summary handed to ocr (--background-file): requirements, decisions, planned files. Never the whole plan. */
function buildBackground(taskDir, cfg) {
  if (taskFlow(taskDir).bugfix) return buildBugfixBackground(taskDir, cfg)
  const max = cfg.ocr.backgroundMaxChars
  let tj = {}
  try { tj = JSON.parse(read(join(taskDir, "task.json")) ?? "{}") } catch { /* ignore */ }
  const prd = stripComments(readPrd(taskDir) ?? "")
  const impl = stripComments(read(join(taskDir, "implement.md")) ?? "")
  const pSecs = sectionsOf(prd)
  const reqLines = sectionItems(findSection(pSecs, "需求")?.body ?? "").map((i) => i.text.replace(/\s+/g, " ").slice(0, 160)).slice(0, 15)
  const decLines = parseTable(findSection(pSecs, "决策记录")?.body ?? "").map((r) => Object.values(r).slice(0, 3).join(" | ").slice(0, 160)).slice(0, 8)
  const files = [...new Set([...(findSection(sectionsOf(impl), "实施步骤")?.body ?? "").matchAll(/`((?:[\w.\-]+\/)+[\w.\-]+\.[A-Za-z]{1,10})`/g)].map((m) => m[1]))].slice(0, 30)
  const ex = (findSection(sectionsOf(impl), "测试豁免")?.body ?? "").trim()
  let exLines = NONE_RE.test(ex.replace(/\s+/g, " ")) || !ex ? [] : ex.split("\n").map((l) => l.trim()).filter(Boolean)
  let truncated = false
  const render = () => [
    "# Review background (generated by trellis-plus)",
    "",
    `Task: ${String(tj.title ?? basename(taskDir)).replace(/\s+/g, " ").slice(0, 120)}${tj.description ? " — " + String(tj.description).replace(/\s+/g, " ").slice(0, 200) : ""}`,
    "",
    ...(reqLines.length ? ["## Requirements (prd.md)", ...reqLines, ""] : []),
    ...(decLines.length ? ["## Decisions", ...decLines, ""] : []),
    ...(files.length ? ["## Planned files (implement.md)", ...files.map((f) => `- ${f}`), ""] : []),
    ...(exLines.length ? ["## Test exemptions", ...exLines, ""] : []),
    "## Review instructions",
    "1. Check the implementation against the requirements and planned files above.",
    "2. Point out every change that is NOT planned.",
    "3. Pay special attention to transaction boundaries, concurrency / idempotency and exception handling.",
    ...(truncated ? ["", "(truncated)"] : []),
  ].join("\n") + "\n"
  let out = render()
  const shrink = (arr, keep) => { while (out.length > max && arr.length > keep) { arr.pop(); truncated = true; out = render() } }
  shrink(exLines, 0); shrink(files, 3); shrink(decLines, 0); shrink(reqLines, 3)
  if (out.length > max) { truncated = true; out = render().slice(0, max - 15) + "\n(truncated)\n" }
  const p = join(taskDir, "reviews", "ocr-background.md")
  mkdirSync(dirname(p), { recursive: true })
  writeFileSync(p, out)
  return p
}

/** Does this report contain at least one finding of a blocking severity? */
function hasBlocking(path, oc) {
  try { return extractFindings(JSON.parse(readFileSync(path, "utf8"))).some((f) => oc.blockingSeverities.includes(f.severity)) } catch { return true }
}

function ocrGate(taskDir, cfg, opts = {}) {
  const oc = cfg.ocr
  const rep = new Report("ocr-gate (alibaba/open-code-review)")
  if (!oc.enabled) { rep.note("ocr disabled in plus.config.json"); return rep }
  if (!taskDir) {
    if (TASK_AMBIGUOUS) {
      const m = `${TASK_AMBIGUOUS.length} tasks are in_progress (${TASK_AMBIGUOUS.join(", ")}) and nothing says which one this commit belongs to — set TRELLIS_PLUS_TASK=<task> or pass --task`
      if (opts.hook) rep.warn(`OCR check skipped: ${m}`); else rep.error(m)
    } else if (opts.hook) rep.note("no in_progress task — OCR check skipped (this commit is not part of a Trellis task)")
    else rep.error("active task not found; pass --task <dir> (or set TRELLIS_PLUS_TASK)")
    return rep
  }
  const rdir = join(taskDir, "reviews")
  mkdirSync(rdir, { recursive: true })
  const taskRel = relative(ROOT, taskDir)

  if (opts.run) {
    const cur0 = latestOcr(rdir)
    const n = (cur0?.n ?? 0) + 1
    // Budget rule: the first run is free; a rerun only makes sense after critical/high findings were fixed, and is capped.
    if (cur0) {
      const refused = n > 1 + oc.maxRerun
        ? `ocr round ${n} would be rerun #${n - 1} (> ocr.maxRerun=${oc.maxRerun}) — stop and ask the user`
        : !hasBlocking(cur0.path, oc)
          ? `ocr-r${cur0.n}.json has no ${oc.blockingSeverities.join("/")} finding, so no rerun is needed — triage the findings (fixing them and updating ocr-triage.md is enough); if you still think a new review is needed, ask the user`
          : ""
      if (refused) {
        if (!opts.force) { rep.error(refused); return rep }
        const why = typeof opts.reason === "string" ? opts.reason.trim() : ""
        if (why.length < 6) { rep.error(`--force needs --reason "<why, and that the user approved it>" (>= 6 chars) — ${refused}`); return rep }
        appendFileSync(join(rdir, "ocr-overrides.log"), `${new Date().toISOString()} round ${n}: ${why} (overrode: ${refused.split(" — ")[0]})\n`)
        rep.warn(`--force used for round ${n} (${why}) — recorded in reviews/ocr-overrides.log; tell the user before commit`)
      }
    }
    // Availability = `ocr llm test` (is an LLM provider configured and reachable?). No version or git checks, no install hints.
    let why = ""
    if (oc.mode === "delegate") why = 'ocr.mode is "delegate"'
    else {
      const t = spawnSync(oc.command, ["llm", "test"], { cwd: ROOT, encoding: "utf8", timeout: 5 * 60 * 1000 })
      if (t.error || t.status !== 0) why = t.error ? `\`${oc.command}\` not found` : `\`${oc.command} llm test\` exited with ${t.status}${(t.stderr || "").trim() ? ` (${(t.stderr || "").trim().split("\n")[0].slice(0, 100)})` : ""}`
    }
    if (why) {
      if (oc.mode === "cli") { rep.error(`${why} — ocr.mode is "cli", so there is no fallback (fix \`ocr llm test\`, or set ocr.mode to "auto")`); return rep }
      const out = join(rdir, `ocr-r${n}.json`)
      const bgp = oc.background ? relative(ROOT, buildBackground(taskDir, cfg)) : null
      rep.warn(`OCR is not usable (${why}) → DELEGATION MODE: you review the code yourself`)
      const docRef = taskFlow(taskDir).bugfix ? "bugfix.md" : "prd.md"
      rep.note(`1. Review the changed source files (\`git diff HEAD\` + untracked files) against ${docRef}${bgp ? ` and ${bgp}` : ""}: bugs, security, transaction/concurrency/idempotency, unplanned changes.`)
      rep.note(`2. Write ${relative(ROOT, out)} as: {"status":"complete","comments":[{"path":"<file>","start_line":<n>,"end_line":<n>,"severity":"critical|high|medium|low","category":"bug|security|maintainability","content":"<what is wrong and the fix>"}]}`)
      rep.note(`3. Triage every comment into ${relative(ROOT, taskDir)}/reviews/ocr-triage.md as usual, then verify: node .trellis/plus/gate.mjs ocr --task ${relative(ROOT, taskDir)}`)
      return rep
    }
    const out = join(rdir, `ocr-r${n}.json`)
    // Verified against `ocr review --help` (real ocr): there is NO --output flag. With --format json the report is printed on stdout
    // (progress lines go to stderr; --audience agent = summary only), so the gate captures stdout and saves it as ocr-r<N>.json.
    const base = ["review", "--audience", "agent", "--format", "json"]
    const bg = oc.background ? ["--background-file", buildBackground(taskDir, cfg)] : []
    const exec = (extra) => {
      rep.note(`$ ${oc.command} ${[...base, ...extra, ...oc.extraArgs].join(" ")}`)
      const r = spawnSync(oc.command, [...base, ...extra, ...oc.extraArgs], { cwd: ROOT, stdio: ["inherit", "pipe", "pipe"], encoding: "utf8", timeout: 20 * 60 * 1000, maxBuffer: 256 * 1024 * 1024 })
      if (r.stderr) process.stderr.write(r.stderr)
      return r
    }
    let r = exec(bg)
    if (r.status !== 0 && bg.length && /background/i.test(r.stderr || "") && /unknown (flag|shorthand)|flag provided but not defined|unrecognized/i.test(r.stderr || "")) {
      rep.warn("this ocr build does not know --background-file; retrying without the task background")
      r = exec([])
    }
    const j = r.stdout ? jsonFromText(r.stdout) : null
    if (!j) {
      if (r.stdout && r.stdout.trim()) process.stdout.write(r.stdout)
      rep.error(`ocr exited with ${r.status ?? r.error?.message} and printed no JSON report on stdout`)
      return rep
    }
    writeFileSync(out, JSON.stringify(j, null, 2) + "\n") // the full report stays on disk; it is not echoed into the conversation
    if (r.status !== 0) rep.warn(`ocr exited with ${r.status} (JSON report printed; exit code semantics not verified — check output)`)
    rep.note(`report: ${relative(ROOT, out)} — now triage every finding into ${taskRel}/reviews/ocr-triage.md (skill plus-ocr-review)`)
  }

  const cur = latestOcr(rdir)
  if (!cur) { rep.error(`no reviews/ocr-rN.json. Run: node .trellis/plus/gate.mjs ocr --task ${taskRel} --run`); return rep }
  rep.note(`latest report: ${relative(ROOT, cur.path)}`)

  let findings = []
  try {
    const doc = JSON.parse(readFileSync(cur.path, "utf8"))
    findings = extractFindings(doc)
    const meta = reportMeta(doc)
    const claimed = doc && typeof doc === "object" && !Array.isArray(doc) && typeof doc.summary?.comments === "number" ? doc.summary.comments : null
    if (claimed !== null && claimed !== findings.length) rep.error(`report says summary.comments=${claimed} but ${findings.length} comment(s) were extracted — the report is incomplete or its shape changed (a finding must never be dropped silently)`)
    if (meta && meta.selected > 0 && meta.completed === 0) rep.error(`ocr reviewed none of the ${meta.selected} selected file(s)${meta.message ? ` (${meta.message})` : ""} — an empty finding list here is NOT a clean review; re-run, or review in delegation mode`)
    if (meta && meta.status && meta.status !== "complete") rep.warn(`ocr report status is "${meta.status}"${meta.message ? ` (${meta.message})` : ""}${meta.failed.length ? `; NOT reviewed: ${meta.failed.slice(0, 5).map((f) => basename(f)).join(", ")}${meta.failed.length > 5 ? ", …" : ""}` : ""} — re-run, or review those files yourself before commit`)
  } catch (e) { rep.error(`${basename(cur.path)} is not valid JSON: ${e.message}`); return rep }

  if (opts.inspect) {
    rep.note(`${findings.length} finding(s) extracted (comments[] of the report; FINDING_KEYS only maps the field names):`)
    for (const f of findings) rep.note(`[${f.severity}] ${f.file}:${f.line ?? "?"}  ${f.message.slice(0, 70)}   (keys: file=${f.keys.file} line=${f.keys.line} msg=${f.keys.msg} severity=${f.keys.sev ?? "—"})`)
    return rep
  }

  // stale: a changed *source* file newer than the report AND than its triage. Fixing a finding changes the source and the triage is
  // written after the fix, so a triage that names THIS report is the baseline (fixing findings needs no rerun, hence no --force).
  let base = statSync(cur.path).mtimeMs
  const triFile = join(rdir, "ocr-triage.md")
  if (existsSync(triFile) && Number((read(triFile).match(/^Report:\s*ocr-r(\d+)\.json/mi) || [])[1]) === cur.n) base = Math.max(base, statSync(triFile).mtimeMs)
  const stale = changedFiles("HEAD").filter((f) => isSource(f, oc) && existsSync(resolve(ROOT, f)) && statSync(resolve(ROOT, f)).mtimeMs > base + 1000)
  if (stale.length) rep.error(`report is STALE — ${stale.length} file(s) changed after the report and its triage (e.g. ${stale.slice(0, 3).join(", ")}). Fixed findings → update reviews/ocr-triage.md (header \`Report: ocr-r${cur.n}.json\`); a rerun only verifies critical/high fixes and is capped by ocr.maxRerun`)
  const ov = read(join(rdir, "ocr-overrides.log"))
  if (ov && ov.trim()) rep.warn(`--force was used ${ov.trim().split("\n").length} time(s) (reviews/ocr-overrides.log): the OCR round budget was exceeded — tell the user`)

  const bySev = Object.fromEntries(SEV_ORDER.map((s) => [s, findings.filter((f) => f.severity === s).length]))
  rep.note(`findings: ${findings.length} (${SEV_ORDER.map((s) => `${s} ${bySev[s]}`).join(", ")})`)
  if (findings.length === 0) return rep

  const triage = read(join(rdir, "ocr-triage.md"))
  if (!triage) { rep.error(`${findings.length} finding(s) need triage but reviews/ocr-triage.md is missing`); return rep }
  const rn = (triage.match(/^Report:\s*ocr-r(\d+)\.json/mi) || [])[1]
  if (Number(rn) !== cur.n) rep.error(`ocr-triage.md refers to ocr-r${rn ?? "?"}.json but the latest report is ocr-r${cur.n}.json (header line "Report: ocr-r${cur.n}.json")`)
  const { entries, loose } = parseTriage(triage)
  const count = (s) => entries.filter((e) => e.status === s).length
  rep.note(`triage: ${loose} entr(ies) — fixed ${count("fixed")}, false-positive ${count("false-positive")}, deferred ${count("deferred")}, pending ${count("pending")}`)
  if (count("pending")) rep.error(`${count("pending")} finding(s) still [pending]`)

  let deferredNonBlocking = 0
  const withFile = findings.filter((f) => f.file && f.file !== "undefined")
  for (const f of withFile) {
    const where = `${basename(f.file)}:${f.line ?? "?"}`
    const e = matchEntry(f, entries)
    if (!e) { rep.error(`finding not triaged: [${f.severity}] ${where} ${f.message.slice(0, 60)}`); continue }
    e.used = true
    if (e.status === "pending") continue
    const blocking = oc.blockingSeverities.includes(f.severity)
    if (blocking && e.status === "deferred") rep.error(`[${f.severity}] ${where} was deferred — ${f.severity} findings must be fixed or proven false-positive`)
    else if (blocking && e.status === "false-positive" && !hasCodeEvidence(e.note)) rep.error(`[${f.severity}] ${where} marked false-positive without code evidence — cite an existing \`path:line\` that disproves it`)
    else if (!blocking && e.status === "false-positive" && e.note.length < 10) rep.error(`${where} false-positive needs a reason (>= 10 chars)`)
    else if (!blocking && e.status === "deferred") deferredNonBlocking++
  }
  // findings without a usable file name can only be checked by count
  const fileless = findings.length - withFile.length
  if (fileless > 0) {
    const spare = loose - entries.filter((e) => e.used).length
    if (spare < fileless) rep.error(`${fileless} finding(s) have no file name in the report; triage needs ${fileless} more entr(ies) (has ${Math.max(spare, 0)})`)
  }
  if (deferredNonBlocking) rep.warn(`${deferredNonBlocking} deferred finding(s) — need explicit user decision before commit`)
  return rep
}

// ───────────────────────── main ─────────────────────────

function usage() {
  const lines = readFileSync(fileURLToPath(import.meta.url), "utf8").split("\n")
  console.log(lines.slice(0, lines.indexOf(" */") + 1).join("\n"))
}

function main() {
  const { pos, opts } = parseArgs(process.argv.slice(2))
  const cmd = pos[0]
  const cfg = loadConfig()
  CFG = cfg
  const taskArg = pos[1]
  let code = 0
  const reps = []
  let flowTask = null // the task whose gate result goes into task.json meta.plus_progress

  switch (cmd) {
    case "tier": return process.exit(cmdTier(resolveTask(taskArg), pos[2], opts, cfg))
    case "lightweight": console.log("note: `lightweight` is deprecated — use `gate tier <task> S --reason \"…\"`"); return process.exit(cmdTier(resolveTask(taskArg), "S", opts, cfg))
    case "seed": return process.exit(cmdSeed(resolveTask(taskArg), cfg, opts))
    case "flow": return process.exit(cmdFlow(resolveTask(taskArg), pos[2], opts))
    case "bug-plan": flowTask = resolveTask(taskArg); reps.push(runGate("bugfix", cfg, "bug-plan", () => bugfixPlan(flowTask, cfg))); break
    case "bug-verify": {
      if (gateMode(cfg, "bugfix") === "off") { reps.push(skippedReport("bug-verify", "bugfix")); break }
      reps.push(applyMode(bugfixVerify(resolveTask(taskArg), cfg, { base: opts.base, staged: !!opts.staged }).rep, cfg, "bugfix"))
      break
    }
    case "status": return process.exit(cmdStatus(resolveTask(taskArg), cfg))
    case "usage": return process.exit(cmdUsage(resolveTask(taskArg), opts, cfg))
    case "matrix": return process.exit(cmdMatrix(resolveTask(taskArg), opts))
    case "hash": console.error("`hash` was removed in v2 (the review is no longer bound to a document hash)"); return process.exit(2)
    case "gates": return process.exit(cmdGates(cfg))
    case "align": flowTask = resolveTask(taskArg); reps.push(runGate("align", cfg, "align", () => alignGate(flowTask, cfg))); break
    case "anchors": flowTask = resolveTask(taskArg); reps.push(anchorsGate(flowTask, cfg)); break
    case "lint-plan": flowTask = resolveTask(taskArg); reps.push(runGate("lintPlan", cfg, "lint-plan", () => lintPlan(flowTask, cfg))); break
    case "design-review": flowTask = resolveTask(taskArg); reps.push(runGate("designReview", cfg, "design-review", () => designReview(flowTask, cfg))); break
    case "pre-start": flowTask = resolveTask(taskArg); reps.push(...preStart(flowTask, cfg)); break
    case "test": {
      const t = taskFromOpts(opts)
      if (opts.run) flowTask = t // only the formal run (step 2.4) counts for the flow record
      const groups = new Map()
      let ok = true
      if (gateMode(cfg, "test") === "off") reps.push(skippedReport("test-gate", "test"))
      else {
        const r = testGate(t, cfg, { base: opts.base, staged: !!opts.staged })
        reps.push(applyMode(r.rep, cfg, "test"))
        if (!r.rep.ok) ok = false
        for (const [m, s] of r.groups) groups.set(m, new Set(s))
      }
      if (!bugfixAddReports(t, cfg, { base: opts.base, staged: !!opts.staged }, reps, groups)) ok = false
      if (opts.run && ok) reps.push(runTests(groups, cfg))
      break
    }
    case "ocr": flowTask = taskFromOpts(opts); reps.push(runGate("ocr", cfg, "ocr-gate", () => ocrGate(flowTask, cfg, opts))); break
    case "pre-commit": {
      const hook = !!opts.hook
      if (hook && process.env.TRELLIS_PLUS_SKIP_GATE) { console.log("trellis-plus pre-commit: TRELLIS_PLUS_SKIP_GATE is set — skipped"); return process.exit(0) }
      if (hook && gateMode(cfg, "hook") === "off") { console.log(`trellis-plus pre-commit: the hook is off (${gateInfo(cfg, "hook").from}) — skipped`); return process.exit(0) }
      const staged = hook || !!opts.staged
      if (hook) {
        const sf = changedFiles("HEAD", true)
        if (!sf.some((f) => isSource(f, cfg.ocr) || matchAny(cfg.testGate.include, f))) {
          console.log("trellis-plus pre-commit: nothing to gate (no staged source files)")
          return process.exit(0)
        }
      }
      const t = taskFromOpts(opts)
      const groups = new Map()
      let ok = true
      if (gateMode(cfg, "test") === "off") reps.push(skippedReport("test-gate", "test"))
      else {
        const r = testGate(t, cfg, { base: opts.base, staged })
        reps.push(applyMode(r.rep, cfg, "test"))
        if (!r.rep.ok) ok = false
        for (const [m, s] of r.groups) groups.set(m, new Set(s))
      }
      if (!bugfixAddReports(t, cfg, { base: opts.base, staged }, reps, groups)) ok = false
      if ((opts.run || (hook && cfg.hook.runTests)) && ok) reps.push(runTests(groups, cfg))
      if (cfg.ocr.enabled && cfg.ocr.required) reps.push(runGate("ocr", cfg, "ocr-gate", () => ocrGate(t, cfg, { ...opts, run: false, staged, hook })))
      for (const r of reps) { r.print(); if (!r.ok) code = 1 }
      if (code && hook && gateMode(cfg, "hook") === "warn") { console.log(`\ntrellis-plus pre-commit: (hook=warn, ${gateInfo(cfg, "hook").from}) the checks above would block this commit; letting it through`); return process.exit(0) }
      if (code && hook) {
        console.error(`\ntrellis-plus: commit blocked by the pre-commit hook.${t ? `\n  OCR:  node .trellis/plus/gate.mjs ocr --task ${relative(ROOT, t)} --run   (then triage reviews/ocr-triage.md)` : ""}\n  Tests: node .trellis/plus/gate.mjs test${t ? ` --task ${relative(ROOT, t)}` : ""} --run\n  Deliberate bypass (sparingly): TRELLIS_PLUS_SKIP_GATE=1 git commit …   or   git commit --no-verify`)
      }
      return process.exit(code)
    }
    default:
      usage()
      return process.exit(cmd ? 2 : 0)
  }
  for (const r of reps) { r.print(); if (!r.ok) code = 1 }
  recordFlow(cmd, flowTask, reps)
  process.exit(code)
}

main()
