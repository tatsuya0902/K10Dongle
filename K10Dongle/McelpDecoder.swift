import Foundation

/// M-CELP デコーダ（公開クレート mcelp の decoder の写し）。
///
/// フレームを半分ずつ処理する。各半フレームで LSP を補間して
/// 2サブフレーム分の LPC を作り、励起を組み立てて合成し、
/// ポストフィルタと出力フィルタを通す。状態はフレームをまたいで
/// 保持するので、1つのインスタンスへ列の順に渡すこと。
/// 表は方式データから受け取る（このファイルには値を入れていない）。
final class McelpDecoder {
    static let frame = 320
    static let half = 160
    static let excHistory = 154
    static let order = 10

    private let t: McelpTableSet

    private var lsf: McelpLsp.LsfState
    private var gain: McelpGain.GainState
    private var prevLsp: [Int16]
    private var synthMem: [Int16]
    private var exc: [Int16]
    private var speech: [Int16]
    private var shortTermFilter: McelpPostfilter.ShortTermFilter
    private var outputFilter: McelpPostfilter.OutputFilter
    private var referenceLag: Int16
    private var lastHalfLag: Int16
    private var residual: [Int16]
    private var sharpenFixed: Int16
    private var sharpenVoiced: Int16
    private var concealLag: Int16
    private var prevLag: Int16
    private var voiced: Int16
    private var noInterp: Int16
    private var rng: UInt32

    private static let sharpenMin: Int16 = 3277
    private static let sharpenMax: Int16 = 13017
    private static let rngMultiplier: UInt16 = 31821
    private static let rngIncrement: Int16 = 13849

    init(tables: McelpTables) {
        let t = McelpTableSet(tables)
        self.t = t
        lsf = McelpLsp.LsfState(tables: t)
        gain = McelpGain.GainState()
        prevLsp = Array(t.lspMean[0..<Self.order])
        synthMem = [Int16](repeating: 0, count: Self.order)
        exc = [Int16](repeating: 0, count: Self.excHistory + Self.half)
        speech = [Int16](repeating: 0, count: Self.order + Self.half)
        shortTermFilter = McelpPostfilter.ShortTermFilter()
        outputFilter = McelpPostfilter.OutputFilter()
        referenceLag = 60
        lastHalfLag = 60
        residual = [Int16](repeating: 0, count: McelpLtp.resHistory + McelpSynth.subframe)
        sharpenFixed = 3277
        sharpenVoiced = 3277
        concealLag = 60
        prevLag = 60
        voiced = 60
        noInterp = 0
        rng = 21845
    }

    private func reset() {
        let fresh = McelpDecoder(tablesSet: t)
        lsf = fresh.lsf
        gain = fresh.gain
        prevLsp = fresh.prevLsp
        synthMem = fresh.synthMem
        exc = fresh.exc
        speech = fresh.speech
        shortTermFilter = fresh.shortTermFilter
        outputFilter = fresh.outputFilter
        referenceLag = fresh.referenceLag
        lastHalfLag = fresh.lastHalfLag
        residual = fresh.residual
        sharpenFixed = fresh.sharpenFixed
        sharpenVoiced = fresh.sharpenVoiced
        concealLag = fresh.concealLag
        prevLag = fresh.prevLag
        voiced = fresh.voiced
        noInterp = fresh.noInterp
        rng = fresh.rng
    }

    private init(tablesSet: McelpTableSet) {
        t = tablesSet
        lsf = McelpLsp.LsfState(tables: tablesSet)
        gain = McelpGain.GainState()
        prevLsp = Array(tablesSet.lspMean[0..<Self.order])
        synthMem = [Int16](repeating: 0, count: Self.order)
        exc = [Int16](repeating: 0, count: Self.excHistory + Self.half)
        speech = [Int16](repeating: 0, count: Self.order + Self.half)
        shortTermFilter = McelpPostfilter.ShortTermFilter()
        outputFilter = McelpPostfilter.OutputFilter()
        referenceLag = 60
        lastHalfLag = 60
        residual = [Int16](repeating: 0, count: McelpLtp.resHistory + McelpSynth.subframe)
        sharpenFixed = 3277
        sharpenVoiced = 3277
        concealLag = 60
        prevLag = 60
        voiced = 60
        noInterp = 0
        rng = 21845
    }

    // MARK: - 公開入口

    /// 1フレーム（18バイト）-> 320 サンプルの μ-law。
    /// 帯域内リセットフレームでは nil（状態はリセットされる）。
    func decode(_ frame: [UInt8]) -> [UInt8]? {
        guard let linear = decodeLinear(frame) else { return nil }
        return McelpUlaw.frameFromLinear(linear)
    }

    /// 1フレーム（18バイト）-> 320 サンプルの線形 PCM。
    func decodeLinear(_ frame: [UInt8]) -> [Int16]? {
        let words = McelpBitstream.canonicalize(frame)
        if McelpBitstream.isReset(words) {
            reset()
            return nil
        }
        let params = McelpBitstream.unpack(words)
        return decodeParams(params)
    }

