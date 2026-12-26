# LShot 架构与全功能技术规格说明

> **目标平台**：macOS 13.0+（Apple Silicon `arm64` & Intel `x86_64` Universal 2 原生构建）  
> **技术底座**：Swift 6.0+ · AppKit / SwiftUI · ScreenCaptureKit · Vision · AVFoundation · Metal / CoreImage  
> **多语言引擎**：内置 12 大主流语言编译期穷举词库，支持免重启零卡顿全局即时热切换  
> **网络与隐私边界**：**默认 100% 纯本地离线运行**（零外部遥测、零云端截图上传；仅当用户主动开启版本更新检测或配置第三方在线翻译 API 时，才分别请求 GitHub Releases 接口或向所选翻译服务商发送识别出的纯文本，绝不上传截图原图）

---

## 1. 核心架构决策记录（ADR 总表）

| 编号 | 决策域 | 架构方案 | 关键考量与技术收益 |
| :--- | :--- | :--- | :--- |
| **ADR-01** | 目标平台与技术底座 | **纯 macOS 原生架构**：`Swift` + `AppKit / SwiftUI` + `ScreenCaptureKit` + `Metal / CoreImage / AVFoundation` | 解锁零延迟全局选区、独立窗口捕获、无焦点 `NSPanel` 悬浮窗、系统内录音频与硬件加速编解码。 |
| **ADR-02** | 系统基线与分发模式 | **macOS 13.0+（Universal 2 双架构：`arm64` + `x86_64`）** + **非沙盒直发版（支持 Ad-hoc 签名及 Developer ID 公证）** | 按系统版本自动分层调用最优采集管线，避免沙盒限制拦截自动滚屏事件注入、全局按键回显与桌面遮罩。 |
| **ADR-03** | 云端与网络边界 | **默认 100% 纯本地离线**（无云端图床模块；可选在线翻译仅发送纯文本） | 截图、录屏、OCR 与默认 Apple 系统翻译全程端侧离线完成；用户可选配置在线翻译 API（密钥加密存于 Keychain，仅传识别文字不传原图）。 |
| **ADR-04** | 窗口截图与后期背景剥离 | **同帧双图层无损采集**（「透明独立窗口+同进程附属弹窗层」+「含真实桌面的区域合成层」） | 默认渲染可控参数化柔和窗口阴影；进入 Annotate 或从历史记录重开时，无需抠图即可 **0 误差一键切换透明底 / 原桌面底 / 渐变壁纸底**。 |
| **ADR-05** | 滚动长截图引擎 | **手动+自动滚屏双驱动** + **垂直/水平双向拼接** + **吸顶/吸底固定栏自动剥离** + **瓦片分块缓冲** | `TiledStripBuffer` 突破 GPU `16384px` 单纹理尺寸上限；支持导出单张超长 Retina 图及智能行间空白分页 PDF / 多页打印。 |
| **ADR-06** | 核心工作流与持久化 | **Quick Access 悬浮卡片 + 剪贴板双向实时同步 + 全链路非破坏性 `.lshot` 历史库** | 截完秒写剪贴板并弹出悬浮卡片（或按配置直达编辑器）；在 Annotate 编辑保存后自动刷新剪贴板与悬浮卡片；历史记录保留原始图层与矢量标注 JSON，随时二次修改。 |
| **ADR-07** | Annotate 标注与背景美化 | **全功能非破坏性矢量标注工作台 + 本地 Apple Vision 敏感信息一键智能打码** | 完整覆盖锥形/曲线箭头、步骤气泡、聚光灯、局部放大镜、边缘取色自动补白居中、向外扩画布、旋转翻转、色轮取色器、`WebP / HEIC / JPEG` 质量控制及离线密钥/邮箱/手机号自动脱敏。 |
| **ADR-08** | 录屏与 Studio 多轨架构 | **`.lshotrec` 多轨无损分离架构**（无光标纯净屏幕轨 + 摄像头轨 + 系统声轨 + 麦克风轨 + 120Hz 键鼠/光标形态边车流） | 既支持悬浮卡片 GPU 极速默认合成直出 MP4/GIF，又支持在 Studio Mode 中**无重影平滑抖动光标、无损放大高清光标、添加方向动态模糊、后期自由挪动摄像头与双音轨独立混音**。 |
| **ADR-09** | Studio 时间轴与 GIF 编码 | **多段非线性时间轴（Trim + Split & Cut + 2x~8x 局部倍速 + Smart Zoom 轨道）+ 自研高清 GIF 量化管线** | 摒弃原生低画质 `ImageIO` GIF 导出，内置自适应 255 色中位切分调色板量化 + 有界误差扩散抖动 + 帧间差分透明压缩，兼顾高清晰度与小体积。 |
| **ADR-10** | Hide Desktop 隐藏桌面图标 | **零侵入桌面层多屏遮罩架构**（位于桌面图标与桌面小组件之上、应用窗口之下） | 无需重启 `Finder`、零闪烁、崩溃安全；支持「常驻隐藏」「仅截图/录屏期间自动隐藏」及「临时替换为纯色/指定干净壁纸」。 |
| **ADR-11** | OCR 识字与 Pin 置顶贴图 | **原位截图 + 常驻 OCR 文本结果浮窗（自动写剪贴板 + 一键翻译直出）**；**Pin 贴图支持点击穿透幽灵比对模式** | OCR 自动识别多语种与二维码，自动写入剪贴板并在原截图旁弹出可滚动/划词/编辑的常驻结果窗（支持三档排版切换与一键翻译）；Pin 支持缩放、透明度与 UI 对稿点击穿透。 |
| **ADR-12** | 快捷键、协议与冲突处理 | **全套 `⌘⇧` 默认全局快捷键 + `lshot://` 自动化协议与 CLI + 按下冲突键当场弹窗阻断告警** | 启动零弹窗骚扰，设置页冲突实时标红；按下存在系统或其他进程冲突的热键瞬间立即中止捕获并弹出多语言冲突提示，引导用户精确排障。 |
| **ADR-13** | 存储落盘与空间治理 | **零桌面污染默认流 + 分级生命周期治理** | 默认仅入剪贴板与内部 History 库（拖拽或点保存才落盘，可选开启自动存盘）；支持 `{yyyy}-{MM}-{dd}` 等命名模板；图片默认保留 30 天，多轨视频原片支持配额上限或超 7 天自动归档瘦身。 |
| **ADR-14** | 跨架构无 Xcode 独立构建 | **纯 SwiftPM + 运行时 Metal 着色器编译 + 单命令多架构 `.app` / `.dmg` 打包** | 仅依赖 macOS Command Line Tools 即可完成编译、单测、Universal 2 合并、本地签名（或自动探测 Developer ID 公证）与拖拽式 DMG 制作。 |
| **ADR-15** | 12 国语言与全局即时热切换 | **内置全球 Top 12 标准语种（首装自动匹配本机语言，未命中默认 `en`）+ 免重启全界面响应式热切换 + 零漏词单测门禁** | 响应式 `LocalizationManager` 统一驱动 SwiftUI、AppKit 菜单栏 `NSMenu`、设置窗 `NSToolbar`、窗口标题、HUD、Tooltip、内置预设名与弹窗；切换语言后 **100% 即时热更新无需重启**。 |
| **ADR-16** | 原生设置窗口与零卡顿切换 | **AppKit 原生 `NSToolbar (.preference)` 顶部平铺大图标设置窗 + 原生 `NSPopUpButton` 收起后提交 + 异步 `SMAppService` 缓存** | 顶部大图标一眼展开无溢出折叠；`SMAppService` 移出主线程渲染路径，下拉菜单收起后毫秒级无感刷新全局语言与配置。 |
| **ADR-17** | Annotate 极简布局与画布手柄 | **顶部三段式紧凑工具栏 + 动态上下文属性子栏 + `B` 键背景面板 + 画布白色控制点二次变形 + 单键快捷键** | 画布箭头具备**起点/中点曲率/终点 3 手柄**（直线一拉即弯），几何图形/马赛克/聚光灯具备 **8 向白色缩放手柄**；支持 `V/A/R/F/E/L/T/P/H/C/D/M/B/K` 单字母快捷键与 `⌘D` 复制对象。 |
| **ADR-18** | 精细标注样式与安全防还原打码 | **锥形箭头 Tapered / 虚线 / 半透明高亮框 / S·M·L·XL+无级粗细 / 对象阴影 + 马赛克颗粒度与模糊度实时滑块 + 防逆向随机扰动 Secure Redact** | 绘制前或选中已有对象均可实时调节粗细、形状、圆角与脱敏强度；引入局部像素块随机置换的安全马赛克/模糊阻断逆向还原，兼容智能打码块二次调参。 |
| **ADR-19** | Quick Access 满幅悬浮小图 | **满幅纯净圆角缩略图（1px 内高光边框）+ 鼠标 Hover 渐显悬浮控件 + 外滑销毁 / 双击编辑 / 拖出自动关闭 / 四角停靠与尺寸滑块** | 静默态保持纯净无白边画面；支持按住画面直拖文件 + `Close after dragging`、在场快捷键 `⌘C/⌘S/⌘E/⌘P/Esc/⌘W` 及多图纵向堆叠队列。 |
| **ADR-20** | 采集分流与自动更新闭环 | **`⌘⇧4` 松手极速直出 vs `⌘⇧5` 驻留 8 向手柄微调 + 窗口亮蓝大图标悬停高亮 + 录屏菜单栏红点计时 `⏺ MM:SS` + GitHub Releases 自动更新** | 兼顾零多余点击的极速截图与精细化多工具综合采集，并提供带写权限预检、SHA-256 校验与后台挂载替换的应用内更新体验。 |

