// Meetings: reminders and a Today tab from the calendars synced into Calendar.app.
//
// A service extension (docs/design/service-extensions.md). It runs while it's
// enabled, speaks the line protocol on stdin and stdout, and reads the calendar
// through EventKit on this Mac. Nothing is sent anywhere. It posts feed events:
// a heads-up before a meeting, a notice when one is added, moved or cancelled,
// and a morning summary. Each has a stable `key`, so a later post replaces it
// and `retract` removes it once it stops being true (joined, moved, over).
//
// Built by ./run with `swiftc -O` on first start, so what a reviewer reads is
// what runs. stdout carries protocol lines and nothing else; anything for a
// human goes to stderr, which the host discards.

import AppKit
import EventKit
import Foundation

// MARK: - Meetings

// One meeting occurrence. `id` is the calendar item plus the original start
// for a recurring event. Notes are read for the tab's snippet and never saved.
struct Meeting: Codable, Equatable {
    var id: String
    var itemId: String
    var title: String
    var start: Date
    var end: Date
    var location: String
    var organizer: String
    var joinUrl: String
    var calendar: String
    // nil for a snapshot saved before the field existed.
    var created: Date? = nil
    var notes: String? = nil

    private enum CodingKeys: String, CodingKey {
        case id, itemId, title, start, end, location, organizer, joinUrl, calendar, created
    }

    // What opening it goes to: the join link, else the event in Calendar.app
    // (which just opens Calendar if the id is unknown).
    var link: String { joinUrl.isEmpty ? calendarUrl : joinUrl }

    var calendarUrl: String {
        let escaped = itemId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? itemId
        return "ical://ekevent/\(escaped)?method=show"
    }

    // Notes as one plain line, for a row that has no room for the invite's HTML.
    // The description as plain text with its line breaks kept, for a tooltip.
    func notesText(limit: Int) -> String {
        guard let notes, limit > 1 else { return "" }
        let text = MeetingText.plain(notes)
        return text.count > limit ? String(text.prefix(limit - 1)) + "\u{2026}" : text
    }

    func notesSnippet(limit: Int = 160) -> String {
        guard let notes else { return "" }
        let flat = MeetingText.plain(notes).replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        return flat.count > limit ? String(flat.prefix(limit - 1)) + "\u{2026}" : flat
    }
}

enum Severity: String {
    case info, action, alert
}

// What the extension says about a meeting. `key` names the feed event, so a
// later notice with it replaces this one; `expires` is when it stops being
// worth showing and is retracted.
struct MeetingNotice: Equatable {
    let kind: String
    let severity: Severity
    let title: String
    let body: String
    // A web link the event opens, or empty.
    let url: String
    let key: String
    var expires: Date? = nil

    // The `event` of a feed line.
    func feedEvent() -> [String: Any] {
        var event: [String: Any] = ["title": Self.clip(title, 200), "tag": "calendar",
                                    "severity": severity.rawValue, "key": key]
        if !body.isEmpty { event["message"] = Self.clip(body, 1000) }
        let lower = url.lowercased()
        if lower.hasPrefix("https://") || lower.hasPrefix("http://") { event["url"] = url }
        return event
    }

    static func clip(_ text: String, _ limit: Int) -> String {
        text.count > limit ? String(text.prefix(limit - 1)) + "\u{2026}" : text
    }
}

// MARK: - Text

// Pure text helpers for a meeting's notes.
enum MeetingText {
    private static let entities = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ", "#39": "'"]
    private static let tag = try? NSRegularExpression(pattern: "<[^>]+>")
    private static let entity = try? NSRegularExpression(pattern: "&(#x[0-9a-fA-F]+|#[0-9]+|[a-zA-Z]+);")

    // Notes with markup removed, entities decoded and whitespace collapsed (paragraph breaks survive).
    static func plain(_ notes: String) -> String {
        var s = notes.replacingOccurrences(of: "\r", with: "")
        s = s.replacingOccurrences(of: "<br\\s*/?>|</(p|div|li|tr|h[1-6])>", with: "\n", options: [.regularExpression, .caseInsensitive])
        s = s.replacingOccurrences(of: "<li[^>]*>", with: "- ", options: [.regularExpression, .caseInsensitive])
        s = replace(tag, in: s) { _ in "" }
        s = decode(s)
        s = s.replacingOccurrences(of: "[ \t\u{00A0}]+", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: " ?\n ?", with: "\n", options: .regularExpression)
        s = s.replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func decode(_ s: String) -> String {
        replace(entity, in: s) { name in
            if name.hasPrefix("#x"), let n = UInt32(name.dropFirst(2), radix: 16), let u = Unicode.Scalar(n) { return String(Character(u)) }
            if name.hasPrefix("#"), let n = UInt32(name.dropFirst()), let u = Unicode.Scalar(n) { return String(Character(u)) }
            return entities[name.lowercased()]
        }
    }

    private static func replace(_ re: NSRegularExpression?, in s: String, with f: (String) -> String?) -> String {
        guard let re else { return s }
        var out = ""
        var last = s.startIndex
        for m in re.matches(in: s, range: NSRange(s.startIndex..., in: s)) {
            guard let whole = Range(m.range, in: s) else { continue }
            out += s[last..<whole.lowerBound]
            let name = m.numberOfRanges > 1 ? Range(m.range(at: 1), in: s).map { String(s[$0]) } ?? "" : ""
            out += f(name) ?? String(s[whole])
            last = whole.upperBound
        }
        return out + s[last...]
    }
}

// MARK: - The rules

// Morning summary preferences.
struct SummarySettings: Equatable {
    var enabled = true
    var minutes = 9 * 60
    var weekdaysOnly = true
    var announceEmpty = false

    static let times = [8 * 60, 8 * 60 + 30, 9 * 60, 9 * 60 + 30, 10 * 60]

    static func label(_ minutes: Int) -> String { String(format: "%02d:%02d", minutes / 60, minutes % 60) }
}

enum MeetingDiff {
    static let horizon: TimeInterval = 24 * 3600

    // A reminder stays up this long after the start, then goes: by then the
    // meeting is either joined or missed.
    static let reminderTail: TimeInterval = 300

    // How long a meeting must stay missing before it counts as cancelled; a
    // calendar re-sync can drop events briefly.
    static let cancelGrace: TimeInterval = 300

    private static func formatter(_ template: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_GB")
        f.dateFormat = template
        return f
    }

    private static let clockFormat = formatter("HH:mm")
    private static let weekdayFormat = formatter("EEE HH:mm")

    static func clock(_ date: Date) -> String { clockFormat.string(from: date) }
    static func weekdayTime(_ date: Date) -> String { weekdayFormat.string(from: date) }

    // The same meeting under a new id: a re-sync can reissue EventKit identifiers.
    static func sameSlot(_ a: Meeting, _ b: Meeting) -> Bool { a.title == b.title && a.start == b.start && a.end == b.end }

    // Upcoming meetings missing from `new` by id that are not the same meeting under a new id.
    static func missing(old: [Meeting], new: [Meeting], now: Date) -> [Meeting] {
        let ids = Set(new.map(\.id))
        return old.filter { m in !ids.contains(m.id) && m.end > now && !new.contains { sameSlot($0, m) } }
    }

    // Missing meetings not yet past the grace period: kept in the saved snapshot with when they first went missing.
    static func held(old: [Meeting], new: [Meeting], now: Date, missingSince: [String: Date]) -> [String: Date] {
        var out: [String: Date] = [:]
        for m in missing(old: old, new: new, now: now) {
            let since = missingSince[m.id] ?? now
            if now.timeIntervalSince(since) < cancelGrace { out[m.id] = since }
        }
        return out
    }

    // The key of a meeting's notice about a change, so a later change replaces it.
    static func changeKey(_ m: Meeting) -> String { "change:\(shortId(m.id))" }

    // A feed key may only hold [A-Za-z0-9-_.:] and 64 characters, and EventKit ids hold "@" and run longer.
    static func shortId(_ id: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in id.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
        return String(hash, radix: 16)
    }

    // The host's rule for a feed or retract key.
    static func isFeedKey(_ key: String) -> Bool {
        !key.isEmpty && key.count <= 64 && key.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "-_.:".unicodeScalars.contains($0))
        }
    }

    // `since` is the previous refresh: a meeting that only shows up now but was
    // created long before arrived through a slow initial sync, so it is not
    // announced as new. `missingSince` (when given) holds cancellations back
    // until a meeting has been missing for `cancelGrace`.
    static func diff(old: [Meeting], new: [Meeting], now: Date, since: Date? = nil, missingSince: [String: Date]? = nil) -> [MeetingNotice] {
        let oldById = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var out: [MeetingNotice] = []

        for m in new.sorted(by: { $0.start < $1.start }) {
            guard let before = oldById[m.id] else {
                guard m.start > now, !old.contains(where: { sameSlot($0, m) }) else { continue }
                if let created = m.created, let since, created < since.addingTimeInterval(-600) { continue }
                out.append(MeetingNotice(kind: "meeting-added", severity: .info,
                                         title: "New meeting: \(m.title)",
                                         body: [weekdayTime(m.start), m.organizer].filter { !$0.isEmpty }.joined(separator: ", "),
                                         url: m.joinUrl, key: changeKey(m), expires: m.end))
                continue
            }
            let changes = describe(from: before, to: m)
            guard !changes.isEmpty, m.end > now else { continue }
            let soon = m.start > now && m.start.timeIntervalSince(now) <= horizon
            out.append(MeetingNotice(kind: "meeting-changed", severity: soon ? .action : .info,
                                     title: "Meeting changed: \(m.title)", body: changes.joined(separator: "\n"),
                                     url: m.joinUrl, key: changeKey(m), expires: m.end))
        }

        for m in missing(old: old, new: new, now: now).sorted(by: { $0.start < $1.start }) {
            if let missingSince, now.timeIntervalSince(missingSince[m.id] ?? now) < cancelGrace { continue }
            out.append(MeetingNotice(kind: "meeting-cancelled", severity: .info,
                                     title: "Meeting cancelled: \(m.title)", body: weekdayTime(m.start),
                                     url: "", key: changeKey(m), expires: m.end))
        }
        return out
    }

    // One "before → after" line per changed field; the title already carries the new name.
    static func describe(from a: Meeting, to b: Meeting) -> [String] {
        var changes: [String] = []
        if a.start != b.start || a.end != b.end {
            let sameDay = Calendar.current.isDate(a.start, inSameDayAs: b.start)
            func span(_ m: Meeting) -> String { "\(sameDay ? clock(m.start) : weekdayTime(m.start))\u{2013}\(clock(m.end))" }
            changes.append("\(span(a)) \u{2192} \(span(b))")
        }
        if a.title != b.title { changes.append("Was \u{201C}\(a.title)\u{201D}") }
        if a.location != b.location {
            func place(_ s: String) -> String { s.isEmpty ? "none" : (s.count > 40 ? String(s.prefix(39)) + "\u{2026}" : s) }
            changes.append("Location: \(place(a.location)) \u{2192} \(place(b.location))")
        }
        return changes
    }

    static func isJoinUrl(_ url: String) -> Bool {
        let range = NSRange(url.startIndex..., in: url)
        return joinPatterns.contains { $0.firstMatch(in: url, range: range) != nil }
    }

    // Also the feed key of the meeting's reminder, so the heads-up, the start
    // alert and the removal on joining all name the same row.
    static func dueKey(_ m: Meeting) -> String { "meeting:\(shortId(m.id)):\(Int(m.start.timeIntervalSince1970))" }

    // Meetings inside their heads-up window that have not fired yet.
    static func due(_ meetings: [Meeting], fired: Set<String>, lead: TimeInterval, now: Date) -> [Meeting] {
        meetings.filter { $0.start > now && $0.start.timeIntervalSince(now) <= lead && !fired.contains(dueKey($0)) }
    }

    // When the single heads-up timer should next fire.
    static func nextDue(_ meetings: [Meeting], fired: Set<String>, lead: TimeInterval, now: Date) -> Date? {
        meetings.filter { !fired.contains(dueKey($0)) }
            .map { $0.start.addingTimeInterval(-lead) }
            .filter { $0 > now }
            .min()
    }

    // Meetings that have started, were warned about, and have not had their start alert yet.
    static func startDue(_ meetings: [Meeting], fired: Set<String>, started: Set<String>, now: Date) -> [Meeting] {
        meetings.filter {
            let key = dueKey($0)
            return fired.contains(key) && !started.contains(key) && $0.start <= now && now < $0.start.addingTimeInterval(reminderTail)
        }
    }

    // The next start alert among warned-about meetings, for the shared timer.
    static func nextStartAlert(_ meetings: [Meeting], fired: Set<String>, started: Set<String>, now: Date) -> Date? {
        meetings.filter { fired.contains(dueKey($0)) && !started.contains(dueKey($0)) }
            .map(\.start).filter { $0 > now }.min()
    }

    // A heads-up this close is an alert, not just something to act on.
    static let alertWithin = 5

    static func soonNotice(_ m: Meeting, now: Date) -> MeetingNotice {
        let minutes = max(1, Int((m.start.timeIntervalSince(now) / 60).rounded(.up)))
        return MeetingNotice(kind: "meeting-soon", severity: minutes <= alertWithin ? .alert : .action, title: "\(m.title) starts in \(minutes) min",
                             body: soonBody(m), url: m.joinUrl, key: dueKey(m),
                             expires: m.start.addingTimeInterval(reminderTail))
    }

    // The app's Debug menu asks for a reminder now (`preview:soon:<minutes>` or
    // `preview:start`, the `debug` entries in the manifest). It is the real notice for the next meeting left today,
    // or a sample, moved to start that soon, under one key of its own.
    static let previewKey = "preview"

    static func previewNotice(_ action: String, meetings: [Meeting], now: Date) -> MeetingNotice? {
        let parts = action.split(separator: ":").map(String.init)
        guard parts.first == "preview", parts.count >= 2 else { return nil }
        let minutes: Int
        switch (parts[1], parts.count == 3 ? Int(parts[2]) : nil) {
        case ("soon", let m?) where (1...60).contains(m): minutes = m
        case ("start", nil) where parts.count == 2: minutes = 0
        default: return nil
        }
        var m = todaysMeetings(meetings, now: now).first { $0.start > now }
            ?? Meeting(id: previewKey, itemId: previewKey, title: "Design review", start: now, end: now,
                       location: "", organizer: "", joinUrl: "", calendar: "")
        let length = max(m.end.timeIntervalSince(m.start), 30 * 60)
        m.start = now.addingTimeInterval(TimeInterval(minutes * 60))
        m.end = m.start.addingTimeInterval(length)
        let notice = minutes == 0 ? startNotice(m) : soonNotice(m, now: now)
        return MeetingNotice(kind: notice.kind, severity: notice.severity, title: notice.title, body: notice.body,
                             url: notice.url, key: previewKey, expires: now.addingTimeInterval(reminderTail))
    }

    // Replaces the heads-up under the same key, so it is one row that escalates.
    static func startNotice(_ m: Meeting) -> MeetingNotice {
        MeetingNotice(kind: "meeting-started", severity: .alert, title: "\(m.title) is starting now",
                      body: soonBody(m), url: m.joinUrl, key: dueKey(m),
                      expires: m.start.addingTimeInterval(reminderTail))
    }

    private static func soonBody(_ m: Meeting) -> String {
        ["\(clock(m.start)) to \(clock(m.end))", m.location].filter { !$0.isEmpty }.joined(separator: ", ")
    }

    private static let joinPatterns: [NSRegularExpression] = [
        #"https?://meet\.google\.com/[a-z0-9-]+[^\s"'<>)]*"#,
        #"https?://[\w.-]*zoom\.(?:us|com)/(?:j|my|wc|s)/[^\s"'<>)]+"#,
        #"https?://teams\.(?:microsoft|live)\.com/(?:l/meetup-join|meet)/[^\s"'<>)]+"#,
        #"https?://[\w.-]*webex\.com/[^\s"'<>)]+"#,
    ].compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    // First conferencing link in the given texts, tried in order (url field, location, notes).
    static func joinUrl(in texts: [String?]) -> String {
        for text in texts.compactMap({ $0 }) where !text.isEmpty {
            let range = NSRange(text.startIndex..., in: text)
            for re in joinPatterns {
                if let m = re.firstMatch(in: text, range: range), let r = Range(m.range, in: text) {
                    return String(text[r]).trimmingCharacters(in: CharacterSet(charactersIn: ".,;:"))
                }
            }
        }
        return ""
    }
}

