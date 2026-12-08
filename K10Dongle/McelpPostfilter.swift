import Foundation

/// 適応ポストフィルタ（公開クレート mcelp の postfilter 段の写し）。
/// 1サブフレームずつ: 帯域拡張した LPC 2組を作り、合成音声を
/// 分子フィルタへ通して残差を得て、長期ポストフィルタをかけ、
/// 分母フィルタで再合成し、ゲイン正規化・チルト補償・AGC で
/// 未処理の音声とエネルギーを合わせる。
enum McelpPostfilter {
    static let order = 10
    static let subframe = 80
    static let probeLen = 20
    private static let agcFac: Int16 = 32358
    private static let agcOneMinus: Int16 = 410

    private static func absoluteSum(_ block: ArraySlice<Int16>) -> Int64 {
        var sum: Int64 = 0
        for sample in block {
            let s = Int64(sample) << 16
            sum = McelpFixed.acc(sum + (s < 0 ? -s : s))
        }
        return sum
    }

    private static func agcTarget(_ speech: ArraySlice<Int16>,
                                  _ block: [Int16]) -> Int16? {
        let reference = absoluteSum(speech)
        if reference == 0 { return 0 }
        let eRef = McelpFixed.exp(reference)
        let scaledRef = McelpFixed.shift(McelpFixed.shift(reference, eRef), -1)

        let filtered = absoluteSum(block[0..<subframe])
        if filtered == 0 { return nil }
        let eFilt = McelpFixed.exp(filtered)
        let normalised = McelpFixed.shift(filtered, eFilt)
        let (quotient, eRecip) = McelpFixed.normalisedReciprocal(normalised)

        let ratio = McelpFixed.sat(McelpFixed.shift(
            McelpFixed.mul32x16(scaledRef, McelpFixed.hi(quotient)), eRecip))
        let scaled = McelpFixed.mul32x16(ratio, agcOneMinus)
        return McelpFixed.hi(McelpFixed.sat(McelpFixed.shift(
            McelpFixed.shift(scaled, eFilt - eRef + 1), -1)))
    }

    private static func applyAgc(_ target: Int16, _ block: inout [Int16],
                                 _ gain: inout Int16) {
        var running = Int64(gain) << 16
        for n in 0..<block.count {
            let smoothed = McelpFixed.acc(Int64(McelpFixed.hi(running)) * Int64(agcFac) * 2)
            running = McelpFixed.sat(McelpFixed.acc(smoothed + (Int64(target) << 16)))
            let scaled = McelpFixed.acc(Int64(McelpFixed.hi(running)) * Int64(block[n]) * 2)
            block[n] = McelpFixed.hi(McelpFixed.sat(
                McelpFixed.acc(McelpFixed.shift(scaled, 1) + 0x8000)))
        }
        gain = McelpFixed.hi(running)
    }

    private static func weightedLsfLpc(_ lsf: [Int16], _ weights: [Int16],
                                       _ t: McelpTableSet) -> [Int16] {
        var pulled = [Int16](repeating: 0, count: order)
        for i in 0..<order {
            var a = Int64(lsf[i]) << 16
            a = McelpFixed.acc(a - McelpFixed.mul(lsf[i], weights[i]))
            a = McelpFixed.acc(a + McelpFixed.mul(t.pfLsfBias[i], weights[i]))
            pulled[i] = McelpFixed.hi(a)
        }
        return McelpLsp.lspToLpc(McelpLsp.lsfToLsp(pulled, t))
    }

    /// 帯域拡張した LPC（帯域拡張は LSP 領域）。
    static func weightedLpc(_ lspIn: [Int16], _ weights: [Int16],
                            _ t: McelpTableSet) -> [Int16] {
        weightedLsfLpc(McelpLsp.lspToLsf(lspIn, t), weights, t)
    }

    /// 1サブフレーム分の分子・分母フィルタ。
    struct Coefficients {
        var denominator: [Int16]
        var numerator: [Int16]

