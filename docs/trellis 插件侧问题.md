# trellis 插件侧问题：子代理上下文预算按「每个 task」独立计，并发即叠加

> 配套文档：`context-overflow-opencode-side.md`（opencode 本体侧，讲清「塞进来的 256KB 为什么会被顶爆、爆了为什么不自救」）。
> 本文只讲 **trellis opencode 插件**的问题：这些字节是怎么进到 `task` 工具入参里的。
>
> 受影响项目：`/adhome/lulu715/Documents/code/backend/risk/pawm-risk-knowledge-ai`
> 相关文件：`.opencode/plugins/inject-subagent-context.js`、`.opencode/lib/trellis-context.js`、`.trellis/config.yaml`
> 现场会话：`ses_d7d614f93ffe8e6kGMY3zmtBFU`

---

## 一、现象

在一次 OCR 关键问题修复任务中，主代理在**同一条 assistant 消息里并行发起 3 个 `task` 工具调用**（子代理类型均为 `trellis-implement`，描述分别是「实现 core 模块修复」「实现 dataexchange 模块修复」「实现 engine 模块修复」）。

这 3 个 task 的 `state.input.prompt` 体积如下：

| task | part id | 字符数 | 字节数 |
|---|---|---|---|
| 实现 core 模块修复 | `prt_282b6b0830017lUEq4i29wtFAw` | 86080 | 107470 |
| 实现 dataexchange 模块修复 | `prt_282b6c7df00128fSAgS8Ez65iT` | 85124 | 106338 |
| 实现 engine 模块修复 | `prt_282b6da2a0018EjpFw82U5QF5q` | 84509 | 105621 |
| **合计** | | **255713** | **319429** |

而 3 个 task 的实际 `state.output` 只有 3262 / 2312 / 1680 字节（合计约 7KB）。**体积 97% 在入参，不在产出。**

继续拆解单个 prompt 的内部构成（以 core 为例，共 10 个注入块）：

| 块大小（字节） | 注入内容 |
|---|---|
| 12215 | `=== .trellis/spec/backend/unit-test.md ===` |
| 770 | `=== .trellis/spec/backend/error-handling.md ===` |
| 10068 | `=== .trellis/spec/pawm-risk-vigilant-core/directory-structure.md ===` |
| 12657 | `=== .trellis/spec/pawm-risk-vigilant-core/database-guidelines.md ===` |
| 14983 | `=== .trellis/spec/pawm-risk-vigilant-dataexchange/integration-patterns.md ===` |
| 13732 | `=== .trellis/spec/pawm-risk-vigilant-engine/directory-structure.md ===` |
| 15040 | `=== .trellis/spec/guides/cross-layer-thinking-guide.md ===` |
| 4343 | `=== …/prd.md (Requirements) ===` |
| 11415 | `=== …/design.md (Technical Design) ===` |
| 12118 | `=== …/implement.md (Execution Plan) ===` |
| **107341** | 合计（另加 130 字节模板前缀） |

**关键观察**：3 个 prompt 中 `## Your Task` 之前的上下文区段，SHA1 完全相同（`387dcd3f5b50`，各 103799 字节）。也就是说，**同样的 104KB spec 被完整复制了 3 份**，只有末尾的「Your Task」描述不同。

---

## 二、原因分析

### 根因 1：注入预算按「每个 task」独立计算，没有跨 task 全局上限

`.opencode/lib/trellis-context.js:90-94`：

```js
const DEFAULT_CONTEXT_INJECTION_LIMITS = {
  max_file_bytes: 32768,
  max_artifact_bytes: 65536,
  max_total_bytes: 131072,   // 128KB / 任务
}
```

`.opencode/plugins/inject-subagent-context.js:46-52`（`getImplementContext`）：

```js
function getImplementContext(ctx, taskDir) {
  const parts = []
  const taskDirFull = ctx.resolveTaskDir(taskDir)
  if (!taskDirFull) return ""
  const limits = readContextInjectionLimits(ctx.directory)
  const budget = new ContextBudget(limits.max_total_bytes)   // ← 每次调用新建
  ...
}
```

`ContextBudget`（`trellis-context.js:191-206`）只记录**单次注入过程**的累计字节：

```js
class ContextBudget {
  constructor(maxTotalBytes) { this.maxTotalBytes = maxTotalBytes; this.used = 0 }
  hasRoom(size) { if (this.maxTotalBytes <= 0) return true; return this.used + size <= this.maxTotalBytes }
  add(size) { this.used += size }
}
```

钩子每次拦截 `task` 工具调用都会重新 `new ContextBudget(131072)`。因此：

