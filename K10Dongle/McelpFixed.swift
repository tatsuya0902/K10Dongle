import Foundation

/// M-CELP の固定小数点演算（公開クレート mcelp の fixed 段の写し）。
///
/// 性質は参照実装に合わせる:
/// - 乗算は fractional（Q15 x Q15 -> Q31、積を左へ1つずらす）
/// - アキュムレータは 40 bit で、飽和ではなく折り返す
/// - メモリ上の値は符号拡張して扱う
/// アキュムレータは Int64 で保持し、acc で 40 bit へ折り返す。
enum McelpFixed {
    /// 20*log10(2)（Q12）。底2の対数からデシベルへの換算に使う。
    static let dbPerOctave: Int16 = 24660

    /// 40 bit アキュムレータ範囲へ折り返す。
    static func acc(_ v: Int64) -> Int64 {
        (v << 24) >> 24
    }

    /// 40 bit アキュムレータを 32 bit へ飽和させる。
    static func sat(_ v: Int64) -> Int64 {
        v.clamped(to: Int64(Int32.min)...Int64(Int32.max))
    }

    /// アキュムレータの上位半分。
    static func hi(_ v: Int64) -> Int16 {
        Int16(truncatingIfNeeded: v >> 16)
    }

    /// アキュムレータの下位半分。
    static func low(_ v: Int64) -> Int16 {
        Int16(truncatingIfNeeded: v)
    }

    /// Fractional 乗算: Q15 x Q15 -> Q31。
    static func mul(_ x: Int16, _ y: Int16) -> Int64 {
        Int64(x) * Int64(y) * 2
    }

    /// 符号なし同士の fractional 乗算。
    static func mulUU(_ x: Int16, _ y: Int16) -> Int64 {
        Int64(UInt16(bitPattern: x)) * Int64(UInt16(bitPattern: y)) * 2
    }

    /// 符号なし x 符号ありの fractional 乗算。
    static func mulUS(_ x: Int16, _ y: Int16) -> Int64 {
        Int64(UInt16(bitPattern: x)) * Int64(y) * 2
    }

    /// 32x16 fractional 乗算（被乗数を2つの半分に分けて作る）。
    static func mul32x16(_ x: Int64, _ y: Int16) -> Int64 {
        let partial = acc(mulUS(low(x), y)) >> 16
        return acc(partial + mul(hi(x), y))
    }

    /// 低い半分を先に半分にしてから掛ける 32x16 乗算。各段で飽和する。
    static func scale32(_ x: Int64, _ y: Int16) -> Int64 {
        let lowHalf = Int64(UInt16(truncatingIfNeeded: x) >> 1)
        let partial = sat(shift(sat(shift(sat(lowHalf * Int64(y) * 2), -16)), 1))
        return sat(acc(partial + Int64(hi(x)) * Int64(y) * 2))
    }

    /// 32x32 fractional 乗算（上位半分を残す）。
    static func mul32(_ x: Int64, _ y: Int64) -> Int64 {
        let xl = low(x)
        let yl = low(y)
        let xh = hi(x)
        let yh = hi(y)
        var a = shift(acc(mulUU(xl, yl)), -16)
        a = acc(a + mulUS(xl, yh))
        a = acc(a + mulUS(yl, xh))
        a = shift(a, -16)
        return acc(a + mul(xh, yh))
    }

    /// 32 bit 値の2乗。
    static func square32(_ v: Int64) -> Int64 {
        mul32(v, v)
    }

    /// 丸め: bit15 に半分を足して下を落とす。
    static func round(_ v: Int64) -> Int64 {
        acc(v + 0x8000) & ~0xFFFF
    }

    /// bit15 で丸める fractional 乗算。
    static func mulr(_ x: Int16, _ y: Int16) -> Int64 {
        round(sat(mul(x, y)))
    }

    /// メモリへ往復させたときに残る 32 bit だけを残す。
    static func trunc32(_ v: Int64) -> Int64 {
        Int64(Int32(truncatingIfNeeded: v))
    }

