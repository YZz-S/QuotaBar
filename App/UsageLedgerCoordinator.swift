import Foundation
import WidgetKit

extension Notification.Name {
    /// 每日用量账本有新数据（本地增量、官方日汇总或快照差值更新）
    static let dailyUsageDidChange = Notification.Name("QuotaBar.dailyUsageDidChange")
}

/// 每日用量账本的后台同步协调器（仅未沙箱 App 运行；widget 只通过 onSaved 写额度样本）。
/// - 每 5 分钟增量同步一次 Hermes 本地 token 游标（只读 state.db + 近期 agent.log，不耗云端额度）
/// - 每 15 分钟刷新 CommandCode 官方按天汇总（历史天永久缓存，平时只拉「今天零点以来」1 个请求）
/// - 若警戒中心未开启自动轮询，协调器每 15 分钟补查一次额度快照，保证额度差值采样不断档
@MainActor
final class UsageLedgerCoordinator: ObservableObject {
    static let shared = UsageLedgerCoordinator()

    @Published private(set) var syncing = false
    @Published private(set) var lastSyncText = ""

    private var started = false
    private var timer: Timer?
    private var lastOfficialSync: Date?
    private let ledger = UsageLedger.shared

    private init() {}

    func start() {
        guard !started else { return }
        started = true

        SnapshotCache.onSaved = { usages in
            UsageLedger.shared.recordSnapshots(usages)
        }

        // 启动即同步一次本地明细、额度快照（记下今日首个额度基线）与 CommandCode 官方日汇总（后台线程跑 SQLite，不阻塞 UI）
        Task { [weak self] in
            await self?.refresh(fetchSnapshots: true)
        }

        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { _ in
            Task { @MainActor in await UsageLedgerCoordinator.shared.tick() }
        }
    }

    private func tick() async {
        await refresh(fetchSnapshots: needsSnapshotRefresh())
    }

    private func needsSnapshotRefresh() -> Bool {
        // 警戒中心已开启时它会按 intervalMinutes 查询并写快照；未开启或快照过旧时由这里兜底
        let latest = SnapshotCache.load()?.map(\.queryDate).max()
        if let latest, Date().timeIntervalSince(latest) < 20 * 60 { return false }
        return true
    }

    func refresh(fetchSnapshots: Bool = true) async {
        guard !syncing else { return }
        syncing = true
        defer { syncing = false }

        let ledger = self.ledger
        let home = FileManager.default.homeDirectoryForCurrentUser
        let stateDB = home.appendingPathComponent(".hermes/state.db")

        // 1) 本机 Hermes token 游标增量（后台线程执行）
        let changed = await Task.detached(priority: .utility) {
            ledger.syncLocalTokens(stateDBURL: stateDB, now: Date())
        }.value

        // 2) 需要时补查一次额度快照（SnapshotCache.save 会经 onSaved 自动记额度样本）
        if fetchSnapshots {
            let credentials = ProvidersStore.loadCredentials()
            let prefs = DisplayStore.load()
            let targets = credentials.filter { prefs.shouldQuery($0.kind) }
            if !targets.isEmpty {
                let results = await QueryService.fetchAll(targets)
                if !results.isEmpty {
                    SnapshotCache.save(results)
                    StatusBarController.shared.update(results)
                    NotificationCenter.default.post(name: .statusBarShouldRefresh, object: nil)
                    WidgetCenter.shared.reloadAllTimelines()
                }
            }
        }

        // 3) CommandCode 官方按天汇总（历史天缓存，只有今天或未落盘的天发请求）
        var officialOK = false
        let shouldSyncOfficial = lastOfficialSync.map { Date().timeIntervalSince($0) >= 14 * 60 } ?? true
        if shouldSyncOfficial,
           let ccCred = ProvidersStore.loadCredentials().first(where: { $0.kind == .commandCode }) {
            do {
                _ = try await ledger.syncCommandCodeOfficial(credential: ccCred, daysBack: 31, now: Date())
                lastOfficialSync = Date()
                officialOK = true
            } catch {
                lastOfficialSync = Date() // 失败也退避一段时间，避免每 5 分钟反复打接口
                NSLog("QuotaBar CommandCode 官方日汇总同步失败: %@", error.localizedDescription)
            }
        } else if lastOfficialSync != nil {
            officialOK = true
        }

        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        var parts = [f.string(from: Date()) + " 已同步"]
        if changed > 0 { parts.append("更新 \(changed) 项明细") }
        if officialOK { parts.append("官方额度已校准") }
        lastSyncText = parts.joined(separator: " · ")

        NotificationCenter.default.post(name: .dailyUsageDidChange, object: nil)
    }
}
