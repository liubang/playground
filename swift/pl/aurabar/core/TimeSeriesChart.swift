import SwiftUI

/// Compact, time-aligned sparkline. Hover snaps to measured samples, not to
/// an interpolated value between points or across a break in sampling.
struct TimeSeriesChart: View {
    struct Series {
        let label: String
        let color: Color
        let points: [StatsTrend.Point]
        var fill = false
        var dashed = false
    }

    let series: [Series]
    let maxY: Double
    let scaleLabel: String
    let accessibilityLabel: String
    let emptyMessage: String
    let formatValue: (Double) -> String

    @Environment(\.theme) private var theme
    @State private var hoverPosition: Double?
    private let plotInset: CGFloat = 6

    var body: some View {
        let points = series.first(where: { !$0.points.isEmpty })?.points ?? []
        let selected = hoverPosition.flatMap { StatsTrend.nearestPoint(to: $0, in: points) }
        VStack(spacing: 5) {
            Canvas { context, size in
                let plot = CGRect(origin: .zero, size: size).insetBy(dx: plotInset, dy: plotInset)
                drawGrid(context, in: plot)
                for item in series {
                    drawSeries(item, context: context, plot: plot)
                }
                if let selected {
                    drawSelection(at: selected.position, context: context, plot: plot)
                }
            }
            .frame(height: 68)
            .background(theme.background.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                if points.isEmpty {
                    Text(emptyMessage)
                        .font(.caption)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(theme.cardBackground, in: Capsule())
                } else {
                    GeometryReader { proxy in
                        Color.clear
                            .contentShape(Rectangle())
                            .onContinuousHover { phase in
                                switch phase {
                                case let .active(location):
                                    let width = max(1, proxy.size.width - 2 * plotInset)
                                    hoverPosition = Double((location.x - plotInset) / width)
                                case .ended:
                                    hoverPosition = nil
                                }
                            }
                    }
                }
            }
            Group {
                if let selected {
                    hoverReadout(at: selected.position)
                } else {
                    axisLabels(hasSamples: !points.isEmpty)
                }
            }
            .font(.caption2)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
        }
        .foregroundStyle(theme.statsSecondary)
        .onDisappear { hoverPosition = nil }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(accessibilitySummary(at: points.last?.position))
    }

    private func axisLabels(hasSamples: Bool) -> some View {
        HStack {
            Text("\(StatsTrend.windowMinutes) 分钟前")
            Spacer(minLength: 4)
            if hasSamples {
                Text("上限 \(scaleLabel)").monospacedDigit()
            }
            Spacer(minLength: 4)
            Text("现在")
        }
    }

    private func hoverReadout(at position: Double) -> some View {
        HStack(spacing: 8) {
            Text(ageLabel(at: position))
            Spacer(minLength: 0)
            ForEach(series.indices, id: \.self) { index in
                let item = series[index]
                if let point = item.points.first(where: { $0.position == position }) {
                    HStack(spacing: 4) {
                        Circle().fill(item.color).frame(width: 5, height: 5)
                        Text("\(item.label) \(formatValue(point.value))")
                            .foregroundStyle(theme.textPrimary)
                    }
                }
            }
        }
        .monospacedDigit()
    }

    private func ageLabel(at position: Double) -> String {
        let seconds = Int(((1 - position) * (StatsTrend.window / .seconds(1))).rounded())
        return seconds == 0 ? "最新样本" : "\(seconds) 秒前"
    }

    private func accessibilitySummary(at position: Double?) -> String {
        guard let position else { return emptyMessage }
        let values = series.compactMap { item in
            item.points.first { $0.position == position }.map { "\(item.label) \(formatValue($0.value))" }
        }
        return ([ageLabel(at: position)] + values + ["纵轴范围 0 到 \(scaleLabel)"]).joined(separator: "，")
    }

    private func drawGrid(_ context: GraphicsContext, in plot: CGRect) {
        let grid = Path { path in
            for y in [plot.minY, plot.midY, plot.maxY] {
                path.move(to: CGPoint(x: plot.minX, y: y))
                path.addLine(to: CGPoint(x: plot.maxX, y: y))
            }
        }
        context.stroke(grid, with: .color(theme.cardBorder), style: StrokeStyle(lineWidth: 0.75, dash: [3, 3]))
    }

    private func location(of point: StatsTrend.Point, in plot: CGRect) -> CGPoint {
        let fraction = min(max(point.value / maxY, 0), 1)
        return CGPoint(x: plot.minX + plot.width * point.position, y: plot.maxY - plot.height * fraction)
    }

    private func drawSeries(_ item: Series, context: GraphicsContext, plot: CGRect) {
        var segment: [CGPoint] = []
        for point in item.points {
            if point.startsSegment {
                drawSegment(segment, for: item, context: context, plot: plot)
                segment.removeAll(keepingCapacity: true)
            }
            segment.append(location(of: point, in: plot))
        }
        drawSegment(segment, for: item, context: context, plot: plot)
        if segment.count > 1, let last = segment.last {
            drawDot(at: last, radius: item.dashed ? 1.8 : 2.4, color: item.color, context: context)
        }
    }

    private func drawSegment(_ points: [CGPoint], for item: Series, context: GraphicsContext, plot: CGRect) {
        guard let first = points.first, let last = points.last else { return }
        guard points.count > 1 else {
            drawDot(at: first, radius: item.dashed ? 1.8 : 2.4, color: item.color, context: context)
            return
        }
        let line = Path { $0.addLines(points) }
        if item.fill {
            var area = line
            area.addLine(to: CGPoint(x: last.x, y: plot.maxY))
            area.addLine(to: CGPoint(x: first.x, y: plot.maxY))
            area.closeSubpath()
            context.fill(area, with: .linearGradient(
                Gradient(colors: [item.color.opacity(0.28), item.color.opacity(0.03)]),
                startPoint: CGPoint(x: 0, y: plot.minY),
                endPoint: CGPoint(x: 0, y: plot.maxY),
            ))
        }
        context.stroke(line, with: .color(item.color), style: StrokeStyle(
            lineWidth: 1.7, lineCap: .round, lineJoin: .round, dash: item.dashed ? [3, 3] : [],
        ))
    }

    private func drawSelection(at position: Double, context: GraphicsContext, plot: CGRect) {
        let x = plot.minX + plot.width * position
        let line = Path {
            $0.move(to: CGPoint(x: x, y: plot.minY))
            $0.addLine(to: CGPoint(x: x, y: plot.maxY))
        }
        context.stroke(line, with: .color(theme.textPrimary.opacity(0.45)), lineWidth: 1)
        // A smaller marker stays visible when both series have the same reading.
        for item in series {
            if let point = item.points.first(where: { $0.position == position }) {
                let center = location(of: point, in: plot)
                if !item.dashed {
                    drawDot(at: center, radius: 5, color: theme.cardBackground, context: context)
                }
                drawDot(at: center, radius: item.dashed ? 2 : 3.5, color: item.color, context: context)
            }
        }
    }

    private func drawDot(at point: CGPoint, radius: CGFloat, color: Color, context: GraphicsContext) {
        let rect = CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2)
        context.fill(Path(ellipseIn: rect), with: .color(color))
    }
}
