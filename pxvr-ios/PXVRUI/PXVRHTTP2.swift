//
//  PXVRHTTP2.swift
//  PXVRUI
//
//  用系统 URLSession 走 HTTP/2 连节点（ALPN h2）。
//
//  路径：URLSession ──(CONNECT 隧道)──▶ PXVRConnectTunnel ──▶ 指定节点 IP:port
//        URLSession 与节点做 TLS(SNI=目标域名, ALPN h2)，发 h2 请求（:authority=目标域名，带 x-pxb）
//
//  为什么：原版 OkHttp 默认协议 [h2, http/1.1] 优先 h2；节点现在只回 h2，
//  我们手写的 HTTP/1.1 请求对端接受连接却不回应（挂到超时）。
//

import Foundation
import Network

/// 每条上游节点一条固定隧道。路由重试必须真正连到当前选中的节点，
/// 不能再从路由表临时取“第一个”（并发时会把鉴权头和实际连接错配）。
final class PXVRConnectTunnelPool {
    static let shared = PXVRConnectTunnelPool()

    private let lock = NSLock()
    private var tunnels: [String: PXVRConnectTunnel] = [:]

    func tunnel(for route: PXVRRouter.Route) -> PXVRConnectTunnel {
        let key = "\(route.host):\(route.port)"
        lock.lock()
        defer { lock.unlock() }
        if let t = tunnels[key] { return t }
        let t = PXVRConnectTunnel(upstreamHost: route.host,
                                  upstreamPort: UInt16(clamping: route.port))
        tunnels[key] = t
        return t
    }
}

/// 本地 CONNECT 隧道：固定转发到构造时指定的节点，对别的程序不开放。
final class PXVRConnectTunnel {
    let upstreamHost: String
    let upstreamPort: UInt16

    private enum StartState { case idle, starting, ready, failed }
    private let condition = NSCondition()
    private var startState: StartState = .idle
    private var listener: NWListener?
    private var _port: UInt16 = 0

    private let listenQueue = DispatchQueue(label: "pxvr.h2tunnel.listen")

    var port: UInt16 {
        condition.lock()
        defer { condition.unlock() }
        return _port
    }

    init(upstreamHost: String, upstreamPort: UInt16) {
        self.upstreamHost = upstreamHost
        self.upstreamPort = upstreamPort
    }

    func ensureStarted() {
        condition.lock()
        if startState == .ready {
            condition.unlock()
            return
        }
        if startState == .starting {
            let deadline = Date().addingTimeInterval(4)
            while startState == .starting && condition.wait(until: deadline) {}
            condition.unlock()
            return
        }
        startState = .starting
        condition.unlock()

        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
            let l: NWListener
            do { l = try NWListener(using: params) }
            catch { l = try NWListener(using: .tcp, on: .any) }

            l.newConnectionHandler = { [weak self] conn in self?.handleClient(conn) }
            l.stateUpdateHandler = { [weak self] state in
                guard let self = self else { return }
                switch state {
                case .ready:
                    self.condition.lock()
                    self._port = l.port?.rawValue ?? 0
                    self.startState = .ready
                    self.condition.broadcast()
                    self.condition.unlock()
                case .failed(let e):
                    PXVRLogger.warning("[h2] 隧道启动失败 \(self.upstreamHost):\(self.upstreamPort): \(e)")
                    self.condition.lock()
                    self.startState = .failed
                    self.condition.broadcast()
                    self.condition.unlock()
                default:
                    break
                }
            }
            condition.lock()
            listener = l
            condition.unlock()
            l.start(queue: listenQueue)
        } catch {
            PXVRLogger.warning("[h2] 隧道创建失败: \(error)")
            condition.lock()
            startState = .failed
            condition.broadcast()
            condition.unlock()
            return
        }

