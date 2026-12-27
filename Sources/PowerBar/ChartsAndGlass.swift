import Cocoa
import SwiftUI
import Combine
import ServiceManagement
import IOKit
import WidgetKit
import UserNotifications


// MARK: - 图表

struct Sparkline: View {
    let samples: [Double]

    var body: some View {
        GeometryReader { geo in
            // 一次遍历求极值，避免 max() / min() 两次扫过 samples
            let bounds = samples.reduce((max: 1.0, min: 0.0)) { acc, v in
                (max: Swift.max(acc.max, v), min: Swift.min(acc.min, v))
            }
            let maxV = bounds.max
            let minV = Swift.min(bounds.min, maxV)
            let span = max(maxV - minV, 1)
            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color(nsColor: .textBackgroundColor).opacity(0.35))

                if samples.count <= 1 {
                    Text("采样中…")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }

                if samples.count > 1 {
                    Path { path in
                        for (i, v) in samples.enumerated() {
                            let x = geo.size.width * CGFloat(i) / CGFloat(samples.count - 1)
                            let y = geo.size.height - geo.size.height * CGFloat((v - minV) / span) * 0.9 - geo.size.height * 0.05
                            if i == 0 { path.move(to: CGPoint(x: x, y: y)) } else { path.addLine(to: CGPoint(x: x, y: y)) }
                        }
                    }
                    .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 1.4, lineCap: .round))

                    Path { path in
                        for (i, v) in samples.enumerated() {
                            let x = geo.size.width * CGFloat(i) / CGFloat(samples.count - 1)
                            let y = geo.size.height - geo.size.height * CGFloat((v - minV) / span) * 0.9 - geo.size.height * 0.05
                            if i == 0 { path.move(to: CGPoint(x: x, y: y)) } else { path.addLine(to: CGPoint(x: x, y: y)) }
                        }
                        path.addLine(to: CGPoint(x: geo.size.width, y: geo.size.height))
                        path.addLine(to: CGPoint(x: 0, y: geo.size.height))
                        path.closeSubpath()
                    }
                    .fill(LinearGradient(colors: [Color.accentColor.opacity(0.22), Color.accentColor.opacity(0.02)],
                                         startPoint: .top, endPoint: .bottom))
                }
            }
        }
    }
}

// MARK: - 详情面板


// MARK: - 详情面板

extension View {
    @ViewBuilder
    func noFocusEffect() -> some View {
        if #available(macOS 14.0, *) {
            self.focusEffectDisabled()
        } else {
            self
        }
    }
}

// MARK: - 液态玻璃

/// 原生毛玻璃底层（macOS 26/27 液态玻璃的材质基底）


// MARK: - 液态玻璃

/// 原生毛玻璃底层（macOS 26/27 液态玻璃的材质基底）
struct VisualEffectLayer: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .popover
    var blending: NSVisualEffectView.BlendingMode = .behindWindow

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blending
        view.state = .active
        view.isEmphasized = true
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blending
    }
}

/// 主面板玻璃底：毛玻璃 + 角部柔光 + 顶部镜面高光


/// 主面板玻璃底：毛玻璃 + 角部柔光 + 顶部镜面高光
struct LiquidGlassBackground: View {
    @Environment(\.colorScheme) private var scheme
    var strength: Double = 1.0

    private var isDark: Bool { scheme == .dark }

    /// 玻璃强度缩放各层叠加透明度
    private func o(_ v: Double) -> Double { v * strength }

    var body: some View {
        ZStack {
            // 不再铺材质，靠 popover 自身的背景，尽量不压白
            Color.clear

            // 玻璃厚度：左上受光、右下积影
            LinearGradient(
                colors: isDark
                    ? [Color.white.opacity(o(0.07)), Color.white.opacity(o(0.01)), Color.clear, Color.black.opacity(o(0.10))]
                    : [Color.white.opacity(o(0.30)), Color.white.opacity(o(0.08)), Color.clear, Color.black.opacity(o(0.05))],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            // 斜向镜面条 —— 液态玻璃那道流动反光
            GeometryReader { geo in
                LinearGradient(
                    colors: [Color.white.opacity(o(0)), Color.white.opacity(isDark ? o(0.07) : o(0.16)), Color.white.opacity(o(0))],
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
                LinearGradient(colors: [Color.white.opacity(isDark ? o(0.12) : o(0.40)), Color.white.opacity(0)],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: 100)
                Spacer(minLength: 0)
            }
            .blendMode(.plusLighter)
            .allowsHitTesting(false)

            // 底部内反射
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                LinearGradient(colors: [Color.white.opacity(0), Color.white.opacity(isDark ? o(0.05) : o(0.14))],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: 64)
            }
            .blendMode(.plusLighter)
            .allowsHitTesting(false)
        }
    }
}

/// 玻璃卡片：半透明叠加 + 高光描边 + 极轻投影


/// 玻璃卡片：半透明叠加 + 高光描边 + 极轻投影
struct GlassCard: ViewModifier {
    var radius: CGFloat = 12
    @Environment(\.colorScheme) private var scheme

    private var isDark: Bool { scheme == .dark }

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(Color.white.opacity(isDark ? 0.06 : 0.28))
                    .overlay(
                        // 内顶光：模拟玻璃上沿的受光
                        RoundedRectangle(cornerRadius: radius, style: .continuous)
                            .fill(
                                LinearGradient(colors: [Color.white.opacity(isDark ? 0.07 : 0.20), Color.white.opacity(0)],
                                               startPoint: .top, endPoint: .bottom)
                            )
                            .blendMode(.plusLighter)
                            .allowsHitTesting(false)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: radius, style: .continuous)
                            .strokeBorder(
                                LinearGradient(
                                    colors: [Color.white.opacity(isDark ? 0.26 : 0.70),
                                             Color.white.opacity(isDark ? 0.06 : 0.26),
                                             Color.white.opacity(isDark ? 0.02 : 0.14)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                ),
                                lineWidth: 1
                            )
                    )
                    .shadow(color: Color.black.opacity(isDark ? 0.32 : 0.09), radius: 8, x: 0, y: 3)
            )
    }
}


extension View {
    func glassCard(radius: CGFloat = 10) -> some View {
        modifier(GlassCard(radius: radius))
    }
}
