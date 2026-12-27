import SwiftUI
import WeightroomCore

// MARK: - Donut ring chart

struct DonutRing: View {
    struct Segment: Identifiable {
        let id = UUID()
        let fraction: Double   // 0..1 of the whole ring
        let color: Color
    }

    let segments: [Segment]
    var centerTitle: String = ""
    var centerSubtitle: String?
    var lineWidth: CGFloat = 16

    @State private var progress: Double = 0

    private var gap: Double { 0.006 }

    var body: some View {
        ZStack {
            // Track
            Circle()
                .stroke(Theme.track, lineWidth: lineWidth)

            // Segments, drawn in order with a sweeping reveal.
            ForEach(Array(segmentRanges.enumerated()), id: \.offset) { _, range in
                Circle()
                    .trim(from: range.start * progress, to: max(range.start * progress, range.end * progress))
                    .stroke(range.color,
                            style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }

            VStack(spacing: 1) {
                Text(centerTitle)
                    .font(.system(.title2, design: .rounded, weight: .bold))
                    .foregroundStyle(Theme.textPrimary)
                    .monospacedDigit()
                if let centerSubtitle {
                    Text(centerSubtitle)
                        .font(.caption2)
                        .foregroundStyle(Theme.textSecondary)
                }
            }
        }
        .padding(lineWidth / 2 + 2)
        .onAppear {
            withAnimation(.easeOut(duration: 1.1)) { progress = 1 }
        }
        .onChange(of: centerTitle) { _, _ in
            // Redraw sweep when the data changes identity.
            progress = 0
            withAnimation(.easeOut(duration: 0.7)) { progress = 1 }
        }
    }

    /// Cumulative (start, end, color) ranges with small gaps between segments.
    private var segmentRanges: [(start: Double, end: Double, color: Color)] {
        var result: [(Double, Double, Color)] = []
        var cursor = 0.0
        for segment in segments where segment.fraction > 0 {
            let end = min(1.0, cursor + segment.fraction)
            let start = min(cursor + gap / 2, end)
            let cappedEnd = max(start, end - gap / 2)
            result.append((start, cappedEnd, segment.color))
            cursor = end
            if cursor >= 1.0 { break }
        }
        return result
    }
}

// MARK: - Segmented health bar

struct HealthBar: View {
    struct Slice: Identifiable {
        let id = UUID()
        let count: Int
        let color: Color
        let label: String
    }

    let slices: [Slice]

    private var total: Int { max(1, slices.reduce(0) { $0 + $1.count }) }
    private var visible: [Slice] { slices.filter { $0.count > 0 } }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            GeometryReader { geo in
                HStack(spacing: 3) {
                    ForEach(visible) { slice in
                        barSegment(slice: slice, totalWidth: geo.size.width)
                    }
                }
            }
            .frame(height: 10)

            legend
        }
        .animation(.easeOut(duration: 0.6), value: slices.map(\.count))
    }

    private func barSegment(slice: Slice, totalWidth: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 4, style: .continuous)
            .fill(slice.color)
            .frame(width: max(8, totalWidth * CGFloat(slice.count) / CGFloat(total)))
    }

    private var legend: some View {
        HStack(spacing: 12) {
            ForEach(slices) { slice in
                HStack(spacing: 4) {
                    Circle().fill(slice.color).frame(width: 6, height: 6)
                    Text(slice.label)
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                    Text("\(slice.count)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                        .monospacedDigit()
                }
            }
        }
    }
}

// MARK: - Top models horizontal bars

struct TopModelsBars: View {
    let items: [(name: String, bytes: Int64, color: Color)]
    var onSelect: ((Int) -> Void)?

    @State private var appeared = false

    private var maxBytes: Int64 { max(1, items.map(\.bytes).max() ?? 1) }

