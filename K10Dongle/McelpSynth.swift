import Foundation

/// 短期合成フィルタ 1/A(z)（公開クレート mcelp の synth 段の写し）。
enum McelpSynth {
    static let order = 10
    static let subframe = 80

    private static func prediction(_ a: [Int16], _ history: ArraySlice<Int16>) -> Int64 {
        var sum: Int64 = 0
        let base = history.startIndex
        for i in 1...order {
            sum = McelpFixed.acc(sum - McelpFixed.mul(a[i], history[base + order - i]))
        }
        return sum
    }

    /// input へ 1/A(z) を適用し、output へ書く。mem はフィルタメモリ。
    /// a は Q12 の直接形予測係数（a[0] は使わない）。信号は Q15。
    static func synthesis(_ a: [Int16], _ input: [Int16], _ output: inout [Int16],
                          _ mem: inout [Int16]) {
        // 直前の出力10サンプル + 新しい出力、のスライド窓。
        var window = [Int16](repeating: 0, count: order + input.count)
        for i in 0..<order { window[i] = mem[i] }
        for n in 0..<input.count {
            let sum = prediction(a, window[n..<(n + order)])
            let y = McelpFixed.hi(McelpFixed.sat(McelpFixed.acc(
                McelpFixed.shift(sum, 3) + (Int64(input[n]) << 16) + (1 << 15))))
            window[order + n] = y
            output[n] = y
        }
        for i in 0..<order { mem[i] = window[input.count + i] }
    }
}
