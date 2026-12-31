import Foundation

// MARK: - Token 计数

/// 与 Hermes `CanonicalUsage` 对齐：prompt = uncachedInput + cacheRead + cacheWrite，
/// total = prompt + output（reasoning 是 output 的子集/说明项，不重复相加）。
struct DailyTokenTotals: Codable, Hashable {
    var uncachedInput: Int64 = 0
    var cacheRead: Int64 = 0
    var cacheWrite: Int64 = 0
    var output: Int64 = 0
    var reasoning: Int64 = 0
    var calls: Int64 = 0

    init(uncachedInput: Int64 = 0, cacheRead: Int64 = 0, cacheWrite: Int64 = 0,
         output: Int64 = 0, reasoning: Int64 = 0, calls: Int64 = 0) {
        self.uncachedInput = uncachedInput
        self.cacheRead = cacheRead
        self.cacheWrite = cacheWrite
        self.output = output
        self.reasoning = reasoning
        self.calls = calls
    }

    var promptTokens: Int64 { uncachedInput + cacheRead + cacheWrite }
    var totalTokens: Int64 { promptTokens + output }
    var cacheHitRate: Double { promptTokens > 0 ? Double(cacheRead) / Double(promptTokens) : 0 }

    var isZero: Bool {
        uncachedInput == 0 && cacheRead == 0 && cacheWrite == 0 && output == 0 && reasoning == 0 && calls == 0
    }

    static func + (lhs: Self, rhs: Self) -> Self {
        Self(uncachedInput: lhs.uncachedInput + rhs.uncachedInput,
             cacheRead: lhs.cacheRead + rhs.cacheRead,
             cacheWrite: lhs.cacheWrite + rhs.cacheWrite,
             output: lhs.output + rhs.output,
             reasoning: lhs.reasoning + rhs.reasoning,
             calls: lhs.calls + rhs.calls)
    }

    static func += (lhs: inout Self, rhs: Self) { lhs = lhs + rhs }

    func scaled(by factor: Double) -> Self {
        func s(_ v: Int64) -> Int64 { max(0, Int64((Double(v) * factor).rounded())) }
        return Self(uncachedInput: s(uncachedInput), cacheRead: s(cacheRead), cacheWrite: s(cacheWrite),
                    output: s(output), reasoning: s(reasoning), calls: s(calls))
    }

    func subtractingClamped(_ other: Self) -> Self {
        Self(uncachedInput: max(0, uncachedInput - other.uncachedInput),
             cacheRead: max(0, cacheRead - other.cacheRead),
             cacheWrite: max(0, cacheWrite - other.cacheWrite),
             output: max(0, output - other.output),
             reasoning: max(0, reasoning - other.reasoning),
             calls: max(0, calls - other.calls))
    }
}

enum UsageFormat {
    static func tokens(_ n: Int64) -> String {
        n.formatted(.number.grouping(.automatic))
    }

    static func compactTokens(_ n: Int64) -> String {
        let v = Double(n)
        if abs(v) >= 100_000_000 { return String(format: "%.2f亿", v / 100_000_000) }
        if abs(v) >= 1_000_000 { return String(format: "%.0f万", v / 10_000) }
        if abs(v) >= 10_000 { return String(format: "%.1f万", v / 10_000) }
        return tokens(n)
    }

    static func credits(_ v: Double) -> String {
        v.formatted(.number.precision(.fractionLength(0...2)))
    }

    static func percent(_ fraction: Double) -> String {
        (fraction * 100).formatted(.number.precision(.fractionLength(1))) + "%"
    }

    static func dayKey(_ date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    static func parseDay(_ s: String, calendar: Calendar = .current) -> Date? {
        let parts = s.split(separator: "-")
        guard parts.count == 3, let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]) else { return nil }
        var comps = DateComponents()
        comps.year = y; comps.month = m; comps.day = d
        comps.timeZone = calendar.timeZone
        guard let date = calendar.date(from: comps) else { return nil }
        return calendar.startOfDay(for: date)
    }

    /// 日期可读标签，如「12月30日 周二」
    static func friendlyDay(_ day: String, calendar: Calendar = .current) -> String {
        guard let date = parseDay(day, calendar: calendar) else { return day }
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.timeZone = calendar.timeZone
        f.dateFormat = "M月d日 EEE"
        return f.string(from: date)
    }

    static func shortMD(_ day: String) -> String {
        let parts = day.split(separator: "-")
        return parts.count == 3 ? "\(parts[1])-\(parts[2])" : day
    }

    static func weekdayShort(_ date: Date, calendar: Calendar = .current) -> String {
        let names = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]
        let idx = calendar.component(.weekday, from: date)
        return (1...7).contains(idx) ? names[idx - 1] : ""
    }
}

