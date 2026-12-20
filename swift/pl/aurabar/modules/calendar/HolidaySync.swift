import Foundation

/// Refreshes this year's and next year's mainland holiday schedules from
/// holiday-cn. Successful years are cached independently so a failed fetch
/// never removes an earlier schedule or marks the failed year as fresh.
@MainActor
final class HolidaySync: ObservableObject {
    enum SyncStatus: Equatable {
        case idle
        case syncing
        case success
        case partialSuccess(String)
        case failure(String)
    }

    static let sourceURL = URL(string: "https://github.com/NateScarlet/holiday-cn")!

    @Published private(set) var snapshot = Holidays.embedded
    @Published private(set) var status: SyncStatus = .idle
    @Published private(set) var lastSyncAt: Date?

    /// Years with cached entries; legacy entries may still await confirmation.
    var remoteYears: [Int] {
        cache.keys.sorted()
    }

    private static let cacheKey = "AuraBar.calendar.holidayCache"
    private static let legacyLastFetchKey = "AuraBar.calendar.holidaySyncAt"
    private static let minimumInterval: TimeInterval = 24 * 3600
    private static let retryInterval: TimeInterval = 15 * 60

    private let session: URLSession
    private let defaults: UserDefaults
    private let now: () -> Date
    private var cache: [Int: CachedYear] = [:]
    private var lastAttempts: [Int: Date] = [:]

