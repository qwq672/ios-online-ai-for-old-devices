# iOS6AIChat — 老设备在线 AI 聊天客户端

用 Objective-C + 纯代码 UI 写的 AI 聊天 App，为 iPhone 4 / iPod touch 4 这一代老设备设计。UI 复刻 iOS 6 的拟物质感（拉丝铝、纸卡、玻璃交互层、浮雕气泡），同一套源码通过 MRC + Theos 编出 armv7 / armv7s 二进制，并额外提供 iOS 5 验证版。

当前交付版本：**v261204-2**（详见工作区根目录 `UI设计与体验评估笔记.md` 的 12.12 节；内部 plist / `control` 的版本号尚未同步，以 git tag 与产物文件名为准）。

> 项目名目前仍沿用 **iOS6AIChat**；品牌命名调整会在全部验证通过后统一进行。

## 功能特性

| 功能 | 实现 |
| --- | --- |
| **流式回复** | `NetworkService` 解析 SSE 增量；`IncrementalRenderer` 用稳定前缀缓存 + 尾部单行重解析，长回复不全文重排 |
| **工具调用** | 思考卡、工具状态行（`已完成` / `调用中`）、Tavily 联网搜索，搜索结果与正文同流呈现 |
| **生图** | 多模态图片生成，异步解码 + 圆角描边烘焙进位图，滚动无离屏渲染 |
| **会话历史** | `ConversationStore` 把每个 `Conversation` 序列化到 `.conv` 文件，支持导入 / 导出 |
| **Markdown** | `MarkdownParser` 支持粗体 / 斜体 / 代码块 / 列表 / 标题 / 链接 / 图片 / 思考卡 |
| **多 Provider** | 智谱 GLM / DeepSeek / Kimi / OpenAI / Anthropic / Ollama 六个内置 + 自定义直连 |
| **直连优先** | 内置 mbedTLS TLS 1.2 栈，iOS 6 上也能直连 OpenAI 兼容端点；中转通道暂时停用 |
| **角色管理** | 自定义角色（system prompt）的增删与切换 |
| **外观设置** | 深色模式（重新打光而非反色）、字号档位；iOS 6 拟物，iOS 7+ 自动扁平 |
| **键盘自适应** | 监听 `UIKeyboardWillShowNotification` 手动画调整布局，输入时自动隐藏空态引导 |
| **自适应高度** | `[ChatMessageCell heightForMessage:width:]` 离线测量 + 多级缓存 |
| **设备兼容** | iPhone + iPad 横竖屏；iOS 5 验证版使用 `LC_UNIXTHREAD`，正式版使用 `LC_MAIN` |

---

## 1. 工程结构

```
.
├── iOS6AIChat/                       # iOS 共享源码（iOS 5 / 6 / 7 同一套）
│   ├── main.m, AppDelegate.h/m
│   ├── iOS6Theme.h/m                 # 主题层：色板 / 矢量图标 / 按下态 / 模板缓存
│   ├── Models/                       # Message, Conversation
│   ├── Services/                     # NetworkService, MarkdownParser,
│   │                                 # IncrementalRenderer, ConversationStore,
│   │                                 # Logger, MbedTLSHTTPClient, NSDataBase64
│   ├── Views/                        # ChatBubbleView, ChatMessageCell,
│   │                                 # ComposerView, ComposerPlusMenuView, IconDrawing
│   ├── Controllers/                  # Chat / Drawer / History / Settings / Log /
│   │                                 # Provider / Model / Character 等管理页
│   └── Resources/                    # Info.plist（+ iOS5 版）、图标
├── shared/                           # C 层：SSE / Markdown AST / tool_call / OpenAI API
├── iOS5Compat/                       # iOS 5 兼容层
├── scripts/                          # patch_macho.py / patch_macho_ios5.py（Mach-O 门禁）
├── Makefile, Makefile.ios5           # Theos 构建脚本
├── Dockerfile, build-ipa.sh          # 自包含 Docker 镜像 + 一键构建
├── control                           # Theos .deb 包元数据
├── iOS6AIChat.xcodeproj/             # Xcode 工程（macOS CI 路径）
├── .github/workflows/                # 六条 CI（见下节）
├── iOS7Test/                         # iOS 7 独立验证 App
├── android-test/, uwp/               # 其他平台实验目录，非 iOS 交付物
├── LICENSE                           # MIT
└── README.md
```

---

## 2. 构建与交付路径

