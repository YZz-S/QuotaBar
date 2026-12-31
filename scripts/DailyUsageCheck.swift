import Foundation
import SQLite3

/// 每日用量/备注账本自检（不联网、不碰真实 App Group 数据，全部用临时目录）：
///   swiftc -O Shared/Models.swift Shared/SnapshotCache.swift \
///          Shared/DailyUsageModels.swift Shared/UsageLedger.swift \
///          scripts/DailyUsageCheck.swift -o build/dailyusagecheck && ./build/dailyusagecheck
@main
struct DailyUsageCheckCLI {
    static var failures = 0
    static var testCalendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        c.locale = Locale(identifier: "en_US_POSIX")
        return c
    }()

    static func expect(_ ok: Bool, _ label: String, _ detail: @autoclosure () -> String = "") {
        if ok {
            print("✅ \(label)")
        } else {
            failures += 1
            let extra = detail()
            print("❌ \(label)" + (extra.isEmpty ? "" : " —— \(extra)"))
        }
    }

    static func close(_ a: Double, _ b: Double, _ eps: Double = 1e-6) -> Bool { abs(a - b) < eps }

    static func ts(_ s: String) -> TimeInterval {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = testCalendar.timeZone
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f.date(from: s)!.timeIntervalSince1970
    }

    static func date(_ s: String) -> Date { Date(timeIntervalSince1970: ts(s)) }

    static func main() {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("quotabar-daily-check-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        checkTokenTotals()
        checkAttribution()
        checkCommandCodeMath()
        checkQuotaDeltas()
        checkInsights()
        checkLedger(tmpDir: tmp)

        print("")
        if failures == 0 {
            print("全部通过")
        } else {
            print("\(failures) 项失败")
            exit(1)
        }
    }

    // MARK: - 1. Token 计数

    static func checkTokenTotals() {
        let a = DailyTokenTotals(uncachedInput: 100, cacheRead: 800, cacheWrite: 100, output: 200, reasoning: 50, calls: 3)
        expect(a.promptTokens == 1000, "promptTokens = 非缓存输入 + 缓存读 + 缓存写", "got \(a.promptTokens)")
        expect(a.totalTokens == 1200, "totalTokens 不把 reasoning 重复计入", "got \(a.totalTokens)")
        expect(close(a.cacheHitRate, 0.8), "缓存命中率 = cacheRead / promptTokens")
        let zero = DailyTokenTotals()
        expect(zero.cacheHitRate == 0 && zero.isZero, "空 token 桶命中率为 0")
        let b = DailyTokenTotals(uncachedInput: 1, cacheRead: 2, cacheWrite: 3, output: 4, reasoning: 5, calls: 6)
        let s = (a + b).scaled(by: 2)
        expect(s.uncachedInput == 202 && s.calls == 18, "加法与按比例缩放正确")
    }

    // MARK: - 2. 供应商归属（按 baseURL 优先，防 custom 混淆）

    static func checkAttribution() {
        let ark = ProviderAttribution.attribute(billingProvider: "custom",
            baseURL: "https://ark.cn-beijing.volces.com/api/coding/v3", model: "kimi-k3-2-flash")
        expect(ark.kind == .volcengine && !ark.isLocal, "baseURL 是 volces.com 的 custom 归为火山方舟")

        let strata = ProviderAttribution.attribute(billingProvider: "custom",
            baseURL: "http://127.0.0.1:47832/v1", model: "qwen3.8-flash-next-iq3_s")
        expect(strata.isLocal && strata.kind == nil && strata.key == "local-strata", "127.0.0.1:47832 归为本地 Strata，不算云端额度")

        let cc = ProviderAttribution.attribute(billingProvider: "commandcode",
            baseURL: "https://api.commandcode.ai/provider/v1", model: "deepseek/deepseek-v4.1-flash")
        expect(cc.kind == .commandCode, "model 带 deepseek/ 前缀但走 CommandCode 时不误判为 DeepSeek")

        let ds = ProviderAttribution.attribute(billingProvider: "deepseek",
            baseURL: "https://api.deepseek.com", model: "deepseek-chat")
        expect(ds.kind == .deepseek, "api.deepseek.com 归为 DeepSeek")

        let oc = ProviderAttribution.attribute(billingProvider: "opencode-go",
            baseURL: "https://opencode.ai/zen/go/v1/", model: "deepseek-v4.1-flash")
        expect(oc.kind == .openCodeGo, "opencode.ai 归为 OpenCode Go")

        let bailian = ProviderAttribution.attribute(billingProvider: "custom",
            baseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1", model: "qwen3-max")
        expect(bailian.key == "bailian" && !bailian.isLocal && bailian.kind == nil, "DashScope 单独归为阿里云百炼")

        let lan = ProviderAttribution.attribute(billingProvider: "custom",
            baseURL: "http://192.168.31.50:1234/v1", model: "local-model")
        expect(lan.isLocal, "局域网 192.168.* 推理地址归为本地推理")

        let tailscale = ProviderAttribution.attribute(billingProvider: "custom",
            baseURL: "http://100.101.102.103:11434/v1", model: "ornith-1.5")
        expect(tailscale.isLocal && tailscale.key == "local-ollama", "Tailscale 100.x + 11434 归为本地 Ollama")

        let unknown = ProviderAttribution.attribute(billingProvider: "", baseURL: "", model: "deepseek-v4.1-flash")
        expect(unknown.key == "unknown" && !unknown.isLocal, "provider/baseURL 均空时不乱猜厂商")
    }

    // MARK: - 3. CommandCode 官方累计差值

    static func checkCommandCodeMath() {
        let c1 = CommandCodeCum(inputTokens: 10_000, outputTokens: 1_000, costCredits: 10, requests: 100,
                                monthlyCredits: 8, purchasedCredits: 1, freeCredits: 1)
        let c2 = CommandCodeCum(inputTokens: 6_000, outputTokens: 600, costCredits: 6, requests: 60,
                                monthlyCredits: 5, purchasedCredits: 1, freeCredits: 0)
        let day = CommandCodeDailyMath.dayUsage(earlierCum: c1, laterCum: c2, isFinal: true)
        expect(day.inputTokens == 4000 && day.outputTokens == 400 && day.requests == 40,
               "历史天 = 当日零点累计 − 次日零点累计")
        expect(close(day.costCredits, 4) && close(day.monthlyCredits, 3), "credits 差值按月池/付费池分别计算")
        expect(day.isFinal, "历史天 isFinal = true")

        let today = CommandCodeDailyMath.dayUsage(earlierCum: c2, laterCum: nil, isFinal: false)
        expect(today.inputTokens == 6000 && today.totalTokens == 6600 && !today.isFinal,
               "今天直接取今日零点以来累计，不做差值")

        // 服务端数据回退时不产生负数
        let weird = CommandCodeDailyMath.dayUsage(earlierCum: c2, laterCum: c1, isFinal: true)
        expect(weird.inputTokens == 0 && weird.costCredits == 0 && weird.requests == 0, "负差值截断为 0")

        let json: [String: Any] = [
            "totalCount": 1234, "totalCost": 4.25, "totalTokensIn": 987654, "totalTokensOut": 12345,
            "totalMonthlyCredits": 4.0, "totalPurchasedCredits": 0.2, "totalFreeCredits": 0.05,
        ]
        if let parsed = try? CommandCodeDailyMath.parseSummary(json) {
            expect(parsed.inputTokens == 987654 && parsed.requests == 1234 && close(parsed.costCredits, 4.25),
                   "parseSummary 解析官方字段")
        } else {
            expect(false, "parseSummary 解析官方字段", "抛出了错误")
        }
        do {
            _ = try CommandCodeDailyMath.parseSummary(["success": false, "message": "bad"])
            expect(false, "success=false 应抛错")
        } catch {
            expect(true, "success=false 应抛错")
        }
    }

    // MARK: - 4. 额度差值（余额下降 / 充值忽略 / 跨午夜分摊 / 固定窗口 / 重置跳过）

    static func checkQuotaDeltas() {
        let dsSamples = [
            QuotaSample(ts: date("2026-12-30 00:10:00"), providerKey: "deepseek", windowName: "balance",
                        percent: 0, balance: 10, currency: "CNY"),
            QuotaSample(ts: date("2026-12-30 01:00:00"), providerKey: "deepseek", windowName: "balance",
                        percent: 0, balance: 7, currency: "CNY"),
            QuotaSample(ts: date("2026-12-30 02:00:00"), providerKey: "deepseek", windowName: "balance",
                        percent: 0, balance: 12, currency: "CNY"), // 充值 5
            QuotaSample(ts: date("2026-12-30 03:00:00"), providerKey: "deepseek", windowName: "balance",
                        percent: 0, balance: 10, currency: "CNY"),
        ]
        let d = QuotaDeltaCalculator.compute(samples: dsSamples,
            dayStart: date("2026-12-30 00:00:00"), dayEnd: date("2026-12-31 00:00:00"))
        expect(d.count == 1 && close(d[0].amount, 5) && d[0].unit == "CNY",
               "余额型当日消耗只计下降、忽略充值", "got \(d)")

        // 跨午夜：23:00→01:00 降 4，两边各摊 2
        let cross = [
            QuotaSample(ts: date("2026-12-29 23:00:00"), providerKey: "deepseek", windowName: "balance",
                        percent: 0, balance: 10, currency: "CNY"),
            QuotaSample(ts: date("2026-12-30 01:00:00"), providerKey: "deepseek", windowName: "balance",
                        percent: 0, balance: 6, currency: "CNY"),
        ]
        let d0 = QuotaDeltaCalculator.compute(samples: cross,
            dayStart: date("2026-12-29 00:00:00"), dayEnd: date("2026-12-30 00:00:00"))
        let d1 = QuotaDeltaCalculator.compute(samples: cross,
            dayStart: date("2026-12-30 00:00:00"), dayEnd: date("2026-12-31 00:00:00"))
        expect(close(d0.first?.amount ?? -1, 2) && close(d1.first?.amount ?? -1, 2), "跨午夜差值按时间重叠比例分摊")

        // 固定窗口 used 增量 + 重置跳过 + 5h 排除
        let reset1 = date("2027-01-01 00:00:00")
        let reset2 = date("2027-01-08 00:00:00")
        let wSamples = [
            QuotaSample(ts: date("2026-12-30 10:00:00"), providerKey: "zhipu", windowName: "7天",
                        percent: 10, used: 100, total: 1000, unit: "积分", resetTime: reset1),
            QuotaSample(ts: date("2026-12-30 11:00:00"), providerKey: "zhipu", windowName: "7天",
                        percent: 16, used: 160, total: 1000, unit: "积分", resetTime: reset1),
            // 同一 resetTime 内数值回落（厂商修正/异常）不计负消耗
            QuotaSample(ts: date("2026-12-30 12:00:00"), providerKey: "zhipu", windowName: "7天",
                        percent: 12, used: 120, total: 1000, unit: "积分", resetTime: reset1),
            // resetTime 变了（窗口重置）→ 该区间不计差值
            QuotaSample(ts: date("2026-12-30 13:00:00"), providerKey: "zhipu", windowName: "7天",
                        percent: 1, used: 10, total: 1000, unit: "积分", resetTime: reset2),
            QuotaSample(ts: date("2026-12-30 14:00:00"), providerKey: "zhipu", windowName: "7天",
                        percent: 3, used: 30, total: 1000, unit: "积分", resetTime: reset2),
            // 5 小时窗口不参与差值汇总
            QuotaSample(ts: date("2026-12-30 10:00:00"), providerKey: "zhipu", windowName: "5小时",
                        percent: 1, used: 10, total: 200, unit: "积分", resetTime: date("2026-12-30 15:00:00")),
            QuotaSample(ts: date("2026-12-30 11:00:00"), providerKey: "zhipu", windowName: "5小时",
                        percent: 5, used: 50, total: 200, unit: "积分", resetTime: date("2026-12-30 16:00:00")),
        ]
        let wd = QuotaDeltaCalculator.compute(samples: wSamples,
            dayStart: date("2026-12-30 00:00:00"), dayEnd: date("2026-12-31 00:00:00"))
        let weekly = wd.first { $0.windowName == "7天" }
        expect(weekly != nil && close(weekly!.amount, 80) && close(weekly!.percentDelta ?? -1, 8),
               "固定窗口只累加同一 resetTime 内的正向 used 增量", "got \(String(describing: weekly))")
        expect(!wd.contains { $0.windowName == "5小时" }, "5 小时滑动窗口不参与差值（防回落失真）")

        // 单位优先用 balanceUnit（CommandCode 的 balance 是套餐剩余 credits，currency 字段是 USD，不能显示成 $）
        let ccBal = [
            QuotaSample(ts: date("2026-12-30 10:00:00"), providerKey: "commandcode", windowName: "balance",
                        percent: 0, balance: 5.5, balanceUnit: "credits", currency: "USD"),
            QuotaSample(ts: date("2026-12-30 11:00:00"), providerKey: "commandcode", windowName: "balance",
                        percent: 0, balance: 5.0, balanceUnit: "credits", currency: "USD"),
        ]
        let cbd = QuotaDeltaCalculator.compute(samples: ccBal,
            dayStart: date("2026-12-30 00:00:00"), dayEnd: date("2026-12-31 00:00:00"))
        expect(cbd.first?.unit == "credits" && close(cbd.first?.amount ?? 0, 0.5),
               "balanceUnit=credits 优先于 currency=USD，不把 credits 显示成美元", "got \(cbd.map(\.unit))")

        // 紧凑格式：日期胶囊不混排 7 字符小数万
        expect(UsageFormat.compactTokens(85_710_000) == "8571万", "8 千多万紧凑为整数万，不写成 8570.9万",
               "got \(UsageFormat.compactTokens(85_710_000))")
        expect(UsageFormat.compactTokens(275_000_000) == "2.75亿", "亿级保留两位小数", "got \(UsageFormat.compactTokens(275_000_000))")

        // 只有百分比的窗口（火山）：20% → 25% 计 5 个百分点；50% → 3% 视为重置跳过
        let pSamples = [
            QuotaSample(ts: date("2026-12-30 10:00:00"), providerKey: "volcengine", windowName: "月",
                        percent: 20, resetTime: reset1),
            QuotaSample(ts: date("2026-12-30 11:00:00"), providerKey: "volcengine", windowName: "月",
                        percent: 25, resetTime: reset1),
            QuotaSample(ts: date("2026-12-30 12:00:00"), providerKey: "volcengine", windowName: "月",
                        percent: 3, resetTime: reset1),
        ]
        let pd = QuotaDeltaCalculator.compute(samples: pSamples,
            dayStart: date("2026-12-30 00:00:00"), dayEnd: date("2026-12-31 00:00:00"))
        expect(pd.count == 1 && close(pd[0].amount, 5) && pd[0].unit == "%", "百分比窗口计正向百分点增量")
    }

    // MARK: - 5. 自动归因与优化建议

    static func baseProvider() -> DailyProviderUsage {
        DailyProviderUsage(providerKey: "commandcode", displayName: "CommandCode", kind: .commandCode,
            tokens: DailyTokenTotals(uncachedInput: 50_000, cacheRead: 900_000, cacheWrite: 0,
                                     output: 50_000, reasoning: 0, calls: 10))
    }

    static func checkInsights() {
        var p = baseProvider()
        let goodIDs = TokenInsights.evaluate(p).map(\.id)
        expect(goodIDs.contains("healthy_cache"), "缓存命中率 ≥85% 时给出正向反馈", "\(goodIDs)")

        p.tokens = DailyTokenTotals(uncachedInput: 100_000, cacheRead: 10_000, cacheWrite: 0, output: 20_000, calls: 5)
        let lowIDs = TokenInsights.evaluate(p).map(\.id)
        expect(lowIDs.contains("low_cache") && !lowIDs.contains("healthy_cache"), "低缓存命中率触发提醒", "\(lowIDs)")

        p = baseProvider() // prompt 950k / 10 calls = 平均 95k
        let ctxIDs = TokenInsights.evaluate(p).map(\.id)
        expect(ctxIDs.contains("large_context"), "平均单次上下文 >80k 触发上下文膨胀提示", "\(ctxIDs)")

        p = baseProvider()
        let auxTotal = DailyTokenTotals(uncachedInput: 60_000, cacheRead: 540_000, output: 60_000, calls: 20)
        p.tokens = auxTotal + DailyTokenTotals(uncachedInput: 40_000, cacheRead: 360_000, output: 40_000, calls: 80)
        p.tasks = [
            TaskUsageSlice(task: "compression", totals: auxTotal),
            TaskUsageSlice(task: "", totals: DailyTokenTotals(uncachedInput: 40_000, cacheRead: 360_000, output: 40_000, calls: 80)),
        ]
        let auxIDs = TokenInsights.evaluate(p).map(\.id)
        expect(auxIDs.contains("aux_heavy"), "辅助任务（压缩等）占比过高触发提示", "\(auxIDs)")

        p = baseProvider()
        p.sessions = [
            SessionUsageSlice(sessionID: "cron1", title: "主线守卫巡检", source: "cron", model: "m",
                              totals: DailyTokenTotals(uncachedInput: 40_000, cacheRead: 800_000, output: 40_000, calls: 80)),
            SessionUsageSlice(sessionID: "u1", title: "用户对话", source: "gui", model: "m",
                              totals: DailyTokenTotals(uncachedInput: 10_000, cacheRead: 100_000, output: 10_000, calls: 10)),
        ]
        let cronIDs = TokenInsights.evaluate(p).map(\.id)
        expect(cronIDs.contains("cron_heavy"), "cron 定时任务消耗占大头时给出降频/脚本化建议", "\(cronIDs)")

        p = baseProvider()
        p.tokens = DailyTokenTotals()
        p.official = OfficialDailySummary(inputTokens: 1_000_000, outputTokens: 50_000, costCredits: 3,
                                          requests: 100, monthlyCredits: 3, purchasedCredits: 0, freeCredits: 0, isFinal: true)
        let extIDs = TokenInsights.evaluate(p).map(\.id)
        expect(extIDs.contains("external_usage"), "官方有消耗但本机无记录时提示其他客户端/设备在用", "\(extIDs)")
    }

    // MARK: - 6. SQLite 账本集成（回填 / 去重 / 幂等 / 增量 / 备注 / 快照 / 官方边界）

    static func execSQL(_ db: OpaquePointer?, _ sql: String) {
        var err: UnsafeMutablePointer<Int8>?
        if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK {
            let msg = err.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(err)
            fatalError("SQL failed: \(msg)\n\(sql)")
        }
    }

    static func scalarInt(_ db: OpaquePointer?, _ sql: String) -> Int64 {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, sqlite3_step(stmt) == SQLITE_ROW else { return -1 }
        return sqlite3_column_int64(stmt, 0)
    }

    static func checkLedger(tmpDir tmp: URL) {
        // 造一个假的 Hermes state.db
        let hermesDir = tmp.appendingPathComponent("hermes", isDirectory: true)
        try! FileManager.default.createDirectory(at: hermesDir, withIntermediateDirectories: true)
        let stateDB = hermesDir.appendingPathComponent("state.db")

        var db: OpaquePointer?
        guard sqlite3_open(stateDB.path, &db) == SQLITE_OK else { fatalError("cannot open fake state.db") }
        execSQL(db, """
        CREATE TABLE sessions(id TEXT PRIMARY KEY, title TEXT, source TEXT, billing_provider TEXT, billing_base_url TEXT);
        CREATE TABLE session_model_usage(
          session_id TEXT NOT NULL, model TEXT NOT NULL, billing_provider TEXT NOT NULL DEFAULT '',
          billing_base_url TEXT NOT NULL DEFAULT '', billing_mode TEXT NOT NULL DEFAULT '', task TEXT NOT NULL DEFAULT '',
          api_call_count INTEGER NOT NULL DEFAULT 0, input_tokens INTEGER NOT NULL DEFAULT 0,
          output_tokens INTEGER NOT NULL DEFAULT 0, cache_read_tokens INTEGER NOT NULL DEFAULT 0,
          cache_write_tokens INTEGER NOT NULL DEFAULT 0, reasoning_tokens INTEGER NOT NULL DEFAULT 0,
          first_seen REAL, last_seen REAL,
          PRIMARY KEY(session_id, model, billing_provider, billing_base_url, billing_mode, task));
        INSERT INTO sessions VALUES('s1','重构 kb_agent 检索','gui','commandcode','https://api.commandcode.ai/provider/v1');
        INSERT INTO sessions VALUES('s2','本地后台批处理','cron','custom','http://127.0.0.1:47832/v1');
        INSERT INTO sessions VALUES('s3','跨午夜调试会话','feishu','commandcode','https://api.commandcode.ai/provider/v1');
        """)
        // Row A：同日精确行
        execSQL(db, """
        INSERT INTO session_model_usage(session_id,model,billing_provider,billing_base_url,task,
          api_call_count,input_tokens,cache_read_tokens,output_tokens,reasoning_tokens,first_seen,last_seen)
        VALUES('s1','deepseek/deepseek-v4.1-flash','commandcode','https://api.commandcode.ai/provider/v1','',
          10, 1000, 9000, 500, 100, \(ts("2026-12-30 09:00:00")), \(ts("2026-12-30 10:00:00")));
        """)
        // Row B：本地 Strata（provider=custom，必须按 baseURL 归到本地）
        execSQL(db, """
        INSERT INTO session_model_usage(session_id,model,billing_provider,billing_base_url,task,
          api_call_count,input_tokens,cache_read_tokens,output_tokens,first_seen,last_seen)
        VALUES('s2','qwen3.8-flash-next-iq3_s','custom','http://127.0.0.1:47832/v1','',
          4, 5000, 0, 2000, \(ts("2026-12-30 11:00:00")), \(ts("2026-12-30 11:30:00")));
        """)
        // Row C：跨午夜行（12-29 23:00 → 12-30 01:00，跨度 2h，day0/day1 各占一半）
        execSQL(db, """
        INSERT INTO session_model_usage(session_id,model,billing_provider,billing_base_url,task,
          api_call_count,input_tokens,cache_read_tokens,output_tokens,first_seen,last_seen)
        VALUES('s3','deepseek/deepseek-v4.1-flash','commandcode','https://api.commandcode.ai/provider/v1','',
          10, 1000, 4000, 1000, \(ts("2026-12-29 23:00:00")), \(ts("2026-12-30 01:00:00")));
        INSERT INTO sessions VALUES('s4','同日火山会话','gui','custom','https://ark.cn-beijing.volces.com/api/coding/v3');
        INSERT INTO session_model_usage(session_id,model,billing_provider,billing_base_url,task,
          api_call_count,input_tokens,cache_read_tokens,output_tokens,first_seen,last_seen)
        VALUES('s4','kimi-k3-2-flash','custom','https://ark.cn-beijing.volces.com/api/coding/v3','',
          4, 200, 800, 100, \(ts("2026-12-30 14:00:00")), \(ts("2026-12-30 15:00:00")));
        """)
        sqlite3_close(db)

        let ledger = UsageLedger(fileURL: tmp.appendingPathComponent("ledger.sqlite"), calendar: testCalendar)
        let syncNow = date("2026-12-30 12:00:00")
        ledger.syncLocalTokens(stateDBURL: stateDB, now: syncNow)

        let day0 = "2026-12-29", day1 = "2026-12-30", day2 = "2026-12-31"
        let r0 = ledger.loadReport(for: day0, now: syncNow)
        let r1 = ledger.loadReport(for: day1, now: syncNow)
        let cc0 = r0.providers.first { $0.providerKey == "commandcode" }
        let cc1 = r1.providers.first { $0.providerKey == "commandcode" }

        // Row C 跨天 23:00→01:00 各摊一半：day0 = uncached 500, cacheRead 2000, out 500, calls 5
        expect(cc0?.tokens.uncachedInput == 500 && cc0?.tokens.cacheRead == 2000
               && cc0?.tokens.output == 500 && cc0?.tokens.calls == 5,
               "跨午夜行按时间跨度各摊一半（day0），不受滚动文本日志干扰", "got \(String(describing: cc0?.tokens))")
        // day1 = Row A(uncached 1000, cr 9000, out 500, calls 10) + Row C 一半(500, 2000, 500, 5) = (1500, 11000, 1000, 15)
        expect(cc1?.tokens.uncachedInput == 1500 && cc1?.tokens.cacheRead == 11000
               && cc1?.tokens.output == 1000 && cc1?.tokens.calls == 15,
               "同日行精确 + 跨天行份额（day1）", "got \(String(describing: cc1?.tokens))")
        // 总量严格守恒：day0 + day1 == Row A + Row C 全部，无重复无丢失
        expect(cc0!.tokens.uncachedInput + cc1!.tokens.uncachedInput == 2000
               && cc0!.tokens.cacheRead + cc1!.tokens.cacheRead == 13000
               && cc0!.tokens.output + cc1!.tokens.output == 1500,
               "跨天分摊全周期总量严格守恒（不重复计数）")
        expect(cc1?.hasApproxShare == true, "含跨天分摊时 CommandCode 标记 hasApproxShare")
        let volc1 = r1.providers.first { $0.providerKey == "volcengine" }
        expect(volc1?.tokens.uncachedInput == 200 && volc1?.tokens.cacheRead == 800 && volc1?.hasApproxShare == false,
               "纯同日行供应商火山方舟精确落当日且 hasApproxShare=false（provider=custom 按 baseURL 归火山）")
        expect(cc1?.sessions.contains { $0.sessionID == "s3" && $0.title == "跨午夜调试会话" && $0.sourceLabel == "飞书" } == true,
               "会话切片带出 sessions.title 与来源标签")

        // 本地模型不混入云端
        expect(r1.localTokens.totalTokens == 7000 && !r1.providers.contains { $0.providerKey.hasPrefix("local") },
               "本地 Strata 单独归入 localTokens，不混入云端供应商", "local=\(r1.localTokens.totalTokens)")
        expect(r1.cloudTokens == 13500 + 1100, "cloudTokens 不含本地模型 token", "got \(r1.cloudTokens)")

        // 幂等：再 sync 一次，数值完全不变
        ledger.syncLocalTokens(stateDBURL: stateDB, now: syncNow.addingTimeInterval(60))
        let r1Again = ledger.loadReport(for: day1, now: syncNow.addingTimeInterval(60))
        expect(r1Again.providers == r1.providers && r1Again.localTokens == r1.localTokens,
               "重复同步幂等，不重复累加历史 token")

        // 增量：Row A 在次日新增 500 uncached / 50 output / 2 calls
        var db2: OpaquePointer?
        sqlite3_open(stateDB.path, &db2)
        execSQL(db2, """
        UPDATE session_model_usage
        SET input_tokens = input_tokens + 500, output_tokens = output_tokens + 50, api_call_count = api_call_count + 2,
            last_seen = \(ts("2026-12-31 09:10:00"))
        WHERE session_id = 's1';
        """)
        sqlite3_close(db2)
        let day2Now = date("2026-12-31 09:15:00")
        ledger.syncLocalTokens(stateDBURL: stateDB, now: day2Now)
        let r1After = ledger.loadReport(for: day1, now: day2Now)
        let r2 = ledger.loadReport(for: day2, now: day2Now)
        expect(r1After.providers.first { $0.providerKey == "commandcode" }?.tokens == cc1?.tokens,
               "次日增量不污染前一天")
        let cc2 = r2.providers.first { $0.providerKey == "commandcode" }
        expect(cc2?.tokens.uncachedInput == 500 && cc2?.tokens.output == 50 && cc2?.tokens.calls == 2 && cc2?.hasApproxShare == false,
               "游标之后的新增 delta 精确落到新一天", "got \(String(describing: cc2?.tokens))")

        // 备注 CRUD
        ledger.saveNote(day: day1, providerKey: "commandcode", note: "下午跨午夜调试 kb_agent，上下文膨胀明显",
                        tags: ["长上下文"], now: day2Now)
        ledger.saveNote(day: day1, providerKey: "*", note: "全天总备注：主线冲刺", tags: ["面试项目"], now: day2Now.addingTimeInterval(10))
        let noted = ledger.loadReport(for: day1, now: day2Now)
        expect(noted.providers.first { $0.providerKey == "commandcode" }?.note == "下午跨午夜调试 kb_agent，上下文膨胀明显",
               "供应商备注写入并可读回")
        expect(noted.dayNote == "全天总备注：主线冲刺" && noted.dayTags == ["面试项目"], "全天总备注与标签可读回")
        let recent = ledger.recentNotes(limit: 10)
        expect(recent.count == 2 && recent.first?.providerKey == "*" && recent.first?.day == day1,
               "recentNotes 按更新时间倒序返回", "got \(recent.map(\.providerKey))")
        let acts = ledger.activitySummaries(lastDays: 3, endingOn: day2)
        expect(acts.map(\.day) == [day0, day1, day2] && acts[1].hasNote && !acts[0].hasNote,
               "近 N 天摘要日期连续且备注标记准确", "got \(acts)")

        // Markdown 导出包含关键信息
        let md = noted.markdown()
        expect(md.contains(day1) && md.contains("CommandCode") && md.contains("下午跨午夜调试") && md.contains("deepseek/deepseek-v4.1-flash"),
               "Markdown 日报包含日期/供应商/备注/模型")

        // 清空备注后从 recentNotes 移除
        ledger.saveNote(day: day1, providerKey: "*", note: "  ", tags: [], now: day2Now)
        ledger.saveNote(day: day1, providerKey: "commandcode", note: "", tags: [], now: day2Now)
        expect(ledger.recentNotes(limit: 10).isEmpty, "清空备注与标签后删除记录")

        // 额度快照差值：即使某家 token 为 0 也要出现在当日卡片里
        let balDay = "2026-12-28"
        ledger.recordSnapshots([ProviderUsage(kind: .deepseek, ok: true, queryDate: date("\(balDay) 00:10:00"),
                                              balance: 10, currency: "CNY")], now: date("\(balDay) 00:10:00"))
        ledger.recordSnapshots([ProviderUsage(kind: .deepseek, ok: true, queryDate: date("\(balDay) 01:00:00"),
                                              balance: 7, currency: "CNY")], now: date("\(balDay) 01:00:00"))
        // 数值未变的近重复样本应被去抖，不影响差值
        ledger.recordSnapshots([ProviderUsage(kind: .deepseek, ok: true, queryDate: date("\(balDay) 01:02:00"),
                                              balance: 7, currency: "CNY")], now: date("\(balDay) 01:02:00"))
        let balReport = ledger.loadReport(for: balDay, now: date("\(balDay) 02:00:00"))
        let dsDelta = balReport.providers.first { $0.providerKey == "deepseek" }?.quotaDeltas.first { $0.windowName == "balance" }
        expect(dsDelta != nil && close(dsDelta!.amount, 3), "快照差值写入账本并体现在无 token 记录的供应商卡片上", "got \(String(describing: dsDelta))")

        // CommandCode 官方边界差值落盘
        let b1 = "2026-12-25", b2 = "2026-12-26", b3 = "2026-12-27"
        let todayNow = date("2026-12-27 15:00:00")
        func cc(_ input: Int64, _ cost: Double) -> CommandCodeCum {
            CommandCodeCum(inputTokens: input, outputTokens: input / 10, costCredits: cost,
                           requests: input / 100, monthlyCredits: cost, purchasedCredits: 0, freeCredits: 0)
        }
        ledger.applyCommandCodeBoundaries([(b1, cc(10_000, 10)), (b2, cc(6_000, 6)), (b3, cc(2_000, 2))], now: todayNow)
        let o1 = ledger.officialSummary(providerKey: "commandcode", day: b1)
        let o2 = ledger.officialSummary(providerKey: "commandcode", day: b2)
        let o3 = ledger.officialSummary(providerKey: "commandcode", day: b3)
        expect(o1?.inputTokens == 4000 && o1?.isFinal == true, "官方历史天 b1 = 相邻零点累计差")
        expect(o2?.inputTokens == 4000 && close(o2?.costCredits ?? 0, 4), "官方历史天 b2 = 相邻零点累计差")
        expect(o3?.inputTokens == 2000 && o3?.isFinal == false, "官方今天 b3 直接取累计值并标为非终值")

        // 非连续边界且非今天：不能把多天差值塞进单日
        ledger.applyCommandCodeBoundaries([(b1, cc(50_000, 50)), ("2026-12-29", cc(5_000, 5))], now: todayNow)
        expect(ledger.officialSummary(providerKey: "commandcode", day: b1)?.inputTokens == 4000,
               "边界不连续时拒绝用跨多天的差值污染单日")

        _ = scalarInt
    }
}