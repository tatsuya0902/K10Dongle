import Foundation

/// 高速道路の「何道の何kp付近か」を、緯度経度から求める。
///
/// 表（t61_kp.json）は、上り・下りそれぞれの線の点に kp を振ったもの。
/// 線と施設の位置は OpenStreetMap（© OpenStreetMap contributors、ODbL 1.0）、
/// kp は警察庁の交通事故統計と国土数値情報から求めたもの（README 参照）。
final class T61KpTable {
    struct Road {
        let name: String
        /// 前の版の記録で、同じ名前の区間を分けていた印
        var key: String { "\(name)@\(Int((lat.first ?? 0) * 10)),\(Int((lon.first ?? 0) * 10))" }
        /// 1 = 下り（kp が増える向き）、-1 = 上り
        let dir: Int
        /// 手がかりが十分にあるか（false は「約」を付けて出す）
        let sure: Bool
        let lat: [Double]
        let lon: [Double]
        let kp: [Double]
    }
    struct Hit {
        var road: Int
        var kp: Double
        var meters: Double
    }

    private struct File: Decodable {
        struct R: Decodable {
            var n: String
            var d: Int
            var s: Int
            var a: [Int]
            var o: [Int]
            var k: [Int]
        }
        var roads: [R]
        var v: Int?
        var tune: Tune?
    }
    /// 道の見分け方の加減。表と一緒に差し替えられる（無ければ既定値）
    struct Tune: Decodable {
        var near: Double?        // 道に合ったとみなす距離 m
        var enterSpeed: Double?  // 高速に入ったとみなす速さ m/s
        var enterCount: Int?     // 続けて合う回数
        var leaveCount: Int?     // 続けて外れる回数
        var blindSec: Double?    // GPS が切れてから推定を続ける秒数
    }
    struct Broken: Error {}

    /// 表の版。大きいほど新しい
    let version: Int
    let tune: Tune
    let roads: [Road]
    /// 0.02 度（約 2km）のます目 → (道, 線分)
    private var cells: [Int: [(Int32, Int32)]] = [:]
    private static let cell = 0.02

    init(data: Data) throws {
        func sum(_ v: [Int], _ unit: Double) -> [Double] {
            var t = 0
            return v.map { t += $0; return Double(t) / unit }
        }
        let file = try JSONDecoder().decode(File.self, from: data)
        // 外から差し替えられるので、壊れた表でアプリが落ちないように確かめる
        guard !file.roads.isEmpty, file.roads.allSatisfy({
            $0.a.count >= 2 && $0.a.count == $0.o.count && $0.a.count == $0.k.count
                && abs($0.d) == 1 && !$0.n.isEmpty
        }) else { throw Broken() }
        version = file.v ?? 0
        tune = file.tune ?? Tune()
        roads = file.roads.map {
            Road(name: $0.n, dir: $0.d, sure: $0.s == 1,
                 lat: sum($0.a, 1e5), lon: sum($0.o, 1e5), kp: sum($0.k, 100))
        }
        // 日本の外の値は書き間違い。ます目が膨れるのも防ぐ
        guard roads.allSatisfy({ r in
            r.lat.allSatisfy { (20...50).contains($0) } && r.lon.allSatisfy { (120...155).contains($0) }
        }) else { throw Broken() }
        for (r, road) in roads.enumerated() {
            for i in 0..<max(0, road.lat.count - 1) {
                let y0 = Self.index(min(road.lat[i], road.lat[i + 1])), y1 = Self.index(max(road.lat[i], road.lat[i + 1]))
                let x0 = Self.index(min(road.lon[i], road.lon[i + 1])), x1 = Self.index(max(road.lon[i], road.lon[i + 1]))
                for y in y0...y1 { for x in x0...x1 {
                    cells[y * 100_000 + x, default: []].append((Int32(r), Int32(i)))
                } }
            }
        }
    }

    /// アプリに入っている表
    static func bundled() -> T61KpTable? {
        guard let url = Bundle.main.url(forResource: "t61_kp", withExtension: "json"),
              let d = try? Data(contentsOf: url) else { return nil }
        return try? T61KpTable(data: d)
    }

    /// パソコンから受け取った表の置き場所
    private static var received: URL? {
        guard let dir = try? FileManager.default.url(for: .applicationSupportDirectory,
                                                     in: .userDomainMask, appropriateFor: nil,
                                                     create: true) else { return nil }
        return dir.appendingPathComponent("t61_kp.json")
    }

    /// 設定画面に出す日付。2026122401 → 2026/12/24、同じ日の2つ目からは 2026/12/24 (2)
    static func dateText(_ version: Int) -> String {
        guard version >= 1_000_000_000 else { return "旧データ" }
        let day = version / 100, count = version % 100
        let date = String(format: "%d/%02d/%02d", day / 10000, day / 100 % 100, day % 100)
        return count > 1 ? "\(date) (\(count))" : date
    }