// MARK: - 供应商归属

struct ProviderAttribution: Hashable {
    var key: String
    var displayName: String
    var kind: ProviderKind?
    var isLocal: Bool

    static func knownDisplayName(for key: String) -> String {
        if let kind = ProviderKind(rawValue: key) { return kind.displayName }
        switch key {
        case "bailian": return "阿里云百炼"
        case "openrouter": return "OpenRouter"
        case "unknown": return "未标明渠道"
        default:
            if key.hasPrefix("host:") { return String(key.dropFirst(5)) }
            if key.hasPrefix("local-") { return key }
            return key
        }
    }

    static func attribute(billingProvider: String, baseURL: String, model: String) -> ProviderAttribution {
        let p = billingProvider.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let trimmedBase = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = URL(string: trimmedBase)
        let h = (url?.host ?? "").lowercased()
        let port = url?.port
        let m = model.lowercased()

        func cloud(_ kind: ProviderKind) -> ProviderAttribution {
            ProviderAttribution(key: kind.rawValue, displayName: kind.displayName, kind: kind, isLocal: false)
        }

        // 1. 本地 / 内网推理优先判定（绝不混入云端供应商额度）
        let isLoopback = h == "127.0.0.1" || h == "localhost" || h == "::1" || h == "0.0.0.0"
        let isPrivateIP: Bool = {
            if h.hasPrefix("192.168.") || h.hasPrefix("10.") { return true }
            if h.hasPrefix("172."), let second = Int(h.split(separator: ".").dropFirst().first ?? ""), (16...31).contains(second) {
                return true
            }
            if h.hasPrefix("100."), let second = Int(h.split(separator: ".").dropFirst().first ?? ""), (64...127).contains(second) {
                return true // Tailscale CGNAT 段
            }
            return false
        }()
        let isNamedLocalHost = !h.isEmpty && !h.contains(".") && (port != nil || h.contains("strata") || h.contains("ollama") || h.contains("lmstudio"))
        let localLLMPort = port.map { [1234, 11434, 47832].contains($0) } ?? false

        if isLoopback || isPrivateIP || h.hasSuffix(".ts.net") || (isNamedLocalHost && localLLMPort) || (isNamedLocalHost && h.contains("strata")) {
            if port == 47832 || h.contains("strata") || m.contains("iq3_s") {
                return ProviderAttribution(key: "local-strata", displayName: "本地推理 · Strata", kind: nil, isLocal: true)
            }
            if port == 11434 || p.contains("ollama") {
                return ProviderAttribution(key: "local-ollama", displayName: "本地推理 · Ollama", kind: nil, isLocal: true)
            }
            if port == 1234 || p.contains("lmstudio") || p.contains("lm-studio") {
                return ProviderAttribution(key: "local-lmstudio", displayName: "本地推理 · LM Studio", kind: nil, isLocal: true)
            }
            return ProviderAttribution(key: "local-other", displayName: "本地/内网推理 (\(h.isEmpty ? "localhost" : h))", kind: nil, isLocal: true)
        }

        // 2. 云端按 baseURL host 优先（model 名与 provider 别名都可能误导，例如 model=deepseek/... 走 CommandCode）
        func hostIs(_ suffixes: [String]) -> Bool {
            suffixes.contains { h == $0 || h.hasSuffix("." + $0) || (suffixes.count == 1 && h.contains($0)) }
        }
        if !h.isEmpty {
            if hostIs(["volces.com"]) || h.contains("volcengine") { return cloud(.volcengine) }
            if h.contains("commandcode.ai") { return cloud(.commandCode) }
            if hostIs(["opencode.ai"]) { return cloud(.openCodeGo) }
            if hostIs(["deepseek.com"]) { return cloud(.deepseek) }
            if hostIs(["bigmodel.cn", "z.ai"]) { return cloud(.zhipu) }
            if hostIs(["kimi.com", "moonshot.cn", "moonshot.ai"]) { return cloud(.kimi) }
            if h.contains("minimax") { return cloud(.miniMax) }
            if hostIs(["zenmux.ai"]) || h.contains("zenmux") { return cloud(.zenMux) }
            if hostIs(["ollama.com"]) { return cloud(.ollamaCloud) }
            if h.contains("xiaomimimo.com") { return cloud(.mimoTokenPlan) }
            if hostIs(["aliyuncs.com"]) || h.contains("dashscope") {
                return ProviderAttribution(key: "bailian", displayName: "阿里云百炼", kind: nil, isLocal: false)
            }
            if hostIs(["openrouter.ai"]) {
                return ProviderAttribution(key: "openrouter", displayName: "OpenRouter", kind: nil, isLocal: false)
            }
        }

        // 3. host 未命中已知厂商时，用明确的 provider 名（custom/空 不拿来猜厂商）
        let genericNames: Set<String> = ["", "custom", "openai", "openai-compatible", "unknown"]
        if !genericNames.contains(p) {
            if p.contains("commandcode") || p.contains("command_code") || p.contains("command-code") { return cloud(.commandCode) }
            if p.contains("volc") || p == "ark" || p == "ark-coding-plan" { return cloud(.volcengine) }
            if p.contains("opencode") { return cloud(.openCodeGo) }
            if p == "deepseek" { return cloud(.deepseek) }
            if p.contains("zhipu") || p.contains("bigmodel") || p == "glm" { return cloud(.zhipu) }
            if p == "kimi" || p == "moonshot" { return cloud(.kimi) }
            if p.contains("minimax") { return cloud(.miniMax) }
            if p.contains("zenmux") { return cloud(.zenMux) }
            if p.contains("ollama") { return cloud(.ollamaCloud) }
            if p.contains("mimo") { return cloud(.mimoTokenPlan) }
            if p.contains("bailian") || p.contains("dashscope") {
                return ProviderAttribution(key: "bailian", displayName: "阿里云百炼", kind: nil, isLocal: false)
            }
        }

        // 4. 其他真实网关：如实显示 host，不冒充官方供应商
        if !h.isEmpty {
            return ProviderAttribution(key: "host:\(h)", displayName: h, kind: nil, isLocal: false)
        }
        return ProviderAttribution(key: "unknown", displayName: "未标明渠道", kind: nil, isLocal: false)
    }
}

