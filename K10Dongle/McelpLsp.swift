import Foundation

/// LSF の復号と LSP/LPC 変換（公開クレート mcelp の lsp 段のうち、
/// 復号で使う部分の写し）。
/// - LSF: ラジアン、Q13（π = 25736）
/// - LSP: cos(lsf)、Q15
/// - LPC: 直接形 a[0..=10]、Q12（a[0] = 4096）
enum McelpLsp {
    static let order = 10
    static let maTaps = 3

    private static let lsfMin: Int16 = 41
    private static let lsfMax: Int16 = 25682
    private static let lsfGap: Int16 = 321
    private static let rearrangeGaps: [Int16] = [10, 5]

    struct LsfIndices {
        var mode: Int
        var stage1: Int
        var stage2Low: Int
        var stage2High: Int

        static func unpack(_ field0: Int16, _ field1: Int16) -> LsfIndices {
            LsfIndices(
                mode: Int((field0 >> 7) & 1),
                stage1: Int(field0 & 0x7F),
                stage2Low: Int(field1 & 0x3F),
                stage2High: Int((field1 >> 6) & 0x3F))
        }
    }

    struct LsfState {
        var history: [[Int16]]
        var prevLsf: [Int16]
        var prevMode: Int = 0

        init(tables t: McelpTableSet) {
            let mean = Array(t.lsfMean[0..<order])
            history = [mean, mean, mean]
            prevLsf = mean
        }
    }

    private static func codebookRow(_ base: [Int16], _ index: Int) -> [Int16] {
        Array(base[(index * order)..<(index * order + order)])
    }

    /// 1フレーム分の LSF を復号する。
    static func decode(_ state: inout LsfState, _ idx: LsfIndices,
                       _ t: McelpTableSet) -> [Int16] {
        let stage1 = codebookRow(t.lsfCb1, idx.stage1)
        let low = codebookRow(t.lsfCb2, idx.stage2High)
        let high = codebookRow(t.lsfCb2, idx.stage2Low)

        var residual = [Int16](repeating: 0, count: order)
        for i in 0..<(order / 2) {
            residual[i] = McelpFixed.hi(
                (Int64(stage1[i]) + Int64(low[i])) << 16)
            residual[i + 5] = McelpFixed.hi(
                (Int64(stage1[i + 5]) + Int64(high[i + 5])) << 16)
        }
        for gap in rearrangeGaps {
            rearrange(&residual, gap)
        }
        var lsf = maPredict(residual, state.history, idx.mode, t)
        pushHistory(&state.history, residual)
        stabilize(&lsf)
        state.prevMode = idx.mode
        return lsf
    }

    /// 与えられた LSF が含む量子化残差を取り出す（予測の逆変換）。
    static func residual(_ lsf: [Int16], _ history: [[Int16]], _ mode: Int,
                         _ t: McelpTableSet) -> [Int16] {
        var out = [Int16](repeating: 0, count: order)
        for i in 0..<order {
            var a = Int64(lsf[i]) << 16
            for j in 0..<maTaps {
                a = McelpFixed.acc(a - McelpFixed.mul(
                    history[j][i], t.lsfMaPred[mode * maTaps * order + j * order + i]))
            }
            out[i] = McelpFixed.hi(McelpFixed.shift(
                McelpFixed.mul32x16(McelpFixed.acc(a),
                                    t.lsfMaGainInv[mode * order + i]), 3))
        }
        return out
    }

    /// 抑制フレームの LSF 再生。前回の LSF を繰り返し、MA 予測の
    /// メモリがずれないよう残差を逆算して履歴へ入れる。
    static func decodeSuppressed(_ state: inout LsfState, _ t: McelpTableSet) -> [Int16] {
        let lsf = state.prevLsf
        let res = residual(lsf, state.history, state.prevMode, t)
        pushHistory(&state.history, res)
        return lsf
    }

    /// 隣り合う LSF の間隔を gap 以上へ、対称に押し広げる。
    static func rearrange(_ lsf: inout [Int16], _ gap: Int16) {
        for k in 0..<(order - 1) {
            let cur = Int64(lsf[k]) << 16
            let excess = McelpFixed.shift(
                cur - (Int64(lsf[k + 1]) << 16) + (Int64(gap) << 16), -1)
            if excess > 0 {
                lsf[k] = McelpFixed.hi(cur - excess)
                lsf[k + 1] = McelpFixed.hi(excess + (Int64(lsf[k + 1]) << 16))
            }
        }
    }

