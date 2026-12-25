# SnapSeal — 原生 macOS 轻量截屏、贴图、矢量标注与本地智能脱敏设计规格

- **日期**：2026-12-25
- **项目路径**：`/Users/van_xq/Projects/SnapSeal`
- **目标平台**：macOS 14.0+（本机验证环境：macOS 27.3.1 arm64，Apple Swift 6.4.4 CommandLineTools）
- **构建方式**：纯 SwiftPM + AppKit 核心 + 局部 SwiftUI（零 Xcode 工程依赖、零第三方运行时、零联网权限）

---

## 1. 产品定位与非目标（YAGNI 边界）

### 核心定位
**SnapSeal** 融合 **Shottr 的原生极速轻量** 与 **Snipaste 的神级贴图体验**，并补齐两者共同缺失的 **全矢量可二次编辑标注面板** 与 **纯离线本地语义智能脱敏打码**：

1. **极致轻快、零打扰**：常驻菜单栏内存目标 `20–35 MB`，App 包体 `< 5 MB`；**不申请任何网络权限**，无遥测、无订阅、无求捐赠弹窗、无自动更新弹窗。
2. **Snipaste 级贴图**：`⌥V` 剪贴板图文直贴、截屏选区直贴、滚轮缩放、透明调节、鼠标穿透、双击折叠、跨全屏 Space 悬浮置顶，以及**贴图原地按 `E` 继续二次编辑**。
3. **默认自动窗口吸附**：按下 `⌥C` 立刻进入全屏冻结帧 + 窗口高亮自动吸附（无需像 Shottr 按空格），单击选中窗口、拖拽无缝切为自由框选。
4. **轻松全矢量标注**：9 个高频核心标注工具，全部对象支持二次拖拽、缩放、改属性、`Delete` 删除与无限撤销/重做。
5. **本地一键智能脱敏（一等公民）**：选区落定后后台静默跑 Apple `Vision` OCR（~80–180 ms），检出敏感信息亮起 `🔒 N` 角标，按 `R` 精准子串级打码（每个脱敏块均为独立可删改矢量对象）；高危凭据未打码复制前轻提醒一次，从源头杜绝泄密。

### 明确非目标（刻意不做）
- 不做视频录屏、GIF 动图录制与剪辑；
- 不做滚动长截屏拼接；
- 不做云端图床、账号同步、分享链接；
- 不做花哨营销海报美化壳（保持生产力工具克制感）。

---

## 2. 架构总览与模块边界

### 2.1 架构核心不变式
1. **单一真源文档模型**：截屏选区编辑器与桌面悬浮贴图窗口共用同一个 `CanvasDocument`。贴图绝不提前栅格化（flatten），仅在复制到剪贴板或导出文件时合成最终位图；因此贴图随时可无损继续二次编辑、补打码或删掉误打码块。
2. **原图像素坐标系（Image Pixel Space）**：所有 `AnnotationItem`、脱敏块与裁剪边界均存储在原图整数/浮点像素坐标系（原点左上角，单位为捕获位图的真实物理像素）。视图显示时按 `viewportZoom / backingScaleFactor` 投影。从结构上消除三屏不同 HiDPI（1x/2x/3x）混用时的选区漂移、贴图跳尺寸与标注发虚。
3. **严格无环模块分层**：核心算法与数据模型（`CanvasModel`、`RedactionCore`）零 AppKit/UI 依赖，可 100% 通过 `swift test` 离线单元测试。

### 2.2 模块划分与依赖 DAG

```text
AppShell (菜单栏、全局热键 Carbon、偏好设置、启动协调)
  ├── CaptureCore   (ScreenCaptureKit 多屏冻结截帧 + CGWindowList/AX 窗口吸附)
  ├── PinBoard      (NSPanel 贴图窗口管理、缩放/透明/穿透/折叠/原地编辑切换)
  ├── CanvasRender  (AppKit 120Hz 选区遮罩、矢量交互视图、CoreImage/CG 导出器、SwiftUI 悬浮栏)
  │     ├── CanvasModel    (纯 Swift: CanvasDocument、9 类矢量图元、命中测试、Undo 栈、坐标变换)
  │     └── RedactionCore  (纯 Swift + Vision: OCR 子串定位、三级敏感规则引擎、用户 JSON 规则)
  └── CanvasModel / RedactionCore
```