// MARK: - 切片模型

struct ModelUsageSlice: Identifiable, Hashable {
    var model: String
    var totals: DailyTokenTotals
    var id: String { model }
}

struct SessionUsageSlice: Identifiable, Hashable {
    var sessionID: String
    var title: String
    var source: String
    var model: String
    var totals: DailyTokenTotals

    var id: String { sessionID + "|" + model }

    var displayTitle: String {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { return t }
        return sourceLabel + "会话 " + String(sessionID.suffix(6))
    }

    var sourceLabel: String {
        switch source {
        case "cron": return "定时任务"
        case "feishu": return "飞书"
        case "gui", "local", "desktop": return "桌面"
        case "cli": return "终端"
        case "subagent", "delegation": return "子代理"
        default: return source.isEmpty ? "未知来源" : source
        }
    }
}

struct TaskUsageSlice: Identifiable, Hashable {
    var task: String
    var totals: DailyTokenTotals
    var id: String { task }

    var displayName: String {
        switch task {
        case "": return "主对话"
        case "compression": return "上下文压缩"
        case "background_review": return "后台审查"
        case "approval": return "工具审批"
        case "title_generation": return "标题生成"
        case "prompt_suggestion": return "提示词建议"
        case "vision": return "视觉识别"
        default: return task
        }
    }
}

// MARK: - 额度差值

