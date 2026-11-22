# HANDOFF — trellis-plus v2 编码进度交接

> 生成于 2026-10-12，基于上一会话的全部上下文与**实际读取/执行过**的文件。未读取、未执行、未验证的内容均已标注。
> 旧版 HANDOFF（含 v1.1 时代的任务定义）已被本文件取代；v1.1 的历史文档在 `trellis-plus/docs/archive/`。

> **【2026-10-23 更正】** 本文 §0、§2.7、§5 及 §1.4 的行数仍是旧会话状态（421 通过、无 Git、交付 zip、沙箱路径 `/home/claude/work/...`）。现状：项目是 GitHub 仓库 `luke8050/trellis-plus`，以 §8、「v2.2 变更」与文末「v2.3 会话进度」为准；回归当前 640 通过 / 0 失败 / 1 跳过。

> **【2026-11-14 更新】** 版本现为 **3.0.0**：新增 `install`（一条命令装固定版本 Trellis 0.6.17 + trellis-plus）与 `update`（升级已装项目并保留使用痕迹）。最新状态、设计决策与“哪些文件 AI 可忽略”见文末「v3.0.0 会话」。回归现为 728 通过 / 0 失败 / 1 跳过。

> **【2026-11-14 再更新】** 版本曾升至 **3.1.0**（级别以人为准、task.json 流程记录与 `status` 命令、AGENTS.md 编码规范；见文末「v3.1.0 会话」，回归 819 通过 / 0 失败 / 1 跳过）。

> **【2026-11-22 更新】** `package.json` 版本号对齐为 **3.2.0**（含 bugfix 流程与 P0–P2 跨版本收口修复：进度字段迁至 `meta.plus_progress` 解决与 `meta.plus_flow` 冲突、`trellis-implement` 补丁引导读取根 `AGENTS.md` 编码规范、`standard` 档 `hook` 恢复为 `error` 阻断；见文末「2026-11-22 P0–P2 修复」，回归 **1067 通过 / 0 失败 / 1 跳过**）。

## 0. 30 秒摘要

- **做什么**：`trellis-plus` 是给已 `trellis init`（Trellis 0.6.17，OpenCode 平台）的项目加一层确定性门禁 + S/M/L 分级流程的 Node 脚本；目标项目是 **Java 8 + Maven 多模块 + JUnit5 + Mockito**（不用 JaCoCo）。本轮是 v1.1 → **v2 优化编码**。
- **状态**：计划内任务 **T0–T11 全部编码完成**；回归 **421 通过 / 0 失败**（假 ocr、假 mvn、夹具；两次运行逐行一致，约 48 秒；从全新解压副本再跑也是 421/0）。
- **没验证的**：ocr 真实 JSON 输出与退出码、真实 Maven、CodeGraph、`/grill-me` 与评审 agent 在真实 OpenCode 中的表现、真实 token 用量。**这些只能在内网/真实环境验证。**
- **没有 Git**：项目目录不是 git 仓库（`git rev-parse` 报 not a git repository）。工作区 = 沙箱目录 `/home/claude/work/trellis-plus`，**沙箱可能不会在新会话保留**；可靠的源头是交付物 `trellis-plus-v2.zip`（见 §2.7）。
- **不要重复实现任何已完成内容**。剩余工作是验证与校准（§4），不是新功能。

## 1. 项目背景

### 1.1 目标与需求
- 降 token：规划阶段文档与每轮面包屑变小；只有 L 级走完整流程。
- 提质：与用户的澄清记录进 `prd.md`；设计文档可被人在约 20 分钟内评审；一个独立评审员；代码锚点必须真实。
- 保障：每个被改的 Java Service/Controller 必须有同模块、本次改过、含 `@Test` 的单测；OCR（alibaba/open-code-review）严重级别分诊；git pre-commit hook 兜底。
- 方案文档（用户提供，已导出为 md）：《trellis-plus v2 工作流优化方案（降 token · 可评审 · 集成 drill-me）》。**方案是"做减法"**：删 alignment 门禁、三 reviewer、REQ/DES/IMP/TEST ID 链、hash 绑定；保留已验证的 hook、agent 补丁、单测门禁、OCR 分诊。

### 1.2 技术栈与环境
- 代码：Node ≥ 18（零依赖，ESM `.mjs`）；依赖项目里的 `python3 .trellis/scripts/task.py`；bash 脚本做回归。
- 目标项目：Java 8、Maven 多模块、JUnit5、Mockito（具体版本与模块结构：**待确认**）。
- 外部工具：`ocr`（alibaba open-code-review，要求 ≥ 1.9.0，git ≥ 2.41）；用户在内网使用 OpenCode。
- 沙箱（本会话）：node 22、python 3.12、java 21；**无 mvn、无 ocr、无 sudo**；`/bin/sh` 是 dash，**所有脚本必须用 bash**。

### 1.3 用户的硬性要求（来自最初指令，新会话须继续遵守）
1. 先读 HANDOFF 与项目源码，**以最新实际代码和用户明确需求为准**；HANDOFF 与代码不一致先分析差异并告知用户，再动手。
2. 遵循方案决策；认为方案有问题，先说明原因和影响，再提建议，**等用户确认**。
3. **每个新增/修改的门禁规则必须有正例、反例，并做"临时破坏逻辑确认断言会失败"的反向对照**；对修改过的 service/controller 类按项目测试规范补/更新单测（Java 8 + Maven 多模块 + JUnit5 + Mockito，不用 JaCoCo）。
4. 所有 shell 脚本用 bash；多处替换的补丁脚本**先全部断言再统一写出**，写后用特征串计数确认。
5. 如实报告测试与构建结果；无法验证的（内网、ocr 真实输出、CodeGraph）明确标"未验证"。
6. 每完成一个任务更新本文件进度记录，保证可再次交接。
7. 用户明确说过："golden sample 脱敏后与具体需求无关"（已按此做成虚构通用样例）；"我在内网维护的是 Java 项目，要求改 service/controller 要补 Java 单测"（由单测门禁在用户的 Java 项目里强制）。

### 1.4 关键目录与文件（`trellis-plus/`）
| 路径 | 职责 | 行数 |
|---|---|---|
| `trellis-plus.mjs` | 安装器：`apply` / `doctor` / `revert` | 550 |
| `assets/plus/gate.mjs` | 门禁脚本（安装到项目 `.trellis/plus/gate.mjs`，随项目提交） | 1343 |
| `assets/plus/plus.config.json` | 项目所有配置（apply 不覆盖） | 51 |
| `assets/plus/templates/{prd,design,implement,code-map}.md` | `gate seed` 用的模板（占位符 `【填写：…】`） | 32/117/37/31 |
| `assets/spec/plus-doc-samples/{prd,design}.md` | 虚构通用样例（订单防重复提交），**兼作 lint-plan 正例夹具** | 34/128 |
| `assets/spec/plus-testing-guide.md` | Java 8 + JUnit5 + Mockito 测试规范（v1.1 起保留） | 80 |
| `assets/agents/plus-design-reviewer.md` | 唯一评审 agent（用户评审提示词 + 报告头 + 第 2 轮增量） | 90 |
| `assets/skills/{plus-draft,plus-test-gate,plus-ocr-review}/SKILL.md` | 三个 skill | 41/37/48 |
| `assets/commands/plus-grill-design.md` | 可选命令 `/plus-grill-design` | 10 |
| `assets/workflow/{index,phase1,phase2}.md` | 注入 workflow.md 的块（共 6996 字节） | 24/30/21 |
| `assets/patches/agent-{implement,check}.md` | 注入两个原生 agent 的补丁 | 8/5 |
| `test-harness/run-regression.sh` | 回归（A–U 共 19 组） | 1092 |
| `test-harness/{fake-ocr/ocr,fake-mvn/mvn,mkjava.sh,smoke_load.mjs,fixtures/}` | 假 ocr、假 mvn、Java 场景构造、plugin 加载冒烟、夹具 | — |
| `README.md`、`test-harness/README.md`、`docs/FINAL-DEV-PLAN.md` | 文档（FINAL-DEV-PLAN 含实测数字与未验证清单） | 73/30/66 |

沙箱里的其他目录（**非交付物**）：`/home/claude/work/base`（用户上传的 `trellis-opencode.zip` 解压，BASE，未改动）、`snapshot`（会话开始时的 v1.1 `trellis-plus` 原样快照，用作 `V11_TOOL`）、`evidence/`（T0 与最终回归日志）、`build/`（编写 gate 时的临时分段文件，**已过期，勿用**）。

### 1.5 已确认的决策及原因
| 决策 | 原因 |
|---|---|
| tier 由**人**决定，存 `task.json` 的 `meta.plus_tier`（+`plus_tier_reason`） | 与 Trellis 原生 `set-meta` 同位置，实测 start/set-branch/finish 后保留；兼容读 v1.1 `.plus-lightweight`（视为 S） |
| S：只 prd，**不得改 Service/Controller**；M：≤3 个 Service/Controller、同一模块；L：其余 | 方案 §2；规则由 `tier`、`lint-plan`、`test` 三处强制 |
| 步骤只有 **1.6 起草、1.7 评审**，无 1.8；定级与澄清写在 index 块与面包屑 | 1.5 是 Trellis 原生步骤；少一个步骤号少一条面包屑 |
| 澄清用用户手动输入 `/grill-me`（AI 不能加载） | 该 skill 带 `disable-model-invocation`（来自旧会话抓取摘要，**未在 OpenCode 实测**） |
| OCR：首次不计，仅 critical/high 修复后可重跑，**最多重跑 2 次**（`ocr.maxRerun`），`--force` 越过（v2.1：须带 `--reason`，记入 `ocr-overrides.log`） | 方案里 `maxRounds=1/2` 几处写法不一致，按此解释（**用户未逐字确认**） |
| `design-review.md` 覆盖写；第 2 轮前主会话把旧版另存为 `design-review.r1.md` | 保持 reviewer 的输出路径固定 |
| 报告头 `阻塞：N` 必须与表格里"阻塞"行数一致 | 方案之外新增的机械核对，防头部被写错 |
| `--tune-context` 不再属于 `--all` | v2 文档合计 ≤ 60 KB，落在默认注入上限（32768/65536/131072 字节）内 |
| 只做一级追溯：PRD 的 `R<n>` → design 模块拆分/覆盖矩阵 → implement 测试矩阵 | 方案"砍 ID 链" |

### 1.6 与方案/旧交接文字不一致之处（已按 §1.5 处理）
- 方案 §9 写"`apply --drill-me <path>` 复制 skill、≤40 行兜底协议"，但 §4/§11 明确不复制不兜底 → **按后者**（只检测 `grill-me`/`grilling` 是否存在，缺失告警；**v2.1 已删除该检测**）。
- 旧 HANDOFF 说 golden sample 是独立文件；实际在 `design-review-grilling.md` 内且未脱敏 → 已改做虚构通用样例。

## 2. 开发进度