---

## 2. 构建工具链与多架构打包管线

### 2.1 无完整 Xcode.app 依赖的原生构建设计
- **工具链要求**：仅需安装 macOS Command Line Tools（`swift 6.0+`，内置完整 `AppKit`、`SwiftUI`、`ScreenCaptureKit`、`Vision`、`AVFoundation`、`Metal`、`CoreImage` SDK），无需安装完整 `/Applications/Xcode.app`。
- **运行时 Metal 着色器管线**：由于 Command Line Tools 不附带离线 `xcrun metal` 编译器，所有自定义 Metal 着色器（方向动态模糊、光标矢量叠加、聚光灯暗角、圆角阴影合成）统一采用 **Swift 内嵌着色器源码 + 启动期 `MTLDevice.makeLibrary(source:options:)` 运行时 GPU 编译缓存**（耗时 `< 5ms`），辅以 `CoreImage` 硬件滤镜回退。
- **独立应用标识**：采用独立 Bundle ID `com.lshot.app`、专属工程扩展名 `.lshot` / `.lshotrec` 与 `lshot://` 自动化 URL Scheme。

### 2.2 一键编译、打包与 DMG 分发结构
通过 `Package.swift` + `scripts/bundle-app.sh` + `scripts/make-dmg.sh` 完成多架构构建、资源组装与签名：
1. `scripts/bundle-app.sh release universal` 分别编译 `arm64` 与 `x86_64` Release 二进制并通过 `lipo -create` 合并为 Universal 2 胖二进制（亦支持单独构建 `arm64` 或 `x86_64`）。
2. 组装标准 macOS `.app` 应用包结构：
   ```text
   build/LShot.app/
   └── Contents/
       ├── Info.plist                 # LSUIElement=true, URL Scheme (lshot://), CFBundleLocalizations (12 语种)
       ├── PkgInfo
       ├── MacOS/
       │   ├── LShot                  # 主菜单栏应用二进制
       │   └── lshot-cli              # 独立 CLI 二进制（避免 APFS 大小写不敏感文件名冲突）
       └── Resources/
           ├── AppIcon.icns
           ├── bin/lshot              # 内置命令行自动化入口
           └── *.lproj/               # 12 大主流语种标准 .lproj 目录（驱动系统原生面板本地化）
   ```
