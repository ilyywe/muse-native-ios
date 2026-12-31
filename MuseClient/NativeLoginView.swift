import SwiftUI

private let cream = Color(red: 0.98, green: 0.96, blue: 0.93)
private let ink = Color(red: 0.16, green: 0.12, blue: 0.10)
private let accent = Color(red: 0.98, green: 0.50, blue: 0.24)

/// Native email + OTP login. Every step is an interface call (see
/// NativeAuth.swift); there is no web page in this flow at all.
@MainActor
final class NativeLoginModel: ObservableObject {
    enum StepState { case pending, active, done, failed }
    struct Step: Identifiable {
        let id = UUID()
        let title: String
        var state: StepState = .pending
    }
    enum Stage { case email, code, selectAccount }

    @Published var stage: Stage = .email
    @Published var email: String = UserDefaults.standard.string(forKey: "loginEmail") ?? ""
    @Published var code = ""
    @Published var busy = false
    @Published var hint: String?
    @Published var steps: [Step] = []
    @Published var candidates: [AccountCandidate] = []
    @Published var resendCountdown = 0

    private let auth = NativeAuthClient.shared
    private var countdownTask: Task<Void, Never>?

    var emailLooksValid: Bool {
        let trimmed = email.trimmingCharacters(in: .whitespaces)
        return trimmed.contains("@") && trimmed.contains(".")
    }
    var codeLooksValid: Bool { code.count == 6 }

    func sendCode(isResend: Bool = false) async {
        guard !busy, emailLooksValid else { return }
        busy = true
        hint = nil
        steps = [
            Step(title: "预热会话"),
            Step(title: "发送验证码"),
        ]
        setStep(0, .active)
        do {
            try await auth.prepareLogin(email: email)
            setStep(0, .done)
            setStep(1, .active)
            try await auth.sendOTP()
            setStep(1, .done)
            UserDefaults.standard.set(
                email.trimmingCharacters(in: .whitespaces), forKey: "loginEmail")
            code = ""
            stage = .code
            hint = isResend
                ? "新验证码已发送，请用最新的一封，旧的作废了。"
                : "验证码已发送到邮箱，填进来登录。"
            startCountdown()
        } catch {
            markActiveFailed()
            hint = error.localizedDescription
        }
        busy = false
    }

    func confirmCode() async {
        guard !busy, codeLooksValid else { return }
        busy = true
        hint = nil
        steps = [
            Step(title: "验证验证码"),
            Step(title: "建立登录会话"),
            Step(title: "校验登录状态"),
        ]
        setStep(0, .active)
        do {
            let outcome = try await auth.confirmOTP(code: code)
            try await handle(outcome)
        } catch {
            markActiveFailed()
            hint = error.localizedDescription
        }
        busy = false
    }

    func chooseAccount(_ candidate: AccountCandidate) async {
        guard !busy else { return }
        busy = true
        hint = nil
        steps = [
            Step(title: "选择账号"),
            Step(title: "建立登录会话"),
            Step(title: "校验登录状态"),
        ]
        setStep(0, .active)
        do {
            let outcome = try await auth.selectAccount(id: candidate.id)
            try await handle(outcome)
        } catch {
            markActiveFailed()
            hint = error.localizedDescription
        }
        busy = false
    }

    /// Returns via `onSuccess` only when the whole chain finished.
    var onSuccess: (() -> Void)?

    private func handle(_ outcome: AuthOutcome) async throws {
        switch outcome {
        case .done:
            for index in steps.indices { setStep(index, .done) }
            UserDefaults.standard.set(true, forKey: "hasLoggedIn")
            countdownTask?.cancel()
            onSuccess?()
        case .needsSelection(let list):
            candidates = list
            stage = .selectAccount
            hint = "这个邮箱对应多个账号，选一个继续。"
        case .blocked(let reason):
            markActiveFailed()
            hint = reason
        }
    }

    func backToEmail() {
        stage = .email
        code = ""
        hint = nil
        steps = []
        candidates = []
        countdownTask?.cancel()
        resendCountdown = 0
    }

    private func setStep(_ index: Int, _ state: StepState) {
        guard steps.indices.contains(index) else { return }
        steps[index].state = state
    }

    private func markActiveFailed() {
        if let index = steps.firstIndex(where: { $0.state == .active }) {
            steps[index].state = .failed
        }
    }

    private func startCountdown() {
        countdownTask?.cancel()
        resendCountdown = 60
        countdownTask = Task { [weak self] in
            while let self, self.resendCountdown > 0, !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Task.isCancelled { return }
                self.resendCountdown -= 1
            }
        }
    }
}

