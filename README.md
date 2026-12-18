# Trama

[![Platform](https://img.shields.io/badge/Platform-iOS_18.0%2B-black?style=flat-square&logo=apple)](https://developer.apple.com/ios/)
[![Swift](https://img.shields.io/badge/Swift-5.10%2B-F05138?style=flat-square&logo=swift&logoColor=white)](https://swift.org)
[![iOS Build](https://github.com/Reylumina/Frthink-iOS/actions/workflows/ios.yml/badge.svg)](https://github.com/Reylumina/Frthink-iOS/actions/workflows/ios.yml)

**Trama** 是一款面向中文长篇创作的原生 iOS 写作应用，提供长篇叙事记忆、多字段本地检索与三层上下文编排，支持 Trama v2 纯明文 JSON 存档导入导出（历史 Android Frthink 备份可通过离线脚本转换为新版 JSON）。

---

## 1. 创作与叙事

![创作与叙事流程](assets/architecture-loop.svg)

创作工作台以「采纳正文」作为状态提交分界：

- **流式续写与多版本**：支持流式生成正文、独立折叠的思考过程与同轮多版本切换；未采纳的草稿不写入世界状态。
- **采纳提交与回滚**：采纳正文后提交剧情节点并在后台抽取增量状态；撤销、重做与撤回对话同步回滚支线账本。
- **选区改写**：改写正文片段时带入前后文衔接、在场档案、写作规则与仿写模板，并同步维护正文偏移。
- **视角与场次隔离**：支持按视角角色隔离未公开秘密（POV 盲区），按场次边界隔离前场正文。
- **语料收集与注入**：可从正文或粘贴片段中按规则提取可复用原句，按语料库、分类与标签管理；写作时注入提示词，并供文风蒸馏取样。
- **剧情推演与文风检查**：支持多维度剧情走向推演与本地旁白节奏检查。

---

## 2. 上下文编排与检索

![上下文编排与工具检索](assets/architecture-context.svg)

上下文按更新频率分为三层，兼顾长篇连贯性与服务端前缀缓存命中：

- **`Tier 0`（静态前缀）**：全局写作预设、技能、文风规范、共享宇宙与常驻世界观。
- **`Tier 1`（历史对话）**：通过 `ReFold` 滑窗管理对话历史，保留近期完整轮次并将超窗旧对话折叠为紧凑边界。
- **`Tier 2`（动态工作区）**：卷纲脉络、本地检索片段、在场实体状态、当前场次正文、语域范例与逐字写作规则。
- **端侧检索**：内置纯内存多字段 BM25F 检索引擎与中文分词，自动在本地召回早期正文片段、关联离场档案与历史事件/伏笔；同时提供可选的只读回查工具（正文检索、档案查阅、历史轮次恢复）。

---

## 3. 世界工作台、阅读与存储

![世界工作台与分文件加密存储](assets/architecture-storage.svg)

- **世界工作台**：分为「档案 · 剧情 · 规则」三栏，管理人物、地点、物件、世界观四类独立档案页、剧情时间线、伏笔追踪与逐字写作规则；支持两阶段全书同步与项目级平行分支。
- **阅读与翻译**：内置长篇阅读器，支持分层章节识别（中文章回/卷章/序终/IF 分支、英文数词与 Markdown 标题）、全文搜索、书签、三套纸感主题（燕麦暖纸、晨雾瓷白、松烟青纸）及对应深色展墙（全应用同步覆盖正文、气泡、卡片、列表与强调色），以及原文/译文对照。
- **用量统计**：本地记录按日与按模型的 Token 消耗及缓存命中率，在设置页通过 Swift Charts 展示趋势与构成。
- **本地加密与归档**：正文分页、叙事账本与剧情增量日志采用 `AES-256-GCM` 本地加密，主密钥与 API Key 存系统 Keychain；支持 JSON 归档导入导出及常见编码 `.txt` 导入导出。

---

## 4. 模型服务商

支持配置多个服务商实例，并可为「翻译」与「世界更新」分别指定独立模型；思考档位按服务商协议与 `/models` 下发的模型能力自动匹配，后台结构化任务自动禁用思考：

| 服务商 | 接口协议 | 说明 |
|---|---|---|
| DeepSeek | Chat Completions | 思维链分流（`low` / `high` / `max`）与缓存命中统计 |
| Claude | Anthropic Messages (`/v1/messages`) | Adaptive Thinking（`output_config.effort`）与双缓存断点 |
| Gemini | Gemini REST (`/v1beta`) | `thinkingConfig.thinkingLevel` 与显式/隐式缓存 |
| OpenRouter | Chat Completions | 统一 `reasoning` 参数路由与 `/models` 推理能力自动识别 |
| 自定义服务商 | Chat Completions / Responses / Anthropic Messages | 内置 OpenAI、Kimi、智谱 Z.ai、通义千问、MiniMax、腾讯混元、Grok、Ollama Cloud、OpenCode Go、Command Code、OpenDesign 等端点预设，支持本地回环免 Key 服务 |

---

## 5. 项目结构

```text
.github/workflows/ ios.yml（模拟器编译、真机归档与未签名 IPA 构建）
assets/            架构图 SVG
App/               应用入口、根导航与署名
SelfCheck/         运行时自检（SelfCheck / NarrativeSelfCheck / ContextEngineSelfCheck，仅 Debug）
Core/
  Archive/         Trama v2 纯明文 JSON 存档与自检向量
  Design/          主题色板、语义 Theme 与通用组件
  LLM/             多协议客户端与工厂
  Models/          项目、世界、设置与用量数据模型
  Narrative/       叙事账本、剧情图、ReFold、Query-Cone 与预检
  Prompts/       提示词模板、上下文组装与文风提炼
  Store/           全局状态、单书会话、加密存储与 BM25F 索引
Features/          Corpus、Library、Narrative、PromptManager、Reader、Settings、World、Writer
Trama.xcodeproj/
Info.plist
```

---

## 6. 构建与安装

- **环境要求**：iOS 18.0+（iOS 26 启用 Liquid Glass）、Xcode 16.0+，无第三方依赖。
- **模拟器编译**：
  ```bash
  git clone -b trama https://github.com/Reylumina/Frthink-iOS.git
  cd Frthink-iOS
  xcodebuild -project Trama.xcodeproj -scheme Trama \
    -destination 'generic/platform=iOS Simulator' build
  ```
- **未签名安装包**：通过 `.github/workflows/ios.yml` 构建 `Trama-unsigned.ipa`，使用 AltStore、SideStore、Sideloadly 或 TrollStore 安装。

---

## 署名与许可证

- 产品早期架构参考 Android 版 **Frthink v0.8.236**（原作者 **Fr33**）；历史备份离线转换脚本见本地工具 `script/frthink_to_trama.py`。
- 本仓库原创 iOS 代码与文档基于 [MIT License](LICENSE) 开源。
