import AppKit
import SwiftUI

/// 简单流式布局：用于快捷标签 chips（macOS 13+ Layout 协议）
private struct FlowLayout: Layout {
    var spacing: CGFloat = 6
    var rowSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? 560
        var x: CGFloat = 0, y: CGFloat = 0, lineH: CGFloat = 0, widest: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x > 0, x + sz.width > maxWidth {
                x = 0; y += lineH + rowSpacing; lineH = 0
            }
            x += sz.width + spacing
            widest = max(widest, x - spacing)
            lineH = max(lineH, sz.height)
        }
        return CGSize(width: proposal.width ?? widest, height: y + lineH)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, lineH: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x > bounds.minX, x + sz.width > bounds.maxX {
                x = bounds.minX; y += lineH + rowSpacing; lineH = 0
            }
            s.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(width: sz.width, height: sz.height))
            x += sz.width + spacing
            lineH = max(lineH, sz.height)
        }
    }
}

/// 「每日用量」Tab：按自然日查看每个供应商的额度/token 消耗、自动归因与优化建议，并支持手写备注。
struct DailyUsageView: View {
    private let ledger = UsageLedger.shared
    private let cal = Calendar.current

    @State private var selectedDay: Date = Calendar.current.startOfDay(for: Date())
    @State private var report: DailyUsageReport?
    @State private var activities: [DayActivitySummary] = []
    @State private var recentNotes: [RecentNoteEntry] = []
    @State private var noteDrafts: [String: String] = [:]
    @State private var tagDrafts: [String: [String]] = [:]
    @State private var toast = ""
    @ObservedObject private var coord = UsageLedgerCoordinator.shared

