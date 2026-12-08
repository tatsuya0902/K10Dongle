import Foundation

/// 適応コードブック: ピッチラグの復号と分数遅延の予測
/// （公開クレート mcelp の pitch 段のうち、復号で使う部分の写し）。
/// ラグは 1/3 サンプル分解能で 20..=143。
enum McelpPitch {
    static let subframe = 80
    static let interpTaps = 10
    static let resolution: Int16 = 3

    /// 整数ラグ + 1/3 サンプル単位の分数部（-1..=1）。
    struct Lag {
        var integer: Int16 = 0
        var frac: Int16 = 0
    }

    private static func interpolationFilters(_ phase: Int, _ t: McelpTableSet)
        -> (forward: ArraySlice<Int16>, backward: ArraySlice<Int16>) {
        let forward = t.pitchInterp[phase..<(phase + 3 * interpTaps - 2)]
        let mirrored = Int(resolution) - phase
        let backward = t.pitchInterp[mirrored..<(mirrored + 3 * interpTaps - 2)]
        return (forward, backward)
    }

    private static func interpolatedSample(_ signal: [Int16], _ centre: Int,
                                           _ forward: ArraySlice<Int16>,
                                           _ backward: ArraySlice<Int16>) -> Int64 {
        var value: Int64 = 0
        for k in 0..<interpTaps {
            value = McelpFixed.acc(value + McelpFixed.mul(
                signal[centre - k], forward[forward.startIndex + 3 * k]))
        }
        for k in 0..<interpTaps {
            value = McelpFixed.acc(value + McelpFixed.mul(
                signal[centre + 1 + k], backward[backward.startIndex + 3 * k]))
        }
        return value
    }

    /// 半フレームの先頭サブフレームが送る 8 bit 絶対ラグを復号する。
    static func decodeAbsolute(_ code: Int16) -> Lag {
        if code >= 197 {
            return Lag(integer: code &- 112, frac: 0)
        }
        let quotient = McelpFixed.low(McelpFixed.restoringDivide(
            Int64(code) + 2, resolution, 16))
        let integer = quotient &+ 19
        let frac = code &- McelpFixed.low(McelpFixed.mul(integer, resolution) >> 1) &+ 58
        return Lag(integer: integer, frac: frac)
    }

    /// 2番目のサブフレームが送る 5 bit ラグ差分を復号する。
    static func decodeRelative(_ code: Int16, _ prev: Int16) -> Lag {
        var minLag = max(prev &- 5, 20)
        if minLag &+ 9 > 143 {
            minLag = 134
        }
        let quotient = McelpFixed.low(McelpFixed.restoringDivide(
            Int64(code) + 2, resolution, 16)) &- 1
        return Lag(
            integer: quotient &+ minLag,
            frac: code &- 2 &- McelpFixed.low(McelpFixed.mul(quotient, resolution) >> 1))
    }

    /// 励起履歴を分数遅延で読み直し、適応コードブックの寄与を作る。
    /// exc[at..<at+subframe] へ書く。
    static func predict(_ exc: inout [Int16], _ at: Int, _ lag: Lag, _ t: McelpTableSet) {
        var phase = -lag.frac
        var delay = Int(lag.integer)
        if phase < 0 {
            phase += resolution
            delay += 1
        }
        let (forward, backward) = interpolationFilters(Int(phase), t)
        for n in 0..<subframe {
            let base = at + n - delay
            let value = interpolatedSample(exc, base, forward, backward)
            exc[at + n] = McelpFixed.hi(McelpFixed.sat(McelpFixed.acc(value + 0x8000)))
        }
    }

    private static func sharpeningStart(_ lag: Lag) -> (first: Int, phase: Int)? {
        var first = Int32(lag.integer) - Int32(interpTaps)
        var phase = -Int32(lag.frac)
        if phase < 0 {
            phase += Int32(resolution)
            first += 1
        }
        if first >= Int32(subframe) {
            return nil
        }
        return (Int(first), Int(phase))
    }

    /// 固定コードブック列の周期強調（ピッチシャープニング）。
    /// ラグがサブフレームより短いときだけ適用される。
    static func sharpen(_ code: inout [Int16], _ lag: Lag, _ gain: Int16, _ t: McelpTableSet) {
        guard let (first, phase) = sharpeningStart(lag) else { return }
        let guardCount = 2 * interpTaps + 1
        var buf = [Int16](repeating: 0, count: guardCount + subframe)
        for i in 0..<first { buf[guardCount + i] = code[i] }
        let (forward, backward) = interpolationFilters(phase, t)
        for n in first..<subframe {
            let centre = guardCount + (n - first) - interpTaps
            let value = interpolatedSample(buf, centre, forward, backward)
            let scaled = McelpFixed.mul32x16(McelpFixed.acc(value), gain)
            let mixed = McelpFixed.acc(McelpFixed.shift(scaled, 1)
                + (Int64(code[n]) << 16) + (1 << 15))
            code[n] = McelpFixed.hi(mixed)
            buf[guardCount + n] = code[n]
        }
    }
}
