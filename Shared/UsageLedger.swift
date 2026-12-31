import Darwin
import Foundation
import SQLite3

private let kSQLiteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// 每日用量与备注账本：存于 App Group 容器 usage-ledger.sqlite（0600，WAL）。
///
/// 三条数据通路：
/// 1. `recordSnapshots`：每次查询快照时记录额度样本（去抖），用差值算「今日额度消耗/余额下降」。
/// 2. `syncLocalTokens`（仅未沙箱 App 调用）：只读 Hermes `state.db` 的 `session_model_usage` 游标增量入账。
///    首次回填：同日行（first_seen 与 last_seen 同一自然日）100% 精确归当日；跨天行按各天重叠秒数比例分摊并标 approx=1，
///    全周期总量严格等于累计行总和（不读会多进程轮转丢行的 agent.log，避免部分日志与余量重复分摊）。
///    增量：游标差值归到该批 last_seen 所在自然日。本地/内网推理（Strata 等）单列，不混入云端供应商。
/// 3. `syncCommandCodeOfficial`（仅未沙箱 App 调用）：用 `/alpha/usage/summary?since=<UTC零点>` 相邻零点差值
///    计算官方口径每日 token/credits/请求数，历史天永久缓存，今天每次刷新。
final class UsageLedger: @unchecked Sendable {
    static let shared = UsageLedger()
    static var defaultFileURL: URL { AppGroup.dataDirectory.appendingPathComponent("usage-ledger.sqlite") }

    let fileURL: URL
    let calendar: Calendar
    private let lock = NSLock()

    init(fileURL: URL = UsageLedger.defaultFileURL, calendar: Calendar = .current) {
        self.fileURL = fileURL
        self.calendar = calendar
    }

    // MARK: - SQLite 基础封装

    private func exec(_ db: OpaquePointer?, _ sql: String) {
        var err: UnsafeMutablePointer<Int8>?
        if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK {
            let msg = err.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(err)
            NSLog("QuotaBar UsageLedger SQL 失败: %@ | %@", msg, sql)
        }
    }