### 2.1 状态总表
| 编号 | 内容 | 状态 |
|---|---|---|
| T0 | 复跑基线（BASE=用户 zip）：45 通过 / 9 失败（9 条全是夹具过时；另有 2 条"假通过"） | **已完成且已验证** |
| T1 | 模板 + 样例 | 已完成且已验证（C 组、E 组、M 组断言） |
| T2 | 评审 agent | 已完成且已验证**文件内容与安装**；**真实评审效果未验证** |
| T3 | workflow 块 / 面包屑 / skills | 已完成且已验证（A、M 组）；**真实 OpenCode 里的行为未验证** |
| T4 | gate：tier/seed/align/anchors/lint-plan/design-review/matrix/status/usage/pre-start | 已完成且已验证（B–H 组） |
| T5 | 多模块 + 方法级单测门禁 | 已完成且已验证（I、J 组，假 mvn）；**真实 Maven 未验证** |
| T6 | hook 任务回退 | 已完成且已验证（L 组） |
| T7 | OCR 调整 | 已完成且已验证（K 组，假 ocr）；**真实 ocr 输出/退出码/`--background-file` 未验证** |
| T8 | 安装器 | 已完成且已验证（A 组，含 v1.1→v2 升级、doctor、幂等、revert 字节还原） |
| T9 | 回归迁移 | 已完成且已验证（421/0） |
| T10 | 文档 | 已完成 |
| T11 | `/plus-grill-design` | 已完成且已验证**安装/卸载**；真实 OpenCode 里未试 |
| 正在实施 | 无 | — |

### 2.2 相对 v1.1 快照的文件变更与目的
- **新增**：`templates/{prd,code-map}.md`（v2 结构）、`assets/spec/plus-doc-samples/`、`assets/agents/plus-design-reviewer.md`、`assets/skills/plus-draft/`、`assets/commands/plus-grill-design.md`、`test-harness/fake-mvn/mvn`、`fixtures/lint/code-map.md`、`docs/archive/`。
- **重写**：`assets/plus/gate.mjs`（1108→1343 行）、`trellis-plus.mjs`（517→550）、`templates/{design,implement}.md`、`assets/workflow/*.md`（9511→6505 字节）、`plus.config.json`、两个 agent 补丁、`plus-test-gate`/`plus-ocr-review` skill、`run-regression.sh`、三份 README/FINAL-DEV-PLAN、`fixtures/lint/implement.md`。
- **删除**：三个旧 reviewer（`plus-design-accuracy/req-coverage/impact-analysis.md`）、`plus-align`、`plus-planning-depth`、`plus-design-review-rubric.md`、`templates/alignment.md`、`fixtures/lint/{alignment,prd,design}.md`、`docs/wip/`；旧文档移入 `docs/archive/`。
- 小改：`mkjava.sh` 的提交加了 `--no-verify`。

### 2.3 已执行的测试与验证（实际结果）
| 命令 | 结果 |
|---|---|
| `BASE=<unzipped trellis-opencode> bash test-harness/run-regression.sh`（v1.1 源码，T0） | 45 通过 / 9 失败，连跑两次一致；对照实验证实 9 条原因（夹具缺 alignment、hook 拦夹具提交、会话回退语义变化） |
| `BASE=… V11_TOOL=<v1.1 快照> bash test-harness/run-regression.sh`（v2，最终） | **421 通过 / 0 失败 / 0 跳过**；分组 A30 B29 C20 D27 E60 F25 G29 H22 I45 J21 K55 L35 M23；其中 112 条为反向对照；约 48 秒 |
| 同上，不带 `V11_TOOL` | 仅 1 条 v1.1→v2 升级用例显示 `SKIPPED`，其余照常（不会静默通过） |
| 在全新目录解压 `trellis-plus-v2.zip` 后跑 `help` 与完整回归 | 421/0 |
| `node --check trellis-plus.mjs`、`node --check assets/plus/gate.mjs` | 通过 |
| 实测体积 | planning 面包屑 1634→**819** 字符，in_progress 1397→**1196**（BASE 449/871；[plus] 行 369/324，≤400）；skills+agents+指南随包文本 40446→31870 字节 |

证据日志在 `evidence/`（`t0-run1/2.log`、`t0-diag.log`、`final-regression.log`、sha256 清单）。
未做：任何真实 Maven、真实 ocr、真实 OpenCode、Windows、Java 8 编译（Java 夹具只是被扫描的文本，不编译）。

### 2.4 已发现并解决的问题
1. v1.1 基线有 2 条"假通过"（`inventory file without a step fails`、`untraced PRD id fails`，被别的失败顶掉）→ 所有断言现在同时检查期望文案。
2. `task.py create` 生成带 `TBD` 的 prd 骨架 → `seed` 识别并替换，否则 `align` 永远过不了。
3. Trellis 自带 `00-bootstrap-guidelines` 恒为 `in_progress` → 任务回退候选必须排除 `^00-bootstrap`。
4. 重写 pre-commit 时丢了"hook 下无任务则跳过 OCR"（会拦所有非任务提交）→ 已恢复，L 组覆盖。
5. OCR 背景里任务标题无上限（会截掉末尾评审指令）→ 截 120 字符。
6. 带状态的反向对照会污染自己（重复 `--run` 触发重跑上限）→ 检查函数一律用新任务。
7. `revert --purge` 会留空的 `templates/` 目录 → 加了 `pruneEmptyDirs`。
8. T0 里"no_task 面包屑 4091→6290"是测量误差（正则吞了 Phase Index），真实 no_task 块没变。

### 2.5 尚未解决 / 已知缺陷 / 风险
- **ocr JSON 格式未知**：`extractFindings` 靠"含 文件+行+消息 键的对象"猜（`FINDING_KEYS`），仅对 5 种推测夹具验证。真实报告可能让它漏报（漏报=放行，**高风险**）。
- **真实 Maven 行为未知**：`mvn -q -pl <module> -am test -Dtest=<classes> -Dsurefire.failIfNoSpecifiedTests=false` 是否符合内网父 pom/surefire 配置。
- 方法级检查按方法名近似（默认只告警）；`javaMethods`/`isPureInterface` 是正则近似；Controller 只按文件检查。
- 部分暂存（`git add -p`）时 hook 读工作区内容而非暂存内容（v1.1 已知限制，未改）。
- `gate.mjs` 变大（1108→1343 行），"瘦身"只在文本/面包屑上达成。
- 回归的**反向对照依赖 `gate.mjs` 中的精确字符串**（见 §3.6）：重构 gate 会让这些对照报"锚点找不到"。
- 评审 agent、`/grill-me`、`/plus-grill-design`、skills 在真实 OpenCode 中是否按预期加载/触发：**未验证**。
- S/M/L token 目标（60k/150k/320k）只是上限，未实测。

### 2.6 当前任务与中断前最后操作
没有进行中的任务。最后完成的操作：打包 `trellis-plus-v2.zip`、从解压副本重跑回归得 421/0、交付给用户；随后生成本交接文档（不改代码）。

### 2.7 交付物与 Git
- 交付物：`/mnt/user-data/outputs/trellis-plus-v2.zip`（含 `trellis-plus/`、`HANDOFF.md`、`evidence/`；zip 本身大小会随 HANDOFF 更新而变，**以下方源码文件的 sha256 为准校验**）与 `/mnt/user-data/outputs/HANDOFF.md`。
- Git：**无仓库**；分支/未提交修改均不适用；用户是否把 `trellis-plus/` 放进自己的仓库：**待确认**。
- 完整性校验（前 16 位 sha256）：`gate.mjs` 0f2b8722e97ddd2e、`trellis-plus.mjs` 27c914b9b9062962、`run-regression.sh` d0a62894f3dcef87。

### 2.8 进度记录：N0（2026-10-13，接手会话）
- 上传包实为 `Archive.zip`（含 `trellis-plus-v2/{trellis-plus,evidence}`、`trellis-opencode/`（即 BASE）、`HANDOFF.md`、`用户已确认问题和待优化点.md`）。已解压到 `/home/claude/work/{trellis-plus,evidence,base}`，快照 `snapshot-20261013`。
- sha256 前 16 位：gate.mjs 0f2b8722e97ddd2e、trellis-plus.mjs 27c914b9b9062962、run-regression.sh d0a62894f3dcef87 —— **三者全部与 §2.7 一致**。
- bash 复跑回归（BASE=base，无 V11_TOOL）：**413 通过 / 0 失败 / 1 跳过**，约 63 秒（日志 `evidence/n0-run1.log`）。与 421 的差 8 条＝v1.1→v2 升级用例（需 `V11_TOOL`，包内没有 v1.1 目录；`docs/archive/` 只有文档）。除这 8 条外与 `final-regression.log` 逐行一致。代码未改，`diff -rq` 无差异。
- 环境与 HANDOFF 不同：本会话有 mvn 3.9.11（但 Maven Central/npm 出口被代理拒绝，真实依赖无法下载）、python 3.13、node 22、java 21；无 ocr。
- 用户已在 `用户已确认问题和待优化点.md` 回答 §6 的 1–7 项并提出 5 条待优化点；N1 仍缺"带 finding 的真实 JSON"。

### 2.9 进度记录：用户确认的 5 条优化（2026-10-14，F0–F6）
**来源与差异**：2026-10-13 19:59–20:02（N0 之后、本轮之前）`trellis-plus/` 被不明来源改过 8 个文件（OCR：`ocr llm test`、委托模式、`ocr.mode`、`comments[]` 为唯一来源、partial 警告、stdout 兜底、删版本校验、`fixtures/ocr/real-*.json`）。快照 `snapshot-20261013`（N0 原始）与 `snapshot-20261014-pre-F`（接手本轮时状态）都在 `/home/claude/work`。当时回归 427/4 失败（4 条是已被删逻辑的旧用例）。本轮把它当作"已写完待验证"，补测试，未重写。

**用户决定**：优化 1–4 按我的建议；prd 按功能 `###` 分组；单测/Maven 相关**保持现状（N2 不做）**。

