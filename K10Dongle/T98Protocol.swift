import Foundation

/// デジタル簡易無線（STD-T98、登録局）のシンボル列まわりの処理。
///
/// 段構成:
///   1. symbols.jsonl（枠ごとの通算位置つき詳細記録）から、欠けの
///      位置を含めて連続したシンボル列を復元する
///   2. 同期語の検出とフレーム（192 シンボル）の切り出し
///   3. ホワイトニングの符号反転を戻し、ビット列にする
///   4. RICH の読み取り、TCH の取り出し、LLR の算出
///
/// 同期語やレベル対応、ホワイトニング列などの方式パラメータは
/// 方式データ（ParameterPack.t98）から受け取る。このファイルには
/// 値は入れていない。ビット列や LLR の並びの約束は、パソコン側の
/// 公開実装（SPEAR の protocol、std-t98-receiver の FORMAT）に
/// 合わせてある。
/// 信頼度は生の値のまま扱い、LLR への変換は公開実装の式に
/// 沿った固定の換算だけを行う（意味の解釈はここに埋め込まない）。
enum T98Protocol {
    /// 1シンボル（dibit と信頼度は本体から届いた生の値）。
    struct Symbol {
        var dibit: UInt8
        var confidence: UInt8
    }

    /// 欠けの位置。deliveredIndex 個のシンボルの後に、
    /// missing 個のシンボルが欠けている。
    struct Gap {
        var afterDelivered: Int
        var missing: Int
    }

    /// symbols.jsonl から復元したシンボル列。
    /// 欠けをまたぐ列は runs に分けて持ち、フレームの切り出しは
    /// run の中だけで行う（欠けの前後をつないでフレームにしない）。
    struct LoadedStream {
        var runs: [[Symbol]]
        var gaps: [Gap]
        var deliveredCount: Int
        var missingCount: Int
    }

    /// 切り出した1フレーム。
    struct Frame {
        var runIndex: Int
        var startInRun: Int
        var symbols: [Symbol]
    }

    /// RICH の読み取り結果（先頭フィールドだけを使う）。
    struct Rich {
        var f: Int
        var parityOK: Bool
    }

    // MARK: - symbols.jsonl の読み込み

    static func symbolsURL(_ dir: URL) -> URL {
        dir.appendingPathComponent("symbols.jsonl")
    }

    /// symbols.jsonl を読み、通算位置から欠けを復元して返す。
    /// 読めなければ nil。
    static func loadSymbols(dir: URL) -> LoadedStream? {
        guard let text = try? String(contentsOf: symbolsURL(dir), encoding: .utf8) else {
            return nil
        }
        var runs: [[Symbol]] = []
        var gaps: [Gap] = []
        var delivered = 0
        var missingTotal = 0
        var prevEndPos: Int?
        for line in text.split(separator: "\n") {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let pos = obj["pos"] as? Int,
                  let dibits = obj["dibits"] as? [Int],
                  let conf = obj["conf"] as? [Int],
                  dibits.count == conf.count else { continue }
            // すでに取り込み済みの範囲と重なる枠（重複）は読み飛ばす。
            if let prev = prevEndPos, pos <= prev { continue }
            let startPos = pos - dibits.count
            let missing = prevEndPos.map { startPos - $0 } ?? startPos
            if missing > 0 {
                gaps.append(Gap(afterDelivered: delivered, missing: missing))
                missingTotal += missing
                runs.append([])
            } else if runs.isEmpty {
                runs.append([])
            }
            let symbols = zip(dibits, conf).map {
                Symbol(dibit: UInt8($0 & 3), confidence: UInt8($1 & 3))
            }
            runs[runs.count - 1].append(contentsOf: symbols)
            delivered += symbols.count
            prevEndPos = pos
        }
        return LoadedStream(runs: runs, gaps: gaps,
                            deliveredCount: delivered, missingCount: missingTotal)
    }

    // MARK: - 軟判定値への換算

    /// dibit と信頼度から、公開実装の量子化前の軟判定値に相当する
    /// 数値を作る。レベルは方式データの対応表から取り、信頼度は
    /// 量子化の帯域（内側 0〜2、外側 2〜）の中に線形に割り当てる
    /// 固定の換算で、帯域をまたがない（硬判定が変わらない）。
    static func softValue(dibit: UInt8, confidence: UInt8,
                          params: T98Parameters) -> Double {
        let level = params.levelByDibit[Int(dibit) & 3]
        let sign: Double = level >= 0 ? 1 : -1
        let c = Double(confidence & 3)
        let magnitude = abs(level) == 1 ? 0.25 + 0.5 * c : 2.25 + 0.5 * c
        return sign * magnitude
    }

    // MARK: - 同期語の検出とフレームの切り出し

