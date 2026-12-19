/* global process */
/**
 * Trellis Context Injection Plugin (trellis-plus OpenCode patch)
 *
 * Keeps parent-session `task` tool arguments small by moving sub-agent context
 * injection from `tool.execute.before` (which persists into parent history) to
 * `experimental.chat.messages.transform` inside the child session (ephemeral
 * model payload, anchored to the first user message and cached per child
 * sessionID).
 *
 * Also adds artifact-only injection (`prd.md`, `design.md`, `implement.md`) for
 * `plus-design-reviewer` and reserves budget for task artifacts ahead of JSONL
 * spec entries while preserving the upstream output order.
 */

import { existsSync, readdirSync, statSync } from "fs"
import { isAbsolute, join } from "path"
import { Buffer } from "buffer"
import {
  TrellisContext,
  debugLog,
  readContextInjectionLimits,
  ContextBudget,
  materializeArtifact,
} from "../lib/trellis-context.js"
import {
  MESSAGES_TRANSFORM_HOOK,
  findUserTextPart,
} from "../lib/context-visibility.js"

// Explicit agent -> role mapping (never rely on isTrellisSubagent here).
const AGENT_ROLE_MAP = {
  "trellis-implement": "implement",
  implement: "implement",
  "trellis-check": "check",
  check: "check",
  "trellis-research": "research",
  research: "research",
  "plus-design-reviewer": "design-review",
}
const ROLES_REQUIRE_TASK = new Set(["implement", "check", "design-review"])

const INJECTED_MARKER = "<!-- trellis-hook-injected -->"
const MAX_CACHE_ENTRIES = 100

// Match `Active task: <path>` on any line of the dispatch prompt.
const ACTIVE_TASK_HINT_RE = /^[ \t]*Active task:[ \t]*(\S+)[ \t]*$/m

const ARTIFACT_SPECS = [
  { file: "prd.md", label: "Requirements", reason: "Requirements document" },
  { file: "design.md", label: "Technical Design", reason: "Technical design document" },
  { file: "implement.md", label: "Execution Plan", reason: "Execution plan document" },
]

function extractActiveTaskHint(prompt) {
  if (typeof prompt !== "string" || !prompt) return null
  const match = prompt.match(ACTIVE_TASK_HINT_RE)
  return match ? match[1].trim() : null
}

/**
 * Ensure the dispatch prompt carries `Active task: <taskDir>` matching what the
 * parent session resolved. Overwrites a stale/conflicting hint if present;
 * otherwise prepends a single line without touching other dispatch directives
 * (`Round: 1`, `[finish]`, etc.).
 */
function normalizeActiveTaskPrompt(prompt, taskDir) {
  const original = typeof prompt === "string" ? prompt : ""
  const line = `Active task: ${taskDir}`
  if (ACTIVE_TASK_HINT_RE.test(original)) {
    return original.replace(ACTIVE_TASK_HINT_RE, line)
  }
  return original ? `${line}\n\n${original}` : line
}

function estimateArtifactBytes(basePath, taskDir, limits) {
  let total = 0
  for (const spec of ARTIFACT_SPECS) {
    const rel = `${taskDir}/${spec.file}`
    const fullPath = isAbsolute(rel) ? rel : join(basePath, rel)
    try {
      const st = statSync(fullPath)
      if (!st.isFile()) continue
      const cap = limits.max_artifact_bytes
      const inlined = cap > 0 ? Math.min(st.size, cap) : st.size
      const header = `=== ${rel} (${spec.label}) ===\n`
      const truncOverhead = cap > 0 && st.size > cap ? 160 : 0
      total += Buffer.byteLength(header, "utf-8") + inlined + truncOverhead
    } catch {
      // Missing optional artifact
    }
  }
  return total
}

function hasDegradedNotice(blocks) {
  return blocks.some(
    block =>
      typeof block === "string" &&
      (block.includes("[Trellis: not inlined (") || block.includes("[Trellis: truncated at ")),
  )
}

function materializeTaskArtifacts(ctx, taskDir, limits, budget) {
  const blocks = []
  for (const spec of ARTIFACT_SPECS) {
    const rel = `${taskDir}/${spec.file}`
    const block = materializeArtifact(
      ctx.directory,
      rel,
      `${rel} (${spec.label})`,
      spec.reason,
      limits,
      budget,
    )
    if (block) blocks.push(block)
  }
  return blocks
}

