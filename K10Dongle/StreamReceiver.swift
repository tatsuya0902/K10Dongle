import Foundation

/// 本体から届く枠の振り分けと、シンボル列（種別 728）の受け処理を担う。
///
/// - 受信バイト列は DongleDeframer で枠に切り直し、CRC を検証する
/// - 枠はまず種別で振り分ける。流している間は、生存の合図
///   （種別723の動作 0xFF）への状態の返事（種別723）が約2秒ごとに
///   返ってくるため、シンボル列（種別 728）の間に返事の枠が混ざる
/// - 種別723の返事は状態の応答として StreamController へ渡し、
///   セッション保存へも残す（control_frames.jsonl）。流しの欠け集計や
///   CRC 不一致の数には混ぜない
/// - 種別 728 は欠けの集計をし、セッション保存へ
///   （stream_frames.jsonl と frames.jsonl）書き出す。CRC 不一致で
///   捨てるのはこの種別の枠だけを数える
/// - それ以外の種別は、壊れた枠として数えず静かに無視する
///   （記録には種別だけ残す）
///
/// 欠けの集計は2種類を分けて数える。
/// - 枠の欠け: 通し番号の飛び。BLE の転送で枠が届かなかった分
/// - 取りこぼし: 本体側で落としたシンボル。枠内の「落とした累計」の
///   増分で数えるのが本筋で、シンボル通算位置（枠末尾までの累計）の
///   連続性でも確かめる。前の枠の通算位置＋この枠のシンボル数＋
///   落とした累計の増分と、この枠の通算位置が一致しない分は、
///   届かなかった枠が運んでいたシンボルなど、累計で説明できない
///   飛びとして別に数える
final class StreamReceiver: ObservableObject {
    // 表示用。内部カウンタを 0.25 秒ごとにまとめて写す。
    @Published private(set) var framesReceived = 0
    @Published private(set) var crcFailures = 0
    @Published private(set) var totalSymbols = 0
    @Published private(set) var bleLostFrames = 0
    @Published private(set) var deviceDroppedSymbols = 0

    /// 保存先。ContentView が SessionRecorder をつなぐ。
    weak var recorder: SessionRecorder?
    /// チャンク受信時点の RSSI を返す先。ContentView が BLEManager へつなぐ。
    var rssiProvider: (() -> Int?)?
    /// 種別723の応答の渡し先。ContentView が StreamController へつなぐ。
    var onControlResponse: ((Data) -> Void)?

    private let deframer = DongleDeframer()

    // 内部カウンタ（単調増加。表示用とは別に持ち、セッション集計に使う）
    private var countFrames = 0
    private var countCRC = 0
    private var countSymbols = 0
    private var countLost = 0
    private var countDuplicates = 0
    private var countDroppedByPosition = 0
    private var countDroppedByCounter = 0
    private var countRewinds = 0

    // 追跡状態（最後に受けた枠の値）
    private var lastSequence: UInt16?
    private var lastEndPosition: UInt32?
    private var lastDroppedTotal: UInt32?

    private var lastPublishedAt = Date.distantPast

    // セッション集計の基準（保存開始後に初めてデータが届いた時点のカウンタ）
    private struct Baseline {
        var frames: Int
        var crc: Int
        var symbols: Int
        var lost: Int
        var duplicates: Int
        var droppedByPosition: Int
        var droppedByCounter: Int
        var rewinds: Int
        var discardedBytes: Int
    }
    private var sessionBaseline: Baseline?

    // MARK: - 受信

