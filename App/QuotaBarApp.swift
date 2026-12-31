import SwiftUI
import WidgetKit

@main
struct QuotaBarApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var selectedTab: Int = {
        // 支持启动参数 `-initialTab daily`（自动化验证/截图用），默认仍为「用量」页
        if let idx = CommandLine.arguments.firstIndex(of: "-initialTab"),
           CommandLine.arguments.indices.contains(idx + 1),
           CommandLine.arguments[idx + 1] == "daily" {
            return 1
        }
        return 0
    }()

    var body: some Scene {
        WindowGroup("QuotaBar") {
            TabView(selection: $selectedTab) {
                StatusView()
                    .tabItem { Label("用量", systemImage: "gauge.with.dots.needle.33percent") }
                    .tag(0)
                DailyUsageView()
                    .tabItem { Label("每日用量", systemImage: "calendar.badge.clock") }
                    .tag(1)
                SettingsView()
                    .tabItem { Label("设置", systemImage: "gearshape") }
                    .tag(2)
            }
            .frame(minWidth: 620, idealWidth: 720, minHeight: 620, idealHeight: 760)
        }
        .defaultSize(width: 720, height: 780)
    }
}

/// 状态栏由 AppDelegate 管理（SwiftUI App 生命周期里没有 NSStatusItem 的天然挂点）
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // 改名换了 App Group，先把旧容器的凭据/偏好搬过来，再让任何代码去读容器
        AppGroup.migrateFromLegacyGroupIfNeeded()
        SnapshotCache.onSaved = { usages in
            UsageLedger.shared.recordSnapshots(usages)
        }
        UsageLedgerCoordinator.shared.start()
        Task { @MainActor in
            // 警戒定时器在 App 启动即挂（不依赖先打开哪个 Tab；start() 自身幂等）
            QuotaAlertCenter.shared.start()
            // 状态栏常驻：图标 + 主窗口百分比，点开是每家明细
            StatusBarController.shared.start()
            StatusBarController.shared.refreshAction = {
                let credentials = ProvidersStore.loadCredentials()
                let prefs = DisplayStore.load()
                let targets = credentials.filter { prefs.shouldQuery($0.kind) }
                guard !targets.isEmpty else { return }
                let results = await QueryService.fetchAll(targets)
                if !results.isEmpty {
                    SnapshotCache.save(results)
                    StatusBarController.shared.update(results)
                    WidgetCenter.shared.reloadAllTimelines()
                }
            }
            NotificationCenter.default.addObserver(
                forName: .statusBarShouldRefresh, object: nil, queue: .main) { _ in
                    Task { @MainActor in StatusBarController.shared.reloadFromCache() }
                }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false   // 关窗不退出，状态栏继续常驻
    }
}
