import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

@main
struct AltranscribeWidgets: WidgetBundle {
    var body: some Widget { SessionActivityWidget() }
}

/// The running session on the Lock Screen and in the Dynamic Island: a red dot, the time, Pause and Stop. No words of
/// the transcript; a tap opens the session.
struct SessionActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: SessionActivityAttributes.self) { context in
            HStack(spacing: Space.x12) {
                SessionTime(state: context.state, dot: .footnote, stale: context.isStale)
                    .font(.title2.weight(.semibold))
                    .frame(maxWidth: .infinity, alignment: .leading)
                SessionButtons(state: context.state)
            }
            .padding(Space.x16)
            .activityBackgroundTint(nil)
            .widgetURL(SessionLink.url)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    SessionTime(state: context.state, dot: .caption, stale: context.isStale)
                        .font(.title2.weight(.semibold))
                        .frame(maxHeight: .infinity)
                        .padding(.leading, Space.x8)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    SessionButtons(state: context.state)
                        .frame(maxHeight: .infinity)
                        .padding(.trailing, Space.x8)
                }
            } compactLeading: {
                Dot(paused: context.state.pausedAt != nil || context.isStale)
                    .font(.caption)
            } compactTrailing: {
                SessionClockText(state: context.state, stale: context.isStale)
                    .font(.subheadline.weight(.semibold))
                    // The clock reserves room for its widest form; past the hour that is "1:00:00".
                    .frame(maxWidth: context.state.runsPastTheHour ? Size.target + Space.x24 : Size.target + Space.x12,
                           alignment: .trailing)
            } minimal: {
                Dot(paused: context.state.pausedAt != nil || context.isStale)
                    .font(.caption)
            }
            .widgetURL(SessionLink.url)
            .keylineTint(.red)
        }
    }
}

/// Red while it listens; a pause symbol once paused.
private struct Dot: View {
    let paused: Bool

    var body: some View {
        Image(systemName: paused ? "pause.fill" : "circle.fill")
            .foregroundStyle(paused ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
            .accessibilityLabel(Text(paused ? "Paused" : "Recording"))
    }
}

/// The dot and the clock, as the app's session bar shows them.
private struct SessionTime: View {
    let state: SessionActivityAttributes.ContentState
    let dot: Font
    let stale: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.x8) {
            Dot(paused: state.pausedAt != nil || stale)
                .font(dot)
            SessionClockText(state: state, stale: stale)
                .foregroundStyle(state.pausedAt == nil && !stale ? .primary : .secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

/// The session's time, kept by the system: it runs while the session listens and holds while it pauses. One the app
/// stopped keeping up to date holds where it is.
private struct SessionClockText: View {
    let state: SessionActivityAttributes.ContentState
    var stale = false

    var body: some View {
        Text(timerInterval: state.clockStart...Date.distantFuture, pauseTime: state.pausedAt ?? (stale ? .now : nil),
             countsDown: false)
            .monospacedDigit()
            .lineLimit(1)
            // Past an hour at the largest sizes the time shrinks rather than losing its digits beside the buttons.
            .minimumScaleFactor(0.5)
    }
}

/// Pause or Resume, and Stop: the red square in a ring, as on the session screen.
private struct SessionButtons: View {
    let state: SessionActivityAttributes.ContentState

    var body: some View {
        HStack(spacing: Space.x12) {
            if state.pausedAt == nil {
                Button(intent: PauseSessionIntent()) { CircleSymbol(name: "pause.fill") }
                    .accessibilityLabel(Text("Pause"))
            } else {
                Button(intent: ResumeSessionIntent()) { CircleSymbol(name: "play.fill") }
                    .accessibilityLabel(Text("Resume"))
            }
            Button(intent: StopSessionIntent()) {
                RoundedRectangle(cornerRadius: Radius.stopSquare / 2, style: .continuous)
                    .fill(.red)
                    .frame(width: Space.x16, height: Space.x16)
                    .frame(width: Size.target, height: Size.target)
                    .background(.fill.tertiary, in: .circle)
            }
            .accessibilityLabel(Text("Stop"))
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
    }
}

/// A symbol in the quiet circle the activity's buttons share.
private struct CircleSymbol: View {
    let name: String

    var body: some View {
        Image(systemName: name)
            .font(.title3)
            .frame(width: Size.target, height: Size.target)
            .background(.fill.tertiary, in: .circle)
    }
}