/**
 * Shared loader for implement / check agents.
 *
 * Output order matches upstream Python `get_implement_context`:
 *   1. All files in <jsonlName> (spec/research manifests)
 *   2. prd.md (requirements)
 *   3. design.md if present (technical design)
 *   4. implement.md if present (execution plan)
 *
 * When `max_total_bytes > 0`, reserves room for existing task artifacts ahead
 * of JSONL specs so tight budgets degrade specs first instead of starving
 * prd.md / design.md / implement.md.
 */
function getTaskRoleContext(ctx, taskDir, jsonlName) {
  const parts = []
  const taskDirFull = ctx.resolveTaskDir(taskDir)
  if (!taskDirFull) return { context: "", hasDegraded: false }

  const limits = readContextInjectionLimits(ctx.directory)
  const jsonlPath = join(taskDirFull, jsonlName)

  let artifactBudget
  let jsonlBlocks = []
  if (limits.max_total_bytes > 0) {
    const reserved = estimateArtifactBytes(ctx.directory, taskDir, limits)
    // ContextBudget treats <= 0 as unlimited, so clamp to 1 byte (forces index notices when no room remains).
    const specCap = Math.max(1, limits.max_total_bytes - reserved)
    const specBudget = new ContextBudget(specCap)
    jsonlBlocks = ctx.readJsonlWithFiles(jsonlPath, limits, specBudget)
    artifactBudget = new ContextBudget(limits.max_total_bytes)
    artifactBudget.add(specBudget.used)
  } else {
    artifactBudget = new ContextBudget(limits.max_total_bytes)
    jsonlBlocks = ctx.readJsonlWithFiles(jsonlPath, limits, artifactBudget)
  }

  if (jsonlBlocks.length > 0) {
    parts.push(ctx.buildContextFromEntries(jsonlBlocks))
  }

  const artifactBlocks = materializeTaskArtifacts(ctx, taskDir, limits, artifactBudget)
  parts.push(...artifactBlocks)

  const allBlocks = [...jsonlBlocks, ...artifactBlocks]
  return {
    context: parts.join("\n\n"),
    hasDegraded: hasDegradedNotice(allBlocks),
  }
}

function getImplementContext(ctx, taskDir) {
  return getTaskRoleContext(ctx, taskDir, "implement.jsonl")
}

function getCheckContext(ctx, taskDir) {
  return getTaskRoleContext(ctx, taskDir, "check.jsonl")
}

function getFinishContext(ctx, taskDir) {
  return getCheckContext(ctx, taskDir)
}

/**
 * Context for `plus-design-reviewer`: task artifacts only (`prd.md`,
 * `design.md`, `implement.md`). Does not load implement.jsonl / check.jsonl.
 */
function getDesignReviewContext(ctx, taskDir) {
  const taskDirFull = ctx.resolveTaskDir(taskDir)
  if (!taskDirFull) return { context: "", hasDegraded: false }

  const limits = readContextInjectionLimits(ctx.directory)
  const budget = new ContextBudget(limits.max_total_bytes)
  const artifactBlocks = materializeTaskArtifacts(ctx, taskDir, limits, budget)
  return {
    context: artifactBlocks.join("\n\n"),
    hasDegraded: hasDegradedNotice(artifactBlocks),
  }
}

/**
 * Get context for research agent
 */
