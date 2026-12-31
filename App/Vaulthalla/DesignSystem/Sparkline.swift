import SwiftUI
import VHNodes

/// The last day of one figure: its shape only, from zero, without axes. The line draws once when it arrives; new samples
/// just join it. A silence of the server is a gap in the line, not a line across it.
struct Sparkline: View {
    var trend: HealthTrend
    var window: ClosedRange<Date>

    @State private var drawn = false

    var body: some View {
        ZStack {
            Curve(trend: trend, window: window, isFilled: true)
                .fill(LinearGradient(colors: [Color.accentFill.opacity(0.24), .clear], startPoint: .top, endPoint: .bottom))
                .opacity(drawn ? 1 : 0)
            Curve(trend: trend, window: window)
                .trim(from: 0, to: drawn ? 1 : 0)
                .stroke(Color.accentFill, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
        }
        .onAppear { withAnimation(Motion.move(.long)) { drawn = true } }
        .accessibilityElement()
        .accessibilityLabel("\(trend.label), last 24 hours")
    }

    private struct Curve: Shape {
        var trend: HealthTrend
        var window: ClosedRange<Date>
        var isFilled = false

        nonisolated func path(in rect: CGRect) -> Path {
            // The stroke keeps inside the box.
            let box = rect.insetBy(dx: 1, dy: 1.5)
            let length = max(window.upperBound.timeIntervalSince(window.lowerBound), 1)
            let domain = trend.domain
            func place(_ point: HealthTrend.Point) -> CGPoint {
                let x = min(max(point.date.timeIntervalSince(window.lowerBound) / length, 0), 1)
                let y = (point.value - domain.lowerBound) / (domain.upperBound - domain.lowerBound)
                return CGPoint(x: box.minX + box.width * x, y: box.maxY - box.height * y)
            }
            return Path { path in
                for run in trend.runs where run.count > 1 {
                    let points = run.map(place)
                    path.addLines(points)
                    if isFilled, let first = points.first, let last = points.last {
                        path.addLine(to: CGPoint(x: last.x, y: rect.maxY))
                        path.addLine(to: CGPoint(x: first.x, y: rect.maxY))
                        path.closeSubpath()
                    }
                }
            }
        }
    }
}
