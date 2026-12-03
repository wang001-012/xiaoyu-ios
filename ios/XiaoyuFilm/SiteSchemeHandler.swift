import Foundation
import WebKit

/// 用自定义 scheme 在 App 内提供两件事：
///   1. 站点静态文件（打包在 App 的 site/ 目录里，不是数据快照）
///   2. /proxy?url=  ——  用 URLSession 替页面去请求资源站，绕开 CORS
///
/// 这样页面里所有相对路径请求（/api/*、/proxy、/__alive、ui.js …）都会被这里接住，
/// 页面代码和 android / 网页版完全一致，运行时自己连源站，不需要任何外部服务。
final class SiteSchemeHandler: NSObject, WKURLSchemeHandler {

    static let scheme = "fpsite"
    static let host = "local"

    private let lock = NSLock()
    private var stopped = Set<ObjectIdentifier>()

    private lazy var session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 25
        c.timeoutIntervalForResource = 45
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.httpMaximumConnectionsPerHost = 8
        return URLSession(configuration: c)
    }()

    private let ua = "Mozilla/5.0 (iPhone; CPU iPhone OS 12_0 like Mac OS X) "
        + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/12.0 Mobile/15E148 Safari/604.1"

    // MARK: - WKURLSchemeHandler

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url else { return }
        let path = url.path.isEmpty ? "/" : url.path

        if path == "/__alive" {
            sendJSON(["ok": true, "proxy": true, "dlna": false, "user": NSNull()], for: task)
            return
        }
        if path == "/proxy" {
            handleProxy(url, task)
            return
        }
        if path == "/hls" {
            // 原生播放器能直接吃 m3u8，这里只做一次跳转，避免经过 App 转发分片
            if let target = queryValue(url, "url"), let t = URL(string: target) {
                redirect(to: t, task: task)
            } else {
                sendJSON(["ok": false, "error": "missing url"], for: task)
            }
            return
        }
        if path.hasPrefix("/api/") {
            handleAPI(path, task)
            return
        }
        serveStatic(path, task)
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {
        lock.lock(); stopped.insert(ObjectIdentifier(task)); lock.unlock()
    }

    // MARK: - 静态文件

    private var siteRoot: String? {
        Bundle.main.path(forResource: "site", ofType: nil)
    }

    private func serveStatic(_ path: String, _ task: WKURLSchemeTask) {
        guard let root = siteRoot else {
            sendText("App 内缺少 site 目录", for: task, code: 500)
            return
        }
        var rel = path
        if rel == "/" || rel.isEmpty { rel = "/index/tuijian.html" }
        // 去掉查询串带来的奇怪字符
        if let q = rel.firstIndex(of: "?") { rel = String(rel[rel.startIndex..<q]) }

        var full = root + rel
        if !FileManager.default.fileExists(atPath: full) {
            // 历史/我的/登录这些页面 iOS 版没有，统一回推荐页，避免白屏
            if rel.hasSuffix(".html") {
                full = root + "/index/tuijian.html"
            } else {
                sendText("404", for: task, code: 404)
                return
            }
        }
        guard let data = FileManager.default.contents(atPath: full) else {
            sendText("404", for: task, code: 404)
            return
        }
        send(data: data, mime: mimeType(for: full), for: task)
    }

    private func mimeType(for path: String) -> String {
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

    private func handleProxy(_ url: URL, _ task: WKURLSchemeTask) {
        guard let target = queryValue(url, "url"), let t = URL(string: target) else {
            sendJSON(["ok": false, "error": "missing url"], for: task)
            return
        }
        request(t, task, allowDowngrade: true)
    }

    private func request(_ url: URL, _ task: WKURLSchemeTask, allowDowngrade: Bool) {
        var req = URLRequest(url: url)
        req.timeoutInterval = 25
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("https://\(url.host ?? "")/", forHTTPHeaderField: "Referer")
        req.setValue("application/json,text/plain,*/*", forHTTPHeaderField: "Accept")

        session.dataTask(with: req) { [weak self] data, resp, err in
            guard let self = self else { return }
            if self.isStopped(task) { return }

            if let err = err, allowDowngrade, url.scheme == "https",
               var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                // iOS 上偶发 SSL 失败，降级 http 再试一次
                comps.scheme = "http"
                if let httpURL = comps.url {
                    _ = err
                    self.request(httpURL, task, allowDowngrade: false)
                    return
                }
            }
            if let err = err {
                self.sendJSON(["ok": false, "error": err.localizedDescription], for: task)
                return
            }
            guard let data = data else {
                self.sendJSON(["ok": false, "error": "empty"], for: task)
                return
            }
            // iOS 12 没有 value(forHTTPHeaderField:)，只能走 allHeaderFields
            var mime = "application/json; charset=utf-8"
            if let h = (resp as? HTTPURLResponse)?.allHeaderFields as? [String: Any],
               let ct = h["Content-Type"] as? String, !ct.isEmpty {
                mime = ct
            }
            self.send(data: data, mime: mime, for: task)
        }.resume()
    }

    // MARK: - 本地接口（最小实现，够页面跑起来）

    private func handleAPI(_ path: String, _ task: WKURLSchemeTask) {
        switch path {
        case "/api/me":
            sendJSON(["ok": true, "user": NSNull()], for: task)
        case "/api/progress":
            if task.request.httpMethod == "POST" {
                sendJSON(["ok": true], for: task)
            } else {
                sendJSON(["ok": true, "p": NSNull()], for: task)
            }
        case "/api/favs":
            sendJSON(["ok": true, "favs": []], for: task)
        case "/api/history":
            sendJSON(["ok": true, "days": []], for: task)
        case "/api/can-qita":
            sendJSON(["ok": true, "allow": false], for: task)
        case "/api/login":
            sendJSON(["ok": false, "msg": "iOS 壳不需要登录"], for: task)
        case "/api/cats":
            sendJSON(["ok": true, "cats": []], for: task)
        default:
            sendJSON(["ok": true], for: task)
        }
    }

    // MARK: - 响应工具

    private func isStopped(_ task: WKURLSchemeTask) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return stopped.contains(ObjectIdentifier(task))
    }

    private func finish(_ task: WKURLSchemeTask) {
        lock.lock(); stopped.remove(ObjectIdentifier(task)); lock.unlock()
    }

    private func sendJSON(_ obj: [String: Any], for task: WKURLSchemeTask) {
        guard !isStopped(task) else { return }
        let data = (try? JSONSerialization.data(withJSONObject: obj, options: [])) ?? Data()
        send(data: data, mime: "application/json; charset=utf-8", for: task)
    }

    private func sendText(_ text: String, for task: WKURLSchemeTask, code: Int = 200) {
        guard !isStopped(task) else { return }
        send(data: text.data(using: .utf8) ?? Data(), mime: "text/plain; charset=utf-8",
             for: task, code: code)
    }

    private func send(data: Data, mime: String, for task: WKURLSchemeTask, code: Int = 200) {
        guard !isStopped(task), let url = task.request.url else { return }
        let headers = [
            "Content-Type": mime,
            "Content-Length": String(data.count),
            "Access-Control-Allow-Origin": "*",
            "Cache-Control": mime.hasPrefix("text/html") ? "no-store" : "public, max-age=2592000",
        ]
        let resp = HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1",
                                   headerFields: headers)!
        task.didReceive(resp)
        task.didReceive(data)
        task.didFinish()
        finish(task)
    }

    private func redirect(to target: URL, task: WKURLSchemeTask) {
        guard !isStopped(task), let url = task.request.url else { return }
        let resp = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1",
                                   headerFields: ["Location": target.absoluteString])!
        task.didReceive(resp)
        task.didFinish()
        finish(task)
    }

    private func queryValue(_ url: URL, _ name: String) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == name })?.value
    }
}
