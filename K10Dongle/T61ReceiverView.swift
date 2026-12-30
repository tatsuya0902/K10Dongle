import SwiftUI
import UIKit

/// 「T61受信」の画面。パソコンの T61受信ソフトの表示・操作・音を、
/// アプリの画面として出す（Webページの表示ではない）。
///
/// 中身が変わっても、部品の大きさと位置は変えない。文字が長い
/// ときは末尾を省き、警告は通話の一覧の上に重ねて出す。
struct T61ReceiverView: View {
    let onClose: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var link = T61Link()
    @StateObject private var location = T61Location()
    @StateObject private var live = T61LiveActivity()
    @AppStorage("t61.carPlay") private var carPlay = true
    @AppStorage("t61.showKp") private var showKp = true
    @AppStorage("t61.logPosition") private var logPosition = true
    @State private var showingKp = false
    @State private var showingSettings = false
    @State private var askingStop = false
    @AppStorage("t61.keepAwake") private var keepAwake = true

    var body: some View {
        ZStack {
            T61Style.back.ignoresSafeArea()
            switch link.phase {
            case .setup:
                T61SetupView(link: link, onBack: onClose)
            case .login:
                T61LoginView(link: link, onBack: onClose,
                             onAddress: { showingSettings = true })
            default:
                GeometryReader { g in
                    ScrollView {
                        if g.size.width > g.size.height {
                            landscape
                        } else {
                            portrait
                        }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                }
            }
        }
        .foregroundStyle(T61Style.text)
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showingSettings) {
            T61SettingsView(link: link, location: location,
                            keepAwake: $keepAwake, showKp: $showKp, logPosition: $logPosition,
                            carPlay: $carPlay, live: live)
        }
        .sheet(isPresented: $showingKp) { T61KpSheet(location: location) }
        .alert("受信を止めますか？", isPresented: $askingStop) {
            Button("停止", role: .destructive) { link.command("stop") }
            Button("やめる", role: .cancel) {}
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = keepAwake
            link.location = location
            location.logging = logPosition
            link.open()
            if showKp || logPosition { location.start() }
            if carPlay { live.start(link: link, location: location) }
        }
        .onDisappear {
            live.stop()
            link.close()
            location.stop()
            UIApplication.shared.isIdleTimerDisabled = false
        }
        .onChange(of: keepAwake) { _, on in
            UIApplication.shared.isIdleTimerDisabled = on
        }
        .onChange(of: scenePhase) { _, p in
            link.foreground = p == .active
            // 記録しないときは、裏では位置を取らない（電池のため）
            if p == .active, showKp || logPosition { location.start() }
            if p == .background, !logPosition { location.stop() }
        }
        .onChange(of: carPlay) { _, on in
            if on { live.start(link: link, location: location) } else { live.stop() }
        }
        .onChange(of: showKp) { _, _ in updateLocation() }
        .onChange(of: logPosition) { _, _ in updateLocation() }
    }

    private func updateLocation() {
        location.logging = logPosition
        if showKp || logPosition { location.start() } else { location.stop() }
    }

    // MARK: 並び