| 编号 | 内容 | 关键改动 | 验证 |
|---|---|---|---|
| F5 OCR | 校准真实 v1.9.8 结构；`ocr llm test` 失败→委托模式；去版本/git 校验 | 新增：`summary.comments` 与提取条数对账（不符=error）；用 3 个 `ocr.mode`（auto/cli/delegate）补正反例；4 条过期用例替换 | K 组 91 条；每条规则有反向对照 |
| F1 prd | 需求按 `### 功能` 分组，每组一张表 | `sectionItems` 改读所有表（之前第二张表头会被当无编号需求）；无分组/空分组仅告警；note 含 `N function group(s)`；背景文件读全部分组 | D 组 38 条 |
| F2 design | 新增 `## 6 数据库变更`；5 节去"数据结构""主流程"，关键逻辑改树形伪代码，字段与口径只写改动字段 | 后续章节顺延：7 异常与边界 / 8 影响分析 / 9 非功能(M 可省，同 2) / 10 依赖 / 11 覆盖矩阵 / 12 开放问题；`DESIGN_ALWAYS` 新增数据库变更（M/L 都必需，"无变更：原因"合法）；样例、reviewer、plus-draft 同步 | E、M 组 |
| F3 implement | 精简：只留 文件 / 改什么 + 测试矩阵(对应R/类/用例/类型) + 测试豁免 | 删 单测/验证命令/回滚点/手工验证清单/提交前验证 与"预期"列；体积上限 20480 **未改**（用户未要求） | M 组（模板≤1500 字节） |
| F4 workflow | Phase 1 流程图按执行顺序一步一行 | 编号不是笔误而是原生 1.1–1.4 与新增 1.6/1.7 顺序不一致；加"ids are NOT a sequence"；1.6/1.7 编号未改 | M 组 |
| F6 开关 | `profile`(strict/standard/light) + `gates.{align,lintPlan,designReview,manifests,test,ocr,hook}`=error/warn/off；`gate gates` 清单；`doctor` 校验 | 非法名/值 exit 2；去重：正式 `test --run` 只在 2.4，两个子 agent 补丁与 pre-commit 只做静态检查；1.7 不再手工重跑 lint-plan | N 组 46 条 + A 组 doctor |

**与我先前口头方案的偏离（请用户知悉）**：我曾说"`pre-start` 不再重跑 lint-plan"。实际**保留**了 pre-start 对计划类门禁的复查（它是 `task.py start` 的唯一权威检查；去掉会放过 lint-plan 之后改过的文档），改为删除工作流里手工重复的 `lint-plan`，并提供开关。需要更激进可设 `profile: light`/`gates.lintPlan: off`。

**回归**：`BASE=base bash test-harness/run-regression.sh` → **594 通过 / 0 失败 / 1 跳过**（v2.1；原 547 记录在 §7 之后曾因默认 profile 改动未同步而失效，见 §8）（跳过=v1.1 升级用例，缺 `V11_TOOL`），日志 `evidence/f-full-4.log`（`f-full-2.log` 的 538 是修正 `--output` 之前的版本）。反向对照共 147 条出现。源码 sha256 前 16 位（最终）：gate.mjs f434c12e5f6efc41、trellis-plus.mjs bd3b56ed60589195、run-regression.sh 674a4aeb04a9d718。

**未验证**：真实 `ocr` 的 `--output`/`--audience`/`--background-file`/退出码、`ocr llm test` 的真实退出码语义（假设 0=可用）、委托模式在真实 OpenCode 里的执行效果、critical 级别的真实报告形状、真实 Maven（按用户决定未处理）、CodeGraph、reviewer 对新 design 结构的真实评审效果、`profile` 预设（standard/light）取值是我的建议，用户未逐项确认。
**注意**：`real-partial.json` 是脱敏/改写后的 6 条合成样例，不是原始输出；原始输出（13 条、含公司路径）未放进交付物。

### 2.10 进度记录：真实 `ocr review --help` / `ocr llm test`（2026-10-14）
- **发现并修复**：真实 ocr **没有 `--output` 参数**（`ocr review --help`），之前版本传 `--output` 会直接失败。现在 `ocr review --audience agent --format json [-B <背景>]`，报告取自 stdout，gate 存成 `reviews/ocr-r<N>.json`，不回显到对话；stdout 没有 JSON=error；非零退出但有 JSON=告警；`jsonFromText` 接受以 `{`/`[` 开头的文档（忽略 `[ocr] …` 日志行）。
- 新增：`manifest.coverage` 中所选文件一个都没审完（`selected>0` 且 `completed=0`）=error，避免空 `comments` 被当作“无问题”。
- `fake-ocr` 改为与真实 ocr 一致：拒绝 `--output`，报告走 stdout（原 `FAKE_OCR_STDOUT_ONLY` 已删，新增 `FAKE_OCR_NO_JSON`、`FAKE_OCR_EXIT`）。
- `ocr llm test` 成功输出已见（`√ Connection test successful`），按退出码 0 判定可用；**失败时的退出码仍未验证**。
- 用户确认：profile 取值不调整。新增交付文档 `trellis-plus/docs/方案介绍.md`、`使用说明.md`，包根目录有 `优化进度.md`。

## 3. 代码实现细节

### 3.1 总体调用链
`trellis-plus.mjs apply <project> --all` → 复制资产到项目（`.trellis/plus/{gate.mjs,plus.config.json,templates/}`、`.trellis/spec/guides/{plus-testing-guide.md,plus-doc-samples/}`、`.opencode/{agents,skills,commands}/…`）→ 打补丁：`workflow.md`（块级替换 + `BREADCRUMBS`）、`task.py`（硬门禁：start 前调 `gate.mjs pre-start`）、`.opencode/lib/trellis-context.js`（让 reviewer 走 pull 式上下文）、两个原生 agent 文件、`.git/hooks/pre-commit`（`gate.mjs pre-commit --hook`，块标记 `# >>> trellis-plus >>>`）。manifest 在 `.trellis/plus/` 下记录文件 sha 以便 `revert`/升级清理。

### 3.2 `trellis-plus.mjs` 关键点
- `managedFiles()` 列出随包文件（含新增的 `assets/commands/`）；`pruneObsolete(manifest)` 清理 v1.1 遗留（sha 未变才删，本地改过的保留并告警）；`pruneEmptyDirs`。
- `patchPlugin`：`CTX_ORIG`（原文）、`CTX_V11`、`CTX_NEW`（`plus-design-reviewer`）三态，升级时 v1.1 → v2 改写；`unpatchPlugin` 两种都能还原。
- `warnSkills()`：仅检测 `grill-me`/`grilling` 是否存在，**v2.1 已删除**；`--align-skill` 只提示已移除。
- `doctor` 额外检查：`get_context --step 1.6/1.7/2.4/2.5` 可解析；`plus.config.json` 里 v1.x 键（`alignment`、`planning.idMode`、`planning.minAnchors`、`planning.minSectionChars`、`planning.maxReviewRounds`、`ocr.maxRounds`）只告警。
- 选项：`--dry-run --hard-gate --patch-plugin --tune-context --patch-agents --git-hook --all --force`；`--all` 会改写 `.git/hooks/pre-commit` 与两个 agent 文件。
- `trellis update` 可能覆盖这些补丁 → 需 `doctor --fix`（沿用 v1.1 约定）。

### 3.3 `gate.mjs` 主要函数
配置 `DEFAULT_CONFIG`/`loadConfig`；辅助 `Report`、`parseArgs`、`resolveTask`、`inProgressTasks`、`taskFromOpts`、`sectionsOf`、`parseTable`、`stripComments`、`placeholders`；
tier：`taskTier`（含 legacy 判定）、`writeTier`、`cmdTier`、`needTier`、`moduleOf`；
文档类：`verifyAnchors`、`anchorsGate`、`alignGate`、`lintPlan`、`cmdMatrix`、`designReview`、`manifestsCheck`、`preStart`、`cmdSeed`、`cmdUsage`、`cmdStatus`；
单测：`testGate`、`testCandidates`、`javaMethods`、`changedMethodNames`、`runTests`；
OCR：`ocrGate`、`extractFindings`、`parseTriage`、`matchEntry`、`hasCodeEvidence`、`latestOcr`、`hasBlocking`、`buildBackground`；入口 `main()`。

### 3.4 文档格式契约（gate 靠它们解析，改格式=改 gate+模板+样例+回归）
- **prd.md**：`对齐状态：已对齐|未对齐`（独占一行，HTML 注释内不算）；`## …需求…` 表/列表，每项以 `R<n>` 开头且唯一；`## …决策记录…` 表（首列 `D<n>`，列含 结论/来源/影响）；`## …待确认问题…` 为空或"无/None"。
- **design.md**（L 全部、M 可省 2、9；v2.1 起新增 6 数据库变更并顺延，见 §2.9；**v2.2 起已删除模块拆分并重排为 0–11，以文末“v2.2 变更”为准**）：`## 0 评审导读`、`1 背景与目标…`、`2 术语…`、`3 整体方案`（表 ≥2 行告警）、`4 模块拆分`（列 模块/职责/对应R/依赖）、`5 详细设计`、`6 异常与边界`（列含"对应测试"）、`7 影响分析`（列 符号/引用数/处置；引用数写 `命令 → 命中数`，≥ `highRiskRefs`(5) 须含"高风险"）、`8 非功能`、`9 依赖…`、`10 覆盖矩阵…`、`11 开放问题`。
- **implement.md**：`## 1 实施步骤`（`### 步骤 n：…`，路径用反引号；新增文件在步骤里写"新增"）、`## 2 测试矩阵`（列 对应R/类/用例/类型，类型只用 正常/边界/异常）、`## 3 测试豁免`（`- path.java: 原因(≥8 字)`，无则写"无"）。
- **code-map.md**：锚点 `文件:行#符号`；找不到写 `NOT-FOUND: … — 搜索：\`命令\``。
- **占位符**：`TBD|TODO|XXX|待补充|待定|<填写…>|【填写…】|{{…}}`；模板说明文字不得含这些词（HTML 注释会被剥离，但仍避免）。
- **design-review.md**：前 15 行含 `轮次：N`、`阻塞：N`、`需人工确认：M`；问题清单表含列"严重程度"（值 阻塞/建议）。**resolution**：`- #<编号> 采纳|驳回 — 说明`；驳回须含存在的 `path:line` 或 `prd.md`/`需求原文`。
- **ocr-triage.md**：首部 `Report: ocr-r<N>.json`；每个 finding 一行 `- [fixed|false-positive|deferred|pending] 文件(:行) — 说明`。
- 调用 ocr：`ocr review --audience agent --format json --output <task>/reviews/ocr-r<N>.json [--background-file <task>/reviews/ocr-background.md] <extraArgs>`。

