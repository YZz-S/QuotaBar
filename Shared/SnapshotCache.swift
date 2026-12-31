import Darwin
import Foundation

/// 以 0600 权限创建文件并写入：先在同目录用 O_EXCL 创建 0600 临时文件，再原子 rename
/// 覆盖目标。权限在创建瞬间就生效（不依赖写后 chmod），失败写日志而不是 try? 静默吞掉。
enum SecureFile {
    @discardableResult
    static func write(_ data: Data, to url: URL) -> Bool {
        let temp = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else {
            NSLog("QuotaBar: 无法以 0600 创建 %@（errno %d）", temp.path, errno)
            return false
        }
        var closed = false
        defer {
            if !closed { close(fd) }
            if FileManager.default.fileExists(atPath: temp.path) {
                try? FileManager.default.removeItem(at: temp)
            }
        }
        let written = data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) -> Bool in
            guard let base = buffer.baseAddress else { return true }
            var offset = 0
            while offset < buffer.count {
                let result = Darwin.write(fd, base.advanced(by: offset), buffer.count - offset)
                if result < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                offset += result
            }
            return true
        }
        guard written else {
            NSLog("QuotaBar: 写入 %@ 失败（errno %d）", url.path, errno)
            return false
        }
        if fchmod(fd, 0o600) != 0 {
            NSLog("QuotaBar: 收紧 %@ 权限失败（errno %d）", url.path, errno)
        }
        closed = true
        close(fd)
        guard rename(temp.path, url.path) == 0 else {
            NSLog("QuotaBar: 原子替换 %@ 失败（errno %d）", url.path, errno)
            return false
        }
        return true
    }
}

/// App 与 widget 扩展共享的 App Group 容器。widget 已沙箱化（macOS 插件注册的硬性要求），
/// 只能通过该容器与未沙箱的 App 交换凭据与快照。
enum AppGroup {
    static let identifier = "D35P9V7J8X.group.QuotaBar"

    /// 改名前的容器。App Group 一换，旧容器里的手动 Key、显示偏好、警戒配置就都读不到了，
    /// 所以首次启动时把它们搬过来（见 migrateFromLegacyGroupIfNeeded）。
    static let legacyIdentifier = "D35P9V7J8X.group.ApiUsageShow"
    private static let legacyFolderName = "ApiUsageShow"
    private static let legacyMigrationFlag = "quotaBar.legacyContainerMigrated"

    /// 容器内数据目录（不存在时创建）。App 未沙箱且带 App Group entitlement，
    /// 与沙箱化的 widget 解析到同一个 ~/Library/Group Containers/<id>/ 路径。
    static var dataDirectory: URL {
        let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier)
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Group Containers/\(identifier)", isDirectory: true)
        let directory = container.appendingPathComponent("Library/Application Support/QuotaBar", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// 一次性把旧容器的数据搬进新容器。只在 App 侧调用。
    ///
    /// 注意：必须用 containerURL(forSecurityApplicationGroupIdentifier:) 拿旧容器，
    /// 不能拼 ~/Library/Group Containers/<id> —— 没有对应 entitlement 时那条路径会被 TCC 拒绝，
    /// 迁移会静默失败。App 的 entitlements 因此临时同时声明新旧两个组。
    static func migrateFromLegacyGroupIfNeeded() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: legacyMigrationFlag) else { return }

        guard let legacyRoot = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: legacyIdentifier) else {
            // 拿不到旧组（已移除该 entitlement 或全新安装）→ 没有可迁移的东西
            defaults.set(true, forKey: legacyMigrationFlag)
            return
        }
        let legacyDirectory = legacyRoot
            .appendingPathComponent("Library/Application Support/\(legacyFolderName)", isDirectory: true)

        guard let files = try? FileManager.default.contentsOfDirectory(
            at: legacyDirectory, includingPropertiesForKeys: nil) else {
            defaults.set(true, forKey: legacyMigrationFlag)
            return
        }

        let destination = dataDirectory
        var copied: [String] = []
        for source in files {
            let target = destination.appendingPathComponent(source.lastPathComponent)
            guard !FileManager.default.fileExists(atPath: target.path) else { continue }
            guard (try? FileManager.default.copyItem(at: source, to: target)) != nil else { continue }
            copied.append(source.lastPathComponent)
            // 凭据文件保持 0600，别因为复制放宽了权限
            do {
                try FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                      ofItemAtPath: target.path)
            } catch {
                NSLog("QuotaBar: 迁移后收紧 %@ 权限为 0600 失败: %@",
                      target.path, error.localizedDescription)
            }
        }

        if !copied.isEmpty {
            NSLog("QuotaBar: migrated %d file(s) from legacy App Group: %@",
                  copied.count, copied.joined(separator: ", "))
        }
        defaults.set(true, forKey: legacyMigrationFlag)
    }
}

/// 最近一次成功查询的快照（App 与 widget 扩展共用同一文件，位于 App Group 容器）
enum SnapshotCache {
    static var fileURL: URL { AppGroup.dataDirectory.appendingPathComponent("snapshot.json") }

    /// 快照写盘后的回调（由 App / Widget 入口注入，用于把额度样本写入每日账本；不在此文件硬耦合）
    static var onSaved: (([ProviderUsage]) -> Void)? = nil

    static func save(_ usages: [ProviderUsage]) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data: Data
        do {
            data = try encoder.encode(usages)
        } catch {
            // 编码失败（如非有限数值）不能静默：至少留下日志，便于定位陈旧快照
            NSLog("QuotaBar: 快照编码失败，本次不更新: %@", error.localizedDescription)
            return
        }
        SecureFile.write(data, to: fileURL)
        onSaved?(usages)
    }

    static func load() -> [ProviderUsage]? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode([ProviderUsage].self, from: data)
    }
}