    func receive(_ data: Data) {
        captureBaselineIfNeeded()
        var changed = false
        for frame in deframer.feed(data) {
            // まず種別で振り分ける。CRC の数え方と記録先は種別ごとに決まる。
            let type = DongleProtocol.payloadType(frame.payload)
            if !frame.crcValid {
                switch type {
                case DongleProtocol.captureControlType:
                    // 種別723の返事は、CRC が合わなくても流しの
                    // CRC 不一致には数えない。中身は信用できないので
                    // 状態としては扱わず、記録だけ残す。
                    recorder?.appendControlFrame(
                        type: DongleProtocol.captureControlType, flag: nil,
                        crc: "ng", payloadLength: frame.payload.count,
                        rssi: rssiProvider?())
                case .some(let other) where other != DongleProtocol.streamType:
                    // それ以外の種別も、壊れた枠として数えず種別だけ残す。
                    recorder?.appendControlFrame(
                        type: other, flag: nil, crc: "ng",
                        payloadLength: frame.payload.count,
                        rssi: rssiProvider?())
                default:
                    // 種別 728（と、種別が読めない枠）は従来どおり
                    // 流しの CRC 不一致として数え、記録する。
                    countCRC += 1
                    recorder?.appendStreamFrame(
                        seq: nil, endPosition: nil, droppedTotal: nil, symbolCount: nil,
                        crc: "ng", payloadLength: frame.payload.count,
                        rssi: rssiProvider?())
                }
                changed = true
                continue
            }
            switch type {
            case DongleProtocol.streamType:
                if let stream = DongleProtocol.parseStreamFrame(payload: frame.payload) {
                    handleStreamFrame(stream, crcFieldWasFFFF: frame.crcFieldWasFFFF,
                                      payloadLength: frame.payload.count)
                    changed = true
                }
            case DongleProtocol.captureControlType:
                // 状態の応答。StreamController がフラグ（+4 の u32）で
                // 取り込み状態を判定する。記録にもフラグごと残す。
                onControlResponse?(frame.payload)
                recorder?.appendControlFrame(
                    type: DongleProtocol.captureControlType,
                    flag: DongleProtocol.captureControlFlag(from: frame.payload),
                    crc: frame.crcFieldWasFFFF ? "ffff" : "ok",
                    payloadLength: frame.payload.count,
                    rssi: rssiProvider?())
                changed = true
            case .some(let other):
                // それ以外の種別は静かに無視する。記録には種別だけ残す。
                recorder?.appendControlFrame(
                    type: other, flag: nil,
                    crc: frame.crcFieldWasFFFF ? "ffff" : "ok",
                    payloadLength: frame.payload.count,
                    rssi: rssiProvider?())
            case nil:
                break
            }
        }
        if changed { publishIfDue() }
    }

    /// 開始し直しのときに、通し番号と通算位置の追跡をリセットする。
    /// カウンタもその回の分だけに数え直す。
    func resetTracking() {
        lastSequence = nil
        lastEndPosition = nil
        lastDroppedTotal = nil
        countFrames = 0
        countCRC = 0
        countSymbols = 0
        countLost = 0
        countDuplicates = 0
        countDroppedByPosition = 0
        countDroppedByCounter = 0
        countRewinds = 0
        publish()
    }

    // MARK: - シンボル列の枠の処理

