//
//  CronJobDraft.swift
//  Conduit
//
//  What the scheduled-job editor holds while a job is created or changed
//  (#819): its name, prompt, delivery and a schedule in the shapes people
//  pick ("8:00 on weekdays", "every 2 hours", "once on Friday at 9:00"),
//  turned into a string Hermes' parse_schedule reads. Also the server's
//  blueprint catalog and delivery targets the editor offers.
//

import Foundation

/// A schedule as the editor shows it. `scheduleString` is what Hermes is
/// sent: a cron expression, "every 30m", an ISO timestamp, or the text as
/// typed.
struct CronScheduleDraft: Equatable {
    enum Mode: String, CaseIterable, Identifiable {
        /// A time of day on chosen days of the week.
        case time
        /// Every N minutes, hours or days.
        case interval
        /// One run at a date and time.
        case once
        /// Any other schedule Hermes reads, typed as is.
        case custom

        var id: String { rawValue }
    }

    enum IntervalUnit: String, CaseIterable, Identifiable {
        case minutes, hours, days

        var id: String { rawValue }
        var minutes: Int {
            switch self {
            case .minutes: 1
            case .hours: 60
            case .days: 1_440
            }
        }
        /// parse_duration's suffix.
        fileprivate var suffix: String {
            switch self {
            case .minutes: "m"
            case .hours: "h"
            case .days: "d"
            }
        }
    }

    var mode: Mode = .time
    /// The schedule's wall clock: the profile zone Hermes runs schedules in.
    var hour = 8
    var minute = 0
    /// Days of the week, Sunday as 0; all seven is every day.
    var days: Set<Int> = Set(0...6)
    var intervalValue = 1
    var intervalUnit: IntervalUnit = .hours
    var runAt = Date().addingTimeInterval(60 * 60)
    var custom = ""

    static let everyDay: Set<Int> = Set(0...6)
    static let weekdays: Set<Int> = Set(1...5)
    static let weekends: Set<Int> = [0, 6]

    /// The interval's stepper bounds; a typed number is clamped into them.
    static let intervalRange = 1...999

    /// A typed interval as a number: digits only, clamped into
    /// intervalRange (0 reads as 1, 5000 as 999). Nil while no digit is
    /// typed, as when the field is cleared to type afresh.
    static func typedInterval(_ text: String) -> Int? {
        let digits = intervalDigits(text)
        guard !digits.isEmpty else { return nil }
        let significant = digits.drop { $0 == "0" }
        let width = String(intervalRange.upperBound).count
        guard significant.count <= width, let number = Int(significant) else {
            return significant.isEmpty ? intervalRange.lowerBound : intervalRange.upperBound
        }
        return min(max(number, intervalRange.lowerBound), intervalRange.upperBound)
    }

    /// A typed interval's digits, in ASCII: a localized number pad's
    /// digits (Arabic-Indic, say) are read as theirs, anything else dropped.
    static func intervalDigits(_ text: String) -> String {
        String(text.compactMap { character -> Character? in
            guard character.isNumber, let digit = character.wholeNumberValue, (0...9).contains(digit) else { return nil }
            return Character(String(digit))
        })
    }

    init() {}

    /// A job's schedule in the editor's shapes; anything else is kept as
    /// custom text so saving unchanged leaves it alone.
    init(schedule: CronSchedule?, display: String?) {
        let kind = schedule?.kind?.lowercased()
        if kind == "interval", let minutes = schedule?.minutes, minutes > 0 {
            mode = .interval
            if minutes % IntervalUnit.days.minutes == 0 {
                intervalUnit = .days
            } else if minutes % IntervalUnit.hours.minutes == 0 {
                intervalUnit = .hours
            } else {
                intervalUnit = .minutes
            }
            intervalValue = minutes / intervalUnit.minutes
            return
        }
        if kind == "once", let raw = schedule?.runAt, let date = CronScheduleText.parseDate(raw) {
            mode = .once
            runAt = date
            return
        }
        let expression = schedule?.expr ?? schedule?.display ?? display ?? ""
        if let parsed = Self.timeOfDay(expression) {
            mode = .time
            (hour, minute, days) = parsed
            return
        }
        mode = .custom
        custom = expression
    }