    /// 受け取った表とアプリの表のうち、版の新しいほう。
    static func load() -> T61KpTable? {
        let own = bundled()
        guard let url = received, let d = try? Data(contentsOf: url),
              let got = try? T61KpTable(data: d), got.version > (own?.version ?? -1)
        else { return own }
        return got
    }

    /// 届いた表を確かめて残す。読めない表なら何も変えない。
    static func save(_ data: Data) -> T61KpTable? {
        guard let table = try? T61KpTable(data: data), let url = received,
              (try? data.write(to: url, options: .atomic)) != nil else { return nil }
        return table
    }

    /// その道の kp の場所
    func point(road: Int, kp: Double) -> (lat: Double, lon: Double) {
        let r = roads[road]
        var i = (r.kp.firstIndex { $0 >= kp } ?? r.kp.count - 1) - 1
        i = max(0, min(r.kp.count - 2, i))
        let w = r.kp[i + 1] - r.kp[i], t = w == 0 ? 0 : max(0, min(1, (kp - r.kp[i]) / w))
        return (r.lat[i] + t * (r.lat[i + 1] - r.lat[i]), r.lon[i] + t * (r.lon[i + 1] - r.lon[i]))
    }

    private static func index(_ v: Double) -> Int { Int((v / cell).rounded(.down)) }

    /// 近くの道を、道ごとに 1 つずつ返す。course（進む向き、北 0・時計回り）が
    /// あれば、その向きに走る線だけにする。
    func hits(lat: Double, lon: Double, course: Double?, within: Double) -> [Hit] {
        var best: [Int: Hit] = [:]
        let c = cos(lat * .pi / 180) * 111_320, m = 111_130.0
        let y = Self.index(lat), x = Self.index(lon)
        for yy in (y - 1)...(y + 1) { for xx in (x - 1)...(x + 1) {
            for (r32, i32) in cells[yy * 100_000 + xx] ?? [] {
                let r = Int(r32), i = Int(i32), road = roads[r]
                let ax = (road.lon[i] - lon) * c, ay = (road.lat[i] - lat) * m
                let vx = (road.lon[i + 1] - road.lon[i]) * c, vy = (road.lat[i + 1] - road.lat[i]) * m
                let len = vx * vx + vy * vy
                let t = len == 0 ? 0 : max(0, min(1, -(ax * vx + ay * vy) / len))
                let d = hypot(ax + t * vx, ay + t * vy)
                guard d <= within, d < best[r]?.meters ?? .infinity else { continue }
                if let course, len > 0 {
                    let s = Double(road.dir)
                    var a = abs(atan2(vx * s, vy * s) * 180 / .pi - course).truncatingRemainder(dividingBy: 360)
                    if a > 180 { a = 360 - a }
                    if a > 50 { continue }
                }
                best[r] = Hit(road: r, kp: road.kp[i] + t * (road.kp[i + 1] - road.kp[i]), meters: d)
            }
        } }
        return best.values.sorted { $0.meters < $1.meters }
    }
}

/// 位置の知らせを順に受けて、走っている道と kp を追う。
/// 並んだ道への飛び移りや、下の一般道での誤りを減らすため、
/// 続けて合ったときだけ道を決め、続けて外れるまで離さない。
final class T61KpTracker {
    struct Place: Equatable {
        var road: String
        var dir: Int
        var kp: Double
        var sure: Bool
        /// GPS が切れていて、速さから進めた値か
        var guessed: Bool
    }
    /// 標識で合わせた記録。表を差し替えても使えるように、場所と
    /// 標識の数字で残し、足す量は今の表に当てはめて計算し直す。
    struct Fix: Codable, Equatable {
        var road: String
        var dir: Int
        var lat: Double
        var lon: Double
        var sign: Double
    }
    /// 前の版（第7版まで）の記録
    private struct OldFix: Codable {
        var road: String
        var dir: Int
        var kp: Double
        var add: Double
    }
    /// 今の表に当てはめたもの。kp は表の値、add は足す量
    private struct Shift {
        var road: Int
        var kp: Double
        var add: Double
        var fix: Fix
    }

    private let table: T61KpTable
    private var shifts: [Shift] = []
    var fixes: [Fix] { didSet { apply() } }
    private(set) var place: Place?
    private var road: Int?
    private var raw = 0.0
    private var shown = 0.0            // 画面に出した表の値（推定で進めた分も含む）
    private var speed = 0.0
    private var seen: Double?          // 最後に道に合った時刻
    private var candidate: (road: Int, count: Int)?
    private var misses = 0

    init(table: T61KpTable, fixes: [Fix] = []) {
        self.table = table
        self.fixes = fixes
        apply()
    }