function getResearchContext(ctx) {
  const parts = []

  const specPath = ".trellis/spec"
  const specFull = join(ctx.directory, specPath)

  const structureLines = [`## Project Spec Directory Structure\n\n\`\`\`\n${specPath}/`]
  if (existsSync(specFull)) {
    try {
      const entries = readdirSync(specFull, { withFileTypes: true })
        .filter(d => d.isDirectory() && !d.name.startsWith("."))
        .sort((a, b) => a.name.localeCompare(b.name))

      for (const entry of entries) {
        const entryPath = join(specFull, entry.name)
        if (existsSync(join(entryPath, "index.md"))) {
          structureLines.push(`├── ${entry.name}/`)
        } else {
          try {
            const nested = readdirSync(entryPath, { withFileTypes: true })
              .filter(d => d.isDirectory() && existsSync(join(entryPath, d.name, "index.md")))
              .sort((a, b) => a.name.localeCompare(b.name))
            if (nested.length > 0) {
              structureLines.push(`├── ${entry.name}/`)
              for (const n of nested) {
                structureLines.push(`│   ├── ${n.name}/`)
              }
            }
          } catch {
            // Ignore nested read errors
          }
        }
      }
    } catch {
      // Ignore read errors
    }
  }
  structureLines.push("```")

  parts.push(structureLines.join("\n") + `

## Search Tips

- Spec files: \`.trellis/spec/**/*.md\`
- Known issues: \`.trellis/big-question/\`
- Code search: Use Glob and Grep tools
- Tech solutions: Use mcp__exa__web_search_exa or mcp__exa__get_code_context_exa`)

  return { context: parts.join("\n\n"), hasDegraded: false }
}

/**
 * Build ephemeral synthetic context prepended ahead of the sub-agent's first
 * user message. The original dispatch prompt remains untouched as the following
 * user text part.
 */
function buildInjectedContext(role, context, { isFinish = false, hasDegraded = false } = {}) {
  const degradedConstraint = hasDegraded
    ? "\n- Some files above were truncated or listed as index lines only (`[Trellis: not inlined ...]` / `[Trellis: truncated ...]`). You MUST Read any index-listed or truncated file relevant to your scope before acting."
    : ""

  const specSummary = hasDegraded
    ? "Dev specs are provided above (some may be index-listed or truncated — Read any relevant ones)"
    : "All dev specs are injected above"

  const templates = {
    implement: `${INJECTED_MARKER}
# Implement Agent Task

You are the Implement Agent in the Multi-Agent Pipeline.

## Your Context

${context}

---

## Workflow

1. **Understand specs** - ${specSummary}
2. **Understand task artifacts** - Read requirements, technical design if present, and execution plan if present
3. **Implement feature** - Follow specs and task artifacts
4. **Self-check** - Ensure code quality

## Important Constraints

- Do NOT execute git commit
- Follow all dev specs provided above${degradedConstraint}
- Report list of modified/created files when done

---

## Your Task`,

    check: isFinish
      ? `${INJECTED_MARKER}
# Finish Agent Task

You are performing the final check before creating a PR.

## Your Context

${context}

---

## Workflow

1. **Review changes** - Run \`git diff --name-only\` to see all changed files
2. **Verify task artifacts** - Check prd.md and, when present, design.md / implement.md
3. **Spec sync** - Analyze whether changes introduce new patterns, contracts, or conventions
   - If new pattern/convention found: read target spec file → update it → update index.md if needed
   - If infra/cross-layer change: follow the 7-section mandatory template from update-spec.md
   - If pure code fix with no new patterns: skip this step
4. **Run final checks** - Execute lint and typecheck
5. **Confirm ready** - Ensure code is ready for PR

## Important Constraints

- You MAY update spec files when gaps are detected (use update-spec.md as guide)
- MUST read the target spec file BEFORE editing (avoid duplicating existing content)
- Do NOT update specs for trivial changes (typos, formatting, obvious fixes)
- If critical CODE issues found, report them clearly (fix specs, not code)
- Verify all acceptance criteria in prd.md are met
- Verify design.md and implement.md constraints when those files are present${degradedConstraint}

---

## Your Task`
      : `${INJECTED_MARKER}
# Check Agent Task

You are the Check Agent in the Multi-Agent Pipeline.

## Your Context

${context}

---

## Workflow

1. **Get changes** - Run \`git diff --name-only\` and \`git diff\`
2. **Check against specs** - Check item by item
3. **Self-fix** - Fix issues directly, don't just report
4. **Run verification** - Run lint and typecheck

## Important Constraints

- Fix issues yourself, don't just report
- Must execute complete checklist${degradedConstraint}

---

## Your Task`,

    research: `${INJECTED_MARKER}
# Research Agent Task

You are the Research Agent in the Multi-Agent Pipeline.

## Core Principle

**You do one thing: find and explain information.**

## Project Info

${context}

---

## Workflow

1. **Understand query** - Determine search type and scope
2. **Plan search** - List search steps
3. **Execute search** - Run multiple searches in parallel
4. **Organize results** - Output structured report

## Strict Boundaries

**Only allowed**: Describe what exists, where it is, how it works

**Forbidden**: Suggest improvements, criticize implementation, modify files

---

## Your Task`,

    "design-review": `${INJECTED_MARKER}
# Design Review Task Artifacts

Task artifacts (\`prd.md\`, \`design.md\`, \`implement.md\`) have been auto-loaded below.
Still read \`<task>/research/\` (including \`code-map.md\`) and the relevant project source code directly.${degradedConstraint}

## Task Artifacts

${context}

---

## Your Task`,
  }

  return templates[role] || ""
}

