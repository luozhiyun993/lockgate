import Charts
import SwiftUI
import LockgateCore

private extension UsageAgent {
    /// 与 Mac 版一致：颜色按 agent 固定，不随排序或筛选变化。Codex 用墨色，随明暗模式自动反转。
    /// 墨色取系统的文字颜色而不是 `Color.primary`：后者画在半透明的弹出面板上会被系统调淡。
    var color: Color {
        switch self {
        case .claudeCode: return Color(red: 0.851, green: 0.467, blue: 0.341)
        case .codex: return Color(.label)
        }
    }
}

/// Token 用量页。版式与 Mac 版的用量页一致：总览、趋势图、日历、各 Agent、明细；数据来自各台 Mac 上传到服务端的汇总。
struct UsageView: View {
    private enum Breakdown: String, CaseIterable {
        case models = "模型"
        case directories = "项目目录"
        case subagents = "子代理"
        case days = "按天"
    }

    private struct Entry: Identifiable {
        var id: String
        var title: String
        var subtitle: String
        var color: Color?
        var cost: Double
        var tokens: Int
        var unpriced: Int
    }

    @EnvironmentObject private var model: UsageModel
    @EnvironmentObject private var settings: AppSettings
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var tab: Breakdown = .models
    @State private var expanded = false
    /// 手指在趋势图上按住的那一天。
    @State private var touchedDate: Date?
    /// 日历里点开的那一天。面板收起后保留，这样收起的动画里内容不会先变空白。
    @State private var selectedDay: Date?
    @State private var showingDay = false
    /// 正在预览、准备分享的汇总。
    @State private var sharing: UsageShareSnapshot?
    #if DEBUG
    @State private var debugShared = false
    #endif
    let openSettings: () -> Void

    private var usesCost: Bool { model.metric == .cost }

    /// 公历、手机的时区；一周从哪天开始、星期怎么写跟随系统设置。
    private var calendar: Calendar {
        var calendar = UsageSyncDay.calendar()
        calendar.locale = .current
        calendar.firstWeekday = Calendar.current.firstWeekday
        return calendar
    }

    private var today: Date { calendar.startOfDay(for: Date()) }

    /// 日期一律按公历显示，与用量的日期键一致：系统日历设成农历、伊斯兰历等时，
    /// 默认的格式化会把同一天写成另一套月日，和日历格子里的公历数字对不上。
    private func text(_ date: Date, _ style: Date.FormatStyle) -> String {
        var style = style
        style.calendar = calendar
        style.timeZone = calendar.timeZone
        return date.formatted(style)
    }

    private var longDay: Date.FormatStyle { .dateTime.year().month().day() }

    /// 手指在图上移动时只在换到另一天才更新状态，否则每个触摸采样都会让整页重新计算。
    private var touchedDay: Binding<Date?> {
        Binding(get: { touchedDate }, set: { raw in
            // 取离手指最近的一天。
            let day = raw.map { calendar.startOfDay(for: $0.addingTimeInterval(12 * 3600)) }
            if day != touchedDate { touchedDate = day }
        })
    }

