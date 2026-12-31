import Foundation

// Pure-native email + OTP login against the muse.ai auth endpoints.
// No WebView anywhere in this chain: every step is a URLSession request
// sharing one HTTPCookieStorage, and every Set-Cookie is archived so the
// session (especially the rotating hatch_sess) survives app restarts.
//
// Chain (community-verified against the web app's own requests):
//   0. GET  muse.ai/                                  warm up cookies
//   1. POST muse.ai/api/auth/native/restart           -> csrf_token (body)
//   2. POST muse.ai/api/auth/native/send-otp          -> sends the code
//   3. POST muse.ai/api/auth/native/confirm-otp       -> frl_access_token
//   4. POST auth.meta.com/hatch/session/bootstrap/    -> session cookies
//   5. POST muse.ai/api/auth/check                    -> verify login
// The gateway chain in NativeAPI.swift then takes over with the same
// cookie storage. The protocol is unversioned and may change with the
// web app; unknown responses surface a sanitised snippet for debugging.

struct NativeAuthError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private func authError(_ m: String) -> NativeAuthError { NativeAuthError(message: m) }

// MARK: - Shared HTTP session + persistent cookie jar

/// Stops URLSession from following redirects automatically so the login
/// chain can follow them manually and collect cookies at every hop
/// (the bootstrap step crosses muse.ai -> auth.meta.com -> muse.ai).
private final class RedirectStopper: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

final class NativeHTTP: @unchecked Sendable {
    static let shared = NativeHTTP()

    let storage: HTTPCookieStorage
    let session: URLSession
    private let lock = NSLock()
    private let archiveKey = "nativeCookieArchiveV1"

    private init() {
        storage = HTTPCookieStorage.shared
        storage.cookieAcceptPolicy = .always
        let config = URLSessionConfiguration.default
        config.httpCookieStorage = storage
        config.httpShouldSetCookies = true
        config.httpCookieAcceptPolicy = .always
        config.timeoutIntervalForRequest = 25
        config.timeoutIntervalForResource = 40
        session = URLSession(configuration: config, delegate: RedirectStopper(), delegateQueue: nil)
        restoreCookies()
    }

    // HTTPCookieStorage only persists cookies that carry an expiry date,
    // and session cookies are exactly the ones we cannot lose. Archive
    // the whole jar ourselves and restore it on launch.
    private func restoreCookies() {
        guard let data = UserDefaults.standard.data(forKey: archiveKey),
              let cookies = try? NSKeyedUnarchiver.unarchivedObject(
                ofClasses: [NSArray.self, NSDictionary.self, HTTPCookie.self,
                            NSString.self, NSNumber.self, NSDate.self, NSURL.self],
                from: data) as? [HTTPCookie]
        else { return }
        for cookie in cookies { storage.setCookie(cookie) }
    }

    func archiveCookies() {
        lock.lock()
        defer { lock.unlock() }
        let cookies = storage.cookies ?? []
        guard !cookies.isEmpty,
              let data = try? NSKeyedArchiver.archivedData(
                withRootObject: cookies, requiringSecureCoding: false)
        else { return }
        UserDefaults.standard.set(data, forKey: archiveKey)
    }

    /// Cookies for muse.ai currently in the jar (names only leave here
    /// for display; values stay on device).
    func museCookies() -> [HTTPCookie] {
        (storage.cookies ?? []).filter {
            $0.domain == "muse.ai" || $0.domain.hasSuffix(".muse.ai")
        }
    }

    /// One request with manual redirect following (max 10 hops), storing
    /// Set-Cookie from every hop and archiving the jar afterwards.
    func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        var current = request
        for hop in 0...10 {
            let (data, response) = try await session.data(for: current)
            guard let http = response as? HTTPURLResponse else {
                throw authError("服务器没有返回 HTTP 响应")
            }
            storeCookies(from: http)
            let status = http.statusCode
            let isRedirect = [301, 302, 303, 307, 308].contains(status)
            guard isRedirect, hop < 10,
                  let location = http.value(forHTTPHeaderField: "Location"),
                  let next = URL(string: location, relativeTo: http.url)?.absoluteURL
            else {
                archiveCookies()
                return (data, http)
            }
            var follow = URLRequest(url: next)
            follow.timeoutInterval = 25
            follow.setValue(NativeAuthClient.userAgent, forHTTPHeaderField: "User-Agent")
            follow.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
            if status == 307 || status == 308 {
                follow.httpMethod = current.httpMethod
                follow.httpBody = current.httpBody
                if let type = current.value(forHTTPHeaderField: "Content-Type") {
                    follow.setValue(type, forHTTPHeaderField: "Content-Type")
                }
            } else {
                follow.httpMethod = "GET"
            }
            current = follow
        }
        throw authError("重定向次数太多，登录没走完")
    }

    private func storeCookies(from response: HTTPURLResponse) {
        guard let url = response.url else { return }
        var fields: [String: String] = [:]
        for (key, value) in response.allHeaderFields {
            if let k = key as? String, let v = value as? String { fields[k] = v }
        }
        for cookie in HTTPCookie.cookies(withResponseHeaderFields: fields, for: url) {
            storage.setCookie(cookie)
        }
    }
}

