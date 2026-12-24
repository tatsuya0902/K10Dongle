import Foundation

/// 高速道路の「何道の何kp付近か」を、緯度経度から求める。
///
/// 表（t61_kp.json）は、上り・下りそれぞれの線の点に kp を振ったもの。
/// 線と施設の位置は OpenStreetMap（© OpenStreetMap contributors、ODbL 1.0）、
/// IC の kp は公開されている距離表から作っている。
final class T61KpTable {
    struct Road {
        let name: String
        /// 同じ名前で離れた区間（紀勢道の三重側と和歌山側など）を分ける印
        var key: String { "\(name)@\(Int((lat.first ?? 0) * 10)),\(Int((lon.first ?? 0) * 10))" }
        /// 1 = 下り（kp が増える向き）、-1 = 上り
        let dir: Int
        /// IC ごとの公表値で合わせてあるか（false は両端と全長だけ）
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
    }

    let roads: [Road]
    /// 0.02 度（約 2km）のます目 → (道, 線分)
    private var cells: [Int: [(Int32, Int32)]] = [:]
    private static let cell = 0.02

    init(data: Data) throws {
        func sum(_ v: [Int], _ unit: Double) -> [Double] {
            var t = 0
            return v.map { t += $0; return Double(t) / unit }
        }
        roads = try JSONDecoder().decode(File.self, from: data).roads.map {
            Road(name: $0.n, dir: $0.d, sure: $0.s == 1,
                 lat: sum($0.a, 1e5), lon: sum($0.o, 1e5), kp: sum($0.k, 100))
        }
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

    static func load() -> T61KpTable? {
        guard let url = Bundle.main.url(forResource: "t61_kp", withExtension: "json"),
              let d = try? Data(contentsOf: url) else { return nil }
        return try? T61KpTable(data: d)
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
    /// 標識で合わせた記録。kp は表の値、add は足す量
    struct Fix: Codable, Equatable {
        var road: String
        var dir: Int
        var kp: Double
        var add: Double
    }

    private let table: T61KpTable
    var fixes: [Fix]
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
    }

    /// 位置が届いた。accuracy は m、speed は m/s、course は度（わからなければ負）。
    func update(lat: Double, lon: Double, accuracy: Double, speed v: Double,
                course: Double, at now: Double) {
        guard accuracy >= 0, accuracy < 150 else { return tick(at: now) }
        let moving = v > 4 && course >= 0
        let hits = table.hits(lat: lat, lon: lon, course: moving ? course : nil,
                              within: 45 + min(accuracy, 80))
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
            if moving, v > (road == nil ? 12.5 : 4), candidate!.count >= 4 {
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
        if misses >= 12 { leave() }
    }

    /// 位置が届かない間（トンネルなど）、直前の速さで進める。5 分まで。
    func tick(at now: Double) {
        guard let road, let seen else { return }
        let gap = now - seen
        guard gap > 3 else { return }
        if gap > 300 || speed < 4 { if gap > 300 { leave() }; return }
        let r = table.roads[road]
        let to = raw + Double(r.dir) * speed * gap / 1000
        guard to >= (r.kp.first ?? 0), to <= (r.kp.last ?? 0) else { return leave() }
        publish(guessed: true, at: to)
    }

    /// 今の場所の標識の数字に合わせる。
    func calibrate(to sign: Double) {
        guard let road, place != nil else { return }
        let r = table.roads[road], here = shown
        fixes.removeAll { $0.road == r.key && $0.dir == r.dir && abs($0.kp - here) < 1.5 }
        fixes.append(Fix(road: r.key, dir: r.dir, kp: here, add: sign - here))
        self.place?.kp = sign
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
        shown = k
        place = Place(road: r.name, dir: r.dir, kp: max(0, k + Self.shift(fixes, r, k)),
                      sure: r.sure || Self.near(fixes, r, k) < 10, guessed: guessed)
    }

    private static func near(_ f: [Fix], _ r: T61KpTable.Road, _ k: Double) -> Double {
        f.filter { $0.road == r.key && $0.dir == r.dir }.map { abs($0.kp - k) }.min() ?? .infinity
    }

    /// 合わせた記録から足す量。間は距離で割り振り、外側は 20km かけて 0 に戻す。
    private static func shift(_ f: [Fix], _ r: T61KpTable.Road, _ k: Double) -> Double {
        let s = f.filter { $0.road == r.key && $0.dir == r.dir }.sorted { $0.kp < $1.kp }
        let a = s.last { $0.kp <= k }, b = s.first { $0.kp > k }
        func fade(_ x: Fix) -> Double { x.add * max(0, 1 - abs(x.kp - k) / 20) }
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
