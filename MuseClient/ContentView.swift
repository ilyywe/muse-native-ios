import SwiftUI
import WebKit

struct ContentView: View {
    @StateObject private var model = WebViewModel()
    @State private var showSplash = true
    @State private var showWeb = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack {
            Color(red: 0.98, green: 0.96, blue: 0.93).ignoresSafeArea()
            if showWeb || model.showNativeLogin || model.awaitingCode {
                VStack(spacing: 0) {
                    if showWeb && !model.awaitingCode && !model.showNativeLogin {
                        HStack {
                            Button("返回原生") { showWeb = false }
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(Color(red: 0.98, green: 0.50, blue: 0.24))
                                .frame(minHeight: 44)
                            Spacer()
                        }
                        .padding(.horizontal, 16)
                    }
                    WebView(model: model).ignoresSafeArea()
                }
            } else {
                NativeChatView(
                    onNeedLogin: {
                        UserDefaults.standard.set(false, forKey: "hasLoggedIn")
                        model.showNativeLogin = true
                    },
                    onShowWeb: { showWeb = true })
            }
            if scenePhase != .active {
                VStack(spacing: 16) {
                    Text("M")
                        .font(.system(size: 84, weight: .bold, design: .rounded))
                        .foregroundStyle(Color(red: 0.98, green: 0.50, blue: 0.24))
                    Text("Muse")
                        .font(.system(size: 17, weight: .semibold, design: .rounded))
                        .foregroundStyle(Color(red: 0.16, green: 0.12, blue: 0.10).opacity(0.55))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(red: 0.98, green: 0.96, blue: 0.93).ignoresSafeArea())
                .zIndex(3)
            }
            if model.showNativeLogin {
                NativeLoginView(model: model).zIndex(4)
            }
            if showSplash {
                VStack(spacing: 16) {
                    Text("M")
                        .font(.system(size: 84, weight: .bold, design: .rounded))
                        .foregroundStyle(Color(red: 0.98, green: 0.50, blue: 0.24))
                    Text("Muse")
                        .font(.system(size: 17, weight: .semibold, design: .rounded))
                        .foregroundStyle(Color(red: 0.16, green: 0.12, blue: 0.10).opacity(0.55))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(red: 0.98, green: 0.96, blue: 0.93).ignoresSafeArea())
                .transition(.opacity)
                .zIndex(2)
            }
            if model.isLoading && model.progress < 0.9 {
                VStack {
                    ProgressView(value: model.progress)
                        .progressViewStyle(.linear)
                        .tint(.teal)
                    Spacer()
                }
            }
            if let error = model.loadError {
                VStack(spacing: 14) {
                    Image(systemName: "wifi.exclamationmark")
                        .font(.system(size: 40, weight: .semibold))
                        .foregroundStyle(.teal)
                    Text("加载失败")
                        .font(.headline)
                        .foregroundStyle(Color(red: 0.16, green: 0.12, blue: 0.10))
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(Color(red: 0.16, green: 0.12, blue: 0.10).opacity(0.6))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                    Button("重新加载") { model.reload() }
                        .buttonStyle(.borderedProminent)
                        .tint(.teal)
                }
                .padding(24)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                .padding(.horizontal, 28)
            }
        }
        .onChange(of: model.progress) { p in
            if p > 0.55 {
                withAnimation(.easeOut(duration: 0.3)) { showSplash = false }
            }
        }
        .onChange(of: model.isLoading) { loading in
            if !loading {
                withAnimation(.easeOut(duration: 0.3)) { showSplash = false }
            }
        }
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                withAnimation(.easeOut(duration: 0.3)) { showSplash = false }
            }
        }
    }
}

final class WebViewModel: NSObject, ObservableObject {
    @Published var progress: Double = 0
    @Published var isLoading: Bool = true
    @Published var loadError: String?
    @Published var canGoBackState = false
    @Published var canGoForwardState = false
    @Published var loggingIn = false
    @Published var awaitingCode = false
    @Published var loginHint: String?
    @Published var showNativeLogin = !UserDefaults.standard.bool(forKey: "hasLoggedIn")
    var pendingEmail: String?
    var pendingPassword: String?

