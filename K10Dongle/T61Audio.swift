import Foundation
import AVFoundation

/// 保存済みセッションの復号と再生。
///
/// セッションの frames.jsonl（シンボル列）を方式データで復号し、
/// decoded.wav と decoded.json（統計）をセッションフォルダへ書く。
/// 既存の書き出し（フォルダごと共有）で一緒に出せる。
enum T61SessionDecoder {
    struct Outcome {
        var stats: T61Decoder.Stats
        var samples: Int
        var wavURL: URL
    }

    static func decodedWavURL(_ dir: URL) -> URL {
        dir.appendingPathComponent("decoded.wav")
    }

    static func decodedStatsURL(_ dir: URL) -> URL {
        dir.appendingPathComponent("decoded.json")
    }

    static func hasDecoded(_ dir: URL) -> Bool {
        FileManager.default.fileExists(atPath: decodedWavURL(dir).path)
    }

    /// 保存済みの統計を読む（無ければ nil）。
    static func loadStats(_ dir: URL) -> T61Decoder.Stats? {
        guard let data = try? Data(contentsOf: decodedStatsURL(dir)),
              let obj = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any] else { return nil }
        guard let frames = obj["frames"] as? Int,
              let blocks = obj["blocks"] as? Int,
              let hashOK = obj["hashOK"] as? Int else { return nil }
        return T61Decoder.Stats(frames: frames, blocks: blocks, hashOK: hashOK)
    }

    /// セッションを復号して WAV と統計を書く。重いので背景スレッドで呼ぶこと。
    static func decodeSession(dir: URL, pack: ParameterPack) -> Outcome? {
        guard let t61 = pack.t61, let mcelp = pack.mcelp else { return nil }
        let framesURL = dir.appendingPathComponent("frames.jsonl")
        guard let dibits = T61Decoder.dibits(fromFramesJSONL: framesURL) else {
            return nil
        }
        let result = T61Decoder.decode(dibits: dibits, params: t61)

        let decoder = McelpDecoder(tables: mcelp)
        var pcm = [Int16]()
        let celp = [UInt8](result.celpData)
        if celp.count >= 18 {
            for start in stride(from: 0, to: celp.count - 17, by: 18) {
                let frame = Array(celp[start..<(start + 18)])
                if let ulaw = decoder.decode(frame) {
                    for b in ulaw {
                        pcm.append(UlawDecode.toLinear(b))
                    }
                }
            }
        }

        let wavURL = decodedWavURL(dir)
        guard writeWav(pcm: pcm, to: wavURL) else { return nil }
        let statsObj: [String: Any] = [
            "mode": pack.displayName,
            "format": "B",
            "frames": result.stats.frames,
            "blocks": result.stats.blocks,
            "hashOK": result.stats.hashOK,
            "samples": pcm.count,
            "sampleRate": 8000,
        ]
        if let data = try? JSONSerialization.data(
            withJSONObject: statsObj, options: [.sortedKeys]) {
            try? data.write(to: decodedStatsURL(dir), options: [.atomic])
        }
        return Outcome(stats: result.stats, samples: pcm.count, wavURL: wavURL)
    }

    /// 8kHz / 16bit / mono の WAV を書く。
    static func writeWav(pcm: [Int16], to url: URL) -> Bool {
        var data = Data()
        func u32(_ v: UInt32) {
            withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) }
        }
        func u16(_ v: UInt16) {
            withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: [UInt8]("RIFF".utf8))
        u32(UInt32(36 + pcm.count * 2))
        data.append(contentsOf: [UInt8]("WAVE".utf8))
        data.append(contentsOf: [UInt8]("fmt ".utf8))
        u32(16)
        u16(1)
        u16(1)
        u32(8000)
        u32(16000)
        u16(2)
        u16(16)
        data.append(contentsOf: [UInt8]("data".utf8))
        u32(UInt32(pcm.count * 2))
        for s in pcm {
            u16(UInt16(bitPattern: s))
        }
        do {
            try data.write(to: url, options: [.atomic])
            return true
        } catch {
            return false
        }
    }
}

/// decoded.wav の再生（AVAudioPlayer）。
final class AudioPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published var playingURL: URL?

    private var player: AVAudioPlayer?

    var isPlaying: Bool { player?.isPlaying ?? false }

    func toggle(url: URL) {
        if playingURL == url, isPlaying {
            stop()
            return
        }
        stop()
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback)
            try AVAudioSession.sharedInstance().setActive(true)
            let p = try AVAudioPlayer(contentsOf: url)
            p.delegate = self
            p.prepareToPlay()
            player = p
            playingURL = url
            p.play()
            objectWillChange.send()
        } catch {
            playingURL = nil
            player = nil
        }
    }

    func stop() {
        player?.stop()
        player = nil
        if playingURL != nil {
            playingURL = nil
        }
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer,
                                      successfully flag: Bool) {
        DispatchQueue.main.async { [weak self] in
            self?.player = nil
            self?.playingURL = nil
        }
    }
}
