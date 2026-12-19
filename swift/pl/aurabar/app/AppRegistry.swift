import Combine

/// Shared references to the app-level stores, registered by AppDelegate
/// at launch so the settings window can reach them from anywhere
/// (popover gear menus included).
@MainActor
final class AppRegistry: ObservableObject {
    static let shared = AppRegistry()
    static var clock: MenuBarClock?
    static var weather: WeatherStore?
    static var holidaySync: HolidaySync?

    /// Settings may already be open when background discovery finds a battery.
    @Published var hasBattery = false
}
