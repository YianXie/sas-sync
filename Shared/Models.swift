// Shared data models for SAS Sync (macOS app in Sources/, iPhone app in iOS/).
// These mirror the JSON printed by the backend CLIs in ~/.hermes/scripts and served by sas_server.py.

import Foundation

struct Bulletin: Codable, Identifiable, Hashable {
    let id: String
    let subject: String
    let received: String
    let stamp: String
    let summarized: Bool
    let has_page: Bool
    let page: String

    var date: Date? { Fmt.ymd.date(from: stamp) }
    var title: String {
        guard let d = date else { return subject }
        let f = DateFormatter(); f.dateFormat = "EEE, MMM d"
        return f.string(from: d)
    }
}

struct SchoolTask: Codable, Identifiable, Hashable {
    let id: String
    let list: String
    let title: String
    let due: String
    let when: String
    let course: String
    let link: String
    let notes: String
    let completed: Bool
    let toddle: Bool

    var dueDate: Date? { due.isEmpty ? nil : Fmt.ymd.date(from: due) }
}

struct LastPublish: Codable, Equatable { let stamp: String?; let title: String?; let time: Double? }

struct ENewsIssue: Codable, Identifiable, Hashable {
    let id: String          // issue date, YYYY-MM-DD
    let stamp: String
    let title: String
    let summarized: Bool
    let has_page: Bool
    let page: String        // rendered summary
    let raw: String         // archived copy of the eNews page
    let live: Bool          // currently at sas.edu.sg/enews

    var tag: String { "enews:" + id }
    var shortTitle: String {
        guard let d = Fmt.ymd.date(from: stamp) else { return title }
        let f = DateFormatter(); f.dateFormat = "EEE, MMM d"
        return f.string(from: d)
    }
}

struct ENewsList: Codable { let issues: [ENewsIssue]; let error: String?; let url: String? }

struct ENewsStatus: Codable {
    var regen_pending: Bool = false
    var regen_id: String?
    var last_publish: LastPublish?
}

struct JobInfo: Codable {
    var found: Bool = false
    var enabled: Bool = false
    var next_run: String?
    var last_run: String?
    var last_status: String?
}

struct PauseInfo: Codable {
    var paused: Bool = false
    var since: Double?
    var until: Double?      // epoch seconds; nil = until resumed by hand
    var jobs: [String]?     // jobs that were on when the pause started

    var untilText: String {
        guard let until else { return "until you resume" }
        let f = DateFormatter(); f.dateFormat = "EEE MMM d, h:mm a"
        return "until " + f.string(from: Date(timeIntervalSince1970: until))
    }
}

struct StatusInfo: Codable {
    var signed_in: Bool = false
    var offline: Bool = false
    var email: String?
    var error: String?
    var regen_pending: Bool = false
    var regen_id: String?
    var last_publish: LastPublish?
    var jobs: [String: JobInfo]?

    var pause: PauseInfo?

    var paused: Bool { pause?.paused ?? false }
    func job(_ k: String) -> JobInfo { jobs?[k] ?? JobInfo() }
    /// While everything is paused, the per-job switches show what will come back on resume.
    func jobOn(_ k: String) -> Bool { paused ? (pause?.jobs ?? []).contains(k) : job(k).enabled }
}

struct SyncInfo: Codable {
    let time: Double?
    let ok: Bool?
    let added: [[String]]?
    let updated: [[String]]?
    let error: String?
}

struct TasksStatus: Codable {
    var signed_in: Bool = false
    var offline: Bool = false
    var error: String?
    var last_sync: SyncInfo?
}

struct Config: Codable, Equatable {
    var for_you = true
    var for_you_max = 6
    var deadline_window_days = 3
    var star_deadlines_only_if_relevant = true
    var college_list_only = false
    var also_new = true
    var everything_else = true
    var notifications = true
    var post_to_chat = true
    var extra_instructions = ""
    var tasks_notifications = true
    var tasks_lookahead_days = 28
    var enews_notifications = true
    var enews_post_to_chat = false
    var enews_include_other_divisions = false
    var enews_extra_instructions = ""

    init() {}
    // Tolerant decoding: missing keys fall back to defaults.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Config()
        func v<T: Decodable>(_ k: CodingKeys, _ def: T) -> T { (try? c.decode(T.self, forKey: k)) ?? def }
        for_you = v(.for_you, d.for_you)
        for_you_max = v(.for_you_max, d.for_you_max)
        deadline_window_days = v(.deadline_window_days, d.deadline_window_days)
        star_deadlines_only_if_relevant = v(.star_deadlines_only_if_relevant, d.star_deadlines_only_if_relevant)
        college_list_only = v(.college_list_only, d.college_list_only)
        also_new = v(.also_new, d.also_new)
        everything_else = v(.everything_else, d.everything_else)
        notifications = v(.notifications, d.notifications)
        post_to_chat = v(.post_to_chat, d.post_to_chat)
        extra_instructions = v(.extra_instructions, d.extra_instructions)
        tasks_notifications = v(.tasks_notifications, d.tasks_notifications)
        tasks_lookahead_days = v(.tasks_lookahead_days, d.tasks_lookahead_days)
        enews_notifications = v(.enews_notifications, d.enews_notifications)
        enews_post_to_chat = v(.enews_post_to_chat, d.enews_post_to_chat)
        enews_include_other_divisions = v(.enews_include_other_divisions, d.enews_include_other_divisions)
        enews_extra_instructions = v(.enews_extra_instructions, d.enews_extra_instructions)
    }
}

enum Fmt {
    static let ymd: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.locale = Locale(identifier: "en_US_POSIX"); return f
    }()
    static func relative(_ ts: Double?) -> String {
        guard let ts else { return "never" }
        let r = RelativeDateTimeFormatter(); r.unitsStyle = .full
        return r.localizedString(for: Date(timeIntervalSince1970: ts), relativeTo: Date())
    }
    static func iso(_ s: String) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let d = f.date(from: s) ?? { f.formatOptions = [.withInternetDateTime]; return f.date(from: s) }()
        guard let d else { return s }
        let o = DateFormatter(); o.dateFormat = "EEE MMM d, h:mm a"
        return o.string(from: d)
    }
}

struct OKResult: Codable { let ok: Bool; let output: String? }
