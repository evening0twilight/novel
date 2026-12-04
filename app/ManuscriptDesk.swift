import AppKit
import Security
import SwiftUI
import UniformTypeIdentifiers

enum KeychainStore {
    private static let service = "local.novel.manuscriptdesk"

    static func load(account: String) -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data, let str = String(data: data, encoding: .utf8) else {
            return ""
        }
        return str
    }

    static func save(account: String, value: String) -> Bool {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let attrs: [String: Any] = [kSecValueData as String: data]
        let updateStatus = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
        if updateStatus == errSecSuccess { return true }
        var add = query
        add[kSecValueData as String] = data
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }

    static func mask(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.count <= 8 { return "••••" + String(trimmed.suffix(2)) }
        return String(trimmed.prefix(3)) + "••••" + String(trimmed.suffix(4))
    }
}

struct KeyTestStatus {
    var testing: Bool = false
    var ok: Bool? = nil
    var message: String = ""
}

struct Job: Identifiable, Decodable {
    let id: Int
    let kind, rel, route, status, message, result: String
    let created: Double
    var title: String { URL(fileURLWithPath: rel).deletingPathExtension().lastPathComponent }
    var role: String { kind == "review" ? "剧情审读" : "定稿归档" }
    var state: String {
        ["queued":"等待", "running":"处理中", "done":"已回信", "failed":"需处理", "outdated":"旧版本"][status] ?? status
    }
    var color: Color {
        switch status {
        case "done": return .teal
        case "failed": return .orange
        case "running": return .blue
        default: return .secondary
        }
    }
}

private let names = ["codex":"GPT-6.2 Astra · ChatGPT 订阅",
                     "openai":"GPT-6.2 Astra · OpenAI API",
                     "harness":"DeepSeek Harness · 已配置模型",
                     "deepseek":"DeepSeek Flash · 官方 API"]
private let ink = Color(red: 0.13, green: 0.33, blue: 0.29)

@MainActor
final class DeskModel: ObservableObject {
    @Published var root: URL
    @Published var jobs: [Job] = []
    @Published var ready = false
    @Published var notice = ""
    @Published var codex = "正在检查登录"
    @Published var harness = false
    @Published var review = UserDefaults.standard.string(forKey: "review") ?? "codex"
    @Published var archive = UserDefaults.standard.string(forKey: "archive") ?? "harness"
    @Published var openAIKeyMask: String? = nil
    @Published var deepSeekKeyMask: String? = nil
    @Published var keyTestStates: [String: KeyTestStatus] = [:]
    private var savedOpenAIKey = ""
    private var savedDeepSeekKey = ""
    private var worker: Process?
    private var input: FileHandle?
    private var generation = 0

