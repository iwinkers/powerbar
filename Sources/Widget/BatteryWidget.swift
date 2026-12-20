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
        let d = entry.snapshot?.devices ?? []
        // 有电量的设备排在前面，读不到电量的沉到末尾（与参考卡片布局一致）
        return d.sorted { ($0.level != nil) && ($1.level == nil) }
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
        LazyVGrid(columns: columns, spacing: family == .systemSmall ? 10 : 6) {
            ForEach(slots.indices, id: \.self) { i in
                BatteryRing(device: slots[i])
            }
        }
        .padding(.horizontal, family == .systemSmall ? 8 : 3)
        .padding(.vertical, family == .systemSmall ? 8 : 7)
        .containerBackground(for: .widget) {
            scheme == .dark ? Color(.windowBackgroundColor) : Color(red: 244/255, green: 244/255, blue: 244/255)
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

    private var ringSize: CGFloat { family == .systemSmall ? 50 : 56 }
    private var ringWidth: CGFloat { 5 }
    private var numberSize: CGFloat { family == .systemSmall ? 10 : 12 }

    private var levelColor: Color {
        guard let level else { return .secondary }
        if level < 10 { return .red }
        if level < 20 { return .yellow }
        return Color(red: 7/255, green: 208/255, blue: 57/255)
    }

    var body: some View {
        ZStack {
            // 灰色底环，底部留出缺口放百分比
            Circle()
                .trim(from: 0.58, to: 1.0)
                .stroke(.secondary.opacity(0.35), style: StrokeStyle(lineWidth: ringWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Circle()
                .trim(from: 0.0, to: 0.42)
                .stroke(.secondary.opacity(0.35), style: StrokeStyle(lineWidth: ringWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
            if let level {
                Circle()
                    .trim(from: 0, to: CGFloat(level) / 100)
                    .stroke(levelColor, style: StrokeStyle(lineWidth: ringWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    // 水平镜像，电量弧沿左侧向下（与参考组件一致）
                    .scaleEffect(x: -1, y: 1)
            }
            if let device, let level {
                Image(systemName: device.kind.symbol)
                    .font(.system(size: 16))
                    .foregroundStyle(.primary)
                    .offset(y: -4)
                Text(levelText)
                    .font(.system(size: numberSize, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.primary)
                    .offset(y: ringSize / 4)
                if device.isCharging {
                    // 浅色：黑色实心闪电 + 白色描边（对照系统电量小组件）；深色：反转为白色实心 + 黑色描边
                    let outline: Color = scheme == .dark ? .black : .white
                    let fill: Color = scheme == .dark ? .white : .black
                    ZStack {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(outline)
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(fill)
                    }
                    .offset(y: -(ringSize / 2 - 2))
                }
            }
        }
        .frame(width: ringSize, height: ringSize)
    }
}

extension BatteryDevice.Kind {
    var symbol: String {
        switch self {
        case .mac: return "laptopcomputer"
        case .keyboard: return "keyboard"
        case .mouse: return "computermouse"
        case .trackpad: return "rectangle.split.2x1"
        case .headset: return "headphones"
        case .phone: return "iphone"
        case .pad: return "ipad"
        case .watch: return "applewatch"
        case .other: return "questionmark"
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