        init(_ lspIn: [Int16], _ t: McelpTableSet) {
            let lsf = McelpLsp.lspToLsf(lspIn, t)
            denominator = weightedLsfLpc(lsf, t.pfLsfWeight1, t)
            numerator = weightedLsfLpc(lsf, t.pfLsfWeight2, t)
        }
    }

    /// 逆フィルタ A(z)。speech は履歴10 + 対象ブロック。
    static func inverseFilter(_ a: [Int16], _ speech: [Int16], _ out: inout [Int16]) {
        for n in 0..<out.count {
            var sum: Int64 = 0
            for i in 1...order {
                sum = McelpFixed.acc(sum + McelpFixed.mul(a[i], speech[order + n - i]))
            }
            out[n] = McelpFixed.hi(McelpFixed.sat(McelpFixed.acc(
                McelpFixed.shift(sum, 3) + (Int64(speech[order + n]) << 16) + 0x8000)))
        }
    }

    /// A(z/g2)/A(z/g1) のインパルス応答（probeLen サンプル）。
    static func probeResponse(_ a1: [Int16], _ a2: [Int16]) -> [Int16] {
        var input = [Int16](repeating: 0, count: probeLen)
        for i in 0...order { input[i] = a2[i] }
        var probe = [Int16](repeating: 0, count: probeLen)
        var mem = [Int16](repeating: 0, count: order)
        McelpSynth.synthesis(a1, input, &probe, &mem)
        return probe
    }

    /// プローブのスペクトルチルト（第1正規化自己相関の符号反転）。
    static func spectralTilt(_ probe: [Int16]) -> Int16 {
        var energy: Int64 = 0
        for v in probe {
            energy = McelpFixed.acc(energy + Int64(v) * Int64(v) * 2)
        }
        if energy == 0 { return 0 }
        let e = McelpFixed.exp(energy)
        let energyN = McelpFixed.shift(energy, e)
        var corr: Int64 = 0
        for k in 0..<(probeLen - 1) {
            corr = McelpFixed.acc(corr + McelpFixed.mul(probe[k], probe[k + 1]))
        }
        let corrN = McelpFixed.shift(corr, e)
        let magnitude = corrN < 0 ? McelpFixed.acc(-corrN) : corrN
        let energyHi = Int64(McelpFixed.hi(energyN)) << 16
        if McelpFixed.acc(magnitude - energyHi) > 0 { return 0 }
        return McelpFixed.hi(McelpFixed.acc(
            -McelpFixed.divide(energyHi, McelpFixed.hi(corrN))))
    }

    /// 短期ポストフィルタでレベルが変わらないようブロックを調整する。
    static func normaliseGain(_ probe: [Int16], _ block: inout [Int16]) {
        var sum: Int64 = 0
        for v in probe {
            let x = Int64(v) << 16
            sum = McelpFixed.acc(sum + (x < 0 ? -x : x))
        }
        if McelpFixed.acc(McelpFixed.shift(sum, 2) - (16384 << 16)) <= 0 {
            return
        }
        let (quotient, e) = McelpFixed.normalisedReciprocal(sum)
        let gain = McelpFixed.shift(McelpFixed.shift(quotient, e), -3)
        for n in 0..<block.count {
            block[n] = McelpFixed.hi(McelpFixed.mul32x16(gain, block[n]))
        }
    }

    /// チルト補償 g * (1 + k z^-1)。prev はブロック直前のサンプル。
    static func compensateTilt(_ tilt: Int16, _ prev: Int16, _ block: [Int16],
                               _ out: inout [Int16]) {
        let strength: Int16 = tilt > 0 ? 6554 : 16384
        let scaled = McelpFixed.acc(Int64(tilt) * Int64(strength) * 2)
        let k = McelpFixed.hi(McelpFixed.shift(scaled, 1))
        let magnitude = scaled < 0 ? McelpFixed.acc(-scaled) : scaled
        let gain = McelpFixed.divide(
            McelpFixed.acc((32768 << 16) - magnitude), 16384)
        let combined = McelpFixed.acc(Int64(McelpFixed.hi(gain)) * Int64(k) * 2)
        let direct = McelpFixed.hi(gain)
        for n in 0..<subframe {
            let previous = n == 0 ? prev : block[n - 1]
            let a = McelpFixed.mul32x16(combined, previous)
            let b = McelpFixed.acc(Int64(block[n]) * Int64(direct) * 2)
            out[n] = McelpFixed.hi(McelpFixed.sat(
                McelpFixed.acc(a + McelpFixed.shift(b, 1) + (1 << 15))))
        }
    }

