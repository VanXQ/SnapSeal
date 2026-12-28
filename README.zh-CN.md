# SnapSeal

<p>
  <a href="./README.md">English</a> · <strong>简体中文</strong>
</p>

一款极速、轻量、100% 离线的原生 macOS 截图、桌面贴图、全矢量标注与本地 Apple Vision 智能脱敏工具。采用纯 SwiftPM 构建（`Swift 6` + `AppKit` + `CoreImage` + `Vision` + `ScreenCaptureKit` + `ServiceManagement`），零第三方依赖，无需打开 Xcode 工程即可编译。

- **应用体量**：签名后原生 `.app` 约 `2.6 MB`
- **极低开销**：低常驻内存、空载 `0.0%` CPU、零后台轮询
- **短命 Vision 子进程**：OCR 运行在独立 `--vision-worker` 子进程中，空闲 45 秒自动退出并 100% 归还 Vision/CoreML 内存，不污染主进程常驻占用
- **隐私零联网**：无网络权限、无遥测上报、无弹窗打扰；除非主动保存（`⌘S`），截图不落盘

---

## 核心功能

### 1. 多屏 HiDPI 瞬时截屏（`⌥C`）
- 基于缓存 `SCDisplay` 与渐进式捕获（`ScreenCaptureKit`）按原生真分辨率定格所有显示器（完整支持 1x/2x/3x 混合缩放与负坐标副屏），零弹窗动画延迟。
- `CGWindowList` 亚毫秒级窗口吸附 + 异步可选辅助功能（AX）子元素悬停吸附（按 `Tab` 在窗口 / AX 元素 / 全屏间切换）；内置 GPU `contentsRect` 1:1 像素放大镜（按 `C` 复制 `#RRGGBB`）与方向键微调（`1 px` / `⇧ 10 px`）。
- **截完自动复制**（菜单栏默认开启）：松手即通过延迟承诺控制器（`PasteboardImagePromiseController`）发布 Retina PNG 并还焦点给前一个应用；松手时**按住 `⌘`**（或在菜单栏关闭自动复制）即可直接进入矢量标注编辑器。

### 2. Snipaste 级桌面贴图（`⌥V`）
- 基于 GPU 图层的非激活悬浮 `NSPanel`，跨所有桌面空间（Space）与全屏应用常驻置顶且不抢焦点。
- 支持直接贴选区（`T` / `⌥V`，完整保留未栅格化的矢量标注图层），也支持在非截图状态下按 `⌥V` 将剪贴板图片、文本/代码片段或 `#HEX` 色卡贴到桌面。
- 跨混合 DPI 屏幕拖动保持逻辑尺寸不变；滚轮缩放（`5%–500%`）；`⌘/⇧ + 滚轮` 调透明度（`15%–100%`）；双击折叠为 `48×48 pt` 缩略图；按 `X` 开启鼠标穿透（可从菜单栏一键恢复）；`Esc` 关闭、`⇧⌘T` 撤销恢复最近 10 张贴图。
- 在任意贴图上按 **`E`** 即可原位重新进入全矢量编辑器继续二次修改。

### 3. 全矢量 9 工具标注编辑器（120Hz 分层画布）
所有标注统一存储在左上角原点的**图像像素坐标系** `CanvasDocument` 中，截图标注与贴图二次编辑共享同一文档模型，配 120Hz 分层渲染、脱敏缓存层、纯 AppKit 悬浮工具栏/HUD 及无限撤销重做栈（`⌘Z` / `⇧⌘Z`）：

