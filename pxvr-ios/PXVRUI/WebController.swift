//
//  WebController.swift
//  PXVRUI
//
//  持有 WKWebView 与 Sensei 桥，负责状态回传和日志收集。
//

import Foundation
import SwiftUI
import UIKit
import WebKit

final class WebController: NSObject, ObservableObject {

    @Published var logs: [LogLine] = []
    @Published var currentURL: String = ""
    @Published var pageTitle: String = ""
    @Published var isLoading = false
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var isConnecting = false
    @Published var lastConfig: [String: Any] = [:]

    var logText: String { logs.map(\.text).joined(separator: "\n") }

    func exportLogURL() -> URL? {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pxvr-log-\(Int(Date().timeIntervalSince1970)).txt")
        do { try logText.write(to: url, atomically: true, encoding: .utf8); return url }
        catch { return nil }
    }
    /// 大会员到期时间（来自配置 m_x）
    @Published var premiumExpire: String = ""
    /// 登录成功后置 true，RootView 观察它打开会员页（原版登录后进 PremiumActivity）
    @Published var justLoggedIn = false

    /// 会员状态（来自配置 m_s）
    @Published var premiumState: Int = 0
    /// 设备列表（/um a=o）
    @Published var devices: [[String: Any]] = []
    /// 设备统计（/um a=o 的 o/m）
    @Published var deviceOnlineCount = 0
    @Published var deviceMaxCount = 0
    /// 本机是否在线：o 比列表里其他在线设备（cd >= 0）多出来的那台就是本机
    @Published var currentDeviceOnline = false
    /// 在线名额已满（需用户自己去会员页下线旧设备）
    @Published var deviceLimitReached = false
    /// 需要提示用户去会员页手动处理本机上线/下线
    @Published var needsDevicePrompt = false
    /// 公告（/msg）
    @Published var notices: [[String: Any]] = []
    /// 购买记录（/pm）
    @Published var purchases: [[String: Any]] = []

    // MARK: - 界面 / 浏览偏好（持久化，两套 UI 壳共用）

    /// 夜间模式：原生壳切深色 + 网页注入夜间 CSS 滤镜
    @Published var nightMode: Bool = UserDefaults.standard.bool(forKey: "pxvr.nightMode") {
        didSet {
            UserDefaults.standard.set(nightMode, forKey: "pxvr.nightMode")
            applyAppearance()
        }
    }
    /// 桌面版页面：桌面 Safari UA
    @Published var desktopMode: Bool = UserDefaults.standard.bool(forKey: "pxvr.desktopMode") {
        didSet {
            guard oldValue != desktopMode else { return }
            UserDefaults.standard.set(desktopMode, forKey: "pxvr.desktopMode")
            applyDesktopMode(reload: true)
        }
    }
    /// 启动时恢复上次浏览页面
    @Published var restoreLast: Bool = UserDefaults.standard.bool(forKey: "pxvr.restoreLast") {
        didSet { UserDefaults.standard.set(restoreLast, forKey: "pxvr.restoreLast") }
    }
    /// 启用数据同步（本地开关，持久化；当前版本无云端同步）
    @Published var dataSync: Bool = {
        let d = UserDefaults.standard
        return d.object(forKey: "pxvr.dataSync") == nil ? true : d.bool(forKey: "pxvr.dataSync")
    }() {
        didSet { UserDefaults.standard.set(dataSync, forKey: "pxvr.dataSync") }
    }

    /// 登录状态持久化（原版也存在本地，重启后仍是已登录）
    @Published var isLoggedIn: Bool = UserDefaults.standard.bool(forKey: "pxvr.loggedIn") {
        didSet { UserDefaults.standard.set(isLoggedIn, forKey: "pxvr.loggedIn") }
    }

    /// 登录邮箱（原版 m_e，登录成功后写入，会员页显示用）
    @Published var memberEmail: String = UserDefaults.standard.string(forKey: "pxvr.m_e") ?? "" {
        didSet { UserDefaults.standard.set(memberEmail, forKey: "pxvr.m_e") }
    }

