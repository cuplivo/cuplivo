<div align="center">

<img src="assets/app_icon.png" alt="Cuplivo" width="112" />

# Cuplivo

**开源的 LLM 客户端，覆盖手机与桌面。**

一个应用接入所有主流模型，给模型一个能真正做事的工作区，数据始终留在你自己的设备上。

<p>
  <a href="https://github.com/cuplivo/cuplivo/releases/latest"><img src="https://img.shields.io/github/v/release/cuplivo/cuplivo?style=flat-square&amp;label=release" alt="Latest release" /></a>
  <a href="https://github.com/cuplivo/cuplivo/releases"><img src="https://img.shields.io/github/downloads/cuplivo/cuplivo/total?style=flat-square" alt="Downloads" /></a>
  <a href="https://github.com/cuplivo/cuplivo/stargazers"><img src="https://img.shields.io/github/stars/cuplivo/cuplivo?style=flat-square" alt="Stars" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/github/license/cuplivo/cuplivo?style=flat-square" alt="License" /></a>
  <a href="https://flutter.dev"><img src="https://img.shields.io/badge/built%20with-Flutter-02569B?style=flat-square&amp;logo=flutter&amp;logoColor=white" alt="Built with Flutter" /></a>
</p>

<p>
  <a href="https://discord.gg/Tb8DyvvV5T"><img src="https://img.shields.io/badge/Discord-5865F2?style=for-the-badge&amp;logo=discord&amp;logoColor=white" alt="Discord" /></a>
  <a href="https://qm.qq.com/q/9Rnnf7XyNO"><img src="https://img.shields.io/badge/QQ%20%E7%BE%A4-0366CC?style=for-the-badge&amp;logo=qq&amp;logoColor=white" alt="QQ 群" /></a>
</p>