extension MeetingDiff {
    // A late summary (after wake or a relaunch) is dropped once it is past this hour.
    static let summaryCutoffHour = 12
    static let summaryMaxListed = 3

    static func dayKey(_ date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    private static func at(_ date: Date, minutes: Int, calendar: Calendar) -> Date {
        calendar.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: date) ?? date
    }

    private static func allowed(_ day: Date, _ s: SummarySettings, calendar: Calendar) -> Bool {
        !(s.weekdaysOnly && calendar.isDateInWeekend(day))
    }

    // Whether today's summary should go out on this refresh: past the set time, before noon, once per day.
    static func summaryDue(now: Date, settings s: SummarySettings, lastDate: String?, calendar: Calendar = .current) -> Bool {
        guard s.enabled, allowed(now, s, calendar: calendar), lastDate != dayKey(now, calendar: calendar) else { return false }
        return now >= at(now, minutes: s.minutes, calendar: calendar) && now < at(now, minutes: summaryCutoffHour * 60, calendar: calendar)
    }

    // When the summary next becomes due, for the shared timer; nil when disabled.
    static func nextSummaryDue(now: Date, settings s: SummarySettings, lastDate: String?, calendar: Calendar = .current) -> Date? {
        guard s.enabled else { return nil }
        for offset in 0...8 {
            guard let day = calendar.date(byAdding: .day, value: offset, to: now), allowed(day, s, calendar: calendar) else { continue }
            if offset == 0, lastDate == dayKey(now, calendar: calendar) { continue }
            let due = at(day, minutes: s.minutes, calendar: calendar)
            if due > now { return due }
        }
        return nil
    }

    // Today's meetings, in start order.
    static func todaysMeetings(_ meetings: [Meeting], now: Date, calendar: Calendar = .current) -> [Meeting] {
        meetings.filter { calendar.isDate($0.start, inSameDayAs: now) }.sorted { $0.start < $1.start }
    }

    static func agenda(_ meetings: [Meeting]) -> String {
        var parts = meetings.prefix(summaryMaxListed).map { "\(clock($0.start)) \($0.title)" }
        if meetings.count > summaryMaxListed { parts.append("+\(meetings.count - summaryMaxListed) more") }
        return parts.joined(separator: ", ")
    }

    // nil when there is nothing to say (no meetings and empty days not wanted).
    // It is retracted at midnight, so yesterday's never sits among today's.
    static func summaryNotice(_ meetings: [Meeting], now: Date, announceEmpty: Bool, calendar: Calendar = .current) -> MeetingNotice? {
        let today = todaysMeetings(meetings, now: now, calendar: calendar)
        let key = "summary:\(dayKey(now, calendar: calendar))"
        let midnight = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now))
        if today.isEmpty {
            return announceEmpty ? MeetingNotice(kind: "meeting-summary", severity: .info, title: "No meetings today",
                                                 body: "", url: "", key: key, expires: midnight) : nil
        }
        let title = today.count == 1 ? "Today: 1 meeting" : "Today: \(today.count) meetings"
        return MeetingNotice(kind: "meeting-summary", severity: .info, title: title, body: agenda(today),
                             url: "", key: key, expires: midnight)
    }
}

extension Array where Element == Meeting {
    // The same meeting often appears in two selected calendars (a shared team
    // calendar plus the user's own invite copy). Keep one per title and time,
    // preferring the copy with a join link.
    func dedupedByOccurrence() -> [Meeting] {
        var best: [String: Meeting] = [:]
        var order: [String] = []
        for m in self {
            let key = "\(m.title.lowercased())|\(Int(m.start.timeIntervalSince1970))|\(Int(m.end.timeIntervalSince1970))"
            if let kept = best[key] {
                if kept.joinUrl.isEmpty && !m.joinUrl.isEmpty { best[key] = m }
            } else {
                best[key] = m
                order.append(key)
            }
        }
        return order.compactMap { best[$0] }
    }
}

// MARK: - Configuration

struct MeetingsConfig: Equatable {
    static let leadKey = "STACKNUDGE_EXT_MEETINGS_LEAD"
    static let summaryKey = "STACKNUDGE_EXT_MEETINGS_SUMMARY"
    static let summaryTimeKey = "STACKNUDGE_EXT_MEETINGS_SUMMARY_TIME"
    static let weekdaysOnlyKey = "STACKNUDGE_EXT_MEETINGS_WEEKDAYS_ONLY"
    static let summaryEmptyKey = "STACKNUDGE_EXT_MEETINGS_SUMMARY_EMPTY"
    static let joinKey = "STACKNUDGE_EXT_MEETINGS_JOIN"
    static let calendarsKey = "STACKNUDGE_EXT_MEETINGS_CALENDARS"

    static let leadOptions = [5, 10, 15]

    var leadMinutes = 10
    var summary = SummarySettings()
    var detectJoin = true
    // Identifiers of the calendars to watch; empty means every calendar.
    var calendars: [String] = []
}

extension MeetingsConfig {
    // The host omits a key that isn't set, so a missing key and an empty one
    // are the same thing here. A value that isn't one of the offered ones falls
    // back to the default.
    init(values: [String: String]) {
        if let n = values[Self.leadKey].flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }), Self.leadOptions.contains(n) {
            leadMinutes = n
        }
        summary.enabled = Self.flag(values[Self.summaryKey], default: true)
        summary.weekdaysOnly = Self.flag(values[Self.weekdaysOnlyKey], default: true)
        summary.announceEmpty = Self.flag(values[Self.summaryEmptyKey], default: false)
        if let raw = values[Self.summaryTimeKey]?.trimmingCharacters(in: .whitespaces),
           let minutes = SummarySettings.times.first(where: { SummarySettings.label($0) == raw }) {
            summary.minutes = minutes
        }
        detectJoin = Self.flag(values[Self.joinKey], default: true)
        calendars = CalendarFilter.identifiers(values[Self.calendarsKey])
    }

    private static func flag(_ raw: String?, default fallback: Bool) -> Bool {
        switch raw?.trimmingCharacters(in: .whitespaces).lowercased() {
        case "true": return true
        case "false": return false
        default: return fallback
        }
    }
}

struct CalendarInfo: Equatable {
    var id: String
    var title: String
    var source: String
}