    /// 时区比手机靠前的 Mac 可能已经有「明天」的用量：图表和日历延伸到有记录的最后一天。
    private var latest: Date { max(today, model.recordedDays?.upperBound ?? today) }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Token 用量")
                .toolbar {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        if model.loading { ProgressView() }
                        if model.usage != nil, !model.devices.isEmpty {
                            Button { sharing = shareSnapshot } label: { Label("分享", systemImage: "square.and.arrow.up") }
                        }
                        if model.devices.count > 1 { deviceMenu }
                    }
                }
                .sheet(item: $sharing) { UsageShareSheet(snapshot: $0) }
                #if DEBUG
                // 调试构建可以用启动参数 `-debugShareUsage YES` 在读到用量后直接打开分享预览，方便在模拟器里核对图片。
                .onChange(of: model.updated) {
                    // 只打开一次：关掉预览后不会在下一次刷新时又弹出来。
                    if UserDefaults.standard.bool(forKey: "debugShareUsage"), !debugShared, !model.devices.isEmpty {
                        debugShared = true
                        sharing = shareSnapshot
                    }
                }
                #endif
        }
        // 页面显示期间每分钟读取一次；切到别的页面或换了服务端时自动停止并重新开始。
        .task(id: settings.server) {
            while !Task.isCancelled {
                await model.refresh(server: settings.server)
                try? await Task.sleep(nanoseconds: 60_000_000_000)
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        if settings.server == nil {
            ContentUnavailableView {
                Label("还没有连接服务端", systemImage: "server.rack")
            } description: {
                Text("在「设置」里填写用量服务端的地址和访问令牌，就能在这里合并查看各台 Mac 的用量。")
            } actions: {
                Button("去设置", action: openSettings).buttonStyle(.borderedProminent)
            }
        } else if model.usage == nil {
            if let failure = model.failure {
                ContentUnavailableView {
                    Label("读取失败", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(failure)
                } actions: {
                    Button("重试") { Task { await model.refresh(server: settings.server) } }.buttonStyle(.borderedProminent)
                }
            } else {
                ProgressView("正在读取用量…")
            }
        } else if model.devices.isEmpty {
            ContentUnavailableView {
                Label("还没有任何用量", systemImage: "tray")
            } description: {
                Text("服务端已连接，但还没有 Mac 上传用量。在 Mac 版 Lockgate 的「Token 用量」页底部开启「多设备同步」。")
            } actions: {
                Button("刷新") { Task { await model.refresh(server: settings.server) } }
            }
        } else {
            dashboard
        }
    }

    private var deviceMenu: some View {
        Menu {
            Picker("设备", selection: $model.device) {
                Text("全部设备").tag(String?.none)
                ForEach(model.devices) { device in
                    Text(device.name).tag(String?.some(device.id))
                }
            }
        } label: {
            Label("设备", systemImage: model.device == nil ? "laptopcomputer.and.iphone" : "laptopcomputer")
        }
    }

    private var scopeName: String {
        model.devices.first { $0.id == model.device }?.name ?? "全部设备"
    }

    private var dashboard: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let failure = model.failure {
                    Label("刷新失败，显示的是上次读取的内容：\(failure)", systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(.orange).padding(.horizontal, 4)
                }
                VStack(spacing: 10) {
                    Picker("指标", selection: $model.metric) {
                        ForEach(UsageModel.Metric.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.segmented)
                    Picker("时间范围", selection: $model.range) {
                        ForEach(UsageModel.Range.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.segmented)
                }
                hero
                if sizeClass == .regular {
                    // 宽屏与 Mac 版一样左右并排。
                    HStack(alignment: .top, spacing: 16) {
                        trend.frame(maxHeight: .infinity)
                        heatmap.frame(width: 348)
                    }.fixedSize(horizontal: false, vertical: true)
                } else {
                    trend
                    heatmap
                }
                section("各设备", detail: model.range.rawValue)
                machines
                section("各 Agent", detail: model.range.rawValue)
                programs
                section("明细", detail: model.range.rawValue)
                Picker("明细维度", selection: $tab) {
                    ForEach(Breakdown.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented)
                    .onChange(of: tab) { expanded = false }
                if tab == .directories, !model.summary.projects.isEmpty, model.summary.projects.allSatisfy(\.name.isEmpty) {
                    panel {
                        Text("各台 Mac 没有上传项目目录名。需要的话，在 Mac 版的同步设置里勾选「同时上传项目目录名」。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                } else {
                    list(entries(for: tab))
                }
                footer
            }
            .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 24)
            // 内容宽度固定为屏幕宽度。竖向滚动的 ScrollView 会跟着内容变宽：四段的分段选择器把每段宽度按像素向上取整，
            // 总宽会比给它的宽度多出不到 1 点，整页就比屏幕略宽、能被横向拖动。固定后多出的部分只是看不见地溢出。
            .containerRelativeFrame(.horizontal)
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .background(Color(.systemGroupedBackground))
        .refreshable { await model.refresh(server: settings.server) }
        .sheet(isPresented: $showingDay) {
            if let selectedDay {
                ScrollView { dayDetail(selectedDay) }
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
        }
    }

    // MARK: 顶部总览

    private func spend(_ cost: Double, unpriced: Int, tokens: Int) -> String {
        if tokens > 0, unpriced == tokens { return "价格未知" }
        return UsageFormat.dollars(cost) + (unpriced > 0 ? "+" : "")
    }

    private var hero: some View {
        let summary = model.summary
        let cost = spend(summary.cost, unpriced: summary.unpriced, tokens: summary.total.total)
        let scope = model.device == nil ? "" : " · \(scopeName)"
        let machines = model.device == nil ? " · \(model.devices.count) 台设备" : ""
        return VStack(alignment: .leading, spacing: 4) {
            Text((usesCost ? "按 API 价估算的费用" : "Token 用量") + " · \(model.range.rawValue)\(scope)")
                .font(.footnote).foregroundStyle(.secondary)
            Text(usesCost ? cost : UsageFormat.compact(summary.total.total))
                .font(.system(size: 44, weight: .bold, design: .rounded)).monospacedDigit()
                .minimumScaleFactor(0.5).lineLimit(1)
            Text(usesCost ? "\(UsageFormat.compact(summary.total.total)) token\(machines)" : "估算 \(cost)\(machines)")
                .font(.footnote).foregroundStyle(.secondary)
            Text(UsageFormat.breakdown(summary.total)).font(.caption).foregroundStyle(.tertiary)
        }.padding(.horizontal, 4)
    }

    // MARK: 分享

    /// 当前时间范围、指标和设备筛选下的汇总，用来画分享图片。只取合计数字和模型名，不带设备名和项目目录名。
    private var shareSnapshot: UsageShareSnapshot {
        let summary = model.summary
        let total = summary.total.total
        let cost = spend(summary.cost, unpriced: summary.unpriced, tokens: total)
        let machines = model.device == nil && model.devices.count > 1 ? " · \(model.devices.count) 台设备合计" : ""

        // 图片上的日期与合计用的是同一段：从时间范围的第一天，到有记录的最后一天。
        // 汇总只有起始日期这一个界限，时区比手机靠前的 Mac 已经有「明天」的用量时，它也算在合计里。
        let first: Date
        if let days = model.range.days {
            first = calendar.startOfDay(for: calendar.date(byAdding: .day, value: -(days - 1), to: today) ?? today)
        } else {
            first = model.recordedDays?.lowerBound ?? today
        }
        let last = latest
        let span = first == last ? text(first, longDay) : "\(text(first, longDay)) – \(text(last, .dateTime.month().day()))"

        // 每日柱只画所选时间范围内的日子，不带出范围以外的用量；只有一天时不画。历史很长时只画最近 60 天，并在标题里写明。
        let count = (calendar.dateComponents([.day], from: first, to: last).day ?? 0) + 1
        let all = (0..<max(count, 1)).compactMap { calendar.date(byAdding: .day, value: $0, to: first) }
            .map { calendar.startOfDay(for: $0) }
        let dates = all.count > 1 ? Array(all.suffix(60)) : []
        let daily = model.daily
        let bars = dates.map { date -> UsageShareSnapshot.Bar in
            let day = daily[date]
            var parts = UsageAgent.allCases.map {
                UsageShareSnapshot.Part(color: UsageShareCard.tint($0), value: amount(day?.agents[$0]))
            }
            // 这一版不认识的 agent 也计在合计里：柱子上用灰色补齐，否则柱子会比合计矮。
            let whole = usesCost ? (day?.cost ?? 0) : Double(day?.tokens ?? 0)
            let rest = whole - parts.reduce(0) { $0 + $1.value }
            if rest > whole * 1e-9 { parts.append(UsageShareSnapshot.Part(color: UsageShareCard.other, value: rest)) }
            return UsageShareSnapshot.Bar(id: date, parts: parts)
        }
        let peak = bars.map(\.total).max() ?? 0

        let whole = usesCost ? summary.cost : Double(total)
        func row(_ group: SyncedUsageGroup, name: String, share: Bool) -> UsageShareSnapshot.Row {
            let money = spend(group.cost, unpriced: group.unpriced, tokens: group.counts.total)
            let tokens = "\(UsageFormat.compact(group.counts.total)) token"
            let part = usesCost ? group.cost : Double(group.counts.total)
            return UsageShareSnapshot.Row(
                id: group.id, name: name, color: group.agent.map(UsageShareCard.tint) ?? UsageShareCard.other,
                value: usesCost ? money : tokens,
                detail: (share ? "\(UsageFormat.percent(part, of: whole)) · " : "") + (usesCost ? tokens : "估算 \(money)"))
        }
        // 已知的 agent 按固定顺序在前；这一版不认识的排在后面，这样各行的占比加起来是 100%。
        let agents = UsageAgent.allCases.compactMap { agent in
            summary.agents.first { $0.agent == agent && $0.counts.total > 0 }.map { row($0, name: agent.displayName, share: true) }
        } + summary.agents.filter { $0.agent == nil && $0.counts.total > 0 }.map { row($0, name: $0.name, share: true) }
        let models = summary.models.filter { $0.counts.total > 0 }
            .sorted { usesCost ? ($0.cost, $0.counts.total) > ($1.cost, $1.counts.total) : $0.counts.total > $1.counts.total }
            .prefix(3).map { row($0, name: $0.name, share: false) }

        return UsageShareSnapshot(
            range: model.range.rawValue, span: span,
            caption: usesCost ? "按 API 价估算的费用" : "Token 用量",
            headline: usesCost ? cost : UsageFormat.compact(total),
            secondary: (usesCost ? "\(UsageFormat.compact(total)) token" : "估算 \(cost)") + machines,
            breakdown: breakdown(summary.total),
            barsTitle: (usesCost ? "每日估算费用" : "每日 token") + (all.count > dates.count && !dates.isEmpty ? " · 最近 \(dates.count) 天" : ""),
            // 与大数字用同一种写法，不另外取整。
            barsPeak: "最高 \(usesCost ? UsageFormat.dollars(peak) : UsageFormat.compact(Int(peak)))",
            bars: bars,
            firstBar: dates.first.map { text($0, .dateTime.month().day()) } ?? "",
            lastBar: dates.last.map { text($0, .dateTime.month().day()) } ?? "",
            agents: agents, models: Array(models),
            hasUnpriced: summary.unpriced > 0,
            generated: text(model.updated ?? Date(), .dateTime.year().month().day().hour().minute()))
    }

    // MARK: 趋势图

    /// 趋势图覆盖的日期：至少最近 7 天，随时间范围放宽。
    private var trendDates: [Date] {
        var count = max(model.range.days ?? 0, 7)
        if model.range == .all, let first = model.recordedDays?.lowerBound {
            count = max(7, (calendar.dateComponents([.day], from: first, to: today).day ?? 0) + 1)
        }
        let ahead = calendar.dateComponents([.day], from: today, to: latest).day ?? 0
        // 个别时区在夏令时切换那天没有 0 点，那天的「今天」从 1 点算起；其余日期仍要对齐到各自一天的开始。
        return (-ahead..<count).reversed().compactMap { calendar.date(byAdding: .day, value: -$0, to: today) }
            .map { calendar.startOfDay(for: $0) }
    }

    private func amount(_ day: SyncedUsageAgentDay?) -> Double {
        guard let day else { return 0 }
        return usesCost ? day.cost : Double(day.tokens)
    }

    private func label(_ amount: Double) -> String {
        usesCost ? (amount >= 10 || amount == 0 ? String(format: "$%.0f", amount) : UsageFormat.dollars(amount)) : UsageFormat.compact(Int(amount))
    }

    private var trend: some View {
        let dates = trendDates
        let daily = model.daily
        let agents = UsageAgent.allCases
        func day(_ agent: UsageAgent, _ date: Date) -> SyncedUsageAgentDay? { daily[date]?.agents[agent] }
        let touched = touchedDate.map { min(max($0, dates.first ?? $0), dates.last ?? $0) }
        var axisDay = Date.FormatStyle.dateTime.month(.defaultDigits).day()
        axisDay.calendar = calendar
        return panel {
            HStack(spacing: 16) {
                ForEach(agents, id: \.self) { agent in
                    HStack(spacing: 6) {
                        Circle().fill(agent.color).frame(width: 8, height: 8)
                        Text(agent.displayName).font(.footnote)
                    }
                }
                Spacer()
                Text("按住拖动查看当日").font(.caption).foregroundStyle(.secondary)
            }
            Chart {
                ForEach(agents, id: \.self) { agent in
                    ForEach(dates, id: \.self) { date in
                        AreaMark(x: .value("日期", date), y: .value("用量", amount(day(agent, date))),
                                 series: .value("Agent", agent.displayName), stacking: .unstacked)
                            .interpolationMethod(.monotone)
                            .foregroundStyle(agent.color.opacity(agent == .claudeCode ? 0.16 : 0.08))
                        LineMark(x: .value("日期", date), y: .value("用量", amount(day(agent, date))),
                                 series: .value("Agent", agent.displayName))
                            .interpolationMethod(.monotone)
                            .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round))
                            .foregroundStyle(agent.color)
                    }
                }
                if let touched {
                    RuleMark(x: .value("日期", touched))
                        .foregroundStyle(Color.primary.opacity(0.25)).lineStyle(StrokeStyle(lineWidth: 1))
                    ForEach(agents, id: \.self) { agent in
                        PointMark(x: .value("日期", touched), y: .value("用量", amount(day(agent, touched))))
                            .symbol {
                                Circle().fill(Color(.secondarySystemGroupedBackground)).frame(width: 9, height: 9)
                                    .overlay(Circle().stroke(agent.color, lineWidth: 2))
                            }
                    }
                }
            }
            .chartLegend(.hidden)
            // 首尾留出余量，让两端的日期标签完整落在图内。
            .chartXScale(domain: (dates.first ?? today)...(dates.last ?? today), range: .plotDimension(padding: 22))
            .chartXSelection(value: touchedDay)
            .chartXAxis {
                AxisMarks(values: stride(from: dates.count - 1, through: 0, by: -max(1, (dates.count + 2) / 4)).map { dates[$0] }) { _ in
                    // 标签居中对齐到当天的数据点，否则末尾一个会被挤出图外。
                    AxisValueLabel(format: axisDay, anchor: .top).foregroundStyle(Color.secondary)
                }
            }
            .chartYAxis {
                AxisMarks(values: .automatic(desiredCount: 3)) { value in
                    AxisGridLine().foregroundStyle(Color.primary.opacity(0.10))
                    AxisValueLabel { if let amount = value.as(Double.self) { Text(label(amount)) } }
                        .foregroundStyle(Color.secondary)
                }
            }
            .chartOverlay { proxy in
                GeometryReader { geometry in
                    if let touched, let x = proxy.position(forX: touched), let frame = proxy.plotFrame {
                        let width: CGFloat = 236
                        let plot = geometry[frame]
                        // 提示卡浮在图表上方、跟随所指日期，不遮住曲线；贴边时收回到图内。
                        tooltip(touched, rows: agents.map { ($0, day($0, touched)) })
                            .frame(width: width)
                            .offset(x: min(max(plot.origin.x + x - width / 2, 0), max(geometry.size.width - width, 0)), y: -84)
                            .allowsHitTesting(false)
                    }
                }
            }
            .frame(minHeight: 212, maxHeight: .infinity)
        }
    }

    private func tooltip(_ date: Date, rows: [(agent: UsageAgent, day: SyncedUsageAgentDay?)]) -> some View {
        Grid(alignment: .trailing, horizontalSpacing: 12, verticalSpacing: 5) {
            GridRow {
                Text(text(date, .dateTime.month().day().weekday(.abbreviated)))
                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.primary)
                    .frame(maxWidth: .infinity, alignment: .leading).gridColumnAlignment(.leading)
                Text("估算费用")
                Text("Token")
            }.font(.system(size: 10)).foregroundStyle(.secondary)
            ForEach(rows, id: \.agent) { row in
                GridRow {
                    HStack(spacing: 6) {
                        Circle().fill(row.agent.color).frame(width: 7, height: 7)
                        Text(row.agent.displayName).font(.system(size: 12))
                    }
                    Text(spend(row.day?.cost ?? 0, unpriced: row.day?.unpriced ?? 0, tokens: row.day?.tokens ?? 0))
                        .font(.system(size: 12, weight: .semibold))
                    Text(UsageFormat.compact(row.day?.tokens ?? 0)).font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }
        }
        .monospacedDigit()
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(Color(.systemBackground), in: RoundedRectangle(cornerRadius: 11))
        .overlay(RoundedRectangle(cornerRadius: 11).stroke(Color.primary.opacity(0.08), lineWidth: 1))
        .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
    }

    // MARK: 日历热力图

    private var heatmap: some View {
        let calendar = calendar
        let today = today
        let latest = latest
        let start = calendar.dateInterval(of: .weekOfYear, for: today)?.start ?? today
        let first = calendar.date(byAdding: .day, value: -28, to: start) ?? start
        let dates = (0..<35).compactMap { calendar.date(byAdding: .day, value: $0, to: first) }
            .map { calendar.startOfDay(for: $0) }
        let daily = model.daily
        func value(_ date: Date) -> Double { usesCost ? (daily[date]?.cost ?? 0) : Double(daily[date]?.tokens ?? 0) }
        let peak = max(dates.map(value).max() ?? 0, .leastNonzeroMagnitude)
        let recordedFrom = model.recordedDays?.lowerBound ?? today
        let symbols = calendar.veryShortStandaloneWeekdaySymbols
        let weekdays = (0..<7).map { symbols[(calendar.firstWeekday - 1 + $0) % 7] }
        let columns = Array(repeating: GridItem(.flexible(), spacing: 5), count: 7)
        let shades = [0.06, 0.16, 0.32, 0.55, 0.85]

        return panel {
            HStack(alignment: .firstTextBaseline) {
                Text("\(text(first, .dateTime.month().day())) – \(text(today, .dateTime.month().day()))")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(usesCost ? "每日估算费用 · 轻点看详情" : "每日 token · 轻点看详情")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
            }
            LazyVGrid(columns: columns, spacing: 5) {
                ForEach(Array(weekdays.enumerated()), id: \.offset) { item in
                    Text(item.element).font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
                }
                ForEach(dates, id: \.self) { date in
                    let future = date > latest
                    let unrecorded = date < recordedFrom
                    let amount = value(date)
                    let level = amount <= 0 ? 0 : min(4, 1 + Int(amount / peak * 3.999))
                    let number = calendar.component(.day, from: date)
                    ZStack {
                        if unrecorded {
                            Hatch().stroke(Color.primary.opacity(0.10), lineWidth: 1)
                                .background(Color.primary.opacity(0.03))
                        } else {
                            Color.primary.opacity(future ? 0.025 : shades[level])
                        }
                        Text(number == 1 || date == first ? text(date, .dateTime.month(.defaultDigits).day()) : "\(number)")
                            .font(.system(size: 12)).monospacedDigit().minimumScaleFactor(0.7).lineLimit(1)
                            .foregroundStyle(level >= 3 ? Color(.systemBackground)
                                             : Color.primary.opacity(future || unrecorded ? 0.25 : 0.9))
                    }
                    .frame(height: 36)
                    .clipShape(RoundedRectangle(cornerRadius: 7))
                    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.accentColor, lineWidth: date == today ? 2 : 0))
                    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.primary.opacity(0.7),
                                                                           lineWidth: showingDay && date == selectedDay && date != today ? 2 : 0))
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if !future && !unrecorded {
                            selectedDay = date
                            showingDay = true
                        }
                    }
                    .accessibilityLabel(future || unrecorded
                        ? "\(text(date, longDay))，无记录"
                        : "\(text(date, longDay))，\(costLabel(daily[date]))，\(UsageFormat.exact(daily[date]?.tokens ?? 0)) token")
                    .accessibilityAddTraits(future || unrecorded ? [] : .isButton)
                }
            }
            HStack(spacing: 4) {
                Text("少")
                ForEach(shades, id: \.self) { shade in
                    RoundedRectangle(cornerRadius: 2).fill(Color.primary.opacity(shade)).frame(width: 9, height: 9)
                }
                Text("多")
                Spacer()
                RoundedRectangle(cornerRadius: 2).strokeBorder(Color.accentColor, lineWidth: 1.5).frame(width: 9, height: 9)
                Text("今天").padding(.trailing, 6)
                Hatch().stroke(Color.primary.opacity(0.3), lineWidth: 1).frame(width: 9, height: 9)
                    .clipShape(RoundedRectangle(cornerRadius: 2))
                Text("无记录")
            }.font(.system(size: 10)).foregroundStyle(.secondary)
        }
    }

    /// 点日历某天后弹出的当日详情。
    private func dayDetail(_ date: Date) -> some View {
        let detail = model.detail(for: date)
        let range = (model.recordedDays?.lowerBound ?? today)...latest
        let previous = calendar.date(byAdding: .day, value: -1, to: date).flatMap { range.contains($0) ? $0 : nil }
        let next = calendar.date(byAdding: .day, value: 1, to: date).flatMap { range.contains($0) ? $0 : nil }
        let kinds: [(name: String, shade: Double, value: (TokenCounts) -> Int)] = [
            ("输入", 0.55, { $0.input }), ("缓存读取", 0.22, { $0.cacheRead }),
            ("缓存写入", 0.75, { $0.cacheWrite }), ("输出", 0.95, { $0.output })]
        let machines = detail.devices.filter { $0.counts.total > 0 }
        let projects = ranked(detail.projects).filter { !$0.name.isEmpty }
        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(text(date, .dateTime.month().day().weekday(.wide))).font(.system(size: 17, weight: .bold))
                    Text(model.device == nil ? "全部设备上传的用量" : "\(scopeName) 上传的用量")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button { selectedDay = previous } label: { Image(systemName: "chevron.left").frame(width: 22, height: 22) }
                    .disabled(previous == nil).accessibilityLabel("前一天")
                Button { selectedDay = next } label: { Image(systemName: "chevron.right").frame(width: 22, height: 22) }
                    .disabled(next == nil).accessibilityLabel("后一天")
            }.buttonStyle(.bordered)
            VStack(alignment: .leading, spacing: 2) {
                Text(spend(detail.cost, unpriced: detail.unpriced, tokens: detail.total.total))
                    .font(.system(size: 30, weight: .bold, design: .rounded)).monospacedDigit()
                Text("估算费用 · \(UsageFormat.compact(detail.total.total)) token").font(.caption).foregroundStyle(.secondary)
            }
            if detail.total.total == 0 {
                Text("这一天没有用量记录。").font(.system(size: 13)).foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    Text("按 Agent").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                    ForEach(ranked(detail.agents)) { row in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 7) {
                                Circle().fill(row.agent?.color ?? .gray).frame(width: 8, height: 8)
                                Text(row.name).font(.system(size: 14, weight: .semibold))
                                Spacer()
                                Text(spend(row.cost, unpriced: row.unpriced, tokens: row.counts.total)).font(.system(size: 14, weight: .semibold))
                                Text("\(UsageFormat.compact(row.counts.total)) token").font(.system(size: 12)).foregroundStyle(.secondary)
                            }.monospacedDigit()
                            // 四类 token 的构成，段间留 2pt 间隙。
                            GeometryReader { proxy in
                                let present = kinds.filter { $0.value(row.counts) > 0 }
                                let usable = proxy.size.width - CGFloat(max(present.count - 1, 0)) * 2
                                HStack(spacing: 2) {
                                    ForEach(present, id: \.name) { kind in
                                        RoundedRectangle(cornerRadius: 2).fill(Color.primary.opacity(kind.shade))
                                            .frame(width: max(2, usable * CGFloat(kind.value(row.counts)) / CGFloat(max(row.counts.total, 1))))
                                    }
                                }
                            }.frame(height: 7).accessibilityLabel(UsageFormat.breakdown(row.counts))
                        }
                    }
                    HStack(spacing: 10) {
                        ForEach(kinds, id: \.name) { kind in
                            HStack(spacing: 4) {
                                RoundedRectangle(cornerRadius: 2).fill(Color.primary.opacity(kind.shade)).frame(width: 9, height: 9)
                                Text(kind.name)
                            }
                        }
                    }.font(.system(size: 10)).foregroundStyle(.secondary)
                }
                Divider()
                detailRows("当日模型", ranked(detail.models).prefix(5)) { $0.name }
                if !projects.isEmpty {
                    detailRows("当日项目", projects.prefix(5)) { $0.name }
                }
                if model.device == nil, model.devices.count > 1 {
                    detailRows("当日设备", ranked(machines).prefix(8)) { $0.name }
                }
            }
        }
        .padding(18)
    }

    private func detailRows(_ title: String, _ rows: ArraySlice<SyncedUsageGroup>,
                            name: @escaping (SyncedUsageGroup) -> String) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            ForEach(Array(rows)) { row in
                HStack(spacing: 7) {
                    Circle().fill(row.agent?.color ?? Color.primary.opacity(0.3)).frame(width: 6, height: 6)
                    Text(name(row)).font(.system(size: 13)).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text(spend(row.cost, unpriced: row.unpriced, tokens: row.counts.total)).font(.system(size: 13, weight: .medium))
                    Text(UsageFormat.compact(row.counts.total)).font(.system(size: 12)).foregroundStyle(.secondary)
                        .frame(width: 52, alignment: .trailing)
                }.monospacedDigit()
            }
        }
    }

    // MARK: 列表

    /// 每台机器一行，没有用量的也列出。
    private var machines: some View {
        list(ranked(model.summary.devices).map { group in
            let device = model.devices.first { $0.id == group.id }
            return Entry(id: group.id, title: group.name,
                         subtitle: device?.updated.map { "上次同步 \($0.formatted(.relative(presentation: .named)))" } ?? "尚未同步",
                         color: nil, cost: group.cost, tokens: group.counts.total, unpriced: group.unpriced)
        }, limit: nil)
    }

    private var programs: some View {
        let summary = model.summary
        // 两个 agent 始终都列出，没有用量时显示为零。
        return list(UsageAgent.allCases.map { agent in
            let row = summary.agents.first { $0.agent == agent }
            return Entry(id: agent.rawValue, title: agent.displayName,
                         subtitle: breakdown(row?.counts ?? TokenCounts()),
                         color: agent.color, cost: row?.cost ?? 0, tokens: row?.counts.total ?? 0,
                         unpriced: row?.unpriced ?? 0)
        }, limit: nil)
    }

    /// 四类 token 的缩写写法：手机上一行放不下完整数字。
    private func breakdown(_ counts: TokenCounts) -> String {
        "输入 \(UsageFormat.compact(counts.input)) · 输出 \(UsageFormat.compact(counts.output)) · "
            + "缓存读取 \(UsageFormat.compact(counts.cacheRead)) · 缓存写入 \(UsageFormat.compact(counts.cacheWrite))"
    }

    /// 列表按当前视图的主数值排序：费用视图按费用，Token 视图按 token。
    private func ranked(_ groups: [SyncedUsageGroup]) -> [SyncedUsageGroup] {
        usesCost ? groups.sorted { ($0.cost, $0.counts.total) > ($1.cost, $1.counts.total) } : groups
    }

    private func entries(for tab: Breakdown) -> [Entry] {
        let summary = model.summary
        func entry(_ group: SyncedUsageGroup, title: String, subtitle: String) -> Entry {
            Entry(id: group.id, title: title, subtitle: subtitle, color: group.agent?.color, cost: group.cost,
                  tokens: group.counts.total, unpriced: group.unpriced)
        }
        switch tab {
        case .models:
            return ranked(summary.models).map { entry($0, title: $0.name, subtitle: $0.agent?.displayName ?? "") }
        case .directories:
            return ranked(summary.projects).map {
                entry($0, title: $0.name.isEmpty ? "未上传目录名" : $0.name, subtitle: $0.agent?.displayName ?? "")
            }
        case .subagents:
            return ranked(summary.subagents).map {
                entry($0, title: $0.name.isEmpty ? "主会话" : $0.name,
                      subtitle: $0.name.isEmpty ? "Claude Code" : "Claude Code 子代理")
            }
        case .days:
            var days: [String: Entry] = [:]
            for day in summary.days {
                var entry = days[day.day] ?? Entry(
                    id: day.day,
                    title: UsageSyncDay.date(for: day.day).map { text($0, .dateTime.month().day().weekday(.wide)) } ?? day.day,
                    subtitle: "", color: nil, cost: 0, tokens: 0, unpriced: 0)
                entry.cost += day.cost
                entry.tokens += day.tokens
                entry.unpriced += day.unpriced
                let name = UsageAgent(rawValue: day.agent)?.displayName ?? day.agent
                entry.subtitle += (entry.subtitle.isEmpty ? "" : " · ")
                    + "\(name) \(usesCost ? spend(day.cost, unpriced: day.unpriced, tokens: day.tokens) : UsageFormat.compact(day.tokens))"
                days[day.day] = entry
            }
            return days.sorted { $0.key > $1.key }.map(\.value)
        }
    }

    private func list(_ entries: [Entry], limit: Int? = 6) -> some View {
        let wholeCost = max(model.summary.cost, 0)
        let wholeTokens = Double(model.summary.total.total)
        let shown = limit.map { expanded ? entries : Array(entries.prefix($0)) } ?? entries
        return panel(spacing: 0) {
            if entries.isEmpty {
                Text("这段时间没有用量记录。").font(.footnote).foregroundStyle(.secondary).padding(.vertical, 6)
            }
            ForEach(shown) { entry in
                let cost = spend(entry.cost, unpriced: entry.unpriced, tokens: entry.tokens)
                HStack(alignment: .center, spacing: 12) {
                    Circle().fill(entry.color ?? Color.clear).frame(width: 8, height: 8)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(entry.title).font(.subheadline.weight(.medium)).lineLimit(1).truncationMode(.middle)
                        if !entry.subtitle.isEmpty {
                            Text(entry.subtitle).font(.caption2).foregroundStyle(.secondary)
                                .lineLimit(2).truncationMode(.middle)
                        }
                    }
                    Spacer(minLength: 12)
                    VStack(alignment: .trailing, spacing: 3) {
                        Text(usesCost ? cost : UsageFormat.compact(entry.tokens))
                            .font(.system(.callout, design: .rounded).weight(.semibold)).monospacedDigit()
                        Text(usesCost ? "\(UsageFormat.percent(entry.cost, of: wholeCost)) · \(UsageFormat.compact(entry.tokens)) token"
                                      : "\(UsageFormat.percent(Double(entry.tokens), of: wholeTokens)) · \(cost)")
                            .font(.caption2).foregroundStyle(.secondary).monospacedDigit()
                    }
                    .layoutPriority(1)
                }
                .padding(.vertical, 10)
                if entry.id != shown.last?.id || shown.count < entries.count { Divider().padding(.leading, 20) }
            }
            if let limit, entries.count > limit {
                Button { expanded.toggle() } label: {
                    HStack {
                        Text(expanded ? "收起" : "显示全部 \(entries.count) 项")
                        Spacer()
                        Image(systemName: expanded ? "chevron.up" : "chevron.right").font(.caption)
                    }.padding(.vertical, 10).contentShape(Rectangle())
                }.buttonStyle(.plain).foregroundStyle(Color.accentColor).font(.footnote)
            }
        }
    }

    /// 读屏用的一天费用：这一天全是价格未知的模型时不能读成「$0.00」。
    private func costLabel(_ day: UsageModel.DayTotal?) -> String {
        guard let day else { return "估算 \(UsageFormat.dollars(0))" }
        if day.cost == 0, day.unpriced > 0 { return "价格未知" }
        return "估算 \(UsageFormat.dollars(day.cost))" + (day.unpriced > 0 ? "，另有价格未知的用量" : "")
    }

    // MARK: 页脚

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("估算费用由各台 Mac 按公开 API 标准价折算后上传，不是订阅账单，也不含长上下文加价；带「+」表示还有价格未知的模型未计入。")
            Text("用量来自各台 Mac 上传到你的服务端的按天汇总，不含对话内容。"
                 + (model.recordedDays.map { "记录始于 \(text($0.lowerBound, longDay))，" } ?? "")
                 + "日期按各台 Mac 自己的时区划分。"
                 + (model.updated.map { "读取于 \($0.formatted(date: .omitted, time: .standard))。" } ?? ""))
        }
        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 4)
    }

    // MARK: 容器

    private func section(_ title: String, detail: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title).font(.subheadline.weight(.semibold))
            Text("· \(detail)").font(.subheadline).foregroundStyle(.secondary)
        }.padding(.horizontal, 4).padding(.top, 6)
    }

    private func panel<Content: View>(spacing: CGFloat = 14, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: spacing, content: content)
            .padding(.horizontal, 16).padding(.vertical, 14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.primary.opacity(0.05), lineWidth: 1))
    }
}

/// 斜线填充，标记日历里还没有记录的日子。
private struct Hatch: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        var offset = -rect.height
        while offset < rect.width {
            path.move(to: CGPoint(x: rect.minX + offset, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX + offset + rect.height, y: rect.minY))
            offset += 4
        }
        return path
    }
}