struct NativeLoginView: View {
    @StateObject private var model = NativeLoginModel()
    @FocusState private var focused: Int?
    var onSuccess: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Spacer()
            Text("M")
                .font(.system(size: 44, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .frame(width: 84, height: 84)
                .background(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .fill(LinearGradient(
                            colors: [Color(red: 0.98, green: 0.45, blue: 0.20),
                                     Color(red: 0.55, green: 0.16, blue: 0.08)],
                            startPoint: .topLeading, endPoint: .bottomTrailing)))
                .shadow(color: accent.opacity(0.35), radius: 18, y: 8)
            Text("Muse")
                .font(.system(size: 28, weight: .bold, design: .rounded))
                .foregroundStyle(ink)
                .padding(.top, 18)
            Text("登录你的账号继续")
                .font(.system(size: 14))
                .foregroundStyle(ink.opacity(0.5))
                .padding(.top, 6)

            Group {
                switch model.stage {
                case .email: emailForm
                case .code: codeForm
                case .selectAccount: accountList
                }
            }
            .padding(.horizontal, 28)
            .padding(.top, 34)

            if !model.steps.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(model.steps) { step in
                        HStack(spacing: 8) {
                            stepIcon(step.state)
                                .frame(width: 18, height: 18)
                            Text(step.title)
                                .font(.system(size: 13))
                                .foregroundStyle(
                                    step.state == .pending ? ink.opacity(0.35) : ink.opacity(0.7))
                        }
                    }
                }
                .padding(.top, 22)
            }

            if let hint = model.hint {
                Text(hint)
                    .font(.system(size: 13))
                    .foregroundStyle(accent)
                    .multilineTextAlignment(.center)
                    .padding(.top, 16)
                    .padding(.horizontal, 32)
            }

            Spacer()
            Text("全程原生界面，验证码只在本机用于登录，不保存")
                .font(.system(size: 11))
                .foregroundStyle(ink.opacity(0.35))
                .padding(.bottom, 18)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(cream.ignoresSafeArea())
        .onAppear { model.onSuccess = onSuccess }
    }

    @ViewBuilder
    private func stepIcon(_ state: NativeLoginModel.StepState) -> some View {
        switch state {
        case .pending:
            Image(systemName: "circle").foregroundStyle(ink.opacity(0.25))
        case .active:
            ProgressView().controlSize(.small).tint(accent)
        case .done:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(accent)
        case .failed:
            Image(systemName: "xmark.circle.fill").foregroundStyle(.red.opacity(0.8))
        }
    }

    private var emailForm: some View {
        VStack(spacing: 12) {
            TextField("邮箱", text: $model.email)
                .keyboardType(.emailAddress)
                .textContentType(.emailAddress)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focused, equals: 0)
                .submitLabel(.go)
                .onSubmit { submitEmail() }
                .font(.system(size: 17))
                .padding(.horizontal, 16)
                .frame(height: 54)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white))
                .foregroundStyle(ink)
            primaryButton(title: model.busy ? "发送中…" : "获取验证码",
                          enabled: model.emailLooksValid && !model.busy,
                          action: submitEmail)
        }
    }

    private var codeForm: some View {
        VStack(spacing: 12) {
            Text("验证码已发到 \(model.email.trimmingCharacters(in: .whitespaces))")
                .font(.system(size: 13))
                .foregroundStyle(ink.opacity(0.55))
            TextField("6 位验证码", text: $model.code)
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                .focused($focused, equals: 1)
                .submitLabel(.go)
                .onSubmit { submitCode() }
                .font(.system(size: 26, weight: .semibold, design: .monospaced))
                .tracking(10)
                .multilineTextAlignment(.center)
                .frame(height: 60)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white))
                .foregroundStyle(ink)
                .onChange(of: model.code) { value in
                    let digits = value.filter { $0.isNumber }
                    let clipped = String(digits.prefix(6))
                    if clipped != value { model.code = clipped }
                }
            primaryButton(title: model.busy ? "登录中…" : "登录",
                          enabled: model.codeLooksValid && !model.busy,
                          action: submitCode)
            HStack(spacing: 20) {
                Button(model.resendCountdown > 0
                       ? "重新发送（\(model.resendCountdown)s）" : "重新发送") {
                    Task { await model.sendCode(isResend: true) }
                }
                .disabled(model.busy || model.resendCountdown > 0)
                Button("换个邮箱") { model.backToEmail() }
                    .disabled(model.busy)
            }
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(accent)
            .frame(minHeight: 44)
        }
        .onAppear { focused = 1 }
    }

    private var accountList: some View {
        VStack(spacing: 12) {
            ForEach(model.candidates) { candidate in
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    Task { await model.chooseAccount(candidate) }
                } label: {
                    HStack {
                        Image(systemName: "person.crop.circle")
                            .foregroundStyle(accent)
                        Text(candidate.label)
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(ink)
                            .lineLimit(1)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(ink.opacity(0.3))
                    }
                    .padding(.horizontal, 16)
                    .frame(height: 54)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white))
                }
                .disabled(model.busy)
            }
            Button("重新开始") { model.backToEmail() }
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(accent)
                .frame(minHeight: 44)
                .disabled(model.busy)
        }
    }

    private func primaryButton(title: String, enabled: Bool,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 54)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(enabled ? accent : ink.opacity(0.15)))
        }
        .disabled(!enabled)
    }

    private func submitEmail() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        focused = nil
        Task { await model.sendCode() }
    }

    private func submitCode() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        focused = nil
        Task { await model.confirmCode() }
    }
}
