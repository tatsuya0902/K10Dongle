import Foundation

/// 長期（ピッチ）ポストフィルタ（公開クレート mcelp の ltp 段の写し）。
/// LPC 残差へ適用する。送信ラグを ±1 と分数位相で詰め、
/// 相関^2/エネルギー が最大の遅延信号を残差へ混ぜる。
enum McelpLtp {
    static let resHistory = 152
    static let window = resHistory + McelpSynth.subframe  // 232
    static let phases = 7
    static let interpLen = McelpSynth.subframe + 1        // 81
    static let searchTaps = 4
    static let refineTaps = 16

    private struct Score {
        var numerator: Int64 = 0
        var denominator: Int64 = 0
        var correlation: Int16 = 0
        var phase: Int16 = 0
        var direction: Int16 = 0

        mutating func consider(_ candidate: Score, _ rawEnergy: Int16, _ peakExp: Int16) {
            if McelpLtp.betterRatio(candidate.numerator, denominator,
                                    numerator, rawEnergy, peakExp) {
                self = candidate
            }
        }
    }

    private struct Interpolations {
        var samples: [Int16]
        var energies: [[Int16]]
        var peak: Int64

        init(integerEnergy: Int64) {
            samples = [Int16](repeating: 0, count: phases * interpLen)
            energies = [[Int16]](repeating: [Int16](repeating: 0, count: phases), count: 2)
            peak = integerEnergy
        }

        func phaseSlice(_ phase: Int) -> ArraySlice<Int16> {
            samples[(phase * interpLen)..<(phase * interpLen + interpLen)]
        }

        func windowSlice(_ phase: Int, _ direction: Int) -> ArraySlice<Int16> {
            let start = phase * interpLen + direction
            return samples[start..<(start + McelpSynth.subframe)]
        }
    }

    /// 検索結果。
    struct Search {
        var lag: Int
        var phase: Int16
        var direction: Int16
        var correlation: Int16
        var energy: Int16
        var corrExp: Int16
        var energyExp: Int16
        var interpolated: [Int16]
    }

    struct Stats {
        var correlation: Int16 = 0
        var energy: Int16 = 0
        var corrExp: Int16 = 0
        var energyExp: Int16 = 0
    }

    // MARK: - 基本量

    private static func energy(_ sig: ArraySlice<Int16>) -> Int64 {
        var e: Int64 = 0
        for v in sig {
            e = McelpFixed.acc(e + Int64(v) * Int64(v) * 2)
        }
        return e
    }

    private static func correlate(_ a: ArraySlice<Int16>, _ b: ArraySlice<Int16>) -> Int64 {
        var c: Int64 = 0
        for (x, y) in zip(a, b) {
            c = McelpFixed.acc(c + McelpFixed.mul(x, y))
        }
        return c
    }

    // MARK: - 整数ラグ候補

    private static func integerCandidate(_ res: [Int16], _ current: ArraySlice<Int16>,
                                         _ lag0: Int16)
        -> (lag: Int, correlation: Int64, energy: Int64)? {
        let here = resHistory
        var bestCorr: Int64 = -32768 << 16
        var bestK = 0
        for k in 0..<3 {
            let delay = Int(lag0) - 1 + k
            let correlation = correlate(
                current, res[(here - delay)..<(here - delay + McelpSynth.subframe)])
            if correlation >= bestCorr {
                bestCorr = correlation
                bestK = k
            }
            bestCorr = McelpFixed.sat(bestCorr)
        }
        if bestCorr <= 0 { return nil }
        let lag = Int(lag0) - 1 + bestK
        let delayed = res[(here - lag)..<(here - lag + McelpSynth.subframe)]
        let delayedEnergy = energy(delayed)
        if McelpFixed.acc(delayedEnergy - (1 << 16)) < 0 { return nil }
        return (lag, bestCorr, McelpFixed.sat(delayedEnergy))
    }

    // MARK: - 分数位相候補

    private static func interpolatePhase(_ res: [Int16], _ base: Int, _ phase: Int,
                                         _ out: inout [Int16], _ t: McelpTableSet) {
        let coefStart = searchTaps * phase
        for n in 0..<out.count {
            var value: Int64 = 0
            for tap in 0..<searchTaps {
                value = McelpFixed.acc(value + McelpFixed.mul(
                    t.searchFilter[coefStart + tap], res[base + n - tap]))
            }
            out[n] = McelpFixed.hi(McelpFixed.acc(value + 0x8000))
        }
    }

