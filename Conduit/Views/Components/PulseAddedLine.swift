//
//  PulseAddedLine.swift
//  Conduit
//
//  The line that ends a reply whose turn added something to Pulse (issue
//  4193). "@pulse" in a chat used to land or vanish with nothing said
//  either way; the plugin now ends the reply with
//  `::conduit-pulse{id="…" at="…"}`, or `{error="…"}` when Pulse couldn't
//  take it, and the chat draws that as one quiet line in the user's
//  language: what happened, and when it comes up.
//

import SwiftUI

extension PulseAddedDirective {
    /// The line's words: when it comes up (the day, with its date past this
    /// week, and the time), or why Pulse didn't take it.
    func line(now: Date = Date(), calendar: Calendar = .current) -> String {
        if let error {
            switch error {
            case "pulse_off": return AppLocalization.string("Not added to Pulse: Pulse is off.", table: .pulse)
            case "reminders_off": return AppLocalization.string("Not added to Pulse: its memory or follow-ups are off.", table: .pulse)
            case "past": return AppLocalization.string("Not added to Pulse: that time has passed.", table: .pulse)
            case "too_far": return AppLocalization.string("Not added to Pulse: that's more than a year away.", table: .pulse)
            default: return AppLocalization.string("Not added to Pulse.", table: .pulse)
            }
        }
        // Read again after its time: it came up already, so only that it was added.
        guard let at, at > now else { return AppLocalization.string("Added to Pulse.", table: .pulse) }
        let style = Date.FormatStyle(locale: AppLocalization.formattingLocale, calendar: calendar, timeZone: calendar.timeZone)
        let days = PulseRest.days(to: at, now: now, calendar: calendar)
        let when = at.formatted(days < 7 ? style.weekday(.wide).hour().minute() : style.weekday(.wide).day().month(.wide).hour().minute())
        return AppLocalization.string("Added to Pulse. It comes up \(when).", table: .pulse)
    }

    /// The same for a chat's preview line or a quote: short, with no time.
    var previewNote: String {
        error == nil ? AppLocalization.string("Added to Pulse.", table: .pulse) : AppLocalization.string("Not added to Pulse.", table: .pulse)
    }
}

/// One line under a reply's words: Pulse's mark, and what the line says.
struct PulseAddedLine: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    let added: PulseAddedDirective

    var body: some View {
        Label {
            Text(verbatim: added.line())
        } icon: {
            Image(systemName: added.error == nil ? "waveform.path.ecg" : "exclamationmark.circle")
        }
        .scaledFont(.footnote)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("chat.pulse-added")
    }
}