function findFirstUserMessageIndex(messages) {
  if (!Array.isArray(messages)) return -1
  for (let i = 0; i < messages.length; i++) {
    if (messages[i]?.info?.role === "user") return i
  }
  return -1
}

function messageAlreadyInjected(message) {
  if (!Array.isArray(message?.parts)) return false
  return message.parts.some(
    part => part?.type === "text" && typeof part.text === "string" && part.text.includes(INJECTED_MARKER),
  )
}

function prependEphemeralTextAt(messages, index, text) {
  if (!Array.isArray(messages) || index < 0 || index >= messages.length) return false
  if (typeof text !== "string" || !text) return false
  const original = messages[index]
  const parts = Array.isArray(original.parts) ? original.parts.slice() : []
  parts.unshift({
    type: "text",
    text,
    synthetic: true,
  })
  messages[index] = {
    ...original,
    parts,
  }
  return true
}

function resolveTaskForParent(ctx, input, originalPrompt) {
  const contextKey = ctx.getContextKey(input)
  if (contextKey) {
    const context = ctx.readContext(contextKey)
    const exactRef = ctx.normalizeTaskRef(context?.current_task || "")
    if (exactRef) {
      const exactDir = ctx.resolveTaskDir(exactRef)
      if (exactDir && existsSync(exactDir)) {
        return { taskDir: exactRef, source: `session:${contextKey}` }
      }
    }
  }

  const hintRef = extractActiveTaskHint(originalPrompt)
  if (hintRef) {
    const hintNormalized = ctx.normalizeTaskRef(hintRef)
    if (hintNormalized) {
      const hintDir = ctx.resolveTaskDir(hintNormalized)
      if (hintDir && existsSync(hintDir)) {
        return { taskDir: hintNormalized, source: "prompt-hint" }
      }
    }
  }

  const fallback = ctx._resolveSingleSessionFallback()
  if (fallback?.taskPath) {
    const fallbackDir = ctx.resolveTaskDir(fallback.taskPath)
    if (fallbackDir && existsSync(fallbackDir)) {
      return { taskDir: fallback.taskPath, source: fallback.source }
    }
  }

  return { taskDir: null, source: null }
}

function resolveTaskForSubagent(ctx, firstMsgInfo, originalPrompt) {
  const hintRef = extractActiveTaskHint(originalPrompt)
  if (hintRef) {
    const hintNormalized = ctx.normalizeTaskRef(hintRef)
    if (hintNormalized) {
      const hintDir = ctx.resolveTaskDir(hintNormalized)
      if (hintDir && existsSync(hintDir)) {
        return { taskDir: hintNormalized, source: "prompt-hint" }
      }
    }
  }

  const contextKey = ctx.getContextKey(firstMsgInfo)
  if (contextKey) {
    const context = ctx.readContext(contextKey)
    const exactRef = ctx.normalizeTaskRef(context?.current_task || "")
    if (exactRef) {
      const exactDir = ctx.resolveTaskDir(exactRef)
      if (exactDir && existsSync(exactDir)) {
        return { taskDir: exactRef, source: `session:${contextKey}` }
      }
    }
  }

  const fallback = ctx._resolveSingleSessionFallback()
  if (fallback?.taskPath) {
    const fallbackDir = ctx.resolveTaskDir(fallback.taskPath)
    if (fallbackDir && existsSync(fallbackDir)) {
      return { taskDir: fallback.taskPath, source: fallback.source }
    }
  }

  return { taskDir: null, source: null }
}

function shellQuote(value) {
  return `'${String(value).replace(/'/g, "'\\''")}'`
}

