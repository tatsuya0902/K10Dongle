import Foundation

/// M-CELP の表を使いやすい形（Int16 の配列）に展開したもの。
/// 方式データ（McelpTables）から1回だけ作り、復号中はこれを参照する。
struct McelpTableSet {
    let lsfMean: [Int16]
    let lsfCb1: [Int16]
    let lsfCb2: [Int16]
    let lsfMaPred: [Int16]
    let lsfMaGain: [Int16]
    let lsfMaGainInv: [Int16]
    let cos: [Int16]
    let cosSlope: [Int16]
    let acos: [Int16]
    let lspMean: [Int16]
    let pfLsfBias: [Int16]
    let pfLsfWeight1: [Int16]
    let pfLsfWeight2: [Int16]
    let gainCb1: [Int16]
    let gainCb2: [Int16]
    let gainPred: [Int16]
    let log2: [Int16]
    let pow2: [Int16]
    let fcbPulses: [Int16]
    let fcbRadix: [Int16]
    let fcbRadixInv: [Int16]
    let fcbPositions: [Int16]
    let fcbClassBase: [Int16]
    let fcbIndexLimit: [Int16]
    let fcbShapeSel: [Int16]
    let fcbShapes: [Int16]
    let fcbAltA: [Int16]
    let fcbAltB: [Int16]
    let outFir: [Int16]
    let outIir: [Int16]
    let pitchInterp: [Int16]
    let searchFilter: [Int16]
    let refineFilter: [Int16]

    init(_ tables: McelpTables) {
        lsfMean = tables.i16s(\.lsfMean)
        lsfCb1 = tables.i16s(\.lsfCb1)
        lsfCb2 = tables.i16s(\.lsfCb2)
        lsfMaPred = tables.i16s(\.lsfMaPred)
        lsfMaGain = tables.i16s(\.lsfMaGain)
        lsfMaGainInv = tables.i16s(\.lsfMaGainInv)
        cos = tables.i16s(\.cos)
        cosSlope = tables.i16s(\.cosSlope)
        acos = tables.i16s(\.acos)
        lspMean = tables.i16s(\.lspMean)
        pfLsfBias = tables.i16s(\.pfLsfBias)
        pfLsfWeight1 = tables.i16s(\.pfLsfWeight1)
        pfLsfWeight2 = tables.i16s(\.pfLsfWeight2)
        gainCb1 = tables.i16s(\.gainCb1)
        gainCb2 = tables.i16s(\.gainCb2)
        gainPred = tables.i16s(\.gainPred)
        log2 = tables.i16s(\.log2)
        pow2 = tables.i16s(\.pow2)
        fcbPulses = tables.i16s(\.fcbPulses)
        fcbRadix = tables.i16s(\.fcbRadix)
        fcbRadixInv = tables.i16s(\.fcbRadixInv)
        fcbPositions = tables.i16s(\.fcbPositions)
        fcbClassBase = tables.i16s(\.fcbClassBase)
        fcbIndexLimit = tables.i16s(\.fcbIndexLimit)
        fcbShapeSel = tables.i16s(\.fcbShapeSel)
        fcbShapes = tables.i16s(\.fcbShapes)
        fcbAltA = tables.i16s(\.fcbAltA)
        fcbAltB = tables.i16s(\.fcbAltB)
        outFir = tables.i16s(\.outFir)
        outIir = tables.i16s(\.outIir)
        pitchInterp = tables.i16s(\.pitchInterp)
        searchFilter = tables.i16s(\.searchFilter)
        refineFilter = tables.i16s(\.refineFilter)
    }
}