struct QuotaSample: Hashable {
    var ts: Date
    var providerKey: String
    var windowName: String
    var percent: Double
    var used: Double? = nil
    var total: Double? = nil
    var unit: String? = nil
    var resetTime: Date? = nil
    var balance: Double? = nil
    var balanceUnit: String? = nil
    var currency: String? = nil
}

struct DailyQuotaDelta: Identifiable, Hashable {
    var windowName: String
    var label: String
    var amount: Double
    var unit: String
    /// 已用百分点增量（例如 1.8 表示 +1.8 个百分点）
    var percentDelta: Double? = nil
    var samplePairs: Int = 0

    var id: String { windowName }

    var caption: String {
        if unit == "%" || percentDelta == nil || windowName == "balance" {
            return "+\(UsageFormat.credits(amount)) \(unit == "%" ? "个百分点" : (unit.isEmpty ? "" : unit))".trimmingCharacters(in: .whitespaces)
        }
        if let pct = percentDelta {
            return "+\(UsageFormat.credits(amount)) \(unit)（+\(UsageFormat.credits(pct)) 个百分点）"
        }
        return "+\(UsageFormat.credits(amount)) \(unit)"
    }
}

enum QuotaDeltaCalculator {
    /// 从快照序列算目标自然日 `[dayStart, dayEnd)` 的额度消耗：
    /// - 余额型：只累计余额下降（充值忽略），区间跨天按重叠秒数分摊
    /// - 固定窗口（7天/月等）：只累计同一 resetTime 内的正向 used / percent 增量；5小时滑动窗口不参与，避免回落失真
    static func compute(samples: [QuotaSample], dayStart: Date, dayEnd: Date) -> [DailyQuotaDelta] {
        var byWindow: [String: [QuotaSample]] = [:]
        for s in samples where s.windowName != QuotaWindow.fiveHour {
            byWindow[s.windowName, default: []].append(s)
        }

        struct Acc { var amount = 0.0; var pct = 0.0; var hasPct = false; var unit = ""; var pairs = 0 }
        var accs: [String: Acc] = [:]

        for (windowName, list) in byWindow {
            let sorted = list.sorted { $0.ts < $1.ts }
            guard sorted.count >= 2 else { continue }
            for i in 0..<(sorted.count - 1) {
                let a = sorted[i], b = sorted[i + 1]
                let dur = b.ts.timeIntervalSince(a.ts)
                guard dur > 1 else { continue }
                let ovStart = max(a.ts, dayStart), ovEnd = min(b.ts, dayEnd)
                guard ovEnd > ovStart else { continue }
                let frac = ovEnd.timeIntervalSince(ovStart) / dur

                if windowName == "balance" {
                    guard let ba = a.balance, let bb = b.balance else { continue }
                    let drop = ba - bb
                    guard drop > 0 else { continue }
                    var acc = accs[windowName] ?? Acc()
                    acc.amount += drop * frac
                    acc.unit = b.balanceUnit ?? b.currency ?? a.balanceUnit ?? a.currency ?? ""
                    acc.pairs += 1
                    accs[windowName] = acc
                    continue
                }

                // 固定窗口：resetTime 必须一致（都非空且相差 < 1s，或都为空且间隔 ≤3 小时）
                let sameReset: Bool = {
                    switch (a.resetTime, b.resetTime) {
                    case let (ra?, rb?): return abs(ra.timeIntervalSince(rb)) < 1
                    case (nil, nil): return dur <= 3 * 3600
                    default: return false
                    }
                }()
                guard sameReset else { continue }

                if let ua = a.used, let ub = b.used {
                    let d = ub - ua
                    let total = b.total ?? a.total
                    guard d > 0, total == nil || d <= (total ?? 0) * 1.2 else { continue }
                    var acc = accs[windowName] ?? Acc()
                    acc.amount += d * frac
                    acc.unit = b.unit ?? a.unit ?? ""
                    if let total, total > 0 {
                        acc.pct += (d / total * 100) * frac
                        acc.hasPct = true
                    }
                    acc.pairs += 1
                    accs[windowName] = acc
                } else {
                    let dp = b.percent - a.percent
                    guard dp > 0, dp <= 50 else { continue }
                    var acc = accs[windowName] ?? Acc()
                    acc.amount += dp * frac
                    acc.pct += dp * frac
                    acc.hasPct = true
                    acc.unit = "%"
                    acc.pairs += 1
                    accs[windowName] = acc
                }
            }
        }

        func order(_ name: String) -> Int {
            switch name {
            case QuotaWindow.monthly, QuotaWindow.credits: return 0
            case QuotaWindow.weekly: return 1
            case "balance": return 2
            default: return 3
            }
        }

        return accs.compactMap { name, acc -> DailyQuotaDelta? in
            guard acc.pairs > 0, acc.amount > 0 else { return nil }
            let label: String
            switch name {
            case "balance": label = "余额变化"
            case QuotaWindow.credits: label = "额度窗口"
            default: label = "\(name)窗口"
            }
            let outUnit = acc.unit.isEmpty ? "%" : acc.unit
            return DailyQuotaDelta(windowName: name, label: label, amount: acc.amount,
                                   unit: outUnit, percentDelta: acc.hasPct ? acc.pct : (outUnit == "%" ? acc.amount : nil),
                                   samplePairs: acc.pairs)
        }
        .sorted { lhs, rhs in
            let o1 = order(lhs.windowName), o2 = order(rhs.windowName)
            return o1 != o2 ? o1 < o2 : lhs.windowName < rhs.windowName
        }
    }
}

