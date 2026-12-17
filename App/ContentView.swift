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
        if hasText && !loadingDesign && session.submit(command) {
            dismissInput()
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

    @ViewBuilder private var taskProgress: some View {
        if let plan = session.planProgress {
            VStack(alignment: .leading, spacing: 8) {
                Text("任务进度  \(plan.results.count)/\(plan.goals.count)  ·  " +
                     (!session.isRunning && !plan.completed ? "未完成" : plan.activity)).bold()
                ForEach(plan.titles.indices, id: \.self) { index in
                    let done = index < plan.results.count
                    let current = index == plan.results.count
                    Label(plan.titles[index], systemImage: done ? "checkmark.circle.fill" : (current ? "arrow.right.circle" : "circle"))
                        .foregroundStyle(done ? (dark ? Color.green : Color(red:0.04,green:0.47,blue:0.32)) : (current ? accent : Color.secondary))
                    if done {
                        Text(plan.results[index]).font(.caption).padding(.leading, 24)
                    } else if current && session.isRunning, let step = session.activeStep {
                        Text(step).font(.caption)
                    }
                }
            }.font(.subheadline).padding(12).background(.secondary.opacity(0.09), in: RoundedRectangle(cornerRadius: 12))
        }
        if !session.executedSteps.isEmpty {
            DisclosureGroup("已执行动作 · \(session.executedSteps.count)") {
                ForEach(Array(session.executedSteps.enumerated()), id: \.offset) { index, step in
                    Text("\(index + 1). \(step)").frame(maxWidth: .infinity, alignment: .leading)
                }
            }.font(.footnote)
        }
    }

    @FocusState private var triggerFocused: Bool
    private var busy: Bool { session.isRunning || session.isStarting || session.checkingVoice }
    private var typing: Bool { editing || triggerFocused }
    private var hasText: Bool { !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    @Environment(\.colorScheme) private var scheme
    private var dark: Bool { scheme == .dark }
    private var accent: Color { dark ? Color(red: 0.52, green: 0.76, blue: 1) : Color(red: 0.07, green: 0.33, blue: 0.77) }
    private var backdrop: [Color] {
        dark ? [Color(red: 0.048, green: 0.075, blue: 0.14), Color(red: 0.021, green: 0.035, blue: 0.067)]
             : [Color(red: 0.96, green: 0.976, blue: 1), Color(red: 0.918, green: 0.946, blue: 0.99)]
    }

    private func dismissInput() { editing = false; triggerFocused = false }

    private var topBar: some View {
        HStack(spacing: 10) {
            Text("Stardive").font(.system(size: 26, weight: .bold, design: .rounded))
            Spacer()
            if !session.recent.isEmpty {
                Button { dismissInput(); history = true } label: {
                    Image(systemName: "clock.arrow.circlepath").frame(width: 44, height: 44)
                }.accessibilityLabel("历史指令")
            }
            Button { dismissInput(); settings = true } label: {
                Image(systemName: "gearshape").frame(width: 44, height: 44)
                    .overlay(alignment: .topTrailing) {
                        if !configured { Circle().fill(.orange).frame(width: 8,height: 8).padding(6) }
                    }
            }.accessibilityLabel("设置")
        }
        .font(.system(size: 19, weight: .medium)).foregroundStyle(.primary)
        .disabled(busy || session.holding || loadingDesign)
        .padding(.leading, 22).padding(.trailing, 12).padding(.vertical, 6)
    }

    private var welcome: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            OrbitMark().frame(maxWidth: 290, maxHeight: 215).aspectRatio(1.35, contentMode: .fit)
                .accessibilityHidden(true)
            Text("想让我做什么？").font(.title.bold()).padding(.top, 14)
            if configured {
                Text("输入指令，或按住说话，松开执行")
                    .font(.subheadline).foregroundStyle(.secondary).padding(.top, 10)
            } else {
                Button("设置模型后开始使用") { settings = true }.padding(.top, 10)
            }
            Spacer(minLength: 0)
            Spacer(minLength: 0)
        }.frame(maxWidth: .infinity)
    }

    private var recentBar: some View {
        Group {
            if let last = session.recent.first, !busy, !typing, !session.holding, session.interrupted == nil {
                HStack(spacing: 6) {
                    Button { editingItem = last; history = true } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            Label("上次指令", systemImage: "clock").font(.caption).foregroundStyle(.secondary)
                            Text(last.text).font(.subheadline).lineLimit(2).multilineTextAlignment(.leading)
                        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityHint("编辑这条指令")
                    Button { retry(last) } label: {
                        Image(systemName: "arrow.clockwise").font(.body.weight(.semibold))
                            .frame(width: 42,height: 42).background(accent.opacity(0.1), in: Circle())
                    }.accessibilityLabel("重新发送").accessibilityIdentifier("resend-last")
                }.padding(.horizontal, 9).padding(.bottom, 8).disabled(loadingDesign)
            }
        }
    }

    private var conversation: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let interrupted = session.interrupted, !busy {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("任务已暂停", systemImage: "pause.circle").bold()
                        Text(interrupted).font(.subheadline).lineLimit(3)
                        HStack {
                            Button("继续执行") { dismissInput(); session.resumeCheckpoint() }.buttonStyle(.borderedProminent).tint(.blue)
                            Button("放弃", role: .destructive) { session.discardCheckpoint() }
                        }
                    }
                }
                if let text = session.utterances.last ?? (busy && !session.heard.isEmpty ? session.heard : nil) {
                    Text(text).padding(.horizontal, 16).padding(.vertical, 12)
                        .background(Color.blue.opacity(dark ? 0.21 : 0.1), in: RoundedRectangle(cornerRadius: 20))
                        .padding(.leading, 28).frame(maxWidth: .infinity, alignment: .trailing)
                }
                if let duration = session.durationText {
                    HStack {
                        Label(session.priorSeconds > 0 ? "累计执行" : "总耗时", systemImage: "stopwatch")
                        if session.priorSeconds > 0, let total = session.elapsed {
                            Text(String(format: "续跑 %.2f 秒", total - session.priorSeconds)).font(.caption)
                        }
                        Spacer()
                        Text(duration).monospacedDigit().bold()
                    }.font(.subheadline).foregroundStyle(accent).accessibilityIdentifier("execution-duration")
                }
                if !session.problem.isEmpty {
                    Label(session.problem, systemImage: "exclamationmark.circle").foregroundStyle(dark ? Color.orange : Color.brown).textSelection(.enabled)
                }
                if !session.report.isEmpty {
                    Text(session.report).lineSpacing(5).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if busy { taskProgress }
                else if session.planProgress != nil || !session.executedSteps.isEmpty {
                    DisclosureGroup("执行详情") { taskProgress.padding(.top, 8) }
                }
                if !busy, let item = session.recent.first, session.interrupted == nil {
                    HStack(spacing: 22) {
                        Button { editingItem = item; history = true } label: { Label("编辑指令", systemImage: "pencil") }
                        Button { retry(item) } label: { Label("重新发送", systemImage: "arrow.clockwise") }
                            .accessibilityIdentifier("resend-last")
                    }.font(.subheadline).disabled(loadingDesign)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(20)
        }.scrollDismissesKeyboard(.interactively)
    }

    private var options: some View {
        Menu {
            Toggle("长任务 · 最多 60 次模型调用", isOn: $session.longTask)
            Toggle("直启 App · 仅在应用内操作", isOn: $session.uiOnly)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "slider.horizontal.3")
                Text(session.uiOnly ? (session.longTask ? "应用内 · 长任务" : "应用内") : (session.longTask ? "长任务" : "标准"))
                    .lineLimit(1).minimumScaleFactor(0.8)
            }.font(.subheadline.weight(.medium)).frame(minHeight: 44)
        }.accessibilityLabel("任务模式").accessibilityValue(session.longTask ? "长任务" : "标准")
    }

    @ViewBuilder private var attachment: some View {
        if session.design != nil {
            Button { session.setDesign(nil) } label: { Image(systemName: "photo.badge.minus").frame(width: 40,height: 44) }
                .accessibilityLabel("移除设计图")
        } else {
            PhotosPicker(selection: $referenceItem, matching: .images) {
                Image(systemName: "photo").frame(width: 40, height: 44)
            }.accessibilityLabel("添加设计图对照验证").disabled(loadingDesign)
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
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if session.design != nil || session.uiOnly {
                if session.design != nil {
                    Label("已添加设计图", systemImage: "photo.fill").font(.caption).foregroundStyle(accent)
                }
                TextField("验收前要点击的控件（可选）", text: $session.verifyAfter)
                    .focused($triggerFocused).font(.subheadline).submitLabel(.next)
                    .onSubmit { editing = true }.padding(.vertical, 5)
                Divider()
            }
            TextField("输入指令…", text: $command, axis: .vertical)
                .focused($editing).lineLimit(1...5).autocorrectionDisabled()
                .padding(.vertical, 9).padding(.horizontal, 4)
                .accessibilityIdentifier("command-input")
                .disabled(session.holding)
            HStack(spacing: 10) {
                if !typing || hasText { attachment }
                options
                Spacer(minLength: 0)
                if typing {
                    Button { dismissInput() } label: {
                        Image(systemName: "keyboard.chevron.compact.down").frame(width: 36, height: 44)
                    }.accessibilityLabel("收起键盘")
                }
                if hasText {
                    Button(action: send) {
                        Image(systemName: "arrow.up").font(.title3.bold()).frame(width: 44, height: 44)
                            .foregroundStyle(.white).background(Color.blue.gradient, in: Circle())
                    }.accessibilityLabel("发送").accessibilityIdentifier("command-send")
                } else {
                    TalkPad(session: session)
                        .frame(width: typing ? 112 : 122, height: 46)
                        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
                            session.releasePress(cancel: true)
                        }
                        .onDisappear { session.releasePress(cancel: true) }
                }
            }.foregroundStyle(accent).font(.title3)
        }
        .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 12)
        .background(dark ? Color(red: 0.085, green: 0.115, blue: 0.18) : Color.white, in: RoundedRectangle(cornerRadius: 27))
        .overlay(RoundedRectangle(cornerRadius: 27).stroke(session.holding ? accent : Color.primary.opacity(dark ? 0.13 : 0.07), lineWidth: 1))
        .shadow(color: Color.blue.opacity(dark ? 0 : 0.07), radius: 16, y: 6)
        .disabled(loadingDesign)
    }

    private var activeBar: some View {
        HStack(spacing: 10) {
            ProgressView()
            Text(session.checkingVoice ? "正在测试语音" : (session.isStarting ? "正在准备" : session.phase == .thinking ? "正在处理" : session.label))
                .lineLimit(1)
            if let start = session.submittedAt {
                Text(start.addingTimeInterval(-session.priorSeconds), style: .timer).monospacedDigit().fixedSize()
            }
            Spacer()
            if session.isRunning {
                Button("取消", role: .destructive) { Task { await session.stop() } }.buttonStyle(.bordered)
            }
        }.padding(12).background(accent.opacity(0.1), in: RoundedRectangle(cornerRadius: 22))
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            if session.holding {
                VStack(spacing: 18) {
                    Spacer()
                    Image(systemName: "waveform").font(.largeTitle).foregroundStyle(accent)
                    Text(session.draft.isEmpty ? "正在听…" : session.draft).font(.title3).lineLimit(6)
                    LevelBar(level: session.level).frame(height: 5).padding(.horizontal, 42)
                    Text("移出按钮取消").font(.footnote).foregroundStyle(.secondary)
                    Spacer()
                }.padding(.horizontal,20).frame(maxWidth: .infinity)
            } else if busy || session.interrupted != nil || !session.report.isEmpty || !session.problem.isEmpty || session.durationText != nil {
                conversation
            } else {
                if typing {
                    Spacer()
                    OrbitMark().frame(width: 140, height: 106).accessibilityHidden(true)
                    Spacer()
                } else { welcome }
                recentBar.padding(.horizontal, 16)
            }
            Group {
                if busy { activeBar } else { composer }
            }.padding(.horizontal, 16).padding(.bottom, typing ? 8 : 14).padding(.top, 10)
        }
        .background(LinearGradient(colors: backdrop, startPoint: .top, endPoint: .bottom).ignoresSafeArea()
            .onTapGesture { dismissInput() })
        .tint(accent)
        .sheet(isPresented: $settings, onDismiss: { configured = ModelProfile.configured }) { StardiveSettings() }
        .sheet(isPresented: $history, onDismiss: {
            editingItem = nil
            if let item = sendAfterHistory { sendAfterHistory = nil; retry(item) }
        }) { historyList }
        .onReceive(NotificationCenter.default.publisher(for: .init("USBProfileSaved"))) { _ in
            settings = false
            configured = ModelProfile.configured
        }
        .confirmationDialog("从头执行将替换当前断点或已选设计图", isPresented: Binding(
            get: { pendingRetry != nil }, set: { if !$0 { pendingRetry = nil } }
        ), titleVisibility: .visible, presenting: pendingRetry) { item in
            Button("重新发送") { session.resend(item) }
            Button("取消", role: .cancel) {}
        } message: { item in Text(item.text) }
    }
}

