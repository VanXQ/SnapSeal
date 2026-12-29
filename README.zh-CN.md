# SnapSeal

<p>
  <a href="./README.md">English</a> · <strong>简体中文</strong>
</p>

一款极速、轻量、100% 离线的原生 macOS 截图、桌面贴图、全矢量标注与本地 Apple Vision 智能脱敏工具。采用纯 SwiftPM 构建（`Swift 6` + `AppKit` + `Accelerate/vImage` + `Vision` + `ScreenCaptureKit` + `ServiceManagement`），零第三方依赖、零 `CoreImage`、零 `SwiftUI`，无需打开 Xcode 工程即可编译。

- **应用体量**：签名后原生 `.app` 约 `2.3 MB`（常驻宿主 `233 KB` + 按需会话进程 `1.5 MB` + 独立 OCR 子进程 `544 KB`）
- **纯后台零漂移常驻**：常驻稳态约 `12 MB` 物理内存、空载 `0.0%` CPU、零 Dock 图标、零菜单栏图标、零后台轮询；随时通过 Spotlight 或访达再次打开 `SnapSeal.app` 即可唤起统一设置窗
- **三进程物理隔离**：截屏/标注/贴图（`SnapSealSession`）与离线 OCR（`SnapSealVisionWorker`）分别运行在独立短命辅助进程中，空闲 45 秒自动退出并将峰值内存与系统框架缓存 100% 归还给 macOS
- **隐私零落盘与失败阻断（Fail-Closed）**：无网络权限、无遥测上报；关闭贴图历史默认采用有界压缩内存存储（最多 10 条 / 32 MiB，**除显式按 `⌘S` 保存外绝不落盘**）；脱敏合成任一环节失败时严格阻断复制/保存/OCR 输出，绝不回退泄露原底图

---

## 核心功能

### 1. 多屏 HiDPI 瞬时截屏（`⌥C`）
- 基于带 60 秒空闲 TTL 的 `SCDisplay` 渐进式捕获（`ScreenCaptureKit`），按原生真分辨率定格所有显示器（完整支持 1x/2x/3x 混合缩放与负坐标副屏），零弹窗动画延迟。
- `CGWindowList` 亚毫秒级窗口吸附 + 异步可选辅助功能（AX）子元素悬停吸附（按 `Tab` 在窗口 / AX 元素 / 全屏间切换）；内置 GPU `contentsRect` 1:1 像素放大镜（按 `C` 复制 `#RRGGBB`）与方向键微调（`1 px` / `⇧ 10 px`）。
- **截完自动复制**（在 **SnapSeal Settings** 默认开启）：松手即通过延迟承诺控制器（`PasteboardImagePromiseController`）发布 Retina PNG，编码完成后立即释放原始位图并向系统剪贴板落定 PNG 字节，同时归还焦点给原前台应用；松手时**按住 `⌘`**（或在设置窗关闭自动复制）即可直接进入矢量标注编辑器。

### 2. Snipaste 级桌面贴图（`⌥V`）
- 基于 GPU 图层的非激活悬浮 `NSPanel`，跨所有桌面空间（Space）与全屏应用常驻置顶且不抢焦点。
- 支持直接贴选区（`T` / `⌥V`，完整保留未栅格化的矢量标注图层），也支持在非截图状态下按 `⌥V` 将剪贴板图片、文本/代码片段或 `#HEX` 色卡贴到桌面。
- 跨混合 DPI 屏幕拖动保持逻辑尺寸不变；触控板双指捏合 / 双指滑动 / 鼠标滚轮以光标为中心平滑缩放（`5%–500%`，带实时百分比角标，双指轻点两下或 `0`/`⌘0` 一键还原 `100%`）；`⌘/⇧ + 滚轮` 调透明度（`15%–100%`）；双击折叠为 `48×48 pt` 缩略图；按 `X` 开启鼠标穿透（可在设置窗一键恢复）；`Esc` 关闭并收入有界压缩内存历史（最多保留最近 10 张 / 32 MiB，零临时文件落盘，可在设置窗无损重开）。
- 在任意贴图上按 **`E`** 即可原位重新进入全矢量编辑器继续二次修改。

