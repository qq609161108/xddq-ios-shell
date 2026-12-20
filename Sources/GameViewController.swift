import UIKit
import WebKit

final class GameViewController: UIViewController, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    private var webView: WKWebView?
    private let baseURL: URL
    private var lastDiagAlertTime: TimeInterval = 0
    private var probeResult: String?

    init(baseURL: URL) {
        self.baseURL = baseURL
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        config.defaultWebpagePreferences.preferredContentMode = .mobile
        config.userContentController.add(self, name: "diag")
        config.userContentController.addUserScript(Self.diagnosticsScript())

        let webView = WKWebView(frame: view.bounds, configuration: config)
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.isOpaque = false
        webView.backgroundColor = .black
        webView.scrollView.backgroundColor = .black
        webView.scrollView.bounces = false
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.showsVerticalScrollIndicator = false
        webView.scrollView.showsHorizontalScrollIndicator = false
        if #available(iOS 16.4, *) { webView.isInspectable = true }
        view.addSubview(webView)
        self.webView = webView

        let url = baseURL.appendingPathComponent("index.html")
        webView.load(URLRequest(url: url))
    }

    // Surfaces JS/XHR failures as on-screen alerts; silent when the game is healthy.
    private static func diagnosticsScript() -> WKUserScript {
        let js = """
        (function(){
          function send(m){try{window.webkit.messageHandlers.diag.postMessage(String(location.origin+' | '+m).slice(0,600))}catch(e){}}
          window.addEventListener('error',function(e){
            if(e&&e.target&&(e.target.src||e.target.href))return;
            send('JS错误: '+(e.message||'?')+' @'+((e.filename||'').split('/').pop())+':'+(e.lineno||0));
          },true);
          window.addEventListener('unhandledrejection',function(e){
            var r=e.reason;send('Promise错误: '+((r&&(r.message||r))||'?'));
          });
          var o=XMLHttpRequest.prototype.open;
          XMLHttpRequest.prototype.open=function(m,u){this.__dU=u;this.__dM=m;return o.apply(this,arguments)};
          var s=XMLHttpRequest.prototype.send;
          XMLHttpRequest.prototype.send=function(){
            var x=this;
            this.addEventListener('error',function(){send('XHR失败: '+x.__dM+' '+x.__dU+' status='+(x.status||0)+' readyState='+x.readyState)});
            this.addEventListener('timeout',function(){send('XHR超时: '+x.__dM+' '+x.__dU)});
            return s.apply(this,arguments);
          };
        })();
        """
        return WKUserScript(source: js, injectionTime: .atDocumentStart, forMainFrameOnly: false)
    }

    func setProbeResult(_ result: String) {
        probeResult = result
        guard result != "OK" else { return }
        NSLog("[XDDQ-PROBE] %@", result)
        let alert = UIAlertController(
            title: "网络检查",
            message: "原生直连 1.15.228.167:8001 → \(result)\n\n若失败：请关闭手机上的VPN/代理软件，并确认已连接Wi-Fi或流量。",
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "知道了", style: .cancel))
        present(alert, animated: true)
    }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard message.name == "diag", let body = message.body as? String, !body.isEmpty else { return }
        NSLog("[XDDQ-DIAG] %@", body)
        let now = Date().timeIntervalSince1970
        guard now - lastDiagAlertTime > 2.5 else { return }
        lastDiagAlertTime = now
        let probeLine = probeResult.map { "原生直连: \($0)\n" } ?? ""
        let alert = UIAlertController(title: "网络诊断",
                                      message: probeLine + String(body.prefix(600)),
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "复制信息", style: .default) { _ in
            UIPasteboard.general.string = (probeLine + body)
        })
        alert.addAction(UIAlertAction(title: "关闭", style: .cancel))
        present(alert, animated: true)
    }

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .all }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .portrait }
    override var shouldAutorotate: Bool { false }

    func webView(_ webView: WKWebView,
                 createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url, url.scheme == "http" || url.scheme == "https" {
            UIApplication.shared.open(url)
        }
        return nil
    }

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(.allow)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        webView.reload()
    }

    private var retryCount = 0

    private func retryLoad(_ webView: WKWebView) {
        retryCount += 1
        guard retryCount <= 8 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self, weak webView] in
            guard let self = self, let webView = webView else { return }
            webView.load(URLRequest(url: self.baseURL.appendingPathComponent("index.html")))
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        retryCount = 0
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        NSLog("[XDDQ] provisional navigation failed: %@", String(describing: error))
        retryLoad(webView)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        NSLog("[XDDQ] navigation failed: %@", String(describing: error))
        retryLoad(webView)
    }
}
