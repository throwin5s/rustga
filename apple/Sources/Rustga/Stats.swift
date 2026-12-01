import Foundation
import SwiftUI

/// Reading time, kept in hour buckets and, inside each hour, per series, so a
/// day, a week, a month, a year or everything can be drawn from the same
/// records as the per-manga totals.
///
/// Nothing here runs on a timer. The reader starts an interval when it opens or
/// comes back to the front, and ends it when it closes or the app leaves the
/// screen; a page turn only checkpoints the interval. A long session is
/// therefore counted from real dates instead of from a ticking clock, so it
/// costs nothing while a page is being read.
final class ReadingStats: ObservableObject {
    static let shared = ReadingStats()

    /// Seconds per "yyyy-MM-dd-HH" bucket, then per series key, in the
    /// device's own time zone. Published so an open stats screen follows a
    /// session still running.
    @Published private(set) var hours: [String: [String: Double]] = [:]

    /// The name of each series key, so the stats screen can label a row
    /// without looking the series up again.
    @Published private(set) var titles: [String: String] = [:]

    /// When the current interval began; nil while nothing is being read.
    private var since: Date?
    /// The series the running interval belongs to.
    private var current = ""
    private var savedAt: Date?

    private static let storageKey = "readingTimeByHour"
    /// A checkpoint while pages keep turning is worth one write this often.
    private static let checkpointInterval: TimeInterval = 20

    /// What the stored JSON holds. Sessions recorded before per-series
    /// tracking have no series inside a bucket and are read back as a flat
    /// total under an empty key.
    private struct Stored: Codable {
        var hours: [String: [String: Double]]
        var titles: [String: String]
    }

    init() {
        guard let data = UserDefaults.standard.data(forKey: Self.storageKey) else { return }
        if let stored = try? JSONDecoder().decode(Stored.self, from: data) {
            hours = stored.hours
            titles = stored.titles
        } else if let flat = try? JSONDecoder().decode([String: Double].self, from: data) {
            hours = flat.mapValues { ["": $0] }
        }
    }

    /// Begin, or resume, an interval: the reader for `manga` is on screen and
    /// the app is in front. Calling it twice changes nothing.
    func start(manga key: String, title: String? = nil) {
        current = key
        if let title, !title.isEmpty, titles[key] != title {
            titles[key] = title
            write(forced: true)
        }
        guard since == nil else { return }
        since = Date()
    }

    /// End the interval, keeping the part already read. The interval is closed,
    /// not merely moved: the time until the next `start` is not reading.
    func stop() {
        take(Date())
        since = nil
        write(forced: true)
    }

    /// Count what has been read so far and carry on from now. The reader calls
    /// this as pages turn, which is what keeps an app that is killed in the
    /// background from losing more than the time since the last page.
    func checkpoint() {
        take(Date())
        write()
    }

    /// Forget every session. A session already running keeps running.
    func clear() {
        hours = [:]
        titles = [:]
        since = since.map { _ in Date() }
        write(forced: true)
    }

    /// Everything ever read, across every series.
    var allTime: Double {
        hours.values.reduce(0) { $0 + $1.values.reduce(0, +) }
    }

    /// Everything ever read in one series, by its `SavedManga` id.
    func lifetime(of key: String) -> Double {
        hours.values.reduce(0) { $0 + ($1[key] ?? 0) }
    }

    /// The bars of one span, oldest first, across every series.
    func bars(for span: StatsSpan, now: Date = Date()) -> [StatsBar] {
        let calendar = Calendar.current
        let totals = hourTotals
        switch span {
        case .day:
            let day = calendar.startOfDay(for: now)
            let prefix = Self.dayKey(day) + "-"
            var hours = [Double](repeating: 0, count: 24)
            for (key, seconds) in totals where key.hasPrefix(prefix) {
                guard let hour = Int(key.dropFirst(prefix.count)), (0..<24).contains(hour) else {
                    continue
                }
                hours[hour] += seconds
            }
            return (0..<24).map { hour in
                StatsBar(
                    id: "\(hour)",
                    label: hour % 6 == 0 ? Self.clock(hour) : "",
                    caption: Self.clockLabel(hour),
                    seconds: hours[hour]
                )
            }
        case .week, .month:
            var days: [String: Double] = [:]
            for (key, seconds) in totals {
                days[String(key.prefix(10)), default: 0] += seconds
            }
            let count = span == .week ? 7 : 30
            let today = calendar.startOfDay(for: now)
            return (0..<count).reversed().map { offset in
                let day = calendar.date(byAdding: .day, value: -offset, to: today) ?? today
                let key = Self.dayKey(day)
                let number = calendar.component(.day, from: day)
                return StatsBar(
                    id: key,
                    label: span == .week
                        ? day.formatted(.dateTime.weekday(.narrow))
                        : (number % 5 == 0 ? "\(number)" : ""),
                    caption: day.formatted(.dateTime.weekday(.wide).day().month(.abbreviated)),
                    seconds: days[key] ?? 0
                )
            }
        case .year:
            var months: [String: Double] = [:]
            for (key, seconds) in totals {
                months[String(key.prefix(7)), default: 0] += seconds
            }
            let month = calendar.date(from: calendar.dateComponents([.year, .month], from: now)) ?? now
            return (0..<12).reversed().map { offset in
                let start = calendar.date(byAdding: .month, value: -offset, to: month) ?? month
                let key = Self.monthKey(start)
                return StatsBar(
                    id: key,
                    label: start.formatted(.dateTime.month(.narrow)),
                    caption: start.formatted(.dateTime.month(.wide).year()),
                    seconds: months[key] ?? 0
                )
            }
        case .all:
            var years: [String: Double] = [:]
            for (key, seconds) in totals {
                years[String(key.prefix(4)), default: 0] += seconds
            }
            let known = years.keys.compactMap(Int.init)
            guard let first = known.min() else { return [] }
            let last = max(known.max() ?? first, calendar.component(.year, from: now))
            return (first...last).map { year in
                StatsBar(id: "\(year)", label: "\(year)", caption: "\(year)",
                         seconds: years["\(year)"] ?? 0)
            }
        }
    }

