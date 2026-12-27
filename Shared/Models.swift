import Foundation

/// 单个用量窗口（火山的多窗口 / 智谱的 5 小时与每周窗口共用）
struct QuotaWindow: Codable, Hashable, Identifiable {
    static let fiveHour = "5小时"
    static let weekly = "7天"
    static let monthly = "月"
    /// 不固定周期的「额度」档（小米 MiMo Token Plan 有月付也有年付，冒充「月」会误导）
    static let credits = "额度"

    var name: String
    var percent: Double
    var used: Double? = nil
    var total: Double? = nil
    var unit: String? = nil
    var resetTime: Date? = nil
    /// 厂商直接返回的剩余值（智谱 limits[].remaining），优先于 total - used
    var remainingOverride: Double? = nil

    var id: String { name }

    /// 剩余额度：优先厂商 remaining，否则 total - used（火山仅给百分比时为 nil）
    var remaining: Double? {
        if let remainingOverride { return remainingOverride }
        guard let used, let total, total >= used else { return nil }
        return total - used
    }

    /// 展示排序：5小时 → 7天 → 月 → 额度
    var displayOrder: Int {
        switch name {
        case Self.fiveHour: return 0
        case Self.weekly: return 1
        case Self.monthly: return 2
        case Self.credits: return 3
        default: return 4
        }
    }

    /// 菜单栏等窄空间用的短名：5h / 周 / 月 / 额度
    var shortName: String {
        switch name {
        case Self.fiveHour: return "5h"
        case Self.weekly: return "周"
        case Self.monthly: return "月"
        case Self.credits: return "额度"
        default: return name
        }
    }
}

enum ProviderKind: String, Codable, CaseIterable {
    case volcengine
    case zhipu
    case deepseek
    /// OpenCode Go 订阅（opencode.ai/zen/go，sk- Key）
    case openCodeGo = "opencode-go"
    /// CommandCode 套餐（GOAT / Pro / Max…，走官方 CLI 的 /alpha 私有路由）
    case commandCode = "commandcode"
    /// Kimi For Coding（api.kimi.com/coding，Bearer Key）
    case kimi
    /// MiniMax Coding Plan（api.minimaxi.com / api.minimax.io）
    case miniMax = "minimax"
    /// ZenMux（zenmux.ai，base_url 本身就是额度端点）
    case zenMux = "zenmux"
    /// Ollama Cloud（ollama.com/api/balance，Bearer Key）
    case ollamaCloud = "ollama-cloud"
    /// 小米 MiMo Token Plan（token-plan-cn.xiaomimimo.com，tp- 专属 Key）
    case mimoTokenPlan = "mimo-token-plan"
    /// 小米 MiMo 按量付费余额（api.xiaomimimo.com，sk- 专属 Key；与 Token Plan 是两套凭据）
    case mimoBalance = "mimo-balance"

    var displayName: String {
        switch self {
        case .volcengine: return "火山方舟"
        case .zhipu: return "智谱 GLM"
        case .deepseek: return "DeepSeek"
        case .openCodeGo: return "OpenCode Go"
        case .commandCode: return "CommandCode"
        case .kimi: return "Kimi For Coding"
        case .miniMax: return "MiniMax"
        case .zenMux: return "ZenMux"
        case .ollamaCloud: return "Ollama Cloud"
        case .mimoTokenPlan: return "小米 MiMo"
        case .mimoBalance: return "小米 MiMo 余额"
        }
    }

    var consoleURL: String {
        switch self {
        case .volcengine: return "https://console.volcengine.com/ark"
        case .zhipu: return "https://open.bigmodel.cn/finance"
        case .deepseek: return "https://platform.deepseek.com/top_up"
        case .openCodeGo: return "https://opencode.ai/console"
        case .commandCode: return "https://commandcode.ai/studio"
        case .kimi: return "https://platform.moonshot.cn/console"
        case .miniMax: return "https://platform.minimaxi.com/user-center/payment"
        case .zenMux: return "https://zenmux.ai/platform"
        case .ollamaCloud: return "https://ollama.com/settings/keys"
        case .mimoTokenPlan: return "https://platform.xiaomimimo.com/#/console/plan-manage"
        case .mimoBalance: return "https://platform.xiaomimimo.com/#/console/balance"
        }
    }

