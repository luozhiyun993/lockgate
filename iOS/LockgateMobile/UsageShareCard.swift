import SwiftUI
import UniformTypeIdentifiers
import LockgateCore

/// 分享图片上显示的内容。只含合计数字和模型名：不含设备名、项目目录名和服务端地址。
struct UsageShareSnapshot: Identifiable {
    struct Part {
        let color: Color
        let value: Double
    }

    struct Bar: Identifiable {
        let id: Date
        /// 从下到上堆叠的各段。
        var parts: [Part]
        var total: Double { parts.reduce(0) { $0 + $1.value } }
    }

    struct Row: Identifiable {
        let id: String
        var name: String
        var color: Color?
        var value: String
        var detail: String
    }

    let id = UUID()
    /// 时间范围的名字，例如「近 7 天」。
    var range: String
    /// 时间范围对应的日期。
    var span: String
    /// 大数字上方的说明，例如「按 API 价估算的费用」。
    var caption: String
    var headline: String
    var secondary: String
    var breakdown: String
    var barsTitle: String
    var barsPeak: String
    var bars: [Bar]
    var firstBar: String
    var lastBar: String
    var agents: [Row]
    var models: [Row]
    /// 合计里有价格未知的模型没有计入。
    var hasUnpriced: Bool
    /// 这些数字是什么时候从服务端读到的。
    var generated: String
}

/// 分享图片的版面。图片在各种背景上都要能看，所以固定为浅色，颜色不跟随系统的明暗模式。
struct UsageShareCard: View {
    let snapshot: UsageShareSnapshot

    static let width: CGFloat = 360
    static let ink = Color(red: 0.10, green: 0.10, blue: 0.11)
    static let muted = Color(red: 0.40, green: 0.40, blue: 0.43)
    static let faint = Color(red: 0.58, green: 0.58, blue: 0.61)
    static let rule = Color(red: 0.90, green: 0.90, blue: 0.92)
    /// 这一版不认识的 agent。
    static let other = Color(red: 0.70, green: 0.70, blue: 0.73)

    /// 与用量页一致：颜色按 agent 固定。
    static func tint(_ agent: UsageAgent) -> Color {
        switch agent {
        case .claudeCode: return Color(red: 0.851, green: 0.467, blue: 0.341)
        case .codex: return ink
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            header
            hero
            if snapshot.bars.contains(where: { $0.total > 0 }) { chart }
            if !snapshot.agents.isEmpty { rows(snapshot.agents) }
            if !snapshot.models.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("用得最多的模型").font(.system(size: 11, weight: .semibold)).foregroundStyle(Self.muted)
                    rows(snapshot.models)
                }
            }
            footer
        }
        .padding(22)
        .frame(width: Self.width, alignment: .leading)
        .background(Color.white)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                Text("Token 用量").font(.system(size: 15, weight: .bold)).foregroundStyle(Self.ink)
                Spacer()
                Text("Lockgate").font(.system(size: 12, weight: .semibold)).foregroundStyle(Self.faint)
            }
            Text("\(snapshot.range) · \(snapshot.span)").font(.system(size: 12)).foregroundStyle(Self.muted)
        }
    }

    private var hero: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(snapshot.caption).font(.system(size: 12)).foregroundStyle(Self.muted)
            Text(snapshot.headline)
                .font(.system(size: 46, weight: .bold, design: .rounded)).monospacedDigit()
                .foregroundStyle(Self.ink).minimumScaleFactor(0.5).lineLimit(1)
            Text(snapshot.secondary).font(.system(size: 13)).foregroundStyle(Self.muted)
            Text(snapshot.breakdown).font(.system(size: 11)).foregroundStyle(Self.faint)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var chart: some View {
        let peak = max(snapshot.bars.map(\.total).max() ?? 0, .leastNonzeroMagnitude)
        let height: CGFloat = 76
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(snapshot.barsTitle).font(.system(size: 11, weight: .semibold)).foregroundStyle(Self.muted)
                Spacer()
                Text(snapshot.barsPeak).font(.system(size: 11)).foregroundStyle(Self.faint)
            }
            HStack(alignment: .bottom, spacing: snapshot.bars.count > 31 ? 1.5 : 3) {
                ForEach(snapshot.bars) { bar in
                    VStack(spacing: 1) {
                        // 堆叠顺序从下到上，画的时候反过来从上到下。
                        ForEach(Array(bar.parts.reversed().enumerated()), id: \.offset) { _, part in
                            if part.value > 0 {
                                Rectangle().fill(part.color).frame(height: max(1, height * part.value / peak))
                            }
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .clipShape(UnevenRoundedRectangle(topLeadingRadius: 2, topTrailingRadius: 2))
                }
            }
            .frame(height: height + 4, alignment: .bottom)
            Rectangle().fill(Self.rule).frame(height: 1)
            HStack {
                Text(snapshot.firstBar)
                Spacer()
                Text(snapshot.lastBar)
            }.font(.system(size: 10)).foregroundStyle(Self.faint)
        }
    }

    private func rows(_ rows: [UsageShareSnapshot.Row]) -> some View {
        VStack(spacing: 10) {
            ForEach(rows) { row in
                HStack(alignment: .center, spacing: 8) {
                    if let color = row.color { Circle().fill(color).frame(width: 8, height: 8) }
                    Text(row.name).font(.system(size: 13, weight: .medium)).foregroundStyle(Self.ink)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 8)
                    VStack(alignment: .trailing, spacing: 1) {
                        Text(row.value).font(.system(size: 13, weight: .semibold)).monospacedDigit().foregroundStyle(Self.ink)
                        Text(row.detail).font(.system(size: 10)).monospacedDigit().foregroundStyle(Self.faint)
                    }.layoutPriority(1)
                }
            }
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            Rectangle().fill(Self.rule).frame(height: 1)
            Text("费用按公开 API 标准价估算，不是订阅账单。"
                 + (snapshot.hasUnpriced ? "带「+」表示还有价格未知的模型未计入。" : "")
                 + "数据读取于 \(snapshot.generated)。")
                .font(.system(size: 10)).foregroundStyle(Self.faint).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// 交给系统分享面板的 PNG 图片。
struct UsageShareImage: Transferable {
    let png: Data

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .png) { $0.png }
            .suggestedFileName("Lockgate Token 用量.png")
    }
}

