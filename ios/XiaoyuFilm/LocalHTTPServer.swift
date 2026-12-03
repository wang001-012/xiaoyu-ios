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
        if let lenStr = headers["content-length"], let len = Int(lenStr) {
            if body.count < len { return nil }     // 还没收全，继续等
            body = body.subdata(in: 0..<len)
        }
        return Request(method: method, path: path, query: query, headers: headers, body: body)
    }

    private func rangeOfHeaderEnd(_ data: Data) -> Range<Data.Index>? {
        let pattern: [UInt8] = [13, 10, 13, 10]
        let bytes = [UInt8](data)
        if bytes.count < 4 { return nil }
        var i = 0
        while i + 3 < bytes.count {
            if bytes[i] == pattern[0], bytes[i+1] == pattern[1],
               bytes[i+2] == pattern[2], bytes[i+3] == pattern[3] {
                return i..<(i + 4)
            }
            i += 1
        }
        return nil
    }

    // MARK: - 路由

    private func route(_ req: Request, _ conn: NWConnection) {
        let path = req.path

        if path == "/__alive" {
            sendJSON(["ok": true, "proxy": true, "dlna": false, "user": NSNull()], conn)
            return
        }
        if path == "/proxy" {
            handleProxy(req, conn)
            return
        }
        if path == "/hls" {
            if let target = queryValue(req.query, "url"), !target.isEmpty {
                redirect(target, conn)
            } else {
                sendJSON(["ok": false, "error": "missing url"], conn)
            }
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
        send(data: data, mime: mimeType(full), path: rel, conn)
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

    private func currentUID(_ req: Request) -> Int? {
        guard let raw = req.headers["cookie"] else { return nil }
        for part in raw.components(separatedBy: ";") {
            let kv = part.trimmingCharacters(in: .whitespaces).components(separatedBy: "=")
            if kv.count >= 2, kv[0] == cookieName {
                return db.sessionUser(kv[1])
            }
        }
        return nil
    }

    private func currentToken(_ req: Request) -> String {
        guard let raw = req.headers["cookie"] else { return "" }
        for part in raw.components(separatedBy: ";") {
            let kv = part.trimmingCharacters(in: .whitespaces).components(separatedBy: "=")
            if kv.count >= 2, kv[0] == cookieName { return kv[1] }
        }
        return ""
    }

    private func jsonBody(_ req: Request) -> [String: Any] {
        guard !req.body.isEmpty,
              let obj = try? JSONSerialization.jsonObject(with: req.body, options: []),
              let d = obj as? [String: Any] else { return [:] }
        return d
    }

    private func cookieHeader(_ token: String) -> [String: String] {
        let age = token.isEmpty ? 0 : 30 * 86400
        return ["Set-Cookie": "\(cookieName)=\(token); Path=/; Max-Age=\(age); SameSite=Lax"]
    }

    private func handleAPI(_ req: Request, _ conn: NWConnection) {
        let uid = currentUID(req)
        let path = req.path
        let body = jsonBody(req)

        switch path {

        case "/api/me":
            if let uid = uid, let u = db.user(uid) {
                sendJSON(["ok": true, "user": u], conn)
            } else {
                sendJSON(["ok": true, "user": NSNull()], conn)
            }

        case "/api/register":
            let name = ((body["name"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
            let pass = (body["pass"] as? String) ?? ""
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
            var payload: [String: Any] = ["ok": true]
            if let u = db.user(r.0 ?? 0) { payload["user"] = u }
            sendJSON(payload, conn, extra: cookieHeader(token))

        case "/api/login":
            let name = ((body["name"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
            let pass = (body["pass"] as? String) ?? ""
            let r = db.login(name: name, pass: pass)
            if let msg = r.1 {
                sendJSON(["ok": false, "msg": msg], conn); return
            }
            let token = db.newSession(uid: r.0 ?? 0)
            var payload: [String: Any] = ["ok": true]
            if let u = db.user(r.0 ?? 0) { payload["user"] = u }
            sendJSON(payload, conn, extra: cookieHeader(token))

        case "/api/logout":
            db.deleteSession(currentToken(req))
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
        let noStore = path.hasSuffix(".html") || path == "/"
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
