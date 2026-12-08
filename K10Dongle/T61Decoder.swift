import Foundation

/// 消防 T61（STD-T61、形式B）の復号チェーン。
///
/// 段構成（VM 上の参照ポート t61_chain.py と同じ計算で、
/// 入力 dibit 列から正解 WAV と完全一致する PCM が得られることを
/// 照合済み）:
///   1. 同期語Bの検出と 192 dibit フレームの切り出し
///   2. フレーム -> バイト列 -> TCH 256 bit の取り出し
///   3. 組立ブロック（前フレーム前半 + 現フレーム後半）への
///      コセットオフセット XOR
///   4. 置換 -> dibit 置換 -> Viterbi (K=9) -> CRC-9 音声ハッシュ検証
///      -> 139 bit ペイロード
///   5. ハッシュ不一致ブロックは抑制ペイロードで埋める（時間軸保持）
///   6. 18 バイトへパッキング + 定数 XOR マスク -> M-CELP の入力列
///
/// 置換表やマスクなどの芯の値は、方式データ（ParameterPack.t61）
/// から受け取る。このファイルには値は入れていない。
/// 入力は dibit 列で、保存済みセッション（frames.jsonl）からでも
/// 実時間の受け処理（種別728のシンボル列）からでも同じ形で渡せる。
enum T61Decoder {
    struct Stats {
        var frames: Int = 0
        var blocks: Int = 0
        var hashOK: Int = 0
    }

    struct Result {
        /// M-CELP の入力（18 バイト x ブロック数、パッキングと
        /// 定数 XOR マスク適用済み）
        var celpData: Data
        var stats: Stats
    }

    /// dibit 列を復号し、M-CELP の入力バイト列を返す。
    static func decode(dibits: [UInt8], params: T61Parameters) -> Result {
        let frames = findFramesB(dibits: dibits, params: params)
        let tch = frames.map { frameTCHBits($0) }
        var stats = Stats(frames: frames.count, blocks: 0, hashOK: 0)
        var payloads: [[UInt8]] = []
        if tch.count >= 2 {
            let suppression = [UInt8](repeating: 0, count: 139)
            var supp = suppression
            supp[138] = 1
            for i in 1..<tch.count {
                var block = Array(tch[i - 1][0..<128]) + Array(tch[i][128..<256])
                for p in 0..<256 {
                    block[p] ^= UInt8(params.cosetBits[p] & 1)
                }
                let (payload, ok) = decodeBlock(block, params: params)
                if ok {
                    stats.hashOK += 1
                    payloads.append(payload)
                } else {
                    payloads.append(supp)
                }
            }
        }
        stats.blocks = payloads.count
        return Result(celpData: packPayloads(payloads, params: params),
                      stats: stats)
    }