    private var dayString: String { UsageFormat.dayKey(selectedDay, calendar: cal) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                header

                GroupBox {
                    VStack(alignment: .leading, spacing: 10) {
                        dateNavBar
                        recentStrip
                    }
                    .padding(.top, 2)
                }

                if let report {
                    overviewCard(report)
                    noteEditorBox(
                        title: "全天总备注",
                        icon: "note.text",
                        note: report.dayNote,
                        tags: report.dayTags,
                        draftKey: "\(dayString)|*",
                        placeholder: "给今天整体写一句背景，例如：下午集中改面试项目 + 晚上跑了字幕批处理，所以晚间 token 偏高…",
                        compact: true)

                    if report.providers.isEmpty && report.localTokens.totalTokens == 0 {
                        emptyStateCard
                    } else {
                        ForEach(report.providers) { p in
                            DailyProviderCard(
                                p: p,
                                noteText: bindingNote(day: dayString, providerKey: p.providerKey, fallback: p.note),
                                tagList: bindingTags(day: dayString, providerKey: p.providerKey, fallback: p.tags),
                                onSave: { saveDraft(day: dayString, providerKey: p.providerKey, fallbackNote: p.note, fallbackTags: p.tags) },
                                isSaved: isClean(day: dayString, providerKey: p.providerKey, savedNote: p.note, savedTags: p.tags))
                        }

                        if report.localTokens.totalTokens > 0 {
                            localModelCard(report)
                        }
                    }
                }

                recentNotesCard
            }
            .padding(18)
        }
        .task {
            coord.start()
            reloadLocal()
            // 首次进入若尚未有数据，主动拉一次完整同步（含一次额度快照查询）
            if (report?.providers.isEmpty ?? true), !coord.syncing {
                await coord.refresh(fetchSnapshots: true)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .dailyUsageDidChange)) { _ in
            reloadLocal()
        }
        .onChange(of: selectedDay) { _, _ in
            flushAllDrafts()
            reloadLocal()
        }
        .onDisappear {
            flushAllDrafts()
        }
    }

    // MARK: - 顶部与日期导航

    private var header: some View {
        HStack(alignment: .top) {
            Image(systemName: "calendar.badge.clock")
                .font(.title2)
                .foregroundStyle(.blue)
            VStack(alignment: .leading, spacing: 2) {
                Text("每日用量与备注").font(.headline)
                Text("按自然日看每家额度 / token 消耗、定位消耗来源并写备注复盘")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                if coord.syncing {
                    HStack(spacing: 4) {
                        ProgressView().controlSize(.mini)
                        Text("同步中…").font(.caption2).foregroundStyle(.secondary)
                    }
                } else if !coord.lastSyncText.isEmpty {
                    Text(coord.lastSyncText).font(.caption2).foregroundStyle(.secondary)
                }
                if !toast.isEmpty {
                    Text(toast).font(.caption2).foregroundStyle(.green)
                }
            }
        }
    }

    private var dateNavBar: some View {
        HStack(spacing: 8) {
            Button("‹ 前一天") { shiftDay(-1) }
                .controlSize(.small)
            Image(systemName: "calendar")
                .font(.caption)
                .foregroundStyle(.secondary)
            DatePicker("", selection: $selectedDay, in: ...Date(), displayedComponents: .date)
                .labelsHidden()
                .datePickerStyle(.compact)
                .help("点击日期可打开日历选择任意一天，或用左右按钮/下方日期卡快速切换")
            Button("后一天 ›") { shiftDay(1) }
                .controlSize(.small)
                .disabled(cal.isDateInToday(selectedDay))
            Button("回到今天") { selectedDay = cal.startOfDay(for: Date()) }
                .controlSize(.small)
                .disabled(cal.isDateInToday(selectedDay))

            Spacer()

            Button {
                Task { await coord.refresh(fetchSnapshots: true) }
            } label: {
                Label("刷新", systemImage: "arrow.clockwise")
            }
            .controlSize(.small)
            .disabled(coord.syncing)

            Button {
                copyMarkdown()
            } label: {
                Label("复制日报", systemImage: "doc.on.doc")
            }
            .controlSize(.small)
            .help("复制当前日期的 Markdown 报告，可直接贴到思源日记或发给 AI 分析")
        }
    }

    private var recentStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 7) {
                // 最新在左，打开即可看到最近两周，无需横向滑到底
                ForEach(activities.reversed()) { item in
                    let isSelected = item.day == dayString
                    Button {
                        if let d = UsageFormat.parseDay(item.day, calendar: cal) { selectedDay = d }
                    } label: {
                        VStack(spacing: 3) {
                            HStack(spacing: 3) {
                                Text(item.day == UsageFormat.dayKey(Date(), calendar: cal)
                                     ? "今天"
                                     : UsageFormat.weekdayShort(UsageFormat.parseDay(item.day, calendar: cal) ?? Date(), calendar: cal))
                                    .font(.caption2.weight(.semibold))
                                if item.hasNote {
                                    Image(systemName: "note.text")
                                        .font(.system(size: 9))
                                        .foregroundStyle(isSelected ? Color.white : Color.orange)
                                }
                            }
                            Text(UsageFormat.shortMD(item.day))
                                .font(.system(size: 10))
                                .foregroundStyle(isSelected ? Color.white.opacity(0.9) : Color.secondary)
                            Text(UsageFormat.compactTokens(item.cloudTokens))
                                .font(.system(size: 11, weight: .bold, design: .rounded))
                                .monospacedDigit()
                        }
                        .frame(width: 76)
                        .padding(.vertical, 6)
                        .background(isSelected ? Color.accentColor : Color.secondary.opacity(0.14),
                                    in: RoundedRectangle(cornerRadius: 8))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(isSelected ? Color.clear : Color.secondary.opacity(0.22), lineWidth: 1)
                        )
                        .foregroundStyle(isSelected ? Color.white : Color.primary)
                    }
                    .buttonStyle(.plain)
                    .help("云端 token：\(UsageFormat.tokens(item.cloudTokens))" + (item.hasNote ? "（有备注）" : ""))
                }
            }
            .padding(.vertical, 2)
        }
    }

    // MARK: - 概览与卡片

    private func overviewCard(_ r: DailyUsageReport) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Text(UsageFormat.friendlyDay(r.day, calendar: cal) + (r.day == UsageFormat.dayKey(Date(), calendar: cal) ? " · 今天（进行中）" : ""))
                    .font(.subheadline.weight(.semibold))

                HStack(spacing: 10) {
                    statTile(title: "云端 Token 合计", value: UsageFormat.compactTokens(r.cloudTokens),
                             sub: "官方汇总优先，其余取本机", color: .blue)
                    let localDetail = r.providers.reduce(DailyTokenTotals()) { $0 + $1.tokens }
                    let hit = localDetail.cacheHitRate
                    statTile(title: "本机可归属明细", value: UsageFormat.compactTokens(localDetail.totalTokens),
                             sub: localDetail.totalTokens > 0 ? "缓存命中率 \(UsageFormat.percent(hit))" : "当日无本机明细", color: .indigo)
                    statTile(title: "本地模型 Token", value: UsageFormat.compactTokens(r.localTokens.totalTokens),
                             sub: "不耗云端套餐额度", color: .green)
                    if let cc = r.providers.first(where: { $0.kind == .commandCode })?.official {
                        statTile(title: "CommandCode 消耗", value: "\(UsageFormat.credits(cc.costCredits)) credits",
                                 sub: "官方全账户 \(cc.requests) 次请求", color: .orange)
                    } else {
                        let deltaCount = r.providers.reduce(0) { $0 + $1.quotaDeltas.count }
                        statTile(title: "额度差值指标", value: "\(deltaCount) 项",
                                 sub: "余额/固定窗口采样差值", color: .teal)
                    }
                }

                Text("口径：CommandCode 走官方零点累计差值（含所有客户端）；其它家 token 来自本机 Hermes 明细（同日会话精确落当日，跨天会话按比例分摊并标注），额度差值由定时采样计算（已剔除充值与窗口重置）。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func statTile(title: String, value: String, sub: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.system(size: 16, weight: .bold, design: .rounded)).monospacedDigit()
                .foregroundStyle(color).lineLimit(1).minimumScaleFactor(0.8)
            Text(sub).font(.system(size: 9.5)).foregroundStyle(.secondary).lineLimit(1)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
    }

    private var emptyStateCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                Label("这一天暂时没有可统计的用量记录", systemImage: "tray")
                    .font(.callout.weight(.medium))
                Text("功能上线后每 5 分钟持续记账，之后每一天都会完整。过去的日子：CommandCode 已回填近 31 天官方汇总，本机 Hermes 同日会话也已回填；额度差值自安装后开始采样。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("仍然可以先给这一天写上方「全天总备注」。")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func localModelCard(_ r: DailyUsageReport) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "desktopcomputer").foregroundStyle(.green)
                    Text("本地模型合计").font(.caption.weight(.semibold))
                    Text("\(UsageFormat.tokens(r.localTokens.totalTokens)) token · \(r.localTokens.calls) 次调用")
                        .font(.caption).foregroundStyle(.secondary)
                }
                ForEach(r.localModels.prefix(5)) { m in
                    HStack {
                        Text(m.model).font(.caption).lineLimit(1)
                        Spacer()
                        Text("\(UsageFormat.compactTokens(m.totals.totalTokens)) token · \(m.totals.calls) 次")
                            .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 2)
        } label: {
            Label("本地推理（Strata / Ollama / 内网模型，不消耗云端额度）", systemImage: "bolt.homekit")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.green)
        }
    }

    // MARK: - 最近备注回顾

    private var recentNotesCard: some View {
        GroupBox {
            if recentNotes.isEmpty {
                Text("还没有备注。在上方任意供应商卡片底部写一句「为什么今天消耗这么多」，之后可在这里一键跳回当天。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 2)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(recentNotes.prefix(10)) { entry in
                        Button {
                            if let d = UsageFormat.parseDay(entry.day, calendar: cal) {
                                flushAllDrafts()
                                selectedDay = d
                            }
                        } label: {
                            HStack(alignment: .top, spacing: 8) {
                                Text(entry.day)
                                    .font(.caption.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(.blue)
                                    .frame(width: 76, alignment: .leading)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.providerName).font(.caption.weight(.medium))
                                    if !entry.note.isEmpty {
                                        Text(entry.note).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                    }
                                }
                                Spacer()
                                Image(systemName: "arrow.right.circle")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.top, 2)
            }
        } label: {
            Label("最近备注（点击跳回当天）", systemImage: "clock.arrow.circlepath")
                .font(.subheadline.weight(.semibold))
        }
    }

    // MARK: - 备注编辑器与草稿管理

    private func bindingNote(day: String, providerKey: String, fallback: String) -> Binding<String> {
        let key = "\(day)|\(providerKey)"
        return Binding(
            get: { noteDrafts[key] ?? fallback },
            set: { noteDrafts[key] = $0 }
        )
    }

    private func bindingTags(day: String, providerKey: String, fallback: [String]) -> Binding<[String]> {
        let key = "\(day)|\(providerKey)"
        return Binding(
            get: { tagDrafts[key] ?? fallback },
            set: { tagDrafts[key] = $0 }
        )
    }

    private func isClean(day: String, providerKey: String, savedNote: String, savedTags: [String]) -> Bool {
        let key = "\(day)|\(providerKey)"
        let n = (noteDrafts[key] ?? savedNote).trimmingCharacters(in: .whitespacesAndNewlines)
        let t = tagDrafts[key] ?? savedTags
        let sn = savedNote.trimmingCharacters(in: .whitespacesAndNewlines)
        return n == sn && Set(t) == Set(savedTags)
    }

    private func saveDraft(day: String, providerKey: String, fallbackNote: String, fallbackTags: [String]) {
        let key = "\(day)|\(providerKey)"
        let note = noteDrafts[key] ?? fallbackNote
        let tags = tagDrafts[key] ?? fallbackTags
        ledger.saveNote(day: day, providerKey: providerKey, note: note, tags: tags)
        noteDrafts[key] = note
        tagDrafts[key] = tags
        reloadLocal()
    }

    private func flushAllDrafts() {
        var touched = false
        for (key, draftNote) in noteDrafts {
            guard let sep = key.firstIndex(of: "|") else { continue }
            let day = String(key[key.startIndex..<sep])
            let pk = String(key[key.index(after: sep)...])
            let tags = tagDrafts[key]
            let saved = ledger.savedNote(day: day, providerKey: pk)
            let cleanTags = (tags ?? saved?.tags ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            let savedNote = (saved?.note ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if draftNote.trimmingCharacters(in: .whitespacesAndNewlines) != savedNote || Set(cleanTags) != Set(saved?.tags ?? []) {
                ledger.saveNote(day: day, providerKey: pk, note: draftNote, tags: tags ?? saved?.tags ?? [])
                touched = true
            }
        }
        for (key, draftTags) in tagDrafts where noteDrafts[key] == nil {
            guard let sep = key.firstIndex(of: "|") else { continue }
            let day = String(key[key.startIndex..<sep])
            let pk = String(key[key.index(after: sep)...])
            let saved = ledger.savedNote(day: day, providerKey: pk)
            if Set(draftTags) != Set(saved?.tags ?? []) {
                ledger.saveNote(day: day, providerKey: pk, note: saved?.note ?? "", tags: draftTags)
                touched = true
            }
        }
        if touched { reloadLocal() }
    }

    private func noteEditorBox(title: String, icon: String, note: String, tags: [String], draftKey: String,
                               placeholder: String, compact: Bool) -> some View {
        let parts = draftKey.components(separatedBy: "|")
        let day = parts.first ?? dayString
        let pk = parts.count > 1 ? parts.dropFirst().joined(separator: "|") : "*"
        return NoteEditorBox(
            title: title, icon: icon, note: note, tags: tags, placeholder: placeholder, compact: compact,
            noteText: bindingNote(day: day, providerKey: pk, fallback: note),
            tagList: bindingTags(day: day, providerKey: pk, fallback: tags),
            onSave: { saveDraft(day: day, providerKey: pk, fallbackNote: note, fallbackTags: tags) },
            isSaved: isClean(day: day, providerKey: pk, savedNote: note, savedTags: tags))
    }

    private func reloadLocal() {
        report = ledger.loadReport(for: dayString)
        activities = ledger.activitySummaries(lastDays: 14, endingOn: UsageFormat.dayKey(Date(), calendar: cal))
        recentNotes = ledger.recentNotes(limit: 15)
    }

    private func shiftDay(_ delta: Int) {
        flushAllDrafts()
        if let next = cal.date(byAdding: .day, value: delta, to: selectedDay), next <= Date() {
            selectedDay = cal.startOfDay(for: next)
        }
    }

    private func copyMarkdown() {
        guard let report else { return }
        let text = report.markdown()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        toast = "已复制 Markdown 日报"
        Task {
            try? await Task.sleep(for: .seconds(2.5))
            await MainActor.run { toast = "" }
        }
    }
}

// MARK: - 备注编辑小组件（带自动保存 + 快捷标签）

private struct NoteEditorBox: View {
    var title: String
    var icon: String
    var note: String
    var tags: [String]
    var placeholder: String
    var compact: Bool
    @Binding var noteText: String
    @Binding var tagList: [String]
    var onSave: () -> Void
    var isSaved: Bool

    static let presetTags = [
        "长上下文膨胀", "缓存未命中/切模型", "cron/后台任务多",
        "fallback/重试抖动", "批量工具循环", "正常业务对话", "临时调试",
    ]

    var body: some View {
        GroupBox {
            editorContent.padding(.top, 2)
        } label: {
            Label(title, systemImage: icon).font(.subheadline.weight(.semibold))
        }
    }

    private var editorContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            FlowLayout(spacing: 6, rowSpacing: 6) {
                ForEach(displayTags, id: \.self) { tag in
                    let on = tagList.contains(tag)
                    Button {
                        if on { tagList.removeAll { $0 == tag } } else { tagList.append(tag) }
                    } label: {
                        Text((on ? "✓ " : "+ ") + tag)
                            .font(.caption2)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(on ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.1),
                                        in: Capsule())
                            .foregroundStyle(on ? Color.accentColor : Color.primary)
                    }
                    .buttonStyle(.plain)
                }
            }

            ZStack(alignment: .topLeading) {
                TextEditor(text: $noteText)
                    .font(.callout)
                    .frame(minHeight: compact ? 48 : 64, maxHeight: compact ? 90 : 130)
                    .padding(4)
                    .scrollContentBackground(.hidden)
                    .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.2)))
                if noteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(placeholder)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 12)
                        .padding(.top, 11)
                        .allowsHitTesting(false)
                }
            }

            HStack(spacing: 10) {
                Button("保存备注") { onSave() }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .disabled(isSaved)
                Menu("插入模板") {
                    Button("原因复盘") {
                        appendTemplate("【原因】\n【优化】")
                    }
                    Button("上下文/缓存复盘") {
                        appendTemplate("【上下文情况】会话长度约 XX 万，缓存命中率 XX%\n【优化动作】")
                    }
                    Button("定时任务复盘") {
                        appendTemplate("【任务】哪个 cron 跑得多：\n【优化动作】拉长间隔 / 改纯脚本")
                    }
                }
                .controlSize(.small)
                .menuStyle(.borderlessButton)
                .frame(width: 92)
                Spacer()
                if isSaved {
                    Label("已保存 · 自动保存开启", systemImage: "checkmark.circle.fill")
                        .font(.caption2).foregroundStyle(.green)
                } else {
                    Label("未保存更改（0.8s 后自动保存）", systemImage: "circle.dotted")
                        .font(.caption2).foregroundStyle(.orange)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: noteText) { await autoSave() }
        .task(id: tagList) { await autoSave() }
    }

    private var displayTags: [String] {
        var list = Self.presetTags
        for t in tagList where !list.contains(t) { list.append(t) }
        return list
    }

    private func appendTemplate(_ text: String) {
        if noteText.isEmpty {
            noteText = text
        } else {
            noteText += "\n" + text
        }
    }

    private func autoSave() async {
        if isSaved { return }
        try? await Task.sleep(for: .milliseconds(800))
        guard !Task.isCancelled, !isSaved else { return }
        await MainActor.run { onSave() }
    }
}

