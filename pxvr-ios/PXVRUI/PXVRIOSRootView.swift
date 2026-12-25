//
//  PXVRIOSRootView.swift
//  PXVRUI
//
//  iOS 原生风格外壳（iOS 原生壳）：
//    · 顶部毛玻璃标题栏（前进 / 后退 / 标题 + 加载指示）
//    · 底部悬浮胶囊工具栏（Safari 风格：后退 / 前进 / 刷新 / 分享 / 菜单）
//    · 菜单改用系统 List 分组；设置项直接读写 WebController（持久化）
//  与经典壳共享同一个 WebController，切换外壳不会重连或丢页面；
//  入口：经典壳「更多..」里的「iOS 原生界面（实验）」或本壳菜单里的「界面风格」。
//

import SwiftUI
import UIKit
import WebKit

/// 界面风格（热开关）：存 UserDefaults `pxvr.ui.style`
enum PXVRUIStyle: String, CaseIterable, Identifiable {
    case classic
    case ios
    var id: String { rawValue }
    var title: String {
        switch self {
        case .classic: return "经典（Android 还原）"
        case .ios:     return "iOS 原生"
        }
    }
}

enum PXVRIOSSheet: Identifiable {
    case menu
    case member
    case logs
    case notices
    case mitm
    case page(PXVRPageKind)

    var id: String {
        switch self {
        case .menu:       return "menu"
        case .member:     return "member"
        case .logs:       return "logs"
        case .notices:    return "notices"
        case .mitm:       return "mitm"
        case .page(let p): return "page-" + p.id
        }
    }
}

struct PXVRIOSRootView: View {

    @ObservedObject var controller: WebController
    @AppStorage("pxvr.ui.style") private var uiStyle: String = PXVRUIStyle.classic.rawValue

    @State private var sheet: PXVRIOSSheet?
    @State private var showAddressInput = false
    @State private var address = "https://www.pixiv.net"
    @State private var showDevicePrompt = false
    @State private var hasShownNotices = false

    var body: some View {
        VStack(spacing: 0) {
            topBar
            WebViewContainer(controller: controller, refreshTint: UIColor.secondaryLabel)
        }
        .background(Color(.systemBackground).ignoresSafeArea())
        .safeAreaInset(edge: .bottom, spacing: 0) { bottomBar }
        .preferredColorScheme(controller.nightMode ? ColorScheme.dark : nil)
        .sheet(item: $sheet) { item in
            sheetView(item)
        }
        .alert("输入地址", isPresented: $showAddressInput) {
            TextField("https://", text: $address)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            Button("取消", role: .cancel) {}
            Button("打开") { controller.load(address) }
        }
        .alert("当前设备未上线", isPresented: $showDevicePrompt) {
            Button("稍后", role: .cancel) {}
            Button("去会员页") { switchTo(.member) }
        } message: {
            Text(controller.deviceLimitReached
                 ? "在线设备数已达上限，请前往会员页下线一台旧设备后，再手动启用本机。"
                 : "请前往会员页手动启用当前设备。")
        }
        .onChange(of: controller.justLoggedIn) { v in
            if v {
                controller.justLoggedIn = false
                switchTo(.member)
            }
        }
        .onChange(of: controller.needsDevicePrompt) { need in
            guard need else { return }
            controller.needsDevicePrompt = false
            if sheet == nil { showDevicePrompt = true }
        }
        .onChange(of: controller.notices.count) { count in
            if count > 0, !hasShownNotices {
                hasShownNotices = true
                switchTo(.notices)
            }
        }
    }

    // MARK: - 顶部栏