### 3.5 关键业务规则
- **tier**：S/M 需 `--reason`(≥6 字)；`tier S` 在工作区已改 Service/Controller 时拒绝；`tier M` 超过 3 个类或跨模块拒绝；无 tier：带 v1.1 痕迹（`alignment.md`、`design-r*-(accuracy|coverage|impact).md`、`DES-n`）= legacy L（格式类降为告警，锚点/占位符仍 error），否则报错要求先定级。`gate lightweight` = 过时别名 → `tier S`。
- **pre-start**：S = align+manifests；M = +lint-plan；L = +design-review。`manifests` 要求 implement/check.jsonl 在 `[plus]` 之外还有真实条目。`TRELLIS_PLUS_SKIP_GATE=1` 绕过。
- **lint-plan 的 error（真实性类）**：占位符、锚点（文件/行范围/符号窗口 ±15）、必需章节缺失/为空、PRD 的 R 在模块拆分/覆盖矩阵缺失或引用了不存在的 R、影响分析无处置或高引用数未标高风险、implement 路径不存在且步骤未标新增、被改 Service/Controller 在测试矩阵缺类或缺 正常/边界/异常、体积（prd 10240、design M 12288/L 30720、implement 20480、code-map 20480、合计 61440 字节）、M 级 >3 类或跨模块。warn：备选方案不足 2、异常场景无测试、开放问题未勾选、R 无测试行。
- **单测门禁**：命中 `testGate.include`（`*Controller|*Service|*ServiceImpl.java`）→ 测试路径由 `testPathMap` 把 `src/main/java` 换成 `src/test/java`（保留模块前缀）+ `Test`/`Tests`；`Impl` 后缀可去；测试文件须本次改过且含 `@Test|@ParameterizedTest|@RepeatedTest|@TestFactory`；纯接口跳过；`--staged`（只看 index）/`--base <ref>`；`methodLevel` 默认 `warn`；`--run` 按模块（最近的 `pom.xml` 目录）分组执行 `runCommand`，根模块用 `runCommandRoot`；静态检查失败则不运行 mvn。
- **OCR**：critical/high 不可 deferred、误报须引用存在的 `path:line`；medium/low 误报理由 ≥10 字；缺 severity 视为 medium；源文件比“报告与其分诊中较新者”晚 >1s 即 STALE（v2.1 前基准只有报告）（只改 `.opencode/` 不算）；第 N 次重跑要求上一份报告含 critical/high，且 N ≤ 1+`maxRerun`；背景 ≤ `backgroundMaxChars`(3000 字符)，按"丢豁免→文件→决策→需求"收缩。`--inspect` 打印提取到的 findings 与所用键。
- **任务选择**：`--task` > `TRELLIS_PLUS_TASK`（无效值=用法错误 exit 2）> `task.py current --json` 的会话任务 > **唯一** in_progress 任务（排除 `00-bootstrap-*`）；多个且无提示 → 不猜：hook 里 OCR 降为告警，命令行报错；hook 下无任务 → OCR 跳过并提示。
- **hook**：`pre-commit --hook` 只看已暂存文件；暂存里没有源码文件直接放行；`hook.runTests`（默认 false）才在 hook 里跑 mvn。

### 3.6 回归 harness 机制（`test-harness/run-regression.sh`）
- 环境变量：`BASE`（必需）、`TOOL`、`ONLY=D,E`、`V11_TOOL`。退出码=失败数。假 ocr：`FAKE_OCR_FINDINGS_FILE/VERSION/REJECT_BACKGROUND/LOG`；假 mvn：`FAKE_MVN_LOG/FAIL`。
- 辅助：`check`（退出码+文案）、`chk`（静默）、`reverse <label> <次数> <旧串> <新串> <chk 参数…>`（对**已安装**的 gate.mjs 做精确字符串变异；锚点次数不符本身算失败；变异后检查必须失败，还原后必须再通过）、`edit/editall/dropline/dropsection`、`mkproj/mkplan/fill/tri`。
- 注意：很多 `reverse` 的"旧串"是 `gate.mjs` 里的逐字源码。**改 gate.mjs 后先跑回归，会看到"anchor does not occur exactly N time(s)"，需同步更新对应变异串**，不要删掉对照。
- 回归依赖 BASE 里 `00-bootstrap-guidelines` 是 `in_progress`（L 组前置断言会检查）。

### 3.7 不能随意修改的地方
- §3.4 的格式契约与模板/样例：三者须一起改（样例是 lint 正例）。
- 面包屑：每块 [plus] 行合计 ≤400 字符、不得含 HTML 注释、`[required]` 步骤（1.6/1.7/2.4/2.5）在面包屑里须有对应行（A 组断言）。
- `CTX_ORIG/CTX_V11/CTX_NEW`、`TASKPY` 补丁标记、hook 块标记：改了会破坏升级/还原。
- 退出码语义（0/1/2）与 `TRELLIS_PLUS_SKIP_GATE`。
- `plus.config.json` 是项目所有文件，`apply` 不能覆盖。

### 3.8 被否决/未选的方案
- 三个 reviewer + 3 轮 → 改为 1 个 + 最多 2 轮（费 token 且 v1.1 没证据显示更准）。
- ID 链与 hash 强制过期 → 评审后改文档只告警（修复阻塞本就要改文档）。
- 复制/兜底 grill-me → 只检测存在性（方案 §4/§11）。
- tier 存 `.plus-tier` 文件 → 用 `meta`（原生）。
- 方法级检查默认 error → 默认 warn（按名字近似有误报）。

## 4. 下一步实施计划

编码已完成；剩余是**验证、校准与交付**，大多需要内网。不要新增功能，除非用户确认。

| 编号 | 目标 | 涉及文件 | 要求 | 前置 | 单测/回归 | 验收 | 状态 |
|---|---|---|---|---|---|---|---|
| N0（**先做**） | 重建工作区并确认基线 | zip、`base/`、`snapshot/` | 解压 `trellis-plus-v2.zip`；让用户重新提供 `trellis-opencode.zip` 作 BASE（及可选 v1.1 原目录作 `V11_TOOL`）；校验 §2.7 的 sha；用 bash 跑回归 | 无 | 全量回归 | 421/0 或如实记录差异 | **已完成（2026-10-13）**：见 §2.8 |
| N1（部分完成，见 §2.9） | 用真实 ocr 输出校准解析 | `assets/plus/gate.mjs`（`FINDING_KEYS`、`extractFindings`、`ocrGate`）、`test-harness/fixtures/ocr/`、K 组 | 请用户在内网贴 `ocr review --audience agent --format json` 的真实 JSON（脱敏）、退出码行为、`--background-file` 是否被接受；据此改解析并把真实样例加为夹具 | 用户提供真实输出 | 新增：真实形状的正例、漏键反例、反向对照（K 组） | `gate ocr --inspect` 对真实报告提取数与人工计数一致；K 组全绿 | **阻塞：待用户提供** |
| N2（用户决定：保持现状，不做） | 真实 Maven 验证 | `testGate.runCommand/runCommandRoot/testPathMap`、J 组 | 在内网多模块项目跑 `gate test --run`；确认 `-pl <module> -am -Dtest=… -Dsurefire.failIfNoSpecifiedTests=false`、模块判定、测试位置假设；不符则改配置默认值 | 用户反馈（模块结构：待确认） | J 组补对应形状（如独立测试模块）+ 反向对照 | 在用户的真实项目上命令成功且只跑目标类 | **阻塞：待用户** |
| N3 | 一次真实 L 级任务走通 | 整个流程 | 勘探→`/grill-me`→`gate align`→起草→`lint-plan`→评审→start→实现→`gate test --run`→`gate ocr --run`→`pre-commit`；每阶段 `gate usage` 记 token | N1、N2 | 发现的问题按"先复现→补回归→再修" | 流程无死锁；记录 token；回填 S/M/L 目标 | 尚未开始 |
| N4 | OpenCode 里的行为核对 | `plus-design-reviewer.md`、`plus-draft`、`/plus-grill-design`、`/grill-me` | 确认 skill/command/agent 能被加载与触发；reviewer 报告能通过 `gate design-review`；第 2 轮增量行为合理 | N3 | 报告格式偏差 → 补夹具与规则 | 用户确认评审可读（≈20 分钟目标，主观） | 尚未开始 |
| N5（可选，需用户先确认） | 降低 `gate.mjs` 体量或调整默认值 | `gate.mjs`、对应 `reverse` 变异串 | 例如 `methodLevel` 默认改 error、拆分文件。**未决定，不要擅自做** | 用户决定 | 任何改动先改回归 | — | 待确认 |
| N6 | 交付到用户仓库 | README | 若用户要放进 Git：确认放置位置与 `.gitignore`；`apply --all` 前先 `--dry-run` | 用户 | — | 用户项目 `doctor` 通过 | 待确认 |

## 5. 新会话启动后的第一个任务与检查清单
**第一个任务：N0。** 执行前必须检查：
1. 沙箱里是否还有 `/home/claude/work/trellis-plus`；没有就解压用户上传的 `trellis-plus-v2.zip`。**不要假设旧会话的任何文件还在。**
2. 对比 §2.7 的 sha256；不一致说明用户改过文件或包不同，先列差异。
3. 没有 Git：改任何文件前先 `cp -a trellis-plus snapshot-<日期>`，改完用 `diff -rq` 对照，避免覆盖已有工作。
4. 需要用户重新上传 `trellis-opencode.zip`（BASE）；回归没有它跑不起来。
5. 确认 `bash`、node ≥ 18、python3 可用；`mvn`/`ocr` 在沙箱里没有属正常（用假脚本）。

## 6. 待确认事项（不要替用户决定）
1. ocr 真实 JSON 结构、退出码、`--background-file` 支持（阻塞 N1）。
2. Maven 多模块结构：测试是否总在同模块 `src/test/java`；有无纯聚合模块/独立测试模块；父 pom 的 surefire 配置；JDK/Mockito/JUnit5 具体版本。
3. CodeGraph 在内网 opencode 的调用形式（目前 code-map 与工具无关）。
4. `/grill-me`、`grilling` 的实际安装位置与触发方式；`grilling` 是否允许模型调用。
5. OCR 重跑次数的解释（`maxRerun=2`，首次不计）是否符合用户本意。
6. 是否把 `methodLevel` 默认升为 `error`；是否要瘦身 `gate.mjs`（N5）。
7. 是否将本项目纳入 Git、放在哪个仓库。


## 7. 2026-10-14 追加修改（以 micro 为底，参考 chr）

用户确认三点修改：

1. **Design 章节顺序**：将「数据库变更」放在「详细设计」前面。
   - `assets/plus/gate.mjs` `DESIGN_ALWAYS`：`["数据库变更", "5 数据库变更"], ["详细设计", "6 详细设计"]`
   - 模板 `assets/plus/templates/design.md`、样例 `assets/spec/plus-doc-samples/design.md`
   - `assets/skills/plus-draft/SKILL.md` 章节引用
   - `test-harness/run-regression.sh` 中 dropsection / missing / empty / sample 断言全部改为 `## 5 数据库变更` / `## 6 详细设计`

2. **默认 profile**：`strict` → **`standard`**
   - `DEFAULT_CONFIG.profile`、`assets/plus/plus.config.json`、使用说明示例与表格

3. **tier 定级流程**：AI 先根据代码给出 S/M/L 建议与理由 → 用户在对话中选择 → 再执行 `gate tier … --reason "<理由；用户选 X>"`
   - `needTier` 报错文案、`cmdStatus` 提示、`assets/workflow/index.md`、README / 方案介绍 / 使用说明

**未改**：implement 上限仍 20 KB；OCR / 单测逻辑保持 micro 原样。

文档已同步：根目录与 `trellis-plus/docs/` 下的《方案介绍》《使用说明》、README、本 HANDOFF、优化进度。


## 8. v2.1 会话进度（2026-10-16）

**来源**：从 GitHub `luke8050/trellis-plus`（`6ffd7fd`）克隆；旧会话文件均不存在。交付方式：只给 zip（用户确认），不推送。

### 8.1 接手时发现的事实（与旧 HANDOFF 的差异）

