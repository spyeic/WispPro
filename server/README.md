# Wisp Mac 服务

Wisp 的 Mac 端：一个轻量的 Python HTTP 服务。iPhone 把一次提交的所有图片和文字作为**一个任务**发来，服务在 Mac 上非交互地运行一次本机 Codex CLI（`codex exec`），把模型的结构化结果转成 iPhone、Apple Watch 共用的答案结构（`shared/contract.md` 中的 Answer），并把公式和坐标图预渲染成 PNG。iPhone 和手表都不保存任何模型账户凭据。

- Python 3.11+，aiohttp（异步 HTTP、长轮询）、Pillow（图片校验）、matplotlib（公式与坐标图渲染，不需要 TeX）、pydantic（模型输出校验）。
- 数据（SQLite、答案、公式/配图 PNG、短期保留的原图）在 `server/data/`，已被 Git 忽略。
- 接口和数据结构以 `shared/contract.md` 为准；`shared/fixtures/` 是本服务假模式真实输出的样例。

## 三种运行方式

| `INFERENCE_MODE` | 推理在哪里 | 题目和图片是否离开局域网 |
| --- | --- | --- |
| `codex_chatgpt`（默认） | Mac 上已用 ChatGPT 账户登录的 Codex CLI，**模型推理在云端** | **会**。题目文字和图片会发送给 OpenAI 的模型服务。App 设置页通过 `/v1/status` 的 `data_leaves_lan: true` 显示这一点 |
| `local_model` | Codex CLI 的本地 provider（`--oss`）连接本机 Ollama 或 LM Studio 的视觉模型 | 不会。永远带 `--oss`，配置不兼容时明确报错，**不会静默丢图，也不会切回云端** |
| `fake` | 不调用任何模型，返回固定样例（走真实的校验、公式渲染、绘图和存储流程） | 不会 |

## 安装

```bash
cd server
python3.11 --version            # 需要 3.11 或以上；macOS 自带的 python3 可能较旧
python3.11 -m venv .venv
.venv/bin/python -m pip install -r requirements.txt
```

依赖版本在 `requirements.txt` 中固定，以保证公式/配图 PNG（以及资源 ID）在不同机器上一致。整个虚拟环境约 150 MB，不需要 MacTeX。

## 生成配对密钥

```bash
cd server
.venv/bin/python -m wisp_server gen-key --write
```

该命令从 `.env.example` 创建 `server/.env`（权限 600），写入随机的 `PAIRING_KEY`，并打印出来。把它填进 iPhone App 的设置，App 会存入 Keychain。没有密钥（或短于 24 个字符）时服务拒绝启动。只想看一个新密钥而不写文件：`.venv/bin/python -m wisp_server gen-key`。已有密钥时需要 `--force` 才会替换。

密钥只放在本地 `.env`，不要提交到 Git、截图或发到聊天里。泄露后重新生成并在 iPhone 上更新。

## 启动

在 `server/` 目录中运行：

```bash
# 默认：codex_chatgpt（先确认 `codex login status` 显示已登录）
.venv/bin/python -m wisp_server serve

# 假模式：不需要任何模型账户，适合开发 App 和模拟器测试
INFERENCE_MODE=fake .venv/bin/python -m wisp_server serve

# 本地模型（见下文“本地模型”）
INFERENCE_MODE=local_model LOCAL_PROVIDER=ollama LOCAL_MODEL=qwen2.5vl:7b .venv/bin/python -m wisp_server serve
```

默认监听 `0.0.0.0:8787`。启动日志会列出可用的局域网地址，例如 `reachable on the LAN at http://192.168.1.20:8787`。临时改端口或只监听本机：`serve --port 8788 --host 127.0.0.1`。按 `Ctrl+C` 停止。

**模拟器开发（不需要 `.env`）：**

```bash
cd server
WISP_TEST_KEY="$(.venv/bin/python -m wisp_server gen-key)"
printf '本次模拟器配对密钥：%s\n' "$WISP_TEST_KEY"
PAIRING_KEY="$WISP_TEST_KEY" INFERENCE_MODE=fake .venv/bin/python -m wisp_server serve
```

iOS 模拟器可直接访问 `http://127.0.0.1:8787`，在 App 里填入同一个密钥。假模式选项：