    private func apply() {
        shifts = fixes.compactMap { f in
            let hit = table.hits(lat: f.lat, lon: f.lon, course: nil, within: 300).first {
                table.roads[$0.road].name == f.road && table.roads[$0.road].dir == f.dir
            }
            return hit.map { Shift(road: $0.road, kp: $0.kp, add: f.sign - $0.kp, fix: f) }
        }
    }

    /// 残してある記録を読む。前の版の形なら、その時の表（アプリの表）で場所を求める。
    static func fixes(from data: Data, old: T61KpTable?) -> [Fix] {
        if let f = try? JSONDecoder().decode([Fix].self, from: data) { return f }
        guard let old, let o = try? JSONDecoder().decode([OldFix].self, from: data) else { return [] }
        return o.compactMap { f in
            guard let r = old.roads.firstIndex(where: { $0.key == f.road && $0.dir == f.dir })
            else { return nil }
            let p = old.point(road: r, kp: f.kp)
            return Fix(road: old.roads[r].name, dir: f.dir, lat: p.lat, lon: p.lon,
                       sign: f.kp + f.add)
        }
    }

    /// 位置が届いた。accuracy は m、speed は m/s、course は度（わからなければ負）。
    func update(lat: Double, lon: Double, accuracy: Double, speed v: Double,
                course: Double, at now: Double) {
        guard accuracy >= 0, accuracy < 150 else { return tick(at: now) }
        let moving = v > 4 && course >= 0
        let hits = table.hits(lat: lat, lon: lon, course: moving ? course : nil,
                              within: (table.tune.near ?? 45) + min(accuracy, 80))
        if let road, let h = hits.first(where: { $0.road == road }),
           h.meters < (hits.first?.meters ?? 0) + 35 {
            raw = h.kp
            misses = 0
            candidate = nil
            if v >= 0 { speed = v }
            seen = now
            publish(guessed: false)
            return
        }
        if let h = hits.first {
            candidate = candidate?.road == h.road ? (h.road, candidate!.count + 1) : (h.road, 1)
            // 新しく道に入るときは、高速の速さ（約 45km/h）で続けて合ったときだけ
            if moving, v > (road == nil ? table.tune.enterSpeed ?? 12.5 : 4),
               candidate!.count >= table.tune.enterCount ?? 4 {
                road = h.road
                raw = h.kp
                misses = 0
                candidate = nil
                speed = v
                seen = now
                publish(guessed: false)
                return
            }
        } else {
            candidate = nil
        }
        misses += 1
        if misses >= table.tune.leaveCount ?? 12 { leave() }
    }

    /// 位置が届かない間（トンネルなど）、直前の速さで進める。5 分まで。
    func tick(at now: Double) {
        guard let road, let seen else { return }
        let gap = now - seen
        guard gap > 3 else { return }
        if gap > table.tune.blindSec ?? 300 { return leave() }
        if speed < 4 { return }
        let r = table.roads[road]
        let to = raw + Double(r.dir) * speed * gap / 1000
        guard to >= (r.kp.first ?? 0), to <= (r.kp.last ?? 0) else { return leave() }
        publish(guessed: true, at: to)
    }

    /// 今の場所の標識の数字に合わせる。
    func calibrate(to sign: Double) {
        guard let road, place != nil else { return }
        let r = table.roads[road], p = table.point(road: road, kp: shown)
        let near = shifts.filter { $0.road == road && abs($0.kp - shown) < 1.5 }.map(\.fix)
        fixes = fixes.filter { !near.contains($0) }
            + [Fix(road: r.name, dir: r.dir, lat: p.lat, lon: p.lon, sign: sign)]
        place?.kp = sign
    }

    private func leave() {
        road = nil
        place = nil
        candidate = nil
        misses = 0
        seen = nil
    }

    private func publish(guessed: Bool, at kp: Double? = nil) {
        guard let road else { return }
        let r = table.roads[road], k = kp ?? raw
        let own = shifts.filter { $0.road == road }.sorted { $0.kp < $1.kp }
        shown = k
        place = Place(road: r.name, dir: r.dir, kp: max(0, k + Self.shift(own, k)),
                      sure: r.sure || own.contains { abs($0.kp - k) < 10 }, guessed: guessed)
    }

    /// 合わせた記録から足す量。間は距離で割り振り、外側は 20km かけて 0 に戻す。
    private static func shift(_ s: [Shift], _ k: Double) -> Double {
        let a = s.last { $0.kp <= k }, b = s.first { $0.kp > k }
        func fade(_ x: Shift) -> Double { x.add * max(0, 1 - abs(x.kp - k) / 20) }
        switch (a, b) {
        case let (a?, b?) where b.kp - a.kp <= 40:
            return a.add + (b.add - a.add) * (k - a.kp) / (b.kp - a.kp)
        case let (a?, b?): return k - a.kp < b.kp - k ? fade(a) : fade(b)
        case let (a?, nil): return fade(a)
        case let (nil, b?): return fade(b)
        default: return 0
        }
    }
}
