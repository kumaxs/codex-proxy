import AppKit
import SwiftUI
import ServiceManagement

private let support = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/Codex Proxy")
private let resources = Bundle.main.resourceURL!
private let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
private let apps = ["ChatGPT": "com.openai.codex", "Antigravity": "com.google.antigravity",
                    "Gemini": "com.google.GeminiMacOS"]

struct Service: Decodable, Identifiable {
    var id: String { name }
    let name, state, ports: String
    let count: Int
    let installed, running: Bool
    let missingArgument: Bool?
    var icon: String {
        switch name {
        case "ChatGPT": return "bubble.left.and.bubble.right"
        case "Antigravity": return "triangle"
        case "Gemini": return "sparkles"
        case "Google Chrome": return "globe"
        case "Multica": return "square.stack.3d.up"
        default: return "terminal"
        }
    }
}

struct Snapshot: Decodable {
    let role, device, peer, traffic, folder: String
    let upstream, linked, relayOK: Bool
    let linkCount, port, relay, linkPort, target: Int
    let sampled: Double
    let services: [Service]
    var paired: Bool { role == "client" || role == "gateway" }
    var good: Bool { upstream && relayOK && (!paired || linked) }
    var count: Int { services.reduce(0) { $0 + $1.count } }
    var active: Int { services.filter { $0.count > 0 }.count }
    var route: String {
        switch role {
        case "client": return "\(device)  →  \(peer)  →  Upnet"
        case "gateway": return "\(device)  →  本机 Upnet"
        default: return "\(device)  →  已配置上游"
        }
    }
}

enum Runner {
    static func command(_ tool: String, _ args: [String], capture: Bool = true) -> Data? {
        let task = Process(), pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: tool)
        task.arguments = args
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = capture ? pipe : FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        task.environment = ["HOME": NSHomeDirectory(), "USER": NSUserName(),
                            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin",
                            "LANG": "en_US.UTF-8", "TMPDIR": NSTemporaryDirectory()]
        do {
            try task.run()
            let data = capture ? pipe.fileHandleForReading.readDataToEndOfFile() : Data()
            task.waitUntilExit()
            return task.terminationStatus == 0 ? data : nil
        } catch { return nil }
    }
    static func sample(_ test: Bool = false) -> Data? {
        command("/usr/bin/python3", ["-I","-B", resources.appendingPathComponent("status.py").path] +
                (test ? ["--test-route"] : []))
    }
    static func launch(_ service: String, verify: Bool = false) -> Bool {
        let file = service == "ChatGPT" ? "launch-codex-proxied.sh" : "launch-antigravity-proxied.sh"
        var args = [resources.appendingPathComponent("bin/\(file)").path, "--config",
                    support.appendingPathComponent("config/codex-proxy.conf").path]
        if service == "ChatGPT" { args.append(verify ? "--verify-current" : "--launch-and-verify") }
        return command("/bin/zsh", args, capture: false) != nil
    }
}