        condition.lock()
        let deadline = Date().addingTimeInterval(4)
        while startState == .starting && condition.wait(until: deadline) {}
        let ok = (startState == .ready)
        if !ok { startState = .failed }
        let p = _port
        condition.unlock()
        if ok {
            PXVRLogger.info("[h2] 隧道 127.0.0.1:\(p) → \(upstreamHost):\(upstreamPort)")
        }
    }

    private func handleClient(_ conn: NWConnection) {
        // 每条连接一个串行队列，避免全局并发回调共享可变状态
        let q = DispatchQueue(label: "pxvr.h2conn")
        conn.start(queue: q)
        readConnectHead(conn, buffer: Data(), queue: q)
    }

    private func readConnectHead(_ conn: NWConnection, buffer: Data, queue: DispatchQueue) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isDone, err in
            guard let self = self else { conn.cancel(); return }
            var buf = buffer
            if let d = data { buf.append(d) }
            if let r = buf.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buf[..<r.lowerBound], as: UTF8.self)
                let leftover = Data(buf[r.upperBound...])
                self.dialUpstream(client: conn, head: head, leftover: leftover, queue: queue)
            } else if isDone || err != nil || buf.count > 16384 {
                conn.cancel()
            } else {
                self.readConnectHead(conn, buffer: buf, queue: queue)
            }
        }
    }

    private func dialUpstream(client: NWConnection, head: String, leftover: Data, queue: DispatchQueue) {
        let line = head.split(separator: "\r\n").first.map(String.init) ?? ""
        let parts = line.split(separator: " ").map(String.init)
        guard parts.count >= 2, parts[0].uppercased() == "CONNECT" else {
            client.send(content: Data("HTTP/1.1 502 Bad Gateway\r\n\r\n".utf8),
                        completion: .contentProcessed { _ in client.cancel() })
            return
        }
        let hostPort = parts[1]
        let host = hostPort.split(separator: ":").first.map(String.init) ?? hostPort

        guard let upPort = NWEndpoint.Port(rawValue: upstreamPort) else {
            client.send(content: Data("HTTP/1.1 502 Bad Gateway\r\n\r\n".utf8),
                        completion: .contentProcessed { _ in client.cancel() })
            return
        }
        let up = NWConnection(host: NWEndpoint.Host(upstreamHost), port: upPort, using: .tcp)
        var settled = false

        up.stateUpdateHandler = { [weak self] state in
            guard let self = self, !settled else { return }
            switch state {
            case .ready:
                settled = true
                PXVRLogger.info("[h2] CONNECT \(host) → \(self.upstreamHost):\(self.upstreamPort)")
                client.send(content: Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8),
                            completion: .contentProcessed { _ in
                    if !leftover.isEmpty {
                        up.send(content: leftover, completion: .contentProcessed { _ in })
                    }
                    self.pipe(client, to: up, queue: queue)
                    self.pipe(up, to: client, queue: queue)
                })
            case .failed(let e):
                settled = true
                PXVRLogger.warning("[h2] 节点连接失败 \(self.upstreamHost):\(self.upstreamPort): \(e)")
                client.send(content: Data("HTTP/1.1 502 Bad Gateway\r\n\r\n".utf8),
                            completion: .contentProcessed { _ in client.cancel() })
                up.cancel()
            default:
                break
            }
        }
        up.start(queue: queue)

        queue.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self = self, !settled else { return }
            settled = true
            PXVRLogger.warning("[h2] 节点连接超时 \(self.upstreamHost):\(self.upstreamPort)")
            client.send(content: Data("HTTP/1.1 502 Bad Gateway\r\n\r\n".utf8),
                        completion: .contentProcessed { _ in client.cancel() })
            up.cancel()
        }
    }

    private func pipe(_ from: NWConnection, to: NWConnection, queue: DispatchQueue) {
        from.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isDone, err in
            if let d = data, !d.isEmpty {
                to.send(content: d, completion: .contentProcessed { se in
                    if se != nil { from.cancel(); to.cancel() }
                })
            }
            if isDone || err != nil {
                to.cancel()
                from.cancel()
                return
            }
            self?.pipe(from, to: to, queue: queue)
        }
    }
}

extension PXVRRawHTTP {
    /// 走 HTTP/2（URLSession + 指定节点的 CONNECT 隧道）
    /// route 必传：鉴权头来自哪条路由，TCP 就必须连哪条路由。
    static func requestH2(route: PXVRRouter.Route,
                          host: String, method: String, path: String,
                          headers: [String: String], body: Data?,
                          timeout: TimeInterval = 10) async throws -> Response {
        let tunnel = PXVRConnectTunnelPool.shared.tunnel(for: route)
        tunnel.ensureStarted()
        let tunnelPort = tunnel.port
        guard tunnelPort > 0 else { throw URLError(.cannotConnectToHost) }

        guard let url = URL(string: "https://\(host)\(path)") else { throw URLError(.badURL) }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = timeout
        req.httpBody = body
        for (k, v) in headers {
            let lk = k.lowercased()
            if lk == "host" || lk == "connection" || lk == "content-length"
                || lk == "transfer-encoding" {
                continue
            }
            req.setValue(v, forHTTPHeaderField: k)
        }

        let p = Int(tunnelPort)
        let cfg = URLSessionConfiguration.ephemeral
        // iOS 上 kCFNetworkProxies* 常量不可用，connectionProxyDictionary 用字符串键
        cfg.connectionProxyDictionary = [
            "HTTPEnable": 1,
            "HTTPProxy": "127.0.0.1",
            "HTTPPort": p,
            "HTTPSEnable": 1,
            "HTTPSProxy": "127.0.0.1",
            "HTTPSPort": p,
        ]
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout + 5
        cfg.httpShouldSetCookies = false
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil

        let delegate = PXVRH2SessionDelegate()
        let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let (data, response): (Data, URLResponse) = try await withCheckedThrowingContinuation { cont in
            session.dataTask(with: req) { d, r, e in
                if let e = e { cont.resume(throwing: e) }
                else if let r = r { cont.resume(returning: (d ?? Data(), r)) }
                else { cont.resume(throwing: URLError(.badServerResponse)) }
            }.resume()
        }

        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        var hdrs: [String: String] = [:]
        var list: [(String, String)] = []
        for (k, v) in http.allHeaderFields {
            let ks = "\(k)", vs = "\(v)"
            hdrs[ks.lowercased()] = vs
            list.append((ks, vs))
        }
        return Response(status: http.statusCode, headers: hdrs, headerList: list, body: data)
    }
}

/// URLSession 回调：接受自签证书；不自动跟随跳转（交回上层统一处理）
final class PXVRH2SessionDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
