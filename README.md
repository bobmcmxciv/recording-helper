# 录音助手 Recording Helper

把手机上的通话和会议录音，在手机本机变成可核对的文字、纪要和待办。
默认离线运行，不需要账号，不需要服务器，原始音频留在你自己的设备上。需要多设备查看同一份文字和待办时，可部署零依赖的文字同步服务；需要自建原音归档与算力队列时，也可部署可选的私有归档库与 GPU 转写工作台。

当前版本：`v2.2.17`（更新记录见 [CHANGELOG.md](CHANGELOG.md)）。

<p align="center">
  <img src="docs/screenshots/home.png" width="190" alt="概览" />
  <img src="docs/screenshots/library.png" width="190" alt="录音资料库" />
  <img src="docs/screenshots/detail.png" width="190" alt="录音详情" />
  <img src="docs/screenshots/todos.png" width="190" alt="待办" />
</p>
<p align="center">
  <img src="docs/screenshots/voice.png" width="190" alt="声纹库" />
  <img src="docs/screenshots/dark.png" width="190" alt="深色模式" />
  <img src="docs/screenshots/onboarding.png" width="190" alt="首次设置向导" />
  <img src="docs/screenshots/ai.png" width="190" alt="在线 AI 风险告知" />
</p>
<p align="center">
  <img src="docs/screenshots/wide.png" width="580" alt="横持平板：侧栏导航与三列待办" />
</p>

## 核心功能

1. **首次打开向导与模型包管理**：按 SHA-256 校验下载或本地导入模型，授权录音来源并由用户决定历史处理范围，断点续传并实时展示第一批转写进度。
2. **自动发现系统录音与文件监听**：Android 端支持读取音频权限、SAF 目录授权以及对含 `.nomedia` 录音目录的 `FileObserver` 实时监听，新生成的通话和会议录音自动入队。
3. **本机语音转文字**：SenseVoice-Small 在手机本地运行（支持 CPU、联发科 NeuroPilot、高通 QNN 与 Apple Core ML / SpeechAnalyzer），具备分片断点续传与输出数值健康检查。
4. **纪要、依据型待办与逐处校对**：
   - 默认由本机 Qwen3.5 GGUF（`llama.cpp` 常驻热缓存与结构化投机解码）整理，每条待办必须对应原文句子编号并标注公事或私事。
   - 独立人物与术语库配合逐处校对账本：只有唯一归属且人工确认的别名才自动替换，涉及日期、金额、数量、否定与承诺的修改一律留待人工核对。
   - 可在阅读风险告知后启用自带密钥的在线模型（OpenAI、Anthropic、DeepSeek、阿里云百炼、智谱 AI、Moonshot、Google Gemini 或通用兼容接口），支持配置 1 至 256 路全局并发门控。
5. **待办面板与待办顾问**：按时段与公私分类筛选，支持滑动完成或推迟、长按批量处理、工作记忆摘要与下一步行动建议；iOS 端支持一键写入系统提醒事项。
6. **最长 12 小时应用内录音**：前台服务边录边出分段草稿，录入本人声纹后自动标出本人发言；异常中断可修复并补齐转写。
7. **跨录音说话人发现与离线声纹角色分离**：以本人声纹为锚点，从多段通话中保守聚类并试听确认联系人；自托管工作台支持 3D-Speaker CAM++ 离线声纹建库、双声道分离、多人会议说话人聚类与逐段对话对齐。
8. **两级可选自托管同步**：
   - **轻量文字同步服务（`server/`）**：Node.js 24 零依赖服务，仅同步转写文字、纪要与待办，拦截过期未审阅状态对已完成待办的回退覆盖。
   - **自托管原音归档与算力工作台（`vault/` + `worker/`）**：Python 3.10+ 零依赖归档服务，支持 8 MB 分片断点续传、超大文件去重、主副 GPU 节点租约调度、本地 Ollama 润色以及远程无音频镜像同步。

完整功能清单见 [docs/FEATURES.md](docs/FEATURES.md)。

## 安装与平台支持

