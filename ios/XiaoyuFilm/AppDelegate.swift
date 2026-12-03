import UIKit

@main
class AppDelegate: UIResponder, UIApplicationDelegate {

    var window: UIWindow?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {

        installExceptionLogger()
        AppDelegate.appendLog("[launch] iOS \(UIDevice.current.systemVersion), \(UIDevice.current.model)")

        window = UIWindow(frame: UIScreen.main.bounds)
        window?.rootViewController = ViewController()
        window?.makeKeyAndVisible()
        return true
    }

    /// 把未捕获的 Objective-C 异常写进 Documents/crash.log，方便取出来定位
    private func installExceptionLogger() {
        NSSetUncaughtExceptionHandler { (exception: NSException) in
            let text = "EXCEPTION \(exception.name.rawValue): \(exception.reason ?? "")\n"
                + exception.callStackSymbols.joined(separator: "\n")
            AppDelegate.appendLog(text)
        }
    }

    static func appendLog(_ line: String) {
        guard let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        else { return }
        let f = dir.appendingPathComponent("crash.log")
        guard let data = (line + "\n").data(using: .utf8) else { return }
        if let h = try? FileHandle(forWritingTo: f) {
            h.seekToEndOfFile()
            h.write(data)
            h.closeFile()
        } else {
            try? data.write(to: f)
        }
    }
}