    /// 最近一次请求的真实地址（webView.url 是代理地址，不能复用）
    private var lastRequested: String = ""
    /// 握手成功的那台服务器
    private(set) var activeServer: URL?

    let bridge = PXVRWebBridge()
    private(set) var webView: WKWebView!

    /// 日志缓冲：120 行会被并行竞速日志秒灌满，导致真正要看的页面阶段全丢，放宽到 2000
    private let maxLogs = 2000
    /// 自增序号，保证每行 id 稳定（原来用 offset，裁剪缓冲区后会错位导致崩溃）
    private var logSeq = 0
    /// 是否已完成首次握手/加载（两套 UI 壳切换时不重复握手）
    private var didBootstrap = false

    struct LogLine: Identifiable {
        let id: Int
        let text: String
    }

    override init() {
        super.init()

        // 无条件探测一次私有 API 状态（不依赖开关），日志里能看到结论
        PXVRURLProtocol.probe()

        // 方案二（进程内拦截）：注册时机必须在 WKWebView 创建之前。
        if PXVRURLProtocol.enabled {
            PXVRURLProtocol.install()
        }

        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        cfg.websiteDataStore = .default()

        bridge.log = { [weak self] line in
            DispatchQueue.main.async { self?.append(line) }
        }
        // 桥必须在 WKWebView 创建之前装进 configuration
        bridge.install(into: cfg)

        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.navigationDelegate = self
        wv.uiDelegate = self
        wv.allowsBackForwardNavigationGestures = true
        wv.allowsLinkPreview = true

        bridge.webView = wv
        bridge.delegate = self
        webView = wv
        if desktopMode { wv.customUserAgent = Self.desktopUA }

        PXVRLogger.sink = { [weak self] line in
            DispatchQueue.main.async { self?.append(line) }
        }

        append("[app] 就绪，桥已安装")
    }

    // MARK: 动作

    /// 统一成 https：服务器只提供 TLS，http 会被 ATS 直接拦下。
    private static func forceHTTPS(_ raw: String) -> String {
        var s = raw
        if !s.contains("://") { s = "https://" + s }
        if s.lowercased().hasPrefix("http://") {
            s = "https://" + String(s.dropFirst("http://".count))
        }
        return s
    }


    func load(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let normalized = Self.forceHTTPS(trimmed)
        guard let url = URL(string: normalized) else {
            append("[app] 地址非法: \(trimmed)")
            return
        }
        lastRequested = normalized
        // 一律走本地代理：iOS 无法像 Android 那样劫持 WebView 代理，
        // 只能把目标 URL 编码进路径。
        PXVRProxyServer.shared.start()

        // 上次开过就随启动拉起，省得每次手动点
        if UserDefaults.standard.bool(forKey: "pxvr.mitm") {
            let ok = PXVRMITMServer.shared.start()
            append(ok ? "[mitm] 随启动开启 127.0.0.1:\(PXVRMITMServer.shared.port)"
                      : "[mitm] 随启动开启失败（端口被占用？）")
            _ = PXVRIdentity.shared.identity
        }
        openThroughProxy(url, attempt: 0)
    }

    /// 设置页显示用
    var hookStateText: String {
        if !PXVRURLProtocol.enabled { return "未开启" }
        return PXVRURLProtocol.installed ? "已开启，注册成功" : "已开启，但注册未执行"
    }

    /// 回到首页（切换通道后用）
    func reloadHome() {
        load("https://www.pixiv.net/")
    }

    /// 打开拦截开关后调用：注册 + 重新加载当前页，不需要重启 App
    func enableHookAndReload() {
        PXVRURLProtocol.install()
        PXVRURLProtocol.probe()
        let target = lastRequested.isEmpty ? "https://www.pixiv.net/" : lastRequested
        append("[hook] 已注册，重新加载 \(target)")
        load(target)
    }

