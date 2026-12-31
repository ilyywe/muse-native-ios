import Foundation
import CryptoKit

// Native client for the muse.ai gateway protocol (the same channel the web
// app uses): cookie auth over HTTPS, then Noise-XX over WebSocket carrying
// protobuf envelopes. Login itself is pure-native email + OTP (NativeAuth.swift);
// cookies live in the shared HTTPCookieStorage and are archived across
// launches. Protocol shape cross-checked against community clients
// (muse-cli / muse-gateway, MIT) on 2026-12-30. The protocol is unversioned
// and may change when Meta updates the web app.

enum NativeAPIError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let m): return m }
    }
}

private func apiError(_ m: String) -> NativeAPIError { .message(m) }

// MARK: - Minimal protobuf

private enum Proto {
    static func varint(_ value: UInt64) -> Data {
        var v = value
        var out = Data()
        while true {
            var b = UInt8(v & 0x7f)
            v >>= 7
            if v != 0 { b |= 0x80 }
            out.append(b)
            if v == 0 { break }
        }
        return out
    }
    static func tag(_ field: Int, _ wire: Int) -> Data { varint(UInt64((field << 3) | wire)) }
    static func varintField(_ field: Int, _ value: Int64) -> Data {
        tag(field, 0) + varint(UInt64(bitPattern: value))
    }
    static func bytesField(_ field: Int, _ data: Data) -> Data {
        tag(field, 2) + varint(UInt64(data.count)) + data
    }
    static func stringField(_ field: Int, _ s: String) -> Data {
        bytesField(field, Data(s.utf8))
    }

    enum Value { case varint(UInt64); case bytes(Data) }

    static func parse(_ data: Data) throws -> [Int: [Value]] {
        var fields: [Int: [Value]] = [:]
        var i = data.startIndex
        func readVarint() throws -> UInt64 {
            var v: UInt64 = 0
            var shift: UInt64 = 0
            while true {
                guard i < data.endIndex, shift < 70 else { throw apiError("协议数据损坏（varint）") }
                let b = data[i]; i += 1
                v |= UInt64(b & 0x7f) << shift
                shift += 7
                if b & 0x80 == 0 { break }
            }
            return v
        }
        while i < data.endIndex {
            let t = try readVarint()
            let field = Int(t >> 3), wire = Int(t & 7)
            switch wire {
            case 0:
                fields[field, default: []].append(.varint(try readVarint()))
            case 2:
                let len = Int(try readVarint())
                guard len >= 0, i + len <= data.endIndex else { throw apiError("协议数据损坏（长度）") }
                fields[field, default: []].append(.bytes(data.subdata(in: i..<(i + len))))
                i += len
            case 5:
                guard i + 4 <= data.endIndex else { throw apiError("协议数据损坏") }
                fields[field, default: []].append(.bytes(data.subdata(in: i..<(i + 4))))
                i += 4
            case 1:
                guard i + 8 <= data.endIndex else { throw apiError("协议数据损坏") }
                fields[field, default: []].append(.bytes(data.subdata(in: i..<(i + 8))))
                i += 8
            default:
                throw apiError("协议数据损坏（wire \(wire)）")
            }
        }
        return fields
    }

    static func int(_ fields: [Int: [Value]], _ field: Int, _ fallback: Int64 = 0) -> Int64 {
        guard case .varint(let v)? = fields[field]?.first else { return fallback }
        return Int64(bitPattern: v)
    }
    static func bytes(_ fields: [Int: [Value]], _ field: Int) -> Data {
        guard case .bytes(let d)? = fields[field]?.first else { return Data() }
        return d
    }
    static func allBytes(_ fields: [Int: [Value]], _ field: Int) -> [Data] {
        (fields[field] ?? []).compactMap { if case .bytes(let d) = $0 { return d }; return nil }
    }
}

// MARK: - Noise XX (25519 / AESGCM / SHA256)