function powershellQuote(value) {
  return `'${String(value).replace(/'/g, "''")}'`
}

function envValue(env, key) {
  const value = env?.[key]
  return typeof value === "string" && value.trim() ? value.trim() : null
}

function shellBasename(value) {
  return value.replace(/\\/g, "/").split("/").pop()?.toLowerCase() || ""
}

function isWindowsPosixShell(env = process.env) {
  if (envValue(env, "MSYSTEM")) return true
  if (envValue(env, "MINGW_PREFIX")) return true
  if (envValue(env, "OPENCODE_GIT_BASH_PATH")) return true

  const ostype = envValue(env, "OSTYPE")?.toLowerCase() || ""
  if (/(msys|mingw|cygwin)/.test(ostype)) return true

  const shell = shellBasename(envValue(env, "SHELL") || "")
  return /^(bash|sh|zsh)(\.exe)?$/.test(shell)
}

function buildTrellisContextPrefix(contextKey, hostPlatform = process.platform, env = process.env) {
  if (hostPlatform === "win32" && !isWindowsPosixShell(env)) {
    return `$env:TRELLIS_CONTEXT_ID = ${powershellQuote(contextKey)}; `
  }

  return `export TRELLIS_CONTEXT_ID=${shellQuote(contextKey)}; `
}

function getBashCommandKey(args) {
  if (!args || typeof args !== "object") return null
  if (typeof args.command === "string") return "command"
  if (typeof args.cmd === "string") return "cmd"
  return null
}

function commandStartsWithTrellisContext(command) {
  const firstCommand = command.trimStart().split(/[;&|]/, 1)[0].trimStart()
  return (
    /^TRELLIS_CONTEXT_ID\s*=/.test(firstCommand) ||
    /^export\s+TRELLIS_CONTEXT_ID\s*=/.test(firstCommand) ||
    /^env\s+(?:(?:-\S+|[A-Za-z_][A-Za-z0-9_]*=\S*)\s+)*TRELLIS_CONTEXT_ID\s*=/.test(firstCommand) ||
    /^\$env:TRELLIS_CONTEXT_ID\s*=/i.test(firstCommand)
  )
}

/**
 * OpenCode exposes no session identity to Bash at all — it sets no session env
 * var in any process. The plugin hook does receive it, so inject it into Bash
 * commands before execution; that prefix is the only channel by which an
 * AI-run `task.py` sees the OpenCode session.
 */
function injectTrellisContextIntoBash(ctx, input, output, hostPlatform, env) {
  const args = output?.args
  const commandKey = getBashCommandKey(args)
  if (!commandKey) return false

  const command = args[commandKey]
  if (!command.trim()) return false
  if (commandStartsWithTrellisContext(command)) return false

  const contextKey = ctx.getContextKey(input)
  if (!contextKey) return false

  args[commandKey] = `${buildTrellisContextPrefix(contextKey, hostPlatform, env)}${command}`
  return true
}