    init() {
        let saved = UserDefaults.standard.string(forKey: "libraryPath")
        let parent = Bundle.main.bundleURL.deletingLastPathComponent()
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let initial = parent.path.hasPrefix("/Applications") ? documents : parent
        root = (saved.map { URL(fileURLWithPath: $0) } ?? initial.appendingPathComponent("协作书房")).resolvingSymlinksInPath()
        savedOpenAIKey = KeychainStore.load(account: "openai_api_key")
        savedDeepSeekKey = KeychainStore.load(account: "deepseek_api_key")
        openAIKeyMask = KeychainStore.mask(savedOpenAIKey)
        deepSeekKeyMask = KeychainStore.mask(savedDeepSeekKey)
    }
    var config: [String:Any] {
        ["op":"settings", "routes":["review":review, "archive":archive],
         "keys":["openai":savedOpenAIKey, "deepseek":savedDeepSeekKey]]
    }
    func replaceSavedKey(provider: String, newValue: String) {
        let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if provider == "openai" {
            _ = KeychainStore.save(account: "openai_api_key", value: trimmed)
            savedOpenAIKey = trimmed
            openAIKeyMask = KeychainStore.mask(trimmed)
        } else if provider == "deepseek" {
            _ = KeychainStore.save(account: "deepseek_api_key", value: trimmed)
            savedDeepSeekKey = trimmed
            deepSeekKeyMask = KeychainStore.mask(trimmed)
        }
        keyTestStates[provider] = KeyTestStatus(testing: false, ok: nil, message: "已安全更新至钥匙串")
        send(config)
    }
    func clearSavedKey(provider: String) {
        if provider == "openai" {
            KeychainStore.delete(account: "openai_api_key")
            savedOpenAIKey = ""
            openAIKeyMask = nil
        } else if provider == "deepseek" {
            KeychainStore.delete(account: "deepseek_api_key")
            savedDeepSeekKey = ""
            deepSeekKeyMask = nil
        }
        keyTestStates[provider] = KeyTestStatus(testing: false, ok: nil, message: "已清除保存的 Key")
        send(config)
    }
    func testKey(provider: String, draftKey: String) {
        let trimmed = draftKey.trimmingCharacters(in: .whitespacesAndNewlines)
        keyTestStates[provider] = KeyTestStatus(testing: true, ok: nil, message: "正在检测连接…")
        send(["op": "test_key", "provider": provider, "key": trimmed])
    }
    func send(_ command: [String:Any]) {
        guard let input else { notice = "后台尚未启动。"; return }
        do {
            var data = try JSONSerialization.data(withJSONObject: command)
            data.append(10)
            try input.write(contentsOf: data)
        } catch { notice = "无法连接本地后台，请重新启动。" }
    }
    func saveSettings() {
        UserDefaults.standard.set(review, forKey:"review")
        UserDefaults.standard.set(archive, forKey:"archive")
        send(config)
    }
    func start() {
        guard worker?.isRunning != true else { return }
        ready = false
        generation += 1
        let token = generation
        guard let script = Bundle.main.url(forResource:"desk", withExtension:"py") else {
            notice = "应用缺少后台程序，请重新构建。"; return
        }
        let p = Process(), pipeIn = Pipe(), pipeOut = Pipe()
        p.executableURL = URL(fileURLWithPath:"/usr/bin/python3")
        p.arguments = ["-B", "-u", script.path, root.path]
        p.standardInput = pipeIn
        p.standardOutput = pipeOut
        p.standardError = FileHandle.nullDevice
        p.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.generation == token else { return }
                self.ready = false
                self.input = nil
            }
        }
        do {
            try p.run()
            worker = p
            input = pipeIn.fileHandleForWriting
            send(config)
        } catch { notice = "后台启动失败。请确认 Mac 可运行 /usr/bin/python3。"; return }
        let reader = pipeOut.fileHandleForReading
        DispatchQueue.global(qos:.utility).async { [weak self] in
            var pending = Data()
            while true {
                let chunk = reader.availableData
                if chunk.isEmpty { break }
                pending.append(chunk)
                while let end = pending.firstIndex(of: 10) {
                    let line = Data(pending[..<end])
                    pending.removeSubrange(...end)
                    DispatchQueue.main.async {
                        if self?.generation == token { self?.receive(line) }
                    }
                }
            }
        }
    }
    func receive(_ data: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with:data) as? [String:Any] else { return }
        switch obj["event"] as? String {
        case "ready":
            ready = true
            codex = obj["codex"] as? String ?? ""
            harness = obj["harness"] as? Bool ?? false
        case "jobs":
            if let rows = obj["jobs"], let records = try? JSONSerialization.data(withJSONObject: rows),
               let parsed = try? JSONDecoder().decode([Job].self, from:records) { jobs = parsed }
        case "test_key_result":
            if let provider = obj["provider"] as? String {
                let ok = obj["ok"] as? Bool ?? false
                let msg = obj["message"] as? String ?? (ok ? "连接成功" : "检测失败")
                keyTestStates[provider] = KeyTestStatus(testing: false, ok: ok, message: msg)
            }
        case "error","fatal": notice = obj["message"] as? String ?? "后台处理失败。"
        default: break
        }
    }
    func changeRoot() {
        guard !jobs.contains(where: { ["running","queued"].contains($0.status) }) else {
            notice = "有稿件正在处理，完成后可切换书房。"; return
        }
        let picker = NSOpenPanel()
        picker.canChooseFiles = false; picker.canChooseDirectories = true
        picker.canCreateDirectories = true; picker.prompt = "使用这个文件夹"
        guard picker.runModal() == .OK, let location = picker.url, location != root else { return }
        generation += 1
        try? input?.close()
        worker = nil; input = nil; jobs = []; root = location.resolvingSymlinksInPath()
        UserDefaults.standard.set(location.path, forKey:"libraryPath")
        start()
    }
    func importFile(_ url: URL, book: String, kind: String) -> Bool {
        let shelf = book.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !shelf.isEmpty, !shelf.hasPrefix("."), !shelf.contains("/") else {
            notice = "请输入合适的书名。"; return false
        }
        let folder = root.appendingPathComponent(kind == "review" ? "送审" : "定稿归档").appendingPathComponent(shelf)
        let dest = folder.appendingPathComponent(url.lastPathComponent)
        guard ["txt","md"].contains(url.pathExtension.lowercased()),
              !url.lastPathComponent.hasPrefix("."),
              (try? url.resourceValues(forKeys:[.isSymbolicLinkKey]).isSymbolicLink) != true,
              dest.standardizedFileURL.path == dest.resolvingSymlinksInPath().standardizedFileURL.path
        else { notice = "请选择普通 Markdown 或 TXT 文件，以及未使用符号链接的目录。"; return false }
        do {
            let fm = FileManager.default
            try fm.createDirectory(at:folder, withIntermediateDirectories:true)
            guard !fm.fileExists(atPath:dest.path) else {
                notice = "这里已有同名稿件。请编辑书房里的原稿，或用新文件名交稿。"; return false
            }
            let scratch = folder.appendingPathComponent("." + UUID().uuidString)
            defer { try? fm.removeItem(at:scratch) }
            try fm.copyItem(at:url, to:scratch)
            try fm.moveItem(at:scratch, to:dest)
            return true
        } catch { notice = error.localizedDescription; return false }
    }
}

