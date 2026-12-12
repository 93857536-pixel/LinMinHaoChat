import SwiftUI
import UserNotifications

@main
struct LinMinHaoChatApp: App {
    @StateObject private var appState = AppState.shared
    @StateObject private var inviteSession = InviteSession()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // 设置通知代理
        UNUserNotificationCenter.current().delegate = NotificationManager.shared
        #if DEBUG
        // XCUITest 可点行注入(仅 DEBUG;-lmhSeedContacts)
        CommonContactsStore.seedForUITestIfNeeded()
        // 截图验收直达「通讯录」(仅 DEBUG;-lmhStartContacts),免去模拟器无法注入触摸的问题
        if CommandLine.arguments.contains("-lmhStartContacts") {
            AppState.shared.activeTab = .contacts
        }
        #endif
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(appState)
                .environmentObject(inviteSession)
                .onAppear {
                    // App启动时请求通知权限(截图验收 demo 模式跳过,避免弹窗挡画面)
                    if !appState.isDemoMode {
                        Task { await NotificationManager.shared.requestAuthorization() }
                    }
                    // 网络通道: 自动模式启动时并发探测国内直连/国际 CF, 选更快且可达者
                    Task { await NetworkChannel.shared.reprobe() }
                }
                .onOpenURL { url in
                    // 系统打开链接:https://chat.linminhao.top/i/<id>... 或 lmhchat://invite/<id>
                    handleLink(url)
                }
                .onChange(of: scenePhase) { _, newPhase in
                    // iOS 隐私保护:进入后台立即盖隐私模糊层,应用切换器不泄露聊天内容
                    appState.isBackgrounded = (newPhase != .active)
                }
        }
    }

    private func handleLink(_ url: URL) {
        let jwt = AppState.shared.authToken
        let nickname = AppState.shared.displayName
        if let req = InviteLinkParser.parse(url: url, jwt: jwt, nickname: nickname) {
            inviteSession.pending = req
        }
    }
}
