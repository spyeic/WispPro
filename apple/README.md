# Wisp：iPhone 与 Apple Watch 客户端

本目录是 Wisp 的原生客户端：一个 Xcode 工程，包含 iOS App、独立 SwiftUI 的 watchOS App（iOS App 的配套 App）、两端共用的代码，以及单元测试和 UI 测试。
Mac 服务在 `../server/`，两端共同遵守的接口与答案结构在 `../shared/contract.md`。

首要验收场景：在 iPhone 上提交后锁屏、把手机收起来，然后在 Apple Watch 上读完整份答案。

## 目录

```
apple/
  project.yml              XcodeGen 配置（可选；仓库包含生成好的工程）
  Wisp.xcodeproj           工程与共享 scheme：Wisp、WispWatch、WispE2E
  Config/Signing.xcconfig  唯一需要改的签名配置（Team ID、Bundle ID 前缀）
  Shared/Core              两端共用：契约模型、API 客户端、任务存储、同步、缓存淘汰、提交记录、图片转换
  Shared/UI                两端共用的答案渲染器（公式、代码、配图、放大视图）
  iOS/                     iPhone App：拍照/选图、会话、直接上传（后台会话兜底）与等待、通知、转发到手表、设置
  Watch/                   手表 App：最近答案、答案详情、直接从 Mac 拉取、接收 iPhone 推送
  Fixtures/                shared/fixtures 的副本（测试与演示模式使用）
  SamplePhotos/            自制的三张样例题图（题干、坐标图、选项），用于模拟器
  Tests/                   单元测试（在 iOS 模拟器上运行）
  UITests/                 端到端 UI 测试（需要先启动假模式的 Mac 服务）
```

需要 Xcode 26.0 或更新版本。最低支持 iOS 26.0 和 watchOS 26.0，使用 Swift 5 语言模式（`SWIFT_VERSION = 5.0`）。

## 打开与构建

直接打开 `Wisp.xcodeproj` 即可，不需要安装 XcodeGen。修改了 `project.yml` 或增删了源文件时再运行 `xcodegen generate`，本次迁移用 XcodeGen 2.48.0 核对过生成结果。

以下命令使用 iOS 27.2 的 iPhone 17 模拟器和通用 watchOS 模拟器目标。使用其他 iOS 运行时时，按本机安装的模拟器调整 `-destination`。如果 `xcode-select` 指向命令行工具，可以先运行 `export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`。

```bash
cd apple
xcodebuild -project Wisp.xcodeproj -scheme Wisp -destination 'platform=iOS Simulator,name=iPhone 17,OS=27.2' -derivedDataPath build/DerivedData build
xcodebuild -project Wisp.xcodeproj -scheme WispWatch -destination 'generic/platform=watchOS Simulator' -derivedDataPath build/DerivedData build
```

`Wisp` scheme 会同时构建并内嵌手表 App。`build/` 已被 Git 忽略。

> 在模拟器里**运行**时不要加 `CODE_SIGNING_ALLOWED=NO`。完全不签名的 App 没有钥匙串权限，配对密钥存不进 Keychain（设置页会提示“Keychain refused the key”，密钥只在本次运行有效）。Xcode 默认的模拟器“本地签名”（ad-hoc，`-`）不需要开发者账号，就足够了。

## 设置签名（真机需要）

在 Xcode 的 Settings → Accounts 登录 Apple 账户。已有 Team ID 时，在 `Config/Signing.xcconfig` 填写：

```xcconfig
DEVELOPMENT_TEAM = <你的 Team ID>
WISP_BUNDLE_PREFIX = dev.wisp
```