// MARK: - CommandCode 官方日汇总

struct CommandCodeCum: Equatable {
    var inputTokens: Int64
    var outputTokens: Int64
    var costCredits: Double
    var requests: Int64
    var monthlyCredits: Double
    var purchasedCredits: Double
    var freeCredits: Double
}

enum CommandCodeSummaryError: Error, LocalizedError {
    case invalidResponse(String)
    var errorDescription: String? {
        switch self {
        case .invalidResponse(let m): return m
        }
    }
}

struct OfficialDailySummary: Codable, Hashable {
    var inputTokens: Int64
    var outputTokens: Int64
    var costCredits: Double
    var requests: Int64
    var monthlyCredits: Double
    var purchasedCredits: Double
    var freeCredits: Double
    var isFinal: Bool

    var totalTokens: Int64 { inputTokens + outputTokens }
}

enum CommandCodeDailyMath {
    /// summary?since=B 返回的是 [B, now] 的累计值。本地日 [D, D+1) 的量 = cum(D) - cum(D+1)。
    /// 今天（laterCum = nil）直接取今日零点以来的累计值，避免相减窗口误差。
    static func dayUsage(earlierCum: CommandCodeCum, laterCum: CommandCodeCum?, isFinal: Bool) -> OfficialDailySummary {
        func subI(_ a: Int64, _ b: Int64) -> Int64 { max(0, a - b) }
        func subD(_ a: Double, _ b: Double) -> Double { max(0, a - b) }
        guard let later = laterCum else {
            return OfficialDailySummary(
                inputTokens: max(0, earlierCum.inputTokens), outputTokens: max(0, earlierCum.outputTokens),
                costCredits: max(0, earlierCum.costCredits), requests: max(0, earlierCum.requests),
                monthlyCredits: max(0, earlierCum.monthlyCredits), purchasedCredits: max(0, earlierCum.purchasedCredits),
                freeCredits: max(0, earlierCum.freeCredits), isFinal: isFinal)
        }
        return OfficialDailySummary(
            inputTokens: subI(earlierCum.inputTokens, later.inputTokens),
            outputTokens: subI(earlierCum.outputTokens, later.outputTokens),
            costCredits: subD(earlierCum.costCredits, later.costCredits),
            requests: subI(earlierCum.requests, later.requests),
            monthlyCredits: subD(earlierCum.monthlyCredits, later.monthlyCredits),
            purchasedCredits: subD(earlierCum.purchasedCredits, later.purchasedCredits),
            freeCredits: subD(earlierCum.freeCredits, later.freeCredits),
            isFinal: isFinal)
    }

