# 守望 Cam · iOS（SwiftUI）

把旧 iPhone / iPad 变成局域网监控摄像头：一台设备点「开始监控」进入待机监听，局域网内任何电脑或手机用**浏览器打开 `http://<手机IP>:8080/`**（或扫 App 里的二维码）就能看实时画面，也可以用 App 内的「观看」页全屏观看。**有观看端连上时才开启摄像头，全部离开后自动关闭**，省电、不发热；观看端还可切换前后镜头、用滑动条变焦、开关摄像头与麦克风（麦克风默认关闭），并一键**开始/结束录像**（视频保存在手机本地，可在网页或 App 内下载、回看、分享）。画面通过局域网 MJPEG 直连（Bonjour 服务 `_watchcam._tcp`），不经过云端。

> 说明：IPA 是 iOS 应用包，必须在 macOS + Xcode 上编译并由 Apple 证书签名。Windows 无法直接生成可安装的 IPA，本工程提供了两种「一键出 IPA」的方式。

## 方式一：GitHub Actions 自动出 IPA（无需 Mac）

1. 在 GitHub 新建一个空仓库（Private 也可以）。
2. 把本目录 `WatchCam/` 推上去：

   ```bash
   cd WatchCam
   git init -b main
   git add .
   git commit -m "WatchCam 1.0.0"
   git remote add origin https://github.com/<你的账号>/<仓库名>.git
   git push -u origin main
   ```

3. 打开仓库的 **Actions → Build iOS IPA**，等待 3–6 分钟跑完。
4. 在本次运行的页面底部 **Artifacts** 下载 `WatchCam-unsigned-ipa`，解压得到 `WatchCam-unsigned.ipa`。

这是**未签名 IPA**，不能直接双击安装，需要自签：

