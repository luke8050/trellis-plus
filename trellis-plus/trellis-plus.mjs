#!/usr/bin/env node
/**
 * trellis-plus v3 — enhance a `trellis init`-ed project with:
 *   0. tiers S/M/L chosen by a human: small tasks stay cheap, only L gets the full flow
 *   1. clarification with the user (optional `/grill-me`) recorded in prd.md + a code-grounded design.md / implement.md at reviewable granularity
 *   2. mandatory unit tests for every changed Java Service/Controller (JUnit5 + Mockito, Maven multi-module)
 *   3. ONE independent design reviewer (L tier) with a mechanical blocker/resolution check
 *   4. alibaba/open-code-review step with severity-aware triage before commit
 *   5. git pre-commit hook as the last deterministic line of defence
 *
 * Usage (the tool can live anywhere — pass the Trellis project path; no need to copy it into the project):
 *   node trellis-plus.mjs install [<project>] [-u <name>] [--<agent>...] [--agent <name>[,<name>...]] [--dry-run] [--allow-version] [--trellis-pkg <spec>] [--git-init]
 *                                          one command: pinned Trellis init (defaults to --opencode; supports --opencode, --codex, --omp, --pi and other Trellis agent flags) + apply --all + doctor
 *   node trellis-plus.mjs update [<project>] [--dry-run] [--force] [--allow-version] [--allow-downgrade] [--trellis-pkg <spec>]
 *                                          upgrade an installed project: pinned `trellis update --force` + apply (previous options) + doctor;
 *                                          your spec/ tasks/ workspace/ big-question/ .runtime/ .developer .current-task config.yaml .gitignore are kept byte for byte
 *   node trellis-plus.mjs apply  <project> [--dry-run] [--hard-gate] [--patch-plugin] [--tune-context]
 *                                          [--patch-agents] [--git-hook] [--coding-rules] [--all] [--force]
 *                                          (--all includes the coding rules in AGENTS.md; --no-coding-rules leaves them out / removes them)
 *   node trellis-plus.mjs status [<project>] [--all] [--json]
 *                                          workflow progress of the active (in_progress) tasks, read from task.json meta.plus_progress;
 *                                          --all = every task, --json = machine readable
 *   node trellis-plus.mjs doctor <project> [--fix]
 *   node trellis-plus.mjs revert <project> [--purge]
 *   node trellis-plus.mjs -h | --help
 *
 * <project> = the directory that contains .trellis/ (defaults to the current directory; `--root <project>` is accepted as an alias).
 * Run it after `trellis init` / `trellis update`. Platform-specific assets and patches are auto-detected and applied for OpenCode (.opencode/), Codex CLI (.codex/ + .agents/), OMP (.omp/), and Pi (.pi/ + .agents/); other Trellis platforms skip platform-specific assets while keeping .trellis/plus, workflow.md, hard gate, AGENTS.md, and git hook.
 * `--all` = hard gate + plugin patch + agent patch + git hook + coding rules (it rewrites .git/hooks/pre-commit, detected platform agent/extension files, and appends a block to AGENTS.md).
 *
 * apply is idempotent. Re-run it (or `doctor --fix`) after every `trellis update`, because update may
 * replace workflow.md / task.py / plugin files / agent files that this tool patches.
 *
 * Zero dependencies, Node >= 18.
 */
import {
  existsSync, readFileSync, writeFileSync, mkdirSync, readdirSync, statSync, lstatSync, readlinkSync, copyFileSync, rmSync, chmodSync, realpathSync,
} from "node:fs"
import { join, resolve, dirname, relative, sep } from "node:path"
import { createHash } from "node:crypto"
import { spawnSync } from "node:child_process"
import { fileURLToPath } from "node:url"

const HERE = dirname(fileURLToPath(import.meta.url))
const SEMVER_RE = /^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?$/
/** The tool version is NOT hard-coded: package.json (next to this file, always shipped by npm) is the single source. Set by loadToolVersion() in preflight(). */
let TOOL_VERSION = null
/** The Trellis version this release is built and tested against. Single source: package.json -> config.trellisVersion. */
let TRELLIS_PIN = null
let versionWarned = false
function loadToolVersion() {
  const file = join(HERE, "package.json")
  let doc
  try { doc = JSON.parse(readFileSync(file, "utf8")) } catch (e) { log.err(`cannot read the tool version from ${file}: ${e.code === "ENOENT" ? "file not found" : e.message}`); return false }
  if (typeof doc?.version !== "string" || !SEMVER_RE.test(doc.version)) { log.err(`${file}: "version" must be a semver string like 2.1.1 (got ${JSON.stringify(doc?.version)})`); return false }
  TOOL_VERSION = doc.version
  const pin = doc.config?.trellisVersion
  if (typeof pin !== "string" || !SEMVER_RE.test(pin)) { log.err(`${file}: config.trellisVersion must be a semver string (got ${JSON.stringify(pin)})`); return false }
  TRELLIS_PIN = pin
  return true
}
const ASSETS = join(HERE, "assets")

// ───────────── args ─────────────

const argv = process.argv.slice(2)
const HELP = argv.includes("-h") || argv.includes("--help")
const command = argv[0] && !argv[0].startsWith("-") ? argv[0] : "help"
const flag = (n) => argv.includes(`--${n}`)
const opt = (n) => { const i = argv.indexOf(`--${n}`); return i >= 0 && argv[i + 1] && !argv[i + 1].startsWith("-") ? argv[i + 1] : null }
// positional project path: first non-flag token after the command that is not the value of --root
const VALUE_OPTS = new Set(["--root", "--user", "-u", "--trellis-pkg", "--agent"])
const TRELLIS_AGENTS = new Set([
  "cursor", "claude", "opencode", "codex", "kilo", "kiro", "gemini",
  "antigravity", "devin", "windsurf", "qoder", "codebuddy", "copilot",
  "droid", "dsh", "pi", "reasonix", "zcode", "omp", "trae", "grok",
  "kimi", "snow",
])
function parseInstallAgents() {
  const agents = []
  const addRaw = (raw) => {
    const parts = raw.split(",").map((s) => s.trim().toLowerCase())
    if (!parts.length || parts.some((p) => !/^[a-z][a-z0-9-]*$/.test(p))) {
      return `invalid --agent value: ${JSON.stringify(raw)} (expected e.g. codex, claude, opencode)`
    }
    for (const p of parts) if (!agents.includes(p)) agents.push(p)
    return null
  }
  for (let i = 1; i < argv.length; i++) {
    const a = argv[i]
    if (a === "--agent") {
      const next = argv[i + 1]
      if (!next || next.startsWith("-")) return { error: "--agent requires a value (e.g. --agent codex)" }
      const err = addRaw(next)
      if (err) return { error: err }
      i++
    } else if (a.startsWith("--agent=")) {
      const err = addRaw(a.slice("--agent=".length))
      if (err) return { error: err }
    } else if (VALUE_OPTS.has(a)) {
      i++
    } else if (a.startsWith("--")) {
      const name = a.slice(2)
      if (TRELLIS_AGENTS.has(name) && !agents.includes(name)) agents.push(name)
    }
  }
  return { agents: agents.length ? agents : ["opencode"], explicit: agents.length > 0 }
}
const positional = argv.slice(1).filter((a, i, arr) => !a.startsWith("-") && !VALUE_OPTS.has(arr[i - 1]))
const rootArg = opt("root") ?? positional[0] ?? process.cwd()
const ROOT = resolve(rootArg)
const DRY = flag("dry-run")
const FORCE = flag("force")
const NO_RULES = flag("no-coding-rules")
let UPDATING = false // update: a manifest from before the coding rules existed counts as "on"
let ALL = flag("all") || command === "install" // install always applies the full set (update decides in cmdUpdate)
let FORCE_MANAGED = false // update: overwrite trellis-plus managed files (backed up) except under .trellis/spec/

const P = {
  workflow: ".trellis/workflow.md",
  config: ".trellis/config.yaml",
  taskpy: ".trellis/scripts/task.py",
  plusDir: ".trellis/plus",
  manifest: ".trellis/plus/manifest.json",
  backup: ".trellis/plus/backup",
  orig: ".trellis/plus/orig",
  templateHashes: ".trellis/.template-hashes.json",
}

const PLATFORMS = [
  {
    id: "opencode",
    label: "OpenCode",
    dir: ".opencode",
    agentsDir: ".opencode/agents",
    agentFormat: "opencode-md",
    skillsDir: ".opencode/skills",
    commandTarget: (name) => `.opencode/commands/${name}.md`,
    commandFormat: "frontmatter-md",
    patchAgentFiles: {
      implement: ".opencode/agents/trellis-implement.md",
      check: ".opencode/agents/trellis-check.md",
    },
    patchAgentFormat: "md-eof",
    pluginPatch: "opencode-context",
    pluginFile: ".opencode/lib/trellis-context.js",
    injectPluginFile: ".opencode/plugins/inject-subagent-context.js",
  },
  {
    id: "codex",
    label: "Codex CLI",
    dir: ".codex",
    agentsDir: ".codex/agents",
    agentFormat: "codex-toml",
    skillsDir: ".agents/skills",
    commandTarget: (name) => `.agents/skills/${name}/SKILL.md`,
    commandFormat: "skill-md",
    patchAgentFiles: {
      implement: ".codex/agents/trellis-implement.toml",
      check: ".codex/agents/trellis-check.toml",
    },
    patchAgentFormat: "toml-instructions",
    pluginPatch: null,
    pluginFile: null,
  },
  {
    id: "omp",
    label: "OMP",
    dir: ".omp",
    agentsDir: ".omp/agents",
    agentFormat: "omp-md",
    skillsDir: ".omp/skills",
    commandTarget: (name) => `.omp/commands/${name}.md`,
    commandFormat: "frontmatter-md",
    patchAgentFiles: {
      implement: ".omp/agents/trellis-implement.md",
      check: ".omp/agents/trellis-check.md",
    },
    patchAgentFormat: "md-eof",
    pluginPatch: "omp-extension",
    pluginFile: ".omp/extensions/trellis/index.ts",
  },
  {
    id: "pi",
    label: "Pi",
    dir: ".pi",
    agentsDir: ".pi/agents",
    agentFormat: "pi-md",
    skillsDir: ".agents/skills",
    commandTarget: (name) => `.pi/prompts/${name}.md`,
    commandFormat: "plain-md",
    patchAgentFiles: {
      implement: ".pi/agents/trellis-implement.md",
      check: ".pi/agents/trellis-check.md",
    },
    patchAgentFormat: "md-eof",
    pluginPatch: "pi-extension",
    pluginFile: ".pi/extensions/trellis/index.ts",
  },
]

const KEEP_EMPTY_DIRS = new Set([
  ".opencode", ".opencode/skills", ".opencode/agents", ".opencode/commands",
  ".codex", ".codex/agents", ".agents", ".agents/skills",
  ".omp", ".omp/agents", ".omp/skills", ".omp/commands",
  ".pi", ".pi/agents", ".pi/prompts",
  ".trellis", ".trellis/plus", ".trellis/spec", ".trellis/spec/guides",
])

// ───────────── tiny fs layer (dry-run aware) ─────────────

const log = { ok: (m) => console.log(`  ✓ ${m}`), info: (m) => console.log(`  · ${m}`), warn: (m) => console.log(`  ! ${m}`), err: (m) => console.log(`  ✗ ${m}`) }
const abs = (rel) => join(ROOT, rel)
const exists = (rel) => existsSync(abs(rel))
const isPlatformInitialized = (p) =>
  exists(p.dir) && (
    exists(p.patchAgentFiles.implement) ||
    exists(p.patchAgentFiles.check) ||
    (p.pluginFile !== null && exists(p.pluginFile))
  )
const detectPlatforms = () => PLATFORMS.filter(isPlatformInitialized)
const platformNames = (ps) => ps.map((p) => p.label).join(" / ")
const readRel = (rel) => (exists(rel) ? readFileSync(abs(rel), "utf8") : null)
const sha = (s) => createHash("sha256").update(s).digest("hex")
const shaBuf = (b) => createHash("sha256").update(b).digest("hex")
const stamp = new Date().toISOString().replace(/[:.]/g, "-")
const backedUp = new Set()

