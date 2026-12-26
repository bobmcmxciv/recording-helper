import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @Environment(AppSettings.self) private var settings
    @EnvironmentObject var store: Store
    @State private var speechInfo = ""
    @State private var exportURL: URL?
    @State private var showBackupImporter = false
    @State private var backupImportNotice = ""
    private let locales = [
        ("zh-CN", "普通话（中国大陆）"),
        ("zh-TW", "国语（台湾）"),
        ("yue-CN", "粤语"),
        ("en-US", "English (US)")
    ]

    var body: some View {
        @Bindable var settings = settings
        Form {
            Section {
                GlassEffectContainer(spacing: 10) {
                    HStack(spacing: 10) {
                        statusTile(
                            title: "语音转写",
                            value: "本机离线",
                            icon: "waveform.badge.checkmark",
                            tint: .green
                        )
                        statusTile(
                            title: "AI 整理",
                            value: settings.aiMode.label,
                            icon: "sparkles",
                            tint: .blue
                        )
                        statusTile(
                            title: "云端同步",
                            value: settings.syncEnabled ? "已开启" : "仅本机",
                            icon: settings.syncEnabled ? "arrow.triangle.2.circlepath.circle.fill" : "iphone",
                            tint: settings.syncEnabled ? .teal : .secondary
                        )
                    }
                }
                .padding(12)
                .background(
                    LinearGradient(
                        colors: [Color.blue.opacity(0.12), Color.teal.opacity(0.08)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    in: RoundedRectangle(cornerRadius: 22, style: .continuous)
                )
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                .listRowBackground(Color.clear)
            }

            Section {
                Picker("转写引擎", selection: $settings.speechEngine) {
                    ForEach(SpeechEngineChoice.allCases) { Text($0.label).tag($0) }
                }.accessibilityIdentifier("speech.engine")
                Picker("识别语言", selection: $settings.speechLocale) {
                    ForEach(locales, id: \.0) { Text($0.1).tag($0.0) }
                }
                NavigationLink("下载或导入独立模型") { ModelCenterView() }
                    .accessibilityIdentifier("models.open")
                if !speechInfo.isEmpty {
                    LabeledContent("识别引擎", value: speechInfo)
                        .font(.footnote)
                }
            } header: {
                Label("本机转写", systemImage: "waveform")
            } footer: {
                Text("语音转文字全部在 iPhone 本机完成，原始音频绝不上传。")
            }
            .task(id: settings.speechLocale + settings.speechEngine.rawValue) {
                speechInfo = await SpeechService.describe(locale: settings.locale, engine: settings.speechEngine)
            }

            Section {
                NavigationLink {
                    VoiceprintView()
                } label: {
                    Label("声纹库与匹配", systemImage: "person.wave.2")
                }
                .accessibilityIdentifier("voice.openLibrary")
            } header: {
                Text("本机声纹")
            } footer: {
                Text("由已授权的单人语音录入声纹；匹配结果仅供参考，声纹不上传或同步。")
            }

            Section {
                NavigationLink { PeopleView() } label: {
                    Label("人物、别名与术语", systemImage: "person.text.rectangle")
                }
                .accessibilityIdentifier("corrections.people")
            } footer: {
                Text("系统自动从通话标题、纪要和校对记录中提取人物与同音别名并留在本机。")
            }

            Section {
                NavigationLink {
                    AISettingsView()
                } label: {
                    LabeledContent("整理方式", value: settings.aiMode.label)
                }
                Toggle("转写完成后自动整理", isOn: $settings.autoAnalyze)
                if !settings.autoAnalyze {
                    Text("仅保存转写，不自动生成纪要或规则候选；可在录音详情手动整理。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } header: {
                Label("AI 纪要与待办提取", systemImage: "sparkles")
            }

            #if RH_PRIVATE_VAULT
            PrivateVaultSettingsSection()
            #endif

            Section {
                NavigationLink {
                    SyncSettingsView()
                } label: {
                    LabeledContent("多设备同步", value: settings.syncEnabled ? "已开启" : "未开启")
                }
            } header: {
                Label("多端协同", systemImage: "arrow.triangle.2.circlepath")
            } footer: {
                Text("可选。只同步文字、摘要和待办，不同步音频文件。需要连接你自己部署的 HTTPS 同步服务。")
            }

            Section {
                Button {
                    exportURL = makeExport()
                } label: {
                    Label("生成 JSON 备份文件", systemImage: "arrow.down.doc")
                }
                if let url = exportURL {
                    ShareLink(item: url) {
                        Label("导出 / 分享备份文件", systemImage: "square.and.arrow.up")
                    }
                }
                Button {
                    showBackupImporter = true
                } label: {
                    Label("从 JSON 备份恢复数据", systemImage: "arrow.up.doc")
                }
                if !backupImportNotice.isEmpty {
                    Text(backupImportNotice)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                LabeledContent("本机录音总数", value: "\(store.recordings.count)")
                LabeledContent("本机待办总数", value: "\(store.todos.count)")
            } header: {
                Label("数据与备份", systemImage: "externaldrive")
            }

            Section {
                LabeledContent("版本", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0")
                LabeledContent("设备标识", value: settings.deviceId)
                    .font(.footnote)
                Button("重新查看功能引导") {
                    settings.onboarded = false
                }
            } header: {
                Label("关于", systemImage: "info.circle")
            } footer: {
                Text("使用免费个人 Apple ID 侧载安装时，签名每 7 天到期一次，在电脑上重新运行安装命令即可续期，App 内的录音与待办数据不会丢失。")
            }
        }
        .navigationTitle("设置")
        .fileImporter(
            isPresented: $showBackupImporter,
            allowedContentTypes: [.json, .plainText],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                do {
                    let data = try Data(contentsOf: url)
                    let s = try store.importBackupJSON(data)
                    backupImportNotice = "已恢复 \(s.recordingsImported) 条录音、\(s.todosImported) 条待办（跳过 \(s.skippedOrDone) 条已处理项）"
                } catch {
                    backupImportNotice = "恢复失败：\(error.localizedDescription)"
                }
            case .failure(let error):
                backupImportNotice = "选择文件失败：\(error.localizedDescription)"
            }
        }
    }

    private func statusTile(title: String, value: String, icon: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(systemName: icon)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(tint)
            Text(value)
                .font(.caption.weight(.bold))
                .lineLimit(1)
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func makeExport() -> URL? {
        guard let data = try? store.exportJSON() else { return nil }
        let name = "recording-helper-\(Date().formatted(.iso8601.year().month().day())).json"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        return (try? data.write(to: url)) != nil ? url : nil
    }
}

struct AISettingsView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(Processor.self) private var processor
    @State private var key = ""
    @State private var testResult = ""
    @State private var testing = false
    @State private var showConsent = false
    @State private var confirmClearKey = false

    var body: some View {
        @Bindable var settings = settings
        Form {
            Section {
                Picker("整理方式", selection: $settings.aiMode) {
                    ForEach(AIMode.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } header: {
                Text("模式选择（切换本地模型不会丢失在线 Key）")
            } footer: {
                switch settings.aiMode {
                case .off:
                    Text("不用大模型，按原文规则筛选候选事项；不是 AI 深度纪要。已保存的在线 API Key 仍保留在钥匙串中。")
                case .onDevice:
                    Text("使用 Apple 智能（FoundationModels）本机模型整理，文字不离开手机。已保存的在线 API Key 完整保留，随时可一键切回在线模型。")
                case .localGGUF:
                    Text("使用模型中心安装的 Qwen GGUF 在本机整理，无需 Apple 智能。已保存的在线 API Key 完整保留。")
                case .remote:
                    Text("转写后的文字会通过 HTTPS 发送给你配置的服务商接口；原始录音文件不会上传。切回本机模型时此处的 API Key 会自动保留。")
                }
            }

            if settings.aiMode != .remote && !settings.apiKey.isEmpty {
                Section("已保留的在线密钥") {
                    let pName = LlmProvider.byId(settings.providerId)?.name ?? settings.providerId
                    Label("已保存 \(pName)（\(settings.remoteModel)）的 API Key", systemImage: "key.fill")
                        .font(.subheadline)
                        .foregroundStyle(.green)
                    Button {
                        Haptics.medium()
                        if settings.remoteConsentAt == nil {
                            settings.remoteConsentAt = Date().timeIntervalSince1970 * 1000
                        }
                        settings.aiMode = .remote
                    } label: {
                        Label("一键切回在线模型（直接使用已存密钥）", systemImage: "bolt.horizontal.circle.fill")
                    }
                }
            }

            Section {
                Toggle("转写后自动逐处校对", isOn: $settings.autoCorrection)
                    .disabled(settings.aiMode == .off)
            } footer: {
                Text("先根据本条录音上下文和本机人物库自动校对，再生成纪要与待办。")
            }
            if settings.aiMode == .localGGUF {
                Section {
                    NavigationLink("安装或检查离线纪要模型") { ModelCenterView() }
                }
            }

            if settings.aiMode == .remote {
                Section {
                    Button {
                        Haptics.medium()
                        if !key.isEmpty && key != settings.apiKey { settings.apiKey = key }
                        settings.aiMode = OnDeviceEngine.availability.ok ? .onDevice : .localGGUF
                    } label: {
                        Label("切回本机模型（保留当前在线 API Key）", systemImage: "cpu")
                    }
                }

                Section("服务商配置（BYOK · 密钥自动保存在钥匙串）") {
                    Picker("预设服务商", selection: $settings.providerId) {
                        ForEach(LlmProvider.all) { Text($0.name).tag($0.id) }
                    }
                    .onChange(of: settings.providerId) { _, id in
                        guard let p = LlmProvider.byId(id) else { return }
                        settings.remoteApi = p.api
                        let nextUrl = settings.savedBaseUrl(for: p)
                        if !nextUrl.isEmpty { settings.remoteBaseUrl = nextUrl }
                        let nextModel = settings.savedModel(for: p)
                        if !nextModel.isEmpty { settings.remoteModel = nextModel }
                        settings.remoteConcurrency = settings.savedConcurrency(for: p)
                        key = settings.apiKey
                    }
                    TextField("接口地址（https://…）", text: $settings.remoteBaseUrl)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("模型名称", text: $settings.remoteModel)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Picker("接口协议", selection: $settings.remoteApi) {
                        Text("OpenAI 兼容").tag(LlmApi.openai)
                        Text("Anthropic 兼容").tag(LlmApi.anthropic)
                    }
                    Picker("并发上限（最高 256 路）", selection: $settings.remoteConcurrency) {
                        let choices = (AppSettings.remoteConcurrencyOptions + [settings.remoteConcurrency]).reduce(into: [Int]()) { list, value in
                            if !list.contains(value) { list.append(value) }
                        }.sorted()
                        ForEach(choices, id: \.self) { n in
                            Text(AppSettings.remoteConcurrencyOptions.contains(n) ? "\(n) 路" : "\(n) 路（自定义）").tag(n)
                        }
                    }
                    Stepper("当前并发路数：\(settings.remoteConcurrency) 路（可设 1–256）", value: $settings.remoteConcurrency, in: 1...AppSettings.maxRemoteConcurrency)
                    SecureField("API Key（保存在 iOS 钥匙串，切换模型不丢失）", text: $key)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onSubmit { settings.apiKey = key }
                    if let p = LlmProvider.byId(settings.providerId) {
                        Text(p.note)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("隐私确认与连通性测试") {
                    Button {
                        if settings.remoteConsentAt == nil { showConsent = true } else { settings.remoteConsentAt = nil }
                    } label: {
                        HStack {
                            Image(systemName: settings.remoteConsentAt == nil ? "hand.raised.fill" : "checkmark.shield.fill")
                                .foregroundStyle(settings.remoteConsentAt == nil ? .orange : .green)
                            Text(settings.remoteConsentAt == nil ? "我已了解转写文字会发送给所选服务商" : "已授权发送转写文字与自动校对")
                        }
                    }
                    Toggle("允许此连接逐处校对文字", isOn: Binding(
                        get: { settings.remoteCorrectionAllowed },
                        set: { settings.remoteCorrectionAllowed = $0 }
                    ))
                    .disabled(!settings.remoteReady)

                    Button {
                        settings.apiKey = key
                        if settings.remoteConsentAt == nil {
                            settings.remoteConsentAt = Date().timeIntervalSince1970 * 1000
                        }
                        testing = true
                        Task {
                            do {
                                testResult = "成功：" + (try await RemoteEngine(api: settings.remoteApi, baseUrl: settings.remoteBaseUrl, apiKey: key, model: settings.remoteModel, maxConcurrency: settings.remoteConcurrency).test())
                            } catch {
                                testResult = "失败：\(error.localizedDescription)"
                            }
                            testing = false
                        }
                    } label: {
                        HStack {
                            if testing { ProgressView().controlSize(.small) }
                            Text(testing ? "正在测试连接…" : "保存密钥并测试连接")
                        }
                    }
                    .disabled(testing || key.isEmpty)

                    if !testResult.isEmpty {
                        let ok = testResult.hasPrefix("成功")
                        Label(testResult, systemImage: ok ? "checkmark.circle.fill" : "xmark.octagon.fill")
                            .font(.footnote)
                            .foregroundStyle(ok ? .green : .red)
                    }

                    if !key.isEmpty || !settings.apiKey.isEmpty {
                        Button("清除当前服务商已保存的 API Key", role: .destructive) {
                            confirmClearKey = true
                        }
                        .font(.footnote)
                    }
                }
            }

            if settings.aiMode != .off {
                Section {
                    Button {
                        processor.kick(force: true)
                    } label: {
                        Label("立即整理所有待整理的录音", systemImage: "sparkles")
                    }
                }
            }
        }
        .navigationTitle("AI 整理")
        .onAppear { key = settings.apiKey }
        .onDisappear { if !key.isEmpty && key != settings.apiKey { settings.apiKey = key } }
        .alert("发送文字给在线模型", isPresented: $showConsent) {
            Button("同意") {
                if !key.isEmpty && key != settings.apiKey { settings.apiKey = key }
                settings.remoteConsentAt = Date().timeIntervalSince1970 * 1000
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("整理时，录音转写出的文字会通过 HTTPS 发送到 \(settings.remoteBaseUrl)。录音文件本身不会上传。")
        }
        .confirmationDialog("确定从钥匙串清除当前已保存的 API Key？如果只是想改用本地模型，直接切换上方模式即可，无需清除密钥。", isPresented: $confirmClearKey, titleVisibility: .visible) {
            Button("清除 API Key", role: .destructive) {
                key = ""
                settings.clearSavedApiKey()
            }
            Button("保留密钥并切回本机模型") {
                settings.aiMode = OnDeviceEngine.availability.ok ? .onDevice : .localGGUF
            }
            Button("取消", role: .cancel) {}
        }
    }
}

struct SyncSettingsView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(AppModel.self) private var app
    @EnvironmentObject var store: Store
    @State private var token = ""
    @State private var testResult = ""
    @State private var syncing = false

    var body: some View {
        @Bindable var settings = settings
        Form {
            Section {
                Toggle("开启多设备同步", isOn: $settings.syncEnabled)
                TextField("服务器地址（https://…）", text: $settings.syncUrl)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                SecureField("同步密钥（X-Auth-Token）", text: $token)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } header: {
                Text("同步服务器")
            } footer: {
                Text("同一个密钥对应同一个工作空间。只同步录音的文字、摘要和待办，不同步原始音频。")
            }

            Section("连接与同步") {
                Button {
                    settings.syncToken = token
                    Task { testResult = await SyncClient.test(settings: settings) }
                } label: {
                    Label("测试服务器连接", systemImage: "network")
                }

                Button {
                    settings.syncToken = token
                    syncing = true
                    Task { await app.syncNow(); syncing = false }
                } label: {
                    HStack {
                        if syncing { ProgressView().controlSize(.small) }
                        Label(syncing ? "同步中…" : "立即同步", systemImage: "arrow.triangle.2.circlepath")
                    }
                }
                .disabled(!settings.syncEnabled || syncing || token.isEmpty)

                if !testResult.isEmpty {
                    let ok = testResult.hasPrefix("连接成功")
                    Label(testResult, systemImage: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(ok ? .green : .red)
                }
                if !settings.syncStatus.isEmpty {
                    Text(settings.syncStatus)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                Button("从头重新同步", role: .destructive) {
                    settings.syncToken = token
                    store.resetSync()
                    Task { await app.syncNow() }
                }
            } footer: {
                Text("更换服务器或需要全量对齐时使用：将本机全部文字记录与待办重新标记为待上传并从游标 0 同步。")
            }
        }
        .navigationTitle("多设备同步")
        .onAppear { token = settings.syncToken }
        .onDisappear { if token != settings.syncToken { settings.syncToken = token } }
    }
}

struct OnboardingView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZStack {
                LinearGradient(
                    colors: [
                        Color.blue.opacity(0.14),
                        Color.purple.opacity(0.08),
                        Color.clear
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .ignoresSafeArea()

                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 10) {
                                Image(systemName: "waveform.circle.fill")
                                    .font(.system(size: 40))
                                    .foregroundStyle(.blue)
                                Text("录音助手")
                                    .font(.largeTitle.weight(.bold))
                            }
                            Text("把录音变成可核对的纪要和待办")
                                .font(.title3.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.bottom, 4)

                        GlassEffectContainer(spacing: 12) {
                            VStack(spacing: 12) {
                                featureCard(
                                    "mic.fill",
                                    tint: .red,
                                    title: "随时录音或导入",
                                    text: "支持应用内锁屏后台录音，或从系统“语音备忘录”“文件”分享导入。"
                                )
                                featureCard(
                                    "waveform",
                                    tint: .blue,
                                    title: "100% 本机离线转写",
                                    text: "调用 iPhone 自带离线语音引擎在本机转写，原始音频永不上传。"
                                )
                                featureCard(
                                    "sparkles",
                                    tint: .purple,
                                    title: "AI 纪要与待办提取",
                                    text: "优先使用 Apple 智能本机模型；也可在设置中配置你自己的在线大模型密钥（BYOK）。"
                                )
                                featureCard(
                                    "quote.opening",
                                    tint: .orange,
                                    title: "每条待办均附原文依据",
                                    text: "AI 提取的待办自动附上原话引文并标记“待核对”，确认无误后可一键写入系统提醒事项。"
                                )
                                featureCard(
                                    "phone.badge.waveform",
                                    tint: .teal,
                                    title: "支持导入 iOS 通话录音",
                                    text: "iOS 通话录音保存在“备忘录”中。长按备忘录录音 > 分享 > 存储到“文件”或直接分享至录音助手即可整理。"
                                )
                            }
                        }

                        Button {
                            settings.onboarded = true
                            dismiss()
                        } label: {
                            Text("开始使用录音助手")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                        }
                        .buttonStyle(.glassProminent)
                        .tint(.blue)
                        .padding(.top, 8)
                    }
                    .padding(24)
                }
            }
        }
        .interactiveDismissDisabled()
    }

    private func featureCard(_ icon: String, tint: Color, title: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon)
                .font(.title3.weight(.semibold))
                .foregroundStyle(tint)
                .frame(width: 38, height: 38)
                .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.headline)
                Text(text)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
}

#if RH_PRIVATE_VAULT
private struct PrivateVaultSettingsSection: View {
    @Environment(\.openURL) private var openURL
    @State private var enabled = PrivateVaultUploader.isEnabled
    @State private var wifiOnly = PrivateVaultUploader.wifiOnly
    @State private var offload = PrivateVaultUploader.offloadLocalProcessing
    @State private var snap = PrivateVaultUploader.currentSnapshot()
    @State private var syncing = false

    var body: some View {
        Section {
            LabeledContent("归档进度", value: "\(snap.uploadedCount) / \(snap.fileCount) 条")
            LabeledContent("当前通道", value: snap.channel)
            if !snap.updatedAt.isEmpty {
                LabeledContent("最近更新", value: String(snap.updatedAt.prefix(19)).replacingOccurrences(of: "T", with: " "))
                    .font(.footnote)
            }
            if !snap.lastError.isEmpty {
                Text(snap.lastError)
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
            if snap.needsLocalNetworkPermission {
                Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        openURL(url)
                    }
                } label: {
                    Label("前往系统设置开启“本地网络”权限", systemImage: "wifi.exclamationmark")
                }
            }
            Toggle("自动上传原始录音到 NAS", isOn: $enabled)
                .onChange(of: enabled) { _, val in
                    PrivateVaultUploader.isEnabled = val
                    if val { PrivateVaultUploader.backfillAllLocalAudio(force: true) }
                }
            Toggle("仅 Wi-Fi 上传（保护移动流量）", isOn: $wifiOnly)
                .onChange(of: wifiOnly) { _, val in PrivateVaultUploader.wifiOnly = val }
            Toggle("NAS 接管转写（跳过本机重型识别）", isOn: $offload)
                .onChange(of: offload) { _, val in PrivateVaultUploader.offloadLocalProcessing = val }
            Button {
                syncing = true
                PrivateVaultUploader.backfillAllLocalAudio(force: true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    snap = PrivateVaultUploader.currentSnapshot()
                    syncing = false
                }
            } label: {
                Label(syncing ? "正在同步到 NAS…" : "立即同步全部录音", systemImage: "arrow.triangle.2.circlepath")
            }
            .disabled(syncing || !enabled)
            Button {
                Task {
                    if let url = await PrivateVaultUploader.preferredWorkbenchURL() {
                        openURL(url)
                    }
                }
            } label: {
                Label("打开事件工作台", systemImage: "safari")
            }
        } header: {
            Label("NAS 录音归档与工作台", systemImage: "externaldrive.connected.to.line.below")
        } footer: {
            Text("仅个人自用构建可见。优先直连本地归档服务，外出自动切换到远程事件工作台。")
        }
        .onAppear { snap = PrivateVaultUploader.currentSnapshot() }
        .onReceive(NotificationCenter.default.publisher(for: PrivateVaultUploader.statusDidChangeNotification)) { _ in
            snap = PrivateVaultUploader.currentSnapshot()
        }
    }
}
#endif
