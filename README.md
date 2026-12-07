# ✨ Lucida（明室）

<p align="center">
  <img src="https://img.shields.io/badge/macOS-Apple%20Silicon%20(arm64)-000000?style=flat-square&logo=apple" alt="macOS Apple Silicon" />
  <img src="https://img.shields.io/badge/Swift-6.0%20%2B%20SwiftUI-F05138?style=flat-square&logo=swift&logoColor=white" alt="SwiftUI" />
  <img src="https://img.shields.io/badge/Lightroom-Classic%20Plugin-31A8FF?style=flat-square&logo=adobelightroomclassic&logoColor=white" alt="Lightroom Classic" />
  <img src="https://img.shields.io/badge/Version-v1.0.5-10B981?style=flat-square" alt="Version" />
  <img src="https://img.shields.io/badge/License-MIT-blue?style=flat-square" alt="MIT License" />
</p>

> **Native macOS Apple Silicon RAW finishing workbench & Lightroom Classic bridge** — automate DxO PureRAW 6 denoising, dual-lane 16-bit Photoshop Camera Raw development, hardware 10-bit Display P3 HEIC export, unique `XMP-xmpMM:InstanceID` minting, and strictly chronological Apple Photos import with dual-layer order verification.
>
> **明室 Lucida** 是专为 macOS Apple Silicon 摄影工作流打造的原生 SwiftUI 成片收官软件与极薄 Lightroom Classic 桥接插件，打通「GPX 轨迹补齐 → DxO PureRAW 降噪 → 16-bit Camera Raw 单源显影 → 硬件 10-bit HEIC 直出 → 实例 ID 刷新 → 苹果照片严格正序入库」最后一公里。

---

## 🎯 Why Lucida? / 痛点与设计思路

- **Zero Lightroom Sandbox Violations**：极薄 Lua 插件仅调用官方 `Lr*` SDK 接口，通过原子文件 IPC 与原生 SwiftUI 应用通信，支持热切会话与实时同步选片。
- **100% Faithful to Your Edits（零篡改修图参数）**：纯 Swift `Foundation.XMLParser` 合并 `.xmp` / `.acr`（自动改写 `.acr` 头部 `DNG\0` 保障 AI 蒙版），保留原厂完整 `<crs:Look>` 与外部 `.dcp`，为 PureRAW 6 新降噪片打入 `Lucida NoOptics` 标记避免二次光学畸变矫正。
- **Blazing 16-bit Camera Raw + Hardware 10-bit HEIC**：双路 Photoshop Camera Raw 并行显影 + Apple Silicon 硬件 10-bit Display P3 HEIC 编码（66MP Sony A7R 序列实测 **< 2 秒/张**）。
- **Smart Photoshop Lane Routing（智能避让与用完无痕退出）**：自动探测正在修图的 Photoshop 实例并完全绕开；仅在后台隐藏唤醒空闲实例，任务结束/取消后以原生 JSX 原子校验无打开文档再干净退出，绝不误伤用户未保存工程与撤销历史。
- **Chronologically Verified Apple Photos Import**：通过原生 `LucidaPhotosHelper` 走文件夹预览导入通道解决并发抢跑乱序，导后独立核验 `Photos.sqlite`（`ZIMPORTSESSION` + `ZADDEDDATE`）与 PhotoKit 相簿顺序，任何倒序立即拦截告警。

## 🏗️ Architecture / 工作流架构

```mermaid
flowchart LR
    LR["Lightroom Classic\n(Lucida.lrplugin)"] -- "Atomic JSON IPC" --> UI["Lucida.app\n(SwiftUI + LucidaCore)"]
    DIR["Standalone Shoot Folder\n(Drag & Drop)"] --> UI
    UI --> GEO["1. ExifToolPool\nGPX Geotagging"]
    GEO --> DXO["2. PureRawRunner\nDxO PureRAW 6\n(NoOptics Marker)"]
    DXO --> ACR["3. RenderPipeline\n16-bit Camera Raw\n+ Smart PS Routing"]
    ACR --> HEIC["4. Hardware 10-bit\nDisplay P3 HEIC\n+ Fresh InstanceID"]
    HEIC --> PHOTOS["5. LucidaPhotosHelper\nStrict Chronological Import\n+ Dual-Layer Order Audit"]
```

## 🚀 Quick Start / 构建与安装

### Prerequisites / 环境依赖
- macOS 14+ (Apple Silicon `arm64`) & Swift 6
- Adobe Lightroom Classic / Adobe Photoshop (Camera Raw) / DxO PureRAW 6 / `exiftool` / Apple Photos

### Build & Test / 编译与测试
```bash
git clone https://github.com/taolar/Lucida.git
cd Lucida

# 运行全部 13 项核心单元测试（含沙箱安全、XMP 合并、PS 避让、排序双检）
swift test

# 构建、签名并安装 ~/Applications/Lucida.app、LucidaPhotosHelper.app 与 Lucida.lrplugin
python3 scripts/build.py
```

> 可选环境变量：`LUCIDA_BUNDLE_ID`（自定义 Bundle ID）、`LUCIDA_HELPER_CERT_SHA1`（指定本机代码签名证书 SHA-1，未设置时默认使用 ad-hoc 签名）。

## 📂 Project Structure / 目录结构

- `Sources/Lucida/` — SwiftUI 主界面、配置与进度视图（`AppViewModel`, `Views`）
- `Sources/LucidaCore/` — 核心引擎（`DngAdapter`, `ExifToolPool`, `LightroomIPC`, `PhotosImporter`, `PureRawRunner`, `RenderPipeline`, `ProjectResolver`）
- `Sources/LucidaPhotosHelper/` — 苹果「照片」原生顺序导入助手
- `LightroomPlugin/Lucida.lrplugin/` — Lightroom Classic 零沙箱违规桥接插件
- `Tests/LucidaCoreTests/` — 完整核心单元测试套件

---

<p align="center">
  如果明室 Lucida 帮你省下了大量导片与整理相册的时间，欢迎点一颗 ⭐ <b>Star</b> 支持！<br/>
  If Lucida streamlines your macOS photography workflow, please consider giving it a ⭐ <b>Star</b>!
</p>