function writeRel(rel, content) {
  if (DRY) return
  mkdirSync(dirname(abs(rel)), { recursive: true })
  writeFileSync(abs(rel), content)
}
function backup(rel) {
  if (DRY || backedUp.has(rel) || !exists(rel)) return
  const dst = join(abs(P.backup), stamp, rel)
  mkdirSync(dirname(dst), { recursive: true })
  copyFileSync(abs(rel), dst)
  backedUp.add(rel)
}
function walk(dir, base = dir) {
  return readdirSync(dir, { withFileTypes: true }).flatMap((d) => {
    const p = join(dir, d.name)
    return d.isDirectory() ? walk(p, base) : [relative(base, p).split("\\").join("/")]
  })
}
function fileDigest(fullPath) {
  const lst = lstatSync(fullPath)
  if (lst.isSymbolicLink()) return `symlink:${readlinkSync(fullPath)}`
  return shaBuf(readFileSync(fullPath))
}

// ───────────── platform content renderers ─────────────

function parseFrontmatter(raw) {
  const m = raw.match(/^---\r?\n([\s\S]*?)\r?\n---\r?\n?([\s\S]*)$/)
  if (!m) return { fm: "", description: "", body: raw }
  const fm = m[1], body = m[2]
  let description = ""
  const lines = fm.split(/\r?\n/)
  for (let i = 0; i < lines.length; i++) {
    const dm = lines[i].match(/^description\s*:\s*(.*)$/)
    if (!dm) continue
    const val = dm[1].trim()
    if (/^[|>][+-]?$/.test(val)) {
      const parts = []
      for (let j = i + 1; j < lines.length; j++) {
        if (/^[ \t]+\S/.test(lines[j])) parts.push(lines[j].trim())
        else if (lines[j].trim() === "") parts.push("")
        else break
      }
      description = parts.join(" ").replace(/\s+/g, " ").trim()
    } else {
      description = val.replace(/^(['"])([\s\S]*)\1$/, "$2").trim()
    }
    break
  }
  return { fm, description, body }
}

const escapeTomlMultiline = (s) =>
  s.replace(/\\/g, "\\\\").replace(/"{3,}/g, (m) => m.replace(/"/g, (ch, idx) => (idx % 2 === 1 ? '\\"' : ch)))

function renderAgent(name, raw, format) {
  if (format === "opencode-md") return raw
  const { description, body } = parseFrontmatter(raw)
  if (format === "omp-md") {
    return `---\nname: ${name}\ndescription: |\n  ${description}\ntools: read, write, edit, bash, find, search, ast_grep, lsp\nmodel: pi/task\n---\n${body}`
  }
  if (format === "pi-md") {
    return `---\nname: ${name}\ndescription: |\n  ${description}\ntools: read, write, edit, bash, find, grep\n---\n${body}`
  }
  if (format === "codex-toml") {
    return `name = ${JSON.stringify(name)}\ndescription = ${JSON.stringify(description)}\nsandbox_mode = "workspace-write"\n\ndeveloper_instructions = """\n${escapeTomlMultiline(body.trimEnd())}\n"""\n`
  }
  throw new Error(`unknown agent format: ${format}`)
}

function renderCommand(name, raw, format) {
  if (format === "frontmatter-md") return raw
  const { description, body } = parseFrontmatter(raw)
  const cleanBody = body.replace(/^\r?\n+/, "")
  if (format === "plain-md") return cleanBody
  if (format === "skill-md") {
    const skillBody = cleanBody.replace(/Task:\s*\$ARGUMENTS\b/, "Task: the task specified by the user")
    return `---\nname: ${name}\ndescription: ${JSON.stringify(description)}\n---\n\n${skillBody}`
  }
  throw new Error(`unknown command format: ${format}`)
}

// ───────────── managed (new) files ─────────────

/** [{ rel, content, createOnly }] — deduplicated across platforms sharing paths (e.g. .agents/skills/) */
function managedFiles() {
  const byRel = new Map()
  const add = (rel, content, createOnly = false) => {
    if (!byRel.has(rel)) byRel.set(rel, { rel, content, createOnly })
  }
  for (const p of detectPlatforms()) {
    for (const f of walk(join(ASSETS, "agents"))) {
      const name = f.replace(/\.md$/, "")
      const raw = readFileSync(join(ASSETS, "agents", f), "utf8")
      const ext = p.agentFormat === "codex-toml" ? ".toml" : ".md"
      add(`${p.agentsDir}/${name}${ext}`, renderAgent(name, raw, p.agentFormat), false)
    }
    for (const f of walk(join(ASSETS, "skills"))) {
      add(`${p.skillsDir}/${f}`, readFileSync(join(ASSETS, "skills", f), "utf8"), false)
    }
    if (existsSync(join(ASSETS, "commands"))) {
      for (const f of walk(join(ASSETS, "commands"))) {
        const name = f.replace(/\.md$/, "")
        const raw = readFileSync(join(ASSETS, "commands", f), "utf8")
        add(p.commandTarget(name), renderCommand(name, raw, p.commandFormat), false)
      }
    }
  }
  for (const f of walk(join(ASSETS, "spec"))) {
    add(`.trellis/spec/guides/${f}`, readFileSync(join(ASSETS, "spec", f), "utf8"), false)
  }
  for (const f of walk(join(ASSETS, "plus"))) {
    add(`.trellis/plus/${f}`, readFileSync(join(ASSETS, "plus", f), "utf8"), f === "plus.config.json")
  }
  return [...byRel.values()]
}

function loadManifest({ allowCorrupt = false } = {}) {
  if (!exists(P.manifest)) return { files: {}, options: {} }
  const raw = readRel(P.manifest)
  try {
    const doc = JSON.parse(raw)
    if (!doc || typeof doc !== "object" || Array.isArray(doc)) throw new Error("root must be a JSON object")
    if (!doc.files || typeof doc.files !== "object" || Array.isArray(doc.files)) doc.files = {}
    if (!doc.options || typeof doc.options !== "object" || Array.isArray(doc.options)) doc.options = {}
    return doc
  } catch (e) {
    if (allowCorrupt) {
      log.warn(`${P.manifest} is not valid JSON (${e.message}) — continuing without manifest metadata`)
      return { files: {}, options: {} }
    }
    log.err(`${P.manifest} is corrupted or invalid JSON (${e.message}) — refusing to continue so previous options and file tracking are not overwritten. Restore it from git or ${P.backup}/*/protected/${P.manifest}.`)
    return null
  }
}

function cleanPlusNew(rel) {
  const p = rel + ".plus-new"
  if (!exists(p)) return
  if (!DRY) rmSync(abs(p), { force: true })
  log.info(`removed stale ${p}`)
}

function installFiles(manifest) {
  let created = 0, updated = 0, same = 0, kept = 0
  for (const { rel, content, createOnly } of managedFiles()) {
    const cur = readRel(rel)
    if (cur === null) { writeRel(rel, content); manifest.files[rel] = sha(content); created++; log.ok(`created ${rel}`); continue }
    if (cur === content) { manifest.files[rel] = sha(content); cleanPlusNew(rel); same++; continue }
    if (createOnly) { kept++; log.info(`kept ${rel} (project-owned config)`); continue }
    const ours = manifest.files[rel] === sha(cur)
    const forced = FORCE || (FORCE_MANAGED && !rel.startsWith(".trellis/spec/")) // update: overwrite, but never local edits inside spec/
    if (ours || forced) {
      backup(rel); writeRel(rel, content); manifest.files[rel] = sha(content); cleanPlusNew(rel); updated++
      log.ok(`updated ${rel}${forced && !ours ? " (overwrote local edits, backup kept)" : ""}`)
    } else {
      kept++
      writeRel(rel + ".plus-new", content)
      log.warn(`${rel} was edited locally — kept. New version written to ${rel}.plus-new (use --force to overwrite)`)
    }
  }
  pruneObsolete(manifest)
  const plusGitignore = `${P.plusDir}/.gitignore`
  const curIgnore = readRel(plusGitignore)
  if (curIgnore === null) writeRel(plusGitignore, "backup/\norig/\n*.plus-new\n")
  else if (!/^orig\/?$/m.test(curIgnore)) { backup(plusGitignore); writeRel(plusGitignore, (curIgnore.endsWith("\n") ? curIgnore : curIgnore + "\n") + "orig/\n") }
  log.info(`managed files: ${created} created, ${updated} updated, ${same} unchanged, ${kept} kept`)
}

function isPlatformManagedPath(p, rel) {
  const cmdDir = dirname(p.commandTarget("x"))
  return rel.startsWith(`${p.agentsDir}/`) || rel.startsWith(`${p.skillsDir}/`) || rel.startsWith(`${cmdDir}/`)
}

/** Files an older trellis-plus installed that this version no longer ships (v1.1: three reviewers, alignment skill, rubric, alignment template). */
function pruneObsolete(manifest) {
  const current = new Set(managedFiles().map((e) => e.rel))
  const detectedIds = new Set(detectPlatforms().map((p) => p.id))
  let removed = 0
  for (const rel of Object.keys(manifest.files)) {
    if (current.has(rel)) continue
    const cur = readRel(rel)
    if (cur === null) { delete manifest.files[rel]; continue }
    const keptPlatform = PLATFORMS.find((p) => !detectedIds.has(p.id) && exists(p.dir) && isPlatformManagedPath(p, rel))
    if (keptPlatform) {
      log.warn(`kept ${rel} (${keptPlatform.dir}/ exists, though its entry files were not detected — skipping prune to avoid accidental deletion)`)
      continue
    }
    if (manifest.files[rel] === sha(cur) || FORCE) {
      backup(rel)
      if (!DRY) { rmSync(abs(rel)); pruneEmptyDirs(dirname(rel)) }
      delete manifest.files[rel]
      removed++
      log.ok(`removed obsolete ${rel}`)
    } else log.warn(`obsolete ${rel} was edited locally — kept (delete it by hand or use --force)`)
  }
  if (removed) log.info(`${removed} obsolete file(s) from an older trellis-plus removed (copies in ${P.backup}/${stamp}/)`)
}
function pruneEmptyDirs(relDir) {
  for (let d = relDir; d && d !== "." && !KEEP_EMPTY_DIRS.has(d); d = dirname(d)) {
    try { if (readdirSync(abs(d)).length === 0) rmSync(abs(d), { recursive: true }); else break } catch { break }
  }
}

// ───────────── workflow.md patches ─────────────

const BEGIN = (n) => `<!-- trellis-plus:begin:${n} -->`
const END = (n) => `<!-- trellis-plus:end:${n} -->`
const blockRe = (n) => new RegExp(`${BEGIN(n)}[\\s\\S]*?${END(n)}\\n\\n`)

// Per-turn text: each [plus] line is injected on EVERY turn, so keep the lines of one block under ~400 characters in total.
const BREADCRUMBS = {
  planning: [
    "[plus] Bug fix: `node ./.trellis/plus/gate.mjs flow <TASK_DIR> bugfix --from <src>` (skill plus-bugfix). Else tier first: `gate.mjs tier <TASK_DIR> S|M|L --reason \"…\"` (user chooses). Overrides trellis-brainstorm: no design/implement now (1.6). M/L: /grill-me (skip if absent), D<n> in prd.md (or `无：原因`), `gate.mjs align`; 1.6 `lint-plan`; L: 1.7 review. `gate.mjs status <TASK_DIR>` = next.",
  ],
  in_progress: [
    "[plus] After trellis-check: 2.4 `node ./.trellis/plus/gate.mjs test --task <TASK_DIR> --run`, then 2.5 `gate.mjs ocr --task <TASK_DIR> --run`. List findings + proposed fixes, edit only after the user confirms; triage each (critical/high: fix, or false-positive with `path:line`); rerun only to verify critical/high fixes (max 2; no --force without the user). Commit: the git hook re-checks.",
  ],
}

const OPTIONAL_BREADCRUMBS = {
  "planning-inline": BREADCRUMBS.planning,
  "in_progress-inline": BREADCRUMBS.in_progress,
}

function locateBefore(lines, headingRe) {
  const h = lines.findIndex((l) => headingRe.test(l))
  if (h < 0) return -1
  for (let i = h - 1; i >= 0 && i >= h - 6; i--) if (lines[i].trim() === "---") return i
  return -1
}

function patchWorkflow() {
  let text = readRel(P.workflow)
  if (text === null) { log.err(`${P.workflow} not found`); return false }
  const orig = text
  const blocks = [
    ["index", "index.md", (lines) => lines.findIndex((l) => l.startsWith("<!-- Per-turn breadcrumb: shown when there is no active task"))],
    ["phase1", "phase1.md", (lines) => locateBefore(lines, /^## Phase 2: Execute\s*$/)],
    ["phase2", "phase2.md", (lines) => locateBefore(lines, /^## Phase 3: Finish\s*$/)],
  ]
  for (const [name, file, locate] of blocks) {
    const body = readFileSync(join(ASSETS, "workflow", file), "utf8").trimEnd()
    const block = `${BEGIN(name)}\n${body}\n${END(name)}\n\n`
    if (blockRe(name).test(text)) { text = text.replace(blockRe(name), () => block); continue }
    const lines = text.split("\n")
    const idx = locate(lines)
    if (idx < 0) { log.err(`workflow.md anchor for block "${name}" not found — upstream structure changed; aborting workflow patch`); return false }
    const offset = lines.slice(0, idx).reduce((n, l) => n + l.length + 1, 0)
    text = text.slice(0, offset) + block + text.slice(offset)
  }
  const injectBreadcrumb = (status, lines, required) => {
    const re = new RegExp(`(\\[workflow-state:${status}\\]\\n)([\\s\\S]*?)(\\n\\s*\\[/workflow-state:${status}\\])`)
    if (!re.test(text)) {
      if (required) { log.err(`[workflow-state:${status}] block not found — cannot add breadcrumb`); return false }
      return true
    }
    text = text.replace(re, (_m, open, body, close) => {
      const kept = body.split("\n").filter((l) => !l.startsWith("[plus] ")).join("\n")
      return `${open}${kept}\n${lines.join("\n")}${close}`
    })
    return true
  }
  for (const [status, lines] of Object.entries(BREADCRUMBS)) if (!injectBreadcrumb(status, lines, true)) return false
  for (const [status, lines] of Object.entries(OPTIONAL_BREADCRUMBS)) injectBreadcrumb(status, lines, false)
  if (text === orig) { log.info("workflow.md already up to date"); return true }
  backup(P.workflow); writeRel(P.workflow, text); log.ok("workflow.md patched (3 blocks + planning / in_progress breadcrumbs)")
  return true
}

function unpatchWorkflow() {
  let text = readRel(P.workflow)
  if (text === null) return
  const orig = text
  for (const n of ["index", "phase1", "phase2"]) text = text.replace(blockRe(n), "")
  text = text.replace(/\n\[plus\] [^\n]*/g, "")
  if (text !== orig) { backup(P.workflow); writeRel(P.workflow, text); log.ok("workflow.md restored") }
}

// ───────────── optional patches ─────────────

const TASKPY_BLOCK = `    # trellis-plus:begin hard-gate
    import os as _plus_os, shutil as _plus_shutil, subprocess as _plus_sp
    _plus_gate = repo_root / ".trellis" / "plus" / "gate.mjs"
    if _plus_gate.is_file() and not _plus_os.environ.get("TRELLIS_PLUS_SKIP_GATE"):
        _plus_node = _plus_shutil.which("node")
        if _plus_node is None:
            print(colored("Warning: trellis-plus pre-start gate skipped (node not found)", Colors.YELLOW))
        elif _plus_sp.run([_plus_node, str(_plus_gate), "pre-start", str(full_path)]).returncode != 0:
            print(colored("Error: trellis-plus pre-start gate failed (tier gates: align / lint-plan / design review, or bug-plan).", Colors.RED))
            print("Fix the problems above. Deliberate bypass: TRELLIS_PLUS_SKIP_GATE=1 task.py start ...")
            return 1
    # trellis-plus:end hard-gate

`
const TASKPY_RE = /    # trellis-plus:begin hard-gate[\s\S]*?# trellis-plus:end hard-gate\n\n/
const TASKPY_ANCHOR = "    # Context-manifest gate (#573)"

function patchTaskPy() {
  const text = readRel(P.taskpy)
  if (text === null) { log.err(`${P.taskpy} not found`); return false }
  if (TASKPY_RE.test(text)) { writeIf(P.taskpy, text.replace(TASKPY_RE, () => TASKPY_BLOCK)); return true }
  const i = text.indexOf(TASKPY_ANCHOR)
  if (i < 0) { log.err("task.py anchor `# Context-manifest gate (#573)` not found — upstream changed; hard gate NOT installed"); return false }
  writeIf(P.taskpy, text.slice(0, i) + TASKPY_BLOCK + text.slice(i))
  log.ok("task.py: `start` now runs the pre-start gate (hard gate)")
  return true
}
const unpatchTaskPy = () => { const t = readRel(P.taskpy); if (t && TASKPY_RE.test(t)) { writeIf(P.taskpy, t.replace(TASKPY_RE, "")); log.ok("task.py restored") } }

const CTX_ORIG = "const TRELLIS_SUBAGENT_RE = /^trellis-(implement|check|research)$/"
const CTX_V11 = "const TRELLIS_SUBAGENT_RE = /^(?:trellis-(?:implement|check|research)|plus-(?:design-accuracy|req-coverage|impact-analysis))$/ // trellis-plus"
const CTX_NEW = "const TRELLIS_SUBAGENT_RE = /^(?:trellis-(?:implement|check|research)|plus-design-reviewer)$/ // trellis-plus"

const OMP_TYPE_ORIG = 'type AgentType = "trellis-implement" | "trellis-check" | "trellis-research" | null;'
const OMP_TYPE_NEW = 'type AgentType = "trellis-implement" | "trellis-check" | "trellis-research" | "plus-design-reviewer" | null; // trellis-plus'
const OMP_JSONL_ORIG = 'if (agentType === "trellis-research") return [];'
const OMP_JSONL_NEW = 'if (agentType === "trellis-research" || agentType === "plus-design-reviewer") return []; // trellis-plus'
const OMP_SET_ORIG = 'const TRELLIS_AGENTS = new Set(["trellis-implement", "trellis-check", "trellis-research"]);'
const OMP_SET_NEW = 'const TRELLIS_AGENTS = new Set(["trellis-implement", "trellis-check", "trellis-research", "plus-design-reviewer"]); // trellis-plus'

const PI_NORM_ORIG = 'return name.startsWith("trellis-") ? name : `trellis-${name}`;'
const PI_NORM_NEW = 'return name.startsWith("trellis-") || name === "plus-design-reviewer" ? name : `trellis-${name}`; // trellis-plus'

const OPENCODE_INJECT_ASSET = () => readFileSync(join(ASSETS, "patches", "opencode-inject-subagent-context.js"), "utf8")
const origRel = (rel) => `${P.orig}/${rel}`

function readTemplateHash(rel) {
  const raw = readRel(P.templateHashes)
  if (!raw) return null
  try {
    const h = JSON.parse(raw)?.hashes?.[rel]
    return typeof h === "string" && h ? h : null
  } catch {
    return null
  }
}

function patchOpenCodeInjectPlugin(rel, manifest) {
  if (!exists(rel)) { log.err(`${rel} not found`); return false }
  const desired = OPENCODE_INJECT_ASSET()
  const desiredHash = sha(desired)
  const curBuf = readFileSync(abs(rel))
  const cur = curBuf.toString("utf8")
  if (cur === desired) {
    if (manifest) manifest.pluginInjectSha = desiredHash
    return true
  }
  const curHash = shaBuf(curBuf)
  const upstreamHash = readTemplateHash(rel)
  const isUpstream = upstreamHash !== null && curHash === upstreamHash
  const isPrevOurs = Boolean(manifest?.pluginInjectSha && curHash === manifest.pluginInjectSha)
  if (!isUpstream && !isPrevOurs && !FORCE) {
    const exp = upstreamHash ? upstreamHash.slice(0, 12) : "missing in .template-hashes.json"
    log.err(`${rel}: hash mismatch (expected upstream ${exp}, got ${curHash.slice(0, 12)}) — locally edited or upstream changed; plugin NOT replaced (use --force to overwrite)`)
    return false
  }
  if (isUpstream) {
    if (!DRY) {
      const dst = abs(origRel(rel))
      const sameOrig = existsSync(dst) && shaBuf(readFileSync(dst)) === curHash
      if (!sameOrig) {
        mkdirSync(dirname(dst), { recursive: true })
        copyFileSync(abs(rel), dst)
      }
    }
  } else if (isPrevOurs && !exists(origRel(rel))) {
    log.warn(`${rel}: upstream backup missing in ${origRel(rel)} — NOT saving the previous trellis-plus patch as upstream original (if you revert later, run \`trellis update\` to restore upstream)`)
  }
  writeIf(rel, desired)
  if (manifest) manifest.pluginInjectSha = desiredHash
  if (!isUpstream && !isPrevOurs) {
    const origNote = exists(origRel(rel)) ? `; existing upstream copy kept in ${origRel(rel)}` : ""
    log.warn(`${rel}: replaced with --force (previous copy backed up in ${P.backup}/${stamp}/${rel}${origNote})`)
  } else log.ok(`${rel}: subagent context moved to child-session transform (+ plus-design-reviewer artifacts)`)
  return true
}

function patchOnePlugin(p, manifest) {
  if (!p.pluginPatch || !p.pluginFile) return true
  const t = readRel(p.pluginFile)
  if (t === null) { log.err(`${p.pluginFile} not found`); return false }
  if (p.pluginPatch === "opencode-context") {
    let ctxOk = false
    if (t.includes(CTX_NEW)) ctxOk = true
    else if (t.includes(CTX_V11)) { writeIf(p.pluginFile, t.replace(CTX_V11, CTX_NEW)); log.ok("trellis-context.js: v1.1 reviewer pattern upgraded to plus-design-reviewer"); ctxOk = true }
    else if (!t.includes(CTX_ORIG)) { log.err("trellis-context.js: TRELLIS_SUBAGENT_RE line not found — upstream changed; plugin NOT patched"); ctxOk = false }
    else { writeIf(p.pluginFile, t.replace(CTX_ORIG, CTX_NEW)); log.ok("trellis-context.js: plus reviewers excluded from the per-turn breadcrumb"); ctxOk = true }
    const injectOk = p.injectPluginFile ? patchOpenCodeInjectPlugin(p.injectPluginFile, manifest) : true
    return ctxOk && injectOk
  }
  if (p.pluginPatch === "omp-extension") {
    let nt = t
    const pairs = [[OMP_TYPE_ORIG, OMP_TYPE_NEW, "AgentType"], [OMP_JSONL_ORIG, OMP_JSONL_NEW, "taskContextJsonlNames"], [OMP_SET_ORIG, OMP_SET_NEW, "TRELLIS_AGENTS"]]
    for (const [orig, next, label] of pairs) {
      if (nt.includes(next)) continue
      if (!nt.includes(orig)) { log.err(`${p.pluginFile}: ${label} anchor not found — upstream changed; OMP extension NOT patched`); return false }
      nt = nt.replace(orig, next)
    }
    if (nt !== t) { writeIf(p.pluginFile, nt); log.ok(`${p.pluginFile}: plus-design-reviewer recognized as pull-based subagent`) }
    return true
  }
  if (p.pluginPatch === "pi-extension") {
    if (t.includes(PI_NORM_NEW)) return true
    if (!t.includes(PI_NORM_ORIG)) { log.err(`${p.pluginFile}: normalizeAgent anchor not found — upstream changed; Pi extension NOT patched`); return false }
    writeIf(p.pluginFile, t.replace(PI_NORM_ORIG, PI_NORM_NEW))
    log.ok(`${p.pluginFile}: normalizeAgent allows plus-design-reviewer`)
    return true
  }
  return true
}

function pluginProblemsFor(p) {
  const out = []
  if (!p.pluginPatch || !p.pluginFile) return out
  const t = readRel(p.pluginFile) ?? ""
  if (p.pluginPatch === "opencode-context") {
    if (!t.includes(CTX_NEW)) out.push(`${p.pluginFile} patch missing`)
    if (p.injectPluginFile && readRel(p.injectPluginFile) !== OPENCODE_INJECT_ASSET()) out.push(`${p.injectPluginFile} patch missing or outdated`)
  } else if (p.pluginPatch === "omp-extension") {
    if (!(t.includes(OMP_TYPE_NEW) && t.includes(OMP_JSONL_NEW) && t.includes(OMP_SET_NEW))) out.push(`${p.pluginFile} patch missing`)
  } else if (p.pluginPatch === "pi-extension") {
    if (!t.includes(PI_NORM_NEW)) out.push(`${p.pluginFile} patch missing`)
  }
  return out
}

function patchPlugins(platforms = detectPlatforms(), manifest = null) {
  let good = true
  for (const p of platforms) {
    if (p.pluginPatch) good = patchOnePlugin(p, manifest) && good
  }
  return good
}

function unpatchPlugins(manifest = null) {
  for (const p of PLATFORMS) {
    if (!p.pluginPatch || !p.pluginFile) continue
    const t = readRel(p.pluginFile)
    if (t !== null) {
      let nt = t
      if (p.pluginPatch === "opencode-context") nt = nt.replace(CTX_NEW, CTX_ORIG).replace(CTX_V11, CTX_ORIG)
      else if (p.pluginPatch === "omp-extension") nt = nt.replace(OMP_TYPE_NEW, OMP_TYPE_ORIG).replace(OMP_JSONL_NEW, OMP_JSONL_ORIG).replace(OMP_SET_NEW, OMP_SET_ORIG)
      else if (p.pluginPatch === "pi-extension") nt = nt.replace(PI_NORM_NEW, PI_NORM_ORIG)
      if (nt !== t) { writeIf(p.pluginFile, nt); log.ok(`${p.pluginFile} restored`) }
    }
    if (p.injectPluginFile) {
      const orig = origRel(p.injectPluginFile)
      if (exists(orig)) {
        const origContent = readFileSync(abs(orig))
        if (!DRY) {
          backup(p.injectPluginFile)
          mkdirSync(dirname(abs(p.injectPluginFile)), { recursive: true })
          writeFileSync(abs(p.injectPluginFile), origContent)
          rmSync(abs(orig), { force: true })
          pruneEmptyDirs(dirname(orig))
        }
        log.ok(`${p.injectPluginFile} restored`)
      } else if (exists(p.injectPluginFile)) {
        const curBuf = readFileSync(abs(p.injectPluginFile))
        const curSha = shaBuf(curBuf)
        const isPatched = Boolean(manifest?.pluginInjectSha && curSha === manifest.pluginInjectSha) || curBuf.toString("utf8").includes("trellis-plus OpenCode patch")
        if (isPatched) log.warn(`${p.injectPluginFile}: backup missing in ${orig} — cannot restore upstream automatically (run \`npx @mindfoldhq/trellis@${TRELLIS_PIN ?? "0.6.17"} update\` or copy it from .trellis/.backup-*)`)
      }
    }
  }
}

const CFG_BLOCK = `# trellis-plus:begin context-injection
context_injection:
  max_file_bytes: 32768
  max_artifact_bytes: 131072   # detailed design.md / implement.md need more than the 64 KB default
  max_total_bytes: 262144
# trellis-plus:end context-injection
`
const CFG_RE = /\n# trellis-plus:begin context-injection[\s\S]*?# trellis-plus:end context-injection\n/

function patchConfig(opts = {}) {
  const t = readRel(P.config)
  if (t === null) { log.err(`${P.config} not found`); return false }
  if (!opts.patchPlugin) log.warn("config.yaml: --tune-context raises max_total_bytes to 256 KB — without --patch-plugin this accumulates in parent session history")
  if (CFG_RE.test(t)) { writeIf(P.config, t.replace(CFG_RE, () => "\n" + CFG_BLOCK)); return true }
  if (/^context_injection\s*:/m.test(t)) { log.warn("config.yaml already has an active context_injection section — left untouched"); return false }
  writeIf(P.config, (t.endsWith("\n") ? t : t + "\n") + "\n" + CFG_BLOCK)
  log.ok(`config.yaml: context_injection limits raised${opts.patchPlugin ? " (child-session only with --patch-plugin)" : ""}`)
  return true
}
const unpatchConfig = () => { const t = readRel(P.config); if (t && CFG_RE.test(t)) { writeIf(P.config, t.replace(CFG_RE, "")); log.ok("config.yaml restored") } }

function writeIf(rel, content) {
  if (readRel(rel) === content) return
  backup(rel); writeRel(rel, content)
}

// ───────────── agent prompts: mandatory-unit-test block (--patch-agents) ─────────────

const AGENT_RE = new RegExp(`\\n${BEGIN("agent")}\\n[\\s\\S]*?\\n${END("agent")}\\n`)
const agentBlock = (kind, escapeToml = false) => {
  const raw = readFileSync(join(ASSETS, "patches", `agent-${kind}.md`), "utf8").trimEnd()
  return `\n${BEGIN("agent")}\n${escapeToml ? escapeTomlMultiline(raw) : raw}\n${END("agent")}\n`
}

/** Appends a managed block to the END of Markdown agents, or inside developer_instructions = """...""" for Codex TOML agents, so revert is byte-exact. */
function patchAgents(platforms = detectPlatforms()) {
  let good = true
  for (const p of platforms) {
    const isToml = p.patchAgentFormat === "toml-instructions"
    for (const [kind, rel] of Object.entries(p.patchAgentFiles)) {
      const t = readRel(rel)
      if (t === null) { log.err(`${rel} not found — agent patch skipped for it`); good = false; continue }
      const block = agentBlock(kind, isToml)
      if (isToml) {
        const openMatch = t.match(/^developer_instructions\s*=\s*"""\r?\n/m)
        if (!openMatch) { log.err(`${rel}: developer_instructions = """ anchor not found — refusing to patch (upstream changed?)`); good = false; continue }
        const openEnd = openMatch.index + openMatch[0].length
        const rest = t.slice(openEnd)
        const closeMatch = rest.match(/\r?\n"""(?=[ \t]*(?:\r?\n|$))/)
        if (!closeMatch) { log.err(`${rel}: closing """ for developer_instructions not found — refusing to patch`); good = false; continue }
        if (AGENT_RE.test(t)) {
          const nt = t.replace(AGENT_RE, () => block)
          if (nt !== t) { writeIf(rel, nt); log.ok(`${rel}: plus block updated`) }
          continue
        }
        const insertAt = openEnd + closeMatch.index + (closeMatch[0].startsWith("\r\n") ? 2 : 1)
        writeIf(rel, t.slice(0, insertAt) + block + t.slice(insertAt))
        log.ok(`${rel}: plus block added`)
      } else {
        if (!t.startsWith("---")) { log.err(`${rel} has no frontmatter — refusing to patch (upstream changed?)`); good = false; continue }
        if (AGENT_RE.test(t)) {
          const nt = t.replace(AGENT_RE, () => block)
          if (nt !== t) { writeIf(rel, nt); log.ok(`${rel}: plus block updated`) }
          continue
        }
        writeIf(rel, t + block)
        log.ok(`${rel}: plus block added`)
      }
    }
  }
  return good
}
const agentsPatchedFor = (p) => Object.values(p.patchAgentFiles).every((rel) => AGENT_RE.test(readRel(rel) ?? ""))
function unpatchAgents() {
  for (const p of PLATFORMS) {
    for (const rel of Object.values(p.patchAgentFiles)) {
      const t = readRel(rel)
      if (t && AGENT_RE.test(t)) { writeIf(rel, t.replace(AGENT_RE, "")); log.ok(`${rel} restored`) }
    }
  }
}

// ───────────── coding rules in AGENTS.md (--coding-rules, part of --all) ─────────────

const RULES_FILE = "AGENTS.md"
const RULES_RE = new RegExp(`(?:\\r?\\n)?${BEGIN("rules")}\\r?\\n[\\s\\S]*?\\r?\\n${END("rules")}\\r?\\n?`)
const rulesBody = () => `${BEGIN("rules")}\n${readFileSync(join(ASSETS, "patches", "agents-md-rules.md"), "utf8").trimEnd()}\n${END("rules")}\n`

/** Appends (or refreshes) a managed block at the END of AGENTS.md, outside Trellis's own block, so `trellis update` leaves it alone and revert is byte-exact. */
function patchRules(manifest) {
  const t = readRel(RULES_FILE)
  if (t === null) { writeRel(RULES_FILE, rulesBody()); manifest.createdAgentsMd = true; log.ok(`${RULES_FILE} created with the coding rules`); return true }
  const nl = t.includes("\r\n") ? "\r\n" : "\n"
  const body = rulesBody().replace(/\n/g, nl)
  if (RULES_RE.test(t)) {
    const nt = t.replace(RULES_RE, (_m, offset) => (offset === 0 ? body : nl + body))
    if (nt !== t) { writeIf(RULES_FILE, nt); log.ok(`${RULES_FILE}: coding rules updated`) }
    return true
  }
  writeIf(RULES_FILE, (t.endsWith("\n") ? t : t + nl) + nl + body)
  log.ok(`${RULES_FILE}: coding rules added`)
  return true
}
const rulesPatched = () => (readRel(RULES_FILE) ?? "").replace(/\r\n/g, "\n").includes(rulesBody())
function unpatchRules(manifest) {
  const t = readRel(RULES_FILE)
  if (t === null || !RULES_RE.test(t)) return
  const nt = t.replace(RULES_RE, "")
  if (manifest?.createdAgentsMd && nt.trim() === "") { if (!DRY) rmSync(abs(RULES_FILE)); log.ok(`${RULES_FILE} removed (trellis-plus had created it)`); return }
  writeIf(RULES_FILE, nt); log.ok(`${RULES_FILE}: coding rules removed`)
}

// ───────────── git pre-commit hook (--git-hook) ─────────────

const HOOK_BEGIN = "# >>> trellis-plus >>>"
const HOOK_END = "# <<< trellis-plus <<<"
const HOOK_RE = new RegExp(`${HOOK_BEGIN}[\\s\\S]*?${HOOK_END}\\n`)
const SH_SHEBANG = /^#!\s*(?:\/usr\/bin\/env\s+(?:-S\s+)?|\/(?:usr\/)?(?:local\/)?bin\/)(?:ba|da|z)?sh\b/
const shEsc = (v) => v.replace(/(["$`\\])/g, "\\$1")

function hookBlock(rel) {
  const gate = shEsc((rel ? rel + "/" : "") + ".trellis/plus/gate.mjs")
  return `${HOOK_BEGIN}
# Installed by trellis-plus. One-off bypass: TRELLIS_PLUS_SKIP_GATE=1 git commit …   (or git commit --no-verify)
if [ -z "$TRELLIS_PLUS_SKIP_GATE" ] && command -v node >/dev/null 2>&1 && [ -f "${gate}" ]; then
  node "${gate}" pre-commit --hook || exit 1
fi
${HOOK_END}
`
}

/** hooks dir (worktree / core.hooksPath aware) and the project's path relative to the repository top. null = not a git repo. */
function gitInfo() {
  const g = (...a) => spawnSync("git", ["-C", ROOT, ...a], { encoding: "utf8" })
  const top = g("rev-parse", "--show-toplevel")
  const hp = g("rev-parse", "--git-path", "hooks")
  if (top.error || top.status !== 0 || hp.status !== 0) return null
  const rel = relative(realpathSync(top.stdout.trim()), realpathSync(ROOT)).split(sep).join("/")
  return { hooksDir: resolve(ROOT, hp.stdout.trim()), rel }
}

function backupAbs(file, label) {
  if (DRY || !existsSync(file)) return
  const dst = join(abs(P.backup), stamp, label)
  mkdirSync(dirname(dst), { recursive: true })
  copyFileSync(file, dst)
}

/** Returns true unless something went wrong; "not a git repo" and "foreign hook language" are warnings, not failures. */
function installHook(manifest) {
  const gi = gitInfo()
  if (!gi) { log.warn("not a git repository — git hook skipped"); return true }
  const file = join(gi.hooksDir, "pre-commit")
  const block = hookBlock(gi.rel)
  const cur = existsSync(file) ? readFileSync(file, "utf8") : null
  const write = (content, created) => {
    if (DRY) return
    mkdirSync(gi.hooksDir, { recursive: true })
    writeFileSync(file, content)
    chmodSync(file, 0o755)
    if (created !== undefined) manifest.hookCreated = created
  }
  if (cur === null) { write(`#!/bin/sh\n${block}`, true); log.ok(`git hook created: ${file}`); return true }
  if (HOOK_RE.test(cur)) {
    const nt = cur.replace(HOOK_RE, () => block)
    if (nt !== cur) { backupAbs(file, ".git-hooks/pre-commit"); write(nt); log.ok("git hook updated") }
    return true
  }
  const first = cur.split("\n", 1)[0]
  if (first.startsWith("#!") && !SH_SHEBANG.test(first)) {
    log.warn(`existing pre-commit hook is not a shell script (${first}) — NOT modified. Call it yourself from that hook: node ${gi.rel ? gi.rel + "/" : ""}.trellis/plus/gate.mjs pre-commit --hook`)
    return true
  }
  backupAbs(file, ".git-hooks/pre-commit")
  let nt
  if (first.startsWith("#!")) { const i = cur.indexOf("\n"); nt = i < 0 ? `${cur}\n${block}` : cur.slice(0, i + 1) + block + cur.slice(i + 1) } // right after the shebang: a trailing `exit 0` would hide it
  else nt = block + cur
  write(nt, false)
  log.ok(`git hook: trellis-plus block added to the existing pre-commit hook (${file})`)
  return true
}

function uninstallHook(manifest) {
  const gi = gitInfo()
  if (!gi) return
  const file = join(gi.hooksDir, "pre-commit")
  const cur = existsSync(file) ? readFileSync(file, "utf8") : null
  if (cur === null || !HOOK_RE.test(cur)) return
  backupAbs(file, ".git-hooks/pre-commit")
  const nt = cur.replace(HOOK_RE, "")
  if (manifest.hookCreated && /^(?:#![^\n]*\n)?\s*$/.test(nt)) { if (!DRY) rmSync(file); log.ok("git hook removed (it was created by trellis-plus)") }
  else { if (!DRY) writeFileSync(file, nt); log.ok("git hook block removed") }
}

/** doctor: "ok" | "missing" | "foreign" (an existing non-shell hook we must not touch) | "norepo" */
function hookState() {
  const gi = gitInfo()
  if (!gi) return "norepo"
  const file = join(gi.hooksDir, "pre-commit")
  if (!existsSync(file)) return "missing"
  const cur = readFileSync(file, "utf8")
  if (HOOK_RE.test(cur)) return cur.includes(hookBlock(gi.rel)) && exists(".trellis/plus/gate.mjs") ? "ok" : "missing"
  const first = cur.split("\n", 1)[0]
  return first.startsWith("#!") && !SH_SHEBANG.test(first) ? "foreign" : "missing"
}

// ───────────── commands ─────────────

function preflight() {
  if (!loadToolVersion()) return false
  let ok = true
  if (!existsSync(ROOT) || !statSync(ROOT).isDirectory()) { log.err(`project path does not exist or is not a directory: ${ROOT}`); return false }
  if (Number(process.versions.node.split(".")[0]) < 18) { log.err(`Node ${process.versions.node} < 18`); ok = false }
  if (!exists(P.workflow) || !exists(".trellis/scripts/task.py")) { log.err(`${ROOT} is not a Trellis project (run \`trellis init\` first)`); ok = false }
  const platforms = detectPlatforms()
  if (platforms.length) log.info(`platforms: ${platformNames(platforms)}`)
  else log.info("no supported platform directory detected (.opencode/, .codex/, .omp/, .pi/) — platform-specific assets and patches will be skipped")
  const ver = (readRel(".trellis/.version") ?? "").trim()
  log.info(`project: ${ROOT}  (trellis ${ver || "?"}, trellis-plus ${TOOL_VERSION})`)
  if (ver && ver !== TRELLIS_PIN && !versionWarned) { versionWarned = true; log.warn(`this trellis-plus is tested with Trellis ${TRELLIS_PIN}, the project has ${ver}: patch anchors may not match (a missing anchor aborts that patch with an error)`) }
  const ocr = spawnSync("ocr", ["--version"], { encoding: "utf8" })
  if (ocr.error) log.info("`ocr` not found — step 2.5 will use delegation mode (the coding agent reviews the code itself); with ocr installed the gate runs `ocr llm test` first")
  const git = spawnSync("git", ["--version"], { encoding: "utf8" })
  if (git.error) log.warn("git not found")
  return ok
}

function replaceTopLevelJsonString(cur, targetKey, newValue) {
  let i = 0
  const n = cur.length
  const skipWs = () => { while (i < n && /\s/.test(cur[i])) i++ }
  const readStr = () => {
    const start = i
    if (cur[i] !== '"') return null
    i++
    while (i < n) {
      if (cur[i] === "\\") { i += 2; continue }
      if (cur[i] === '"') { i++; return { start, end: i, value: JSON.parse(cur.slice(start, i)) } }
      i++
    }
    return null
  }
  const skipValue = () => {
    skipWs()
    const ch = cur[i]
    if (ch === '"') return readStr() !== null
    if (ch === "{" || ch === "[") {
      const close = ch === "{" ? "}" : "]"
      let depth = 1
      i++
      while (i < n && depth > 0) {
        if (cur[i] === '"') { if (!readStr()) return false; continue }
        if (cur[i] === ch) depth++
        else if (cur[i] === close) depth--
        i++
      }
      return depth === 0
    }
    while (i < n && !/[\s,}\]]/.test(cur[i])) i++
    return true
  }
  skipWs()
  if (cur[i] !== "{") return null
  i++
  while (i < n) {
    skipWs()
    if (cur[i] === "}") return null
    const key = readStr()
    if (!key) return null
    skipWs()
    if (cur[i] !== ":") return null
    i++
    skipWs()
    if (key.value === targetKey) {
      const val = readStr()
      if (!val) return null
      return cur.slice(0, val.start) + JSON.stringify(newValue) + cur.slice(val.end)
    }
    if (!skipValue()) return null
    skipWs()
    if (cur[i] === ",") i++
    else if (cur[i] !== "}") return null
  }
  return null
}

/** plus.config.json is project-owned: apply only (re)writes its top-level `version` key, text-level, so every other key and the layout stay as the user left them. */
function stampVersion() {
  const rel = `${P.plusDir}/plus.config.json`
  const cur = readRel(rel)
  if (cur === null) return
  let doc
  try { doc = JSON.parse(cur) } catch { log.warn(`${rel} is not valid JSON — version not stamped`); return }
  if (doc && doc.version === TOOL_VERSION) return
  const replacedTop = typeof doc?.version === "string" ? replaceTopLevelJsonString(cur, "version", TOOL_VERSION) : null
  let next = replacedTop !== null ? replacedTop : /^\{[ \t]*\r?\n/.test(cur) ? cur.replace(/^\{[ \t]*\r?\n/, `{\n  "version": "${TOOL_VERSION}",\n`) : cur.replace(/^\{/, `{\n  "version": "${TOOL_VERSION}",`)
  try { if (JSON.parse(next).version !== TOOL_VERSION) throw new Error("x") } catch { next = JSON.stringify({ version: TOOL_VERSION, ...doc }, null, 2) + "\n" }
  writeIf(rel, next)
  log.ok(`${rel}: version ${TOOL_VERSION}${doc?.version ? ` (was ${doc.version})` : ""}`)
}

function cmdApply() {
  console.log(`trellis-plus apply${DRY ? " (dry-run)" : ""}`)
  if (!preflight()) return 2
  const manifest = loadManifest()
  if (!manifest) return 2
  const prev = manifest.options ?? {}
  if (opt("align-skill")) log.warn("--align-skill is gone in v2: clarification uses /grill-me when you have it (optional, skipped if not installed); the option is ignored")
  const opts = {
    hardGate: ALL || flag("hard-gate") || !!prev.hardGate,
    patchPlugin: ALL || flag("patch-plugin") || !!prev.patchPlugin,
    tuneContext: flag("tune-context") || !!prev.tuneContext, // not part of --all: v2 documents (<= 60 KB together) fit the default injection limits
    patchAgents: ALL || flag("patch-agents") || !!prev.patchAgents,
    gitHook: ALL || flag("git-hook") || !!prev.gitHook,
    codingRules: !NO_RULES && (ALL || flag("coding-rules") || prev.codingRules === true || (UPDATING && prev.codingRules === undefined)),
  }
  const platforms = detectPlatforms()
  installFiles(manifest)
  stampVersion()
  let good = patchWorkflow()
  if (opts.hardGate) good = patchTaskPy() && good; else if (exists(P.taskpy)) log.info("hard gate not enabled (add --hard-gate to make `task.py start` enforce the tier gates)")
  if (opts.patchPlugin) {
    const withPlugin = platforms.filter((p) => p.pluginPatch)
    if (withPlugin.length) good = patchPlugins(withPlugin, manifest) && good
    else log.info("plugin / extension patch skipped (no detected platform requires it)")
  }
  if (opts.tuneContext) good = patchConfig(opts) && good
  if (opts.patchAgents) {
    if (platforms.length) good = patchAgents(platforms) && good
    else log.info("agent prompts patch skipped (no supported platform detected)")
  } else log.info("agent prompts untouched (add --patch-agents so trellis-implement/trellis-check always get the unit-test rules)")
  if (opts.gitHook) good = installHook(manifest) && good; else log.info("git hook not installed (add --git-hook for the commit-time safety net)")
  if (opts.codingRules) good = patchRules(manifest) && good
  else if (NO_RULES) unpatchRules(manifest)
  else log.info("coding rules not written to AGENTS.md (add --coding-rules)")
  manifest.version = TOOL_VERSION
  manifest.options = opts
  if (!DRY) writeRel(P.manifest, JSON.stringify(manifest, null, 2) + "\n")
  if (!DRY) pruneSnapshots()
  console.log(good ? (platforms.length ? `\nDone. Restart your ${platformNames(platforms)} session so it re-reads workflow.md / agents / skills.` : "\nDone. Restart your agent session so it re-reads workflow.md.") : "\nFinished with problems (see above).")
  if (good && !DRY) console.log(`Verify:  node ${selfRel()} doctor ${shq(ROOT)}\nGates:   cd ${shq(ROOT)} && node .trellis/plus/gate.mjs --help`)
  return good ? 0 : 1
}

function cmdDoctor() {
  console.log("trellis-plus doctor")
  if (!preflight()) return 2
  const manifest = loadManifest()
  if (!manifest) return 2
  const problems = []
  for (const { rel, content, createOnly } of managedFiles()) {
    const cur = readRel(rel)
    if (cur === null) problems.push(`missing file ${rel}`)
    else if (!createOnly && cur !== content) {
      // a local edit that apply/update deliberately kept leaves <file>.plus-new next to it: known and intended, not a fault
      if (exists(rel + ".plus-new") && readRel(rel + ".plus-new") === content) log.warn(`${rel}: your local edit is kept; the current version is in ${rel}.plus-new — merge it when you want`)
      else problems.push(`file differs from this tool version: ${rel}`)
    }
  }
  const wf = readRel(P.workflow) ?? ""
  for (const n of ["index", "phase1", "phase2"]) if (!blockRe(n).test(wf)) problems.push(`workflow.md block "${n}" missing (trellis update replaced it?)`)
  for (const s of Object.keys(BREADCRUMBS)) {
    const m = wf.match(new RegExp(`\\[workflow-state:${s}\\]\\n([\\s\\S]*?)\\n\\s*\\[/workflow-state:${s}\\]`))
    if (!m || !m[1].includes("[plus] ")) problems.push(`breadcrumb [workflow-state:${s}] has no [plus] lines`)
  }
  for (const s of Object.keys(OPTIONAL_BREADCRUMBS)) {
    const m = wf.match(new RegExp(`\\[workflow-state:${s}\\]\\n([\\s\\S]*?)\\n\\s*\\[/workflow-state:${s}\\]`))
    if (m && !m[1].includes("[plus] ")) problems.push(`breadcrumb [workflow-state:${s}] has no [plus] lines`)
  }
  const o = manifest.options ?? {}
  const platforms = detectPlatforms()
  if (o.hardGate && !TASKPY_RE.test(readRel(P.taskpy) ?? "")) problems.push("task.py hard gate missing")
  if (o.patchPlugin) {
    for (const p of platforms) {
      if (p.pluginPatch) problems.push(...pluginProblemsFor(p))
    }
  }
  if (o.tuneContext && !CFG_RE.test(readRel(P.config) ?? "")) problems.push("config.yaml context_injection block missing")
  if (o.patchAgents) {
    for (const p of platforms) {
      if (!agentsPatchedFor(p)) problems.push(`${p.label} trellis-implement / trellis-check plus block missing (trellis update replaced it?)`)
    }
  }
  if (o.codingRules && !rulesPatched()) problems.push("AGENTS.md coding-rules block missing or outdated (trellis update replaced it?)")
  if (o.gitHook) {
    const st = hookState()
    if (st === "missing") problems.push("git pre-commit hook missing or outdated")
    else if (st === "foreign") log.warn("git pre-commit hook is not a shell script: add `node .trellis/plus/gate.mjs pre-commit --hook` to it manually (trellis-plus never edits it)")
  }
  try {
    const cfg = JSON.parse(readRel(`${P.plusDir}/plus.config.json`) ?? "{}")
    if (cfg.version !== TOOL_VERSION) problems.push(`plus.config.json version is ${cfg.version ? `"${cfg.version}"` : "missing"}, this tool is ${TOOL_VERSION} (apply stamps it)`)
    const old = [cfg.alignment && "alignment", cfg.planning?.idMode && "planning.idMode", cfg.planning?.minAnchors !== undefined && "planning.minAnchors", cfg.planning?.minSectionChars && "planning.minSectionChars", cfg.planning?.maxReviewRounds !== undefined && "planning.maxReviewRounds", cfg.ocr?.maxRounds !== undefined && "ocr.maxRounds", cfg.ocr?.minVersion !== undefined && "ocr.minVersion", cfg.ocr?.minGitVersion !== undefined && "ocr.minGitVersion"].filter(Boolean)
    if (old.length) log.warn(`plus.config.json still has v1.x key(s) that v2 ignores: ${old.join(", ")} (see the shipped plus.config.json for the v2 keys)`)
  } catch { log.warn("plus.config.json is not valid JSON") }
  // parser sanity: the python step extractor must still find the new steps
  const py = runPython(["-c", "import sys; sys.path.insert(0, '.trellis/scripts'); from common.workflow_phase import get_step; print(all(get_step(s) for s in ('1.6','1.7','2.4','2.5')))"], { cwd: ROOT })
  if (py.error) log.warn(`Python >= 3.9 not found — skipped workflow_phase step parser check (tried: python3, python${IS_WIN ? ", py -3" : ""}; or set TRELLIS_PYTHON)`)
  else if (py.status !== 0) problems.push(`workflow_phase step parser check failed (${(py.stderr || py.stdout || "").trim().split("\n")[0] || `exit ${py.status}`})`)
  else if (py.stdout.trim() !== "True") problems.push("get_context --mode phase --step 1.6/1.7/2.4/2.5 cannot find the new steps")
  if (exists(".trellis/plus/gate.mjs")) {
    const g = spawnSync(process.execPath, [abs(".trellis/plus/gate.mjs"), "gates"], { encoding: "utf8" })
    if (g.status === 2) log.warn(`plus.config.json: ${((g.stderr || "").trim().split("\n")[0] || "invalid profile / gates").replace(/^trellis-plus gate: /, "")} — every gate command exits 2 until this is fixed`)
    else if (g.status === 0) { const off = (g.stdout.match(/^  \w+ +(?:warn|off) .*$/gm) || []).map((l) => l.trim().split(/\s+/).slice(0, 2).join("="))
      if (off.length) log.info(`gate switches that are not "error": ${off.join(", ")} (node .trellis/plus/gate.mjs gates)`) }
  }
  if (!exists(".trellis/plus/gate.mjs")) problems.push("gate.mjs not runnable (missing)")
  else {
    const node = spawnSync(process.execPath, [abs(".trellis/plus/gate.mjs")], { encoding: "utf8" })
    if (node.status !== 0) problems.push("gate.mjs not runnable")
  }

  if (problems.length === 0) { log.ok("everything in place"); return 0 }
  problems.forEach((p) => log.err(p))
  if (flag("fix")) { console.log("\n--fix: re-applying"); return cmdApply() }
  console.log(`\nRun: node ${selfRel()} doctor ${shq(ROOT)} --fix   (or apply)`)
  return 1
}

// ───────────── install: pinned Trellis init + apply --all + doctor ─────────────

const IS_WIN = process.platform === "win32"
const run = (cmd, args, o = {}) => spawnSync(IS_WIN && /^(npx|npm)$/.test(cmd) ? `${cmd}.cmd` : cmd, args, { encoding: "utf8", shell: IS_WIN, ...o })
const shortOpt = () => { const i = argv.findIndex((a) => a === "-u" || a === "--user"); return i >= 0 && argv[i + 1] && !argv[i + 1].startsWith("-") ? argv[i + 1] : null }

/** Developer name for `trellis init -u`: -u/--user, then TRELLIS_DEVELOPER, then `git config user.name` of the target project (spaces -> '-'). */
function developerName() {
  const fromGit = () => {
    const g = run("git", [...(existsSync(ROOT) ? ["-C", ROOT] : []), "config", "user.name"])
    return g.status === 0 ? g.stdout.trim() : ""
  }
  const raw = shortOpt() || process.env.TRELLIS_DEVELOPER || fromGit()
  return raw.trim().replace(/\s+/g, "-")
}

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
function runPython(args, o = {}) {
  const py = resolvePython()
  if (!py) return { error: new Error("Python >= 3.9 not found"), status: null, stdout: "", stderr: "" }
  return spawnSync(py.cmd, [...py.pre, ...args], { encoding: "utf8", windowsHide: true, ...o })
}
function pythonOk() {
  return Boolean(resolvePython())
}

/** Node / Python >= 3.9 / git (and npx only when the pinned Trellis actually has to be fetched). Logs every problem, returns false if any. */
function toolchainOk(needNpx) {
  let ok = true
  if (Number(process.versions.node.split(".")[0]) < 18) { log.err(`Node ${process.versions.node} < 18`); ok = false }
  if (!pythonOk()) { log.err(`Python >= 3.9 is required (tried: python3, python${IS_WIN ? ", py -3" : ""}; or set TRELLIS_PYTHON)`); ok = false }
  const git = run("git", ["--version"])
  if (git.error || git.status !== 0) { log.err("git not found"); ok = false }
  if (needNpx) {
    const npx = run("npx", ["--version"])
    if (npx.error || npx.status !== 0) {
      const how = opt("trellis-pkg")
        ? `install npm/npx, or omit --trellis-pkg and install a global trellis ${TRELLIS_PIN} (so that \`trellis --version\` reports it)`
        : `install Node/npm, or install a global trellis ${TRELLIS_PIN} (so that \`trellis --version\` reports it)`
      log.err(`npx unavailable — required to run ${opt("trellis-pkg") ? "the package given by --trellis-pkg" : `the pinned Trellis ${TRELLIS_PIN}`}; ${how}`)
      ok = false
    }
  }
  return ok
}

/** True when a global `trellis` is already the pinned version, so npx is not needed. `--trellis-pkg` always uses npx. */
function globalTrellisMatches() {
  if (opt("trellis-pkg")) return false
  const g = run("trellis", ["--version"])
  return g.status === 0 && g.stdout.trim().split(/\s+/).pop() === TRELLIS_PIN
}

/** Resolve a local path passed to `--trellis-pkg` against caller cwd, because `trellis init/update` executes with `cwd: ROOT`. */
function resolveTrellisPkg(spec) {
  if (!spec) return null
  const raw = spec.startsWith("file:") ? spec.slice(5) : spec
  if (raw.startsWith(".") || raw.startsWith("/") || /^[A-Za-z]:[\\/]/.test(raw) || existsSync(resolve(process.cwd(), raw))) {
    return resolve(process.cwd(), raw)
  }
  return spec
}

/** How to invoke the pinned Trellis: a global `trellis` that already is the pinned version, else `npx -y -p <spec> trellis`. */
function trellisInvoker() {
  if (globalTrellisMatches()) return { cmd: "trellis", pre: [], label: `global trellis ${TRELLIS_PIN}` }
  const spec = resolveTrellisPkg(opt("trellis-pkg")) ?? `@mindfoldhq/trellis@${TRELLIS_PIN}`
  return { cmd: "npx", pre: ["-y", "-p", spec, "trellis"], label: `npx -p ${spec}` }
}

function checkTrellisVersion() {
  const ver = (readRel(".trellis/.version") ?? "").trim()
  if (ver === TRELLIS_PIN) return true
  const msg = ver ? `project Trellis is ${ver}, this trellis-plus targets ${TRELLIS_PIN}` : `.trellis/.version missing — cannot confirm the project is Trellis ${TRELLIS_PIN}`
  if (flag("allow-version")) { log.warn(`${msg} (continuing: --allow-version)`); return true }
  const hint = command === "install"
    ? !ver
      ? ` Use a matching trellis-plus release, run \`update --allow-version\` to try moving the project to ${TRELLIS_PIN}, or pass --allow-version to try anyway.`
      : cmpVer(ver, TRELLIS_PIN) < 0
        ? ` Use a matching trellis-plus release, run \`update\` to move the project to ${TRELLIS_PIN}, or pass --allow-version to try anyway.`
        : ` Use a matching trellis-plus release, run \`update --allow-downgrade\` to move the project back to ${TRELLIS_PIN}, or pass --allow-version to try anyway.`
    : " Use a matching trellis-plus release, or pass --allow-version to try anyway."
  log.err(`${msg}. Patch anchors depend on the exact upstream text.${hint}`)
  return false
}

function cmdInstall() {
  console.log(`trellis-plus install${DRY ? " (dry-run)" : ""}`)
  if (!loadToolVersion()) return 2
  const parsedAgents = parseInstallAgents()
  if (parsedAgents.error) { log.err(parsedAgents.error); return 2 }
  const agentFlags = parsedAgents.agents.map((a) => `--${a}`)
  const hasTrellis = exists(".trellis")
  const needInit = !hasTrellis

  // 1. preflight
  const user = needInit ? developerName() : ""
  const needNpx = needInit && !globalTrellisMatches()
  let ok = toolchainOk(needNpx)
  if (needInit && !user) { log.err("developer name is required for `trellis init`: pass -u <name> (or set TRELLIS_DEVELOPER, or `git config user.name`)"); ok = false }
  if (!ok) return 2
  log.ok(`preflight ok (Trellis pinned to ${TRELLIS_PIN}, trellis-plus ${TOOL_VERSION})`)

  // 2. git init if requested (before `trellis init`, and for existing projects too; never in --dry-run)
  if (!DRY && flag("git-init") && !gitInfo()) {
    if (!existsSync(ROOT)) mkdirSync(ROOT, { recursive: true })
    const g = run("git", ["init"], { cwd: ROOT, stdio: "inherit" })
    if (g.status !== 0) { log.err("git init failed"); return 1 }
  }

  // 3. trellis init (only when needed)
  if (!needInit) {
    log.info(`.trellis/ already exists — skipping \`trellis init\`${parsedAgents.explicit ? ` (agent flag ${agentFlags.join(" ")} is only used when running \`trellis init\`)` : ""}`)
    if (!checkTrellisVersion()) return 1
    if (DRY) {
      console.log("")
      const rc = cmdApply()
      if (rc !== 0) return rc
      console.log("\nDry-run: nothing was changed (doctor skipped).")
      return 0
    }
  } else {
    const inv = trellisInvoker()
    const args = [...inv.pre, "init", ...agentFlags, "-u", user, "-y"]
    const shown = `${inv.cmd} ${args.join(" ")}`
    if (DRY) {
      console.log(`  plan: (cd ${shq(ROOT)}) ${shown}`)
      console.log("  plan: apply --all, then doctor")
      console.log("\nDry-run: nothing was executed (apply and doctor are only planned: they need the files `trellis init` creates).")
      return 0
    }
    if (!existsSync(ROOT)) mkdirSync(ROOT, { recursive: true })
    log.info(`running: ${shown}   [${inv.label}]`)
    const r = run(inv.cmd, args, { cwd: ROOT, stdio: "inherit" })
    if (r.error || r.status !== 0) { log.err(`trellis init failed (${r.error ? r.error.message : `exit ${r.status}`}) — nothing was patched`); return 1 }
    if (!exists(".trellis")) { log.err("trellis init finished but .trellis/ is missing — nothing was patched"); return 1 }
    if (!checkTrellisVersion()) return 1
  }

  // 4. apply --all
  console.log("")
  const a = cmdApply()
  if (a !== 0) { log.err("apply failed — fix the problems above, then re-run `install` (it is idempotent) or `doctor --fix`"); return a }

  // 5. doctor (the last word)
  console.log("")
  const d = cmdDoctor()
  if (d !== 0) return d
  if (!gitInfo()) log.warn("not a git repository: the pre-commit hook was skipped (git init, then re-run install, or pass --git-init)")
  const installedVer = (readRel(".trellis/.version") ?? "").trim() || TRELLIS_PIN
  const platforms = detectPlatforms()
  console.log(`\nInstalled: Trellis ${installedVer} + trellis-plus ${TOOL_VERSION}. ${platforms.length ? `Restart your ${platformNames(platforms)} session.` : "Restart your agent session."}`)
  return 0
}

// ───────────── update: upgrade an installed project, keep the user's Trellis traces ─────────────

/** What `update` must never lose. The first five are upstream's own PROTECTED_PATHS (trellis update never touches them); the rest
 *  are project knowledge/runtime data, project configuration that `trellis update --force` DOES overwrite (config.yaml / .gitignore), or ours. */
const PROTECTED = [".trellis/workspace", ".trellis/tasks", ".trellis/spec", ".trellis/.developer", ".trellis/.current-task",
  ".trellis/big-question", ".trellis/.runtime",
  ".trellis/config.yaml", ".trellis/.gitignore", ".trellis/plus/plus.config.json", ".trellis/plus/manifest.json"]
/** Expected to be rewritten by `trellis update --force`: put the user's copy back quietly (unless deleted, which is a violation). */
const RESTORE_QUIETLY = new Set([".trellis/config.yaml", ".trellis/.gitignore"])
/** Mixed/managed files backed up before `trellis update --force` so user customizations can be verified and recovered. */
const MIXED_WATCHED = ["AGENTS.md", ".codex/config.toml", ".claude/settings.json"]
const TRELLIS_BLOCK_RE = /<!-- TRELLIS:START -->[\s\S]*?<!-- TRELLIS:END -->/

const semver = (v) => String(v).trim().split("-")[0].split(".").map((n) => parseInt(n, 10) || 0)
const cmpVer = (a, b) => { const x = semver(a), y = semver(b); for (let i = 0; i < 3; i++) { if ((x[i] ?? 0) !== (y[i] ?? 0)) return (x[i] ?? 0) < (y[i] ?? 0) ? -1 : 1 } return 0 }

/** rel path -> digest of every file under the protected paths (files and directories; handles symlinks safely). */
function protectedHashes() {
  const out = new Map()
  for (const pp of PROTECTED) {
    if (!existsSync(abs(pp))) {
      try { if (lstatSync(abs(pp)).isSymbolicLink()) out.set(pp, fileDigest(abs(pp))) } catch { /* missing */ }
      continue
    }
    const lst = lstatSync(abs(pp))
    if (lst.isSymbolicLink()) out.set(pp, fileDigest(abs(pp)))
    else if (lst.isDirectory()) for (const f of walk(abs(pp))) out.set(`${pp}/${f}`, fileDigest(abs(`${pp}/${f}`)))
    else out.set(pp, fileDigest(abs(pp)))
  }
  return out
}

function snapshotProtected(hashes) {
  const dir = join(abs(P.backup), stamp, "protected")
  for (const [rel, digest] of hashes.entries()) {
    const dst = join(dir, rel)
    mkdirSync(dirname(dst), { recursive: true })
    if (digest.startsWith("symlink:")) {
      const target = readlinkSync(abs(rel))
      writeFileSync(dst + ".plus-symlink", target)
    } else copyFileSync(abs(rel), dst)
  }
  return dir
}

function preUpdatePaths() {
  const out = new Set([...MIXED_WATCHED, P.workflow, P.taskpy])
  for (const p of detectPlatforms()) {
    for (const rel of Object.values(p.patchAgentFiles)) out.add(rel)
    if (p.pluginFile) out.add(p.pluginFile)
    if (p.injectPluginFile) out.add(p.injectPluginFile)
  }
  return [...out]
}

function snapshotPreUpdate() {
  const dir = join(abs(P.backup), stamp, "pre-update")
  const hashes = new Map()
  for (const rel of preUpdatePaths()) {
    if (!exists(rel)) continue
    const dst = join(dir, rel)
    mkdirSync(dirname(dst), { recursive: true })
    copyFileSync(abs(rel), dst)
    hashes.set(rel, shaBuf(readFileSync(abs(rel))))
  }
  const gi = gitInfo()
  if (gi) {
    const hookFile = join(gi.hooksDir, "pre-commit")
    if (existsSync(hookFile)) {
      const dst = join(dir, ".git-hooks/pre-commit")
      mkdirSync(dirname(dst), { recursive: true })
      copyFileSync(hookFile, dst)
    }
  }
  return { dir, hashes }
}

function stripTrailingBlanks(s) {
  return s.replace(/\r\n/g, "\n").replace(/\n+$/, "")
}
function stripContextBlock(s) {
  return s.replace(CFG_RE, "\n")
}
function extractAgentsUserContent(s) {
  return s.replace(/\r\n/g, "\n").replace(TRELLIS_BLOCK_RE, "").replace(RULES_RE, "").replace(/[ \t]+$/gm, "").trim()
}
function listUpstreamBackups() {
  if (!existsSync(abs(".trellis"))) return []
  return readdirSync(abs(".trellis")).filter((n) => n.startsWith(".backup-")).sort()
}
function warnDirtyGitTree() {
  const gi = gitInfo()
  if (!gi) return
  const paths = [".trellis", "AGENTS.md", ".opencode", ".codex", ".omp", ".pi", ".agents", ".claude"].filter((p) => exists(p))
  if (!paths.length) return
  const st = run("git", ["-C", ROOT, "status", "--porcelain", "--", ...paths])
  if (st.status === 0 && st.stdout.trim()) {
    const count = st.stdout.trim().split(/\r?\n/).length
    log.warn(`working tree has ${count} uncommitted change(s) under Trellis/platform paths — commit or stash first for easier diff/rollback (continuing)`)
  }
}

/** Keep the three newest backup directories plus the three newest protected/pre-update snapshots; everything older is deleted. */
function pruneSnapshots(keep = 3) {
  const root = abs(P.backup)
  if (!existsSync(root)) return
  const dirs = readdirSync(root).filter((d) => { try { return statSync(join(root, d)).isDirectory() } catch { return false } }).sort()
  const keepSet = new Set(dirs.slice(-keep))
  for (const d of dirs.filter((d) => existsSync(join(root, d, "protected")) || existsSync(join(root, d, "pre-update"))).slice(-keep)) keepSet.add(d)
  for (const d of dirs) if (!keepSet.has(d)) rmSync(join(root, d), { recursive: true, force: true })
}

/** Compare against the snapshot; restore anything that changed or vanished, remove anything Trellis added under a
 *  protected path. Returns the violations (non-quiet restores/removals). */
function verifyProtected(before, snapDir) {
  const violations = []
  const after = protectedHashes()
  for (const [rel, h] of before) {
    const cur = after.get(rel) ?? null
    if (cur === h) continue
    mkdirSync(dirname(abs(rel)), { recursive: true })
    if (h.startsWith("symlink:")) {
      const target = h.slice("symlink:".length)
      try { rmSync(abs(rel), { force: true }) } catch { /* ignore */ }
      log.warn(`${rel}: symlink ${cur === null ? "was deleted" : "was modified"} (target was ${target})`)
      violations.push(`${rel} ${cur === null ? "was deleted" : "was modified"} (symlink target saved in ${relative(ROOT, snapDir)})`)
      continue
    }
    copyFileSync(join(snapDir, rel), abs(rel))
    if (cur !== null && RESTORE_QUIETLY.has(rel)) log.info(`${rel}: Trellis rewrote it, your version was put back`)
    else violations.push(`${rel} ${cur === null ? "was deleted" : "was modified"} — restored from ${relative(ROOT, snapDir)}`)
  }
  for (const rel of after.keys()) {
    if (before.has(rel)) continue
    rmSync(abs(rel), { force: true })
    pruneEmptyDirs(dirname(rel))
    violations.push(`${rel} was added — removed`)
  }
  return violations
}

function formatPlannedOptions(prev) {
  if (ALL || Object.keys(prev).length === 0) return "all (--all)"
  const enabled = Object.entries(prev).filter(([, v]) => Boolean(v)).map(([k]) => k)
  return enabled.length ? enabled.join(", ") : "none (base workflow + managed files only)"
}

function cmdUpdate() {
  console.log(`trellis-plus update${DRY ? " (dry-run)" : ""}`)
  if (!loadToolVersion()) return 2
  if (!exists(".trellis")) { log.err(`${ROOT} has no .trellis/ — nothing to update. Use \`install\` for a new project.`); return 2 }
  if (!toolchainOk(!globalTrellisMatches())) return 2

  // 1. versions: Trellis may only move up to the pinned version (or stay)
  const projVer = (readRel(".trellis/.version") ?? "").trim()
  const manifest = loadManifest()
  if (!manifest) return 2
  const fromPlus = manifest.version ?? "unknown"
  let migrate = false
  if (!projVer) {
    if (!flag("allow-version")) { log.err(".trellis/.version missing — cannot tell which Trellis this project has. Pass --allow-version to update anyway."); return 1 }
    log.warn(".trellis/.version missing (continuing: --allow-version)")
  } else if (cmpVer(projVer, TRELLIS_PIN) > 0) {
    if (!flag("allow-downgrade")) { log.err(`project Trellis is ${projVer}, newer than the ${TRELLIS_PIN} this trellis-plus targets. Use a newer trellis-plus, or pass --allow-downgrade to move the project back to ${TRELLIS_PIN}.`); return 1 }
    log.warn(`downgrading Trellis ${projVer} -> ${TRELLIS_PIN} (--allow-downgrade)`)
  } else if (cmpVer(projVer, TRELLIS_PIN) < 0) migrate = true
  log.ok(`preflight ok (Trellis ${projVer || "?"} -> ${TRELLIS_PIN}, trellis-plus ${fromPlus} -> ${TOOL_VERSION})`)

  const inv = trellisInvoker()
  const args = [...inv.pre, "update", "--force", ...(migrate ? ["--migrate"] : []), ...(flag("allow-downgrade") ? ["--allow-downgrade"] : [])]
  const before = protectedHashes()
  const dirs = PROTECTED.filter(exists)
  log.info(`protected (kept as they are): ${dirs.join(", ")}  [${before.size} files]`)
  warnDirtyGitTree()

  if (DRY) {
    console.log(`  plan: snapshot the protected files to ${P.backup}/<time>/protected/`)
    console.log(`  plan: snapshot mixed/managed files (AGENTS.md, workflow.md, task.py, platform configs/agents/plugins, git hook) to ${P.backup}/<time>/pre-update/`)
    console.log(`  plan: (cd ${shq(ROOT)}) ${inv.cmd} ${args.join(" ")}   [${inv.label}]`)
    console.log("  plan: verify the protected files, restore changed/deleted files and remove added ones")
    console.log(`  plan: apply with options: ${formatPlannedOptions(manifest.options ?? {})}, then doctor`)
    const d = run(inv.cmd, [...inv.pre, "update", "--dry-run", ...(migrate ? ["--migrate"] : []), ...(flag("allow-downgrade") ? ["--allow-downgrade"] : [])], { cwd: ROOT, encoding: "utf8" })
    if (d.status === 0) console.log("\n  what `trellis update` would change (read-only preview):\n" + d.stdout.split("\n").map((l) => "    " + l).join("\n"))
    else log.warn("could not run the read-only `trellis update --dry-run` preview")
    console.log("\nDry-run: nothing was changed.")
    return 0
  }

  // 2. snapshot, update, verify
  const beforeConfig = exists(".trellis/config.yaml") ? readRel(".trellis/config.yaml") : null
  const beforeGitignore = exists(".trellis/.gitignore") ? readRel(".trellis/.gitignore") : null
  const beforeAgents = exists(RULES_FILE) ? readRel(RULES_FILE) : null
  const beforeUpstreamBackups = new Set(listUpstreamBackups())
  const snapDir = snapshotProtected(before)
  const preSnap = snapshotPreUpdate()
  log.ok(`protected files copied to ${relative(ROOT, snapDir)}`)
  if (preSnap.hashes.size) log.ok(`pre-update snapshot saved to ${relative(ROOT, preSnap.dir)}  [${preSnap.hashes.size} files]`)
  pruneSnapshots()
  log.info(`running: ${inv.cmd} ${args.join(" ")}   [${inv.label}]`)
  const r = run(inv.cmd, args, { cwd: ROOT, stdio: "inherit" })
  const freshConfig = exists(".trellis/config.yaml") ? readRel(".trellis/config.yaml") : null
  const freshGitignore = exists(".trellis/.gitignore") ? readRel(".trellis/.gitignore") : null
  const afterUpstreamBackup = listUpstreamBackups().filter((n) => !beforeUpstreamBackups.has(n)).pop() ?? null
  const violations = verifyProtected(before, snapDir)
  const newVer = (readRel(".trellis/.version") ?? "").trim()
  const failed = r.error || r.status !== 0
  const recoveryHint = `Pre-update snapshot: ${relative(ROOT, preSnap.dir)}${afterUpstreamBackup ? `; upstream backup: .trellis/${afterUpstreamBackup}/` : ""}. Non-protected files may already reflect \`trellis update --force\` — run \`doctor --fix\` after resolving the issue to re-apply trellis-plus patches.`
  if (violations.length) {
    violations.forEach((v) => log.err(`protected: ${v}`))
    log.err(`trellis update touched files it must not touch — they were restored/removed. Stopping before apply. ${recoveryHint}`)
    return 1
  }
  if (failed) {
    log.err(`trellis update failed (${r.error ? r.error.message : `exit ${r.status}`}). Protected files are intact. ${recoveryHint} Re-run \`update\` (safe to repeat) once the cause is fixed.`)
    return 1
  }
  if (beforeConfig !== null && freshConfig !== null && stripTrailingBlanks(freshConfig) !== stripTrailingBlanks(stripContextBlock(beforeConfig))) {
    writeRel(".trellis/config.yaml.trellis-new", freshConfig)
    log.warn(`Trellis supplied a different config.yaml: saved as .trellis/config.yaml.trellis-new — merge any new sections into your config.yaml (your copy was kept)`)
  }
  if (beforeGitignore !== null && freshGitignore !== null && stripTrailingBlanks(freshGitignore) !== stripTrailingBlanks(beforeGitignore)) {
    writeRel(".trellis/.gitignore.trellis-new", freshGitignore)
    log.warn(`Trellis supplied a different .trellis/.gitignore: saved as .trellis/.gitignore.trellis-new — merge any new rules into your .trellis/.gitignore (your copy was kept)`)
  }
  // Verify user content outside managed blocks in AGENTS.md and note changes to other mixed config files.
  if (beforeAgents !== null) {
    const afterAgents = readRel(RULES_FILE)
    if (afterAgents === null) {
      log.warn(`${RULES_FILE} was removed by trellis update — pre-update copy is in ${relative(ROOT, preSnap.dir)}/${RULES_FILE}`)
    } else {
      const userBefore = extractAgentsUserContent(beforeAgents)
      const userAfter = extractAgentsUserContent(afterAgents)
      if (userBefore && userBefore !== userAfter) {
        log.warn(`${RULES_FILE}: content outside the Trellis/trellis-plus blocks changed during trellis update — compare with ${relative(ROOT, preSnap.dir)}/${RULES_FILE}`)
      }
    }
  }
  for (const rel of [".codex/config.toml", ".claude/settings.json"]) {
    const prevHash = preSnap.hashes.get(rel)
    if (!prevHash) continue
    const curHash = exists(rel) ? shaBuf(readFileSync(abs(rel))) : null
    if (curHash !== prevHash) {
      log.info(`${rel}: ${curHash === null ? "removed" : "modified"} by trellis update — pre-update copy saved in ${relative(ROOT, preSnap.dir)}/${rel}`)
    }
  }
  if (!checkTrellisVersion()) {
    log.err(`Stopping before apply. ${recoveryHint}`)
    return 1
  }

  // 3. apply: previous options (everything when none were recorded), overwriting managed files outside spec/
  console.log("")
  const prev = manifest.options ?? {}
  if (!ALL && Object.keys(prev).length === 0) { ALL = true; log.info("no previous trellis-plus options recorded — applying the full set") }
  FORCE_MANAGED = true
  UPDATING = true
  const a = cmdApply()
  if (a !== 0) { log.err(`apply failed — fix the problems above, then re-run \`update\` or \`doctor --fix\`. ${recoveryHint}`); return a }

  // 4. doctor
  console.log("")
  const d = cmdDoctor()
  if (d !== 0) return d
  const platforms = detectPlatforms()
  console.log(`\nUpdated: Trellis ${projVer || "?"} -> ${newVer || TRELLIS_PIN}, trellis-plus ${fromPlus} -> ${TOOL_VERSION}. ${platforms.length ? `Restart your ${platformNames(platforms)} session.` : "Restart your agent session."}`)
  console.log(`Backups: ${relative(ROOT, snapDir) || snapDir} (your protected files)${preSnap.hashes.size ? `, ${relative(ROOT, preSnap.dir)} (pre-update files)` : ""}${afterUpstreamBackup ? `, .trellis/${afterUpstreamBackup}/ (files Trellis overwrote)` : ""}, ${P.backup}/${stamp}/ (files trellis-plus overwrote)`)
  return 0
}

function cmdRevert() {
  console.log("trellis-plus revert")
  const m0 = loadManifest({ allowCorrupt: true })
  unpatchWorkflow(); unpatchTaskPy(); unpatchPlugins(m0); unpatchConfig(); unpatchAgents(); unpatchRules(m0); uninstallHook(m0)
  if (flag("purge")) {
    const m = loadManifest({ allowCorrupt: true })
    for (const rel of Object.keys(m.files)) if (!rel.endsWith("plus.config.json") && exists(rel)) { if (!DRY) { rmSync(abs(rel)); pruneEmptyDirs(dirname(rel)) } log.ok(`removed ${rel}`) }
    if (!DRY) rmSync(abs(P.manifest), { force: true })
  } else log.info("new files (agents, skills, gate, templates, guides) kept; add --purge to delete them")
  return 0
}

// ───────────── status: workflow progress of the active tasks (reads task.json meta.plus_progress / legacy meta.plus_flow object) ─────────────

function currentTaskName() {
  const r = runPython([abs(".trellis/scripts/task.py"), "current", "--json"], { cwd: ROOT })
  if (r.status !== 0 || !r.stdout) return null
  try { const j = JSON.parse(r.stdout); const ct = j.current_task; const p = (ct && typeof ct === "object" ? ct.dir : ct) || j.task_path || j.path || j.task; return typeof p === "string" && p ? p.replace(/\/+$/, "").split("/").pop() : null } catch { return null }
}
function taskView(name, data, current, allData) {
  const m = data.meta && typeof data.meta === "object" ? data.meta : {}
  const isBugfix = m.plus_flow === "bugfix"
  const f = (m.plus_progress && Array.isArray(m.plus_progress.steps)) ? m.plus_progress : (m.plus_flow && typeof m.plus_flow === "object" && Array.isArray(m.plus_flow.steps) ? m.plus_flow : null)
  const finished = data.status === "completed" || data.status === "archived"
  const steps = f ? f.steps.map((x) => ({ id: x.id, name: x.name, done: finished || x.state === "done" || (x.id === "3.4" && !!data.commit) })) : []
  const cur = steps.find((x) => !x.done)?.id ?? null
  const ownTier = typeof m.plus_tier === "string" ? m.plus_tier : null
  const parentTier = !isBugfix && !ownTier && typeof data.parent === "string" ? allData?.get(data.parent)?.meta?.plus_tier : null
  const tier = isBugfix ? null : (ownTier || (typeof parentTier === "string" ? parentTier : null))
  return {
    task: name, title: data.title ?? name, status: data.status ?? "?", isCurrent: name === current,
    flowKind: isBugfix ? "bugfix" : "feature", source: isBugfix && typeof m.plus_bug_source === "string" ? m.plus_bug_source : null,
    tier, tierInherited: !ownTier && !!tier, suggested: isBugfix ? null : (m.plus_tier_suggested ?? null), reason: m.plus_tier_reason ?? "",
    flow: !!f, steps, current: cur,
  }
}
function renderTask(v) {
  const out = []
  const head = v.flowKind === "bugfix"
    ? `flow bugfix${v.source ? ` (from ${v.source})` : ""}`
    : v.tier ? `tier ${v.tier}${v.tierInherited ? " (inherited)" : ""}${v.suggested ? ` (suggested ${v.suggested}, your choice is kept)` : ""}` : "tier not set"
  out.push(`${v.isCurrent ? "*" : " "} ${v.task}   ${v.status}   ${head}`)
  if (v.reason) out.push(`    reason: ${v.reason}`)
  if (!v.flow) {
    out.push(v.flowKind === "bugfix"
      ? "    no progress record yet — run node .trellis/plus/gate.mjs bug-plan <task>"
      : v.tier ? "    no progress record yet — it is written when a gate runs (node .trellis/plus/gate.mjs status <task>)" : "    choose the tier first: node .trellis/plus/gate.mjs tier <task> S|M|L --reason \"…\"")
    return out
  }
  const done = v.steps.filter((x) => x.done).length
  out.push(`    [${"█".repeat(done)}${"░".repeat(v.steps.length - done)}] ${done}/${v.steps.length}${v.current ? `   next: ${v.current} ${v.steps.find((x) => x.id === v.current).name}` : "   all steps done"}`)
  for (const x of v.steps) out.push(`    ${x.done ? "✔" : x.id === v.current ? "▶" : "○"} ${x.id.padEnd(4)} ${x.name}`)
  return out
}
function cmdStatus() {
  if (!exists(".trellis")) { console.error(`not a Trellis project: ${ROOT} (no .trellis/ directory)`); return 2 }
  const dir = abs(".trellis/tasks")
  const current = currentTaskName()
  const all = flag("all")
  const parsed = new Map()
  for (const name of existsSync(dir) ? readdirSync(dir).sort() : []) {
    if (name === "archive" || !existsSync(join(dir, name, "task.json"))) continue
    try { parsed.set(name, JSON.parse(readFileSync(join(dir, name, "task.json"), "utf8"))) } catch { /* handled below */ }
  }
  const views = []
  for (const name of existsSync(dir) ? readdirSync(dir).sort() : []) {
    if (name === "archive" || !existsSync(join(dir, name, "task.json"))) continue
    const data = parsed.get(name)
    if (!data) { if (all) views.push({ task: name, title: name, status: "invalid task.json", isCurrent: false, flowKind: "feature", source: null, tier: null, tierInherited: false, suggested: null, reason: "", flow: false, steps: [], current: null }); continue }
    if (!all && (/^00-bootstrap/.test(name) || !(data.status === "in_progress" || name === current))) continue
    views.push(taskView(name, data, current, parsed))
  }
  if (flag("json")) { console.log(JSON.stringify(views, null, 2)); return 0 }
  if (views.length === 0) { console.log(`no active tasks in ${ROOT}${all ? "" : "  (--all lists every task)"}`); return 0 }
  console.log(`trellis-plus status — ${ROOT}${all ? "  (all tasks)" : "  (active tasks)"}`)
  for (const v of views) { console.log(""); console.log(renderTask(v).join("\n")) }
  return 0
}

const shq = (p) => (/\s/.test(p) ? JSON.stringify(p) : p)
const selfRel = () => {
  const self = fileURLToPath(import.meta.url)
  const rel = relative(process.cwd(), self)
  return shq(rel.startsWith("..") ? self : rel || "trellis-plus.mjs")
}

function help() {
  const lines = readFileSync(fileURLToPath(import.meta.url), "utf8").split("\n")
  console.log(lines.slice(2, lines.findIndex((l, i) => i > 1 && l.trim() === "*/")).join("\n").replace(/^ \* ?/gm, ""))
  return 0
}

const code = HELP ? help() : ({ install: cmdInstall, update: cmdUpdate, apply: cmdApply, doctor: cmdDoctor, revert: cmdRevert, status: cmdStatus, help }[command]?.() ?? (console.error(`unknown command: ${command}`), 2))
process.exit(code)