### 3. 全矢量 9 工具标注编辑器（120Hz 分层画布）
所有标注统一存储在左上角原点的**图像像素坐标系** `CanvasDocument` 中，截图标注与贴图二次编辑共享同一文档模型，配 120Hz 分层渲染、CPU/`vImage` 脱敏缓存层、纯 AppKit 悬浮工具栏/HUD、失败阻断合成器及无限撤销重做栈（`⌘Z` / `⇧⌘Z`）：

| 快捷键 | 工具 / 动作 |
| :--- | :--- |
| `1` | 选择 / 移动 / 拖拽控点缩放（`Delete` 删除选中对象） |
| `2` / `3` | 矩形 / 椭圆（可切换实心填充） |
| `4` | 可弯曲二次贝塞尔箭头（拖动中点控点调节弧度） |
| `5` | 自动编号步骤徽章（①②③，删除后自动重排序号） |
| `6` | 正片叠底荧光笔（按住 `⇧` 画水平直线） |
| `7` | 行内文本（完整支持中文输入法，`⇧Enter` 换行，双击重编，可选胶囊背景） |
| `8` | 聚光灯 / 局部放大镜（再按 `8` 切换；放大镜严格不会泄漏已脱敏像素） |
| `9` | 脱敏遮罩块（`Smart` 边缘中值智能填充 / CPU `Mosaic` 马赛克 / `Accelerate/vImage` `Blur` 模糊） |
| `R` | 一键智能脱敏全部已检出敏感信息 / 切换未遮盖高亮提示 |
| `O` | 本地 Apple Vision OCR 提取文字到剪贴板（贴图模式下识别合成图；合成失败自动阻断） |
| `T` / `⌥V` | 保留矢量图层直接贴图到桌面 |
| `⌘C` / `Enter` | 合成并复制 Retina PNG（开启防泄密守卫时对未遮盖高危凭据弹出单行提醒；合成失败阻断输出） |
| `⌘S` | 合成并无覆盖保存 Retina PNG 到 `~/Desktop/SnapSeal_yyyyMMdd_HHmmss.png` |

### 4. 本地 Apple Vision OCR 与智能脱敏（`RedactionCore` + `VisionEngine`）
- 在独立的 `Contents/Helpers/SnapSealVisionWorker` 子进程内运行 `VNRecognizeTextRequest`（`.accurate`、`["zh-Hans", "en-US"]`、`usesLanguageCorrection = false`），零 `AppKit` / `ScreenCaptureKit` 依赖，空闲 45 秒自动退出，使主宿主与会话进程完全不链接 `Vision.framework`。
- 子串级精确边框定位：仅遮盖敏感值本身（例如 `Authorization: Bearer ` 后的凭据段或 `/Users/<username>/...` 中的用户名段），保留外围可读标签。
- **脱敏失败严格阻断（Fail-Closed）**：离屏图形上下文创建、任一局部脱敏滤镜（`smartFill` / `pixelate` / `blur`）或最终图像生成失败时，立即抛出 `CanvasCompositorError` 并阻断剪贴板、文件导出与 OCR 通道，弹错误提示，绝不静默回退原底图。
- **三层脱敏规则引擎**：
  - **高危凭据**（未遮盖时复制/保存前在顶部给出单行非模态确认条）：OpenAI、GitHub、AWS、Google API、Slack、JWT、Bearer Token、PEM 私钥头、键值对密钥赋值。
  - **中危个人隐私（PII）**：邮箱、中国大陆 11 位手机号、符合 GB 11643-1999 校验码的 18 位身份证号、IPv4（自动排除版本号）、IPv6、macOS `/Users/<username>/` 路径用户名段。
  - **自定义规则与白名单**：热加载 `~/.config/snapseal/redact-rules.json`（JSON 或正则语法错误时安全降级不崩溃，可在 **SnapSeal Settings** 查看实时诊断）。

#### 自定义规则 Schema（`~/.config/snapseal/redact-rules.json`）
```json
{
  "version": 1,
  "defaultStyle": "smartFill",
  "enableHighRiskCopyGuard": true,
  "allowlist": ["127.0.0.1", "localhost", "example.com"],
  "customRules": [
    {
      "id": "home-nas",
      "label": "家庭设备",
      "pattern": "\\bmy-nas\\.tail[a-z0-9]+\\.ts\\.net\\b",
      "severity": "medium",
      "isRegex": true
    },
    {
      "id": "custom-word",
      "label": "自定义关键词",
      "pattern": "ConfidentialProject",
      "severity": "medium",
      "isRegex": false
    }
  ]
}
```