enum CalendarFilter {
    // A comma-separated list, trimmed, without empty entries.
    static func identifiers(_ raw: String?) -> [String] {
        (raw ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    // A selected calendar that is gone is ignored, and a selection of nothing
    // but gone calendars watches everything rather than nothing.
    static func select(_ calendars: [CalendarInfo], wanted: [String]) -> [CalendarInfo] {
        let chosen = calendars.filter { wanted.contains($0.id) }
        return chosen.isEmpty ? calendars : chosen
    }
}

// What Settings offers for the Calendars key, sent as a `choices` message.
enum CalendarChoices {
    // The host's limits: more options, or a value or label with a control
    // character, surrounding spaces or too many characters, and it refuses the
    // whole message. So one odd calendar is left out rather than costing the rest.
    static let maxOptions = 64
    static let maxLength = 256

    private static let unsafe = CharacterSet.controlCharacters.union(.newlines).union(.illegalCharacters)

    private static func tidy(_ text: String) -> String {
        let spaced = String(String.UnicodeScalarView(text.unicodeScalars.map { unsafe.contains($0) ? " " : $0 }))
        let words = spaced.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        return String(String.UnicodeScalarView(words.unicodeScalars.prefix(maxLength))).trimmingCharacters(in: .whitespaces)
    }

    // The identifier is the saved value, so it can't be repaired, and the
    // stored list is comma-separated, so it can't hold a comma.
    private static func usableValue(_ id: String) -> String? {
        guard !id.isEmpty, id.unicodeScalars.count <= maxLength, !id.contains(","),
              id == id.trimmingCharacters(in: .whitespaces),
              !id.unicodeScalars.contains(where: { unsafe.contains($0) }) else { return nil }
        return id
    }

    static func options(_ calendars: [CalendarInfo]) -> [[String: String]] {
        func order(_ a: String, _ b: String) -> ComparisonResult { a.localizedCaseInsensitiveCompare(b) }
        let sorted = calendars.sorted {
            let bySource = order($0.source, $1.source)
            return bySource == .orderedSame ? order($0.title, $1.title) == .orderedAscending : bySource == .orderedAscending
        }
        let options = sorted.compactMap { c -> [String: String]? in
            guard let value = usableValue(c.id) else { return nil }
            let title = tidy(c.title), source = tidy(c.source)
            let label = tidy([title.isEmpty ? "(no title)" : title, source].filter { !$0.isEmpty }.joined(separator: " \u{00B7} "))
            return ["value": value, "label": label]
        }
        return Array(options.prefix(maxOptions))
    }

    static func message(_ options: [[String: String]]) -> [String: Any] {
        ["type": "choices", "key": MeetingsConfig.calendarsKey, "options": options]
    }
}

// MARK: - Joining

enum JoinState: Equatable {
    case joined, notJoined, unknown
}

// Answers "is the user in this meeting right now?" from its join link. `check` blocks, so call it off the main thread.
protocol JoinDetector: Sendable {
    func check(url: String) -> JoinState
}

// What a join link points at, reduced to what can be recognised on this Mac.
enum JoinTarget: Equatable {
    case meet(code: String)
    case zoom(id: String?)
    case teams
    case unsupported

    private static func first(_ pattern: String, in text: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              m.numberOfRanges > 1, let r = Range(m.range(at: 1), in: text) else { return nil }
        return String(text[r]).lowercased()
    }

    // The code after meet.google.com/, past an optional `/u/N` account prefix and the `/meet/` segment newer Meet tabs
    // carry (`meet.google.com/meet/abc-defg-hij`); query and fragment are ignored.
    static func meetCode(in url: String) -> String? {
        guard let code = first(#"https?://meet\.google\.com/(?:u/\d+/)?(?:meet/)?([a-z0-9][a-z0-9-]*)"#, in: url),
              !["landing", "new", "home", "meet"].contains(code) else { return nil }
        return code
    }

    // The numeric meeting id of `/j/<id>`, `/wc/<id>/...` and `/wc/join/<id>` links.
    static func zoomId(in url: String) -> String? {
        first(#"zoom\.(?:us|com)/(?:j/|wc/(?:join/)?)(\d{8,12})"#, in: url)
    }

    static func of(_ url: String) -> JoinTarget {
        if let code = meetCode(in: url) { return .meet(code: code) }
        if url.range(of: #"https?://[\w.-]*zoom\.(?:us|com)/"#, options: [.regularExpression, .caseInsensitive]) != nil { return .zoom(id: zoomId(in: url)) }
        if url.range(of: #"https?://teams\.(?:microsoft|live)\.com/"#, options: [.regularExpression, .caseInsensitive]) != nil { return .teams }
        return .unsupported
    }

    // A tab that shows this meeting, which for Meet includes the lobby.
    func matches(tab: String) -> Bool {
        switch self {
        case .meet(let code): return Self.meetCode(in: tab) == code
        case .zoom(let id): return id != nil && Self.zoomId(in: tab) == id
        case .teams:
            return tab.range(of: #"https?://teams\.(?:microsoft|live)\.com/.*(?:meetingjoin|pre-join|calling)"#, options: [.regularExpression, .caseInsensitive]) != nil
        case .unsupported: return false
        }
    }
}

enum TabRead: Equatable {
    case urls([String])
    case denied
    case failed

    var isUrls: Bool { if case .urls = self { return true } else { return false } }
}

enum JoinDecision {
    // A meeting that was not found is `notJoined` only when everything that could show it was readable.
    static func decide(_ target: JoinTarget, reads: [TabRead], zoomInMeeting: Bool, teamsWindow: Bool) -> JoinState {
        let tabs = reads.flatMap { read -> [String] in if case .urls(let u) = read { return u } else { return [] } }
        let unreadable = reads.contains { !$0.isUrls }
        switch target {
        case .unsupported: return .unknown
        case .meet:
            if tabs.contains(where: target.matches) { return .joined }
            return reads.contains { $0.isUrls } ? .notJoined : .unknown
        case .zoom:
            if zoomInMeeting || tabs.contains(where: target.matches) { return .joined }
            return unreadable ? .unknown : .notJoined
        case .teams:
            if teamsWindow || tabs.contains(where: target.matches) { return .joined }
            return reads.contains { $0.isUrls } ? .notJoined : .unknown
        }
    }
}

// Reads the Mac: browser tabs through AppleScript, Zoom and Teams through their processes and windows.
struct SystemJoinDetector: JoinDetector {
    static let browsers: [(name: String, bundleId: String)] = [
        ("Google Chrome", "com.google.Chrome"), ("Arc", "company.thebrowser.Browser"), ("Safari", "com.apple.Safari"),
        ("Brave", "com.brave.Browser"), ("Microsoft Edge", "com.microsoft.edgemac"), ("Vivaldi", "com.vivaldi.Vivaldi"),
        ("Opera", "com.operasoftware.Opera"), ("Chromium", "org.chromium.Chromium"),
    ]

    private static let scriptTimeout: TimeInterval = 8
    private static let denialLogged = Locked(false)

    func check(url: String) -> JoinState {
        let target = JoinTarget.of(url)
        guard target != .unsupported else { return .unknown }
        var reads: [TabRead] = []
        if target != .zoom(id: nil) {
            let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
            reads = Self.browsers.filter { running.contains($0.bundleId) }.map { Self.tabs(of: $0.bundleId, name: $0.name) }
        }
        let zoom = target.isZoom && Self.processExists("CptHost")
        let teams = target == .teams && Self.teamsMeetingWindow()
        return JoinDecision.decide(target, reads: reads, zoomInMeeting: zoom, teamsWindow: teams)
    }

    private static func tabs(of bundleId: String, name: String) -> TabRead {
        let script = "tell application id \"\(bundleId)\" to get URL of tabs of windows"
        guard let (status, out, err) = run("/usr/bin/osascript", ["-ss", "-e", script], timeout: scriptTimeout) else {
            log("\(name): tab read timed out")
            return .failed
        }
        guard status == 0 else {
            if err.contains("-1743") {
                if denialLogged.setOnce() { log("\(name): browser access denied, join detection falls back to the clock only") }
                return .denied
            }
            log("\(name): tab read failed: \(err.trimmingCharacters(in: .whitespacesAndNewlines))")
            return .failed
        }
        let re = try? NSRegularExpression(pattern: #""([^"]*)""#)
        let urls = re?.matches(in: out, range: NSRange(out.startIndex..., in: out)).compactMap { m in
            Range(m.range(at: 1), in: out).map { String(out[$0]) }
        } ?? []
        return .urls(urls)
    }

    private static func processExists(_ name: String) -> Bool {
        run("/usr/bin/pgrep", ["-x", name], timeout: 2)?.status == 0
    }

    // Window titles are only readable with Screen Recording; without it this answers false.
    private static func teamsMeetingWindow() -> Bool {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.contains { w in
            (w[kCGWindowOwnerName as String] as? String)?.contains("Teams") == true
                && (w[kCGWindowName as String] as? String)?.range(of: "meeting", options: .caseInsensitive) != nil
        }
    }

    private static func run(_ path: String, _ args: [String], timeout: TimeInterval) -> (status: Int32, out: String, err: String)? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        do { try p.run() } catch { return nil }
        // Reading to EOF first keeps a large tab list from filling the pipe and stalling the child.
        let outData = Locked(Data()), errData = Locked(Data())
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async { outData.set(out.fileHandleForReading.readDataToEndOfFile()); group.leave() }
        group.enter()
        DispatchQueue.global().async { errData.set(err.fileHandleForReading.readDataToEndOfFile()); group.leave() }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            p.terminate()
            return nil
        }
        group.wait()
        return (p.terminationStatus, String(decoding: outData.get(), as: UTF8.self), String(decoding: errData.get(), as: UTF8.self))
    }
}

private extension JoinTarget {
    var isZoom: Bool { if case .zoom = self { return true } else { return false } }
}

// A value behind a lock, for results handed between threads and "log this once".
final class Locked<Value>: @unchecked Sendable {
    private var value: Value
    private let lock = NSLock()
    init(_ value: Value) { self.value = value }

    func get() -> Value {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ next: Value) {
        lock.lock()
        defer { lock.unlock() }
        value = next
    }

    // Stores `next` and returns what was there.
    func exchange(_ next: Value) -> Value {
        lock.lock()
        defer { lock.unlock() }
        defer { value = next }
        return value
    }
}

extension Locked where Value == Bool {
    // True the first time only.
    func setOnce() -> Bool {
        let was = exchange(true)
        return !was
    }
}

func log(_ line: String) {
    FileHandle.standardError.write(Data("meetings: \(line)\n".utf8))
}

// A reminder worth checking: its feed key, the link to look for, and the start.
struct JoinCandidate: Equatable {
    let id: String
    let url: String
    let start: Date
}

// Polls a detector for the meeting reminders inside their check window and
// reports who joined. Main thread only.
final class JoinWatcher {
    typealias Background = (@escaping @Sendable () -> Void) -> Void
    typealias Deliver = (@escaping @Sendable () -> Void) -> Void

    static let interval: TimeInterval = 15
    static let lead: TimeInterval = 300
    static let tail: TimeInterval = 300

    private let detector: JoinDetector
    private let clock: () -> Date
    private let enabled: () -> Bool
    private let background: Background
    private let deliver: Deliver
    private let autoSchedule: Bool
    private let onJoined: (JoinCandidate) -> Void

    private var candidates: [String: JoinCandidate] = [:]
    private var lastCheck: [String: Date] = [:]
    private var inFlight: Set<String> = []
    private var joined: Set<String> = []
    private var timer: Timer?

    init(detector: JoinDetector, clock: @escaping () -> Date = { Date() }, enabled: @escaping () -> Bool = { true },
         background: @escaping Background = { work in DispatchQueue.global(qos: .utility).async(execute: work) },
         deliver: @escaping Deliver = { work in DispatchQueue.main.async(execute: work) },
         autoSchedule: Bool = true,
         onJoined: @escaping (JoinCandidate) -> Void) {
        self.detector = detector; self.clock = clock; self.enabled = enabled; self.background = background; self.deliver = deliver
        self.autoSchedule = autoSchedule; self.onJoined = onJoined
    }

    // Reminders worth checking: a join link, and from 5 minutes before the start to 5 minutes after.
    static func inWindow(_ c: JoinCandidate, at now: Date) -> Bool {
        guard MeetingDiff.isJoinUrl(c.url) else { return false }
        return now >= c.start.addingTimeInterval(-lead) && now < c.start.addingTimeInterval(tail)
    }

    // Called with the live reminders whenever the calendar refreshes.
    func sync(_ reminders: [JoinCandidate]) {
        let now = clock()
        let live = enabled() ? reminders.filter { Self.inWindow($0, at: now) && !joined.contains($0.id) } : []
        candidates = Dictionary(live.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        lastCheck = lastCheck.filter { candidates[$0.key] != nil }
        if candidates.isEmpty {
            timer?.invalidate()
            timer = nil
            return
        }
        poll()
        if autoSchedule, timer == nil {
            let t = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { [weak self] _ in
                self?.poll()
            }
            t.tolerance = 2
            timer = t
        }
    }

    // Checks every candidate not checked in the last interval; a candidate whose window has passed is dropped.
    func poll() {
        let now = clock()
        candidates = candidates.filter { Self.inWindow($0.value, at: now) }
        if candidates.isEmpty || !enabled() {
            candidates = [:]
            timer?.invalidate()
            timer = nil
            return
        }
        for (id, candidate) in candidates where !inFlight.contains(id) && now.timeIntervalSince(lastCheck[id] ?? .distantPast) >= Self.interval {
            lastCheck[id] = now
            inFlight.insert(id)
            let (detector, deliver, url) = (detector, deliver, candidate.url)
            let finish: @Sendable (JoinState) -> Void = { [weak self] state in self?.finish(candidate, state) }
            background {
                let state = detector.check(url: url)
                deliver { finish(state) }
            }
        }
    }

    private func finish(_ candidate: JoinCandidate, _ state: JoinState) {
        inFlight.remove(candidate.id)
        guard candidates[candidate.id] != nil, state == .joined else { return }
        joined.insert(candidate.id)
        candidates[candidate.id] = nil
        onJoined(candidate)
    }
}

// MARK: - Today

enum CalendarAccess: Equatable {
    case granted, notDetermined, denied
}

enum TodayRows {
    enum Phase: Equatable { case past, now, upcoming }

    static func phase(_ meeting: Meeting, now: Date) -> Phase {
        if meeting.end <= now { return .past }
        return meeting.start <= now ? .now : .upcoming
    }

    // The tab's document, schema 1: what is left of today, in order, the
    // meeting in progress marked. The first row is the one that matters, so a
    // tab that opens on its first row opens on the right one.
    // Shown on hover: which calendar the meeting is on, then its description,
    // within the host's 1024-character cap for a tooltip.
    static func tooltip(_ m: Meeting) -> String {
        let head = "Calendar: \(m.calendar)"
        let notes = m.notesText(limit: tooltipLimit - head.count - 2)
        return notes.isEmpty ? head : head + "\n\n" + notes
    }

    static let tooltipLimit = 1024

    static func document(meetings: [Meeting], now: Date, access: CalendarAccess) -> [String: Any] {
        func message(_ state: String, _ text: String) -> [String: Any] {
            ["schema": 1, "state": state, "message": text]
        }
        switch access {
        case .denied:
            return message("error", "Calendar access is off. Allow it in System Settings, Privacy & Security, Calendars.")
        case .notDetermined:
            return message("empty", "Waiting for calendar access. Allow it when macOS asks.")
        case .granted:
            break
        }
        let today = MeetingDiff.todaysMeetings(meetings, now: now)
        let left = today.filter { phase($0, now: now) != .past }
        guard !left.isEmpty else { return message("empty", today.isEmpty ? "No meetings today" : "No more meetings today") }
        let rows = left.map { m -> [String: Any] in
            var row: [String: Any] = ["id": m.id, "lead": MeetingDiff.clock(m.start), "title": m.title,
                                      "actions": [["id": m.joinUrl.isEmpty ? "open" : "join",
                                                   "label": m.joinUrl.isEmpty ? "Open" : "Join", "key": "return"]]]
            let detail = [m.location, m.organizer].first { !$0.isEmpty } ?? m.calendar
            if !detail.isEmpty { row["subtitle"] = detail }
            let value = phase(m, now: now) == .now ? "Now" : (m.joinUrl.isEmpty ? "" : "Video")
            if !value.isEmpty { row["value"] = value }
            let notes = m.notesSnippet(limit: 120)
            if !notes.isEmpty { row["footnote"] = notes }
            row["tooltip"] = tooltip(m)
            return row
        }
        return ["schema": 1, "state": "ok",
                "header": ["title": "Today", "trailing": "\(left.count) left"],
                "rows": rows,
                "actions": [["id": "refresh", "label": "Refresh", "key": "r"]]]
    }
}

// MARK: - Output

// Where the extension's words go: feed events, retractions and the tab's
// document. A protocol so the self-test can record them.
protocol Host {
    func post(_ notice: MeetingNotice)
    func retract(key: String)
    func document(_ document: [String: Any])
    func choices(_ message: [String: Any])
    func open(_ url: URL)
}

// One protocol line on stdout. Sorted keys so the same state prints the same
// bytes, which is what lets the tab skip a document that hasn't changed.
enum Out {
    // The host's ceiling for anything but a document is 64 KB; a document may
    // be bigger, but this one never needs to be, so every line stays under it.
    static let maxLineBytes = 64 * 1024

    static func line(_ object: [String: Any]) -> Data? {
        guard var data = try? JSONSerialization.data(withJSONObject: object,
                                                     options: [.sortedKeys, .withoutEscapingSlashes])
        else { return nil }
        data.append(0x0A)
        return data
    }

    static func send(_ object: [String: Any]) {
        guard let data = line(object), data.count < maxLineBytes else {
            log("dropped an oversized line")
            return
        }
        FileHandle.standardOutput.write(data)
    }
}

struct StdoutHost: Host {
    func post(_ notice: MeetingNotice) { Out.send(["type": "feed", "event": notice.feedEvent()]) }
    func retract(key: String) { Out.send(["type": "retract", "key": key]) }
    func document(_ document: [String: Any]) { Out.send(["type": "document", "document": document]) }
    func choices(_ message: [String: Any]) { Out.send(message) }

    // Only links the extension built or read from the event's own join fields.
    func open(_ url: URL) { NSWorkspace.shared.open(url) }
}

// MARK: - State

// Kept as state.json in the extension's own directory, so a restart doesn't
// announce everything again.
struct SavedState: Codable, Equatable {
    var updatedAt: Date
    // Which calendars the snapshot came from; a different set rebases silently.
    var calendars: String
    var events: [Meeting]
    // Meetings whose heads-up went out.
    var soonFired: [String]
    // Meetings whose start alert went out, or that were joined before it did.
    var startFired: [String]
    // Day key (yyyy-MM-dd) of the last morning summary, sent or skipped for having no meetings.
    var summaryDate: String?
    // Meetings missing since a refresh, held in `events` until `MeetingDiff.cancelGrace` confirms the cancellation.
    var missingSince: [String: Date]
    // Feed events still showing, by key, and when each is retracted.
    var posted: [String: Date]
}

// MARK: - The watcher

// Mirrors the user's synced calendars from EventKit into feed events and the
// Today document. Main thread only, which the EventKit completion hops back to
// before touching it.
final class Meetings: @unchecked Sendable {
    private static let window: TimeInterval = 7 * 24 * 3600
    private static let notesCap = 8000
    private static let staleAfter: TimeInterval = 24 * 3600

    private let host: Host
    private let clock: () -> Date
    private let stateDir: String
    private var joinWatcher: JoinWatcher!
    // Lazy so that building the watcher never touches the calendar; EventKit is
    // first reached from start(), once the host has said hello.
    private lazy var ek = EKEventStore()
    private var statePath: String { stateDir + "/state.json" }

    var config = MeetingsConfig()
    private var state: SavedState?
    private var started = false
    private var requested = false
    private var observer: NSObjectProtocol?
    private var refreshTimer: Timer?
    private var soonTimer: Timer?
    private var debounce: DispatchWorkItem?
    private var granted = false
    var access: CalendarAccess = .notDetermined
    private var lastChoices: Data?
    private var snapshotNow: [Meeting] = []
    private var lastDocument: Data?
    private var rows: [String: Meeting] = [:]

    init(host: Host, clock: @escaping () -> Date = { Date() },
         stateDir: String = FileManager.default.currentDirectoryPath,
         detector: JoinDetector = SystemJoinDetector(),
         background: @escaping JoinWatcher.Background = { work in DispatchQueue.global(qos: .utility).async(execute: work) },
         deliver: @escaping JoinWatcher.Deliver = { work in DispatchQueue.main.async(execute: work) },
         autoSchedule: Bool = true) {
        self.host = host; self.clock = clock; self.stateDir = stateDir
        state = loadState()
        joinWatcher = JoinWatcher(
            detector: detector, clock: clock, enabled: { [weak self] in self?.config.detectJoin ?? false },
            background: background, deliver: deliver, autoSchedule: autoSchedule,
            onJoined: { [weak self] in self?.joined($0) })
    }

    // `hello`, once `ready` has gone out.
    func start(values: [String: String]) {
        guard !started else { return }
        started = true
        config = MeetingsConfig(values: values)
        observer = NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: ek, queue: .main) { [weak self] _ in
            self?.scheduleRefresh()
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.tick()
        }
        publish()
        checkAccess()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in self?.tick() }
        refreshTimer?.tolerance = 10
    }

    // `config`: re-read the calendar so the new lead time, summary and selection apply now.
    func configure(_ values: [String: String]) {
        config = MeetingsConfig(values: values)
        if started { tick() }
    }

    // A key pressed on the tab: ⏎ on a meeting's row opens it, R reads the calendar again.
    // A `preview:` action comes from the app's Debug menu.
    func press(id: String?, row: String?) {
        if id == "refresh" { return tick() }
        if let id, let notice = MeetingDiff.previewNotice(id, meetings: snapshotNow, now: clock()) {
            host.post(notice)
            // Recorded with the others, so it is retracted when it expires.
            state?.posted[notice.key] = notice.expires
            saveState()
            return
        }
        guard id == "join" || id == "open", let row, let meeting = rows[row], let url = URL(string: meeting.link) else { return }
        host.open(url)
    }

    // MARK: Access

    private func checkAccess() {
        let status = EKEventStore.authorizationStatus(for: .event)
        let ok: Bool
        if #available(macOS 14.0, *) { ok = status == .fullAccess } else { ok = status == .authorized }
        let next: CalendarAccess = ok ? .granted : status == .notDetermined ? .notDetermined : .denied
        if next != access {
            log("access \(next) (raw \(status.rawValue))")
            access = next
            publish()
        }
        granted = ok
        if ok {
            refresh()
        } else if status == .notDetermined, !requested {
            requested = true
            requestAccess()
        }
    }

    private func requestAccess() {
        let finished: @Sendable (Bool, Error?) -> Void = { [weak self] _, error in
            DispatchQueue.main.async {
                if let error { log("access request failed: \(error.localizedDescription)") }
                self?.ek.reset()
                if self?.started == true { self?.checkAccess() }
            }
        }
        if #available(macOS 14.0, *) {
            ek.requestFullAccessToEvents(completion: finished)
        } else {
            ek.requestAccess(to: .event, completion: finished)
        }
    }

    // MARK: Refresh

    private func tick() {
        if granted { refresh() } else { checkAccess() }
    }

    private func scheduleRefresh() {
        debounce?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.tick() }
        debounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
    }

    private func snapshot(now: Date, calendars: [EKCalendar]) -> [Meeting] {
        guard !calendars.isEmpty else { return [] }
        // From midnight, so today's started meetings keep their state for the day.
        let predicate = ek.predicateForEvents(withStart: Calendar.current.startOfDay(for: now), end: now.addingTimeInterval(Self.window), calendars: calendars)
        var seen = Set<String>()
        return ek.events(matching: predicate).compactMap { e -> Meeting? in
            guard !e.isAllDay, e.status != .canceled, e.startDate != nil, e.endDate != nil else { return nil }
            if e.attendees?.contains(where: { $0.isCurrentUser && $0.participantStatus == .declined }) == true { return nil }
            let itemId = e.calendarItemIdentifier
            let recurring = e.hasRecurrenceRules || e.isDetached
            let occurrence = e.occurrenceDate ?? e.startDate!
            let id = recurring ? "\(itemId)@\(Int(occurrence.timeIntervalSince1970))" : itemId
            guard seen.insert(id).inserted else { return nil }
            return Meeting(
                id: id, itemId: itemId, title: e.title ?? "(no title)", start: e.startDate, end: e.endDate,
                location: e.location ?? "", organizer: Self.organizer(e),
                joinUrl: MeetingDiff.joinUrl(in: [e.url?.absoluteString, e.location, e.notes]),
                calendar: e.calendar.title, created: e.creationDate,
                notes: e.notes.map { String($0.prefix(Self.notesCap)) })
        }.sorted { $0.start < $1.start }.dedupedByOccurrence()
    }

    private static func organizer(_ e: EKEvent) -> String {
        guard let o = e.organizer else { return "" }
        if let name = o.name, !name.isEmpty { return name }
        return o.url.absoluteString.replacingOccurrences(of: "mailto:", with: "")
    }

    private func refresh() {
        guard granted else { return }
        let all = ek.calendars(for: .event)
        let infos = all.map { CalendarInfo(id: $0.calendarIdentifier, title: $0.title, source: $0.source?.title ?? "") }
        offer(infos)
        let wanted = Set(CalendarFilter.select(infos, wanted: config.calendars).map(\.id))
        let selected = all.filter { wanted.contains($0.calendarIdentifier) }
        let signature = selected.map(\.calendarIdentifier).sorted().joined(separator: ",")
        let now = clock()
        apply(current: snapshot(now: now, calendars: selected), signature: signature, now: now)
    }

    // The calendar list for Settings, sent when it first becomes known and
    // whenever it changes.
    func offer(_ calendars: [CalendarInfo]) {
        let message = CalendarChoices.message(CalendarChoices.options(calendars))
        guard let data = Out.line(message), data != lastChoices else { return }
        lastChoices = data
        host.choices(message)
    }

    // Everything after the calendar has been read: diffs, reminders, the summary and the join check.
    func apply(current: [Meeting], signature: String, now: Date) {
        let s = config
        let lead = TimeInterval(s.leadMinutes * 60)

        // The first run, a changed calendar selection or a long gap rebases silently instead of flooding.
        let previous = state.flatMap { $0.calendars == signature && now.timeIntervalSince($0.updatedAt) < Self.staleAfter ? $0 : nil }
        let missingSince = state?.missingSince ?? [:]
        let notices = previous.map { MeetingDiff.diff(old: $0.events, new: current, now: now, since: $0.updatedAt, missingSince: missingSince) } ?? []
        let held = previous.map { MeetingDiff.held(old: $0.events, new: current, now: now, missingSince: missingSince) } ?? [:]
        let heldMeetings = previous?.events.filter { held[$0.id] != nil } ?? []

        var posted = state?.posted ?? [:]
        func emit(_ n: MeetingNotice) {
            host.post(n)
            posted[n.key] = n.expires ?? .distantFuture
        }
        func retract(_ key: String) {
            if posted.removeValue(forKey: key) != nil { host.retract(key: key) }
        }

        // What has run its course goes, once.
        for (key, expires) in posted where expires <= now { retract(key) }

        // A reminder for a meeting that was moved, cancelled or dropped goes with it.
        let live = Set(current.map(MeetingDiff.dueKey))
        let firedBefore = Set(state?.soonFired ?? [])
        for key in firedBefore.subtracting(live) { retract(key) }
        var fired = firedBefore.intersection(live)
        var startFired = Set(state?.startFired ?? []).intersection(live)

        for n in notices { emit(n) }
        for m in MeetingDiff.due(current, fired: fired, lead: lead, now: now) {
            emit(MeetingDiff.soonNotice(m, now: now))
            fired.insert(MeetingDiff.dueKey(m))
        }
        for m in MeetingDiff.startDue(current, fired: fired, started: startFired, now: now) {
            emit(MeetingDiff.startNotice(m))
            startFired.insert(MeetingDiff.dueKey(m))
        }

        var summaryDate = state?.summaryDate
        if MeetingDiff.summaryDue(now: now, settings: s.summary, lastDate: summaryDate) {
            if let n = MeetingDiff.summaryNotice(current, now: now, announceEmpty: s.summary.announceEmpty) { emit(n) }
            summaryDate = MeetingDiff.dayKey(now)
        }

        snapshotNow = current
        state = SavedState(updatedAt: now, calendars: signature, events: current + heldMeetings, soonFired: fired.sorted(),
                           startFired: startFired.sorted(), summaryDate: summaryDate, missingSince: held, posted: posted)
        saveState()
        publish()
        joinWatcher.sync(current.filter { fired.contains(MeetingDiff.dueKey($0)) }
            .map { JoinCandidate(id: MeetingDiff.dueKey($0), url: $0.joinUrl, start: $0.start) })
        scheduleNext(current, fired: fired, startFired: startFired, summaryDate: summaryDate, expiries: Array(posted.values), now: now)
        if previous == nil || !notices.isEmpty {
            log("refresh: \(current.count) meetings, \(notices.count) changes\(previous == nil ? " (seed)" : "")")
        }
    }

    // One timer for whatever is due next: a heads-up, a start alert, a
    // retraction, the summary, the moment a join check opens, or the tab's next
    // minute.
    private func scheduleNext(_ meetings: [Meeting], fired: Set<String>, startFired: Set<String>, summaryDate: String?, expiries: [Date], now: Date) {
        soonTimer?.invalidate()
        soonTimer = nil
        let joinChecks = meetings.filter { fired.contains(MeetingDiff.dueKey($0)) && !$0.joinUrl.isEmpty }
            .map { $0.start.addingTimeInterval(-JoinWatcher.lead) }.filter { $0 > now }.min()
        let candidates = [
            MeetingDiff.nextDue(meetings, fired: fired, lead: TimeInterval(config.leadMinutes * 60), now: now),
            MeetingDiff.nextStartAlert(meetings, fired: fired, started: startFired, now: now),
            expiries.filter { $0 > now && $0 < .distantFuture }.min(),
            MeetingDiff.nextSummaryDue(now: now, settings: config.summary, lastDate: summaryDate),
            joinChecks,
        ]
        guard let next = candidates.compactMap({ $0 }).min() else { return }
        soonTimer = Timer.scheduledTimer(withTimeInterval: max(1, next.timeIntervalSince(now)), repeats: false) { [weak self] _ in
            self?.tick()
        }
    }

    // MARK: Joining

    private func joined(_ c: JoinCandidate) {
        host.retract(key: c.id)
        // Recorded so the start alert does not come back for a meeting already joined.
        guard var next = state else { return }
        next.posted.removeValue(forKey: c.id)
        next.startFired = Set(next.startFired).union([c.id]).sorted()
        state = next
        saveState()
    }

    // MARK: The tab

    private func publish() {
        let now = clock()
        let document = TodayRows.document(meetings: snapshotNow, now: now, access: access)
        rows = Dictionary(MeetingDiff.todaysMeetings(snapshotNow, now: now).filter { TodayRows.phase($0, now: now) != .past }
            .map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        guard let data = Out.line(document), data != lastDocument else { return }
        lastDocument = data
        host.document(document)
    }

    // MARK: Persistence

    private static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }

    private func loadState() -> SavedState? {
        guard let data = FileManager.default.contents(atPath: statePath) else { return nil }
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return try? d.decode(SavedState.self, from: data)
    }

    private func saveState() {
        guard let state, let data = try? Self.encoder.encode(state) else { return }
        try? FileManager.default.createDirectory(atPath: stateDir, withIntermediateDirectories: true)
        try? data.write(to: URL(fileURLWithPath: statePath), options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: statePath)
    }
}

// MARK: - stdin

// Lines from the host, read on a background thread and handled on main, where
// EventKit and the timers live.
func readHost(_ meetings: Meetings) {
    let thread = Thread {
        var started = false
        while let line = readLine(strippingNewline: true) {
            guard let data = line.data(using: .utf8),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let type = object["type"] as? String else { continue }
            DispatchQueue.main.async {
                switch type {
                case "hello":
                    guard !started else { return }
                    started = true
                    // Nothing goes to stdout before `ready`: the host reads the
                    // first line as the answer to its hello.
                    Out.send(["type": "ready", "protocol": 1])
                    meetings.start(values: ProcessInfo.processInfo.environment)
                case "config":
                    meetings.configure(object["values"] as? [String: String] ?? [:])
                case "action":
                    meetings.press(id: object["id"] as? String, row: object["row"] as? String)
                case "ping":
                    // Echoed as it came: the host matches it to the ping it sent.
                    Out.send(["type": "pong", "id": object["id"] ?? 0])
                case "stop":
                    exit(0)
                default:
                    // Unknown types are how the protocol grows; skip them.
                    break
                }
            }
        }
        // stdin closed: the host has gone, and nobody is left to tell.
        DispatchQueue.main.async { exit(0) }
    }
    thread.start()
}

// MARK: - Self-test

final class FakeJoinDetector: JoinDetector, @unchecked Sendable {
    private let lock = NSLock()
    private var _state: JoinState
    private var _calls: [String] = []
    init(_ state: JoinState) { _state = state }

    var state: JoinState {
        get { lock.withLock { _state } }
        set { lock.withLock { _state = newValue } }
    }
    var calls: [String] { lock.withLock { _calls } }

    func check(url: String) -> JoinState {
        lock.withLock { _calls.append(url) }
        return state
    }
}

// Records what the extension would say, keeping the feed as the host would: a
// post replaces the event with its key, a retract removes it.
final class FakeHost: Host {
    var live: [String: MeetingNotice] = [:]
    var posts: [MeetingNotice] = []
    var retracted: [String] = []
    var documents: [[String: Any]] = []
    var choiceMessages: [[String: Any]] = []
    var opened: [URL] = []

    func post(_ notice: MeetingNotice) { posts.append(notice); live[notice.key] = notice }
    func retract(key: String) { retracted.append(key); live[key] = nil }
    func document(_ document: [String: Any]) { documents.append(document) }
    func choices(_ message: [String: Any]) { choiceMessages.append(message) }
    func open(_ url: URL) { opened.append(url) }

    var reminders: [MeetingNotice] { live.values.filter { $0.key.hasPrefix("meeting:") } }
    var titles: [String] { live.values.map(\.title).sorted() }
}

// The ported rules from stack-nudge's calendar feature, replayed with fixed
// clocks and an injected calendar, for scripts/test-extensions.sh (via
// test_meetings.py). Never touches EventKit, the real calendar or the cwd.
// Exits non-zero on any failure, naming each.
func selfTest() -> Int32 {
    var failures = 0
    func check(_ ok: Bool, _ what: String) {
        if !ok {
            failures += 1
            print("FAIL: \(what)")
        }
    }
    func eq<T: Equatable>(_ a: T, _ b: T, _ what: String) {
        check(a == b, "\(what): got \(a), wanted \(b)")
    }

    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let cal = Calendar.current

    func meeting(_ id: String, title: String = "Standup", in minutes: Double = 120, length: Double = 30,
                 location: String = "", organizer: String = "Ana", join: String = "") -> Meeting {
        let start = now.addingTimeInterval(minutes * 60)
        return Meeting(id: id, itemId: id, title: title, start: start, end: start.addingTimeInterval(length * 60),
                       location: location, organizer: organizer, joinUrl: join, calendar: "Work")
    }
    // Local time. 2026-10-21 is a Wednesday; 2026-10-24 a Saturday.
    func date(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        cal.date(from: DateComponents(year: 2026, month: 10, day: day, hour: hour, minute: minute))!
    }
    func at(_ day: Int, _ hour: Int, _ minute: Int, title: String) -> Meeting {
        let start = date(day, hour, minute)
        return Meeting(id: "\(title)\(day)\(hour)\(minute)", itemId: "x", title: title, start: start,
                       end: start.addingTimeInterval(1800), location: "", organizer: "", joinUrl: "", calendar: "Work")
    }
    let meet = "https://meet.google.com/abc-defg-hij"

    // MARK: Diffing

    do {
        var a = meeting("a", title: "Engineering Standup")
        var b = meeting("b", title: "Engineering Standup")
        b.calendar = "Product Engineering"
        b.joinUrl = meet
        a.joinUrl = ""
        let out = [a, b, meeting("c", title: "Retro", in: 300)].dedupedByOccurrence()
        eq(out.count, 2, "duplicate calendar copies collapse")
        eq(out.first?.joinUrl, meet, "the copy with a join link is kept")
    }

    do {
        var m = meeting("old")
        m.created = now.addingTimeInterval(-86_400 * 3)
        check(MeetingDiff.diff(old: [], new: [m], now: now, since: now.addingTimeInterval(-60)).isEmpty,
              "a late-synced old meeting is not announced")
        m.created = now.addingTimeInterval(-30)
        eq(MeetingDiff.diff(old: [], new: [m], now: now, since: now.addingTimeInterval(-60)).count, 1, "a new one is")
    }

    do {
        let m = meeting("a")
        check(MeetingDiff.diff(old: [m], new: [], now: now, missingSince: [:]).isEmpty, "a first miss is held")
        let held = MeetingDiff.held(old: [m], new: [], now: now, missingSince: [:])
        eq(held["a"], now, "held since the first miss")
        let later = now.addingTimeInterval(60)
        check(MeetingDiff.diff(old: [m], new: [], now: later, missingSince: held).isEmpty, "still held a minute later")
        let past = now.addingTimeInterval(MeetingDiff.cancelGrace + 1)
        eq(MeetingDiff.diff(old: [m], new: [], now: past, missingSince: held).map(\.kind), ["meeting-cancelled"],
           "cancelled past the grace period")
        check(MeetingDiff.held(old: [m], new: [], now: past, missingSince: held).isEmpty, "no longer held")
    }

    do {
        var moved = meeting("new-id")
        moved.created = now
        check(MeetingDiff.diff(old: [meeting("old-id")], new: [moved], now: now, since: now.addingTimeInterval(-60)).isEmpty,
              "a new id for the same meeting is not added")
        check(MeetingDiff.missing(old: [meeting("old-id")], new: [moved], now: now).isEmpty,
              "a new id for the same meeting is not cancelled")
    }

    do {
        let out = MeetingDiff.diff(old: [], new: [meeting("a")], now: now)
        eq(out.map(\.kind), ["meeting-added"], "added")
        eq(out.first?.title, "New meeting: Standup", "added title")
        eq(out.first?.severity, .info, "added severity")
        check(out.first?.body.hasSuffix(", Ana") == true, "added body names the organiser")
        eq(out.first?.key, "change:\(MeetingDiff.shortId("a"))", "a change notice is keyed by its meeting")
    }

    do {
        let old = meeting("a")
        var new = old
        new.start = old.start.addingTimeInterval(90 * 60)
        new.end = old.end.addingTimeInterval(90 * 60)
        let out = MeetingDiff.diff(old: [old], new: [new], now: now)
        eq(out.map(\.kind), ["meeting-changed"], "moved")
        eq(out.first?.severity, .action, "moved soon is an action")
        let c = MeetingDiff.clock
        eq(out.first?.body, "\(c(old.start))\u{2013}\(c(old.end)) \u{2192} \(c(new.start))\u{2013}\(c(new.end))", "moved body")
    }

    do {
        let old = meeting("a", in: 60 * 48)
        var new = old
        new.title = "Sync"
        new.location = "Room 2"
        let out = MeetingDiff.diff(old: [old], new: [new], now: now)
        eq(out.first?.severity, .info, "a far-off change is info")
        eq(out.first?.body, "Was \u{201C}\(old.title)\u{201D}\nLocation: none \u{2192} Room 2", "renamed and relocated body")
    }

    do {
        let old = meeting("a")
        var new = old
        new.joinUrl = meet
        check(MeetingDiff.diff(old: [old], new: [new], now: now).isEmpty, "a join link change alone is quiet")
        check(MeetingDiff.diff(old: [old], new: [old], now: now).isEmpty, "unchanged is quiet")
    }

    do {
        let out = MeetingDiff.diff(old: [meeting("a"), meeting("b", in: -120)], new: [], now: now)
        eq(out.map(\.kind), ["meeting-cancelled"], "cancelled only while upcoming")
        eq(out.first?.title, "Meeting cancelled: Standup", "cancelled title")
    }

    do {
        let event = (MeetingDiff.diff(old: [], new: [meeting("a", join: meet)], now: now).first)?.feedEvent() ?? [:]
        eq(event["tag"] as? String, "calendar", "feed tag")
        eq(event["severity"] as? String, "info", "feed severity")
        eq(event["url"] as? String, meet, "a join link is the event's url")
        check(MeetingNotice(kind: "k", severity: .info, title: "t", body: "", url: "ical://ekevent/a", key: "k")
            .feedEvent()["url"] == nil, "only web links go out as a url")
        check(MeetingNotice(kind: "k", severity: .info, title: String(repeating: "x", count: 500), body: "", url: "", key: "k")
            .feedEvent()["message"] == nil, "an empty body is left out")
        eq((MeetingNotice(kind: "k", severity: .info, title: String(repeating: "x", count: 500), body: "", url: "", key: "k")
            .feedEvent()["title"] as? String)?.count, 200, "a long title is cut")
    }

    // MARK: Heads-up

    do {
        let lead: TimeInterval = 600
        let m = meeting("a", in: 9)
        let later = meeting("b", in: 60)
        eq(MeetingDiff.due([m, later], fired: [], lead: lead, now: now).map(\.id), ["a"], "heads-up due")
        check(MeetingDiff.due([m], fired: [MeetingDiff.dueKey(m)], lead: lead, now: now).isEmpty, "heads-up fires once")
        eq(MeetingDiff.nextDue([m, later], fired: [MeetingDiff.dueKey(m)], lead: lead, now: now),
           later.start.addingTimeInterval(-600), "next heads-up")
        let n = MeetingDiff.soonNotice(meeting("a", in: 10), now: now)
        eq(n.title, "Standup starts in 10 min", "heads-up title")
        eq(n.severity, .action, "heads-up severity")
        eq(n.key, MeetingDiff.dueKey(meeting("a", in: 10)), "heads-up key")

        let p10 = MeetingDiff.previewNotice("preview:soon:10", meetings: [meeting("a", in: 90)], now: now)
        eq(p10?.title, "Standup starts in 10 min", "a preview is the next meeting's heads-up")
        eq(p10?.key, "preview", "a preview has a key of its own")
        eq(MeetingDiff.previewNotice("preview:soon:5", meetings: [], now: now)?.title, "Design review starts in 5 min",
           "a preview with no meeting left uses a sample")
        eq(MeetingDiff.previewNotice("preview:start", meetings: [], now: now)?.kind, "meeting-started", "the start preview")
        eq(MeetingDiff.previewNotice("preview:soon:5", meetings: [], now: now)?.severity, .alert, "five minutes out is an alert")
        eq(MeetingDiff.previewNotice("preview:soon:10", meetings: [], now: now)?.severity, .action, "ten minutes out is not")
        check(MeetingDiff.previewNotice("preview:soon", meetings: [], now: now) == nil, "a preview needs its minutes")
        check(MeetingDiff.previewNotice("preview:soon:600", meetings: [], now: now) == nil, "a preview stays within the hour")
        check(MeetingDiff.previewNotice("join", meetings: [], now: now) == nil, "other actions are not previews")

        let wide = meeting("a", in: 14)
        check(MeetingDiff.due([wide], fired: [], lead: 600, now: now).isEmpty, "14 min is outside a 10 min lead")
        eq(MeetingDiff.due([wide], fired: [], lead: 900, now: now).map(\.id), ["a"], "14 min is inside a 15 min lead")
        eq(MeetingDiff.nextDue([wide], fired: [], lead: 900, now: now.addingTimeInterval(-3600)),
           wide.start.addingTimeInterval(-900), "a wider lead moves the next heads-up")
    }

    do {
        let m = meeting("a", in: 10)
        eq(MeetingDiff.dueKey(m), "meeting:\(MeetingDiff.shortId("a")):\(Int(m.start.timeIntervalSince1970))", "the key names the meeting and its start")
        let started = MeetingDiff.startNotice(m)
        eq(started.key, MeetingDiff.soonNotice(m, now: now).key, "the start alert replaces the heads-up")
        eq(started.severity, .alert, "start alert severity")
        eq(started.title, "Standup is starting now", "start alert title")
    }

    do {
        let m = meeting("a", in: 0)
        let key = MeetingDiff.dueKey(m)
        check(MeetingDiff.startDue([m], fired: [], started: [], now: now).isEmpty, "never warned, so no alert")
        eq(MeetingDiff.startDue([m], fired: [key], started: [], now: now).map(\.id), ["a"], "start alert due")
        check(MeetingDiff.startDue([m], fired: [key], started: [key], now: now).isEmpty, "start alert fires once")
        check(MeetingDiff.startDue([m], fired: [key], started: [], now: now.addingTimeInterval(-1)).isEmpty, "not before the start")
        check(MeetingDiff.startDue([m], fired: [key], started: [], now: now.addingTimeInterval(MeetingDiff.reminderTail)).isEmpty,
              "not after the tail")
    }

    do {
        let m = meeting("a", in: 5)
        let key = MeetingDiff.dueKey(m)
        check(MeetingDiff.nextStartAlert([m], fired: [], started: [], now: now) == nil, "no alert without a heads-up")
        eq(MeetingDiff.nextStartAlert([m], fired: [key], started: [], now: now), m.start, "next start alert")
        check(MeetingDiff.nextStartAlert([m], fired: [key], started: [key], now: now) == nil, "none once started")
    }

    do {
        check(meeting("a").link.hasPrefix("ical://ekevent/a"), "the link falls back to the calendar event")
        eq(meeting("a", join: "https://zoom.us/j/1").link, "https://zoom.us/j/1", "the join link wins")
        eq(MeetingDiff.joinUrl(in: [nil, "", "Join: https://meet.google.com/abc-defg-hij?authuser=0."]),
           "https://meet.google.com/abc-defg-hij?authuser=0", "Meet link, trailing dot trimmed")
        eq(MeetingDiff.joinUrl(in: ["see https://acme.zoom.us/j/123456?pwd=x, ok"]), "https://acme.zoom.us/j/123456?pwd=x", "Zoom link")
        check(MeetingDiff.joinUrl(in: ["https://teams.microsoft.com/l/meetup-join/19%3a"]).contains("meetup-join"), "Teams link")
        check(MeetingDiff.joinUrl(in: ["https://acme.webex.com/meet/ana"]).contains("webex.com"), "Webex link")
        eq(MeetingDiff.joinUrl(in: ["https://example.com/x"]), "", "not a conferencing link")
    }

    // MARK: Notes

    do {
        var m = meeting("a")
        eq(m.notesSnippet(), "", "no notes, no snippet")
        m.notes = "<p>Agenda&nbsp;&amp; goals</p><ul><li>One</li><li>Two</li></ul>"
        eq(m.notesSnippet(), "Agenda & goals - One - Two", "snippet is one plain line")
        m.notes = String(repeating: "word ", count: 100)
        eq(m.notesSnippet(limit: 20).count, 20, "snippet is cut to the limit")
        check(m.notesSnippet(limit: 20).hasSuffix("\u{2026}"), "snippet ends in an ellipsis")
        eq(MeetingText.plain("<p>Hello&nbsp;&amp;   welcome</p><ul><li>One</li><li>Caf&#233; &#x41;</li></ul><br><br><br><br>Bye &lt;3"),
           "Hello & welcome\n- One\n- Caf\u{00E9} A\n\nBye <3", "markup and entities")
        eq(MeetingText.plain("  a \t b \r\n\r\n\r\n\r\n c  "), "a b\n\nc", "whitespace on plain notes")
    }

    // MARK: Morning summary

    do {
        func due(_ now: Date, _ s: SummarySettings = SummarySettings(), last: String? = nil) -> Bool {
            MeetingDiff.summaryDue(now: now, settings: s, lastDate: last, calendar: cal)
        }
        func next(_ now: Date, _ s: SummarySettings = SummarySettings(), last: String? = nil) -> Date? {
            MeetingDiff.nextSummaryDue(now: now, settings: s, lastDate: last, calendar: cal)
        }
        let three = [at(21, 10, 0, title: "Standup"), at(21, 11, 30, title: "Design review"), at(21, 14, 0, title: "1:1 with Sam")]
        eq(MeetingDiff.agenda(three), "10:00 Standup, 11:30 Design review, 14:00 1:1 with Sam", "agenda lists three")
        eq(MeetingDiff.agenda(three + [at(21, 15, 0, title: "A"), at(21, 16, 0, title: "B")]),
           "10:00 Standup, 11:30 Design review, 14:00 1:1 with Sam, +2 more", "agenda counts the rest")

        let meetings = [at(21, 14, 0, title: "Late"), at(21, 10, 0, title: "Early"), at(22, 9, 0, title: "Tomorrow")]
        let n = MeetingDiff.summaryNotice(meetings, now: date(21, 9), announceEmpty: false, calendar: cal)
        eq(n?.title, "Today: 2 meetings", "summary counts only today")
        eq(n?.body, "10:00 Early, 14:00 Late", "summary body in order")
        eq(n?.severity, .info, "summary severity")
        eq(n?.key, "summary:2026-10-21", "summary key is the day")
        eq(n?.expires, date(22, 0), "summary goes at midnight")
        eq(MeetingDiff.summaryNotice([at(21, 10, 0, title: "Solo")], now: date(21, 9), announceEmpty: false, calendar: cal)?.title,
           "Today: 1 meeting", "one meeting")

        let tomorrow = [at(22, 9, 0, title: "Tomorrow")]
        check(MeetingDiff.summaryNotice(tomorrow, now: date(21, 9), announceEmpty: false, calendar: cal) == nil, "empty day skipped")
        eq(MeetingDiff.summaryNotice(tomorrow, now: date(21, 9), announceEmpty: true, calendar: cal)?.title,
           "No meetings today", "empty day announced when wanted")

        check(!due(date(21, 8, 59)), "not before the set time")
        check(due(date(21, 9, 0)), "at the set time")
        check(due(date(21, 11, 59)), "caught up until noon")
        check(!due(date(21, 12, 0)), "never at noon or after")
        check(!due(date(21, 9, 0), SummarySettings(enabled: false)), "off")
        check(!due(date(21, 9, 0), SummarySettings(minutes: 10 * 60)), "a later set time waits")
        check(due(date(21, 10, 0), SummarySettings(minutes: 10 * 60)), "a later set time arrives")
        check(!due(date(21, 9, 5), last: MeetingDiff.dayKey(date(21, 9), calendar: cal)), "once per day")
        check(due(date(21, 9, 5), last: "2026-10-20"), "yesterday's does not count")
        check(!due(date(24, 9, 5)), "weekends skipped by default")
        check(due(date(24, 9, 5), SummarySettings(weekdaysOnly: false)), "weekends when asked")

        eq(next(date(21, 7)), date(21, 9), "next summary today")
        eq(next(date(21, 9, 30), last: "2026-10-21"), date(22, 9), "next summary tomorrow once sent")
        eq(next(date(21, 9, 30)), date(22, 9), "next summary tomorrow once past")
        eq(next(date(23, 12)), date(26, 9), "next summary skips the weekend")
        eq(next(date(24, 8), SummarySettings(weekdaysOnly: false)), date(24, 9), "next summary on a Saturday")
        check(next(date(21, 7), SummarySettings(enabled: false)) == nil, "no next summary when off")
    }

    // MARK: Join targets

    do {
        let code = JoinTarget.meetCode(in:)
        eq(code("https://meet.google.com/abc-defg-hij"), "abc-defg-hij", "meet code")
        eq(code("https://meet.google.com/abc-defg-hij?authuser=1&hs=122&pli=1"), "abc-defg-hij", "meet code with a query")
        eq(code("https://meet.google.com/u/2/abc-defg-hij"), "abc-defg-hij", "meet code past an account prefix")
        eq(code("https://meet.google.com/ABC-defg-hij#x"), "abc-defg-hij", "meet code lowercased")
        eq(code("https://meet.google.com/meet/emh-pjrs-fxk"), "emh-pjrs-fxk", "the /meet/ shape")
        eq(code("https://meet.google.com/u/1/meet/emh-pjrs-fxk?authuser=1"), "emh-pjrs-fxk", "the /meet/ shape with a prefix")
        check(JoinTarget.of("https://meet.google.com/emh-pjrs-fxk").matches(tab: "https://meet.google.com/meet/emh-pjrs-fxk"),
              "the in-call tab matches the invite")
        check(code("https://meet.google.com/home") == nil, "home is not a code")
        check(code("https://meet.google.com/landing") == nil, "landing is not a code")
        check(code("https://meet.google.com/") == nil, "a bare host is not a code")
        check(code("https://example.com/abc-defg-hij") == nil, "another host is not a code")

        eq(JoinTarget.zoomId(in: "https://us02web.zoom.us/j/81234567890?pwd=abc"), "81234567890", "zoom id")
        eq(JoinTarget.zoomId(in: "https://zoom.us/j/81234567890"), "81234567890", "zoom id, bare host")
        eq(JoinTarget.zoomId(in: "https://app.zoom.us/wc/81234567890/join"), "81234567890", "zoom web client id")
        check(JoinTarget.zoomId(in: "https://zoom.us/my/ana") == nil, "a personal room has no id")

        eq(JoinTarget.of("https://meet.google.com/abc-defg-hij?authuser=1"), .meet(code: "abc-defg-hij"), "target: meet")
        eq(JoinTarget.of("https://us02web.zoom.us/j/81234567890"), .zoom(id: "81234567890"), "target: zoom")
        eq(JoinTarget.of("https://zoom.us/my/ana"), .zoom(id: nil), "target: zoom room")
        eq(JoinTarget.of("https://teams.microsoft.com/l/meetup-join/19%3a"), .teams, "target: teams")
        eq(JoinTarget.of("https://acme.webex.com/meet/x"), .unsupported, "target: webex is unsupported")

        let t = JoinTarget.meet(code: "abc-defg-hij")
        check(t.matches(tab: "https://meet.google.com/abc-defg-hij?authuser=3"), "a tab matches its meeting")
        check(!t.matches(tab: "https://meet.google.com/zzz-yyyy-xxx"), "not another meeting")
        check(!t.matches(tab: "https://calendar.google.com/abc-defg-hij"), "not another host")
    }

    do {
        let t = JoinTarget.meet(code: "abc-defg-hij")
        let open = TabRead.urls(["https://meet.google.com/abc-defg-hij?authuser=1"])
        func decide(_ reads: [TabRead]) -> JoinState { JoinDecision.decide(t, reads: reads, zoomInMeeting: false, teamsWindow: false) }
        eq(decide([.urls(["https://example.com"]), open]), .joined, "an open tab is joined")
        eq(decide([.urls(["https://example.com"])]), .notJoined, "a readable browser without it is not joined")
        eq(decide([.denied]), .unknown, "an unreadable browser says nothing")
        eq(decide([.denied, .urls([])]), .notJoined, "one readable browser is enough to say not joined")
        eq(decide([]), .unknown, "no browser running says nothing")

        let z = JoinTarget.zoom(id: "81234567890")
        eq(JoinDecision.decide(z, reads: [], zoomInMeeting: true, teamsWindow: false), .joined, "zoom helper running")
        eq(JoinDecision.decide(z, reads: [], zoomInMeeting: false, teamsWindow: false), .notJoined, "zoom helper absent")
        eq(JoinDecision.decide(z, reads: [.denied], zoomInMeeting: false, teamsWindow: false), .unknown, "zoom with a denied browser")
        eq(JoinDecision.decide(z, reads: [.urls(["https://app.zoom.us/wc/81234567890/start"])], zoomInMeeting: false, teamsWindow: false),
           .joined, "zoom web client tab")
        eq(JoinDecision.decide(.unsupported, reads: [], zoomInMeeting: false, teamsWindow: false), .unknown, "unsupported")
        eq(JoinDecision.decide(.teams, reads: [], zoomInMeeting: false, teamsWindow: true), .joined, "teams window")
        eq(JoinDecision.decide(.teams, reads: [.urls([])], zoomInMeeting: false, teamsWindow: false), .notJoined, "teams without a window")
        eq(JoinDecision.decide(.teams, reads: [], zoomInMeeting: false, teamsWindow: false), .unknown, "teams unreadable")
    }

    // MARK: Join watcher

    do {
        final class Harness {
            var now: Date
            var joined: [String] = []
            let detector: FakeJoinDetector
            var watcher: JoinWatcher!
            init(now: Date, state: JoinState) {
                self.now = now
                detector = FakeJoinDetector(state)
            }
        }
        let start = now
        func reminder(_ id: String = "m", url: String? = nil) -> JoinCandidate { JoinCandidate(id: id, url: url ?? meet, start: start) }
        func harness(at offset: TimeInterval, _ state: JoinState, enabled: Bool = true) -> Harness {
            let h = Harness(now: start.addingTimeInterval(offset), state: state)
            h.watcher = JoinWatcher(detector: h.detector, clock: { [unowned h] in h.now }, enabled: { enabled },
                                    background: { $0() }, deliver: { $0() }, autoSchedule: false,
                                    onJoined: { [unowned h] in h.joined.append($0.id) })
            return h
        }

        let a = harness(at: -120, .joined)
        a.watcher.sync([reminder()])
        eq(a.joined, ["m"], "joining inside the window resolves the reminder")
        a.now = start.addingTimeInterval(-60)
        a.watcher.sync([reminder()])
        eq(a.detector.calls.count, 1, "a joined meeting is not checked again")

        let b = harness(at: -60, .notJoined)
        b.watcher.sync([reminder()])
        b.now = start.addingTimeInterval(20)
        b.watcher.poll()
        eq(b.detector.calls.count, 2, "not joined keeps polling")
        check(b.joined.isEmpty, "not joined resolves nothing")
        b.detector.state = .joined
        b.now = start.addingTimeInterval(40)
        b.watcher.poll()
        eq(b.joined, ["m"], "joining late still resolves it")

        let u = harness(at: 10, .unknown)
        u.watcher.sync([reminder()])
        check(u.joined.isEmpty, "unknown changes nothing")

        let p = harness(at: -200, .notJoined)
        p.watcher.sync([reminder()])
        for s in stride(from: -198.0, through: -186, by: 2) {
            p.now = start.addingTimeInterval(s)
            p.watcher.poll()
        }
        eq(p.detector.calls.count, 1, "polls at most every 15 seconds")
        p.now = start.addingTimeInterval(-185)
        p.watcher.poll()
        eq(p.detector.calls.count, 2, "and again after 15")

        let early = harness(at: -301, .notJoined)
        early.watcher.sync([reminder()])
        check(early.detector.calls.isEmpty, "not before the window")
        early.now = start.addingTimeInterval(-300)
        early.watcher.sync([reminder()])
        eq(early.detector.calls.count, 1, "from five minutes before")
        let late = harness(at: 299, .notJoined)
        late.watcher.sync([reminder()])
        eq(late.detector.calls.count, 1, "until five minutes after")
        late.now = start.addingTimeInterval(300)
        late.watcher.sync([reminder()])
        eq(late.detector.calls.count, 1, "not after the window")

        let none = harness(at: 0, .joined)
        none.watcher.sync([reminder("b", url: "ical://ekevent/x?method=show"), reminder("c", url: "")])
        check(none.detector.calls.isEmpty, "linkless reminders are ignored")
        let off = harness(at: 0, .joined, enabled: false)
        off.watcher.sync([reminder()])
        check(off.detector.calls.isEmpty, "the setting off never looks")
    }

    // MARK: Watcher

    do {
        let dir = NSTemporaryDirectory() + "meetings-selftest-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: dir) }
        var sub = 0
        func watcher(_ host: FakeHost, detector: JoinDetector = FakeJoinDetector(.unknown), dir: String,
                     config: MeetingsConfig, at clock: @escaping () -> Date = { now }) -> Meetings {
            let w = Meetings(host: host, clock: clock, stateDir: dir, detector: detector,
                             background: { $0() }, deliver: { $0() }, autoSchedule: false)
            w.config = config
            return w
        }
        func quiet() -> MeetingsConfig {
            var c = MeetingsConfig()
            c.summary.enabled = false
            return c
        }
        func fresh(_ host: FakeHost, detector: JoinDetector = FakeJoinDetector(.unknown), config: MeetingsConfig? = nil,
                   at clock: @escaping () -> Date = { now }) -> Meetings {
            sub += 1
            return watcher(host, detector: detector, dir: dir + "/\(sub)", config: config ?? quiet(), at: clock)
        }

        let h1 = FakeHost()
        let w1 = fresh(h1)
        w1.apply(current: [meeting("a", in: 120)], signature: "x", now: now)
        check(h1.posts.isEmpty, "the first refresh seeds without announcing")

        let h2 = FakeHost()
        let w2 = fresh(h2)
        w2.apply(current: [], signature: "x", now: now)
        w2.apply(current: [meeting("a", in: 120)], signature: "x", now: now.addingTimeInterval(60))
        eq(h2.titles, ["New meeting: Standup"], "a meeting added later is announced")

        let m = meeting("a", in: 10)
        let h3 = FakeHost()
        var t3 = now
        let w3 = fresh(h3, at: { t3 })
        w3.apply(current: [m], signature: "x", now: t3)
        eq(h3.reminders.map(\.severity), [.action], "the heads-up is an action")
        eq(h3.reminders.first?.title, "Standup starts in 10 min", "heads-up title")
        eq(h3.reminders.first?.key, MeetingDiff.dueKey(m), "heads-up key")
        t3 = m.start
        w3.apply(current: [m], signature: "x", now: t3)
        eq(h3.reminders.map(\.severity), [.alert], "the start alert replaces it under the same key")
        eq(h3.reminders.first?.title, "Standup is starting now", "start alert title")
        w3.apply(current: [m], signature: "x", now: t3.addingTimeInterval(60))
        eq(h3.posts.count, 2, "the alert fires once")
        w3.apply(current: [m], signature: "x", now: m.start.addingTimeInterval(299))
        eq(h3.reminders.count, 1, "the reminder stays until five minutes after")
        w3.apply(current: [m], signature: "x", now: m.start.addingTimeInterval(300))
        check(h3.reminders.isEmpty, "the reminder goes five minutes after the start")
        w3.apply(current: [m], signature: "x", now: m.start.addingTimeInterval(360))
        check(h3.reminders.isEmpty, "an expired reminder does not come back")
        eq(h3.retracted, [MeetingDiff.dueKey(m)], "it is retracted once")

        let h4 = FakeHost()
        fresh(h4).apply(current: [meeting("a", in: 10, join: meet)], signature: "x", now: now)
        eq(h4.reminders.first?.url, meet, "the reminder opens the meeting link")

        let j = meeting("a", in: 4, join: meet)
        let h5 = FakeHost()
        var t5 = now
        let d5 = FakeJoinDetector(.joined)
        let w5 = fresh(h5, detector: d5, at: { t5 })
        w5.apply(current: [j], signature: "x", now: t5)
        check(h5.reminders.isEmpty, "joined inside the first check clears the reminder")
        eq(d5.calls, [meet], "one check")
        t5 = j.start
        w5.apply(current: [j], signature: "x", now: t5)
        check(h5.reminders.isEmpty, "no start alert for a meeting already joined")
        eq(h5.posts.count, 1, "nothing was posted after joining")

        let h6 = FakeHost()
        var t6 = now
        let w6 = fresh(h6, detector: FakeJoinDetector(.notJoined), at: { t6 })
        w6.apply(current: [j], signature: "x", now: t6)
        t6 = j.start
        w6.apply(current: [j], signature: "x", now: t6)
        eq(h6.reminders.map(\.severity), [.alert], "not joined leaves the alert up")
        t6 = j.start.addingTimeInterval(120)
        w6.apply(current: [j], signature: "x", now: t6)
        eq(h6.reminders.map(\.severity), [.alert], "and keeps it until it expires")

        var off = quiet()
        off.detectJoin = false
        let h7 = FakeHost()
        let d7 = FakeJoinDetector(.joined)
        fresh(h7, detector: d7, config: off).apply(current: [j], signature: "x", now: now)
        check(d7.calls.isEmpty, "detection off never looks")
        eq(h7.reminders.count, 1, "and the reminder stays")

        let h8 = FakeHost()
        let w8 = fresh(h8)
        let moving = meeting("a", in: 10)
        w8.apply(current: [moving], signature: "x", now: now)
        var moved = moving
        moved.start = moving.start.addingTimeInterval(3600)
        moved.end = moving.end.addingTimeInterval(3600)
        w8.apply(current: [moved], signature: "x", now: now.addingTimeInterval(60))
        check(h8.reminders.isEmpty, "a moved meeting loses its old reminder")
        eq(h8.titles, ["Meeting changed: Standup"], "and gets a change notice")

        var five = quiet()
        five.leadMinutes = 5
        let h9 = FakeHost()
        let w9 = fresh(h9, config: five)
        w9.apply(current: [meeting("a", in: 8)], signature: "x", now: now)
        check(h9.reminders.isEmpty, "a 5 minute lead waits")
        w9.apply(current: [meeting("a", in: 8)], signature: "x", now: now.addingTimeInterval(180))
        eq(h9.reminders.first?.title, "Standup starts in 5 min", "and then fires")

        let nine = date(21, 9, 5)
        var s = MeetingsConfig()
        s.summary.weekdaysOnly = false
        let retro = at(21, 14, 0, title: "Retro")
        let h10 = FakeHost()
        let w10 = fresh(h10, config: s, at: { nine })
        w10.apply(current: [retro], signature: "x", now: nine)
        w10.apply(current: [retro], signature: "x", now: nine.addingTimeInterval(60))
        eq(h10.titles, ["Today: 1 meeting"], "the summary is one row once a day")
        eq(h10.live.values.first?.body, "14:00 Retro", "summary body")
        w10.apply(current: [retro], signature: "x", now: date(22, 0, 1))
        check(h10.live.isEmpty, "yesterday's summary is retracted at midnight")

        // A notice stays until its meeting is over, then goes.
        let h11 = FakeHost()
        let w11 = fresh(h11)
        let added = meeting("a", in: 120)
        w11.apply(current: [], signature: "x", now: now)
        w11.apply(current: [added], signature: "x", now: now.addingTimeInterval(60))
        eq(h11.live.count, 1, "an added notice is showing")
        w11.apply(current: [added], signature: "x", now: added.end)
        check(h11.live.isEmpty, "and goes when the meeting ends")

        // A restart does not announce or warn again.
        let shared = dir + "/restart"
        let h12 = FakeHost()
        watcher(h12, dir: shared, config: quiet()).apply(current: [meeting("a", in: 10)], signature: "x", now: now)
        eq(h12.posts.count, 1, "the heads-up before the restart")
        let h13 = FakeHost()
        watcher(h13, dir: shared, config: quiet()).apply(current: [meeting("a", in: 10)], signature: "x", now: now.addingTimeInterval(30))
        check(h13.posts.isEmpty && h13.retracted.isEmpty, "a restart says nothing again")
        let saved = FileManager.default.contents(atPath: shared + "/state.json").flatMap { String(data: $0, encoding: .utf8) } ?? ""
        check(!saved.isEmpty && !saved.contains("notes"), "the saved state has no notes")

        // The tab.
        let base = date(21, 12)
        func row(_ id: String, _ hour: Int, _ minute: Int, join: String = "", notes: String? = nil) -> Meeting {
            var r = at(21, hour, minute, title: id)
            r.joinUrl = join
            r.notes = notes
            return r
        }
        let day = [row("done", 9, 0), row("going", 11, 45, join: meet, notes: "<p>Agenda</p>"), row("next", 14, 0)]
        let h14 = FakeHost()
        let w14 = fresh(h14, at: { base })
        w14.access = .granted
        w14.apply(current: day, signature: "x", now: base)
        let doc = h14.documents.last ?? [:]
        let rows = doc["rows"] as? [[String: Any]] ?? []
        eq(doc["state"] as? String, "ok", "the tab is ok")
        eq(rows.map { $0["title"] as? String ?? "" }, ["going", "next"], "the tab lists what is left, in order")
        eq(rows.first?["value"] as? String, "Now", "the meeting in progress is marked")
        eq(rows.first?["lead"] as? String, "11:45", "a row leads with its start")
        eq(rows.first?["footnote"] as? String, "Agenda", "a row carries its notes")
        check((rows.first?["tooltip"] as? String ?? "").hasPrefix("Calendar: "), "a row's tooltip names its calendar")
        check((rows.first?["tooltip"] as? String ?? "").hasSuffix("\n\nAgenda"), "a row's tooltip carries its description")
        eq((doc["actions"] as? [[String: Any]])?.first?["key"] as? String, "r", "R refreshes the tab")
        let long = Meeting(id: "l", itemId: "l", title: "L", start: base, end: base, location: "", organizer: "", joinUrl: "",
                           calendar: "Work", created: nil, notes: String(repeating: "word ", count: 600))
        eq(TodayRows.tooltip(long).count, TodayRows.tooltipLimit, "a tooltip fits the host's cap")
        eq((rows.first?["actions"] as? [[String: Any]])?.first?["id"] as? String, "join", "a meeting with a link joins")
        eq((rows.last?["actions"] as? [[String: Any]])?.first?["id"] as? String, "open", "one without opens the event")
        eq((rows.first?["actions"] as? [[String: Any]])?.first?["key"] as? String, "return", "return is the key")
        eq((doc["header"] as? [String: Any])?["trailing"] as? String, "2 left", "the header counts what is left")

        let going = day[1], next = day[2]
        w14.press(id: "join", row: going.id)
        w14.press(id: "open", row: next.id)
        w14.press(id: "join", row: "unknown")
        w14.press(id: "other", row: going.id)
        eq(h14.opened.map(\.absoluteString), [meet, next.calendarUrl], "a press opens the link of its row only")
        w14.press(id: "open", row: day[0].id)
        eq(h14.opened.count, 2, "a meeting that is over has no row to press")

        let evening = date(21, 18)
        func state(_ ms: [Meeting], _ when: Date, _ access: CalendarAccess = .granted) -> (String?, String?) {
            let d = TodayRows.document(meetings: ms, now: when, access: access)
            return (d["state"] as? String, d["message"] as? String)
        }
        check(state(day, evening) == ("empty", "No more meetings today"), "all over for the day")
        check(state([], base) == ("empty", "No meetings today"), "nothing today")
        eq(state([], base, .denied).0, "error", "denied is an error")
        eq(state([], base, .notDetermined).0, "empty", "waiting for access")
        eq(TodayRows.phase(meeting("a", in: -60), now: now), .past, "phase: past")
        eq(TodayRows.phase(meeting("b", in: -10), now: now), .now, "phase: now")
        eq(TodayRows.phase(meeting("c", in: 30), now: now), .upcoming, "phase: upcoming")
    }

    // MARK: Configuration

    do {
        let d = MeetingsConfig(values: [:])
        check(d == MeetingsConfig(), "no keys means the defaults")
        eq(d.leadMinutes, 10, "default lead")
        check(d.summary.enabled && d.summary.weekdaysOnly && !d.summary.announceEmpty && d.detectJoin, "default toggles")
        eq(d.summary.minutes, 9 * 60, "default summary time")
        check(d.calendars.isEmpty, "all calendars by default")

        let c = MeetingsConfig(values: [
            MeetingsConfig.leadKey: "15", MeetingsConfig.summaryKey: "false", MeetingsConfig.summaryTimeKey: "08:30",
            MeetingsConfig.weekdaysOnlyKey: "false", MeetingsConfig.summaryEmptyKey: "true", MeetingsConfig.joinKey: "false",
            MeetingsConfig.calendarsKey: " id-1 , ID-2,, ",
        ])
        eq(c.leadMinutes, 15, "lead")
        check(!c.summary.enabled && !c.summary.weekdaysOnly && c.summary.announceEmpty && !c.detectJoin, "toggles")
        eq(c.summary.minutes, 8 * 60 + 30, "summary time")
        eq(c.calendars, ["id-1", "ID-2"], "calendar list")

        let odd = MeetingsConfig(values: [MeetingsConfig.leadKey: "7", MeetingsConfig.summaryTimeKey: "11:00", MeetingsConfig.joinKey: "maybe"])
        eq(odd.leadMinutes, 10, "a lead that is not offered falls back")
        eq(odd.summary.minutes, 9 * 60, "a time that is not offered falls back")
        check(odd.detectJoin, "a toggle that is neither falls back")

        let cals = [CalendarInfo(id: "i1", title: "Work", source: "iCloud"), CalendarInfo(id: "i2", title: "Home", source: "iCloud")]
        eq(CalendarFilter.select(cals, wanted: []), cals, "no selection watches all")
        eq(CalendarFilter.select(cals, wanted: ["i2"]).map(\.id), ["i2"], "by identifier")
        eq(CalendarFilter.select(cals, wanted: ["i2", "gone"]).map(\.id), ["i2"], "a gone calendar is ignored")
        eq(CalendarFilter.select(cals, wanted: ["gone"]), cals, "only gone calendars watch all")
        eq(CalendarFilter.select(cals, wanted: ["work"]), cals, "a name is not an identifier")
    }

    // MARK: Calendar choices

    do {
        let sep = " \u{00B7} "
        let opts = CalendarChoices.options([
            CalendarInfo(id: "b", title: "Work", source: "iCloud"),
            CalendarInfo(id: "a", title: "Home", source: "iCloud"),
            CalendarInfo(id: "c", title: "Team", source: "Google"),
        ])
        eq(opts.map { $0["value"] ?? "" }, ["c", "a", "b"], "options sort by source, then title")
        eq(opts.first?["label"], "Team" + sep + "Google", "label is title and source")

        let odd = CalendarChoices.options([
            CalendarInfo(id: "ok", title: "  Line\nbreak\u{0007}  ", source: ""),
            CalendarInfo(id: "has,comma", title: "A", source: "S"),
            CalendarInfo(id: " padded", title: "B", source: "S"),
            CalendarInfo(id: "bad\nid", title: "C", source: "S"),
            CalendarInfo(id: "", title: "D", source: "S"),
            CalendarInfo(id: String(repeating: "x", count: 257), title: "E", source: "S"),
            CalendarInfo(id: "empty", title: "", source: ""),
            CalendarInfo(id: "long", title: String(repeating: "t", count: 400), source: "S"),
        ])
        eq(odd.map { $0["value"] ?? "" }.sorted(), ["empty", "long", "ok"], "calendars that can't be offered are skipped")
        eq(odd.first { $0["value"] == "ok" }?["label"], "Line break", "control characters become spaces")
        eq(odd.first { $0["value"] == "empty" }?["label"], "(no title)", "an untitled calendar still has a label")
        eq(odd.first { $0["value"] == "long" }?["label"]?.unicodeScalars.count, CalendarChoices.maxLength, "a long label is cut")
        let valid = odd.allSatisfy { o in
            [o["value"] ?? "", o["label"] ?? ""].allSatisfy { text in
                !text.isEmpty && text.count <= CalendarChoices.maxLength && text == text.trimmingCharacters(in: .whitespacesAndNewlines)
                    && !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) })
            }
        }
        check(valid, "every option meets the host's rule")

        let many = (0..<100).map { CalendarInfo(id: "id\($0)", title: "Cal \($0)", source: "S") }
        eq(CalendarChoices.options(many).count, CalendarChoices.maxOptions, "options are capped")

        let message = CalendarChoices.message(opts)
        let decoded = Out.line(message).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        check(decoded?["type"] as? String == "choices" && decoded?["key"] as? String == MeetingsConfig.calendarsKey, "choices message for the calendars key")
        check((Out.line(CalendarChoices.message(CalendarChoices.options(many))) ?? Data()).count < Out.maxLineBytes, "choices line under 64 KB")

        let host = FakeHost()
        let w = Meetings(host: host, stateDir: NSTemporaryDirectory() + "meetings-selftest-choices-" + UUID().uuidString, detector: FakeJoinDetector(.unknown), autoSchedule: false)
        let list = [CalendarInfo(id: "a", title: "Home", source: "iCloud")]
        w.offer(list)
        w.offer(list)
        eq(host.choiceMessages.count, 1, "an unchanged list is sent once")
        w.offer(list + [CalendarInfo(id: "b", title: "Work", source: "iCloud")])
        eq(host.choiceMessages.count, 2, "a changed list is sent again")
    }