    /// 该 provider 是否用「窗口使用率」评判（余额型 provider 不参与百分比警戒）
    var isWindowBased: Bool {
        switch self {
        case .deepseek, .mimoBalance: return false
        default: return true
        }
    }

    /// 展示与遍历的稳定顺序（纯数据层，不依赖 SwiftUI，便于脚本单独编译校验）
    static var displayOrder: [ProviderKind] {
        [.volcengine, .zhipu, .kimi, .miniMax, .zenMux,
         .openCodeGo, .commandCode, .ollamaCloud, .mimoTokenPlan, .mimoBalance, .deepseek]
    }
}


/// 一个 provider 的查询结果（成功或失败都可渲染）
struct ProviderUsage: Codable, Identifiable, Hashable {
    var kind: ProviderKind
    var ok: Bool
    var queryDate: Date = Date()
    /// 窗口型指标（火山 / 智谱 / CommandCode 等）。顺序由各解析器决定（多为周期顺序 5h→周→月），
    /// 不保证按使用率排序；要取「最紧张的一档」用 `primaryWindow`，要周期顺序展示用 `windowsInDisplayOrder`。
    var windows: [QuotaWindow] = []
    var subtitle: String? = nil
    /// 余额型指标（DeepSeek）
    var balance: Double? = nil
    /// 余额单位（CommandCode 套餐余额是 credits，不是 USD）；有值时余额文案不用货币符号
    var balanceUnit: String? = nil
    /// 额外充值/赠送的付费额度（CommandCode purchased + free）。不随套餐周期重置，
    /// 与套餐月度额度分开统计；不放进 `windows`，否则 percent=0 会在菜单栏显示成「付费 0%」。
    var paidBalance: Double? = nil
    var currency: String? = nil
    var isAvailable: Bool? = nil
    var errorMessage: String? = nil

    var id: String { kind.rawValue }

    /// 展示顺序的窗口列表（数据层按使用率排序供主窗口选择，展示按窗口周期固定排序）
    var windowsInDisplayOrder: [QuotaWindow] {
        windows.sorted { $0.displayOrder < $1.displayOrder }
    }
}

/// 从 dotenv 文件按变量名取值（cc-switch 的 `key_env` 只存变量名，真值在用户环境里）。
/// 依次尝试：进程环境 → ~/.hermes/.env → ~/.env → ~/.config/api-usage-show/.env。
enum DotEnv {
    static let candidatePaths: [String] = [
        ".hermes/.env",
        ".env",
        ".config/api-usage-show/.env",
        ".cc-switch/.env",
    ]

    private static var cache: [String: [String: String]] = [:]

    static func lookup(_ name: String) -> String? {
        if let value = ProcessInfo.processInfo.environment[name], !value.isEmpty { return value }
        for path in candidatePaths {
            let values = load(path)
            if let value = values[name], !value.isEmpty { return value }
        }
        return nil
    }

    /// 极简 dotenv 解析：KEY=VALUE，支持 # 注释、export 前缀、成对引号；不处理多行转义
    private static func load(_ relativePath: String) -> [String: String] {
        if let cached = cache[relativePath] { return cached }
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(relativePath)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            cache[relativePath] = [:]
            return [:]
        }
        var values: [String: String] = [:]
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            var trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            if trimmed.hasPrefix("export ") { trimmed = String(trimmed.dropFirst(7)).trimmingCharacters(in: .whitespaces) }
            guard let separator = trimmed.firstIndex(of: "=") else { continue }
            let key = String(trimmed[trimmed.startIndex..<separator]).trimmingCharacters(in: .whitespaces)
            var value = String(trimmed[trimmed.index(after: separator)...]).trimmingCharacters(in: .whitespaces)
            if value.count >= 2, let first = value.first, let last = value.last,
               (first == "\"" && last == "\"") || (first == "'" && last == "'") {
                value = String(value.dropFirst().dropLast())
            }
            if let comment = value.range(of: " #"), value.hasPrefix("\"") == false {
                value = String(value[value.startIndex..<comment.lowerBound]).trimmingCharacters(in: .whitespaces)
            }
            if !key.isEmpty { values[key] = value }
        }
        cache[relativePath] = values
        return values
    }
}