- `FAKE_DELAY_SECONDS=2`：每个任务的“解题”时间；单个任务可在文字里写 `[fake:delay=8]`。
- 多小题样例：在文字里写 `[fake:multipart]`，回答换成两道大题、每题 (a)(b) 两个小题的样例（题号为 `1(a)`、`1(b)`、`2(a)`、`2(b)`），fixtures 里的 `sample_task_multipart.json` 就是它。
- 失败样例：`FAKE_FAILURE=cli_not_logged_in` 让所有任务失败；或者只让某个任务失败，在文字里写 `[fake:cli_timeout]`、`[fake:usage_limit]`、`[fake:cli_not_logged_in]`、`[fake:model_multi_image_unsupported]`、`[fake:invalid_output]`（返回坏 JSON，走真实的校验失败路径）等任一任务错误码。
- 同一会话中的追问（如 “Explain step 2.”）返回另一份更短的回复，中文追问返回中文回复，用于观察会话增长。
- 原图过期：`IMAGE_RETENTION_SECONDS=60 CLEANUP_INTERVAL_SECONDS=5`，一分钟后对带图会话发纯文字追问且无可用上下文时得到 `attachments_expired`。

检查配置和 CLI 状态（不会调用模型）：

```bash
.venv/bin/python -m wisp_server check
```

## 让 iPhone 连上 Mac

1. iPhone 和 Mac 连同一个 Wi-Fi（私人局域网；公共 Wi-Fi 常有客户端隔离，无法互访）。
2. 查 Mac 的局域网地址：看服务启动日志，或者运行 `ipconfig getifaddr en0`（Wi-Fi 通常是 `en0`），也可以在“系统设置 → Wi-Fi → 详细信息”中查看。建议在路由器里给 Mac 固定 IP。
3. 在 iPhone App 中填 `http://<Mac 地址>:8787` 和配对密钥。
4. 首次以 `0.0.0.0` 启动时，macOS 防火墙可能弹出“是否允许 Python 接受传入网络连接”。点“允许”。若点了拒绝，到“系统设置 → 网络 → 防火墙 → 选项”中把对应的 Python（`server/.venv/bin/python` 指向的解释器）改为允许。
5. 在 iPhone 浏览器打开 `http://<Mac 地址>:8787/v1/health`，看到 `{"ok": true, ...}` 即网络可达。

服务只用于私人局域网，使用明文 HTTP，靠配对密钥鉴权（常量时间比较）。不要把端口暴露到公网或做端口转发。

## Codex CLI（codex_chatgpt 模式）

```bash
codex --version          # 本项目在 codex-cli 0.170.0 上验证
codex login              # 用 ChatGPT 账户登录
codex login status       # 应显示 Logged in using ChatGPT
```

服务对每个任务只启动一个进程，参数用数组传入，题目文字走 stdin，图片按顺序作为附件：

```text
codex exec --skip-git-repo-check --ephemeral --sandbox read-only --cd <空目录>
           --color never --json --output-schema <schema.json> --output-last-message <last.json>
           --ignore-user-config -c approval_policy="never" -c web_search="disabled"
           [-m CODEX_MODEL] [-c model_reasoning_effort="high"]
           -i image-01.jpg image-02.png image-03.png        # 最后一个参数组；提示词从 stdin 读入
```

- 每个任务有独立临时目录，结束后删除。Codex 在只读沙箱、空工作目录中运行。
- 答案只取 `--output-last-message` 中符合 `--output-schema` 的结构化最终消息，不解析进度日志。
- `--ignore-user-config`：不加载 `~/.codex/config.toml`（插件、MCP、profile 不影响解题），登录凭据仍从 `~/.codex` 读取。设 `CODEX_USE_USER_CONFIG=true` 可改为使用你的配置（包括其中的默认模型）。
- `CODEX_MODEL` 留空时使用 Codex 自身的默认模型；`CODEX_REASONING_EFFORT` 默认 `high`（正确率优先）。
- 错误码：找不到 CLI → `cli_not_found`；未登录 → `cli_not_logged_in`；超时（整个进程组被终止）→ `cli_timeout`；非零退出 → `cli_failed`；额度用尽 → `usage_limit`；输出不合格 → `invalid_model_output`。

## 本地模型（local_model 模式）

要求题目不出局域网时使用。本机需要先安装 Ollama 或 LM Studio 和一个**支持图片输入**的模型：

```bash
# Ollama 示例
brew install ollama          # 或从 ollama.com 安装 App
ollama serve                 # App 方式会自动在后台运行
ollama pull qwen2.5vl:7b     # 另开终端，任选一个视觉模型
```

在 `server/.env` 中设置：

```dotenv
INFERENCE_MODE=local_model
LOCAL_PROVIDER=ollama        # 或 lmstudio（LM Studio 需开启本地服务器，默认端口 1234）
LOCAL_MODEL=qwen2.5vl:7b
```

