import Foundation
import SwiftUI
import Security
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - パソコンから届く状態

/// T61受信ソフトの /api/state。始まってすぐは中身が空のことが
/// あるので、どの項目も無くてよい形で受ける。
struct T61State: Decodable {
    struct Lamp: Decodable {
        var kind: String?
        var name: String?
        var side: String?
        var freq: String?
    }
    struct Battery: Decodable {
        var percent: Double?
        var plugged: Bool?
        var charging: Bool?
        var left_sec: Double?
    }
    struct Sync: Decodable {
        var f: String
        var q: String
        var v: Bool
    }
    struct Band: Decodable {
        var title: String?
        var level: Double?
        var lines: [String]?
        var side: String?
        var lost: Bool?
        var sync: [Sync]?
    }
    struct Call: Decodable {
        var time: String?
        var name: String?
        var side: String?
        var freq: String?
        var sec: Double?
    }
    var running: Bool?
    var stopping: Bool?
    var test: Bool?
    var elapsed: String?
    var profile: String?
    var lamp: Lamp?
    var battery: Battery?
    var warnings: [String]?
    var bands: [Band]?
    var volume: Double?
    var muted: Bool?
    var sound: String?
    var route: Int?
    var routes: [String]?
    var calls: [Call]?
    var foot: String?

    var isReady: Bool { bands != nil }
    var isRunning: Bool { running == true }
    var isStopping: Bool { stopping == true }
}

/// 同期の円 1 つぶん。点は 100 = 円の半径。
struct T61Circle: Decodable {
    var side: String?
    var freq: String?
    var p: [[Double]]
}

// MARK: - 通信

struct T61Reply {
    var status: Int
    var headers: [String: String]
    var data: Data

    func number(_ name: String) -> Int? {
        headers[name.lowercased()].flatMap { Int($0) }
    }
}

/// パソコンの小さなサーバーとのやり取り。合鍵は自分で付ける
/// （住所が変わっても、暗証番号を入れ直さなくて済むように）。
struct T61HTTP {
    static let cookie = "t61key"
    private let session: URLSession

    init() {
        let c = URLSessionConfiguration.ephemeral
        c.httpShouldSetCookies = false
        c.httpCookieAcceptPolicy = .never
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.timeoutIntervalForRequest = 8
        session = URLSession(configuration: c)
    }

    func send(_ base: URL, _ path: String, key: String?, body: [String: Any]? = nil,
              timeout: TimeInterval = 5) async throws -> T61Reply {
        guard let url = URL(string: path, relativeTo: base) else { throw URLError(.badURL) }
        var r = URLRequest(url: url, timeoutInterval: timeout)
        if let key { r.setValue("\(Self.cookie)=\(key)", forHTTPHeaderField: "Cookie") }
        if let body {
            r.httpMethod = "POST"
            r.setValue("1", forHTTPHeaderField: "X-T61")
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await session.data(for: r)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        var h: [String: String] = [:]
        for (k, v) in http.allHeaderFields {
            h[String(describing: k).lowercased()] = String(describing: v)
        }
        return T61Reply(status: http.statusCode, headers: h, data: data)
    }

    /// Set-Cookie から合鍵を取り出す。
    static func key(from header: String?) -> String? {
        guard let header, let at = header.range(of: cookie + "=") else { return nil }
        let v = header[at.upperBound...].prefix { $0 != ";" && $0 != "," }
        return v.isEmpty ? nil : String(v)
    }
}

/// 住所の扱い。
enum T61Address {
    static let port = 8761

    /// 入力された文字（空白・改行・読点区切り）を "http://住所:番号" にそろえる。
    static func parse(_ text: String) -> [String] {
        var out: [String] = []
        for piece in text.split(whereSeparator: { " 　\n\t,、".contains($0) }) {
            var h = String(piece)
            if let r = h.range(of: "://") { h = String(h[r.upperBound...]) }
            h = String(h.prefix { $0 != "/" })
            if h.isEmpty { continue }
            let s = h.contains(":") ? "http://\(h)" : "http://\(h):\(port)"
            if URL(string: s)?.host != nil, !out.contains(s) { out.append(s) }
        }
        return out
    }

