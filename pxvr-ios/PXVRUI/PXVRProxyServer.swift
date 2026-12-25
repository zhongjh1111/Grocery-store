//
//  PXVRProxyServer.swift
//  PXVRUI
//
//  本地 HTTP 代理。
//
//  为什么需要它：原版 Android 靠反射劫持 WebView 的 ProxyChangeListener，
//  把页面流量导向自己的本地服务（见 w60.startProxyServer）。iOS 没有这个后门，
//  所以改成「URL 编码」方案：
//
//      WKWebView 请求 http://127.0.0.1:<port>/https://www.pixiv.net/xxx
//      代理解出真实 URL → 抓取 → 回写
//
//  返回 HTML 时把页面里的绝对/根相对链接改写成同样的 /https://... 形式，
//  这样后续资源请求也会回到代理。
//

import Foundation
import Network

final class PXVRProxyServer {

    static let shared = PXVRProxyServer()

    private var listener: NWListener?
    private(set) var port: UInt16 = 0
    private let queue = DispatchQueue(label: "pxvr.proxy")
    /// 供 MITM 代理查询路由
    let router = PXVRRouter()
    /// 最近一次主文档对应的真实 URL（无 Referer 时，用来解析页面 JS 发出的本地相对跳转）
    private var lastDocumentTarget: URL?

    /// 用 /xc 下发的配置重建路由表
    func loadConfig(_ config: [String: Any]) {
        router.load(config)
        PXVRLogger.info("[proxy] 路由表已载入：精确 \(router.exact.count) 条 / 正则 \(router.patterns.count) 条 / 节点组 \(router.groups.count) 组")
    }