[官网](https://kelivo.psycheas.top) · [使用手册](https://kelivo.psycheas.top/guide) · [下载](#-下载) · [更新日志](CHANGELOG_CN.md) · [反馈问题](https://github.com/cuplivo/cuplivo/issues) · [QQ 群](https://qm.qq.com/q/9Rnnf7XyNO) · [Discord](https://discord.gg/kaTf8CXG4)

[English](README.md) · **简体中文**

</div>

## 💡 简介

Cuplivo 是 Kelivo 的社区分支，是基于 Flutter 构建的跨平台 LLM 客户端，支持 Android、iOS、macOS、Windows 和 Linux。你可以填入自己的 API Key，也可以直接登录已支持的订阅账号，在同一个应用里使用 OpenAI、Gemini、Claude、DeepSeek、OpenRouter 以及任何 OpenAI 兼容服务。

Cuplivo 不只是聊天。模型可以联网搜索、调用 MCP 服务器、按技能完成任务，并记住对你重要的信息。为对话绑定**工作区**后，模型还能读写文件、执行命令：在手机上运行于 Linux 沙盒中，在电脑上直接使用本机 Shell。

对话、设置和文件都保存在本地。Cuplivo 没有自己的账号体系，需要时可以备份到 WebDAV 或 S3 兼容存储。

## ✨ 5.0 新增

- **实验性远程同步** —— 不在同一网络下的两台设备通过内嵌的 tailcat WireGuard 隧道同步：NAT 穿透成功时点对点直连，否则走 Tailscale 官方公共 DERP 中继，无需账号，无需端口映射。
- **远程 DeepSeek Harness 作为助手** —— 一台 DSH 实例与本地助手并列，聊天页在 WebView 里打开它自己的 WebUI；可通过带 token 的公网链接接入，或经 `@ds-hu/dsh-tailcat-remote` 插件发布的 tailnet 地址接入。
- **子代理可以指定目标** —— 委派可以交给另一位助手并继承其提示词与模型配置，最多三层深，运行期间与委派方双向通信。
- **群聊可以只重写一条回复** —— 单个成员的回复用与单人聊天同一枚 ↻ 重新生成，这一轮里其余回复不受影响。
- **局域网同步协议 11** —— 两端都需要更新：对话与工作区的硬上限都已移除，传输在上一页停下的位置续传。

> **5.0 之后同步已经改变。** 局域网同步与实验性远程同步已合并为单一的 tailcat 传输：协议 12，所有设备一起升级，并重新配对。详见[更新日志](CHANGELOG_CN.md)与 [ADR-0022](docs/adr/0022-tailcat-sole-sync-transport.md)。

## ✨ 4.0 新增

Cuplivo 4.0 把代码基线整体搬到 **Kelivo v1.3.0**，并在其上重新实现 Cuplivo 自有特性。此后本仓库随 Kelivo 的版本更新持续 rebase，而非永久 diverge，上游的改进会持续到来。

- **同步** —— 对话、其背后的业务数据、附件与技能在你的多台设备之间跟随你，同一网络或跨网络，通过内嵌的 tailcat WireGuard 隧道。扫码一次性配对（设备的 tailcat 地址 + 一次性 PIN），同步后无需重启：无 Cuplivo 服务器、无中心设备、无需手工合并。
- **输入草稿** —— 未发送的输入内容（文本、图片路径与文档附件）跨重启保留，意外退出不再白写。
- **手动优先的图片压缩** —— 在 Kelivo 自动压缩之外，还可以手动压缩：选择 JPEG / PNG / 原图，设置长边与质量，1:1 对比前后效果，并给出整图体积预估。

4.0 与 Kelivo、Cuplivo 3.x **并存安装**：不会覆盖任何一方，数据也不会自动迁移。迁移方法见[更新日志](CHANGELOG_CN.md)（从 3.x 迁移请用「数据迁移 → 导出 Kelivo 兼容备份」，而非常规导出）。

## 💖 赞助

<table>
<tr>
<td width="180" align="center" valign="middle">
  <a href="https://sta1n.ai/"><img src="docs/sponsors/sta1n.png" alt="STA1N API" width="150"></a><br />
  <b><a href="https://sta1n.ai/">STA1N API🍪</a></b>
</td>
<td valign="middle">感谢<a href="https://sta1n.ai/">STA1N API🍪</a>对 Kelivo 的赞助与支持！专注角色扮演（RP）的 API 服务，为角色聊天提供更多选择。</td>
</tr>
<tr>
<td width="180" align="center" valign="middle">
  <a href="https://api.10dianai.com"><img src="docs/sponsors/10dian.png" alt="10dian-API" width="150"></a><br />
  <b><a href="https://api.10dianai.com">10dian-API</a></b>
</td>
<td valign="middle">感谢<a href="https://api.10dianai.com">10dian-API</a>对本项目的赞助！10dian-API 为广大开发者和玩家提供安全·快速·稳定的 API 服务，资费透明·价格低廉·体验至上，承诺 100% 不掺水。用一把钥匙，召唤全世界的 AI～</td>
</tr>
<tr>
<td width="180" align="center" valign="middle">
  <a href="https://go.toter.me/?from=kelivo"><img src="docs/sponsors/sean-ai.png" alt="Sean AI" width="150"></a><br />
  <b><a href="https://go.toter.me/?from=kelivo">Sean AI</a></b>
</td>
<td valign="middle">感谢 <a href="https://go.toter.me/?from=kelivo">Sean AI</a> 对 Kelivo 的赞助！无需注册或填写密钥，打开 Kelivo 即可免费试聊 20 次。提供入梦、DeepSeek、Gemini、Claude 等热门模型，陪伴创作、日常畅聊都拿手。注册、每日签到可领免费额度，<a href="https://go.toter.me/buy?from=kelivo">官网包月</a>不限次数畅聊。</td>
</tr>
<tr>
<td width="180" align="center" valign="middle">
  <a href="https://sui-xiang.com"><img src="docs/sponsors/suixiang.jpg" alt="随想AI中转" width="150"></a><br />
  <b><a href="https://sui-xiang.com">随想AI中转</a></b>
</td>
<td valign="middle">感谢<a href="https://sui-xiang.com">随想AI中转</a>对本项目的赞助！随想AI中转 是一家可靠高效的 API 中继服务提供商，提供 Claude、Codex、Gemini 等的中继服务。注重隐私的中转站·无数据倒卖·无模型掺水，隐私，透明，极速售后。新账户注册每日签到就送 0.5 元测试额度，充值额度 1:1，无需订阅，按量付费。多线路冗余、跨区域容灾、自动故障切换，长链路 SSE 不中断。99.9% 可用性，关键调用从不掉队。</td>
</tr>
<tr>
<td width="180" align="center" valign="middle">
  <a href="https://api.mutoken.top"><img src="docs/sponsors/mumu-api.png" alt="Mumu API" width="150"></a><br />
  <b><a href="https://api.mutoken.top">Mumu API</a></b>
</td>
<td valign="middle">感谢 <a href="https://api.mutoken.top">Mumu API</a> 对 Kelivo 的赞助！Mumu API ——稳定直连、不掺水、不存对话的 1:1 透明汇率中转站，覆盖 GPT、Claude、Gemini 等主流模型。<br />输入 <code>kelivo</code> 即可领取专属限时额度！</td>
</tr>
<tr>
<td width="180" align="center" valign="middle">
  <a href="https://api.muteki.site/register?aff=kelivo&promo=kelivo"><img src="docs/sponsors/marucode.jpg" alt="MaruCode" width="150"></a>
</td>
<td valign="middle"><b><a href="https://api.muteki.site/register?aff=kelivo&promo=kelivo">MaruCode</a></b> 是一家偶尔做做慈善的小破站 API，自营号池，已运营半年有余。本站不搞充值营销套路，主要提供 Codex（GPT 6.2 Astra Sol 等）、Claude Code（Claude Fable 5.2、Opus 5.5 等）、GPT Image 2.6 等主流模型，独家支持 WebSocket 协议，Cache Hit 90%+，明码标价（Codex 0.3x，CC 1.7x）。站内 3K 人，欢迎学校、企业、工作室和个人对接。<a href="https://images-2.muteki.site">生图工作台🖼️</a></td>
</tr>
<tr>
<td width="180" align="center" valign="middle">
  <b><a href="https://ai.ota1245.top/">砂糖酒馆</a></b>
</td>
<td valign="middle">感谢<a href="https://ai.ota1245.top/">砂糖酒馆</a>对本项目的赞助！砂糖酒馆主营角色聊天，按次收费，价格透明。提供 Gemini、Claude、DeepSeek、GLM 等主流文本模型，以及 NAI 生图、TTS 和视频模型。注重隐私，无数据倒卖，无模型掺水，充值额度 1:1。<a href="https://www.16688.com.cn/shop/S929990">购买链接</a>。</td>
</tr>
</table>

如果上游 Kelivo 项目对你有帮助，也欢迎通过[微信赞赏](docx/sponsor.jpg)支持它。

## 📸 截图

<p align="center">
  <img src="docx/screenshot_1.png" alt="Markdown、表格与公式渲染" width="200" />
  <img src="docx/screenshot_2.png" alt="工作区中的智能体" width="200" />
  <img src="docx/screenshot_3.png" alt="Linux 沙盒终端" width="200" />
  <img src="docx/screenshot_4.png" alt="联网搜索与引用" width="200" />
</p>

## 🚀 下载

| 平台 | 获取方式 | 安装包 | 系统要求 |
| --- | --- | --- | --- |
| iOS / iPadOS | [GitHub Releases](https://github.com/cuplivo/cuplivo/releases/latest) | 未签名 IPA（需自签） | iOS 15.0 及以上 |
| Android | [GitHub Releases](https://github.com/cuplivo/cuplivo/releases/latest) | APK（`arm64-v8a`、`armeabi-v7a`、`x86_64`） | Android 7.0 及以上 |
| macOS | [GitHub Releases](https://github.com/cuplivo/cuplivo/releases/latest) | DMG | macOS 13.0 及以上，支持 Apple 芯片与 Intel |
| Windows | [GitHub Releases](https://github.com/cuplivo/cuplivo/releases/latest) | 安装程序（`setup.exe`）或免安装 ZIP | Windows 10 / 11（x64） |
| Linux | [GitHub Releases](https://github.com/cuplivo/cuplivo/releases/latest) | AppImage、DEB、RPM、tar.gz | x86_64，glibc 2.28 及以上 |

Linux 使用系统播放器播放视频。使用 AppImage 或 tar.gz 时，安装 `ffmpeg` 即可为视频生成封面。

官网的[下载页](https://kelivo.psycheas.top/downloads)提供同样的安装包。

## 🧭 快速上手

1. **添加模型供应商。** 打开 **设置 → 供应商**，为预置供应商填入 API Key 或添加自定义接口，然后拉取模型列表。如果使用 ChatGPT、Grok 或 Kimi Code 账号，也可以在 **添加供应商** 的 **账号登录** 页直接登录。
2. **开始对话。** 在输入栏选择模型；联网搜索、MCP 服务器、工具和思维链强度也在输入栏中按对话开启。
3. **让模型处理文件（可选）。** 打开 **设置 → 工作区与环境** 新建工作区，再在对话中绑定。Android 和 iOS 需要先在同一页面安装 Linux 环境；iOS 的环境随应用内置，无需下载。

[使用手册](https://kelivo.psycheas.top/guide)详细介绍了添加模型、记忆、世界书等功能的用法。

## ✨ 功能特性

### 🧠 模型与供应商

- **原生协议**：支持 OpenAI Chat Completions 与 Responses API、Google Gemini 与 Vertex AI、Anthropic Claude，并兼容任何 OpenAI 兼容接口，包括自部署的模型。
- **内置预设**：OpenAI、Gemini、Claude、DeepSeek、OpenRouter、硅基流动、阿里云千问、智谱、xAI、火山引擎等。
- **账号登录**：直接使用 ChatGPT（Codex）、Grok 或 Kimi Code 账号，自动同步可用模型并显示用量额度。
- **模型能力**：按模型设置输入输出模态、工具调用和推理能力；思维链强度可从关闭调到最高，也可以自定义 token 预算。
- **供应商内置工具**（视供应商支持情况）：原生联网搜索、URL 上下文、代码执行、代码解释器和图像生成。
- **多 Key 管理**：同一供应商可配置多个 API Key，支持轮询、优先级、最少使用和随机四种负载均衡策略，并自动标记异常的 Key。
- **请求控制**：在供应商、模型或助手级别自定义请求头和请求体；为每个供应商单独设置 HTTP、HTTPS 或 SOCKS5 代理；支持 Claude 提示词缓存、余额查询，以及按指数退避自动重试。
- **分组与分享**：为供应商分组，并通过二维码或文本分享、导入供应商配置。

### 🤖 智能体与工作区

- **工作区**：为对话绑定工作区后，模型可以使用 `shell`、`read_file`、`view_image`、`write_file`、`edit_file`、`list_dir`、`glob` 和 `grep` 八个工具。命令输出实时显示，文件修改以 diff 呈现；Shell 命令可以设为需要审批，按单条命令批准或在本次会话中全部允许。
- **手机上的 Linux 沙盒**：Android 通过 PRoot 运行 Ubuntu、Debian 或 Alpine Linux，也可以导入自己的 rootfs 镜像；iOS 内置基于 iSH 的 Alpine Linux，无需额外下载。可在应用内安装 Python、Node.js、Git、SSH 等常用工具，并通过测速为 apt/apk、pip 和 npm 选择最快的镜像源。
- **桌面端原生运行**：在 macOS、Windows 和 Linux 上，工具直接在系统 Shell 中运行，工作区可以是应用托管的文件夹，也可以链接电脑上的任意文件夹。
- **文件与终端**：内置文件浏览器，可预览 Markdown、HTML、CSV、图片和文本。手机端提供应用内终端，桌面端可在系统终端中打开工作区。手机端还可以把最多 10 个外部文件夹以只读或读写方式挂载到沙盒中。
- **环境变量**：所有工作区共享，并可防止变量值出现在命令输出中。
- **技能**：技能是包含 `SKILL.md` 的文件夹，可以通过粘贴 Markdown、导入 `.md` 或 `.zip` 文件、填写 GitHub 链接添加，并按助手或按对话启用。内置的 *skill-creator* 技能可以帮助模型编写新技能。
- **MCP**：通过 Streamable HTTP、SSE 或 STDIO 连接 Model Context Protocol 服务器，支持 OAuth 登录、JSON 导入和按工具审批，并内置 fetch 服务器。STDIO 服务器在桌面端原生运行，在手机端运行于 Linux 沙盒中。
- **子代理**：模型可以把一件自成一体的事交给子代理——它有自己的会话，工作区来自委派方，也可以指定另一位助手、模型与深度（最多三层）。它不阻塞当前回复，运行期间可与委派方双向通信，做完后回到父对话汇报。
- **向用户提问**：模型可以暂停下来，用选择题或开放式问题向你确认，再根据回答继续。
- **设备工具**：时间、剪贴板、计算器和文本转语音全平台可用；日历和定位支持 Android 与 iOS；屏幕使用时间支持 Android；天气、提醒事项和 Apple 健康数据支持 iOS。
- **定时任务**：按计划让指定助手执行提示词，例如每天早上的简报，结果保存为对话。支持 Android 和桌面端。

### 🧩 助手、记忆与上下文

- **助手**：每个助手都可以单独配置模型、支持模板变量的系统提示词、预设消息、采样参数、上下文消息数量、自定义请求、工具、MCP 服务器、技能、默认工作区、快捷短语、正则替换规则、头像和聊天背景，并可以用标签分类管理。
- **远程助手**：一台可经带 token 的公网链接或 tailcat 隧道连上的 DeepSeek Harness 实例可以当作助手使用——聊天页打开它自己的 WebUI，顶部是 Cuplivo 的返回栏。它不出现在依赖本地模型的入口里（群聊成员、定时任务、记忆与主动关怀），并且可以随时删除；最后一个本地助手受删除保护。
- **长期记忆**：开启自动整理后，每次对话结束时，后台流程会判断哪些信息值得记住，再提取、去重、合并为身份、工作流、语气、指令四类记忆。记忆可以是全局的，也可以只属于某个助手。所有记忆都可以浏览、编辑和归档；你还可以维护结构化的用户画像，并逐步查看每次后台整理的过程。注入的记忆保持稳定，不影响提示词缓存命中。
- **世界书**：由关键词或正则表达式触发的设定条目，可配置注入位置、角色和深度。
- **指令注入**：可复用的提示词卡片（例如内置的学习模式），在发送消息前应用。
- **对话工具**：压缩上下文并开启新对话、创建分支、保留多个回复版本、不留记录的临时对话、聊天建议，以及按对话单独设置模型和系统提示词。内置工具的描述也可以自行修改。
- **Ta 的来信（主动关怀）**：每个助手的「记忆」与「本地工具」之间新增**角色扮演**页签，用于配置主动关怀——总开关（对话未单独设置时跟随）、两段提示词、时间决策可读取的最近消息条数，以及各对话的下次来信时间。来信结合人设、记忆、世界书与历史上下文生成，落库为普通助手消息：Android 由精确闹钟唤醒应用投递，桌面端在应用运行期间投递，iOS 投递到达通知、正文在下次打开应用时生成。决策模型可单独指定，否则沿用聊天模型链。

### 🔍 搜索、语音与视觉

- **联网搜索**：支持 29 种搜索服务，其中包括 Bing、DuckDuckGo、SearXNG、Brave、Exa、Tavily、Jina、Perplexity、Serper、Firecrawl、You.com、LinkUp、Parallel、Querit、TinyFish、AnySearch、Kagi、Kimi、4get、Keenable、Grok、Ollama、博查、秘塔、智谱、豆包和阶跃星辰。多个 API Key 自动轮换，回答附带引用来源。
- **文本转语音**：系统 TTS，或 OpenAI、Gemini、Azure、ElevenLabs、MiniMax、通义千问、Groq、xAI、MiMo、阶跃星辰和 Fish Audio。
- **语音识别**：系统识别、离线本地模型，或 OpenAI Realtime、阿里云 DashScope、火山引擎、MiMo、阶跃星辰等云端服务。
- **多模态输入**：图片、PDF 和 Word 文档、文本与代码文件，以及模型支持时的音频；可以指定视觉模型进行 OCR，图片上传压缩质量可调。
- **图像生成**：支持图像输出模型和供应商的生图工具，输入栏提供绘图模式。
- **翻译**：直接翻译单条消息，或使用独立的翻译页面。

### 📝 阅读与管理

- **渲染**：Markdown、代码高亮、LaTeX 公式、表格、Mermaid 图表（可导出 PNG）和 HTML 预览。
- **导出**：将单条或选中的多条消息导出为 Markdown、纯文本或图片。
- **导航**：长对话迷你地图、全局搜索所有对话、置顶，以及在助手之间移动对话。
- **统计**：聊天热力图、token 用量（输入、输出和缓存），以及按模型和助手的使用排行。

### 🎨 外观

- 浅色与深色模式、Android 12+ 动态取色、内置调色板，以及可通过 JSON 分享的自定义主题。
- 聊天壁纸和渐变背景。消息气泡可选默认、毛玻璃或纯色样式，颜色、边框、圆角和模糊程度均可调整。
- 可使用系统字体、导入本地字体，或按需下载 Google Fonts，界面字体与代码字体分别设置。
- 界面支持简体中文、繁体中文、英文、俄语、韩语和土耳其语。

### 🔒 数据与隐私

- **本地存储**：对话、设置和附件都保存在你的设备上。
- **备份与恢复**：支持 WebDAV、S3 兼容存储和本地文件，恢复时可选择完全覆盖或合并。
- **本地副本**：自动在设备上保存数据快照，并额外保留上周和上个月各一份；每次恢复前也会先保存一份。
- **导入**：Cherry Studio、Chatbox，以及 ChatGPT、Claude、DeepSeek、Gemini、Grok、Open WebUI、NextChat、LobeChat 的导出——由官方导入工具箱在浏览器里转换，文件不会上传。
- **诊断**：请求日志、上下文日志（记录实际发送给模型的完整内容），以及存储空间占用明细。

### 🔄 同步

对话、其背后的业务数据、附件、技能与工作区内容在你的多台设备之间跟随你——同一网络或不同网络皆可——通过内嵌的 [tailcat](https://github.com/tailscale/tailcat) WireGuard 隧道：NAT 穿透成功时点对点直连，失败时经 Tailscale 官方公共 DERP 中继回退，无 Cuplivo 服务器、无中心设备、无需账号、无需端口映射。设备之间传输的内容端到端加密；中继只能看到连接元数据，无法解密同步内容。

- **配对一次，扫码或粘贴地址** —— 二维码携带设备的 tailcat 地址、名称和一次性 6 位配对码；没有摄像头时，粘贴地址并输入配对码。地址是一种能力凭证：只在配对时显示，保存在配对记录里，面板上不常驻显示，也不会写入日志。**重置密钥**会更换该地址并解除所有配对，此前配对的设备都需要重新配对。
- **卡片显示路径，而不是地址** —— 每台已配对设备显示 `直连 · 12 ms` 或 `中继 nyc · 48 ms`，由隧道自身测量；在线点表示该设备应答了带认证的 ping：有应答即说明设备可达，`204` 还证明配对仍然有效，`401` 也说明设备在线。
- **协议有版本** —— 协议 12。升级是破坏性的：同步前请先升级所有设备，升级后需要重新配对，因为旧的局域网传输配对无法沿用。无需手工合并，同步后也无需重启。

公共中继免费但有限速、无 SLA，在中国大陆可能距离较远；直连路径优先，也是常态。同步支持 Android、iOS 15+、macOS 13.0+、Windows x64 和 Linux x86_64/arm64（glibc 2.28+）；Windows 构建仅提供 x64（Windows on Arm 上构建会在原生库阶段失败，而不是得到一个残缺的应用），隧道每个架构约增加 6 MB 压缩体积（未压缩 14–17 MB）。设计记录见 [ADR-0022](docs/adr/0022-tailcat-sole-sync-transport.md)。

### 🔗 系统集成

- **手机端**：生成可在后台持续进行，并在完成时通知；iOS 支持实时活动，Android 支持实时通知和任务悬浮窗。可以从其他应用分享文本和文件到 Cuplivo，Android 上还能通过文本选择菜单直接发送选中的文字。
- **桌面端**：多栏布局、可自定义的快捷键（包括显示/隐藏 Cuplivo 的全局快捷键）、系统托盘、拖拽添加附件，并在重新启动后恢复窗口大小与位置。

## 📊 平台差异

大部分功能在各平台上一致，以下能力取决于操作系统：

| 能力 | Android | iOS | macOS / Windows / Linux |
| --- | --- | --- | --- |
| 工作区运行环境 | Linux 沙盒（PRoot） | Linux 沙盒（iSH） | 本机 Shell |
| Linux 发行版 | Ubuntu、Debian、Alpine 或导入的 rootfs | Alpine（内置） | — |
| 终端 | 应用内终端 | 应用内终端 | 系统终端 |
| 访问外部文件夹 | 最多挂载 10 个文件夹 | 最多挂载 10 个文件夹 | 链接任意本地文件夹 |
| STDIO 类型的 MCP | 在沙盒中运行 | 在沙盒中运行 | 本机运行 |
| 定时任务 | ✓ | — | ✓ |
| 后台生成 | 常驻通知、实时通知、任务悬浮窗 | 增强后台运行、实时活动 | Cuplivo 运行期间 |
| 平台专属设备工具 | 日历、定位、屏幕使用时间 | 日历、定位、天气、提醒事项、健康数据 | — |
| 全局快捷键与系统托盘 | — | — | ✓ |
| 同步（tailcat 隧道） | ✓ | ✓ | ✓（Windows 仅 x64） |

桌面端的工作区命令以当前用户的权限运行，没有沙盒隔离。对于存放重要文件的工作区，建议保持命令审批开启。

## 🔧 从源码构建

**环境要求**

- Flutter 3.47.6（Dart 3.13，与 CI 保持一致）
- 目标平台的工具链：Android SDK、Xcode，或安装了“使用 C++ 的桌面开发”工作负载的 Visual Studio
- 仅 Linux（Debian/Ubuntu 包名）：`clang cmake ninja-build pkg-config libgtk-3-dev libgstreamer1.0-dev libgstreamer-plugins-base1.0-dev libkeybinder-3.0-dev libayatana-appindicator3-dev`
- 仅 iOS：`brew install meson ninja llvm lld`。Xcode 构建时会自动编译 iSH 沙盒并准备 Alpine Linux 镜像。
- 仅 Android：需要 `python3`、`curl` 和 `tar`。Gradle 构建时会自动下载 PRoot 二进制文件。
- 同步：无需额外工具链。libtailcat 原生库由 Dart build hook 在首次构建时下载并校验 SHA-256。

```bash
git clone https://github.com/cuplivo/cuplivo.git
cd cuplivo
flutter pub get
flutter run
```

部分依赖以源码形式放在 [`dependencies/`](dependencies) 目录并通过路径引用，无需额外配置。项目结构与代码规范见 [AGENTS.md](AGENTS.md)。

## 🤝 参与贡献

欢迎提交 Issue 和 Pull Request。提交 PR 前，请先在本地运行与 CI 相同的检查：

```bash
dart format lib test
dart analyze --fatal-infos lib test
flutter test
```

- **问题反馈与功能建议**：请使用 [Issue 模板](https://github.com/cuplivo/cuplivo/issues/new/choose)。
- **界面改动**：遵循 [AGENTS.md](AGENTS.md) 中的 UI 规范，新页面需要分别提供手机端和桌面端布局。
- **本地化**：文案位于 [`lib/l10n`](lib/l10n)，以 `app_en.arb` 为模板。修改后运行 `flutter gen-l10n`，并一同提交生成的文件。
- **交流讨论**：欢迎加入 [Discord](https://discord.gg/Tb8DyvvV5T) 或 [QQ 群](https://qm.qq.com/q/9Rnnf7XyNO)。

## 🙏 致谢

- [Kelivo](https://github.com/Chevey339/kelivo)（作者 Chevey339）—— 本分支所基于的上游项目。

- [RikkaHub](https://github.com/re-ovo/rikkahub)：Kelivo 的界面设计深受其优美而实用的设计启发。
- [Minis](https://github.com/OpenMinis/OpenMinis)：iOS 端的 Linux 沙盒基于其 [iSH-ARM64](https://github.com/OpenMinis/ish-arm64) 移植构建，工作区的许多设计也参考了 Minis。
- [iSH](https://github.com/ish-app/ish)：iOS 沙盒所基于的上游 iOS Linux Shell 项目。
- [PRoot](https://github.com/termux/proot) 与 [Termux](https://termux.dev)：Android Linux 沙盒的基础。
- [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx)：提供离线语音识别。
- [tailcat](https://github.com/tailscale/tailcat) 与 [libtailcat](https://github.com/cuplivo/libtailcat)：同步背后的 WireGuard 隧道及其 Dart 绑定。
- Cuplivo 依赖的所有开源软件包，详见 [`pubspec.yaml`](pubspec.yaml)。

完整第三方声明见 [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md)（tailcat 与 libtailcat 的许可证及构建来源）；沙盒组件的声明见 [`ios/sandbox/NOTICE`](ios/sandbox/NOTICE) 和 [`android/app/src/main/jniLibs/NOTICE`](android/app/src/main/jniLibs/NOTICE)。

## ⭐ Star History

[![Star History Chart](https://api.star-history.com/svg?repos=cuplivo/cuplivo&type=Date)](https://star-history.com/#cuplivo/cuplivo&Date)

## ⚠️ 说明

Cuplivo 是 [Kelivo](https://github.com/Chevey339/kelivo) 的社区分支，自 4.0 起持续 rebase 到上游，当前基准为上游 `master` 的 `e0832d2b4`（2026-11-22，即上游 `v1.3.7`）。对外身份统一为 Cuplivo；属于协议、持久化数据或上游基础设施的名称（`kelivo://` 内容链接、`kelivo-file://` URI、`kelivo_*` MCP 工具名、`kelivo.db` 等）为兼容已导入的对话与已记录的工具调用而有意保留。社区入口：QQ 群 `1101061750`、[Discord](https://discord.gg/kaTf8CXG4)。

## 📄 许可证

Cuplivo 基于 [GNU Affero General Public License v3.0](LICENSE) 开源。