enum DeskWorkspaceTab: String, CaseIterable {
    case reviewStudio = "审校"
    case tasks = "交稿任务"
}

struct DeskView: View {
    @ObservedObject var desk: DeskModel
    @StateObject private var editorial = EditorialStore()
    @State private var workspaceTab: DeskWorkspaceTab = .reviewStudio
    @State private var selected: Int?
    @State private var settings = false
    @State private var importing = false
    @State private var filter = "all"
    @State private var preview = ""
    @State private var search = ""
    var rows: [Job] {
        desk.jobs.filter { (filter == "all" || $0.kind == filter) &&
            (search.isEmpty || $0.rel.localizedCaseInsensitiveContains(search)) }
    }
    var current: Job? { desk.jobs.first { $0.id == selected } }

    var body: some View {
        VStack(spacing:0) {
            HStack(spacing:13) {
                Image(systemName:"books.vertical.fill").font(.system(size:29)).foregroundStyle(ink)
                VStack(alignment:.leading, spacing:3) {
                    Text("书稿协作").font(.system(size:24,weight:.semibold,design:.serif))
                    Label(desk.root.lastPathComponent,systemImage:"folder").font(.caption).foregroundStyle(.secondary)
                }
                Picker("工作模式", selection: $workspaceTab) {
                    ForEach(DeskWorkspaceTab.allCases, id: \.self) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 170)
                .padding(.leading, 10)
                Spacer()
                Button { NSWorkspace.shared.open(desk.root) } label:{ Label("书房",systemImage:"folder") }
                Button { settings = true } label:{ Label("模型连接",systemImage:"slider.horizontal.3") }
                Button { importing = true } label:{ Label("交稿",systemImage:"plus") }
                    .buttonStyle(.borderedProminent).tint(ink).disabled(!desk.ready)
            }.padding(.horizontal,23).padding(.vertical,14)
            Divider()
            if workspaceTab == .reviewStudio {
                ReviewStudioView(desk: desk, store: editorial)
            } else {
            HSplitView {
                VStack(alignment:.leading,spacing:11) {
                    Picker("任务类型",selection:$filter) {
                        Text("全部").tag("all"); Text("审稿").tag("review"); Text("归档").tag("archive")
                    }.pickerStyle(.segmented).labelsHidden().padding(.horizontal,13)
                    TextField("搜索书名或章名",text:$search).textFieldStyle(.roundedBorder).padding(.horizontal,13)
                    if rows.isEmpty {
                        Text(desk.jobs.isEmpty ? "暂无交稿记录" : "没有匹配的稿件").foregroundStyle(.secondary)
                            .font(.callout).padding(.horizontal,18)
                        Spacer()
                    } else {
                        List(rows,selection:$selected) { job in
                            VStack(alignment:.leading,spacing:5) {
                                Text(job.title).font(.headline).lineLimit(1)
                                HStack {
                                    Text(job.role).foregroundStyle(.secondary)
                                    Spacer()
                                    Text(job.state).foregroundStyle(job.color)
                                }.font(.caption)
                            }.padding(.vertical,4).tag(job.id)
                        }.listStyle(.sidebar)
                    }
                }.padding(.top,16).frame(minWidth:205,idealWidth:245,maxWidth:340)
                Group {
                    if let job = current {
                        VStack(alignment:.leading,spacing:12) {
                            HStack {
                                Text(job.title).font(.system(size:24,weight:.medium,design:.serif)).lineLimit(2)
                                Spacer(); Text(job.state).foregroundStyle(job.color)
                            }
                            Text([job.rel,names[job.route] ?? job.route].joined(separator:"   ·   "))
                                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                            Divider()
                            if !job.message.isEmpty { Text(job.message).foregroundStyle(.orange).textSelection(.enabled) }
                            ScrollView {
                                Text(preview).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading)
                                    .font(.system(size:15)).lineSpacing(5)
                            }
                            HStack {
                                if !job.result.isEmpty {
                                    Button("在访达中显示回信") { NSWorkspace.shared.activateFileViewerSelecting([desk.root.appendingPathComponent(job.result)]) }
                                }
                                if job.status == "failed" {
                                    Button("按当前通道重试") { desk.send(["op":"retry","id":job.id]) }.disabled(!desk.ready)
                                }
                            }
                        }.padding(22)
                    } else {
                        VStack(alignment:.leading,spacing:15) {
                            Image(systemName:"book.pages").font(.system(size:34,weight:.light)).foregroundStyle(ink)
                            Text("从一章书稿开始").font(.system(size:26,weight:.medium,design:.serif))
                            Text("在 Gemini 的任务里说「用 novel 里的 chinese-novelist 写作」。Neon 可以直接送审、取回意见和提交定稿。用文件夹交稿时，可查看下方说明。")
                                .foregroundStyle(.secondary).lineSpacing(5).fixedSize(horizontal:false,vertical:true)
                            Button("查看交稿说明") { NSWorkspace.shared.open(desk.root.appendingPathComponent("Gemini 交稿说明.md")) }
                                .disabled(!desk.ready)
                        }.frame(maxWidth:400,alignment:.leading).padding(24)
                    }
                }.frame(minWidth:340,maxWidth:.infinity,maxHeight:.infinity)
            }
            }
            Divider()
            HStack {
                Circle().fill(desk.ready ? Color.teal : Color.gray).frame(width:7,height:7)
                Text(desk.ready ? "正在接收书稿" : "后台未就绪")
                if !desk.ready { Button("启动后台") { desk.start() }.buttonStyle(.link) }
                Spacer()
                Text("最近 \(desk.jobs.count) 项").foregroundStyle(.secondary)
            }.font(.caption).padding(.horizontal,19).padding(.vertical,8)
        }
        .frame(minWidth:880,idealWidth:1140,minHeight:540,idealHeight:720)
        .onAppear { desk.start() }
        .onChange(of:current.map { "\($0.id)-\($0.status)" }) {
            guard let j = current else { preview = ""; return }
            let path = j.result.isEmpty ? (j.kind == "review" ? "送审/" : "定稿归档/") + j.rel : j.result
            let url = desk.root.appendingPathComponent(path)
            preview = (try? String(contentsOf:url,encoding:.utf8)) ?? "稿件暂时不可读取。"
        }
        .sheet(isPresented:$settings) { Connections(desk:desk).interactiveDismissDisabled() }
        .sheet(isPresented:$importing) { Submission(desk:desk) }
        .alert("书稿协作",isPresented:Binding(get:{!desk.notice.isEmpty},set:{if !$0 {desk.notice=""}})) {
            Button("知道了"){desk.notice=""}
        } message:{Text(desk.notice)}
    }
}