    let webView: WKWebView

    override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let polish = WKUserScript(
            source: """
            var s=document.createElement('style');
            s.textContent='*{-webkit-tap-highlight-color:transparent}html{background:#faf5ee}::-webkit-scrollbar{display:none}';
            document.documentElement.appendChild(s);
            var m=document.querySelector('meta[name=viewport]');
            if(!m){m=document.createElement('meta');m.name='viewport';document.head.appendChild(m);}
            m.content='width=device-width, initial-scale=1, viewport-fit=cover';
            """,
            injectionTime: .atDocumentEnd, forMainFrameOnly: true)
        config.userContentController.addUserScript(polish)
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        webView = WKWebView(frame: .zero, configuration: config)
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsLinkPreview = false
        webView.scrollView.keyboardDismissMode = .interactive
        webView.scrollView.showsVerticalScrollIndicator = false
        webView.scrollView.showsHorizontalScrollIndicator = false
        webView.isOpaque = false
        webView.backgroundColor = UIColor(red: 0.98, green: 0.96, blue: 0.93, alpha: 1)
        webView.scrollView.backgroundColor = webView.backgroundColor
        webView.scrollView.contentInsetAdjustmentBehavior = .automatic
        webView.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 16_3 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.3 Mobile/15E148 Safari/604.1"
        webView.addObserver(self, forKeyPath: #keyPath(WKWebView.estimatedProgress), options: .new, context: nil)
        let refresh = UIRefreshControl()
        refresh.addTarget(self, action: #selector(reload), for: .valueChanged)
        webView.scrollView.refreshControl = refresh
        loadHome()
    }

    func loadHome() {
        loadError = nil
        let saved = UserDefaults.standard.string(forKey: "lastURL")
        let target = saved.flatMap(URL.init(string:)) ?? URL(string: "https://muse.ai")!
        webView.load(URLRequest(url: target, cachePolicy: .returnCacheDataElseLoad))
    }

    @objc func reload() {
        loadError = nil
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        webView.scrollView.refreshControl?.endRefreshing()
        if webView.url == nil {
            loadHome()
        } else {
            webView.reload()
        }
    }

    override func observeValue(forKeyPath keyPath: String?, of object: Any?,
                               change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
        if keyPath == #keyPath(WKWebView.estimatedProgress) {
            DispatchQueue.main.async { self.progress = self.webView.estimatedProgress }
        }
    }
}

extension WebViewModel: WKNavigationDelegate, WKUIDelegate {
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        isLoading = true
        loadError = nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoading = false
        webView.scrollView.refreshControl?.endRefreshing()
        tryFillLogin()
        if let url = webView.url, url.host?.contains("muse.ai") == true,
           !url.absoluteString.contains("login") && !url.absoluteString.contains("auth") {
            if !showNativeLogin || pendingEmail != nil {
                UserDefaults.standard.set(true, forKey: "hasLoggedIn")
                pendingEmail = nil; pendingPassword = nil
                loggingIn = false; showNativeLogin = false; awaitingCode = false
            }
        }
        canGoBackState = webView.canGoBack
        canGoForwardState = webView.canGoForward
        if let url = webView.url, url.host?.contains("muse.ai") == true {
            UserDefaults.standard.set(url.absoluteString, forKey: "lastURL")
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        isLoading = false
        webView.scrollView.refreshControl?.endRefreshing()
        if (error as NSError).code != NSURLErrorCancelled {
            loadError = error.localizedDescription
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        isLoading = false
        webView.scrollView.refreshControl?.endRefreshing()
        if (error as NSError).code != NSURLErrorCancelled {
            loadError = error.localizedDescription
        }
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.targetFrame == nil, let url = navigationAction.request.url {
            webView.load(URLRequest(url: url))
        }
        return nil
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if let url = navigationAction.request.url,
           let scheme = url.scheme?.lowercased(),
           !["http", "https", "about", "data", "blob"].contains(scheme) {
            UIApplication.shared.open(url)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }
}

struct WebView: UIViewRepresentable {
    let model: WebViewModel
    func makeUIView(context: Context) -> WKWebView { model.webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

extension WebViewModel {
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        presentAlert(title: nil, message: message, actions: [("好", .default, completionHandler)])
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        presentAlert(title: nil, message: message, actions: [
            ("取消", .cancel, { completionHandler(false) }),
            ("确定", .default, { completionHandler(true) })
        ])
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (String?) -> Void) {
        let alert = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
        alert.addTextField { $0.text = defaultText }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(nil) })
        alert.addAction(UIAlertAction(title: "确定", style: .default) { _ in
            completionHandler(alert.textFields?.first?.text)
        })
        topViewController()?.present(alert, animated: true)
    }

    @available(iOS 15.0, *)
    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        decisionHandler(.grant)
    }

