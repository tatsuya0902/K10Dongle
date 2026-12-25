import CoreLocation
import Foundation
import SwiftUI

/// iPhone の位置から、走っている道と kp を画面へ出す。
/// 記録（logging）がオンのときは、受信の記録に付けるため、つないで
/// いる自分のパソコンにだけ位置を送る。それ以外の所へは送らない。
@MainActor
final class T61Location: NSObject, ObservableObject, CLLocationManagerDelegate {
    enum Status { case off, denied, waiting, outside, on }

    @Published private(set) var status = Status.off
    @Published private(set) var place: T61KpTracker.Place?
    /// 高速を離れた直後（接続路・休憩施設など）の、直前の道と kp
    @Published private(set) var leftText: String?
    @Published private(set) var fixCount = 0
    /// パソコンに渡し終えた位置の数
    @Published private(set) var sentCount = 0

    /// 使っている kp の表の版（読み込む前は nil）
    @Published private(set) var tableVersion: Int?
    /// 標識で合わせた記録が、まだパソコンに渡っていないか
    private(set) var fixesDirty = true

    /// 受信の記録に付けるため、位置をためるか。地図などを前に出して
    /// いる間も続ける。
    var logging = false {
        didSet {
            if !logging { outbox = [] }
            applyBackground()
        }
    }
    /// まだ渡していない位置（1 秒に 1 つ、約 2 時間ぶんまで）
    private var outbox: [[Any]] = []
    private var lastLogged = 0.0

    private let manager = CLLocationManager()
    private var tracker: T61KpTracker?
    private var here: CLLocationCoordinate2D?
    private var timer: Timer?
    private var wanted = false
    private static let saved = "t61.kpFixes"

    func start() {
        guard !wanted else { return }
        wanted = true
        status = .waiting
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        manager.activityType = .automotiveNavigation
        applyBackground()
        if tracker == nil {
            // 表の読み込みは少し重いので、画面を止めないように裏で行う
            Task.detached(priority: .userInitiated) {
                let table = T61KpTable.load(), own = T61KpTable.bundled()
                await self.ready(table, own: own)
            }
        }
        begin()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.tick() }
        }
    }

    func stop() {
        wanted = false
        manager.stopUpdatingLocation()
        timer?.invalidate()
        timer = nil
        status = .off
    }

    /// 次に送るぶん。送れたら sent(_:) で消す。
    func batch() -> [[Any]] { Array(outbox.prefix(300)) }

    func sent(_ n: Int) {
        outbox.removeFirst(min(n, outbox.count))
        sentCount += n
    }

    private func applyBackground() {
        // 許しの無いまま true にするとアプリが落ちるので、必ず確かめる
        let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? []
        guard modes.contains("location") else { return }
        manager.pausesLocationUpdatesAutomatically = !logging
        manager.allowsBackgroundLocationUpdates = logging
        manager.showsBackgroundLocationIndicator = logging
    }

    private func log(_ l: CLLocation) {
        let t = l.timestamp.timeIntervalSince1970
        guard logging, l.horizontalAccuracy >= 0, t - lastLogged >= 0.9 else { return }
        lastLogged = t
        let p = tracker?.place
        outbox.append([t, l.coordinate.latitude, l.coordinate.longitude,
                       (l.horizontalAccuracy * 10).rounded() / 10, (l.speed * 10).rounded() / 10,
                       l.course.rounded(), p?.road ?? "", p?.dir ?? 0, p?.kp ?? -99,
                       p?.guessed ?? false] as [Any])
        if outbox.count > 7200 { outbox.removeFirst(outbox.count - 7200) }
    }

    /// 周波数（"399.41875 MHz" など）を、今の場所で使っていそうな会社。
    func companies(_ freq: String?) -> [String] {
        guard let here, let tracker,
              let mhz = freq.flatMap({ $0.split(separator: " ").first }).flatMap({ Double($0) })
        else { return [] }
        return tracker.companies(mhz: mhz, lat: here.latitude, lon: here.longitude)
    }

    /// 標識の数字に合わせる。
    func calibrate(to sign: Double) {
        tracker?.calibrate(to: sign)
        show()
        save()
    }

    func clearFixes() {
        tracker?.fixes = []
        save()
    }

    /// パソコンから新しい表が届いた。読めて新しければ、その場で切り替える。
    func receive(_ data: Data) async {
        let table = await Task.detached(priority: .utility) { T61KpTable.save(data) }.value
        guard let table, table.version > (tableVersion ?? -1) else { return }
        tracker = T61KpTracker(table: table, fixes: tracker?.fixes ?? [])
        tableVersion = table.version
    }

    /// 標識で合わせた記録（次の表づくりに使う）
    func fixesToSend() -> [[Any]] {
        (tracker?.fixes ?? []).map { [$0.road, $0.dir, $0.lat, $0.lon, $0.sign] as [Any] }
    }

    func fixesSent() { fixesDirty = false }

    private func ready(_ table: T61KpTable?, own: T61KpTable?) {
        guard let table, tracker == nil else { return }
        let d = UserDefaults.standard.data(forKey: Self.saved)
        let fixes = d.map { T61KpTracker.fixes(from: $0, old: own) } ?? []
        tableVersion = table.version
        tracker = T61KpTracker(table: table, fixes: fixes)
        fixCount = fixes.count
    }

    private func save() {
        let f = tracker?.fixes ?? []
        fixCount = f.count
        fixesDirty = true
        UserDefaults.standard.set(try? JSONEncoder().encode(f), forKey: Self.saved)
    }

    private func begin() {
        switch manager.authorizationStatus {
        case .notDetermined: manager.requestWhenInUseAuthorization()
        case .denied, .restricted: status = .denied
        default:
            if status == .denied { status = .waiting }
            manager.startUpdatingLocation()
        }
    }

    private func tick() {
        guard wanted else { return }
        tracker?.tick(at: Date().timeIntervalSince1970)
        show()
    }

    private func show() {
        let p = tracker?.place
        if p != place { place = p }
        let gone = here.flatMap { tracker?.leftNear(lat: $0.latitude, lon: $0.longitude) }
        let text = gone.map { "\($0.road) \(String(format: "%.1f", $0.kp))kp から" }
        if text != leftText { leftText = text }
        guard wanted, status != .denied else { return }
        if p != nil { status = .on } else if status == .on { status = .outside }
    }

    private func got(_ l: CLLocation) {
        guard wanted else { return }
        if l.horizontalAccuracy >= 0 { here = l.coordinate }
        tracker?.update(lat: l.coordinate.latitude, lon: l.coordinate.longitude,
                        accuracy: l.horizontalAccuracy, speed: l.speed, course: l.course,
                        at: l.timestamp.timeIntervalSince1970)
        if status == .waiting { status = .outside }
        log(l)
        show()
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in if self.wanted { self.begin() } }
    }

    nonisolated func locationManager(_ manager: CLLocationManager,
                                     didUpdateLocations locations: [CLLocation]) {
        guard let l = locations.last else { return }
        Task { @MainActor in self.got(l) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager,
                                     didFailWithError error: Error) {}
}
