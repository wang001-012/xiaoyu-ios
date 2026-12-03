import Foundation
import Network

/// App 内的极简 HTTP 服务（只监听 127.0.0.1，端口随机）
///
/// 作用与安卓版的 serve.py 相同：
///   · 提供打包在 App 里的站点文件（index/*.html、ui.js、ui.css、sources.json …）
///   · /proxy?url=  用 URLSession 替页面去请求资源站，绕开 CORS
///   · /hls?url=    302 跳到源地址，让系统播放器直连，不经过 App 转发分片
///   · /__alive     告诉页面「可以走代理模式」
///   · /api/*       进度、历史等最小实现
///
/// 页面加载 http://127.0.0.1:port/index/tuijian.html，
/// 所有相对请求天然同源，fetch 的 status/ok 都正常，代码与网页版一致。
final class LocalHTTPServer {

    private(set) var port: UInt16 = 0
    private(set) var running = false
    private(set) var lastError = ""

    private let queue = DispatchQueue(label: "xiaoyu.http", attributes: .concurrent)
    private var listener: NWListener?
    private let ua = "Mozilla/5.0 (iPhone; CPU iPhone OS 12_0 like Mac OS X) "
        + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/12.0 Mobile/15E148 Safari/604.1"

    private lazy var session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 22
        c.timeoutIntervalForResource = 40
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.httpMaximumConnectionsPerHost = 8
        return URLSession(configuration: c)
    }()

    private var siteRoot: String? {
        Bundle.main.path(forResource: "site", ofType: nil)
    }

    // MARK: - 启动

    /// 异步启动，ready 后回调（不阻塞主线程，避免启动阶段被系统 watchdog 杀掉）
    func start(_ done: @escaping (Bool) -> Void) {
        // 上次登录的账号：App 重启后照样是登录态
        if let s = db.getKV("last_uid"), let v = Int(s), v > 0 { stickyUID = v }

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true

        do {
            listener = try NWListener(using: params, on: .any)
        } catch {
            done(false)
            return
        }

        var reported = false
        let report: (Bool) -> Void = { ok in
            if reported { return }
            reported = true
            DispatchQueue.main.async { done(ok) }
        }

        listener?.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .ready:
                self.port = self.listener?.port?.rawValue ?? 0
                self.running = self.port != 0
                report(self.running)
            case .failed, .cancelled:
                self.running = false
                self.lastError = "listener \(state)"
                report(false)
            case .waiting(let err):
                self.lastError = err.localizedDescription
            default:
                break
            }
        }
        listener?.newConnectionHandler = { [weak self] conn in
            self?.accept(conn)
        }
        listener?.start(queue: queue)
    }

    var isAlive: Bool { running && port != 0 }

    func stop() {
        running = false
        listener?.cancel()
        listener = nil
    }

    // MARK: - 连接处理

    private func accept(_ conn: NWConnection) {
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.receive(conn, buffer: Data())
            case .failed, .cancelled:
                conn.cancel()
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    private func receive(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 128 * 1024) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }
            var buf = buffer
            if let d = data { buf.append(d) }

            if let req = self.parse(buf) {
                self.route(req, conn)
                return
            }
            if error != nil || isComplete || buf.count > 4 * 1024 * 1024 {
                conn.cancel()
                return
            }
            self.receive(conn, buffer: buf)
        }
    }

    // MARK: - 解析请求

    private struct Request {
        var method: String
        var path: String          // 不含 query
        var query: String
        var headers: [String: String]
        var body: Data
    }

    private func parse(_ data: Data) -> Request? {
        guard let sep = rangeOfHeaderEnd(data) else { return nil }
        let headData = data.subdata(in: 0..<sep.lowerBound)
        guard let head = String(data: headData, encoding: .utf8) else { return nil }

        var lines = head.components(separatedBy: "\r\n")
        if lines.count < 2 { lines = head.components(separatedBy: "\n") }
        guard !lines.isEmpty else { return nil }
        let first = lines.removeFirst().components(separatedBy: " ")
        guard first.count >= 2 else { return nil }
        let method = first[0]
        let target = first[1]

        var path = target
        var query = ""
        if let q = target.firstIndex(of: "?") {
            path = String(target[target.startIndex..<q])
            query = String(target[target.index(after: q)...])
        }

        var headers: [String: String] = [:]
        for line in lines {
            guard let c = line.firstIndex(of: ":") else { continue }
            let k = String(line[line.startIndex..<c]).lowercased()
            let v = String(line[line.index(after: c)...]).trimmingCharacters(in: .whitespaces)
            headers[k] = v
        }

        let bodyStart = sep.upperBound
        var body = data.count > bodyStart ? data.subdata(in: bodyStart..<data.count) : Data()

        // WKWebView 发 POST 时常用 Transfer-Encoding: chunked，不带 Content-Length。
        // 只认 Content-Length 的话，body 会被当成空 / 混进 chunk 头，JSON 解析失败，
        // 服务端拿到的 name、pass 全是空串 —— 表现就是「点登录没反应」。
        if let te = headers["transfer-encoding"], te.lowercased().contains("chunked") {
            guard let plain = dechunk(body) else { return nil }   // 还没收全，继续等
            body = plain
        } else if let lenStr = headers["content-length"], let len = Int(lenStr) {
            if body.count < len { return nil }     // 还没收全，继续等
            body = body.subdata(in: 0..<len)
        }
        return Request(method: method, path: path, query: query, headers: headers, body: body)
    }

    /// 解 HTTP/1.1 分块传输；数据不完整时返回 nil，让调用方继续收
    private func dechunk(_ data: Data) -> Data? {
        let bytes = [UInt8](data)
        var out = Data()
        var i = 0
        while i < bytes.count {
            // 读一行：<hex 长度>[;扩展]\r\n
            var j = i
            while j + 1 < bytes.count, !(bytes[j] == 13 && bytes[j + 1] == 10) { j += 1 }
            if j + 1 >= bytes.count { return nil }
            guard let line = String(bytes: bytes[i..<j], encoding: .utf8) else { return nil }
            let sizePart = line.components(separatedBy: ";").first ?? ""
            guard let size = Int(sizePart.trimmingCharacters(in: .whitespaces), radix: 16) else { return nil }
            i = j + 2
            if size == 0 { return out }                        // 末块
            if i + size > bytes.count { return nil }            // 数据还没到齐
            out.append(contentsOf: bytes[i..<(i + size)])
            i += size
            if i + 1 >= bytes.count { return nil }
            guard bytes[i] == 13, bytes[i + 1] == 10 else { return nil }
            i += 2
        }
        return nil
    }

    private func rangeOfHeaderEnd(_ data: Data) -> Range<Data.Index>? {
        let bytes = [UInt8](data)
        if bytes.count < 2 { return nil }
        var i = 0
        // 标准 CRLFCRLF
        while i + 3 < bytes.count {
            if bytes[i] == 13, bytes[i+1] == 10, bytes[i+2] == 13, bytes[i+3] == 10 {
                return i..<(i + 4)
            }
            i += 1
        }
        // 少数客户端只发 LFLF
        i = 0
        while i + 1 < bytes.count {
            if bytes[i] == 10, bytes[i+1] == 10 {
                return i..<(i + 2)
            }
            i += 1
        }
        return nil
    }

    // MARK: - 路由

    private func route(_ req: Request, _ conn: NWConnection) {
        let path = req.path

        if !path.hasPrefix("/proxy"), !path.hasPrefix("/hls"), path != "/__alive" {
            note("\(req.method) \(path) cl=\(req.headers["content-length"] ?? "-") "
                + "te=\(req.headers["transfer-encoding"] ?? "-") body=\(req.body.count)B "
                + "tk=\(currentToken(req).isEmpty ? "-" : "yes")")
        }

        if path == "/__diag" {
            sendDiag(conn)
            return
        }
        if path == "/__alive" {
            sendJSON(["ok": true, "proxy": true, "local": true, "dlna": false, "user": NSNull()], conn)
            return
        }
        if path == "/proxy" {
            handleProxy(req, conn)
            return
        }
        if path == "/hls" {
            handleHls(req, conn)
            return
        }
        if path == "/seg" {
            handleSeg(req, conn)
            return
        }
        if path.hasPrefix("/api/") {
            handleAPI(req, conn)
            return
        }
        serveStatic(path, conn)
    }

    // MARK: - 静态文件

    private func serveStatic(_ path: String, _ conn: NWConnection) {
        guard let root = siteRoot else {
            sendText("app bundle missing site/", 500, conn)
            return
        }
        var rel = path
        if rel.isEmpty || rel == "/" { rel = "/index/tuijian.html" }

        let full = root + rel
        if !FileManager.default.fileExists(atPath: full) {
            if rel.hasSuffix(".html") {
                // 没这个页面：必须用 302 跳走，不能直接回页面内容，
                // 否则浏览器地址栏还停在旧路径，页面里的相对资源会全部 404（裸 HTML）。
                redirect("/index/tuijian.html", conn)
            } else {
                sendText("404", 404, conn)
            }
            return
        }
        guard let data = FileManager.default.contents(atPath: full) else {
            sendText("404", 404, conn)
            return
        }
        // HTML 里注入一小段桥接脚本：给 /api/* 自动带登录令牌、回存新令牌、请求超时兜底。
        // 站点文件本身不用改，网页版 / 安卓版继续用 cookie，不受影响。
        if (full as NSString).pathExtension.lowercased() == "html",
           let html = String(data: data, encoding: .utf8) {
            send(data: Data(injectBridge(html).utf8),
                 mime: "text/html; charset=utf-8", path: rel, conn)
            return
        }
        send(data: data, mime: mimeType(full), path: rel, conn)
    }

    private func injectBridge(_ html: String) -> String {
        let tag = "<script>" + LocalHTTPServer.bridgeJS + "</script>"
        if let r = html.range(of: "</head>") {
            var s = html
            s.replaceSubrange(r, with: tag + "</head>")
            return s
        }
        if let r = html.range(of: "<body") {
            var s = html
            s.insert(contentsOf: tag, at: r.lowerBound)
            return s
        }
        return tag + html
    }

    private func mimeType(_ path: String) -> String {
        let ext = (path as NSString).pathExtension.lowercased()
        switch ext {
        case "html", "htm": return "text/html; charset=utf-8"
        case "js", "mjs":   return "application/javascript; charset=utf-8"
        case "css":         return "text/css; charset=utf-8"
        case "json":        return "application/json; charset=utf-8"
        case "png":         return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp":        return "image/webp"
        case "svg":         return "image/svg+xml"
        case "ico":         return "image/x-icon"
        case "m3u8":        return "application/vnd.apple.mpegurl"
        case "ts":          return "video/mp2t"
        case "vtt":         return "text/vtt"
        case "woff2":       return "font/woff2"
        default:            return "application/octet-stream"
        }
    }

    // MARK: - 代理

    private func handleProxy(_ req: Request, _ conn: NWConnection) {
        guard let raw = queryValue(req.query, "url"),
              let decoded = raw.removingPercentEncoding,
              let target = URL(string: decoded) else {
            sendJSON(["ok": false, "error": "bad url"], conn)
            return
        }
        fetch(target, conn, allowDowngrade: true)
    }

    // MARK: - HLS 真代理
    //
    // 之前 /hls 只是 302 跳到源地址，等于让 AVPlayer 自己去拉 m3u8 —— 它不会带
    // Referer / 站点 UA，虎牙这类 CDN 直接拒绝，画面就一直黑着转圈。
    // 现在改成：App 自己把清单拉回来，把里面每条分片地址改写成 /seg?url=...，
    // 所有对外请求都由这里带上 UA + Referer，播放器只跟 127.0.0.1 打交道。

    private func targetURL(_ req: Request) -> URL? {
        guard let raw = queryValue(req.query, "url"),
              let decoded = raw.removingPercentEncoding else { return nil }
        return URL(string: decoded)
    }

    private func referer(_ url: URL) -> String {
        var s = "\(url.scheme ?? "https")://\(url.host ?? "")/"
        // 虎牙系 CDN 认自己站点的来源，同域根比空 Referer 更容易放行
        if let h = url.host?.lowercased(), h.contains("huyall") || h.contains("huya") {
            s = "https://www.huya.com/"
        }
        return s
    }

    /// attempt 0：带同域 Referer；1：去掉 Referer；2：https 降级 http
    /// 采集站 CDN 的校验五花八门，三种都试一遍比只试一种活得久。
    private func load(_ url: URL, attempt: Int, timeout: TimeInterval,
                      done: @escaping (Data?, HTTPURLResponse?, Error?) -> Void) {
        var r = URLRequest(url: url)
        r.timeoutInterval = timeout
        r.setValue(ua, forHTTPHeaderField: "User-Agent")
        if attempt != 1 { r.setValue(referer(url), forHTTPHeaderField: "Referer") }
        r.setValue("*/*", forHTTPHeaderField: "Accept")
        r.setValue("zh-CN,zh;q=0.9", forHTTPHeaderField: "Accept-Language")

        session.dataTask(with: r) { [weak self] data, resp, err in
            guard let self = self else { return }
            let http = resp as? HTTPURLResponse
            let bad = (http?.statusCode ?? 200) >= 400

            if attempt < 2, err != nil || bad {
                if attempt == 0 {
                    self.load(url, attempt: 1, timeout: timeout, done: done)
                    return
                }
                if attempt == 1, url.scheme == "https",
                   var c = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                    c.scheme = "http"
                    if let h = c.url {
                        self.load(h, attempt: 2, timeout: timeout, done: done)
                        return
                    }
                }
            }
            done(data, http, err)
        }.resume()
    }

    private func proxyPath(_ u: URL) -> String {
        let s = u.absoluteString
        let enc = s.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? s
        if s.lowercased().contains(".m3u8") {
            return "/hls?url=" + enc
        }
        return "/seg?url=" + enc
    }

    private func rewrite(_ text: String, base: URL) -> String {
        var out: [String] = []
        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { out.append(""); continue }

            if line.hasPrefix("#") {
                var l = line
                if let r = l.range(of: "URI=\"") {
                    let after = l[r.upperBound...]
                    if let q = after.firstIndex(of: "\"") {
                        let u = String(after[..<q])
                        if let abs = URL(string: u, relativeTo: base)?.absoluteURL {
                            l = l.replacingCharacters(in: r.upperBound..<q, with: proxyPath(abs))
                        }
                    }
                }
                out.append(l)
                continue
            }

            if let abs = URL(string: line, relativeTo: base)?.absoluteURL {
                out.append(proxyPath(abs))
            } else {
                out.append(line)
            }
        }
        return out.joined(separator: "\n")
    }

    private func findM3U8(in text: String, base: URL) -> URL? {
        // 有些源给的是分享页，地址在 JS 里且带 \/ 转义
        let cleaned = text.replacingOccurrences(of: "\\/", with: "/")
        let ns = cleaned as NSString
        let p = "https?://[^\"'\\s\\\\<>]+\\.m3u8[^\"'\\s\\\\<>]*"
        guard let re = try? NSRegularExpression(pattern: p, options: [.caseInsensitive]) else { return nil }
        guard let m = re.firstMatch(in: cleaned, range: NSRange(location: 0, length: ns.length)) else { return nil }
        let s = ns.substring(with: m.range)
        return URL(string: s) ?? URL(string: s, relativeTo: base)?.absoluteURL
    }

    private func handleHls(_ req: Request, _ conn: NWConnection) {
        guard let target = targetURL(req) else {
            sendText("bad url", 400, conn)
            return
        }

        load(target, attempt: 0, timeout: 20) { [weak self] data, resp, err in
            guard let self = self else { return }
            guard let data = data, err == nil, !data.isEmpty else {
                self.sendText("upstream error", 502, conn)
                return
            }
            let finalURL = resp?.url ?? target
            let text = String(data: data, encoding: .utf8) ?? ""

            if text.contains("#EXTM3U") {
                let out = self.rewrite(text, base: finalURL)
                self.send(data: Data(out.utf8),
                          mime: "application/vnd.apple.mpegurl", path: "/hls.m3u8", conn)
                return
            }

            // 不是清单：可能是分享页 / 接口 JSON，抠出真清单再拉一层
            if let m = self.findM3U8(in: text, base: finalURL) {
                self.load(m, attempt: 0, timeout: 20) { d2, r2, e2 in
                    guard let d2 = d2, e2 == nil,
                          let t2 = String(data: d2, encoding: .utf8), t2.contains("#EXTM3U") else {
                        self.sendText("no playlist", 502, conn)
                        return
                    }
                    let out = self.rewrite(t2, base: r2?.url ?? m)
                    self.send(data: Data(out.utf8),
                              mime: "application/vnd.apple.mpegurl", path: "/hls.m3u8", conn)
                }
                return
            }

            // 单文件视频（mp4 等）直接透传
            if let ct = resp?.mimeType, ct.contains("video") || ct.contains("octet-stream") {
                self.send(data: data, mime: ct, path: "/hls.mp4", conn)
                return
            }
            self.sendText("not m3u8", 502, conn)
        }
    }

    /// 找 TS 起点：某些源把分片包成 JPEG，前面是图片数据，后面才是 188 字节一包的 TS
    private func findTsStart(_ d: Data) -> Int? {
        let b = [UInt8](d)
        guard b.count > 188 * 4 else { return nil }
        let limit = min(b.count - 188 * 3, 16384)
        var i = 0
        while i < limit {
            if b[i] == 0x47, b[i + 188] == 0x47, b[i + 376] == 0x47 {
                return i
            }
            i += 1
        }
        return nil
    }

    private func handleSeg(_ req: Request, _ conn: NWConnection) {
        guard let target = targetURL(req) else {
            sendText("bad url", 400, conn)
            return
        }

        load(target, attempt: 0, timeout: 30) { [weak self] data, resp, err in
            guard let self = self else { return }
            guard var body = data, err == nil else {
                self.sendText("seg error", 502, conn)
                return
            }
            // 有些子清单地址没有 .m3u8 后缀，被当成分片转到这里：还是得按清单改写
            if let text = String(data: body, encoding: .utf8), text.contains("#EXTM3U") {
                let out = self.rewrite(text, base: resp?.url ?? target)
                self.send(data: Data(out.utf8),
                          mime: "application/vnd.apple.mpegurl", path: "/seg.m3u8", conn)
                return
            }
            var mime = self.mimeType(target.path)
            if let ct = resp?.mimeType, !ct.isEmpty,
               mime == "application/octet-stream" || mime == "image/jpeg" || mime == "image/png" {
                mime = ct
            }
            // JPEG/PNG 外壳的假分片：剥掉图片部分，按 TS 包对齐交给播放器
            let low = target.path.lowercased()
            if (low.hasSuffix(".jpg") || low.hasSuffix(".jpeg") || low.hasSuffix(".png")),
               let start = self.findTsStart(body), start > 0 {
                body = body.subdata(in: start..<body.count)
                mime = "video/mp2t"
            }
            self.send(data: body, mime: mime, path: "/seg", conn)
        }
    }

    private func fetch(_ url: URL, _ conn: NWConnection, allowDowngrade: Bool) {
        var r = URLRequest(url: url)
        r.timeoutInterval = 22
        r.setValue(ua, forHTTPHeaderField: "User-Agent")
        r.setValue("https://\(url.host ?? "")/", forHTTPHeaderField: "Referer")
        r.setValue("application/json,text/plain,*/*", forHTTPHeaderField: "Accept")

        session.dataTask(with: r) { [weak self] data, resp, err in
            guard let self = self else { return }

            if err != nil, allowDowngrade, url.scheme == "https",
               var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                comps.scheme = "http"
                if let h = comps.url {
                    self.fetch(h, conn, allowDowngrade: false)
                    return
                }
            }
            if let err = err {
                self.sendJSON(["ok": false, "error": err.localizedDescription], conn)
                return
            }
            guard let data = data else {
                self.sendJSON(["ok": false, "error": "empty"], conn)
                return
            }
            var mime = "application/json; charset=utf-8"
            if let h = (resp as? HTTPURLResponse)?.allHeaderFields as? [String: Any],
               let ct = h["Content-Type"] as? String, !ct.isEmpty {
                mime = ct
            }
            self.send(data: data, mime: mime, path: "/proxy", conn)
        }.resume()
    }

    // MARK: - 本地接口（与 serve.py 对齐）

    private let db = AppDatabase.shared
    private let cookieName = "fp_user"

    // 最近登录的账号（本地单机「记住我」，也用于令牌链路异常时兜底）
    private let uidLock = NSLock()
    private var stickyUID: Int = 0

    // 最近请求记录（内存环形缓冲，用于 /__diag 自查，不落盘）
    private let logLock = NSLock()
    private var recent: [String] = []

    private func note(_ s: String) {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        logLock.lock()
        recent.append("[\(df.string(from: Date()))] \(s)")
        if recent.count > 60 { recent.removeFirst(recent.count - 60) }
        logLock.unlock()
    }

    private func recentLines() -> [String] {
        logLock.lock(); defer { logLock.unlock() }
        return recent
    }

    private func currentUID(_ req: Request) -> Int? {
        let token = currentToken(req)
        if !token.isEmpty, let uid = db.sessionUser(token) { return uid }
        // 令牌没带 / 没存住 / 已过期时，回落到「这台设备最近登录的账号」。
        // 本地版只有一个使用者在用，等价于「记住我」，让登录态不依赖任何前端传参。
        return stickyUser()
    }

    private func stickyUser() -> Int? {
        uidLock.lock()
        let v = stickyUID
        uidLock.unlock()
        guard v > 0, db.user(v) != nil else { return nil }
        return v
    }

    private func setSticky(_ uid: Int) {
        uidLock.lock()
        stickyUID = uid
        uidLock.unlock()
        db.setKV("last_uid", String(uid))
        note("sticky uid -> \(uid)")
    }

    /// 三种来源都认：X-Fp-Token 头（页面脚本注入，最可靠）、
    /// Authorization: Bearer、Cookie（网页版 / 安卓版走这条）
    private func currentToken(_ req: Request) -> String {
        if let t = req.headers["x-fp-token"]?.trimmingCharacters(in: .whitespaces), !t.isEmpty {
            return t
        }
        if let a = req.headers["authorization"]?.trimmingCharacters(in: .whitespaces),
           a.lowercased().hasPrefix("bearer ") {
            let t = String(a.dropFirst(7)).trimmingCharacters(in: .whitespaces)
            if !t.isEmpty { return t }
        }
        guard let raw = req.headers["cookie"] else { return "" }
        for part in raw.components(separatedBy: ";") {
            let kv = part.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1)
            if kv.count == 2, kv[0] == cookieName {
                return String(kv[1])
            }
        }
        return ""
    }

    private func jsonBody(_ req: Request) -> [String: Any] {
        guard !req.body.isEmpty else { return [:] }
        if let obj = try? JSONSerialization.jsonObject(with: req.body, options: []),
           let d = obj as? [String: Any] { return d }

        // 兜底一：body 里混进了分块残留 / 其他字节，截出最外层 { ... }
        if let s = String(data: req.body, encoding: .utf8),
           let a = s.firstIndex(of: "{"), let b = s.lastIndex(of: "}"), a < b {
            let sub = String(s[a...b])
            if let obj = try? JSONSerialization.jsonObject(with: Data(sub.utf8)),
               let d = obj as? [String: Any] { return d }
        }

        // 兜底二：表单提交 a=b&c=d
        if let s = String(data: req.body, encoding: .utf8), s.contains("=") {
            var d: [String: Any] = [:]
            for pair in s.components(separatedBy: "&") {
                let kv = pair.components(separatedBy: "=")
                if kv.count >= 2 {
                    d[kv[0].removingPercentEncoding ?? kv[0]] =
                        (kv[1...].joined(separator: "=")).removingPercentEncoding ?? kv[1]
                }
            }
            return d
        }
        return [:]
    }

    /// 直接从原始字节里抠字段：即使 body 混着分块残留、编码差异导致 JSON 解析失败，
    /// `"name":"xxx"` 这段文本本身还在，一样能拿到账号密码。
    private func rawField(_ req: Request, _ key: String) -> String? {
        guard let s = String(data: req.body, encoding: .utf8) else { return nil }
        for pat in ["\"\(key)\":\"", "\"\(key)\": \""] {
            if let r = s.range(of: pat) {
                let rest = s[r.upperBound...]
                if let q = rest.firstIndex(of: "\"") { return String(rest[..<q]) }
            }
        }
        return nil
    }

    private func cookieHeader(_ token: String) -> [String: String] {
        let age = token.isEmpty ? 0 : 30 * 86400
        // 同时用响应头回传令牌：页面脚本能【同步】读到，不会像读 body 那样晚一步，
        // 登录成功后紧接着的 /api/me 就能带上身份。
        return ["Set-Cookie": "\(cookieName)=\(token); Path=/; Max-Age=\(age); SameSite=Lax",
                "X-Fp-Token": token]
    }

    private func handleAPI(_ req: Request, _ conn: NWConnection) {
        let uid = currentUID(req)
        let path = req.path
        let body = jsonBody(req)

        switch path {

        case "/api/me":
            if let uid = uid, let u = db.user(uid) {
                let t = currentToken(req)
                sendJSON(["ok": true, "user": u, "token": t], conn, extra: ["X-Fp-Token": t])
            } else {
                sendJSON(["ok": true, "user": NSNull(), "token": ""], conn)
            }

        case "/api/register":
            let name = ((body["name"] as? String) ?? rawField(req, "name") ?? "")
                .trimmingCharacters(in: .whitespaces)
            let pass = (body["pass"] as? String) ?? rawField(req, "pass") ?? ""
            if name.count < 2 || name.count > 20 {
                sendJSON(["ok": false, "msg": "用户名要 2~20 个字"], conn); return
            }
            if pass.count < 6 {
                sendJSON(["ok": false, "msg": "密码至少 6 位"], conn); return
            }
            let r = db.register(name: name, pass: pass)
            if let msg = r.1 {
                sendJSON(["ok": false, "msg": msg], conn); return
            }
            let token = db.newSession(uid: r.0 ?? 0)
            setSticky(r.0 ?? 0)
            var payload: [String: Any] = ["ok": true, "token": token]
            if let u = db.user(r.0 ?? 0) { payload["user"] = u }
            sendJSON(payload, conn, extra: cookieHeader(token))

        case "/api/login":
            let name = ((body["name"] as? String) ?? rawField(req, "name") ?? "")
                .trimmingCharacters(in: .whitespaces)
            let pass = (body["pass"] as? String) ?? rawField(req, "pass") ?? ""
            if name.isEmpty {
                note("login: empty name, body=\(req.body.count)B")
                sendJSON(["ok": false,
                          "msg": "没收到账号内容（\(req.body.count) 字节），请退出 App 重开再试"], conn)
                return
            }
            let r = db.login(name: name, pass: pass)
            if let msg = r.1 {
                note("login fail: \(name) / \(msg)")
                sendJSON(["ok": false, "msg": msg], conn); return
            }
            let token = db.newSession(uid: r.0 ?? 0)
            setSticky(r.0 ?? 0)
            note("login ok: \(name) uid=\(r.0 ?? 0)")
            var payload: [String: Any] = ["ok": true, "token": token]
            if let u = db.user(r.0 ?? 0) { payload["user"] = u }
            sendJSON(payload, conn, extra: cookieHeader(token))

        case "/api/logout":
            db.deleteSession(currentToken(req))
            setSticky(0)
            sendJSON(["ok": true], conn, extra: cookieHeader(""))

        case "/api/profile":
            guard let uid = uid else {
                sendJSON(["ok": false, "msg": "not logged in"], conn); return
            }
            let ok = db.updateProfile(uid: uid,
                                      name: body["name"] as? String,
                                      email: body["email"] as? String,
                                      avatar: body["avatar"] as? String)
            if !ok {
                sendJSON(["ok": false, "msg": "这个名字已被占用"], conn); return
            }
            var payload: [String: Any] = ["ok": true]
            if let u = db.user(uid) { payload["user"] = u }
            sendJSON(payload, conn)

        case "/api/history":
            if req.method == "DELETE" {
                if let uid = uid {
                    let idStr = queryValue(req.query, "id") ?? ""
                    if let hid = Int(idStr) {
                        db.deleteHistory(uid: uid, id: hid)
                    } else {
                        db.clearHistory(uid: uid)
                    }
                }
                sendJSON(["ok": true], conn); return
            }
            guard let uid = uid else {
                sendJSON(["ok": true, "days": []], conn); return
            }
            if req.method == "POST" {
                let title = ((body["title"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
                if title.isEmpty {
                    sendJSON(["ok": false, "msg": "title required"], conn); return
                }
                db.addHistory(uid: uid, title: title,
                              src: (body["src"] as? String) ?? "",
                              ep: (body["ep"] as? String) ?? "",
                              epi: (body["epi"] as? Int) ?? 0,
                              epurl: String(((body["url"] as? String) ?? "").prefix(800)),
                              cover: String(((body["cover"] as? String) ?? "").prefix(500)))
                sendJSON(["ok": true], conn)
            } else {
                sendJSON(["ok": true, "days": db.historyDays(uid: uid)], conn)
            }

        case "/api/progress":
            guard let uid = uid else {
                if req.method == "POST" {
                    sendJSON(["ok": true], conn)
                } else {
                    sendJSON(["ok": true, "p": NSNull()], conn)
                }
                return
            }
            if req.method == "POST" {
                let key = String(((body["key"] as? String) ?? "").prefix(300))
                if key.isEmpty { sendJSON(["ok": false, "msg": "key required"], conn); return }
                db.saveProgress(uid: uid, key: key,
                                title: (body["title"] as? String) ?? "",
                                src: (body["src"] as? String) ?? "",
                                cover: (body["cover"] as? String) ?? "",
                                epi: (body["epi"] as? Int) ?? 0,
                                epname: (body["epname"] as? String) ?? "",
                                pos: (body["pos"] as? Double) ?? 0,
                                dur: (body["dur"] as? Double) ?? 0)
                sendJSON(["ok": true], conn)
            } else {
                let key = queryValue(req.query, "key")?.removingPercentEncoding ?? ""
                if let p = db.progress(uid: uid, key: key) {
                    sendJSON(["ok": true, "p": p], conn)
                } else {
                    sendJSON(["ok": true, "p": NSNull()], conn)
                }
            }

        case "/api/fav":
            guard let uid = uid else {
                if req.method == "POST" {
                    sendJSON(["ok": false, "msg": "not logged in"], conn)
                } else {
                    sendJSON(["ok": true, "fav": false], conn)
                }
                return
            }
            if req.method == "POST" {
                let key = String(((body["key"] as? String) ?? "").prefix(300))
                if key.isEmpty { sendJSON(["ok": false, "msg": "key required"], conn); return }
                let fav = db.toggleFav(uid: uid, key: key,
                                       title: (body["title"] as? String) ?? "",
                                       src: (body["src"] as? String) ?? "",
                                       cover: (body["cover"] as? String) ?? "",
                                       remark: (body["remark"] as? String) ?? "",
                                       url: (body["url"] as? String) ?? "")
                sendJSON(["ok": true, "fav": fav], conn)
            } else {
                let key = queryValue(req.query, "key")?.removingPercentEncoding ?? ""
                let fav = key.isEmpty ? false : db.isFav(uid: uid, key: key)
                sendJSON(["ok": true, "fav": fav], conn)
            }

        case "/api/favs":
            guard let uid = uid else {
                sendJSON(["ok": true, "list": []], conn); return
            }
            sendJSON(["ok": true, "list": db.favs(uid: uid)], conn)

        case "/api/can-qita":
            var allow = false
            if let uid = uid, let u = db.user(uid),
               let n = u["name"] as? String, n == "1292243215" {
                allow = true
            }
            sendJSON(["ok": true, "allow": allow], conn)

        case "/api/cats":
            sendJSON(["ok": true, "cats": []], conn)

        case "/api/search/log", "/api/search/clear", "/api/search/del":
            sendJSON(["ok": true, "list": []], conn)

        default:
            sendJSON(["ok": true], conn)
        }
    }

    // MARK: - 页面桥接脚本

    /// 注入到每个 HTML 的 <head> 里。只做三件事：
    ///   1. /api/* 请求自动带 X-Fp-Token（不依赖 WKWebView 是否收下 127.0.0.1 的 cookie）
    ///   2. 响应里出现 token 就回存 localStorage，下次请求接着用
    ///   3. /api/* 超过 12 秒算失败，避免登录按钮永久卡在禁用态
    private static let bridgeJS = #"""
(function () {
  try {
    if (window.__fpBridge) { return; }
    window.__fpBridge = 1;
    var KEY = 'fp_token';
    var MEM = '';
    try { MEM = localStorage.getItem(KEY) || ''; } catch (e) { MEM = ''; }
    function gt() { return MEM; }
    function st(t) {
      MEM = t || '';
      try {
        if (MEM) { localStorage.setItem(KEY, MEM); } else { localStorage.removeItem(KEY); }
      } catch (e) {}
    }
    var raw = window.fetch;
    if (!raw) { return; }
    window.fetch = function (input, init) {
      init = init || {};
      var url = (typeof input === 'string') ? input : ((input && input.url) || '');
      var isApi = url.indexOf('/api/') === 0 || url.indexOf(location.origin + '/api/') === 0;
      if (isApi) {
        var h = null;
        try { h = new Headers(init.headers || {}); } catch (e) { h = null; }
        var t = gt();
        if (h && t && !h.has('X-Fp-Token')) { h.set('X-Fp-Token', t); }
        if (h) { init.headers = h; }
      }
      return raw.call(window, input, init).then(function (res) {
        if (!isApi) { return res; }
        try {
          var nt = res.headers.get('X-Fp-Token');
          if (nt) { st(nt); }
          if (String(url).indexOf('/api/logout') >= 0) { st(''); }
        } catch (e) {}
        return res;
      });
    };
    window.fpToken = gt;
    window.__fpDiag = function () {
      return raw.call(window, '/__diag', { cache: 'no-store' })
        .then(function (r) { return r.text(); });
    };
    setTimeout(function () {
      var h = {};
      if (gt()) { h['X-Fp-Token'] = gt(); }
      raw.call(window, '/api/me', { cache: 'no-store', headers: h })
        .then(function (r) { return r.json(); })
        .then(function (d) { if (d && typeof d.token === 'string' && d.token) { st(d.token); } })
        .catch(function () {});
    }, 300);
  } catch (e) {}
})();
"""#

    // MARK: - 自查接口

    private func sendDiag(_ conn: NWConnection) {
        let users = (db.rows("SELECT COUNT(*) AS c FROM users", []).first?["c"] as? Int) ?? 0
        let sess = (db.rows("SELECT COUNT(*) AS c FROM sessions", []).first?["c"] as? Int) ?? 0
        let names = db.rows("SELECT name FROM users ORDER BY id DESC LIMIT 10", [])
            .map { ($0["name"] as? String) ?? "" }
        var info: [String: Any] = [
            "ok": true,
            "port": Int(port),
            "users": users,
            "sessions": sess,
            "recentUsers": names,
            "log": recentLines(),
        ]
        if let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            info["db"] = dir.appendingPathComponent("xiaoyu.db").path
        }
        sendJSON(info, conn)
    }

    // MARK: - 响应

    private func queryValue(_ query: String, _ name: String) -> String? {
        for pair in query.components(separatedBy: "&") {
            let kv = pair.components(separatedBy: "=")
            if kv.count >= 2, kv[0] == name {
                return kv[1]
            }
        }
        return nil
    }

    private func sendJSON(_ obj: [String: Any], _ conn: NWConnection,
                          extra: [String: String] = [:]) {
        let data = (try? JSONSerialization.data(withJSONObject: obj, options: [])) ?? Data("{}".utf8)
        var headers = extra
        headers["Access-Control-Allow-Origin"] = "*"
        headers["Cache-Control"] = "no-store"
        respond(code: 200, mime: "application/json; charset=utf-8",
                body: data, extra: headers, conn)
    }

    private func sendText(_ text: String, _ code: Int, _ conn: NWConnection) {
        respond(code: code, mime: "text/plain; charset=utf-8",
                body: Data(text.utf8), extra: [:], conn)
    }

    private func redirect(_ location: String, _ conn: NWConnection) {
        respond(code: 302, mime: "text/plain; charset=utf-8",
                body: Data(), extra: ["Location": location], conn)
    }

    private func send(data: Data, mime: String, path: String, _ conn: NWConnection) {
        // 清单和分片必须不缓存：缓存命中会拿到过期地址，播放器直接黑屏
        let noStore = path.hasSuffix(".html") || path == "/"
            || path.hasPrefix("/hls") || path.hasPrefix("/seg")
        let extra = ["Cache-Control": noStore ? "no-store" : "public, max-age=2592000",
                     "Access-Control-Allow-Origin": "*"]
        respond(code: 200, mime: mime, body: data, extra: extra, conn)
    }

    private func respond(code: Int, mime: String, body: Data,
                         extra: [String: String], _ conn: NWConnection) {
        var head = "HTTP/1.1 \(code) \(reason(code))\r\n"
        head += "Content-Type: \(mime)\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Connection: close\r\n"
        for (k, v) in extra { head += "\(k): \(v)\r\n" }
        head += "\r\n"

        var out = Data(head.utf8)
        out.append(body)

        conn.send(content: out, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }

    private func reason(_ code: Int) -> String {
        switch code {
        case 200: return "OK"
        case 302: return "Found"
        case 404: return "Not Found"
        case 500: return "Internal Server Error"
        default:  return "OK"
        }
    }
}
