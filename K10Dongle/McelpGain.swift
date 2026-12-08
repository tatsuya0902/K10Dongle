import Foundation

/// ゲインコードブックの復号（公開クレート mcelp の gain 段のうち、
/// 復号で使う部分の写し）。7 bit インデックスから、共役2段の
/// コードブックでピッチゲインと固定ゲインの補正係数を読み、
/// 固定ゲインはイノベーションのエネルギー予測へ補正係数を
/// かけて得る。
enum McelpGain {
    static let energyTaps = 4
    static let octavesPerDb: Int16 = 5439
    static let energyReset: Int16 = -17254

    struct Gains {
        var pitch: Int16 = 0
        var code: Int16 = 0
    }

    struct GainState {
        var energy: [Int16] = [Int16](repeating: energyReset, count: energyTaps)
        var gains = Gains()
        var erasures: Int16 = 0
        var recovery: Int16 = 0
        var sharpenGain: Int16 = 3277
        var sharpenGainPrev: Int16 = 3277
    }

    /// 正のアキュムレータの底2対数。(小数部, 指数の符号反転) を返す。
    static func log2(_ value: Int64, _ t: McelpTableSet) -> (frac: Int64, negExp: Int16) {
        if value <= 0 { return (0, 0) }
        let scaled = McelpFixed.shift(value, 5)
        let e = McelpFixed.exp(scaled)
        let normalised = McelpFixed.shift(scaled, e)
        var a = McelpFixed.shift(McelpFixed.acc(normalised - (16384 << 16)), 5)
        let index = Int(McelpFixed.hi(McelpFixed.shift(a, -14)))
        a = McelpFixed.acc(a - (Int64(index) << 30))
        let frac = McelpFixed.hi(McelpFixed.shift(a, -1))

        let b = Int64(t.log2[index]) << 16
        let slope = McelpFixed.shift(
            McelpFixed.acc(b - (Int64(t.log2[index + 1]) << 16)), 2)
        let interpolated = McelpFixed.acc(
            b - Int64(McelpFixed.hi(slope)) * Int64(frac) * 2)
        return (Int64(McelpFixed.hi(interpolated)) << 16, Int16(truncatingIfNeeded: -e))
    }

    /// 2^x（x は正のアキュムレータ）。
    static func pow2(_ value: Int64, _ t: McelpTableSet) -> Int64 {
        var a = McelpFixed.shift(value, 5)
        let index = Int(McelpFixed.hi(McelpFixed.shift(a, -15)))
        a = McelpFixed.acc(a - (Int64(index) << 31))
        let frac = McelpFixed.hi(McelpFixed.shift(a, -2))

        let b = Int64(t.pow2[index]) << 16
        let slope = McelpFixed.shift(
            McelpFixed.acc(b - (Int64(t.pow2[index + 1]) << 16)), 3)
        let doubled = McelpFixed.shift(b, 1)
        let interpolated = McelpFixed.acc(
            doubled - Int64(McelpFixed.hi(slope)) * Int64(frac) * 2)
        return Int64(McelpFixed.hi(McelpFixed.shift(interpolated, -1))) << 16
    }

    private static func updateEnergy(_ state: inout GainState, _ value: Int64,
                                     _ t: McelpTableSet) {
        for k in (1..<energyTaps).reversed() {
            state.energy[k] = state.energy[k - 1]
        }
        let (frac, negExp) = log2(value, t)
        let combined = McelpFixed.sat(McelpFixed.shift(
            McelpFixed.acc(frac + (Int64(negExp) << 31)), -3))
        state.energy[0] = McelpFixed.hi(McelpFixed.mul32x16(combined, McelpFixed.dbPerOctave))
    }

    /// イノベーションのエネルギーとゲイン履歴から固定ゲインを予測する。
    /// 戻り値は (予測ゲイン, 適用する指数)。
    static func predictCodeGain(_ state: GainState, _ code: [Int16],
                                _ t: McelpTableSet) -> (gain: Int16, exponent: Int16) {
        var energy: Int64 = 10 << 17
        for c in code {
            energy = McelpFixed.acc(energy + Int64(c) * Int64(c) * 2)
        }
        let mean = Int64(McelpFixed.hi(McelpFixed.shift(energy, -2))) << 16

        let (frac, negExp) = log2(mean, t)
        let combined = McelpFixed.sat(McelpFixed.shift(
            McelpFixed.acc(frac + (Int64(negExp) << 31)), -3))
        let db = McelpFixed.shift(McelpFixed.mul32x16(combined, McelpFixed.dbPerOctave), 3)
        var target = McelpFixed.acc((18432 << 20) - McelpFixed.acc(db - (19488 << 19)))

        var history: Int64 = 0
        for j in 0..<energyTaps {
            history = McelpFixed.acc(history + McelpFixed.mul(t.gainPred[j], state.energy[j]))
        }
        target = McelpFixed.sat(McelpFixed.shift(
            McelpFixed.acc(target + McelpFixed.shift(history, 6)), -5))

        let octaves = McelpFixed.shift(McelpFixed.mul32x16(target, octavesPerDb), 5)
        let exponent = McelpFixed.hi(McelpFixed.shift(octaves, -13))
        let fraction = McelpFixed.acc(octaves - (Int64(exponent) << 29))
        let gain = McelpFixed.hi(pow2(Int64(McelpFixed.hi(
            McelpFixed.shift(fraction, 2))) << 16, t))
        return (gain, exponent)
    }

