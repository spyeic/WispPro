# Wisp 原生版

Wisp 是一套供个人在局域网使用的图片解题工具。在 iPhone 上拍下几页题目或从相册选图，按顺序一次提交后就可以锁屏。Mac 上的服务通过本机 Codex CLI 解题。完成后，在 Apple Watch 上打开 Wisp，就能查看答案、步骤、公式、代码和配图。原生版与 Telegram 版 Wisp Bot 独立运行。

## 仓库结构

| 路径 | 内容 |
| --- | --- |
| [`server/`](server/README.md) | 在 Mac 上运行的 Python HTTP 服务，负责接收任务、调用模型、渲染和保存答案 |
| [`apple/`](apple/README.md) | 原生 iOS 和 watchOS App、共用代码、Xcode 工程和测试 |
| [`shared/contract.md`](shared/contract.md) | 三端共用的 HTTP 接口与答案格式 |
| [`shared/fixtures/`](shared/fixtures/) | 假模式生成的样例答案与 PNG 资源，用于测试和演示 |
| [`docs/requirements.md`](docs/requirements.md) | 项目需求与验收场景 |

## 答案如何到达手表

- **主路径是手表直接向 Mac 拉取。** 打开手表 App 或刷新列表时，手表会通过可用的网络连接请求 Mac，不需要 iPhone 上的 Wisp 继续运行。网络可能经附近的 iPhone 转发，也可能走手表自己的 Wi-Fi。手表把答案和全部资源存到本地后才向 Mac 确认收到，因此“Mac 已完成”和“手表已收到”是两个状态。已同步的答案可以离线阅读。
- **iPhone 后台转发是尽力而为。** iPhone 点发送后在 App 运行期间直接用普通 URLSession 上传，只在网络出问题或后台时间用完时才交给后台 URLSession；上传成功后发起单次最长 600 秒的后台等待请求，App 在前台时另用普通连接长轮询状态。若系统在后台唤醒 App，它会保存答案、用 WatchConnectivity 转发给手表，并在授权时为每份答案发一条本地通知。后台唤醒和转发的时机由系统决定。
- **Mac 预渲染公式和坐标图。** watchOS 没有可供 App 使用的 WebView，Mac 将公式生成 PNG 并附带纯文本后备。iPhone 和手表渲染同一份答案，图片随答案缓存。

| `INFERENCE_MODE` | 运行方式 |
| --- | --- |
| `codex_chatgpt`（默认） | Mac 上的 Codex CLI 使用已登录的 ChatGPT 账户。**模型推理在云端，题目文字和图片会发送给 OpenAI 的模型服务。** |
| `local_model` | Codex CLI 通过本机 Ollama 或 LM Studio 运行视觉模型。题目留在局域网内，配置不兼容时会报错。 |
| `fake` | 返回固定样例，仍走任务提交、渲染、存储和同步流程。无需模型账户。 |

## 从克隆到运行

### 1. 准备环境

