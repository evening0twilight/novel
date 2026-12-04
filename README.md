# 书稿协作

Gemini Neon 在 Mac 版 Gemini 里执笔。这个本地应用把章节交给 GPT 审读或 DeepSeek 归档，再把各自的回信写回同一间书房。模型只收到本次交稿和明确引用的文件。GPT 工具调用启动独立的审稿任务，当前 Codex 对话记录不会随稿发送。

## 在 Gemini 里直接写

在 Mac 版 Gemini 的「任务」中选 Neon，连接本项目目录。首次使用先让 Neon 交一段虚构样稿，确认获得本地任务编号，并能取回同一编号的 GPT 意见，再交正式稿件。可以这样说：

> 用 novel 里的 chinese-novelist 接着写第三章。写完把草稿交给 GPT 看一处：姐姐是怎么知道船票在茶壶里的？取回意见后你来改，等我确认再归档。

`novel` 是本项目的本地 MCP。Gemini 读取项目写作规则，提交本章、审读问题及选定的前文，按编号取回 GPT 的意见。作者确认定稿后，Neon 可以把该版正文交给 DeepSeek 整理。稿件和回信落在同一书房，已提交的后台任务可在客户端关闭后继续。下次可按书名找回同一任务。

若 Gemini 的连接器日志显示 `Operation not permitted` 或启动失败，先核对当前任务连接的项目目录。出现「允许 Review Chapter」后，还应在书房看到这次交稿和对应回信。客户端尚未通过这项验证时，可按下文用文件夹交稿。

项目移动后，在 Gemini 的本地 MCP 设置中将 `novel` 的启动命令更新为新位置的 `app/mcp_server.py`。首次在另一台 Mac 安装，运行 `/usr/bin/python3 app/install_gemini_mcp.py`。其他支持 stdio MCP 的客户端也可把该可执行文件设为启动命令。书房默认在项目的 `协作书房`，也会读取桌面应用保存的书房路径，切换书房后需重新连接 MCP。可用 `--library` 显式指定书房。

### 项目写作 skill

当前内置两套项目级 skill（位于 `.dsh/skills/`，Gemini 可通过 `list_skills` / `read_skill` 按需读取，修改后立即生效）：

