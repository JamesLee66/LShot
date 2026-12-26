# LShot

**LShot** 是一款面向 **macOS 13.0+ (Apple Silicon `arm64` & Intel `x86_64` 双架构原生)** 的截图、长截图、智能 OCR、原位截图翻译、矢量标注美化与多轨非线性视频录制工具（默认 100% 纯本地离线运行、零云端截图上传依赖）。

- **最新安装包下载（GitHub Releases）**：
  - 通用双架构版（推荐，M 系列与 Intel 均可安装）：[LShot-0.2.0-universal.dmg](https://github.com/JamesLee66/LShot/releases/tag/v0.2.0)
  - Apple Silicon 专版（M1 / M2 / M3 / M4）：[LShot-0.2.0-arm64.dmg](https://github.com/JamesLee66/LShot/releases/tag/v0.2.0)
  - Intel 专版（`x86_64`）：[LShot-0.2.0-x86_64.dmg](https://github.com/JamesLee66/LShot/releases/tag/v0.2.0)
- **架构决策与模块协议（ADR-01 ~ ADR-16）**：[docs/SPEC.md](docs/SPEC.md)
- **开源协议**：[MIT License](LICENSE)

---

## 核心特性概览

1. **内置 12 大主流语言与免重启零卡顿热切换**
   - 内置 `en`（默认兜底）、`zh-Hans`、`zh-Hant`、`ja`、`ko`、`es`、`fr`、`de`、`pt`、`ru`、`it`、`tr` 共 12 套编译期穷举校验词库。
   - 首次启动自动匹配本机系统语言；在偏好设置切换语言后，原生下拉框零卡顿收起，菜单栏 `NSMenu`、所有打开窗口标题、悬浮 HUD、按钮 `toolTip`、相对时间与弹窗 **100% 即时热更新，无需重启应用**。
2. **全模式零延迟截图引擎与双图层窗口剥离**
   - 支持 **All-in-One 综合浮层（`⌘⇧5`，支持隐藏底部栏直出选区小工具模式）**、选区截图（GPU 硬件层无重影十字准星与像素放大镜、`C` 键快速取色、方向键 `1px / 10px` 微调、空格切窗口、定比锁定、上次选区）、全屏截图与倒计时结束自动落图的 Self-Timer 延时截图。
   - **同帧双图层无损窗口截图**：同时捕获「带透明通道的独立窗口 + 同进程弹出菜单层」与「含真实桌面的区域合成层」，后期在 Annotate 或历史记录中可随时 **0 误差一键切换原桌面 / 纯透明 / 渐变壁纸背景**。
3. **垂直 + 水平双向滚动长截图**
   - 支持手动触控板滚动与 `CGEvent` 像素滚轮自动注入双模式，自动识别剔除吸顶/吸底悬浮栏（Sticky Header/Footer）。
   - 采用 `TiledStripBuffer` 分块瓦片缓冲突破 Metal `16384px` 单纹理尺寸限制，支持导出单张超长 Retina 图及 **行间智能空白分页 PDF / 多页打印**。
4. **离线 Vision OCR 文本浮窗（`⌘⇧2`）与原位截图翻译（`⌘⇧1`）**
   - **离线 OCR**：自动识别代码缩进、正文段落与表格 TSV 结构，识别完成后直接弹出可编辑/可滚动文本浮窗，支持一键复制全部与结果内直接翻译。
   - **原位截图翻译**：原位采样背景色抹除原文并自适应字号回填译文，右侧联动展示原文/译文对照面板（支持单段复制、复制全部译文、**长按空格键实时对比原图**）。默认使用 **Apple 系统级纯离线翻译**，同时支持在设置中选配用户自备 Keychain 密钥的 DeepL、Google、百度、腾讯、OpenAI 兼容引擎。
5. **Quick Access 悬浮小图、Pin 幽灵穿透贴图与零侵入隐藏桌面**
   - 截图完成后支持「弹出悬浮小图（默认 `200pt`）」或「直接打开 Annotate 图片编辑」两种工作流切换；悬浮卡片支持多卡堆叠、直接拖出真实文件至即时通讯软件、协作工具、Finder 或浏览器，编辑保存后自动同步刷新剪贴板。
   - **Pin 置顶贴图**：支持滚轮/捏合缩放、透明度滑块与 **鼠标点击穿透（幽灵对稿模式，按住 `Option` 临时唤醒操控）**。
   - **Hide Desktop**：在桌面图标与 macOS 15 桌面小组件之上挂载零侵入背景遮罩（无需重启 Finder 零闪烁，支持同步系统壁纸 / 纯色 / 自定义干净壁纸）。
6. **Annotate 非破坏性矢量标注、长图缩放工作台与离线智能隐私打码**
   - 覆盖直线/贝塞尔曲线/双头箭头、几何框线、荧光笔、步骤序号气泡（内置编号回收池与一键重置）、富样式文本、多选区聚光灯、局部放大镜、边界可见马赛克、贴图水印、向外扩画布、旋转翻转与色轮取色器。
   - 支持 `⌘ + 滚轮` 光标锚点缩放（`10% ~ 800%`）、抓手拖拽平移与纵横叠加滚动条；左上角「复制」分体按钮支持「复制（`⌘C`）」与「复制到粘贴板并关闭（`⌘⇧C`）」。
   - **离线 Apple Vision 智能隐私打码**：一键本地识别画面中的邮箱、手机号、API Key / Token、IPv4 与证件卡号并生成马赛克图层。
   - **Background Tool & Brand Presets**：16 款内置渐变、边缘取色自动补白居中（Auto-Balance Inset）、圆角阴影、个人品牌预设，支持 `PNG`、`JPEG`（显式质量滑块与体积预估）、`WebP`、`HEIC`、`PDF` 与 `.lshot` 工程包导出。
7. **多轨无损录屏（`.lshotrec`）、自研高清 GIF 编码与 Studio Mode**
   - 录制时分离保存：**无光标纯净高码率 HEVC 屏幕轨 + 独立摄像头轨 + 独立系统声轨 + 独立麦克风轨 + 120Hz 鼠标轨迹/光标快照/点击/快捷键边车流**，支持暂停续录与屏幕实时涂鸦笔。
   - **自研高清 GIF 编码器**：自适应 255 色中位切分调色板 + 有界 Floyd-Steinberg 抖动 + 帧间包围盒透明差分压缩。
   - **Studio Mode 非线性编辑器**：Smart Zooms（自动点击聚类跟随 `Follow Cursor` + 手动可拖拽取景框 `Manual`）、无重影平滑大光标重绘、运行时 Metal 电影级方向动态模糊（Cinematic Motion Blur）、后期自由调整摄像头画中画与按键胶囊、多段 `Split & Cut` 切片删除、`2x ~ 8x` 等待片段局部倍速与双音轨波形独立混音。
8. **全局快捷键冲突当场阻断告警 + URL Scheme / CLI 自动化 + GitHub 自动更新**
   - 出厂内置全套 `⌘⇧` 全局默认快捷键（含 `⌘⇧1` 截图翻译），声明 `lshot://` 自动化协议并内置 `lshot` CLI。
   - 通过 `symbolichotkeys` + `RegisterEventHotKey` + `CGEventTap` 检测冲突：按下存在冲突的快捷键时立即中止并弹出当前语言的冲突提示框。
   - **GitHub Releases 自动与手动更新**：默认开启启动及后台 24 小时新版本检测（可在「设置 → 通用」随时关闭自动检查，或通过设置页 / 菜单栏手动点击「检查更新」）；支持下载前安装目录写权限预检与系统授权、应用内实时进度下载、SHA-256 完整性校验、后台静默挂载 DMG 自动替换安装并重启。

---

## DMG 安装与首次启动 / DMG Install & First Launch

### 1. 下载与安装
1. 前往 [GitHub Releases](https://github.com/JamesLee66/LShot/releases/tag/v0.2.0) 下载对应安装包：
   - **通用双架构包（推荐）**：`LShot-0.2.0-universal.dmg`（同时包含 `arm64` 与 `x86_64` 原生代码）
   - **Apple Silicon 精简包**：`LShot-0.2.0-arm64.dmg`
   - **Intel 精简包**：`LShot-0.2.0-x86_64.dmg`
2. 双击打开下载的 `.dmg`，在弹出的安装窗口中将左侧 **LShot.app** 拖入右侧 **Applications（应用程序）** 文件夹。
3. （可选）终端校验 SHA-256 完整性：
   ```zsh
   shasum -a 256 -c LShot-0.2.0-universal.dmg.sha256
   ```

### 2. 首次启动放行（Ad-hoc 本地签名版本）
在未使用 Apple Developer ID 公证的开源分发包上，macOS 15 Sequoia 首次打开从浏览器下载的应用时会触发 Gatekeeper 安全提示，按以下一次性操作放行后即可永久正常使用：
- **中文路径**：打开「**系统设置 → 隐私与安全性**」，拉到底部点击 LShot 旁的「**仍要打开**」。
- **English**: Open **System Settings → Privacy & Security**, scroll to the bottom, and click **Open Anyway** next to LShot.
- **精简权限引导与实时生效**：首次启动仅引导开通必选的「**屏幕与系统音频录制**」权限；授权完成后 LShot 会在后台实时检测生效并自动进入就绪/设置状态，无需手动重启应用。辅助功能、输入监控、麦克风、摄像头等其余可选权限仅在首次使用对应功能时按需提示。

### 3. 可选：配置全局 `lshot` 命令行工具
安装到 `/Applications/LShot.app` 后，可将内置 CLI 软链至系统 `PATH`：
```zsh
sudo ln -sf /Applications/LShot.app/Contents/Resources/bin/lshot /usr/local/bin/lshot
```

---

## 从源码编译、测试与打包（无需完整 Xcode.app）

环境要求：**macOS 13.0+ (Apple Silicon `arm64` & Intel `x86_64`)** + Command Line Tools (`swift 6.0+`)。

```zsh
# 1. 运行全套 13 个自动化单元测试套件（11,100+ 项断言）
./scripts/run-tests.sh

# 2. 编译并打包 Universal 2 通用双架构版 build/LShot.app（亦支持指定 arm64 或 x86_64）
./scripts/bundle-app.sh release universal

# 3. 一键打包 universal / arm64 / x86_64 三套标准拖拽安装版 DMG 与 .sha256
./scripts/make-dmg.sh
# 若已有最新编译产物，可跳过重复编译直接生成三套 DMG：
./scripts/make-dmg.sh --skip-build

# 4. 启动应用或调用 CLI / URL Scheme
open build/LShot.app
./build/LShot.app/Contents/Resources/bin/lshot --help
open "lshot://all-in-one"
```

### 可选：启用 Apple Developer ID 签名与公证（自动探测）
`scripts/make-dmg.sh` 会自动检测本机钥匙串中的 `Developer ID Application` 证书：
1. 导入 `Developer ID Application` 证书后，执行一次以下命令保存公证凭据：
   ```zsh
   xcrun notarytool store-credentials lshot-notary \
     --apple-id "<your-apple-id>" \
     --team-id "<your-team-id>" \
     --password "<app-specific-password>"
   ```
2. 之后运行 `./scripts/make-dmg.sh` 即可自动完成 Hardened Runtime 由内而外签名、DMG 签名、Apple 在线公证与票据装订（`stapler`）。

---

## License

Released under the [MIT License](LICENSE).