    private static func interpolationEnergies(_ block: [Int16]) -> ([Int16], Int64) {
        let energies = [
            McelpFixed.hi(McelpFixed.sat(energy(block[0..<McelpSynth.subframe]))),
            McelpFixed.hi(McelpFixed.sat(energy(block[1...McelpSynth.subframe]))),
        ]
        let edge = abs(Int64(block[0])) > abs(Int64(block[McelpSynth.subframe]))
            ? energies[0] : energies[1]
        return (energies, Int64(edge) << 16)
    }

    private static func integerScore(_ correlation: Int64, _ energyVal: Int64,
                                     _ corrShift: Int16, _ peakExp: Int16) -> Score {
        let corr = McelpFixed.hi(McelpFixed.shift(correlation, Int32(corrShift)))
        return Score(
            numerator: McelpFixed.acc(Int64(corr) * Int64(corr) * 2),
            denominator: McelpFixed.shift(energyVal, Int32(peakExp)),
            correlation: corr,
            phase: Int16(phases),
            direction: 1)
    }

    private static func fractionalScore(_ current: ArraySlice<Int16>,
                                        _ delayed: ArraySlice<Int16>,
                                        _ energyVal: Int16, _ phase: Int,
                                        _ direction: Int, _ corrShift: Int16,
                                        _ peakExp: Int16) -> Score {
        let scaled = max(McelpFixed.shift(correlate(current, delayed), Int32(corrShift)), 0)
        let corr = McelpFixed.hi(scaled)
        return Score(
            numerator: McelpFixed.acc(Int64(corr) * Int64(corr) * 2),
            denominator: McelpFixed.shift(Int64(energyVal) << 16, Int32(peakExp)),
            correlation: corr,
            phase: Int16(phases - 1 - phase),
            direction: Int16(direction))
    }

    // MARK: - 検索

    private static func currentEnergyScale(_ current: ArraySlice<Int16>)
        -> (exponent: Int16, mantissa: Int16)? {
        let e = energy(current)
        if McelpFixed.acc(e - (1 << 16)) < 0 { return nil }
        let exponent = Int16(truncatingIfNeeded: McelpFixed.exp(e))
        return (exponent, McelpFixed.hi(McelpFixed.shift(e, Int32(exponent))))
    }

    private static func winnerIsSignificant(_ best: Score, _ currentMantissa: Int16,
                                            _ currentExponent: Int16, _ corrShift: Int16,
                                            _ peakExp: Int16) -> Bool {
        if best.correlation == 0 || McelpFixed.acc(best.denominator - (1 << 16)) <= 0 {
            return false
        }
        let scaled = McelpFixed.shift(
            McelpFixed.shift(
                McelpFixed.acc(McelpFixed.mul32x16(best.denominator, currentMantissa)), -1),
            2 * Int32(corrShift) - Int32(peakExp) - Int32(currentExponent))
        return McelpFixed.acc(scaled - best.numerator) <= 0
    }

