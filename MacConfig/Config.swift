import SwiftUI
@main struct SettingsApp:App {
    var body: some Scene {
        Window("Stardive · 模型配置",id:"main") { Panel() }
            .windowResizability(.contentSize)
    }
}
struct Panel:View {
    @State private var address=""
    @State private var model=""
    @State private var key=""
    @State private var busy=false
    @State private var failed=false
    @State private var status="正在连接…"
    @State private var saved=""
    func transact(_ save:Bool) {
        busy=true
        failed=false
        status = save ? "正在写入手机钥匙串…" : "正在读取手机配置…"
        let args = save ? ["action":"save","address":address,"model":model,"key":key] : ["action":"read"]
        Task {
            defer {busy=false}
            do {
                let fields=try await Task.detached { try Client.send(args) }.value
                address=fields["address"] ?? ""
                model=fields["model"] ?? ""
                saved=address
                key=""
                status=save ? "已写入 iPhone 钥匙串并回读确认。" : (address.isEmpty ? "已连接，尚未配置自定义接口。" : "已读取手机配置，密钥保留在手机上。")
            } catch { failed=true; status=error.localizedDescription }
        }
    }
    var body:some View {
        VStack(alignment:.leading,spacing:16) {
            Label("iPhone",systemImage:"iphone.gen3").font(.title2.bold())
            Text("用 USB 连接并在手机打开 Stardive 首页。保存前请停止当前会话。").foregroundStyle(.secondary)
            Divider()
            Grid(alignment:.leading,horizontalSpacing:14,verticalSpacing:14) {
                GridRow { Text("API 地址"); TextField("https://api.example.com/v1",text:$address)
                    .onChange(of: address) { _,_ in key="" } }
                GridRow {Text("模型 ID");TextField("支持图片输入和流式输出的模型名",text:$model)}
                GridRow {Text("API Key");SecureField(!saved.isEmpty && address == saved ? "留空沿用手机现有密钥" : "填写密钥，无需 Bearer 前缀",text:$key)}
            }.textFieldStyle(.roundedBorder).disabled(busy)
            Text("支持 HTTPS 的 OpenAI Chat Completions 接口，可填写 /v1 或完整请求地址。密钥仅存于手机。运行时屏幕内容及指令将发给所选服务。").font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            Divider()
            Text(status).foregroundColor(failed ? .red : .secondary).textSelection(.enabled)
            HStack {
                Button("重新读取"){transact(false)}
                Spacer()
                Button("保存到 iPhone"){transact(true)}.keyboardShortcut(.defaultAction)
                    .disabled(address.isEmpty || model.isEmpty || (key.isEmpty && address != saved))
            }.disabled(busy)
        }.padding(26).frame(width:550).task{transact(false)}
    }
}