private final class CipherState {
    private var key: SymmetricKey?
    private var n: UInt64 = 0
    func initialize(key: Data) { self.key = SymmetricKey(data: key); n = 0 }
    private func nonce() throws -> AES.GCM.Nonce {
        var bytes = Data(count: 4)
        var be = n.bigEndian
        withUnsafeBytes(of: &be) { bytes.append(contentsOf: $0) }
        return try AES.GCM.Nonce(data: bytes)
    }
    func encrypt(ad: Data, plaintext: Data) throws -> Data {
        guard let key else { return plaintext }
        let box = try AES.GCM.seal(plaintext, using: key, nonce: try nonce(), authenticating: ad)
        n += 1
        return box.ciphertext + box.tag
    }
    func decrypt(ad: Data, ciphertext: Data) throws -> Data {
        guard let key else { return ciphertext }
        guard ciphertext.count >= 16 else { throw apiError("加密帧太短") }
        let body = ciphertext.prefix(ciphertext.count - 16)
        let tag = ciphertext.suffix(16)
        let box = try AES.GCM.SealedBox(nonce: try nonce(), ciphertext: Data(body), tag: Data(tag))
        let pt = try AES.GCM.open(box, using: key, authenticating: ad)
        n += 1
        return pt
    }
}

private final class SymmetricState {
    var h = Data()
    var ck = Data()
    var cipher = CipherState()
    func initialize() {
        var name = Data("Noise_XX_25519_AESGCM_SHA256".utf8)
        name.append(Data(count: max(0, 32 - name.count)))
        h = name; ck = name
        mixHash(Data())
    }
    func mixHash(_ data: Data) { h = Data(SHA256.hash(data: h + data)) }
    private func hmac(_ key: Data, _ msg: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: msg, using: SymmetricKey(data: key)))
    }
    private func hkdf2(_ ikm: Data) -> (Data, Data) {
        let temp = hmac(ck, ikm)
        let o1 = hmac(temp, Data([1]))
        let o2 = hmac(temp, o1 + Data([2]))
        return (o1, o2)
    }
    func mixKey(_ ikm: Data) {
        let (newCk, k) = hkdf2(ikm)
        ck = newCk
        cipher = CipherState()
        cipher.initialize(key: k)
    }
    func encryptAndHash(_ pt: Data) throws -> Data {
        let ct = try cipher.encrypt(ad: h, plaintext: pt)
        mixHash(ct)
        return ct
    }
    func decryptAndHash(_ ct: Data) throws -> Data {
        let pt = try cipher.decrypt(ad: h, ciphertext: ct)
        mixHash(ct)
        return pt
    }
    func split() -> (CipherState, CipherState) {
        let (k1, k2) = hkdf2(Data())
        let c1 = CipherState(); c1.initialize(key: k1)
        let c2 = CipherState(); c2.initialize(key: k2)
        return (c1, c2)
    }
}

private final class NoiseXX {
    private let sym = SymmetricState()
    private var e: Curve25519.KeyAgreement.PrivateKey?
    private var rePub = Data()
    func initialize() { sym.initialize() }
    private func dh(_ priv: Curve25519.KeyAgreement.PrivateKey, _ pub: Data) throws -> Data {
        let remote = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: pub)
        let secret = try priv.sharedSecretFromKeyAgreement(with: remote)
        return secret.withUnsafeBytes { Data($0) }
    }
    func writeMessage1() throws -> Data {
        let key = Curve25519.KeyAgreement.PrivateKey()
        e = key
        let pub = key.publicKey.rawRepresentation
        sym.mixHash(pub)
        return pub + (try sym.encryptAndHash(Data()))
    }
    func readMessage2(_ msg: Data) throws {
        guard msg.count >= 96, let e else { throw apiError("握手响应太短") }
        rePub = msg.prefix(32)
        sym.mixHash(rePub)
        sym.mixKey(try dh(e, rePub))
        let rsPub = try sym.decryptAndHash(msg.subdata(in: 32..<80))
        sym.mixKey(try dh(e, rsPub))
        _ = try sym.decryptAndHash(msg.suffix(from: 80))
    }
    func writeMessage3() throws -> Data {
        let s = Curve25519.KeyAgreement.PrivateKey()
        let ctS = try sym.encryptAndHash(s.publicKey.rawRepresentation)
        sym.mixKey(try dh(s, rePub))
        let ctP = try sym.encryptAndHash(Data())
        return ctS + ctP
    }
    func split() -> (CipherState, CipherState) { sym.split() }
}

// MARK: - Gateway

struct NativeMessage: Identifiable, Equatable {
    let id: String
    let seq: Int
    let role: String          // user / assistant
    let text: String
    let status: String?
    let isCommentary: Bool
}