@MainActor final class Model: ObservableObject {
    @Published var data: Snapshot?
    @Published var lost = false
    @Published var checking = false
    @Published var latency: Int?
    @Published var checked: Date?
    @Published var note = ""
    @Published var busy = ""
    @Published var login = SMAppService.mainApp.status
    private var reading = false
    var updateIcon: (() -> Void)?
    var recent: Bool { checked.map { Date().timeIntervalSince($0) < 180 } ?? false }
    var failed: Bool { recent && latency == nil && !checking }
    var problem: Bool { lost || data?.good == false || failed }
    var indicator: String {
        guard !lost, let s = data else { return lost ? "采样失败" : "读取中" }
        if !s.upstream { return "入口异常" }
        if !s.relayOK { return "中继异常" }
        if s.paired && !s.linked { return "跨机异常" }
        if failed { return "探测失败" }
        return recent && latency != nil ? "链路可达" : "监听正常"
    }
    func refresh(probe: Bool = false, force: Bool = false) {
        if !reading {
            reading = true
            Task {
                let result = await Task.detached(priority: .utility) {
                    Runner.sample().flatMap { try? JSONDecoder().decode(Snapshot.self, from: $0) }
                }.value
                reading = false
                data = result
                lost = result == nil
                updateIcon?()
            }
        }
        guard probe, !checking, force || !recent else { return }
        checking = true
        Task {
            let result = await Task.detached(priority: .utility) { Runner.sample(true) }.value
            latency = result.flatMap { Int(String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) }
            checked = Date()
            checking = false
            updateIcon?()
        }
    }
    func setLogin(_ value: Bool) {
        do {
            if value {
                if SMAppService.mainApp.status != .enabled { try SMAppService.mainApp.register() }
            } else { try SMAppService.mainApp.unregister() }
        } catch { note = "请在系统设置的「登录项」中确认权限" }
        login = SMAppService.mainApp.status
        if login == .requiresApproval { note = "登录时启动需要在系统设置中允许" }
    }
    func act(_ name: String, verify: Bool = false) {
        guard let bundle = apps[name], busy.isEmpty else { return }
        if !verify, let active = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first {
            active.activate(options: [])
            return
        }
        if verify, data?.services.contains(where: { $0.name == name && $0.missingArgument == true }) == true {
            note = "当前 ChatGPT 没有指定代理。需要固定线路时，退出 ChatGPT 后从面板启动。"
            return
        }
        busy = name
        note = verify ? "正在核验 ChatGPT 代理…" : "正在启动 \(name)…"
        if name == "Gemini" {
            guard let s = data, s.upstream, s.paired else {
                busy = ""; note = "请先检查 Gemini 的本地入口"; return
            }
            let cfg = NSWorkspace.OpenConfiguration()
            let proxy = "http://127.0.0.1:\(s.port)"
            cfg.environment = ["https_proxy": proxy, "HTTPS_PROXY": proxy,
                               "HTTP_PROXY": proxy, "http_proxy": proxy,
                               "no_proxy": "localhost,127.0.0.1,::1", "NO_PROXY": "localhost,127.0.0.1,::1",
                               "grpc_proxy": proxy]
            NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: "/Applications/Gemini.app"),
                                               configuration: cfg) { _, error in
                Task { @MainActor in
                    self.busy = ""
                    self.note = error == nil ? "" : "Gemini 启动失败，请确认安装位置"
                    self.refresh()
                }
            }
            return
        }
        Task {
            let ok = await Task.detached { Runner.launch(name, verify: verify) }.value
            busy = ""
            note = ok ? (verify ? "ChatGPT 代理核验通过" : "") : "\(name) \(verify ? "核验" : "启动")未通过，详见运行日志"
            refresh()
        }
    }
}