| 模块 | 职责 | 外部依赖 | 可测性 |
|---|---|---|---|
| `CanvasModel` | `CanvasDocument`、矢量图元、命中测试、序号重排、不可变命令栈（Undo/Redo）、`PixelRect`/`ViewportTransform` | 仅 `Foundation` + `CoreGraphics` 几何类型 | 100% 纯 `swift test` |
| `RedactionCore` | 敏感信息匹配引擎（High/Medium/User + Allowlist）、JSON 规则解析与容错、Apple `Vision` 子串坐标桥接、背景中位色采样算法 | `Foundation` + `Vision` + `CoreGraphics` | 规则引擎 100% 纯 `swift test`，Vision 管线支持离屏测试图片单测 |
| `CaptureCore` | 按显示器独立抓取原生 `CGImage` + `backingScaleFactor`；`CGWindowList` Z 序窗口吸附（<1ms）+ 可选 `AXUIElement` 子控件吸附 | `ScreenCaptureKit` + `CoreGraphics` + `ApplicationServices` | 窗口命中与坐标系映射算法可单测 |
| `CanvasRender` | 全屏冻结遮罩、像素放大镜、矢量交互画布 `NSView`、悬浮 SwiftUI 工具胶囊、CoreImage 离屏渲染与合成导出 | `AppKit` + `SwiftUI` + `CoreImage` + `CanvasModel` + `RedactionCore` | 离屏合成输出像素级回归单测 |
| `PinBoard` | 无边框 `nonactivatingPanel` 贴图管理、剪贴板图文/色值转贴图、缩放/透明/穿透/折叠/撤销关闭、贴图原地切入编辑态 | `AppKit` + `CanvasRender` + `CanvasModel` | 贴图状态机与布局边界可单测 |
| `AppShell` | `NSStatusItem` 菜单栏、Carbon `RegisterEventHotKey` 全局热键、无弹窗设置窗口、权限引导页 | `AppKit` + `Carbon` + 上述模块 | 启动/配置加载可单测 |

---

## 3. 数据模型设计

### 3.1 `CanvasDocument`（单一真源）
```swift
public struct CanvasDocument: Sendable, Equatable {
    public let id: UUID
    public let baseImageSize: CGSize        // 原图物理像素宽高
    public let baseScaleFactor: CGFloat     // 捕获屏幕的 backingScaleFactor (1.0 / 2.0)
    public var items: [AnnotationItem]      // 按绘制 Z 序排列的矢量对象
    public var selectedItemID: UUID?
    public var redactionCandidates: [RedactionCandidate] // 后台检出但尚未转成矢量块的候选
}
```
注：原始 `CGImage` 由不可变 `ImageBackingStore` 持有，与值类型的 `CanvasDocument` 分离；Undo/Redo 栈仅存储轻量 `CanvasDocument` 矢量快照（每个快照仅数 KB，**无限撤销几乎零内存开销**），绝不复制位图。

### 3.2 `AnnotationItem`（9 类工具统一矢量表示）
每条图元拥有唯一 `id: UUID`、`style: StrokeStyle`（颜色、线宽、填充/样式开关）与图像像素坐标：
1. `rectangle(rect: CGRect, cornerRadius: CGFloat, filled: Bool)`
2. `ellipse(rect: CGRect, filled: Bool)`
3. `arrow(start: CGPoint, control: CGPoint?, end: CGPoint)` — `control == nil` 为直箭头；拖拽中点手柄写入 `control` 即平滑变为二次贝塞尔曲线箭头。
4. `stepBadge(center: CGPoint, tail: CGPoint?, number: Int)` — 自动递增序号 ①②③；删除任意序号后自动按创建序重排剩余编号。
5. `highlighter(points: [CGPoint], width: CGFloat)` — 合成时使用 `.multiply` 混合模式不遮底字；按 `Shift` 约束为水平直线段。
6. `text(origin: CGPoint, content: String, fontSize: CGFloat, capsuleBackground: Bool)` — 支持清晰胶囊底或纯字描边，双击原地进入 `NSTextView` 编辑。
7. `spotlight(rect: CGRect, dimOpacity: CGFloat)` — 聚光灯：选定区域保持原亮度，区域外统一叠加柔和暗色遮罩（多个聚光灯支持联合镂空）。
8. `loupe(sourceCenter: CGPoint, displayCenter: CGPoint, radius: CGFloat, magnification: CGFloat)` — 局部圆形放大镜（默认 `2.0x`），带细边框与轻阴影。
9. `redaction(rect: CGRect, style: RedactionStyle, source: RedactionSource, severity: RedactionSeverity?)` — 手动打码（`.manual`）与自动脱敏（`.auto(ruleID:)`）完全统一为同一图元，支持 `.smartFill`（背景融合纯色）/ `.pixelate`（像素马赛克）/ `.blur`（高斯模糊）一键互切。

