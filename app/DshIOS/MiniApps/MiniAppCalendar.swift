import CoreFoundation
import EventKit
import Foundation

enum MiniAppCalendar {
    static let maxRange: TimeInterval = 31 * 86_400

    static func date(_ value: Any?) -> Date? {
        guard let value = value as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
              (-62_135_596_800...253_402_300_799).contains(value.doubleValue) else { return nil }
        return Date(timeIntervalSince1970: value.doubleValue)
    }

    struct Draft: Equatable {
        let title: String
        let start: Date
        let end: Date?
        let allDay: Bool
        let location: String?
        let notes: String?

        init?(_ fields: [String: Any]) {
            guard Set(fields.keys).isSubset(of: ["method", "title", "start", "end", "allDay", "location", "notes"]),
                  let title = fields["title"] as? String, title.utf16.count <= 512,
                  !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let start = MiniAppCalendar.date(fields["start"]) else { return nil }
            let end = MiniAppCalendar.date(fields["end"])
            guard fields["end"] == nil || end.map({ $0 > start }) == true else { return nil }
            let allDay = fields["allDay"] as? NSNumber
            guard fields["allDay"] == nil || allDay.map({ CFGetTypeID($0) == CFBooleanGetTypeID() }) == true else { return nil }
            let location = fields["location"] as? String
            let notes = fields["notes"] as? String
            guard fields["location"] == nil || location.map({ $0.utf16.count <= 512 }) == true,
                  fields["notes"] == nil || notes.map({ $0.utf16.count <= 4000 }) == true else { return nil }
            self.title = title
            self.start = start
            self.end = end
            self.allDay = allDay?.boolValue ?? false
            self.location = location
            self.notes = notes
        }

        @MainActor
        func event(in store: EKEventStore) -> EKEvent {
            let event = EKEvent(eventStore: store)
            event.title = title
            event.isAllDay = allDay
            event.startDate = start
            event.endDate = end ?? (allDay ? Calendar.current.date(byAdding: .day, value: 1, to: start) : nil)
                ?? start.addingTimeInterval(3600)
            event.location = location
            event.notes = notes
            return event
        }
    }

    struct Entry: Sendable {
        let id: String
        let title: String
        let start: String
        let end: String
        let allDay: Bool
        let calendar: String
        let location: String?
        let notes: String?

        var wire: [String: Any] {
            var result: [String: Any] = ["id": id, "title": title, "start": start, "end": end,
                                        "allDay": allDay, "calendar": calendar]
            result["location"] = location
            result["notes"] = notes
            return result
        }
    }

    /// EventKit reads synchronously. Use a fresh store on one worker so an open
    /// editor never shares mutable EventKit objects with a query.
    actor Reader {
        static let shared = Reader()

        func events(from: Date, to: Date) -> [Entry]? {
            guard !Task.isCancelled, EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return nil }
            let store = EKEventStore()
            let predicate = store.predicateForEvents(withStart: from, end: to, calendars: nil)
            let formatter = ISO8601DateFormatter()
            formatter.timeZone = .current
            func bounded(_ value: String, to limit: Int) -> String {
                if value.utf16.count <= limit { return value }
                return String(decoding: value.utf16.prefix(limit), as: UTF16.self)
            }
            return store.events(matching: predicate).sorted { $0.compareStartDate(with: $1) == .orderedAscending }.prefix(200).compactMap { event in
                guard let id = event.eventIdentifier, let start = event.startDate, let end = event.endDate else { return nil }
                return Entry(id: id, title: bounded(event.title ?? "", to: 512),
                             start: formatter.string(from: start), end: formatter.string(from: end), allDay: event.isAllDay,
                             calendar: bounded(event.calendar?.title ?? "", to: 512),
                             location: event.location.map { bounded($0, to: 512) }, notes: event.notes.map { bounded($0, to: 500) })
            }
        }
    }
}