    static func findFrames(in stream: LoadedStream,
                           params: T98Parameters) -> [Frame] {
        let sync = params.syncDibits.map { UInt8($0 & 3) }
        let frameLen = params.frameSymbols
        var frames: [Frame] = []
        guard frameLen > 0, !sync.isEmpty else { return frames }
        for (runIndex, run) in stream.runs.enumerated() {
            func matches(at pos: Int) -> Bool {
                guard pos + sync.count <= run.count else { return false }
                var mism = 0
                for k in 0..<sync.count where run[pos + k].dibit != sync[k] {
                    mism += 1
                    if mism > params.syncMaxMismatch { return false }
                }
                return true
            }
            var pos = 0
            while pos + sync.count <= run.count {
                if matches(at: pos) {
                    // 同期が取れたら、フレーム長ごとに予測位置で
                    // 確認しながら進める（フライホイール）。
                    var start = pos
                    while start + frameLen <= run.count {
                        frames.append(Frame(
                            runIndex: runIndex, startInRun: start,
                            symbols: Array(run[start..<(start + frameLen)])))
                        let next = start + frameLen
                        if next + frameLen <= run.count, matches(at: next) {
                            start = next
                        } else {
                            break
                        }
                    }
                    pos = start + 1
                } else {
                    pos += 1
                }
            }
        }
        return frames
    }

    // MARK: - フレームの解釈

    /// ホワイトニングの符号反転を戻したレベルを、dibit に戻す。
    /// 反転はレベルの符号を替えるだけなので、対応表を引き直す。
    private static func dewhitenedDibit(_ symbol: Symbol, flip: Bool,
                                        params: T98Parameters) -> UInt8 {
        guard flip else { return symbol.dibit }
        let level = params.levelByDibit[Int(symbol.dibit) & 3]
        if let idx = params.levelByDibit.firstIndex(of: -level) {
            return UInt8(idx)
        }
        return symbol.dibit
    }

    /// フレーム（192 シンボル）を、ホワイトニングを戻した
    /// 384 ビットの列にする。同期語の分（先頭）には反転は掛からない。
    static func frameBits(_ frame: Frame, params: T98Parameters) -> [UInt8] {
        var bits: [UInt8] = []
        bits.reserveCapacity(frame.symbols.count * 2)
        for (index, symbol) in frame.symbols.enumerated() {
            let flip = index >= params.syncDibits.count
                && (index - params.syncDibits.count) < params.whiteningSigns.count
                && params.whiteningSigns[index - params.syncDibits.count] == 1
            let d = dewhitenedDibit(symbol, flip: flip, params: params)
            bits.append((d >> 1) & 1)
            bits.append(d & 1)
        }
        return bits
    }

    /// RICH（ビット列の 20〜36）を読み、F と偶数パリティの一致を返す。
    static func decodeRich(bits: [UInt8]) -> Rich {
        guard bits.count >= 36 else { return Rich(f: 0, parityOK: false) }
        var decoded: [Int] = []
        for i in 0..<8 {
            decoded.append(Int(bits[20 + i * 2]))
        }
        let sum = decoded[0..<7].reduce(0, +)
        return Rich(f: decoded[0], parityOK: sum % 2 == decoded[7])
    }

    /// TCH の 4 ブロック（各 72 ビット）を 36 バイトのペイロードに
    /// する。並びは TCH1 前半・TCH1 後半・TCH2 前半・TCH2 後半で、
    /// 各ブロックは MSB 側から詰める（公開実装の
    /// traffic_blocks_to_payload と同じ）。
    static func trafficPayload(bits: [UInt8]) -> [UInt8] {
        // ビット列の割り当て: SW 20 + RICH 16 + SACCH 60 = 96 から
        // TCH1 144、続いて TCH2 144。
        guard bits.count >= 384 else { return [] }
        var payload: [UInt8] = []
        payload.reserveCapacity(36)
        for blockStart in [96, 168, 240, 312] {
            for byteIndex in 0..<9 {
                var v: UInt8 = 0
                for bit in 0..<8 {
                    v = (v << 1) | bits[blockStart + byteIndex * 8 + bit]
                }
                payload.append(v)
            }
        }
        return payload
    }

    /// TCH 分の LLR（288 個、int8）を、公開実装の traffic_llr と
    /// 同じ式で算出する。軟判定値は softValue の換算を使い、
    /// ホワイトニングは符号の反転としてそのまま掛ける。
    /// 符号が硬判定（正 = 1）、絶対値が確からしさ。
    static func trafficLLR(_ frame: Frame, params: T98Parameters) -> [Int8] {
        let syncCount = params.syncDibits.count
        // TCH はシンボル 48（= 10 + 8 + 30）から 192 まで。
        let tchStart = 48
        guard frame.symbols.count >= params.frameSymbols else { return [] }
        func sat(_ x: Double) -> Int8 {
            let v = lround(x * Double(params.llrScale))
            return Int8(min(127, max(-127, v)))
        }
        var llr: [Int8] = []
        llr.reserveCapacity(288)
        for k in tchStart..<params.frameSymbols {
            var y = softValue(dibit: frame.symbols[k].dibit,
                              confidence: frame.symbols[k].confidence,
                              params: params)
            let wIndex = k - syncCount
            if wIndex >= 0, wIndex < params.whiteningSigns.count,
               params.whiteningSigns[wIndex] == 1 {
                y = -y
            }
            llr.append(sat(-y))
            llr.append(sat(abs(y) - 2))
        }
        return llr
    }
}
