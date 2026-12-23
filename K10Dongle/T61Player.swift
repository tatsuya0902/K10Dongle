import Foundation
import AVFoundation

/// 「T61受信」の音を鳴らす側。
///
/// 交信の無い間は、ほかのアプリの音楽と重なってよい設定
/// （mixWithOthers）で無音を流し続け、アプリが裏でも動き続ける
/// ようにする。声が来たら、ほかの音を止める設定で音声セッションを
/// 開き直し、声が終わって holdSec たったら元へ戻す（止めたことを
/// 知らせて閉じるので、音楽アプリは続きから鳴らし始める）。
///
/// iOS は、裏にいるアプリがほかの音を止めることを許さない
/// （cannotInterruptOthers）。そのときは下げる設定（duckOthers）に
/// 切り替える。止める・下げるは、セッションを有効にした時に始まり、
/// 無効にした時に終わる決まりなので、切り替えのたびに開き直す。
///
/// 切り替えに使う時間は、鳴らし始めのためらい（lead）の中に収まる。
final class T61Player {
    /// 交信中、ほかのアプリの音をどうするか
    enum Others: String { case stop, duck, keep }
    var others: Others {
        get { queue.sync { othersMode } }
        set { queue.async { self.othersMode = newValue } }
    }
    /// 声が終わってから、ほかの音を戻すまでの秒数
    var holdSec: Double {
        get { queue.sync { hold } }
        set { queue.async { self.hold = newValue } }
    }
    /// 途切れた回数が変わった（メインスレッドで呼ぶ）
    var onGap: ((Int) -> Void)?

    private let queue = DispatchQueue(label: "k10dongle.t61player")
    private var engine: AVAudioEngine?
    private var voice = AVAudioPlayerNode()
    private var format: AVAudioFormat?
    private var rate: Double = 8000

    private var running = false
    private var interrupted = false
    /// 声のために、ほかの音を止めている（下げている）か
    private var ducked = false
    private var othersMode = Others.stop
    private var interruptedAt = Date.distantPast
    private var hold = 3.0
    /// 最後の声が鳴り終わる見込みの時刻
    private var voiceEnd = Date.distantPast
    private var lastOpen = Date.distantPast

    /// 渡し終えて、まだ鳴っていないサンプル数
    private var queued = 0
    /// 鳴らし始めのためらい（秒）。途切れるたびに延ばす
    private var lead = 0.4
    private var gaps = 0
    /// 声を渡した後、まだ無音が挟まっていないか（途切れの数え方に使う）
    private var midVoice = false
    private var generation = 0
    private var timer: DispatchSourceTimer?
    private var observers: [NSObjectProtocol] = []

    func start() {
        queue.async {
            guard !self.running else { return }
            self.running = true
            self.interrupted = false
            self.lead = 0.4
            self.gaps = 0
            self.observe()
            self.open(ducked: false)
            let t = DispatchSource.makeTimerSource(queue: self.queue)
            t.schedule(deadline: .now() + 0.25, repeating: 0.25)
            t.setEventHandler { [weak self] in self?.tick() }
            t.resume()
            self.timer = t
        }
    }

    func stop() {
        queue.async {
            guard self.running else { return }
            self.running = false
            self.timer?.cancel()
            self.timer = nil
            self.observers.forEach { NotificationCenter.default.removeObserver($0) }
            self.observers = []
            self.close()
        }
    }

    /// 届いた音を足す。samples が空なら count 個ぶんの無音。
    func push(_ samples: [Int16], count: Int, rate newRate: Double) {
        guard count > 0, newRate > 0 else { return }
        queue.async { self.pushLocked(samples, count: count, rate: newRate) }
    }

    // MARK: - 内部（queue の中だけで触る）

    private func pushLocked(_ samples: [Int16], count: Int, rate newRate: Double) {
        guard running, !interrupted else { return }
        let hasVoice = !samples.isEmpty
        if newRate != rate {
            rate = newRate
            open(ducked: ducked)
        }
        if hasVoice, othersMode != .keep, !ducked {
            open(ducked: true)
        }
        guard engine?.isRunning == true else { return }   // 直しは tick で行う

        let waiting = Double(queued) / rate
        if waiting > 5 {
            flush()                       // 溜まりすぎ。古い音は捨てる
        } else if !hasVoice, waiting > lead + 1.2 {
            return                        // 遅れが増えたら無音の所で詰める
        }
        if queued == 0 {
            if hasVoice, midVoice {
                gaps += 1
                lead = min(lead + 0.2, 1.6)
                let n = gaps
                DispatchQueue.main.async { self.onGap?(n) }
            }
            schedule([], count: Int(lead * rate))
        }
        schedule(samples, count: count)
        midVoice = hasVoice
        if hasVoice {
            voiceEnd = Date().addingTimeInterval(Double(queued) / rate)
        }
    }