struct Submission: View {
    @ObservedObject var desk: DeskModel
    @Environment(\.dismiss) var dismiss
    @State private var book = UserDefaults.standard.string(forKey:"lastBook") ?? ""
    @State private var kind = "review"
    @State private var file: URL?
    var body: some View {
        VStack(alignment:.leading,spacing:17) {
            Text("交付一章").font(.title2.bold())
            TextField("书名",text:$book).textFieldStyle(.roundedBorder)
            Picker("用途",selection:$kind) { Text("请 GPT 审读").tag("review"); Text("请 DeepSeek 整理定稿").tag("archive") }
            Button(file?.lastPathComponent ?? "选择 Markdown 或 TXT 稿件…") {
                let panel = NSOpenPanel()
                panel.allowedContentTypes = [.plainText,UTType(filenameExtension:"md") ?? .plainText]
                if panel.runModal() == .OK { file = panel.url }
            }
            Text("发送到 " + (names[kind == "review" ? desk.review : desk.archive] ?? "")).font(.caption).foregroundStyle(.secondary)
            HStack { Spacer(); Button("取消"){dismiss()}
                Button("发送稿件") {
                    if let file, desk.importFile(file,book:book,kind:kind) {
                        UserDefaults.standard.set(book,forKey:"lastBook"); dismiss()
                    }
                }.buttonStyle(.borderedProminent).tint(ink).disabled(file == nil || book.isEmpty || !desk.ready)
            }
        }.padding(24).frame(width:410)
    }
}