| 路径 | 工具链 | 部署目标 | 架构 | 用途 |
| --- | --- | --- | --- | --- |
| **A. Docker（推荐）** | Theos + cctools-port + iPhoneOS6.0.sdk | iOS 6.0 | armv7 / armv7s | 本地一键出 `.deb` + `.ipa` |
| **B. Linux Theos CI** | 同 A，ubuntu-22.04 | iOS 6.0 | armv7 / armv7s | **正式交付门禁**，`LC_MAIN` |
| **C. iOS5 验证 CI** | 同 A + Mach-O 补丁 | iOS 5.0 | armv7 / armv7s | 仅真机验证，`LC_UNIXTHREAD` |
| D. macOS Xcode CI | Xcode 14 + macos-13 | iOS 11+ | arm64 | 系统 API 兼容性参考，非交付 |

CI 工作流：`build-linux.yml`（正式）、`build-ios5.yml`（iOS5 验证）、`build.yml`（macOS）、`build-ios7-test.yml`、`build-android.yml`、`build-uwp.yml`。

**Mach-O 门禁**（每次交付前必查）：两个正式版均为 armv7（subtype `0x9`）+ armv7s（`0xb`）、iPhone + iPad；正式版 `minOS=6.0` 且 `LC_MAIN=True`，iOS5 版 `minOS=5.0` 且 `LC_UNIXTHREAD=True`。补丁脚本在 `scripts/`。

> 本机 Linux 上若不装 Docker，`clang-19` 能把所有 `.m` 文件编译成 armv7 `.o`，但 Debian 自带的 `ld64.lld` 19 与 iPhoneOS SDK 的 `.tbd` 格式不兼容（链接失败）。要拿真 IPA，必须走 Docker 或 Linux CI。

---

## 3. 推荐路径：Docker 一键出 IPA

### 前置要求

