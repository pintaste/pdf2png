# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## 项目概述

PDF2PNG 是一个 PDF 到 PNG 的高清转换工具，采用 **Swift 原生实现**，专为 macOS 平台打造。

- **技术栈**: Swift 5.9+ + SwiftUI + CoreGraphics + Accelerate (`vImage`) + `zlib`
- **平台**: macOS 13.0+
- **构建**: Swift Package Manager (SPM)
- **特色**: 原生性能、并条无损 PNG 编码、对数割线 DPI 搜索、GUI + CLI 双模式、深色模式、双语支持

## 常用命令

### 常用命令

```bash
# 编译与测试（65 项）
cd PDF2PNG-Swift && swift test

# 一键打包 dist/PDF2PNG.app、生成 ZIP 并替换 /Applications/PDF2PNG.app
./scripts/package.sh --zip --install

# 构建 Apple Silicon + Intel 通用二进制
./scripts/package.sh --universal --zip
```

## 核心架构

### 目录结构

```
PDF2PNG-Swift/
├── Sources/
│   ├── App/
│   │   ├── PDF2PNGApp.swift      # 同步 @main 入口路由（CLI/GUI）+ SwiftUI App + 菜单命令
│   │   ├── AppState.swift        # 全局状态管理 (@MainActor，同步批次抢占 + 单调状态机)
│   │   └── CLIHandler.swift      # 纯函数 CLIArgumentParser + CLIHandler
│   ├── Core/
│   │   ├── FastPNGEncoder.swift  # 并行条带 RFC 2083 PNG 编码器 (vImage SIMD + libz Z_SYNC_FLUSH)
│   │   └── PDFConverter.swift    # 无状态 Sendable 转换核心（隔离 CGPDFDocument + 对数割线搜索）
│   ├── Localization/
│   │   └── LanguageManager.swift # 线程安全 LocalizationStore + L10n + @MainActor LanguageManager
│   ├── Models/
│   │   └── Models.swift          # AppInfo + ConversionSettings + PendingFile + ConversionTask + TaskStatus
│   ├── Theme/
│   │   └── Theme.swift           # Color(hex:) + @MainActor ThemeManager + ThemeColors
│   ├── Views/
│   │   ├── MainView.swift        # 主界面（原生 .preferredColorScheme + 拖放/设置/列表）
│   │   ├── SettingsView.swift    # 设置界面
│   │   └── Components/
│   │       └── Components.swift  # PDFDropHelper + CompactNumericField + BorderlessWindowConfigurator + FileItemView + 图标按钮
│   └── Resources/
│       ├── en.lproj/Localizable.strings      # 英文本地化
│       └── zh-Hans.lproj/Localizable.strings # 中文本地化
├── Tests/
│   ├── PDFConverterTests.swift
│   ├── ConversionSettingsAndCLITests.swift
│   ├── AppStateAndLocalizationTests.swift
│   ├── PropertyTests.swift               # 全历史 Bug 确定性随机属性测试
│   ├── InvariantVerificationTests.swift  # 形式化不变量验证与可执行反例
│   └── V5FeaturesTests.swift             # 透明 PNG、页码范围、加密解锁、冷启动、剪贴板与目录展开
├── Assets/AppIcon-1024.png
├── Info.plist
├── Package.swift                 # SPM 单目标包配置（保留 PDF2PNG_PDF2PNG.bundle + 链接 libz）
└── README.md                     # Swift 版本详细文档
```

### 关键类和结构

