# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [5.0.0] - 2026-12-27

### 重大更新 - 引擎重写、液态玻璃图标与全面 macOS 体验升级

### Performance & Architecture
- **并行无损 PNG 编码器 (`FastPNGEncoder`)**：以 `Accelerate/vImage`（NEON SIMD）+ 原地 `Sub` 滤镜 + 多核原始 `libz`（`Z_SYNC_FLUSH`/`Z_FINISH` + `adler32_combine`）取代串行 `CGImageDestination`，支持 24-bit RGB 与直通 32-bit RGBA 透明输出，常见场景提速 **5.8×–309.6×**
- **低探针优先 + 对数割线 DPI 搜索**：优先低分辨率探针快速检出最小 DPI 冲突，再以幂律外推 + 对数割线插值（含周期二分兜底）逼近最优 DPI
- **无状态高并发核心 (`PDFConverter`)**：移除全局共享状态，按任务隔离 `CGPDFDocument`（共享 mmap 内存映射），精确遵守 ISO 32000-1 `cropBox ∩ mediaBox` 与顺时针 `/Rotate` 矩阵
- **代码精简**：核心与视图代码精简重构，测试扩展至 **51 项**（含全历史 Bug 属性测试、形式化不变量验证与 v5.0 端到端单测）

### Added
- **全新 macOS 液态玻璃应用图标**：1024px 母版与完整 10 档 Retina `AppIcon.icns`（`PDF ➔ PNG` 金色叠层设计）
- **透明背景 PNG 导出**：GUI 开关 + CLI `--transparent`，经 `vImageUnpremultiplyData_RGBA8888` 输出标准 32-bit 直通 RGBA PNG
- **页码范围导出**：支持 `1`、`1, 3-5`、`2-`、`-3`（兼容中英文标点），GUI 输入框 + CLI `--pages`
- **加密 PDF 密码解锁**：自动放行仅权限加密文档，受用户密码保护文档在 GUI 弹出原生密码框（密码仅存内存绝不落盘），CLI 支持 `--password`
- **一键复制 PNG 到剪贴板**：已完成行支持悬停按钮复制与全局 `⌘C`（不拦截文本框编辑），同时写入无损 `.png` 与 `.tiff`
- **文件夹递归拖放与批量导入**：后台线程安全展开目录（跳过隐藏文件、macOS Package 与符号链接环，内置数量上限保护），CLI 同步支持传入目录
- **工程与发布自动化**：新增 `scripts/package.sh`（支持 `--universal` / `--zip` / `--install`）与 `.github/workflows/ci.yml`

### Improved
- **1 步直出与原地局部重试**：默认直接输出到当前目录（顶部菜单随时切换），单行/批量失败原地重试并保留已完成项与同名去重保护
- **拖出 PNG & 直达 Finder**：已完成行点击或悬停按钮高亮定位，并支持 `.onDrag` 直接拖出生成的 PNG 或文件夹
- **冷启动 Dock/打开方式修复**：引入 `OpenFileInbox` 缓冲冷启动传入 URL 并在 `Window` 单窗口下安全接管
- **UI/UX 细节打磨**：重构两行透气参数面板、统一暖棕/羊皮纸风格 `SettingsView`、可访问 macOS 红黄按钮、`PressScaleButtonStyle` 按压反馈、窗口自由缩放、非 PDF 拖入聚合提示

---

## [4.3.0] - 2026-01-18

### 重大更新 - 完全迁移到 Swift 原生实现

**PDF2PNG 现在是 100% Swift 原生 macOS 应用！**

### Breaking Changes
- 移除 Python 版本 - 不再提供 Python/PyInstaller 打包版本
- 移除跨平台支持（Windows/Linux）- 专注 macOS 原生体验

### Fixed
- 修复本地化显示问题 - 打包后的应用现在能正确显示中英文文本
- 修复 Bundle 加载逻辑，支持从 Bundle.main 和 resource bundle 加载

### Changed
- 彻底清理 Python 相关文件和目录（34 个源文件 + 10 个脚本 + 3 个 spec 文件）
- 完全重写项目文档（README.md, CLAUDE.md）
- 更新 .gitignore 为 Swift/SPM 配置

### Technical Improvements
- 使用 Swift Concurrency（Actor 模型）替代 GCD
- 使用 SwiftUI 替代 PyQt6
- 使用 SPM 替代 pip/PyInstaller
- 应用大小从 55-220 MB 降至 250 KB

---

## [4.2.0] - 2025-12-27

### Fixed
- 修复大小限制算法，确保文件绝不超过限制
- 添加应急 DPI 降档机制（最低 18 DPI）

### Added
- Size Limit 模式显示 DPI 范围（如 `18-150DPI`）
- 任务完成后"重新开始"按钮可用

### Improved
- 优化状态文字颜色饱和度，提升可读性

---

## [4.1.0] - 2025-12-26

### Added
- 双语支持（中文/English）
- 运行时语言切换功能
- 完整的深色模式支持

### Changed
- 使用 LanguageManager 管理本地化
- 优化 UI 主题系统

---

## [4.0.0] - 2025-12-26

### 首个 Swift 原生版本

**重大里程碑：**从 Python 迁移到 Swift 原生实现！

### Added
- Swift + SwiftUI + PDFKit 原生 macOS 应用
- 基于 PDFKit 的 PDF 渲染引擎
- 五步智能 DPI 优化算法
- 批量文件处理支持
- 拖放文件支持

### Performance
- 转换速度提升 55%（普通文档）
- 扫描文档转换速度提升 6-9 倍
- 启动时间 <0.5 秒（vs Python 版本 2-3 秒）
- 应用体积减小 95%（~5MB vs ~80MB）

---

## [3.0.0] - 2025-12-21

### Python 版本（已废弃）

最后一个 Python 版本，基于 PyQt6 和 PyMuPDF。

### Features
- PyQt6 GUI 界面
- PyMuPDF PDF 渲染
- 跨平台支持（Windows/macOS/Linux）
- 批量转换
- 交互模式和命令行模式

---

## 版本对比

| 特性 | v3.0 (Python) | v4.0-4.2 (Swift Hybrid) | v4.3 (Pure Swift) |
|------|---------------|-------------------------|-------------------|
| 平台支持 | Win/Mac/Linux | macOS only | macOS only |
| 应用大小 | 55-220 MB | ~5 MB + Python assets | 250 KB |
| 启动速度 | 2-3 秒 | <0.5 秒 | <0.5 秒 |
| 转换性能 | 基准 | +55% | +55% |
| 深色模式 | 部分 | 完整 | 完整 |
| 语言切换 | 需重启 | 运行时 | 运行时 |
| Python 依赖 | 是 | 否 | 否 |

---

## 链接

- [GitHub Releases](https://github.com/pintaste/pdf2png/releases)
- [Issue Tracker](https://github.com/pintaste/pdf2png/issues)
