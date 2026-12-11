import Charts
import FetchlyCore
import SwiftUI

/// How much was downloaded today, this week and this month, at what speed,
/// and day by day for the last two weeks.
struct StatisticsView: View {
    @State private var days: [DailyStat] = []

    private static let chartDays = 14

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(spacing: 12) {
                    tile(t("stats.today"), total(since: 0))
                    tile(t("stats.week"), total(since: 6))
                    tile(t("stats.month"), total(since: 29))
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text(t("stats.byDay")).font(.headline)
                    Chart(chartRows, id: \.day) { row in
                        BarMark(x: .value("day", row.date, unit: .day), y: .value("bytes", Double(row.bytes)))
                            .foregroundStyle(Color.accentColor)
                    }
                    .chartXAxis {
                        AxisMarks(values: .stride(by: .day, count: 2)) { _ in
                            AxisGridLine()
                            AxisValueLabel(format: .dateTime.day().month(.defaultDigits))
                        }
                    }
                    .chartYScale(domain: 0...(yTicks.last ?? 1))
                    .chartYAxis {
                        AxisMarks(position: .leading, values: yTicks) { value in
                            AxisGridLine()
                            AxisValueLabel {
                                if let bytes = value.as(Double.self) { Text(DownloadProgress.formatBytes(bytes)) }
                            }
                        }
                    }
                    .frame(height: 220)
                    .accessibilityLabel(t("stats.byDay"))
                }
                .padding(14)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                Text(t("stats.hint")).font(.caption).foregroundStyle(.secondary)
            }
            .padding(20)
        }
        .task {
            // Today's figures grow while something downloads.
            while !Task.isCancelled {
                load()
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }

    private var yTicks: [Double] {
        binaryAxisTicks(upTo: Double(chartRows.map(\.bytes).max() ?? 0), count: 4)
    }

    private func load() {
        let from = Calendar.current.date(byAdding: .day, value: -29, to: Date()) ?? Date()
        days = (try? AppServices.downloadRepo.dailyStats(from: DailyStat.key(for: from))) ?? []
    }

    /// The days from `daysBack` days ago through today, added up.
    private func total(since daysBack: Int) -> DailyStat {
        let from = DailyStat.key(for: Calendar.current.date(byAdding: .day, value: -daysBack, to: Date()) ?? Date())
        let chosen = days.filter { $0.day >= from }
        return DailyStat(day: from, bytes: chosen.map(\.bytes).reduce(0, +), seconds: chosen.map(\.seconds).reduce(0, +))
    }

    /// One bar per day of the last two weeks, empty days included.
    private var chartRows: [(day: String, date: Date, bytes: Int64)] {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let byDay = Dictionary(days.map { ($0.day, $0.bytes) }, uniquingKeysWith: +)
        return (0..<Self.chartDays).reversed().compactMap { back in
            guard let date = calendar.date(byAdding: .day, value: -back, to: today) else { return nil }
            let key = DailyStat.key(for: date)
            return (key, date, byDay[key] ?? 0)
        }
    }

    private func tile(_ title: String, _ stat: DailyStat) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(DownloadProgress.formatBytes(Double(stat.bytes))).font(.title2.bold().monospacedDigit())
            Text(stat.averageSpeed.map { t("stats.average", ["speed": DownloadProgress.formatBytes($0) + "/s"]) } ?? t("stats.nothing"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .combine)
    }
}