    private static func maPredict(_ residual: [Int16], _ history: [[Int16]],
                                  _ mode: Int, _ t: McelpTableSet) -> [Int16] {
        var lsf = [Int16](repeating: 0, count: order)
        for i in 0..<order {
            var a = McelpFixed.mul(residual[i], t.lsfMaGain[mode * order + i])
            for j in 0..<maTaps {
                a = McelpFixed.acc(a + McelpFixed.mul(
                    history[j][i], t.lsfMaPred[mode * maTaps * order + j * order + i]))
            }
            lsf[i] = McelpFixed.hi(a)
        }
        return lsf
    }

    private static func pushHistory(_ history: inout [[Int16]], _ residual: [Int16]) {
        for j in (1..<maTaps).reversed() {
            history[j] = history[j - 1]
        }
        history[0] = residual
    }

    /// LSF を単調にし、使用帯域へ収める。
    static func stabilize(_ lsf: inout [Int16]) {
        for k in 0..<(order - 1) where lsf[k + 1] < lsf[k] {
            lsf.swapAt(k, k + 1)
        }
        if lsf[0] < lsfMin { lsf[0] = lsfMin }
        for k in 0..<(order - 1) {
            if Int64(lsf[k + 1]) - Int64(lsf[k]) < Int64(lsfGap) {
                lsf[k + 1] = McelpFixed.hi((Int64(lsf[k]) << 16) + (Int64(lsfGap) << 16))
            }
        }
        if lsf[order - 1] > lsfMax { lsf[order - 1] = lsfMax }
    }

    /// cos(): LSF (Q13) -> LSP (Q15)。表引き + 線形補間。
    static func lsfToLsp(_ lsf: [Int16], _ t: McelpTableSet) -> [Int16] {
        var lsp = [Int16](repeating: 0, count: order)
        for i in 0..<order {
            let scaled = McelpFixed.mul(lsf[i], 20861)
            let index = Int(McelpFixed.hi(min(McelpFixed.shift(scaled, -8), 63 << 16)))
            let frac = Int64(McelpFixed.hi(scaled) & 0xFF)
            let interp = McelpFixed.acc((Int64(t.cos[index]) << 16)
                + (frac << 3) * Int64(t.cosSlope[index]) * 2)
            lsp[i] = McelpFixed.hi(interp)
        }
        return lsp
    }

    /// acos(): LSP (Q15) -> LSF (Q13)。余弦表を上から走査する。
    static func lspToLsf(_ lsp: [Int16], _ t: McelpTableSet) -> [Int16] {
        var lsf = [Int16](repeating: 0, count: order)
        var index = 63
        for i in (0..<order).reversed() {
            var diff: Int64 = 0
            while true {
                diff = Int64(lsp[i]) - Int64(t.cos[index])
                if diff <= 0 || index == 0 { break }
                index -= 1
            }
            let slope = Int64(t.acos[index])
            let pos = McelpFixed.acc((Int64(index) << 25) + ((diff * slope * 2) << 4))
            let angle = McelpFixed.acc((pos >> 16) * 25736 * 2 + 0x8000)
            lsf[i] = McelpFixed.hi(angle)
        }
        return lsf
    }

    /// LSP の対称／反対称多項式（Q24、歩幅2で読む）。
    private static func lspPolynomial(_ lsp: [Int16], _ first: Int) -> [Int64] {
        var f = [Int64](repeating: 0, count: 6)
        f[0] = 1 << 24
        f[1] = McelpFixed.trunc32(-(Int64(lsp[first]) << 10))
        for i in 2...5 {
            let l: Int16 = 0 &- lsp[first + 2 * (i - 1)]
            f[i] = McelpFixed.trunc32(McelpFixed.acc(
                2 * f[i - 2] + (McelpFixed.mul32x16(f[i - 1], l) << 1)))
            for j in (2..<i).reversed() {
                f[j] = McelpFixed.trunc32(McelpFixed.acc(
                    f[j] + (McelpFixed.mul32x16(f[j - 1], l) << 1) + f[j - 2]))
            }
            f[1] = McelpFixed.trunc32(McelpFixed.acc(f[1] + (Int64(l) << 10)))
        }
        return f
    }

