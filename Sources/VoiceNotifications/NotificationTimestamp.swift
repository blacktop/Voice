import Foundation

/// When a notification was posted. A delivered banner cannot change, so it
/// carries the clock time; the Details window also shows the age as it grows.
public enum NotificationTimestamp {
    static func clock(
        _ date: Date, locale: Locale = .autoupdatingCurrent,
        timeZone: TimeZone = .autoupdatingCurrent
    ) -> String {
        date.formatted(
            Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, timeZone: timeZone))
    }

    /// The weekday, date and time with the age, such as "Wed, Dec 2 at 3:14 AM · 6 hours ago".
    public static func posted(
        _ date: Date, now: Date, locale: Locale = .autoupdatingCurrent,
        timeZone: TimeZone = .autoupdatingCurrent
    ) -> String {
        let absolute = date.formatted(
            Date.FormatStyle(locale: locale, timeZone: timeZone)
                .weekday(.abbreviated).month(.abbreviated).day().hour().minute())
        let age = RelativeDateTimeFormatter()
        age.locale = locale
        age.unitsStyle = .full
        age.dateTimeStyle = .named
        // The age changes once a minute, so its first minute reads "now", as does a
        // clock adjusted after posting: the past is never described as the future.
        let shown = now.timeIntervalSince(date) < 60 ? now : date
        return absolute + " · " + age.localizedString(for: shown, relativeTo: now)
    }
}