private struct OrbitMark: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        Canvas { ctx, size in
            let r = min(size.width / 2.8, size.height / 2.35)
            let c = CGPoint(x: size.width / 2, y: size.height / 2)
            let ice = Color(red: 0.3, green: 0.91, blue: 1)
            let blue = Color(red: 0.18, green: 0.38, blue: 1)
            let violet = Color(red: 0.63, green: 0.39, blue: 1)
            ctx.translateBy(x: c.x, y: c.y)
            ctx.fill(Path(ellipseIn: CGRect(x:-r*1.55,y:-r*1.55,width:r*3.1,height:r*3.1)),
                     with: .radialGradient(Gradient(colors:[blue.opacity(scheme == .dark ? 0.38 : 0.14),blue.opacity(0)]), center:.zero, startRadius:0,endRadius:r*1.17))
            for i in 0..<56 {
                let a = Double(i) * 2.4
                let distance = r * (0.98 + Double(i % 9) * 0.046)
                let w = CGFloat(i % 3 + 1) / 1.6
                ctx.fill(Path(ellipseIn: CGRect(x:cos(a)*distance,y:sin(a)*distance*0.77,width:w,height:w)), with:.color(scheme == .dark ? .white.opacity(0.42) : blue.opacity(0.5)))
            }
            for i in 0..<48 {
                let t = CGFloat(i) / 47
                var line = Path()
                for j in 0...168 {
                    let a = CGFloat(j) * .pi / 84
                    let b = a * 3 + t * 4.1
                    let radius = r * (0.73 + 0.16 * sin(b) + 0.12 * t)
                    let point = CGPoint(x:radius*cos(a),y:radius*sin(a))
                    if j == 0 { line.move(to:point) } else { line.addLine(to:point) }
                }
                ctx.stroke(line, with:.linearGradient(Gradient(colors:[ice,blue,violet,ice]),startPoint:CGPoint(x:-r,y:-r*0.4),endPoint:CGPoint(x:r,y:r)),lineWidth:0.66)
            }
            var star = Path()
            star.move(to: CGPoint(x:0,y:-r*0.31))
            for _ in 0..<4 {
                star.addQuadCurve(to:CGPoint(x:r*0.31,y:0),control:CGPoint(x:r*0.04,y:-r*0.04))
                star = star.applying(CGAffineTransform(rotationAngle: -.pi/2))
            }
            ctx.fill(star, with: .color(scheme == .dark ? .white : blue))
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
        style.imagePadding = 6
        style.contentInsets = .init(top: 0, leading: 5, bottom: 0, trailing: 5)
        style.cornerStyle = .capsule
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
                Capsule().fill(.primary.opacity(0.12))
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
    @AppStorage("appAppearance") private var appearance = AppAppearance.system
    @EnvironmentObject private var session: SessionController
    @State private var diagnosing = false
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
                Section("外观") {
                    Picker("背景", selection: $appearance) {
                        ForEach(AppAppearance.allCases, id: \.self) { option in
                            Text(option.title).tag(option)
                        }
                    }.pickerStyle(.segmented).accessibilityIdentifier("appearance-picker")
                }
                Section("模型设置") {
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
                Section("设备与语音") {
                    Button("配对 iCTRL") {
                        diagnosing = true
                        Task { await session.pairOnly() }
                    }
                    Button("测试语音（10 秒）") {
                        diagnosing = true
                        Task { await session.checkVoice() }
                    }
                    if diagnosing {
                        if session.checkingVoice { LevelBar(level: session.level).frame(height: 5) }
                        Text(session.diagnosticMessage).font(.footnote)
                    }
                }.disabled(session.isStarting || session.checkingVoice)
                Section("隐私与连接") {
                    Text("密钥保存在本机钥匙串。操作时，截图、界面文字和指令会发送给选中的服务。自定义接口不会回退到其他服务。")
                    Text("内网服务需要手机能访问该网络。未配置 Soniox 时使用 Apple 普通话识别。")
                }
            }.navigationTitle("设置")
             .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
        }.preferredColorScheme(appearance.scheme)
    }
}
