import ActionModels
import SwiftUI
import PhotosUI
import UIKit

struct ContentView: View {
    @State private var history = false
    @State private var editingItem: SessionController.RecentCommand?
    @State private var sendAfterHistory: SessionController.RecentCommand?
    @State private var pendingRetry: SessionController.RecentCommand?
    @State private var settings = false
    @State private var configured = ModelProfile.configured
    @EnvironmentObject private var session: SessionController

    @State private var referenceItem: PhotosPickerItem?
    @State private var loadingDesign = false
    @State private var command = ""
    @FocusState private var editing: Bool

    private func send() {
        if !loadingDesign && session.submit(command) {
            editing = false
            command = ""
        }
    }

    private func retry(_ item: SessionController.RecentCommand) {
        editing = false
        if session.interrupted != nil || session.design != nil {
            pendingRetry = item
        } else {
            session.resend(item)
        }
    }

    private var historyList: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(session.recent) { item in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(item.text)
                            HStack {
                                if item.image != nil { Label("含设计图", systemImage: "photo") }
                                if item.uiOnly { Text("应用内逐步操作") }
                                Spacer()
                                Button("编辑") { editingItem = item }
                                    .buttonStyle(.bordered)
                                    .accessibilityIdentifier("edit-recent")
                                Button("重新发送") {
                                    sendAfterHistory = item
                                    history = false
                                }.buttonStyle(.bordered)
                            }.font(.footnote)
                            if !item.trigger.isEmpty { Text("验收控件 · " + item.trigger).font(.caption) }
                        }
                    }.onDelete { session.removeRecent(at: $0) }
                } footer: {
                    Text("本机保留最近 10 条指令及附图，左滑可删除。重新发送将从头执行，可能重复之前的操作。")
                }
            }.navigationTitle("最近指令")
            .toolbar { Button("关闭") { history = false } }
            .navigationDestination(isPresented: Binding(
                get: { editingItem != nil }, set: { if !$0 { editingItem = nil } }
            )) {
                if let item = editingItem {
                    CommandEditor(item: item) { updated, sendNow in
                        editingItem = nil
                        if sendNow {
                            sendAfterHistory = updated
                            history = false
                        }
                    }
                }
            }
        }
    }

    var body: some View {
        VStack(spacing: 16) {
            VStack(spacing: 6) {
                Text("Stardive")
                    .font(.largeTitle.weight(.bold))
                Text(session.isRunning || session.isStarting ? session.label : "输入指令发送，或按住说话、松开执行。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(.top, editing ? 4 : 24)

            Button {
                settings = true
            } label: {
                Label(configured ? "模型设置 · 已保存" : "模型设置 · 待配置", systemImage: "gearshape")
            }
            .disabled(session.isRunning || session.isStarting || session.checkingVoice || session.holding)
            .sheet(isPresented: $settings, onDismiss: {
                configured = ModelProfile.configured
            }) { StardiveSettings() }
            .onReceive(NotificationCenter.default.publisher(for: .init("USBProfileSaved"))) { _ in
                settings = false
                configured = ModelProfile.configured
            }
            if let interrupted = session.interrupted, !session.isRunning, !session.isStarting, !editing, !session.holding {
                VStack(alignment: .leading, spacing: 5) {
                    Text("上次中断 · " + interrupted).lineLimit(2).font(.subheadline)
                    HStack {
                        Button("继续上次任务") { session.resumeCheckpoint() }.buttonStyle(.borderedProminent)
                        Button("放弃", role: .destructive) { session.discardCheckpoint() }
                    }
                }
            }
            LevelBar(level: session.level)
                .frame(height: 6)
                .padding(.horizontal, 48)

            if session.holding {
                Text(session.draft.isEmpty ? "正在听…" : session.draft)
                    .font(.title3).padding(.horizontal).lineLimit(5)
            } else if !session.isRunning && !session.isStarting && !editing {
                HStack {
                    if !session.recent.isEmpty {
                        Button("历史指令") { history = true }
                            .disabled(loadingDesign)
                            .sheet(isPresented: $history, onDismiss: {
                                editingItem = nil
                                if let item = sendAfterHistory {
                                    sendAfterHistory = nil
                                    retry(item)
                                }
                            }) { historyList }
                    }
                    Button("配对 iCTRL") { Task { await session.pairOnly() } }
                    Button("测试语音（10 秒）") { Task { await session.checkVoice() } }
                }.buttonStyle(.bordered).disabled(session.checkingVoice)
                if let duration = session.durationText {
                    HStack {
                        Label("总耗时", systemImage: "stopwatch")
                        Spacer()
                        Text(duration).monospacedDigit().bold()
                    }
                    .foregroundStyle(.cyan)
                    .padding(14)
                    .background(.cyan.opacity(0.1), in: RoundedRectangle(cornerRadius: 14))
                    .padding(.horizontal, 20)
                    .accessibilityIdentifier("execution-duration")
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if !session.isRunning, !session.isStarting, !session.holding, !editing,
                       let last = session.recent.first {
                        HStack {
                            Text(last.text).lineLimit(2).font(.subheadline)
                            Spacer()
                            Button { retry(last) } label: {
                                Label("重新发送", systemImage: "arrow.clockwise")
                            }.buttonStyle(.bordered).disabled(loadingDesign || session.checkingVoice)
                                .accessibilityIdentifier("resend-last")
                        }
                    }
                    if !session.report.isEmpty && !session.holding {
                        Text(session.report).frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    ForEach(Array(session.utterances.enumerated()).filter { session.isRunning || session.recent.first?.text != $0.element }, id: \.offset) { _, text in
                        Text(text)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                    }
                    if session.isRunning || session.isStarting, !session.heard.isEmpty, session.heard != session.utterances.last {
                        Text(session.heard)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                    }
                }
                .padding(.horizontal, 20)
            }

            .confirmationDialog("从头执行将替换当前断点或已选设计图", isPresented: Binding(
                get: { pendingRetry != nil }, set: { if !$0 { pendingRetry = nil } }
            ), titleVisibility: .visible, presenting: pendingRetry) { item in
                Button("重新发送") { session.resend(item) }
                Button("取消", role: .cancel) {}
            } message: { item in Text(item.text) }
            .scrollDismissesKeyboard(.interactively)
            .onTapGesture { editing = false }

            if !session.problem.isEmpty && !editing {
                Text(session.problem)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }

            if !session.isRunning && !session.isStarting && !session.holding && !session.checkingVoice {
                Toggle("长任务 · 最多 60 次模型调用", isOn: $session.longTask)
                    .font(.footnote).padding(.horizontal, 24)
                Toggle("直启 App · 应用内逐步操作", isOn: $session.uiOnly)
                    .font(.footnote).padding(.horizontal, 24)
                HStack {
                    if session.design != nil {
                        Label("本次指令将对照设计图", systemImage: "photo")
                        Button("移除") { session.setDesign(nil) }
                    } else {
                        PhotosPicker(selection: $referenceItem, matching: .images) {
                            Label(loadingDesign ? "读取中…" : "添加设计图对照验证", systemImage: "photo.badge.plus")
                        }
                        .disabled(loadingDesign)
                        .onChange(of: referenceItem) { _, item in
                            guard let item else { return }
                            loadingDesign = true
                            Task {
                                let data = try? await item.loadTransferable(type: Data.self)
                                session.setDesign(data ?? Data())
                                referenceItem = nil
                                loadingDesign = false
                            }
                        }
                    }
                }.font(.footnote)
                if session.design != nil || session.uiOnly {
                    TextField("可选 · 点击哪个控件后再验收", text: $session.verifyAfter)
                        .textFieldStyle(.roundedBorder).padding(.horizontal)
                }
                HStack(spacing: 12) {
                    TextField("输入要执行的指令", text: $command)
                        .focused($editing)
                        .submitLabel(.send)
                        .onSubmit(send)
                        .autocorrectionDisabled()
                        .padding(14)
                        .background(.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 14))
                        .accessibilityIdentifier("command-input")
                    Button("发送", action: send)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("command-send")
                }
                .padding(.horizontal, 24)
            }

            Group {
                if session.isRunning {
                    HStack(spacing: 14) {
                        if let duration = session.durationText {
                            Text("总耗时 " + duration).monospacedDigit()
                        } else if let start = session.submittedAt {
                            ProgressView()
                            Text(session.phase == .thinking ? "正在处理" : session.label)
                            Text(start, style: .timer).monospacedDigit()
                        }
                        Spacer()
                        Button("取消", role: .destructive) { Task { await session.stop() } }
                            .buttonStyle(.bordered)
                    }.frame(height: 56)
                } else {
                    if editing {
                        Button("收起键盘") { editing = false }
                    } else {
                        TalkPad(session: session)
                        .frame(height: 56)
                        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
                            session.releasePress(cancel: true)
                        }
                        .onDisappear { session.releasePress(cancel: true) }
                    }
                }
            }
            .padding(.horizontal, 24)
            .padding(.bottom, editing ? 4 : 16)
        }
    }
}