    static func isTether(_ s: String) -> Bool { s.hasPrefix("http://172.20.10.") }

    /// パソコンが知らせてきた住所のうち、自動で使ってよいもの。
    /// 合鍵を送るので、出先のWi-Fiで他人の機器に当たり得る
    /// 192.168.〜 などは使わず、このiPhoneのテザリングと
    /// Tailscale（100.64〜100.127）だけにする。
    static func usable(_ ip: String) -> Bool {
        let n = ip.split(separator: ".").compactMap { Int($0) }
        guard n.count == 4, n.allSatisfy({ (0...255).contains($0) }) else { return false }
        return (n[0] == 172 && n[1] == 20 && n[2] == 10)
            || (n[0] == 100 && (64...127).contains(n[1]))
    }

    /// 試す順。前回つながった所、テザリング、入力した所、覚えた所。
    /// テザリングの住所は、いまテザリングしていなければ使わない
    /// （覚えた住所が残っていても、つながらない所を試して待たされないように）。
    static func order(last: String?, typed: [String], learned: [String],
                      tethering: Bool) -> [String] {
        let all = (typed + learned).filter { tethering || !isTether($0) }
        var out: [String] = []
        let sorted = all.filter { $0 == last } + all.filter(isTether) + all
        for a in sorted where !out.contains(a) { out.append(a) }
        return out
    }

    /// 覚えておく住所。Tailscale は今の一覧にあるものだけ、テザリングは
    /// 新しい順に 2 つまで（離れている間も残すのはテザリングだけ）。
    static func merge(new list: [String], port: Int, old: [String]) -> [String] {
        let now = list.filter(usable).map { "http://\($0):\(port)" }
        guard !now.isEmpty else { return old }
        var tether = now.filter(isTether)
        for a in old where isTether(a) && !tether.contains(a) { tether.append(a) }
        return now.filter { !isTether($0) } + tether.prefix(2)
    }

    /// このiPhoneが、いまテザリングの網（172.20.10.〜）を持っているか。
    static func tethering() -> Bool {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return false }
        defer { freeifaddrs(list) }
        var p = list
        while let i = p {
            if let a = i.pointee.ifa_addr, a.pointee.sa_family == sa_family_t(AF_INET) {
                let ip = a.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
                }
                if ip >> 8 == 0xAC140A { return true }      // 172.20.10
            }
            p = i.pointee.ifa_next
        }
        return false
    }
}