    /// 横向き（主に使う形）。17 Pro Max では 1 画面に全部入る。
    private var landscape: some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(spacing: 6) {
                topBar
                lamp(nameSize: 46)
                if showKp { kpRow }
                syncRows
                calls(showKp ? 2 : 6)
            }
            .frame(maxWidth: .infinity)
            VStack(spacing: 14) {
                operations
                circles(170)
                volume
                output
            }
            .frame(width: 354)
        }
        .padding(.top, 8)
        .padding(.horizontal, 4)
    }

    private var portrait: some View {
        VStack(spacing: 10) {
            topBar
            lamp(nameSize: 36)
            if showKp { kpRow }
            syncRows
            operations
            circles(190)
            volume
            output
            calls(showKp ? 3 : 7)
        }
        .padding(.horizontal, 12)
    }

    // MARK: 部品

    private var topBar: some View {
        HStack(spacing: 2) {
            Button(action: onClose) { T61Style.barIcon("chevron.left") }
            .accessibilityLabel("受信機の画面へ戻る")
            Text(batteryText)
                .fontWeight(.semibold)
                .foregroundStyle(batteryLow ? T61Style.alert : T61Style.text)
            Spacer(minLength: 4)
            Text(statusText).foregroundStyle(T61Style.sub)
            Button { T61Orientation.flip() } label: { T61Style.barIcon("rotate.right") }
                .accessibilityLabel("横と縦を切り替える")
            Button { showingSettings = true } label: { T61Style.barIcon("gearshape") }
            .accessibilityLabel("設定")
        }
        .font(.system(size: 15))
        .monospacedDigit()
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .frame(height: 46)
    }

    /// 声が出ると色が付く枠。大きさは固定で、中の行は上下の余白が同じになるように中央へ置く。
    /// 使わない行は場所を取らない（空の行を残すと、中身が上に寄って見える）。
    private func lamp(nameSize: CGFloat) -> some View {
        let v = lampText
        let extra = candidateText.trimmingCharacters(in: .whitespaces)
        return VStack(spacing: 2) {
            if v.unit.isEmpty {
                lampLine(v.title, nameSize, .bold, least: 0.5)
            } else {
                lampLine(v.title, nameSize * 0.72, .bold, least: 0.5)
                lampLine(v.unit, 27, .bold, least: 0.5)
            }
            if !v.detail.trimmingCharacters(in: .whitespaces).isEmpty {
                lampLine(v.detail, v.unit.isEmpty ? 21 : 18, .regular, least: 0.6)
            }
            if !extra.isEmpty { lampLine(extra, 17, .semibold, least: 0.6) }
        }
        .monospacedDigit()
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity)
        .frame(height: 128)
        .foregroundStyle(v.ink)
        .background(v.color, in: RoundedRectangle(cornerRadius: 14))
    }

    private func lampLine(_ text: String, _ size: CGFloat, _ weight: Font.Weight,
                          least: CGFloat) -> some View {
        Text(text)
            .font(.system(size: size, weight: weight))
            .lineLimit(1)
            .minimumScaleFactor(least)
            .frame(height: (size * 1.25).rounded())
    }

    /// 消防の局名を、本部の名前と、車両名・番号（推定のときは波の名前）に分ける。
    /// 「大阪市消防局 救急 平野123」→ 2段。空白の無い名前は1段のまま。
    static func splitName(_ name: String) -> (team: String, unit: String) {
        var rest = name, mark = ""
        if rest.hasPrefix("推定　") {
            mark = "推定"
            rest = String(rest.dropFirst(3))
        }
        let parts = rest.split(separator: " ", maxSplits: 1).map(String.init)
        let unit = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
        return (parts.first ?? rest, [mark, unit].filter { !$0.isEmpty }.joined(separator: "　"))
    }

    /// 走っている道と kp。運転中に一目で読めるよう、kp は大きく出す。
    /// 押すと、標識の数字に合わせる画面を出す。
    private var kpRow: some View {
        Button { showingKp = true } label: {
            HStack(spacing: 10) {
                if let p = location.place {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 8) {
                            Text(p.road).font(.system(size: 26, weight: .bold))
                            Text(p.dir > 0 ? "下り" : "上り").font(.system(size: 20, weight: .semibold))
                                .foregroundStyle(T61Style.sub)
                        }
                        .frame(height: 36)
                        tunnelText(p).frame(height: 26)
                        Text(p.company ?? " ").font(.system(size: 15)).foregroundStyle(T61Style.sub)
                            .frame(height: 20)
                    }
                    Spacer(minLength: 4)
                    VStack(alignment: .trailing, spacing: 0) {
                        Text(p.guessed ? "推定" : p.sure ? " " : "約")
                            .font(.system(size: 15)).foregroundStyle(T61Style.sub).frame(height: 18)
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text(String(format: "%.1f", p.kp)).font(.system(size: 58, weight: .heavy))
                                .monospacedDigit()
                            Text("kp").font(.system(size: 22, weight: .semibold)).foregroundStyle(T61Style.sub)
                        }
                        .frame(height: 64)
                    }
                    .layoutPriority(1)
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(location.leftText == nil ? kpNote : "接続路・休憩施設など")
                            .font(.system(size: location.leftText == nil ? 17 : 26, weight: .semibold))
                        Text(location.leftText ?? " ").font(.system(size: 18)).foregroundStyle(T61Style.sub)
                    }
                    Spacer(minLength: 0)
                }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity)
            .frame(height: 96)
            .background(T61Style.plate, in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func tunnelText(_ p: T61KpTracker.Place) -> some View {
        let text: String
        if let n = p.tunnel {
            text = p.ahead <= 0 ? "\(n)の中" : "\(n)まで\(String(format: "%.1f", p.ahead))km"
        } else {
            text = " "
        }
        return Text(text)
            .font(.system(size: 19, weight: .semibold))
            .foregroundStyle(p.tunnel != nil && p.ahead <= 0 ? T61Style.play : T61Style.text)
    }

    private var kpNote: String {
        switch location.status {
        case .denied: return "位置情報が許可されていません（iPhoneの設定で変更）"
        case .waiting: return "現在地を探しています"
        default: return "高速道路の外、またはデータにない道路です"
        }
    }

    private var syncRows: some View {
        VStack(spacing: 0) {
            ForEach(0..<2, id: \.self) { i in
                syncRow(band(i), side: i == 0 ? "基地局" : "車両")
            }
        }
        .font(.system(size: 15))
        .frame(height: 52)
    }

    private func syncRow(_ b: T61State.Band?, side: String) -> some View {
        let all = b?.sync ?? []
        let shown = all.prefix(3).sorted { (Double($0.f) ?? 0) < (Double($1.f) ?? 0) }
        return HStack(spacing: 9) {
            Text(side).foregroundStyle(T61Style.sub).frame(width: 48, alignment: .leading)
            if b?.lost == true {
                Text("電波なし（トンネル・圏外など）")
                    .fontWeight(.bold)
                    .padding(.horizontal, 8)
                    .background(T61Style.warn, in: RoundedRectangle(cornerRadius: 6))
            } else if all.isEmpty {
                Text("—").foregroundStyle(T61Style.sub)
            } else {
                ForEach(Array(shown.enumerated()), id: \.offset) { _, s in
                    T61Freq(freq: s.f, quality: s.q, strong: s.v)
                }
                if all.count > 3 {
                    Text("ほか\(all.count - 3)").foregroundStyle(T61Style.sub)
                }
            }
            Spacer(minLength: 0)
        }
        .lineLimit(1)
        .frame(height: 26)
    }

    private var operations: some View {
        let s = link.state
        let busy = s.isRunning || s.isStopping
        return HStack(spacing: 8) {
            T61Button("NEXCO", selected: s.profile == "nexco") { link.command("profile", "nexco") }
                .disabled(busy)
            T61Button("消防", selected: s.profile == "fire") { link.command("profile", "fire") }
                .disabled(busy)
            T61Button(s.isStopping ? "停止中…" : s.isRunning ? "■ 停止" : "● 開始",
                      color: s.isRunning ? T61Style.stop : T61Style.go) {
                if link.state.isRunning { askingStop = true } else { link.command("start") }
            }
            .disabled(s.isStopping)
        }
        .disabled(link.phase != .online)
    }

    private func circles(_ size: CGFloat) -> some View {
        HStack(spacing: 14) {
            ForEach(0..<2, id: \.self) { i in
                let c = link.circles.indices.contains(i) ? link.circles[i] : nil
                VStack(spacing: 0) {
                    T61CircleView(points: c?.p ?? [], note: circleNote(i))
                        .frame(width: size, height: size)
                    circleLabel(i, c).frame(height: 22)
                }
                .frame(maxWidth: .infinity)
            }
        }
    }

    private func circleLabel(_ i: Int, _ c: T61Circle?) -> some View {
        let f = Double((c?.freq ?? "").split(separator: " ").first.map(String.init) ?? "")
        let hit = band(i)?.sync?.first { Double($0.f) == f && f != nil }
        return HStack(spacing: 6) {
            Text(i == 0 ? "基地局" : "車両").foregroundStyle(T61Style.sub)
            if let hit {
                T61Freq(freq: hit.f, quality: hit.q, strong: true)
            } else if f != nil {
                Text("同期なし")
            }
        }
        .font(.system(size: 15))
        .lineLimit(1)
    }

    private var volume: some View {
        let v = link.state.volume ?? 100
        return HStack(spacing: 10) {
            Text("音量 \(Int(v))%")
                .monospacedDigit()
                .frame(width: 88, alignment: .leading)
            Slider(value: Binding(get: { link.state.volume ?? 100 },
                                  set: { link.setVolume($0, done: false) }),
                   in: 0...400, step: 10) { editing in
                if !editing { link.setVolume(link.state.volume ?? 100, done: true) }
            }
            .accessibilityLabel("音量")
            T61Button(link.state.muted == true ? "消音中" : "消音",
                      selected: link.state.muted == true) {
                link.command("mute", link.state.muted != true)
            }
            .frame(width: 80)
        }
        .font(.system(size: 16))
        .frame(height: 50)
    }

    private var output: some View {
        HStack(spacing: 8) {
            ForEach([("phone", "スマホ"), ("pc", "パソコン"), ("both", "両方")], id: \.0) { id, name in
                T61Button(name, selected: link.state.sound == id, height: 44) {
                    link.setSound(id)
                }
            }
        }
    }

    private func calls(_ rows: Int) -> some View {
        let list = link.state.calls ?? []
        return VStack(spacing: 0) {
            ForEach(0..<rows, id: \.self) { i in
                Text(list.indices.contains(i) ? callText(list[i]) : i == 0 ? "まだ通話はありません" : " ")
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: 26)
            }
        }
        .font(.system(size: 15))
        .monospacedDigit()
        .foregroundStyle(T61Style.sub)
        .overlay(alignment: .bottom) {
            if !warnings.isEmpty {
                Text(warnings.joined(separator: "\n"))
                    .font(.system(size: 15))
                    .foregroundStyle(T61Style.text)
                    .lineLimit(5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(T61Style.warn, in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    // MARK: 文字

    private func band(_ i: Int) -> T61State.Band? {
        guard let b = link.state.bands, b.indices.contains(i) else { return nil }
        return b[i]
    }

    private func callText(_ c: T61State.Call) -> String {
        let who = (c.name ?? "").isEmpty ? (c.freq ?? "") : (c.name ?? "")
        return [String((c.time ?? "").prefix(5)), c.side ?? "", who,
                "\(Int((c.sec ?? 0).rounded()))秒"]
            .filter { !$0.isEmpty }.joined(separator: "　")
    }

    private var batteryLow: Bool {
        guard let b = link.state.battery, let p = b.percent else { return false }
        return b.plugged != true && p <= 20
    }

    private var batteryText: String {
        guard let b = link.state.battery, let p = b.percent else { return "PC 残量不明" }
        if b.charging == true { return "PC充電中 \(Int(p))%" }
        if b.plugged == true { return "PC電源 \(Int(p))%" }
        guard let left = b.left_sec, left > 0 else { return "PC \(Int(p))%" }
        let m = Int(left / 60)
        return "PC \(Int(p))%（約\(m >= 60 ? "\(m / 60)時間\(m % 60)分" : "\(m)分")）"
    }

    private var statusText: String {
        if link.phase != .online { return "未接続" }
        let s = link.state
        if s.isStopping { return "停止しています…" }
        guard s.isRunning else { return "停止中" }
        return "\(s.test == true ? "録音テスト" : "受信中") \(s.elapsed ?? "")"
    }

    private var warnings: [String] {
        var w = link.state.warnings ?? []
        if batteryLow { w.insert("パソコンのバッテリーが少なくなっています", at: 0) }
        return w
    }

    private func circleNote(_ i: Int) -> String {
        if link.phase != .online { return "未接続" }
        if !link.state.isRunning { return "停止中" }
        return band(i)?.lost == true ? "電波なし" : "待機中"
    }

    /// 位置と免許から見た会社の候補。電波の中身で分かった名前と食い違っても、両方出す
    private var candidateText: String {
        guard link.phase == .online, link.state.profile == "nexco", let l = link.state.lamp,
              l.kind != "play" else { return " " }
        let c = location.companies(l.freq)
        return c.isEmpty ? " " : "候補　" + c.joined(separator: " ＞ ")
    }

    private var lampText: (title: String, unit: String, detail: String, color: Color, ink: Color) {
        let quiet = T61Style.idle, dim = T61Style.idleInk
        switch link.phase {
        case .online: break
        case .offline:
            return ("接続できません", "", "受信は続いています。電波が戻れば自動で再接続します", quiet, dim)
        default:
            return ("接続中…", "", link.base ?? "", quiet, dim)
        }
        guard let l = link.state.lamp else {
            return link.state.isRunning ? ("待機中", "", "声が流れると光ります", quiet, dim)
                                        : ("停止中", "", " ", quiet, dim)
        }
        let name = l.name ?? "", freq = l.freq ?? "", play = l.kind == "play"
        let title = !name.isEmpty ? name : play ? "記録を再生中" : freq
        let detail = [l.side ?? "", name.isEmpty ? "" : freq]
            .filter { !$0.isEmpty }.joined(separator: "　")
        if play { return (title, "", detail, T61Style.play, .black) }
        // 消防は、本部の名前と車両名・番号を2段に分ける。高速は会社と道の名前なので分けない
        let two = link.state.profile == "nexco" || name.isEmpty ? (team: title, unit: "")
                                                                : Self.splitName(name)
        return (two.team, two.unit, detail, l.kind == "car" ? T61Style.car : T61Style.base, .white)
    }
}

// MARK: - 小さな部品

enum T61Style {
    static func rgb(_ v: UInt32) -> Color {
        Color(red: Double((v >> 16) & 255) / 255, green: Double((v >> 8) & 255) / 255,
              blue: Double(v & 255) / 255)
    }
    static let back = rgb(0x16181B), key = rgb(0x343841), line = rgb(0x3B3F48)
    static let text = rgb(0xF2F2EF), sub = rgb(0xAEB3BA), alert = rgb(0xFF8A80)
    static let base = rgb(0x1F5FD1), car = rgb(0x178A4A), play = rgb(0xFF9F1C)
    static let idle = rgb(0x2A2F2C), idleInk = rgb(0xAAB4AE)
    static let go = rgb(0x1E6B3A), stop = rgb(0xA83232), on = rgb(0x2B5F92)
    static let warn = rgb(0x5A2A12), dot = rgb(0x3ECF6E), plate = rgb(0x121316)

    /// 上の帯のボタン。絵の周りの余白まで押せるようにする
    @MainActor
    static func barIcon(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 22, weight: .semibold))
            .frame(width: 54, height: 46)
            .contentShape(Rectangle())
    }

    static func quality(_ q: String) -> (mark: String, color: Color, name: String) {
        switch q {
        case "good": return ("●", rgb(0x3ECF6E), "良い")
        case "weak": return ("▲", rgb(0xFFB84D), "弱い")
        default: return ("✕", rgb(0xFF7B6B), "悪い")
        }
    }
}

/// 質の印つきの周波数。
struct T61Freq: View {
    let freq: String
    let quality: String
    let strong: Bool

    var body: some View {
        let q = T61Style.quality(quality)
        HStack(spacing: 3) {
            Text(q.mark).font(.system(size: 11)).foregroundStyle(q.color)
            Text(freq)
                .monospacedDigit()
                .fontWeight(strong ? .bold : .regular)
                .foregroundStyle(strong ? Color.white : T61Style.sub)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(freq) \(q.name)")
    }
}

struct T61Button: View {
    let title: String
    var selected = false
    var color: Color?
    var height: CGFloat = 50
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled

    init(_ title: String, selected: Bool = false, color: Color? = nil,
         height: CGFloat = 50, action: @escaping () -> Void) {
        self.title = title
        self.selected = selected
        self.color = color
        self.height = height
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 17, weight: selected || color != nil ? .bold : .regular))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(maxWidth: .infinity)
                .frame(height: height)
                .background(color ?? (selected ? T61Style.on : T61Style.key),
                            in: RoundedRectangle(cornerRadius: 12))
                .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0.45)
    }
}

