import SwiftUI

/// A distance axis for the approaching vehicle, ending at the passenger's boarding stop.
struct ShuttleApproachStrip: View {
    let stops: [(name: String, meters: Double)]
    let boarding: String
    let remaining: Double
    let threshold: Int
    let vehicleName: String
    let waiting: Bool

    @Environment(\.colorScheme) private var scheme
    private var wine: Color {
        scheme == .dark ? Color(red: 1, green: 0.59, blue: 0.70) : Color(red: 0.56, green: 0.06, blue: 0.21)
    }

    private var approaching: [(name: String, meters: Double)] {
        guard remaining.isFinite, remaining > 0 else { return [] }
        return stops.filter { $0.meters > 0 && $0.meters < remaining }
    }

    private var showAlert: Bool {
        waiting && threshold > 0 && remaining.isFinite && remaining > Double(threshold)
    }

    private var distance: String {
        guard remaining.isFinite, remaining >= 0 else { return "距离待更新" }
        return "距上车站 " + remaining.formatted(.number.precision(.fractionLength(0))) + " 米"
    }

    private var description: String {
        var parts = [vehicleName, distance]
        if !approaching.isEmpty { parts.append("途经" + approaching.map(\.name).joined(separator: "、")) }
        if showAlert { parts.append("距上车站 \(threshold) 米时提醒") }
        parts.append("在\(boarding)上车")
        return parts.joined(separator: "，")
    }

    private struct Mark {
        let x: CGFloat
        let name: String
        let width: CGFloat
        let labelY: CGFloat?
    }

    var body: some View {
        GeometryReader { proxy in
            strip(width: proxy.size.width)
        }
        .frame(height: 86)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(description)
        .help(description)
    }

    private func strip(width: CGFloat) -> some View {
        let left: CGFloat = 15
        let right = max(left, width - 15)
        let startWidth = min(width * 0.36, max(46, CGFloat(vehicleName.count) * 14 + 6))
        let endWidth = min(width * 0.48, max(70, CGFloat(boarding.count) * 14 + 50))
        let alertWidth = min(width, 85 + CGFloat(String(threshold).count) * 7)
        let alertX = showAlert ? left + (right - left) * CGFloat(1 - Double(threshold) / remaining) : nil
        let alertLabelX = min(max(alertWidth / 2, alertX ?? 0), width - alertWidth / 2)
        let marks = marks(left: left, right: right,
                          reservedTop: alertX.map { _ in (alertLabelX - alertWidth / 2)...(alertLabelX + alertWidth / 2) },
                          lowerSpace: startWidth...max(startWidth, width - endWidth))

        return ZStack(alignment: .topLeading) {
            Capsule().fill(wine.opacity(0.66))
                .frame(width: right - left, height: 3).position(x: width / 2, y: 43)
            if let x = alertX {
                // Keep the pointer at the exact threshold even when it falls under an endpoint icon.
                let nearIcon = min(x - left, right - x) < 19
                Label("\(threshold) 米提醒", systemImage: "bell.fill")
                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(wine)
                    .lineLimit(1).frame(width: alertWidth).position(x: alertLabelX, y: 12)
                Path { path in
                    path.move(to: CGPoint(x: x, y: 27))
                    path.addLine(to: CGPoint(x: x - 4, y: 21))
                    path.addLine(to: CGPoint(x: x + 4, y: 21))
                    path.closeSubpath()
                }.fill(wine)
                if !nearIcon {
                    Capsule().fill(wine).frame(width: 2, height: 15).position(x: x, y: 35)
                    Circle().fill(wine).frame(width: 11, height: 11).position(x: x, y: 43)
                }
            } else if marks.allSatisfy({ $0.labelY == nil }) {
                Text(distance).font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary).lineLimit(1).frame(width: width).position(x: width / 2, y: 13)
            }
            ForEach(marks, id: \.x) { mark in
                if alertX.map({ abs(mark.x - $0) >= 14 }) ?? true {
                    Circle().fill(Color(nsColor: .windowBackgroundColor)).strokeBorder(wine, lineWidth: 2)
                        .frame(width: 10, height: 10).position(x: mark.x, y: 43)
                }
                if let y = mark.labelY {
                    Text(mark.name).font(.system(size: 12, weight: .medium))
                        .lineLimit(1).truncationMode(.tail).frame(width: mark.width).position(x: mark.x, y: y)
                }
            }
            Circle().fill(wine)
                .overlay { Image(systemName: "bus.fill").font(.system(size: 14))
                    .foregroundStyle(scheme == .dark ? Color.black : .white) }
                .frame(width: 28, height: 28).position(x: left, y: 43)
            Circle().fill(Color(nsColor: .windowBackgroundColor)).strokeBorder(wine, lineWidth: 3)
                .overlay { Circle().fill(wine).padding(6) }
                .frame(width: 22, height: 22).position(x: right, y: 43)
            Text(vehicleName).lineLimit(1).frame(width: startWidth, alignment: .leading)
                .position(x: startWidth / 2, y: 72)
            Text("上车 · \(boarding)").lineLimit(1).truncationMode(.middle)
                .frame(width: endWidth, alignment: .trailing).position(x: width - endWidth / 2, y: 72)
        }
        .font(.system(size: 13, weight: .semibold))
        .frame(width: width, height: 86)
    }

    /// Dots keep their proportional positions. Prefer hiding a label to moving its station.
    private func marks(left: CGFloat, right: CGFloat,
                       reservedTop: ClosedRange<CGFloat>?, lowerSpace: ClosedRange<CGFloat>) -> [Mark] {
        var result: [Mark] = []
        var upperEdge: CGFloat = 0
        var lowerEdge = lowerSpace.lowerBound + 8
        for stop in approaching {
            let x = left + (right - left) * CGFloat(1 - stop.meters / remaining)
            guard x - left >= 22, right - x >= 19, x - (result.last?.x ?? left) >= 13 else { continue }
            let half = min(64, max(16, CGFloat(stop.name.count) * 6.5 + 3), x, right + left - x)
            let range = (x - half)...(x + half)
            var labelY: CGFloat?
            if range.lowerBound >= upperEdge, reservedTop?.overlaps(range) != true {
                labelY = 13
                upperEdge = range.upperBound + 9
            } else if range.lowerBound >= lowerEdge, range.upperBound <= lowerSpace.upperBound - 8 {
                labelY = 72
                lowerEdge = range.upperBound + 9
            }
            result.append(.init(x: x, name: stop.name, width: half * 2, labelY: labelY))
        }
        return result
    }
}
