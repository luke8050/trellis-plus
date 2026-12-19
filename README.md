# trellis-plus

**中文** | [English](./README.en.md)

**给 Trellis 多平台项目（OpenCode / Codex CLI / OMP / Pi）加一层确定性门禁：脚本判定"能不能往下走"，而不是靠模型自觉。**

[![npm](https://img.shields.io/npm/v/@luke8050/trellis-plus?color=blue)](https://www.npmjs.com/package/@luke8050/trellis-plus)
[![node](https://img.shields.io/badge/node-%3E%3D18-brightgreen)](https://nodejs.org)
[![license](https://img.shields.io/badge/license-MIT-blue)](#license)
[![tests](https://img.shields.io/badge/regression-1132%20assertions-success)](./trellis-plus/test-harness)

**Trellis**（`trellis init`，一等支持 **OpenCode / Codex CLI / OMP / Pi** 单平台与多平台并存）负责"任务 → 计划 → 实现 → 检查 → 提交"的骨架。trellis-plus 在这个骨架上补四件事，且几乎不增加 token 开销——所有检查都是 Node 脚本在本地跑，不调用模型。

```bash
# 一条命令：Trellis 0.6.17 + trellis-plus（默认 --opencode，也支持 --codex / --omp / --pi）
npx @luke8050/trellis-plus install <project> -u <你的名字>
```

---

## 目录

- [它解决什么问题](#它解决什么问题)
- [特性](#特性)
- [快速开始](#快速开始)
- [命令](#命令)
- [工作流分级](#工作流分级)
- [门禁命令](#门禁命令)
- [配置](#配置)
- [仓库结构](#仓库结构)
- [开发与测试](#开发与测试)
- [已知限制](#已知限制)
- [License](#license)

## 它解决什么问题

AI 写计划、写单测、做代码评审时，最常见的失败不是"不会写"，而是**写了但不检查**：design.md 里的行号是编的、implement.md 里留着 `TBD`、Service 改了却没有对应单测、评审报告说"无阻塞"却没看过代码。这些都能被机械规则抓出来，而机械规则应该由脚本执行，不该再消耗一次推理。

trellis-plus 因此只做两件事：

1. **把可判定的规则写成脚本**（`gate.mjs`），退出码即结论：`0` 通过 / `1` 门禁失败 / `2` 用法或环境错误。
2. **按任务规模分级**，小改动不要付大改动的流程成本。

目标环境是 **Java 8 + Maven 多模块 + JUnit5 + Mockito**，零运行时依赖。

## 特性

| 能力 | 说明 |
|---|---|
| **分级流程** | AI 读代码后建议 S / M / L，**由你拍板**；S 只要 `prd.md`，M 加 `design.md` + `implement.md`，L 再加 `code-map.md` 与独立设计评审 |
| **计划门禁** | `align`（需求对齐）、`lint-plan`（锚点真实性、占位符、需求覆盖、测试矩阵、体积上限）、`design-review`（每个阻塞项都必须有回应） |
| **单测门禁** | 每个被改的 Service / Controller 必须有同模块、本次改过的 JUnit5 单测；Maven 只在 2.4 正式跑一次 |
| **OCR 分诊** | 调用 [alibaba/open-code-review](https://github.com/alibaba/open-code-review)，不可用时降级为"委托模式"（agent 自己审并写同格式报告）；critical / high 不允许搁置 |
| **提交兜底** | git `pre-commit` hook 对已暂存文件再跑一遍单测与 OCR 分诊 |
| **可关闭** | 每个门禁都有 `error` / `warn` / `off` 三档，配 `strict` / `standard` / `light` 预设 |

## 快速开始

### 前置条件

- git 仓库（新项目可用 `install --git-init` 一步初始化；若分步执行 `apply`，项目需已执行 `trellis init`，含 `.trellis/`；一等支持 `.opencode/`、`.codex/`、`.omp/`、`.pi/` 单平台与多平台并存，其余平台仅跳过平台专属文件与补丁）
- Node ≥ 18、Python ≥ 3.9（自动探测 `python3` / `python`，Windows 亦支持 `py -3`，或通过 `TRELLIS_PYTHON` 指定）、git
- 可选：`ocr`（open-code-review）、Maven、`/grill-me` 澄清技能（没装就跳过，安装时不检查）

### 安装

**一条命令（v3 起，推荐）**：`install` 依次做 ① 预检（Node ≥ 18、Python ≥ 3.9、git）→ ② 用**固定版本 0.6.17** 的 `trellis init` 初始化（默认 `--opencode`，可通过 `--codex` / `--omp` / `--pi` / `--claude` 等平台标志或 `--agent <名称>` 指定平台，支持多选；项目已有 `.trellis/` 时跳过）→ ③ `apply --all` → ④ `doctor`。幂等，可重复执行。

```bash
npx @luke8050/trellis-plus install <project> -u <你的名字>
npx @luke8050/trellis-plus install <project> --codex -u <你的名字>        # Codex CLI（亦支持 --omp / --pi 或多选 --codex --pi）
npx @luke8050/trellis-plus install <project> --dry-run                    # 只打印计划，不执行
```

| 选项 | 作用 |
|---|---|
| `-u, --user <名字>` | `trellis init` 需要的开发者名；缺省依次取环境变量 `TRELLIS_DEVELOPER`、`git config user.name` |
| `--<agent>` / `--agent <名称[,名称...]>` | 传给 `trellis init` 的平台参数（如 `--opencode`、`--codex`、`--omp`、`--pi` 或 `--agent codex,pi`），可多选；不传默认 `--opencode`。已适配的四大平台会按各自格式生成 Agent / Skill / Command 与补丁；其他未适配平台仅跳过平台专属资产，`.trellis/plus`、硬门禁、`AGENTS.md` 与 git hook 正常生效 |
| `--allow-version` | 已有项目的 Trellis 版本不是 0.6.17 时，默认**拒绝**（补丁锚点依赖上游原文）；加此项强行尝试 |
| `--trellis-pkg <spec>` | 内网 / 离线：用本地 tgz 或私有源的包代替 `@mindfoldhq/trellis@0.6.17`（如 `./mindfoldhq-trellis-0.6.17.tgz`，可先在有网机器 `npm pack` 得到；相对路径按当前目录解析） |
| `--git-init` | 项目目录不是 git 仓库时先 `git init`（否则 pre-commit hook 会被跳过并给出提示） |
| `--dry-run` | 只打印计划 |

本机已装的全局 `trellis` 恰为 0.6.17 时直接使用，否则走 `npx -y -p @mindfoldhq/trellis@0.6.17 trellis`。固定的版本写在 `package.json` 的 `config.trellisVersion`，是唯一来源。

**升级（`update`，v3 起）**：项目装过之后，以后升级 trellis-plus 只需一条命令。`npx` 会缓存旧版本，所以要带 `@latest`：

```bash
npx @luke8050/trellis-plus@latest update <project>
npx @luke8050/trellis-plus@latest update <project> --dry-run   # 先看计划和 trellis 的变更预览
```

`update` 依次做：① 预检 → ② 把受保护文件复制到 `.trellis/plus/backup/<时间>/protected/` → ③ 用固定版本执行 `trellis update --force`（项目 Trellis 版本落后时加 `--migrate`）→ ④ 校验受保护文件，被改动/删除的从备份还原、被新增的删除 → ⑤ 按**上次的选项**重新 `apply`（没有记录则 `--all`）→ ⑥ `doctor`。

| | 内容 |
|---|---|
| **逐字节保留** | `.trellis/spec/`、`.trellis/tasks/`、`.trellis/workspace/`、`.trellis/.developer`、`.trellis/.current-task`（上游自己也保护这五项）；另加 `.trellis/config.yaml`（`trellis update --force` 会重写它，已用真实 0.6.17 验证，所以由 `update` 校验并还原） |
| **直接覆盖** | Trellis 管理的其余文件（`.trellis/scripts/`、`agents/`、`workflow.md`、`.opencode/` 下的 agents / lib 等）和 trellis-plus 随包文件（`.trellis/plus/gate.mjs`、模板、`plus-*` skills / agents）。你自己新增、Trellis 不管理的文件不动 |
| **例外** | 位于 `.trellis/spec/` 内的随包指南（`plus-testing-guide.md` 等）：你改过就保留，新版本写到 `*.plus-new` |
| **备份** | `.trellis/plus/backup/<时间>/`（trellis-plus 覆盖的文件，及受保护文件的完整副本；受保护快照保留最近 3 份，更旧的备份目录也会清理）、`.trellis/.backup-<时间>/`（Trellis 覆盖的文件） |

`.trellis/plus/plus.config.json` 同样保留，但 `apply` 会更新其中 `version` 键为当前工具版本（其余键与排版不变）。

项目的 Trellis 比 0.6.17 新时拒绝执行（`--allow-downgrade` 才退回）；Trellis 版本变化（升级或 `--allow-downgrade` 降级）时，它的新 `config.yaml` 另存为 `.trellis/config.yaml.trellis-new`，由你合并新增段落。选项同 `install`：`--dry-run`、`--allow-version`、`--trellis-pkg <spec>`。

**分步方式**（已经自己跑过 `trellis init` 的项目）：

```bash
# 方式一：直接用 npm 上的版本（无需全局安装）
npx @luke8050/trellis-plus apply <project> --all

# 方式二：全局安装
npm i -g @luke8050/trellis-plus
trellis-plus apply <project> --all

# 方式三：从源码
git clone https://github.com/luke8050/trellis-plus.git
node trellis-plus/trellis-plus/trellis-plus.mjs apply <project> --all
```

`<project>` 是包含 `.trellis/` 的目录，工具本身放哪都行（自动探测已由 Trellis 初始化的 `.opencode/`、`.codex/`、`.omp/`、`.pi/` 并生成对应格式资产与补丁）。先看会改什么：

```bash
npx @luke8050/trellis-plus apply <project> --dry-run
```

装完**重启你的 Agent 会话**，让它重新读取 workflow / agents / skills。

### 装了什么

- 通用新增：`.trellis/plus/{gate.mjs,plus.config.json,templates/}`、`.trellis/spec/guides/`
- 平台新增（按已探测平台自动渲染对应格式，多平台共用 `.agents/skills/` 自动去重）：
  - **OpenCode**：`.opencode/agents/plus-design-reviewer.md`、`.opencode/skills/plus-{draft,test-gate,ocr-review,bugfix}/`、`.opencode/commands/plus-grill-design.md`
  - **Codex CLI**：`.codex/agents/plus-design-reviewer.toml`、`.agents/skills/plus-{draft,test-gate,ocr-review,bugfix,grill-design}/SKILL.md`
  - **OMP**：`.omp/agents/plus-design-reviewer.md`、`.omp/skills/plus-{draft,test-gate,ocr-review,bugfix}/`、`.omp/commands/plus-grill-design.md`
  - **Pi**：`.pi/agents/plus-design-reviewer.md`、`.agents/skills/plus-{draft,test-gate,ocr-review,bugfix}/`、`.pi/prompts/plus-grill-design.md`
- 打补丁：`workflow.md`（块级插入 + `planning`/`in_progress` 及 Codex `*-inline` breadcrumb）、`task.py`（`start` 前置门禁）、各平台 `trellis-{implement,check}.{md,toml}`、OpenCode `trellis-context.js` / OMP `extensions/trellis/index.ts` / Pi `extensions/trellis/index.ts`、`AGENTS.md`（编码规范块）、`.git/hooks/pre-commit`
- 把 `.trellis/plus/` 与对应平台目录的新增文件提交进仓库，队友不用装工具，直接 `node .trellis/plus/gate.mjs …`

## 命令

| 命令 | 作用 |
|---|---|
| `install [<project>] [-u <名字>] [--<agent>...] [--agent <名称>] [--dry-run] [--allow-version] [--trellis-pkg <spec>] [--git-init]` | **一条命令**：固定版本 Trellis 0.6.17 `init`（默认 `--opencode`，支持 `--codex` 等其他 agent）+ `apply --all` + `doctor`（详见上面的"安装"） |
| `update [<project>] [--dry-run] [--allow-version] [--allow-downgrade] [--trellis-pkg <spec>]` | **升级已装项目**：固定版本 `trellis update --force` + 按上次选项 `apply` + `doctor`；`spec/ tasks/ workspace/ .developer config.yaml` 等逐字节保留（详见上面的"升级"） |
| `apply <project> [--dry-run] [--all] [--force]` | 安装 / 升级。幂等；升级时清理旧版本装过而当前版本不再提供的文件（本地改过的保留并告警） |
| `status [<project>] [--all] [--json]` | 查看激活任务的流程进度（读 `task.json` 的 `meta.plus_progress`，支持 feature 与 bugfix 流程及子任务继承级别） |
| `doctor <project> [--fix]` | 体检：文件是否齐全、补丁是否被 `trellis update` 冲掉、配置是否合法。**每次 `trellis update` 之后跑一次** |
| `revert <project> [--purge]` | 还原所有补丁；`--purge` 连随包文件一起删 |

`--all` = `--hard-gate --patch-plugin --patch-agents --git-hook --coding-rules`（会改写 `.git/hooks/pre-commit` 与两个 agent 文件，并在 `AGENTS.md` 末尾追加一个 `trellis-plus:begin:rules` 编码规范块——英文 6 条，防过度防御 / 过度设计 / 顺手改动；`--no-coding-rules` 不写入或移除；`install` 默认写入，`update` 也会补上）。

`plus.config.json` 属于项目，`apply` 不会覆盖它，只会把工具版本号（读自工具自己的 `package.json`）写进 `version` 这一个键，`doctor` 会核对。

## 工作流分级

AI 先看代码给出级别建议与理由，你在对话里选定后才继续：

| 级别 | 适用 | 规划产物 | 额外门禁 |
|---|---|---|---|
| **S** | 文档、注释、配置文案、纯测试、不改行为的重命名；建议不动 Service / Controller | `prd.md` | align · 单测门禁 · hook |
| **M** | 建议 ≤ 3 个 Service / Controller、同一 Maven 模块、不涉及库表 / 对外契约 / 事务并发；**不做独立设计评审（仅 L）** | + `design.md`、`implement.md` | + lint-plan |
| **L** | 其余 | + `research/code-map.md`、独立设计评审 | 全部 |

一次 L 级任务的主干（编号是 Trellis 的步骤 id，不是执行顺序）：

```
1.0 创建任务 + 定级（AI 建议 → 你选择 → gate tier）
1.2 [L] 勘探，写 code-map（澄清与起草复用，不重复读代码）
1.1 澄清：建议输入 /grill-me（没装可跳过），结论记入 prd.md 决策记录 → gate align
1.6 [新会话] 起草 design + implement → gate lint-plan
1.7 [L，新会话] 设计评审（最多 1 轮）：先列问题与修改方案，你确认后才改 → gate design-review
1.3 配置上下文 → 1.4 task.py start（复查该级别的全部计划类门禁）
2.1 实现 → 2.2 check → 2.4 单测门禁（唯一一次真跑 Maven）→ 2.5 OCR 分诊
3.3 更新 spec → 3.4 提交（git hook 再查一遍）
```

阶段之间靠文件交接，建议每个阶段新开会话。`gate status <task>` 随时打印下一步。

## Bug 修复流程（flow bugfix）

修复**已提交 / 已发布功能**的缺陷时，不走 S/M/L 分级，也不写 `prd.md`、不跑 `align`：流程维度与级别正交，写在 `task.json` 的 `meta.plus_flow`。

```bash
node ./.trellis/plus/gate.mjs flow <task> bugfix --from <产生缺陷的原任务目录名>   # 设为 bugfix 流程（--from 可省）
node ./.trellis/plus/gate.mjs seed <task>                                           # 只生成 bugfix.md
node ./.trellis/plus/gate.mjs bug-plan <task>                                       # task.py start 前自动检查
```

一份 `bugfix.md` 讲清楚：现象与复现 → **根因**（`文件:行#符号` 锚点，gate 核对真实存在）→ **修复方案**（改哪个类/方法、改成什么逻辑、为什么能消除根因、什么保持不变，≥ 40 字）→ 允许改动文件 → **回归测试**（`类#方法`，必须新增或修改）→ 影响面 → 高风险处置（改 pom / SQL 时必填）→ 范围确认。

- `bug-plan`（开始前）：章节齐全、根因锚点真实、修复方案写清楚、允许改动文件与回归测试存在，并前置检查规模/高风险（pom/SQL、>3 个 Service/Controller 或跨模块）；规划阶段“修复前”列可填 `待先红验证`（无需在 `task.py start` 前改代码）。
- `bug-verify`（并入 `test` 与 `pre-commit`）：①范围锁：`bugfix.scopeLock` 默认 `confirm`，改了第 4 节没列的非测试文件会**阻断并要求向用户确认**，用户同意后记入第 8 节“范围确认”或补进第 4 节即放行；`error` 为严格模式（仅认第 4 节，第 8 节不放行）；`off` 关闭；测试文件不受限。②**修复必须带单元测试**：回归测试方法必须出现在本次改动里（不论改的是不是 Service），第 5 节“修复前”须回填实测失败命令与摘要，其测试类并入 Maven 运行。③超过 3 个 Service/Controller 或跨模块时，拆任务、改 `flow feature` + L 级，或经用户确认后在第 7 节写明回滚/兼容方案并附 `用户确认`；改 pom/SQL 无第 7 节处置说明则失败；事务/并发/缓存注解、改动过大只告警。
- `seed` 会把 `bugfix.md`（以及原任务的 `prd.md`/`design.md`）注入 `implement.jsonl` / `check.jsonl`；OCR 与 git hook 照常；OCR 背景材料改为根因 + 修复方案 + 允许改动文件 + 回归测试。
- 第二阶段（未做）：红绿校验（在原版本上跑回归测试确认先红）、模块级 Maven 命令（`testGate.moduleCommand`）。

## 门禁命令

`gate.mjs` 随仓库提交，队友无需安装本工具：

```bash
node .trellis/plus/gate.mjs <command> [task]
```

| 命令 | 作用 |
|---|---|
| `tier <task> [S\|M\|L] [--reason]` | 查看 / 设置级别；S 与 M 必须写原因；**级别以人的选择为准**：工作区或计划（`lint-plan` / `test`）超出建议规模时只告警，并把建议级别记入 `meta.plus_tier_suggested` / `plus_tier_override` |
| `seed <task>` | 按级别生成文档模板（替换 Trellis 自带的 `TBD` 骨架） |
| `align <task>` | `prd.md`：对齐状态、待确认问题清零、决策记录非空、需求编号 `R<n>` |
| `anchors <task>` | 核对 `design.md` / `implement.md` / `code-map.md` 里的 `文件:行#符号` 锚点是否真实存在 |
| `lint-plan <task>` | 体积上限、占位符、锚点、章节完整性、需求覆盖矩阵、影响分析（≥ 5 处引用须标高风险）、测试矩阵 |
| `flow <task> [bugfix\|feature] [--from]` | 查看 / 设置流程；bugfix 流程无级别、无 prd、不跑 align |
| `bug-plan <task>` / `bug-verify [--base] [--staged]` | bugfix 流程：开始前检查 `bugfix.md` / 范围锁、回归测试、风险信号（后者并入 `test`、`pre-commit`） |
| `design-review <task>` | L 级：报告头 `阻塞：N` 与表格一致，每个阻塞在 resolution 里都有采纳 / 驳回（驳回须给证据） |
| `test [--run] [--base] [--staged]` | 单测门禁；`--run` 按模块执行 Maven |
| `ocr [--run] [--inspect] [--force --reason]` | OCR 与分诊；报告过期判定以"报告与其分诊中较新者"为基准 |
| `pre-commit [--hook]` | test + ocr；`--hook` 只看已暂存文件 |
| `gates` / `matrix` / `usage` / `status` | 当前开关、覆盖矩阵、按阶段 token 统计、下一步（均 0 token） |

**进度记录与查看**：各门禁通过 / 失败时自动把流程写进 `task.json` 的 `meta.plus_progress`（兼容读取旧 `meta.plus_flow` 对象；含流程/级别、全部步骤、每步 done/todo、当前步骤）。查看：`node trellis-plus.mjs status [<项目>] [--all] [--json]`——默认列出 `in_progress` 与当前会话任务，显示进度条与每一步 ✔ ▶ ○；`--all` 列出全部任务；`--json` 供脚本使用。

任务选择顺序：`--task` > `TRELLIS_PLUS_TASK` > 会话任务 > 唯一的 in_progress 任务；多个且无提示时不猜——命令行报错，hook 里降为告警。整体绕过：`TRELLIS_PLUS_SKIP_GATE=1`。

## 配置

`.trellis/plus/plus.config.json` 属于项目，只写要覆盖的键：

| 键 | 说明 |
|---|---|
| `profile` | `strict` / `standard`（默认）/ `light` |
| `gates.<name>` | 覆盖单项：`error` 阻断 / `warn` 告警 / `off` 关闭；非法值让所有 gate 命令退出 2，不会静默放行 |
| `limits` | 文档体积上限（prd 10 KB、design M 12 KB / L 30 KB、implement 20 KB、合计 60 KB） |
| `tiers.maxClassesM` | M 级允许改动的 Service / Controller 上限（bugfix 流程同用此上限） |
| `bugfix.*` | `scopeLock`（`confirm` 默认：超界阻断直到用户确认记入第 8 节或补进第 4 节 / `error` 严格只认第 4 节 / `off`）、`warnFiles`（5）、`warnLines`（200）；开关 `gates.bugfix` |
| `testGate.*` | `methodLevel`（`warn` / `error` / `off`）、`runCommand` / `runCommandRoot`、包含与排除路径 |
| `ocr.*` | `mode`（`auto` / `cli` / `delegate`）、`maxRerun`、`blockingSeverities` |
| `hook.runTests` | hook 里是否真跑 Maven（默认只做静态检查） |

standard 档下 `designReview` 为告警、`manifests` 关闭，其余（含 `hook` 与 `bugfix`）默认阻断；`light` 档下 `hook`、`bugfix` 等降为 `warn`。要让 hook 只提示不阻断可用 `"gates": {"hook": "warn"}` 或 `profile: light`。`node .trellis/plus/gate.mjs gates` 查看当前生效值。

## 仓库结构

| 路径 | 内容 |
|---|---|
| `trellis-plus/` | npm 包本体：`trellis-plus.mjs`（安装器）、`assets/`（gate.mjs、模板、skills、agents、workflow 块）、`test-harness/`（回归套件） |
| `docs/` | [方案介绍](./docs/方案介绍.md)（为什么这样做、验证到什么程度）、[使用说明](./docs/使用说明.md)（安装、流程、排错）、[HANDOFF](./docs/HANDOFF.md)（交接记录） |

## 开发与测试

```bash
# 先在空目录生成上游 BASE（仓库已移除上游产物，并需删掉 .git）
mkdir -p /tmp/trellis-base && (cd /tmp/trellis-base && npx -y -p @mindfoldhq/trellis@0.6.17 trellis init --opencode -u regression -y && rm -rf .git)
cd trellis-plus
TRELLIS_DEVELOPER=<任意名字> BASE=/tmp/trellis-base bash test-harness/run-regression.sh
```

- 必须用 bash；退出码 = 失败断言数。
- 全程使用假 `ocr` / 假 `mvn` / 夹具，不联网。
- 每条门禁规则都有正例、反例，以及**反向对照**：临时把规则逻辑改坏，同一条断言必须失败。规则在自身变异下仍然通过，说明测试是假的。
- 实测结果（macOS，兼容 Linux / GNU coreutils）：**1067 通过 / 0 失败 / 1 跳过**（跳过的是 v1.1 → v2 升级用例，需 `V11_TOOL`）。

发布新版本只需改 `package.json` 的 `version` —— 安装器从那里读版本号并写进项目的 `plus.config.json`，仓库里没有第二处硬编码的版本。

## 已知限制

- **OCR 的失败语义未验证**：报告结构与命令行参数已按真实 `ocr` 输出校准，但失败退出码、`critical` 级报告没有真实样本。
- **真实 Maven 未验证**：运行命令只用假 `mvn` 验证了拼装、分组与退出码。
- **CodeGraph、真实 OpenCode 里 skills / agents 的触发行为、真实 token 用量**均未在内网环境验证。
- 方法级单测检查按方法名近似匹配；Controller 只按文件检查。

细节见 [docs/HANDOFF.md](./docs/HANDOFF.md)。

## License

MIT © trellis-plus contributors
