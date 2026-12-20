import SwiftUI
import WebKit

/// 「PC受信」の保存値（PCのアドレスとポート）。
///
/// PIN はアプリに保存しない（ページのログイン画面で入れる。
/// ログインの合図はページ側が覚えている）。
final class PCReceiverSettings: ObservableObject {
    @Published var host: String {
        didSet { UserDefaults.standard.set(host, forKey: "pcReceiver.host") }
    }
    @Published var port: String {
        didSet { UserDefaults.standard.set(port, forKey: "pcReceiver.port") }
    }

    init() {
        host = UserDefaults.standard.string(forKey: "pcReceiver.host") ?? ""
        port = UserDefaults.standard.string(forKey: "pcReceiver.port") ?? "8080"
    }

    /// "http://ホスト:ポート/"。ホストに http:// が付いていても受け付ける。
    var baseURL: URL? {
        var h = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if h.isEmpty { return nil }
        if h.hasPrefix("http://") { h.removeFirst("http://".count) }
        if h.hasPrefix("https://") { h.removeFirst("https://".count) }
        while h.hasSuffix("/") { h.removeLast() }
        if h.contains(":") && !h.contains("]") {
            // ポートまで書いてあればそのまま使う
            return URL(string: "http://\(h)/")
        }
        let p = port.trimmingCharacters(in: .whitespacesAndNewlines)
        return URL(string: "http://\(h):\(p.isEmpty ? "8080" : p)/")
    }
}