- **Android**：下载 [Releases](../../releases) 中的 APK（`arm64-v8a`，Android 8.0 及以上），或按 `app-android/` 自行构建。`standard` 变体适用于通用机型，`snapdragon` 变体包含高通 QNN 运行库，`privateVault` 变体用于连接自建原音归档服务。
- **iOS**：支持 iOS 26 及以上设备，使用 `xcodegen` 与个人或开发者签名安装，详见 [ios/README.md](ios/README.md)。
- 模型清单与转换说明见 [docs/MODELS.md](docs/MODELS.md)；上架条件见 [docs/PUBLISHING.md](docs/PUBLISHING.md)；多语言规划见 [docs/I18N.md](docs/I18N.md)；折叠屏、平板与横屏布局规则见 [docs/FOLDABLE.md](docs/FOLDABLE.md) 与 [docs/LANDSCAPE.md](docs/LANDSCAPE.md)。

## 自托管服务（可选）

所有服务均通过环境变量配置，完整变量模板见 [.env.example](.env.example)。

### 1. 仅同步文字的同步服务（Hub）

```sh
export RH_TOKEN="$(node -e "console.log(require('crypto').randomBytes(24).toString('base64url'))")"
node server/index.js            # 默认监听 127.0.0.1:8788，建议前置 HTTPS 反向代理
```

手机端在「设置 → 多设备同步」填入 HTTPS 地址与密钥。Docker、nginx、Caddy 与 systemd 模板位于 `deploy/`，详见 [server/README.md](server/README.md)。

### 2. 原音归档与 GPU 事件工作台（Vault）

```sh
export RH_VAULT_DIR="./vault-data"
export RH_VAULT_TOKEN="$(python3 -c "import secrets; print(secrets.token_urlsafe(32))")"
python3 vault/server.py --host 127.0.0.1 --port 8792
```

GPU 转写与离线声纹角色分析脚本位于 `worker/`，配置与运维命令见 [vault/README.md](vault/README.md)。

## 构建与测试

Android（JDK 17、Android SDK 35、Gradle 8.10.2）：

```sh
cd app-android
./gradlew testStandardReleaseUnitTest assembleStandardDebug --no-daemon
```

文字同步服务（Node.js 24 及以上，零外部依赖）：

```sh
node --test server/test/*.test.js
```

原音归档服务（Python 3.10 及以上，标准库）：

```sh
python3 -m unittest discover -s vault -p "test_*.py" -v
```

## 仓库目录

| 路径 | 内容 |
| --- | --- |
| `app-android/` | Android 原生应用（Kotlin，Material 3，JNI 本地推理） |
| `ios/` | iOS 原生应用（SwiftUI，SpeechAnalyzer / Core ML / llama.cpp） |
| `server/` | 零依赖文字同步服务与网页待办看板 |
| `vault/` | 可选自托管原音归档服务、事件工作台与历史导入工具 |
| `worker/` | 可选 GPU 语音转写、本地大模型润色与 CAM++ 声纹分离节点 |
| `deploy/` | Docker Compose、nginx、Caddy、systemd 与模型托管示例 |
| `tools/` | 模型导出脚本与合成测试语音生成工具 |
| `docs/` | 功能清单、架构设计、模型说明、布局规范与上架文档 |

## 隐私与边界

- 录音、转写、纪要、待办、人物库与声纹默认全部保存在设备应用私有目录；仅在用户显式配置并开启对应同步开关后，数据才发往用户自建服务器。
- 声纹匹配与说话人分离仅作为相似度整理辅助，不构成身份认证；声纹向量不进入远程文字同步镜像。
- 模型生成的校对、纪要与待办均为辅助建议，关键事项请对照保留的原始转写核实。
- 预编译 Android 本地 LLM 库面向支持 `dotprod` 与 `i8mm` 的 `arm64-v8a` 处理器；更早芯片可按 `app-android/native/` 重新编译。

## 许可

代码以 [Apache License 2.0](LICENSE) 发布。第三方组件许可说明见 `app-android/native/`；模型权重由用户自行下载或转换，须遵守各模型原始许可条款。