    /// AGC: 未処理の音声のエネルギーへ寄せる（平滑化つき）。
    static func agc(_ speech: ArraySlice<Int16>, _ block: inout [Int16],
                    _ gain: inout Int16) {
        guard let target = agcTarget(speech, block) else {
            gain = 0
            return
        }
        applyAgc(target, &block, &gain)
    }

    /// 短期ポストフィルタの状態。
    struct ShortTermFilter {
        var synthesis: [Int16] = [Int16](repeating: 0, count: order)
        var previous: Int16 = 0
        var agcGain: Int16 = 16384

        /// ゲイン正規化 -> 再合成 -> チルト補償 -> レベル合わせ。
        mutating func filter(_ coefficients: Coefficients,
                             _ speech: ArraySlice<Int16>,
                             _ blockIn: [Int16], _ t: McelpTableSet) -> [Int16] {
            let probe = McelpPostfilter.probeResponse(
                coefficients.denominator, coefficients.numerator)
            let tilt = McelpPostfilter.spectralTilt(probe)
            var block = blockIn
            McelpPostfilter.normaliseGain(probe, &block)

            let previous = self.previous
            var resynthesised = [Int16](repeating: 0, count: subframe)
            McelpSynth.synthesis(coefficients.denominator, block,
                                 &resynthesised, &synthesis)
            self.previous = synthesis[order - 1]

            var compensated = [Int16](repeating: 0, count: subframe)
            McelpPostfilter.compensateTilt(tilt, previous, resynthesised, &compensated)
            McelpPostfilter.agc(speech, &compensated, &agcGain)
            return compensated
        }
    }

    /// 出力再構成フィルタ（2段カスケード + 最終スケーリング）。
    struct OutputFilter {
        var fir: [Int16] = [Int16](repeating: 0, count: 6)
        var iir: [Int64] = [Int64](repeating: 0, count: 6)

        private static let outScale: Int16 = 19661

        private mutating func filterSection(_ section: Int, _ value: Int16,
                                            _ t: McelpTableSet) -> Int16 {
            let at = section * 3
            var b = McelpFixed.acc(Int64(value) * Int64(t.outFir[0]) * 2)
            for k in 0..<3 {
                b = McelpFixed.acc(b + McelpFixed.mul(fir[at + k], t.outFir[k + 1]))
            }
            fir[at + 2] = fir[at + 1]
            fir[at + 1] = fir[at]
            fir[at] = value

            for k in 0..<3 {
                b = McelpFixed.acc(b - McelpFixed.shift(
                    McelpFixed.mul32x16(iir[at + k], t.outIir[k]), 1))
            }
            iir[at + 2] = iir[at + 1]
            iir[at + 1] = iir[at]
            iir[at] = McelpFixed.trunc32(McelpFixed.shift(b, 1))

            return McelpFixed.hi(McelpFixed.sat(
                McelpFixed.acc(McelpFixed.shift(b, 2) + (1 << 15))))
        }

        private mutating func filterSample(_ valueIn: Int16, _ t: McelpTableSet) -> Int16 {
            var value = valueIn
            for section in 0..<2 {
                value = filterSection(section, value, t)
            }
            let scaled = McelpFixed.acc(Int64(value) * Int64(Self.outScale) * 2)
            return McelpFixed.hi(McelpFixed.sat(
                McelpFixed.acc(McelpFixed.shift(scaled, 1) + (1 << 15))))
        }

        /// 半フレームを通す。
        mutating func run(_ block: inout [Int16], _ t: McelpTableSet) {
            for n in 0..<block.count {
                block[n] = filterSample(block[n], t)
            }
        }
    }
}