    /// "M H * * D" with a plain minute and hour, as (hour, minute, days).
    static func timeOfDay(_ expression: String) -> (Int, Int, Set<Int>)? {
        let fields = expression.split(whereSeparator: \.isWhitespace).map(String.init)
        guard fields.count == 5, fields[2] == "*", fields[3] == "*",
              let minute = Int(fields[0]), (0...59).contains(minute),
              let hour = Int(fields[1]), (0...23).contains(hour) else { return nil }
        if fields[4] == "*" { return (hour, minute, everyDay) }
        guard let days = CronScheduleText.weekdays(fields[4]) else { return nil }
        return (hour, minute, days)
    }

    /// The day-of-week field: "*", "1-5", or a list.
    private var dayOfWeekField: String {
        if days == Self.everyDay { return "*" }
        if days == Self.weekdays { return "1-5" }
        return days.sorted().map(String.init).joined(separator: ",")
    }

    private static let runAtFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = .current
        return formatter
    }()

    /// What Hermes is sent, or nil while the draft isn't a schedule yet (no
    /// day picked, no interval, nothing typed).
    var scheduleString: String? {
        switch mode {
        case .time:
            guard !days.isEmpty else { return nil }
            return "\(minute) \(hour) * * \(dayOfWeekField)"
        case .interval:
            guard intervalValue > 0 else { return nil }
            return "every \(intervalValue)\(intervalUnit.suffix)"
        case .once:
            // An instant with this iPhone's offset, so the profile's zone
            // doesn't move it.
            var seconds = runAt.timeIntervalSinceReferenceDate
            seconds -= seconds.truncatingRemainder(dividingBy: 60)
            return Self.runAtFormatter.string(from: Date(timeIntervalSinceReferenceDate: seconds))
        case .custom:
            let text = custom.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }
    }

    /// The draft as Hermes would parse it, for the plain-words preview.
    var previewSchedule: CronSchedule? {
        guard let text = scheduleString else { return nil }
        switch mode {
        case .time, .custom: return CronSchedule(expr: text, kind: "cron")
        case .interval: return CronSchedule(kind: "interval", minutes: intervalValue * intervalUnit.minutes)
        case .once: return CronSchedule(kind: "once", runAt: text)
        }
    }
}

/// The editor's script-and-run section: an agent with no monitor, a pre-run
/// script, or a URL checked first.
enum CronMonitorMode: String, CaseIterable, Identifiable {
    case none, script, url

    var id: String { rawValue }
}

/// The editor's whole form: a new job's POST body, or only the fields that
/// changed for an edit's PUT, so whatever the form doesn't show stays as it
/// is. The advanced fields Hermes' create doesn't take (reasoning and the
/// monitor) follow as one edit once the job exists.
struct CronJobDraft: Equatable {
    var name = ""
    var prompt = ""
    var schedule = CronScheduleDraft()
    var deliver = "local"
    /// A pre-run script under Hermes' scripts folder. Its output joins the
    /// prompt, or with `no_agent` is the whole message.
    var script = ""
    /// A job that runs no agent has no prompt or model to pin.
    var runsAgent = true
    /// The skills loaded before the prompt runs.
    var skills: [String] = []
    /// Each run sees the job's own previous output (`context_from`'s "self").
    var continuity = false
    /// Other jobs whose latest output joins this run; "self" is the
    /// continuity toggle above, never a ref of its own here.
    var contextFrom: [String] = []
    var monitorMode: CronMonitorMode = .none
    var monitorScript = ""
    var monitorURL = ""
    /// The job's model as a picker tag (VoiceJobModelSettingsSection.tag),
    /// empty for the profile's.
    var modelTag = ""
    /// The job's reasoning level, empty for the profile's.
    var reasoning = ""

    init() {}

    init(job: CronJob) {
        name = job.name ?? ""
        prompt = job.prompt ?? ""
        schedule = CronScheduleDraft(schedule: job.schedule, display: job.scheduleDisplay)
        deliver = job.deliver.flatMap { $0.isEmpty ? nil : $0 } ?? "local"
        script = job.script ?? ""
        runsAgent = job.noAgent != true
        skills = job.attachedSkills
        let refs = job.contextFrom ?? []
        contextFrom = refs.filter { $0.caseInsensitiveCompare("self") != .orderedSame }
        continuity = refs.contains { $0.caseInsensitiveCompare("self") == .orderedSame }
        monitorScript = job.monitorScript ?? ""
        monitorURL = job.monitorURL ?? ""
        if runsAgent, !Self.trimmed(monitorScript).isEmpty {
            monitorMode = .script
        } else if runsAgent, !Self.trimmed(monitorURL).isEmpty {
            monitorMode = .url
        } else {
            monitorMode = .none
        }
        modelTag = job.modelTag
        reasoning = job.pinnedReasoningEffort ?? ""
    }