- §7 把默认 profile 改成 standard、DB 变更章节挪到 §5、workflow 加了文案后**没有同步回归**，547/0/1 不成立。直接跑是 285/365；设 `TRELLIS_DEVELOPER` + 补可执行位后是 525/31/1。
- 环境原因：GitHub 上的 BASE 没有被 gitignore 的 `.trellis/.developer`（`task.py create` 失败）；`test-harness/fake-ocr/ocr`、`fake-mvn/mvn`、`mkjava.sh` 在 git 里是 100644（丢了可执行位）。已处理：脚本默认导出 `TRELLIS_DEVELOPER=regression`；本包里已 `chmod +x`（若再经 GitHub 网页上传会再次丢失，需用 git 提交模式变更）。
- 31 条失败的真实原因均为测试过期：G/H/F/N 组仍假设默认 strict（现 `setprof strict` 显式设置；N 组改验默认 = standard 并补反向对照）；E 组三处夹具把 `## 6 详细设计` 一并删掉；workflow 块 7031 > 7000 字节。
- `TOOL_VERSION` 原为 `"2.0.0"`，文档称 v2.1；现 `2.1.0`。

### 8.2 用户确认的决定

版本号 `"2.1.0"`、字段名 `version`；只交付 zip；OCR 用方案 A（分诊为过期基准）+ `--force` 审计；`maxRerun` 保持 2；评审/OCR“先列后改”只改文案、不加门禁；需求 8 只做第 1 档，**第 2 档（lint-plan 推迟到 start）不做**（L 级评审会花在有硬伤的文档上，M 级用户批准后可能返工）。

### 8.3 任务进度

| 任务 | 状态 | 改动 / 证据 |
|---|---|---|
| P0 回归基线 | 完成 | `run-regression.sh`：默认 `TRELLIS_DEVELOPER`、`setprof`、E 组夹具、N 组默认 profile 断言 |
| 需求 1 README | 完成 | 根 `README.md`（新增）；`trellis-plus/README.md` 同步 |
| 需求 2 版本号 | 完成 | `TOOL_VERSION=2.1.0`；`stampVersion()` 只改 `version` 键；`doctor` 核对；`plus.config.json` 带 `version`；测试：新装、升级补键且不动用户键、2.0.0→2.1.0、doctor 报警 + 反向对照（`reverse_file`） |
| 需求 3 去 grill-me 判断 | 完成 | 删 `findSkill`/`warnSkills`/`homedir`；workflow/面包屑改“建议，可跳过”；`align` 接受 `- 无：<原因 ≥6 字>`（`SKIP_CLARIFY_RE`）；测试含正例、过短/其他文本反例、反向对照 |
| 需求 4 design §3 | 完成 | 模板与样例删方案比较表；删 gate 的“≥2 方案”告警；测试改为“单方案无告警”并保留反向对照（把旧检查放回去必须失败） |
| 需求 5 先列后改 | 完成（文案） | workflow 1.7 / 2.5、`plus-ocr-review` skill、面包屑；不加门禁（“用户已确认”无法机械验证） |
| 需求 6 少读代码 | 完成（文案）；**效果未实测** | 根因：原生 `trellis-brainstorm` 第 1 步写初稿、每轮重新取证、第 6 步在澄清会话里就写 design/implement，与 1.6 重复。workflow 与面包屑加“覆盖 brainstorm”：不提前写 design/implement、prd 澄清后一次定稿、只读 code-map/定点 grep。**能否在真实 OpenCode 里压过 skill 原文未验证；真实 token 节省未测（建议用 `gate usage` 记一个真实任务）** |
| 需求 7 OCR 5 轮 | 完成 | 见 §8.4 |
| 需求 8 第 1 档 | 完成 | standard 下 `manifests` 改 `off`；workflow 去掉手工 `pre-commit` 步骤（hook 兜底，没装 hook 才手工跑）；workflow 块 7031→6975 字节（回归线 7000） |

### 8.4 需求 7 的根因与修法

**根因（读代码得出，并由反向对照复现）**：`ocr` 校验把“有源文件比报告新”一律判为 STALE，而修复 finding 必然改源文件；重跑却只在“上一轮有 critical/high 且未超 `maxRerun`”时允许。结果是：① 只修 medium/low → STALE，又因“无 critical/high”不能重跑；② 修完最后一轮的 critical/high → STALE，又超上限。两条路都只剩 `--force`，且报错文案本身写着 `(override: --force)`。AI 没报备是失职，但规则没有留合法出口。把 `base = Math.max(base, triage mtime)` 改回 `base = base`（反向对照）时，这两个场景都会 STALE，等于复现了原问题。

**修法**：① STALE 基准 = 报告与“其头部 `Report: ocr-r<N>.json` 指向本报告”的分诊中较新者（修复后写分诊即可通过，之后再改代码仍 STALE）；② `--force` 越过重跑规则须带 `--reason`（≥6 字），写入 `reviews/ocr-overrides.log`，之后每次 `ocr` 校验都告警；③ 拒绝提示去掉“(override: --force)”，改为“stop and ask the user”。**已知取舍**：AI 可在写分诊前顺手改别的代码，由 test 门禁与 hook 兜底。**未覆盖**：报告 0 finding 后又改代码仍 STALE 且不可重跑（只能 `--force --reason`），这是有意让人决定。

### 8.5 验证结果

- `node --check` 两个 .mjs 通过；`bash -n run-regression.sh` 通过。
- 回归（假 ocr / 假 mvn / 夹具）：**594 通过 / 0 失败 / 1 跳过**，156 条反向对照；跳过项为 v1.1→v2 升级用例（缺 `V11_TOOL`）。
- **未验证**：真实 ocr（退出码、critical 报告）、真实 Maven、CodeGraph、真实 OpenCode 中 skills/agents/`/grill-me`/面包屑覆盖 brainstorm 的行为、真实 token 用量。

### 8.6 下一步

1. 内网跑一个真实 L 级任务（N3），用 `gate usage` 按阶段记 token，核对需求 6 的效果与“覆盖 brainstorm”是否生效。
2. 若效果不足，再评估第 3 档（implement.md 并入 design）、L 级评审改可选、`review.maxRounds` 降到 1、合并 2.2 check 与 2.4。

## v2.2 变更（2026-10-22，以此为准）

- **编号**：`R_RE = /\bR\d+(?:\.\d+)*\b/g`、`R_HEAD_RE`；`leafIds`（有 R1.x 时 R1 是分组，不要求单独覆盖）、`knownId`、`expandIds`（引用 R1 覆盖 R1.x）。`sectionItems` 忽略缩进且不带编号的列表行。
- **路径**：`fileIndex()`（`git ls-files --cached --others --exclude-standard`，进程内缓存）+ `resolveFile()`；`verifyAnchors` 对候选文件逐个校验行号范围与符号，多候选只告警；implement.md 路径检查同样走 `resolveFile`，正则新增裸 `*.java` 文件名。
- **体积**：`limits.codeMap` 删除；其余限制全部 `rep.warn`；`status` 不再显示 code-map。
- **design 章节**：删除 `4 模块拆分`，`DESIGN_ALWAYS` / `DESIGN_L_ONLY` 重排为 0–11（M 可省 2、8）；R 的覆盖只看 `覆盖矩阵`；`gate matrix` 的模块取自 `详细设计` 的 `### 5.n`。
- **父子任务**：`parentOf` / `childrenOf` / `prdSource` / `readPrd`；子任务 prd.md 无“对齐状态”行时使用父任务 prd.md；`taskTier` 子任务继承父 tier；`familyCoverage` 跨子任务覆盖提示（仅告警）；父任务（有 children 且无 design/implement）的 lint-plan 只做提示；`seed <父> --prd-only`，`seed <子>` 写指针 prd.md 并把父 prd.md 追加进 implement.jsonl / check.jsonl；`matrix <父>` 汇总整个任务族。
- **测试**：新增 P 组（父子任务），D / E 组新增编号、嵌套、分组、短路径用例；回归 628 通过 / 0 失败 / 1 跳过。
- **未验证**：真实 OpenCode 里子 agent 是否按 jsonl 读取父 PRD。

## v2.3 会话进度（2026-10-23）

**来源**：`git clone` 公开仓库 `luke8050/trellis-plus`（`050c012`）；`add_repo` 因账号未关联 GitHub 失败；旧会话文件均不存在。本轮未 push，交付 zip。

### 接手时发现的差异
- 版本号三处不一致：`package.json` 2.1.1；`trellis-plus.mjs` 的 `TOOL_VERSION` 2.1.0；`assets/plus/plus.config.json` 硬编码 `"version": "2.1.0"`；根 README 写「当前版本 2.1.0」。用户确认以 `package.json` 现值 **2.1.1** 为准（未改 `package.json`）。
- README 的测试命令 `BASE=../trellis-opencode` 实际会失败（脚本中途 `cd`，相对路径失效：145 通过 / 484 失败）；改绝对路径后基线 628 / 0 / 1，与 v2.2 记录一致。

### 本轮任务
| 任务 | 状态 | 改动 / 证据 |
|---|---|---|
| 需求 1 版本号取自 package.json | 完成 | `trellis-plus.mjs`：删 `const TOOL_VERSION = "2.1.0"`，新增 `loadToolVersion()`（读 `HERE/package.json`，要求 semver 字符串），在 `preflight()` 开头调用；缺失 / 非法 / 非 semver → 报错、退出码 2、不写任何文件（`--dry-run` 同）；`-h` 不依赖版本。`stampVersion` 在文件首行缺 `version` 时插入不留空行。`assets/plus/plus.config.json` 删除硬编码 `version`（`package.json` 是唯一来源）。`revert` 不需要版本，未改 |
| 回归（A 组） | 完成 | `run-regression.sh`：`BASE` 先转绝对路径；写死的 `2.1.0` 全改为读被测工具的 `package.json`（`tv`/`TV`）。新增：把工具副本的 `package.json` 改成 9.9.9，新装后配置必须是 9.9.9 且 doctor 通过（`ver_follows`）；资产配置无 `version`；`package.json` 缺失 / 非法 JSON / 无 version / 非 semver 时 apply 退出 2、有文案、项目目录零变化；doctor 缺失同；`--dry-run` 同；`-h` 仍可用。反向对照（`reverse_file`）3 条新增：版本取自 package.json、package.json 错误会拦住 apply、非 semver 被拒；原有 `stampVersion` 对照保留 |
| 需求 2 README 开源化 | 完成 | 根 `README.md`（中文，徽章 / 目录 / 特性 / 快速开始含 `npx @luke8050/trellis-plus` / 工作流 / 配置 / 贡献 / 许可证）；新增 `README.en.md`（英文，互相链接，docs 仍为中文并已注明）；新增 `LICENSE`（MIT，版权人 luke8050，2026）；README 不再手写版本号与回归条数；`trellis-plus/README.md`、`test-harness/README.md` 同步 |

