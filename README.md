# Muse 原生仿制版（iOS 16.3 / TrollStore）

与套壳版 `muse-client-ios` 分开的独立项目：手写原生 SwiftUI 界面，通过 muse.ai 网页版同一条网关协议连接自己的 Muse（登录会话换令牌 + Noise-XX 加密 WebSocket）。

- Bundle ID `com.ilyywe.musenative`，与套壳版可同时安装
- 第一次登录用网页登录，之后原生界面直接用
- 没有官方推送通知；协议无版本号，Meta 改版可能需要跟着修
- GitHub Actions 编译：`.tipa` 在 Releases，模拟器包和截图在 Artifacts
