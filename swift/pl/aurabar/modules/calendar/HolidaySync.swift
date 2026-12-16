import Foundation

/// Refreshes the statutory-holiday table from the community-maintained
/// holiday-cn dataset (NateScarlet/holiday-cn — updated within days of
/// each year's State Council announcement), so the calendar never goes
/// stale when the embedded table's year range runs out.
///
/// Strategy: fetch current + next year's JSON at most once per day,
/// cache the raw entries in UserDefaults, install them as an override
/// layer on top of the embedded table. Network failures are surfaced in
/// Settings while the cached and embedded tables remain as fallbacks.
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

    /// Bumped after a new table is installed; the popover rebuilds its
    /// grid so badges/rest coloring pick up the fresh data.
    @Published private(set) var revision = 0
    @Published private(set) var status: SyncStatus = .idle
    @Published private(set) var lastSyncAt: Date?
    /// Years present in the remote cache, not years covered by the
    /// embedded fallback table.
    @Published private(set) var remoteYears: [Int] = []

    private static let lastFetchKey = "AuraBar.calendar.holidaySyncAt"
    private static let cacheKey = "AuraBar.calendar.holidayCache"
    private static let minimumInterval: TimeInterval = 24 * 3600

    private let session: URLSession
    private let defaults: UserDefaults
    private let now: () -> Date
    /// Last installed remote payload, retained so a failed year can keep
    /// its previous cache when the other year refreshes successfully.
    private var remoteDays: [RemoteDay] = []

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
        lastSyncAt = defaults.object(forKey: Self.lastFetchKey) as? Date
        applyCache()
        if automaticallyRefresh {
            Task { await refreshIfStale() }
        }
    }

    static func dataURL(for year: Int) -> URL {
        URL(string: "https://cdn.jsdelivr.net/gh/NateScarlet/holiday-cn@master/\(year).json")!
    }

    // MARK: - Cache

    private func applyCache() {
        guard let data = defaults.data(forKey: Self.cacheKey),
              let days = try? JSONDecoder().decode([RemoteDay].self, from: data),
              !days.isEmpty else { return }
        Holidays.installRemote(Self.makeTable(days))
        remoteDays = days
        remoteYears = Set(days.compactMap { Self.year(of: $0) }).sorted()
        revision += 1
    }

    // MARK: - Fetch

    /// User-triggered refresh; unlike the launch refresh this ignores the
    /// 24-hour throttle. Concurrent automatic and manual refreshes share
    /// the same guard so they cannot overwrite each other's results.
    func refreshNow() async {
        await refresh(force: true)
    }

    private func refreshIfStale() async {
        await refresh(force: false)
    }

    private func refresh(force: Bool) async {
        if case .syncing = status {
            return
        }
        let last = defaults.object(forKey: Self.lastFetchKey) as? Date ?? .distantPast
        guard force || now().timeIntervalSince(last) >= Self.minimumInterval else { return }

        status = .syncing
        let year = CalendarModel.calendar.component(.year, from: now())
        var days: [RemoteDay] = []
        var fetchedYears: [Int] = []
        var failures: [String] = []
        for y in [year, year + 1] {
            do {
                let payload = try await fetchYear(y)
                days.append(contentsOf: payload.days)
                fetchedYears.append(y)
            } catch {
                failures.append("\(y) 年：\(error.localizedDescription)")
            }
        }
        guard !days.isEmpty else {
            status = .failure(failures.isEmpty ? "数据源没有返回节假日数据" : failures.joined(separator: "；"))
            return
        }

        // A partial result is still useful: refresh the years that
        // succeeded and retain cached entries only for requested years
        // that failed. Older, out-of-scope cache entries are discarded.
        let fetchedYearSet = Set(fetchedYears)
        let requestedYearSet: Set<Int> = [year, year + 1]
        let retainedDays = remoteDays.filter { day in
            guard let dayYear = Self.year(of: day) else { return false }
            return requestedYearSet.contains(dayYear) && !fetchedYearSet.contains(dayYear)
        }
        let mergedDays = days + retainedDays
        Holidays.installRemote(Self.makeTable(mergedDays))
        if let data = try? JSONEncoder().encode(mergedDays) {
            defaults.set(data, forKey: Self.cacheKey)
        }
        let syncedAt = now()
        defaults.set(syncedAt, forKey: Self.lastFetchKey)
        lastSyncAt = syncedAt
        remoteDays = mergedDays
        remoteYears = Set(mergedDays.compactMap { Self.year(of: $0) }).sorted()
        status = failures.isEmpty ? .success : .partialSuccess(failures.joined(separator: "；"))
        revision += 1
    }

    private func fetchYear(_ year: Int) async throws -> Payload {
        let (data, response) = try await session.data(from: Self.dataURL(for: year))
        if let http = response as? HTTPURLResponse, !(200 ... 299).contains(http.statusCode) {
            throw SyncError.httpStatus(http.statusCode)
        }
        let payload = try JSONDecoder().decode(Payload.self, from: data)
        guard !payload.days.isEmpty else { throw SyncError.emptyData }
        return payload
    }

    // MARK: - Decoding

    private static func makeTable(_ days: [RemoteDay]) -> [Int: Holidays.Entry] {
        var table: [Int: Holidays.Entry] = [:]
        for day in days {
            guard let key = parseDayKey(day.date) else { continue }
            table[key] = Holidays.Entry(name: day.name, kind: day.isOffDay ? .rest : .work)
        }
        return table
    }

    private static func year(of day: RemoteDay) -> Int? {
        parseDayKey(day.date).map { $0 / 10000 }
    }

    /// "2026-01-01" → 20260101 (timezone-free yyyymmdd day key).
    private static func parseDayKey(_ ymd: String) -> Int? {
        let parts = ymd.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return parts[0] * 10000 + parts[1] * 100 + parts[2]
    }

    private enum SyncError: LocalizedError {
        case httpStatus(Int)
        case emptyData

        var errorDescription: String? {
            switch self {
            case let .httpStatus(code): "HTTP 状态码 \(code)"
            case .emptyData: "返回空数据"
            }
        }
    }

    /// One entry in the holiday-cn dataset; also the UserDefaults cache
    /// payload (concatenated years).
    private struct RemoteDay: Codable {
        let name: String
        /// yyyy-MM-dd.
        let date: String
        /// true = day off (休), false = shifted workday (班).
        let isOffDay: Bool
    }

    /// holiday-cn per-year file format.
    private struct Payload: Decodable {
        let days: [RemoteDay]
    }
}