    static func parseSummary(_ json: [String: Any]) throws -> CommandCodeCum {
        if JSONUtil.bool(json, "success") == false {
            throw CommandCodeSummaryError.invalidResponse(JSONUtil.string(json, "message") ?? "success=false")
        }
        if let err = json["error"] {
            throw CommandCodeSummaryError.invalidResponse("接口返回 error: \(String(describing: err).prefix(80))")
        }
        guard let input = JSONUtil.double(json, "totalTokensIn"),
              let output = JSONUtil.double(json, "totalTokensOut"),
              let cost = JSONUtil.double(json, "totalCost") else {
            throw CommandCodeSummaryError.invalidResponse("usage/summary 缺少 totalTokensIn/totalTokensOut/totalCost")
        }
        return CommandCodeCum(
            inputTokens: Int64(max(0, input)), outputTokens: Int64(max(0, output)), costCredits: max(0, cost),
            requests: Int64(max(0, JSONUtil.double(json, "totalCount") ?? 0)),
            monthlyCredits: max(0, JSONUtil.double(json, "totalMonthlyCredits") ?? 0),
            purchasedCredits: max(0, JSONUtil.double(json, "totalPurchasedCredits") ?? 0),
            freeCredits: max(0, JSONUtil.double(json, "totalFreeCredits") ?? 0))
    }
}

// MARK: - 洞察与优化建议

struct UsageInsight: Identifiable, Hashable {
    enum Level: String { case good, info, warn }
    var id: String
    var level: Level
    var title: String
    var detail: String
}

enum TokenInsights {
    static func evaluate(_ p: DailyProviderUsage) -> [UsageInsight] {
        var out: [UsageInsight] = []
        let t = p.tokens
        let localTotal = t.totalTokens
        let officialTotal = p.official?.totalTokens ?? 0

        // 1. 官方/额度有消耗但本机 Hermes 无明细 → 其他客户端/设备在用
        if localTotal == 0, officialTotal > 0 || p.quotaDeltas.contains(where: { $0.amount > 0 }) {
            out.append(UsageInsight(
                id: "external_usage", level: .info,
                title: "消耗主要来自本机 Hermes 之外",
                detail: "账户额度/token 在消耗，但本机 Hermes 未记录到对应调用：可能是 Claude Code、Codex、DSH、ZCode 或另一台电脑在共用这把 Key。备注里记下当时用的工具，方便判断是否需要分流。"))
        }

        // 2. 缓存命中率
        if t.promptTokens >= 50_000 {
            if t.cacheHitRate >= 0.85 {
                out.append(UsageInsight(
                    id: "healthy_cache", level: .good,
                    title: "缓存命中率良好（\(UsageFormat.percent(t.cacheHitRate))）",
                    detail: "大部分上下文命中了缓存读取，重算成本被摊薄。保持同一供应商/模型连续对话、少改前缀可继续保持。"))
            } else if t.cacheHitRate < 0.60 {
                out.append(UsageInsight(
                    id: "low_cache", level: .warn,
                    title: "缓存命中率偏低（仅 \(UsageFormat.percent(t.cacheHitRate))）",
                    detail: "未缓存输入达 \(UsageFormat.compactTokens(t.uncachedInput)) token。频繁切换模型/渠道、变动系统提示词或 MCP 工具列表都会让前缀缓存失效。建议固定主力模型，把易变内容放在对话末尾。"))
            }
        }

        // 3. 上下文膨胀（平均单次输入过大）
        if t.calls > 0 {
            let avgPrompt = Double(t.promptTokens) / Double(t.calls)
            if avgPrompt >= 80_000 {
                out.append(UsageInsight(
                    id: "large_context", level: .warn,
                    title: "平均单次请求携带 \(String(format: "%.1f", avgPrompt / 10_000)) 万输入 token",
                    detail: "长会话每轮都背着大量历史。建议阶段性 /compact 或另开干净会话；大文件/长日志先用脚本过滤提取关键段落再贴入。"))
            }
        }

        // 4. 辅助任务占比（压缩 / 后台审查 / 审批 / 标题等）
        if localTotal > 0 {
            let auxSlices = p.tasks.filter { !$0.task.isEmpty }
            let auxTokens = auxSlices.reduce(Int64(0)) { $0 + $1.totals.totalTokens }
            let ratio = Double(auxTokens) / Double(localTotal)
            if ratio >= 0.20 {
                let names = auxSlices.prefix(3).map { "\($0.displayName) \(UsageFormat.compactTokens($0.totals.totalTokens))" }.joined(separator: "、")
                out.append(UsageInsight(
                    id: "aux_heavy", level: .info,
                    title: "辅助调用占 token 的 \(UsageFormat.percent(ratio))",
                    detail: "\(names)。这些不是主对话本身：可在 Hermes 把审批/标题/压缩等辅助任务钉到更便宜的模型，或减少非必要的后台审查。"))
            }
        }

        // 5. 会话集中度（cron 或单会话大户）
        if localTotal > 0, let top = p.sessions.first {
            let share = Double(top.totals.totalTokens) / Double(localTotal)
            if top.source == "cron", share >= 0.25 {
                out.append(UsageInsight(
                    id: "cron_heavy", level: .info,
                    title: "定时任务消耗占 \(UsageFormat.percent(share))（如「\(top.displayTitle)」）",
                    detail: "cron 每次触发都会带完整系统提示与工具表。非必要的高频巡检可拉长间隔，或改为 --no-agent 纯脚本执行（零模型 token）。"))
            } else if share >= 0.50, localTotal >= 50_000 {
                out.append(UsageInsight(
                    id: "top_session", level: .info,
                    title: "消耗集中在「\(top.displayTitle)」（占 \(UsageFormat.percent(share))）",
                    detail: "来自\(top.sourceLabel)，累计 \(UsageFormat.compactTokens(top.totals.totalTokens)) token / \(top.totals.calls) 次调用。可在备注里记下当时在做什么，复盘是否值得用这么长的上下文。"))
            }
        }

        func rank(_ level: UsageInsight.Level) -> Int {
            switch level {
            case .warn: return 0
            case .info: return 1
            case .good: return 2
            }
        }
        return Array(out.sorted { rank($0.level) < rank($1.level) }.prefix(5))
    }
}