3. `scripts/make-dmg.sh` 自动探测本机钥匙串中的 `Developer ID Application` 证书与 `notarytool` 凭据（未配置证书时自动采用 Ad-hoc 本地签名并渲染首次启动 Gatekeeper 放行提示背景），一键生成 `universal`、`arm64`、`x86_64` 三套压缩 ULFO `.dmg` 与 `.sha256` 校验文件。

---

## 3. 系统总体架构与模块拓扑

### 3.1 模块依赖分层图

```mermaid
flowchart TD
    subgraph Entry["宿主与自动化入口层"]
        App["LShotApp\n菜单栏宿主 · 窗口调度 · 权限引导 · 12语种设置中心 · 自动更新"]
        Auto["LShotAutomation\n全局默认热键 · 冲突检测与拦截告警 · lshot:// 协议路由"]
    end

    subgraph Feature["核心业务能力层"]
        Cap["LShotCapture\nAll-in-One 浮层 · 选区放大镜 · 双图层窗口 · 延时截图"]
        Scroll["LShotScrolling\n垂直/水平双向拼接 · 自动/手动滚屏 · 吸顶剥离 · 瓦片缓冲"]
        Overlay["LShotOverlay\nQuick Access 卡片栈 · Pin 穿透贴图 · Hide Desktop 桌面遮罩"]
        Annotate["LShotAnnotate\n非破坏性矢量标注 · 背景美化工作台 · Vision 智能隐私打码"]
        Rec["LShotRecording\n多轨无损采集 · 120Hz 键鼠光标采样 · 高清自适应 GIF 编码"]
        Studio["LShotStudio\nStudio 非线性时间轴 · Smart Zooms · 光标平滑重绘 · 动态模糊"]
        Intel["LShotIntelligence\n多语种 Vision OCR · 代码/段落/表格智能排版 · 原位截图翻译"]
    end

    subgraph Foundation["核心底座与硬件加速层"]
        Core["LShotCore\n12语种响应式热切换引擎 · .lshot/.lshotrec 包引擎 · 历史库与版本策略"]
        GPU["LShotGraphics\n运行时 Metal 着色器管线 · CoreImage 滤镜链 · HDR->SDR 色彩管理"]
    end

    App --> Auto
    Auto --> Cap & Scroll & Overlay & Annotate & Rec & Studio & Intel
    App --> Cap & Scroll & Overlay & Annotate & Rec & Studio & Intel
    Cap & Scroll & Overlay & Annotate & Rec & Studio & Intel --> Core
    Cap & Scroll & Annotate & Rec & Studio --> GPU
```

### 3.2 源码目录结构

```text
LShot/
├── Package.swift
├── LICENSE
├── README.md
├── docs/
│   └── SPEC.md
├── scripts/
│   ├── bundle-app.sh              # 编译打包单架构或 Universal 2 LShot.app 并执行代码签名
│   ├── make-dmg.sh                # 构建拖拽安装版 DMG（支持自动签名公证与 SHA-256 生成）
│   ├── run-dev.sh                 # 开发态一键构建并启动 LShot.app
│   └── run-tests.sh               # 运行全套自动化单元测试套件
├── Resources/
│   ├── Info.plist
│   └── LShot.entitlements
└── Sources/
    ├── LShotCore/                 # 12语种 LocalizationManager、包格式读写、存储配额治理、配置中心、命名模板、版本更新策略
    ├── LShotGraphics/             # 运行时 Metal Shader 编译器、瓦片图像缓冲、色彩空间/DPI、高清 GIF 量化编码器
    ├── LShotCapture/              # ScreenCaptureKit 截图引擎、All-in-One 浮层、双图层窗口采集、放大镜准星与权限守卫
    ├── LShotScrolling/            # 垂直/水平滚动拼接算法、吸顶检测、CGEvent 滚轮注入器、多页 PDF 导出
    ├── LShotOverlay/              # Quick Access 悬浮卡片栈、拖拽文件提供器、Pin 贴图窗、Hide Desktop 壁纸遮罩层
    ├── LShotAnnotate/             # 矢量标注画布、工具集、Background 美化面板、品牌预设、Capture History、智能隐私打码
    ├── LShotRecording/            # 多轨 SCStream/AVCapture 录制器、120Hz 键鼠与光标形态采样、摄像头/按键/涂鸦浮层
    ├── LShotStudio/               # Studio Mode 时间轴、Smart Zoom 解算器、光标平滑滤波、多轨离线合成导出
    ├── LShotIntelligence/         # Vision 多语种 OCR、代码/段落/TSV 排版分析器、离线与在线截图翻译渲染管线
    ├── LShotAutomation/           # 全局热键注册器、symbolichotkeys+CGEventTap 冲突拦截告警器、lshot:// URL 路由
    ├── LShotApp/                  # NSApplication 生命周期、菜单栏控制、首次权限向导、偏好设置窗口、GitHub 自动更新器
    ├── LShotCLI/                  # `lshot` 纯 Foundation 零开销命令行工具
    └── LShotTestsRunner/          # 全模块自动化单元测试运行器
```