/// 合鍵の置き場所（キーチェーン）。暗証番号そのものは保存しない。
enum T61Key {
    private static var query: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword,
         kSecAttrService: "k10dongle.t61" as Any,
         kSecAttrAccount: "key" as Any]
    }
    static func load() -> String? {
        var q = query
        q[kSecReturnData] = true
        q[kSecMatchLimit] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
    static func save(_ key: String?) {
        SecItemDelete(query as CFDictionary)
        guard let key else { return }
        var q = query
        q[kSecValueData] = Data(key.utf8)
        // 画面ロック中（車で使っている間）でも読めるようにする
        q[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(q as CFDictionary, nil)
    }
}

// MARK: - つなぎ役

/// 「T61受信」の画面の中身。状態・円・音の 3 つを別々に取りに行く。
@MainActor
final class T61Link: ObservableObject {
    enum Phase { case setup, login, connecting, online, offline }

    @Published private(set) var phase: Phase = .connecting
    @Published private(set) var state = T61State()
    @Published private(set) var circles: [T61Circle] = []
    @Published private(set) var gaps = 0
    @Published private(set) var listening = false
    @Published private(set) var base: String?
    @Published var loginMessage = ""

    @Published var hosts: String {
        didSet { UserDefaults.standard.set(hosts, forKey: "t61.hosts") }
    }
    @Published var others: T61Player.Others {
        didSet { UserDefaults.standard.set(others.rawValue, forKey: "t61.others"); player.others = others }
    }
    @Published var holdSec: Double {
        didSet { UserDefaults.standard.set(holdSec, forKey: "t61.hold"); player.holdSec = holdSec }
    }
    /// 位置をパソコンへ渡すための窓口（画面が入れる）
    weak var location: T61Location?
    /// パソコン側が古くて、位置を受け取れない
    @Published private(set) var positionUnsupported = false
    /// 前に出ているか（裏では円を取らず、状態もゆっくりにする）
    var foreground = true
    /// CarPlay・ロック画面に出しているか（裏でも状態をこまめに取る）
    var live = false

    private let http = T61HTTP()
    private let player = T61Player()
    private var key: String?
    @Published private(set) var learned: [String]
    private var fails = 0
    private var tasks: [Task<Void, Never>] = []
    private var audioTask: Task<Void, Never>?
    private var volumeHold = Date.distantPast

    init() {
        let d = UserDefaults.standard
        hosts = d.string(forKey: "t61.hosts") ?? ""
        others = T61Player.Others(rawValue: d.string(forKey: "t61.others") ?? "") ?? .stop
        holdSec = d.object(forKey: "t61.hold") as? Double ?? 3
        learned = d.stringArray(forKey: "t61.learned") ?? []
        key = T61Key.load()
        player.others = others
        player.holdSec = holdSec
        player.onGap = { [weak self] n in
            Task { @MainActor [weak self] in self?.gaps = n }
        }
    }

    private var candidates: [String] {
        T61Address.order(last: UserDefaults.standard.string(forKey: "t61.last"),
                         typed: T61Address.parse(hosts), learned: learned,
                         tethering: T61Address.tethering())
    }

    // MARK: 始まりと終わり

    func open() {
        close()
        // 入力した所がテザリングの住所だけで、今はテザリングしていないときも、画面は開いて待つ
        let typed = T61Address.parse(hosts)
        guard let first = candidates.first ?? typed.first, !typed.isEmpty else {
            phase = .setup
            return
        }
        base = first
        fails = 0
        phase = key == nil ? .login : .connecting
        tasks = [
            Task { [weak self] in
                while !Task.isCancelled {
                    guard let wait = await Self.step(self, { await $0.pollState() }) else { return }
                    try? await Task.sleep(nanoseconds: wait)
                }
            },
            Task { [weak self] in
                while !Task.isCancelled {
                    guard let wait = await Self.step(self, { await $0.pollCircles() }) else { return }
                    try? await Task.sleep(nanoseconds: wait)
                }
            },
            Task { [weak self] in
                while !Task.isCancelled {
                    guard let wait = await Self.step(self, { await $0.pollAddresses() }) else { return }
                    try? await Task.sleep(nanoseconds: wait)
                }
            },
            Task { [weak self] in
                while !Task.isCancelled {
                    guard let wait = await Self.step(self, { await $0.sendPositions() }) else { return }
                    try? await Task.sleep(nanoseconds: wait)
                }
            },
            Task { [weak self] in
                while !Task.isCancelled {
                    guard let wait = await Self.step(self, { await $0.pollTable() }) else { return }
                    try? await Task.sleep(nanoseconds: wait)
                }
            },
        ]
    }

    /// 画面が閉じられていなければ 1 回ぶん進める（待つ間は抱え込まない）。
    private static func step<T>(_ link: T61Link?,
                                _ work: @MainActor (T61Link) async -> T) async -> T? {
        guard let link else { return nil }
        return await work(link)
    }

    func close() {
        tasks.forEach { $0.cancel() }
        tasks = []
        stopListening()
    }

    func login(_ pin: String) async {
        loginMessage = "確認中…"
        var refused = false
        for a in candidates {
            guard let url = URL(string: a) else { continue }
            let reply = try? await http.send(url, "/api/login", key: nil,
                                             body: ["pin": pin], timeout: 4)
            guard let r = reply else { continue }
            if r.status == 200, let k = T61HTTP.key(from: r.headers["set-cookie"]) {
                key = k
                T61Key.save(k)
                loginMessage = ""
                base = a
                fails = 0
                phase = .connecting
                _ = await pollState()
                return
            }
            refused = true
            let wait = ((try? JSONSerialization.jsonObject(with: r.data)) as? [String: Any])?["wait"] as? Int
            loginMessage = (wait ?? 0) > 0 ? "続けて間違えたため、\(wait ?? 0)秒待ってください"
                                           : "パスコードが違います"
            break
        }
        if !refused { loginMessage = "パソコンに接続できません" }
    }

    /// 操作を送る。結果は次の状態で画面に出る。
    func command(_ name: String, _ value: Any? = nil) {
        guard let base, let url = URL(string: base), let key else { return }
        var body: [String: Any] = ["name": name]
        if let value { body["value"] = value }
        Task {
            _ = try? await http.send(url, "/api/do", key: key, body: body)
            try? await Task.sleep(nanoseconds: 350_000_000)
            _ = await pollState()
        }
    }

    func setVolume(_ v: Double, done: Bool) {
        volumeHold = Date().addingTimeInterval(1.5)
        state.volume = v
        if done { command("volume", Int(v)) }
    }

    func setSound(_ to: String) {
        state.sound = to
        command("sound", to)
        updateListening()
    }

    // MARK: 取りに行く

    private func pollState() async -> UInt64 {
        let pause: UInt64 = foreground ? 500_000_000 : live ? 1_000_000_000 : 5_000_000_000
        // テザリングが切れたら、時間切れを待たずに別の住所へ移る
        if let now = base, T61Address.isTether(now), !T61Address.tethering() {
            move(to: candidates.first)
        }
        guard let base, let url = URL(string: base), let key else { return pause }
        do {
            let r = try await http.send(url, "/api/state", key: key, timeout: 4)
            guard self.key == key else { return pause }
            if r.status == 401 { lockedOut(); return pause }
            guard r.status == 200 else { throw URLError(.badServerResponse) }
            var s = try JSONDecoder().decode(T61State.self, from: r.data)
            if Date() < volumeHold { s.volume = state.volume }
            state = s
            succeeded(base)
            updateListening()
        } catch {
            if !Task.isCancelled { failed(base) }
        }
        return pause
    }

    private func pollCircles() async -> UInt64 {
        guard foreground, phase == .online, state.isRunning, let base,
              let url = URL(string: base), let key else {
            if !circles.isEmpty, !state.isRunning { circles = [] }
            return 1_000_000_000
        }
        let r = try? await http.send(url, "/api/points?mini", key: key)
        if let r, r.status == 200,
           let c = try? JSONDecoder().decode([T61Circle].self, from: r.data) {
            circles = c
        }
        return 1_000_000_000
    }

    /// パソコンの住所の一覧をもらっておく。圏外などでつながらなく
    /// なったとき、テザリング側の住所へ自動で移れるようにする。
    private func pollAddresses() async -> UInt64 {
        guard phase == .online, let base, let url = URL(string: base), let key else {
            return 2_000_000_000
        }
        let r = try? await http.send(url, "/api/addrs", key: key)
        if let r, r.status == 200,
           let list = try? JSONDecoder().decode([String].self, from: r.data) {
            learn(list, port: url.port ?? T61Address.port)
        }
        return 30_000_000_000
    }

    /// たまった位置を渡す。切れていた間のぶんは、続けて送る。
    private func sendPositions() async -> UInt64 {
        let pause: UInt64 = 5_000_000_000
        guard phase == .online, let location, let base, let url = URL(string: base), let key
        else { return pause }
        let points = location.batch()
        let fixes = location.logging && location.fixesDirty && location.tableVersion != nil
        if points.isEmpty, !fixes { return pause }
        var body: [String: Any] = ["now": Date().timeIntervalSince1970, "p": points]
        if fixes { body["fixes"] = location.fixesToSend() }
        let r = try? await http.send(url, "/api/pos", key: key, body: body, timeout: 6)
        guard let r else { return pause }
        if positionUnsupported != (r.status == 404) { positionUnsupported = r.status == 404 }
        if r.status == 200 {
            location.sent(points.count)
            if fixes { location.fixesSent() }
        }
        return r.status == 200 && points.count >= 300 ? 300_000_000 : pause
    }

    /// パソコンに新しい kp の表があれば受け取る（つないだ時と、10 分ごと）。
    private func pollTable() async -> UInt64 {
        guard phase == .online, let location, let have = location.tableVersion,
              let base, let url = URL(string: base), let key else { return 2_000_000_000 }
        let r = try? await http.send(url, "/api/kp?v=\(have)", key: key, timeout: 20)
        guard let r else { return 30_000_000_000 }
        if r.status == 200 { await location.receive(r.data) }
        return 600_000_000_000
    }

    private func learn(_ list: [String], port: Int) {
        learned = T61Address.merge(new: list, port: port, old: learned)
        UserDefaults.standard.set(learned, forKey: "t61.learned")
    }

    private func succeeded(_ from: String) {
        guard from == base else { return }
        fails = 0
        if phase != .online { phase = .online }
        if UserDefaults.standard.string(forKey: "t61.last") != from {
            UserDefaults.standard.set(from, forKey: "t61.last")
        }
    }

    private func failed(_ from: String) {
        guard from == base, phase != .login, phase != .setup else { return }
        fails += 1
        if fails >= 3, phase != .offline { phase = .offline }
        guard fails % 2 == 0 else { return }
        // 2 回続けてだめなら、次の住所を試す
        let c = candidates
        let i = c.firstIndex(of: from) ?? -1
        if !c.isEmpty { move(to: c[(i + 1) % c.count]) }
    }

    private func move(to next: String?) {
        guard let next, next != base else { return }
        base = next
    }

    /// 自動で覚えた住所と、前回つながった所を消す（入力した住所と合鍵は残す）。
    func forgetAddresses() {
        learned = []
        UserDefaults.standard.removeObject(forKey: "t61.learned")
        UserDefaults.standard.removeObject(forKey: "t61.last")
        open()
    }

    private func lockedOut() {
        key = nil
        T61Key.save(nil)
        phase = .login
        loginMessage = "パスコードを入力してください"
        stopListening()
    }

    // MARK: 音

    private func updateListening() {
        let want = key != nil && state.isReady && (state.sound ?? "phone") != "pc"
        if !want {
            if audioTask != nil { stopListening() }
        } else if audioTask == nil, !tasks.isEmpty {
            gaps = 0
            listening = true
            player.start()
            audioTask = Task { [weak self] in
                var since: Int?
                var errors = 0
                while !Task.isCancelled {
                    let last = since
                    guard let next = await Self.step(self, { await $0.fetchAudio(since: last) })
                    else { return }
                    switch next {
                    case .got(let n):
                        since = n
                        errors = 0
                    case .failed:
                        errors += 1
                        let ms = min(300 * errors, 3000)
                        try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
                    }
                }
            }
        }
    }

    private enum AudioStep { case got(Int), failed }

    private func fetchAudio(since: Int?) async -> AudioStep {
        guard let base, let url = URL(string: base), let key else { return .failed }
        let path = "/api/audio" + (since.map { "?since=\($0)" } ?? "")
        do {
            let r = try await http.send(url, path, key: key, timeout: 8)
            if Task.isCancelled { return .failed }
            if r.status == 401 { if self.key == key { lockedOut() }; return .failed }
            guard r.status == 200, let next = r.number("X-Next"),
                  let count = r.number("X-Count"), let rate = r.number("X-Rate")
            else { throw URLError(.badServerResponse) }
            player.push(Self.samples(r.data), count: count, rate: Double(rate))
            if from(base) { fails = 0 }
            return .got(next)
        } catch {
            if !Task.isCancelled { failed(base) }
            return .failed
        }
    }

    private func from(_ b: String) -> Bool { b == base }

    /// 16bit リトルエンディアンの並び → 数。
    nonisolated static func samples(_ d: Data) -> [Int16] {
        let b = [UInt8](d)
        return (0..<(b.count / 2)).map { i in
            Int16(bitPattern: UInt16(b[2 * i]) | (UInt16(b[2 * i + 1]) << 8))
        }
    }

    private func stopListening() {
        audioTask?.cancel()
        audioTask = nil
        listening = false
        player.stop()
    }
}