    // MARK: - フレーム処理

    private func decodeParams(_ params: McelpBitstream.Params) -> [Int16] {
        let (firstHalfLsp, secondHalfLsp) = decodeSpectrum(params)
        var linear = [Int16](repeating: 0, count: Self.frame)
        for (half, halfLsp) in [firstHalfLsp, secondHalfLsp].enumerated() {
            var slice = Array(linear[(half * Self.half)..<((half + 1) * Self.half)])
            decodeOutputHalf(params, half, halfLsp, &slice)
            for i in 0..<Self.half {
                linear[half * Self.half + i] = slice[i]
            }
        }
        return linear
    }

    private func decodeSpectrum(_ params: McelpBitstream.Params)
        -> (first: [Int16], second: [Int16]) {
        let lsfValues: [Int16]
        if params.suppress {
            lsfValues = McelpLsp.decodeSuppressed(&lsf, t)
        } else {
            let idx = McelpLsp.LsfIndices.unpack(params.field[0], params.field[1])
            lsfValues = McelpLsp.decode(&lsf, idx, t)
        }
        lsf.prevLsf = lsfValues
        let current = McelpLsp.lsfToLsp(lsfValues, t)

        var mid = McelpLsp.midpoint(prevLsp, current)
        let reflection = McelpLsp.reflectionCoefficients(McelpLsp.lspToLpc(current))
        let (flag, forceCurrent) = McelpLsp.interpolationControl(
            reflection, noInterp != 0)
        if forceCurrent {
            mid = current
        }
        noInterp = flag ? 1 : 0
        return (mid, current)
    }

    private func decodeOutputHalf(_ params: McelpBitstream.Params, _ half: Int,
                                  _ halfLsp: [Int16], _ output: inout [Int16]) {
        let subframeLsp = decodeHalf(params, half, halfLsp)
        voiced = 0
        for sub in 0..<2 {
            let at = sub * McelpSynth.subframe
            var slice = Array(output[at..<(at + McelpSynth.subframe)])
            let lag = postfilterSubframe(subframeLsp[sub], at, &slice)
            for i in 0..<McelpSynth.subframe { output[at + i] = slice[i] }
            if lag != 0 {
                voiced = lag
            }
        }
        // 半フレームの最後の10サンプルが次の履歴になる
        for i in 0..<Self.order {
            speech[i] = speech[Self.half + i]
        }
        outputFilter.run(&output, t)
    }

    private func decodeHalf(_ params: McelpBitstream.Params, _ half: Int,
                            _ halfLsp: [Int16]) -> [[Int16]] {
        let pair = McelpLsp.interpolatePair(prevLsp, halfLsp)
        prevLsp = halfLsp
        let subframeLpc = [pair.lpcA, pair.lpcB]
        for sub in 0..<2 {
            decodeSubframe(params, half, sub, subframeLpc[sub])
        }
        // 励起履歴を半フレーム分ずらす
        for i in 0..<Self.excHistory {
            exc[i] = exc[Self.half + i]
        }
        lastHalfLag = prevLag
        return [pair.lspA, pair.lspB]
    }

    private func decodeLag(_ suppressed: Bool, _ sub: Int, _ field: Int16)
        -> McelpPitch.Lag {
        let lag: McelpPitch.Lag
        if suppressed {
            lag = McelpPitch.Lag(integer: concealLag, frac: 0)
            concealLag = min(concealLag + 1, 143)
        } else if sub == 0 {
            lag = McelpPitch.decodeAbsolute(field)
            concealLag = lag.integer
        } else {
            lag = McelpPitch.decodeRelative(field, prevLag)
            concealLag = lag.integer
        }
        if sub == 0 {
            referenceLag = lag.integer
        }
        prevLag = lag.integer
        return lag
    }

    private func updateSharpening(_ lpc: [Int16], _ lag: McelpPitch.Lag) {
        let reflection = McelpLsp.reflectionCoefficients(lpc)
        let gains = McelpExcitation.interpolationGains(
            reflection[0], sharpenFixed, lag.integer, lastHalfLag)
        sharpenFixed = gains.first
        sharpenVoiced = gains.second
    }

    private func decodeFixedCodebook(_ suppressed: Bool, _ field: Int16,
                                     _ lag: McelpPitch.Lag) -> [Int16] {
        let codeIndex = suppressed ? nextRandom() : UInt16(bitPattern: field)
        let innovation = McelpCodebook.decode(codeIndex, t)
        var code = innovation.code
        if lag.integer < Int16(McelpSynth.subframe) {
            let sharpen = (innovation.cls == 5 || innovation.cls == 1 || innovation.cls == 2)
                ? sharpenVoiced : sharpenFixed
            McelpPitch.sharpen(&code, lag, sharpen, t)
        }
        return code
    }

