# Android 应用

原生 Kotlin 应用，Material 3 界面，不使用 WebView，默认离线运行。

- 环境要求：JDK 17、Android SDK 35、Gradle 8.10.2（AGP 8.7.3 / Kotlin 2.0.21）。
- 单元测试与调试包：`./gradlew testStandardReleaseUnitTest assembleStandardDebug --no-daemon`
- 正式签名包：在本地放置 `app-android/key.properties`（已被 Git 忽略）后执行 `./gradlew assembleStandardRelease`
- 仪器测试：`./gradlew assembleStandardReleaseAndroidTest`，安装后通过 `AndroidJUnitRunner` 执行（使用合成语音测试资产，不读取私人录音）

## 构建变体

- `standard`：通用构建（支持 CPU、联发科 NeuroPilot 与 NNAPI），原音上传模块完全关闭。
- `snapdragon`：包含高通 QNN HTP 运行库，面向骁龙旗舰移动平台。
- `privateVault`：面向自建 `vault/` 原音归档服务的个人构建变体。所有连接参数通过被 Git 忽略的 `app-android/private-vault.properties`（参考 `private-vault.properties.example`）或环境变量 `RH_VAULT_LAN_URL`、`RH_VAULT_FALLBACK_URL`、`RH_VAULT_TOKEN`、`RH_WORKBENCH_URL` 注入，源码不包含任何硬编码内网地址或密钥。
- `selftest`：独立 `applicationIdSuffix`（`.selftest`）与独立 UID 的沙盒自检构建类型，仅消费显式传入的合成测试样本。

## 在线模型与并发门控

- 默认使用本机 GGUF 模型（常驻热缓存 + JSON 结构化投机解码）。
- 在阅读风险告知并手动开启在线模式后，可选择预置公开服务商或填写任意 OpenAI / Anthropic 兼容接口地址与自有密钥。
- 在线模式支持配置 1 至 256 路全局并发上限：长录音分段校对、分段纪要与后台队列共享同一并发门控，并按原文片段顺序合并输出。

模块划分与数据目录说明见 `../docs/ARCHITECTURE.md`，原生 C++ 库说明见 `native/README.md`。