struct Connections: View {
    @ObservedObject var desk: DeskModel
    @Environment(\.dismiss) var dismiss
    @State private var draftOpenAIKey = ""
    @State private var draftDeepSeekKey = ""
    @State private var confirmClearProvider: String? = nil

    var body: some View {
        VStack(alignment:.leading,spacing:14) {
            Text("模型连接").font(.title2.bold())
            Text("Gemini Neon").font(.headline)
            Text("在 Gemini Mac 客户端用现有订阅写正文，通过 novel MCP 或书房文件夹收发稿件。").font(.callout).foregroundStyle(.secondary)
            Divider()
            Picker("GPT 审稿",selection:$desk.review) {
                Text(names["codex"]!).tag("codex"); Text(names["openai"]!).tag("openai")
            }
            Text(desk.codex + "。订阅与 API 分别计量。").font(.caption).foregroundStyle(.secondary)
            if desk.review == "openai" {
                apiKeyRow(
                    provider: "openai",
                    title: "OpenAI API Key",
                    savedMask: desk.openAIKeyMask,
                    draft: $draftOpenAIKey
                )
            }
            Divider()
            Picker("DeepSeek 归档",selection:$desk.archive) {
                Text(names["harness"]!).tag("harness"); Text(names["deepseek"]!).tag("deepseek")
            }
            Text((desk.harness ? "已检测到 dsh。" : "未检测到 dsh。") + "Harness 沿用其模型与计费配置。").font(.caption).foregroundStyle(.secondary)
            apiKeyRow(
                provider: "deepseek",
                title: "DeepSeek API Key",
                savedMask: desk.deepSeekKeyMask,
                draft: $draftDeepSeekKey
            )
            Text("API Key 加密保存在本机 macOS 钥匙串中，不会回显明文；留空不会覆盖或删除已保存的 Key。").font(.caption).foregroundStyle(.secondary)
            Divider()
            HStack { Button("更换书房…") { desk.changeRoot() }; Spacer()
                Button("完成"){
                    if !draftOpenAIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        desk.replaceSavedKey(provider: "openai", newValue: draftOpenAIKey)
                        draftOpenAIKey = ""
                    }
                    if !draftDeepSeekKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        desk.replaceSavedKey(provider: "deepseek", newValue: draftDeepSeekKey)
                        draftDeepSeekKey = ""
                    }
                    desk.saveSettings()
                    dismiss()
                }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width:540)
        .alert("清除已保存的 API Key？", isPresented: Binding(
            get: { confirmClearProvider != nil },
            set: { if !$0 { confirmClearProvider = nil } }
        )) {
            Button("确认清除", role: .destructive) {
                if let p = confirmClearProvider { desk.clearSavedKey(provider: p) }
                confirmClearProvider = nil
            }
            Button("取消", role: .cancel) { confirmClearProvider = nil }
        } message: {
            Text("将从本机钥匙串移除该通道已保存的 API Key。")
        }
    }

    @ViewBuilder
    private func apiKeyRow(provider: String, title: String, savedMask: String?, draft: Binding<String>) -> some View {
        let status = desk.keyTestStates[provider]
        let hasDraft = !draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if let mask = savedMask {
                    Label("已安全保存（\(mask)）", systemImage: "lock.shield.fill")
                        .font(.caption)
                        .foregroundStyle(.teal)
                    Spacer()
                    Button("清除") { confirmClearProvider = provider }
                        .font(.caption)
                        .buttonStyle(.link)
                        .foregroundStyle(.red)
                } else {
                    Text("未在钥匙串保存（若已配置环境变量或客户端凭据可留空）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            }
            HStack(spacing: 8) {
                SecureField(savedMask != nil ? "输入新 \(title) 以替换（留空保持不变）" : "输入 \(title)", text: draft)
                    .textFieldStyle(.roundedBorder)
                Button("替换保存") {
                    desk.replaceSavedKey(provider: provider, newValue: draft.wrappedValue)
                    draft.wrappedValue = ""
                }
                .disabled(!hasDraft)
                Button {
                    desk.testKey(provider: provider, draftKey: draft.wrappedValue)
                } label: {
                    if status?.testing == true {
                        ProgressView().controlSize(.small).frame(width: 28)
                    } else {
                        Text("检测")
                    }
                }
                .disabled(!desk.ready || status?.testing == true)
            }
            if let status, !status.message.isEmpty {
                HStack(spacing: 5) {
                    if let ok = status.ok {
                        Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(ok ? .teal : .orange)
                    }
                    Text(status.message)
                        .foregroundStyle(status.ok == true ? Color.teal : (status.ok == false ? Color.orange : Color.secondary))
                }
                .font(.caption)
            }
        }
        .padding(10)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))
    }
}

@main
struct ManuscriptDeskApp: App {
    @StateObject private var desk = DeskModel()
    var body: some Scene {
        Window("书稿协作",id:"desk") {
            DeskView(desk:desk)
        }.defaultSize(width:1140,height:720)
    }
}