    private var topBar: some View {
        HStack(spacing: 2) {
            Button { controller.goBack() } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 17, weight: .semibold))
                    .frame(width: 36, height: 40)
                    .contentShape(Rectangle())
            }
            .disabled(!controller.canGoBack)

            Button { controller.goForward() } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 17, weight: .semibold))
                    .frame(width: 36, height: 40)
                    .contentShape(Rectangle())
            }
            .disabled(!controller.canGoForward)

            Text(controller.pageTitle.isEmpty ? "pixiv" : controller.pageTitle)
                .font(.system(size: 16, weight: .semibold))
                .lineLimit(1)
                .padding(.horizontal, 6)
                .onLongPressGesture(minimumDuration: 0.6) { switchTo(.logs) }

            Spacer(minLength: 0)

            if controller.isLoading {
                ProgressView()
                    .scaleEffect(0.75)
                    .padding(.trailing, 10)
            }
        }
        .frame(height: 44)
        .padding(.horizontal, 4)
        .background(.ultraThinMaterial)
        .overlay(Divider(), alignment: .bottom)
    }

    // MARK: - 底部胶囊工具栏

    private var bottomBar: some View {
        HStack(spacing: 0) {
            bottomButton("chevron.left", disabled: !controller.canGoBack) { controller.goBack() }
            bottomButton("chevron.right", disabled: !controller.canGoForward) { controller.goForward() }
            bottomButton("arrow.clockwise") { controller.reload() }
            bottomButton("square.and.arrow.up") { PXVRShare.present([controller.currentRealURL]) }
            bottomButton("line.3.horizontal") { switchTo(.menu) }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().stroke(Color.primary.opacity(0.08), lineWidth: 0.6))
        .shadow(color: Color.black.opacity(0.12), radius: 12, x: 0, y: 4)
        .padding(.horizontal, 38)
        .padding(.bottom, 4)
    }

    private func bottomButton(_ systemName: String, disabled: Bool = false,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 17, weight: .semibold))
                .frame(maxWidth: .infinity)
                .frame(height: 40)
                .contentShape(Rectangle())
        }
        .disabled(disabled)
    }

    // MARK: - Sheet 路由

    private func switchTo(_ target: PXVRIOSSheet) {
        if sheet == nil {
            sheet = target
        } else {
            sheet = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                sheet = target
            }
        }
    }

    @ViewBuilder
    private func sheetView(_ item: PXVRIOSSheet) -> some View {
        switch item {
        case .menu:
            menuSheet
        case .member:
            PXVRMemberView(controller: controller)
        case .logs:
            PXVRLogView(controller: controller)
        case .notices:
            PXVRNoticesView(controller: controller)
        case .mitm:
            PXVRMITMSettingsView(controller: controller)
        case .page(let kind):
            pageSheet(kind)
        }
    }

    @ViewBuilder
    private func pageSheet(_ kind: PXVRPageKind) -> some View {
        let open: (String) -> Void = { url in
            sheet = nil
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

    // MARK: - 菜单（iOS 分组列表）

    private var menuSheet: some View {
        NavigationView {
            List {
                accountSection

                Section("浏览") {
                    menuRow("查看书签", "bookmark", .page(.bookmarks))
                    menuRow("浏览历史", "clock.arrow.circlepath", .page(.history))
                    menuRow("下载管理器", "arrow.down.circle", .page(.downloads))
                    menuRow("高级搜索", "magnifyingglass", .page(.search))
                    Button {
                        sheet = nil
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            showAddressInput = true
                        }
                    } label: {
                        HStack {
                            Label("输入地址", systemImage: "link")
                                .foregroundColor(.primary)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(Color(.tertiaryLabel))
                        }
                    }
                }

                Section("页面") {
                    Toggle(isOn: $controller.nightMode) {
                        Label("夜间模式", systemImage: "moon.stars")
                    }
                    Toggle(isOn: $controller.desktopMode) {
                        Label("桌面版页面", systemImage: "desktopcomputer")
                    }
                    Toggle(isOn: $controller.restoreLast) {
                        Label("启动时恢复上次浏览页面", systemImage: "arrow.uturn.backward")
                    }
                    Toggle(isOn: $controller.dataSync) {
                        Label("启用数据同步", systemImage: "arrow.triangle.2.circlepath")
                    }
                }

                Section("网络与屏蔽") {
                    menuRow("连接方式", "network", .mitm)
                    menuRow("屏蔽设置", "eye.slash", .page(.block))
                }

                Section("账号与其他") {
                    menuRow("我的大会员", "crown", .member)
                    menuRow("公告", "bell", .notices)
                    menuRow("关于", "info.circle", .page(.about))
                    menuRow("调试日志", "doc.text", .logs)
                }

                Section {
                    Picker("界面风格", selection: $uiStyle) {
                        Text(PXVRUIStyle.classic.title).tag(PXVRUIStyle.classic.rawValue)
                        Text(PXVRUIStyle.ios.title).tag(PXVRUIStyle.ios.rawValue)
                    }
                    .pickerStyle(.inline)
                } header: {
                    Text("界面风格")
                } footer: {
                    Text("切换即时生效，当前页面与登录态保留。")
                }

                Section {
                    Button(role: .destructive) {
                        sheet = nil
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { exit(0) }
                    } label: {
                        HStack {
                            Spacer()
                            Text("退出")
                            Spacer()
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("菜单")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { sheet = nil }
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private var accountSection: some View {
        Section {
            HStack(spacing: 12) {
                Image(systemName: controller.isLoggedIn ? "person.crop.circle.fill" : "person.crop.circle")
                    .font(.system(size: 38))
                    .foregroundColor(.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(controller.isLoggedIn
                         ? (controller.memberEmail.isEmpty ? "已登录" : controller.memberEmail)
                         : "未登录")
                        .font(.headline)
                        .lineLimit(1)
                    Text(controller.isLoggedIn
                         ? (controller.currentDeviceOnline ? "当前设备在线" : "当前设备未上线")
                         : "登录后可绑定设备并管理会员")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer(minLength: 8)
                Button("会员页") { switchTo(.member) }
                    .font(.subheadline.weight(.semibold))
            }
            .padding(.vertical, 4)
        }
    }

    private func menuRow(_ title: String, _ icon: String, _ target: PXVRIOSSheet) -> some View {
        Button {
            switchTo(target)
        } label: {
            HStack {
                Label(title, systemImage: icon)
                    .foregroundColor(.primary)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(Color(.tertiaryLabel))
            }
        }
    }
}
