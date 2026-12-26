// SPDX-License-Identifier: GPL-3.0-only
import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

private let ocean = Color(red: 0.32, green: 0.68, blue: 1)
private let ink = Color(red: 0.05, green: 0.098, blue: 0.17)
private typealias Context = ActivityViewContext<PairhopActivityAttributes>

@main struct PairhopWidgets: WidgetBundle {
  var body: some Widget { PairhopLiveWidget() }
}

struct PairhopLiveWidget: Widget {
  var body: some WidgetConfiguration {
    ActivityConfiguration(for: PairhopActivityAttributes.self) { context in
      VStack(alignment: .leading, spacing: 10) {
        HStack(spacing: 10) {
          Mark().frame(width: 28, height: 27)
          VStack(alignment: .leading, spacing: 1) {
            Text("Pairhop").font(.headline)
            Text(title(context)).font(.subheadline).foregroundStyle(.white.opacity(0.75))
          }
          Spacer(minLength: 8)
          if !context.isStale { MicIcon(on: context.state.micOn) }
        }
        Controls(context: context)
      }
      .padding(16)
      .foregroundStyle(.white)
      .activityBackgroundTint(ink)
      .activitySystemActionForegroundColor(.white)
    } dynamicIsland: { context in
      DynamicIsland {
        DynamicIslandExpandedRegion(.leading) {
          Mark().frame(width: 28, height: 27).padding(.leading, 4)
        }
        DynamicIslandExpandedRegion(.trailing) {
          if !context.isStale { MicIcon(on: context.state.micOn).padding(.trailing, 4) }
        }
        DynamicIslandExpandedRegion(.center) {
          Text("Pairhop").font(.headline)
        }
        DynamicIslandExpandedRegion(.bottom) {
          VStack(spacing: 8) {
            Text(title(context)).font(.subheadline).foregroundStyle(.secondary)
            Controls(context: context)
          }
        }
      } compactLeading: {
        Mark().frame(width: 20, height: 19)
          .accessibilityLabel("Pairhop")
      } compactTrailing: {
        Indicator(context: context)
      } minimal: {
        if context.isStale || (context.state.connectingSince == nil && !context.state.micOn) {
          Mark().frame(width: 18, height: 17).accessibilityLabel("Pairhop")
        } else {
          Indicator(context: context)
        }
      }
      .keylineTint(ocean)
    }
  }

  private func title(_ context: Context) -> String {
    context.isStale ? "Open Pairhop to check" : context.state.status
  }
}

// Fills over 30 seconds. The system animates it without app updates.
private func interval(_ since: Date) -> ClosedRange<Date> {
  since...since.addingTimeInterval(30)
}

private struct Controls: View {
  let context: Context

  var body: some View {
    // A stale activity has no app behind it that is known to be listening.
    if !context.isStale {
      VStack(spacing: 8) {
        if let since = context.state.connectingSince {
          ProgressView(timerInterval: interval(since), countsDown: false) {
            EmptyView()
          } currentValueLabel: {
            EmptyView()
          }
          .tint(ocean)
          .accessibilityLabel("Connecting")
        }
        HStack(spacing: 10) {
          if context.state.micOn {
            Button(intent: PairhopMuteIntent(session: context.attributes.session)) {
              Label("Mute", systemImage: "mic.slash.fill").frame(maxWidth: .infinity)
            }
            .tint(ocean)
          }
          Button(intent: PairhopEndIntent(session: context.attributes.session)) {
            Label("End", systemImage: "xmark").frame(maxWidth: .infinity)
          }
          .tint(.red)
        }
        .buttonStyle(.borderedProminent)
        .font(.subheadline.weight(.semibold))
      }
    }
  }
}

private struct MicIcon: View {
  let on: Bool

  var body: some View {
    Image(systemName: on ? "mic.fill" : "mic.slash.fill")
      .foregroundStyle(on ? ocean : Color.gray)
      .accessibilityLabel(on ? "Mic on" : "Mic off")
  }
}

private struct Indicator: View {
  let context: Context

  var body: some View {
    if context.isStale {
      Image(systemName: "questionmark").foregroundStyle(.gray)
        .accessibilityLabel("Open Pairhop to check")
    } else if let since = context.state.connectingSince {
      ProgressView(timerInterval: interval(since), countsDown: false) {
        EmptyView()
      } currentValueLabel: {
        EmptyView()
      }
      .progressViewStyle(.circular)
      .tint(ocean)
      .frame(width: 18, height: 18)
      .accessibilityLabel("Connecting")
    } else {
      MicIcon(on: context.state.micOn)
    }
  }
}

// The parachute and phone from the Pairhop icon, in the menu bar mark's
// 19 by 18 coordinates.
private struct Mark: View {
  var body: some View {
    Canvas { drawing, size in
      drawing.scaleBy(x: size.width / 19, y: size.height / 18)
      var canopy = Path()
      canopy.move(to: .init(x: 0.5, y: 9.5))
      canopy.addCurve(to: .init(x: 18.5, y: 9.5), control1: .init(x: 0.75, y: -2.5),
                      control2: .init(x: 18.25, y: -2.5))
      canopy.addLine(to: .init(x: 15, y: 8))
      canopy.addCurve(to: .init(x: 9.5, y: 0.75), control1: .init(x: 14.5, y: 4.5),
                      control2: .init(x: 12, y: 1.4))
      canopy.addCurve(to: .init(x: 13.2, y: 8.5), control1: .init(x: 11.2, y: 2.5),
                      control2: .init(x: 13, y: 6))
      canopy.addLine(to: .init(x: 9.5, y: 7.6))
      canopy.addLine(to: .init(x: 5.8, y: 8.5))
      canopy.addCurve(to: .init(x: 9.5, y: 0.75), control1: .init(x: 6, y: 6),
                      control2: .init(x: 7.8, y: 2.5))
      canopy.addCurve(to: .init(x: 4, y: 8), control1: .init(x: 7, y: 1.4),
                      control2: .init(x: 4.5, y: 4.5))
      canopy.closeSubpath()
      drawing.fill(canopy, with: .color(ocean))

      var lines = Path()
      for side: CGFloat in [-1, 1] {
        for offset in [CGFloat(7), 3] {
          lines.move(to: .init(x: 9.5 + side * offset, y: offset == 7 ? 10.2 : 9.9))
          lines.addLine(to: .init(x: 9.5 + side * 1.3, y: 14.4))
        }
      }
      drawing.stroke(lines, with: .color(ocean), style: .init(lineWidth: 1.15, lineCap: .round))
      drawing.fill(
        Path(roundedRect: .init(x: 7.5, y: 12.5, width: 4, height: 5.5), cornerRadius: 1),
        with: .color(ocean))
    }
  }
}
