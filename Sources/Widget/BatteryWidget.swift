import WidgetKit
import SwiftUI

struct BatteryEntry: TimelineEntry {
    let date: Date
    let snapshot: BatterySnapshot?
    let prefs: WidgetPrefs
}

struct Provider: TimelineProvider {
    func placeholder(in context: Context) -> BatteryEntry {
        BatteryEntry(date: Date(), snapshot: nil, prefs: .default)
    }

    func getSnapshot(in context: Context, completion: @escaping (BatteryEntry) -> Void) {
        // 偏好只在 Provider 层读一次，随 entry 传入视图；视图重绘不再每帧读盘解码
        completion(BatteryEntry(date: Date(), snapshot: SharedStore.load(), prefs: SharedStore.loadPrefs()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<BatteryEntry>) -> Void) {
        let entry = BatteryEntry(date: Date(), snapshot: SharedStore.load(), prefs: SharedStore.loadPrefs())
        completion(Timeline(entries: [entry],
                           policy: .after(Date().addingTimeInterval(900))))
    }
}

// MARK: - 卡片

struct BatteryWidgetView: View {
    let entry: BatteryEntry
    @Environment(\.colorScheme) private var scheme

    private var devices: [BatteryDevice] {
        let prefs = entry.prefs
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

    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 5), count: 4)
    }

    var body: some View {
        let slots = (0..<8).map { devices.indices.contains($0) ? devices[$0] : nil }
        LazyVGrid(columns: columns, spacing: 15) {
            ForEach(slots.indices, id: \.self) { i in
                BatteryRing(device: slots[i])
            }
        }
        .padding(.horizontal, 3)
        // 顶部留白加大、底部收紧，整体内容下移，避免顶部局促、底部偏空
        .padding(.top, 18)
        .padding(.bottom, 6)
        .widgetURL(URL(string: "powerbar://refresh"))
        .containerBackground(for: .widget) {
            // 不自绘填充：卡片表面交由系统合成（全彩给浅色/深色默认表面，色调/透明给主题玻璃）
            Color.clear
        }
    }
}

// MARK: - 圆环

struct BatteryRing: View {
    let device: BatteryDevice?
    @Environment(\.colorScheme) private var scheme

    private var level: Int? { device?.level }
    private var levelText: String {
        guard let level else { return "--" }
        return "\(level)%"
    }

    private let ringSize: CGFloat = 46
    private let ringWidth: CGFloat = 5
    private let numberSize: CGFloat = 11

    private var levelColor: Color {
        guard let level else { return .secondary }
        if level < 10 { return .red }
        if level < 20 { return .yellow }
        return Color(red: 7/255, green: 208/255, blue: 57/255)
    }

    var body: some View {
        VStack(spacing: 2) {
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
                        .font(.system(size: 18))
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
        .supportedFamilies([.systemMedium])
    }
}

@main
struct PowerBarWidgetBundle: WidgetBundle {
    var body: some Widget {
        BatteryWidget()
    }
}