    static func search(_ res: [Int16], _ lag0: Int16, _ t: McelpTableSet) -> Search? {
        let here = resHistory
        let current = res[here..<(here + McelpSynth.subframe)]
        guard let (e0Exp, e0Mant) = currentEnergyScale(current) else { return nil }
        guard let (lag, intCorr, intEnergy) = integerCandidate(res, current, lag0)
        else { return nil }

        var candidates = Interpolations(integerEnergy: intEnergy)
        let base = resHistory - lag + 1
        for phase in 0..<phases {
            // interpolatePhase は表を使うため、ここで呼ぶ
            var block = [Int16](repeating: 0, count: interpLen)
            interpolatePhase(res, base, phase, &block, t)
            let (energies, edge) = interpolationEnergies(block)
            for direction in 0..<2 {
                candidates.energies[direction][phase] = energies[direction]
            }
            for i in 0..<interpLen {
                candidates.samples[phase * interpLen + i] = block[i]
            }
            candidates.peak = max(candidates.peak, edge)
        }
        if McelpFixed.acc(candidates.peak - (1 << 16)) < 0 { return nil }

        let peakExp = Int16(truncatingIfNeeded: McelpFixed.exp(candidates.peak))
        let corrShift = min(peakExp, e0Exp)
        var best = integerScore(intCorr, intEnergy, corrShift, peakExp)
        for phase in 0..<phases {
            for direction in 0..<2 {
                let delayed = candidates.windowSlice(phase, direction)
                let denominator = candidates.energies[direction][phase]
                let candidate = fractionalScore(
                    current, delayed, denominator, phase, direction, corrShift, peakExp)
                best.consider(candidate, denominator, peakExp)
            }
        }

        if !winnerIsSignificant(best, e0Mant, e0Exp, corrShift, peakExp) {
            return nil
        }

        let phase = Int16(phases) - best.phase
        var interpolated = [Int16](repeating: 0, count: McelpSynth.subframe)
        if phase != 0 {
            let candidate = Int(phase - 1)
            let win = candidates.windowSlice(candidate, Int(best.direction))
            interpolated = Array(win)
        }
        return Search(
            lag: lag + 1 - Int(best.direction),
            phase: phase,
            direction: best.direction,
            correlation: best.correlation,
            energy: McelpFixed.hi(best.denominator),
            corrExp: corrShift,
            energyExp: peakExp,
            interpolated: interpolated)
    }

    /// newNum/newDen が bestNum/bestDen より良い比かどうか。
    /// bestDen は peakExp で先にスケール済み、挑戦側は生のマンティサ。
    static func betterRatio(_ newNum: Int64, _ bestDen: Int64, _ bestNum: Int64,
                            _ newDen: Int16, _ peakExp: Int16) -> Bool {
        let lhs = McelpFixed.shift(ltpMul32(bestDen, newNum), -Int32(peakExp))
        let rhs = McelpFixed.mul32x16(bestNum, newDen)
        return McelpFixed.acc(lhs - rhs) > 0
    }

    /// ltp 内部の 32x32 積（参照の組み立て方に合わせた別形）。
    private static func ltpMul32(_ x: Int64, _ y: Int64) -> Int64 {
        let xh = Int64(McelpFixed.hi(x))
        let xl = Int64(UInt16(bitPattern: McelpFixed.low(x)))
        let yh = Int64(McelpFixed.hi(y))
        let yl = Int64(UInt16(bitPattern: McelpFixed.low(y)))
        var a = McelpFixed.acc(xl * yl)
        a = McelpFixed.shift(a, -16)
        a = McelpFixed.acc(a + yl * xh * 2)
        a = McelpFixed.acc(a + xl * yh * 2)
        a = McelpFixed.shift(a, -16)
        return McelpFixed.acc(a + xh * yh * 2)
    }

    // MARK: - 遅延信号の再構成と比較

    static func refine(_ res: [Int16], _ lag: Int, _ phase: Int16,
                       _ out: inout [Int16], _ t: McelpTableSet) -> Stats {
        let here = resHistory
        let at = refineTaps * Int(phase - 1)
        let base = here + 8 - lag
        for n in 0..<McelpSynth.subframe {
            var a: Int64 = 0
            for k in 0..<refineTaps {
                a = McelpFixed.acc(a + McelpFixed.mul(
                    t.refineFilter[at + k], res[base + n - k]))
            }
            out[n] = McelpFixed.hi(McelpFixed.sat(McelpFixed.acc(a + 0x8000)))
        }
        var stats = Stats()
        let c = correlate(out[0..<McelpSynth.subframe],
                          res[here..<(here + McelpSynth.subframe)])
        if c >= 0 {
            let e = McelpFixed.exp(c)
            stats.corrExp = Int16(truncatingIfNeeded: e)
            stats.correlation = McelpFixed.hi(McelpFixed.shift(c, e))
        }
        let en = energy(out[0..<McelpSynth.subframe])
        let e = McelpFixed.exp(en)
        stats.energyExp = Int16(truncatingIfNeeded: e)
        stats.energy = McelpFixed.hi(McelpFixed.shift(en, e))
        return stats
    }

