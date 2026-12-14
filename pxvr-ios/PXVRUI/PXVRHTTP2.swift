//
//  PXVRHTTP2.swift
//  PXVRUI
//
//  用系统 URLSession 走 HTTP/2 连节点（ALPN h2）。
//
//  路径：URLSession ──(CONNECT 隧道)──▶ PXVRConnectTunnel ──▶ 节点 IP:port
//        URLSession 与节点做 TLS(SNI=目标域名, ALPN h2)，发 h2 请求（:authority=目标域名，带 x-pxb）
//
//  为什么：原版 OkHttp 默认协议 [h2, http/1.1] 优先 h2；节点现在只回 h2，
//  我们手写的 HTTP/1.1 请求对端接受连接却不回应（挂到超时）。
//

import Foundation
import Network
import CFNetwork

/// 本地 CONNECT 隧道：只把连接导到路由表选出的节点，对别的程序不开放。
final class PXVRConnectTunnel {
    static let shared = PXVRConnectTunnel()
    private let queue = DispatchQueue(label: "pxvr.h2tunnel")
    private var listener: NWListener?
    private(set) var port: UInt16 = 0
    private var done = false

    /// 目标主机 → 节点 (host, port)
    var pickRoute: ((String) -> (String, UInt16)?)?

    func ensureStarted() {
        let sem = DispatchSemaphore(value: 0)
        queue.async { [weak self] in
            guard let self = self else { sem.signal(); return }
            if self.done { sem.signal(); return }
            do {
                let params = NWParameters.tcp
                params.allowLocalEndpointReuse = true
                params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
                let l: NWListener
                do { l = try NWListener(using: params) }
                catch { l = try NWListener(using: .tcp, on: .any) }
                l.newConnectionHandler = { [weak self] conn in self?.handleClient(conn) }
                l.stateUpdateHandler = { [weak self] state in
                    switch state {
                    case .ready:
                        self?.port = l.port?.rawValue ?? 0
                        self?.done = true
                        sem.signal()
                        PXVRLogger.info("[h2] 隧道监听 127.0.0.1:\(self?.port ?? 0)")
                    case .failed(let e):
                        PXVRLogger.warning("[h2] 隧道启动失败: \(e)")
                        sem.signal()
                    default:
                        break
                    }
                }
                self.listener = l
                l.start(queue: self.queue)
            } catch {
                PXVRLogger.warning("[h2] 隧道创建失败: \(error)")
                sem.signal()
            }
        }
        _ = sem.wait(timeout: .now() + 3)
    }

    private func handleClient(_ conn: NWConnection) {
        conn.start(queue: queue)
        readConnectHead(conn, buffer: Data())
    }

    private func readConnectHead(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isDone, err in
            guard let self = self else { conn.cancel(); return }
            var buf = buffer
            if let d = data { buf.append(d) }
            if let r = buf.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buf[..<r.lowerBound], as: UTF8.self)
                let leftover = Data(buf[r.upperBound...])
                self.dialUpstream(client: conn, head: head, leftover: leftover)
            } else if isDone || err != nil || buf.count > 16384 {
                conn.cancel()
            } else {
                self.readConnectHead(conn, buffer: buf)
            }
        }
    }

    private func dialUpstream(client: NWConnection, head: String, leftover: Data) {
        let line = head.split(separator: "\r\n").first.map(String.init) ?? ""
        let parts = line.split(separator: " ").map(String.init)
        guard parts.count >= 2, parts[0].uppercased() == "CONNECT" else {
            client.send(content: Data("HTTP/1.1 502 Bad Gateway\r\n\r\n".utf8),
                        completion: .contentProcessed { _ in client.cancel() })
            return
        }
        let hostPort = parts[1]
        let host = hostPort.split(separator: ":").first.map(String.init) ?? hostPort
        guard let t = pickRoute?(host) else {
            PXVRLogger.warning("[h2] 无可用节点 \(host)")
            client.send(content: Data("HTTP/1.1 502 Bad Gateway\r\n\r\n".utf8),
                        completion: .contentProcessed { _ in client.cancel() })
            return
        }
        PXVRLogger.info("[h2] CONNECT \(host) → \(t.0):\(t.1)")
        let up = NWConnection(host: NWEndpoint.Host(t.0),
                              port: NWEndpoint.Port(rawValue: t.1) ?? 443,
                              using: .tcp)
        up.start(queue: queue)
        client.send(content: Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8),
                    completion: .contentProcessed { _ in })
        if !leftover.isEmpty {
            up.send(content: leftover, completion: .contentProcessed { _ in })
        }
        pipe(client, to: up)
        pipe(up, to: client)
    }

    private func pipe(_ from: NWConnection, to: NWConnection) {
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
            self?.pipe(from, to: to)
        }
    }
}

extension PXVRRawHTTP {
    /// 走 HTTP/2（URLSession + CONNECT 隧道到节点）
    static func requestH2(host: String, method: String, path: String,
                          headers: [String: String], body: Data?,
                          timeout: TimeInterval = 10) async throws -> Response {
        let tunnel = PXVRConnectTunnel.shared
        tunnel.pickRoute = { h in
            let chain = PXVRProxyServer.shared.router.chain(for: h)
            guard let r = chain.first else { return nil }
            return (r.host, UInt16(r.port))
        }
        tunnel.ensureStarted()
        guard tunnel.port > 0 else { throw URLError(.cannotConnectToHost) }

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

        let p = Int(tunnel.port)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [
            kCFNetworkProxiesHTTPEnable as String: 1,
            kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPPort as String: p,
            kCFNetworkProxiesHTTPSEnable as String: 1,
            kCFNetworkProxiesHTTPSProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPSPort as String: p,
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