    // MARK: Output

    do {
        let long = MeetingNotice(kind: "k", severity: .alert, title: String(repeating: "x", count: 5000),
                                 body: String(repeating: "y", count: 5000), url: meet, key: "k")
        check((Out.line(["type": "feed", "event": long.feedEvent()]) ?? Data()).count < Out.maxLineBytes, "feed line over 64 KB")
        let crowd = (0..<500).map { i -> Meeting in
            var r = at(21, 13, 0, title: String(repeating: "t", count: 300) + "\(i)")
            r.notes = String(repeating: "n", count: 400)
            return Meeting(id: "m\(i)", itemId: r.itemId, title: r.title, start: r.start, end: r.end, location: "", organizer: "",
                           joinUrl: meet, calendar: "Work", notes: r.notes)
        }
        let doc = TodayRows.document(meetings: crowd, now: date(21, 12), access: .granted)
        check(!(Out.line(["type": "document", "document": doc]) ?? Data()).isEmpty, "a crowded day still encodes")
    }

    do { // every feed key passes the host's rule, for EventKit-shaped ids
        let ek = "A9609CBF-15A7-43D7-A1B2-0123456789AB:040000008200E00074C5B7101A82E008@1800003600"
        let m = meeting(ek)
        let keys = [MeetingDiff.dueKey(m), MeetingDiff.changeKey(m),
                    MeetingDiff.summaryNotice([m], now: now, announceEmpty: true)?.key ?? ""]
        for key in keys { check(MeetingDiff.isFeedKey(key), "feed key \(key) fits the host's rule") }
        eq(MeetingDiff.shortId(ek), MeetingDiff.shortId(ek), "the short id is stable")
        check(MeetingDiff.shortId(ek) != MeetingDiff.shortId(ek + "x"), "different ids get different short ids")
    }

    print(failures == 0 ? "meetings self-test: ok" : "meetings self-test: \(failures) failed")
    return failures == 0 ? 0 : 1
}

// MARK: - Main

if CommandLine.arguments.dropFirst().first == "--self-test" {
    exit(selfTest())
}

let meetings = Meetings(host: StdoutHost())
readHost(meetings)
RunLoop.main.run()