- 单个 task 最多注入 128KB —— 这个约束是**生效的**；
- 但并发 N 个 task = N × 128KB，**没有任何代码把并发数纳入预算**。

现场 3 个并发 → 上限 384KB，实际用了 319KB。

### 根因 2：spec 在多个 task 之间重复注入，浪费等于 (N-1) 倍

`getImplementContext` 的读取顺序是固定的（`inject-subagent-context.js:54-92`）：

1. `implement.jsonl` 里列出的所有 spec 文件（`readJsonlWithFiles`）
2. `prd.md`
3. `design.md`
4. `implement.md`

`implement.jsonl` 在同一任务下是同一份文件，所以三个子代理读到的是**完全相同的 spec 集合**。resolver 没有做任何「本会话已经注入过 X，跳过」的去重——`ContextBudget` 是新实例，`TrellisContext` 也不缓存注入历史。

从 token 角度看这是纯浪费：同样的 104KB 内容在上下文里出现 3 次，模型并不会因此理解得更好，但请求体积翻 3 倍。

### 根因 3：单文件上限 32KB / 制品上限 64KB 对当前窗口偏大

即使不考虑并发，单个 task 的 104KB 注入本身就已占掉大量预算：

- `max_file_bytes: 32768` —— 单个 spec 最多 32KB，本次 7 个 spec 合计 79KB 全部低于上限，**一个都没被截断**；
- `max_artifact_bytes: 65536` —— prd/design/implement 合计 28KB，也没触发。

也就是说 `truncateNotice` 这条保护在这类任务上完全没发挥作用（只有单个文件 > 32KB 才会触发）。`max_total_bytes: 131072` 才是唯一约束，而本次刚好 104KB < 128KB，也没触发降级。

### 根因 4：`indexNotice` 降级机制存在，但阈值设置使其在关键时刻不生效

`trellis-context.js:227-237` 的 `budgetedBlock` 在预算用尽时会退化为索引行：

```js
function budgetedBlock(budget, header, plainPath, content, reason, sizeForIndex) {
  const block = `=== ${header} ===\n${content}`
  const blockBytes = Buffer.byteLength(block, "utf-8")
  if (!budget.hasRoom(blockBytes)) {
    const notice = indexNotice(plainPath, sizeForIndex, reason)
    budget.add(Buffer.byteLength(notice, "utf-8"))
    return notice
  }
  budget.add(blockBytes)
  return block
}
```

这个「按需加载」设计本身是对的：超预算时只留 `[Trellis: not inlined (total context limit reached) — path (N bytes): reason]`，让子代理自己决定要不要 `read`。

问题在于**阈值 128KB 对一个 usable ≈148K token 的父会话来说太大**。按 4 chars/token 粗估，104KB 注入 ≈26K token/份，3 份 ≈78K token，占 usable 的一半以上。只要历史本身超过 70K token，叠加后必然撞线。

### 根因 5：父会话承担了子代理的上下文（架构层面）

这才是问题的本质。`buildPrompt()`（`inject-subagent-context.js:215-245`）把上下文拼进 `task` 工具的 `args.prompt`：

```js
export default async ({ directory, platform, env }) => {
  ...
  const newPrompt = buildPrompt(subagentType, originalPrompt, context, isFinish)
  // Mutate args in-place — whole-object replacement does NOT work for the task tool
  args.prompt = newPrompt
}
```

`args.prompt` 是**父会话产生的 tool_call 参数**，它会被持久化进父会话历史，并在**每一轮请求**中被回放。所以：

- 子代理「需要」这 104KB spec 是合理的；
- 但「让父会话历史永久携带这 104KB」不是必要的 —— 子代理自己的首条消息里有一份就够了；
- 当前实现等于把子代理的工作上下文，强行复制进父会话的永久历史。

叠加 opencode 回放不截断入参（见配套文档根因 1），这份 104KB 在父会话里就变成了长期负债。

### 根因 6：配置项存在但默认值不贴合窗口，且当前项目未覆盖

`.trellis/config.yaml:143-146` 只是注释示例，**实际未启用**：

```yaml
# context_injection:
#   max_file_bytes: 32768
#   max_artifact_bytes: 65536
#   max_total_bytes: 131072
```

`readContextInjectionLimits()`（`trellis-context.js:170-188`）逐行解析该段，解析不到就用 `DEFAULT_CONTEXT_INJECTION_LIMITS`。所以当前项目跑的是默认 128KB。

---

## 三、解决方案（trellis 插件侧）

按「治本 → 缓解」排序。

### 方案 1（治本）：不要把 spec 放进父会话可见的 `task` 入参

改 `inject-subagent-context.js`：注入内容只进**子代理自身上下文**，父会话的 `args.prompt` 只保留一句指引。

