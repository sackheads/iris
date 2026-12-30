import Foundation
import Observation

/// The local day, for a view that labels a figure "today" (#1934): a view that reads `start` repaints when the day turns,
/// not only when its own data next changes. The loop chip computed its spend with `Date()` inside `body`, so after
/// midnight it kept yesterday's figure until the next tick or a relaunch.
@MainActor @Observable
final class LocalDay {
    static let shared = LocalDay()

    /// Local midnight of the current day, by `calendar` (`Calendar.startOfDay`).
    private(set) var start: Date
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    init(now: Date = Date(), calendar: Calendar = .current, observing: Bool = true) {
        start = calendar.startOfDay(for: now)
        guard observing else { return }
        // Posted at local midnight, on a wake that crossed it, and when the clock or the time zone changes.
        for name in [Notification.Name.NSCalendarDayChanged, .NSSystemClockDidChange, .NSSystemTimeZoneDidChange] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            })
        }
    }

    /// Re-reads the day; a test passes its own clock and calendar. Writes only when the day changed, so a refresh within
    /// the same day repaints nothing.
    func refresh(now: Date = Date(), calendar: Calendar = .current) {
        let day = calendar.startOfDay(for: now)
        if day != start { start = day }
    }
}