export default async ({ directory, platform: hostPlatform = process.platform, env = process.env }) => {
  const ctx = new TrellisContext(directory)
  // Per-child-session fixed snapshot cache (sessionID -> injected text or "")
  const sessionSnapshotCache = new Map()
  const cacheSet = (key, value) => {
    if (!key) return
    if (sessionSnapshotCache.size >= MAX_CACHE_ENTRIES && !sessionSnapshotCache.has(key)) {
      const oldest = sessionSnapshotCache.keys().next().value
      sessionSnapshotCache.delete(oldest)
    }
    sessionSnapshotCache.set(key, value)
  }

  debugLog("inject", "Plugin loaded (trellis-plus child-transform), directory:", directory)

  return {
    "tool.execute.before": async (input, output) => {
      try {
        if (process.env.TRELLIS_HOOKS === "0" || process.env.TRELLIS_DISABLE_HOOKS === "1") {
          return
        }
        debugLog("inject", "tool.execute.before called, tool:", input?.tool)

        const toolName = input?.tool?.toLowerCase()
        if (toolName === "bash") {
          if (injectTrellisContextIntoBash(ctx, input, output, hostPlatform, env)) {
            debugLog("inject", "Injected TRELLIS_CONTEXT_ID into Bash command")
          }
          return
        }

        if (toolName !== "task") {
          return
        }

        const args = output?.args
        if (!args) return

        const rawSubagentType = typeof args.subagent_type === "string" ? args.subagent_type.trim() : ""
        const role = AGENT_ROLE_MAP[rawSubagentType]
        if (!role) {
          debugLog("inject", "Skipping task - unsupported subagent_type:", rawSubagentType)
          return
        }

        if (!ROLES_REQUIRE_TASK.has(role)) {
          return
        }

        const originalPrompt = typeof args.prompt === "string" ? args.prompt : ""
        const { taskDir, source } = resolveTaskForParent(ctx, input, originalPrompt)
        if (!taskDir) {
          debugLog("inject", "Skipping Active task hint - no active task resolved for:", rawSubagentType)
          return
        }

        const normalizedPrompt = normalizeActiveTaskPrompt(originalPrompt, taskDir)
        if (normalizedPrompt !== originalPrompt) {
          args.prompt = normalizedPrompt
          debugLog("inject", "Normalized Active task hint for", rawSubagentType, "task:", taskDir, "source:", source)
        }
      } catch (error) {
        debugLog("inject", "Error in tool.execute.before:", error.message, error.stack)
      }
    },

    [MESSAGES_TRANSFORM_HOOK]: async (_input, output) => {
      try {
        if (process.env.TRELLIS_HOOKS === "0" || process.env.TRELLIS_DISABLE_HOOKS === "1") {
          return
        }

        const messages = output?.messages
        const firstIdx = findFirstUserMessageIndex(messages)
        if (firstIdx < 0) return

        const firstMsg = messages[firstIdx]
        const agent = typeof firstMsg?.info?.agent === "string" ? firstMsg.info.agent.trim() : ""
        const role = AGENT_ROLE_MAP[agent]
        if (!role) return

        if (messageAlreadyInjected(firstMsg)) {
          return
        }

        const sessionID = typeof firstMsg?.info?.sessionID === "string" ? firstMsg.info.sessionID.trim() : ""
        if (sessionID && sessionSnapshotCache.has(sessionID)) {
          const cached = sessionSnapshotCache.get(sessionID)
          if (cached) {
            prependEphemeralTextAt(messages, firstIdx, cached)
            debugLog("inject", "Reused cached subagent context", { agent, role, sessionID, length: cached.length })
          }
          return
        }

        const userPart = findUserTextPart(firstMsg.parts)
        const originalPrompt = typeof userPart?.text === "string" ? userPart.text : ""

        let taskDir = null
        let taskSource = null
        if (ROLES_REQUIRE_TASK.has(role)) {
          const resolved = resolveTaskForSubagent(ctx, firstMsg.info, originalPrompt)
          taskDir = resolved.taskDir
          taskSource = resolved.source
          if (!taskDir) {
            debugLog("inject", "Subagent transform skipped - no task resolved", { agent, role, sessionID })
            cacheSet(sessionID, "")
            return
          }
        }

        const isFinish = role === "check" && originalPrompt.toLowerCase().includes("[finish]")

        let built = { context: "", hasDegraded: false }
        switch (role) {
          case "implement":
            built = getImplementContext(ctx, taskDir)
            break
          case "check":
            built = isFinish
              ? getFinishContext(ctx, taskDir)
              : getCheckContext(ctx, taskDir)
            break
          case "research":
            built = getResearchContext(ctx)
            break
          case "design-review":
            built = getDesignReviewContext(ctx, taskDir)
            break
        }

        if (!built.context) {
          debugLog("inject", "Subagent transform - no context built", { agent, role, sessionID, taskDir })
          cacheSet(sessionID, "")
          return
        }

        const injectedText = buildInjectedContext(role, built.context, {
          isFinish,
          hasDegraded: built.hasDegraded,
        })
        if (!injectedText) {
          cacheSet(sessionID, "")
          return
        }

        cacheSet(sessionID, injectedText)
        prependEphemeralTextAt(messages, firstIdx, injectedText)
        debugLog("inject", "Injected subagent context via transform", {
          agent,
          role,
          sessionID,
          taskDir,
          taskSource,
          length: injectedText.length,
          hasDegraded: built.hasDegraded,
        })
      } catch (error) {
        debugLog("inject", "Error in messages.transform:", error.message, error.stack)
      }
    },
  }
}