private struct TalkPad: UIViewRepresentable {
    @ObservedObject var session: SessionController

    func makeUIView(context: Context) -> UIButton {
        let button = UIButton(type: .custom)
        button.configuration = .filled()
        button.accessibilityIdentifier = "talk-button"
        button.addAction(UIAction { [weak session] _ in session?.press() }, for: .touchDown)
        button.addAction(UIAction { [weak session] _ in session?.releasePress() }, for: .touchUpInside)
        button.addAction(UIAction { [weak session] _ in session?.releasePress(cancel: true) },
                         for: [.touchUpOutside, .touchCancel, .touchDragExit])
        return button
    }

    func updateUIView(_ button: UIButton, context: Context) {
        button.isEnabled = !session.isStarting && !session.checkingVoice
        var style = UIButton.Configuration.filled()
        style.title = session.holding ? "松开执行" : session.isStarting ? "正在准备…" : "按住说话"
        style.image = UIImage(systemName: session.holding ? "waveform" : "mic.fill")
        style.imagePadding = 8
        style.cornerStyle = .large
        style.baseBackgroundColor = session.holding ? .systemGreen : .systemBlue
        button.configuration = style
    }
}

private struct CommandEditor: View {
    @EnvironmentObject private var session: SessionController
    let item: SessionController.RecentCommand
    let finish: (SessionController.RecentCommand, Bool) -> Void
    @State private var text: String
    @State private var trigger: String
    @State private var failed = false

