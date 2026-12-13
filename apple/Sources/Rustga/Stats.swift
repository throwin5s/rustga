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

    /// The cover of each series key, which is where a bar's colour comes from.
    @Published private(set) var covers: [String: String] = [:]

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
        var covers: [String: String]?
    }

    init() {
        guard let data = UserDefaults.standard.data(forKey: Self.storageKey) else { return }
        if let stored = try? JSONDecoder().decode(Stored.self, from: data) {
            hours = stored.hours
            titles = stored.titles
            covers = stored.covers ?? [:]
        } else if let flat = try? JSONDecoder().decode([String: Double].self, from: data) {
            hours = flat.mapValues { ["": $0] }
        }
    }

    /// Begin, or resume, an interval: the reader for `manga` is on screen and
    /// the app is in front. Calling it twice changes nothing.
    func start(manga key: String, title: String? = nil, cover: String? = nil) {
        current = key
        var named = false
        if let title, !title.isEmpty, titles[key] != title {
            titles[key] = title
            named = true
        }
        if let cover, !cover.isEmpty, covers[key] != cover {
            covers[key] = cover
            named = true
        }
        if named { write(forced: true) }
        guard since == nil else { return }
        since = Date()
    }

    /// The cover a series was read by, so its bars can take its colour.
    func cover(of key: String) -> String? {
        covers[key]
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
        covers = [:]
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

    /// The bars of one span, oldest first, each split into the series read.
    func bars(for span: StatsSpan, now: Date = Date()) -> [StatsBar] {
        let calendar = Calendar.current
        switch span {
        case .day:
            let buckets = seriesBuckets(.day, now: now)
            return (0..<24).map { hour in
                StatsBar(
                    id: "\(hour)",
                    label: hour % 6 == 0 ? Self.clock(hour) : "",
                    caption: Self.clockLabel(hour),
                    slices: Self.slices(buckets[Self.hourKey(hour)])
                )
            }
        case .week, .month:
            let buckets = seriesBuckets(span, now: now)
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
                    slices: Self.slices(buckets[key])
                )
            }
        case .year:
            let buckets = seriesBuckets(.year, now: now)
            let month = calendar.date(from: calendar.dateComponents([.year, .month], from: now)) ?? now
            return (0..<12).reversed().map { offset in
                let start = calendar.date(byAdding: .month, value: -offset, to: month) ?? month
                let key = Self.monthKey(start)
                return StatsBar(
                    id: key,
                    label: start.formatted(.dateTime.month(.narrow)),
                    caption: start.formatted(.dateTime.month(.wide).year()),
                    slices: Self.slices(buckets[key])
                )
            }
        case .all:
            // A single year of reading would be one solid block, so all time
            // opens on the months of that year instead.
            let years = seriesBuckets(.all, now: now)
            let known = years.keys.compactMap(Int.init).sorted()
            guard let first = known.first else { return [] }
            if known.count <= 1 {
                let months = monthBuckets(of: first)
                return (0..<12).map { index in
                    let start = calendar.date(from: DateComponents(year: first, month: index + 1)) ?? now
                    let key = Self.monthKey(start)
                    return StatsBar(
                        id: key,
                        label: start.formatted(.dateTime.month(.narrow)),
                        caption: start.formatted(.dateTime.month(.wide).year()),
                        slices: Self.slices(months[key])
                    )
                }
            }
            let last = max(known.last ?? first, calendar.component(.year, from: now))
            return (first...last).map { year in
                let key = "\(year)"
                return StatsBar(id: key, label: key, caption: key, slices: Self.slices(years[key]))
            }
        }
    }

    /// Seconds per series, keyed by the bar each reading hour falls in.
    private func seriesBuckets(_ span: StatsSpan, now: Date) -> [String: [String: Double]] {
        var buckets: [String: [String: Double]] = [:]
        for (hour, books) in hours where covers(hour, span, now) {
            let id = Self.barID(of: hour, span: span)
            var bucket = buckets[id] ?? [:]
            for (key, seconds) in books {
                bucket[key, default: 0] += seconds
            }
            buckets[id] = bucket
        }
        return buckets
    }

    /// Seconds per series in each month of one year, for an all-time span that
    /// has only that year to show.
    private func monthBuckets(of year: Int) -> [String: [String: Double]] {
        let prefix = String(format: "%04d-", year)
        var buckets: [String: [String: Double]] = [:]
        for (hour, books) in hours where hour.hasPrefix(prefix) {
            let key = String(hour.prefix(7))
            var bucket = buckets[key] ?? [:]
            for (series, seconds) in books {
                bucket[series, default: 0] += seconds
            }
            buckets[key] = bucket
        }
        return buckets
    }

    /// The bar one reading hour belongs to.
    private static func barID(of hour: String, span: StatsSpan) -> String {
        switch span {
        case .day: return String(hour.suffix(2))
        case .week, .month: return String(hour.prefix(10))
        case .year: return String(hour.prefix(7))
        case .all: return String(hour.prefix(4))
        }
    }

    private static func hourKey(_ hour: Int) -> String {
        String(format: "%02d", hour)
    }

    /// One bar's series, most read first; an untracked total is left out.
    private static func slices(_ bucket: [String: Double]?) -> [BarSlice] {
        guard let bucket else { return [] }
        return bucket
            .filter { !$0.key.isEmpty && $0.value > 0 }
            .map { BarSlice(key: $0.key, seconds: $0.value) }
            .sorted { $0.seconds > $1.seconds }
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
        let stored = Stored(hours: hours, titles: titles, covers: covers)
        guard let data = try? JSONEncoder().encode(stored) else {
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

/// The colour a series is read as in the stats graph, taken from its cover so a
/// bar names the series as well as measuring it.
@MainActor
final class CoverPalette {
    static let shared = CoverPalette()

    private var colors: [String: Color] = [:]
    private var pending: [String: Task<Color?, Never>] = [:]

    /// The colour of one cover, or nil while it cannot be read.
    func color(for url: String?) async -> Color? {
        guard let url, let link = URL(string: url) else { return nil }
        if let cached = colors[url] { return cached }
        if let pending = pending[url] { return await pending.value }
        let task = Task { () -> Color? in
            guard let image = try? await CoverCache.shared.image(for: link) else { return nil }
            return await Task.detached(priority: .utility) { Self.average(of: image) }.value
        }
        pending[url] = task
        let color = await task.value
        pending[url] = nil
        if let color { colors[url] = color }
        return color
    }

    func clear() {
        for task in pending.values { task.cancel() }
        pending.removeAll()
        colors.removeAll()
    }

    /// The mean of a cover's pixels, lifted a little so a dark cover still
    /// stands out from the graph behind it.
    nonisolated private static func average(of image: CGImage) -> Color? {
        let side = 8
        let bytes = side * side * 4
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: 4)
        defer { buffer.deallocate() }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: buffer,
                  width: side,
                  height: side,
                  bitsPerComponent: 8,
                  bytesPerRow: side * 4,
                  space: space,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))

        let pixels = buffer.assumingMemoryBound(to: UInt8.self)
        var red = 0.0
        var green = 0.0
        var blue = 0.0
        var counted = 0.0
        for index in stride(from: 0, to: bytes, by: 4) {
            let alpha = Double(pixels[index + 3]) / 255
            guard alpha > 0.2 else { continue }
            red += Double(pixels[index]) / 255
            green += Double(pixels[index + 1]) / 255
            blue += Double(pixels[index + 2]) / 255
            counted += 1
        }
        guard counted > 0 else { return nil }
        return Color(
            red: min(red / counted + 0.1, 1),
            green: min(green / counted + 0.1, 1),
            blue: min(blue / counted + 0.1, 1)
        )
    }
}