// MARK: - 报告与汇总模型

struct DailyProviderUsage: Identifiable, Hashable {
    var providerKey: String
    var displayName: String
    var kind: ProviderKind?
    var tokens: DailyTokenTotals
    var official: OfficialDailySummary? = nil
    var quotaDeltas: [DailyQuotaDelta] = []
    var models: [ModelUsageSlice] = []
    var sessions: [SessionUsageSlice] = []
    var tasks: [TaskUsageSlice] = []
    var note: String = ""
    var tags: [String] = []
    var hasApproxShare: Bool = false

    var id: String { providerKey }
    var displayTokenTotal: Int64 { official?.totalTokens ?? tokens.totalTokens }

    init(providerKey: String, displayName: String, kind: ProviderKind?, tokens: DailyTokenTotals,
         official: OfficialDailySummary? = nil, quotaDeltas: [DailyQuotaDelta] = [],
         models: [ModelUsageSlice] = [], sessions: [SessionUsageSlice] = [], tasks: [TaskUsageSlice] = [],
         note: String = "", tags: [String] = [], hasApproxShare: Bool = false) {
        self.providerKey = providerKey
        self.displayName = displayName
        self.kind = kind
        self.tokens = tokens
        self.official = official
        self.quotaDeltas = quotaDeltas
        self.models = models
        self.sessions = sessions
        self.tasks = tasks
        self.note = note
        self.tags = tags
        self.hasApproxShare = hasApproxShare
    }
}

struct RecentNoteEntry: Identifiable, Hashable {
    var day: String
    var providerKey: String
    var providerName: String
    var note: String
    var tags: [String]
    var updatedAt: Date
    var id: String { day + "|" + providerKey }
}

struct DayActivitySummary: Identifiable, Hashable {
    var day: String
    var cloudTokens: Int64
    var localTokens: Int64
    var hasNote: Bool
    var id: String { day }
}

struct DailyUsageReport: Equatable {
    var day: String
    var providers: [DailyProviderUsage] = []
    var localTokens: DailyTokenTotals = DailyTokenTotals()
    var localModels: [ModelUsageSlice] = []
    var localSessions: [SessionUsageSlice] = []
    var dayNote: String = ""
    var dayTags: [String] = []
    var hasApproxShare: Bool = false
    var generatedAt: Date = Date()

    var cloudTokens: Int64 { providers.reduce(0) { $0 + $1.displayTokenTotal } }