    init(item: SessionController.RecentCommand, finish: @escaping (SessionController.RecentCommand, Bool) -> Void) {
        self.item = item
        self.finish = finish
        _text = State(initialValue: item.text)
        _trigger = State(initialValue: item.trigger)
    }

    private func save(sendNow: Bool) {
        do {
            let updated = try session.editRecent(id: item.id, text: text, trigger: trigger)
            finish(updated, sendNow)
        } catch { failed = true }
    }

    var body: some View {
        Form {
            Section("指令内容") {
                TextEditor(text: $text)
                    .frame(minHeight: 140)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("recent-text")
            }
            if item.uiOnly || item.image != nil {
                Section("验证设置") {
                    if item.uiOnly { Label("应用内逐步操作", systemImage: "hand.tap") }
                    if item.image != nil { Label("保留原设计图", systemImage: "photo") }
                    TextField("验收控件（可选）", text: $trigger)
                        .accessibilityIdentifier("recent-trigger")
                }
            }
            Section {
                Button("保存并发送") { save(sendNow: true) }
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } footer: {
                Text("保存会更新这条历史指令。发送将从头执行。")
            }
        }
        .navigationTitle("编辑指令")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") { save(sendNow: false) }
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .alert("未能保存指令，请返回历史列表后重试。", isPresented: $failed) { Button("好") {} }
    }
}

private struct LevelBar: View {
    let level: Float

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.12))
                Capsule()
                    .fill(.cyan)
                    .frame(width: max(6, proxy.size.width * CGFloat(level)))
                    .animation(.linear(duration: 0.1), value: level)
            }
        }
    }
}

struct ModelProfile: Codable {
    let endpoint: URL
    let model: String
    let key: String
    static var isCustom: Bool {
        get { UserDefaults.standard.bool(forKey: "usePrivateModel") || SecretStore.get(.customModel) != nil }
        set { UserDefaults.standard.set(newValue, forKey: "usePrivateModel") }
    }
    static var configured: Bool { isCustom ? load() != nil : SecretStore.get(.openrouter) != nil }
    static func load() -> Self? {
        guard let raw = SecretStore.get(.customModel),
              let profile = try? JSONDecoder().decode(Self.self, from: Data(raw.utf8)),
              CustomEndpoint.resolve(profile.endpoint.absoluteString) == profile.endpoint else { return nil }
        return profile
    }
    static func usesTextOnly(_ name: String) -> Bool {
        guard let custom = Bundle.main.object(forInfoDictionaryKey: "StardiveTextOnlyModel") as? String,
              !custom.isEmpty else { return false }
        return name.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(custom) == .orderedSame
    }
    var client: ChatCompletionsActionModel {
        let fast = UserDefaults.standard.object(forKey: "fastFlash") as? Bool ?? true
        let options = CustomEndpoint.fastOptions(model: model, enabled: fast)
        return ChatCompletionsActionModel(.init(endpoint: endpoint, apiKey: key, model: model, extraBody: options, timeout: 60, sendsScreenshot: !Self.usesTextOnly(model)))
    }
}