    private func presentAlert(title: String?, message: String,
                              actions: [(String, UIAlertAction.Style, () -> Void)]) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        for (label, style, handler) in actions {
            alert.addAction(UIAlertAction(title: label, style: style) { _ in handler() })
        }
        topViewController()?.present(alert, animated: true)
    }

    private func topViewController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene
        var vc = scene?.windows.first(where: { $0.isKeyWindow })?.rootViewController
        while let presented = vc?.presentedViewController { vc = presented }
        return vc
    }
}

extension WebViewModel: WKDownloadDelegate {
    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction,
                 didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse,
                 didBecome download: WKDownload) {
        download.delegate = self
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String,
                  completionHandler: @escaping (URL?) -> Void) {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        completionHandler(docs?.appendingPathComponent(suggestedFilename))
    }

    func downloadDidFinish(_ download: WKDownload) {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }
}

extension ContentView {
    func toolbarButton(_ icon: String, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(enabled ? Color(red: 0.98, green: 0.50, blue: 0.24) : Color(red: 0.16, green: 0.12, blue: 0.10).opacity(0.25))
                .frame(maxWidth: .infinity, minHeight: 36)
                .contentShape(Rectangle())
        }
        .disabled(!enabled)
    }
}

extension WebViewModel {
    var canGoBack: Bool { webView.canGoBack }
    var canGoForward: Bool { webView.canGoForward }
    func goBack() { webView.goBack() }
    func goForward() { webView.goForward() }
    func share() {
        guard let url = webView.url else { return }
        let vc = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene
        var top = scene?.windows.first(where: { $0.isKeyWindow })?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        top?.present(vc, animated: true)
    }
}

extension WebViewModel {
    func clearCacheAndReload() {
        let types: Set<String> = [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache, WKWebsiteDataTypeOfflineWebApplicationCache]
        WKWebsiteDataStore.default().removeData(ofTypes: types,
                                                modifiedSince: Date(timeIntervalSince1970: 0)) {
            DispatchQueue.main.async { self.loadHome() }
        }
    }
}

extension WebViewModel {
    func toggleDesktopMode() {
        let desktop = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.3 Safari/605.1.15"
        let mobile = "Mozilla/5.0 (iPhone; CPU iPhone OS 16_3 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.3 Mobile/15E148 Safari/604.1"
        webView.customUserAgent = (webView.customUserAgent == desktop) ? mobile : desktop
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        webView.reload()
    }
}

struct NativeLoginView: View {
    @ObservedObject var model: WebViewModel
    @State private var email = ""
    @State private var password = ""
    @FocusState private var focused: Int?

