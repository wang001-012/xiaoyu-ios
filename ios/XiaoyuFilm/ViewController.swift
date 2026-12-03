import UIKit
import WebKit
import AVFoundation

/// 一个「壳」：把打包进 App 的离线单文件页面塞进 WKWebView。
/// 页面里 JS 探测到局域网服务在线时，会自动更新影片快照（走 /api/offline-bundle）。
class ViewController: UIViewController, WKUIDelegate, WKNavigationDelegate {

    private var webView: WKWebView!

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0.043, green: 0.043, blue: 0.055, alpha: 1)

        let conf = WKWebViewConfiguration()
        conf.allowsInlineMediaPlayback = true
        if #available(iOS 10.0, *) {
            conf.mediaTypesRequiringUserActionForPlayback = []
        }

        // 页面是 file:// 加载的，要让它能 fetch 局域网 http 服务来更新数据，
        // 必须打开这两个开关（WKWebView 默认禁止 file:// 跨源请求）。
        let prefs = conf.preferences
        prefs.setValue(true, forKey: "allowFileAccessFromFileURLs")
        prefs.setValue(true, forKey: "allowUniversalAccessFromFileURLs")
        prefs.javaScriptCanOpenWindowsAutomatically = true

        // 把用户上次填的服务地址注入进去（页面读 localStorage.fp_off_addr）
        if let addr = UserDefaults.standard.string(forKey: "ServerAddr"), !addr.isEmpty {
            let js = "try{localStorage.setItem('fp_off_addr','\(addr)')}catch(e){}"
            conf.userContentController.addUserScript(
                WKUserScript(source: js, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }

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

        loadLocalPage()
        // 播放视频时别自动锁屏
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
    }

    private func loadLocalPage() {
        guard let url = Bundle.main.url(forResource: "offline", withExtension: "html") else {
            let alert = UIAlertController(title: "缺少页面文件",
                                          message: "App 内没有打包 offline.html，请重新构建。",
                                          preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "好", style: .default))
            present(alert, animated: true)
            return
        }
        webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
    }

    // MARK: - WKUIDelegate（页面用 prompt/alert 时需要原生实现，否则无反应）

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

    /// 页面里的「设置地址」用的是 window.prompt，这里接成原生输入框
    func webView(_ webView: WKWebView,
                 runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (String?) -> Void) {
        let a = UIAlertController(title: "服务地址", message: prompt, preferredStyle: .alert)
        a.addTextField { tf in
            tf.text = defaultText
            tf.placeholder = "http://192.168.1.5:5050"
            tf.keyboardType = .URL
            tf.autocapitalizationType = .none
            tf.autocorrectionType = .no
        }
        a.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(nil) })
        a.addAction(UIAlertAction(title: "使用", style: .default) { _ in
            let v = a.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !v.isEmpty {
                UserDefaults.standard.set(v, forKey: "ServerAddr")
                let js = "try{localStorage.setItem('fp_off_addr','\(v)')}catch(e){}"
                webView.evaluateJavaScript(js, completionHandler: nil)
            }
            completionHandler(v)
        })
        present(a, animated: true)
    }

    // MARK: - 状态栏

    override var preferredStatusBarStyle: UIStatusBarStyle { return .lightContent }
}