    init(
        session: URLSession? = nil,
        defaults: UserDefaults = .standard,
        now: @escaping () -> Date = Date.init,
        automaticallyRefresh: Bool = true,
    ) {
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 10
            self.session = URLSession(configuration: config)
        }
        self.defaults = defaults
        self.now = now
        restoreCache()
        if automaticallyRefresh {
            Task { await refreshIfStale() }
        }
    }

    static func dataURL(for year: Int) -> URL {
        URL(string: "https://cdn.jsdelivr.net/gh/NateScarlet/holiday-cn@master/\(year).json")!
    }

    static func requestedYears(containing date: Date, calendar: Calendar) -> ClosedRange<Int> {
        let year = calendar.component(.year, from: date)
        return year ... year + 1
    }

    func hasData(for year: Int) -> Bool {
        Holidays.embeddedYears.contains(year) || cache[year]?.fetchedAt != nil
    }

    func refreshNow() async {
        await refresh(force: true)
    }

    func refreshIfStale() async {
        await refresh(force: false)
    }

    private func refresh(force: Bool) async {
        guard status != .syncing else { return }
        let startedAt = now()
        let years = Self.requestedYears(containing: startedAt, calendar: CalendarModel.calendar).filter { year in
            force || (
                !Self.isRecent(cache[year]?.fetchedAt, at: startedAt, within: Self.minimumInterval)
                    && !Self.isRecent(lastAttempts[year], at: startedAt, within: Self.retryInterval)
            )
        }
        guard !years.isEmpty else { return }

        status = .syncing
        var updated = cache
        var failures: [String] = []
        for year in years {
            lastAttempts[year] = now()
            do {
                let entries = try await fetchYear(year)
                updated[year] = CachedYear(entries: entries, fetchedAt: now())
            } catch {
                failures.append("\(year) 年：\(error.localizedDescription)")
            }
        }

        let error = failures.joined(separator: "；")
        guard failures.count < years.count else {
            status = .failure(error)
            return
        }
        install(updated)
        if let data = try? JSONEncoder().encode(updated) {
            defaults.set(data, forKey: Self.cacheKey)
        }
        lastSyncAt = updated.values.compactMap(\.fetchedAt).max()
        status = failures.isEmpty ? .success : .partialSuccess(error)
    }

    private static func isRecent(_ timestamp: Date?, at date: Date, within interval: TimeInterval) -> Bool {
        guard let timestamp else { return false }
        return (0 ..< interval).contains(date.timeIntervalSince(timestamp))
    }

    private func fetchYear(_ year: Int) async throws -> [Int: Holidays.Entry] {
        let (data, response) = try await session.data(from: Self.dataURL(for: year))
        if let http = response as? HTTPURLResponse, !(200 ... 299).contains(http.statusCode) {
            throw SyncError.httpStatus(http.statusCode)
        }
        let payload = try JSONDecoder().decode(Payload.self, from: data)
        guard payload.year == year else { throw SyncError.wrongYear(payload.year) }
        guard !payload.days.isEmpty else { throw SyncError.emptyData }

        var entries: [Int: Holidays.Entry] = [:]
        for day in payload.days {
            guard let key = day.key, entries[key] == nil else { throw SyncError.invalidDate(day.date) }
            entries[key] = day.entry
        }
        guard Self.isSchedule(entries, for: year) else { throw SyncError.incompleteYear }
        return entries
    }

    // MARK: - Cache

    private func restoreCache() {
        guard let data = defaults.data(forKey: Self.cacheKey) else { return }
        let decoder = JSONDecoder()
        if let stored = try? decoder.decode([Int: CachedYear].self, from: data) {
            let valid = stored.filter { year, dataset in
                let entries = dataset.entries
                guard entries.keys.allSatisfy(CalendarModel.isValidDayKey) else { return false }
                if dataset.fetchedAt == nil {
                    return !entries.isEmpty && entries.keys.allSatisfy { $0 / 10000 == year }
                }
                return Self.isSchedule(entries, for: year)
            }
            install(valid)
            lastSyncAt = valid.values.compactMap(\.fetchedAt).max()
        } else if let legacy = try? decoder.decode([RemoteDay].self, from: data) {
            // The old flat format did not record which requests succeeded.
            // Keep usable entries, but let the next refresh confirm each year.
            var byYear: [Int: [Int: Holidays.Entry]] = [:]
            for day in legacy {
                let entry = day.entry
                guard let key = day.key, !entry.name.isEmpty else { continue }
                byYear[key / 10000, default: [:]][key] = entry
            }
            install(byYear.mapValues { CachedYear(entries: $0, fetchedAt: nil) })
            if !cache.isEmpty {
                lastSyncAt = defaults.object(forKey: Self.legacyLastFetchKey) as? Date
            }
        }
    }

    private func install(_ years: [Int: CachedYear]) {
        cache = years
        var overrides: [Int: Holidays.Entry] = [:]
        // Prefer the entry from its own year's file over a neighboring year's copy.
        for (year, dataset) in years.sorted(by: { $0.key < $1.key }) {
            for (key, entry) in dataset.entries where key / 10000 == year || overrides[key] == nil {
                overrides[key] = entry
            }
        }
        let updated = Holidays.Snapshot(overrides: overrides)
        if snapshot != updated {
            snapshot = updated
        }
    }

    /// Allow entries for a break spanning New Year, but require a rest day in the requested year.
    private static func isSchedule(_ entries: [Int: Holidays.Entry], for year: Int) -> Bool {
        guard (1 ... 9999).contains(year) else { return false }
        return entries.contains { $0.key / 10000 == year && $0.value.kind == .rest }
            && entries.allSatisfy { abs($0.key / 10000 - year) <= 1 && !$0.value.name.isEmpty }
    }

    private struct CachedYear: Codable {
        let entries: [Int: Holidays.Entry]
        let fetchedAt: Date?
    }

    private struct Payload: Decodable {
        let year: Int
        let days: [RemoteDay]
    }

    private struct RemoteDay: Decodable {
        let name: String
        let date: String
        let isOffDay: Bool

        var key: Int? {
            let parts = date.split(separator: "-", omittingEmptySubsequences: false)
            guard parts.count == 3, parts[0].utf8.count == 4, parts[1].utf8.count == 2, parts[2].utf8.count == 2,
                  parts.allSatisfy({ $0.utf8.allSatisfy { (48 ... 57).contains($0) } }),
                  let year = Int(parts[0]), year > 0, let month = Int(parts[1]), let day = Int(parts[2])
            else { return nil }
            let key = year * 10000 + month * 100 + day
            return CalendarModel.isValidDayKey(key) ? key : nil
        }

        var entry: Holidays.Entry {
            Holidays.Entry(name: name.trimmingCharacters(in: .whitespacesAndNewlines), kind: isOffDay ? .rest : .work)
        }
    }

    private enum SyncError: LocalizedError {
        case httpStatus(Int)
        case wrongYear(Int)
        case emptyData
        case invalidDate(String)
        case incompleteYear

        var errorDescription: String? {
            switch self {
            case let .httpStatus(code): "HTTP 状态码 \(code)"
            case let .wrongYear(year): "返回了 \(year) 年的数据"
            case .emptyData: "返回空数据"
            case let .invalidDate(date): "日期无效或重复：\(date)"
            case .incompleteYear: "返回的数据不符合该年度假期安排"
            }
        }
    }
}
