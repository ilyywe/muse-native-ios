# Muse 原生仿制版（iOS 16.3 / TrollStore）

与套壳版 `muse-client-ios` 分开的独立项目：手写原生 SwiftUI 界面，通过 muse.ai 网页版同一条网关协议连接自己的 Muse（登录会话换令牌 + Noise-XX 加密 WebSocket）。

- Bundle ID `com.ilyywe.musenative`，与套壳版可同时安装
- 登录是纯原生邮箱+验证码接口链（`NativeAuth.swift`），全程没有 WebView；登录一次后 cookie 持久化，重启免登
- 没有官方推送通知；协议无版本号，Meta 改版可能需要跟着修
- GitHub Actions 编译：`.tipa` 在 Releases，模拟器包和截图在 Artifacts
- 构建说明：push 到 main 自动触发编译，只编最新版，产物为巨魔可装的 `.tipa`