    private func schedule(_ samples: [Int16], count: Int) {
        guard let format, count > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format,
                                            frameCapacity: AVAudioFrameCount(count)),
              let out = buffer.floatChannelData?[0] else { return }
        let n = min(samples.count, count)
        for i in 0..<n { out[i] = Float(samples[i]) / 36000 }
        for i in n..<count { out[i] = 0 }
        buffer.frameLength = AVAudioFrameCount(count)
        queued += count
        let gen = generation
        voice.scheduleBuffer(buffer) { [weak self] in
            self?.queue.async { [weak self] in
                guard let self, self.generation == gen else { return }
                self.queued -= count
            }
        }
    }

    private func flush() {
        generation += 1
        queued = 0
        midVoice = false
        voice.stop()
        voice.play()
    }

    /// 音声セッションとエンジンを開き直す。
    private func open(ducked wantDuck: Bool) {
        close()
        lastOpen = Date()
        let session = AVAudioSession.sharedInstance()
        do {
            try activate(session, wantDuck: wantDuck)
            guard let f = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)
            else { return }
            let e = AVAudioEngine()
            let v = AVAudioPlayerNode()
            let keep = AVAudioPlayerNode()
            e.attach(v)
            e.attach(keep)
            e.connect(v, to: e.mainMixerNode, format: f)
            e.connect(keep, to: e.mainMixerNode, format: f)
            e.prepare()
            try e.start()
            // 声が無い間も鳴らし続ける無音。裏で止められないための土台
            if let quiet = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: AVAudioFrameCount(rate)),
               let p = quiet.floatChannelData?[0] {
                for i in 0..<Int(rate) { p[i] = 0 }
                quiet.frameLength = AVAudioFrameCount(rate)
                keep.scheduleBuffer(quiet, at: nil, options: .loops)
            }
            keep.play()
            v.play()
            engine = e
            voice = v
            format = f
            ducked = wantDuck
        } catch {
            engine = nil                  // 次の tick でやり直す
            ducked = false
        }
    }

    private func activate(_ session: AVAudioSession, wantDuck: Bool) throws {
        if wantDuck, othersMode == .stop {
            do {
                try session.setCategory(.playback, mode: .default, options: [])
                try session.setActive(true)
                return
            } catch {
                // 裏にいて止められなかった。下げるほうで続ける
            }
        }
        try session.setCategory(.playback, mode: .default,
                                options: wantDuck ? [.duckOthers] : [.mixWithOthers])
        try session.setActive(true)
    }

    private func close() {
        generation += 1
        queued = 0
        midVoice = false
        if let e = engine {
            voice.stop()
            e.stop()
        }
        engine = nil
        ducked = false
        try? AVAudioSession.sharedInstance()
            .setActive(false, options: [.notifyOthersOnDeactivation])
    }

    private func tick() {
        guard running else { return }
        if interrupted {
            // 音楽アプリに取って代わられた時は、終わりの知らせが来ない
            // ことがある。5 秒ごとに、重ねてよい設定で開けるか試す
            if Date().timeIntervalSince(interruptedAt) > 5 {
                interruptedAt = Date()
                open(ducked: false)
                interrupted = engine == nil
            }
            return
        }
        let idle = Date().timeIntervalSince(voiceEnd)
        if engine?.isRunning != true {
            // 出口の切り替わりなどで止まった。1秒に1回までやり直す
            if Date().timeIntervalSince(lastOpen) > 1 {
                open(ducked: othersMode != .keep && idle < hold)
            }
        } else if ducked, idle > hold || othersMode == .keep {
            open(ducked: false)
        }
    }

    private func observe() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil, queue: nil) { [weak self] note in
                let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                let began = raw == AVAudioSession.InterruptionType.began.rawValue
                self?.queue.async { [weak self] in
                    guard let self, self.running else { return }
                    self.interrupted = began       // 電話など。終わったら開き直す
                    self.interruptedAt = Date()
                    if !began { self.open(ducked: false) }
                }
            })
    }
}
