import CoreGraphics
import EventKit
import Foundation
import os

/// Value snapshot of an EventKit occurrence. No EventKit objects leave the query queue.
struct CalendarEvent: Identifiable, Sendable {
    struct ID: Hashable, Sendable {
        let identifier: String
        let start: Date
    }

    enum Timing: Equatable {
        case allDay
        case range(Date, Date)
        case starts(Date)
        case ends(Date)
        case continues
    }

    let identifier: String
    let title: String
    let calendarTitle: String?
    let location: String?
    let url: URL?
    let color: CGColor?
    let start: Date
    let end: Date
    let isAllDay: Bool

    init(
        identifier: String,
        title: String,
        calendarTitle: String?,
        location: String? = nil,
        url: URL? = nil,
        color: CGColor?,
        start: Date,
        end: Date,
        isAllDay: Bool,
    ) {
        self.identifier = identifier
        self.title = title
        self.calendarTitle = calendarTitle
        self.location = location
        self.url = url
        self.color = color
        self.start = start
        self.end = end
        self.isAllDay = isAllDay
    }

    /// Detects an online meeting link from `url` or a URL embedded in `location`.
    var meetingLink: (label: String, url: URL)? {
        let candidates: [URL] = [
            url,
            location.flatMap { Self.extractURL(from: $0) },
        ].compactMap(\.self)
        for candidate in candidates {
            guard let host = candidate.host?.lowercased() else { continue }
            if host.contains("zoom.us") || host.contains("zoomgov.com") {
                return ("Zoom", candidate)
            }
            if host.contains("feishu.cn") || host.contains("larksuite.com") {
                return ("飞书", candidate)
            }
            if host.contains("meet.google.com") {
                return ("Meet", candidate)
            }
            if host.contains("teams.microsoft.com") || host.contains("teams.live.com") {
                return ("Teams", candidate)
            }
            if host.contains("meeting.tencent.com") || host.contains("voovmeeting.com") {
                return ("腾讯", candidate)
            }
            if host.contains("webex.com") {
                return ("Webex", candidate)
            }
        }
        if let first = candidates.first, let scheme = first.scheme?.lowercased(), ["http", "https"].contains(scheme) {
            return ("入会", first)
        }
        return nil
    }

    private static func extractURL(from text: String) -> URL? {
        guard text.contains("http://") || text.contains("https://"),
              let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        else { return nil }
        let range = NSRange(text.startIndex ..< text.endIndex, in: text)
        return detector.firstMatch(in: text, options: [], range: range)?.url
    }

    var id: ID {
        ID(identifier: identifier, start: start)
    }

    func timing(on date: Date, calendar: Calendar = CalendarModel.calendar) -> Timing {
        if isAllDay {
            return .allDay
        }
        guard let day = calendar.dateInterval(of: .day, for: date) else { return .range(start, end) }
        if start >= day.start {
            return end <= day.end ? .range(start, end) : .starts(start)
        }
        return end <= day.end ? .ends(end) : .continues
    }
}

/// Presentation order for a single day, derived without re-querying EventKit.
enum CalendarAgenda {
    enum State: Equatable {
        case scheduled
        case inProgress
        case next
        case ended
    }

    struct Row: Identifiable {
        let event: CalendarEvent
        let state: State

        init(event: CalendarEvent, state: State = .scheduled) {
            self.event = event
            self.state = state
        }

        var id: CalendarEvent.ID {
            event.id
        }

        var hasEnded: Bool {
            state == .ended
        }
    }

    /// The day bucket is already ordered by EventStore (all-day first, then by start).
    static func rows(
        for events: [CalendarEvent],
        on day: Date,
        relativeTo now: Date? = nil,
        calendar: Calendar = CalendarModel.calendar,
    ) -> [Row] {
        guard let now, calendar.isDate(day, inSameDayAs: now) else {
            return events.map { Row(event: $0) }
        }

        var inProgress: [Row] = []
        var upcoming: [Row] = []
        var allDay: [Row] = []
        var ended: [Row] = []
        for event in events {
            if event.isAllDay {
                allDay.append(Row(event: event))
            } else if event.end <= now {
                ended.append(Row(event: event, state: .ended))
            } else if event.start <= now {
                inProgress.append(Row(event: event, state: .inProgress))
            } else {
                upcoming.append(Row(event: event, state: upcoming.isEmpty ? .next : .scheduled))
            }
        }

        // Reserve one of the first two rows for the next appointment, even when several overlap now.
        if let next = upcoming.first {
            inProgress.insert(next, at: min(inProgress.count, 1))
        }
        return inProgress + upcoming.dropFirst() + allDay + ended
    }

    static func preview(_ rows: [Row]) -> ArraySlice<Row> {
        rows.prefix(3).prefix(while: { !$0.hasEnded })
    }
}