    /// 允许所有证书（对齐原版 TrustManager 空实现）
    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 25
        cfg.httpShouldSetCookies = true
        cfg.httpCookieAcceptPolicy = .always
        return URLSession(configuration: cfg, delegate: PermissiveDelegate(), delegateQueue: nil)
    }()

    var isRunning: Bool { listener != nil && port > 0 }

    /// 给 WebView 用的入口地址
    /// 用 `/p?u=<编码>` 而不是 `/https://...`：后者会被浏览器按页面 base 再解析一次，
    /// 变成 `https://127.0.0.1:<port>/https://...`，代理就会去抓自己。
    func entryURL(for target: String) -> URL? {
        guard port > 0, let path = Self.proxyPath(target) else { return nil }
        return URL(string: "http://127.0.0.1:\(port)\(path)")
    }

    func start() {
        guard listener == nil else { return }
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            // 只绑回环：安全，且和原版一致
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)

            let l: NWListener
            do {
                l = try NWListener(using: params)
            } catch {
                PXVRLogger.warning("[proxy] 回环绑定失败，改用任意地址")
                l = try NWListener(using: .tcp, on: .any)
            }
            l.newConnectionHandler = { [weak self] conn in
                self?.handle(conn)
            }
            l.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    self?.port = l.port?.rawValue ?? 0
                    PXVRLogger.info("[proxy] 监听 127.0.0.1:\(self?.port ?? 0)")
                case .failed(let e):
                    PXVRLogger.warning("[proxy] 启动失败: \(e)")
                    self?.listener = nil
                default:
                    break
                }
            }
            listener = l
            l.start(queue: queue)
        } catch {
            PXVRLogger.warning("[proxy] 无法监听: \(error)")
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        port = 0
    }

    // MARK: - 连接处理

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        receive(conn, buffer: Data())
    }

    private func receive(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] chunk, _, isDone, err in
            guard let self = self else { return }
            var buf = buffer
            if let c = chunk { buf.append(c) }

            if let headerEnd = buf.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buf[..<headerEnd.lowerBound], as: UTF8.self)
                var body = Data(buf[headerEnd.upperBound...])
                self.dispatch(conn: conn, head: head, body: &body)
                return
            }
            if isDone || err != nil {
                conn.cancel()
                return
            }
            self.receive(conn, buffer: buf)
        }
    }

    private func dispatch(conn: NWConnection, head: String, body: inout Data) {
        let lines = head.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { conn.cancel(); return }

        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { conn.cancel(); return }
        let method = String(parts[0])
        let rawPath = String(parts[1])

        // 页面 JS 报错回传（proxyShim 的 window.onerror / unhandledrejection）
        if rawPath.hasPrefix("/__pxvr_log") {
            let msg = String(decoding: body.prefix(1500), as: UTF8.self)
                .replacingOccurrences(of: "\n", with: " ")
            if !msg.isEmpty { PXVRLogger.info("[js] \(msg)") }
            respond(conn, status: 204, reason: "No Content", mime: "text/plain", body: Data())
            return
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let idx = line.firstIndex(of: ":") {
                let k = String(line[..<idx]).trimmingCharacters(in: .whitespaces)
                let v = String(line[line.index(after: idx)...]).trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }
        headers["Host"] = nil

        // 正常路径是 /p?u=<真实URL>。但页面里的 JS 会用 location.href = '/login.php?return_to=...'
        // 直接跳到本地代理根路径，这里按 Referer / 最近主文档还原成真实站点 URL。
        let target: URL
        if let decoded = Self.decodeTarget(rawPath) {
            target = Self.normalizeNestedProxyURL(decoded)
        } else if let resolved = Self.resolveLocalNavigation(rawPath: rawPath,
                                                             headers: headers,
                                                             lastDocument: lastDocumentTarget) {
            target = resolved
        } else {
            PXVRLogger.warning("[proxy] bad target \(rawPath.prefix(90)) referer=\((headers["Referer"] ?? "-").prefix(60))")
            respond(conn, status: 400, reason: "Bad Request", mime: "text/plain", body: Data("bad target".utf8))
            return
        }

        // 记录主文档真实地址（HTML 导航），供后续无 Referer 的本地相对跳转兜底
        let isDocument = (headers["Sec-Fetch-Dest"] == "document")
            || (headers["Accept"]?.lowercased().contains("text/html") ?? false)
        if isDocument, method == "GET" || method == "HEAD" {
            lastDocumentTarget = target
        }

        // 原版对 favicon 也直接返回空 200
        if target.path == "/favicon.ico" {
            respond(conn, status: 200, reason: "OK", mime: "image/x-icon", body: Data())
            return
        }

        // 原版 bd* 列表：广告/统计域名直接吞掉，不产生任何请求
        if router.isBlocked(target.absoluteString) {
            PXVRLogger.info("[proxy] 屏蔽 \(target.host ?? "")")
            respond(conn, status: 204, reason: "No Content", mime: "text/plain", body: Data())
            return
        }

        // 回退链：主路由 → ralt → #ht
        let chain = router.chain(for: target.host ?? "")
        fetch(conn: conn, target: target, method: method, body: body,
              clientHeaders: headers, routes: chain)
    }

    private struct RouteAttempt {
        let route: PXVRRouter.Route
        let response: PXVRRawHTTP.Response?
        let ms: Int
        let failed: Bool
        let detail: String
    }

    /// 对应原版节点路由：Host 留原站、加节点鉴权头、302 鉴权失败淘汰。
    /// 改成并行竞速：所有候选节点同时发，第一个可用响应胜出，其余立即取消。
    private func fetch(conn: NWConnection, target: URL, method: String, body: Data,
                       clientHeaders: [String: String], routes: [PXVRRouter.Route]) {
        guard !routes.isEmpty else {
            fetchDirect(conn: conn, target: target, method: method, body: body,
                        contentType: clientHeaders["Content-Type"], allowFallback: false)
            return
        }

        let host = target.host ?? routes[0].host
        var path = target.path.isEmpty ? "/" : target.path
        if let q = URLComponents(url: target, resolvingAgainstBaseURL: false)?.percentEncodedQuery,
           !q.isEmpty {
            path += "?" + q
        }

        // 原样透传浏览器的头（X-CSRF-Token / Origin / X-Requested-With 等缺一不可，
        // 少一个 pixiv 的 ajax 就回 400/422），只剔除逐跳头后重写关键项。
        var hdrs: [String: String] = [:]
        let hopByHop: Set<String> = ["host", "connection", "content-length", "accept-encoding",
                                     "keep-alive", "proxy-connection", "transfer-encoding", "te", "trailer"]
        for (k, v) in clientHeaders where !hopByHop.contains(k.lowercased()) {
            hdrs[k] = v
        }
        hdrs["Host"] = host
        hdrs["Accept-Encoding"] = "identity"      // 不压缩，省得解 gzip
        hdrs["Connection"] = "close"
        if hdrs["User-Agent"] == nil { hdrs["User-Agent"] = Self.browserUA }

        // 页面跑在 127.0.0.1 上，Referer/Origin 会变成内网地址。
        // pixiv 图床校验来源，这里统一换成站点真实地址。
        if let ref = hdrs["Referer"], ref.contains("127.0.0.1") {
            hdrs["Referer"] = "https://www.pixiv.net/"
        }
        if let org = hdrs["Origin"], org.contains("127.0.0.1") {
            hdrs["Origin"] = "https://www.pixiv.net"
        }
        if hdrs["Referer"] == nil, host.contains("pximg.net") {
            hdrs["Referer"] = "https://www.pixiv.net/"
        }

        let requestBody = (method == "GET" || method == "HEAD") ? nil : body
        let addresses = routes.map(\.address).joined(separator: " | ")
        PXVRLogger.info("[proxy] 并行 \(host)\(path.prefix(30)) → \(routes.count) 个节点: \(addresses)")

        let startedAt = Date()
        Task {
            let (winner, attempts) = await self.raceRoutes(
                host: host, method: method, path: path,
                headers: hdrs, body: requestBody, routes: routes)
            let totalMs = Int(Date().timeIntervalSince(startedAt) * 1000)

            guard let win = winner, let resp = win.response else {
                let summary = attempts.map { "\($0.route.address) \($0.detail)" }.joined(separator: " | ")
                PXVRLogger.warning("[proxy] 全部失败 \(host)\(path.prefix(40)) | \(summary.isEmpty ? "无可用节点" : summary) | 共 \(totalMs)ms")
                let html = Self.failureHTML(
                    url: target.absoluteString,
                    attempts: attempts.map { ($0.route.address, $0.detail, $0.ms) },
                    totalMs: totalMs)
                self.respond(conn, status: 502, reason: "Bad Gateway",
                             mime: "text/html; charset=utf-8", body: Data(html.utf8))
                return
            }

            PXVRLogger.info("[proxy] ← \(resp.status)  \(resp.body.count) 字节  \(host)\(path.prefix(30))  \(totalMs)ms  胜出 \(win.route.address)")

            // 4xx/5xx 打响应体摘要，便于分辨「站点真实 404」还是「节点/网关错误页」
            if resp.status >= 400 {
                let preview = String(decoding: resp.body.prefix(400), as: UTF8.self)
                    .replacingOccurrences(of: "\n", with: " ")
                PXVRLogger.warning("[proxy] 错误体 \(host)\(path.prefix(40)) [\(resp.status)] \(preview)")
            }

            let loc = resp.headers["location"] ?? ""
            // 真正的跳转（如 /login.php → /login）原样交给 WebView，
            // 但改写成代理路径，避免跳出代理
            if resp.status < 400, !loc.isEmpty {
                let abs = URL(string: loc, relativeTo: target)?.absoluteString ?? loc
                let fixed = Self.proxyPath(abs) ?? loc
                PXVRLogger.info("[proxy] 跳转 \(resp.status) → \(abs.prefix(70))")
                self.respond(conn, status: resp.status, reason: "Redirect",
                             mime: "text/html", body: resp.body,
                             headers: ["Location": fixed])
                return
            }

            let mime = resp.headers["content-type"] ?? "application/octet-stream"
            var payload = resp.body
            if mime.contains("html") || mime.contains("css") {
                if var text = String(data: payload, encoding: .utf8) {
                    // ① 图片域名改写（i.pximg.net → i-cf.pximg.net 等）
                    text = self.router.rewriteHosts(text)
                    // ② 代理补丁：真实基址 + 屏蔽标签 + 夜间样式 + fetch/XHR 拦截（必须在页面脚本之前）
                    if mime.contains("html") {
                        let base = "\(target.scheme ?? "https")://\(target.host ?? "")"
                        let tags = Self.blockTagsJS()
                        let night = UserDefaults.standard.bool(forKey: "pxvr.nightMode")
                            ? "<style id=\"__pxvr_night_css\">\(WebController.nightCSS)</style>" : ""
                        let head = "<script>window.__PXVR_BASE__=\"\(base)\";\(tags)</script>\(night)<script>\(Self.proxyShimJS)</script>"
                        if let r = text.range(of: "<head>", options: .caseInsensitive) {
                            text.insert(contentsOf: head, at: r.upperBound)
                        } else {
                            text = head + text
                        }
                    }
                    // ③ 页面注入（jquery / tuf / 主题脚本）
                    if mime.contains("html"),
                       let scripts = self.router.injection(for: target.absoluteString) {
                        if let r = text.range(of: "</body>", options: .backwards) {
                            text.insert(contentsOf: scripts, at: r.lowerBound)
                        } else {
                            text += scripts
                        }
                        PXVRLogger.info("[proxy] 已注入脚本 \(target.host ?? "")")
                    }
                    // ④ 链接改写成本地代理路径
                    payload = Data(Self.rewrite(text, base: target).utf8)
                }
            }
            self.respond(conn, status: resp.status,
                         reason: resp.status == 200 ? "OK" : "Status",
                         mime: mime, body: payload,
                         headers: Self.forwardableHeaders(resp.headers))
        }
    }

    /// 并行请求全部候选节点；第一个可用响应返回后立刻取消其余节点。
    private func raceRoutes(host: String, method: String, path: String,
                            headers: [String: String], body: Data?,
                            routes: [PXVRRouter.Route]) async -> (RouteAttempt?, [RouteAttempt]) {
        await withTaskGroup(of: RouteAttempt.self) { group in
            for route in routes {
                group.addTask {
                    await self.attemptRoute(route: route, host: host, method: method,
                                            path: path, headers: headers, body: body)
                }
            }
            var seen: [String: RouteAttempt] = [:]
            for await r in group {
                seen[r.route.address] = r
                if !r.failed {
                    group.cancelAll()
                    return (r, routes.compactMap { seen[$0.address] })
                }
            }
            return (nil, routes.compactMap { seen[$0.address] })
        }
    }

    private func attemptRoute(route: PXVRRouter.Route, host: String, method: String,
                              path: String, headers: [String: String], body: Data?) async -> RouteAttempt {
        var hdrs = headers
        if let n = route.headerName, let v = route.headerValue { hdrs[n] = v }
        let startedAt = Date()
        do {
            let resp = try await PXVRRawHTTP.requestH2(
                route: route, host: host, method: method, path: path,
                headers: hdrs, body: body)
            let ms = Int(Date().timeIntervalSince(startedAt) * 1000)
            let loc = resp.headers["location"] ?? ""
            // 节点鉴权失败长这样：302 → https://h.b00k.pw/errors-auth.html
            let isNodeAuthFail = (300..<400).contains(resp.status)
                && (loc.contains("errors-auth") || loc.contains("b00k.pw"))
            // 只有节点/网关级故障才淘汰；站点 400/404/422 是正常业务响应，直接算可用
            let isNodeFailure = isNodeAuthFail || [407, 502, 503, 504].contains(resp.status)
            if isNodeFailure {
                router.markFailed(route.address)
                PXVRNodeStats.shared.recordFailure(address: route.address, latencyMs: ms)
                PXVRLogger.warning("[proxy] ✗ \(route.address) HTTP \(resp.status) \(host)\(path.prefix(24)) \(ms)ms")
                return RouteAttempt(route: route, response: nil, ms: ms, failed: true, detail: "HTTP \(resp.status)")
            }
            router.markSuccess(route.address)
            if resp.status < 400 {
                PXVRNodeStats.shared.recordSuccess(address: route.address, latencyMs: ms, bytes: resp.body.count)
            }
            PXVRLogger.info("[proxy] ✓ \(route.address) HTTP \(resp.status) \(resp.body.count) 字节 \(host)\(path.prefix(24)) \(ms)ms")
            return RouteAttempt(route: route, response: resp, ms: ms, failed: false, detail: "HTTP \(resp.status)")
        } catch {
            let ms = Int(Date().timeIntervalSince(startedAt) * 1000)
            let cancelled = Task.isCancelled || (error as? URLError)?.code == .cancelled
            if cancelled {
                // 并行竞速时其余节点必然被取消，不再逐条打日志（否则一次请求刷 7-8 行）
                return RouteAttempt(route: route, response: nil, ms: ms, failed: true, detail: "已取消")
            }
            router.markFailed(route.address)
            PXVRNodeStats.shared.recordFailure(address: route.address, latencyMs: ms)
            PXVRLogger.warning("[proxy] ✗ \(route.address) \(error.localizedDescription) \(host)\(path.prefix(24)) \(ms)ms")
            return RouteAttempt(route: route, response: nil, ms: ms, failed: true, detail: error.localizedDescription)
        }
    }

    private static func htmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func failureHTML(url: String, attempts: [(String, String, Int)], totalMs: Int) -> String {
        let rows: String
        if attempts.isEmpty {
            rows = "<li>没有可用节点</li>"
        } else {
            rows = attempts.map { addr, reason, ms in
                "<li><b>\(htmlEscape(addr))</b><span>\(htmlEscape(reason)) · \(ms)ms</span></li>"
            }.joined()
        }
        return """
        <!doctype html><html><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <title>网络请求失败</title>
        <style>
        body{margin:0;padding:28px 20px;font-family:-apple-system,BlinkMacSystemFont,sans-serif;background:#f6f7f9;color:#1f2328}
        h1{font-size:20px;margin:0 0 10px}
        p{font-size:13px;color:#59636e;line-height:1.6;word-break:break-all}
        ul{list-style:none;padding:0;margin:18px 0;background:#fff;border:1px solid #e5e7eb;border-radius:10px}
        li{padding:11px 14px;font-size:13px;border-bottom:1px solid #f0f1f3;display:flex;justify-content:space-between;gap:10px}
        li:last-child{border-bottom:0}
        li span{color:#8a8f98;text-align:right}
        .tip{margin-top:16px;font-size:12px;color:#8a8f98}
        </style></head><body>
        <h1>网络请求失败</h1>
        <p>\(htmlEscape(url))</p>
        <p>已并行尝试 \(attempts.count) 个节点，耗时 \(totalMs)ms，均未返回可用响应：</p>
        <ul>\(rows)</ul>
        <p class="tip">下拉刷新或稍后重试。日志里搜索「全部失败」可查看同一份汇总。</p>
        </body></html>
        """
    }

    /// 没有路由时的直连（用 URLSession 就够）
    private func fetchDirect(conn: NWConnection, target: URL, method: String, body: Data,
                             contentType: String?, allowFallback: Bool) {
        var req = URLRequest(url: target)
        req.httpMethod = method
        req.setValue(Self.browserUA, forHTTPHeaderField: "User-Agent")
        if method != "GET" && method != "HEAD" {
            req.httpBody = body
            if let ct = contentType { req.setValue(ct, forHTTPHeaderField: "Content-Type") }
        }
        session.dataTask(with: req) { [weak self] data, resp, err in
            guard let self = self else { return }
            if let e = err {
                if allowFallback, let h = target.host, let fb = self.router.fallbackRoute(for: h) {
                    PXVRLogger.info("[proxy] 直连失败，回退 \(fb.address)")
                    self.fetch(conn: conn, target: target, method: method, body: body,
                               clientHeaders: [:], routes: [fb])
                    return
                }
                PXVRLogger.warning("[proxy] 抓取失败: \(e.localizedDescription)")
                self.respond(conn, status: 502, reason: "Bad Gateway", mime: "text/plain",
                             body: Data("upstream: \(e.localizedDescription)".utf8))
                return
            }
            let http = resp as? HTTPURLResponse
            let mime = http?.mimeType ?? "application/octet-stream"
            var payload = data ?? Data()
            if mime.contains("html") || mime.contains("css") {
                if let text = String(data: payload, encoding: .utf8) {
                    payload = Data(Self.rewrite(text, base: target).utf8)
                }
            }
            self.respond(conn, status: http?.statusCode ?? 200, reason: "OK", mime: mime, body: payload)
        }.resume()
    }

    // MARK: - 输出

    private func respond(_ conn: NWConnection, status: Int, reason: String, mime: String,
                         body: Data, headers extra: [String: String] = [:]) {
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        head += "Content-Type: \(mime)\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Access-Control-Allow-Origin: *\r\n"
        for (k, v) in extra { head += "\(k): \(v)\r\n" }
        head += "Connection: close\r\n\r\n"
        var out = Data(head.utf8)
        out.append(body)
        conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
    }


    /// 注入到每个 HTML 页面头部：
    /// 1) 告诉脚本真实基址（页面在 127.0.0.1 上，相对路径会解析错）
    /// 2) 拦截 fetch / XHR / 动态插入的 img|a|link，全部转成本地代理路径
    /// 原版靠 shouldInterceptRequest 天然做到，iOS 只能这样补。
    static let proxyShimJS = #"""
    (function(){
      if (window.__PXVR_SHIM__) return; window.__PXVR_SHIM__ = 1;
      function report(kind, msg){
        try{
          var s = '[' + kind + '] ' + String(msg).slice(0, 600);
          if (navigator.sendBeacon) {
            navigator.sendBeacon('/__pxvr_log', new Blob([s], {type:'text/plain'}));
          }
        }catch(e){}
      }
      window.addEventListener('error', function(e){
        try{
          if (e && e.message) {
            report('error', e.message + ' @ ' + (e.filename || '') + ':' + (e.lineno || 0) + ':' + (e.colno || 0));
          } else if (e && e.target && e.target !== window) {
            var t = e.target;
            if (t.tagName === 'SCRIPT' || t.tagName === 'LINK') {
              report('resource', t.tagName + ' ' + String(t.src || t.href || ''));
            }
          }
        }catch(_){}
      }, true);
      window.addEventListener('unhandledrejection', function(e){
        try{
          var r = e && e.reason;
          report('reject', (r && (r.stack || r.message)) || String(r));
        }catch(_){}
      });
      var BASE = window.__PXVR_BASE__ || location.origin;
      function map(u){
        try{
          if(!u) return u;
          var s = String(u);
          if(s.indexOf('data:')===0||s.indexOf('blob:')===0||s.indexOf('javascript:')===0) return u;
          if(s.indexOf('/p?u=')===0) return u;
          if(s.charAt(0) === '#') return u;
          var abs = new URL(s, BASE).href;
          if(!/^https?:/.test(abs)) return u;
          return '/p?u=' + encodeURIComponent(abs);
        }catch(e){ return u; }
      }
      var of = window.fetch;
      if(of){ window.fetch = function(input, init){
        try{
          if(typeof input === 'string'){ input = map(input); }
          else if(input && input.url){ input = new Request(map(input.url), input); }
        }catch(e){}
        return of.call(this, input, init);
      };}
      try{
        if (navigator.serviceWorker) {
          navigator.serviceWorker.getRegistrations && navigator.serviceWorker.getRegistrations()
            .then(function(rs){ rs.forEach(function(r){ r.unregister(); }); }).catch(function(){});
          navigator.serviceWorker.register = function(){
            return Promise.reject(new Error('sw disabled under proxy'));
          };
        }
      }catch(e){}
      var oo = XMLHttpRequest.prototype.open;
      XMLHttpRequest.prototype.open = function(m,u){
        try{ arguments[1] = map(u); }catch(e){}
        return oo.apply(this, arguments);
      };
      function fixNode(n){
        try{
          if(!n || n.nodeType !== 1) return;
          ['src','href','poster','action'].forEach(function(attr){
            var v = n.getAttribute && n.getAttribute(attr);
            if(v && v.indexOf('/p?u=') !== 0){
              var mv = map(v);
              if(mv !== v){ n.setAttribute(attr, mv); }
            }
          });
          var ss = n.getAttribute && n.getAttribute('srcset');
          if(ss && ss.indexOf('http') >= 0){
            n.setAttribute('srcset', ss.split(',').map(function(p){
              var t = p.trim().split(/\s+/);
              return map(t[0]) + (t[1] ? ' ' + t[1] : '');
            }).join(', '));
          }
          if(n.querySelectorAll){ n.querySelectorAll('img,script,link,source').forEach(fixNode); }
        }catch(e){}
      }
      function sweep(){
        try{ document.querySelectorAll('img,script,link,source,a').forEach(fixNode); }catch(e){}
      }
      document.addEventListener('DOMContentLoaded', sweep);
      window.addEventListener('load', sweep);
      var n = 0;
      var timer = setInterval(function(){ sweep(); if(++n > 12) clearInterval(timer); }, 800);
      try{
        new MutationObserver(function(ms){
          ms.forEach(function(m){
            if(m.type === 'attributes'){ fixNode(m.target); }
            else { m.addedNodes.forEach(fixNode); }
          });
        }).observe(document.documentElement || document, {
          childList:true, subtree:true, attributes:true,
          attributeFilter:['src','href','srcset','poster']
        });
      }catch(e){}

      // 「屏蔽设置…」里的标签：隐藏含屏蔽词的插画卡片
      var BT = window.__PXVR_BLOCK_TAGS__ || [];
      function hideBlocked(){
        if (!BT.length) return;
        try{
          document.querySelectorAll('a[href*="/artworks/"]').forEach(function(a){
            var card = a.closest('li,article,figure') || a.parentElement;
            if (!card || card.getAttribute('data-pxvr-blocked')) return;
            var txt = card.textContent || '';
            for (var i = 0; i < BT.length; i++) {
              var t = BT[i];
              if (t && txt.indexOf(t) >= 0) {
                card.style.display = 'none';
                card.setAttribute('data-pxvr-blocked', '1');
                break;
              }
            }
          });
        }catch(e){}
      }
      document.addEventListener('DOMContentLoaded', hideBlocked);
      window.addEventListener('load', hideBlocked);
      if (BT.length) { setInterval(hideBlocked, 1500); }
    })();
    """#

    /// 屏蔽标签（屏蔽设置…）：以 JSON 数组注入页面，由 proxyShimJS 隐藏命中卡片
    private static func blockTagsJS() -> String {
        let raw: String = DataManager.shared.getSetting("blockTags", defaultValue: "")
        let tags = raw
            .split(whereSeparator: { $0 == "\n" || $0 == "\r" || $0 == "," })
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !tags.isEmpty else { return "" }
        let capped = Array(tags.prefix(200))
        guard let data = try? JSONSerialization.data(withJSONObject: capped),
              let json = String(data: data, encoding: .utf8) else { return "" }
        // 防 </script> 截断
        let safe = json.replacingOccurrences(of: "</", with: "<\\/")
        return "window.__PXVR_BLOCK_TAGS__=\(safe);"
    }

    /// 只透传对浏览器有意义的头；Set-Cookie 需要改写
    private static func forwardableHeaders(_ src: [String: String]) -> [String: String] {
        var out: [String: String] = [:]
        for key in ["cache-control", "expires", "etag", "last-modified", "content-disposition"] {
            if let v = src[key] { out[key.capitalized] = v }
        }
        if let sc = src["set-cookie"] {
            out["Set-Cookie"] = normalizeCookie(sc)
            PXVRLogger.info("[proxy] 下发 cookie \(sc.prefix(40))")
        }
        if let loc = src["location"] { out["Location"] = loc }
        return out
    }

    /// 代理是 http://127.0.0.1，原站的 Domain=.pixiv.net 会被浏览器拒收。
    /// 去掉 Domain / Secure / SameSite，让它变成 host-only 落到 127.0.0.1。
    private static func normalizeCookie(_ raw: String) -> String {
        var parts = raw.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
        parts.removeAll { p in
            let l = p.lowercased()
            return l.hasPrefix("domain=") || l == "secure" || l.hasPrefix("samesite=")
        }
        return parts.joined(separator: "; ")
    }

    // MARK: - URL 编解码与改写

    static let browserUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    /// 把真实地址编码成代理路径：/p?u=https%3A%2F%2F...
    static func proxyPath(_ absolute: String) -> String? {
        guard !absolute.isEmpty else { return nil }
        // 只保留字母数字，其余全部百分号编码，避免任何二次解析
        let strict = CharacterSet.alphanumerics
        guard let enc = absolute.addingPercentEncoding(withAllowedCharacters: strict) else { return nil }
        return "/p?u=\(enc)"
    }

    /// "/p?u=https%3A%2F%2F..." → URL
    static func decodeTarget(_ rawPath: String) -> URL? {
        guard rawPath.hasPrefix("/p?"),
              let comps = URLComponents(string: "http://localhost" + rawPath),
              let value = comps.queryItems?.first(where: { $0.name == "u" })?.value,
              !value.isEmpty
        else { return nil }
        return URL(string: value)
    }

    /// 代理 URL（http://127.0.0.1:port/p?u=...）→ 真实 URL
    private static func decodeProxyURL(_ url: URL) -> URL? {
        guard url.path == "/p",
              url.host == "127.0.0.1" || url.host == "localhost",
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let value = comps.queryItems?.first(where: { $0.name == "u" })?.value,
              !value.isEmpty
        else { return nil }
        return URL(string: value)
    }

    /// 页面 JS 会把 location.pathname 当作站内路径，拼出
    /// return_to=%2Fp%3Fu%3Dhttps%253A... 这种嵌套代理路径。
    /// 发给真实站点前把 query 里包裹的 /p?u=... 还原成真实 URL。
    private static func normalizeNestedProxyURL(_ url: URL) -> URL {
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = comps.queryItems, !items.isEmpty else { return url }
        var changed = false
        let mapped = items.map { item -> URLQueryItem in
            guard let raw = item.value, !raw.isEmpty else { return item }
            if let inner = decodeNestedProxyReference(raw) {
                changed = true
                return URLQueryItem(name: item.name, value: inner.absoluteString)
            }
            if let unescaped = raw.removingPercentEncoding, unescaped != raw,
               let inner = decodeNestedProxyReference(unescaped) {
                changed = true
                return URLQueryItem(name: item.name, value: inner.absoluteString)
            }
            return item
        }
        guard changed else { return url }
        comps.queryItems = mapped
        return comps.url ?? url
    }

    private static func decodeNestedProxyReference(_ value: String) -> URL? {
        if value.hasPrefix("/p?"), let u = decodeTarget(value) {
            return u
        }
        if let u = URL(string: value), u.path == "/p", let real = decodeProxyURL(u) {
            return real
        }
        return nil
    }

    /// 解析页面 JS 触发的本地相对跳转（/login.php?return_to=...）：
    /// 先按 Referer / Origin 的代理 URL 还原出当前真实站点，再无 Referer 时用最近主文档兜底。
    private static func resolveLocalNavigation(rawPath: String,
                                               headers: [String: String],
                                               lastDocument: URL?) -> URL? {
        guard rawPath.hasPrefix("/") else { return nil }
        var base: URL?
        for key in ["Referer", "Origin"] {
            if let raw = headers[key], let u = URL(string: raw), let real = decodeProxyURL(u) {
                base = real
                break
            }
        }
        if base == nil { base = lastDocument }
        guard let base = base,
              let resolved = URL(string: rawPath, relativeTo: base)?.absoluteURL else { return nil }
        return normalizeNestedProxyURL(resolved)
    }

    /// 把页面里的链接改写成本地代理路径
    /// 只改写「属性里的 URL」和「CSS 里的 url()」，**不动脚本内容**。
    /// 原版从不改页面内容（靠 WebView 拦截请求），我们只能改链接；
    /// 一旦把 <script> 里的字符串也换掉，JS 解析 URL 的逻辑就会坏。
    static func rewrite(_ html: String, base: URL) -> String {
        var out = html

        // 1) 属性：src / href / action / poster / data-src
        if let re = try? NSRegularExpression(
            pattern: "(src|href|action|poster|data-src)\\s*=\\s*([\"'])([^\"']*)\\2",
            options: [.caseInsensitive]) {
            out = replaceAll(out, re) { match in
                // match 形如  src="/x"  —— 拆出属性名和值
                guard let eq = match.range(of: "=") else { return match }
                let name = String(match[..<eq.lowerBound])
                var rest = String(match[eq.upperBound...])
                guard let q = rest.first, q == "\"" || q == "'" else { return match }
                rest.removeFirst()
                if rest.hasSuffix(String(q)) { rest.removeLast() }
                let value = rest
                guard let mapped = mapURL(value, base: base), mapped != value else { return match }
                return "\(name)=\(q)\(mapped)\(q)"
            }
        }

        // 2) srcset：逗号分隔的多地址
        if let re = try? NSRegularExpression(
            pattern: "srcset\\s*=\\s*([\"'])([^\"']*)\\1", options: [.caseInsensitive]) {
            out = replaceAll(out, re) { match in
                guard let q1 = match.firstIndex(of: "=") else { return match }
                let head = String(match[...q1])
                var rest = String(match[match.index(after: q1)...])
                guard let q = rest.first else { return match }
                rest.removeFirst()
                if rest.hasSuffix(String(q)) { rest.removeLast() }
                let items = rest.split(separator: ",").map { piece -> String in
                    let t = piece.trimmingCharacters(in: .whitespaces)
                    var comps = t.split(separator: " ").map(String.init)
                    if let first = comps.first, let m = mapURL(first, base: base) {
                        comps[0] = m
                    }
                    return comps.joined(separator: " ")
                }
                return "\(head)\(q)\(items.joined(separator: ", "))\(q)"
            }
        }

        // 3) CSS 里的 url(...)：<style> 与内联 style 都覆盖
        if let re = try? NSRegularExpression(pattern: "url\\(\\s*([\"']?)([^)\"']+)\\1\\s*\\)",
                                             options: [.caseInsensitive]) {
            out = replaceAll(out, re) { match in
                guard let l = match.firstIndex(of: "(") else { return match }
                var v = String(match[match.index(after: l)...])
                if v.hasSuffix(")") { v.removeLast() }
                let quoted = v.hasPrefix("\"") || v.hasPrefix("'")
                let q = quoted ? String(v.first!) : ""
                if quoted { v.removeFirst(); if v.hasSuffix(q) { v.removeLast() } }
                guard let mapped = mapURL(v, base: base), mapped != v else { return match }
                return "url(\(q)\(mapped)\(q))"
            }
        }

        return out
    }

    /// 单个 URL 转代理路径；不需要改的返回原值
    private static func mapURL(_ raw: String, base: URL) -> String? {
        let v = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if v.isEmpty { return nil }
        let lower = v.lowercased()
        if lower.hasPrefix("data:") || lower.hasPrefix("blob:")
            || lower.hasPrefix("javascript:") || lower.hasPrefix("mailto:")
            || lower.hasPrefix("about:") || lower.hasPrefix("#")
            || lower.hasPrefix("/p?u=") { return nil }
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            return proxyPath(v)
        }
        // 协议相对 URL（//www.googletagmanager.com/gtm.js）：按当前站点协议补全。
        // 旧逻辑当站内路径拼成 https://accounts.pixiv.net//www.xxx → 404，GTM/外链脚本全挂。
        if v.hasPrefix("//") {
            return proxyPath("\(base.scheme ?? "https"):\(v)")
        }
        if v.hasPrefix("/") {
            let origin = "\(base.scheme ?? "https")://\(base.host ?? "")"
            return proxyPath(origin + v)
        }
        // 相对路径：按当前页面地址解析
        if let abs = URL(string: v, relativeTo: base)?.absoluteString,
           abs.hasPrefix("http") {
            return proxyPath(abs)
        }
        return nil
    }

    /// 用正则逐段替换
    private static func replaceAll(_ input: String, _ re: NSRegularExpression,
                                   _ transform: (String) -> String) -> String {
        let ns = input as NSString
        let matches = re.matches(in: input, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return input }
        var result = input
        for m in matches.reversed() {
            guard let r = Range(m.range, in: result) else { continue }
            result.replaceSubrange(r, with: transform(String(result[r])))
        }
        return result
    }
}

// MARK: - 证书

private final class PermissiveDelegate: NSObject, URLSessionDelegate {
    func urlSession(_ session: URLSession,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }

    /// 重定向时：打印目标 + 保住 Host / X-pxb 头，且 URL 仍指向节点。
    /// URLSession 转发重定向会丢掉自定义头，导致节点看不懂、反复 302。
    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        PXVRLogger.info("[proxy] 重定向 \(response.statusCode) → \(request.url?.absoluteString.prefix(100) ?? "-")")
        var new = request
        if let orig = task.originalRequest {
            if let h = orig.value(forHTTPHeaderField: "Host") {
                new.setValue(h, forHTTPHeaderField: "Host")
            }
            for (k, v) in (orig.allHTTPHeaderFields ?? [:]) where k.lowercased().hasPrefix("x-px") {
                new.setValue(v, forHTTPHeaderField: k)
            }
            if let o = orig.url,
               let ou = URLComponents(url: o, resolvingAgainstBaseURL: false),
               var nu = URLComponents(url: new.url ?? o, resolvingAgainstBaseURL: false) {
                nu.scheme = ou.scheme
                nu.host = ou.host
                nu.port = ou.port
                if let fixed = nu.url { new.url = fixed }
            }
        }
        completionHandler(new)
    }
}
