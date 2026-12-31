import SwiftUI

private let cream = Color(red: 0.98, green: 0.96, blue: 0.93)
private let ink = Color(red: 0.16, green: 0.12, blue: 0.10)
private let accent = Color(red: 0.98, green: 0.50, blue: 0.24)

/// Fully native shell: login is native email + OTP (NativeLoginView /
/// NativeAuth.swift), chat is native (NativeChatView). No WebView is
/// used anywhere in this app.
struct ContentView: View {
    @State private var loggedIn: Bool = {
        // Touch the shared jar first so archived cookies are restored
        // before deciding whether we can skip the login screen.
        _ = NativeHTTP.shared
        return UserDefaults.standard.bool(forKey: "hasLoggedIn")
            && !NativeSession.cookieHeader().names.isEmpty
    }()
    @State private var showSplash = true
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack {
            cream.ignoresSafeArea()
            if loggedIn {
                NativeChatView(onNeedLogin: {
                    UserDefaults.standard.set(false, forKey: "hasLoggedIn")
                    loggedIn = false
                })
            } else {
                NativeLoginView(onSuccess: {
                    withAnimation(.easeOut(duration: 0.3)) { loggedIn = true }
                })
            }
            if scenePhase != .active || showSplash {
                splash
                    .transition(.opacity)
                    .zIndex(2)
            }
        }
        .task {
            try? await Task.sleep(nanoseconds: 700_000_000)
            withAnimation(.easeOut(duration: 0.3)) { showSplash = false }
        }
    }

    private var splash: some View {
        VStack(spacing: 16) {
            Text("M")
                .font(.system(size: 84, weight: .bold, design: .rounded))
                .foregroundStyle(accent)
            Text("Muse")
                .font(.system(size: 17, weight: .semibold, design: .rounded))
                .foregroundStyle(ink.opacity(0.55))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(cream.ignoresSafeArea())
    }
}