// MARK: - 单供应商每日卡片

private struct DailyProviderCard: View {
    var p: DailyProviderUsage
    @Binding var noteText: String
    @Binding var tagList: [String]
    var onSave: () -> Void
    var isSaved: Bool

    @State private var breakdownTab = 0 // 0 模型 / 1 会话 / 2 任务

    private var insights: [UsageInsight] { TokenInsights.evaluate(p) }

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                metricSection
                if !p.quotaDeltas.isEmpty {
                    quotaDeltaSection
                }
                if !insights.isEmpty {
                    insightSection
                }
                if !p.models.isEmpty || !p.sessions.isEmpty || !p.tasks.isEmpty {
                    breakdownSection
                }

                Divider()

                NoteEditorBox(
                    title: "当日备注（为什么消耗这些？下次怎么省？）",
                    icon: "square.and.pencil",
                    note: p.note,
                    tags: p.tags,
                    placeholder: placeholderForProvider,
                    compact: false,
                    noteText: $noteText,
                    tagList: $tagList,
                    onSave: onSave,
                    isSaved: isSaved)
            }
            .padding(.top, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            HStack(spacing: 8) {
                ProviderBadge(kind: p.kind)
                Text(p.displayName).font(.subheadline.weight(.semibold))
                if p.official != nil {
                    badge("官方汇总", .blue)
                }
                if p.tokens.calls > 0 {
                    badge("本机明细", .gray)
                }
                if p.hasApproxShare {
                    Text("含少量跨天分摊")
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Text(headlineText)
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .monospacedDigit()
            }
        }
    }

    private func badge(_ text: String, _ color: Color) -> some View {
        Text(text)
            .font(.system(size: 9, weight: .medium))
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(color.opacity(0.14), in: Capsule())
            .foregroundStyle(color)
    }

    private var headlineText: String {
        if p.kind == .commandCode, let o = p.official {
            return "\(UsageFormat.credits(o.costCredits)) credits"
        }
        if let bal = p.quotaDeltas.first(where: { $0.windowName == "balance" }) {
            if bal.unit.uppercased() == "CNY" { return "−¥\(UsageFormat.credits(bal.amount))" }
            if bal.unit.uppercased() == "USD" { return "−$\(UsageFormat.credits(bal.amount))" }
            return "−\(UsageFormat.credits(bal.amount)) \(bal.unit)"
        }
        return UsageFormat.compactTokens(p.displayTokenTotal) + " token"
    }

    private var placeholderForProvider: String {
        switch p.kind {
        case .commandCode:
            return "例如：今天主力走 CommandCode 跑 kb_agent 重构，下午长会话到 40 万上下文后单次输入变大；明天改新会话+精简工具…"
        case .volcengine:
            return "例如：上午 Ark 主力写代码，月额度涨得快主要因为 XX 长任务；下次改 fallback 顺序或换便宜模型…"
        case .openCodeGo:
            return "例如：CommandCode 月额度打满后切到 OpenCode Go 兜底，跑了 XX 任务…"
        default:
            return "记录这一天为什么用了这些额度/token，以及下次怎么省…"
        }
    }

    @ViewBuilder private var metricSection: some View {
        if let o = p.official {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    miniStat("官方总输入", UsageFormat.compactTokens(o.inputTokens), "含缓存")
                    miniStat("官方输出", UsageFormat.compactTokens(o.outputTokens), nil)
                    miniStat("请求次数", "\(o.requests)", nil)
                    miniStat("套餐月池消耗", "\(UsageFormat.credits(o.monthlyCredits)) credits",
                             o.purchasedCredits > 0 || o.freeCredits > 0 ? "另有付费/赠送 \(UsageFormat.credits(o.purchasedCredits + o.freeCredits))" : (o.isFinal ? "全天终值" : "今日进行中"))
                }
                if p.tokens.calls > 0 {
                    Text("其中本机 Hermes 可归因：\(UsageFormat.compactTokens(p.tokens.totalTokens)) token（未缓存 \(UsageFormat.compactTokens(p.tokens.uncachedInput)) + 缓存 \(UsageFormat.compactTokens(p.tokens.cacheRead)) + 输出 \(UsageFormat.compactTokens(p.tokens.output))），缓存命中率 \(UsageFormat.percent(p.tokens.cacheHitRate))，\(p.tokens.calls) 次调用")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } else {
            HStack(spacing: 8) {
                miniStat("总 Token", UsageFormat.compactTokens(p.tokens.totalTokens), "\(UsageFormat.tokens(p.tokens.totalTokens))")
                miniStat("缓存命中", UsageFormat.compactTokens(p.tokens.cacheRead), p.tokens.promptTokens > 0 ? "命中率 \(UsageFormat.percent(p.tokens.cacheHitRate))" : "含缓存输入")
                miniStat("输出 Token", UsageFormat.compactTokens(p.tokens.output), "未缓存输入 \(UsageFormat.compactTokens(p.tokens.uncachedInput))")
                miniStat("API 调用", "\(p.tokens.calls)", p.tokens.calls > 0 ? "平均输入 \(UsageFormat.compactTokens(p.tokens.promptTokens / p.tokens.calls))" : nil)
            }
        }
    }

    private func miniStat(_ title: String, _ value: String, _ sub: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.system(size: 14, weight: .bold, design: .rounded)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.85)
            if let sub, !sub.isEmpty {
                Text(sub).font(.system(size: 9)).foregroundStyle(.tertiary).lineLimit(1)
            }
        }
        .padding(7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 7))
    }

    private var quotaDeltaSection: some View {
        VStack(alignment: .leading, spacing: 3) {
            Label("今日额度窗口变化（采样差值，已剔除充值/窗口重置）", systemImage: "chart.line.uptrend.xyaxis")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(p.quotaDeltas) { d in
                HStack(spacing: 6) {
                    Text("·").foregroundStyle(.secondary)
                    Text(d.label).font(.caption).foregroundStyle(.secondary)
                    Text(deltaCaption(d)).font(.caption.weight(.medium)).monospacedDigit()
                    Text("（\(d.samplePairs) 段采样）").font(.caption2).foregroundStyle(.tertiary)
                    Spacer()
                }
            }
        }
        .padding(8)
        .background(Color.orange.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
    }

    private func deltaCaption(_ d: DailyQuotaDelta) -> String {
        if d.windowName == "balance" {
            let u = d.unit.uppercased()
            if u == "CNY" { return "净减少 ¥\(UsageFormat.credits(d.amount))" }
            if u == "USD" { return "净减少 $\(UsageFormat.credits(d.amount))" }
            return "净消耗 \(UsageFormat.credits(d.amount)) \(d.unit)"
        }
        return d.caption
    }

    private var insightSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("消耗归因与优化建议", systemImage: "lightbulb.fill")
                .font(.caption.weight(.semibold))
            ForEach(insights) { ins in
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: iconFor(ins.level))
                        .font(.caption)
                        .foregroundStyle(colorFor(ins.level))
                        .frame(width: 14)
                        .padding(.top, 1)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(ins.title).font(.caption.weight(.semibold))
                        Text(ins.detail).font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    private func iconFor(_ l: UsageInsight.Level) -> String {
        switch l {
        case .warn: return "exclamationmark.triangle.fill"
        case .info: return "info.circle.fill"
        case .good: return "checkmark.seal.fill"
        }
    }

    private func colorFor(_ l: UsageInsight.Level) -> Color {
        switch l {
        case .warn: return .orange
        case .info: return .blue
        case .good: return .green
        }
    }

    private var breakdownSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("明细拆解").font(.caption.weight(.semibold))
                Spacer()
                Picker("", selection: $breakdownTab) {
                    Text("按模型").tag(0)
                    Text("按会话").tag(1)
                    Text("按任务").tag(2)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 240)
            }

            if breakdownTab == 0 {
                let total = max(1, p.tokens.totalTokens)
                ForEach(Array(p.models.prefix(6))) { m in
                    sliceRow(name: m.model, sub: "未缓存 \(UsageFormat.compactTokens(m.totals.uncachedInput)) · 缓存 \(UsageFormat.compactTokens(m.totals.cacheRead)) · 输出 \(UsageFormat.compactTokens(m.totals.output))",
                             value: m.totals.totalTokens, share: Double(m.totals.totalTokens) / Double(total), calls: m.totals.calls)
                }
            } else if breakdownTab == 1 {
                let total = max(1, p.tokens.totalTokens)
                ForEach(Array(p.sessions.prefix(6))) { s in
                    sliceRow(name: s.displayTitle, sub: "\(s.sourceLabel) · \(s.model)",
                             value: s.totals.totalTokens, share: Double(s.totals.totalTokens) / Double(total), calls: s.totals.calls)
                }
            } else {
                let total = max(1, p.tokens.totalTokens)
                ForEach(p.tasks.prefix(6)) { t in
                    sliceRow(name: t.displayName, sub: t.task.isEmpty ? "主 agent 循环调用" : "辅助任务（\(t.task)）",
                             value: t.totals.totalTokens, share: Double(t.totals.totalTokens) / Double(total), calls: t.totals.calls)
                }
            }
        }
    }

    private func sliceRow(name: String, sub: String, value: Int64, share: Double, calls: Int64) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Text(name).font(.caption).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 8)
                Text("\(UsageFormat.compactTokens(value)) · \(Int((share * 100).rounded()))% · \(calls)次")
                    .font(.caption2).monospacedDigit().foregroundStyle(.secondary)
            }
            ProgressView(value: min(max(share, 0), 1))
                .progressViewStyle(.linear)
                .tint(p.kind?.brandColor ?? .blue)
                .frame(height: 4)
            Text(sub).font(.system(size: 9.5)).foregroundStyle(.secondary).lineLimit(1)
        }
    }
}

private struct ProviderBadge: View {
    var kind: ProviderKind?
    var body: some View {
        Image(systemName: kind?.iconSymbol ?? "cloud.fill")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(kind?.brandColor ?? Color.blue)
            .frame(width: 20, height: 20)
            .background((kind?.brandColor ?? Color.blue).opacity(0.14), in: Circle())
    }
}
