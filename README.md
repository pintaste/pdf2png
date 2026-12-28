<p align="center">
  <img src="PDF2PNG-Swift/Assets/AppIcon-1024.png" width="128" height="128" alt="PDF2PNG App Icon">
</p>

# PDF2PNG

高清 PDF 转 PNG 转换工具 - Swift 原生 macOS 应用

![Swift](https://img.shields.io/badge/Swift-5.9+-orange.svg)
![Platform](https://img.shields.io/badge/Platform-macOS%2013.0+-lightgrey.svg)
![License](https://img.shields.io/badge/License-MIT-yellow.svg)
![GitHub release](https://img.shields.io/github/v/release/pintaste/pdf2png)
![GitHub Downloads](https://img.shields.io/github/downloads/pintaste/pdf2png/total)
![GitHub Stars](https://img.shields.io/github/stars/pintaste/pdf2png)

## ✨ 特性

- **⚡ 极致性能** - CoreGraphics + `Accelerate/vImage` NEON SIMD + 多核并行无损 PNG 编码（`libz`），配合低探针优先 + 对数割线 DPI 搜索
- **📐 高清与透明底** - 72–2400 DPI 专业渲染，支持标准 RGB（白底）与 32-bit 直通 RGBA 透明背景 PNG 导出
- **📄 页码范围与加密解锁** - 按需导出指定页（如 `1, 3-5`、`2-`），支持加密 PDF 原生弹窗/CLI 解锁（密码仅存内存）
- **🖱️ 原生 macOS 工作流** - 1 步直出转换、拖入文件夹递归展开、一键复制 PNG 到剪贴板（`⌘C`）、从结果行直接拖出 PNG 到其他应用、单行原地重试
- **🌓 深浅色与双语** - 原生深色/浅色主题，中文 / English 运行时秒切，GUI + CLI 双模式
- **📦 极简轻量** - 零外部依赖，单可执行文件打包，65 项自动化测试覆盖全部历史 Bug 与形式化不变量

## 🚀 快速开始

### 三步完成转换

1. **下载** - 从 [Releases](https://github.com/pintaste/pdf2png/releases/latest) 下载 `PDF2PNG-Swift-macOS.zip`
2. **安装** - 解压并移动到应用程序文件夹
3. **使用** - 拖放 PDF 文件到应用，点击"开始转换"

就是这么简单！

## 📥 安装

### 方法 1: 下载预编译应用（推荐）

从 [Releases](https://github.com/pintaste/pdf2png/releases) 下载最新的 `PDF2PNG-Swift-macOS.zip`：

```bash
unzip PDF2PNG-Swift-macOS.zip
mv PDF2PNG.app /Applications/
```

### 方法 2: 从源码构建

**系统要求：**
- macOS 13.0+
- Xcode 15.0+ 或 Swift 5.9+

**构建与打包为 .app：**

```bash
# 仅打包 dist/PDF2PNG.app
./scripts/package.sh

# 打包并安装到 /Applications/PDF2PNG.app
./scripts/package.sh --install

# 构建 Apple Silicon + Intel 通用二进制并生成发布 ZIP
./scripts/package.sh --universal --zip
```

## 🚀 使用方法

### 拖放转换（GUI）

1. 启动 PDF2PNG.app（或直接将 PDF 拖到 Dock 图标 / 右键「打开方式」）
2. 将 PDF 文件或整个文件夹拖放到窗口
3. 按需在顶部参数区调整模式（质量优先 / 大小限制）、DPI / 最大尺寸、页码范围或透明底开关
4. 点击「开始转换」或按 `⌘↩` 直接输出到原目录（可在设置中指定自定义输出目录）；完成后可点击定位 Finder、按 `⌘C` 复制 PNG 或直接拖出图片

### 命令行模式（CLI）

```bash
# 基本转换（也支持直接传文件夹）
/Applications/PDF2PNG.app/Contents/MacOS/PDF2PNG input.pdf -o ./out

# 质量优先 + 指定页码 + 透明背景 + 加密 PDF 解锁
/Applications/PDF2PNG.app/Contents/MacOS/PDF2PNG slides.pdf -q --max-dpi 600 --pages "1,3-5" --transparent --password "secret" -o ./out

# 大小限制模式（5 MB 上限，安全模式 1000² 字节/MB）
/Applications/PDF2PNG.app/Contents/MacOS/PDF2PNG report.pdf --max-size 5 --mode safe -o ./out
```

### 转换模式

**质量优先模式**
- 使用最高 DPI 渲染
- 忽略文件大小限制
- 适合专业印刷

**大小限制模式**
- 精确二分查找最优 DPI（1 DPI 精度），严格满足文件大小要求
- 支持安全模式（1000² 字节/MB）与激进模式（1024² 字节/MB）
- 默认限制：5 MB（可调整 0.01–100 MB）

## 🎛️ DPI 参考

| DPI | 用途 | 推荐场景 |
|-----|------|---------|
| 150 | 快速预览 | 屏幕查看 |
| 300 | 标准打印 | 普通文档 |
| 600 | 高质量打印 | 商业印刷 |
| 1200 | 专业印刷 | 出版物 |
| 2400 | 极限质量 | 特殊需求 |

## 📁 项目结构

```
PDF2PNG-Swift/
├── Sources/
│   ├── App/
│   │   ├── PDF2PNGApp.swift      # 应用入口（CLI/GUI 路由 + 菜单）
│   │   ├── AppState.swift        # 全局状态管理
│   │   └── CLIHandler.swift      # 命令行解析与执行
│   ├── Core/
│   │   ├── FastPNGEncoder.swift  # 多核并行无损 PNG 编码器 (vImage + libz)
│   │   └── PDFConverter.swift    # PDF 转换核心（CoreGraphics + 对数割线 DPI 搜索）
│   ├── Localization/
│   │   └── LanguageManager.swift # 线程安全运行时双语切换
│   ├── Models/
│   │   └── Models.swift          # 设置与任务模型
│   ├── Theme/
│   │   └── Theme.swift           # 深浅色主题与调色板
│   ├── Views/
│   │   ├── MainView.swift        # 主界面
│   │   ├── SettingsView.swift    # 设置界面
│   │   └── Components/Components.swift # 可复用组件（输入框、拖放、按钮、窗口配置）
│   └── Resources/
│       ├── AppIcon.icns                      # macOS 液态玻璃应用图标
│       ├── en.lproj/Localizable.strings      # 英文本地化
│       └── zh-Hans.lproj/Localizable.strings # 中文本地化
├── Assets/AppIcon-1024.png       # 1024px 图标母版
├── Tests/                        # 65 项单元测试、18 组 Bug 属性测试与 14 项形式化不变量验证
├── Info.plist                    # 应用元数据与 PDF 关联声明
├── Package.swift                 # SPM 单目标配置
└── README.md                     # Swift 开发者文档
scripts/package.sh                # 一键构建、签名、打包与本机安装脚本
.github/workflows/ci.yml          # macOS CI 自动测试与打包验证
```

## ⚙️ 核心技术

- **Swift 5.9+ & Swift Concurrency** - 无状态高并发渲染管道与单调状态机
- **SwiftUI** - 原生声明式 macOS 13+ 单窗口界面
- **CoreGraphics + Accelerate (`vImage`) + `zlib`** - NEON 加速像素转换与多核并行无损 PNG 编码
- **SPM** - Swift Package Manager 零第三方依赖构建

## 🔧 开发

```bash
# 运行全部 65 项测试
cd PDF2PNG-Swift && swift test

# 一键打包并替换本机 /Applications/PDF2PNG.app
./scripts/package.sh --install
```

## 📄 许可证

MIT License - 详见 [LICENSE](LICENSE)

---

## 🗂️ 版本历史

**最新版本：v5.0.0** (2026-12-27)
- ⚡ 全新并行无损 PNG 编码器 + 低探针优先对数割线 DPI 搜索
- 🎨 全新 macOS 液态玻璃应用图标与全面 UI/UX 打磨
- ✨ 支持透明背景 RGBA PNG、页码范围导出、加密 PDF 解锁、剪贴板一键复制与文件夹递归拖放
- 🛡️ 65 项自动化测试（含 18 组历史 Bug 属性测试与 14 项形式化证明/反例）+ 一键打包脚本 + GitHub Actions CI

查看完整 [CHANGELOG.md](CHANGELOG.md)