### 3.3 `PinItem`（贴图状态模型）
```swift
public struct PinItem {
    public let id: UUID
    public let backingStore: ImageBackingStore
    public var document: CanvasDocument     // 与编辑器共用同一模型，支持原地二次编辑
    public var zoom: CGFloat                // 0.05 ... 5.0，默认 1.0 (按逻辑点 1:1 显示)
    public var opacity: CGFloat             // 0.15 ... 1.0，默认 1.0
    public var isClickThrough: Bool         // 鼠标穿透模式
    public var isCollapsed: Bool            // 双击折叠为 48x48 缩略角标
    public var isEditing: Bool              // 按 E 原地展开悬浮标注栏进入编辑态
    public var lastFrameOnScreen: CGRect
}
```
剪贴板纯文本或 `#HEX` 颜色贴图：在创建 `PinItem` 时通过高质量 CoreGraphics 排版渲染为 2x Retina 卡片图像（深/浅色随系统自适应，支持等宽代码字体识别），从而复用同一套贴图缩放、透明、穿透、二次标注管线。

---

## 4. 完整交互与快捷键规范

### 4.1 全局热键（Carbon `RegisterEventHotKey`，无需辅助功能权限）
| 热键 | 行为 |
|---|---|
| **`⌥C`** | 启动截屏：瞬间冻结当前所有显示器画面并进入自动窗口吸附态（若当前已在截屏态，则先安全取消旧会话再重新抓帧；冻结抓帧时仅排除 SnapSeal 自身选区遮罩窗口，桌面已有贴图保留可被截取，与 Snipaste 一致） |
| **`⌥V`** | 状态路由：非截屏态时将剪贴板中的图片、纯文本/代码片段或色值直接贴为桌面悬浮图；**处于截屏选区态时直接将当前选区（连同未栅格化矢量标注）转为桌面贴图**（支持自定义改键） |

### 4.2 截屏选区与自动窗口吸附（Snipaste 手感）
1. 按下 `⌥C` 后，在每个物理显示器上创建一个与该屏 `frame` 严丝合缝的全屏冻结 `OverlayWindow`（展示刚截取的静态帧，鼠标所在屏实时响应）。
2. **默认自动窗口吸附（无需按空格）**：
   - `CaptureCore` 在按下 `⌥C` 瞬间快照当前可见窗口 Z 序列表（`CGWindowListCopyWindowInfo`，耗时 `< 1 ms`）；
   - 鼠标移动即高亮光标下方最顶层窗口边界，并在光标旁显示极简像素放大镜（显示坐标、`W×H` 与当前像素 `#HEX` 色值，按 `C` 可直接复制色值）；
   - **单击**：直接锁定当前高亮窗口为选区，弹出底部悬浮编辑胶囊；
   - **按下并拖动**：零延迟无缝转为自由框选；
   - **`Tab`**：在「顶层窗口 / 子 UI 控件（若已授辅助功能权限）/ 当前整屏」之间循环切换吸附粒度。
3. **选区落定后**：
   - 支持拖动 8 个边缘手柄或用 `方向键`（1px）/ `⇧+方向键`（10px）微调选区；
   - 立即在后台低优先级队列触发 `RedactionCore` 静默扫描。

