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
/// - 種別701はハンドシェイクへの返事として StreamController へ
///   渡し、記録にも残す。723の応答処理には混ぜない
/// - 種別720は現状読み取り（メモリ読み取り）への応答として
///   StreamController へ渡し、記録にも残す
/// - 種別 728 は欠けの集計をし、セッション保存へ
///   （stream_frames.jsonl と frames.jsonl）書き出す。CRC 不一致で
///   捨てるのはこの種別の枠だけを数える
/// - それ以外の種別は、壊れた枠として数えず静かに無視する
///   （記録には種別だけ残す）
///
/// 輸送層の生バイト列（stream.bin / chunks.jsonl）の書き込みも
/// ここが担う（届いたチャンクをそのまま SessionRecorder へ渡す）。
///
/// 信号トリガー保存もここが担う。待機中は、届いたチャンクと枠を
/// 時刻順のバッファに残しながら同期語を見張り、一致したら
/// セッションを始めてバッファの直前分から書き込む。同期語の
/// 一致が途絶えて一定時間たったらセッションを閉じる
/// （1送信＝1セッション）。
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

    /// 信号トリガー保存の待機中かどうか。
    @Published private(set) var triggerArmed = false
    /// 信号トリガー保存でセッションを開いている最中かどうか。
    @Published private(set) var triggerInSegment = false

    /// 受信信号の強さの目安（0.0〜1.0）。届いた枠のシンボルの
    /// 信頼度の平均から求める。接続の電波強度（BLE の RSSI）とは
    /// 別物で、S メーター表示の材料にする。
    @Published private(set) var signalLevel: Double = 0
    /// 直近に枠が届いている（信号がある）かどうか。
    @Published private(set) var signalPresent = false
    /// 本体が最後に受け取った種別723の動作番号（流しの枠の
    /// +3 の直近値。dongle19 から入る。dongle17 では 0）。
    /// 「本体が最後に受けた命令」の手がかりとして記録と
    /// 参考表示に使うだけで、状態の判定には使わない。
    @Published private(set) var lastDeviceAction: UInt8?
    /// 流しの枠の方式ビット（+7 の bit0）の直近値
    /// （true = T98、false = T61。dongle19 から入る。
    /// dongle17 では常に false）。記録と参考表示にとどめ、
    /// 画面の状態を決める用途には使わない。
    @Published private(set) var lastStreamModeIsT98: Bool?
    /// 同期が取れている（同期語が一致した、またはトリガー保存の
    /// セッションを開いている）かどうか。BUSY 表示の材料にする。
    @Published private(set) var syncLocked = false

    /// 保存先。ContentView が SessionRecorder をつなぐ。
    weak var recorder: SessionRecorder?
    /// BLE の診断記録の残し先。ContentView が BLELogStore.shared を
    /// つなぐ。受信した枠を、種別と CRC の判定結果つきで残す
    /// （流しの種別728は集計だけ）。つながっていないとき
    /// （検証ハーネスなど）は何も残さない。
    var logStore: BLELogStore?
    /// チャンク受信時点の RSSI を返す先。ContentView が BLEManager へつなぐ。
    var rssiProvider: (() -> Int?)?
    /// 種別723の応答の渡し先。ContentView が StreamController へつなぐ。
    var onControlResponse: ((Data) -> Void)?
    /// 種別701（ハンドシェイクへの返事）の渡し先。ContentView が
    /// StreamController へつなぐ。723の応答処理とは分けてある。
    var onHandshakeResponse: (() -> Void)?
    /// 種別720（現状読み取りへの応答）の渡し先。ContentView が
    /// StreamController へつなぐ。
    var onMemoryReadResponse: ((Data) -> Void)?
    /// 受信のたびの通知先。ContentView が StreamController の
    /// 受信駆動の合図（noteReceivedActivity）へつなぐ。
    var onReceiveActivity: (() -> Void)?
    /// ライブ再生への dibit 列の渡し先。ContentView が
    /// LiveAudioController へつなぐ。トリガー保存とは独立に、
    /// 位置が連続している枠の列だけを渡す。
    var onLiveSymbols: (([UInt8]) -> Void)?
    /// ライブ再生への途切れの知らせ。位置の連続が切れた
    /// ところ（欠けのある枠、CRC 不一致、追跡のリセット）で呼ぶ。
    var onLiveBreak: (() -> Void)?
    /// トリガー保存のセッション開始に要る情報の供給元。
    /// ContentView が、現在の方式データと周波数から組み立てて返す。
    /// セッションを始められない状態（方式データが無い等）では nil。
    var triggerSessionProvider: (() -> SignalTrigger.SessionInfo?)?

    /// トリガー保存で、ヒットより前にさかのぼって含める時間（秒）。
    var triggerPreRoll: TimeInterval = 2.0
    /// トリガー保存で、同期語の一致が途絶えてからセッションを
    /// 閉じるまでの時間（秒）。
    var triggerHangTime: TimeInterval = 3.0
    /// トリガー保存で、保存を始めるのに要る同期語の一致回数
    /// （直近1秒以内の回数）。スケルチ相当の設定から
    /// ContentView が対応づける。既定は1回（従来動作）。
    var triggerRequiredHits: Int = 1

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
    /// 枠のヘッダーに入っていた動作番号と方式ビットの直近値
    /// （publish で表示用へ写す。記録と参考表示だけに使う）
    private var latestDeviceAction: UInt8?
    private var latestStreamModeIsT98: Bool?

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

    // MARK: - トリガー保存のバッファ

    /// バッファに残す1件。recorder へ書けたかどうかを持ち、
    /// セッション開始時の再生と、その場の書き込みで二重に
    /// ならないようにする。
    private final class BufferedItem {
        enum Kind {
            case chunk(data: Data, rssi: Int?)
            case streamFrame(frame: DongleProtocol.StreamFrame,
                             crcFieldWasFFFF: Bool, payloadLength: Int, rssi: Int?)
            case streamFrameBadCRC(payloadLength: Int, rssi: Int?)
            case controlFrame(type: UInt16, flag: UInt32?, crc: String,
                              payloadLength: Int, rssi: Int?)
        }
        let kind: Kind
        /// 届いた時刻
        let at: Date
        /// この件を数える直前のカウンタ（枠の件だけ持つ。
        /// セッション集計の基準点を、再生の開始位置に合わせるため）
        let countersBefore: Baseline?
        var written = false

        init(kind: Kind, at: Date, countersBefore: Baseline?) {
            self.kind = kind
            self.at = at
            self.countersBefore = countersBefore
        }
    }

    private var buffer: [BufferedItem] = []
    private var detector: SyncPatternDetector?
    private var lastHitAt: Date?
    private var triggerTimer: Timer?
    /// 直近の同期語の一致時刻（保存開始の回数条件の判定用）
    private var recentHitTimes: [Date] = []
    /// モニター（[MONI] 押し続け）でセッションを開いている最中か。
    /// 押している間は、一致が途絶えてもセッションを閉じない。
    private var monitorHeld = false
    /// 信号表示（signalLevel 等）の材料
    private var levelAverage: Double = 0
    private var lastFrameAt: Date?
    private var displayTimer: Timer?
    /// トリガー保存のセッションで、再生分とライブ分の時刻の並びを
    /// そろえるためのずれ（セッション開始時に決める）。
    private var segmentDateShift: TimeInterval = 0

    // MARK: - 受信

    func receive(_ data: Data) {
        // 受信駆動の合図の判定は、届いた時点で先に行う
        // （バックグラウンドでタイマーが止まっていても、
        // 枠が届くたびに合図の間隔を確かめられるように）。
        onReceiveActivity?()
        let now = Date()
        let rssi = rssiProvider?()
        captureBaselineIfNeeded()
        checkTriggerTimeout(now: now)
        // 輸送層の生バイト列は、枠の処理より先にそのまま残す。
        let chunk = BufferedItem(kind: .chunk(data: data, rssi: rssi),
                                 at: now, countersBefore: nil)
        appendToBuffer(chunk)
        writeItem(chunk)

        var changed = false
        for frame in deframer.feed(data) {
            // まず種別で振り分ける。CRC の数え方と記録先は種別ごとに決まる。
            let type = DongleProtocol.payloadType(frame.payload)
            // 診断記録（BLE ログ）へも残す。制御系は全件、
            // 流しの種別728は集計だけ（落とした数の累計は、
            // 解釈できた枠から取る）。
            if let logStore {
                let crcLabel = !frame.crcValid ? "ng"
                    : (frame.crcFieldWasFFFF ? "ffff" : "ok")
                if type == DongleProtocol.streamType {
                    let parsed = frame.crcValid
                        ? DongleProtocol.parseStreamFrame(payload: frame.payload)
                        : nil
                    logStore.noteStreamFrame(
                        crcValid: frame.crcValid,
                        droppedTotal: parsed?.droppedTotal,
                        lastAction: parsed?.lastAction,
                        modeIsT98: parsed?.modeIsT98)
                } else {
                    logStore.recordReceived(
                        type: type, payloadLength: frame.payload.count,
                        crc: crcLabel)
                }
            }
            if !frame.crcValid {
                switch type {
                case DongleProtocol.captureControlType:
                    // 種別723の返事は、CRC が合わなくても流しの
                    // CRC 不一致には数えない。中身は信用できないので
                    // 状態としては扱わず、記録だけ残す。
                    let item = BufferedItem(
                        kind: .controlFrame(
                            type: DongleProtocol.captureControlType, flag: nil,
                            crc: "ng", payloadLength: frame.payload.count,
                            rssi: rssi),
                        at: now, countersBefore: nil)
                    appendToBuffer(item)
                    writeItem(item)
                case .some(let other) where other != DongleProtocol.streamType:
                    // それ以外の種別も、壊れた枠として数えず種別だけ残す。
                    let item = BufferedItem(
                        kind: .controlFrame(
                            type: other, flag: nil, crc: "ng",
                            payloadLength: frame.payload.count, rssi: rssi),
                        at: now, countersBefore: nil)
                    appendToBuffer(item)
                    writeItem(item)
                default:
                    // 種別 728（と、種別が読めない枠）は従来どおり
                    // 流しの CRC 不一致として数え、記録する。
                    let before = counterSnapshot()
                    countCRC += 1
                    detector?.breakContinuity()
                    onLiveBreak?()
                    let item = BufferedItem(
                        kind: .streamFrameBadCRC(
                            payloadLength: frame.payload.count, rssi: rssi),
                        at: now, countersBefore: before)
                    appendToBuffer(item)
                    openSegmentIfMonitorHeld(at: now)
                    writeItem(item)
                }
                changed = true
                continue
            }
            switch type {
            case DongleProtocol.streamType:
                if let stream = DongleProtocol.parseStreamFrame(payload: frame.payload) {
                    handleStreamFrame(stream, crcFieldWasFFFF: frame.crcFieldWasFFFF,
                                      payloadLength: frame.payload.count,
                                      rssi: rssi, at: now)
                    changed = true
                }
            case DongleProtocol.handshakeResponseType:
                // ハンドシェイク（種別700）への返事。StreamController
                // の開始待ちを進める。記録にも残す。
                onHandshakeResponse?()
                let item = BufferedItem(
                    kind: .controlFrame(
                        type: DongleProtocol.handshakeResponseType, flag: nil,
                        crc: frame.crcFieldWasFFFF ? "ffff" : "ok",
                        payloadLength: frame.payload.count, rssi: rssi),
                    at: now, countersBefore: nil)
                appendToBuffer(item)
                writeItem(item)
                changed = true
            case DongleProtocol.readMemoryType:
                // 現状読み取り（種別720）への応答。StreamController
                // の読み取り手順へ渡す。記録にも残す。
                onMemoryReadResponse?(frame.payload)
                let item = BufferedItem(
                    kind: .controlFrame(
                        type: DongleProtocol.readMemoryType, flag: nil,
                        crc: frame.crcFieldWasFFFF ? "ffff" : "ok",
                        payloadLength: frame.payload.count, rssi: rssi),
                    at: now, countersBefore: nil)
                appendToBuffer(item)
                writeItem(item)
                changed = true
            case DongleProtocol.captureControlType:
                // 状態の応答。StreamController がフラグ（+4 の u32）で
                // 取り込み状態を判定する。記録にもフラグごと残す。
                onControlResponse?(frame.payload)
                let item = BufferedItem(
                    kind: .controlFrame(
                        type: DongleProtocol.captureControlType,
                        flag: DongleProtocol.captureControlFlag(from: frame.payload),
                        crc: frame.crcFieldWasFFFF ? "ffff" : "ok",
                        payloadLength: frame.payload.count, rssi: rssi),
                    at: now, countersBefore: nil)
                appendToBuffer(item)
                writeItem(item)
                changed = true
            case .some(let other):
                // それ以外の種別は静かに無視する。記録には種別だけ残す。
                let item = BufferedItem(
                    kind: .controlFrame(
                        type: other, flag: nil,
                        crc: frame.crcFieldWasFFFF ? "ffff" : "ok",
                        payloadLength: frame.payload.count, rssi: rssi),
                    at: now, countersBefore: nil)
                appendToBuffer(item)
                writeItem(item)
            case nil:
                break
            }
        }
        if changed { publishIfDue() }
    }

    /// 開始し直しのときに、通し番号と通算位置の追跡をリセットする。
    /// カウンタもその回の分だけに数え直す。トリガーのバッファは
    /// 位置の前提が変わるので空にする。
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
        buffer = []
        detector?.breakContinuity()
        onLiveBreak?()
        recentHitTimes = []
        publish()
    }

    // MARK: - シンボル列の枠の処理

    private func handleStreamFrame(_ frame: DongleProtocol.StreamFrame,
                                   crcFieldWasFFFF: Bool,
                                   payloadLength: Int,
                                   rssi: Int?, at now: Date) {
        let countersBefore = counterSnapshot()
        countFrames += 1
        countSymbols += frame.symbolCount
        latestDeviceAction = frame.lastAction
        latestStreamModeIsT98 = frame.modeIsT98
        // 信号表示の材料: 枠のシンボルの信頼度の平均をならす。
        lastFrameAt = now
        if !frame.symbols.isEmpty {
            let average = Double(frame.symbols.reduce(0) {
                $0 + Int($1.confidence)
            }) / Double(frame.symbols.count) / 3.0
            levelAverage = levelAverage * 0.6 + average * 0.4
        }
        ensureDisplayTimer()

        // 通し番号の飛び（BLE 側の欠け）と、本体側の取りこぼしを
        // 分けて数える。重複や古い枠は位置の追跡に混ぜない。
        var trackPosition = true
        var continuous = true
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
                    if delta > 0 { continuous = false }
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
                        continuous = false
                    } else {
                        // 位置が後ろに戻った。数え方を誤らないよう
                        // 欠けには入れず、戻りの件数として分ける。
                        countRewinds += 1
                        continuous = false
                    }
                }
            }
            lastEndPosition = frame.symbolEndPosition
        }

        let item = BufferedItem(
            kind: .streamFrame(frame: frame, crcFieldWasFFFF: crcFieldWasFFFF,
                               payloadLength: payloadLength, rssi: rssi),
            at: now, countersBefore: countersBefore)
        appendToBuffer(item)
        openSegmentIfMonitorHeld(at: now)

        // 同期語の見張りと、ライブ再生への供給。どちらも、
        // 位置が連続している枠の列だけを渡し、飛びがある
        // ところでは列を切る。
        if trackPosition {
            let dibits = frame.symbols.map { $0.dibit }
            if let detector {
                if !continuous { detector.breakContinuity() }
                if detector.feed(dibits) {
                    lastHitAt = now
                    recentHitTimes.append(now)
                    recentHitTimes = recentHitTimes.filter {
                        now.timeIntervalSince($0) <= 1.0
                    }
                    if triggerArmed && !triggerInSegment
                        && recentHitTimes.count >= max(1, triggerRequiredHits) {
                        openSegment(hitAt: now)
                    }
                }
            }
            if !continuous { onLiveBreak?() }
            onLiveSymbols?(dibits)
        }
        writeItem(item)
    }

    // MARK: - バッファと書き込み

    /// バッファへ足し、古い分を落とす。保持するのは、プリロールに
    /// 少し余裕を足した時間分。
    private func appendToBuffer(_ item: BufferedItem) {
        buffer.append(item)
        pruneBuffer(now: item.at)
    }

    private func pruneBuffer(now: Date) {
        let keep = triggerPreRoll + 3.0
        while let first = buffer.first,
              now.timeIntervalSince(first.at) > keep {
            buffer.removeFirst()
        }
    }

    /// バッファの1件を recorder へ書く。すでに書いた件と、
    /// 保存していない間の件は書かない。
    private func writeItem(_ item: BufferedItem) {
        guard let recorder, recorder.isRecording, !item.written else { return }
        let at = item.at.addingTimeInterval(segmentDateShift)
        switch item.kind {
        case .chunk(let data, let rssi):
            recorder.appendTransportData(data, rssi: rssi, at: at)
        case .streamFrame(let frame, let crcFieldWasFFFF, let payloadLength, let rssi):
            recorder.appendStreamFrame(
                seq: frame.sequence, endPosition: frame.symbolEndPosition,
                droppedTotal: frame.droppedTotal, symbolCount: frame.symbolCount,
                crc: crcFieldWasFFFF ? "ffff" : "ok",
                payloadLength: payloadLength, rssi: rssi,
                lastAction: frame.lastAction, modeIsT98: frame.modeIsT98,
                at: at)
            recorder.appendFrame(bits: frame.bits, soft: frame.soft,
                                 rssi: rssi, at: at)
            // 方式が要るセッションでは、通算位置つきの詳細記録も残す
            // （T98 の書き出しで、欠けの位置を含めて復元するため）。
            if recorder.wantsSymbolDetail {
                recorder.appendSymbols(
                    seq: frame.sequence, endPosition: frame.symbolEndPosition,
                    droppedTotal: frame.droppedTotal, symbols: frame.symbols,
                    at: at)
            }
        case .streamFrameBadCRC(let payloadLength, let rssi):
            recorder.appendStreamFrame(
                seq: nil, endPosition: nil, droppedTotal: nil, symbolCount: nil,
                crc: "ng", payloadLength: payloadLength, rssi: rssi, at: at)
        case .controlFrame(let type, let flag, let crc, let payloadLength, let rssi):
            recorder.appendControlFrame(
                type: type, flag: flag, crc: crc,
                payloadLength: payloadLength, rssi: rssi, at: at)
        }
        item.written = true
    }

    // MARK: - 信号トリガー保存

    /// トリガー保存の待機を始める。方式データから同期語の
    /// パターンが組み立てられない場合は始めない（false を返す）。
    @discardableResult
    func armTrigger() -> Bool {
        guard let info = triggerSessionProvider?(),
              !info.patterns.isEmpty,
              recorder?.isRecording != true else { return false }
        detector = SyncPatternDetector(patterns: info.patterns)
        buffer = []
        lastHitAt = nil
        recentHitTimes = []
        triggerArmed = true
        triggerTimer?.invalidate()
        triggerTimer = Timer.scheduledTimer(
            withTimeInterval: 0.5, repeats: true
        ) { [weak self] _ in
            self?.checkTriggerTimeout(now: Date())
        }
        return true
    }

    /// 流すモードの切り替えに合わせて、受け側を切り替える。
    /// ContentView が、本体へ動作8を送る前に呼ぶ。
    /// - 開いているセッション（トリガーのセグメント、手動保存とも）は
    ///   切り替え時点で閉じる。1つのセッションに2つのモードの分が
    ///   混ざらないようにするため
    /// - 本体は動作8でデコーダを再初期化し、シンボル通算位置の
    ///   前提が変わるので、追跡とバッファはリセットする
    /// - トリガー待機中なら、見張るパターンを新しいモードで
    ///   組み直す。組み立てられない場合は待機をやめる
    func handleStreamModeSwitch() {
        if triggerInSegment {
            closeSegment()
        } else if recorder?.isRecording == true {
            recorder?.stop()
        }
        resetTracking()
        if triggerArmed {
            if let info = triggerSessionProvider?(), !info.patterns.isEmpty {
                detector = SyncPatternDetector(patterns: info.patterns)
            } else {
                disarmTrigger()
            }
            lastHitAt = nil
        }
    }

    /// トリガー保存の待機をやめる。セッションを開いている最中なら
    /// 閉じてからやめる。
    func disarmTrigger() {
        if triggerInSegment {
            closeSegment()
        }
        triggerArmed = false
        triggerTimer?.invalidate()
        triggerTimer = nil
        detector = nil
        buffer = []
        lastHitAt = nil
        recentHitTimes = []
        monitorHeld = false
    }

    /// モニター（[MONI] 押し続け）の入り切り。受信画面の状態機械
    /// （ReceiverState.monitorHeld）から ContentView が写す。
    /// 待機中に押したら、同期語の一致を待たずにセッションを
    /// 始める（スケルチ開放に相当する手動ホールド）。ただし
    /// バッファにデータが無いときは始めず、押し続けている間に
    /// 最初の枠が届いた時点で始める。押している間は、一致が
    /// 途絶えてもセッションを閉じない。離したら、その時点から
    /// 通常の閉じ条件（途絶えて一定時間）に戻る。
    func setMonitorHold(_ held: Bool) {
        monitorHeld = held
        if held {
            if triggerArmed && !triggerInSegment {
                lastHitAt = Date()
                openSegment(hitAt: Date())
            }
        } else if triggerInSegment {
            // 離した時点を最後の一致として、閉じまでの時間を数える
            lastHitAt = Date()
        }
    }

    /// モニターを押し続けている間に枠が届いたら、その時点で
    /// セッションを始める。押し始めにバッファが空で始められなかった
    /// 場合でも、押している間の分が漏れないようにするため。
    private func openSegmentIfMonitorHeld(at now: Date) {
        guard monitorHeld, triggerArmed, !triggerInSegment else { return }
        openSegment(hitAt: now)
    }

    /// 同期語が一致したので、セッションを始める。開始位置は
    /// ヒット時刻からプリロール分さかのぼり、バッファの未書き込み
    /// 分を時刻順に書き込んでから、ライブの書き込みへつなぐ。
    /// 再生する分が無い（未接続でバッファが空のときにモニターを
    /// 押した場合など）は、データの無いセッションを作らない。
    private func openSegment(hitAt: Date) {
        guard let recorder, !recorder.isRecording,
              let info = triggerSessionProvider?() else { return }
        let cutoff = hitAt.addingTimeInterval(-triggerPreRoll)
        let replay = buffer.filter { $0.at >= cutoff && !$0.written }
        guard !replay.isEmpty else { return }
        do {
            try recorder.start(
                modeName: info.modeName,
                frequencyHz: info.frequencyHz,
                modeId: info.modeId,
                symbolRateHz: info.symbolRateHz,
                recordSymbolDetail: info.recordSymbolDetail,
                recordKind: "signal")
        } catch {
            return
        }
        // 集計の基準点は、再生する最初の枠の直前に合わせる。
        // これで、セッションに書かれた分だけが集計に入る。
        if let first = replay.first(where: { $0.countersBefore != nil }),
           let baseline = first.countersBefore {
            sessionBaseline = baseline
        }
        // 時刻の並びを保つため、再生分は最初の件が tMs 0 付近に
        // なるようずらして書く。ライブ分も同じずらしで続ける。
        if let first = replay.first {
            segmentDateShift = Date().timeIntervalSince(first.at)
        } else {
            segmentDateShift = 0
        }
        for item in replay {
            writeItem(item)
        }
        triggerInSegment = true
    }

    /// トリガー保存のセッションを閉じる。
    private func closeSegment() {
        triggerInSegment = false
        segmentDateShift = 0
        recorder?.stop()
    }

    /// 一致が途絶えてから閉じるまでの時間が過ぎたら閉じる。
    /// タイマーと、受信の入口の両方から呼ばれる。
    private func checkTriggerTimeout(now: Date) {
        guard triggerArmed else { return }
        if triggerInSegment {
            // 画面側の操作などで保存が止まっていたら、開いている
            // 扱いを下ろす。
            if recorder?.isRecording != true {
                triggerInSegment = false
                segmentDateShift = 0
                return
            }
            if monitorHeld {
                // モニターで開いている間は閉じない
                lastHitAt = now
            } else if let lastHitAt, now.timeIntervalSince(lastHitAt) > triggerHangTime {
                closeSegment()
            }
        }
        pruneBuffer(now: now)
    }

    // MARK: - セッション集計

    private func counterSnapshot() -> Baseline {
        Baseline(
            frames: countFrames, crc: countCRC, symbols: countSymbols,
            lost: countLost, duplicates: countDuplicates,
            droppedByPosition: countDroppedByPosition,
            droppedByCounter: countDroppedByCounter,
            rewinds: countRewinds,
            discardedBytes: deframer.discardedByteCount)
    }

    private func captureBaselineIfNeeded() {
        guard recorder?.isRecording == true, sessionBaseline == nil else { return }
        sessionBaseline = counterSnapshot()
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
        lastDeviceAction = latestDeviceAction
        lastStreamModeIsT98 = latestStreamModeIsT98
        // 表示の「取りこぼし」は本体側で落とした数なので、
        // 枠内の「落とした累計」の増分で数えた値を使う。
        // 通算位置の連続性から求めた残りの飛びは集計（summary）にだけ残す。
        deviceDroppedSymbols = countDroppedByCounter
        // 信号表示: 枠が直近に届いていれば信号あり、同期語の一致が
        // 直近にあれば同期ありとする。
        let now = Date()
        signalLevel = levelAverage
        signalPresent = lastFrameAt.map {
            now.timeIntervalSince($0) < 0.7
        } ?? false
        syncLocked = triggerInSegment || (lastHitAt.map {
            now.timeIntervalSince($0) < 1.2
        } ?? false)
    }

    /// 信号表示の時間経過による減衰を反映するためのタイマー。
    /// 枠が届かなくなっても BUSY や S メーターが残らないようにする。
    private func ensureDisplayTimer() {
        guard displayTimer == nil else { return }
        displayTimer = Timer.scheduledTimer(
            withTimeInterval: 0.5, repeats: true
        ) { [weak self] _ in
            self?.publish()
        }
    }
}