    var body: some View {
        VStack(spacing: 9) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                Button {
                    onSelect?(index)
                } label: {
                    HStack(spacing: 8) {
                        Text(item.name)
                            .font(.callout)
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(width: 170, alignment: .leading)
                        GeometryReader { geo in
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(
                                    LinearGradient(
                                        colors: [item.color.opacity(0.55), item.color],
                                        startPoint: .leading, endPoint: .trailing
                                    )
                                )
                                .frame(width: appeared
                                        ? max(4, geo.size.width * CGFloat(item.bytes) / CGFloat(maxBytes))
                                        : 0)
                        }
                        .frame(height: 12)
                        Text(SizeFormat.string(item.bytes))
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                            .monospacedDigit()
                            .frame(width: 74, alignment: .trailing)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .onAppear {
            withAnimation(.spring(duration: 0.9, bounce: 0.12).delay(0.2)) { appeared = true }
        }
        .onChange(of: items.map(\.bytes)) { _, _ in
            appeared = false
            withAnimation(.spring(duration: 0.7, bounce: 0.1)) { appeared = true }
        }
    }
}

// MARK: - Count-up number

struct CountUpText: View {
    enum Kind {
        case bytes(Int64)
        case count(Int)
    }

    let kind: Kind

    @State private var displayed: Double = 0

    private var target: Double {
        switch kind {
        case .bytes(let b): return Double(b)
        case .count(let c): return Double(c)
        }
    }

    var body: some View {
        Text(formatted(displayed))
            .font(.system(.title3, design: .rounded, weight: .bold))
            .foregroundStyle(Theme.textPrimary)
            .monospacedDigit()
            .contentTransition(.numericText())
            .onAppear {
                withAnimation(.easeOut(duration: 0.9)) { displayed = target }
            }
            .onChange(of: target) { _, newValue in
                withAnimation(.easeOut(duration: 0.6)) { displayed = newValue }
            }
    }

    private func formatted(_ value: Double) -> String {
        switch kind {
        case .bytes: return SizeFormat.string(Int64(value))
        case .count: return "\(Int(value))"
        }
    }
}

// MARK: - Sparkline

/// Thin area+line chart for the storage timeline.
struct Sparkline: View {
    let values: [Double]          // normalized-ish raw values; scaled internally
    var strokeColor: Color = Theme.accentStart
    var fillColor: Color = Theme.accentStart.opacity(0.15)
    var height: CGFloat = 44

    @State private var appeared = false

    var body: some View {
        Canvas { context, size in
            guard values.count > 1,
                  let maxValue = values.max(), maxValue > 0,
                  let minValue = values.min()
            else { return }

            let span = max(1.0, maxValue - minValue)
            let step = size.width / CGFloat(values.count - 1)
            var points: [CGPoint] = []
            for (index, value) in values.enumerated() {
                let x = CGFloat(index) * step
                let fraction = CGFloat((value - minValue) / span)
                // Keep the line off the very edges for legibility.
                let y = size.height * (0.92 - 0.84 * fraction)
                points.append(CGPoint(x: x, y: y))
            }

            var linePath = Path()
            linePath.move(to: points[0])
            for point in points.dropFirst() { linePath.addLine(to: point) }

            var areaPath = linePath
            areaPath.addLine(to: CGPoint(x: size.width, y: size.height))
            areaPath.addLine(to: CGPoint(x: 0, y: size.height))
            areaPath.closeSubpath()

            context.fill(areaPath, with: .color(fillColor))
            context.stroke(
                linePath,
                with: .color(strokeColor),
                style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round)
            )
        }
        .frame(height: height)
        .opacity(appeared ? 1 : 0)
        .onAppear {
            withAnimation(.easeOut(duration: 0.8)) { appeared = true }
        }
    }
}

// MARK: - Chips & pills

/// Small colored capsule chip (format, quant, tag).
struct Chip: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2.5)
            .background(color.opacity(0.16), in: Capsule())
            .foregroundStyle(color)
            .overlay(Capsule().strokeBorder(color.opacity(0.25), lineWidth: 0.5))
    }
}

struct FormatChip: View {
    let format: ModelFormat
    var body: some View {
        Chip(text: format.label, color: Theme.formatColor(format))
    }
}

struct QuantChip: View {
    let quant: Quant?
    var body: some View {
        if let quant {
            Chip(text: quant.label, color: Theme.accentStart)
        }
    }
}

struct KindChip: View {
    let kind: AssetKind
    var body: some View {
        Chip(text: kind.label, color: Theme.textSecondary)
    }
}

/// Status indicator: tinted dot + label.
struct StatusPill: View {
    let status: ModelStatus

    var body: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(Theme.statusColor(status))
                .frame(width: 6, height: 6)
            Text(status.label)
                .font(.caption)
                .foregroundStyle(Theme.statusColor(status))
            if case .partial(let missing) = status {
                Text("(\(missing.count))")
                    .font(.caption)
                    .foregroundStyle(Theme.textTertiary)
                    .help("Missing: " + missing.joined(separator: ", "))
            }
        }
    }
}

/// Pulsing orange dot — model currently in use.
struct PulsingDot: View {
    @State private var pulse = false

    var body: some View {
        Circle()
            .fill(Theme.statusPartial)
            .frame(width: 7, height: 7)
            .scaleEffect(pulse ? 1.3 : 0.85)
            .opacity(pulse ? 0.5 : 1.0)
            .animation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true), value: pulse)
            .onAppear { pulse = true }
            .help("Currently loaded in memory or held open by another process")
    }
}

/// Proportional size bar used in table rows and detail views.
struct SizeBar: View {
    let fraction: Double   // 0..1
    var color: Color = Theme.accentStart
    var height: CGFloat = 5

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.track)
                Capsule()
                    .fill(
                        LinearGradient(colors: [color.opacity(0.6), color],
                                       startPoint: .leading, endPoint: .trailing)
                    )
                    .frame(width: max(2, geo.size.width * min(1.0, fraction)))
            }
        }
        .frame(height: height)
    }
}