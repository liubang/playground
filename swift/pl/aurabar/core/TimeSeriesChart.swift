import SwiftUI

/// Compact, time-aligned sparkline for the monitoring popovers. Canvas
/// redraws the measured points without interpolating peaks or animating
/// the whole view as the window advances.
struct TimeSeriesChart: View {
    struct Series {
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

    @Environment(\.theme) private var theme

    var body: some View {
        let hasSamples = series.contains { !$0.points.isEmpty }
        VStack(spacing: 3) {
            Canvas { context, size in
                let plot = CGRect(origin: .zero, size: size).insetBy(dx: 5, dy: 5)
                drawGrid(context, in: plot)
                for item in series {
                    drawSeries(item, context: context, plot: plot)
                }
            }
            .frame(height: 60)
            .overlay {
                if !hasSamples {
                    Text(emptyMessage)
                        .font(.caption)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(theme.cardBackground, in: Capsule())
                }
            }
            HStack {
                Text("\(StatsTrend.windowMinutes) 分钟前")
                Spacer()
                if hasSamples {
                    Text("上限 \(scaleLabel)")
                        .monospacedDigit()
                }
                Spacer()
                Text("现在")
            }
            .font(.caption2)
            .lineLimit(1)
        }
        .foregroundStyle(theme.statsSecondary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(hasSamples ? "纵轴范围 0 到 \(scaleLabel)" : emptyMessage)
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

    private func drawSeries(_ item: Series, context: GraphicsContext, plot: CGRect) {
        let plotted = item.points.map { point in
            let fraction = min(max(point.value / maxY, 0), 1)
            return CGPoint(x: plot.minX + plot.width * point.position, y: plot.maxY - plot.height * fraction)
        }
        guard let first = plotted.first, let last = plotted.last else { return }
        if plotted.count > 1 {
            let line = Path { $0.addLines(plotted) }
            if item.fill {
                var area = line
                area.addLine(to: CGPoint(x: last.x, y: plot.maxY))
                area.addLine(to: CGPoint(x: first.x, y: plot.maxY))
                area.closeSubpath()
                context.fill(area, with: .linearGradient(
                    Gradient(colors: [item.color.opacity(0.26), item.color.opacity(0.04)]),
                    startPoint: CGPoint(x: 0, y: plot.minY),
                    endPoint: CGPoint(x: 0, y: plot.maxY),
                ))
            }
            context.stroke(line, with: .color(item.color), style: StrokeStyle(
                lineWidth: 1.7, lineCap: .round, lineJoin: .round, dash: item.dashed ? [3, 3] : [],
            ))
        }
        // Leave the primary series' endpoint visible when the two readings overlap.
        let radius: CGFloat = item.dashed ? 1.5 : 2.5
        context.fill(Path(ellipseIn: CGRect(x: last.x - 4, y: last.y - 4, width: 8, height: 8)), with: .color(item.color.opacity(0.20)))
        context.fill(Path(ellipseIn: CGRect(x: last.x - radius, y: last.y - radius, width: radius * 2, height: radius * 2)), with: .color(item.color))
    }
}