### 4.3 编辑态快捷键（选区编辑与贴图原地编辑完全一致）
| 键位 | 功能 |
|---|---|
| `1`–`9` | 秒切工具：`1` 选择、`2` 矩形、`3` 椭圆、`4` 箭头、`5` 序号气泡、`6` 荧光笔、`7` 文字、`8` 聚光灯/放大镜（再按 `8` 在两者间切换）、`9` 手动打码 |
| **`R`** | 一键应用智能脱敏（将后台检出的全部候选转为矢量脱敏块；已应用时再按可切换高亮未脱敏项） |
| **`O`** | 本地 Apple Vision OCR 提取选区文字到剪贴板并轻提示成功 |
| **`⌥V`** 或 **`T`** | 将当前选区（保留全部未栅格化矢量标注）直接贴到桌面 |
| **`Enter`** / **`⌘C`** / 双击选区 | 合成最终位图并复制到剪贴板，结束截屏（若存在未遮盖的高危凭据则触发轻提醒） |
| **`⌘S`** | 保存 PNG（默认路径可在设置页配置，默认 `~/Desktop/SnapSeal_yyyyMMdd_HHmmss.png`） |
| **`⌘Z`** / **`⇧⌘Z`** | 无限撤销 / 重做 |
| **`Delete`** / `Backspace` | 删除当前选中的矢量对象（含任意误报的自动脱敏块） |
| **`Esc`** | 编辑态下若正在输入文字先提交/取消输入；否则取消截屏 |

### 4.4 贴图态交互与快捷键（光标悬停于贴图窗口上）
- **左键拖动**：自由拖动，跨不同 DPI 显示器时保持逻辑视觉尺寸不变、绝不突然放大或缩小 2 倍。
- **滚轮**：以鼠标位置为中心平滑缩放（`5%`–`500%`）。
- **`⌘ + 滚轮`**（或 `⇧ + 滚轮`）：调节窗口透明度（`15%`–`100%`）。
- **双击**：折叠为 `48×48 pt` 迷你缩略图 / 再次双击恢复原尺寸。
- **`E`**：**贴图原地展开悬浮编辑栏**，使用同一套 `1`–`9` / `R` / `⌘Z` 工具继续标注或修改脱敏块，按 `Enter` 或 `E` 收起编辑栏保持贴图状态。
- **`O`**：OCR 提取该贴图全部文字到剪贴板。
- **`X`**：切换鼠标穿透（穿透状态下窗口带极细虚线角标提示，菜单栏可一键「恢复所有穿透贴图」）。
- **`⌘C` / `⌘S` / `Esc`**：复制合成图 / 另存 / 关闭该贴图；全局菜单或 `⇧⌘T` 可恢复最近关闭的贴图（保留最近 10 张内存队列）。
- **窗口层级**：`NSPanel` 设为 `.nonactivatingPanel` + `.floating`（可选 `.screenSaver`）+ `collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]`，在全屏 App 与多桌面空间中均稳定悬浮且不抢占前台焦点。

---

## 5. 本地智能脱敏引擎详细设计

### 5.1 异步识别与子串级精准定位
1. 选区确认后，将选区裁剪 `CGImage` 派发至低优先级并发队列执行 `VNRecognizeTextRequest`：
   - `recognitionLevel = .accurate`
   - `recognitionLanguages = ["zh-Hans", "en-US"]`
   - **`usesLanguageCorrection = false`**（关键配置：禁用自然语言拼写纠正，避免破坏 API Key、UUID、IP 地址、内网主机名等高熵字符串）。
2. 对每一条 `VNRecognizedText` 字符串执行规则匹配，拿到 Swift `Range<String.Index>` 后，调用 `candidate.boundingBox(for: range)` 获取**精确子串归一化矩形**（Vision 左下角原点 → 转换为图像左上角像素坐标，四周自动外扩 `max(2px, 0.08 * lineHeight)` 留白防边缘漏字）。
   - 例：`Authorization: Bearer gho_aBcDeFgH123456` → 仅精准框选 `gho_aBcDeFgH123456`，前缀完整保留。
3. 选区变化或用户取消截屏时，立即取消旧任务（`Task.cancel()`），零无效 CPU 消耗。

### 5.2 三级内置规则与用户自定义配置文件