    private static func trimmed(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedName: String { Self.trimmed(name) }
    private var trimmedPrompt: String { Self.trimmed(prompt) }
    private var trimmedScript: String { Self.trimmed(script) }
    private var trimmedMonitorScript: String { Self.trimmed(monitorScript) }
    private var trimmedMonitorURL: String { Self.trimmed(monitorURL) }

    var canSave: Bool {
        guard schedule.scheduleString != nil else { return false }
        if !runsAgent { return !trimmedScript.isEmpty }
        return !trimmedPrompt.isEmpty || !trimmedScript.isEmpty || !skills.isEmpty
    }

    /// What the continuity toggle turns into: Hermes stores it as the
    /// reserved "self" entry, besides any job whose output already joins.
    private var savedContextFrom: [String] {
        continuity ? contextFrom + ["self"] : contextFrom
    }

    /// The monitor as Hermes stores it: one source, empty when off, and none
    /// for a script-only job (Hermes refuses that pairing).
    private var savedMonitor: (script: String, url: String) {
        guard runsAgent else { return ("", "") }
        switch monitorMode {
        case .none: return ("", "")
        case .script: return (trimmedMonitorScript, "")
        case .url: return ("", trimmedMonitorURL)
        }
    }

    /// What Hermes' create cannot take yet: a new job's reasoning and its
    /// monitor, saved as one edit after the job exists.
    var createFollowUpUpdates: [String: Any]? {
        var updates: [String: Any] = [:]
        if runsAgent, !reasoning.isEmpty { updates["reasoning_effort"] = reasoning }
        let monitor = savedMonitor
        if !monitor.script.isEmpty { updates["monitor_script"] = monitor.script }
        if !monitor.url.isEmpty { updates["monitor_url"] = monitor.url }
        return updates.isEmpty ? nil : updates
    }

    /// POST /api/cron/jobs.
    var createBody: [String: Any]? {
        guard canSave, let scheduleString = schedule.scheduleString else { return nil }
        var body: [String: Any] = [
            "name": trimmedName,
            "prompt": trimmedPrompt,
            "schedule": scheduleString,
            "deliver": deliver
        ]
        if !modelTag.isEmpty { body.merge(modelFields) { _, model in model } }
        if !trimmedScript.isEmpty { body["script"] = trimmedScript }
        if !runsAgent { body["no_agent"] = true }
        if !skills.isEmpty { body["skills"] = skills }
        if !savedContextFrom.isEmpty { body["context_from"] = savedContextFrom }
        return body
    }

    /// The model's fields. The profile's clears the job's model, provider
    /// and endpoint; a pick names its provider, and clears an endpoint kept
    /// for the one before, which the provider's own would otherwise lose to.
    private var modelFields: [String: Any] {
        guard !modelTag.isEmpty else { return ["model": "", "provider": "", "base_url": ""] }
        let pick = VoiceJobModelSettingsSection.parse(modelTag)
        return ["model": pick.model, "provider": pick.provider ?? "", "base_url": ""]
    }

    /// PUT /api/cron/jobs/<id>'s `updates`: what differs from `original`.
    func updates(from original: CronJobDraft) -> [String: Any] {
        var updates: [String: Any] = [:]
        if trimmedName != original.trimmedName { updates["name"] = trimmedName }
        if trimmedPrompt != original.trimmedPrompt { updates["prompt"] = trimmedPrompt }
        if let scheduleString = schedule.scheduleString, scheduleString != original.schedule.scheduleString {
            updates["schedule"] = scheduleString
        }
        if deliver != original.deliver { updates["deliver"] = deliver }
        if modelTag != original.modelTag { updates.merge(modelFields) { _, model in model } }
        // Empty clears it: the profile's reasoning again.
        if reasoning != original.reasoning { updates["reasoning_effort"] = reasoning }
        if trimmedScript != Self.trimmed(original.script) { updates["script"] = trimmedScript }
        if runsAgent != original.runsAgent { updates["no_agent"] = !runsAgent }
        if skills != original.skills { updates["skills"] = skills }
        if savedContextFrom != original.savedContextFrom { updates["context_from"] = savedContextFrom }
        let monitor = savedMonitor, originalMonitor = original.savedMonitor
        if monitor != originalMonitor {
            updates["monitor_script"] = monitor.script
            updates["monitor_url"] = monitor.url
        }
        return updates
    }
}

extension CronJob {
    private static func text(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    /// The job's attached skills in Hermes' order, dropping blanks and
    /// repeats a hand-edited record could hold.
    var attachedSkills: [String] {
        var seen = Set<String>()
        return (skills ?? []).compactMap(Self.text).filter { seen.insert($0).inserted }
    }

    /// The job's model as a picker tag, empty when it runs on the
    /// profile's. A provider without a model is that provider's default.
    var modelTag: String {
        let model = Self.text(model), provider = Self.text(provider)
        guard model != nil || provider != nil else { return "" }
        return VoiceJobModelSettingsSection.tag(provider: provider, model: model ?? "")
    }

    /// The job's own reasoning level, nil when it follows the profile's.
    var pinnedReasoningEffort: String? { Self.text(reasoningEffort)?.lowercased() }

    /// Whether the job runs on a model or reasoning of its own.
    var pinsModel: Bool { !modelTag.isEmpty || pinnedReasoningEffort != nil }

    /// What the job runs on, in the words of the Model page's row: the
    /// model and its reasoning ("Claude Sonnet · High"), or "Profile
    /// default". Nil for a job that runs no agent.
    func modelSummary(in providers: [ProviderInfo], withProvider: Bool = false, hiding visibility: ModelVisibility = ModelVisibility()) -> String? {
        guard noAgent != true else { return nil }
        let choice = TaggedModelChoice(defaultTag: "", selection: modelTag)
        let reasoning = pinnedReasoningEffort.map(ReasoningEffortLevel.displayTitle(for:))
        let lines = choice.lines(in: providers, defaultTitle: AppLocalization.string("Profile default"), hiding: visibility)
        var parts = [lines.value]
        if withProvider, let provider = lines.detail { parts.append(provider) }
        if let reasoning { parts.append(reasoning) }
        return parts.joined(separator: " · ")
    }
}

/// Where a job's output goes: `local` (saved only) or a connected
/// platform's home channel.
struct CronDeliveryTarget: Identifiable, Equatable {
    let id: String
    let name: String
    /// False when the platform has no home channel to deliver to yet.
    let homeTargetSet: Bool