/// 「PC受信」の画面。
///
/// 操作は PC の統合受信アプリのスマホ用ページをそのまま表示して
/// 行い、音だけはアプリ側（PCAudioStream → LivePlayback）で鳴らす。
/// ページの「スマホで聞く」を押すと、ページがアプリへ知らせてくる。
struct PCReceiverView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var settings = PCReceiverSettings()
    @StateObject private var model = PCReceiverModel()
    @State private var editing = false
    @State private var reloadToken = 0

    var body: some View {
        NavigationStack {
            Group {
                if let url = settings.baseURL, !editing {
                    PCWebView(url: url, model: model, reloadToken: reloadToken)
                        .ignoresSafeArea(edges: .bottom)
                } else {
                    settingsForm
                }
            }
            .navigationTitle("PC受信")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("閉じる") {
                        model.stopAudio()
                        dismiss()
                    }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if settings.baseURL != nil && !editing {
                        Button {
                            reloadToken += 1
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        Button("接続先") { editing = true }
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private var settingsForm: some View {
        Form {
            Section {
                TextField("PCのアドレス（例 100.101.102.103）", text: $settings.host)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("ポート", text: $settings.port)
                    .keyboardType(.numberPad)
            } header: {
                Text("接続先")
            } footer: {
                Text("PCの統合受信アプリの「スマホ操作」に出ているアドレスを入れます。テザリングならそのアドレス、外からなら Tailscale のアドレス（100.で始まる）です。PIN はつないだ後のページで入れます。")
            }
            Section {
                Button("つなぐ") { editing = false }
                    .disabled(settings.baseURL == nil)
            }
        }
    }
}

/// ページとアプリの音をつなぐ。
final class PCReceiverModel: ObservableObject {
    let playback = LivePlayback()
    private(set) lazy var stream: PCAudioStream = {
        let s = PCAudioStream(playback: playback)
        s.onEvent = { [weak self] event in self?.handle(event) }
        return s
    }()
    weak var webView: WKWebView?
    private(set) var audioRunning = false

    func startAudio(base: URL, token: String) {
        audioRunning = true
        stream.start(base: base, token: token)
    }

    func stopAudio() {
        guard audioRunning else { return }
        audioRunning = false
        stream.stop()
    }

    private func handle(_ event: PCAudioStream.Event) {
        switch event {
        case .info(let text):
            guard audioRunning else { return }
            callPage("rxNativeInfo(\(Self.jsString(text)))")
        case .needLogin:
            audioRunning = false
            callPage("rxNativeStopped(); needLogin()")
        }
    }

    func callPage(_ script: String) {
        webView?.evaluateJavaScript(script, completionHandler: nil)
    }

    static func jsString(_ s: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [s])) ?? Data("[\"\"]".utf8)
        let json = String(data: data, encoding: .utf8) ?? "[\"\"]"
        return String(json.dropFirst().dropLast())
    }

    deinit {
        stream.stop()
    }
}

/// スマホ用ページを表示する WKWebView。
struct PCWebView: UIViewRepresentable {
    let url: URL
    let model: PCReceiverModel
    let reloadToken: Int

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model, base: url)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.userContentController.add(context.coordinator, name: "rxAudio")
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        web.uiDelegate = context.coordinator      // ページの確認・名前入力（confirm／prompt）を出す
        web.isOpaque = false
        web.backgroundColor = .black
        web.scrollView.backgroundColor = .black
        model.webView = web
        context.coordinator.lastReload = reloadToken
        web.load(URLRequest(url: url))
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {
        context.coordinator.base = url
        if context.coordinator.lastReload != reloadToken {
            context.coordinator.lastReload = reloadToken
            model.stopAudio()
            web.load(URLRequest(url: url))
        }
    }

    static func dismantleUIView(_ web: WKWebView, coordinator: Coordinator) {
        web.configuration.userContentController.removeScriptMessageHandler(forName: "rxAudio")
        coordinator.model.stopAudio()
    }

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
        let model: PCReceiverModel
        var base: URL
        var lastReload = 0

        init(model: PCReceiverModel, base: URL) {
            self.model = model
            self.base = base
        }

        func userContentController(_ controller: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any],
                  let op = body["op"] as? String else { return }
            switch op {
            case "start":
                let token = body["token"] as? String ?? ""
                model.startAudio(base: base, token: token)
            case "stop":
                model.stopAudio()
            default:
                break
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            showError(webView, error)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                     withError error: Error) {
            showError(webView, error)
        }

        // MARK: - ページの alert／confirm／prompt

        private func presenter() -> UIViewController? {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            var top = scenes.flatMap { $0.windows }.first { $0.isKeyWindow }?.rootViewController
            while let next = top?.presentedViewController { top = next }
            return top
        }

        func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
            guard let vc = presenter() else { completionHandler(); return }
            let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler() })
            vc.present(alert, animated: true)
        }

        func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
            guard let vc = presenter() else { completionHandler(false); return }
            let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "キャンセル", style: .cancel) { _ in completionHandler(false) })
            alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler(true) })
            vc.present(alert, animated: true)
        }

        func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                     defaultText: String?, initiatedByFrame frame: WKFrameInfo,
                     completionHandler: @escaping (String?) -> Void) {
            guard let vc = presenter() else { completionHandler(nil); return }
            let alert = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
            alert.addTextField { $0.text = defaultText }
            alert.addAction(UIAlertAction(title: "キャンセル", style: .cancel) { _ in completionHandler(nil) })
            alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in
                completionHandler(alert.textFields?.first?.text ?? "")
            })
            vc.present(alert, animated: true)
        }

        private func showError(_ webView: WKWebView, _ error: Error) {
            let text = error.localizedDescription
                .replacingOccurrences(of: "<", with: "&lt;")
            let html = """
            <html><head><meta name="viewport" content="width=device-width,initial-scale=1"></head>
            <body style="background:#111;color:#ddd;font-family:-apple-system;padding:24px">
            <h3>PCにつながりません</h3>
            <p>\(base.absoluteString)</p>
            <p>\(text)</p>
            <p>PCで統合受信アプリが起動していて、設定の「スマホ操作」が有効か、
            iPhoneがテザリング・Tailscaleでつながっているかを確かめてから、右上の更新を押してください。</p>
            </body></html>
            """
            webView.loadHTMLString(html, baseURL: nil)
        }
    }
}