private struct StardiveSettings: View {
    @Environment(\.dismiss) private var dismiss
    @State private var custom = ModelProfile.isCustom || SecretStore.get(.openrouter) == nil
    @AppStorage("fastFlash") private var fastFlash = true
    @State private var address = ModelProfile.load()?.endpoint.absoluteString ?? ""
    @State private var model = ModelProfile.load()?.model ?? ""
    @State private var token = ""
    @State private var error = ""
    @State private var hasCustom = ModelProfile.load() != nil
    @State private var hasRouter = SecretStore.get(.openrouter) != nil

    private func save() {
        let value = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.utf8.allSatisfy({ (33...126).contains($0) }) else { error = "密钥不能包含空格或换行。"; return }
        if custom {
            guard let url = CustomEndpoint.resolve(address) else { error = "请输入 HTTPS 地址，不能带账号、密码或查询参数。"; return }
            let id = model.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty else { error = "请填写服务商提供的模型 ID。"; return }
            let old = ModelProfile.load()
            guard !value.isEmpty || old?.endpoint == url else { error = "新增或更换地址时，请填写该服务的密钥。"; return }
            let profile = ModelProfile(endpoint: url, model: id, key: value.isEmpty ? old?.key ?? "" : value)
            guard !profile.key.isEmpty, let data = try? JSONEncoder().encode(profile),
                  SecretStore.set(String(decoding: data, as: UTF8.self), for: .customModel) else { error = "钥匙串保存失败。"; return }
        } else {
            guard value.isEmpty ? hasRouter : (value.hasPrefix("sk-or-") && SecretStore.set(value, for: .openrouter)) else {
                error = "请填写有效的 OpenRouter 密钥。"; return
            }
            SecretStore.remove(.customModel)
            guard SecretStore.get(.customModel) == nil else { error = "未能移除自定义配置。"; return }
        }
        ModelProfile.isCustom = custom
        token = ""
        dismiss()
    }
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("服务", selection: $custom) {
                        Text("自定义接口").tag(true)
                        Text("OpenRouter").tag(false)
                    }.pickerStyle(.segmented)
                    .onChange(of: custom) { _,_ in token = ""; error = "" }
                }
                Section(custom ? "OpenAI 兼容 · Chat Completions" : "OpenRouter") {
                    if custom {
                        Text("API 地址").font(.caption)
                        TextField("https://api.example.com/v1", text: $address, axis: .vertical)
                            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                            .onChange(of: address) { _,_ in token = "" }
                        if let url = CustomEndpoint.resolve(address) {
                            Text("请求地址  " + url.absoluteString).font(.footnote).foregroundStyle(.secondary)
                        }
                        if !CustomEndpoint.fastOptions(model: model, enabled: true).isEmpty {
                            Toggle("快速模式", isOn: $fastFlash)
                            Text("下次启动时请求关闭深度思考。复杂任务或接口不兼容时可关闭快速模式。").font(.caption)
                        }
                        if ModelProfile.usesTextOnly(model) {
                            Text("此模型仅接收页面文字与控件信息，不发送截图。").font(.caption)
                        }
                        Text("模型 ID").font(.caption)
                        TextField("填写支持图像输入和流式输出的模型名", text: $model)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                    } else {
                        Text("DeepSeek V4.1 Flash · 备用 GPT-6.1 Terra")
                        if hasCustom { Text("保存为 OpenRouter 会移除已存的自定义配置。").foregroundStyle(.orange) }
                    }
                    Text("API Key · Bearer").font(.caption)
                    SecureField((custom ? hasCustom : hasRouter) ? "留空沿用同一地址的密钥" : "粘贴 API Key", text: $token)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    if !error.isEmpty { Text(error).foregroundStyle(.red) }
                    Button("保存并使用", action: save)
                    if custom ? hasCustom : hasRouter {
                        Button("删除本服务配置", role: .destructive) {
                            if custom {
                                ModelProfile.isCustom = true
                                SecretStore.remove(.customModel)
                                hasCustom = ModelProfile.load() != nil
                                address = ""; model = ""
                            } else {
                                SecretStore.remove(.openrouter)
                                hasRouter = SecretStore.get(.openrouter) != nil
                            }
                            token = ""; error = ""
                        }
                    }
                }
                Section("隐私与连接") {
                    Text("密钥保存在本机钥匙串。操作时，截图、界面文字和指令会发送给选中的服务。自定义接口不会回退到其他服务。")
                    Text("内网服务需要手机能访问该网络。未配置 Soniox 时使用 Apple 普通话识别。")
                }
            }.navigationTitle("模型设置")
             .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
        }
    }
}