启动时和每个任务前，服务会检查：

1. provider 是否可达、模型是否已安装（Ollama `/api/tags`、`/api/show`；LM Studio `/api/v0/models`）；
2. provider 报告的能力是否包含图片（Ollama `vision`，LM Studio `vlm`）；
3. **真实探测**：通过同一条 `codex exec --oss` 路径，先发一张写着随机四位数的图片，再发两张写着不同四位数的图片，模型必须把两个数都读出来，才接受多图任务。

不满足时任务明确失败：`model_no_image_support`（不能读图）或 `model_multi_image_unsupported`（不能同时读多张图）。服务不会丢弃图片，也不会回退到云端。手动运行探测：

```bash
.venv/bin/python -m wisp_server check --probe
```

本地模型的效果和速度取决于模型大小与 Mac 内存；复杂题目准确率可能明显低于云端模型。可适当调大 `TASK_TIMEOUT_SECONDS`。

## 会话与追问

同一 `conversation_id` 中的新任务会带上有限的上下文：最近的已完成轮次（问题文字 + 上一轮答案的纯文本形式）以及这些轮次仍在保留期内的原图（重新作为附件，按时间顺序排在本次图片之前）。上限都可配置：`CONTEXT_MAX_TURNS`、`CONTEXT_MAX_CHARS`、`CONTEXT_MAX_AGE_SECONDS`、`CONTEXT_MAX_IMAGES`、`CONTEXT_MAX_IMAGE_BYTES`、`IMAGE_RETENTION_SECONDS`。因此 “Explain step 2.” 无需重传图片。原图过期且上下文不足时（或模型判断必须看原图时），任务以 `attachments_expired` 失败，App 提示重新上传。

语言规则沿用旧 Bot：默认英文；中文追问用中文；本次明确指定的语言优先。

## 可靠性与隐私

- `client_task_id` 幂等：重复提交（包括两个同时到达的相同请求）只创建一个任务、只启动一个进程，第二个请求得到 `200` 和已有任务。
- 结果持久化在 SQLite 与文件中，重启后仍可取回。**重启策略**：重启时处于 `running` 的任务标为 `failed`（`internal_error`，`retryable: true`），不会自动重跑，因为被中断的模型调用可能已经消耗额度；仍在 `queued` 的任务从未开始，会按原顺序重新排队。
- `seq` 与 `/v1/feed` 游标：每次状态变化（创建、开始、完成、失败、送达确认）分配新的全局递增 `seq`。`wait` 参数实现长轮询（异步，不占线程）。
- `POST /v1/tasks/{id}/ack` 区分“Mac 已完成”和“手表/手机已收到”。
- 限制：图片数、单张字节数、像素数（Pillow 解码校验，防解压炸弹）、文字长度、排队长度、并发数。图片在交给 CLI 之前会去除 EXIF 等元数据并按 EXIF 方向转正。
- 保留期：原图 `IMAGE_RETENTION_SECONDS`（默认 1 天）；任务与答案 `TASK_RETENTION_DAYS`（默认 30 天）且最多 `MAX_STORED_TASKS` 个；资源随引用它的任务删除。清理每 `CLEANUP_INTERVAL_SECONDS` 运行一次。
- 日志只记录任务 ID、状态、耗时和错误类型；不记录题目、答案、用户文件名或密钥。HTTP 访问日志已关闭。
- 清空历史：iPhone 设置页的 “Clear History” 调用 `POST /v1/history/clear`，在一个事务里删除所有会话、任务、原图和答案资源（数据库行和文件）。有任务在 `queued` 或 `running` 时返回 `409 history_busy`，不会中断正在进行的模型调用。`seq` 继续递增，清空本身占一个 `seq`，记为 `history_mark`，并出现在 `/v1/feed` 和 `/v1/status` 里；使用同一配对密钥的其他设备下次同步看到更大的 `history_mark` 时清掉本地副本。不可撤销。

## 持续运行

```bash
cd server
caffeinate -i .venv/bin/python -m wisp_server serve
```

`caffeinate -i` 防止 Mac 空闲睡眠（合盖、断电、断网仍会中断）。关闭终端后继续运行：

```bash
nohup caffeinate -i .venv/bin/python -m wisp_server serve > wisp.log 2>&1 &
echo $!          # 记下 PID，停止时 kill <PID>
```