    /// Time per series inside one span, most read first.
    func mangaTotals(for span: StatsSpan, now: Date = Date()) -> [MangaTime] {
        var totals: [String: Double] = [:]
        for (hour, books) in hours where covers(hour, span, now) {
            for (key, seconds) in books {
                totals[key, default: 0] += seconds
            }
        }
        return totals
            .filter { !$0.key.isEmpty && $0.value > 0 }
            .map {
                MangaTime(
                    id: $0.key,
                    title: titles[$0.key] ?? "Unknown series",
                    seconds: $0.value
                )
            }
            .sorted { $0.seconds > $1.seconds }
    }

    /// Whether one hour bucket falls inside the span.
    private func covers(_ key: String, _ span: StatsSpan, _ now: Date) -> Bool {
        guard span != .all else { return true }
        let calendar = Calendar.current
        switch span {
        case .day:
            return key.hasPrefix(Self.dayKey(now) + "-")
        case .week, .month:
            let count = span == .week ? 7 : 30
            let today = calendar.startOfDay(for: now)
            for offset in 0..<count {
                let day = calendar.date(byAdding: .day, value: -offset, to: today) ?? today
                if key.hasPrefix(Self.dayKey(day) + "-") { return true }
            }
            return false
        case .year:
            let month = calendar.date(from: calendar.dateComponents([.year, .month], from: now)) ?? now
            for offset in 0..<12 {
                let start = calendar.date(byAdding: .month, value: -offset, to: month) ?? month
                if key.hasPrefix(Self.monthKey(start) + "-") { return true }
            }
            return false
        case .all:
            return true
        }
    }

    /// Each hour bucket's seconds, with every series added up.
    private var hourTotals: [String: Double] {
        hours.mapValues { $0.values.reduce(0, +) }
    }

    /// How a duration reads in a heading: 42s, 12m, 3h 04m.
    static func duration(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        guard total > 0 else { return "0m" }
        if total < 60 { return "\(total)s" }
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        guard hours > 0 else { return "\(minutes)m" }
        return minutes == 0 ? "\(hours)h" : String(format: "%dh %02dm", hours, minutes)
    }

    /// Adds one interval to the buckets it crosses, so a session that runs past
    /// the hour is not credited to the hour it began in, and credits it to the
    /// series being read.
    private func take(_ now: Date) {
        guard let start = since else { return }
        since = now
        guard now > start else { return }
        let calendar = Calendar.current
        var cursor = start
        while cursor < now {
            let boundary = calendar.dateInterval(of: .hour, for: cursor)?.end ?? now
            let end = min(max(boundary, cursor.addingTimeInterval(1)), now)
            let key = Self.hourKey(cursor)
            var bucket = hours[key] ?? [:]
            bucket[current, default: 0] += end.timeIntervalSince(cursor)
            hours[key] = bucket
            cursor = end
        }
    }

    private func write(forced: Bool = false) {
        let now = Date()
        if !forced, let savedAt, now.timeIntervalSince(savedAt) < Self.checkpointInterval {
            return
        }
        savedAt = now
        guard let data = try? JSONEncoder().encode(Stored(hours: hours, titles: titles)) else {
            return
        }
        UserDefaults.standard.set(data, forKey: Self.storageKey)
    }

    private static func hourKey(_ date: Date) -> String {
        let parts = Calendar.current.dateComponents([.year, .month, .day, .hour], from: date)
        return String(
            format: "%04d-%02d-%02d-%02d",
            parts.year ?? 0, parts.month ?? 0, parts.day ?? 0, parts.hour ?? 0
        )
    }

    private static func dayKey(_ date: Date) -> String {
        String(hourKey(date).prefix(10))
    }