### 验证结果
- `node --check trellis-plus.mjs`、`bash -n run-regression.sh` 通过；`gate.mjs` 未改，故无需更新其变异串。
- 全量回归（假 ocr / 假 mvn / 夹具）：**640 通过 / 0 失败 / 1 跳过**，165 条反向对照；跳过项仍是 v1.1→v2 升级用例（缺 `V11_TOOL`）。日志在沙箱 `/home/claude/regress-final.log`（不在交付物内）。
- 源码 sha256 前 16 位：gate.mjs 8795937de5111828（未改）、trellis-plus.mjs dbf80d8993bcbfa6、run-regression.sh 60f583bf3611b5eb。
- **未验证**：`@luke8050/trellis-plus` 在 npm 上的真实发布状态与 `npx` 实际运行（沙箱访问不到 npm registry，发布与否来自用户口头确认）、README 徽章渲染、真实 ocr / Maven / CodeGraph / OpenCode 行为（同前）。README 中原先猜测的 Trellis、open-code-review 外链因无法核实已去掉。

### 注意 / 待办
- 新装项目将写入 `version` 2.1.1，旧项目 `doctor` 会提示版本落后（重新 `apply` 即可）。docs 里仍有「v2.1」等历史表述，属各版本变更记录，未改。
- 版本号是否应升为 2.2.0（v2.2 内容已发布但 `package.json` 仍 2.1.1）：**待用户决定**。
- 若经 GitHub 网页上传文件，`test-harness/fake-*/` 与 `mkjava.sh` 的可执行位可能丢失（需 git 提交模式 100755）。

## v3.0.0 会话进度（2026-11-14）

**来源**：`git clone` 公开仓库 `luke8050/trellis-plus`（基线提交 `89d79ae`，本轮未 push，交付 zip 覆盖包）。沙箱可访问 npm 与 GitHub，所以 `trellis init` / `trellis update` 都是用**真实的 `@mindfoldhq/trellis@0.6.17`** 跑的（不是假的）。

### 本轮任务
| 任务 | 状态 | 改动 / 证据 |
|---|---|---|
| `install` 子命令 | 完成 | `trellis-plus.mjs` `cmdInstall`：预检 → 固定版本 `trellis init --opencode -u <名字> -y`（已有 `.trellis/` 和 `.opencode/` 则跳过）→ `apply --all` → `doctor`。固定版本取自 `package.json` 的 `config.trellisVersion`（唯一来源）。选项 `-u/--user`、`--dry-run`、`--allow-version`、`--trellis-pkg <spec>`（内网 / 离线 tgz）、`--git-init` |
| `update` 子命令 | 完成 | `cmdUpdate`：见下「update 的设计」 |
| `doctor` 小改 | 完成 | 被刻意保留的本地改动（旁边有内容一致的 `.plus-new`）只告警不算故障；否则 `update` 在用户改过 `spec/` 内随包指南时会误报失败 |
| 位置参数解析 | 修复 | 原来 `-u luke` 里的 `luke` 会被当成项目路径；现在 `VALUE_OPTS` 里的选项值不算位置参数 |
| 版本警告 | 修复 | 「tested with Trellis X」只打一次（`versionWarned`），不再每个步骤各打一次 |
| 版本号 | 3.0.0 | `package.json`；回归里的版本断言读被测工具的 `package.json`，无需改 |

### update 的设计（改动前先读，决定都有实测依据）
1. **用 `trellis update --force`，不用 `revert → update → apply`**。后者在真实 0.6.17 上也能工作（revert 后 `trellis update -s` 显示 Already up to date，无冲突），但 `-s` 会跳过用户在 Trellis 管理文件里的其他改动，不符合“其他目录文件可直接覆盖升级”的要求；所以用 `--force`，上游会先备份到 `.trellis/.backup-<时间>/`。
2. **受保护清单 `PROTECTED`**：上游 `PROTECTED_PATHS`（读 `dist/commands/update.js` 得到）是 `workspace/`、`tasks/`、`spec/`、`.developer`、`.current-task`，上游保证不动。**实测 `trellis update --force` 会重写 `.trellis/config.yaml`**（用户自定义行丢失，只留在上游备份里），所以另加 `config.yaml`（`RESTORE_QUIETLY`：被重写是已知行为，静默还原）和 `plus/plus.config.json`、`plus/manifest.json`。
3. **自己校验、不信任上游**：执行前把受保护文件复制到 `.trellis/plus/backup/<时间>/protected/` 并记 sha256；执行后逐个比对，变了/没了就还原，受保护目录里新增的文件删除；除 `config.yaml` 外的任何变化都视为违规：已还原/删除、**在 apply 之前停止**、退出码 1。只保留最近 3 份受保护快照（并清理更旧的备份目录，`pruneSnapshots`）。
4. **版本**：项目 Trellis 比固定版本新 → 拒绝，`--allow-downgrade` 才退回（并传给上游）；比它旧 → 传 `--migrate`；缺 `.trellis/.version` → 拒绝，`--allow-version` 可越过。版本变化时上游新的 `config.yaml` 另存为 `config.yaml.trellis-new`，用户自己合并。
5. **apply 的选项**：沿用 `manifest.options`（上次选的），没有记录才 `--all`。
6. **覆盖规则**：随包文件在 `.trellis/spec/` 之外一律覆盖（旧文件备份到 `.trellis/plus/backup/<时间>/`）；`.trellis/spec/` 内的随包指南用户改过就保留并写 `.plus-new`（`FORCE_MANAGED` 只对 spec 之外生效）。`plus.config.json` 仍是 `createOnly`。
7. 用户新增的、Trellis 不管理的文件（如 `.opencode/commands/mine.md`）不会被 `trellis update --force` 动（真实环境实测）。

### 验证结果（实际执行）
- **真实端到端**：从 `npm pack` 的 tgz 用 `npx -p` 在空目录里 `install`（真实 Trellis 0.6.17）→ 14 个文件、5 处补丁、hook、doctor 通过；重复 `install` 0 新建 0 更新；真实 `task.py start` 被硬门禁拦住。
- **真实 update**：制造了 `spec/`、`tasks/`、`workspace/`、`.developer`、`config.yaml` 自定义行、`plus.config.json` 自定义键、`spec/` 内随包指南的本地改动、`gate.mjs` 与 `agents/check.md` 的本地改动。结果：除 `plus.config.json` 的 `version` 键外，33 个受保护文件**逐字节一致**；`plus.config.json` 只更新 `version`，其他键和文本布局不变；`gate.mjs` 与 `agents/check.md` 被覆盖（符合预期）；`spec` 内指南被保留并生成 `.plus-new`；补丁与 hook 恢复；doctor 通过。
- **回归**：`BASE=<trellis-opencode 绝对路径> bash test-harness/run-regression.sh` → **728 通过 / 0 失败 / 1 跳过**（原 640；Q 组 35 条 = install，R 组 53 条 = update）。跳过项仍是 v1.1→v2 升级用例（缺 `V11_TOOL`）。
- **变异验证（反向对照）**：把 `verifyProtected` 改成永不还原 → R 组 10 条失败；把 `config.yaml` 移出保护 → 6 条失败；对 `spec/` 也强制覆盖 → 4 条失败。三次恢复后原版均通过。
- 测试用 `test-harness/fake-trellis/{trellis,npx}`（环境变量见该文件头注释），不联网。
- 源码 sha256 前 16 位（第二轮修复后）：trellis-plus.mjs `2eb98144fb34f372`、run-regression.sh `64a7c14a38ca43c3`、gate.mjs `8795937de5111828`（gate.mjs 本轮未改）。

### 复查修复（2026-11-14，第二轮）
- `install --git-init` 现在对**已有** `.trellis/.opencode` 的项目也生效（`git init` 移到 init 分支之外）；实测 non-git 项目加该参数后 `.git` 与 pre-commit hook 都出现。
- npx 只在真正要用时检查：全局 `trellis --version` 恰为 0.6.17 时，install/update 不再要求 npx；`--trellis-pkg` 仍走 npx，npx 缺失会在预检阶段明确报错（不再先放过再 `spawnSync npx ENOENT`）。npx/git 检查同时看退出码，不只 `.error`。
- `verifyProtected` 现在也删除 Trellis 在受保护目录里**新增**的文件（之前只还原改/删）；新增一个 spec 文件实测会被删掉并让 update 退出 1。
- `pruneSnapshots` 现在清理整个旧备份目录（不只 `protected/`），并在快照创建后、`apply` 完成或失败时执行；成功、失败和独立 `apply` 路径都最多保留最近 3 份目录。
- `--allow-downgrade` 或升级导致 Trellis 版本变化时，都会保存 `.trellis/config.yaml.trellis-new`（之前只在升级时保存）。
- `install --dry-run` 在已安装项目上只预览 `apply`，不再跑 `doctor` 或打印 "Installed"；已有项目版本不符时的报错会提示用 `update`；`--allow-version` 时最后一行显示项目**实际**的 Trellis 版本。
- `developerName()` 的 `git config user.name` 改为在目标项目里读（`git -C <project>`），不是当前工作目录。
- 回归测试可移植：新增 `sedi()` 兼容 BSD/GNU `sed -i`，`touch -d` 改为 Python `os.utime`；R 组 `wc -l` 去前导空格。**macOS 全量实测 728 通过 / 0 失败 / 1 跳过**。
- 文档同步：`plus.config.json` 不再声称逐字节保留（`version` 键会被 `apply` 更新）；`test-harness/README.md` 补 R 组；HANDOFF 里 `trellis-opencode/` 已删除的说法改正；README 的 macOS 回归数字更新。
- 仍未处理：Windows 与内网 npm 源仍未验证。Q/R 组现已覆盖已有项目 `--git-init`、新增受保护文件删除、降级配置另存、非当前 `plus.config.json` 版本、失败备份上限和独立 `apply` 备份上限（`fake-trellis/` 已随 v3 提交 `7f44ce7` 入库）。

### 未验证 / 已知问题
- **内网私有 npm 源**、**Windows**（代码里对 `npx`/`npm` 加了 `.cmd` 处理，但没在 Windows 上跑过）、重启 OpenCode 后补丁实际加载效果：未验证。
- `publishConfig.registry` 指向公网 npmjs；内网用户走 `--trellis-pkg` 或自己的镜像。**本轮没有发布到 npm**。
- 结束时 `apply` 打印的 "Verify:" 命令在用 `npx` 运行时是 `_npx` 缓存路径（临时的，不可复用），只影响提示文字。
- `update` 当前把 Trellis 固定在 0.6.17：以后 Trellis 升到新版本时，流程是 ① 改 `package.json` 的 `config.trellisVersion` ② 在新版 `trellis init --opencode` 的输出上核对所有补丁锚点（缺失会报错并中止该补丁）③ 更新回归的 `BASE` 与 `.version` ④ 在 R 组里加该版本的升级用例。
- `fake-trellis/*` 与其他 `fake-*` 需要可执行位（Git 模式 100755）；经网页上传或 Windows 检出会丢，丢了 Q/R 组会失败。