actor NativeGateway {
    private var task: URLSessionWebSocketTask?
    private var tx: CipherState?
    private var rx: CipherState?
    private var streamID: Int64 = 1
    private var chunks: [Int64: [Int: Data]] = [:]
    private var chunkTotals: [Int64: Int] = [:]
    private var busy = false
    private(set) var steps: [String] = []

    private var vmID = ""
    private var accessToken = ""

    private func headers(auth: Bool = false) -> [String: String] {
        // No manual Cookie header: the shared session sends cookies from
        // HTTPCookieStorage and stores rotations (hatch_sess) back into
        // it, so the archived jar always holds the freshest values.
        var h = [
            "User-Agent": NativeAuthClient.userAgent,
            "Referer": "https://muse.ai/",
            "Origin": "https://muse.ai",
            "Sec-Fetch-Site": "same-origin",
            "Sec-Fetch-Mode": "cors",
            "Sec-Fetch-Dest": "empty",
            "Accept": "application/json",
            "Content-Type": "application/json",
        ]
        if auth { h["Authorization"] = "Bearer \(accessToken)" }
        return h
    }

    private func httpJSON(_ method: String, _ url: String, body: Data?, auth: Bool = false) async throws -> [String: Any] {
        var req = URLRequest(url: URL(string: url)!)
        req.httpMethod = method
        req.timeoutInterval = 20
        for (k, v) in headers(auth: auth) { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = body
        let (data, resp) = try await NativeHTTP.shared.perform(req)
        let code = resp.statusCode
        guard code == 200 else {
            throw apiError("\(url.split(separator: "/").last ?? "") 返回 \(code)，登录可能过期")
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data),
              let dict = obj as? [String: Any] else {
            throw apiError("接口返回的不是 JSON")
        }
        return dict
    }

    func connect() async throws {
        steps = []
        let session = try await httpJSON("GET", "https://muse.ai/api/session", body: nil)
        guard let vm = session["vm_id"] as? String, !vm.isEmpty else {
            throw apiError("你的 Muse 虚拟机暂时不可用，稍后再试")
        }
        vmID = vm
        steps.append("会话接口正常")

        let auth = try await httpJSON("POST", "https://muse.ai/api/auth/check", body: Data())
        guard let at = auth["access_token"] as? String, !at.isEmpty else {
            throw apiError("登录校验没拿到令牌")
        }
        accessToken = at
        steps.append("登录校验正常")

        let tokenBody = try JSONSerialization.data(withJSONObject: [
            "vmAddress": "wss://\(vm).metaaivm.com/", "vmName": vm,
        ])
        let hatch = try await httpJSON("POST", "https://muse.ai/api/hatch/token", body: tokenBody, auth: true)
        guard let token = hatch["token"] as? String, !token.isEmpty else {
            throw apiError("网关令牌没拿到")
        }
        steps.append("网关令牌正常")

        do {
            try await openSocket(token: token)
        } catch {
            // Sleeping VM: wake once, then retry with a fresh token.
            _ = try? await httpJSON("POST", "https://muse.ai/api/hatch/vm/wake",
                                    body: try JSONSerialization.data(withJSONObject: ["vm_id": vm, "retry_count": 0]),
                                    auth: true)
            try await Task.sleep(nanoseconds: 2_000_000_000)
            let hatch2 = try await httpJSON("POST", "https://muse.ai/api/hatch/token", body: tokenBody, auth: true)
            guard let token2 = hatch2["token"] as? String else { throw error }
            try await openSocket(token: token2)
        }
        steps.append("加密通道已建立")
    }

    private func openSocket(token: String) async throws {
        var comps = URLComponents(string: "wss://hatch.metaaivm.com/v1/noise")!
        comps.queryItems = [
            URLQueryItem(name: "vm_id", value: vmID),
            URLQueryItem(name: "auth_token", value: token),
            URLQueryItem(name: "app_id", value: "hatch-web"),
        ]
        let ws = NativeHTTP.shared.session.webSocketTask(with: comps.url!)
        task = ws
        ws.resume()
        let noise = NoiseXX()
        noise.initialize()
        try await ws.send(.data(try noise.writeMessage1()))
        let m2 = try await receiveData(ws, timeout: 20)
        try noise.readMessage2(m2)
        try await ws.send(.data(try noise.writeMessage3()))
        let (send, recv) = noise.split()
        tx = send; rx = recv
        streamID = 1
        chunks = [:]; chunkTotals = [:]
    }

    private func receiveData(_ ws: URLSessionWebSocketTask, timeout: TimeInterval) async throws -> Data {
        try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask {
                let msg = try await ws.receive()
                switch msg {
                case .data(let d): return d
                case .string(let s): return Data(s.utf8)
                @unknown default: throw apiError("未知帧类型")
                }
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                throw apiError("等待响应超时")
            }
            let result = try await group.next()!
            group.cancelAll()
            return result
        }
    }

    func close() {
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil; tx = nil; rx = nil
    }

    /// One unary gateway call. Path is the daemon route path, e.g. /chat/history.
    func call(verb: String, path: String, body: [String: Any]?, service: Int64 = 0,
              timeout: TimeInterval = 30) async throws -> Data {
        while busy { try await Task.sleep(nanoseconds: 50_000_000) }
        busy = true
        defer { busy = false }
        guard let ws = task, let tx, let rx else { throw apiError("还没连接") }

        let sid = streamID; streamID += 1
        let bodyData = body.map { (try? JSONSerialization.data(withJSONObject: $0)) ?? Data() } ?? Data()
        var appReq = Proto.stringField(1, verb) + Proto.stringField(2, path)
        let header = Proto.stringField(1, "x-request-id") + Proto.stringField(2, UUID().uuidString)
        appReq += Proto.bytesField(3, header)
        if !bodyData.isEmpty {
            let ct = Proto.stringField(1, "content-type") + Proto.stringField(2, "application/json")
            appReq += Proto.bytesField(3, ct)
        }
        appReq += Proto.bytesField(4, bodyData)
        appReq += Proto.varintField(5, 1)
        let frame = Proto.varintField(1, sid) + Proto.bytesField(2, appReq)
        let outer = Proto.varintField(1, service) + Proto.bytesField(2, frame)
        let chunkID = Int64(bitPattern: UInt64.random(in: UInt64.min...UInt64.max))
        let transport = Proto.varintField(1, chunkID) + Proto.varintField(2, 0)
            + Proto.varintField(3, 1) + Proto.bytesField(4, outer)
        try await ws.send(.data(try tx.encrypt(ad: Data(), plaintext: transport)))

        var status: Int64 = 0
        var collected = Data()
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let raw = try await receiveData(ws, timeout: max(1, deadline.timeIntervalSinceNow))
            let plain = try rx.decrypt(ad: Data(), ciphertext: raw)
            guard let payload = try reassemble(plain) else { continue }
            let respFields = try Proto.parse(payload)
            let frameData = Proto.bytes(respFields, 1)
            guard !frameData.isEmpty else { continue }
            let sf = try Proto.parse(frameData)
            guard Proto.int(sf, 1) == sid else { continue }
            if let respData = Proto.allBytes(sf, 3).first {
                let r = try Proto.parse(respData)
                status = Proto.int(r, 1)
                collected += Proto.bytes(r, 3)
                if Proto.int(r, 4) != 0 { break }
            } else if let chunkData = Proto.allBytes(sf, 4).first {
                let r = try Proto.parse(chunkData)
                collected += Proto.bytes(r, 1)
                if Proto.int(r, 2) != 0 { break }
            } else if let resetData = Proto.allBytes(sf, 5).first {
                let r = try Proto.parse(resetData)
                let reason = String(data: Proto.bytes(r, 2), encoding: .utf8) ?? ""
                throw apiError("请求被重置 \(reason)")
            }
        }
        guard status >= 200 && status < 300 else {
            let text = String(data: collected.prefix(200), encoding: .utf8) ?? ""
            throw apiError("接口返回 \(status) \(text)")
        }
        return collected
    }

    private func reassemble(_ plain: Data) throws -> Data? {
        let f = try Proto.parse(plain)
        let chunkID = Proto.int(f, 1)
        let index = Int(Proto.int(f, 2))
        let total = max(1, Int(Proto.int(f, 3, 1)))
        let payload = Proto.bytes(f, 4)
        if total == 1 { return payload }
        var parts = chunks[chunkID] ?? [:]
        parts[index] = payload
        chunks[chunkID] = parts
        chunkTotals[chunkID] = total
        guard parts.count == total else { return nil }
        chunks[chunkID] = nil; chunkTotals[chunkID] = nil
        var out = Data()
        for i in 0..<total { out += parts[i] ?? Data() }
        return out
    }

    /// Fire-and-forget envelope (chat.stream): the reply is read from history,
    /// so do not wait for this stream to end.
    func sendOnly(verb: String, path: String, body: [String: Any]?, service: Int64 = 0) async throws {
        while busy { try await Task.sleep(nanoseconds: 50_000_000) }
        busy = true
        defer { busy = false }
        guard let ws = task, let tx else { throw apiError("还没连接") }
        let sid = streamID; streamID += 1
        let bodyData = body.map { (try? JSONSerialization.data(withJSONObject: $0)) ?? Data() } ?? Data()
        var appReq = Proto.stringField(1, verb) + Proto.stringField(2, path)
        let header = Proto.stringField(1, "x-request-id") + Proto.stringField(2, UUID().uuidString)
        appReq += Proto.bytesField(3, header)
        if !bodyData.isEmpty {
            let ct = Proto.stringField(1, "content-type") + Proto.stringField(2, "application/json")
            appReq += Proto.bytesField(3, ct)
        }
        appReq += Proto.bytesField(4, bodyData)
        appReq += Proto.varintField(5, 1)
        let frame = Proto.varintField(1, sid) + Proto.bytesField(2, appReq)
        let outer = Proto.varintField(1, service) + Proto.bytesField(2, frame)
        let chunkID = Int64(bitPattern: UInt64.random(in: UInt64.min...UInt64.max))
        let transport = Proto.varintField(1, chunkID) + Proto.varintField(2, 0)
            + Proto.varintField(3, 1) + Proto.bytesField(4, outer)
        try await ws.send(.data(try tx.encrypt(ad: Data(), plaintext: transport)))
    }

    func callJSON(verb: String, path: String, body: [String: Any]?,
                  timeout: TimeInterval = 30) async throws -> [String: Any] {
        let data = try await call(verb: verb, path: path, body: body, timeout: timeout)
        guard let obj = try? JSONSerialization.jsonObject(with: data),
              let dict = obj as? [String: Any] else {
            throw apiError("接口返回的不是 JSON")
        }
        return dict
    }
}