    private static func monthKey(_ date: Date) -> String {
        String(hourKey(date).prefix(7))
    }

    /// "3p" for 15:00, short enough for a bar label.
    private static func clock(_ hour: Int) -> String {
        "\(hour % 12 == 0 ? 12 : hour % 12)\(hour < 12 ? "a" : "p")"
    }

    private static func clockLabel(_ hour: Int) -> String {
        "\(hour % 12 == 0 ? 12 : hour % 12) \(hour < 12 ? "AM" : "PM")"
    }
}

/// One bar of the stats graph.
struct StatsBar: Identifiable {
    let id: String
    /// Under the bar; empty where the row has no room for one.
    let label: String
    /// The span this bar covers, spelled out.
    let caption: String
    let seconds: Double
}

/// One series' share of the reading time in a span.
struct MangaTime: Identifiable {
    let id: String
    let title: String
    let seconds: Double
}

enum StatsSpan: String, CaseIterable, Identifiable {
    case day = "Day"
    case week = "Week"
    case month = "Month"
    case year = "Year"
    case all = "All Time"

    var id: Self { self }

    var caption: String {
        switch self {
        case .day: return "today, hour by hour"
        case .week: return "the last seven days"
        case .month: return "the last thirty days"
        case .year: return "the last twelve months"
        case .all: return "every session so far"
        }
    }
}

/// Reading time as a bar per hour, day, month or year, with the span chosen
/// with a segmented switch above the graph and the same span broken down per
/// series beneath it.
struct StatsView: View {
    @ObservedObject private var stats = ReadingStats.shared
    @State private var span: StatsSpan = .week
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var bars: [StatsBar] {
        stats.bars(for: span)
    }

    private var total: Double {
        bars.reduce(0) { $0 + $1.seconds }
    }

    /// The tallest bar, which sets the scale; 1 keeps an empty graph flat.
    private var peak: Double {
        max(bars.map(\.seconds).max() ?? 0, 1)
    }

    private var best: StatsBar? {
        bars.max { $0.seconds < $1.seconds }
    }

    private var manga: [MangaTime] {
        stats.mangaTotals(for: span)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(ReadingStats.duration(total))
                        .font(.system(size: 40, weight: .semibold, design: .rounded))
                    Text(span.caption)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)

                Picker("Range", selection: $span) {
                    ForEach(StatsSpan.allCases) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                graph
                    .frame(height: 190)
                    .accessibilityHidden(true)

                labels

                if let best, best.seconds > 0 {
                    Text("Most read: \(best.caption) · \(ReadingStats.duration(best.seconds))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Reading time appears here as soon as a chapter is open.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                if !manga.isEmpty {
                    Divider()
                    perManga(manga)
                }

                Divider()

                HStack(spacing: 6) {
                    Text("All time")
                    Spacer()
                    Text(ReadingStats.duration(stats.allTime))
                        .font(.callout.weight(.semibold))
                }
                .font(.callout)
                .foregroundStyle(.secondary)
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.never)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: span)
    }

    private func perManga(_ rows: [MangaTime]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Per manga")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
                .accessibilityAddTraits(.isHeader)

            ForEach(rows.prefix(10)) { row in
                HStack(spacing: 12) {
                    Text(row.title)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Text(ReadingStats.duration(row.seconds))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .font(.callout)
            }
        }
    }

    private var graph: some View {
        HStack(alignment: .bottom, spacing: bars.count > 12 ? 3 : 8) {
            ForEach(bars) { bar in
                VStack(spacing: 0) {
                    Spacer(minLength: 0)
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(
                            bar.seconds > 0
                                ? Color.accentColor.gradient
                                : Color.secondary.opacity(0.18).gradient
                        )
                        .frame(height: height(of: bar))
                }
                .frame(maxWidth: .infinity)
                .accessibilityLabel("\(bar.caption), \(ReadingStats.duration(bar.seconds))")
            }
        }
    }

    private func height(of bar: StatsBar) -> CGFloat {
        let fraction = CGFloat(bar.seconds / peak)
        return max(bar.seconds > 0 ? 4 : 2, fraction * 186)
    }

    private var labels: some View {
        HStack(alignment: .top, spacing: bars.count > 12 ? 3 : 8) {
            ForEach(bars) { bar in
                Text(bar.label)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .frame(maxWidth: .infinity)
            }
        }
    }
}

extension View {
    /// Hides the iOS status bar, the row with the clock and the battery. On
    /// macOS there is no such row, so the modifier leaves the view alone.
    ///
    /// `statusBarHidden` rather than the newer `.toolbarVisibility(_:for:)`:
    /// that placement only exists from iOS 27, and this app also runs on 26.
    @ViewBuilder
    func hidesStatusBar(_ hidden: Bool) -> some View {
        #if os(iOS)
        statusBarHidden(hidden)
        #else
        self
        #endif
    }
}