    private func openDB(createIfNeeded: Bool = true) -> OpaquePointer? {
        if createIfNeeded {
            try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        var db: OpaquePointer?
        let flags = (createIfNeeded ? SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE : SQLITE_OPEN_READONLY) | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(fileURL.path, &db, flags, nil) == SQLITE_OK else {
            if let db { sqlite3_close(db) }
            return nil
        }
        sqlite3_busy_timeout(db, 3000)
        if createIfNeeded {
            exec(db, "PRAGMA journal_mode=WAL;")
            exec(db, "PRAGMA synchronous=NORMAL;")
            ensureSchema(db)
            chmod(fileURL.path, 0o600)
            chmod((fileURL.path + "-wal"), 0o600)
            chmod((fileURL.path + "-shm"), 0o600)
        }
        return db
    }

    private func ensureSchema(_ db: OpaquePointer?) {
        exec(db, """
        CREATE TABLE IF NOT EXISTS quota_samples (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          ts REAL NOT NULL,
          provider_key TEXT NOT NULL,
          provider_name TEXT NOT NULL DEFAULT '',
          window_name TEXT NOT NULL,
          percent REAL NOT NULL DEFAULT 0,
          used REAL, total REAL, unit TEXT,
          reset_ts REAL,
          balance REAL, balance_unit TEXT, currency TEXT
        );
        CREATE INDEX IF NOT EXISTS idx_quota_samples_lookup ON quota_samples(provider_key, window_name, ts);

        CREATE TABLE IF NOT EXISTS hermes_cursors (
          row_key TEXT PRIMARY KEY,
          uncached_input INTEGER NOT NULL DEFAULT 0,
          cache_read INTEGER NOT NULL DEFAULT 0,
          cache_write INTEGER NOT NULL DEFAULT 0,
          output_tokens INTEGER NOT NULL DEFAULT 0,
          reasoning INTEGER NOT NULL DEFAULT 0,
          calls INTEGER NOT NULL DEFAULT 0,
          last_seen REAL NOT NULL DEFAULT 0,
          synced_at REAL NOT NULL DEFAULT 0
        );

        CREATE TABLE IF NOT EXISTS token_slices (
          day TEXT NOT NULL,
          provider_key TEXT NOT NULL,
          provider_name TEXT NOT NULL,
          is_local INTEGER NOT NULL DEFAULT 0,
          model TEXT NOT NULL,
          session_id TEXT NOT NULL,
          task TEXT NOT NULL,
          approx INTEGER NOT NULL DEFAULT 0,
          uncached_input INTEGER NOT NULL DEFAULT 0,
          cache_read INTEGER NOT NULL DEFAULT 0,
          cache_write INTEGER NOT NULL DEFAULT 0,
          output_tokens INTEGER NOT NULL DEFAULT 0,
          reasoning INTEGER NOT NULL DEFAULT 0,
          calls INTEGER NOT NULL DEFAULT 0,
          PRIMARY KEY (day, provider_key, model, session_id, task)
        );
        CREATE INDEX IF NOT EXISTS idx_token_slices_day ON token_slices(day, provider_key);

        CREATE TABLE IF NOT EXISTS session_meta (
          session_id TEXT PRIMARY KEY,
          title TEXT NOT NULL DEFAULT '',
          source TEXT NOT NULL DEFAULT '',
          updated_at REAL NOT NULL DEFAULT 0
        );

        CREATE TABLE IF NOT EXISTS official_daily (
          provider_key TEXT NOT NULL,
          day TEXT NOT NULL,
          input_tokens INTEGER NOT NULL DEFAULT 0,
          output_tokens INTEGER NOT NULL DEFAULT 0,
          cost_credits REAL NOT NULL DEFAULT 0,
          requests INTEGER NOT NULL DEFAULT 0,
          monthly_credits REAL NOT NULL DEFAULT 0,
          purchased_credits REAL NOT NULL DEFAULT 0,
          free_credits REAL NOT NULL DEFAULT 0,
          is_final INTEGER NOT NULL DEFAULT 0,
          fetched_at REAL NOT NULL DEFAULT 0,
          PRIMARY KEY (provider_key, day)
        );

        CREATE TABLE IF NOT EXISTS notes (
          day TEXT NOT NULL,
          provider_key TEXT NOT NULL,
          provider_name TEXT NOT NULL DEFAULT '',
          note TEXT NOT NULL DEFAULT '',
          tags TEXT NOT NULL DEFAULT '[]',
          updated_at REAL NOT NULL DEFAULT 0,
          PRIMARY KEY (day, provider_key)
        );
        """)
    }

    private func prepare(_ db: OpaquePointer?, _ sql: String) -> OpaquePointer? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            NSLog("QuotaBar UsageLedger prepare 失败: %s | %@", sqlite3_errmsg(db), sql)
            return nil
        }
        return stmt
    }

    private func bindText(_ stmt: OpaquePointer?, _ idx: Int32, _ value: String) {
        sqlite3_bind_text(stmt, idx, value, -1, kSQLiteTransient)
    }

    private func bindOptText(_ stmt: OpaquePointer?, _ idx: Int32, _ value: String?) {
        if let value { bindText(stmt, idx, value) } else { sqlite3_bind_null(stmt, idx) }
    }

    private func bindOptDouble(_ stmt: OpaquePointer?, _ idx: Int32, _ value: Double?) {
        if let value { sqlite3_bind_double(stmt, idx, value) } else { sqlite3_bind_null(stmt, idx) }
    }

    private func colText(_ stmt: OpaquePointer?, _ idx: Int32) -> String {
        guard let p = sqlite3_column_text(stmt, idx) else { return "" }
        return String(cString: p)
    }

    private func colOptDouble(_ stmt: OpaquePointer?, _ idx: Int32) -> Double? {
        sqlite3_column_type(stmt, idx) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, idx)
    }

    private func decodeTags(_ raw: String) -> [String] {
        guard let data = raw.data(using: .utf8),
              let arr = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return arr
    }

    // MARK: - 1. 额度样本记录与差值

    func recordSnapshots(_ usages: [ProviderUsage], now: Date = Date()) {
        lock.lock()
        defer { lock.unlock() }
        guard let db = openDB() else { return }
        defer { sqlite3_close(db) }

        for usage in usages where usage.ok {
            let key = usage.kind.rawValue
            let name = usage.kind.displayName
            for w in usage.windows {
                insertSampleIfNeeded(db, QuotaSample(
                    ts: now, providerKey: key, windowName: w.name, percent: w.percent,
                    used: w.used, total: w.total, unit: w.unit, resetTime: w.resetTime), providerName: name)
            }
            if let bal = usage.balance {
                insertSampleIfNeeded(db, QuotaSample(
                    ts: now, providerKey: key, windowName: "balance", percent: 0,
                    balance: bal, balanceUnit: usage.balanceUnit, currency: usage.currency), providerName: name)
            }
        }
    }

    private func insertSampleIfNeeded(_ db: OpaquePointer?, _ s: QuotaSample, providerName: String) {
        // 与上一条完全相同且间隔 < 5 分钟则去抖；数值有变化立即写
        if let stmt = prepare(db, "SELECT ts, percent, used, balance, reset_ts FROM quota_samples WHERE provider_key=? AND window_name=? ORDER BY ts DESC LIMIT 1") {
            bindText(stmt, 1, s.providerKey)
            bindText(stmt, 2, s.windowName)
            if sqlite3_step(stmt) == SQLITE_ROW {
                let lastTs = sqlite3_column_double(stmt, 0)
                let lastPct = sqlite3_column_double(stmt, 1)
                let lastUsed = colOptDouble(stmt, 2)
                let lastBal = colOptDouble(stmt, 3)
                let lastReset = colOptDouble(stmt, 4)
                sqlite3_finalize(stmt)
                let dt = s.ts.timeIntervalSince1970 - lastTs
                let sameValues = abs(lastPct - s.percent) < 0.001
                    && lastUsed == s.used && lastBal == s.balance
                    && ((lastReset == nil && s.resetTime == nil) || (abs((lastReset ?? 0) - (s.resetTime?.timeIntervalSince1970 ?? 0)) < 1 && (lastReset != nil) == (s.resetTime != nil)))
                if sameValues && dt >= -60 && dt < 300 { return }
            } else {
                sqlite3_finalize(stmt)
            }
        } else { return }

        guard let ins = prepare(db, """
            INSERT INTO quota_samples(ts, provider_key, provider_name, window_name, percent, used, total, unit, reset_ts, balance, balance_unit, currency)
            VALUES(?,?,?,?,?,?,?,?,?,?,?,?)
            """) else { return }
        defer { sqlite3_finalize(ins) }
        sqlite3_bind_double(ins, 1, s.ts.timeIntervalSince1970)
        bindText(ins, 2, s.providerKey)
        bindText(ins, 3, providerName)
        bindText(ins, 4, s.windowName)
        sqlite3_bind_double(ins, 5, s.percent)
        bindOptDouble(ins, 6, s.used)
        bindOptDouble(ins, 7, s.total)
        bindOptText(ins, 8, s.unit)
        bindOptDouble(ins, 9, s.resetTime?.timeIntervalSince1970)
        bindOptDouble(ins, 10, s.balance)
        bindOptText(ins, 11, s.balanceUnit)
        bindOptText(ins, 12, s.currency)
        sqlite3_step(ins)
    }

    // MARK: - 2. Hermes 本地 token 账本同步

    private struct HermesRow {
        var key: String
        var sessionID: String
        var model: String
        var billingProvider: String
        var baseURL: String
        var task: String
        var totals: DailyTokenTotals
        var firstSeen: TimeInterval
        var lastSeen: TimeInterval
        var title: String
        var source: String
        var attr: ProviderAttribution
    }

    private struct Cursor {
        var totals: DailyTokenTotals
        var lastSeen: TimeInterval
    }

    @discardableResult
    func syncLocalTokens(stateDBURL: URL, now: Date = Date()) -> Int {
        // 1) 只读打开 Hermes state.db（不锁库、不改数据）
        var hdb: OpaquePointer?
        let uri = stateDBURL.absoluteString.hasPrefix("file:") ? stateDBURL.absoluteString : "file:\(stateDBURL.path)?mode=ro"
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(uri, &hdb, flags, nil) == SQLITE_OK else {
            if let hdb { sqlite3_close(hdb) }
            return 0
        }
        sqlite3_busy_timeout(hdb, 2000)
        exec(hdb, "PRAGMA query_only = ON;")
        defer { sqlite3_close(hdb) }

        let sql = """
            SELECT u.session_id, u.model, u.billing_provider, u.billing_base_url, u.billing_mode, u.task,
                   u.api_call_count, u.input_tokens, u.output_tokens, u.cache_read_tokens,
                   u.cache_write_tokens, u.reasoning_tokens, u.first_seen, u.last_seen,
                   s.title, s.source, s.billing_provider, s.billing_base_url
            FROM session_model_usage u
            LEFT JOIN sessions s ON s.id = u.session_id
            """
        guard let stmt = prepare(hdb, sql) else { return 0 }
        var rows: [HermesRow] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let sid = colText(stmt, 0)
            let model = colText(stmt, 1)
            let bp = colText(stmt, 2)
            let base = colText(stmt, 3)
            let mode = colText(stmt, 4)
            let task = colText(stmt, 5)
            let key = [sid, model, bp, base, mode, task].joined(separator: "\u{1F}")
            let uncached = sqlite3_column_int64(stmt, 7)
            let outTok = sqlite3_column_int64(stmt, 8)
            let cr = sqlite3_column_int64(stmt, 9)
            let cw = sqlite3_column_int64(stmt, 10)
            let rea = sqlite3_column_int64(stmt, 11)
            let calls = sqlite3_column_int64(stmt, 6)
            let fs = sqlite3_column_type(stmt, 12) == SQLITE_NULL ? 0 : sqlite3_column_double(stmt, 12)
            let ls = sqlite3_column_type(stmt, 13) == SQLITE_NULL ? 0 : sqlite3_column_double(stmt, 13)
            let firstSeen = fs > 0 ? fs : (ls > 0 ? ls : now.timeIntervalSince1970)
            let lastSeen = ls >= firstSeen ? ls : firstSeen
            let sBP = colText(stmt, 16)
            let sBase = colText(stmt, 17)
            let effBP = bp.isEmpty ? sBP : bp
            let effBase = base.isEmpty ? sBase : base
            let title = colText(stmt, 14)
            let source = colText(stmt, 15)
            rows.append(HermesRow(
                key: key, sessionID: sid, model: model, billingProvider: effBP, baseURL: effBase, task: task,
                totals: DailyTokenTotals(uncachedInput: uncached, cacheRead: cr, cacheWrite: cw,
                                         output: outTok, reasoning: rea, calls: calls),
                firstSeen: firstSeen, lastSeen: lastSeen, title: title, source: source,
                attr: ProviderAttribution.attribute(billingProvider: effBP, baseURL: effBase, model: model)))
        }
        sqlite3_finalize(stmt)
        guard !rows.isEmpty else { return 0 }

        lock.lock()
        defer { lock.unlock() }
        guard let db = openDB() else { return 0 }
        defer { sqlite3_close(db) }

        // 现有游标
        var cursors: [String: Cursor] = [:]
        if let cs = prepare(db, "SELECT row_key, uncached_input, cache_read, cache_write, output_tokens, reasoning, calls, last_seen FROM hermes_cursors") {
            while sqlite3_step(cs) == SQLITE_ROW {
                let k = colText(cs, 0)
                cursors[k] = Cursor(
                    totals: DailyTokenTotals(uncachedInput: sqlite3_column_int64(cs, 1),
                                             cacheRead: sqlite3_column_int64(cs, 2),
                                             cacheWrite: sqlite3_column_int64(cs, 3),
                                             output: sqlite3_column_int64(cs, 4),
                                             reasoning: sqlite3_column_int64(cs, 5),
                                             calls: sqlite3_column_int64(cs, 6)),
                    lastSeen: sqlite3_column_double(cs, 7))
            }
            sqlite3_finalize(cs)
        }

        exec(db, "BEGIN IMMEDIATE")
        var touchedRows = 0

        for r in rows {
            // 更新会话元信息
            upsertSessionMeta(db, sessionID: r.sessionID, title: r.title, source: r.source, now: now.timeIntervalSince1970)

            let current = r.totals
            if let cur = cursors[r.key] {
                let delta = current.subtractingClamped(cur.totals)
                if !delta.isZero {
                    // 增量 delta 归到该批最后调用时间 last_seen 所在自然日：
                    // 即使 App 关掉一天后才同步，昨天深夜跑的 token 也归昨天而不是今天。
                    let lsDate = Date(timeIntervalSince1970: min(max(r.lastSeen, r.firstSeen), now.timeIntervalSince1970))
                    let day = UsageFormat.dayKey(lsDate, calendar: calendar)
                    addSlice(db, day: day, attr: r.attr, model: r.model, sessionID: r.sessionID, task: r.task,
                             totals: delta, approx: false)
                    touchedRows += 1
                }
            } else {
                // 首次见到该行：同日行精确归当日；跨天行按重叠时长分摊（标记 approx），总量严格守恒
                if !current.isZero {
                    spreadBackfill(db, remaining: current, row: r, now: now)
                }
                touchedRows += 1
            }

            // 写回游标（存最新累计值与 last_seen）
            upsertCursor(db, rowKey: r.key, totals: current, lastSeen: r.lastSeen, now: now.timeIntervalSince1970)
        }

        exec(db, "COMMIT")
        return touchedRows
    }

    private func spreadBackfill(_ db: OpaquePointer?, remaining: DailyTokenTotals, row r: HermesRow, now: Date) {
        let start = r.firstSeen
        let end = min(max(r.lastSeen, start), now.timeIntervalSince1970)
        let sDay = UsageFormat.dayKey(Date(timeIntervalSince1970: start), calendar: calendar)
        let eDay = UsageFormat.dayKey(Date(timeIntervalSince1970: end), calendar: calendar)

        if sDay == eDay || end <= start {
            addSlice(db, day: eDay, attr: r.attr, model: r.model, sessionID: r.sessionID, task: r.task,
                     totals: remaining, approx: false)
            return
        }

        // 跨天行：按各天重叠秒数比例分摊，标记 approx=1
        var cursor = start
        while cursor < end {
            let dayStart = calendar.startOfDay(for: Date(timeIntervalSince1970: cursor))
            let nextMidnight = calendar.date(byAdding: .day, value: 1, to: dayStart)?.timeIntervalSince1970
                ?? (dayStart.timeIntervalSince1970 + 86400)
            let segEnd = min(end, nextMidnight)
            if segEnd > cursor {
                let dayStr = UsageFormat.dayKey(Date(timeIntervalSince1970: cursor), calendar: calendar)
                let frac = (segEnd - cursor) / (end - start)
                addSlice(db, day: dayStr, attr: r.attr, model: r.model, sessionID: r.sessionID, task: r.task,
                         totals: remaining.scaled(by: frac), approx: true)
            }
            cursor = segEnd
        }
    }

    private func addSlice(_ db: OpaquePointer?, day: String, attr: ProviderAttribution, model: String,
                          sessionID: String, task: String, totals: DailyTokenTotals, approx: Bool) {
        guard !totals.isZero else { return }
        guard let stmt = prepare(db, """
            INSERT INTO token_slices(day, provider_key, provider_name, is_local, model, session_id, task, approx,
              uncached_input, cache_read, cache_write, output_tokens, reasoning, calls)
            VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(day, provider_key, model, session_id, task) DO UPDATE SET
              approx = MAX(token_slices.approx, excluded.approx),
              uncached_input = token_slices.uncached_input + excluded.uncached_input,
              cache_read = token_slices.cache_read + excluded.cache_read,
              cache_write = token_slices.cache_write + excluded.cache_write,
              output_tokens = token_slices.output_tokens + excluded.output_tokens,
              reasoning = token_slices.reasoning + excluded.reasoning,
              calls = token_slices.calls + excluded.calls
            """) else { return }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, day)
        bindText(stmt, 2, attr.key)
        bindText(stmt, 3, attr.displayName)
        sqlite3_bind_int(stmt, 4, attr.isLocal ? 1 : 0)
        bindText(stmt, 5, model)
        bindText(stmt, 6, sessionID)
        bindText(stmt, 7, task)
        sqlite3_bind_int(stmt, 8, approx ? 1 : 0)
        sqlite3_bind_int64(stmt, 9, totals.uncachedInput)
        sqlite3_bind_int64(stmt, 10, totals.cacheRead)
        sqlite3_bind_int64(stmt, 11, totals.cacheWrite)
        sqlite3_bind_int64(stmt, 12, totals.output)
        sqlite3_bind_int64(stmt, 13, totals.reasoning)
        sqlite3_bind_int64(stmt, 14, totals.calls)
        if sqlite3_step(stmt) != SQLITE_DONE {
            NSLog("QuotaBar UsageLedger 写 token_slices 失败: %s", sqlite3_errmsg(db))
        }
    }

    private func upsertCursor(_ db: OpaquePointer?, rowKey: String, totals: DailyTokenTotals, lastSeen: TimeInterval, now: TimeInterval) {
        guard let stmt = prepare(db, """
            INSERT INTO hermes_cursors(row_key, uncached_input, cache_read, cache_write, output_tokens, reasoning, calls, last_seen, synced_at)
            VALUES(?,?,?,?,?,?,?,?,?)
            ON CONFLICT(row_key) DO UPDATE SET
              uncached_input=excluded.uncached_input, cache_read=excluded.cache_read, cache_write=excluded.cache_write,
              output_tokens=excluded.output_tokens, reasoning=excluded.reasoning, calls=excluded.calls,
              last_seen=excluded.last_seen, synced_at=excluded.synced_at
            """) else { return }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, rowKey)
        sqlite3_bind_int64(stmt, 2, totals.uncachedInput)
        sqlite3_bind_int64(stmt, 3, totals.cacheRead)
        sqlite3_bind_int64(stmt, 4, totals.cacheWrite)
        sqlite3_bind_int64(stmt, 5, totals.output)
        sqlite3_bind_int64(stmt, 6, totals.reasoning)
        sqlite3_bind_int64(stmt, 7, totals.calls)
        sqlite3_bind_double(stmt, 8, lastSeen)
        sqlite3_bind_double(stmt, 9, now)
        sqlite3_step(stmt)
    }

    private func upsertSessionMeta(_ db: OpaquePointer?, sessionID: String, title: String, source: String, now: TimeInterval) {
        guard !title.isEmpty || !source.isEmpty else { return }
        guard let stmt = prepare(db, """
            INSERT INTO session_meta(session_id, title, source, updated_at) VALUES(?,?,?,?)
            ON CONFLICT(session_id) DO UPDATE SET title=excluded.title, source=excluded.source, updated_at=excluded.updated_at
            """) else { return }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, sessionID)
        bindText(stmt, 2, title)
        bindText(stmt, 3, source)
        sqlite3_bind_double(stmt, 4, now)
        sqlite3_step(stmt)
    }

    // MARK: - 3. CommandCode 官方按天汇总

    func officialSummary(providerKey: String, day: String) -> OfficialDailySummary? {
        lock.lock()
        defer { lock.unlock() }
        guard let db = openDB() else { return nil }
        defer { sqlite3_close(db) }
        return readOfficial(db, providerKey: providerKey, day: day)
    }

    private func readOfficial(_ db: OpaquePointer?, providerKey: String, day: String) -> OfficialDailySummary? {
        guard let stmt = prepare(db, "SELECT input_tokens, output_tokens, cost_credits, requests, monthly_credits, purchased_credits, free_credits, is_final FROM official_daily WHERE provider_key=? AND day=?") else { return nil }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, providerKey)
        bindText(stmt, 2, day)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return OfficialDailySummary(
            inputTokens: sqlite3_column_int64(stmt, 0), outputTokens: sqlite3_column_int64(stmt, 1),
            costCredits: sqlite3_column_double(stmt, 2), requests: sqlite3_column_int64(stmt, 3),
            monthlyCredits: sqlite3_column_double(stmt, 4), purchasedCredits: sqlite3_column_double(stmt, 5),
            freeCredits: sqlite3_column_double(stmt, 6), isFinal: sqlite3_column_int(stmt, 7) != 0)
    }

    private func writeOfficial(_ db: OpaquePointer?, providerKey: String, day: String, s: OfficialDailySummary, now: TimeInterval) {
        guard let stmt = prepare(db, """
            INSERT INTO official_daily(provider_key, day, input_tokens, output_tokens, cost_credits, requests,
              monthly_credits, purchased_credits, free_credits, is_final, fetched_at)
            VALUES(?,?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(provider_key, day) DO UPDATE SET
              input_tokens=excluded.input_tokens, output_tokens=excluded.output_tokens,
              cost_credits=excluded.cost_credits, requests=excluded.requests,
              monthly_credits=excluded.monthly_credits, purchased_credits=excluded.purchased_credits,
              free_credits=excluded.free_credits, is_final=excluded.is_final, fetched_at=excluded.fetched_at
            """) else { return }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, providerKey)
        bindText(stmt, 2, day)
        sqlite3_bind_int64(stmt, 3, s.inputTokens)
        sqlite3_bind_int64(stmt, 4, s.outputTokens)
        sqlite3_bind_double(stmt, 5, s.costCredits)
        sqlite3_bind_int64(stmt, 6, s.requests)
        sqlite3_bind_double(stmt, 7, s.monthlyCredits)
        sqlite3_bind_double(stmt, 8, s.purchasedCredits)
        sqlite3_bind_double(stmt, 9, s.freeCredits)
        sqlite3_bind_int(stmt, 10, s.isFinal ? 1 : 0)
        sqlite3_bind_double(stmt, 11, now)
        sqlite3_step(stmt)
    }

    @discardableResult
    func applyCommandCodeBoundaries(_ boundaries: [(day: String, cum: CommandCodeCum)], now: Date = Date()) -> Int {
        lock.lock()
        defer { lock.unlock() }
        guard let db = openDB() else { return 0 }
        defer { sqlite3_close(db) }

        var byDay: [String: CommandCodeCum] = [:]
        for b in boundaries { byDay[b.day] = b.cum }
        let days = byDay.keys.sorted()
        let todayKey = UsageFormat.dayKey(now, calendar: calendar)
        var written = 0

        for day in days {
            guard let start = UsageFormat.parseDay(day, calendar: calendar),
                  let nextDate = calendar.date(byAdding: .day, value: 1, to: start) else { continue }
            let nextKey = UsageFormat.dayKey(nextDate, calendar: calendar)
            let cum = byDay[day]!

            if day < todayKey {
                // 必须是相邻下一自然日边界，防止把多天累计差塞进单日
                guard let nextCum = byDay[nextKey] else { continue }
                let s = CommandCodeDailyMath.dayUsage(earlierCum: cum, laterCum: nextCum, isFinal: true)
                writeOfficial(db, providerKey: "commandcode", day: day, s: s, now: now.timeIntervalSince1970)
                written += 1
            } else if day == todayKey {
                let s = CommandCodeDailyMath.dayUsage(earlierCum: cum, laterCum: nil, isFinal: false)
                writeOfficial(db, providerKey: "commandcode", day: day, s: s, now: now.timeIntervalSince1970)
                written += 1
            }
        }
        return written
    }

    /// 同步 CommandCode 官方按天汇总：历史天（is_final=1）落盘后不再请求，今天每次刷新。
    /// `since` 参数必须传 UTC `...Z` 格式（实测带 `+08:00` 偏移会被服务端算成 0）。
    func syncCommandCodeOfficial(credential: ProviderCredentials, daysBack: Int = 31, now: Date = Date()) async throws -> Int {
        guard credential.kind == .commandCode, let key = credential.apiKey, !key.isEmpty else { return 0 }

        // 1) orgId（个人 Key 通常为空；失败容忍为 ""）
        var orgID = ""
        if let who = try? await ccGetJSON(path: "/alpha/whoami?limits=1", key: key, orgID: nil) {
            if let org = who["org"] as? [String: Any], let id = JSONUtil.string(org, "id") { orgID = id }
        }

        // 2) 找出还需要请求的本地零点边界
        var allDays: [String] = []
        for offset in stride(from: max(1, daysBack), through: 0, by: -1) {
            if let d = calendar.date(byAdding: .day, value: -offset, to: now) {
                allDays.append(UsageFormat.dayKey(d, calendar: calendar))
            }
        }
        let todayKey = UsageFormat.dayKey(now, calendar: calendar)

        let finalDays: Set<String> = cachedFinalOfficialDays()

        var neededDates: Set<TimeInterval> = []
        for day in allDays {
            guard let start = UsageFormat.parseDay(day, calendar: calendar),
                  let next = calendar.date(byAdding: .day, value: 1, to: start) else { continue }
            if day == todayKey {
                neededDates.insert(start.timeIntervalSince1970)
            } else if !finalDays.contains(day) {
                neededDates.insert(start.timeIntervalSince1970)
                neededDates.insert(next.timeIntervalSince1970)
            }
        }
        let sortedDates = neededDates.sorted().map { Date(timeIntervalSince1970: $0) }
        guard !sortedDates.isEmpty else { return 0 }

        let utcFmt = DateFormatter()
        utcFmt.locale = Locale(identifier: "en_US_POSIX")
        utcFmt.timeZone = TimeZone(identifier: "UTC")
        utcFmt.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"

        // 3) 小批量并发拉取（每批 6 个，批内同时发出减小时间差；summary 查询本身不消耗 token 额度）
        var cumByDay: [String: CommandCodeCum] = [:]
        var lastError: Error?
        let batchSize = 6
        var idx = 0
        while idx < sortedDates.count {
            let slice = Array(sortedDates[idx..<min(sortedDates.count, idx + batchSize)])
            await withTaskGroup(of: (String, Result<CommandCodeCum, Error>).self) { group in
                for date in slice {
                    let since = utcFmt.string(from: date)
                    let localDay = UsageFormat.dayKey(date, calendar: calendar)
                    group.addTask { [key, orgID] in
                        do {
                            var items = [URLQueryItem(name: "since", value: since)]
                            if !orgID.isEmpty { items.append(URLQueryItem(name: "orgId", value: orgID)) }
                            let path = "/alpha/usage/summary?" + (items.compactMap { item -> String? in
                                guard let v = item.value else { return nil }
                                return "\(item.name)=\(v.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? v)"
                            }.joined(separator: "&"))
                            let json = try await Self.fetchCCJSON(path: path, key: key)
                            let cum = try CommandCodeDailyMath.parseSummary(json)
                            return (localDay, .success(cum))
                        } catch {
                            return (localDay, .failure(error))
                        }
                    }
                }
                for await (day, result) in group {
                    switch result {
                    case .success(let cum): cumByDay[day] = cum
                    case .failure(let err): lastError = err
                    }
                }
            }
            idx += batchSize
        }

        let ordered = sortedDates.compactMap { d -> (day: String, cum: CommandCodeCum)? in
            let day = UsageFormat.dayKey(d, calendar: calendar)
            guard let cum = cumByDay[day] else { return nil }
            return (day, cum)
        }
        let written = applyCommandCodeBoundaries(ordered, now: now)
        if written == 0, let lastError { throw lastError }
        return written
    }

    private func cachedFinalOfficialDays() -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        var result: Set<String> = []
        if let db = openDB() {
            if let stmt = prepare(db, "SELECT day FROM official_daily WHERE provider_key='commandcode' AND is_final=1") {
                while sqlite3_step(stmt) == SQLITE_ROW { result.insert(colText(stmt, 0)) }
                sqlite3_finalize(stmt)
            }
            sqlite3_close(db)
        }
        return result
    }

    private func ccGetJSON(path: String, key: String, orgID: String?) async throws -> [String: Any] {
        var p = path
        if let orgID, !orgID.isEmpty, !path.contains("orgId=") {
            p += (path.contains("?") ? "&" : "?") + "orgId=" + (orgID.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? orgID)
        }
        return try await Self.fetchCCJSON(path: p, key: key)
    }

    private static func fetchCCJSON(path: String, key: String) async throws -> [String: Any] {
        guard let url = URL(string: "https://api.commandcode.ai" + path) else {
            throw CommandCodeSummaryError.invalidResponse("URL 构造失败")
        }
        var req = URLRequest(url: url)
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.timeoutInterval = 15
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 20
        let session = URLSession(configuration: config)

        var lastErr: Error?
        for attempt in 0..<2 {
            do {
                let (data, resp) = try await session.data(for: req)
                let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                    throw CommandCodeSummaryError.invalidResponse("HTTP \(status) 非 JSON")
                }
                if status == 200 { return json }
                lastErr = CommandCodeSummaryError.invalidResponse("HTTP \(status)")
            } catch {
                lastErr = error
            }
            if attempt == 0 { try? await Task.sleep(nanoseconds: 800_000_000) }
        }
        throw lastErr ?? CommandCodeSummaryError.invalidResponse("请求失败")
    }

    // MARK: - 4. 备注与聚合读取

    func saveNote(day: String, providerKey: String, note: String, tags: [String], now: Date = Date()) {
        lock.lock()
        defer { lock.unlock() }
        guard let db = openDB() else { return }
        defer { sqlite3_close(db) }

        let cleanNote = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTags = tags.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if cleanNote.isEmpty && cleanTags.isEmpty {
            if let stmt = prepare(db, "DELETE FROM notes WHERE day=? AND provider_key=?") {
                bindText(stmt, 1, day)
                bindText(stmt, 2, providerKey)
                sqlite3_step(stmt)
                sqlite3_finalize(stmt)
            }
            return
        }

        let tagData = (try? JSONEncoder().encode(cleanTags)) ?? Data("[]".utf8)
        let tagStr = String(data: tagData, encoding: .utf8) ?? "[]"
        let name: String
        if providerKey == "*" {
            name = "全天备注"
        } else {
            name = ProviderAttribution.knownDisplayName(for: providerKey)
        }
        guard let stmt = prepare(db, """
            INSERT INTO notes(day, provider_key, provider_name, note, tags, updated_at) VALUES(?,?,?,?,?,?)
            ON CONFLICT(day, provider_key) DO UPDATE SET note=excluded.note, tags=excluded.tags, updated_at=excluded.updated_at
            """) else { return }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, day)
        bindText(stmt, 2, providerKey)
        bindText(stmt, 3, name)
        bindText(stmt, 4, note)
        bindText(stmt, 5, tagStr)
        sqlite3_bind_double(stmt, 6, now.timeIntervalSince1970)
        sqlite3_step(stmt)
    }

    func savedNote(day: String, providerKey: String) -> (note: String, tags: [String])? {
        lock.lock()
        defer { lock.unlock() }
        guard let db = openDB() else { return nil }
        defer { sqlite3_close(db) }
        guard let stmt = prepare(db, "SELECT note, tags FROM notes WHERE day=? AND provider_key=?") else { return nil }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, day)
        bindText(stmt, 2, providerKey)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return (colText(stmt, 0), decodeTags(colText(stmt, 1)))
    }

    func recentNotes(limit: Int = 20) -> [RecentNoteEntry] {
        lock.lock()
        defer { lock.unlock() }
        guard let db = openDB(), let stmt = prepare(db,
            "SELECT day, provider_key, provider_name, note, tags, updated_at FROM notes ORDER BY updated_at DESC LIMIT \(max(1, min(200, limit)))") else { return [] }
        defer { sqlite3_close(db); sqlite3_finalize(stmt) }
        var out: [RecentNoteEntry] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(RecentNoteEntry(
                day: colText(stmt, 0), providerKey: colText(stmt, 1), providerName: colText(stmt, 2),
                note: colText(stmt, 3), tags: decodeTags(colText(stmt, 4)),
                updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 5))))
        }
        return out
    }

    func activitySummaries(lastDays: Int, endingOn endDay: String) -> [DayActivitySummary] {
        guard let endDate = UsageFormat.parseDay(endDay, calendar: calendar) else { return [] }
        let count = max(1, min(60, lastDays))
        var days: [String] = []
        for offset in stride(from: count - 1, through: 0, by: -1) {
            if let d = calendar.date(byAdding: .day, value: -offset, to: endDate) {
                days.append(UsageFormat.dayKey(d, calendar: calendar))
            }
        }
        return days.map { loadReport(for: $0).summary() }
    }

    private struct SliceRow {
        var providerKey: String
        var providerName: String
        var isLocal: Bool
        var model: String
        var sessionID: String
        var task: String
        var approx: Bool
        var totals: DailyTokenTotals
        var title: String
        var source: String
    }

    func loadReport(for day: String, now: Date = Date()) -> DailyUsageReport {
        lock.lock()
        defer { lock.unlock() }
        guard let db = openDB() else { return DailyUsageReport(day: day, generatedAt: now) }
        defer { sqlite3_close(db) }

        guard let dayStart = UsageFormat.parseDay(day, calendar: calendar),
              let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart) else {
            return DailyUsageReport(day: day, generatedAt: now)
        }

        // 1) token_slices + session_meta
        struct Agg {
            var providerName = ""
            var kind: ProviderKind?
            var isLocal = false
            var totals = DailyTokenTotals()
            var hasApprox = false
            var models: [String: DailyTokenTotals] = [:]
            var tasks: [String: DailyTokenTotals] = [:]
            var sessions: [String: (title: String, source: String, totals: DailyTokenTotals, models: Set<String>)] = [:]
        }
        var groups: [String: Agg] = [:]
        var localAgg = Agg()
        localAgg.isLocal = true

        if let stmt = prepare(db, """
            SELECT t.provider_key, t.provider_name, t.is_local, t.model, t.session_id, t.task, t.approx,
                   t.uncached_input, t.cache_read, t.cache_write, t.output_tokens, t.reasoning, t.calls,
                   COALESCE(m.title, ''), COALESCE(m.source, '')
            FROM token_slices t
            LEFT JOIN session_meta m ON m.session_id = t.session_id
            WHERE t.day = ?
            """) {
            bindText(stmt, 1, day)
            while sqlite3_step(stmt) == SQLITE_ROW {
                let r = SliceRow(
                    providerKey: colText(stmt, 0), providerName: colText(stmt, 1),
                    isLocal: sqlite3_column_int(stmt, 2) != 0, model: colText(stmt, 3),
                    sessionID: colText(stmt, 4), task: colText(stmt, 5),
                    approx: sqlite3_column_int(stmt, 6) != 0,
                    totals: DailyTokenTotals(uncachedInput: sqlite3_column_int64(stmt, 7),
                                             cacheRead: sqlite3_column_int64(stmt, 8),
                                             cacheWrite: sqlite3_column_int64(stmt, 9),
                                             output: sqlite3_column_int64(stmt, 10),
                                             reasoning: sqlite3_column_int64(stmt, 11),
                                             calls: sqlite3_column_int64(stmt, 12)),
                    title: colText(stmt, 13), source: colText(stmt, 14))

                if r.isLocal {
                    localAgg.totals += r.totals
                    localAgg.models[r.model, default: DailyTokenTotals()] += r.totals
                    var s = localAgg.sessions[r.sessionID] ?? (r.title, r.source, DailyTokenTotals(), [])
                    s.totals += r.totals
                    s.models.insert(r.model)
                    if s.title.isEmpty { s.title = r.title }
                    if s.source.isEmpty { s.source = r.source }
                    localAgg.sessions[r.sessionID] = s
                } else {
                    var g = groups[r.providerKey] ?? Agg()
                    if g.providerName.isEmpty { g.providerName = r.providerName }
                    if g.kind == nil { g.kind = ProviderKind(rawValue: r.providerKey) }
                    g.totals += r.totals
                    if r.approx { g.hasApprox = true }
                    g.models[r.model, default: DailyTokenTotals()] += r.totals
                    g.tasks[r.task, default: DailyTokenTotals()] += r.totals
                    var s = g.sessions[r.sessionID] ?? (r.title, r.source, DailyTokenTotals(), [])
                    s.totals += r.totals
                    s.models.insert(r.model)
                    if s.title.isEmpty { s.title = r.title }
                    if s.source.isEmpty { s.source = r.source }
                    g.sessions[r.sessionID] = s
                    groups[r.providerKey] = g
                }
            }
            sqlite3_finalize(stmt)
        }

        func modelSlices(_ dict: [String: DailyTokenTotals]) -> [ModelUsageSlice] {
            dict.map { ModelUsageSlice(model: $0.key, totals: $0.value) }
                .sorted { $0.totals.totalTokens != $1.totals.totalTokens ? $0.totals.totalTokens > $1.totals.totalTokens : $0.model < $1.model }
        }
        func sessionSlices(_ dict: [String: (title: String, source: String, totals: DailyTokenTotals, models: Set<String>)]) -> [SessionUsageSlice] {
            dict.map { sid, v in
                let mLabel: String
                if v.models.count == 1, let only = v.models.first { mLabel = only }
                else { mLabel = (v.models.sorted().first ?? "多模型") + " 等\(v.models.count)个模型" }
                return SessionUsageSlice(sessionID: sid, title: v.title, source: v.source, model: mLabel, totals: v.totals)
            }
            .sorted { $0.totals.totalTokens != $1.totals.totalTokens ? $0.totals.totalTokens > $1.totals.totalTokens : $0.sessionID < $1.sessionID }
        }

        // 2) 官方日汇总
        var officials: [String: OfficialDailySummary] = [:]
        if let stmt = prepare(db, "SELECT provider_key, input_tokens, output_tokens, cost_credits, requests, monthly_credits, purchased_credits, free_credits, is_final FROM official_daily WHERE day=?") {
            bindText(stmt, 1, day)
            while sqlite3_step(stmt) == SQLITE_ROW {
                let pk = colText(stmt, 0)
                officials[pk] = OfficialDailySummary(
                    inputTokens: sqlite3_column_int64(stmt, 1), outputTokens: sqlite3_column_int64(stmt, 2),
                    costCredits: sqlite3_column_double(stmt, 3), requests: sqlite3_column_int64(stmt, 4),
                    monthlyCredits: sqlite3_column_double(stmt, 5), purchasedCredits: sqlite3_column_double(stmt, 6),
                    freeCredits: sqlite3_column_double(stmt, 7), isFinal: sqlite3_column_int(stmt, 8) != 0)
            }
            sqlite3_finalize(stmt)
        }

        // 3) 额度样本差值（加载足够早的样本以闭合跨午夜区间）
        var samplesByProvider: [String: [QuotaSample]] = [:]
        var sampleNames: [String: String] = [:]
        let minSampleTs = dayStart.addingTimeInterval(-3 * 86400).timeIntervalSince1970
        if let stmt = prepare(db, "SELECT provider_key, provider_name, window_name, percent, used, total, unit, reset_ts, balance, balance_unit, currency, ts FROM quota_samples WHERE ts >= ? ORDER BY ts ASC") {
            sqlite3_bind_double(stmt, 1, minSampleTs)
            while sqlite3_step(stmt) == SQLITE_ROW {
                let pk = colText(stmt, 0)
                let pname = colText(stmt, 1)
                if sampleNames[pk] == nil && !pname.isEmpty { sampleNames[pk] = pname }
                let reset: Date? = colOptDouble(stmt, 7).map { Date(timeIntervalSince1970: $0) }
                samplesByProvider[pk, default: []].append(QuotaSample(
                    ts: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 11)),
                    providerKey: pk, windowName: colText(stmt, 2), percent: sqlite3_column_double(stmt, 3),
                    used: colOptDouble(stmt, 4), total: colOptDouble(stmt, 5), unit: colText(stmt, 6).isEmpty ? nil : colText(stmt, 6),
                    resetTime: reset, balance: colOptDouble(stmt, 8),
                    balanceUnit: colText(stmt, 9).isEmpty ? nil : colText(stmt, 9),
                    currency: colText(stmt, 10).isEmpty ? nil : colText(stmt, 10)))
            }
            sqlite3_finalize(stmt)
        }
        var deltasByProvider: [String: [DailyQuotaDelta]] = [:]
        for (pk, list) in samplesByProvider {
            let d = QuotaDeltaCalculator.compute(samples: list, dayStart: dayStart, dayEnd: dayEnd)
            if !d.isEmpty { deltasByProvider[pk] = d }
        }

        // 4) 备注
        var noteMap: [String: (note: String, tags: [String])] = [:]
        if let stmt = prepare(db, "SELECT provider_key, note, tags FROM notes WHERE day=?") {
            bindText(stmt, 1, day)
            while sqlite3_step(stmt) == SQLITE_ROW {
                noteMap[colText(stmt, 0)] = (colText(stmt, 1), decodeTags(colText(stmt, 2)))
            }
            sqlite3_finalize(stmt)
        }

        // 汇总成 providers（有 token / 官方 / 差值 / 备注任一即显示）
        let allKeys = Set(groups.keys).union(officials.keys).union(deltasByProvider.keys).union(noteMap.keys.filter { $0 != "*" })
        var providers: [DailyProviderUsage] = []
        for key in allKeys {
            let g = groups[key]
            let note = noteMap[key] ?? ("", [])
            let official = officials[key]
            let deltas = deltasByProvider[key] ?? []
            let tokens = g?.totals ?? DailyTokenTotals()
            guard tokens.totalTokens > 0 || tokens.calls > 0 || official != nil || !deltas.isEmpty
                    || !note.note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !note.tags.isEmpty else { continue }

            let displayName: String = {
                if let n = g?.providerName, !n.isEmpty { return n }
                if key.hasPrefix("local-") { return key }
                return ProviderAttribution.knownDisplayName(for: key)
            }()
            let tasks = (g?.tasks ?? [:]).map { TaskUsageSlice(task: $0.key, totals: $0.value) }
                .sorted { $0.totals.totalTokens > $1.totals.totalTokens }
            providers.append(DailyProviderUsage(
                providerKey: key, displayName: displayName, kind: g?.kind ?? ProviderKind(rawValue: key),
                tokens: tokens, official: official, quotaDeltas: deltas,
                models: modelSlices(g?.models ?? [:]), sessions: sessionSlices(g?.sessions ?? [:]), tasks: tasks,
                note: note.note, tags: note.tags, hasApproxShare: g?.hasApprox ?? false))
        }
        providers.sort { $0.displayTokenTotal != $1.displayTokenTotal ? $0.displayTokenTotal > $1.displayTokenTotal : $0.displayName < $1.displayName }

        let dayN = noteMap["*"] ?? ("", [])
        let localModels = modelSlices(localAgg.models)
        let localSessions = sessionSlices(localAgg.sessions)
        let hasApprox = providers.contains { $0.hasApproxShare }

        return DailyUsageReport(
            day: day, providers: providers, localTokens: localAgg.totals,
            localModels: localModels, localSessions: localSessions,
            dayNote: dayN.note, dayTags: dayN.tags, hasApproxShare: hasApprox, generatedAt: now)
    }
}