    /// LSP -> 直接形 LPC。
    static func lspToLpc(_ lsp: [Int16]) -> [Int16] {
        var f1 = lspPolynomial(lsp, 0)
        var f2 = lspPolynomial(lsp, 1)
        for i in (1...5).reversed() {
            f1[i] = McelpFixed.trunc32(McelpFixed.acc(f1[i] + f1[i - 1]))
            f2[i] = McelpFixed.trunc32(McelpFixed.acc(f2[i] - f2[i - 1]))
        }
        var a = [Int16](repeating: 0, count: order + 1)
        a[0] = 4096
        for i in 1...5 {
            a[i] = McelpFixed.hi(McelpFixed.acc(McelpFixed.shift(
                McelpFixed.shift(McelpFixed.acc(f1[i] + f2[i]), -1), 4) + (1 << 15)))
            a[order + 1 - i] = McelpFixed.hi(McelpFixed.acc(McelpFixed.shift(
                McelpFixed.shift(McelpFixed.acc(f1[i] - f2[i]), -1), 4) + (1 << 15)))
        }
        return a
    }

    /// 半フレームが要る2組の LSP と、両方の LPC を作る。
    static func interpolatePair(_ prev: [Int16], _ cur: [Int16])
        -> (lspA: [Int16], lspB: [Int16], lpcA: [Int16], lpcB: [Int16]) {
        let mid = midpoint(prev, cur)
        return (mid, cur, lspToLpc(mid), lspToLpc(cur))
    }

    /// 2つの LSP 組の中点。
    static func midpoint(_ first: [Int16], _ second: [Int16]) -> [Int16] {
        var out = [Int16](repeating: 0, count: order)
        for i in 0..<order {
            out[i] = McelpFixed.hi(McelpFixed.acc(
                (Int64(first[i]) + Int64(second[i])) << 15))
        }
        return out
    }

    /// LPC -> 反射係数（Levinson の逆向き）。
    static func reflectionCoefficients(_ lpc: [Int16]) -> [Int16] {
        var k = [Int16](repeating: 0, count: order)
        for i in 0..<order { k[i] = lpc[1 + i] }
        for step in 0..<(order - 1) {
            let ord = order - step
            let top = ord - 1
            let kv = k[top]
            let residual = McelpFixed.acc((16384 << 16) - McelpFixed.shift(
                McelpFixed.acc(Int64(kv) * Int64(kv) * 2), 5))
            let (quotient, exponent) = McelpFixed.normalisedReciprocal(residual)
            let scale = (exponent << 27) >> 27
            let inverse = McelpFixed.hi(McelpFixed.shift(quotient, -1))
            let pairs = ((ord - 2) >> 1) + 1
            for p in 0..<pairs {
                let i = p
                let j = top - 1 - p
                let lowV = McelpFixed.acc((Int64(k[i]) << 16) - McelpFixed.shift(
                    McelpFixed.acc(McelpFixed.mul(k[j], kv)), 3))
                let updatedLow = McelpFixed.hi(McelpFixed.shift(
                    McelpFixed.mul32x16(McelpFixed.sat(lowV), inverse), scale))
                let highV = McelpFixed.acc((Int64(k[j]) << 16) - McelpFixed.shift(
                    McelpFixed.acc(McelpFixed.mul(kv, k[i])), 3))
                let updatedHigh = McelpFixed.hi(McelpFixed.shift(
                    McelpFixed.mul32x16(McelpFixed.sat(highV), inverse), scale))
                k[i] = updatedLow
                k[j] = updatedHigh
            }
        }
        return k
    }

    /// 半フレーム間の LSP 補間を止めるかどうかの判定。
    /// 戻り値は (新しいフラグ, 現在の LSP を両半分に使うか)。
    static func interpolationControl(_ reflection: [Int16], _ previousFlag: Bool)
        -> (flag: Bool, forceCurrent: Bool) {
        func term(_ k: Int16) -> Int64 {
            McelpFixed.acc((16384 << 16) - McelpFixed.shift(
                McelpFixed.acc(Int64(k) * Int64(k) * 2), 5))
        }
        var product = McelpFixed.sat(term(reflection[0]))
        for k in reflection[1...] {
            product = McelpFixed.mul32x16(product, McelpFixed.hi(term(k)))
        }
        let error = McelpFixed.hi(McelpFixed.shift(product, 9))
        let peaky = McelpFixed.acc(McelpFixed.shift((Int64(reflection[0]) << 16), 3)
            - (16384 << 16)) > 0
            || McelpFixed.acc(McelpFixed.shift((Int64(error) << 16), 1)
                - (16384 << 16)) > 0
        if peaky {
            return (false, false)
        }
        return (true, !previousFlag)
    }
}