    var body: some View {
        VStack(spacing: 0) {
            Spacer()
            Text("M")
                .font(.system(size: 44, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .frame(width: 84, height: 84)
                .background(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .fill(LinearGradient(colors: [Color(red: 0.98, green: 0.45, blue: 0.20),
                                                      Color(red: 0.55, green: 0.16, blue: 0.08)],
                                             startPoint: .topLeading, endPoint: .bottomTrailing)))
            Text("Muse")
                .font(.system(size: 28, weight: .bold, design: .rounded))
                .foregroundStyle(Color(red: 0.16, green: 0.12, blue: 0.10))
                .padding(.top, 18)
            Text("登录你的账号继续")
                .font(.system(size: 14))
                .foregroundStyle(Color(red: 0.16, green: 0.12, blue: 0.10).opacity(0.5))
                .padding(.top, 6)
            VStack(spacing: 12) {
                TextField("手机号或邮箱", text: $email)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focused, equals: 0)
                    .submitLabel(.go)
                    .onSubmit { login() }
                    .padding(.horizontal, 16)
                    .frame(height: 52)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white))
                    .foregroundStyle(Color(red: 0.16, green: 0.12, blue: 0.10))
                Button(action: login) {
                    Text(model.loggingIn ? "发送中…" : "获取验证码")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 52)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(email.isEmpty ? Color(red: 0.16, green: 0.12, blue: 0.10).opacity(0.15) : Color(red: 0.98, green: 0.50, blue: 0.24)))
                }
                .disabled(email.isEmpty || model.loggingIn)
            }
            .padding(.horizontal, 28)
            .padding(.top, 34)
            if let hint = model.loginHint {
                Text(hint)
                    .font(.system(size: 13))
                    .foregroundStyle(.orange)
                    .padding(.top, 14)
                    .padding(.horizontal, 28)
                    .multilineTextAlignment(.center)
            }
            Spacer()
            Text("账号密码只在本机用于登录 muse.ai，不上传、不保存")
                .font(.system(size: 11))
                .foregroundStyle(Color(red: 0.16, green: 0.12, blue: 0.10).opacity(0.35))
                .padding(.bottom, 18)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: 0.98, green: 0.96, blue: 0.93).ignoresSafeArea())
    }

    func login() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        focused = nil
        model.nativeLogin(email: email, password: password)
    }
}

extension WebViewModel {
    func nativeLogin(email: String, password: String) {
        loggingIn = true
        loginHint = nil
        pendingEmail = email
        pendingPassword = password
        webView.load(URLRequest(url: URL(string: "https://muse.ai")!))
    }

    func tryFillLogin() {
        guard let email = pendingEmail, let password = pendingPassword else { return }
        let e = email.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
        let p = password.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
        let js = """
        (function(){
          var m=document.querySelector('meta[name=viewport]');
          if(!m){m=document.createElement('meta');m.name='viewport';document.head.appendChild(m);}
          m.content='width=device-width, initial-scale=1, maximum-scale=1, viewport-fit=cover';
          function setVal(el,v){var s=Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype,'value').set;s.call(el,v);el.dispatchEvent(new Event('input',{bubbles:true}));el.dispatchEvent(new Event('change',{bubbles:true}));}
          var em=document.querySelector('input[type=email],input[type=tel],input[name*=email i],input[autocomplete=username],input:not([type=password]):not([type=hidden])');
          var pw=document.querySelector('input[type=password]');
          if(em){setVal(em,'\(e)');}
          if(pw){setVal(pw,'\(p)');}
          var btn=document.querySelector('button[type=submit]')||Array.from(document.querySelectorAll('button')).find(b=>/继续|continue|log in|sign in|登录/i.test(b.textContent));
          if(em&&btn){setTimeout(function(){btn.click();},500);return 'submitted';}
          return em?'filled':'noform';
        })()
        """
        webView.evaluateJavaScript(js) { [weak self] result, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                if (result as? String) == "submitted" {
                    // 邮箱已提交，接下来要在网页里输验证码，先把网页露出来，
                    // 登录成功跳回首页后 didFinish 会关掉 awaitingCode 进原生界面
                    self.awaitingCode = true
                    self.showNativeLogin = false
                    self.loggingIn = false
                } else if (result as? String) == "noform" {
                    self.loginHint = "没找到登录表单，可能需要先在网页里点登录"
                    self.loggingIn = false
                }
            }
        }
    }
}
