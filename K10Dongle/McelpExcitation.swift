import Foundation

/// 励起の組み立て（公開クレート mcelp の excitation 段のうち、
/// 復号で使う部分の写し）。
enum McelpExcitation {
    private static let periodicCap: Int64 = 15565
    private static let half: Int64 = 16384
    private static let wasStrong: Int64 = 13107
    private static let samePitch: Int64 = 24576

    private static func peakySpectrum(_ reflection: Int16) -> Bool {
        McelpFixed.acc(McelpFixed.shift((Int64(reflection) << 16), 3) - (half << 16)) > 0
    }

    private static func gainWasStrong(_ previousGain: Int16) -> Bool {
        McelpFixed.acc(McelpFixed.shift((Int64(previousGain) << 16), 1) - (wasStrong << 16)) > 0
    }

    private static func pitchContinues(_ lag: Int16, _ previousLag: Int16) -> Bool {
        let aboveFloor = McelpFixed.acc((Int64(lag) << 16)
            - McelpFixed.acc(samePitch * Int64(previousLag) * 2)) > 0
        let belowCeiling = McelpFixed.acc(McelpFixed.shift(
            McelpFixed.acc(Int64(previousLag) * samePitch * 2), 1) - (Int64(lag) << 16)) > 0
        return aboveFloor && belowCeiling
    }

    /// 次の半フレームの周期拡張に使う2つのゲイン。
    /// 1つ目はいつも半分。2つ目は、スペクトルが尖っていない・
    /// 前のゲインが強い・ラグが続いている、の条件で半分に上がる。
    /// 尖ったスペクトルのときだけ 0 へ落とし、それ以外は前回値を保つ。
    static func interpolationGains(_ reflection: Int16, _ previousGain: Int16,
                                   _ lag: Int16, _ previousLag: Int16)
        -> (first: Int16, second: Int16) {
        let peaky = peakySpectrum(reflection)
        let strong = gainWasStrong(previousGain)
        let continuous = pitchContinues(lag, previousLag)
        let second: Int64
        if peaky {
            second = 0
        } else if strong && continuous {
            second = half
        } else {
            second = Int64(previousGain)
        }
        return (McelpFixed.low(half), McelpFixed.low(second))
    }

    /// 通常受信フレームの、適応＋固定の1サンプルの混合。
    static func mixedSample(_ adaptiveSample: Int16, _ innovation: Int16,
                            _ adaptiveGain: Int16, _ fixedGain: Int16) -> Int16 {
        let shaped = McelpFixed.acc(McelpFixed.mul(fixedGain, innovation))
        var total = McelpFixed.acc(McelpFixed.mul(adaptiveGain, adaptiveSample))
        total = McelpFixed.acc(total + McelpFixed.shift(shaped, 1))
        total = McelpFixed.acc(McelpFixed.shift(total, 1) + 0x8000)
        return McelpFixed.hi(McelpFixed.sat(total))
    }
}