### 仓库里哪些文件对“以后让 AI 修改 / 升级 trellis-plus”没用（可忽略；打包时已排除）
| 路径 | 为什么用不上 |
|---|---|
| `trellis-opencode/`（约 1.2 MB、113 个文件） | 只是回归的 `BASE`（`trellis init --opencode` 的输出，上游 AGPL 产物）。已在本轮 `a8c5feb` 删除；需要时一条命令重新生成：`npx -y -p @mindfoldhq/trellis@0.6.17 trellis init --opencode -u regression -y`（在空目录里执行），所以回归需要自备 `BASE` |
| `docs/ocr命令输出.txt`（33 KB） | 真实 `ocr review --help` / `ocr llm test` 的终端原文；没有任何文件引用它；结论已写进 §2.10，行为已固化在 `test-harness/fake-ocr` 与 `fixtures/ocr/` |
| `docs/优化进度.md` | 2026-10-14 的状态快照，已被 §2.9 / §8 取代，内容过期 |
| `trellis-plus/docs/archive/`（v1.1 两份计划，约 95 KB） | v1.1 时代的方案，已被 v2 取代；被否决的做法与差异已在 §1.6、§3.8 记录。保留只会让 AI 读到过期设计 |

## v3.1.0 会话进度（2026-11-14）

**来源**：`git clone` 公开仓库（基线提交 `4cc0577`），本轮未 push，交付 zip 覆盖包。**回归基线先复现**：用真实 `npx @mindfoldhq/trellis@0.6.17 init --opencode -u regression -y` 生成 BASE，**并删掉 BASE 里的 `.git`**（带 `.git` 会让 3 条依赖「无 git / git 根在上层」的用例误失败），得到 728 / 0 / 1，与上一轮一致。

### 用户确认的决定（本轮全部按默认）
1. S 档也放开为 warn；2. 流程由门禁自动写入，AI 不手动报进度；3. CLI 叫 `trellis-plus status`，“激活”= `in_progress` + 当前会话任务，`--all` 加 `planning`；4. 编码规范随 `install` / `apply --all` 默认写入，`--no-coding-rules` 关闭。另外：**M 级不做独立设计评审**；**git hook 默认只 warn 提示**。

### 本轮任务
| 任务 | 状态 | 改动 / 证据 |
|---|---|---|
| 级别以人的选择为准 | 完成 | 根因：三处把 M 改回 L——`cmdTier` 拒绝、`lintPlan` error、`testGate` error，且报错写着 “raise the tier”。现在三处都是 warn（文案只陈述事实）；`cmdTier` 照写人选的级别，并在 `meta.plus_tier_suggested` / `plus_tier_override` 记建议级别（`suggestTier`：无 Service/Controller=S，≤`maxClassesM` 且单模块=M，否则 L）。单测门禁本身不依赖级别（改了 Service 没改测试仍然 error，有反例）。 |
| M 不做设计评审 | 完成 | gate 对 M 本来就不要求；补强了 AI 可能误做的入口：`design-review` 对 S/M 输出 “skip step 1.7, do not dispatch plus-design-reviewer”；phase1 1.7 写 “S/M: skip”；`plus-design-reviewer` agent 的 Recursion Guard 加“S/M 不评审”；面包屑 “1.7 review: L only”。 |
| hook 默认 warn | 完成 | `PROFILES.standard` 与 `light` 加 `hook: "warn"`，`strict` 仍 error；提示文案 `(hook=warn, <来源>) the checks above would block this commit; letting it through`。要拦提交：`gates.hook = "error"` 或 `profile: strict`。 |
| task.json 流程记录 | 完成 | `meta.plus_flow = {tier, steps:[{id,name,state,at?}], current}`。步骤表 `FLOW_BY_TIER`：S 7 步、M 8 步、L 10 步。由门禁写：`tier` 建表（换档保留已完成步骤）；align→1.1、anchors→1.2、lint-plan→1.6、design-review→1.7、pre-start→1.4、`test --run`→2.4、ocr→2.5；通过则本步及之前全部 done，失败则本步及之后回 todo；gate 被关（off）或不适用时不动；**warn 模式下“本应拦截”的失败不算通过**。3.4 不由门禁写（hook 里写会弄脏工作区），CLI 按 `task.status=completed` / `commit` 非空推断。 |
| `trellis-plus status` | 完成 | `trellis-plus.mjs` `cmdStatus`：只读 task.json，不依赖 gate.mjs。默认 `in_progress` + 会话任务（`00-bootstrap-*` 不计），`--all` 全部，`--json` 机读；显示进度条、✔ ▶ ○、建议级别。坏 JSON 在 `--all` 里报告、不致命。 |
| AGENTS.md 编码规范 | 完成 | 资产 `assets/patches/agents-md-rules.md`（英文 6 条：Think first / Simplicity / Surgical changes / Read before write / Verify / Comments）。相对用户原稿的调整：合并重复项（9→6）；“不为不可能的异常加防御”补“系统边界仍要校验”；补“过度流程设计”；补子 agent 不能提问时的做法。写在 AGENTS.md 末尾 `<!-- trellis-plus:begin:rules -->` 块里（Trellis 自己的块之外）；幂等、`revert` 字节还原、文件不存在则创建且 revert 时删除（`manifest.createdAgentsMd`）、`doctor` 检查并 `--fix`；`update` 会给没有该选项的旧 manifest 补上（`UPDATING`）。选项 `--coding-rules` / `--no-coding-rules`，`--all` 含它。 |
| 版本 / 文档 | 完成 | `package.json` 3.1.0；回归里两处硬编码版本改为读被测工具的 `package.json`（`TVER_RE`）。README×3、使用说明、方案介绍已同步；workflow 块体积仍 ≤7000 字节（6996），面包屑单条 ≤400 字符。 |

### 验证结果（实际执行）
- **回归**：`BASE=<无 .git 的 trellis init 输出> bash test-harness/run-regression.sh` → **819 通过 / 0 失败 / 1 跳过**（上一轮 728）。新增 S 组（流程记录，30 条）、T 组（编码规范，约 20 条）、U 组（status，约 20 条）；B/C/F/L/N/Q/R 组里原来断言“拒绝”的用例改成“保留人的选择 + warn”，并补了反例（无 `--reason` 仍失败；S 档改 Service 不改测试仍失败）。反向对照共约 195 条。
- **反向对照（每条新规则）**：把 `cmdTier` 改回拒绝、把三处 warn 改回 error、把 `hook: "warn"` 去掉、把流程写入/复位/跳过/warn 不算通过/仅 `--run` 计入/换档保留进度各自破坏、把规范块的追加/幂等/opt-out/revert/doctor/update 默认破坏、把 status 的各过滤与显示破坏——对应断言全部失败，恢复后通过。过程中发现并修掉 2 条“无效对照”（检查的是变异前已写好的任务）和 1 个真实 bug（revert 删不掉“由 trellis-plus 创建的 AGENTS.md”，因为块正则要求前导换行）。
- **真实 Trellis 0.6.17 端到端**：空目录 `install` → AGENTS.md 里有 1 个规则块、`doctor` 通过；真实 `update` 之后规则块仍是 1 份、Trellis 自己的块完好、`doctor` 通过。
- 源码 sha256 前 16 位：trellis-plus.mjs `0865357f2d859311`、run-regression.sh `60d518c03b497882`、gate.mjs `14e071234cc72b9d`。

### 修改时注意（新增的约束）
- 回归的 BASE **不能带 `.git`**；`task.py create` 会把新任务设为会话任务，写 status 相关测试时要在创建完后再 `start` 目标任务；`task.py start` 在测试里要加 `--allow-empty-context`。
- 改 `gate.mjs` 后，回归里依赖其源码字符串的变异串必须同步（本轮改过的：`writeTier(taskDir, t, reason, below ? suggested : null)`、`if (concrete.length > cfg.tiers.maxClassesM || mods.size > 1) rep.warn(`、`if (needTest.size > … ) rep.warn(`、`const passed = (r) => r.ok && !r.warnings.some(`、`recordStep(taskDir, g[1], reps.every(passed))` 等）。
- 面包屑与 workflow 块有体积回归线（块合计 ≤7000 字节、`[plus]` 单条 ≤400 字符）；加文案前先量。
- `grep -E` 在 C locale 下对多字节字符做 `{n}` 量词会出错，断言进度条用 `grep -F`。

### 未验证 / 已知问题
- **OpenCode 子 agent 是否会读取 AGENTS.md 未验证**（只确认了主会话机制）。若不读，规则对 trellis-implement / trellis-check 无效，需要把规则同时放进两个 agent 补丁——这需要在真实 OpenCode 里确认后再决定。
- “规则是否真的减少过度防御/过度设计”只能靠使用观察，无法在回归里测。
- 流程记录里“通过则之前所有步骤 done”是一种推断（比如 align 被 off 时 1.1 也会被后面的 lint-plan 带成 done）；pre-start 在 `designReview=warn`（standard 的 L 档）下通过会把 1.7 一并记成 done（视为“已豁免”）。
- 3.4 在 hook 里不写 task.json（避免提交时弄脏工作区），只在 `status` 里推断。
- 仍未验证：Windows、内网 npm 源；本轮没有发布到 npm。

## v3.2 会话进度：bugfix 流程（2026-11-15）

**来源**：`luke8050/trellis-plus` 基线（版本号仍是 3.0.0，**未改 `package.json`，版本号由用户决定**，建议 3.1.0）。回归的 `BASE` 因仓库已删 `trellis-opencode/`，从 git 历史恢复：`git archive a8c5feb^ trellis-opencode` → `/tmp/base/trellis-opencode`（或用 §「仓库里哪些文件…」里的 `trellis init --opencode` 重新生成）。

### 用户确认的决定
1. 范围锁超界：**默认提示 + 人工确认，不默认失败**（`bugfix.scopeLock`: `confirm` 默认 / `error` / `off`；用户同意后记入 bugfix.md 第 8 节 `- 路径 — 原因（用户确认：…）`，或补进第 4 节）。
2. 红绿校验放第二阶段（未做）。
3. bugfix flow **不要 prd.md，不跑 align**（也不跑 lint-plan / design-review，不分级）。
4. workflow 注入块回归线 7000 → **8000** 字节（实测 7614）。
5. `bugfix.md` 必须写清**修复方案**（门禁：章节存在、≥ 40 字、非占位）。
6. bugfix 之后**必须新增或修改单元测试**：回归测试 `类#方法` 必须出现在本次 diff（方法级，含改已有测试方法体），无论改的是不是 Service；其测试类并入 `test --run` 的 Maven 分组。