### 5. 统一设置窗、原生登录自启（`SMAppService`）与 CLI 参数
- 冷启动纯后台静默运行（`LSUIElement = true`，无菜单栏图标）。随时通过 Spotlight、访达或 `open -a SnapSeal`（或传 `--settings`）再次打开应用，即可按需拉起统一的 **SnapSeal Settings** 窗口（集中提供自动复制、登录自启、录屏权限检查、恢复最近关闭贴图、恢复穿透贴图、智能脱敏规则诊断与 `Quit SnapSeal`，关窗即销毁）。
- 亦支持命令行直接查询或切换登录自启状态：
```bash
/Applications/SnapSeal.app/Contents/MacOS/SnapSeal --launch-at-login-status
/Applications/SnapSeal.app/Contents/MacOS/SnapSeal --enable-launch-at-login
/Applications/SnapSeal.app/Contents/MacOS/SnapSeal --disable-launch-at-login
```

---

## 构建、本地签名与安装

**环境要求**：macOS 14.0+（Apple Silicon / Intel）与 Swift 6 命令行工具（`xcode-select --install`），无需安装完整 Xcode。

```bash
# 1. 一次性创建本地自签名证书（固定叶证书哈希锚定，重编译不会触发系统录屏 TCC 权限重置）
./scripts/setup-signing.sh

# 2. 编译 Release .app（启用 -dead_strip 与 strip -x）、逐层签名、执行架构与安全门禁并原子安装至 /Applications/SnapSeal.app
./scripts/build-app.sh --install

# 3. 启动（静默驻留后台；再次打开即可唤起设置窗）
open /Applications/SnapSeal.app
```

后续重新编译仅需执行 `./scripts/build-app.sh --install`，macOS 屏幕录制授权将持久保留。

### 运行测试与 Shift-Left 门禁
```bash
./scripts/check-no-literal-secrets.sh
swift test -Xswiftc -warnings-as-errors --disable-xctest --enable-swift-testing
./scripts/build-app.sh
./scripts/verify-architecture.sh dist/SnapSeal.app
```

---

## 模块架构

三进程隔离配合严格无环的 SwiftPM 模块依赖图（`CanvasModel`、`SessionIPC` 与 `RedactionCore` 零 UI 框架依赖，100% 可由 `swift test` 独立单测）：

```text
Contents/MacOS/SnapSeal (薄纯后台常驻宿主 — CarbonHotKeyManager, LaunchAtLoginManager, AppDelegate)
  └── SessionIPC      (定长帧 POSIX 管道 IPC、双阶段无竞态空闲握手、SessionHostController)

Contents/Helpers/SnapSealSession (短命 UI/截屏/贴图会话 — 空闲 45 秒自动回收)
  ├── SessionIPC
  ├── CaptureCore     (带 60s TTL 缓存的 SCDisplay 渐进捕屏 + CGWindowList / 异步 AX 窗口吸附)
  ├── PinBoard        (默认有界内存 PinBoardStore、GPU 加速 PinPanel、PinBoardController、PasteboardImagePromiseController、显式可选 ClosedPinArchiveStore)
  ├── CanvasRender    (失败阻断 CPU/vImage CanvasCompositor、120Hz AnnotationCanvasView、RedactionRenderCache、GPU contentsRect 放大镜、纯 AppKit FloatingToolbarPanel & HUDToastPanel)
  ├── RedactionCore   (RedactionConfigStore、SensitiveTextMatcher、VisionOCRService、VisionWorkerClient)
  └── CanvasModel     (独立裁剪 ImageBackingStore、Codable CanvasDocument、9 工具 AnnotationItem、CanvasHitTesting、CanvasUndoStack)

Contents/Helpers/SnapSealVisionWorker (独立离线 OCR 进程 — 零 AppKit/ScreenCaptureKit，空闲 45 秒自动回收)
  └── VisionEngine    (VisionInProcessBackend、VisionWorkerServer)
        └── RedactionCore / CanvasModel
```