- Mac 上准备 Python 3.11 或更新版本，以及 Xcode 26.0 或更新版本。客户端最低支持 iOS 26.0 和 watchOS 26.0，使用 Swift 5 语言模式。较新的真机系统可能需要更新 Xcode 和 macOS。
- 两种真实推理模式都需要 Codex CLI。默认模式需要 ChatGPT 登录，本地模式还需要 Ollama 或 LM Studio 及支持多图的视觉模型。假模式和演示模式可以跳过这些模型准备。
- 真机安装需要在 Xcode 中登录 Apple 账户，并准备已配对的 iPhone 和 Apple Watch。只想先看效果，可以直接用模拟器试[演示和假模式](#5-无需模型账户的两种试用方式)。

### 2. 安装并启动 Mac 服务

从仓库根目录执行。若安装的是其他受支持的 Python 版本，把 `python3.11` 换成对应命令。

```bash
cd server
python3.11 -m venv .venv
.venv/bin/python -m pip install -r requirements.txt
.venv/bin/python -m wisp_server gen-key --write
```

最后一条命令打印随机配对密钥，并写入被 Git 忽略的 `server/.env`。保留密钥，稍后在 iPhone 上填写。若文件已有配对密钥，继续使用原来的密钥即可。

在 `server/` 中选择一种模式启动服务。

- **默认云端模式。** 先运行 `codex login` 登录，再用 `codex login status` 确认。运行 `INFERENCE_MODE=codex_chatgpt .venv/bin/python -m wisp_server serve`。初次配置也可以直接运行 `.venv/bin/python -m wisp_server serve`，使用默认模式。
- **本地模型。** 先启动本机的 Ollama 或 LM Studio，并安装视觉模型。把 `server/.env` 中的 `INFERENCE_MODE` 改为 `local_model`，将 `LOCAL_PROVIDER` 设为 `ollama` 或 `lmstudio`，将 `LOCAL_MODEL` 设为实际安装的模型名。用 `.venv/bin/python -m wisp_server check --probe` 检查单图和多图能力，再运行 `.venv/bin/python -m wisp_server serve`。具体配置见 [Mac 服务说明](server/README.md#本地模型local_model-模式)。
- **假模式。** 运行 `INFERENCE_MODE=fake .venv/bin/python -m wisp_server serve`。

服务默认使用端口 `8787`。记下启动日志中 Mac 在私人局域网上的地址。模式切换前用 `Ctrl+C` 停止当前服务。环境变量会覆盖 `server/.env` 中的同名配置。

### 3. 构建并安装 iPhone 和 Apple Watch App

1. 从仓库根目录运行 `open apple/Wisp.xcodeproj`。仓库已包含生成好的工程和共享 scheme，可以直接打开。
2. 在 [`apple/Config/Signing.xcconfig`](apple/Config/Signing.xcconfig) 中填入自己的 `DEVELOPMENT_TEAM`。工程使用自动签名。如果默认 Bundle ID 已被占用，修改同一文件中的 `WISP_BUNDLE_PREFIX`，两端的 Bundle ID 会一起更新。
3. 将 iPhone 连接 Mac，在 iPhone 和已配对的 Apple Watch 上开启开发者模式。在 Xcode 选 `Wisp` scheme，以 iPhone 为目标运行。该 scheme 会构建并内嵌手表 App。如果手表上没出现 Wisp，可在 iPhone 的 Watch App 中从“可用 App”安装，也可以用 `WispWatch` scheme 直接在手表上运行。

签名、设备设置和模拟器构建命令见 [Apple 客户端说明](apple/README.md)。

### 4. 在 iPhone 上配对 Mac

1. 让 iPhone 和 Mac 接入同一个可互访的私人局域网。首次连接时允许 Wisp 访问本地网络。
2. 在 iPhone 上打开 Wisp，点右上角齿轮，填入启动日志显示的 Mac 地址和生成的配对密钥，点 **Save and Test Connection**。设置页会显示当前推理模式及隐私提示。
3. iPhone 会通过 WatchConnectivity 将地址和密钥传给手表。提交一道题后打开手表上的 Wisp，必要时刷新列表。手表需要能连到 Mac，配对信息会保存在两端各自的 Keychain 中。

### 5. 无需模型账户的两种试用方式

- **演示模式只看阅读效果。** 在 Xcode 选 `WispWatch` scheme 和 Apple Watch 模拟器，在 Product → Scheme → Edit Scheme → Run → Arguments 中启用启动参数 `-WispDemo YES`，然后运行。App 直接加载内置样例，无需 Mac 服务或配对。iPhone 的 `Wisp` scheme 也支持该参数。
- **假模式体验提交和同步。** 按第 2 步生成密钥并以 `INFERENCE_MODE=fake` 启动服务。用 `Wisp` scheme 运行 iPhone 模拟器，并保持演示参数关闭。设置中可填写 `http://127.0.0.1:8787` 和配对密钥提交样例题图。用配对的手表模拟器联调时，填写启动日志中的 Mac 局域网地址，供手表直接拉取。假模式返回预设答案，可以用 [`apple/SamplePhotos/`](apple/SamplePhotos/) 中的样例题图。

### 6. 运行测试

先从仓库根目录执行服务端测试和假模式冒烟测试。

```bash
cd server
.venv/bin/python -m pip install -r requirements-dev.txt
.venv/bin/python -m pytest -q
./scripts/smoke_fake.sh
```

回到仓库根目录，运行 App 单元测试。以下命令以已安装 iOS 27.2 运行时的 iPhone 17 模拟器为目标。使用其他运行时时，按本机安装的模拟器调整 `-destination`。

```bash
cd apple
xcodebuild -project Wisp.xcodeproj -scheme Wisp \
  -destination 'platform=iOS Simulator,name=iPhone 17,OS=27.2' \
  -derivedDataPath build/DerivedData test
```

端到端 UI 测试使用 `WispE2E` scheme，需要先启动假模式服务并导入样例照片。见 [Apple 客户端测试说明](apple/README.md#运行测试)。

## 验证状态（2026-11-19）

| 范围 | 已有记录 |
| --- | --- |
| 自动化测试和构建 | 服务端 132 个测试通过，App 33 个单元测试通过，两个 App 均可无签名构建。 |
| 模拟器（iOS 17.5 / watchOS 10.5，假模式） | 三张图调整顺序后单次提交，Mac 只建一个任务且图片顺序正确。验证了状态变化、纯文字追问、重启恢复、手表经 WatchConnectivity 获取配对并直接向 Mac 拉取和确认收到，以及停服务后两端离线阅读。检查了 41 mm 和 49 mm 手表上的公式（分式、上下标、根号、矩阵和长公式）、代码及配图。 |
| 真实模型（Codex CLI 0.170.0，ChatGPT 登录） | 三次调用成功。一次提交三张图得到正确答案，随后进行了纯文字追问 “Explain step 2.” 和生成坐标图的中文追问。 |
| 真实本地模型 | Ollama 和 LM Studio 尚未实测。探测及报错逻辑已用假 provider 和桩程序测试。 |

**2026-11-20 迁移复核。** 使用 Xcode 27.2（Swift 6.4.2 编译器，Swift 5 语言模式），在 iOS 27.2 的 iPhone 17 模拟器上重新运行了 `Wisp` 的 `clean build` 和 `test`，33 个单元测试全部通过。`WispE2E` 的 `build-for-testing` 成功，导入三张样例照片并连接假模式服务后运行 `test`，4 个 UI 测试全部通过，停服后单独重跑离线缓存用例也通过。`WispWatch` 在通用 watchOS 模拟器目标上通过了 `clean build`。迁移复核时本机还没有 watchOS 模拟器运行时，所以这一轮只编译了手表 App。当天稍后装上了 watchOS 27.2 运行时，手表 App 的运行检查见下一段。

**2026-11-20 Liquid Glass 复核。** 两个 App 改用 Liquid Glass 后，`Wisp` 和 `WispWatch` 再次通过 `clean build`，项目的 Swift 源码没有警告。33 个单元测试全部通过，连接假模式服务后 4 个 UI 测试也全部通过。在 iPhone 17 模拟器上以演示模式检查了会话列表、会话页、完整答案、公式和代码放大页、新建题目和设置页，浅色和深色下都看过。会话列表、会话页和新建题目另外在开启“增强对比度”和“降低透明度”时，以及最大辅助功能字号（AX5）下检查过。手表 App 在 watchOS 27.2 模拟器的 Apple Watch SE 3（40 mm）和 Apple Watch Ultra 4（49 mm）上以演示模式运行，检查了答案列表、答案首屏、长公式、代码、配图、放大视图、多题跳转列表和失败任务。手表部分只是模拟器里的演示模式，没有配对，没有与 Mac 同步，也没有在真机上运行。

**真机待验证**包括 iPhone 锁屏后手表经 iPhone 转发联网或通过自身 Wi-Fi 访问 Mac、iOS 后台唤醒与单次通知转到手表、解题超过 10 分钟或遇到低电量模式和强制退出 App 时的手表刷新，以及本地网络权限、明文 HTTP、签名与安装。逐项步骤见 [真机验证清单](apple/README.md#已验证与待验证)。

## 已知限制

- 服务仅供私人局域网使用，采用明文 HTTP 和配对密钥鉴权。不要把端口暴露到公网。离开可访问 Mac 的网络后，手表只能阅读已缓存的答案。
- 锁屏提醒使用 iPhone 的本地通知，送达时机依赖 iOS 后台调度。错过提醒时，在网络可达的情况下打开手表 App 刷新。
- 服务重启时，正在解题的任务会标为失败，可以手动重试。排队中的任务会继续执行。
- 未设置 `CODEX_MODEL` 时，Codex CLI 不报告实际模型名，答案中显示 `codex-default`。