Apple Developer Program 会员可以在开发者账户的 Membership details 查到 Team ID。如果使用免费的 Personal Team，也可以在 Xcode 的 Signing & Capabilities 为 `Wisp` 和 `WispWatch` 两个 target 选择同一团队。个人签名设置只留在本机。见 [Apple 的 Team ID 说明](https://developer.apple.com/help/glossary/team-id) 和 [Xcode 真机签名说明](https://developer.apple.com/documentation/xcode/building-and-running-an-app)。

如果 `dev.wisp.Wisp` 已被占用，在 `Signing.xcconfig` 改用自己的 Bundle ID 前缀。iOS App 的 Bundle ID 是 `<前缀>.Wisp`，手表 App 自动为 `<前缀>.Wisp.watchkitapp`，配套关系（`WKCompanionAppBundleIdentifier`）也会随之变化。Personal Team 的描述文件有效期为 7 天，到期需重新构建并安装。见 [Apple 的开发者账户说明](https://developer.apple.com/help/account/basics/about-your-developer-account/)。

## 安装到 iPhone 和 Apple Watch

1. iPhone 用数据线连接 Mac（或同一网络下已配对的无线调试），在 iPhone 上打开“开发者模式”（设置 → 隐私与安全性 → 开发者模式）。手表也要打开开发者模式（手表的 设置 → 隐私与安全性 → 开发者模式），并且已与这台 iPhone 配对。
2. 在 Xcode 选择 `Wisp` scheme 和你的 iPhone，运行。Xcode 会把手表 App 一起安装；如果手表上没有出现，打开 iPhone 的“Watch” App → 我的手表 → 在“可用 App”中安装 Wisp。也可以选择 `WispWatch` scheme 和你的手表直接运行。
3. 第一次运行时，iPhone 会请求通知权限（可拒绝，Wisp 不依赖通知）以及本地网络权限（必须允许，否则连不上 Mac）。

## 与 Mac 配对（地址和密钥）

1. 按 [Mac 服务说明](../server/README.md) 生成配对密钥并启动服务。启动日志会打印局域网地址，例如 `http://192.168.1.20:8787`。
2. iPhone 打开 Wisp → 右上角齿轮 → 填写 Mac 地址（可以只写 IP，端口默认 8787，也可以填写主机名，例如 `mymac.local:8787`）和配对密钥 → “Save and Test Connection”。
3. 测试成功后设置页会显示服务名称和**当前推理方式**：
   - `data_leaves_lan = true`（默认的 `codex_chatgpt`）：明确提示“题目和图片会通过你的 Mac 发送到云端模型服务”。
   - `false`（`local_model` / `fake`）：提示“题目和图片留在本地网络内”。
4. 密钥存入 iPhone 的 Keychain，并通过系统的配对设备通道（WatchConnectivity 的 applicationContext）自动发给手表，手表存入自己的 Keychain。手表没有收到时会显示“Not paired yet”，打开一次 iPhone 上的 Wisp 即可。更换地址或密钥后会自动重新发送。

建议在路由器里给 Mac 固定 IP。两个 App 的 Info.plist 通过 `NSAllowsArbitraryLoads` 允许用明文 HTTP 访问任意主机。模拟器中已验证 iPhone 和手表都能用局域网 IP 访问服务。真机上的表现见下文“待验证”。

## 演示模式（不需要 Mac）

带启动参数 `-WispDemo YES` 运行任一 App，会载入内置的 `Fixtures/`（服务假模式真实输出的样例：分式、上下标、根号、矩阵、长公式、缩进代码、坐标图、失败任务，以及一份两道大题各带 (a)(b) 小题的答案，任务 ID `5a1c7923-99f7-5b62-922c-c2bd6ea86b72`），不联网、不需要配对，数据存放在独立目录，不会和真实答案混在一起。

Xcode 里设置：Product → Scheme → Edit Scheme → Run → Arguments → 添加 `-WispDemo YES`。

截图和排查用的调试参数（手表）：

| 参数 | 作用 |
|---|---|
| `-WispOpen newest` 或 `-WispOpen <task_id>` | 启动后直接打开该答案 |
| `-WispScroll 0.4` / `-WispScroll 1` / `-WispScroll end` | 滚动到第 1 题第 5 个块 / 第 2 题 / 末尾 |
| `-WispScroll g1` | 多小题答案：把第 2 道大题的题号滚到屏幕中间（看两道大题的分界） |
| `-WispJump YES` | 打开答案后直接弹出按题号跳转的列表 |
| `-WispZoom 0.7` | 打开该块（公式或配图）的放大视图 |
| `-WispAddress http://… -WispKey …` | 不经过 iPhone 直接配对（模拟器测试用） |

iPhone 端：`-WispAddress … -WispKey …`（写入配对），`-WispReset YES`（清空本地任务），`-WispCompose YES`（启动即打开新建题目），`-WispComposeLibrary 3,1,2`（打开新建题目，并在内嵌的系统照片选择器里按该顺序预先选中最近加入相册的三张图，1 = 三张中最早加入的；点“Send”后按此顺序上传），`-WispPrepareDelay 4`（仅 Debug 构建：新建题目发送后先等这么多秒再准备照片，用来查看和测试“正在准备”状态），`-WispOpen newest`，`-WispOpen <task_id>`（直接打开该任务的完整答案）。

## 运行测试

单元测试使用 iOS 27.2 模拟器，无需启动 Mac 服务。

```bash
cd apple
xcodebuild -project Wisp.xcodeproj -scheme Wisp -destination 'platform=iOS Simulator,name=iPhone 17,OS=27.2' -derivedDataPath build/DerivedData test
```

覆盖：服务端真实 fixture 的解码与资源尺寸校验、未知字段和未知块/行内类型的容忍、按 `task_id` 去重与旧 seq 不覆盖新数据、feed 游标（翻页、`since=0` 不跳过未读、服务端重置检测）、同一结果重复同步不产生变化、手表“所有资源落盘后才 ack”、资源缺失时不 ack、重试复用 `client_task_id`、双击只登记一次、multipart 保持图片顺序、纯文字追问、HEIC/PNG 转 JPEG 并满足服务端限制、每份答案最多一条通知、缓存按数量/字节淘汰且不淘汰正在显示的答案、状态映射（含“手表已收到”）、题号解析与按大题分组、清空历史（更大的 `history_mark` 才清除、旧字段缺失时照常解码、iPhone 本地清空）。

端到端 UI 测试使用 `WispE2E` scheme。两个终端都从仓库根目录开始。先在终端 1 启动假模式服务，再向模拟器相册加入样例图。如果修改过 Bundle ID 前缀，把下方的 `dev.wisp.Wisp` 换成实际的 Bundle ID。

```bash
# 终端 1
cd server
WISP_TEST_KEY="$(.venv/bin/python -m wisp_server gen-key)"
printf '本次测试配对密钥：%s\n' "$WISP_TEST_KEY"
PAIRING_KEY="$WISP_TEST_KEY" INFERENCE_MODE=fake FAKE_DELAY_SECONDS=6 \
  .venv/bin/python -m wisp_server serve --port 8799

# 终端 2
cd apple
WISP_TEST_SIM="iPhone 17"
xcrun simctl bootstatus "$WISP_TEST_SIM" -b
for f in SamplePhotos/page1.jpg SamplePhotos/page2.jpg SamplePhotos/page3.jpg; do
  xcrun simctl addmedia "$WISP_TEST_SIM" "$f"
  sleep 1
done
xcrun simctl privacy "$WISP_TEST_SIM" grant photos dev.wisp.Wisp
printf '粘贴终端 1 日志中的服务 URL（含 http:// 和端口）：'
IFS= read -r WISP_TEST_ADDRESS
printf '粘贴终端 1 打印的配对密钥：'
IFS= read -r WISP_TEST_KEY
TEST_RUNNER_WISP_ADDRESS="$WISP_TEST_ADDRESS" TEST_RUNNER_WISP_KEY="$WISP_TEST_KEY" \
  TEST_RUNNER_WISP_SHOTS="$PWD/build/screens/ios" \
  xcodebuild -project Wisp.xcodeproj -scheme WispE2E -destination 'platform=iOS Simulator,name=iPhone 17,OS=27.2' -derivedDataPath build/DerivedData -parallel-testing-enabled NO test
```

测试 A：用 `-WispComposeLibrary 3,1,2` 按“选项、题干、坐标图”的顺序预先选中三张图，连点两次发送 → 选择器立即关闭、会话页显示“Preparing 3 photos…” → 准备结束后 5 秒内任务已到 Mac（直接上传） → 上传/等待（Mac 的 feed 里只有一个三张图的任务；会话里本地缩略图依次是选项、题干、坐标图） → 等待 → 解题中 → Mac 已完成 → 打开答案 → 发送纯文字追问 “Explain step 2.” 并等到第二份回复。测试 B：重新启动后从磁盘和 feed 找回会话。测试 C：停掉服务后运行，缓存答案仍可打开。测试 D：在最新的会话里发送一条纯文字追问后立即回到主屏幕，答案完成时 App 在后台收到等待请求的结果并发出唯一的通知。测试 E：直接在 Mac 上建一个慢任务，设置页点 “Clear History” 并确认 → 提示 “A question is still being solved…”，Mac 上什么都没删 → 等任务结束后再清空 → 回到空的会话列表，Mac 的 feed 也为空，重启并下拉刷新后不会恢复。截图写到 `TEST_RUNNER_WISP_SHOTS` 指定的目录。

整套测试运行期间保持假模式服务在线。要验证测试 C 的离线场景，先完成整套运行，再停止服务，用同一模拟器和配对参数加上 `-only-testing:WispUITests/PhoneFlowUITests/testC_OfflineShowsCachedAnswers` 单独运行测试 C。

## 投递：什么时候、经由哪条路到达手表

一共三条路径，按可靠程度排序。**第 1 条是主路径，不依赖 iPhone 上的 Wisp 在运行，也不依赖通知。**

### 1. 手表打开时直接从 Mac 拉取（主路径）

- 时机：手表 App 每次变为活跃（抬腕打开、从表盘或通知进入）、列表右上角刷新按钮、列表下拉刷新、列表底部的 Refresh 按钮。
- 过程：`GET /v1/feed?since=<游标>` → 按 `task_id` 写入本地 → 下载该答案的全部公式/配图 PNG 到手表磁盘 → 全部落盘后才 `POST /v1/tasks/{id}/ack {"device":"watch"}`。因此“Mac 已完成”和“手表已收到”（`delivery.watch_received_at`）是两个不同的状态，iPhone 端会显示为 “Done on Mac” 和 “On watch”。
- 网络条件：watchOS 自动选择路线。
  - **iPhone 在附近（蓝牙范围内，锁屏也可以）**：手表的请求经由 iPhone 转发，iPhone 必须连在能访问 Mac 的 Wi-Fi 上。iPhone 上的 Wisp 不需要在运行。
  - **iPhone 不在附近**：手表用自己的 Wi-Fi，必须连在与 Mac 相同的局域网（手表只会自动加入 iPhone 曾经连过的网络）。
  - 蜂窝版手表离开家、只有蜂窝网络时：访问不到局域网里的 Mac，只能读已缓存的答案。
- 失败时：列表顶部显示上次同步时间或错误（例如 “Cannot reach the Mac…”），已同步的答案照常离线可读；点刷新即可重试。

### 2. iPhone 在后台得知完成（辅助路径，尽力而为）

- iPhone 会在上传前自动转正旋转了 90°、180° 或 270° 的照片，文字太少的页面则保留原方向。
- 上传先走**直接上传**：照片准备好后（追问文字、重试、照片过期后重新上传也一样），立即用普通（非后台）`URLSession` 从文件上传 multipart 正文，并持有 `beginBackgroundTask` 后台断言，所以点发送后立即锁屏也能传完，一两张图通常只要几秒。之前完全交给后台 `URLSession` 时，系统会自行安排传输时机（例如低数据模式、或任务在 App 已进入后台时才创建），在蜂窝网络下曾让 “Uploading” 停留好几分钟。
- **后台会话只做兜底**（`UploadCoordinator`）：
  - 直接上传遇到网络问题（超时、连接中断、没有网络）时，把同一个正文文件交给后台 `URLSession`，由系统等到有网时再传，锁屏后也能继续。
  - 后台断言快到期时，先取消直接上传，再交给后台会话。
  - 直接上传遇到“确定的”错误（Mac 返回 HTTP 错误、连不上主机、找不到主机、ATS 拦截明文 HTTP、地址无效、正文文件不见了）时，后台会话也会同样失败，因此不再转交，该条直接显示 “Not sent” 和原因；“Retry”和“Discard”照旧。
  - 回到前台时，仍在 “Uploading” 的提交会再直接上传一次，即使后台会话里还挂着同一份（它可能正被系统压着）。
  - 同一次点击的 `client_task_id` 在所有路径和重试里都相同，服务端按它去重，两条路径都送达也只有一个任务。先回来的结果生效，另一条路径随后的回复（成功或失败）被丢弃，未完成的另一条会被取消；所以每条提交最终只落在“已接受”或“未发送”之一。
- 上传成功后，iPhone 在同一个后台会话里发起 `GET /v1/tasks/{id}?wait=600`。App 被挂起时系统仍保持这个请求；任务完成时请求返回，系统在后台唤醒 Wisp：保存结果、发出**唯一一条**通知（标识符 = task_id，并由持久化的“已通知”集合把关，文字只有答案标题）、把结果和 PNG 推送给手表（下面第 3 条）。任务未结束时自动重新发起等待；连续失败最多重试 5 次。
- App 在前台、且有未完成的提交或任务时，用普通连接长轮询 `GET /v1/feed?since=<游标>&wait=25` 更新状态，并顺带下载答案 PNG、确认 iPhone 已收到；离开前台即停止。后台等待请求照样发起，以便锁屏后仍能送达。两条路径看到同一个完成结果时，通知仍只发一次（持久化的“已通知”集合，标识符 = task_id），转发给手表也按 task_id 只发一次。
- 低数据模式：iOS 27.2 SDK 中 `URLSessionConfiguration` 的 `allowsConstrainedNetworkAccess`（低数据模式）和 `allowsExpensiveNetworkAccess`（蜂窝、个人热点等“昂贵”网络）默认都是 `YES`；直接上传、前台请求和后台会话都显式设为 `YES`，不会因此拒绝联网。SDK 文档没有说明低数据模式下系统如何安排后台会话的传输，所以不依赖它。
- 每次回到前台都会用 `/v1/feed` 对账，并续上未完成的上传和等待；另外注册了 `BGAppRefreshTask`（系统决定是否、何时执行，只算额外补充）。
- 限制：
  - 用户在多任务界面**强制退出** Wisp 后，iOS 不会再为后台会话唤醒它，直到下次手动打开；此时只有第 1 条路径有效。
  - 解题超过约 10 分钟时，需要在后台重新发起等待，系统可能延后执行。
  - 低电量模式、长时间未使用等情况下系统可能推迟后台唤醒。
  - 通知被拒绝或关闭预览时不影响任何功能，答案仍然出现在手表列表最上面。

### 3. iPhone 把答案推给手表（辅助路径）

- iPhone 一旦得知完成（第 2 条或前台对账），用 `transferUserInfo` 发送任务 JSON，用 `transferFile` 发送每个 PNG。系统排队投递，手表 App 不在前台时也会在后台接收（`backgroundTask(.watchConnectivity)`）。
- 手表按 `task_id` 去重，和第 1 条路径谁先到都一样；只要答案和所有资源都在本地，下次能联网时就补发 ack。
- 这条路径让答案有机会在打开手表 App 之前就已经在表上；但它依赖第 2 条路径先唤醒 iPhone，所以不能单独依靠。

### 通知

只有 iPhone 发通知，每份答案最多一条。iPhone 锁屏时 iOS 会把它转到手表上显示；手表 App 自己从不发通知。错过通知或关闭预览时，打开手表上的 Wisp，最新答案就在列表第一行，一次点击进入。

## 缓存与离线

- 清空历史：设置页底部的 “Clear History”（演示模式下不显示）。确认后先请 Mac 删除全部会话和答案（`POST /v1/history/clear`），Mac 确认后才清空 iPhone 本地：任务、提交记录、本地照片副本、上传正文、“已通知”集合和缓存的 PNG，取消后台会话中的相关传输，移除已送达的 Wisp 通知，并通过 WatchConnectivity（applicationContext，手表 App 在前台时另发 sendMessage）让手表立即清空；配对地址和密钥保留。本机还有照片在准备或上传时按钮不可用。Mac 上还有题目在解时提示 “A question is still being solved. Try again when it finishes.”，网络错误时显示错误原因，两种情况本地都不删除。其他使用同一配对密钥的 iPhone 和手表在下次同步时从 feed 或 status 的 `history_mark` 得知清空，删除本地副本。

- 手表保存最近 60 份答案和它们的所有 PNG（上限约 80 MB），超出时淘汰最旧的；正在显示的答案不会被淘汰；只删除没有任何保留答案引用的资源。iPhone 上限为 300 份 / 300 MB。
- 重复同步同一结果不会产生新条目，也不会改变界面（按 `task_id` 去重，旧的 `seq` 不会覆盖新的）。

## 手表上的阅读方式

- 第一屏：（若有）输入问题提示（默认两行，点按展开）、题号和解题过程的开头。日期、模型名称、运行方式和操作放在最后。
- 每题只出现一次，顺序和答题纸上的书面解答一样：先是题号，然后是带编号的步骤，最终答案放在步骤之后的着色卡片里。没有步骤的题目只有题号和答案卡片。多题时右上角有按题号跳转，跳到该题的题号处；多题且某题解释很长时，步骤折叠在一个按钮后面，折叠时依次显示题号、“展开解释”按钮和最终答案，所以不展开也能看到答案，展开后步骤出现在题号和答案之间。
- 多小题答案（题号如 `1(a)`、`1(b)`、`2(a)`，也认 `1a`、`1.a`、`2(1)`、`第2题(1)`、`二(1)` 等写法）按大题分组：大题题号（“Q1”或“第 1 题”）只出现一次，其下小题只标 “(a)”“(b)”，大题之间的空隙比小题之间大，左侧一条细竖线贯穿整道大题、答案卡片同色着底，相邻大题在青色和琥珀色之间交替（解题过程不着色）。跳转列表按大题分节、小题列在节下并附答案预览；题号解析不出或没有哪道大题含两个以上小题时，按原样逐题显示。
- 公式使用 Mac 预渲染的 PNG（模板图，按前景色着色，按“当前正文字号 / 17”缩放，行内公式按 `baseline` 对齐基线）。短公式在文字行内；放不下的公式单独一行、保持原尺寸、可横向滑动，右侧有明显的“更多”标记，绝不缩小。点按任何公式或配图打开放大视图：数码表冠缩放，拖动平移。PNG 缺失时显示等宽的 `plain` 文本。
- 代码：等宽字体，保留缩进和换行，长行横向滚动，不自动折行。
- 配图出现在对应步骤的位置，附说明文字，点按放大。

## 更新 fixture

服务端更新 `shared/fixtures/` 后，复制到这里并重新运行单元测试：

```bash
rm -rf apple/Fixtures && cp -R shared/fixtures apple/Fixtures
```

## 已验证与待验证

2026-11-19 在模拟器（iOS 17.5 / watchOS 10.5）上验证：单元测试；两个 App 的无签名构建；假模式服务下 iPhone 选三张图、调整顺序、单次提交（Mac 只建了一个任务，收到的三张图顺序与调整后一致）、状态变化、答案页、纯文字追问、重启恢复、离线阅读、回到主屏后后台完成并只通知一次；手表通过 WatchConnectivity 收到配对信息、直接从 Mac 拉取并 ack（iPhone 显示 “On watch”）、停掉服务后离线阅读；41 mm 与 49 mm 手表上的分式、上下标、根号、负号、矩阵、长公式、代码和配图截图检查。

2026-11-20 迁移后用 Xcode 27.2（Swift 6.4.2 编译器，Swift 5 语言模式）重新验证了以下项目。

- `Wisp` 在 `platform=iOS Simulator,name=iPhone 17,OS=27.2` 上执行 `clean build` 和 `test`，构建成功并内嵌手表 App，33 个单元测试全部通过，无跳过。
- `WispWatch` 在 `generic/platform=watchOS Simulator` 上执行 `clean build`，构建成功。迁移复核时本机还没有 watchOS 模拟器运行时，所以这一轮只编译了手表 App。当天稍后装上了 watchOS 27.2 运行时，手表 App 的运行检查见下一段。
- `WispE2E` 在同一 iPhone 17 模拟器上执行 `build-for-testing` 和 `test`。导入三张样例照片并连接假模式服务后，4 个 UI 测试全部通过，无跳过。停服后单独重跑 `testC_OfflineShowsCachedAnswers`，缓存答案仍能打开。

2026-11-20 两个 App 改用 Liquid Glass 后，用同一个 Xcode 27.2 又验证了以下项目。

- `Wisp`（`platform=iOS Simulator,name=iPhone 17,OS=27.2`）和 `WispWatch`（`generic/platform=watchOS Simulator`）执行 `clean build`，均构建成功，项目的 Swift 源码没有警告。`WispWatch` 在 Apple Watch SE 3（40 mm）模拟器目标上也构建成功。
- `Wisp` 执行 `test`，33 个单元测试全部通过，无跳过。
- `WispE2E` 连接假模式服务后执行 `test`，4 个 UI 测试全部通过，无跳过。UI 测试代码没有改动。
- iPhone 17 模拟器以演示模式（`-WispDemo YES`）截图检查了会话列表、会话页（打开时、内容滚到追问栏下方、弹出键盘）、失败任务、完整答案（顶部、滚动后、代码块）、公式和代码放大页、新建题目（空白、预填三张图、弹出键盘）和设置页，浅色和深色下都看过。会话列表、会话页和新建题目另外在开启“增强对比度”和“降低透明度”（字号 accessibility-large）时，以及最大辅助功能字号（AX5）下检查过。
- 手表 App 在 watchOS 27.2 模拟器的 Apple Watch SE 3（40 mm）和 Apple Watch Ultra 4（49 mm）上以演示模式运行（`-WispDemo YES`，配合 `-WispOpen`、`-WispScroll`、`-WispZoom`），截图检查了答案列表、答案首屏（输入问题提示、题号和结论）、带“更多”标记的长公式、代码块、配图、公式和配图的放大视图（含操作提示）、失败任务和答案末尾。多题跳转列表没有对应的启动参数，是用一份临时加了自动打开开关的副本查看的，这个开关没有放进仓库。复查中发现放大视图在 watchOS 27.2 上初始缩放和位置不对（配图缩成一个点，宽公式偏向右侧），已修复，并在两种尺寸上复查过。
- 手表部分只是模拟器里的演示模式：没有配对，没有与 Mac 同步，也没有在真机上运行。

**待在真机上验证**（模拟器无法代表）：

1. 提交后立即锁屏、把手机放进口袋，Mac 完成后不解锁手机，直接在手表上打开 Wisp 读完答案：
   - 手表与 iPhone 在蓝牙范围内、iPhone 锁屏；
   - 关闭 iPhone 蓝牙（或走远），手表只靠自己的 Wi-Fi 连同一局域网；
   - 两种情况下分别确认：列表出现新答案、详情可完整阅读、iPhone 解锁后该条显示 “On watch”。
   - 重点确认：手表经 iPhone 转发时能否访问局域网 IP（以及 `.local` 主机名）。若不能，手表需要直接连 Wi-Fi，或依靠第 3 条路径的推送。
2. 锁屏状态下 iPhone 是否在答案完成时被后台唤醒、通知是否只出现一次并转到手表（通知开启、关闭预览、完全拒绝通知三种情况）。
3. 解题超过 10 分钟、低电量模式、强制退出 iPhone App 后，打开手表 App 能否通过刷新拿到答案。
4. 手表断网（飞行模式）后打开已同步的答案，公式、代码、配图都能显示。
5. 真机上 iPhone 和手表各自的本地网络权限弹窗与 ATS（明文 HTTP 访问局域网 IP）。
6. 不同表盘尺寸和较大的系统字号下阅读效果（模拟器只能用启动参数近似）。
7. 蜂窝网络（经 frp 隧道的明文 `http://` 地址）下，App 在前台、开启和关闭低数据模式时各发送一次：Mac 应在几秒内收到，不再停在 “Uploading”；发送后立即锁屏也能传完；在信号很差处发送时，提交应转交后台会话并在有网后送达，或显示 “Not sent” 和原因。
