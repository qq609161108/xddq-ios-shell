import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?
    private var server: LocalWebServer?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.backgroundColor = .black

        let webRoot = Bundle.main.bundleURL.appendingPathComponent("web")
        let server = LocalWebServer(root: webRoot)
        do {
            let port = try server.start()
            self.server = server
            NSLog("[XDDQ] serving http://%@:%d", server.host, port)
            let baseURL = URL(string: "http://\(server.host):\(port)")!
            let gameVC = GameViewController(baseURL: baseURL)
            window.rootViewController = gameVC
            LocalWebServer.probeOutbound(host: server.backendHost, port: 8001) { result in
                gameVC.setProbeResult(result)
            }
        } catch {
            let label = UILabel(frame: window.bounds)
            label.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            label.textAlignment = .center
            label.textColor = .white
            label.numberOfLines = 0
            label.text = "资源服务启动失败\n\(error.localizedDescription)"
            let vc = UIViewController()
            vc.view.backgroundColor = .black
            vc.view.addSubview(label)
            window.rootViewController = vc
        }

        window.makeKeyAndVisible()
        self.window = window
        return true
    }

    func applicationWillTerminate(_ application: UIApplication) {
        server?.stop()
    }
}