/// 同期の円。4 か所に固まっていれば良好。
struct T61CircleView: View {
    let points: [[Double]]
    let note: String

    var body: some View {
        Canvas { ctx, size in
            let m = size.width / 2, r = size.width * 0.3
            var cross = Path()
            cross.move(to: CGPoint(x: 4, y: m))
            cross.addLine(to: CGPoint(x: size.width - 4, y: m))
            cross.move(to: CGPoint(x: m, y: 4))
            cross.addLine(to: CGPoint(x: m, y: size.height - 4))
            cross.addEllipse(in: CGRect(x: m - r, y: m - r, width: 2 * r, height: 2 * r))
            ctx.stroke(cross, with: .color(T61Style.line), lineWidth: 1)
            var goal = Path()
            for k in [1.0, 3.0, 5.0, 7.0] {
                let x = m + r * cos(k * .pi / 4), y = m - r * sin(k * .pi / 4)
                goal.move(to: CGPoint(x: x - 4, y: y))
                goal.addLine(to: CGPoint(x: x + 4, y: y))
                goal.move(to: CGPoint(x: x, y: y - 4))
                goal.addLine(to: CGPoint(x: x, y: y + 4))
            }
            ctx.stroke(goal, with: .color(T61Style.sub), lineWidth: 1.5)
            var dots = Path()
            for p in points where p.count >= 2 {
                let x = min(size.width - 3, max(3, m + p[0] / 100 * r))
                let y = min(size.height - 3, max(3, m - p[1] / 100 * r))
                dots.addEllipse(in: CGRect(x: x - 2.4, y: y - 2.4, width: 4.8, height: 4.8))
            }
            ctx.fill(dots, with: .color(T61Style.dot.opacity(0.6)))
        }
        .background(T61Style.plate, in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            if points.isEmpty {
                Text(note).font(.system(size: 15)).foregroundStyle(T61Style.sub)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(points.isEmpty ? note : "同期の円")
    }
}

// MARK: - 接続先・パスコード・設定

struct T61SetupView: View {
    @ObservedObject var link: T61Link
    let onBack: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                T61AddressSection(link: link)
                Section {
                    Button("接続") { link.open() }
                        .disabled(T61Address.parse(link.hosts).isEmpty)
                }
            }
            .navigationTitle("T61受信")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("戻る", action: onBack) }
            }
        }
    }
}

