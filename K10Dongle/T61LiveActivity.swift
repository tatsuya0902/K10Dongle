import ActivityKit
import Foundation
import UIKit

/// CarPlay のダッシュボードとロック画面に、走行位置と鳴っている局を出す。
/// 始められるのはアプリが前に出ている間だけ。更新は裏でも続ける。
@MainActor
final class T61LiveActivity: ObservableObject {
    /// 出せない理由（出ているときは nil）
    @Published private(set) var problem: String?

    private var activity: Activity<T61ActivityAttributes>?
    private var task: Task<Void, Never>?
    private var shown: T61ActivityAttributes.ContentState?
    private var sentAt = Date.distantPast
    private weak var link: T61Link?
    private weak var location: T61Location?

    /// 中身が変わらなくても、この間隔で「まだ動いている」と知らせる
    private static let keepAlive: TimeInterval = 20
    /// これだけ知らせが無ければ、古い表示とみなす
    private static let stale: TimeInterval = 60

    func start(link: T61Link, location: T61Location) {
        self.link = link
        self.location = location
        guard task == nil else { return }
        // 表示する側が iOS 18 から（CarPlay に出るのは iOS 26 から）
        guard #available(iOS 18.0, *) else {
            problem = "iOS 18以降で使えます"
            return
        }
        link.live = true
        task = Task { [weak self] in
            await Self.endAll()                 // 前に残ったものを片付ける
            while !Task.isCancelled {
                guard let self else { return }
                await self.tick()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        link?.live = false
        activity = nil
        shown = nil
        problem = nil
        Task { await Self.endAll() }
    }

    private static func endAll() async {
        for a in Activity<T61ActivityAttributes>.activities {
            await a.end(nil, dismissalPolicy: .immediate)
        }
    }

    private func tick() async {
        let now = Date(), next = content()
        if let a = activity, a.activityState == .ended || a.activityState == .dismissed {
            // 8時間たって終わったか、手で消された。前に出たときに出し直す
            activity = nil
            shown = nil
        }
        let card = ActivityContent(state: next, staleDate: now.addingTimeInterval(Self.stale))
        guard let activity else {
            guard UIApplication.shared.applicationState == .active else { return }
            guard ActivityAuthorizationInfo().areActivitiesEnabled else {
                set(problem: "iPhoneの設定で「ライブアクティビティ」がオフです")
                return
            }
            do {
                self.activity = try Activity.request(attributes: T61ActivityAttributes(), content: card)
                shown = next
                sentAt = now
                set(problem: nil)
            } catch {
                set(problem: "表示を始められませんでした")
            }
            return
        }
        guard next != shown || now.timeIntervalSince(sentAt) >= Self.keepAlive else { return }
        shown = next
        sentAt = now
        await activity.update(card)
    }

    private func set(problem p: String?) {
        if p != problem { problem = p }
    }

    private func content() -> T61ActivityAttributes.ContentState {
        var s = T61ActivityAttributes.ContentState()
        if let p = location?.place {
            s.road = p.road
            s.direction = p.dir > 0 ? "下り" : "上り"
            s.kp = String(format: "%.1f", p.kp)
            s.note = p.guessed ? "推定" : p.sure ? "" : "約"
            if let t = p.tunnel {
                s.inTunnel = p.ahead <= 0
                s.tunnel = s.inTunnel ? "\(t)の中" : "\(t)まで \(String(format: "%.1f", p.ahead))km"
            }
        } else if let left = location?.leftText {
            s.road = "接続路・休憩施設など"
            s.tunnel = left
        } else {
            s.road = "高速道路の外"
        }
        guard let link, link.phase == .online else {
            s.status = "パソコン未接続"
            return s
        }
        guard link.state.isRunning else {
            s.status = "受信停止中"
            return s
        }
        if let l = link.state.lamp, l.kind != "play" {
            let name = l.name ?? "", freq = l.freq ?? ""
            let guess = link.state.profile == "nexco" ? location?.companies(freq).first : nil
            s.station = !name.isEmpty ? name : guess.map { "候補 \($0)" } ?? freq
            s.frequency = freq
            s.isCar = l.kind == "car"
        } else {
            s.status = "待機中"
        }
        return s
    }
}
