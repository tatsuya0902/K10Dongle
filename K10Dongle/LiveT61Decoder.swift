import Foundation

/// 消防 T61（形式B）の実時間復号。
///
/// 届くそばから dibit 列を受け、同期語Bの検出とフレームの
/// 切り出しを進め、組立ブロックがそろうたびに M-CELP 復号して
/// PCM（320 サンプル単位）を出す。計算の中身は、保存済み
/// セッションの復号（T61Decoder.decode と
/// T61SessionDecoder.decodeSession）とそろえてあり、増分で
/// 進める分だけが違う。同じ dibit 列をどう区切って渡しても、
/// セッション全体を一括で復号した結果と一致する。
///
/// 段構成は T61Decoder と同じ:
///   1. 同期語Bの検出と 192 dibit フレームの切り出し
///      （許容不一致数と、フレーム開始位置の間隔 100 以上の
///      ふるい分けも一括復号と同じ）
///   2. フレーム -> TCH 256 bit
///   3. 組立ブロック（前フレーム前半 + 現フレーム後半）への
///      コセットオフセット XOR
///   4. ブロック復号（ハッシュ不一致は抑制ペイロードで埋める）
///   5. 18 バイトへパッキング + 定数 XOR マスク -> M-CELP
///
/// 列が途切れたら breakContinuity() を呼ぶこと。内部の
/// バッファと M-CELP の状態を作り直し、途切れの後ろの列は
/// 新しい列として復号する。
/// 値（置換表やマスクなど）は方式データから受け取る。
final class LiveT61Decoder {
    /// PCM の出力先。ブロック1つにつき 320 サンプル（40ms 分）。
    /// M-CELP のリセットフレームでは、そのブロックの出力は無い
    /// （一括復号と同じ扱い）。
    var onPCM: (([Int16]) -> Void)?

    /// 復号の集計（一括復号の T61Decoder.Stats と同じ数え方）。
    private(set) var stats = T61Decoder.Stats()

    private let params: T61Parameters
    private let tables: McelpTables
    private var mcelp: McelpDecoder

    // dibit バッファと絶対位置（列の先頭を 0 とする通し位置）。
    private var buffer: [UInt8] = []
    /// buffer[0] の絶対位置
    private var base = 0
    /// 同期語を探し始める絶対位置（同期語の開始位置）
    private var scanFrom = 0
    /// フレームの完成を待っている開始位置（絶対）。無ければ nil
    private var pendingStart: Int?
    /// 最後に受け付けたフレームの開始位置（絶対）
    private var lastFrameStart = -1000
    /// 前フレームの TCH（組立ブロックの前半分）
    private var prevTCH: [UInt8]?

    init(params: T61Parameters, tables: McelpTables) {
        self.params = params
        self.tables = tables
        self.mcelp = McelpDecoder(tables: tables)
    }

    /// dibit 列を足す。フレームがそろえば、その場で復号して
    /// onPCM へ出す。
    func feed(_ dibits: [UInt8]) {
        guard !dibits.isEmpty else { return }
        buffer.append(contentsOf: dibits)
        process()
    }

    /// 列の途切れ。バッファと復号の状態を作り直す。
    func breakContinuity() {
        buffer = []
        base = 0
        scanFrom = 0
        pendingStart = nil
        lastFrameStart = -1000
        prevTCH = nil
        mcelp = McelpDecoder(tables: tables)
        stats = T61Decoder.Stats()
    }

    // MARK: - 内部

    private func process() {
        let sync = params.syncPatternB.map { UInt8($0 & 3) }
        let frameLen = params.frameSymbols
        let offset = params.syncOffsetInFrame
        guard !sync.isEmpty, frameLen > 0 else { return }
        while true {
            let end = base + buffer.count
            if let start = pendingStart {
                guard start + frameLen <= end else { return }
                let frame = Array(
                    buffer[(start - base)..<(start - base + frameLen)])
                pendingStart = nil
                acceptFrame(frame, start: start)
                continue
            }
            // 同期語の探索。位置の若い順に調べ、一括復号の
            // ふるい分け（開始位置の間隔 100 以上）と同じ順序で
            // 受け付ける。
            let searchFrom = max(scanFrom, base)
            let lastPos = end - sync.count
            var found: Int?
            if searchFrom <= lastPos {
                var pos = searchFrom
                while pos <= lastPos {
                    var mism = 0
                    for k in 0..<sync.count
                        where buffer[pos - base + k] != sync[k] {
                        mism += 1
                        if mism > params.syncMaxMismatch { break }
                    }
                    if mism <= params.syncMaxMismatch {
                        found = pos
                        break
                    }
                    pos += 1
                }
            }
            guard let pos = found else {
                scanFrom = max(scanFrom, lastPos + 1)
                prune()
                return
            }
            let start = pos - offset
            if start < 0 || start - lastFrameStart < 100 {
                scanFrom = pos + 1
                prune()
                continue
            }
            pendingStart = start
            scanFrom = pos + 1
        }
    }

    /// フレーム1つを受け付け、TCH を取り出す。前フレームの
    /// TCH があれば組立ブロックを復号して PCM を出す。
    private func acceptFrame(_ frame: [UInt8], start: Int) {
        lastFrameStart = start
        stats.frames += 1
        let tch = T61Decoder.frameTCHBits(frame)
        defer { prevTCH = tch }
        guard let prev = prevTCH else { return }
        var block = Array(prev[0..<128]) + Array(tch[128..<256])
        for p in 0..<256 {
            block[p] ^= UInt8(params.cosetBits[p] & 1)
        }
        let (payload, ok) = T61Decoder.decodeBlock(block, params: params)
        if ok { stats.hashOK += 1 }
        stats.blocks += 1
        let usePayload: [UInt8]
        if ok {
            usePayload = payload
        } else {
            // ハッシュ不一致は抑制ペイロードで埋める（一括復号と同じ）
            var supp = [UInt8](repeating: 0, count: 139)
            supp[138] = 1
            usePayload = supp
        }
        let packed = T61Decoder.packPayloads([usePayload], params: params)
        if let ulaw = mcelp.decode([UInt8](packed)) {
            onPCM?(ulaw.map { UlawDecode.toLinear($0) })
        }
        prune()
    }

    /// 済んだ分をバッファから落とす。残すのは、完成待ちの
    /// フレームの開始位置と、次に見つかるフレームの開始位置
    /// （scanFrom - offset）のうち、早い方から。
    private func prune() {
        var keepFrom = scanFrom - params.syncOffsetInFrame
        if let pendingStart {
            keepFrom = min(keepFrom, pendingStart)
        }
        keepFrom = max(keepFrom, base)
        if keepFrom > base {
            buffer.removeFirst(keepFrom - base)
            base = keepFrom
        }
    }
}
