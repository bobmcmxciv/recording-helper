# 录音助手 iOS 版

把 iPhone 与 iPad 上的现场录音、语音备忘录和导入音频，在设备本机转成可核对的文字、纪要和待办。默认离线运行，不需要账号，原始音频留在设备本机；可选连接自建的文字同步服务或原音归档服务。

## 1. 核心功能

- **应用内录音与本机实时草稿**：录制 16 kHz 单声道 AAC（`.m4a`），使用系统 `SpeechAnalyzer` / `SpeechTranscriber` 展示本机实时草稿，支持暂停续录、中断恢复与录音结束后的完整文件终稿转写。
- **多渠道音频与文字导入**：支持从「文件」多选导入、AirDrop / 打开方式导入、粘贴文本整理，以及通过内置 `AppIntents` 快捷指令从「语音备忘录」和「备忘录」共享表单直接导入（兼容免费 Apple ID 个人签名，无需付费 App Groups 权限）。
- **本机语音与语言模型**：
  - 语音转文字支持 Apple 长音频转写、Apple 本机听写与独立 SenseVoice Core ML 模型包。
  - 纪要与待办支持 Apple `FoundationModels`、独立 Qwen GGUF（`llama.cpp` Metal）与规则快筛；每条待办按原文句子编号回填并校验引用。
  - 可选开启自带密钥的在线模型（API Key 存入系统 Keychain），支持配置 1 至 256 路全局并发门控。
- **人物库与逐处校对账本**：人物与术语库（`Knowledge/people-v1.json`）和逐处校对账本（`Corrections/<recId>.json`）独立保存在本机受保护目录，涉及金额、日期、数量、否定与未确认人名的修改一律保持 `pending` 待人工确认。
- **系统提醒事项与跨端同步**：已核对的待办可一键写入系统「提醒事项」；支持与 Android 端和 `server/` 共用 `/api/v2/sync` 文字同步协议。
- **本机声纹采样与跨录音发现（实验性）**：基于 3D-Speaker CAM++ Core ML（192 维特征）完成本人 20 秒声纹录入及多段双人录音的保守聚类发现，声纹库仅保存在本机并排除系统备份。

## 2. 构建与真机签名安装

前置环境：macOS、**Xcode 26 或更高版本**、`xcodegen`（`brew install xcodegen`）。

1. 复制签名配置模板（`Local.xcconfig` 已被 Git 忽略，不会提交个人 Team ID 或 Bundle ID）：

```sh
cd ios
cp Config/Local.xcconfig.example Config/Local.xcconfig
```

2. 编辑 `Config/Local.xcconfig`，填入你在 Xcode 登录 Apple ID 后的 `RH_TEAM_ID` 与唯一 `RH_BUNDLE_ID`（例如 `com.yourname.recordinghelper`）。

3. 如需启用独立本地模型与声纹 Core ML 资源，按需生成或安装到本地忽略目录：
   - 导出 CAM++ Core ML 模型：`python3 tools/export_campplus_coreml.py --source-dir ../worker --checkpoint <path/to/campplus_cn_common.bin> --output Models`
   - 安装匹配的 `llama.cpp` 静态库：`python3 scripts/prepare-llama.py --source <path/to/llama.cpp> --library <path/to/libllama.a> --platform iphoneos --sha256 <expected_sha256>`
   - 封装离线模型清单：`python3 tools/make-model-package.py --kind senseVoice ...` 或 `--kind qwen ...`

4. 生成工程并运行测试或安装到真机：

```sh
xcodegen generate
./scripts/rh.sh test
./scripts/rh.sh install
```

> 说明：个人自建原音归档上传代码由编译宏 `-DRH_PRIVATE_VAULT` 隔离，默认构建编译为空实现；如需启用，可在本地 `Config/Local.xcconfig` 中按 `Local.xcconfig.example` 注释取消对应配置项。