- 装好 [Docker](https://docs.docker.com/get-docker/) 或 Podman
- clone 本仓库到本地

### 一行命令

```bash
cd ios-online-ai-for-old-devices
./build-ipa.sh
```

首次构建约 5-10 分钟（下载 Theos + cctools-port + iPhoneOS6.0.sdk），后续构建秒级。

输出：

- `packages/iOS6AIChat_*.deb` → 越狱设备 `dpkg -i` 安装
- `iOS6AIChat-unsigned.ipa` → 任意 iOS 设备经 Sideloadly / AltStore 自签安装

### 参数

```bash
./build-ipa.sh              # 默认，构建镜像并运行
./build-ipa.sh --no-build   # 跳过构建，直接用现有镜像跑
./build-ipa.sh --clean      # 删旧镜像后重建
CONTAINER_ENGINE=podman ./build-ipa.sh   # 用 podman 替代 docker
```

---

## 4. 网络连接（直连优先）

> **中转服务器暂时不再使用，未来可能有其他用途。** 相关代码与配置保留在仓库中，但默认走直连，设置页里也不再有中转开关。

App 内置 `MbedTLSHTTPClient`，自带 TLS 1.2 栈，绕过 iOS 6 系统 SecureTransport 的兼容问题，因此老设备可以直接连接现代 HTTPS 端点。设置页填 Base URL / API Key / Model 即可。

### 直连端点

支持任意 OpenAI 兼容端点：OpenAI 官方、智谱 GLM / DeepSeek / Kimi / Anthropic 的兼容接口、自部署 vLLM / Ollama 等。请求为标准 OpenAI chat completions 格式（带 `stream: true` 的 SSE 流式响应）。

### 中转协议（保留备查，当前未启用）

中转能力的实现保留在代码中，未来若重新启用，协议如下：

```
POST https://<transit-url>/v1/chat/completions
Headers:
  Content-Type:  application/json
  Authorization: Bearer <你的 provider API key>
  X-Provider:    zhipu | deepseek | kimi | openai | anthropic | ollama | custom
  X-Model:       <模型名，也通过 JSON body 发送>
```

中转服务器按 `X-Provider` 路由到对应后端，并把流式响应原样回传。实现见 [`online-ai-transit-server`](https://github.com/qwq672/online-ai-transit-server)。

---

## 5. 安装到设备

### 5.1 越狱设备（`.deb`）

```bash
scp packages/iOS6AIChat_*.deb root@iphone:/var/mobile/
ssh root@iphone "dpkg -i /var/mobile/iOS6AIChat_*.deb && killall SpringBoard"
```

或在 iPhone 上用 Filza / iFile 直接打开 `.deb`，装完桌面出现 "AI Chat" 图标。

### 5.2 非越狱设备（`.ipa` + 自签）

1. 下载 [Sideloadly](https://sideloadly.io/)（Win / Mac / Linux）
2. 数据线连 iPhone，打开 Sideloadly
3. 输入 Apple ID（生成 7 天免费开发者证书）
4. 拖入 IPA（如 `iOS6AIChat-v261204-2-mega-universal-ios6-armv7-unsigned.ipa`），点 Start
5. iPhone → **设置 → 通用 → 描述文件与设备管理** → 信任你的 Apple ID
6. 桌面出现 "AI Chat" 图标

> AltStore 类似，但要求设备与装 AltServer 的电脑同 Wi-Fi，每 3 天自动重签。
> iOS5 验证版（`*-ios5-compat-unsigned.ipa`）仅供真机验证，不进正式 release。

### 5.3 用设置页配置后端

启动后点左上角 ☰ 打开菜单 →「设置」：

| 字段 | 默认值 | 说明 |
| --- | --- | --- |
| Provider | OpenAI | 智谱 GLM / DeepSeek / Kimi / OpenAI / Anthropic / Ollama / 自定义 |
| Base URL | `https://api.openai.com` | 端点地址（直连，内置 mbedTLS） |
| API Key | 空 | 对应 provider 的 key |
| Model | 随 provider 预填 | 如 `gpt-4o-mini` |
| Temperature | 0.7 | 0~1，越高越随机 |
| 深度思考 | 开关 | 显示思考卡 |
| 联网搜索 | 开关 | Tavily 搜索 |
| 深色模式 / 字号 | — | 外观设置 |

回聊天页（菜单 →「新对话」）输入文本，回车或点 Send 发送。

---

## 6. 已知限制

- **TLS**：iOS 6 系统不支持 TLS 1.2+，但 App 内置 `MbedTLSHTTPClient` 自带 TLS 1.2 栈，直连现代 HTTPS 端点可用；中转通道暂时停用。
- **32-bit ARM**：iOS 6 设备只有 armv7 / armv7s，Makefile 已限定 `ARCHS = armv7 armv7s`，不要加 arm64。
- **iOS 7+ 扁平**：系统强制扁平，App 自绘气泡仍拟物；全套拟物只能在 iOS 6 上跑。
- **iOS5 验证版**：`minOS=5.0` + `LC_UNIXTHREAD`，仅用于验证老设备能否启动和基本聊天，功能与正式版可能有差异。
- **高度测量**：长文本与消息变体的高度测量仍在持续优化；若遇到空白、重叠或裁切，请用最新交付版并附截图反馈。
- **本机无 Docker**：能编出 `.o`，但无法本地链接出真 armv7 IPA，必须走 Docker / Linux CI。
- **SDK 兼容**：CI 默认从 `theos/sdks` 拉 iPhoneOS6.0.sdk；不可用时设 `IOS_SDK_URL` secret 指向自托管压缩包。

---

## 7. 故障排查

| 现象 | 原因 / 解决 |
| --- | --- |
| `./build-ipa.sh` 报 docker 找不到 | 装 Docker，或 `CONTAINER_ENGINE=podman ./build-ipa.sh` |
| Docker 构建报 SDK 下载失败 | `theos/sdks` 不可用；自抽 iPhoneOS6.0.sdk 压成 tar.xz 上传到私有 URL，改 Dockerfile 里的下载地址 |
| CI `Could not obtain iPhoneOS6.0.sdk` | 三级回退都失败；设 `IOS_SDK_URL` secret |
| `make` 报 `THEOS env var not set` | Docker 内已自动设；本地裸跑需 `export THEOS=~/theos` |
| 编译报 `framework not found UIKit` | SDK 没装对，检查 `$THEOS/sdks/iPhoneOS6.0.sdk/System/Library/Frameworks/UIKit.framework` |
| iOS 6 设备报 TLS 错误 | 确认内置 mbedTLS 通道生效；中转已暂时停用，不作为解决方案 |
| iOS 7 上 Navbar 扁平但气泡 OK | 系统限制，见「已知限制」 |
| iOS5 验证版部分功能不可用 | 该版本仅做启动与基本聊天验证，用正式版 |

---

## 8. 相关项目

- [online-ai-transit-server](https://github.com/qwq672/online-ai-transit-server) — 中转服务器的开源实现：多 provider 路由、SSE 转发、TLS 终止、可自托管。当前中转通道暂时停用，未来可能有其他用途。
- `android-test/` / `uwp/` / `iOS7Test/` — 其他平台与系统版本的实验目录，不作为 iOS 交付物。

---

## 9. License

[MIT](LICENSE) — 可自由 fork、修改、商用，需保留版权与许可声明。