    init(id: String, name: String, homeTargetSet: Bool = true) {
        self.id = id
        self.name = name
        self.homeTargetSet = homeTargetSet
    }

    init?(_ value: Any) {
        guard let dict = value as? [String: Any], let id = dict["id"] as? String, !id.isEmpty else { return nil }
        self.id = id
        name = (dict["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id
        homeTargetSet = dict["home_target_set"] as? Bool ?? true
    }

    /// Hermes' `inbox` target (Hermes 1.0): a run's own session filed into
    /// the profile's Inbox.
    static let inboxID = "inbox"

    /// The targets with the Inbox after `local`, on a Hermes that has the
    /// Inbox: its `/api/cron/delivery-targets` lists platforms and Bot Chats
    /// only, though `deliver: inbox` is a target like them.
    static func withInbox(_ targets: [CronDeliveryTarget], available: Bool) -> [CronDeliveryTarget] {
        guard available, !targets.contains(where: { $0.id == inboxID }) else { return targets }
        var listed = targets
        let after = listed.firstIndex { $0.id == "local" }.map { $0 + 1 } ?? listed.count
        listed.insert(CronDeliveryTarget(id: inboxID, name: inboxID), at: after)
        return listed
    }

    /// The choices for a picker: the targets Hermes lists, with the job's
    /// current one kept when Hermes doesn't list it ("origin", a chat id).
    /// A script-only job isn't offered the Inbox: it writes no run session
    /// for Hermes to file, so every run's delivery would fail.
    static func choices(_ targets: [CronDeliveryTarget], keeping current: String, runsAgent: Bool = true) -> [CronDeliveryTarget] {
        var listed = targets.isEmpty ? [CronDeliveryTarget(id: "local", name: "local")] : targets
        if !runsAgent { listed.removeAll { $0.id == inboxID && $0.id != current } }
        if current.isEmpty || listed.contains(where: { $0.id == current }) { return listed }
        return listed + [CronDeliveryTarget(id: current, name: current)]
    }

    /// A job's `deliver` once it runs a script only: the Inbox can't take
    /// it, so it's saved only, as Hermes' own default is.
    /// `deliver` can name several targets ("inbox,telegram"): the others stay.
    static func deliver(_ deliver: String, runsAgent: Bool) -> String {
        guard !runsAgent else { return deliver }
        let parts = deliver.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.contains(where: { $0.lowercased() == inboxID }) else { return deliver }
        let kept = parts.filter { $0.lowercased() != inboxID }
        return kept.isEmpty ? "local" : kept.joined(separator: ",")
    }
}

/// One of Hermes' automation blueprints (GET /api/cron/blueprints): a ready
/// job with a few blanks to fill, instantiated by the server.
struct CronBlueprint: Identifiable, Equatable {
    struct Field: Identifiable, Equatable {
        enum Kind: String {
            /// "HH:MM", 24 hours.
            case time
            /// One of `options` (Hermes' "enum").
            case choice = "enum"
            case text
            /// everyday, weekdays or weekends.
            case weekdays
        }

        let name: String
        let kind: Kind
        let label: String
        let defaultValue: String
        let options: [String]
        let optional: Bool
        let help: String

        var id: String { name }
    }

    let key: String
    let title: String
    let summary: String
    let category: String
    /// Hermes' own wording of the default schedule ("weekdays at 08:00").
    let scheduleText: String
    let fields: [Field]

    var id: String { key }

    init?(_ value: Any) {
        guard let dict = value as? [String: Any], let key = dict["key"] as? String, !key.isEmpty else { return nil }
        self.key = key
        title = (dict["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? key
        summary = dict["description"] as? String ?? ""
        category = dict["category"] as? String ?? ""
        scheduleText = dict["scheduleHuman"] as? String ?? ""
        // A gateway blueprint can repeat a field name; keep the first so
        // `defaultValues` never traps and the form's field identities stay unique.
        var seenFieldNames = Set<String>()
        fields = (dict["fields"] as? [Any] ?? []).compactMap { raw in
            guard let field = raw as? [String: Any], let name = field["name"] as? String,
                  let kind = Field.Kind(rawValue: field["type"] as? String ?? ""),
                  seenFieldNames.insert(name).inserted else { return nil }
            return Field(
                name: name,
                kind: kind,
                label: (field["label"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? name,
                defaultValue: Self.text(field["default"]),
                options: (field["options"] as? [Any] ?? []).map(Self.text).filter { !$0.isEmpty },
                optional: field["optional"] as? Bool ?? false,
                help: field["help"] as? String ?? ""
            )
        }
    }

    private static func text(_ value: Any?) -> String {
        switch value {
        case let string as String: string
        case let number as NSNumber: number.stringValue
        default: ""
        }
    }

    /// Each field's starting value.
    var defaultValues: [String: String] {
        Dictionary(uniqueKeysWithValues: fields.map { ($0.name, $0.defaultValue) })
    }

    /// The `values` to instantiate with: blanks left out, so an optional
    /// field stays unset and a required one gets Hermes' own message.
    static func instantiateValues(_ values: [String: String], fields: [Field]) -> [String: String] {
        var result: [String: String] = [:]
        for field in fields {
            let value = (values[field.name] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty { result[field.name] = value }
        }
        return result
    }

    /// "HH:MM" as hour and minute.
    static func clock(_ value: String) -> (hour: Int, minute: Int)? {
        let parts = value.split(separator: ":")
        guard parts.count == 2, let hour = Int(parts[0]), let minute = Int(parts[1]),
              (0...23).contains(hour), (0...59).contains(minute) else { return nil }
        return (hour, minute)
    }

    static func clockText(hour: Int, minute: Int) -> String {
        String(format: "%02d:%02d", hour, minute)
    }
}