    var hasAnyNote: Bool {
        !dayNote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !dayTags.isEmpty
            || providers.contains { !$0.note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !$0.tags.isEmpty }
    }

    func summary() -> DayActivitySummary {
        DayActivitySummary(day: day, cloudTokens: cloudTokens, localTokens: localTokens.totalTokens, hasNote: hasAnyNote)
    }

    func markdown() -> String {
        var lines: [String] = []
        lines.append("# 📊 每日 Token 与额度报告 · \(day)")
        lines.append("")
        lines.append("- 🌐 云端 Token 合计：\(UsageFormat.tokens(cloudTokens))")
        if localTokens.totalTokens > 0 {
            lines.append("- 💻 本地模型 Token（不耗云端额度）：\(UsageFormat.tokens(localTokens.totalTokens))")
        }
        if !dayNote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !dayTags.isEmpty {
            lines.append("- 📝 全天备注：\(dayNote)" + (dayTags.isEmpty ? "" : "（标签：\(dayTags.joined(separator: "、"))）"))
        }

        for p in providers {
            lines.append("")
            lines.append("## \(p.displayName)")
            if let o = p.official {
                lines.append("- 官方全账户：总 token \(UsageFormat.tokens(o.totalTokens))（输入 \(UsageFormat.tokens(o.inputTokens)) / 输出 \(UsageFormat.tokens(o.outputTokens))），请求 \(o.requests) 次，月池消耗 \(UsageFormat.credits(o.monthlyCredits)) credits\(o.isFinal ? "" : "（进行中）")")
            }
            if p.tokens.totalTokens > 0 || p.tokens.calls > 0 {
                lines.append("- 本机可归因明细：总 \(UsageFormat.tokens(p.tokens.totalTokens))（未缓存输入 \(UsageFormat.tokens(p.tokens.uncachedInput)) / 缓存命中 \(UsageFormat.tokens(p.tokens.cacheRead)) / 输出 \(UsageFormat.tokens(p.tokens.output))），调用 \(p.tokens.calls) 次，缓存命中率 \(UsageFormat.percent(p.tokens.cacheHitRate))")
            }
            if !p.quotaDeltas.isEmpty {
                lines.append("- 额度变化：" + p.quotaDeltas.map { "\($0.label) \($0.caption)" }.joined(separator: "；"))
            }
            if !p.models.isEmpty {
                lines.append("- 按模型 Top：")
                for m in p.models.prefix(5) {
                    lines.append("  - \(m.model)：\(UsageFormat.tokens(m.totals.totalTokens))（缓存命中 \(UsageFormat.tokens(m.totals.cacheRead))，输出 \(UsageFormat.tokens(m.totals.output))，\(m.totals.calls) 次调用）")
                }
            }
            if !p.sessions.isEmpty {
                lines.append("- 主要会话：")
                for s in p.sessions.prefix(3) {
                    lines.append("  - \(s.displayTitle)（\(s.sourceLabel)）：\(UsageFormat.compactTokens(s.totals.totalTokens)) token")
                }
            }
            let insights = TokenInsights.evaluate(p)
            if !insights.isEmpty {
                lines.append("- 归因与优化建议：")
                for i in insights.prefix(3) {
                    lines.append("  - \(i.title)：\(i.detail)")
                }
            }
            if !p.note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !p.tags.isEmpty {
                lines.append("- ✍️ 备注：\(p.note)" + (p.tags.isEmpty ? "" : "（标签：\(p.tags.joined(separator: "、"))）"))
            }
        }

        if localTokens.totalTokens > 0, !localModels.isEmpty {
            lines.append("")
            lines.append("## 💻 本地模型（Strata / Ollama 等，不耗云端额度）")
            for m in localModels.prefix(5) {
                lines.append("- \(m.model)：\(UsageFormat.compactTokens(m.totals.totalTokens)) token，\(m.totals.calls) 次调用")
            }
        }
        lines.append("")
        lines.append("> 口径说明：官方全账户含所有使用该 Key 的客户端；本机明细来自 Hermes 本地账本；额度差值由采样差值计算（已忽略窗口重置与充值）。")
        return lines.joined(separator: "\n")
    }
}