| 快捷键 | 工具 / 动作 |
| :--- | :--- |
| `1` | 选择 / 移动 / 拖拽控点缩放（`Delete` 删除选中对象） |
| `2` / `3` | 矩形 / 椭圆（可切换实心填充） |
| `4` | 可弯曲二次贝塞尔箭头（拖动中点控点调节弧度） |
| `5` | 自动编号步骤徽章（①②③，删除后自动重排序号） |
| `6` | 正片叠底荧光笔（按住 `⇧` 画水平直线） |
| `7` | 行内文本（完整支持中文输入法，`⇧Enter` 换行，双击重编，可选胶囊背景） |
| `8` | 聚光灯 / 局部放大镜（再按 `8` 切换；放大镜严格不会泄漏已脱敏像素） |
| `9` | 脱敏遮罩块（`Smart` 边缘中值智能填充 / `Mosaic` 马赛克 / `Blur` 高斯模糊） |
| `R` | 一键智能脱敏全部已检出敏感信息 / 切换未遮盖高亮提示 |
| `O` | 本地 Apple Vision OCR 提取文字到剪贴板（贴图模式下自动识别合成图） |
| `T` / `⌥V` | 保留矢量图层直接贴图到桌面 |
| `⌘C` / `Enter` | 合成并复制 Retina PNG（开启防泄密守卫时对未遮盖高危凭据弹出单行提醒） |
| `⌘S` | 合成并无覆盖保存 Retina PNG 到 `~/Desktop/SnapSeal_yyyyMMdd_HHmmss.png` |

### 4. 本地 Apple Vision OCR 与智能脱敏（`RedactionCore`）
- 在自动退出的独立 `--vision-worker` 子进程内运行 `VNRecognizeTextRequest`（`.accurate`、`["zh-Hans", "en-US"]`、`usesLanguageCorrection = false`），兼顾低延迟与空载零 Vision 内存占用。
- 子串级精确边框定位：仅遮盖敏感值本身（例如 `Authorization: Bearer ` 后的凭据段或 `/Users/<username>/...` 中的用户名段），保留外围可读标签。
- **三层脱敏规则引擎**：
  - **高危凭据**（未遮盖时复制/保存前在顶部给出单行非模态确认条）：OpenAI、GitHub、AWS、Google API、Slack、JWT、Bearer Token、PEM 私钥头、键值对密钥赋值。
  - **中危个人隐私（PII）**：邮箱、中国大陆 11 位手机号、符合 GB 11643-1999 校验码的 18 位身份证号、IPv4（自动排除版本号）、IPv6、macOS `/Users/<username>/` 路径用户名段。
  - **自定义规则与白名单**：热加载 `~/.config/snapseal/redact-rules.json`（JSON 或正则语法错误时安全降级不崩溃，可在 **菜单栏 → Redaction Rules & Settings…** 查看实时诊断）。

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

### 5. 原生登录自启（`SMAppService`）与 CLI 参数
- 菜单栏内置基于 macOS 原生 `SMAppService.mainApp` 的 **Launch at Login** 开关。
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
# 1. 一次性创建本地自签名证书（固定证书锚定，重编译不会触发系统录屏 TCC 权限重置）
./scripts/setup-signing.sh

# 2. 编译 Release .app、证书签名并原子安装至 /Applications/SnapSeal.app
./scripts/build-app.sh --install

# 3. 启动
open /Applications/SnapSeal.app
```

后续重新编译仅需执行 `./scripts/build-app.sh --install`，macOS 屏幕录制授权将持久保留。

### 运行测试与安全门禁
```bash
./scripts/check-no-literal-secrets.sh
swift build -c release -Xswiftc -warnings-as-errors
swift test --disable-xctest --enable-swift-testing
```

---

## 模块架构

严格无环的 SwiftPM 模块依赖图（`CanvasModel` 与 `RedactionCore` 零 UI 框架依赖，100% 可由 `swift test` 独立单测）：

```text
SnapSealApp (CarbonHotKeyManager, StatusBarController, LaunchAtLoginManager, PermissionGuideWindow, RedactionSettingsWindow)
  ├── CaptureCore   (缓存 SCDisplay 渐进捕屏 + CGWindowList / 异步 AX 窗口吸附)
  ├── PinBoard      (PinBoardStore, GPU 加速 PinPanel, PinBoardController, ClipboardContentRenderer)
  ├── CanvasRender  (120Hz 分层 AnnotationCanvasView, RedactionRenderCache, GPU contentsRect 放大镜, PasteboardImagePromiseController, 纯 AppKit FloatingToolbarPanel & HUDToastPanel)
  ├── RedactionCore (RedactionConfigStore, SensitiveTextMatcher, VisionOCRService, 自动回收 VisionWorkerClient / VisionWorkerProtocol)
  └── CanvasModel   (独立裁剪 ImageBackingStore, CanvasDocument, 9 工具 AnnotationItem, CanvasHitTesting, CanvasUndoStack)
```
