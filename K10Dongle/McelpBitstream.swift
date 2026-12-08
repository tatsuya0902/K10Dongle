import Foundation

/// M-CELP の伝送フレーム処理（公開クレート mcelp の bitstream 段と
/// ulaw 段の写し）。18 バイト -> 14 個のパラメータフィールド。
enum McelpBitstream {
    static let frameBytes = 18
    static let fieldCount = 14
    static let payloadBits = 139
    static let suppressBit = 138
    static let suppressSrcBit = 143

    /// 1フレームのパラメータフィールド。
    struct Params {
        var field: [Int16] = [Int16](repeating: 0, count: fieldCount)
        var suppress: Bool = false

        static func halfBase(_ half: Int) -> Int { 2 + 6 * half }
        static func subframeBase(_ half: Int, _ sub: Int) -> Int {
            halfBase(half) + 3 * sub
        }

        /// 1サブフレームの3フィールド（lag, code, gain）。
        func subframe(_ half: Int, _ sub: Int) -> (lag: Int16, code: Int16, gain: Int16) {
            let base = Self.subframeBase(half, sub)
            return (field[base], field[base + 1], field[base + 2])
        }
    }

    /// 受け取ったフレームからペイロードビットだけを取り出し、
    /// bit143 を抑制ビット（bit138）へ折り畳んで、9ワードへ詰める。
    static func canonicalize(_ frame: [UInt8]) -> [Int16] {
        var payload = [UInt8](repeating: 0, count: frameBytes)
        for bit in 0..<payloadBits where testBit(frame, bit) {
            setBit(&payload, bit)
        }
        if testBit(frame, suppressSrcBit) {
            setBit(&payload, suppressBit)
        }
        var words = [Int16](repeating: 0, count: 9)
        for i in 0..<9 {
            let w = (UInt16(payload[i * 2]) << 8) | UInt16(payload[i * 2 + 1])
            words[i] = Int16(bitPattern: w)
        }
        return words
    }

    /// 帯域内リセットマーカーの判定（正規化後のペイロードで見る。
    /// この伝送形式では実際には発火しない、という参照実装の
    /// 振る舞いまで含めて写す）。
    static func isReset(_ words: [Int16]) -> Bool {
        words[8] & 0x0F == 0x08
    }

    /// 9ワードを14フィールドへ展開する。
    /// フィールド幅は [8,12,8,16,7,5,16,7,8,16,7,5,16,7]。
    static func unpack(_ words: [Int16]) -> Params {
        func w(_ i: Int) -> UInt32 { UInt32(UInt16(bitPattern: words[i])) }
        var p = Params()
        p.field[0] = Int16(truncatingIfNeeded: w(0) >> 8)
        p.field[1] = Int16(truncatingIfNeeded: ((w(0) & 0xFF) << 4) | (w(1) >> 12))
        p.field[2] = Int16(truncatingIfNeeded: (w(1) >> 4) & 0xFF)
        p.field[3] = Int16(truncatingIfNeeded: ((w(1) & 0x0F) << 12) | (w(2) >> 4))
        p.field[4] = Int16(truncatingIfNeeded: ((w(2) & 0x0F) << 3) | (w(3) >> 13))
        p.field[5] = Int16(truncatingIfNeeded: (w(3) >> 8) & 0x1F)
        p.field[6] = Int16(truncatingIfNeeded: ((w(3) & 0xFF) << 8) | (w(4) >> 8))
        p.field[7] = Int16(truncatingIfNeeded: (w(4) >> 1) & 0x7F)
        p.field[8] = Int16(truncatingIfNeeded: ((w(4) & 0x01) << 7) | (w(5) >> 9))
        p.field[9] = Int16(truncatingIfNeeded: ((w(5) & 0x1FF) << 7) | (w(6) >> 9))
        p.field[10] = Int16(truncatingIfNeeded: (w(6) >> 2) & 0x7F)
        p.field[11] = Int16(truncatingIfNeeded: ((w(6) & 0x03) << 3) | (w(7) >> 13))
        p.field[12] = Int16(truncatingIfNeeded: ((w(7) & 0x1FFF) << 3) | (w(8) >> 13))
        p.field[13] = Int16(truncatingIfNeeded: (w(8) >> 6) & 0x7F)
        p.suppress = (w(8) >> 5) & 1 != 0
        return p
    }

    private static func testBit(_ buf: [UInt8], _ bit: Int) -> Bool {
        buf[bit / 8] & (0x80 >> UInt8(bit % 8)) != 0
    }

    private static func setBit(_ buf: inout [UInt8], _ bit: Int) {
        buf[bit / 8] |= 0x80 >> UInt8(bit % 8)
    }
}

/// 線形 -> μ-law 変換（参照実装の ulaw 段の写し）。
/// バイアス 33 の G.711 μ-law だが、セグメントとマンティサを
/// 個別に反転させる参照実装の計算順序まで合わせる。
enum McelpUlaw {
    private static let bias: Int16 = 33
    private static let clip: Int16 = 8191

    static func fromLinear(_ sample: Int16) -> UInt8 {
        let negative = sample < 0
        let magnitude0 = negative ? ~sample : sample
        let magnitude = min((magnitude0 >> 2) + bias, clip)
        let byte = magnitudeByte(magnitude)
        return negative ? byte : byte | 0x80
    }

    private static func magnitudeByte(_ magnitudeIn: Int16) -> UInt8 {
        var magnitude = magnitudeIn
        var high = magnitude >> 6
        magnitude >>= 1
        var segment: Int16 = 1
        while high != 0 {
            high >>= 1
            segment += 1
            magnitude >>= 1
        }
        let field = (8 - segment) << 4
        let mantissa = 15 - (magnitude & 15)
        return UInt8(truncatingIfNeeded: field | mantissa)
    }

    static func frameFromLinear(_ samples: [Int16]) -> [UInt8] {
        samples.map { fromLinear($0) }
    }
}

/// μ-law -> 線形 PCM 変換。
/// 検証済みチェーン（phase3_lib の ulaw_to_lin）と同じ式で、
/// 参照 WAV とサンプル単位で一致させるためのもの。
enum UlawDecode {
    static func toLinear(_ b: UInt8) -> Int16 {
        let u = ~b
        let sign: Int32 = (u & 0x80) != 0 ? -1 : 1
        let exponent = Int32((u >> 4) & 0x07)
        let mantissa = Int32(u & 0x0F)
        let v = (((mantissa << 3) + 0x84) << exponent) - 0x84
        return Int16(truncatingIfNeeded: sign * v)
    }
}