---

## 4. 非破坏性工程包格式规范（`.lshot` & `.lshotrec`）

### 4.1 `.lshot` 图像与标注工程包（Directory Bundle）
每次截图自动在 `~/Library/Application Support/LShot/History/Captures/<UUID>.lshot/` 生成，支持随时二次编辑与单独导出为 `.lshot` 文件：

```text
<CaptureID>.lshot/
├── manifest.json          # 版本号、捕获时间、来源应用 BundleID/窗口标题、显示器 Scale(@2x)/色彩空间、图像尺寸
├── composite.png          # 原始屏幕合成底图（窗口模式下为带真实桌面环境的区域底图；长截图模式下为合并图或 tiles/）
├── window_isolated.png    # [仅窗口模式存在] 带真 Alpha 透明通道的独立窗口+同进程附属子菜单无损图层
├── tiles/                 # [仅超长滚动截图 >16384px 存在] tile_000.png, tile_001.png ... 分块瓦片原图
├── annotations.json       # 非破坏性矢量标注树 + 裁剪框/画布扩展参数 + 旋转翻转状态 + 背景美化/阴影参数
└── preview_thumb.jpg      # 供 Capture History 与 Quick Access 极速加载的缩略图缓存
```

### 4.2 `.lshotrec` 多轨录屏与 Studio 工程包（Directory Bundle）
每次录屏在 `~/Library/Application Support/LShot/History/Recordings/<UUID>.lshotrec/` 生成：

```text
<RecordingID>.lshotrec/
├── manifest.json          # 帧率(30/60fps)、逻辑分辨率、物理像素比、时长、录制区域坐标、音频通道清单
├── screen_clean.mov       # `showsCursor = false` 的无光标纯净高码率 HEVC 屏幕视频轨
├── webcam.mov             # [可选] 独立同步采集的原始摄像头视频轨（不含圆角裁切，支持后期重排形状/位置/开关）
├── audio_system.m4a       # [可选] 独立系统内录无损时间轴对齐音轨
├── audio_mic.m4a          # [可选] 独立麦克风音轨
├── telemetry.jsonl        # 120Hz 高频采样流：时间戳、归一化光标坐标、点击按下/抬起、滚轮增量、光标纹理 ID、按键组合事件
├── cursors/               # 录制期间捕获的系统真实光标高清矢量/位图快照（箭头、I-Beam、手型指针、拖拽光标等）
├── studio_project.json    # Studio Mode 非线性编辑状态：切片片段表(cuts/speed)、Smart Zoom 关键帧、光标缩放/平滑度/动态模糊强度、背景圆角画幅参数、双音轨增益
└── quick_export.mp4       # 按需生成的默认合成成片缓存（当多轨原片超 7 天触发空间回收时，可仅保留此成片与缩略图）
```

---

## 5. 八大子系统全量功能与技术规格

### 5.1 截图采集引擎（`LShotCapture`）
1. **`⌘⇧4` 极速直出与 `⌘⇧5` All-in-One 驻留微调双模式分流**：
   - 触发瞬间通过 `SCShareableContent` 冻结所有显示器当前帧作为零延迟选区底图（启动期后台预热 `ScreenCaptureKit` + 非激活 `NSPanel` 叠加层 + `acceptsFirstMouse` + 局部脏区重绘，消除首次点击时的应用激活或空间切换卡顿；设置中可开关“截图时冻结屏幕”）。
   - **`⌘⇧4`（Capture Area 极速选区）**：拖拽拉框**松开鼠标左键立即完成捕获**；拖拽前按 `Space` 秒切窗口捕获模式，拖拽中按住 `Space` 平移选区框。
   - **`⌘⇧5`（All-in-One 综合模式 —— 职责分离、零按钮重叠、底部栏可显隐）**：
     - **屏幕底部主胶囊栏只负责「捕获范围与全局前置选项」**（可在「设置 → 通用 → All-in-One」中开关「显示底部栏」）：左侧提供 `区域`、`窗口 (Space)`、`全屏`、`上次选区`；右侧提供 `宽高比例锁定`（恒定槽位宽度）、`延时自拍 (3s/5s/10s)`、`包含光标` 与 `关闭 (Esc)`。
     - **截图完成后流向可配**：「设置 → 通用」支持切换「截图完成后 → 显示悬浮窗（Quick Access）/ 直接打开图片编辑（Annotate）」。
     - **框选松手后驻留 8 向白色缩放手柄，所有功能动作统一收敛于「选区下方工具栏」**：依次提供 `确认截图 (↩)`、`标注`、`贴图`、`长截图`、`屏幕录制`、`录制 GIF`、`提取文字 (OCR)`、`截图翻译` 与 `手输精确宽高`，全部图标按钮均配备高于屏幕保护层级的即时气泡 `LShotTooltip`。
   - **独立 GPU 准星与放大镜子层（零残影）**：十字准星（独立 1pt `CALayer`）与像素放大镜（独立 `MagnifierLoupeOverlayView`）脱离全屏底图画布，随光标通过 CoreAnimation 无动画位移并在多显示器间自动显隐。