/// EventKit access is serialized on a background queue. One query for the
/// visible date range supplies both grid markers and the selected day's agenda.
final class EventStore: ObservableObject, @unchecked Sendable {
    enum Status: Equatable {
        case notDetermined
        case denied
        case fullAccess
    }

    @MainActor @Published private(set) var status: Status
    @MainActor @Published private(set) var revision = 0
    @MainActor @Published private(set) var isRequestingAccess = false
    @MainActor @Published private(set) var isPopoverOpen = false

    private let store = EKEventStore()
    private let queue = DispatchQueue(label: "aurabar.eventstore", qos: .userInitiated)
    private var observer: NSObjectProtocol?
    @MainActor private var bumpPending = false

    @MainActor init() {
        status = Self.currentStatus()
        observer = NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: store, queue: nil) { [weak self] _ in
            self?.noteExternalChange()
        }
    }

    deinit {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    @MainActor
    func popoverVisibilityChanged(_ open: Bool) {
        guard isPopoverOpen != open else { return }
        if open {
            refreshAuthorization()
        }
        isPopoverOpen = open
    }

    private static func currentStatus() -> Status {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .notDetermined: .notDetermined
        case .fullAccess: .fullAccess
        default: .denied
        }
    }

    @MainActor
    private func refreshAuthorization() {
        let current = Self.currentStatus()
        if current != status {
            status = current
        }
    }

    private func noteExternalChange() {
        Task { @MainActor [weak self] in
            guard let self, !bumpPending else { return }
            bumpPending = true
            try? await Task.sleep(for: .milliseconds(700))
            bumpPending = false
            refreshAuthorization()
            revision += 1
        }
    }

    @MainActor
    func requestAccess() {
        guard status == .notDetermined, !isRequestingAccess else { return }
        isRequestingAccess = true
        queue.async { [self] in
            store.requestFullAccessToEvents { [weak self] _, _ in
                Task { @MainActor in
                    self?.refreshAuthorization()
                    self?.isRequestingAccess = false
                }
            }
        }
    }

    @MainActor
    func agenda(in interval: DateInterval, calendar: Calendar) async -> [Date: [CalendarEvent]] {
        guard status == .fullAccess, !Task.isCancelled else { return [:] }

        // A cancelled month must not keep queuing work ahead of the visible one.
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                queue.async { [self] in
                    guard !cancelled.withLock({ $0 }) else {
                        continuation.resume(returning: [:])
                        return
                    }
                    let predicate = store.predicateForEvents(withStart: interval.start, end: interval.end, calendars: nil)
                    let events = store.events(matching: predicate).compactMap { event -> CalendarEvent? in
                        guard let start = event.startDate, let end = event.endDate else { return nil }
                        return CalendarEvent(
                            identifier: event.eventIdentifier ?? event.calendarItemIdentifier,
                            title: event.title ?? "",
                            calendarTitle: event.calendar?.title,
                            location: event.location,
                            url: event.url,
                            color: event.calendar?.cgColor,
                            start: start,
                            end: end,
                            isAllDay: event.isAllDay,
                        )
                    }
                    continuation.resume(returning: Self.grouped(events, in: interval, calendar: calendar))
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }

    static func grouped(_ events: [CalendarEvent], in interval: DateInterval, calendar: Calendar = CalendarModel.calendar) -> [Date: [CalendarEvent]] {
        let ordered = events.sorted {
            if $0.isAllDay != $1.isAllDay {
                return $0.isAllDay
            }
            if $0.start != $1.start {
                return $0.start < $1.start
            }
            return $0.identifier < $1.identifier
        }
        var agenda: [Date: [CalendarEvent]] = [:]
        for event in ordered {
            for day in daysSpanned(from: event.start, to: event.end, within: interval, calendar: calendar) {
                agenda[day, default: []].append(event)
            }
        }
        return agenda
    }

    /// Non-empty event ranges are half-open: midnight as an end belongs
    /// only to the previous day. A zero-duration event belongs to its start day.
    static func daysSpanned(
        from startDate: Date,
        to endDate: Date,
        within interval: DateInterval? = nil,
        calendar: Calendar = CalendarModel.calendar,
    ) -> Set<Date> {
        if endDate == startDate {
            if let interval, startDate < interval.start || startDate >= interval.end {
                return []
            }
            return [calendar.startOfDay(for: startDate)]
        }
        let start = interval.map { max(startDate, $0.start) } ?? startDate
        let end = interval.map { min(endDate, $0.end) } ?? endDate
        guard start < end else { return [] }
        var days = Set<Date>()
        var day = calendar.startOfDay(for: start)
        while day < end {
            days.insert(day)
            guard let next = calendar.dateInterval(of: .day, for: day)?.end else { break }
            day = next
        }
        return days
    }
}