struct T61AddressSection: View {
    @ObservedObject var link: T61Link

    var body: some View {
        Section {
            TextField("例 100.101.102.103", text: $link.hosts)
                .keyboardType(.numbersAndPunctuation)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        } header: {
            Text("パソコンのアドレス")
        } footer: {
            Text("T61受信ソフトの「スマホ」画面に出ている、Tailscale（100.で始まる方）を入れます。テザリングのアドレスは、一度接続すれば自動で覚えて、テザリング中だけ使います。空白で区切って複数入れることもできます。")
        }
    }
}

struct T61LoginView: View {
    @ObservedObject var link: T61Link
    let onBack: () -> Void
    let onAddress: () -> Void
    @State private var pin = ""
    @State private var busy = false
    @FocusState private var focused: Bool

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                HStack {
                    Button("戻る", action: onBack)
                    Spacer()
                    Button("接続先", action: onAddress)
                }
                Text("パソコンの「スマホ」画面に出ている\n6桁のパスコードを入力してください")
                    .multilineTextAlignment(.center)
                TextField("パスコード", text: $pin)
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.center)
                    .font(.system(size: 32, weight: .semibold))
                    .monospacedDigit()
                    .frame(width: 240, height: 56)
                    .background(T61Style.plate, in: RoundedRectangle(cornerRadius: 12))
                    .focused($focused)
                T61Button("開く", selected: true) {
                    busy = true
                    Task {
                        await link.login(pin)
                        pin = ""
                        busy = false
                    }
                }
                .frame(width: 240)
                .disabled(pin.count < 6 || busy)
                Text(link.loginMessage).foregroundStyle(T61Style.alert).frame(height: 24)
            }
            .padding(16)
        }
        .onAppear { focused = true }
    }
}

