import Foundation
import AVFoundation

/// ライブ再生の再生側。
///
/// LiveT61Decoder が出した PCM（8kHz / 16bit / mono、320
/// サンプル単位）を AVAudioPlayerNode で鳴らす。
///
/// 再生は送信ごとに開始・停止せず、流しが動いている間は
/// 回し続ける。復号音声が無い間は無音のバッファを補充して
/// 流し続けるので、スケジュールが枯渇して止まることはない。
/// 音声セッションは .playback で、Info.plist のバック
/// グラウンドモード（audio）と合わせると、無音の間も
/// 「音声を再生中のアプリ」として扱われ、画面を閉じていて
/// も、他のアプリを開いていても、アプリが生き続けて音が
/// 出続ける（音声ストリーミングのアプリが無音区間でも
/// 落ちないのと同じ仕組み）。アプリが起き続けられる分、
/// BLE の生存の合図も途絶えにくくなる。
///
/// 遅れの管理:
/// - スケジュール済みの先行量は約0.6秒に保つ。無音の補充は
///   この量を見て行うので、復号音声が届いたときの遅れも
///   この範囲に収まる
/// - スケジュール済みで未再生の分が約1.5秒を超えたら、
///   たまった分を捨ててやり直す（遅れが積み上がったままに
///   ならないように）
///
/// 開始・停止は ContentView が決める（接続していて、流し
/// の意図がある間は start を呼び、切断・停止で stop を
/// 呼ぶ）。回し続けること自体が接続維持の土台なので、
/// ライブ再生の設定とは切り離してある。復号音声を鳴らす
/// かどうかは setAudible で別に切り替え、鳴らさない間は
/// 無音だけが流れる。
final class LivePlayback: ObservableObject {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format: AVAudioFormat

    private let queue = DispatchQueue(label: "k10dongle.liveplayback")
    private var running = false
    /// 復号音声を鳴らすかどうか。false の間は届いた PCM を
    /// 捨て、無音だけを流す（出力経路は回し続ける）。
    private var audible = true
    /// スケジュール済みで未再生のサンプル数
    private var queuedSamples = 0
    /// 開始・停止・捨て直しの世代。古い世代の完了コールバックを
    /// 数え直しに混ぜないために使う。
    private var generation = 0

    /// スケジュールの先行量（0.6秒分）
    private static let horizonSamples = 4800
    /// 無音バッファ1つの長さ（0.1秒分）
    private static let silenceChunkSamples = 800
    /// 滞留の上限（1.5秒分）
    private static let maxQueuedSamples = 12000

    init() {
        format = AVAudioFormat(commonFormat: .pcmFormatInt16,
                               sampleRate: 8000, channels: 1,
                               interleaved: true)!
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
    }

    /// 再生を始める。以後は止めるまで、無音の補充で回し続ける。
    func start() {
        queue.async { [weak self] in self?.startLocked() }
    }

    /// 再生を止め、たまった分を捨てる。
    func stop() {
        queue.async { [weak self] in self?.stopLocked() }
    }

    /// PCM（320 サンプル単位）を再生キューへ足す。
    func append(_ samples: [Int16]) {
        guard !samples.isEmpty else { return }
        queue.async { [weak self] in self?.appendLocked(samples) }
    }

    /// 復号音声を鳴らすかどうかを切り替える。出力経路を
    /// 回し続けるかどうか（start／stop）とは独立。
    /// 鳴らさない側へ切り替えるときは、たまっている復号
    /// 音声を捨てて無音だけにする。
    func setAudible(_ audible: Bool) {
        queue.async { [weak self] in self?.setAudibleLocked(audible) }
    }

    // MARK: - 内部（queue の中だけで触る）

    private func startLocked() {
        guard !running else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback)
            try session.setActive(true)
            engine.prepare()
            try engine.start()
            running = true
            generation += 1
            queuedSamples = 0
            player.play()
            pumpSilence()
        } catch {
            running = false
        }
    }

    private func stopLocked() {
        // 鳴らしていないときに音声セッションを切ると、T61受信の
        // 音まで止めてしまう（セッションはアプリに 1 つのため）。
        guard running else { return }
        generation += 1
        if player.isPlaying { player.stop() }
        if engine.isRunning { engine.stop() }
        try? AVAudioSession.sharedInstance()
            .setActive(false, options: [.notifyOthersOnDeactivation])
        running = false
        queuedSamples = 0
    }

    private func setAudibleLocked(_ newValue: Bool) {
        guard newValue != audible else { return }
        audible = newValue
        guard running, !newValue else { return }
        // たまっている復号音声を捨て、無音だけにする。
        generation += 1
        player.stop()
        queuedSamples = 0
        player.play()
        pumpSilence()
    }

    private func appendLocked(_ samples: [Int16]) {
        guard running, audible else { return }
        // 滞留が上限を超えたら、たまった分を捨ててやり直す。
        if queuedSamples + samples.count > Self.maxQueuedSamples {
            generation += 1
            player.stop()
            queuedSamples = 0
            player.play()
        }
        guard let buffer = Self.makeBuffer(samples, format: format)
        else { return }
        schedule(buffer, count: samples.count)
        pumpSilence()
    }

    /// バッファをスケジュールし、再生し終わったら先行量を
    /// 減らして無音の補充を続ける。
    private func schedule(_ buffer: AVAudioPCMBuffer, count: Int) {
        queuedSamples += count
        let gen = generation
        player.scheduleBuffer(buffer) { [weak self] in
            self?.queue.async { [weak self] in
                guard let self, self.generation == gen else { return }
                self.queuedSamples -= count
                self.pumpSilence()
            }
        }
    }

    /// 先行量が保たれるよう、無音のバッファを補充する。
    /// バッファが再生し終わるたびに完了コールバックからも
    /// 呼ばれるので、止めない限り枯渇しない。
    private func pumpSilence() {
        guard running else { return }
        while queuedSamples < Self.horizonSamples {
            let samples = [Int16](repeating: 0,
                                   count: Self.silenceChunkSamples)
            guard let buffer = Self.makeBuffer(samples, format: format)
            else { return }
            schedule(buffer, count: samples.count)
        }
    }

    private static func makeBuffer(_ samples: [Int16],
                                   format: AVAudioFormat)
        -> AVAudioPCMBuffer? {
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.int16ChannelData?[0]
        else { return nil }
        for i in 0..<samples.count {
            channel[i] = samples[i]
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        return buffer
    }
}