    static func refinementWins(_ new: Stats, _ old: Stats) -> Bool {
        if new.energy == 0 { return false }
        let numNew = McelpFixed.acc(Int64(new.correlation) * Int64(new.correlation) * 2)
        let numOld = McelpFixed.acc(Int64(old.correlation) * Int64(old.correlation) * 2)
        let challenger0 = McelpFixed.mul32x16(numNew, old.energy)
        let incumbent0 = McelpFixed.mul32x16(numOld, new.energy)
        let diff = 2 * Int64(new.corrExp) - 2 * Int64(old.corrExp)
            + Int64(old.energyExp) - Int64(new.energyExp)
        let (challenger, incumbent) = diff > 0
            ? (McelpFixed.shift(challenger0, -Int32(diff)), incumbent0)
            : (challenger0, McelpFixed.shift(incumbent0, Int32(diff)))
        return McelpFixed.acc(challenger - incumbent) > 0
    }

    // MARK: - 混合

    static func mixGain(_ stats: Stats) -> Int16 {
        let defaultGain: Int16 = 21845
        let shiftAmount = Int32(stats.corrExp) - Int32(stats.energyExp)
        let scaledEnergy = McelpFixed.shift(Int64(stats.energy) << 16, shiftAmount)
        if McelpFixed.acc((Int64(stats.correlation) << 16) - scaledEnergy) > 0 {
            return defaultGain
        }
        let denominator = McelpFixed.acc(
            scaledEnergy + Int64(stats.correlation) * 16384 * 2)
        return McelpFixed.hi(McelpFixed.shift(
            McelpFixed.divide(denominator, stats.energy), shiftAmount))
    }

    static func mix(_ gain: Int16, _ residual: ArraySlice<Int16>,
                    _ delayed: [Int16], _ out: inout [Int16]) {
        let complement = McelpFixed.hi(McelpFixed.acc(
            (32768 << 16) - (Int64(gain) << 16)))
        for n in 0..<McelpSynth.subframe {
            let a = McelpFixed.acc(McelpFixed.mul(gain, residual[residual.startIndex + n])
                + McelpFixed.mul(complement, delayed[n]) + 0x8000)
            out[n] = McelpFixed.hi(a)
        }
    }

    private static func normaliseResidual(_ residual: [Int16])
        -> (scaled: [Int16], headroom: Int32) {
        var peak: Int64 = 0
        for value in residual {
            let magnitude = abs(Int64(value) << 16)
            if magnitude > peak { peak = magnitude }
        }
        peak = McelpFixed.sat(peak)
        let headroom: Int32 = peak == 0 ? 12 : McelpFixed.exp(peak) - 3
        var scaled = [Int16](repeating: 0, count: residual.count)
        for i in 0..<residual.count {
            scaled[i] = McelpFixed.hi(McelpFixed.shift(Int64(residual[i]) << 16, headroom))
        }
        return (scaled, headroom)
    }

    /// 長期ポストフィルタを1サブフレームへ適用する。
    /// residual は窓全体（履歴 + 現在のサブフレーム）。
    /// 戻り値はフィルタが落ち着いたピッチラグ（無効なら 0）。
    static func filter(_ residual: [Int16], _ lag0: Int16,
                       _ out: inout [Int16], _ t: McelpTableSet) -> Int16 {
        let (scaled, headroom) = normaliseResidual(residual)
        guard let found = search(scaled, lag0, t) else {
            for n in 0..<McelpSynth.subframe {
                out[n] = residual[resHistory + n]
            }
            return 0
        }
        var stats = Stats(
            correlation: found.correlation, energy: found.energy,
            corrExp: found.corrExp, energyExp: found.energyExp)
        let delayed: [Int16]
        if found.phase == 0 {
            delayed = Array(residual[(resHistory - found.lag)..<(
                resHistory - found.lag + McelpSynth.subframe)])
        } else {
            var d = found.interpolated
            var refined = [Int16](repeating: 0, count: McelpSynth.subframe)
            let refinedStats = refine(scaled, found.lag, found.phase, &refined, t)
            if refinementWins(refinedStats, stats) {
                stats = refinedStats
                d = refined
            }
            for i in 0..<d.count {
                d[i] = McelpFixed.hi(McelpFixed.sat(
                    McelpFixed.shift(Int64(d[i]) << 16, -headroom)))
            }
            delayed = d
        }
        let gain = mixGain(stats)
        mix(gain, residual[resHistory..<(resHistory + McelpSynth.subframe)],
            delayed, &out)
        return Int16(truncatingIfNeeded: found.lag)
    }
}