    /// 保存済みセッションの frames.jsonl から dibit 列を取り出す。
    /// bits は dibit の下位・上位ビットの順で記録されている。
    static func dibits(fromFramesJSONL url: URL) -> [UInt8]? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            return nil
        }
        var dibits: [UInt8] = []
        for line in text.split(separator: "\n") {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data)
                    as? [String: Any],
                  let bits = obj["bits"] as? String else { continue }
            let chars = Array(bits)
            var i = 0
            while i + 1 < chars.count {
                let lo: UInt8 = chars[i] == "1" ? 1 : 0
                let hi: UInt8 = chars[i + 1] == "1" ? 1 : 0
                dibits.append(lo | (hi << 1))
                i += 2
            }
        }
        return dibits
    }

    // MARK: - 段1: 同期語Bの検出

    static func findFramesB(dibits: [UInt8], params: T61Parameters) -> [[UInt8]] {
        let sync = params.syncPatternB.map { UInt8($0 & 3) }
        let frameLen = params.frameSymbols
        let offset = params.syncOffsetInFrame
        var starts = Set<Int>()
        guard dibits.count >= sync.count else { return [] }
        for pos in 0...(dibits.count - sync.count) {
            var mism = 0
            for k in 0..<sync.count where dibits[pos + k] != sync[k] {
                mism += 1
                if mism > params.syncMaxMismatch { break }
            }
            if mism <= params.syncMaxMismatch {
                starts.insert(pos - offset)
            }
        }
        var frames: [[UInt8]] = []
        var last = -1000
        for s in starts.sorted() {
            if s >= 0, s + frameLen <= dibits.count, s - last >= 100 {
                frames.append(Array(dibits[s..<(s + frameLen)]))
                last = s
            }
        }
        return frames
    }

    // MARK: - 段2: フレーム -> TCH

    /// 192 dibit -> 48 バイト（dibit の上位ビットを先に詰める）。
    /// TCH はバイト列の [4:16] + [28:48] を MSB 側から読んだ 256 bit。
    static func frameTCHBits(_ frame: [UInt8]) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 48)
        for (index, d) in frame.enumerated() {
            // ビット列の位置: 1 dibit = 2 bit、上位ビットが先
            let bitPos = index * 2
            bytes[bitPos / 8] |= ((d >> 1) & 1) << UInt8(7 - (bitPos % 8))
            bytes[(bitPos + 1) / 8] |= (d & 1) << UInt8(7 - ((bitPos + 1) % 8))
        }
        var tch: [UInt8] = []
        tch.reserveCapacity(256)
        for byte in bytes[4..<16] + bytes[28..<48] {
            for i in 0..<8 {
                tch.append((byte >> UInt8(7 - i)) & 1)
            }
        }
        return tch
    }

    // MARK: - 段4: ブロック復号

    /// 組立ブロック 256 bit（コセット XOR 済み）->
    /// (139 bit ペイロード, ハッシュ一致)
    static func decodeBlock(_ block: [UInt8], params: T61Parameters)
        -> (payload: [UInt8], hashOK: Bool) {
        let perm = (0..<256).map { block[params.permuteT1[$0]] }
        // 101 dibit（保護部）
        var dibits = [UInt8](repeating: 0, count: 101)
        for i in 0..<101 {
            let byteIdx = i / 4
            let bitpos = 2 * (i % 4)
            dibits[i] = (perm[8 * byteIdx + bitpos] << 1)
                | perm[8 * byteIdx + bitpos + 1]
        }
        // 54 bit（無防備部）: バイト25の bit2..7 + バイト26..31
        var unp: [UInt8] = []
        for i in 2..<8 { unp.append(perm[8 * 25 + i]) }
        for by in 26..<32 {
            for i in 0..<8 { unp.append(perm[8 * by + i]) }
        }
        var maskbits: [UInt8] = []
        for i in 2..<8 {
            maskbits.append(UInt8((params.unprotectedMask[0] >> (7 - i)) & 1))
        }
        for m in params.unprotectedMask.dropFirst() {
            for i in 0..<8 {
                maskbits.append(UInt8((m >> (7 - i)) & 1))
            }
        }
        unp = zip(unp, maskbits).map { $0 ^ $1 }
        // dibit 置換
        for i in 0..<101 {
            let d = dibits[i]
            let brev = ((d & 1) << 1) | ((d >> 1) & 1)
            dibits[i] = brev ^ UInt8(params.dibitSubT2[i] & 3)
        }
        let tb = viterbi(dibits, g1: params.generator1, g2: params.generator2)
        let ok = voiceHashOK(tb, poly: params.crc9Poly)
        var out = [UInt8](repeating: 0, count: 139)
        for i in 0..<84 { out[i] = tb[88 - i] }
        for i in 0..<54 { out[84 + i] = unp[53 - i] }
        out[138] = ok ? 0 : 1
        let payload = (0..<139).map { out[params.select139[$0]] }
        return (payload, ok)
    }

    // MARK: - Viterbi (K=9, レート 1/2, 硬判定)

    private static func parity9(_ v: Int) -> Int {
        var x = v
        var p = 0
        while x != 0 { p ^= (x & 1); x >>= 1 }
        return p
    }

    static func viterbi(_ dibits: [UInt8], g1: Int, g2: Int) -> [UInt8] {
        // 状態 s への分岐ごとの期待 dibit
        var exp0 = [Int](repeating: 0, count: 256)
        var exp1 = [Int](repeating: 0, count: 256)
        for s in 0..<256 {
            let pred0 = s >> 1
            let pred1 = (s >> 1) | 0x80
            let bIn = s & 1
            let w0 = bIn | (pred0 << 1)
            let w1 = bIn | (pred1 << 1)
            exp0[s] = parity9(w0 & g1) | (parity9(w0 & g2) << 1)
            exp1[s] = parity9(w1 & g1) | (parity9(w1 & g2) << 1)
        }
        let popcount = [0, 1, 1, 2]
        let inf = 1_000_000_000
        var cur = [Int](repeating: inf, count: 256)
        cur[0] = 0
        var surv = [[UInt8]](repeating: [UInt8](repeating: 0, count: 256),
                             count: dibits.count)
        for (t, d) in dibits.enumerated() {
            var nxt = [Int](repeating: inf, count: 256)
            for s in 0..<256 {
                let pred0 = s >> 1
                let pred1 = (s >> 1) | 0x80
                let cand0 = cur[pred0] + popcount[exp0[s] ^ Int(d)]
                let cand1 = cur[pred1] + popcount[exp1[s] ^ Int(d)]
                if cand0 > cand1 {
                    nxt[s] = cand1
                    surv[t][s] = 1
                } else {
                    nxt[s] = cand0
                    surv[t][s] = 0
                }
            }
            cur = nxt
        }
        var tb = [UInt8](repeating: 0, count: dibits.count)
        var state = 0
        for i in stride(from: dibits.count - 1, through: 0, by: -1) {
            tb[i] = UInt8(state & 1)
            let b = surv[i][state]
            state = (state >> 1) | (Int(b) << 7)
        }
        return tb
    }

    // MARK: - 音声ハッシュ (CRC-9)

    private static func crc9Step(_ c: Int, _ b: UInt8, poly: Int) -> Int {
        var c = (c << 1) | Int(b)
        if c & 0x200 != 0 { c ^= poly }
        return c & 0x1FF
    }

    static func voiceHashOK(_ tb: [UInt8], poly: Int) -> Bool {
        var ref = Int(tb[0]) << 8
        ref |= Int(tb[1]) << 7
        ref |= Int(tb[2]) << 6
        ref |= Int(tb[3]) << 5
        ref |= Int(tb[4]) << 4
        ref |= Int(tb[89]) << 3
        ref |= Int(tb[90]) << 2
        ref |= Int(tb[91]) << 1
        ref |= Int(tb[92])
        var c = 0
        for i in Array((71...88).reversed()) + Array((5...27).reversed()) {
            c = crc9Step(c, tb[i], poly: poly)
        }
        for _ in 0..<9 { c = crc9Step(c, 0, poly: poly) }
        return ref == c
    }

    // MARK: - 段6: パッキング

    /// ペイロード列 -> 18 バイト x ブロック数。
    /// 144 bit のうち先頭 139 bit がペイロード、bit143 は
    /// ペイロード位置138の複写。その後、定数 XOR マスクをかける。
    static func packPayloads(_ payloads: [[UInt8]], params: T61Parameters) -> Data {
        let mask = hexToBytes(params.packMaskHex)
        var data = Data()
        data.reserveCapacity(payloads.count * 18)
        for payload in payloads {
            var bits = [UInt8](repeating: 0, count: 144)
            for i in 0..<139 { bits[i] = payload[i] }
            bits[143] = payload[138]
            for byteIdx in 0..<18 {
                var byte: UInt8 = 0
                for i in 0..<8 {
                    byte |= bits[byteIdx * 8 + i] << UInt8(7 - i)
                }
                data.append(byte ^ (mask.count == 18 ? mask[byteIdx] : 0))
            }
        }
        return data
    }

    private static func hexToBytes(_ hex: String) -> [UInt8] {
        var out: [UInt8] = []
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2, limitedBy: hex.endIndex)
                ?? hex.endIndex
            if let v = UInt8(hex[idx..<next], radix: 16) { out.append(v) }
            idx = next
        }
        return out
    }
}