- **`story-planner`（前期立项与大纲策划）**：融合 `premise-workshop`、规格驱动创作法与中文递进立项方法，覆盖「原初火花 → What-if 发散 → 一句话压测与三层赌注 → 创作宪法与文风基准 → 角色试戏 → 远粗近细的分卷总纲 → 多模型会诊 → 落盘到 `资料/<书名>/`」。
- **`chinese-novelist`（正文写作与连载协作）**：正文规则在 `.dsh/skills/chinese-novelist/SKILL.md`，附上游的人物塑造、小传和对白资料及 MIT 许可证。[上游版本](https://github.com/PenglongHuang/chinese-novelist-skill/tree/3357582d95de9614aace7e16bc732e0ce822bb6a) · [Harness 的项目 skill 发现规则](https://github.com/deepseek-ai/deepseek-harness/blob/master/docs/subsystems/skills.md)

| 在 Gemini 里做什么 | MCP 工具 |
| --- | --- |
| 发现和读取写作规则、参考资料 | `list_skills`、`read_skill` |
| 带着具体问题送审（可按归档编号自动并入前文） | `review_chapter` |
| 确认定稿后整理人物与伏笔 | `archive_chapter` |
| 领取回信、查看失败原因、查询本书以前的交稿 | `get_result`、`list_chapters` |
| 按归档编号取定稿原文，核对上章落点、对白或伏笔 | `read_chapter` |
| 按人名、物件或关键词检索本书已归档定稿与档案回信 | `search_book` |
| 修复通道后按作者要求重试 | `retry_task` |

### 用文件夹交稿

1. 双击项目根目录里的 **书稿协作.app**，保持应用打开。首次启动会创建 **协作书房**。
2. 打开 Gemini Mac 客户端，在任务中连接这个书房，使用 Neon。可以直接说：“读《Gemini 交稿说明.md》，把第三章连同我的问题交给 GPT，重点看队长离队有没有铺垫。”
3. Neon 把文件保存到 `送审/书名/第003章.md`，应用自动送审。也可以在应用里点 **交稿**，选择已有的 Markdown 或 TXT 文件和书名。原文件会保留。
4. 状态变成 **已回信** 后，在 Gemini 里说“读第三章最新的审稿意见，再修改”。确认定稿后，让 Neon 把最终正文存入 `定稿归档/书名/`，DeepSeek 就会整理人物、知情范围和伏笔。

每条回信写入 `回信/审稿意见/` 或 `回信/人物与伏笔/` 下同名书目，附来源和输入版本。把需要的旧章存入 `资料/书名/`，在交稿文件中单独写一行 `参考文件：资料/书名/第001章.md` 即可随稿发送。支持多行引用 UTF-8 Markdown / TXT，单次材料上限 1 MB。草稿和提纲可留在收稿目录外。

## 模型连接

| 用途 | 默认通道 | 可选通道（均可在 `review_chapter` / `archive_chapter` 通过 `route` 按需指定） |
| --- | --- | --- |
| 正文与改稿 | Gemini Mac 应用使用现有 Google 订阅，经本地 MCP 交接 | 也支持在 Gemini 任务中连接书房文件夹交稿 |
| 审稿 / 大纲会诊 | `codex`（**GPT-6.2 Astra**，优先使用 ChatGPT Mac 自带 Codex CLI） | `openai`（OpenAI API）、`deepseek`（DeepSeek API）、`qwen`（通义千问 API）、`glm`（智谱 GLM API）、`custom`（自定义 OpenAI 兼容接口） |
| 定稿归档 | `harness`（**DeepSeek Harness** `dsh headless`） | `deepseek`、`qwen`、`glm`、`custom` |

在 **模型连接** 中可切换默认通道，也支持通过环境变量为扩展通道配置凭据与模型：

- **通义千问（`qwen`）**：`QWEN_API_KEY`（或 `DASHSCOPE_API_KEY`），可选 `QWEN_MODEL`（默认 `qwen-max`）、`QWEN_BASE_URL`
- **智谱 GLM（`glm`）**：`GLM_API_KEY`（或 `ZHIPUAI_API_KEY`），可选 `GLM_MODEL`（默认 `glm-4-plus`）、`GLM_BASE_URL`
- **自定义 OpenAI 兼容接口（`custom`）**：`CUSTOM_BASE_URL`、`CUSTOM_MODEL`，以及可选的 `CUSTOM_API_KEY`（本地接口可留空）

API Key 也可输入桌面应用密码框（仅当前进程内使用），或从启动环境继承 `OPENAI_API_KEY` 和 `DEEPSEEK_API_KEY`。Harness 官方通道报告缺少 Key 时，可在它自己的模型设置中保存，或在本应用中临时填写 DeepSeek Key。订阅入口失败不会自动切换成 API。

长期使用时，在 DeepSeek Harness 的「设置 → 模型 → DeepSeek API」输入 Key 并保存。书稿的 Harness 归档任务通过项目附带的配置启用其凭据读取功能，书稿协作窗口关闭后也能使用。窗口中临时填写的 Key 随窗口后台进程退出而失效。

修改通道只影响新交稿，以及你主动重试的失败稿件。版本相同的输入会去重；重新保存修改后的正文或带引用的请求会产生新的回信。应用重启会继续等待中的稿件。运行中被打断的请求会标记清楚，由作者决定是否再次发送。界面显示最近 300 条任务，旧回信也保存在书房里。

## 构建

在装有 Xcode 命令行工具、Python 3.9 或更新版本的 macOS 14+ 上运行 `app/build.sh`。生成的应用位于项目根目录。应用使用 SwiftUI 和 Python 标准库。可在“模型连接”中更换书房。

[Codex 非交互调用](https://developers.openai.com/codex/noninteractive/) · [DeepSeek Harness headless](https://github.com/deepseek-ai/deepseek-harness/blob/master/packages/bundle/headless/README.md) · [Gemini Mac 文件夹任务](https://support.google.com/gemini/answer/17208717)