/// One bar of the stats graph, split into the series read in it.
struct StatsBar: Identifiable {
    let id: String
    /// Under the bar; empty where the row has no room for one.
    let label: String
    /// The span this bar covers, spelled out.
    let caption: String
    /// The series read in this bar, most read first; empty when nothing was.
    let slices: [BarSlice]

    var seconds: Double {
        slices.reduce(0) { $0 + $1.seconds }
    }
}

/// One series' part of a bar, so a bar names what was read as well as how much.
struct BarSlice: Identifiable {
    /// The series key, whose cover colours the slice.
    let key: String
    let seconds: Double

    var id: String { key }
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
/// series beneath it. Every bar is split into the series it was read in, drawn in
/// the colour of that series' cover.
struct StatsView: View {
    /// Opens one series from a row, by its `SavedManga` id.
    var onOpen: (String) -> Void = { _ in }

    @ObservedObject private var stats = ReadingStats.shared
    @State private var span: StatsSpan = .week
    /// The cover colour of each series in the graph, by series key.
    @State private var palette: [String: Color] = [:]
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

    /// The series the graph shows, so only their covers are read for colours.
    private var graphKeys: [String] {
        Array(Set(bars.flatMap { $0.slices.map(\.key) })).sorted()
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
            .padding([.horizontal, .bottom], Layout.edge)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.never)
        .tabContentInsets()
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: span)
        .task(id: graphKeys) { await loadPalette() }
    }

    /// Reads the cover colours of the series in the graph, so a bar is drawn in
    /// the colour of what it measured.
    private func loadPalette() async {
        for key in graphKeys where palette[key] == nil {
            guard let cover = stats.cover(of: key) else { continue }
            guard let color = await CoverPalette.shared.color(for: cover) else { continue }
            palette[key] = color
        }
    }

    private func perManga(_ rows: [MangaTime]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Per manga")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
                .accessibilityAddTraits(.isHeader)

            ForEach(rows) { row in
                Button { onOpen(row.id) } label: {
                    HStack(spacing: 12) {
                        swatch(color(of: row.id))
                        Text(row.title)
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        Text(ReadingStats.duration(row.seconds))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .font(.callout)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Opens the series")
            }
        }
    }

    /// A dot in a series' own colour, which ties a row to its bars.
    private func swatch(_ color: Color) -> some View {
        Circle()
            .fill(color.gradient)
            .frame(width: 9, height: 9)
            .accessibilityHidden(true)
    }

    private var graph: some View {
        HStack(alignment: .bottom, spacing: bars.count > 12 ? 3 : 8) {
            ForEach(bars) { bar in
                stacked(bar)
                    .frame(maxWidth: .infinity)
                    .accessibilityLabel("\(bar.caption), \(ReadingStats.duration(bar.seconds))")
            }
        }
    }

    /// One bar, drawn from its bottom up in the series that were read. Every
    /// slice is rounded on its own, so the bars look split rather than striped.
    private func stacked(_ bar: StatsBar) -> some View {
        VStack(spacing: 1) {
            Spacer(minLength: 0)
            if bar.slices.isEmpty {
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(.secondary.opacity(0.18))
                    .frame(height: 2)
            } else {
                ForEach(bar.slices) { slice in
                    RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                        .fill(color(of: slice.key).gradient)
                        .frame(height: height(of: slice))
                }
            }
        }
    }

    private func height(of slice: BarSlice) -> CGFloat {
        let fraction = CGFloat(slice.seconds / peak)
        return max(4, fraction * 186)
    }

    private func color(of key: String) -> Color {
        palette[key] ?? Self.fallbackColor(for: key)
    }

    /// A stable colour for a series whose cover has not been read yet, so two
    /// series never share a colour by accident.
    private static func fallbackColor(for key: String) -> Color {
        var hash: UInt64 = 5381
        for byte in key.utf8 { hash = hash &* 33 &+ UInt64(byte) }
        return Color(hue: Double(hash % 360) / 360, saturation: 0.5, brightness: 0.72)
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