    /// 正規化シフトの6 bit フィールドを符号拡張する。
    static func normShift(_ amount: Int32) -> Int32 {
        let ts = amount & 0x3F
        return ts & 0x20 != 0 ? ts - 64 : ts
    }

    /// 正規化シフト（飽和あり）。
    static func norm(_ v: Int64, _ amount: Int16) -> Int64 {
        sat(shift(acc(v), normShift(Int32(amount))))
    }

    /// 40 bit アキュムレータの冗長符号ビット数。
    /// bit31 へそろえるのに要る左シフト量。0 のときは 0。
    static func exp(_ v: Int64) -> Int32 {
        let v = acc(v)
        if v == 0 { return 0 }
        let mag = v < 0 ? ~v : v
        let top = 63 - Int32(mag.leadingZeroBitCount)
        return 30 - top
    }

    /// 符号付き量のアキュムレータシフト。
    static func shift(_ v: Int64, _ s: Int32) -> Int64 {
        if s >= 0 {
            return acc(v << s)
        } else {
            return acc(v >> (-s))
        }
    }

    private static func restoringStep(_ num: Int64, _ den: Int16) -> Int64 {
        let alu = num - (Int64(den) << 15)
        return acc(alu >= 0 ? (alu << 1) + 1 : num << 1)
    }

    /// 1 bit ずつの回復型除算。商は戻り値の下位ビットにたまる。
    static func restoringDivide(_ num: Int64, _ den: Int16, _ steps: UInt32) -> Int64 {
        var num = num
        for _ in 0..<steps {
            num = restoringStep(num, den)
        }
        return num
    }

    /// 逆数型の除算。値を正規化してから 16383 を割る。
    /// 戻り値は (商, あとで商へ適用する指数)。
    static func normalisedReciprocal(_ value: Int64) -> (quotient: Int64, shift: Int32) {
        let e = exp(value)
        let shiftOut = e + 1
        let normalised = shift(value, e)
        let magnitude = sat(normalised < 0 ? -normalised : normalised) >> 16
        var quotient = restoringDivide(16383 << 16, Int16(truncatingIfNeeded: magnitude), 15)
        quotient = acc(Int64(UInt64(bitPattern: quotient) & 0xFFFF) << 16)
        if hi(normalised) < 0 {
            return (acc(-quotient), shiftOut)
        }
        return (quotient, shiftOut)
    }

    /// numerator / value の符号付き正規化除算。
    static func divide(_ value: Int64, _ numerator: Int16) -> Int64 {
        let negative = value < 0
        let magnitude = negative ? acc(-value) : value
        let e = exp(magnitude)
        let normalised = shift(magnitude, e)
        let quotient = low(restoringDivide(16383 << 16, hi(normalised), 15))
        let product = acc(Int64(quotient) * Int64(numerator) * 2)
        return shift(negative ? acc(-product) : product, e + 1)
    }

    /// 二分探索による平方根。結果は上位半分に入れて返す。
    static func sqrt(_ value: Int64) -> Int64 {
        var r: Int16 = 16384
        for step in 0..<15 {
            let square = acc(Int64(r) * Int64(r) * 2)
            let bit: Int16 = step == 14 ? 0 : (0x2000 >> Int16(step))
            r = r &+ bit
            if acc(square - value) > 0 {
                r = r &- (step == 14 ? 1 : bit << 1)
            }
        }
        return Int64(r) << 16
    }

    /// 平方根の逆数。非正のエネルギーではフルスケールを返す。
    static func inverseSqrt(_ value: Int64) -> Int64 {
        if acc(value) <= 0 {
            return 0x7FFF_FFFF
        }
        let (quotient, shiftOut) = normalisedReciprocal(sqrt(value))
        let amount = shiftOut - 15
        return sat(shift(acc(quotient), amount))
    }
}

private extension Int64 {
    func clamped(to range: ClosedRange<Int64>) -> Int64 {
        Swift.min(Swift.max(self, range.lowerBound), range.upperBound)
    }
}