实现选项：

- **a. 写进子会话首条消息**：利用 opencode 的 `subtask` / 子会话机制，在创建子会话时把 context 作为 system 或首条 user 注入，而不是塞进 `task` 工具参数；
- **b. 落盘 + 引用**：把拼接好的 context 写到临时文件（如 `.trellis/tasks/<task>/.injected-context.md`），`args.prompt` 里只写「Read `.trellis/tasks/<task>/.injected-context.md` first」。这样父会话历史里只有一行路径。

> 验证要点：改完后 DB 里 `part.state.input.prompt` 的长度应回落到 KB 级；子代理仍能读到完整 spec（检查子会话首个请求的 messages）。

### 方案 2（治本配套）：引入「每会话」全局预算，而非每 task

给 `ContextBudget` 增加会话维度：

- 由插件维护一个以 `sessionID` 为键的 Map，记录本次会话已注入的总字节；
- `getImplementContext` / `getCheckContext` / `getResearchContext` 共用该 Map；
- 超过全局上限（建议 64KB~96KB，远小于并发 3 × 128KB）时，后续 task 只注入索引行。

这样并发 3 个 task 时，第一个吃满预算、后两个自动退化为索引，模型按需 `read`。

### 方案 3（立即生效，零代码）：压低 `max_total_bytes` 并开启配置

在 `.trellis/config.yaml` 取消注释并调小：

```yaml
context_injection:
  max_file_bytes: 16384
  max_artifact_bytes: 32768
  max_total_bytes: 32768    # 每 task 32KB
```

配合 `indexNotice` 机制，超出的 spec 会变成索引行。以本次为例，7 个 spec 合计 79KB 会只有前 2~3 个被内联，其余降级为索引——子代理按需 `read`。

**这是最快的止血手段，不需要改代码，但会略微增加子代理的读取轮次。**

### 方案 4（必须配套）：spec 去重

同一 `implement.jsonl` 被多个并发 task 读取时，第 2、3 个 task 应跳过已注入的 spec，只保留 task 专属制品（prd/design/implement）。

最简实现：在方案 2 的会话级 Map 里记录**已注入的文件路径集合**，`materializeFile` / `materializeArtifact` 命中集合时直接返回索引行（reason 注明「already provided in this session」）。

### 方案 5（编排侧，兜底）：限制并发度

`trellis-implement` 这类重上下文的子代理，串行派发而不是并行。这属于 `.trellis/workflow.md` 或 implement agent 提示词的约束，不是代码改动。

注意这只是缓解：串行后第 2、3 个 task 的入参仍会累积在父会话历史里，只是峰值低一点。

---

## 四、验证方法

1. **量化**：改完后重新跑同一任务，用下面的查询对比「每次 task 调用的 prompt 字节数」：

   ```bash
   sqlite3 ~/.local/share/opencode/opencode.db \
     "select p.id, length(cast(json_extract(p.data,'\$.state.input.prompt') as blob))
      from part p where p.session_id='<session>' and json_extract(p.data,'\$.tool')='task';"
   ```

   目标：单 task < 32KB，3 task 合计 < 96KB。

2. **功能**：随机挑一个被降级为索引的 spec，确认子代理会主动 `read` 它并遵守其中规范（检查子会话的 read 工具调用）。

3. **去重**：确认第 2、3 个 task 的 prompt 里不再出现与第 1 个完全相同的 spec 全文（可用 `## Your Task` 前区段的 SHA1 对比，期望 3 份各不相同或大幅缩短）。

## 五、优先级

| 方案 | 作用 | 改动量 | 优先级 |
|---|---|---|---|
| 3 | 立即止血（压预算） | 仅配置 | P0 |
| 1 | 治本（不占父会话历史） | 中等 | P0 |
| 2 | 治本配套（全局预算） | 中等 | P1 |
| 4 | 消除重复注入 | 小 | P1 |
| 5 | 兜底限并发 | 文档/提示词 | P2 |

## 六、与 opencode 侧的关系

两边都修才是完整闭环：

- **trellis 侧（本文）** 决定「有多少字节被塞进 `task` 入参」——即问题的**源头体量**；
- **opencode 侧** 决定「这些字节进来后会不会爆、爆了能不能自救」——即问题的**兜底能力**。

只修 trellis：单一 32KB 上限下不会爆，但下次遇到别的超大工具入参（如 `write` 大文件内容、`bash` 长输出）仍会重演，且爆了仍然死循环。
只修 opencode：会触发压缩并恢复，但每轮都要为 256KB 的重复内容付出代价，压缩也会反复触发。

**建议两侧的 P0 同时落地。**
