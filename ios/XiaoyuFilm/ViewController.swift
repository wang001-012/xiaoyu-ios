import UIKit
import WebKit

/// 小宇影视 iOS 壳
///
/// 启动顺序刻意做得很保守，方便定位问题：
///   1. 先把一个原生状态文字显示出来（说明 App 进程活着、UI 起得来）
///   2. 后台启动本地 HTTP 服务（127.0.0.1，端口随机）
///   3. 服务就绪后再创建 WKWebView 并加载页面
///   4. 任何一步失败都把原因写在屏幕上，同时写进 Documents/crash.log
class ViewController: UIViewController, WKUIDelegate, WKNavigationDelegate {

    private var webView: WKWebView?
    private let server = LocalHTTPServer()
    private let statusLabel = UILabel()
    private var started = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0.043, green: 0.043, blue: 0.055, alpha: 1)

        statusLabel.frame = view.bounds
        statusLabel.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        statusLabel.numberOfLines = 0
        statusLabel.textAlignment = .center
        statusLabel.textColor = UIColor(white: 0.92, alpha: 1)
        statusLabel.font = UIFont.systemFont(ofSize: 15)
        statusLabel.text = "启动中…"
        view.addSubview(statusLabel)

        // 先让首帧画出来，再干活：万一后面崩，至少能看到这段文字
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.boot()
        }
    }

    private func boot() {
        guard !started else { return }
        started = true
        setStatus("正在启动本地服务…")

        server.start { [weak self] ok in
            guard let self = self else { return }
            if ok {
                self.log("server ready on port \(self.server.port)")
                self.setStatus("本地服务已就绪（:\(self.server.port)），加载页面…")
                self.loadHome()
            } else {
                let msg = self.server.lastError.isEmpty ? "未知原因" : self.server.lastError
                self.log("server failed: \(msg)")
                self.setStatus("本地服务启动失败：\n\(msg)\n\n请把这段文字截图发给开发者。")
            }
        }
    }

    private func loadHome() {
        let port = server.port
        guard port != 0, let url = URL(string: "http://127.0.0.1:\(port)/index/tuijian.html") else {
            setStatus("端口异常：\(port)")
            return
        }

        let conf = WKWebViewConfiguration()
        conf.allowsInlineMediaPlayback = true
        if #available(iOS 10.0, *) {
            conf.mediaTypesRequiringUserActionForPlayback = []
        }
        conf.preferences.javaScriptCanOpenWindowsAutomatically = true

        let wv = WKWebView(frame: view.bounds, configuration: conf)
        wv.uiDelegate = self
        wv.navigationDelegate = self
        wv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        wv.isOpaque = false
        wv.backgroundColor = view.backgroundColor
        wv.scrollView.backgroundColor = view.backgroundColor
        if #available(iOS 11.0, *) {
            wv.scrollView.contentInsetAdjustmentBehavior = .never
        }
        view.addSubview(wv)
        webView = wv

        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        wv.load(req)
        log("load \(url.absoluteString)")
    }

    // MARK: - 状态与日志

    private func setStatus(_ text: String) {
        DispatchQueue.main.async {
            self.statusLabel.text = text
            self.statusLabel.isHidden = false
        }
    }

    private func log(_ line: String) {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        let full = "[\(df.string(from: Date()))] \(line)\n"
        guard let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        else { return }
        let f = dir.appendingPathComponent("crash.log")
        if let h = try? FileHandle(forWritingTo: f) {
            h.seekToEndOfFile()
            h.write(full.data(using: .utf8) ?? Data())
            h.closeFile()
        } else {
            try? full.write(to: f, atomically: true, encoding: .utf8)
        }
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        statusLabel.isHidden = true
        log("page loaded")
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        setStatus("页面加载失败：\(error.localizedDescription)")
        log("nav fail: \(error.localizedDescription)")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        setStatus("页面加载失败：\(error.localizedDescription)")
        log("provisional fail: \(error.localizedDescription)")
    }

    // MARK: - WKUIDelegate

    func webView(_ webView: WKWebView,
                 runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping () -> Void) {
        let a = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "好", style: .default) { _ in completionHandler() })
        present(a, animated: true)
    }

    func webView(_ webView: WKWebView,
                 runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (Bool) -> Void) {
        let a = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(false) })
        a.addAction(UIAlertAction(title: "确定", style: .default) { _ in completionHandler(true) })
        present(a, animated: true)
    }

    func webView(_ webView: WKWebView,
                 runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (String?) -> Void) {
        let a = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
        a.addTextField { tf in tf.text = defaultText }
        a.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(nil) })
        a.addAction(UIAlertAction(title: "确定", style: .default) { _ in
            completionHandler(a.textFields?.first?.text)
        })
        present(a, animated: true)
    }

    override var preferredStatusBarStyle: UIStatusBarStyle { return .lightContent }
}
