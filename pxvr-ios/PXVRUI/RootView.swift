//
//  RootView.swift
//  PXVRUI
//
//  主界面——照原版实测还原：
//    状态栏 / 工具栏同色（colorPrimary #0096FA），左侧白色标题（= 网页标题），
//    右侧单一个 ⋮ 打开溢出菜单；WebView 占满；右下角半透明「回到顶部」圆钮。
//    菜单是贴右上角的浮层（非 sheet），二级结构。
//

import SwiftUI
import WebKit
import UIKit

// MARK: - WebView 包装（带下拉刷新）

struct WebViewContainer: UIViewRepresentable {
    let controller: WebController
    /// 下拉刷新菊花颜色：经典壳是蓝底白菊花，iOS 壳用系统灰
    var refreshTint: UIColor = .white

    func makeUIView(context: Context) -> WKWebView {
        let wv = controller.webView!
        let refresh = UIRefreshControl()
        refresh.tintColor = refreshTint
        refresh.addTarget(context.coordinator,
                          action: #selector(Coordinator.onRefresh),
                          for: .valueChanged)
        wv.scrollView.refreshControl = refresh
        context.coordinator.refresh = refresh
        return wv
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        if !controller.isLoading { context.coordinator.endRefreshing() }
    }

    func makeCoordinator() -> Coordinator { Coordinator(controller: controller) }

    final class Coordinator: NSObject {
        weak var refresh: UIRefreshControl?
        private let controller: WebController

        init(controller: WebController) {
            self.controller = controller
        }

        @objc func onRefresh() { controller.reload() }

        func endRefreshing() {
            guard let r = refresh, r.isRefreshing else { return }
            r.endRefreshing()
        }
    }
}

// MARK: - 主界面

enum PXVRPageKind: String, Identifiable {
    case bookmarks, history, downloads, search, block, about
    var id: String { rawValue }
}

/// 同一个视图只能挂一个 .sheet，多个会互相吞掉，所以统一到一个枚举
enum PXVRSheet: Identifiable {
    case member
    case logs
    case page(PXVRPageKind)
    case notices
    case mitm

    var id: String {
        switch self {
        case .member: return "member"
        case .logs:   return "logs"
        case .page(let p): return "page-" + p.id
        case .notices:    return "notices"
        case .mitm:       return "mitm"
        }
    }
}

struct RootView: View {

    @StateObject private var controller = WebController()
    @AppStorage("pxvr.ui.style") private var uiStyle = PXVRUIStyle.classic.rawValue

    var body: some View {
        Group {
            if uiStyle == PXVRUIStyle.ios.rawValue {
                PXVRIOSRootView(controller: controller)
            } else {
                PXVRClassicRootView(controller: controller)
            }
        }
        .onAppear {
            PXVRProxyServer.shared.start()
            // 壳切换（热开关）不影响已启动的会话，只首次握手
            controller.bootstrapOnce()
        }
    }
}

struct PXVRClassicRootView: View {

    @ObservedObject var controller: WebController
    @AppStorage("pxvr.ui.style") private var uiStyle = PXVRUIStyle.classic.rawValue

    @State private var address = "https://www.pixiv.net"
    @State private var menuLevel: PXVRMenuOverlay.Level?
    @State private var showAddressInput = false
    @State private var activeSheet: PXVRSheet?
    @State private var hasShownNotices = false
    @State private var showDevicePrompt = false

    /// 原版 colorPrimary
    private let barBlue = Color(hex: 0x0096FA)

    var body: some View {
        ZStack(alignment: .topTrailing) {
            VStack(spacing: 0) {
                appBar
                WebViewContainer(controller: controller)
            }

            // 回到顶部
            VStack {
                Spacer()
                HStack {
                    Spacer()
                    Button {
                        controller.webView?.evaluateJavaScript("window.scrollTo({top:0,behavior:'smooth'})")
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 17, weight: .medium))
                            .foregroundColor(.white)
                            .frame(width: 46, height: 46)
                            .background(Color.black.opacity(0.18))
                            .clipShape(Circle())
                    }
                    .padding(.trailing, 14)
                    .padding(.bottom, 18)
                }
            }