/// 从 cc-switch 数据库识别出的查询凭据（不落日志；App 导出到 App Group 容器供沙箱化 widget 读取）
struct ProviderCredentials: Codable {
    var kind: ProviderKind
    var sourceName: String
    var accessKey: String? = nil
    var secretKey: String? = nil
    var region: String? = nil
    var apiKey: String? = nil
    var baseUrl: String? = nil
    var bearerToken: String? = nil

    var keyDescription: String {
        switch kind {
        case .volcengine: return "AK \(accessKey == nil ? "✗" : "✓") / SK \(secretKey == nil ? "✗" : "✓")"
        case .zhipu: return "apiKey \(apiKey == nil ? "✗" : "✓")"
        case .deepseek: return "token \(bearerToken == nil ? "✗" : "✓")"
        case .openCodeGo, .commandCode, .kimi, .miniMax, .ollamaCloud, .mimoTokenPlan, .mimoBalance:
            return "apiKey \(apiKey == nil ? "✗" : "✓")"
        case .zenMux: return "apiKey \(apiKey == nil ? "✗" : "✓") / baseUrl \(baseUrl == nil ? "✗" : "✓")"
        }
    }

    var isComplete: Bool {
        switch kind {
        case .volcengine: return accessKey != nil && secretKey != nil
        case .zhipu: return apiKey != nil
        case .deepseek: return bearerToken != nil
        case .openCodeGo, .commandCode, .kimi, .miniMax, .ollamaCloud, .mimoTokenPlan, .mimoBalance:
            return apiKey != nil
        case .zenMux: return apiKey != nil && baseUrl != nil
        }
    }
}

/// 宽容的 JSON 字段提取（各厂商响应字段存在别名/类型差异）
enum JSONUtil {
    static func string(_ dict: [String: Any], _ keys: String...) -> String? {
        for key in keys {
            if let value = dict[key] as? String, !value.isEmpty { return value }
        }
        return nil
    }

    static func double(_ dict: [String: Any], _ keys: String...) -> Double? {
        for key in keys {
            if let number = dict[key] as? NSNumber, number.doubleValue.isFinite {
                return number.doubleValue
            }
            if let number = dict[key] as? Double, number.isFinite { return number }
            if let number = dict[key] as? Int { return Double(number) }
            if let text = dict[key] as? String, let number = Double(text), number.isFinite {
                return number
            }
        }
        return nil
    }

    static func int(_ dict: [String: Any], _ keys: String...) -> Int? {
        for key in keys {
            if let number = dict[key] as? NSNumber { return number.intValue }
            if let number = dict[key] as? Int { return number }
            if let text = dict[key] as? String, let number = Int(text) { return number }
        }
        return nil
    }

    static func bool(_ dict: [String: Any], _ key: String) -> Bool? {
        if let value = dict[key] as? Bool { return value }
        if let number = dict[key] as? NSNumber { return number.boolValue }
        if let text = dict[key] as? String {
            if text == "1" || text.lowercased() == "true" { return true }
            if text == "0" || text.lowercased() == "false" { return false }
        }
        return nil
    }

    /// 时间戳秒/毫秒自适应，或 ISO8601 字符串
    static func date(_ dict: [String: Any], _ keys: String...) -> Date? {
        let formatterNoFraction = ISO8601DateFormatter()
        let formatterFraction = ISO8601DateFormatter()
        formatterFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        for key in keys {
            guard let raw = dict[key] else { continue }
            var seconds: Double?
            if let number = raw as? NSNumber {
                seconds = number.doubleValue
            } else if let text = raw as? String {
                if let parsed = Double(text) {
                    seconds = parsed
                } else if let parsed = formatterFraction.date(from: text) ?? formatterNoFraction.date(from: text) {
                    return parsed
                }
            }
            if let seconds, seconds.isFinite, seconds > 0, seconds < 253_402_300_800 {
                return seconds < 100_000_000_000
                    ? Date(timeIntervalSince1970: seconds)
                    : Date(timeIntervalSince1970: seconds / 1000)
            }
        }
        return nil
    }
}