- Windows / Mac：用 [Sideloadly](https://sideloadly.io/) 或爱思助手，登录自己的 Apple ID 安装（免费账号有效期 7 天，付费开发者账号 1 年）。
- iPhone 上：用 [AltStore](https://altstore.io/) 安装。
- 已越狱 / TrollStore 设备可直接安装。

## 方式二：Mac 本地构建

需要 macOS 13+、Xcode 15+、Homebrew：

```bash
cd WatchCam
chmod +x scripts/build-ipa.sh
./scripts/build-ipa.sh
# 产物：build/WatchCam-unsigned.ipa
```

想直接得到**已签名 IPA**：用 Xcode 打开 `WatchCam.xcodeproj`（先执行 `xcodegen generate`），在 Target → Signing & Capabilities 里选择自己的 Team，然后用真机运行，或菜单 **Product → Archive → Distribute App → Development / Ad Hoc** 导出 IPA。命令行方式需提供 `DEVELOPMENT_TEAM` 与描述文件。

## 运行要求

- 真机运行（模拟器没有摄像头，会提示启动失败）。
- 两台设备连接**同一个 Wi-Fi**；首次启动监控时允许「相机」与「本地网络」权限。
- 观看端首次打开会弹出「本地网络」授权，允许后即可发现设备。
- 保持 App 在前台、接上电源；iOS 锁屏或切后台会暂停摄像头。

## 网页观看（局域网内任何设备，不用装 App）

摄像头端点「开始监控」后，设备页会多出一张 **局域网网页访问** 卡片，显示地址和二维码：

```
http://<手机IP>:8080/
```

同一 Wi-Fi 下的电脑、平板、另一台手机用浏览器打开这个地址（或直接扫卡片上的二维码）就能看到实时画面。网页自带：

- **切换镜头**：前置 / 后置摄像头来回切（切换后变焦回到 1.0×；录像中不可切换）
- **变焦**：滑动条拖动，范围 1.0× – 5.0×（实时显示当前倍数；拖动时按 90ms 节流发送）
- **摄像头开关**：关闭后手机端立即停止采集（省电、不发热），再点「打开摄像头」恢复
- **麦克风**：默认关闭，点击后手机弹出麦克风授权，允许后网页开始播放现场声音；再点一次关闭。开始录像时若麦克风已开启，录像会同时录下声音
- **录像**：点击底部「开始录像」在手机端录制 MP4（H.264，1080p/720p 跟随画质设置），按钮显示计时、画面左上角显示 REC；再点一次结束并保存到手机 `Documents/Recordings/`。录像期间即使网页关闭，摄像头也会保持开启直到录像结束；右上角「录像文件」可查看列表并下载到电脑
- **全屏 / 截图（下载当前帧）/ 断线自动重连**

| 路径 | 作用 |
|---|---|
| `/` | 观看网页（深色取景框 + 实时画面 + 控制栏） |
| `/stream` | MJPEG 流（`multipart/x-mixed-replace`，可被 `<img>` 直接引用） |
| `/audio` | 16kHz 单声道 PCM（s16le）实时音频，仅在麦克风开启时输出 |
| `/snapshot.jpg` | 当前单帧 JPEG 截图（摄像头关闭时返回 503） |
| `/state` | 当前状态 JSON：`cameraOn / micOn / front / zoom / maxZoom / viewers / fps / micError / recording / recSeconds / recError` |
| `/control?action=...` | 控制：`flip`、`zoom&value=1.5`、`camera&on=0\|1`、`mic&on=0\|1`、`record&on=0\|1` |
| `/recordings` | 录像文件列表 JSON（`name / size / mtime`） |
| `/recording?name=<文件名>` | 下载指定录像（MP4，分块发送） |
| `/favicon.ico` | 204，静默 |

端口首选 **8080**，被占用时自动退回系统分配端口，卡片上显示的始终是实际地址。摄像头端运行时会保持屏幕常亮（`isIdleTimerDisabled`）。

### 省电策略

- `开始监控` 只启动 HTTP 监听与 Bonjour 广播，**不打开摄像头**（App 显示「待机中」）。
- 第一个观看端连上 `/stream` 后才按需开启摄像头；最后一个观看端断开 1.2 秒后自动释放摄像头，回到待机。
- 录像期间摄像头保持开启（即使观看端已离开），直到在网页或 App 内结束录像；关闭摄像头、结束监控、切换画质或 App 切后台时也会自动结束并保存当前录像。
- 观看端关闭摄像头时同样会停止采集；麦克风只在观看端主动开启时才采集，断开连接后自动关闭。
- 前置/后置、变焦、麦克风、录像等状态由手机端统一维护，多个观看端共享同一状态。

## 已实现功能

| 模块 | 内容 |
|---|---|
| 设备 | 本机一键开始/结束监控、待机与采集状态、LIVE/REC 计时、录像卡片（正在录像/停止、最近录像）、观看人数与帧率、附近设备自动发现（Bonjour） |
| 网页观看 | 浏览器直接访问 `http://<ip>:8080/`，二维码 + 复制地址，无需安装 App；支持切换镜头、滑动条变焦、开关摄像头、麦克风监听、开始/结束录像、录像文件列表与下载 |
| 录像 | 手机端 AVAssetWriter 录制 MP4（H.264，麦克风开启时含 AAC 音频）保存到 `Documents/Recordings/`；App 内「录像」列表支持播放、系统分享、删除 |
| 观看 | 设备列表、全屏观看（WKWebView 渲染 MJPEG）、空态与连接失败提示 |
| 事件 | 运动侦测（32×24 亮度帧差，8 秒冷却）自动记录事件与截图，空态 |
| 设置 | 画质切换 720p / 1080p、运动侦测开关、当前状态、隐私说明 |

## 目录

```
WatchCam/
├─ project.yml                  XcodeGen 工程定义（含 Info.plist 权限）
├─ Sources/
│  ├─ WatchCamApp.swift         入口
│  ├─ Theme.swift               设计 Token（与 HTML 原型一致）
│  ├─ CameraServer.swift        摄像头采集 + MJPEG 服务 + Bonjour 广播 + 运动侦测 + 录像控制
│  ├─ VideoRecorder.swift       AVAssetWriter 录像（H.264 + AAC，写 MP4）
│  ├─ RecordingStore.swift      录像文件列表与时长读取
│  ├─ DeviceBrowser.swift       Bonjour 搜索与地址解析
│  ├─ RootView.swift            Tab 容器 + 相机预览
│  ├─ DevicesView.swift         设备页 + 录像卡片 + 全屏观看
│  ├─ RecordingsView.swift      录像列表、播放、分享、删除
│  ├─ WatchView.swift           观看页
│  ├─ EventsView.swift          事件页
│  └─ SettingsView.swift        设置页
├─ scripts/build-ipa.sh         macOS 一键构建
└─ .github/workflows/ios-ipa.yml  GitHub Actions 自动出包
```

## 当前限制

- 未实现双向语音对讲（目前只有网页单向听手机麦克风）、云台、端到端加密（局域网内明文 HTTP MJPEG + PCM）。
- 录像保存在手机 App 沙盒的 `Documents/Recordings/`，可在 App 内播放/分享或在网页端下载；没有单独的录像回放时间轴。麦克风关闭时录像为无声视频。
- 事件仅保存在内存中，重启 App 后清空。
- 未签名 IPA 依赖自签工具安装；上架 App Store 需要 Apple Developer 账号与正式签名。