    /// 代理是异步就绪的，第一次调用可能还没拿到端口，稍等重试
    private func openThroughProxy(_ url: URL, attempt: Int) {
        // 进程内拦截模式：URL 原样加载，由 PXVRURLProtocol 接管
        if PXVRURLProtocol.enabled {
            append("[hook] 拦截模式打开 \(url.absoluteString)")
            webView.load(URLRequest(url: url))
            return
        }
        if let proxyURL = PXVRProxyServer.shared.entryURL(for: url.absoluteString) {
            append("[proxy] 经本地代理打开 \(proxyURL.absoluteString)")
            webView.load(URLRequest(url: proxyURL))
            return
        }
        if attempt < 8 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.openThroughProxy(url, attempt: attempt + 1)
            }
        } else {
            append("[proxy] 代理未就绪，直连打开")
            webView.load(URLRequest(url: url))
        }
    }

    /// 完整握手：/xk 拿设备 key → /xc 上报 → 读下发的主页面地址并加载
    func connect(server: String, thenLoad address: String? = nil) {
        let trimmed = server.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = Self.forceHTTPS(trimmed)
        let url: URL? = trimmed.isEmpty ? nil : URL(string: normalized)
        if !trimmed.isEmpty && url == nil {
            append("[net] 服务器地址非法: \(trimmed)")
            return
        }
        guard !isConnecting else { return }

        isConnecting = true
        append("[net] 开始握手 \(url?.absoluteString ?? "（内置服务器列表）")")

        Task {
            // 用户填了就只试它；没填则用内置列表逐个试
            let servers: [URL]
            if let provided = url {
                servers = [provided]
            } else {
                servers = PXVRServerList.candidates.compactMap { URL(string: "https://" + $0) }
            }
            let result = await PXVRNetwork.shared.handshake(servers: servers)

            await MainActor.run {
                self.isConnecting = false
                self.lastConfig = result.config ?? [:]
                if let cfg = result.config {
                    self.append("[net] 配置字段: \(cfg.keys.sorted().joined(separator: ", "))")
                }
                if let base = result.base {
                    self.append("[net] 使用服务器: \(base.absoluteString)")
                    self.loadNotices()
                    self.activeServer = base
                }
                // 把 /xc 下发的配置交给路由表，代理才知道每个域名走哪个节点
                if let cfg = result.config, !cfg.isEmpty {
                    self.applyMembership(cfg)
                    PXVRProxyServer.shared.loadConfig(cfg)
                    self.append("[proxy] 路由配置已更新（\(cfg.count) 字段）")
                }
                if let page = result.page, let pageURL = URL(string: page) {
                    self.append("[net] 加载主页面: \(page)")
                    self.webView.load(URLRequest(url: pageURL))
                } else if let addr = address, result.base != nil {
                    // 服务端没下发主页面：配置已就位，直接打开传入的地址
                    self.append("[net] 握手完成，打开 \(addr)")
                    self.load(addr)
                } else {
                    self.append("[net] 握手结束但没有下发主页面（mp/hp 为空）")
                }
                // 握手后向服务端校验账号会话与设备在线状态，本地标记不能单独当真
                self.refreshAccountState()
            }
        }
    }

    // MARK: - 设备 / 公告 / 注册找回 / 购买记录

    /// 设备条目的 cd：-2 = 当前设备，>=0 = 已绑定设备（在线时可被强制下线），-1 = 未上线
    static func deviceCD(_ d: [String: Any]) -> Int {
        if let n = d["cd"] as? Int { return n }
        if let n = d["cd"] as? NSNumber { return n.intValue }
        if let s = d["cd"] as? String { return Int(s) ?? -1 }
        return -1
    }

    private static func intValue(_ v: Any?) -> Int? {
        if let n = v as? Int { return n }
        if let n = v as? NSNumber { return n.intValue }
        if let s = v as? String { return Int(s) }
        return nil
    }

    @discardableResult
    private func applyDeviceResponse(_ r: [String: Any]?) -> Bool {
        guard let r = r else { return false }
        let arr = (r["l"] as? [[String: Any]]) ?? (r["d"] as? [[String: Any]])
        guard let arr = arr else {
            // 返回里带 r != 0 说明服务端会话已失效；网络失败不在这里处理
            if let code = Self.intValue(r["r"]), code != 0 {
                let msg = (r["m"] as? String) ?? ""
                append("[device] 会话校验失败 r=\(code) \(msg)")
                isLoggedIn = false
                memberEmail = ""
                currentDeviceOnline = false
                deviceLimitReached = false
            } else {
                append("[device] 响应: \(String(describing: r))")
            }
            return false
        }

        devices = arr
        let online = Self.intValue(r["o"]) ?? 0
        let max = Self.intValue(r["m"]) ?? 0
        let otherOnline = arr.filter { Self.deviceCD($0) >= 0 }.count
        deviceOnlineCount = online
        deviceMaxCount = max
        currentDeviceOnline = online > otherOnline
        deviceLimitReached = !currentDeviceOnline && max > 0 && online >= max
        append("[device] \(arr.count) 台，在线 \(online)/\(max)，本机\(currentDeviceOnline ? "在线" : "未上线")")
        return true
    }

    /// 只刷新设备列表（下拉/操作后用）
    func loadDevices() {
        guard let base = activeServer else { return }
        Task {
            let r = await PXVRNetwork.shared.call("um", params: [("a", "o")], baseURL: base)
            await MainActor.run { _ = self.applyDeviceResponse(r) }
        }
    }

    /// 拉一次 /xc 刷新服务端下发的会员/设备状态（原版在启用/下线设备成功后也会 pullConfig）
    private func refreshServerConfig(base: URL) async {
        guard let cfg = await PXVRNetwork.shared.performXC(baseURL: base) else { return }
        await MainActor.run {
            self.applyMembership(cfg)
            PXVRProxyServer.shared.loadConfig(cfg)
            self.append("[proxy] 配置已刷新：m_s=\(self.premiumState)，m_x=\(cfg["m_x"] ?? "?")")
        }
    }

    /// 校验服务端会话 + 刷新设备状态；不自动启用、不自动下线，只提示用户去会员页手动处理。
    func refreshAccountState() {
        guard let base = activeServer else { return }
        guard isLoggedIn else { return }
        Task {
            let r = await PXVRNetwork.shared.call("um", params: [("a", "o")], baseURL: base)
            await MainActor.run {
                guard let r = r else {
                    self.append("[device] 校验失败（网络错误），保留本地状态")
                    return
                }
                guard self.applyDeviceResponse(r) else { return }
                if self.currentDeviceOnline {
                    self.needsDevicePrompt = false
                    return
                }
                if self.deviceLimitReached {
                    self.append("[device] 本机未上线，在线设备数已达上限 \(self.deviceOnlineCount)/\(self.deviceMaxCount)，请到会员页下线旧设备后再启用")
                } else {
                    self.append("[device] 本机未上线，请到会员页手动启用")
                }
                self.needsDevicePrompt = true
            }
        }
    }

    /// 启用当前设备：原版 /um {a:"b"}，仅在用户手动点击时调用
    func enableDevice() {
        guard isLoggedIn else {
            append("[device] 尚未登录，无法启用设备")
            return
        }
        guard let base = activeServer else { return }
        Task {
            let r = await PXVRNetwork.shared.call("um", params: [("a", "b")], baseURL: base)
            let code = (r?["r"] as? Int) ?? (r?["r"] as? String).flatMap(Int.init) ?? -99
            let msg = (r?["m"] as? String) ?? ""
            if code == 0 {
                await MainActor.run { self.append("[device] 启用设备成功") }
                await self.refreshServerConfig(base: base)
                await MainActor.run {
                    self.needsDevicePrompt = false
                    self.loadDevices()
                }
            } else if code == 4 {
                await MainActor.run {
                    self.deviceLimitReached = true
                    self.append("[device] 启用失败：在线设备数已达上限，请先在本页下线一台旧设备")
                    self.loadDevices()
                }
            } else {
                await MainActor.run {
                    self.append("[device] 启用失败 r=\(code) \(msg)")
                    self.loadDevices()
                }
            }
        }
    }

    /// 下线某台已绑定设备：原版 /um {a:"k", i:<cd>}。i 必须是设备条目的 cd，不是列表下标。
    func operateDevice(cd: Int) {
        guard cd >= 0 else {
            append("[device] 该设备不可下线（cd=\(cd)）")
            return
        }
        guard let base = activeServer else { return }
        Task {
            let r = await PXVRNetwork.shared.call("um", params: [("a", "k"), ("i", String(cd))], baseURL: base)
            let code = (r?["r"] as? Int) ?? (r?["r"] as? String).flatMap(Int.init) ?? -99
            let msg = (r?["m"] as? String) ?? ""
            if code == 0 {
                await MainActor.run { self.append("[device] 已下线设备 cd=\(cd)") }
                await self.refreshServerConfig(base: base)
                await MainActor.run { self.loadDevices() }
            } else {
                await MainActor.run {
                    self.append("[device] 下线失败 r=\(code) \(msg)")
                    self.loadDevices()
                }
            }
        }
    }

    /// 公告：原版 w0("msg", null)
    func loadNotices() {
        guard let base = activeServer else { return }
        Task {
            let raw = await PXVRNetwork.shared.callRaw("msg", params: [], baseURL: base)
            await MainActor.run {
                if let arr = raw as? [[String: Any]] {
                    self.notices = arr
                    self.append("[msg] \(arr.count) 条公告")
                } else {
                    self.append("[msg] 响应: \(String(describing: raw))")
                }
            }
        }
    }

    /// 找回密码：原版 /um {a:"s", m:email}
    func sendPassword(to email: String) {
        guard let base = activeServer else { return }
        Task {
            let r = await PXVRNetwork.shared.call("um", params: [("a", "s"), ("m", email)], baseURL: base)
            await MainActor.run { self.append("[login] 找回密码: \(String(describing: r))") }
        }
    }

    /// 注册：原版 /um {a:"r", m, p, ic}
    func register(email: String, invite: String) {
        guard let base = activeServer else { return }
        Task {
            // 原版注册 a=r 只传 m + ic，不传密码（密码由服务端发到邮箱）
            var p: [(String, String)] = [("a", "r"), ("m", email)]
            if !invite.isEmpty { p.append(("ic", invite)) }
            let r = await PXVRNetwork.shared.call("um", params: p, baseURL: base)
            await MainActor.run { self.append("[login] 注册: \(String(describing: r))") }
        }
    }

    /// 购买记录：原版 /pm {i:"x"} → {trans:[...]}
    func loadPurchases() {
        guard let base = activeServer else { return }
        Task {
            let r = await PXVRNetwork.shared.call("pm", params: [("i", "x")], baseURL: base)
            await MainActor.run {
                if let arr = r?["trans"] as? [[String: Any]] {
                    self.purchases = arr
                    self.append("[pm] \(arr.count) 笔")
                } else {
                    self.append("[pm] 响应: \(String(describing: r))")
                }
            }
        }
    }

    /// 会员状态来自配置：m_s = 状态，m_x = 到期时间戳（秒）
    /// 对应原版 ws0.B() 与 ws0.w()
    func applyMembership(_ cfg: [String: Any]) {
        if let ms = cfg["m_s"] as? Int { self.premiumState = ms }
        else if let ms = cfg["m_s"] as? String, let v = Int(ms) { self.premiumState = v }

        var expireSec: Int64 = 0
        if let v = cfg["m_x"] as? Int64 { expireSec = v }
        else if let v = cfg["m_x"] as? Int { expireSec = Int64(v) }
        else if let v = cfg["m_x"] as? String, let n = Int64(v) { expireSec = n }

        if expireSec > 0, Double(expireSec) > Date().timeIntervalSince1970 {
            let f = DateFormatter()
            f.dateFormat = "yyyy年M月d日 HH:mm:ss"
            self.premiumExpire = f.string(from: Date(timeIntervalSince1970: Double(expireSec)))
            self.append("[member] 到期时间 \(self.premiumExpire)（m_s=\(self.premiumState)）")
        } else {
            self.premiumExpire = ""
            self.append("[member] m_x=\(expireSec)，m_s=\(self.premiumState)")
        }
    }

    /// 登录：需先握手拿到设备 key 和可用服务器
    func login(email: String, password: String, action: String = "l") {
        guard let base = activeServer else {
            append("[login] 还没有可用服务器，先点「连接」")
            return
        }
        guard !email.isEmpty, !password.isEmpty else {
            append("[login] 邮箱或密码为空")
            return
        }
        append("[login] 提交 \(action == "l" ? "登录" : "注册") \(email)")
        Task {
            let resp = await PXVRNetwork.shared.login(
                baseURL: base, email: email, password: password, action: action)
            guard let r = resp else {
                await MainActor.run { self.append("[login] 失败（见上方 /um 响应）") }
                return
            }
            // r=0 成功；r=-1 且带「已登录」= 这个设备 key 本来就有有效会话（不用重复登录）
            let code = (r["r"] as? Int) ?? (r["r"] as? String).flatMap(Int.init) ?? -99
            let msg = (r["m"] as? String) ?? ""
            let alreadyIn = msg.contains("已登录")
            guard code == 0 || (code == -1 && alreadyIn) else {
                await MainActor.run { self.append("[login] 服务器返回 r=\(code) \(msg)，登录失败") }
                return
            }
            await MainActor.run {
                self.append(alreadyIn ? "[login] 该设备已有会话（已登录）" : "[login] 登录成功")
                // 抄原版 LoginActivity case 8：m_s=2 / dlogout=false / m_e=邮箱
                UserDefaults.standard.set("2", forKey: "pxvr.m_s")
                UserDefaults.standard.set(false, forKey: "pxvr.dlogout")
                self.memberEmail = email
                self.premiumState = 2
                self.isLoggedIn = true
                self.justLoggedIn = true
            }
            // 登录后再拉一次 /xc：完整配置（含 pixiv 全部主机 + ralt）只有登录后才下发。
            // await 必须在 MainActor.run 之外，否则闭包是同步的，编译不过。
            if let cfg = await PXVRNetwork.shared.performXC(baseURL: base) {
                await MainActor.run {
                    self.applyMembership(cfg)
                    PXVRProxyServer.shared.loadConfig(cfg)
                    self.append("[proxy] 登录后配置刷新：\(cfg.count) 字段，ph=\(cfg["ph"] ?? "?")，ralt=\(cfg["ralt"] ?? "?")")
                    // 配置到位后重开当前页面，之前 502 的那次会重试成功
                    self.load(self.lastRequested.isEmpty ? "https://www.pixiv.net" : self.lastRequested)
                }
            }
            // 登录后只打开会员页，本机上线由用户在会员页手动点「启用设备」
            await MainActor.run {
                self.needsDevicePrompt = true
            }
        }
    }

    /// 退出登录：原版 /um {a:"x"} 让服务端把当前设备下线，再清本地账号状态
    func logout() {
        guard let base = activeServer else {
            clearLocalSession()
            return
        }
        Task {
            let r = await PXVRNetwork.shared.call("um", params: [("a", "x")], baseURL: base)
            let code = (r?["r"] as? Int) ?? (r?["r"] as? String).flatMap(Int.init) ?? -99
            let msg = (r?["m"] as? String) ?? ""
            await MainActor.run {
                if r == nil {
                    self.append("[login] 退出请求失败（网络错误），已清本地登录态")
                } else if code == 0 {
                    self.append("[login] 服务端已退出登录")
                } else {
                    self.append("[login] 服务端退出返回 r=\(code) \(msg)，已清本地登录态")
                }
                self.clearLocalSession()
            }
        }
    }

    private func clearLocalSession() {
        isLoggedIn = false
        memberEmail = ""
        devices = []
        deviceOnlineCount = 0
        deviceMaxCount = 0
        currentDeviceOnline = false
        deviceLimitReached = false
        needsDevicePrompt = false
        PXVRKeychain.clear()
        append("[login] 已退出登录")
    }

    // MARK: - 启动 / 外观

    /// 首次启动加载：握手一次；开了「恢复上次浏览页面」就接着上次地址
    func bootstrapOnce() {
        guard !didBootstrap else { return }
        didBootstrap = true
        connect(server: "", thenLoad: startAddress())
    }

    func startAddress() -> String {
        if restoreLast,
           let last = UserDefaults.standard.string(forKey: "pxvr.lastURL"),
           last.hasPrefix("http") {
            return last
        }
        return "https://www.pixiv.net"
    }

    /// 当前页面的真实地址（webView.url 是 127.0.0.1 代理地址）
    var currentRealURL: String {
        if let u = webView?.url, let real = Self.realURLString(u) { return real }
        return lastRequested.isEmpty ? "https://www.pixiv.net" : lastRequested
    }

    private static let desktopUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"

    /// 桌面版 / 移动版切换（供菜单直接调用；didSet 负责应用与重载）
    func toggleDesktopMode() {
        desktopMode.toggle()
    }

    private func applyDesktopMode(reload: Bool) {
        guard webView != nil else { return }
        webView.customUserAgent = desktopMode ? Self.desktopUA : nil
        append(desktopMode ? "[web] 桌面版页面已开启" : "[web] 已切回移动版页面")
        if reload { webView.reload() }
    }

    /// 网页夜间样式：用 CSS 滤镜把页面压暗，图片反相抵消只留暗色外壳
    static let nightCSS = "html{background:#121212 !important;filter:invert(.92) hue-rotate(180deg) !important}img,video,canvas,picture,svg,[style*='background-image']{filter:invert(1) hue-rotate(180deg) !important}"

    /// 把夜间样式同步到当前页面（首屏由代理在 HTML 里预注入，避免闪白）
    func applyAppearance() {
        guard webView != nil else { return }
        let css = nightMode ? Self.nightCSS : ""
        let literal = Self.jsStringLiteral(css)
        let js = "(function(){var id='__pxvr_night_css';var s=document.getElementById(id);if(!s){s=document.createElement('style');s.id=id;(document.head||document.documentElement).appendChild(s);}s.textContent=\(literal);})()"
        webView.evaluateJavaScript(js)
    }

    private static func jsStringLiteral(_ s: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [s]),
              let arr = String(data: data, encoding: .utf8),
              arr.hasPrefix("["), arr.hasSuffix("]") else { return "\"\"" }
        return String(arr.dropFirst().dropLast())
    }

    /// 从代理 URL (/p?u=...) 还原真实地址；非代理地址原样返回
    private static func realURLString(_ url: URL) -> String? {
        if url.host == "127.0.0.1" || url.host == "localhost" {
            guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  let v = comps.queryItems?.first(where: { $0.name == "u" })?.value,
                  v.hasPrefix("http") else { return nil }
            return v
        }
        return url.absoluteString.hasPrefix("http") ? url.absoluteString : nil
    }

    func goBack() { if webView.canGoBack { webView.goBack() } }
    func goForward() { if webView.canGoForward { webView.goForward() } }
    func reload() { webView.reload() }

    func clearLogs() { logs.removeAll() }

    // MARK: 日志

    func append(_ line: String) {
        let stamp = Self.formatter.string(from: Date())
        logSeq += 1
        logs.append(LogLine(id: logSeq, text: "\(stamp) \(line)"))
        if logs.count > maxLogs { logs.removeFirst(logs.count - maxLogs) }
    }

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private func syncState() {
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
        currentURL = webView.url?.absoluteString ?? currentURL
        pageTitle = webView.title ?? ""
    }
}