2. **选区截图（Capture Area）精准操控**：
   - **像素级放大镜**：光标旁跟随高清像素网格放大镜，实时显示宽高、坐标及 `HEX / RGB` 色值（按 `C` 键直接复制色值）。
   - **十字准星与键盘微调**：可选十字参考线与全截图 `1px` 内边框开关；支持**方向键 `1px` 微调**、`Shift + 方向键` `10px` 微调、按住 `Shift` 等比缩放、按住 `Option` 中心对称缩放、`Return` 确认、`Esc` 或鼠标右键取消。
   - **Capture Previous Area**：记忆最近一次选区的显示器与矩形坐标，一键复拍相同区域。
3. **可后期去背景的双图层窗口截图（Capture Window）**：
   - **悬停视觉高亮**：鼠标悬停目标窗口时，在窗口矩形上覆盖清透亮蓝半透明圆角高亮层，并在窗口正中央浮现**目标应用高清大图标（`64×64pt`）+ 应用名与窗口尺寸胶囊**（按住 `Option` 时胶囊实时提示“不含窗口阴影”）；自动识别同 `pid` 上层浮动 `NSPopUpMenuWindowLevel` / Sheet / Popover 子窗口并纳入边界。
   - 按下快门同帧采集两套图层：
     1. 剥离系统硬阴影保留纯净 Alpha 窗口内容与附属菜单层，存入 `window_isolated.png`。
     2. 窗口外接扩展区域（预留环境边距）的完整屏幕合成画面，存入 `composite.png`。
   - **修饰键与后期切换**：默认输出“独立透明窗口 + 参数化柔和阴影”；按住 `Option` 点击一键省略阴影；进入 Annotate 后随时可在 **「透明底 / 原生真实桌面底 / 预设渐变壁纸底」** 三态间无损切换。
4. **全屏截图与延时截图（Fullscreen & Self-Timer）**：
   - 支持当前光标所在屏幕一键全屏或捕获指定显示器。
   - Self-Timer 支持 `3s / 5s / 10s`，倒计时期间释放鼠标控制权以便用户展开多级悬停菜单/Tooltip，捕获前一刻自动隐藏倒计时胶囊并在倒计时结束时自动落图。
5. **Retina 与 HDR 色彩保真**：
   - 自动写入 `@2x` Retina `144 DPI` 元数据（粘贴至各类文档、即时通讯软件与富文本编辑器时保持 `1x` 逻辑尺寸同时拥有 `2x` 视网膜锐度；设置中可选自动降采样为 `1x`）。
   - XDR 显示器默认执行精准 `Display P3 / sRGB` SDR 色调映射，避免 HDR 屏幕截图发白过曝。

### 5.2 双向滚动长截图引擎（`LShotScrolling`）
1. **选区与双向模式**：
   - 框选目标滚动容器后进入实时拼接 HUD，支持切换 **垂直长截图（Vertical）** 与 **水平长截图（Horizontal，适配宽表格/看板/时间轴）**。
2. **双驱动滚屏**：
   - **Auto-Scroll 自动滚屏**：向选区中心底层窗口定点注入平滑像素级 `CGEvent(scrollWheelEvent2Source: units: .pixel)`，支持慢/中/快三档速度，到底部或连续多帧无位移自动停机。
   - **Manual Scroll 手动滚屏**：不注入任何事件，直接以 `30~60fps` 监听选区画面变化并实时拼接（兼容嵌套网页、虚拟机及特殊自绘滚动控件）。
3. **吸顶/吸底悬浮栏剥离与条带配准算法**：
   - 通过连续帧首尾静态像素掩码差分，自动锁定并裁除固定不动的 **Sticky Header（吸顶导航栏）** 与 **Sticky Footer（吸底悬浮栏）**。
   - 采用降采样灰度梯度一维投影 + 局部块 NCC（归一化互相关）配准，遇到滚动过快或反向时在实时预览栏即时给出减速提示。
4. **超长瓦片缓冲与多页导出**：
   - 拼接结果写入 `TiledStripBuffer`（每块高度 `4096px`），突破 Metal `16384px` 纹理上限，支持 `50,000px+` 超长图。
   - 支持导出单张完整 `PNG / JPEG / WebP / HEIC`，或按 `A4 / Letter` 比例智能寻找行间空白处分页导出多页 `PDF`。