struct T61SettingsView: View {
    @ObservedObject var link: T61Link
    @ObservedObject var location: T61Location
    @Binding var keepAwake: Bool
    @Binding var showKp: Bool
    @Binding var logPosition: Bool
    @Binding var carPlay: Bool
    @ObservedObject var live: T61LiveActivity
    @Environment(\.dismiss) private var dismiss
    @State private var before = ""
    /// 打っている途中の文字。数として読めたときだけ、その場で使う
    @State private var holdText = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("交信中の音楽", selection: $link.others) {
                        Text("停止").tag(T61Player.Others.stop)
                        Text("音量を下げる").tag(T61Player.Others.duck)
                        Text("そのまま").tag(T61Player.Others.keep)
                    }
                    HStack {
                        Text("音楽を戻すまで")
                        Spacer()
                        TextField("秒数", text: $holdText)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 100)
                        Text("秒")
                    }
                    .disabled(link.others == .keep)
                    if let routes = link.state.routes, !routes.isEmpty {
                        Picker("再生する帯域", selection: Binding(
                            get: { link.state.route ?? 0 },
                            set: { link.command("route", $0) })) {
                                ForEach(Array(routes.enumerated()), id: \.offset) { i, name in
                                    Text(name).tag(i)
                                }
                            }
                    }
                } header: {
                    Text("音")
                } footer: {
                    Text(link.listening ? "スマホから出力中（途切れ \(link.gaps)回）" : "スマホからは再生していません")
                }
                Section {
                    Toggle("開いている間は画面を消さない", isOn: $keepAwake)
                    Toggle("CarPlayとロック画面に出す", isOn: $carPlay)
                } header: {
                    Text("画面")
                } footer: {
                    Text(live.problem ?? "走行位置と鳴っている局を小さく出します。CarPlayに出るのはiOS 26以降です。操作はiPhoneで行います。")
                }
                Section {
                    Toggle("走行位置（kp）を出す", isOn: $showKp)
                    Toggle("受信の記録に位置を付ける", isOn: $logPosition)
                    if logPosition {
                        LabeledContent("パソコンに渡した位置",
                                       value: link.positionUnsupported ? "パソコン側のソフトが古いです"
                                                                       : "\(location.sentCount)件")
                    }
                    LabeledContent("kpデータ", value: location.tableVersion.map(T61KpTable.dateText) ?? "—")
                    if location.fixCount > 0 {
                        Button("標識で合わせた記録を消す（\(location.fixCount)件）", role: .destructive) {
                            location.clearFixes()
                        }
                    }
                } footer: {
                    Text("位置を送る先は、接続中の自分のパソコンだけです。付けない設定にすると、iPhone の中だけで使います。「約」は手がかりの少ない道、「推定」はトンネルなどで GPS が切れている間の値です。kp は公開資料からの推定で、標識とずれることがあります。出典：© OpenStreetMap contributors（ODbL）、国土交通省 国土数値情報（CC BY 4.0）・道路台帳・道路基準点案内システム、警察庁 交通事故統計情報のオープンデータを加工")
                }
                Section {
                    Button("録音で受信テスト") {
                        link.command("replay")
                        dismiss()
                    }
                    .disabled(link.phase != .online || link.state.isRunning)
                } footer: {
                    Text("パソコンにある実際の交信を再生します。最初の声までは約6秒です。")
                }
                ForEach(Array((link.state.bands ?? []).enumerated()), id: \.offset) { _, b in
                    Section(b.title ?? "") {
                        ProgressView(value: min(100, max(0, b.level ?? 0)), total: 100)
                        ForEach(Array((b.lines ?? []).enumerated()), id: \.offset) { _, t in
                            Text(t).font(.footnote)
                        }
                    }
                }
                T61AddressSection(link: link)
                Section {
                    LabeledContent(link.phase == .online ? "今の接続先" : "接続を試している先",
                                   value: link.base ?? "—")
                    LabeledContent("再生する局", value: link.state.foot ?? "—")
                    if !link.learned.isEmpty {
                        Button("自動で覚えたアドレスを消す（\(link.learned.count)件）", role: .destructive) {
                            link.forgetAddresses()
                        }
                    }
                }
            }
            .navigationTitle("設定")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("閉じる") { dismiss() } }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            before = link.hosts
            holdText = Self.text(link.holdSec)
        }
        .onChange(of: holdText) { _, t in
            if let v = Self.seconds(t) { link.holdSec = v }
        }
        .onDisappear { if link.hosts != before { link.open() } }
    }
}

