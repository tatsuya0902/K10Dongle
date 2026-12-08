import Foundation

/// 固定（イノベーション）コードブック（公開クレート mcelp の
/// codebook 段の写し）。16 bit のインデックスを6つのクラスへ
/// 分類し、クラスごとにパルス配置へ展開する。
enum McelpCodebook {
    static let classes = 6
    static let altClass = 5
    static let altPulses = 5
    static let altAmplitude: Int16 = 8192
    static let shapeLen = 20
    static let positionsPerSlot = 40
    static let maxPulses = 3

    struct Innovation {
        var code: [Int16]
        var cls: Int
    }

    private static func classify(_ indexIn: UInt16, _ t: McelpTableSet) -> (Int, UInt16) {
        let index = min(indexIn, UInt16(truncatingIfNeeded: t.fcbIndexLimit[0]) &- 1)
        var cls = 0
        for k in (0..<classes).reversed() {
            if index >= UInt16(truncatingIfNeeded: t.fcbClassBase[k]) {
                cls = k
                break
            }
        }
        return (cls, index)
    }

    private static func decompose(_ cls: Int, _ index: UInt16, _ pulses: Int,
                                  _ t: McelpTableSet)
        -> (positions: [Int16], signs: [Int16]) {
        var rest = Int64(index) - Int64(UInt16(bitPattern: t.fcbClassBase[cls]))
        var signs = [Int16](repeating: 0, count: maxPulses)
        for s in 0..<pulses {
            signs[s] = Int16(truncatingIfNeeded: rest & 1)
            rest = McelpFixed.shift(rest, -1)
        }
        var positions = [Int16](repeating: 0, count: maxPulses)
        var value = rest << 16
        for k in (0..<pulses).reversed() {
            let recip = t.fcbRadixInv[maxPulses * cls + k]
            let radix = t.fcbRadix[maxPulses * cls + k]
            let quotient = McelpFixed.hi(McelpFixed.shift(
                McelpFixed.acc(Int64(McelpFixed.hi(value)) * Int64(recip) * 2), -2))
            value = McelpFixed.acc(value - ((Int64(quotient) * Int64(radix) * 2) << 15))
            positions[k] = McelpFixed.hi(value)
            value = Int64(quotient) << 16
        }
        return (positions, signs)
    }

    private static func placeShapes(_ cls: Int, _ positions: [Int16], _ signs: [Int16],
                                    _ pulses: Int, _ t: McelpTableSet) -> [Int16] {
        let firstShape = Int(t.fcbShapeSel[maxPulses * cls])
        var code = [Int16](repeating: 0, count: McelpSynth.subframe)
        for k in 0..<pulses {
            let slot = Int(positions[k])
            let pos = Int(t.fcbPositions[positionsPerSlot * (maxPulses * cls + k) + slot])
            let shapeStart = shapeLen * (firstShape + k)
            let end = min(McelpSynth.subframe, pos + shapeLen)
            if pos < end {
                for n in pos..<end {
                    let x = Int64(code[n]) << 16
                    let y = Int64(t.fcbShapes[shapeStart + (n - pos)]) << 16
                    code[n] = McelpFixed.hi(signs[k] != 0
                        ? McelpFixed.acc(x + y)
                        : McelpFixed.acc(x - y))
                }
            }
        }
        return code
    }

    private static func alternative(_ index: UInt16, _ t: McelpTableSet) -> [Int16] {
        let rest = Int64(index) - Int64(UInt16(bitPattern: t.fcbClassBase[altClass]))
        let upper = McelpFixed.shift(rest, -7)
        let lower = rest - McelpFixed.shift(upper, 7)
        var code = [Int16](repeating: 0, count: McelpSynth.subframe)
        for (base, offset) in [(t.fcbAltA, upper), (t.fcbAltB, lower)] {
            let off = Int(offset)
            for k in 0..<altPulses {
                let entry = base[altPulses * off + k]
                let pos = Int(entry == Int16.min ? 32768 : abs(Int(entry))) - 1
                let x = Int64(code[pos]) << 16
                let amp = Int64(altAmplitude) << 16
                code[pos] = McelpFixed.hi(entry <= 0
                    ? McelpFixed.acc(x - amp)
                    : McelpFixed.acc(x + amp))
            }
        }
        return code
    }

    /// 1サブフレーム分のイノベーション列を復号する。
    static func decode(_ index: UInt16, _ t: McelpTableSet) -> Innovation {
        let (cls, idx) = classify(index, t)
        if cls == altClass {
            return Innovation(code: alternative(idx, t), cls: cls)
        }
        let pulses = Int(t.fcbPulses[cls])
        let (positions, signs) = decompose(cls, idx, pulses, t)
        return Innovation(code: placeShapes(cls, positions, signs, pulses, t), cls: cls)
    }
}
