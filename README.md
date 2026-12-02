# Trama

[![Platform](https://img.shields.io/badge/Platform-iOS_18.0%2B-black?style=flat-square&logo=apple)](https://developer.apple.com/ios/)
[![Swift](https://img.shields.io/badge/Swift-5.10%2B-F05138?style=flat-square&logo=swift&logoColor=white)](https://swift.org)
[![iOS Build](https://github.com/Reylumina/Frthink-iOS/actions/workflows/ios.yml/badge.svg)](https://github.com/Reylumina/Frthink-iOS/actions/workflows/ios.yml)

**Trama** 是源自 Android 应用 Frthink v0.8.213（由 Fr33 开发，包名 `com.frthink.app`）的非官方 iOS 叙事引擎派生版，与原作者无隶属关系；原应用及其提示词的版权均归原作者所有。

Trama 在保留原版创作流、提示词体系与 `.frthink` 存档兼容的基础上，重构了面向长篇小说的叙事记忆与上下文引擎。

## 1. 创作与叙事流程

![创作与叙事流程](assets/architecture-loop.svg)

创作流程分为读时生成（步骤 1–4）与写时入库（步骤 5–8），以点击「插入」或「追加正文」作为状态提交的分界线：

- **流式续写与多版本切换**：支持流式生成正文与独立折叠的思考过程卡片；同一轮指令可多次重生成并左右切换候选版本。
- **采纳时提交**：未采纳的候选草稿不会改写世界状态；仅在采纳正文后才提交剧情节点，并随系统撤销、重做及撤回指令同步回滚全部支线账本。
- **语境感知选区改写**：选中正文片段改写时，自动带入前后文衔接、在场档案约束、写作规则与仿写模板；正文前中段编辑与改写后同步平移 `continuationAnchor`、`sceneBoundaryOffset`、剧情节点锚点及 `AnchorIndex` 的 UTF-16 偏移，防止长文定位漂移。
- **场景切换剪枝与防回流**：支持手动标定或后台自动检测转场边界（`sceneBoundaryOffset`），仅将当前场次正文放入尾部窗口并同步过滤跨场检索，避免前场高刺激原文持续回流干扰续写。
- **分支走向推演**：按 6 条正交推进维度（主动推进 / 信息差 / 外部介入 / 蓄势缓冲 / 压力与取舍 / 场景切换）配合外部随机抽签生成 2–3 条可执行场景节拍（`T=0.75`），支持「换一批」轮换维度与标题排重；仅依赖全局基调、在场人设底线、POV 盲区与未决线索（与词句级文风规则解耦），采纳后连同节奏重心一并送入续写。
- **叙事视角（POV）隔离**：指定当前章节的视角角色后，在上下文组装前剔除与该角色盲区（`knowsSecret == false`）冲突的客观事实，避免未公开秘密透传给模型；在场人物认知按盲区优先限制单角色最多 3 条。
- **增量抽取与两阶段全书同步**：
  - **实时采纳冷同步**：采纳正文后截取前方 `200` 字只读前情，并附带排序后的进行中事件、已知近况（`F1/F2…`）与活跃角色认知（`B1/B2…`），后台关闭思考、以 `0.15` 低温调用「世界更新模型」抽取单步增量；结构化世界任务固定采用 `0.2` 低温非流式请求。
  - **两阶段全书同步与终态整理**：全书按 `3500` 字切块并保留 `250` 字只读前情。阶段 1 抽取四类档案与精确动态事实（`changed` 筛选、整句快照替换、跨字段去重、`canonicalAttribute` 规范槽位覆写及 `negated_fact_ids` 撤回），阶段 2 基于已有实体与活跃认知抽取剧情事件、五态伏笔与角色认知（支持 `belief_id` 原位覆写、归一化主题去重及 `negated_belief_ids` 撤回）；两阶段共享请求级短编号（`E1`/`F1`/`B1`/`EV1`/`T1` 及 `NEW:`），单次传入最多 `20` 个优先实体并在完成后统一写入。同步与去重结束后，对反复修改或近况膨胀的实体条件触发终态档案整理（只整理档案与近况，不改动剧情线）。未命中正文逐字引用的非撤回推测事实会在入账前被拦截。

## 2. 上下文编排与工具检索

![上下文编排与工具检索](assets/architecture-context.svg)

上下文按更新频率分为三层，将慢变内容严格固定在前部以保护服务端 KV Prefix Cache 命中率，高频变动与全书索引放入动态槽位：

- **三段式上下文窗口**：
  - `Tier 0`（冻结静态前缀）：仅保留全局写作基准（系统预设、可开关技能、去 AI 味规则）、共享宇宙、常驻世界观（始终生效）、静态文风模板，避免每章提交导致前缀失效；全书质心样本不进前缀，仅在当前场次正文不足 1000 字且无场景范例命中时，放到 `Tier 2` 正文之后补位。
  - `Tier 1`（非破坏性滑窗折叠对话流）：保留最近完整对话与工具记录（历史窗口上限：128K+ 模型 12K、500K+ 模型 16K，减少旧草稿对续写的惯性影响）；早期超窗历史折叠为单条紧凑边界提示，重复工具结果自动去重，并防止切断工具调用与返回配对。
  - `Tier 2`（尾部动态工作区）：把卷纲脉络、目录（仅开启工具时附带，不超过 80 行并为未决伏笔留位）、早期 BM25/锚点预检索与语域匹配样本放在前段，中段放入中文属性标签的在场与一跳实体、去重后的剧情线及 `2K / 6K / 12K` 当前场次正文，最后紧贴用户指令附上 `AuthorDirectiveLedger` 逐字写作规则、规则优先级声明、按需触发的 `【本轮节奏调整】`（仅当尾段 1,500 字对白比例超全书基线或末尾连续 4 段及以上对白且非对话指令时注入，不动 `Tier 0`）与当前待写目标；无工具模式下隐藏实体内部哈希 ID，并通过整句裁剪与视角盲区隔离控制噪声。
- **只读工具、中文分词与缓存观测**：
  - `grep_manuscript`：在续写锚点之前的分页正文中检索（非正则模式自动展开同实体别名并支持空格多词共现）。超限时按全书进度时间分桶均衡抽样并回显页段命中分布，长句围绕命中位置居中裁剪，输出按完整条目截断并附带时序优先级说明；非法正则直接返回语法报错；字面未命中时复用按页增量缓存 BM25（结合 `NaturalLanguage.NLTokenizer`、本书实体专名保护与中文停用词过滤）检索关联段落。
  - `read_entity_page`：支持按 ID、归一化或模糊名称查找并合并同名异类档案；未命中实体时顺带检索匹配的关键事件与伏笔，并提示可用档案清单。
  - `restore_turn`：将早期滑出窗口的对话轮次按步骤区间恢复到上下文末尾，不改动历史前缀缓存。
  - 关闭或不支持工具调用的接口不注入 `BOOK_INDEX` 目录和 `restore_turn` 提示，改用端侧 `NLTokenizer` 分词 BM25（按 `utf16Start` 升序）预检索；摘要去重与超长档案裁剪同样采用 `NLTokenizer(unit: .sentence)` 断句，避免从半句话中间截断。
  - 「提示词回看」（`RequestSnapshotsSheet`）顶部实时汇总并展示三端 API 返回的真实 KV Prefix Cache 累计与最近一次命中率。

## 3. 世界工作台、行文审校与存储

![世界工作台与分文件加密存储](assets/architecture-storage.svg)

世界页分为「档案 · 剧情 · 规则」三栏：

- **档案**：按人物、地点、物件、世界观四类管理独立档案页，列表底部直连跨书「共享宇宙世界书」。人物区分「身份」「性格与背景」与「说话风格」，动态状态按规范槽位随时间线覆写并支持近况撤回；支持锁定单条档案基础设定以防自动同步或离线审计覆写；世界观区分「按关键词触发」与「始终生效」，不与戏外写作规则混淆。详情页展示分类圆形徽章、中文属性标签（如「所在」「持有」「对某人」）、关联关键事件与冲突确认。
- **剧情时间线与关键事件**：以单轨主路径线性展示幕次规划与关键事件（按故事线分组记录起因、经过、结果）；平行试写与分支稿通过书库「项目级分支」隔离正文与对话。
- **伏笔追踪与分层摘要**：伏笔按 `潜伏 → 待回收 → 已回收 / 已放弃` 流转，未决状态展示触发时机与原文埋设依据；已发生节拍逐级归纳为近期场次卡、阶段剧情线与卷纲摘要。
- **写作规则**：管理全局或指定档案作用域的写作要求与禁忌，生成时逐字注入 `Tier 2`，不经摘要改写；规则页底部直连跨书「全局写作基准与技能」。
- **文风提炼、行文观感与世界核查**：
  - **文风提炼**：按全书语言指纹质心与四类语域槽位（低对白叙述、快节奏短句、平衡穿插、舒缓长句）分散抽取代表性样章，并持久化全书客观对白基线（`baselineDialogueRatio`）；由模型为样章生成 `[场景｜节奏｜对白]` 语域标签与技法概括，仿写规范允许附简短原词例证；续写时以 `<style_reference_only>` 隔离注入，范例对白上限锚定全书基线，语域或对白密度不匹配时直接省略。
  - **行文观感**：本地检测旁白中空泛修饰、重复指代、套路转折、旁白破折号与连续裸代词五项节奏指标（跳过引号内人物对白），支持切换「文学 / 正剧」与「网文 / 快节奏」两档尺度；点击片段可直接调起带上下文的选区改写，应用后自动重检。
  - **世界核查**：核对正文与档案，排查已知情角色的过时认知、冗长条目与超期伏笔，保留 `knowsSecret == false` 的人物盲区；机械锚点仅保留已知实体与明确的章回卷节标记。
  - **统一文档与触感控件**：只读长文、档案预览与仿写模板统一使用 `MarkdownDocumentView`，全应用滑块统一使用带刻度与步进触感的 `TactileSlider`。
- **阅读、翻译与共享宇宙**：阅读器支持章节识别、全文搜索（缺页与非 BMP 代理对下保持定位准确）、书签与排版调节；翻译页在原文分段缩减后自动清理遗留末尾译文；共享宇宙支持跨书稿复用世界词条。

## 4. 模型供应方与提示词分层

在设置页配置服务地址与模型。API Key 保存在 iOS 系统 Keychain 中，不写入普通文件或备份存档。支持服务端返回用量（含 Prompt Cache 命中统计）与本地单遍 $O(N)$ 估算结合的 Token 统计与动态上下文预算管理。任务模型按职责拆分为「翻译模型」与「世界更新模型」（统一负责后台状态抽取、档案提取与长期规则归纳）；提示词管理分为「全局写作基准」（全局预设、去 AI 味规则、技能）、「单书规则」（仿写模板、写作规则）与「长期规则摘要」三层。

| 供应方 | 协议 / 默认地址 | 默认模型 | 说明 |
|---|---|---|---|
| DeepSeek | `https://api.deepseek.com` | `deepseek-flash` | 支持原生思维链分流与 `prompt_cache_hit_tokens` 观测（1M 上下文） |
| Claude（Anthropic） | `https://api.anthropic.com` | `claude-sonnet-5-5` | 原生 `/v1/messages` 协议，支持 Extended Thinking、双缓存断点与 `cache_read_input_tokens` 观测；支持自定义地址接入智谱、Kimi、MiniMax 等 Anthropic 兼容端点 |
| Gemini（Google） | `https://generativelanguage.googleapis.com` | `gemini-4-argon` | 原生 `/v1beta` REST 协议，支持 `thinkingConfig`、工具调用、显式 `cachedContents`（自动回退隐式缓存）与 `cachedContentTokenCount` 观测 |
| OpenRouter | `https://openrouter.ai/api/v1` | `deepseek/deepseek-v4.1-flash-1017` | 支持统一 `reasoning` 参数、可选 `min_p` 采样参数透传与 `cached_tokens` 观测 |
| OpenAI Responses | `POST /responses`（默认 `https://api.openai.com/v1`） | 自定义 | 原生 Responses API 协议（默认 `store: false` 无状态隐私模式），支持流式输出、思考摘要、工具调用与 `cached_tokens` 观测；提供 OpenAI、OpenRouter、阿里云百炼 / Coding Plan、火山方舟、Grok 等常用服务端点 |
| OpenAI 兼容 | `POST /chat/completions`（自定义或常用服务端点） | 自定义（`OpenCode Go` 默认 `deepseek-v4.1-flash`） | 提供 OpenAI、Kimi（Moonshot）、智谱 Z.ai、通义千问（DashScope）、MiniMax、腾讯混元、Grok（xAI）、Ollama Cloud、OpenCode Go、Command Code、OpenDesign 等常用按量端点，支持 `cached_tokens` 观测 |

## 5. 数据与存储

- **本地加密与增量日志**：本地书稿正文分页（`body.pages/*.bin`，并在 `body.meta.json` 记录每页真实 UTF-16 起点偏移）、叙事账本（`ledgers.json`）、剧情图谱增量日志（`story_graph.wal`）与检查点快照（`checkpoints/*.json`）均使用 `AES-256-GCM` 加密存储，主密钥保存在系统 Keychain。
- **导入与导出**：兼容原版 `.frthink` 归档导入与导出；正文与译文支持 UTF-8、UTF-16、GB18030 编码文本导入及 `.txt` 导出。

## 6. 构建与安装

### 环境要求
- iOS 18.0 及以上（iOS 26 及以上启用原生 Liquid Glass 材质，iOS 18 使用系统毛玻璃材质）
- Xcode 16.0 及以上，无第三方依赖

### 编译

```bash
git clone -b trama https://github.com/Reylumina/Frthink-iOS.git
cd Frthink-iOS

xcodebuild -project ios/Frthink.xcodeproj -scheme Frthink \
  -destination 'generic/platform=iOS Simulator' build
```

GitHub Actions 工作流（[`.github/workflows/ios.yml`](.github/workflows/ios.yml)）可直接构建未签名安装包 `Trama-unsigned.ipa`，通过 AltStore、SideStore、Sideloadly 或 TrollStore 安装至设备。

## 署名

| 项目 | 内容 |
|---|---|
| 原作 | Fr33 |
| 原应用 | Frthink v0.8.213（Android，`com.frthink.app`） |
| 原版署名 | `Power by Fr33` |

原版设置页中的版本行和 `Power by Fr33` 署名行在 Trama 中原样保留。

## 许可证

本仓库的原创 iOS 代码与文档基于 [MIT License](LICENSE) 开源；原 Android 应用 Frthink 及原版提示词的版权归原作者 Fr33 所有。