### 设计
- 流程维度与级别正交：`task.json meta.plus_flow="bugfix"`、`meta.plus_bug_source`；`gate flow <task> [bugfix|feature] [--from <task>]`。
- `gate bug-plan`（`task.py start` 前，pre-start）：`bugfix.md` 八个章节、根因锚点 `文件:行#符号` 真实存在、修复方案、允许改动文件、回归测试存在、高风险引用。`gate bug-verify`（并入 `test` 与 `pre-commit`，`--base/--staged`）：范围锁、回归测试在 diff 且有 `@Test`、>3 个 Service/Controller 或跨 2 模块 = 不是 bugfix（指向 `flow feature` + L）、pom/SQL 必须有第 7 节处置（error）、事务/并发/缓存注解与改动规模（warnFiles 5 / warnLines 200）仅告警。开关 `gates.bugfix`（light 档为 warn）。
- bugfix 任务的 `seed` 只生成 `bugfix.md`，并向 implement/check 的 jsonl 登记单测指南与源任务的 prd/design；`status`、OCR 背景（根因 + 修复方案 + 允许文件 + 回归测试 + bug 专用审查指令）都按 flow 分支；align / lint-plan / design-review 对 bugfix 任务只打印说明。
- 新文件：`assets/plus/templates/bugfix.md`、`assets/skills/plus-bugfix/SKILL.md`；改动：`gate.mjs`（+≈630 行，现 1971 行）、`assets/workflow/index.md`（+1 条）、`trellis-plus.mjs`（planning 面包屑 392 字符，仍含 1.6/1.7）、`plus.config.json`（`bugfix` 键）。安装器自动遍历 assets，无需改文件清单。

### 验证（实际执行）
- 全量回归：`BASE=/tmp/base/trellis-opencode bash test-harness/run-regression.sh` → **901 通过 / 0 失败 / 1 跳过**（原 728；合入 `main` 后 bugfix 组编号为 **V 组**，原分叉笔记中的 S 组已对应调整）。跳过项仍是 v1.1→v2 升级用例。
- V 组（原记录作 S 组）可单独跑：`ONLY=V`。每条规则有正例、反例、反向对照（`reverse` 临时破坏 gate.mjs 后断言必须失败，恢复后再通过）。
- 既有断言随 bugfix 门禁调整：`gates` 数量 standard 5→6、strict 7→8；两处 `reverse` 锚点（`--base is honoured`、`test gate honours warn`）因新代码插入而更新，**控制项未删**。
- 源码 sha256 前 16 位：trellis-plus.mjs `57a8024ace73c5b5`、run-regression.sh `4eef68359dc64a95`、gate.mjs `236b4c37c4731048`、templates/bugfix.md `e1856b507aa89854`、plus-bugfix/SKILL.md `c3860562ba59c41a`。
- 回归写法提醒：S 组里 `grep` 的 `WARN`/`FAIL` 后是**两个空格**，用 `WARN +`；`setcfg` 定义在 N 组，S 组里有兜底定义；`sreset`（`git checkout -- .`）会还原 `plus.config.json`，配置要在它之后设置。

### 第二阶段 / 未验证
- **红绿校验**（在原版本的 git worktree 上跑回归测试，确认先红再绿）：未做。
- **模块级测试命令**（`testGate.moduleCommand`）：用户决定暂不做（避免全模块单测耗时长且不易区分无关失败）。
- 真实 `ocr`、真实 Maven、真实 OpenCode 子 agent 注入下的 bugfix 流程：均未验证（只用夹具与 fake-ocr / fake-mvn）。
- 版本号未升（见上）。

### 2026-11-19 P0/P1 评审与修复
按用户确认修复 P0（1–4）与 P1（5–6），跳过 P1-7（模块级全量单测）：
- **P0-1 子 agent 注入**：`seedBugfix` 将当前任务的 `bugfix.md` 追加进 `implement.jsonl` / `check.jsonl`、若 `--from` 存在自动回填 `关联任务：`、并将未编辑的 Trellis `prd.md` `TBD` 骨架替换为指向 `bugfix.md` 的指针。
- **P0-2 补丁与提示适配**：更新 `assets/patches/agent-{implement,check}.md`、`assets/workflow/phase2.md`、`assets/skills/plus-test-gate/SKILL.md` 与 OCR 委托模式提示（bugfix 指向 `bugfix.md`）；workflow 三块总计 7804 字节（≤ 8000）。
- **P0-3 解耦规划与先红实测**：`bug-plan`（`task.py start` 前）接受第 5 节“修复前”列填写 `待先红验证`（无需在 start 前改代码）；`bug-verify` 禁止仍为 `待先红验证` 或过短，强制编码阶段先红后绿并回填实测失败命令与摘要。
- **P0-4 既有门禁交互修复**：① `gate test --run` / `pre-commit --run` 在 `bug-verify` 失败时不再跑 Maven，且 `gates.test=off` 不再连带跳过 `gates.bugfix`；② `cmdFlow bugfix` 清除旧 `plus_tier`、`cmdTier` 拒绝为 bugfix 任务设分级、`testGate` 忽略 bugfix 任务的 `tier S/M` 限制；③ `gate anchors` 对 bugfix 任务校验 `bugfix.md` 锚点；④ 模板与 skill 明确 Service/Controller 回归测试写在对应 `*Test.java`。
- **P1-5 规模与高风险前置 + 复杂缺陷升级通道**：抽取 `checkBugfixScaleAndRisk`，在 `bug-plan`（基于第 4 节）与 `bug-verify`（基于 diff，含跨模块非 Service 代码）同步检查；超过 3 个 Service/Controller 或跨模块时，除拆任务或转 `flow feature` + L 级外，允许在 `7 高风险处置` 写明回滚/兼容方案并附 `用户确认：<姓名/日期>` 升级留在 bugfix 流程。
- **P1-6 范围锁 `confirm` 改为未确认即阻断**：`bugfix.scopeLock="confirm"`（默认）对未在 `8 范围确认`（含 `用户确认`）或 `4 允许改动文件` 中声明的改动返回退出码 1，避免 AI 忽略 `WARN`；`error` 为严格模式（仅认第 4 节，忽略第 8 节）；`off` 关闭。
- **验证**：全量回归 `PATH="/usr/bin:$PATH" BASE=/tmp/base/trellis-opencode bash trellis-plus/test-harness/run-regression.sh` → **938 通过 / 0 失败 / 1 跳过**（较 901 新增 37 条正向/反向对照，控制项未删）。源码 sha256 前 16 位：`trellis-plus.mjs` `07269b20bd46ffb1`、`run-regression.sh` `bc3afccc64c56179`、`gate.mjs` `c81f96b9392abc8c`（2042 行）、`templates/bugfix.md` `45ccd7391283b37b`、`plus-bugfix/SKILL.md` `c43faf3001f229af`。

### 2026-11-22 P0–P2 修复与编码规范子 agent 引导
按审计结论依次完成 P0 / P1 / P2 修复：
- **P0 — `meta.plus_flow` 冲突拆分与 bugfix 进度/status 适配**：
  - 进度记录字段由 `meta.plus_flow` 迁至 `meta.plus_progress`（`gate.mjs` `readProgress` 与 `trellis-plus.mjs` `taskView` 仍兼容读取旧 v3.1.0 对象并在下次写入时迁移删除旧键），`meta.plus_flow="bugfix"` 专表流程类型。
  - `FLOW_BUGFIX` 定义 7 步（`1.0/1.6/1.4/2.1/2.4/2.5/3.4`）；`recordStep` 先判 `taskFlow(taskDir).bugfix` 再独立分支（不调 `taskTier` 避免父任务 tier 污染）；`recordFlow` 拦截跨流程命令误写并修复 `test --run` 在 `gates.test=off` 时漏记 bugfix `2.4`；`cmdFlow bugfix` 补充清除 `plus_tier_suggested`/`plus_tier_override` 并初始化 bugfix 进度，`flow feature` 仅删除 `flow === "bugfix"` 的进度。
  - `trellis-plus status` 正确渲染 `flow bugfix (from ...)`、兼容旧对象 `meta.plus_flow` 并支持子任务继承父级 tier（`tier M (inherited)`）。
- **P1 — 功能/提示词与开关修复**：
  - `trellis-plus.mjs` 新增 `resolveTrellisPkg()`，将 `--trellis-pkg` 本地相对路径按调用方 `cwd` 解析为绝对路径（解决 `cwd: ROOT` 下找不到 tgz 的问题）。
  - `cmdUpdate` 将 `!Object.values(prev).some(Boolean)` 改为 `Object.keys(prev).length === 0`，修复纯 `apply`（全 `false`）后 `update` 强开 `--all` 的 bug。
  - `recordFlow` 的 `pre-start` 分支改用 `!r.ok`，使默认 `standard` 档（`designReview=warn`）L 级任务 `pre-start` 放行后正确推进 `1.4` 进度。
  - `lintPlan`（`opts.record !== false`，`gate status` 传 `false` 保持只读）与 `testGate`（仅非 `staged`，`--hook` 不写工作区）在检测到超出 S/M 建议规模时回写 `meta.plus_tier_suggested` / `plus_tier_override`。
  - `PROFILES.standard` 移除 `hook: "warn"`，默认保持 `error` 阻断未测提交（防 AI 忽略 WARN；`light` 仍为 `warn`，并可通过 `gates.hook="warn"` 放宽）。
  - `assets/skills/plus-test-gate/SKILL.md` 与 `assets/workflow/index.md` 同步 S 级“仅告警不升档”；`assets/patches/agent-implement.md` 新增第 1 条引导 `trellis-implement` 先读并遵守项目根 `AGENTS.md` 中的 `Coding Rules (trellis-plus)`（及项目规范）。
- **P2 — 幂等性、版本配置与文档同步**：
  - `trellis-plus.mjs`：`patchRules` / `rulesPatched` / `unpatchRules` 修复无 `AGENTS.md` 新建后再 `apply` 多空行问题并兼容 CRLF；`opt(n)` 排除单 `-` 标志；`cmdInstall` 在 `.trellis/.version` 已存在时先校验版本再跑 `trellis init`；`cmdUpdate --dry-run` 透传 `--migrate`/`--allow-downgrade`，最终日志输出实际 `newVer`。
  - `package.json` 版本升至 `3.2.0`；`plus.config.json` `limits.total` 统一为 `61440`（60 KB）；同步 3 份 README、`使用说明.md`、`方案介绍.md`、`test-harness/README.md` 与本文件。
- **验证**：`node --check`（2 个 `.mjs`）、`bash -n run-regression.sh` 通过；全量回归 `BASE=/Users/lulu/Documents/workspace/ai_project/my_project/trellis-plus/trellis-opencode bash trellis-plus/test-harness/run-regression.sh`（macOS）→ **1067 通过 / 0 失败 / 1 跳过**（workflow 三块共 7837 字节 ≤ 8000）。源码 sha256 前 16 位：`trellis-plus.mjs` `e85c33a061e387d5`、`gate.mjs` `96050ce0005ff910`、`run-regression.sh` `e757adec5627071d`、`agent-implement.md` `f62047faa1a79fe2`、`plus-test-gate/SKILL.md` `1decea372c4a3bb9`、`workflow/index.md` `0cd96553f3f094b0`。
