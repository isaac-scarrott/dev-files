import AppKit
import SwiftUI

// The unhovered notch is one glance: a cluster per provider, two thin bars each (5 hours above, the
// longer window below), and on the right the next wall. Hovering opens a flat table: a row per account
// or model group, a column per window. Amber means one thing, "this will stop you before it resets",
// and these views draw it wherever the snapshot says so; none of them decide anything.

private let amber = Color(red: 1.0, green: 0.722, blue: 0.271)  // #FFB845

private enum Metrics {
    // Expanded table: 122 + 10 + 106 + 14 + 3 × 86 + 2 × 12 = 534, inside 16pt of padding each side.
    static let providerColumn: CGFloat = 122
    static let accountColumn: CGFloat = 106
    static let meter: CGFloat = 86
    static let meterGap: CGFloat = 12
    static let providerGap: CGFloat = 10
    static let accountGap: CGFloat = 14
    static let tableWidth: CGFloat = 534
    static let padding: CGFloat = 16
    static let rowHeight: CGFloat = 30
    static let rowGap: CGFloat = 9
    static let groupGap: CGFloat = 10
    static let maxHeight: CGFloat = 540
}

// MARK: - Marks

/// Provider marks from bundled vectors, so they stay sharp at notch sizes. Untinted they keep their
/// brand colours; tinted they are a template, one colour whatever the vector says.
private struct ProviderMark: View {
    let name: String
    let size: CGFloat
    var tint: Color? = nil

    var body: some View {
        if let image = Self.image(name, template: tint != nil) {
            Group {
                if let tint {
                    Image(nsImage: image).renderingMode(.template).resizable().interpolation(.high)
                        .foregroundStyle(tint)
                } else {
                    Image(nsImage: image).resizable().interpolation(.high)
                }
            }
            .scaledToFit()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
        }
    }

    @MainActor private static var cache: [String: NSImage] = [:]

    @MainActor private static func image(_ name: String, template: Bool) -> NSImage? {
        let key = "\(name)|\(template)"
        if let cached = cache[key] { return cached }
        guard let url = Bundle.module.url(forResource: name, withExtension: "svg"),
              let original = NSImage(contentsOf: url) else { return nil }
        // Copied, so templating one use does not recolour the other.
        let image = (original.copy() as? NSImage) ?? original
        image.isTemplate = template
        cache[key] = image
        return image
    }
}

// MARK: - Compact

/// Left of the notch: every provider at once, small enough to take in without reading.
struct CompactMeters: View {
    @ObservedObject var store: UsageStore

    var body: some View {
        TimelineView(.everyMinute) { _ in
            HStack(spacing: 10) {
                ForEach(store.snapshot(now: .now).providers) { CompactCluster(provider: $0) }
            }
            .padding(.horizontal, 8)
        }
    }
}

private struct CompactCluster: View {
    let provider: CompactProvider