private let jade = Color(nsColor: .systemTeal)
@MainActor struct Panel: View {
    @ObservedObject var model: Model
    @State private var activeOnly = false
    var height: CGFloat
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                Image(systemName: "arrow.triangle.branch").font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white).frame(width: 30, height: 30)
                    .background(LinearGradient(colors: [.indigo, .blue], startPoint: .topLeading, endPoint: .bottomTrailing),
                                in: RoundedRectangle(cornerRadius: 9))
                Text("Codex Proxy").font(.system(size: 16, weight: .semibold))
                Spacer()
                HStack(spacing: 5) {
                    Circle().fill(model.problem ? Color.orange : (model.data == nil ? Color.gray : .green))
                        .frame(width: 7, height: 7)
                    Text(model.indicator).font(.system(size: 12, weight: .medium))
                }.accessibilityElement(children: .combine)
                Button { model.refresh(probe: true, force: true) } label: {
                    Image(systemName: "arrow.clockwise").frame(width: 23, height: 26)
                }.buttonStyle(.plain).help("刷新连接并通过上游测试 Google HTTPS")
                    .disabled(model.checking)
            }.padding(.horizontal, 17).padding(.top, 15).padding(.bottom, 12)
            if let s = model.data {
                routeCard(s)
                HStack {
                    Text("本机服务").font(.headline)
                    Text("\(s.active) 项 · \(s.count) 条连接").font(.system(size: 12)).foregroundStyle(.secondary)
                    Spacer()
                    Button { activeOnly.toggle() } label: {
                        Label(activeOnly ? "显示全部" : "仅已连接", systemImage: activeOnly ?
                              "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                            .font(.system(size: 12))
                    }.buttonStyle(.plain).foregroundStyle(activeOnly ? Color.accentColor : .secondary)
                }.padding(.horizontal, 18).padding(.vertical, 12)
                Divider()
                ScrollView {
                    LazyVStack(spacing: 0) {
                        if activeOnly && s.active == 0 {
                            Text("暂时没有经过代理的应用连接").foregroundStyle(.secondary).padding()
                        }
                        ForEach(s.services.filter { !activeOnly || $0.count > 0 }) { item in
                            serviceRow(item, s)
                        }
                    }.padding(.horizontal, 17)
                }.frame(maxHeight: .infinity)
            } else {
                Spacer()
                if model.lost {
                    Image(systemName: "exclamationmark.triangle").font(.title).foregroundStyle(.orange)
                    Text("无法读取代理状态").font(.headline).padding(.vertical, 6)
                    Text("请检查运行目录、代理配置和本机 Python 3。").foregroundStyle(.secondary)
                } else { ProgressView().controlSize(.small) }
                Spacer()
            }
            Divider()
            if !model.note.isEmpty {
                HStack {
                    Text(model.note).font(.system(size: 12)).lineLimit(2)
                    Spacer()
                    Button { model.note = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain)
                }.padding(.horizontal, 18).padding(.vertical, 7).background(.quaternary.opacity(0.5))
            }
            HStack {
                if let s = model.data {
                    Text(Date(timeIntervalSince1970: s.sampled), format: .dateTime.hour().minute().second())
                        .monospacedDigit()
                    Text("更新").padding(.leading, -4)
                }
                Spacer()
                Text("v\(version)")
                Menu {
                    Button("核验 ChatGPT 代理") { model.act("ChatGPT", verify: true) }
                        .disabled(!model.busy.isEmpty)
                    Button("查看运行日志") { NSWorkspace.shared.open(support) }
                    if let current = model.data, current.paired {
                        Button("查看跨机日志") {
                            NSWorkspace.shared.open(support.deletingLastPathComponent().appendingPathComponent(current.folder))
                        }
                    }
                    Divider()
                    Toggle("登录时启动", isOn: Binding(get: { model.login == .enabled }, set: { model.setLogin($0) }))
                    Button("打开系统登录项") { SMAppService.openSystemSettingsLoginItems() }
                    Divider()
                    Button("退出面板，保留转发") { NSApp.terminate(nil) }.keyboardShortcut("q")
                } label: { Image(systemName: "gearshape").frame(width: 22) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("设置与诊断")
            }.font(.system(size: 12)).foregroundStyle(.secondary).padding(.horizontal, 17).frame(height: 39)
        }.frame(width: 392, height: height)
    }

    func routeCard(_ s: Snapshot) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(s.route).font(.system(size: 15, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.8)
                Spacer()
                if model.checking {
                    ProgressView().controlSize(.small)
                } else if model.recent {
                    Text(model.latency.map { "\($0) ms" } ?? "未通过")
                        .font(.system(size: 11, weight: .medium)).monospacedDigit()
                        .foregroundStyle(model.failed ? Color.orange : .secondary)
                        .help("Google HTTPS 204 探测耗时，含 TLS 握手")
                }
            }
            HStack(spacing: 12) {
                endpoint(s.role == "client" ? "本机入口" : "上游", s.port, s.upstream)
                endpoint("中继", s.relay, s.relayOK)
                Spacer()
            }
            if s.paired {
                Divider()
                HStack(spacing: 6) {
                    Image(systemName: "point.3.connected.trianglepath.dotted")
                        .foregroundStyle(s.linked ? jade : .orange)
                    Text(s.role == "gateway" ? "来自 \(s.peer)" : "经 Tailscale")
                    Text(s.linked ? "\(s.linkCount) 条" : "未监听")
                        .foregroundStyle(s.linked ? Color.primary : Color.orange).monospacedDigit()
                    Spacer()
                    Text(s.traffic).font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
                }.font(.system(size: 12)).lineLimit(1).minimumScaleFactor(0.85)
                    .help("跨机端口 \(String(s.linkPort)) → Upnet \(String(s.target))。流量为本次跨机服务启动后累计，每分钟更新。")
            }
        }.padding(13)
            .background(Color.accentColor.opacity(0.075), in: RoundedRectangle(cornerRadius: 13))
            .overlay(RoundedRectangle(cornerRadius: 13).stroke(Color.accentColor.opacity(0.12)))
            .padding(.horizontal, 14)
    }
    func endpoint(_ name: String, _ port: Int, _ ok: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(ok ? jade : Color.orange)
            Text("\(name)  \(String(port))").monospacedDigit()
        }.font(.system(size: 12, weight: .medium)).help(ok ? "入口可用" : "未检测到预期监听进程")
    }
    func serviceRow(_ item: Service, _ s: Snapshot) -> some View {
        let launchable = apps[item.name] != nil && item.installed && (item.name != "Gemini" || s.paired)
        let tint = item.count > 0 ? Color.green : Color.secondary.opacity(0.5)
        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                if item.installed {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: "/Applications/\(item.name).app"))
                        .resizable().frame(width: 29, height: 29)
                } else {
                    Image(systemName: item.icon).font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.secondary).frame(width: 28, height: 28)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                    HStack(spacing: 5) {
                        Circle().fill(tint).frame(width: 6, height: 6)
                        Text(item.ports.isEmpty ? item.state : "\(item.state)  ·  \(item.ports)")
                            .font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                if item.count > 0 {
                    Text("\(item.count) 条").font(.system(size: 12, weight: .medium)).monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Group {
                    if launchable {
                        Button {
                            model.act(item.name)
                        } label: {
                            Image(systemName: item.running ? "arrow.up.forward" : "play.fill")
                                .font(.system(size: 11, weight: .semibold))
                                .frame(width: 24, height: 24).contentShape(Rectangle())
                                .background(.quaternary, in: Circle())
                        }.buttonStyle(.plain).disabled(!model.busy.isEmpty)
                            .help((item.running ? "切换到 " : "通过代理启动 ") + item.name)
                            .accessibilityLabel((item.running ? "切换到 " : "启动 ") + item.name)
                    } else { Color.clear }
                }.frame(width: 25, height: 25)
            }.frame(height: 49)
            Divider().padding(.leading, 39)
        }
    }
}

