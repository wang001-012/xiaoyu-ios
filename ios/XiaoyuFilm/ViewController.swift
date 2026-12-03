import UIKit
import WebKit
import AVFoundation

/// 小宇影视 iOS 壳
/// 和安卓版同样的运行方式：App 里起一个只监听 127.0.0.1 的极简 HTTP 服务
/// （静态文件 + /proxy 反向代理 + /hls 跳转），页面用 http 加载，
/// 运行时自己去连源站，不依赖电脑、也不依赖预先抓好的数据快照。
class ViewController: UIViewController, WKUIDelegate, WKNavigationDelegate {

    private var webView: WKWebView!
    private let server = LocalHTTPServer()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0.043, green: 0.043, blue: 0.055, alpha: 1)

        let conf = WKWebViewConfiguration()
        conf.allowsInlineMediaPlayback = true
        if #available(iOS 10.0, *) {
            conf.mediaTypesRequiringUserActionForPlayback = []
        }

        let prefs = conf.preferences
        prefs.setValue(true, forKey: "allowFileAccessFromFileURLs")
        prefs.setValue(true, forKey: "allowUniversalAccessFromFileURLs")
        prefs.javaScriptCanOpenWindowsAutomatically = true

        webView = WKWebView(frame: view.bounds, configuration: conf)
        webView.uiDelegate = self
        webView.navigationDelegate = self
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        webView.isOpaque = false
        webView.backgroundColor = view.backgroundColor
        webView.scrollView.backgroundColor = view.backgroundColor
        if #available(iOS 11.0, *) {
            webView.scrollView.contentInsetAdjustmentBehavior = .never
        }
        view.addSubview(webView)

        // 先把本地服务拉起来，再加载页面
        if !server.start() {
            showFatal("本地服务启动失败，请重装 App")
            return
        }
        loadHome()

        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)

        NotificationCenter.default.addObserver(
            self, selector: #selector(appWillEnterForeground),
            name: UIApplication.willEnterForegroundNotification, object: nil)
    }

    private func loadHome() {
        let port = server.port
        guard port != 0, let url = URL(string: "http://127.0.0.1:\(port)/index/tuijian.html") else {
            showFatal("本地服务端口异常")
            return
        }
        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        webView.load(req)
    }

    /// 从后台回来时确认服务还在（长时间挂起后 socket 可能已断）
    @objc private func appWillEnterForeground() {
        if server.port == 0 || !server.isAlive {
            server.stop()
            if server.start() {
                loadHome()
            }
        }
    }

    private func showFatal(_ msg: String) {
        DispatchQueue.main.async {
            let a = UIAlertController(title: "启动失败", message: msg, preferredStyle: .alert)
            a.addAction(UIAlertAction(title: "好", style: .default))
            self.present(a, animated: true)
        }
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
