import AVFoundation
import SwiftUI
import WebKit

/// LTTV / League Pass / Blitz on iPhone: LTTV's own UI, full screen, with the app as its helper (AppScheme).
@main
struct LTTVApp: App {
    init() {
        // Sound plays with the silent switch on, keeps going with the screen locked, and Picture in Picture works.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
    }

    var body: some Scene {
        WindowGroup {
            WebScreen()
                .ignoresSafeArea()
                .background(Color.black)
                .preferredColorScheme(.dark)
        }
    }
}

struct WebScreen: UIViewRepresentable {
    static var mode: String { (Bundle.main.object(forInfoDictionaryKey: "LTTVAppMode") as? String) ?? "lttv" }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.setURLSchemeHandler(context.coordinator.scheme, forURLScheme: AppScheme.scheme)
        cfg.allowsInlineMediaPlayback = true
        cfg.allowsPictureInPictureMediaPlayback = true
        cfg.allowsAirPlayForMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        cfg.websiteDataStore = .default()
        cfg.preferences.javaScriptCanOpenWindowsAutomatically = false
        let web = WKWebView(frame: .zero, configuration: cfg)
        web.isOpaque = false
        web.backgroundColor = .black
        web.scrollView.backgroundColor = .black
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.scrollView.bounces = false
        web.allowsBackForwardNavigationGestures = false
        web.uiDelegate = context.coordinator
        web.navigationDelegate = context.coordinator
        if #available(iOS 16.4, *) { web.isInspectable = true }
        web.load(URLRequest(url: URL(string: "\(AppScheme.scheme)://app/index.html?app=\(Self.mode)&platform=ios")!))
        return web
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKUIDelegate, WKNavigationDelegate {
        let scheme = AppScheme()

        // Links that leave the app (an account page, a store) open in Safari.
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if let u = action.request.url, let s = u.scheme?.lowercased(), s != AppScheme.scheme, s != "about", s != "blob", s != "data" {
                UIApplication.shared.open(u)
                return decisionHandler(.cancel)
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if let u = action.request.url { UIApplication.shared.open(u) }
            return nil
        }

        // alert / confirm / prompt from the page.
        func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
            present(webView, UIAlertController(title: nil, message: message, preferredStyle: .alert), actions: [("OK", { completionHandler() })])
        }

        func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
            present(webView, UIAlertController(title: nil, message: message, preferredStyle: .alert), actions: [("Cancel", { completionHandler(false) }), ("OK", { completionHandler(true) })])
        }

        func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
            let a = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
            a.addTextField { $0.text = defaultText }
            present(webView, a, actions: [("Cancel", { completionHandler(nil) }), ("OK", { completionHandler(a.textFields?.first?.text) })])
        }

        // The page's process was ended by iOS (memory): load it again instead of a blank screen.
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { webView.reload() }

        private func present(_ web: WKWebView, _ a: UIAlertController, actions: [(String, () -> Void)]) {
            for (title, run) in actions {
                a.addAction(UIAlertAction(title: title, style: title == "Cancel" ? .cancel : .default) { _ in run() })
            }
            var top = web.window?.rootViewController
            while let p = top?.presentedViewController { top = p }
            top?.present(a, animated: true)
        }
    }
}