// MARK: - Chat operations

extension NativeGateway {
    func history(limit: Int = 30, sessionID: String? = nil) async throws -> [NativeMessage] {
        var query = "limit=\(limit)"
        if let sessionID { query += "&session_id=\(sessionID)" }
        let dict = try await callJSON(verb: "GET", path: "/chat/history?\(query)", body: nil)
        let events = dict["chat_events"] as? [[String: Any]] ?? []
        return events.compactMap { ev in
            guard let name = ev["event_name"] as? String,
                  name == "message.user" || name == "message.assistant" else { return nil }
            let payload = ev["payload"] as? [String: Any] ?? [:]
            let text = (payload["display_text"] as? String)
                ?? (payload["content"] as? String)
                ?? (ev["display_text"] as? String) ?? ""
            guard !text.isEmpty else { return nil }
            let seq = (ev["seq"] as? NSNumber)?.intValue ?? 0
            let mid = (payload["message_id"] as? String) ?? (ev["message_id"] as? String) ?? "seq-\(seq)"
            let meta = payload["metadata"] as? [String: Any] ?? [:]
            return NativeMessage(
                id: mid, seq: seq,
                role: name == "message.user" ? "user" : "assistant",
                text: text,
                status: payload["status"] as? String,
                isCommentary: (meta["message_kind"] as? String) == "commentary")
        }.sorted { $0.seq < $1.seq }
    }

    func send(text: String, sessionID: String? = nil) async throws {
        var body: [String: Any] = [
            "items": [["type": "text", "text": text]],
            "node_id": NativeSession.nodeID,
            "capabilities": [String: Any](),
        ]
        if let sessionID { body["session_id"] = sessionID }
        try await sendOnly(verb: "POST", path: "/chat/stream", body: body)
    }
}

// MARK: - Session cookies

enum NativeSession {
    static var nodeID: String {
        if let saved = UserDefaults.standard.string(forKey: "nativeNodeID") { return saved }
        let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        UserDefaults.standard.set(id, forKey: "nativeNodeID")
        return id
    }

    /// Cookie header for muse.ai from the shared HTTPCookieStorage
    /// (populated by the native login chain, archived across launches).
    /// Values never leave the device; only names are used for display.
    static func cookieHeader() -> (header: String, names: [String]) {
        let mine = NativeHTTP.shared.museCookies()
        let header = mine.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
        return (header, mine.map { $0.name }.sorted())
    }
}