/// 分享前的预览：看到的就是将要分享出去的那张图片。
struct UsageShareSheet: View {
    let snapshot: UsageShareSnapshot
    @Environment(\.dismiss) private var dismiss
    @State private var image: UIImage?
    /// 图片的 PNG 数据。只在生成图片时编码一次：页面每分钟刷新都会重新计算这里的界面，不能每次都重新编码。
    @State private var png: Data?
    @State private var failed = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    if let image {
                        Image(uiImage: image)
                            .resizable().scaledToFit()
                            .frame(maxWidth: UsageShareCard.width)
                            .clipShape(RoundedRectangle(cornerRadius: 16))
                            .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
                            .accessibilityLabel("将要分享的图片：\(snapshot.range)的 token 用量汇总")
                    } else if failed {
                        ContentUnavailableView("图片生成失败", systemImage: "exclamationmark.triangle",
                                               description: Text("请关闭后再试一次。"))
                    } else {
                        ProgressView().padding(.top, 80)
                    }
                    Text("图片包含所选时间范围的合计、每日用量、各 Agent 的占比、设备台数，以及用得最多的三个模型的名字（按日志里的原样显示）。不含设备名、项目目录名和服务端地址。")
                        .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .padding(.horizontal, 20).padding(.vertical, 16)
                .frame(maxWidth: .infinity)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("分享用量")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
            }
            .safeAreaInset(edge: .bottom) {
                if let image, let png {
                    ShareLink(item: UsageShareImage(png: png),
                              preview: SharePreview("Token 用量 · \(snapshot.range)", image: Image(uiImage: image))) {
                        Label("分享图片", systemImage: "square.and.arrow.up")
                            .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .padding(.horizontal, 20).padding(.vertical, 10)
                    .background(.bar)
                }
            }
        }
        .task {
            guard image == nil else { return }
            let rendered = Self.render(snapshot)
            png = rendered?.pngData()
            image = png == nil ? nil : rendered
            failed = image == nil
        }
    }

    /// 把卡片画成图片。按 3 倍分辨率输出，发到聊天软件里放大看仍然清楚。
    @MainActor
    static func render(_ snapshot: UsageShareSnapshot) -> UIImage? {
        let renderer = ImageRenderer(content: UsageShareCard(snapshot: snapshot).environment(\.colorScheme, .light))
        renderer.scale = 3
        renderer.isOpaque = true
        return renderer.uiImage
    }
}
