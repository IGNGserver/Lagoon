import ActivityKit
import SwiftUI
import WidgetKit

private extension TaskAttributes.Phase {
    var title: LocalizedStringKey {
        switch self {
        case .working: "Working"
        case .queued: "Waiting for server"
        case .tool: "Using a tool"
        case .testing: "Testing"
        case .subagent: "Running a subagent"
        case .permission: "Approval needed"
        case .question: "Answer needed"
        case .stopping: "Stop requested"
        case .idle: "Idle"
        case .completed: "Finished"
        case .failed: "Failed"
        case .stopped: "Stopped"
        case .stale: "Last checked"
        }
    }

    var symbol: String {
        switch self {
        case .permission: "checkmark.shield"
        case .question: "questionmark.bubble"
        case .stale, .idle: "clock.badge.questionmark"
        case .completed: "checkmark.circle"
        case .failed: "exclamationmark.triangle"
        case .stopping, .stopped: "stop.circle"
        case .queued: "clock"
        case .testing: "testtube.2"
        case .tool: "wrench.and.screwdriver"
        case .subagent: "rectangle.stack"
        case .working: "chevron.left.forwardslash.chevron.right"
        }
    }
}

private typealias Context = ActivityViewContext<TaskAttributes>

private extension ActivityViewContext where Attributes == TaskAttributes {
    var phase: TaskAttributes.Phase { isStale ? .stale : state.phase }
}

private struct Mark: View {
    let context: Context
    var body: some View {
        Image(systemName: context.phase.symbol).accessibilityLabel(Text(context.phase.title))
    }
}

private struct Elapsed: View {
    let context: Context
    var compact = false
    var body: some View {
        switch context.phase {
        case .working, .testing, .tool, .subagent:
            let end = context.state.verified.addingTimeInterval(90)
            if context.state.since < end {
                Text(timerInterval: context.state.since...end, countsDown: false)
                    .monospacedDigit().lineLimit(1).minimumScaleFactor(0.7).frame(maxWidth: compact ? 55 : 86)
            }
        case .permission, .question:
            if compact { Image(systemName: "exclamationmark").accessibilityLabel(Text(context.phase.title)) }
        default:
            Text(context.state.verified, style: .time).font(.caption).monospacedDigit()
        }
    }
}

@available(iOSApplicationExtension 27.0, *)
private struct CompactTrailing: View {
    @Environment(\.isDynamicIslandLimitedInWidth) private var limited
    let context: Context
    var body: some View {
        if !limited { Elapsed(context: context, compact: true) }
    }
}

private struct LockCard: View {
    @Environment(\.isActivityFullscreen) private var fullscreen
    let context: Context
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Mark(context: context)
                Text(context.phase.title).font(.headline)
                Spacer()
                Elapsed(context: context)
            }
            if !fullscreen {
                HStack {
                    Text("Lagoon")
                    Spacer()
                    if context.phase != .stale {
                        Text("Last checked")
                        Text(context.state.verified, style: .time)
                    }
                }.font(.caption).foregroundStyle(.secondary)
            }
        }.padding().accessibilityElement(children: .combine)
    }
}

@main
struct LagoonActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: TaskAttributes.self) { context in
            LockCard(context: context).widgetURL(context.attributes.url)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { Mark(context: context) }
                DynamicIslandExpandedRegion(.center) { Text(context.phase.title).font(.headline) }
                DynamicIslandExpandedRegion(.trailing) { Elapsed(context: context) }
                DynamicIslandExpandedRegion(.bottom) {
                    HStack {
                        Text("Lagoon")
                        Spacer()
                        Text("Last checked")
                        Text(context.state.verified, style: .time)
                    }.font(.caption)
                }
            } compactLeading: {
                Mark(context: context)
            } compactTrailing: {
                if #available(iOSApplicationExtension 27.0, *) { CompactTrailing(context: context) }
                else { Elapsed(context: context, compact: true) }
            } minimal: {
                Mark(context: context)
            }.widgetURL(context.attributes.url)
        }
    }
}