            // 溢出菜单
            if let level = menuLevel {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { menuLevel = nil }
                    .ignoresSafeArea()

                menuOverlay(level: level)
                    .padding(.top, 44)
            }
        }
        // 原生 UI 固定浅色（原版原生界面恒为浅色，夜间模式只作用于网页内容）。
        // 否则系统深色模式下 .secondary 会变成浅灰，落在白色卡片上几乎看不见。
        .preferredColorScheme(.light)
        .onChange(of: controller.justLoggedIn) { v in
            if v {
                controller.justLoggedIn = false
                activeSheet = .member
            }
        }
        .onChange(of: controller.needsDevicePrompt) { need in
            guard need else { return }
            controller.needsDevicePrompt = false
            if activeSheet == nil { showDevicePrompt = true }
        }
        .onChange(of: controller.notices.count) { count in
            if count > 0, !hasShownNotices {
                hasShownNotices = true
                activeSheet = .notices
            }
        }
        .sheet(item: $activeSheet) { sh in
            switch sh {
            case .member:      PXVRMemberView(controller: controller)
            case .logs:        PXVRLogView(controller: controller)
            case .page(let k): pageView(k)
            case .notices:     PXVRNoticesView(controller: controller)
            case .mitm:        PXVRMITMSettingsView(controller: controller)
            }
        }
        .alert("输入地址", isPresented: $showAddressInput) {
            TextField("https://", text: $address)
            Button("取消", role: .cancel) {}
            Button("打开") { controller.load(address) }
        }
        .alert("当前设备未上线", isPresented: $showDevicePrompt) {
            Button("稍后", role: .cancel) {}
            Button("去会员页") { activeSheet = .member }
        } message: {
            Text(controller.deviceLimitReached
                 ? "在线设备数已达上限，请前往会员页下线一台旧设备后，再手动启用本机。"
                 : "请前往会员页手动启用当前设备。")
        }
    }

    // MARK: 工具栏

    private var appBar: some View {
        HStack {
            Text(controller.pageTitle.isEmpty ? "pixiv" : controller.pageTitle)
                .font(.system(size: 17, weight: .medium))
                .foregroundColor(.white)
                .lineLimit(1)
                // 长按标题 → 显隐日志（原版没有日志面板，但调试需要）
                .onLongPressGesture(minimumDuration: 0.6) { toggleLogs() }

            Spacer()

            Button {
                withAnimation(.easeOut(duration: 0.15)) {
                    menuLevel = (menuLevel == nil) ? .main : nil
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 17, weight: .bold))
                    .rotationEffect(.degrees(90))
                    .foregroundColor(.white)
                    .frame(width: 44, height: 44)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(barBlue.ignoresSafeArea(edges: .top))
    }

    // MARK: 菜单浮层

    private func menuOverlay(level: PXVRMenuOverlay.Level) -> some View {
        PXVRMenuOverlay(
            level: Binding(get: { level },
                           set: { menuLevel = $0 }),
            onBookmarks: { closeMenu(); activeSheet = .page(.bookmarks) },
            onHistory: { closeMenu(); activeSheet = .page(.history) },
            onDownloads: { closeMenu(); activeSheet = .page(.downloads) },
            onAdvancedSearch: { closeMenu(); activeSheet = .page(.search) },
            onInputAddress: { closeMenu(); showAddressInput = true },
            onMember: { closeMenu(); activeSheet = .member },
            onFeedback: { closeMenu() },
            onQuit: { closeMenu(); quitApp() },
            nightMode: Binding(get: { controller.nightMode }, set: { controller.nightMode = $0 }),
            desktopMode: Binding(get: { controller.desktopMode }, set: { controller.desktopMode = $0 }),
            dataSync: Binding(get: { controller.dataSync }, set: { controller.dataSync = $0 }),
            restoreLast: Binding(get: { controller.restoreLast }, set: { controller.restoreLast = $0 }),
            iosUI: Binding(
                get: { uiStyle == PXVRUIStyle.ios.rawValue },
                set: { uiStyle = $0 ? PXVRUIStyle.ios.rawValue : PXVRUIStyle.classic.rawValue }
            ),
            onMITM: { closeMenu(); activeSheet = .mitm },
            onBlockSettings: { closeMenu(); activeSheet = .page(.block) },
            onMoreOptions: { closeMenu() },
            onFAQ: { closeMenu() },
            onPixivHelp: { closeMenu() },
            onCheckUpdate: { closeMenu() },
            onAbout: { closeMenu(); activeSheet = .page(.about) },
            onHome: { closeMenu(); controller.load(address) },
            onReload: { closeMenu(); controller.reload() }
        )
    }

    private func closeMenu() { menuLevel = nil }

    /// 退出：不调用登出接口，直接结束进程（系统随后回收）
    private func quitApp() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            exit(0)
        }
    }

    /// 日志改成弹窗（长按标题或菜单里呼出）
    private func toggleLogs() {
        activeSheet = (activeSheet == nil) ? .logs : nil
    }

    @ViewBuilder
    private func pageView(_ kind: PXVRPageKind) -> some View {
        let open: (String) -> Void = { url in
            activeSheet = nil
            controller.load(url)
        }
        switch kind {
        case .bookmarks: PXVRBookmarksPage(onOpen: open)
        case .history:   PXVRHistoryPage(onOpen: open)
        case .downloads: PXVRDownloadsPage(onOpen: open)
        case .search:    PXVRSearchPage(onSearch: open)
        case .block:     PXVRBlockPage()
        case .about:     PXVRAboutPage()
        }
    }
}

// MARK: - 分享

struct ActivityView: UIViewControllerRepresentable {
    let activityItems: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