    private func handleStreamFrame(_ frame: DongleProtocol.StreamFrame,
                                   crcFieldWasFFFF: Bool,
                                   payloadLength: Int) {
        countFrames += 1
        countSymbols += frame.symbolCount

        // 通し番号の飛び（BLE 側の欠け）と、本体側の取りこぼしを
        // 分けて数える。重複や古い枠は位置の追跡に混ぜない。
        var trackPosition = true
        if let last = lastSequence {
            let diff = frame.sequence &- last
            if diff == 0 || diff > 0x8000 {
                countDuplicates += 1
                trackPosition = false
            } else if diff > 1 {
                countLost += Int(diff - 1)
            }
        }
        lastSequence = frame.sequence

        if trackPosition {
            // 本体側で落とした数は、枠内の「落とした累計」の増分で数える。
            var droppedDelta: UInt32 = 0
            if let lastDropped = lastDroppedTotal {
                let delta = frame.droppedTotal &- lastDropped
                if delta < 0x8000_0000 {
                    droppedDelta = delta
                    countDroppedByCounter += Int(delta)
                }
            }
            lastDroppedTotal = frame.droppedTotal

            // 通算位置は「この枠の最後のシンボルまでの累計」。
            // 前の枠の通算位置＋この枠のシンボル数＋落とした累計の増分と
            // 一致するはずで、余った飛びは累計で説明できない分
            // （届かなかった枠が運んでいたシンボルなど）として数える。
            if let lastEnd = lastEndPosition {
                let expected = lastEnd &+ UInt32(frame.symbolCount) &+ droppedDelta
                let delta = frame.symbolEndPosition &- expected
                if delta != 0 {
                    if delta < 0x8000_0000 {
                        countDroppedByPosition += Int(delta)
                    } else {
                        // 位置が後ろに戻った。数え方を誤らないよう
                        // 欠けには入れず、戻りの件数として分ける。
                        countRewinds += 1
                    }
                }
            }
            lastEndPosition = frame.symbolEndPosition
        }

        let rssi = rssiProvider?()
        recorder?.appendStreamFrame(
            seq: frame.sequence, endPosition: frame.symbolEndPosition,
            droppedTotal: frame.droppedTotal, symbolCount: frame.symbolCount,
            crc: crcFieldWasFFFF ? "ffff" : "ok",
            payloadLength: payloadLength, rssi: rssi)
        recorder?.appendFrame(bits: frame.bits, soft: frame.soft, rssi: rssi)
        // 方式が要るセッションでは、通算位置つきの詳細記録も残す
        // （T98 の書き出しで、欠けの位置を含めて復元するため）。
        if recorder?.wantsSymbolDetail == true {
            recorder?.appendSymbols(
                seq: frame.sequence, endPosition: frame.symbolEndPosition,
                droppedTotal: frame.droppedTotal, symbols: frame.symbols)
        }
    }

    // MARK: - セッション集計

    private func captureBaselineIfNeeded() {
        guard recorder?.isRecording == true, sessionBaseline == nil else { return }
        sessionBaseline = Baseline(
            frames: countFrames, crc: countCRC, symbols: countSymbols,
            lost: countLost, duplicates: countDuplicates,
            droppedByPosition: countDroppedByPosition,
            droppedByCounter: countDroppedByCounter,
            rewinds: countRewinds,
            discardedBytes: deframer.discardedByteCount)
    }

    /// 保存停止時に SessionRecorder から呼ばれる。
    /// 保存中に届いた分の増分だけを集計として返す。
    /// 保存中にデータが届いていなければ nil。
    func sessionSummary() -> [String: Any]? {
        guard let baseline = sessionBaseline else { return nil }
        sessionBaseline = nil
        // リセットをまたいだ場合は、その回の分だけが残っているので
        // 現在値をそのまま使う。
        func delta(_ now: Int, _ base: Int) -> Int {
            now >= base ? now - base : now
        }
        return [
            "framesReceived": delta(countFrames, baseline.frames),
            "crcFailures": delta(countCRC, baseline.crc),
            "totalSymbols": delta(countSymbols, baseline.symbols),
            "bleLostFrames": delta(countLost, baseline.lost),
            "duplicateFrames": delta(countDuplicates, baseline.duplicates),
            "deviceDroppedSymbolsByPosition": delta(countDroppedByPosition, baseline.droppedByPosition),
            "deviceDroppedSymbolsByCounter": delta(countDroppedByCounter, baseline.droppedByCounter),
            "positionRewinds": delta(countRewinds, baseline.rewinds),
            "discardedBytes": delta(deframer.discardedByteCount, baseline.discardedBytes),
        ]
    }

    // MARK: - 表示への反映

    private func publishIfDue() {
        if Date().timeIntervalSince(lastPublishedAt) >= 0.25 {
            publish()
        }
    }

    private func publish() {
        lastPublishedAt = Date()
        framesReceived = countFrames
        crcFailures = countCRC
        totalSymbols = countSymbols
        bleLostFrames = countLost
        // 表示の「取りこぼし」は本体側で落とした数なので、
        // 枠内の「落とした累計」の増分で数えた値を使う。
        // 通算位置の連続性から求めた残りの飛びは集計（summary）にだけ残す。
        deviceDroppedSymbols = countDroppedByCounter
    }
}