| 级别 | 默认行为 | 内置规则覆盖范围 |
|---|---|---|
| **High（高危凭据）** | 计入 `🔒 N` 角标 + **未打码复制/保存前弹 1 行轻确认条** | OpenAI (`sk-...`)、GitHub (`ghp_`/`gho_`/`ghu_`/`ghs_`/`github_pat_`)、AWS (`AKIA[0-9A-Z]{16}`)、Google (`AIza[0-9A-Za-z\-_]{35}`)、Slack (`xox[baprs]-...`)、JWT (`eyJ[A-Za-z0-9_-]+\.eyJ...`)、`Bearer <high-entropy>`、PEM 私钥头（`-----BEGIN ... PRIVATE KEY-----`）、`password`/`passwd`/`secret`/`api_key`/`token` 等号或冒号后的非空值 |
| **Medium（个人隐私）** | 计入 `🔒 N` 角标，按 `R` 一键打码（不弹复制提醒） | 邮箱地址、中国大陆 11 位手机号（带前后边界校验防误匹配订单号）、18 位身份证号（带校验位验证减少误报）、IPv4（自动排除版本号如 `v1.2.3.4` 与白名单）、IPv6、macOS 用户主目录路径段 `/Users/<username>/`（仅遮蔽 `<username>`） |
| **User（用户自定义 + 白名单）** | 从 `~/.config/snapseal/redact-rules.json` 热加载 | 支持自定义 `keywords`（精确/忽略大小写词条，如 NAS 别名、真实姓名、学号）、自定义 `regexes`（带 `severity`）、以及 `allowlist`（默认内置 `127.0.0.1`、`0.0.0.0`、`localhost`、`example.com`、`192.0.2.*`） |

#### 用户配置文件 Schema（`~/.config/snapseal/redact-rules.json`）
```json
{
  "version": 1,
  "defaultStyle": "smartFill",
  "enableHighRiskCopyGuard": true,
  "allowlist": ["127.0.0.1", "localhost", "example.com"],
  "customRules": [
    { "id": "home-nas", "label": "家庭设备", "pattern": "\\bhwnas\\.tail[a-z0-9]+\\.ts\\.net\\b", "severity": "medium", "isRegex": true },
    { "id": "real-name", "label": "自定义词", "pattern": "示例敏感词", "severity": "medium", "isRegex": false }
  ]
}
```
容错原则（Fail-open）：用户 JSON 语法损坏或某条自定义正则非法时，仅跳过该坏条目并在设置页显示可读错误提示，**绝不阻塞内置规则运行或导致 App 崩溃**。

### 5.3 三种遮挡渲染方式
1. **背景融合纯色遮盖（`smartFill`，默认）**：在脱敏矩形外扩 `2–4 px` 的上下左右 4 条边框采样像素，分别计算 R/G/B 通道中位数作为纯色填充（再圆角 `2 px` 羽化），在终端、IDE、网页、文档中视觉极其干净。
2. **像素马赛克（`pixelate`）**：`CIPixellate`，块大小随矩形高度自适应（`clamp(height * 0.28, 6, 18)`），保证任何字号下均不可逆还原。
3. **高斯模糊（`blur`）**：`CIGaussianBlur`（`radius = clamp(height * 0.32, 6, 20)`），仅裁剪到目标矩形内部防止边缘色渗出。

### 5.4 高危凭据复制前轻确认条
- 当且仅当 `document.redactionCandidates` 中存在 `severity == .high` 且尚未被任何 `AnnotationItem.redaction` 覆盖（覆盖率 `< 60%`）的候选时，用户按 `⌘C`/`Enter`/`⌘S` 会先在悬浮工具栏上方展开一行非模态轻确认条：
  `检测到 N 处高危密钥未脱敏  [一键脱敏并复制 (Enter)]  [仍直接复制 (⇧Enter)]  [取消 (Esc)]`
- 可在设置中一键关闭；普通截图或已脱敏截图**完全零弹窗**。

---

## 6. 多屏 HiDPI、权限、签名与错误处理

1. **三屏不同 HiDPI 兼容**：
   - 截屏时遍历 `SCShareableContent.displays` 与 `NSScreen.screens`，按 `CGDirectDisplayID` 精确配对，每块屏独立抓取其原生物理分辨率 `CGImage` 并绑定对应 `backingScaleFactor`；
   - 窗口吸附坐标将 CoreGraphics 全局左上角原点坐标系统一映射到目标屏幕本地点坐标系，避免副屏负坐标（位于主屏左/上方）错位；
   - 贴图拖动跨越不同缩放屏时，自动监听 `NSWindow.didChangeBackingPropertiesNotification`，重绘高分图元并保持逻辑尺寸恒定。
