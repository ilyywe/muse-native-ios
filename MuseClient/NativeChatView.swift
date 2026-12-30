import SwiftUI

private let cream = Color(red: 0.98, green: 0.96, blue: 0.93)
private let ink = Color(red: 0.16, green: 0.12, blue: 0.10)
private let accent = Color(red: 0.98, green: 0.50, blue: 0.24)

@MainActor
final class NativeChatModel: ObservableObject {
    enum Phase: Equatable {
        case connecting
        case ready
        case failed(String)
        case needsLogin
    }
    @Published var phase: Phase = .connecting
    @Published var steps: [String] = []
    @Published var messages: [NativeMessage] = []
    @Published var draft = ""
    @Published var sending = false
    private var gateway: NativeGateway?
    private var started = false

    func start() async {
        guard !started else { return }
        started = true
        await connect()
    }

    func reconnect() async {
        await gateway?.close()
        gateway = nil
        phase = .connecting
        await connect()
    }

    private func connect() async {
        let (header, names) = await NativeSession.cookieHeader()
        guard names.contains("hatch_sess") else {
            phase = .needsLogin
            return
        }
        steps = ["已找到登录会话"]
        let gw = NativeGateway(cookieHeader: header)
        gateway = gw
        do {
            try await gw.connect()
            steps += await gw.steps
            messages = try await gw.history(limit: 30)
            steps.append("历史记录已拉取（\(messages.count) 条）")
            phase = .ready
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    func refresh() async {
        guard let gateway else { return }
        if let fresh = try? await gateway.history(limit: 30) {
            messages = fresh
        }
    }

    func send() async {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let gateway, !sending else { return }
        draft = ""
        sending = true
        let baseline = messages.map { $0.seq }.max() ?? 0
        messages.append(NativeMessage(id: "local-\(UUID().uuidString)", seq: baseline + 1,
                                      role: "user", text: text, status: "completed",
                                      isCommentary: false))
        do {
            try await gateway.send(text: text)
            // Poll history for the completed reply (live delta events use a
            // different shape; history is the source of truth).
            for _ in 0..<180 {
                try await Task.sleep(nanoseconds: 1_000_000_000)
                let fresh = try await gateway.history(limit: 30)
                if !fresh.isEmpty { messages = fresh }
                let done = fresh.contains {
                    $0.role == "assistant" && $0.seq > baseline
                        && !$0.isCommentary && $0.status != nil
                }
                if done { break }
            }
        } catch {
            phase = .failed(error.localizedDescription)
        }
        sending = false
    }
}

struct NativeChatView: View {
    @StateObject private var model = NativeChatModel()
    var onNeedLogin: () -> Void
    var onShowWeb: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.4)
            content
            if model.phase == .ready {
                inputBar
            }
        }
        .background(cream.ignoresSafeArea())
        .task { await model.start() }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text("M")
                .font(.system(size: 20, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .frame(width: 38, height: 38)
                .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(accent))
            VStack(alignment: .leading, spacing: 1) {
                Text("Muse")
                    .font(.system(size: 17, weight: .semibold, design: .rounded))
                    .foregroundStyle(ink)
                Text(statusText)
                    .font(.system(size: 12))
                    .foregroundStyle(ink.opacity(0.5))
            }
            Spacer()
            Button { Task { await model.refresh() } } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(accent)
                    .frame(width: 44, height: 44)
            }
            Button(action: onShowWeb) {
                Image(systemName: "globe")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(ink.opacity(0.45))
                    .frame(width: 44, height: 44)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private var statusText: String {
        switch model.phase {
        case .connecting: return "正在连接接口…"
        case .ready: return model.sending ? "Muse 正在回复…" : "原生接口已连接"
        case .failed: return "接口连接失败"
        case .needsLogin: return "需要先登录"
        }
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .connecting:
            VStack(spacing: 14) {
                ProgressView().tint(accent)
                ForEach(model.steps, id: \.self) { step in
                    Label(step, systemImage: "checkmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(ink.opacity(0.6))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .needsLogin:
            VStack(spacing: 14) {
                Image(systemName: "person.crop.circle.badge.questionmark")
                    .font(.system(size: 40))
                    .foregroundStyle(accent)
                Text("还没登录").font(.headline).foregroundStyle(ink)
                Text("先登录一次，之后原生界面直接用，不用再登。")
                    .font(.footnote).foregroundStyle(ink.opacity(0.55))
                    .multilineTextAlignment(.center)
                Button("去登录") { onNeedLogin() }
                    .buttonStyle(.borderedProminent).tint(accent)
                    .frame(minHeight: 44)
            }
            .padding(28)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            VStack(spacing: 14) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 38))
                    .foregroundStyle(accent)
                Text("接口没通").font(.headline).foregroundStyle(ink)
                Text(message)
                    .font(.footnote).foregroundStyle(ink.opacity(0.55))
                    .multilineTextAlignment(.center)
                ForEach(model.steps, id: \.self) { step in
                    Label(step, systemImage: "checkmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(ink.opacity(0.6))
                }
                HStack(spacing: 12) {
                    Button("重试") { Task { await model.reconnect() } }
                        .buttonStyle(.borderedProminent).tint(accent)
                        .frame(minHeight: 44)
                    Button("先用网页版") { onShowWeb() }
                        .buttonStyle(.bordered)
                        .frame(minHeight: 44)
                }
            }
            .padding(28)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .ready:
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 12) {
                        ForEach(model.messages) { msg in
                            bubble(msg).id(msg.id)
                        }
                        if model.sending {
                            HStack(spacing: 8) {
                                ProgressView().tint(accent)
                                Text("正在回复…")
                                    .font(.system(size: 13))
                                    .foregroundStyle(ink.opacity(0.5))
                                Spacer()
                            }
                            .padding(.horizontal, 16)
                        }
                    }
                    .padding(.vertical, 14)
                }
                .onChange(of: model.messages.count) { _ in
                    if let last = model.messages.last {
                        withAnimation(.easeOut(duration: 0.25)) {
                            proxy.scrollTo(last.id, anchor: .bottom)
                        }
                    }
                }
                .onAppear {
                    if let last = model.messages.last {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
        }
    }

    private func bubble(_ msg: NativeMessage) -> some View {
        HStack {
            if msg.role == "user" { Spacer(minLength: 48) }
            Text(markdown(msg.text))
                .font(.system(size: 16))
                .foregroundStyle(msg.role == "user" ? .white : ink)
                .textSelection(.enabled)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(msg.role == "user" ? accent : Color.white))
            if msg.role != "user" { Spacer(minLength: 48) }
        }
        .padding(.horizontal, 14)
    }

    private func markdown(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text,
                               options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
    }

    private var inputBar: some View {
        HStack(alignment: .bottom, spacing: 10) {
            TextField("发消息给 Muse", text: $model.draft, axis: .vertical)
                .lineLimit(1...5)
                .font(.system(size: 16))
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Color.white))
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                Task { await model.send() }
            } label: {
                Image(systemName: "arrow.up")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(Circle().fill(
                        model.draft.trimmingCharacters(in: .whitespaces).isEmpty || model.sending
                            ? ink.opacity(0.2) : accent))
            }
            .disabled(model.draft.trimmingCharacters(in: .whitespaces).isEmpty || model.sending)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(cream)
    }
}
