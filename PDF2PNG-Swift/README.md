# PDF2PNG Swift 原生版 (v5.0.0)

macOS 原生高清 PDF 转 PNG 工具，使用 Swift + SwiftUI + CoreGraphics + Accelerate (`vImage`) + `zlib` 构建。

## 特性

- **极致性能**：多核并行无损 PNG 编码（`vImage` NEON + `libz`）+ 低探针优先对数割线 DPI 搜索
- **高质量与透明底**：72–2400 DPI 渲染，支持 24-bit RGB（白底）与 32-bit 直通 RGBA 透明背景
- **页码范围 & 加密解锁**：支持 `1, 3-5` / `2-` / `-3` 页码筛选，自动解锁权限加密文档，用户密码文档支持弹窗 / CLI `--password`
- **原生 macOS 交互**：1 步直出转换、单窗口冷启动接收、文件夹递归拖放、`⌘C` 一键复制 PNG、结果行直接拖出 PNG、原地单行重试
- **双语 & 深色模式**：中/英运行时切换与深浅色主题自适应

## 系统要求

- macOS 13.0 (Ventura) 或更高版本
- Apple Silicon 或 Intel Mac

## 构建与打包

```bash
# 运行全部测试（65 项）
cd PDF2PNG-Swift && swift test

# 一键打包 dist/PDF2PNG.app（支持 --universal / --zip / --install）
cd .. && ./scripts/package.sh --zip --install
```

## 命令行模式

```bash
# 基本转换（支持单文件、多文件或整个文件夹）
./PDF2PNG input.pdf ./pdfs_folder -o output_dir

# 质量优先 + 指定页码 + 透明背景 + 加密解锁
./PDF2PNG input.pdf -q --max-dpi 600 --pages "1,3-5" --transparent --password "secret" -o output_dir

# 大小限制模式（指定安全/激进计算方式）
./PDF2PNG input.pdf --max-size 5 --mode safe -o output_dir
```

## 转换设置

| 设置 | 说明 | 默认值 |
|------|------|--------|
| 最大 DPI | 输出图像的最大分辨率（72–2400） | 600 |
| 最小 DPI | 大小限制模式下的最低分辨率 | 150 |
| 最大文件大小 | 单个 PNG 的大小上限（0.01–100 MB） | 5 MB |
| 质量优先 | 忽略大小限制，直接使用最高 DPI | 关闭 |
| 页码范围 | 可选页码表达式（如 `1, 3-5`） | 全部页面 |
| 透明背景 | 输出 32-bit 直通 RGBA PNG | 关闭 |

## 项目结构

```
PDF2PNG-Swift/
├── Assets/AppIcon-1024.png
├── Info.plist
├── Package.swift
├── Sources/
│   ├── App/
│   │   ├── PDF2PNGApp.swift      # 入口路由（CLI/GUI）、OpenFileInbox、单窗口与菜单
│   │   ├── AppState.swift        # 状态管理、局部重试、剪贴板与内存密码管理
│   │   └── CLIHandler.swift      # CLI 解析与执行
│   ├── Core/
│   │   ├── FastPNGEncoder.swift  # 多核并行无损 PNG 编码器 (RGB24 + 直通 RGBA32)
│   │   └── PDFConverter.swift    # 无状态转换核心（页码范围 + 密码解锁 + 对数割线搜索）
│   ├── Localization/
│   │   └── LanguageManager.swift # 线程安全运行时双语管理
│   ├── Models/
│   │   └── Models.swift          # 设置模型、PageRangeParser、PDFFileExpander
│   ├── Theme/
│   │   └── Theme.swift           # 暖棕/羊皮纸主题与调色板
│   ├── Views/
│   │   ├── MainView.swift        # 主界面（空态/工作态/设置面板/密码弹窗）
│   │   ├── SettingsView.swift    # 设置界面
│   │   └── Components/Components.swift
│   └── Resources/
│       ├── AppIcon.icns          # 10 档 Retina 应用图标
│       ├── en.lproj/             # 英文本地化
│       └── zh-Hans.lproj/        # 中文本地化
└── Tests/                        # 65 项单测、18 组 Bug 属性测试与 14 项形式化不变量验证
```

完整更新记录见根目录 [CHANGELOG.md](../CHANGELOG.md)。
- 🎨 优化状态文字颜色饱和度，提升可读性

### v4.1.0
- 🌐 双语支持（中文/英文）
- 🌙 深色/浅色主题切换

### v4.0.0
- 🚀 首个 Swift 原生版本发布

## 许可证

MIT License
