# 自托管原音归档与事件工作台（`vault/` + `worker/`）

`vault/` 与 `worker/` 提供可选的自托管原音归档、GPU 语音转写、本地大模型润色、离线声纹角色分离与网页事件工作台。该组件与默认离线使用的手机端标准构建完全解耦：

- Android 标准构建（`standard` / `snapdragon`）默认关闭原音归档模块；仅在自行编译 `privateVault` 变体并显式配置服务器地址与密钥后启用。
- iOS 默认构建将上传器编译为空实现；仅在本地 `ios/Config/Local.xcconfig` 显式开启 `-DRH_PRIVATE_VAULT` 后启用。

## 架构与数据边界

1. **原音归档服务（`vault/server.py`）**：
   - 基于 Python 3.10+ 标准库与 SQLite WAL，零第三方 Python 依赖。
   - 支持 8 MB 分片断点续传、单文件流式上传与 `bulk-tar` 批量归档，按 SHA-256 严格去重后按月落盘至 `<RH_VAULT_DIR>/audio/YYYY/MM/`（超大已归档录音在初始化阶段即完成秒传去重）。
2. **主副 GPU 协同转写与本地大模型润色（`worker/vault_gpu_worker.py`）**：
   - 支持主节点（`--role primary`）优先消费、副节点（`--role secondary --pause-on-battery`）在队列积压或主节点离线时自动接管，具备租约超时回收与单实例文件锁。
   - 语音转写默认调用 `faster-whisper-large-v3-turbo`，原文润色与跨录音事件提炼支持本地 Ollama 或任意 OpenAI 兼容接口，同时保留不可变的 `raw_transcript` 供对照与二次重润色（`/api/vault/admin/repolish`）。
3. **离线声纹建库与通话角色分析（`worker/voiceprint_pipeline.py`）**：
   - 基于开源中文声纹模型 3D-Speaker `CAM++`（ONNX 192 维）与纯 NumPy Kaldi 80 维 Fbank 特征提取。
   - 支持双声道通话物理声道分离、单声道电话双簇分离、裸号码声纹归并、多人会议滑窗聚类认人，以及将转写文本对齐为逐段角色对话（`asset_turns`）并区分“我来做”与“对方承诺”待办。
   - 全部 192 维声纹向量仅保存在本地归档库 SQLite 中，不向远程镜像面板输出原始声纹向量。
4. **网页工作台与可选远程无音频镜像（`vault/web/`、`vault/ecs/vault-sync.js`）**：
   - 本地工作台直接提供事件时间线、人物声纹画像、会议认人明细、算力队列监控与原音定位试听。
   - 可选在公网轻量主机部署 `vault-sync.js`，每 30 秒双向同步结构化事件、人物统计与待办勾选状态，原始音频与声纹向量始终留在本地归档服务器。

## 快速开始

参考仓库根目录 [.env.example](../.env.example) 配置环境变量：

```bash
# 1. 启动归档与事件工作台服务
export RH_VAULT_DIR="./vault-data"
export RH_VAULT_TOKEN="$(python3 -c 'import secrets; print(secrets.token_urlsafe(32))')"
export RH_OWNER_NAME="本人"
python3 vault/server.py --host 127.0.0.1 --port 8792

# 2. 启动 GPU 转写与本地润色 Worker
export RH_VAULT_SERVER="http://127.0.0.1:8792"
export RH_LLM_URL="http://127.0.0.1:11434/v1"
export RH_LLM_MODEL="qwen2.5:7b"
python3 worker/vault_gpu_worker.py --role primary --asr-backend local

# 3. 批量导入本地目录、Android（ADB）或 iPhone（USB）历史录音
python3 vault/import_to_vault.py --local-dir /path/to/recordings --device-label Local-Archive
python3 vault/import_to_vault.py --adb-serial <device-serial> --remote-dir /sdcard/MIUI/sound_recorder --since-days 30

# 4. 离线声纹建库、全库角色分离与统计报告导出
python3 worker/voiceprint_pipeline.py enroll --server http://127.0.0.1:8792 --token-file /path/to/vault.token --model /path/to/campplus_cn_common.onnx --catalog catalog.json --lib-out voiceprints.json --workers 4
python3 worker/voiceprint_pipeline.py diarize-all --server http://127.0.0.1:8792 --token-file /path/to/vault.token --model /path/to/campplus_cn_common.onnx --catalog catalog.json --lib-in voiceprints.json --workers 4
python3 vault/generate_role_report.py ./vault-data/db/vault.sqlite > role_report.json

# 5. 运行契约与回归测试
python3 -m unittest discover -s vault -p "test_*.py" -v
```