### 5.3 Quick Access 悬浮小图、Pin 贴图与隐藏桌面（`LShotOverlay`）
1. **Quick Access Overlay（四角停靠满幅悬浮小图）**：
   - **无焦点系统级窗口**：采用 `NSPanel`（`.nonactivatingPanel` + `.canJoinAllSpaces` + `.fullScreenAuxiliary`），不抢夺当前输入焦点；设置页支持自定义**停靠屏幕四角（默认左下角）**与**小图缩放尺寸滑块（`180pt ~ 360pt`，默认 `200pt`）**。
   - **满幅纯净视觉与 Hover 悬浮控件**：
     - **静默态**：无白边满幅圆角预览缩略图（配 `1px` 半透明内高光描边与悬浮阴影；视频/GIF 右下角显示时长徽章）。
     - **悬停态（Hover）**：平滑渐显底部暗色渐变遮罩与毛玻璃操作按钮（`标注 / Studio`、`置顶 Pin`、`复制`、`保存`、`⋯ 更多 [提取文字 / 翻译 / 系统分享 / 另存为]`）及左上角圆形关闭按钮。
   - **手势与快捷键**：
     - **按住画面直拖文件 + 拖出后自动关闭**：按住小图任意非按钮区域向外拖拽即刻生成真实临时文件，可直接拖入即时通讯软件、协作工具、`Finder` 或浏览器，支持 `Close after dragging` 开关。
     - **外滑销毁与双击编辑**：支持向屏幕外侧轻扫滑出关闭（压入 `Restore Recently Closed` 恢复栈）；双击画面直达 Annotate 或 Studio Mode。
     - **在场快捷键**：悬停或聚焦时响应 `⌘C`（复制）、`⌘S`（保存）、`⌘E`（打开编辑）、`⌘P`（置顶贴图）、`Return`（保存并关闭）、`Esc / ⌘W`（关闭）。
   - **双向联动**：截图完成默认同步写入系统剪贴板；从卡片进入 Annotate 修改完成后自动刷新剪贴板与在场悬浮小图。
2. **Pin Screenshot（置顶贴图与幽灵比对模式）**：
   - 支持将任意截图或剪贴板图片置顶钉在屏幕上，支持滚轮/捏合缩放（`20% ~ 400%`）与透明度调节（`10% ~ 100%`）。
   - **幽灵点击穿透模式（Click-Through Lock）**：锁定后 `ignoresMouseEvents = true`，鼠标点击直接穿透至下方 IDE 或浏览器用于 UI 像素走查对稿；按住 `Option` 悬停可随时临时唤醒移动或关闭。
3. **Hide Desktop Icons & Widgets（零侵入隐藏桌面图标）**：
   - 为每块已连接显示器在 `CGWindowLevelForKey(.desktopIconWindow) + 1` 挂载无焦点遮罩窗，支持「同步系统壁纸 / 纯色背景 / 指定干净壁纸」三种填充源与「常驻开关 / 仅捕获与录屏期间自动隐藏」两种触发策略。

### 5.4 Annotate 标注与背景美化工作台（`LShotAnnotate`）
1. **三段式紧凑顶部工具栏布局（零右侧常驻宽边栏）**：
   - **左区（交付动作）**：`Done`、拆分式 `Copy | ▾`（左侧点击或 `⌘C` 仅复制；右侧下拉或 `⌘⇧C` 复制到剪贴板并立即关闭编辑器）、`Save / Save As`（含格式选择与 `JPEG` 质量体积预估）、`Pin`。
   - **中区（核心工具组）**：`Crop & Expand [K]`、`Background [B]`、`Select/Move [V]`、`Arrow [A]`、`Rectangle [R] / Filled [F] / Ellipse [E] / Line [L]`、`Text [T]`、`Pixelate & Blur [P]`、`Spotlight [H]`、`Step Counter [C]`、`Pencil [D] / Highlighter [M]`、`Magnifier Loupe`、`Sticker Image` 及 `Smart Privacy Redact`（离线智能隐私打码）。
   - **右区（样式、对象与历史 —— 固定宽度防跳动）**：当前颜色圆点（色轮/HEX/吸管与收藏色板）、旋转/翻转菜单 ｜ 复制对象（`⌘D`）与删除（`Delete`）常驻按钮 ｜ `Undo / Redo`（`⌘Z` / `⌘⇧Z`）。打开编辑器默认选中「选择（`V`）」工具防误触。
   - **动态上下文二级属性条**：激活绘制工具或点选任意已有标注对象时，顶部工具栏下方滑出水平属性条，实时调节形状变体、粗细、圆角、阴影、文字底框或马赛克/模糊强度；按 `B` 键按需展开背景美化抽屉。
