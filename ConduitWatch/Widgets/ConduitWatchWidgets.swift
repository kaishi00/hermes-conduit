//
//  ConduitWatchWidgets.swift
//  Conduit Watch Widgets
//
//  Ways to start a Watch call with one press: a watch face complication
//  and a control for the Action button on Apple Watch Ultra, Control
//  Center and the Smart Stack. Both open Conduit straight into a call,
//  whatever Call on open says. A second complication opens the home screen
//  and starts none.
//

import AppIntents
import SwiftUI
import WidgetKit

@main
struct ConduitWatchWidgets: WidgetBundle {
    var body: some Widget {
        TalkToHermesComplication()
        OpenConduitComplication()
        TalkToHermesControl()
    }
}

/// Watch face complication: a tap opens Conduit into a call.
struct TalkToHermesComplication: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "com.milim.relay.watch.talk", provider: TalkToHermesProvider()) { _ in
            TalkToHermesComplicationView()
                .widgetURL(WatchCallURL.talk)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("Talk to Hermes")
        .description("Starts a voice call to Hermes on your Watch.")
        .supportedFamilies([.accessoryCircular, .accessoryCorner, .accessoryRectangular, .accessoryInline])
    }
}

/// Watch face complication: a tap opens Conduit's home screen, to pick the
/// voice or the bot before a call.
struct OpenConduitComplication: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "com.milim.relay.watch.open", provider: TalkToHermesProvider()) { _ in
            OpenConduitComplicationView()
                .widgetURL(WatchCallURL.home)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("Open Conduit")
        .description("Opens Conduit without starting a call.")
        .supportedFamilies([.accessoryCircular, .accessoryCorner, .accessoryRectangular, .accessoryInline])
    }
}

struct OpenConduitComplicationView: View {
    @Environment(\.widgetFamily) private var family

    var body: some View {
        switch family {
        case .accessoryCorner:
            Image(systemName: "person.wave.2")
                .font(.title2.weight(.semibold))
                .widgetLabel { Text("Open Conduit") }
                .accessibilityLabel(Text("Open Conduit"))
        case .accessoryRectangular:
            HStack(spacing: 6) {
                Image(systemName: "person.wave.2")
                    .font(.title3.weight(.semibold))
                Text("Open Conduit")
                    .font(.headline)
                Spacer(minLength: 0)
            }
        case .accessoryInline:
            Label("Open Conduit", systemImage: "person.wave.2")
        default:
            ZStack {
                AccessoryWidgetBackground()
                Image(systemName: "person.wave.2")
                    .font(.title3.weight(.semibold))
            }
            .accessibilityLabel(Text("Open Conduit"))
        }
    }
}

struct TalkToHermesEntry: TimelineEntry {
    let date: Date
}

/// Nothing on it changes: one entry, never reloaded.
struct TalkToHermesProvider: TimelineProvider {
    func placeholder(in context: Context) -> TalkToHermesEntry { TalkToHermesEntry(date: .now) }

    func getSnapshot(in context: Context, completion: @escaping (TalkToHermesEntry) -> Void) {
        completion(TalkToHermesEntry(date: .now))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<TalkToHermesEntry>) -> Void) {
        completion(Timeline(entries: [TalkToHermesEntry(date: .now)], policy: .never))
    }
}

struct TalkToHermesComplicationView: View {
    @Environment(\.widgetFamily) private var family

    var body: some View {
        switch family {
        case .accessoryCorner:
            Image(systemName: "waveform")
                .font(.title2.weight(.semibold))
                .widgetLabel { Text("Talk to Hermes") }
                .accessibilityLabel(Text("Talk to Hermes"))
        case .accessoryRectangular:
            HStack(spacing: 6) {
                Image(systemName: "waveform")
                    .font(.title3.weight(.semibold))
                VStack(alignment: .leading, spacing: 0) {
                    Text("Conduit")
                        .font(.headline)
                    Text("Talk to Hermes")
                        .font(.caption)
                }
                Spacer(minLength: 0)
            }
        case .accessoryInline:
            Label("Talk to Hermes", systemImage: "waveform")
        default:
            ZStack {
                AccessoryWidgetBackground()
                Image(systemName: "waveform")
                    .font(.title3.weight(.semibold))
            }
            .accessibilityLabel(Text("Talk to Hermes"))
        }
    }
}

/// Control for the Action button, Control Center and the Smart Stack.
struct TalkToHermesControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "com.milim.relay.watch.talk.control") {
            ControlWidgetButton(action: OpenTalkToHermesIntent()) {
                Label("Talk to Hermes", systemImage: "waveform")
            }
        }
        .displayName("Talk to Hermes")
        .description("Starts a voice call to Hermes on your Watch.")
    }
}
