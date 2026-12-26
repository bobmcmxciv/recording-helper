import SwiftUI
import UniformTypeIdentifiers

struct ModelCenterView: View {
    private struct InstalledModelSummary {
        let success: Bool
        let text: String
    }

    @StateObject private var installer = ModelInstaller()
    @State private var address = ""
    @State private var importFolder = false
    @State private var senseVoiceInfo: InstalledModelSummary?
    @State private var qwenInfo: InstalledModelSummary?
    @State private var error = ""

    var body: some View {
        Form {
            Section("已安装的独立模型") {
                installedRow(title: "离线转写", info: senseVoiceInfo)
                installedRow(title: "离线纪要", info: qwenInfo)
                Text("CAM++ 声纹模型随应用提供。Apple 系统语音资源由系统下载；Apple 智能模型不能安装到不支持的设备。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("安装来源") {
                Button("导入模型文件夹或下载清单") { importFolder = true }
                    .accessibilityIdentifier("models.import")
                TextField("HTTPS 模型清单地址", text: $address)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                Button("读取模型清单") {
                    guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)) else { error = "清单地址无效"; return }
                    installer.inspect(url)
                }.disabled(address.isEmpty)
            }.disabled(installer.busy)
            if let manifest = installer.manifest {
                Section("确认模型包") {
                    LabeledContent("模型", value: manifest.name)
                    LabeledContent("版本", value: manifest.version)
                    LabeledContent("许可", value: manifest.license)
                    LabeledContent("大小", value: ByteCountFormatter.string(fromByteCount: manifest.totalBytes, countStyle: .file))
                    LabeledContent("最低系统", value: "iOS \(manifest.minimumOS)")
                    Text("运行时：\(manifest.runtime)").font(.caption)
                    if !manifest.languages.isEmpty { LabeledContent("语言", value: manifest.languages.joined(separator: "、")) }
                    DisclosureGroup("文件大小与 SHA-256") {
                        ForEach(manifest.files, id: \.path) { asset in
                            Text("\(asset.path) · \(asset.bytes) 字节\n\(asset.sha256)")
                                .font(.caption).textSelection(.enabled)
                        }
                    }
                    Text("安装期间需要存放新文件、下载暂存和编译结果；旧模型保留。请确认清单来自可信来源。")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button("确认许可与来源，安装模型") { error = ""; installer.install() }
                        .accessibilityIdentifier("models.install").disabled(installer.busy)
                }
            }
            Section {
                if installer.busy {
                    if installer.resumedBytes > 0 {
                        Text("已从上次的 \(ByteCountFormatter.string(fromByteCount: installer.resumedBytes, countStyle: .file)) 继续下载").font(.caption)
                    }
                    ProgressView(value: installer.progress)
                    Button("停止安装") { installer.cancel() }
                }
                Text(installer.notice).accessibilityIdentifier("models.result")
                if !error.isEmpty { Text(error).foregroundStyle(.red) }
            } footer: {
                Text("只下载模型，不发送录音、文字或声纹。安装失败不切换模型。安装成功后到转写或整理设置中明确选择引擎。")
            }
        }
        .navigationTitle("模型中心")
        .task { loadInstalled() }
        .onChange(of: installer.busy) { _, busy in if !busy { loadInstalled() } }
        .fileImporter(isPresented: $importFolder, allowedContentTypes: [.folder, .json]) { result in
            switch result {
            case .success(let url): installer.inspect(url)
            case .failure(let failure): error = failure.localizedDescription
            }
        }
    }

    private func loadInstalled() {
        func summary(_ kind: ModelPackage.Kind) -> InstalledModelSummary {
            let result = Result { try ModelPackages.installed(kind) }
            switch result {
            case .success(let value):
                return InstalledModelSummary(success: true, text: "\(value.manifest.name) · \(value.manifest.version)")
            case .failure(let error):
                return InstalledModelSummary(success: false, text: error.localizedDescription)
            }
        }
        senseVoiceInfo = summary(.senseVoice)
        qwenInfo = summary(.qwen)
    }

    private func installedRow(title: String, info: InstalledModelSummary?) -> some View {
        VStack(alignment: .leading) {
            Text(title).font(.headline)
            if let info {
                if info.success {
                    Text(info.text)
                } else {
                    Text(info.text).foregroundStyle(.secondary)
                }
            } else {
                Text("读取中…").foregroundStyle(.secondary)
            }
        }
    }
}