#### PDFConverter & FastPNGEncoder
- `PDFConverter` (`Sendable struct`)：无共享可变状态，对 ≥400 万像素大页启用融合多核水平条带渲染+编码（`CancelFlag` 经 `withTaskCancellationHandler` 协同取消），峰值内存降 8–10×；显式处理 ISO 32000-1 `cropBox ∩ mediaBox`、顺时针 `/Rotate` 变换、页码范围筛选（`PageRangeParser`）与加密 PDF 解锁（优先空串放行权限加密，用户密码按需解锁且绝不落盘）；同批次输出名通过 `resolveOutputBaseNames`（支持 `reservedPerDir` 保留任务避让）做大小写不敏感去重。
- `FastPNGEncoder`：使用 `vImageConvert_RGBA8888toRGB888`（24-bit RGB）或 `vImageUnpremultiplyData_RGBA8888`（32-bit 直通 RGBA 透明底）+ 原地从右向左 `Sub` 过滤（按 `bpp` 步长）+ 全条带 256 点均匀采样自适应策略（≥75% 零值走 `Z_RLE`，否则 `Z_DEFAULT_STRATEGY`）+ 多核 `libz` 原始 deflate（`Z_SYNC_FLUSH`/`Z_FINISH` + `adler32_combine`）输出标准 sRGB + `pHYs` DPI 元数据无损 PNG。

#### 大小限制低探针优先 + 对数割线 DPI 搜索（72–2400 DPI）

1. **低探针优先 (`effectiveMinDPI`)** - 先以低开销渲染最小 DPI，冲突立即报错且不覆盖已有文件
2. **幂律外推 + 对数割线插值** - 跳过昂贵的 `maxDPI` 渲染直接逼近目标 DPI，每 3 步强制二分中点保 $O(\log \Delta)$ 最坏收敛
3. **原子写入** - 严格按内存 `data.count <= maxSizeBytes` 校验后原子写盘

#### AppState (@MainActor)
全局状态管理，使用同步 `beginBatch` 抢占 + `conversionGeneration` 代次校验 + 单调状态机（终态吸收、进度不倒退）防止双击重入、即时取消死锁和延迟进度覆盖。

#### LocalizationStore / L10n / LanguageManager
- `LocalizationStore` + `L10n`：使用 `NSLock` 保护当前语言 `Bundle`，供后台渲染错误、CLI 与视图线程安全查表。
- `LanguageManager` (`@MainActor ObservableObject`)：驱动 SwiftUI 视图与菜单栏（`AppMenuCommands`）实时刷新。
- **重要**：资源包加载顺序为 `Bundle.main` → `Contents/Resources/PDF2PNG_PDF2PNG.bundle` → 可执行文件同级 `PDF2PNG_PDF2PNG.bundle` → 兜底 `Bundle.module`。

### UI 组件（Sources/Views/Components/Components.swift）

- **CompactNumericField** - 原生 SwiftUI 紧凑数字输入框（`.monospacedDigit()`，自动适配深浅色）
- **MacControlButtons / IconToggleButton / PressScaleButtonStyle** - 可访问窗口控制点（带原生 hover 符号）与按压微反馈
- **FileItemView** - 悬停复制 PNG / 定位 Finder、`.onDrag` 原生拖出产物、失败行展开详情与单行重试/解锁
- **PasswordPromptSheet** - 加密 PDF 内存级解锁弹窗
- **PDFDropHelper** - `DispatchGroup` 批量聚合拖拽解析（保序、准确统计非 PDF 跳过数）
- **BorderlessWindowConfigurator** - 挂载时配置无边框可缩放圆角窗口

### 并发模型

- **AppState / OpenFileInbox**: `@MainActor` 确保所有 UI 更新与冷启动 URL 缓冲在主线程；文件夹递归展开（`PDFFileExpander`）在 `Task.detached` 后台执行
- **PDFConverter**: 无状态 `Sendable struct`，通过 `withThrowingTaskGroup` 有界并行渲染页面
- **FastPNGEncoder**: `DispatchQueue.concurrentPerform` 条带级并行编码

## 代码修改指南

### 修改转换参数

在 `PDF2PNG-Swift/Sources/Models/Models.swift` 中的 `ConversionSettings` 修改默认值（注意同步维护 `init(from:)` 的 `decodeIfPresent` 向后兼容）：

```swift
struct ConversionSettings: Codable, Equatable, Sendable {
    var maxDPI: Int = 600
    var minDPI: Int = 150
    var maxSizeMB: Double = 5.0
    var qualityFirst: Bool = false
    var transparentBackground: Bool = false
    var pageRange: String = ""
}
```