    var body: some View {
        HStack(spacing: 4) {
            ProviderMark(name: provider.mark, size: 11.5,
                         tint: .white.opacity(provider.dimmed ? 0.35 : 0.86))
            VStack(spacing: 2.5) {
                CompactBarView(bar: provider.fiveHour)
                CompactBarView(bar: provider.longWindow)
            }
            .opacity(provider.dimmed ? 0.35 : 1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(provider.name)
    }
}

private struct CompactBarView: View {
    let bar: CompactBar
    private static let width: CGFloat = 16
    private static let height: CGFloat = 2.5

    var body: some View {
        ZStack(alignment: .leading) {
            Capsule().fill(.white.opacity(bar.noLimit ? 0.06 : 0.16))
            if !bar.noLimit, !bar.missing, bar.utilization.displayPercent > 0 {
                Capsule()
                    .fill(bar.warns ? amber : .white.opacity(0.90))
                    .frame(width: Swift.max(Self.width * bar.utilization.displayPercent / 100, Self.height))
            }
        }
        .frame(width: Self.width, height: Self.height)
    }
}

/// Right of the notch: when the nearest wall is, or when it's back if it's here already. The provider
/// mark says whose wall it is, so the words can stay short. Empty while nothing is coming.
struct CompactNextOut: View {
    @ObservedObject var store: UsageStore

    var body: some View {
        TimelineView(.everyMinute) { _ in
            if let event = store.snapshot(now: .now).compactEvent {
                HStack(spacing: 5) {
                    ProviderMark(name: event.mark, size: 10, tint: .white.opacity(0.90))
                    Text(event.text)
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .foregroundStyle(amber)
                        .lineLimit(1)
                    if event.extraCount > 0 {
                        Text("+\(event.extraCount)")
                            .font(.system(size: 10, weight: .medium).monospacedDigit())
                            .foregroundStyle(amber.opacity(0.65))
                    }
                }
                .padding(.horizontal, 8)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(event.providerLabel) \(event.text)")
            }
        }
    }
}

// MARK: - Expanded

struct ExpandedView: View {
    @ObservedObject var store: UsageStore

    var body: some View {
        TimelineView(.everyMinute) { _ in
            ExpandedTable(groups: store.snapshot(now: .now).groups)
                .padding(.horizontal, Metrics.padding)
                .padding(.top, 6)
                .padding(.bottom, 16)
                .frame(width: Metrics.tableWidth + 2 * Metrics.padding)
        }
    }
}

private struct ExpandedTable: View {
    let groups: [ExpandedGroup]

    /// What the table needs when nothing is clipped: used only to decide whether it must scroll.
    private var naturalHeight: CGFloat {
        let rows = CGFloat(groups.reduce(0) { $0 + $1.rows.count })
        let groupCount = CGFloat(groups.count)
        return 20 + rows * Metrics.rowHeight + (rows - groupCount) * Metrics.rowGap
            + Swift.max(groupCount - 1, 0) * (2 * Metrics.groupGap + 1)
    }

    var body: some View {
        if groups.isEmpty {
            Text("No Claude accounts in ~/.cli-proxy-api, no Codex login, no Antigravity CLI and no OpenCode Go key")
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.5))
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: Metrics.tableWidth, alignment: .leading)
        } else if naturalHeight > Metrics.maxHeight {
            ScrollView(.vertical, showsIndicators: false) { table }
                .frame(width: Metrics.tableWidth, height: Metrics.maxHeight)
        } else {
            table
        }
    }

    private var table: some View {
        VStack(alignment: .leading, spacing: 0) {
            ColumnHeader().padding(.bottom, 8)
            ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
                if index > 0 { Hairline() }
                VStack(alignment: .leading, spacing: Metrics.rowGap) {
                    ForEach(Array(group.rows.enumerated()), id: \.element.id) { rowIndex, row in
                        TableRow(group: group, row: row, showsProvider: rowIndex == 0)
                    }
                }
            }
        }
        .frame(width: Metrics.tableWidth, alignment: .leading)
    }
}

/// One header for the whole table, over the three meter columns.
private struct ColumnHeader: View {
    var body: some View {
        HStack(spacing: 0) {
            Color.clear.frame(width: Metrics.providerColumn + Metrics.providerGap
                              + Metrics.accountColumn + Metrics.accountGap, height: 1)
            HStack(spacing: Metrics.meterGap) {
                ForEach(["5 HOURS", "WEEK", "MONTH"], id: \.self) { title in
                    Text(title).frame(width: Metrics.meter, alignment: .leading)
                }
            }
        }
        .font(.system(size: 9, weight: .semibold))
        .tracking(0.8)
        .foregroundStyle(.white.opacity(0.38))
    }
}

/// A hairline between providers: they are separate allowances, not rows of one table.
private struct Hairline: View {
    var body: some View {
        Rectangle()
            .fill(.white.opacity(0.08))
            .frame(height: 1)
            .padding(.vertical, Metrics.groupGap)
    }
}