    private func decodeGains(_ suppressed: Bool, _ field: Int16,
                             _ code: [Int16]) -> McelpGain.Gains {
        let gains = suppressed
            ? McelpGain.decodeSuppressed(&gain)
            : McelpGain.decode(&gain, field, code, t)
        sharpenFixed = min(max(gains.pitch, Self.sharpenMin), Self.sharpenMax)
        return gains
    }

    private func decodeSubframe(_ params: McelpBitstream.Params, _ half: Int,
                                _ sub: Int, _ lpc: [Int16]) {
        let at = Self.excHistory + sub * McelpSynth.subframe
        let field = params.subframe(half, sub)

        let lag = decodeLag(params.suppress, sub, field.lag)
        McelpPitch.predict(&exc, at, lag, t)

        updateSharpening(lpc, lag)
        let code = decodeFixedCodebook(params.suppress, field.code, lag)

        let gains = decodeGains(params.suppress, field.gain, code)
        combineExcitation(params.suppress, at, code, gains)
        synthesiseSubframe(sub, at, lpc)
    }

    private func combineExcitation(_ suppressed: Bool, _ at: Int,
                                   _ code: [Int16], _ gains: McelpGain.Gains) {
        let voicedNow = voiced != 0
        for k in 0..<McelpSynth.subframe {
            let innovation = code[k]
            let adaptive = exc[at + k]
            exc[at + k] = Self.excitationSample(
                suppressed, voicedNow, innovation, adaptive, gains)
        }
    }

    private static func excitationSample(_ suppressed: Bool, _ voiced: Bool,
                                         _ innovation: Int16, _ adaptive: Int16,
                                         _ gains: McelpGain.Gains) -> Int16 {
        if !suppressed {
            return McelpExcitation.mixedSample(adaptive, innovation,
                                               gains.pitch, gains.code)
        }
        let value: Int64
        if voiced {
            value = McelpFixed.sat(McelpFixed.acc(McelpFixed.shift(
                McelpFixed.acc(Int64(gains.pitch) * Int64(adaptive) * 2), 1) + (1 << 15)))
        } else {
            value = McelpFixed.sat(McelpFixed.acc(McelpFixed.shift(
                McelpFixed.acc(Int64(gains.code) * Int64(innovation) * 2), 2) + (1 << 15)))
        }
        return McelpFixed.hi(value)
    }

    private func synthesiseSubframe(_ sub: Int, _ at: Int, _ lpc: [Int16]) {
        var out = [Int16](repeating: 0, count: McelpSynth.subframe)
        let input = Array(exc[at..<(at + McelpSynth.subframe)])
        McelpSynth.synthesis(lpc, input, &out, &synthMem)
        let dst = Self.order + sub * McelpSynth.subframe
        for i in 0..<McelpSynth.subframe {
            speech[dst + i] = out[i]
        }
    }

    // MARK: - ポストフィルタ

    private func updatePostfilterResidual(_ numerator: [Int16], _ at: Int) {
        let speechSlice = Array(speech[at..<(at + Self.order + McelpSynth.subframe)])
        var residualBlock = [Int16](repeating: 0, count: McelpSynth.subframe)
        McelpPostfilter.inverseFilter(numerator, speechSlice, &residualBlock)
        for i in 0..<McelpSynth.subframe {
            residual[McelpLtp.resHistory + i] = residualBlock[i]
        }
    }

    private func postfilterSubframe(_ subframeLsp: [Int16], _ at: Int,
                                    _ out: inout [Int16]) -> Int16 {
        let coefficients = McelpPostfilter.Coefficients(subframeLsp, t)
        updatePostfilterResidual(coefficients.numerator, at)

        var filtered = [Int16](repeating: 0, count: McelpSynth.subframe)
        let lag = McelpLtp.filter(residual, referenceLag, &filtered, t)

        let speechBlock = speech[(Self.order + at)..<(Self.order + at + McelpSynth.subframe)]
        let compensated = shortTermFilter.filter(
            coefficients, speechBlock, filtered, t)
        for i in 0..<McelpSynth.subframe { out[i] = compensated[i] }

        // 残差履歴をずらす
        for i in 0..<McelpLtp.resHistory {
            residual[i] = residual[McelpSynth.subframe + i]
        }
        return lag
    }

    // MARK: - 乱数（消失フレームの代替インデックス用）

    private func nextRandom() -> UInt16 {
        let upper = Int64(UInt16(truncatingIfNeeded: rng >> 16))
            * Int64(Self.rngMultiplier) * 2
        let lower = Int64(UInt16(truncatingIfNeeded: rng))
            * Int64(Self.rngMultiplier) * 2
        let mixed = McelpFixed.acc(
            McelpFixed.shift(McelpFixed.acc(upper), 15)
                + McelpFixed.shift(lower, -1)
                + Int64(Self.rngIncrement))
        rng = UInt32(truncatingIfNeeded: mixed)
        return UInt16(truncatingIfNeeded: rng)
    }
}