### 添加新功能

1. **修改转换逻辑** - 编辑 `PDFConverter.swift`
2. **修改 UI** - 编辑 `MainView.swift` 或 `SettingsView.swift`
3. **添加状态** - 在 `AppState.swift` 中添加新的 `@Published` 属性
4. **添加本地化** - 在两个 `Localizable.strings` 文件中添加对应键值

### 本地化字符串

**添加步骤：**

1. 在 `en.lproj/Localizable.strings` 添加英文：
   ```
   "new.feature.title" = "New Feature";
   ```

2. 在 `zh-Hans.lproj/Localizable.strings` 添加中文：
   ```
   "new.feature.title" = "新功能";
   ```

3. 在代码中使用：
   ```swift
   // SwiftUI 视图中（响应语言切换）
   Text(languageManager.localized("new.feature.title"))

   // 非 UI / 后台线程 / 错误描述中（线程安全）
   L10n.string("new.feature.title")
   L10n.format("error.fileNotFound", path)
   ```

### 多线程注意事项

- **UI 更新**: 必须在 `@MainActor` 上下文中
- **转换操作**: 在 `PDFConverter` (actor) 中自动序列化
- **异步调用**: 使用 `async/await`，避免回调地狱

```swift
// ✅ 正确
Task {
    let result = try await converter.convert(...)
    await MainActor.run {
        // 更新 UI
    }
}

// ❌ 错误
DispatchQueue.global().async {
    // 不要用 GCD，使用 Swift Concurrency
}
```

## 文档结构

- **README.md** (根目录) - 项目总览，面向用户
- **PDF2PNG-Swift/README.md** - Swift 版本详细文档，面向开发者
- **CLAUDE.md** (本文件) - AI 助手指南

## 构建系统

### Swift Package Manager (SPM)

- **Package.swift** - 包配置文件
- **Dependencies** - 目前无外部依赖，仅使用 macOS 系统框架
- **Resources** - 通过 `.process("Resources")` 包含本地化文件

### Info.plist

关键配置：
- `CFBundleIdentifier`: `com.pdf2png.app`
- `LSMinimumSystemVersion`: `13.0`
- `CFBundleDocumentTypes`: 支持 PDF 文件类型

## 测试

```bash
# 运行所有测试
swift test

# 运行特定测试
swift test --filter PDFConverterTests
```

## 发布流程

1. 同步更新 `PDF2PNG-Swift/Info.plist` 与 `Models.swift` 中的 `AppInfo.fallbackVersion`
2. 更新 `CHANGELOG.md`
3. 执行 `./scripts/package.sh --zip --install`（或加 `--universal` 构建双架构通用包）
4. 创建 Git Tag 与 GitHub Release，上传 `dist/PDF2PNG-Swift-macOS.zip`

## 已知问题与注意事项

1. **本地化 Bundle 路径** - 禁止在业务代码中直接写 `bundle: .module`，统一使用 `L10n` / `LanguageManager` 以兼容 `.app` 分发与 SPM 开发环境
2. **签名路径** - 打包脚本显式调用 `/usr/bin/codesign`，避免环境中第三方同名 `codesign` 拒绝 `--deep`
3. **密码安全** - 加密 PDF 密码仅保存在 `AppState` 内存字典中（删/清文件立即清除），禁止写入 `ConversionSettings`、`UserDefaults` 或日志
4. **深色/浅色主题** - 根视图统一设置 `.preferredColorScheme(theme.isDarkMode ? .dark : .light)`，原生 SwiftUI `Slider` / `TextField` 自动适配外观

## 版本历史

- **v5.0.0** (2026-12-27) - 并行 PNG 编码重写、液态玻璃图标、UI/UX Polish、透明底 RGBA、页码范围、加密 PDF 解锁、剪贴板复制、文件夹递归拖放与 CI/一键打包
- **v4.3.0** (2026-01-18) - 彻底移除 Python，100% Swift 原生实现

查看完整版本历史：[CHANGELOG.md](CHANGELOG.md)