2. **权限最小化与零折磨签名**：
   - 必需权限仅 **1 项**：`Screen Recording`（录屏权限，首次调用时给出一步到位的系统设置跳转按钮，绝不静默卡死）；
   - 可选权限 **1 项**：`Accessibility`（仅用于开启控件级子元素吸附；未授权时自动降级为 `CGWindowList` 窗口级吸附，零弹窗骚扰）；
   - **固定本地签名打包脚本（`scripts/build-app.sh`）**：提供 `scripts/setup-signing.sh` 在登录钥匙串一次性生成固定名称的自签名代码签名证书（`SnapSeal Local CodeSign`）；之后每次 `scripts/build-app.sh` 均使用固定 Bundle ID（`com.vanxq.SnapSeal`）+ 固定证书签名并原子更新 `/Applications/SnapSeal.app`，避免每次重编触发 TCC 权限重置。
3. **无网络与隐私隔离**：
   - `Info.plist` 与 Entitlements 不声明任何网络访问权限；
   - 不持久化任何原始截图或 OCR 文本到磁盘（除非用户显式按 `⌘S` 保存）；关闭贴图清空最近队列后立即释放底层 `CGImage` 内存。

---

## 7. 测试与验收体系（Shift-Left）

1. **`CanvasModelTests`（纯 Swift `swift test`）**：
   - 1x / 2x / 3x 多屏负坐标与像素↔视图坐标往返精度误差 `< 0.5 px`；
   - 9 类矢量图元创建、移动、缩放手柄命中测试；
   - 序号气泡删除中间节点后自动重排不变式；
   - 无限 Undo/Redo 栈状态等价性（不复制底层位图）。
2. **`RedactionCoreTests`（纯 Swift `swift test`）**：
   - 25+ 类真实敏感样本覆盖（OpenAI/GitHub/AWS/JWT/Bearer/PEM/邮箱/手机号/18 位校验位身份证/IPv4/IPv6/`/Users/van_xq/`）；
   - 反例与白名单回归（版本号 `v1.2.3.4`、`127.0.0.1`、`example.com`、普通 11 位数字不误报）；
   - 子串范围提取精度（前缀 `Authorization: Bearer ` 不被吞掉）；
   - 损坏 JSON / 非法用户正则 Fail-open 容错测试；
   - 离屏合成图片 `Vision` 端到端测试（程序绘制含真实假 Key 的测试图 → 识别 → 精准覆盖 → 验证输出图目标区域已被遮蔽）。
3. **三屏真机手感验收清单（每阶段交付必跑）**：
   - 副屏（含负坐标 / 不同 HiDPI 缩放）`⌥C` 窗口吸附精准贴合、无残影、无偏移；
   - `⌥V` 剪贴板图文贴图、滚轮缩放、透明调节、鼠标穿透、全屏 Space 切换悬浮不丢；
   - 贴图按 `E` 原地补箭头 + 按 `R` 一键脱敏 + 删掉 1 个误打码块 + `⌘C` 复制验证；
   - 常驻空载内存 `< 35 MB`、连续 20 次截屏关闭后内存无持续上涨（无 `CGImage` 泄漏）。

---

## 8. 分阶段交付路线

| 里程碑 | 交付内容 | 可验证成果 |
|---|---|---|
| **M1：极速三屏截屏 + Snipaste 级贴图** | SwiftPM 工程骨架、固定签名打包脚本、菜单栏、`⌥C`/`⌥V` 全局热键、三屏 HiDPI 冻结截屏、`CGWindowList` 自动窗口吸附 + 放大镜、`NSPanel` 全功能贴图（剪贴板图文/色值、缩放、透明、穿透、折叠、跨 Space、`⇧⌘T` 恢复） | 已可替代 Snipaste 日常截屏与贴图 |
| **M2：轻松全矢量编辑面板 + 贴图原地编辑** | `CanvasModel` + `CanvasRender`（9 个工具全量落地、可弯曲箭头、序号气泡重排、聚光灯/放大镜、无限 Undo/Redo、悬浮紧凑工具胶囊、贴图按 `E` 原地继续编辑） | 编辑体验超越 Shottr 与 Snipaste |
| **M3：本地 Vision OCR + 智能脱敏闭环** | `RedactionCore`（后台异步 `Vision` 识别、子串级精准定位、三级规则 + `~/.config/snapseal/redact-rules.json` 热加载、`🔒 N` 角标与按 `R` 一键脱敏、背景融合/马赛克/模糊三样式、高危凭据复制前轻确认条、`O` 键 OCR 提取） | 完整可用正式版 v1.0 |