2. **画布白色控制点二次变形、缩放工作台与单键快捷键**：
   - **几何控制手柄**：箭头/直线具备**起点、中点曲率（直线一拉即变平滑贝塞尔曲线，双击恢复直线）、终点** 3 个白色控制手柄；几何图形、打码区、聚光灯与贴图具备 **8 向白色缩放手柄**；步骤气泡支持独立拖拽指向尾巴。
   - **画布缩放与漫游**：支持右下角缩放胶囊（`10% ~ 800%` 预设、`适应窗口 ⌘0`、`适应宽度`、`实际大小 100% ⌘1`）、`⌘ + 滚轮` 指针锚点缩放、选择工具空白处抓手拖拽平移、`Space + 拖拽` 平移与双向自适应叠加滚动条。
   - **单键与修饰快捷键**：`V/A/R/F/E/L/T/P/H/C/D/M/B/K` 单键切工具，`` ` `` / `+`（或 `[` / `]`）调粗细或字号，方向键 `1px` / `Shift+方向键` `10px` 微调。
3. **精细标注样式与防逆向安全脱敏**：
   - **箭头与线条**：支持锥形箭头（Tapered Arrow）、经典直线箭头、曲线箭头、双向箭头，以及实线/虚线/点线、`S / M / L / XL` 四档与 `1pt ~ 24pt` 无级粗细及对象立体阴影。
   - **标记区域与聚光灯**：支持可调圆角矩形（`0pt ~ 36pt`）、实心块、18% 柔光半透明高亮框、椭圆及多选区聚光灯（`25% ~ 85%` 背景暗度滑块）。
   - **马赛克与模糊脱敏**：支持标准像素马赛克、**防逆向安全马赛克（Secure Pixelate：注入局部像素块随机置换扰动）**、平滑/安全模糊与纯色遮盖；支持 `10% ~ 100%` 实时无级滑块二次调参（兼容 Apple Vision 智能识别出的邮箱/手机号/API Key/IPv4/证件号打码图层），画布内常驻显示仅编辑态可见的辅助虚线边界。
   - **步骤气泡回收池**：`1,2,3...` 与 `A,B,C...` 独立编号池，删除编号自动回收复用最小空缺号，支持一键重置并可 `⌘Z` 撤销。
4. **Background Tool 背景美化与品牌预设**：
   - 支持窗口截图三态切换（原桌面 / 纯透明 / 美化背景）、16 款内置渐变、纯色与自定义壁纸、`Padding`、`Corner Radius`、`Shadow`、`Auto-Balance` 边缘取色自动补白居中、画幅比例预设及 `Brand Presets` 个人预设存取。

### 5.5 多轨屏幕录制引擎（`LShotRecording`）
1. **录制准备 HUD 与采集范围**：
   - 支持自定义选区（含 `1080p` / `4K` / `9:16` 预设）、单应用独立窗口录制与全屏录制；录制前可配置系统内录音频、麦克风设备与实时电平、摄像头画中画、点击高亮、快捷键回显、帧率（`30fps / 60fps`）与倒计时。
2. **多轨无损分离同步写入（`.lshotrec`）**：
   - 共享 `CMClockGetHostTimeClock()` 主时钟同步写入无光标纯净 HEVC `screen_clean.mov`、独立 `audio_system.m4a`、独立 `audio_mic.m4a`、独立 `webcam.mov` 以及 120Hz `telemetry.jsonl` 键鼠/光标纹理快照边车流（自动排除 LShot 自身控制条、选区呼吸框与摄像头预览窗）。
   - 录制激活期间，系统菜单栏图标实时切换为红色计时停止按钮（`⏺ MM:SS` / `⏸ MM:SS`），支持暂停续录与屏幕实时自动消隐涂鸦画笔。
3. **快速合成与自研高清 GIF 编码器（`LShotGIFEncoder`）**：
   - 录制完成后既可从悬浮卡片极速渲染导出 `MP4 / GIF`，也可一键进入 Studio Mode 精修；自研 GIF 编码器采用自适应 255 色中位切分量化 + 有界 Floyd-Steinberg 抖动 + 帧间包围盒透明差分压缩。

### 5.6 Studio Mode 非线性视频编辑器（`LShotStudio`）
1. **Smart Zooms 智能镜头**：自动分析点击簇与输入焦点生成弹簧缓动缩放片段，支持逐段切换 `Follow Cursor`（死区平滑跟随光标）与 `Manual`（手动拖拽取景框）并调节 `1.2x ~ 3.0x` 倍率。
2. **无重影光标平滑与点击动效**：基于无光标底片与 Catmull-Rom 样条 + 临界阻尼滤波重绘高清光标（`1.0x ~ 3.0x` 无损放大、静止自动淡出、点击波纹微动效）。
3. **Cinematic Motion Blur 方向动态模糊**：运行时 Metal 着色器基于镜头平移缩放速度向量与光标瞬时速度向量执行多采样方向运动模糊（`Off / Subtle / Balanced / Cinematic`）。
4. **画布重排与多段非线性剪辑**：支持后期调整背景壁纸/圆角/画幅比例（`原始 / 16:9 / 1:1 / 9:16 / 4:3`）、摄像头画中画位置与形状、按键胶囊增删，以及多轨波形时间轴上的 `Trim`、`Split & Cut` 多段切片删除、`2x ~ 8x` 局部倍速快进与双音轨独立增益混音，通过硬件 `VideoToolbox` 高速导出。

### 5.7 OCR 智能识字、二维码与原位截图翻译引擎（`LShotIntelligence`）
1. **离线多语种识别与三态排版还原**：
   - 基于 `VNRecognizeTextRequest`（`.accurate` 精度，自动多语种检测）与 `VNDetectBarcodesRequest` 离线识别文字与二维码。
   - 基于文本框几何缩进与列间距聚类自动还原为 **代码块（保留缩进换行）**、**自然段落（智能合并行尾硬断行）** 与 **表格 `TSV`（可直接粘贴至电子表格或文档工具）**。
2. **常驻「OCR 文本结果浮窗」**：
   - 框选松手后自动将推荐排版文本写入剪贴板，并在原截图旁弹出可联动移动的常驻结果窗：支持三档排版实时切换、多行自由编辑与划词、二维码快捷操作、一键复制全部关闭及窗内直接翻译。
3. **原位截图翻译（Capture & Translate）**：
   - 支持全局快捷键 `⌘⇧1`、菜单栏、All-in-One 动作栏、Quick Access 更多菜单及 `lshot://capture-translate`（与 `lshot capture-translate --filepath`）全入口触发。
   - **原位背景采样重绘 + 对照侧边栏**：采样每段外环背景色抹除原文，按背景亮度选取高对比文字色并二分拟合字号原位回填译文；支持**按住空格键**实时对比原图；右侧附着对照面板支持目标语种与引擎切换、单段/全文复制、译图复制保存与一键转置顶贴图。
   - **离线优先与可选在线引擎**：默认采用 Apple 系统级纯离线翻译（macOS 15+ `Translation.framework`）；设置页可选配用户自备 Keychain 密钥的 **DeepL / Google 翻译 / 百度翻译 / 腾讯翻译 / OpenAI 兼容大模型**（严格仅发送识别出的纯文本，绝不上传截图原图）。

