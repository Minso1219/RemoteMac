# RemoteMac

纯原生 macOS 局域网远程桌面工具，改编自开源项目 [tailremote](https://github.com/LewisOrton/tailremote)（遵循原 `AGPL-3.0` 协议，详见 [`LICENSE`](LICENSE)）。

## 核心特性

- **纯原生 VideoToolbox + AVSampleBufferDisplayLayer 远控观看窗口**：
  - 移除 `WKWebView`，直接通过原生 `WebRTC.xcframework`（`RTCPeerConnection` + `AVSampleBufferDisplayLayer`）硬件解码并经 ColorSync 零拷贝原色上屏。
  - 保留 `web/` 静态资源供外部浏览器 / 手机临时访问。
- **与 `MacRemote` / `TailRemote` 双向协议互通**：
  - 共用默认端口 `7444` 与 Bonjour 服务 `_tailremote._tcp.`，可直接互连。
  - 独立应用名 `RemoteMac.app` 与 Bundle ID `com.minso.remotemac`。
- **原生键鼠、组合快捷键与跨端剪贴板**：
  - 直连 `input` / `mouse` DataChannel 二进制协议，零 JS 中转。
  - `CGEventTap` 组合快捷键捕获（`⌃⌥Esc` 切换）。
  - 主控端 ⇄ 被控端文本与 Finder 文件 `⌘+C` / `⌘+V`（被控端复制文件通过 `NSFilePromiseProvider` 在主控端 Finder 按需拉取粘贴）。
  - 支持将本地文件/文件夹直接拖入远控窗口上传。
- **日常控制工具栏与 HUD**：
  - 快捷键捕获、静音开关、显示器切换、清晰度 / FPS 切换、实时 `FPS · RTT · Codec` 角标。

## 安装与使用（Apple Silicon · macOS 13+）

```bash
xattr -cr /Applications/RemoteMac.app
open /Applications/RemoteMac.app
```

> 若同一台 Mac 上此前运行过 `MacRemote.app` 或 `TailRemote.app`，请先退出以免占用 `7444` 端口。

## 本地构建

```bash
./tailrtc/scripts/build_mbedtls_min.sh
./macos/install.sh
open /Applications/RemoteMac.app
```