@MainActor final class Delegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let model = Model()
    private let panel = NSPopover()
    private var status: NSStatusItem!
    private var timer: Timer?
    private var height: CGFloat { min(598, (NSScreen.main?.visibleFrame.height ?? 700) - 40) }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let args = CommandLine.arguments
        if let index = args.firstIndex(of: "--render"), index + 1 < args.count {
            render(to: args[index + 1])
            return
        }
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        status.button?.target = self
        status.button?.action = #selector(togglePanel)
        status.button?.setAccessibilityLabel("Codex Proxy")
        model.updateIcon = { [weak self] in self?.update() }
        panel.behavior = .transient
        panel.delegate = self
        panel.contentViewController = NSHostingController(rootView: Panel(model: model, height: height))
        panel.contentSize = NSSize(width: 392, height: height)
        if args.contains("--enable-login") { model.setLogin(true) }
        update()
        model.refresh()
        schedule(60)
        if args.contains("--show-panel") { show() }
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if status != nil && !panel.isShown { show() }
        return true
    }
    private func schedule(_ seconds: TimeInterval) {
        timer?.invalidate()
        let t = Timer(timeInterval: seconds, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.model.refresh() }
        }
        t.tolerance = seconds / 8
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }
    private func update() {
        let symbol = model.problem ? "exclamationmark.triangle.fill" : "arrow.triangle.branch"
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Codex Proxy")
        image?.isTemplate = true
        status.button?.image = image ?? NSImage(systemSymbolName: "network", accessibilityDescription: "Codex Proxy")
        status.button?.toolTip = "Codex Proxy · \(model.indicator)\n\(model.data?.route ?? "")"
    }
    private func show() {
        guard let button = status.button else { return }
        model.login = SMAppService.mainApp.status
        model.refresh(probe: true)
        panel.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        panel.contentViewController?.view.window?.makeKey()
        schedule(4)
    }
    @objc func togglePanel() {
        if panel.isShown { panel.performClose(nil) } else { show() }
    }
    func popoverDidClose(_ notification: Notification) { schedule(60) }
    // Render only this app's own view for layout checks, without screen access.
    private func render(to path: String) {
        guard let bytes = Runner.sample(), let value = try? JSONDecoder().decode(Snapshot.self, from: bytes) else { exit(2) }
        model.data = value
        let host = NSHostingView(rootView: Panel(model: model, height: height).background(Color(nsColor: .windowBackgroundColor)))
        let frame = NSRect(x: 0, y: 0, width: 392, height: height)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.layoutIfNeeded()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            window.display()
            guard let bmp = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { exit(3) }
            host.cacheDisplay(in: host.bounds, to: bmp)
            guard let data = bmp.representation(using: .png, properties: [:]) else { exit(4) }
            do { try data.write(to: URL(fileURLWithPath: path), options: .withoutOverwriting) }
            catch { exit(5) }
            exit(0)
        }
    }
}

@main enum CodexProxy {
    @MainActor static func main() {
        let app = NSApplication.shared
        if CommandLine.arguments.contains("--login-status") {
            print(String(describing: SMAppService.mainApp.status))
            return
        }
        let delegate = Delegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}