// MARK: - 导航

extension WebController: WKUIDelegate {

    /// 页面用 window.open / target=_blank 打开的链接（pixiv 的登录按钮就是这样），
    /// 没有这个回调会「点了没反应」。这里直接在本 WebView 打开。
    func webView(_ webView: WKWebView,
                 createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url {
            append("[web] 新窗口 → 就地打开 \(url.absoluteString.prefix(70))")
            load(url.absoluteString)
        }
        return nil
    }
}

extension WebController: WKNavigationDelegate {

    /// 等价替代 Android 的透明代理：
    /// 页面里 JS 改 location、提交表单、点没被改写的链接时，WebView 会去请求真实域名。
    /// 这里全部拦下来，改走本地代理重新加载。
    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }
        let s = url.absoluteString

        // 已经是代理地址 → 放行
        if s.hasPrefix("http://127.0.0.1") || s.hasPrefix("https://127.0.0.1") {
            decisionHandler(.allow)
            return
        }

        // 拦截模式下 URL 本来就对，不需要接管，放行即可（否则会 cancel→load 死循环）
        if PXVRURLProtocol.enabled {
            decisionHandler(.allow)
            return
        }

        // 普通网页请求 → 取消并改走代理
        if url.scheme == "http" || url.scheme == "https" {
            decisionHandler(.cancel)
            append("[web] 接管导航 \(s.prefix(80))")
            load(s)
            return
        }

        // tel: / mailto: / itms-apps: 等交给系统
        decisionHandler(.allow)
    }


    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        isLoading = true
        append("[web] 开始加载 \(webView.url?.absoluteString ?? "?")")
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoading = false
        syncState()
        append("[web] 完成 \(webView.url?.absoluteString ?? "?")")
        bridge.push("route", ["url": webView.url?.absoluteString ?? ""])

        // 记录真实地址（恢复上次页面用），并同步夜间样式
        if let u = webView.url, let real = Self.realURLString(u) {
            UserDefaults.standard.set(real, forKey: "pxvr.lastURL")
        }
        applyAppearance()

        // 白屏排查：记录 DOM 状态（白屏时 text=0，能区分「页面没渲染」还是「脚本崩了」）
        webView.evaluateJavaScript("""
            JSON.stringify({
              href: location.href,
              title: document.title,
              ready: document.readyState,
              text: ((document.body && document.body.innerText) || '').length,
              html: ((document.documentElement && document.documentElement.innerHTML) || '').length
            })
            """) { [weak self] r, _ in
            if let s = r as? String {
                DispatchQueue.main.async { self?.append("[web] 页面状态 \(s)") }
            }
        }

        // 记录浏览历史（对应原版 ObjectBox 的 History）
        let real = lastRequested
        if real.hasPrefix("http"), !real.contains("127.0.0.1") {
            let title = pageTitle
            let item = HistoryItem(title: title, url: real)
            DataManager.shared.addHistory(item)
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        isLoading = false
        append("[web] 失败 \(error.localizedDescription)")
    }

    func webView(_ webView: WKWebView,
                 didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        isLoading = false
        append("[web] 预加载失败 \(error.localizedDescription)")
    }
}

// MARK: - 页面弹窗

extension WebController: PXVRWebBridgeDelegate {

    func webBridge(_ bridge: PXVRWebBridge,
                   perform call: PXVRWebCall,
                   reply: @escaping (Any?) -> Void) {
        append("[bridge] \(call.api.rawValue)(\(call.args))")

        switch call.api {
        case .shiroko:
            // 占位：接下载/收藏列表
            reply([Any]())

        case .serika:
            if let s = call.args["url"] as? String, let url = URL(string: s) {
                UIApplication.shared.open(url)
            }
            reply(nil)

        case .plana:
            let page = call.args["page"] as? String ?? "pages/start.html"
            append("[bridge] 内置页请求: \(page)")
            reply(nil)

        case .hoshino:
            append("[bridge] UI 切换: \(call.args["state"] ?? "nil")")
            reply(nil)

        case .neru, .karin:
            reply(nil)

        default:
            reply(nil)
        }
    }
}