private struct TableRow: View {
    let group: ExpandedGroup
    let row: ExpandedRow
    /// Only the first row of a provider names it.
    let showsProvider: Bool

    var body: some View {
        HStack(spacing: 0) {
            Group {
                if showsProvider { ProviderColumn(group: group) } else { Color.clear }
            }
            .frame(width: Metrics.providerColumn, alignment: .leading)
            Color.clear.frame(width: Metrics.providerGap, height: 1)
            AccountColumn(row: row)
                .frame(width: Metrics.accountColumn, alignment: .leading)
            Color.clear.frame(width: Metrics.accountGap, height: 1)
            HStack(spacing: Metrics.meterGap) {
                MeterCell(model: row.fiveHour, title: "5 hours")
                MeterCell(model: row.week, title: "Week")
                MeterCell(model: row.month, title: "Month")
            }
        }
        .frame(minHeight: Metrics.rowHeight)
    }
}

private struct ProviderColumn: View {
    let group: ExpandedGroup

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 6) {
                ProviderMark(name: group.mark, size: 13)
                Text(group.name)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))
                    .lineLimit(1)
            }
            // A blank line still takes its height, so a row without one stays level with its neighbours.
            Text(group.subtitle ?? " ")
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(group.subtitleWarns ? amber : .white.opacity(0.42))
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.leading, 19)
        }
    }
}

private struct AccountColumn: View {
    let row: ExpandedRow

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(row.label)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.78))
                .lineLimit(1)
                .truncationMode(.middle)
            Text(row.caption ?? " ")
                .font(.system(size: 9.5))
                .foregroundStyle(row.captionWarns ? amber.opacity(0.85) : .white.opacity(0.40))
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }
}

private struct MeterCell: View {
    let model: MeterCellModel
    /// Which window this column is, for VoiceOver.
    let title: String

    var body: some View {
        switch model.kind {
        case .blank:
            Color.clear.frame(width: Metrics.meter, height: 1)
        case .noLimit:
            VStack(alignment: .leading, spacing: 5) {
                Text(model.percentText)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.white.opacity(0.36))
                MeterTrack(fill: .white.opacity(0.05))
            }
            .frame(width: Metrics.meter, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(title), no limit")
        case .missing:
            VStack(alignment: .leading, spacing: 5) {
                Text(model.percentText)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.35))
                MeterTrack(fill: .white.opacity(0.08))
            }
            .frame(width: Metrics.meter, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(title), no reading")
        case .window:
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(model.percentText)
                        .font(.system(size: 13, weight: .semibold).monospacedDigit())
                        .foregroundStyle(model.warns ? amber : .white)
                        .contentTransition(.numericText(value: model.solid))
                    Spacer(minLength: 0)
                    Text(model.timeText)
                        .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(model.warns ? amber.opacity(0.85) : .white.opacity(0.45))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                MeterBar(solid: model.solid, projected: model.projected, warns: model.warns)
            }
            .frame(width: Metrics.meter, alignment: .leading)
            .opacity(model.dimmed ? 0.40 : 1)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(title), \(model.percentText), \(model.timeText)")
        }
    }
}

private struct MeterTrack: View {
    let fill: Color

    var body: some View {
        Capsule().fill(fill).frame(width: Metrics.meter, height: 3.5)
    }
}

/// The solid bar is usage now; the paler one behind it is where the window lands at reset at the
/// current pace. Both are rounded to the same whole percent as the number above them.
private struct MeterBar: View {
    let solid: Double
    let projected: Double
    let warns: Bool

    var body: some View {
        ZStack(alignment: .leading) {
            Capsule().fill(.white.opacity(0.12))
            if projected > solid {
                Capsule()
                    .fill(warns ? amber.opacity(0.34) : .white.opacity(0.26))
                    .frame(width: Metrics.meter * projected / 100)
            }
            Capsule()
                .fill(warns ? amber : .white.opacity(0.90))
                .frame(width: Metrics.meter * solid / 100)
        }
        .frame(width: Metrics.meter, height: 3.5)
    }
}
