import ActivityKit
import SwiftUI
import WidgetKit

@main
struct K10DongleWidgets: WidgetBundle {
    var body: some Widget {
        T61ActivityWidget()
    }
}

/// 走行位置と鳴っている局。CarPlay では small の形、ロック画面では横長の形になる。
struct T61ActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: T61ActivityAttributes.self) { context in
            T61ActivityView(s: context.state, stale: context.isStale)
                .activityBackgroundTint(T61Look.back)
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            let s = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Text(s.road).font(.headline).lineLimit(1).minimumScaleFactor(0.6)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    T61Kp(s: s, size: 26)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 2) {
                        T61Tunnel(s: s, size: 15)
                        T61Radio(s: s, stale: context.isStale, size: 15)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } compactLeading: {
                Circle().fill(T61Look.lamp(s, stale: context.isStale)).frame(width: 12, height: 12)
            } compactTrailing: {
                Text(s.kp.isEmpty ? "—" : s.kp).monospacedDigit()
            } minimal: {
                Circle().fill(T61Look.lamp(s, stale: context.isStale)).frame(width: 12, height: 12)
            }
        }
        .supplementalActivityFamilies([.small])
    }
}

enum T61Look {
    static let back = Color(red: 0.086, green: 0.094, blue: 0.106)
    static let sub = Color(red: 0.68, green: 0.70, blue: 0.73)
    static let amber = Color(red: 1, green: 0.62, blue: 0.11)

    static func lamp(_ s: T61ActivityAttributes.ContentState, stale: Bool) -> Color {
        if stale || s.station.isEmpty { return .gray }
        return s.isCar ? Color(red: 0.31, green: 0.83, blue: 0.54)
                       : Color(red: 0.36, green: 0.60, blue: 1)
    }
}

struct T61ActivityView: View {
    @Environment(\.activityFamily) private var family
    let s: T61ActivityAttributes.ContentState
    let stale: Bool

    var body: some View {
        let small = family == .small
        VStack(alignment: .leading, spacing: small ? 1 : 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(s.road).font(.system(size: small ? 16 : 24, weight: .bold))
                Text(s.direction).font(.system(size: small ? 13 : 18)).foregroundStyle(T61Look.sub)
                Spacer(minLength: 2)
                T61Kp(s: s, size: small ? 28 : 44).layoutPriority(1)
            }
            T61Tunnel(s: s, size: small ? 14 : 18)
            T61Radio(s: s, stale: stale, size: small ? 14 : 18)
        }
        .foregroundStyle(.white)
        .lineLimit(1)
        .minimumScaleFactor(0.6)
        .padding(small ? 8 : 16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct T61Kp: View {
    let s: T61ActivityAttributes.ContentState
    let size: CGFloat

    var body: some View {
        if !s.kp.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                if !s.note.isEmpty {
                    Text(s.note).font(.system(size: size * 0.38)).foregroundStyle(T61Look.sub)
                }
                Text(s.kp).font(.system(size: size, weight: .heavy)).monospacedDigit()
                Text("kp").font(.system(size: size * 0.42)).foregroundStyle(T61Look.sub)
            }
            .lineLimit(1)
        }
    }
}

struct T61Tunnel: View {
    let s: T61ActivityAttributes.ContentState
    let size: CGFloat

    var body: some View {
        // 無いときも行を残して、ほかの行が動かないようにする
        Text(s.tunnel.isEmpty ? " " : s.tunnel)
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(s.inTunnel ? T61Look.amber : .white)
    }
}

struct T61Radio: View {
    let s: T61ActivityAttributes.ContentState
    let stale: Bool
    let size: CGFloat

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(T61Look.lamp(s, stale: stale)).frame(width: size * 0.7, height: size * 0.7)
            if stale {
                Text("更新が止まっています").foregroundStyle(T61Look.sub)
            } else if s.station.isEmpty {
                Text(s.status).foregroundStyle(T61Look.sub)
            } else {
                Text(s.station).fontWeight(.bold)
                if s.frequency != s.station {
                    Text(s.frequency.replacingOccurrences(of: " MHz", with: ""))
                        .monospacedDigit().foregroundStyle(T61Look.sub)
                }
            }
        }
        .font(.system(size: size))
    }
}