需要开机自启时，可以自行创建 LaunchAgent（本项目不会自动安装任何常驻项）。在用户的 LaunchAgents 目录下保存以下内容为 `local.wisp.server.plist`。将每处 `WISP_SERVER_DIRECTORY` 换成你克隆的 `server/` 目录的绝对路径。

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>local.wisp.server</string>
  <key>WorkingDirectory</key><string>WISP_SERVER_DIRECTORY</string>
  <key>ProgramArguments</key><array>
    <string>WISP_SERVER_DIRECTORY/.venv/bin/python</string>
    <string>-m</string><string>wisp_server</string><string>serve</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardErrorPath</key><string>WISP_SERVER_DIRECTORY/wisp.log</string>
</dict></plist>
```

使用 Codex 时，把 `command -v codex` 查到的可执行文件绝对路径填到本地 `.env` 的 `CODEX_PATH`，让 LaunchAgent 能找到它。用 `launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/local.wisp.server.plist` 加载，用 `launchctl bootout gui/$(id -u)/local.wisp.server` 卸载。

## 自动化测试

```bash
cd server
.venv/bin/python -m pip install -r requirements-dev.txt
.venv/bin/python -m pytest -q
```

测试不需要任何模型账户，也不会调用真实模型：Codex 由一个记录 argv 和 stdin 的桩程序代替，本地模型 provider 由假 HTTP 服务代替。覆盖：三张图只启动一个进程且按顺序传入（场景 A）、重复与并发重复提交、鉴权、各项限制、每个任务错误码、追问上下文组装、feed 游标、ack、重启恢复、公式与坐标图渲染、fixtures 结构与一致性。

修改样例或渲染代码后重新生成 fixtures（测试会在 fixtures 与服务输出不一致时失败）：

```bash
.venv/bin/python -m wisp_server regen-fixtures
```

端到端冒烟测试（启动真实服务进程的假模式，用 curl 走一遍提交、重复提交、长轮询、feed、下载资源、追问、ack，结束后停止服务）：

```bash
./scripts/smoke_fake.sh
```

真实模型检查（**会消耗 ChatGPT 额度**，只在需要时手动运行）：用自制的三张图（题干、坐标图、选项）走完整流程，并可在同一会话追问。

```bash
WISP_CHECK_DIR="$(mktemp -d -t wisp-real)"
.venv/bin/python scripts/real_codex_check.py --out "$WISP_CHECK_DIR"
.venv/bin/python scripts/real_codex_check.py --out "$WISP_CHECK_DIR" --followup "Explain step 2."
```

### 验证记录（codex-cli 0.170.0，ChatGPT 登录）

| 调用 | 结果 |
| --- | --- |
| 三张图一次提交（题干 / 供需坐标图 / 选项） | 一个 `codex exec` 进程，三张图按顺序作为 `-i` 附件，12.6 s 完成；正确答案 A（Q = 40，P = 12），需结合三张图；结构化输出通过校验并渲染为 Answer |
| 同一会话纯文字追问 “Explain step 2.” | 自动重新附上前一轮的三张原图和上一轮答案文本，8.8 s 完成，正确解释第 2 步 |
| 同一会话中文追问并要求画图 | 返回中文（`language: zh`），模型给出坐标图数据，服务端绘制成 figure，19.1 s 完成 |

`CODEX_MODEL` 留空时，Codex 不在输出中报告实际模型名，`/v1/status` 与 Answer 的 `model` 显示 `codex-default`；需要明确模型名时请设置 `CODEX_MODEL`。

本地模型模式（Ollama / LM Studio）的探测与报错逻辑已用假 provider 和桩程序测试；**真实本地模型尚未验证**（本机未安装 Ollama / LM Studio）。

## 配置参考

所有设置及说明见 `.env.example`。

## 文件结构

```text
server/
  wisp_server/
    __main__.py        # 命令：serve / gen-key / check / regen-fixtures
    app.py             # HTTP 接口（contract v1）、鉴权、请求限制
    tasks.py           # 任务生命周期、队列、上下文组装、长轮询、ack、重启恢复、清理
    store.py           # SQLite
    images.py          # 图片解码校验、去元数据、方向转正
    prompt.py          # 提示词（语言规则、答题格式）
    model_schema.py    # 给模型的严格 JSON Schema 与输出校验
    answer_builder.py  # 模型输出 → Answer，公式/配图渲染
    mathrender.py      # LaTeX → 模板 PNG（mathtext + 自绘矩阵/分段函数）
    latex_plain.py     # LaTeX → 纯文本后备
    plotrender.py      # 坐标图（只接受数据，不执行代码）
    runners/           # codex（CLI）、local（--oss + 探测）、fake
    fake_samples.py    # 假模式样例
    fixtures.py        # 生成 shared/fixtures
  tests/
  requirements.txt  requirements-dev.txt  .env.example
```
