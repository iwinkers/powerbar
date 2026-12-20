import WidgetKit
import SwiftUI

struct BatteryEntry: TimelineEntry {
    let date: Date
    let snapshot: BatterySnapshot?
}

struct Provider: TimelineProvider {
    func placeholder(in context: Context) -> BatteryEntry {
        BatteryEntry(date: Date(), snapshot: nil)
    }

    func getSnapshot(in context: Context, completion: @escaping (BatteryEntry) -> Void) {
        completion(BatteryEntry(date: Date(), snapshot: SharedStore.load()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<BatteryEntry>) -> Void) {
        let entry = BatteryEntry(date: Date(), snapshot: SharedStore.load())
        completion(Timeline(entries: [entry],
                           policy: .after(Date().addingTimeInterval(900))))
    }
}

// MARK: - 卡片

struct BatteryWidgetView: View {
    let entry: BatteryEntry
    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var scheme

    private var devices: [BatteryDevice] {
        let prefs = SharedStore.loadPrefs()
        let hidden = Set(prefs.hiddenIDs)
        let orderScheme = WidgetOrderScheme(rawValue: prefs.orderScheme) ?? .phoneWatchPad
        let visible = (entry.snapshot?.devices ?? []).filter { !hidden.contains($0.id) }
        switch orderScheme {
        case .batteryLevel:
            // 电量从高到低，读不到电量的沉到末尾
            return visible.sorted { ($0.level ?? -1) > ($1.level ?? -1) }
        default:
            let rank = Dictionary(uniqueKeysWithValues: (orderScheme.kindOrder ?? []).enumerated().map { ($0.element, $0.offset) })
            return visible.sorted { a, b in
                let ra = rank[a.kind] ?? 99, rb = rank[b.kind] ?? 99
                if ra != rb { return ra < rb }
                // 同类型内：有电量的在前，其次电量高者在前
                return (a.level ?? -1) > (b.level ?? -1)
            }
        }
    }

    private var slotCount: Int {
        family == .systemSmall ? 4 : 8
    }

    private var columns: [GridItem] {
        let count = family == .systemSmall ? 2 : 4
        let spacing: CGFloat = family == .systemSmall ? 9 : 5
        return Array(repeating: GridItem(.flexible(), spacing: spacing), count: count)
    }

    var body: some View {
        let slots = (0..<slotCount).map { devices.indices.contains($0) ? devices[$0] : nil }
        LazyVGrid(columns: columns, spacing: family == .systemSmall ? 10 : 15) {
            ForEach(slots.indices, id: \.self) { i in
                BatteryRing(device: slots[i])
            }
        }
        .padding(.horizontal, family == .systemSmall ? 8 : 3)
        .padding(.vertical, family == .systemSmall ? 8 : 12)
        .background(WidgetGlassBackground())
        .widgetURL(URL(string: "powerbar://refresh"))
        .containerBackground(for: .widget) {
            // 对齐系统电池小组件：半透明磨砂玻璃，透出桌面壁纸
            Rectangle().fill(.ultraThinMaterial)
        }
    }
}

// MARK: - 小组件液态玻璃叠加层

private struct WidgetGlassBackground: View {
    @Environment(\.colorScheme) private var scheme
    private var isDark: Bool { scheme == .dark }

    var body: some View {
        ZStack {
            // 玻璃厚度：左上受光、右下积影
            LinearGradient(
                colors: isDark
                    ? [Color.white.opacity(0.07), Color.white.opacity(0.01), Color.clear, Color.black.opacity(0.10)]
                    : [Color.white.opacity(0.30), Color.white.opacity(0.08), Color.clear, Color.black.opacity(0.05)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            // 斜向镜面条 —— 液态玻璃那道流动反光
            GeometryReader { geo in
                LinearGradient(
                    colors: [Color.white.opacity(0), Color.white.opacity(isDark ? 0.07 : 0.16), Color.white.opacity(0)],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(width: geo.size.width * 0.62, height: geo.size.height * 1.8)
                .rotationEffect(.degrees(24))
                .offset(x: -geo.size.width * 0.18, y: -geo.size.height * 0.34)
                .blur(radius: 20)
            }
            .blendMode(.plusLighter)
            .allowsHitTesting(false)

            // 顶部高光带
            VStack(spacing: 0) {
                LinearGradient(colors: [Color.white.opacity(isDark ? 0.12 : 0.40), Color.white.opacity(0)],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: 100)
                Spacer(minLength: 0)
            }
            .blendMode(.plusLighter)
            .allowsHitTesting(false)

            // 底部内反射
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                LinearGradient(colors: [Color.white.opacity(0), Color.white.opacity(isDark ? 0.05 : 0.14)],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: 64)
            }
            .blendMode(.plusLighter)
            .allowsHitTesting(false)
        }
    }
}

// MARK: - 圆环

struct BatteryRing: View {
    let device: BatteryDevice?
    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var scheme

    private var level: Int? { device?.level }
    private var levelText: String {
        guard let level else { return "--" }
        return "\(level)%"
    }

    private var ringSize: CGFloat { family == .systemSmall ? 50 : 46 }
    private var ringWidth: CGFloat { 5 }
    private var numberSize: CGFloat { family == .systemSmall ? 12 : 11 }

    private var levelColor: Color {
        guard let level else { return .secondary }
        if level < 10 { return .red }
        if level < 20 { return .yellow }
        return Color(red: 7/255, green: 208/255, blue: 57/255)
    }

    var body: some View {
        VStack(spacing: family == .systemSmall ? 5 : 2) {
            ZStack {
                // 完整灰色底环
                Circle()
                    .stroke(.secondary.opacity(0.35), lineWidth: ringWidth)
                if let level {
                    Circle()
                        .trim(from: 0, to: CGFloat(level) / 100)
                        .stroke(levelColor, style: StrokeStyle(lineWidth: ringWidth, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        // 水平镜像，电量弧沿左侧向下（与参考组件一致）
                        .scaleEffect(x: -1, y: 1)
                }
                if let device {
                    Image(systemName: device.kind.symbol)
                        .font(.system(size: family == .systemSmall ? 20 : 18))
                        .foregroundStyle(.primary)
                    if device.isCharging, level != nil {
                        // 浅色：黑色实心闪电 + 白色描边（对照系统电量小组件）；深色：反转为白色实心 + 黑色描边
                        let outline: Color = scheme == .dark ? .black : .white
                        let fill: Color = scheme == .dark ? .white : .black
                        ZStack {
                            Image(systemName: "bolt.fill")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(outline)
                                .scaleEffect(1.3)
                            Image(systemName: "bolt.fill")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(fill)
                        }
                        .offset(y: -(ringSize / 2 - 2))
                    }
                }
            }
            .frame(width: ringSize, height: ringSize)
            Text(device != nil ? levelText : "")
                .font(.system(size: numberSize, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.primary)
                .frame(height: 16)
                .opacity(device != nil ? 1 : 0)
        }
    }
}

// MARK: - Widget 定义

struct BatteryWidget: Widget {
    let kind = "PowerBarBatteryWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: Provider()) { entry in
            BatteryWidgetView(entry: entry)
        }
        .configurationDisplayName("设备电量")
        .description("显示手机、手表、平板、键鼠与另一台 Mac 的电量")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

@main
struct PowerBarWidgetBundle: WidgetBundle {
    var body: some Widget {
        BatteryWidget()
    }
}