### 5.8 历史记录、自动化协议、偏好设置与版本更新（`LShotApp` & `LShotAutomation`）
1. **Capture History 与分级存储治理**：
   - 支持按类型筛选与关键词检索历史捕获，点击「编辑」无损恢复 `.lshot` 双图层矢量标注或 `.lshotrec` 多轨工程；默认零桌面落盘污染，支持截图 30 天保留与录屏多轨原片 7 天归档瘦身 / 配额上限回收。
2. **12 大主流语言免重启热切换（`LocalizationManager`）**：
   - 覆盖 `en`（默认兜底）、`zh-Hans`、`zh-Hant`、`ja`、`ko`、`es`、`fr`、`de`、`pt`、`ru`、`it`、`tr`；由 `LShotLocalizationTests` 强制校验 100% Key 对齐、非空与格式化占位符签名一致。
3. **全局默认快捷键矩阵与冲突当场阻断告警**：

   | 功能动作 | 出厂默认快捷键 | 说明 |
   | :--- | :--- | :--- |
   | 截图翻译 (Capture & Translate) | `⌘⇧1` | 原位译图覆盖渲染与双语对照侧边栏 |
   | OCR 识字 (Capture Text) | `⌘⇧2` | 离线多语种识字、二维码提取与常驻文本浮窗 |
   | 全屏截图 (Capture Fullscreen) | `⌘⇧3` | 一键捕获当前显示器全屏画面 |
   | 选区 / 窗口截图 (Capture Area / Window) | `⌘⇧4` | 松手极速直出；选区前按 `Space` 秒切窗口捕获 |
   | All-in-One 综合模式 | `⌘⇧5` | 驻留 8 向手柄微调与全功能动作工具栏 |
   | 上次选区 (Capture Previous Area) | `⌘⇧6` | 一键复拍上一次选区范围 |
   | 滚动长截图 (Scrolling Capture) | `⌘⇧7` | 垂直 / 水平双向自动或手动滚动拼接 |
   | 延时截图 (Self-Timer) | `⌘⇧8` | 倒计时结束后自动捕获悬停态画面 |
   | 屏幕录制 (Record Screen) | `⌘⇧9` | 启动多轨无损录屏准备 HUD |
   | 录制 GIF (Record GIF) | `⌘⇧0` | 以高清 GIF 导出模式启动录屏 HUD |

   - 设置页同时提供 `Pin from Clipboard`、`Annotate from Clipboard`、`Open Capture History`、`Toggle Desktop Icons`、`Restore Recently Closed` 等扩展槽位，全部支持自由改键或清空。
   - **双源冲突检测与按键阻断**：结合 `com.apple.symbolichotkeys.plist` 解析与 Carbon `RegisterEventHotKey` 状态码检测系统或其他运行中软件抢占；按下冲突热键瞬间由 `CGEventTap` 拦截并弹出当前语言的排障引导弹窗。
4. **`lshot://` URL Scheme API 与 `lshot` CLI**：
   - `Info.plist` 声明 `lshot://` 协议，配合内置 `lshot` 命令行工具，支持第三方自动化启动器、macOS 快捷指令（Shortcuts）与 Shell 脚本无头调用：
     - `lshot://all-in-one`
     - `lshot://capture-area` / `lshot://capture-previous-area` / `lshot://capture-window` / `lshot://capture-fullscreen` / `lshot://self-timer`
     - `lshot://scrolling-capture` / `lshot://record-screen` / `lshot://record-gif`
     - `lshot://capture-text` / `lshot://capture-translate`
     - `lshot://pin` / `lshot://open-annotate` / `lshot://open-studio` / `lshot://open-history`
     - `lshot://toggle-desktop-icons` / `lshot://hide-desktop-icons` / `lshot://show-desktop-icons`
     - `lshot://restore-recently-closed` / `lshot://open-settings`
   - 支持查询参数：`action=copy|save|annotate|pin`、`filepath=`、`x=&y=&width=&height=`、`display=`、`delay=`、`linebreaks=true|false`。
5. **GitHub Releases 自动与手动更新器（`AppUpdateManager`）**：
   - 支持启动期与后台每 24 小时静默检测新版本（可在「设置 → 通用」开关自动检测，或通过菜单栏 / 设置页手动检查更新）。
   - 根据本机 CPU 架构智能优先匹配最优架构或 `universal` DMG 资产，内置下载前目标安装目录写权限预检与系统管理员授权提权、实时下载进度展示、`.sha256` 完整性校验、后台无干扰挂载 DMG 覆盖安装并自动重启新版本。