// MARK: - Auth client

struct AccountCandidate: Identifiable, Equatable, Sendable {
    let id: String
    let label: String
}

enum AuthOutcome: Sendable {
    case done
    case needsSelection([AccountCandidate])
    case blocked(String)
}

actor NativeAuthClient {
    static let shared = NativeAuthClient()
    static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 16_3 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.3 Mobile/15E148 Safari/604.1"

    private var csrfToken: String?
    private var waterfallID = UUID().uuidString
    private var email = ""

    private var http: NativeHTTP { NativeHTTP.shared }

    // MARK: Request building

    private func museRequest(_ path: String, jsonBody: [String: Any]?,
                             csrf: Bool = false, waterfall: Bool = false) throws -> URLRequest {
        var req = URLRequest(url: URL(string: "https://muse.ai\(path)")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 25
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("https://muse.ai", forHTTPHeaderField: "Origin")
        req.setValue("https://muse.ai/", forHTTPHeaderField: "Referer")
        req.setValue("same-origin", forHTTPHeaderField: "Sec-Fetch-Site")
        req.setValue("cors", forHTTPHeaderField: "Sec-Fetch-Mode")
        req.setValue("empty", forHTTPHeaderField: "Sec-Fetch-Dest")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        if csrf, let csrfToken {
            // The body csrf_token from restart, NOT the hatch_native_auth_csrf
            // cookie (they are different values).
            req.setValue(csrfToken, forHTTPHeaderField: "X-Hatch-CSRF-Token")
        }
        if waterfall {
            req.setValue(waterfallID, forHTTPHeaderField: "X-Hatch-Waterfall-Id")
        }
        if let jsonBody {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: jsonBody)
        }
        return req
    }

    // MARK: Steps 0-2: warm up, restart, send OTP

    /// Steps 0-1: warm up cookies and open a fresh login flow.
    func prepareLogin(email rawEmail: String) async throws {
        email = rawEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        waterfallID = UUID().uuidString
        try await warmUp()
        try await restart()
    }

    /// Step 2: send the code (also used for resend within the same flow).
    func sendOTP() async throws {
        do {
            try await sendOTPOnce()
        } catch let error as NativeAuthError where error.message.hasPrefix("csrfFailed") {
            // Stale CSRF: restart the flow and send once more. The user
            // must use the newest code; the UI says so.
            try await restart()
            try await sendOTPOnce()
        }
    }

    private func warmUp() async throws {
        var req = URLRequest(url: URL(string: "https://muse.ai/")!)
        req.timeoutInterval = 25
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")
        req.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        _ = try await http.perform(req)
    }

    private func restart() async throws {
        let req = try museRequest("/api/auth/native/restart", jsonBody: ["resume": false])
        let (data, resp) = try await http.perform(req)
        let dict = Self.jsonDict(data)
        guard Self.isSuccess(resp.statusCode), let dict,
              let token = Self.findString(dict, keys: ["csrf_token", "csrfToken"]), !token.isEmpty
        else {
            throw authError("建立登录流失败（\(resp.statusCode)）：\(Self.snippet(data))")
        }
        csrfToken = token
    }

    private func sendOTPOnce() async throws {
        let req = try museRequest(
            "/api/auth/native/send-otp",
            jsonBody: ["contact_point": email, "region": "US"],
            csrf: true, waterfall: true)
        let (data, resp) = try await http.perform(req)
        if Self.isCSRFError(status: resp.statusCode, data: data) {
            throw authError("csrfFailed")
        }
        guard Self.isSuccess(resp.statusCode) else {
            throw authError(Self.serverMessage(data)
                ?? "验证码没发出去（\(resp.statusCode)）：\(Self.snippet(data))")
        }
        if let dict = Self.jsonDict(data), let blocked = Self.blockedReason(dict) {
            throw authError(blocked)
        }
    }

    // MARK: Step 3: confirm OTP (+ account selection branch)

    func confirmOTP(code: String) async throws -> AuthOutcome {
        do {
            return try await confirmOTPOnce(code: code)
        } catch let error as NativeAuthError where error.message.hasPrefix("csrfFailed") {
            try await restart()
            do {
                return try await confirmOTPOnce(code: code)
            } catch let retryError as NativeAuthError where retryError.message.hasPrefix("csrfFailed") {
                throw authError("登录流已刷新，旧验证码可能失效了，请重新获取验证码再试。")
            }
        }
    }

    private func confirmOTPOnce(code: String) async throws -> AuthOutcome {
        let req = try museRequest(
            "/api/auth/native/confirm-otp",
            jsonBody: [
                "otp_code": code,
                "remember_device": true,
                "supports_muse_link_transparency": true,
                "return_to": "/",
            ],
            csrf: true, waterfall: true)
        let (data, resp) = try await http.perform(req)
        if Self.isCSRFError(status: resp.statusCode, data: data) {
            throw authError("csrfFailed")
        }
        guard Self.isSuccess(resp.statusCode), let dict = Self.jsonDict(data) else {
            throw authError(Self.serverMessage(data)
                ?? "验证码验证失败（\(resp.statusCode)）：\(Self.snippet(data))")
        }
        return try await handleAuthResponse(dict, rawData: data)
    }

    func selectAccount(id: String) async throws -> AuthOutcome {
        // Field name is not confirmed against the live service; on failure
        // the sanitised server response is shown so it can be debugged.
        let req = try museRequest(
            "/api/auth/native/select-account",
            jsonBody: ["account_id": id],
            csrf: true, waterfall: true)
        let (data, resp) = try await http.perform(req)
        if Self.isCSRFError(status: resp.statusCode, data: data) {
            try await restart()
            throw authError("登录流已刷新，请重新获取验证码再登录。")
        }
        guard Self.isSuccess(resp.statusCode), let dict = Self.jsonDict(data) else {
            throw authError("选择账号失败（\(resp.statusCode)），服务端返回：\(Self.snippet(data))")
        }
        return try await handleAuthResponse(dict, rawData: data)
    }

    /// Shared tail of confirm-otp / select-account: branch on the
    /// response shape, otherwise bootstrap the session and verify.
    private func handleAuthResponse(_ dict: [String: Any], rawData: Data) async throws -> AuthOutcome {
        let flat = Self.flattenedText(dict)
        if flat.contains("account_selection") {
            let candidates = Self.accountCandidates(dict)
            if !candidates.isEmpty { return .needsSelection(candidates) }
            throw authError("需要选择账号，但没解析出候选列表，服务端返回：\(Self.snippet(rawData))")
        }
        if let blocked = Self.blockedReason(dict) {
            return .blocked(blocked)
        }
        guard let frl = Self.findString(dict, keys: ["frl_access_token"]), !frl.isEmpty else {
            throw authError("登录响应里没找到会话令牌，服务端返回：\(Self.snippet(rawData))")
        }
        try await bootstrap(frlToken: frl)
        try await verifyLogin()
        return .done
    }

    // MARK: Steps 4-5: bootstrap session cookies, verify

    private func bootstrap(frlToken: String) async throws {
        var req = URLRequest(url: URL(string: "https://auth.meta.com/hatch/session/bootstrap/")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 25
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("https://muse.ai/", forHTTPHeaderField: "Referer")
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("text/html,application/xhtml+xml,application/json", forHTTPHeaderField: "Accept")
        let allowed = CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let encoded = frlToken.addingPercentEncoding(withAllowedCharacters: allowed) ?? frlToken
        req.httpBody = Data("frl_access_token=\(encoded)".utf8)
        // Redirects are followed manually inside perform(), collecting
        // cookies at every hop.
        let (data, resp) = try await http.perform(req)
        guard resp.statusCode < 400 else {
            throw authError("建立会话失败（\(resp.statusCode)）：\(Self.snippet(data))")
        }
        // One plain load of the app root so any muse.ai session cookie
        // (hatch_sess) is issued into the jar before the gateway starts.
        try? await warmUp()
    }

    private func verifyLogin() async throws {
        var req = try museRequest("/api/auth/check", jsonBody: nil)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data()
        let (data, resp) = try await http.perform(req)
        guard Self.isSuccess(resp.statusCode) else {
            throw authError("登录校验没通过（\(resp.statusCode)）：\(Self.snippet(data))")
        }
        http.archiveCookies()
    }

    // MARK: Response parsing helpers (defensive: shapes are unversioned)

    private static func jsonDict(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// The native auth endpoints answer 201 on success (e.g. restart),
    /// so any 2xx counts; errors surface only on non-2xx or when a
    /// required field is missing from the body.
    private static func isSuccess(_ statusCode: Int) -> Bool {
        (200..<300).contains(statusCode)
    }

    /// Depth-first search for the first non-empty string under any of `keys`.
    private static func findString(_ value: Any, keys: [String]) -> String? {
        if let dict = value as? [String: Any] {
            for key in keys {
                if let s = dict[key] as? String, !s.isEmpty { return s }
            }
            for child in dict.values {
                if let found = findString(child, keys: keys) { return found }
            }
        } else if let array = value as? [Any] {
            for child in array {
                if let found = findString(child, keys: keys) { return found }
            }
        }
        return nil
    }

    /// Lowercased serialisation used only for branch-marker matching.
    private static func flattenedText(_ dict: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let text = String(data: data, encoding: .utf8)
        else { return "" }
        return text.lowercased()
    }

    private static func blockedReason(_ dict: [String: Any]) -> String? {
        let flat = flattenedText(dict)
        if flat.contains("password_required") {
            return "这个账号还要求输入密码，原生验证码登录暂时走不完这一步。"
        }
        if flat.contains("two_factor") || flat.contains("two-factor") || flat.contains("2fa") {
            return "这个账号开启了双重验证，需要先在官方渠道完成那一步，原生登录暂时走不完。"
        }
        if flat.contains("checkpoint") {
            return "账号触发了安全检查（checkpoint），需要先按官方提示处理完再回来登录。"
        }
        return nil
    }

    private static func accountCandidates(_ value: Any) -> [AccountCandidate] {
        let arrayKeys = ["accounts", "candidates", "options", "account_options", "selections"]
        var found: [AccountCandidate] = []
        func walk(_ node: Any) {
            if let dict = node as? [String: Any] {
                for key in arrayKeys {
                    if let array = dict[key] as? [[String: Any]] {
                        for item in array {
                            if let candidate = candidate(from: item),
                               !found.contains(candidate) {
                                found.append(candidate)
                            }
                        }
                    }
                }
                for child in dict.values { walk(child) }
            } else if let array = node as? [Any] {
                for child in array { walk(child) }
            }
        }
        walk(value)
        return found
    }

    private static func candidate(from dict: [String: Any]) -> AccountCandidate? {
        var id: String?
        for key in ["account_id", "id", "accountId", "user_id"] {
            if let s = dict[key] as? String, !s.isEmpty { id = s; break }
            if let n = dict[key] as? NSNumber { id = n.stringValue; break }
        }
        guard let id else { return nil }
        var label: String?
        for key in ["name", "display_name", "email", "username", "title"] {
            if let s = dict[key] as? String, !s.isEmpty { label = s; break }
        }
        return AccountCandidate(id: id, label: label ?? id)
    }

    private static func isCSRFError(status: Int, data: Data) -> Bool {
        guard status == 403 else { return false }
        let text = (String(data: data, encoding: .utf8) ?? "").lowercased()
        return text.contains("csrf")
    }

    private static func serverMessage(_ data: Data) -> String? {
        guard let dict = jsonDict(data),
              let message = findString(dict, keys: ["message", "error_description", "error"]),
              message.count <= 200
        else { return nil }
        return message
    }

    /// Short, token-redacted excerpt of a server response for debugging.
    private static func snippet(_ data: Data) -> String {
        var text = String(data: data.prefix(600), encoding: .utf8) ?? "<非文本响应>"
        let pattern = "\"(frl_access_token|access_token|csrf_token|token)\"\\s*:\\s*\"[^\"]*\""
        if let regex = try? NSRegularExpression(pattern: pattern) {
            text = regex.stringByReplacingMatches(
                in: text, range: NSRange(text.startIndex..., in: text),
                withTemplate: "\"$1\":\"<hidden>\"")
        }
        return text.replacingOccurrences(of: "\n", with: " ")
    }
}