/// 標識の数字に合わせる画面。
struct T61KpSheet: View {
    @ObservedObject var location: T61Location
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""

    var body: some View {
        NavigationStack {
            Form {
                if let p = location.place {
                    Section {
                        LabeledContent("今の表示", value: "\(p.road) \(p.dir > 0 ? "下り" : "上り") \(String(format: "%.1f", p.kp))kp")
                        Button("今ちょうど \(Int(p.kp.rounded())).0 の標識") {
                            location.calibrate(to: p.kp.rounded())
                            dismiss()
                        }
                    } footer: {
                        Text("緑の1kmごとの標識の横を通った瞬間に押すと、いちばん近い整数に合わせます。")
                    }
                    Section {
                        HStack {
                            TextField("標識の数字", text: $text).keyboardType(.decimalPad)
                            Button("合わせる") {
                                if let v = T61SettingsView.seconds(text) { location.calibrate(to: v) }
                                dismiss()
                            }
                            .disabled(T61SettingsView.seconds(text) == nil)
                        }
                    } footer: {
                        Text("1km以上ずれているときは、こちらに数字を入れてください。運転中は操作せず、同乗の方にお願いしてください。")
                    }
                } else {
                    Text("高速道路を走っているときに使えます。")
                }
            }
            .navigationTitle("kpを合わせる")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("閉じる") { dismiss() } }
            }
        }
        .preferredColorScheme(.dark)
    }
}

extension T61SettingsView {
    static func seconds(_ t: String) -> Double? {
        guard let v = Double(t.replacingOccurrences(of: ",", with: ".")),
              v.isFinite, v >= 0 else { return nil }
        return v
    }
    static func text(_ v: Double) -> String {
        v == v.rounded() && v < 1e9 ? String(Int(v)) : String(v)
    }
}

// MARK: - 画面の向き

/// 向きの許可は Info.plist だけで決め、アプリ全体で普通に回転させる。
/// 画面ごとに許可を切り替える形は、実機で効かなかった。
@MainActor
enum T61Orientation {
    /// 横と縦を入れ替える。iPhone の「画面縦向きのロック」中でも使える。
    static func flip() {
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            let to: UIInterfaceOrientationMask =
                scene.interfaceOrientation.isLandscape ? .portrait : .landscapeRight
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: to)) { _ in }
        }
    }
}