    private static func correctedCodeGain(_ state: GainState, _ code: [Int16],
                                          _ correction: Int16,
                                          _ t: McelpTableSet) -> Int16 {
        let (predicted, exponent) = predictCodeGain(state, code, t)
        let scaled = McelpFixed.shift(
            Int64(correction) * Int64(predicted) * 2,
            Int32(exponent) - 7)
        return McelpFixed.hi(McelpFixed.sat(McelpFixed.shift(scaled, -1)))
    }

    private static func applyRecoveryRamp(_ state: inout GainState, _ gains: inout Gains) {
        var ramp: Int16 = state.erasures >= 8 ? 4 : state.recovery
        state.erasures = 0
        state.recovery = ramp
        if ramp > 0 {
            ramp -= 1
            state.recovery = ramp
            let scale = Int64(3277) << (3 - Int(ramp))
            gains.pitch = McelpFixed.hi(McelpFixed.acc(scale * Int64(gains.pitch) * 2))
            gains.code = McelpFixed.hi(McelpFixed.acc(scale * Int64(gains.code) * 2))
        }
    }

    /// 粗い表（8件）と細かい表（16件）を組み合わせたゲイン。
    /// 戻り値は (第1成分, 第2成分)。
    private static func codebookGains(_ outer: Int, _ inner: Int,
                                      _ t: McelpTableSet) -> (Int16, Int16) {
        let fixed = McelpFixed.hi(McelpFixed.acc(
            (Int64(t.gainCb1[2 * outer]) + Int64(t.gainCb2[2 * inner])) << 16))
        let adaptive = McelpFixed.hi(McelpFixed.acc(
            (Int64(t.gainCb1[2 * outer + 1]) + Int64(t.gainCb2[2 * inner + 1])) << 16))
        return (fixed, adaptive)
    }

    /// 1サブフレーム分の2つのゲインを復号する。
    static func decode(_ state: inout GainState, _ index: Int16, _ code: [Int16],
                       _ t: McelpTableSet) -> Gains {
        let (pitch, correction) = codebookGains(
            Int(index >> 4), Int(index & 15), t)
        let codeGain = correctedCodeGain(state, code, correction, t)
        updateEnergy(&state, Int64(correction) << 16, t)
        var gains = Gains(pitch: pitch, code: codeGain)
        applyRecoveryRamp(&state, &gains)
        state.gains = gains
        return gains
    }

    /// 抑制フレームのゲイン処理。ゲインを減衰させ、エネルギー
    /// メモリをリセットの下限側へ寄せる。
    static func decodeSuppressed(_ state: inout GainState) -> Gains {
        let (factor, ceiling, floor): (Int16, Int16, Int16)
        if state.erasures &- 4 >= 0 {
            (factor, ceiling, floor) = (26542, 29491, 4096)
        } else {
            (factor, ceiling, floor) = (31470, 32113, 0)
        }
        state.erasures &+= 1
        let pitch = McelpFixed.hi(min(
            McelpFixed.mul(state.gains.pitch, factor), Int64(ceiling) << 15))
        let code = McelpFixed.hi(McelpFixed.mul(state.gains.code, factor))
        state.gains = Gains(pitch: pitch, code: code)
        decayEnergy(&state, floor)
        return state.gains
    }

    private static func decayEnergy(_ state: inout GainState, _ offset: Int16) {
        var sum: Int64 = 0
        for e in state.energy {
            sum = McelpFixed.acc(sum + (Int64(e) << 16))
        }
        var a = McelpFixed.shift(McelpFixed.shift(sum, -2), 1)
        a = McelpFixed.acc(a - (Int64(offset) << 16))
        a = max(a, Int64(energyReset) << 17)
        for k in (1..<energyTaps).reversed() {
            state.energy[k] = state.energy[k - 1]
        }
        state.energy[0] = McelpFixed.hi(McelpFixed.shift(a, -1))
    }
}
